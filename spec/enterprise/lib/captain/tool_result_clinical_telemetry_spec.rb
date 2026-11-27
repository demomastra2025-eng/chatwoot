require 'rails_helper'

class ClinicalTelemetryConcurrentTool < Captain::Runtime::Tool
  def initialize(code)
    super()
    @code = code
  end

  def name
    'list_my_appointments'
  end

  def description
    'Synthetic telemetry concurrency fixture'
  end

  def metadata
    { read_only: true }
  end

  def perform(_context, **_arguments)
    Captain::ToolResult.failure(error: nil, data: { success: false, reason: 'not_found' }, retryable: false,
                                audit: { failure_metadata: Captain::ToolResult.failure_metadata(code: @code) })
  end
end

RSpec.describe Captain::ToolResult do
  let(:account) { create(:account) }
  let(:metadata) { described_class.failure_metadata(code: 'contact_missing') }

  def recorder(payload)
    Llm::Monitoring::EventRecorder.new(event_name: 'llm.tool.complete', started_at: Time.current,
                                       finished_at: Time.current, payload: payload)
  end

  it 'has a bounded fixed catalogue and rejects arbitrary codes, categories, status and patient fields' do
    described_class::CODE_CATALOG.each do |code, category|
      result = described_class.failure_metadata(code: code, http_status: 503, missing_arg_keys: %w[to patient_secret from to])
      expect(result).to eq(error_code: code, error_category: category, http_status: 503, missing_arg_keys: %w[from to])
      expect(result.to_json.bytesize).to be <= 512
    end
    [-1, 99, 600, '503', nil].each do |status|
      expect(described_class.failure_metadata(code: 'PRIVATE_SENTINEL', http_status: status)).to eq(
        error_code: 'unclassified_failure', error_category: 'internal', http_status: nil, missing_arg_keys: []
      )
    end
  end

  it 'keeps compact rendering stable for string and symbol keys, including repeated normalization' do
    %w[not_found validation_error internal_failure].each do |reason|
      data = { success: false, reason: reason }
      expected = JSON.generate(data)
      [data, data.deep_stringify_keys].each do |payload|
        result = described_class.failure(error: nil, data: payload, retryable: false, audit: { failure_metadata: metadata })
        expect(described_class.render(described_class.normalize(result))).to eq(expected)
        expect(described_class.render(result)).not_to include('failure_metadata')
      end
      invalid = described_class.failure(error: nil, data: data.merge(private_extra: 'sentinel'))
      expect(described_class.render(invalid)).to start_with('ERROR:')
    end
  end

  it 'does not infer a timeout status and preserves typed validation as ArgumentError' do
    expect(described_class.exception_metadata(Timeout::Error.new('PRIVATE_SENTINEL'))).to include(
      error_code: 'transport_timeout', http_status: nil
    )
    error = described_class::InputFailure.new('invalid_appointment_status', 'Invalid status')
    expect(error).to be_a(ArgumentError)
    expect(described_class.render(described_class.failure(error: error))).to eq('ERROR: ArgumentError: Invalid status')
  end

  it 'rebuilds callback metadata and saves every catalogued failure through the real subscriber and recorder' do
    context = Captain::Runtime::RunContext.new({ state: { account_id: account.id, source: 'benchmark' } })
    callbacks = Captain::Runtime::EventBusCallbacks.new
    Llm::EventSubscriber.install!
    codes = described_class::CODE_CATALOG.keys - ['unclassified_failure']
    codes.each do |code|
      callbacks.on_tool_requested('list_my_appointments', {}, context)
      callbacks.on_tool_start('list_my_appointments', {}, context)
      raw = { error_code: code, error_category: 'PRIVATE_SENTINEL', http_status: 422,
              missing_arg_keys: %w[from PRIVATE_SENTINEL], extra: 'PRIVATE_SENTINEL' }
      result = described_class.failure(error: 'PRIVATE_SENTINEL', retryable: false, audit: { failure_metadata: raw })
      callbacks.on_tool_complete('list_my_appointments', result, context)
    end
    saved = LlmEvent.where(account_id: account.id, event_name: 'llm.tool.complete')
    expect(saved.count).to eq(codes.size)
    expect(LlmEvent.where(account_id: account.id, event_name: 'llm.tool.requested').count).to eq(codes.size)
    saved.each do |event|
      expect(event.payload['failure_metadata']).to eq(described_class.failure_metadata(
        code: event.error_code, http_status: 422, missing_arg_keys: ['from']
      ).stringify_keys)
      expect(event.payload['result_success']).to be(false)
      expect(event.payload.to_json).not_to include('PRIVATE_SENTINEL')
    end
  end

  it 'keeps metadata through real sanitization and both payload budget fallbacks' do
    base = { error: true, result_success: false, error_code: 'contact_missing', failure_metadata: metadata,
             output: 'PRIVATE_SENTINEL', noise: 'x' * 20_000 }
    event = recorder(base).record
    expect(event).to be_present
    expect(event.payload['failure_metadata']).to eq(metadata.stringify_keys)
    expect(event.payload['result_success']).to be(false)
    expect(event.payload.to_json).not_to include('PRIVATE_SENTINEL')
    enormous = base.merge('suggestion_text' => 'x' * 20_000, 'final_text' => 'y' * 20_000)
    instance = recorder(base)
    minimal = instance.send(:enforce_payload_budget, enormous.stringify_keys)
    expect(minimal['failure_metadata']).to eq(metadata)
    expect(minimal['result_success']).to be(false)
    expect(minimal.to_json.bytesize).to be <= 8192
  end

  it 'reports unknown coverage and persistence loss without retrying a tool or storing the exception text' do
    counts = []
    subscription = ActiveSupport::Notifications.subscribe(/captain\.telemetry\./) { |*args| counts << args.first }
    context = Captain::Runtime::RunContext.new({ state: {} })
    Captain::Runtime::EventBusCallbacks.new.on_tool_complete('handoff', described_class.failure(error: 'PRIVATE_SENTINEL'), context)
    allow(LlmEvent).to receive(:create!).and_raise(StandardError, 'PRIVATE_SENTINEL')
    expect(recorder(error: true).record).to be_nil
    expect(counts).to include('captain.telemetry.unclassified_failure', 'captain.telemetry.persistence_failure')
  ensure
    ActiveSupport::Notifications.unsubscribe(subscription)
  end

  it 'runs Adapter through the full Wrapper with one requested/complete/persisted event and the real redactor' do
    account.enable_features!('scheduling')
    assistant = create(:captain_assistant, account: account)
    callbacks = Captain::Runtime::EventBusCallbacks.new
    hooks = %i[tool_requested tool_start tool_complete].index_with do |event|
      [callbacks.method("on_#{event}").to_proc]
    end
    context = Captain::Runtime::RunContext.new({ state: { account_id: account.id, source: 'benchmark' } }, callbacks: hooks)
    adapter = Captain::Tools::Agent::AccountToolAdapter.new(assistant, tool_id: 'list_my_appointments')
    Llm::EventSubscriber.install!
    expect(Llm::OutboundIinRedactor).to receive(:redact_payload).and_call_original
    rendered = Captain::Runtime::ToolWrapper.new(adapter, context).call({})
    expect(JSON.parse(rendered)).to eq('success' => false, 'reason' => 'not_found')
    complete = LlmEvent.where(account_id: account.id, event_name: 'llm.tool.complete')
    expect(complete.count).to eq(1)
    expect(complete.first.error_code).to eq('contact_missing')
    expect(complete.first.payload['failure_metadata']).to eq(
      described_class.failure_metadata(code: 'contact_missing').stringify_keys
    )
    expect(rendered).not_to include('audit', 'failure_metadata')
    expect(LlmEvent.where(account_id: account.id, event_name: 'llm.tool.requested').count).to eq(1)
  end

  it 'completes schema rejection once before the delegate and keeps only required from/to key names' do
    account.enable_features!('scheduling')
    assistant = create(:captain_assistant, account: account)
    callbacks = Captain::Runtime::EventBusCallbacks.new
    hooks = %i[tool_requested tool_complete].index_with { |event| [callbacks.method("on_#{event}").to_proc] }
    context = Captain::Runtime::RunContext.new({ state: { account_id: account.id } }, callbacks: hooks)
    adapter = Captain::Tools::Agent::AccountToolAdapter.new(assistant, tool_id: 'search_available_slots')
    Llm::EventSubscriber.install!
    expect(adapter).not_to receive(:execute)
    expect(Captain::Runtime::ToolWrapper.new(adapter, context).call({})).to start_with('ERROR:')
    events = LlmEvent.where(account_id: account.id, event_name: 'llm.tool.complete')
    expect(events.count).to eq(1)
    expect(events.first.payload['failure_metadata']).to include('error_code' => 'invalid_tool_arguments', 'missing_arg_keys' => %w[from to])
    expect(LlmEvent.where(account_id: account.id, event_name: 'llm.tool.requested').count).to eq(1)
  end

  it 'persists only a fixed source stage, outside the four-field failure metadata' do
    callbacks = Captain::Runtime::EventBusCallbacks.new
    context = Captain::Runtime::RunContext.new({ state: { account_id: account.id } })
    Llm::EventSubscriber.install!
    %w[handoff_note PRIVATE_SENTINEL].each do |stage|
      result = described_class.failure(error: 'PRIVATE_SENTINEL', audit: { failure_metadata: metadata, failure_stage: stage })
      callbacks.on_tool_complete('handoff', result, context)
    end
    saved = LlmEvent.where(account_id: account.id, event_name: 'llm.tool.complete').order(:id).to_a
    expect(saved.first.payload['stage']).to eq('handoff_note')
    expect(saved.last.payload).not_to have_key('stage')
    expect(saved.map(&:payload).to_json).not_to include('PRIVATE_SENTINEL')
  end

  it 'keeps independent concurrent callbacks from mixing metadata' do
    results = Queue.new
    threads = %w[contact_missing invalid_date].map do |code|
      Thread.new do
        callback = Captain::Runtime::EventBusCallbacks.new
        result = described_class.failure(error: 'PRIVATE_SENTINEL', audit: { failure_metadata: described_class.failure_metadata(code: code) })
        50.times { results << callback.send(:safe_failure_metadata, result)[:error_code] }
      end
    end
    threads.each(&:value)
    expect(Array.new(100) { results.pop(true) }.tally).to eq('contact_missing' => 50, 'invalid_date' => 50)
  end

  it 'completes each independent attempt once without mixing audit or changing compact responses' do
    events = Queue.new
    threads = %w[contact_missing invalid_date].map do |code|
      Thread.new do
        hooks = {
          tool_requested: [->(*) { events << ['requested', code] }],
          tool_complete: [->(_name, result, _context) { events << ['complete', result.dig(:audit, :failure_metadata, :error_code)] }]
        }
        context = Captain::Runtime::RunContext.new({ state: {} }, callbacks: hooks)
        Captain::Runtime::ToolWrapper.new(ClinicalTelemetryConcurrentTool.new(code), context).call({})
      end
    end
    expect(threads.map(&:value)).to eq([JSON.generate(success: false, reason: 'not_found')] * 2)
    expect(Array.new(4) { events.pop(true) }.tally).to eq(
      %w[requested contact_missing] => 1, %w[complete contact_missing] => 1,
      %w[requested invalid_date] => 1, %w[complete invalid_date] => 1
    )
  end

  it 'classifies AppointmentResult failures and Scheduling/Crm exceptions with concrete telemetry codes' do
    account.enable_features!('scheduling')
    cases = [
      [Scheduling::Error.new(code: 'SLOT_CONFLICT', message: 'Taken', status: :conflict), 'slot_unavailable', 'data'],
      [Scheduling::Error.new(code: 'START_OFF_GRID', message: 'Off grid', status: :unprocessable_content,
                             details: { nearest_starts: ['2026-04-22T10:00:00+05:00'] }), 'start_off_grid', 'input'],
      [Scheduling::Error.new(code: 'START_IN_PAST', message: 'In past', status: :unprocessable_content,
                             details: { now: '2026-04-21 12:00' }), 'start_in_past', 'input'],
      [Scheduling::Error.new(code: 'SERVICE_REQUIRED', message: 'Pick service', status: :unprocessable_content,
                             details: { services: [{ id: 1, name: 'Прием' }] }), 'service_required', 'input'],
      [Scheduling::Error.new(code: 'MEDELEMENT_SERVICE_UNMAPPED', message: 'Unmapped', status: :unprocessable_content,
                             details: { mutation_executed: false }), 'medelement_service_unmapped', 'catalog'],
      [Scheduling::Error.new(code: 'OUTSIDE_WORKING_HOURS', message: 'Outside hours', status: :unprocessable_content),
       'validation_error', 'input'],
      [Scheduling::Error.new(code: 'MEDELEMENT_PATIENT_NAME_INCOMPLETE', message: 'Missing name', status: :unprocessable_content),
       'provider_confirmation_failed', 'transport'],
      [Crm::Error.new(code: 'VALIDATION_ERROR', message: 'custom_attributes.insurance_number is required', status: :unprocessable_content),
       'custom_field_required', 'input']
    ]

    cases.each do |error, expected_code, expected_category|
      output = Captain::Tools::Agent::AppointmentResult.failure_output(error, account: account)
      expect(described_class.normalize(output).dig(:audit, :failure_metadata)).to include(
        error_code: expected_code, error_category: expected_category
      )
    end
    expect(described_class.exception_metadata(
             Scheduling::Error.new(code: 'MEDELEMENT_PATIENT_NAME_INCOMPLETE', message: 'Missing name', status: :unprocessable_content)
           )).to include(error_code: 'patient_details_missing', error_category: 'input', http_status: 422)
  end

  it 'persists concrete telemetry codes for SlotSearchGuard, ActionApprovalService, and compact appointment failures' do
    account.enable_features!('scheduling')
    resource = create(:scheduling_resource, account: account, name: 'Dr. Aliya', timezone: 'Asia/Almaty')
    callbacks = Captain::Runtime::EventBusCallbacks.new
    hooks = %i[tool_requested tool_start tool_complete].index_with { |event| [callbacks.method("on_#{event}").to_proc] }
    Llm::EventSubscriber.install!
    context = Captain::Runtime::RunContext.new({ state: { account_id: account.id, source: 'reply_suggestion' } }, callbacks: hooks)

    outcomes = [
      Captain::ReplySuggestion::SlotSearchGuard.refusal(
        tool_name: 'create_appointment', arguments: { resource_id: resource.id, starts_at: '2026-04-22T14:20' },
        context: { state: { account_id: account.id } }
      ),
      Captain::ReplySuggestion::ActionApprovalService.send(
        :business_failure, 'Invalid IIN', reason: 'validation_error', failure_code: 'invalid_iin'
      ),
      JSON.generate(success: false, reason: 'time_taken', error_class: 'business')
    ]
    outcomes.each do |outcome|
      callbacks.on_tool_requested('create_appointment', {}, context)
      callbacks.on_tool_start('create_appointment', {}, context)
      callbacks.on_tool_complete('create_appointment', outcome, context)
    end

    saved = LlmEvent.where(account_id: account.id, event_name: 'llm.tool.complete', tool_name: 'create_appointment').order(:id)
    expect(saved.pluck(:error_code)).to eq(%w[slot_not_searched invalid_iin slot_unavailable])
  end

  describe 'rendered model guidance and LlmEvent telemetry for appointment refusals through ToolWrapper' do
    let(:inbox) { create(:inbox, account: account, timezone: 'Asia/Almaty') }
    let(:contact) { create(:contact, account: account) }
    let(:conversation) { create(:conversation, account: account, inbox: inbox, contact: contact) }
    let(:assistant) { create(:captain_assistant, account: account) }
    let(:resource) { create(:scheduling_resource, account: account, name: 'Dr. Aliya', timezone: 'Asia/Almaty') }
    let(:service_a) { create(:scheduling_service, account: account, name: 'Консультация первичная', duration_min: 30) }
    let(:service_b) { create(:scheduling_service, account: account, name: 'Консультация повторная', duration_min: 30) }
    let(:existing_appointment) do
      create(:scheduling_appointment, account: account, resource: resource, service: service_a, contact: contact,
                                      conversation_id: conversation.id,
                                      starts_at: Time.zone.parse('2026-04-22 10:00:00 +0500'),
                                      ends_at: Time.zone.parse('2026-04-22 10:30:00 +0500'), duration_min: 30)
    end

    before do
      account.enable_features!('scheduling')
      create(:scheduling_service_price, account: account, service: service_a, resource: resource)
      create(:scheduling_service_price, account: account, service: service_b, resource: resource)
      create(:scheduling_work_rule, account: account, resource: resource, weekday: 3, start_minute: 9 * 60, end_minute: 18 * 60)
      Llm::EventSubscriber.install!
    end

    def run_wrapped(tool, arguments)
      callbacks = Captain::Runtime::EventBusCallbacks.new
      hooks = %i[tool_requested tool_start tool_complete].index_with { |event| [callbacks.method("on_#{event}").to_proc] }
      context = Captain::Runtime::RunContext.new(
        { state: { account_id: account.id, assistant_id: assistant.id,
                   conversation: { id: conversation.id, display_id: conversation.display_id },
                   contact: { id: contact.id }, appointment: { id: existing_appointment.id } } },
        callbacks: hooks
      )
      Captain::Runtime::ToolWrapper.new(tool, context).call(arguments)
    end

    def stub_operation_error(tool, method_name, error)
      operations = instance_double(Captain::Tools::Operations::AppointmentOperations)
      allow(operations).to receive(method_name).and_raise(error)
      allow(tool).to receive(:operations).and_return(operations)
      tool
    end

    it 'preserves correction text and records telemetry without leaking audit for START_IN_PAST and SERVICE_REQUIRED' do
      travel_to(Time.zone.parse('2026-04-21 12:00:00 +0500')) do
        past_output = run_wrapped(
          Captain::Tools::CreateAppointmentTool.new(assistant),
          { resource_id: resource.id, service_id: service_a.id, starts_at: '2026-04-21T10:00' }
        )
        expect(past_output).to include('START_IN_PAST', 'That start has passed', 'search_available_slots')
        expect(past_output).not_to include('"audit"')

        service_error = Scheduling::Error.new(
          code: 'SERVICE_REQUIRED', message: 'The specialist offers several services', status: :unprocessable_content,
          details: { services: [{ id: service_a.id, name: service_a.name }, { id: service_b.id, name: service_b.name }] }
        )
        service_tool = stub_operation_error(Captain::Tools::CreateAppointmentTool.new(assistant), :create_appointment, service_error)
        service_output = run_wrapped(service_tool, { resource_id: resource.id, starts_at: '2026-04-22T14:00' })
        expect(service_output).to include('SERVICE_REQUIRED', 'services', Captain::Tools::Agent::AppointmentResult::SERVICE_REQUIRED_GUIDANCE)
        expect(service_output).not_to include('"audit"')
      end

      events = LlmEvent.where(account_id: account.id, event_name: 'llm.tool.complete').order(:id)
      expect(events.map { |e| [e.tool_name, e.error_code, e.payload.dig('failure_metadata', 'http_status')] }).to eq(
        [['create_appointment', 'start_in_past', 422], ['create_appointment', 'service_required', 422]]
      )
    end

    it 'preserves correction text and records telemetry without leaking audit for START_OFF_GRID on create and reschedule' do
      off_grid_error = Scheduling::Error.new(
        code: 'START_OFF_GRID', message: 'Start 14:25 is not on the grid', status: :unprocessable_content,
        details: { step_min: 30, nearest_starts: %w[2026-04-22T14:00:00+05:00 2026-04-22T14:30:00+05:00] }
      )
      travel_to(Time.zone.parse('2026-04-21 12:00:00 +0500')) do
        create_tool = stub_operation_error(Captain::Tools::CreateAppointmentTool.new(assistant), :create_appointment, off_grid_error)
        create_out = run_wrapped(create_tool, { resource_id: resource.id, service_id: service_a.id, starts_at: '2026-04-22T14:25' })
        expect(create_out).to include('START_OFF_GRID', 'nearest_starts', Captain::Tools::Agent::AppointmentResult::OFF_GRID_GUIDANCE)
        expect(create_out).not_to include('"audit"')

        update_tool = stub_operation_error(Captain::Tools::UpdateAppointmentTool.new(assistant), :update_current_appointment, off_grid_error)
        update_out = run_wrapped(update_tool, { appointment_id: existing_appointment.id, starts_at: '2026-04-22T14:25', patient_confirmed: true })
        expect(update_out).to include('START_OFF_GRID', 'nearest_starts', Captain::Tools::Agent::AppointmentResult::OFF_GRID_GUIDANCE)
        expect(update_out).not_to include('"audit"')
      end

      events = LlmEvent.where(account_id: account.id, event_name: 'llm.tool.complete').order(:id)
      expect(events.map { |e| [e.tool_name, e.error_code, e.payload.dig('failure_metadata', 'http_status')] }).to eq(
        [['create_appointment', 'start_off_grid', 422], ['update_appointment', 'start_off_grid', 422]]
      )
    end
  end
end

# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Captain::Playground::ToolExecutor, :captain_live_rollout do
  let(:account) { create(:account, reporting_timezone: 'Asia/Almaty', custom_attributes: { plan_name: 'startups' }) }
  let(:user) { create(:user, account: account, role: :administrator) }
  let(:inbox) { create(:inbox, account: account) }
  let(:contact) { create(:contact, account: account, phone_number: '+77015554433', name: 'Динара') }
  let(:conversation) { create(:conversation, account: account, inbox: inbox, contact: contact, status: :pending) }
  let!(:assistant) do
    create(
      :captain_assistant,
      :legacy,
      account: account,
      config: {
        'handoff_enabled' => true,
        'tool_access' => {
          'agent' => {
            'enabled' => true,
            'tool_ids' => %w[
              handoff
              add_label_to_conversation
              remove_label_from_conversation
              add_private_note
              update_my_contact
              get_my_contact
              list_scheduling_resources
              search_scheduling_resources
              search_scheduling_services
              search_available_slots
              search_booking_options
              get_scheduling_resource_availability
              get_scheduling_resource_schedule
              create_appointment
              update_appointment
              get_appointment
              search_appointments
              list_my_appointments
            ]
          }
        }
      }
    )
  end

  let(:playground_run_contexts) { {} }

  before do
    account.enable_features!('captain_integration', 'captain_tasks', 'scheduling', 'crm_deals', 'crm_tasks')
    create(:captain_inbox, inbox: inbox)
    Current.account = account
    Current.user = user
  end

  after { Current.reset }

  def playground_context(workspace)
    run_context = (playground_run_contexts[workspace.id] ||= begin
      state = workspace.state.merge(source: 'playground', account_id: account.id, assistant_id: assistant.id)
      Captain::Runtime::RunContext.new({ state: state, playground_session: workspace })
    end)
    run_context.context[:state] = workspace.state.merge(source: 'playground', account_id: account.id, assistant_id: assistant.id)
    Captain::Runtime::ToolContext.new(run_context: run_context)
  end

  def execute_sim(workspace, tool_id, **arguments)
    raw = described_class.new(workspace).execute(tool_id, arguments, context: playground_context(workspace))
    parsed = raw.is_a?(String) && raw.strip.start_with?('{') ? JSON.parse(raw) : raw
    parsed.is_a?(Hash) ? parsed.with_indifferent_access : parsed
  end

  describe 'Fix #1 & #2: Handoff preserves substantive replies and Playground mirrors live channel 1-to-1' do
    let(:controller) { Api::V1::Accounts::Captain::PlaygroundController.allocate }

    it 'preserves substantive RU/KK/NDA/staged-payment replies alongside handoff and never injects clinic stubs' do
      substantive_replies = [
        'Да, подписываем NDA до обмена документацией и фиксируем поэтапную оплату в графике финансирования. Подключаю инженера.',
        'Иә, біз жобалық құжаттамамен алмаспас бұрын NDA-ға қол қоямыз. Жетекші маманды қосып жатырмын.'
      ]

      substantive_replies.each do |reply|
        raw = {
          'response' => reply,
          'reasoning' => 'Substantive answer + specialist handoff',
          'handoff_tool_called' => true,
          'handoff_authorized' => true,
          'handoff_reason' => 'Qualified enterprise lead'
        }
        enriched = controller.send(:enrich_handoff_status, raw, 'Нужен NDA и поэтапная оплата')

        expect(enriched['response']).to eq(reply)
        expect(enriched['response']).not_to include('администратору клиники', 'клиника әкімшісіне')
        expect(enriched).to include('human_needed' => true, 'status' => 'handoff_required', 'handoff_tool_called' => true)
      end
    end

    it 'uses CustomerNoticeService (nil by default, configured text when enabled) when handoff has no substantive reply' do
      raw = { 'response' => 'conversation_handoff', 'handoff_tool_called' => true, 'handoff_authorized' => true }

      default_enriched = controller.send(:enrich_handoff_status, raw, 'Қазақша сұрақ')
      expect(default_enriched['response']).to be_nil
      expect(default_enriched).to include('human_needed' => true, 'status' => 'handoff_required', 'handoff_tool_called' => true)

      Captain::AccountSettings.new(account).update!(
        'handoff' => { 'handoff_message' => { 'enabled' => true, 'mode' => 'fixed', 'text' => 'Инженер ПТО скоро подключится к диалогу.' } }
      )

      configured_enriched = controller.send(:enrich_handoff_status, raw, 'Соедините со специалистом')
      expect(configured_enriched['response']).to eq('Инженер ПТО скоро подключится к диалогу.')
    end

    it 'performs a silent handoff with response: nil on technical failure (conversation_handoff_due_to_provider_error)' do
      Captain::AccountSettings.new(account).update!(
        'handoff' => { 'handoff_message' => { 'enabled' => true, 'mode' => 'fixed', 'text' => 'Не должно отправляться при provider_error' } }
      )

      raw = {
        'response' => Captain::Assistant::AgentRunnerService::PROVIDER_ERROR_RESPONSE,
        Captain::Assistant::AgentRunnerService::PROVIDER_ERROR_AUTHORIZED_KEY => true
      }
      enriched = controller.send(:enrich_handoff_status, raw, 'Любой текст')

      expect(enriched).to include(
        'response' => nil,
        'human_needed' => true,
        'status' => 'handoff_required',
        'handoff_tool_called' => true
      )
    end

    it 'delivers the substantive outgoing reply AND transitions the live conversation to open on authorized post-reply handoff' do
      create(:message, account: account, inbox: inbox, conversation: conversation, message_type: :incoming,
                       content: 'Готовы обсудить строительство склада с поэтапной оплатой и NDA.')
      Captain::Conversation::AgentSession.new(conversation: conversation).update_routing(actor_id: assistant.id)
      allow(Captain::Conversation::TypingIndicatorService).to receive(:turn_on)
      allow(Captain::Conversation::TypingIndicatorService).to receive(:turn_off)

      substantive_text = 'Мы работаем с NDA и поэтапной оплатой по актам КС-2/КС-3. Передаю ваш запрос руководителю проектов.'
      runner = instance_double(
        Captain::Assistant::AgentRunnerService,
        generate_response: {
          'response' => substantive_text,
          'reasoning' => 'Answered B2B terms and escalated to PM',
          'handoff_tool_called' => true,
          'handoff_authorized' => true,
          'handoff_reason' => 'Qualified B2B warehouse lead',
          'agent_id' => assistant.id
        }
      )
      allow(Captain::Assistant::AgentRunnerService).to receive(:new).and_return(runner)

      Captain::Conversation::ResponseBuilderJob.perform_now(conversation)

      public_outgoing = conversation.reload.messages.outgoing.where(private: false).reorder(:id)
      expect(public_outgoing.pluck(:content)).to eq([substantive_text])
      expect(conversation.status).to eq('open')
      expect(conversation.messages.where(private: true).pluck(:content)).to include('Qualified B2B warehouse lead')
    end
  end

  describe 'Fix #3: add_label_to_conversation and annotation tools are idempotent and never crash into tool_loop' do
    it 'allows 8+ distinct labels, duplicate labels, unknown labels, private notes, and handoff in the same batch and run' do
      %w[предсуществующая квалифицирован тендер ндс земля инвестконтракт проектирование строительство поэтапная_оплата].each do |title|
        create(:label, account: account, title: title)
      end
      conversation.add_labels(['предсуществующая'])

      agent_session = Captain::Conversation::AgentSession.new(conversation: conversation)
      run_context = Captain::Runtime::RunContext.new(
        {
          agent_session: agent_session,
          captain_v2_current_input: 'Строительство склада 5000 м2, земля в собственности, нужен NDA и поэтапная оплата',
          captain_in_scope: true,
          captain_clinical_topic: true,
          captain_v2_current_tool_batch_id: 'batch-1',
          captain_v2_mutating_tool_calls_by_batch: {},
          state: { account_id: account.id, assistant_id: assistant.id, conversation: { id: conversation.id, display_id: conversation.display_id } }
        }
      )

      label_wrapper = Captain::Runtime::ToolWrapper.new(Captain::Tools::AddLabelToConversationTool.new(assistant), run_context)
      note_wrapper = Captain::Runtime::ToolWrapper.new(Captain::Tools::AddPrivateNoteTool.new(assistant), run_context)
      handoff_wrapper = Captain::Runtime::ToolWrapper.new(Captain::Tools::HandoffTool.new(assistant), run_context)

      labels = %w[
        предсуществующая квалифицирован тендер ндс земля инвестконтракт
        проектирование строительство поэтапная_оплата квалифицирован несуществующая
      ]
      label_results = labels.map { |label_name| label_wrapper.call(label_name: label_name) }
      note_result = note_wrapper.call(note: 'Лид B2B: склад 5000 м2, участок в собственности, запросил NDA и поэтапную оплату.')
      handoff_result = handoff_wrapper.call(reason: 'Qualified B2B warehouse lead', in_scope: true)
      post_handoff_label = label_wrapper.call(label_name: 'тендер')

      all_results = [*label_results, note_result, handoff_result, post_handoff_label]
      expect(all_results).to all(satisfy { |item| !item.is_a?(RubyLLM::Tool::Halt) })
      expect(run_context.context[:terminal_tool_stop]).to be_nil
      expect(run_context.context[:pending_human_handoff]).to include(reason: 'Qualified B2B warehouse lead')
      expect(label_results.first.to_s).to include('already_applied')
      expect(label_results.last.to_s).to include('not found')
      expect(conversation.reload.label_list).to include('предсуществующая', 'квалифицирован', 'тендер', 'ндс', 'поэтапная_оплата')
    end

    it 'loads workspace labels into Playground sessions and handles repeated/unknown labels without validation_error' do
      create(:label, account: account, title: 'квалифицирован')
      create(:label, account: account, title: 'поэтапная_оплата')

      session = Captain::Playground::Session.new(account: account, user: user, mode: 'workspace', isolated: true)
      session.with_lock do |workspace|
        workspace.activate_agent!(assistant)

        first = execute_sim(workspace, 'add_label_to_conversation', label_name: 'квалифицирован')
        repeated = execute_sim(workspace, 'add_label_to_conversation', label_name: 'квалифицирован')
        second = execute_sim(workspace, 'add_label_to_conversation', label_name: 'поэтапная_оплата')
        unknown = execute_sim(workspace, 'add_label_to_conversation', label_name: 'несуществующая_метка')
        first_handoff = execute_sim(workspace, 'handoff', reason: 'Передаю инженеру ПТО')
        second_handoff = execute_sim(workspace, 'handoff', reason: 'Повторный вызов handoff')

        expect(first).to include('action' => 'add_label_to_conversation', 'already_applied' => false)
        expect(repeated).to include('action' => 'add_label_to_conversation', 'already_applied' => true)
        expect(second).to include('action' => 'add_label_to_conversation', 'already_applied' => false)
        expect(unknown).to include('action' => 'add_label_to_conversation', 'status' => 'label_not_found')
        expect(first_handoff).to include('action' => 'handoff', 'simulated' => true)
        expect(second_handoff).to include('action' => 'handoff', 'status' => 'already_requested')
        expect(workspace.scenario.data.dig('conversation', 'label_list')).to contain_exactly('квалифицирован', 'поэтапная_оплата')
      end
    end

    it 'adds and removes labels in Playground when the account has 37+ labels' do
      rows = (1..44).map { |index| { account: account, title: "метка_#{index}" } }
      rows << { account: account, title: 'запись_к_хирургу' }
      Label.create!(rows)

      session = Captain::Playground::Session.new(account: account, user: user, mode: 'workspace', isolated: true)
      session.with_lock do |workspace|
        workspace.activate_agent!(assistant)

        added = execute_sim(workspace, 'add_label_to_conversation', label_name: 'запись_к_хирургу')
        expect(added).to include('action' => 'add_label_to_conversation', 'already_applied' => false, 'labels' => ['запись_к_хирургу'])

        removed = execute_sim(workspace, 'remove_label_from_conversation', label_name: 'запись_к_хирургу')
        expect(removed).to include('action' => 'remove_label_from_conversation', 'labels' => [])
        expect(workspace.scenario.data.dig('conversation', 'label_list')).to eq([])
      end
    end
  end

  describe 'Fix #4: Scheduling::Resource public_display_name across all LLM scheduling surfaces' do
    let!(:service) { create(:scheduling_service, account: account, name: 'Профгигиена AirFlow', duration_min: 60, active: true) }
    let!(:resource) do
      create(
        :scheduling_resource,
        account: account, name: 'Валиева Айдана', specialty: 'Гигиенист', timezone: 'Asia/Almaty',
        slot_duration_min: 30, inherit_working_hours_from_account: false, active: true,
        custom_attributes: { 'medelement_specialist_code' => 'me-279', 'public_display_name' => 'Эльмира' }
      )
    end
    let!(:local_resource) do
      create(
        :scheduling_resource,
        account: account, name: 'Валиева Айдана Локал', specialty: 'Терапевт', timezone: 'Asia/Almaty',
        slot_duration_min: 30, inherit_working_hours_from_account: false, active: true,
        custom_attributes: { 'public_display_name' => 'Эльмира' }
      )
    end
    let(:tomorrow) { Time.current.in_time_zone('Asia/Almaty').to_date + 1.day }
    let(:day_start) { ActiveSupport::TimeZone['Asia/Almaty'].local(tomorrow.year, tomorrow.month, tomorrow.day, 9, 0) }
    let(:day_end) { ActiveSupport::TimeZone['Asia/Almaty'].local(tomorrow.year, tomorrow.month, tomorrow.day, 18, 0) }

    before do
      [resource, local_resource].each do |res|
        create(:scheduling_work_rule, account: account, resource: res, weekday: tomorrow.wday,
                                      start_minute: 540, end_minute: 1080, active: true)
      end
      create(:scheduling_service_price, account: account, resource: resource, service: service, price: 25_000, active: true)
    end

    it 'keeps resource.name intact for MIS sync & admin payload while matching ONLY Эльмира in ResourceSearchService' do
      expect(resource.name).to eq('Валиева Айдана')
      expect(Scheduling::PayloadBuilder.resource(resource)[:name]).to eq('Валиева Айдана')
      expect(JSON.generate(Scheduling::PayloadBuilder.public_resource(resource))).to include('Эльмира')
      expect(JSON.generate(Scheduling::PayloadBuilder.public_resource(resource))).not_to include('Валиева', 'Айдана')

      elmira_search = Scheduling::ResourceSearchService.new(account: account, query: 'Эльмира').perform
      expect(elmira_search[:resources].pluck(:id)).to include(resource.id, local_resource.id)
      expect(JSON.generate(elmira_search)).not_to include('Валиева', 'Айдана')
      expect(Scheduling::ResourceSearchService.new(account: account, query: 'Валиева').perform[:resources]).to be_empty
    end

    it 'exposes ONLY Эльмира across slot search, schedule, availability, and service search tools' do
      slots_payload = Scheduling::AvailableSlotSearchService.new(
        account: account, from: day_start, to: day_end, resource_ids: [local_resource.id]
      ).perform
      slots_tool = Captain::Tools::Account::SearchAvailableSlotsService.new(assistant, user: user, conversation: conversation)
      slots_tool.agent_scope = true
      compact_slots = slots_tool.execute(from: day_start.iso8601, to: day_end.iso8601, resource_ids: [local_resource.id])
      schedule_payload = Scheduling::ResourceScheduleService.new(resource: local_resource, from: day_start, to: day_end).perform
      availability_payload = Scheduling::ResourceAvailabilityQueryService.new(resource: local_resource, from: day_start, to: day_end).perform
      services_tool = Captain::Tools::Account::SearchSchedulingServicesService.new(assistant, user: user, conversation: conversation)
      services_tool.agent_scope = true
      services_json = services_tool.execute(queries: ['Профгигиена'])

      combined = [JSON.generate(slots_payload), compact_slots.to_s, JSON.generate(schedule_payload),
                  JSON.generate(availability_payload), services_json].join("\n")
      expect(combined).to include('Эльмира')
      expect(combined).not_to include('Валиева', 'Айдана')
      expect(schedule_payload.dig(:resource, :name)).to eq('Эльмира')
      expect(availability_payload.dig(:resource, :name)).to eq('Эльмира')
    end

    it 'exposes ONLY Эльмира across appointment results, list_my_appointments, and patient preload cards' do
      appointment = create(
        :scheduling_appointment,
        account: account, resource: resource, service: service, contact: contact, patient_contact: contact,
        starts_at: day_start + 1.hour, ends_at: day_start + 2.hours, duration_min: 60, status: 'scheduled'
      )

      agent_appt = Captain::Tools::Agent::AppointmentResult.success(appointment, action: 'create_appointment')
      tool_appt = Scheduling::ToolPayloadBuilder.appointment_payload(action: 'create_appointment', appointment: appointment)
      context_list = Captain::AppointmentContext.new(account: account, contact_id: contact.id).list(doctor: 'Эльмира')
      hidden_list = Captain::AppointmentContext.new(account: account, contact_id: contact.id).list(doctor: 'Валиева')
      appt_ctx = Captain::AppointmentContext.new(account: account, contact_id: contact.id)
      preload_text = [appt_ctx.block('summary', now: Time.current), appt_ctx.block('nearest', now: Time.current)].join("\n")

      combined = [JSON.generate(agent_appt), JSON.generate(tool_appt), JSON.generate(context_list), preload_text].join("\n")
      expect(combined).to include('Эльмира')
      expect(combined).not_to include('Валиева', 'Айдана')
      expect(context_list[:total]).to eq(1)
      expect(hidden_list[:total]).to eq(0)
    end
  end

  describe 'Fix #5: Playground synthetic create_appointment supports medelement_cabinet_code and caller patient identity' do
    let(:hook) { create(:integrations_hook, :medelement, account: account) }
    let!(:zangar) do
      create(
        :scheduling_resource,
        account: account, name: 'Балтабаев Зангар Серикбаевич', specialty: 'Хирург-стоматолог', timezone: 'Asia/Almaty',
        slot_duration_min: 30, active: true,
        custom_attributes: {
          'medelement_specialist_code' => 'spec-274',
          'medelement_cabinets' => [{ 'companyCabinetCode' => '84791382874815', 'cabinetName' => 'Хирургия 1' }]
        }
      )
    end
    let!(:elmira) do
      create(
        :scheduling_resource,
        account: account, name: 'Валиева Айдана', specialty: 'Гигиенист', timezone: 'Asia/Almaty',
        slot_duration_min: 60, active: true,
        custom_attributes: {
          'medelement_specialist_code' => 'spec-279',
          'public_display_name' => 'Эльмира',
          'medelement_cabinets' => [{ 'companyCabinetCode' => '84791382874815', 'cabinetName' => 'Кабинет гигиены' }]
        }
      )
    end
    let(:target_date) { Time.current.in_time_zone('Asia/Almaty').to_date + 2.days }
    let(:slot_start) { ActiveSupport::TimeZone['Asia/Almaty'].local(target_date.year, target_date.month, target_date.day, 11, 0) }

    before do
      hook
      create(
        :crm_field_definition,
        account: account, entity_kind: 'appointment', key: 'visit_source',
        label: 'Источник визита', field_type: 'text', required: false, active: true
      )
      [zangar, elmira].each do |res|
        Integrations::Medelement::SpecialistWorkRulesSyncService.new(account: account).perform(res)
        Integrations::Medelement::ScheduleDay.create!(
          account: account, hook: hook, resource: res,
          specialist_code: res.custom_attributes['medelement_specialist_code'],
          date: target_date, status: 'confirmed', source_checked_at: Time.current,
          windows: [{ start_minute: 600, end_minute: 840 }]
        )
      end
    end

    it 'books simulated appointments with medelement_cabinet_code, omitted service_id, and caller-matching patient' do
      session = Captain::Playground::Session.new(account: account, user: user, mode: 'workspace', isolated: true)

      session.with_lock do |workspace|
        workspace.activate_agent!(assistant)
        workspace.set_permissions!(read: true, write: false)
        real_reader = Captain::Playground::RealToolExecutor.new(workspace)

        slots_raw = real_reader.execute(
          'search_available_slots',
          { from: slot_start.beginning_of_day.iso8601, to: slot_start.end_of_day.iso8601, resource_ids: [zangar.id.to_s, elmira.id.to_s] }
        )
        expect(slots_raw.to_s).to include('Эльмира')
        expect(slots_raw.to_s).not_to include('Валиева', 'Айдана')

        execute_sim(
          workspace, 'update_my_contact',
          first_name: 'Динара', last_name: 'Ахметова', middle_name: 'Маратқызы', iin: '920415400128', birth_date: '1992-04-15'
        )

        elmira_booking = execute_sim(
          workspace, 'create_appointment',
          resource_id: elmira.id, starts_at: slot_start.strftime('%Y-%m-%dT%H:%M'), duration_min: 60,
          patient: { first_name: 'Динара', last_name: 'Ахметова', middle_name: 'Маратқызы', birth_date: '1992-04-15' },
          custom_attributes: { 'medelement_cabinet_code' => '84791382874815' }
        )
        zangar_booking = execute_sim(
          workspace, 'create_appointment',
          resource_id: zangar.id, starts_at: (slot_start + 30.minutes).strftime('%Y-%m-%dT%H:%M'), duration_min: 30,
          custom_attributes: { 'medelement_cabinet_code' => '84791382874815' }
        )

        expect(elmira_booking).to include('success' => true, 'doctor_name' => 'Эльмира')
        expect(elmira_booking.dig('appointment', 'client_name')).to eq('Динара Ахметова Маратқызы')
        expect(elmira_booking.dig('appointment', 'custom_attributes', 'medelement_cabinet_code')).to eq('84791382874815')
        expect(zangar_booking['success']).to be(true)
        expect(zangar_booking.dig('appointment', 'custom_attributes', 'medelement_cabinet_code')).to eq('84791382874815')
      end
    end

    it 'still rejects wrong medelement_cabinet_code values and unknown custom_attributes keys' do
      session = Captain::Playground::Session.new(account: account, user: user, mode: 'workspace', isolated: true)

      session.with_lock do |workspace|
        workspace.activate_agent!(assistant)
        workspace.set_permissions!(read: true, write: false)
        Captain::Playground::RealToolExecutor.new(workspace).execute(
          'search_available_slots',
          { from: slot_start.beginning_of_day.iso8601, to: slot_start.end_of_day.iso8601, resource_ids: [zangar.id.to_s] }
        )

        bad_cabinet_booking = execute_sim(
          workspace, 'create_appointment',
          resource_id: zangar.id, starts_at: (slot_start + 30.minutes).strftime('%Y-%m-%dT%H:%M'), duration_min: 30,
          custom_attributes: { 'medelement_cabinet_code' => '99999999999999' }
        )
        bad_field_booking = execute_sim(
          workspace, 'create_appointment',
          resource_id: zangar.id, starts_at: (slot_start + 30.minutes).strftime('%Y-%m-%dT%H:%M'), duration_min: 30,
          custom_attributes: { 'medelement_cabinet_code' => '84791382874815', 'nonexistent_field' => 'bad' }
        )

        expect(bad_cabinet_booking).to include('success' => false, 'reason' => 'validation_error')
        expect(bad_field_booking).to include('success' => false, 'reason' => 'validation_error')
      end
    end

    it 'P1-7: never merges a child/namesake with birth_date 2015-01-01 onto caller card with medelement_birth_date 1980-01-01' do
      session = Captain::Playground::Session.new(account: account, user: user, mode: 'workspace', isolated: true)

      session.with_lock do |workspace|
        workspace.activate_agent!(assistant)
        workspace.set_permissions!(read: true, write: false)
        caller_record = workspace.scenario.data['contacts'].first
        caller_record['name'] = 'Серик'
        caller_record['last_name'] = 'Ахметов'
        caller_record['custom_attributes'] = { 'medelement_birth_date' => '1980-01-01' }

        Captain::Playground::RealToolExecutor.new(workspace).execute(
          'search_available_slots',
          { from: slot_start.beginning_of_day.iso8601, to: slot_start.end_of_day.iso8601, resource_ids: [zangar.id.to_s] }
        )

        booking = execute_sim(
          workspace, 'create_appointment',
          resource_id: zangar.id, starts_at: (slot_start + 30.minutes).strftime('%Y-%m-%dT%H:%M'), duration_min: 30,
          patient: { first_name: 'Серик', last_name: 'Ахметов', birth_date: '2015-01-01' },
          custom_attributes: { 'medelement_cabinet_code' => '84791382874815' }
        )

        expect(booking['success']).to be(true)
        caller_encoded_id = workspace.namespace.encode({ id: caller_record['id'] })[:id]
        expect(booking.dig('appointment', 'patient_contact_id')).not_to eq(caller_encoded_id)
        expect(caller_record['custom_attributes']).to eq({ 'medelement_birth_date' => '1980-01-01' })
      end
    end

    it 'P2-8 & P2-9: enforces strict cabinet validation and preserves cabinet on partial custom_attributes update' do
      empty_cab_doc = create(:scheduling_resource, account: account, name: 'Врач без кабинета', specialty: 'Терапевт', timezone: 'Asia/Almaty',
                                                   slot_duration_min: 30, active: true,
                                                   custom_attributes: { 'medelement_specialist_code' => 'spec-empty', 'medelement_cabinets' => [] })
      multi_cab_doc = create(:scheduling_resource, account: account, name: 'Врач двух кабинетов', specialty: 'Ортопед', timezone: 'Asia/Almaty',
                                                   slot_duration_min: 30, active: true,
                                                   custom_attributes: { 'medelement_specialist_code' => 'spec-multi',
                                                                        'medelement_cabinets' => [{ 'companyCabinetCode' => 'CAB-1' },
                                                                                                  { 'companyCabinetCode' => 'CAB-2' }] })
      [empty_cab_doc, multi_cab_doc].each do |res|
        Integrations::Medelement::SpecialistWorkRulesSyncService.new(account: account).perform(res)
        Integrations::Medelement::ScheduleDay.create!(account: account, hook: hook, resource: res, date: target_date, status: 'confirmed',
                                                      specialist_code: res.custom_attributes['medelement_specialist_code'],
                                                      source_checked_at: Time.current, windows: [{ start_minute: 600, end_minute: 840 }])
      end
      offered_start = (slot_start + 30.minutes).strftime('%Y-%m-%dT%H:%M')

      session = Captain::Playground::Session.new(account: account, user: user, mode: 'workspace', isolated: true)
      session.with_lock do |workspace|
        workspace.activate_agent!(assistant)
        workspace.set_permissions!(read: true, write: false)
        Captain::Playground::RealToolExecutor.new(workspace).execute(
          'search_available_slots',
          { from: slot_start.beginning_of_day.iso8601, to: slot_start.end_of_day.iso8601,
            resource_ids: [empty_cab_doc.id.to_s, multi_cab_doc.id.to_s] }
        )

        unknown_on_empty = execute_sim(workspace, 'create_appointment', resource_id: empty_cab_doc.id, starts_at: offered_start, duration_min: 30,
                                                                        custom_attributes: { 'medelement_cabinet_code' => 'UNKNOWN' })
        missing_on_multi = execute_sim(workspace, 'create_appointment', resource_id: multi_cab_doc.id, starts_at: offered_start, duration_min: 30)
        created = execute_sim(workspace, 'create_appointment', resource_id: multi_cab_doc.id, starts_at: offered_start, duration_min: 30,
                                                               custom_attributes: { 'medelement_cabinet_code' => 'CAB-2', 'visit_source' => 'wa' })
        updated = execute_sim(workspace, 'update_appointment', appointment_id: created.dig('appointment', 'id'),
                                                               custom_attributes: { 'visit_source' => 'instagram' })

        expect(unknown_on_empty).to include('success' => false, 'reason' => 'validation_error')
        expect(missing_on_multi).to include('success' => false, 'reason' => 'validation_error')
        expect(created['success']).to be(true)
        expect(updated['success']).to be(true)
        expect(updated.dig('appointment', 'custom_attributes')).to include('medelement_cabinet_code' => 'CAB-2', 'visit_source' => 'instagram')
      end
    end

    it 'P2-6 & P2-7: overlays live public_display_name on persisted session snapshots and preserves service_ids/services on partial updates' do
      doc = create(:scheduling_resource, account: account, name: 'Валиева Айдана', specialty: 'Гигиенист', timezone: 'Asia/Almaty',
                                         slot_duration_min: 60, active: true, custom_attributes: { 'public_display_name' => 'Эльмира' })
      hygiene_service = create(:scheduling_service, account: account, name: 'Профгигиена AirFlow', duration_min: 60, active: true)
      create(:scheduling_work_rule, resource: doc, weekday: slot_start.wday, start_minute: 0, end_minute: 1440)
      create(:scheduling_service_price, account: account, service: hygiene_service, resource: doc, price: 15_000, active: true)

      saved_id = nil
      created_apt_id = nil
      session = Captain::Playground::Session.new(account: account, user: user, mode: 'workspace', isolated: true)
      session.with_lock do |workspace|
        saved_id = workspace.id
        workspace.activate_agent!(assistant)
        workspace.set_permissions!(read: true, write: false)
        created = execute_sim(
          workspace, 'create_appointment',
          resource_id: doc.id, service_id: hygiene_service.id, starts_at: slot_start.iso8601, duration_min: 60,
          custom_attributes: { 'medelement_cabinet_code' => 'CAB-ELM', 'visit_source' => 'wa' }
        )
        created_apt_id = created.dig('appointment', 'id')
        workspace.scenario.data['appointments'].last['custom_attributes']['medelement_birth_date'] = '1992-05-14'
        updated = execute_sim(
          workspace, 'update_appointment',
          appointment_id: created_apt_id, custom_attributes: { 'visit_source' => 'instagram' }
        )
        custom_attrs = updated.dig('appointment', 'custom_attributes')
        expect(custom_attrs).to include(
          'medelement_cabinet_code' => 'CAB-ELM', 'medelement_birth_date' => '1992-05-14', 'visit_source' => 'instagram'
        )
        expect(custom_attrs['service_ids']).to be_present
        expect(custom_attrs['services']).to contain_exactly(include('name' => 'Профгигиена AirFlow', 'duration_min' => 60))

        local_res_id = workspace.data.dig('catalog_bindings', 'resources', doc.id.to_s)
        workspace.scenario.data['resources'].find { |item| item['id'] == local_res_id }['name'] = 'Валиева Айдана'
        workspace.save!
      end

      reloaded = Captain::Playground::Session.new(account: account, user: user, mode: 'workspace', session_id: saved_id)
      reloaded.with_lock do |workspace|
        payload_json = workspace.payload.to_json
        expect(payload_json).to include('Эльмира')
        expect(payload_json).not_to include('Валиева Айдана')
        card_result = execute_sim(workspace, 'get_appointment', appointment_id: created_apt_id)
        expect(card_result['doctor_name']).to eq('Эльмира')
      end
    end

    it 'P2-10 & P2-11: deduplicates case-variant labels (VIP vs vip) and rejects in_scope=false handoff in Playground' do
      create(:label, account: account, title: 'vip')
      session = Captain::Playground::Session.new(account: account, user: user, mode: 'workspace', isolated: true)

      session.with_lock do |workspace|
        workspace.activate_agent!(assistant)
        workspace.scenario.data['conversation']['status'] = 'pending'
        workspace.scenario.data['conversation']['label_list'] = ['VIP']

        deduped = execute_sim(workspace, 'add_label_to_conversation', label_name: 'vip')
        expect(deduped).to include('already_applied' => true, 'labels' => ['VIP'])

        ctx = playground_context(workspace)
        ctx.context[:captain_v2_current_input] = 'Решите задачку по физике'
        denied_handoff = execute_sim(workspace, 'handoff', in_scope: false, reason: 'Off-topic')
        expect(denied_handoff).to include('success' => false, 'error' => 'Handoff requires a workspace-relevant request')
        expect(workspace.scenario.data.dig('conversation', 'status')).to eq('pending')
        expect(ctx.context[:pending_human_handoff]).to be_nil
        expect(ctx.context[Captain::Tools::HandoffTool::AUTHORIZED_CONTEXT_KEY]).to be_nil
      end
    end

    it 'P2-6: skips live Scheduling::Resource lookups when reloading a persisted session after read permission is revoked' do
      doc = create(:scheduling_resource, account: account, name: 'Валиева Айдана', specialty: 'Гигиенист', timezone: 'Asia/Almaty',
                                         slot_duration_min: 60, active: true, custom_attributes: { 'public_display_name' => 'Эльмира' })
      svc = create(:scheduling_service, account: account, name: 'Консультация', duration_min: 60, active: true)
      create(:scheduling_work_rule, resource: doc, weekday: slot_start.wday, start_minute: 0, end_minute: 1440)
      create(:scheduling_service_price, account: account, service: svc, resource: doc, price: 10_000, active: true)

      saved_id = nil
      session = Captain::Playground::Session.new(account: account, user: user, mode: 'workspace', isolated: true)
      session.with_lock do |workspace|
        saved_id = workspace.id
        workspace.activate_agent!(assistant)
        workspace.set_permissions!(read: true, write: false)
        execute_sim(workspace, 'create_appointment', resource_id: doc.id, service_id: svc.id, starts_at: slot_start.iso8601, duration_min: 60)
        workspace.set_permissions!(read: false, write: false)
        workspace.save!
      end

      doc.update!(custom_attributes: { 'public_display_name' => 'Новое Имя После Отзыва' })
      expect(Scheduling::Resource).not_to receive(:where)

      reloaded = Captain::Playground::Session.new(account: account, user: user, mode: 'workspace', session_id: saved_id)
      reloaded.with_lock do |workspace|
        payload_json = workspace.payload.to_json
        expect(payload_json).to include('Эльмира')
        expect(payload_json).not_to include('Новое Имя После Отзыва')
      end
    end

    it 'P2-7: creates and updates simulated multi-service appointments via service_ids without explicit service_id' do
      doc = create(:scheduling_resource, account: account, name: 'Оспанов Марат', specialty: 'Терапевт', timezone: 'Asia/Almaty',
                                         slot_duration_min: 30, active: true)
      svc_one = create(:scheduling_service, account: account, name: 'Первичный осмотр', duration_min: 30, active: true)
      svc_two = create(:scheduling_service, account: account, name: 'ЭКГ с расшифровкой', duration_min: 45, active: true)
      create(:scheduling_work_rule, resource: doc, weekday: slot_start.wday, start_minute: 0, end_minute: 1440)
      create(:scheduling_service_price, account: account, service: svc_one, resource: doc, price: 12_000, active: true)
      create(:scheduling_service_price, account: account, service: svc_two, resource: doc, price: 8_000, active: true)

      session = Captain::Playground::Session.new(account: account, user: user, mode: 'workspace', isolated: true)
      session.with_lock do |workspace|
        workspace.activate_agent!(assistant)
        workspace.set_permissions!(read: true, write: false)

        created = execute_sim(
          workspace, 'create_appointment',
          resource_id: doc.id, service_ids: [svc_one.id, svc_two.id], starts_at: slot_start.iso8601
        )
        expect(created['success']).to be(true)
        local_one = workspace.data.dig('catalog_bindings', 'services', svc_one.id.to_s)
        local_two = workspace.data.dig('catalog_bindings', 'services', svc_two.id.to_s)
        raw_created = workspace.scenario.data['appointments'].last
        expect(raw_created).to include('service_id' => local_one, 'duration_min' => 75)
        expect(raw_created.dig('custom_attributes', 'service_ids')).to eq([local_one, local_two])

        updated = execute_sim(
          workspace, 'update_appointment',
          appointment_id: created.dig('appointment', 'id'), service_ids: [svc_two.id]
        )
        expect(updated['success']).to be(true)
        expect(raw_created).to include('service_id' => local_two, 'duration_min' => 45)
        expect(raw_created.dig('custom_attributes', 'service_ids')).to eq([local_two])
        expect(updated.dig('appointment', 'custom_attributes', 'services').pluck('name')).to eq(['ЭКГ с расшифровкой'])
      end
    end

    it 'P2-7 (R4): deduplicates repeated service_ids before summing duration so a 20-minute service passed twice yields 20 minutes' do
      doc = create(:scheduling_resource, account: account, name: 'Ким Артур', specialty: 'ЛОР', timezone: 'Asia/Almaty',
                                         slot_duration_min: 20, active: true)
      svc = create(:scheduling_service, account: account, name: 'Промывание миндалин', duration_min: 20, active: true)
      create(:scheduling_work_rule, resource: doc, weekday: slot_start.wday, start_minute: 0, end_minute: 1440)
      create(:scheduling_service_price, account: account, service: svc, resource: doc, price: 9_000, active: true)

      live_apt = Scheduling::Appointments::UpsertService.new(
        account: account, actor: user,
        params: {
          contact_id: contact.id, resource_id: doc.id, service_ids: [svc.id, svc.id],
          starts_at: (slot_start + 3.hours).iso8601
        }
      ).perform
      expect(live_apt.duration_min).to eq(20)

      session = Captain::Playground::Session.new(account: account, user: user, mode: 'workspace', isolated: true)
      session.with_lock do |workspace|
        workspace.activate_agent!(assistant)
        workspace.set_permissions!(read: true, write: false)

        created = execute_sim(
          workspace, 'create_appointment',
          resource_id: doc.id, service_ids: [svc.id, svc.id], starts_at: slot_start.iso8601
        )
        expect(created['success']).to be(true)
        local_svc = workspace.data.dig('catalog_bindings', 'services', svc.id.to_s)
        raw_apt = workspace.scenario.data['appointments'].last
        expect(raw_apt['duration_min']).to eq(live_apt.duration_min)
        expect(raw_apt.dig('custom_attributes', 'service_ids')).to eq([local_svc])
        updated = execute_sim(
          workspace, 'update_appointment',
          appointment_id: created.dig('appointment', 'id'), service_ids: [svc.id, svc.id]
        )
        expect(updated.dig('appointment', 'duration_min')).to eq(20)
      end
    end
  end
end

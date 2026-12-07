require 'rails_helper'

# The booking search answers the whole chain of a booking question in one call: the services of the request, their specialists and the
# nearest free times. It has no matching, availability or rule of its own, so the specs compare its answer with the answers of the
# three tools it arranges and check the limits that keep the answer small. All data is synthetic.
RSpec.describe Captain::Tools::Account::SearchBookingOptionsService do
  include ActiveSupport::Testing::TimeHelpers

  # Tuesday, 21 April 2026, 12:00 in Almaty; the specialists receive Monday to Friday 09:00-18:00 every 30 minutes.
  let(:now) { Time.zone.parse('2026-04-21 12:00:00 +0500') }
  let(:account) { create(:account) }
  let(:assistant) { create(:captain_assistant, account: account) }
  let(:inbox) { create(:inbox, account: account, timezone: 'Asia/Almaty') }
  let(:contact) { create(:contact, account: account) }
  let(:conversation) { create(:conversation, account: account, inbox: inbox, contact: contact) }
  let(:run_context) { Captain::Runtime::RunContext.new({ state: { conversation: { id: conversation.id, display_id: conversation.display_id } } }) }
  let(:tool_context) { Captain::Runtime::ToolContext.new(run_context: run_context) }

  around { |example| travel_to(now) { example.run } }

  before do
    account.enable_features!('scheduling')
    stub_embedder(account, 'терапевт' => unit_vector(0), 'узи' => unit_vector(4), 'ЭКГ' => unit_vector(6), 'рентген' => unit_vector(8),
                           'нет такой' => unit_vector(20))
  end

  # The call of the patient agent: the adapter of the registry builds the tool with the patient scope of the conversation.
  def call(tool_id, **arguments)
    Captain::Tools::Agent::AccountToolAdapter.new(assistant, tool_id: tool_id).execute(tool_context, **arguments)
  end

  def doctor(name, **attributes)
    create(:scheduling_resource, account: account, name: name, timezone: 'Asia/Almaty', **attributes).tap do |resource|
      (1..5).each do |weekday|
        create(:scheduling_work_rule, resource: resource, account: account, weekday: weekday, start_minute: 9 * 60, end_minute: 18 * 60)
      end
    end
  end

  def service(name, axis, similarity = 0.95, **attributes)
    create(:scheduling_service, account: account, name: name, **attributes).tap { |record| index_service(record, vector_at(axis, similarity)) }
  end

  def link(service, resource, price = service.base_price)
    create(:scheduling_service_price, account: account, service: service, resource: resource, price: price)
  end

  def search(**arguments)
    JSON.parse(call('search_booking_options', **arguments))
  end

  def wrapped_call(**arguments)
    context = Captain::Runtime::RunContext.new(
      { state: { account_id: account.id, conversation: { id: conversation.id, display_id: conversation.display_id } } }
    )
    adapter = Captain::Tools::Agent::AccountToolAdapter.new(assistant, tool_id: 'search_booking_options')
    Captain::Runtime::ToolWrapper.new(adapter, context).call(arguments)
  end

  describe 'one request' do
    let!(:aigerim) { doctor('Асланова Айгерим') }
    let!(:dinara) { doctor('Бекова Динара') }
    let!(:visit) { service('Консультация терапевта', 0, base_price: 15_000, duration_min: 30) }

    before do
      link(visit, aigerim)
      link(visit, dinara, 18_000)
    end

    it 'gives the candidates of the service search, then the free times of the specialists of the best candidate' do
      answer = search(services: ['терапевт'], from: '2026-04-22', to: '2026-04-23')
      result = answer['results'].first

      expect(result).to include('query' => 'терапевт', 'status' => 'found', 'slots_service_id' => visit.id)
      expect(result['services']).to eq(
        [{ 'id' => visit.id, 'name' => 'Консультация терапевта', 'price' => 15_000, 'duration_min' => 30,
           'doctors' => ["#{aigerim.id} Асланова Айгерим", "#{dinara.id} Бекова Динара (18000)"], 'score' => 0.95 }]
      )
      expect(result['days'].pluck('resource_id', 'name', 'date')).to contain_exactly(
        [aigerim.id, 'Асланова Айгерим', '2026-04-22'], [dinara.id, 'Бекова Динара', '2026-04-22']
      )
      expect(result['days'].first['times']).to eq(%w[09:00 11:00 13:00 15:00 17:30])
    end

    it 'is the answer of search_available_slots for the same service and range, not another availability' do
      direct = JSON.parse(call('search_available_slots', from: '2026-04-22', to: '2026-04-24', service_id: visit.id, limit: 31))
      answer = search(services: ['терапевт'], from: '2026-04-22', to: '2026-04-24')

      expect(answer['results'].first['days']).to eq(direct['days'])
      expect(answer['results'].first).to include('duration_min' => direct['duration_min'], 'total' => direct['total'])
    end

    it 'offers no time after the last booking time of the clinic' do
      account.update!(scheduling_last_booking_time: '11:00')

      times = search(services: ['терапевт'], from: '2026-04-22', to: '2026-04-23')['results'].first['days'].flat_map { |day| day['times'] }

      expect(times).not_to be_empty
      expect(times).to all(be <= '11:00')
    end

    it 'never offers a time that has passed: a range that began earlier starts now' do
      days = search(services: ['терапевт'], from: '2026-04-21', to: '2026-04-22')['results'].first['days']

      expect(days.pluck('date')).to all(eq('2026-04-21'))
      expect(days.flat_map { |day| day['times'] }).to all(be >= '12:00')
    end

    it 'searches the next 7 days from now when the call names no range, and says so' do
      answer = search(services: ['терапевт'])

      expect(answer['range']).to eq('from' => '2026-04-21T12:00:00+05:00', 'to' => '2026-04-28T12:00:00+05:00')
      expect(answer['results'].first['days'].pluck('date').uniq).to eq(%w[2026-04-21 2026-04-22])
      expect(answer['results'].first['more_days']).to eq(8)
    end

    it 'says once, for the whole answer, that the listed times are a sample, and not in every block' do
      answer = search(services: %w[терапевт], doctor: 'Асланова', from: '2026-04-22', to: '2026-04-23')

      expect(answer['times_note']).to eq(Captain::Tools::Agent::SlotsPayload::TIMES_NOTE)
      expect(answer['results'].first).not_to have_key('times_note')
      expect(answer['specialists']).not_to have_key('times_note')
    end

    it 'is one compact JSON line' do
      expect(call('search_booking_options', services: ['терапевт'])).not_to include("\n")
    end

    it 'tells the nearest free days of the following week when the range has none, as search_available_slots does' do
      answer = search(services: ['терапевт'], from: '2026-04-25', to: '2026-04-26')

      expect(answer['results'].first).to include('total' => 0, 'days' => [])
      expect(answer['results'].first['next_available'].first).to include('date' => '2026-04-27')
    end
  end

  describe 'several services' do
    let!(:aigerim) { doctor('Асланова Айгерим') }
    let!(:ultrasound_doctor) { doctor('Сеитова Алия') }
    let!(:visit) { service('Консультация терапевта', 0, base_price: 15_000) }
    let!(:ultrasound) { service('УЗИ щитовидной железы', 4, base_price: 9000, duration_min: 20) }

    before do
      link(visit, aigerim)
      link(ultrasound, ultrasound_doctor)
    end

    it 'searches the mentions in one request and gives the free times of each service with its own specialists' do
      embedder = stub_embedder(account, 'терапевт' => unit_vector(0), 'узи' => unit_vector(4))

      results = search(services: %w[терапевт узи], from: '2026-04-22', to: '2026-04-23')['results']

      expect(embedder).to have_received(:get_embeddings).once
      expect(results.pluck('slots_service_id')).to eq([visit.id, ultrasound.id])
      expect(results.map { |result| result['days'].pluck('name') }).to eq([['Асланова Айгерим'], ['Сеитова Алия']])
    end

    it 'searches the free times of a service once when two mentions found it' do
      stub_embedder(account, 'терапевт' => unit_vector(0), 'врач' => unit_vector(0))
      allow(Scheduling::CompleteSlotSearchService).to receive(:new).and_call_original

      results = search(services: %w[терапевт врач], from: '2026-04-22', to: '2026-04-23')['results']

      expect(results.pluck('slots_service_id')).to eq([visit.id, visit.id])
      expect(results.first['days']).to eq(results.last['days'])
      expect(Scheduling::CompleteSlotSearchService).to have_received(:new).once
    end

    it 'says that a mention is not in the catalog and searches no time for it' do
      results = search(services: ['терапевт', 'нет такой'])['results']

      expect(results.last).to eq('query' => 'нет такой', 'status' => 'not_in_catalog')
    end

    it 'gives free times to the first three services only; the others are listed without them' do
      stub_embedder(account, 'терапевт' => unit_vector(0), 'узи' => unit_vector(4), 'ЭКГ' => unit_vector(6), 'рентген' => unit_vector(8))
      ecg = service('ЭКГ', 6)
      xray = service('Рентген', 8)
      link(ecg, aigerim)
      link(xray, aigerim)

      results = search(services: %w[терапевт узи ЭКГ рентген], from: '2026-04-22', to: '2026-04-23')['results']

      expect(results.map { |result| result['slots_status'] }).to eq([nil, nil, nil, 'not_searched'])
      expect(results.last['services'].first['id']).to eq(xray.id)
    end
  end

  describe 'a service without a recorded specialist' do
    let!(:lonely) { service('Консультация терапевта на дому', 0, base_price: 20_000) }

    it 'keeps the price and says that the specialist has to be chosen first, as search_available_slots does' do
      result = search(services: ['терапевт'])['results'].first

      expect(result['services'].first).to include('id' => lonely.id, 'price' => 20_000)
      expect(result).to include('slots_status' => 'specialist_required')
      expect(result['slots_note']).to include('search_scheduling_resources')
      expect(result).not_to have_key('days')
    end
  end

  describe 'a named specialist' do
    let!(:aigerim) { doctor('Асланова Айгерим', specialty: 'терапевт') }
    let!(:dinara) { doctor('Бекова Динара', specialty: 'терапевт') }
    let!(:visit) { service('Консультация терапевта', 0, base_price: 15_000) }

    before do
      doctor('Сеитов Ерлан', specialty: 'хирург')
      link(visit, aigerim)
      link(visit, dinara)
    end

    it 'gives the specialist and her free times alone, found by the specialist search' do
      answer = search(doctor: 'Асланова', from: '2026-04-22', to: '2026-04-23')

      expect(answer).not_to have_key('results')
      expect(answer['specialists']).to include('search_status' => 'candidate', 'total_count' => 1)
      expect(answer['specialists']['resources'].pluck('id')).to eq([aigerim.id])
      expect(answer['specialists']['days'].pluck('resource_id')).to eq([aigerim.id])
    end

    it 'gives the free times of every specialist of a specialty' do
      answer = search(doctor: 'терапевт', from: '2026-04-22', to: '2026-04-23')

      expect(answer['specialists']['days'].pluck('resource_id')).to contain_exactly(aigerim.id, dinara.id)
    end

    it 'searches only that specialist for each service when both are given' do
      answer = search(services: ['терапевт'], doctor: 'Бекова', from: '2026-04-22', to: '2026-04-23')

      expect(answer['results'].first['days'].pluck('resource_id')).to eq([dinara.id])
      expect(answer['specialists']).not_to have_key('days')
      expect(answer['specialists']['resources'].pluck('id')).to eq([dinara.id])
    end

    it 'searches no time of another specialist when the named one is not found' do
      answer = search(services: ['терапевт'], doctor: 'Несуществующая')

      expect(answer['specialists']).to include('total_count' => 0)
      expect(answer['results'].first).to include('slots_status' => 'specialist_not_found')
      expect(answer['results'].first).not_to have_key('days')
    end

    it 'narrows specialty matches to compatible doctors and keeps catalog prices on multi-service doctor mismatches' do
      ultrasound = service('УЗИ щитовидной железы', 4, base_price: 9000, duration_min: 20)
      ultrasound_doctor = doctor('Сеитова Алия', specialty: 'терапевт')
      link(ultrasound, ultrasound_doctor)

      specialty_answer = search(services: ['узи'], doctor: 'терапевт', from: '2026-04-22', to: '2026-04-23')
      expect(specialty_answer['results'].first['days'].pluck('resource_id').uniq).to eq([ultrasound_doctor.id])

      multi_answer = search(services: %w[узи терапевт], doctor: 'Асланова', from: '2026-04-22', to: '2026-04-23')
      expect(multi_answer['results'].first).to include(
        'slots_status' => 'service_resource_mismatch',
        'eligible_resources' => [{ 'id' => ultrasound_doctor.id, 'name' => 'Сеитова Алия' }]
      )
      expect(multi_answer['results'].first['services'].first['price']).to eq(9000)
      expect(multi_answer['results'].second['days'].pluck('resource_id')).to eq([aigerim.id])
    end

    it 'still gives a named specialist\'s availability when the service is not in the catalog' do
      answer = search(services: ['нет такой'], doctor: 'Асланова', from: '2026-04-22', to: '2026-04-23')

      expect(answer['results'].first).to include('status' => 'not_in_catalog')
      expect(answer['specialists']['days'].pluck('resource_id')).to eq([aigerim.id])
    end
  end

  describe 'the size of the answer' do
    let!(:visit) { service('Консультация терапевта', 0) }
    let!(:doctors) { Array.new(6) { |index| doctor("Врач #{index + 1}") } }

    before { doctors.each { |resource| link(visit, resource) } }

    it 'lists the first four specialists with two days each and counts the rest' do
      result = search(services: ['терапевт'], from: '2026-04-22', to: '2026-04-25')['results'].first

      expect(result['days'].size).to eq(8)
      expect(result['days'].pluck('resource_id').uniq.size).to eq(4)
      expect(result['doctors_not_shown']).to eq(2)
      expect(result['more_days']).to eq(4)
      expect(result['total_matching_specialists']).to eq(6)
      expect(result['checked_specialists']).to eq(6)
    end
  end

  describe 'specialty completeness beyond four alphabetical specialists and clinic priority' do
    let!(:gynecologists) do
      Array.new(13) do |index|
        label = format('%<num>02d', num: index + 1)
        resource = create(:scheduling_resource, account: account, name: "Врач #{label} Гинеколог", specialty: 'акушер-гинеколог',
                                                timezone: 'Asia/Almaty')
        end_minute = index < 4 ? 13 * 60 : 18 * 60
        create(:scheduling_work_rule, resource: resource, account: account, weekday: 3, start_minute: 9 * 60, end_minute: end_minute)
        resource
      end
    end

    it 'checks all 13 matching specialists so doctors with afternoon slots are never crowded out by the first four alphabetical doctors' do
      block = search(doctor: 'акушер-гинеколог', from: '2026-04-22T14:00', to: '2026-04-23')['specialists']

      expect(block['total_matching_specialists']).to eq(13)
      expect(block['checked_specialists']).to eq(13)
      expect(block['days'].pluck('resource_id')).to eq(gynecologists[4..7].map(&:id))
      expect(block['doctors_not_shown']).to eq(5)
      expect(block['resources'].size).to eq(6)
      expect(block['resources'].first(4).pluck('id')).to eq(gynecologists[4..7].map(&:id))
    end

    it 'batch-preloads scheduling rules and appointments without N+1 queries across all 13 specialists' do
      queries = []
      subscriber = lambda do |_name, _start, _finish, _id, payload|
        next if payload[:name] == 'SCHEMA' || payload[:cached]

        queries << payload[:sql]
      end

      ActiveSupport::Notifications.subscribed(subscriber, 'sql.active_record') do
        search(doctor: 'акушер-гинеколог', from: '2026-04-22T14:00', to: '2026-04-23')
      end

      expect(queries.count { |sql| sql.include?('scheduling_work_rules') }).to be <= 2
      expect(queries.count { |sql| sql.include?('scheduling_appointments') }).to be <= 2
    end

    it 'ranks priority_resource_ids and preferred_doctors first when available and falls back cleanly when priority doctors have no slots' do
      preferred_available = gynecologists[11]
      preferred_second = gynecologists[9]
      preferred_busy = gynecologists[0]

      by_ids = search(
        doctor: 'акушер-гинеколог', from: '2026-04-22T14:00', to: '2026-04-23',
        priority_resource_ids: [preferred_busy.id, preferred_available.id, preferred_second.id]
      )['specialists']
      expect(by_ids['days'].first(2).pluck('resource_id')).to eq([preferred_available.id, preferred_second.id])
      expect(by_ids['days'].pluck('resource_id')).not_to include(preferred_busy.id)

      by_names = search(
        doctor: 'акушер-гинеколог', from: '2026-04-22T14:00', to: '2026-04-23',
        preferred_doctors: ['Врач 01', 'Врач 12']
      )['specialists']
      expect(by_names['days'].first['resource_id']).to eq(preferred_available.id)

      only_busy = search(
        doctor: 'акушер-гинеколог', from: '2026-04-22T14:00', to: '2026-04-23',
        priority_resource_ids: [preferred_busy.id]
      )['specialists']
      expect(only_busy['days'].pluck('resource_id')).to eq(gynecologists[4..7].map(&:id))
    end
  end

  describe 'ToolWrapper argument validation and priority handling (P1 #2)' do
    let!(:five_doctors) do
      Array.new(5) do |index|
        doctor("Доктор 0#{index + 1} Терапевт", specialty: 'терапевт')
      end
    end

    it 'accepts integer, string, and mixed IDs/names through ToolWrapper and ranks prioritized specialists first' do
      first_doc = five_doctors.first
      last_doc = five_doctors.last

      by_int = JSON.parse(wrapped_call(doctor: 'терапевт', from: '2026-04-22', to: '2026-04-23', priority_resource_ids: [last_doc.id]))
      expect(by_int.dig('specialists', 'days').first['resource_id']).to eq(last_doc.id)

      by_str = JSON.parse(wrapped_call(doctor: 'терапевт', from: '2026-04-22', to: '2026-04-23', priority_resource_ids: [last_doc.id.to_s]))
      expect(by_str.dig('specialists', 'days').first['resource_id']).to eq(last_doc.id)

      by_mixed_ids = JSON.parse(
        wrapped_call(doctor: 'терапевт', from: '2026-04-22', to: '2026-04-23', priority_resource_ids: [last_doc.id, first_doc.id.to_s])
      )
      expect(by_mixed_ids.dig('specialists', 'days').first(2).pluck('resource_id')).to eq([last_doc.id, first_doc.id])

      by_mixed_preferred = JSON.parse(
        wrapped_call(doctor: 'терапевт', from: '2026-04-22', to: '2026-04-23', preferred_doctors: [last_doc.id, first_doc.name])
      )
      expect(by_mixed_preferred.dig('specialists', 'days').first(2).pluck('resource_id')).to eq([last_doc.id, first_doc.id])

      with_garbage_strings = JSON.parse(
        wrapped_call(doctor: 'терапевт', from: '2026-04-22', to: '2026-04-23', priority_resource_ids: ['invalid', '0', last_doc.id])
      )
      expect(with_garbage_strings.dig('specialists', 'days').first['resource_id']).to eq(last_doc.id)
    end

    it 'rejects non-positive numeric IDs, booleans, and objects cleanly at ToolWrapper validation' do
      [
        { priority_resource_ids: [0] },
        { priority_resource_ids: [-1] },
        { priority_resource_ids: [true] },
        { priority_resource_ids: [{ id: five_doctors.last.id }] },
        { preferred_doctors: [0] },
        { preferred_doctors: [true] },
        { preferred_doctors: [{ name: five_doctors.first.name }] }
      ].each do |invalid_arg|
        raw = wrapped_call(doctor: 'терапевт', from: '2026-04-22', to: '2026-04-23', **invalid_arg)
        expect(raw).to start_with('ERROR:')
        expect(raw).to include('Invalid tool arguments')
      end
    end
  end

  describe 'more than 50 matching specialists with out-of-page priority (P1 #1 and P1 #3)' do
    it 'sanitizes priority specialist cards beyond 50 through CatalogPayload.resource without leaking admin fields' do
      doctors = Array.new(55) do |index|
        num = format('%<n>02d', n: index + 1)
        attrs = index == 50 ? { custom_attributes: { 'secret_marker' => 'DO_NOT_LEAK', 'internal_compensation_rate' => '99999' } } : {}
        resource = create(:scheduling_resource, account: account, name: "QA Doctor #{num}", specialty: 'гинеколог',
                                                timezone: 'Asia/Almaty', **attrs)
        if [48, 50].include?(index)
          create(:scheduling_work_rule, resource: resource, account: account, weekday: 3, start_minute: 10 * 60, end_minute: 11 * 60)
        end
        resource
      end
      doc51 = doctors[50]
      doc49 = doctors[48]
      allowed_keys = %w[id name specialty active best_match cabinets]

      [
        { preferred_doctors: ['QA Doctor 51'] },
        { priority_resource_ids: [doc51.id] },
        { priority_resource_ids: [doc51.id.to_s] }
      ].each do |priority_args|
        raw = wrapped_call(doctor: 'гинеколог', from: '2026-04-22T10:00', to: '2026-04-22T10:30', **priority_args)
        payload = JSON.parse(raw)
        block = payload.fetch('specialists')

        expect(block['days'].pluck('resource_id')).to eq([doc51.id, doc49.id])
        expect(block['resources'].first['id']).to eq(doc51.id)
        doc51_card = block['resources'].find { |card| card['id'] == doc51.id }
        doc49_card = block['resources'].find { |card| card['id'] == doc49.id }
        expect(doc51_card.keys).to match_array(doc49_card.keys)
        expect(block['resources'].flat_map(&:keys).uniq - allowed_keys).to be_empty
        expect(raw).not_to include('DO_NOT_LEAK', '99999', 'custom_attributes', 'user_id', 'account_id')
      end
    end

    it 'does not evict the only free specialist at position 50 when a busy specialist at position 51 is prioritized' do
      doctors = Array.new(55) do |index|
        num = format('%<n>02d', n: index + 1)
        resource = create(:scheduling_resource, account: account, name: "Врач #{num} Гинеколог", specialty: 'акушер-гинеколог',
                                                timezone: 'Asia/Almaty')
        if index == 49
          create(:scheduling_work_rule, resource: resource, account: account, weekday: 3, start_minute: 10 * 60, end_minute: (10 * 60) + 30)
        end
        resource
      end
      doc50 = doctors[49]
      doc51 = doctors[50]

      baseline = JSON.parse(wrapped_call(doctor: 'акушер-гинеколог', from: '2026-04-22T10:00', to: '2026-04-22T10:00'))['specialists']
      expect(baseline).to include('total' => 1, 'total_matching_specialists' => 55, 'checked_specialists' => 50,
                                  'specialists_not_checked' => 5, 'has_more' => true)
      expect(baseline['days'].pluck('resource_id')).to eq([doc50.id])

      [
        { preferred_doctors: ['Врач 51'] },
        { priority_resource_ids: [doc51.id] },
        { priority_resource_ids: [doc51.id.to_s] }
      ].each do |priority_args|
        queries = []
        subscriber = lambda do |_name, _start, _finish, _id, payload|
          queries << payload[:sql] unless payload[:name] == 'SCHEMA' || payload[:cached]
        end

        block = nil
        ActiveSupport::Notifications.subscribed(subscriber, 'sql.active_record') do
          block = JSON.parse(
            wrapped_call(doctor: 'акушер-гинеколог', from: '2026-04-22T10:00', to: '2026-04-22T10:00', **priority_args)
          )['specialists']
        end

        expect(block).to include('total' => 1, 'total_matching_specialists' => 55, 'checked_specialists' => 51,
                                 'specialists_not_checked' => 4, 'has_more' => true)
        expect(block['days'].pluck('resource_id')).to eq([doc50.id])
        expect(queries.count { |sql| sql.include?('scheduling_work_rules') }).to be <= 2
        expect(queries.count { |sql| sql.include?('scheduling_appointments') }).to be <= 2
      end
    end
  end

  describe 'a call that cannot be answered' do
    it 'is a failure the agent can fix when it names neither services nor a specialist' do
      output = call('search_booking_options')

      expect(Captain::ToolResult.error?(output)).to be(true)
      expect(Captain::ToolResult.render(output)).to include('QUERY_REQUIRED')
      expect(Captain::ToolResult.normalize(output).dig(:audit, :failure_metadata, :error_code)).to eq('query_required')
      expect(Captain::Runtime::ToolFailure.technical?(output)).to be(false)
    end

    it 'is a failure of the free-time search unchanged, for example a range that is too long' do
      create(:scheduling_service_price, account: account, service: service('Консультация терапевта', 0), resource: doctor('Врач'))

      output = call('search_booking_options', services: ['терапевт'], from: '2026-04-22', to: '2026-12-31')

      expect(Captain::ToolResult.error?(output)).to be(true)
      expect(Captain::ToolResult.render(output)).to include('INVALID_DATE_RANGE')
      expect(Captain::ToolResult.normalize(output).dig(:audit, :failure_metadata, :error_code)).to eq('invalid_date_range')
    end

    it 'is not available to staff or Copilot: it reads for the patient agent' do
      output = described_class.new(assistant, user: create(:user, account: account)).execute(services: ['терапевт'])

      expect(Captain::ToolResult.error?(output)).to be(true)
    end
  end

  describe 'MedElement stale near-horizon days' do
    let!(:hook) { create(:integrations_hook, :medelement, account: account) }
    let!(:medelement_doctor) do
      create(:scheduling_resource, account: account, name: 'Иванов Иван', timezone: 'Asia/Almaty',
                                   custom_attributes: {
                                     'medelement_specialist_code' => 'specialist-1',
                                     'medelement_cabinets' => [{ 'companyCabinetCode' => 'cabinet-1' }]
                                   })
    end
    let!(:visit) { service('Консультация терапевта', 0, base_price: 15_000, duration_min: 30) }

    before do
      Integrations::Medelement::SpecialistWorkRulesSyncService.new(account: account).perform(medelement_doctor)
      link(visit, medelement_doctor)
      [Date.new(2026, 4, 21), Date.new(2026, 4, 22)].each do |stale_date|
        Integrations::Medelement::ScheduleDay.create!(
          account: account, hook: hook, resource: medelement_doctor, specialist_code: 'specialist-1',
          date: stale_date, status: 'confirmed', source_checked_at: 6.hours.ago,
          windows: [{ start_minute: 14 * 60, end_minute: 16 * 60 }]
        )
      end
      [Date.new(2026, 4, 23), Date.new(2026, 4, 24)].each do |fresh_date|
        Integrations::Medelement::ScheduleDay.create!(
          account: account, hook: hook, resource: medelement_doctor, specialist_code: 'specialist-1',
          date: fresh_date, status: 'confirmed', source_checked_at: 2.hours.ago,
          windows: [{ start_minute: 14 * 60, end_minute: 16 * 60 }]
        )
      end
    end

    it 'recovers today and tomorrow slots via live refresh when MedElement responds' do
      client = instance_double(Integrations::Medelement::Client)
      allow(Integrations::Medelement::Client).to receive(:new).and_return(client)
      allow(client).to receive(:timetable).and_return(
        '21.04.2026' => {
          'specialistWorkingHours' => { 'start' => '21.04.2026 14:00', 'end' => '21.04.2026 16:00' },
          'timetable' => [{ 'start' => '21.04.2026 14:00', 'end' => '21.04.2026 16:00', 'working' => true }]
        },
        '22.04.2026' => {
          'specialistWorkingHours' => { 'start' => '22.04.2026 14:00', 'end' => '22.04.2026 16:00' },
          'timetable' => [{ 'start' => '22.04.2026 14:00', 'end' => '22.04.2026 16:00', 'working' => true }]
        }
      )

      result = search(services: ['терапевт'], from: '2026-04-21', to: '2026-04-24')['results'].first

      expect(result['days'].pluck('date')).to eq(%w[2026-04-21 2026-04-22])
      expect(result['more_days']).to eq(1)
      expect(result['availability']).to be_nil
    end

    it 'marks availability as degraded instead of silently presenting day +2 as fresh when live refresh fails' do
      client = instance_double(Integrations::Medelement::Client)
      allow(Integrations::Medelement::Client).to receive(:new).and_return(client)
      allow(client).to receive(:timetable).and_raise(Integrations::Medelement::Client::ApiError.new('Rate limited', status: 429))

      result = search(services: ['терапевт'], from: '2026-04-21', to: '2026-04-24')['results'].first

      expect(result['days'].pluck('date')).to eq(%w[2026-04-23])
      expect(result['availability']).to eq('degraded')
    end

    it 'never reports no_reception_scheduled alongside degraded for a stale empty_confirmed day, but reports it for a fresh closed day' do
      day_row = Integrations::Medelement::ScheduleDay.find_by!(resource: medelement_doctor, date: Date.new(2026, 4, 21))
      day_row.update!(status: 'empty_confirmed', windows: [], source_checked_at: 6.hours.ago)
      client = instance_double(Integrations::Medelement::Client)
      allow(Integrations::Medelement::Client).to receive(:new).and_return(client)
      allow(client).to receive(:timetable).and_raise(Integrations::Medelement::Client::ApiError.new('Rate limited', status: 429))

      degraded = search(services: ['терапевт'], from: '2026-04-21', to: '2026-04-22')['results'].first

      expect(degraded['availability']).to eq('degraded')
      expect(degraded['requested_range_status']).to be_nil
      expect(degraded['next_available'].pluck('date')).to include('2026-04-23')

      day_row.update!(status: 'empty_confirmed', windows: [], source_checked_at: 10.minutes.ago)
      Integrations::Medelement::ScheduleDay.find_by!(resource: medelement_doctor, date: Date.new(2026, 4, 22))
                                           .update!(source_checked_at: 10.minutes.ago)

      closed = search(services: ['терапевт'], from: '2026-04-21', to: '2026-04-22')['results'].first

      expect(closed['availability']).to be_nil
      expect(closed['verification_scope']).to eq('working_hours_only')
      expect(closed['requested_range_status']).to eq('no_reception_scheduled')
    end

    it 'suppresses no_reception_scheduled when specialists_not_checked is positive' do
      medelement_doctor.update!(specialty: 'Терапевт')
      extra_doctor = create(:scheduling_resource, account: account, name: 'Яковлев Терапевт', specialty: 'Терапевт', timezone: 'Asia/Almaty',
                                                  custom_attributes: {
                                                    'medelement_specialist_code' => 'specialist-unchecked',
                                                    'medelement_cabinets' => [{ 'companyCabinetCode' => 'cabinet-1' }]
                                                  })
      Integrations::Medelement::SpecialistWorkRulesSyncService.new(account: account).perform(extra_doctor)
      Integrations::Medelement::ScheduleDay.find_by!(resource: medelement_doctor, date: Date.new(2026, 4, 21))
                                           .update!(status: 'empty_confirmed', windows: [], source_checked_at: 10.minutes.ago)
      Integrations::Medelement::ScheduleDay.find_by!(resource: medelement_doctor, date: Date.new(2026, 4, 22))
                                           .update!(status: 'empty_confirmed', windows: [], source_checked_at: 10.minutes.ago)
      Integrations::Medelement::ScheduleDay.create!(
        account: account, hook: hook, resource: extra_doctor, specialist_code: 'specialist-unchecked',
        date: Date.new(2026, 4, 21), status: 'confirmed', source_checked_at: 10.minutes.ago,
        windows: [{ start_minute: 10 * 60, end_minute: 11 * 60 }]
      )
      stub_const("#{described_class}::SPECIALIST_LOOKUP_LIMIT", 1)

      specialists = search(doctor: 'терапевт', from: '2026-04-21', to: '2026-04-22')['specialists']

      expect(specialists['specialists_not_checked']).to eq(1)
      expect(specialists['requested_range_status']).to be_nil
      expect(specialists['requested_range_note']).to be_nil
    end

    it 'shares one live refresh budget and deadline across multiple services and next_available fallbacks' do
      second_visit = service('УЗИ брюшной полости', 4, base_price: 12_000, duration_min: 30)
      third_visit = service('ЭКГ', 6, base_price: 8_000, duration_min: 20)
      extra_docs = (2..6).map do |idx|
        doc = create(:scheduling_resource, account: account, name: "Врач #{idx}", timezone: 'Asia/Almaty',
                                           custom_attributes: {
                                             'medelement_specialist_code' => "specialist-#{idx}",
                                             'medelement_cabinets' => [{ 'companyCabinetCode' => 'cabinet-1' }]
                                           })
        Integrations::Medelement::SpecialistWorkRulesSyncService.new(account: account).perform(doc)
        Integrations::Medelement::ScheduleDay.create!(
          account: account, hook: hook, resource: doc, specialist_code: "specialist-#{idx}",
          date: Date.new(2026, 4, 21), status: 'confirmed', source_checked_at: 6.hours.ago,
          windows: [{ start_minute: 14 * 60, end_minute: 16 * 60 }]
        )
        doc
      end
      extra_docs.first(2).each { |doc| link(second_visit, doc) }
      extra_docs.last(3).each { |doc| link(third_visit, doc) }

      client = instance_double(Integrations::Medelement::Client)
      allow(Integrations::Medelement::Client).to receive(:new).and_return(client)
      allow(client).to receive(:timetable).and_raise(Integrations::Medelement::Client::ApiError.new('Rate limited', status: 429))

      search(services: %w[терапевт узи ЭКГ], from: '2026-04-21', to: '2026-04-22')

      expect(client).to have_received(:timetable).exactly(Scheduling::AvailableSlotSearchService::MAX_LIVE_NEAR_REFRESHES).times
    end
  end
end

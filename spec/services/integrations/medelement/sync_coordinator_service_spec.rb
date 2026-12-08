require 'rails_helper'

RSpec.describe Integrations::Medelement::SyncCoordinatorService do
  let(:account) { create(:account) }
  let(:hook) do
    instance_double(
      Integrations::Hook,
      id: 14,
      account_id: account.id,
      account: account,
      disabled?: false,
      feature_allowed?: true
    )
  end
  let(:configuration) do
    instance_double(
      Integrations::Medelement::Configuration,
      sync_specialists?: false,
      sync_services?: true,
      sync_patients?: false,
      sync_receptions?: false
    )
  end
  let(:client) { instance_double(Integrations::Medelement::Client) }
  let(:attribute_setup) { instance_double(Integrations::Medelement::ContactCustomAttributesSetupService, perform: true) }
  let(:services_sync) { instance_double(Integrations::Medelement::ServicesSyncService, perform: true) }

  before do
    allow(Integrations::Medelement::Configuration).to receive(:new).with(hook: hook).and_return(configuration)
    allow(Integrations::Medelement::Client).to receive(:new).with(configuration: configuration).and_return(client)
    allow(Integrations::Medelement::ContactCustomAttributesSetupService).to receive(:new).with(account: account).and_return(attribute_setup)
    allow(Integrations::Medelement::ServicesSyncService).to receive(:new).with(account: account, client: client).and_return(services_sync)
  end

  it 'runs service catalog synchronization through the regular Medelement sync boundary' do
    described_class.new(hook: hook).perform

    expect(services_sync).to have_received(:perform).once
  end

  it 'runs schedules after specialists and skips both when specialist sync is disabled' do
    specialists_sync = instance_double(Integrations::Medelement::SpecialistsSyncService, perform: {}, returned_codes: [])
    schedules_sync = instance_double(Integrations::Medelement::SchedulesSyncService, perform: { request_count: 2 }, remaining_budget: {})
    allow(configuration).to receive(:sync_specialists?).and_return(true)
    allow(Integrations::Medelement::SpecialistsSyncService).to receive(:new).and_return(specialists_sync)
    allow(Integrations::Medelement::SchedulesSyncService).to receive(:new).and_return(schedules_sync)

    expect(specialists_sync).to receive(:perform).ordered
    expect(schedules_sync).to receive(:perform).ordered
    described_class.new(hook: hook).perform(phases: %w[specialists schedules])

    allow(configuration).to receive(:sync_specialists?).and_return(false)
    described_class.new(hook: hook).perform(phases: %w[specialists schedules])
  end

  it 'does not call the provider when the hook is disabled' do
    allow(hook).to receive(:disabled?).and_return(true)
    allow(client).to receive(:timetable)

    expect { described_class.new(hook: hook).perform(phases: ['schedules']) }
      .to raise_error(described_class::SyncUnavailableError)
    expect(client).not_to have_received(:timetable)
  end

  it 'marks an unavailable optional catalog as partial and continues with later phases' do
    sync_run = instance_double(
      Integrations::Medelement::SyncRun,
      start_phase!: true,
      skip_phase!: true,
      complete_phase!: true,
      finish!: true
    )
    tracker = instance_double(Integrations::Medelement::ConflictTracker, resolve_absent!: true)
    contacts_sync = instance_double(Integrations::Medelement::LinkedContactsSyncService, perform: { selected_count: 1 })
    provider_error = Integrations::Medelement::Client::CatalogUnavailableError.new('Not found', status: 404)
    allow(configuration).to receive(:sync_patients?).and_return(true)
    allow(configuration).to receive(:organization_id).and_return('company-1')
    allow(Integrations::Medelement::ConflictTracker).to receive(:new).with(sync_run: sync_run).and_return(tracker)
    allow(Integrations::Medelement::ServicesSyncService).to receive(:new).and_return(services_sync)
    allow(Integrations::Medelement::LinkedContactsSyncService).to receive(:new).and_return(contacts_sync)
    allow(services_sync).to receive(:perform).and_raise(provider_error)

    described_class.new(hook: hook).perform(sync_run: sync_run, phases: %w[services contacts])

    expect(sync_run).to have_received(:skip_phase!).with(
      'services',
      'provider_catalog_unavailable',
      skipped_count: 1
    )
    expect(contacts_sync).to have_received(:perform)
    expect(sync_run).to have_received(:finish!)
    expect(tracker).not_to have_received(:resolve_absent!).with('services')
  end

  it 'still fails the services phase for provider errors other than not found' do
    sync_run = instance_double(
      Integrations::Medelement::SyncRun,
      start_phase!: true,
      record_phase_failure!: true
    )
    tracker = instance_double(Integrations::Medelement::ConflictTracker)
    provider_error = Integrations::Medelement::Client::ApiError.new('Forbidden', status: 403)
    allow(Integrations::Medelement::ConflictTracker).to receive(:new).with(sync_run: sync_run).and_return(tracker)
    allow(Integrations::Medelement::ServicesSyncService).to receive(:new).and_return(services_sync)
    allow(services_sync).to receive(:perform).and_raise(provider_error)

    expect do
      described_class.new(hook: hook).perform(sync_run: sync_run, phases: ['services'])
    end.to raise_error(provider_error)

    expect(sync_run).to have_received(:record_phase_failure!).with('services', provider_error)
  end

  it 'does not globally resolve contact conflicts after a bounded contact phase' do
    sync_run = instance_double(
      Integrations::Medelement::SyncRun,
      start_phase!: true,
      complete_phase!: true,
      finish!: true
    )
    tracker = instance_double(Integrations::Medelement::ConflictTracker, resolve_absent!: true)
    contacts_sync = instance_double(Integrations::Medelement::LinkedContactsSyncService, perform: { selected_count: 1 })
    allow(configuration).to receive(:sync_patients?).and_return(true)
    allow(configuration).to receive(:organization_id).and_return('company-1')
    allow(Integrations::Medelement::ConflictTracker).to receive(:new).with(sync_run: sync_run).and_return(tracker)
    allow(Integrations::Medelement::LinkedContactsSyncService).to receive(:new).and_return(contacts_sync)

    described_class.new(hook: hook).perform(sync_run: sync_run, phases: ['contacts'])

    expect(tracker).not_to have_received(:resolve_absent!)
  end

  it 'runs schedules before specialists on warm cache and skips specialists on DB deadline without starving schedules' do
    account.enable_features!('scheduling')
    create(
      :scheduling_resource,
      account: account,
      active: true,
      custom_attributes: {
        'medelement_specialist_code' => 'doc-1',
        'medelement_last_seen_at' => 4.hours.ago.iso8601
      }
    )
    sync_run = instance_double(
      Integrations::Medelement::SyncRun,
      start_phase!: true,
      complete_phase!: true,
      skip_phase!: true,
      finish!: true
    )
    tracker = instance_double(Integrations::Medelement::ConflictTracker, resolve_absent!: true)
    schedules_sync = instance_double(
      Integrations::Medelement::SchedulesSyncService,
      perform: { request_count: 1, updated_count: 2 }, remaining_budget: {}, schedule_followup_retry!: true
    )
    specialists_sync = instance_double(Integrations::Medelement::SpecialistsSyncService)
    allow(configuration).to receive(:sync_specialists?).and_return(true)
    allow(Integrations::Medelement::ConflictTracker).to receive(:new).with(sync_run: sync_run).and_return(tracker)
    allow(Integrations::Medelement::SchedulesSyncService).to receive(:new).with(
      hook: hook, client: client, configuration: configuration
    ).and_return(schedules_sync)
    allow(Integrations::Medelement::SchedulesSyncService).to receive(:new).with(
      hook: hook,
      client: client,
      configuration: configuration,
      last_seen_max_age: Integrations::Medelement::SchedulesSyncService::CACHED_LAST_SEEN_MAX_AGE,
      near_only: true
    ).and_return(schedules_sync)
    allow(Integrations::Medelement::SpecialistsSyncService).to receive(:new).and_return(specialists_sync)
    allow(specialists_sync).to receive(:perform).and_raise(Integrations::Medelement::RequestDeadline::ExceededError)

    expect(schedules_sync).to receive(:perform).ordered
    expect(specialists_sync).to receive(:perform).ordered
    described_class.new(hook: hook).perform(sync_run: sync_run, phases: %w[specialists schedules])

    expect(sync_run).to have_received(:complete_phase!).with('schedules', { request_count: 1, updated_count: 2 })
    expect(sync_run).to have_received(:skip_phase!).with('specialists', 'deadline_exceeded', skipped_count: 1)
    expect(sync_run).to have_received(:finish!)
  end

  it 'does not starve near schedules when two 10.4s specialist snapshot reads exhaust the shared near deadline' do
    account.enable_features!('scheduling')
    create(
      :scheduling_resource,
      account: account,
      active: true,
      custom_attributes: {
        'medelement_specialist_code' => 'doc-1',
        'medelement_last_seen_at' => 4.hours.ago.iso8601
      }
    )
    sync_run = instance_double(
      Integrations::Medelement::SyncRun,
      start_phase!: true,
      complete_phase!: true,
      skip_phase!: true,
      finish!: true
    )
    tracker = instance_double(Integrations::Medelement::ConflictTracker, resolve_absent!: true)
    schedules_sync = instance_double(
      Integrations::Medelement::SchedulesSyncService,
      perform: { request_count: 1, updated_count: 2 }, remaining_budget: {}, schedule_followup_retry!: true
    )
    specialists_sync = instance_double(Integrations::Medelement::SpecialistsSyncService)
    elapsed = 0.0
    deadline = Integrations::Medelement::RequestDeadline.new(seconds: 19.0, clock: -> { elapsed })
    allow(configuration).to receive(:sync_specialists?).and_return(true)
    allow(Integrations::Medelement::ConflictTracker).to receive(:new).with(sync_run: sync_run).and_return(tracker)
    allow(Integrations::Medelement::SchedulesSyncService).to receive(:new).and_return(schedules_sync)
    allow(Integrations::Medelement::SpecialistsSyncService).to receive(:new).and_return(specialists_sync)
    allow(specialists_sync).to receive(:perform) do
      elapsed = 19.0
      raise Integrations::Medelement::Client::ApiError, 'Medelement specialists transport failed: Timeout::Error'
    end

    Integrations::Medelement::RequestRetryPolicy.with_near_deadline(deadline) do
      described_class.new(hook: hook).perform(sync_run: sync_run, phases: %w[specialists schedules])
    end

    expect(sync_run).to have_received(:complete_phase!).with('schedules', { request_count: 1, updated_count: 2 })
    expect(sync_run).to have_received(:skip_phase!).with('specialists', 'deadline_exceeded', skipped_count: 1)
    expect(sync_run).to have_received(:finish!)

    elapsed = 1.0
    allow(specialists_sync).to receive(:perform).and_raise(Integrations::Medelement::Client::ApiError.new('Server error', status: 500))
    expect do
      Integrations::Medelement::RequestRetryPolicy.with_near_deadline(deadline) do
        described_class.new(hook: hook).perform(phases: ['specialists'])
      end
    end.to raise_error(Integrations::Medelement::Client::ApiError, 'Server error')
  end

  it 'skips schedules and enqueues specialists+schedules retry when specialists exhaust the deadline on cold or stale cache (H2)' do
    account.enable_features!('scheduling')
    create(
      :scheduling_resource,
      account: account,
      active: true,
      custom_attributes: { 'medelement_specialist_code' => 'doc-stale', 'medelement_last_seen_at' => 25.hours.ago.iso8601 }
    )
    Redis::Alfred.delete("MEDELEMENT_SCHEDULES_RETRY::#{hook.id}")
    sync_run = instance_double(
      Integrations::Medelement::SyncRun,
      start_phase!: true, complete_phase!: true, skip_phase!: true, finish!: true
    )
    tracker = instance_double(Integrations::Medelement::ConflictTracker, resolve_absent!: true)
    specialists_sync = instance_double(Integrations::Medelement::SpecialistsSyncService)
    elapsed = 0.0
    deadline = Integrations::Medelement::RequestDeadline.new(seconds: 19.0, clock: -> { elapsed })
    allow(configuration).to receive(:sync_specialists?).and_return(true)
    allow(Integrations::Medelement::ConflictTracker).to receive(:new).with(sync_run: sync_run).and_return(tracker)
    allow(Integrations::Medelement::SpecialistsSyncService).to receive(:new).and_return(specialists_sync)
    allow(specialists_sync).to receive(:perform) do
      elapsed = 19.0
      raise Integrations::Medelement::Client::ApiError, 'Medelement specialists transport failed: Timeout::Error'
    end

    ActiveJob::Base.queue_adapter.enqueued_jobs.clear
    Integrations::Medelement::RequestRetryPolicy.with_near_deadline(deadline) do
      described_class.new(hook: hook).perform(sync_run: sync_run, phases: %w[specialists schedules])
    end

    expect(sync_run).to have_received(:skip_phase!).with('specialists', 'deadline_exceeded', skipped_count: 1)
    expect(sync_run).to have_received(:skip_phase!).with('schedules', 'deadline_exceeded', skipped_count: 1)
    expect(sync_run).not_to have_received(:complete_phase!).with('schedules', anything)
    retry_jobs = ActiveJob::Base.queue_adapter.enqueued_jobs.select { |job| job[:job] == Integrations::Medelement::SyncJob }
    expect(retry_jobs.size).to eq(1)
    expect(retry_jobs.first[:args]).to eq([hook.id, nil, %w[specialists schedules]])
    Redis::Alfred.delete("MEDELEMENT_SCHEDULES_RETRY::#{hook.id}")
  end

  it 'refreshes newly imported active specialists after schedules-first warm cache run (M1)' do
    account.enable_features!('scheduling')
    create(
      :scheduling_resource,
      account: account,
      active: true,
      custom_attributes: { 'medelement_specialist_code' => 'doc-old', 'medelement_last_seen_at' => 4.hours.ago.iso8601 }
    )
    sync_run = instance_double(
      Integrations::Medelement::SyncRun,
      start_phase!: true, complete_phase!: true, skip_phase!: true, finish!: true
    )
    tracker = instance_double(Integrations::Medelement::ConflictTracker, resolve_absent!: true)
    first_schedules = instance_double(
      Integrations::Medelement::SchedulesSyncService,
      perform: { request_count: 1, updated_count: 2 }, remaining_budget: { request_cap: 1, first_fill_cap: 1 }
    )
    followup_schedules = instance_double(Integrations::Medelement::SchedulesSyncService, perform: { request_count: 1, created_count: 7 })
    specialists_sync = instance_double(Integrations::Medelement::SpecialistsSyncService, returned_codes: %w[doc-old doc-new])
    allow(configuration).to receive(:sync_specialists?).and_return(true)
    allow(Integrations::Medelement::ConflictTracker).to receive(:new).with(sync_run: sync_run).and_return(tracker)
    allow(Integrations::Medelement::SpecialistsSyncService).to receive(:new).and_return(specialists_sync)
    allow(specialists_sync).to receive(:perform) do
      create(
        :scheduling_resource,
        account: account,
        active: true,
        custom_attributes: { 'medelement_specialist_code' => 'doc-new', 'medelement_last_seen_at' => Time.current.iso8601 }
      )
      { imported_count: 2 }
    end
    allow(Integrations::Medelement::SchedulesSyncService).to receive(:new).with(
      hook: hook, client: client, configuration: configuration,
      last_seen_max_age: Integrations::Medelement::SchedulesSyncService::CACHED_LAST_SEEN_MAX_AGE, near_only: true
    ).and_return(first_schedules)
    allow(Integrations::Medelement::SchedulesSyncService).to receive(:new).with(
      hook: hook, client: client, configuration: configuration, specialist_codes: ['doc-new'], request_cap: 1, first_fill_cap: 1
    ).and_return(followup_schedules)

    described_class.new(hook: hook).perform(sync_run: sync_run, phases: %w[specialists schedules])

    expect(followup_schedules).to have_received(:perform).once
    expect(sync_run).to have_received(:complete_phase!).with(
      'schedules', { request_count: 2, updated_count: 2, created_count: 7 }
    )
  end

  it 'moves schedules first while preserving specialists before receptions for manual phase order (M3)' do
    account.enable_features!('scheduling')
    create(
      :scheduling_resource,
      account: account,
      active: true,
      custom_attributes: { 'medelement_specialist_code' => 'doc-1', 'medelement_last_seen_at' => 4.hours.ago.iso8601 }
    )
    schedules_sync = instance_double(Integrations::Medelement::SchedulesSyncService, perform: { request_count: 1 }, remaining_budget: {})
    specialists_sync = instance_double(Integrations::Medelement::SpecialistsSyncService, perform: { imported_count: 1 }, returned_codes: ['doc-1'])
    receptions_sync = instance_double(Integrations::Medelement::ReceptionsSyncService, perform: { imported_count: 0 })
    window_selector = instance_double(Integrations::Medelement::ReceptionsWindowSelector, call: :full)
    allow(configuration).to receive_messages(sync_specialists?: true, sync_receptions?: true)
    allow(Integrations::Medelement::SchedulesSyncService).to receive(:new).and_return(schedules_sync)
    allow(Integrations::Medelement::SpecialistsSyncService).to receive(:new).and_return(specialists_sync)
    allow(Integrations::Medelement::ReceptionsWindowSelector).to receive(:new).and_return(window_selector)
    allow(Integrations::Medelement::ReceptionsSyncService).to receive(:new).and_return(receptions_sync)

    expect(schedules_sync).to receive(:perform).ordered
    expect(specialists_sync).to receive(:perform).ordered
    expect(receptions_sync).to receive(:perform).ordered

    described_class.new(hook: hook).perform(phases: %w[specialists receptions schedules])

    expect(Integrations::Medelement::ReceptionsSyncService).to have_received(:new).with(
      hash_including(authoritative_specialist_codes: ['doc-1'])
    )
  end

  it 'uses prefetched specialists without re-fetching and preserves schedules refresh when specialists succeed on a follow-up retry (R8 H2, M1)' do
    account.enable_features!('scheduling')
    create(:scheduling_resource, account: account, active: true,
                                 custom_attributes: { 'medelement_specialist_code' => 'doc-old', 'medelement_last_seen_at' => 4.hours.ago.iso8601 })
    allow(Integrations::Medelement::Configuration).to receive(:new).and_call_original
    real_hook = create(:integrations_hook, :medelement, account: account)
    sync_run = Integrations::Medelement::SyncRun.create!(
      account: account, hook: real_hook, trigger: 'scheduled', requested_phases: %w[specialists schedules]
    )
    allow(Integrations::Medelement::Configuration).to receive(:new).with(hook: real_hook).and_return(configuration)
    allow(configuration).to receive(:sync_specialists?).and_return(true)
    first_schedules = instance_double(Integrations::Medelement::SchedulesSyncService,
                                      perform: { request_count: 1, updated_count: 2 }, remaining_budget: { request_cap: 5, first_fill_cap: 5 })
    followup_schedules = instance_double(Integrations::Medelement::SchedulesSyncService,
                                         perform: { request_count: 1, created_count: 7 }, remaining_budget: { request_cap: 4, first_fill_cap: 4 })
    allow(Integrations::Medelement::SchedulesSyncService).to receive(:new).with(
      hook: real_hook, client: client, configuration: configuration,
      last_seen_max_age: Integrations::Medelement::SchedulesSyncService::CACHED_LAST_SEEN_MAX_AGE, near_only: true
    ).and_return(first_schedules)
    allow(Integrations::Medelement::SchedulesSyncService).to receive(:new).with(
      hook: real_hook, client: client, configuration: configuration, specialist_codes: ['doc-new'], request_cap: 5, first_fill_cap: 5
    ).and_return(followup_schedules)

    failing = { error: Integrations::Medelement::Client::ApiError.new('Not found', status: 404), deadline_exceeded: false }
    expect { described_class.new(hook: real_hook).perform(sync_run: sync_run, phases: sync_run.remaining_phases, prefetched_specialists: failing) }
      .to raise_error(Integrations::Medelement::Client::ApiError)
    expect(sync_run.reload.remaining_phases).to eq(['specialists'])

    rows = [{ 'specialistCode' => 'doc-old' }, { 'specialistCode' => 'doc-new' }]
    specialists_sync = instance_double(Integrations::Medelement::SpecialistsSyncService, returned_codes: %w[doc-old doc-new])
    allow(Integrations::Medelement::SpecialistsSyncService).to receive(:new).with(hash_including(source: { specialists: rows }))
                                                                            .and_return(specialists_sync)
    allow(specialists_sync).to receive(:perform) do
      attrs = { 'medelement_specialist_code' => 'doc-new', 'medelement_last_seen_at' => Time.current.iso8601 }
      create(:scheduling_resource, account: account, active: true, custom_attributes: attrs)
      { imported_count: 2 }
    end

    described_class.new(hook: real_hook).perform(sync_run: sync_run, phases: sync_run.remaining_phases, prefetched_specialists: { rows: rows })
    expect(followup_schedules).to have_received(:perform).once
    expect(sync_run.reload).to be_succeeded
    expect(sync_run.phase_results['schedules']).to include('request_count' => 2, 'updated_count' => 2, 'created_count' => 7)
  end

  it 'carries remaining request and first-fill caps into the new-specialist followup schedules pass (R8 M3)' do
    account.enable_features!('scheduling')
    allow(Integrations::Medelement::Configuration).to receive(:new).and_call_original
    real_hook = create(:integrations_hook, :medelement, account: account)
    create(
      :scheduling_resource,
      account: account,
      active: true,
      custom_attributes: { 'medelement_specialist_code' => 'doc-old', 'medelement_last_seen_at' => 4.hours.ago.iso8601 }
    )
    allow(Integrations::Medelement::Configuration).to receive(:new).with(hook: real_hook).and_return(configuration)
    allow(configuration).to receive_messages(sync_specialists?: true, time_zone: 'Asia/Almaty')
    sent_requests = []
    allow(client).to receive(:timetable) do |specialist_code:, starts_on:, ends_on:, **|
      sent_requests << specialist_code
      (starts_on..ends_on).each_with_object({}) do |day, payload|
        label = day.strftime('%d.%m.%Y')
        payload[label] = {
          'specialistWorkingHours' => { 'start' => "#{label} 09:00", 'end' => "#{label} 18:00" },
          'timetable' => [{ 'start' => "#{label} 09:00", 'end' => "#{label} 10:00", 'working' => 1 }]
        }
      end
    end
    specialists_sync = instance_double(Integrations::Medelement::SpecialistsSyncService, returned_codes: %w[doc-old doc-new])
    allow(Integrations::Medelement::SpecialistsSyncService).to receive(:new).and_return(specialists_sync)
    allow(specialists_sync).to receive(:perform) do
      create(
        :scheduling_resource,
        account: account,
        active: true,
        custom_attributes: { 'medelement_specialist_code' => 'doc-new', 'medelement_last_seen_at' => Time.current.iso8601 }
      )
      { imported_count: 2 }
    end

    original_req_cap = ENV.fetch('MEDELEMENT_SCHEDULE_REQUEST_CAP', nil)
    original_fill_cap = ENV.fetch('MEDELEMENT_SCHEDULE_FIRST_FILL_CAP', nil)
    ENV['MEDELEMENT_SCHEDULE_REQUEST_CAP'] = '1'
    ENV['MEDELEMENT_SCHEDULE_FIRST_FILL_CAP'] = '1'
    described_class.new(hook: real_hook).perform(phases: %w[specialists schedules])
    expect(sent_requests.size).to eq(1)

    sent_requests.clear
    Integrations::Medelement::ScheduleDay.delete_all
    Scheduling::Resource.where("custom_attributes ->> 'medelement_specialist_code' = 'doc-new'").delete_all
    ENV['MEDELEMENT_SCHEDULE_REQUEST_CAP'] = '2'
    ENV['MEDELEMENT_SCHEDULE_FIRST_FILL_CAP'] = '2'
    described_class.new(hook: real_hook).perform(phases: %w[specialists schedules])
    expect(sent_requests.size).to eq(2)
  ensure
    original_req_cap.nil? ? ENV.delete('MEDELEMENT_SCHEDULE_REQUEST_CAP') : ENV['MEDELEMENT_SCHEDULE_REQUEST_CAP'] = original_req_cap
    original_fill_cap.nil? ? ENV.delete('MEDELEMENT_SCHEDULE_FIRST_FILL_CAP') : ENV['MEDELEMENT_SCHEDULE_FIRST_FILL_CAP'] = original_fill_cap
  end

  it 'persists remaining schedule budget across a resumed SyncRun after specialists 404 (R9 M2)' do
    account.enable_features!('scheduling')
    allow(Integrations::Medelement::Configuration).to receive(:new).and_call_original
    real_hook = create(:integrations_hook, :medelement, account: account)
    allow(Integrations::Medelement::Configuration).to receive(:new).with(hook: real_hook).and_return(configuration)
    allow(configuration).to receive_messages(sync_specialists?: true, time_zone: 'Asia/Almaty')
    sent_requests = []
    allow(client).to receive(:timetable) do |specialist_code:, starts_on:, ends_on:, **|
      sent_requests << specialist_code
      (starts_on..ends_on).each_with_object({}) do |day, payload|
        label = day.strftime('%d.%m.%Y')
        payload[label] = {
          'specialistWorkingHours' => { 'start' => "#{label} 09:00", 'end' => "#{label} 18:00" },
          'timetable' => [{ 'start' => "#{label} 09:00", 'end' => "#{label} 10:00", 'working' => 1 }]
        }
      end
    end

    [[1, 1], [2, 2]].each do |req_cap, fill_cap|
      Integrations::Medelement::ScheduleDay.delete_all
      Scheduling::Resource.where(account: account).delete_all
      Redis::Alfred.delete("MEDELEMENT_SCHEDULES_RETRY::#{real_hook.id}")
      req_cap.times do |idx|
        attrs = { 'medelement_specialist_code' => "doc-old-#{idx}", 'medelement_last_seen_at' => 2.hours.ago.iso8601 }
        create(:scheduling_resource, account: account, active: true, custom_attributes: attrs)
      end
      sent_requests.clear
      sync_run = Integrations::Medelement::SyncRun.create!(
        account: account, hook: real_hook, trigger: 'scheduled', requested_phases: %w[specialists schedules]
      )
      failing = instance_double(Integrations::Medelement::SpecialistsSyncService)
      allow(failing).to receive(:perform).and_raise(Integrations::Medelement::Client::ApiError.new('Not found', status: 404))
      allow(Integrations::Medelement::SpecialistsSyncService).to receive(:new).and_return(failing)
      with_modified_env(MEDELEMENT_SCHEDULE_REQUEST_CAP: req_cap.to_s, MEDELEMENT_SCHEDULE_FIRST_FILL_CAP: fill_cap.to_s) do
        expect { described_class.new(hook: real_hook).perform(sync_run: sync_run, phases: sync_run.remaining_phases) }
          .to raise_error(Integrations::Medelement::Client::ApiError)
        expect(sync_run.reload.phase_results.dig('schedules', 'remaining_budget')).to eq('request_cap' => 0, 'first_fill_cap' => 0)

        recovering = instance_double(Integrations::Medelement::SpecialistsSyncService, returned_codes: %w[doc-old-0 doc-new])
        allow(Integrations::Medelement::SpecialistsSyncService).to receive(:new).and_return(recovering)
        allow(recovering).to receive(:perform) do
          attrs = { 'medelement_specialist_code' => 'doc-new', 'medelement_last_seen_at' => Time.current.iso8601 }
          create(:scheduling_resource, account: account, active: true, custom_attributes: attrs)
          { imported_count: req_cap + 1 }
        end

        described_class.new(hook: real_hook).perform(sync_run: sync_run, phases: sync_run.remaining_phases)
        expect(sent_requests.size).to eq(req_cap)
      end
    end
  end

  it 'prioritizes near days for a newly added 5th specialist within the 40-request cap and enqueues a retry when cap is exhausted (R9 M3)' do
    account.enable_features!('scheduling')
    allow(Integrations::Medelement::Configuration).to receive(:new).and_call_original
    real_hook = create(:integrations_hook, :medelement, account: account)
    existing = Array.new(4) do |i|
      attrs = { 'medelement_specialist_code' => "doc-#{i + 1}", 'medelement_last_seen_at' => 2.hours.ago.iso8601 }
      create(:scheduling_resource, account: account, active: true, custom_attributes: attrs)
    end
    allow(Integrations::Medelement::Configuration).to receive(:new).with(hook: real_hook).and_return(configuration)
    allow(configuration).to receive_messages(sync_specialists?: true, time_zone: 'Asia/Almaty')
    sent = []
    allow(client).to receive(:timetable) do |specialist_code:, starts_on:, ends_on:, **|
      sent << specialist_code
      (starts_on..ends_on).each_with_object({}) do |day, payload|
        label = day.strftime('%d.%m.%Y')
        payload[label] = {
          'specialistWorkingHours' => { 'start' => "#{label} 09:00", 'end' => "#{label} 18:00" },
          'timetable' => [{ 'start' => "#{label} 09:00", 'end' => "#{label} 10:00", 'working' => 1 }]
        }
      end
    end
    specialists_sync = instance_double(Integrations::Medelement::SpecialistsSyncService, returned_codes: %w[doc-1 doc-2 doc-3 doc-4 doc-5])
    allow(Integrations::Medelement::SpecialistsSyncService).to receive(:new).and_return(specialists_sync)
    allow(specialists_sync).to receive(:perform) do
      existing.each { |r| r.update!(custom_attributes: r.custom_attributes.merge('medelement_last_seen_at' => Time.current.iso8601)) }
      attrs = { 'medelement_specialist_code' => 'doc-5', 'medelement_last_seen_at' => Time.current.iso8601 }
      create(:scheduling_resource, account: account, active: true, custom_attributes: attrs)
      { imported_count: 5 }
    end

    described_class.new(hook: real_hook).perform(phases: %w[specialists schedules])
    expect(sent.size).to eq(40)
    doc5 = account.scheduling_resources.find_by("custom_attributes ->> 'medelement_specialist_code' = 'doc-5'")
    expect(Integrations::Medelement::ScheduleDay.where(resource: doc5).count).to eq(56)

    Integrations::Medelement::ScheduleDay.delete_all
    doc5.delete
    Redis::Alfred.delete("MEDELEMENT_SCHEDULES_RETRY::#{real_hook.id}")
    ActiveJob::Base.queue_adapter.enqueued_jobs.clear
    sent.clear
    orig_fill = ENV.fetch('MEDELEMENT_SCHEDULE_FIRST_FILL_CAP', nil)
    begin
      ENV['MEDELEMENT_SCHEDULE_FIRST_FILL_CAP'] = '4'
      described_class.new(hook: real_hook).perform(phases: %w[specialists schedules])
      expect(sent.size).to eq(4)
      retry_jobs = ActiveJob::Base.queue_adapter.enqueued_jobs.select { |job| job[:job] == Integrations::Medelement::SyncJob }
      expect(retry_jobs.map { |job| job[:args] }).to eq([[real_hook.id, nil, ['schedules']]])
    ensure
      orig_fill.nil? ? ENV.delete('MEDELEMENT_SCHEDULE_FIRST_FILL_CAP') : ENV['MEDELEMENT_SCHEDULE_FIRST_FILL_CAP'] = orig_fill
    end
  end

  it 'persists spent schedules budget on pass-2 HTTP 404 so subsequent resumes never exceed request cap (R11 M3)' do
    account.enable_features!('scheduling')
    allow(Integrations::Medelement::Configuration).to receive(:new).and_call_original
    real_hook = create(:integrations_hook, :medelement, account: account)
    allow(Integrations::Medelement::Configuration).to receive(:new).with(hook: real_hook).and_return(configuration)
    allow(configuration).to receive_messages(sync_specialists?: true, time_zone: 'Asia/Almaty')
    attrs = { 'medelement_specialist_code' => 'doc-1', 'medelement_last_seen_at' => 2.hours.ago.iso8601 }
    doc1 = create(:scheduling_resource, account: account, active: true, custom_attributes: attrs)
    sync_run = Integrations::Medelement::SyncRun.create!(account: account, hook: real_hook, trigger: 'scheduled',
                                                         status: 'running', requested_phases: %w[specialists schedules])
    sent = 0
    allow(client).to receive(:timetable) do |starts_on:, ends_on:, **|
      sent += 1
      raise Integrations::Medelement::Client::ApiError.new('Not found', status: 404) if sent == 2

      (starts_on..ends_on).each_with_object({}) do |day, payload|
        label = day.strftime('%d.%m.%Y')
        payload[label] = { 'timetable' => [{ 'start' => "#{label} 09:00", 'end' => "#{label} 10:00", 'working' => 1 }] }
      end
    end
    spec_calls = 0
    specialists_sync = instance_double(Integrations::Medelement::SpecialistsSyncService, returned_codes: %w[doc-1])
    allow(Integrations::Medelement::SpecialistsSyncService).to receive(:new).and_return(specialists_sync)
    allow(specialists_sync).to receive(:perform) do
      spec_calls += 1
      raise Integrations::Medelement::Client::ApiError.new('Not found', status: 404) if spec_calls == 1

      doc1.update!(custom_attributes: doc1.custom_attributes.merge('medelement_last_seen_at' => Time.current.iso8601))
      { imported_count: 1 }
    end

    orig_req = ENV.fetch('MEDELEMENT_SCHEDULE_REQUEST_CAP', nil)
    orig_fill = ENV.fetch('MEDELEMENT_SCHEDULE_FIRST_FILL_CAP', nil)
    begin
      ENV['MEDELEMENT_SCHEDULE_REQUEST_CAP'] = '2'
      ENV['MEDELEMENT_SCHEDULE_FIRST_FILL_CAP'] = '2'

      # Attempt 1: schedules pass 1 spends 1 request, specialists fails 404
      expect { described_class.new(hook: real_hook).perform(sync_run: sync_run, phases: sync_run.reload.remaining_phases) }
        .to raise_error(Integrations::Medelement::Client::ApiError)
      expect(sent).to eq(1)
      expect(sync_run.reload.phase_results.dig('schedules', 'remaining_budget', 'request_cap')).to eq(1)

      # Attempt 2: specialists succeeds, schedules pass 2 spends 1 request then hits 404
      expect { described_class.new(hook: real_hook).perform(sync_run: sync_run, phases: sync_run.reload.remaining_phases) }
        .to raise_error(Integrations::Medelement::Client::ApiError)
      expect(sent).to eq(2)
      expect(sync_run.reload.phase_results.dig('schedules', 'remaining_budget', 'request_cap')).to eq(0)

      # Attempt 3: budget is 0 -> sends 0 extra requests (total stays 2, never 4)
      described_class.new(hook: real_hook).perform(sync_run: sync_run, phases: sync_run.reload.remaining_phases)
      expect(sent).to eq(2)
    ensure
      orig_req.nil? ? ENV.delete('MEDELEMENT_SCHEDULE_REQUEST_CAP') : ENV['MEDELEMENT_SCHEDULE_REQUEST_CAP'] = orig_req
      orig_fill.nil? ? ENV.delete('MEDELEMENT_SCHEDULE_FIRST_FILL_CAP') : ENV['MEDELEMENT_SCHEDULE_FIRST_FILL_CAP'] = orig_fill
    end
  end
end

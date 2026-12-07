require 'rails_helper'

RSpec.describe Integrations::Medelement::SpecialistsSyncService do
  let(:expected_default_rules) do
    [
      [0, 9 * 60, 15 * 60, false],
      [1, 9 * 60, 18 * 60, true],
      [2, 9 * 60, 18 * 60, true],
      [3, 9 * 60, 18 * 60, true],
      [4, 9 * 60, 18 * 60, true],
      [5, 9 * 60, 18 * 60, true],
      [6, 9 * 60, 15 * 60, true]
    ]
  end
  let(:account) { create(:account) }
  let(:client) { instance_double(Integrations::Medelement::Client) }
  let(:configuration) do
    instance_double(
      Integrations::Medelement::Configuration,
      time_zone: 'Asia/Almaty'
    )
  end

  before do
    allow(client).to receive(:specialists).and_return(
      [
        {
          'specialistCode' => '27492901726817790',
          'userName' => 'Сералиева Гульшат',
          'receptionTime' => 20,
          'isSchedulePublished' => 1,
          'cabinets' => [
            {
              'companyCabinetCode' => '37413011726129875',
              'cabinetName' => 'УЗИ ( кб. №14 )'
            }
          ]
        }
      ]
    )
  end

  it 'creates default work rules for imported specialists so they can accept manual bookings' do
    expect do
      described_class.new(account: account, client: client, configuration: configuration).perform
    end.to change(account.scheduling_resources, :count).by(1)
                                                       .and change(account.scheduling_work_rules, :count).by(7)

    resource = account.scheduling_resources.last

    expect(resource.work_rules.order(:weekday).pluck(:weekday, :start_minute, :end_minute, :active)).to eq(expected_default_rules)
    expect(resource.custom_attributes['medelement_default_work_rules_seeded_at']).to be_present
    expect(resource.timezone).to eq('Asia/Almaty')
    expect(resource).to be_active
    expect(resource.custom_attributes['medelement_specialist_code']).to eq('27492901726817790')
    expect(resource.custom_attributes['medelement_schedule_published']).to eq(1)
    expect(client).to have_received(:specialists).twice
  end

  it 'stores a large numeric provider code as a string and accepts numeric and string publication flags' do
    allow(client).to receive(:specialists).and_return(
      [
        { 'specialistCode' => 9_007_199_254_740_993, 'userName' => 'Synthetic One', 'isSchedulePublished' => 1 },
        { 'specialistCode' => '9007199254740994', 'userName' => 'Synthetic Two', 'isSchedulePublished' => 0 },
        { 'specialistCode' => '9007199254740995', 'userName' => 'Synthetic Three', 'isSchedulePublished' => '1' }
      ]
    )

    expect(described_class.new(account: account, client: client, configuration: configuration).perform)
      .to include(imported_count: 3)
    resources = account.scheduling_resources.index_by { |item| item.custom_attributes['medelement_specialist_code'] }
    expect(resources.keys).to contain_exactly('9007199254740993', '9007199254740994', '9007199254740995')
    expect(resources['9007199254740993']).to be_active
    expect(resources['9007199254740994']).not_to be_active
    expect(resources['9007199254740995']).to be_active
  end

  it 'reports provider inventory, local-only resources, and linked specialists missing from the provider response' do
    account.enable_features!('scheduling')
    hook = create(:integrations_hook, :medelement, account: account)
    sync_run = Integrations::Medelement::SyncRun.create!(account: account, hook: hook)
    missing_resource = create(
      :scheduling_resource,
      account: account,
      name: 'Previously linked specialist',
      custom_attributes: {
        'medelement_specialist_code' => 'missing-from-provider',
        'medelement_last_seen_at' => 1.day.ago.iso8601
      }
    )
    create(:scheduling_resource, account: account, name: 'One Link only specialist', custom_attributes: {})

    result = described_class.new(
      account: account,
      client: client,
      configuration: configuration,
      conflict_tracker: Integrations::Medelement::ConflictTracker.new(sync_run: sync_run)
    ).perform

    expect(result).to include(
      provider_count: 1,
      imported_count: 1,
      skipped_count: 0,
      not_returned_count: 1,
      local_unlinked_count: 1
    )
    expect(
      Integrations::Medelement::SyncConflict.find_by!(
        account: account,
        hook: hook,
        conflict_type: 'specialist_not_returned'
      ).details
    ).to include('resource_id' => missing_resource.id, 'specialist_code' => 'missing-from-provider')
  end

  it 'does not report a coded malformed specialist as absent from the provider response' do
    account.enable_features!('scheduling')
    hook = create(:integrations_hook, :medelement, account: account)
    sync_run = Integrations::Medelement::SyncRun.create!(account: account, hook: hook)
    create(
      :scheduling_resource,
      account: account,
      custom_attributes: { 'medelement_specialist_code' => 'coded-without-name' }
    )
    malformed_rows = [{ 'specialistCode' => 'coded-without-name' }]
    allow(client).to receive(:specialists).and_return(malformed_rows)

    result = described_class.new(
      account: account,
      client: client,
      configuration: configuration,
      conflict_tracker: Integrations::Medelement::ConflictTracker.new(sync_run: sync_run)
    ).perform

    expect(result).to include(provider_count: 1, imported_count: 0, skipped_count: 1, not_returned_count: 0)
    conflicts = Integrations::Medelement::SyncConflict.where(last_sync_run_id: sync_run.id)
    expect(conflicts.where(conflict_type: 'invalid_specialist')).to exist
    expect(conflicts.where(conflict_type: 'specialist_not_returned')).not_to exist
  end

  it 'treats a blank specialist code as a local unlinked resource' do
    account.enable_features!('scheduling')
    hook = create(:integrations_hook, :medelement, account: account)
    sync_run = Integrations::Medelement::SyncRun.create!(account: account, hook: hook)
    create(
      :scheduling_resource,
      account: account,
      custom_attributes: { 'medelement_specialist_code' => '' }
    )

    result = described_class.new(
      account: account,
      client: client,
      configuration: configuration,
      conflict_tracker: Integrations::Medelement::ConflictTracker.new(sync_run: sync_run)
    ).perform

    expect(result).to include(local_unlinked_count: 1, not_returned_count: 0)
    expect(
      Integrations::Medelement::SyncConflict.where(
        last_sync_run_id: sync_run.id,
        conflict_type: 'specialist_not_returned'
      )
    ).not_to exist
  end

  it 'rejects an empty injected snapshot without recording every linked specialist as missing' do
    account.enable_features!('scheduling')
    hook = create(:integrations_hook, :medelement, account: account)
    sync_run = Integrations::Medelement::SyncRun.create!(account: account, hook: hook)
    existing_resource = create(
      :scheduling_resource,
      account: account,
      custom_attributes: { 'medelement_specialist_code' => 'existing-specialist' }
    )

    expect do
      described_class.new(
        account: account,
        client: nil,
        configuration: configuration,
        source: { specialists: [], cabinets: [] },
        conflict_tracker: Integrations::Medelement::ConflictTracker.new(sync_run: sync_run)
      ).perform
    end.to raise_error(
      Integrations::Medelement::SpecialistsSnapshotService::IncompleteSnapshotError,
      'Medelement specialists snapshot is empty'
    )

    expect(existing_resource.reload).to be_active
    expect(Integrations::Medelement::SyncConflict.where(last_sync_run_id: sync_run.id)).to be_empty
  end

  it 'rejects an unstable live snapshot before applying any database changes' do
    existing_resource = create(
      :scheduling_resource,
      account: account,
      custom_attributes: {
        'medelement_specialist_code' => 'missing-from-partial-response',
        'medelement_last_seen_at' => 8.days.ago.iso8601
      }
    )
    stable_first_read = [
      {
        'specialistCode' => 'ME-SPEC-001',
        'userName' => 'Synthetic specialist'
      }
    ]
    allow(client).to receive(:specialists).and_return(stable_first_read, [])

    expect do
      described_class.new(account: account, client: client, configuration: configuration).perform
    end.to raise_error(
      Integrations::Medelement::SpecialistsSnapshotService::IncompleteSnapshotError,
      'Medelement specialists snapshot is empty'
    ).and not_change(account.scheduling_resources, :count)

    expect(existing_resource.reload).to be_active
  end

  it 'immediately deactivates a specialist missing from a validated live snapshot while preserving its appointments' do
    existing_resource = create(
      :scheduling_resource,
      account: account,
      custom_attributes: {
        'medelement_specialist_code' => 'missing-from-stable-partial-response',
        'medelement_last_seen_at' => 1.hour.ago.iso8601
      }
    )
    contact = create(:contact, account: account)
    appointment = create(
      :scheduling_appointment,
      account: account,
      resource: existing_resource,
      contact: contact,
      starts_at: 1.day.from_now,
      ends_at: 1.day.from_now + 30.minutes
    )

    described_class.new(account: account, client: client, configuration: configuration).perform

    expect(existing_resource.reload).not_to be_active
    expect(appointment.reload).to be_persisted
    expect(client).to have_received(:specialists).twice
  end

  it 'does not recreate work rules after the default schedule has already been seeded once' do
    resource = create(
      :scheduling_resource,
      account: account,
      custom_attributes: {
        'medelement_specialist_code' => '27492901726817790',
        'medelement_default_work_rules_seeded_at' => 1.day.ago.iso8601
      }
    )
    create(:scheduling_work_rule, resource: resource, weekday: 1, start_minute: 9 * 60, end_minute: 18 * 60)

    expect do
      described_class.new(account: account, client: client, configuration: configuration).perform
    end.not_to change(account.scheduling_work_rules, :count)
  end

  it 'keeps an intentionally empty schedule empty after a later specialist sync' do
    described_class.new(account: account, client: client, configuration: configuration).perform
    resource = account.scheduling_resources.last
    resource.work_rules.destroy_all

    described_class.new(account: account, client: client, configuration: configuration).perform

    expect(resource.reload.work_rules).to be_empty
    expect(resource.custom_attributes['medelement_default_work_rules_seeded_at']).to be_present
  end

  it 'records one invalid row and imports the remaining specialists' do
    allow(client).to receive(:specialists).and_return(
      [
        { 'specialistCode' => 'invalid-zone', 'userName' => 'Invalid', 'timezone' => 'Mars/Unknown' },
        { 'specialistCode' => 'valid-zone', 'userName' => 'Valid', 'timezone' => 'Asia/Almaty' }
      ]
    )
    tracker = instance_double(Integrations::Medelement::ConflictTracker, record!: true)

    result = described_class.new(account: account, client: client, configuration: configuration,
                                 conflict_tracker: tracker).perform

    expect(result).to include(provider_count: 2, imported_count: 1, skipped_count: 1)
    expect(account.scheduling_resources.pluck(:name)).to contain_exactly('Valid')
    expect(tracker).to have_received(:record!).with(
      hash_including(phase: 'specialists', entity_key: 'invalid-zone', conflict_type: 'invalid_specialist')
    )
  end

  it 'continues after a uniqueness error on one specialist row' do
    existing = create(:scheduling_resource, account: account,
                                            custom_attributes: { 'medelement_specialist_code' => 'duplicate-code' })
    allow(existing).to receive(:save!).and_raise(ActiveRecord::RecordNotUnique, 'synthetic conflict')
    allow(client).to receive(:specialists).and_return(
      [
        { 'specialistCode' => 'duplicate-code', 'userName' => 'Duplicate' },
        { 'specialistCode' => 'valid-code', 'userName' => 'Valid' }
      ]
    )
    tracker = instance_double(Integrations::Medelement::ConflictTracker, record!: true)
    sync = described_class.new(account: account, client: client, configuration: configuration,
                               conflict_tracker: tracker)
    allow(sync).to receive(:find_resource).and_call_original
    allow(sync).to receive(:find_resource).with('duplicate-code').and_return(existing)

    expect(sync.perform).to include(imported_count: 1, skipped_count: 1)
    expect(account.scheduling_resources.find_by("custom_attributes ->> 'medelement_specialist_code' = ?", 'valid-code')).to be_present
    expect(tracker).to have_received(:record!).with(hash_including(entity_key: 'duplicate-code', conflict_type: 'invalid_specialist'))
  end

  it 'replaces legacy 24/7 Medelement default rules with the new business schedule' do
    resource = create(
      :scheduling_resource,
      account: account,
      custom_attributes: {
        'medelement_specialist_code' => '27492901726817790',
        'medelement_default_work_rules_seeded_at' => 1.day.ago.iso8601
      }
    )

    (0..6).each do |weekday|
      create(
        :scheduling_work_rule,
        resource: resource,
        weekday: weekday,
        start_minute: 0,
        end_minute: 24 * 60,
        active: true
      )
    end

    described_class.new(account: account, client: client, configuration: configuration).perform

    expect(resource.reload.work_rules.order(:weekday).pluck(:weekday, :start_minute, :end_minute, :active)).to eq(expected_default_rules)
  end

  it 'imports the normalized specialist and cabinet contract without changing native resource ids' do
    existing_resource = create(
      :scheduling_resource,
      account: account,
      name: 'Old name',
      specialty: 'Manual specialty',
      custom_attributes: { 'medelement_specialist_code' => 'ME-SPEC-001' }
    )
    specialists = [
      {
        'specialistCode' => 'ME-SPEC-001',
        'fullName' => 'Imported specialist',
        'specialty' => 'Radiologist',
        'schedulePublished' => 1,
        'slotDurationMin' => 40,
        'cabinetCodes' => ['ME-CAB-001']
      }
    ]
    cabinets = [
      {
        'companyCabinetCode' => 'ME-CAB-001',
        'cabinetName' => 'MRI room',
        'cabinetNumber' => '101',
        'active' => true
      }
    ]

    described_class.new(
      account: account,
      client: nil,
      configuration: configuration,
      source: { specialists: specialists, cabinets: cabinets }
    ).perform

    resource = existing_resource.reload
    expect(resource).to have_attributes(
      id: existing_resource.id,
      name: 'Imported specialist',
      specialty: 'Radiologist',
      slot_duration_min: 40,
      active: true
    )
    expect(resource.custom_attributes['medelement_cabinets']).to contain_exactly(
      hash_including(
        'companyCabinetCode' => 'ME-CAB-001',
        'cabinetName' => 'MRI room'
      )
    )
  end

  it 'preserves a manual specialty when the provider sends no specialty' do
    resource = create(
      :scheduling_resource,
      account: account,
      specialty: 'Manual specialty',
      custom_attributes: { 'medelement_specialist_code' => '27492901726817790' }
    )

    described_class.new(account: account, client: client, configuration: configuration).perform

    expect(resource.reload.specialty).to eq('Manual specialty')

    allow(client).to receive(:specialists).and_return(
      [{ 'specialistCode' => '27492901726817790', 'userName' => 'Synthetic Doctor',
         'specialty' => 'Provider specialty', 'isSchedulePublished' => 1 }]
    )
    described_class.new(account: account, client: client, configuration: configuration).perform

    expect(resource.reload.specialty).to eq('Provider specialty')
  end

  it 'immediately deactivates imported specialists missing from the snapshot without waiting for the grace period' do
    now = Time.zone.parse('2026-07-28 10:00:00')
    stale_resource = create(
      :scheduling_resource,
      account: account,
      custom_attributes: {
        'medelement_specialist_code' => 'missing-stale',
        'medelement_last_seen_at' => (now - 8.days).iso8601
      }
    )
    recent_resource = create(
      :scheduling_resource,
      account: account,
      custom_attributes: {
        'medelement_specialist_code' => 'missing-recent',
        'medelement_last_seen_at' => (now - 1.hour).iso8601
      }
    )

    authoritative_source = { specialists: client.specialists, cabinets: [] }
    described_class.new(
      account: account,
      client: nil,
      configuration: configuration,
      source: authoritative_source,
      now: now
    ).perform

    expect(stale_resource.reload).not_to be_active
    expect(recent_resource.reload).not_to be_active
  end

  it 'records conflicting cabinet names and preserves the last accepted cabinet snapshot' do
    resource = create(
      :scheduling_resource,
      account: account,
      custom_attributes: {
        'medelement_specialist_code' => 'ME-SPEC-001',
        'medelement_cabinets' => [
          { 'companyCabinetCode' => 'ME-CAB-001', 'cabinetName' => 'Accepted room' }
        ]
      }
    )
    source = {
      specialists: [
        {
          'specialistCode' => 'ME-SPEC-001',
          'userName' => 'Imported specialist',
          'cabinetCodes' => ['ME-CAB-001']
        }
      ],
      cabinets: [
        { 'companyCabinetCode' => 'ME-CAB-001', 'cabinetName' => 'Room A' },
        { 'companyCabinetCode' => 'ME-CAB-001', 'cabinetName' => 'Room B' }
      ]
    }
    conflict_tracker = instance_double(Integrations::Medelement::ConflictTracker, record!: true)

    described_class.new(
      account: account,
      client: nil,
      configuration: configuration,
      source: source,
      conflict_tracker: conflict_tracker
    ).perform

    expect(resource.reload.custom_attributes['medelement_cabinets']).to contain_exactly(
      hash_including('companyCabinetCode' => 'ME-CAB-001', 'cabinetName' => 'Accepted room')
    )
    expect(conflict_tracker).to have_received(:record!).with(
      hash_including(
        phase: 'specialists',
        conflict_type: 'conflicting_cabinet_name',
        entity_key: 'ME-CAB-001',
        details: hash_including(cabinet_code: 'ME-CAB-001', variants_count: 2)
      )
    )
  end

  it 'bounds specialist DB writes by the shared near deadline and preserves outer timeouts on abort and success' do
    conn = Scheduling::Resource.connection
    conn.execute("SET LOCAL lock_timeout = '1900ms'")
    conn.execute("SET LOCAL statement_timeout = '2600ms'")
    elapsed = 0.0
    deadline = Integrations::Medelement::RequestDeadline.new(seconds: 19.0, clock: -> { elapsed })
    allow(client).to receive(:specialists) do
      elapsed += 6.0
      [{ 'specialistCode' => '27492901726817790', 'userName' => 'Сералиева Гульшат', 'isSchedulePublished' => 1 }]
    end

    existing = create(
      :scheduling_resource,
      account: account,
      name: 'Сералиева Гульшат',
      custom_attributes: { 'medelement_specialist_code' => '27492901726817790', 'medelement_last_seen_at' => 4.hours.ago.iso8601 }
    )
    observed_timeouts = nil
    allow(account.scheduling_resources).to receive(:find_by).and_wrap_original do |orig, *args, **kwargs|
      record = orig.call(*args, **kwargs)
      if record&.id == existing.id
        allow(record).to receive(:save!) do
          observed_timeouts = [conn.select_value('SHOW lock_timeout'), conn.select_value('SHOW statement_timeout')]
          raise ActiveRecord::LockWaitTimeout, 'PG::LockNotAvailable: ERROR: canceling statement due to lock timeout'
        end
      end
      record
    end

    expect do
      Integrations::Medelement::RequestRetryPolicy.with_near_deadline(deadline) do
        described_class.new(account: account, client: client, configuration: configuration).perform
      end
    end.to raise_error(Integrations::Medelement::RequestDeadline::ExceededError)

    expect(observed_timeouts).to eq(%w[7s 7s])
    expect([conn.select_value('SHOW lock_timeout'), conn.select_value('SHOW statement_timeout')]).to eq(%w[1900ms 2600ms])

    allow(account.scheduling_resources).to receive(:find_by).and_call_original
    elapsed = 0.0
    result = Integrations::Medelement::RequestRetryPolicy.with_near_deadline(deadline) do
      described_class.new(account: account, client: client, configuration: configuration).perform
    end
    expect(result).to include(imported_count: 1)
    expect([conn.select_value('SHOW lock_timeout'), conn.select_value('SHOW statement_timeout')]).to eq(%w[1900ms 2600ms])
  end

  it 'recomputes remaining DB deadline before each missing-specialist deactivation write (H1)' do
    conn = Scheduling::Resource.connection
    conn.execute("SET LOCAL lock_timeout = '1900ms'")
    conn.execute("SET LOCAL statement_timeout = '2600ms'")
    elapsed = 0.0
    deadline = Integrations::Medelement::RequestDeadline.new(seconds: 19.0, clock: -> { elapsed })
    allow(client).to receive(:specialists) do
      elapsed += 6.0
      [{ 'specialistCode' => '27492901726817790', 'userName' => 'Сералиева Гульшат', 'isSchedulePublished' => 1 }]
    end
    missing_first = create(:scheduling_resource, account: account, active: true,
                                                 custom_attributes: { 'medelement_specialist_code' => 'MISSING-1' })
    missing_second = create(:scheduling_resource, account: account, active: true,
                                                  custom_attributes: { 'medelement_specialist_code' => 'MISSING-2' })
    deactivation_timeouts = []
    allow(account.scheduling_resources).to receive(:where).and_wrap_original do |where_orig, *wargs, **wkwargs|
      rel = where_orig.call(*wargs, **wkwargs)
      allow(rel).to receive(:active).and_wrap_original do |act_orig|
        active_rel = act_orig.call
        allow(active_rel).to receive(:find_each).and_wrap_original do |each_orig, &blk|
          each_orig.call do |record|
            if [missing_first.id, missing_second.id].include?(record.id)
              allow(record).to receive(:update!).and_wrap_original do |orig, *args, **kwargs|
                deactivation_timeouts << [conn.select_value('SHOW lock_timeout'), conn.select_value('SHOW statement_timeout')]
                raise ActiveRecord::LockWaitTimeout, 'PG::LockNotAvailable: lock timeout' unless record.id == missing_first.id

                elapsed += 4.02
                orig.call(*args, **kwargs)
              end
            end
            blk.call(record)
          end
        end
        active_rel
      end
      rel
    end

    expect do
      Integrations::Medelement::RequestRetryPolicy.with_near_deadline(deadline) do
        described_class.new(account: account, client: client, configuration: configuration).perform
      end
    end.to raise_error(Integrations::Medelement::RequestDeadline::ExceededError)

    expect(deactivation_timeouts).to eq([%w[7s 7s], %w[2980ms 2980ms]])
    expect(missing_first.reload.active).to be(true)
    expect(missing_second.reload.active).to be(true)
    expect([conn.select_value('SHOW lock_timeout'), conn.select_value('SHOW statement_timeout')]).to eq(%w[1900ms 2600ms])
  end

  it 'recomputes remaining DB deadline before each legacy work-rule delete and preserves outer PG timeouts (R8 H1)' do
    conn = Scheduling::Resource.connection
    conn.execute("SET LOCAL lock_timeout = '1900ms'")
    conn.execute("SET LOCAL statement_timeout = '2600ms'")
    elapsed = 0.0
    deadline = Integrations::Medelement::RequestDeadline.new(seconds: 19.0, clock: -> { elapsed })
    attrs = { 'medelement_specialist_code' => '27492901726817790', 'medelement_default_work_rules_seeded_at' => 1.day.ago.iso8601 }
    existing = create(:scheduling_resource, account: account, active: true, custom_attributes: attrs)
    (0..6).each { |w| existing.work_rules.create!(account: account, weekday: w, start_minute: 0, end_minute: 1440, active: true) }
    allow(client).to receive(:specialists) do
      elapsed += 5.0
      [{ 'specialistCode' => '27492901726817790', 'userName' => 'Сералиева Гульшат', 'isSchedulePublished' => 1 }]
    end
    delete_timeouts = []
    fail_second = true
    allow(Integrations::Medelement::SpecialistWorkRulesSyncService).to receive(:new).and_wrap_original do |orig, **kwargs|
      svc = orig.call(**kwargs)
      allow(svc).to receive(:perform).and_wrap_original do |perf_orig, resource, **perf_kw|
        resource.work_rules.to_a.each do |rule|
          allow(rule).to receive(:destroy!).and_wrap_original do |destroy_orig, *args|
            delete_timeouts << [conn.select_value('SHOW lock_timeout'), conn.select_value('SHOW statement_timeout')]
            raise ActiveRecord::LockWaitTimeout, 'PG::LockNotAvailable: lock timeout' if fail_second && delete_timeouts.size == 2

            elapsed += 3.54 if fail_second
            destroy_orig.call(*args)
          end
        end
        perf_orig.call(resource, **perf_kw)
      end
      svc
    end

    expect do
      Integrations::Medelement::RequestRetryPolicy.with_near_deadline(deadline) do
        described_class.new(account: account, client: client, configuration: configuration).perform
      end
    end.to raise_error(Integrations::Medelement::RequestDeadline::ExceededError)

    expect(delete_timeouts).to eq([%w[9s 9s], %w[5460ms 5460ms]])
    expect(existing.work_rules.reload.count).to eq(7)
    expect([conn.select_value('SHOW lock_timeout'), conn.select_value('SHOW statement_timeout')]).to eq(%w[1900ms 2600ms])

    fail_second = false
    elapsed = 0.0
    Integrations::Medelement::RequestRetryPolicy.with_near_deadline(deadline) do
      described_class.new(account: account, client: client, configuration: configuration).perform
    end
    expect(existing.work_rules.reload.count).to eq(7)
    expect(existing.work_rules.where(start_minute: 540).count).to eq(7)
    expect([conn.select_value('SHOW lock_timeout'), conn.select_value('SHOW statement_timeout')]).to eq(%w[1900ms 2600ms])
  end
end

require 'rails_helper'

RSpec.describe Integrations::Medelement::ReceptionsDeltaService do
  let(:account) { create(:account).tap { |record| record.enable_features!('scheduling') } }
  let(:hook) { create(:integrations_hook, :medelement, account: account) }
  let(:client) { instance_double(Integrations::Medelement::Client) }
  let(:importer) { instance_double(Integrations::Medelement::ReceptionsSyncService, import_reported_reception!: true) }
  let(:service) { described_class.new(hook: hook, client: client) }

  before do
    hook.update!(settings: hook.settings.merge('incremental_receptions_enabled' => true))
    allow(Integrations::Medelement::ReceptionsSyncService).to receive(:new).and_return(importer)
    allow(client).to receive(:get_reception) do |reception_code:, **|
      detail_for(reception_code)
    end
  end

  def detail_for(code)
    {
      'RECEPTION_CODE' => code, 'PROFILE_CODE' => 'patient-1', 'COMPANY_CODE' => '412849431501753534',
      'SPECIALIST_CODE' => 'doctor-1', 'COMPANY_CABINET_CODE' => 'cabinet-1',
      'STARTTIME' => '2026-10-07 10:00:00', 'ENDTIME' => '2026-10-07 10:20:00',
      'SERVICES' => [], 'REMOVED' => 0
    }
  end

  it 'does not import a fetched reception after the hook is disabled during the provider read' do
    allow(client).to receive(:receptions_by_update_date).and_return([{ 'RECEPTION_CODE' => 'reception-1' }])
    allow(client).to receive(:get_reception) do
      Integrations::Hook.find(hook.id).update!(status: 'disabled')
      detail_for('reception-1')
    end

    expect { service.perform }.to raise_error(described_class::IntegrationChangedError)
    expect(importer).not_to have_received(:import_reported_reception!)
    expect(Integrations::Medelement::SyncCursor.find_by!(hook: hook, name: 'receptions_delta').last_success_at).to be_nil
  end

  it 'does not import a detail fetched under settings that changed while reading the provider' do
    allow(client).to receive(:receptions_by_update_date).and_return([{ 'RECEPTION_CODE' => 'reception-1' }])
    allow(client).to receive(:get_reception) do
      record = Integrations::Hook.find(hook.id)
      record.update!(settings: record.settings.merge('sync_receptions' => false))
      detail_for('reception-1')
    end

    expect { service.perform }.to raise_error(described_class::IntegrationChangedError)
    expect(importer).not_to have_received(:import_reported_reception!)
  end

  it 'fetches full details and advances the durable cursor only after applying every code' do
    allow(client).to receive(:receptions_by_update_date).and_return([{ 'receptionCode' => 'reception-1' }])

    result = service.perform

    cursor = Integrations::Medelement::SyncCursor.find_by!(hook: hook, name: 'receptions_delta')
    expect(result).to include(changed_codes: 1, applied: 1, complete: true)
    expect(cursor.value).to be_present
    expect(client).to have_received(:get_reception).with(reception_code: 'reception-1', version: :v2)
    expect(importer).to have_received(:import_reported_reception!)
      .with(hash_including('RECEPTION_CODE' => 'reception-1'), entry_cabinet_code: nil,
                                                               snapshot_version: { exists: false, updated_at: nil })
  end

  describe 'an integration that changes before the poll can finish' do
    let!(:cursor) do
      Integrations::Medelement::SyncCursor.create!(
        hook: hook, name: 'receptions_delta', value: 10.minutes.ago, last_success_at: 10.minutes.ago
      )
    end

    it 'keeps the old watermark when an empty response arrives after disable' do
      original = cursor.attributes.slice('value', 'last_success_at')
      allow(client).to receive(:receptions_by_update_date) do
        Integrations::Hook.find(hook.id).update!(status: 'disabled')
        []
      end

      expect { service.perform }.to raise_error(described_class::IntegrationChangedError)
      expect(cursor.reload.attributes.slice('value', 'last_success_at')).to eq(original)
    end

    it 'keeps the old watermark when settings change during an empty response' do
      original = cursor.attributes.slice('value', 'last_success_at')
      allow(client).to receive(:receptions_by_update_date) do
        record = Integrations::Hook.find(hook.id)
        record.update!(settings: record.settings.merge('sync_receptions' => false))
        []
      end

      expect { service.perform }.to raise_error(described_class::IntegrationChangedError)
      expect(cursor.reload.attributes.slice('value', 'last_success_at')).to eq(original)
    end

    it 'also fences a poll that skips every already seen detail' do
      original = cursor.attributes.slice('value', 'last_success_at')
      Integrations::Medelement::DeltaSeenReception.create!(
        hook: hook, reception_code: 'reception-1',
        change_marker: Integrations::Medelement::ReceptionChangeMarker.call(detail_for('reception-1')),
        processed_at: Time.current
      )
      allow(client).to receive(:receptions_by_update_date).and_return([{ 'RECEPTION_CODE' => 'reception-1' }])
      allow(client).to receive(:get_reception) do
        Integrations::Hook.find(hook.id).update!(status: 'disabled')
        detail_for('reception-1')
      end

      expect { service.perform }.to raise_error(described_class::IntegrationChangedError)
      expect(cursor.reload.attributes.slice('value', 'last_success_at')).to eq(original)
      expect(importer).not_to have_received(:import_reported_reception!)
    end
  end

  describe 'a newer full snapshot committed while the delta detail was in flight' do
    let!(:resource) do
      create(:scheduling_resource, account: account, timezone: 'Asia/Almaty',
                                   custom_attributes: { 'medelement_specialist_code' => 'doctor-1',
                                                        'medelement_cabinets' => [{ 'company_cabinet_code' => 'cabinet-1' }] })
    end
    let(:date) { Time.current.in_time_zone('Asia/Almaty').strftime('%Y-%m-%d') }
    let(:old_detail) { detail_for('reception-1').merge('STARTTIME' => "#{date} 10:00:00", 'ENDTIME' => "#{date} 10:20:00", 'ACTIVE' => 1) }
    let(:new_detail) { old_detail.merge('PATIENT_CODE' => 'patient-1', 'STARTTIME' => "#{date} 12:00:00", 'ENDTIME' => "#{date} 12:20:00") }
    let(:full_client) { instance_double(Integrations::Medelement::Client) }

    before do
      hook.update!(settings: hook.settings.merge('sync_patients' => false))
      hook.update!(settings: hook.settings.merge('sync_patients' => false))
      allow(Integrations::Medelement::ReceptionsSyncService).to receive(:new).and_call_original
      allow(full_client).to receive(:get_receptions).and_return([new_detail])
      allow(full_client).to receive(:get_reception).and_return(new_detail)
      allow(client).to receive(:receptions_by_update_date).and_return([{ 'RECEPTION_CODE' => 'reception-1' }])
      allow(client).to receive(:get_reception) do
        Integrations::Medelement::ReceptionsSyncService.new(
          account: account, client: full_client, configuration: Integrations::Medelement::Configuration.new(hook: hook)
        ).perform
        old_detail
      end
    end

    def expect_newer_snapshot_to_survive
      expect(service.perform).to include(applied: 0, skipped: 1, complete: true)
      appointments = account.scheduling_appointments.where(external_ref: 'medelement:reception:reception-1')
      expect(appointments.count).to eq(1)
      expect(appointments.first.starts_at.in_time_zone('Asia/Almaty').strftime('%H:%M')).to eq('12:00')
    end

    it 'does not overwrite an existing appointment with the older detail' do
      create(:scheduling_appointment, account: account, resource: resource, source: 'medelement',
                                      external_ref: 'medelement:reception:reception-1',
                                      starts_at: Time.zone.parse("#{date} 10:00:00"), ends_at: Time.zone.parse("#{date} 10:20:00"))
      expect_newer_snapshot_to_survive
    end

    it 'does not overwrite an appointment that the full snapshot created during the read' do
      expect_newer_snapshot_to_survive
    end

    it 'does not cancel the newer appointment from an older removal detail' do
      create(:scheduling_appointment, account: account, resource: resource, source: 'medelement',
                                      external_ref: 'medelement:reception:reception-1',
                                      starts_at: Time.zone.parse("#{date} 10:00:00"), ends_at: Time.zone.parse("#{date} 10:20:00"))
      allow(client).to receive(:get_reception) do
        Integrations::Medelement::ReceptionsSyncService.new(
          account: account, client: full_client, configuration: Integrations::Medelement::Configuration.new(hook: hook)
        ).perform
        old_detail.merge('REMOVED' => 1)
      end
      expect_newer_snapshot_to_survive
      expect(account.scheduling_appointments.find_by!(external_ref: 'medelement:reception:reception-1').status).not_to eq('cancelled')
    end
  end

  describe 'the cabinet of the update list' do
    def import_with_entries(entries)
      allow(client).to receive(:receptions_by_update_date).and_return(entries)
      service.perform
    end

    it 'passes the cabinet the entry of the code reports, in any of its spellings' do
      import_with_entries(
        [{ 'RECEPTION_CODE' => 'reception-1', 'COMPANY_CABINET_CODE' => 'cabinet-2' },
         { 'receptionCode' => 'reception-2', 'companyCabinetCode' => 'cabinet-3' }]
      )

      expect(importer).to have_received(:import_reported_reception!)
        .with(hash_including('RECEPTION_CODE' => 'reception-1'), entry_cabinet_code: 'cabinet-2',
                                                                 snapshot_version: { exists: false, updated_at: nil })
      expect(importer).to have_received(:import_reported_reception!)
        .with(hash_including('RECEPTION_CODE' => 'reception-2'), entry_cabinet_code: 'cabinet-3',
                                                                 snapshot_version: { exists: false, updated_at: nil })
    end

    it 'passes the agreed cabinet, preserves conflicting cabinets as an array, and passes nil when absent' do
      import_with_entries(
        [{ 'RECEPTION_CODE' => 'reception-1', 'COMPANY_CABINET_CODE' => 'cabinet-2' },
         { 'RECEPTION_CODE' => 'reception-1' },
         { 'RECEPTION_CODE' => 'reception-1', 'COMPANY_CABINET_CODE' => 'cabinet-2' },
         { 'RECEPTION_CODE' => 'reception-2', 'COMPANY_CABINET_CODE' => 'cabinet-2' },
         { 'RECEPTION_CODE' => 'reception-2', 'COMPANY_CABINET_CODE' => 'cabinet-3' },
         { 'RECEPTION_CODE' => 'reception-3', 'COMPANY_CABINET_CODE' => '' }]
      )

      expect(importer).to have_received(:import_reported_reception!)
        .with(hash_including('RECEPTION_CODE' => 'reception-1'), entry_cabinet_code: 'cabinet-2',
                                                                 snapshot_version: { exists: false, updated_at: nil })
      expect(importer).to have_received(:import_reported_reception!)
        .with(hash_including('RECEPTION_CODE' => 'reception-2'), entry_cabinet_code: %w[cabinet-2 cabinet-3],
                                                                 snapshot_version: { exists: false, updated_at: nil })
      expect(importer).to have_received(:import_reported_reception!)
        .with(hash_including('RECEPTION_CODE' => 'reception-3'), entry_cabinet_code: nil,
                                                                 snapshot_version: { exists: false, updated_at: nil })
    end

    it 'imports a reception of a multi-cabinet specialist with the cabinet of its entry, through the real import' do
      doctor = create(:scheduling_resource, account: account, timezone: 'Asia/Almaty',
                                            custom_attributes: { 'medelement_specialist_code' => 'doctor-1',
                                                                 'medelement_cabinets' => [{ 'company_cabinet_code' => 'cabinet-1' },
                                                                                           { 'company_cabinet_code' => 'cabinet-2' }] })
      hook.update!(settings: hook.settings.merge('sync_patients' => false))
      hook.update!(settings: hook.settings.merge('sync_patients' => false))
      allow(Integrations::Medelement::ReceptionsSyncService).to receive(:new).and_call_original
      allow(client).to receive(:get_reception) { |reception_code:, **| detail_for(reception_code).except('COMPANY_CABINET_CODE') }

      import_with_entries([{ 'RECEPTION_CODE' => 'reception-1' }, { 'RECEPTION_CODE' => 'reception-2', 'COMPANY_CABINET_CODE' => 'cabinet-2' }])

      first = Scheduling::Appointment.find_by!(external_ref: 'medelement:reception:reception-1')
      expect(first.resource_id).to eq(doctor.id)
      expect(first.custom_attributes['medelement_cabinet_code']).to be_nil
      expect(Scheduling::Appointment.find_by!(external_ref: 'medelement:reception:reception-2').custom_attributes)
        .to include('medelement_cabinet_code' => 'cabinet-2')
    end
  end

  it 'retains the cursor when applying a detail fails' do
    allow(client).to receive(:receptions_by_update_date).and_return([{ 'RECEPTION_CODE' => 'reception-1' }])
    allow(importer).to receive(:import_reported_reception!).and_raise(StandardError, 'apply failed')

    expect { service.perform }.to raise_error(StandardError, 'apply failed')
    cursor = Integrations::Medelement::SyncCursor.find_by!(hook: hook, name: 'receptions_delta')
    expect(cursor.value).to be_present
    expect(cursor.last_success_at).to be_nil
    expect(Integrations::Medelement::DeltaSeenReception.where(hook: hook)).to be_empty
  end

  it 'skips duplicates in the three-minute overlap without importing twice' do
    allow(client).to receive(:receptions_by_update_date).and_return([{ 'RECEPTION_CODE' => 'reception-1' }])

    service.perform
    result = service.perform

    expect(result).to include(applied: 0, skipped: 1)
    expect(importer).to have_received(:import_reported_reception!).once
    expect(client).to have_received(:get_reception).twice
    expect(Integrations::Medelement::DeltaSeenReception.where(hook: hook).count).to eq(1)
  end

  it 'keeps the first lower bound across a slow capped poll and advances only after draining' do
    entries = (1..201).map { |number| { 'RECEPTION_CODE' => format('reception-%03d', number) } }
    started_at = Time.current.change(sec: 0)
    lower_bound = (started_at - 3.minutes).in_time_zone(
      Integrations::Medelement::Configuration.new(hook: hook).time_zone
    ).strftime('%d.%m.%Y %H:%M')
    requests = []
    allow(client).to receive(:receptions_by_update_date) do |update_date_from:|
      requests << update_date_from
      travel 4.minutes if requests.one?
      update_date_from == lower_bound ? entries : []
    end

    travel_to(started_at) do
      first = service.perform
      cursor = Integrations::Medelement::SyncCursor.find_by!(hook: hook, name: 'receptions_delta')
      expect(first).to include(applied: 200, complete: false)
      expect(cursor.value).to eq(started_at - 3.minutes)
      expect(cursor.last_success_at).to be_nil

      second = service.perform
      expect(second).to include(applied: 1, skipped: 200, complete: true)
      expect(cursor.reload.value).to eq(started_at + 4.minutes)
      expect(requests).to eq([lower_bound, lower_bound])
      expect(importer).to have_received(:import_reported_reception!).exactly(201).times
    end
  end

  it 'skips details when the update list contains a complete marker already seen' do
    entry = detail_for('reception-1').merge('VISIT_STATUS_NAME' => 'завершена')
    (Integrations::Medelement::ReceptionChangeMarker::FIELDS - entry.keys).each { |field| entry[field] = nil }
    allow(client).to receive(:receptions_by_update_date).and_return([entry])
    allow(client).to receive(:get_reception).and_return(entry)

    expect(service.perform).to include(applied: 1, complete: true)
    expect(service.perform).to include(applied: 0, skipped: 1, complete: true)
    expect(client).to have_received(:get_reception).once
  end

  it 'keeps the first lower bound after a rate-limited update list request' do
    started_at = Time.current.change(sec: 0)
    requests = []
    allow(client).to receive(:receptions_by_update_date) do |update_date_from:|
      requests << update_date_from
      raise Integrations::Medelement::Client::ApiError.new('rate limited', status: 429) if requests.one?

      []
    end

    travel_to(started_at) do
      expect { service.perform }.to raise_error(Integrations::Medelement::Client::ApiError)
      cursor = Integrations::Medelement::SyncCursor.find_by!(hook: hook, name: 'receptions_delta')
      expect(cursor.value).to eq(started_at - 3.minutes)
      expect(cursor.last_success_at).to be_nil

      travel 6.minutes
      expect(service.perform).to include(complete: true)
      expect(requests.size).to eq(2)
      expect(requests.uniq.size).to eq(1)
    end
  end

  it 'marks an out-of-scope reception as observed without blocking other codes' do
    allow(client).to receive(:receptions_by_update_date).and_return([{ 'RECEPTION_CODE' => 'reception-1' }])
    allow(importer).to receive(:import_reported_reception!).and_raise(
      Integrations::Medelement::ReceptionsSyncService::OutOfScopeReception
    )

    expect(service.perform).to include(applied: 0, skipped: 1, complete: true)
    expect(Integrations::Medelement::DeltaSeenReception.where(hook: hook).count).to eq(1)
  end

  describe 'a reception the importer refuses' do
    let(:refusals) do
      {
        'StaleSnapshotError' => Integrations::Medelement::AppointmentSnapshotGuard::StaleSnapshotError.new('newer local change'),
        'InvalidReceptionError' => Integrations::Medelement::ReceptionsSyncService::InvalidReceptionError.new('missing end time'),
        'InvalidSnapshotError' => Integrations::Medelement::ReceptionServiceRows::InvalidSnapshotError.new('not a row'),
        'RecordInvalid' => ActiveRecord::RecordInvalid.new(Scheduling::Appointment.new),
        'Error' => Scheduling::Error.new(code: 'DUPLICATE_EXTERNAL_REF', message: 'external_ref is taken', status: :conflict)
      }
    end

    def refuse(code, error)
      allow(importer).to receive(:import_reported_reception!) do |detail, **|
        raise error if detail['RECEPTION_CODE'] == code

        true
      end
    end

    it 'is skipped, logged, and not masked with mark_seen!, while the poll continues with the next reception' do
      refusals.each_with_index do |(name, error), index|
        allow(client).to receive(:receptions_by_update_date).and_return(
          [{ 'RECEPTION_CODE' => "bad-#{index}" }, { 'RECEPTION_CODE' => "good-#{index}" }]
        )
        refuse("bad-#{index}", error)
        lines = []
        allow(Rails.logger).to receive(:warn) { |line| lines << line }

        result = service.perform

        expect(result).to include(changed_codes: 2, applied: 1, skipped: 1, complete: true), name
        expect(lines.grep(/MEDELEMENT::DELTA/)).to contain_exactly(a_string_matching(/\[MEDELEMENT::DELTA\] Skipping reception.*reason=\S*#{name}\z/))
        seen_scope = Integrations::Medelement::DeltaSeenReception.where(hook: hook, reception_code: ["bad-#{index}", "good-#{index}"])
        expect(seen_scope.pluck(:reception_code)).to eq(["good-#{index}"])
        Redis::Alfred.delete("MEDELEMENT_DELTA_PENDING_RETRIES::#{hook.id}")
      end
    end

    it 'retains transiently skipped receptions for retry even after the poll cursor advances past them (M1)' do
      allow(client).to receive(:receptions_by_update_date).and_return(
        [{ 'RECEPTION_CODE' => 'bad-1', 'COMPANY_CABINET_CODE' => 'cabinet-2' }, { 'RECEPTION_CODE' => 'good-1' }]
      )
      refuse('bad-1', Scheduling::Error.new(code: 'DUPLICATE_EXTERNAL_REF', message: 'conflict', status: :conflict))

      first = service.perform
      expect(first).to include(applied: 1, skipped: 1, complete: true)

      travel 5.minutes do
        allow(client).to receive(:receptions_by_update_date).and_return([])
        allow(importer).to receive(:import_reported_reception!).and_return(true)

        second = service.perform
        expect(second).to include(changed_codes: 1, applied: 1, skipped: 0, complete: true)
        expect(importer).to have_received(:import_reported_reception!)
          .with(hash_including('RECEPTION_CODE' => 'bad-1'), entry_cabinet_code: 'cabinet-2', snapshot_version: anything).twice

        third = service.perform
        expect(third).to include(changed_codes: 0, applied: 0, skipped: 0, complete: true)
      end
    end

    it 'does not stall the poll: the cursor advances and a transiently skipped reception imports once the refusal clears' do
      allow(client).to receive(:receptions_by_update_date).and_return([{ 'RECEPTION_CODE' => 'bad-1' }, { 'RECEPTION_CODE' => 'good-1' }])
      refuse('bad-1', Scheduling::Error.new(code: 'DUPLICATE_EXTERNAL_REF', message: 'external_ref is taken', status: :conflict))

      first = service.perform
      allow(importer).to receive(:import_reported_reception!).and_return(true)
      second = service.perform

      cursor = Integrations::Medelement::SyncCursor.find_by!(hook: hook, name: 'receptions_delta')
      expect(first).to include(applied: 1, skipped: 1, complete: true)
      expect(second).to include(applied: 1, skipped: 1, complete: true)
      expect(cursor.last_success_at).to be_present
      expect(importer).to have_received(:import_reported_reception!).exactly(3).times
    end

    it 'reads it again when MedElement changes the reception, which is a new change marker' do
      allow(client).to receive(:receptions_by_update_date).and_return([{ 'RECEPTION_CODE' => 'bad-1' }])
      refuse('bad-1', Integrations::Medelement::ReceptionsSyncService::InvalidReceptionError.new('missing end time'))
      service.perform

      allow(client).to receive(:get_reception) { |reception_code:, **| detail_for(reception_code).merge('ENDTIME' => '2026-10-07 10:40:00') }
      result = service.perform

      expect(result).to include(applied: 0, skipped: 1, complete: true)
      expect(importer).to have_received(:import_reported_reception!).twice
    end

    it 'logs no reception code or message: only a digest of the code and the class of the refusal' do
      allow(client).to receive(:receptions_by_update_date).and_return([{ 'RECEPTION_CODE' => 'bad-1' }])
      refuse('bad-1', Integrations::Medelement::ReceptionsSyncService::InvalidReceptionError.new('patient-secret-name'))
      lines = []
      allow(Rails.logger).to receive(:warn) { |line| lines << line }

      service.perform

      expect(lines.join).to include('hook=', 'entity_digest=', 'InvalidReceptionError')
      expect(lines.join).not_to include('bad-1')
      expect(lines.join).not_to include('patient-secret-name')
    end

    it 'still stops on an error that is not a refusal of one reception, and keeps the cursor' do
      allow(client).to receive(:receptions_by_update_date).and_return([{ 'RECEPTION_CODE' => 'bad-1' }, { 'RECEPTION_CODE' => 'good-1' }])
      refuse('bad-1', StandardError.new('database is gone'))

      expect { service.perform }.to raise_error(StandardError, 'database is gone')
      expect(Integrations::Medelement::SyncCursor.find_by!(hook: hook, name: 'receptions_delta').last_success_at).to be_nil
    end

    it 'is the same list of refusals the stale status reconciliation skips' do
      expect(Integrations::Medelement::StaleStatusReconciler::SKIPPED_ERRORS).to equal(described_class::SKIPPED_ERRORS)
    end
  end

  describe 'through the real import' do
    let!(:doctor) do
      create(:scheduling_resource, account: account, timezone: 'Asia/Almaty',
                                   custom_attributes: { 'medelement_specialist_code' => 'doctor-1',
                                                        'medelement_cabinets' => [{ 'company_cabinet_code' => 'cabinet-1' }] })
    end

    before do
      hook.update!(settings: hook.settings.merge('sync_patients' => false))
      hook.update!(settings: hook.settings.merge('sync_patients' => false))
      allow(Integrations::Medelement::ReceptionsSyncService).to receive(:new).and_call_original
      allow(client).to receive(:get_reception) do |reception_code:, **|
        ends_at = reception_code == 'bad-1' ? '2026-10-07 09:00:00' : '2026-10-07 10:20:00'
        detail_for(reception_code).except('COMPANY_CABINET_CODE').merge('ENDTIME' => ends_at)
      end
    end

    it 'imports the receptions after one whose time range is invalid, and counts the invalid one as skipped' do
      allow(client).to receive(:receptions_by_update_date).and_return([{ 'RECEPTION_CODE' => 'bad-1' }, { 'RECEPTION_CODE' => 'good-1' }])

      result = service.perform

      expect(result).to include(changed_codes: 2, applied: 1, skipped: 1, complete: true)
      expect(Scheduling::Appointment.where(external_ref: 'medelement:reception:bad-1')).to be_empty
      expect(Scheduling::Appointment.find_by!(external_ref: 'medelement:reception:good-1')).to have_attributes(resource_id: doctor.id)
    end
  end

  it 'uses the sync_near priority lane when constructing its default MedElement client' do
    expect(Integrations::Medelement::Client).to receive(:new)
      .with(hash_including(lane: :sync_near)).and_return(client)

    described_class.new(hook: hook)
  end

  it 'processes unseen reception codes ahead of previously seen codes while still applying secondary overlap updates' do
    Integrations::Medelement::DeltaSeenReception.create!(
      hook: hook,
      reception_code: 'reception-001',
      change_marker: 'stale-marker',
      processed_at: 2.minutes.ago
    )
    entries = [{ 'RECEPTION_CODE' => 'reception-001' }, { 'RECEPTION_CODE' => 'reception-002' }]
    allow(client).to receive(:receptions_by_update_date).and_return(entries)
    fetched_order = []
    allow(client).to receive(:get_reception) do |reception_code:, **|
      fetched_order << reception_code
      detail_for(reception_code)
    end

    result = service.perform

    expect(fetched_order).to eq(%w[reception-002 reception-001])
    expect(result).to include(changed_codes: 2, applied: 2, skipped: 0, complete: true)
  end

  it 'keeps the cursor fixed when MAX_CHANGED stops mid-backlog before previously seen codes are verified' do
    stub_const("#{described_class}::MAX_CHANGED", 1)
    cursor = Integrations::Medelement::SyncCursor.create!(
      hook: hook, name: described_class::CURSOR_NAME, value: 15.minutes.ago, last_success_at: 15.minutes.ago
    )
    original_cursor_value = cursor.value
    Integrations::Medelement::DeltaSeenReception.create!(
      hook: hook, reception_code: 'reception-001', change_marker: 'stale-marker', processed_at: 2.minutes.ago
    )
    allow(client).to receive(:receptions_by_update_date).and_return(
      [{ 'RECEPTION_CODE' => 'reception-001' }, { 'RECEPTION_CODE' => 'reception-002' }]
    )
    allow(client).to receive(:get_reception) { |reception_code:, **| detail_for(reception_code) }

    first_poll = service.perform
    expect(first_poll).to include(changed_codes: 2, applied: 1, skipped: 0, complete: false)
    expect(cursor.reload.value).to be_within(1.second).of(original_cursor_value)

    second_poll = service.perform
    expect(second_poll).to include(changed_codes: 2, applied: 1, skipped: 0, complete: false)
    expect(cursor.reload.value).to be_within(1.second).of(original_cursor_value)

    third_poll = service.perform
    expect(third_poll).to include(changed_codes: 2, applied: 0, skipped: 2, complete: true)
    expect(cursor.reload.value).to be > original_cursor_value
  end

  it 'does not call MedElement or reconcile absences when the flag is off' do
    hook.update!(settings: hook.settings.merge('incremental_receptions_enabled' => false))

    expect(service.perform).to eq(:disabled)
    expect(client).not_to have_received(:get_reception)
    expect(Integrations::Medelement::MissingAppointmentReconciler).not_to receive(:new)
  end

  describe 'end-to-end delta import followed by full sweep audit' do
    let(:configuration) { Integrations::Medelement::Configuration.new(hook: hook) }
    let!(:multi_cabinet_doctor) do
      create(
        :scheduling_resource,
        account: account,
        custom_attributes: {
          'medelement_specialist_code' => 'doctor-2',
          'medelement_cabinets' => [{ 'company_cabinet_code' => 'cabinet-2' }, { 'company_cabinet_code' => 'cabinet-3' }]
        }
      )
    end

    it 'imports a multi-cabinet reception without COMPANY_CABINET_CODE and produces zero false DeltaMiss on full sweep' do
      hook.update!(settings: hook.settings.merge('sync_patients' => false))
      allow(Integrations::Medelement::ReceptionsSyncService).to receive(:new).and_call_original
      allow(Integrations::Medelement::CronScheduleService).to receive(:new)
        .and_return(instance_double(Integrations::Medelement::CronScheduleService, sync!: true))

      delta_detail = {
        'RECEPTION_CODE' => 'rx-parity-1',
        'PROFILE_CODE' => 'patient-1',
        'COMPANY_CODE' => configuration.organization_id,
        'SPECIALIST_CODE' => 'doctor-2',
        'STARTTIME' => '07.10.2026 10:00',
        'ENDTIME' => '07.10.2026 10:20',
        'ACTIVE' => '1',
        'REMOVED' => '0',
        'SERVICES' => [{ 'CODE' => 'svc-1', 'PRICE' => 5000.0 }]
      }
      list_row = {
        'RECEPTION_CODE' => 'rx-parity-1',
        'PATIENT_CODE' => 'patient-1',
        'COMPANY_CABINET_CODE' => 'cabinet-2',
        'specialistCode' => 'doctor-2',
        'STARTTIME' => '2026-10-07 10:00:00',
        'ENDTIME' => '2026-10-07 10:20:00',
        'ACTIVE' => 1,
        'REMOVED' => 0,
        'PAID' => 0,
        'NOTIFY' => 1,
        'MARKER_CODE' => 'm-1',
        'UPDATE_DATE' => '07.10.2026 09:55:00'
      }
      allow(client).to receive(:receptions_by_update_date).and_return([{ 'RECEPTION_CODE' => 'rx-parity-1' }])
      allow(client).to receive(:get_reception).with(reception_code: 'rx-parity-1', version: :v2).and_return(delta_detail)
      allow(client).to receive(:get_receptions) do |company_cabinet_code:, **|
        company_cabinet_code == 'cabinet-2' ? [list_row] : []
      end

      expect(service.perform).to include(applied: 1, skipped: 0, complete: true)
      appointment = Scheduling::Appointment.find_by!(external_ref: 'medelement:reception:rx-parity-1')
      expect(appointment.resource_id).to eq(multi_cabinet_doctor.id)

      full_sync = Integrations::Medelement::ReceptionsSyncService.new(
        account: account, client: client, configuration: configuration, hook: hook
      )
      full_sync.perform

      expect(appointment.reload.custom_attributes['medelement_cabinet_code']).to eq('cabinet-2')
      expect(Integrations::Medelement::DeltaMissCandidate.where(hook: hook)).to be_empty
      expect(Integrations::Medelement::DeltaMiss.where(hook: hook)).to be_empty
      backoff = Integrations::Medelement::SyncCursor.find_by!(hook: hook, name: 'receptions_full_sweep_backoff')
      expect(backoff.current_interval_seconds).to be > Integrations::Medelement::DeltaMissAudit::DEFAULT_SWEEP_SECONDS
    end

    it 'refuses conflicting foreign cabinets and later imports when the explicit cabinet switches to an allowed one (H1)' do
      hook.update!(settings: hook.settings.merge('sync_patients' => false))
      allow(Integrations::Medelement::ReceptionsSyncService).to receive(:new).and_call_original
      detail = {
        'RECEPTION_CODE' => 'rx-h1', 'PROFILE_CODE' => 'patient-1', 'COMPANY_CODE' => configuration.organization_id,
        'SPECIALIST_CODE' => 'doctor-2', 'STARTTIME' => '07.10.2026 10:00', 'ENDTIME' => '07.10.2026 10:20',
        'ACTIVE' => '1', 'REMOVED' => '0', 'SERVICES' => [{ 'CODE' => 'svc-1', 'PRICE' => 5000 }]
      }
      allow(client).to receive(:get_reception).with(reception_code: 'rx-h1', version: :v2).and_return(detail)
      allow(client).to receive(:receptions_by_update_date).and_return(
        [{ 'RECEPTION_CODE' => 'rx-h1', 'COMPANY_CABINET_CODE' => 'foreign-1' },
         { 'RECEPTION_CODE' => 'rx-h1', 'COMPANY_CABINET_CODE' => 'foreign-2' }]
      )

      expect(service.perform).to include(applied: 0, skipped: 1, complete: true)
      expect(Scheduling::Appointment.find_by(external_ref: 'medelement:reception:rx-h1')).to be_nil

      allow(client).to receive(:receptions_by_update_date).and_return(
        [{ 'RECEPTION_CODE' => 'rx-h1', 'COMPANY_CABINET_CODE' => 'cabinet-2' }]
      )
      expect(service.perform).to include(applied: 1, skipped: 0, complete: true)
      appointment = Scheduling::Appointment.find_by!(external_ref: 'medelement:reception:rx-h1')
      expect(appointment.custom_attributes['medelement_cabinet_code']).to eq('cabinet-2')
    end

    it 'updates primary service when two services swap order (H2a)' do
      hook.update!(settings: hook.settings.merge('sync_patients' => false))
      allow(Integrations::Medelement::ReceptionsSyncService).to receive(:new).and_call_original
      svc_a = create(:scheduling_service, account: account, name: 'Consult A', custom_attributes: { 'medelement_nomenclature_code' => 'svc-a' })
      svc_b = create(:scheduling_service, account: account, name: 'Consult B', custom_attributes: { 'medelement_nomenclature_code' => 'svc-b' })
      base_detail = {
        'RECEPTION_CODE' => 'rx-h2a', 'PROFILE_CODE' => 'patient-1', 'COMPANY_CODE' => configuration.organization_id,
        'SPECIALIST_CODE' => 'doctor-2', 'STARTTIME' => '07.10.2026 10:00', 'ENDTIME' => '07.10.2026 10:20',
        'ACTIVE' => '1', 'REMOVED' => '0',
        'SERVICES' => [{ 'NOMENCLATURE_CODE' => 'svc-a', 'PRICE' => 5000 }, { 'NOMENCLATURE_CODE' => 'svc-b', 'PRICE' => 7000 }]
      }
      allow(client).to receive(:receptions_by_update_date).and_return([{ 'RECEPTION_CODE' => 'rx-h2a', 'COMPANY_CABINET_CODE' => 'cabinet-2' }])
      allow(client).to receive(:get_reception).with(reception_code: 'rx-h2a', version: :v2).and_return(base_detail)

      expect(service.perform).to include(applied: 1)
      appointment = Scheduling::Appointment.find_by!(external_ref: 'medelement:reception:rx-h2a')
      expect(appointment.service_id).to eq(svc_a.id)

      swapped = base_detail.merge('SERVICES' => base_detail['SERVICES'].reverse)
      allow(client).to receive(:get_reception).with(reception_code: 'rx-h2a', version: :v2).and_return(swapped)
      expect(service.perform).to include(applied: 1)
      expect(appointment.reload.service_id).to eq(svc_b.id)
    end

    it 're-applies rescheduling back to an earlier original slot (H2b)' do
      hook.update!(settings: hook.settings.merge('sync_patients' => false))
      allow(Integrations::Medelement::ReceptionsSyncService).to receive(:new).and_call_original
      slot_a = {
        'RECEPTION_CODE' => 'rx-h2b', 'PROFILE_CODE' => 'patient-1', 'COMPANY_CODE' => configuration.organization_id,
        'SPECIALIST_CODE' => 'doctor-2', 'STARTTIME' => '07.10.2026 10:00', 'ENDTIME' => '07.10.2026 10:20',
        'ACTIVE' => '1', 'REMOVED' => '0', 'SERVICES' => []
      }
      slot_b = slot_a.merge('STARTTIME' => '07.10.2026 11:00', 'ENDTIME' => '07.10.2026 11:20')
      allow(client).to receive(:receptions_by_update_date).and_return([{ 'RECEPTION_CODE' => 'rx-h2b', 'COMPANY_CABINET_CODE' => 'cabinet-2' }])
      allow(client).to receive(:get_reception).with(reception_code: 'rx-h2b', version: :v2).and_return(slot_a)

      expect(service.perform).to include(applied: 1)
      appointment = Scheduling::Appointment.find_by!(external_ref: 'medelement:reception:rx-h2b')

      allow(client).to receive(:get_reception).with(reception_code: 'rx-h2b', version: :v2).and_return(slot_b)
      expect(service.perform).to include(applied: 1)
      expect(appointment.reload.starts_at).to eq(ActiveSupport::TimeZone['Asia/Almaty'].parse('2026-10-07 11:00:00'))

      allow(client).to receive(:get_reception).with(reception_code: 'rx-h2b', version: :v2).and_return(slot_a)
      expect(service.perform).to include(applied: 1)
      expect(appointment.reload.starts_at).to eq(ActiveSupport::TimeZone['Asia/Almaty'].parse('2026-10-07 10:00:00'))
    end

    it 'detects full-sweep no-show status updates in audit without stepping up backoff and avoids local/UTC false misses (H2c, H2d)' do
      hook.update!(settings: hook.settings.merge('sync_patients' => false))
      allow(Integrations::Medelement::ReceptionsSyncService).to receive(:new).and_call_original
      allow(Integrations::Medelement::CronScheduleService).to receive(:new)
        .and_return(instance_double(Integrations::Medelement::CronScheduleService, sync!: true))

      delta_detail = {
        'RECEPTION_CODE' => 'rx-h2cd', 'PROFILE_CODE' => 'patient-1', 'COMPANY_CODE' => configuration.organization_id,
        'SPECIALIST_CODE' => 'doctor-2', 'STARTTIME' => '07.10.2026 10:00', 'ENDTIME' => '07.10.2026 10:20',
        'ACTIVE' => '1', 'REMOVED' => '0', 'SERVICES' => [{ 'CODE' => 'svc-1', 'PRICE' => 5000 }]
      }
      allow(client).to receive(:receptions_by_update_date).and_return([{ 'RECEPTION_CODE' => 'rx-h2cd' }])
      allow(client).to receive(:get_reception).with(reception_code: 'rx-h2cd', version: :v2).and_return(delta_detail)
      expect(service.perform).to include(applied: 1, complete: true)

      # H2d: full sweep returns same instant in UTC -> 0 false misses
      utc_list_row = {
        'RECEPTION_CODE' => 'rx-h2cd', 'PATIENT_CODE' => 'patient-1', 'COMPANY_CABINET_CODE' => 'cabinet-2',
        'specialistCode' => 'doctor-2', 'STARTTIME' => '2026-10-07T05:00:00Z', 'ENDTIME' => '2026-10-07T05:20:00Z',
        'ACTIVE' => 1, 'REMOVED' => 0
      }
      allow(client).to receive(:get_receptions) { |company_cabinet_code:, **| company_cabinet_code == 'cabinet-2' ? [utc_list_row] : [] }
      Integrations::Medelement::ReceptionsSyncService.new(account: account, client: client, configuration: configuration, hook: hook).perform
      expect(Integrations::Medelement::DeltaMissCandidate.where(hook: hook)).to be_empty

      # H2c: full sweep receives no-show flag from list -> candidate recorded, backoff NOT stepped up further
      backoff = Integrations::Medelement::SyncCursor.find_by!(hook: hook, name: 'receptions_full_sweep_backoff')
      backoff.update!(current_interval_seconds: Integrations::Medelement::DeltaMissAudit::DEFAULT_SWEEP_SECONDS)
      no_show_row = utc_list_row.merge('VISIT_STATUS_NAME' => 'неявка')
      allow(client).to receive(:get_receptions) { |company_cabinet_code:, **| company_cabinet_code == 'cabinet-2' ? [no_show_row] : [] }
      Integrations::Medelement::ReceptionsSyncService.new(account: account, client: client, configuration: configuration, hook: hook).perform

      appointment = Scheduling::Appointment.find_by!(external_ref: 'medelement:reception:rx-h2cd')
      expect(appointment.status).to eq('no_show')
      expect(Integrations::Medelement::DeltaMissCandidate.where(hook: hook, reception_code: 'rx-h2cd').count).to eq(1)
      expect(backoff.reload.current_interval_seconds).to eq(Integrations::Medelement::DeltaMissAudit::DEFAULT_SWEEP_SECONDS)
    end

    it 'refreshes reception card when list row has SERVICES, unchanged base fields, and newer UPDATED_AT (QA R2 H3)' do
      hook.update!(settings: hook.settings.merge('sync_patients' => false))
      allow(Integrations::Medelement::ReceptionsSyncService).to receive(:new).and_call_original

      list_v1 = {
        'RECEPTION_CODE' => 'rx-h3', 'PATIENT_CODE' => 'patient-1', 'SPECIALIST_CODE' => 'doctor-2',
        'STARTTIME' => '07.10.2026 10:00', 'ENDTIME' => '07.10.2026 10:20', 'ACTIVE' => '1', 'REMOVED' => '0',
        'SERVICES' => [{ 'CODE' => 'svc-1', 'PRICE' => 5000 }], 'UPDATED_AT' => '07.10.2026 10:05:00'
      }
      detail_v1 = list_v1.merge('PROFILE_CODE' => 'patient-1', 'COMPANY_CODE' => configuration.organization_id, 'VISIT_STATUS_NAME' => 'пришел')
      detail_v2 = detail_v1.merge('VISIT_STATUS_NAME' => 'неявка', 'UPDATED_AT' => '07.10.2026 10:15:00')

      allow(client).to receive(:receptions_by_update_date).and_return([list_v1], [list_v1.merge('UPDATED_AT' => '07.10.2026 10:15:00')])
      allow(client).to receive(:get_reception).with(reception_code: 'rx-h3', version: :v2).and_return(detail_v1, detail_v2)

      expect(service.perform).to include(applied: 1)
      expect(service.perform).to include(applied: 1)
      expect(client).to have_received(:get_reception).with(reception_code: 'rx-h3', version: :v2).twice
      expect(Scheduling::Appointment.find_by!(external_ref: 'medelement:reception:rx-h3').status).to eq('no_show')
    end

    it 're-imports a previously out_of_scope reception once the specialist gains that cabinet even with identical MedElement payload (QA R2 M1)' do
      hook.update!(settings: hook.settings.merge('sync_patients' => false))
      allow(Integrations::Medelement::ReceptionsSyncService).to receive(:new).and_call_original

      row = { 'RECEPTION_CODE' => 'rx-m1', 'SPECIALIST_CODE' => 'doctor-2', 'COMPANY_CABINET_CODE' => 'cabinet-new' }
      detail = {
        'RECEPTION_CODE' => 'rx-m1', 'PROFILE_CODE' => 'patient-1', 'COMPANY_CODE' => configuration.organization_id,
        'SPECIALIST_CODE' => 'doctor-2', 'COMPANY_CABINET_CODE' => 'cabinet-new',
        'STARTTIME' => '07.10.2026 10:00', 'ENDTIME' => '07.10.2026 10:20',
        'ACTIVE' => '1', 'REMOVED' => '0', 'SERVICES' => [{ 'CODE' => 'svc-1', 'PRICE' => 5000 }]
      }
      allow(client).to receive(:receptions_by_update_date).and_return([row])
      allow(client).to receive(:get_reception).with(reception_code: 'rx-m1', version: :v2).and_return(detail)

      expect(service.perform).to include(applied: 0, skipped: 1)
      expect(Scheduling::Appointment.find_by(external_ref: 'medelement:reception:rx-m1')).to be_nil

      doctor = account.scheduling_resources.find_by!("custom_attributes ->> 'medelement_specialist_code' = 'doctor-2'")
      doctor.update!(custom_attributes: doctor.custom_attributes.merge(
        'medelement_cabinets' => [{ 'company_cabinet_code' => 'cabinet-2' }, { 'company_cabinet_code' => 'cabinet-new' }]
      ))

      expect(service.perform).to include(applied: 1, skipped: 0)
      expect(Scheduling::Appointment.find_by(external_ref: 'medelement:reception:rx-m1')).to be_present
    end

    it 'records a miss candidate when full sweep returns A -> B -> A with newer UPDATED_AT (QA R2 M2)' do
      hook.update!(settings: hook.settings.merge('sync_patients' => false))
      allow(Integrations::Medelement::ReceptionsSyncService).to receive(:new).and_call_original
      allow(Integrations::Medelement::CronScheduleService).to receive(:new)
        .and_return(instance_double(Integrations::Medelement::CronScheduleService, sync!: true))

      state_a = {
        'RECEPTION_CODE' => 'rx-m2', 'PROFILE_CODE' => 'patient-1', 'COMPANY_CODE' => configuration.organization_id,
        'SPECIALIST_CODE' => 'doctor-2', 'STARTTIME' => '07.10.2026 10:00', 'ENDTIME' => '07.10.2026 10:20',
        'ACTIVE' => '1', 'REMOVED' => '0', 'SERVICES' => [{ 'CODE' => 'svc-1', 'PRICE' => 5000 }]
      }
      state_b = state_a.merge('STARTTIME' => '07.10.2026 11:00', 'ENDTIME' => '07.10.2026 11:20')

      allow(client).to receive(:receptions_by_update_date).and_return([{ 'RECEPTION_CODE' => 'rx-m2' }])
      newer_updated_at = 1.minute.from_now.in_time_zone('Asia/Almaty').strftime('%d.%m.%Y %H:%M:%S')
      allow(client).to receive(:get_reception).with(reception_code: 'rx-m2', version: :v2)
                                              .and_return(state_a, state_b, state_a.merge('UPDATED_AT' => newer_updated_at))
      expect(service.perform).to include(applied: 1, complete: true)
      expect(service.perform).to include(applied: 1, complete: true)

      newer_a_row = {
        'RECEPTION_CODE' => 'rx-m2', 'PATIENT_CODE' => 'patient-1', 'COMPANY_CABINET_CODE' => 'cabinet-2',
        'specialistCode' => 'doctor-2', 'STARTTIME' => '2026-10-07T05:00:00Z', 'ENDTIME' => '2026-10-07T05:20:00Z',
        'ACTIVE' => 1, 'REMOVED' => 0, 'UPDATED_AT' => newer_updated_at
      }
      allow(client).to receive(:get_receptions) { |company_cabinet_code:, **| company_cabinet_code == 'cabinet-2' ? [newer_a_row] : [] }
      Integrations::Medelement::ReceptionsSyncService.new(account: account, client: client, configuration: configuration, hook: hook).perform

      expect(Scheduling::Appointment.find_by!(external_ref: 'medelement:reception:rx-m2').starts_at)
        .to eq(ActiveSupport::TimeZone['Asia/Almaty'].parse('2026-10-07 10:00:00'))
      expect(Integrations::Medelement::DeltaMissCandidate.where(hook: hook, reception_code: 'rx-m2').count).to eq(1)
    end

    it 'preserves existing Redis retry queue and holds cursor on Redis read timeout (QA R2 M3a)' do
      cursor = Integrations::Medelement::SyncCursor.create!(
        hook: hook, name: 'receptions_delta', value: 10.minutes.ago, last_success_at: 10.minutes.ago
      )
      original_value = cursor.value
      original_success = cursor.last_success_at
      retry_key = "MEDELEMENT_DELTA_PENDING_RETRIES::#{hook.id}"
      existing_payload = { 'rx-old' => { 'entries' => [{ 'RECEPTION_CODE' => 'rx-old' }], 'at' => Time.current.to_i } }.to_json
      Redis::Alfred.set(retry_key, existing_payload, ex: 3600)

      allow(Redis::Alfred).to receive(:get).with(retry_key).and_raise(Redis::TimeoutError, 'read timeout')
      allow(client).to receive(:receptions_by_update_date).and_return([])

      result = service.perform

      expect(result[:complete]).to be(false)
      expect(cursor.reload.value.to_i).to eq(original_value.to_i)
      expect(cursor.last_success_at.to_i).to eq(original_success.to_i)
      allow(Redis::Alfred).to receive(:get).and_call_original
      expect(JSON.parse(Redis::Alfred.get(retry_key))).to have_key('rx-old')
    ensure
      Redis::Alfred.delete("MEDELEMENT_DELTA_PENDING_RETRIES::#{hook.id}")
    end

    it 'does not evict existing retries at 200 capacity and holds cursor on overflow (QA R2 M3b)' do
      cursor = Integrations::Medelement::SyncCursor.create!(
        hook: hook, name: 'receptions_delta', value: 10.minutes.ago, last_success_at: 10.minutes.ago
      )
      original_value = cursor.value
      retry_key = "MEDELEMENT_DELTA_PENDING_RETRIES::#{hook.id}"
      now_i = Time.current.to_i
      full_queue = (1..200).to_h { |i| [format('rx-%03d', i), { 'entries' => [{ 'RECEPTION_CODE' => format('rx-%03d', i) }], 'at' => now_i }] }
      Redis::Alfred.set(retry_key, full_queue.to_json, ex: 3600)

      allow(client).to receive(:receptions_by_update_date).and_return([{ 'RECEPTION_CODE' => 'rx-201' }])
      allow(client).to receive(:get_reception) do |reception_code:, **|
        {
          'RECEPTION_CODE' => reception_code, 'PROFILE_CODE' => 'patient-1', 'COMPANY_CODE' => configuration.organization_id,
          'SPECIALIST_CODE' => 'doctor-2', 'STARTTIME' => '07.10.2026 10:00', 'ENDTIME' => '07.10.2026 10:20', 'SERVICES' => []
        }
      end
      failing_sync = instance_double(Integrations::Medelement::ReceptionsSyncService)
      allow(failing_sync).to receive(:import_reported_reception!)
        .and_raise(Integrations::Medelement::ReceptionsSyncService::InvalidReceptionError, 'transient')
      allow(Integrations::Medelement::ReceptionsSyncService).to receive(:new).and_return(failing_sync)

      result = service.perform

      expect(result[:complete]).to be(false)
      expect(cursor.reload.value.to_i).to eq(original_value.to_i)
      stored = JSON.parse(Redis::Alfred.get(retry_key))
      expect(stored.size).to eq(200)
      expect(stored).to include('rx-001', 'rx-200')
      expect(stored).not_to have_key('rx-201')
    ensure
      Redis::Alfred.delete("MEDELEMENT_DELTA_PENDING_RETRIES::#{hook.id}")
    end

    it 'deduplicates cabinets and enforces a strict per-entry Redis byte bound for 5000 duplicate rows (QA R2 L1)' do
      retry_key = "MEDELEMENT_DELTA_PENDING_RETRIES::#{hook.id}"
      rows = Array.new(5000) { |i| { 'RECEPTION_CODE' => 'rx-bloat', 'COMPANY_CABINET_CODE' => "cabinet-#{i % 3}", 'EXTRA' => 'x' * 50 } }
      allow(client).to receive(:receptions_by_update_date).and_return(rows)
      allow(client).to receive(:get_reception).with(reception_code: 'rx-bloat', version: :v2).and_return(
        'RECEPTION_CODE' => 'rx-bloat', 'PROFILE_CODE' => 'patient-1', 'COMPANY_CODE' => configuration.organization_id,
        'SPECIALIST_CODE' => 'doctor-2', 'STARTTIME' => '07.10.2026 10:00', 'ENDTIME' => '07.10.2026 10:20', 'SERVICES' => []
      )
      failing_sync = instance_double(Integrations::Medelement::ReceptionsSyncService)
      allow(failing_sync).to receive(:import_reported_reception!)
        .and_raise(Integrations::Medelement::ReceptionsSyncService::InvalidReceptionError, 'transient')
      allow(Integrations::Medelement::ReceptionsSyncService).to receive(:new).and_return(failing_sync)

      service.perform

      raw = Redis::Alfred.get(retry_key)
      parsed = JSON.parse(raw)
      item = parsed.fetch('rx-bloat')
      expect(item.to_json.bytesize).to be <= Integrations::Medelement::SyncCursor::MAX_RETRY_ENTRY_BYTES
      expect(item['entries'].map { |e| e['COMPANY_CABINET_CODE'] }.sort).to eq(%w[cabinet-0 cabinet-1 cabinet-2])
    ensure
      Redis::Alfred.delete("MEDELEMENT_DELTA_PENDING_RETRIES::#{hook.id}")
    end

    it 're-fetches reception detail and applies no_show when list row advances UPDATE_DATETIME with empty status (QA R3 H2)' do
      hook.update!(settings: hook.settings.merge('sync_patients' => false))
      allow(Integrations::Medelement::ReceptionsSyncService).to receive(:new).and_call_original

      base_row = {
        'RECEPTION_CODE' => 'rx-h2', 'PATIENT_CODE' => 'patient-1', 'SPECIALIST_CODE' => 'doctor-2',
        'STARTTIME' => '07.10.2026 10:00', 'ENDTIME' => '07.10.2026 10:20', 'ACTIVE' => '1', 'REMOVED' => '0',
        'SERVICES' => [{ 'CODE' => 'svc-1', 'PRICE' => 5000 }], 'VISIT_STATUS_NAME' => ''
      }
      base_detail = base_row.merge('PROFILE_CODE' => 'patient-1', 'COMPANY_CODE' => configuration.organization_id)
      allow(client).to receive(:receptions_by_update_date).and_return(
        [base_row.merge('UPDATE_DATETIME' => '2026-10-07T10:00:00')],
        [base_row.merge('UPDATE_DATETIME' => '2026-10-07T10:05:00')]
      )
      detail_calls = 0
      allow(client).to receive(:get_reception).with(reception_code: 'rx-h2', version: :v2) do
        detail_calls += 1
        detail_calls == 1 ? base_detail : base_detail.merge('VISIT_STATUS_NAME' => 'Неявка')
      end

      expect(service.perform).to include(applied: 1, skipped: 0)
      expect(Scheduling::Appointment.find_by!(external_ref: 'medelement:reception:rx-h2').status).to eq('scheduled')

      expect(service.perform).to include(applied: 1, skipped: 0)
      expect(detail_calls).to eq(2)
      expect(Scheduling::Appointment.find_by!(external_ref: 'medelement:reception:rx-h2').status).to eq('no_show')
    end

    it 'aborts delta poll without writing or advancing cursor when hook access_token changes mid-poll (QA R3 M2)' do
      cursor = Integrations::Medelement::SyncCursor.create!(
        hook: hook, name: 'receptions_delta', value: 10.minutes.ago, last_success_at: 10.minutes.ago
      )
      original_value = cursor.value
      original_success = cursor.last_success_at
      allow(Integrations::Medelement::ReceptionsSyncService).to receive(:new).and_call_original

      allow(client).to receive(:receptions_by_update_date) do
        hook.update!(access_token: hook.secret_settings.merge('company_password' => 'rotated-secret').to_json)
        [{ 'RECEPTION_CODE' => 'rx-m2-cred' }]
      end
      allow(client).to receive(:get_reception).with(reception_code: 'rx-m2-cred', version: :v2).and_return(
        'RECEPTION_CODE' => 'rx-m2-cred', 'PROFILE_CODE' => 'patient-1', 'COMPANY_CODE' => configuration.organization_id,
        'SPECIALIST_CODE' => 'doctor-2', 'STARTTIME' => '07.10.2026 10:00', 'ENDTIME' => '07.10.2026 10:20', 'SERVICES' => []
      )

      expect { service.perform }.to raise_error(Integrations::Medelement::ReceptionsDeltaService::IntegrationChangedError)
      expect(Scheduling::Appointment.find_by(external_ref: 'medelement:reception:rx-m2-cred')).to be_nil
      expect(cursor.reload.value.to_i).to eq(original_value.to_i)
      expect(cursor.last_success_at.to_i).to eq(original_success.to_i)
    end

    it 'enforces UTF-8 JSON bytesize <= 1024 including entry key for multi-byte reception IDs (QA R3 L1)' do
      cursor = Integrations::Medelement::SyncCursor.create!(
        hook: hook, name: 'receptions_delta', value: 10.minutes.ago, last_success_at: 10.minutes.ago
      )
      original_value = cursor.value
      retry_key = "MEDELEMENT_DELTA_PENDING_RETRIES::#{hook.id}"
      oversized_code = '🧪' * 300 # 1,200 UTF-8 bytes
      fitting_code = 'я' * 250 # 500 UTF-8 bytes
      failing_sync = instance_double(Integrations::Medelement::ReceptionsSyncService)
      allow(failing_sync).to receive(:import_reported_reception!)
        .and_raise(Integrations::Medelement::ReceptionsSyncService::InvalidReceptionError, 'transient')
      allow(Integrations::Medelement::ReceptionsSyncService).to receive(:new).and_return(failing_sync)
      allow(client).to receive(:get_reception) do |reception_code:, **|
        {
          'RECEPTION_CODE' => reception_code, 'PROFILE_CODE' => 'patient-1', 'COMPANY_CODE' => configuration.organization_id,
          'SPECIALIST_CODE' => 'doctor-2', 'STARTTIME' => '07.10.2026 10:00', 'ENDTIME' => '07.10.2026 10:20', 'SERVICES' => []
        }
      end

      allow(client).to receive(:receptions_by_update_date).and_return([{ 'RECEPTION_CODE' => oversized_code }])
      result_oversized = service.perform
      expect(result_oversized[:complete]).to be(false)
      expect(cursor.reload.value.to_i).to eq(original_value.to_i)
      expect(Redis::Alfred.get(retry_key)).to be_nil

      allow(client).to receive(:receptions_by_update_date).and_return(
        [{ 'RECEPTION_CODE' => fitting_code, 'COMPANY_CABINET_CODE' => 'каб-1' }]
      )
      result_fitting = service.perform
      expect(result_fitting[:complete]).to be(true)
      raw = Redis::Alfred.get(retry_key)
      expect(raw.bytesize).to be <= Integrations::Medelement::SyncCursor::MAX_RETRY_ENTRY_BYTES
      parsed = JSON.parse(raw)
      expect(parsed).to have_key(fitting_code)
      expect({ fitting_code => parsed[fitting_code] }.to_json.bytesize).to be <= Integrations::Medelement::SyncCursor::MAX_RETRY_ENTRY_BYTES
    ensure
      Redis::Alfred.delete("MEDELEMENT_DELTA_PENDING_RETRIES::#{hook.id}")
    end

    it 'fetches detail card and applies no_show when list has blank status and no list version key (QA R4 H3)' do
      hook.update!(settings: hook.settings.merge('sync_patients' => false))
      allow(Integrations::Medelement::ReceptionsSyncService).to receive(:new).and_call_original

      list_row = {
        'RECEPTION_CODE' => 'rx-r4-h3', 'PATIENT_CODE' => 'patient-1', 'SPECIALIST_CODE' => 'doctor-2',
        'STARTTIME' => '07.10.2026 10:00', 'ENDTIME' => '07.10.2026 10:20', 'ACTIVE' => '1', 'REMOVED' => '0',
        'SERVICES' => [{ 'CODE' => 'svc-1', 'PRICE' => 5000 }], 'VISIT_STATUS_NAME' => ''
      }
      base_detail = list_row.merge('PROFILE_CODE' => 'patient-1', 'COMPANY_CODE' => configuration.organization_id)
      allow(client).to receive(:receptions_by_update_date).and_return([list_row], [list_row])
      detail_calls = 0
      allow(client).to receive(:get_reception).with(reception_code: 'rx-r4-h3', version: :v2) do
        detail_calls += 1
        if detail_calls == 1
          base_detail.merge('UPDATE_DATETIME' => '2026-10-07T10:00:00')
        else
          base_detail.merge('UPDATE_DATETIME' => '2026-10-07T10:05:00', 'VISIT_STATUS_NAME' => 'Неявка')
        end
      end

      expect(service.perform).to include(applied: 1, skipped: 0)
      expect(Scheduling::Appointment.find_by!(external_ref: 'medelement:reception:rx-r4-h3').status).to eq('scheduled')

      expect(service.perform).to include(applied: 1, skipped: 0)
      expect(detail_calls).to eq(2)
      expect(Scheduling::Appointment.find_by!(external_ref: 'medelement:reception:rx-r4-h3').status).to eq('no_show')
    end

    it 'blocks appointment and observation writes when hook password, status, or settings change before write (QA R4 M1)' do
      allow(Integrations::Medelement::ReceptionsSyncService).to receive(:new).and_call_original
      mutations = [
        ->(h) { { access_token: h.secret_settings.merge('password' => 'rotated-r4-pass').to_json } },
        ->(_h) { { status: 'disabled' } },
        ->(h) { { settings: h.settings.merge('sync_receptions' => false) } }
      ]

      mutations.each_with_index do |build_attrs, idx|
        m1_account = create(:account)
        m1_account.enable_features!('scheduling')
        current_hook = create(:integrations_hook, :medelement, account: m1_account)
        current_hook.update!(settings: current_hook.settings.merge('incremental_receptions_enabled' => true, 'sync_patients' => true))
        create(:scheduling_resource, account: current_hook.account,
                                     custom_attributes: { 'medelement_specialist_code' => 'doctor-2',
                                                          'medelement_cabinets' => [{ 'company_cabinet_code' => 'cabinet-2' }] })
        cursor = Integrations::Medelement::SyncCursor.create!(
          hook: current_hook, name: 'receptions_delta', value: 10.minutes.ago, last_success_at: 10.minutes.ago
        )
        orig_value = cursor.value
        orig_success = cursor.last_success_at
        code = "rx-r4-m1-#{idx}"
        local_client = instance_double(Integrations::Medelement::Client)
        local_cfg = Integrations::Medelement::Configuration.new(hook: current_hook)
        allow(local_client).to receive(:receptions_by_update_date).and_return([{ 'RECEPTION_CODE' => code, 'COMPANY_CABINET_CODE' => 'cabinet-2' }])
        allow(local_client).to receive(:get_reception).with(reception_code: code, version: :v2).and_return(
          'RECEPTION_CODE' => code, 'PROFILE_CODE' => 'patient-1', 'COMPANY_CODE' => local_cfg.organization_id,
          'SPECIALIST_CODE' => 'doctor-2', 'STARTTIME' => '07.10.2026 10:00', 'ENDTIME' => '07.10.2026 10:20', 'SERVICES' => []
        )
        allow(local_client).to receive(:get_patient) do
          # Mutate hook AFTER initial @poll_guard.verify! and BEFORE per-reception DB write transaction.
          Integrations::Medelement::HookRuntimeLock.update_hook!(current_hook, build_attrs.call(current_hook))
          { 'PROFILE_CODE' => 'patient-1', 'FIRST_NAME' => 'Ivan', 'LAST_NAME' => 'Petrov' }
        end
        allow(local_client).to receive(:search_patients_by_codes).and_return([])

        expect { described_class.new(hook: current_hook, client: local_client).perform }
          .to raise_error(Integrations::Medelement::ReceptionsDeltaService::IntegrationChangedError)
        expect(current_hook.account.scheduling_appointments.count).to eq(0)
        expect(Integrations::Medelement::DeltaSeenReception.where(hook: current_hook).count).to eq(0)
        expect(cursor.reload.value.to_i).to eq(orig_value.to_i)
        expect(cursor.last_success_at.to_i).to eq(orig_success.to_i)
      end
    end

    it 'does not starve valid #201+ behind 200 persistent invalid-interval or out-of-scope refusals (QA R5 H5)' do
      allow(Integrations::Medelement::ReceptionsSyncService).to receive(:new).and_call_original
      cursor = Integrations::Medelement::SyncCursor.create!(
        hook: hook, name: 'receptions_delta', value: 10.minutes.ago, last_success_at: 10.minutes.ago
      )
      orig_value = cursor.value

      %i[invalid_interval out_of_scope].each_with_index do |kind, idx|
        cursor.save_pending_retries!({}, limit: Integrations::Medelement::ReceptionsDeltaService::MAX_CHANGED)
        refusal_codes = Array.new(200) { |i| "rx-h5-#{kind}-#{i}" }
        valid_code = "rx-h5-valid-#{idx}"
        list_rows = (refusal_codes + [valid_code]).map { |code| { 'RECEPTION_CODE' => code, 'COMPANY_CABINET_CODE' => 'cabinet-2' } }

        allow(client).to receive(:receptions_by_update_date).and_return(list_rows, list_rows)
        allow(client).to receive(:get_patient).and_return('PROFILE_CODE' => 'patient-1', 'FIRST_NAME' => 'Ivan', 'LAST_NAME' => 'Petrov')
        allow(client).to receive(:search_patients_by_codes).and_return([])
        allow(client).to receive(:get_reception) do |reception_code:, version:|
          expect(version).to eq(:v2)
          if reception_code == valid_code
            {
              'RECEPTION_CODE' => valid_code, 'PROFILE_CODE' => 'patient-1', 'COMPANY_CODE' => configuration.organization_id,
              'SPECIALIST_CODE' => 'doctor-2', 'STARTTIME' => '07.10.2026 10:00', 'ENDTIME' => '07.10.2026 10:20', 'SERVICES' => []
            }
          elsif kind == :invalid_interval
            {
              'RECEPTION_CODE' => reception_code, 'PROFILE_CODE' => 'patient-1', 'COMPANY_CODE' => configuration.organization_id,
              'SPECIALIST_CODE' => 'doctor-2', 'STARTTIME' => '07.10.2026 10:20', 'ENDTIME' => '07.10.2026 10:00', 'SERVICES' => []
            }
          else
            {
              'RECEPTION_CODE' => reception_code, 'PROFILE_CODE' => 'patient-1', 'COMPANY_CODE' => configuration.organization_id,
              'SPECIALIST_CODE' => 'unmapped-doctor', 'STARTTIME' => '07.10.2026 10:00', 'ENDTIME' => '07.10.2026 10:20', 'SERVICES' => []
            }
          end
        end

        poll1 = described_class.new(hook: hook, client: client).perform
        expect(poll1[:complete]).to be(false)
        if kind == :invalid_interval
          expect(cursor.load_pending_retries).to include("rx-h5-#{kind}-0")
        else
          expect(Integrations::Medelement::DeltaSeenReception.exists?(hook: hook, reception_code: "rx-h5-#{kind}-0")).to be(true)
        end

        poll2 = described_class.new(hook: hook, client: client).perform
        expect(poll2[:applied]).to eq(1)
        expect(Scheduling::Appointment.exists?(external_ref: "medelement:reception:#{valid_code}")).to be(true)
        expect(cursor.reload.value).to be > orig_value
        orig_value = cursor.value
      end
    ensure
      cursor&.save_pending_retries!({}, limit: Integrations::Medelement::ReceptionsDeltaService::MAX_CHANGED)
    end

    describe 'previously imported out-of-scope backlog (QA R6 H5)' do
      self.use_transactional_tests = false

      let(:existing_resource) { create(:scheduling_resource, account: account) }
      let(:patient) { create(:contact, account: account) }
      let(:refusal_codes) { Array.new(200) { |i| format('rx-r6-h5-%03d', i) } }

      def seed_existing_receptions!(codes)
        old_time = 20.minutes.ago
        base = Time.zone.parse('2026-10-07 10:00')
        codes.each_with_index do |code, i|
          Scheduling::Appointment.create!(
            account: account, resource: existing_resource, contact: patient, client_name: 'Ivan Petrov',
            external_ref: "medelement:reception:#{code}", status: 'scheduled', source: 'medelement',
            starts_at: base + (i * 25).minutes, ends_at: base + ((i * 25) + 20).minutes,
            created_at: old_time, updated_at: old_time
          )
        end
      end

      def detail_payload(code, specialist:, start_time: '07.10.2026 10:00', end_time: '07.10.2026 10:20')
        {
          'RECEPTION_CODE' => code, 'PROFILE_CODE' => 'patient-1', 'COMPANY_CODE' => configuration.organization_id,
          'SPECIALIST_CODE' => specialist, 'STARTTIME' => start_time, 'ENDTIME' => end_time, 'SERVICES' => []
        }
      end

      def trace_scope_rechecks
        checks = []
        allow(Integrations::Medelement::ReceptionChangeMarker).to receive(:recheck_scope_refusals!).and_wrap_original do |recheck, *args, &queue|
          reads = []
          observer = lambda do |*event|
            sql, cached = event.last.values_at(:sql, :cached)
            table = sql[/\bFROM "(scheduling_\w+)"/, 1]
            reads << [table, sql.include?('"external_ref" IN ('), cached || false] if table
          end
          in_transaction = ActiveRecord::Base.connection.transaction_open?
          ActiveSupport::Notifications.subscribed(observer, 'sql.active_record') { recheck.call(*args, &queue) }
          checks << [args[1].size, in_transaction, reads] unless args[1].empty?
        end
        checks
      end

      it 'saves #201, advances cursor, and keeps polls 3-4 complete without unnecessary re-reads', :aggregate_failures do
        allow(Integrations::Medelement::ReceptionsSyncService).to receive(:new).and_call_original
        hook.update!(settings: hook.settings.merge('sync_patients' => false))
        cursor = Integrations::Medelement::SyncCursor.create!(
          hook: hook, name: 'receptions_delta', value: 10.minutes.ago, last_success_at: 10.minutes.ago
        )
        orig_value = cursor.value
        seed_existing_receptions!(refusal_codes)
        checks = trace_scope_rechecks

        valid_code = 'rx-r6-h5-valid'
        details = (refusal_codes + [valid_code]).index_with do |code|
          detail_payload(code, specialist: code == valid_code ? 'doctor-2' : 'removed-doctor').merge(
            'COMPANY_CABINET_CODE' => 'cabinet-2', 'ACTIVE' => 1, 'REMOVED' => 0, 'VISIT_STATUS_NAME' => 'scheduled'
          )
        end
        list_rows = details.values
        batch_updated_at = 5.minutes.ago

        allow(client).to receive(:receptions_by_update_date) do |update_date_from:|
          parsed = ActiveSupport::TimeZone[configuration.time_zone].strptime(update_date_from, '%d.%m.%Y %H:%M')
          parsed <= batch_updated_at ? list_rows : []
        end
        allow(client).to receive(:get_reception) do |reception_code:, version:|
          expect(version).to eq(:v2)
          details.fetch(reception_code)
        end

        polls = [200, 201, 201, 201].each_with_index.map do |reads, minute|
          travel(minute.minutes) do
            result = described_class.new(hook: hook, client: client).perform
            expect(cursor.load_pending_retries).to eq({})
            expect(cursor.reload.value).to eq(result[:complete] ? Time.current : orig_value)
            expect(client).to have_received(:get_reception).exactly(reads).times
            result
          end
        end
        allow(client).to receive(:receptions_by_update_date).and_return(list_rows)
        overlap_poll = travel(4.minutes) { described_class.new(hook: hook, client: client).perform }

        expect(polls.map { |p| p.slice(:applied, :complete) }).to eq(
          [{ applied: 0, complete: false }, { applied: 1, complete: true }, { applied: 0, complete: true }, { applied: 0, complete: true }]
        )
        expect(Scheduling::Appointment.exists?(external_ref: "medelement:reception:#{valid_code}")).to be(true)
        expect(cursor.reload.value).to be > orig_value
        expect(client).to have_received(:get_reception).exactly(201).times
        expect(client).to have_received(:get_reception).with(reception_code: valid_code, version: :v2).once
        expect(overlap_poll).to include(applied: 0, skipped: 201, complete: true)
        expect(cursor.load_pending_retries).to eq({})
        expect(checks).to eq(Array.new(3, [200, false, [['scheduling_appointments', true, false], ['scheduling_resources', false, false]]]))
      end

      it 'invalidates the out_of_scope marker on previously imported receptions when mapping or data changes' do
        allow(Integrations::Medelement::ReceptionsSyncService).to receive(:new).and_call_original
        hook.update!(settings: hook.settings.merge('sync_patients' => false))
        seed_existing_receptions!(%w[rx-r6-h5-remap rx-r6-h5-data])

        rows = %w[rx-r6-h5-remap rx-r6-h5-data].map { |code| { 'RECEPTION_CODE' => code, 'COMPANY_CABINET_CODE' => 'cabinet-2' } }
        allow(client).to receive(:receptions_by_update_date).and_return(rows)
        allow(client).to receive(:get_reception) { |reception_code:, **| detail_payload(reception_code, specialist: 'removed-doctor') }

        expect(described_class.new(hook: hook, client: client).perform).to include(applied: 0, skipped: 2, complete: true)
        expect(described_class.new(hook: hook, client: client).perform).to include(applied: 0, skipped: 2, complete: true)

        existing_resource.update!(
          custom_attributes: { 'medelement_specialist_code' => 'removed-doctor',
                               'medelement_cabinets' => [{ 'company_cabinet_code' => 'cabinet-2' }] }
        )
        expect(described_class.new(hook: hook, client: client).perform).to include(applied: 2, skipped: 0, complete: true)

        existing_resource.update!(custom_attributes: {})
        allow(client).to receive(:get_reception).with(reception_code: 'rx-r6-h5-data', version: :v2).and_return(
          detail_payload('rx-r6-h5-data', specialist: 'removed-doctor', start_time: '07.10.2026 11:00', end_time: '07.10.2026 11:20')
        )
        expect(described_class.new(hook: hook, client: client).perform).to include(applied: 0, skipped: 2, complete: true)

        allow(client).to receive(:get_reception).with(reception_code: 'rx-r6-h5-data', version: :v2).and_return(
          detail_payload('rx-r6-h5-data', specialist: 'doctor-2', start_time: '07.10.2026 11:30', end_time: '07.10.2026 11:50')
        )
        expect(described_class.new(hook: hook, client: client).perform).to include(applied: 1, skipped: 1, complete: true)
      end

      describe 'scope changes committed by another PostgreSQL session during the poll' do
        let(:code) { 'rx-r8-h5-race' }
        let!(:cursor) do
          Integrations::Medelement::SyncCursor.create!(hook: hook, name: 'receptions_delta', value: 10.minutes.ago, last_success_at: 10.minutes.ago)
        end
        let(:remap) { { 'medelement_specialist_code' => 'removed-doctor', 'medelement_cabinets' => [{ 'company_cabinet_code' => 'cabinet-2' }] } }
        let(:appointment) { account.scheduling_appointments.find_by!(external_ref: "medelement:reception:#{code}") }

        before do
          allow(Integrations::Medelement::ReceptionsSyncService).to receive(:new).and_call_original
          hook.update!(settings: hook.settings.merge('sync_patients' => false))
        end

        after { cursor.save_pending_retries!({}, limit: described_class::MAX_CHANGED) }

        def backend_pid(connection = ActiveRecord::Base.connection) = connection.select_value('SELECT pg_backend_pid()')

        def import_full_snapshot!
          payload = detail_payload(code, specialist: 'doctor-2').merge(
            'PATIENT_CODE' => 'patient-1', 'COMPANY_CABINET_CODE' => 'cabinet-2', 'ACTIVE' => 1, 'REMOVED' => 0
          )
          full_client = instance_double(Integrations::Medelement::Client)
          allow(full_client).to receive(:get_receptions) { |company_cabinet_code:, **| company_cabinet_code == 'cabinet-2' ? [payload] : [] }
          allow(full_client).to receive(:get_reception).with(reception_code: code, version: :v2).and_return(payload)

          result = Integrations::Medelement::ReceptionsSyncService.new(account: account, client: full_client, configuration: configuration).perform
          expect(result[:imported_count]).to eq(1)
        end

        def commit_in_other_session(race, cursor_value: nil)
          Thread.new do
            ActiveRecord::Base.connection_pool.with_connection do |connection|
              case race
              when :full_import then import_full_snapshot!
              when :remap then existing_resource.update!(custom_attributes: remap)
              else Scheduling::Appointment.find_by!(external_ref: "medelement:reception:#{code}").update!(client_name: 'Local Edit')
              end
              expect(cursor.class.find(cursor.id).value).to eq(cursor_value) if cursor_value

              backend_pid(connection)
            end
          end.value
        end

        def poll_with_race(race)
          poller = described_class.new(hook: hook, client: client)
          pids = nil
          allow(poller).to receive(:apply_detail!).and_wrap_original do |original, *args, **kwargs|
            original.call(*args, **kwargs).tap { pids = [backend_pid, commit_in_other_session(race)] }
          end
          [Rails.application.executor.wrap { poller.perform }, pids]
        end

        def stub_provider(race, listed_again:, following: nil, changed_at: nil)
          specialist, cabinet = race == :full_import ? %w[doctor-2 cabinet-other] : %w[removed-doctor cabinet-2]
          payload = detail_payload(code, specialist: specialist).merge(
            'COMPANY_CABINET_CODE' => cabinet, 'ACTIVE' => 1, 'REMOVED' => 0, 'VISIT_STATUS_NAME' => 'Не явился'
          )
          changed_at ||= listed_again ? 2.minutes.ago : 5.minutes.ago
          rows = [payload, following].compact
          allow(client).to receive(:receptions_by_update_date) do |update_date_from:|
            from = ActiveSupport::TimeZone[configuration.time_zone].strptime(update_date_from, '%d.%m.%Y %H:%M')
            from <= changed_at ? rows : []
          end
          allow(client).to receive(:get_reception).with(reception_code: code, version: :v2).and_return(payload)
        end

        def following_detail
          detail_payload('rx-r8-h5-second', specialist: 'doctor-2', start_time: '07.10.2026 11:00', end_time: '07.10.2026 11:20').merge(
            'COMPANY_CABINET_CODE' => 'cabinet-2'
          )
        end

        def commit_during_cursor_update(race)
          pids = []
          original_value = cursor.value
          allow(cursor.class).to receive(:find_or_create_by!).with(hook: hook, name: described_class::CURSOR_NAME).and_return(cursor)
          allow(cursor).to receive(:update!).and_wrap_original do |save, attrs|
            save.call(attrs).tap do
              next unless attrs[:last_poll_at] && attrs[:value] != original_value

              pids.replace([backend_pid, commit_in_other_session(race, cursor_value: original_value)])
            end
          end
          pids
        end

        def expect_catch_up
          expect([appointment.status, cursor.load_pending_retries.keys]).to eq(['scheduled', [code]])
          expect(travel(15.minutes) { service.perform }).to include(changed_codes: 1, applied: 1, complete: true)
          expect([appointment.reload.status, cursor.load_pending_retries]).to eq(['no_show', {}])
        end

        windows = { 'inside' => true, 'outside' => false }
        { full_import: 'a full import creates the appointment', remap: 'the doctor mapping is restored',
          local_edit: 'the appointment is edited locally while the doctor stays unmapped' }.each do |race, title|
          windows.each do |window, listed_again|
            it "re-reads the reception #{window} the overlap when #{title} before recording the refusal", :aggregate_failures do
              seed_existing_receptions!([code]) unless race == :full_import
              stub_provider(race, listed_again: listed_again)
              # An older refusal makes the poll memoize the mapping before the race, as a busy poll would.
              Integrations::Medelement::DeltaSeenReception.record!(hook: hook, reception_code: code, change_marker: 'out_of_scope:older')
              first_poll, pids = poll_with_race(race)
              expect(first_poll).to include(applied: 0, skipped: 1, complete: true)
              expect(pids.compact.uniq.size).to eq(2)
              expect([appointment.status, cursor.load_pending_retries.keys]).to eq(['scheduled', [code]])

              applied = race == :local_edit ? 0 : 1
              catch_up = travel(listed_again ? 1.minute : 15.minutes) { described_class.new(hook: hook, client: client).perform }
              expect(catch_up).to include(changed_codes: 1, applied: applied, skipped: 1 - applied, complete: true)
              expect(appointment.reload.status).to eq(race == :local_edit ? 'scheduled' : 'no_show')
              expect(appointment.client_name).to eq('Local Edit') if race == :local_edit
              expect(cursor.load_pending_retries).to eq({})
              expect(client).to have_received(:get_reception).twice
            end
          end
        end

        { full_import: 'a full import creates the appointment', remap: 'the doctor mapping is restored' }.each do |race, title|
          it "queues the first refusal when #{title} while reading the next reception", :aggregate_failures do
            seed_existing_receptions!([code]) if race == :remap
            following = following_detail
            next_code = following.fetch('RECEPTION_CODE')
            stub_provider(race, listed_again: false, following: following)
            original_value = cursor.value
            pids = nil
            allow(client).to receive(:get_reception).with(reception_code: next_code, version: :v2) do
              expect(Integrations::Medelement::DeltaSeenReception.latest_for(hook.id, code).change_marker).to start_with('out_of_scope:')
              pids = [backend_pid, commit_in_other_session(race, cursor_value: original_value)]
              following
            end

            first_poll = Rails.application.executor.wrap { service.perform }
            expect(first_poll).to include(changed_codes: 2, applied: 1, skipped: 1, complete: true)
            expect(pids.compact.uniq.size).to eq(2)
            expect(cursor.reload.value).to be > original_value
            expect_catch_up
            expect(client).to have_received(:get_reception).with(reception_code: code, version: :v2).twice
            expect(client).to have_received(:get_reception).with(reception_code: next_code, version: :v2).once
          end

          it "queues the refusal when #{title} just before the cursor commits", :aggregate_failures do
            seed_existing_receptions!([code]) if race == :remap
            stub_provider(race, listed_again: false)
            pids = commit_during_cursor_update(race)
            original_value = cursor.value
            delta_job = Integrations::Medelement::ReceptionsDeltaJob
            allow(Integrations::Medelement::Client).to receive(:new).and_return(client)
            allow(cursor).to receive(:save_pending_retries!).and_wrap_original do |save, pending, **kwargs|
              if pending.any?
                expect(ActiveRecord::Base.connection.transaction_open?).to be(false)
                expect(Redis::Alfred.get("MEDELEMENT_RECEPTIONS_DELTA_MUTEX::#{hook.id}")).to be_present
              end
              save.call(pending, **kwargs)
            end

            expect(delta_job.perform_now(hook.id)).to include(applied: 0, skipped: 1, complete: true)
            expect(pids.uniq.size).to eq(2)
            expect(cursor.reload.value).to be > original_value
            allow(cursor).to receive(:update!).and_call_original
            expect_catch_up
            expect(client).to have_received(:get_reception).with(reception_code: code, version: :v2).twice
          end

          it "queues a previously seen refusal when #{title} during the next detail read", :aggregate_failures do
            travel_to(Time.current.beginning_of_minute)
            changed_at = 210.seconds.ago
            seed_existing_receptions!([code]) if race == :remap
            stub_provider(race, listed_again: false, changed_at: changed_at)
            expect(travel(-1.minute) { service.perform }).to include(applied: 0, skipped: 1, complete: true)
            expect(cursor.load_pending_retries).to eq({})

            following = following_detail
            next_code = following.fetch('RECEPTION_CODE')
            Integrations::Medelement::DeltaSeenReception.record!(hook: hook, reception_code: next_code, change_marker: 'previous-status')
            stub_provider(race, listed_again: false, following: following, changed_at: changed_at)
            original_value = cursor.reload.value
            pids = nil
            allow(client).to receive(:get_reception).with(reception_code: next_code, version: :v2) do
              expect(client).to have_received(:get_reception).with(reception_code: code, version: :v2).once
              pids = [backend_pid, commit_in_other_session(race, cursor_value: original_value)]
              following
            end

            expect(Rails.application.executor.wrap { service.perform }).to include(changed_codes: 2, applied: 1, skipped: 1, complete: true)
            expect(pids.compact.uniq.size).to eq(2)
            expect(cursor.reload.value).to be > original_value
            expect_catch_up
            expect(client).to have_received(:get_reception).with(reception_code: code, version: :v2).twice
          ensure
            travel_back
          end
        end

        it 'restores the watermark if the post-commit retries cannot be written', :aggregate_failures do
          seed_existing_receptions!([code])
          stub_provider(:remap, listed_again: false)
          original = cursor.attributes.slice('value', 'last_success_at')
          pids = commit_during_cursor_update(:remap)
          retry_key = "MEDELEMENT_DELTA_PENDING_RETRIES::#{hook.id}"
          allow(Redis::Alfred).to receive(:set).and_call_original
          allow(Redis::Alfred).to receive(:set).with(retry_key, anything, ex: 7200).and_raise(Redis::TimeoutError, 'write timeout')

          expect(service.perform).to include(applied: 0, skipped: 1, complete: false)
          expect(pids.uniq.size).to eq(2)
          expect(cursor.reload.attributes.slice('value', 'last_success_at')).to eq(original)
          expect(cursor.load_pending_retries).to eq({})
        end

        %i[disable destroy!].each do |change|
          it "finishes the recheck if the hook receives #{change} after the cursor commits", :aggregate_failures do
            stub_provider(:full_import, listed_again: false)
            original_value = cursor.value
            allow(Integrations::Medelement::ReceptionChangeMarker).to receive(:recheck_scope_refusals!).and_wrap_original do |recheck, *args, &queue|
              expect(cursor.reload.value).to be > original_value
              Integrations::Hook.find(hook.id).public_send(change)
              recheck.call(*args, &queue)
            end

            expect(service.perform).to include(applied: 0, skipped: 1, complete: true)
            expect(cursor.load_pending_retries).to eq({})
          end
        end
      end
    end
  end
end

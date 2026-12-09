require 'rails_helper'
require 'io/wait'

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

  def latest_marker(code) = described_class::DeltaSeen.latest_for(hook.id, code)&.change_marker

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

    it 'records retry instead of a seen fingerprint and continues with the next reception' do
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
        expect(latest_marker("bad-#{index}")).to start_with('retry:')
        expect(latest_marker("good-#{index}")).to match(/\A[a-f0-9]{64}\z/)
        described_class::DeltaSeen.where(hook: hook, reception_code: "bad-#{index}").delete_all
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

    it 'expires two hours after the first retry even when a later attempt still fails' do
      code = 'retry-ttl'
      allow(client).to receive(:receptions_by_update_date).and_return([{ 'RECEPTION_CODE' => code }], [])
      refuse(code, Integrations::Medelement::ReceptionsSyncService::InvalidReceptionError.new('transient'))

      freeze_time do
        expect(service.perform).to include(skipped: 1, complete: true)
        first_retry = latest_marker(code)
        travel 119.minutes
        expect(service.perform).to include(skipped: 1, complete: true)
        expect(latest_marker(code)).to eq(first_retry)
        travel 1.minute
        expect(service.perform).to include(skipped: 1, complete: true)
        expect(latest_marker(code)).to eq(first_retry)
        travel 1.minute
        expect(service.perform).to include(changed_codes: 0, complete: true)
      end

      expect(client).to have_received(:get_reception).exactly(3).times
    end

    it 'keeps distinct opaque list versions even when the rejected card is unchanged', :aggregate_failures do
      code = 'opaque-version'
      entry = { 'RECEPTION_CODE' => code }
      allow(client).to receive(:receptions_by_update_date).and_return(
        [entry.merge('UPDATE_DATE' => 'revision-first')], [entry.merge('UPDATE_DATE' => 'revision-second')], []
      )
      refuse(code, Integrations::Medelement::ReceptionsSyncService::InvalidReceptionError.new('transient'))

      freeze_time do
        expect(service.perform).to include(skipped: 1, complete: true)
        first = JSON.parse(latest_marker(code).delete_prefix('retry:'))
        expect(first).to include('at' => Time.current.to_i, 'v' => 'revision-first')

        travel 10.minutes
        expect(service.perform).to include(skipped: 1, complete: true)
        second = JSON.parse(latest_marker(code).delete_prefix('retry:'))
        expect(second).to include('at' => Time.current.to_i, 'v' => 'revision-second', 'm' => first.fetch('m'))

        travel 10.minutes
        expect(service.perform).to include(skipped: 1, complete: true)
        expect(JSON.parse(latest_marker(code).delete_prefix('retry:'))).to eq(second)
      end
    end

    it 'keeps retries beyond the per-poll limit and gives older attempts priority' do
      stub_const("#{described_class}::MAX_CHANGED", 2)
      codes = %w[retry-a retry-b retry-c]
      codes.first(2).each_with_index do |code, index|
        at = (3 - index).minutes.ago
        described_class::DeltaSeen.create!(hook: hook, reception_code: code, processed_at: at, change_marker: "retry:{\"at\":#{at.to_i},\"c\":[]}")
      end
      allow(client).to receive(:receptions_by_update_date).and_return([{ 'RECEPTION_CODE' => codes.last }], [])
      error = Integrations::Medelement::ReceptionsSyncService::InvalidReceptionError.new('transient')
      allow(importer).to receive(:import_reported_reception!).and_raise(error)

      expect(service.perform).to include(skipped: 2, complete: true)
      expect(codes.map { |code| latest_marker(code) }).to all(start_with('retry:'))
      expect(service.perform).to include(skipped: 2, complete: true)
      expect(client).to have_received(:get_reception).with(reception_code: 'retry-b', version: :v2).once
    end

    it 'stores up to eight distinct entry cabinets without list payloads' do
      code = '🧪' * 255
      cabinets = Array.new(12) { |i| "кабинет:#{i}:#{'a' * 40}" }
      rows = Array.new(5000) { |i| { 'RECEPTION_CODE' => code, 'COMPANY_CABINET_CODE' => cabinets[i % cabinets.size], 'EXTRA' => 'x' * 50 } }
      allow(client).to receive(:receptions_by_update_date).and_return(rows)
      refuse(code, Integrations::Medelement::ReceptionsSyncService::InvalidReceptionError.new('transient'))

      freeze_time do
        expect(service.perform).to include(skipped: 1, complete: true)
        retry_data = JSON.parse(latest_marker(code).delete_prefix('retry:'))
        expect(retry_data).to include('at' => Time.current.to_i, 'c' => cabinets.first(8), 'm' => match(/\A[a-f0-9]{64}\z/))
      end
    end

    it 'holds the cursor when an oversized reception code cannot be saved for retry' do
      code = '🧪' * 256
      cursor = Integrations::Medelement::SyncCursor.create!(hook: hook, name: described_class::CURSOR_NAME, value: 10.minutes.ago)
      original = cursor.attributes
      allow(client).to receive(:receptions_by_update_date).and_return([{ 'RECEPTION_CODE' => code }])
      refuse(code, Integrations::Medelement::ReceptionsSyncService::InvalidReceptionError.new('transient'))

      expect(service.perform).to include(complete: false)
      expect(cursor.reload.attributes).to eq(original)
      expect(latest_marker(code)).to be_nil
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

    [1, 121].each do |minutes_since_first_error|
      it "applies a new no-show after its own retry, #{minutes_since_first_error} minutes after the previous error (H1)", :aggregate_failures do
        hook.update!(settings: hook.settings.merge('sync_patients' => false))
        allow(Integrations::Medelement::ReceptionsSyncService).to receive(:new).and_call_original
        zone = ActiveSupport::TimeZone[configuration.time_zone]
        first_error_at = zone.parse('2026-10-07 10:00')
        new_error_at = first_error_at + minutes_since_first_error.minutes
        code = 'rx-new-no-show'
        scheduled = detail_for(code).merge(
          'SPECIALIST_CODE' => 'doctor-2', 'COMPANY_CABINET_CODE' => 'cabinet-2', 'ACTIVE' => 1,
          'SERVICES' => [{ 'CODE' => 'svc-1', 'PRICE' => 5000 }]
        )
        no_show = scheduled.merge('VISIT_STATUS_NAME' => 'Не явился', 'UPDATE_DATE' => (new_error_at - 270.seconds).iso8601)
        allow(client).to receive(:receptions_by_update_date).and_return([scheduled], [scheduled], [no_show], [])
        allow(client).to receive(:get_reception).and_return(
          scheduled, scheduled.merge('ENDTIME' => scheduled['STARTTIME']), no_show.merge('ENDTIME' => no_show['STARTTIME']), no_show
        )

        expect(travel_to(first_error_at - 1.minute) { service.perform }).to include(applied: 1, complete: true)
        appointment = account.scheduling_appointments.find_by!(external_ref: "medelement:reception:#{code}")
        expect(travel_to(first_error_at) { service.perform }).to include(skipped: 1, complete: true)
        first_retry = JSON.parse(latest_marker(code).delete_prefix('retry:'))
        expect(first_retry.fetch('at')).to eq(first_error_at.to_i)

        expect(travel_to(new_error_at) { service.perform }).to include(skipped: 1, complete: true)
        new_retry = JSON.parse(latest_marker(code).delete_prefix('retry:'))
        expect(new_retry.fetch('at')).to eq(new_error_at.to_i)
        expect(new_retry.fetch('m')).not_to eq(first_retry.fetch('m'))
        expect(appointment.reload.status).to eq('scheduled')

        expect(travel_to(new_error_at + 14.minutes) { service.perform }).to include(changed_codes: 1, applied: 1, complete: true)
        expect(appointment.reload.status).to eq('no_show')
        expect(client).to have_received(:get_reception).exactly(4).times
      end
    end

    describe 'retry windows for update-list versions', :provider_retry_windows do
      let(:zone) { ActiveSupport::TimeZone[configuration.time_zone] }
      let(:start) { zone.parse('2026-10-07 10:00') }
      let(:code) { 'rx-versioned-retry' }
      let(:scheduled) do
        detail_for(code).merge('SPECIALIST_CODE' => 'doctor-2', 'COMPANY_CABINET_CODE' => 'cabinet-2', 'ACTIVE' => 1,
                               'UPDATE_DATE' => (start - 30.seconds).iso8601)
      end
      let(:invalid_scheduled) { invalid_interval(scheduled) }
      let(:appointment) { account.scheduling_appointments.find_by!(external_ref: "medelement:reception:#{code}") }
      let(:provider) { { list_rows: [], details: {}, lower_bounds: [], card_reads: [] } }

      before do
        hook.update!(settings: hook.settings.merge('sync_patients' => false))
        allow(Integrations::Medelement::ReceptionsSyncService).to receive(:new).and_call_original
        allow(Integrations::Medelement::RequestRateLimiter).to receive(:new)
          .and_return(instance_double(Integrations::Medelement::RequestRateLimiter, wait!: nil))
        base_url = Integrations::Medelement::Client::BASE_URL
        stub_request(:get, %r{#{Regexp.escape(base_url)}/v1/doctor/receptions/by_update_date\?}).to_return do |request|
          lower_bound = URI.decode_www_form(request.uri.query).to_h.fetch('update_date_from')
          provider[:lower_bounds] << lower_bound
          since = zone.strptime(lower_bound, '%d.%m.%Y %H:%M')
          json_response(provider[:list_rows].select { |row| provider[:replay_older_rows] || listed_after?(row, since) })
        end
        stub_request(:get, %r{#{Regexp.escape(base_url)}/v2/doctor/reception/[^/]+\z}).to_return do |request|
          reception_code = request.uri.path.split('/').last
          provider[:card_reads] << reception_code
          json_response(provider[:details].fetch(reception_code))
        end
      end

      def json_response(payload)
        { status: 200, body: payload.to_json, headers: { 'Content-Type' => 'application/json' } }
      end

      def listed_after?(row, since)
        zone.iso8601(row['UPDATE_DATE']) >= since
      rescue ArgumentError
        true
      end

      def version_poll(at, listed, cards = listed)
        provider[:list_rows] = listed
        provider[:details] = cards.index_by { |row| row.fetch('RECEPTION_CODE') }
        travel_to(at) { described_class.new(hook: hook).perform }
      end

      def invalid_interval(detail) = detail.merge('ENDTIME' => detail.fetch('STARTTIME'))
      def retry_data = JSON.parse(latest_marker(code).delete_prefix('retry:'))
      def no_show_at(at) = scheduled.merge('VISIT_STATUS_NAME' => 'Не явился', 'UPDATE_DATE' => at.iso8601)
      def completed_at(at) = scheduled.merge('VISIT_STATUS_NAME' => 'Завершено', 'UPDATE_DATE' => at.iso8601)

      def overflow_intervals
        (1..25).map do |minute|
          { 'RECEPTION_CODE' => code, 'STARTTIME' => (start + minute.minutes).iso8601,
            'ENDTIME' => (start + (minute + 20).minutes).iso8601 }
        end
      end

      def start_scheduled_retry
        prior = scheduled.merge('UPDATE_DATE' => (start - 90.seconds).iso8601)
        version_poll(start - 1.minute, [prior])
        expect(version_poll(start, [scheduled], [invalid_scheduled])).to include(skipped: 1, complete: true)
        expect(retry_data.fetch('at')).to eq(start.to_i)
      end

      it 'keeps retrying after 48 conflicting time pairs and processes the next reception (R19 H1)', :aggregate_failures, :mini_r21 do
        cursor = Integrations::Medelement::SyncCursor.create!(hook: hook, name: 'receptions_delta', value: start + 41.minutes)
        polled_at = start + 115.minutes
        rows = Array.new(48) do |index|
          { 'RECEPTION_CODE' => code, 'STARTTIME' => (start + (index + 1).minutes).iso8601,
            'ENDTIME' => (start + (index + 21).minutes).iso8601 }
        end
        rows.first['STATUS'] = 'no_show'
        next_code = 'rx-z-after-overflow'
        next_card = scheduled.merge('RECEPTION_CODE' => next_code, 'UPDATE_DATE' => (polled_at - 30.seconds).iso8601,
                                    'STARTTIME' => (start + 1.hour).iso8601, 'ENDTIME' => (start + 80.minutes).iso8601)

        result = version_poll(polled_at, rows + [next_card], [scheduled, next_card])
        expect(result).to include(changed_codes: 2, skipped: 1, applied: 1, complete: true)
        expect(provider[:card_reads]).to eq([code, next_code])
        expect(latest_marker(code).bytesize).to be <= 2048
        overflowed = { 'STARTTIME' => true, 'ENDTIME' => true }
        expect(retry_data.fetch('e')).to eq(overflowed.merge('PROVIDER_STATUS' => 'no_show'))
        expect(account.scheduling_appointments.exists?(external_ref: "medelement:reception:#{next_code}")).to be true
        expect(cursor.reload).to have_attributes(value: polled_at, last_success_at: polled_at)

        intermediate = no_show_at(polled_at - 1.minute).merge(rows.first.except('STATUS'))
        expect(version_poll(start + 2.hours, [], [intermediate])).to include(skipped: 1, applied: 0, complete: true)
        expect(retry_data).to include('at' => polled_at.to_i, 'e' => overflowed)
        expect(version_poll(start + 130.minutes, [], [no_show_at(polled_at + 1.minute)])).to include(applied: 1, complete: true)
        expect(appointment.reload.status).to eq('no_show')
      end

      it 'cancels the reception when a fresh removal confirms a mixed undated list (R19 H2)', :aggregate_failures, :mini_r20 do
        completed = completed_at(start + 39.minutes)
        expect(version_poll(start + 41.minutes, [completed])).to include(applied: 1, complete: true)
        expect(appointment.reload.status).to eq('completed')

        stale = completed.merge('UPDATE_DATE' => (start + 85.minutes).iso8601)
        removal = scheduled.slice('RECEPTION_CODE', 'COMPANY_CODE').merge('REMOVED' => 1)
        rows = %w[no_show scheduled].map { |status| { 'RECEPTION_CODE' => code, 'STATUS' => status } }
        expect(version_poll(start + 115.minutes, rows + [removal], [stale])).to include(skipped: 1, complete: true)
        expect(retry_data.fetch('e')).to eq('PROVIDER_STATUS' => ['no_show', nil], 'REMOVED' => '1')

        fresh = removal.merge('UPDATE_DATE' => (start + 112.minutes + 30.seconds).iso8601)
        expect(version_poll(start + 2.hours, [], [fresh])).to include(changed_codes: 1, applied: 1, complete: true)
        expect(appointment.reload.status).to eq('cancelled')
        expect(latest_marker(code)).to eq('removed')
      end

      it 'keeps a no-show retry when the stale removal was never listed (R20 H1)', :aggregate_failures, :mini_r21 do
        completed = completed_at(start + 39.minutes)
        expect(version_poll(start + 41.minutes, [completed])).to include(applied: 1, complete: true)
        row = { 'RECEPTION_CODE' => code, 'STATUS' => 'no_show' }
        old_removal = scheduled.merge('REMOVED' => 1, 'UPDATE_DATE' => (start + 35.minutes).iso8601)

        expect(version_poll(start + 115.minutes, [row], [old_removal])).to include(applied: 0, skipped: 1, complete: true)
        expect(retry_data.fetch('e')).to eq('PROVIDER_STATUS' => 'no_show')
        expect(appointment.reload.status).to eq('completed')

        fresh = no_show_at(start + 110.minutes + 30.seconds)
        expect(version_poll(start + 2.hours, [], [fresh])).to include(changed_codes: 1, applied: 1, complete: true)
        expect(appointment.reload.status).to eq('no_show')
      end

      it 'retains the first of five intervals until its pre-poll card is confirmed (R20 H2)', :aggregate_failures, :mini_r21 do
        expect(version_poll(start, [scheduled])).to include(applied: 1, complete: true)
        retry_at = start + 115.minutes
        rows = [40, 12, 13, 14, 16].map do |minute|
          { 'RECEPTION_CODE' => code, 'STARTTIME' => (start + minute.minutes).utc.iso8601,
            'ENDTIME' => (start + (minute + 20).minutes).utc.iso8601 }
        end
        fields = %w[STARTTIME ENDTIME]

        expect(version_poll(retry_at, rows, [scheduled])).to include(skipped: 1, complete: true)
        expect(retry_data.fetch('e')).to eq(fields.index_with { |field| rows.pluck(field) })
        rows.drop(1).each_with_index do |row, index|
          card = scheduled.merge(row, 'UPDATE_DATE' => (retry_at - (5 - index).minutes).iso8601)
          expect(version_poll(start + (130 + index).minutes, [], [card])).to include(applied: 0, skipped: 1, complete: true)
        end
        expect(retry_data.fetch('e')).to eq(rows.first.slice(*fields))

        latest = scheduled.merge(rows.first, 'UPDATE_DATE' => (retry_at - 1.minute).iso8601)
        expect(version_poll(start + 135.minutes, [], [latest])).to include(changed_codes: 1, applied: 1, complete: true)
        expect(appointment.reload.starts_at).to eq(start + 40.minutes)
      end

      it 'applies a dated no-show corroborated by the list after 25 undated intervals overflow (R21 H1)', :aggregate_failures, :mini_r22 do
        provider[:replay_older_rows] = true
        completed = completed_at(start + 39.minutes)
        expect(version_poll(start + 41.minutes, [completed])).to include(applied: 1, complete: true)
        retry_at = start + 115.minutes
        rows = overflow_intervals
        overflow = { 'STARTTIME' => true, 'ENDTIME' => true }
        rows.first['STATUS'] = 'no_show'

        expect(version_poll(retry_at, rows, [completed])).to include(applied: 0, skipped: 1, complete: true)
        expect(retry_data).to include('at' => retry_at.to_i, 'e' => overflow.merge('PROVIDER_STATUS' => 'no_show'))
        rows.first(3).each_with_index do |row, index|
          intermediate = no_show_at(retry_at - (3 - index).minutes).merge(row.except('STATUS'))
          expect(version_poll(start + (120 + index).minutes, [], [intermediate])).to include(applied: 0, skipped: 1, complete: true)
          expect(retry_data).to include('at' => retry_at.to_i, 'e' => overflow)
        end
        expect(appointment.reload).to have_attributes(status: 'completed', starts_at: start)

        confirmed = no_show_at(retry_at - 20.seconds).merge(rows.last)
        expect { expect(version_poll(start + 123.minutes, [confirmed])).to include(changed_codes: 1, applied: 1, complete: true) }
          .to change(provider[:card_reads], :size).by(1)
        expect(appointment.reload).to have_attributes(status: 'no_show', starts_at: start + 25.minutes, ends_at: start + 45.minutes)
      end

      %i[dated_sibling undated_sibling pending_status].each do |scenario|
        it "keeps retrying after #{scenario.to_s.tr('_', ' ')} until a newer card arrives (R22 H1)", :aggregate_failures, :mini_r23 do
          provider[:replay_older_rows] = true
          completed = completed_at(start + 39.minutes)
          expect(version_poll(start + 41.minutes, [completed])).to include(applied: 1, complete: true)
          retry_at = start + 115.minutes
          rows = overflow_intervals
          rows.last['STATUS'] = 'no_show'
          overflow = { 'STARTTIME' => true, 'ENDTIME' => true }
          expected = overflow.merge('PROVIDER_STATUS' => 'no_show')

          expect(version_poll(retry_at, rows, [completed])).to include(applied: 0, skipped: 1, complete: true)
          expect(retry_data).to include('at' => retry_at.to_i, 'e' => expected)

          version = retry_at - 20.seconds
          confirmed = rows.fetch(16).merge('UPDATE_DATE' => version.iso8601)
          no_show = no_show_at(version).merge(confirmed)
          if scenario == :pending_status
            listed = [confirmed]
            card = completed_at(version).merge(confirmed)
            intermediate = no_show
            pending = expected
          else
            sibling = rows.fetch(21)
            sibling = sibling.merge('UPDATE_DATE' => version.iso8601) if scenario == :dated_sibling
            listed = [confirmed, sibling]
            card = no_show
            intermediate = card.merge(sibling)
            pending = overflow
          end

          expect(version_poll(start + 123.minutes, listed, [card])).to include(applied: 0, skipped: 1, complete: true)
          expect(retry_data).to include('at' => retry_at.to_i, 'e' => pending)
          expect(version_poll(start + 124.minutes, [], [intermediate])).to include(changed_codes: 1, applied: 0, skipped: 1, complete: true)
          expect(retry_data).to include('at' => retry_at.to_i, 'e' => overflow)
          expect(appointment.reload).to have_attributes(status: 'completed', starts_at: start, ends_at: start + 20.minutes)

          latest = no_show_at(retry_at + 3.minutes).merge(rows.last)
          expect(version_poll(start + 125.minutes, [], [latest])).to include(changed_codes: 1, applied: 1, complete: true)
          expect(appointment.reload).to have_attributes(status: 'no_show', starts_at: start + 25.minutes, ends_at: start + 45.minutes)
          expect(provider[:card_reads]).to eq([code] * 5)
        end
      end

      it 'preserves a no-show expectation with a large multibyte version (R20 H3)', :aggregate_failures, :mini_r21 do
        completed = completed_at(start + 39.minutes)
        expect(version_poll(start + 41.minutes, [completed])).to include(applied: 1, complete: true)
        raw = "opaque-#{'я' * 1100}"
        row = { 'RECEPTION_CODE' => code, 'STATUS' => 'no_show', 'UPDATE_DATE' => raw, 'COMPANY_CABINET_CODE' => 'cabinet-2' }

        expect(version_poll(start + 115.minutes, [row], [completed])).to include(skipped: 1, complete: true)
        expect(latest_marker(code).bytesize).to be <= 2048
        expect(retry_data).to include('v' => "sha256:#{Digest::SHA256.hexdigest(raw)}", 'e' => { 'PROVIDER_STATUS' => 'no_show' },
                                      'c' => ['cabinet-2'])
        expect(version_poll(start + 2.hours, [], [completed])).to include(applied: 0, skipped: 1, complete: true)
        expect(appointment.reload.status).to eq('completed')

        fresh = no_show_at(start + 110.minutes + 30.seconds)
        expect(version_poll(start + 130.minutes, [], [fresh])).to include(changed_codes: 1, applied: 1, complete: true)
        expect(appointment.reload.status).to eq('no_show')
      end

      ['opaque-'.ljust(299, 'x'), 'я' * 1100].each do |prefix|
        it "restarts the retry for a new opaque version with a shared #{prefix.length}-character prefix (R20 H3)", :aggregate_failures, :mini_r21 do
          completed = completed_at(start + 39.minutes)
          expect(version_poll(start + 41.minutes, [completed])).to include(applied: 1, complete: true)
          row = { 'RECEPTION_CODE' => code, 'STATUS' => 'no_show' }
          first = "#{prefix}a"
          second = "#{prefix}b"
          first_at = start + 115.minutes
          second_at = start + 230.minutes

          expect(version_poll(first_at, [row.merge('UPDATE_DATE' => first)], [completed])).to include(skipped: 1, complete: true)
          expect(retry_data).to include('at' => first_at.to_i, 'v' => "sha256:#{Digest::SHA256.hexdigest(first)}")
          expect(version_poll(second_at, [row.merge('UPDATE_DATE' => second)], [completed])).to include(skipped: 1, complete: true)
          expect(retry_data).to include('at' => second_at.to_i, 'v' => "sha256:#{Digest::SHA256.hexdigest(second)}")

          fresh = no_show_at(second_at - 30.seconds)
          expect(version_poll(start + 236.minutes, [], [fresh])).to include(changed_codes: 1, applied: 1, complete: true)
          expect(appointment.reload.status).to eq('no_show')
        end
      end

      it 'starts a fresh retry for a provider revision that spells the previous revision digest (R21 M1)', :aggregate_failures, :mini_r22 do
        completed = completed_at(start + 39.minutes)
        expect(version_poll(start + 41.minutes, [completed])).to include(applied: 1, complete: true)
        first = "#{'q' * 2999}1"
        second = "sha256:#{Digest::SHA256.hexdigest(first)}"
        row = { 'RECEPTION_CODE' => code, 'STATUS' => 'no_show' }
        first_at = start + 115.minutes
        second_at = start + 230.minutes

        expect(version_poll(first_at, [row.merge('UPDATE_DATE' => first)], [completed])).to include(applied: 0, skipped: 1, complete: true)
        expect(retry_data).to include('at' => first_at.to_i, 'v' => second)
        expect(version_poll(second_at, [row.merge('UPDATE_DATE' => second)], [completed])).to include(applied: 0, skipped: 1, complete: true)
        expect(retry_data).to include('at' => second_at.to_i, 'v' => "raw:#{second}")

        fresh = no_show_at(second_at - 30.seconds)
        expect { expect(version_poll(start + 236.minutes, [], [fresh])).to include(changed_codes: 1, applied: 1, complete: true) }
          .to change(provider[:card_reads], :size).by(1)
        expect(appointment.reload.status).to eq('no_show')
      end

      it 'applies a fresh no-show beside an undated copy whose deleted service disappeared (R19 H3)', :aggregate_failures, :mini_r20 do
        provider[:replay_older_rows] = true
        create(:scheduling_service, account: account, custom_attributes: { 'medelement_nomenclature_code' => 'svc-a' })
        active = { 'NOMENCLATURE_CODE' => 'svc-a', 'PRICE' => 5000 }
        completed = scheduled.merge(
          'VISIT_STATUS_NAME' => 'Завершено', 'UPDATE_DATE' => (start + 39.minutes).iso8601,
          'SERVICES' => [active.merge('DELETED' => 0), { 'NOMENCLATURE_CODE' => 'svc-b', 'DELETED' => true }]
        )
        expect(version_poll(start + 41.minutes, [completed])).to include(applied: 1, complete: true)
        expect(appointment.reload.status).to eq('completed')

        copy = completed.except('UPDATE_DATE').merge('SERVICES' => [active])
        no_show = no_show_at(start + 110.minutes + 30.seconds).merge('SERVICES' => [active])
        expect(version_poll(start + 115.minutes, [completed, copy, no_show], [no_show])).to include(changed_codes: 1, applied: 1, complete: true)
        expect(appointment.reload.status).to eq('no_show')
        expect(latest_marker(code)).to match(/\A[a-f0-9]{64}\z/)
      end

      %i[invalid valid still_stale].each do |old_card|
        it "recovers a no-show when its earlier detail is #{old_card} (H1)", :aggregate_failures do
          if old_card == :valid
            expect(version_poll(start, [scheduled])).to include(applied: 1, complete: true)
          else
            start_scheduled_retry
          end
          previous = old_card == :valid ? scheduled : invalid_scheduled
          update_at = start + 110.minutes + 30.seconds
          no_show = scheduled.merge('VISIT_STATUS_NAME' => 'Не явился', 'UPDATE_DATE' => update_at.iso8601)
          retry_at = start + 115.minutes
          listed = old_card == :still_stale ? [no_show, scheduled] : [no_show]

          expect(version_poll(retry_at, listed, [previous])).to include(applied: 0, skipped: 1, complete: true)
          expected_retry = { 'at' => retry_at.to_i, 'v' => update_at.utc.iso8601 }
          expect(retry_data).to include(expected_retry)
          expect(appointment.reload.status).to eq('scheduled')

          if old_card == :still_stale
            expect(version_poll(start + 2.hours, [], [previous])).to include(applied: 0, skipped: 1, complete: true)
            expect(retry_data).to include(expected_retry)
          end

          expect { expect(version_poll(start + 130.minutes, [no_show], [no_show])).to include(changed_codes: 1, applied: 1, complete: true) }
            .to change(provider[:card_reads], :size).by(1)
          expect(provider[:lower_bounds].last).to end_with(old_card == :still_stale ? '11:57' : '11:52')
          expect(appointment.reload.status).to eq('no_show')
        end
      end

      it 'recovers the R12 no-show after its own invalid detail and an expired earlier retry (H1)', :aggregate_failures do
        start_scheduled_retry
        update_at = start + 116.minutes + 30.seconds
        no_show = scheduled.merge('VISIT_STATUS_NAME' => 'Не явился', 'UPDATE_DATE' => update_at.iso8601)
        expect(version_poll(start + 121.minutes, [no_show], [invalid_interval(no_show)])).to include(skipped: 1, complete: true)
        expect(retry_data).to include('at' => (start + 121.minutes).to_i, 'v' => update_at.utc.iso8601)

        expect { expect(version_poll(start + 135.minutes, [no_show], [no_show])).to include(changed_codes: 1, applied: 1, complete: true) }
          .to change(provider[:card_reads], :size).by(1)
        expect(provider[:lower_bounds].last).to end_with('11:58')
        expect(appointment.reload.status).to eq('no_show')
      end

      %i[undated_list corrupt_list undated_card bare_list].each do |missing_version|
        it "keeps retrying a lagged card with #{missing_version} until the list is empty (H1)", :aggregate_failures do
          expect(version_poll(start, [scheduled])).to include(applied: 1)
          no_show = no_show_at(start + 110.minutes + 30.seconds)
          retry_at = start + 115.minutes
          listed = case missing_version
                   when :undated_list then no_show.except('UPDATE_DATE')
                   when :corrupt_list then no_show.merge('UPDATE_DATE' => 'unparseable_update_date')
                   when :undated_card then no_show
                   when :bare_list then { 'RECEPTION_CODE' => code }
                   end
          card = missing_version == :undated_card ? scheduled.except('UPDATE_DATE') : scheduled
          expected_version = case missing_version
                             when :undated_card then zone.iso8601(no_show.fetch('UPDATE_DATE')).utc.iso8601
                             when :corrupt_list then 'unparseable_update_date'
                             else "unconfirmed:#{retry_at.to_i}"
                             end

          expect(version_poll(retry_at, [listed], [card])).to include(applied: 0, skipped: 1, complete: true)
          original_retry = retry_data
          expect(original_retry).to include('at' => retry_at.to_i, 'v' => expected_version)
          expect(appointment.reload.status).to eq('scheduled')

          expect { expect(version_poll(start + 2.hours, [], [card])).to include(applied: 0, skipped: 1, complete: true) }
            .to change(provider[:card_reads], :size).by(1)
          expect(retry_data).to eq(original_retry)

          expect { expect(version_poll(start + 130.minutes, [], [no_show])).to include(applied: 1, complete: true) }
            .to change(provider[:card_reads], :size).by(1)
          expect(appointment.reload.status).to eq('no_show')
        end
      end

      %i[older corrupt].each do |listed_version|
        it "keeps a pending version when the list returns a #{listed_version} version (H2)", :aggregate_failures do
          old_card = scheduled.merge('UPDATE_DATE' => (start + 112.minutes + 15.seconds).iso8601)
          update_at = start + 112.minutes + 45.seconds
          no_show = no_show_at(update_at)
          retry_at = start + 115.minutes
          expect(version_poll(start + 113.minutes, [old_card])).to include(applied: 1)
          expect(version_poll(retry_at, [no_show], [old_card])).to include(applied: 0, skipped: 1, complete: true)
          original_retry = retry_data
          expect(original_retry).to include('at' => retry_at.to_i, 'v' => update_at.utc.iso8601)

          row = listed_version == :older ? old_card : no_show.merge('UPDATE_DATE' => 'unparseable_update_date')
          expect(version_poll(retry_at + 1.minute, [row], [old_card])).to include(applied: 0, skipped: 1, complete: true)
          expect(retry_data).to eq(original_retry)

          expect { expect(version_poll(start + 130.minutes, [no_show], [no_show])).to include(applied: 1, complete: true) }
            .to change(provider[:card_reads], :size).by(1)
          expect(provider[:lower_bounds].last).to end_with('11:53')
          expect(appointment.reload.status).to eq('no_show')
        end
      end

      [true, false].each do |dated_card|
        it "starts a new retry for a changed card with #{dated_card ? 'a newer date' : 'no date'} and an undated list (H2)", :aggregate_failures do
          old_card = dated_card ? scheduled : scheduled.except('UPDATE_DATE')
          prior = dated_card ? old_card.merge('UPDATE_DATE' => (start - 90.seconds).iso8601) : old_card
          expect(version_poll(start - 1.minute, [prior])).to include(applied: 1)
          expect(version_poll(start, [old_card], [invalid_interval(old_card)])).to include(applied: 0, skipped: 1)
          original_retry = retry_data
          expect(original_retry.fetch('at')).to eq(start.to_i)

          retry_at = start + 115.minutes
          update_at = start + 110.minutes + 30.seconds
          listed = no_show_at(update_at).except('UPDATE_DATE')
          no_show = dated_card ? no_show_at(update_at) : listed
          expect(version_poll(retry_at, [listed], [invalid_interval(no_show)])).to include(applied: 0, skipped: 1, complete: true)
          expect(retry_data.fetch('at')).to eq(retry_at.to_i)
          expect(retry_data.fetch('m')).not_to eq(original_retry.fetch('m'))
          expect(retry_data['v']).to eq(dated_card ? update_at.utc.iso8601 : nil)

          expect { expect(version_poll(start + 130.minutes, [], [no_show])).to include(applied: 1, complete: true) }
            .to change(provider[:card_reads], :size).by(1)
          expect(appointment.reload.status).to eq('no_show')
        end
      end

      {
        fresh_dot: ['07.10.2026 11:50', true, true], fresh_iso: ['2026-10-07 11:50', true, true],
        same_content: ['07.10.2026 11:50', false, false], earlier_minute: ['07.10.2026 11:49', true, false],
        later_minute: ['07.10.2026 11:51', false, true]
      }.each do |scenario, (minute, changed, fresh)|
        it "checks a minute-precision card in the #{scenario} case (H3)", :aggregate_failures do
          expect(version_poll(start, [scheduled])).to include(applied: 1)
          update_at = start + 110.minutes + 30.seconds
          row = { 'RECEPTION_CODE' => code, 'UPDATE_DATE' => update_at.iso8601 }
          card = (changed ? no_show_at(update_at) : scheduled).merge('UPDATE_DATE' => minute)
          retry_at = start + 115.minutes

          expect(version_poll(retry_at, [row], [card])).to include(applied: fresh && changed ? 1 : 0, complete: true)
          expect(appointment.reload.status).to eq(fresh && changed ? 'no_show' : 'scheduled')
          if fresh
            expect(latest_marker(code)).not_to start_with('retry:')
          else
            expect(retry_data).to include('at' => retry_at.to_i, 'v' => update_at.utc.iso8601)
          end
        end
      end

      [nil, 'unparseable_update_date'].each do |incomplete_date|
        it "keeps a pending no-show when the old exact date returns after #{incomplete_date || 'a missing date'} (R15 H1)", :aggregate_failures do
          old_card = scheduled.merge('UPDATE_DATE' => (start + 112.minutes + 15.seconds).iso8601)
          no_show = no_show_at(start + 114.minutes + 30.seconds)
          retry_at = start + 115.minutes
          expect(version_poll(start + 113.minutes, [old_card])).to include(applied: 1)
          expect(version_poll(retry_at, [no_show.merge('UPDATE_DATE' => incomplete_date)], [old_card])).to include(applied: 0, skipped: 1)
          original_retry = retry_data
          expect(original_retry).to include('at' => retry_at.to_i, 'v' => incomplete_date || "unconfirmed:#{retry_at.to_i}")

          expect(version_poll(retry_at + 1.minute, [old_card])).to include(changed_codes: 1, applied: 0, skipped: 1, complete: true)
          expect(retry_data).to eq(original_retry)
          expect(appointment.reload.status).to eq('scheduled')

          expect { expect(version_poll(start + 130.minutes, [], [no_show])).to include(applied: 1, complete: true) }
            .to change(provider[:card_reads], :size).by(1)
          expect(provider[:lower_bounds].last).to end_with('11:53')
          expect(appointment.reload.status).to eq('no_show')
        end
      end

      [true, false].each do |fresh_card|
        it "upgrades an opaque retry when a dated list returns with a #{fresh_card ? 'fresh' : 'stale'} card (R15 H1)", :aggregate_failures do
          old_card = scheduled.merge('UPDATE_DATE' => (start + 112.minutes + 15.seconds).iso8601)
          retry_at = start + 115.minutes
          update_at = retry_at + 30.seconds
          no_show = no_show_at(update_at)
          expect(version_poll(start + 113.minutes, [old_card])).to include(applied: 1)
          expect(version_poll(retry_at, [no_show.except('UPDATE_DATE')], [old_card])).to include(applied: 0, skipped: 1)
          expect(retry_data.fetch('v')).to eq("unconfirmed:#{retry_at.to_i}")

          if fresh_card
            expect(version_poll(retry_at + 1.minute, [no_show])).to include(applied: 1, complete: true)
          else
            expect(version_poll(retry_at + 1.minute, [no_show], [old_card])).to include(applied: 0, skipped: 1)
            expect(retry_data.fetch('v')).to eq(update_at.utc.iso8601)
            expect(version_poll(retry_at + 2.minutes, [no_show])).to include(applied: 1, complete: true)
          end
          expect(appointment.reload.status).to eq('no_show')
        end
      end

      %i[applied intermediate undated].each do |card_kind|
        it "uses provider time to compare a newly dated list with the #{card_kind} card (R16 H1)", :aggregate_failures, :mini_r17 do
          old_card = scheduled.merge('UPDATE_DATE' => (start + 112.minutes + 15.seconds).iso8601)
          intermediate = old_card.merge('ENDTIME' => '2026-10-07 10:30:00', 'UPDATE_DATE' => (start + 112.minutes + 30.seconds).iso8601)
          update_at = start + 112.minutes + 45.seconds
          no_show = no_show_at(update_at)
          retry_at = start + 115.minutes
          opaque_version = "unconfirmed:#{retry_at.to_i}"
          expect(version_poll(start + 113.minutes, [old_card])).to include(applied: 1)
          expect(version_poll(retry_at, [no_show.except('UPDATE_DATE')], [old_card])).to include(applied: 0, skipped: 1)
          expect(retry_data.fetch('v')).to eq(opaque_version)

          card = { applied: old_card, intermediate: intermediate, undated: old_card.except('UPDATE_DATE') }.fetch(card_kind)
          expect(version_poll(retry_at + 1.minute, [no_show], [card])).to include(applied: 0, skipped: 1)
          version = card_kind == :undated ? opaque_version : update_at.utc.iso8601
          expect(retry_data.fetch('v')).to eq(version)

          expect(version_poll(start + 2.hours, [], [intermediate])).to include(applied: 0, skipped: 1)
          expect(retry_data.fetch('v')).to eq(version)
          expect(appointment.reload).to have_attributes(status: 'scheduled', ends_at: start + 20.minutes)

          expect(version_poll(start + 130.minutes, [], [no_show])).to include(applied: 1, complete: true)
          expect(appointment.reload.status).to eq('no_show')
        end
      end

      describe 'pending conflicts from incomplete list rows', :mini_r17 do
        def retry_at = start + 115.minutes
        def stale_card = scheduled.merge('ENDTIME' => '2026-10-07 10:35:00', 'UPDATE_DATE' => (start + 85.minutes).iso8601)
        def no_show = no_show_at(start + 110.minutes + 30.seconds)
        def expected_status = { 'PROVIDER_STATUS' => 'no_show' }

        before { version_poll(start, [scheduled]) }

        { 'one list (R17 H1a)' => false, 'successive lists (R17 H1b)' => true }.each do |scenario, separate_polls|
          it "keeps independent conflicts from #{scenario}", :aggregate_failures, :mini_r18 do
            shifted_card = stale_card.merge('ENDTIME' => '2026-10-07 10:40:00')
            status_row = no_show.slice('RECEPTION_CODE', 'VISIT_STATUS_NAME')
            if separate_polls
              expect(version_poll(retry_at, [status_row], [stale_card])).to include(applied: 0, skipped: 1)
              expect(retry_data).to include('at' => retry_at.to_i, 'e' => expected_status)
              time_row = shifted_card.slice('RECEPTION_CODE', 'ENDTIME')
              expect(version_poll(retry_at + 1.minute, [time_row], [stale_card])).to include(applied: 0, skipped: 1)
            else
              expect(version_poll(retry_at, [shifted_card, status_row], [stale_card])).to include(applied: 0, skipped: 1)
            end
            expected_fields = expected_status.merge('ENDTIME' => (start + 40.minutes).utc.iso8601)
            expect(retry_data).to include('at' => retry_at.to_i, 'e' => expected_fields)

            expect(version_poll(start + 2.hours, [], [shifted_card])).to include(applied: 0, skipped: 1, complete: true)
            outstanding = described_class::DeltaSeen.deferred_for(hook.id, cutoff: retry_at).fetch(code, {})
            expect(outstanding).to include('at' => retry_at.to_i, 'e' => expected_status)
            expect(appointment.reload).to have_attributes(status: 'scheduled', ends_at: start + 20.minutes)

            fresh_card = no_show.merge('ENDTIME' => shifted_card.fetch('ENDTIME'))
            expect(version_poll(start + 130.minutes, [], [fresh_card])).to include(changed_codes: 1, applied: 1, complete: true)
            expect(appointment.reload).to have_attributes(status: 'no_show', ends_at: start + 40.minutes)
          end
        end

        [nil, 'unparseable_update_date'].each do |date|
          it "waits for the saved outcome after the list with #{date || 'no date'} goes empty (R16 H2)", :aggregate_failures do
            row = no_show.slice('RECEPTION_CODE', 'VISIT_STATUS_NAME').merge('UPDATE_DATE' => date)
            expect(version_poll(retry_at, [row], [stale_card])).to include(applied: 0, skipped: 1)
            saved = { 'at' => retry_at.to_i, 'v' => date || "unconfirmed:#{retry_at.to_i}", 'e' => expected_status }
            expect(retry_data).to include(saved)

            expect(version_poll(start + 2.hours, [], [stale_card])).to include(applied: 0, skipped: 1)
            expect(retry_data).to include(saved)
            expect(appointment.reload).to have_attributes(status: 'scheduled', ends_at: start + 20.minutes)

            expect { expect(version_poll(start + 130.minutes, [], [no_show])).to include(applied: 1, complete: true) }
              .to change(provider[:card_reads], :size).by(1)
            expect(appointment.reload.status).to eq('no_show')
          end

          it "expires the same #{date || 'undated'} conflict across different stale cards (R16 H2)", :aggregate_failures do
            row = no_show.except('ENDTIME').merge('UPDATE_DATE' => date)
            expect(version_poll(retry_at, [row], [stale_card])).to include(applied: 0, skipped: 1)
            saved = retry_data.slice('at', 'v', 'e')
            expect(saved).to include('at' => retry_at.to_i, 'e' => expected_status)

            [stale_card, stale_card.merge('ENDTIME' => '2026-10-07 10:40:00')].each_with_index do |card, index|
              expect(version_poll(start + 2.hours + (index * 5).minutes, [], [card])).to include(applied: 0, skipped: 1)
              expect(retry_data).to include(saved)
            end

            expect { expect(version_poll(retry_at + 121.minutes, [])).to include(changed_codes: 0, complete: true) }
              .not_to change(provider[:card_reads], :size)
            expect(appointment.reload.status).to eq('scheduled')
          end

          it "keeps a no-show with #{date || 'no date'} beside an older dated row (R16 H3)", :aggregate_failures do
            row = no_show.merge('UPDATE_DATE' => date)
            expect(version_poll(retry_at, [stale_card, row], [stale_card])).to include(applied: 0, skipped: 1)
            saved = { 'at' => retry_at.to_i, 'v' => (start + 85.minutes).utc.iso8601, 'e' => expected_status }
            expect(retry_data).to include(saved)

            expect(version_poll(start + 2.hours, [], [stale_card])).to include(applied: 0, skipped: 1)
            expect(retry_data).to include(saved)
            expect(appointment.reload).to have_attributes(status: 'scheduled', ends_at: start + 20.minutes)

            fresh_card = date ? no_show.except('UPDATE_DATE') : no_show
            expect(version_poll(start + 130.minutes, [], [fresh_card])).to include(applied: 1, complete: true)
            expect(appointment.reload.status).to eq('no_show')
          end
        end

        it 'supersedes a saved outcome only when the card changed after the retry started (R16 H2)', :aggregate_failures do
          row = no_show.except('UPDATE_DATE', 'ENDTIME')
          expect(version_poll(retry_at, [row], [stale_card])).to include(applied: 0, skipped: 1)
          expect(retry_data).to include('e' => expected_status)

          completed = stale_card.merge('VISIT_STATUS_NAME' => 'Завершено', 'UPDATE_DATE' => retry_at.iso8601)
          expect(version_poll(start + 2.hours, [], [completed])).to include(applied: 0, skipped: 1)
          expect(retry_data).to include('at' => retry_at.to_i, 'e' => expected_status)

          newer = completed.merge('UPDATE_DATE' => (retry_at + 3.minutes).iso8601)
          expect(version_poll(start + 130.minutes, [], [newer])).to include(applied: 1, complete: true)
          expect(appointment.reload.status).to eq('completed')
        end

        it 'keeps an undated removal beside an older dated row (R16 H3)', :aggregate_failures do
          removal = stale_card.except('UPDATE_DATE').merge('REMOVED' => 1)
          expect(version_poll(retry_at, [stale_card, removal], [stale_card])).to include(applied: 0, skipped: 1)
          expect(retry_data).to include('e' => { 'REMOVED' => '1' })

          expect(version_poll(start + 2.hours, [], [stale_card])).to include(applied: 0, skipped: 1)
          expect(appointment.reload.status).to eq('scheduled')

          expect(version_poll(start + 130.minutes, [], [removal])).to include(applied: 1, complete: true)
          expect(appointment.reload.status).to eq('cancelled')
        end
      end

      %i[full minimal].product([nil, 'unparseable_update_date']).each do |copy_size, date|
        it "applies a fresh no-show beside a #{copy_size} copy with #{date || 'no date'} (R17 H2)", :aggregate_failures, :mini_r18 do
          provider[:replay_older_rows] = true
          completed = scheduled.merge('VISIT_STATUS_NAME' => 'Завершено', 'UPDATE_DATE' => (start + 35.minutes).iso8601)
          no_show = no_show_at(start + 110.minutes + 30.seconds)
          copy = copy_size == :full ? completed : completed.slice('RECEPTION_CODE', 'VISIT_STATUS_NAME')
          rows = [completed, copy.merge('UPDATE_DATE' => date), no_show]

          expect(version_poll(start + 40.minutes, [completed])).to include(applied: 1, complete: true)
          expect(appointment.reload.status).to eq('completed')

          expect(version_poll(start + 115.minutes, rows, [no_show])).to include(changed_codes: 1, applied: 1, complete: true)
          expect(appointment.reload.status).to eq('no_show')
          expect(latest_marker(code)).to match(/\A[a-f0-9]{64}\z/)
        end
      end

      it 'keeps retrying when an undated completion changes the previous service (R18 H1)', :aggregate_failures, :mini_r19 do
        provider[:replay_older_rows] = true
        service_a, service_b = %w[svc-a svc-b].map do |nomenclature|
          create(:scheduling_service, account: account, custom_attributes: { 'medelement_nomenclature_code' => nomenclature })
        end
        completed = scheduled.merge(
          'VISIT_STATUS_NAME' => 'Завершено', 'UPDATE_DATE' => (start + 35.minutes).iso8601,
          'SERVICES' => [{ 'NOMENCLATURE_CODE' => 'svc-a', 'PRICE' => 5000 }]
        )
        no_show = no_show_at(start + 110.minutes + 30.seconds).merge('SERVICES' => completed.fetch('SERVICES'))
        updated = completed.merge('SERVICES' => [{ 'NOMENCLATURE_CODE' => 'svc-b', 'PRICE' => 7000 }])
        retry_at = start + 115.minutes

        expect(version_poll(start + 40.minutes, [completed])).to include(applied: 1, complete: true)
        expect(appointment.reload).to have_attributes(status: 'completed', service: service_a)

        rows = [completed, no_show, updated.except('UPDATE_DATE')]
        expect(version_poll(retry_at, rows, [no_show])).to include(applied: 0, skipped: 1, complete: true)
        expect(retry_data).to include('at' => retry_at.to_i, 'e' => { 'PROVIDER_STATUS' => 'completed' })
        expect(appointment.reload.service).to eq(service_a)

        fresh = updated.merge('UPDATE_DATE' => (start + 111.minutes + 50.seconds).iso8601)
        expect(version_poll(start + 130.minutes, [], [fresh])).to include(changed_codes: 1, applied: 1, complete: true)
        expect(appointment.reload).to have_attributes(status: 'completed', service: service_b)
        expect(latest_marker(code)).to match(/\A[a-f0-9]{64}\z/)
      end

      [
        [%w[no_show completed], 'completed', false],
        [%w[completed no_show], 'completed', false],
        [%w[no_show completed], 'no_show', false],
        [%w[no_show completed], 'completed', true]
      ].each do |list_order, intermediate_status, separate_polls|
        it "keeps #{list_order.join(' and ')} from #{separate_polls ? 'separate polls' : 'one list'} after #{intermediate_status} (R18 H2)",
           :aggregate_failures, :mini_r19 do
          names = { 'no_show' => 'Не явился', 'completed' => 'Завершено' }
          rows = list_order.map { |status| { 'RECEPTION_CODE' => code, 'VISIT_STATUS_NAME' => names.fetch(status) } }
          stale = scheduled.merge('UPDATE_DATE' => (start + 85.minutes).iso8601)
          retry_at = start + 115.minutes
          version = "unconfirmed:#{retry_at.to_i}"
          expect(version_poll(start, [scheduled])).to include(applied: 1, complete: true)

          if separate_polls
            expect(version_poll(retry_at, rows.shift(1), [stale])).to include(applied: 0, skipped: 1, complete: true)
            expect(retry_data).to include('at' => retry_at.to_i, 'e' => { 'PROVIDER_STATUS' => list_order.first })
          end
          listed_at = separate_polls ? retry_at + 1.minute : retry_at
          expect(version_poll(listed_at, rows, [stale])).to include(applied: 0, skipped: 1, complete: true)
          expect(retry_data).to include('at' => retry_at.to_i, 'v' => version, 'e' => { 'PROVIDER_STATUS' => list_order })

          intermediate = stale.merge('UPDATE_DATE' => (start + 100.minutes).iso8601, 'VISIT_STATUS_NAME' => names.fetch(intermediate_status))
          final_status = (list_order - [intermediate_status]).first
          expect(version_poll(start + 2.hours, [], [intermediate])).to include(applied: 0, skipped: 1, complete: true)
          expect(retry_data).to include('at' => retry_at.to_i, 'v' => version, 'e' => { 'PROVIDER_STATUS' => final_status })
          expect(appointment.reload.status).to eq('scheduled')

          fresh = stale.merge('UPDATE_DATE' => (start + 110.minutes + 30.seconds).iso8601, 'VISIT_STATUS_NAME' => names.fetch(final_status))
          expect(version_poll(start + 130.minutes, [], [fresh])).to include(changed_codes: 1, applied: 1, complete: true)
          expect(appointment.reload.status).to eq(final_status)
          expect(latest_marker(code)).to match(/\A[a-f0-9]{64}\z/)
        end
      end

      it 'retains a scheduled expectation after the card confirms no-show (R18 H2)', :aggregate_failures, :mini_r19 do
        completed = scheduled.merge('VISIT_STATUS_NAME' => 'Завершено')
        expect(version_poll(start, [completed])).to include(applied: 1, complete: true)
        stale = completed.merge('UPDATE_DATE' => (start + 85.minutes).iso8601)
        rows = %w[scheduled no_show].map { |status| { 'RECEPTION_CODE' => code, 'STATUS' => status } }
        retry_at = start + 115.minutes
        version = "unconfirmed:#{retry_at.to_i}"

        expect(version_poll(retry_at, rows, [stale])).to include(applied: 0, skipped: 1, complete: true)
        expect(retry_data).to include('at' => retry_at.to_i, 'v' => version, 'e' => { 'PROVIDER_STATUS' => [nil, 'no_show'] })

        expect(version_poll(start + 2.hours, [], [no_show_at(start + 100.minutes)])).to include(applied: 0, skipped: 1, complete: true)
        expect(retry_data).to include('at' => retry_at.to_i, 'v' => version, 'e' => { 'PROVIDER_STATUS' => nil })
        expect(appointment.reload.status).to eq('completed')

        fresh = scheduled.merge('UPDATE_DATE' => (start + 110.minutes + 30.seconds).iso8601, 'STATUS' => 'scheduled')
        expect(version_poll(start + 130.minutes, [], [fresh])).to include(changed_codes: 1, applied: 1, complete: true)
        expect(appointment.reload.status).to eq('scheduled')
        expect(latest_marker(code)).to match(/\A[a-f0-9]{64}\z/)
      end

      it 'keeps retrying when the undated list reports a no-show and only the end time changed on the card (R15 H2)', :aggregate_failures do
        expect(version_poll(start, [scheduled])).to include(applied: 1)
        shifted_card = scheduled.merge('ENDTIME' => '2026-10-07 10:30:00', 'UPDATE_DATE' => (start + 85.minutes).iso8601)
        no_show = no_show_at(start + 110.minutes + 30.seconds)
        retry_at = start + 115.minutes

        expect(version_poll(retry_at, [no_show.except('UPDATE_DATE')], [shifted_card])).to include(applied: 0, skipped: 1, complete: true)
        expect(retry_data).to include('at' => retry_at.to_i, 'v' => "unconfirmed:#{retry_at.to_i}",
                                      'e' => { 'PROVIDER_STATUS' => 'no_show', 'ENDTIME' => (start + 20.minutes).utc.iso8601 })
        expect(appointment.reload).to have_attributes(status: 'scheduled', ends_at: start + 20.minutes)

        expect { expect(version_poll(start + 130.minutes, [], [no_show])).to include(applied: 1, complete: true) }
          .to change(provider[:card_reads], :size).by(1)
        expect(appointment.reload.status).to eq('no_show')
      end

      it 'accepts a fresh dated no-show in a list mixed with older, undated and corrupt rows (R15 H2)', :aggregate_failures, :mini_r17 do
        expect(version_poll(start, [scheduled])).to include(applied: 1)
        no_show = no_show_at(start + 110.minutes + 30.seconds)
        rows = [scheduled.merge('UPDATE_DATE' => (start + 100.minutes).iso8601), no_show,
                scheduled.except('UPDATE_DATE'), scheduled.merge('UPDATE_DATE' => 'unparseable_update_date')]

        expect(version_poll(start + 115.minutes, rows, [no_show])).to include(applied: 1, complete: true)
        expect(appointment.reload.status).to eq('no_show')
      end

      it 'keeps one expiry when different stale cards lag behind the same version (R15 M1)', :aggregate_failures do
        expect(version_poll(start, [scheduled])).to include(applied: 1)
        no_show = no_show_at(start + 110.minutes + 30.seconds)
        retry_at = start + 115.minutes
        expect(version_poll(retry_at, [no_show], [scheduled])).to include(applied: 0, skipped: 1)
        original_retry = retry_data

        [5, 119].zip(%w[10:30:00 10:40:00]).each do |minutes, ends_at|
          stale_card = scheduled.merge('ENDTIME' => "2026-10-07 #{ends_at}")
          expect(version_poll(retry_at + minutes.minutes, [], [stale_card])).to include(applied: 0, skipped: 1)
          expect(retry_data).to include(original_retry.slice('at', 'v'))
          expect(retry_data.fetch('m')).not_to eq(original_retry.fetch('m'))
        end

        expect { expect(version_poll(retry_at + 121.minutes, [])).to include(changed_codes: 0, complete: true) }
          .not_to change(provider[:card_reads], :size)
      end

      it 'keeps the original expiry when an expired card loses and regains its date (R15 M1)', :aggregate_failures do
        backlog = scheduled.merge('RECEPTION_CODE' => 'rx-z-overlap', 'UPDATE_DATE' => (start - 2.minutes).iso8601,
                                  'STARTTIME' => '2026-10-07 11:00:00', 'ENDTIME' => '2026-10-07 11:20:00')
        expect(version_poll(start - 2.minutes, [backlog])).to include(applied: 1)
        start_scheduled_retry
        original_retry = retry_data
        stub_const("#{described_class}::MAX_CHANGED", 1)
        undated = scheduled.except('UPDATE_DATE')

        expect(version_poll(start + 121.minutes, [undated, backlog], [invalid_interval(undated)])).to include(skipped: 1, complete: false)
        expect(retry_data).to eq(original_retry)
        expect(version_poll(start + 122.minutes, [scheduled], [invalid_scheduled])).to include(skipped: 1, complete: true)
        expect(retry_data).to eq(original_retry)

        expect { expect(version_poll(start + 136.minutes, [])).to include(changed_codes: 0, complete: true) }
          .not_to change(provider[:card_reads], :size)
      end

      it 'starts a separate retry for a new opaque revision and applies it with an empty list', :aggregate_failures do
        start_scheduled_retry
        first = no_show_at(start).merge('UPDATE_DATE' => 'revision-first')
        second = first.merge('UPDATE_DATE' => 'revision-second')
        first_at = start + 121.minutes
        second_at = first_at + 1.minute
        expect(version_poll(first_at, [first], [invalid_interval(first)])).to include(applied: 0, skipped: 1)
        expect(retry_data).to include('at' => first_at.to_i, 'v' => 'revision-first')
        expect(version_poll(second_at, [second], [invalid_interval(second)])).to include(applied: 0, skipped: 1)
        expect(retry_data).to include('at' => second_at.to_i, 'v' => 'revision-second')

        expect(version_poll(start + 130.minutes, [], [second])).to include(applied: 1, complete: true)
        expect(appointment.reload.status).to eq('no_show')
      end

      it 'keeps an applied marker for an exact minute-precision duplicate (R15 M2)', :aggregate_failures do
        card = scheduled.merge('UPDATE_DATE' => '07.10.2026 09:59')
        expect(version_poll(start, [card])).to include(applied: 1)
        applied_marker = latest_marker(code)
        expect(version_poll(start + 1.minute, [card])).to include(applied: 0, skipped: 1, complete: true)
        expect(latest_marker(code)).to eq(applied_marker)

        expect { expect(version_poll(start + 10.minutes, [])).to include(changed_codes: 0, complete: true) }
          .not_to change(provider[:card_reads], :size)
      end

      it 'keeps the original retry window for a replay after two capped polls (M3)', :aggregate_failures do
        cron = Integrations::Medelement::CronScheduleService
        allow(cron).to receive(:cron_enabled?).and_return(true)
        backoff = Integrations::Medelement::SyncCursor.create!(
          hook: hook, name: Integrations::Medelement::Configuration::FULL_SWEEP_BACKOFF_CURSOR_NAME, current_interval_seconds: 900
        )
        scheduler = cron.new(hook: hook)
        scheduler.sync!
        schedule_name = "#{cron.job_name_for(hook.id)}_realtime"
        expected_cron = configuration.receptions_sync_cron_expression
        start_scheduled_retry
        original_retry = retry_data
        cursor = Integrations::Medelement::SyncCursor.find_by!(hook: hook, name: 'receptions_delta')
        [119, 120].each do |minutes|
          polled_at = start + minutes.minutes
          wave = Array.new(201) do |index|
            { 'RECEPTION_CODE' => "removed-#{minutes}-#{index}", 'COMPANY_CODE' => configuration.organization_id,
              'REMOVED' => 1, 'UPDATE_DATE' => (polled_at - 30.seconds).iso8601 }
          end
          expect { expect(version_poll(polled_at, wave + [scheduled], wave)).to include(applied: 200, complete: false) }
            .to change(provider[:card_reads], :size).by(200)
          expect(cursor.reload.value).to eq(start)
          expect(provider[:lower_bounds].last).to end_with('09:57')
          expect(backoff.reload.current_interval_seconds).to eq(900)
          expect(Sidekiq::Cron::Job.find(schedule_name).cron).to eq(expected_cron)
        end
        expect(version_poll(start + 121.minutes, [scheduled], [invalid_scheduled])).to include(skipped: 1, complete: true)
        expect(provider[:lower_bounds].last).to end_with('09:57')
        expect(retry_data).to eq(original_retry)
        expect(original_retry).to include('at' => start.to_i, 'v' => zone.iso8601(scheduled.fetch('UPDATE_DATE')).utc.iso8601)

        expect { expect(version_poll(start + 136.minutes, [scheduled], [invalid_scheduled])).to include(changed_codes: 0, complete: true) }
          .not_to change(provider[:card_reads], :size)
        expect(provider[:lower_bounds].last).to end_with('11:58')
      ensure
        scheduler&.destroy!
      end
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
        prefix = kind == :invalid_interval ? 'retry:' : 'out_of_scope:'
        expect(latest_marker(refusal_codes.first)).to start_with(prefix)

        poll2 = described_class.new(hook: hook, client: client).perform
        expect(poll2[:applied]).to eq(1)
        expect(Scheduling::Appointment.exists?(external_ref: "medelement:reception:#{valid_code}")).to be(true)
        expect(cursor.reload.value).to be > orig_value
        orig_value = cursor.value
      end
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

      def poll_with_scope_reads(batch_reads, individual_reads)
        poller = described_class.new(hook: hook, client: client)
        allow(poller).to receive(:appt_updated_at).and_wrap_original do |read, code|
          individual_reads << code
          read.call(code)
        end
        allow(poller).to receive(:load_scope_snapshots).and_wrap_original do |load, codes|
          observer = lambda do |*event|
            sql, cached = event.last.values_at(:sql, :cached)
            table = sql[/\bFROM "(scheduling_\w+)"/, 1]
            batch_reads << [codes.size, table, cached || false] if table
          end
          ActiveSupport::Notifications.subscribed(observer, 'sql.active_record') { load.call(codes) }
        end
        poller.perform
      end

      it 'saves #201, advances cursor, and keeps polls 3-4 complete without unnecessary re-reads', :aggregate_failures, :delta_race do
        allow(Integrations::Medelement::ReceptionsSyncService).to receive(:new).and_call_original
        hook.update!(settings: hook.settings.merge('sync_patients' => false))
        cursor = Integrations::Medelement::SyncCursor.create!(
          hook: hook, name: 'receptions_delta', value: 10.minutes.ago, last_success_at: 10.minutes.ago
        )
        orig_value = cursor.value
        seed_existing_receptions!(refusal_codes)
        batch_reads = []
        individual_reads = []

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
            result = ApplicationRecord.cache { poll_with_scope_reads(batch_reads, individual_reads) }
            expect(cursor.reload.value).to eq(result[:complete] ? Time.current : orig_value)
            expect(client).to have_received(:get_reception).exactly(reads).times
            result
          end
        end
        allow(client).to receive(:receptions_by_update_date).and_return(list_rows)
        overlap_poll = travel(4.minutes) { ApplicationRecord.cache { poll_with_scope_reads(batch_reads, individual_reads) } }

        expect(polls.map { |p| p.slice(:applied, :complete) }).to eq(
          [{ applied: 0, complete: false }, { applied: 1, complete: true }, { applied: 0, complete: true }, { applied: 0, complete: true }]
        )
        expect(Scheduling::Appointment.exists?(external_ref: "medelement:reception:#{valid_code}")).to be(true)
        expect(cursor.reload.value).to be > orig_value
        expect(client).to have_received(:get_reception).exactly(201).times
        expect(client).to have_received(:get_reception).with(reception_code: valid_code, version: :v2).once
        expect(overlap_poll).to include(applied: 0, skipped: 201, complete: true)
        expect(batch_reads).to eq(Array.new(4) { [[200, 'scheduling_appointments', false], [200, 'scheduling_resources', false]] }.flatten(1))
        expect(individual_reads.intersection(refusal_codes)).to match_array(refusal_codes)
        expect(individual_reads.count { |code| refusal_codes.include?(code) }).to eq(200)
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

      describe 'scope changes committed by another PostgreSQL session', :delta_race do
        let(:code) { 'rx-h5:refused' }
        let(:cursor) do
          Integrations::Medelement::SyncCursor.create!(hook: hook, name: 'receptions_delta', value: 10.minutes.ago, last_success_at: 10.minutes.ago)
        end
        let(:appointment) { account.scheduling_appointments.find_by!(external_ref: "medelement:reception:#{code}") }

        before do
          allow(Integrations::Medelement::ReceptionsSyncService).to receive(:new).and_call_original
          hook.update!(settings: hook.settings.merge('sync_patients' => false))
          cursor
        end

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

        def restore_mapping!
          specialists = %w[doctor-2 removed-doctor].map do |specialist|
            { 'specialistCode' => specialist, 'userName' => specialist, 'cabinets' => [{ 'companyCabinetCode' => 'cabinet-2' }] }
          end
          Integrations::Medelement::SpecialistsSyncService.new(
            account: account, client: client, configuration: configuration, source: { specialists: specialists }
          ).perform
        end

        def backend_pid(connection = ActiveRecord::Base.connection) = connection.select_value('SELECT pg_backend_pid()')

        def commit_in_other_session(race, cursor_value: nil)
          poll_pid = backend_pid
          writer_pid = Thread.new do
            ActiveRecord::Base.connection_pool.with_connection do |connection|
              case race
              when :full_import then import_full_snapshot!
              when :remap then restore_mapping!
              else account.scheduling_appointments.find_by!(external_ref: "medelement:reception:#{code}").update!(client_name: 'Local Edit')
              end
              expect(cursor.class.find(cursor.id).value).to eq(cursor_value) if cursor_value
              backend_pid(connection)
            end
          end.value
          expect(writer_pid).not_to eq(poll_pid)
        end

        def stub_provider(race, changed_at:, following: nil)
          specialist, cabinet = race == :full_import ? %w[doctor-2 foreign:2] : %w[removed-doctor cabinet-2]
          payload = detail_payload(code, specialist: specialist).merge(
            'COMPANY_CABINET_CODE' => cabinet, 'ACTIVE' => 1, 'REMOVED' => 0, 'VISIT_STATUS_NAME' => 'Не явился'
          )
          allow(client).to receive(:receptions_by_update_date) do |update_date_from:|
            from = ActiveSupport::TimeZone[configuration.time_zone].strptime(update_date_from, '%d.%m.%Y %H:%M')
            from <= changed_at ? [payload, following].compact : []
          end
          allow(client).to receive(:get_reception).with(reception_code: code, version: :v2).and_return(payload)
        end

        def poll_while_writer_commits(race, sql_pattern, cursor_value: nil)
          owner = Thread.current
          wrote = false
          observer = lambda do |*event|
            next if Thread.current != owner || wrote || !sql_pattern.match?(event.last[:sql])

            wrote = true
            expect(event.last[:cached]).to be_falsey
            commit_in_other_session(race, cursor_value: cursor_value)
          end
          result = ActiveSupport::Notifications.subscribed(observer, 'sql.active_record') { service.perform }
          expect(wrote).to be(true)
          result
        end

        def expect_catch_up
          expect(latest_marker(code)).to start_with('out_of_scope:')
          expect(travel(15.minutes) { service.perform }).to include(changed_codes: 1, applied: 1, complete: true)
          expect(appointment.status).to eq('no_show')
        end

        next_polls = [1, 15]
        %i[full_import remap local_edit].each do |race|
          next_polls.each do |next_poll_minutes|
            it "retains the refusal if #{race} commits before its marker and the next poll is +#{next_poll_minutes}m", :aggregate_failures do
              seed_existing_receptions!([code]) unless race == :full_import
              stub_provider(race, changed_at: (next_poll_minutes == 1 ? 2 : 5).minutes.ago)
              described_class::DeltaSeen.record!(hook: hook, reception_code: code, change_marker: 'out_of_scope:legacy:not-json')
              allow(service).to receive(:apply_detail!).and_wrap_original do |apply, *args, **kwargs|
                apply.call(*args, **kwargs).tap { commit_in_other_session(race) }
              end

              expect(service.perform).to include(applied: 0, skipped: 1, complete: true)
              expect(latest_marker(code)).to start_with('out_of_scope:[')
              allow(service).to receive(:apply_detail!).and_call_original
              applied = race == :local_edit ? 0 : 1
              result = travel(next_poll_minutes.minutes) { service.perform }
              expect(result).to include(changed_codes: 1, applied: applied, skipped: 1 - applied, complete: true)
              expect(appointment.reload.status).to eq(race == :local_edit ? 'scheduled' : 'no_show')
              expect(appointment.client_name).to eq('Local Edit') if race == :local_edit
              expect(client).to have_received(:get_reception).twice
            end
          end
        end

        repeated_rows = [true, false]
        %i[full_import remap].each do |race|
          it "retains the refusal when #{race} commits while reading the next reception", :aggregate_failures do
            seed_existing_receptions!([code]) if race == :remap
            following = detail_payload('rx-next', specialist: 'doctor-2', start_time: '07.10.2026 11:00', end_time: '07.10.2026 11:20')
            following['COMPANY_CABINET_CODE'] = 'cabinet-2'
            stub_provider(race, changed_at: 5.minutes.ago, following: following)
            original_value = cursor.value
            allow(client).to receive(:get_reception).with(reception_code: 'rx-next', version: :v2) do
              expect(latest_marker(code)).to start_with('out_of_scope:')
              commit_in_other_session(race, cursor_value: original_value)
              following
            end

            expect(service.perform).to include(changed_codes: 2, applied: 1, skipped: 1, complete: true)
            expect_catch_up
          end

          it "retains the refusal when #{race} commits just before the cursor commits", :aggregate_failures do
            seed_existing_receptions!([code]) if race == :remap
            stub_provider(race, changed_at: 5.minutes.ago)

            result = poll_while_writer_commits(race, /\AUPDATE "medelement_sync_cursors"/, cursor_value: cursor.value)
            expect(result).to include(applied: 0, skipped: 1, complete: true)
            expect_catch_up
          end

          repeated_rows.each do |listed|
            it "recovers when #{race} commits after its SELECT with #{listed ? 'a repeated row' : 'an empty list'} (H5)", :aggregate_failures do
              seed_existing_receptions!([code]) if race == :remap
              started_at = Time.current.beginning_of_minute
              changed_at = started_at - (listed ? 150 : 300).seconds
              stub_provider(race, changed_at: changed_at)
              expect(travel_to(started_at) { service.perform }).to include(skipped: 1, complete: true)
              refusal = latest_marker(code)
              select = race == :full_import ? /\ASELECT "scheduling_appointments"\."external_ref",/ : /\ASELECT "scheduling_resources"\.\*/
              result = travel_to(started_at + 1.minute) { poll_while_writer_commits(race, select) }
              expect(result).to include(changed_codes: listed ? 1 : 0, applied: 0, complete: true)
              expect(cursor.reload.value).to eq(started_at + 1.minute)
              expect(latest_marker(code)).to eq(refusal)
              expect(client).to have_received(:get_reception).once

              result = travel_to(started_at + 15.minutes) { service.perform }
              expect(result).to include(changed_codes: 1, applied: 1, complete: true)
              expect(appointment.status).to eq('no_show')
              expect(client).to have_received(:get_reception).twice
            end
          end
        end
      end

      describe 'poll ownership and durability', :delta_race do
        let!(:cursor) do
          Integrations::Medelement::SyncCursor.create!(
            hook: hook, name: 'receptions_delta', value: 10.minutes.ago.change(usec: 0), last_success_at: 10.minutes.ago, current_interval_seconds: 60
          )
        end
        let(:sweep_cursor) do
          cursor.class.create!(hook: hook, name: configuration.class::FULL_SWEEP_BACKOFF_CURSOR_NAME, current_interval_seconds: 900)
        end
        let(:repair_detail) { no_show_detail('rx-z') }
        let(:candidate) do
          Integrations::Medelement::DeltaMissCandidate.create!(
            hook: hook, reception_code: 'rx-z', kind: 'changed', changed_fields: ['status'], detected_at: 4.minutes.ago,
            change_marker: described_class::ChangeMarker.call(repair_detail, time_zone: configuration.time_zone)
          )
        end

        before do
          allow(Integrations::Medelement::ReceptionsSyncService).to receive(:new).and_call_original
          allow(Integrations::Medelement::Client).to receive(:new).and_return(client)
          hook.update!(settings: hook.settings.merge('sync_patients' => false, 'incremental_receptions_interval_seconds' => 60))
        end

        def delta_job = Integrations::Medelement::ReceptionsDeltaJob
        def lock_key = "MEDELEMENT_RECEPTIONS_DELTA_MUTEX::#{hook.id}"

        def no_show_detail(code, hour: 10)
          detail_payload(code, specialist: 'doctor-2', start_time: "07.10.2026 #{hour}:00", end_time: "07.10.2026 #{hour}:20").merge(
            'COMPANY_CABINET_CODE' => 'cabinet-2', 'VISIT_STATUS_NAME' => 'Не явился', 'ACTIVE' => 1, 'REMOVED' => 0
          )
        end

        def expect_no_show(code)
          expect(account.scheduling_appointments.find_by!(external_ref: "medelement:reception:#{code}").status).to eq('no_show')
          expect(latest_marker(code)).to match(/\A[a-f0-9]{64}\z/)
        end

        def redis_connection
          $alfred.with(&:redis) # rubocop:disable Style/GlobalVars
        end

        def lose_mutex(mode)
          if mode == :del
            expect(Redis::Alfred.delete(lock_key)).to eq(1)
          else
            $alfred.with { |connection| connection.pexpire(lock_key, 1) } # rubocop:disable Style/GlobalVars
          end
        end

        def run_replacement(mode, started_at)
          lose_mutex(mode)
          travel_to(started_at + 1.minute) do
            Timeout.timeout(5) { sleep(0.005) while Redis::Alfred.get(lock_key) }
            expect(Thread.new { delta_job.perform_now(hook.id) }.value).to include(skipped: 2, complete: true)
            expect(cursor.reload.value).to eq(Time.current)
          end
        end

        %i[del pexpire].each do |mode|
          it "fences an old poll after Redis #{mode} while its replacement saves a different code (H8)", :aggregate_failures do
            started_at = Time.current.beginning_of_minute
            travel_to(started_at)
            a = no_show_detail('rx-a')
            b = no_show_detail('rx-b', hour: 11)
            stale = no_show_detail('rx-stale').merge('SPECIALIST_CODE' => 'unmapped')
            allow(client).to receive(:receptions_by_update_date).and_return([a, stale], [b], [])
            allow(client).to receive(:get_reception).with(reception_code: 'rx-a', version: :v2).and_return(a.merge('ENDTIME' => a['STARTTIME']))
            allow(client).to receive(:get_reception).with(reception_code: 'rx-b', version: :v2).and_return(b.merge('ENDTIME' => b['STARTTIME']))
            allow(client).to receive(:get_reception).with(reception_code: 'rx-stale', version: :v2) do
              expect(latest_marker('rx-a')).to start_with('retry:')
              run_replacement(mode, started_at)
              stale
            end

            expect(delta_job.perform_now(hook.id)).to include(complete: false)
            expect(cursor.reload.value).to eq(started_at + 1.minute)
            expect(latest_marker('rx-stale')).to be_nil
            expect(latest_marker('rx-b')).to start_with('retry:')

            allow(client).to receive(:get_reception).with(reception_code: 'rx-a', version: :v2).and_return(a)
            allow(client).to receive(:get_reception).with(reception_code: 'rx-b', version: :v2).and_return(b)
            expect(travel_to(started_at + 15.minutes) { delta_job.perform_now(hook.id) }).to include(changed_codes: 2, applied: 2, complete: true)
            expect_no_show('rx-a')
            expect_no_show('rx-b')
            expect(Integrations::Medelement::DeltaMiss.where(hook: hook)).to be_empty
          ensure
            travel_back
          end
        end

        it 'rejects a changed cursor stamp even when Redis still confirms the lease (H8)' do
          cursor_stamp = cursor.updated_at + 1.second
          allow(client).to receive(:receptions_by_update_date) do
            Thread.new { cursor.class.find(cursor.id).update!(updated_at: cursor_stamp) }.value
            []
          end

          expect(delta_job.perform_now(hook.id)).to include(complete: false)
          expect(cursor.reload.updated_at).to eq(cursor_stamp)
          expect(cursor.last_poll_at).to be_nil
        end

        def pause_final_renewal(redis)
          if redis.is_a?(MockRedis)
            allow(Redis::Alfred).to receive(:expire_if_value).with(lock_key, anything, anything).and_raise(Redis::TimeoutError, 'paused')
          else
            expect(redis.client('pause', 4500, 'WRITE')).to eq('OK')
          end
        end

        it 'keeps the cursor, miss candidate and sweep interval on Redis write timeout (M1)', :aggregate_failures do
          candidate
          sweep_cursor
          original = cursor.attributes
          redis = redis_connection
          audit = Integrations::Medelement::DeltaMissAudit.new(hook: hook)
          allow(audit).to receive(:resolve_candidates!).and_call_original
          allow(Integrations::Medelement::DeltaMissAudit).to receive(:new).with(hook: hook).and_return(audit)
          allow(client).to receive(:receptions_by_update_date) do
            pause_final_renewal(redis)
            []
          end

          expect(delta_job.perform_now(hook.id)).to include(complete: false)
          expect(audit).not_to have_received(:resolve_candidates!)
          expect(cursor.reload.attributes).to eq(original)
          expect(candidate.class.exists?(candidate.id)).to be(true)
          expect(sweep_cursor.reload.current_interval_seconds).to eq(900)
          expect(Integrations::Medelement::DeltaMiss.where(hook: hook)).to be_empty

          redis.client('unpause') unless redis.is_a?(MockRedis)
          Redis::Alfred.delete(lock_key)
          allow(Redis::Alfred).to receive(:expire_if_value).and_call_original
          allow(client).to receive(:receptions_by_update_date).and_return([repair_detail])
          allow(client).to receive(:get_reception).with(reception_code: 'rx-z', version: :v2).and_return(repair_detail)
          expect(delta_job.perform_now(hook.id)).to include(applied: 1, complete: true)
          expect_no_show('rx-z')
          expect(candidate.class.exists?(candidate.id)).to be(false)
          expect(Integrations::Medelement::DeltaMiss.where(hook: hook)).to be_empty
        ensure
          redis.client('unpause') if redis && !redis.is_a?(MockRedis)
        end

        it 'preserves committed observations and cursor when releasing the lease times out (M1)', :aggregate_failures do
          detail = no_show_detail('rx-retry')
          allow(client).to receive(:receptions_by_update_date).and_return([detail])
          allow(client).to receive(:get_reception).and_return(detail.merge('ENDTIME' => detail['STARTTIME']))
          allow(Redis::Alfred).to receive(:delete_if_value).with(lock_key, anything).and_raise(Redis::TimeoutError, 'unlock timeout')

          original_value = cursor.value
          expect(delta_job.perform_now(hook.id)).to include(skipped: 1, complete: true)
          expect(cursor.reload.value).to be > original_value
          expect(latest_marker('rx-retry')).to start_with('retry:')
        ensure
          Redis::Alfred.delete(lock_key)
        end

        def hold_at_audit_boundary(checkpoint, pipe)
          audited = false
          observer = lambda do |*event|
            sql = event.last[:sql]
            audited ||= sql.start_with?('DELETE FROM "medelement_delta_miss_candidates"')
            next unless audited && (checkpoint == :before_commit || sql == 'COMMIT')

            pipe.puts 'ready'
            pipe.flush
            sleep
          end
          ActiveSupport::Notifications.subscribed(observer, 'sql.active_record') { delta_job.perform_now(hook.id) }
        end

        def kill_poll_at(checkpoint)
          ActiveRecord::Base.connection_handler.clear_all_connections!
          IO.pipe do |reader, writer|
            child = fork do
              reader.close
              hold_at_audit_boundary(checkpoint, writer)
            end
            writer.close
            expect(reader.wait_readable(60) && reader.gets&.chomp).to eq('ready')
            yield
            Process.kill('KILL', child)
            _, status = Process.wait2(child)
            child = nil
            expect(status.termsig).to eq(Signal.list.fetch('KILL'))
          ensure
            if child
              Process.kill('KILL', child)
              Process.wait(child)
            end
          end
        end

        %i[before_commit after_commit].each do |checkpoint|
          it "recovers both observations after SIGKILL #{checkpoint} (H9)", :aggregate_failures do
            original_value = cursor.value
            candidate
            sweep_cursor
            outside = no_show_detail('rx-scope').merge('COMPANY_CABINET_CODE' => 'foreign:2')
            retry_detail = no_show_detail('rx-retry', hour: 11)
            allow(client).to receive(:receptions_by_update_date).and_return([outside, retry_detail])
            allow(client).to receive(:get_reception).with(reception_code: 'rx-scope', version: :v2).and_return(outside)
            allow(client).to receive(:get_reception).with(reception_code: 'rx-retry', version: :v2)
                                                    .and_return(retry_detail.merge('ENDTIME' => retry_detail['STARTTIME']))

            kill_poll_at(checkpoint) do
              expect(latest_marker('rx-scope')).to start_with('out_of_scope:')
              expect(latest_marker('rx-retry')).to start_with('retry:')
              expect(candidate.class.exists?(candidate.id)).to eq(checkpoint == :before_commit)
            end
            expect(cursor.reload.value == original_value).to eq(checkpoint == :before_commit)
            expect(cursor.value).to eq(cursor.last_poll_at) if checkpoint == :after_commit
            expect(candidate.class.exists?(candidate.id)).to eq(checkpoint == :before_commit)
            expect(Integrations::Medelement::DeltaMiss.where(hook: hook).count).to eq(checkpoint == :before_commit ? 0 : 1)
            expect(sweep_cursor.reload.current_interval_seconds).to eq(checkpoint == :before_commit ? 900 : 120)

            Redis::Alfred.delete(lock_key)
            seed_existing_receptions!(['rx-scope'])
            allow(client).to receive(:receptions_by_update_date).and_return([])
            allow(client).to receive(:get_reception).with(reception_code: 'rx-retry', version: :v2).and_return(retry_detail)
            expect(travel(15.minutes) { delta_job.perform_now(hook.id) }).to include(changed_codes: 2, applied: 2, complete: true)
            expect_no_show('rx-scope')
            expect_no_show('rx-retry')
          end
        end
      end
    end
  end
end

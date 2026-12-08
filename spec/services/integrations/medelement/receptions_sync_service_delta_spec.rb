require 'rails_helper'

RSpec.describe Integrations::Medelement::ReceptionsSyncService do
  let(:account) { create(:account).tap { |record| record.enable_features!('scheduling') } }
  let(:hook) { create(:integrations_hook, :medelement, account: account) }
  let(:configuration) { Integrations::Medelement::Configuration.new(hook: hook) }
  let(:client) { instance_double(Integrations::Medelement::Client) }
  let(:importer) { instance_double(Integrations::Medelement::AppointmentImporterService) }

  before do
    hook.update!(settings: hook.settings.merge('sync_patients' => false))
    allow(importer).to receive(:external_ref_for).and_return('medelement:reception:reception-1')
    allow(importer).to receive(:upsert!).and_return(true)
    allow(Integrations::Medelement::AppointmentImporterService).to receive(:new).and_return(importer)
    create(:scheduling_resource, account: account, timezone: 'Asia/Almaty',
                                 custom_attributes: {
                                   'medelement_specialist_code' => 'doctor-1',
                                   'medelement_cabinets' => [{ 'company_cabinet_code' => 'cabinet-1' }]
                                 })
  end

  it 'passes the fetched detail through the normal appointment importer without absence reconciliation' do
    detail = {
      'RECEPTION_CODE' => 'reception-1', 'PROFILE_CODE' => 'patient-1',
      'SPECIALIST_CODE' => 'doctor-1', 'COMPANY_CABINET_CODE' => 'cabinet-1',
      'STARTTIME' => '2026-10-07 10:00:00', 'ENDTIME' => '2026-10-07 10:20:00', 'SERVICES' => []
    }
    service = described_class.new(account: account, client: client, configuration: configuration)

    expect(Integrations::Medelement::MissingAppointmentReconciler).not_to receive(:new)
    service.import_reported_reception!(detail)

    expect(importer).to have_received(:upsert!).with(
      hash_including(reception: hash_including('RECEPTION_CODE' => 'reception-1', 'PATIENT_CODE' => 'patient-1'),
                     import_context: hash_including(specialist_code: 'doctor-1'))
    )
  end

  it 'marks the detail as read without the list and gives the importer the cabinet it resolved' do
    detail = {
      'RECEPTION_CODE' => 'reception-1', 'PROFILE_CODE' => 'patient-1', 'SPECIALIST_CODE' => 'doctor-1',
      'STARTTIME' => '2026-10-07 10:00:00', 'ENDTIME' => '2026-10-07 10:20:00', 'SERVICES' => []
    }
    service = described_class.new(account: account, client: client, configuration: configuration)

    service.import_reported_reception!(detail)

    expect(importer).to have_received(:upsert!).with(
      hash_including(reception: hash_including('COMPANY_CABINET_CODE' => 'cabinet-1', '_MEDELEMENT_DETAIL_ONLY' => true))
    )
  end

  describe 'the cabinet of a reception OneLink already has' do
    let(:doctor) { account.scheduling_resources.find_by!("custom_attributes ->> 'medelement_specialist_code' = 'doctor-1'") }
    let(:other_doctor) do
      create(:scheduling_resource, account: account, timezone: 'Asia/Almaty',
                                   custom_attributes: { 'medelement_specialist_code' => 'doctor-2',
                                                        'medelement_cabinets' => [{ 'company_cabinet_code' => 'cabinet-2' },
                                                                                  { 'company_cabinet_code' => 'cabinet-3' }] })
    end
    let(:detail) do
      {
        'RECEPTION_CODE' => 'reception-1', 'PROFILE_CODE' => 'patient-1', 'SPECIALIST_CODE' => 'doctor-1',
        'COMPANY_CABINET_CODE' => 'another-cabinet', 'STARTTIME' => '2026-10-07 10:00:00', 'ENDTIME' => '2026-10-07 10:20:00',
        'SERVICES' => []
      }
    end
    let(:service) { described_class.new(account: account, client: client, configuration: configuration) }

    before { create(:scheduling_appointment, account: account, external_ref: 'medelement:reception:reception-1', resource: doctor) }

    it 'is handed to the importer with no cabinet when the appointment is on the specialist resource' do
      service.import_reported_reception!(detail)

      expect(importer).to have_received(:upsert!).with(
        hash_including(resource: doctor, reception: satisfy { |reception| !reception.key?('COMPANY_CABINET_CODE') })
      )
    end

    it 'is handed to the importer with no cabinet when the appointment is on another resource than the specialist maps to' do
      other_doctor

      service.import_reported_reception!(detail.merge('SPECIALIST_CODE' => 'doctor-2'), entry_cabinet_code: 'cabinet-2')

      expect(importer).to have_received(:upsert!).with(
        hash_including(resource: other_doctor, reception: satisfy { |reception| !reception.key?('COMPANY_CABINET_CODE') })
      )
    end

    it 'is not refused for the cabinets of the other specialist, whichever cabinet is named' do
      other_doctor

      expect do
        service.import_reported_reception!(detail.merge('SPECIALIST_CODE' => 'doctor-2'))
        service.import_reported_reception!(detail.merge('SPECIALIST_CODE' => 'doctor-2', 'COMPANY_CABINET_CODE' => 'cabinet-1'))
      end.not_to raise_error
    end

    it 'is still refused when the specialist is not mapped and captures check-time snapshot' do
      expected_updated_at = account.scheduling_appointments.find_by!(external_ref: 'medelement:reception:reception-1').updated_at

      expect { service.import_reported_reception!(detail.merge('SPECIALIST_CODE' => 'nobody')) }
        .to raise_error(described_class::OutOfScopeReception) do |error|
          expect(error.reason).to eq(:specialist_not_mapped)
          expect(error.allowed_cabinets).to eq('unmapped')
          expect(error.appointment_updated_at).to eq(expected_updated_at)
        end
    end
  end

  it 'uses the existing reconciler only for an explicitly removed reception' do
    appointment = create(:scheduling_appointment, account: account, external_ref: 'medelement:reception:reception-1')
    reconciler = instance_double(Integrations::Medelement::MissingAppointmentReconciler, perform: true)
    allow(Integrations::Medelement::MissingAppointmentReconciler).to receive(:new).and_return(reconciler)
    service = described_class.new(account: account, client: client, configuration: configuration)

    service.import_reported_reception!({ 'RECEPTION_CODE' => 'reception-1', 'REMOVED' => 1 })

    expect(Integrations::Medelement::MissingAppointmentReconciler).to have_received(:new).with(
      appointment: appointment, snapshot_version: appointment.updated_at, provider_removal_confirmed: true
    )
    expect(reconciler).to have_received(:perform).once
    expect(importer).not_to have_received(:upsert!)
  end

  describe '#preview_reported_status' do
    let(:detail) do
      {
        'RECEPTION_CODE' => 'reception-1', 'PROFILE_CODE' => 'patient-1',
        'SPECIALIST_CODE' => 'doctor-1', 'COMPANY_CABINET_CODE' => 'cabinet-1',
        'STARTTIME' => '2026-10-07 10:00:00', 'ENDTIME' => '2026-10-07 10:20:00', 'SERVICES' => [], 'ACTIVE' => 0
      }
    end
    let(:service) { described_class.new(account: account, client: client, configuration: configuration) }

    before { allow(importer).to receive(:provider_status_for).and_return('completed') }

    it 'is absent when OneLink has no appointment for the reception' do
      expect(service.preview_reported_status(detail)).to eq(:absent)
    end

    context 'with an appointment' do
      let!(:appointment) do
        create(:scheduling_appointment, account: account, external_ref: 'medelement:reception:reception-1')
      end

      it 'gives the importer status for the reported reception and imports nothing' do
        expect(service.preview_reported_status(detail)).to eq('completed')

        expect(importer).to have_received(:provider_status_for).with(
          appointment, hash_including('RECEPTION_CODE' => 'reception-1', 'PROFILE_CODE' => 'patient-1'), anything
        )
        expect(importer).not_to have_received(:upsert!)
      end

      it 'says cancelled for a removed reception, as the import does' do
        expect(service.preview_reported_status(detail.merge('REMOVED' => 1))).to eq('cancelled')
      end

      it 'gives the importer the detail as read alone, with the time MedElement gave, and asks for no specialist or cabinet' do
        service.preview_reported_status(detail.except('COMPANY_CABINET_CODE').merge('SPECIALIST_CODE' => 'unknown'))

        expect(importer).to have_received(:provider_status_for).with(
          appointment,
          hash_including('_MEDELEMENT_DETAIL_ONLY' => true, 'SPECIALIST_CODE' => 'unknown'),
          Time.find_zone!('Asia/Almaty').parse('2026-10-07 10:00:00')
        )
      end
    end
  end

  describe '#apply_reported_status!' do
    let(:detail) do
      {
        'RECEPTION_CODE' => 'reception-1', 'PROFILE_CODE' => 'patient-1', 'SPECIALIST_CODE' => 'unknown',
        'STARTTIME' => '2026-10-07 10:00:00', 'ENDTIME' => '2026-10-07 10:20:00', 'SERVICES' => [], 'ACTIVE' => 0
      }
    end
    let(:service) { described_class.new(account: account, client: client, configuration: configuration) }

    before { allow(importer).to receive(:apply_provider_status!).and_return(:applied) }

    it 'is absent when OneLink has no appointment for the reception' do
      expect(service.apply_reported_status!(detail)).to eq(:absent)
      expect(importer).not_to have_received(:apply_provider_status!)
    end

    context 'with an appointment' do
      let!(:appointment) do
        create(:scheduling_appointment, account: account, external_ref: 'medelement:reception:reception-1')
      end

      it 'hands the importer the appointment and the detail, and imports nothing else of it' do
        result = service.apply_reported_status!(detail, only_from: %w[scheduled confirmed])

        expect(result).to eq(:applied)
        expect(importer).to have_received(:apply_provider_status!).with(
          appointment, hash_including('RECEPTION_CODE' => 'reception-1', '_MEDELEMENT_DETAIL_ONLY' => true),
          starts_at: Time.find_zone!('Asia/Almaty').parse('2026-10-07 10:00:00'), only_from: %w[scheduled confirmed]
        )
        expect(importer).not_to have_received(:upsert!)
      end

      it 'asks for no specialist or cabinet: a detail of an unmapped specialist and an unknown cabinet is handed over all the same' do
        service.apply_reported_status!(detail.merge('COMPANY_CABINET_CODE' => 'unknown'))

        expect(importer).to have_received(:apply_provider_status!)
      end

      it 'takes a removed reception through the reconciler of removals instead' do
        reconciler = instance_double(Integrations::Medelement::MissingAppointmentReconciler, perform: true)
        allow(Integrations::Medelement::MissingAppointmentReconciler).to receive(:new).and_return(reconciler)

        service.apply_reported_status!(detail.merge('REMOVED' => 1))

        expect(reconciler).to have_received(:perform).once
        expect(importer).not_to have_received(:apply_provider_status!)
      end
    end
  end

  it 'does not audit a full sweep detail refresh that changed only sync metadata' do
    hook.update!(settings: hook.settings.merge('incremental_receptions_enabled' => true))
    Integrations::Medelement::SyncCursor.create!(
      hook: hook, name: 'receptions_delta', value: 1.minute.ago, last_success_at: Time.current
    )
    appointment = instance_double(
      Scheduling::Appointment,
      previous_changes: {
        'custom_attributes' => [
          {},
          {
            'medelement_detail_synced_at' => Time.current.iso8601,
            'medelement_source_created_at' => Time.current.iso8601,
            'provider_status_audit' => { 'observed_at' => Time.current.iso8601 }
          }
        ],
        'updated_at' => [1.minute.ago, Time.current]
      }
    )
    service = described_class.new(account: account, client: client, configuration: configuration, hook: hook)

    service.send(:audit_change!, appointment, 'RECEPTION_CODE' => 'reception-1')

    expect(Integrations::Medelement::DeltaMissCandidate.where(hook: hook)).to be_empty
  end

  describe 'delta patient prefetch isolation and merged fallback (QA R2 M4)' do
    it 'never fires patient HTTP inside write_guard when a contact goes stale after prefetch (QA R2 M4a)' do
      hook.update!(settings: hook.settings.merge('sync_patients' => true))
      allow(Integrations::Medelement::AppointmentImporterService).to receive(:new).and_call_original
      contact = create(:contact, account: account, name: 'Test Patient',
                                 custom_attributes: {
                                   'medelement_patient_code' => 'patient-1',
                                   'medelement_last_synced_at' => 1.hour.ago.iso8601
                                 })
      detail = {
        'RECEPTION_CODE' => 'rx-m4a', 'PROFILE_CODE' => 'patient-1', 'COMPANY_CODE' => configuration.organization_id,
        'SPECIALIST_CODE' => 'doctor-1', 'COMPANY_CABINET_CODE' => 'cabinet-1',
        'STARTTIME' => '07.10.2026 10:00', 'ENDTIME' => '07.10.2026 10:20', 'ACTIVE' => '1', 'REMOVED' => '0', 'SERVICES' => []
      }
      base_tx = ActiveRecord::Base.connection.open_transactions
      http_tx_depths = []
      guard_calls = 0

      allow(client).to receive(:get_patient).with(patient_code: 'patient-1') do
        http_tx_depths << ActiveRecord::Base.connection.open_transactions
        { 'PROFILE_CODE' => 'patient-1', 'SURNAME' => 'Test', 'NAME' => 'Patient', 'COMPANY_CODE' => configuration.organization_id }
      end
      allow(client).to receive(:search_patients_by_codes).with(patient_codes: ['patient-1']) do
        http_tx_depths << ActiveRecord::Base.connection.open_transactions
        [{ 'PROFILE_CODE' => 'patient-1', 'SURNAME' => 'Test', 'NAME' => 'Patient' }]
      end

      guard = instance_double(Integrations::Medelement::DeltaPollGuard)
      allow(guard).to receive(:synchronize) do |&blk|
        guard_calls += 1
        ActiveRecord::Base.transaction(requires_new: true) do
          stale_attrs = contact.custom_attributes.merge('medelement_last_synced_at' => 48.hours.ago.iso8601)
          contact.update!(custom_attributes: stale_attrs) if guard_calls == 1
          blk.call(hook)
        end
      end

      service = described_class.new(account: account, client: client, configuration: configuration, write_guard: guard)
      service.import_reported_reception!(detail)

      expect(guard_calls).to eq(2)
      expect(http_tx_depths).to all(eq(base_tx))
      expect(http_tx_depths.size).to eq(2)
    end

    it 'resolves surviving merged patient code when deleted code returns blank card, with zero HTTP under lock (QA R2 M4b)' do
      hook.update!(settings: hook.settings.merge('sync_patients' => true))
      allow(Integrations::Medelement::AppointmentImporterService).to receive(:new).and_call_original
      contact = create(:contact, account: account, name: 'Merged Patient',
                                 custom_attributes: {
                                   'medelement_patient_code' => 'dead-1',
                                   'medelement_merged_patient_codes' => %w[dead-1 alive-2],
                                   'medelement_last_synced_at' => 48.hours.ago.iso8601
                                 })
      detail = {
        'RECEPTION_CODE' => 'rx-m4b', 'PROFILE_CODE' => 'dead-1', 'COMPANY_CODE' => configuration.organization_id,
        'SPECIALIST_CODE' => 'doctor-1', 'COMPANY_CABINET_CODE' => 'cabinet-1',
        'STARTTIME' => '07.10.2026 10:00', 'ENDTIME' => '07.10.2026 10:20', 'ACTIVE' => '1', 'REMOVED' => '0', 'SERVICES' => []
      }
      base_tx = ActiveRecord::Base.connection.open_transactions
      http_tx_depths = []

      allow(client).to receive(:get_patient).with(patient_code: 'dead-1') do
        http_tx_depths << ActiveRecord::Base.connection.open_transactions
        {}
      end
      allow(client).to receive(:get_patient).with(patient_code: 'alive-2') do
        http_tx_depths << ActiveRecord::Base.connection.open_transactions
        { 'PROFILE_CODE' => 'alive-2', 'SURNAME' => 'Merged', 'NAME' => 'Patient', 'COMPANY_CODE' => configuration.organization_id }
      end
      allow(client).to receive(:search_patients_by_codes).with(patient_codes: ['alive-2']) do
        http_tx_depths << ActiveRecord::Base.connection.open_transactions
        [{ 'PROFILE_CODE' => 'alive-2', 'SURNAME' => 'Merged', 'NAME' => 'Patient' }]
      end

      guard = instance_double(Integrations::Medelement::DeltaPollGuard)
      allow(guard).to receive(:synchronize) do |&blk|
        ActiveRecord::Base.transaction(requires_new: true) { blk.call(hook) }
      end

      service = described_class.new(account: account, client: client, configuration: configuration, write_guard: guard)
      service.import_reported_reception!(detail)

      expect(http_tx_depths).to all(eq(base_tx))
      expect(contact.reload.custom_attributes['medelement_patient_code']).to eq('alive-2')
      expect(Scheduling::Appointment.find_by!(external_ref: 'medelement:reception:rx-m4b').contact_id).to eq(contact.id)
    end

    it 'preserves merged codes during forced prefetch when a fresh contact turns stale before lock and old card is empty (QA R3 M1)' do
      hook.update!(settings: hook.settings.merge('sync_patients' => true))
      allow(Integrations::Medelement::AppointmentImporterService).to receive(:new).and_call_original
      contact = create(:contact, account: account, custom_attributes: {
                         'medelement_patient_code' => 'dead-stale',
                         'medelement_merged_patient_codes' => %w[dead-stale alive-survivor],
                         'medelement_last_synced_at' => 5.minutes.ago.iso8601
                       })
      detail = {
        'RECEPTION_CODE' => 'rx-r3-m1', 'PROFILE_CODE' => 'dead-stale', 'COMPANY_CODE' => configuration.organization_id,
        'SPECIALIST_CODE' => 'doctor-1', 'COMPANY_CABINET_CODE' => 'cabinet-1',
        'STARTTIME' => '07.10.2026 11:00', 'ENDTIME' => '07.10.2026 11:20', 'ACTIVE' => '1', 'REMOVED' => '0', 'SERVICES' => []
      }
      base_tx = ActiveRecord::Base.connection.open_transactions
      http_tx_depths = []

      allow(client).to receive(:get_patient).with(patient_code: 'dead-stale') do
        http_tx_depths << ActiveRecord::Base.connection.open_transactions
        {}
      end
      allow(client).to receive(:get_patient).with(patient_code: 'alive-survivor') do
        http_tx_depths << ActiveRecord::Base.connection.open_transactions
        { 'PROFILE_CODE' => 'alive-survivor', 'SURNAME' => 'Survivor', 'NAME' => 'Merged', 'COMPANY_CODE' => configuration.organization_id }
      end
      allow(client).to receive(:search_patients_by_codes).with(patient_codes: ['alive-survivor']) do
        http_tx_depths << ActiveRecord::Base.connection.open_transactions
        [{ 'PROFILE_CODE' => 'alive-survivor', 'SURNAME' => 'Survivor', 'NAME' => 'Merged' }]
      end

      guard_calls = 0
      guard = instance_double(Integrations::Medelement::DeltaPollGuard)
      allow(guard).to receive(:synchronize) do |&blk|
        guard_calls += 1
        contact.update!(custom_attributes: contact.custom_attributes.merge('medelement_last_synced_at' => 48.hours.ago.iso8601)) if guard_calls == 1
        ActiveRecord::Base.transaction(requires_new: true) { blk.call(hook) }
      end

      service = described_class.new(account: account, client: client, configuration: configuration, write_guard: guard)
      service.import_reported_reception!(detail)

      expect(guard_calls).to eq(2)
      expect(http_tx_depths).to eq([base_tx, base_tx, base_tx])
      expect(contact.reload.custom_attributes['medelement_patient_code']).to eq('alive-survivor')
      expect(Scheduling::Appointment.find_by!(external_ref: 'medelement:reception:rx-r3-m1').contact_id).to eq(contact.id)
    end
  end

  describe 'full-sweep backoff retry idempotency on PG disconnect (QA R2 M5)' do
    self.use_transactional_tests = false

    it 'reuses the computed 240s interval instead of doubling to 480s when PG disconnects during schedule sync' do
      acc = create(:account).tap { |record| record.enable_features!('scheduling') }
      hk = create(:integrations_hook, :medelement, account: acc)
      hk.update!(settings: hk.settings.merge('incremental_receptions_enabled' => true))
      Integrations::Medelement::SyncCursor.create!(
        hook: hk, name: 'receptions_delta', value: 1.minute.ago, last_poll_at: 1.minute.ago, last_success_at: 1.minute.ago
      )
      backoff = Integrations::Medelement::SyncCursor.create!(
        hook: hk, name: Integrations::Medelement::Configuration::FULL_SWEEP_BACKOFF_CURSOR_NAME, current_interval_seconds: 120
      )

      sync_calls = 0
      cron_service = instance_double(Integrations::Medelement::CronScheduleService)
      allow(Integrations::Medelement::CronScheduleService).to receive(:new).with(hook: hk).and_return(cron_service)
      allow(cron_service).to receive(:sync!) do
        sync_calls += 1
        if sync_calls == 1
          pid = ActiveRecord::Base.connection.select_value('SELECT pg_backend_pid()').to_i
          Thread.new do
            ActiveRecord::Base.connection_pool.with_connection { |c| c.execute("SELECT pg_terminate_backend(#{pid})") }
          end.join
          ActiveRecord::Base.connection.select_value('SELECT 1')
        end
        true
      end

      service = described_class.new(
        account: acc, client: instance_double(Integrations::Medelement::Client),
        configuration: Integrations::Medelement::Configuration.new(hook: hk), hook: hk
      )
      service.send(:audit_full_sweep_result!)

      expect(sync_calls).to eq(2)
      expect(backoff.reload.current_interval_seconds).to eq(240)
    ensure
      ActiveRecord::Base.connection_pool.release_connection
    end
  end

  describe 'full sync vs delta sync contact lock order (QA R5 M1)' do
    self.use_transactional_tests = false

    def sync_race_thread(ready, start_queue, deadlocks)
      Thread.new do
        ready << true
        start_queue.pop
        yield
      rescue ActiveRecord::Deadlocked => e
        deadlocks << e
      rescue Integrations::Medelement::AppointmentSnapshotGuard::StaleSnapshotError
        nil
      ensure
        ActiveRecord::Base.connection_pool.release_connection
      end
    end

    def run_sync_race(acc:, cfg:, hook_rec:, client_double:, detail:)
      deadlocks = []
      3.times do
        ready = Queue.new
        start_queue = Queue.new
        svc = -> { described_class.new(account: acc, client: client_double, configuration: cfg, hook: hook_rec) }
        threads = [
          sync_race_thread(ready, start_queue, deadlocks) { svc.call.perform },
          sync_race_thread(ready, start_queue, deadlocks) { svc.call.import_reported_reception!(detail) }
        ]
        2.times { ready.pop }
        2.times { start_queue << true }
        threads.each(&:join)
      end
      deadlocks
    end

    it 'does not deadlock or duplicate appointments when full sync races with delta sync on the same reception' do
      allow(Integrations::Medelement::AppointmentImporterService).to receive(:new).and_call_original
      acc = create(:account).tap { |record| record.enable_features!('scheduling') }
      hook_rec = create(:integrations_hook, :medelement, account: acc)
      hook_rec.update!(settings: hook_rec.settings.merge('sync_patients' => true, 'incremental_receptions_enabled' => true))
      cfg = Integrations::Medelement::Configuration.new(hook: hook_rec)
      resource = create(:scheduling_resource, account: acc, timezone: 'Asia/Almaty', custom_attributes: {
                          'medelement_specialist_code' => 'doc-m1', 'medelement_organization_id' => cfg.organization_id,
                          'medelement_cabinets' => [{ 'company_cabinet_code' => 'cab-m1' }]
                        })
      contact = create(:contact, account: acc, phone_number: '+77019998877', custom_attributes: { 'medelement_patient_code' => 'pat-m1' })
      create(:scheduling_appointment, account: acc, resource: resource, contact: contact, source: 'medelement',
                                      external_ref: 'medelement:reception:rx-m1', starts_at: Time.zone.parse('2026-10-07 10:00:00'),
                                      ends_at: Time.zone.parse('2026-10-07 10:20:00'),
                                      custom_attributes: { 'medelement_reception_code' => 'rx-m1', 'medelement_locally_authored' => true })

      detail = {
        'RECEPTION_CODE' => 'rx-m1', 'PROFILE_CODE' => 'pat-m1', 'COMPANY_CODE' => cfg.organization_id, 'SPECIALIST_CODE' => 'doc-m1',
        'COMPANY_CABINET_CODE' => 'cab-m1', 'STARTTIME' => '07.10.2026 10:00', 'ENDTIME' => '07.10.2026 10:20', 'SERVICES' => []
      }
      patient = { 'PROFILE_CODE' => 'pat-m1', 'FIRST_NAME' => 'Ivan', 'LAST_NAME' => 'Petrov', 'PHONE_MOBILE' => '+77019998877' }
      http_tx_depths = []
      mutex = Mutex.new
      client_double = instance_double(Integrations::Medelement::Client)
      allow(client_double).to receive(:get_receptions).and_return([detail.merge('PATIENT_CODE' => 'pat-m1')])
      allow(client_double).to receive(:get_reception).with(reception_code: 'rx-m1', version: :v2).and_return(detail)
      allow(client_double).to receive(:get_patient).with(patient_code: 'pat-m1') do
        mutex.synchronize { http_tx_depths << ActiveRecord::Base.connection.open_transactions }
        patient
      end
      allow(client_double).to receive(:search_patients_by_codes).and_return([patient])

      expect(run_sync_race(acc: acc, cfg: cfg, hook_rec: hook_rec, client_double: client_double, detail: detail)).to be_empty
      expect(http_tx_depths).to all(eq(0))
      expect(acc.scheduling_appointments.where(external_ref: 'medelement:reception:rx-m1').count).to eq(1)
    end
  end
end

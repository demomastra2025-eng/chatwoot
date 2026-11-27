require 'rails_helper'

RSpec.describe Integrations::Medelement::ContactResolverService do
  let(:account) do
    create(:account, limits: { non_web_inboxes: ChatwootApp.max_limit }).tap { |acc| acc.enable_features!('scheduling') }
  end
  let(:admin) { create(:user, account: account, role: :administrator) }
  let(:hook) do
    settings = attributes_for(:integrations_hook, :medelement)[:settings].merge(
      'organization_id' => 'company-1',
      'write_enabled' => true
    )
    create(:integrations_hook, :medelement, account: account, settings: settings)
  end
  let(:client) { instance_double(Integrations::Medelement::Client) }
  let(:whatsapp_inbox) do
    stub_request(:post, 'https://waba.360dialog.io/v1/configs/webhook')
    create(
      :channel_whatsapp,
      account: account,
      sync_templates: false,
      validate_provider_config: false,
      message_templates: [
        {
          'name' => 'appointment_confirmation',
          'language' => 'ru',
          'status' => 'APPROVED',
          'components' => [{ 'type' => 'BODY', 'text' => 'Confidential medical appointment reminder' }]
        }
      ]
    ).inbox
  end

  let(:sync_run) { Integrations::Medelement::SyncRun.create!(account: account, hook: hook, trigger: 'manual', status: 'partial') }
  let!(:stranger_b) do
    create(:contact, account: account, name: 'Stranger B', phone_number: old_phone, identifier: '900101300111',
                     custom_attributes: { 'medelement_patient_code' => 'stranger-b', 'iin' => '900101300111' })
  end
  let!(:contact_c) do
    create(:contact, account: account, name: 'Contact C', phone_number: new_owned_phone, identifier: '920202300222',
                     custom_attributes: { shared::CARD_KEY => true, 'iin' => '920202300222' })
  end
  let!(:patient_a) do
    create(:contact, account: account, name: 'Patient A', phone_number: nil, identifier: '950505300333',
                     custom_attributes: {
                       'medelement_patient_code' => 'patient-a',
                       'iin' => '950505300333',
                       'medelement_iin' => '950505300333',
                       shared::CARD_KEY => true,
                       shared::MEDELEMENT_PHONE_KEY => old_phone,
                       'secondary_phones' => [old_phone],
                       shared::SHARED_OWNER_KEY => stranger_b.id,
                       shared::SHARED_PHONE_KEY => old_phone,
                       shared::SHARED_VIA_KEY => shared::VIA_OWNER_PRIMARY,
                       'phone_conflict_comment' => "Phone #{old_phone} already belongs to MedElement patient contact ##{stranger_b.id}",
                       'medelement_last_synced_at' => 1.hour.ago.iso8601
                     })
  end
  let!(:conflict) do
    Integrations::Medelement::ConflictTracker.new(sync_run: sync_run).record!(
      phase: 'contacts',
      entity_type: 'contact',
      conflict_type: 'phone_owned_by_another_contact',
      entity_key: 'patient-a',
      details: {
        contact_id: patient_a.id,
        conflicting_contact_id: stranger_b.id,
        reason: 'phone_owned_by_another_contact',
        provider_phone_last4: '0538'
      }
    )
  end
  let!(:appointment) do
    create(:scheduling_appointment, account: account, contact: stranger_b, patient_contact: patient_a,
                                    conversation: nil, source: 'medelement',
                                    external_ref: 'medelement:reception:rec-985',
                                    custom_attributes: { 'medelement_patient_code' => 'patient-a' })
  end

  before do
    create_whatsapp_chat(stranger_b, old_phone)
    create_whatsapp_chat(contact_c, new_owned_phone)
  end

  def shared = Contacts::SharedPhone
  def old_phone = '+77010000538'
  def new_owned_phone = '+77010006494'
  def new_free_phone = '+77010009999'

  def stranger_b_chat
    whatsapp_inbox.conversations.find_by!(contact: stranger_b)
  end

  def contact_c_chat
    whatsapp_inbox.conversations.find_by!(contact: contact_c)
  end

  def create_whatsapp_chat(contact, phone)
    ci = create(:contact_inbox, contact: contact, inbox: whatsapp_inbox, source_id: phone.delete('+'))
    create(:conversation, account: account, inbox: whatsapp_inbox, contact: contact, contact_inbox: ci)
  end

  def medelement_patient_payload(phone:)
    {
      'PROFILE_CODE' => 'patient-a',
      'COMPANY_CODE' => 'company-1',
      'FULLNAME' => 'Patient A',
      'NAME' => 'Patient A',
      'IIN' => '950505300333',
      'BIRTHDAY' => '05.05.1995',
      'GENDER' => '2',
      'PATIENT_PHONE_2_STR' => phone
    }
  end

  def stub_provider_patient(phone:)
    payload = medelement_patient_payload(phone: phone)
    allow(client).to receive(:get_patient).with(patient_code: 'patient-a').and_return(payload)
    allow(client).to receive(:search_patients_by_codes).with(patient_codes: ['patient-a']).and_return([payload])
    payload
  end

  def stub_fresh_appointment_verifier!
    fresh_result = Integrations::Medelement::AppointmentFreshnessVerifier::Result.new(
      status: 'fresh', reason: nil, checked_at: Time.current, command_id: nil, command_status: nil
    )
    allow(Integrations::Medelement::AppointmentFreshnessVerifier).to receive(:new)
      .and_return(instance_double(Integrations::Medelement::AppointmentFreshnessVerifier, perform: fresh_result))
  end

  def create_chatless_reminder(appt = appointment)
    stub_fresh_appointment_verifier!
    Reminder.create!(
      account: account, creator: admin, owner: admin, remindable: appt,
      conversation: nil, target_conversation: nil, target_inbox: whatsapp_inbox, target_contact: appt.contact,
      action_type: 'send_message', content_kind: 'channel_template', text_mode: 'static',
      timing_mode: 'absolute', repeat_mode: 'once', status: 'processing', timezone: 'UTC',
      scheduled_at: 1.minute.ago, body: nil, template_params: { 'name' => 'appointment_confirmation', 'language' => 'ru' }
    )
  end

  describe 'medical PII safety guard before resolution' do
    it 'fails closed (UNROUTABLE) instead of leaking a chatless appointment reminder to Stranger B' do
      route = Reminders::PatientSubjectGuard.notification_route(appointment, inbox: whatsapp_inbox)

      expect(route).to be_unroutable
      expect(route.contact).to be_nil
    end
  end

  describe 'case (a): MedElement phone updated to Contact C phone (...6494)' do
    it 'force-refreshes past 24h freshness window, switches shared_phone_owner to Contact C, resolves conflict, and routes strictly to Contact C',
       :aggregate_failures do
      stub_provider_patient(phone: new_owned_phone)
      resolver = described_class.new(account: account, client: client, organization_id: 'company-1')

      # Default sync respects the 24h freshness window.
      resolver.sync_patient!('patient-a', preferred_contact: patient_a)
      expect(client).not_to have_received(:get_patient)

      # Force-refresh bypasses 24h cache and applies the updated phone.
      resolved = resolver.sync_patient!('patient-a', preferred_contact: patient_a, force_refresh: true)

      expect(resolved.id).to eq(patient_a.id)
      expect(Contact.exists?(stranger_b.id)).to be(true)
      expect(stranger_b.reload).to have_attributes(phone_number: old_phone, name: 'Stranger B')
      expect(contact_c.reload).to have_attributes(phone_number: new_owned_phone, name: 'Contact C')

      expect(patient_a.reload.phone_number).to be_nil
      expect(patient_a.custom_attributes).to include(
        shared::MEDELEMENT_PHONE_KEY => new_owned_phone,
        shared::SHARED_OWNER_KEY => contact_c.id,
        shared::SHARED_PHONE_KEY => new_owned_phone,
        'secondary_phones' => [new_owned_phone]
      )
      expect(patient_a.custom_attributes).not_to have_key('phone_conflict_comment')
      expect(conflict.reload).to be_resolved

      route = Reminders::PatientSubjectGuard.notification_route(appointment.reload, inbox: whatsapp_inbox)
      expect(route).to have_attributes(contact: contact_c, conversation: contact_c_chat, kind: :holder)
    end

    it 'resolves phone_owned_by_another_contact via ContactFieldResolutionService#refresh_from_medelement! without merging',
       :aggregate_failures do
      stub_provider_patient(phone: new_owned_phone)
      service = Integrations::Medelement::ContactFieldResolutionService.new(conflict: conflict, user: admin, client: client)

      service.refresh_from_medelement!

      expect(stranger_b.reload.phone_number).to eq(old_phone)
      expect(contact_c.reload.phone_number).to eq(new_owned_phone)
      expect(patient_a.reload.custom_attributes).to include(
        shared::MEDELEMENT_PHONE_KEY => new_owned_phone,
        shared::SHARED_OWNER_KEY => contact_c.id,
        shared::SHARED_PHONE_KEY => new_owned_phone,
        'secondary_phones' => [new_owned_phone]
      )
      expect(conflict.reload).to have_attributes(status: 'resolved', resolved_by: admin)

      route = Reminders::PatientSubjectGuard.notification_route(appointment.reload, inbox: whatsapp_inbox)
      expect(route).to have_attributes(contact: contact_c, conversation: contact_c_chat, kind: :holder)
    end

    it 'rebinds shared_phone_owner safely via ContactFieldResolutionService#perform when Contact C is a plain WhatsApp contact',
       :aggregate_failures do
      stub_provider_patient(phone: new_owned_phone)
      service = Integrations::Medelement::ContactFieldResolutionService.new(conflict: conflict, user: admin, client: client)

      service.perform(field_directions: { phone: 'medelement_to_onelink' })

      expect(Contact.exists?(stranger_b.id)).to be(true)
      expect(stranger_b.reload.phone_number).to eq(old_phone)
      expect(contact_c.reload.phone_number).to eq(new_owned_phone)
      expect(patient_a.reload.phone_number).to be_nil
      expect(patient_a.custom_attributes).to include(
        shared::MEDELEMENT_PHONE_KEY => new_owned_phone,
        shared::SHARED_OWNER_KEY => contact_c.id,
        shared::SHARED_PHONE_KEY => new_owned_phone,
        'secondary_phones' => [new_owned_phone]
      )
      expect(patient_a.custom_attributes).not_to have_key('phone_conflict_comment')
      expect(conflict.reload).to have_attributes(status: 'resolved', resolved_by: admin)

      route = Reminders::PatientSubjectGuard.notification_route(appointment.reload, inbox: whatsapp_inbox)
      expect(route).to have_attributes(contact: contact_c, conversation: contact_c_chat, kind: :holder)
    end

    it 'rejects sync_fields(phone) with FieldAlreadyUsedError when Contact C is another MedElement patient and keeps route unroutable',
       :aggregate_failures do
      contact_c.update!(custom_attributes: contact_c.custom_attributes.merge('medelement_patient_code' => 'stranger-c'))
      stub_provider_patient(phone: new_owned_phone)
      service = Integrations::Medelement::ContactFieldResolutionService.new(conflict: conflict, user: admin, client: client)

      expect do
        service.perform(field_directions: { phone: 'medelement_to_onelink' })
      end.to raise_error(Integrations::Medelement::ContactFieldResolutionService::FieldAlreadyUsedError) { |error|
        expect(error).to have_attributes(field: 'phone', contact_id: contact_c.id)
      }

      expect(conflict.reload).to be_open
      expect(conflict.details['conflicting_contact_id']).to eq(contact_c.id)
      expect(patient_a.reload.custom_attributes['phone_conflict_comment']).to be_present
      expect(Reminders::PatientSubjectGuard.notification_route(appointment.reload, inbox: whatsapp_inbox)).to be_unroutable
      reminder = create_chatless_reminder(appointment.reload)
      expect do
        Reminders::ExecuteService.new(reminder: reminder).perform
      end.to raise_error(Reminders::UndeliverableTargetError).and not_change(Message, :count)
    end
  end

  describe 'case (b): MedElement phone updated to a brand-new unowned phone' do
    it 'sets primary phone_number cleanly, clears shared_phone_owner, resolves conflict, and routes to Patient A via force-refresh',
       :aggregate_failures do
      stub_provider_patient(phone: new_free_phone)
      resolver = described_class.new(account: account, client: client, organization_id: 'company-1')

      resolver.sync_patient!('patient-a', preferred_contact: patient_a, force_refresh: true)

      expect(stranger_b.reload.phone_number).to eq(old_phone)
      expect(patient_a.reload.phone_number).to eq(new_free_phone)
      expect(patient_a.custom_attributes).to include(shared::MEDELEMENT_PHONE_KEY => new_free_phone)
      expect(patient_a.custom_attributes).not_to include(shared::SHARED_OWNER_KEY, shared::SHARED_PHONE_KEY, 'phone_conflict_comment')
      expect(patient_a.custom_attributes['secondary_phones']).not_to include(old_phone)
      expect(conflict.reload).to be_resolved

      route = Reminders::PatientSubjectGuard.notification_route(appointment.reload, inbox: whatsapp_inbox)
      expect(route).to have_attributes(contact: patient_a, conversation: nil, kind: :own)
    end

    it 'sets primary phone_number cleanly and clears shared_phone_owner via ContactFieldResolutionService#perform',
       :aggregate_failures do
      stub_provider_patient(phone: new_free_phone)
      service = Integrations::Medelement::ContactFieldResolutionService.new(conflict: conflict, user: admin, client: client)

      service.perform(field_directions: { phone: 'medelement_to_onelink' })

      expect(stranger_b.reload.phone_number).to eq(old_phone)
      expect(patient_a.reload.phone_number).to eq(new_free_phone)
      expect(patient_a.custom_attributes).to include(shared::MEDELEMENT_PHONE_KEY => new_free_phone)
      expect(patient_a.custom_attributes).not_to include(shared::SHARED_OWNER_KEY, shared::SHARED_PHONE_KEY, 'phone_conflict_comment')
      expect(patient_a.custom_attributes['secondary_phones']).not_to include(old_phone)
      expect(conflict.reload).to have_attributes(status: 'resolved', resolved_by: admin)

      route = Reminders::PatientSubjectGuard.notification_route(appointment.reload, inbox: whatsapp_inbox)
      expect(route).to have_attributes(contact: patient_a, conversation: nil, kind: :own)
    end
  end

  describe 'case (c): MedElement still returns the old phone (...0538)' do
    it 'does not corrupt contacts and keeps the conflict open and route unroutable', :aggregate_failures do
      stub_provider_patient(phone: old_phone)
      service = Integrations::Medelement::ContactFieldResolutionService.new(conflict: conflict, user: admin, client: client)

      service.refresh_from_medelement!

      expect(stranger_b.reload.phone_number).to eq(old_phone)
      expect(patient_a.reload.phone_number).to be_nil
      expect(patient_a.custom_attributes).to include(shared::SHARED_OWNER_KEY => stranger_b.id, shared::SHARED_PHONE_KEY => old_phone)
      expect(conflict.reload).to be_open
      expect(Reminders::PatientSubjectGuard.notification_route(appointment.reload, inbox: whatsapp_inbox)).to be_unroutable

      expect do
        service.perform(field_directions: { phone: 'medelement_to_onelink' })
      end.to raise_error(Integrations::Medelement::ContactFieldResolutionService::FieldAlreadyUsedError) { |error|
        expect(error).to have_attributes(field: 'phone', contact_id: stranger_b.id)
      }
      expect(conflict.reload).to be_open
    end
  end

  describe 'case (d): legitimate parent-child shared-phone reminders' do
    it 'routes chatless reminders to parent when there is no open phone conflict or when clinic confirmed keep_separate',
       :aggregate_failures do
      child = create(:contact, account: account, name: 'Child', phone_number: nil, custom_attributes: {
                       'medelement_patient_code' => 'child-1',
                       shared::CARD_KEY => true,
                       shared::MEDELEMENT_PHONE_KEY => new_owned_phone,
                       'secondary_phones' => [new_owned_phone],
                       shared::SHARED_OWNER_KEY => contact_c.id,
                       shared::SHARED_PHONE_KEY => new_owned_phone,
                       shared::SHARED_VIA_KEY => shared::VIA_OWNER_PRIMARY
                     })
      child_appointment = create(:scheduling_appointment, account: account, contact: contact_c, patient_contact: child,
                                                          conversation: nil, source: 'medelement')

      expect(Reminders::PatientSubjectGuard.notification_route(child_appointment, inbox: whatsapp_inbox))
        .to have_attributes(contact: contact_c, conversation: contact_c_chat, kind: :holder)

      # Even when both parent and child are MedElement patients, once clinic confirms keep_separate (ignored), reminders route normally.
      Integrations::Medelement::ContactResolutionService.new(conflict: conflict, user: admin).keep_separate!(note: 'Confirmed parent and child')

      expect(conflict.reload).to be_ignored
      expect(Reminders::PatientSubjectGuard.notification_route(appointment.reload, inbox: whatsapp_inbox))
        .to have_attributes(contact: stranger_b, conversation: stranger_b_chat, kind: :holder)
    end
  end

  describe 'case (e): ReceptionsSyncService refreshes conflicted patients on unchanged receptions within rate limits' do
    let!(:resource) do
      create(:scheduling_resource, account: account, custom_attributes: {
               'medelement_specialist_code' => 'spec-1',
               'medelement_cabinets' => [{ 'company_cabinet_code' => 'cab-1', 'cabinet_name' => 'Cab 1' }]
             })
    end

    def configuration
      Integrations::Medelement::Configuration.new(hook: hook)
    end

    def build_reception_row
      {
        'RECEPTION_CODE' => 'rec-985',
        'PATIENT_CODE' => 'patient-a',
        'STARTTIME' => 2.hours.from_now.in_time_zone(configuration.time_zone).strftime('%Y-%m-%d %H:%M:%S'),
        'ENDTIME' => 3.hours.from_now.in_time_zone(configuration.time_zone).strftime('%Y-%m-%d %H:%M:%S'),
        'ACTIVE' => 1,
        'REMOVED' => 0,
        'CAME' => 0,
        'STATUS' => 1,
        'COMPANY_CABINET_CODE' => 'cab-1'
      }
    end

    def seed_fresh_appointment_fingerprint!(appt, row)
      fields = Integrations::Medelement::ReceptionsSyncService::LIST_FINGERPRINT_FIELDS
      fingerprint = Digest::SHA256.hexdigest(row.merge('specialistCode' => 'spec-1').slice(*fields).transform_values(&:to_s).sort.to_h.to_json)
      appt.update!(
        resource: resource,
        starts_at: ActiveSupport::TimeZone[configuration.time_zone].parse(row['STARTTIME']),
        ends_at: ActiveSupport::TimeZone[configuration.time_zone].parse(row['ENDTIME']),
        custom_attributes: appt.custom_attributes.merge(
          Integrations::Medelement::ReceptionsSyncService::LIST_FINGERPRINT_KEY => fingerprint,
          Integrations::Medelement::ReceptionsSyncService::DETAIL_SYNCED_AT_KEY => Time.current.iso8601
        )
      )
    end

    it 'refreshes a conflicted patient whose reception detail is fresh and skips normal fresh patients', :aggregate_failures do
      normal_patient = create(:contact, account: account, name: 'Normal', phone_number: '+77010008888',
                                        custom_attributes: {
                                          'medelement_patient_code' => 'patient-normal',
                                          'medelement_last_synced_at' => 1.hour.ago.iso8601
                                        })
      row = build_reception_row
      normal_row = row.merge('RECEPTION_CODE' => 'rec-normal', 'PATIENT_CODE' => 'patient-normal')
      normal_appt = create(:scheduling_appointment, account: account, contact: normal_patient, patient_contact: normal_patient,
                                                    source: 'medelement', external_ref: 'medelement:reception:rec-normal',
                                                    custom_attributes: { 'medelement_patient_code' => 'patient-normal' })
      seed_fresh_appointment_fingerprint!(appointment, row)
      seed_fresh_appointment_fingerprint!(normal_appt, normal_row)

      allow(client).to receive(:get_receptions).and_return([row, normal_row])
      allow(client).to receive(:get_reception)
      stub_provider_patient(phone: new_owned_phone)

      Integrations::Medelement::ReceptionsSyncService.new(
        account: account, client: client, configuration: configuration, hook: hook, sync_run: sync_run
      ).perform

      expect(client).not_to have_received(:get_reception)
      expect(client).to have_received(:get_patient).with(patient_code: 'patient-a').once
      expect(client).not_to have_received(:get_patient).with(patient_code: 'patient-normal')
      expect(patient_a.reload.custom_attributes).to include(
        shared::MEDELEMENT_PHONE_KEY => new_owned_phone,
        shared::SHARED_OWNER_KEY => contact_c.id,
        shared::SHARED_PHONE_KEY => new_owned_phone
      )
      expect(conflict.reload).to be_resolved
      expect(Reminders::PatientSubjectGuard.notification_route(appointment.reload, inbox: whatsapp_inbox))
        .to have_attributes(contact: contact_c, conversation: contact_c_chat, kind: :holder)
    end

    it 'respects the cooldown window and does not hammer MedElement for recently synced conflicted patients' do
      patient_a.update!(custom_attributes: patient_a.custom_attributes.merge('medelement_last_synced_at' => 5.minutes.ago.iso8601))
      row = build_reception_row
      seed_fresh_appointment_fingerprint!(appointment, row)
      allow(client).to receive(:get_receptions).and_return([row])
      allow(client).to receive(:get_patient)

      Integrations::Medelement::ReceptionsSyncService.new(
        account: account, client: client, configuration: configuration, hook: hook, sync_run: sync_run
      ).perform

      expect(client).to have_received(:get_receptions)
      expect(client).not_to have_received(:get_patient)
    end

    it 'does not crash on malformed medelement_last_synced_at and refreshes the conflicted patient cleanly', :aggregate_failures do
      patient_a.update!(custom_attributes: patient_a.custom_attributes.merge('medelement_last_synced_at' => 'not-a-timestamp'))
      row = build_reception_row
      seed_fresh_appointment_fingerprint!(appointment, row)
      allow(client).to receive(:get_receptions).and_return([row])
      allow(client).to receive(:get_reception)
      stub_provider_patient(phone: new_owned_phone)

      resolver = described_class.new(account: account, client: client, organization_id: 'company-1')
      expect(resolver.fresh_contact?(patient_a)).to be(false)

      Integrations::Medelement::ReceptionsSyncService.new(
        account: account, client: client, configuration: configuration, hook: hook, sync_run: sync_run
      ).perform

      expect(client).to have_received(:get_patient).with(patient_code: 'patient-a').once
      expect(conflict.reload).to be_resolved
    end

    context 'when keep_separate (ignored) approval encounters ConflictTracker or legacy rows (P0-R2-1)' do
      def run_receptions_sync_with_tracker(phone:)
        next_sync_run = Integrations::Medelement::SyncRun.create!(account: account, hook: hook, trigger: 'manual', status: 'running')
        row = build_reception_row
        seed_fresh_appointment_fingerprint!(appointment, row)
        allow(client).to receive(:get_receptions).and_return([row])
        allow(client).to receive(:get_reception)
        stub_provider_patient(phone: phone)

        Integrations::Medelement::ReceptionsSyncService.new(
          account: account,
          client: client,
          configuration: configuration,
          hook: hook,
          sync_run: next_sync_run,
          conflict_tracker: Integrations::Medelement::ConflictTracker.new(sync_run: next_sync_run)
        ).perform
      end

      def expect_reopened_and_blocked_for_stranger_c!
        expect_reopened_for_stranger_c!
        expect_blocked_from_delivery!
      end

      def expect_reopened_for_stranger_c!
        expect(conflict.reload).to have_attributes(
          status: 'open', resolved_at: nil, resolved_by: nil, resolution_note: nil
        )
        expect(conflict.details['conflicting_contact_id']).to eq(contact_c.id)
      end

      def expect_blocked_from_delivery!
        expect(Reminders::PatientSubjectGuard.notification_route(appointment.reload, inbox: whatsapp_inbox)).to be_unroutable
        reminder = create_chatless_reminder(appointment.reload)
        expect do
          Reminders::ExecuteService.new(reminder: reminder).perform
        end.to raise_error(Reminders::UndeliverableTargetError).and not_change(Message, :count)
      end

      it 'reopens keep_separate conflict via ConflictTracker when phone changes from Parent B to Stranger C and blocks ExecuteService',
         :aggregate_failures do
        contact_c.update!(custom_attributes: contact_c.custom_attributes.merge('medelement_patient_code' => 'stranger-c'))
        conflict.ignore!(user: admin, note: 'Confirmed parent and child')

        run_receptions_sync_with_tracker(phone: new_owned_phone)

        expect_reopened_and_blocked_for_stranger_c!
      end

      it 'reopens a legacy ignored row missing conflicting_contact_id via ConflictTracker when phone changes to Stranger C',
         :aggregate_failures do
        contact_c.update!(custom_attributes: contact_c.custom_attributes.merge('medelement_patient_code' => 'stranger-c'))
        conflict.ignore!(user: admin, note: 'Legacy keep_separate')
        conflict.update!(details: { 'contact_id' => patient_a.id, 'provider_phone_last4' => '0538' })

        run_receptions_sync_with_tracker(phone: new_owned_phone)

        expect_reopened_and_blocked_for_stranger_c!
      end

      it 'reopens a legacy ignored row missing conflicting_contact_id without ConflictTracker when phone changes to Stranger C',
         :aggregate_failures do
        contact_c.update!(custom_attributes: contact_c.custom_attributes.merge('medelement_patient_code' => 'stranger-c'))
        conflict.ignore!(user: admin, note: 'Legacy keep_separate')
        conflict.update!(details: { 'contact_id' => patient_a.id, 'provider_phone_last4' => '0538' })
        stub_provider_patient(phone: new_owned_phone)

        described_class.new(account: account, client: client, organization_id: 'company-1', hook: hook)
                       .sync_patient!('patient-a', preferred_contact: patient_a, force_refresh: true)

        expect_reopened_and_blocked_for_stranger_c!
      end

      it 'keeps keep_separate ignored and continues routing to Parent B when phone is unchanged during ConflictTracker sync',
         :aggregate_failures do
        conflict.ignore!(user: admin, note: 'Confirmed parent and child')

        run_receptions_sync_with_tracker(phone: old_phone)

        expect(conflict.reload).to have_attributes(
          status: 'ignored', resolved_by: admin, resolution_note: 'Confirmed parent and child'
        )
        expect(conflict.details['conflicting_contact_id']).to eq(stranger_b.id)
        expect(Reminders::PatientSubjectGuard.notification_route(appointment.reload, inbox: whatsapp_inbox))
          .to have_attributes(contact: stranger_b, conversation: stranger_b_chat, kind: :holder)
      end
    end
  end

  describe 'remediation guards (P0-1, P0-2, P0-4): medical PII leak bypasses stay blocked end-to-end' do
    it 'refuses non-phone sync_fields on phone_owned_by_another_contact and sends zero messages via ExecuteService',
       :aggregate_failures do
      stub_provider_patient(phone: old_phone)
      service = Integrations::Medelement::ContactFieldResolutionService.new(conflict: conflict, user: admin, client: client)

      expect do
        service.perform(field_directions: { first_name: 'medelement_to_onelink' })
      end.to raise_error(Integrations::Medelement::ContactFieldResolutionService::ResolutionError, /Phone direction is required/)

      expect(conflict.reload).to be_open
      expect(patient_a.reload.custom_attributes['phone_conflict_comment']).to include("contact ##{stranger_b.id}")
      expect(Reminders::PatientSubjectGuard.notification_route(appointment.reload, inbox: whatsapp_inbox)).to be_unroutable
      reminder = create_chatless_reminder(appointment.reload)
      expect do
        Reminders::ExecuteService.new(reminder: reminder).perform
      end.to raise_error(Reminders::UndeliverableTargetError).and not_change(Message, :count)
    end

    it 'blocks delivery via PatientSubjectGuard when phone_conflict_comment is active even with zero open conflicts unless ignored',
       :aggregate_failures do
      conflict.update!(status: 'resolved', resolved_at: Time.current)

      expect(Reminders::PatientSubjectGuard.notification_route(appointment.reload, inbox: whatsapp_inbox)).to be_unroutable
      reminder = create_chatless_reminder(appointment.reload)
      expect do
        Reminders::ExecuteService.new(reminder: reminder).perform
      end.to raise_error(Reminders::UndeliverableTargetError).and not_change(Message, :count)

      conflict.update!(status: 'ignored', resolved_by: admin, resolution_note: 'Confirmed parent and child')
      expect(Reminders::PatientSubjectGuard.notification_route(appointment.reload, inbox: whatsapp_inbox))
        .to have_attributes(contact: stranger_b, conversation: stranger_b_chat, kind: :holder)
    end

    it 'creates an open phone_owned_by_another_contact conflict when refresh_from_medelement! transitions from phone_mismatch',
       :aggregate_failures do
      conflict.destroy!
      contact_c.update!(custom_attributes: contact_c.custom_attributes.merge('medelement_patient_code' => 'stranger-c'))
      mismatch = Integrations::Medelement::ConflictTracker.new(sync_run: sync_run).record!(
        phase: 'contacts',
        entity_type: 'contact',
        conflict_type: 'phone_mismatch',
        entity_key: 'patient-a',
        details: { contact_id: patient_a.id, reason: 'phone_mismatch', provider_phone_last4: '0538' }
      )
      stub_provider_patient(phone: new_owned_phone)
      service = Integrations::Medelement::ContactFieldResolutionService.new(conflict: mismatch, user: admin, client: client)

      service.refresh_from_medelement!

      expect(mismatch.reload).to be_resolved
      open_owner_conflict = Integrations::Medelement::SyncConflict.find_by(
        account_id: account.id,
        hook_id: hook.id,
        status: 'open',
        conflict_type: 'phone_owned_by_another_contact'
      )
      expect(open_owner_conflict).to be_present
      expect(open_owner_conflict.details).to include('contact_id' => patient_a.id, 'conflicting_contact_id' => contact_c.id)
      expect(Reminders::PatientSubjectGuard.notification_route(appointment.reload, inbox: whatsapp_inbox)).to be_unroutable
      reminder = create_chatless_reminder(appointment.reload)
      expect do
        Reminders::ExecuteService.new(reminder: reminder).perform
      end.to raise_error(Reminders::UndeliverableTargetError).and not_change(Message, :count)
    end

    it 'fails closed when conflict.details omits conflicting_contact_id in both PatientSubjectGuard and sync_fields',
       :aggregate_failures do
      conflict.update!(details: { 'contact_id' => patient_a.id })
      stub_provider_patient(phone: old_phone)

      expect(Reminders::PatientSubjectGuard.notification_route(appointment.reload, inbox: whatsapp_inbox)).to be_unroutable
      reminder = create_chatless_reminder(appointment.reload)
      expect do
        Reminders::ExecuteService.new(reminder: reminder).perform
      end.to raise_error(Reminders::UndeliverableTargetError).and not_change(Message, :count)

      service = Integrations::Medelement::ContactFieldResolutionService.new(conflict: conflict, user: admin, client: client)
      expect do
        service.perform(field_directions: { phone: 'medelement_to_onelink' })
      end.to raise_error(Integrations::Medelement::ContactFieldResolutionService::FieldAlreadyUsedError) { |error|
        expect(error).to have_attributes(field: 'phone', contact_id: stranger_b.id)
      }
      expect(conflict.reload).to be_open

      # Also fail closed when phone_conflict_comment is absent and only shared_owner matches holder.
      patient_a.update!(custom_attributes: patient_a.custom_attributes.except('phone_conflict_comment'))
      conflict.update!(details: { 'contact_id' => patient_a.id })
      expect(Reminders::PatientSubjectGuard.notification_route(appointment.reload, inbox: whatsapp_inbox)).to be_unroutable
    end
  end
end

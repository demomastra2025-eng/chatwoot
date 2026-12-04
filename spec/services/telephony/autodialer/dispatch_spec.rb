require 'rails_helper'

RSpec.describe Telephony::Autodialer::Dispatch do
  let(:account) { create(:account) }
  let(:administrator) { create(:user, account: account, role: :administrator) }
  let(:contact) { create(:contact, account: account, phone_number: '+12025550101') }
  let(:conversation) { create(:conversation, account: account, contact: contact) }
  let(:appointment) do
    create(:scheduling_appointment, account: account, contact: contact, conversation: conversation,
                                    starts_at: 2.hours.from_now, ends_at: 150.minutes.from_now, owner: administrator)
  end
  let(:setting) { create(:telephony_autodialer_setting, account: account, enabled: true, allowlisted_numbers: [contact.phone_number]) }
  let(:attempt) { create(:telephony_autodialer_attempt, appointment: appointment) }
  let(:ari_call) { instance_double(Telephony::Autodialer::AriCall, release_line: true) }
  let(:clip) { instance_double(Telephony::Autodialer::Clip, ready?: true, sha256: 'a' * 64, signed_id: 'signed-media') }
  let(:outcome) { 'answered_no_dtmf' }
  let(:almaty) { ActiveSupport::TimeZone['Asia/Almaty'] }
  let(:now) { almaty.local(2026, 12, 1, 10) }

  around do |example|
    with_modified_env(
      'AUTODIALER_ARI_URL' => 'http://127.0.0.1:8088/ari', 'AUTODIALER_ARI_USER' => 'fake',
      'AUTODIALER_ARI_PASSWORD' => 'fake', 'AUTODIALER_ARI_ENDPOINT' => 'synthetic', 'AUTODIALER_MEDIA_ORIGIN' => 'https://media.example.test'
    ) { travel_to(now) { example.run } }
  end

  before do
    account.enable_features!('channel_voice', 'crm_tasks')
    setting
    allow(Telephony::Autodialer::AriCall).to receive(:new).and_return(ari_call)
    allow(ari_call).to receive(:perform) { |**_args, &gate| { status: outcome } if gate.call { true } }
    cache = instance_double(Telephony::Autodialer::ClipCache, cached: clip)
    allow(Telephony::Autodialer::ClipCache).to receive(:new).and_return(cache)
  end

  shared_examples 'a single retryable outcome' do |status|
    let(:outcome) { status }

    it 'queues a single retry at +900s, runs it once and records both outcomes' do
      retry_at = 15.minutes.from_now
      expect { dispatch(attempt) }.to have_enqueued_job(Telephony::Autodialer::DispatchJob).at(retry_at)
      retry_attempt = Telephony::Autodialer::Attempt.find_by!(appointment_id: appointment.id, attempt_number: 2)
      expect(attempt.reload.status).to eq(status)
      expect(retry_attempt).to have_attributes(status: 'queued', scheduled_at: retry_at)
      dispatch(attempt)
      travel 899.seconds
      dispatch(retry_attempt)
      expect(ari_call).to have_received(:perform).once
      travel 1.second
      dispatch(retry_attempt)
      dispatch(retry_attempt)
      expect(ari_call).to have_received(:perform).twice
      expect(retry_attempt.reload.status).to eq(status)
      expect(Telephony::Autodialer::Attempt.where(appointment_id: appointment.id).count).to eq(2)
    end
  end

  it_behaves_like 'a single retryable outcome', 'busy'
  it_behaves_like 'a single retryable outcome', 'no_answer'

  %w[dispatch_unknown answered_no_dtmf network_error confirmed reschedule_requested capacity_rejected].each do |status|
    context "when the call ends as #{status}" do
      let(:outcome) { status }

      it 'settles one attempt and never schedules a retry' do
        dispatch(attempt)
        dispatch(attempt)
        expect(attempt.reload).to have_attributes(status: status, line_reserved: false)
        expect(ari_call).to have_received(:perform).once
        expect(Telephony::Autodialer::Attempt.where(appointment_id: appointment.id).count).to eq(1)
      end
    end
  end

  context 'when the calling window opens' do
    let(:now) { almaty.local(2026, 12, 1, 9) }

    it 'permits the attempt' do
      dispatch(attempt)
      expect(ari_call).to have_received(:perform).once
    end
  end

  [[:weekday_close, [2026, 12, 1, 20]], [:saturday, [2026, 12, 5, 10]], [:sunday, [2026, 12, 6, 10]]].each do |name, time|
    context "when it is #{name}" do
      let(:now) { almaty.local(*time) }

      it 'records skipped quiet hours without asking ARI to call' do
        dispatch(attempt)
        expect(attempt.reload.status).to eq('skipped_quiet_hours')
        expect(ari_call).not_to have_received(:perform)
      end
    end
  end

  it 'records a retry outside calling hours without enqueuing a second call' do
    travel_to(almaty.local(2026, 12, 4, 19, 50))
    allow(ari_call).to receive(:perform).and_return(status: 'busy')
    expect { dispatch(attempt) }.not_to have_enqueued_job(Telephony::Autodialer::DispatchJob)
    retry_attempt = Telephony::Autodialer::Attempt.find_by!(appointment_id: appointment.id, attempt_number: 2)
    expect(retry_attempt.status).to eq('skipped_quiet_hours')
  end

  it 'suppresses retries if the visit is now too close' do
    appointment.update!(starts_at: 29.minutes.from_now, ends_at: 59.minutes.from_now)
    allow(ari_call).to receive(:perform).and_return(status: 'no_answer')
    dispatch(attempt)
    expect(Telephony::Autodialer::Attempt.where(appointment_id: appointment.id).count).to eq(1)
  end

  it 'keeps one reservation across clinics until ARI confirms release' do
    create(:telephony_autodialer_attempt, :answered)
    dispatch(attempt)
    expect(attempt.reload.status).to eq('capacity_rejected')
    expect(ari_call).not_to have_received(:perform)
  end

  it 'keeps the line reserved when cleanup fails and retries cleanup without another call' do
    allow(ari_call).to receive(:release_line).and_return(false)
    dispatch(attempt)
    expect(attempt.reload).to be_line_reserved

    client = instance_double(Telephony::Autodialer::AriClient, terminate: true)
    allow(Telephony::Autodialer::AriClient).to receive(:new).and_return(client)
    travel 4.minutes
    Telephony::Autodialer::ReconcileJob.perform_now(attempt.id)
    expect(client).to have_received(:terminate).with([attempt.ari_channel_id, attempt.other_channel_id])
    expect(attempt.reload).not_to be_line_reserved
  end

  it 'rejects a destination outside the allowlist before allocating a line' do
    setting.update!(allowlisted_numbers: ['+12025550102'])
    dispatch(attempt)
    expect(attempt.reload).to have_attributes(status: 'cancelled', reason: 'number_not_allowlisted', started_at: nil)
    expect(ari_call).not_to have_received(:perform)
  end

  it 'revalidates the appointment after ARI allocates both Local legs but before dial' do
    allow(ari_call).to receive(:perform) do |**_args, &gate|
      appointment.update!(starts_at: 3.hours.from_now, ends_at: 210.minutes.from_now)
      gate.call { raise 'Must not dial a moved visit' }
      nil
    end
    dispatch(attempt)
    expect(attempt.reload).to have_attributes(status: 'stale', line_reserved: false)
  end

  it 'uses the current cached language and skips a missing clip without synthesizing' do
    contact.update!(additional_attributes: { 'client_language' => 'kk' })
    cache = instance_double(Telephony::Autodialer::ClipCache, cached: nil)
    allow(Telephony::Autodialer::ClipCache).to receive(:new).with(setting, 'kk').and_return(cache)
    dispatch(attempt)
    expect(attempt.reload).to have_attributes(status: 'cancelled', reason: 'clip_not_ready')
    expect(ari_call).not_to have_received(:perform)
  end

  it 'skips a suppressed contact and leaves appointment reminders alone' do
    reminder = create(:reminder, account: account, remindable: appointment, conversation: conversation)
    contact.update!(notifications_muted: true)
    before_dispatch = reminder.reload.attributes
    dispatch(attempt)
    expect(attempt.reload).to have_attributes(status: 'cancelled', reason: 'suppressed_contact')
    expect(reminder.reload.attributes).to eq(before_dispatch)
  end

  it 'waits for the related WhatsApp touch while it is being sent' do
    wa = create(:channel_whatsapp, account: account, validate_provider_config: false, sync_templates: false)
    chat = create(:conversation, inbox: wa.inbox, contact: contact)
    create(:message, conversation: chat, sender: contact, message_type: :incoming, created_at: 1.hour.ago)
    reminder = create(:reminder, account: account, remindable: appointment, conversation: chat, status: 'processing', scheduled_at: Time.current)
    dispatch(attempt)
    expect(ari_call).not_to have_received(:perform)
    expect(attempt.reload.status).to eq('queued')

    reminder.update!(status: 'completed')
    dispatch(attempt)
    expect(ari_call).to have_received(:perform).once
    expect(reminder.reload.status).to eq('completed')
  end

  it 'skips an inbound reply linked to a completed WhatsApp touch' do
    wa = create(:channel_whatsapp, account: account, validate_provider_config: false, sync_templates: false)
    chat = create(:conversation, inbox: wa.inbox, contact: contact)
    reminder = create(:reminder, account: account, remindable: appointment, conversation: chat, status: 'completed')
    sent = create(:message, conversation: chat, account: account, inbox: chat.inbox, message_type: 'outgoing', source_id: 'synthetic-wa')
    reminder.mark_delivery_materialized!(sent.id)
    create(:message, conversation: chat, account: account, inbox: chat.inbox, message_type: 'incoming', sender: contact,
                     content_attributes: { in_reply_to: sent.id })

    dispatch(attempt)
    expect(attempt.reload).to have_attributes(status: 'cancelled', reason: 'whatsapp_decided')
    expect(ari_call).not_to have_received(:perform)
  end

  it 'skips a decision on a reminder shared by multiple visits' do
    group_visit = create(:scheduling_appointment, account: account)
    reminder = create(:reminder, account: account, remindable: group_visit, metadata: { coalesced_appointment_ids: [appointment.id] })
    create(:confirmation_request, account: account, subject: group_visit, reminder: reminder, status: 'declined')
    dispatch(attempt)
    expect(attempt.reload).to have_attributes(status: 'cancelled', reason: 'whatsapp_decided')
    expect(ari_call).not_to have_received(:perform)
  end

  it 'blocks a MedElement reception when its provider no longer sees a visit to confirm' do
    appointment.update!(source: 'medelement', external_ref: 'medelement:reception:example')
    verifier = instance_double(Integrations::Medelement::AppointmentFreshnessVerifier, perform: Struct.new(:status).new('blocked'))
    allow(Integrations::Medelement::AppointmentFreshnessVerifier).to receive(:new).with(appointment: appointment, required_status: 'scheduled')
                                                                                  .and_return(verifier)
    dispatch(attempt)
    expect(attempt.reload).to have_attributes(status: 'cancelled', reason: 'provider_not_fresh')
    expect(ari_call).not_to have_received(:perform)
  end

  def dispatch(attempt)
    Telephony::Autodialer::DispatchJob.perform_now(attempt.id)
  end
end

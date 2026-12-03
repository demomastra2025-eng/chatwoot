require 'rails_helper'

RSpec.describe Webhooks::AutodialerController do
  let(:account) { create(:account) }
  let(:administrator) { create(:user, account: account, role: :administrator) }
  let(:conversation) { create(:conversation, account: account) }
  let(:appointment) do
    create(:scheduling_appointment, account: account, contact: conversation.contact, conversation: conversation,
                                    starts_at: 2.hours.from_now, ends_at: 150.minutes.from_now)
  end
  let(:attempt) { create(:telephony_autodialer_attempt, :answered, appointment: appointment) }
  let(:secret) { 'synthetic-hmac-secret' }

  before do
    account.enable_features!('crm_tasks')
    administrator
  end

  around do |example|
    with_modified_env('AUTODIALER_CALLBACK_SECRET' => secret) { freeze_time { example.run } }
  end

  describe 'POST callback' do
    it 'confirms exactly once and returns the original result for the same wire event' do
      body = event(digit: '1').to_json
      expect { deliver(body) }.to change(conversation.messages.where(private: true), :count).by(1)
      expect(response.parsed_body).to eq('result' => 'confirmed')
      expect(appointment.reload.status).to eq('confirmed')
      expect(attempt.reload).to have_attributes(status: 'confirmed', dtmf_digit: '1')
      expect { deliver(body) }.not_to change(Telephony::Autodialer::CallbackReceipt, :count)
      expect(response.parsed_body).to eq('result' => 'confirmed')
    end

    it 'creates one private note and one assigned CRM task for digit 2' do
      original_time = appointment.starts_at
      first = event(digit: '2').to_json
      expect { deliver(first) }.to change(account.crm_tasks, :count).by(1)
                                                                    .and change(conversation.messages.where(private: true), :count).by(1)
      expect(response.parsed_body).to eq('result' => 'reschedule_requested')
      expect(attempt.reload).to have_attributes(status: 'reschedule_requested', dtmf_digit: '2')
      expect(account.crm_tasks.last).to have_attributes(assignee: administrator, originating_conversation: conversation)
      expect(appointment.reload).to have_attributes(starts_at: original_time, status: 'scheduled')

      note = conversation.messages.where(private: true).sole
      expect(enqueued_jobs).not_to include(hash_including(job: SendReplyJob, args: [note.id]))
    end

    it 'ignores replays and a second key after a reschedule request' do
      first = event(digit: '2').to_json
      deliver(first)
      expect { deliver(first) }.not_to change(account.crm_tasks, :count)
      expect(response.parsed_body).to eq('result' => 'reschedule_requested')
      expect { deliver(event(id: 'another-event', digit: '1').to_json) }.not_to change(conversation.messages, :count)
      expect(response.parsed_body).to eq('result' => 'already_decided')
    end

    it 'rejects a conflicting payload for a recorded ID' do
      deliver(event(digit: '1').to_json)
      deliver(event(digit: '2').to_json)
      expect(response).to have_http_status(:conflict)
      expect(account.crm_tasks).to be_empty
    end

    it 'rejects wrong signatures, stale timestamps, and future timestamps' do
      body = event.to_json
      deliver(body, signature: "sha256=#{'0' * 64}")
      expect(response).to have_http_status(:unauthorized)
      deliver(event(sent_at: 301.seconds.ago.to_i).to_json)
      expect(response).to have_http_status(:unauthorized)
      deliver(event(sent_at: 6.seconds.from_now.to_i).to_json)
      expect(response).to have_http_status(:unauthorized)
      expect(Telephony::Autodialer::CallbackReceipt.where(attempt: attempt)).to be_empty
    end

    it 'rejects signed events for the wrong leg or version' do
      [event(channel: attempt.other_channel_id), event(revision: '0' * 64)].each do |data|
        deliver(data.to_json)
        expect(response).to have_http_status(:forbidden)
      end
      expect(attempt.reload.status).to eq('answered')
      expect(conversation.messages).to be_empty
    end

    it 'disregards DTMF before the call is answered' do
      attempt.update!(status: 'dialing')
      deliver(event.to_json)
      expect(response.parsed_body).to eq('result' => 'dialing')
      expect(attempt.reload.status).to eq('dialing')
      expect(appointment.reload.status).to eq('scheduled')
    end

    it 'marks a late callback stale after a move and leaves the new visit intact' do
      original_event = event
      new_time = appointment.starts_at + 1.hour
      appointment.update!(starts_at: new_time, ends_at: new_time + 30.minutes)

      expect { deliver(original_event.to_json) }.not_to change(account.crm_tasks, :count)
      expect(response.parsed_body).to eq('result' => 'stale')
      expect(attempt.reload.status).to eq('stale')
      expect(appointment.reload).to have_attributes(status: 'scheduled', starts_at: new_time)
      expect(conversation.messages).to be_empty
    end

    it 'rolls back the receipt and task if the note fails and accepts the retried event' do
      body = event.to_json
      allow(Telephony::Autodialer::PatientDecision).to receive(:new).and_wrap_original do |original, *args|
        handler = original.call(*args)
        allow(handler).to receive(:complete!).and_raise(ActiveRecord::RecordInvalid)
        handler
      end

      deliver(body)
      expect(response).to have_http_status(:service_unavailable)
      expect(account.crm_tasks).to be_empty
      expect(Telephony::Autodialer::CallbackReceipt.where(attempt: attempt)).to be_empty
      expect(attempt.reload.status).to eq('answered')

      allow(Telephony::Autodialer::PatientDecision).to receive(:new).and_call_original
      expect { deliver(body) }.to change(account.crm_tasks, :count).by(1)
      expect(response.parsed_body).to eq('result' => 'reschedule_requested')
    end
  end

  describe 'GET audio' do
    it 'returns 404 without raising for missing, blank, array, or hash tokens' do
      get '/webhooks/autodialer/audio.wav'
      expect(response).to have_http_status(:not_found)

      get '/webhooks/autodialer/audio.wav?token='
      expect(response).to have_http_status(:not_found)

      get '/webhooks/autodialer/audio.wav?token[]=abc'
      expect(response).to have_http_status(:not_found)

      get '/webhooks/autodialer/audio.wav?token[a]=b'
      expect(response).to have_http_status(:not_found)
    end

    it 'serves ready clips with Cache-Control: no-store' do
      clip = Telephony::Autodialer::Clip.create!(
        account: account, language: 'ru', input_sha256: 'a' * 64, sha256: 'b' * 64, duration_ms: 1000
      )
      clip.audio.attach(io: StringIO.new('RIFF'), filename: 'clip.wav', content_type: 'audio/wav')
      token = clip.signed_id(purpose: Telephony::Autodialer::Clip::MEDIA_PURPOSE, expires_in: 3.minutes)

      get '/webhooks/autodialer/audio.wav', params: { token: token }
      expect(response).to have_http_status(:ok)
      expect(response.headers['Cache-Control']).to eq('no-store')
      expect(response.media_type).to eq('audio/wav')
      expect(response.body.b).to eq('RIFF'.b)
    end
  end

  def event(**overrides)
    {
      id: "#{attempt.idempotency_key}-spec", attempt: attempt.idempotency_key, visit: appointment.id.to_s,
      channel: attempt.sip_channel_id, revision: attempt.appointment_version, digit: '2', sent_at: Time.current.to_i
    }.merge(overrides)
  end

  def deliver(body, signature: "sha256=#{OpenSSL::HMAC.hexdigest('SHA256', secret, body)}")
    post '/webhooks/autodialer/callback', params: body, headers: { 'Content-Type' => 'application/json', 'X-Signature' => signature }
  end
end

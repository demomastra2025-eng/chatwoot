require 'rails_helper'

RSpec.describe Api::V1::Accounts::Telephony::AutodialerController do
  let(:account) { create(:account) }
  let(:administrator) { create(:user, account: account, role: :administrator) }
  let(:headers) { administrator.create_new_auth_token }
  let(:path) { "/api/v1/accounts/#{account.id}/telephony/autodialer" }
  let(:settings) { Telephony::Autodialer::Setting }

  before { account.enable_features!('channel_voice') }

  it 'shows defaults without creating or enabling a setting' do
    expect { get path, headers: headers, as: :json }.not_to change(settings, :count)
    expect(response).to have_http_status(:ok)
    expect(payload).to include('enabled' => false, 'lead_minutes' => 120, 'amd_enabled' => false)
    expect(payload.fetch('clips')).to eq('ru' => { 'status' => 'unconfigured' }, 'kk' => { 'status' => 'unconfigured' })
  end

  it 'lets the account administrator update and disable the setting' do
    attributes = {
      enabled: true, lead_minutes: 125, allowlisted_numbers: ['+12025550101'],
      quiet_hours: { timezone: 'Asia/Almaty', days: [1, 2, 5], starts_at: '09:30', ends_at: '18:00' }
    }
    patch path, params: { autodialer: attributes }, headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    expect(payload).to include(attributes.deep_stringify_keys)

    patch path, params: { autodialer: { enabled: false } }, headers: headers, as: :json
    expect(payload).to include('enabled' => false, 'lead_minutes' => 125)
    expect(settings.where(account_id: account.id).count).to eq(1)
  end

  it 'rejects invalid updates without enabling the setting' do
    patch path, params: { autodialer: { enabled: 'mistyped', max_attempts: 3 } }, headers: headers, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(settings.exists?(account_id: account.id)).to be false

    patch path, params: { autodialer: { enabled: true, amd_enabled: true } }, headers: headers, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(settings.exists?(account_id: account.id)).to be false
  end

  it 'denies agents and administrators from a different account' do
    agent = create(:user, account: account, role: :agent)
    stranger = create(:user, account: create(:account), role: :administrator)
    get path, headers: agent.create_new_auth_token, as: :json
    expect(response).to have_http_status(:unauthorized)
    get "#{path}/attempts", headers: stranger.create_new_auth_token, as: :json
    expect(response).to have_http_status(:unauthorized)
  end

  it 'refreshes and previews WAV via the admin and signed media routes' do
    create(:telephony_autodialer_setting, account: account, voice_id_ru: 'SyntheticRU', script_template_ru: 'Тест.')
    synthesis = stub_request(:post, 'https://api.elevenlabs.io/v1/text-to-speech/SyntheticRU?output_format=pcm_16000')
                .to_return(status: 200, body: [0, 1000, 0, -1000].pack('s<*') * 4000)

    with_modified_env('AUTODIALER_ELEVENLABS_API_KEY' => 'synthetic') do
      post "#{path}/clips/ru/refresh", headers: headers, as: :json
      expect(response).to have_http_status(:ok)
      expect(payload).to include('language' => 'ru', 'sample_rate' => 8000)
      post "#{path}/clips/ru/refresh", headers: headers, as: :json
      expect(synthesis).to have_been_requested.once
    end

    get "#{path}/clips/ru", headers: headers
    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq('audio/wav')
    expect(response.body).to start_with('RIFF')

    verify_signed_media(response.body)
  end

  it 'returns 503 with Retry-After when clip synthesis is already in progress' do
    create(:telephony_autodialer_setting, account: account, voice_id_ru: 'SyntheticRU', script_template_ru: 'Тест.')
    cache = instance_double(Telephony::Autodialer::ClipCache)
    allow(Telephony::Autodialer::ClipCache).to receive(:new).and_return(cache)
    allow(cache).to receive(:fetch!).and_raise(Telephony::Autodialer::ClipCache::SynthesisInProgressError)

    post "#{path}/clips/ru/refresh", headers: headers, as: :json
    expect(response).to have_http_status(:service_unavailable)
    expect(response.headers['Retry-After']).to eq(Telephony::Autodialer::ClipCache::SYNTHESIS_RETRY_AFTER_SECONDS.to_s)
    expect(response.parsed_body).to include('code' => 'SYNTHESIS_IN_PROGRESS')
    expect(response.parsed_body.fetch('error')).to match(/in progress/i)
  end

  it 'reports missing clips and rejects unsupported languages' do
    get "#{path}/clips/kk", headers: headers
    expect(response).to have_http_status(:not_found)
    post "#{path}/clips/en/refresh", headers: headers, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    post "#{path}/clips/kk/refresh", headers: headers, as: :json
    expect(response).to have_http_status(:unprocessable_content)
  end

  it 'isolates attempt listing and per-status statistics by account' do
    first = create(:telephony_autodialer_attempt, status: 'busy', appointment: create(:scheduling_appointment, account: account))
    second = create(:telephony_autodialer_attempt, status: 'no_answer', appointment: create(:scheduling_appointment, account: account))
    create(:telephony_autodialer_attempt, status: 'confirmed')

    get "#{path}/attempts", params: { limit: 1 }, headers: headers, as: :json
    expect(payload.pluck('id')).to eq([second.id])
    expect(response.parsed_body.dig('meta', 'next_before_id')).to eq(second.id)
    get "#{path}/attempts", params: { before_id: second.id, status: 'busy' }, headers: headers, as: :json
    expect(payload.pluck('id')).to eq([first.id])

    get "#{path}/stats", headers: headers, as: :json
    expect(payload.fetch('total')).to eq(2)
    expect(payload.fetch('by_status')).to include('busy' => 1, 'no_answer' => 1, 'confirmed' => 0)
  end

  def payload
    response.parsed_body.fetch('payload')
  end

  def verify_signed_media(expected_bytes)
    clip = Telephony::Autodialer::Clip.where(account_id: account.id).sole
    purpose = Telephony::Autodialer::Clip::MEDIA_PURPOSE
    token = clip.signed_id(purpose: purpose, expires_in: 3.minutes)
    get '/webhooks/autodialer/audio.wav', params: { token: token }
    expect(response).to have_http_status(:ok)
    expect(response.body.b).to eq(expected_bytes.b)

    travel 4.minutes do
      get '/webhooks/autodialer/audio.wav', params: { token: token }
      expect(response).to have_http_status(:not_found)
    end
  end
end

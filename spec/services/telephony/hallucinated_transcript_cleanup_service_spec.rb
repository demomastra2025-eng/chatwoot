# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Telephony::HallucinatedTranscriptCleanupService, type: :service do
  let(:account) { create(:account, call_transcriptions: true) }
  let(:other_account) { create(:account, call_transcriptions: true) }
  let(:conversation) { create(:conversation, account: account) }
  let(:created_paths) { [] }

  after do
    created_paths.each { |p| FileUtils.rm_f(p) }
  end

  def write_account_wav(account_id, name, duration_seconds:, channel_amplitudes:)
    key = "voice-recordings/browser/#{account_id}/#{name}.wav"
    full_path = Rails.root.join('storage', key)
    FileUtils.mkdir_p(full_path.dirname)
    created_paths << full_path
    File.binwrite(full_path, wav_binary(duration_seconds, channel_amplitudes, 8000))
    key
  end

  def wav_binary(duration_seconds, channel_amplitudes, rate)
    data = pcm_data(duration_seconds, channel_amplitudes, rate)
    ch = channel_amplitudes.size
    ['RIFF', 36 + data.bytesize, 'WAVE', 'fmt ', 16, 1, ch, rate, rate * ch * 2, ch * 2, 16, 'data', data.bytesize].pack('A4VA4A4VvvVVvvA4V') + data
  end

  def pcm_data(duration_seconds, channel_amplitudes, rate)
    total = (duration_seconds * rate).round
    unit = Array.new([rate, total].min) do |i|
      wave = Math.sin((2.0 * Math::PI * 400.0 * i) / rate)
      channel_amplitudes.map { |amp| (amp * wave).round }
    end.flatten.pack('s<*')
    (unit * ((total / rate) + 2)).byteslice(0, total * channel_amplitudes.size * 2)
  end

  def build_call_with_transcript(target_account:, target_conv:, **opts)
    formatted = Telephony::CallTranscript.format(opts[:items])
    msg = create_voice_msg(target_account, target_conv, opts[:ref], formatted, opts)
    session = create_call_row(target_account, target_conv, formatted, opts)
    [session, msg]
  end

  def create_voice_msg(target_account, target_conv, ref, formatted, opts)
    create(
      :message,
      account: target_account, conversation: target_conv, inbox: target_conv.inbox,
      content_type: :voice_call, source_id: "voice_call:#{ref}",
      content_attributes: {
        'data' => {
          'status' => 'completed', 'transcript' => formatted, 'transcript_items' => opts[:items],
          'transcript_summary' => opts[:summary], 'transcript_outcome' => 'booked', 'transcript_topics' => ['травматолог']
        }
      }
    )
  end

  def number_binding_for(target_account, inbox)
    Telephony::NumberBinding.find_by(inbox: inbox) || create(:telephony_number_binding, account: target_account, inbox: inbox)
  end

  def create_call_row(target_account, target_conv, formatted, opts)
    create(
      :telephony_call_session,
      account: target_account, conversation: target_conv, inbox: target_conv.inbox,
      number_binding: number_binding_for(target_account, target_conv.inbox),
      external_call_ref: opts[:ref], status: 'completed', direction: 'inbound',
      duration_seconds: opts[:duration_sec].round, recording_ref: opts[:storage_key],
      metadata: {
        'recording' => {
          'storage_key' => opts[:storage_key], 'duration_seconds' => opts[:duration_sec].floor, 'channels' => 2,
          'channel_map' => { 'channel_1' => 'user_audio', 'channel_2' => 'peer_audio' },
          'audio_probe' => { 'channels' => 2, 'duration_seconds' => opts[:duration_sec] },
          'transcription' => {
            'status' => 'completed', 'model' => 'google/gemini-3.8-flash', 'text' => formatted,
            'transcript_items' => opts[:items], 'summary' => opts[:summary], 'outcome' => 'booked', 'topics' => ['травматолог']
          }
        }
      }
    )
  end

  def seed_mixed_sessions!
    fake_15 = Array.new(15) do |i|
      Telephony::CallTranscript.normalize_item('start_sec' => i * 3, 'speaker' => i.even? ? 'operator' : 'client', 'text' => "Фейк Эмирмед #{i}")
    end
    short_pair = build_call_with_transcript(
      target_account: account, target_conv: conversation, ref: 'short-977',
      storage_key: write_account_wav(account.id, 'short_silent', duration_seconds: 3.66, channel_amplitudes: [45, 0]),
      duration_sec: 3.66, items: fake_15, summary: 'Фейковая запись на 17:30'
    )
    long_bad_pair = build_call_with_transcript(
      target_account: account, target_conv: conversation, ref: 'long-silent-peer',
      storage_key: write_account_wav(account.id, 'long_silent_peer', duration_seconds: 47.1, channel_amplitudes: [6000, 0]),
      duration_sec: 47.1, items: silent_peer_items, summary: 'Выдуманный ответ клиента'
    )
    valid_long_pair = build_call_with_transcript(
      target_account: account, target_conv: conversation, ref: 'long-legit',
      storage_key: write_account_wav(account.id, 'long_valid', duration_seconds: 63.48, channel_amplitudes: [6000, 5500]),
      duration_sec: 63.48, items: valid_long_items, summary: 'Пациент записался на осмотр.'
    )
    [short_pair, long_bad_pair, valid_long_pair]
  end

  def silent_peer_items
    [
      Telephony::CallTranscript.normalize_item('start_sec' => 1, 'speaker' => 'operator', 'text' => 'Добрый день, клиника'),
      Telephony::CallTranscript.normalize_item('start_sec' => 5, 'speaker' => 'client', 'text' => 'Хочу записаться к Еламану на приём'),
      Telephony::CallTranscript.normalize_item('start_sec' => 12, 'speaker' => 'operator', 'text' => 'Записала вас на сегодня'),
      Telephony::CallTranscript.normalize_item('start_sec' => 18, 'speaker' => 'client', 'text' => 'Спасибо большое до свидания')
    ]
  end

  def valid_long_items
    [
      Telephony::CallTranscript.normalize_item('start_sec' => 2, 'speaker' => 'operator', 'text' => 'Здравствуйте, клиника Интермедикал'),
      Telephony::CallTranscript.normalize_item('start_sec' => 8, 'speaker' => 'client', 'text' => 'Я раньше был в Эмирмед у Еламана, можно к вам?'),
      Telephony::CallTranscript.normalize_item('start_sec' => 25, 'speaker' => 'operator', 'text' => 'Конечно, приходите завтра в десять утра')
    ]
  end

  it 'runs in dry_run by default, emits zero PII, and distinguishes physically invalid calls from legitimate long calls' do
    (short_session,), (long_bad_session,), (valid_long_session,) = seed_mixed_sessions!
    other_conv = create(:conversation, account: other_account)
    build_call_with_transcript(
      target_account: other_account, target_conv: other_conv, ref: 'foreign-1',
      storage_key: write_account_wav(other_account.id, 'foreign_short', duration_seconds: 2.0, channel_amplitudes: [0, 0]),
      duration_sec: 2.0, items: silent_peer_items, summary: 'Чужой аккаунт'
    )

    report = described_class.new(account_id: account.id).perform

    expect(report).to include(account_id: account.id, dry_run: true, scanned_count: 3, flagged_count: 2, cleaned_count: 0, kept_count: 1)
    expect(report[:flagged_sessions].pluck(:call_session_id)).to contain_exactly(short_session.id, long_bad_session.id)
    expect(report[:kept_sessions].pluck(:call_session_id)).to eq([valid_long_session.id])
    expect(report.to_json).not_to include('Эмирмед', 'Еламан', 'Фейковая', 'Пациент')
    expect(short_session.reload.metadata.dig('recording', 'transcription', 'text')).to be_present
  end

  it 'cleans flagged call sessions and voice messages on apply: true while keeping legitimate long calls intact' do
    (short_session, short_msg), (long_bad_session, long_bad_msg), (valid_long_session, valid_long_msg) = seed_mixed_sessions!

    report = described_class.new(account_id: account.id, apply: true).perform

    expect(report).to include(dry_run: false, flagged_count: 2, cleaned_count: 2, kept_count: 1)
    expect(short_session.reload.metadata.dig('recording', 'transcription')).to include(
      'text' => '', 'transcript_items' => [], 'summary' => '', 'outcome' => 'no_answer', 'cleaned_reason' => 'no_speech_activity'
    )
    expect(short_msg.reload.content_attributes['data']).to include(
      'transcript' => '', 'transcript_items' => [], 'transcript_summary' => '', 'transcript_outcome' => 'no_answer', 'transcript_topics' => []
    )
    expect(long_bad_session.reload.metadata.dig('recording', 'transcription', 'cleaned_reason')).to eq('silent_speaker_channel')
    expect(long_bad_msg.reload.content_attributes.dig('data', 'transcript')).to eq('')
    expect(valid_long_session.reload.metadata.dig('recording', 'transcription', 'text')).to include('Эмирмед')
    expect(valid_long_msg.reload.content_attributes.dig('data', 'transcript_summary')).to eq('Пациент записался на осмотр.')
  end
end

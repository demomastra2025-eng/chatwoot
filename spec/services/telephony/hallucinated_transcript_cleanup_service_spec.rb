# frozen_string_literal: true

require 'rails_helper'
require 'rake'

RSpec.describe Telephony::HallucinatedTranscriptCleanupService, type: :service do
  let(:account) { create(:account, call_transcriptions: true) }
  let(:other_account) { create(:account, call_transcriptions: true) }
  let(:conversation) { create(:conversation, account: account) }
  let(:created_paths) { [] }

  before(:all) do # rubocop:disable RSpec/BeforeAfterAll
    Rails.application.load_tasks unless Rake::Task.task_defined?('telephony:cleanup_hallucinated_transcripts')
  end

  after do
    created_paths.each { |p| FileUtils.rm_f(p) }
  end

  def write_ffmpeg_account_wav(account_id, name, expr:, duration:)
    key = "voice-recordings/browser/#{account_id}/#{name}.wav"
    full_path = Rails.root.join('storage', key)
    FileUtils.mkdir_p(full_path.dirname)
    created_paths << full_path
    ok = system(
      'ffmpeg', '-y', '-nostdin', '-hide_banner', '-loglevel', 'error',
      '-f', 'lavfi', '-i', "aevalsrc='#{expr}':s=8000:d=#{duration}", full_path.to_s
    )
    raise 'ffmpeg failed to generate test fixture' unless ok

    key
  end

  def write_43min_48khz_mid_speech_wav(account_id, name)
    key = "voice-recordings/browser/#{account_id}/#{name}.wav"
    full_path = Rails.root.join('storage', key)
    FileUtils.mkdir_p(full_path.dirname)
    created_paths << full_path
    write_pcm48k_long_fixture(full_path, 2600)
    key
  end

  def write_pcm48k_long_fixture(full_path, dur)
    data_bytes = 48_000 * dur * 4
    ch0_sec = pcm48k_burst_second(3277, left: true)
    mid_sec = pcm48k_burst_second(1843, left: false)
    File.open(full_path, 'wb') do |f|
      f.write(['RIFF', 36 + data_bytes, 'WAVEfmt ', 16, 1, 2, 48_000, 192_000, 4, 16, 'data', data_bytes].pack('A4VA8VvvVVvvA4V'))
      dur.times { |sec| f.write(sec.between?(1295, 1302) ? mid_sec : ch0_sec) }
    end
  end

  def pcm48k_burst_second(amp, left:)
    Array.new(48_000) do |i|
      active = left ? (i % 8000) < 1500 : i < 36_000
      sample = active ? (amp * Math.sin(2 * Math::PI * 290.0 * i / 48_000)).round : 0
      left ? [sample, 0] : [0, sample]
    end.flatten.pack('s<*')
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
      content: 'Входящий звонок', content_type: :voice_call, source_id: "voice_call:#{ref}",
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
      external_call_ref: opts[:ref], status: 'completed', direction: 'inbound', summary: opts[:top_summary],
      duration_seconds: opts[:duration_sec].round, recording_ref: opts[:storage_key],
      metadata: {
        'recording' => {
          'storage_key' => opts[:storage_key], 'duration_seconds' => opts[:duration_sec].floor, 'channels' => 2,
          'channel_map' => opts.fetch(:channel_map, { 'channel_1' => 'user_audio', 'channel_2' => 'peer_audio' }),
          'audio_probe' => { 'channels' => 2, 'duration_seconds' => opts[:duration_sec] },
          'transcription' => {
            'status' => 'completed', 'model' => 'google/gemini-3.8-flash', 'text' => formatted,
            'transcript_items' => opts[:items], 'summary' => opts[:summary], 'outcome' => 'booked', 'topics' => ['травматолог']
          }
        }
      }
    )
  end

  def norm_items(raw_list)
    raw_list.map { |sec, spk, txt| Telephony::CallTranscript.normalize_item('start_sec' => sec, 'speaker' => spk, 'text' => txt) }
  end

  def fabricated_ten_turn_items
    norm_items(Array.new(10) { |i| [i * 4, i.even? ? 'operator' : 'client', 'Здравствуйте клиника запишите меня пожалуйста сегодня'] })
  end

  def seed_audit_triad!
    short_key = write_ffmpeg_account_wav(account.id, 'short_46806', expr: '0.00134*sin(2*PI*400*t)|0', duration: 3.66)
    ring_key = write_ffmpeg_account_wav(account.id, 'ring_47', duration: 47.1,
                                                               expr: '0.18*sin(2*PI*425*t)*lt(mod(t,5),1)|0.022*sin(2*PI*300*t)*between(t,12,12.3)')
    legit_key = write_ffmpeg_account_wav(account.id, 'legit_63', duration: 63.48,
                                                                 expr: '0.2*sin(2*PI*240*t)*between(t,1,30)|0.2*sin(2*PI*300*t)*between(t,31,55)')
    legit_items = norm_items([[2, 'operator', 'Здравствуйте клиника'], [32, 'client', 'Хочу записаться к Еламану завтра']])
    [
      build_call_with_transcript(target_account: account, target_conv: conversation, ref: 'short-977', storage_key: short_key,
                                 duration_sec: 3.66, items: fabricated_ten_turn_items, summary: 'Фейк Эмирмед', top_summary: 'Фейк верхнего уровня'),
      build_call_with_transcript(target_account: account, target_conv: conversation, ref: 'ring-977', storage_key: ring_key,
                                 channel_map: { '0' => 'operator', '1' => 'client' }, duration_sec: 47.1, items: fabricated_ten_turn_items,
                                 summary: 'Фейк КПВ', top_summary: 'Фейк КПВ верх'),
      build_call_with_transcript(target_account: account, target_conv: conversation, ref: 'legit-977', storage_key: legit_key,
                                 duration_sec: 63.48, items: legit_items, summary: 'Запись пациента.', top_summary: 'Запись пациента.')
    ]
  end

  it 'runs dry_run by default in descending ID order with zero PII and mutates zero rows' do
    (short_session,), (ring_session,), = seed_audit_triad!

    dry_report = described_class.new(account_id: account.id).perform
    expect(dry_report).to include(dry_run: true, scanned_count: 3, flagged_count: 2, cleaned_count: 0, kept_count: 1)
    expect(dry_report[:flagged_sessions].pluck(:call_session_id)).to eq([ring_session.id, short_session.id])
    expect(dry_report.to_json).not_to include('Эмирмед', 'Еламан', 'Фейк')
    expect(short_session.reload.summary).to eq('Фейк верхнего уровня')
  end

  it 'cleans 3.66s silence and 47.1s ringback+rustle including top-level summary while keeping legitimate calls' do
    (short_session, short_msg), (ring_session, ring_msg), (legit_session, legit_msg) = seed_audit_triad!

    apply_report = described_class.new(account_id: account.id, apply: true).perform
    expect(apply_report).to include(dry_run: false, cleaned_count: 2, kept_count: 1)
    expect([short_session.reload.summary, ring_session.reload.summary]).to eq([nil, nil])
    expect(ring_session.metadata.dig('recording', 'transcription', 'cleaned_reason')).to eq('silent_speaker_channel')
    expect([short_msg.reload.content, ring_msg.reload.content_attributes.dig('data', 'transcript')]).to eq(['Входящий звонок', ''])
    expect([legit_session.reload.summary, legit_msg.reload.content_attributes.dig('data', 'transcript')]).to include('Запись пациента.')
  end

  it 'preserves 360s calls, 180s 60-phrase/275-word calls, -45.8 dBFS quiet mics, 0.20s "Да", and 1-misattributed-turn monologues' do
    s360, = build_call_with_transcript(
      target_account: account, target_conv: conversation, ref: 'real-360', duration_sec: 360.0, summary: 'Звонок 6 мин',
      storage_key: write_ffmpeg_account_wav(
        account.id, 'c360', expr: '0.2*sin(2*PI*240*t)*(between(t,1,8)+between(t,310,318))|0.2*sin(2*PI*300*t)*between(t,10,20)', duration: 360
      ),
      items: norm_items([[2, 'operator', 'Добрый день'], [12, 'client', 'Нужна консультация'], [310, 'operator', 'Записала вас']])
    )
    turns_180 = Array.new(60) do |i|
      [i * 3, i.even? ? 'operator' : 'client', i < 35 ? 'да конечно хорошо запишите пожалуйста' : 'поняла спасибо жду приёма']
    end
    s180, = build_call_with_transcript(
      target_account: account, target_conv: conversation, ref: 'real-180', duration_sec: 180.0, summary: 'Звонок 3 мин',
      storage_key: write_ffmpeg_account_wav(
        account.id, 'c180', expr: '0.22*sin(2*PI*260*t)*lt(mod(t,3.0),0.35)|0.2*sin(2*PI*310*t)*between(t,1.5,2.2)', duration: 180
      ),
      items: norm_items(turns_180)
    )
    quiet_key = write_ffmpeg_account_wav(
      account.id, 'cquiet', expr: '0.2*sin(2*PI*220*t)*between(t,0.5,4.0)|0.00725*sin(2*PI*280*t)', duration: 12
    )
    squiet, = build_call_with_transcript(
      target_account: account, target_conv: conversation, ref: 'real-quiet', duration_sec: 12.0, summary: 'Тихий микрофон',
      storage_key: quiet_key,
      items: norm_items([[1, 'operator', 'Здравствуйте клиника слушаю вас'], [4, 'client', 'Алло запишите меня пожалуйста завтра'],
                         [8, 'operator', 'Хорошо записала вас на утро'], [10, 'client', 'Спасибо большое до свидания']])
    )
    da_key = write_ffmpeg_account_wav(
      account.id, 'cda', expr: '0.22*sin(2*PI*220*t)*(between(t,0.5,3.5)+between(t,5.0,7.5))|0.25*sin(2*PI*280*t)*between(t,4.0,4.20)', duration: 9.5
    )
    sda, = build_call_with_transcript(
      target_account: account, target_conv: conversation, ref: 'real-da', duration_sec: 9.5, summary: 'Подтверждение',
      storage_key: da_key,
      items: norm_items([[0, 'operator', 'Подтверждаете запись завтра?'], [4, 'client', 'Да'], [5, 'operator', 'Отлично ждём вас']])
    )
    mono_key = write_ffmpeg_account_wav(
      account.id, 'cmono', expr: '0|0.22*sin(2*PI*260*t)*(between(t,0.5,5.5)+between(t,6.2,12.0))', duration: 14
    )
    smono, = build_call_with_transcript(
      target_account: account, target_conv: conversation, ref: 'real-mono', duration_sec: 14.0, summary: 'Монолог',
      storage_key: mono_key,
      items: norm_items([[0, 'operator', 'Алло здравствуйте'], [2, 'client', 'Перезвоните мне пожалуйста по анализам'],
                         [7, 'client', 'Оставлял заявку утром'], [10, 'client', 'Жду звонка']])
    )

    report = described_class.new(account_id: account.id, apply: true).perform
    expect(report).to include(scanned_count: 5, flagged_count: 0, cleaned_count: 0, kept_count: 5)
    expect([s360, s180, squiet, sda, smono].map { |s| s.reload.metadata.dig('recording', 'transcription', 'text').present? }).to all(be(true))
  end

  it 'retains S3 tempfile across GC.start, rejects foreign S3 keys, and executes the rake task with ENV APPLY and CALL_SESSION_IDS' do
    Tempfile.create(['s3-silent', '.wav']) do |wav|
      system('ffmpeg', '-y', '-nostdin', '-hide_banner', '-loglevel', 'error',
             '-f', 'lavfi', '-i', "aevalsrc='0.00134*sin(2*PI*400*t)|0':s=8000:d=3.66", wav.path, exception: true)
      s3_key = "voice-recordings/#{account.id}/s3-call-1/recording.wav"
      foreign_collision_key = "voice-recordings/#{other_account.id}/#{account.id}/recording.wav"

      target_sess, = build_call_with_transcript(
        target_account: account, target_conv: conversation, ref: 's3-target', storage_key: s3_key,
        duration_sec: 3.66, items: fabricated_ten_turn_items, summary: 'Фейк 1'
      )
      untouched_sess, = build_call_with_transcript(
        target_account: account, target_conv: conversation, ref: 's3-foreign-key', storage_key: foreign_collision_key,
        duration_sec: 3.66, items: fabricated_ten_turn_items, summary: 'Фейк 2'
      )

      allow(Storage::VoiceRecordingRemoteStorage).to receive(:download).with(s3_key).and_return(File.binread(wav.path))
      expect(Storage::VoiceRecordingRemoteStorage).not_to receive(:download).with(foreign_collision_key)
      allow(Telephony::CallTranscript).to receive(:probe).and_wrap_original do |orig, path|
        GC.start(full_mark: true, immediate_sweep: true)
        raise 'S3 tempfile was unlinked by GC before ffprobe!' unless File.exist?(path)

        orig.call(path)
      end

      prev_env = ENV.to_hash.slice('APPLY', 'CALL_SESSION_IDS', 'LIMIT')
      ENV['APPLY'] = 'true'
      ENV['CALL_SESSION_IDS'] = target_sess.id.to_s
      ENV.delete('LIMIT')
      task = Rake::Task['telephony:cleanup_hallucinated_transcripts']
      task.reenable
      expect { task.invoke(account.id.to_s) }.to output(/"cleaned_count":\s*1.*"audio_inspected":\s*true/m).to_stdout
      expect([target_sess.reload.metadata.dig('recording', 'transcription', 'text'),
              untouched_sess.reload.metadata.dig('recording', 'transcription', 'text').present?]).to eq(['', true])

      dry = described_class.new(account_id: account.id, call_session_ids: [untouched_sess.id]).perform
      expect(dry[:flagged_sessions].first[:audio_inspected]).to be(false)
    ensure
      %w[APPLY CALL_SESSION_IDS LIMIT].each { |k| prev_env&.key?(k) ? ENV[k] = prev_env[k] : ENV.delete(k) }
    end
  end

  it 'analyzes a 43-min (2600s) 48kHz stereo call with >2MB silencedetect and mid-call speech (-25 dBFS) in <10s and preserves 100%' do
    long_key = write_43min_48khz_mid_speech_wav(account.id, 'long_2600_48k')
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    analysis = Telephony::AudioActivityAnalyzer.analyze(Rails.root.join('storage', long_key).to_s)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0

    expect(elapsed).to be < 10.0
    expect(analysis).to include('inspected' => true, 'duration_seconds' => 2600.0, 'intervals_truncated' => true)
    expect(analysis.dig('channel_stats', '1', 'peak_db')).to be_within(0.5).of(-25.0)

    mid_raw = [
      [5, 'operator', 'Здравствуйте клиника проверяю расписание подождите пожалуйста на линии'],
      [1296, 'client', 'Алло да хорошо запишите меня пожалуйста на четверг к терапевту'],
      [1300, 'client', 'Утром в десять часов мне отлично подходит спасибо'],
      [1310, 'operator', 'Записала вас на четверг в десять утра ждём вас']
    ]
    long_sess, long_msg = build_call_with_transcript(
      target_account: account, target_conv: conversation, ref: 'real-2600-48k', storage_key: long_key,
      duration_sec: 2600.0, items: norm_items(mid_raw), summary: 'Запись на четверг.', top_summary: 'Запись на четверг.'
    )

    report = described_class.new(account_id: account.id, apply: true).perform
    expect(report).to include(scanned_count: 1, flagged_count: 0, cleaned_count: 0, kept_count: 1)
    expect([long_sess.reload.summary, long_msg.reload.content_attributes.dig('data', 'transcript_summary')])
      .to eq(['Запись на четверг.', 'Запись на четверг.'])
  end

  it 'aborts rake task on empty ENV["CALL_SESSION_IDS"] without touching account rows and cleans 4-turn dead mapped ringback calls' do
    ring_key = write_ffmpeg_account_wav(account.id, 'ring_dead_4turn', expr: '0.18*sin(2*PI*425*t)*lt(mod(t,5),1)|0', duration: 47.1)
    four_raw = [
      [2, 'operator', 'Здравствуйте клиника слушаю вас чем помочь'],
      [7, 'client', 'Добрый день запишите меня пожалуйста завтра утром'],
      [13, 'operator', 'Записала вас на завтра в десять часов'],
      [18, 'client', 'Спасибо большое обязательно подойду вовремя']
    ]
    dead_sess, = build_call_with_transcript(
      target_account: account, target_conv: conversation, ref: 'ring-4turn', storage_key: ring_key,
      channel_map: { '0' => 'operator', '1' => 'client' }, duration_sec: 47.1, items: norm_items(four_raw),
      summary: 'Фейк 4 реплики', top_summary: 'Фейк 4 реплики'
    )

    prev_env = ENV.to_hash.slice('APPLY', 'CALL_SESSION_IDS')
    ENV['APPLY'] = 'true'
    ENV['CALL_SESSION_IDS'] = '   '
    task = Rake::Task['telephony:cleanup_hallucinated_transcripts']
    task.reenable
    expect { task.invoke(account.id.to_s) }.to output(/CALL_SESSION_IDS/).to_stderr.and raise_error(SystemExit)
    expect(dead_sess.reload.summary).to eq('Фейк 4 реплики')

    report = described_class.new(account_id: account.id, apply: true, call_session_ids: [dead_sess.id]).perform
    expect(report).to include(cleaned_count: 1, kept_count: 0)
    expect([dead_sess.reload.summary, dead_sess.metadata.dig('recording', 'transcription', 'cleaned_reason'),
            dead_sess.metadata.dig('recording', 'transcription', 'call_quality')])
      .to eq([nil, 'silent_speaker_channel', nil])
  ensure
    %w[APPLY CALL_SESSION_IDS].each { |k| prev_env&.key?(k) ? ENV[k] = prev_env[k] : ENV.delete(k) }
  end
end

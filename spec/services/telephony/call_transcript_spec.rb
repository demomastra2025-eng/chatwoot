# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Telephony::CallTranscript do
  def generate_ffmpeg_wav(path, expr:, duration:)
    ok = system(
      'ffmpeg', '-y', '-nostdin', '-hide_banner', '-loglevel', 'error',
      '-f', 'lavfi', '-i', "aevalsrc='#{expr}':s=8000:d=#{duration}", path.to_s
    )
    raise 'ffmpeg failed to generate test fixture' unless ok
  end

  it 'parses role-prefixed lines and keeps the summary separate' do
    result = described_class.parse(
      '{"transcript_items":[{"speaker":"operator","start_sec":2,"text":"Добрый день"},' \
      '{"speaker":"client","timestamp":"00:07","text":"Нужна запись"}],' \
      '"summary":"Пациент запросил запись.","outcome":"booked","topics":["запись"]}'
    )

    expect(result['text']).to eq("[00:02] Сотрудник: Добрый день\n[00:07] Клиент: Нужна запись")
    expect(result['summary']).to eq('Пациент запросил запись.')
    expect(result['transcript_items'].map { |item| item['speaker'] }).to eq(%w[operator client])
  end

  it 'parses compact array items and handles interval arrays for start_sec' do
    result = described_class.parse(
      '{"items":[[0,"op","Алло, клиника Әлия"],[[4,8],"cl","Сәлеметсіз бе, УЗИ бар ма?"]],' \
      '"summary":"Клиент спросил про УЗИ.","outcome":"consultation","topics":["УЗИ"]}'
    )

    expect(result['text']).to eq("[00:00] Сотрудник: Алло, клиника Әлия\n[00:04] Клиент: Сәлеметсіз бе, УЗИ бар ма?")
    expect(result['summary']).to eq('Клиент спросил про УЗИ.')
    expect(result['outcome']).to eq('consultation')
    expect(result['transcript_items'].map { |item| [item['start_sec'], item['speaker']] }).to eq([[0, 'operator'], [4, 'client']])
  end

  it 'accepts plain timestamped transcript lines' do
    result = described_class.parse("[00:02] Оператор: Добрый день\n[00:07] Клиент: Нужна запись")

    expect(result['transcript_items'].size).to eq(2)
    expect(result['text']).to include('[00:02] Сотрудник: Добрый день')
  end

  it 'preserves explicit unknown speakers, channels, overlap and subsecond start/end times' do
    result = described_class.parse({ transcript_items: [
      { speaker: 'unknown', channel: 0, start_sec: 0.25, end_sec: 1.5, text: 'Первый тест' },
      { speaker: 'unknown', channel: 1, start_sec: 1.0, end_sec: 1.75, text: 'Второй тест' }
    ] }.to_json)

    expect(result['transcript_items']).to include(
      hash_including('speaker' => 'unknown', 'speaker_label' => 'Говорящий', 'channel' => 0, 'start_sec' => 0.25, 'end_sec' => 1.5),
      hash_including('speaker' => 'unknown', 'channel' => 1, 'start_sec' => 1.0, 'end_sec' => 1.75)
    )
    expect(result['text']).to eq("[00:00] Говорящий: Первый тест\n[00:01] Говорящий: Второй тест")
    expect(described_class.parse(result['text'])['transcript_items'].pluck('speaker')).to eq(%w[unknown unknown])
  end

  it 'retains the legacy default for an unspecified speaker' do
    expect(described_class.parse({ transcript_items: [{ text: 'Тест' }] }.to_json)['transcript_items'].first['speaker']).to eq('operator')
  end

  describe '.analyze_audio, .physical_violation, and SafeMediaSubprocess' do
    it 'detects near-silent 3.66s stereo (-60.4 dBFS / -300 dBFS) and mono recordings without speech activity' do
      Tempfile.create(['silent-stereo', '.wav']) do |stereo|
        generate_ffmpeg_wav(stereo.path, expr: '0.00134*sin(2*PI*400*t)|0', duration: 3.66)
        analysis = described_class.analyze_audio(stereo.path)

        expect(analysis).to include('inspected' => true, 'channels' => 2, 'speech_detected' => false, 'speech_seconds' => 0.0)
        expect(analysis.dig('channel_stats', '0', 'rms_db')).to be_within(0.3).of(-60.45)
        expect(analysis.dig('channel_stats', '1', 'rms_db')).to eq(-300.0)
      end

      Tempfile.create(['silent-mono', '.wav']) do |mono|
        generate_ffmpeg_wav(mono.path, expr: '0.00134*sin(2*PI*400*t)', duration: 3.66)
        expect(described_class.analyze_audio(mono.path)).to include('inspected' => true, 'channels' => 1, 'speech_detected' => false)
      end
    end

    it 'preserves full 360s duration without 300s truncation and accepts turns at start_sec=310' do
      Tempfile.create(['six-min-call', '.wav']) do |wav|
        generate_ffmpeg_wav(
          wav.path, duration: 360,
                    expr: '0.2*sin(2*PI*240*t)*(between(t,1,6)+between(t,310,316))|0.2*sin(2*PI*300*t)*between(t,10,16)'
        )
        probe = described_class.probe(wav.path)
        analysis = described_class.analyze_audio(wav.path, duration_seconds: probe['duration_seconds'])
        parsed = described_class.parse({
          items: [[2, 'op', 'Здравствуйте, клиника'], [11, 'cl', 'Проверьте расписание врача'], [310, 'op', 'Записала вас на пятницу']]
        }.to_json)

        expect(analysis['duration_seconds']).to be >= 360.0
        expect(described_class.physical_violation(parsed, duration_seconds: probe['duration_seconds'], audio_analysis: analysis)).to be_nil
      end
    end

    it 'sums speech_seconds across all intervals before .first(40) truncation on a 180s call with 0.35s bursts and 275 words' do
      Tempfile.create(['bursty-180s', '.wav']) do |wav|
        generate_ffmpeg_wav(wav.path, expr: '0.22*sin(2*PI*260*t)*lt(mod(t,0.7),0.35)', duration: 180)
        analysis = described_class.analyze_audio(wav.path)
        words_per_turn = Array.new(55) { |i| [i * 3, i.even? ? 'op' : 'cl', 'да хорошо конечно запишите меня'] }
        parsed = described_class.parse({ items: words_per_turn }.to_json)

        expect(analysis['channel_speech_seconds']).to be >= 85.0
        expect(analysis.dig('channel_activity', '0').size).to eq(40)
        expect(Telephony::CallTranscriptValidator.count_words(parsed['text'])).to be >= 275
        expect(described_class.physical_violation(parsed, duration_seconds: 180.0, audio_analysis: analysis)).to be_nil
      end
    end

    it 'maps 0-indexed and 1-indexed channel_map dictionaries without inverting channel 0' do
      expect(Telephony::CallTranscriptValidator.explicit_channel_roles('channel_map' => { '0' => 'operator', '1' => 'client' }))
        .to eq(%w[operator client])
      expect(Telephony::CallTranscriptValidator.explicit_channel_roles('channel_map' => { '1' => 'client', '2' => 'operator' }))
        .to eq(%w[client operator])
      expect(Telephony::CallTranscriptValidator.channel_role_label({ 'channel_map' => { '0' => 'operator', '1' => 'client' } }, 0, default: 'Client'))
        .to eq('Operator')
    end

    it 'enforces wall-clock timeout and bounded stream capture in SafeMediaSubprocess' do
      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      out, err, st = Telephony::SafeMediaSubprocess.run(RbConfig.ruby, '-e', 'sleep 30', timeout_seconds: 0.2)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0

      expect([out, err, st]).to eq([nil, nil, nil])
      expect(elapsed).to be < 2.0

      _o2, noisy_err, st2 = Telephony::SafeMediaSubprocess.run(
        RbConfig.ruby, '-e', '$stderr.write("HEAD\n" + ("x" * 2_500_000) + "\nTAIL_MARKER\n")', timeout_seconds: 5.0
      )
      expect(st2).to be_success
      expect(noisy_err.bytesize).to be <= (Telephony::SafeMediaSubprocess::MAX_STREAM_HALF_BYTES * 2) + 16
      expect(noisy_err).to start_with("HEAD\n")
      expect(noisy_err).to end_with("TAIL_MARKER\n")
    end

    it 'kills and reaps child process groups on unexpected exceptions with zero orphans or zombies and preserves 1MB+100KB seams' do
      spawned_pid = nil
      allow(Process).to(receive(:spawn).and_wrap_original { |orig, *a, **kw| spawned_pid = orig.call(*a, **kw) })
      allow(IO).to receive(:select).and_raise(Interrupt, 'simulated shutdown')

      expect { Telephony::SafeMediaSubprocess.run(RbConfig.ruby, '-e', 'sleep 30', timeout_seconds: 5.0) }
        .to raise_error(Interrupt, 'simulated shutdown')
      expect { Process.kill(0, spawned_pid) }.to raise_error(Errno::ESRCH)
      expect(File.exist?("/proc/#{spawned_pid}/stat")).to be(false)

      allow(Process).to receive(:spawn).and_call_original
      allow(IO).to receive(:select).and_call_original
      seam_script = <<~'RUBY_CHILD'
        seam_line = "[silencedetect @ 0x1] channel: 0 | silence_start: 12.345\n"
        prefix = "A" * (1_048_576 - 20)
        suffix = "B" * (102_400 - (seam_line.bytesize - 20))
        $stderr.write(prefix + seam_line + suffix)
      RUBY_CHILD
      _out, seam_err, seam_st = Telephony::SafeMediaSubprocess.run(RbConfig.ruby, '-e', seam_script, timeout_seconds: 5.0)
      expect(seam_st).to be_success
      expect(Telephony::SafeMediaSubprocess.truncated?(seam_err)).to be(false)
      expect([seam_err.bytesize, seam_err.include?("[silencedetect @ 0x1] channel: 0 | silence_start: 12.345\n")]).to eq([1_150_976, true])

      trunc_script = '$stderr.write(([("[silencedetect @ 0x1] silence_end: 1.0 | silence_duration: 0.2\n")] * 40_000).join)'
      _o3, trunc_err, trunc_st = Telephony::SafeMediaSubprocess.run(RbConfig.ruby, '-e', trunc_script, timeout_seconds: 5.0)
      expect([trunc_st.success?, Telephony::SafeMediaSubprocess.truncated?(trunc_err),
              trunc_err.lines.all? { |l| l.start_with?('[silencedetect') && l.end_with?("\n") }]).to eq([true, true, true])
    end

    it 'flags out-of-bounds timestamps, impossible turn density and impossible speech density' do
      hallucinated_items = Array.new(15) { |i| [i * 3, i.even? ? 'op' : 'cl', 'Здравствуйте клиника слушаю вас запись'] }
      parsed = described_class.parse({ items: hallucinated_items }.to_json)
      expect(described_class.physical_violation(parsed, duration_seconds: 3.66)).to include('reason' => 'timestamp_out_of_bounds')

      compressed_turns = described_class.parse({ items: Array.new(15) { |i| [i % 3, 'op', 'Алло'] } }.to_json)
      expect(described_class.physical_violation(compressed_turns, duration_seconds: 3.66)).to include('reason' => 'impossible_turn_density')

      dense_monologue = described_class.parse({ items: [[0, 'op', Array.new(45, 'слово').join(' ')]] }.to_json)
      expect(described_class.physical_violation(dense_monologue, duration_seconds: 3.66)).to include('reason' => 'impossible_speech_density')
    end
  end

  describe 'strict JSON schema, raw JSON rejection, and direction-aware speaker mapping' do
    it 'exposes a single strict json_schema response_format that passes StrictStructuredOutputSchemaValidator' do
      rf = described_class.response_format
      expect(rf[:type]).to eq('json_schema')
      expect(rf.dig(:json_schema, :name)).to eq('call_transcript')
      expect(rf.dig(:json_schema, :strict)).to be(true)
      expect(rf.dig(:json_schema, :schema, :additionalProperties)).to be(false)
      expect(rf.dig(:json_schema, :schema, :properties, :transcript_items, :items, :additionalProperties)).to be(false)

      strict_definition = JSON.parse(rf[:json_schema][:schema].merge(strict: rf.dig(:json_schema, :strict)).to_json)
      expect { Llm::StrictStructuredOutputSchemaValidator.validate!(strict_definition) }.not_to raise_error
    end

    it 'strips benign markdown fences only when valid schema JSON parses into real utterances' do
      fenced_valid = <<~RAW
        ```json
        {"summary":"Пациент записался.","outcome":"booked","topics":["УЗИ"],"transcript_items":[{"speaker":"operator","start_sec":1,"text":"Добрый день"},{"speaker":"client","start_sec":4,"text":"Хочу на УЗИ"}]}
        ```
      RAW
      parsed = described_class.parse_structured(fenced_valid)
      expect(parsed).to include(
        'text' => "[00:01] Сотрудник: Добрый день\n[00:04] Клиент: Хочу на УЗИ",
        'outcome' => 'booked',
        'summary' => 'Пациент записался.',
        'topics' => ['УЗИ']
      )

      fenced_empty = "```json\n{\"summary\":\"\",\"outcome\":\"no_answer\",\"topics\":[],\"transcript_items\":[]}\n```"
      expect(described_class.parse_structured(fenced_empty)).to be_nil
      expect(described_class.parse(fenced_empty)).to include('text' => '', 'invalid_json' => true)
    end

    it 'never leaks raw JSON objects, arrays, code fences, or segment-level JSON blobs as transcript text' do
      prose_fenced = "Here is the transcript:\n```json\n" \
                     '{"summary":"x","outcome":"booked","topics":[],"transcript_items":[{"speaker":"operator","start_sec":0,"text":"Алло"}]}' \
                     "\n```"
      segment_fenced = '{"summary":"Ок","outcome":"consultation","topics":[],' \
                       '"transcript_items":[{"speaker":"operator","start_sec":0,"text":"```json {\"nested\":1} ```"}]}'
      corrupted_samples = [
        '{"segments":[{"id":0,"text":"Алло"}]}',
        '{"transcript":"Алло, здравствуйте"}',
        "```json\n{\"segments\":[{\"text\":\"Алло\"}]}\n```",
        prose_fenced,
        "```json\n{\"summary\":\"truncated",
        '[{"speaker":"operator","start_sec":0,"text":"Алло"}]',
        segment_fenced
      ]

      corrupted_samples.each do |raw|
        expect(described_class.parse_structured(raw)).to be_nil
        parsed = described_class.parse(raw)
        expect(parsed).to include('text' => '', 'transcript_items' => [], 'invalid_json' => true)
        expect(Telephony::CallTranscriptValidator.physical_violation(raw)).to include('reason' => 'raw_json_artifact')
        expect(Telephony::CallTranscriptValidator.physical_violation(parsed)).to include('reason' => 'raw_json_artifact')
      end
    end

    it 'rejects raw JSON and code fences inside individual segment texts in CallTranscriptValidator' do
      top_level_violation = Telephony::CallTranscriptValidator.physical_violation(
        { 'text' => "```json\n{\"transcript\":\"hello\"}\n```", 'transcript_items' => [] }
      )
      expect(top_level_violation).to eq('reason' => 'raw_json_artifact', 'stats' => { 'source' => 'text' })

      segment_violation = Telephony::CallTranscriptValidator.physical_violation(
        {
          'text' => '[00:01] Сотрудник: Добрый день',
          'transcript_items' => [
            { 'speaker' => 'operator', 'start_sec' => 1, 'text' => '{"segments":[{"text":"Добрый день"}]}' }
          ]
        }
      )
      expect(segment_violation).to eq('reason' => 'raw_json_artifact', 'stats' => { 'source' => 'segment_text' })
    end

    it 'maps caller/callee speaker and channel roles accurately for inbound vs outbound calls' do
      payload = {
        summary: 'Уточнение визита.',
        outcome: 'consultation',
        topics: ['визит'],
        transcript_items: [
          { speaker: 'caller', start_sec: 1, text: 'Здравствуйте, звоню из клиники' },
          { speaker: 'callee', start_sec: 5, text: 'Алло, слушаю вас' }
        ]
      }.to_json

      outbound = described_class.parse(payload, direction: 'outbound')
      expect(outbound).to include(
        'text' => "[00:01] Сотрудник: Здравствуйте, звоню из клиники\n[00:05] Клиент: Алло, слушаю вас"
      )
      expect(outbound['transcript_items'].pluck('speaker')).to eq(%w[operator client])

      inbound = described_class.parse(payload, direction: 'inbound')
      expect(inbound['transcript_items'].pluck('speaker')).to eq(%w[client operator])

      channel_meta = { 'channel_map' => { 'channel_1' => 'caller', 'channel_2' => 'callee' } }
      expect(Telephony::CallTranscriptValidator.explicit_channel_roles(channel_meta, direction: 'outbound')).to eq(%w[operator client])
      expect(Telephony::CallTranscriptValidator.explicit_channel_roles(channel_meta, direction: 'inbound')).to eq(%w[client operator])
      expect(Telephony::CallTranscriptValidator.channel_role_label(channel_meta, 0, default: 'Client', direction: 'outbound')).to eq('Operator')
      expect(Telephony::CallTranscriptValidator.channel_role_label(channel_meta, 1, default: 'Operator', direction: 'outbound')).to eq('Client')
    end

    it 'maintains 100% parity on embedded JSON, Unicode keys, truncated JSON, and benign bracketed speech' do
      artifacts = [
        '{"реплика":"Здравствуйте"} Да',
        'Да {"реплика":"Здравствуйте"} спасибо',
        'Результат: {"реплика":"Здравствуйте"}',
        '["Добрый день"] Да',
        'Да ["Добрый день","Спасибо"] спасибо',
        'Ответ модели: ["Добрый день","Спасибо"]',
        'Ответ модели: []',
        'Текст: {}',
        '{"summary":"truncated',
        'Результат: {"реплика',
        'Результат: {',
        '["Добрый день',
        'Ответ модели: ["Добрый день',
        'Ответ: [{"text":"Алло"',
        'Ответ: ['
      ]
      expect(artifacts.all? { |s| Telephony::CallTranscriptSchema.raw_json_artifact?(s) }).to be(true)

      utterance_wrappers = artifacts.map do |sample|
        { summary: 'Ок', outcome: 'consultation', topics: [],
          transcript_items: [{ speaker: 'operator', start_sec: 1, text: sample }] }.to_json
      end
      expect(utterance_wrappers.all? { |raw| described_class.parse_structured(raw).nil? }).to be(true)
      expect(utterance_wrappers.all? { |raw| described_class.parse(raw)['invalid_json'] == true }).to be(true)

      benign = [
        '{пауза} Да, подтверждаю.',
        'Да, {пауза} подтверждаю.',
        'Да, подтверждаю {пауза}',
        '[смех] Хорошо',
        'Хорошо, [пауза] подтверждаю',
        'Подтверждаю [неразборчиво]',
        '[00:01] Сотрудник: {пауза} Да, подтверждаю.',
        '[1,5 сек] Да, слушаю'
      ]
      expect(benign.none? { |s| Telephony::CallTranscriptSchema.raw_json_artifact?(s) }).to be(true)

      clean_structured = {
        summary: 'Пациент подтвердил приём.',
        outcome: 'booked',
        topics: ['запись'],
        transcript_items: [{ speaker: 'client', start_sec: 2, text: '{пауза} Да, подтверждаю.' }]
      }.to_json
      expect(described_class.parse_structured(clean_structured)).to include('text' => '[00:02] Клиент: {пауза} Да, подтверждаю.')
    end

    it 'flags raw JSON in native STT segments before filtering instead of silently dropping corrupted turns' do
      segments = [
        { 'start' => 0.0, 'end' => 1.0, 'text' => 'Здравствуйте' },
        { 'start' => 1.5, 'end' => 3.0, 'text' => '{"segments":[]}' }
      ]
      expect(described_class.raw_segments_artifact?(segments)).to be(true)
      expect(described_class.from_segments(segments)).to eq([])
    end

    it 'detects double-encoded JSON fragments and float/scientific numeric arrays in parity with JS guard' do
      double_encoded = "Ответ модели: #{JSON.generate(JSON.generate({ 'текст' => 'Здравствуйте' }))}"
      unicode_escaped = 'Ответ: "{\"\\u0442\\u0435\\u043a\\u0441\\u0442\":\"\\u0414\\u0430\"}"'
      escaped_segments = 'Префикс {\"segments\":[]}'
      numeric_arrays = ['Ответ: [0.8,1e-3]', '[-1.5, 2.0e+2]', '[1e-3]', '[0.8]', '[-42]']

      ([double_encoded, unicode_escaped, escaped_segments] + numeric_arrays).each do |sample|
        expect(Telephony::CallTranscriptSchema.raw_json_artifact?(sample)).to be(true)
        structured = {
          summary: 'Резюме.', outcome: 'other', topics: [],
          transcript_items: [{ speaker: 'operator', start_sec: 1, text: sample }]
        }.to_json
        expect(described_class.parse_structured(structured)).to be_nil
      end

      ['{пауза} Алло', '[пауза] Алло', '[1,5 сек] Да, слушаю', 'Клиент сказал: "Алло"'].each do |benign|
        expect(Telephony::CallTranscriptSchema.raw_json_artifact?(benign)).to be(false)
      end
    end

    it 'keeps parse_structured strict while recovering clean legacy arrays and containers with call direction on read' do
      legacy_array = '[{"speaker":"caller","start_sec":0,"text":"Алло"},{"speaker":"callee","start_sec":2,"text":"Слушаю"}]'
      expect(described_class.parse_structured(legacy_array)).to be_nil

      inbound_msg = described_class.sanitize_message_data({ 'transcript' => legacy_array }, fallback_direction: 'inbound')
      expect(inbound_msg['transcript']).to eq("[00:00] Клиент: Алло
[00:02] Сотрудник: Слушаю")
      expect(inbound_msg['transcript_corrupted']).to be_nil

      outbound_msg = described_class.sanitize_message_data(
        { 'transcript' => legacy_array, 'call_direction' => 'outbound' },
        fallback_direction: 'inbound'
      )
      expect(outbound_msg['transcript']).to eq("[00:00] Сотрудник: Алло
[00:02] Клиент: Слушаю")

      camel_container = {
        transcriptItems: [{ speaker: 'ai', startSec: 1, text: 'Здравствуйте!' }],
        summary: 'Короткий итог',
        topics: ['запись', '{"raw":1}']
      }.to_json
      recovered = described_class.sanitize_transcription_hash({ 'text' => camel_container }, direction: 'outbound')
      expect(recovered).to include(
        'text' => '[00:01] AI-агент: Здравствуйте!',
        'summary' => 'Короткий итог',
        'topics' => ['запись']
      )
      expect(recovered['transcript_corrupted']).to be_nil

      poisoned_legacy = '[{"speaker":"caller","start_sec":0,"text":"Ответ: [0.8,1e-3]"}]'
      corrupted = described_class.sanitize_message_data({ 'transcript' => poisoned_legacy })
      expect(corrupted).to include('transcript' => '', 'transcript_corrupted' => true)
    end

    it 'passes through scalar recording and ai_voice fields without raising TypeError' do
      msg_data = { 'recording' => 'yes', 'ai_voice' => 'disabled', 'note' => 'plain' }
      expect(described_class.sanitize_message_data(msg_data)).to eq(msg_data)

      call_meta = { 'recording' => 'none', 'ai_voice' => 'off', 'summary' => 'Обычный итог' }
      expect(described_class.sanitize_call_metadata(call_meta)).to eq(call_meta)

      conv_attrs = { 'recording' => 'yes', 'ai_voice' => 'disabled', 'summary' => '{"segments":[]}' }
      expect(described_class.sanitize_conversation_attributes(conv_attrs)).to eq(
        'recording' => 'yes', 'ai_voice' => 'disabled', 'summary' => ''
      )
    end

    it 'preserves normal AI dialog normalized from Captain JSON while stripping internal raw_text' do
      caller_turn = { 'speaker' => 'caller', 'text' => 'Алло', 'final' => true }
      ai_turn = Telephony::AiVoice::TranscriptItemNormalizer.call(
        'speaker' => 'ai', 'text' => '{"response":"Добрый день"}', 'final' => true
      )
      expect(ai_turn).to include('text' => 'Добрый день', 'raw_text' => '{"response":"Добрый день"}')

      cleaned = described_class.sanitize_call_metadata(
        { 'ai_voice' => { 'enabled' => true, 'transcript' => { 'final_items' => [caller_turn, ai_turn] } } }
      )
      final_items = cleaned.dig('ai_voice', 'transcript', 'final_items')
      expect(final_items.pluck('text')).to eq(['Алло', 'Добрый день'])
      expect(cleaned.dig('ai_voice', 'transcript', 'transcript_corrupted')).to be_nil
      expect(final_items.any? { |item| item.key?('raw_text') || item.key?('structured_response') }).to be(false)
      expect(cleaned.to_json).not_to include('raw_text', '{"response"')
    end

    it 'marks malformed legacy items with boolean/non-numeric start_sec as corrupted without NoMethodError and preserves startSec=65 parity' do
      malformed_samples = [
        '{"items":[{"speaker":"caller","start_sec":true,"text":"Алло"}]}',
        '{"items":[{"speaker":"caller","start_sec":false,"text":"Алло"}]}',
        '{"items":[{"speaker":"caller","start_sec":{},"text":"Алло"}]}',
        '{"items":[{"speaker":"caller","start_sec":-2,"text":"Алло"}]}'
      ]
      malformed_samples.each do |sample|
        msg_data = described_class.sanitize_message_data({ 'transcript' => sample })
        expect(msg_data).to include('transcript' => '', 'transcript_corrupted' => true)
        expect(described_class.parse(sample)).to include('text' => '', 'transcript_items' => [], 'invalid_json' => true)
      end

      items_65 = '{"items":[{"speaker":"caller","startSec":65,"text":"Алло"}]}'
      segments_65 = '{"segments":[{"speaker":"caller","startSec":65,"text":"Алло"}]}'
      expect(described_class.sanitize_message_data({ 'transcript' => items_65 })['transcript']).to eq('[01:05] Клиент: Алло')
      expect(described_class.sanitize_message_data({ 'transcript' => segments_65 })['transcript']).to eq('[01:05] Клиент: Алло')
      expect(
        described_class.sanitize_message_data({ 'transcript' => items_65, 'call_direction' => 'outbound' })['transcript']
      ).to eq('[01:05] Сотрудник: Алло')

      structured_no_answer = { summary: 'Не ответил.', outcome: 'no_answer', topics: [], transcript_items: [] }.to_json
      expect(described_class.sanitize_transcription_hash({ 'text' => structured_no_answer })).to eq(
        'text' => '', 'summary' => 'Не ответил.'
      )
      expect(described_class.parse(structured_no_answer)).to include(
        'text' => '', 'summary' => 'Не ответил.', 'outcome' => 'no_answer', 'transcript_items' => []
      )
    end
  end
end

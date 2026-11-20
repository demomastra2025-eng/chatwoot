# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Telephony::CallTranscript do
  def write_test_wav(path, duration_seconds:, channel_amplitudes:)
    data = pcm_frames(duration_seconds, channel_amplitudes, 8000)
    ch = channel_amplitudes.size
    header = ['RIFF', 36 + data.bytesize, 'WAVE', 'fmt ', 16, 1, ch, 8000, 8000 * ch * 2, ch * 2, 16, 'data', data.bytesize].pack('A4VA4A4VvvVVvvA4V')
    File.binwrite(path, header + data)
  end

  def pcm_frames(duration_seconds, channel_amplitudes, rate)
    total = (duration_seconds * rate).round
    unit = Array.new([rate, total].min) do |i|
      wave = Math.sin((2.0 * Math::PI * 400.0 * i) / rate)
      channel_amplitudes.map { |amp| (amp * wave).round }
    end.flatten.pack('s<*')
    (unit * ((total / rate) + 2)).byteslice(0, total * channel_amplitudes.size * 2)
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

  describe '.analyze_audio and .physical_violation' do
    it 'detects near-silent 3.66s stereo and mono recordings without speech activity' do
      Tempfile.create(['silent-stereo', '.wav']) do |stereo|
        write_test_wav(stereo.path, duration_seconds: 3.66, channel_amplitudes: [45, 0])
        analysis = described_class.analyze_audio(stereo.path)

        expect(analysis).to include('inspected' => true, 'channels' => 2, 'speech_detected' => false, 'speech_seconds' => 0.0)
        expect(analysis.dig('channel_stats', '1', 'rms_db')).to eq(-300.0)
      end

      Tempfile.create(['silent-mono', '.wav']) do |mono|
        write_test_wav(mono.path, duration_seconds: 3.66, channel_amplitudes: [45])
        expect(described_class.analyze_audio(mono.path)).to include('inspected' => true, 'channels' => 1, 'speech_detected' => false)
      end
    end

    it 'detects active speech on a short 2.5s recording with normal voice RMS' do
      Tempfile.create(['short-speech', '.wav']) do |wav|
        write_test_wav(wav.path, duration_seconds: 2.5, channel_amplitudes: [6000, 0])
        analysis = described_class.analyze_audio(wav.path)

        expect(analysis).to include('inspected' => true, 'speech_detected' => true)
        expect(analysis['speech_seconds']).to be >= 2.0
      end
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

    it 'accepts legitimate short and 45s dialogues within duration tolerance' do
      short_ok = described_class.parse({ items: [[0, 'cl', 'Алло, перезвоните пожалуйста']] }.to_json)
      expect(described_class.physical_violation(short_ok, duration_seconds: 2.5)).to be_nil

      long_items = [[1, 'op', 'Добрый день, клиника Интермедикал'], [8, 'cl', 'Здравствуйте, хочу записаться на УЗИ'],
                    [22, 'op', 'Есть окно завтра в пятнадцать тридцать'], [46, 'cl', 'Отлично, запишите меня пожалуйста']]
      long_ok = described_class.parse({ items: long_items }.to_json)
      expect(described_class.physical_violation(long_ok, duration_seconds: 45.0)).to be_nil
    end
  end
end

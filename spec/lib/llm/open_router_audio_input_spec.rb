require 'rails_helper'

RSpec.describe Llm::OpenRouterAudioInput do
  def build_stereo_clip(path, codec_args:, voiced: false)
    vol = voiced ? "volume='if(between(t,10,16),0.15,0.0005)':eval=frame" : 'volume=0.0005'
    filter = "[0:a]#{vol}[c0];[c0][1:a]amerge=inputs=2[a]"
    ok = system(
      'ffmpeg', '-y', '-hide_banner', '-loglevel', 'error',
      '-f', 'lavfi', '-i', 'sine=frequency=260:sample_rate=48000:duration=30',
      '-f', 'lavfi', '-i', 'anullsrc=r=48000:cl=mono:d=30',
      '-filter_complex', filter, '-map', '[a]', *codec_args, path
    )
    raise "ffmpeg clip build failed for #{path}" unless ok
  end

  def build_30min_streaming_webm(dir)
    sil_ogg = File.join(dir, 'sil30.ogg')
    voc_ogg = File.join(dir, 'voc30.ogg')
    build_stereo_clip(sil_ogg, codec_args: ['-c:a', 'libopus', '-b:a', '48k'])
    build_stereo_clip(voc_ogg, codec_args: ['-c:a', 'libopus', '-b:a', '48k'], voiced: true)
    ogg_list = File.join(dir, 'ogg.txt')
    File.write(ogg_list, (([sil_ogg] * 30) + [voc_ogg] + ([sil_ogg] * 29)).map { |p| "file '#{p}'\n" }.join)
    stream_webm = File.join(dir, 'stream-1800s.webm')
    File.open(stream_webm, 'wb') do |out|
      ok = system('ffmpeg', '-y', '-hide_banner', '-loglevel', 'error', '-f', 'concat', '-safe', '0',
                  '-i', ogg_list, '-c', 'copy', '-f', 'webm', 'pipe:1', out: out)
      raise 'webm stream build failed' unless ok
    end
    stream_webm
  end

  def build_30min_mp3(dir)
    sil_mp3 = File.join(dir, 'sil30.mp3')
    voc_mp3 = File.join(dir, 'voc30.mp3')
    build_stereo_clip(sil_mp3, codec_args: ['-ar', '16000', '-ac', '2', '-c:a', 'libmp3lame', '-b:a', '48k'])
    build_stereo_clip(voc_mp3, codec_args: ['-ar', '16000', '-ac', '2', '-c:a', 'libmp3lame', '-b:a', '48k'], voiced: true)
    mp3_list = File.join(dir, 'mp3.txt')
    File.write(mp3_list, (([sil_mp3] * 30) + [voc_mp3] + ([sil_mp3] * 29)).map { |p| "file '#{p}'\n" }.join)
    real_mp3 = File.join(dir, 'archive-1800s.mp3')
    ok = system('ffmpeg', '-y', '-hide_banner', '-loglevel', 'error', '-f', 'concat', '-safe', '0', '-i', mp3_list, '-c', 'copy', real_mp3)
    raise 'mp3 concat failed' unless ok

    real_mp3
  end

  it 'preserves both channels and scales timeout when converting unsupported stereo audio to WAV' do
    source = Tempfile.new(['stereo-call', '.aac'])
    source.write('fake audio')
    source.close
    destination = "#{source.path}.openrouter.wav"
    allow(described_class).to receive(:format_for).and_return('aac')
    allow(described_class).to receive(:ffmpeg_path).and_return('/usr/bin/ffmpeg')
    allow(Telephony::CallTranscript).to receive(:probe).with(source.path).and_return('channels' => 2, 'duration_seconds' => 600.0)
    expect(Telephony::SafeMediaSubprocess).to receive(:run) do |*args, **kwargs|
      expect(args.each_cons(2)).to include(['-ac', '2'], ['-f', 'wav'])
      expect(args.last).to eq("file:#{File.expand_path(destination)}")
      expect(kwargs).to eq(timeout_seconds: 60.0)
      File.binwrite(destination, 'fake WAV')
      ['', '', instance_double(Process::Status, success?: true)]
    end

    expect(described_class.normalize_for_chat(source.path)).to eq(destination)
  ensure
    FileUtils.rm_f(destination) if defined?(destination)
    source&.close!
  end

  it 'removes partial WAV output and raises NormalizationError when SafeMediaSubprocess times out' do
    source = Tempfile.new(['corrupt-call', '.webm'])
    source.write('corrupt webm')
    source.close
    destination = "#{source.path}.openrouter.wav"
    File.binwrite(destination, 'partial')
    allow(described_class).to receive(:format_for).and_return('webm')
    allow(described_class).to receive(:ffmpeg_path).and_return('/usr/bin/ffmpeg')
    allow(Telephony::CallTranscript).to receive(:probe).with(source.path).and_return({})
    allow(Telephony::SafeMediaSubprocess).to receive(:run).and_return([nil, nil, nil])

    expect { described_class.normalize_for_chat(source.path) }
      .to raise_error(described_class::NormalizationError, /normalization failed/i)
    expect(File.exist?(destination)).to be(false)
  ensure
    FileUtils.rm_f(destination) if defined?(destination)
    source&.close!
  end

  it 'removes partial .openrouter.wav in ensure and reaps ffmpeg when Interrupt arrives mid-transcode' do
    Dir.mktmpdir('case977-interrupt') do |dir|
      source = File.join(dir, 'recording.webm')
      build_stereo_clip(source, codec_args: ['-c:a', 'libopus', '-b:a', '48k'], voiced: true)
      destination = "#{source}.openrouter.wav"
      File.binwrite(destination, 'pre-existing-partial-bytes')
      spawned_pid = nil
      allow(Process).to(receive(:spawn).and_wrap_original do |orig, *args, **kwargs|
        pid = orig.call(*args, **kwargs)
        spawned_pid = pid if args.any? { |a| a.to_s.include?('ffmpeg') }
        pid
      end)
      allow(IO).to(receive(:select).and_wrap_original do |orig, *args|
        raise Interrupt, 'simulated Sidekiq::Shutdown' if spawned_pid

        orig.call(*args)
      end)

      expect { described_class.normalize_for_chat(source) }.to raise_error(Interrupt, /Sidekiq::Shutdown/)
      expect(File.exist?(destination)).to be(false)
      expect(Dir.glob(File.join(dir, '*.openrouter.wav'))).to eq([])
      expect(File.exist?("/proc/#{spawned_pid}/stat")).to be(false)
    end
  end

  it 'analyzes and normalizes real 30-minute (1800s) stereo MP3 and headerless streaming 48kHz WebM without timeout' do
    Dir.mktmpdir('case977-30min') do |dir|
      real_mp3 = build_30min_mp3(dir)
      stream_webm = build_30min_streaming_webm(dir)
      expect(Telephony::CallTranscript.probe(stream_webm)).to include('channels' => 2)
      expect(Telephony::CallTranscript.probe(stream_webm)['duration_seconds']).to be_nil

      mp3_analysis = Telephony::AudioActivityAnalyzer.analyze(real_mp3)
      webm_analysis = Telephony::AudioActivityAnalyzer.analyze(stream_webm)
      wav_path = described_class.normalize_for_chat(stream_webm)
      wav_probe = Telephony::CallTranscript.probe(wav_path)

      expect(mp3_analysis.values_at('inspected', 'channels', 'speech_detected')).to eq([true, 2, true])
      expect([mp3_analysis['duration_seconds'] >= 1800.0, mp3_analysis.dig('channel_stats', '0', 'active'),
              mp3_analysis.dig('channel_stats', '1', 'active')]).to eq([true, true, false])
      expect([webm_analysis['inspected'], webm_analysis['channels'], webm_analysis['duration_seconds'] >= 1800.0,
              webm_analysis.dig('channel_stats', '0', 'active'),
              webm_analysis.dig('channel_stats', '1', 'active')]).to eq([true, 2, true, true, false])
      expect([File.exist?(wav_path), wav_probe['channels'], wav_probe['duration_seconds'].to_f >= 1800.0]).to eq([true, 2, true])
    end
  end
end

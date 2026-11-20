require 'rails_helper'

RSpec.describe Llm::OpenRouterAudioInput do
  it 'preserves both channels when converting unsupported stereo audio to WAV via SafeMediaSubprocess' do
    source = Tempfile.new(['stereo-call', '.aac'])
    source.write('fake audio')
    source.close
    destination = "#{source.path}.openrouter.wav"
    allow(described_class).to receive(:format_for).and_return('aac')
    allow(described_class).to receive(:ffmpeg_path).and_return('/usr/bin/ffmpeg')
    allow(Telephony::CallTranscript).to receive(:probe).with(source.path).and_return('channels' => 2)
    expect(Telephony::SafeMediaSubprocess).to receive(:run) do |*args, **kwargs|
      expect(args.each_cons(2)).to include(['-ac', '2'])
      expect(kwargs).to eq(timeout_seconds: 30.0)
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
end

# frozen_string_literal: true

require 'spec_helper'

module Telephony
end

module Telephony::Wazo
end
require_relative '../../../../app/services/telephony/wazo/congestion_noanswer_remediation'

RSpec.describe Telephony::Wazo::CongestionNoanswerRemediation do
  # Pinned live source: /usr/share/wazo-asterisk-config/dialplan/extensions_lib_outcall.conf
  # before SHA256: 88f309f72c7d493757f34ce476e4b89099c876e01208107a966b4b08ec1c3331
  # after SHA256: 06458976643f7774d42f3794a304566b4ee7ff30ea11c16926817dbcfca4bd75
  let(:source) do
    <<~DIALPLAN
      [outcall]
      exten = NOANSWER,1,Hangup()
      exten = BUSY,1,Playback(busy-call)
      same  =      n,Hangup()
      exten = CONGESTION,1,Goto(redial,1)
      exten = CHANUNAVAIL,1,Goto(redial,1)
      exten = redial,1,Set(TRUNKINDEX=$[${TRUNKINDEX} + 1])
      same  =        n,GotoIf(${WAZO_INTERFACE${TRUNKINDEX}}?dial,1)
      same  =        n,Playback(congestion-call)
      same  =        n,Hangup()
      exten = i,1,Playback(user-invalid)
      same  =   n,Hangup()
    DIALPLAN
  end
  let(:plan) { described_class.plan(source, expected_sha256: Digest::SHA256.hexdigest(source)) }

  it 'adds noanswer only to congestion Playback, leaving Dial and answered calls untouched' do
    expect(plan['after']).to eq(source.sub('Playback(congestion-call)', 'Playback(congestion-call,noanswer)'))
    expect(described_class.render(source, plan)).to eq(plan['after'])
    expect(described_class.render(plan['after'], plan)).to eq(plan['after'])
    expect(described_class.render(plan['after'], plan, rollback: true)).to eq(source)
  end

  it 'rejects stale evidence, missing or ambiguous source, and drift on apply or rollback' do
    expect { described_class.plan(source, expected_sha256: 'stale') }.to raise_error(/changed/)
    ['', source * 2].each do |bad|
      expect { described_class.plan(bad, expected_sha256: Digest::SHA256.hexdigest(bad)) }.to raise_error(/exactly one/)
    end
    expect { described_class.render('changed', plan) }.to raise_error(/drift/)
    expect { described_class.render('changed', plan, rollback: true) }.to raise_error(/drift/)
  end
end

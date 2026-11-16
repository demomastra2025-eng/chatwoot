# frozen_string_literal: true

require 'spec_helper'

module Telephony
end

module Telephony::Wazo
end
require_relative '../../../../app/services/telephony/wazo/congestion_noanswer_remediation'

RSpec.describe Telephony::Wazo::CongestionNoanswerRemediation do
  let(:source) { "[test-outcall]\n same => n,Playback(congestion-call)\n same => n,Hangup()\n" }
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

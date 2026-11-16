# frozen_string_literal: true

require 'digest'

# Transform a reviewed Wazo dialplan source snapshot; never access live files.
class Telephony::Wazo::CongestionNoanswerRemediation
  BEFORE = 'Playback(congestion-call)'
  AFTER = 'Playback(congestion-call,noanswer)'

  def self.plan(source, expected_sha256:)
    raise 'Dialplan source changed' unless Digest::SHA256.hexdigest(source) == expected_sha256
    raise 'Expected exactly one congestion Playback' unless source.scan(BEFORE).size == 1

    { 'before' => source, 'after' => source.sub(BEFORE, AFTER) }
  end

  def self.render(current, plan, rollback: false)
    before, after = plan.values_at('before', 'after')
    raise 'Invalid dialplan delta' unless before.scan(BEFORE).size == 1 && after == before.sub(BEFORE, AFTER)
    raise 'Dialplan drift' unless [before, after].include?(current)

    rollback ? before : after
  end
end

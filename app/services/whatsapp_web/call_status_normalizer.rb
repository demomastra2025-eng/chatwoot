module WhatsappWeb::CallStatusNormalizer
  extend self

  STATUS_MAP = {
    'offer' => 'ringing', 'offer_notice' => 'ringing', 'ringing' => 'ringing',
    'accept' => 'in-progress', 'accepted' => 'in-progress', 'connected' => 'in-progress',
    'in-progress' => 'in-progress', 'in_progress' => 'in-progress',
    'reject' => 'no-answer', 'rejected' => 'no-answer', 'declined' => 'no-answer',
    'timeout' => 'no-answer', 'timed_out' => 'no-answer', 'timedout' => 'no-answer',
    'missed' => 'no-answer', 'no-answer' => 'no-answer', 'no_answer' => 'no-answer',
    'unanswered' => 'no-answer', 'busy' => 'no-answer',
    'terminate' => 'completed', 'terminated' => 'completed', 'completed' => 'completed',
    'ended' => 'completed', 'end' => 'completed', 'hangup' => 'completed', 'hungup' => 'completed',
    'close' => 'completed', 'closed' => 'completed', 'leave' => 'completed', 'left' => 'completed',
    'failed' => 'failed', 'fail' => 'failed', 'error' => 'failed',
    'cancelled' => 'failed', 'canceled' => 'failed', 'cancel' => 'failed',
    'aborted' => 'failed', 'abort' => 'failed', 'dropped' => 'failed',
    'unreachable' => 'failed', 'unavailable' => 'failed'
  }.freeze
  TERMINAL_STATUSES = %w[completed no-answer failed].freeze
  STATUS_RANK = { 'ringing' => 1, 'in-progress' => 2, 'completed' => 3, 'no-answer' => 3, 'failed' => 3 }.freeze

  def normalize(payload)
    primary = STATUS_MAP[payload[:status].to_s.strip.downcase]
    reason = STATUS_MAP[extract_reason(payload)]
    primary == 'completed' && reason.in?(%w[no-answer failed]) ? reason : (primary || reason)
  end

  def rank(status) = STATUS_RANK.fetch(status.to_s, 0)
  def terminal?(status) = TERMINAL_STATUSES.include?(status.to_s)
  def normalize_epoch(number) = number > 9_999_999_999 ? number / 1000 : number

  def existing_call_rank(call_id:, msg_data:, conv_attrs:)
    same_call = conv_attrs['call_source_id'] == call_id
    return 3 if call_ended?(msg_data, conv_attrs, same_call)

    statuses = [msg_data['status']]
    statuses << conv_attrs['call_status'] if same_call
    statuses.filter_map { |st| rank(st) if st.present? }.max || 0
  end

  def resolve_stale_state(ctx, now:, ringing_timeout:, in_progress_timeout:)
    return resolved_ended_state(ctx) if ctx[:ended_at].present?
    return ringing_timeout_state(ctx[:anchor], now, ringing_timeout) if expired_window?(ctx[:status], 'ringing', ctx[:anchor], now - ringing_timeout)
    return in_progress_timeout_state(now) if expired_window?(ctx[:status], 'in-progress', ctx[:activity], now - in_progress_timeout)

    nil
  end

  def explicit_outgoing?(payload)
    bool = ActiveModel::Type::Boolean.new
    bool.cast(payload[:fromMe]) || bool.cast(payload[:outgoing]) ||
      bool.cast(payload[:isOutgoing]) || payload[:direction].to_s == 'outgoing'
  end

  def extract_duration(payload)
    value = payload[:duration] || payload[:callDuration] || payload[:durationSeconds]
    value.to_i if value.present?
  end

  def extract_event_time(payload)
    [payload[:timestamp], payload[:t], payload[:date], payload[:eventTime], payload[:messageTimestamp]]
      .filter_map { |val| parse_time(val) }.first || Time.current
  end

  def parse_time(value)
    return if value.blank?
    return Time.zone.at(normalize_epoch(value.to_i)) if value.is_a?(Numeric) || value.to_s.match?(/\A\d+\z/)

    Time.zone.parse(value.to_s)
  rescue ArgumentError, TypeError
    nil
  end

  private

  def extract_reason(payload) = (payload[:reason] || payload[:endReason] || payload[:terminateReason]).to_s.strip.downcase
  def call_ended?(msg_data, conv_attrs, same_call) = msg_data.dig('meta', 'ended_at').present? || (same_call && conv_attrs['call_ended_at'].present?)
  def expired_window?(status, target, timestamp, cutoff) = status == target && timestamp.present? && timestamp <= cutoff
  def in_progress_timeout_state(now) = { status: 'failed', ended_at: now.to_i, duration: nil, reason: 'in_progress_timeout' }

  def resolved_ended_state(ctx)
    started = ctx[:started_at]
    computed_duration = ctx[:duration].presence || ([ctx[:ended_at].to_i - started.to_i, 0].max if started.present?)
    { status: started.present? ? 'completed' : 'no-answer', ended_at: ctx[:ended_at].to_i,
      duration: computed_duration, reason: 'ended_status_reconciled' }
  end

  def ringing_timeout_state(anchor, now, ringing_timeout)
    { status: 'no-answer', ended_at: [anchor.to_i + ringing_timeout.to_i, now.to_i].min, duration: nil, reason: 'ringing_timeout' }
  end
end

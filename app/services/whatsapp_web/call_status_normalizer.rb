module WhatsappWeb::CallStatusNormalizer
  extend self

  STATUS_GROUPS = {
    'ringing' => %w[offer offer_notice ringing],
    'in-progress' => %w[accept accepted connected active ongoing in-progress in_progress],
    'no-answer' => %w[reject rejected decline declined timeout timed_out timedout missed no-answer no_answer unanswered busy],
    'completed' => %w[terminate terminated completed complete ended end hangup hungup close closed leave left],
    'failed' => %w[failed fail error cancelled canceled cancel aborted abort dropped unreachable unavailable]
  }.freeze
  STATUS_MAP = STATUS_GROUPS.each_with_object({}) { |(norm, keys), map| keys.each { |k| map[k] = norm } }.freeze
  ACTIVE_STATUSES = %w[ringing in-progress].freeze
  TERMINAL_STATUSES = %w[completed no-answer failed].freeze
  STATUS_RANK = { 'ringing' => 1, 'in-progress' => 2, 'completed' => 3, 'no-answer' => 3, 'failed' => 3 }.freeze

  def normalize(payload)
    primary = STATUS_MAP[payload[:status].to_s.strip.downcase]
    reason = STATUS_MAP[extract_reason(payload)]
    primary == 'completed' && reason.in?(%w[no-answer failed]) ? reason : (primary || reason)
  end

  def rank(status) = STATUS_RANK.fetch(status.to_s, 0)
  def active?(status) = ACTIVE_STATUSES.include?(status.to_s)
  def terminal?(status) = TERMINAL_STATUSES.include?(status.to_s)
  def normalize_epoch(number) = number > 9_999_999_999 ? number / 1000 : number
  def parse_epoch(value) = (ep = first_epoch(value)) ? Time.zone.at(ep) : nil

  def message_call_order_key(message, status_override: nil)
    data = message.content_attributes.to_h['data'].to_h
    meta = data['meta'].to_h
    origin = first_epoch(meta['ringing_at'], meta['created_at'], meta['started_at'], meta['ended_at']) || message.created_at.to_i
    call_order_tuple(origin, first_epoch(meta['started_at']), status_override || data['status'])
  end

  def header_call_order_key(conv_attrs, header_message = nil)
    conv_meta = conv_attrs['meta'].to_h
    msg_data = extract_message_data(header_message)
    msg_meta = msg_data['meta'].to_h
    origin = header_origin_epoch(conv_attrs, conv_meta, msg_meta) || header_message&.created_at&.to_i || 0
    started = first_epoch(conv_attrs['call_started_at'], conv_meta['started_at'], msg_meta['started_at'])
    call_order_tuple(origin, started, conv_attrs['call_status'].presence || msg_data['status'])
  end

  def event_call_order_key(event_timestamp:, status:, message: nil)
    ts = normalize_epoch(event_timestamp.to_i)
    return call_order_tuple(ts, nil, status) if message.blank?

    key = message_call_order_key(message, status_override: status)
    status == 'in-progress' ? [key[0], [key[1], ts].max, key[2]] : key
  end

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

  def extract_reason(payload)
    payload.values_at(:reason, :endReason, :terminateReason, :terminationReason, :callEndReason, :outcome).find(&:present?).to_s.strip.downcase
  end

  def extract_message_data(message) = message ? message.content_attributes.to_h['data'].to_h : {}
  def first_epoch(*values) = values.filter_map { |val| normalize_epoch(val.to_i) if val.present? }.find(&:positive?)

  def header_origin_epoch(conv_attrs, conv_meta, msg_meta)
    first_epoch(msg_meta['ringing_at'], msg_meta['created_at'], conv_meta['initiated_at'], conv_attrs['call_started_at'],
                conv_meta['started_at'], msg_meta['started_at'], conv_attrs['call_ended_at'], conv_meta['ended_at'], msg_meta['ended_at'])
  end

  def call_order_tuple(origin, started, status) = [origin, [origin, started.to_i].max, active?(status) ? 1 : 0]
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

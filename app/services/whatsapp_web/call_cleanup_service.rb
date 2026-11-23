class WhatsappWeb::CallCleanupService
  DEFAULT_RINGING_TIMEOUT = 150.seconds
  DEFAULT_IN_PROGRESS_TIMEOUT = 2.hours
  RECENT_MESSAGE_LOOKBACK = 24.hours
  ACTIVE_STATUSES = %w[ringing in-progress].freeze

  def self.ringing_timeout = env_duration('WHATSAPP_WEB_CALL_RINGING_TIMEOUT_SECONDS', DEFAULT_RINGING_TIMEOUT)
  def self.in_progress_timeout = env_duration('WHATSAPP_WEB_CALL_IN_PROGRESS_TIMEOUT_SECONDS', DEFAULT_IN_PROGRESS_TIMEOUT)
  def self.env_duration(key, fallback) = (sec = ENV.fetch(key, nil).to_i).positive? ? sec.seconds : fallback

  def initialize(apply: false, conversation_ids: nil, call_id: nil, **options)
    bool = ActiveModel::Type::Boolean.new
    @apply = bool.cast(apply) == true
    @conversation_ids = parse_ids(conversation_ids)
    @call_id = call_id.to_s.strip.presence
    @include_historical_messages = bool.cast(options[:include_historical_messages]) == true
    @ringing_timeout = options.fetch(:ringing_timeout, self.class.ringing_timeout)
    @in_progress_timeout = options.fetch(:in_progress_timeout, self.class.in_progress_timeout)
    @now = options.fetch(:now, Time.current)
  end

  def perform
    summary = initial_summary
    candidate_conversations.find_each { |conversation| reconcile_conversation(conversation, summary) }
    summary
  end

  private

  attr_reader :apply, :conversation_ids, :call_id, :include_historical_messages, :ringing_timeout, :in_progress_timeout, :now

  def initial_summary
    { mode: apply ? 'apply' : 'dry_run', evaluated_at: now.utc.iso8601,
      ringing_timeout_seconds: ringing_timeout.to_i, in_progress_timeout_seconds: in_progress_timeout.to_i,
      conversations_scanned: 0, conversations_transitioned: 0, messages_transitioned: 0,
      conversation_transitions_by_reason: Hash.new(0), message_transitions_by_reason: Hash.new(0),
      conversation_ids: [], message_ids: [] }
  end

  def candidate_conversations
    return Conversation.where(id: conversation_ids) if conversation_ids.present?

    inbox_ids = Inbox.where(channel_type: 'Channel::WhatsappWeb').select(:id)
    Conversation.where(id: active_call_conversation_ids(inbox_ids) | active_voice_message_conversation_ids(inbox_ids))
  end

  def active_call_conversation_ids(inbox_ids)
    scope = Conversation.where(inbox_id: inbox_ids).where("additional_attributes ->> 'call_provider' = 'whatsapp_web'")
                        .where("additional_attributes ->> 'call_status' IN (?)", ACTIVE_STATUSES)
    scope = scope.where("additional_attributes ->> 'call_source_id' = ?", call_id) if call_id.present?
    scope.pluck(:id)
  end

  def active_voice_message_conversation_ids(inbox_ids)
    scope = Message.voice_calls.where(inbox_id: inbox_ids)
    scope = scope.where(source_id: call_id) if call_id.present?
    scope = scope.where('created_at >= ?', now - RECENT_MESSAGE_LOOKBACK) unless include_historical_messages || call_id.present?
    ids = []
    scope.find_each { |msg| ids << msg.conversation_id if whatsapp_web_active_message?(msg) }
    ids.uniq
  end

  def reconcile_conversation(conversation, summary)
    summary[:conversations_scanned] += 1
    return reconcile_conversation_dry_run(conversation, summary) unless apply

    (conversation.changed? ? conversation.reload : conversation).with_lock { reconcile_locked_conversation!(conversation, summary) }
  end

  def reconcile_conversation_dry_run(conversation, summary)
    virtual_plans = {}
    whatsapp_web_voice_messages(conversation).each do |msg|
      next unless (plan = message_resolution_plan(msg))

      virtual_plans[msg.id] = plan
      record_summary(summary, :messages, msg.id, plan[:reason])
    end
    conv_plan = conversation_resolution_plan(conversation, virtual_plans)
    record_summary(summary, :conversations, conversation.id, conv_plan[:reason]) if conv_plan.present?
  end

  def reconcile_locked_conversation!(conversation, summary)
    whatsapp_web_voice_messages(conversation).each do |msg|
      next unless (plan = message_resolution_plan(msg))

      apply_message_plan!(msg, plan)
      record_summary(summary, :messages, msg.id, plan[:reason])
    end
    conv_plan = conversation_resolution_plan(conversation.reload, {})
    return if conv_plan.blank?

    conversation.update!(additional_attributes: conv_plan[:attrs])
    record_summary(summary, :conversations, conversation.id, conv_plan[:reason])
  end

  def message_resolution_plan(message)
    return if (call_id.present? && message.source_id != call_id) || !whatsapp_web_active_message?(message)

    resolve_state(message_state_context(message))
  end

  def message_state_context(message)
    data = message.content_attributes.to_h['data'].to_h
    meta = data['meta'].to_h
    { status: data['status'], started_at: meta['started_at'], ended_at: meta['ended_at'], duration: meta['duration'],
      anchor: parse_epoch(meta['ringing_at'] || meta['created_at']) || message.created_at,
      activity: [parse_epoch(meta['started_at'] || meta['created_at']), message.updated_at].compact.max }
  end

  def apply_message_plan!(message, plan)
    attrs = (message.content_attributes || {}).deep_dup
    data = (attrs['data'] || {}).deep_dup
    meta = (data['meta'] || {}).deep_dup.merge(stale_closure_meta(plan))
    meta['duration'] = plan[:duration] if plan[:duration].present?
    attrs['data'] = data.merge('status' => plan[:status], 'meta' => meta)
    message.update!(content_attributes: attrs)
  end

  def conversation_resolution_plan(conversation, virtual_plans)
    attrs = (conversation.additional_attributes || {}).deep_dup
    return unless active_whatsapp_web_conversation?(attrs)

    latest_msg = whatsapp_web_voice_messages(conversation).last
    return unless matching_target_call?(attrs, latest_msg)

    latest_msg ? plan_from_latest_message(attrs, latest_msg, virtual_plans[latest_msg.id]) : plan_from_conversation_attrs(conversation, attrs)
  end

  def active_whatsapp_web_conversation?(attrs) = attrs['call_provider'] == 'whatsapp_web' && ACTIVE_STATUSES.include?(attrs['call_status'])
  def matching_target_call?(attrs, latest_msg) = call_id.blank? || attrs['call_source_id'] == call_id || latest_msg&.source_id == call_id

  def plan_from_latest_message(attrs, latest_msg, virtual_plan)
    data = latest_msg.content_attributes.to_h['data'].to_h
    resolved = effective_message_outcome(data, virtual_plan)
    return unless WhatsappWeb::CallStatusNormalizer.terminal?(resolved[:status])

    { attrs: build_aligned_conv_attrs(attrs, latest_msg.source_id, data, resolved), reason: resolved[:reason] }
  end

  def effective_message_outcome(data, virtual_plan)
    meta = data['meta'].to_h
    return virtual_plan.merge(meta: meta) if virtual_plan.present?

    { status: data['status'], ended_at: meta['ended_at'] || now.to_i, duration: meta['duration'],
      reason: meta['stale_closed_reason'] || 'message_status_aligned', meta: meta }
  end

  def build_aligned_conv_attrs(attrs, source_id, data, resolved)
    meta = resolved[:meta]
    attrs.merge!('call_source_id' => source_id, 'call_status' => resolved[:status], 'call_ended_at' => resolved[:ended_at])
    attrs['call_direction'] = data['call_direction'] if data['call_direction'].present?
    sync_optional_call_timings!(attrs, meta['started_at'], resolved[:duration])
    attrs['meta'] = merged_conversation_meta(attrs['meta'], meta, resolved)
    attrs
  end

  def sync_optional_call_timings!(attrs, started_at, duration)
    started_at.present? ? attrs['call_started_at'] = started_at : attrs.delete('call_started_at')
    duration.present? ? attrs['call_duration'] = duration : attrs.delete('call_duration')
  end

  def merged_conversation_meta(existing_meta, msg_meta, resolved)
    existing_meta.to_h.except('started_at').merge(
      { 'initiated_at' => msg_meta['created_at'] || existing_meta.to_h['initiated_at'],
        'started_at' => msg_meta['started_at'] }.compact
    ).merge(stale_closure_meta(resolved))
  end

  def plan_from_conversation_attrs(conversation, attrs)
    plan = resolve_state(conversation_state_context(conversation, attrs))
    return if plan.blank?

    attrs['call_status'] = plan[:status]
    attrs['call_ended_at'] = plan[:ended_at]
    attrs['call_duration'] = plan[:duration] if plan[:duration].present?
    attrs['meta'] = attrs['meta'].to_h.merge(stale_closure_meta(plan))
    { attrs: attrs, reason: plan[:reason] }
  end

  def conversation_state_context(conversation, attrs)
    meta = attrs['meta'].to_h
    { status: attrs['call_status'], started_at: attrs['call_started_at'], ended_at: attrs['call_ended_at'],
      duration: attrs['call_duration'], anchor: parse_epoch(meta['initiated_at']) || conversation.updated_at,
      activity: [parse_epoch(attrs['call_started_at'] || meta['started_at']), conversation.updated_at].compact.max }
  end

  def stale_closure_meta(plan) = { 'ended_at' => plan[:ended_at], 'stale_closed_at' => now.to_i, 'stale_closed_reason' => plan[:reason] }
  def call_data(msg) = msg.content_attributes.to_h['data'].to_h
  def whatsapp_web_voice_messages(conv) = conv.messages.voice_calls.order(:id).select { |m| call_data(m)['provider'] == 'whatsapp_web' }
  def whatsapp_web_active_message?(msg) = (d = call_data(msg))['provider'] == 'whatsapp_web' && ACTIVE_STATUSES.include?(d['status'])

  def resolve_state(ctx)
    WhatsappWeb::CallStatusNormalizer.resolve_stale_state(ctx, now: now, ringing_timeout: ringing_timeout, in_progress_timeout: in_progress_timeout)
  end

  def record_summary(summary, kind, record_id, reason)
    prefix = kind == :messages ? :message : :conversation
    summary[:"#{prefix}s_transitioned"] += 1
    summary[:"#{prefix}_transitions_by_reason"][reason] += 1
    summary[:"#{prefix}_ids"] << record_id
  end

  def parse_epoch(value)
    return if value.blank?

    number = WhatsappWeb::CallStatusNormalizer.normalize_epoch(value.to_i)
    Time.zone.at(number) if number.positive?
  end

  def parse_ids(raw)
    Array(raw).flat_map { |entry| entry.to_s.split(',') }.filter_map { |val| val.strip.to_i if val.strip.match?(/\A\d+\z/) }.uniq
  end
end

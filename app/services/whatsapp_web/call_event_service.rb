class WhatsappWeb::CallEventService
  STATUS_MAP = WhatsappWeb::CallStatusNormalizer::STATUS_MAP
  TERMINAL_STATUSES = WhatsappWeb::CallStatusNormalizer::TERMINAL_STATUSES

  pattr_initialize [:channel!, :payload!]

  def perform
    return log_unmapped_status if call_id.blank? || normalized_status.blank?

    conversation = find_existing_call_conversation || resolve_new_call_conversation
    return if conversation.blank?

    schedule_ringing_cleanup(conversation) if persist_call_event!(conversation)
    conversation
  end

  private

  def persist_call_event!(conversation)
    transitioned_to_ringing = false
    (conversation.changed? ? conversation.reload : conversation).with_lock do
      message = conversation.messages.voice_calls.find_by(source_id: call_id)
      next if stale_status_transition?(conversation, message)

      sync_conversation!(conversation, message)
      sync_message!(conversation, message)
      transitioned_to_ringing = normalized_status == 'ringing'
    end
    transitioned_to_ringing
  end

  def find_existing_call_conversation
    existing_message = channel.inbox.messages.voice_calls.find_by(source_id: call_id)
    return existing_message.conversation if existing_message.present?

    channel.inbox.conversations.where("additional_attributes ->> 'call_source_id' = ?", call_id)
           .order(last_activity_at: :desc, id: :desc).first
  end

  def resolve_new_call_conversation
    return unless remote_jid.present? && !group_call? && !channel.ignored_remote_jid?(remote_jid)

    contact_inbox = WhatsappWeb::ContactSyncService.new(
      channel: channel, contact_payload: new_call_contact_payload, trust_payload_display_name: !explicit_outgoing?
    ).perform
    return if contact_inbox.blank?

    WhatsappWeb::ConversationSyncService.new(channel: channel, contact_inbox: contact_inbox, activity_at: event_time).perform
  end

  def new_call_contact_payload
    { remoteJid: remote_jid, remoteJidAlt: clean_jid(payload[:chatId]),
      remoteLid: clean_jid(payload[:from]), pushName: payload[:name] || payload[:notify] || payload[:pushName] }
  end

  def stale_status_transition?(conversation, message)
    rank = existing_status_rank(conversation, message)
    rank >= 3 || rank > WhatsappWeb::CallStatusNormalizer.rank(normalized_status)
  end

  def existing_status_rank(conversation, message)
    WhatsappWeb::CallStatusNormalizer.existing_call_rank(
      call_id: call_id,
      msg_data: message ? message.content_attributes.to_h['data'].to_h : {},
      conv_attrs: conversation.additional_attributes.to_h
    )
  end

  def sync_conversation!(conversation, message)
    attrs = (conversation.additional_attributes || {}).deep_dup
    return if newer_call_owns_conversation?(conversation, attrs['call_source_id'], message)

    reset_conversation_call_attrs!(attrs) if attrs['call_source_id'].present? && attrs['call_source_id'] != call_id
    apply_conversation_call_attrs!(attrs)
    updates = { additional_attributes: attrs }
    updates[:last_activity_at] = [conversation.last_activity_at, event_time].compact.max if event_time.present?
    conversation.update!(updates)
  end

  def newer_call_owns_conversation?(conversation, active_source_id, message)
    return false if active_source_id.blank? || active_source_id == call_id

    header_message = conversation.messages.voice_calls.find_by(source_id: active_source_id)
    header_key = WhatsappWeb::CallStatusNormalizer.header_call_order_key(conversation.additional_attributes.to_h, header_message)
    incoming_key = WhatsappWeb::CallStatusNormalizer.event_call_order_key(
      event_timestamp: event_timestamp, status: normalized_status, message: message
    )
    (header_key <=> incoming_key).positive?
  end

  def reset_conversation_call_attrs!(attrs)
    attrs.except!('call_started_at', 'call_ended_at', 'call_duration')
    attrs['meta'] = attrs['meta'].to_h.except('initiated_at', 'started_at', 'ended_at', 'stale_closed_at', 'stale_closed_reason')
  end

  def apply_conversation_call_attrs!(attrs)
    attrs.merge!('call_status' => normalized_status, 'call_direction' => call_direction,
                 'call_provider' => 'whatsapp_web', 'call_source_id' => call_id)
    attrs['meta'] ||= {}
    attrs['meta']['initiated_at'] ||= event_timestamp
    apply_conversation_timing_attrs!(attrs)
  end

  def apply_conversation_timing_attrs!(attrs)
    if normalized_status == 'in-progress'
      attrs['call_started_at'] ||= event_timestamp
      attrs['meta']['started_at'] ||= event_timestamp
    elsif WhatsappWeb::CallStatusNormalizer.terminal?(normalized_status)
      attrs['call_ended_at'] = event_timestamp
      attrs['call_duration'] = resolved_duration(attrs)
      attrs['meta']['ended_at'] = event_timestamp
    end
  end

  def sync_message!(conversation, message)
    message ? update_message!(message) : create_message!(conversation)
  end

  def create_message!(conversation)
    conversation.messages.create!(
      account_id: conversation.account_id, inbox_id: conversation.inbox_id, message_type: message_type,
      sender: message_sender(conversation), content: 'WhatsApp Call', content_type: :voice_call,
      source_id: call_id, content_attributes: { data: call_payload }
    )
  end

  def update_message!(message)
    merged_data = (message.content_attributes || {}).deep_dup
    existing_data = merged_data['data'].to_h
    merged_data['data'] = existing_data.merge(call_payload(existing_data)) do |key, old_val, new_val|
      key == 'meta' ? merge_call_meta(old_val, new_val) : new_val
    end
    message.update!(message_update_attributes(message, existing_data, merged_data))
  end

  def message_update_attributes(message, existing_data, merged_data)
    updates = { content_attributes: merged_data }
    return updates if explicit_outgoing? || payload_direction_unspecified?(existing_data)

    updates[:message_type] = :incoming if message.message_type != 'incoming'
    updates[:sender] = message.conversation.contact if message.sender != message.conversation.contact
    updates
  end

  def merge_call_meta(old_value, new_value)
    old_value.to_h.merge(new_value.to_h) { |k, old_m, new_m| %w[created_at ringing_at started_at].include?(k) ? old_m : new_m }
  end

  def payload_direction_unspecified?(existing_data)
    existing_data['call_direction'] == 'outbound' && %i[fromMe outgoing isOutgoing direction].none? { |key| payload.key?(key) }
  end

  def call_payload(existing_data = {})
    resolved_direction = payload_direction_unspecified?(existing_data) ? existing_data['call_direction'] : call_direction
    resolved_video = payload.key?(:isVideo) ? video_call? : ActiveModel::Type::Boolean.new.cast(existing_data['is_video'])
    { 'call_sid' => call_id, 'status' => normalized_status, 'call_direction' => resolved_direction,
      'provider' => 'whatsapp_web', 'inbox_id' => channel.inbox.id, 'remote_jid' => existing_data['remote_jid'].presence || remote_jid,
      'is_video' => resolved_video, 'meta' => call_meta }.compact
  end

  def call_meta
    meta = { 'created_at' => event_timestamp, 'ringing_at' => event_timestamp }
    meta['started_at'] = event_timestamp if normalized_status == 'in-progress'
    meta['ended_at'] = event_timestamp if WhatsappWeb::CallStatusNormalizer.terminal?(normalized_status)
    meta['duration'] = duration if duration.present?
    meta.compact
  end

  def schedule_ringing_cleanup(conversation)
    Channels::WhatsappWeb::CallCleanupJob.set(wait: WhatsappWeb::CallCleanupService.ringing_timeout).perform_later(conversation.id, call_id)
  end

  def log_unmapped_status
    return if call_id.blank? || payload[:status].blank?

    Rails.logger.info("[WHATSAPP WEB] Ignoring unmapped call status=#{payload[:status]} call_id=#{call_id} channel=#{channel.id}")
    nil
  end

  def call_id = @call_id ||= payload[:id].to_s.presence
  def normalized_status = @normalized_status ||= WhatsappWeb::CallStatusNormalizer.normalize(payload)
  def explicit_outgoing? = WhatsappWeb::CallStatusNormalizer.explicit_outgoing?(payload)
  def duration = WhatsappWeb::CallStatusNormalizer.extract_duration(payload)
  def event_time = @event_time ||= WhatsappWeb::CallStatusNormalizer.extract_event_time(payload)
  def event_timestamp = @event_timestamp ||= event_time.to_i
  def video_call? = ActiveModel::Type::Boolean.new.cast(payload[:isVideo])
  def group_call? = ActiveModel::Type::Boolean.new.cast(payload[:isGroup]) || remote_jid.to_s.end_with?('@g.us')
  def call_direction = explicit_outgoing? ? 'outbound' : 'inbound'
  def message_type = explicit_outgoing? ? :outgoing : :incoming
  def message_sender(conversation) = explicit_outgoing? ? nil : conversation.contact
  def clean_jid(val) = (candidate = val.to_s.presence) && !candidate.end_with?('@call') ? candidate : nil

  def remote_jid
    @remote_jid ||= WhatsappWeb::ProviderPayloadNormalizer.canonical_remote_jid(
      payload[:from], payload[:to], payload[:chatId], payload[:remoteJid], payload[:remoteJidAlt], payload[:remoteLid]
    ).to_s.presence
  end

  def resolved_duration(attrs)
    return duration if duration.present?

    started_at = attrs['call_started_at']
    [event_timestamp - started_at.to_i, 0].max if started_at.present?
  end
end

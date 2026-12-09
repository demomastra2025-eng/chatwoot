class Conversations::EventDataPresenter < SimpleDelegator
  INTERNAL_AI_ATTRIBUTE_KEYS = %w[captain_agent_session captain_playground_source].freeze
  INTERNAL_CACHE_ATTRIBUTE_KEYS = %w[last_reaction].freeze

  def self.external_additional_attributes(value)
    return value unless value.is_a?(Hash)

    excluded = INTERNAL_AI_ATTRIBUTE_KEYS + INTERNAL_CACHE_ATTRIBUTE_KEYS
    value.except(*excluded, *excluded.map(&:to_sym))
  end

  def push_data(messages_payload: push_messages)
    {
      additional_attributes: public_additional_attributes,
      can_reply: can_reply?,
      campaign: push_campaign,
      campaign_id: campaign_id,
      channel: inbox.try(:channel_type),
      contact_inbox: contact_inbox,
      id: display_id,
      inbox_id: inbox_id,
      has_calls: calls?,
      last_reaction: last_reaction_payload,
      messages: messages_payload,
      labels: payload_labels,
      meta: push_meta,
      status: status,
      custom_attributes: custom_attributes,
      **push_activity_metrics,
      **push_timestamps
    }
  end

  # Like #push_data but with message text normalized for external integrations (webhooks).
  def webhook_data
    push_data(messages_payload: webhook_push_messages).except(:last_reaction, :captain_handoff_applied_at).merge(
      account_id: account_id, additional_attributes: external_additional_attributes
    )
  end

  def external_push_data
    @customer_facing = true
    data = push_data(messages_payload: external_push_messages)
    data.except(:last_reaction, :captain_handoff_applied_at).merge(additional_attributes: external_additional_attributes)
  end

  private

  def calls?
    Conversations::CallsOnlyScope.conversation_has_calls?(__getobj__)
  end

  def push_activity_metrics
    {
      snoozed_until: snoozed_until,
      unread_count: unread_incoming_messages_count,
      first_reply_created_at: first_reply_created_at,
      priority: priority,
      waiting_since: waiting_since.to_i
    }
  end

  # The dashboard and the webhooks get the person's labels, the customer-facing payload only those of the conversation.
  def payload_labels
    @customer_facing ? label_list : person_labels
  end

  # The contact card and every conversation of the contact (its communication thread): the labels the dialog shows, so a
  # live update or a webhook never carries less than the list did, and a client that sends labels back does not drop the
  # ones that live only on the card or on another channel.
  def person_labels
    return label_list if contact_id.blank?

    Labels::UnifiedAssignmentService.person_labels(contact_id: contact_id)
  end

  def push_messages
    [messages.where(account_id: account_id).chat.last&.push_event_data].compact
  end

  def webhook_push_messages
    [messages.where(account_id: account_id).chat.last&.webhook_push_event_data].compact
  end

  def external_push_messages
    [messages.where(account_id: account_id).chat.last&.external_push_event_data].compact
  end

  def external_additional_attributes
    self.class.external_additional_attributes(public_additional_attributes.to_h)
  end

  def push_meta
    data = {
      sender: contact.push_event_data(contact_inbox: contact_inbox),
      assignee: assigned_entity&.push_event_data,
      assignee_type: assignee_type,
      team: team&.push_event_data,
      hmac_verified: contact_inbox&.hmac_verified
    }

    channel_profile_data = contact_inbox&.channel_profile&.push_event_data
    data[:channel_profile] = channel_profile_data if channel_profile_data.present?
    data
  end

  def push_timestamps
    {
      agent_last_seen_at: agent_last_seen_at.to_i,
      assignee_last_seen_at: assignee_last_seen_at.to_i,
      contact_last_seen_at: contact_last_seen_at.to_i,
      last_activity_at: last_activity_at.to_i,
      timestamp: last_activity_at.to_i,
      created_at: created_at.to_i,
      updated_at: updated_at.to_f,
      captain_handoff_applied_at: (communication_thread&.captain_handoff_applied_at || captain_handoff_applied_at)&.to_i
    }
  end

  def push_campaign
    return if campaign.blank?

    {
      id: campaign.display_id,
      title: campaign.title,
      campaign_type: campaign.campaign_type
    }
  end
end
Conversations::EventDataPresenter.prepend_mod_with('Conversations::EventDataPresenter')

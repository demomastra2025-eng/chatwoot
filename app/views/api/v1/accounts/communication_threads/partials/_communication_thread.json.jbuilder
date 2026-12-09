links = local_assigns.fetch(:links, [])
channels = local_assigns.fetch(:channels, [])
last_public_message = local_assigns[:last_public_message]
last_non_activity_message = local_assigns[:last_non_activity_message]
conversation_unread_counts = local_assigns[:conversation_unread_counts]
message_push_data_by_id = {}
message_push_data = lambda do |message|
  next if message.blank?

  message_push_data_by_id[message.id] ||= begin
    options = {}
    options[:conversation_unread_count] = conversation_unread_counts.fetch(message.conversation_id, 0) if conversation_unread_counts
    message.push_event_data(**options, resolve_reaction_authors: false)
  end
end
linked_conversations = links.filter_map(&:conversation)
agent_last_seen_values = linked_conversations.map do |conversation|
  (@channel_last_seen_timestamps_by_conversation_id || {}).fetch(conversation.id, conversation.agent_last_seen_at)
end
assignee_last_seen_values = linked_conversations.map(&:assignee_last_seen_at)
thread_agent_last_seen_at =
  agent_last_seen_values.min.to_i if agent_last_seen_values.present? && agent_last_seen_values.all?(&:present?)
thread_assignee_last_seen_at =
  assignee_last_seen_values.min.to_i if assignee_last_seen_values.present? && assignee_last_seen_values.all?(&:present?)
thread_pinned = linked_conversations.any? do |conversation|
  ActiveModel::Type::Boolean.new.cast(conversation.custom_attributes&.dig('pinned'))
end
thread_waiting_for_callback = linked_conversations.any? do |conversation|
  ActiveModel::Type::Boolean.new.cast(conversation.custom_attributes&.dig('waiting_for_callback')) ||
    ActiveModel::Type::Boolean.new.cast(conversation.additional_attributes&.dig('waiting_for_callback'))
end
thread_has_calls = if defined?(@call_conversation_ids) && !@call_conversation_ids.nil?
                     linked_conversations.any? { |conversation| @call_conversation_ids.include?(conversation.id) }
                   else
                     Conversations::CallsOnlyScope.any_conversation_has_calls?(
                       account_id: communication_thread.account_id,
                       conversations: linked_conversations
                     )
                   end
thread_custom_attributes = {}
thread_custom_attributes[:pinned] = true if thread_pinned
thread_custom_attributes[:waiting_for_callback] = true if thread_waiting_for_callback
meta_ad_referral = (@meta_ad_referrals_by_communication_thread_id || {})[communication_thread.id]
directional_message_timestamps = (@last_message_activity_by_thread_id || {}).fetch(communication_thread.id, {})

json.meta do
  json.sender do
    json.partial! 'api/v1/models/contact',
                  formats: [:json],
                  resource: communication_thread.contact,
                  excluded_additional_attribute_keys: ['last_meta_ad_referral']
  end
  json.channel 'CommunicationThread'
  json.meta_ad_referral meta_ad_referral.summary(communication_thread: communication_thread) if meta_ad_referral.present?
  if communication_thread.assignee.present?
    json.assignee do
      json.partial! 'api/v1/models/agent', formats: [:json], resource: communication_thread.assignee
    end
    json.assignee_type 'User'
  end
  if communication_thread.team.present?
    json.team do
      json.partial! 'api/v1/models/team', formats: [:json], resource: communication_thread.team
    end
  end
end

json.id communication_thread.display_id
json.account_id communication_thread.account_id
json.contact_id communication_thread.contact_id
json.inbox_id nil
json.messages(last_public_message.present? ? [message_push_data.call(last_public_message)] : [])
json.last_non_activity_message message_push_data.call(last_non_activity_message)
json.last_reaction CommunicationThread.last_reaction_for(
  linked_conversations,
  session_started_at: communication_thread.session_started_at,
  last_message: last_non_activity_message
)
json.conversation_ids(links.map { |link| link.conversation.display_id })
json.channels do
  json.array! channels do |channel|
    json.partial! 'api/v1/accounts/communication_threads/partials/channel', formats: [:json], channel: channel
  end
end
json.channels_complete local_assigns.fetch(:channels_complete, @channels_complete == true)
json.labels(local_assigns[:labels] || Labels::UnifiedAssignmentService.union_for(
  contact: communication_thread.contact,
  conversations: linked_conversations
))
json.custom_attributes thread_custom_attributes
json.has_calls thread_has_calls
json.crm_deal_stages((local_assigns[:crm_deal_stages_by_communication_thread_id] || {}).fetch(communication_thread.id, []))
json.scheduling_appointment_statuses(
  (local_assigns[:scheduling_appointment_statuses_by_communication_thread_id] || {}).fetch(communication_thread.id, [])
)
json.status communication_thread.status
json.created_at communication_thread.created_at.to_i
appointment_updated_at_map = local_assigns[:scheduling_appointment_updated_at_by_communication_thread_id] ||
                             @scheduling_appointment_updated_at_by_communication_thread_id || {}
json.updated_at CommunicationThread.effective_updated_at(
  communication_thread,
  last_non_activity_message: last_non_activity_message,
  conversations: linked_conversations,
  appointment_updated_at: appointment_updated_at_map[communication_thread.id]
)
json.timestamp communication_thread.last_activity_at.to_i
json.last_activity_at communication_thread.last_activity_at.to_i
json.session_started_at communication_thread.session_started_at&.to_i
json.captain_handoff_applied_at communication_thread.captain_handoff_applied_at&.to_i
json.awaiting_reply(@awaiting_reply_thread_ids&.include?(communication_thread.id) == true)
json.waiting_since communication_thread[:thread_waiting_since_sort_at]&.to_i if communication_thread.has_attribute?(:thread_waiting_since_sort_at)
json.last_incoming_message_at directional_message_timestamps[:incoming]&.to_i
json.last_outgoing_message_at directional_message_timestamps[:outgoing]&.to_i
json.agent_last_seen_at thread_agent_last_seen_at
json.assignee_last_seen_at thread_assignee_last_seen_at
json.unread_count linked_conversations.sum { |conversation| (@channel_unread_counts_by_conversation_id || {}).fetch(conversation.id, 0) }
json.priority communication_thread.priority
json.snoozed_until CommunicationThread.snoozed_until_for(linked_conversations)
json.assignee_id communication_thread.assignee_id
json.team_id communication_thread.team_id

json.meta do
  json.labels Labels::UnifiedAssignmentService.union_for(contact: @conversation.contact, conversations: [@conversation])
  json.additional_attributes @conversation.public_additional_attributes
  json.contact @conversation.contact.push_event_data
  json.assignee @conversation.assignee.push_event_data if @conversation.assignee.present?
  json.agent_last_seen_at @conversation.agent_last_seen_at
  json.assignee_last_seen_at @conversation.assignee_last_seen_at
  json.first_unread_message_id @first_unread_message_id
  json.has_more_before @has_more_before
  json.has_more_after @has_more_after
end

resolved_reaction_attrs = Messages::ReactionAuthorsResolver.resolve_for_messages(@messages)

json.payload do
  json.array! @messages do |message|
    json.partial! 'api/v1/models/message', message: message, resolved_content_attributes: resolved_reaction_attrs[message.id]
  end
end

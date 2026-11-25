json.meta do
  json.labels Labels::UnifiedAssignmentService.union_for(contact: @conversation.contact, conversations: [@conversation])
  json.additional_attributes @conversation.public_additional_attributes
  json.contact @conversation.contact.push_event_data
  json.assignee @conversation.assignee.push_event_data if @conversation.assignee.present?
  json.agent_last_seen_at @conversation.agent_last_seen_at
  json.assignee_last_seen_at @conversation.assignee_last_seen_at
  json.first_unread_message_id @first_unread_message_id
end

json.payload do
  json.array! @messages do |message|
    json.partial! 'api/v1/models/message', message: message
  end
end

links_by_conversation_id = @accessible_links_by_thread_id.fetch(@communication_thread.id, []).index_by(&:conversation_id)

json.meta do
  json.contact do
    json.partial! 'api/v1/models/contact', formats: [:json], resource: @communication_thread.contact
  end
  json.channels do
    json.array! @channel_capabilities_by_thread_id.fetch(@communication_thread.id, []) do |channel|
      json.partial! 'api/v1/accounts/communication_threads/partials/channel', formats: [:json], channel: channel
    end
  end
  json.channels_complete(@channels_complete == true)
  json.first_unread_message_id @first_unread_message_id
  json.has_more_before @message_finder.has_more_before
  json.has_more_after @message_finder.has_more_after
end

resolved_reaction_attrs = Messages::ReactionAuthorsResolver.resolve_for_messages(@messages)

json.payload do
  json.array! @messages do |message|
    link = links_by_conversation_id[message.conversation_id]
    inbox = link&.inbox || message.inbox
    json.partial! 'api/v1/models/message', message: message, resolved_content_attributes: resolved_reaction_attrs[message.id]
    json.communication_thread_id @communication_thread.display_id
    json.inbox_name inbox&.name
    json.channel inbox&.channel_type
    json.medium inbox&.channel.respond_to?(:medium) ? inbox.channel.medium : nil
    json.contact_inbox_id link&.contact_inbox_id || message.conversation&.contact_inbox_id
  end
end

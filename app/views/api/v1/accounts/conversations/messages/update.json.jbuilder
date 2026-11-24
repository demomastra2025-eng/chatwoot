json.partial! 'api/v1/models/message', message: @message
json.conversation @message.conversation_push_event_data if @message.conversation.present?

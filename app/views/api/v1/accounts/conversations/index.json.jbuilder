json.data do
  json.meta do
    if @conversations_count.present?
      json.mine_count @conversations_count[:mine_count]
      json.assigned_count @conversations_count[:assigned_count]
      json.unassigned_count @conversations_count[:unassigned_count]
      json.all_count @conversations_count[:all_count]
      json.awaiting_reply_count @conversations_count[:awaiting_reply_count]
      json.has_calls_stream @conversations_count[:has_calls_stream]
      json.missed_calls_count @conversations_count[:missed_calls_count]
      json.assignee_counts @conversations_count[:assignee_counts]
      json.unread_counts @conversations_count[:unread_counts]
    end
  end
  json.payload do
    json.array! @conversations do |conversation|
      json.partial! 'api/v1/conversations/partials/conversation',
                    formats: [:json],
                    conversation: conversation,
                    crm_deal_stages_by_conversation_id: @crm_deal_stages_by_conversation_id,
                    scheduling_appointment_statuses_by_conversation_id: @scheduling_appointment_statuses_by_conversation_id
    end
  end
end

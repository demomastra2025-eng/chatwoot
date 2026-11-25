class Captain::Tools::AddLabelToConversationTool < Captain::Tools::BasePublicTool
  description 'Add an existing label to the current conversation'
  param :label_name, type: 'string', desc: 'The name of the label to add'

  def perform(tool_context, label_name:)
    conversation = find_conversation(tool_context.state)
    return 'Conversation not found' unless conversation

    normalized_name = label_name&.strip&.downcase
    return 'Label name is required' if normalized_name.blank?
    return 'Label not found' unless find_label(normalized_name)

    conversation, already_applied = apply_conversation_label(conversation, normalized_name)
    label_success_result(conversation, normalized_name, already_applied)
  end

  private

  def apply_conversation_label(conversation, label_name)
    updated, changed = add_label_to_conversation(conversation, label_name)
    log_tool_usage('added_label', conversation_id: updated.id, label: label_name) if changed
    [updated, !changed]
  end

  def label_success_result(conversation, label_name, already_applied)
    tool_success(
      data: {
        action: 'add_label_to_conversation',
        conversation_id: conversation.id,
        conversation_display_id: conversation.display_id,
        label_name: label_name,
        already_applied: already_applied,
        labels: conversation_labels(conversation)
      }
    )
  end

  def conversation_labels(conversation)
    Labels::UnifiedAssignmentService.union_for(contact: conversation.contact, conversations: [conversation])
  end

  def find_label(label_name)
    account_scoped(Label).find_by(title: label_name)
  end

  def add_label_to_conversation(conversation, label_name)
    changed = false
    if conversation.contact.present?
      service = Labels::UnifiedAssignmentService.new(contact: conversation.contact, conversation: conversation, add: [label_name])
      service.perform
      changed = service.changed?
    else
      conversation.with_lock do
        unless conversation.label_list.any? { |item| item.to_s.casecmp?(label_name) }
          conversation.update_labels(conversation.label_list.to_a + [label_name])
          changed = true
        end
      end
    end
    [conversation.reload, changed]
  rescue StandardError => e
    Rails.logger.error "Failed to add label to conversation: #{e.message}"
    raise
  end
end

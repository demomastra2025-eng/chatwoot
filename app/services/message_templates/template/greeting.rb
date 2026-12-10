class MessageTemplates::Template::Greeting
  pattr_initialize [:conversation!]

  def perform
    return unless conversation.inbox.workspace_greeting_enabled?

    ActiveRecord::Base.transaction do
      conversation.messages.create!(greeting_message_params)
    end
  rescue StandardError => e
    ChatwootExceptionTracker.new(e, account: conversation.account).capture_exception
    true
  end

  private

  delegate :contact, :account, to: :conversation
  delegate :inbox, to: :message

  def greeting_message_params
    content = @conversation.inbox&.workspace_greeting_message

    {
      account_id: @conversation.account_id,
      inbox_id: @conversation.inbox_id,
      message_type: :template,
      content: content,
      additional_attributes: { 'template_kind' => 'greeting' }
    }
  end
end

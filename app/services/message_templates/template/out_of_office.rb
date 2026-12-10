class MessageTemplates::Template::OutOfOffice
  pattr_initialize [:conversation!]

  def self.perform_if_applicable(conversation)
    template = conversation.inbox&.active_out_of_office_template
    return if template.blank?

    new(conversation: conversation).perform(template: template)
  end

  def perform(template: nil)
    resolved_template = template || conversation.inbox&.active_out_of_office_template
    return if resolved_template.blank?

    ActiveRecord::Base.transaction do
      conversation.messages.create!(out_of_office_message_params(resolved_template))
    end
  rescue StandardError => e
    ChatwootExceptionTracker.new(e, account: conversation.account).capture_exception
    true
  end

  private

  delegate :contact, :account, to: :conversation
  delegate :inbox, to: :message

  def out_of_office_message_params(template)
    {
      account_id: @conversation.account_id,
      inbox_id: @conversation.inbox_id,
      message_type: :template,
      content: template[:message],
      additional_attributes: { 'template_kind' => template[:kind] }
    }
  end
end

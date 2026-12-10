class MessageTemplates::HookExecutionService
  pattr_initialize [:message!]

  def perform
    return if conversation.group_conversation?
    return if conversation.last_incoming_message.blank?
    return if message.auto_reply_email?
    return if message.whatsapp_recoverable_placeholder?

    trigger_templates
  end

  private

  delegate :inbox, :conversation, to: :message
  delegate :contact, to: :conversation

  def trigger_templates
    if should_send_out_of_office_message?
      ::MessageTemplates::Template::OutOfOffice.new(conversation: conversation).perform(template: selected_out_of_office_template)
    end
    ::MessageTemplates::Template::Greeting.new(conversation: conversation).perform if should_send_greeting?
    ::MessageTemplates::Template::EmailCollect.new(conversation: conversation).perform if inbox.enable_email_collect && should_send_email_collect?
  end

  def selected_out_of_office_template
    return @selected_out_of_office_template if defined?(@selected_out_of_office_template)

    @selected_out_of_office_template = inbox.active_out_of_office_template
  end

  def should_send_out_of_office_message?
    return false if conversation.campaign.present?
    # should not send if its a tweet message
    return false if conversation.tweet?
    # should not send for outbound messages
    return false unless message.incoming?
    # prevents sending out-of-office message if an agent has sent a message in last 5 minutes
    # ensures better UX by not interrupting active conversations at the end of business hours
    return false if conversation.messages.outgoing.where(private: false).exists?(['created_at > ?', 5.minutes.ago])

    template = selected_out_of_office_template
    template.present? && !out_of_office_template_sent_today?(template[:kind])
  end

  def out_of_office_template_sent_today?(kind)
    scope = conversation.messages.today.template
    if kind == 'break'
      scope.exists?(["additional_attributes ->> 'template_kind' = ?", 'break'])
    else
      scope.exists?(["additional_attributes ->> 'template_kind' IS NULL OR additional_attributes ->> 'template_kind' = ?", 'out_of_office'])
    end
  end

  def first_message_from_contact?
    conversation.messages.outgoing.count.zero? && conversation.messages.template.count.zero?
  end

  def should_send_greeting?
    return false if conversation.campaign.present?
    # should not send if its a tweet message
    return false if conversation.tweet?
    return false if %w[Channel::Voice Channel::Email].include?(inbox.channel_type)
    return false if inbox.active_bot?

    first_message_from_contact? && inbox.workspace_greeting_enabled? && inbox.workspace_greeting_message.present?
  end

  def email_collect_was_sent?
    conversation.messages.where(content_type: 'input_email').present?
  end

  # TODO: we should be able to reduce this logic once we have a toggle for email collect messages
  def should_send_email_collect?
    return false if conversation.campaign.present?

    !contact_has_email? && inbox.web_widget? && !email_collect_was_sent?
  end

  def contact_has_email?
    contact.email
  end
end
MessageTemplates::HookExecutionService.prepend_mod_with('MessageTemplates::HookExecutionService')

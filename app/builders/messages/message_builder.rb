class Messages::MessageBuilder
  include ::FileTypeHelper
  include ::EmailHelper
  include ::DataHelper

  BLANK_WHATSAPP_OUTBOUND_ERROR = 'WhatsApp message content, attachment, or template is required'.freeze

  attr_reader :message

  # rubocop:disable Metrics/ParameterLists
  def initialize(user, conversation, params, skip_send_reply: false, skip_delivery_policy: false, track_reply_enqueue: false)
    @params = params
    @skip_send_reply = skip_send_reply
    @skip_delivery_policy = skip_delivery_policy
    @track_reply_enqueue = track_reply_enqueue
    @private = ActiveModel::Type::Boolean.new.cast(params[:private]) || false
    @conversation = conversation
    @user = user
    @account = conversation.account
    @message_type = params[:message_type] || 'outgoing'
    @attachments = params[:attachments]
    @automation_rule = content_attributes&.dig(:automation_rule_id)
    return unless params.instance_of?(ActionController::Parameters)

    @in_reply_to = content_attributes&.dig(:in_reply_to)
    @items = content_attributes&.dig(:items)
  end
  # rubocop:enable Metrics/ParameterLists

  def perform
    validate_whatsapp_outbound_content!
    validate_delivery_policy!
    @message = @conversation.messages.build(message_params)
    @message.preserve_waiting_since = preserve_waiting_since?
    @message.skip_send_reply = @skip_send_reply
    @message.track_reply_enqueue = @track_reply_enqueue
    attach_ai_suggestion_identity!
    process_attachments
    process_emails
    # When the message has no quoted content, it will just be rendered as a regular message
    # The frontend is equipped to handle this case
    process_email_content
    @message.save!
    @message
  end

  private

  def attach_ai_suggestion_identity!
    return unless message_type == 'outgoing' && !@private

    copilot = content_attributes.to_h.with_indifferent_access[:copilot].to_h.with_indifferent_access
    return unless copilot[:assisted] && copilot[:action] == 'reply_suggestion'
    if copilot[:suggestion_request_id].blank?
      raise Captain::ReplySuggestion::SentIdentity::OwnershipError, I18n.t('captain.reply_suggestion.errors.not_found')
    end

    provenance = Captain::ReplySuggestion::SentIdentity.attributes(
      request_id: copilot[:suggestion_request_id], account: @account, conversation: @conversation, user: @user
    )
    @message.additional_attributes = @message.additional_attributes.to_h.merge(provenance)
  end

  # Extracts content attributes from the given params.
  # - Converts ActionController::Parameters to a regular hash if needed.
  # - Attempts to parse a JSON string if content is a string.
  # - Returns an empty hash if content is not present, if there's a parsing error, or if it's an unexpected type.
  def content_attributes
    params = convert_to_hash(@params)
    content_attributes = params.fetch(:content_attributes, {})

    return safe_parse_json(content_attributes) if content_attributes.is_a?(String)
    return content_attributes if content_attributes.is_a?(Hash)

    {}
  end

  def process_attachments
    return if @attachments.blank?

    @attachments.each do |uploaded_attachment|
      attachment = @message.attachments.build(
        account_id: @message.account_id,
        file: uploaded_attachment
      )
      # Incoming messages (only allowed in Api inboxes) are never blocked by the storage limit.
      attachment.skip_storage_limit_validation! if message_type == 'incoming'

      attachment.file_type = if uploaded_attachment.is_a?(String)
                               file_type_by_signed_id(
                                 uploaded_attachment
                               )
                             else
                               file_type(uploaded_attachment&.content_type)
                             end
    end
  end

  def process_emails
    return unless @conversation.inbox&.inbox_type == 'Email'

    cc_emails = process_email_string(@params[:cc_emails])
    bcc_emails = process_email_string(@params[:bcc_emails])
    to_emails = process_email_string(@params[:to_emails])

    all_email_addresses = cc_emails + bcc_emails + to_emails
    validate_email_addresses(all_email_addresses)

    @message.content_attributes[:cc_emails] = cc_emails
    @message.content_attributes[:bcc_emails] = bcc_emails
    @message.content_attributes[:to_emails] = to_emails
  end

  def process_email_content
    return unless should_process_email_content?

    @message.content_attributes ||= {}
    email_attributes = build_email_attributes
    @message.content_attributes[:email] = email_attributes
  end

  def process_email_string(email_string)
    return [] if email_string.blank?

    email_string.gsub(/\s+/, '').split(',')
  end

  def message_type
    if @conversation.inbox.channel_type != 'Channel::Api' && @message_type == 'incoming'
      raise StandardError, 'Incoming messages are only allowed in Api inboxes'
    end

    @message_type
  end

  def validate_delivery_policy!
    return unless message_type == 'outgoing'

    Outbound::PlaygroundDeliveryPolicy.ensure!(conversation: @conversation, private_note: @private)
    return if @skip_delivery_policy

    Outbound::DeliveryPolicy.ensure!(
      conversation: @conversation,
      inbox: @conversation.inbox,
      content_kind: @params[:content_kind],
      template_params: template_params,
      attachments: @attachments,
      private_note: @private
    )
  end

  def validate_whatsapp_outbound_content!
    return unless whatsapp_public_outgoing?

    validate_whatsapp_rich_payload! if whatsapp_rich_payload.present?
    return if deliverable_content_present?

    raise ArgumentError, BLANK_WHATSAPP_OUTBOUND_ERROR
  end

  def whatsapp_public_outgoing?
    message_type == 'outgoing' && !@private && @conversation.inbox&.channel.is_a?(Channel::Whatsapp)
  end

  def deliverable_content_present?
    @params[:content].present? || attachments_present? || template_params.present? || whatsapp_rich_payload.present?
  end

  def whatsapp_rich_payload
    content_attributes.to_h.with_indifferent_access[:whatsapp_payload]
  end

  def validate_whatsapp_rich_payload!
    Whatsapp::OutboundRichMessageBuilder.new(
      payload: whatsapp_rich_payload,
      conversation: @conversation
    ).build
  end

  def attachments_present?
    Array(@attachments).compact_blank.present?
  end

  def sender
    message_type == 'outgoing' ? @user : @conversation.contact
  end

  def external_created_at
    @params[:external_created_at].present? ? { external_created_at: @params[:external_created_at] } : {}
  end

  def automation_rule_id
    @automation_rule.present? ? { content_attributes: { automation_rule_id: @automation_rule } } : {}
  end

  def campaign_id
    @params[:campaign_id]
  end

  def campaign_run_id
    @params[:campaign_run_id]
  end

  def template_params
    raw_template_params = @params[:template_params]
    return if raw_template_params.blank?
    return safe_parse_json(raw_template_params) if raw_template_params.is_a?(String)

    JSON.parse(raw_template_params.to_json)
  end

  def delivery_policy
    return if @params[:delivery_policy].blank?

    JSON.parse(@params[:delivery_policy].to_json)
  end

  def preserve_waiting_since?
    ActiveModel::Type::Boolean.new.cast(@params[:preserve_waiting_since])
  end

  def resolved_template_params
    params = template_params
    return params unless params.is_a?(Hash) && params['category'].blank?

    category = resolved_whatsapp_template_category(params)
    category.present? ? params.merge('category' => category) : params
  end

  def resolved_whatsapp_template_category(params)
    templates = whatsapp_catalog_templates
    name = params['name'].to_s.strip
    return if name.blank? || templates.blank?

    matched = find_whatsapp_catalog_template(templates, name, template_language(params), params['namespace'].to_s.strip)
    matched&.dig('category').to_s.strip.presence
  end

  def whatsapp_catalog_templates
    channel = @conversation.inbox&.channel
    channel.message_templates if channel.is_a?(Channel::Whatsapp) && channel.message_templates.is_a?(Array)
  end

  def template_language(params)
    (params['language'].presence || params['language_code'].presence).to_s.strip.tr('-', '_')
  end

  def find_whatsapp_catalog_template(templates, name, lang, namespace)
    matches = templates.select { |tpl| whatsapp_catalog_template_match?(tpl, name, lang, namespace) }
    matches.find { |tpl| tpl['status'].to_s.strip.casecmp?('approved') } || matches.first
  end

  def whatsapp_catalog_template_match?(template, name, lang, namespace)
    return false unless template.is_a?(Hash) && template['name'].to_s.strip.casecmp?(name)
    return false if lang.present? && !template['language'].to_s.strip.tr('-', '_').casecmp?(lang)

    tpl_ns = template['namespace'].to_s.strip
    namespace.blank? || tpl_ns.blank? || tpl_ns == namespace
  end

  def additional_attributes
    attrs = {
      campaign_id: campaign_id,
      campaign_run_id: campaign_run_id,
      template_params: resolved_template_params,
      template_buttons: whatsapp_template_renderer&.render_buttons,
      # The key of the bubble the screen sent: the same key sent again is answered with this message, see CommunicationThreads::MessageCreateService.
      echo_id: @params[:echo_id].presence&.to_s,
      delivery_policy: delivery_policy
    }.compact_blank
    attrs[:campaign_test_send] = true if ActiveModel::Type::Boolean.new.cast(@params[:campaign_test_send])
    policy = Outbound::PlaygroundDeliveryPolicy.policy_for(conversation: @conversation)
    attrs[Outbound::PlaygroundDeliveryPolicy::ATTRIBUTE_KEY] = policy.deep_dup unless policy.nil?
    attrs.presence
  end

  def additional_attributes_payload
    additional_attributes.present? ? { additional_attributes: additional_attributes } : {}
  end

  def message_params
    {
      account_id: @conversation.account_id,
      inbox_id: @conversation.inbox_id,
      message_type: message_type,
      content: resolved_message_content,
      private: @private,
      sender: sender,
      content_type: @params[:content_type],
      content_attributes: content_attributes.presence,
      items: @items,
      in_reply_to: @in_reply_to,
      echo_id: @params[:echo_id],
      source_id: @params[:source_id]
    }.merge(external_created_at).merge(automation_rule_id).merge(additional_attributes_payload)
  end

  def resolved_message_content
    return @params[:content] if @params[:content].present?

    whatsapp_template_renderer&.render_text || whatsapp_rich_payload_text || @params[:content]
  end

  def whatsapp_rich_payload_text
    payload = whatsapp_rich_payload
    return if payload.blank?

    payload.dig(:flow, :body).presence || payload.dig(:cta_url, :body).presence
  end

  def whatsapp_template_renderer
    return @whatsapp_template_renderer if defined?(@whatsapp_template_renderer)

    @whatsapp_template_renderer =
      if @conversation.inbox&.channel.is_a?(Channel::Whatsapp) && template_params.present?
        Whatsapp::TemplateMessageRenderer.new(
          channel: @conversation.inbox.channel,
          template_params: template_params
        )
      end
  end

  def email_inbox?
    @conversation.inbox&.inbox_type == 'Email'
  end

  def should_process_email_content?
    email_inbox? && !@private && @message.content.present?
  end

  def build_email_attributes
    email_attributes = ensure_indifferent_access(@message.content_attributes[:email] || {})
    normalized_content = normalize_email_body(@message.content)

    # Process liquid templates in normalized content with code block protection
    processed_content = process_liquid_in_email_body(normalized_content)

    # Use custom HTML content if provided, otherwise generate from message content
    email_attributes[:html_content] = if custom_email_content_provided?
                                        build_custom_html_content
                                      else
                                        build_html_content(processed_content)
                                      end

    email_attributes[:text_content] = build_text_content(processed_content)
    apply_email_subject!(email_attributes)
    email_attributes
  end

  def apply_email_subject!(email_attributes)
    explicit_subject = @params[:mail_subject].presence ||
                       content_attributes.dig(:email, :subject).presence ||
                       content_attributes.dig('email', 'subject').presence
    resolved_subject = explicit_subject.presence || default_outgoing_email_subject
    email_attributes[:subject] = resolved_subject.to_s.strip if resolved_subject.present?
    sync_conversation_mail_subject!(explicit_subject.to_s.strip) if explicit_subject.present?
  end

  def default_outgoing_email_subject
    base_subject = replied_email_subject || @conversation.additional_attributes&.dig('mail_subject').presence
    return if base_subject.blank?

    base_subject.to_s.match?(/\Are:\s/i) ? base_subject : "Re: #{base_subject}"
  end

  def replied_email_subject
    return if @in_reply_to.blank?

    @conversation.messages.find_by(id: @in_reply_to)&.content_attributes&.dig('email', 'subject').presence
  end

  def sync_conversation_mail_subject!(subject_text)
    return if subject_text.blank?

    attrs = (@conversation.additional_attributes || {}).deep_dup
    return if attrs['mail_subject'] == subject_text

    attrs['mail_subject'] = subject_text
    @conversation.update!(additional_attributes: attrs)
  end

  def build_html_content(normalized_content)
    html_content = ensure_indifferent_access(@message.content_attributes.dig(:email, :html_content) || {})
    rendered_html = render_email_html(normalized_content)
    html_content[:full] = rendered_html
    html_content[:reply] = rendered_html
    html_content
  end

  def build_text_content(normalized_content)
    text_content = ensure_indifferent_access(@message.content_attributes.dig(:email, :text_content) || {})
    text_content[:full] = normalized_content
    text_content[:reply] = normalized_content
    text_content
  end

  def custom_email_content_provided?
    @params[:email_html_content].present?
  end

  def build_custom_html_content
    html_content = ensure_indifferent_access(@message.content_attributes.dig(:email, :html_content) || {})

    html_content[:full] = @params[:email_html_content]
    html_content[:reply] = @params[:email_html_content]

    html_content
  end

  # Liquid processing methods for email content
  def process_liquid_in_email_body(content)
    return content if content.blank?
    return content unless should_process_liquid?

    # Protect code blocks from liquid processing
    modified_content = modified_liquid_content(content)
    template = Liquid::Template.parse(modified_content)
    template.render(drops_with_sender)
  rescue Liquid::Error
    content
  end

  def should_process_liquid?
    @message_type == 'outgoing' || @message_type == 'template'
  end

  def drops_with_sender
    message_drops(@conversation).merge({
                                         'agent' => UserDrop.new(sender)
                                       })
  end
end

Messages::MessageBuilder.prepend_mod_with('Messages::MessageBuilder')

class AutomationRules::DealRatingSurveyService
  RATING_TITLES = 5.downto(1).map { |rating| "#{rating} ⭐" }.freeze

  def self.valid_params?(params)
    params.is_a?(Array) && params.size == 3 && params.all? { |value| value.is_a?(String) && value.present? }
  end

  def initialize(deal:, rule:, action_params:)
    @deal = deal
    @rule = rule
    @instagram_text, @whatsapp_template_ru, @whatsapp_template_kk = action_params
  end

  def perform
    conversation = originating_conversation
    return if conversation.blank? || conversation.contact.blocked?

    message = conversation.with_lock do
      existing_survey(conversation) || create_survey(conversation)
    end
    message&.enqueue_pending_reply!
    message
  end

  private

  def originating_conversation
    scope = @rule.account.conversations
    scope = scope.where(contact_id: @deal.primary_contact_id) if @deal.primary_contact_id.present?
    scope.find_by(id: @deal.originating_conversation_id)
  end

  def existing_survey(conversation)
    attributes = Message.attributes_json_object_sql('content_attributes', Message.table_name)
    conversation.messages.outgoing.find_by("#{attributes} ->> 'rating_survey_deal_id' = ?", @deal.id.to_s)
  end

  def create_survey(conversation)
    params = survey_params(conversation)
    return unless params

    attributes = { automation_rule_id: @rule.id, rating_survey_deal_id: @deal.id }
    params[:content_attributes] = attributes.merge(params[:content_attributes].to_h)
    Messages::MessageBuilder.new(
      nil, conversation, ActionController::Parameters.new(params), track_reply_enqueue: true
    ).perform
  end

  def survey_params(conversation)
    return whatsapp_survey(conversation) if conversation.inbox.whatsapp?
    return unless instagram_dm?(conversation) && Conversations::MessageWindowService.new(conversation).within_24_hour_window?

    {
      content: @instagram_text,
      content_type: 'input_select',
      content_attributes: { items: RATING_TITLES.map { |title| { title: title, value: title } } }
    }
  end

  def instagram_dm?(conversation)
    inbox = conversation.inbox
    inbox.instagram_direct? || (inbox.instagram? && conversation.additional_attributes['type'] == 'instagram_direct_message')
  end

  def whatsapp_survey(conversation)
    template = approved_survey_template(conversation)
    return unless template

    titles = template[:buttons].map { |button| button['text'].to_s if button['type'].to_s.casecmp?('QUICK_REPLY') }
    return unless titles.map(&:to_s).sort == RATING_TITLES.sort

    template_params = template.slice(:name, :language, :namespace, :category)
    template_params[:processed_params] = { buttons: titles.map { |title| { type: 'quick_reply', parameter: title } } }
    { content_type: 'text', template_params: template_params }
  end

  def approved_survey_template(conversation)
    kazakh = conversation.language.to_s.downcase.split(/[-_]/).first == 'kk'
    Outbound::ChannelTemplateCatalog.new(inbox: conversation.inbox).find_template(
      name: kazakh ? @whatsapp_template_kk : @whatsapp_template_ru, language: kazakh ? 'kk' : 'ru'
    )
  end
end

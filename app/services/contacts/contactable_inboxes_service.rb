class Contacts::ContactableInboxesService
  CONTACTABLE_INBOX_METHODS = {
    'Channel::TwilioSms' => :twilio_contactable_inbox,
    'Channel::Whatsapp' => :whatsapp_contactable_inbox,
    'Channel::WhatsappWeb' => :whatsapp_web_contactable_inbox,
    'Channel::Sms' => :sms_contactable_inbox,
    'Channel::TelegramPersonal' => :telegram_personal_contactable_inbox,
    'Channel::Telegram' => :telegram_contactable_inbox,

    'Channel::Weixin' => :existing_source_contactable_inbox,
    'Channel::VkCommunity' => :existing_source_contactable_inbox,
    'Channel::Line' => :existing_source_contactable_inbox,
    'Channel::FacebookPage' => :existing_source_contactable_inbox,
    'Channel::Instagram' => :existing_source_contactable_inbox,
    'Channel::Tiktok' => :existing_source_contactable_inbox,
    'Channel::TwitterProfile' => :twitter_contactable_inbox,
    'Channel::Email' => :email_contactable_inbox,
    'Channel::WebWidget' => :website_contactable_inbox
  }.freeze

  def initialize(contact:, inboxes: nil, contact_inboxes: nil)
    @contact = contact
    @inboxes = inboxes
    @contact_inboxes = contact_inboxes
  end

  def get
    source_inboxes = @inboxes || contact.account.inboxes.includes(:channel)
    source_inboxes.filter_map { |inbox| get_contactable_inbox(inbox) }
  end

  private

  attr_reader :contact

  def get_contactable_inbox(inbox)
    contactable_method = CONTACTABLE_INBOX_METHODS[inbox.channel_type]
    return __send__(contactable_method, inbox) if contactable_method

    api_contactable_inbox(inbox) if Inbox::API_CHANNEL_TYPES.include?(inbox.channel_type)
  end

  def website_contactable_inbox(inbox)
    latest_contact_inbox = latest_contact_inboxes_by_inbox[inbox.id]
    return unless latest_contact_inbox
    # FIXME : change this when multiple conversations comes in
    return if web_widget_conversation_contact_inbox_ids.include?(latest_contact_inbox.id)

    { source_id: latest_contact_inbox.source_id, inbox: inbox }
  end

  def api_contactable_inbox(inbox)
    latest_contact_inbox = latest_contact_inboxes_by_inbox[inbox.id]
    source_id = latest_contact_inbox&.source_id || SecureRandom.uuid

    { source_id: source_id, inbox: inbox }
  end

  def email_contactable_inbox(inbox)
    return if @contact.email.blank?

    { source_id: @contact.email, inbox: inbox }
  end

  def whatsapp_contactable_inbox(inbox)
    phone_number = contact_phone_number
    return if phone_number.blank?

    # Remove the plus since thats the format 360 dialog uses
    source_id = phone_number.delete('+')
    contact_inbox = contact_inboxes_by_identity[[inbox.id, source_id]] ||
                    latest_contact_inboxes_by_inbox[inbox.id]
    delivery_policy = Outbound::DeliveryPolicy.evaluate(
      inbox: inbox,
      content_kind: 'free_text',
      last_incoming_message_at: last_incoming_message_at(inbox, contact_inbox)
    )

    {
      source_id: source_id,
      inbox: inbox,
      contact_inbox_id: contact_inbox&.id,
      active_conversation_id: active_conversation_display_ids[inbox.id],
      reply_window_open: delivery_policy.reply_window_open,
      reply_window_closes_at: delivery_policy.reply_window_closes_at,
      allowed_content_kinds: delivery_policy.allowed_content_kinds
    }
  end

  def whatsapp_web_contactable_inbox(inbox)
    phone_number = contact_phone_number
    return if phone_number.blank?

    latest_contact_inbox = latest_contact_inboxes_by_inbox[inbox.id]
    source_id = latest_contact_inbox&.source_id.presence || phone_number.delete('+')

    { source_id: source_id, inbox: inbox }
  end

  def sms_contactable_inbox(inbox)
    phone_number = contact_phone_number
    return if phone_number.blank?

    { source_id: phone_number, inbox: inbox }
  end

  def telegram_personal_contactable_inbox(inbox)
    source_id = @contact.additional_attributes['social_telegram_user_id'] || latest_contact_inboxes_by_inbox[inbox.id]&.source_id
    return if source_id.blank?

    { source_id: source_id.to_s, inbox: inbox }
  end

  def telegram_contactable_inbox(inbox)
    source_id = @contact.additional_attributes['social_telegram_user_id'] || latest_contact_inboxes_by_inbox[inbox.id]&.source_id
    return if source_id.blank?

    { source_id: source_id.to_s, inbox: inbox }
  end

  def existing_source_contactable_inbox(inbox)
    source_id = latest_contact_inboxes_by_inbox[inbox.id]&.source_id
    return if source_id.blank?

    { source_id: source_id.to_s, inbox: inbox }
  end

  def twitter_contactable_inbox(inbox)
    source_id = latest_contact_inboxes_by_inbox[inbox.id]&.source_id
    return if source_id.blank?
    return unless inbox.conversations.where(contact: @contact).exists?(
      ["additional_attributes ->> 'type' = ?", 'direct_message']
    )

    { source_id: source_id.to_s, inbox: inbox }
  end

  def twilio_contactable_inbox(inbox)
    phone_number = contact_phone_number
    return if phone_number.blank?

    case inbox.channel.medium
    when 'sms'
      { source_id: phone_number, inbox: inbox }
    when 'whatsapp'
      { source_id: "whatsapp:#{phone_number}", inbox: inbox }
    end
  end

  def contact_phone_number
    @contact_phone_number ||= @contact.phone_number.presence ||
                              phone_number_from_voice_call_session ||
                              phone_number_from_voice_contact_inbox
  end

  def phone_number_from_voice_call_session
    scope = Telephony::CallSession.where(account_id: @contact.account_id, direction: 'inbound')
    scope = scope.where(contact_id: @contact.id).or(scope.where(conversation_id: @contact.conversations.select(:id)))
    raw_phone_number = scope.where.not(from_number: [nil, '']).order(created_at: :desc, id: :desc).pick(:from_number)

    normalize_phone_number(raw_phone_number)
  end

  def phone_number_from_voice_contact_inbox
    raw_phone_number = @contact.contact_inboxes
                               .joins(:inbox)
                               .where(inboxes: { account_id: @contact.account_id, channel_type: 'Channel::Voice' })
                               .where.not(source_id: [nil, ''])
                               .order(created_at: :desc, id: :desc)
                               .pick(:source_id)

    normalize_phone_number(raw_phone_number)
  end

  def normalize_phone_number(value)
    Contacts::PhoneNumberNormalizer.normalize(value) || Contacts::PhoneNumberNormalizer.normalize(value, default_country: 'KZ')
  end

  def loaded_contact_inboxes
    @loaded_contact_inboxes ||= (@contact_inboxes || @contact.contact_inboxes).to_a
  end

  def contact_inboxes_by_identity
    @contact_inboxes_by_identity ||= loaded_contact_inboxes.index_by { |ci| [ci.inbox_id, ci.source_id] }
  end

  def latest_contact_inboxes_by_inbox
    @latest_contact_inboxes_by_inbox ||= loaded_contact_inboxes.each_with_object({}) do |ci, result|
      result[ci.inbox_id] = ci if result[ci.inbox_id].nil? || ci.id > result[ci.inbox_id].id
    end
  end

  def web_widget_conversation_contact_inbox_ids
    @web_widget_conversation_contact_inbox_ids ||=
      Conversation.where(contact_inbox_id: latest_contact_inboxes_by_inbox.values.map(&:id)).distinct.pluck(:contact_inbox_id).to_set
  end

  # The last incoming message of the customer the contact_inbox belongs to: the reply window is the customer's, see
  # Conversations::MessageWindowService
  def last_incoming_message_at(inbox, contact_inbox)
    identities = contact_inboxes_by_identity.values.select { |known| known.inbox_id == inbox.id }.map { |known| [known.id, known.source_id] }
    Conversations::MessageWindowService.customer_ids(identities, contact_inbox&.id)
                                       .filter_map { |id| latest_incoming_message_timestamps[id] }.max
  end

  # { contact_inbox id => time of its last incoming message }
  def latest_incoming_message_timestamps
    @latest_incoming_message_timestamps ||= Conversations::MessageWindowService.latest_by_contact_inbox(
      account_id: @contact.account_id,
      contact_inbox_ids: contact_inboxes_by_identity.values.map(&:id)
    )
  end

  def active_conversation_display_ids
    @active_conversation_display_ids ||= Conversation
                                         .where(account_id: @contact.account_id, contact_id: @contact.id)
                                         .where.not(status: :resolved)
                                         .select('DISTINCT ON (inbox_id) inbox_id, display_id')
                                         .order(Arel.sql('inbox_id, last_activity_at DESC NULLS LAST, id DESC'))
                                         .each_with_object({}) do |conversation, result|
      result[conversation.inbox_id] = conversation.display_id
    end
  end
end

Contacts::ContactableInboxesService.prepend_mod_with('Contacts::ContactableInboxesService')

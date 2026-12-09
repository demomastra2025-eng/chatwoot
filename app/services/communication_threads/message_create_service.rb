# frozen_string_literal: true

# One message of a person, written from the dialog screen: into a channel the person already has a conversation in, or into a
# channel they have none in yet. The first message, call or note of a person who has no dialog yet starts the dialog.
#
# The send commits under the person's shared transaction lock, so
# - a refused send (a template is missing, the channel cannot be reached, the number belongs to someone else) leaves no
#   ContactInbox, conversation, thread or message behind;
# - two staff members who write to the same person at the same moment end up in one dialog: the conversation, its thread and
#   its link are all made inside the transaction, so the second one finds them when it gets the lock and writes into that
#   conversation instead of starting another one (whatever the inbox says about keeping one conversation per person);
# - the same echo_id (the key of one bubble of the screen) is answered with the message it created, never with a second one.
class CommunicationThreads::MessageCreateService
  # code: what the screen shows in plain words, see the ru texts PERSON_DIALOG.ERRORS (nil: an unexpected message).
  # details: what the words need (the name of the other contact when a chat identity is theirs).
  class Error < StandardError
    attr_reader :code, :details

    def initialize(message = nil, code: nil, details: nil)
      super(message)
      @code = code
      @details = details
    end
  end

  class DestinationLocked < StandardError
    attr_reader :record

    def initialize(record)
      @record = record
      super()
    end
  end
  private_constant :DestinationLocked

  REPLAY_WINDOW = 24.hours
  MAX_LOCK_WAIT_RETRIES = 10

  attr_reader :message, :conversation, :communication_thread

  def initialize(contact:, current_user:, params:, accessible_inboxes:, accessible_conversations:)
    @contact = contact
    @current_user = current_user
    @params = params
    @accessible_inboxes = accessible_inboxes
    @accessible_conversations = accessible_conversations
  end

  def perform
    @message = CommunicationThread.uncached { send_or_replay_message! }
    @conversation = @message.conversation
    @communication_thread = person_thread!
    @message
  end

  private

  attr_reader :contact, :current_user, :params, :accessible_inboxes, :accessible_conversations

  def send_or_replay_message!
    CommunicationThread.transaction(requires_new: true) do
      # The previous release takes this same lock before checking echo_id.
      CommunicationThreads::PersonLock.lock!(account_id: contact.account_id, contact_id: contact.id)
      message_for_echo_id || create_message!
    end
  rescue DestinationLocked => e
    # Rollback released the projection lock. Wait for the row on its own,
    # then resolve the destination and check echo_id again.
    raise e.cause if CommunicationThread.current_transaction.open?

    lock_wait_retries = (lock_wait_retries || 0) + 1
    if lock_wait_retries > MAX_LOCK_WAIT_RETRIES
      Rails.logger.warn("[CommunicationThreads] message destination still locked after #{MAX_LOCK_WAIT_RETRIES} retries")
      raise e.cause
    end

    record = e.record
    record.class.transaction { record.class.where(id: record.id).lock.load }
    retry
  end

  def create_message!
    # Read under the lock, so a thread another request has just made is never missed.
    @communication_thread = person_thread
    selected = selected_conversation
    @conversation = selected || start_conversation!
    lock_destination!(conversation, 'FOR UPDATE')
    join_dialog!(conversation) unless selected
    validate_send_capability!
    annotate_delivery_policy_params!
    Messages::MessageBuilder.new(current_user, @conversation, params).perform
  end

  def lock_destination!(record, mode)
    record.lock!("#{mode} NOWAIT")
  rescue ActiveRecord::LockWaitTimeout
    raise DestinationLocked, record
  end

  def person_thread
    CommunicationThread.of_person(account_id: contact.account_id, contact_id: contact.id)
  end

  def person_thread!
    person_thread || raise(ActiveRecord::RecordNotFound, "No communication thread for contact #{contact.id}")
  end

  def message_for_echo_id
    key = params[:echo_id].to_s
    return if key.blank?

    Message.where(account_id: contact.account_id, message_type: Message.message_types[:outgoing])
           .where(conversation_id: accessible_conversations.where(contact_id: contact.id).select(:id))
           .where("messages.additional_attributes ->> 'echo_id' = ?", key)
           .where('messages.created_at > ?', REPLAY_WINDOW.ago)
           .reorder(:id).first
  end

  def selected_conversation
    conversation_by_display_id || linked_conversation_in_selected_inbox
  end

  def matches_selected_destination?(candidate)
    inbox_id = selected_inbox_id
    return false if inbox_id.present? && inbox_id.to_s != candidate.inbox_id.to_s

    contact_inbox = selected_contact_inbox
    contact_inbox.nil? || contact_inbox.id == candidate.contact_inbox_id
  end

  # The dialog's own conversation in the inbox (and, when the screen named the number, for that number): the one in front when the
  # person has several there, see Conversations::CommunicationThreadResolver.front_first.
  def linked_conversation_in_selected_inbox
    inbox_id = selected_inbox_id || selected_contact_inbox&.inbox_id
    return if inbox_id.blank?

    links = accessible_links.where(inbox_id: inbox_id)
    links = links.where(contact_inbox_id: selected_contact_inbox.id) if selected_contact_inbox
    Conversations::CommunicationThreadResolver.front_first(
      Conversation.where(account_id: contact.account_id, id: links.select(:conversation_id)).to_a
    ).first
  end

  # A conversation in a channel the person has none in yet. Under the lock the thread is either there (the conversation joins it,
  # with its status, assignee and team) or not (the conversation starts the dialog). Either way the thread and the link are made
  # inside the send transaction, once the destination row has been locked.
  def start_conversation!
    raise Error.new('Contact is blocked', code: 'contact_blocked') if contact.blocked?

    contact_inbox = find_or_create_contact_inbox!(selected_inbox)
    lock_destination!(contact_inbox, 'FOR NO KEY UPDATE')
    # A conversation created before its thread link may still be reused if the address and permissions match.
    ConversationBuilder.new(
      params: ActionController::Parameters.new(conversation_seed_params(contact_inbox)),
      contact_inbox: contact_inbox,
      started_by: current_user
    ).perform(existing_conversations: accessible_conversations)
  end

  def join_dialog!(conversation)
    conversation.refresh_communication_thread!
    @communication_thread = person_thread
  end

  def selected_inbox
    inbox_id = selected_inbox_id || selected_contact_inbox&.inbox_id
    raise Error.new('Reply channel inbox_id is required', code: 'no_reachable_channel') if inbox_id.blank?

    accessible_inboxes.find(inbox_id)
  end

  def conversation_by_display_id
    # An inbox key selects the inbox directly. The old conversation ID may refer to a different channel.
    return if inbox_id_from_channel_key

    explicit_display_id = conversation_id_from_channel_key
    display_id = explicit_display_id || params[:conversation_id]
    return if display_id.blank?

    candidate = Conversation.where(account_id: contact.account_id, id: accessible_links.select(:conversation_id)).find_by!(display_id: display_id)
    return candidate if private_message? || matches_selected_destination?(candidate)
    return if explicit_display_id.blank?

    raise Error.new('Reply channel conversation does not match the selected inbox or contact inbox', code: 'channel_unavailable')
  end

  def selected_inbox_id
    inbox_id_from_channel_key || params[:target_inbox_id].presence || params[:inbox_id]
  end

  def conversation_id_from_channel_key
    params[:channel_key].to_s.delete_prefix('conversation:') if params[:channel_key].to_s.start_with?('conversation:')
  end

  def inbox_id_from_channel_key
    params[:channel_key].to_s.delete_prefix('inbox:') if params[:channel_key].to_s.start_with?('inbox:')
  end

  # The chat identity of the person in this inbox comes from the channels themselves (Contacts::ContactableInboxesService), never
  # from the client. A chat identity that already belongs to another contact is never taken over or renamed.
  def find_or_create_contact_inbox!(inbox)
    contact_inbox_from_params(inbox) || own_contact_inbox!(inbox)
  end

  def own_contact_inbox!(inbox)
    resolver = Outbound::ContactInboxResolver.new(inbox: inbox, contact: contact)
    source_id = resolver.resolved_source_id
    raise Error.new('Selected channel cannot be reached for this contact', code: 'channel_unavailable') if source_id.blank?

    ensure_person_wrote_there!(inbox)
    contact_inbox = Reminders::PatientSubjectGuard.own_contact_inbox(inbox: inbox, contact: contact, source_id: source_id) { resolver.perform }
    return contact_inbox if contact_inbox.present?

    raise foreign_chat_identity_error(inbox, source_id)
  rescue ActionController::ParameterMissing => e
    raise Error.new(e.message, code: 'channel_unavailable')
  end

  # WhatsApp Web (a personal number) and a Telegram bot do not write first to someone who never wrote there: the screen does not
  # offer them (see CommunicationThreads::ChannelCapabilitiesBuilder), and a request that names one is refused the same way.
  def ensure_person_wrote_there!(inbox)
    return unless CommunicationThreads::ChannelCapabilitiesBuilder::ONLY_AFTER_THE_PERSON_WROTE.include?(inbox.channel_type)
    return if inbox.contact_inboxes.exists?(contact_id: contact.id)

    raise Error.new('This channel can only answer a person who has written there', code: 'channel_unavailable')
  end

  def foreign_chat_identity_error(inbox, source_id)
    owner = ContactInbox.where(inbox_id: inbox.id, source_id: source_id.to_s).where.not(contact_id: contact.id).first&.contact
    Error.new('This chat identity already belongs to another contact', code: 'foreign_chat_identity',
                                                                       details: { contact_name: owner&.display_full_name })
  end

  def contact_inbox_from_params(inbox)
    contact_inbox = selected_contact_inbox
    return if contact_inbox.blank?

    return contact_inbox if contact_inbox.inbox_id == inbox.id

    raise Error.new('Reply channel contact_inbox does not belong to the selected inbox', code: 'channel_unavailable')
  end

  def selected_contact_inbox
    return @selected_contact_inbox if defined?(@selected_contact_inbox)

    contact_inbox_id = params[:target_contact_inbox_id].presence || params[:contact_inbox_id]
    @selected_contact_inbox = contact_inbox_id.blank? ? nil : contact.contact_inboxes.find(contact_inbox_id)
  end

  # The new conversation takes what the person's dialog already has. Without a dialog it is open and the builder decides the
  # assignee (the owner of the person when he works in this inbox, otherwise the sender).
  def conversation_seed_params(contact_inbox)
    {
      status: seed_status,
      assignee_id: communication_thread&.assignee_id,
      team_id: communication_thread&.team_id,
      priority: communication_thread&.priority,
      additional_attributes: {
        source: 'communication_thread',
        communication_thread_unified_inbox: true
      }.merge(communication_thread.present? ? { communication_thread_id: communication_thread.display_id } : {})
        .merge(telegram_chat_attributes(contact_inbox))
    }.compact
  end

  # A Telegram bot writes to the chat id of the conversation, which for a person the bot has never heard from is the Telegram id.
  def telegram_chat_attributes(contact_inbox)
    return {} unless contact_inbox.inbox.channel_type == 'Channel::Telegram'

    { chat_id: contact_inbox.source_id }
  end

  def seed_status
    return communication_thread.status if communication_thread.present? && CommunicationThread.statuses.key?(communication_thread.status)

    'open'
  end

  def validate_send_capability!
    capability = channel_capability_for(conversation)
    raise Error.new('Selected channel is not available for this communication thread', code: 'channel_unavailable') if capability.blank?

    validate_template_requirement!(capability)
    validate_text_delivery!(capability)
  end

  def validate_template_requirement!(capability)
    # A private note never reaches the customer, so the WhatsApp Cloud 24-hour template rule does not apply to it.
    return if private_message?
    return unless capability[:requires_template] && params[:template_params].blank?

    raise Error.new('Selected channel requires a template message', code: 'template_required')
  end

  def validate_text_delivery!(capability)
    return if private_message?

    raise Error.new('Selected channel cannot send messages: voice_call_only', code: 'channel_unavailable') if voice_channel?

    return if capability[:can_send_text] || capability[:requires_template]

    reason = capability[:disabled_reason].presence || 'not_replyable'
    raise Error.new("Selected channel cannot send messages: #{reason}", code: 'channel_unavailable')
  end

  def annotate_delivery_policy_params!
    delivery_policy = Outbound::DeliveryPolicy.evaluate(
      conversation: conversation,
      inbox: conversation.inbox,
      content_kind: normalized_content_kind,
      template_params: params[:template_params],
      attachments: Array(params[:attachments]).compact_blank,
      private_note: private_message?
    )
    unless delivery_policy.allowed?
      raise Error.new(delivery_policy.reason, code: delivery_policy.requires_template ? 'template_required' : 'channel_unavailable')
    end

    params[:delivery_policy] = delivery_policy.as_json unless private_message?
  end

  def normalized_content_kind
    normalized = params[:content_kind].to_s.strip
    return normalized if normalized.present?
    return 'channel_template' if channel_templates_supported? && params[:template_params].present?

    'free_text'
  end

  def channel_templates_supported?
    Outbound::ChannelTemplateCatalog.new(inbox: conversation.inbox).supports_channel_templates?
  end

  def private_message?
    ActiveModel::Type::Boolean.new.cast(params[:private])
  end

  def voice_channel?
    conversation.inbox.channel_type == 'Channel::Voice'
  end

  def channel_capability_for(conversation)
    capabilities.find do |capability|
      String(capability[:conversation_id]) == String(conversation.display_id) ||
        String(capability[:inbox_id]) == String(conversation.inbox_id)
    end
  end

  def capabilities
    @capabilities ||= CommunicationThreads::ChannelCapabilitiesBuilder.new(
      links: accessible_links.includes(:conversation, :contact_inbox, inbox: :channel),
      contact: contact,
      available_inboxes: accessible_inboxes,
      include_unlinked: true,
      deduplicate_linked: false
    ).perform
  end

  # The links of the person's dialog that this user may open (none while the person has no dialog).
  def accessible_links
    return CommunicationThreadConversation.none if communication_thread.blank?

    CommunicationThreadConversation.where(
      account_id: contact.account_id,
      communication_thread_id: communication_thread.id,
      conversation_id: accessible_conversations.select(:id)
    )
  end
end

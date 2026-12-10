# frozen_string_literal: true

# The conversation history the agent of a reply suggestion receives, in the OpenAI message format.
#
# Every image of the history is described (parallel and cached, see ImageDescriber), so the agent knows what each image shows. The
# agent receives that text only, never the pixels or a link to the image (see Captain::OpenAiMessageBuilderService). The budget
# (Captain::Conversation::HistoryBudget) limits the text of the documents.
class Captain::ReplySuggestion::HistoryBuilder
  FALLBACK_USER_PROMPT = 'Suggest the next reply for the customer based on the conversation and context.'
  # A voice note with no transcript: the agent reads that it exists and that its words are not known (suggestion eval 27.10: the
  # operator's voice notes had no transcript, the agent saw "Message without content", started the booking again and asked for
  # data the patient had given, when the patient only thanked). A transcript, when there is one, is the text of the message.
  PATIENT_VOICE_NOTE = '[Voice message of the patient; its words are not available to you]'
  STAFF_VOICE_NOTE = '[Voice note of a staff member; its words are not available to you]'

  pattr_initialize [:account!, :conversation!, :user, :account_user, :require_user_authorization]

  def perform
    messages, quoted_reply_ids = history_messages_with_quoted_ids
    cutoff = self.class.cutoff_for(conversation)
    reference_time = Time.current
    sync_customer_profile(messages, reference_time: reference_time, cutoff: cutoff)
    descriptions = describe_images(messages)
    budget = Captain::Conversation::HistoryBudget.new
    # Newest first: the budget of the documents is spent on the latest messages. Then back to the order of the conversation.
    history = messages.reverse.map do |message|
      history_entry(message, budget, descriptions, reference_time, protected: quoted_reply_ids.include?(message.id))
    end.reverse
    history << { role: 'user', content: FALLBACK_USER_PROMPT } if history.none? { |entry| entry[:role] == 'user' }
    history
  end

  # Reuse requires a real boundary before the reference answer, never just a cutoff flag.
  def self.safe_for_shadow?(record, inbound:, human:)
    return false unless record && record['history_cutoff']
    return false unless record.values_at('account_id', 'conversation_id', 'based_on_message_id') ==
                        [inbound.account_id, inbound.conversation_id, inbound.id]

    anchor = Captain::Conversation::ControlService.messages_scope(inbound.conversation).find_by(id: record['last_message_id'])
    return false unless anchor

    boundary = [anchor.created_at, anchor.id]
    (boundary <=> [inbound.created_at, inbound.id]) <= 0 && (boundary <=> [human.created_at, human.id]).negative?
  end

  def self.cutoff_for(conversation, request_id: nil)
    record = cutoff_record(conversation, request_id)
    return unless record

    anchor = cutoff_anchor(conversation, record['last_message_id'])
    return { empty: true } unless anchor

    anchor_time = Captain::Memory::TimeContext.parse_time(record['history_anchor_created_at']) || anchor.created_at
    { anchor_time: anchor_time, anchor_id: anchor.id, empty: false }
  end

  def self.cutoff_record(conversation, request_id)
    return if conversation.blank?

    effective_id = request_id.presence || Captain::ReplySuggestion::RunControl.current&.request_id
    record = Captain::ReplySuggestion::RequestStore.fetch_raw(effective_id)
    record if record && record['history_cutoff']
  end

  def self.cutoff_anchor(conversation, message_id)
    Captain::Conversation::ControlService
      .messages_scope(conversation)
      .where(message_type: [:incoming, :outgoing], private: false)
      .find_by(id: message_id)
  end

  def self.permitted_conversation_ids(conversation, **)
    permitted_conversations(conversation, **).map(&:id)
  end

  def self.permitted_conversations(conversation, user: nil, account_user: nil, require_user_authorization: false)
    thread = conversation.communication_thread
    candidates = if thread
                   thread.conversations.where(account_id: conversation.account_id)
                 else
                   Conversation.where(account_id: conversation.account_id, id: conversation.id)
                 end
    Captain::Conversation::ContextMemory.permitted_conversations(
      candidates,
      conversation: conversation,
      user: user,
      account_user: account_user,
      require_user_authorization: require_user_authorization == true,
      include_current: true
    )
  end

  private

  def history_messages_with_quoted_ids
    permitted = self.class.permitted_conversations(
      conversation, user: user, account_user: account_user, require_user_authorization: require_user_authorization
    )
    scope = Message.where(account_id: conversation.account_id, conversation_id: permitted.map(&:id))
    limit = Captain::Assistant::HISTORY_MESSAGE_LIMIT
    scope = Captain::Conversation::ContextMemory.exclude_cross_inbox_campaign_broadcasts(
      bounded_history(scope.where(message_type: [:incoming, :outgoing], private: false)), conversation: conversation
    )
    messages = if limit.positive?
                 scope.reorder(created_at: :desc, id: :desc).limit(limit).to_a.reverse
               else
                 scope.reorder(created_at: :asc, id: :asc).to_a
               end
    quoted_replies = Captain::Conversation::ContextMemory.quoted_reply_messages(scope, recent_messages: messages)
    merge_quoted_replies!(messages, quoted_replies)
    ActiveRecord::Associations::Preloader.new(
      records: messages, associations: [:conversation, { inbox: :channel }], available_records: permitted
    ).call
    [messages, quoted_replies.to_set(&:id)]
  end

  def merge_quoted_replies!(messages, quoted_replies)
    existing_ids = messages.to_set(&:id)
    added = false
    quoted_replies.each do |quoted_reply|
      next if existing_ids.include?(quoted_reply.id)

      messages << quoted_reply
      existing_ids << quoted_reply.id
      added = true
    end
    messages.sort_by! { |msg| [msg.created_at, msg.id] } if added
  end

  def bounded_history(scope)
    request_id = Captain::ReplySuggestion::RunControl.current&.request_id
    record = Captain::ReplySuggestion::RequestStore.fetch_raw(request_id)
    return scope unless record && record['history_cutoff']

    boundary = history_boundary(scope, record)
    boundary ? scope.where('(messages.created_at, messages.id) <= (?, ?)', *boundary) : scope.none
  end

  def history_boundary(scope, record)
    last_id = record['last_message_id']
    return if last_id.blank?

    anchor = scope.find_by(id: last_id)
    time = record['history_anchor_created_at'] || anchor&.created_at
    [time, anchor ? anchor.id : last_id] if time.present?
  end

  def describe_images(messages)
    targets = messages.flat_map { |message| message_builder(message).describable_images }
    return {} if targets.empty?

    Captain::ReplySuggestion::ImageDescriber.new(account: account, targets: targets).perform
  end

  def message_builder(message, budget: nil, descriptions: nil)
    Captain::OpenAiMessageBuilderService.new(message: message, budget: budget, image_descriptions: descriptions)
  end

  # sent_at: the runner writes each message after its send time and gives the time of the message being answered to the prompt
  # clock (see Captain::Assistant::RunPayloadHelper#stamped_content): a suggestion often answers a message of an earlier day.
  def history_entry(message, budget, descriptions, reference_time = Time.current, protected: false)
    entry = {
      content: entry_content(message, budget, descriptions),
      role: message.message_type == 'incoming' ? 'user' : 'assistant',
      sent_at: message.created_at
    }
    entry[:protected] = true if protected
    entry[:voice_call] = true if message.voice_call?
    agent_name = Captain::Memory::MessageClassifier.safe_hash(message.additional_attributes)['agent_name'].presence
    entry[:agent_name] = agent_name if agent_name.present?
    Captain::Memory::TimeContext.annotate_history_entry!(
      entry, message, now: reference_time, time_zone: conversation.inbox&.timezone
    )
  end

  def sync_customer_profile(messages, reference_time: Time.current, cutoff: nil)
    contact = conversation&.contact
    return if messages.blank? || !Captain::Memory::CustomerProfileStore.valid_conversation_contact?(
      conversation: conversation, contact: contact, account: account
    )

    Captain::Memory::CustomerProfileStore.sync_from_messages!(
      contact, messages: messages, time_zone: conversation.inbox&.timezone, now: reference_time,
               account: account, conversation: conversation,
               as_of: cutoff&.dig(:anchor_time), cutoff_message_id: cutoff&.dig(:anchor_id)
    )
  rescue StandardError => e
    Rails.logger.warn("Captain reply suggestion profile sync skipped: #{e.class}: #{e.message}")
  end

  def entry_content(message, budget, descriptions)
    content = message_builder(message, budget: budget, descriptions: descriptions).generate_content
    return content unless content == Captain::OpenAiMessageBuilderService::EMPTY_CONTENT
    return content unless message.attachments.any? { |item| item.file_type == 'audio' }

    message.message_type == 'incoming' ? PATIENT_VOICE_NOTE : STAFF_VOICE_NOTE
  end
end

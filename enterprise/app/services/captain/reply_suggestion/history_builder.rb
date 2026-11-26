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

  pattr_initialize [:account!, :conversation!]

  def perform
    messages, quoted_reply_id = history_messages_with_quoted_id
    descriptions = describe_images(messages)
    budget = Captain::Conversation::HistoryBudget.new
    # Newest first: the budget of the documents is spent on the latest messages. Then back to the order of the conversation.
    history = messages.reverse.map { |message| history_entry(message, budget, descriptions, protected: message.id == quoted_reply_id) }.reverse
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

  private

  def history_messages_with_quoted_id
    limit = Captain::Assistant::HISTORY_MESSAGE_LIMIT
    scope = bounded_history(
      Captain::Conversation::ControlService
        .messages_scope(conversation)
        .where(message_type: [:incoming, :outgoing])
        .where(private: false)
    )
    messages = if limit.positive?
                 scope.reorder(created_at: :desc, id: :desc).limit(limit).to_a.reverse
               else
                 scope.reorder(created_at: :asc, id: :asc).to_a
               end
    quoted_reply = quoted_reply_message(scope)
    if quoted_reply && messages.none? { |msg| msg.id == quoted_reply.id }
      messages << quoted_reply
      messages.sort_by! { |msg| [msg.created_at, msg.id] }
    end
    [messages, quoted_reply&.id]
  end

  def quoted_reply_message(scope)
    latest_inbound = scope.where(message_type: :incoming).reorder(created_at: :desc, id: :desc).first
    reply_id = Message.attributes_hash(latest_inbound&.content_attributes)['in_reply_to']
    scope.find_by(id: reply_id) if reply_id.present?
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
  def history_entry(message, budget, descriptions, protected: false)
    entry = {
      content: entry_content(message, budget, descriptions),
      role: message.message_type == 'incoming' ? 'user' : 'assistant',
      sent_at: message.created_at
    }
    entry[:protected] = true if protected
    entry[:voice_call] = true if message.voice_call?
    agent_name = message.additional_attributes.to_h['agent_name'].presence
    entry[:agent_name] = agent_name if agent_name.present?
    entry
  end

  def entry_content(message, budget, descriptions)
    content = message_builder(message, budget: budget, descriptions: descriptions).generate_content
    return content unless content == Captain::OpenAiMessageBuilderService::EMPTY_CONTENT
    return content unless message.attachments.any? { |item| item.file_type == 'audio' }

    message.message_type == 'incoming' ? PATIENT_VOICE_NOTE : STAFF_VOICE_NOTE
  end
end

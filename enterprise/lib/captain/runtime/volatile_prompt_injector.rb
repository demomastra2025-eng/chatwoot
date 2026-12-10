# frozen_string_literal: true

# Injects the per-request volatile system prompt (clock, patient context, RAG FAQ,
# part data, finalization note) transiently into the latest user turn outside
# messages[0], preserving a byte-identical static developer prefix for provider
# prompt caching while guaranteeing zero leakage into persisted conversation_history.
module Captain::Runtime::VolatilePromptInjector
  module_function

  def ask(chat, input, volatile:, **, &)
    return Llm::Runtime.ask(chat, input, **, &) if volatile.blank?

    existing_message_ids = snapshot_message_ids(chat)
    ask_input = prepend_to_content(volatile, input)
    Llm::Runtime.ask(chat, ask_input, **, &)
  ensure
    restore_asked_message!(chat, existing_message_ids, input, volatile) if volatile.present?
  end

  def complete(chat, volatile:, **, &)
    return Llm::Runtime.complete(chat, **, &) if volatile.blank?

    target = last_user_message(chat)
    return complete_with_ephemeral_user_message(chat, volatile, **, &) unless target

    original_content = target.content
    target.content = prepend_to_content(volatile, original_content)
    Llm::Runtime.complete(chat, **, &)
  ensure
    target.content = original_content if target
  end

  def prepend_to_content(volatile, content)
    return content if volatile.blank?

    if content.is_a?(RubyLLM::Content)
      combined_text = [volatile, content.text.to_s.presence].compact.join("\n\n")
      RubyLLM::Content.new(combined_text).tap do |copy|
        copy.attachments.concat(content.attachments) if content.attachments.present?
      end
    else
      [volatile, content.to_s.presence].compact.join("\n\n")
    end
  end

  def snapshot_message_ids(chat)
    return Set.new unless chat.respond_to?(:messages) && chat.messages.is_a?(Array)

    chat.messages.each_with_object(Set.new) { |message, ids| ids << message.object_id }
  end
  private_class_method :snapshot_message_ids

  def last_user_message(chat)
    return unless chat.respond_to?(:messages) && chat.messages.is_a?(Array)

    chat.messages.reverse.find { |message| message.respond_to?(:role) && message.role == :user && message.respond_to?(:content=) }
  end
  private_class_method :last_user_message

  def restore_asked_message!(chat, existing_message_ids, original_input, volatile)
    return unless chat.respond_to?(:messages) && chat.messages.is_a?(Array)

    message = find_asked_user_message(chat.messages, existing_message_ids, volatile)
    return unless message

    message.content = restored_content(original_input, message.content, volatile)
  end
  private_class_method :restore_asked_message!

  def find_asked_user_message(messages, existing_message_ids, volatile)
    added_user_messages = messages.select do |message|
      existing_message_ids.exclude?(message.object_id) &&
        message.respond_to?(:role) && message.role == :user &&
        message.respond_to?(:content=)
    end
    added_user_messages.find { |message| current_text(message.content).start_with?(volatile) } || added_user_messages.first
  end
  private_class_method :find_asked_user_message

  def restored_content(original_input, current_content, volatile)
    return original_input unless attachments_stripped?(original_input, current_content)

    stripped_text = strip_volatile_prefix(current_text(current_content), volatile).presence || 'Message without content'
    current_content.is_a?(RubyLLM::Content) ? RubyLLM::Content.new(stripped_text) : stripped_text
  end
  private_class_method :restored_content

  def attachments_stripped?(original_input, current_content)
    return false unless original_input.is_a?(RubyLLM::Content) && original_input.attachments.present?

    !current_content.is_a?(RubyLLM::Content) || current_content.attachments.blank?
  end
  private_class_method :attachments_stripped?

  def current_text(content)
    content.is_a?(RubyLLM::Content) ? content.text.to_s : content.to_s
  end
  private_class_method :current_text

  def strip_volatile_prefix(text, volatile)
    return text.delete_prefix("#{volatile}\n\n") if text.start_with?("#{volatile}\n\n")
    return text.delete_prefix(volatile) if text.start_with?(volatile)

    text
  end
  private_class_method :strip_volatile_prefix

  def complete_with_ephemeral_user_message(chat, volatile, **, &)
    return Llm::Runtime.complete(chat, **, &) unless chat.respond_to?(:messages) && chat.messages.is_a?(Array)

    ephemeral = RubyLLM::Message.new(role: :user, content: volatile)
    chat.messages << ephemeral
    Llm::Runtime.complete(chat, **, &)
  ensure
    chat.messages.reject! { |message| message.equal?(ephemeral) } if ephemeral && chat.respond_to?(:messages) && chat.messages.is_a?(Array)
  end
  private_class_method :complete_with_ephemeral_user_message
end

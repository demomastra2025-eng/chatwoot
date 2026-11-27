# frozen_string_literal: true

module Llm; end

# Handles opted-in static system/developer prefix redaction on top-level chat payloads:
# messages[0] (system/developer) receives a deterministic, stateless IIN-only guard
# ([IIN_REDACTED]) so static clinic config stays byte-identical across conversations
# for provider prompt caching, while messages[1..] still receive full conversation-scoped
# PII/IIN redaction.
module Llm::OutboundStaticPrefixRedactor
  STATE_KEY = :llm_outbound_iin_redactor_static_system_prefix
  STATIC_SYSTEM_ROLES = %w[system developer].to_set.freeze
  REDACTED_PLACEHOLDER = '[IIN_REDACTED]'

  module_function

  def active?
    ActiveSupport::IsolatedExecutionState[STATE_KEY] == true
  end

  def with_scope(enabled: true)
    previous = ActiveSupport::IsolatedExecutionState[STATE_KEY]
    ActiveSupport::IsolatedExecutionState[STATE_KEY] = enabled ? true : false
    yield
  ensure
    ActiveSupport::IsolatedExecutionState[STATE_KEY] = previous
  end

  def redact_root_hash(hash, full_redactor, message_redactor: full_redactor)
    messages_key = root_messages_key(hash)
    messages = messages_key ? hash[messages_key] : nil
    return full_redactor.call(hash) unless static_system_message_array?(messages)

    redacted_messages = [
      redact_static_message(messages.first),
      *messages.drop(1).map { |message| message_redactor.call(message) }
    ]
    redacted_rest = full_redactor.call(hash.except(messages_key))
    hash.each_with_object({}) do |(key, _), copy|
      copy[key] = key == messages_key ? redacted_messages : redacted_rest[key]
    end
  end

  def redact_static_message(value)
    case value
    when String then redact_static_iin_text(value)
    when Array then value.map { |item| redact_static_message(item) }
    when Hash then redact_static_hash(value)
    else value
    end
  end

  def root_messages_key(hash)
    return :messages if hash.key?(:messages)
    return 'messages' if hash.key?('messages')

    nil
  end
  private_class_method :root_messages_key

  def static_system_message_array?(messages)
    return false unless messages.is_a?(Array) && messages.first.is_a?(Hash)

    role = (messages.first[:role] || messages.first['role']).to_s.strip.downcase
    STATIC_SYSTEM_ROLES.include?(role)
  end
  private_class_method :static_system_message_array?

  def redact_static_hash(hash)
    binary_media = binary_media_hash?(hash)
    hash.each_with_object({}) do |(key, item), copy|
      copy[key] = redact_static_entry(key.to_s, item, binary_media: binary_media)
    end
  end
  private_class_method :redact_static_hash

  def redact_static_entry(key_str, item, binary_media:)
    return item if skip_scalar_entry?(key_str, item, binary_media)
    return REDACTED_PLACEHOLDER if sensitive_iin_entry?(key_str, item)

    redact_static_message(item)
  end
  private_class_method :redact_static_entry

  def skip_scalar_entry?(key_str, item, binary_media)
    return false if item.is_a?(Hash) || item.is_a?(Array)

    Llm::OutboundIinRedactor::SCALAR_SKIP_KEYS.include?(key_str) ||
      (binary_media && key_str == 'data' && item.is_a?(String))
  end
  private_class_method :skip_scalar_entry?

  def binary_media_hash?(hash)
    keys = hash.keys.map(&:to_s)
    return true if keys.include?('mime_type') || keys.include?('media_type')
    return true if keys.include?('data') && keys.include?('format')

    (hash['type'] || hash[:type]).to_s == 'base64'
  end
  private_class_method :binary_media_hash?

  def sensitive_iin_entry?(key_str, item)
    key_str.strip.match?(Llm::OutboundIinRedactor::SENSITIVE_HASH_KEY_PATTERN) &&
      (item.is_a?(String) || item.is_a?(Integer)) &&
      Scheduling::IinValidator.iin_like?(item)
  end
  private_class_method :sensitive_iin_entry?

  def redact_static_iin_text(text)
    return text unless candidate_iin_text?(text)

    safe = text.valid_encoding? ? text : text.scrub
    redacted = apply_static_iin_redactions(safe)
    redacted == safe ? text : redacted
  end
  private_class_method :redact_static_iin_text

  def candidate_iin_text?(text)
    text.is_a?(String) &&
      !text.match?(Scheduling::IinValidator::DATA_URI_BASE64_PREFIX) &&
      text.count('0-9') >= 12
  end
  private_class_method :candidate_iin_text?

  def apply_static_iin_redactions(safe)
    labeled = safe.gsub(Scheduling::IinValidator::LABELED_IIN_PATTERN) do
      "#{Regexp.last_match(1)}#{REDACTED_PLACEHOLDER}"
    end
    labeled.gsub(Scheduling::IinValidator::PROTECTED_OR_CANDIDATE_PATTERN) do |match|
      candidate = Regexp.last_match[:iin]
      candidate && Scheduling::IinValidator.birth_date_iin_candidate?(candidate) ? REDACTED_PLACEHOLDER : match
    end
  end
  private_class_method :apply_static_iin_redactions
end

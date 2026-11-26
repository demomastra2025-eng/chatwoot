# frozen_string_literal: true

require 'json'
require_relative 'iin_token_vault'
require_relative 'pii_session_pseudonymizer'
require_relative 'egress_guard'

module Llm; end

# Server-side pre-LLM redaction gateway guaranteeing that Kazakhstan 12-digit personal IINs
# and patient PII (contact card FIO, email, and phone numbers) never leave OneLink to external LLM providers
# (chat completions, tool results, decisions, embeddings, rerank, moderation or transcription prompts).
# rubocop:disable Metrics/ModuleLength
module Llm::OutboundIinRedactor
  SCALAR_SKIP_KEYS = %w[
    id tool_call_id call_id model file_data
    signature thought_signature input_audio format mime_type media_type
    audio_data image_data media_data content_base64 base64 bytes binary
  ].to_set.freeze
  SIP_AOR_VALUE_PATTERN = /\Asips?:[^\s@]+@[^\s@]+\z/i
  MEDIA_CONTAINER_SKIP_KEYS = %w[input_audio audio].to_set.freeze
  SCHEMA_SKIP_KEYS = %w[tools tool_choice response_format].to_set.freeze
  SENSITIVE_HASH_KEY_PATTERN = /\A(?:(?:medelement_)?iin|client_identifier|иин|жсн)\z/i
  SENSITIVE_PHONE_KEY_PATTERN = /\A(?:phone|phone_number|client_phone|patient_phone|contact_phone|caller_number|from_number|to_number)\z/i
  SENSITIVE_EMAIL_KEY_PATTERN = /\A(?:email|client_email|patient_email|contact_email)\z/i
  PATIENT_SCOPED_PHONE_KEY_PATTERN = /\A(?:client_phone|patient_phone|contact_phone|caller_number)\z/i
  PATIENT_SCOPED_EMAIL_KEY_PATTERN = /\A(?:client_email|patient_email|contact_email)\z/i
  PATIENT_CONTACT_CONTAINER_KEYS = %w[
    contact contacts patient patients patient_contact patient_contacts client clients customer customers
  ].to_set.freeze
  PATIENT_CONTAINER_NESTED_DATA_KEYS = %w[data profile attributes details info person metadata].to_set.freeze
  PATIENT_REF_PREFIXES = %w[contact: patient: client: customer:].freeze
  SENSITIVE_PATIENT_NAME_KEY_PATTERN = /
    \A(?:client_name|patient_name|contact_name|customer_name|display_full_name|
       client_first_name|client_last_name|client_middle_name|client_patronymic|
       patient_first_name|patient_last_name|patient_middle_name|patient_patronymic|
       contact_first_name|contact_last_name|contact_middle_name|contact_patronymic)\z
  /ix
  PATIENT_CONTAINER_NAME_KEY_PATTERN = /\A(?:name|first_name|last_name|middle_name|patronymic|full_name)\z/i
  GENERIC_PERSON_NAME_INDICATOR_KEYS = %w[first_name last_name middle_name patronymic full_name].to_set.freeze
  STRICT_PATIENT_CONTACT_INDICATOR_KEYS = %w[
    contact_id patient_id patient_contact_id client_id customer_id lead_id subscriber_id
    phone_number client_phone patient_phone contact_phone caller_number
    client_email patient_email contact_email
    iin medelement_iin client_identifier birth_date date_of_birth dob
    client_name patient_name contact_name display_full_name customer_name
  ].to_set.freeze
  PATIENT_CONTACT_ENTITY_INDICATOR_KEYS = (STRICT_PATIENT_CONTACT_INDICATOR_KEYS | GENERIC_PERSON_NAME_INDICATOR_KEYS).freeze
  MAX_EMBEDDED_JSON_SCAN_ATTEMPTS = 64
  TRUNCATED_JSON_NAME_FIELD_PATTERN = /
    "(name|first_name|last_name|middle_name|patronymic|full_name)"
    [[:space:]]*:[[:space:]]*"([^"\\…\r\n]{2,120})(["…])?
  /ix
  DOCTOR_ROLE_KEY_PATTERN = /\A(?:specialist|specialist_name|doctor|doctor_name|resource_name|physician|physician_name)\z/i
  DOCTOR_RESOURCE_CONTAINER_KEYS = %w[resource resources specialist specialists doctor doctors physician physicians].to_set.freeze
  DOCTOR_RESOURCE_NESTED_WRAPPER_KEYS = %w[
    items data results list records entries rows nodes values
    resource resources specialist specialists doctor doctors physician physicians
  ].to_set.freeze
  PATIENT_ENTITY_KIND_VALUES = %w[contact patient client customer].to_set.freeze
  NON_RESOURCE_KIND_VALUES = %w[contact patient client customer appointment user lead].to_set.freeze
  STRICT_PATIENT_OR_CONTACT_INDICATOR_KEYS = %w[
    contact_id patient_id patient_contact_id client_id customer_id lead_id subscriber_id
    appointment_id conversation_id
    phone phone_number client_phone patient_phone contact_phone caller_number
    email client_email patient_email contact_email
    iin medelement_iin client_identifier birth_date date_of_birth dob
    client_name patient_name contact_name display_full_name customer_name
    contact patient patient_contact
    starts_at ends_at scheduled_at
  ].to_set.freeze
  PATIENT_OR_CONTACT_INDICATOR_KEYS = (STRICT_PATIENT_OR_CONTACT_INDICATOR_KEYS | GENERIC_PERSON_NAME_INDICATOR_KEYS).freeze

  module RubyLlmConnectionPatch
    def post(url, payload, &)
      Llm::EgressGuard.check!
      super(url, Llm::OutboundIinRedactor.redact_payload(payload), &)
    end

    private

    def setup_middleware(faraday)
      # RubyLLM installs its retry middleware first. This inner middleware runs
      # for every adapter attempt, including retries inside a single #post.
      faraday.use Llm::EgressGuard::Middleware
      super
    end
  end

  module_function

  def redaction_enabled? = true

  def redact_text(text)
    return text unless text.is_a?(String)

    safe = Llm::PiiSessionPseudonymizer.safe_utf8_text(text)
    return safe if safe.empty? || safe.match?(Scheduling::IinValidator::DATA_URI_BASE64_PREFIX)

    after_iin = Scheduling::IinValidator.tokenize_or_redact_text(safe)
    if Llm::PiiSessionPseudonymizer.active?
      Llm::PiiSessionPseudonymizer.mask_text(after_iin)
    else
      Llm::PiiSessionPseudonymizer.redact_text_stateless(after_iin, account_id: resolve_account_id)
    end
  end

  def redact_iin_only(value)
    case value
    when String then Scheduling::IinValidator.tokenize_or_redact_text(value)
    when Array then value.map { |item| redact_iin_only(item) }
    when Hash then value.transform_values { |item| redact_iin_only(item) }
    else value
    end
  end

  def redact_payload(value)
    redact_value(value, patient_contact: false, doctor_resource: false, protocol_skips: true)
  end

  def redact_value(value, patient_contact: false, doctor_resource: false, protocol_skips: true)
    case value
    when String
      redact_json_or_text(value, patient_contact: patient_contact, doctor_resource: doctor_resource)
    when Array
      value.map { |item| redact_value(item, patient_contact: patient_contact, doctor_resource: doctor_resource, protocol_skips: protocol_skips) }
    when Hash
      redact_hash(value, patient_contact: patient_contact, doctor_resource: doctor_resource, protocol_skips: protocol_skips)
    else
      value
    end
  end

  def redact_json_or_text(text, patient_contact: false, doctor_resource: false)
    safe = Llm::PiiSessionPseudonymizer.safe_utf8_text(text)
    return redact_text(safe) unless Llm::PiiSessionPseudonymizer.active?

    whole = redact_whole_json_string(safe, patient_contact: patient_contact, doctor_resource: doctor_resource)
    return whole unless whole.nil?

    return redact_embedded_json_text(safe) if safe.include?('{') || safe.include?('[')

    redact_text(safe)
  end

  def redact_whole_json_string(safe, patient_contact:, doctor_resource:)
    stripped = safe.strip
    return nil unless json_container_string?(stripped)

    parsed = parse_json_container(stripped)
    return nil unless parsed

    redacted = redact_value(parsed, patient_contact: patient_contact, doctor_resource: doctor_resource, protocol_skips: false)
    redacted == parsed ? safe : JSON.generate(redacted)
  end

  def redact_embedded_json_text(text)
    segments = collect_embedded_json_segments(text)
    return redact_text_with_truncated_json_context(text, 0, text.length) if segments.empty?

    out = +''
    pos = 0
    segments.each do |start_idx, end_idx, replacement|
      out << redact_text_with_truncated_json_context(text, pos, start_idx) if start_idx > pos
      out << replacement
      pos = end_idx
    end
    out << redact_text_with_truncated_json_context(text, pos, text.length) if pos < text.length
    out
  end

  def collect_embedded_json_segments(text)
    segments = []
    cursor = 0
    attempts = 0
    while (idx = next_json_start_index(text, cursor)) && attempts < MAX_EMBEDDED_JSON_SCAN_ATTEMPTS
      attempts += 1
      span_end, parsed = extract_embedded_json_span(text, idx)
      if parsed
        roles = json_context_roles_at(text, idx)
        redacted = redact_embedded_json_object(parsed, text[idx...span_end], patient_contact: roles[0], doctor_resource: roles[1])
        segments << [idx, span_end, redacted]
        cursor = span_end
      else
        cursor = idx + 1
      end
    end
    segments
  end

  def redact_embedded_json_object(parsed, original_slice, patient_contact: false, doctor_resource: false)
    redacted = redact_value(parsed, patient_contact: patient_contact, doctor_resource: doctor_resource, protocol_skips: false)
    redacted == parsed ? original_slice : JSON.generate(redacted)
  end

  def redact_text_with_truncated_json_context(full_text, slice_start, slice_end)
    slice = full_text[slice_start...slice_end]
    return redact_text(slice) unless slice.include?('"')

    preserved = collect_truncated_json_doctor_spans(full_text, slice, slice_start)
    return redact_text(slice) if preserved.empty?

    rebuild_slice_with_preserved_spans(slice, preserved)
  end

  def collect_truncated_json_doctor_spans(full_text, slice, slice_start)
    spans = []
    pos = 0
    while (match = TRUNCATED_JSON_NAME_FIELD_PATTERN.match(slice, pos))
      spans << [match.begin(0), match.end(0)] if preserved_truncated_json_doctor?(full_text, slice_start, match)
      pos = match.end(0)
    end
    spans
  end

  def preserved_truncated_json_doctor?(full_text, slice_start, match)
    return false unless Llm::PiiSessionPseudonymizer.confirmed_clinic_doctor_name?(match[2], account_id: resolve_account_id)

    patient_ctx, doctor_ctx = json_context_roles_at(full_text, slice_start + match.begin(0))
    doctor_ctx && !patient_ctx && !truncated_object_has_patient_key_after?(full_text, slice_start + match.end(0))
  end

  def rebuild_slice_with_preserved_spans(slice, spans)
    out = +''
    cursor = 0
    spans.each do |s_start, s_end|
      out << redact_text(slice[cursor...s_start]) if s_start > cursor
      out << slice[s_start...s_end]
      cursor = s_end
    end
    out << redact_text(slice[cursor..]) if cursor < slice.length
    out
  end

  def json_context_roles_at(text, target_idx)
    stack = []
    i = 0
    i = advance_json_context_stack(text, i, target_idx, stack) while i < target_idx
    resolve_json_stack_roles(stack)
  end

  def advance_json_context_stack(text, idx, limit, stack)
    ch = text[idx]
    return consume_json_context_string(text, idx, limit, stack) if ch == '"' && stack.any?
    return push_json_context_frame(ch, stack, idx, text) if ch == '{' || ch == '['

    update_json_stack_punctuation(ch, stack)
    idx + 1
  end

  def push_json_context_frame(open_ch, stack, idx, text)
    return idx + 1 if open_ch == '[' && text[idx, 5].match?(/\A\[(?:PII|IIN)_/)

    child_patient, child_doctor = resolve_json_stack_roles(stack)
    stack << { open: open_ch, patient: child_patient, doctor: child_doctor, key: nil, expect_value: false, resource_ref: false, patient_ref: false }
    idx + 1
  end

  def update_json_stack_punctuation(char, stack)
    return if stack.empty?

    return close_json_context_frame(char, stack) if char == '}' || char == ']'
    return unless char == ',' && stack.last[:open] == '{'

    stack.last[:key] = nil
    stack.last[:expect_value] = false
  end

  def close_json_context_frame(char, stack)
    expected_open = char == '}' ? '{' : '['
    stack.pop if stack.last[:open] == expected_open
    stack.last[:expect_value] = false if stack.any?
  end

  def consume_json_context_string(text, quote_idx, limit, stack)
    end_idx = advance_past_json_string(text, quote_idx)
    return limit if end_idx.nil? || end_idx > limit

    raw = text[(quote_idx + 1)...(end_idx - 1)]
    next_idx = skip_json_ws(text, end_idx, limit)
    apply_json_context_token(stack.last, raw, text[next_idx] == ':') if stack.last[:open] == '{'
    text[next_idx] == ':' ? next_idx + 1 : end_idx
  end

  def skip_json_ws(text, idx, limit)
    idx += 1 while idx < limit && text[idx].match?(/[[:space:]]/)
    idx
  end

  def apply_json_context_token(frame, raw, is_key)
    norm = raw.strip.downcase
    if is_key
      apply_json_context_key(frame, norm)
    elsif frame[:expect_value]
      apply_json_context_value(frame, norm)
      frame[:expect_value] = false
    end
  end

  def apply_json_context_key(frame, norm_key)
    frame[:key] = norm_key
    frame[:expect_value] = true
    if STRICT_PATIENT_CONTACT_INDICATOR_KEYS.include?(norm_key)
      frame[:patient] = true
      frame[:doctor] = false
    elsif STRICT_PATIENT_OR_CONTACT_INDICATOR_KEYS.include?(norm_key)
      frame[:doctor] = false
    elsif norm_key == 'resource_id' && !frame[:patient]
      frame[:doctor] = true
    end
  end

  def apply_json_context_value(frame, norm_val)
    case frame[:key]
    when 'kind', 'type', 'entity_type'
      apply_json_kind_value(frame, norm_val)
    when 'role'
      frame[:doctor] = false if NON_RESOURCE_KIND_VALUES.include?(norm_val)
    when 'ref'
      apply_json_ref_value(frame, norm_val)
    end
  end

  def apply_json_ref_value(frame, norm_val)
    frame[:resource_ref] = true if norm_val.start_with?('resource:')
    frame[:patient_ref] = true if PATIENT_REF_PREFIXES.any? { |prefix| norm_val.start_with?(prefix) }
  end

  def apply_json_kind_value(frame, norm_val)
    if norm_val == 'resource' && !frame[:patient]
      frame[:doctor] = true
    elsif PATIENT_ENTITY_KIND_VALUES.include?(norm_val)
      frame[:patient] = true
      frame[:doctor] = false
    elsif NON_RESOURCE_KIND_VALUES.include?(norm_val)
      frame[:doctor] = false
    end
  end

  def resolve_json_stack_roles(stack)
    return [false, false] if stack.empty?

    top = stack.last
    return [top[:patient], top[:doctor]] unless top[:open] == '{' && top[:expect_value] && top[:key]

    frame_ctx = { patient_contact: top[:patient], doctor_resource: top[:doctor], patient_ref: top[:patient_ref], resource_ref: top[:resource_ref] }
    child_patient = child_patient_contact?(top[:key], frame_ctx)
    [child_patient, !child_patient && doctor_resource_child?(top[:key], frame_ctx)]
  end

  def truncated_object_has_patient_key_after?(text, start_idx)
    depth = 0
    i = start_idx
    while i < text.length
      ch = text[i]
      if ch == '"'
        end_idx = advance_past_json_string(text, i)
        return false unless end_idx
        return true if depth.zero? && truncated_key_is_patient?(text, i, end_idx)

        i = end_idx
      else
        depth += truncated_bracket_delta(ch)
        return false if depth.negative?

        i += 1
      end
    end
    false
  end

  def truncated_bracket_delta(char)
    return 1 if char == '{' || char == '['
    return -1 if char == '}' || char == ']'

    0
  end

  def truncated_key_is_patient?(text, quote_idx, end_idx)
    next_idx = skip_json_ws(text, end_idx, text.length)
    return false unless text[next_idx] == ':'

    key = text[(quote_idx + 1)...(end_idx - 1)].strip.downcase
    STRICT_PATIENT_OR_CONTACT_INDICATOR_KEYS.include?(key)
  end

  def next_json_start_index(text, from)
    idx = text.index(/[{\[]/, from)
    idx = text.index(/[{\[]/, idx + 1) while idx && text[idx, 5].match?(/\A\[(?:PII|IIN)_/)
    idx
  end

  def extract_embedded_json_span(text, start_idx)
    end_idx = find_balanced_json_end(text, start_idx)
    return [nil, nil] unless end_idx

    parsed = parse_json_container(text[start_idx...end_idx])
    parsed ? [end_idx, parsed] : [nil, nil]
  end

  def find_balanced_json_end(text, start_idx)
    open_ch = text[start_idx]
    close_ch = open_ch == '{' ? '}' : ']'
    depth = 0
    i = start_idx
    while i < text.length
      ch = text[i]
      if ch == '"'
        i = advance_past_json_string(text, i)
        return nil unless i
      else
        depth += json_bracket_delta(ch, open_ch, close_ch)
        return i + 1 if depth.zero?

        i += 1
      end
    end
    nil
  end

  def advance_past_json_string(text, quote_idx)
    i = quote_idx + 1
    while i < text.length
      return i + 1 if text[i] == '"'

      i += text[i] == '\\' ? 2 : 1
    end
    nil
  end

  def json_bracket_delta(char, open_ch, close_ch)
    return 1 if char == open_ch
    return -1 if char == close_ch

    0
  end

  def json_container_string?(stripped)
    (stripped.start_with?('{') && stripped.end_with?('}')) ||
      (stripped.start_with?('[') && stripped.end_with?(']'))
  end

  def parse_json_container(stripped)
    parsed = JSON.parse(stripped)
    parsed.is_a?(Hash) || parsed.is_a?(Array) ? parsed : nil
  rescue JSON::ParserError
    nil
  end

  def redact_hash(hash, patient_contact: false, doctor_resource: false, protocol_skips: true)
    explicit_resource = doctor_resource_hash?(hash, inherited: doctor_resource)
    is_patient_contact = patient_contact ||
                         explicit_patient_entity_hash?(hash) ||
                         strict_patient_contact_entity_hash?(hash) ||
                         (!explicit_resource && generic_person_name_hash?(hash))
    context = {
      binary_media: binary_media_hash?(hash),
      func_call: function_call_hash?(hash),
      patient_contact: is_patient_contact,
      doctor_resource: !is_patient_contact && explicit_resource,
      resource_ref: resource_ref_hash?(hash),
      patient_ref: patient_ref_hash?(hash),
      protocol_skips: protocol_skips
    }
    hash.each_with_object({}) do |(key, item), copy|
      copy[key] = redact_hash_entry(key, item, context)
    end
  end

  def redact_hash_entry(key, item, context)
    key_str = key.to_s
    return item if protocol_skip_entry?(key_str, item, context)

    replacement = sensitive_scalar_replacement(key_str, item, patient_contact: context[:patient_contact])
    return replacement unless replacement.nil?
    return item if confirmed_doctor_role_entry?(key_str, item, doctor_resource: context[:doctor_resource])

    child_patient = child_patient_contact?(key_str, context)
    child_doctor = !child_patient && doctor_resource_child?(key_str, context)
    redact_value(item, patient_contact: child_patient, doctor_resource: child_doctor, protocol_skips: context[:protocol_skips])
  end

  def protocol_skip_entry?(key_str, item, context)
    return false unless context[:protocol_skips]

    sip_aor_entry?(key_str, item) ||
      skip_hash_entry?(key_str, item, binary_media: context[:binary_media], func_call: context[:func_call])
  end

  def sip_aor_entry?(key_str, item)
    key_str.strip.casecmp?('operator_agent_aor') && item.is_a?(String) && item.strip.match?(SIP_AOR_VALUE_PATTERN)
  end

  def child_patient_contact?(key_str, context)
    stripped = key_str.strip.downcase
    PATIENT_CONTACT_CONTAINER_KEYS.include?(stripped) ||
      (context[:patient_ref] && stripped == 'data') ||
      (context[:patient_contact] && PATIENT_CONTAINER_NESTED_DATA_KEYS.include?(stripped))
  end

  def skip_hash_entry?(key_str, item, binary_media:, func_call:)
    SCHEMA_SKIP_KEYS.include?(key_str) ||
      MEDIA_CONTAINER_SKIP_KEYS.include?(key_str) ||
      (func_call && key_str == 'name') ||
      skip_entry?(key_str, item, binary_media)
  end

  def sensitive_scalar_replacement(key_str, item, patient_contact: false)
    return replace_sensitive_iin(item) if sensitive_iin_entry?(key_str, item)
    return replace_sensitive_phone(item, force_patient: patient_scoped_phone?(key_str, patient_contact)) if sensitive_phone_entry?(key_str, item)
    return replace_sensitive_email(item, force_patient: patient_scoped_email?(key_str, patient_contact)) if sensitive_email_entry?(key_str, item)

    replace_sensitive_patient_name(item) if sensitive_patient_name_entry?(key_str, item, patient_contact: patient_contact)
  end

  def replace_sensitive_iin(item)
    Llm::IinTokenVault.active? ? Llm::IinTokenVault.tokenize(item) : Scheduling::IinValidator::REDACTED_PLACEHOLDER
  end

  def patient_scoped_phone?(key_str, patient_contact)
    patient_contact || key_str.strip.match?(PATIENT_SCOPED_PHONE_KEY_PATTERN)
  end

  def patient_scoped_email?(key_str, patient_contact)
    patient_contact || key_str.strip.match?(PATIENT_SCOPED_EMAIL_KEY_PATTERN)
  end

  def replace_sensitive_phone(item, force_patient: false)
    if force_patient
      Llm::PiiSessionPseudonymizer.exclude_public_phones!(item.to_s) if Llm::PiiSessionPseudonymizer.active?
    elsif Llm::PiiSessionPseudonymizer.clinic_phone_value?(item, account_id: resolve_account_id)
      return item
    end

    return Llm::PiiSessionPseudonymizer.tokenize_phone(item.to_s) if Llm::PiiSessionPseudonymizer.active?

    Llm::PiiSessionPseudonymizer::REDACTED_PHONE_PLACEHOLDER
  end

  def replace_sensitive_email(item, force_patient: false)
    if force_patient
      Llm::PiiSessionPseudonymizer.exclude_public_emails!(item.to_s) if Llm::PiiSessionPseudonymizer.active?
    elsif Llm::PiiSessionPseudonymizer.clinic_email_value?(item, account_id: resolve_account_id)
      return item
    end

    return Llm::PiiSessionPseudonymizer.tokenize_email(item.to_s) if Llm::PiiSessionPseudonymizer.active?

    Llm::PiiSessionPseudonymizer::REDACTED_EMAIL_PLACEHOLDER
  end

  def replace_sensitive_patient_name(item)
    Llm::PiiSessionPseudonymizer.active? ? Llm::PiiSessionPseudonymizer.tokenize_name(item.to_s) : Llm::PiiSessionPseudonymizer::REDACTED_PLACEHOLDER
  end

  def doctor_resource_hash?(hash, inherited: false)
    return false if strict_patient_or_contact_hash?(hash)
    return true if inherited

    keys = hash.keys.map { |k| k.to_s.strip.downcase }
    explicit_resource_kind?(hash) || keys.include?('resource_id')
  end

  def strict_patient_or_contact_hash?(hash)
    return true if non_resource_kind?(hash)

    hash.keys.any? { |k| STRICT_PATIENT_OR_CONTACT_INDICATOR_KEYS.include?(k.to_s.strip.downcase) }
  end

  def explicit_patient_entity_hash?(hash)
    %w[kind type entity_type].any? do |k|
      PATIENT_ENTITY_KIND_VALUES.include?((hash[k] || hash[k.to_sym]).to_s.strip.downcase)
    end
  end

  def strict_patient_contact_entity_hash?(hash)
    hash.keys.any? { |k| STRICT_PATIENT_CONTACT_INDICATOR_KEYS.include?(k.to_s.strip.downcase) }
  end

  def generic_person_name_hash?(hash)
    hash.keys.any? { |k| GENERIC_PERSON_NAME_INDICATOR_KEYS.include?(k.to_s.strip.downcase) }
  end

  def patient_ref_hash?(hash)
    ref = (hash['ref'] || hash[:ref]).to_s.strip.downcase
    PATIENT_REF_PREFIXES.any? { |prefix| ref.start_with?(prefix) }
  end

  def non_resource_kind?(hash)
    %w[kind type entity_type role].any? do |k|
      NON_RESOURCE_KIND_VALUES.include?((hash[k] || hash[k.to_sym]).to_s.strip.downcase)
    end
  end

  def explicit_resource_kind?(hash)
    %w[kind type entity_type].any? do |k|
      (hash[k] || hash[k.to_sym]).to_s.strip.casecmp?('resource')
    end
  end

  def resource_ref_hash?(hash)
    (hash['ref'] || hash[:ref]).to_s.strip.start_with?('resource:')
  end

  def doctor_resource_child?(key_str, context)
    stripped = key_str.strip.downcase
    DOCTOR_RESOURCE_CONTAINER_KEYS.include?(stripped) ||
      (context[:resource_ref] && stripped == 'data') ||
      (context[:doctor_resource] && DOCTOR_RESOURCE_NESTED_WRAPPER_KEYS.include?(stripped))
  end

  def confirmed_doctor_role_entry?(key_str, item, doctor_resource: false)
    return false unless item.is_a?(String)
    return false unless key_str.strip.match?(DOCTOR_ROLE_KEY_PATTERN) ||
                        (doctor_resource && key_str.strip.match?(PATIENT_CONTAINER_NAME_KEY_PATTERN))

    Llm::PiiSessionPseudonymizer.confirmed_clinic_doctor_name?(item, account_id: resolve_account_id)
  end

  def skip_entry?(key_str, item, binary_media)
    return false if item.is_a?(Hash) || item.is_a?(Array)

    SCALAR_SKIP_KEYS.include?(key_str) || (binary_media && key_str == 'data' && item.is_a?(String))
  end

  def function_call_hash?(hash)
    keys = hash.keys.map(&:to_s)
    keys.include?('name') && keys.include?('arguments')
  end

  def binary_media_hash?(hash)
    keys = hash.keys.map(&:to_s)
    return true if keys.include?('mime_type') || keys.include?('media_type')
    return true if keys.include?('data') && keys.include?('format')

    (hash['type'] || hash[:type]).to_s == 'base64'
  end

  def sensitive_iin_entry?(key_str, item)
    key_str.strip.match?(SENSITIVE_HASH_KEY_PATTERN) &&
      (item.is_a?(String) || item.is_a?(Integer)) &&
      Scheduling::IinValidator.iin_like?(item)
  end

  def sensitive_phone_entry?(key_str, item)
    key_str.strip.match?(SENSITIVE_PHONE_KEY_PATTERN) &&
      Llm::PiiSessionPseudonymizer.phone_like_value?(item)
  end

  def sensitive_email_entry?(key_str, item)
    key_str.strip.match?(SENSITIVE_EMAIL_KEY_PATTERN) &&
      Llm::PiiSessionPseudonymizer.email_like_value?(item)
  end

  def sensitive_patient_name_entry?(key_str, item, patient_contact: false)
    return false unless item.is_a?(String)

    stripped_key = key_str.strip
    matched_key = stripped_key.match?(SENSITIVE_PATIENT_NAME_KEY_PATTERN) ||
                  (patient_contact && stripped_key.match?(PATIENT_CONTAINER_NAME_KEY_PATTERN))
    return false unless matched_key

    safe = Llm::PiiSessionPseudonymizer.safe_utf8_text(item)
    safe.strip.present? && safe.exclude?('[PII_')
  end

  def resolve_account_id
    event_bus_account_id || current_account_id
  rescue StandardError
    nil
  end

  def event_bus_account_id
    return unless defined?(Llm::EventBus)

    ctx = Llm::EventBus.snapshot_context
    ctx[:account_id] || ctx['account_id'] if ctx.is_a?(Hash)
  end

  def current_account_id
    Current.account&.id if defined?(Current) && Current.respond_to?(:account)
  end

  def install!
    return unless defined?(RubyLLM::Connection)
    return if RubyLLM::Connection <= RubyLlmConnectionPatch

    RubyLLM::Connection.prepend(RubyLlmConnectionPatch)
  end
  private_class_method :redact_value, :redact_json_or_text, :redact_whole_json_string,
                       :redact_embedded_json_text, :collect_embedded_json_segments, :redact_embedded_json_object,
                       :redact_text_with_truncated_json_context, :collect_truncated_json_doctor_spans,
                       :preserved_truncated_json_doctor?, :rebuild_slice_with_preserved_spans,
                       :json_context_roles_at, :advance_json_context_stack, :push_json_context_frame,
                       :update_json_stack_punctuation, :close_json_context_frame, :consume_json_context_string, :skip_json_ws,
                       :apply_json_context_token, :apply_json_context_key, :apply_json_context_value,
                       :apply_json_kind_value, :apply_json_ref_value, :resolve_json_stack_roles,
                       :truncated_object_has_patient_key_after?, :truncated_bracket_delta, :truncated_key_is_patient?,
                       :next_json_start_index, :extract_embedded_json_span, :find_balanced_json_end,
                       :advance_past_json_string, :json_bracket_delta, :json_container_string?, :parse_json_container,
                       :redact_hash, :redact_hash_entry, :protocol_skip_entry?, :sip_aor_entry?,
                       :child_patient_contact?, :skip_hash_entry?,
                       :sensitive_scalar_replacement, :replace_sensitive_iin, :patient_scoped_phone?, :patient_scoped_email?,
                       :replace_sensitive_phone, :replace_sensitive_email, :replace_sensitive_patient_name,
                       :doctor_resource_hash?, :strict_patient_or_contact_hash?, :explicit_patient_entity_hash?,
                       :strict_patient_contact_entity_hash?, :generic_person_name_hash?, :patient_ref_hash?,
                       :non_resource_kind?, :explicit_resource_kind?, :resource_ref_hash?, :doctor_resource_child?,
                       :confirmed_doctor_role_entry?,
                       :skip_entry?, :function_call_hash?, :binary_media_hash?, :sensitive_iin_entry?,
                       :sensitive_phone_entry?, :sensitive_email_entry?, :sensitive_patient_name_entry?,
                       :resolve_account_id, :event_bus_account_id, :current_account_id
end

# rubocop:enable Metrics/ModuleLength

Llm::OutboundIinRedactor.install!

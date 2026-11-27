# frozen_string_literal: true

require 'json'
require_relative 'iin_token_vault'
require_relative 'pii_session_pseudonymizer'
require_relative 'egress_guard'
require_relative 'outbound_static_prefix_redactor'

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
  SIP_AOR_VALUE_PATTERN = %r{
    \Asips?:[A-Za-z0-9._!~*'()&=$+,\-;?/%]+@
    (?:
      [A-Za-z0-9](?:[A-Za-z0-9\-]*[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9\-]*[A-Za-z0-9])?)* |
      \[[0-9A-Fa-f:]+\]
    )
    (?::\d{1,5})?\z
  }xi
  CHAT_MESSAGE_ROLES = %w[user assistant system developer tool].to_set.freeze
  MEDIA_CONTAINER_SKIP_KEYS = %w[input_audio audio].to_set.freeze
  SCHEMA_SKIP_KEYS = %w[tools tool_choice response_format].to_set.freeze
  SENSITIVE_HASH_KEY_PATTERN = /\A(?:(?:medelement_)?iin|client_identifier|иин|жсн)\z/i
  SENSITIVE_IIN_KEYS = %w[iin medelement_iin client_identifier иин жсн].to_set.freeze
  SENSITIVE_PHONE_KEYS = %w[
    phone phone_number client_phone patient_phone contact_phone customer_phone
    client_phone_number patient_phone_number contact_phone_number customer_phone_number
    caller_number from_number to_number
    mobile mobile_phone mobile_number cell cell_phone tel telephone telephone_number
    whatsapp whatsapp_phone whatsapp_number
  ].to_set.freeze
  SENSITIVE_PHONE_KEY_PATTERN = /\A(?:#{SENSITIVE_PHONE_KEYS.to_a.join('|')})\z/i
  SENSITIVE_EMAIL_KEYS = %w[email client_email patient_email contact_email].to_set.freeze
  SENSITIVE_EMAIL_KEY_PATTERN = /\A(?:email|client_email|patient_email|contact_email)\z/i
  PATIENT_SCOPED_PHONE_KEYS = %w[
    client_phone patient_phone contact_phone customer_phone
    client_phone_number patient_phone_number contact_phone_number customer_phone_number
    caller_number
  ].to_set.freeze
  PATIENT_SCOPED_PHONE_KEY_PATTERN = /\A(?:#{PATIENT_SCOPED_PHONE_KEYS.to_a.join('|')})\z/i
  PATIENT_SCOPED_EMAIL_KEYS = %w[client_email patient_email contact_email].to_set.freeze
  JSON_STRING_ESCAPE_PATTERN = %r{\\(?:u([dD][89aAbB][0-9a-fA-F]{2})\\u([dD][c-fC-F][0-9a-fA-F]{2})|u([0-9a-fA-F]{4})|(["\\/bfnrt]))}
  DEFAULT_REDACT_OPTS = {
    patient_contact: false,
    doctor_resource: false,
    protocol_skips: true,
    depth: 0,
    ignore_clinic_emails: false
  }.freeze
  PATIENT_SCOPED_EMAIL_KEY_PATTERN = /\A(?:client_email|patient_email|contact_email)\z/i
  PATIENT_CONTACT_CONTAINER_KEYS = %w[
    contact contacts patient patients patient_contact patient_contacts client clients customer customers
  ].to_set.freeze
  PATIENT_CONTAINER_NESTED_DATA_KEYS = %w[data profile attributes details info person metadata].to_set.freeze
  PATIENT_REF_PREFIXES = %w[contact: patient: client: customer:].freeze
  SENSITIVE_PATIENT_NAME_KEYS = %w[
    client_name patient_name contact_name customer_name display_full_name
    client_first_name client_last_name client_middle_name client_patronymic
    patient_first_name patient_last_name patient_middle_name patient_patronymic
    contact_first_name contact_last_name contact_middle_name contact_patronymic
  ].to_set.freeze
  SENSITIVE_PATIENT_NAME_KEY_PATTERN = /\A(?:#{SENSITIVE_PATIENT_NAME_KEYS.to_a.join('|')})\z/i
  PATIENT_CONTAINER_NAME_KEYS = %w[name first_name last_name middle_name patronymic full_name].to_set.freeze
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
  DOCTOR_ROLE_KEYS = %w[specialist specialist_name doctor doctor_name resource_name physician physician_name].to_set.freeze
  DOCTOR_ROLE_KEY_PATTERN = /\A(?:specialist|specialist_name|doctor|doctor_name|resource_name|physician|physician_name)\z/i
  DOCTOR_RESOURCE_CONTAINER_KEYS = %w[resource resources specialist specialists doctor doctors physician physicians].to_set.freeze
  DOCTOR_RESOURCE_NESTED_WRAPPER_KEYS = %w[
    items data results list records entries rows nodes values
    resource resources specialist specialists doctor doctors physician physicians
  ].to_set.freeze
  TRUNCATED_NAME_KEYS = (SENSITIVE_PATIENT_NAME_KEYS | PATIENT_CONTAINER_NAME_KEYS | DOCTOR_ROLE_KEYS).freeze
  ENTITY_CLASSIFIER_KEYS = %w[kind type entity_type role].to_set.freeze
  PATIENT_ENTITY_KIND_VALUES = %w[contact patient client customer caller user subscriber].to_set.freeze
  NON_RESOURCE_KIND_VALUES = %w[contact patient client customer caller user subscriber appointment lead].to_set.freeze
  DOCTOR_ENTITY_KIND_VALUES = %w[resource doctor specialist physician].to_set.freeze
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
  STATIC_IIN_REDACTED_PLACEHOLDER = Llm::OutboundStaticPrefixRedactor::REDACTED_PLACEHOLDER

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

  def static_system_prefix?
    Llm::OutboundStaticPrefixRedactor.active?
  end

  def with_static_system_prefix(enabled: true, &)
    Llm::OutboundStaticPrefixRedactor.with_scope(enabled: enabled, &)
  end

  def redact_text(text, ignore_clinic_emails: false)
    return text unless text.is_a?(String)

    safe = Llm::PiiSessionPseudonymizer.safe_utf8_text(text)
    return safe if safe.empty? || (safe.include?(';base64,') && safe.match?(Scheduling::IinValidator::DATA_URI_BASE64_PREFIX))

    after_iin = safe.count('0-9') >= 12 ? Scheduling::IinValidator.tokenize_or_redact_text(safe) : safe
    if Llm::PiiSessionPseudonymizer.active?
      Llm::PiiSessionPseudonymizer.mask_text(after_iin, ignore_clinic_emails: ignore_clinic_emails)
    else
      Llm::PiiSessionPseudonymizer.redact_text_stateless(
        after_iin,
        account_id: resolve_account_id,
        ignore_clinic_emails: ignore_clinic_emails
      )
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
    if static_system_prefix? && value.is_a?(Hash)
      return Llm::OutboundStaticPrefixRedactor.redact_root_hash(
        value,
        ->(item) { redact_value(item, DEFAULT_REDACT_OPTS) },
        message_redactor: ->(item) { redact_value(item, DEFAULT_REDACT_OPTS.merge(depth: 2)) }
      )
    end

    redact_value(value, DEFAULT_REDACT_OPTS)
  end

  def redact_value(value, opts = DEFAULT_REDACT_OPTS)
    case value
    when String
      redact_json_or_text(value, opts)
    when Array
      child_opts = opts.merge(depth: opts[:depth] + 1)
      value.map { |item| redact_value(item, child_opts) }
    when Hash
      redact_hash(value, opts)
    else
      value
    end
  end

  def redact_json_or_text(text, opts = DEFAULT_REDACT_OPTS)
    safe = Llm::PiiSessionPseudonymizer.safe_utf8_text(text)
    ignore_clinic_emails = opts[:ignore_clinic_emails]
    return redact_text(safe, ignore_clinic_emails: ignore_clinic_emails) unless Llm::PiiSessionPseudonymizer.active?

    whole = redact_whole_json_string(safe, opts)
    return whole unless whole.nil?

    return redact_embedded_json_text(safe, ignore_clinic_emails: ignore_clinic_emails) if safe.include?('{') || safe.include?('[')

    redact_text(safe, ignore_clinic_emails: ignore_clinic_emails)
  end

  def redact_whole_json_string(safe, opts)
    stripped = safe.strip
    return nil unless json_container_string?(stripped)

    parsed = parse_json_container(stripped)
    return nil unless parsed

    child_opts = opts.merge(protocol_skips: false, depth: 1)
    redacted = redact_value(parsed, child_opts)
    redacted == parsed ? safe : JSON.generate(redacted)
  end

  def redact_embedded_json_text(text, ignore_clinic_emails: false)
    segments = collect_embedded_json_segments(text, ignore_clinic_emails: ignore_clinic_emails)
    slice_ctx = new_json_context_cursor
    tail_end = text.bytesize
    return redact_text_with_truncated_json_context(text, 0, tail_end, slice_ctx, ignore_clinic_emails: ignore_clinic_emails) if segments.empty?

    out = +''
    pos = 0
    segments.each do |start_idx, end_idx, replacement|
      out << redact_text_with_truncated_json_context(text, pos, start_idx, slice_ctx, ignore_clinic_emails: ignore_clinic_emails) if start_idx > pos
      skip_balanced_json_in_cursor(text, slice_ctx, start_idx, end_idx)
      out << replacement
      pos = end_idx
    end
    out << redact_text_with_truncated_json_context(text, pos, tail_end, slice_ctx, ignore_clinic_emails: ignore_clinic_emails) if pos < tail_end
    out
  end

  def collect_embedded_json_segments(text, ignore_clinic_emails: false)
    segments = []
    cursor = 0
    attempts = 0
    ctx = new_json_context_cursor
    while (idx = next_json_start_index(text, cursor)) && attempts < MAX_EMBEDDED_JSON_SCAN_ATTEMPTS
      attempts += 1
      span_end, parsed = extract_embedded_json_span(text, idx)
      unless parsed
        cursor = idx + 1
        next
      end
      segments << build_embedded_json_segment(text, [idx, span_end], parsed, ctx, ignore_clinic_emails)
      cursor = span_end
    end
    segments
  end

  def build_embedded_json_segment(text, span, parsed, ctx, ignore_clinic_emails)
    idx, span_end = span
    roles = advance_json_context_to(text, ctx, idx)
    skip_balanced_json_in_cursor(text, ctx, idx, span_end)
    opts = DEFAULT_REDACT_OPTS.merge(
      patient_contact: roles[0], doctor_resource: roles[1], protocol_skips: false, depth: 1, ignore_clinic_emails: ignore_clinic_emails
    )
    [idx, span_end, redact_embedded_json_object(parsed, text.byteslice(idx, span_end - idx), opts)]
  end

  def redact_embedded_json_object(parsed, original_slice, opts)
    redacted = redact_value(parsed, opts)
    redacted == parsed ? original_slice : JSON.generate(redacted)
  end

  def redact_text_with_truncated_json_context(full_text, slice_start, slice_end, ctx, ignore_clinic_emails: false)
    slice = full_text.byteslice(slice_start, slice_end - slice_start)
    return redact_text(slice, ignore_clinic_emails: ignore_clinic_emails) unless slice.include?('"')

    actions = collect_truncated_json_name_actions(full_text, slice, slice_start, ctx)
    return redact_text(slice, ignore_clinic_emails: ignore_clinic_emails) if actions.empty?

    rebuild_slice_with_actions(slice, actions, ignore_clinic_emails: ignore_clinic_emails)
  end

  def collect_truncated_json_name_actions(full_text, slice, slice_start, ctx)
    actions = []
    pos = 0
    while (pair = next_truncated_json_string_pair(slice, pos))
      action = truncated_json_pair_action(full_text, slice, slice_start, pair, ctx)
      actions << action if action
      pos = pair[:val_full_end]
    end
    actions
  end

  def next_truncated_json_string_pair(slice, from)
    idx = slice.byteindex('"', from)
    while idx
      key_end = advance_past_json_string(slice, idx)
      return nil unless key_end

      pair = parse_truncated_json_pair_value(slice, idx, key_end)
      return pair if pair

      idx = slice.byteindex('"', key_end)
    end
    nil
  end

  def parse_truncated_json_pair_value(slice, key_start, key_end)
    len = slice.bytesize
    colon_idx = skip_json_ws(slice, key_end, len)
    return nil unless slice.getbyte(colon_idx) == 58

    val_start = skip_json_ws(slice, colon_idx + 1, len)
    return nil unless slice.getbyte(val_start) == 34

    val_content_end, val_full_end = scan_truncated_json_value_bounds(slice, val_start)
    {
      key_start: key_start, key_end: key_end,
      val_content_start: val_start + 1, val_content_end: val_content_end, val_full_end: val_full_end
    }
  end

  TRUNCATED_VAL_STOP_RE = /["\\\r\n]/
  PII_TOKEN_PREFIX_BYTES = '[PII_'.b.freeze
  IIN_TOKEN_PREFIX_BYTES = '[IIN_'.b.freeze

  def scan_truncated_json_value_bounds(slice, quote_byte)
    i = quote_byte + 1
    len = slice.bytesize
    while i < len && (hit = slice.byteindex(TRUNCATED_VAL_STOP_RE, i))
      b = slice.getbyte(hit)
      return [hit, hit + 1] if b == 34
      return truncated_unclosed_value_bounds(slice, quote_byte, hit) if b == 10 || b == 13

      i = next_utf8_boundary(slice, hit + 2)
    end
    truncated_unclosed_value_bounds(slice, quote_byte, len)
  end

  def truncated_unclosed_value_bounds(slice, quote_byte, end_byte)
    return [end_byte - 3, end_byte] if trailing_ellipsis_at?(slice, quote_byte, end_byte)

    [end_byte, end_byte]
  end

  def trailing_ellipsis_at?(slice, quote_byte, end_byte)
    ell_start = end_byte - 3
    return false if ell_start < quote_byte + 1

    slice.getbyte(ell_start) == 0xE2 &&
      slice.getbyte(ell_start + 1) == 0x80 &&
      slice.getbyte(ell_start + 2) == 0xA6 &&
      !odd_preceding_backslashes?(slice, ell_start, quote_byte)
  end

  def truncated_json_pair_action(full_text, slice, slice_start, pair, ctx)
    raw_key = slice.byteslice(pair[:key_start], pair[:key_end] - pair[:key_start])
    key_norm = decode_json_string_literal(raw_key).strip.downcase
    return nil unless truncated_name_key?(key_norm)

    raw_val = slice.byteslice(pair[:val_content_start], pair[:val_content_end] - pair[:val_content_start])
    decoded_val = decode_json_string_content(raw_val)
    return nil if decoded_val.strip.empty?

    roles = truncated_pair_effective_roles(full_text, slice_start, pair, key_norm, ctx)
    build_truncated_name_action(slice, pair, key_norm, decoded_val, roles)
  end

  def truncated_name_key?(key_norm)
    TRUNCATED_NAME_KEYS.include?(key_norm)
  end

  def truncated_pair_effective_roles(full_text, slice_start, pair, key_norm, ctx)
    patient_ctx, doctor_ctx = advance_json_context_to(full_text, ctx, slice_start + pair[:key_start])
    after = truncated_object_roles_after(full_text, slice_start + pair[:val_full_end])
    any_doctor = doctor_ctx || after[:doctor]
    effective_patient = patient_ctx || after[:patient] || (GENERIC_PERSON_NAME_INDICATOR_KEYS.include?(key_norm) && !any_doctor)
    [effective_patient, !effective_patient && !after[:non_doctor] && any_doctor]
  end

  def build_truncated_name_action(slice, pair, key_norm, decoded_val, roles)
    effective_patient, effective_doctor = roles
    if truncated_patient_name_pair?(key_norm, effective_patient, decoded_val)
      return [pair[:key_start], pair[:val_full_end], masked_truncated_name_segment(slice, pair, decoded_val)]
    end
    return nil unless truncated_doctor_name_pair?(key_norm, effective_doctor, decoded_val)

    [pair[:key_start], pair[:val_full_end], slice.byteslice(pair[:key_start], pair[:val_full_end] - pair[:key_start])]
  end

  def truncated_patient_name_pair?(key_norm, effective_patient, decoded_val)
    matched = SENSITIVE_PATIENT_NAME_KEYS.include?(key_norm) ||
              (effective_patient && PATIENT_CONTAINER_NAME_KEYS.include?(key_norm))
    matched && !Llm::PiiSessionPseudonymizer.token_only_name_value?(decoded_val)
  end

  def truncated_doctor_name_pair?(key_norm, effective_doctor, decoded_val)
    matched = DOCTOR_ROLE_KEYS.include?(key_norm) ||
              (effective_doctor && PATIENT_CONTAINER_NAME_KEYS.include?(key_norm))
    matched && Llm::PiiSessionPseudonymizer.confirmed_clinic_doctor_name?(decoded_val, account_id: resolve_account_id)
  end

  def masked_truncated_name_segment(slice, pair, decoded_val)
    masked = replace_sensitive_patient_name(decoded_val)
    escaped = JSON.generate(masked)[1...-1]
    prefix = slice.byteslice(pair[:key_start], pair[:val_content_start] - pair[:key_start])
    suffix = slice.byteslice(pair[:val_content_end], pair[:val_full_end] - pair[:val_content_end])
    "#{prefix}#{escaped}#{suffix}"
  end

  def rebuild_slice_with_actions(slice, actions, ignore_clinic_emails: false)
    out = +''
    cursor = 0
    actions.each do |s_start, s_end, replacement|
      out << redact_text(slice.byteslice(cursor, s_start - cursor), ignore_clinic_emails: ignore_clinic_emails) if s_start > cursor
      out << replacement
      cursor = s_end
    end
    out << redact_text(slice.byteslice(cursor, slice.bytesize - cursor), ignore_clinic_emails: ignore_clinic_emails) if cursor < slice.bytesize
    out
  end

  def new_json_context_cursor
    { stack: [], pos: 0 }
  end

  def skip_balanced_json_in_cursor(text, ctx, start_byte, end_byte)
    advance_json_context_to(text, ctx, start_byte) if ctx[:pos] < start_byte
    return unless ctx[:pos] == start_byte

    ctx[:stack].last[:expect_value] = false if ctx[:stack].any?
    ctx[:pos] = end_byte
  end

  JSON_CTX_OPEN_RE = /[{\[]/
  JSON_CTX_TOKEN_RE = /["{}\[\],]/

  def advance_json_context_to(text, ctx, target_byte)
    stack = ctx[:stack]
    i = ctx[:pos]
    while i < target_byte
      hit = text.byteindex(stack.empty? ? JSON_CTX_OPEN_RE : JSON_CTX_TOKEN_RE, i)
      if hit.nil? || hit >= target_byte
        i = target_byte
        break
      end
      next_pos = step_json_context_token(text, hit, target_byte, stack)
      break if next_pos.nil?

      i = next_pos
    end
    ctx[:pos] = i
    resolve_json_stack_roles(stack)
  end

  def step_json_context_token(text, hit, limit, stack)
    b = text.getbyte(hit)
    return consume_json_context_string(text, hit, limit, stack) if b == 34 && stack.any?
    return push_json_context_frame(b == 123 ? '{' : '[', stack, hit, text) if b == 123 || b == 91

    update_json_stack_punctuation(b, stack)
    hit + 1
  end

  def push_json_context_frame(open_ch, stack, idx, text)
    return idx + 1 if open_ch == '[' && pii_token_bracket_at?(text, idx)

    child_patient, child_doctor = resolve_json_stack_roles(stack)
    stack << { open: open_ch, patient: child_patient, doctor: child_doctor, key: nil, expect_value: false, resource_ref: false, patient_ref: false }
    idx + 1
  end

  def update_json_stack_punctuation(byte, stack)
    return if stack.empty?

    return close_json_context_frame(byte, stack) if byte == 125 || byte == 93
    return unless byte == 44 && stack.last[:open] == '{'

    stack.last[:key] = nil
    stack.last[:expect_value] = false
  end

  def close_json_context_frame(byte, stack)
    expected_open = byte == 125 ? '{' : '['
    stack.pop if stack.last[:open] == expected_open
    stack.last[:expect_value] = false if stack.any?
  end

  def consume_json_context_string(text, quote_byte, limit, stack)
    end_byte = advance_past_json_string(text, quote_byte)
    return nil if end_byte.nil? || end_byte > limit

    next_byte = skip_json_ws(text, end_byte, limit)
    is_key = next_byte < limit && text.getbyte(next_byte) == 58
    apply_object_context_string(text, quote_byte, end_byte, stack.last, is_key) if stack.last[:open] == '{'
    is_key ? next_byte + 1 : end_byte
  end

  def apply_object_context_string(text, quote_byte, end_byte, frame, is_key)
    if is_key || context_value_relevant?(frame)
      decoded = decode_json_string_content(text.byteslice(quote_byte + 1, end_byte - quote_byte - 2))
      apply_json_context_token(frame, decoded, is_key)
    else
      frame[:expect_value] = false
    end
  end

  def context_value_relevant?(frame)
    frame[:expect_value] && (ENTITY_CLASSIFIER_KEYS.include?(frame[:key]) || frame[:key] == 'ref')
  end

  def decode_json_string_literal(raw_with_quotes)
    decode_json_string_content(raw_with_quotes.byteslice(1, raw_with_quotes.bytesize - 2))
  end

  def decode_json_string_content(raw_content)
    return raw_content unless raw_content.include?('\\')

    raw_content.gsub(JSON_STRING_ESCAPE_PATTERN) do
      if Regexp.last_match(1)
        decode_surrogate_pair(Regexp.last_match(1), Regexp.last_match(2))
      elsif Regexp.last_match(3)
        decode_unicode_escape(Regexp.last_match(3))
      else
        unescape_json_char(Regexp.last_match(4))
      end
    end
  end

  def decode_surrogate_pair(hi_hex, lo_hex)
    hi = hi_hex.to_i(16)
    lo = lo_hex.to_i(16)
    [0x10000 + ((hi - 0xD800) << 10) + (lo - 0xDC00)].pack('U')
  end

  def decode_unicode_escape(hex)
    codepoint = hex.to_i(16)
    return "\uFFFD" if codepoint.between?(0xD800, 0xDFFF)

    [codepoint].pack('U')
  end

  def unescape_json_char(char)
    { 'b' => "\b", 'f' => "\f", 'n' => "\n", 'r' => "\r", 't' => "\t" }.fetch(char, char)
  end

  def skip_json_ws(text, idx, limit)
    while idx < limit
      b = text.getbyte(idx)
      break unless b == 32 || b == 9 || b == 10 || b == 13

      idx += 1
    end
    idx
  end

  def next_utf8_boundary(text, byte_idx)
    len = text.bytesize
    byte_idx += 1 while byte_idx < len && (text.getbyte(byte_idx) & 0xC0) == 0x80
    byte_idx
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
    if ENTITY_CLASSIFIER_KEYS.include?(frame[:key])
      apply_json_kind_value(frame, norm_val)
    elsif frame[:key] == 'ref'
      apply_json_ref_value(frame, norm_val)
    end
  end

  def apply_json_ref_value(frame, norm_val)
    frame[:resource_ref] = true if norm_val.start_with?('resource:')
    frame[:patient_ref] = true if PATIENT_REF_PREFIXES.any? { |prefix| norm_val.start_with?(prefix) }
  end

  def apply_json_kind_value(frame, norm_val)
    if DOCTOR_ENTITY_KIND_VALUES.include?(norm_val) && !frame[:patient]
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

  def truncated_object_roles_after(text, start_byte)
    state = { patient: false, non_doctor: false, doctor: false }
    depth = 0
    i = start_byte
    while (hit = text.byteindex(/["{}\[\]]/, i))
      i, depth = step_truncated_roles_scan(text, hit, depth, state)
      break if i.nil? || depth.negative?
    end
    state
  end

  def step_truncated_roles_scan(text, idx, depth, state)
    b = text.getbyte(idx)
    return [idx + 1, depth + truncated_bracket_delta(b)] unless b == 34

    end_idx = advance_past_json_string(text, idx)
    return [nil, depth] unless end_idx

    next_idx = depth.zero? ? inspect_truncated_sibling_key(text, idx, end_idx, state) : end_idx
    [next_idx, depth]
  end

  def inspect_truncated_sibling_key(text, quote_byte, end_byte, state)
    colon_idx = skip_json_ws(text, end_byte, text.bytesize)
    return end_byte unless text.getbyte(colon_idx) == 58

    key = decode_json_string_literal(text.byteslice(quote_byte, end_byte - quote_byte)).strip.downcase
    apply_truncated_sibling_key(key, state)
    inspect_truncated_sibling_value(text, colon_idx + 1, key, state)
  end

  def apply_truncated_sibling_key(key, state)
    if STRICT_PATIENT_CONTACT_INDICATOR_KEYS.include?(key)
      state[:patient] = true
      state[:non_doctor] = true
    elsif STRICT_PATIENT_OR_CONTACT_INDICATOR_KEYS.include?(key)
      state[:non_doctor] = true
    elsif key == 'resource_id'
      state[:doctor] = true
    end
  end

  def inspect_truncated_sibling_value(text, after_colon, key, state)
    val_start = skip_json_ws(text, after_colon, text.bytesize)
    return after_colon unless text.getbyte(val_start) == 34
    return advance_past_json_string(text, val_start) || text.bytesize unless ENTITY_CLASSIFIER_KEYS.include?(key) || key == 'ref'

    val_content_end, val_full_end = scan_truncated_json_value_bounds(text, val_start)
    val = decode_json_string_content(text.byteslice(val_start + 1, val_content_end - val_start - 1)).strip.downcase
    apply_truncated_sibling_value(key, val, state)
    val_full_end
  end

  def apply_truncated_sibling_value(key, val, state)
    if ENTITY_CLASSIFIER_KEYS.include?(key)
      apply_truncated_classifier_value(val, state)
    elsif key == 'ref' && PATIENT_REF_PREFIXES.any? { |prefix| val.start_with?(prefix) }
      state[:patient] = true
      state[:non_doctor] = true
    end
  end

  def apply_truncated_classifier_value(val, state)
    if PATIENT_ENTITY_KIND_VALUES.include?(val)
      state[:patient] = true
      state[:non_doctor] = true
    elsif NON_RESOURCE_KIND_VALUES.include?(val)
      state[:non_doctor] = true
    elsif DOCTOR_ENTITY_KIND_VALUES.include?(val)
      state[:doctor] = true
    end
  end

  def truncated_bracket_delta(byte)
    return 1 if byte == 123 || byte == 91
    return -1 if byte == 125 || byte == 93

    0
  end

  def next_json_start_index(text, from_byte)
    idx = text.byteindex(/[{\[]/, from_byte)
    idx = text.byteindex(/[{\[]/, idx + 1) while idx && pii_token_bracket_at?(text, idx)
    idx
  end

  def pii_token_bracket_at?(text, idx)
    return false unless text.getbyte(idx) == 91

    b1 = text.getbyte(idx + 1)
    return false unless b1 == 80 || b1 == 73

    raw = text.byteslice(idx, 5)&.b
    raw == PII_TOKEN_PREFIX_BYTES || raw == IIN_TOKEN_PREFIX_BYTES
  end

  def extract_embedded_json_span(text, start_byte)
    end_byte = find_balanced_json_end(text, start_byte)
    return [nil, nil] unless end_byte

    parsed = parse_json_container(text.byteslice(start_byte, end_byte - start_byte))
    parsed ? [end_byte, parsed] : [nil, nil]
  end

  def find_balanced_json_end(text, start_byte)
    open_byte = text.getbyte(start_byte)
    close_byte = open_byte == 123 ? 125 : 93
    pattern = open_byte == 123 ? /["{}]/ : /["\[\]]/
    depth = 0
    i = start_byte
    while (hit = text.byteindex(pattern, i))
      b = text.getbyte(hit)
      if b == 34
        i = advance_past_json_string(text, hit)
        return nil unless i
      else
        depth += json_bracket_delta(b, open_byte, close_byte)
        return hit + 1 if depth.zero?

        i = hit + 1
      end
    end
    nil
  end

  def advance_past_json_string(text, quote_byte)
    i = quote_byte + 1
    while (hit = text.byteindex('"', i))
      return hit + 1 unless odd_preceding_backslashes?(text, hit, quote_byte)

      i = hit + 1
    end
    nil
  end

  def odd_preceding_backslashes?(text, pos, floor)
    return false unless pos > floor + 1 && text.getbyte(pos - 1) == 92

    count = 0
    j = pos - 1
    while j > floor && text.getbyte(j) == 92
      count += 1
      j -= 1
    end
    count.odd?
  end

  def json_bracket_delta(byte, open_byte, close_byte)
    return 1 if byte == open_byte
    return -1 if byte == close_byte

    0
  end

  def json_container_string?(stripped)
    (stripped.start_with?('{') && stripped.end_with?('}')) ||
      (stripped.start_with?('[') && stripped.end_with?(']'))
  end

  def parse_json_container(stripped)
    parsed = JSON.parse(stripped)
    return nil unless parsed.is_a?(Hash) || parsed.is_a?(Array)

    contains_invalid_utf8?(parsed) ? nil : parsed
  rescue JSON::ParserError
    nil
  end

  def contains_invalid_utf8?(value)
    case value
    when String then !value.valid_encoding?
    when Array then value.any? { |item| contains_invalid_utf8?(item) }
    when Hash then value.any? { |k, v| contains_invalid_utf8?(k) || contains_invalid_utf8?(v) }
    else false
    end
  end

  def redact_hash(hash, opts = DEFAULT_REDACT_OPTS)
    norm_keys = hash.each_key.map { |k| k.to_s.strip.downcase }
    explicit_resource = doctor_resource_hash?(hash, inherited: opts[:doctor_resource], norm_keys: norm_keys)
    is_patient_contact = patient_contact_hash?(hash, norm_keys, opts[:patient_contact], explicit_resource)
    context = build_hash_context(hash, is_patient_contact, explicit_resource, opts)
    hash.each_with_object({}) do |(key, item), copy|
      copy[key] = redact_hash_entry(key, item, context)
    end
  end

  def patient_contact_hash?(hash, norm_keys, inherited, explicit_resource)
    return true if inherited || explicit_patient_entity_hash?(hash)
    return true if norm_keys.any? { |k| STRICT_PATIENT_CONTACT_INDICATOR_KEYS.include?(k) }

    !explicit_resource && norm_keys.any? { |k| GENERIC_PERSON_NAME_INDICATOR_KEYS.include?(k) }
  end

  def build_hash_context(hash, is_patient_contact, explicit_resource, opts)
    {
      binary_media: opts[:protocol_skips] && binary_media_hash?(hash),
      func_call: opts[:protocol_skips] && function_call_hash?(hash),
      patient_contact: is_patient_contact,
      doctor_resource: !is_patient_contact && explicit_resource,
      resource_ref: resource_ref_hash?(hash),
      patient_ref: patient_ref_hash?(hash),
      chat_message: opts[:protocol_skips] && chat_message_hash?(hash),
      protocol_skips: opts[:protocol_skips],
      depth: opts[:depth],
      ignore_clinic_emails: opts[:ignore_clinic_emails]
    }
  end

  def chat_message_hash?(hash)
    role = (hash['role'] || hash[:role]).to_s.strip.downcase
    CHAT_MESSAGE_ROLES.include?(role)
  end

  def redact_hash_entry(key, item, context)
    key_str = key.to_s
    return item if protocol_skip_entry?(key_str, item, context)

    key_norm = key_str.strip.downcase
    replacement = sensitive_scalar_replacement(
      key_norm, item, patient_contact: context[:patient_contact], ignore_clinic_emails: context[:ignore_clinic_emails]
    )
    return replacement unless replacement.nil?
    return item unless redactable_value?(item)
    return item if confirmed_doctor_role_entry?(key_norm, item, doctor_resource: context[:doctor_resource])

    child_patient = child_patient_contact?(key_norm, context)
    child_doctor = !child_patient && doctor_resource_child?(key_norm, context)
    redact_value(
      item,
      patient_contact: child_patient,
      doctor_resource: child_doctor,
      protocol_skips: context[:protocol_skips],
      depth: context[:depth] + 1,
      ignore_clinic_emails: context[:ignore_clinic_emails] || key_norm == 'operator_agent_aor'
    )
  end

  def redactable_value?(item)
    item.is_a?(String) || item.is_a?(Hash) || item.is_a?(Array)
  end

  def protocol_skip_entry?(key_str, item, context)
    return false unless context[:protocol_skips]

    sip_aor_entry?(key_str, item, context) ||
      skip_hash_entry?(key_str, item, binary_media: context[:binary_media], func_call: context[:func_call])
  end

  def sip_aor_entry?(key_str, item, context)
    context[:depth].zero? &&
      !context[:patient_contact] &&
      !context[:chat_message] &&
      key_str.strip.casecmp?('operator_agent_aor') &&
      item.is_a?(String) &&
      item.match?(SIP_AOR_VALUE_PATTERN)
  end

  def child_patient_contact?(key_norm, context)
    PATIENT_CONTACT_CONTAINER_KEYS.include?(key_norm) ||
      (context[:patient_ref] && key_norm == 'data') ||
      (context[:patient_contact] && PATIENT_CONTAINER_NESTED_DATA_KEYS.include?(key_norm))
  end

  def skip_hash_entry?(key_str, item, binary_media:, func_call:)
    SCHEMA_SKIP_KEYS.include?(key_str) ||
      MEDIA_CONTAINER_SKIP_KEYS.include?(key_str) ||
      (func_call && key_str == 'name') ||
      skip_entry?(key_str, item, binary_media)
  end

  def sensitive_scalar_replacement(key_str, item, patient_contact: false, ignore_clinic_emails: false)
    return replace_non_sip_operator_agent_aor(item) if non_sip_operator_agent_aor?(key_str, item)
    return replace_sensitive_iin(item) if sensitive_iin_entry?(key_str, item)
    return replace_sensitive_phone(item, force_patient: patient_scoped_phone?(key_str, patient_contact)) if sensitive_phone_entry?(key_str, item)

    if sensitive_email_entry?(key_str, item)
      return replace_sensitive_email(
        item,
        force_patient: patient_scoped_email?(key_str, patient_contact),
        ignore_clinic_emails: ignore_clinic_emails
      )
    end

    replace_sensitive_patient_name(item) if sensitive_patient_name_entry?(key_str, item, patient_contact: patient_contact)
  end

  def non_sip_operator_agent_aor?(key_norm, item)
    key_norm == 'operator_agent_aor' && item.is_a?(String)
  end

  def replace_non_sip_operator_agent_aor(item)
    safe = Llm::PiiSessionPseudonymizer.safe_utf8_text(item)
    return redact_json_or_text(safe, DEFAULT_REDACT_OPTS.merge(ignore_clinic_emails: true)) if safe.include?('{') || safe.include?('[')

    redact_text(safe, ignore_clinic_emails: true)
  end

  def replace_sensitive_iin(item)
    Llm::IinTokenVault.active? ? Llm::IinTokenVault.tokenize(item) : Scheduling::IinValidator::REDACTED_PLACEHOLDER
  end

  def patient_scoped_phone?(key_norm, patient_contact)
    patient_contact || PATIENT_SCOPED_PHONE_KEYS.include?(key_norm)
  end

  def patient_scoped_email?(key_norm, patient_contact)
    patient_contact || PATIENT_SCOPED_EMAIL_KEYS.include?(key_norm)
  end

  def replace_sensitive_phone(item, force_patient: false)
    if force_patient
      Llm::PiiSessionPseudonymizer.exclude_public_phones!(item.to_s) if Llm::PiiSessionPseudonymizer.active?
    elsif Llm::PiiSessionPseudonymizer.clinic_phone_value?(item, account_id: resolve_account_id, allow_bare_local: true)
      return item
    end

    return Llm::PiiSessionPseudonymizer.tokenize_phone(item.to_s, allow_bare_local: true) if Llm::PiiSessionPseudonymizer.active?

    Llm::PiiSessionPseudonymizer::REDACTED_PHONE_PLACEHOLDER
  end

  def replace_sensitive_email(item, force_patient: false, ignore_clinic_emails: false)
    if force_patient
      Llm::PiiSessionPseudonymizer.exclude_public_emails!(item.to_s) if Llm::PiiSessionPseudonymizer.active?
    elsif !ignore_clinic_emails && Llm::PiiSessionPseudonymizer.clinic_email_value?(item, account_id: resolve_account_id)
      return item
    end

    return Llm::PiiSessionPseudonymizer.tokenize_email(item.to_s, ignore_clinic_emails: ignore_clinic_emails) if Llm::PiiSessionPseudonymizer.active?

    Llm::PiiSessionPseudonymizer::REDACTED_EMAIL_PLACEHOLDER
  end

  def replace_sensitive_patient_name(item)
    return Llm::PiiSessionPseudonymizer.tokenize_name(item.to_s) if Llm::PiiSessionPseudonymizer.active?

    redact_stateless_patient_name(item.to_s)
  end

  def redact_stateless_patient_name(raw_value)
    safe = Llm::PiiSessionPseudonymizer.safe_utf8_text(raw_value)
    return Llm::PiiSessionPseudonymizer::REDACTED_PLACEHOLDER unless safe.match?(Llm::PiiSessionPseudonymizer::EXISTING_NAME_FIELD_TOKEN_PATTERN)

    safe.split(Llm::PiiSessionPseudonymizer::EXISTING_NAME_FIELD_TOKEN_SPLIT_PATTERN).map do |part|
      next part if part.empty? || part.match?(Llm::PiiSessionPseudonymizer::EXISTING_NAME_FIELD_TOKEN_EXACT_PATTERN)

      m = Llm::PiiSessionPseudonymizer::NAME_SEGMENT_EDGES_PATTERN.match(part)
      m.nil? || m[2].strip.empty? ? part : "#{m[1]}#{Llm::PiiSessionPseudonymizer::REDACTED_PLACEHOLDER}#{m[3]}"
    end.join
  end

  def doctor_resource_hash?(hash, inherited: false, norm_keys: nil)
    keys = norm_keys || hash.each_key.map { |k| k.to_s.strip.downcase }
    return false if strict_patient_or_contact_hash?(hash, norm_keys: keys)
    return true if inherited

    explicit_resource_kind?(hash) || keys.include?('resource_id') || resource_ref_hash?(hash)
  end

  def strict_patient_or_contact_hash?(hash, norm_keys: nil)
    return true if non_resource_kind?(hash)

    keys = norm_keys || hash.each_key.map { |k| k.to_s.strip.downcase }
    keys.any? { |k| STRICT_PATIENT_OR_CONTACT_INDICATOR_KEYS.include?(k) }
  end

  def explicit_patient_entity_hash?(hash)
    ENTITY_CLASSIFIER_KEYS.any? do |k|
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
    ENTITY_CLASSIFIER_KEYS.any? do |k|
      NON_RESOURCE_KIND_VALUES.include?((hash[k] || hash[k.to_sym]).to_s.strip.downcase)
    end
  end

  def explicit_resource_kind?(hash)
    ENTITY_CLASSIFIER_KEYS.any? do |k|
      DOCTOR_ENTITY_KIND_VALUES.include?((hash[k] || hash[k.to_sym]).to_s.strip.downcase)
    end
  end

  def resource_ref_hash?(hash)
    (hash['ref'] || hash[:ref]).to_s.strip.start_with?('resource:')
  end

  def doctor_resource_child?(key_norm, context)
    DOCTOR_RESOURCE_CONTAINER_KEYS.include?(key_norm) ||
      (context[:resource_ref] && key_norm == 'data') ||
      (context[:doctor_resource] && DOCTOR_RESOURCE_NESTED_WRAPPER_KEYS.include?(key_norm))
  end

  def confirmed_doctor_role_entry?(key_norm, item, doctor_resource: false)
    return false unless item.is_a?(String)
    return false unless DOCTOR_ROLE_KEYS.include?(key_norm) ||
                        (doctor_resource && PATIENT_CONTAINER_NAME_KEYS.include?(key_norm))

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

  def sensitive_iin_entry?(key_norm, item)
    SENSITIVE_IIN_KEYS.include?(key_norm) &&
      (item.is_a?(String) || item.is_a?(Integer)) &&
      Scheduling::IinValidator.iin_like?(item)
  end

  def sensitive_phone_entry?(key_norm, item)
    SENSITIVE_PHONE_KEYS.include?(key_norm) &&
      Llm::PiiSessionPseudonymizer.phone_like_value?(item, allow_bare_local: true)
  end

  def sensitive_email_entry?(key_norm, item)
    SENSITIVE_EMAIL_KEYS.include?(key_norm) &&
      Llm::PiiSessionPseudonymizer.email_like_value?(item)
  end

  def sensitive_patient_name_entry?(key_norm, item, patient_contact: false)
    return false unless item.is_a?(String)

    matched_key = SENSITIVE_PATIENT_NAME_KEYS.include?(key_norm) ||
                  (patient_contact && PATIENT_CONTAINER_NAME_KEYS.include?(key_norm))
    return false unless matched_key

    safe = Llm::PiiSessionPseudonymizer.safe_utf8_text(item)
    safe.strip.present? && !Llm::PiiSessionPseudonymizer.token_only_name_value?(safe)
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
                       :redact_text_with_truncated_json_context, :collect_truncated_json_name_actions,
                       :next_truncated_json_string_pair, :parse_truncated_json_pair_value, :scan_truncated_json_value_bounds,
                       :truncated_unclosed_value_bounds, :trailing_ellipsis_at?,
                       :truncated_json_pair_action, :truncated_name_key?, :truncated_pair_effective_roles,
                       :build_truncated_name_action, :truncated_patient_name_pair?, :truncated_doctor_name_pair?,
                       :masked_truncated_name_segment, :rebuild_slice_with_actions,
                       :new_json_context_cursor, :skip_balanced_json_in_cursor, :advance_json_context_to,
                       :step_json_context_token, :push_json_context_frame,
                       :build_embedded_json_segment, :apply_object_context_string, :context_value_relevant?,
                       :pii_token_bracket_at?, :odd_preceding_backslashes?, :patient_contact_hash?, :redactable_value?,
                       :update_json_stack_punctuation, :close_json_context_frame, :consume_json_context_string,
                       :decode_json_string_literal, :decode_json_string_content, :decode_surrogate_pair,
                       :decode_unicode_escape, :unescape_json_char, :skip_json_ws, :next_utf8_boundary,
                       :apply_json_context_token, :apply_json_context_key, :apply_json_context_value,
                       :apply_json_kind_value, :apply_json_ref_value, :resolve_json_stack_roles,
                       :truncated_object_roles_after, :step_truncated_roles_scan, :inspect_truncated_sibling_key, :apply_truncated_sibling_key,
                       :inspect_truncated_sibling_value, :apply_truncated_sibling_value, :apply_truncated_classifier_value,
                       :truncated_bracket_delta,
                       :next_json_start_index, :extract_embedded_json_span, :find_balanced_json_end,
                       :advance_past_json_string, :json_bracket_delta, :json_container_string?,
                       :parse_json_container, :contains_invalid_utf8?,
                       :redact_hash, :build_hash_context, :chat_message_hash?, :redact_hash_entry, :protocol_skip_entry?, :sip_aor_entry?,
                       :child_patient_contact?, :skip_hash_entry?,
                       :sensitive_scalar_replacement, :non_sip_operator_agent_aor?, :replace_non_sip_operator_agent_aor,
                       :replace_sensitive_iin, :patient_scoped_phone?, :patient_scoped_email?,
                       :replace_sensitive_phone, :replace_sensitive_email, :replace_sensitive_patient_name,
                       :redact_stateless_patient_name,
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

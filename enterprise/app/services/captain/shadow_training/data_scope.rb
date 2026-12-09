# frozen_string_literal: true

module Captain::ShadowTraining::DataScope
  PII = Llm::PiiSessionPseudonymizer
  ADDRESSES = Captain::ShadowTraining::ClinicAddresses
  CLINIC_LABEL = /(?<![[:alpha:]])(?:клиник\p{L}*|медцентр\p{L}*|филиал\p{L}*|центр\p{L}*|мц|мо|емхана|clinic|branch|
                  услуг\p{L}*|service)\s*[:"«„]?\s*\z/ix
  BIRTH_KEY = /\A#{PII::BIRTH_LABEL}\z/i
  DOCTOR_PREFIX = Regexp.union(PII::DOCTOR_TITLE_PRE_CONTEXT_SUFFIX, PII::DOCTOR_CLINICAL_PRE_CONTEXT_SUFFIX)
  PATIENT_LABEL = /(?:пациент\p{L}*|толық\s+аты-жөні|фио|имя|patient|name)\s*[:«"]?\s*\z/i
  NAME_TOKEN_SEQUENCE = /\[PII_NAME_[0-9A-F]{8}\](?:[ \t]+\[PII_NAME_[0-9A-F]{8}\])+/

  # Unlike delivery to this patient, stored evidence may only resolve public clinic values.
  def self.reply_text(text)
    return text unless text.is_a?(String)

    masked = redact_payload(text)
    masked = Llm::IinTokenVault.strip_tokens(masked, Scheduling::IinValidator::REDACTED_PLACEHOLDER)
    public_names = restore_catalog_names(masked)
    reply = PII.unmask_customer_text(public_names) { |value, match| public_reply_value?(value, match) }
    Scheduling::IinValidator.redact_text(ADDRESSES.mask(reply))
  end

  def self.restore_catalog_names(text)
    text.gsub(NAME_TOKEN_SEQUENCE) do |sequence|
      match = Regexp.last_match
      candidate = PII.unmask_text(sequence)
      public_name?(candidate, match) ? candidate : sequence
    end
  end

  def self.judge_input(data)
    reply = reply_text(data.fetch(:ai_reply))
    redacted = redact_payload(data.except(:ai_reply, :facts))
    redacted[:facts] = redact_catalog(data[:facts]) if data.key?(:facts)
    names = Captain::ShadowTraining::SpecialistNames.new(redacted.fetch(:facts, []))
    names.normalize_replies(redacted.merge(ai_reply: reply))
  end

  def self.redact_payload(value)
    Llm::OutboundIinRedactor.redact_payload(mask_evidence(value))
  end

  def self.redact_catalog(value) = PII.without_birth_date_redaction { redact_payload(value) }

  def self.redact_snapshot(snapshot)
    snapshot = snapshot.deep_stringify_keys
    sanitized = redact_payload(snapshot.except('agent_contexts', 'facts'))
    sanitized['facts'] = redact_catalog(snapshot['facts']) if snapshot.key?('facts')
    return sanitized unless snapshot['agent_contexts']

    sanitized.merge('agent_contexts' => snapshot['agent_contexts'].transform_values do |context|
      redacted = context.transform_values { |value| value.is_a?(String) ? static_text(value) : redact_catalog(value) }
      next redacted if redacted['stable_system_prompt'].blank?

      redacted['volatile_system_prompt'] = redact_payload(context['volatile_system_prompt'])
      redacted.merge('system_prompt' => Captain::PromptParts.join(redacted.values_at('stable_system_prompt', 'volatile_system_prompt')))
    end)
  end

  def self.static_text(text)
    masked = PII.redact_text_stateless(ADDRESSES.mask(PII.safe_utf8_text(text)), account_id: PII.current_scope&.fetch(:account_id), evidence: true)
    Llm::OutboundStaticPrefixRedactor.redact_static_message(masked)
  end

  def self.mask_evidence(value)
    case value
    when String then ADDRESSES.mask(PII.redact_birth_dates(PII.safe_utf8_text(value)))
    when Array then value.map { |item| mask_evidence(item) }
    when Hash then value.to_h { |key, item| [key, mask_field(key, item)] }
    else value
    end
  end

  def self.mask_field(key, value)
    return PII::REDACTED_BIRTH_DATE if value.present? && key.to_s.match?(BIRTH_KEY)

    mask_evidence(value)
  end

  def self.public_reply_value?(value, match)
    case match[1]
    when 'PHONE' then PII.clinic_phone_value?(value)
    when 'EMAIL' then PII.clinic_email_value?(value)
    when 'NAME' then public_name?(value, match)
    else false
    end
  end

  def self.public_name?(value, match)
    prefix = match.pre_match.last(80)
    suffix = match.post_match.first(48)
    return false if prefix.match?(PATIENT_LABEL)
    return ADDRESSES.verified_fragment?(value, suffix) if prefix.match?(ADDRESSES::LABEL)
    return true if public_doctor_name?(value, prefix, suffix)

    prefix.match?(CLINIC_LABEL) && PII.verified_clinic_labels.fetch(:names, []).any? { |name| name.casecmp?(value) }
  end

  def self.public_doctor_name?(value, prefix, suffix)
    PII.confirmed_clinic_doctor_name?(value) &&
      (prefix.match?(DOCTOR_PREFIX) || suffix.match?(PII::DOCTOR_POST_CONTEXT_PREFIX) || value.split.size > 1)
  end

  private_class_method :restore_catalog_names, :redact_catalog, :static_text, :mask_evidence, :mask_field,
                       :public_reply_value?, :public_name?, :public_doctor_name?

  def self.active?
    Llm::EventBus.snapshot_context['project_case_id'] == 'shadow_training'
  end

  def self.with(run, &)
    Llm::EgressGuard.with(validation: -> { Captain::ShadowTraining::Eligibility.ensure_run!(run) }) do
      with_conversation(run.conversation, &)
    end
  end

  def self.with_conversation(conversation, &)
    scope_id = Llm::IinTokenVault.conversation_scope_id(conversation)
    Llm::IinTokenVault.with_scope(account_id: conversation.account_id, scope_id: scope_id) do
      Llm::EventBus.with_context(project_case_id: 'shadow_training') do
        PII.with_scope(account_id: conversation.account_id, scope_id: scope_id, conversation: conversation, evidence: true, &)
      end
    end
  end
end

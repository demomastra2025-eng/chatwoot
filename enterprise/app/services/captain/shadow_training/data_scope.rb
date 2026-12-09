# frozen_string_literal: true

module Captain::ShadowTraining::DataScope
  STATE_KEY = :captain_shadow_training_data_scope
  PII = Llm::PiiSessionPseudonymizer
  CLINIC_LABEL = /(?<![[:alpha:]])(?:клиник\p{L}*|медцентр\p{L}*|филиал\p{L}*|центр\p{L}*|мц|мо|емхана|clinic|branch)\s*["«„]?\s*\z/i
  ADDRESS_LABEL = /(?<![[:alpha:]])(?:адрес\p{L}*|мекенжай\p{L}*|ул\.?|проспект\p{L}*|көшесі|даңғылы|address)\s*[:«"]?\s*\z/i

  DOCTOR_PREFIX = Regexp.union(PII::DOCTOR_TITLE_PRE_CONTEXT_SUFFIX, PII::DOCTOR_CLINICAL_PRE_CONTEXT_SUFFIX)
  PATIENT_LABEL = /(?:пациент\p{L}*|толық\s+аты-жөні|фио|имя|patient|name)\s*[:«"]?\s*\z/i
  NAME_TOKEN_SEQUENCE = /\[PII_NAME_[0-9A-F]{8}\](?:[ \t]+\[PII_NAME_[0-9A-F]{8}\])+/

  # Unlike delivery to this patient, stored evidence may only resolve public clinic values.
  def self.reply_text(text, clinic_context: nil)
    return text unless text.is_a?(String)

    PII.register_clinic_contacts!(clinic_context) if clinic_context.present?
    masked = Llm::OutboundIinRedactor.redact_text(text)
    masked = Llm::IinTokenVault.strip_tokens(masked, Scheduling::IinValidator::REDACTED_PLACEHOLDER)
    public_names = restore_catalog_names(masked, clinic_context)
    reply = PII.unmask_customer_text(public_names) { |value, match| public_reply_value?(value, match, clinic_context) }
    Scheduling::IinValidator.redact_text(reply)
  end

  def self.restore_catalog_names(text, clinic_context)
    text.gsub(NAME_TOKEN_SEQUENCE) do |sequence|
      prefix = Regexp.last_match.pre_match.last(80)
      candidate = PII.unmask_text(sequence)
      public = PII.confirmed_clinic_doctor_name?(candidate) || public_clinic_label?(candidate, prefix, clinic_context)
      public && !prefix.match?(PATIENT_LABEL) ? candidate : sequence
    end
  end

  def self.judge_input(data, clinic_context:)
    reply = reply_text(data.fetch(:ai_reply), clinic_context: clinic_context)
    redacted = Llm::OutboundIinRedactor.redact_payload(data.except(:ai_reply))
    names = Captain::ShadowTraining::SpecialistNames.new(redacted.fetch(:facts, []))
    names.normalize_replies(redacted.merge(ai_reply: reply))
  end

  def self.public_reply_value?(value, match, clinic_context)
    case match[1]
    when 'PHONE' then PII.clinic_phone_value?(value)
    when 'EMAIL' then PII.clinic_email_value?(value)
    when 'NAME' then public_name?(value, match, clinic_context)
    else false
    end
  end

  def self.public_name?(value, match, clinic_context)
    prefix = match.pre_match.last(80)
    suffix = match.post_match.first(48)
    return false if prefix.match?(PATIENT_LABEL)
    return true if public_doctor_name?(value, prefix, suffix)

    public_clinic_label?(value, prefix, clinic_context)
  end

  def self.public_clinic_label?(value, prefix, clinic_context)
    return false unless prefix.match?(CLINIC_LABEL) || prefix.match?(ADDRESS_LABEL)

    clinic_context.to_s.match?(/(?<![[:alnum:]])#{Regexp.escape(value)}(?![[:alnum:]])/i)
  end

  def self.public_doctor_name?(value, prefix, suffix)
    PII.confirmed_clinic_doctor_name?(value) &&
      (prefix.match?(DOCTOR_PREFIX) || suffix.match?(PII::DOCTOR_POST_CONTEXT_PREFIX) || value.split.size > 1)
  end

  private_class_method :restore_catalog_names, :public_reply_value?, :public_name?, :public_clinic_label?, :public_doctor_name?

  def self.active?
    ActiveSupport::IsolatedExecutionState[STATE_KEY] == true ||
      (defined?(Llm::EventBus) && Llm::EventBus.snapshot_context['project_case_id'] == 'shadow_training')
  end

  def self.with_redaction
    previous = ActiveSupport::IsolatedExecutionState[STATE_KEY]
    ActiveSupport::IsolatedExecutionState[STATE_KEY] = true
    yield
  ensure
    ActiveSupport::IsolatedExecutionState[STATE_KEY] = previous
  end

  def self.with(run, &)
    scope_id = Llm::IinTokenVault.conversation_scope_id(run.conversation)
    with_redaction do
      Llm::EgressGuard.with(validation: -> { Captain::ShadowTraining::Eligibility.ensure_run!(run) }) do
        Llm::IinTokenVault.with_scope(account_id: run.account_id, scope_id: scope_id) do
          Llm::EventBus.with_context(project_case_id: 'shadow_training') do
            Llm::PiiSessionPseudonymizer.with_scope(account_id: run.account_id, scope_id: scope_id, conversation: run.conversation, &)
          end
        end
      end
    end
  end
end

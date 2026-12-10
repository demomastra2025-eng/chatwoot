# frozen_string_literal: true

# Routes routine internal classification and utility tasks to the cheapest fast ZDR-verified
# model tier with bounded reasoning effort ('none' or 'low'), while preserving strong primary
# models for live patient replies (captain_agent).
class Llm::TaskModelTier
  LIVE_PRIMARY_FEATURES = %w[captain_agent assistant copilot].freeze
  FAST_ZDR_DECISION_MODELS = %w[
    perplexity/pplx-decider-flash-v1.2
    typesafe/jev-1.14
  ].freeze
  FAST_ZDR_CHAT_MODELS = %w[
    anthropic/claude-haiku-5.5
    openai/gpt-4o-mini
    google/gemini-3.1-flash-lite
    google/gemini-2.5-flash-lite
  ].freeze
  FAST_ZDR_CHAT_MODEL = FAST_ZDR_CHAT_MODELS.first
  DISABLED_ENDPOINT_STATUSES = %w[disabled inactive offline unavailable deprecated down].freeze

  class << self
    def fast_zdr_decision_models(models = nil)
      candidates = Array(models).presence || env_fast_zdr_decision_models
      zdr_only = candidates.map(&:to_s).select { |model| Llm::OpenRouterDecisionClient.zdr_supported_model?(model) }.uniq
      zdr_only.presence || FAST_ZDR_DECISION_MODELS
    end

    def fast_zdr_chat_model(feature:, account: nil, respect_explicit_slot: true)
      normalized = Llm::FeatureProfile.normalize_feature(feature)
      return Llm::Config.model_for(feature: feature, account: account) if LIVE_PRIMARY_FEATURES.include?(normalized)

      pinned = resolved_explicit_slot_model(feature, normalized, account: account) if respect_explicit_slot
      return pinned if pinned.present?

      fast_candidate = FAST_ZDR_CHAT_MODELS.find do |candidate|
        zdr_verified_chat_model?(candidate, feature: normalized, account: account)
      end
      return fast_candidate if fast_candidate.present?

      fallback_chat_model(feature, normalized, account: account, respect_explicit_slot: respect_explicit_slot)
    end

    def routine_thinking_options(model:, account: nil, prefer_none: true)
      return if model.blank?

      contract = Llm::ModelParameters.for(model, account: account)
      efforts = contract.reasoning_efforts
      return select_effort(efforts, prefer_none: prefer_none) if efforts.any?

      fallback_low_effort(model, account: account)
    rescue StandardError
      nil
    end

    def routine_reasoning_params(model:, account: nil, prefer_none: true)
      options = routine_thinking_options(model: model, account: account, prefer_none: prefer_none)
      return options unless options == { effort: 'none' }

      Llm::ModelParameters.for(model, account: account).disabled_reasoning_uses_flag? ? { enabled: false } : options
    rescue StandardError
      options
    end

    private

    def resolved_explicit_slot_model(feature, normalized, account:)
      return unless explicit_slot_configured?(feature)

      pinned = Llm::Config.model_for(feature: feature, account: account)
      pinned if usable_chat_model?(pinned, feature: normalized, account: account)
    end

    def fallback_chat_model(feature, normalized, account:, respect_explicit_slot:)
      return nil if !respect_explicit_slot && explicit_slot_configured?(feature)

      fallback = Llm::Config.model_for(feature: feature, account: account)
      fallback if usable_chat_model?(fallback, feature: normalized, account: account)
    end

    def usable_chat_model?(model_id, feature:, account:)
      return false if model_id.blank?
      return true unless openrouter_model?(model_id, account: account)

      zdr_verified_chat_model?(model_id, feature: feature, account: account)
    end

    def openrouter_model?(model_id, account:)
      return false unless Llm::Config.provider_available?(Llm::OpenRouterModelCatalog::PROVIDER, account: account)

      canonical = Llm::Models.canonical_model_name(model_id)
      Llm::Models.provider_for(canonical, account: account) == Llm::OpenRouterModelCatalog::PROVIDER
    rescue StandardError
      false
    end

    def zdr_verified_chat_model?(model_id, feature:, account:)
      return false if model_id.blank?

      policy = Llm::OpenRouterWorkspacePolicy.resolve(account: account)
      runtime_preferences = policy.zdr_enforced? ? { 'privacy_profile' => 'zdr_required' } : nil
      resolution = Llm::OpenRouterCapabilityResolver.call(
        model_id: model_id,
        feature: feature,
        account: account,
        runtime_preferences: runtime_preferences
      )
      return false unless resolution.allowed?
      return true unless policy.zdr_enforced?

      endpoints = Array(resolution.endpoint_metadata.to_h['endpoints'])
      endpoints.any? { |endpoint| active_zdr_endpoint?(endpoint) }
    rescue StandardError
      false
    end

    def active_zdr_endpoint?(endpoint)
      return false unless endpoint.is_a?(Hash)

      attrs = endpoint.stringify_keys
      return false unless ActiveModel::Type::Boolean.new.cast(attrs['zdr'])
      return false if endpoint_disabled?(attrs)

      status = attrs['status'].to_s.strip.downcase
      return true if status.blank?

      DISABLED_ENDPOINT_STATUSES.exclude?(status) && !status.match?(/\A-\d+\z/)
    end

    def endpoint_disabled?(attrs)
      bool = ActiveModel::Type::Boolean.new
      return true if bool.cast(attrs['disabled']) || bool.cast(attrs.dig('raw_payload', 'disabled'))
      return true if attrs.key?('enabled') && bool.cast(attrs['enabled']) == false

      raw = attrs['raw_payload']
      raw.is_a?(Hash) && raw.key?('enabled') && bool.cast(raw['enabled']) == false
    end

    def env_fast_zdr_decision_models
      raw = ENV.fetch('LLM_FAST_ZDR_DECISION_MODELS', '').to_s.strip
      return FAST_ZDR_DECISION_MODELS if raw.empty?

      raw.split(/[\s,]+/).compact_blank
    end

    def explicit_slot_configured?(feature)
      config_name = Llm::Config::INSTALLATION_MANAGED_MODEL_CONFIGS[feature.to_s]
      return false if config_name.blank?

      InstallationConfig.find_by(name: config_name)&.value.present?
    rescue StandardError
      false
    end

    def select_effort(efforts, prefer_none:)
      return { effort: 'none' } if prefer_none && efforts.include?('none')
      return { effort: 'low' } if efforts.include?('low')

      nil
    end

    def fallback_low_effort(model, account:)
      canonical = Llm::Models.canonical_model_name(model)
      config = Llm::Models.model_config(canonical, account: account).to_h.deep_stringify_keys
      return unless config['provider'] == 'openrouter'
      return unless Array(config['supported_parameters']).map(&:to_s).include?('reasoning_effort')

      { effort: 'low' }
    end
  end
end

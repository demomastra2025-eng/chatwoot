# frozen_string_literal: true

class Llm::OpenRouterRoutingProfile
  RESPONSE_HEALING_PLUGIN_ID = 'response-healing'
  BALANCED_STRATEGY = 'balanced'
  EXACTO_STRATEGY = 'exacto'
  AUTO_EXACTO_STRATEGY = 'auto_exacto'
  LOW_LATENCY_STRATEGY = 'low_latency'
  LOW_COST_STRATEGY = 'low_cost'
  STRICT_TOOLS_STRATEGY = 'strict_tools'
  ZDR_STRICT_STRATEGY = 'zdr_strict'
  ROUTING_STRATEGIES = [
    BALANCED_STRATEGY,
    EXACTO_STRATEGY,
    AUTO_EXACTO_STRATEGY,
    LOW_LATENCY_STRATEGY,
    LOW_COST_STRATEGY,
    STRICT_TOOLS_STRATEGY,
    ZDR_STRICT_STRATEGY
  ].freeze
  ROUTING_STRATEGY_KEYS = %w[openrouter_routing_strategy routing_strategy].freeze
  PROVIDER_ORDER_KEYS = %w[openrouter_provider_order provider_order].freeze
  MODEL_FALLBACK_RUNTIME_KEY = 'openrouter_allow_model_fallbacks'
  PROVIDER_RUNTIME_PREFERENCE_KEYS = {
    'openrouter_provider_only' => :only,
    'provider_only' => :only,
    'openrouter_provider_ignore' => :ignore,
    'provider_ignore' => :ignore,
    'openrouter_provider_quantizations' => :quantizations,
    'provider_quantizations' => :quantizations,
    'openrouter_sort' => :sort,
    'provider_sort' => :sort,
    'openrouter_preferred_min_throughput' => :preferred_min_throughput,
    'preferred_min_throughput' => :preferred_min_throughput,
    'openrouter_preferred_max_latency' => :preferred_max_latency,
    'preferred_max_latency' => :preferred_max_latency,
    'openrouter_max_price' => :max_price,
    'max_price' => :max_price,
    'openrouter_enforce_distillable_text' => :enforce_distillable_text,
    'enforce_distillable_text' => :enforce_distillable_text,
    'openrouter_allow_fallbacks' => :allow_fallbacks,
    'openrouter_require_parameters' => :require_parameters,
    'openrouter_zdr' => :zdr,
    'openrouter_data_collection' => :data_collection
  }.freeze

  FEATURE_ALIASES = {
    'assistant' => 'captain_agent',
    'captain' => 'captain_agent',
    'captain_agent' => 'captain_agent',
    'help_center_search' => 'embedding'
  }.freeze

  FALLBACK_MODELS = {
    'captain_agent' => %w[openai/gpt-5.4-mini openai/gpt-5.4],
    'copilot' => %w[openai/gpt-5.4-mini],
    'editor' => %w[openai/gpt-5.4-mini openai/gpt-4.1-mini],
    'label_suggestion' => %w[openai/gpt-5.4-mini openai/gpt-4.1-mini],
    'audio_transcription' => [],
    'moderation' => [],
    # Vectors of two models cannot be compared: the embedding client sends one model and never a list of fallbacks.
    'embedding' => [],
    'knowledge_rerank' => []
  }.freeze
  LUNA_PRIMARY_MODEL = 'openai/gpt-6-luna'
  LUNA_FALLBACK_MODEL = 'openai/gpt-5.6-luna'
  DEEPSEEK_V41_FLASH_MODEL = 'deepseek/deepseek-v4.1-flash-1017'
  DEEPSEEK_V41_FLASH_FALLBACK_MODEL = LUNA_PRIMARY_MODEL
  DEEPSEEK_V41_FLASH_PROVIDERS = %w[pearl-research/fp4 cohere/fp8 sail-research/fp4].freeze
  PRIMARY_FALLBACK_MODELS = {
    LUNA_PRIMARY_MODEL => LUNA_FALLBACK_MODEL
  }.freeze
  LUNA_CHAT_FEATURES = %w[copilot editor label_suggestion customer_notice].freeze
  # A customer's image goes only to providers the platform trusts with it, and a feature of the images (the two readers and the
  # router) has no fallback model. `data_collection: deny` alone does not keep an image from a provider that is not listed: a
  # screen of 27.10 reached endpoints of Chinese vendors for models that had them. The providers are named by the vendor of the model
  # (the first part of its id) with their OpenRouter slugs.
  IMAGE_FEATURES = %w[image_recognition image_handwriting image_routing].freeze
  TRUSTED_IMAGE_PROVIDERS = {
    'google' => %w[google-vertex google-ai-studio].freeze,
    'openai' => %w[openai azure].freeze,
    'perplexity' => %w[perplexity].freeze
  }.freeze
  VENDOR_COMPATIBLE_PROVIDERS = {
    'google' => %w[google google-vertex google-ai-studio].freeze,
    'anthropic' => %w[anthropic amazon-bedrock google-vertex].freeze,
    'openai' => %w[openai azure].freeze
  }.freeze
  # OpenRouter rejects a request whose `models` array has more than three items ("'models' array must have 3 items or fewer").
  MAX_MODELS = 3
  EXCLUDED_CAPTAIN_PROVIDER_ENDPOINTS = %w[openai/fast openai/priority openai/flex].freeze

  NATIVE_ENDPOINTS = {
    'audio_transcription' => '/audio/transcriptions',
    'embedding' => '/embeddings',
    'knowledge_rerank' => '/rerank'
  }.freeze

  attr_reader :feature_key, :model, :account, :models, :provider_preferences, :plugins, :headers, :native_endpoint,
              :workspace_policy, :runtime_preferences

  # An image model that has no trusted provider (a vendor that is not in TRUSTED_IMAGE_PROVIDERS, or a model id without a vendor).
  class UntrustedImageModelError < ArgumentError; end
  class IncompatibleProviderConstraintError < ArgumentError; end

  class << self
    # The OpenRouter provider slugs that may serve an image model, nil for a vendor the platform does not trust with images.
    def deepseek_v41_flash_model?(model_name)
      raw = model_name.to_s.strip
      return false if raw.blank?

      canonical = Llm::Models.respond_to?(:canonical_model_name) ? Llm::Models.canonical_model_name(raw) : raw
      normalized = canonical.to_s.strip.downcase
      normalized == DEEPSEEK_V41_FLASH_MODEL || normalized.start_with?("#{DEEPSEEK_V41_FLASH_MODEL}:")
    end

    def model_fallbacks_allowed?(account: nil, runtime_preferences: {})
      prefs = runtime_preferences.respond_to?(:to_h) ? runtime_preferences.to_h.deep_stringify_keys : {}
      value = if prefs.key?(MODEL_FALLBACK_RUNTIME_KEY)
                prefs[MODEL_FALLBACK_RUNTIME_KEY]
              else
                account_runtime_preferences_for(account)[MODEL_FALLBACK_RUNTIME_KEY]
              end
      return true if value.nil?

      ActiveModel::Type::Boolean.new.cast(value)
    rescue StandardError
      true
    end

    def explicit_provider_only(account: nil, runtime_preferences: {})
      prefs = runtime_preferences.respond_to?(:to_h) ? runtime_preferences.to_h.deep_stringify_keys : {}
      account_prefs = account_runtime_preferences_for(account)
      raw = first_present_provider_only(prefs) || first_present_provider_only(account_prefs)
      Array(raw).filter_map { |slug| slug.to_s.strip.presence }.uniq
    rescue StandardError
      []
    end

    def provider_only_compatible_with_model?(model, only_providers)
      normalized_only = Array(only_providers).filter_map { |slug| standardize_captain_provider(slug).to_s.strip.downcase.presence }.uniq
      return true if normalized_only.blank?

      canonical = canonical_route_model(model)
      return normalized_only.intersect?(DEEPSEEK_V41_FLASH_PROVIDERS) if deepseek_v41_flash_model?(canonical)
      return false if canonical == LUNA_PRIMARY_MODEL

      endpoints = Llm::OpenRouterEndpointCatalog.endpoints_for(canonical)
      return endpoint_matches_only_providers?(endpoints, normalized_only) if endpoints.present?

      vendor_matches_only_providers?(canonical, normalized_only)
    end

    def account_runtime_preferences_for(account)
      if account.respond_to?(:captain_runtime_preferences)
        account.captain_runtime_preferences.to_h.deep_stringify_keys
      elsif account.respond_to?(:captain_preferences)
        account.captain_preferences[:runtime].to_h.deep_stringify_keys
      else
        {}
      end
    end

    def trusted_image_providers(model)
      vendor, name = model.to_s.split('/', 2)
      return if name.blank?

      TRUSTED_IMAGE_PROVIDERS[vendor.downcase]
    end

    def standardize_captain_provider(provider)
      EXCLUDED_CAPTAIN_PROVIDER_ENDPOINTS.include?(provider.to_s.downcase) ? 'openai' : provider
    end

    def for(feature:, model: nil, account: nil, runtime_preferences: nil, privacy_profile: nil)
      feature_key = normalize_feature(feature)
      new(
        feature_key: feature_key,
        model: model,
        account: account,
        runtime_preferences: runtime_preferences,
        privacy_profile: privacy_profile
      )
    end

    def normalize_feature(feature)
      key = feature.to_s.presence || 'captain_agent'
      FEATURE_ALIASES.fetch(key, key)
    end

    private

    def first_present_provider_only(prefs)
      %w[openrouter_provider_only provider_only].each do |key|
        next unless prefs.key?(key)

        values = Array(prefs[key]).filter_map { |entry| entry.to_s.strip.presence }
        return values if values.any?
      end
      nil
    end

    def canonical_route_model(model)
      raw = model.to_s.strip
      Llm::Models.respond_to?(:canonical_model_name) ? Llm::Models.canonical_model_name(raw).to_s.strip : raw
    end

    def endpoint_matches_only_providers?(endpoints, normalized_only)
      Array(endpoints).any? do |endpoint|
        candidates = endpoint_provider_slugs(endpoint)
        normalized_only.any? { |slug| candidates.include?(slug) || (slug.exclude?('/') && candidates.include?(slug.split('/', 2).first)) }
      end
    end

    def endpoint_provider_slugs(endpoint)
      hash = endpoint.respond_to?(:to_h) ? endpoint.to_h.deep_stringify_keys : {}
      [
        hash['tag'],
        hash['provider_key'],
        hash['provider_name'].to_s.parameterize,
        hash['tag'].to_s.split('/', 2).first
      ].filter_map { |value| value.to_s.strip.downcase.presence }.uniq
    end

    def vendor_matches_only_providers?(canonical, normalized_only)
      vendor = model_vendor_for(canonical)
      allowed = VENDOR_COMPATIBLE_PROVIDERS[vendor]
      return false if allowed.blank?

      normalized_only.any? { |slug| allowed.include?(slug) || allowed.include?(slug.split('/', 2).first) }
    end

    def model_vendor_for(model)
      text = model.to_s.strip.downcase
      return text.split('/', 2).first.presence if text.include?('/')
      return 'google' if text.start_with?('gemini-')
      return 'anthropic' if text.start_with?('claude-')
      return 'openai' if text.match?(/\A(?:gpt-|o[134]-)/)

      nil
    end
  end

  def initialize(feature_key:, model: nil, account: nil, runtime_preferences: nil, privacy_profile: nil)
    @feature_key = feature_key
    @model = model.to_s.presence
    @account = account
    @runtime_preferences = normalize_runtime_preferences(runtime_preferences)
    @workspace_policy = Llm::OpenRouterWorkspacePolicy.resolve(
      account: account,
      preferences: @runtime_preferences,
      privacy_profile: privacy_profile
    )
    @models = build_models
    @provider_preferences = build_provider_preferences
    @plugins = []
    @headers = {}
    @native_endpoint = NATIVE_ENDPOINTS[feature_key]
  end

  def fallback_models
    models.drop(model.present? ? 1 : 0)
  end

  def response_healing?
    native_endpoint.blank?
  end

  def model_fallbacks_allowed?
    value = model_fallback_runtime_preference
    return true if value.nil?

    ActiveModel::Type::Boolean.new.cast(value)
  end

  def to_h
    {
      models: models.presence,
      provider: provider_preferences.presence,
      plugins: plugins.presence,
      headers: headers.presence,
      native_endpoint: native_endpoint,
      routing_policy: routing_policy.presence
    }.compact
  end

  def routing_policy
    {
      strategy: routing_strategy.presence,
      provider_order: provider_order.presence,
      allow_fallbacks: provider_preferences[:allow_fallbacks],
      require_parameters: provider_preferences[:require_parameters],
      sort: provider_preferences[:sort],
      preferred_min_throughput: provider_preferences[:preferred_min_throughput],
      preferred_max_latency: provider_preferences[:preferred_max_latency],
      max_price: provider_preferences[:max_price],
      data_collection: provider_preferences[:data_collection],
      zdr: provider_preferences[:zdr]
    }.compact
  end

  private

  def model_fallback_runtime_preference
    return runtime_preferences[MODEL_FALLBACK_RUNTIME_KEY] if runtime_preferences.key?(MODEL_FALLBACK_RUNTIME_KEY)

    account_runtime_preferences[MODEL_FALLBACK_RUNTIME_KEY]
  rescue StandardError
    nil
  end

  # Read only the runtime section: Account#captain_preferences also resolves the default model of every
  # Captain feature, which scans the whole OpenRouter catalog once per feature.
  def account_runtime_preferences
    return account.captain_runtime_preferences.to_h.with_indifferent_access if account.respond_to?(:captain_runtime_preferences)
    return account.captain_preferences[:runtime].to_h.with_indifferent_access if account.respond_to?(:captain_preferences)

    {}
  end

  def build_models
    fallback_models = model_fallbacks_allowed? ? fallback_models_for_feature : []
    ([model] + fallback_models).compact_blank.uniq.first(MAX_MODELS)
  end

  # The agent falls back only to Luna 5.6. The other chat features, when they run on Luna 6, try Luna 5.6 before
  # their own cheaper fallbacks, so a Luna 6 outage does not silently move them to a much smaller model. The list is cut to the
  # models OpenRouter accepts (MAX_MODELS): the last cheaper fallback of editor, label suggestion and image recognition is the one
  # that goes.
  def fallback_models_for_feature
    return [] if self.class.deepseek_v41_flash_model?(model)

    primary_fallback = PRIMARY_FALLBACK_MODELS[model]
    return [primary_fallback] if feature_key == 'captain_agent' && primary_fallback
    return [primary_fallback] + FALLBACK_MODELS.fetch(feature_key, []) if primary_fallback && LUNA_CHAT_FEATURES.include?(feature_key)

    FALLBACK_MODELS.fetch(feature_key, [])
  end

  def build_provider_preferences
    base = workspace_policy.provider_preferences.deep_dup

    feature_preferences = case feature_key
                          when 'captain_agent'
                            {
                              require_parameters: true,
                              sort: { by: 'latency', partition: 'model' },
                              preferred_max_latency: { p90: 3 }
                            }
                          when 'moderation', 'outcome_classification', 'language_detection', 'embedding'
                            # For an embedding: a provider that ignores `dimensions` answers with 3072 numbers, which is refused as a
                            # failed search; OpenRouter then routes only to providers that honour every parameter of the request.
                            { require_parameters: true }
                          when 'copilot'
                            { require_parameters: true, sort: { by: 'latency', partition: 'none' } }
                          when 'customer_notice'
                            { require_parameters: false, sort: { by: 'latency', partition: 'none' } }
                          when 'editor', 'label_suggestion'
                            { require_parameters: false, sort: { by: 'price', partition: 'none' } }
                          else
                            { require_parameters: false }
                          end

    apply_routing_strategy(base.merge(feature_preferences).merge(runtime_provider_preferences)).tap do |provider_preferences|
      preserve_model_priority!(provider_preferences)
      enforce_luna_provider_selection!(provider_preferences)
      enforce_deepseek_v41_flash_provider_selection!(provider_preferences)
      exclude_captain_fast_endpoints!(provider_preferences)
      enforce_trusted_image_providers!(provider_preferences)
      enforce_workspace_privacy!(provider_preferences)
    end
  end

  # Only the trusted providers of the model, whatever a runtime preference of the account asks for; an image model without any
  # is refused here, so no request for it is built.
  def enforce_trusted_image_providers!(provider_preferences)
    return unless IMAGE_FEATURES.include?(feature_key) && model.present?

    trusted = self.class.trusted_image_providers(model)
    raise UntrustedImageModelError, "No trusted provider for the image model #{model.inspect}" if trusted.blank?

    provider_preferences[:only] = trusted.dup
    ordered = Array(provider_preferences[:order]) & trusted
    ordered.present? ? provider_preferences[:order] = ordered : provider_preferences.delete(:order)
  end

  def enforce_luna_provider_selection!(provider_preferences)
    return unless feature_key == 'captain_agent' && models.first == LUNA_PRIMARY_MODEL

    provider_preferences[:sort] = { by: 'latency', partition: 'model' }
    provider_preferences[:allow_fallbacks] = true if provider_preferences[:allow_fallbacks].nil?
    provider_preferences.except!(:preferred_max_latency, :preferred_min_throughput, :order, :only)
  end

  def enforce_deepseek_v41_flash_provider_selection!(provider_preferences)
    return unless self.class.deepseek_v41_flash_model?(models.first)

    allowed_only = constrained_deepseek_only_providers(provider_preferences[:only], DEEPSEEK_V41_FLASH_PROVIDERS)
    allowed_order = constrained_deepseek_order_providers(provider_preferences[:order], allowed_only)

    provider_preferences[:only] = allowed_only
    provider_preferences[:order] = allowed_order
    provider_preferences[:allow_fallbacks] = true if provider_preferences[:allow_fallbacks].nil?
    provider_preferences[:require_parameters] = true
    provider_preferences.except!(:sort, :preferred_max_latency, :preferred_min_throughput)
  end

  def constrained_deepseek_only_providers(requested, allowed)
    requested_list = standardized_deepseek_providers(requested)
    return allowed.dup if requested_list.blank?

    intersection = requested_list & allowed
    return intersection if intersection.present?

    raise IncompatibleProviderConstraintError,
          "Requested OpenRouter provider constraint has no compatible endpoints for #{DEEPSEEK_V41_FLASH_MODEL}"
  end

  def constrained_deepseek_order_providers(requested, allowed)
    requested_list = standardized_deepseek_providers(requested)
    return allowed.dup if requested_list.blank?

    (requested_list & allowed).presence || allowed.dup
  end

  def standardized_deepseek_providers(requested)
    Array(requested).filter_map { |slug| self.class.standardize_captain_provider(slug).to_s.strip.presence }.uniq
  end

  def exclude_captain_fast_endpoints!(provider_preferences)
    return unless feature_key == 'captain_agent'

    provider_preferences[:ignore] = (Array(provider_preferences[:ignore]) + EXCLUDED_CAPTAIN_PROVIDER_ENDPOINTS).uniq
    %i[only order].each do |key|
      next if provider_preferences[key].blank?

      provider_preferences[key] = Array(provider_preferences[key]).map { |slug| self.class.standardize_captain_provider(slug) }.uniq
    end
  end

  # The model the platform chose is tried first; the fallbacks are used only when it fails. Without this the
  # price or latency sort of the editor, hints and copilot would rank all the listed models together and could
  # send every request to a cheaper fallback instead of the chosen model.
  def preserve_model_priority!(provider_preferences)
    prioritized_chat = (model == LUNA_PRIMARY_MODEL || self.class.deepseek_v41_flash_model?(model)) && LUNA_CHAT_FEATURES.include?(feature_key)
    return unless feature_key == 'captain_agent' || prioritized_chat
    return unless models.length > 1
    return unless provider_preferences[:sort].is_a?(Hash)

    provider_preferences[:sort] = provider_preferences[:sort].merge(partition: 'model')
  end

  def normalize_runtime_preferences(preferences)
    return {} unless preferences.respond_to?(:to_h)

    preferences.to_h.deep_stringify_keys
  rescue StandardError
    {}
  end

  def runtime_provider_preferences
    PROVIDER_RUNTIME_PREFERENCE_KEYS.each_with_object({}) do |(preference_key, provider_key), result|
      next if result.key?(provider_key)
      next unless runtime_preferences.key?(preference_key)

      value = normalize_provider_preference_value(provider_key, runtime_preferences[preference_key])
      result[provider_key] = value unless value.nil?
    end
  end

  def normalize_provider_preference_value(provider_key, value)
    case provider_key
    when :only, :ignore, :quantizations
      Array(value).filter_map { |entry| entry.to_s.strip.presence }.presence
    when :allow_fallbacks, :require_parameters, :zdr, :enforce_distillable_text
      ActiveModel::Type::Boolean.new.cast(value)
    when :preferred_min_throughput, :preferred_max_latency
      numeric_provider_preference(value)
    else
      return value.to_h.deep_symbolize_keys if value.respond_to?(:to_h)

      value.presence
    end
  end

  def numeric_provider_preference(value)
    return if value.blank?

    Float(value)
  rescue ArgumentError, TypeError
    value
  end

  def enforce_workspace_privacy!(provider_preferences)
    workspace_preferences = workspace_policy.provider_preferences
    provider_preferences[:data_collection] = workspace_preferences[:data_collection] if workspace_preferences[:data_collection].present?
    apply_workspace_zdr_preference!(provider_preferences, workspace_preferences)
    return unless workspace_policy.zdr_required?

    provider_preferences[:zdr] = true
    provider_preferences[:allow_fallbacks] = false
  end

  def apply_workspace_zdr_preference!(provider_preferences, workspace_preferences)
    if workspace_preferences[:zdr] == true && zdr_compatible_target?
      provider_preferences[:zdr] = true
    elsif !workspace_policy.zdr_required? && !zdr_compatible_target?
      provider_preferences.delete(:zdr)
    end
  end

  def zdr_compatible_target?
    return true unless Llm::FeatureProfile.decision_feature?(feature_key)

    Llm::OpenRouterDecisionClient.zdr_supported_model?(model)
  end

  def apply_routing_strategy(provider_preferences)
    order = provider_order

    case routing_strategy
    when EXACTO_STRATEGY
      return provider_preferences if order.blank?

      provider_preferences.except(:sort).merge(order: order, allow_fallbacks: false)
    when AUTO_EXACTO_STRATEGY
      return provider_preferences if order.blank?

      allow_fallbacks = provider_preferences[:allow_fallbacks] != false
      provider_preferences.except(:sort).merge(order: order, allow_fallbacks: allow_fallbacks)
    when LOW_LATENCY_STRATEGY
      provider_preferences.merge(sort: { by: 'latency', partition: feature_key == 'captain_agent' ? 'model' : 'none' })
    when LOW_COST_STRATEGY
      provider_preferences.merge(sort: { by: 'price', partition: 'none' })
    when STRICT_TOOLS_STRATEGY
      provider_preferences.except(:sort).merge(require_parameters: true)
    when ZDR_STRICT_STRATEGY
      provider_preferences.except(:sort).merge(
        data_collection: 'deny',
        zdr: true,
        allow_fallbacks: false
      )
    else
      order.present? ? provider_preferences.merge(order: order) : provider_preferences
    end
  end

  def routing_strategy
    ROUTING_STRATEGY_KEYS.filter_map { |key| runtime_preferences[key].to_s.presence }.first.to_s.tr('-', '_')
  end

  def provider_order
    PROVIDER_ORDER_KEYS.each do |key|
      order = Array(runtime_preferences[key]).map { |provider| provider.to_s.strip }.compact_blank
      order.map! { |provider| self.class.standardize_captain_provider(provider) } if feature_key == 'captain_agent'
      order.uniq!
      return order if order.present?
    end

    []
  end
end

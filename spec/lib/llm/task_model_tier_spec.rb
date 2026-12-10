# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Llm::TaskModelTier do
  let(:account) { create(:account) }

  describe '.fast_zdr_decision_models' do
    it 'returns active fast ZDR-verified decision models without dead liquid/d1 or non-ZDR models' do
      models = described_class.fast_zdr_decision_models

      expect(models).to eq(%w[perplexity/pplx-decider-flash-v1.2 typesafe/jev-1.14])
      expect(models).not_to include('liquid/d1')
      expect(models).to all(satisfy { |model| Llm::OpenRouterDecisionClient.zdr_supported_model?(model) })
      expect(models & Llm::OpenRouterDecisionClient::NON_ZDR_MODELS).to be_empty
    end

    it 'strips non-ZDR models from explicit or ENV overrides' do
      models = described_class.fast_zdr_decision_models(%w[openai/gpt-6-luna-decisions respan/span-02 typesafe/jev-1.14])
      expect(models).to eq(%w[typesafe/jev-1.14])
    end

    it 'falls back to default fast ZDR tier when all overrides are non-ZDR' do
      models = described_class.fast_zdr_decision_models(%w[openai/gpt-6-luna-decisions respan/span-02])
      expect(models).to eq(described_class::FAST_ZDR_DECISION_MODELS)
    end
  end

  describe '.fast_zdr_chat_model' do
    it 'keeps live patient replies (captain_agent / assistant) on the strong primary model' do
      expect(described_class.fast_zdr_chat_model(feature: :captain_agent, account: account))
        .to eq(Llm::Config.model_for(feature: :captain_agent, account: account))
      expect(described_class.fast_zdr_chat_model(feature: :assistant, account: account))
        .to eq(Llm::Config.model_for(feature: :assistant, account: account))
    end

    it 'rejects cheap chat model when it has 0 active ZDR endpoints and falls back to the verified feature default' do
      upsert_installation_config('CAPTAIN_OPENROUTER_API_KEY', 'sk-or-test-key')
      allow(Llm::OpenRouterEndpointCatalog).to receive(:endpoint_metadata).and_call_original
      allow(Llm::OpenRouterEndpointCatalog).to receive(:endpoint_metadata).with('google/gemini-2.5-flash-lite').and_return(
        { 'endpoints' => [{ 'provider_name' => 'Google', 'zdr' => false }] }
      )
      allow(Llm::OpenRouterEndpointCatalog).to receive(:endpoint_metadata).with('openai/gpt-6-luna').and_return(
        { 'endpoints' => [{ 'provider_name' => 'OpenAI', 'zdr' => true }] }
      )

      expect(described_class.fast_zdr_chat_model(feature: :label_suggestion, account: account))
        .to eq('openai/gpt-6-luna')
    end

    it 'rejects fallback model too when it lacks a confirmed active ZDR endpoint' do
      upsert_installation_config('CAPTAIN_OPENROUTER_API_KEY', 'sk-or-test-key')
      allow(Llm::OpenRouterEndpointCatalog).to receive(:endpoint_metadata).and_call_original
      allow(Llm::OpenRouterEndpointCatalog).to receive(:endpoint_metadata).with('google/gemini-2.5-flash-lite').and_return(
        { 'endpoints' => [{ 'provider_name' => 'Google', 'zdr' => false }] }
      )
      allow(Llm::OpenRouterEndpointCatalog).to receive(:endpoint_metadata).with('openai/gpt-6-luna').and_return(
        { 'endpoints' => [{ 'provider_name' => 'OpenAI', 'zdr' => false }] }
      )

      expect(described_class.fast_zdr_chat_model(feature: :label_suggestion, account: account)).to be_nil
    end

    it 'routes routine internal chat tasks to fast ZDR tier only after verifying capabilities and an active ZDR endpoint' do
      upsert_installation_config('CAPTAIN_OPENROUTER_API_KEY', 'sk-or-test-key')
      allow(Llm::OpenRouterEndpointCatalog).to receive(:endpoint_metadata).and_call_original
      allow(Llm::OpenRouterEndpointCatalog).to receive(:endpoint_metadata).with('google/gemini-2.5-flash-lite').and_return(
        {
          'endpoints' => [
            { 'provider_name' => 'Google', 'zdr' => true, 'supported_parameters' => %w[response_format structured_outputs] }
          ]
        }
      )

      expect(described_class.fast_zdr_chat_model(feature: :label_suggestion, account: account))
        .to eq('google/gemini-2.5-flash-lite')
    end

    it 'ignores disabled or negative-status ZDR endpoints and falls back to the verified feature default' do
      upsert_installation_config('CAPTAIN_OPENROUTER_API_KEY', 'sk-or-test-key')
      allow(Llm::OpenRouterEndpointCatalog).to receive(:endpoint_metadata).and_call_original
      allow(Llm::OpenRouterEndpointCatalog).to receive(:endpoint_metadata).with('google/gemini-2.5-flash-lite').and_return(
        {
          'endpoints' => [
            { 'provider_name' => 'Google', 'zdr' => true, 'status' => 'disabled', 'supported_parameters' => %w[response_format structured_outputs] },
            { 'provider_name' => 'Vertex', 'zdr' => true, 'disabled' => true, 'supported_parameters' => %w[response_format structured_outputs] },
            { 'provider_name' => 'Alt', 'zdr' => true, 'status' => '-2', 'supported_parameters' => %w[response_format structured_outputs] }
          ]
        }
      )
      allow(Llm::OpenRouterEndpointCatalog).to receive(:endpoint_metadata).with('openai/gpt-6-luna').and_return(
        { 'endpoints' => [{ 'provider_name' => 'OpenAI', 'zdr' => true }] }
      )

      expect(described_class.fast_zdr_chat_model(feature: :label_suggestion, account: account))
        .to eq('openai/gpt-6-luna')
    end

    it 'preserves disabled and enabled flags from PostgreSQL ModelEndpointEntry rows when checking ZDR routes' do
      upsert_installation_config('CAPTAIN_OPENROUTER_API_KEY', 'sk-or-test-key')
      Llm::ModelEndpointEntry.create!(
        provider_platform: 'openrouter', model_id: 'google/gemini-2.5-flash-lite',
        endpoint_slug: 'google-disabled', endpoint_provider_name: 'Google', endpoint_provider_key: 'google',
        zdr: true, supported_parameters: %w[response_format structured_outputs],
        raw_payload: { 'disabled' => true }, fetched_at: Time.current
      )
      Llm::ModelEndpointEntry.create!(
        provider_platform: 'openrouter', model_id: 'google/gemini-2.5-flash-lite',
        endpoint_slug: 'vertex-not-enabled', endpoint_provider_name: 'Vertex', endpoint_provider_key: 'vertex',
        zdr: true, supported_parameters: %w[response_format structured_outputs],
        raw_payload: { 'enabled' => false }, fetched_at: Time.current
      )
      Llm::ModelEndpointEntry.create!(
        provider_platform: 'openrouter', model_id: 'openai/gpt-6-luna',
        endpoint_slug: 'openai-active', endpoint_provider_name: 'OpenAI', endpoint_provider_key: 'openai',
        zdr: true, supported_parameters: %w[response_format structured_outputs],
        raw_payload: { 'enabled' => true }, fetched_at: Time.current
      )
      Rails.cache.clear
      %i[@cached_endpoint_configs @cached_endpoint_configs_refresh_marker @cached_endpoint_configs_loaded].each do |ivar|
        Llm::OpenRouterEndpointCatalog.instance_variable_set(ivar, nil)
      end

      expect(described_class.fast_zdr_chat_model(feature: :label_suggestion, account: account))
        .to eq('openai/gpt-6-luna')
    end

    it 'respects an explicitly pinned platform installation slot when ZDR-verified' do
      upsert_installation_config('CAPTAIN_OPENROUTER_API_KEY', 'sk-or-test-key')
      upsert_installation_config('CAPTAIN_LABEL_SUGGESTION_MODEL', 'openai/gpt-5.6-luna')
      allow(Llm::OpenRouterEndpointCatalog).to receive(:endpoint_metadata).and_call_original
      allow(Llm::OpenRouterEndpointCatalog).to receive(:endpoint_metadata).with('openai/gpt-5.6-luna').and_return(
        { 'endpoints' => [{ 'provider_name' => 'OpenAI', 'zdr' => true }] }
      )

      expect(described_class.fast_zdr_chat_model(feature: :label_suggestion, account: account)).to eq('openai/gpt-5.6-luna')
    end

    it 'ignores a pinned flagship slot when respect_explicit_slot is false and avoids falling back to it without ZDR' do
      upsert_installation_config('CAPTAIN_OPENROUTER_API_KEY', 'sk-or-test-key')
      upsert_installation_config('CAPTAIN_COUNCIL_EDITOR_MODEL', 'anthropic/claude-opus-4.6')
      allow(Llm::OpenRouterEndpointCatalog).to receive(:endpoint_metadata).and_call_original
      allow(Llm::OpenRouterEndpointCatalog).to receive(:endpoint_metadata).with('anthropic/claude-opus-4.6').and_return(
        { 'endpoints' => [{ 'provider_name' => 'Anthropic', 'zdr' => true, 'supported_parameters' => %w[response_format structured_outputs] }] }
      )
      allow(Llm::OpenRouterEndpointCatalog).to receive(:endpoint_metadata).with('google/gemini-2.5-flash-lite').and_return(
        { 'endpoints' => [{ 'provider_name' => 'Google', 'zdr' => true, 'supported_parameters' => %w[response_format structured_outputs] }] }
      )

      expect(described_class.fast_zdr_chat_model(feature: :council_edit, account: account, respect_explicit_slot: false))
        .to eq('google/gemini-2.5-flash-lite')

      allow(Llm::OpenRouterEndpointCatalog).to receive(:endpoint_metadata).with('google/gemini-2.5-flash-lite').and_return(
        { 'endpoints' => [{ 'provider_name' => 'Google', 'zdr' => false }] }
      )

      expect(described_class.fast_zdr_chat_model(feature: :council_edit, account: account, respect_explicit_slot: false))
        .to be_nil
    end

    it 'prefers the first ZDR-verified fast chat candidate when gemini-2.5-flash-lite has no ZDR endpoints' do
      upsert_installation_config('CAPTAIN_OPENROUTER_API_KEY', 'sk-or-test-key')
      upsert_installation_config('CAPTAIN_COUNCIL_EDITOR_MODEL', 'openai/gpt-6-luna')
      allow(Llm::OpenRouterEndpointCatalog).to receive(:endpoint_metadata).and_call_original
      allow(Llm::OpenRouterEndpointCatalog).to receive(:endpoint_metadata).with('anthropic/claude-haiku-5.5').and_return(
        { 'endpoints' => [{ 'provider_name' => 'Google', 'tag' => 'google-vertex/global', 'zdr' => true,
                            'supported_parameters' => %w[response_format structured_outputs] }] }
      )
      allow(Llm::OpenRouterEndpointCatalog).to receive(:endpoint_metadata).with('google/gemini-2.5-flash-lite').and_return(
        { 'endpoints' => [{ 'provider_name' => 'Google AI Studio', 'zdr' => false }] }
      )

      expect(described_class.fast_zdr_chat_model(feature: :council_edit, account: account, respect_explicit_slot: false))
        .to eq('anthropic/claude-haiku-5.5')
    end
  end

  describe '.routine_thinking_options' do
    it 'returns effort none when prefer_none is true and model supports disabling reasoning' do
      expect(described_class.routine_thinking_options(model: 'google/gemini-2.5-flash-lite', account: account, prefer_none: true))
        .to eq({ effort: 'none' })
    end

    it 'caps reasoning effort at low for OpenRouter models supporting reasoning_effort without explicit none' do
      expect(described_class.routine_thinking_options(model: 'openai/gpt-6.1-terra', account: account, prefer_none: false))
        .to eq({ effort: 'low' })
      expect(described_class.routine_thinking_options(model: 'google/gemini-3.1-flash-lite', account: account, prefer_none: true))
        .to eq({ effort: 'low' })
    end
  end

  describe '.routine_reasoning_params' do
    it 'translates effort none to enabled false for flag-disabled OpenRouter models while preserving effort low and nil' do
      expect(described_class.routine_reasoning_params(model: 'anthropic/claude-haiku-5.5', account: account, prefer_none: true))
        .to eq({ enabled: false })
      expect(described_class.routine_reasoning_params(model: 'google/gemini-2.5-flash-lite', account: account, prefer_none: true))
        .to eq({ enabled: false })
      expect(described_class.routine_reasoning_params(model: 'google/gemini-3.1-flash-lite', account: account, prefer_none: true))
        .to eq({ effort: 'low' })
      expect(described_class.routine_reasoning_params(model: 'openai/gpt-4o-mini', account: account, prefer_none: true))
        .to be_nil
    end
  end

  describe 'FeatureProfile ZDR compliance' do
    it 'keeps zero non-ZDR models in language_detection decision_fallback_models' do
      fallbacks = Llm::FeatureProfile::FEATURE_DEFINITIONS.fetch('language_detection').fetch(:decision_fallback_models)
      expect(fallbacks & Llm::OpenRouterDecisionClient::NON_ZDR_MODELS).to be_empty
    end
  end
end

# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Llm::OpenRouterRoutingProfile do
  it 'does not invent another model for a configured moderation validator' do
    profile = described_class.for(feature: :moderation, model: 'test/synthetic-moderator')

    expect(profile.fallback_models).to be_empty
  end

  describe '.for' do
    it 'builds a tool-safe low-latency Captain agent routing profile' do
      profile = described_class.for(feature: :captain_agent, model: 'moonshotai/kimi-k2.6')

      expect(profile.feature_key).to eq('captain_agent')
      expect(profile.models).to start_with('moonshotai/kimi-k2.6')
      expect(profile.provider_preferences).to include(
        require_parameters: true,
        allow_fallbacks: true,
        data_collection: 'deny',
        sort: { by: 'latency', partition: 'model' },
        preferred_max_latency: { p90: 3 },
        ignore: %w[openai/fast openai/priority openai/flex]
      )
      expect(profile.to_h).to include(
        models: profile.models,
        provider: profile.provider_preferences
      )
    end

    it 'uses a latency-first profile for Copilot interactive chat' do
      profile = described_class.for(feature: :copilot, model: 'openai/gpt-5.4')

      expect(profile.provider_preferences).to include(
        require_parameters: true,
        allow_fallbacks: true,
        sort: { by: 'latency', partition: 'none' }
      )
      expect(profile.models).to start_with('openai/gpt-5.4')
    end

    it 'keeps provider failover while disabling cross-model fallbacks explicitly' do
      profile = described_class.for(
        feature: :captain_agent,
        model: 'openai/gpt-5.6-luna',
        runtime_preferences: { openrouter_allow_model_fallbacks: false }
      )

      expect(profile.models).to eq(['openai/gpt-5.6-luna'])
      expect(profile.provider_preferences).to include(allow_fallbacks: true)
      expect(profile.model_fallbacks_allowed?).to be(false)
    end

    it 'reads the cross-model fallback preference from the account runtime' do
      account = instance_double(
        Account,
        captain_preferences: { runtime: { openrouter_allow_model_fallbacks: false } }
      )

      profile = described_class.for(feature: :captain_agent, model: 'openai/gpt-5.6-luna', account: account)

      expect(profile.models).to eq(['openai/gpt-5.6-luna'])
    end

    it 'reads the stored fallback preference without resolving every Captain feature default model' do
      account = create(:account, captain_runtime: { 'openrouter_allow_model_fallbacks' => false })

      expect(account).not_to receive(:captain_preferences)

      profile = described_class.for(feature: :captain_agent, model: 'openai/gpt-6-luna', account: account)

      expect(profile.models).to eq(['openai/gpt-6-luna'])
      expect(profile.model_fallbacks_allowed?).to be(false)
    end

    it 'tries faster eligible Luna 6 providers before falling back to Luna 5.6' do
      profile = described_class.for(feature: :captain_agent, model: 'openai/gpt-6-luna')

      expect(profile.models).to eq(%w[openai/gpt-6-luna openai/gpt-5.6-luna])
      expect(profile.provider_preferences).to include(
        allow_fallbacks: true,
        sort: { by: 'latency', partition: 'model' }
      )
      expect(profile.provider_preferences).not_to include(:preferred_max_latency)
    end

    it 'ignores pinned order and price strategy for automatic Luna 6 provider selection' do
      profile = described_class.for(
        feature: :captain_agent,
        model: 'openai/gpt-6-luna',
        runtime_preferences: {
          openrouter_routing_strategy: 'low_cost',
          openrouter_provider_order: %w[azure/eu openai/fast],
          openrouter_preferred_max_latency: { p90: 3 }
        }
      )

      expect(profile.provider_preferences[:sort]).to eq(by: 'latency', partition: 'model')
      expect(profile.provider_preferences).not_to include(:preferred_max_latency, :order)
    end

    it 'excludes OpenAI Fast without pinning Luna 6 to a provider' do
      profile = described_class.for(
        feature: :captain_agent,
        model: 'openai/gpt-6-luna',
        runtime_preferences: {
          openrouter_provider_ignore: ['OtherProvider'],
          openrouter_provider_order: %w[azure/eu openai/fast openai/priority openai]
        }
      )

      expect(profile.provider_preferences[:ignore]).to contain_exactly('OtherProvider', 'openai/fast', 'openai/priority', 'openai/flex')
      expect(profile.provider_preferences).not_to include(:order)
      expect(profile.models).to eq(%w[openai/gpt-6-luna openai/gpt-5.6-luna])
      expect(described_class.for(feature: :copilot, model: 'openai/gpt-5.4').provider_preferences).not_to include(:ignore)
    end

    it 'keeps Luna 6 without model fallback when the workspace forbids it' do
      profile = described_class.for(
        feature: :captain_agent,
        model: 'openai/gpt-6-luna',
        runtime_preferences: { openrouter_allow_model_fallbacks: false }
      )

      expect(profile.models).to eq(['openai/gpt-6-luna'])
      expect(profile.provider_preferences).to include(allow_fallbacks: true)
    end

    it 'does not allow a global latency sort to move Luna 5.6 ahead of Luna 6' do
      profile = described_class.for(
        feature: :captain_agent,
        model: 'openai/gpt-6-luna',
        runtime_preferences: { openrouter_sort: { by: 'latency', partition: 'none' } }
      )

      expect(profile.provider_preferences[:sort]).to eq(by: 'latency', partition: 'model')
    end

    it 'preserves model priority under the low-latency routing strategy' do
      profile = described_class.for(
        feature: :captain_agent,
        model: 'openai/gpt-6-luna',
        runtime_preferences: { openrouter_routing_strategy: 'low_latency' }
      )

      expect(profile.provider_preferences[:sort]).to eq(by: 'latency', partition: 'model')
    end

    it 'selects providers by latency even when a workspace selects the lower-cost strategy' do
      profile = described_class.for(
        feature: :captain_agent,
        model: 'openai/gpt-6-luna',
        runtime_preferences: { openrouter_routing_strategy: 'low_cost' }
      )

      expect(profile.models).to eq(%w[openai/gpt-6-luna openai/gpt-5.6-luna])
      expect(profile.provider_preferences[:sort]).to eq(by: 'latency', partition: 'model')
    end

    it 'uses cost/speed routing for background editor and label features' do
      editor_profile = described_class.for(feature: :editor, model: 'openai/gpt-5.4-mini')
      label_profile = described_class.for(feature: :label_suggestion, model: 'openai/gpt-5.4-mini')

      expect(editor_profile.provider_preferences).to include(sort: { by: 'price', partition: 'none' })
      expect(label_profile.provider_preferences).to include(sort: { by: 'price', partition: 'none' })
      expect(editor_profile.provider_preferences[:require_parameters]).to be(false)
    end

    it 'tries Luna 5.6 before the cheaper fallbacks when another chat feature runs on Luna 6' do
      %i[copilot editor label_suggestion].each do |feature|
        profile = described_class.for(feature: feature, model: 'openai/gpt-6-luna')

        expect(profile.models.first(2)).to eq(%w[openai/gpt-6-luna openai/gpt-5.6-luna])
        expect(profile.models).to include('openai/gpt-5.4-mini')
      end
      expect(described_class.for(feature: :editor, model: 'openai/gpt-5.4-mini').models).to eq(%w[openai/gpt-5.4-mini openai/gpt-4.1-mini])
    end

    it 'never falls back to another model for embeddings: vectors of two models cannot be compared' do
      profile = described_class.for(feature: :embedding, model: 'google/gemini-embedding-001')

      expect(profile.models).to eq(['google/gemini-embedding-001'])
      expect(profile.fallback_models).to eq([])
      expect(described_class.for(feature: :help_center_search, model: 'google/gemini-embedding-001').models).to eq(['google/gemini-embedding-001'])
    end

    it 'routes an embedding request only to providers that honour every parameter, `dimensions` included' do
      profile = described_class.for(feature: :embedding, model: 'google/gemini-embedding-001')

      expect(profile.provider_preferences[:require_parameters]).to be(true)
      expect(profile.routing_policy[:require_parameters]).to be(true)
      alias_profile = described_class.for(feature: :help_center_search, model: 'google/gemini-embedding-001')
      expect(alias_profile.provider_preferences[:require_parameters]).to be(true)
    end

    it 'never lists more models than OpenRouter accepts in one request' do
      expect(described_class::MAX_MODELS).to eq(3)
      Llm::OpenRouterRoutingProfile::FALLBACK_MODELS.each_key do |feature|
        %w[openai/gpt-6-luna openai/gpt-5.4-mini openai/gpt-5.4].each do |model|
          expect(described_class.for(feature: feature, model: model).models.size).to be <= described_class::MAX_MODELS
        end
      end
      expect(described_class.for(feature: :editor, model: 'openai/gpt-6-luna').models)
        .to eq(%w[openai/gpt-6-luna openai/gpt-5.6-luna openai/gpt-5.4-mini])
      expect(described_class.for(feature: :image_recognition, model: 'openai/gpt-6-luna').models).to eq(%w[openai/gpt-6-luna])
    end

    describe 'customer images' do
      it 'have no fallback model: the reader named by the platform is the only one asked' do
        %w[google/gemini-3.1-flash-lite openai/gpt-6.1-terra openai/gpt-6-luna openai/gpt-5.4-mini].each do |model|
          profile = described_class.for(feature: :image_recognition, model: model)

          expect(profile.models).to eq([model])
          expect(profile.fallback_models).to be_empty
        end
        expect(described_class::FALLBACK_MODELS).not_to have_key('image_recognition')
      end

      it 'go only to the providers of Google for Gemini, of OpenAI or Azure for Terra, and of Perplexity for the router' do
        {
          'google/gemini-3.1-flash-lite' => %w[google-vertex google-ai-studio],
          'openai/gpt-6.1-terra' => %w[openai azure],
          'perplexity/pplx-decider-v1.2' => %w[perplexity]
        }.each do |model, providers|
          feature = model.start_with?('perplexity') ? :image_routing : :image_recognition
          profile = described_class.for(feature: feature, model: model)

          expect(profile.provider_preferences[:only]).to eq(providers)
        end
      end

      it 'keep the providers the platform trusts whatever an account asks for' do
        profile = described_class.for(
          feature: :image_recognition, model: 'google/gemini-3.1-flash-lite',
          runtime_preferences: { 'openrouter_provider_only' => %w[alibaba], 'openrouter_provider_order' => %w[alibaba google-vertex] }
        )

        expect(profile.provider_preferences[:only]).to eq(%w[google-vertex google-ai-studio])
        expect(profile.provider_preferences[:order]).to eq(%w[google-vertex])
      end

      it 'refuse a model of a vendor the platform does not trust with images, and a model id without a vendor' do
        %w[qwen/qwen3-vl-235b moonshotai/kimi-k3 gpt-5-mini].each do |model|
          expect { described_class.for(feature: :image_recognition, model: model) }
            .to raise_error(described_class::UntrustedImageModelError)
        end
        expect(described_class.trusted_image_providers('anthropic/claude-sonnet-5.5')).to be_nil
      end

      it 'keep the privacy preference of the workspace next to the providers' do
        profile = described_class.for(feature: :image_recognition, model: 'openai/gpt-6.1-terra')

        expect(profile.provider_preferences[:data_collection]).to eq('deny')
        expect(profile.provider_preferences[:only]).to eq(%w[openai azure])
      end

      it 'do not change the routing of the other features' do
        expect(described_class.for(feature: :editor, model: 'openai/gpt-5.4-mini').provider_preferences).not_to have_key(:only)
      end
    end

    it 'keeps Luna 6 first for the editor, hints and copilot instead of ranking all listed models together' do
      %i[editor label_suggestion copilot].each do |feature|
        profile = described_class.for(feature: feature, model: 'openai/gpt-6-luna')

        expect(profile.provider_preferences[:sort]).to include(partition: 'model')
      end
    end

    it 'routes the customer notice by latency, Luna 6 first and Luna 5.6 as its only fallback' do
      profile = described_class.for(feature: :customer_notice, model: 'openai/gpt-6-luna')

      expect(profile.models).to eq(%w[openai/gpt-6-luna openai/gpt-5.6-luna])
      expect(profile.provider_preferences).to include(require_parameters: false, sort: { by: 'latency', partition: 'model' })
      expect(described_class.for(feature: :customer_notice, model: 'openai/gpt-5.4-mini').models).to eq(['openai/gpt-5.4-mini'])
    end

    it 'does not fall back from Luna 6 for another chat feature when the workspace forbids model fallbacks' do
      profile = described_class.for(feature: :editor, model: 'openai/gpt-6-luna', runtime_preferences: { openrouter_allow_model_fallbacks: false })

      expect(profile.models).to eq(['openai/gpt-6-luna'])
    end

    it 'marks native endpoint profiles for embeddings, transcription, and rerank' do
      expect(described_class.for(feature: :embedding, model: 'openai/text-embedding-3-small').native_endpoint).to eq('/embeddings')
      expect(described_class.for(feature: :audio_transcription,
                                 model: 'openai/gpt-4o-mini-transcribe').native_endpoint).to eq('/audio/transcriptions')
      expect(described_class.for(feature: :knowledge_rerank, model: 'rerank/model').native_endpoint).to eq('/rerank')
    end

    it 'never adds transcription-endpoint fallback models to audio_transcription' do
      profile = described_class.for(feature: :audio_transcription, model: 'google/gemini-3.8-flash')

      expect(profile.models).to eq(['google/gemini-3.8-flash'])
      expect(profile.fallback_models).to eq([])
    end

    it 'emits explicit sensitive privacy policy for account runtime preferences' do
      account = instance_double(Account, captain_preferences: { runtime: { privacy_profile: 'sensitive' } })

      profile = described_class.for(feature: :captain_agent, model: 'moonshotai/kimi-k2.6', account: account)

      expect(profile.provider_preferences).to include(
        allow_fallbacks: true,
        data_collection: 'deny',
        zdr: true
      )
    end

    it 'fails closed for ZDR-required account runtime preferences' do
      account = instance_double(Account, captain_preferences: { runtime: { privacy_profile: 'zdr_required' } })

      profile = described_class.for(feature: :captain_agent, model: 'moonshotai/kimi-k2.6', account: account)

      expect(profile.provider_preferences).to include(
        allow_fallbacks: false,
        data_collection: 'deny',
        zdr: true
      )
    end

    it 'supports explicit Exacto provider order as a policy-level routing strategy' do
      profile = described_class.for(
        feature: :captain_agent,
        model: 'openai/gpt-5.4',
        runtime_preferences: {
          openrouter_routing_strategy: 'exacto',
          openrouter_provider_order: %w[OpenAI Anthropic]
        }
      )

      expect(profile.provider_preferences).to include(
        order: %w[OpenAI Anthropic],
        allow_fallbacks: false,
        require_parameters: true
      )
    end

    it 'supports Auto Exacto provider order with fallback routing enabled' do
      profile = described_class.for(
        feature: :copilot,
        model: 'openai/gpt-5.4',
        runtime_preferences: {
          openrouter_routing_strategy: 'auto_exacto',
          openrouter_provider_order: %w[OpenAI Anthropic]
        }
      )

      expect(profile.provider_preferences).to include(
        order: %w[OpenAI Anthropic],
        allow_fallbacks: true,
        require_parameters: true
      )
      expect(profile.provider_preferences).not_to include(:sort)
    end

    it 'exposes Exacto routing policy metadata for admin/debug previews' do
      profile = described_class.for(
        feature: :captain_agent,
        model: 'openai/gpt-5.4',
        runtime_preferences: {
          openrouter_routing_strategy: 'auto-exacto',
          openrouter_provider_order: %w[OpenAI Anthropic]
        }
      )

      expect(profile.routing_policy).to include(
        strategy: 'auto_exacto',
        provider_order: %w[OpenAI Anthropic],
        allow_fallbacks: true,
        require_parameters: true
      )
      expect(profile.routing_policy).not_to include(:sort)
      expect(profile.to_h).to include(routing_policy: profile.routing_policy)
    end

    it 'ignores Exacto strategies without a non-empty provider order' do
      exacto_profile = described_class.for(
        feature: :captain_agent,
        model: 'openai/gpt-5.4',
        runtime_preferences: {
          openrouter_routing_strategy: 'exacto',
          openrouter_provider_order: []
        }
      )
      auto_exacto_profile = described_class.for(
        feature: :copilot,
        model: 'openai/gpt-5.4',
        runtime_preferences: {
          openrouter_routing_strategy: 'auto-exacto',
          openrouter_provider_order: ['', ' ']
        }
      )

      expect(exacto_profile.provider_preferences).not_to include(:order)
      expect(exacto_profile.provider_preferences).to include(allow_fallbacks: true)
      expect(exacto_profile.provider_preferences).to include(sort: { by: 'latency', partition: 'model' })
      expect(auto_exacto_profile.provider_preferences).not_to include(:order)
      expect(auto_exacto_profile.provider_preferences).to include(sort: { by: 'latency', partition: 'none' })
    end
  end

  describe 'DeepSeek V4.1 Flash 1017 curated routing' do
    it 'routes captain_agent through pearl-research/fp4, cohere/fp8, sail-research/fp4 without mixing Luna into the same HTTP request' do
      profile = described_class.for(feature: :captain_agent, model: 'deepseek/deepseek-v4.1-flash-1017')

      expect(profile.models).to eq(%w[deepseek/deepseek-v4.1-flash-1017])
      expect(profile.provider_preferences).to include(
        order: %w[pearl-research/fp4 cohere/fp8 sail-research/fp4],
        only: %w[pearl-research/fp4 cohere/fp8 sail-research/fp4],
        allow_fallbacks: true,
        require_parameters: true
      )
      expect(profile.provider_preferences).not_to have_key(:sort)
      expect(profile.provider_preferences).not_to have_key(:preferred_max_latency)
    end

    it 'intersects operator provider_only, provider_order, and preserves allow_fallbacks: false' do
      profile = described_class.for(
        feature: :captain_agent,
        model: 'deepseek/deepseek-v4.1-flash-1017',
        runtime_preferences: {
          'openrouter_provider_only' => %w[cohere/fp8],
          'openrouter_provider_order' => %w[cohere/fp8 openai],
          'openrouter_allow_fallbacks' => false
        }
      )

      expect(profile.provider_preferences[:only]).to eq(%w[cohere/fp8])
      expect(profile.provider_preferences[:order]).to eq(%w[cohere/fp8])
      expect(profile.provider_preferences[:allow_fallbacks]).to be(false)
    end

    it 'allows overriding DeepSeek provider order within canonical endpoints via runtime preferences' do
      profile = described_class.for(
        feature: :captain_agent,
        model: 'deepseek/deepseek-v4.1-flash-1017',
        runtime_preferences: { 'openrouter_provider_order' => %w[cohere/fp8 pearl-research/fp4] }
      )

      expect(profile.provider_preferences[:order]).to eq(%w[cohere/fp8 pearl-research/fp4])
      expect(profile.provider_preferences[:only]).to eq(%w[pearl-research/fp4 cohere/fp8 sail-research/fp4])
    end

    it 'applies single-model curated routing across copilot and :nitro variants (H1)' do
      copilot_profile = described_class.for(feature: :copilot, model: 'deepseek/deepseek-v4.1-flash-1017')
      nitro_profile = described_class.for(feature: :captain_agent, model: 'deepseek/deepseek-v4.1-flash-1017:nitro')

      expect(copilot_profile.models).to eq(%w[deepseek/deepseek-v4.1-flash-1017])
      expect(copilot_profile.provider_preferences[:only]).to eq(%w[pearl-research/fp4 cohere/fp8 sail-research/fp4])
      expect(nitro_profile.models).to eq(%w[deepseek/deepseek-v4.1-flash-1017:nitro])
      expect(nitro_profile.provider_preferences[:only]).to eq(%w[pearl-research/fp4 cohere/fp8 sail-research/fp4])
    end

    it 'raises IncompatibleProviderConstraintError when operator provider_only has empty intersection with DeepSeek endpoints (H5)' do
      expect do
        described_class.for(
          feature: :captain_agent,
          model: 'deepseek/deepseek-v4.1-flash-1017',
          runtime_preferences: { 'openrouter_provider_only' => %w[openai] }
        )
      end.to raise_error(described_class::IncompatibleProviderConstraintError)
    end

    it 'preserves explicit allow_fallbacks: false under auto_exacto strategy (H5)' do
      profile = described_class.for(
        feature: :captain_agent,
        model: 'deepseek/deepseek-v4.1-flash-1017',
        runtime_preferences: {
          'openrouter_routing_strategy' => 'auto_exacto',
          'openrouter_provider_order' => %w[cohere/fp8],
          'openrouter_allow_fallbacks' => false
        }
      )

      expect(profile.provider_preferences[:allow_fallbacks]).to be(false)
    end

    it 'uses consistent openrouter_provider_only precedence over provider_only and checks model compatibility (H5)' do
      prefs = { 'openrouter_provider_only' => %w[openai], 'provider_only' => %w[cohere/fp8] }

      expect(described_class.explicit_provider_only(runtime_preferences: prefs)).to eq(%w[openai])
      expect do
        described_class.for(feature: :captain_agent, model: 'deepseek/deepseek-v4.1-flash-1017', runtime_preferences: prefs)
      end.to raise_error(described_class::IncompatibleProviderConstraintError)

      expect(described_class.provider_only_compatible_with_model?('google/gemini-3.8-flash', %w[cohere/fp8])).to be(false)
      expect(described_class.provider_only_compatible_with_model?('google/gemini-3.8-flash', %w[openai])).to be(false)
      expect(described_class.provider_only_compatible_with_model?('openai/gpt-6-luna', %w[openai])).to be(false)
      expect(described_class.provider_only_compatible_with_model?('google/gemini-3.8-flash', %w[google-vertex])).to be(true)
    end
  end
end

# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Llm::RuntimePolicy do
  let(:account) { create(:account) }

  describe '.thinking_options' do
    before do
      allow(Llm::Models).to receive(:reasoning_efforts_for).with('gpt-5.1', account: account).and_return(%w[none low medium high])
      allow(Llm::Models).to receive(:reasoning_efforts_for).with('claude-sonnet-4.5', account: account).and_return(%w[low medium high])
    end

    it 'uses the platform conversation default' do
      expect(
        described_class.thinking_options(feature: :assistant, account: account, model: 'gpt-5.1')
      ).to eq(effort: 'low')
    end

    it 'returns effort for supported models' do
      account.update!(captain_runtime: { 'assistant_thinking_effort' => 'none' })
      InstallationConfig.create!(name: 'CAPTAIN_AI_AGENT_THINKING_EFFORT', value: 'high')

      expect(
        described_class.thinking_options(feature: :assistant, account: account, model: 'gpt-5.1')
      ).to eq(effort: 'high')
    end

    it 'sends only the confirmed effort without inventing a provider token budget' do
      account.update!(captain_runtime: { 'assistant_thinking_effort' => 'high' })
      InstallationConfig.create!(name: 'CAPTAIN_AI_AGENT_THINKING_EFFORT', value: 'medium')

      expect(
        described_class.thinking_options(feature: :assistant, account: account, model: 'claude-sonnet-4.5')
      ).to eq(effort: 'medium')
    end

    it 'explicitly disables provider reasoning only for a supported transient override' do
      allow(Llm::Models).to receive(:supports_thinking?).with('vendor/model', account: account).and_return(true)
      allow(Llm::Models).to receive(:reasoning_efforts_for).with('vendor/model', account: account).and_return(%w[none low high])
      allow(Llm::Models).to receive(:provider_for).with('vendor/model', account: account).and_return('openrouter')
      preferences = { 'assistant_thinking_effort' => 'high' }

      expect(described_class.thinking_options(
               feature: :assistant, account: account, model: 'vendor/model', preferences: preferences, effort_override: 'none'
             )).to eq(effort: 'none')
      expect(preferences).to eq('assistant_thinking_effort' => 'high')
    end

    it 'rejects an explicit override the current model no longer supports' do
      allow(Llm::Models).to receive(:reasoning_efforts_for).with('vendor/model', account: account).and_return(%w[low high])

      expect do
        described_class.thinking_options(feature: :assistant, account: account, model: 'vendor/model', effort_override: 'none')
      end.to raise_error(ArgumentError, /does not support/)
    end

    it 'ignores account off for optional reasoning and follows the platform default' do
      config = { 'provider' => 'openrouter', 'supported_parameters' => ['reasoning'],
                 'reasoning' => { 'supported_efforts' => %w[low medium high], 'mandatory' => false, 'default_effort' => 'medium' } }
      allow(Llm::Models).to receive(:model_config).with('vendor/optional', account: account).and_return(config)
      allow(Llm::Models).to receive(:reasoning_efforts_for).with('vendor/optional', account: account).and_return(%w[none low medium high])

      expect(described_class.thinking_options(
               feature: :assistant, account: account, model: 'vendor/optional', preferences: { 'assistant_thinking_effort' => 'none' }
             )).to eq(effort: 'low')
    end
  end

  describe 'reasoning scope' do
    let(:optional_reasoning) do
      { 'provider' => 'openrouter', 'supported_parameters' => ['reasoning'],
        'reasoning' => { 'supported_efforts' => %w[low medium high], 'mandatory' => false } }
    end
    let(:native_none_reasoning) do
      { 'provider' => 'openrouter', 'supported_parameters' => ['reasoning'],
        'reasoning' => { 'supported_efforts' => %w[none low medium high], 'mandatory' => false } }
    end
    let(:mandatory_reasoning) do
      { 'provider' => 'openrouter', 'supported_parameters' => ['reasoning'],
        'reasoning' => { 'supported_efforts' => %w[low medium high], 'mandatory' => true } }
    end

    def use_model_config(name, config)
      allow(Llm::Models).to receive(:model_config).with(name, account: account).and_return(config)
    end

    describe '.no_thinking_options' do
      it 'says "none" when the model can be told not to reason' do
        use_model_config('vendor/optional', optional_reasoning)
        use_model_config('vendor/native-none', native_none_reasoning)

        expect(described_class.no_thinking_options(model: 'vendor/optional', account: account)).to eq(effort: 'none')
        expect(described_class.no_thinking_options(model: 'vendor/native-none', account: account)).to eq(effort: 'none')
      end

      it 'sends nothing for a model that must reason, cannot reason or is unknown' do
        use_model_config('vendor/mandatory', mandatory_reasoning)
        use_model_config('vendor/plain', 'provider' => 'openrouter', 'supported_parameters' => ['temperature'])

        expect(described_class.no_thinking_options(model: 'vendor/mandatory', account: account)).to be_nil
        expect(described_class.no_thinking_options(model: 'vendor/plain', account: account)).to be_nil
        expect(described_class.no_thinking_options(model: '', account: account)).to be_nil
      end
    end

    describe '.no_reasoning_params' do
      it 'switches reasoning off with the enabled flag for a model whose efforts have no "none"' do
        use_model_config('vendor/optional', optional_reasoning)

        expect(described_class.no_reasoning_params(model: 'vendor/optional', account: account)).to eq(enabled: false)
      end

      it 'uses the "none" effort for a model that supports it natively' do
        use_model_config('vendor/native-none', native_none_reasoning)

        expect(described_class.no_reasoning_params(model: 'vendor/native-none', account: account)).to eq(effort: 'none')
      end

      it 'sends nothing when reasoning cannot be switched off' do
        use_model_config('vendor/mandatory', mandatory_reasoning)

        expect(described_class.no_reasoning_params(model: 'vendor/mandatory', account: account)).to be_nil
      end
    end

    describe '.conversation_thinking_options' do
      before { use_model_config('vendor/optional', optional_reasoning) }

      it 'is low when the workspace stored no effort' do
        expect(described_class.conversation_thinking_options(model: 'vendor/optional', account: account)).to eq(effort: 'low')
        expect(
          described_class.conversation_thinking_options(
            model: 'vendor/optional', account: account, preferences: account.captain_runtime_preferences.to_h
          )
        ).to eq(effort: 'low')
      end

      it 'ignores the effort the workspace stored' do
        account.update!(captain_runtime: { 'assistant_thinking_effort' => 'high' })

        expect(described_class.conversation_thinking_options(model: 'vendor/optional', account: account)).to eq(effort: 'low')
      end

      it 'ignores an effort injected through runtime preferences' do
        expect(
          described_class.conversation_thinking_options(
            model: 'vendor/optional', account: account, preferences: { 'assistant_thinking_effort' => 'medium' }
          )
        ).to eq(effort: 'low')
      end

      it 'sends nothing to a model that cannot reason' do
        use_model_config('vendor/plain', 'provider' => 'openrouter', 'supported_parameters' => ['temperature'])

        expect(described_class.conversation_thinking_options(model: 'vendor/plain', account: account)).to be_nil
      end

      it 'defaults to none for DeepSeek V4.1 Flash 1017, honors ENV/InstallationConfig, and falls back to none on unsupported medium' do
        ds_model = 'deepseek/deepseek-v4.1-flash-1017'
        use_model_config(ds_model, optional_reasoning.merge('reasoning' => { 'mandatory' => false, 'supported_efforts' => %w[max high low none] }))

        expect(described_class.conversation_thinking_options(model: ds_model, account: account)).to eq(effort: 'none')

        previous_env = ENV.fetch('CAPTAIN_AI_AGENT_THINKING_EFFORT', nil)
        ENV['CAPTAIN_AI_AGENT_THINKING_EFFORT'] = 'high'
        expect(described_class.conversation_thinking_options(model: ds_model, account: account)).to eq(effort: 'high')

        ENV['CAPTAIN_AI_AGENT_THINKING_EFFORT'] = 'medium'
        expect(described_class.conversation_thinking_options(model: ds_model, account: account)).to eq(effort: 'none')

        InstallationConfig.create!(name: 'CAPTAIN_AI_AGENT_THINKING_EFFORT', value: 'low')
        expect(described_class.conversation_thinking_options(model: ds_model, account: account)).to eq(effort: 'low')
      ensure
        previous_env.nil? ? ENV.delete('CAPTAIN_AI_AGENT_THINKING_EFFORT') : ENV['CAPTAIN_AI_AGENT_THINKING_EFFORT'] = previous_env
      end
    end
  end

  it 'uses separate platform function slots, including effective account getters and old saved overrides' do
    InstallationConfig.create!(name: 'CAPTAIN_AI_AGENT_THINKING_EFFORT', value: 'medium')
    InstallationConfig.create!(name: 'CAPTAIN_AI_ASSISTANT_THINKING_EFFORT', value: 'high')
    account.update!(captain_runtime: { 'assistant_thinking_effort' => 'high', 'copilot_thinking_effort' => 'low' })
    allow(Llm::Models).to receive(:reasoning_efforts_for).with('test/model', account: account).and_return(%w[low medium high])

    expect(account.captain_assistant_thinking_effort).to eq('medium')
    expect(account.captain_copilot_thinking_effort).to eq('high')
    expect(account.captain_runtime_preferences).to include('assistant_thinking_effort' => 'medium', 'copilot_thinking_effort' => 'high')
    expect(described_class.thinking_options(feature: :assistant, model: 'test/model', account: account)).to eq(effort: 'medium')
    expect(described_class.thinking_options(feature: :copilot, model: 'test/model', account: account)).to eq(effort: 'high')
    expect(account.reload.captain_runtime).to include('assistant_thinking_effort' => 'high', 'copilot_thinking_effort' => 'low')
  end

  describe '.moderation_enabled?' do
    it 'defaults runtime assistant and copilot moderation to disabled' do
      expect(described_class.moderation_enabled?(feature: :assistant, account: account)).to be false
      expect(described_class.moderation_enabled?(feature: :copilot, account: account)).to be false
    end

    it 'reads moderation flags from runtime preferences' do
      account.update!(captain_runtime: { 'assistant_moderation' => true, 'copilot_moderation' => true })

      expect(described_class.moderation_enabled?(feature: :copilot, account: account)).to be true
      expect(described_class.moderation_enabled?(feature: :assistant, account: account)).to be true
    end

    it 'defaults non-runtime features to disabled until a service opts in explicitly' do
      expect(described_class.moderation_enabled?(feature: :editor, account: account)).to be false
    end

    it 'supports explicit moderation overrides for non-runtime features' do
      expect(
        described_class.moderation_enabled?(feature: :editor, preferences: { 'editor_moderation' => true })
      ).to be true
    end
  end

  describe '.moderation_failure_mode' do
    it 'defaults to fail_open' do
      expect(described_class.moderation_failure_mode(feature: :assistant, account: account)).to eq('fail_open')
      expect(described_class.fail_closed_moderation?(feature: :assistant, account: account)).to be(false)
    end

    it 'reads the global moderation failure mode from runtime preferences' do
      account.update!(captain_runtime: { 'moderation_failure_mode' => 'fail_closed' })

      expect(described_class.moderation_failure_mode(feature: :assistant, account: account)).to eq('fail_closed')
      expect(described_class.fail_closed_moderation?(feature: :assistant, account: account)).to be(true)
    end
  end

  describe '.safety_blocklist' do
    it 'merges global and feature-specific safety blocklists' do
      account.update!(
        captain_runtime: {
          'safety_blocklist' => ['global ban'],
          'assistant_safety_blocklist' => ['assistant ban'],
          'copilot_safety_blocklist' => ['copilot ban']
        }
      )

      expect(described_class.safety_blocklist(feature: :assistant, account: account)).to contain_exactly(
        'global ban',
        'assistant ban'
      )
      expect(described_class.safety_blocklist(feature: :copilot, account: account)).to contain_exactly(
        'global ban',
        'copilot ban'
      )
    end
  end

  describe '.guardrail_action' do
    it 'defaults prompt injection and sensitive-info guardrails to block' do
      expect(described_class.guardrail_action(guardrail: :prompt_injection, feature: :assistant, account: account)).to eq('block')
      expect(described_class.guardrail_action(guardrail: :sensitive_info, feature: :copilot, account: account)).to eq('block')
    end

    it 'normalizes feature-specific guardrail action preferences' do
      account.update!(
        captain_runtime: {
          'assistant_prompt_injection_guardrail' => 'flag',
          'assistant_sensitive_info_guardrail' => false
        }
      )

      expect(described_class.guardrail_action(guardrail: :prompt_injection, feature: :assistant, account: account)).to eq('flag')
      expect(described_class.guardrail_action(guardrail: :sensitive_info, feature: :assistant, account: account)).to eq('disabled')
    end

    it 'normalizes legacy monitor aliases from runtime preferences' do
      preferences = { 'assistant_prompt_injection_guardrail' => 'monitor' }

      expect(described_class.guardrail_action(guardrail: :prompt_injection, feature: :assistant, preferences: preferences)).to eq('flag')
    end
  end

  describe '.release_gate_config' do
    it 'returns normalized release gate configuration from runtime preferences' do
      preferences = {
        'release_gate' => {
          'enabled' => false,
          'min_request_count' => '25',
          'max_error_rate' => '0.1',
          'max_schema_invalid_rate' => 0.03,
          'max_avg_duration_ms' => '12000'
        }
      }

      expect(described_class.release_gate_config(preferences: preferences)).to include(
        enabled: false,
        min_request_count: 25,
        max_error_rate: 0.1,
        max_schema_invalid_rate: 0.03,
        max_avg_duration_ms: 12_000
      )
    end
  end

  describe '.trace_input_capture?' do
    it 'disables trace capture for sensitive privacy profiles even outside production' do
      expect(
        described_class.trace_input_capture?(preferences: { 'privacy_profile' => 'sensitive', 'trace_input_capture' => true })
      ).to be(false)
      expect(
        described_class.trace_output_capture?(preferences: { 'privacy_profile' => 'zdr_required', 'trace_output_capture' => true })
      ).to be(false)
    end

    it 'keeps account privacy profile when partial trace preferences are supplied' do
      account.update!(captain_runtime: { 'privacy_profile' => 'sensitive' })

      expect(
        described_class.trace_input_capture?(account: account, preferences: { 'trace_input_capture' => true })
      ).to be(false)
    end
  end

  describe '.agent_high_risk_tool_allowed?' do
    it 'allows only explicitly listed high-risk tool ids by default' do
      account.update!(
        captain_runtime: {
          'agent_high_risk_tool_ids' => ['create_deal']
        }
      )

      expect(described_class.agent_high_risk_tool_allowed?('create_deal', account: account)).to be(true)
      expect(described_class.agent_high_risk_tool_allowed?('cancel_appointment', account: account)).to be(false)
    end

    it 'allows all high-risk tools when the global autonomous mode is enabled' do
      account.update!(captain_runtime: { 'agent_high_risk_tools' => 'enabled' })

      expect(described_class.agent_high_risk_tool_allowed?('cancel_appointment', account: account)).to be(true)
    end
  end

  describe '.web_access_enabled?' do
    it 'defaults web access to disabled' do
      expect(described_class.web_access_enabled?(:search, account: account)).to be(false)
      expect(described_class.web_access_enabled?(:scrape, account: account)).to be(false)
      expect(described_class.web_access_enabled?(:document_parse, account: account)).to be(false)
    end

    it 'reads web access toggles and clamps runtime limits' do
      preferences = {
        'web_search_enabled' => true,
        'web_scrape_enabled' => true,
        'web_document_parse_enabled' => true,
        'web_search_max_results' => 99,
        'web_scrape_max_chars' => 99_999,
        'web_document_parse_max_chars' => 99_999,
        'web_allowed_domains' => ['https://Example.com/docs'],
        'web_blocked_domains' => ['bad.example.com']
      }

      expect(described_class.web_access_enabled?(:search, preferences: preferences)).to be(true)
      expect(described_class.web_access_enabled?(:scrape, preferences: preferences)).to be(true)
      expect(described_class.web_access_enabled?(:document_parse, preferences: preferences)).to be(true)
      expect(described_class.web_search_limit(preferences: preferences)).to eq(10)
      expect(described_class.web_scrape_max_chars(preferences: preferences)).to eq(24_000)
      expect(described_class.web_document_parse_max_chars(preferences: preferences)).to eq(48_000)
      expect(described_class.web_allowed_domains(preferences: preferences)).to eq(['example.com'])
      expect(described_class.web_blocked_domains(preferences: preferences)).to eq(['bad.example.com'])
    end

    it 'reads account runtime preferences without resolving the full Captain model catalog' do
      account.update!(captain_runtime: { 'web_search_enabled' => true })

      expect(account).not_to receive(:captain_preferences)

      expect(described_class.web_access_enabled?(:search, account: account)).to be(true)
    end

    it 'uses the admin upload size and caps document parsing at the provider limit' do
      InstallationConfig.where(name: 'MAXIMUM_FILE_UPLOAD_SIZE').delete_all
      GlobalConfig.clear_cache

      InstallationConfig.create!(name: 'MAXIMUM_FILE_UPLOAD_SIZE', value: 12, locked: false)
      GlobalConfig.clear_cache

      expect(described_class.web_document_parse_max_file_bytes).to eq(12.megabytes)

      InstallationConfig.find_by!(name: 'MAXIMUM_FILE_UPLOAD_SIZE').update!(value: 100)
      GlobalConfig.clear_cache

      expect(described_class.web_document_parse_max_file_bytes).to eq(
        described_class::WEB_DOCUMENT_PARSE_PROVIDER_MAX_FILE_BYTES
      )
    ensure
      InstallationConfig.where(name: 'MAXIMUM_FILE_UPLOAD_SIZE').delete_all
      GlobalConfig.clear_cache
    end
  end
end

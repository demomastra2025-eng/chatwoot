# frozen_string_literal: true

require 'rails_helper'

RSpec.describe InstallationConfig do
  describe 'secret value encryption' do
    before do
      allow(Chatwoot).to receive(:encryption_configured?).and_return(true)
      allow(ActiveRecord::Encryption.config).to receive(:primary_key).and_return('0123456789abcdef0123456789abcdef')
    end

    it 'keeps writes plaintext unless ENCRYPT_INSTALLATION_CONFIG_SECRETS is strictly true' do
      cfg = described_class.create!(name: 'CAPTAIN_OPENROUTER_API_KEY', value: 'sk-or-rolling-plain')
      expect(cfg.reload.encrypted_secret_stored?).to be(false)
      expect(cfg.encrypt_secret_in_place!).to be(false)

      ClimateControl.modify(ENCRYPT_INSTALLATION_CONFIG_SECRETS: 'typo') do
        expect(cfg.encrypt_secret_in_place!).to be(false)
      end
    end

    it 'upgrades plaintext secrets in place when ENCRYPT_INSTALLATION_CONFIG_SECRETS is true' do
      cfg = described_class.create!(name: 'CAPTAIN_OPENROUTER_API_KEY', value: 'sk-or-rolling-plain')

      ClimateControl.modify(ENCRYPT_INSTALLATION_CONFIG_SECRETS: 'true') do
        expect(cfg.encrypt_secret_in_place!).to be(true)
        expect(cfg.reload.encrypted_secret_stored?).to be(true)
        expect(cfg.value).to eq('sk-or-rolling-plain')
      end
    end

    it 'encrypts secret config values at rest when ENCRYPT_INSTALLATION_CONFIG_SECRETS=true' do
      ClimateControl.modify(ENCRYPT_INSTALLATION_CONFIG_SECRETS: 'true') do
        cfg = described_class.create!(name: 'CAPTAIN_OPENROUTER_API_KEY', value: 'sk-or-test-secret-value')
        raw = cfg.reload.serialized_value[:value]

        expect(raw).to start_with(described_class::SECRET_ENCRYPTED_PREFIX)
        expect(raw).not_to include('sk-or-test-secret-value')
        expect(cfg.value).to eq('sk-or-test-secret-value')
      end
    end

    it 'encrypts even when value is assigned before name' do
      ClimateControl.modify(ENCRYPT_INSTALLATION_CONFIG_SECRETS: 'true') do
        cfg = described_class.new(value: '{"private_key":"secret"}', name: 'CAPTAIN_ONELINK_DECIDER_SA_JSON')
        cfg.save!

        expect(cfg.reload.encrypted_secret_stored?).to be(true)
        expect(cfg.value).to eq('{"private_key":"secret"}')
      end
    end

    it 'leaves non-secret installation configs unencrypted' do
      ClimateControl.modify(ENCRYPT_INSTALLATION_CONFIG_SECRETS: 'true') do
        cfg = described_class.create!(name: 'BRAND_NAME', value: 'OneLink')
        expect(cfg.reload.serialized_value[:value]).to eq('OneLink')
      end
    end
  end

  describe Llm::OpenRouterDecisionClient do
    it 'marks non-ZDR decision models accurately and keeps verified ZDR models allowed' do
      expect(described_class.zdr_supported_model?('inception/mercury-decide')).to be(false)
      expect(described_class.zdr_supported_model?('respan/span-02')).to be(false)
      expect(described_class.zdr_supported_model?('microsoft/microsoft-decision-1-20261009')).to be(false)
      expect(described_class.zdr_supported_model?('openai/gpt-6-luna-decisions')).to be(false)
      expect(described_class.zdr_supported_model?('perplexity/pplx-decider-v1.2')).to be(true)
      expect(described_class.zdr_supported_model?('perplexity/pplx-decider-flash-v1.2')).to be(true)
    end
  end
end

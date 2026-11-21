# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Llm::OnelinkSelfHostedDecider do
  let(:account) { create(:account) }
  let(:openrouter_endpoint) { 'https://openrouter.example/api/alpha/decisions' }
  let(:cloudrun_endpoint) { 'https://orca-v13-live-7d-cr-synth.a.run.app/alpha/decisions' }
  let(:token_endpoint) { 'https://oauth2.googleapis.com/token' }
  let(:rsa_key) { OpenSSL::PKey::RSA.new(2048) }
  let(:sa_json) do
    {
      type: 'service_account',
      client_email: 'onelink-decider-caller@belmont-504419.iam.gserviceaccount.com',
      private_key: rsa_key.to_pem,
      token_uri: token_endpoint
    }.to_json
  end
  let(:state) { { clinic: 'Intermedical', messages: ['Сәлеметсіз бе, ертең УЗИ бар ма?'] } }
  let(:questions) do
    {
      'route_mode' => { instructions: 'Pick routing mode.', criteria: { 'route_agent' => 'Agent', 'human_handoff' => 'Human' } },
      'include_agent_7' => { instructions: 'Include agent 7?', criteria: { 'yes' => 'Yes', 'no' => 'No' } }
    }
  end
  let(:answers_payload) do
    {
      route_mode: { choice: 'route_agent', confidence: 0.96, probabilities: { route_agent: 0.96, human_handoff: 0.04 } },
      include_agent_7: { choice: 'yes', confidence: 0.94, probabilities: { yes: 0.94, no: 0.06 } }
    }
  end

  def upsert_config(name, value)
    rec = InstallationConfig.find_or_initialize_by(name: name)
    rec.value = value
    rec.save!
  end

  before do
    described_class.instance_variable_set(:@cached_token, nil)
    upsert_config('CAPTAIN_OPENROUTER_API_KEY', 'synthetic-openrouter-key')
    upsert_config('CAPTAIN_ONELINK_DECIDER_URL', cloudrun_endpoint)
    upsert_config('CAPTAIN_ONELINK_DECIDER_SA_JSON', sa_json)
    InstallationConfig.where(name: 'CAPTAIN_ONELINK_DECIDER_API_KEY').delete_all
    upsert_config('CAPTAIN_AGENT_ROUTING_MODELS', %w[onelink/flash-v1.3 perplexity/pplx-decider-v1.2 liquid/d1])
    upsert_config('CAPTAIN_REPLY_CLAIM_CHECK_MODELS', %w[onelink/flash-v1.3 perplexity/pplx-decider-v1.2 liquid/d1])
    upsert_config('CAPTAIN_LANGUAGE_DETECTION_MODEL', 'onelink/flash-v1.3')
    upsert_config('CAPTAIN_CUSTOM_GUARDRAIL_MODEL', 'onelink/flash-v1.3')
    upsert_config('CAPTAIN_OUTCOME_CLASSIFIER_MODEL', 'onelink/flash-v1.3')
    allow(Llm::Config).to receive(:api_base).and_return('https://openrouter.example/api/v1')
    allow(Llm::OpenRouterModelCatalog).to receive(:model_configs).and_return({})
    allow(Llm::OpenRouterEndpointCatalog).to receive(:endpoint_metadata).and_return({})
  end

  def decision_response(model, provider_name = 'onelink-selfhosted')
    {
      id: 'dec-synth-1',
      model: model,
      provider: provider_name,
      answers: answers_payload,
      usage: { input_tokens: 0, output_tokens: 0, total_tokens: 0, cost: 0.0 }
    }.to_json
  end

  def run_contour(feature)
    if %i[agent_routing reply_claim_check].include?(feature)
      Llm::DecisionChain.decide(feature: feature, account: account, question: { state: state, questions: questions })
    else
      Llm::Runtime.decide(feature: feature, account: account, input: state, options: { decision_questions: questions })
    end
  end

  %i[agent_routing reply_claim_check language_detection custom_guardrail call_quality].each do |feature|
    it "serves #{feature} from self-hosted onelink/flash-v1.3 via cached OIDC id_token and records telemetry" do
      tok_stub = stub_request(:post, token_endpoint).to_return(status: 200, body: { id_token: 'eyJ.synth.oidc' }.to_json)
      cr_stub = stub_request(:post, cloudrun_endpoint)
                .with(headers: { 'Authorization' => 'Bearer eyJ.synth.oidc' }) do |req|
                  body = JSON.parse(req.body)
                  expect(body['model']).to eq('onelink/flash-v1.3')
                  expect(body).not_to have_key('provider')
                  true
                end
                .to_return(status: 200, body: decision_response('onelink/flash-v1.3'))

      res1 = run_contour(feature)
      res2 = run_contour(feature)

      expect([res1.model, res2.model]).to eq(%w[onelink/flash-v1.3 onelink/flash-v1.3])
      expect(tok_stub).to have_been_requested.once
      expect(cr_stub).to have_been_requested.twice
      expect(a_request(:post, openrouter_endpoint)).not_to have_been_made

      ev = LlmEvent.where(account_id: account.id, event_name: 'llm.decision.complete').order(:id).last
      expect(ev.payload).to include('requested_model' => 'onelink/flash-v1.3', 'decision_chain_position' => 1)
    end

    it "falls back automatically to perplexity/pplx-decider-v1.2 when self-hosted endpoint fails for #{feature}" do
      stub_request(:post, token_endpoint).to_return(status: 200, body: { id_token: 'eyJ.synth.oidc' }.to_json)
      stub_request(:post, cloudrun_endpoint).to_return(status: 503, body: 'GPU maintenance')
      or_stub = stub_request(:post, openrouter_endpoint).to_return do |req|
        body = JSON.parse(req.body)
        expect(body['model']).to eq('perplexity/pplx-decider-v1.2')
        { status: 200, body: decision_response('perplexity/pplx-decider-v1.2-20261101', 'Perplexity') }
      end

      res = run_contour(feature)

      expect(or_stub).to have_been_requested.once
      served = res.respond_to?(:served_model) ? res.served_model : res.model
      expect(served).to include('perplexity/pplx-decider-v1.2')
      events = LlmEvent.where(account_id: account.id, event_name: 'llm.decision.complete').order(:id).last(2)
      expect(events.map { |e| e.payload['requested_model'] }).to eq(%w[onelink/flash-v1.3 perplexity/pplx-decider-v1.2])
    end
  end

  it 'allocates a 5.0s attempt budget to self-hosted agent_routing while keeping 2.0s for OpenRouter fallbacks' do
    attempts = []
    allow(Llm::OpenRouterDecisionClient).to receive(:choose) do |**options|
      attempts << [options[:model], options[:timeout]]
      raise Llm::OpenRouterDecisionClient::Error, 'synthetic timeout' if attempts.size < 2

      Llm::OpenRouterDecisionClient::Result.new(
        choice: 'route_agent', confidence: 0.9, probabilities: {}, answers: {}, model: options[:model]
      )
    end

    res = Llm::DecisionChain.decide(
      feature: :agent_routing, account: account, question: { state: state, questions: questions }, total_timeout: 11.0
    )

    expect(attempts).to eq([['onelink/flash-v1.3', 5.0], ['perplexity/pplx-decider-v1.2', 2.0]])
    expect(res).to have_attributes(model: 'perplexity/pplx-decider-v1.2', position: 2)
  end

  it 'passes mandatory ZDR capability checks for onelink/flash-v1.3' do
    diag = Llm::OpenRouterCapabilityResolver.call(
      model_id: 'onelink/flash-v1.3',
      feature: 'agent_routing',
      runtime_preferences: { privacy_profile: 'zdr_required' }
    )
    expect(diag).to be_allowed
  end
end

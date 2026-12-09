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
    upsert_config('CAPTAIN_AGENT_ROUTING_MODELS', %w[onelink/flash-v1.3 perplexity/pplx-decider-v1.2 typesafe/jev-1.14])
    upsert_config('CAPTAIN_REPLY_CLAIM_CHECK_MODELS', %w[onelink/flash-v1.3 perplexity/pplx-decider-v1.2 typesafe/jev-1.14])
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

  it 'bounds cold OAuth token exchange within the attempt deadline and subtracts auth time from transport timeout' do
    allow(described_class).to receive(:post_form) do
      sleep 0.25
      [200, { id_token: 'eyJ.slow.oidc' }.to_json]
    end
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    expect { described_class.resolve_options(model: 'onelink/flash-v1.3', timeout: 0.05) }
      .to raise_error(Llm::OpenRouterDecisionClient::Error, /unavailable|timeout/)
    expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0).to be < 0.16
    expect(described_class.instance_variable_get(:@token_mutex)).not_to be_locked

    allow(described_class).to receive(:post_form) do
      sleep 0.10
      [200, { id_token: 'eyJ.warm.oidc' }.to_json]
    end
    resolved = described_class.resolve_options(model: 'onelink/flash-v1.3', timeout: 0.50)
    expect(resolved[:api_key]).to eq('eyJ.warm.oidc')
    expect(resolved[:timeout]).to be_between(0.20, 0.42)
  end

  it 'serializes concurrent cold token refreshes safely and releases mutex when a short-timeout waiter aborts' do
    calls = Queue.new
    allow(described_class).to receive(:post_form) do
      calls << 1
      sleep 0.08
      [200, { id_token: 'eyJ.concurrent.oidc' }.to_json]
    end

    threads = Array.new(4) { Thread.new { described_class.resolve_options(model: 'onelink/flash-v1.3', timeout: 0.60) } }
    short = Thread.new do
      sleep 0.01
      described_class.resolve_options(model: 'onelink/flash-v1.3', timeout: 0.02)
    rescue Llm::OpenRouterDecisionClient::Error => e
      e
    end

    expect(threads.map(&:value).map { |r| r[:api_key] }.uniq).to eq(['eyJ.concurrent.oidc'])
    expect(short.value).to be_a(Llm::OpenRouterDecisionClient::Error)
    expect(calls.size).to eq(1)
    expect(described_class.instance_variable_get(:@token_mutex)).not_to be_locked
  end

  it 'lets real CustomRulesDecisionEngine fall back to OpenRouter within a 2s caller deadline when primary or cold OIDC stalls' do
    profile = Llm::FeatureProfile.for(:custom_guardrail, account: account)
    allow(profile).to receive(:timeout_seconds).and_return(2)
    allow(Llm::FeatureProfile).to receive(:for).and_call_original
    allow(Llm::FeatureProfile).to receive(:for).with(/\Acustom_guardrail\z/, anything).and_return(profile)

    allow(described_class).to receive(:post_form) do
      sleep 2.2
      [200, { id_token: 'eyJ.never' }.to_json]
    end
    or_body = { id: 'dec-gr-1', model: 'perplexity/pplx-decider-v1.2', provider: 'Perplexity',
                answers: { reason: { choice: 'r2', confidence: 0.93 } } }.to_json
    or_stub = stub_request(:post, openrouter_endpoint).to_return(status: 200, body: or_body)

    rules = [{ 'id' => 'r1', 'instruction' => 'No guarantees.' }, { 'id' => 'r2', 'instruction' => 'No diagnosis.' }]
    out = Captain::Safety::CustomRulesDecisionEngine.new(account: account).select(
      model: 'onelink/flash-v1.3', rules: rules, direction: 'input', text: 'Diagnose me', context: { 'locale' => 'ru' }
    )

    expect(out).to eq('rule_id' => 'r2')
    expect(or_stub).to have_been_requested.once
  end

  it 'lets real PatientLanguageDetector fall back to OpenRouter within its 2s caller timeout when self-hosted stalls' do
    inbox = create(:inbox, account: account)
    contact = create(:contact, account: account)
    conversation = create(:conversation, account: account, inbox: inbox, contact: contact)
    create(:message, account: account, inbox: inbox, conversation: conversation, sender: contact,
                     message_type: :incoming, content: 'Здравствуйте подскажите цену консультации терапевта пожалуйста')

    stub_request(:post, token_endpoint).to_return(status: 200, body: { id_token: 'eyJ.synth.oidc' }.to_json)
    allow(Llm::OpenRouterDecisionClient).to receive(:perform_request).and_wrap_original do |orig, uri, req, timeout|
      if uri.host.include?('run.app')
        Timeout.timeout(timeout) { sleep 2.2 }
      else
        orig.call(uri, req, timeout)
      end
    end
    or_body = { id: 'dec-lang-1', model: 'perplexity/pplx-decider-v1.2', provider: 'Perplexity',
                answers: { reason: { choice: 'ru', confidence: 0.95 } } }.to_json
    or_stub = stub_request(:post, openrouter_endpoint).to_return(status: 200, body: or_body)

    expect(Captain::PatientLanguageDetector.new(conversation: conversation).call).to eq('ru')
    expect(or_stub).to have_been_requested.once
  end

  it 'lets real CustomRulesDecisionEngine fall back on slow self-hosted endpoint and HTTP 503 within a 2s caller deadline' do
    profile = Llm::FeatureProfile.for(:custom_guardrail, account: account)
    allow(profile).to receive(:timeout_seconds).and_return(2)
    allow(Llm::FeatureProfile).to receive(:for).and_call_original
    allow(Llm::FeatureProfile).to receive(:for).with(/\Acustom_guardrail\z/, anything).and_return(profile)

    stub_request(:post, token_endpoint).to_return(status: 200, body: { id_token: 'eyJ.synth.oidc' }.to_json)
    calls = 0
    allow(Llm::OpenRouterDecisionClient).to receive(:perform_request).and_wrap_original do |orig, uri, req, timeout|
      if uri.host.include?('run.app')
        calls += 1
        calls == 1 ? Timeout.timeout(timeout) { sleep 2.2 } : [503, 'unavailable']
      else
        orig.call(uri, req, timeout)
      end
    end
    or_body = { id: 'dec-gr-2', model: 'perplexity/pplx-decider-v1.2', provider: 'Perplexity',
                answers: { reason: { choice: 'none', confidence: 0.97 } } }.to_json
    or_stub = stub_request(:post, openrouter_endpoint).to_return(status: 200, body: or_body)
    rules = [{ 'id' => 'r1', 'instruction' => 'No guarantees.' }]
    engine = Captain::Safety::CustomRulesDecisionEngine.new(account: account)

    expect(engine.select(model: 'onelink/flash-v1.3', rules: rules, direction: 'input', text: 'Hello', context: {})).to eq('rule_id' => 'none')
    expect(engine.select(model: 'onelink/flash-v1.3', rules: rules, direction: 'input', text: 'Hello', context: {})).to eq('rule_id' => 'none')
    expect(or_stub).to have_been_requested.twice
  end
end

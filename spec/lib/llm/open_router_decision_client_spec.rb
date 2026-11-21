# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Llm::OpenRouterDecisionClient do
  let(:endpoint) { 'https://openrouter.ai/api/alpha/decisions' }
  let(:model) { 'microsoft/microsoft-decision-1' }
  let(:criteria) { { 'solved' => 'Question answered', 'other' => 'Other outcome' } }
  let(:response_body) do
    { id: 'gen-dec-synthetic', model: "#{model}-20261009", provider: 'Azure',
      answers: { reason: { choice: 'solved', confidence: 0.9, probabilities: { solved: 0.95, other: 0.05 } } },
      usage: { input_tokens: 100, output_tokens: 1, cost: 0.0000042, untrusted: 'do not retain' } }
  end

  def choose(**overrides)
    described_class.choose(state: { messages: ['Thank you, answered.'] }, criteria: criteria, instructions: 'Classify the outcome.',
                           model: model, api_key: 'synthetic-key', api_base: 'https://openrouter.ai/api/v1', **overrides)
  end

  it 'uses the actual Decisions contract and retains only bounded metadata without prose or raw input' do
    stub = stub_request(:post, endpoint).with(headers: { 'Authorization' => 'Bearer synthetic-key' }) do |request|
      body = JSON.parse(request.body)
      expect(body.keys).to match_array(%w[model state questions provider])
      expect(body['questions']).to eq('reason' => { 'type' => 'choice', 'instructions' => 'Classify the outcome.', 'criteria' => criteria })
      expect(body['provider']).to eq('zdr' => true, 'allow_fallbacks' => false)
      expect(body).not_to have_key('messages')
    end.to_return(status: 200, body: response_body.to_json)

    result = choose(provider: { zdr: true, allow_fallbacks: false })

    expect(stub).to have_been_requested.once
    expect(result).to have_attributes(
      choice: 'solved', confidence: 0.9, model: "#{model}-20261009", provider: 'Azure',
      usage: { 'input_tokens' => 100, 'output_tokens' => 1, 'cost' => 0.0000042 }
    )
    expect(result).not_to respond_to(:raw)
  end

  [nil, {}].each do |provider|
    it "leaves the provider out of the body when it is #{provider.inspect}, so the endpoint does not reject a null" do
      stub = stub_request(:post, endpoint).with do |request|
        expect(JSON.parse(request.body).keys).to match_array(%w[model state questions])
        true
      end.to_return(status: 200, body: response_body.to_json)

      expect(choose(provider: provider).choice).to eq('solved')
      expect(stub).to have_been_requested.once
    end
  end

  describe 'a state that carries an image (the image router)' do
    let(:image_state) { ['An image a customer sent.', { type: 'image_url', image_url: { url: "data:image/jpeg;base64,#{'A' * 300_000}" } }] }

    def choose_image(**overrides)
      choose(state: image_state, **overrides)
    end

    it 'takes a state that is a list of parts, not only an object' do
      stub = stub_request(:post, endpoint).with { |request| JSON.parse(request.body)['state'].is_a?(Array) }
                                          .to_return(status: 200, body: response_body.to_json)

      expect(choose(state: ['text', { type: 'image_url', image_url: { url: 'data:image/jpeg;base64,AAAA' } }]).choice).to eq('solved')
      expect(stub).to have_been_requested.once
    end

    it 'keeps the guard of 128 KB for a call that does not ask for a larger body' do
      expect { choose_image }.to raise_error(ArgumentError, /too large/)
    end

    it 'sends a larger body when the call asks for one' do
      stub = stub_request(:post, endpoint).to_return(status: 200, body: response_body.to_json)

      expect(choose_image(max_request_bytes: 1_048_576).choice).to eq('solved')
      expect(stub).to have_been_requested.once
    end

    it 'still refuses a body above the limit the call asked for' do
      expect { choose_image(max_request_bytes: 200_000) }.to raise_error(ArgumentError, /too large/)
    end

    it 'never takes a limit above the absolute bound, or below the default guard' do
      [described_class::MAX_IMAGE_REQUEST_BYTES + 1, described_class::MAX_REQUEST_BYTES - 1, 0, '1048576', 1.5].each do |limit|
        expect { choose_image(max_request_bytes: limit) }.to raise_error(ArgumentError, /request limit/)
      end
    end

    it 'does not take a state that is neither an object nor a list' do
      expect { choose(state: 'a string') }.to raise_error(ArgumentError, /Invalid decision state/)
    end
  end

  it 'returns the probabilities of the offered choices only, each between 0 and 1' do
    body = response_body.deep_merge(answers: { reason: { probabilities: { solved: 0.8, other: 0.15, invented: 0.05 } } })
    stub_request(:post, endpoint).to_return(status: 200, body: body.to_json)

    expect(choose.probabilities).to eq('solved' => 0.8, 'other' => 0.15)

    stub_request(:post, endpoint).to_return(status: 200, body: response_body.deep_merge(
      answers: { reason: { probabilities: { solved: 'high', other: 1.5 } } }
    ).to_json)
    expect(choose.probabilities).to eq({})

    stub_request(:post, endpoint).to_return(status: 200, body: response_body.deep_merge(answers: { reason: { probabilities: nil } }).to_json)
    expect(choose.probabilities).to eq({})
  end

  it 'bounds the call by a short timeout when the caller passes one' do
    stub_request(:post, endpoint).to_return(status: 200, body: response_body.to_json)
    allow(Timeout).to receive(:timeout).and_call_original
    expect(Timeout).to receive(:timeout).with(2).and_call_original

    expect(choose(timeout: 2).choice).to eq('solved')
  end

  it 'keeps the transport default without a timeout and rejects an invalid one before network access' do
    stub_request(:post, endpoint).to_return(status: 200, body: response_body.to_json)
    allow(Timeout).to receive(:timeout).and_call_original
    expect(Timeout).to receive(:timeout).with(described_class::REQUEST_TIMEOUT_SECONDS).and_call_original
    expect(choose.choice).to eq('solved')

    [0, -1, 'fast', Float::INFINITY, described_class::REQUEST_TIMEOUT_SECONDS + 1].each do |timeout|
      expect { choose(timeout: timeout) }.to raise_error(ArgumentError, 'Invalid decision timeout.')
    end
  end

  %w[https://openrouter.ai/api https://openrouter.ai/api/v1/models https://openrouter.ai/api/v1/chat/completions
     https://openrouter.ai/api/alpha/decisions].each do |base|
    it "normalizes #{base} without inserting v1 before alpha" do
      stub = stub_request(:post, endpoint).to_return(status: 200, body: response_body.to_json)
      expect(choose(api_base: base).choice).to eq('solved')
      expect(stub).to have_been_requested.once
    end
  end

  it 'preserves a configured HTTPS proxy path and never follows redirects with the key' do
    stub_request(:post, 'https://proxy.example/private/api/alpha/decisions').to_return(status: 302, headers: { 'Location' => endpoint })
    expect { choose(api_base: 'https://proxy.example/private/api/v1') }.to raise_error(described_class::Error, /HTTP 302/)
    expect(a_request(:post, endpoint)).not_to have_been_made
  end

  ['http://openrouter.ai/api/v1', 'https://key@example.org/api/v1', 'https://openrouter.ai/api/v1?key=secret',
   'https://openrouter.ai/unknown'].each do |base|
    it "rejects unsafe or unsupported configured endpoints: #{base}" do
      expect { choose(api_base: base) }.to raise_error(ArgumentError, /endpoint/)
    end
  end

  it 'supports exactly the verified decision models: the existing ones and the models of the benchmark of the owner' do
    expect(described_class::SUPPORTED_MODELS).to contain_exactly(
      'inception/mercury-decide', 'microsoft/microsoft-decision-1', 'microsoft/microsoft-decision-1-20261009', 'openai/gpt-6-luna-decisions',
      'perplexity/pplx-decider-v1.2', 'perplexity/pplx-decider-flash-v1.2', 'typesafe/jev-1.14', 'liquid/d1', 'liquid/d1-ultra',
      'cloudflare/clef', 'respan/span-02',
      'nace-ai/drex-max', 'onelink/flash-v1.3'
    )
    described_class::SUPPORTED_MODELS.each do |name|
      expect(Llm::Models.model_config(name)).to include('type' => 'decision', 'provider' => 'openrouter')
    end
  end

  describe 'several questions in one call' do
    let(:questions) do
      { 'route_mode' => { criteria: { 'route_agent' => 'One agent', 'council' => 'Two or three agents' }, instructions: 'Route.' },
        'include_agent_84' => { criteria: { 'yes' => 'Agent 84', 'no' => 'Not agent 84' }, instructions: 'Include?' } }
    end
    let(:answers) do
      { route_mode: { choice: 'council', confidence: 0.96, probabilities: { council: 0.96, route_agent: 0.04 } },
        include_agent_84: { choice: 'yes', confidence: 0.88 } }
    end

    def choose_many(**overrides)
      described_class.choose(state: { message: 'x' }, questions: questions, model: 'perplexity/pplx-decider-v1.2', api_key: 'synthetic-key',
                             api_base: 'https://openrouter.ai/api/v1', **overrides)
    end

    it 'sends every question under its name and returns the answer of each, the lowest confidence and a summary of the keys' do
      stub = stub_request(:post, endpoint).with do |request|
        expect(JSON.parse(request.body)['questions']).to eq(
          'route_mode' => { 'type' => 'choice', 'instructions' => 'Route.', 'criteria' => questions['route_mode'][:criteria] },
          'include_agent_84' => { 'type' => 'choice', 'instructions' => 'Include?', 'criteria' => questions['include_agent_84'][:criteria] }
        )
      end.to_return(status: 200, body: { id: 'gen-q', model: 'perplexity/pplx-decider-v1.2', answers: answers }.to_json)

      result = choose_many

      expect(stub).to have_been_requested.once
      expect(result.answers.transform_values(&:choice)).to eq('route_mode' => 'council', 'include_agent_84' => 'yes')
      expect(result.answers['route_mode'].probabilities).to eq('council' => 0.96, 'route_agent' => 0.04)
      expect(result).to have_attributes(choice: 'route_mode=council include_agent_84=yes', confidence: 0.88)
    end

    it 'has no confidence for the whole when one answer has none' do
      stub_request(:post, endpoint).to_return(status: 200, body: { model: 'perplexity/pplx-decider-v1.2',
                                                                   answers: answers.deep_merge(include_agent_84: { confidence: nil }) }.to_json)

      expect(choose_many.confidence).to be_nil
    end

    it 'rejects a missing answer or an answer outside the criteria of its question' do
      [answers.except(:include_agent_84), answers.deep_merge(include_agent_84: { choice: 'council' })].each do |body_answers|
        stub_request(:post, endpoint).to_return(status: 200, body: { model: 'perplexity/pplx-decider-v1.2', answers: body_answers }.to_json)
        expect { choose_many }.to raise_error(described_class::Error, /invalid selection/)
      end
    end

    it 'validates the questions before network access' do
      expect { choose_many(questions: {}) }.to raise_error(ArgumentError, /questions/)
      expect { choose_many(questions: { 'bad name' => questions['route_mode'] }) }.to raise_error(ArgumentError, /questions/)
      expect { choose_many(questions: { 'q' => { criteria: { 'only' => 'One' }, instructions: 'x' } }) }.to raise_error(ArgumentError, /choices/)
      too_many = (1..(described_class::MAX_QUESTIONS + 1)).to_h { |index| ["q#{index}", questions['route_mode']] }
      expect { choose_many(questions: too_many) }.to raise_error(ArgumentError, /questions/)
      expect { described_class.choose(state: {}, criteria: {}, questions: questions, model: 'perplexity/pplx-decider-v1.2', api_key: 'k') }
        .to raise_error(ArgumentError, /questions/)
      expect(a_request(:post, endpoint)).not_to have_been_made
    end
  end

  it 'rejects an unverified model before network access' do
    expect { choose(model: 'microsoft/microsoft-decision-1-fake') }.to raise_error(ArgumentError, /Unsupported decision model/)
  end

  it 'accepts Mercury Decide on the native decision endpoint' do
    stub = stub_request(:post, endpoint).with do |request|
      JSON.parse(request.body)['model'] == 'inception/mercury-decide'
    end.to_return(status: 200, body: response_body.merge(model: 'inception/mercury-decide').to_json)

    expect(choose(model: 'inception/mercury-decide').choice).to eq('solved')
    expect(stub).to have_been_requested.once
  end

  it 'rejects duplicate-free malformed choices and oversized request data before transport' do
    expect { choose(criteria: { 'only' => 'One' }) }.to raise_error(ArgumentError, /choices/)
    expect { choose(criteria: criteria.merge('extra' => [])) }.to raise_error(ArgumentError, /choices/)
    expect { choose(state: { text: 'x' * described_class::MAX_REQUEST_BYTES }) }.to raise_error(ArgumentError, /too large/)
  end

  it 'does not leak provider bodies, keys or customer text in HTTP and JSON errors' do
    secret = 'synthetic-key customer-private-example'
    stub_request(:post, endpoint).to_return(status: 401, body: { error: { message: secret } }.to_json)
    expect { choose }.to raise_error(described_class::Error, 'OpenRouter decision request failed (HTTP 401).')
    stub_request(:post, endpoint).to_return(status: 200, body: "broken #{secret}")
    expect { choose }.to raise_error(described_class::Error, 'OpenRouter decision returned invalid JSON.')
  end

  it 'rejects unknown or malformed answers instead of silently classifying them as other' do
    [[], {}, { model: model, answers: { reason: { choice: 'invented' } } },
     { model: model, answers: { reason: { choice: 'solved', confidence: 'high' } } }].each do |body|
      stub_request(:post, endpoint).to_return(status: 200, body: body.to_json)
      expect { choose }.to raise_error(described_class::Error, /invalid/)
    end
  end

  it 'stops a response larger than the bound' do
    stub_request(:post, endpoint).to_return(status: 200, body: 'x' * (described_class::MAX_RESPONSE_BYTES + 1))
    expect { choose }.to raise_error(described_class::Error, /response too large/)
  end

  it 'does not retry a timeout or a rate limit inside the bounded classifier lease' do
    stub = stub_request(:post, endpoint).to_timeout
    expect { choose }.to raise_error(described_class::Error, 'OpenRouter decision transport unavailable.')
    expect(stub).to have_been_requested.once
    rate_limit = stub_request(:post, endpoint).to_return(status: 429, body: '{}')
    expect { choose }.to raise_error(described_class::Error, /HTTP 429/)
    expect(rate_limit).to have_been_requested.twice
  end
end

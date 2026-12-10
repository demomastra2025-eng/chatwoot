# frozen_string_literal: true

require 'rails_helper'

OpenRouterRequestCompilerSpecRequest = Struct.new(
  :feature_key,
  :tools_required,
  :tool_objects,
  :schema_required,
  :reasoning_required,
  :server_tools,
  :messages,
  :runtime_preferences,
  :privacy_profile,
  :options,
  :temperature,
  :parallel_tool_calls,
  :models,
  :session_cache_key,
  keyword_init: true
) do
  def requires_tools? = tools_required == true || Array(tool_objects).present?
  def requires_schema? = schema_required == true
  def reasoning? = reasoning_required == true
  def tools = Array(tool_objects)
end

RSpec.describe Llm::OpenRouterRequestCompiler do
  def compile(feature:, model: 'moonshotai/kimi-k2.6', base_params: {}, stream: false, **options)
    request = OpenRouterRequestCompilerSpecRequest.new(
      feature_key: feature.to_s,
      tools_required: options[:tools] == true,
      tool_objects: options[:tools].is_a?(Array) ? options[:tools] : [],
      schema_required: options.fetch(:schema, false),
      reasoning_required: options.fetch(:reasoning, false),
      server_tools: options[:server_tools],
      messages: options[:messages],
      runtime_preferences: options[:runtime_preferences],
      privacy_profile: options[:privacy_profile],
      options: options[:request_options] || {},
      temperature: options[:temperature],
      parallel_tool_calls: options[:parallel_tool_calls],
      models: options[:models],
      session_cache_key: options[:session_cache_key]
    )

    described_class.call(
      request: request,
      model: model,
      base_params: base_params,
      stream: stream,
      account: options[:account],
      trusted_provider_params: options.fetch(:trusted_provider_params, false)
    )
  end

  def tool_with(name:, metadata:)
    Class.new do
      define_method(:name) { name }
      define_method(:metadata) { metadata }
    end.new
  end

  it 'rejects a retired explicit primary model' do
    expect { compile(feature: :editor, model: 'openai/gpt-oss-safeguard-20b') }.to raise_error(RubyLLM::ConfigurationError, /retired/)
  end

  it 'rejects a retired explicit fallback model' do
    expect { compile(feature: :editor, models: ['openai/gpt-6-luna', 'openai/gpt-oss-20b']) }
      .to raise_error(RubyLLM::ConfigurationError, /retired/)
  end

  it 'rejects a retired fallback from the routing profile' do
    profile = Llm::OpenRouterRoutingProfile.for(feature: :editor, model: 'openai/gpt-6-luna')
    allow(profile).to receive(:models).and_return(['openai/gpt-6-luna', 'openai.gpt-oss-20b-1:0'])
    allow(Llm::OpenRouterRoutingProfile).to receive(:for).and_return(profile)

    expect { compile(feature: :editor, model: 'openai/gpt-6-luna') }.to raise_error(RubyLLM::ConfigurationError, /retired/)
  end

  it 'rejects a retired model smuggled through raw string-keyed parameters' do
    expect { compile(feature: :editor, base_params: { 'models' => ['openai/gpt-oss-20b'] }) }
      .to raise_error(RubyLLM::ConfigurationError, /retired/)
  end

  it 'deep merges Captain agent provider params and de-duplicates response healing plugins' do
    compiled = compile(
      feature: :captain_agent,
      tools: true,
      schema: true,
      base_params: {
        'logit_bias' => { '123' => -1 },
        'provider' => {
          'order' => ['openai'],
          'only' => ['openai'],
          'ignore' => ['anthropic'],
          'allow_fallbacks' => false,
          'data_collection' => 'allow',
          'sort' => 'price'
        },
        'plugins' => [{ id: 'web' }, { 'id' => 'response-healing' }]
      }
    )

    expect(compiled.model).to eq('moonshotai/kimi-k2.6')
    expect(compiled.models).to start_with('moonshotai/kimi-k2.6')
    expect(compiled.params).to include('logit_bias' => { '123' => -1 })
    expect(compiled.params[:provider]).to include(
      :require_parameters => true,
      :allow_fallbacks => true,
      :data_collection => 'deny'
    )
    expect(compiled.params[:provider]).not_to include('order')
    expect(compiled.params[:provider]).not_to include(:order)
    expect(compiled.params[:provider]).not_to include('only')
    expect(compiled.params[:provider]).not_to include(:only)
    expect(compiled.params[:provider]).not_to include('ignore')
    expect(compiled.params[:provider][:ignore]).to contain_exactly('openai/fast', 'openai/priority', 'openai/flex')
    expect(compiled.params[:provider]).not_to include('allow_fallbacks')
    expect(compiled.params[:provider]).not_to include('data_collection')
    expect(compiled.params[:provider]).not_to include('sort')
    expect(compiled.params[:provider]).to include(sort: { by: 'latency', partition: 'model' })
    expect(compiled.params[:plugins].count { |plugin| plugin[:id] == 'response-healing' || plugin['id'] == 'response-healing' }).to eq(1)
    expect(compiled.params[:plugins]).not_to include({ id: 'web' })
    expect(compiled.metadata).to include(
      requested_model: 'moonshotai/kimi-k2.6',
      routing_profile: 'latency',
      openrouter_allow_fallbacks: true,
      openrouter_require_parameters: true,
      openrouter_data_collection: 'deny',
      openrouter_preferred_max_latency: { p90: 3 },
      openrouter_provider_sort: 'latency',
      openrouter_plugins: ['response-healing'],
      openrouter_cache_policy: 'session',
      openrouter_plugin_policy: 'structured_output_and_overflow_only'
    )
    expect(compiled.metadata[:fallback_models]).to include('openai/gpt-5.4-mini')
  end

  it 'compiles a strict selected-model route without cross-model fallbacks' do
    compiled = compile(
      feature: :captain_agent,
      model: 'openai/gpt-5.6-luna',
      runtime_preferences: { openrouter_allow_model_fallbacks: false }
    )

    expect(compiled.models).to eq(['openai/gpt-5.6-luna'])
    expect(compiled.params[:models]).to eq(['openai/gpt-5.6-luna'])
    expect(compiled.params[:provider]).to include(allow_fallbacks: true)
    expect(compiled.metadata).to include(
      fallback_models: [],
      openrouter_allow_model_fallbacks: false
    )
  end

  it 'compiles a Luna 6 first route with same-model provider failover, then Luna 5.6' do
    compiled = compile(feature: :captain_agent, model: 'openai/gpt-6-luna')

    expect(compiled.params[:models]).to eq(%w[openai/gpt-6-luna openai/gpt-5.6-luna])
    expect(compiled.params[:provider]).to include(
      allow_fallbacks: true,
      sort: { by: 'latency', partition: 'model' }
    )
    expect(compiled.params[:provider]).not_to include(:preferred_max_latency, :preferred_min_throughput)
    expect(compiled.metadata[:fallback_models]).to eq(['openai/gpt-5.6-luna'])
  end

  it 'excludes Fast from the effective Captain request even with trusted provider overrides' do
    request = OpenRouterRequestCompilerSpecRequest.new(
      feature_key: 'captain_agent',
      runtime_preferences: { openrouter_provider_ignore: ['OtherProvider'] }
    )
    compiled = described_class.call(
      request: request,
      model: 'openai/gpt-6-luna',
      trusted_provider_params: true,
      base_params: { provider: { ignore: ['TrustedProvider'], order: %w[openai/fast openai/priority openai] } }
    )

    expect(compiled.params[:provider][:ignore]).to contain_exactly(
      'OtherProvider', 'TrustedProvider', 'openai/fast', 'openai/priority', 'openai/flex'
    )
    expect(compiled.params[:provider]).not_to include(:order)
    expect(compiled.params[:models]).to eq(%w[openai/gpt-6-luna openai/gpt-5.6-luna])
  end

  it 'does not pin Luna 6 to Fast or a priority tier even when requested' do
    compiled = compile(
      feature: :captain_agent,
      model: 'openai/gpt-6-luna',
      runtime_preferences: {
        openrouter_provider_only: ['openai/fast'],
        openrouter_provider_order: ['openai/priority'],
        openrouter_service_tier: 'priority'
      }
    )

    expect(compiled.params[:provider]).to include(ignore: %w[openai/fast openai/priority openai/flex])
    expect(compiled.params[:provider]).not_to include(:only, :order)
    expect(compiled.params).not_to include(:service_tier)
  end

  it 'keeps Luna 6 ahead of 5.6 and refuses Flex from caller-supplied models and tier' do
    compiled = compile(
      feature: :captain_agent,
      model: 'openai/gpt-6-luna',
      models: %w[openai/gpt-6-luna:floor openai/gpt-5.6-luna],
      base_params: { service_tier: 'flex', provider: { only: ['openai/flex'] } },
      runtime_preferences: { openrouter_service_tier: 'flex', openrouter_preferred_max_latency: { p90: 3 } }
    )

    expect(compiled.params[:models]).to eq(%w[openai/gpt-6-luna openai/gpt-5.6-luna])
    expect(compiled.params[:provider]).to include(sort: { by: 'latency', partition: 'model' })
    expect(compiled.params[:provider][:ignore]).to include('openai/flex')
    expect(compiled.params[:provider]).not_to include(:only)
    expect(compiled.params[:provider]).not_to include(:preferred_max_latency)
    expect(compiled.params).not_to include(:service_tier)
  end

  it 'does not add response healing for streaming structured output requests' do
    compiled = compile(
      feature: :captain_agent,
      schema: true,
      stream: true,
      base_params: { plugins: [{ id: 'web' }] }
    )

    expect(compiled.params[:provider]).to include(require_parameters: true)
    expect(compiled.params).not_to include(:plugins)
  end

  it 'keeps Copilot latency-first routing for tool and schema requests' do
    compiled = compile(feature: :copilot, tools: true, schema: true)

    expect(compiled.params[:provider]).to include(
      require_parameters: true,
      sort: { by: 'latency', partition: 'none' }
    )
    expect(compiled.params[:plugins]).to include({ id: 'response-healing' })
  end

  it 'keeps price sorting for non-tool background profiles' do
    compiled = compile(feature: :label_suggestion)

    expect(compiled.params[:provider]).to include(sort: { by: 'price', partition: 'none' })
    expect(compiled.params[:provider]).not_to include(:require_parameters)
  end

  it 'removes price sorting from any tool flow, including background profiles and partial hash shapes' do
    compiled = compile(
      feature: :editor,
      tools: true,
      base_params: { 'provider' => { 'sort' => { 'by' => 'price' } } }
    )

    expect(compiled.params[:provider]).to include(require_parameters: true)
    expect(compiled.params[:provider]).not_to include(:sort)
    expect(compiled.params[:provider]).not_to include('sort')
  end

  it 'lets ZDR-required workspace policy override weaker provider params' do
    account = instance_double(Account, captain_preferences: { runtime: { privacy_profile: 'zdr_required' } })

    compiled = compile(
      feature: :captain_agent,
      account: account,
      base_params: {
        provider: {
          allow_fallbacks: true,
          data_collection: 'allow',
          zdr: false
        }
      }
    )

    expect(compiled.params[:provider]).to include(
      allow_fallbacks: false,
      data_collection: 'deny',
      zdr: true
    )
  end

  it 'compiles request-scoped ZDR preferences even before they are stored on the account' do
    compiled = compile(
      feature: :captain_agent,
      runtime_preferences: { privacy_profile: 'zdr_required' }
    )

    expect(compiled.params[:provider]).to include(
      allow_fallbacks: false,
      data_collection: 'deny',
      zdr: true
    )
  end

  it 'keeps provider order only from trusted routing profile preferences' do
    compiled = compile(
      feature: :copilot,
      runtime_preferences: {
        openrouter_routing_strategy: 'auto_exacto',
        openrouter_provider_order: %w[OpenAI Anthropic]
      },
      base_params: {
        provider: {
          order: ['UntrustedProvider'],
          only: ['UntrustedProvider']
        }
      }
    )

    expect(compiled.params[:provider]).to include(
      order: %w[OpenAI Anthropic],
      allow_fallbacks: true,
      require_parameters: true
    )
    expect(compiled.params[:provider]).not_to include(:only)
  end

  it 'compiles low-latency routing with human-safe latency constraints' do
    compiled = compile(
      feature: :copilot,
      runtime_preferences: {
        openrouter_routing_strategy: 'low_latency',
        openrouter_preferred_max_latency: '900',
        openrouter_preferred_min_throughput: '45'
      }
    )

    expect(compiled.params[:provider]).to include(
      sort: { by: 'latency', partition: 'none' },
      preferred_max_latency: 900.0,
      preferred_min_throughput: 45.0,
      require_parameters: true
    )
    expect(compiled.metadata).to include(
      routing_profile: 'low_latency',
      openrouter_provider_sort: 'latency'
    )
  end

  it 'keeps low-cost routing only for non-tool flows and strips it for tools' do
    low_cost = compile(
      feature: :editor,
      runtime_preferences: { openrouter_routing_strategy: 'low_cost' }
    )
    tool_flow = compile(
      feature: :editor,
      tools: true,
      runtime_preferences: { openrouter_routing_strategy: 'low_cost' }
    )

    expect(low_cost.params[:provider]).to include(sort: { by: 'price', partition: 'none' })
    expect(tool_flow.params[:provider]).to include(require_parameters: true)
    expect(tool_flow.params[:provider]).not_to include(:sort)
  end

  it 'forces strict tool routing to require provider parameter support without price sorting' do
    compiled = compile(
      feature: :captain_agent,
      tools: true,
      runtime_preferences: {
        openrouter_routing_strategy: 'strict_tools',
        openrouter_sort: { by: 'price', partition: 'none' }
      }
    )

    expect(compiled.params[:provider]).to include(require_parameters: true)
    expect(compiled.params[:provider]).not_to include(:sort)
    expect(compiled.metadata).to include(routing_profile: 'strict_tools')
  end

  it 'forces ZDR strict routing to fail closed on provider fallbacks' do
    compiled = compile(
      feature: :captain_agent,
      runtime_preferences: {
        openrouter_routing_strategy: 'zdr_strict',
        openrouter_allow_fallbacks: true,
        openrouter_zdr: false,
        openrouter_data_collection: 'allow'
      }
    )

    expect(compiled.params[:provider]).to include(
      allow_fallbacks: false,
      data_collection: 'deny',
      zdr: true
    )
    expect(compiled.metadata).to include(
      routing_profile: 'zdr_strict',
      openrouter_allow_fallbacks: false,
      openrouter_zdr: true
    )
  end

  it 'compiles expanded FeatureRequest params and trusted advanced provider controls' do
    account = instance_double(Account, id: 42)
    request = Llm::FeatureRequest.new(
      feature: :copilot,
      account: account,
      session_id: 'conv-1',
      user_id: 7,
      models: ['openai/gpt-5.4-mini', 'anthropic/claude-sonnet-4'],
      tool_choice: 'required',
      parallel_tool_calls: true,
      reasoning: { effort: 'low' },
      max_tokens: 256,
      temperature: 0,
      runtime_preferences: {
        openrouter_provider_only: %w[OpenAI Anthropic],
        openrouter_provider_ignore: ['SlowProvider'],
        openrouter_provider_quantizations: %w[fp8],
        openrouter_sort: { by: 'throughput', partition: 'none' },
        openrouter_preferred_min_throughput: '50',
        openrouter_preferred_max_latency: '1200',
        openrouter_max_price: { prompt: '0.1', completion: '0.2' },
        openrouter_enforce_distillable_text: true
      },
      options: { route: 'fallback' }
    )

    compiled = described_class.call(
      request: request,
      model: 'openai/gpt-5.4-mini',
      account: account
    )

    expect(compiled.models).to eq(['openai/gpt-5.4-mini', 'anthropic/claude-sonnet-4'])
    expect(compiled.params).to include(
      models: ['openai/gpt-5.4-mini', 'anthropic/claude-sonnet-4'],
      route: 'fallback',
      session_id: 'llm:copilot:42:conv-1',
      tool_choice: 'required',
      reasoning: { effort: 'low' },
      max_tokens: 256,
      temperature: 0,
      user: '7'
    )
    expect(compiled.params[:provider]).to include(
      only: %w[OpenAI Anthropic],
      ignore: ['SlowProvider'],
      quantizations: %w[fp8],
      sort: { by: 'throughput', partition: 'none' },
      preferred_min_throughput: 50.0,
      preferred_max_latency: 1200.0,
      max_price: { prompt: '0.1', completion: '0.2' },
      enforce_distillable_text: true,
      require_parameters: true,
      data_collection: 'deny'
    )
  end

  it 'keeps explicit sequential fallback when caller disables parallel tool calls' do
    allow(Llm::OpenRouterEndpointCatalog).to receive(:endpoints_for).and_return(
      [{ 'supported_parameters' => %w[parallel_tool_calls] }]
    )
    compiled = compile(
      feature: :captain_agent,
      tools: [tool_with(name: 'lookup_inventory', metadata: { read_only: true })],
      schema: true,
      base_params: { parallel_tool_calls: false }
    )

    expect(compiled.params).to include(parallel_tool_calls: false)
    expect(compiled.metadata).to include(openrouter_parallel_tool_calls: false)
    expect(compiled.metadata).not_to include(:openrouter_omitted_params)
  end

  it 'enables parallel tool calls only for read-only tool flows with explicit endpoint support' do
    allow(Llm::OpenRouterEndpointCatalog).to receive(:endpoints_for).and_return(
      [
        {
          'supported_parameters' => %w[tools tool_choice response_format structured_outputs parallel_tool_calls]
        }
      ]
    )

    compiled = compile(
      feature: :captain_agent,
      model: 'moonshotai/kimi-k2.6',
      tools: [tool_with(name: 'search_apartments', metadata: { read_only: true, risk_level: 'read_only' })],
      schema: true,
      parallel_tool_calls: true
    )

    expect(compiled.params).to include(parallel_tool_calls: true)
    expect(compiled.metadata).to include(openrouter_parallel_tool_calls: true)
  end

  it 'omits parallel tool calls for read-only tools when the selected route does not advertise support' do
    allow(Llm::OpenRouterEndpointCatalog).to receive(:endpoints_for).and_return(
      [
        {
          'supported_parameters' => %w[tools tool_choice response_format structured_outputs]
        }
      ]
    )

    compiled = compile(
      feature: :captain_agent,
      model: 'deepseek/deepseek-v4-pro',
      tools: [tool_with(name: 'search_apartments', metadata: { read_only: true, risk_level: 'read_only' })],
      schema: true,
      parallel_tool_calls: true
    )

    expect(compiled.params).not_to include(:parallel_tool_calls)
    expect(compiled.metadata).to include(openrouter_omitted_params: ['parallel_tool_calls'])
  end

  it 'does not enable parallel tool calls for mutating tool flows even when the endpoint supports the parameter' do
    allow(Llm::OpenRouterEndpointCatalog).to receive(:endpoints_for).and_return(
      [
        {
          'supported_parameters' => %w[tools tool_choice response_format structured_outputs parallel_tool_calls]
        }
      ]
    )

    compiled = compile(
      feature: :captain_agent,
      model: 'moonshotai/kimi-k2.6',
      tools: [tool_with(name: 'create_deal', metadata: { risk_level: 'high', idempotent: false })],
      schema: true,
      parallel_tool_calls: true
    )

    expect(compiled.params).not_to include(:parallel_tool_calls)
    expect(compiled.metadata).to include(openrouter_omitted_params: ['parallel_tool_calls'])
  end

  describe 'mixed Captain tool batches' do
    let(:read_tool) { tool_with(name: 'search_slots', metadata: { read_only: true }) }
    let(:write_tool) { tool_with(name: 'create_appointment', metadata: { risk_level: 'high', idempotent: false }) }

    before do
      allow(Llm::OpenRouterEndpointCatalog).to receive(:endpoints_for).and_return(
        [{ 'supported_parameters' => %w[tools parallel_tool_calls] }]
      )
    end

    [true, false, nil].each do |hint|
      it "compiles mixed reads and writes with #{hint.inspect} without losing explicit off" do
        compiled = compile(feature: :captain_agent, tools: [read_tool, write_tool], parallel_tool_calls: hint)
        expect(compiled.params).to include(parallel_tool_calls: hint != false)
      end
    end

    it 'preserves conservative handling for an unknown risk alongside reads' do
      unknown = tool_with(name: 'unknown', metadata: { description: 'No risk classification' })
      compiled = compile(feature: :captain_agent, tools: [read_tool, unknown], parallel_tool_calls: true)
      expect(compiled.params).not_to have_key(:parallel_tool_calls)
    end

    it 'does not extend mixed batches to features outside the guarded Captain runtime' do
      compiled = compile(feature: :copilot, tools: [read_tool, write_tool], parallel_tool_calls: true)
      expect(compiled.params).not_to have_key(:parallel_tool_calls)
    end

    it 'requires every eligible endpoint to advertise parallel calls' do
      allow(Llm::OpenRouterEndpointCatalog).to receive(:endpoints_for).and_return(
        [{ 'supported_parameters' => %w[tools parallel_tool_calls] }, { 'supported_parameters' => %w[tools] }]
      )
      compiled = compile(feature: :captain_agent, tools: [read_tool, write_tool], parallel_tool_calls: true)
      expect(compiled.params).not_to have_key(:parallel_tool_calls)
    end

    it 'omits explicit off too when the endpoint does not accept the parameter' do
      allow(Llm::OpenRouterEndpointCatalog).to receive(:endpoints_for).and_return([{ 'supported_parameters' => %w[tools] }])
      compiled = compile(feature: :captain_agent, tools: [read_tool, write_tool], parallel_tool_calls: false)
      expect(compiled.params).not_to have_key(:parallel_tool_calls)
      expect(compiled.metadata).to include(openrouter_requested_parallel_tool_calls: false)
    end
  end

  it 'omits temperature for strict routes when the primary OpenRouter endpoint does not support it' do
    account = instance_double(Account, id: 42)
    allow(Llm::OpenRouterEndpointCatalog).to receive(:endpoints_for)
      .with('openai/gpt-5.4')
      .and_return(
        [
          {
            'provider_name' => 'OpenAI',
            'supported_parameters' => %w[tools tool_choice response_format structured_outputs]
          }
        ]
      )
    request = Llm::FeatureRequest.new(
      feature: :captain_agent,
      account: account,
      model: 'openai/gpt-5.4',
      tools: [instance_double(RubyLLM::Tool, name: 'lookup_contact')],
      schema: Captain::ResponseSchema,
      temperature: 1.0
    )

    compiled = described_class.call(
      request: request,
      model: 'openai/gpt-5.4',
      account: account
    )

    expect(compiled.params).not_to include(:temperature)
    expect(compiled.params).to include(Llm::OpenRouterServerToolsPatch::OMIT_TEMPERATURE_PARAM => true)
    expect(compiled.metadata).to include(openrouter_omitted_params: ['temperature'])
  end

  it 'keeps temperature for strict routes when the primary OpenRouter endpoint supports it' do
    account = instance_double(Account, id: 42)
    allow(Llm::OpenRouterEndpointCatalog).to receive(:endpoints_for)
      .with('openai/gpt-5.4-mini')
      .and_return(
        [
          {
            'provider_name' => 'OpenAI',
            'supported_parameters' => %w[temperature tools tool_choice response_format structured_outputs]
          }
        ]
      )
    request = Llm::FeatureRequest.new(
      feature: :captain_agent,
      account: account,
      model: 'openai/gpt-5.4-mini',
      tools: [instance_double(RubyLLM::Tool, name: 'lookup_contact')],
      schema: Captain::ResponseSchema,
      temperature: 0.7
    )

    compiled = described_class.call(
      request: request,
      model: 'openai/gpt-5.4-mini',
      account: account
    )

    expect(compiled.params).to include(temperature: 0.7)
    expect(compiled.params).not_to include(Llm::OpenRouterServerToolsPatch::OMIT_TEMPERATURE_PARAM)
    expect(compiled.metadata).not_to include(:openrouter_omitted_params)
  end

  it 'omits temperature when provider order selects an endpoint that does not support it' do
    allow(Llm::OpenRouterEndpointCatalog).to receive(:endpoints_for)
      .with('openai/gpt-5.4')
      .and_return(
        [
          {
            'provider_name' => 'OpenAI',
            'supported_parameters' => %w[temperature tools tool_choice response_format structured_outputs]
          },
          {
            'provider_name' => 'Azure',
            'supported_parameters' => %w[tools tool_choice response_format structured_outputs]
          }
        ]
      )

    compiled = compile(
      feature: :copilot,
      model: 'openai/gpt-5.4',
      tools: true,
      schema: true,
      temperature: 1.0,
      runtime_preferences: {
        openrouter_routing_strategy: 'auto_exacto',
        openrouter_provider_order: ['Azure']
      }
    )

    expect(compiled.params[:provider]).to include(order: ['Azure'])
    expect(compiled.params).not_to include(:temperature)
    expect(compiled.params).to include(Llm::OpenRouterServerToolsPatch::OMIT_TEMPERATURE_PARAM => true)
    expect(compiled.metadata).to include(openrouter_omitted_params: ['temperature'])
  end

  it 'does not treat explicit empty tool or reasoning options as OpenRouter feature requirements' do
    compiled = described_class.call(
      request: nil,
      feature: :label_suggestion,
      model: 'openai/gpt-5.4-mini',
      tools: [],
      reasoning: {},
      schema: nil
    )

    expect(compiled.params[:provider]).to include(sort: { by: 'price', partition: 'none' })
    expect(compiled.params[:provider]).not_to include(:require_parameters)
    expect(compiled.params).not_to include(:reasoning)
  end

  it 'does not allow caller-supplied context compression outside the overflow transform decision' do
    compiled = compile(
      feature: :captain_agent,
      runtime_preferences: {
        openrouter_allowed_plugins: ['context_compression', 'openrouter:web_search', 'apply_patch']
      },
      base_params: {
        plugins: [
          { id: 'context_compression', mode: 'emergency' },
          { id: 'openrouter:web_search' },
          { id: 'apply_patch' },
          { id: 'web' }
        ]
      }
    )

    expect(compiled.params).not_to include(:plugins)
  end

  it 'adds context compression only when the request exceeds the soft context limit' do
    allow(Llm::Models).to receive(:model_config)
      .with('moonshotai/kimi-k2.6', account: nil)
      .and_return({ 'context_length' => 100 })
    allow(Llm::EventBus).to receive(:publish).and_call_original

    compiled = compile(
      feature: :captain_agent,
      messages: [{ role: 'user', content: 'x' * 360 }],
      base_params: { plugins: [{ id: 'context_compression', mode: 'caller_override' }] }
    )

    expect(compiled.params[:plugins]).to contain_exactly(id: 'context-compression', mode: 'overflow_only')
    expect(compiled.metadata).to include(
      openrouter_context_transform_status: 'applied',
      openrouter_context_transform_policy: 'overflow_only',
      openrouter_context_transform_reason: 'estimated_tokens_exceed_soft_context_limit',
      openrouter_context_estimated_tokens: 90,
      openrouter_context_limit: 100,
      openrouter_context_soft_limit: 85
    )
    expect(Llm::EventBus).to have_received(:publish).with(
      'context_transform.applied',
      hash_including(
        feature: 'captain_agent',
        model: 'moonshotai/kimi-k2.6',
        status: 'applied',
        openrouter_context_transform_reason: 'estimated_tokens_exceed_soft_context_limit'
      )
    )
  end

  it 'disables OpenRouter default context compression for small non-overflow contexts' do
    allow(Llm::Models).to receive(:model_config)
      .with('moonshotai/kimi-k2.6', account: nil)
      .and_return({ 'context_length' => 8_192 })

    compiled = compile(
      feature: :captain_agent,
      messages: [{ role: 'user', content: 'short prompt' }]
    )

    expect(compiled.params[:plugins]).to contain_exactly(id: 'context-compression', enabled: false)
    expect(compiled.metadata).to include(
      openrouter_context_transform_status: 'disabled_default',
      openrouter_context_transform_reason: 'prevent_hidden_openrouter_default_for_small_context',
      openrouter_context_limit: 8_192
    )
  end

  it 'does not let read-only feature runtime preferences enable plugins outside feature policy' do
    compiled = compile(
      feature: :editor,
      runtime_preferences: { openrouter_allowed_plugins: ['context_compression'] },
      base_params: { plugins: [{ id: 'context_compression' }] }
    )

    expect(compiled.params).not_to include(:plugins)
  end

  it 'compiles only feature-allowed OpenRouter server tools and strips raw base tools' do
    compiled = compile(
      feature: :captain_agent,
      server_tools: [{ id: 'datetime' }, { id: 'openrouter:web_search' }, { id: 'apply_patch' }],
      base_params: { tools: [{ id: 'apply_patch' }] }
    )

    expect(compiled.params[:tools]).to contain_exactly(type: 'openrouter:datetime')
    expect(compiled.metadata[:openrouter_server_tools]).to eq(['openrouter:datetime'])
  end

  it 'keeps OpenRouter server tools separate from RubyLLM function tools for tool flows' do
    compiled = compile(
      feature: :captain_agent,
      tools: true,
      server_tools: [{ type: 'openrouter:datetime' }]
    )

    expect(compiled.params).not_to include(:tools)
    expect(compiled.params[Llm::OpenRouterServerToolsPatch::SERVER_TOOLS_PARAM]).to contain_exactly(type: 'openrouter:datetime')
    expect(compiled.metadata[:openrouter_server_tools]).to eq(['openrouter:datetime'])
  end

  it 'adds official OpenRouter attribution headers to compiled chat requests' do
    compiled = compile(feature: :captain_agent)
    referer = Llm::OpenRouterHeaders.attribution_headers['HTTP-Referer']

    expect(compiled.headers).to include(
      'HTTP-Referer' => referer,
      'X-OpenRouter-Title' => 'OneLink',
      'X-OpenRouter-Categories' => 'personal-agent,general-chat'
    )
    expect(compiled.metadata).to include(
      openrouter_attribution: 'enabled',
      openrouter_app_referer: referer,
      openrouter_app_title: 'OneLink'
    )
  end

  it 'disables OpenRouter response caching under enforced workspace ZDR even if runtime requests zdr: false' do
    default_zdr = compile(feature: :editor, request_options: { openrouter_response_cache_ttl: 120 })
    runtime_override_attempt = compile(
      feature: :editor,
      runtime_preferences: { openrouter_zdr: false },
      request_options: { openrouter_response_cache_ttl: 120 }
    )
    captain = compile(
      feature: :captain_agent,
      runtime_preferences: { openrouter_cache_policy: 'read_only' },
      request_options: { openrouter_response_cache: true }
    )

    expect(default_zdr.headers).not_to include('X-OpenRouter-Cache')
    expect(default_zdr.metadata).to include(openrouter_response_cache: 'disabled', openrouter_response_cache_reason: 'zdr_required')
    expect(runtime_override_attempt.headers).not_to include('X-OpenRouter-Cache')
    expect(runtime_override_attempt.metadata).to include(openrouter_response_cache: 'disabled', openrouter_response_cache_reason: 'zdr_required')
    expect(captain.headers).not_to include('X-OpenRouter-Cache')
    expect(captain.metadata).to include(openrouter_cache_policy: 'session', openrouter_response_cache_reason: 'policy_session')
  end

  it 'enables OpenRouter response caching only when workspace policy does not enforce ZDR and profile is read_only' do
    sensitive = compile(feature: :editor, privacy_profile: 'sensitive', request_options: { openrouter_response_cache: true })
    non_zdr_policy = Llm::OpenRouterWorkspacePolicy::Policy.new(
      privacy_profile: 'standard',
      provider_preferences: { data_collection: 'deny', zdr: false, allow_fallbacks: true }.freeze
    )
    allow(Llm::OpenRouterWorkspacePolicy).to receive(:resolve).and_return(non_zdr_policy)
    non_zdr_compiled = compile(
      feature: :editor,
      runtime_preferences: { openrouter_zdr: false },
      request_options: { openrouter_response_cache_ttl: 120 }
    )

    expect(sensitive.headers).not_to include('X-OpenRouter-Cache')
    expect(sensitive.metadata).to include(openrouter_privacy_profile: 'sensitive', openrouter_response_cache_reason: 'privacy_sensitive')
    expect(non_zdr_compiled.headers).to include('X-OpenRouter-Cache' => 'true', 'X-OpenRouter-Cache-TTL' => '120')
    expect(non_zdr_compiled.metadata).to include(openrouter_response_cache: 'enabled', openrouter_response_cache_ttl: 120)
  end

  it 'compiles service tiers only from feature policy and strips raw caller tiers' do
    compiled = compile(
      feature: :editor,
      runtime_preferences: { openrouter_service_tier: 'priority' },
      base_params: { service_tier: 'priority' }
    )

    expect(compiled.params[:service_tier]).to eq('flex')
  end

  it 'emits prompt_cache_key for session-cached OpenAI models and preserves ZDR' do
    compiled = compile(
      feature: :captain_agent,
      model: 'openai/gpt-6-luna',
      session_cache_key: 'llm:captain_agent:74:assistant_12'
    )
    scoped = compile(
      feature: :captain_agent,
      model: 'openai/gpt-6-luna',
      session_cache_key: 'llm:captain_agent:74:assistant_12',
      request_options: { prompt_cache_key_scope: 'shadow' }
    )
    long_key = compile(
      feature: :captain_agent,
      model: 'openai/gpt-6-luna',
      session_cache_key: "llm:captain_agent:74:#{'a' * 80}"
    )

    expect(compiled.params[:prompt_cache_key]).to eq('llm:captain_agent:74:assistant_12')
    expect(compiled.params[:provider]).to include(zdr: true, data_collection: 'deny')
    expect(compiled.metadata[:openrouter_prompt_cache_key_enabled]).to be(true)
    expect(scoped.params[:prompt_cache_key]).to eq('llm:captain_agent:74:assistant_12:shadow')
    expect(long_key.params[:prompt_cache_key].length).to eq(64)
  end

  it 'omits prompt_cache_key when disabled, non-OpenAI, or mixed-vendor fallback models are configured' do
    disabled = compile(
      feature: :captain_agent,
      model: 'openai/gpt-6-luna',
      session_cache_key: 'llm:captain_agent:74:assistant_12',
      runtime_preferences: { cache_policy: 'disabled' }
    )
    kill_switched = compile(
      feature: :captain_agent,
      model: 'openai/gpt-6-luna',
      session_cache_key: 'llm:captain_agent:74:assistant_12',
      runtime_preferences: { openrouter_prompt_cache_key: false }
    )
    non_openai = compile(
      feature: :captain_agent,
      model: 'moonshotai/kimi-k2.6',
      session_cache_key: 'llm:captain_agent:74:assistant_12'
    )
    mixed_fallback = compile(
      feature: :captain_agent,
      model: 'openai/gpt-5.4-mini',
      models: %w[openai/gpt-5.4-mini moonshotai/kimi-k2.6],
      session_cache_key: 'llm:captain_agent:74:assistant_12'
    )

    expect(disabled.params).not_to have_key(:prompt_cache_key)
    expect(kill_switched.params).not_to have_key(:prompt_cache_key)
    expect(non_openai.params).not_to have_key(:prompt_cache_key)
    expect(mixed_fallback.params).not_to have_key(:prompt_cache_key)
  end

  it 'strips caller-supplied prompt_cache_key when an explicit kill-switch is enabled' do
    pref_disabled = compile(
      feature: :captain_agent,
      model: 'openai/gpt-6-luna',
      session_cache_key: 'llm:captain_agent:74:assistant_12',
      runtime_preferences: { openrouter_prompt_cache_key: false },
      base_params: { prompt_cache_key: 'caller-supplied-key' }
    )
    option_disabled = compile(
      feature: :captain_agent,
      model: 'openai/gpt-6-luna',
      session_cache_key: 'llm:captain_agent:74:assistant_12',
      request_options: { prompt_cache_key: false },
      base_params: { 'prompt_cache_key' => 'caller-supplied-key' }
    )

    expect(pref_disabled.params).not_to have_key(:prompt_cache_key)
    expect(pref_disabled.params).not_to have_key('prompt_cache_key')
    expect(pref_disabled.metadata[:openrouter_prompt_cache_key_enabled]).to be_nil
    expect(option_disabled.params).not_to have_key(:prompt_cache_key)
    expect(option_disabled.params).not_to have_key('prompt_cache_key')
    expect(option_disabled.metadata[:openrouter_prompt_cache_key_enabled]).to be_nil
  end

  it 'keeps single-model DeepSeek routing across copilot and :nitro and rejects incompatible caller provider_only (H1, H5)' do
    copilot = compile(feature: :copilot, model: 'deepseek/deepseek-v4.1-flash-1017', has_tools: true)
    nitro = compile(feature: :captain_agent, model: 'deepseek/deepseek-v4.1-flash-1017:nitro', has_tools: true)

    expect(copilot.params[:models]).to eq(%w[deepseek/deepseek-v4.1-flash-1017])
    expect(copilot.params.dig(:provider, :only)).to eq(%w[pearl-research/fp4 cohere/fp8 sail-research/fp4])
    expect(nitro.params[:models]).to eq(%w[deepseek/deepseek-v4.1-flash-1017:nitro])
    expect(nitro.params.dig(:provider, :only)).to eq(%w[pearl-research/fp4 cohere/fp8 sail-research/fp4])

    expect do
      compile(
        feature: :captain_agent,
        model: 'deepseek/deepseek-v4.1-flash-1017',
        base_params: { provider: { only: %w[openai] } },
        trusted_provider_params: true
      )
    end.to raise_error(Llm::OpenRouterRoutingProfile::IncompatibleProviderConstraintError)

    expect do
      compile(
        feature: :captain_agent,
        model: 'deepseek/deepseek-v4.1-flash-1017',
        runtime_preferences: { openrouter_provider_only: %w[openai] }
      )
    end.to raise_error(Llm::OpenRouterRoutingProfile::IncompatibleProviderConstraintError)
  end

  it 'strips caller model overrides on pinned DeepSeek and Luna routes while rejecting retired base models (H1, H5)' do
    ds = compile(
      feature: :captain_agent,
      model: 'deepseek/deepseek-v4.1-flash-1017',
      base_params: { 'model' => 'openai/gpt-5.4-mini', 'models' => %w[openai/gpt-5.4-mini] }
    )
    luna = compile(
      feature: :captain_agent,
      model: 'openai/gpt-6-luna',
      runtime_preferences: { openrouter_allow_fallbacks: false },
      base_params: { model: 'openai/gpt-5.4-mini' }
    )

    expect(ds.params).not_to include(:model, 'model', 'models')
    expect(ds.params[:models]).to eq(%w[deepseek/deepseek-v4.1-flash-1017])
    expect(luna.params).not_to include(:model, 'model')
    expect(luna.params.dig(:provider, :allow_fallbacks)).to be(false)
    expect do
      compile(feature: :captain_agent, model: 'deepseek/deepseek-v4.1-flash-1017', base_params: { 'model' => 'openai/gpt-oss-20b' })
    end.to raise_error(RubyLLM::ConfigurationError, /retired/)

    retired_variants = [{ model: ['gpt-oss-20b'] }, { 'model' => ['gpt-oss-20b'] }]
    %w[deepseek/deepseek-v4.1-flash-1017 openai/gpt-6-luna].each do |route_model|
      retired_variants.each do |retired_params|
        expect do
          compile(feature: :captain_agent, model: route_model, base_params: retired_params)
        end.to raise_error(RubyLLM::ConfigurationError, /retired/)
      end
    end
  end
end

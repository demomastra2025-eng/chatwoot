# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Llm::OpenRouterServerToolsPatch do
  let(:provider_class) do
    Class.new do
      prepend Llm::OpenRouterServerToolsPatch

      attr_reader :payload, :headers

      def initialize
        @connection = :fake_connection
      end

      def maybe_normalize_temperature(temperature, _model)
        temperature
      end

      def render_payload(_messages, **options)
        {
          model: options[:model],
          stream: options[:stream],
          temperature: options[:temperature],
          tools: options[:tools],
          schema: options[:schema],
          thinking: options[:thinking],
          tool_prefs: options[:tool_prefs]
        }.compact
      end

      def complete(messages, tools:, temperature:, model:, params: {}, headers: {}, schema: nil, thinking: nil, tool_prefs: nil, &)
        payload = render_payload(
          messages,
          tools: tools,
          temperature: maybe_normalize_temperature(temperature, model),
          model: model,
          stream: block_given?,
          schema: schema,
          thinking: thinking,
          tool_prefs: tool_prefs
        ).merge(params)
        block_given? ? stream_response(@connection, payload, headers, &) : sync_response(@connection, payload, headers)
      end

      def sync_response(_connection, payload, headers)
        @payload = payload
        @headers = headers
        :sync_response
      end

      def stream_response(_connection, payload, headers)
        @payload = payload
        @headers = headers
        yield :chunk
        :stream_response
      end
    end
  end

  let(:server_tools) { [{ type: 'openrouter:datetime' }] }
  let(:function_tools) { [{ type: 'function', function: { name: 'lookup_deal' } }] }
  let(:params) do
    {
      described_class::SERVER_TOOLS_PARAM => server_tools,
      :max_tokens => 250
    }
  end

  it 'adds OpenRouter server tools to sync payload without leaking the sentinel param' do
    provider = provider_class.new

    result = provider.complete(
      [],
      tools: function_tools,
      temperature: 0.2,
      model: 'openai/gpt-5.4-mini',
      params: params,
      headers: { 'HTTP-Referer' => 'https://one-link.kz' }
    )

    expect(result).to eq(:sync_response)
    expect(provider.payload[:tools]).to eq(function_tools + server_tools)
    expect(provider.payload).to include(max_tokens: 250)
    expect(provider.payload).not_to include(described_class::SERVER_TOOLS_PARAM)
    expect(provider.headers).to include('HTTP-Referer' => 'https://one-link.kz')
  end

  it 'omits temperature and removes the internal sentinel without server tools' do
    provider = provider_class.new

    result = provider.complete(
      [],
      tools: function_tools,
      temperature: 1.0,
      model: 'openai/gpt-5.4',
      params: {
        described_class::OMIT_TEMPERATURE_PARAM => true,
        :max_tokens => 250
      },
      headers: {}
    )

    expect(result).to eq(:sync_response)
    expect(provider.payload).not_to include(:temperature)
    expect(provider.payload).not_to include(described_class::OMIT_TEMPERATURE_PARAM)
    expect(provider.payload).to include(max_tokens: 250)
  end

  it 'adds OpenRouter server tools to streaming payload' do
    provider = provider_class.new
    chunks = []

    result = provider.complete(
      [],
      tools: function_tools,
      temperature: 0.2,
      model: 'openai/gpt-5.4-mini',
      params: params,
      headers: {}
    ) { |chunk| chunks << chunk }

    expect(result).to eq(:stream_response)
    expect(chunks).to eq([:chunk])
    expect(provider.payload[:stream]).to be(true)
    expect(provider.payload[:tools]).to eq(function_tools + server_tools)
  end

  it 'carries the unknown-model capability omission through the compiler and final wire without RubyLLM default temperature' do
    model = 'unverified/model'
    allow(Llm::Models).to receive(:model_config).with(model, account: nil).and_return({})
    allow(RubyLLM.models).to receive(:find).with(model).and_return(nil)
    options = Llm::ModelParameters.for(model).compile(temperature: 0.7, thinking: { effort: 'high' }, params: { top_p: 0.5 })
    compiled = Llm::OpenRouterRequestCompiler.call(model: model, base_params: options.fetch(:params), feature: 'captain_agent')
    provider = provider_class.new
    provider.complete([], tools: [], temperature: 0.7, model: model, params: compiled.params, thinking: options[:thinking])

    expect(provider.payload).not_to include(:temperature, :thinking, :top_p, described_class::OMIT_TEMPERATURE_PARAM)
  end

  context 'when disabling optional provider reasoning requires enabled:false instead of effort:none' do
    let(:config) do
      { 'provider' => 'openrouter', 'supported_parameters' => ['reasoning'],
        'reasoning' => { 'supported_efforts' => %w[max high medium low], 'mandatory' => false } }
    end

    before do
      allow(Llm::Models).to receive(:model_config).with('vendor/optional', account: nil).and_return(config)
    end

    [false, true].each do |with_server_tools|
      it "sends an unambiguous off flag without mutating saved params (server tools: #{with_server_tools})" do
        original = { 'reasoning' => { 'effort' => 'max', 'enabled' => true }, :reasoning_effort => 'max' }
        original[described_class::SERVER_TOOLS_PARAM] = server_tools if with_server_tools
        snapshot = original.deep_dup
        provider = provider_class.new

        provider.complete([], tools: function_tools, temperature: nil, model: 'vendor/optional',
                              params: original, thinking: Struct.new(:effort).new('none'))

        expect(provider.payload).to include(reasoning: { enabled: false })
        expect(provider.payload).not_to include(:thinking, 'reasoning', :reasoning_effort, 'reasoning_effort')
        expect(original).to eq(snapshot)
      end
    end

    it 'keeps a supported nonzero reasoning effort unchanged' do
      thinking = Struct.new(:effort).new('low')
      provider = provider_class.new
      provider.complete([], tools: function_tools, temperature: nil, model: 'vendor/optional', thinking: thinking)
      expect(provider.payload[:thinking]).to equal(thinking)
      expect(provider.payload).not_to include(:reasoning)
    end
  end

  context 'when accumulating and recording streamed SSE tool_calls (R11 HIGH 1 & HIGH 2)' do
    let(:stream_provider_class) do
      Class.new do
        prepend Llm::OpenRouterServerToolsPatch

        def stream_response(_connection, events, _headers = {})
          accumulator = RubyLLM::StreamAccumulator.new
          events.each do |data|
            chunk = build_chunk(data)
            accumulator.add(chunk)
            yield chunk if block_given?
          end
          accumulator.to_message(nil)
        end

        def build_chunk(_data)
          RubyLLM::Chunk.new(role: :assistant, content: nil)
        end
      end
    end

    def sse_tool_event(tool_calls, finish_reason: nil)
      choice = { 'delta' => { 'tool_calls' => tool_calls } }
      choice['finish_reason'] = finish_reason if finish_reason
      { 'choices' => [choice] }
    end

    def run_stream_events(events)
      stream_provider_class.new.stream_response(:conn, events)
    end

    it 'excludes reserved and seen slots before matching unindexed deltas across 2-index and 3-index permutations (HIGH 1)' do
      open_two = [
        { 'index' => 0, 'id' => '', 'function' => { 'name' => 'create_task', 'arguments' => '{"title":' } },
        { 'index' => 1, 'id' => '', 'function' => { 'name' => 'create_task', 'arguments' => '{"title":' } }
      ]
      fin_two = [
        { 'id' => 'one', 'function' => { 'arguments' => '"action-one"}' } },
        { 'index' => 0, 'id' => 'zero', 'function' => { 'arguments' => '"action-zero"}' } }
      ]
      fin_two.permutation.each do |order|
        msg = run_stream_events([sse_tool_event(open_two), sse_tool_event(order, finish_reason: 'tool_calls')])
        expect(msg.tool_calls.keys).to eq(%w[zero one])
        expect(msg.tool_calls.values.map(&:arguments)).to eq([{ 'title' => 'action-zero' }, { 'title' => 'action-one' }])
        expect(described_class.provider_stop_info(msg)[:tool_calls].pluck(:id)).to eq(%w[zero one])
      end

      open_three = [0, 2, 10].map { |i| { 'index' => i, 'id' => '', 'function' => { 'name' => 'create_task', 'arguments' => '{"title":' } } }
      fin_three = [
        { 'index' => 0, 'id' => 'zero', 'function' => { 'arguments' => '"a0"}' } },
        { 'index' => 2, 'id' => 'two', 'function' => { 'arguments' => '"a2"}' } },
        { 'id' => 'ten', 'function' => { 'arguments' => '"a10"}' } }
      ]
      fin_three.permutation.each do |order|
        msg = run_stream_events([sse_tool_event(open_three), sse_tool_event(order, finish_reason: 'tool_calls')])
        expect(msg.tool_calls.keys).to eq(%w[zero two ten])
        expect(msg.tool_calls.values.map(&:arguments)).to eq([{ 'title' => 'a0' }, { 'title' => 'a2' }, { 'title' => 'a10' }])
        expect(described_class.provider_stop_info(msg)[:tool_calls].pluck(:id)).to eq(%w[zero two ten])
      end
    end

    it 'handles unindexed continuation without ID and new index opened in the same SSE event (HIGH 1)' do
      open_two = [
        { 'index' => 0, 'id' => '', 'function' => { 'name' => 'create_task', 'arguments' => '{"title":' } },
        { 'index' => 1, 'id' => '', 'function' => { 'name' => 'create_task', 'arguments' => '{"title":' } }
      ]
      event_deltas = [
        { 'index' => 0, 'id' => 'zero', 'function' => { 'arguments' => '"a0"}' } },
        { 'index' => 2, 'id' => '', 'function' => { 'name' => 'create_task', 'arguments' => '{"title":"a2"}' } },
        { 'id' => '', 'function' => { 'arguments' => '"a1"}' } }
      ]
      late_ids = [
        { 'index' => 1, 'id' => 'one', 'function' => { 'arguments' => '' } },
        { 'index' => 2, 'id' => 'two', 'function' => { 'arguments' => '' } }
      ]
      event_deltas.permutation.each do |order|
        msg = run_stream_events([sse_tool_event(open_two), sse_tool_event(order), sse_tool_event(late_ids, finish_reason: 'tool_calls')])
        expect(msg.tool_calls.keys).to eq(%w[zero one two])
        expect(msg.tool_calls.values.map(&:arguments)).to eq([{ 'title' => 'a0' }, { 'title' => 'a1' }, { 'title' => 'a2' }])
        expect(described_class.provider_stop_info(msg)[:tool_calls].pluck(:id)).to eq(%w[zero one two])
      end
    end

    it 'binds late explicit index to an open unindexed call with the same ID while keeping bound-index conflicts (HIGH 2)' do
      msg = run_stream_events([
                                sse_tool_event([{ 'id' => 'zero', 'function' => { 'name' => 'create_task', 'arguments' => '{"title":' } }]),
                                sse_tool_event([{ 'index' => 0, 'id' => 'zero', 'function' => { 'arguments' => '"action-' } }]),
                                sse_tool_event([{ 'index' => 0, 'function' => { 'arguments' => 'zero"}' } }], finish_reason: 'tool_calls')
                              ])
      expect(msg.tool_calls.keys).to eq(['zero'])
      expect(msg.tool_calls['zero'].name).to eq('create_task')
      expect(msg.tool_calls['zero'].arguments).to eq({ 'title' => 'action-zero' })
      expect(described_class.provider_stop_info(msg)[:tool_calls]).to eq([{ id: 'zero', name: 'create_task' }])

      conflict_cases = [
        [
          sse_tool_event([{ 'index' => 0, 'id' => 'zero', 'function' => { 'name' => 'create_task', 'arguments' => '{"title":"a"}' } }]),
          sse_tool_event([{ 'index' => 1, 'id' => 'zero', 'function' => { 'name' => 'create_task', 'arguments' => '{"title":"b"}' } }])
        ],
        [
          sse_tool_event([{ 'id' => 'zero', 'function' => { 'name' => 'create_task', 'arguments' => '{"title":' } }]),
          sse_tool_event([{ 'index' => 0, 'id' => 'zero', 'function' => { 'arguments' => '"a"}' } }]),
          sse_tool_event([{ 'index' => 1, 'id' => 'zero', 'function' => { 'name' => 'create_task', 'arguments' => '{"title":"b"}' } }])
        ],
        [
          sse_tool_event([
                           { 'id' => 'zero', 'function' => { 'name' => 'create_task', 'arguments' => '{"title":"a"}' } },
                           { 'index' => 0, 'id' => 'zero', 'function' => { 'name' => 'create_task', 'arguments' => '{"title":"b"}' } }
                         ])
        ]
      ]
      conflict_cases.each do |events|
        conflict_msg = run_stream_events(events)
        expect(described_class.provider_stop_info(conflict_msg)[:tool_calls].pluck(:id)).to eq(%w[zero zero])
        expect(Llm::StructuredOutputTool.batch_violation_error(conflict_msg)).to eq(Llm::StructuredOutputTool::DUPLICATE_ID_BATCH_ERROR)
      end
    end

    it 'reserves known unindexed IDs before anonymous continuations across permutations (R12 HIGH 1)' do
      [[0, 1], [0, nil], [nil, 1], [nil, nil]].each do |task_idx, search_idx|
        open_calls = [
          { 'index' => task_idx, 'id' => 'call_task', 'function' => { 'name' => 'create_task', 'arguments' => '{"title":' } }.compact,
          { 'index' => search_idx, 'id' => 'call_search', 'function' => { 'name' => 'search_slots', 'arguments' => '{"query":' } }.compact
        ]
        follow = [
          { 'function' => { 'arguments' => '"Fix"}' } },
          { 'id' => 'call_search', 'function' => { 'arguments' => '"10:00"}' } }
        ]
        follow.permutation.each do |order|
          msg = run_stream_events([sse_tool_event(open_calls), sse_tool_event(order, finish_reason: 'tool_calls')])
          expect(msg.tool_calls.keys).to contain_exactly('call_task', 'call_search')
          expect(msg.tool_calls['call_task'].arguments).to eq({ 'title' => 'Fix' })
          expect(msg.tool_calls['call_search'].arguments).to eq({ 'query' => '10:00' })
          expect(described_class.provider_stop_info(msg)[:tool_calls].pluck(:id)).to contain_exactly('call_task', 'call_search')
        end
      end
    end

    it 'filters provisional blank-ID slots by compatible tool name before uniqueness for new IDs (R12 HIGH 1)' do
      [[0, 1], [nil, nil]].each do |task_idx, search_idx|
        open_calls = [
          { 'index' => task_idx, 'id' => '', 'function' => { 'name' => 'create_task', 'arguments' => '{"title":' } }.compact,
          { 'index' => search_idx, 'id' => '', 'function' => { 'name' => 'search_slots', 'arguments' => '{"query":' } }.compact
        ]
        follow = [
          { 'id' => 'call_task', 'function' => { 'name' => 'create_task', 'arguments' => '"Fix"}' } },
          { 'id' => 'call_search', 'function' => { 'name' => 'search_slots', 'arguments' => '"10:00"}' } }
        ]
        follow.permutation.each do |order|
          msg = run_stream_events([sse_tool_event(open_calls), sse_tool_event(order, finish_reason: 'tool_calls')])
          expect(msg.tool_calls.keys).to eq(%w[call_task call_search])
          expect(msg.tool_calls['call_task'].arguments).to eq({ 'title' => 'Fix' })
          expect(msg.tool_calls['call_search'].arguments).to eq({ 'query' => '10:00' })
          expect(described_class.provider_stop_info(msg)[:tool_calls]).to eq(
            [{ id: 'call_task', name: 'create_task' }, { id: 'call_search', name: 'search_slots' }]
          )
        end
      end
    end

    it 'binds a new index one event before repeated ID while preserving bound-index conflict rejection (R12 HIGH 2)' do
      [[0, 0], [0, nil], [2, 2], [2, nil]].each do |mid_idx, tail_idx|
        tail = { 'id' => 'call_task', 'function' => { 'arguments' => ' bug"}' } }
        tail['index'] = tail_idx unless tail_idx.nil?
        msg = run_stream_events([
                                  sse_tool_event([{ 'id' => 'call_task', 'function' => { 'name' => 'create_task', 'arguments' => '{"title":' } }]),
                                  sse_tool_event([{ 'index' => mid_idx, 'function' => { 'arguments' => '"Fix' } }]),
                                  sse_tool_event([tail], finish_reason: 'tool_calls')
                                ])
        expect(msg.tool_calls.keys).to eq(['call_task'])
        expect(msg.tool_calls['call_task'].arguments).to eq({ 'title' => 'Fix bug' })
        expect(described_class.provider_stop_info(msg)[:tool_calls]).to eq([{ id: 'call_task', name: 'create_task' }])
      end

      conflict_events = [
        sse_tool_event([{ 'id' => 'call_task', 'function' => { 'name' => 'create_task', 'arguments' => '{"title":' } }]),
        sse_tool_event([{ 'index' => 0, 'function' => { 'arguments' => '"Fix"}' } }]),
        sse_tool_event([{ 'index' => 1, 'id' => 'call_task', 'function' => { 'name' => 'create_task', 'arguments' => '{"title":"dup"}' } }])
      ]
      conflict_msg = run_stream_events(conflict_events)
      expect(described_class.provider_stop_info(conflict_msg)[:tool_calls].pluck(:id)).to eq(%w[call_task call_task])
      expect(Llm::StructuredOutputTool.batch_violation_error(conflict_msg)).to eq(Llm::StructuredOutputTool::DUPLICATE_ID_BATCH_ERROR)
    end

    it 'reserves unique normalized tool-name matches before anonymous tails in the same SSE event (R13 HIGH 1)' do
      open_known = [
        { 'id' => 'call_task', 'function' => { 'name' => 'create_task', 'arguments' => '{"title":' } },
        { 'id' => 'call_search', 'function' => { 'name' => 'search_slots', 'arguments' => '{"query":' } }
      ]
      [0, 1, nil].each do |new_idx|
        follow = [
          { 'function' => { 'arguments' => '"Fix"}' } },
          { 'index' => new_idx, 'function' => { 'name' => ' search_slots ', 'arguments' => '"10:00"}' } }.compact
        ]
        follow.permutation.each do |order|
          msg = run_stream_events([sse_tool_event(open_known), sse_tool_event(order, finish_reason: 'tool_calls')])
          expect(msg.tool_calls.keys).to contain_exactly('call_task', 'call_search')
          expect(msg.tool_calls['call_task'].arguments).to eq({ 'title' => 'Fix' })
          expect(msg.tool_calls['call_search'].arguments).to eq({ 'query' => '10:00' })
          expect(described_class.provider_stop_info(msg)[:tool_calls]).to contain_exactly(
            { id: 'call_task', name: 'create_task' }, { id: 'call_search', name: 'search_slots' }
          )
        end
      end

      open_prov = [
        { 'id' => '', 'function' => { 'name' => 'create_task', 'arguments' => '{"title":' } },
        { 'id' => '', 'function' => { 'name' => 'search_slots', 'arguments' => '{"query":' } }
      ]
      prov_follow = [
        { 'id' => 'call_task', 'function' => { 'arguments' => '"Fix"}' } },
        { 'id' => 'call_search', 'function' => { 'name' => 'search_slots', 'arguments' => '"10:00"}' } }
      ]
      prov_follow.permutation.each do |order|
        msg = run_stream_events([sse_tool_event(open_prov), sse_tool_event(order, finish_reason: 'tool_calls')])
        expect(msg.tool_calls.keys).to contain_exactly('call_task', 'call_search')
        expect(msg.tool_calls['call_task'].arguments).to eq({ 'title' => 'Fix' })
        expect(msg.tool_calls['call_search'].arguments).to eq({ 'query' => '10:00' })
      end
    end

    it 'opens a new slot when a new index starts a second call after a completed unindexed JSON call (R13 HIGH 2)' do
      [0, 1].each do |new_idx|
        msg = run_stream_events([
                                  sse_tool_event([{ 'id' => 'task_a',
                                                    'function' => { 'name' => 'create_task', 'arguments' => '{"title":"action-zero"}' } }]),
                                  sse_tool_event([{ 'index' => new_idx, 'id' => '',
                                                    'function' => { 'name' => 'create_task', 'arguments' => '{"title":' } }]),
                                  sse_tool_event([{ 'index' => new_idx, 'id' => 'task_b', 'function' => { 'arguments' => '"action-one"}' } }],
                                                 finish_reason: 'tool_calls')
                                ])
        expect(msg.tool_calls.keys).to contain_exactly('task_a', 'task_b')
        expect(msg.tool_calls['task_a'].arguments).to eq({ 'title' => 'action-zero' })
        expect(msg.tool_calls['task_b'].arguments).to eq({ 'title' => 'action-one' })
        expect(described_class.provider_stop_info(msg)[:tool_calls]).to contain_exactly(
          { id: 'task_a', name: 'create_task' }, { id: 'task_b', name: 'create_task' }
        )
      end

      # Provisional slot with completed JSON still accepts late ID + index when incoming arguments are blank
      late_id_msg = run_stream_events([
                                        sse_tool_event([{ 'id' => '',
                                                          'function' => { 'name' => 'create_task', 'arguments' => '{"title":"action-zero"}' } }]),
                                        sse_tool_event([{ 'index' => 0, 'id' => 'task_a', 'function' => { 'arguments' => '' } }],
                                                       finish_reason: 'tool_calls')
                                      ])
      expect(late_id_msg.tool_calls.keys).to eq(['task_a'])
      expect(late_id_msg.tool_calls['task_a'].arguments).to eq({ 'title' => 'action-zero' })
    end

    it 'reconciles an empty indexed placeholder back onto a completed unindexed call when ID confirms it (R14 HIGH 1)' do
      ev2_names = ['create_task', ' create_task ', '', nil]
      [0, 1].each do |idx|
        ev2_names.each do |ev2_name|
          known_msg = run_stream_events([
                                          sse_tool_event([{ 'id' => 'task_a',
                                                            'function' => { 'name' => 'create_task', 'arguments' => '{"title":"action-zero"}' } }]),
                                          sse_tool_event([{ 'index' => idx, 'id' => '',
                                                            'function' => { 'name' => ev2_name, 'arguments' => '' }.compact }]),
                                          sse_tool_event([{ 'index' => idx, 'id' => 'task_a',
                                                            'function' => { 'name' => 'create_task', 'arguments' => '' } }],
                                                         finish_reason: 'tool_calls')
                                        ])
          expect([known_msg.tool_calls.keys, known_msg.tool_calls['task_a']&.arguments,
                  described_class.provider_stop_info(known_msg)[:tool_calls],
                  Llm::StructuredOutputTool.batch_violation_error(known_msg)]).to eq(
                    [['task_a'], { 'title' => 'action-zero' }, [{ id: 'task_a', name: 'create_task' }], nil]
                  )
        end
      end

      late_msg = run_stream_events([
                                     sse_tool_event([{ 'id' => '',
                                                       'function' => { 'name' => 'create_task', 'arguments' => '{"title":"action-zero"}' } }]),
                                     sse_tool_event([{ 'index' => 0, 'id' => nil, 'function' => { 'name' => '', 'arguments' => '' } }]),
                                     sse_tool_event([{ 'index' => 0, 'id' => 'task_a',
                                                       'function' => { 'name' => 'create_task', 'arguments' => '' } }],
                                                    finish_reason: 'tool_calls')
                                   ])
      expect([late_msg.tool_calls.keys, late_msg.tool_calls['task_a']&.arguments,
              described_class.provider_stop_info(late_msg)[:tool_calls]]).to eq(
                [['task_a'], { 'title' => 'action-zero' }, [{ id: 'task_a', name: 'create_task' }]]
              )

      final_msg = run_stream_events([
                                      sse_tool_event([{ 'id' => 'final_1',
                                                        'function' => { 'name' => 'submit_final_response', 'arguments' => '{"response":"Hi"}' } }]),
                                      sse_tool_event([{ 'index' => 0, 'id' => '',
                                                        'function' => { 'name' => 'submit_final_response', 'arguments' => '' } }]),
                                      sse_tool_event([{ 'index' => 0, 'id' => 'final_1', 'function' => { 'arguments' => '' } }],
                                                     finish_reason: 'tool_calls')
                                    ])
      expect([final_msg.tool_calls.keys, final_msg.tool_calls['final_1']&.arguments,
              described_class.provider_stop_info(final_msg)[:tool_calls]]).to eq(
                [['final_1'], { 'response' => 'Hi' }, [{ id: 'final_1', name: 'submit_final_response' }]]
              )
    end

    it 'keeps separate calls for another ID after empty index and rejects duplicate-index ID conflicts (R14 guards)' do
      other_msg = run_stream_events([
                                      sse_tool_event([{ 'id' => 'task_a',
                                                        'function' => { 'name' => 'create_task', 'arguments' => '{"title":"action-zero"}' } }]),
                                      sse_tool_event([{ 'index' => 0, 'id' => '', 'function' => { 'name' => 'create_task', 'arguments' => '' } }]),
                                      sse_tool_event([{ 'index' => 0, 'id' => 'task_b', 'function' => { 'arguments' => '' } }]),
                                      sse_tool_event([{ 'index' => 0, 'function' => { 'arguments' => '{"title":"action-one"}' } }],
                                                     finish_reason: 'tool_calls')
                                    ])
      expect(other_msg.tool_calls.keys).to contain_exactly('task_a', 'task_b')
      expect(other_msg.tool_calls['task_a'].arguments).to eq({ 'title' => 'action-zero' })
      expect(other_msg.tool_calls['task_b'].arguments).to eq({ 'title' => 'action-one' })
      expect(other_msg.tool_calls['task_b'].name).to eq('create_task')

      conflict_indexed = run_stream_events([
                                             sse_tool_event([{ 'index' => 0, 'id' => 'task_a',
                                                               'function' => { 'name' => 'create_task', 'arguments' => '{"title":"A"}' } }]),
                                             sse_tool_event([{ 'index' => 1, 'id' => '',
                                                               'function' => { 'name' => 'create_task', 'arguments' => '' } }]),
                                             sse_tool_event([{ 'index' => 1, 'id' => 'task_a', 'function' => { 'arguments' => '' } }],
                                                            finish_reason: 'tool_calls')
                                           ])
      expect(Llm::StructuredOutputTool.batch_violation_error(conflict_indexed)).to eq(Llm::StructuredOutputTool::DUPLICATE_ID_BATCH_ERROR)

      conflict_args = run_stream_events([
                                          sse_tool_event([{ 'id' => 'task_a',
                                                            'function' => { 'name' => 'create_task', 'arguments' => '{"title":"A"}' } }]),
                                          sse_tool_event([{ 'index' => 0, 'id' => '',
                                                            'function' => { 'name' => 'create_task', 'arguments' => '' } }]),
                                          sse_tool_event([{ 'index' => 0, 'id' => 'task_a', 'function' => { 'arguments' => '{"title":"B"}' } }],
                                                         finish_reason: 'tool_calls')
                                        ])
      expect(Llm::StructuredOutputTool.batch_violation_error(conflict_args)).to eq(Llm::StructuredOutputTool::DUPLICATE_ID_BATCH_ERROR)
    end

    it 'preserves sibling unindexed call when another ID arrives on an empty index in both orderings (R14 HIGH 1)' do
      ev3_items = [
        { 'id' => 'task_a', 'function' => { 'name' => 'create_task', 'arguments' => '' } },
        { 'index' => 0, 'id' => 'task_b', 'function' => { 'name' => 'create_task', 'arguments' => '' } }
      ]
      ev3_items.permutation.each do |order|
        msg = run_stream_events([
                                  sse_tool_event([{ 'id' => '',
                                                    'function' => { 'name' => 'create_task', 'arguments' => '{"title":"action-zero"}' } }]),
                                  sse_tool_event([{ 'index' => 0, 'id' => '', 'function' => { 'name' => 'create_task', 'arguments' => '' } }]),
                                  sse_tool_event(order),
                                  sse_tool_event([{ 'index' => 0,
                                                    'function' => { 'name' => 'create_task', 'arguments' => '{"title":"action-one"}' } }],
                                                 finish_reason: 'tool_calls')
                                ])
        expect(msg.tool_calls.keys).to contain_exactly('task_a', 'task_b')
        expect(msg.tool_calls['task_a'].arguments).to eq({ 'title' => 'action-zero' })
        expect(msg.tool_calls['task_b'].arguments).to eq({ 'title' => 'action-one' })
        expect(described_class.provider_stop_info(msg)[:tool_calls]).to contain_exactly(
          { id: 'task_a', name: 'create_task' }, { id: 'task_b', name: 'create_task' }
        )
        expect(Llm::StructuredOutputTool.batch_violation_error(msg)).to be_nil
      end
    end

    it 'reconciles multiple empty provisional indexes iteratively regardless of ordering (R14 HIGH 2)' do
      ev2_pairs = [
        [{ 'index' => 0, 'id' => '', 'function' => { 'arguments' => '' } },
         { 'index' => 1, 'id' => '', 'function' => { 'name' => 'search_slots', 'arguments' => '' } }]
      ]
      ev3_items = [
        { 'index' => 0, 'id' => 'task_a', 'function' => { 'arguments' => '' } },
        { 'index' => 1, 'id' => 'search_b', 'function' => { 'name' => 'search_slots', 'arguments' => '' } }
      ]
      ev2_pairs.first.permutation.each do |ev2_order|
        ev3_items.permutation.each do |ev3_order|
          msg = run_stream_events([
                                    sse_tool_event([
                                                     { 'function' => { 'name' => 'create_task', 'arguments' => '{"title":"action-zero"}' } },
                                                     { 'function' => { 'name' => 'search_slots', 'arguments' => '{"query":"10:00"}' } }
                                                   ]),
                                    sse_tool_event(ev2_order),
                                    sse_tool_event(ev3_order, finish_reason: 'tool_calls')
                                  ])
          expect(msg.tool_calls.keys).to eq(%w[task_a search_b])
          expect(msg.tool_calls['task_a'].name).to eq('create_task')
          expect(msg.tool_calls['task_a'].arguments).to eq({ 'title' => 'action-zero' })
          expect(msg.tool_calls['search_b'].name).to eq('search_slots')
          expect(msg.tool_calls['search_b'].arguments).to eq({ 'query' => '10:00' })
          expect(described_class.provider_stop_info(msg)[:tool_calls]).to contain_exactly(
            { id: 'task_a', name: 'create_task' }, { id: 'search_b', name: 'search_slots' }
          )
        end
      end
    end

    it 'reconciles late submit_final_response name onto unnamed completed JSON (R14 MEDIUM 1)' do
      ['final_1', ''].each do |initial_id|
        msg = run_stream_events([
                                  sse_tool_event([{ 'id' => initial_id, 'function' => { 'arguments' => '{"response":"Hi"}' } }]),
                                  sse_tool_event([{ 'index' => 0, 'id' => '',
                                                    'function' => { 'name' => 'submit_final_response', 'arguments' => '' } }]),
                                  sse_tool_event([{ 'index' => 0, 'id' => 'final_1', 'function' => { 'arguments' => '' } }],
                                                 finish_reason: 'tool_calls')
                                ])
        expect([msg.tool_calls.keys, msg.tool_calls['final_1']&.name, msg.tool_calls['final_1']&.arguments,
                described_class.provider_stop_info(msg)[:tool_calls]]).to eq(
                  [['final_1'], 'submit_final_response', { 'response' => 'Hi' }, [{ id: 'final_1', name: 'submit_final_response' }]]
                )
      end
    end

    it 'defers contended anonymous JSON until late arguments disambiguate and rejects unresolved contention (R15 HIGH 1)' do
      ev3_orders = [
        [{ 'index' => 0, 'id' => 'task_a' }, { 'id' => 'task_b' }],
        [{ 'id' => 'task_b' }, { 'index' => 0, 'id' => 'task_a' }]
      ]
      ev3_orders.each do |order|
        msg = run_stream_events([
                                  sse_tool_event([{ 'function' => { 'name' => 'create_task', 'arguments' => '{"title":"action-zero"}' } }]),
                                  sse_tool_event([{ 'index' => 0, 'function' => { 'name' => 'create_task' } }]),
                                  sse_tool_event(order),
                                  sse_tool_event([{ 'id' => 'task_b',
                                                    'function' => { 'name' => 'create_task', 'arguments' => '{"title":"action-one"}' } }],
                                                 finish_reason: 'tool_calls')
                                ])
        expect(msg.tool_calls.keys).to contain_exactly('task_a', 'task_b')
        expect(msg.tool_calls['task_a'].arguments).to eq({ 'title' => 'action-zero' })
        expect(msg.tool_calls['task_b'].arguments).to eq({ 'title' => 'action-one' })
        expect(described_class.provider_stop_info(msg)[:ambiguous_tool_calls]).to be_nil
        expect(Llm::StructuredOutputTool.batch_violation_error(msg)).to be_nil
      end

      unresolved = run_stream_events([
                                       sse_tool_event([{ 'function' => { 'name' => 'create_task', 'arguments' => '{"title":"action-zero"}' } }]),
                                       sse_tool_event([{ 'index' => 0, 'function' => { 'name' => 'create_task' } }]),
                                       sse_tool_event([{ 'index' => 0, 'id' => 'task_a' }, { 'id' => 'task_b' }], finish_reason: 'tool_calls')
                                     ])
      expect(described_class.provider_stop_info(unresolved)[:ambiguous_tool_calls]).to be(true)
      expect(Llm::StructuredOutputTool.batch_violation_error(unresolved)).to eq(Llm::StructuredOutputTool::DUPLICATE_ID_BATCH_ERROR)
    end

    it 'resolves large 64-call batches in linear solver work with bounded worst-case runtime (R15 LOW 1)' do
      n = 64
      half = n / 2
      ev1 = (0...n).map { |i| { 'function' => { 'name' => "tool_#{i}", 'arguments' => %({"k":#{i}}) } } }
      ev2 = (0...n).map { |i| i < half ? { 'index' => i, 'function' => { 'name' => "tool_#{i}" } } : { 'index' => i } }
      ev3 = ((half...n).to_a + (0...half).to_a).map { |i| { 'index' => i, 'id' => "call_#{i}" } }

      checks = 0
      allow(Llm::OpenRouterStreamToolMatcher::TargetIndex).to receive(:new).and_wrap_original do |m, *args|
        index = m.call(*args)
        allow(index).to receive(:unique_candidate).and_wrap_original do |orig, *c_args|
          checks += 1
          orig.call(*c_args)
        end
        index
      end

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      msg = run_stream_events([sse_tool_event(ev1), sse_tool_event(ev2), sse_tool_event(ev3, finish_reason: 'tool_calls')])
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

      expect(elapsed).to be < 0.5
      expect(checks).to be <= n * 4
      expect(msg.tool_calls.values.count { |tc| tc.id.start_with?('call_') && tc.arguments.is_a?(Hash) && tc.arguments.key?('k') }).to eq(half)
      expect(described_class.provider_stop_info(msg)[:ambiguous_tool_calls]).to be(true)

      unresolvable_ev1 = (0...n).map { |i| { 'function' => { 'name' => 'shared', 'arguments' => %({"k":#{i}}) } } }
      unresolvable_ev2 = (0...n).map { |i| { 'index' => i, 'function' => { 'name' => 'shared' } } }
      unresolvable_ev3 = (0...n).map { |i| { 'index' => i, 'id' => "u_#{i}" } }
      u_started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      u_checks = 0
      allow(Llm::OpenRouterStreamToolMatcher::TargetIndex).to receive(:new).and_wrap_original do |m, *args|
        index = m.call(*args)
        allow(index).to receive(:unique_candidate).and_wrap_original do |orig, *c_args|
          u_checks += 1
          orig.call(*c_args)
        end
        index
      end
      u_msg = run_stream_events([sse_tool_event(unresolvable_ev1), sse_tool_event(unresolvable_ev2),
                                 sse_tool_event(unresolvable_ev3, finish_reason: 'tool_calls')])
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - u_started).to be < 0.5
      expect(u_checks).to be <= n * 6
      expect(described_class.provider_stop_info(u_msg)[:ambiguous_tool_calls]).to be(true)
    end

    it 'keeps same-event indexed and anonymous tool calls separate across both orders and intermediate empty events (R16 HIGH 1)' do
      empty_sse = { 'choices' => [{ 'delta' => { 'content' => '' }, 'finish_reason' => nil }] }
      ev1_a = { 'index' => 0, 'id' => 'task_a', 'function' => { 'name' => 'create_task', 'arguments' => '' } }
      ev1_b = { 'function' => { 'name' => 'create_task', 'arguments' => '{"title":"action-one"}' } }
      ev2 = sse_tool_event([{ 'index' => 0, 'id' => 'task_a', 'function' => { 'arguments' => '{"title":"action-zero"}' } }])
      late_b_variants = [
        sse_tool_event([{ 'index' => 1, 'id' => 'task_b', 'function' => { 'name' => 'create_task', 'arguments' => '' } }],
                       finish_reason: 'tool_calls'),
        sse_tool_event([{ 'id' => 'task_b', 'function' => { 'name' => 'create_task', 'arguments' => '' } }],
                       finish_reason: 'tool_calls')
      ]
      gap_flags = [false, true]

      [[ev1_a, ev1_b], [ev1_b, ev1_a]].each do |ev1_order|
        late_b_variants.each do |ev3|
          gap_flags.each do |with_gap|
            msg = run_stream_events([sse_tool_event(ev1_order), (empty_sse if with_gap), ev2, ev3].compact)
            expect(msg.tool_calls.transform_values(&:arguments)).to eq(
              'task_a' => { 'title' => 'action-zero' }, 'task_b' => { 'title' => 'action-one' }
            )
            stop = described_class.provider_stop_info(msg)
            expect(stop[:ambiguous_tool_calls]).to be_nil
            expect(stop[:tool_calls].map { it[:id] }).to contain_exactly('task_a', 'task_b')
            expect(Llm::StructuredOutputTool.batch_violation_error(msg)).to be_nil
          end
        end
      end
    end

    it 'keeps same-event indexed and anonymous tool calls separate with split arguments in both orders (R16 HIGH 1)' do
      empty_sse = { 'choices' => [{ 'delta' => { 'content' => '' }, 'finish_reason' => nil }] }
      ev1_a = { 'index' => 0, 'id' => 'task_a', 'function' => { 'name' => 'create_task', 'arguments' => '' } }
      ev1_b_part1 = { 'function' => { 'name' => 'create_task', 'arguments' => '{"title":' } }
      ev3 = sse_tool_event([{ 'index' => 1, 'id' => 'task_b', 'function' => { 'name' => 'create_task', 'arguments' => '' } }],
                           finish_reason: 'tool_calls')

      [[ev1_a, ev1_b_part1], [ev1_b_part1, ev1_a]].each do |split_order|
        msg = run_stream_events([
                                  sse_tool_event(split_order),
                                  empty_sse,
                                  sse_tool_event([{ 'function' => { 'arguments' => '"action-one"}' } }]),
                                  sse_tool_event([{ 'index' => 0, 'id' => 'task_a', 'function' => { 'arguments' => '{"title":' } }]),
                                  sse_tool_event([{ 'index' => 0, 'id' => 'task_a', 'function' => { 'arguments' => '"action-zero"}' } }]),
                                  ev3
                                ])
        expect(msg.tool_calls.transform_values(&:arguments)).to eq(
          'task_a' => { 'title' => 'action-zero' }, 'task_b' => { 'title' => 'action-one' }
        )
        expect(described_class.provider_stop_info(msg)[:ambiguous_tool_calls]).to be_nil
      end
    end

    it 'avoids quadratic slot scans inside same-name TargetIndex groups for 64 calls (R16 LOW 1)' do
      n = 64
      slots = (0...n).map do |i|
        { ref: i, id: nil, name: 'shared', indexed: false, provisional: true,
          arguments: %({"k":#{i}}), non_blank: true, complete: true, events: nil }
      end
      index = Llm::OpenRouterStreamToolMatcher::TargetIndex.new(slots)
      claimants = (0...n).map { |i| { kind: :named_blank_id, pos: i, index: i, id: nil, name: 'shared', non_blank: false, events: nil } }

      probes = 0
      index.instance_variable_get(:@named_buckets)[:all]['shared'].define_singleton_method(:each) do |&blk|
        probes += size
        super(&blk)
      end

      results = claimants.map { |c| index.unique_candidate(c) }
      expect(results).to all(be_nil)
      expect(probes).to eq(0)
    end

    it 'keeps split continuations with opening brace, late name, and whitespace-only chunks bound to open JSON in both orders (R17 HIGH 1)' do
      ev1_a = { 'index' => 0, 'id' => 'task_a', 'function' => { 'name' => 'create_task', 'arguments' => '' } }
      ev_a_args = sse_tool_event([{ 'index' => 0, 'id' => 'task_a', 'function' => { 'arguments' => '{"title":"action-zero"}' } }])
      late_b_variants = [
        sse_tool_event([{ 'index' => 1, 'id' => 'task_b', 'function' => { 'name' => 'create_task', 'arguments' => '' } }],
                       finish_reason: 'tool_calls'),
        sse_tool_event([{ 'id' => 'task_b', 'function' => { 'name' => 'create_task', 'arguments' => '' } }],
                       finish_reason: 'tool_calls')
      ]

      scenarios = [
        [
          { 'function' => { 'name' => 'create_task', 'arguments' => '{"title":"nested","meta":' } },
          [sse_tool_event([{ 'function' => { 'arguments' => '{"k":"v"}}' } }])],
          { 'title' => 'nested', 'meta' => { 'k' => 'v' } }
        ],
        [
          { 'function' => { 'name' => 'create_task', 'arguments' => '{"title":"foo' } },
          [sse_tool_event([{ 'function' => { 'arguments' => '{bar"}' } }])],
          { 'title' => 'foo{bar' }
        ],
        [
          { 'function' => { 'arguments' => '{"title":' } },
          [sse_tool_event([{ 'function' => { 'name' => 'create_task', 'arguments' => '"action-one"}' } }])],
          { 'title' => 'action-one' }
        ],
        [
          { 'function' => { 'name' => 'create_task', 'arguments' => '{"title":"alpha' } },
          [sse_tool_event([{ 'function' => { 'arguments' => ' ' } }]),
           sse_tool_event([{ 'function' => { 'arguments' => 'beta"}' } }])],
          { 'title' => 'alpha beta' }
        ]
      ]

      scenarios.each do |ev1_b, cont_events, expected_b|
        [[ev1_a, ev1_b], [ev1_b, ev1_a]].each do |ev1_order|
          late_b_variants.each do |ev_bind_b|
            msg = run_stream_events([sse_tool_event(ev1_order), *cont_events, ev_a_args, ev_bind_b])
            expect(msg.tool_calls.transform_values(&:arguments)).to eq(
              'task_a' => { 'title' => 'action-zero' }, 'task_b' => expected_b
            )
            expect(described_class.provider_stop_info(msg)[:ambiguous_tool_calls]).to be_nil
            expect(Llm::StructuredOutputTool.batch_violation_error(msg)).to be_nil
          end
        end
      end
    end

    it 'reuses per-group single-event candidate lookups in TargetIndex to avoid quadratic scans (R17 LOW 1)' do
      empty_count = 32
      event_one = Set[1]
      donors = (0...(empty_count - 1)).map do |i|
        { ref: "d_#{i}", id: nil, name: 'shared', indexed: false, provisional: true,
          arguments: %({"k":#{i}}), non_blank: true, complete: true, open: false, events: event_one }
      end
      fresh_donor = { ref: 'd_fresh', id: nil, name: 'shared', indexed: false, provisional: true,
                      arguments: '{"k":99}', non_blank: true, complete: true, open: false, events: nil }
      index = Llm::OpenRouterStreamToolMatcher::TargetIndex.new(donors + [fresh_donor])
      claimants = (0...empty_count).map do |i|
        { kind: :recipient, cur_ref: "e_#{i}", name: 'shared', events: event_one, non_blank: false, active: true, done: false }
      end

      visits = 0
      pool = index.instance_variable_get(:@named_buckets)[:donors]['shared']
      pool.define_singleton_method(:find) do |&blk|
        super() do |item|
          visits += 1
          blk.call(item)
        end
      end

      results = claimants.map { |c| index.unique_candidate(c) }
      expect(results).to all(equal(fresh_donor))
      expect(visits).to be <= empty_count

      ev1 = (0...empty_count).map { |i| { 'index' => i, 'id' => "slot_#{i}", 'function' => { 'name' => 'shared', 'arguments' => '' } } } +
            (0...(empty_count - 1)).map { |i| { 'function' => { 'name' => 'shared', 'arguments' => %({"k":#{i}}) } } }
      ev2 = [{ 'function' => { 'name' => 'shared', 'arguments' => '{"k":99}' } }]
      msg = run_stream_events([sse_tool_event(ev1), sse_tool_event(ev2, finish_reason: 'tool_calls')])
      expect(described_class.provider_stop_info(msg)[:ambiguous_tool_calls]).to be(true)
    end

    it 'preserves exact-name complete JSON binding alongside an open partial JSON slot in both orders (R18 HIGH 1)' do
      ev1_b = { 'index' => 1, 'id' => 'task_b', 'function' => { 'name' => 'create_task', 'arguments' => '' } }
      ev2_second = sse_tool_event([{ 'function' => { 'name' => 'create_task', 'arguments' => '{"title":"second"}' } }])

      scenarios = [
        [
          { 'index' => 0, 'id' => 'task_a', 'function' => { 'arguments' => '{"title":"alpha' } },
          ev2_second,
          sse_tool_event([{ 'index' => 0, 'id' => 'task_a', 'function' => { 'name' => 'create_task', 'arguments' => ' beta"}' } }],
                         finish_reason: 'tool_calls'),
          { 'title' => 'alpha beta' },
          { 'title' => 'second' }
        ],
        [
          { 'index' => 0, 'id' => 'task_a', 'function' => { 'name' => 'create_task', 'arguments' => '{"title":"alpha' } },
          ev2_second,
          sse_tool_event([{ 'index' => 0, 'id' => 'task_a', 'function' => { 'arguments' => ' beta"}' } }], finish_reason: 'tool_calls'),
          { 'title' => 'alpha beta' },
          { 'title' => 'second' }
        ],
        [
          { 'index' => 0, 'id' => 'task_a', 'function' => { 'arguments' => '{"title":"alpha' } },
          sse_tool_event([{ 'function' => { 'name' => 'create_task', 'arguments' => '{}' } }]),
          sse_tool_event([{ 'index' => 0, 'id' => 'task_a', 'function' => { 'name' => 'create_task', 'arguments' => ' beta"}' } }],
                         finish_reason: 'tool_calls'),
          { 'title' => 'alpha beta' },
          {}
        ],
        [
          { 'index' => 0, 'id' => 'task_a', 'function' => { 'arguments' => '{"meta":' } },
          ev2_second,
          sse_tool_event([{ 'index' => 0, 'id' => 'task_a', 'function' => { 'name' => 'create_task', 'arguments' => '{"k":"v"}}' } }],
                         finish_reason: 'tool_calls'),
          { 'meta' => { 'k' => 'v' } },
          { 'title' => 'second' }
        ]
      ]

      scenarios.each do |ev1_a, ev2, ev3, expected_a, expected_b|
        [[ev1_a, ev1_b], [ev1_b, ev1_a]].each do |ev1_order|
          msg = run_stream_events([sse_tool_event(ev1_order), ev2, ev3])
          expect(msg.tool_calls.transform_values(&:arguments)).to eq('task_a' => expected_a, 'task_b' => expected_b)
          stop = described_class.provider_stop_info(msg)
          expect(stop[:tool_calls].map { |tc| tc[:id] }).to contain_exactly('task_a', 'task_b')
          expect(stop[:ambiguous_tool_calls]).to be_nil
          expect(Llm::StructuredOutputTool.batch_violation_error(msg)).to be_nil
        end
      end
    end

    it 'keeps {} continuation fragments inside open JSON strings instead of corrupting an empty slot in both orders (R19 HIGH 1)' do
      ev1_a = { 'index' => 0, 'id' => 'task_a', 'function' => { 'name' => 'create_task', 'arguments' => '{"title":"alpha ' } }
      ev3 = sse_tool_event([
                             { 'index' => 0, 'id' => 'task_a', 'function' => { 'arguments' => ' beta"}' } },
                             { 'index' => 1, 'id' => 'task_b', 'function' => { 'name' => 'create_task', 'arguments' => '{"title":"second"}' } }
                           ], finish_reason: 'tool_calls')

      scenarios = [
        [
          { 'index' => 1, 'id' => 'task_b', 'function' => { 'name' => 'create_task', 'arguments' => '' } },
          sse_tool_event([{ 'function' => { 'arguments' => '{}' } }])
        ],
        [
          { 'index' => 1, 'id' => 'task_b', 'function' => { 'arguments' => '' } },
          sse_tool_event([{ 'function' => { 'arguments' => '{}' } }])
        ],
        [
          { 'index' => 1, 'id' => 'task_b', 'function' => { 'arguments' => '' } },
          sse_tool_event([{ 'function' => { 'name' => 'create_task', 'arguments' => '{}' } }])
        ]
      ]

      scenarios.each do |ev1_b, ev2|
        [[ev1_a, ev1_b], [ev1_b, ev1_a]].each do |ev1_order|
          msg = run_stream_events([sse_tool_event(ev1_order), ev2, ev3])
          expect(msg.tool_calls.transform_values(&:arguments)).to eq(
            'task_a' => { 'title' => 'alpha {} beta' }, 'task_b' => { 'title' => 'second' }
          )
          stop = described_class.provider_stop_info(msg)
          expect(stop[:tool_calls].map { |tc| tc[:id] }).to contain_exactly('task_a', 'task_b')
          expect(stop[:ambiguous_tool_calls]).to be_nil
          expect(Llm::StructuredOutputTool.batch_violation_error(msg)).to be_nil
        end
      end
    end

    it 'skips JSON-prefix parsing on uniquely indexed chunks and resolves K parallel exact continuations in O(K) checks (R19 MEDIUM 2)' do
      buf = +''
      prefix_calls = 0
      allow(Llm::OpenRouterStreamJsonPrefix).to receive(:cursor_for).and_wrap_original do |orig, *args|
        prefix_calls += 1
        orig.call(*args)
      end

      raw = "{\"nums\":[#{(1..1000).to_a.join(',')}]}"
      raw.scan(/.{1,32}/).each do |chunk|
        slots = [{ ref: 1, id: 'call_1', name: 'create_task', indexed: true, provisional: false, arguments: buf, events: nil }]
        Llm::OpenRouterStreamToolMatcher.reserve(
          [{ 'index' => 0, 'id' => 'call_1', 'function' => { 'arguments' => chunk } }],
          slots: slots, by_index: ->(idx, _id) { idx == 0 ? 1 : nil }, by_id: ->(_id) { 1 }, active_index: ->(idx) { idx == 0 ? 1 : nil }
        )
        buf << chunk
      end
      expect(prefix_calls).to eq(0)

      k = 64
      named = (0...k).map do |i|
        { ref: "n_#{i}", id: "id_#{i}", name: "tool_#{i}", indexed: true, provisional: false, arguments: %({"title":"a_#{i}), events: nil }
      end
      unnamed = (0...k).map do |i|
        { ref: "u_#{i}", id: "uid_#{i}", name: nil, indexed: true, provisional: false, arguments: %({"n":#{i},"x":), events: nil }
      end
      items = (0...k).map { |i| { 'function' => { 'name' => "tool_#{i}", 'arguments' => ' b"}' } } }

      pair_checks = 0
      allow(Llm::OpenRouterStreamJsonPrefix).to receive(:valid_continuation?).and_wrap_original do |orig, *args|
        pair_checks += 1
        orig.call(*args)
      end

      res = Llm::OpenRouterStreamToolMatcher.reserve(items, slots: named + unnamed, by_index: ->(*) {}, by_id: ->(*) {})
      expect((0...k).map { |i| res[:by_pos][i] }).to eq((0...k).map { |i| "n_#{i}" })
      expect(pair_checks).to eq(k)
    end

    it 'avoids 2K layer slot rescans on distinct-name continuations and prunes same-name distinct-nesting slots in O(K) (R20 MEDIUM 2)' do
      k = 64
      open_named = (0...k).map { |i| { 'index' => i, 'id' => "id_#{i}", 'function' => { 'name' => "tool_#{i}", 'arguments' => "{\"t\":\"a_#{i}" } } }
      open_unnamed = (0...k).map { |i| { 'index' => k + i, 'id' => "uid_#{i}", 'function' => { 'arguments' => %({"n":#{i},"x":) } } }
      cont_entries = (0...k).map { |i| { 'function' => { 'name' => "tool_#{i}", 'arguments' => ' b"}' } } }

      compat_visits = 0
      allow(described_class).to receive(:compatible_slot?).and_wrap_original do |orig, *args|
        compat_visits += 1
        orig.call(*args)
      end
      vc_calls = 0
      allow(Llm::OpenRouterStreamJsonPrefix).to receive(:valid_continuation?).and_wrap_original do |orig, *args|
        vc_calls += 1
        orig.call(*args)
      end

      close_unnamed = (0...k).map { |i| { 'index' => k + i, 'id' => "uid_#{i}", 'function' => { 'arguments' => '1}' } } }
      events = [sse_tool_event(open_named + open_unnamed), sse_tool_event(cont_entries), sse_tool_event(close_unnamed, finish_reason: 'tool_calls')]
      msg = run_stream_events(events)
      expect(compat_visits).to eq(0)
      expect(vc_calls).to eq(2 * k)
      expect((0...k).all? { |i| msg.tool_calls["id_#{i}"].arguments == { 't' => "a_#{i} b" } }).to be(true)

      same_name_pairs = (0...k).map do |i|
        prefix = +'{"k":'
        close = +'}'
        6.times do |bit|
          if (i >> bit).allbits?(1)
            prefix << '['
            close.prepend(']')
          else
            prefix << '{"a":'
            close.prepend('}')
          end
        end
        prefix << '1'
        [
          { ref: "s_#{i}", id: "id_#{i}", name: 'create_task', indexed: true, provisional: false, arguments: prefix,
            cursor: Llm::OpenRouterStreamJsonPrefix::Cursor.new, events: nil },
          close
        ]
      end

      same_name_checks = 0
      allow(Llm::OpenRouterStreamJsonPrefix).to receive(:valid_continuation?).and_wrap_original do |orig, *args|
        same_name_checks += 1
        orig.call(*args)
      end

      items = same_name_pairs.map { |_, close| { 'function' => { 'name' => 'create_task', 'arguments' => close } } }
      res = Llm::OpenRouterStreamToolMatcher.reserve(items, slots: same_name_pairs.map(&:first), by_index: ->(*) {}, by_id: ->(*) {})
      expect((0...k).map { |i| res[:by_pos][i] }).to eq((0...k).map { |i| "s_#{i}" })
      expect(same_name_checks).to eq(k)
    end

    it 'recovers across all 3 mid-emoji UTF-8 splits and handles raw 0xFF invalid UTF-8 without ArgumentError (R20 LOW 3 & LOW 4)' do
      full = '{"v":"😀"}'
      [1, 2, 3].each do |split_at|
        cut = 6 + split_at
        p1 = full.byteslice(0, cut).force_encoding(Encoding::UTF_8)
        p2 = full.byteslice(cut, full.bytesize - cut - 2).force_encoding(Encoding::UTF_8)

        msg = run_stream_events([
                                  sse_tool_event([
                                                   { 'index' => 0, 'id' => 'emoji_1', 'function' => { 'name' => 'create_task', 'arguments' => p1 } },
                                                   { 'function' => { 'name' => 'other_tool', 'arguments' => '{}' } }
                                                 ]),
                                  sse_tool_event([{ 'index' => 0, 'id' => 'emoji_1', 'function' => { 'arguments' => p2 } }]),
                                  sse_tool_event([{ 'function' => { 'arguments' => '"}' } }], finish_reason: 'tool_calls')
                                ])

        expect(msg.tool_calls['emoji_1'].arguments).to eq('v' => '😀')
        expect(msg.tool_calls.size).to eq(2)
        expect(described_class.provider_stop_info(msg)[:tool_calls].size).to eq(2)
      end

      bad = "\xFF".dup.force_encoding(Encoding::UTF_8)
      expect do
        run_stream_events([
                            sse_tool_event([
                                             { 'function' => { 'arguments' => bad } },
                                             { 'index' => 0, 'id' => 'call_1', 'function' => { 'name' => 'create_task', 'arguments' => '' } }
                                           ], finish_reason: 'tool_calls')
                          ])
      end.to raise_error(JSON::ParserError)
    end

    it 'keeps slot-owned cursors alive across GC.start in stream layers without leaking cursors into tool_calls (R20 MEDIUM 1)' do
      chunk = '1234567,' * 4
      acc = RubyLLM::StreamAccumulator.new
      provider = Class.new do
        include Llm::OpenRouterServerToolsPatch

        def initialize
          @meta = fresh_stream_meta
        end

        attr_reader :meta

        def feed(data)
          capture_stream_tool_calls!(@meta, data.dig('choices', 0, 'delta', 'tool_calls'))
          chunk_obj = RubyLLM::Chunk.new(role: :assistant, content: nil)
          attach_stream_tool_deltas!(chunk_obj, data)
          chunk_obj
        end
      end.new

      first_ev = sse_tool_event([{ 'index' => 0, 'id' => 'gc_1', 'function' => { 'name' => 'create_task', 'arguments' => '{"nums":[' } }])
      acc.send(:handle_chunk_content, provider.feed(first_ev))
      first_cont = sse_tool_event([{ 'function' => { 'name' => 'create_task', 'arguments' => chunk } }])
      acc.send(:handle_chunk_content, provider.feed(first_cont))

      cursors = [
        provider.meta[:stream_tool_cursors].values.first,
        acc.instance_variable_get(:@tool_call_cursors)['gc_1']
      ]
      rescans = 0
      cursors.each do |cur|
        allow(cur).to receive(:sync_fast_slice!).and_wrap_original do |orig, raw|
          rescans += 1 if cur.synced_len.zero? && raw.bytesize > 32
          orig.call(raw)
        end
      end

      63.times do |idx|
        GC.start if (idx % 16).zero?
        acc.send(:handle_chunk_content, provider.feed(sse_tool_event([{ 'function' => { 'name' => 'create_task', 'arguments' => chunk } }])))
      end

      expect(rescans).to eq(0)
      expect(acc.instance_variable_get(:@tool_calls)['gc_1'].arguments).to start_with('{"nums":[1234567,')
      expect(provider.meta[:stream_tool_calls].first.keys).not_to include(:cursor)
    end

    it 'keeps incompatible late-ID call in a separate slot instead of corrupting an open provisional slot (R21 HIGH 2)' do
      msg = run_stream_events([
                                sse_tool_event([{ 'index' => 0, 'function' => { 'name' => 'create_task', 'arguments' => '{"title":"alpha"' } }]),
                                sse_tool_event([{ 'id' => 'b', 'function' => { 'arguments' => '{"title":"second"}' } }]),
                                sse_tool_event([
                                                 { 'index' => 0, 'id' => 'a', 'function' => { 'name' => 'create_task', 'arguments' => '}' } },
                                                 { 'index' => 1, 'id' => 'b', 'function' => { 'name' => 'create_task', 'arguments' => '' } }
                                               ], finish_reason: 'tool_calls')
                              ])

      expect(msg.tool_calls.keys).to eq(%w[a b])
      expect(msg.tool_calls['a'].arguments).to eq('title' => 'alpha')
      expect(msg.tool_calls['b'].arguments).to eq('title' => 'second')
      expect(described_class.provider_stop_info(msg)[:tool_calls].map { it[:id] }).to eq(%w[a b])
    end

    it 'preserves O(K) pair checks for >16 shared closing brackets and backslash-cut string continuations (R21 MEDIUM 2)' do
      modes = %i[deep16 backslash]
      [8, 16, 32, 64].each do |k|
        modes.each do |mode|
          pairs = (0...k).map do |i|
            prefix = +'{"k":'
            close = +'}'
            6.times do |bit|
              if (i >> bit).allbits?(1)
                prefix << '['
                close.prepend(']')
              else
                prefix << '{"a":'
                close.prepend('}')
              end
            end
            if mode == :deep16
              16.times do
                prefix << '['
                close.prepend(']')
              end
              prefix << '1'
            else
              prefix << '"hi\\'
              close.prepend('n"')
            end
            [{ ref: "s_#{i}", id: "id_#{i}", name: 'create_task', indexed: true, provisional: false, arguments: prefix,
               cursor: Llm::OpenRouterStreamJsonPrefix::Cursor.new, events: nil }, close]
          end

          checks = 0
          allow(Llm::OpenRouterStreamJsonPrefix).to receive(:valid_continuation?).and_wrap_original do |orig, *args|
            checks += 1
            orig.call(*args)
          end

          items = pairs.map { |_, close| { 'function' => { 'name' => 'create_task', 'arguments' => close } } }
          res = Llm::OpenRouterStreamToolMatcher.reserve(items, slots: pairs.map(&:first), by_index: ->(*) {}, by_id: ->(*) {})
          expect((0...k).map { |i| res[:by_pos][i] }).to eq((0...k).map { |i| "s_#{i}" })
          expect(checks).to eq(k)
        end
      end
    end

    it 'looks up known IDs in O(1) while preserving latest-slot selection order on repeated IDs (R21 MEDIUM 1)' do
      provider = Class.new do
        include Llm::OpenRouterServerToolsPatch

        attr_reader :meta

        def initialize
          @meta = fresh_stream_meta
        end

        def feed(entries)
          capture_stream_tool_calls!(@meta, entries)
        end
      end.new

      provider.feed([
                      { 'index' => 0, 'function' => { 'name' => 't1', 'arguments' => '{"a":1' } },
                      { 'index' => 1, 'id' => 'dup', 'function' => { 'name' => 't2', 'arguments' => '{"b":2' } }
                    ])
      provider.feed([{ 'index' => 0, 'id' => 'dup', 'function' => { 'arguments' => '}' } }])
      provider.feed([{ 'id' => 'dup', 'function' => { 'arguments' => '}' } }])

      expect(provider.meta[:stream_tool_calls].map { it[:arguments] }).to eq(['{"a":1}', '{"b":2}'])
    end

    it 'reconstructs a 3-chunk UTF-8 emoji split in a single slot across metadata and accumulator (R21 LOW 1)' do
      p1 = "{\"v\":\"\xF0".dup.force_encoding(Encoding::UTF_8)
      p2 = "\x9F".dup.force_encoding(Encoding::UTF_8)
      p3 = "\x98\x80\"}".dup.force_encoding(Encoding::UTF_8)

      msg = run_stream_events([
                                sse_tool_event([{ 'index' => 0, 'id' => 'em_3', 'function' => { 'name' => 'create_task', 'arguments' => p1 } }]),
                                sse_tool_event([{ 'function' => { 'name' => 'create_task', 'arguments' => p2 } }]),
                                sse_tool_event([{ 'function' => { 'name' => 'create_task', 'arguments' => p3 } }], finish_reason: 'tool_calls')
                              ])

      expect(msg.tool_calls.keys).to eq(['em_3'])
      expect(msg.tool_calls['em_3'].arguments).to eq('v' => '😀')
      expect(described_class.provider_stop_info(msg)[:tool_calls].size).to eq(1)
    end

    it 'avoids quadratic scans on shared-ID unindexed lookups in metadata (R22 MEDIUM 1)' do
      [8, 32, 64].each do |k|
        provider = Class.new do
          include Llm::OpenRouterServerToolsPatch

          attr_reader :meta

          def initialize = (@meta = fresh_stream_meta)
          def feed(entries) = capture_stream_tool_calls!(@meta, entries)
        end.new

        initial = (0...k).map { |i| { 'index' => i, 'id' => 'shared', 'function' => { 'name' => 't', 'arguments' => %({"i":#{i}}) } } }
        initial << { 'id' => 'other', 'function' => { 'name' => 't', 'arguments' => '{"o":1}' } }
        provider.feed(initial)

        bucket_visits = 0
        allow(described_class).to receive(:unique_provisional_slot).and_wrap_original do |orig, avail, &blk|
          orig.call(avail) do |item|
            bucket_visits += 1
            blk.call(item)
          end
        end

        more = (k...(2 * k)).map { |i| { 'index' => i, 'id' => 'shared', 'function' => { 'name' => 't', 'arguments' => %({"i":#{i}}) } } }
        provider.feed(more)
        expect(bucket_visits).to eq(0)
        expect(provider.meta[:stream_tool_calls].map { it[:arguments] }).to eq(
          (0...k).map { %({"i":#{it}}) } + ['{"o":1}'] + (k...(2 * k)).map { %({"i":#{it}}) }
        )
      end
    end

    it 'checks duplicate shared-ID bucket registration in O(1) by identity without calling hash (R22 MEDIUM 1)' do
      [8, 32, 64].each do |k|
        by_id = {}
        order = {}.compare_by_identity
        hash_calls = 0
        slots = (0...k).map do |i|
          slot = { index: i, id: nil, arguments: +'' }
          allow(slot).to receive(:hash) { hash_calls += 1 }
          order[slot] = i + 1
          slot
        end
        lookups = 0
        order.define_singleton_method(:[]) do |key|
          lookups += 1
          super(key)
        end
        2.times { slots.each { |s| described_class.index_ordered_slot_id!(by_id, order, 'shared', s) } }
        expect(lookups).to eq(k)
        expect(hash_calls).to eq(0)
        expect(by_id['shared'][:members].size).to eq(k)
        expect(described_class.latest_ordered_slot_for_id(by_id, 'shared')).to equal(slots.last)
      end
    end

    it 'registers reverse-ordered late shared IDs in O(1) without bsearch/shift and routes next delta to original late slot (R24 MEDIUM 1)' do
      [8, 32, 64].each do |k|
        by_id = {}
        order = {}.compare_by_identity
        hash_calls = 0
        slots = (0...k).map do |i|
          slot = { index: i, id: nil, arguments: +'' }
          allow(slot).to receive(:hash) { hash_calls += 1 }
          order[slot] = i + 1
          slot
        end
        lookups = 0
        order.define_singleton_method(:[]) do |key|
          lookups += 1
          super(key)
        end

        slots.reverse_each { |s| described_class.index_ordered_slot_id!(by_id, order, 'shared', s) }
        expect([lookups, hash_calls]).to eq([k, 0])
        expect(described_class.latest_ordered_slot_for_id(by_id, 'shared')).to equal(slots.last)

        described_class.unindex_ordered_slot_id!(by_id, order, 'shared', slots.last)
        after_delete = described_class.latest_ordered_slot_for_id(by_id, 'shared')
        slots.last[:arguments] << '{"mut":1}'
        described_class.index_ordered_slot_id!(by_id, order, 'shared', slots.last)
        after_reinsert = described_class.latest_ordered_slot_for_id(by_id, 'shared')
        expect([after_delete.equal?(slots[-2]), after_reinsert.equal?(slots.last), hash_calls]).to eq([true, true, 0])

        provider = Class.new do
          include Llm::OpenRouterServerToolsPatch

          attr_reader :meta

          def initialize = (@meta = fresh_stream_meta)
          def feed(entries) = capture_stream_tool_calls!(@meta, entries)
        end.new

        open_entries = (0...k).map { |i| { 'index' => i, 'function' => { 'name' => 't', 'arguments' => %({"i":#{i}) } } }
        provider.feed(open_entries)

        order_map = provider.meta[:stream_tool_order]
        rank_reads = 0
        order_map.define_singleton_method(:[]) do |key|
          rank_reads += 1
          super(key)
        end
        reverse_bind = (k - 1).downto(0).map { |i| { 'index' => i, 'id' => 'shared', 'function' => { 'arguments' => '' } } }
        provider.feed(reverse_bind)
        expect(rank_reads).to eq(k)

        provider.feed([{ 'id' => 'shared', 'function' => { 'arguments' => ',"late":true}' } }])
        expected_args = (0...(k - 1)).map { %({"i":#{it}) } + [%({"i":#{k - 1},"late":true})]
        expect(provider.meta[:stream_tool_calls].map { it[:arguments] }).to eq(expected_args)
      end
    end

    it 'keeps mixed value-string and :ordinal standalone-object batches strictly O(K) across metadata and accumulator (R24 MEDIUM 2)' do
      [8, 32, 64].each do |k|
        pairs = (0...k).map do |i|
          prefix = +'{"k":'
          close = +'}'
          6.times do |bit|
            prefix << ((i >> bit).allbits?(1) ? '[' : '{"a":')
            close.prepend((i >> bit).allbits?(1) ? ']' : '}')
          end
          prefix << %("v_#{i})
          close.prepend('"')
          [prefix, close]
        end

        open_entries = pairs.each_with_index.map do |(prefix, _), i|
          { 'index' => i, 'function' => { 'name' => 'create_task', 'arguments' => prefix } }
        end
        mixed_entries = pairs.reverse.map { |_, close| { 'function' => { 'name' => 'create_task', 'arguments' => close } } } +
                        (0...k).map { |j| { 'id' => "solo_#{j}", 'function' => { 'arguments' => %({":ordinal":#{j}}) } } }
        final_entries = (0...k).map { |i| { 'index' => i, 'id' => "open_#{i}", 'function' => { 'name' => 'create_task', 'arguments' => '' } } } +
                        (0...k).map { |j| { 'index' => k + j, 'id' => "solo_#{j}", 'function' => { 'name' => 'create_task', 'arguments' => '' } } }

        checks = 0
        allow(Llm::OpenRouterStreamJsonPrefix).to receive(:valid_continuation?).and_wrap_original do |orig, *args|
          checks += 1
          orig.call(*args)
        end

        msg = run_stream_events([sse_tool_event(open_entries), sse_tool_event(mixed_entries),
                                 sse_tool_event(final_entries, finish_reason: 'tool_calls')])

        expect(checks).to eq(2 * k)
        expect(msg.tool_calls.size).to eq(2 * k)
        pairs.each_with_index do |(prefix, close), i|
          expect(msg.tool_calls["open_#{i}"].arguments).to eq(JSON.parse(prefix + close))
          expect(msg.tool_calls["solo_#{i}"].arguments).to eq(':ordinal' => i)
        end
        expect(described_class.provider_stop_info(msg)[:tool_calls].size).to eq(2 * k)
      end
    end

    it 'keeps mixed named-tail and unnamed standalone-object batches strictly O(K) across metadata and accumulator (R22 MEDIUM 2)' do
      [[:num, 8], [:num, 32], [:str, 32], [:num, 64]].each do |mode, k|
        pairs = (0...k).map do |i|
          prefix = +'{"k":'
          close = +'}'
          6.times do |bit|
            prefix << ((i >> bit).allbits?(1) ? '[' : '{"a":')
            close.prepend((i >> bit).allbits?(1) ? ']' : '}')
          end
          prefix << (mode == :num ? '1' : %("v_#{i}))
          close.prepend('"') if mode == :str
          [prefix, close]
        end

        open_entries = pairs.each_with_index.map do |(prefix, _), i|
          { 'index' => i, 'function' => { 'name' => 'create_task', 'arguments' => prefix } }
        end
        mixed_entries = pairs.reverse.map { |_, close| { 'function' => { 'name' => 'create_task', 'arguments' => close } } } +
                        (0...k).map { |j| { 'id' => "solo_#{j}", 'function' => { 'arguments' => %({"solo":#{j}}) } } }
        final_entries = (0...k).map { |i| { 'index' => i, 'id' => "open_#{i}", 'function' => { 'name' => 'create_task', 'arguments' => '' } } } +
                        (0...k).map { |j| { 'index' => k + j, 'id' => "solo_#{j}", 'function' => { 'name' => 'create_task', 'arguments' => '' } } }

        checks = 0
        allow(Llm::OpenRouterStreamJsonPrefix).to receive(:valid_continuation?).and_wrap_original do |orig, *args|
          checks += 1
          orig.call(*args)
        end

        msg = run_stream_events([sse_tool_event(open_entries), sse_tool_event(mixed_entries),
                                 sse_tool_event(final_entries, finish_reason: 'tool_calls')])

        expect(checks).to eq(2 * k)
        expect(msg.tool_calls.size).to eq(2 * k)
        pairs.each_with_index do |(prefix, close), i|
          expect(msg.tool_calls["open_#{i}"].arguments).to eq(JSON.parse(prefix + close))
          expect(msg.tool_calls["solo_#{i}"].arguments).to eq('solo' => i)
        end
        expect(described_class.provider_stop_info(msg)[:tool_calls].size).to eq(2 * k)
      end
    end

    it 'rejects invalid UTF-8 sequences in StreamAccumulatorPatch with JSON::ParserError while preserving 4-chunk emoji (R22 LOW 1)' do
      ["\xFF", "\xC0\xAF", "\xED\xA0\x80", "\xF4\x90\x80\x80"].each do |bad|
        tail = (+'' << bad.b << '"}'.b).force_encoding(Encoding::UTF_8)
        expect do
          run_stream_events([
                              sse_tool_event([{ 'index' => 0, 'id' => 'c1', 'function' => { 'name' => 'create_task', 'arguments' => '{"v":"' } }]),
                              sse_tool_event([{ 'index' => 0, 'id' => 'c1', 'function' => { 'arguments' => tail } }], finish_reason: 'tool_calls')
                            ])
        end.to raise_error(JSON::ParserError)
      end

      p1 = "{\"v\":\"\xF0".dup.force_encoding(Encoding::UTF_8)
      p2 = "\x9F".dup.force_encoding(Encoding::UTF_8)
      p3 = "\x98".dup.force_encoding(Encoding::UTF_8)
      p4 = "\x80\"}".dup.force_encoding(Encoding::UTF_8)
      msg = run_stream_events([
                                sse_tool_event([{ 'index' => 0, 'id' => 'em_4', 'function' => { 'name' => 'create_task', 'arguments' => p1 } }]),
                                sse_tool_event([{ 'function' => { 'name' => 'create_task', 'arguments' => p2 } }]),
                                sse_tool_event([{ 'function' => { 'name' => 'create_task', 'arguments' => p3 } }]),
                                sse_tool_event([{ 'function' => { 'name' => 'create_task', 'arguments' => p4 } }], finish_reason: 'tool_calls')
                              ])
      expect(msg.tool_calls.keys).to eq(['em_4'])
      expect(msg.tool_calls['em_4'].arguments).to eq('v' => '😀')
      expect(msg.tool_calls['em_4'].arguments['v'].valid_encoding?).to be(true)
      expect(described_class.provider_stop_info(msg)[:tool_calls].size).to eq(1)
    end

    def build_r25_pairs(size)
      (0...size).map do |i|
        prefix = +'{"k":'
        close = +'}'
        6.times do |bit|
          is_arr = (i >> bit).allbits?(1)
          prefix << (is_arr ? '[' : '{"a":')
          close.prepend(is_arr ? ']' : '}')
        end
        [prefix << %("v_#{i}), close.prepend('"')]
      end
    end

    def build_r25_mixed_batch(size)
      pairs = build_r25_pairs(size)
      open_e = pairs.each_with_index.map { |(pre, _), i| { 'index' => i, 'function' => { 'name' => 'create_task', 'arguments' => pre } } }
      closings = pairs.reverse.map { |_, cl| { 'function' => { 'name' => 'create_task', 'arguments' => cl } } }
      solos = (0...size).map { |j| { 'id' => "solo_#{j}", 'function' => { 'arguments' => %({":ordinal":#{j}}) } } }
      final_e = (0...size).map { |i| { 'index' => i, 'id' => "open_#{i}", 'function' => { 'name' => 'create_task', 'arguments' => '' } } } +
                (0...size).map { |j| { 'index' => size + j, 'id' => "solo_#{j}", 'function' => { 'name' => 'create_task', 'arguments' => '' } } }
      [pairs, open_e, [closings + solos, closings.zip(solos).flatten(1)], final_e]
    end

    def r25_delta_chunk(entries)
      deltas = entries.map do |e|
        { index: e['index'], id: e['id'], name: e.dig('function', 'name'), arguments: e.dig('function', 'arguments') }
      end
      chunk = RubyLLM::Chunk.new(role: :assistant, content: nil)
      chunk.instance_variable_set(described_class::STREAM_TOOL_DELTAS_IVAR, deltas)
      chunk
    end

    def r25_bf_provisional(avail, inc, opts)
      pool = avail.select { it[:provisional] && described_class.continuable_slot_args?(it[:arguments], inc, it[:cursor]) }
      described_class.unique_continuation_slot(pool, inc, **opts) { it[:arguments] }&.dig(:slot)
    end

    def r25_bf_blank(avail, inc, opts, latest_slot)
      pool = avail.select { described_class.continuable_slot_args?(it[:arguments], inc, it[:cursor]) }
      bc = described_class.continuation_tail_candidates(pool, inc, **opts) { it[:arguments] }
      described_class.pick_blank_id_slot(bc, latest: bc.find { it[:slot].equal?(latest_slot) }) { it[:provisional] }&.dig(:slot)
    end

    def r25_bf_new_index(avail, inc, id)
      described_class.unique_provisional_slot(avail) do |s|
        !s[:indexed] && (id.nil? || s[:provisional]) &&
          described_class.continuable_for_new_index?(s[:arguments], inc, provisional: s[:provisional], incoming_id: id, cursor: s[:cursor])
      end&.dig(:slot)
    end

    it 'keeps Metadata and StreamAccumulator mixed batches O(K) for valid_continuation?, compatible_slot?, and sort_by in both orders (R25 M1)' do
      provider_klass = Class.new do
        include Llm::OpenRouterServerToolsPatch

        attr_reader :meta

        def initialize = (@meta = fresh_stream_meta)
        def feed(entries) = capture_stream_tool_calls!(@meta, entries)
      end

      [8, 16, 32, 64].each do |k|
        pairs, open_e, mixed_orders, final_e = build_r25_mixed_batch(k)
        mixed_orders.each do |mixed_e|
          vc = 0
          cs = 0
          allow(Llm::OpenRouterStreamJsonPrefix).to(receive(:valid_continuation?).and_wrap_original { |o, *a| (vc += 1) && o.call(*a) })
          allow(described_class).to(receive(:compatible_slot?).and_wrap_original { |o, *a| (cs += 1) && o.call(*a) })

          provider = provider_klass.new
          provider.feed(open_e)
          vc = cs = 0
          provider.feed(mixed_e)
          meta_metrics = [vc, cs]
          provider.feed(final_e)

          acc = RubyLLM::StreamAccumulator.new
          sort_vol = 0
          acc.instance_variable_get(:@tool_calls).define_singleton_method(:sort_by) do |&blk|
            sort_vol += size
            super(&blk)
          end
          acc.add(r25_delta_chunk(open_e))
          vc = cs = sort_vol = 0
          acc.add(r25_delta_chunk(mixed_e))
          acc_mixed_metrics = [vc, cs, sort_vol]
          acc.add(r25_delta_chunk(final_e))
          msg = acc.to_message(nil)

          expected_keys = (0...k).map { "open_#{it}" } + (0...k).map { "solo_#{it}" }
          expected_args = pairs.map { |pre, cl| JSON.parse(pre + cl) } + (0...k).map { { ':ordinal' => it } }
          expect([meta_metrics, acc_mixed_metrics, sort_vol]).to eq([[k, 0], [k, 0, 0], 2 * k])
          expect([msg.tool_calls.keys, msg.tool_calls.values.map(&:arguments)]).to eq([expected_keys, expected_args])
          expect(provider.meta[:stream_tool_calls].size).to eq(2 * k)
        end
      end
    end

    it 'defers StreamAccumulator sort_by on reverse-ordered indices until tool_calls is read and caches sorted state (R25 M1)' do
      [8, 16, 32, 64].each do |k|
        acc = RubyLLM::StreamAccumulator.new
        sort_vol = 0
        acc.instance_variable_get(:@tool_calls).define_singleton_method(:sort_by) do |&blk|
          sort_vol += size
          super(&blk)
        end
        rev = (k - 1).downto(0).map { |i| { 'index' => i, 'id' => "id_#{i}", 'function' => { 'name' => 't', 'arguments' => %({"i":#{i}}) } } }
        acc.add(r25_delta_chunk(rev))
        ingest_sort = sort_vol
        first_keys = acc.tool_calls.keys
        read1_sort = sort_vol
        second_keys = acc.tool_calls.keys
        expect([ingest_sort, read1_sort, sort_vol]).to eq([0, k, k])
        expect([first_keys, second_keys]).to eq([(0...k).map { "id_#{it}" }, (0...k).map { "id_#{it}" }])
      end
    end

    it 'preserves exact brute-force compatible_slot? parity in ApplyIndex across eager, lazy, and incremental removals (R25 M1)' do
      matcher = Llm::OpenRouterStreamToolMatcher
      rng = Random.new(20_261_205)
      args_pool = ['', ' ', '{"a":', '{"a":[', '{"a":"v', '{"a":["v', '{"ke', '{"a":1', '{"a":1}', 'not_json']
      incoming_pool = [nil, '', ' ', '{"x":1}', '{":ordinal":0}', '"}', '"]}', '":1}', '2}', 'bad']
      names = [nil, 'foo', 'bar']
      mismatches = []

      40.times do |trial|
        raw = (0...rng.rand(1..10)).map do |i|
          slot = { id: i }
          prov = rng.rand < 0.6
          { ref: slot.object_id, slot: slot, id: prov ? nil : "id_#{i}", name: names.sample(random: rng),
            arguments: args_pool.sample(random: rng).dup, cursor: Llm::OpenRouterStreamJsonPrefix::Cursor.new,
            indexed: rng.rand < 0.5, provisional: prov, events: nil }
        end
        touched = Set.new
        ai = if trial.even?
               matcher::ApplyIndex.new(index: matcher::TargetIndex.new(raw.map { matcher::SlotPrep.prepare_slot(it) }))
             else
               matcher::ApplyIndex.new(raw_slots: raw)
             end
        12.times do |step|
          if (step % 4).zero?
            rem = raw.sample(random: rng)
            touched << rem[:ref]
            ai.remove_ref!(rem[:ref])
          end
          name = names.sample(random: rng)
          inc = incoming_pool.sample(random: rng)
          id = rng.rand < 0.5 ? nil : 'new_id'
          latest_e = rng.rand < 0.7 ? raw.sample(random: rng) : nil
          avail = raw.select { touched.exclude?(it[:ref]) && described_class.compatible_tool_name?(it[:name], name) }
          opts = { name: name, slot_name: ->(s) { s[:name] }, slot_cursor: ->(s) { s[:cursor] } }
          bf_p = r25_bf_provisional(avail, inc, opts)
          bf_b = r25_bf_blank(avail, inc, opts, latest_e&.dig(:slot))
          bf_n = r25_bf_new_index(avail, inc, id)
          got_b = ai.blank_id_slot(name: name, arguments: inc, latest: latest_e&.dig(:slot), latest_ref: latest_e&.dig(:ref))
          mismatches << [:p, trial, step] unless bf_p.equal?(ai.provisional_id_slot(name: name, arguments: inc))
          mismatches << [:b, trial, step] unless bf_b.equal?(got_b)
          mismatches << [:n, trial, step] unless bf_n.equal?(ai.new_index_slot(id: id, name: name, arguments: inc))
        end
      end

      expect(mismatches).to eq([])
    end

    it 'unindexes Metadata slots before mutating arguments across two anonymous deltas in one SSE event (R26 M1)' do
      events = [
        sse_tool_event([
                         { 'index' => 0, 'id' => 'a', 'function' => { 'name' => 'writer', 'arguments' => '{"msg":"one' } },
                         { 'index' => 1, 'id' => 'b', 'function' => { 'name' => 'counter', 'arguments' => '{"count"' } },
                         { 'index' => 2, 'id' => 'c', 'function' => { 'name' => 'flag', 'arguments' => '{"state":tru' } },
                         { 'index' => 3, 'id' => 'd', 'function' => { 'name' => 'fourth', 'arguments' => '' } }
                       ]),
        sse_tool_event([
                         { 'function' => { 'arguments' => '", "next"' } },
                         { 'function' => { 'arguments' => ':1}' } }
                       ]),
        sse_tool_event([
                         { 'index' => 0, 'id' => 'a', 'function' => { 'name' => 'writer', 'arguments' => ':2}' } },
                         { 'index' => 2, 'id' => 'c', 'function' => { 'name' => 'flag', 'arguments' => 'e}' } }
                       ], finish_reason: 'tool_calls')
      ]

      msg = run_stream_events(events)
      stop_info = described_class.provider_stop_info(msg)
      expect(msg.tool_calls.transform_values(&:arguments)).to eq(
        'a' => { 'msg' => 'one', 'next' => 2 }, 'b' => { 'count' => 1 }, 'c' => { 'state' => true }, 'd' => {}
      )
      expect(stop_info[:tool_calls]).to eq([
                                             { id: 'a', name: 'writer' }, { id: 'b', name: 'counter' },
                                             { id: 'c', name: 'flag' }, { id: 'd', name: 'fourth' }
                                           ])
      expect(stop_info[:ambiguous_tool_calls]).to be_nil
      expect(Llm::StructuredOutputTool.batch_violation_error(msg)).to be_nil
    end

    it 'removes mutated open targets from OpenCandidateLookup phase buckets and close trie by identity (R26 M1)' do
      matcher = Llm::OpenRouterStreamToolMatcher
      slots = [
        { id: :a1, args: +'{"a":[{"msg":"one' }, { id: :a2, args: +'{"b":{"c":{"x":"two' },
        { id: :b1, args: +'{"count"' }, { id: :c1, args: +'{"state":tru' }
      ].map do |item|
        { ref: item.object_id, slot: item, id: item[:id].to_s, name: 'fn', arguments: item[:args],
          cursor: Llm::OpenRouterStreamJsonPrefix::Cursor.new, indexed: true, provisional: false, events: nil }
      end
      ai = matcher::ApplyIndex.new(index: matcher::TargetIndex.new(slots.map { matcher::SlotPrep.prepare_slot(it) }))

      # Populate both phase_index_for and ClosePrefixTrie for :str_val_obj (a1 & a2) before mutating a1.
      expect(ai.blank_id_slot(name: nil, arguments: '"}}}', latest: nil, latest_ref: nil)).to equal(slots[1][:slot])
      slots[0][:arguments] << '", "next"'
      ai.remove_ref!(slots[0][:ref])
      expect(ai.blank_id_slot(name: nil, arguments: '"}]}', latest: nil, latest_ref: nil)).to be_nil

      ai.remove_ref!(slots[1][:ref])
      expect(ai.blank_id_slot(name: nil, arguments: ':1}', latest: nil, latest_ref: nil)).to equal(slots[2][:slot])
    end

    it 'evicts replaced tool call from ApplyIndex and reverse index on key overwrite in StreamAccumulator (R26 M2)' do
      acc = RubyLLM::StreamAccumulator.new
      acc.add(r25_delta_chunk([
                                { 'index' => 0, 'id' => 'same', 'function' => { 'name' => 'old', 'arguments' => '{"outer":' } },
                                { 'index' => 1, 'id' => 'other', 'function' => { 'name' => 'counter', 'arguments' => '{"count":tru' } }
                              ]))
      evicted_call = acc.tool_calls['same']
      acc.add(r25_delta_chunk([
                                { 'index' => 2, 'id' => 'same', 'function' => { 'name' => 'replacement', 'arguments' => '{"outcome":2}' } },
                                { 'function' => { 'arguments' => '{"tag":1}' } }
                              ]))
      acc.add(r25_delta_chunk([
                                { 'index' => 1, 'id' => 'other', 'function' => { 'name' => 'counter', 'arguments' => 'e}' } },
                                { 'index' => 3, 'id' => 'standalone', 'function' => { 'name' => 'third', 'arguments' => '' } }
                              ]))

      msg = acc.to_message(nil)
      expect(msg.tool_calls.transform_values(&:arguments)).to eq(
        'other' => { 'count' => true }, 'same' => { 'outcome' => 2 }, 'standalone' => { 'tag' => 1 }
      )
      expect(evicted_call.arguments).to eq('{"outer":')
      expect(acc.instance_variable_get(:@tool_calls_by_index).key?(0)).to be(false)
      expect(acc.instance_variable_get(:@indices_by_tool_call).key?(evicted_call)).to be(false)
    end

    it 'evicts displaced tool call from ApplyIndex and reverse index on ID reassignment onto an occupied key (R26 M2)' do
      acc = RubyLLM::StreamAccumulator.new
      acc.add(r25_delta_chunk([
                                { 'index' => 0, 'id' => 'same', 'function' => { 'name' => 'old', 'arguments' => '{"outer":' } },
                                { 'index' => 1, 'function' => { 'name' => 'promoted', 'arguments' => '{"p":' } },
                                { 'index' => 2, 'id' => 'other', 'function' => { 'name' => 'counter', 'arguments' => '{"count":tru' } }
                              ]))
      evicted_call = acc.tool_calls['same']
      acc.add(r25_delta_chunk([
                                { 'index' => 1, 'id' => 'same', 'function' => { 'name' => 'promoted', 'arguments' => '2}' } },
                                { 'function' => { 'arguments' => '{"tag":1}' } }
                              ]))
      acc.add(r25_delta_chunk([
                                { 'index' => 2, 'id' => 'other', 'function' => { 'name' => 'counter', 'arguments' => 'e}' } },
                                { 'index' => 3, 'id' => 'standalone', 'function' => { 'name' => 'third', 'arguments' => '' } }
                              ]))

      msg = acc.to_message(nil)
      expect(msg.tool_calls.transform_values(&:arguments)).to eq(
        'same' => { 'p' => 2 }, 'other' => { 'count' => true }, 'standalone' => { 'tag' => 1 }
      )
      expect(evicted_call.arguments).to eq('{"outer":')
      expect(acc.instance_variable_get(:@tool_calls_by_index).key?(0)).to be(false)
      expect(acc.instance_variable_get(:@indices_by_tool_call).key?(evicted_call)).to be(false)
    end

    it 'keeps StreamAccumulator late-name mixed batches O(K) for numeric index updates in both orders (R26 M3)' do
      [8, 16, 32, 64].each do |k|
        pairs, _named_open, mixed_orders, final_e = build_r25_mixed_batch(k)
        unnamed_open = pairs.each_with_index.map { |(pre, _), i| { 'index' => i, 'function' => { 'arguments' => pre } } }

        mixed_orders.each do |mixed_e|
          acc = RubyLLM::StreamAccumulator.new
          vc = cs = sort_vol = tv_visits = idx_writes = 0
          allow(Llm::OpenRouterStreamJsonPrefix).to(receive(:valid_continuation?).and_wrap_original { |o, *a| (vc += 1) && o.call(*a) })
          allow(described_class).to(receive(:compatible_slot?).and_wrap_original { |o, *a| (cs += 1) && o.call(*a) })
          acc.instance_variable_get(:@tool_calls).define_singleton_method(:sort_by) { |&blk| (sort_vol += size) && super(&blk) }

          acc.add(r25_delta_chunk(unnamed_open))
          by_idx = acc.instance_variable_get(:@tool_calls_by_index)
          by_idx.define_singleton_method(:transform_values!) { |&blk| (tv_visits += size) && super(&blk) }
          by_idx.define_singleton_method(:[]=) { |key, val| (idx_writes += 1) && super(key, val) }

          vc = cs = sort_vol = tv_visits = idx_writes = 0
          acc.add(r25_delta_chunk(mixed_e))
          mixed_metrics = [vc, cs, sort_vol, tv_visits, idx_writes]

          acc.add(r25_delta_chunk(final_e))
          msg = acc.to_message(nil)
          expected_keys = (0...k).map { "open_#{it}" } + (0...k).map { "solo_#{it}" }
          expected_args = pairs.map { |pre, cl| JSON.parse(pre + cl) } + (0...k).map { { ':ordinal' => it } }

          expect(mixed_metrics).to eq([k, 0, 0, 0, k])
          expect([msg.tool_calls.keys, msg.tool_calls.values.map(&:arguments)]).to eq([expected_keys, expected_args])
        end
      end
    end

    it 'preserves multiple numeric index bindings on late-name replacement without scanning unrelated indices (R26 M3)' do
      acc = RubyLLM::StreamAccumulator.new
      acc.add(r25_delta_chunk([
                                { 'index' => 0, 'id' => 'a', 'function' => { 'arguments' => '{"x":' } },
                                { 'index' => 1, 'id' => 'b', 'function' => { 'name' => 'other', 'arguments' => '{"y":2}' } }
                              ]))
      acc.send(:bind_tool_call_index!, 4, acc.tool_calls['a'])
      idx_writes = 0
      acc.instance_variable_get(:@tool_calls_by_index).define_singleton_method(:[]=) { |key, val| (idx_writes += 1) && super(key, val) }

      acc.add(r25_delta_chunk([{ 'function' => { 'name' => 'late_fn', 'arguments' => '1}' } }]))
      by_idx = acc.instance_variable_get(:@tool_calls_by_index)
      expect(idx_writes).to eq(2)
      expect([by_idx[0], by_idx[4]]).to all(equal(acc.tool_calls['a']))
      expect(by_idx[1]).to equal(acc.tool_calls['b'])
      expect(acc.to_message(nil).tool_calls['a'].arguments).to eq('x' => 1)
    end
  end
end

# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Captain::Runtime::AnswerStream do
  def wrapper_for(source:, callbacks: {}, context: {})
    Captain::Runtime::RunContext.new({ state: { source: source } }.merge(context), callbacks: callbacks)
  end

  let(:listener) { ->(*) {} }
  let(:callbacks) { { answer_delta: [listener] } }

  describe '.enabled?' do
    it 'is on for the agent of a reply suggestion that has a listener' do
      expect(described_class.enabled?(wrapper_for(source: 'reply_suggestion', callbacks: callbacks))).to be(true)
    end

    it 'is off when nothing listens' do
      expect(described_class.enabled?(wrapper_for(source: 'reply_suggestion'))).to be(false)
      expect(described_class.enabled?(wrapper_for(source: 'reply_suggestion', callbacks: { answer_delta: [] }))).to be(false)
    end

    it 'is off for a live conversation and for the playground, with a listener or without' do
      %w[incoming_message playground].each do |source|
        expect(described_class.enabled?(wrapper_for(source: source, callbacks: callbacks))).to be(false)
      end
    end

    it 'is off for the part of a council, whose text is not the answer' do
      wrapper = wrapper_for(source: 'reply_suggestion', callbacks: callbacks, context: { part_run: true })

      expect(described_class.enabled?(wrapper)).to be(false)
    end

    it 'is off without a run' do
      expect(described_class.enabled?(nil)).to be(false)
    end
  end

  describe '.consumer' do
    it 'hands the text of each chunk to the listeners, with the agent and the run' do
      calls = []
      wrapper = wrapper_for(source: 'reply_suggestion', callbacks: { answer_delta: [->(agent, text, run) { calls << [agent, text, run] }] })

      consume = described_class.consumer('Диана', wrapper)
      consume.call(RubyLLM::Chunk.new(role: :assistant, content: 'Здравст'))
      consume.call(RubyLLM::Chunk.new(role: :assistant, content: 'вуйте'))

      expect(calls).to eq([['Диана', 'Здравст', wrapper], ['Диана', 'вуйте', wrapper]])
    end

    it 'says nothing for a chunk without text: a piece of a tool call, the usage at the end' do
      calls = []
      wrapper = wrapper_for(source: 'reply_suggestion', callbacks: { answer_delta: [->(*args) { calls << args }] })
      consume = described_class.consumer('Диана', wrapper)

      consume.call(RubyLLM::Chunk.new(role: :assistant, content: nil))
      consume.call(RubyLLM::Chunk.new(role: :assistant, content: ''))
      tool_call = RubyLLM::ToolCall.new(id: 'call_0', name: 'x', arguments: {})
      consume.call(RubyLLM::Chunk.new(role: :assistant, content: nil, tool_calls: { 'call_0' => tool_call }))

      expect(calls).to be_empty
    end

    it 'streams argument string fragments of submit_final_response while ignoring regular tool calls' do
      calls = []
      wrapper = wrapper_for(source: 'reply_suggestion', callbacks: { answer_delta: [->(agent, text, run) { calls << [agent, text, run] }] })

      search_consume = described_class.consumer('Диана', wrapper)
      search_tc = RubyLLM::ToolCall.new(id: 'call_1', name: 'search_slots', arguments: '{"date":"2026-12-05"}')
      search_consume.call(RubyLLM::Chunk.new(role: :assistant, content: nil, tool_calls: { 'call_1' => search_tc }))
      expect(calls).to be_empty

      final_consume = described_class.consumer('Диана', wrapper)
      final_start = RubyLLM::ToolCall.new(id: 'call_2', name: 'submit_final_response', arguments: '{"response_mode":"reply","response":"Здрав')
      final_cont = RubyLLM::ToolCall.new(id: nil, name: nil, arguments: 'ствуйте!"}')
      final_consume.call(RubyLLM::Chunk.new(role: :assistant, content: nil, tool_calls: { 'call_2' => final_start }))
      final_consume.call(RubyLLM::Chunk.new(role: :assistant, content: nil, tool_calls: { nil => final_cont }))

      expect(calls).to eq([
                            ['Диана', '{"response_mode":"reply","response":"Здрав', wrapper],
                            ['Диана', 'ствуйте!"}', wrapper]
                          ])
    end

    it 'never raises into the call it listens to' do
      wrapper = wrapper_for(source: 'reply_suggestion', callbacks: { answer_delta: [->(*) { raise 'broken listener' }] })
      allow(Rails.logger).to receive(:warn)

      expect { described_class.consumer('Диана', wrapper).call(RubyLLM::Chunk.new(role: :assistant, content: 'текст')) }.not_to raise_error
    end

    it 'preserves whitespace-only chunks and separates interleaved tool calls by index (M10)' do
      calls = []
      wrapper = wrapper_for(source: 'reply_suggestion', callbacks: { answer_delta: [->(_agent, text, _run) { calls << text }] })
      consume = described_class.consumer('Диана', wrapper)

      # Whitespace preservation in plain content
      ['10', ' ', '000'].each { |piece| consume.call(RubyLLM::Chunk.new(role: :assistant, content: piece)) }
      expect(calls.join).to eq('10 000')

      calls.clear
      chunk_with_deltas = lambda do |deltas|
        chunk = RubyLLM::Chunk.new(role: :assistant, content: nil)
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_TOOL_DELTAS_IVAR, deltas)
        chunk
      end

      # Whitespace preservation in clean submit_final_response delta stream
      clean_consume = described_class.consumer('Диана', wrapper)
      clean_consume.call(chunk_with_deltas.call([{ index: 0, id: 'call_fin', name: 'submit_final_response', arguments: '{"response":"10' }]))
      clean_consume.call(chunk_with_deltas.call([{ index: 0, id: nil, name: nil, arguments: ' ' }]))
      clean_consume.call(chunk_with_deltas.call([{ index: 0, id: nil, name: nil, arguments: '000"}' }]))
      expect(calls.join).to eq('{"response":"10 000"}')

      # Interleaved search_slots + submit_final_response stays separated by index and suppresses mixed preview
      calls.clear
      mixed_consume = described_class.consumer('Диана', wrapper)
      mixed_consume.call(chunk_with_deltas.call([{ index: 0, id: 'call_biz', name: 'search_slots', arguments: '{"secret_biz":' }]))
      mixed_consume.call(chunk_with_deltas.call([{ index: 1, id: 'call_fin', name: 'submit_final_response', arguments: '{"response":"10' }]))
      mixed_consume.call(chunk_with_deltas.call([{ index: 0, id: nil, name: nil, arguments: '"LEAK_ME"}' }]))
      mixed_consume.call(chunk_with_deltas.call([{ index: 1, id: nil, name: nil, arguments: ' ' }]))
      mixed_consume.call(chunk_with_deltas.call([{ index: 1, id: nil, name: nil, arguments: '000"}' }]))

      expect(calls).to be_empty
    end

    it 'holds status-aware submit_final_response deltas until clean finish and drops them on content_filter (R4 #5)' do
      calls = []
      wrapper = wrapper_for(source: 'reply_suggestion', callbacks: { answer_delta: [->(_agent, text, _run) { calls << text }] })
      consume = described_class.consumer('Диана', wrapper)

      status_chunk = lambda do |deltas: nil, finish_reasons: [], refusal: nil|
        chunk = RubyLLM::Chunk.new(role: :assistant, content: nil)
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_TOOL_DELTAS_IVAR, deltas) if deltas
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_CHUNK_STATUS_IVAR,
                                    { finish_reasons: finish_reasons, refusal: refusal })
        chunk
      end

      consume.call(status_chunk.call(deltas: [{ index: 0, id: 'c1', name: 'submit_final_response', arguments: '{"response":"REJECTED"}' }]))
      expect(calls).to be_empty
      consume.call(status_chunk.call(finish_reasons: ['content_filter']))
      expect(calls).to be_empty

      consume.call(status_chunk.call(deltas: [{ index: 0, id: 'c2', name: 'submit_final_response', arguments: '{"response":"OK"}' }]))
      expect(calls).to be_empty
      consume.call(status_chunk.call(finish_reasons: ['tool_calls']))
      expect(calls).to eq(['{"response":"OK"}'])
    end

    it 'merges unambiguous late provider ID without index and suppresses genuine second/mixed calls (R8 #2)' do
      status_chunk = lambda do |deltas: nil, finish_reasons: []|
        chunk = RubyLLM::Chunk.new(role: :assistant, content: nil)
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_TOOL_DELTAS_IVAR, deltas) if deltas
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_CHUNK_STATUS_IVAR,
                                    { finish_reasons: finish_reasons, refusal: nil })
        chunk
      end

      [[0, nil], [0, 'submit_final_response'], [nil, nil], [nil, 'submit_final_response']].each do |first_idx, second_name|
        calls = []
        wrapper = wrapper_for(source: 'reply_suggestion', callbacks: { answer_delta: [->(_a, text, _r) { calls << text }] })
        consume = described_class.consumer('Диана', wrapper, tool_transport: true)

        consume.call(status_chunk.call(deltas: [{ index: first_idx, id: '', name: 'submit_final_response', arguments: '{"response":"Hi' }]))
        consume.call(status_chunk.call(deltas: [{ index: nil, id: 'call_late', name: second_name, arguments: ' there"}' }]))
        consume.call(status_chunk.call(finish_reasons: ['tool_calls']))

        expect(calls.join).to eq('{"response":"Hi there"}')
      end

      # Negative control: genuine 2nd call without index after non-blank ID is suppressed
      calls = []
      wrapper = wrapper_for(source: 'reply_suggestion', callbacks: { answer_delta: [->(_a, text, _r) { calls << text }] })
      consume = described_class.consumer('Диана', wrapper, tool_transport: true)
      consume.call(status_chunk.call(deltas: [{ index: nil, id: 'c1', name: 'submit_final_response', arguments: '{"response":"A"}' }]))
      consume.call(status_chunk.call(deltas: [{ index: nil, id: 'c2', name: 'submit_final_response', arguments: '{"response":"B"}' }]))
      consume.call(status_chunk.call(finish_reasons: ['tool_calls']))
      expect(calls).to be_empty

      # Negative control: same-event blank-ID + late-ID pair is suppressed
      calls = []
      consume = described_class.consumer('Диана', wrapper, tool_transport: true)
      same_event_deltas = [
        { index: nil, id: '', name: 'submit_final_response', arguments: '{"response":"A"}' },
        { index: nil, id: 'c2', name: 'submit_final_response', arguments: '{"response":"B"}' }
      ]
      consume.call(status_chunk.call(deltas: same_event_deltas))
      consume.call(status_chunk.call(finish_reasons: ['tool_calls']))
      expect(calls).to be_empty

      # R9 HIGH 1: unindexed call before explicit index: 0 continuation in same event does not hijack index: 0
      calls = []
      consume = described_class.consumer('Диана', wrapper, tool_transport: true)
      consume.call(status_chunk.call(deltas: [{ index: 0, id: '', name: 'submit_final_response', arguments: '{"response":"A' }]))
      reserved_event_deltas = [
        { index: nil, id: 'other', name: 'submit_final_response', arguments: '{"response":"B"}' },
        { index: 0, id: 'zero', name: nil, arguments: '"}' }
      ]
      consume.call(status_chunk.call(deltas: reserved_event_deltas))
      consume.call(status_chunk.call(finish_reasons: ['tool_calls']))
      expect(calls).to be_empty
    end

    it 'excludes reserved and seen slots before matching unindexed deltas in ToolTracker (R11 HIGH 1)' do
      delta_chunk = lambda do |deltas|
        chunk = RubyLLM::Chunk.new(role: :assistant, content: nil)
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_TOOL_DELTAS_IVAR, deltas)
        chunk
      end

      open_three = [0, 2, 10].map { |i| { index: i, id: '', name: 'create_task', arguments: '{"title":' } }
      fin_three = [
        { index: 0, id: 'zero', name: nil, arguments: '"a0"}' },
        { index: 2, id: 'two', name: nil, arguments: '"a2"}' },
        { index: nil, id: 'ten', name: nil, arguments: '"a10"}' }
      ]
      fin_three.permutation.each do |order|
        tracker = Captain::Runtime::AnswerStream::ToolTracker.new
        suppressed = false
        tracker.extract_piece(delta_chunk.call(open_three), on_suppress: -> { suppressed = true })
        tracker.extract_piece(delta_chunk.call(order), on_suppress: -> { suppressed = true })
        expect(suppressed).to be(false)
        expect(tracker.instance_variable_get(:@id_by_key).values).to contain_exactly('zero', 'two', 'ten')
      end

      # Blank-ID continuation + newly opened index: 2 in the same batch across all 6 permutations
      open_two = [0, 1].map { |i| { index: i, id: '', name: 'create_task', arguments: '{"title":' } }
      mixed = [
        { index: 0, id: 'zero', name: nil, arguments: '"a0"}' },
        { index: 2, id: '', name: 'create_task', arguments: '{"title":"a2"}' },
        { index: nil, id: '', name: nil, arguments: '"a1"}' }
      ]
      mixed.permutation.each do |order|
        tracker = Captain::Runtime::AnswerStream::ToolTracker.new
        suppressed = false
        tracker.extract_piece(delta_chunk.call(open_two), on_suppress: -> { suppressed = true })
        tracker.extract_piece(delta_chunk.call(order), on_suppress: -> { suppressed = true })
        expect(suppressed).to be(false)
        expect(tracker.instance_variable_get(:@id_by_key).size).to eq(3)
      end
    end

    it 'binds late explicit index to an open unindexed call with the same ID while keeping conflict suppression (R11 HIGH 2)' do
      status_chunk = lambda do |deltas: nil, finish_reasons: []|
        chunk = RubyLLM::Chunk.new(role: :assistant, content: nil)
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_TOOL_DELTAS_IVAR, deltas) if deltas
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_CHUNK_STATUS_IVAR,
                                    { finish_reasons: finish_reasons, refusal: nil })
        chunk
      end

      calls = []
      wrapper = wrapper_for(source: 'reply_suggestion', callbacks: { answer_delta: [->(_a, text, _r) { calls << text }] })
      consume = described_class.consumer('Диана', wrapper, tool_transport: true)
      consume.call(status_chunk.call(deltas: [{ index: nil, id: 'zero', name: 'submit_final_response', arguments: '{"response":"Hi' }]))
      consume.call(status_chunk.call(deltas: [{ index: 0, id: 'zero', name: nil, arguments: ' there' }]))
      consume.call(status_chunk.call(deltas: [{ index: 0, id: nil, name: nil, arguments: '"}' }]))
      consume.call(status_chunk.call(finish_reasons: ['tool_calls']))
      expect(calls.join).to eq('{"response":"Hi there"}')

      conflict_batches = [
        [
          [{ index: 0, id: 'zero', name: 'submit_final_response', arguments: '{"response":"A"}' }],
          [{ index: 1, id: 'zero', name: 'submit_final_response', arguments: '{"response":"B"}' }]
        ],
        [
          [{ index: nil, id: 'zero', name: 'submit_final_response', arguments: '{"response":"A' }],
          [{ index: 0, id: 'zero', name: nil, arguments: '"}' }],
          [{ index: 1, id: 'zero', name: 'submit_final_response', arguments: '{"response":"B"}' }]
        ],
        [
          [
            { index: nil, id: 'zero', name: 'submit_final_response', arguments: '{"response":"A"}' },
            { index: 0, id: 'zero', name: 'submit_final_response', arguments: '{"response":"B"}' }
          ]
        ]
      ]
      conflict_batches.each do |batches|
        calls = []
        consume = described_class.consumer('Диана', wrapper, tool_transport: true)
        batches.each { |batch| consume.call(status_chunk.call(deltas: batch)) }
        consume.call(status_chunk.call(finish_reasons: ['tool_calls']))
        expect(calls).to be_empty
      end
    end

    it 'reserves known unindexed IDs and matches provisional slots by compatible name in ToolTracker (R12 HIGH 1)' do
      delta_chunk = lambda do |deltas|
        chunk = RubyLLM::Chunk.new(role: :assistant, content: nil)
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_TOOL_DELTAS_IVAR, deltas)
        chunk
      end

      known_follow = [
        { index: nil, id: nil, name: nil, arguments: '"Fix"}' },
        { index: nil, id: 'call_search', name: nil, arguments: '"10:00"}' }
      ]
      prov_follow = [
        { index: nil, id: 'call_task', name: 'create_task', arguments: '"Fix"}' },
        { index: nil, id: 'call_search', name: 'search_slots', arguments: '"10:00"}' }
      ]
      [[0, 1], [nil, nil]].each do |task_idx, search_idx|
        open_known = [
          { index: task_idx, id: 'call_task', name: 'create_task', arguments: '{"title":' },
          { index: search_idx, id: 'call_search', name: 'search_slots', arguments: '{"query":' }
        ]
        known_follow.permutation.each do |order|
          tracker = Captain::Runtime::AnswerStream::ToolTracker.new
          suppressed = false
          tracker.extract_piece(delta_chunk.call(open_known), on_suppress: -> { suppressed = true })
          tracker.extract_piece(delta_chunk.call(order), on_suppress: -> { suppressed = true })
          expect(suppressed).to be(false)
          expect(tracker.instance_variable_get(:@id_by_key).values).to contain_exactly('call_task', 'call_search')
        end

        open_prov = [
          { index: task_idx, id: '', name: 'create_task', arguments: '{"title":' },
          { index: search_idx, id: '', name: 'search_slots', arguments: '{"query":' }
        ]
        prov_follow.permutation.each do |order|
          tracker = Captain::Runtime::AnswerStream::ToolTracker.new
          suppressed = false
          tracker.extract_piece(delta_chunk.call(open_prov), on_suppress: -> { suppressed = true })
          tracker.extract_piece(delta_chunk.call(order), on_suppress: -> { suppressed = true })
          expect(suppressed).to be(false)
          expect(tracker.instance_variable_get(:@id_by_key).values).to contain_exactly('call_task', 'call_search')
          expect(tracker.instance_variable_get(:@name_by_key).values).to contain_exactly('create_task', 'search_slots')
        end
      end
    end

    it 'binds new index one event before repeated ID and normalizes padded final tool names for preview (R12 HIGH 2 & MEDIUM 1)' do
      status_chunk = lambda do |deltas: nil, finish_reasons: []|
        chunk = RubyLLM::Chunk.new(role: :assistant, content: nil)
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_TOOL_DELTAS_IVAR, deltas) if deltas
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_CHUNK_STATUS_IVAR,
                                    { finish_reasons: finish_reasons, refusal: nil })
        chunk
      end

      calls = []
      wrapper = wrapper_for(source: 'reply_suggestion', callbacks: { answer_delta: [->(_a, text, _r) { calls << text }] })
      consume = described_class.consumer('Диана', wrapper, tool_transport: true)
      consume.call(status_chunk.call(deltas: [{ index: nil, id: 'call_final', name: 'submit_final_response ', arguments: '{"response":"Hi' }]))
      consume.call(status_chunk.call(deltas: [{ index: 0, id: nil, name: ' submit_final_response', arguments: ' there' }]))
      consume.call(status_chunk.call(deltas: [{ index: 0, id: 'call_final', name: nil, arguments: '!"}' }]))
      consume.call(status_chunk.call(finish_reasons: ['tool_calls']))
      expect(calls.join).to eq('{"response":"Hi there!"}')

      # Guard: second bound explicit index with same ID still suppresses preview
      conflict_calls = []
      conflict_wrapper = wrapper_for(source: 'reply_suggestion', callbacks: { answer_delta: [->(_a, text, _r) { conflict_calls << text }] })
      conflict_consume = described_class.consumer('Диана', conflict_wrapper, tool_transport: true)
      conflict_consume.call(status_chunk.call(deltas: [{ index: nil, id: 'call_final', name: 'submit_final_response', arguments: '{"response":"A' }]))
      conflict_consume.call(status_chunk.call(deltas: [{ index: 0, id: nil, name: nil, arguments: '"}' }]))
      conflict_consume.call(status_chunk.call(deltas: [{ index: 1, id: 'call_final', name: 'submit_final_response', arguments: '{"response":"B"}' }]))
      conflict_consume.call(status_chunk.call(finish_reasons: ['tool_calls']))
      expect(conflict_calls).to be_empty
    end

    it 'reserves unique named tails before anonymous fragments in ToolTracker (R13 HIGH 1)' do
      delta_chunk = lambda do |deltas|
        chunk = RubyLLM::Chunk.new(role: :assistant, content: nil)
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_TOOL_DELTAS_IVAR, deltas)
        chunk
      end

      cases = [
        [[{ index: nil, id: 'call_task', name: 'create_task', arguments: '{"title":' },
          { index: nil, id: 'call_search', name: 'search_slots', arguments: '{"query":' }],
         [{ index: nil, id: nil, name: nil, arguments: '"Fix"}' },
          { index: 0, id: nil, name: ' search_slots ', arguments: '"10:00"}' }]],
        [[{ index: nil, id: '', name: 'create_task', arguments: '{"title":' },
          { index: nil, id: '', name: 'search_slots', arguments: '{"query":' }],
         [{ index: nil, id: 'call_task', name: nil, arguments: '"Fix"}' },
          { index: nil, id: 'call_search', name: 'search_slots', arguments: '"10:00"}' }]]
      ]
      cases.each do |open_deltas, follow_deltas|
        follow_deltas.permutation.each do |order|
          tracker = Captain::Runtime::AnswerStream::ToolTracker.new
          suppressed = false
          tracker.extract_piece(delta_chunk.call(open_deltas), on_suppress: -> { suppressed = true })
          tracker.extract_piece(delta_chunk.call(order), on_suppress: -> { suppressed = true })
          expect(suppressed).to be(false)
          expect(tracker.instance_variable_get(:@id_by_key).values).to contain_exactly('call_task', 'call_search')
          expect(tracker.instance_variable_get(:@args_by_key).values).to contain_exactly('{"title":"Fix"}', '{"query":"10:00"}')
        end
      end
    end

    it 'splits a new-index call after a completed unindexed JSON call in ToolTracker (R13 HIGH 2)' do
      delta_chunk = lambda do |deltas|
        chunk = RubyLLM::Chunk.new(role: :assistant, content: nil)
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_TOOL_DELTAS_IVAR, deltas)
        chunk
      end

      tracker = Captain::Runtime::AnswerStream::ToolTracker.new
      suppressed = false
      tracker.extract_piece(delta_chunk.call([{ index: nil, id: 'task_a', name: 'create_task', arguments: '{"title":"action-zero"}' }]),
                            on_suppress: -> { suppressed = true })
      tracker.extract_piece(delta_chunk.call([{ index: 0, id: '', name: 'create_task', arguments: '{"title":' }]),
                            on_suppress: -> { suppressed = true })
      tracker.extract_piece(delta_chunk.call([{ index: 0, id: 'task_b', name: nil, arguments: '"action-one"}' }]),
                            on_suppress: -> { suppressed = true })
      expect(suppressed).to be(false)
      expect(tracker.instance_variable_get(:@id_by_key).values).to contain_exactly('task_a', 'task_b')
      expect(tracker.instance_variable_get(:@args_by_key).values).to contain_exactly('{"title":"action-zero"}', '{"title":"action-one"}')
    end

    it 'reconciles empty indexed placeholders onto completed calls and preserves submit_final_response preview (R14 HIGH 1)' do
      status_chunk = lambda do |deltas: nil, finish_reasons: []|
        chunk = RubyLLM::Chunk.new(role: :assistant, content: nil)
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_TOOL_DELTAS_IVAR, deltas) if deltas
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_CHUNK_STATUS_IVAR, { finish_reasons: finish_reasons, refusal: nil })
        chunk
      end

      ['task_a', ''].each do |initial_id|
        tracker = Captain::Runtime::AnswerStream::ToolTracker.new
        suppressed = false
        tracker.extract_piece(status_chunk.call(deltas: [{ index: nil, id: initial_id, name: 'create_task', arguments: '{"title":"action-zero"}' }]),
                              on_suppress: -> { suppressed = true })
        tracker.extract_piece(status_chunk.call(deltas: [{ index: 0, id: nil, name: '', arguments: '' }]), on_suppress: -> { suppressed = true })
        tracker.extract_piece(status_chunk.call(deltas: [{ index: 0, id: 'task_a', name: 'create_task', arguments: '' }]),
                              on_suppress: -> { suppressed = true })
        expect(suppressed).to be(false)
        expect(tracker.instance_variable_get(:@id_by_key).values).to eq(['task_a'])
        expect(tracker.instance_variable_get(:@args_by_key).values).to eq(['{"title":"action-zero"}'])
      end

      ['final_1', ''].each do |initial_id|
        calls = []
        wrapper = wrapper_for(source: 'reply_suggestion', callbacks: { answer_delta: [->(_a, text, _r) { calls << text }] })
        consume = described_class.consumer('Диана', wrapper, tool_transport: true)
        consume.call(status_chunk.call(deltas: [{ index: nil, id: initial_id, name: 'submit_final_response', arguments: '{"response":"Hi"}' }]))
        consume.call(status_chunk.call(deltas: [{ index: 0, id: nil, name: 'submit_final_response', arguments: '' }]))
        consume.call(status_chunk.call(deltas: [{ index: 0, id: 'final_1', name: 'submit_final_response', arguments: '' }]))
        consume.call(status_chunk.call(finish_reasons: ['tool_calls']))
        expect(calls.join).to eq('{"response":"Hi"}')
      end
    end

    it 'suppresses preview on another ID or unreconciled empty placeholder after submit_final_response (R14 guards)' do
      status_chunk = lambda do |deltas: nil, finish_reasons: []|
        chunk = RubyLLM::Chunk.new(role: :assistant, content: nil)
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_TOOL_DELTAS_IVAR, deltas) if deltas
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_CHUNK_STATUS_IVAR, { finish_reasons: finish_reasons, refusal: nil })
        chunk
      end

      [
        [[{ index: 0, id: 'final_2', name: nil, arguments: '{"response":"B"}' }]],
        []
      ].each do |third_events|
        calls = []
        wrapper = wrapper_for(source: 'reply_suggestion', callbacks: { answer_delta: [->(_a, text, _r) { calls << text }] })
        consume = described_class.consumer('Диана', wrapper, tool_transport: true)
        consume.call(status_chunk.call(deltas: [{ index: nil, id: 'final_1', name: 'submit_final_response', arguments: '{"response":"A"}' }]))
        consume.call(status_chunk.call(deltas: [{ index: 0, id: nil, name: 'submit_final_response', arguments: '' }]))
        third_events.each { |deltas| consume.call(status_chunk.call(deltas: deltas)) }
        consume.call(status_chunk.call(finish_reasons: ['tool_calls']))
        expect(calls).to be_empty
      end
    end

    it 'resolves sibling late IDs and multi-placeholder fixed-point reconciliation in ToolTracker (R14 HIGH 1 & HIGH 2)' do
      delta_chunk = lambda do |deltas|
        chunk = RubyLLM::Chunk.new(role: :assistant, content: nil)
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_TOOL_DELTAS_IVAR, deltas)
        chunk
      end

      [
        [{ index: nil, id: 'task_a', name: 'create_task', arguments: '' },
         { index: 0, id: 'task_b', name: 'create_task', arguments: '' }]
      ].first.permutation.each do |ev3_order|
        tracker = Captain::Runtime::AnswerStream::ToolTracker.new
        suppressed = false
        tracker.extract_piece(delta_chunk.call([{ index: nil, id: '', name: 'create_task', arguments: '{"title":"action-zero"}' }]),
                              on_suppress: -> { suppressed = true })
        tracker.extract_piece(delta_chunk.call([{ index: 0, id: '', name: 'create_task', arguments: '' }]),
                              on_suppress: -> { suppressed = true })
        tracker.extract_piece(delta_chunk.call(ev3_order), on_suppress: -> { suppressed = true })
        tracker.extract_piece(delta_chunk.call([{ index: 0, id: nil, name: 'create_task', arguments: '{"title":"action-one"}' }]),
                              on_suppress: -> { suppressed = true })
        expect(suppressed).to be(false)
        by_id = tracker.instance_variable_get(:@id_by_key).each_with_object({}) { |(k, v), h| h[v] = tracker.instance_variable_get(:@args_by_key)[k] }
        expect(by_id).to eq('task_a' => '{"title":"action-zero"}', 'task_b' => '{"title":"action-one"}')
      end

      ev3_pair = [
        { index: 0, id: 'task_a', name: nil, arguments: '' },
        { index: 1, id: 'search_b', name: 'search_slots', arguments: '' }
      ]
      ev3_pair.permutation.each do |order|
        tracker = Captain::Runtime::AnswerStream::ToolTracker.new
        suppressed = false
        tracker.extract_piece(delta_chunk.call([
                                                 { index: nil, id: '', name: 'create_task', arguments: '{"title":"action-zero"}' },
                                                 { index: nil, id: '', name: 'search_slots', arguments: '{"query":"10:00"}' }
                                               ]), on_suppress: -> { suppressed = true })
        tracker.extract_piece(delta_chunk.call([
                                                 { index: 0, id: '', name: nil, arguments: '' },
                                                 { index: 1, id: '', name: 'search_slots', arguments: '' }
                                               ]), on_suppress: -> { suppressed = true })
        tracker.extract_piece(delta_chunk.call(order), on_suppress: -> { suppressed = true })
        expect(suppressed).to be(false)
        by_id = tracker.instance_variable_get(:@id_by_key).each_with_object({}) { |(k, v), h| h[v] = tracker.instance_variable_get(:@args_by_key)[k] }
        expect(by_id).to eq('task_a' => '{"title":"action-zero"}', 'search_b' => '{"query":"10:00"}')
      end
    end

    it 'preserves preview on late submit_final_response name and blocks leaks on refusal, duplicate, or mixed batch (R14 MEDIUM 1)' do
      status_chunk = lambda do |deltas: nil, finish_reasons: [], refusal: nil|
        chunk = RubyLLM::Chunk.new(role: :assistant, content: nil)
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_TOOL_DELTAS_IVAR, deltas) if deltas
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_CHUNK_STATUS_IVAR, { finish_reasons: finish_reasons, refusal: refusal })
        chunk
      end

      ['final_1', ''].each do |initial_id|
        calls = []
        wrapper = wrapper_for(source: 'reply_suggestion', callbacks: { answer_delta: [->(_a, text, _r) { calls << text }] })
        consume = described_class.consumer('Диана', wrapper, tool_transport: true)
        consume.call(status_chunk.call(deltas: [{ index: nil, id: initial_id, name: nil, arguments: '{"response":"Hi"}' }]))
        consume.call(status_chunk.call(deltas: [{ index: 0, id: nil, name: 'submit_final_response', arguments: '' }]))
        consume.call(status_chunk.call(deltas: [{ index: 0, id: 'final_1', name: nil, arguments: '' }]))
        consume.call(status_chunk.call(finish_reasons: ['tool_calls']))
        expect(calls.join).to eq('{"response":"Hi"}')
      end

      blocked_cases = [
        { finish: ['length'], refusal: nil, extra: [] },
        { finish: ['content_filter'], refusal: 'blocked', extra: [] },
        { finish: ['tool_calls'], refusal: nil, extra: [[{ index: 1, id: 'search_1', name: 'search_slots', arguments: '{"q":"1"}' }]] },
        { finish: ['tool_calls'], refusal: nil, extra: [[{ index: 1, id: 'final_2', name: 'submit_final_response', arguments: '{"response":"B"}' }]] }
      ]
      blocked_cases.each do |c|
        calls = []
        wrapper = wrapper_for(source: 'reply_suggestion', callbacks: { answer_delta: [->(_a, text, _r) { calls << text }] })
        consume = described_class.consumer('Диана', wrapper, tool_transport: true)
        consume.call(status_chunk.call(deltas: [{ index: nil, id: 'final_1', name: nil, arguments: '{"response":"Hi"}' }]))
        consume.call(status_chunk.call(deltas: [{ index: 0, id: nil, name: 'submit_final_response', arguments: '' }]))
        consume.call(status_chunk.call(deltas: [{ index: 0, id: 'final_1', name: nil, arguments: '' }]))
        c[:extra].each { |deltas| consume.call(status_chunk.call(deltas: deltas)) }
        consume.call(status_chunk.call(finish_reasons: c[:finish], refusal: c[:refusal]))
        expect(calls).to be_empty
      end
    end

    it 'defers contended anonymous JSON in ToolTracker until late args disambiguate and flags unresolved contention (R15 HIGH 1)' do
      delta_chunk = lambda do |deltas|
        chunk = RubyLLM::Chunk.new(role: :assistant, content: nil)
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_TOOL_DELTAS_IVAR, deltas)
        chunk
      end
      ev3_orders = [
        [{ index: 0, id: 'task_a', name: nil, arguments: '' }, { index: nil, id: 'task_b', name: nil, arguments: '' }],
        [{ index: nil, id: 'task_b', name: nil, arguments: '' }, { index: 0, id: 'task_a', name: nil, arguments: '' }]
      ]
      ev3_orders.each do |order|
        tracker = described_class::ToolTracker.new
        tracker.extract_piece(delta_chunk.call([{ index: nil, id: '', name: 'create_task', arguments: '{"title":"action-zero"}' }]),
                              on_suppress: -> {})
        tracker.extract_piece(delta_chunk.call([{ index: 0, id: '', name: 'create_task', arguments: '' }]), on_suppress: -> {})
        tracker.extract_piece(delta_chunk.call(order), on_suppress: -> {})
        tracker.extract_piece(delta_chunk.call([{ index: nil, id: 'task_b', name: 'create_task', arguments: '{"title":"action-one"}' }]),
                              on_suppress: -> {})
        by_id = tracker.instance_variable_get(:@id_by_key).each_with_object({}) { |(k, v), h| h[v] = tracker.instance_variable_get(:@args_by_key)[k] }
        expect(by_id).to eq('task_a' => '{"title":"action-zero"}', 'task_b' => '{"title":"action-one"}')
        expect(tracker.final_conflict?).to be(false)
      end

      unresolved = described_class::ToolTracker.new
      unresolved.extract_piece(delta_chunk.call([{ index: nil, id: '', name: 'create_task', arguments: '{"title":"action-zero"}' }]),
                               on_suppress: -> {})
      unresolved.extract_piece(delta_chunk.call([{ index: 0, id: '', name: 'create_task', arguments: '' }]), on_suppress: -> {})
      unresolved.extract_piece(delta_chunk.call(ev3_orders.first), on_suppress: -> {})
      expect(unresolved.final_conflict?).to be(true)
    end

    it 'blocks deferred preview on combined non-clean finish reasons or trailing refusal/error in managed stream (R15 MEDIUM 1)' do
      status_chunk = lambda do |deltas: nil, finish_reasons: [], refusal: nil, stream_managed: false|
        chunk = RubyLLM::Chunk.new(role: :assistant, content: nil)
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_TOOL_DELTAS_IVAR, deltas) if deltas
        status = { finish_reasons: finish_reasons, refusal: refusal, stream_managed: stream_managed }
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_CHUNK_STATUS_IVAR, status)
        chunk
      end

      [%w[tool_calls length], %w[tool_calls error], %w[tool_calls content_filter]].each do |reasons|
        calls = []
        wrapper = wrapper_for(source: 'reply_suggestion', callbacks: { answer_delta: [->(_a, text, _r) { calls << text }] })
        consume = described_class.consumer('Диана', wrapper, tool_transport: true)
        consume.call(status_chunk.call(deltas: [{ index: 0, id: 'final_1', name: 'submit_final_response', arguments: '{"response":"Hi"}' }]))
        consume.call(status_chunk.call(finish_reasons: reasons))
        expect(calls).to be_empty
      end

      [true, false].each do |abort_with_error|
        calls = []
        wrapper = wrapper_for(source: 'reply_suggestion', callbacks: { answer_delta: [->(_a, text, _r) { calls << text }] })
        consume = described_class.consumer('Диана', wrapper, tool_transport: true)
        meta = { finish_reasons: [], refusal: nil, on_stream_end: [], stream_tool_calls: [], stream_tool_calls_by_index: {},
                 stream_tool_calls_by_id: {}, last_stream_tool_call: nil }
        Thread.current[Llm::OpenRouterServerToolsPatch::STREAM_STACK_KEY] = [meta]
        consume.call(status_chunk.call(deltas: [{ index: 0, id: 'final_1', name: 'submit_final_response', arguments: '{"response":"SECRET"}' }],
                                       stream_managed: true))
        consume.call(status_chunk.call(finish_reasons: ['tool_calls'], stream_managed: true))
        expect(calls).to be_empty
        consume.call(status_chunk.call(finish_reasons: ['content_filter'], refusal: 'blocked', stream_managed: true)) unless abort_with_error
        meta[:on_stream_end].each { |cb| cb.call(completed: !abort_with_error, finish_reasons: ['tool_calls']) }
        expect(calls).to be_empty
      ensure
        Thread.current[Llm::OpenRouterServerToolsPatch::STREAM_STACK_KEY] = nil
      end
    end

    it 'blocks suppressed accumulated JSON on legacy non-status-aware Chunk#tool_calls conflicts (R15 MEDIUM 2)' do
      tc = ->(id:, name:, args:) { RubyLLM::ToolCall.new(id: id, name: name, arguments: args) }
      mk = ->(tool_calls: nil, content: nil) { RubyLLM::Chunk.new(role: :assistant, content: content, tool_calls: tool_calls) }

      conflict_streams = [
        [mk.call(tool_calls: { 'final_1' => tc.call(id: 'final_1', name: nil, args: '{"response":"leak"}') }),
         mk.call(tool_calls: { 'final_1' => tc.call(id: 'final_1', name: 'submit_final_response', args: ''),
                               'search_1' => tc.call(id: 'search_1', name: 'search_slots', args: '{}') })],
        [mk.call(tool_calls: { 'search_1' => tc.call(id: 'search_1', name: 'search_slots', args: '{}') }),
         mk.call(tool_calls: { 'final_1' => tc.call(id: 'final_1', name: nil, args: '{"response":"leak"}') }),
         mk.call(tool_calls: { 'final_1' => tc.call(id: 'final_1', name: 'submit_final_response', args: '') })],
        [mk.call(tool_calls: { 'final_1' => tc.call(id: 'final_1', name: nil, args: '{"response":"one"}'),
                               'final_2' => tc.call(id: 'final_2', name: nil, args: '{"response":"two"}') }),
         mk.call(tool_calls: { 'final_1' => tc.call(id: 'final_1', name: 'submit_final_response', args: ''),
                               'final_2' => tc.call(id: 'final_2', name: 'submit_final_response', args: '') })]
      ]
      conflict_streams.each do |chunks|
        calls = []
        wrapper = wrapper_for(source: 'reply_suggestion', callbacks: { answer_delta: [->(_a, text, _r) { calls << text }] })
        consume = described_class.consumer('Диана', wrapper)
        chunks.each { |c| consume.call(c) }
        expect(calls).to be_empty
      end

      calls = []
      wrapper = wrapper_for(source: 'reply_suggestion', callbacks: { answer_delta: [->(_a, text, _r) { calls << text }] })
      consume = described_class.consumer('Диана', wrapper)
      consume.call(mk.call(tool_calls: { 'final_1' => tc.call(id: 'final_1', name: nil, args: '{"response":"ok"}') }))
      consume.call(mk.call(tool_calls: { 'final_1' => tc.call(id: 'final_1', name: 'submit_final_response', args: '') }))
      expect(calls).to eq(['{"response":"ok"}'])
    end

    it 'keeps same-event indexed and anonymous deltas separate in ToolTracker across both orders and empty chunks (R16 HIGH 1)' do
      delta_chunk = lambda do |deltas|
        chunk = RubyLLM::Chunk.new(role: :assistant, content: nil)
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_TOOL_DELTAS_IVAR, deltas) if deltas
        chunk
      end
      d1a = { index: 0, id: 'task_a', name: 'create_task', arguments: '' }
      d1b = { index: nil, id: '', name: 'create_task', arguments: '{"title":"action-one"}' }
      d2 = [{ index: 0, id: 'task_a', name: nil, arguments: '{"title":"action-zero"}' }]
      late_b_variants = [
        [{ index: 1, id: 'task_b', name: 'create_task', arguments: '' }],
        [{ index: nil, id: 'task_b', name: 'create_task', arguments: '' }]
      ]

      args_by_id = lambda do |t|
        args = t.instance_variable_get(:@args_by_key)
        t.instance_variable_get(:@id_by_key).each_with_object({}) { |(k, v), h| h[v] = args[k] }
      end

      [[d1a, d1b], [d1b, d1a]].each do |order|
        late_b_variants.each do |d3|
          tracker = described_class::ToolTracker.new
          [order, nil, d2, d3].each { |deltas| tracker.extract_piece(delta_chunk.call(deltas), on_suppress: -> {}) }
          expect(args_by_id.call(tracker)).to eq('task_a' => '{"title":"action-zero"}', 'task_b' => '{"title":"action-one"}')
          expect(tracker.final_conflict?).to be(false)
        end
      end

      d1b_part1 = { index: nil, id: '', name: 'create_task', arguments: '{"title":' }
      [[d1a, d1b_part1], [d1b_part1, d1a]].each do |order|
        tracker = described_class::ToolTracker.new
        [order, [{ index: nil, id: '', name: nil, arguments: '"action-one"}' }], d2, late_b_variants.first].each do |deltas|
          tracker.extract_piece(delta_chunk.call(deltas), on_suppress: -> {})
        end
        expect(args_by_id.call(tracker)).to eq('task_a' => '{"title":"action-zero"}', 'task_b' => '{"title":"action-one"}')
        expect(tracker.final_conflict?).to be(false)
      end
    end

    it 'suppresses all early-named submit_final_response preview frames in conflicted legacy Chunk#tool_calls streams (R16 MEDIUM 1)' do
      tc = ->(id:, name:, args:) { RubyLLM::ToolCall.new(id: id, name: name, arguments: args) }
      mk = ->(tool_calls: nil, content: nil) { RubyLLM::Chunk.new(role: :assistant, content: content, tool_calls: tool_calls) }
      final_one = tc.call(id: 'final_1', name: 'submit_final_response', args: '{"response":"leak-one"}')
      final_two = tc.call(id: 'final_2', name: 'submit_final_response', args: '{"response":"leak-two"}')
      search_call = tc.call(id: 'search_1', name: 'search_slots', args: '{}')

      conflict_streams = [
        [mk.call(tool_calls: { 'final_1' => final_one, 'search_1' => search_call })],
        [mk.call(tool_calls: { 'search_1' => search_call, 'final_1' => final_one })],
        [mk.call(tool_calls: { 'search_1' => search_call }), mk.call(tool_calls: { 'final_1' => final_one })],
        [mk.call(tool_calls: { 'final_1' => final_one, 'final_2' => final_two })]
      ]
      conflict_streams.each do |chunks|
        calls = []
        wrapper = wrapper_for(source: 'reply_suggestion', callbacks: { answer_delta: [->(_a, text, _r) { calls << text }] })
        consume = described_class.consumer('Диана', wrapper)
        chunks.each { |c| consume.call(c) }
        expect(calls).to be_empty
      end

      clean_calls = []
      wrapper = wrapper_for(source: 'reply_suggestion', callbacks: { answer_delta: [->(_a, text, _r) { clean_calls << text }] })
      clean_consume = described_class.consumer('Диана', wrapper)
      clean_consume.call(mk.call(tool_calls: { 'final_1' => tc.call(id: 'final_1', name: 'submit_final_response', args: '{"response":"clean"}') }))
      expect(clean_calls).to eq(['{"response":"clean"}'])

      text_calls = []
      text_wrapper = wrapper_for(source: 'reply_suggestion', callbacks: { answer_delta: [->(_a, text, _r) { text_calls << text }] })
      text_consume = described_class.consumer('Диана', text_wrapper)
      text_consume.call(mk.call(content: 'Привет'))
      expect(text_calls).to eq(['Привет'])
    end

    it 'keeps opening-brace, late-name, and whitespace-only continuations on open JSON in ToolTracker across both orders (R17 HIGH 1)' do
      delta_chunk = lambda do |deltas|
        chunk = RubyLLM::Chunk.new(role: :assistant, content: nil)
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_TOOL_DELTAS_IVAR, deltas)
        chunk
      end
      args_by_id = lambda do |t|
        args = t.instance_variable_get(:@args_by_key)
        t.instance_variable_get(:@id_by_key).each_with_object({}) { |(k, v), h| h[v] = args[k] }
      end

      d1a = { index: 0, id: 'task_a', name: 'create_task', arguments: '' }
      d_a_args = [{ index: 0, id: 'task_a', name: nil, arguments: '{"title":"action-zero"}' }]
      d_bind_b = [{ index: 1, id: 'task_b', name: 'create_task', arguments: '' }]

      scenarios = [
        [{ index: nil, id: '', name: 'create_task', arguments: '{"title":"nested","meta":' },
         [[{ index: nil, id: '', name: nil, arguments: '{"k":"v"}}' }]], '{"title":"nested","meta":{"k":"v"}}'],
        [{ index: nil, id: '', name: 'create_task', arguments: '{"title":"foo' },
         [[{ index: nil, id: '', name: nil, arguments: '{bar"}' }]], '{"title":"foo{bar"}'],
        [{ index: nil, id: '', name: nil, arguments: '{"title":' },
         [[{ index: nil, id: '', name: 'create_task', arguments: '"action-one"}' }]], '{"title":"action-one"}'],
        [{ index: nil, id: '', name: 'create_task', arguments: '{"title":"alpha' },
         [[{ index: nil, id: '', name: nil, arguments: ' ' }],
          [{ index: nil, id: '', name: nil, arguments: 'beta"}' }]], '{"title":"alpha beta"}']
      ]

      scenarios.each do |d1b, conts, expected_b|
        [[d1a, d1b], [d1b, d1a]].each do |order|
          tracker = described_class::ToolTracker.new
          [order, *conts, d_a_args, d_bind_b].each { |deltas| tracker.extract_piece(delta_chunk.call(deltas), on_suppress: -> {}) }
          expect(args_by_id.call(tracker)).to eq('task_a' => '{"title":"action-zero"}', 'task_b' => expected_b)
          expect(tracker.final_conflict?).to be(false)
        end
      end
    end

    it 'registers tool calls alongside text on legacy chunks and suppresses same-event empty-index preview conflicts (R17 MEDIUM 1)' do
      tc = ->(id:, name:, args:) { RubyLLM::ToolCall.new(id: id, name: name, arguments: args) }
      mk = ->(tool_calls: nil, content: nil) { RubyLLM::Chunk.new(role: :assistant, content: content, tool_calls: tool_calls) }
      search = tc.call(id: 'search_1', name: 'search_slots', args: '{}')

      mixed_text_streams = [
        [mk.call(content: 'Проверяю слоты...', tool_calls: { 'search_1' => search }),
         mk.call(tool_calls: { 'final_1' => tc.call(id: 'final_1', name: 'submit_final_response', args: '{"response":"leak-early"}') })],
        [mk.call(content: 'Проверяю слоты...', tool_calls: { 'search_1' => search }),
         mk.call(tool_calls: { 'final_1' => tc.call(id: 'final_1', name: nil, args: '{"response":"leak-late"}') }),
         mk.call(tool_calls: { 'final_1' => tc.call(id: 'final_1', name: 'submit_final_response', args: '') })]
      ]
      mixed_text_streams.each do |chunks|
        calls = []
        wrapper = wrapper_for(source: 'reply_suggestion', callbacks: { answer_delta: [->(_a, text, _r) { calls << text }] })
        consume = described_class.consumer('Диана', wrapper)
        chunks.each { |c| consume.call(c) }
        expect(calls).to be_empty
      end

      delta_chunk = lambda do |deltas|
        chunk = RubyLLM::Chunk.new(role: :assistant, content: nil)
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_TOOL_DELTAS_IVAR, deltas)
        chunk
      end
      empty_idx = { index: 0, id: nil, name: nil, arguments: '' }
      final_delta = { index: nil, id: nil, name: 'submit_final_response', arguments: '{"response":"same-event-leak"}' }

      [[empty_idx, final_delta], [final_delta, empty_idx]].each do |order|
        tracker = described_class::ToolTracker.new
        suppressed = false
        piece = tracker.extract_piece(delta_chunk.call(order), on_suppress: -> { suppressed = true })
        expect(piece).to be_nil
        expect(suppressed).to be(true)
        expect(tracker.final_conflict?).to be(true)

        calls = []
        wrapper = wrapper_for(source: 'reply_suggestion', callbacks: { answer_delta: [->(_a, text, _r) { calls << text }] })
        described_class.consumer('Диана', wrapper).call(delta_chunk.call(order))
        expect(calls).to be_empty
      end

      reconcilable_tracker = described_class::ToolTracker.new
      first_piece = reconcilable_tracker.extract_piece(delta_chunk.call([final_delta]), on_suppress: -> {})
      reconcilable_tracker.extract_piece(delta_chunk.call([empty_idx]), on_suppress: -> {})
      reconcilable_tracker.extract_piece(delta_chunk.call([{ index: 0, id: 'final_1', name: nil, arguments: '' }]), on_suppress: -> {})
      expect(first_piece).to eq('{"response":"same-event-leak"}')
      expect(reconcilable_tracker.final_conflict?).to be(false)
    end

    it 'keeps exact-name complete JSON bound to empty slot instead of corrupting open partial JSON in ToolTracker (R18 HIGH 1)' do
      delta_chunk = lambda do |deltas|
        chunk = RubyLLM::Chunk.new(role: :assistant, content: nil)
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_TOOL_DELTAS_IVAR, deltas)
        chunk
      end
      args_by_id = lambda do |t|
        args = t.instance_variable_get(:@args_by_key)
        t.instance_variable_get(:@id_by_key).each_with_object({}) { |(k, v), h| h[v] = args[k] }
      end

      d1b = { index: 1, id: 'task_b', name: 'create_task', arguments: '' }
      d2 = [{ index: nil, id: nil, name: 'create_task', arguments: '{"title":"second"}' }]
      d3 = [{ index: 0, id: 'task_a', name: 'create_task', arguments: ' beta"}' }]

      [
        { index: 0, id: 'task_a', name: nil, arguments: '{"title":"alpha' },
        { index: 0, id: 'task_a', name: 'create_task', arguments: '{"title":"alpha' }
      ].each do |d1a|
        [[d1a, d1b], [d1b, d1a]].each do |order|
          tracker = described_class::ToolTracker.new
          [order, d2, d3].each { |deltas| tracker.extract_piece(delta_chunk.call(deltas), on_suppress: -> {}) }
          expect(args_by_id.call(tracker)).to eq('task_a' => '{"title":"alpha beta"}', 'task_b' => '{"title":"second"}')
          expect(tracker.final_conflict?).to be(false)
        end
      end
    end

    it 'keeps {} continuation fragments inside open JSON strings across both open orders in ToolTracker (R19 HIGH 1)' do
      delta_chunk = lambda do |deltas|
        chunk = RubyLLM::Chunk.new(role: :assistant, content: nil)
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_TOOL_DELTAS_IVAR, deltas)
        chunk
      end
      args_by_id = lambda do |t|
        args = t.instance_variable_get(:@args_by_key)
        t.instance_variable_get(:@id_by_key).each_with_object({}) { |(k, v), h| h[v] = args[k] }
      end

      d1a = { index: 0, id: 'task_a', name: 'create_task', arguments: '{"title":"alpha ' }
      d3 = [
        { index: 0, id: 'task_a', name: nil, arguments: ' beta"}' },
        { index: 1, id: 'task_b', name: 'create_task', arguments: '{"title":"second"}' }
      ]

      [
        [{ index: 1, id: 'task_b', name: 'create_task', arguments: '' }, [{ index: nil, id: nil, name: nil, arguments: '{}' }]],
        [{ index: 1, id: 'task_b', name: nil, arguments: '' }, [{ index: nil, id: nil, name: nil, arguments: '{}' }]],
        [{ index: 1, id: 'task_b', name: nil, arguments: '' }, [{ index: nil, id: nil, name: 'create_task', arguments: '{}' }]]
      ].each do |d1b, d2|
        [[d1a, d1b], [d1b, d1a]].each do |order|
          tracker = described_class::ToolTracker.new
          [order, d2, d3].each { |deltas| tracker.extract_piece(delta_chunk.call(deltas), on_suppress: -> {}) }
          expect(args_by_id.call(tracker)).to eq('task_a' => '{"title":"alpha {} beta"}', 'task_b' => '{"title":"second"}')
          expect(tracker.final_conflict?).to be(false)
        end
      end
    end

    it 'uses O(1) direct reserved slots without 2K rescans on distinct-name continuations in ToolTracker (R20 MEDIUM 2)' do
      delta_chunk = lambda do |deltas|
        chunk = RubyLLM::Chunk.new(role: :assistant, content: nil)
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_TOOL_DELTAS_IVAR, deltas)
        chunk
      end

      k = 32
      tracker = described_class::ToolTracker.new
      open_deltas = (0...k).map { |i| { index: i, id: "id_#{i}", name: "tool_#{i}", arguments: %({"title":"a_#{i}) } } +
                    (0...k).map { |i| { index: k + i, id: "uid_#{i}", name: nil, arguments: %({"n":#{i},"x":) } }
      tracker.extract_piece(delta_chunk.call(open_deltas), on_suppress: -> {})

      compat_visits = 0
      allow(Llm::OpenRouterServerToolsPatch).to receive(:compatible_slot?).and_wrap_original do |orig, *args|
        compat_visits += 1
        orig.call(*args)
      end
      vc_calls = 0
      allow(Llm::OpenRouterStreamJsonPrefix).to receive(:valid_continuation?).and_wrap_original do |orig, *args|
        vc_calls += 1
        orig.call(*args)
      end

      cont_deltas = (0...k).map { |i| { index: nil, id: nil, name: "tool_#{i}", arguments: ' b"}' } }
      tracker.extract_piece(delta_chunk.call(cont_deltas), on_suppress: -> {})
      expect(compat_visits).to eq(0)
      expect(vc_calls).to eq(k)
    end

    it 'recovers across all 3 mid-emoji UTF-8 splits and survives raw 0xFF invalid UTF-8 in ToolTracker (R20 LOW 3 & LOW 4)' do
      delta_chunk = lambda do |deltas|
        chunk = RubyLLM::Chunk.new(role: :assistant, content: nil)
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_TOOL_DELTAS_IVAR, deltas)
        chunk
      end

      full = '{"v":"😀"}'
      [1, 2, 3].each do |split_at|
        cut = 6 + split_at
        p1 = full.byteslice(0, cut).force_encoding(Encoding::UTF_8)
        p2 = full.byteslice(cut, full.bytesize - cut - 2).force_encoding(Encoding::UTF_8)
        emoji_tracker = described_class::ToolTracker.new
        [
          [{ index: 0, id: 'emoji_1', name: 'create_task', arguments: p1 }, { index: nil, id: nil, name: 'other_tool', arguments: '{}' }],
          [{ index: 0, id: 'emoji_1', name: nil, arguments: p2 }],
          [{ index: nil, id: nil, name: nil, arguments: '"}' }]
        ].each { |deltas| emoji_tracker.extract_piece(delta_chunk.call(deltas), on_suppress: -> {}) }
        args_by_id = emoji_tracker.instance_variable_get(:@id_by_key).each_with_object({}) do |(key, id), map|
          map[id] = emoji_tracker.instance_variable_get(:@args_by_key)[key]
        end
        expect(args_by_id['emoji_1']).to eq(full)
        expect(emoji_tracker.instance_variable_get(:@id_by_key).size).to eq(2)
      end

      bad = "\xFF".dup.force_encoding(Encoding::UTF_8)
      bad_tracker = described_class::ToolTracker.new
      expect do
        bad_tracker.extract_piece(
          delta_chunk.call([
                             { index: nil, id: nil, name: nil, arguments: bad },
                             { index: 0, id: 'call_1', name: 'create_task', arguments: '' }
                           ]),
          on_suppress: -> {}
        )
      end.not_to raise_error
    end

    it 'opens a separate slot for an incompatible late-ID call in ToolTracker (R21 HIGH 2)' do
      delta_chunk = lambda do |deltas|
        chunk = RubyLLM::Chunk.new(role: :assistant, content: nil)
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_TOOL_DELTAS_IVAR, deltas)
        chunk
      end

      tracker = described_class::ToolTracker.new
      tracker.extract_piece(delta_chunk.call([{ index: 0, id: nil, name: 'create_task', arguments: '{"title":"alpha"' }]), on_suppress: -> {})
      tracker.extract_piece(delta_chunk.call([{ index: nil, id: 'b', name: nil, arguments: '{"title":"second"}' }]), on_suppress: -> {})
      expect(tracker.instance_variable_get(:@id_by_key).size).to eq(2)

      tracker.extract_piece(delta_chunk.call([
                                               { index: 0, id: 'a', name: 'create_task', arguments: '}' },
                                               { index: 1, id: 'b', name: 'create_task', arguments: '' }
                                             ]), on_suppress: -> {})
      args = tracker.instance_variable_get(:@args_by_key)
      by_id = tracker.instance_variable_get(:@id_by_key).each_with_object({}) { |(k, v), h| h[v] = args[k] }
      expect(by_id).to eq('a' => '{"title":"alpha"}', 'b' => '{"title":"second"}')
    end

    it 'skips finalized-conflict scans on normal tools and preserves repeated-ID order in O(1) in ToolTracker (R21 MEDIUM 1)' do
      delta_chunk = lambda do |deltas|
        chunk = RubyLLM::Chunk.new(role: :assistant, content: nil)
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_TOOL_DELTAS_IVAR, deltas)
        chunk
      end

      k = 32
      tracker = described_class::ToolTracker.new
      open_deltas = (0...(2 * k)).map { |i| { index: i, id: "id_#{i}", name: "tool_#{i}", arguments: %({"a":"v_#{i}) } }
      tracker.extract_piece(delta_chunk.call(open_deltas), on_suppress: -> {})

      scan_calls = 0
      allow(tracker).to receive(:unindexed_final_candidate?).and_wrap_original do |orig, *args|
        scan_calls += 1
        orig.call(*args)
      end
      allow(tracker).to receive(:deferred_final_placeholder?).and_wrap_original do |orig, *args|
        scan_calls += 1
        orig.call(*args)
      end

      cont_deltas = (0...k).map { |i| { index: nil, id: nil, name: "tool_#{i}", arguments: '"}' } }
      tracker.extract_piece(delta_chunk.call(cont_deltas), on_suppress: -> {})
      expect(scan_calls).to eq(0)

      dup_tracker = described_class::ToolTracker.new
      dup_tracker.extract_piece(delta_chunk.call([
                                                   { index: 0, id: nil, name: 't1', arguments: '{"a":1' },
                                                   { index: 1, id: 'dup', name: 't2', arguments: '{"b":2' }
                                                 ]), on_suppress: -> {})
      dup_tracker.extract_piece(delta_chunk.call([{ index: 0, id: 'dup', name: nil, arguments: '}' }]), on_suppress: -> {})
      dup_tracker.extract_piece(delta_chunk.call([{ index: nil, id: 'dup', name: nil, arguments: '}' }]), on_suppress: -> {})
      args = dup_tracker.instance_variable_get(:@args_by_key)
      by_idx = dup_tracker.instance_variable_get(:@key_by_index)
      expect([args[by_idx[0]], args[by_idx[1]]]).to eq(['{"a":1}', '{"b":2}'])
    end

    it 'keeps a 3-chunk UTF-8 emoji split in a single slot in ToolTracker (R21 LOW 1)' do
      delta_chunk = lambda do |deltas|
        chunk = RubyLLM::Chunk.new(role: :assistant, content: nil)
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_TOOL_DELTAS_IVAR, deltas)
        chunk
      end

      p1 = "{\"v\":\"\xF0".dup.force_encoding(Encoding::UTF_8)
      p2 = "\x9F".dup.force_encoding(Encoding::UTF_8)
      p3 = "\x98\x80\"}".dup.force_encoding(Encoding::UTF_8)
      tracker = described_class::ToolTracker.new
      tracker.extract_piece(delta_chunk.call([{ index: 0, id: 'em_3', name: 'create_task', arguments: p1 }]), on_suppress: -> {})
      tracker.extract_piece(delta_chunk.call([{ index: nil, id: nil, name: 'create_task', arguments: p2 }]), on_suppress: -> {})
      tracker.extract_piece(delta_chunk.call([{ index: nil, id: nil, name: 'create_task', arguments: p3 }]), on_suppress: -> {})

      expect(tracker.instance_variable_get(:@id_by_key).size).to eq(1)
      expect(tracker.instance_variable_get(:@args_by_key).values.first).to eq('{"v":"😀"}')
    end

    it 'keeps final-response placeholder conflict checks O(1) after conflict in ToolTracker (R22 MEDIUM 1)' do
      delta_chunk = lambda do |deltas|
        chunk = RubyLLM::Chunk.new(role: :assistant, content: nil)
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_TOOL_DELTAS_IVAR, deltas)
        chunk
      end

      [8, 32, 64].each do |k|
        tracker = described_class::ToolTracker.new
        tracker.extract_piece(
          delta_chunk.call([{ index: nil, id: nil, name: 'submit_final_response', arguments: '{"response":"ok"}' }]),
          on_suppress: -> {}
        )
        visits = 0
        tp = TracePoint.new(:call) do |t|
          next unless t.defined_class == described_class::ToolTracker

          visits += 1 if %i[unindexed_final_candidate? deferred_final_placeholder?].include?(t.method_id)
        end
        tp.enable do
          k.times { |i| tracker.extract_piece(delta_chunk.call([{ index: i, id: nil, name: nil, arguments: '' }]), on_suppress: -> {}) }
        end
        expect(visits).to eq(4)
        expect(tracker.final_conflict?).to be(true)
      end
    end

    it 'avoids quadratic scans on shared-ID unindexed lookups in ToolTracker (R22 MEDIUM 1)' do
      delta_chunk = lambda do |deltas|
        chunk = RubyLLM::Chunk.new(role: :assistant, content: nil)
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_TOOL_DELTAS_IVAR, deltas)
        chunk
      end

      [8, 32, 64].each do |k|
        tracker = described_class::ToolTracker.new
        open_d = (0...k).map { |i| { index: i, id: 'shared', name: 't', arguments: %({"i":#{i}}) } } +
                 [{ index: nil, id: 'other', name: 't', arguments: '{"o":1}' }]
        tracker.extract_piece(delta_chunk.call(open_d), on_suppress: -> {})

        visits = 0
        allow(Llm::OpenRouterServerToolsPatch).to receive(:unique_provisional_slot).and_wrap_original do |orig, avail, &blk|
          orig.call(avail) do |item|
            visits += 1
            blk.call(item)
          end
        end

        more_d = (k...(2 * k)).map { |i| { index: i, id: 'shared', name: 't', arguments: %({"i":#{i}}) } }
        tracker.extract_piece(delta_chunk.call(more_d), on_suppress: -> {})
        expect(visits).to eq(0)
        expect(tracker.instance_variable_get(:@id_by_key).size).to eq((2 * k) + 1)
      end
    end

    it 'keeps ToolTracker mixed-batch matching O(K) with exact 2K args (R22 MEDIUM 2)' do
      delta_chunk = lambda do |deltas|
        chunk = RubyLLM::Chunk.new(role: :assistant, content: nil)
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_TOOL_DELTAS_IVAR, deltas)
        chunk
      end

      [[:num, 32], [:str, 32]].each do |mode, k|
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

        tracker = described_class::ToolTracker.new
        tracker.extract_piece(
          delta_chunk.call(pairs.each_with_index.map { |(prefix, _), i| { index: i, id: nil, name: 'create_task', arguments: prefix } }),
          on_suppress: -> {}
        )
        checks = 0
        allow(Llm::OpenRouterStreamJsonPrefix).to receive(:valid_continuation?).and_wrap_original do |orig, *args|
          checks += 1
          orig.call(*args)
        end
        mixed_d = pairs.reverse.map { |_, close| { index: nil, id: nil, name: 'create_task', arguments: close } } +
                  (0...k).map { |j| { index: nil, id: "solo_#{j}", name: nil, arguments: %({"solo":#{j}}) } }
        tracker.extract_piece(delta_chunk.call(mixed_d), on_suppress: -> {})
        expect(checks).to eq(k)

        final_d = (0...k).map { |i| { index: i, id: "open_#{i}", name: 'create_task', arguments: '' } } +
                  (0...k).map { |j| { index: k + j, id: "solo_#{j}", name: 'create_task', arguments: '' } }
        tracker.extract_piece(delta_chunk.call(final_d), on_suppress: -> {})
        args_map = tracker.instance_variable_get(:@args_by_key)
        by_id = tracker.instance_variable_get(:@id_by_key).each_with_object({}) { |(key, id), h| h[id] = args_map[key] }
        expect(by_id.size).to eq(2 * k)
        expect((0...k).map { |i| [by_id["open_#{i}"], by_id["solo_#{i}"]] }).to eq(
          pairs.each_with_index.map { |(prefix, close), i| [prefix + close, %({"solo":#{i}})] }
        )
      end
    end

    it 'rejects invalid UTF-8 final payloads in ToolTracker and keeps 4-chunk emoji intact (R22 LOW 1)' do
      delta_chunk = lambda do |deltas|
        chunk = RubyLLM::Chunk.new(role: :assistant, content: nil)
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_TOOL_DELTAS_IVAR, deltas)
        chunk
      end

      ["\xFF", "\xC0\xAF", "\xED\xA0\x80", "\xF4\x90\x80\x80"].each do |bad|
        bad_tracker = described_class::ToolTracker.new
        bad_tail = (+'' << bad.b << '"}'.b).force_encoding(Encoding::UTF_8)
        bad_tracker.extract_piece(
          delta_chunk.call([{ index: 0, id: 'f1', name: 'submit_final_response', arguments: '{"response":"' }]),
          on_suppress: -> {}
        )
        bad_tracker.extract_piece(delta_chunk.call([{ index: 0, id: 'f1', name: nil, arguments: bad_tail }]), on_suppress: -> {})
        expect(bad_tracker.resolved_final_arguments).to be_nil
      end

      em_tracker = described_class::ToolTracker.new
      ["{\"response\":\"\xF0", "\x9F", "\x98", "\x80\"}"].each_with_index do |part, idx|
        args = part.dup.force_encoding(Encoding::UTF_8)
        delta = { index: (0 if idx.zero?), id: ('em4' if idx.zero?), name: 'submit_final_response', arguments: args }
        em_tracker.extract_piece(delta_chunk.call([delta]), on_suppress: -> {})
      end
      expect(em_tracker.resolved_final_arguments).to eq('{"response":"😀"}')
    end

    it 'registers reverse-ordered late shared IDs in O(1) in ToolTracker and routes next delta to original late slot (R24 MEDIUM 1)' do
      delta_chunk = lambda do |deltas|
        chunk = RubyLLM::Chunk.new(role: :assistant, content: nil)
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_TOOL_DELTAS_IVAR, deltas)
        chunk
      end

      [8, 32, 64].each do |k|
        tracker = described_class::ToolTracker.new
        open_d = (0...k).map { |i| { index: i, id: nil, name: 't', arguments: %({"i":#{i}) } }
        tracker.extract_piece(delta_chunk.call(open_d), on_suppress: -> {})

        order_map = tracker.instance_variable_get(:@slot_order_by_key)
        rank_reads = 0
        order_map.define_singleton_method(:[]) do |key|
          rank_reads += 1
          super(key)
        end

        reverse_bind = (k - 1).downto(0).map { |i| { index: i, id: 'shared', name: nil, arguments: '' } }
        tracker.extract_piece(delta_chunk.call(reverse_bind), on_suppress: -> {})
        expect(rank_reads).to eq(k)

        tracker.extract_piece(delta_chunk.call([{ index: nil, id: 'shared', name: nil, arguments: ',"late":true}' }]), on_suppress: -> {})
        args_by_key = tracker.instance_variable_get(:@args_by_key)
        key_by_index = tracker.instance_variable_get(:@key_by_index)
        actual_args = (0...k).map { |i| args_by_key[key_by_index[i]] }
        expected_args = (0...(k - 1)).map { %({"i":#{it}) } + [%({"i":#{k - 1},"late":true})]
        expect(actual_args).to eq(expected_args)
      end
    end

    it 'keeps ToolTracker mixed value-string and :ordinal standalone-object batches strictly O(K) (R24 MEDIUM 2)' do
      delta_chunk = lambda do |deltas|
        chunk = RubyLLM::Chunk.new(role: :assistant, content: nil)
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_TOOL_DELTAS_IVAR, deltas)
        chunk
      end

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

        tracker = described_class::ToolTracker.new
        tracker.extract_piece(
          delta_chunk.call(pairs.each_with_index.map { |(prefix, _), i| { index: i, id: nil, name: 'create_task', arguments: prefix } }),
          on_suppress: -> {}
        )
        checks = 0
        allow(Llm::OpenRouterStreamJsonPrefix).to receive(:valid_continuation?).and_wrap_original do |orig, *args|
          checks += 1
          orig.call(*args)
        end
        mixed_d = pairs.reverse.map { |_, close| { index: nil, id: nil, name: 'create_task', arguments: close } } +
                  (0...k).map { |j| { index: nil, id: "solo_#{j}", name: nil, arguments: %({":ordinal":#{j}}) } }
        tracker.extract_piece(delta_chunk.call(mixed_d), on_suppress: -> {})
        expect(checks).to eq(k)

        final_d = (0...k).map { |i| { index: i, id: "open_#{i}", name: 'create_task', arguments: '' } } +
                  (0...k).map { |j| { index: k + j, id: "solo_#{j}", name: 'create_task', arguments: '' } }
        tracker.extract_piece(delta_chunk.call(final_d), on_suppress: -> {})
        args_map = tracker.instance_variable_get(:@args_by_key)
        by_id = tracker.instance_variable_get(:@id_by_key).each_with_object({}) { |(key, id), h| h[id] = args_map[key] }
        expect(by_id.size).to eq(2 * k)
        expect((0...k).map { |i| [by_id["open_#{i}"], by_id["solo_#{i}"]] }).to eq(
          pairs.each_with_index.map { |(prefix, close), i| [prefix + close, %({":ordinal":#{i}})] }
        )
      end
    end

    it 'keeps ToolTracker mixed batches O(K) for valid_continuation? and compatible_slot? in both orders (R25 M1)' do
      delta_chunk = lambda do |deltas|
        chunk = RubyLLM::Chunk.new(role: :assistant, content: nil)
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_TOOL_DELTAS_IVAR, deltas)
        chunk
      end

      [8, 16, 32, 64].each do |k|
        pairs = (0...k).map do |i|
          prefix = +'{"k":'
          close = +'}'
          6.times do |bit|
            prefix << ((i >> bit).allbits?(1) ? '[' : '{"a":')
            close.prepend((i >> bit).allbits?(1) ? ']' : '}')
          end
          [prefix << %("v_#{i}), close.prepend('"')]
        end
        open_d = pairs.each_with_index.map { |(pre, _), i| { index: i, id: nil, name: 'create_task', arguments: pre } }
        closings = pairs.reverse.map { |_, cl| { index: nil, id: nil, name: 'create_task', arguments: cl } }
        solos = (0...k).map { |j| { index: nil, id: "solo_#{j}", name: nil, arguments: %({":ordinal":#{j}}) } }
        final_d = (0...k).map { |i| { index: i, id: "open_#{i}", name: 'create_task', arguments: '' } } +
                  (0...k).map { |j| { index: k + j, id: "solo_#{j}", name: 'create_task', arguments: '' } }

        [closings + solos, closings.zip(solos).flatten(1)].each do |mixed_d|
          tracker = described_class::ToolTracker.new
          tracker.extract_piece(delta_chunk.call(open_d), on_suppress: -> {})
          vc = 0
          cs = 0
          allow(Llm::OpenRouterStreamJsonPrefix).to(receive(:valid_continuation?).and_wrap_original { |o, *a| (vc += 1) && o.call(*a) })
          allow(Llm::OpenRouterServerToolsPatch).to(receive(:compatible_slot?).and_wrap_original { |o, *a| (cs += 1) && o.call(*a) })

          tracker.extract_piece(delta_chunk.call(mixed_d), on_suppress: -> {})
          expect([vc, cs]).to eq([k, 0])

          tracker.extract_piece(delta_chunk.call(final_d), on_suppress: -> {})
          args_map = tracker.instance_variable_get(:@args_by_key)
          by_id = tracker.instance_variable_get(:@id_by_key).each_with_object({}) { |(key, id), h| h[id] = args_map[key] }
          expect(by_id.size).to eq(2 * k)
          expect((0...k).map { |i| [by_id["open_#{i}"], by_id["solo_#{i}"]] }).to eq(
            pairs.each_with_index.map { |(prefix, close), i| [prefix + close, %({":ordinal":#{i}})] }
          )
        end
      end
    end

    it 'resolves two anonymous deltas in one SSE event cleanly in ToolTracker without contention (R26 M1)' do
      delta_chunk = lambda do |deltas|
        chunk = RubyLLM::Chunk.new(role: :assistant, content: nil)
        chunk.instance_variable_set(Llm::OpenRouterServerToolsPatch::STREAM_TOOL_DELTAS_IVAR, deltas)
        chunk
      end

      tracker = described_class::ToolTracker.new
      tracker.extract_piece(delta_chunk.call([
                                               { index: 0, id: 'a', name: 'writer', arguments: '{"msg":"one' },
                                               { index: 1, id: 'b', name: 'counter', arguments: '{"count"' },
                                               { index: 2, id: 'c', name: 'flag', arguments: '{"state":tru' },
                                               { index: 3, id: 'd', name: 'fourth', arguments: '' }
                                             ]), on_suppress: -> {})
      tracker.extract_piece(delta_chunk.call([
                                               { index: nil, id: nil, name: nil, arguments: '", "next"' },
                                               { index: nil, id: nil, name: nil, arguments: ':1}' }
                                             ]), on_suppress: -> {})
      tracker.extract_piece(delta_chunk.call([
                                               { index: 0, id: 'a', name: 'writer', arguments: ':2}' },
                                               { index: 2, id: 'c', name: 'flag', arguments: 'e}' }
                                             ]), on_suppress: -> {})

      args_map = tracker.instance_variable_get(:@args_by_key)
      by_id = tracker.instance_variable_get(:@id_by_key).each_with_object({}) { |(key, id), h| h[id] = args_map[key] }
      expect(by_id).to eq('a' => '{"msg":"one", "next":2}', 'b' => '{"count":1}', 'c' => '{"state":true}', 'd' => '')
      expect(tracker.unresolved_contention?).to be(false)
      expect(tracker.final_conflict?).to be(false)
    end
  end
end

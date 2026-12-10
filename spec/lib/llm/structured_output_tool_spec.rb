# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Llm::StructuredOutputTool do
  let(:messages) { [] }
  let(:chat) { instance_double(RubyLLM::Chat, model: 'deepseek/deepseek-v4.1-flash-1017', messages: messages, params: {}) }
  let(:tool) { described_class.new(schema: Captain::ResponseSchema, chat: chat) }
  let(:valid_payload) do
    {
      'patient_language' => 'ru',
      'response' => 'Свободные слоты на завтра: 11:00 и 15:30.',
      'response_mode' => 'reply',
      'reasoning' => 'Checked doctor schedule via get_available_slots.',
      'artifact_ids' => []
    }
  end

  it 'exposes the exact JSON schema and read-only risk metadata' do
    expect(tool.name).to eq('submit_final_response')
    expect(tool.params_schema).to eq(Llm::StructuredOutputSchema.definition_for(Captain::ResponseSchema))
    expect(Llm::ToolRiskPolicy.read_only?(tool)).to be(true)
    expect(Llm::ToolRiskPolicy.mutating?(tool)).to be(false)
  end

  it 'halts the tool loop with normalized structured content on valid arguments' do
    result = tool.call(valid_payload)

    expect(result).to be_a(RubyLLM::Tool::Halt)
    expect(result.content).to be_a(ActiveSupport::HashWithIndifferentAccess)
    expect(result.content[:response]).to eq('Свободные слоты на завтра: 11:00 и 15:30.')
    expect(result.content[:response_mode]).to eq('reply')
  end

  it 'returns a repair error without halting when required schema fields are invalid' do
    invalid = valid_payload.merge('response_mode' => 'unknown_mode')

    result = tool.call(invalid)

    expect(result).to be_a(Hash)
    expect(result[:error]).to include('Invalid submit_final_response arguments')
    expect(result[:error]).to include('did not match schema')
  end

  it 'refuses to halt when called in the same assistant step alongside another tool' do
    tc_lookup = RubyLLM::ToolCall.new(id: 'tc_1', name: 'search_doctors', arguments: {})
    tc_submit = RubyLLM::ToolCall.new(id: 'tc_2', name: 'submit_final_response', arguments: valid_payload)
    assistant_msg = instance_double(RubyLLM::Message, role: :assistant, tool_calls: { 'tc_1' => tc_lookup, 'tc_2' => tc_submit })
    messages << assistant_msg

    result = tool.call(valid_payload)

    expect(result).to be_a(Hash)
    expect(result[:error]).to include('Do not call submit_final_response in the same step as other tools')
  end

  it 'raises ProviderRefusalError on structured safety refusals so refusal fallback triggers' do
    refusal = valid_payload.merge('response' => "I'm sorry, but I can't assist with that request.")

    expect { tool.call(refusal) }.to raise_error(Llm::StructuredOutputPolicy::ProviderRefusalError)
  end

  it 'supports Captain::SuggestionResponseSchema and Captain::Runtime::PartSchema' do
    suggestion_tool = described_class.new(schema: Captain::SuggestionResponseSchema, chat: chat)
    result = suggestion_tool.call(
      'patient_language' => 'kk',
      'response_mode' => 'human',
      'response' => '',
      'operator_note' => 'Требуется решение администратора по возврату оплаты.',
      'reasoning' => 'Refund requires staff approval.',
      'artifact_ids' => []
    )

    expect(result).to be_a(RubyLLM::Tool::Halt)
    expect(result.content[:response_mode]).to eq('human')
    expect(result.content[:operator_note]).to include('возврату')
  end

  it 'rejects duplicate submit_final_response calls in the same assistant step (L9)' do
    tc1 = RubyLLM::ToolCall.new(id: 'tc_1', name: 'submit_final_response', arguments: valid_payload)
    tc2 = RubyLLM::ToolCall.new(id: 'tc_2', name: 'submit_final_response', arguments: valid_payload)
    messages << instance_double(RubyLLM::Message, role: :assistant, tool_calls: { 'tc_1' => tc1, 'tc_2' => tc2 })

    result = tool.call(valid_payload)

    expect(result).to be_a(Hash)
    expect(result[:error]).to include('Call submit_final_response only once per step')
  end

  it 'raises ProviderRefusalError before halting when assistant message has content_filter or refusal (H2)' do
    raw_filtered = Struct.new(:body).new(
      { 'choices' => [{ 'finish_reason' => 'content_filter', 'message' => { 'refusal' => 'safety refusal' } }] }
    )
    tc = RubyLLM::ToolCall.new(id: 'tc_1', name: 'submit_final_response', arguments: valid_payload)
    messages << instance_double(
      RubyLLM::Message,
      role: :assistant,
      content: nil,
      tool_calls: { 'tc_1' => tc },
      raw: raw_filtered
    )

    expect { tool.call(valid_payload) }.to raise_error(Llm::StructuredOutputPolicy::ProviderRefusalError, /content_filter/)
  end

  it 'enforces a finite 3-attempt budget across repeated invalid tool arguments (H3)' do
    invalid = valid_payload.merge('response_mode' => 'unknown_mode')

    first = tool.call(invalid)
    second = tool.call(invalid)

    expect(first).to be_a(Hash)
    expect(second).to be_a(Hash)
    expect { tool.call(invalid) }.to raise_error(Llm::StructuredOutputPolicy::InvalidStructuredOutputError)
  end

  it 'carries provider usage metadata on the returned Halt so RunContext::Usage counts tokens (M8)' do
    tc = RubyLLM::ToolCall.new(id: 'tc_1', name: 'submit_final_response', arguments: valid_payload)
    assistant_msg = instance_double(
      RubyLLM::Message,
      role: :assistant,
      content: nil,
      tool_calls: { 'tc_1' => tc },
      raw: nil,
      input_tokens: 1200,
      output_tokens: 85,
      thinking_tokens: 0,
      cached_tokens: 900,
      cache_creation_tokens: 0,
      model_id: 'deepseek/deepseek-v4.1-flash-1017'
    )
    messages << assistant_msg

    result = tool.call(valid_payload)
    usage = Captain::Runtime::RunContext::Usage.new
    usage.add(result)

    expect(result).to be_a(RubyLLM::Tool::Halt)
    expect(usage.input_tokens).to eq(1200)
    expect(usage.output_tokens).to eq(85)
    expect(usage.total_tokens).to eq(1285)
  end

  it 'rejects two submit_final_response calls sharing the same tool_call id before RubyLLM deduplicates them (L12)' do
    tc = RubyLLM::ToolCall.new(id: 'dup_id', name: 'submit_final_response', arguments: valid_payload)
    assistant_msg = RubyLLM::Message.new(role: :assistant, content: nil, tool_calls: { 'dup_id' => tc })
    Llm::OpenRouterServerToolsPatch.attach_stop_info!(
      assistant_msg,
      finish_reasons: ['tool_calls'],
      tool_call_names: %w[submit_final_response submit_final_response]
    )
    messages << assistant_msg

    result = tool.call(valid_payload)

    expect(result).to be_a(Hash)
    expect(result[:error]).to include('Call submit_final_response only once per step')
  end
end

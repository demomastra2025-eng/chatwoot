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
end

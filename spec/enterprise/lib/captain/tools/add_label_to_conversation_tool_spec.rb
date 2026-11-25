require 'rails_helper'

RSpec.describe Captain::Tools::AddLabelToConversationTool, type: :model do
  let(:account) { create(:account) }
  let(:assistant) { create(:captain_assistant, account: account) }
  let(:tool) { described_class.new(assistant) }
  let(:user) { create(:user, account: account) }
  let(:inbox) { create(:inbox, account: account) }
  let(:contact) { create(:contact, account: account) }
  let(:conversation) { create(:conversation, account: account, inbox: inbox, contact: contact) }
  let(:label) { create(:label, account: account, title: 'urgent') }
  let(:tool_context) { Struct.new(:state).new({ conversation: { id: conversation.id } }) }

  describe '#description' do
    it 'returns the correct description' do
      expect(tool.description).to eq('Add an existing label to the current conversation')
    end
  end

  describe '#parameters' do
    it 'returns the correct parameters' do
      expect(tool.parameters).to have_key(:label_name)
      expect(tool.parameters[:label_name].name).to eq(:label_name)
      expect(tool.parameters[:label_name].type).to eq('string')
      expect(tool.parameters[:label_name].description).to eq('The name of the label to add')
    end
  end

  describe '#perform' do
    context 'when conversation exists' do
      context 'with valid label that exists' do
        before { label }

        it 'adds label to conversation and returns a structured payload' do
          result = tool.perform(tool_context, label_name: 'urgent')
          payload = JSON.parse(result)

          expect(payload).to include(
            'action' => 'add_label_to_conversation',
            'conversation_id' => conversation.id,
            'conversation_display_id' => conversation.display_id,
            'label_name' => 'urgent'
          )
          expect(payload['labels']).to include('urgent')

          expect(conversation.reload.label_list).to include('urgent')
        end

        it 'logs tool usage' do
          expect(tool).to receive(:log_tool_usage).with(
            'added_label',
            { conversation_id: conversation.id, label: 'urgent' }
          )

          tool.perform(tool_context, label_name: 'urgent')
        end

        it 'handles case insensitive label names' do
          result = tool.perform(tool_context, label_name: 'URGENT')
          expect(JSON.parse(result)).to include('label_name' => 'urgent')
        end

        it 'strips whitespace from label names' do
          result = tool.perform(tool_context, label_name: '  urgent  ')
          expect(JSON.parse(result)).to include('label_name' => 'urgent')
        end

        it 'restores a missing label onto conversation when contact already has it, then marks subsequent calls already_applied' do
          conversation.contact.update_labels(['urgent'])
          expect(conversation.reload.label_list).not_to include('urgent')

          first = JSON.parse(tool.perform(tool_context, label_name: 'urgent'))
          expect(first).to include('already_applied' => false, 'label_name' => 'urgent')
          expect(conversation.reload.label_list).to include('urgent')

          expect(tool).not_to receive(:log_tool_usage)
          second = JSON.parse(tool.perform(tool_context, label_name: 'urgent'))
          expect(second).to include('already_applied' => true, 'label_name' => 'urgent')
        end
      end

      context 'with label that does not exist' do
        it 'returns error message' do
          result = tool.perform(tool_context, label_name: 'nonexistent')
          expect(result).to eq('Label not found')
        end

        it 'does not add any labels to conversation' do
          expect do
            tool.perform(tool_context, label_name: 'nonexistent')
          end.not_to(change { conversation.reload.labels.count })
        end
      end

      context 'with blank label name' do
        it 'returns error message for empty string' do
          result = tool.perform(tool_context, label_name: '')
          expect(result).to eq('Label name is required')
        end

        it 'returns error message for nil' do
          result = tool.perform(tool_context, label_name: nil)
          expect(result).to eq('Label name is required')
        end

        it 'returns error message for whitespace only' do
          result = tool.perform(tool_context, label_name: '   ')
          expect(result).to eq('Label name is required')
        end
      end
    end

    context 'when conversation does not exist' do
      let(:tool_context) { Struct.new(:state).new({ conversation: { id: 999_999 } }) }

      it 'returns error message' do
        result = tool.perform(tool_context, label_name: 'urgent')
        expect(result).to eq('Conversation not found')
      end
    end

    context 'when conversation state is missing' do
      let(:tool_context) { Struct.new(:state).new({}) }

      it 'returns error message' do
        result = tool.perform(tool_context, label_name: 'urgent')
        expect(result).to eq('Conversation not found')
      end
    end

    context 'when conversation id is nil' do
      let(:tool_context) { Struct.new(:state).new({ conversation: { id: nil } }) }

      it 'returns error message' do
        result = tool.perform(tool_context, label_name: 'urgent')
        expect(result).to eq('Conversation not found')
      end
    end
  end

  describe '#active?' do
    it 'returns true for public tools' do
      expect(tool.active?).to be true
    end
  end
end

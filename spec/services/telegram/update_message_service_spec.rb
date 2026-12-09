require 'rails_helper'

describe Telegram::UpdateMessageService do
  let!(:telegram_channel) { create(:channel_telegram) }
  let(:common_message_params) do
    {
      'from': {
        'id': 123,
        'username': 'sojan'
      },
      'chat': {
        'id': 789,
        'type': 'private'
      },
      'date': Time.now.to_i,
      'edit_date': Time.now.to_i
    }
  end

  let(:text_update_params) do
    {
      'update_id': 1,
      'edited_message': common_message_params.merge(
        'message_id': 48,
        'text': 'updated message'
      )
    }
  end

  let(:caption_update_params) do
    {
      'update_id': 2,
      'edited_message': common_message_params.merge(
        'message_id': 49,
        'caption': 'updated caption'
      )
    }
  end

  describe '#perform' do
    context 'when valid update message params' do
      let(:contact_inbox) { create(:contact_inbox, inbox: telegram_channel.inbox, source_id: common_message_params[:chat][:id]) }
      let(:conversation) { create(:conversation, contact_inbox: contact_inbox) }

      it 'updates the message text when text is present' do
        message = create(:message, conversation: conversation, source_id: text_update_params[:edited_message][:message_id])
        described_class.new(inbox: telegram_channel.inbox, params: text_update_params.with_indifferent_access).perform
        expect(message.reload.content).to eq('updated message')
        expect(message.content_attributes['edited']).to eq(true)
      end

      it 'updates the message caption when caption is present' do
        message = create(:message, conversation: conversation, source_id: caption_update_params[:edited_message][:message_id])
        described_class.new(inbox: telegram_channel.inbox, params: caption_update_params.with_indifferent_access).perform
        expect(message.reload.content).to eq('updated caption')
        expect(message.content_attributes['edited']).to eq(true)
      end

      it 'records recent_reactions with actor peer_id and display name on message_reaction updates' do
        message = create(:message, conversation: conversation, source_id: '55')
        reaction_params = {
          'update_id' => 99,
          'message_reaction' => {
            'chat' => { 'id' => 789, 'type' => 'supergroup' },
            'message_id' => 55,
            'user' => { 'id' => 148_055_071, 'first_name' => 'Yerman', 'last_name' => 'Abdulov', 'username' => 'abduloverman' },
            'old_reaction' => [],
            'new_reaction' => [{ 'type' => 'emoji', 'emoji' => '👍' }]
          }
        }

        described_class.new(inbox: telegram_channel.inbox, params: reaction_params.with_indifferent_access).perform

        tg_reactions = message.reload.content_attributes['telegram_reactions']
        expect(tg_reactions['total_count']).to eq(1)
        expect(tg_reactions['recent_reactions']).to eq([
                                                         {
                                                           'peer_id' => { 'type' => 'user', 'id' => '148055071' },
                                                           'user_name' => 'Yerman Abdulov',
                                                           'reaction' => { 'type' => 'emoji', 'emoji' => '👍' }
                                                         }
                                                       ])
      end

      context 'when business message' do
        let(:text_update_params) do
          {
            'update_id': 1,
            'edited_business_message': common_message_params.merge(
              'message_id': 48,
              'text': 'updated message'
            )
          }
        end

        it 'updates the message text when text is present' do
          message = create(:message, conversation: conversation, source_id: text_update_params[:edited_business_message][:message_id])
          described_class.new(inbox: telegram_channel.inbox, params: text_update_params.with_indifferent_access).perform
          expect(message.reload.content).to eq('updated message')
          expect(message.content_attributes['edited']).to eq(true)
        end
      end
    end

    context 'when invalid update message params' do
      it 'will not raise errors' do
        expect do
          described_class.new(inbox: telegram_channel.inbox, params: {}).perform
        end.not_to raise_error
      end
    end
  end
end

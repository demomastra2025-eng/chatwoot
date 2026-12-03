require 'rails_helper'

RSpec.describe Messages::UpdateContentService do
  describe '#perform' do
    it 'edits telegram bot outgoing messages through the channel' do
      channel = create(:channel_telegram)
      conversation = create(
        :conversation,
        account: channel.account,
        inbox: channel.inbox,
        additional_attributes: { 'chat_id' => '123', 'business_connection_id' => 'biz-1' }
      )
      message = create(
        :message,
        account: channel.account,
        inbox: channel.inbox,
        conversation: conversation,
        message_type: :outgoing,
        source_id: '202',
        content: 'old text'
      )

      expect(channel).to receive(:update_message).with(message: message, content: 'new text')

      described_class.new(message: message, content: 'new text').perform

      expect(message.reload.content).to eq('new text')
      expect(message.content_attributes['edited']).to eq(true)
    end

    it 'edits telegram personal outgoing messages through the channel' do
      channel = create(:channel_telegram_personal)
      conversation = create(:conversation, account: channel.account, inbox: channel.inbox)
      message = create(
        :message,
        account: channel.account,
        inbox: channel.inbox,
        conversation: conversation,
        message_type: :outgoing,
        source_id: '101',
        content: 'old text'
      )

      expect(channel).to receive(:update_message).with(message: message, content: 'new text')

      described_class.new(message: message, content: 'new text').perform

      expect(message.reload.content).to eq('new text')
      expect(message.content_attributes['edited']).to eq(true)
    end

    context 'when editing a WhatsApp Web message in the cabinet' do
      let(:channel) { create(:channel_whatsapp_web) }
      let(:conversation) { create(:conversation, account: channel.account, inbox: channel.inbox) }
      let(:message) { create(:message, conversation: conversation, message_type: :outgoing, source_id: 'cabinet-original', content: 'Old') }
      let(:key) { { id: message.source_id, fromMe: true, remoteJid: '15551234567@s.whatsapp.net' } }
      let(:timestamp) { Time.current.to_i * 1000 }
      let(:protocol) { { key: key, type: 14, timestampMs: timestamp, editedMessage: { conversation: '*Signed wire text*' } } }
      let(:provider_response) { { key: key.merge(id: 'cabinet-edit'), message: { protocolMessage: protocol } } }

      it 'preserves local formatting even if the signed echo arrives before the provider response' do
        expect(channel).to receive(:update_message).with(message: message, content: '**Local text**') do
          redis_key = format(Redis::Alfred::WHATSAPP_WEB_RECENT_OUTBOUND_EDIT, inbox_id: channel.inbox.id, source_id: message.source_id)
          Redis::Alfred.set(redis_key, '*Signed wire text*', ex: 60)
          payload = { event: 'send.message.update', data: protocol.merge(editId: 'cabinet-edit') }
          WhatsappWeb::IncomingEventService.new(channel: channel, payload: payload).perform
          provider_response
        end

        described_class.new(message: message, content: '**Local text**').perform

        expect(message.reload.content).to eq('**Local text**')
        expect(message.content_attributes).to include('edited' => true, 'whatsapp_web_edit_timestamp_ms' => timestamp)
      end

      it 'persists a confirmed cabinet edit when the prior phone edit timestamp is ahead' do
        previous_timestamp = timestamp + 2000
        message.update!(content_attributes: {
                          'edited' => true,
                          'whatsapp_web_edit_timestamp_ms' => previous_timestamp,
                          'whatsapp_web_edit_ids' => ['phone-edit']
                        })
        expect(channel).to receive(:update_message).with(message: message, content: 'Local edit').and_return(provider_response)

        updated = described_class.new(message: message, content: 'Local edit').perform

        expect(updated.content).to eq('Local edit')
        expect(updated.content_attributes).to include(
          'edited' => true, 'whatsapp_web_edit_timestamp_ms' => previous_timestamp,
          'whatsapp_web_edit_ids' => %w[phone-edit cabinet-edit]
        )
      end

      it 'keeps a concurrent revoke when the provider response arrives after deletion' do
        expect(channel).to receive(:update_message) do
          WhatsappWeb::MessageSoftDeleteService.call(inbox: channel.inbox, source_id: message.source_id)
          provider_response
        end

        described_class.new(message: message, content: 'Local edit').perform

        expect(message.reload.content_attributes).to include('deleted' => true)
        expect(message.content).to eq(I18n.t('conversations.messages.deleted'))
      end
    end

    it 'rejects editing WhatsApp Web messages older than 15 minutes' do
      channel = create(:channel_whatsapp_web)
      conversation = create(:conversation, account: channel.account, inbox: channel.inbox)
      message = create(
        :message,
        account: channel.account,
        inbox: channel.inbox,
        conversation: conversation,
        message_type: :outgoing,
        source_id: 'wa-old-1',
        content: 'old text',
        created_at: 16.minutes.ago
      )

      expect(channel).not_to receive(:update_message)

      expect do
        described_class.new(message: message, content: 'new text').perform
      end.to raise_error(Messages::UpdateContentService::Error, 'WhatsApp Web message edit window has expired')
    end
  end
end

require 'rails_helper'

RSpec.describe WhatsappWeb::IncomingEventService do
  around do |example|
    with_modified_env(
      'EVOLUTION_API_URL' => 'https://evolution.example.com',
      'EVOLUTION_API_KEY' => 'test-api-key',
      'FRONTEND_URL' => 'https://app.example.com'
    ) do
      example.run
    end
  end

  after do
    Redis::Alfred.scan_each(match: 'WHATSAPP_WEB_PENDING_MESSAGE_*') { |key| Redis::Alfred.delete(key) }
  end

  let(:channel) { create(:channel_whatsapp_web) }
  let(:conversation) { create(:conversation, account: channel.account, inbox: channel.inbox) }

  def create_tracked_message(source_id:, message_type: :outgoing, with_attachment: false)
    msg = create(
      :message,
      account: channel.account,
      inbox: channel.inbox,
      conversation: conversation,
      message_type: message_type,
      content: 'Sensitive text to delete',
      source_id: source_id
    )
    if with_attachment
      attachment = msg.attachments.new(account_id: channel.account.id, file_type: :image)
      attachment.file.attach(
        io: StringIO.new('fake-image-bytes'),
        filename: 'photo.jpg',
        content_type: 'image/jpeg'
      )
      attachment.save!
    end
    msg
  end

  def perform_event(event, data)
    described_class.new(channel: channel, payload: { event: event, data: data }.with_indifferent_access).perform
  end

  describe 'phone and provider message deletion' do
    it 'soft-deletes on flat Evolution messages.delete payload and clears attachments before broadcast' do
      message = create_tracked_message(source_id: '3EB0FLATDELETE01', with_attachment: true)
      dispatched_payloads = []
      allow(Rails.configuration.dispatcher).to receive(:dispatch).and_wrap_original do |orig, event_name, *args|
        dispatched_payloads << args.last[:message].push_event_data if event_name == Events::Types::MESSAGE_UPDATED
        orig.call(event_name, *args)
      end

      perform_event('messages.delete', {
                      id: '3EB0FLATDELETE01',
                      remoteJid: '15550000001@s.whatsapp.net',
                      fromMe: true,
                      status: 'DELETED'
                    })

      expect(message.reload.content).to eq(I18n.t('conversations.messages.deleted'))
      expect(message.content_attributes['deleted']).to be(true)
      expect(message.attachments).to be_empty
      expect(dispatched_payloads.last).to include(content: I18n.t('conversations.messages.deleted'))
      expect(dispatched_payloads.last[:attachments]).to be_nil
    end

    it 'prefers nested key.id over provider record uuid on REST messages.delete and supports keys arrays' do
      msg_rest = create_tracked_message(source_id: '3EB0RESTKEY01')
      msg_batch = create_tracked_message(source_id: '3EB0BATCHKEY02', message_type: :incoming)

      perform_event('messages.delete', {
                      id: 'evolution-internal-uuid-999',
                      key: { id: '3EB0RESTKEY01', remoteJid: '15550000001@s.whatsapp.net', fromMe: true },
                      status: 'DELETED'
                    })
      perform_event('messages.delete', {
                      keys: [{ id: '3EB0BATCHKEY02', remoteJid: '15550000001@s.whatsapp.net', fromMe: false }]
                    })

      expect(msg_rest.reload.content_attributes['deleted']).to be(true)
      expect(msg_batch.reload.content_attributes['deleted']).to be(true)
    end

    it 'soft-deletes when Evolution emits protocolMessage REVOKE via messages.edited or send.message.update' do
      msg_str = create_tracked_message(source_id: '3EB0EDITEDREVOKE01')
      msg_num = create_tracked_message(source_id: '3EB0EDITEDREVOKE02')

      perform_event('messages.edited', {
                      key: { id: '3EB0EDITEDREVOKE01', remoteJid: '15550000001@s.whatsapp.net', fromMe: true },
                      type: 'REVOKE'
                    })
      perform_event('send.message.update', {
                      key: { id: '3EB0EDITEDREVOKE02', remoteJid: '15550000001@s.whatsapp.net', fromMe: true },
                      type: 0
                    })

      expect(msg_str.reload.content).to eq(I18n.t('conversations.messages.deleted'))
      expect(msg_str.content_attributes['deleted']).to be(true)
      expect(msg_num.reload.content).to eq(I18n.t('conversations.messages.deleted'))
      expect(msg_num.content_attributes['deleted']).to be(true)
    end

    it 'soft-deletes immediately on messages.upsert protocolMessage REVOKE without queuing OutgoingEchoJob' do
      message = create_tracked_message(source_id: '3EB0UPSERTREVOKE01', with_attachment: true)
      expect(Channels::WhatsappWeb::OutgoingEchoJob).not_to receive(:set)

      perform_event('messages.upsert', {
                      key: { id: '3EB0REVOKESTANZA99', remoteJid: '15550000001@s.whatsapp.net', fromMe: true },
                      message: {
                        deviceSentMessage: {
                          message: {
                            protocolMessage: {
                              key: { id: '3EB0UPSERTREVOKE01', remoteJid: '15550000001@s.whatsapp.net', fromMe: true },
                              type: 'REVOKE'
                            }
                          }
                        }
                      }
                    })

      expect(message.reload.content).to eq(I18n.t('conversations.messages.deleted'))
      expect(message.content_attributes['deleted']).to be(true)
      expect(message.attachments).to be_empty
    end

    it 'soft-deletes on messages.update with DELETED status, REVOKE stub type, or null message update' do
      msg_status = create_tracked_message(source_id: '3EB0UPDDEL01')
      msg_stub = create_tracked_message(source_id: '3EB0UPDSTUB02', message_type: :incoming)
      msg_null = create_tracked_message(source_id: '3EB0UPDNULL03')

      perform_event('messages.update', [
                      { keyId: '3EB0UPDDEL01', remoteJid: '15550000001@s.whatsapp.net', fromMe: true, status: 'DELETED' },
                      { key: { id: '3EB0UPDSTUB02', remoteJid: '15550000001@s.whatsapp.net', fromMe: false }, update: { messageStubType: 1 } },
                      { key: { id: '3EB0UPDNULL03', remoteJid: '15550000001@s.whatsapp.net', fromMe: true }, update: { message: nil } }
                    ])

      expect(msg_status.reload.content_attributes['deleted']).to be(true)
      expect(msg_stub.reload.content_attributes['deleted']).to be(true)
      expect(msg_null.reload.content_attributes['deleted']).to be(true)
    end

    it 'tombstones out-of-order phone revokes that arrive before OutgoingEchoJob persists the message' do
      perform_event('messages.edited', {
                      key: { id: '3EB0EARLYREVOKE01', remoteJid: '15550000001@s.whatsapp.net', fromMe: true },
                      type: 'REVOKE'
                    })

      expect(Channels::WhatsappWeb::MediaAttachmentBackfillJob).not_to receive(:set)

      Channels::WhatsappWeb::OutgoingEchoJob.perform_now(
        channel.id,
        {
          'key' => { 'id' => '3EB0EARLYREVOKE01', 'remoteJid' => '15550000001@s.whatsapp.net', 'fromMe' => true },
          'message' => { 'conversation' => 'Sent from phone then immediately deleted' }
        }
      )

      persisted = channel.inbox.messages.find_by!(source_id: '3EB0EARLYREVOKE01')
      expect(persisted.content).to eq(I18n.t('conversations.messages.deleted'))
      expect(persisted.content_attributes['deleted']).to be(true)
    end

    it 'ignores late edit webhooks for a message that was already deleted' do
      message = create_tracked_message(source_id: '3EB0NOEDITAFTERDEL')
      perform_event('messages.delete', { id: '3EB0NOEDITAFTERDEL', status: 'DELETED' })

      perform_event('messages.edited', {
                      key: { id: '3EB0NOEDITAFTERDEL', remoteJid: '15550000001@s.whatsapp.net', fromMe: true },
                      editedMessage: { conversation: 'Stale edit text' }
                    })

      expect(message.reload.content).to eq(I18n.t('conversations.messages.deleted'))
      expect(message.content_attributes['deleted']).to be(true)
      expect(message.content_attributes['edited']).to be_nil
    end

    it 'does not lose revoke when OutgoingEchoJob commits right before PendingMessageRevokeCache write' do
      persisted = nil
      echo_injected = false
      allow(WhatsappWeb::PendingMessageRevokeCache).to receive(:new).and_wrap_original do |new_orig, **kwargs|
        new_orig.call(**kwargs).tap do |cache|
          allow(cache).to receive(:write).and_wrap_original do |write_orig, *args|
            unless echo_injected
              echo_injected = true
              Channels::WhatsappWeb::OutgoingEchoJob.perform_now(
                channel.id,
                { 'key' => { 'id' => '3EB0RACEREVOKE01', 'remoteJid' => '15550009999@s.whatsapp.net', 'fromMe' => true },
                  'message' => { 'conversation' => 'Committed right before tombstone write' } }
              )
              persisted = channel.inbox.messages.find_by!(source_id: '3EB0RACEREVOKE01')
            end
            write_orig.call(*args)
          end
        end
      end

      WhatsappWeb::MessageSoftDeleteService.call(inbox: channel.inbox, source_id: '3EB0RACEREVOKE01')

      expect(persisted.reload.content).to eq(I18n.t('conversations.messages.deleted'))
      expect(persisted.content_attributes['deleted']).to be(true)
      expect(WhatsappWeb::PendingMessageRevokeCache.new(inbox_id: channel.inbox.id, source_id: '3EB0RACEREVOKE01').peek).to eq('1')
    end

    it 'preserves pending revoke tombstone if soft_delete! deadlocks so retry still deletes the message' do
      perform_event('messages.delete', { id: '3EB0RETRYREVOKE02', status: 'DELETED' })
      cache = WhatsappWeb::PendingMessageRevokeCache.new(inbox_id: channel.inbox.id, source_id: '3EB0RETRYREVOKE02')
      allow(WhatsappWeb::MessageSoftDeleteService).to receive(:soft_delete!).and_raise(ActiveRecord::Deadlocked, 'simulated lock error')

      Channels::WhatsappWeb::OutgoingEchoJob.perform_now(
        channel.id,
        { 'key' => { 'id' => '3EB0RETRYREVOKE02', 'remoteJid' => '15550009999@s.whatsapp.net', 'fromMe' => true },
          'message' => { 'conversation' => 'Will retry after deadlock' } }
      )
      expect(cache.peek).to eq('1')

      allow(WhatsappWeb::MessageSoftDeleteService).to receive(:soft_delete!).and_call_original
      Channels::WhatsappWeb::OutgoingEchoJob.perform_now(
        channel.id,
        { 'key' => { 'id' => '3EB0RETRYREVOKE02', 'remoteJid' => '15550009999@s.whatsapp.net', 'fromMe' => true },
          'message' => { 'conversation' => 'Will retry after deadlock' } }
      )

      persisted = channel.inbox.messages.find_by!(source_id: '3EB0RETRYREVOKE02')
      expect(persisted.content_attributes['deleted']).to be(true)
      expect(WhatsappWeb::PendingMessageRevokeCache.new(inbox_id: channel.inbox.id, source_id: '3EB0RETRYREVOKE02').peek).to eq('1')
    end

    it 'applies pending revoke on OutgoingEchoJob retry when postcommit soft_delete! deadlocks after echo commit' do
      source_id = '3EB0POSTCOMMITDEADLOCK03'
      cache = WhatsappWeb::PendingMessageRevokeCache.new(inbox_id: channel.inbox.id, source_id: source_id)
      echo_payload = {
        'key' => { 'id' => source_id, 'remoteJid' => '15550009999@s.whatsapp.net', 'fromMe' => true },
        'message' => { 'conversation' => 'Committed before postcommit deadlock' }
      }
      deadlocks_remaining = 2
      allow(WhatsappWeb::MessageSoftDeleteService).to receive(:apply_pending_revoke!).and_wrap_original do |orig, msg, consume: false|
        result = orig.call(msg, consume: consume)
        cache.write unless consume
        result
      end
      allow(WhatsappWeb::MessageSoftDeleteService).to receive(:soft_delete!).and_wrap_original do |orig, msg|
        if deadlocks_remaining.positive?
          deadlocks_remaining -= 1
          raise ActiveRecord::Deadlocked, 'simulated postcommit deadlock'
        end
        orig.call(msg)
      end

      Channels::WhatsappWeb::OutgoingEchoJob.perform_now(channel.id, echo_payload)
      persisted = channel.inbox.messages.find_by!(source_id: source_id)
      expect(persisted.content_attributes['deleted']).to be_nil
      expect(cache.peek).to eq('1')

      Channels::WhatsappWeb::OutgoingEchoJob.perform_now(channel.id, echo_payload)
      expect(cache.peek).to eq('1')

      Channels::WhatsappWeb::OutgoingEchoJob.perform_now(channel.id, echo_payload)
      expect(persisted.reload.content).to eq(I18n.t('conversations.messages.deleted'))
      expect(persisted.content_attributes['deleted']).to be(true)
      expect(cache.peek).to eq('1')
    end
  end
end

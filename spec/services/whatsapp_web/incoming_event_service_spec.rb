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
    Redis::Alfred.scan_each(match: 'WHATSAPP_WEB_PENDING_MESSAGE_STATUS::*') do |key|
      Redis::Alfred.delete(key)
    end
  end

  describe '#perform' do
    let(:channel) { create(:channel_whatsapp_web) }

    it 'ignores provider events while the inbox is deleting' do
      channel.inbox.mark_pending_deletion!

      described_class.new(
        channel: channel,
        payload: {
          event: 'qrcode.updated',
          data: { qrcode: { base64: 'data:image/png;base64,abc', code: '123456' } }
        }.with_indifferent_access
      ).perform

      channel.reload
      expect(channel.lifecycle_state).to eq('deleting')
      expect(channel.qr_code).to eq({})
    end

    it 'updates qrcode state on qrcode.updated' do
      freeze_time do
        described_class.new(
          channel: channel,
          payload: {
            event: 'qrcode.updated',
            data: { qrcode: { base64: 'data:image/png;base64,abc', code: '123456' } }
          }.with_indifferent_access
        ).perform

        channel.reload
        expect(channel.lifecycle_state).to eq('qr_ready')
        expect(channel.connection_state).to eq('connecting')
        expect(channel.qr_code).to include('code' => '123456')
        expect(channel.last_synced_at).to be_present
        expect(channel.qr_generated_at).to be_within(1.second).of(Time.current)
      end
    end

    it 'marks the channel failed when qrcode.updated contains a provider error payload' do
      described_class.new(
        channel: channel,
        payload: {
          event: 'qrcode.updated',
          data: {
            message: 'QR code limit reached, please login again',
            statusCode: 500
          }
        }.with_indifferent_access
      ).perform

      channel.reload
      expect(channel.lifecycle_state).to eq('failed')
      expect(channel.connection_state).to eq('refused')
      expect(channel.qr_code).to eq({})
      expect(channel.qr_generated_at).to be_nil
      expect(channel.last_error).to eq('QR code limit reached, please login again | status code: 500')
    end

    it 'dispatches inbound message upserts to the message service' do
      service = instance_double(WhatsappWeb::IncomingMessageService, perform: true)

      expect(WhatsappWeb::IncomingMessageService).to receive(:new).with(
        inbox: channel.inbox,
        params: hash_including(
          key: hash_including(id: 'message-1', remoteJid: '15551234567@s.whatsapp.net', fromMe: false)
        ),
        outgoing_echo: false
      ).and_return(service)

      described_class.new(
        channel: channel,
        payload: {
          event: 'messages.upsert',
          data: {
            key: { id: 'message-1', remoteJid: '15551234567@s.whatsapp.net', fromMe: false },
            pushName: 'Alice',
            message: { conversation: 'Hello' }
          }
        }.with_indifferent_access
      ).perform
    end

    it 'enqueues self-sent message upserts as delayed outgoing echoes' do
      delayed_job = class_double(Channels::WhatsappWeb::OutgoingEchoJob, perform_later: true)

      allow(Channels::WhatsappWeb::OutgoingEchoJob).to receive(:set)
        .with(wait: 2.seconds)
        .and_return(delayed_job)
      expect(delayed_job).to receive(:perform_later).with(
        channel.id,
        hash_including(
          'key' => hash_including(
            'id' => 'message-2',
            'remoteJid' => '15551234567@s.whatsapp.net',
            'fromMe' => true
          )
        )
      )
      expect(WhatsappWeb::IncomingMessageService).not_to receive(:new)

      described_class.new(
        channel: channel,
        payload: {
          event: 'messages.upsert',
          data: {
            key: { id: 'message-2', remoteJid: '15551234567@s.whatsapp.net', fromMe: true },
            message: { conversation: 'Self sent' }
          }
        }.with_indifferent_access
      ).perform
    end

    it 'enqueues send.message events as delayed outgoing echoes' do
      delayed_job = class_double(Channels::WhatsappWeb::OutgoingEchoJob, perform_later: true)

      allow(Channels::WhatsappWeb::OutgoingEchoJob).to receive(:set)
        .with(wait: 2.seconds)
        .and_return(delayed_job)
      expect(delayed_job).to receive(:perform_later).with(
        channel.id,
        hash_including(
          'key' => hash_including(
            'id' => 'message-send-1',
            'remoteJid' => '15551234567@s.whatsapp.net',
            'fromMe' => true
          ),
          'status' => 'PENDING'
        )
      )

      described_class.new(
        channel: channel,
        payload: {
          event: 'send.message',
          data: {
            key: { id: 'message-send-1', remoteJid: '15551234567@s.whatsapp.net', fromMe: true },
            message: { conversation: 'Sent via provider webhook' },
            status: 'PENDING'
          }
        }.with_indifferent_access
      ).perform
    end

    it 'ignores group message upserts' do
      expect(WhatsappWeb::IncomingMessageService).not_to receive(:new)

      described_class.new(
        channel: channel,
        payload: {
          event: 'messages.upsert',
          data: {
            key: { id: 'message-3', remoteJid: '12345@g.us', fromMe: false },
            message: { conversation: 'Group message' }
          }
        }.with_indifferent_access
      ).perform
    end

    it 'ignores message upserts from configured ignored jids' do
      channel.update!(ignore_jids: ['15550009999@s.whatsapp.net'])
      expect(WhatsappWeb::IncomingMessageService).not_to receive(:new)

      described_class.new(
        channel: channel,
        payload: {
          event: 'messages.upsert',
          data: {
            key: { id: 'message-ignored', remoteJid: '15550009999@s.whatsapp.net', fromMe: false },
            message: { conversation: 'Ignored message' }
          }
        }.with_indifferent_access
      ).perform
    end

    it 'routes call events into the whatsapp web call service' do
      service = instance_double(WhatsappWeb::CallEventService, perform: true)

      expect(WhatsappWeb::CallEventService).to receive(:new).with(
        channel: channel,
        payload: hash_including(
          id: 'call-1',
          from: '15551234567@s.whatsapp.net',
          status: 'offer'
        )
      ).and_return(service)
      expect(service).to receive(:perform)

      described_class.new(
        channel: channel,
        payload: {
          event: 'call',
          data: {
            id: 'call-1',
            from: '15551234567@s.whatsapp.net',
            status: 'offer'
          }
        }.with_indifferent_access
      ).perform
    end

    it 'updates edited messages and marks them as edited' do
      conversation = create(:conversation, account: channel.account, inbox: channel.inbox)
      message = create(
        :message,
        account: channel.account,
        inbox: channel.inbox,
        conversation: conversation,
        message_type: :outgoing,
        content: 'Original text',
        source_id: 'wa-edited-1'
      )

      described_class.new(
        channel: channel,
        payload: {
          event: 'messages.edited',
          data: {
            key: { id: 'wa-edited-1', remoteJid: '15551234567@s.whatsapp.net', fromMe: true },
            editedMessage: {
              conversation: 'Edited on device'
            }
          }
        }.with_indifferent_access
      ).perform

      expect(message.reload.content).to eq('Edited on device')
      expect(message.content_attributes['edited']).to eq(true)
    end

    it 'preserves CommonMark content when receiving self-authored edit echoes and ignores blank edit payloads' do
      signed_channel = create(:channel_whatsapp_web, sign_messages: true, sign_delimiter: '\\n')
      agent = create(:user, account: signed_channel.account, name: 'Alice Agent')
      conversation = create(:conversation, account: signed_channel.account, inbox: signed_channel.inbox)
      message = create(
        :message,
        account: signed_channel.account,
        inbox: signed_channel.inbox,
        conversation: conversation,
        sender: agent,
        message_type: :outgoing,
        content: "Здравствуйте! https://app.one-link.kz/ \\\n**Через логин + пароль**",
        source_id: 'wa-self-edit-echo-1'
      )

      described_class.new(
        channel: signed_channel,
        payload: {
          event: 'send.message.update',
          data: {
            key: { id: 'wa-self-edit-echo-1', remoteJid: '15551234567@s.whatsapp.net', fromMe: true },
            editedMessage: {
              extendedTextMessage: { text: "*Alice Agent:*\nЗдравствуйте! https://app.one-link.kz/ \n*Через логин + пароль*" }
            }
          }
        }.with_indifferent_access
      ).perform

      expect(message.reload.content).to eq("Здравствуйте! https://app.one-link.kz/ \\\n**Через логин + пароль**")
      expect(message.content_attributes['edited']).to be(true)

      described_class.new(
        channel: signed_channel,
        payload: {
          event: 'send.message.update',
          data: {
            key: { id: 'wa-self-edit-echo-1', remoteJid: '15551234567@s.whatsapp.net', fromMe: true },
            editedMessage: {}
          }
        }.with_indifferent_access
      ).perform

      expect(message.reload.content).to eq("Здравствуйте! https://app.one-link.kz/ \\\n**Через логин + пароль**")
    end

    context 'when edits arrive from WhatsApp' do
      let(:source_id) { 'edit-original' }
      let(:edit_timestamp) { Time.current.to_i * 1000 }
      let(:key) { { id: source_id, remoteJid: '15551234567@s.whatsapp.net', fromMe: false } }
      let(:original) { create(:message, inbox: channel.inbox, source_id: source_id, content: 'Original') }

      def deliver_edit(data, event: 'messages.edited')
        described_class.new(channel: channel, payload: { event: event, data: data }).perform
      end

      it 'edits the incoming original and preserves its quote and creation time' do
        quoted = create(:message, conversation: original.conversation, source_id: 'quoted-id')
        original.update!(content_attributes: { in_reply_to: quoted.id, in_reply_to_external_id: quoted.source_id })
        created_at = original.reload.created_at
        edit = { key: key, type: 'MESSAGE_EDIT', editedMessage: { extendedTextMessage: { text: 'Corrected' } } }

        expect { deliver_edit(edit) }.not_to(change { channel.inbox.messages.count })

        expect(original.reload).to have_attributes(content: 'Corrected', created_at: created_at, source_id: source_id)
        expect(original.content_attributes).to include(
          'edited' => true, 'in_reply_to' => quoted.id, 'in_reply_to_external_id' => quoted.source_id
        )
      end

      it 'updates an outgoing phone caption and keeps the original attachment' do
        message = create(:message, :with_attachment, inbox: channel.inbox, source_id: source_id,
                                                     message_type: :outgoing, content: 'Old caption', content_attributes: { external_echo: true })
        attachment_ids = message.attachments.ids
        edit = {
          key: key.merge(fromMe: true), type: 14, timestampMs: edit_timestamp,
          editedMessage: { documentWithCaptionMessage: { message: { documentMessage: { caption: 'New caption' } } } }
        }

        deliver_edit(edit)
        expect(message.reload).to have_attributes(content: 'New caption', source_id: source_id)
        expect(message.content_attributes).to include('edited' => true, 'external_echo' => true)
        expect(message.attachments.ids).to eq(attachment_ids)

        deliver_edit(edit.merge(timestampMs: edit_timestamp + 1, editedMessage: { documentMessage: { caption: '' } }))
        expect(message.reload.content.to_s).to be_empty
        expect(message.attachments.ids).to eq(attachment_ids)
      end

      it 'applies successive edits and ignores older or repeated events' do
        original
        first = { key: key, type: 14, editId: 'edit-first', timestampMs: edit_timestamp, editedMessage: { conversation: 'First edit' } }
        second = first.merge(editId: 'edit-second', editedMessage: { conversation: 'Second edit' })
        earlier = first.merge(editId: 'edit-earlier', timestampMs: edit_timestamp - 1, editedMessage: { conversation: 'Earlier edit' })

        deliver_edit(first)
        expect(original.reload.content).to eq('First edit')
        deliver_edit(second)

        expect do
          deliver_edit(earlier)
          deliver_edit(first)
          deliver_edit(second)
        end.not_to(change { original.reload.updated_at })

        expect(original.reload.content).to eq('Second edit')
      end

      it 'routes flat and nested legacy edit updates without creating delivery backfills' do
        original.update!(message_type: :outgoing)
        flat = {
          keyId: source_id, fromMe: true, remoteJid: key[:remoteJid], status: 'SERVER_ACK', messageTimestamp: edit_timestamp,
          message: { editedMessage: { message: { conversation: 'Updated via flat update' } } }
        }
        nested = {
          key: key.merge(fromMe: true),
          update: { message: { editedMessage: { message: { conversation: 'Updated via nested update' } } }, messageTimestamp: edit_timestamp + 1 }
        }

        expect { deliver_edit(flat, event: 'messages.update') }.not_to have_enqueued_job(Channels::WhatsappWeb::MessageUpdateBackfillJob)
        expect(original.reload.content).to eq('Updated via flat update')
        deliver_edit(nested, event: 'messages.update')
        expect(original.reload.content).to eq('Updated via nested update')

        acknowledgement = flat.except(:message).merge(status: 'DELIVERY_ACK')
        deliver_edit(acknowledgement, event: 'messages.update')
        expect(original.reload).to have_attributes(content: 'Updated via nested update', status: 'delivered')
      end

      it 'uses the outer direction for a plaintext upsert and ignores non-edit protocol events' do
        original
        event_key = key.merge(id: 'edit-event')
        control = { key: { id: source_id, remoteJid: '997766@lid', fromMe: true }, editedMessage: { conversation: 'Phone edit' } }
        data = { key: event_key, message: { protocolMessage: control.merge(type: 14) } }
        deliver_edit(data, event: 'messages.upsert')
        deliver_edit(data.deep_merge(message: { protocolMessage: { type: 3, editedMessage: { conversation: 'Not an edit' } } }))

        expect(original.reload.content).to eq('Phone edit')
        expect(channel.inbox.messages.exists?(source_id: 'edit-event')).to be(false)
      end

      it 'does not revive a deleted or durably tombstoned original' do
        original
        deliver_edit({ key: key, type: 0 })
        late_edit = { key: key, type: 14, timestampMs: edit_timestamp, editedMessage: { conversation: 'Late edit' } }

        deliver_edit(late_edit)

        expect(original.reload.content_attributes).to include('deleted' => true)
        expect(original.content).to eq(I18n.t('conversations.messages.deleted'))
        expect(original.content_attributes['edited']).to be_nil

        # A concurrent revoke can write its tombstone before it acquires the message row.
        tombstoned = create(:message, inbox: channel.inbox, source_id: 'early-tombstone')
        WhatsappWeb::PendingMessageRevokeCache.new(inbox_id: channel.inbox.id, source_id: tombstoned.source_id).write
        expect { deliver_edit(late_edit.deep_merge(key: { id: tombstoned.source_id })) }.not_to(change { tombstoned.reload.content })
      end

      it 'drops an encrypted stub even when its null body resembles a legacy revoke' do
        original
        raw_stub = { keyId: source_id, remoteJid: key[:remoteJid], message: nil, messageType: 'secretEncryptedMessage' }

        deliver_edit(raw_stub, event: 'messages.update')

        expect(original.reload.content).to eq('Original')
        expect(original.content_attributes['deleted']).to be_nil
      end

      it 'drops raw encrypted edits before live upsert, stale echo, or status backfill' do
        encrypted = { secretEncryptedMessage: { secretEncType: 2, targetMessageKey: { id: source_id }, encPayload: 'encrypted' } }
        incoming = { key: key.merge(id: 'encrypted-event'), message: encrypted }
        outgoing = incoming.deep_merge(key: { fromMe: true }, messageTimestamp: 12.minutes.ago.to_i)
        update = { keyId: 'encrypted-event', fromMe: true, message: encrypted, status: 'DELIVERY_ACK' }

        expect do
          deliver_edit(incoming, event: 'messages.upsert')
          deliver_edit(outgoing, event: 'messages.upsert')
          deliver_edit(update, event: 'messages.update')
        end.not_to(change { channel.inbox.messages.count })
        expect(enqueued_jobs.pluck(:job)).not_to include(Channels::WhatsappWeb::OutgoingEchoJob, Channels::WhatsappWeb::MessageUpdateBackfillJob)
      end
    end

    it 'maps provider delivery updates onto existing messages' do
      message = create(
        :message,
        account: channel.account,
        inbox: channel.inbox,
        conversation: create(:conversation, account: channel.account, inbox: channel.inbox),
        message_type: :outgoing,
        source_id: 'outgoing-1',
        status: :sent
      )

      described_class.new(
        channel: channel,
        payload: {
          event: 'messages.update',
          data: [
            {
              key: { id: 'outgoing-1', fromMe: true },
              update: { status: 4 }
            }
          ]
        }.with_indifferent_access
      ).perform

      expect(message.reload.status).to eq('read')
    end

    it 'maps flattened provider status updates with string statuses onto existing messages' do
      message = create(
        :message,
        account: channel.account,
        inbox: channel.inbox,
        conversation: create(:conversation, account: channel.account, inbox: channel.inbox),
        message_type: :outgoing,
        source_id: 'outgoing-flat-1',
        status: :sent
      )

      described_class.new(
        channel: channel,
        payload: {
          event: 'messages.update',
          data: {
            keyId: 'outgoing-flat-1',
            remoteJid: '219399998935287@lid',
            fromMe: true,
            status: 'READ'
          }
        }.with_indifferent_access
      ).perform

      expect(message.reload.status).to eq('read')
    end

    it 'does not downgrade message status when provider events arrive out of order' do
      message = create(
        :message,
        account: channel.account,
        inbox: channel.inbox,
        conversation: create(:conversation, account: channel.account, inbox: channel.inbox),
        message_type: :outgoing,
        source_id: 'outgoing-flat-2',
        status: :delivered
      )

      described_class.new(
        channel: channel,
        payload: {
          event: 'messages.update',
          data: {
            keyId: 'outgoing-flat-2',
            remoteJid: '219399998935287@lid',
            fromMe: true,
            status: 'SERVER_ACK'
          }
        }.with_indifferent_access
      ).perform

      expect(message.reload.status).to eq('delivered')
    end

    it 'updates the conversation read state when an incoming message is read on the phone' do
      initial_last_seen = 2.hours.ago.change(usec: 0)
      conversation = create(
        :conversation,
        account: channel.account,
        inbox: channel.inbox,
        agent_last_seen_at: initial_last_seen,
        assignee_last_seen_at: initial_last_seen
      )
      message = create(
        :message,
        account: channel.account,
        inbox: channel.inbox,
        conversation: conversation,
        message_type: :incoming,
        source_id: 'incoming-read-1',
        created_at: 10.minutes.ago
      )

      expect_any_instance_of(Conversation).to receive(:dispatch_conversation_updated_event) do |_instance, changes|
        expect(changes['agent_last_seen_at'].first.to_i).to eq(initial_last_seen.to_i)
        expect(changes['agent_last_seen_at'].last.to_i).to eq(message.created_at.to_i)
        expect(changes['assignee_last_seen_at'].first.to_i).to eq(initial_last_seen.to_i)
        expect(changes['assignee_last_seen_at'].last.to_i).to eq(message.created_at.to_i)
      end.and_call_original

      described_class.new(
        channel: channel,
        payload: {
          event: 'messages.update',
          data: {
            keyId: 'incoming-read-1',
            remoteJid: '15551234567@s.whatsapp.net',
            fromMe: false,
            status: 'READ'
          }
        }.with_indifferent_access
      ).perform

      expect(conversation.reload.agent_last_seen_at.to_i).to eq(message.created_at.to_i)
      expect(conversation.assignee_last_seen_at.to_i).to eq(message.created_at.to_i)
    end

    it 'schedules a backfill when a self-sent status update arrives before the local message exists' do
      delayed_job = class_double(Channels::WhatsappWeb::MessageUpdateBackfillJob, perform_later: true)

      allow(Rails.logger).to receive(:info)
      allow(Channels::WhatsappWeb::MessageUpdateBackfillJob).to receive(:set)
        .with(wait: 3.seconds)
        .and_return(delayed_job)
      expect(delayed_job).to receive(:perform_later).with(
        channel.id,
        hash_including(
          'key' => hash_including(
            'id' => 'outgoing-missing-1',
            'remoteJid' => '15551234567@s.whatsapp.net',
            'fromMe' => true
          ),
          'update' => hash_including('status' => 3)
        )
      )

      described_class.new(
        channel: channel,
        payload: {
          event: 'messages.update',
          data: [
            {
              key: { id: 'outgoing-missing-1', remoteJid: '15551234567@s.whatsapp.net', fromMe: true },
              update: { status: 3 }
            }
          ]
        }.with_indifferent_access
      ).perform

      expect(channel.reload.sync_state_payload['echo_status_miss_count']).to eq(1)
      expect(channel.sync_state_payload['last_echo_status_miss_source_id']).to eq('outgoing-missing-1')
      expect(Rails.logger).to have_received(:info).with(
        include(
          'Scheduled messages.update backfill for transient missing local message',
          'channel=',
          'source_id=outgoing-missing-1',
          'status=3',
          'wait_seconds=3'
        )
      )
      expect(
        WhatsappWeb::PendingMessageStatusCache.new(
          inbox_id: channel.inbox.id,
          source_id: 'outgoing-missing-1'
        ).peek
      ).to eq('3')
    end

    it 'normalizes flattened status updates before enqueuing backfill' do
      delayed_job = class_double(Channels::WhatsappWeb::MessageUpdateBackfillJob, perform_later: true)

      allow(Channels::WhatsappWeb::MessageUpdateBackfillJob).to receive(:set)
        .with(wait: 3.seconds)
        .and_return(delayed_job)
      expect(delayed_job).to receive(:perform_later).with(
        channel.id,
        hash_including(
          'key' => hash_including(
            'id' => 'outgoing-missing-flat-1',
            'remoteJid' => '219399998935287@lid',
            'fromMe' => true
          ),
          'update' => hash_including('status' => 'DELIVERY_ACK')
        )
      )

      described_class.new(
        channel: channel,
        payload: {
          event: 'messages.update',
          data: {
            keyId: 'outgoing-missing-flat-1',
            remoteJid: '219399998935287@lid',
            fromMe: true,
            status: 'DELIVERY_ACK'
          }
        }.with_indifferent_access
      ).perform

      expect(channel.reload.sync_state_payload['echo_status_miss_count']).to eq(1)
      expect(channel.sync_state_payload['last_echo_status_miss_source_id']).to eq('outgoing-missing-flat-1')
      expect(
        WhatsappWeb::PendingMessageStatusCache.new(
          inbox_id: channel.inbox.id,
          source_id: 'outgoing-missing-flat-1'
        ).peek
      ).to eq('DELIVERY_ACK')
    end

    it 'does not enqueue a history sync when the connection opens before provider history is ready' do
      expect do
        described_class.new(
          channel: channel,
          payload: {
            event: 'connection.update',
            data: {
              state: 'open'
            }
          }.with_indifferent_access
        ).perform
      end.not_to have_enqueued_job(Channels::WhatsappWeb::HistorySyncJob)
    end

    it 'keeps provider error details when the runtime moves from qr failure into refused' do
      channel.update!(last_error: 'QR code limit reached, please login again | status code: 500')

      described_class.new(
        channel: channel,
        payload: {
          event: 'connection.update',
          data: {
            state: 'refused',
            statusReason: 428
          }
        }.with_indifferent_access
      ).perform

      expect(channel.reload.last_error).to eq(
        'QR code limit reached, please login again | status code: 500 | status reason: 428'
      )
      expect(channel.connection_state).to eq('refused')
      expect(channel.lifecycle_state).to eq('failed')
    end

    it 'marks transient reconnects without downgrading the channel into a hard disconnect' do
      channel.update!(
        lifecycle_state: 'connected',
        connection_state: 'open',
        qr_code: { 'base64' => 'stale-qr-code' }
      )

      described_class.new(
        channel: channel,
        payload: {
          event: 'connection.update',
          data: {
            state: 'reconnecting',
            statusReason: 408
          }
        }.with_indifferent_access
      ).perform

      channel.reload
      expect(channel.connection_state).to eq('reconnecting')
      expect(channel.lifecycle_state).to eq('reconnecting')
      expect(channel.qr_code).to eq({})
      expect(channel.last_error).to eq('status reason: 408')
    end

    it 'clears qr state when the runtime reports a terminal failure' do
      channel.update!(
        qr_code: { 'base64' => 'data:image/png;base64,abc' },
        sync_state: channel.sync_state_payload.merge('qr_generated_at' => Time.current.iso8601)
      )

      described_class.new(
        channel: channel,
        payload: {
          event: 'status.instance',
          data: {
            status: 'error',
            disconnectionReasonCode: 515
          }
        }.with_indifferent_access
      ).perform

      channel.reload
      expect(channel.lifecycle_state).to eq('failed')
      expect(channel.qr_code).to eq({})
      expect(channel.qr_generated_at).to be_nil
    end

    it 'preserves a fresh QR artifact when an auth-required status races before the QR is scanned' do
      freeze_time do
        generated_at = Time.current
        expires_at = generated_at + Channel::WhatsappWeb::AUTH_ARTIFACT_TTL
        channel.update!(
          lifecycle_state: 'qr_ready',
          connection_state: 'connecting',
          qr_code: {
            'artifact_type' => 'qr',
            'base64' => 'data:image/png;base64,abc',
            'code' => '123456',
            'generated_at' => generated_at.iso8601,
            'expires_at' => expires_at.iso8601
          },
          sync_state: channel.auth_artifact_sync_state(type: 'qr', generated_at: generated_at, expires_at: expires_at)
        )

        described_class.new(
          channel: channel,
          payload: {
            event: 'status.instance',
            data: {
              status: 'reauth_required',
              message: 'Authentication artifacts were not generated after reconnect',
              disconnectionReasonCode: 428
            }
          }.with_indifferent_access
        ).perform

        channel.reload
        expect(channel.lifecycle_state).to eq('qr_ready')
        expect(channel.connection_state).to eq('close')
        expect(channel.qr_code).to include('code' => '123456')
        expect(channel.auth_artifact_valid?).to be true
        expect(channel.last_error).to be_nil
      end
    end

    it 'marks a valid auth artifact as scanned when Evolution reports connecting without QR' do
      freeze_time do
        generated_at = 10.seconds.ago
        expires_at = generated_at + Channel::WhatsappWeb::AUTH_ARTIFACT_TTL
        channel.update!(
          lifecycle_state: 'qr_ready',
          connection_state: 'connecting',
          qr_code: {
            'artifact_type' => 'qr',
            'base64' => 'data:image/png;base64,abc',
            'code' => '123456',
            'generated_at' => generated_at.iso8601,
            'expires_at' => expires_at.iso8601
          },
          sync_state: channel.auth_artifact_sync_state(type: 'qr', generated_at: generated_at, expires_at: expires_at)
        )

        described_class.new(
          channel: channel,
          payload: {
            event: 'connection.update',
            data: {
              connection: 'connecting',
              hasQr: false
            }
          }.with_indifferent_access
        ).perform

        channel.reload
        expect(channel.lifecycle_state).to eq('qr_scanned')
        expect(channel.connection_state).to eq('connecting')
        expect(channel.qr_code).to eq({})
        expect(channel.qr_generated_at).to be_nil
        expect(channel.sync_state_payload['auth_artifact_scanned_at']).to eq(Time.current.iso8601)
        expect(channel.last_error).to be_nil
      end
    end

    it 'marks a valid auth artifact as scanned when Evolution reports no QR without a connection state' do
      freeze_time do
        generated_at = 10.seconds.ago
        expires_at = generated_at + Channel::WhatsappWeb::AUTH_ARTIFACT_TTL
        channel.update!(
          lifecycle_state: 'qr_ready',
          connection_state: 'connecting',
          qr_code: {
            'artifact_type' => 'qr',
            'base64' => 'data:image/png;base64,abc',
            'code' => '123456',
            'generated_at' => generated_at.iso8601,
            'expires_at' => expires_at.iso8601
          },
          sync_state: channel.auth_artifact_sync_state(type: 'qr', generated_at: generated_at, expires_at: expires_at)
        )

        described_class.new(
          channel: channel,
          payload: {
            event: 'connection.update',
            data: {
              hasQr: false
            }
          }.with_indifferent_access
        ).perform

        channel.reload
        expect(channel.lifecycle_state).to eq('qr_scanned')
        expect(channel.connection_state).to eq('connecting')
        expect(channel.qr_code).to eq({})
        expect(channel.qr_generated_at).to be_nil
        expect(channel.sync_state_payload['auth_artifact_scanned_at']).to eq(Time.current.iso8601)
        expect(channel.last_error).to be_nil
      end
    end

    it 'ignores automatic QR updates while a scanned artifact is still connecting' do
      channel.update!(
        lifecycle_state: 'qr_scanned',
        connection_state: 'connecting',
        qr_code: {},
        sync_state: channel.sync_state_payload.merge(
          'qr_generated_at' => nil,
          'auth_artifact_scanned_at' => Time.current.iso8601
        )
      )

      described_class.new(
        channel: channel,
        payload: {
          event: 'qrcode.updated',
          data: {
            qrcode: {
              base64: 'data:image/png;base64,new-auto-qr',
              code: 'new-auto-code'
            }
          }
        }.with_indifferent_access
      ).perform

      channel.reload
      expect(channel.lifecycle_state).to eq('qr_scanned')
      expect(channel.connection_state).to eq('connecting')
      expect(channel.qr_code).to eq({})
      expect(channel.qr_generated_at).to be_nil
    end

    it 'treats logged out status.instance events as disconnected instead of failed' do
      described_class.new(
        channel: channel,
        payload: {
          event: 'status.instance',
          data: {
            status: 'closed',
            disconnectionReasonCode: 401
          }
        }.with_indifferent_access
      ).perform

      channel.reload
      expect(channel.connection_state).to eq('close')
      expect(channel.lifecycle_state).to eq('disconnected')
    end

    it 'ignores a late runtime failure from an older lifecycle operation' do
      operation_id = channel.begin_lifecycle_operation!(kind: :reauthorize, operation_id: 'current-operation')

      described_class.new(
        channel: channel,
        payload: {
          event: 'status.instance',
          data: {
            status: 'closed',
            disconnectionReasonCode: 401,
            lifecycleOperationId: 'superseded-operation'
          }
        }.with_indifferent_access
      ).perform

      channel.reload
      expect(channel.connection_state).to eq('connecting')
      expect(channel.lifecycle_state).to eq('waiting_for_qr')
      expect(channel.lifecycle_operation_id).to eq(operation_id)
    end

    it 'accepts matching lifecycle events and records terminal completion', :aggregate_failures do
      operation_id = channel.begin_lifecycle_operation!(kind: :reauthorize, operation_id: 'current-operation')

      described_class.new(
        channel: channel,
        payload: {
          event: 'qrcode.updated',
          data: {
            lifecycleOperationId: operation_id,
            lifecycleEventSequence: 1,
            qrcode: { base64: 'data:image/png;base64,current', code: 'current-code' }
          }
        }.with_indifferent_access
      ).perform

      channel.reload
      expect(channel.lifecycle_state).to eq('qr_ready')
      expect(channel.lifecycle_operation_id).to eq(operation_id)

      described_class.new(
        channel: channel,
        payload: {
          event: 'connection.update',
          data: { state: 'open', lifecycleOperationId: operation_id, lifecycleEventSequence: 3 }
        }.with_indifferent_access
      ).perform

      channel.reload
      expect(channel.connection_state).to eq('open')
      expect(channel.lifecycle_state).to eq('connected')
      expect(channel.lifecycle_operation_id).to eq(operation_id)
      expect(channel).not_to be_lifecycle_operation_pending
      expect(channel.sync_state_payload['lifecycle_operation_completed_at']).to be_present

      described_class.new(
        channel: channel,
        payload: {
          event: 'status.instance',
          data: {
            status: 'closed',
            disconnectionReasonCode: 401,
            lifecycleOperationId: operation_id,
            lifecycleEventSequence: 2
          }
        }.with_indifferent_access
      ).perform

      channel.reload
      expect(channel.connection_state).to eq('open')
      expect(channel.lifecycle_state).to eq('connected')
    end

    it 'does not adopt an unfenced terminal callback from an unknown operation' do
      channel.update!(connection_state: 'open', lifecycle_state: 'connected')

      described_class.new(
        channel: channel,
        payload: {
          event: 'status.instance',
          data: {
            status: 'closed',
            disconnectionReasonCode: 401,
            lifecycleOperationId: 'unknown-operation',
            lifecycleEventSequence: 1
          }
        }.with_indifferent_access
      ).perform

      channel.reload
      expect(channel.connection_state).to eq('open')
      expect(channel.lifecycle_state).to eq('connected')
      expect(channel.lifecycle_operation_id).to be_nil
    end

    it 'adopts a sequenced open callback when there is no active causal fence' do
      described_class.new(
        channel: channel,
        payload: {
          event: 'connection.update',
          data: {
            state: 'open',
            lifecycleOperationId: 'reconciled-operation',
            lifecycleEventSequence: 4
          }
        }.with_indifferent_access
      ).perform

      channel.reload
      expect(channel.connection_state).to eq('open')
      expect(channel.lifecycle_operation_id).to eq('reconciled-operation')
      expect(channel.sync_state_payload['lifecycle_operation_completed_at']).to be_present
    end

    it 'ignores an older open event after a newer authoritative disconnect' do
      described_class.new(
        channel: channel,
        payload: {
          event: 'status.instance',
          date_time: '2026-07-24T15:42:00.000Z',
          data: { status: 'closed', disconnectionReasonCode: 401 }
        }.with_indifferent_access
      ).perform

      described_class.new(
        channel: channel,
        payload: {
          event: 'connection.update',
          date_time: '2026-07-24T15:41:59.000Z',
          data: { state: 'open' }
        }.with_indifferent_access
      ).perform

      channel.reload
      expect(channel.connection_state).to eq('close')
      expect(channel.lifecycle_state).to eq('disconnected')
      expect(channel.sync_state_payload['last_runtime_event_at']).to eq('2026-07-24T15:42:00Z')
    end

    it 'ignores delayed authentication failures older than the current runtime watermark' do
      channel.update!(
        connection_state: 'open',
        lifecycle_state: 'connected',
        sync_state: channel.sync_state_payload.merge('last_runtime_event_at' => '2026-07-24T15:43:00Z')
      )

      described_class.new(
        channel: channel,
        payload: {
          event: 'status.instance',
          date_time: '2026-07-24T15:42:00.000Z',
          data: { status: 'closed', disconnectionReasonCode: 401 }
        }.with_indifferent_access
      ).perform
      described_class.new(
        channel: channel,
        payload: {
          event: 'connection.update',
          date_time: '2026-07-24T15:42:30.000Z',
          data: { state: 'open' }
        }.with_indifferent_access
      ).perform

      channel.reload
      expect(channel.connection_state).to eq('open')
      expect(channel.lifecycle_state).to eq('connected')
      expect(channel.sync_state_payload['last_runtime_event_at']).to eq('2026-07-24T15:43:00Z')
    end

    it 'treats reauth_required status.instance events as disconnected instead of failed' do
      described_class.new(
        channel: channel,
        payload: {
          event: 'status.instance',
          data: {
            status: 'reauth_required',
            message: 'Authentication artifacts were not generated after reconnect',
            disconnectionReasonCode: 428
          }
        }.with_indifferent_access
      ).perform

      channel.reload
      expect(channel.connection_state).to eq('close')
      expect(channel.lifecycle_state).to eq('disconnected')
      expect(channel.last_error).to include('Authentication artifacts were not generated after reconnect')
    end

    it 'marks logout.instance events as disconnected and clears stale errors' do
      channel.update!(last_error: 'Previous provider error')

      described_class.new(
        channel: channel,
        payload: {
          event: 'logout.instance',
          data: nil
        }.with_indifferent_access
      ).perform

      channel.reload
      expect(channel.connection_state).to eq('close')
      expect(channel.lifecycle_state).to eq('disconnected')
      expect(channel.last_error).to be_nil
    end

    it 'marks remove.instance events as disconnected with an actionable repair hint' do
      described_class.new(
        channel: channel,
        payload: {
          event: 'remove.instance',
          data: nil
        }.with_indifferent_access
      ).perform

      channel.reload
      expect(channel.connection_state).to eq('close')
      expect(channel.lifecycle_state).to eq('disconnected')
      expect(channel.last_error).to eq(
        'Evolution instance was removed. Run repair or reconnect to create a new session.'
      )
    end

    it 'treats messages.set as a successful connection without starting an early history sync' do
      channel.update!(connection_state: 'open', lifecycle_state: 'waiting_for_qr')
      expect(WhatsappWeb::HistoryImportService).not_to receive(:new)

      expect do
        described_class.new(
          channel: channel,
          payload: {
            event: 'messages.set',
            data: [
              {
                key: {
                  id: 'history-msg-1',
                  remoteJid: '15551234567@s.whatsapp.net',
                  fromMe: false
                },
                pushName: 'Alice',
                messageTimestamp: 1.hour.ago.to_i,
                message: {
                  conversation: 'Imported from history'
                }
              }
            ]
          }.with_indifferent_access
        ).perform
      end.not_to have_enqueued_job(Channels::WhatsappWeb::HistorySyncJob)

      channel.reload
      expect(channel.lifecycle_state).to eq('connected')
      expect(channel.connection_state).to eq('open')
      expect(channel.qr_code).to eq({})
    end

    it 'does not let a late history batch resurrect a disconnected runtime' do
      channel.update!(connection_state: 'close', lifecycle_state: 'disconnected')

      described_class.new(
        channel: channel,
        payload: {
          event: 'messages.set',
          data: []
        }.with_indifferent_access
      ).perform

      channel.reload
      expect(channel.connection_state).to eq('close')
      expect(channel.lifecycle_state).to eq('disconnected')
    end

    it 'enqueues a full sync despite disabled retired import settings' do
      channel.update!(import_contacts: false, import_messages: false)

      expect do
        described_class.new(
          channel: channel,
          payload: {
            event: 'messaging-history.set',
            data: {
              messageCount: 1448,
              contactCount: 1019
            }
          }.with_indifferent_access
        ).perform
      end.to have_enqueued_job(Channels::WhatsappWeb::HistorySyncJob)
    end

    it 'records provider history snapshots and schedules a debounced full sync while the local baseline is stale' do
      freeze_time do
        expect do
          described_class.new(
            channel: channel,
            payload: {
              event: 'messaging-history.set',
              data: {
                messageCount: 1448,
                contactCount: 1019
              }
            }.with_indifferent_access
          ).perform
        end.to have_enqueued_job(Channels::WhatsappWeb::HistorySyncJob).with(
          channel.id,
          'full',
          hash_including(
            'requested_at' => Time.current.iso8601,
            'expected_provider_history_synced_at' => Time.current.iso8601
          )
        )

        channel.reload
        expect(channel.history_synced_at).to be_nil
        expect(channel.provider_history_synced_at).to be_within(1.second).of(Time.current)
        expect(channel.evolution_state_payload['provider_history_message_count']).to eq(1448)
        expect(channel.evolution_state_payload['provider_history_contact_count']).to eq(1019)
      end
    end

    it 're-requests a full sync when a newer provider history snapshot arrives after an earlier full baseline' do
      contact = create(:contact, account: channel.account, phone_number: '+15551234567')
      contact_inbox = create(:contact_inbox, inbox: channel.inbox, contact: contact, source_id: '15551234567')
      conversation = create(
        :conversation,
        account: channel.account,
        inbox: channel.inbox,
        contact: contact,
        contact_inbox: contact_inbox
      )
      create(
        :message,
        account: channel.account,
        inbox: channel.inbox,
        conversation: conversation,
        sender: contact,
        message_type: :incoming,
        source_id: 'history-msg-baseline',
        content_attributes: { imported_history: true }
      )

      older_snapshot = 20.minutes.ago.change(usec: 0)
      channel.update!(
        sync_state: channel.sync_state_payload.merge(
          'history_synced_at' => older_snapshot.iso8601,
          'last_local_history_sync_finished_at' => older_snapshot.iso8601,
          'last_history_sync_mode' => 'full',
          'last_history_message_count' => 1,
          'last_history_contact_count' => 1,
          'provider_history_synced_at' => older_snapshot.iso8601,
          'local_history_provider_synced_at' => older_snapshot.iso8601,
          'provider_history_message_count' => 62,
          'provider_history_contact_count' => 41
        )
      )

      freeze_time do
        expect do
          described_class.new(
            channel: channel,
            payload: {
              event: 'messaging-history.set',
              data: {
                messageCount: 2657,
                contactCount: 50
              }
            }.with_indifferent_access
          ).perform
        end.to have_enqueued_job(Channels::WhatsappWeb::HistorySyncJob).with(
          channel.id,
          'full',
          hash_including(
            'requested_at' => Time.current.iso8601,
            'expected_provider_history_synced_at' => Time.current.iso8601
          )
        )

        channel.reload
        expect(channel.provider_history_synced_at).to be_within(1.second).of(Time.current)
        expect(channel.local_history_provider_synced_at).to be_within(1.second).of(older_snapshot)
        expect(channel.preferred_history_sync_mode).to eq('full')
      end
    end

    it 'does not enqueue a duplicate reconnect sync while a provider-snapshot catchup is already pending' do
      channel.update!(
        sync_state: channel.sync_state_payload.merge(
          'history_synced_at' => 1.hour.ago.iso8601,
          'last_local_history_sync_finished_at' => 1.hour.ago.iso8601,
          'last_history_sync_mode' => 'full',
          'last_history_message_count' => 10,
          'last_history_contact_count' => 1
        )
      )
      create(:contact_inbox, inbox: channel.inbox, source_id: '15551234567')
      conversation = create(
        :conversation,
        account: channel.account,
        inbox: channel.inbox,
        contact: channel.inbox.contact_inboxes.first.contact,
        contact_inbox: channel.inbox.contact_inboxes.first
      )
      create(
        :message,
        account: channel.account,
        inbox: channel.inbox,
        conversation: conversation,
        sender: channel.inbox.contact_inboxes.first.contact,
        message_type: :incoming,
        source_id: 'history-msg-baseline',
        content_attributes: { imported_history: true }
      )

      described_class.new(
        channel: channel,
        payload: {
          event: 'messaging-history.set',
          data: {
            messageCount: 1448,
            contactCount: 1019
          }
        }.with_indifferent_access
      ).perform

      clear_enqueued_jobs

      expect do
        described_class.new(
          channel: channel,
          payload: {
            event: 'connection.update',
            data: {
              state: 'open'
            }
          }.with_indifferent_access
        ).perform
      end.not_to have_enqueued_job(Channels::WhatsappWeb::HistorySyncJob)
    end

    it 'falls back to a full sync when the provider snapshot exists but the local inbox is still empty' do
      channel.update!(
        sync_state: channel.sync_state_payload.merge(
          'history_synced_at' => 1.hour.ago.iso8601,
          'provider_history_synced_at' => Time.current.iso8601,
          'provider_history_message_count' => 1448,
          'provider_history_contact_count' => 1019
        )
      )

      expect do
        described_class.new(
          channel: channel,
          payload: {
            event: 'connection.update',
            data: {
              state: 'open'
            }
          }.with_indifferent_access
        ).perform
      end.to have_enqueued_job(Channels::WhatsappWeb::HistorySyncJob).with(
        channel.id,
        'full',
        hash_including('expected_provider_history_synced_at' => kind_of(String))
      )
    end

    it 'syncs labels from Evolution events' do
      contact_inbox = create(:contact_inbox, inbox: channel.inbox, source_id: '15551234567')
      conversation = create(
        :conversation,
        account: channel.account,
        inbox: channel.inbox,
        contact: contact_inbox.contact,
        contact_inbox: contact_inbox
      )

      described_class.new(
        channel: channel,
        payload: {
          event: 'labels.edit',
          data: {
            id: 'label-1',
            name: 'VIP Client',
            color: '#ff0000'
          }
        }.with_indifferent_access
      ).perform

      described_class.new(
        channel: channel,
        payload: {
          event: 'labels.association',
          data: {
            type: 'add',
            chatId: '15551234567@s.whatsapp.net',
            labelId: 'label-1'
          }
        }.with_indifferent_access
      ).perform

      expect(conversation.reload.label_list).to include('wa_vip_client')
    end

    it 'skips label associations when label sync is disabled' do
      channel.update!(sync_labels: false)
      contact_inbox = create(:contact_inbox, inbox: channel.inbox, source_id: '15551234567')
      conversation = create(
        :conversation,
        account: channel.account,
        inbox: channel.inbox,
        contact: contact_inbox.contact,
        contact_inbox: contact_inbox
      )

      channel.update_label_map!('label-1' => { 'title' => 'wa_vip_client' })

      described_class.new(
        channel: channel,
        payload: {
          event: 'labels.association',
          data: {
            type: 'add',
            chatId: '15551234567@s.whatsapp.net',
            labelId: 'label-1'
          }
        }.with_indifferent_access
      ).perform

      expect(conversation.reload.label_list).to be_empty
    end
  end

  describe 'provider activity tracking' do
    let(:channel) { create(:channel_whatsapp_web, lifecycle_state: 'connected', connection_state: 'open') }

    def perform_event(event, data = nil)
      described_class.new(channel: channel, payload: { event: event, data: data }.with_indifferent_access).perform
    end

    it 'records provider activity for inbound message events' do
      freeze_time do
        perform_event(
          'messages.upsert',
          { key: { id: 'message-1', remoteJid: '15551234567@s.whatsapp.net', fromMe: false }, message: { conversation: 'Hi' } }
        )

        expect(channel.reload.last_provider_activity_at).to be_within(1.second).of(Time.current)
        expect(channel).to be_provider_activity_recent
      end
    end

    it 'records provider activity for delivery receipts and outgoing echoes' do
      freeze_time do
        perform_event('messages.update', [{ key: { id: 'missing', remoteJid: '15551234567@s.whatsapp.net', fromMe: false } }])

        expect(channel.reload.last_provider_activity_at).to be_within(1.second).of(Time.current)
      end
    end

    it 'does not touch the activity marker for non-live events such as label updates' do
      channel.update!(sync_labels: false)

      perform_event('labels.edit', { id: 'label-1', name: 'VIP' })

      expect(channel.reload.last_provider_activity_at).to be_nil
    end

    it 'records provider activity and resets stale close observations when the connection opens' do
      channel.update!(
        lifecycle_state: 'disconnected',
        connection_state: 'close',
        sync_state: channel.sync_state_payload.merge('consecutive_close_observations' => 2)
      )

      freeze_time do
        perform_event('connection.update', { state: 'open' })

        channel.reload
        expect(channel.connection_state).to eq('open')
        expect(channel.lifecycle_state).to eq('connected')
        expect(channel.last_provider_activity_at).to be_within(1.second).of(Time.current)
        expect(channel.sync_state_payload['consecutive_close_observations']).to eq(0)
      end
    end

    it 'applies a fresh webhook close immediately even when the provider showed recent activity' do
      channel.record_provider_activity!

      perform_event('connection.update', { state: 'close', statusReason: 428 })

      channel.reload
      expect(channel.connection_state).to eq('close')
      expect(channel.lifecycle_state).to eq('disconnected')
      expect(channel.last_provider_activity_at).to be_present
    end

    it 'forgets the activity when the close carries a non-recoverable disconnection reason' do
      channel.record_provider_activity!

      perform_event('connection.update', { state: 'close', disconnectionReasonCode: 401 })

      channel.reload
      expect(channel.connection_state).to eq('close')
      expect(channel.last_provider_activity_at).to be_nil
      expect(channel).not_to be_working_recently
    end

    it 'forgets the activity on logout.instance and remove.instance' do
      channel.record_provider_activity!
      perform_event('logout.instance')
      expect(channel.reload.last_provider_activity_at).to be_nil

      channel.record_provider_activity!
      perform_event('remove.instance')
      expect(channel.reload.last_provider_activity_at).to be_nil
    end
  end

  describe 'stale external_echo & historical upsert guards' do
    let(:channel) { create(:channel_whatsapp_web, history_lookback_days: 0) }

    before do
      channel.update!(created_at: 30.days.ago)
    end

    it 'skips MessageUpdateBackfillJob and echo_status_miss_count when messages.update has a stale messageTimestamp' do
      expect(Channels::WhatsappWeb::MessageUpdateBackfillJob).not_to receive(:set)

      described_class.new(
        channel: channel,
        payload: {
          event: 'messages.update',
          data: {
            keyId: 'stale-flat-update-1',
            remoteJid: '15551234567@s.whatsapp.net',
            fromMe: true,
            status: 'SERVER_ACK',
            messageTimestamp: 2.hours.ago.to_i
          }
        }.with_indifferent_access
      ).perform

      expect(channel.reload.sync_state_payload['echo_status_miss_count']).to eq(0)
      expect(
        WhatsappWeb::PendingMessageStatusCache.new(
          inbox_id: channel.inbox.id,
          source_id: 'stale-flat-update-1'
        ).peek
      ).to be_nil
    end

    it 'routes upsertType=append and stale outgoing echoes via HistoryImportService in resolved status without reopening resolved conversations' do
      expect(Channels::WhatsappWeb::OutgoingEchoJob).not_to receive(:set)

      stale_ts = 3.hours.ago.to_i
      described_class.new(
        channel: channel,
        payload: {
          event: 'messages.upsert',
          data: {
            upsertType: 'append',
            key: { id: 'append-echo-new-conv', remoteJid: '15554443333@s.whatsapp.net', fromMe: true },
            messageTimestamp: stale_ts,
            message: { conversation: 'Historical phone echo' }
          }
        }.with_indifferent_access
      ).perform

      imported_msg = channel.inbox.messages.find_by!(source_id: 'append-echo-new-conv')
      expect(imported_msg.content_attributes).to include('imported_history' => true, 'external_echo' => true)
      expect(imported_msg.created_at.to_i).to eq(stale_ts)
      expect(imported_msg.conversation.reload).to be_resolved

      contact = create(:contact, account: channel.account, phone_number: '+15556667777')
      contact_inbox = create(:contact_inbox, contact: contact, inbox: channel.inbox, source_id: '15556667777')
      resolved_conv = create(
        :conversation,
        account: channel.account,
        inbox: channel.inbox,
        contact: contact,
        contact_inbox: contact_inbox,
        status: :resolved
      )

      described_class.new(
        channel: channel,
        payload: {
          event: 'messages.upsert',
          data: {
            key: { id: 'stale-echo-resolved-conv', remoteJid: '15556667777@s.whatsapp.net', fromMe: true },
            messageTimestamp: 45.minutes.ago.to_i,
            message: { conversation: 'Delayed echo without upsertType' }
          }
        }.with_indifferent_access
      ).perform

      expect(resolved_conv.reload).to be_resolved
      expect(resolved_conv.messages.find_by!(source_id: 'stale-echo-resolved-conv').content_attributes['imported_history']).to be(true)
    end

    it 'drops pre-channel history when history_lookback_days is 0 and imports within lookback when positive' do
      channel.update!(created_at: 2.days.ago, history_lookback_days: 0)

      described_class.new(
        channel: channel,
        payload: {
          event: 'messages.upsert',
          data: {
            upsertType: 'append',
            key: { id: 'pre-channel-dropped', remoteJid: '15552221111@s.whatsapp.net', fromMe: true },
            messageTimestamp: 5.days.ago.to_i,
            message: { conversation: 'Pre-channel echo' }
          }
        }.with_indifferent_access
      ).perform

      expect(channel.inbox.messages.find_by(source_id: 'pre-channel-dropped')).to be_nil

      channel.update!(history_lookback_days: 7)
      described_class.new(
        channel: channel,
        payload: {
          event: 'messages.upsert',
          data: {
            upsertType: 'append',
            key: { id: 'pre-channel-within-lookback', remoteJid: '15552221111@s.whatsapp.net', fromMe: true },
            messageTimestamp: 5.days.ago.to_i,
            message: { conversation: 'Allowed lookback echo' }
          }
        }.with_indifferent_access
      ).perform

      imported = channel.inbox.messages.find_by!(source_id: 'pre-channel-within-lookback')
      expect(imported.conversation.reload).to be_resolved
    end

    it 'P1-1: keeps historical outgoing conversation resolved with nil waiting_since on a Captain-enabled inbox while live incoming stays pending' do
      create(:captain_assistant, account: channel.account)
      create(:captain_inbox, inbox: channel.inbox)
      channel.inbox.reload
      allow(Captain::Conversation::TypingIndicatorService).to receive(:turn_on)
      allow(Captain::Conversation::TypingIndicatorService).to receive(:turn_off)
      allow(Captain::Conversation::ResponseBuilderJob).to receive(:perform_later)

      expect(channel.inbox.captain_active?).to be(true)
      expect(channel.inbox.active_bot?).to be(true)

      described_class.new(
        channel: channel,
        payload: {
          event: 'messages.upsert',
          data: {
            key: { id: 'p1-1-captain-hist-out', remoteJid: '15553001001@s.whatsapp.net', fromMe: true },
            messageTimestamp: 1.hour.ago.to_i,
            message: { conversation: 'Hour-old outgoing echo on Captain inbox' }
          }
        }.with_indifferent_access
      ).perform

      hist_msg = channel.inbox.messages.find_by!(source_id: 'p1-1-captain-hist-out')
      hist_conv = hist_msg.conversation.reload
      expect(hist_conv).to be_resolved
      expect(hist_conv.waiting_since).to be_nil
      expect(channel.inbox.reload.captain_active?).to be(true)

      # Live incoming message on the same inbox still triggers normal Captain pending mode & waiting_since
      described_class.new(
        channel: channel,
        payload: {
          event: 'messages.upsert',
          data: {
            key: { id: 'p1-1-captain-live-in', remoteJid: '15553001002@s.whatsapp.net', fromMe: false },
            pushName: 'Live Patient',
            messageTimestamp: 5.seconds.ago.to_i,
            message: { conversation: 'Live incoming question' }
          }
        }.with_indifferent_access
      ).perform

      live_msg = channel.inbox.messages.find_by!(source_id: 'p1-1-captain-live-in')
      live_conv = live_msg.conversation.reload
      expect(live_conv).to be_pending
      expect(live_conv.waiting_since).to be_present
    end

    it 'P1-2 (delete before upsert): tombstones historical upsert and strips text and attachments on delete-then-upsert and replay' do
      tiny_png_b64 = Base64.strict_encode64("\x89PNG\r\n\x1a\nfakeimagebytes")
      described_class.new(
        channel: channel,
        payload: {
          event: 'messages.delete',
          data: { id: 'p1-2-del-before-hist', remoteJid: '15553002001@s.whatsapp.net', fromMe: true, status: 'DELETED' }
        }.with_indifferent_access
      ).perform

      upsert_payload = {
        event: 'messages.upsert',
        data: {
          key: { id: 'p1-2-del-before-hist', remoteJid: '15553002001@s.whatsapp.net', fromMe: true },
          messageTimestamp: 1.hour.ago.to_i,
          message: { imageMessage: { caption: 'Confidential revoked text 1', mimetype: 'image/png', fileName: 's1.png', base64: tiny_png_b64 } }
        }
      }.with_indifferent_access

      2.times { described_class.new(channel: channel, payload: upsert_payload).perform }

      msg = channel.inbox.messages.find_by!(source_id: 'p1-2-del-before-hist').reload
      expect(msg.content).to eq(I18n.t('conversations.messages.deleted'))
      expect(msg.content_attributes).to include('deleted' => true)
      expect(msg.content_attributes['history_attachment']).to be_nil
      expect(msg.attachments).to be_empty
      expect(WhatsappWeb::PendingMessageRevokeCache.new(inbox_id: channel.inbox.id, source_id: 'p1-2-del-before-hist').peek).to eq('1')
    ensure
      Redis::Alfred.scan_each(match: 'WHATSAPP_WEB_PENDING_MESSAGE_*') { |key| Redis::Alfred.delete(key) }
    end

    it 'P1-2 (upsert before delete): purges text, attachments, and history_attachment metadata when delete follows historical import' do
      tiny_png_b64 = Base64.strict_encode64("\x89PNG\r\n\x1a\nfakeimagebytes")
      described_class.new(
        channel: channel,
        payload: {
          event: 'messages.upsert',
          data: {
            key: { id: 'p1-2-hist-before-del', remoteJid: '15553002002@s.whatsapp.net', fromMe: true },
            messageTimestamp: 1.hour.ago.to_i,
            message: { imageMessage: { caption: 'Confidential revoked text 2', mimetype: 'image/png', fileName: 's2.png', base64: tiny_png_b64 } }
          }
        }.with_indifferent_access
      ).perform

      described_class.new(
        channel: channel,
        payload: {
          event: 'messages.delete',
          data: { id: 'p1-2-hist-before-del', remoteJid: '15553002002@s.whatsapp.net', fromMe: true, status: 'DELETED' }
        }.with_indifferent_access
      ).perform

      msg = channel.inbox.messages.find_by!(source_id: 'p1-2-hist-before-del').reload
      expect(msg.content).to eq(I18n.t('conversations.messages.deleted'))
      expect(msg.content_attributes).to include('deleted' => true)
      expect(msg.content_attributes['history_attachment']).to be_nil
      expect(msg.attachments).to be_empty
    ensure
      Redis::Alfred.scan_each(match: 'WHATSAPP_WEB_PENDING_MESSAGE_*') { |key| Redis::Alfred.delete(key) }
    end

    it 'P1-4: enforces identical channel.created_at / lookback policy for plain messages.upsert (< 10m) and upsertType=append' do
      channel.update!(created_at: 2.minutes.ago, history_lookback_days: 0)
      expect(Channels::WhatsappWeb::OutgoingEchoJob).not_to receive(:set)

      # Sent 3 minutes ago (< channel.created_at, < 10 minutes) WITHOUT upsertType -> dropped when lookback=0
      described_class.new(
        channel: channel,
        payload: {
          event: 'messages.upsert',
          data: {
            key: { id: 'p1-4-plain-dropped', remoteJid: '15553004001@s.whatsapp.net', fromMe: true },
            messageTimestamp: 3.minutes.ago.to_i,
            message: { conversation: 'Pre-channel plain echo within 10m' }
          }
        }.with_indifferent_access
      ).perform

      expect(channel.inbox.messages.find_by(source_id: 'p1-4-plain-dropped')).to be_nil

      # Positive lookback -> plain pre-channel upsert (< 10m) routes ONLY to HistoryImportService (never OutgoingEchoJob)
      channel.update!(history_lookback_days: 7)
      described_class.new(
        channel: channel,
        payload: {
          event: 'messages.upsert',
          data: {
            key: { id: 'p1-4-plain-history', remoteJid: '15553004001@s.whatsapp.net', fromMe: true },
            messageTimestamp: 3.minutes.ago.to_i,
            message: { conversation: 'Pre-channel plain echo allowed by lookback' }
          }
        }.with_indifferent_access
      ).perform

      imported = channel.inbox.messages.find_by!(source_id: 'p1-4-plain-history')
      expect(imported.content_attributes['imported_history']).to be(true)
      expect(imported.conversation.reload).to be_resolved
      expect(imported.conversation.waiting_since).to be_nil
    end

    it 'P2-b: rejects undated/invalid-timestamp append or echo upserts and never fabricates Time.current or bumps last_activity_at' do
      old_activity = 2.hours.ago.change(usec: 0)
      contact = create(:contact, account: channel.account, phone_number: '+15553005001')
      ci = create(:contact_inbox, contact: contact, inbox: channel.inbox, source_id: '15553005001')
      conv = create(
        :conversation,
        account: channel.account,
        inbox: channel.inbox,
        contact: contact,
        contact_inbox: ci,
        last_activity_at: old_activity
      )
      expect(Channels::WhatsappWeb::OutgoingEchoJob).not_to receive(:set)

      [
        { upsertType: 'append', key: { id: 'p2b-append-nil-ts', remoteJid: '15553005001@s.whatsapp.net', fromMe: true },
          message: { conversation: 'Undated append' } },
        { upsertType: 'append', key: { id: 'p2b-append-zero-ts', remoteJid: '15553005001@s.whatsapp.net', fromMe: true },
          messageTimestamp: 0, message: { conversation: 'Zero ts append' } },
        { key: { id: 'p2b-echo-zero-ts', remoteJid: '15553005001@s.whatsapp.net', fromMe: true },
          messageTimestamp: 0, message: { conversation: 'Zero ts plain echo' } }
      ].each do |data|
        described_class.new(
          channel: channel,
          payload: { event: 'messages.upsert', data: data }.with_indifferent_access
        ).perform
      end

      expect(channel.inbox.messages.where(source_id: %w[p2b-append-nil-ts p2b-append-zero-ts p2b-echo-zero-ts])).to be_empty
      expect(conv.reload.last_activity_at).to be_within(1.second).of(old_activity)

      # Even when HistoryImportService is invoked directly on an undated record (e.g., full sync), it never fabricates
      # external_created_at or advances last_activity_at to Time.current.
      WhatsappWeb::HistoryImportService.new(
        channel: channel,
        records: [
          {
            key: { id: 'p2b-direct-undated', remoteJid: '15553005001@s.whatsapp.net', fromMe: true },
            messageTimestamp: 0,
            message: { conversation: 'Direct undated history import' }
          }
        ]
      ).perform

      direct_msg = channel.inbox.messages.find_by!(source_id: 'p2b-direct-undated')
      expect(direct_msg.content_attributes['external_created_at']).to be_nil
      expect(conv.reload.last_activity_at).to be_within(1.second).of(old_activity)
    end

    it 'R2 P1-1a: retains pending revoke tombstone past 601 seconds and skips media download on delayed history import' do
      base_time = Time.current.change(usec: 0)
      channel.update!(created_at: base_time - 2.days, history_lookback_days: 45)
      media_fetch_calls = 0
      provider = channel.provider_service
      allow(channel).to receive(:provider_service).and_return(provider)
      allow(provider).to receive(:fetch_message_media) do
        media_fetch_calls += 1
        { base64: Base64.strict_encode64("\x89PNG\r\n\x1a\nsecret"), mimetype: 'image/png', fileName: 'secret.png' }
      end

      travel_to(base_time) do
        described_class.new(
          channel: channel,
          payload: {
            event: 'messages.delete',
            data: { id: 'r2-p1-1-601s', remoteJid: '15554001001@s.whatsapp.net', fromMe: true }
          }.with_indifferent_access
        ).perform
      end

      redis_key = format(Redis::Alfred::WHATSAPP_WEB_PENDING_MESSAGE_REVOKE, inbox_id: channel.inbox.id, source_id: 'r2-p1-1-601s')
      ttl_seconds = $alfred.with { |conn| conn.ttl(redis_key) } # rubocop:disable Style/GlobalVars
      expect(ttl_seconds).to be >= 45.days.to_i

      travel_to(base_time + 601.seconds) do
        described_class.new(
          channel: channel,
          payload: {
            event: 'messages.upsert',
            data: {
              key: { id: 'r2-p1-1-601s', remoteJid: '15554001001@s.whatsapp.net', fromMe: true },
              messageTimestamp: (base_time - 1.hour).to_i,
              message: { imageMessage: { caption: 'Leaked after 601s', mimetype: 'image/png', url: 'https://mmg.whatsapp.net/s.enc', mediaKey: 'abc' } }
            }
          }.with_indifferent_access
        ).perform
      end

      persisted = channel.inbox.messages.find_by!(source_id: 'r2-p1-1-601s').reload
      expect(media_fetch_calls).to eq(0)
      expect(persisted.content).to eq(I18n.t('conversations.messages.deleted'))
      expect(persisted.content_attributes).to include('deleted' => true)
      expect(persisted.attachments).to be_empty
    ensure
      Redis::Alfred.scan_each(match: 'WHATSAPP_WEB_PENDING_MESSAGE_*') { |key| Redis::Alfred.delete(key) }
    end

    it 'R2 P1-1b: performs zero media downloads in the losing RecordNotUnique worker when two history imports race after revoke' do
      WhatsappWeb::MessageSoftDeleteService.call(inbox: channel.inbox, source_id: 'r2-p1-1-race')
      record = {
        key: { id: 'r2-p1-1-race', remoteJid: '15554001002@s.whatsapp.net', fromMe: true },
        messageTimestamp: 1.hour.ago.to_i,
        message: { imageMessage: { caption: 'Revoked race caption', mimetype: 'image/png', url: 'https://mmg.whatsapp.net/race.enc', mediaKey: 'k1' } }
      }
      winner = WhatsappWeb::HistoryImportService.new(channel: channel, records: [record])
      loser = WhatsappWeb::HistoryImportService.new(channel: channel, records: [record])
      loser_media_calls = 0

      allow(loser).to receive(:prepare_attachment_file).and_wrap_original do |orig, *args, **kwargs|
        loser_media_calls += 1
        orig.call(*args, **kwargs)
      end
      winner_ran = false
      allow(loser).to receive(:prepare_record_content_and_media).and_wrap_original do |orig, *args, **kwargs|
        unless winner_ran
          winner_ran = true
          winner.perform
        end
        orig.call(*args, **kwargs)
      end

      loser.perform

      persisted = channel.inbox.messages.find_by!(source_id: 'r2-p1-1-race').reload
      expect(loser_media_calls).to eq(0)
      expect(persisted.content).to eq(I18n.t('conversations.messages.deleted'))
      expect(persisted.content_attributes).to include('deleted' => true)
    ensure
      Redis::Alfred.scan_each(match: 'WHATSAPP_WEB_PENDING_MESSAGE_*') { |key| Redis::Alfred.delete(key) }
    end

    it 'R2 P1-2: does not clobber deleted=true or resurrect history_attachment when soft_delete! races before restore_history_reply_reference!' do
      provider = channel.provider_service
      allow(channel).to receive(:provider_service).and_return(provider)
      allow(provider).to receive(:prefer_provider_media_for_history?).and_return(true)
      allow(provider).to receive(:fetch_message_media).and_return({ unavailable: true })
      allow(provider).to receive(:fetch_message_by_source_id).and_return(nil)
      importer = WhatsappWeb::HistoryImportService.new(
        channel: channel,
        records: [{
          key: { id: 'r2-p1-2-quote', remoteJid: '15554002001@s.whatsapp.net', fromMe: false },
          messageTimestamp: 1.hour.ago.to_i,
          message: {
            imageMessage: {
              mimetype: 'image/jpeg',
              url: 'https://example.com/deleted-secret.jpg',
              contextInfo: { stanzaId: 'missing-quoted-stanza-99' }
            }
          }
        }]
      )

      saw_stale_history_attachment = false
      allow(importer).to receive(:restore_history_reply_reference!).and_wrap_original do |orig, in_memory_msg, **kwargs|
        saw_stale_history_attachment = in_memory_msg.content_attributes.to_h.key?('history_attachment')
        separate_ar_instance = Message.find(in_memory_msg.id)
        WhatsappWeb::MessageSoftDeleteService.soft_delete!(separate_ar_instance)
        orig.call(in_memory_msg, **kwargs)
      end

      importer.perform

      reloaded = channel.inbox.messages.find_by!(source_id: 'r2-p1-2-quote').reload
      expect(saw_stale_history_attachment).to be(true)
      expect(reloaded.content).to eq(I18n.t('conversations.messages.deleted'))
      expect(reloaded.content_attributes['deleted']).to be(true)
      expect(reloaded.content_attributes).not_to have_key('history_attachment')
      expect(reloaded.content_attributes['in_reply_to_external_id']).to be_nil
    end

    it 'R2 P2-3: blocks plain outgoing upserts with messageTimestamp={} or false or empty string from entering the live path' do
      expect(Channels::WhatsappWeb::OutgoingEchoJob).not_to receive(:set)
      expect(WhatsappWeb::IncomingMessageService).not_to receive(:new)

      [{}, false, ''].each_with_index do |bad_ts, idx|
        described_class.new(
          channel: channel,
          payload: {
            event: 'messages.upsert',
            data: {
              key: { id: "r2-p2-3-bad-#{idx}", remoteJid: '15554003001@s.whatsapp.net', fromMe: true },
              messageTimestamp: bad_ts,
              message: { conversation: "Invalid ts #{idx}" }
            }
          }
        ).perform
      end

      expect(channel.inbox.messages.where("source_id LIKE 'r2-p2-3-bad-%'")).to be_empty
      expect(channel.inbox.conversations.joins(:contact).where(contacts: { phone_number: '+15554003001' })).to be_empty
    end

    it 'R2 P2-4: skips undated history records for a brand-new contact without conversations instead of fabricating Time.current' do
      provider = instance_double(
        WhatsappWeb::Providers::EvolutionService,
        fetch_messages: {
          'messages' => {
            'pages' => 1,
            'records' => [
              { 'key' => { 'id' => 'r2-p2-4-undated-new', 'remoteJid' => '15554004001@s.whatsapp.net', 'fromMe' => false },
                'message' => { 'conversation' => 'Undated history for brand-new contact' } }
            ]
          }
        }
      )
      allow(channel).to receive(:provider_service).and_return(provider)
      allow(channel).to receive(:record_incremental_sync!)
      allow(channel).to receive(:preferred_history_sync_mode).and_return('incremental')

      result = WhatsappWeb::HistorySyncService.new(channel: channel, mode: 'incremental').perform

      expect(result).to eq(messages_imported: 0, contacts_touched: 0)
      expect(channel.inbox.messages.find_by(source_id: 'r2-p2-4-undated-new')).to be_nil
      expect(channel.inbox.conversations.joins(:contact).where(contacts: { phone_number: '+15554004001' })).to be_empty
    end

    it 'R3 P1-1: preserves revoked tombstone across Redis flush/expiry and 31-day advance on full history import' do
      base_time = Time.current.change(usec: 0)
      media_fetches = 0
      provider = instance_double(
        WhatsappWeb::Providers::EvolutionService,
        fetch_contacts: [], fetch_chats: [], prefer_provider_media_for_history?: true,
        fetch_messages: {
          'messages' => {
            'pages' => 1,
            'records' => [{
              'key' => { 'id' => 'r3-p1-1-day31', 'remoteJid' => '15554005001@s.whatsapp.net', 'fromMe' => false },
              'messageTimestamp' => (base_time - 5.minutes).to_i,
              'message' => {
                'imageMessage' => { 'caption' => 'Secret revoked text', 'mimetype' => 'image/png', 'url' => 'https://example.com/revoked.png' }
              }
            }]
          }
        }
      )
      allow(provider).to receive(:fetch_message_media) { media_fetches += 1 }
      allow(Down).to receive(:download) { media_fetches += 1 }
      allow(channel).to receive(:provider_service).and_return(provider)
      allow(channel).to receive(:record_history_sync!)
      allow(channel).to receive(:preferred_history_sync_mode).and_return('incremental')

      2.times { WhatsappWeb::MessageSoftDeleteService.call(inbox: channel.inbox, source_id: 'r3-p1-1-day31') }
      redis_key = format(Redis::Alfred::WHATSAPP_WEB_PENDING_MESSAGE_REVOKE, inbox_id: channel.inbox.id, source_id: 'r3-p1-1-day31')
      Redis::Alfred.delete(redis_key)
      $alfred.with { |conn| conn.respond_to?(:redis) ? conn.redis.flushdb : conn.flushdb } # rubocop:disable Style/GlobalVars
      expect($alfred.with { |conn| conn.get(redis_key) }).to be_nil # rubocop:disable Style/GlobalVars

      travel_to(base_time + 31.days) do
        Whatsapp::PendingMessageMutationSweepJob.perform_now
        WhatsappWeb::HistorySyncService.new(channel: channel, mode: 'full').perform
      end

      persisted = channel.inbox.messages.find_by!(source_id: 'r3-p1-1-day31').reload
      tombstone_count = Whatsapp::PendingMessageMutation.where(inbox_id: channel.inbox.id, target_source_id: 'r3-p1-1-day31').count
      expect(media_fetches).to eq(0)
      expect(tombstone_count).to eq(1)
      expect(persisted.content).to eq(I18n.t('conversations.messages.deleted'))
      expect(persisted.content_attributes['deleted']).to be(true)
      expect(persisted.attachments).to be_empty
    end

    it 'R3 P1-2a: performs zero media downloads when repeat messages.delete arrives between duplicate check and loser media prep' do
      WhatsappWeb::MessageSoftDeleteService.call(inbox: channel.inbox, source_id: 'r3-p1-2-repeat-del')
      record = {
        key: { id: 'r3-p1-2-repeat-del', remoteJid: '15554005002@s.whatsapp.net', fromMe: false },
        messageTimestamp: 5.minutes.ago.to_i,
        message: { imageMessage: { caption: 'Revoked file', mimetype: 'image/png', mediaUrl: 'https://example.com/file.png' } }
      }
      media_downloads = 0
      allow(Down).to receive(:download) { media_downloads += 1 }
      allow(channel.provider_service).to receive(:fetch_message_media) { media_downloads += 1 }

      winner = WhatsappWeb::HistoryImportService.new(channel: channel, records: [record])
      loser = WhatsappWeb::HistoryImportService.new(channel: channel, records: [record])
      interleaved = false
      allow(loser).to receive(:import_new_history_record).and_wrap_original do |orig, *args|
        unless interleaved
          interleaved = true
          winner.perform
          WhatsappWeb::MessageSoftDeleteService.call(inbox: channel.inbox, source_id: 'r3-p1-2-repeat-del')
        end
        orig.call(*args)
      end

      loser.perform

      persisted = channel.inbox.messages.find_by!(source_id: 'r3-p1-2-repeat-del').reload
      expect(media_downloads).to eq(0)
      expect(persisted.content).to eq(I18n.t('conversations.messages.deleted'))
      expect(persisted.content_attributes['deleted']).to be(true)
      expect(persisted.attachments).to be_empty
    end

    it 'R3 P1-2b: performs zero media downloads when history import races live IncomingMessageService after revoke' do
      WhatsappWeb::MessageSoftDeleteService.call(inbox: channel.inbox, source_id: 'r3-p1-2-live-race')
      payload = {
        key: { id: 'r3-p1-2-live-race', remoteJid: '15554005003@s.whatsapp.net', fromMe: false },
        messageTimestamp: 2.minutes.ago.to_i,
        message: { imageMessage: { caption: 'Live+history revoked', mimetype: 'image/png', url: 'https://example.com/live.png' } }
      }
      media_downloads = 0
      allow(Down).to receive(:download) { media_downloads += 1 }
      allow(channel.provider_service).to receive(:fetch_message_media) { media_downloads += 1 }

      importer = WhatsappWeb::HistoryImportService.new(channel: channel, records: [payload])
      live_ran = false
      allow(importer).to receive(:import_new_history_record).and_wrap_original do |orig, *args|
        unless live_ran
          live_ran = true
          WhatsappWeb::IncomingMessageService.new(inbox: channel.inbox, params: payload, outgoing_echo: false).perform
        end
        orig.call(*args)
      end

      importer.perform

      persisted = channel.inbox.messages.find_by!(source_id: 'r3-p1-2-live-race').reload
      expect(media_downloads).to eq(0)
      expect(persisted.content).to eq(I18n.t('conversations.messages.deleted'))
      expect(persisted.content_attributes['deleted']).to be(true)
      expect(persisted.attachments).to be_empty
    end
  end
end

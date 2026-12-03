require 'rails_helper'

RSpec.describe WhatsappWeb::IncomingMessageService do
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
    Redis::Alfred.scan_each(match: 'MESSAGE_SOURCE_KEY::*') do |key|
      Redis::Alfred.delete(key)
    end
    Redis::Alfred.scan_each(match: 'WHATSAPP_WEB_PENDING_MESSAGE_STATUS::*') do |key|
      Redis::Alfred.delete(key)
    end
  end

  describe '#perform' do
    let(:channel) { create(:channel_whatsapp_web) }
    let(:inbox) { channel.inbox }
    let(:contact) { create(:contact, account: inbox.account, phone_number: '+15551234567') }
    let(:contact_inbox) { create(:contact_inbox, contact: contact, inbox: inbox, source_id: '15551234567') }
    let(:conversation) { create(:conversation, account: inbox.account, inbox: inbox, contact: contact, contact_inbox: contact_inbox) }
    let(:base_payload) do
      {
        key: {
          id: 'REPLY_MESSAGE_ID',
          remoteJid: '15551234567@s.whatsapp.net'
        },
        pushName: 'Reply Author',
        message: {
          conversation: 'This is a reply'
        }
      }.with_indifferent_access
    end

    let!(:original_message) do
      create(:message, account: inbox.account, inbox: inbox, conversation: conversation, source_id: 'ORIGINAL_MESSAGE_ID')
    end

    it 'rejects an encrypted edit passed directly from an old queue entry' do
      record = base_payload.deep_merge(key: { fromMe: true })
      record[:message] = {
        deviceSentMessage: { message: { secretEncryptedMessage: { secretEncType: 'MESSAGE_EDIT', encPayload: 'raw-edit' } } }
      }

      expect do
        described_class.new(inbox: inbox, params: record, outgoing_echo: true).perform
      end.not_to(change { inbox.messages.count })

      expect(inbox.messages.exists?(source_id: 'REPLY_MESSAGE_ID')).to be(false)
    end

    it 'maps top-level contextInfo replies to in_reply_to' do
      described_class.new(inbox: inbox, params: base_payload.deep_merge(contextInfo: { stanzaId: 'ORIGINAL_MESSAGE_ID' })).perform

      reply_message = conversation.messages.find_by(source_id: 'REPLY_MESSAGE_ID')
      expect(reply_message.content_attributes['in_reply_to']).to eq(original_message.id)
      expect(reply_message.content_attributes['in_reply_to_external_id']).to eq('ORIGINAL_MESSAGE_ID')
    end

    [false, true].each do |outgoing_echo|
      direction = outgoing_echo ? 'an external echo' : 'an incoming message'

      it "keeps the quoted provider ID for #{direction} when the original has not arrived" do
        params = base_payload.deep_merge(key: { fromMe: outgoing_echo }, contextInfo: { stanzaId: 'MISSING_ORIGINAL' })
        described_class.new(inbox: inbox, params: params, outgoing_echo: outgoing_echo).perform

        reply_message = conversation.messages.find_by!(source_id: 'REPLY_MESSAGE_ID')
        expect(reply_message.content_attributes['in_reply_to_external_id']).to eq('MISSING_ORIGINAL')
        expect(reply_message.content_attributes['in_reply_to']).to be_nil
      end
    end

    it 'maps nested message.contextInfo replies to in_reply_to' do
      params = base_payload.deep_merge(
        message: {
          conversation: 'Nested reply',
          contextInfo: { stanzaId: 'ORIGINAL_MESSAGE_ID' }
        }
      )

      described_class.new(inbox: inbox, params: params).perform

      reply_message = conversation.messages.find_by(source_id: 'REPLY_MESSAGE_ID')
      expect(reply_message.content).to eq('Nested reply')
      expect(reply_message.content_attributes['in_reply_to']).to eq(original_message.id)
      expect(reply_message.content_attributes['in_reply_to_external_id']).to eq('ORIGINAL_MESSAGE_ID')
    end

    it 'starts a new conversation as pending when the channel is configured that way' do
      pending_channel = create(:channel_whatsapp_web, conversation_pending: true)
      allow(Rails.configuration.dispatcher).to receive(:dispatch).and_call_original
      expect(Rails.configuration.dispatcher).to receive(:dispatch).with(
        Events::Types::MESSAGE_CREATED,
        anything,
        hash_including(message: have_attributes(source_id: 'pending-message-1'))
      ).and_call_original

      described_class.new(
        inbox: pending_channel.inbox,
        params: {
          key: {
            id: 'pending-message-1',
            remoteJid: '15557654321@s.whatsapp.net'
          },
          pushName: 'Pending Author',
          message: {
            conversation: 'Need help'
          }
        }.with_indifferent_access
      ).perform

      conversation = pending_channel.inbox.conversations.order(:id).last
      expect(conversation.status).to eq('pending')
      expect(conversation.messages.find_by!(source_id: 'pending-message-1').content).to eq('Need help')
    end

    it 'starts a new conversation as open when the channel does not request pending' do
      open_channel = create(:channel_whatsapp_web, conversation_pending: false)
      described_class.new(
        inbox: open_channel.inbox,
        params: {
          key: { id: 'DEFAULT_OPEN_MESSAGE', remoteJid: '15557654322@s.whatsapp.net' },
          message: { conversation: 'Default open' }
        }.with_indifferent_access
      ).perform

      conversation = open_channel.inbox.conversations.order(:id).last
      expect(conversation.reload.status).to eq('open')
      expect(conversation.messages.find_by!(source_id: 'DEFAULT_OPEN_MESSAGE').content).to eq('Default open')
    end

    it 'keeps every message in an initial pending contact batch pending' do
      pending_channel = create(:channel_whatsapp_web, conversation_pending: true)
      batch_params = {
        contacts: [{ wa_id: '15557654321@s.whatsapp.net', profile: { name: 'Batch Owner' } }],
        messages: [{
          id: 'PENDING_CONTACT_BATCH',
          type: 'contacts',
          contacts: [
            { name: { first_name: 'First' }, phones: [{ phone: '+15557654321' }] },
            { name: { first_name: 'Second' }, phones: [{ phone: '+15557654322' }] }
          ]
        }]
      }.with_indifferent_access
      service = described_class.new(
        inbox: pending_channel.inbox,
        params: {
          key: { id: 'PENDING_CONTACT_BATCH', remoteJid: '15557654321@s.whatsapp.net' },
          message: { conversation: 'contact batch' }
        }.with_indifferent_access
      )
      allow(service).to receive(:processed_params) do
        service.instance_variable_set(:@processed_params, batch_params)
        batch_params
      end
      allow(Rails.configuration.dispatcher).to receive(:dispatch).and_call_original
      expect(Rails.configuration.dispatcher).to receive(:dispatch).with(
        Events::Types::MESSAGE_CREATED,
        anything,
        hash_including(:message)
      ).twice.and_call_original

      service.perform

      conversation = pending_channel.inbox.conversations.order(:id).last
      expect(conversation.reload.status).to eq('pending')
      source_ids = conversation.messages.where('source_id LIKE ?', 'PENDING_CONTACT_BATCH:contact:%').pluck(:source_id)
      expect(source_ids).to contain_exactly('PENDING_CONTACT_BATCH:contact:0', 'PENDING_CONTACT_BATCH:contact:1')
    end

    it 'does not reopen an initial pending conversation when an incoming source id is replayed' do
      pending_channel = create(:channel_whatsapp_web, conversation_pending: true)
      inbox = pending_channel.inbox
      payload = {
        key: { id: 'REPLAYED_PENDING_MESSAGE', remoteJid: '15557654323@s.whatsapp.net' },
        pushName: 'Pending Author',
        message: { conversation: 'Initial message' }
      }.with_indifferent_access

      described_class.new(inbox: inbox, params: payload.deep_dup).perform
      conversation = inbox.conversations.order(:id).last
      expect(conversation.reload.status).to eq('pending')

      described_class.new(inbox: inbox, params: payload.deep_dup).perform

      expect(conversation.reload.status).to eq('pending')
      expect(conversation.messages.where(source_id: 'REPLAYED_PENDING_MESSAGE').count).to eq(1)
    end

    it 'opens an explicitly pending conversation on a later incoming message' do
      pending_channel = create(:channel_whatsapp_web, conversation_pending: true)
      inbox = pending_channel.inbox
      first_payload = {
        key: { id: 'INITIAL_PENDING_MESSAGE', remoteJid: '15557654321@s.whatsapp.net' },
        pushName: 'Pending Author',
        message: { conversation: 'Initial message' }
      }.with_indifferent_access
      described_class.new(inbox: inbox, params: first_payload).perform
      conversation = inbox.conversations.order(:id).last
      expect(conversation.reload.status).to eq('pending')

      later_payload = first_payload.deep_merge(
        key: { id: 'LATER_PENDING_MESSAGE' },
        message: { conversation: 'A later message' }
      )
      described_class.new(inbox: inbox, params: later_payload).perform

      expect(conversation.reload.status).to eq('open')
      expect(conversation.messages.pluck(:source_id)).to include('INITIAL_PENDING_MESSAGE', 'LATER_PENDING_MESSAGE')
    end

    it 'opens an explicitly pending conversation when a public outgoing echo arrives' do
      pending_channel = create(:channel_whatsapp_web, conversation_pending: true)
      inbox = pending_channel.inbox
      described_class.new(
        inbox: inbox,
        params: {
          key: { id: 'INITIAL_PENDING_FOR_ECHO', remoteJid: '15557654321@s.whatsapp.net' },
          message: { conversation: 'Initial message' }
        }.with_indifferent_access
      ).perform
      conversation = inbox.conversations.order(:id).last
      expect(conversation.reload.status).to eq('pending')

      described_class.new(
        inbox: inbox,
        params: {
          key: { id: 'PUBLIC_REPLY_ECHO', remoteJid: '15557654321@s.whatsapp.net', fromMe: true },
          message: { extendedTextMessage: { text: 'Agent reply' } }
        }.with_indifferent_access,
        outgoing_echo: true
      ).perform

      expect(conversation.reload.status).to eq('open')
      expect(conversation.messages.find_by!(source_id: 'PUBLIC_REPLY_ECHO')).to have_attributes(
        message_type: 'outgoing', status: 'delivered'
      )
    end

    it 'creates outgoing echo messages for mobile text sends' do
      described_class.new(
        inbox: inbox,
        params: {
          key: {
            id: 'OUTGOING_TEXT_1',
            remoteJid: '15551234567@s.whatsapp.net',
            fromMe: true
          },
          message: {
            extendedTextMessage: {
              text: 'Sent from the phone'
            }
          }
        }.with_indifferent_access,
        outgoing_echo: true
      ).perform

      outgoing_message = conversation.messages.find_by(source_id: 'OUTGOING_TEXT_1')
      expect(outgoing_message).to be_present
      expect(outgoing_message.message_type).to eq('outgoing')
      expect(outgoing_message.status).to eq('delivered')
      expect(outgoing_message.sender).to be_nil
      expect(outgoing_message.content).to eq('Sent from the phone')
      expect(outgoing_message.content_attributes['external_echo']).to eq(true)
    end

    it 'does not overwrite the contact name with an outgoing echo pushName' do
      contact.update!(name: 'Alice')

      described_class.new(
        inbox: inbox,
        params: {
          key: {
            id: 'OUTGOING_TEXT_NAME_GUARD',
            remoteJid: '15551234567@s.whatsapp.net',
            fromMe: true
          },
          pushName: 'Akhan',
          message: {
            extendedTextMessage: {
              text: 'Outgoing name should stay low trust'
            }
          }
        }.with_indifferent_access,
        outgoing_echo: true
      ).perform

      expect(contact.reload.name).to eq('Alice')
      expect(contact.additional_attributes['last_provider_display_name']).to be_nil
    end

    it 'applies a cached provider status when the message arrives after a status update' do
      WhatsappWeb::PendingMessageStatusCache.new(
        inbox_id: inbox.id,
        source_id: 'OUTGOING_TEXT_2'
      ).write('READ')

      described_class.new(
        inbox: inbox,
        params: {
          key: {
            id: 'OUTGOING_TEXT_2',
            remoteJid: '15551234567@s.whatsapp.net',
            fromMe: true
          },
          message: {
            extendedTextMessage: {
              text: 'Sent from the phone after a cached status'
            }
          }
        }.with_indifferent_access,
        outgoing_echo: true
      ).perform

      outgoing_message = conversation.messages.find_by(source_id: 'OUTGOING_TEXT_2')
      expect(outgoing_message).to be_present
      expect(outgoing_message.status).to eq('read')
      expect(
        WhatsappWeb::PendingMessageStatusCache.new(
          inbox_id: inbox.id,
          source_id: 'OUTGOING_TEXT_2'
        ).peek
      ).to be_nil
    end

    it 'treats unique-index races as idempotent when the message was already created concurrently' do
      create(
        :message,
        account: inbox.account,
        inbox: inbox,
        conversation: conversation,
        source_id: 'RACE_MESSAGE_1',
        message_type: :incoming
      )

      service = described_class.new(
        inbox: inbox,
        params: {
          key: {
            id: 'RACE_MESSAGE_1',
            remoteJid: '15551234567@s.whatsapp.net'
          },
          pushName: 'Race Winner',
          message: {
            conversation: 'Created elsewhere first'
          }
        }.with_indifferent_access
      )

      allow(service).to receive(:find_message_by_source_id).and_return(nil)
      allow(service).to receive(:lock_message_source_id!).and_return(true)

      expect { service.perform }.not_to raise_error
      expect(inbox.messages.where(source_id: 'RACE_MESSAGE_1').count).to eq(1)
    end

    it 'creates outgoing echo media messages without retrying when provider media URL is expired' do
      allow(Down).to receive(:download)
        .with('https://mmg.whatsapp.net/expired-media')
        .and_raise(Down::ClientError.new('403 Forbidden'))
      provider_service = instance_double(
        WhatsappWeb::Providers::EvolutionService,
        fetch_message_media: { unavailable: true },
        fetch_message_by_source_id: nil
      )
      allow(inbox.channel).to receive(:provider_service).and_return(provider_service)

      expect do
        described_class.new(
          inbox: inbox,
          params: {
            key: {
              id: 'OUTGOING_EXPIRED_MEDIA_1',
              remoteJid: '15551234567@s.whatsapp.net',
              fromMe: true
            },
            message: {
              imageMessage: {
                caption: 'Phone photo with expired provider media',
                mimetype: 'image/jpeg',
                fileName: 'expired.jpg',
                mediaUrl: 'https://mmg.whatsapp.net/expired-media'
              }
            }
          }.with_indifferent_access,
          outgoing_echo: true
        ).perform
      end.not_to raise_error

      outgoing_message = conversation.messages.find_by(source_id: 'OUTGOING_EXPIRED_MEDIA_1')
      expect(outgoing_message).to be_present
      expect(outgoing_message.message_type).to eq('outgoing')
      expect(outgoing_message.status).to eq('delivered')
      expect(outgoing_message.content).to eq('Phone photo with expired provider media')
      expect(outgoing_message.content_attributes['external_echo']).to be(true)
      expect(outgoing_message.attachments).to be_empty
    end

    it 'uses provider media fallback when live media arrives without webhook base64 or a durable media URL' do
      expect(Down).not_to receive(:download)
      provider_service = instance_double(WhatsappWeb::Providers::EvolutionService)
      allow(provider_service).to receive(:fetch_message_by_source_id).and_return(nil)
      expect(provider_service).to receive(:fetch_message_media).with(
        record: hash_including(key: hash_including(id: 'INCOMING_PROVIDER_MEDIA_1'))
      ).and_return(
        {
          base64: Base64.strict_encode64('provider-image-bytes'),
          fileName: 'provider-image.png',
          mimetype: 'image/png'
        }
      )
      allow_any_instance_of(Channel::WhatsappWeb).to receive(:provider_service).and_return(provider_service)

      described_class.new(
        inbox: inbox,
        params: {
          key: {
            id: 'INCOMING_PROVIDER_MEDIA_1',
            remoteJid: '15551234567@s.whatsapp.net'
          },
          pushName: 'Alice',
          message: {
            imageMessage: {
              caption: 'Provider fallback photo',
              mimetype: 'image/png',
              fileName: 'original-name.png'
            }
          }
        }.with_indifferent_access
      ).perform

      incoming_message = conversation.messages.find_by(source_id: 'INCOMING_PROVIDER_MEDIA_1')
      expect(incoming_message).to be_present
      expect(incoming_message.content).to eq('Provider fallback photo')
      expect(incoming_message.attachments.size).to eq(1)
      expect(incoming_message.attachments.first.file_type).to eq('image')
      expect(incoming_message.attachments.first.file.attached?).to be(true)
    end

    it 'keeps the live message and enqueues media backfill when provider media is temporarily unavailable' do
      provider_service = instance_double(WhatsappWeb::Providers::EvolutionService)
      allow(provider_service).to receive(:fetch_message_media).and_raise(StandardError, 'provider timeout')
      allow(provider_service).to receive(:fetch_message_by_source_id).and_return(nil)
      allow_any_instance_of(Channel::WhatsappWeb).to receive(:provider_service).and_return(provider_service)

      expect do
        described_class.new(
          inbox: inbox,
          params: {
            key: {
              id: 'INCOMING_PROVIDER_MEDIA_RETRY_1',
              remoteJid: '15551234567@s.whatsapp.net'
            },
            pushName: 'Alice',
            message: {
              videoMessage: {
                caption: 'Video that needs async media retry',
                mimetype: 'video/mp4',
                fileName: 'clip.mp4'
              }
            }
          }.with_indifferent_access
        ).perform
      end.to have_enqueued_job(Channels::WhatsappWeb::MediaAttachmentBackfillJob).with(
        channel.id,
        'INCOMING_PROVIDER_MEDIA_RETRY_1',
        hash_including('key' => hash_including('id' => 'INCOMING_PROVIDER_MEDIA_RETRY_1')),
        1
      )

      incoming_message = conversation.messages.find_by(source_id: 'INCOMING_PROVIDER_MEDIA_RETRY_1')
      expect(incoming_message).to be_present
      expect(incoming_message.content).to eq('Video that needs async media retry')
      expect(incoming_message.attachments).to be_empty
    end

    it 'decrypts encrypted WhatsApp CDN media natively with proper filename, MIME type, and non-.enc extension' do
      plaintext = "PK\x03\x04decrypted-xlsx-payload".b
      raw_key = Random.bytes(32)
      expanded = OpenSSL::KDF.hkdf(raw_key, salt: "\x00".b * 32, info: 'WhatsApp Document Keys', length: 112, hash: 'SHA256')
      cipher = OpenSSL::Cipher.new('AES-256-CBC').tap do |c|
        c.encrypt
        c.key = expanded.byteslice(16, 32)
        c.iv = expanded.byteslice(0, 16)
      end
      ciphertext = cipher.update(plaintext) + cipher.final
      mac = OpenSSL::HMAC.digest('SHA256', expanded.byteslice(48, 32), expanded.byteslice(0, 16) + ciphertext).byteslice(0, 10)
      enc_tf = Tempfile.new(['wa-cdn', '.enc']).tap do |tf|
        tf.binmode
        tf.write(ciphertext + mac)
        tf.rewind
      end
      xlsx_mime = 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'
      cdn_url = 'https://mmg.whatsapp.net/v/t62.7119-24/445566.enc?ccb=11-4'

      provider_service = instance_double(WhatsappWeb::Providers::EvolutionService)
      allow(provider_service).to receive(:fetch_message_media).and_raise(StandardError, 'Evolution media error')
      allow(provider_service).to receive(:fetch_message_by_source_id).and_return(nil)
      allow(inbox.channel).to receive(:provider_service).and_return(provider_service)
      allow(Resolv).to receive(:getaddresses).with('mmg.whatsapp.net').and_return(['157.240.1.53'])
      expect(Down).to receive(:download)
        .with(cdn_url, hash_including(max_redirects: 0, open_timeout: 10, read_timeout: 30))
        .and_return(enc_tf)

      described_class.new(
        inbox: inbox,
        params: {
          key: { id: 'INCOMING_ENC_XLSX_1', remoteJid: '15551234567@s.whatsapp.net' },
          pushName: 'Alice',
          message: {
            documentMessage: {
              caption: 'Monthly spreadsheet',
              mimetype: xlsx_mime,
              fileName: 'monthly.xlsx.enc',
              url: cdn_url,
              mediaKey: Base64.strict_encode64(raw_key),
              fileSha256: Base64.strict_encode64(OpenSSL::Digest::SHA256.digest(plaintext))
            }
          }
        }.with_indifferent_access
      ).perform

      att = conversation.messages.find_by!(source_id: 'INCOMING_ENC_XLSX_1').attachments.first
      expect(att.extension).to eq('xlsx')
      expect(att.file_type).to eq('file')
      expect(att.file.filename.to_s).to eq('monthly.xlsx')
      expect(att.file.content_type).to eq(xlsx_mime)
      expect(att.file.blob.open { |tf| File.binread(tf.path) }).to eq(plaintext)
    end

    it 'refetches @lid record on 404 unavailable and preserves real filename and MIME for stubbed webhooks' do
      plaintext = "PK\x03\x04lid-404-quarterly-xlsx".b
      raw_key = Random.bytes(32)
      expanded = OpenSSL::KDF.hkdf(raw_key, salt: "\x00".b * 32, info: 'WhatsApp Document Keys', length: 112, hash: 'SHA256')
      cipher = OpenSSL::Cipher.new('AES-256-CBC').tap do |c|
        c.encrypt
        c.key = expanded.byteslice(16, 32)
        c.iv = expanded.byteslice(0, 16)
      end
      ciphertext = cipher.update(plaintext) + cipher.final
      mac = OpenSSL::HMAC.digest('SHA256', expanded.byteslice(48, 32), expanded.byteslice(0, 16) + ciphertext).byteslice(0, 10)
      enc_tf = Tempfile.new(['wa-lid-404', '.enc']).tap do |tf|
        tf.binmode
        tf.write(ciphertext + mac)
        tf.rewind
      end
      xlsx_mime = 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'
      cdn_url = 'https://mmg.whatsapp.net/v/t62.7119-24/lid_quarterly.enc'

      provider_service = instance_double(WhatsappWeb::Providers::EvolutionService)
      allow(provider_service).to receive(:fetch_message_media).and_return(unavailable: true, status: 404)
      expect(provider_service).to receive(:fetch_message_by_source_id).once.and_return(
        'key' => { 'id' => 'INCOMING_LID_404_XLSX', 'remoteJid' => '2455667788@lid', 'fromMe' => false },
        'message' => {
          'documentMessage' => {
            'url' => cdn_url,
            'mediaKey' => Base64.strict_encode64(raw_key),
            'fileName' => 'Quarterly_Report.xlsx',
            'mimetype' => xlsx_mime
          }
        }
      )
      allow(inbox.channel).to receive(:provider_service).and_return(provider_service)
      allow(Resolv).to receive(:getaddresses).with('mmg.whatsapp.net').and_return(['157.240.1.53'])
      expect(Down).to receive(:download)
        .with(cdn_url, hash_including(max_redirects: 0, open_timeout: 10, read_timeout: 30))
        .and_return(enc_tf)

      described_class.new(
        inbox: inbox,
        params: {
          key: { id: 'INCOMING_LID_404_XLSX', remoteJid: '15551234567@s.whatsapp.net' },
          pushName: 'Alice',
          message: { documentMessage: { caption: 'Q3 report' } }
        }.with_indifferent_access
      ).perform

      att = conversation.messages.find_by!(source_id: 'INCOMING_LID_404_XLSX').attachments.first
      expect(att.extension).to eq('xlsx')
      expect(att.file.filename.to_s).to eq('Quarterly_Report.xlsx')
      expect(att.file.content_type).to eq(xlsx_mime)
    end

    it 'unwraps incoming ephemeralMessage media and supports incoming ptvMessage video notes' do
      pdf_b64 = Base64.strict_encode64('%PDF-1.7-ephemeral-doc')
      mp4_b64 = Base64.strict_encode64("\x00\x00\x00\x18ftypmp42ptv-note")

      described_class.new(
        inbox: inbox,
        params: {
          key: { id: 'INCOMING_EPHEMERAL_DOC_1', remoteJid: '15551234567@s.whatsapp.net' },
          pushName: 'Alice',
          message: {
            ephemeralMessage: {
              message: {
                documentMessage: { caption: 'Ephemeral PDF', mimetype: 'application/pdf', fileName: 'ephemeral.pdf', base64: pdf_b64 }
              }
            }
          }
        }.with_indifferent_access
      ).perform

      described_class.new(
        inbox: inbox,
        params: {
          key: { id: 'INCOMING_PTV_1', remoteJid: '15551234567@s.whatsapp.net' },
          pushName: 'Alice',
          message: {
            ptvMessage: { caption: 'Circular video note', mimetype: 'video/mp4', base64: mp4_b64 }
          }
        }.with_indifferent_access
      ).perform

      ephemeral_att = conversation.messages.find_by!(source_id: 'INCOMING_EPHEMERAL_DOC_1').attachments.first
      ptv_att = conversation.messages.find_by!(source_id: 'INCOMING_PTV_1').attachments.first
      expect(ephemeral_att.extension).to eq('pdf')
      expect(ephemeral_att.file_type).to eq('file')
      expect(ptv_att.extension).to eq('mp4')
      expect(ptv_att.file_type).to eq('video')
    end

    it 'creates outgoing echo media messages for mobile sends' do
      image_base64 = Base64.strict_encode64(File.binread(Rails.root.join('spec/assets/avatar.png')))

      described_class.new(
        inbox: inbox,
        params: {
          key: {
            id: 'OUTGOING_MEDIA_1',
            remoteJid: '15551234567@s.whatsapp.net',
            fromMe: true
          },
          message: {
            imageMessage: {
              caption: 'Phone photo',
              mimetype: 'image/png',
              fileName: 'avatar.png'
            },
            base64: image_base64
          }
        }.with_indifferent_access,
        outgoing_echo: true
      ).perform

      outgoing_message = conversation.messages.find_by(source_id: 'OUTGOING_MEDIA_1')
      expect(outgoing_message).to be_present
      expect(outgoing_message.message_type).to eq('outgoing')
      expect(outgoing_message.content).to eq('Phone photo')
      expect(outgoing_message.content_attributes['external_echo']).to eq(true)
      expect(outgoing_message.attachments.size).to eq(1)
      expect(outgoing_message.attachments.first.file_type).to eq('image')
      expect(outgoing_message.attachments.first.file.attached?).to be(true)
    end

    it 'creates outgoing echo document messages with captions from the mobile client' do
      document_base64 = Base64.strict_encode64(File.binread(Rails.root.join('spec/fixtures/files/sample.pdf')))

      described_class.new(
        inbox: inbox,
        params: {
          key: {
            id: 'OUTGOING_DOCUMENT_1',
            remoteJid: '15551234567@s.whatsapp.net',
            fromMe: true
          },
          message: {
            documentWithCaptionMessage: {
              message: {
                documentMessage: {
                  caption: 'Contract draft',
                  mimetype: 'application/pdf',
                  fileName: 'sample.pdf'
                }
              }
            },
            base64: document_base64
          }
        }.with_indifferent_access,
        outgoing_echo: true
      ).perform

      outgoing_message = conversation.messages.find_by(source_id: 'OUTGOING_DOCUMENT_1')
      expect(outgoing_message).to be_present
      expect(outgoing_message.message_type).to eq('outgoing')
      expect(outgoing_message.content).to eq('Contract draft')
      expect(outgoing_message.content_attributes['external_echo']).to eq(true)
      expect(outgoing_message.attachments.size).to eq(1)
      expect(outgoing_message.attachments.first.file_type).to eq('file')
      expect(outgoing_message.attachments.first.file.attached?).to be(true)
    end

    it 'creates live conversations for lid-only contacts so they remain replyable before phone resolution' do
      described_class.new(
        inbox: inbox,
        params: {
          key: {
            id: 'LID_ONLY_MESSAGE_1',
            remoteJid: '143907392331785@lid',
            remoteLid: '143907392331785@lid'
          },
          pushName: 'LID User',
          message: {
            conversation: 'Hello from a provisional LID'
          }
        }.with_indifferent_access
      ).perform

      lid_contact_inbox = inbox.contact_inboxes.find_by(source_id: '143907392331785@lid')
      lid_message = inbox.messages.find_by(source_id: 'LID_ONLY_MESSAGE_1')

      expect(lid_contact_inbox).to be_present
      expect(lid_contact_inbox.contact.phone_number).to be_nil
      expect(lid_message).to be_present
      expect(lid_message.conversation.contact_inbox_id).to eq(lid_contact_inbox.id)
    end

    it 'reuses the same conversation when a provisional lid contact later resolves to a canonical phone jid' do
      described_class.new(
        inbox: inbox,
        params: {
          key: {
            id: 'LID_ALIAS_MESSAGE_1',
            remoteJid: '143907392331785@lid',
            remoteLid: '143907392331785@lid'
          },
          pushName: 'Alias Contact',
          message: {
            conversation: 'First via LID'
          }
        }.with_indifferent_access
      ).perform

      first_message = inbox.messages.find_by(source_id: 'LID_ALIAS_MESSAGE_1')

      described_class.new(
        inbox: inbox,
        params: {
          key: {
            id: 'LID_ALIAS_MESSAGE_2',
            remoteJid: '15551234567@s.whatsapp.net',
            remoteLid: '143907392331785@lid'
          },
          pushName: 'Alias Contact',
          message: {
            conversation: 'Then via PN'
          }
        }.with_indifferent_access
      ).perform

      second_message = inbox.messages.find_by(source_id: 'LID_ALIAS_MESSAGE_2')

      expect(first_message).to be_present
      expect(second_message).to be_present
      expect(second_message.conversation_id).to eq(first_message.conversation_id)
      expect(second_message.conversation.contact.reload.phone_number).to eq('+15551234567')
    end
  end

  # WhatsApp Web inherits the Cloud routing (a closed notification conversation is reopened by a reply) and then keeps the
  # conversation of the contact with the latest activity, so the notification conversation has to win only when it is that one.
  describe 'a reply when the inbox keeps no single conversation per contact and every conversation is closed' do
    let(:channel) { create(:channel_whatsapp_web) }
    let(:inbox) { channel.inbox }
    let(:contact) { create(:contact, account: inbox.account, phone_number: '+15551234567') }
    let(:contact_inbox) { create(:contact_inbox, contact: contact, inbox: inbox, source_id: '15551234567') }
    let(:reply_payload) do
      {
        key: { id: 'REPLY_TO_NOTIFICATION', remoteJid: '15551234567@s.whatsapp.net' },
        pushName: 'Reply Author',
        message: { conversation: 'I will come' }
      }.with_indifferent_access
    end

    before { inbox.update!(lock_to_single_conversation: false) }

    def create_closed_conversation(last_activity_at:, additional_attributes: {})
      create(
        :conversation,
        account: inbox.account,
        inbox: inbox,
        contact: contact,
        contact_inbox: contact_inbox,
        status: :resolved,
        additional_attributes: additional_attributes
      ).tap { |conversation| conversation.update_columns(last_activity_at: last_activity_at) } # rubocop:disable Rails/SkipsModelValidations
    end

    it 'reopens the notification conversation when it has the latest activity', :aggregate_failures do
      create_closed_conversation(last_activity_at: 3.hours.ago)
      carrier = create_closed_conversation(last_activity_at: 1.hour.ago, additional_attributes: { 'outbound_automated' => true })

      expect { described_class.new(inbox: inbox, params: reply_payload).perform }.not_to(change(inbox.conversations, :count))

      reply_message = inbox.messages.find_by!(source_id: 'REPLY_TO_NOTIFICATION')
      expect(reply_message.conversation_id).to eq(carrier.id)
      expect(carrier.reload).to be_open
    end

    it 'replies into a conversation of a person that has more recent activity than the notification conversation', :aggregate_failures do
      carrier = create_closed_conversation(last_activity_at: 3.hours.ago, additional_attributes: { 'outbound_automated' => true })
      person_conversation = create_closed_conversation(last_activity_at: 1.hour.ago)

      expect { described_class.new(inbox: inbox, params: reply_payload).perform }.not_to(change(inbox.conversations, :count))

      reply_message = inbox.messages.find_by!(source_id: 'REPLY_TO_NOTIFICATION')
      expect(reply_message.conversation_id).to eq(person_conversation.id)
      expect(person_conversation.reload).to be_open
      expect(carrier.reload).to be_resolved
    end
  end

  describe 'provider messageTimestamp preservation' do
    let(:channel) { create(:channel_whatsapp_web, conversation_pending: false) }
    let(:inbox) { channel.inbox }

    it 'persists real message created_at, external_created_at, and new conversation timestamps from messageTimestamp' do
      provider_epoch = 3.minutes.ago.to_i

      described_class.new(
        inbox: inbox,
        params: {
          key: { id: 'ECHO_TS_1', remoteJid: '15558887777@s.whatsapp.net', fromMe: true },
          messageTimestamp: { low: provider_epoch, high: 0 },
          message: { conversation: 'Phone echo with timestamp' }
        }.with_indifferent_access,
        outgoing_echo: true
      ).perform

      message = inbox.messages.find_by!(source_id: 'ECHO_TS_1')
      created_conv = message.conversation.reload
      expect(message.created_at.to_i).to eq(provider_epoch)
      expect(message.content_attributes['external_created_at']).to eq(Time.zone.at(provider_epoch).iso8601)
      expect(created_conv.created_at.to_i).to eq(provider_epoch)
      expect(created_conv.last_activity_at.to_i).to eq(provider_epoch)
    end

    it 'falls back safely to Time.current without crashing when messageTimestamp is missing, invalid, or far-future' do
      freeze_time do
        [
          ['TS_MISSING', nil],
          ['TS_INVALID', 'not-a-timestamp'],
          ['TS_FUTURE', 5.days.from_now.to_i]
        ].each_with_index do |(msg_id, raw_ts), idx|
          payload = {
            key: { id: msg_id, remoteJid: "1555000111#{idx}@s.whatsapp.net" },
            message: { conversation: "Fallback #{msg_id}" }
          }
          payload[:messageTimestamp] = raw_ts unless raw_ts.nil?

          described_class.new(inbox: inbox, params: payload.with_indifferent_access).perform

          persisted = inbox.messages.find_by!(source_id: msg_id)
          expect(persisted.created_at).to be_within(1.second).of(Time.current)
          expect(persisted.content_attributes).not_to have_key('external_created_at')
        end
      end
    end

    it 'R3 P2-5: extracts nested messageTimestamp in both IncomingMessageService and IncomingMessageBaseService when top-level is {}' do
      nested_epoch = 90.seconds.ago.to_i
      mixed_params = {
        key: { id: 'ECHO_MIXED_TS', remoteJid: '15558889999@s.whatsapp.net', fromMe: true },
        messageTimestamp: {},
        message: { messageTimestamp: nested_epoch, conversation: 'Mixed payload echo' }
      }.with_indifferent_access

      service = described_class.new(inbox: inbox, params: mixed_params, outgoing_echo: true)
      base_service = Whatsapp::IncomingMessageBaseService.new(inbox: inbox, params: mixed_params, outgoing_echo: true)
      expect(service.send(:raw_message_timestamp)).to eq(nested_epoch.to_s)
      expect(base_service.send(:provider_message_time, mixed_params).to_i).to eq(nested_epoch)

      service.perform

      persisted = inbox.messages.find_by!(source_id: 'ECHO_MIXED_TS')
      expect(persisted.created_at.to_i).to eq(nested_epoch)
      expect(persisted.content_attributes['external_created_at']).to eq(Time.zone.at(nested_epoch).iso8601)
    end
  end

  describe 'R4 P2-2 concurrent history import vs live media delivery' do
    let(:channel) { create(:channel_whatsapp_web, conversation_pending: false) }
    let(:inbox) { channel.inbox }

    def build_png_payload(source_id)
      {
        key: { id: source_id, remoteJid: '15557776666@s.whatsapp.net', fromMe: false },
        messageTimestamp: 1.minute.ago.to_i,
        message: { imageMessage: { caption: 'Imported once', mimetype: 'image/png', url: 'https://cdn.example.com/photo.png' } }
      }.with_indifferent_access
    end

    def stub_single_media_provider(counter)
      provider = instance_double(WhatsappWeb::Providers::EvolutionService, prefer_provider_media_for_history?: true)
      allow(provider).to receive(:fetch_message_media) do
        counter[:calls] += 1
        { base64: Base64.strict_encode64('png-image-bytes'), fileName: 'photo.png', mimetype: 'image/png' }
      end
      allow(provider).to receive(:fetch_message_by_source_id).and_return(nil)
      allow(channel).to receive(:provider_service).and_return(provider)
    end

    it 'downloads media only once when HistoryImportService persists the message right after live absence check' do
      payload = build_png_payload('R4_P2_2_AFTER_ABSENCE')
      counter = { calls: 0 }
      stub_single_media_provider(counter)

      live = described_class.new(inbox: inbox, params: payload, outgoing_echo: false)
      interleaved = false
      allow(live).to receive(:find_message_by_source_id).and_wrap_original do |orig, *args|
        res = orig.call(*args)
        unless interleaved
          interleaved = true
          WhatsappWeb::HistoryImportService.new(channel: channel, records: [payload]).perform
        end
        res
      end

      live.perform

      persisted = inbox.messages.where(source_id: 'R4_P2_2_AFTER_ABSENCE')
      expect(counter[:calls]).to eq(1)
      expect(persisted.count).to eq(1)
      expect(persisted.first.attachments.count).to eq(1)
    end

    it 'downloads media only once when HistoryImportService persists the message right before live download_attachment_file' do
      payload = build_png_payload('R4_P2_2_BEFORE_DOWNLOAD')
      counter = { calls: 0 }
      stub_single_media_provider(counter)

      live = described_class.new(inbox: inbox, params: payload, outgoing_echo: false)
      allow(live).to receive(:download_attachment_file).and_wrap_original do |orig, *args|
        WhatsappWeb::HistoryImportService.new(channel: channel, records: [payload]).perform
        orig.call(*args)
      end

      live.perform

      persisted = inbox.messages.where(source_id: 'R4_P2_2_BEFORE_DOWNLOAD')
      expect(counter[:calls]).to eq(1)
      expect(persisted.count).to eq(1)
      expect(persisted.first.attachments.count).to eq(1)
    end
  end
end

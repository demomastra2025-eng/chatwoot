require 'rails_helper'

RSpec.describe WhatsappWeb::HistoryImportService do
  around do |example|
    with_modified_env(
      'EVOLUTION_API_URL' => 'https://evolution.example.com',
      'EVOLUTION_API_KEY' => 'test-api-key',
      'FRONTEND_URL' => 'https://app.example.com'
    ) do
      example.run
    end
  end

  let(:channel) { create(:channel_whatsapp_web) }

  it 'imports history messages without enqueuing outbound replies or runtime fanout jobs' do
    result = nil
    channel
    clear_enqueued_jobs
    allow_any_instance_of(Inbox).to receive(:enable_auto_assignment?).and_return(true)
    allow_any_instance_of(Inbox).to receive(:auto_assignment_v2_enabled?).and_return(true)

    expect do
      result = described_class.new(
        channel: channel,
        records: [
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
      ).perform
    end.not_to have_enqueued_job(SendReplyJob)

    expect(enqueued_jobs.map { |job| job[:job] }).not_to include(EventDispatcherJob)
    expect(enqueued_jobs.map { |job| job[:job] }).not_to include(AutoAssignment::AssignmentJob)

    message = channel.inbox.messages.find_by(source_id: 'history-msg-1')

    expect(result).to eq(messages_imported: 1, contacts_touched: 1)
    expect(message).to be_present
    expect(message.content).to eq('Imported from history')
    expect(message.message_type).to eq('incoming')
    expect(message.content_attributes['imported_history']).to eq(true)
  end

  it 'imports the original history record and skips both plaintext and raw encrypted edit records' do
    key = { id: 'history-original', remoteJid: '15551234567@s.whatsapp.net', fromMe: true }
    time = 1.hour.ago.to_i
    original = { key: key, messageTimestamp: time, message: { conversation: 'Stored original' } }
    plaintext = {
      key: key.merge(id: 'plain-history-edit'), messageTimestamp: time + 1,
      message: { protocolMessage: { type: 14, key: key, editedMessage: { conversation: 'Legacy edit control' } } }
    }
    encrypted = {
      key: key.merge(id: 'encrypted-history-edit'), messageTimestamp: time + 2, messageType: 'secretEncryptedMessage',
      message: { secretEncryptedMessage: { secretEncType: 2, targetMessageKey: key, encPayload: 'synthetic' } }
    }

    result = described_class.new(channel: channel, records: [encrypted, plaintext, original]).perform

    expect(result).to eq(messages_imported: 1, contacts_touched: 1)
    expect(channel.inbox.messages.pluck(:source_id, :content)).to eq([['history-original', 'Stored original']])
  end

  it 'keeps imports idempotent when the same provider message appears multiple times' do
    result = described_class.new(
      channel: channel,
      records: [
        {
          key: {
            id: 'history-msg-duplicate',
            remoteJid: '15551234567@s.whatsapp.net',
            fromMe: false
          },
          pushName: 'Alice',
          messageTimestamp: 1.hour.ago.to_i,
          message: {
            conversation: 'Imported from history'
          }
        },
        {
          key: {
            id: 'history-msg-duplicate',
            remoteJid: '15551234567@s.whatsapp.net',
            fromMe: false
          },
          pushName: 'Alice',
          messageTimestamp: 59.minutes.ago.to_i,
          message: {
            conversation: 'Imported from history again'
          }
        }
      ]
    ).perform

    expect(result).to eq(messages_imported: 1, contacts_touched: 1)
    expect(channel.inbox.messages.where(source_id: 'history-msg-duplicate').count).to eq(1)
  end

  it 'imports old records despite a retired lookback limit' do
    channel.update!(history_lookback_days: 7)

    result = described_class.new(
      channel: channel,
      records: [
        {
          key: {
            id: 'history-msg-old',
            remoteJid: '15551234567@s.whatsapp.net',
            fromMe: false
          },
          pushName: 'Alice',
          messageTimestamp: 14.days.ago.to_i,
          message: {
            conversation: 'Too old'
          }
        }
      ]
    ).perform

    expect(result).to eq(messages_imported: 1, contacts_touched: 1)
    expect(channel.inbox.messages.find_by(source_id: 'history-msg-old')).to be_present
  end

  it 'imports old records when lookback days are disabled' do
    channel.update!(history_lookback_days: 0)

    result = described_class.new(
      channel: channel,
      records: [
        {
          key: {
            id: 'history-msg-unlimited',
            remoteJid: '15551234567@s.whatsapp.net',
            fromMe: false
          },
          pushName: 'Alice',
          messageTimestamp: 14.days.ago.to_i,
          message: {
            conversation: 'Still importable'
          }
        }
      ]
    ).perform

    expect(result).to eq(messages_imported: 1, contacts_touched: 1)
    expect(channel.inbox.messages.find_by(source_id: 'history-msg-unlimited')).to be_present
  end

  it 'keeps imported incoming and device-sent outgoing history in the same conversation with provider timestamps' do
    incoming_timestamp = 2.hours.ago.change(usec: 0)
    outgoing_timestamp = 90.minutes.ago.change(usec: 0)

    described_class.new(
      channel: channel,
      records: [
        {
          key: {
            id: 'history-msg-incoming-device-check',
            remoteJid: '15551234567@s.whatsapp.net',
            fromMe: false
          },
          pushName: 'Alice',
          messageTimestamp: incoming_timestamp.to_i,
          message: {
            conversation: 'Incoming from history'
          }
        },
        {
          key: {
            id: 'history-msg-outgoing-device-check',
            remoteJid: '15551234567@s.whatsapp.net',
            fromMe: true
          },
          pushName: 'Alice',
          messageTimestamp: outgoing_timestamp.to_i,
          message: {
            extendedTextMessage: {
              text: 'Outgoing from device history'
            }
          }
        }
      ]
    ).perform

    expect(channel.inbox.conversations.count).to eq(1)

    conversation = channel.inbox.conversations.last
    messages = conversation.messages.reorder(created_at: :asc)

    expect(conversation.contact_inbox.source_id).to eq('15551234567')
    expect(messages.map(&:message_type)).to eq(%w[incoming outgoing])
    expect(messages.map(&:content)).to eq(
      ['Incoming from history', 'Outgoing from device history']
    )
    expect(messages.first.created_at.to_i).to eq(incoming_timestamp.to_i)
    expect(messages.last.created_at.to_i).to eq(outgoing_timestamp.to_i)
    expect(messages.last.sender).to be_nil
    expect(messages.last.content_attributes['external_echo']).to eq(true)
    expect(messages.last.content_attributes['imported_history']).to eq(true)
  end

  it 'does not treat outgoing history pushName as the contact display name' do
    described_class.new(
      channel: channel,
      records: [
        {
          key: {
            id: 'history-msg-outgoing-low-trust',
            remoteJid: '15551234567@s.whatsapp.net',
            fromMe: true
          },
          pushName: 'Akhan',
          messageTimestamp: 90.minutes.ago.to_i,
          message: {
            extendedTextMessage: {
              text: 'Outgoing from device history'
            }
          }
        }
      ]
    ).perform

    conversation = channel.inbox.conversations.last

    expect(conversation).to be_present
    expect(conversation.contact.reload.name).to eq('+15551234567')
    expect(conversation.contact.additional_attributes['last_provider_display_name']).to be_nil
  end

  it 'skips records from ignored jids' do
    channel.update!(ignore_jids: ['15559876543@s.whatsapp.net'])

    result = described_class.new(
      channel: channel,
      records: [
        {
          key: {
            id: 'history-msg-ignored',
            remoteJid: '15559876543@s.whatsapp.net',
            fromMe: false
          },
          pushName: 'Ignored',
          messageTimestamp: 1.hour.ago.to_i,
          message: {
            conversation: 'Should be skipped'
          }
        }
      ]
    ).perform

    expect(result).to eq(messages_imported: 0, contacts_touched: 0)
    expect(channel.inbox.messages.find_by(source_id: 'history-msg-ignored')).to be_nil
  end

  it 'skips placeholder records without renderable payload' do
    result = described_class.new(
      channel: channel,
      records: [
        {
          key: {
            id: 'history-msg-placeholder',
            remoteJid: '15551234567@s.whatsapp.net',
            fromMe: false
          },
          pushName: 'Alice',
          messageTimestamp: 1.hour.ago.to_i,
          message: {
            placeholderMessage: {
              type: 0
            }
          }
        }
      ]
    ).perform

    expect(result).to eq(messages_imported: 0, contacts_touched: 0)
    expect(channel.inbox.messages.find_by(source_id: 'history-msg-placeholder')).to be_nil
  end

  it 'imports template history messages using hydrated template content' do
    result = described_class.new(
      channel: channel,
      records: [
        {
          key: {
            id: 'history-msg-template',
            remoteJid: '15551234567@s.whatsapp.net',
            fromMe: false
          },
          pushName: 'Alice',
          messageTimestamp: 1.hour.ago.to_i,
          message: {
            templateMessage: {
              hydratedFourRowTemplate: {
                hydratedTitleText: 'Template title',
                hydratedContentText: 'Template body'
              }
            }
          }
        }
      ]
    ).perform

    imported_message = channel.inbox.messages.find_by(source_id: 'history-msg-template')

    expect(result).to eq(messages_imported: 1, contacts_touched: 1)
    expect(imported_message).to be_present
    expect(imported_message.content).to eq("*Template title*\nTemplate body")
  end

  it 'imports buttons history messages using content text' do
    result = described_class.new(
      channel: channel,
      records: [
        {
          key: {
            id: 'history-msg-buttons',
            remoteJid: '15551234567@s.whatsapp.net',
            fromMe: false
          },
          pushName: 'Alice',
          messageTimestamp: 1.hour.ago.to_i,
          message: {
            buttonsMessage: {
              contentText: 'Please choose an option'
            }
          }
        }
      ]
    ).perform

    imported_message = channel.inbox.messages.find_by(source_id: 'history-msg-buttons')

    expect(result).to eq(messages_imported: 1, contacts_touched: 1)
    expect(imported_message).to be_present
    expect(imported_message.content).to eq('Please choose an option')
  end

  it 'imports button reply history messages and keeps the replied stanza id' do
    result = described_class.new(
      channel: channel,
      records: [
        {
          key: {
            id: 'history-msg-buttons-response',
            remoteJid: '15551234567@s.whatsapp.net',
            fromMe: false
          },
          pushName: 'Alice',
          messageTimestamp: 1.hour.ago.to_i,
          message: {
            buttonsResponseMessage: {
              selectedButtonId: 'btn-1',
              selectedDisplayText: 'Choice 1',
              contextInfo: {
                stanzaId: 'quoted-history-msg'
              }
            }
          }
        }
      ]
    ).perform

    imported_message = channel.inbox.messages.find_by(source_id: 'history-msg-buttons-response')

    expect(result).to eq(messages_imported: 1, contacts_touched: 1)
    expect(imported_message).to be_present
    expect(imported_message.content).to eq('Choice 1')
    expect(imported_message.content_attributes['in_reply_to_external_id']).to eq('quoted-history-msg')
  end

  it 'persists a media-only stub when attachment download fails' do
    allow(Down).to receive(:download).and_raise(StandardError, 'expired media URL')
    provider_service = instance_double(
      WhatsappWeb::Providers::EvolutionService,
      prefer_provider_media_for_history?: true,
      fetch_message_media: nil
    )
    allow(provider_service).to receive(:fetch_message_media).and_raise(StandardError, 'provider media unavailable')
    allow(provider_service).to receive(:fetch_message_by_source_id).and_return(nil)
    allow(channel).to receive(:provider_service).and_return(provider_service)

    result = described_class.new(
      channel: channel,
      records: [
        {
          key: {
            id: 'history-msg-audio',
            remoteJid: '15551234567@s.whatsapp.net',
            fromMe: false
          },
          pushName: 'Alice',
          messageTimestamp: 1.hour.ago.to_i,
          message: {
            audioMessage: {
              url: 'https://example.com/audio.ogg',
              mimetype: 'audio/ogg'
            }
          }
        }
      ]
    ).perform

    imported_message = channel.inbox.messages.find_by(source_id: 'history-msg-audio')

    expect(result).to eq(messages_imported: 1, contacts_touched: 1)
    expect(imported_message).to be_present
    expect(imported_message.content).to eq('[Attachment]')
    expect(imported_message.attachments).to be_empty
    expect(imported_message.content_attributes['history_attachment']).to include(
      'unavailable' => true,
      'kind' => 'audio',
      'mimetype' => 'audio/ogg',
      'media_url' => 'https://example.com/audio.ogg'
    )
  end

  it 'prefers provider media fetch before direct media URL downloads' do
    expect(Down).not_to receive(:download)
    provider_service = instance_double(
      WhatsappWeb::Providers::EvolutionService,
      prefer_provider_media_for_history?: true
    )
    allow(provider_service).to receive(:fetch_message_media).and_return(
      {
        base64: Base64.strict_encode64('image-bytes'),
        fileName: 'provider-image.png',
        mimetype: 'image/png'
      }
    )
    allow(channel).to receive(:provider_service).and_return(provider_service)

    result = described_class.new(
      channel: channel,
      records: [
        {
          key: {
            id: 'history-msg-image-provider-fallback',
            remoteJid: '15551234567@s.whatsapp.net',
            fromMe: false
          },
          pushName: 'Alice',
          messageTimestamp: 1.hour.ago.to_i,
          message: {
            imageMessage: {
              url: 'https://example.com/image.png',
              mimetype: 'image/png',
              fileName: 'image.png'
            }
          }
        }
      ]
    ).perform

    imported_message = channel.inbox.messages.find_by(source_id: 'history-msg-image-provider-fallback')

    expect(result).to eq(messages_imported: 1, contacts_touched: 1)
    expect(imported_message).to be_present
    expect(imported_message.attachments.count).to eq(1)
    expect(imported_message.attachments.first.file_type).to eq('image')
    expect(imported_message.attachments.first.file.attached?).to be(true)
    expect(imported_message.content_attributes['history_attachment']).to be_nil
  end

  it 'imports documentWithCaption history messages as document attachments' do
    expect(Down).not_to receive(:download)
    provider_service = instance_double(
      WhatsappWeb::Providers::EvolutionService,
      prefer_provider_media_for_history?: true
    )
    expect(provider_service).to receive(:fetch_message_media).with(
      record: hash_including(key: hash_including(id: 'history-msg-document-caption-provider'))
    ).and_return(
      {
        base64: Base64.strict_encode64('pdf-bytes'),
        fileName: 'contract.pdf',
        mimetype: 'application/pdf'
      }
    )
    allow(channel).to receive(:provider_service).and_return(provider_service)

    result = described_class.new(
      channel: channel,
      records: [
        {
          key: {
            id: 'history-msg-document-caption-provider',
            remoteJid: '15551234567@s.whatsapp.net',
            fromMe: true
          },
          pushName: 'Alice',
          messageTimestamp: 1.hour.ago.to_i,
          message: {
            documentWithCaptionMessage: {
              message: {
                documentMessage: {
                  caption: 'Signed contract',
                  mimetype: 'application/pdf',
                  fileName: 'original-contract.pdf'
                }
              }
            }
          }
        }
      ]
    ).perform

    imported_message = channel.inbox.messages.find_by(source_id: 'history-msg-document-caption-provider')

    expect(result).to eq(messages_imported: 1, contacts_touched: 1)
    expect(imported_message).to be_present
    expect(imported_message.content).to eq('Signed contract')
    expect(imported_message.attachments.count).to eq(1)
    expect(imported_message.attachments.first.file_type).to eq('file')
    expect(imported_message.attachments.first.file.attached?).to be(true)
    expect(imported_message.content_attributes['history_attachment']).to be_nil
  end

  it 'keeps a placeholder when the provider reports historical media as unavailable' do
    expect(Down).not_to receive(:download)
    provider_service = instance_double(
      WhatsappWeb::Providers::EvolutionService,
      prefer_provider_media_for_history?: true
    )
    allow(provider_service).to receive(:fetch_message_media).and_return(
      {
        unavailable: true,
        reason: 'media_unavailable',
        statusCode: 410
      }
    )
    allow(provider_service).to receive(:fetch_message_by_source_id).and_return(nil)
    allow(channel).to receive(:provider_service).and_return(provider_service)

    result = described_class.new(
      channel: channel,
      records: [
        {
          key: {
            id: 'history-msg-image-unavailable',
            remoteJid: '15551234567@s.whatsapp.net',
            fromMe: false
          },
          pushName: 'Alice',
          messageTimestamp: 1.hour.ago.to_i,
          message: {
            imageMessage: {
              url: 'https://example.com/missing-image.png',
              mimetype: 'image/png',
              fileName: 'missing-image.png'
            }
          }
        }
      ]
    ).perform

    imported_message = channel.inbox.messages.find_by(source_id: 'history-msg-image-unavailable')

    expect(result).to eq(messages_imported: 1, contacts_touched: 1)
    expect(imported_message).to be_present
    expect(imported_message.content).to eq('[Attachment]')
    expect(imported_message.attachments).to be_empty
    expect(imported_message.content_attributes['history_attachment']).to include(
      'unavailable' => true,
      'kind' => 'image',
      'mimetype' => 'image/png',
      'media_url' => 'https://example.com/missing-image.png'
    )
  end

  it 'reuses the existing conversation when one appears while the contact inbox lock is held' do
    contact = create(:contact, account: channel.account)
    contact_inbox = create(:contact_inbox, contact: contact, inbox: channel.inbox, source_id: '15551234567')
    service = described_class.new(channel: channel, records: [])
    message_time = 1.hour.ago.change(usec: 0)
    existing_conversation = nil

    allow(contact_inbox).to receive(:with_lock).and_wrap_original do |method, &block|
      existing_conversation ||= create(
        :conversation,
        account: channel.account,
        inbox: channel.inbox,
        contact: contact,
        contact_inbox: contact_inbox
      )
      method.call(&block)
    end

    conversation = service.send(:find_or_create_conversation, contact_inbox, message_time)

    expect(conversation.id).to eq(existing_conversation.id)
    expect(contact_inbox.conversations.count).to eq(1)
  end

  it 'imports associated child media messages as attachments' do
    video_file = Tempfile.new(['whatsapp-web-history', '.mp4'])
    video_file.binmode
    video_file.write('fake-video')
    video_file.rewind
    allow(Down).to receive(:download).and_return(video_file)
    provider_service = instance_double(
      WhatsappWeb::Providers::EvolutionService,
      prefer_provider_media_for_history?: false
    )
    allow(channel).to receive(:provider_service).and_return(provider_service)

    result = described_class.new(
      channel: channel,
      records: [
        {
          key: {
            id: 'history-msg-associated-video',
            remoteJid: '15551234567@s.whatsapp.net',
            fromMe: false
          },
          pushName: 'Alice',
          messageTimestamp: 1.hour.ago.to_i,
          message: {
            associatedChildMessage: {
              message: {
                videoMessage: {
                  url: 'https://example.com/video.mp4',
                  mimetype: 'video/mp4',
                  fileName: 'clip.mp4'
                }
              }
            }
          }
        }
      ]
    ).perform

    imported_message = channel.inbox.messages.find_by(source_id: 'history-msg-associated-video')

    expect(result).to eq(messages_imported: 1, contacts_touched: 1)
    expect(imported_message).to be_present
    expect(imported_message.attachments.count).to eq(1)
    expect(imported_message.attachments.first.file_type).to eq('video')
  ensure
    video_file&.close!
  end

  it 'imports lid-only direct history so the conversation remains replyable before phone resolution' do
    result = described_class.new(
      channel: channel,
      records: [
        {
          key: {
            id: 'history-msg-lid-only',
            remoteJid: '143907392331785@lid',
            remoteLid: '143907392331785@lid',
            fromMe: false
          },
          pushName: 'LID User',
          messageTimestamp: 1.hour.ago.to_i,
          message: {
            conversation: 'Imported from a provisional LID identity'
          }
        }
      ]
    ).perform

    imported_message = channel.inbox.messages.find_by(source_id: 'history-msg-lid-only')

    expect(result).to eq(messages_imported: 1, contacts_touched: 1)
    expect(imported_message).to be_present
    expect(imported_message.conversation.contact_inbox.source_id).to eq('143907392331785@lid')
    expect(imported_message.conversation.contact.phone_number).to be_nil
  end

  it 'reuses the same conversation when history first arrives as LID and later as canonical phone jid' do
    described_class.new(
      channel: channel,
      records: [
        {
          key: {
            id: 'history-msg-lid-first',
            remoteJid: '143907392331785@lid',
            remoteLid: '143907392331785@lid',
            fromMe: false
          },
          pushName: 'Alice',
          messageTimestamp: 2.hours.ago.to_i,
          message: {
            conversation: 'First via LID'
          }
        },
        {
          key: {
            id: 'history-msg-pn-second',
            remoteJid: '15551234567@s.whatsapp.net',
            remoteLid: '143907392331785@lid',
            fromMe: false
          },
          pushName: 'Alice',
          messageTimestamp: 1.hour.ago.to_i,
          message: {
            conversation: 'Later via PN'
          }
        }
      ]
    ).perform

    conversations = channel.inbox.conversations.order(:id).to_a
    latest_message = channel.inbox.messages.find_by(source_id: 'history-msg-pn-second')

    expect(conversations.size).to eq(1)
    expect(latest_message).to be_present
    expect(latest_message.conversation_id).to eq(conversations.first.id)
    expect(conversations.first.contact.reload.phone_number).to eq('+15551234567')
    expect(conversations.first.last_activity_at.to_i).to eq(latest_message.created_at.to_i)
  end

  it 'keeps the conversation ordered by the newest imported message when older history chunks arrive later' do
    described_class.new(
      channel: channel,
      records: [
        {
          key: {
            id: 'history-msg-newer-first',
            remoteJid: '15551234567@s.whatsapp.net',
            fromMe: false
          },
          pushName: 'Alice',
          messageTimestamp: 1.hour.ago.to_i,
          message: {
            conversation: 'Newer history chunk'
          }
        }
      ]
    ).perform

    conversation = channel.inbox.conversations.order(:id).last
    latest_activity_at = conversation.last_activity_at
    latest_contact_activity_at = conversation.contact.reload.last_activity_at

    described_class.new(
      channel: channel,
      records: [
        {
          key: {
            id: 'history-msg-older-later',
            remoteJid: '15551234567@s.whatsapp.net',
            fromMe: false
          },
          pushName: 'Alice',
          messageTimestamp: 2.days.ago.to_i,
          message: {
            conversation: 'Older history chunk that arrived later'
          }
        }
      ]
    ).perform

    expect(conversation.reload.last_activity_at.to_i).to eq(latest_activity_at.to_i)
    expect(conversation.contact.reload.last_activity_at.to_i).to eq(latest_contact_activity_at.to_i)
  end

  it 'decrypts encrypted WhatsApp CDN media natively during history import instead of saving .enc' do
    plaintext = '%PDF-1.7-history-decrypted'.b
    raw_key = Random.bytes(32)
    expanded = OpenSSL::KDF.hkdf(raw_key, salt: "\x00".b * 32, info: 'WhatsApp Document Keys', length: 112, hash: 'SHA256')
    cipher = OpenSSL::Cipher.new('AES-256-CBC').tap do |c|
      c.encrypt
      c.key = expanded.byteslice(16, 32)
      c.iv = expanded.byteslice(0, 16)
    end
    ciphertext = cipher.update(plaintext) + cipher.final
    mac = OpenSSL::HMAC.digest('SHA256', expanded.byteslice(48, 32), expanded.byteslice(0, 16) + ciphertext).byteslice(0, 10)
    enc_tf = Tempfile.new(['wa-hist', '.enc']).tap do |tf|
      tf.binmode
      tf.write(ciphertext + mac)
      tf.rewind
    end
    cdn_url = 'https://mmg.whatsapp.net/v/t62.7119-24/hist_doc.enc'

    provider_service = instance_double(
      WhatsappWeb::Providers::EvolutionService,
      prefer_provider_media_for_history?: true
    )
    allow(provider_service).to receive(:fetch_message_media).and_return(unavailable: true)
    allow(channel).to receive(:provider_service).and_return(provider_service)
    allow(Resolv).to receive(:getaddresses).with('mmg.whatsapp.net').and_return(['157.240.1.53'])
    expect(Down).to receive(:download)
      .with(cdn_url, hash_including(max_redirects: 0, open_timeout: 10, read_timeout: 30))
      .and_return(enc_tf)

    described_class.new(
      channel: channel,
      records: [
        {
          key: { id: 'history-msg-enc-pdf-1', remoteJid: '15551234567@s.whatsapp.net', fromMe: false },
          pushName: 'Alice',
          messageTimestamp: 1.hour.ago.to_i,
          message: {
            documentMessage: {
              url: cdn_url,
              mediaKey: Base64.strict_encode64(raw_key),
              mimetype: 'application/pdf',
              fileName: 'patient_referral.pdf.enc'
            }
          }
        }
      ]
    ).perform

    att = channel.inbox.messages.find_by!(source_id: 'history-msg-enc-pdf-1').attachments.first
    expect(att.extension).to eq('pdf')
    expect(att.file.filename.to_s).to eq('patient_referral.pdf')
    expect(att.file.content_type).to eq('application/pdf')
    expect(att.file.blob.open { |tf| File.binread(tf.path) }).to eq(plaintext)
  end

  it 'never downloads or saves raw ciphertext from non-mmg.whatsapp.net URLs when mediaKey or .enc filename is present' do
    expect(Down).not_to receive(:download)
    provider_service = instance_double(
      WhatsappWeb::Providers::EvolutionService,
      prefer_provider_media_for_history?: false,
      fetch_message_media: nil,
      fetch_message_by_source_id: nil
    )
    allow(channel).to receive(:provider_service).and_return(provider_service)

    described_class.new(
      channel: channel,
      records: [
        {
          key: { id: 'history-msg-non-mmg-key', remoteJid: '15551234567@s.whatsapp.net', fromMe: false },
          pushName: 'Alice',
          messageTimestamp: 2.hours.ago.to_i,
          message: {
            documentMessage: {
              url: 'https://mirror.example.com/opaque-ciphertext',
              mediaKey: Base64.strict_encode64(Random.bytes(32)),
              mimetype: 'application/pdf',
              fileName: 'secret.pdf'
            }
          }
        },
        {
          key: { id: 'history-msg-non-mmg-enc-name', remoteJid: '15551234567@s.whatsapp.net', fromMe: false },
          pushName: 'Alice',
          messageTimestamp: 1.hour.ago.to_i,
          message: {
            documentMessage: {
              url: 'https://mirror.example.com/opaque-file',
              mimetype: 'application/octet-stream',
              fileName: 'raw_payload.xlsx.enc'
            }
          }
        }
      ]
    ).perform

    first_msg = channel.inbox.messages.find_by!(source_id: 'history-msg-non-mmg-key')
    second_msg = channel.inbox.messages.find_by!(source_id: 'history-msg-non-mmg-enc-name')
    expect(first_msg.attachments).to be_empty
    expect(first_msg.content).to eq('[Attachment]')
    expect(second_msg.attachments).to be_empty
    expect(second_msg.content).to eq('[Attachment]')
  end

  it 'refetches @lid metadata during history import after fetch_message_media 404 and preserves real filename and MIME' do
    plaintext = "PK\x03\x04history-lid-quarterly-xlsx".b
    raw_key = Random.bytes(32)
    expanded = OpenSSL::KDF.hkdf(raw_key, salt: "\x00".b * 32, info: 'WhatsApp Document Keys', length: 112, hash: 'SHA256')
    cipher = OpenSSL::Cipher.new('AES-256-CBC')
    cipher.encrypt
    cipher.key = expanded.byteslice(16, 32)
    cipher.iv = expanded.byteslice(0, 16)
    ciphertext = cipher.update(plaintext) + cipher.final
    mac = OpenSSL::HMAC.digest('SHA256', expanded.byteslice(48, 32), expanded.byteslice(0, 16) + ciphertext).byteslice(0, 10)
    enc_tf = Tempfile.new(['wa-hist-lid', '.enc'])
    enc_tf.binmode
    enc_tf.write(ciphertext + mac)
    enc_tf.rewind
    xlsx_mime = 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'
    cdn_url = 'https://mmg.whatsapp.net/v/t62.7119-24/hist_lid_quarterly.enc'

    provider_service = instance_double(WhatsappWeb::Providers::EvolutionService, prefer_provider_media_for_history?: true)
    allow(provider_service).to receive(:fetch_message_media).and_return(unavailable: true, status: 404)
    expect(provider_service).to receive(:fetch_message_by_source_id).once.and_return(
      'key' => { 'id' => 'history-msg-lid-404-xlsx', 'remoteJid' => '2455667788@lid', 'fromMe' => false },
      'message' => {
        'documentMessage' => { 'url' => cdn_url, 'mediaKey' => Base64.strict_encode64(raw_key),
                               'fileName' => 'Quarterly_Report.xlsx', 'mimetype' => xlsx_mime }
      }
    )
    allow(channel).to receive(:provider_service).and_return(provider_service)
    allow(Resolv).to receive(:getaddresses).with('mmg.whatsapp.net').and_return(['157.240.1.53'])
    expect(Down).to receive(:download)
      .with(cdn_url, hash_including(max_redirects: 0, open_timeout: 10, read_timeout: 30))
      .and_return(enc_tf)

    described_class.new(
      channel: channel,
      records: [
        { key: { id: 'history-msg-lid-404-xlsx', remoteJid: '15551234567@s.whatsapp.net', fromMe: false },
          pushName: 'Alice', messageTimestamp: 1.hour.ago.to_i, message: { documentMessage: { caption: 'Q3 history report' } } }
      ]
    ).perform

    att = channel.inbox.messages.find_by!(source_id: 'history-msg-lid-404-xlsx').attachments.first
    expect(att.extension).to eq('xlsx')
    expect(att.file.filename.to_s).to eq('Quarterly_Report.xlsx')
    expect(att.file.content_type).to eq(xlsx_mime)
  end

  it 'unwraps ephemeralMessage containers and imports ptvMessage video notes during history sync' do
    provider_service = instance_double(
      WhatsappWeb::Providers::EvolutionService,
      prefer_provider_media_for_history?: false
    )
    allow(channel).to receive(:provider_service).and_return(provider_service)

    described_class.new(
      channel: channel,
      records: [
        {
          key: { id: 'history-ephemeral-img-1', remoteJid: '15551234567@s.whatsapp.net', fromMe: false },
          pushName: 'Alice',
          messageTimestamp: 2.hours.ago.to_i,
          message: {
            ephemeralMessage: {
              message: {
                imageMessage: {
                  caption: 'Ephemeral history photo',
                  mimetype: 'image/png',
                  fileName: 'eph.png',
                  base64: Base64.strict_encode64(File.binread(Rails.root.join('spec/assets/avatar.png')))
                }
              }
            }
          }
        },
        {
          key: { id: 'history-ptv-1', remoteJid: '15551234567@s.whatsapp.net', fromMe: false },
          pushName: 'Alice',
          messageTimestamp: 1.hour.ago.to_i,
          message: {
            ptvMessage: {
              caption: 'History video note',
              mimetype: 'video/mp4',
              base64: Base64.strict_encode64("\x00\x00\x00\x18ftypmp42history-ptv")
            }
          }
        }
      ]
    ).perform

    eph_att = channel.inbox.messages.find_by!(source_id: 'history-ephemeral-img-1').attachments.first
    ptv_att = channel.inbox.messages.find_by!(source_id: 'history-ptv-1').attachments.first
    expect(eph_att.file_type).to eq('image')
    expect(eph_att.extension).to eq('png')
    expect(ptv_att.file_type).to eq('video')
    expect(ptv_att.extension).to eq('mp4')
  end
end

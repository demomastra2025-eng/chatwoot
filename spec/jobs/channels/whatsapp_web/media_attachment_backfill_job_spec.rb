require 'rails_helper'

RSpec.describe Channels::WhatsappWeb::MediaAttachmentBackfillJob do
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
  let(:contact) { create(:contact, account: channel.account, phone_number: '+15551234567') }
  let(:contact_inbox) { create(:contact_inbox, contact: contact, inbox: channel.inbox, source_id: '15551234567') }
  let(:conversation) do
    create(:conversation, account: channel.account, inbox: channel.inbox, contact: contact, contact_inbox: contact_inbox)
  end
  let!(:message) do
    create(
      :message,
      account: channel.account,
      inbox: channel.inbox,
      conversation: conversation,
      message_type: :incoming,
      source_id: 'LIVE_MEDIA_BACKFILL_1',
      content: 'Photo pending media'
    )
  end

  before do
    allow(Resolv).to receive(:getaddresses).and_call_original
    allow(Resolv).to receive(:getaddresses).with('mmg.whatsapp.net').and_return(['157.240.1.53'])
  end

  def build_encrypted_media(plaintext, hkdf_info:)
    raw_key = Random.bytes(32)
    expanded = OpenSSL::KDF.hkdf(raw_key, salt: "\x00".b * 32, info: hkdf_info, length: 112, hash: 'SHA256')
    cipher = OpenSSL::Cipher.new('AES-256-CBC')
    cipher.encrypt
    cipher.key = expanded.byteslice(16, 32)
    cipher.iv = expanded.byteslice(0, 16)
    ciphertext = cipher.update(plaintext) + cipher.final
    mac = OpenSSL::HMAC.digest('SHA256', expanded.byteslice(48, 32), expanded.byteslice(0, 16) + ciphertext).byteslice(0, 10)
    { media_key: Base64.strict_encode64(raw_key), tempfile: encrypted_tempfile(ciphertext + mac) }
  end

  def encrypted_tempfile(bytes)
    Tempfile.new(['wa-backfill', '.enc']).tap do |file|
      file.binmode
      file.write(bytes)
      file.rewind
    end
  end

  it 'runs on the whatsappweb_history queue' do
    expect(described_class.queue_name).to eq('whatsappweb_history')
  end

  it 'retries when the backfill job runs before the message is committed' do
    expect do
      described_class.perform_now(
        channel.id,
        'NOT_COMMITTED_YET',
        {
          'key' => {
            'id' => 'NOT_COMMITTED_YET',
            'remoteJid' => '15551234567@s.whatsapp.net',
            'fromMe' => false
          },
          'message' => {
            'imageMessage' => {
              'caption' => 'Photo pending commit',
              'mimetype' => 'image/png',
              'fileName' => 'pending.png'
            }
          }
        },
        1
      )
    end.to have_enqueued_job(described_class).with(
      channel.id,
      'NOT_COMMITTED_YET',
      hash_including('key' => hash_including('id' => 'NOT_COMMITTED_YET')),
      2
    )
  end

  it 'attaches provider media to an existing live message without duplicating attachments' do
    provider_service = instance_double(WhatsappWeb::Providers::EvolutionService)
    expect(provider_service).to receive(:fetch_message_media).with(
      record: hash_including('key' => hash_including('id' => 'LIVE_MEDIA_BACKFILL_1'))
    ).and_return(
      {
        base64: Base64.strict_encode64('provider-image-bytes'),
        fileName: 'provider-image.png',
        mimetype: 'image/png'
      }
    )
    allow(WhatsappWeb::Providers::EvolutionService).to receive(:new).and_return(provider_service)

    described_class.perform_now(
      channel.id,
      'LIVE_MEDIA_BACKFILL_1',
      {
        'key' => {
          'id' => 'LIVE_MEDIA_BACKFILL_1',
          'remoteJid' => '15551234567@s.whatsapp.net',
          'fromMe' => false
        },
        'message' => {
          'imageMessage' => {
            'caption' => 'Photo pending media',
            'mimetype' => 'image/png',
            'fileName' => 'original-image.png'
          }
        }
      },
      1
    )

    expect(message.reload.attachments.count).to eq(1)
    expect(message.attachments.first.file_type).to eq('image')
    expect(message.attachments.first.file.attached?).to be(true)

    described_class.perform_now(channel.id, 'LIVE_MEDIA_BACKFILL_1', {}, 1)

    expect(message.reload.attachments.count).to eq(1)
  end

  it 'refetches the provider message when the queued payload is incomplete' do
    provider_record = {
      key: {
        id: 'LIVE_MEDIA_BACKFILL_1',
        remoteJid: '15551234567@s.whatsapp.net',
        fromMe: false
      },
      message: {
        documentWithCaptionMessage: {
          message: {
            documentMessage: {
              caption: 'Document pending media',
              mimetype: 'application/pdf',
              fileName: 'contract.pdf'
            }
          }
        }
      }
    }
    provider_service = instance_double(WhatsappWeb::Providers::EvolutionService)
    expect(provider_service).to receive(:fetch_message_by_source_id).with(
      source_id: 'LIVE_MEDIA_BACKFILL_1',
      remote_jid: '15551234567@s.whatsapp.net',
      from_me: false
    ).and_return(provider_record)
    expect(provider_service).to receive(:fetch_message_media).with(
      record: hash_including(key: hash_including(id: 'LIVE_MEDIA_BACKFILL_1'))
    ).and_return(
      {
        base64: Base64.strict_encode64('pdf-bytes'),
        fileName: 'contract.pdf',
        mimetype: 'application/pdf'
      }
    )
    allow(WhatsappWeb::Providers::EvolutionService).to receive(:new).and_return(provider_service)

    described_class.perform_now(
      channel.id,
      'LIVE_MEDIA_BACKFILL_1',
      {
        'key' => {
          'id' => 'LIVE_MEDIA_BACKFILL_1',
          'remoteJid' => '15551234567@s.whatsapp.net',
          'fromMe' => false
        }
      },
      1
    )

    expect(message.reload.attachments.count).to eq(1)
    expect(message.attachments.first.file_type).to eq('file')
  end

  it 'decrypts encrypted WhatsApp CDN media natively during backfill when provider media fetch fails' do
    plaintext = "OggS\x00\x02backfill-decrypted-voice".b
    fixture = build_encrypted_media(plaintext, hkdf_info: 'WhatsApp Audio Keys')
    cdn_url = 'https://mmg.whatsapp.net/v/t62.7117-24/voice.enc'

    provider_service = instance_double(WhatsappWeb::Providers::EvolutionService)
    allow(provider_service).to receive(:fetch_message_media).and_return(unavailable: true)
    allow(WhatsappWeb::Providers::EvolutionService).to receive(:new).and_return(provider_service)
    expect(Down).to receive(:download)
      .with(cdn_url, hash_including(max_redirects: 0, open_timeout: 10, read_timeout: 30))
      .and_return(fixture[:tempfile])

    described_class.perform_now(
      channel.id,
      'LIVE_MEDIA_BACKFILL_1',
      {
        'key' => { 'id' => 'LIVE_MEDIA_BACKFILL_1', 'remoteJid' => '15551234567@s.whatsapp.net', 'fromMe' => false },
        'message' => {
          'audioMessage' => {
            'url' => cdn_url,
            'mediaKey' => fixture[:media_key],
            'mimetype' => 'audio/ogg; codecs=opus'
          }
        }
      },
      1
    )

    att = message.reload.attachments.first
    expect(att).to be_present
    expect(att.file_type).to eq('audio')
    expect(att.extension).to eq('ogg')
    expect(att.file.content_type).to eq('audio/ogg')
    expect(att.file.blob.open { |tf| File.binread(tf.path) }).to eq(plaintext)
  end

  it 'refetches @lid metadata after getBase64FromMediaMessage 404 and preserves real filename and MIME' do
    plaintext = "PK\x03\x04quarterly-backfill-xlsx".b
    fixture = build_encrypted_media(plaintext, hkdf_info: 'WhatsApp Document Keys')
    xlsx_mime = 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'
    cdn_url = 'https://mmg.whatsapp.net/v/t62.7119-24/backfill_lid_404.enc'

    provider_service = instance_double(WhatsappWeb::Providers::EvolutionService)
    allow(provider_service).to receive(:fetch_message_media).and_return(unavailable: true, status: 404)
    expect(provider_service).to receive(:fetch_message_by_source_id).once.and_return(
      'key' => { 'id' => 'LIVE_MEDIA_BACKFILL_1', 'remoteJid' => '2455667788@lid', 'fromMe' => false },
      'message' => {
        'documentMessage' => {
          'url' => cdn_url,
          'mediaKey' => fixture[:media_key],
          'fileName' => 'Quarterly_Report.xlsx',
          'mimetype' => xlsx_mime
        }
      }
    )
    allow(WhatsappWeb::Providers::EvolutionService).to receive(:new).and_return(provider_service)
    expect(Down).to receive(:download)
      .with(cdn_url, hash_including(max_redirects: 0, open_timeout: 10, read_timeout: 30))
      .and_return(fixture[:tempfile])

    described_class.perform_now(
      channel.id,
      'LIVE_MEDIA_BACKFILL_1',
      {
        'key' => { 'id' => 'LIVE_MEDIA_BACKFILL_1', 'remoteJid' => '15551234567@s.whatsapp.net', 'fromMe' => false },
        'message' => { 'documentMessage' => { 'caption' => 'Quarterly doc' } }
      },
      1
    )

    att = message.reload.attachments.first
    expect(att.extension).to eq('xlsx')
    expect(att.file.filename.to_s).to eq('Quarterly_Report.xlsx')
    expect(att.file.content_type).to eq(xlsx_mime)
    expect(att.file.blob.open { |tf| File.binread(tf.path) }).to eq(plaintext)
  end

  it 'R4 P1-1a: performs zero media downloads or decryptions when revoke completes during provider metadata lookup' do
    fixture = build_encrypted_media('secret-bytes'.b, hkdf_info: 'WhatsApp Document Keys')
    cdn_url = 'https://mmg.whatsapp.net/v/t62.7119-24/revoked_during_lookup.enc'
    provider_service = instance_double(WhatsappWeb::Providers::EvolutionService)
    media_calls = 0
    allow(provider_service).to receive(:fetch_message_by_source_id) do
      2.times { WhatsappWeb::MessageSoftDeleteService.call(inbox: channel.inbox, source_id: 'LIVE_MEDIA_BACKFILL_1') }
      {
        key: { id: 'LIVE_MEDIA_BACKFILL_1', remoteJid: '15551234567@s.whatsapp.net', fromMe: false },
        message: { documentMessage: { url: cdn_url, mediaKey: fixture[:media_key], fileName: 'secret.pdf', mimetype: 'application/pdf' } }
      }
    end
    allow(provider_service).to receive(:fetch_message_media) { media_calls += 1 }
    allow(Down).to receive(:download) { media_calls += 1 }
    allow(WhatsappWeb::MediaDecryptor).to receive(:decrypt_remote_media) { media_calls += 1 }
    allow(WhatsappWeb::Providers::EvolutionService).to receive(:new).and_return(provider_service)

    expect do
      described_class.perform_now(
        channel.id, 'LIVE_MEDIA_BACKFILL_1',
        { 'key' => { 'id' => 'LIVE_MEDIA_BACKFILL_1', 'remoteJid' => '15551234567@s.whatsapp.net', 'fromMe' => false } }, 1
      )
    end.not_to have_enqueued_job(described_class)

    expect(media_calls).to eq(0)
    expect(message.reload.attachments).to be_empty
    expect(message.content_attributes['deleted']).to be(true)
  ensure
    fixture[:tempfile].close!
  end

  it 'R4 P1-1b: performs zero native decryptions when revoke completes while provider media fetch returns unavailable' do
    fixture = build_encrypted_media("OggS\x00\x02revoked-voice".b, hkdf_info: 'WhatsApp Audio Keys')
    cdn_url = 'https://mmg.whatsapp.net/v/t62.7117-24/revoked_voice.enc'
    provider_service = instance_double(WhatsappWeb::Providers::EvolutionService)
    decrypt_calls = 0
    allow(provider_service).to receive(:fetch_message_media) do
      WhatsappWeb::MessageSoftDeleteService.call(inbox: channel.inbox, source_id: 'LIVE_MEDIA_BACKFILL_1')
      { unavailable: true }
    end
    allow(Down).to receive(:download) { decrypt_calls += 1 }
    allow(WhatsappWeb::MediaDecryptor).to receive(:decrypt_remote_media) { decrypt_calls += 1 }
    allow(WhatsappWeb::Providers::EvolutionService).to receive(:new).and_return(provider_service)

    described_class.perform_now(
      channel.id, 'LIVE_MEDIA_BACKFILL_1',
      {
        'key' => { 'id' => 'LIVE_MEDIA_BACKFILL_1', 'remoteJid' => '15551234567@s.whatsapp.net', 'fromMe' => false },
        'message' => { 'audioMessage' => { 'url' => cdn_url, 'mediaKey' => fixture[:media_key], 'mimetype' => 'audio/ogg' } }
      },
      1
    )

    expect(decrypt_calls).to eq(0)
    expect(message.reload.attachments).to be_empty
  ensure
    fixture[:tempfile].close!
  end

  it 'R5 P2-2a: enqueues zero retries and makes zero provider calls when a revoke tombstone exists without a Message row' do
    missing_source_id = 'REVOKED_BEFORE_MESSAGE_ROW_1'
    WhatsappWeb::MessageSoftDeleteService.call(inbox: channel.inbox, source_id: missing_source_id)
    expect(Message.find_by(inbox_id: channel.inbox.id, source_id: missing_source_id)).to be_nil
    expect(WhatsappWeb::PendingMessageRevokeCache.revoked?(inbox_id: channel.inbox.id, source_id: missing_source_id)).to be(true)

    provider_calls = 0
    provider_service = instance_double(WhatsappWeb::Providers::EvolutionService)
    allow(provider_service).to receive(:fetch_message_by_source_id) { provider_calls += 1 }
    allow(provider_service).to receive(:fetch_message_media) { provider_calls += 1 }
    allow(Down).to receive(:download) { provider_calls += 1 }
    allow(WhatsappWeb::MediaDecryptor).to receive(:decrypt_remote_media) { provider_calls += 1 }
    allow(WhatsappWeb::Providers::EvolutionService).to receive(:new).and_return(provider_service)

    expect do
      described_class.perform_now(
        channel.id, missing_source_id,
        { 'key' => { 'id' => missing_source_id, 'remoteJid' => '15551234567@s.whatsapp.net', 'fromMe' => false } }, 1
      )
    end.not_to have_enqueued_job(described_class)

    expect(provider_calls).to eq(0)
  end

  it 'R5 P2-2b: enqueues zero retries when revoke tombstone lands right after missing Message lookup before retry_later' do
    missing_source_id = 'REVOKED_DURING_MISSING_LOOKUP_2'
    provider_calls = 0
    allow(WhatsappWeb::Providers::EvolutionService).to receive(:new) do
      provider_calls += 1
      instance_double(WhatsappWeb::Providers::EvolutionService)
    end
    allow(Message).to receive(:find_by).and_wrap_original do |orig, *args|
      res = orig.call(*args)
      if args.first.is_a?(Hash) && args.first[:source_id] == missing_source_id
        WhatsappWeb::PendingMessageRevokeCache.new(
          inbox_id: channel.inbox.id, account_id: channel.account_id, source_id: missing_source_id
        ).write
      end
      res
    end

    expect do
      described_class.perform_now(
        channel.id, missing_source_id,
        { 'key' => { 'id' => missing_source_id, 'remoteJid' => '15551234567@s.whatsapp.net', 'fromMe' => false } }, 1
      )
    end.not_to have_enqueued_job(described_class)

    expect(provider_calls).to eq(0)
  end

  context 'with Rails QueryCache enabled and concurrent durable PG revoke after Redis eviction' do
    self.use_transactional_tests = false

    it 'R6 P2-2: detects durable PG revoke tombstone uncached and schedules zero retries when Redis key is evicted' do
      ch = create(:channel_whatsapp_web)
      missing_source_id = 'REVOKED_QUERY_CACHE_EVICTED_R6'
      revoke_key = format(Redis::Alfred::WHATSAPP_WEB_PENDING_MESSAGE_REVOKE, inbox_id: ch.inbox.id, source_id: missing_source_id)
      Redis::Alfred.delete(revoke_key)
      provider_calls = 0
      allow(WhatsappWeb::Providers::EvolutionService).to receive(:new) { provider_calls += 1 }
      pids = []
      cache_active = false

      allow(Message).to receive(:find_by).and_wrap_original do |orig, *args|
        orig.call(*args).tap do
          next unless args.first.is_a?(Hash) && args.first[:source_id] == missing_source_id

          pids[0] = ActiveRecord::Base.connection.select_value('SELECT pg_backend_pid()')
          cache_active = ActiveRecord::Base.connection.query_cache_enabled
          Thread.new do
            ActiveRecord::Base.connection_pool.with_connection do |conn|
              pids[1] = conn.select_value('SELECT pg_backend_pid()')
              WhatsappWeb::PendingMessageRevokeCache.new(inbox_id: ch.inbox.id, account_id: ch.account_id, source_id: missing_source_id).write
            end
          end.value
          Redis::Alfred.delete(revoke_key)
        end
      end

      ActiveRecord::Base.cache do
        revoked = WhatsappWeb::PendingMessageRevokeCache.revoked?(inbox_id: ch.inbox.id, account_id: ch.account_id, source_id: missing_source_id)
        expect(revoked).to be(false)
        payload = { 'key' => { 'id' => missing_source_id, 'remoteJid' => '15551234567@s.whatsapp.net', 'fromMe' => false } }
        expect { described_class.perform_now(ch.id, missing_source_id, payload, 1) }.not_to have_enqueued_job(described_class)
      end

      expect([cache_active, pids[0] != pids[1], provider_calls, Redis::Alfred.get(revoke_key)]).to eq([true, true, 0, '1'])
    ensure
      Redis::Alfred.delete(revoke_key) if revoke_key
      ch&.account&.destroy!
    end
  end
end

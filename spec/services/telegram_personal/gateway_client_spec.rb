require 'rails_helper'

RSpec.describe TelegramPersonal::GatewayClient do
  around do |example|
    with_modified_env(
      'TELEGRAM_PERSONAL_GATEWAY_URL' => 'http://telegram-personal-gateway.test',
      'TELEGRAM_PERSONAL_GATEWAY_TOKEN' => 'test-gateway-token'
    ) do
      example.run
    end
  end

  let(:channel) do
    instance_double(
      Channel::TelegramPersonal,
      id: 42,
      resolved_api_id: 24_110_447,
      resolved_api_hash: 'sharedhash',
      phone_number: '+77001234567',
      string_session: nil,
      callback_webhook_url: 'https://app.example.com/webhooks/telegram_personal/test',
      webhook_secret: 'secret',
      runtime_state_payload: {
        'history_sync_checkpoint' => {
          'version' => 1,
          'dialog_user_ids' => [],
          'next_dialog_index' => 0
        }
      }
    )
  end
  let(:client) { described_class.new(channel: channel) }

  describe '#set_call_agent_answer!' do
    it 'posts the actual legacy SDP schema to the escaped native endpoint without requiring peer_id' do
      response = instance_double(HTTParty::Response, success?: true, parsed_response: { ok: true })
      expect(HTTParty).to receive(:post) do |url, options|
        expect(url).to eq("#{ENV.fetch('TELEGRAM_PERSONAL_GATEWAY_URL')}/internal/channels/42/calls/session%2Fone/agent-answer")
        expect(JSON.parse(options[:body])).to eq('sdp_answer' => 'v=0-answer')
        expect(options[:headers]).to include('Authorization' => 'Bearer test-gateway-token')
      end.and_return(response)

      expect(client.set_call_agent_answer!(call_ref: 'session/one', sdp_answer: 'v=0-answer')).to include(ok: true)
    end
  end

  describe '#sync_channel!' do
    it 'sends resolved API credentials so shared defaults can be used across inboxes' do
      response = instance_double(
        HTTParty::Response,
        success?: true,
        parsed_response: { channel: { lifecycle_state: 'pending_auth' } }
      )

      expect(HTTParty).to receive(:post) do |url, options|
        expect(url).to eq("#{ENV.fetch('TELEGRAM_PERSONAL_GATEWAY_URL')}/internal/channels/42/sync")
        expect(JSON.parse(options[:body])).to include(
          'api_id' => 24_110_447,
          'api_hash' => 'sharedhash',
          'phone_number' => '+77001234567',
          'runtime_state' => hash_including(
            'history_sync_checkpoint' => hash_including(
              'version' => 1,
              'next_dialog_index' => 0
            )
          )
        )
      end.and_return(response)

      client.sync_channel!
    end
  end

  describe '#fetch_profile_avatar!' do
    it 'downloads profile avatar bytes from the internal avatar endpoint' do
      response = instance_double(
        HTTParty::Response,
        success?: true,
        body: 'avatar-bytes',
        headers: { 'content-type' => 'image/png; charset=binary' }
      )

      expect(HTTParty).to receive(:get) do |url, options|
        expect(url).to eq("#{ENV.fetch('TELEGRAM_PERSONAL_GATEWAY_URL')}/internal/channels/42/contacts/23/avatar")
        expect(options).to include(
          headers: { 'Authorization' => 'Bearer test-gateway-token' },
          query: { fingerprint: 'telegram-photo-23' },
          timeout: 60
        )
      end.and_return(response)

      expect(
        client.fetch_profile_avatar!(peer_user_id: '23', avatar_fingerprint: 'telegram-photo-23')
      ).to eq(
        body: 'avatar-bytes',
        content_type: 'image/png'
      )
    end

    it 'syncs the runtime and retries when the avatar endpoint reports an unsynced channel' do
      unsynced_response = instance_double(
        HTTParty::Response,
        success?: false,
        code: 503,
        parsed_response: { error: 'Channel 42 is not synced' },
        body: '{"error":"Channel 42 is not synced"}',
        headers: {}
      )
      sync_response = instance_double(
        HTTParty::Response,
        success?: true,
        parsed_response: { channel: { lifecycle_state: 'connected' } }
      )
      avatar_response = instance_double(
        HTTParty::Response,
        success?: true,
        body: 'avatar-bytes',
        headers: { 'content-type' => 'image/jpeg' }
      )

      expect(HTTParty).to receive(:get).ordered.and_return(unsynced_response)
      expect(HTTParty).to receive(:post).ordered.and_return(sync_response)
      expect(HTTParty).to receive(:get).ordered.and_return(avatar_response)

      expect(
        client.fetch_profile_avatar!(peer_user_id: '23', avatar_fingerprint: 'telegram-photo-23')
      ).to eq(
        body: 'avatar-bytes',
        content_type: 'image/jpeg'
      )
    end
  end

  describe '#send_message!' do
    let(:audio_filenames) { %w[first.mp3 second.mp3] }

    [
      [{}, false],
      [{ 'voice_note' => nil }, false],
      [{ 'voice_note' => false }, false],
      [{ 'voice_note' => true }, true],
      [{ 'voice_note' => 'true' }, true],
      [{ 'voice_note' => 'false' }, false],
      [{ 'voice_note' => '' }, false]
    ].each do |attributes, expected_voice_note|
      it "serializes both audio flags as #{expected_voice_note} for #{attributes.inspect}" do
        conversation = instance_double(
          Conversation, contact_inbox: instance_double(ContactInbox, source_id: '77'), additional_attributes: {}
        )
        attachments = audio_filenames.map do |filename|
          file = instance_double(ActiveStorage::Blob, filename: filename, content_type: 'audio/mpeg')
          instance_double(Attachment, file_type: 'audio', download_url: "https://example.invalid/#{filename}", file: file)
        end
        message = instance_double(Message, conversation: conversation, outgoing_content: nil,
                                           content_attributes: attributes, attachments: attachments)
        response = instance_double(HTTParty::Response, success?: true, parsed_response: { message_id: '123' })

        expect(HTTParty).to receive(:post) do |url, options|
          expect(url).to eq("#{ENV.fetch('TELEGRAM_PERSONAL_GATEWAY_URL')}/internal/channels/42/messages")
          expect(JSON.parse(options[:body])['attachments'].pluck('voice_note')).to eq([expected_voice_note, expected_voice_note])
        end.and_return(response)

        client.send_message!(message)
      end
    end

    it 'keeps the original document name alongside the formatted caption' do
      conversation = instance_double(
        Conversation, contact_inbox: instance_double(ContactInbox, source_id: '77'), additional_attributes: {}
      )
      file = instance_double(ActiveStorage::Blob, filename: 'Счёт тест.pdf', content_type: 'application/pdf')
      attachment = instance_double(Attachment, file_type: 'file', download_url: 'https://example.invalid/test.pdf', file: file)
      message = instance_double(
        Message,
        conversation: conversation, outgoing_content: '<strong>Отчёт</strong>',
        content_attributes: { 'voice_note' => true }, attachments: [attachment]
      )
      expect(client).to receive(:post_with_runtime_retry).with(
        '/internal/channels/42/messages',
        body: hash_including(
          text: '<strong>Отчёт</strong>', text_format: 'html',
          attachments: [hash_including(filename: 'Счёт тест.pdf', voice_note: false)]
        )
      )

      client.send_message!(message)
    end

    it 'falls back chat_id to contact_inbox source_id when conversation chat_id is missing' do
      contact_inbox = instance_double(ContactInbox, source_id: '77')
      conversation = instance_double(
        Conversation,
        contact_inbox: contact_inbox,
        additional_attributes: {}
      )
      message = instance_double(
        Message,
        conversation: conversation,
        outgoing_content: 'hello',
        content_attributes: {},
        attachments: []
      )

      response = instance_double(
        HTTParty::Response,
        success?: true,
        parsed_response: { message_id: '123' }
      )

      expect(HTTParty).to receive(:post) do |url, options|
        expect(url).to eq("#{ENV.fetch('TELEGRAM_PERSONAL_GATEWAY_URL')}/internal/channels/42/messages")
        expect(options[:headers]).to include(
          'Authorization' => 'Bearer test-gateway-token',
          'Content-Type' => 'application/json'
        )
        expect(JSON.parse(options[:body])).to eq(
          'recipient_id' => '77',
          'chat_id' => '77',
          'text' => 'hello',
          'text_format' => 'html',
          'reply_to_message_id' => nil,
          'attachments' => []
        )
        expect(options[:timeout]).to eq(60)
      end.and_return(response)

      client.send_message!(message)
    end

    it 'raises a gateway error when contact inbox source id is missing' do
      conversation = instance_double(
        Conversation,
        contact_inbox: nil,
        additional_attributes: {}
      )
      message = instance_double(
        Message,
        conversation: conversation,
        outgoing_content: 'hello',
        content_attributes: {},
        attachments: []
      )

      expect do
        client.send_message!(message)
      end.to raise_error(
        TelegramPersonal::GatewayClient::GatewayError,
        'Telegram Personal conversation is missing contact inbox source_id'
      )
    end
  end

  describe '#edit_message!' do
    it 'renders edited Markdown with the same escaped HTML contract as sends' do
      conversation = instance_double(
        Conversation, contact_inbox: instance_double(ContactInbox, source_id: '77'), additional_attributes: {}
      )
      message = instance_double(Message, conversation: conversation, source_id: '123')
      expect(client).to receive(:post_with_runtime_retry).with(
        '/internal/channels/42/messages/edit',
        body: {
          recipient_id: '77', chat_id: '77', message_id: '123',
          text: '<strong>Отчёт</strong> &lt; 5 &amp; 6', text_format: 'html'
        }
      )

      client.edit_message!(message: message, content: '**Отчёт** < 5 & 6')
    end
  end

  describe '#request_qr_login!' do
    it 'issues a post request to the qr login endpoint' do
      response = instance_double(
        HTTParty::Response,
        success?: true,
        parsed_response: {
          channel: {
            lifecycle_state: 'qr_ready',
            runtime_state: { qr_login_url: 'tg://login?token=abc' }
          }
        }
      )

      expect(HTTParty).to receive(:post).with(
        "#{ENV.fetch('TELEGRAM_PERSONAL_GATEWAY_URL')}/internal/channels/42/auth/request-qr",
        hash_including(headers: hash_including('Authorization'), body: '{}', timeout: 60)
      ).and_return(response)

      expect(client.request_qr_login!).to eq(
        {
          channel: {
            lifecycle_state: 'qr_ready',
            runtime_state: { qr_login_url: 'tg://login?token=abc' }
          }
        }.with_indifferent_access
      )
    end
  end

  describe '#history_sync!' do
    it 'sends advanced history sync controls to the gateway' do
      response = instance_double(
        HTTParty::Response,
        success?: true,
        parsed_response: { channel: { lifecycle_state: 'connected' } }
      )

      expect(HTTParty).to receive(:post) do |url, options|
        expect(url).to eq("#{ENV.fetch('TELEGRAM_PERSONAL_GATEWAY_URL')}/internal/channels/42/history-sync")
        expect(JSON.parse(options[:body])).to eq(
          'force' => false,
          'reset_cursor' => true,
          'include_contacts' => true
        )
      end.and_return(response)

      client.history_sync!(force: false, reset_cursor: true, include_contacts: true)
    end

    it 'forwards explicit full mode when specified' do
      response = instance_double(
        HTTParty::Response,
        success?: true,
        parsed_response: { channel: { lifecycle_state: 'connected' } }
      )

      expect(HTTParty).to receive(:post) do |url, options|
        expect(url).to eq("#{ENV.fetch('TELEGRAM_PERSONAL_GATEWAY_URL')}/internal/channels/42/history-sync")
        expect(JSON.parse(options[:body])).to eq(
          'force' => true,
          'reset_cursor' => false,
          'include_contacts' => false,
          'full' => true
        )
      end.and_return(response)

      client.history_sync!(full: true)
    end
  end

  describe '#enrich_message_media!' do
    it 'posts stripped numeric message ids to the gateway enrich-media endpoint' do
      response = instance_double(
        HTTParty::Response,
        success?: true,
        parsed_response: { payload: { message_id: '55' } }
      )

      expect(HTTParty).to receive(:post) do |url, options|
        expect(url).to eq("#{ENV.fetch('TELEGRAM_PERSONAL_GATEWAY_URL')}/internal/channels/42/messages/enrich-media")
        expect(options[:timeout]).to eq(180)
        expect(JSON.parse(options[:body])).to eq(
          'chat_id' => '-100500',
          'peer_user_id' => '-100500',
          'message_id' => '55',
          'telegram_message_ids' => %w[55 56]
        )
      end.and_return(response)

      client.enrich_message_media!(
        chat_id: '-100500',
        peer_user_id: '-100500',
        message_id: 'tg_group:-100500:55',
        telegram_message_ids: %w[tg_group:-100500:55 56]
      )
    end

    it 'wraps Net::ReadTimeout in GatewayError instead of leaking an unhandled timeout' do
      allow(HTTParty).to receive(:post).and_raise(Net::ReadTimeout.new('execution expired'))

      expect do
        client.enrich_message_media!(
          chat_id: '-100500',
          peer_user_id: '-100500',
          message_id: '55'
        )
      end.to raise_error(TelegramPersonal::GatewayClient::GatewayError, /network error/)
    end
  end

  describe '#contacts_sync!' do
    it 'sends a contacts sync request to the gateway' do
      response = instance_double(
        HTTParty::Response,
        success?: true,
        parsed_response: { channel: { lifecycle_state: 'connected' } }
      )

      expect(HTTParty).to receive(:post) do |url, options|
        expect(url).to eq("#{ENV.fetch('TELEGRAM_PERSONAL_GATEWAY_URL')}/internal/channels/42/contacts-sync")
        expect(JSON.parse(options[:body])).to eq(
          'force' => false
        )
      end.and_return(response)

      client.contacts_sync!(force: false)
    end
  end

  describe '#teardown_channel!' do
    it 'issues a delete request to the channel runtime endpoint' do
      response = instance_double(
        HTTParty::Response,
        success?: true,
        parsed_response: { ok: true }
      )

      expect(HTTParty).to receive(:delete).with(
        "#{ENV.fetch('TELEGRAM_PERSONAL_GATEWAY_URL')}/internal/channels/42",
        hash_including(headers: hash_including('Authorization'))
      ).and_return(response)

      expect(client.teardown_channel!).to eq({ ok: true }.with_indifferent_access)
    end
  end

  describe 'GatewayError#media_leg_closed?' do
    it 'matches whole-word closed/ended messages without false-matching substrings' do
      expect(described_class::GatewayError.new('Call session already ended').media_leg_closed?).to be(true)
      expect(described_class::GatewayError.new('Media leg closed by peer').media_leg_closed?).to be(true)
      expect(described_class::GatewayError.new('closed_caption_error').media_leg_closed?).to be(false)
    end
  end
end

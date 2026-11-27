require 'rails_helper'

describe Whatsapp::Providers::WhatsappCloudService do
  subject(:service) { described_class.new(whatsapp_channel: whatsapp_channel) }

  let(:api_version) { 'v25.0' }
  let(:channel_token) { 'EAAB-secret-cloud-token-996' }
  let(:channel_phone) { '+77015550199' }
  let(:recipient_phone) { '+77015550101' }
  let(:whatsapp_channel) do
    create(
      :channel_whatsapp,
      phone_number: channel_phone,
      provider: 'whatsapp_cloud',
      provider_config: {
        'api_key' => channel_token,
        'phone_number_id' => '123456789',
        'business_account_id' => '987654321'
      },
      validate_provider_config: false,
      sync_templates: false
    ).tap do |channel|
      channel.update_column( # rubocop:disable Rails/SkipsModelValidations
        :provider_config,
        channel.provider_config.merge('api_key' => channel_token, 'phone_number_id' => '123456789', 'business_account_id' => '987654321')
      )
    end
  end
  let(:conversation) { create(:conversation, inbox: whatsapp_channel.inbox) }
  let(:message) do
    create(:message, conversation: conversation, message_type: :outgoing, content: '', inbox: whatsapp_channel.inbox, source_id: nil)
  end
  let(:response_headers) { { 'Content-Type' => 'application/json' } }
  let(:whatsapp_response) { { messages: [{ id: 'wamid.audio.1' }] } }
  let(:media_url) { "https://graph.facebook.com/#{api_version}/123456789/media" }
  let(:messages_url) { "https://graph.facebook.com/#{api_version}/123456789/messages" }
  let(:ogg_opus_bytes) { "OggS\x00\x02#{"\x00" * 22}OpusHead#{"\x00" * 11}".b }

  before do
    allow(GlobalConfigService).to receive(:load).with('WHATSAPP_API_VERSION', 'v25.0').and_return(api_version)
    allow(GlobalConfigService).to receive(:load).with('WHATSAPP_APP_SECRET', '').and_return('')
    stub_request(:get, "https://graph.facebook.com/#{api_version}/987654321/message_templates")
  end

  def attach_audio(io:, filename:, content_type:, identify: true, persisted_content_type: nil)
    attachment = message.attachments.new(account_id: message.account_id, file_type: :audio)
    attachment.file.attach(io: io, filename: filename, content_type: content_type, identify: identify)
    attachment.save!
    attachment.file.blob.update_column(:content_type, persisted_content_type) if persisted_content_type.present? # rubocop:disable Rails/SkipsModelValidations
    attachment
  end

  describe 'outbound Ogg/Opus audio normalization' do
    it 'uploads newly attached Ogg/Opus voice notes stored as audio/opus with audio/ogg MIME and sends by media id' do
      attachment = attach_audio(io: StringIO.new(ogg_opus_bytes), filename: 'voice.ogg', content_type: 'audio/ogg')
      expect(attachment.file.blob.reload.content_type).to eq('audio/opus')

      upload_request = stub_request(:post, media_url)
                       .with do |req|
                         body = req.body.to_s
                         req.headers['Authorization'] == "Bearer #{channel_token}" &&
                           body.include?('name="messaging_product"') &&
                           body.include?('whatsapp') &&
                           body.include?('name="type"') &&
                           body.include?('audio/ogg') &&
                           body.include?('filename="voice.ogg"') &&
                           body.include?('Content-Type: audio/ogg') &&
                           body.exclude?('audio/opus')
                       end
                       .to_return(status: 200, body: { id: 'media_ogg_123' }.to_json, headers: response_headers)

      message_request = stub_request(:post, messages_url)
                        .with(
                          body: {
                            messaging_product: 'whatsapp',
                            recipient_type: 'individual',
                            to: recipient_phone,
                            audio: { id: 'media_ogg_123' },
                            type: 'audio'
                          }.to_json
                        )
                        .to_return(status: 200, body: whatsapp_response.to_json, headers: response_headers)

      expect(service.send_message(recipient_phone, message)).to eq('wamid.audio.1')
      expect(upload_request).to have_been_requested.once
      expect(message_request).to have_been_requested.once
    end

    it 'normalizes existing PostgreSQL blobs already stored with content_type audio/opus' do
      attach_audio(
        io: StringIO.new(ogg_opus_bytes),
        filename: 'legacy-voice.ogg',
        content_type: 'audio/opus',
        identify: false,
        persisted_content_type: 'audio/opus'
      )

      upload_request = stub_request(:post, media_url)
                       .with { |req| req.body.to_s.include?('Content-Type: audio/ogg') && req.body.to_s.exclude?('audio/opus') }
                       .to_return(status: 200, body: { id: 'media_legacy_456' }.to_json, headers: response_headers)
      message_request = stub_request(:post, messages_url)
                        .with(body: hash_including(type: 'audio', audio: { 'id' => 'media_legacy_456' }))
                        .to_return(status: 200, body: whatsapp_response.to_json, headers: response_headers)

      expect(service.send_message(recipient_phone, message)).to eq('wamid.audio.1')
      expect(upload_request).to have_been_requested.once
      expect(message_request).to have_been_requested.once
    end

    it 'normalizes audio/opus; codecs=opus with OggS header to audio/ogg' do
      attach_audio(
        io: StringIO.new(ogg_opus_bytes),
        filename: 'voice.ogg',
        content_type: 'audio/opus; codecs=opus',
        identify: false,
        persisted_content_type: 'audio/opus; codecs=opus'
      )

      upload_request = stub_request(:post, media_url)
                       .with { |req| req.body.to_s.include?('Content-Type: audio/ogg') && req.body.to_s.exclude?('audio/opus') }
                       .to_return(status: 200, body: { id: 'media_codecs_1' }.to_json, headers: response_headers)
      stub_request(:post, messages_url)
        .with(body: hash_including(type: 'audio', audio: { 'id' => 'media_codecs_1' }))
        .to_return(status: 200, body: whatsapp_response.to_json, headers: response_headers)

      expect(service.send_message(recipient_phone, message)).to eq('wamid.audio.1')
      expect(upload_request).to have_been_requested.once
    end

    it 'normalizes application/ogg audio attachments to audio/ogg' do
      attach_audio(
        io: StringIO.new(ogg_opus_bytes),
        filename: 'voice.ogg',
        content_type: 'application/ogg',
        identify: false,
        persisted_content_type: 'application/ogg'
      )

      upload_request = stub_request(:post, media_url)
                       .with { |req| req.body.to_s.include?('Content-Type: audio/ogg') && req.body.to_s.exclude?('application/ogg') }
                       .to_return(status: 200, body: { id: 'media_app_ogg_1' }.to_json, headers: response_headers)
      stub_request(:post, messages_url)
        .with(body: hash_including(type: 'audio', audio: { 'id' => 'media_app_ogg_1' }))
        .to_return(status: 200, body: whatsapp_response.to_json, headers: response_headers)

      expect(service.send_message(recipient_phone, message)).to eq('wamid.audio.1')
      expect(upload_request).to have_been_requested.once
    end

    it 'normalizes audio/ogg; codecs=opus to clean audio/ogg' do
      attach_audio(
        io: StringIO.new(ogg_opus_bytes),
        filename: 'voice.ogg',
        content_type: 'audio/ogg; codecs=opus',
        identify: false,
        persisted_content_type: 'audio/ogg; codecs=opus'
      )

      upload_request = stub_request(:post, media_url)
                       .with { |req| req.body.to_s.include?('Content-Type: audio/ogg') && req.body.to_s.exclude?('codecs=opus') }
                       .to_return(status: 200, body: { id: 'media_ogg_param_1' }.to_json, headers: response_headers)
      stub_request(:post, messages_url)
        .with(body: hash_including(type: 'audio', audio: { 'id' => 'media_ogg_param_1' }))
        .to_return(status: 200, body: whatsapp_response.to_json, headers: response_headers)

      expect(service.send_message(recipient_phone, message)).to eq('wamid.audio.1')
      expect(upload_request).to have_been_requested.once
    end

    it 'appends .ogg filename when OggS audio/opus blob has no extension' do
      attach_audio(
        io: StringIO.new(ogg_opus_bytes),
        filename: 'ptt-voice',
        content_type: 'audio/opus',
        identify: false,
        persisted_content_type: 'audio/opus'
      )

      upload_request = stub_request(:post, media_url)
                       .with do |req|
                         body = req.body.to_s
                         body.include?('filename="ptt-voice.ogg"') && body.include?('Content-Type: audio/ogg')
                       end
                       .to_return(status: 200, body: { id: 'media_no_ext_1' }.to_json, headers: response_headers)
      stub_request(:post, messages_url)
        .with(body: hash_including(type: 'audio', audio: { 'id' => 'media_no_ext_1' }))
        .to_return(status: 200, body: whatsapp_response.to_json, headers: response_headers)

      expect(service.send_message(recipient_phone, message)).to eq('wamid.audio.1')
      expect(upload_request).to have_been_requested.once
    end

    it 'keeps audio/mpeg (.mp3) delivery unchanged via link without calling /media' do
      attach_audio(
        io: Rails.public_path.join('audio/widget/ding.mp3').open,
        filename: 'voice.mp3',
        content_type: 'audio/mpeg'
      )

      message_request = stub_request(:post, messages_url)
                        .with(body: hash_including(type: 'audio', audio: WebMock::API.hash_including(link: anything)))
                        .to_return(status: 200, body: whatsapp_response.to_json, headers: response_headers)

      expect(service.send_message(recipient_phone, message)).to eq('wamid.audio.1')
      expect(a_request(:post, media_url)).not_to have_been_made
      expect(message_request).to have_been_requested.once
    end

    it 'keeps already-normal audio/ogg delivery unchanged via link without calling /media' do
      attach_audio(
        io: StringIO.new(ogg_opus_bytes),
        filename: 'voice.ogg',
        content_type: 'audio/ogg',
        identify: false,
        persisted_content_type: 'audio/ogg'
      )

      message_request = stub_request(:post, messages_url)
                        .with(body: hash_including(type: 'audio', audio: WebMock::API.hash_including(link: anything)))
                        .to_return(status: 200, body: whatsapp_response.to_json, headers: response_headers)

      expect(service.send_message(recipient_phone, message)).to eq('wamid.audio.1')
      expect(a_request(:post, media_url)).not_to have_been_made
      expect(message_request).to have_been_requested.once
    end

    it 'does not relabel non-Ogg raw .opus files as audio/ogg' do
      attach_audio(
        io: StringIO.new("RAWOPUS\x01\x02\x03\x04".b),
        filename: 'raw.opus',
        content_type: 'audio/opus',
        identify: false,
        persisted_content_type: 'audio/opus'
      )

      message_request = stub_request(:post, messages_url)
                        .with(body: hash_including(type: 'audio', audio: WebMock::API.hash_including(link: anything)))
                        .to_return(status: 200, body: whatsapp_response.to_json, headers: response_headers)

      expect(service.send_message(recipient_phone, message)).to eq('wamid.audio.1')
      expect(a_request(:post, media_url)).not_to have_been_made
      expect(message_request).to have_been_requested.once
    end

    it 'falls back to link delivery when the audio blob file is missing from storage' do
      attachment = attach_audio(
        io: StringIO.new(ogg_opus_bytes),
        filename: 'voice.ogg',
        content_type: 'audio/opus',
        identify: false,
        persisted_content_type: 'audio/opus'
      )
      allow(attachment.file.blob).to receive(:open).and_raise(ActiveStorage::FileNotFoundError, 'missing')
      allow(Rails.logger).to receive(:warn)

      message_request = stub_request(:post, messages_url)
                        .with(body: hash_including(type: 'audio', audio: WebMock::API.hash_including(link: anything)))
                        .to_return(status: 200, body: whatsapp_response.to_json, headers: response_headers)

      expect(service.send_message(recipient_phone, message)).to eq('wamid.audio.1')
      expect(a_request(:post, media_url)).not_to have_been_made
      expect(message_request).to have_been_requested.once
      expect(Rails.logger).to have_received(:warn).with(a_string_including('audio blob unavailable'))
    end

    it 'fails the message and logs 131053 error_data details cleanly when /media upload returns an error' do
      attach_audio(io: StringIO.new(ogg_opus_bytes), filename: 'voice.ogg', content_type: 'audio/ogg')
      error_body = {
        error: {
          message: "Media upload error for #{recipient_phone} with Bearer #{channel_token}",
          type: 'OAuthException',
          code: 131_053,
          error_subcode: 2_494_055,
          error_data: {
            details: "Unsupported Audio mime type audio/opus for #{channel_phone} token=#{channel_token}"
          }
        }
      }
      stub_request(:post, media_url).to_return(status: 400, body: error_body.to_json, headers: response_headers)

      log_lines = []
      allow(Rails.logger).to receive(:error) { |line| log_lines << line }

      expect(service.send_message(recipient_phone, message)).to be_nil
      expect(a_request(:post, messages_url)).not_to have_been_made
      expect(message.reload.status).to eq('failed')
      expect(message.external_error).to include('Media upload error')

      combined_log = log_lines.join("\n")
      expect(combined_log).to include('code=131053', 'error_subcode=2494055', 'Unsupported Audio mime type audio/opus')
      expect(combined_log).not_to include(channel_token, recipient_phone, channel_phone)
    end

    it 'marks message failed when /media returns 200 without an id' do
      attach_audio(io: StringIO.new(ogg_opus_bytes), filename: 'voice.ogg', content_type: 'audio/ogg')
      stub_request(:post, media_url).to_return(status: 200, body: {}.to_json, headers: response_headers)
      allow(Rails.logger).to receive(:error)

      expect(service.send_message(recipient_phone, message)).to be_nil
      expect(a_request(:post, messages_url)).not_to have_been_made
      expect(message.reload).to have_attributes(
        status: 'failed',
        external_error: 'WhatsApp media upload did not return a media id'
      )
    end

    it 'marks message failed and logs sanitized error on /media upload timeout' do
      attach_audio(io: StringIO.new(ogg_opus_bytes), filename: 'voice.ogg', content_type: 'audio/ogg')
      stub_request(:post, media_url).to_raise(Net::ReadTimeout.new("timeout for #{recipient_phone} Bearer #{channel_token}"))

      log_lines = []
      allow(Rails.logger).to receive(:error) { |line| log_lines << line }

      expect(service.send_message(recipient_phone, message)).to be_nil
      expect(a_request(:post, messages_url)).not_to have_been_made
      expect(message.reload).to have_attributes(
        status: 'failed',
        external_error: 'WhatsApp media upload failed: Net::ReadTimeout'
      )
      expect(log_lines.join).not_to include(channel_token, recipient_phone)
    end

    it 'marks message failed with fallback error on malformed JSON, HTML gateway errors, and empty error payloads' do
      cases = [
        [200, '{"id":"abc', { 'Content-Type' => 'application/json' }, 'WhatsApp media upload failed (HTTP 200)'],
        [503, '{"error":', { 'Content-Type' => 'application/json' }, 'WhatsApp media upload failed (HTTP 503)'],
        [502, '<html><body>502 Bad Gateway</body></html>', { 'Content-Type' => 'text/html' }, 'WhatsApp media upload failed (HTTP 502)'],
        [400, { error: nil }.to_json, response_headers, 'WhatsApp media upload failed (HTTP 400)'],
        [400, { error: '' }.to_json, response_headers, 'WhatsApp media upload failed (HTTP 400)'],
        [400, { error: 'bad request' }.to_json, response_headers, 'bad request'],
        [400, { error: { code: 131_053, error_data: nil } }.to_json, response_headers, 'WhatsApp media upload failed (HTTP 400)'],
        [400, { error: { code: 131_053, message: '', error_data: 'plain string detail' } }.to_json, response_headers, 'plain string detail'],
        [400, { error: { code: 131_053, message: '', error_data: ['a'] } }.to_json, response_headers, 'WhatsApp media upload failed (HTTP 400)']
      ]

      allow(Rails.logger).to receive(:error)

      cases.each do |status, body, headers, expected_error|
        msg = create(:message, conversation: conversation, message_type: :outgoing, content: '', inbox: whatsapp_channel.inbox, source_id: nil)
        attachment = msg.attachments.new(account_id: msg.account_id, file_type: :audio)
        attachment.file.attach(io: StringIO.new(ogg_opus_bytes), filename: 'voice.ogg', content_type: 'audio/ogg')
        attachment.save!

        stub_request(:post, media_url).to_return(status: status, body: body, headers: headers)

        expect { expect(service.send_message(recipient_phone, msg)).to be_nil }.not_to raise_error
        expect(a_request(:post, messages_url)).not_to have_been_made
        expect(msg.reload).to have_attributes(status: 'failed', external_error: expected_error)
      end
    end

    it 'rejects non-string or blank media ids on /media HTTP 200 responses' do
      allow(Rails.logger).to receive(:error)

      [true, 123, [], {}, '', '   '].each do |invalid_id|
        msg = create(:message, conversation: conversation, message_type: :outgoing, content: '', inbox: whatsapp_channel.inbox, source_id: nil)
        attachment = msg.attachments.new(account_id: msg.account_id, file_type: :audio)
        attachment.file.attach(io: StringIO.new(ogg_opus_bytes), filename: 'voice.ogg', content_type: 'audio/ogg')
        attachment.save!

        stub_request(:post, media_url).to_return(status: 200, body: { id: invalid_id }.to_json, headers: response_headers)

        expect(service.send_message(recipient_phone, msg)).to be_nil
        expect(a_request(:post, messages_url)).not_to have_been_made
        expect(msg.reload).to have_attributes(
          status: 'failed',
          external_error: 'WhatsApp media upload did not return a media id'
        )
      end
    end

    it 'handles network transport errors on /media upload without raising and skips /messages' do
      transport_errors = [
        Errno::ECONNREFUSED.new('Connection refused'),
        SocketError.new("Failed to open TCP connection for #{recipient_phone} Bearer #{channel_token}"),
        Errno::ECONNRESET.new('Connection reset'),
        Errno::EHOSTUNREACH.new('No route to host'),
        Errno::ENETUNREACH.new('Network is unreachable'),
        EOFError.new('end of file reached'),
        OpenSSL::SSL::SSLError.new('SSL_connect failed'),
        Net::ProtocolError.new('bad protocol'),
        Net::HTTPBadResponse.new('wrong status line'),
        Net::HTTPHeaderSyntaxError.new('bad header'),
        Net::HTTPError.new('http error', nil),
        Net::HTTPFatalError.new('fatal http error', nil),
        IOError.new('closed stream'),
        Zlib::DataError.new('incorrect header check'),
        Errno::EPIPE.new('broken pipe'),
        HTTParty::Error.new('httparty failure')
      ]

      transport_errors.each do |error|
        msg = create(:message, conversation: conversation, message_type: :outgoing, content: '', inbox: whatsapp_channel.inbox, source_id: nil)
        attachment = msg.attachments.new(account_id: msg.account_id, file_type: :audio)
        attachment.file.attach(io: StringIO.new(ogg_opus_bytes), filename: 'voice.ogg', content_type: 'audio/ogg')
        attachment.save!

        stub_request(:post, media_url).to_raise(error)
        log_lines = []
        allow(Rails.logger).to receive(:error) { |line| log_lines << line }

        expect { expect(service.send_message(recipient_phone, msg)).to be_nil }.not_to raise_error
        expect(a_request(:post, messages_url)).not_to have_been_made
        expect(msg.reload).to have_attributes(
          status: 'failed',
          external_error: "WhatsApp media upload failed: #{error.class}"
        )
        expect(log_lines.join).not_to include(channel_token, recipient_phone)
      end
    end

    it 'handles real closed local port ECONNREFUSED and real truncated JSON over TCP' do
      attach_audio(io: StringIO.new(ogg_opus_bytes), filename: 'voice.ogg', content_type: 'audio/ogg')
      allow(Rails.logger).to receive(:error)

      # 1. Real closed local TCP port -> Errno::ECONNREFUSED
      probe_socket = TCPServer.new('127.0.0.1', 0)
      closed_port = probe_socket.addr[1]
      probe_socket.close

      # 2. Real local TCP server returning HTTP 503 with truncated JSON
      truncated_server = TCPServer.new('127.0.0.1', 0)
      truncated_port = truncated_server.addr[1]
      server_thread = Thread.new do
        client = truncated_server.accept
        client.readpartial(8192)
        raw_response = [
          'HTTP/1.1 503 Service Unavailable',
          'Content-Type: application/json',
          'Content-Length: 9',
          'Connection: close',
          '',
          '{"error":'
        ].join("\r\n")
        client.write(raw_response)
        client.close
      end

      original_base_url = ENV.fetch('WHATSAPP_CLOUD_BASE_URL', nil)
      WebMock.allow_net_connect!(net_http_connect_on_start: true)
      begin
        ENV['WHATSAPP_CLOUD_BASE_URL'] = "http://127.0.0.1:#{closed_port}"
        expect(service.send_message(recipient_phone, message)).to be_nil
        expect(message.reload).to have_attributes(
          status: 'failed',
          external_error: 'WhatsApp media upload failed: Errno::ECONNREFUSED'
        )

        msg2 = create(:message, conversation: conversation, message_type: :outgoing, content: '', inbox: whatsapp_channel.inbox, source_id: nil)
        attachment2 = msg2.attachments.new(account_id: msg2.account_id, file_type: :audio)
        attachment2.file.attach(io: StringIO.new(ogg_opus_bytes), filename: 'voice.ogg', content_type: 'audio/ogg')
        attachment2.save!

        ENV['WHATSAPP_CLOUD_BASE_URL'] = "http://127.0.0.1:#{truncated_port}"
        expect(service.send_message(recipient_phone, msg2)).to be_nil
        expect(msg2.reload).to have_attributes(
          status: 'failed',
          external_error: 'WhatsApp media upload failed (HTTP 503)'
        )
      ensure
        ENV['WHATSAPP_CLOUD_BASE_URL'] = original_base_url
        WebMock.disable_net_connect!(allow_localhost: true)
        server_thread.join(2)
        truncated_server.close unless truncated_server.closed?
      end
    end

    it 'handles real local TCP Net::HTTPBadResponse without leaking tempfiles or calling /messages' do
      attach_audio(io: StringIO.new(ogg_opus_bytes), filename: 'voice.ogg', content_type: 'audio/ogg')
      bad_status_server = TCPServer.new('127.0.0.1', 0)
      received_paths = []
      server_thread = Thread.new do
        client = bad_status_server.accept
        received_paths << client.gets.to_s.split[1]
        client.readpartial(8192)
        client.write("NOT_A_VALID_HTTP_STATUS_LINE\r\n\r\n")
        client.close
      end

      allow(Rails.logger).to receive(:error)
      original_base_url = ENV.fetch('WHATSAPP_CLOUD_BASE_URL', nil)
      before_tmp = Dir.glob(File.join(Dir.tmpdir, 'ActiveStorage-*'))
      WebMock.allow_net_connect!(net_http_connect_on_start: true)
      begin
        ENV['WHATSAPP_CLOUD_BASE_URL'] = "http://127.0.0.1:#{bad_status_server.addr[1]}"
        expect(service.send_message(recipient_phone, message)).to be_nil
        expect(message.reload).to have_attributes(
          status: 'failed',
          external_error: 'WhatsApp media upload failed: Net::HTTPBadResponse'
        )
        expect(received_paths.length).to eq(1)
        expect(received_paths.first).to include('/media')
        expect(Dir.glob(File.join(Dir.tmpdir, 'ActiveStorage-*')) - before_tmp).to be_empty
      ensure
        ENV['WHATSAPP_CLOUD_BASE_URL'] = original_base_url
        WebMock.disable_net_connect!(allow_localhost: true)
        server_thread.join(2)
        bad_status_server.close unless bad_status_server.closed?
      end
    end

    it 'handles real /media HTTP 400 responses with boolean or object error.code without raising NoMethodError' do
      server = TCPServer.new('127.0.0.1', 0)
      received_paths = []
      payloads = [{ error: { code: true } }.to_json, { error: { code: { nested: 1 }, error_subcode: true } }.to_json]
      server_thread = Thread.new do
        payloads.each do |payload|
          client = server.accept
          received_paths << client.gets.to_s.split[1]
          client.readpartial(8192)
          client.write("HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\n" \
                       "Content-Length: #{payload.bytesize}\r\nConnection: close\r\n\r\n#{payload}")
          client.close
        end
      end

      log_lines = []
      allow(Rails.logger).to receive(:error) { |line| log_lines << line }
      original_base_url = ENV.fetch('WHATSAPP_CLOUD_BASE_URL', nil)
      WebMock.allow_net_connect!(net_http_connect_on_start: true)
      begin
        ENV['WHATSAPP_CLOUD_BASE_URL'] = "http://127.0.0.1:#{server.addr[1]}"
        results = Array.new(2) do
          msg = create(:message, conversation: conversation, message_type: :outgoing, content: '', inbox: whatsapp_channel.inbox, source_id: nil)
          attachment = msg.attachments.new(account_id: msg.account_id, file_type: :audio)
          attachment.file.attach(io: StringIO.new(ogg_opus_bytes), filename: 'voice.ogg', content_type: 'audio/ogg')
          attachment.save!
          [service.send_message(recipient_phone, msg), msg.reload.status, msg.external_error]
        end

        expect(results).to all(eq([nil, 'failed', 'WhatsApp media upload failed (HTTP 400)']))
        expect(received_paths.length).to eq(2)
        expect(received_paths).to all(include('/media'))
        expect(log_lines.join("\n")).not_to include('Failed to record authorization error')
      ensure
        ENV['WHATSAPP_CLOUD_BASE_URL'] = original_base_url
        WebMock.disable_net_connect!(allow_localhost: true)
        server_thread.join(2)
        server.close unless server.closed?
      end
    end

    it 'handles real /media HTTP 400 malformed UTF-8 and lone surrogate JSON payloads without raising ArgumentError' do
      server = TCPServer.new('127.0.0.1', 0)
      received_paths = []
      cases = [
        ["{\"error\":{\"code\":\"bad\xFFcode\"}}".b, 'WhatsApp media upload failed (HTTP 400)'],
        ['{"error":{"code":"bad\uDFFFcode"}}'.b, 'WhatsApp media upload failed (HTTP 400)'],
        ["{\"error\":{\"code\":131053,\"error_subcode\":\"sub\xFF\"}}".b, 'WhatsApp media upload failed (HTTP 400)'],
        ["{\"error\":{\"code\":131053,\"message\":\"bad\xFFmsg\",\"error_data\":{\"details\":\"det\\uDFFFval\"}}}".b, 'badmsg'],
        ["{\"error\":{\"code\":131053,\"message\":\"\\uDFFF\",\"error_data\":{\"details\":\"detail\xFFok\"}}}".b, 'detailok']
      ]
      server_thread = Thread.new do
        cases.map(&:first).each do |payload|
          client = server.accept
          received_paths << client.gets.to_s.split[1].split('?').first
          client.readpartial(8192)
          header = "HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\n" \
                   "Content-Length: #{payload.bytesize}\r\nConnection: close\r\n\r\n".b
          client.write(header + payload)
          client.close
        end
      end

      log_lines = []
      allow(Rails.logger).to receive(:error) { |line| log_lines << line }
      original_base_url = ENV.fetch('WHATSAPP_CLOUD_BASE_URL', nil)
      before_tmp = Dir.glob(File.join(Dir.tmpdir, 'ActiveStorage-*'))
      WebMock.allow_net_connect!(net_http_connect_on_start: true)
      begin
        ENV['WHATSAPP_CLOUD_BASE_URL'] = "http://127.0.0.1:#{server.addr[1]}"
        results = Array.new(cases.length) do
          msg = create(:message, conversation: conversation, message_type: :outgoing, content: '', inbox: whatsapp_channel.inbox, source_id: nil)
          attachment = msg.attachments.new(account_id: msg.account_id, file_type: :audio)
          attachment.file.attach(io: StringIO.new(ogg_opus_bytes), filename: 'voice.ogg', content_type: 'audio/ogg')
          attachment.save!
          [service.send_message(recipient_phone, msg), msg.reload.status, msg.external_error, msg.external_error.valid_encoding?]
        end

        expect(results).to eq(cases.map { |_, expected_error| [nil, 'failed', expected_error, true] })
        expect(received_paths).to eq(Array.new(cases.length, "/#{api_version}/123456789/media"))
        expect(Dir.glob(File.join(Dir.tmpdir, 'ActiveStorage-*')) - before_tmp).to be_empty
        expect(log_lines).to all(satisfy(&:valid_encoding?))
        expect(log_lines.join("\n")).not_to include('Failed to record authorization error')
      ensure
        ENV['WHATSAPP_CLOUD_BASE_URL'] = original_base_url
        WebMock.disable_net_connect!(allow_localhost: true)
        server_thread.join(2)
        server.close unless server.closed?
      end
    end

    it 'masks a known channel token placed at offset 485 in /media error.code before log truncation' do
      server = TCPServer.new('127.0.0.1', 0)
      received_paths = []
      payload = { error: { code: "#{'a' * 485}#{channel_token}" } }.to_json
      server_thread = Thread.new do
        client = server.accept
        received_paths << client.gets.to_s.split[1]
        client.readpartial(8192)
        client.write("HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\n" \
                     "Content-Length: #{payload.bytesize}\r\nConnection: close\r\n\r\n#{payload}")
        client.close
      end

      log_lines = []
      allow(Rails.logger).to receive(:error) { |line| log_lines << line }
      original_base_url = ENV.fetch('WHATSAPP_CLOUD_BASE_URL', nil)
      WebMock.allow_net_connect!(net_http_connect_on_start: true)
      begin
        ENV['WHATSAPP_CLOUD_BASE_URL'] = "http://127.0.0.1:#{server.addr[1]}"
        attach_audio(io: StringIO.new(ogg_opus_bytes), filename: 'voice.ogg', content_type: 'audio/ogg')

        expect(service.send_message(recipient_phone, message)).to be_nil
        expect(message.reload).to have_attributes(
          status: 'failed',
          external_error: 'WhatsApp media upload failed (HTTP 400)'
        )
        expect(received_paths.map { |req_path| req_path.split('?').first }).to eq(["/#{api_version}/123456789/media"])
        combined_log = log_lines.join("\n")
        expect(combined_log).to include('[FILTERED]')
        expect(combined_log).not_to include(channel_token, channel_token[0, 15], channel_token[0, 6])
      ensure
        ENV['WHATSAPP_CLOUD_BASE_URL'] = original_base_url
        WebMock.disable_net_connect!(allow_localhost: true)
        server_thread.join(2)
        server.close unless server.closed?
      end
    end

    it 'preserves transient retry scheduling (60s/60s/15s) on /media and still fails on a subsequent 502 HTML retry' do
      allow(Rails.logger).to receive(:warn)
      allow(Rails.logger).to receive(:error)

      [
        [130_429, 60.seconds],
        [131_056, 60.seconds],
        [131_016, 15.seconds]
      ].each do |code, expected_delay|
        msg = create(:message, conversation: conversation, message_type: :outgoing, content: '', inbox: whatsapp_channel.inbox, source_id: nil)
        attachment = msg.attachments.new(account_id: msg.account_id, file_type: :audio)
        attachment.file.attach(io: StringIO.new(ogg_opus_bytes), filename: 'voice.ogg', content_type: 'audio/ogg')
        attachment.save!

        stub_request(:post, media_url).to_return(
          status: 400,
          body: { error: { code: code, message: 'Temporary failure' } }.to_json,
          headers: response_headers
        )

        scheduled_job = instance_double(ActiveJob::ConfiguredJob, perform_later: true)
        expect(SendReplyJob).to receive(:set).with(wait: expected_delay).and_return(scheduled_job)

        expect(service.send_message(recipient_phone, msg)).to be_nil
        expect(a_request(:post, messages_url)).not_to have_been_made
        expect(msg.reload.status).to eq('sent')
        expect(described_class.transient_send_retry_scheduled?(msg)).to be(true)
      end

      # Verify a retry attempt with stale retry metadata still marks failed on non-retryable 502 HTML
      stale_retry_msg = create(
        :message,
        conversation: conversation,
        message_type: :outgoing,
        content: '',
        inbox: whatsapp_channel.inbox,
        source_id: nil,
        content_attributes: {
          described_class::TRANSIENT_SEND_RETRY_COUNT_KEY => 1,
          described_class::TRANSIENT_SEND_RETRY_NEXT_AT_KEY => 1.minute.ago.iso8601
        }
      )
      attachment = stale_retry_msg.attachments.new(account_id: stale_retry_msg.account_id, file_type: :audio)
      attachment.file.attach(io: StringIO.new(ogg_opus_bytes), filename: 'voice.ogg', content_type: 'audio/ogg')
      attachment.save!

      stub_request(:post, media_url).to_return(status: 502, body: '<html>Bad Gateway</html>', headers: { 'Content-Type' => 'text/html' })

      expect(service.send_message(recipient_phone, stale_retry_msg)).to be_nil
      expect(stale_retry_msg.reload).to have_attributes(
        status: 'failed',
        external_error: 'WhatsApp media upload failed (HTTP 502)'
      )
    end
  end

  describe 'defensive error_message parsing on normal text /messages responses' do
    it 'never raises TypeError or NoMethodError for malformed error or error_data shapes' do
      allow(Rails.logger).to receive(:error)

      cases = [
        [{ error: { code: 131_053, message: '', error_data: 'plain string' } }, 'failed', 'plain string'],
        [{ error: { code: 131_053, message: '', error_data: ['a'] } }, 'sent', nil],
        [{ error: '' }, 'sent', nil],
        [{ error: nil }, 'sent', nil],
        [{ error: 'bad request' }, 'failed', 'bad request'],
        [{ error: { code: true } }, 'sent', nil],
        [{ error: { code: { nested: 1 }, error_subcode: [] } }, 'sent', nil],
        [{ error: { code: true, message: 'Malformed code error' } }, 'failed', 'Malformed code error']
      ]

      cases.each do |payload, expected_status, expected_error|
        msg = create(:message, conversation: conversation, message_type: :outgoing, content: 'hello', inbox: whatsapp_channel.inbox, source_id: nil)
        stub_request(:post, messages_url).to_return(status: 400, body: payload.to_json, headers: response_headers)

        expect { expect(service.send_message(recipient_phone, msg)).to be_nil }.not_to raise_error
        expect(msg.reload).to have_attributes(status: expected_status, external_error: expected_error)
      end
    end
  end

  describe '131053 error_data logging on /messages responses' do
    it 'logs non-sensitive code, subcode, type, message, and error_data details without leaking tokens or phone numbers' do
      message.update!(content: 'hello')
      error_body = {
        error: {
          message: "Media upload error for +77015550101 using Bearer #{channel_token}",
          type: 'OAuthException',
          code: 131_053,
          error_subcode: 2_494_055,
          error_data: {
            details: "Audio file uploaded with mimetype as audio/opus for 77015550101 api_key=#{channel_token}"
          }
        }
      }
      stub_request(:post, messages_url).to_return(status: 400, body: error_body.to_json, headers: response_headers)

      log_lines = []
      allow(Rails.logger).to receive(:error) { |line| log_lines << line }

      expect(service.send_message(recipient_phone, message)).to be_nil
      combined_log = log_lines.join("\n")
      expect(combined_log).to include('code=131053')
      expect(combined_log).to include('error_subcode=2494055')
      expect(combined_log).to include('type="OAuthException"')
      expect(combined_log).to include('Audio file uploaded with mimetype as audio/opus')
      expect(combined_log).not_to include(channel_token, '+77015550101', '77015550101')
    end
  end
end

require 'rails_helper'

describe Whatsapp::CloudErrorLogFormatter do
  let(:channel_token) { 'EAAB-webhook-secret-token-996' }
  let(:channel_phone) { '+77015550188' }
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

  describe '.format' do
    it 'formats non-sensitive Meta error metadata including error_data details while redacting secrets and phones' do
      formatted = described_class.format(
        error: {
          code: 131_053,
          error_subcode: 2_494_055,
          type: 'OAuthException',
          title: 'Media upload error',
          message: "Failed for +77015550101 Bearer #{channel_token}",
          error_data: {
            details: "Unsupported Audio mime type audio/opus for 77015550101 (#{channel_phone})"
          }
        },
        channel: whatsapp_channel,
        context: { event: 'api_error', message_id: 42 }
      )

      expect(formatted).to include(
        '[WHATSAPP_CLOUD] api_error message_id=42',
        'code=131053',
        'error_subcode=2494055',
        'type="OAuthException"',
        'title="Media upload error"',
        'Unsupported Audio mime type audio/opus'
      )
      expect(formatted).not_to include(channel_token, '+77015550101', '77015550101', channel_phone)
    end

    it 'safely handles string, array, and nil error_data without raising' do
      string_formatted = described_class.format(
        error: { code: 131_053, message: '', error_data: "bad mime for #{channel_phone} Bearer #{channel_token}" },
        channel: whatsapp_channel
      )
      expect(string_formatted).to include('code=131053', 'details="bad mime for [FILTERED_PHONE]')
      expect(string_formatted).not_to include(channel_phone, channel_token)

      array_formatted = described_class.format(
        error: { code: 131_053, message: '', error_data: ['a'] },
        channel: whatsapp_channel
      )
      expect(array_formatted).to include('code=131053')
      expect(array_formatted).not_to include('details=')
    end

    it 'sanitizes string and non-numeric code and error_subcode values to prevent secret and phone leaks' do
      string_formatted = described_class.format(
        error: {
          code: "Bearer #{channel_token} +77015550101",
          error_subcode: "api_key=#{channel_token} #{channel_phone}",
          message: 'Bad request'
        },
        channel: whatsapp_channel,
        context: { event: 'api_error', message_id: 99 }
      )

      expect(string_formatted).to include('[WHATSAPP_CLOUD] api_error message_id=99', '[FILTERED]', '[FILTERED_PHONE]')
      expect(string_formatted).not_to include(channel_token, '+77015550101', channel_phone)

      structured_formatted = described_class.format(
        error: {
          code: { 'access_token' => channel_token, 'nested' => "+77015550101 Bearer #{channel_token}" },
          error_subcode: [true, channel_token, channel_phone]
        },
        channel: whatsapp_channel
      )

      expect(structured_formatted).to include('code=', 'error_subcode=')
      expect(structured_formatted).not_to include(channel_token, '+77015550101', channel_phone)
    end

    it 'handles raw 0xFF bytes in UTF-8 and ASCII-8BIT error fields and fallback bodies without raising' do
      utf8_formatted = described_class.format(
        error: {
          code: "bad\xFFcode".dup.force_encoding(Encoding::UTF_8),
          error_subcode: "sub\xFFcode".b,
          message: "err\xFF Bearer #{channel_token}".force_encoding(Encoding::UTF_8),
          error_data: { details: "detail\xFF #{channel_phone}".b }
        },
        channel: whatsapp_channel,
        context: { event: 'api_error', message_id: 101 }
      )
      fallback = described_class.format_fallback("raw\xFF Bearer #{channel_token}".b, channel: whatsapp_channel)

      expect(utf8_formatted.valid_encoding?).to be(true)
      expect(utf8_formatted).to include('code="badcode"', 'error_subcode="subcode"', '[FILTERED]', '[FILTERED_PHONE]')
      expect(utf8_formatted).not_to include(channel_token, channel_phone)
      expect(fallback.valid_encoding?).to be(true)
      expect(fallback).to include('body="raw Bearer [FILTERED]"')
      expect(fallback).not_to include(channel_token)
    end

    it 'handles JSON-decoded lone surrogates without raising' do
      surrogate_json = %q({"error":{"code":"sur\uDFFFcode","error_subcode":"sub\uDFFF","message":"msg\uDFFF","error_data":{"details":"det\uDFFF"}}})
      surrogate_payload = JSON.parse(surrogate_json)

      surrogate_formatted = described_class.format(
        error: surrogate_payload['error'],
        channel: whatsapp_channel,
        context: { event: 'api_error', message_id: 102 }
      )

      expect(surrogate_formatted.valid_encoding?).to be(true)
      expect(surrogate_formatted).to include('code="surcode"', 'error_subcode="sub"', 'message="msg"', 'details="det"')
    end

    it 'masks tokens and phones straddling the 500-character truncation boundary without leaking any prefix' do
      formatted = described_class.format(
        error: { code: "#{'a' * 485}#{channel_token}", message: "#{'b' * 485}Bearer #{channel_token}" },
        channel: whatsapp_channel,
        context: { event: 'api_error', message_id: 103 }
      )
      sanitized_phone = described_class.sanitize_text("#{'c' * 495}+77015550101", channel: whatsapp_channel)

      expect(formatted).not_to include(channel_token, channel_token[0, 15], channel_token[0, 6])
      expect(formatted).to include('[FILTERED]')
      expect(sanitized_phone.length).to eq(500)
      expect(sanitized_phone).not_to include('7701555', '+7701')
    end
  end

  describe '.parse_error_code' do
    it 'accepts integers and digit-only strings and returns nil for other types' do
      expect(described_class.parse_error_code(131_053)).to eq(131_053)
      expect(described_class.parse_error_code('131016')).to eq(131_016)

      lone_surrogate = JSON.parse(%q({"code":"131016\uDFFF"}))['code']
      invalid_codes = [
        true, false, {}, { 'nested' => 1 }, [], nil, '', 'abc', '131016abc', 131_016.5,
        "bad\xFFcode".dup.force_encoding(Encoding::UTF_8),
        "190\xFF".dup.force_encoding(Encoding::UTF_8),
        "190\xFF".b,
        lone_surrogate
      ]
      invalid_codes.each do |invalid_code|
        expect(described_class.parse_error_code(invalid_code)).to be_nil
      end
    end
  end

  describe '.extract_error_object' do
    it 'returns empty hash for non-hash payloads and non-hash error values' do
      invalid_payloads = [
        nil,
        '<html>502</html>',
        { 'error' => nil },
        { 'error' => '' },
        { 'error' => 'plain error' },
        { 'error' => ['a'] }
      ]

      expect(invalid_payloads.map { |payload| described_class.extract_error_object(payload) })
        .to all(eq({}))
    end
  end

  describe '.extract_error_message' do
    it 'returns nil for blank or non-string error payloads and extracts safe string details' do
      cases = [
        [nil, nil],
        ['<html>502</html>', nil],
        [{ 'error' => nil }, nil],
        [{ 'error' => '' }, nil],
        [{ 'error' => '   ' }, nil],
        [{ 'error' => 'plain error' }, 'plain error'],
        [{ 'error' => ['a'] }, nil],
        [{ 'error' => { 'code' => 131_053, 'error_data' => nil } }, nil],
        [{ 'error' => { 'code' => 131_053, 'message' => '', 'error_data' => 'plain detail' } }, 'plain detail'],
        [{ 'error' => { 'code' => 131_053, 'message' => '', 'error_data' => ['a'] } }, nil],
        [{ 'error' => { 'code' => 131_053, 'message' => '', 'error_data' => { 'details' => 'nested' } } }, 'nested']
      ]

      results = cases.map { |payload, _expected| described_class.extract_error_message(payload) }
      expect(results).to eq(cases.map(&:last))
    end

    it 'normalizes invalid UTF-8 and lone surrogates in message and error_data to valid UTF-8 strings' do
      surrogate = JSON.parse(%q({"error":{"message":"\uDFFF","error_data":{"details":"det\uDFFFok"}}}))
      raw_msg = { 'error' => { 'message' => "bad\xFFmsg".dup.force_encoding(Encoding::UTF_8) } }
      raw_binary = { 'error' => { 'message' => "bin\xFFmsg".b } }

      expect(described_class.extract_error_message(surrogate)).to eq('detok')
      expect(described_class.extract_error_message(raw_msg)).to eq('badmsg')
      expect(described_class.extract_error_message(raw_binary)).to eq('binmsg')
      expect(described_class.extract_error_message(raw_msg).valid_encoding?).to be(true)
    end
  end

  describe 'IncomingMessageWhatsappCloudService failed status webhook logging' do
    let(:conversation) { create(:conversation, inbox: whatsapp_channel.inbox) }
    let!(:message) do
      create(:message, conversation: conversation, inbox: whatsapp_channel.inbox, message_type: :outgoing, source_id: 'wamid.failed.131053')
    end

    it 'logs 131053 error_data details without leaking recipient_id or channel secrets' do
      params = {
        entry: [
          {
            changes: [
              {
                value: {
                  statuses: [
                    {
                      id: 'wamid.failed.131053',
                      status: 'failed',
                      recipient_id: '77015550101',
                      errors: [
                        {
                          code: 131_053,
                          title: 'Media upload error',
                          message: 'Media upload error',
                          error_data: {
                            details: "Audio file uploaded with mimetype as audio/opus for 77015550101 Bearer #{channel_token}"
                          }
                        }
                      ]
                    }
                  ]
                }
              }
            ]
          }
        ]
      }.with_indifferent_access

      log_lines = []
      allow(Rails.logger).to receive(:warn) { |line| log_lines << line }

      Whatsapp::IncomingMessageWhatsappCloudService.new(inbox: whatsapp_channel.inbox, params: params).perform

      expect(message.reload).to have_attributes(status: 'failed', external_error: '131053: Media upload error')
      combined_log = log_lines.join("\n")
      expect(combined_log).to include('delivery_status_failed', 'code=131053', 'Audio file uploaded with mimetype as audio/opus')
      expect(combined_log).not_to include('77015550101', channel_token, channel_phone)
    end
  end
end

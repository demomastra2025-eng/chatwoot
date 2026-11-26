class Whatsapp::CloudErrorLogFormatter
  INTERNATIONAL_PHONE_PATTERN = /(?<!\w)\+\d[\d\s().-]{6,18}\d(?!\w)/
  BARE_PHONE_PATTERN = /(?<!\d)\d{10,15}(?!\d)/
  MAX_TEXT_LENGTH = 500

  class << self
    def format(error:, channel:, context: {})
      fields = extract_error_fields(error)
      return nil if fields.empty?

      parts = ['[WHATSAPP_CLOUD]', context[:event].presence || 'api_error']
      append_context_parts(parts, context)
      append_error_parts(parts, fields, channel: channel)
      parts.join(' ')
    end

    def format_fallback(raw_body, channel:, context: {})
      parts = ['[WHATSAPP_CLOUD]', context[:event].presence || 'api_error']
      append_context_parts(parts, context)
      parts << "body=#{sanitize_text(raw_body, channel: channel).inspect}"
      parts.join(' ')
    end

    def extract_error_object(payload)
      return {} unless payload.is_a?(Hash)

      if payload.key?('error') || payload.key?(:error)
        raw_error = payload.key?('error') ? payload['error'] : payload[:error]
        return raw_error.is_a?(Hash) ? raw_error.stringify_keys : {}
      end

      Channel::Whatsapp.normalize_provider_error(payload)
    end

    def extract_error_message(payload)
      return nil unless payload.is_a?(Hash)

      if payload.key?('error') || payload.key?(:error)
        raw_error = payload.key?('error') ? payload['error'] : payload[:error]
        return non_blank_string(raw_error) unless raw_error.is_a?(Hash)

        error = raw_error.stringify_keys
      else
        error = Channel::Whatsapp.normalize_provider_error(payload)
      end

      non_blank_string(error['message']) || extract_error_details(error['error_data'])
    end

    def extract_error_details(error_data)
      if error_data.is_a?(Hash)
        details = error_data.key?('details') ? error_data['details'] : error_data[:details]
        non_blank_string(details)
      else
        non_blank_string(error_data)
      end
    end

    def parse_error_code(value)
      return value if value.is_a?(Integer)
      return value.to_i if value.is_a?(String) && value.match?(/\A\d+\z/)

      nil
    end

    def sanitize_text(value, channel: nil)
      secrets = channel ? Meta::CredentialDataSanitizer.channel_secrets(channel) : []
      prepared = value.is_a?(Hash) || value.is_a?(Array) ? Meta::CredentialDataSanitizer.sanitize(value, secrets: secrets) : value
      text = prepared.to_s.tr("\r\n", ' ').strip.first(MAX_TEXT_LENGTH)
      sanitized = Meta::CredentialDataSanitizer.sanitize(text, secrets: secrets)
      redact_phone_numbers(sanitized, channel: channel)
    end

    private

    def non_blank_string(value)
      value.presence if value.is_a?(String)
    end

    def extract_error_fields(error)
      return {} unless error.is_a?(Hash)

      normalized = error.deep_stringify_keys
      details = extract_error_details(normalized['error_data'])

      {
        code: normalized['code'].presence,
        error_subcode: normalized['error_subcode'].presence,
        type: normalized['type'].presence,
        title: normalized['title'].presence,
        message: normalized['message'].presence,
        details: details
      }.compact
    end

    def append_context_parts(parts, context)
      context.each do |key, value|
        next if key.to_sym == :event || value.blank?

        parts << "#{key}=#{value}"
      end
    end

    def append_error_parts(parts, fields, channel:)
      %i[code error_subcode].each do |field|
        next if fields[field].blank?

        parts << "#{field}=#{format_error_code_field(fields[field], channel: channel)}"
      end

      %i[type title message details].each do |field|
        next if fields[field].blank?

        parts << "#{field}=#{sanitize_text(fields[field], channel: channel).inspect}"
      end
    end

    def format_error_code_field(value, channel:)
      sanitized = sanitize_text(value, channel: channel)
      sanitized.match?(/\A\d+\z/) ? sanitized : sanitized.inspect
    end

    def redact_phone_numbers(text, channel: nil)
      redacted = redact_channel_phone(text, channel)
      redacted.gsub(INTERNATIONAL_PHONE_PATTERN, '[FILTERED_PHONE]')
              .gsub(BARE_PHONE_PATTERN, '[FILTERED_PHONE]')
    end

    def redact_channel_phone(text, channel)
      phone = channel&.try(:phone_number).to_s.strip
      return text if phone.blank?

      digits = phone.delete('^0-9')
      candidates = [phone, (digits if digits.length >= 7)].compact.uniq
      candidates.reduce(text) { |acc, candidate| acc.gsub(candidate, '[FILTERED_PHONE]') }
    end
  end
end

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

    def sanitize_text(value, channel: nil)
      text = value.to_s.tr("\r\n", ' ').strip.first(MAX_TEXT_LENGTH)
      secrets = channel ? Meta::CredentialDataSanitizer.channel_secrets(channel) : []
      sanitized = Meta::CredentialDataSanitizer.sanitize(text, secrets: secrets)
      redact_phone_numbers(sanitized, channel: channel)
    end

    private

    def extract_error_fields(error)
      return {} unless error.is_a?(Hash)

      normalized = error.deep_stringify_keys
      error_data = normalized['error_data']
      details = error_data.is_a?(Hash) ? error_data['details'] : nil

      {
        code: normalized['code'].presence,
        error_subcode: normalized['error_subcode'].presence,
        type: normalized['type'].presence,
        title: normalized['title'].presence,
        message: normalized['message'].presence,
        details: details.presence
      }.compact
    end

    def append_context_parts(parts, context)
      context.each do |key, value|
        next if key.to_sym == :event || value.blank?

        parts << "#{key}=#{value}"
      end
    end

    def append_error_parts(parts, fields, channel:)
      parts << "code=#{fields[:code]}" if fields[:code].present?
      parts << "error_subcode=#{fields[:error_subcode]}" if fields[:error_subcode].present?

      %i[type title message details].each do |field|
        next if fields[field].blank?

        parts << "#{field}=#{sanitize_text(fields[field], channel: channel).inspect}"
      end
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

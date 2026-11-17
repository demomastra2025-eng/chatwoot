class Contacts::PhoneNumberNormalizer
  E164_PATTERN = /\A\+[1-9]\d{6,14}\z/

  class << self
    def normalize(raw_value, default_country: nil)
      value = phone_token(raw_value)
      return nil if value.blank? || value.match?(/[a-z]/i)

      return value if value.match?(E164_PATTERN)

      digits = value.gsub(/\D/, '')
      return nil unless (7..18).cover?(digits.length)
      return parse_e164("+#{digits}") if value.start_with?('+')

      international = digits.match(/\A(?:00|810)([1-9]\d{6,14})\z/)
      return parse_e164("+#{international[1]}") if international

      normalize_national(digits, default_country)
    rescue StandardError
      nil
    end

    private

    def phone_token(raw_value)
      value = raw_value.to_s.strip
      token = value[/<(?:sips?|tel):([^@;>?]+)[^>]*>/i, 1] || value[/\A(?:sips?|tel):([^@;>?]+)/i, 1] || value
      token.sub(/\A%2b/i, '+').strip
    end

    def normalize_national(digits, country)
      if digits.length == 11 && %w[KZ RU].include?(country.to_s.upcase)
        return parse_e164("+7#{digits[1..]}") if digits.start_with?('8')
        return parse_e164("+#{digits}") if digits.start_with?('7')
      end
      national = parse_e164(digits, country) if country.present?
      national || parse_bare_international(digits)
    end

    def parse_bare_international(digits)
      return nil if digits.start_with?('8') || !digits.match?(/\A[1-9]\d{10,14}\z/)

      parse_e164("+#{digits}")
    end

    def parse_number(value, country)
      country.present? ? TelephoneNumber.parse(value, country.to_s.downcase.to_sym) : TelephoneNumber.parse(value)
    end

    def parse_e164(value, country = nil)
      return nil if country.blank? && !value.match?(E164_PATTERN)

      return value if value.match?(/\A\+7\d{10}\z/)

      parsed = parse_number(value, country)
      return nil unless parsed&.valid?

      normalized = parsed.international_number.to_s.gsub(/[^\d+]/, '')
      normalized if normalized.match?(E164_PATTERN)
    end
  end
end

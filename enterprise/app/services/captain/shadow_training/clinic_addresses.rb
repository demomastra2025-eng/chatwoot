# frozen_string_literal: true

module Captain::ShadowTraining::ClinicAddresses
  PII = Llm::PiiSessionPseudonymizer
  BRANCHES = Captain::Conversation::ClinicBranchDirectory
  LABEL = /(?<![[:alpha:]])(?:адрес\p{L}*|мекенжай\p{L}*|ул\.?|проспект\p{L}*|көшесі|даңғылы|address)\s*[:«"]?\s*\z/i
  FIELD_LABEL = /(?<!\p{L})(?:адрес(?:[[:blank:]]+(?:пациента|проживания))?|мекенжай|address)[[:blank:]]*:[[:blank:]]*/i
  HOUSE_AND_UNITS = %r{\d+[\p{L}\d/-]*(?!\d|\.\d)(?:,?[[:blank:]]*#{BRANCHES::UNIT_MARKER})*}i
  HOUSE_SUFFIX = /\A[,[:blank:]]*(?:д\.\s*|дом\s+)?#{HOUSE_AND_UNITS}/i
  SPANS = Regexp.union(
    BRANCHES::RESIDENTIAL_ADDRESS_SPAN, BRANCHES::EN_STREET_ADDRESS_SPAN,
    BRANCHES::KK_STREET_ADDRESS_SPAN, BRANCHES::BARE_RESIDENTIAL_UNIT_SPAN,
    /#{FIELD_LABEL}[^\[\].!?\n;]{0,100}?#{HOUSE_AND_UNITS}/i
  )

  def self.mask(text)
    text.gsub(SPANS) do |span|
      address = span.sub(FIELD_LABEL, '')
      verified?(address) ? span : PII::REDACTED_PLACEHOLDER
    end
  end

  def self.verified_fragment?(value, suffix)
    address = "#{value}#{suffix[HOUSE_SUFFIX]}"
    address.match?(/\d/) && verified?(address)
  end

  def self.verified?(value)
    label = address_words(value)
    label.present? && PII.verified_clinic_labels.fetch(:addresses, []).any? do |address|
      " #{address_words(address)} ".include?(" #{label} ")
    end
  end

  def self.address_words(text)
    Scheduling::SearchText.normalize(text, max_length: nil).scan(%r{[[:alnum:]]+(?:[/-][[:alnum:]]+)*}).join(' ')
  end

  private_class_method :verified?, :address_words
end

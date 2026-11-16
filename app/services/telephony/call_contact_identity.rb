# frozen_string_literal: true

require 'digest'

# Unknown callers belong to a call, never to a shared "unknown" patient.
class Telephony::CallContactIdentity
  attr_reader :phone_number, :source_id

  def initialize(number:, inbox_id:, call_ref:)
    @phone_number = Contacts::PhoneNumberNormalizer.normalize(number) ||
                    Contacts::PhoneNumberNormalizer.normalize(number, default_country: 'KZ')
    @source_id = phone_number || "voice-anonymous:#{Digest::SHA256.hexdigest([inbox_id, call_ref].join(':'))}"
  end

  def contact!(account)
    identity = phone_number ? { phone_number: phone_number } : { identifier: source_id }
    account.contacts.find_or_create_by!(identity) do |record|
      record.name = phone_number if phone_number.present? && record.name.blank?
    end
  end
end

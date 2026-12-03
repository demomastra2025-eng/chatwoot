# frozen_string_literal: true

require 'digest'

# Unknown callers belong to a call, never to a shared "unknown" patient.
class Telephony::CallContactIdentity
  attr_reader :phone_number, :source_id

  def self.dialable_caller?(call_session)
    return false if call_session.blank?
    return true if Telephony::NumberBinding.normalize_phone_number(call_session.from_number).present?

    contact = call_session.contact || call_session.conversation&.contact
    Telephony::NumberBinding.normalize_phone_number(contact&.phone_number).present?
  end

  def initialize(number:, inbox_id:, call_ref:, call_group_ref: nil)
    @inbox_id = inbox_id
    @phone_number = Telephony::NumberBinding.normalize_phone_number(number)
    @source_id = phone_number || "voice-anonymous:#{Digest::SHA256.hexdigest([inbox_id, call_group_ref.presence || call_ref].join(':'))}"
  end

  def contact!(account)
    unless phone_number
      return account.contacts.joins(:contact_inboxes).find_by(contact_inboxes: { inbox_id: @inbox_id, source_id: source_id }) ||
             account.contacts.create!
    end

    existing = Contacts::PhoneLookup.find_owner_contact(account, phone_number, default_country: 'KZ')
    return existing if existing

    account.contacts.find_or_create_by!(phone_number: phone_number) do |record|
      record.name = phone_number if phone_number.present? && record.name.blank?
    end
  end
end

# frozen_string_literal: true

# Shared by live caller-ID enrichment and the explicit post-release backfill.
class Telephony::AnonymousCallContactRepairService
  def initialize(call_session:)
    @call_session = call_session
  end

  def perform
    call_session.with_lock do
      conversation = call_session.conversation
      next false unless conversation && call_session.tenant_links_match?(call_session.account)

      old_inbox = conversation.contact_inbox
      old_contact = conversation.contact
      next false unless old_inbox&.source_id.to_s.start_with?('voice-anonymous:')

      field = call_session.direction == 'outbound' ? :to_number : :from_number
      number = Telephony::NumberBinding.normalize_phone_number(call_session.public_send(field))
      next false unless number

      rebind!(conversation, old_inbox, old_contact, field, number)
      true
    end
  end

  private

  attr_reader :call_session

  def rebind!(conversation, old_inbox, old_contact, field, number)
    contact = resolve_contact(number)
    contact_inbox = ContactInbox.create_or_find_by!(inbox_id: conversation.inbox_id, source_id: number) do |record|
      record.contact = contact
    end
    raise ActiveRecord::RecordInvalid, contact_inbox unless contact_inbox.contact_id == contact.id

    call_session.update!(field => number, :contact => contact)
    conversation.update!(contact: contact, contact_inbox: contact_inbox,
                         additional_attributes: conversation.additional_attributes.to_h.merge(field.to_s => number))
    repair_messages!(conversation, old_contact, contact, field, number)
    Conversations::CommunicationThreadResolver.new(conversation: conversation, enforce_single_open_dialog: false).perform
    remove_empty_inbox!(old_inbox)
    remove_empty_contact!(old_contact)
  end

  def remove_empty_inbox!(inbox)
    return if inbox.conversations.exists? || CommunicationThreadConversation.exists?(contact_inbox_id: inbox.id)

    inbox.destroy!
  end

  def resolve_contact(number)
    Contacts::PhoneLookup.find_owner_contact(call_session.account, number, default_country: 'KZ') ||
      call_session.account.contacts.find_or_create_by!(phone_number: number)
  end

  def repair_messages!(conversation, old_contact, contact, field, number)
    conversation.messages.find_each do |message|
      attrs = message.content_attributes.to_h.deep_dup
      updates = {}
      if attrs['data'].is_a?(Hash) && attrs['data'].key?(field.to_s)
        attrs['data'][field.to_s] = number
        updates[:content_attributes] = attrs
      end
      updates[:sender] = contact if message.sender == old_contact
      message.update!(updates) if updates.present?
    end
  end

  def remove_empty_contact!(contact)
    contact.with_lock do
      next if contact.attributes.values_at('name', 'phone_number', 'email', 'identifier').any?(&:present?)
      next if Telephony::CallSession.exists?(contact_id: contact.id)
      next if Contact.reflect_on_all_associations(:has_many).any? { |association| contact.public_send(association.name).exists? }

      contact.destroy!
    end
  end
end

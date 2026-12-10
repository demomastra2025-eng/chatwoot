# frozen_string_literal: true

class Captain::Memory::ProfileAccess
  class << self
    def valid_conversation_contact?(conversation:, contact: conversation&.contact, account: conversation&.account)
      return false unless basic_links_match?(conversation: conversation, contact: contact, account: account)

      inbox = conversation.inbox
      return false if inbox.blank? || inbox.account_id != conversation.account_id

      contact_inbox = conversation.contact_inbox
      contact_inbox.blank? || (contact_inbox.contact_id == contact.id && contact_inbox.inbox_id == inbox.id)
    end

    def valid_scope_context?(contact:, account: nil, conversation: nil)
      return false if contact.blank?
      return false if account.present? && contact.account_id != account.id
      return true if conversation.blank?

      valid_conversation_contact?(conversation: conversation, contact: contact, account: account || conversation.account)
    end

    def filter_visible_facts(candidates, contact:, user: nil, account: nil)
      return {} if candidates.empty?

      live_messages = fetch_live_source_messages(contact, candidates)
      verified = candidates.select { |_key, entry| entry['source_message_id'].blank? || live_messages.key?(entry['source_message_id']) }
      filter_facts_for_user(verified, contact: contact, live_messages: live_messages, user: user, account: account)
    end

    def ingestible_message?(msg, contact:, as_of: nil, cutoff_message_id: nil)
      return false unless msg.respond_to?(:incoming?) && msg.incoming? && msg.content.present?
      return false if Captain::Memory::MessageClassifier.soft_deleted?(msg)
      return false unless message_belongs_to_contact?(msg, contact)

      !message_after_cutoff?(msg, as_of: as_of, cutoff_message_id: cutoff_message_id)
    end

    def message_after_cutoff?(msg, as_of:, cutoff_message_id:)
      return false if as_of.blank? || msg.created_at.blank?
      return true if msg.created_at > as_of
      return false if msg.created_at < as_of || cutoff_message_id.blank?

      msg.id.to_i > cutoff_message_id.to_i
    end

    def normalize_stored_entry(raw)
      return unless raw.is_a?(Hash)

      entry = raw.with_indifferent_access
      value = Captain::Memory::ProfileFactExtractor.clean_value(entry[:value])
      return if value.blank?

      build_stored_entry(entry, value)
    end

    def expired_entry?(entry, now:)
      return entry['category'].to_s == 'temporal' if entry['expires_at'].blank?

      expires_at = Captain::Memory::TimeContext.parse_time(entry['expires_at'])
      expires_at.blank? || expires_at <= now
    end

    def entry_timestamp(entry)
      Captain::Memory::TimeContext.parse_time(entry['source_timestamp'] || entry['updated_at']) if entry.present?
    end

    def older_than_existing?(previous, entry)
      previous_ts = entry_timestamp(previous)
      incoming_ts = Captain::Memory::TimeContext.parse_time(entry[:source_timestamp] || entry[:updated_at])
      return false if previous_ts.blank? || incoming_ts.blank?
      return incoming_ts < previous_ts unless incoming_ts == previous_ts

      prev_id = previous['source_message_id']
      inc_id = entry[:source_message_id]
      prev_id.present? && inc_id.present? && inc_id.to_i < prev_id.to_i
    end

    def after_as_of?(entry, as_of:, cutoff_message_id: nil)
      return false if as_of.blank?

      ts = entry_timestamp(entry)
      return false if ts.blank?
      return ts > as_of unless ts == as_of

      cutoff_message_id.present? && entry['source_message_id'].present? && entry['source_message_id'].to_i > cutoff_message_id.to_i
    end

    private

    def build_stored_entry(entry, value)
      ext = Captain::Memory::ProfileFactExtractor
      {
        'value' => value, 'category' => ext.clean_category(entry[:category]),
        'updated_at' => entry[:updated_at].to_s.presence, 'source_timestamp' => entry[:source_timestamp].to_s.presence,
        'expires_at' => entry[:expires_at].to_s.presence,
        'source' => (ext.clean_source(entry[:source]) if entry[:source].present?),
        'supersedes' => (ext.clean_value(entry[:supersedes]) if entry[:supersedes].present?),
        'source_message_id' => ext.positive_integer(entry[:source_message_id]),
        'source_inbox_id' => ext.positive_integer(entry[:source_inbox_id])
      }.compact
    end

    def basic_links_match?(conversation:, contact:, account:)
      return false if contact.blank? || conversation.blank? || account.blank?

      conversation.account_id == account.id &&
        contact.account_id == conversation.account_id &&
        conversation.contact_id == contact.id
    end

    def message_belongs_to_contact?(msg, contact)
      return false if msg.try(:account_id).present? && msg.account_id != contact.account_id

      conv = msg.try(:conversation)
      conv.blank? || (conv.account_id == contact.account_id && conv.contact_id == contact.id)
    end

    def fetch_live_source_messages(contact, candidates)
      msg_ids = candidates.values.filter_map { |entry| entry['source_message_id'] }.uniq
      return {} if msg_ids.empty?

      Message.where(id: msg_ids, account_id: contact.account_id, private: false)
             .where(Captain::Memory::TimelineScopes::NOT_SOFT_DELETED_SQL)
             .joins(:conversation)
             .where(conversations: { account_id: contact.account_id, contact_id: contact.id })
             .select(:id, :inbox_id, :conversation_id, :content_attributes)
             .each_with_object({}) do |msg, acc|
               acc[msg.id] = msg unless Captain::Memory::MessageClassifier.soft_deleted?(msg)
             end
    end

    def filter_facts_for_user(facts, contact:, live_messages:, user:, account:)
      return facts if user.nil?

      resolved_account = account || contact.account
      return {} if resolved_account.blank?

      scopes = Captain::Memory::TimelineScopes.new(account: resolved_account, contact: contact, user: user)
      return facts if scopes.unrestricted_user?
      return {} unless scopes.operator_has_access?

      inbox_ids = scopes.accessible_inbox_ids
      conv_ids = scopes.contact_conversation_ids
      allow_unlinked = scopes.user_can_view_unlinked_inbox_calls?
      facts.select { |_key, entry| fact_accessible_to_operator?(entry, live_messages, inbox_ids, conv_ids, allow_unlinked: allow_unlinked) }
    end

    def fact_accessible_to_operator?(entry, live_messages, inbox_ids, conv_ids, allow_unlinked:)
      live_msg = entry['source_message_id'].present? ? live_messages[entry['source_message_id']] : nil
      origin_inbox_id = entry['source_inbox_id'] || live_msg&.inbox_id
      return false if origin_inbox_id.blank? || inbox_ids.exclude?(origin_inbox_id)
      return allow_unlinked if live_msg.blank?

      conv_ids.include?(live_msg.conversation_id)
    end
  end
end

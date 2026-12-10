# frozen_string_literal: true

class Captain::Memory::CustomerProfileStore
  SCHEMA_VERSION = 1
  MAX_FACTS = 25
  MAX_VALUE_CHARS = Captain::Memory::ProfileFactExtractor::MAX_VALUE_CHARS
  MAX_PROMPT_CHARS = 900

  FACT_LABELS = {
    'preferred_branch' => 'Предпочитаемый филиал',
    'preferred_doctor' => 'Предпочитаемый врач',
    'preferred_language' => 'Язык общения',
    'allergies' => 'Аллергии',
    'child_name' => 'Имя ребёнка',
    'temporal_intent' => 'Временный запрос'
  }.freeze

  class << self
    def valid_conversation_contact?(conversation:, contact: conversation&.contact, account: conversation&.account)
      Captain::Memory::ProfileAccess.valid_conversation_contact?(conversation: conversation, contact: contact, account: account)
    end

    def read_raw(contact, account: nil)
      return {} unless valid_persisted_contact?(contact, account: account)

      profile = Captain::ContactMemory.where(account_id: contact.account_id, contact_id: contact.id).pick(:profile)
      extract_facts_hash(profile)
    rescue ActiveRecord::StatementInvalid => e
      raise unless e.cause.is_a?(PG::UndefinedTable)

      {}
    end

    def active_facts(contact, now: Time.current, as_of: nil, cutoff_message_id: nil, user: nil, account: nil, conversation: nil) # rubocop:disable Metrics/ParameterLists
      return {} unless Captain::Memory::ProfileAccess.valid_scope_context?(contact: contact, account: account, conversation: conversation)

      candidates = read_candidate_facts(contact, now: now, as_of: as_of, cutoff_message_id: cutoff_message_id, account: account)
      Captain::Memory::ProfileAccess.filter_visible_facts(
        candidates, contact: contact, user: user, account: account || conversation&.account
      )
    end

    def upsert_facts!(contact, facts, now: Time.current, source: 'chat', source_timestamp: nil, # rubocop:disable Metrics/ParameterLists
                      source_message_id: nil, source_inbox_id: nil, account: nil, conversation: nil)
      return {} unless Captain::Memory::ProfileAccess.valid_scope_context?(contact: contact, account: account, conversation: conversation)

      observed_at = Captain::Memory::TimeContext.parse_time(source_timestamp) || now
      entries = Array(facts).filter_map do |fact|
        normalize_input_fact(fact, now: now, source: source, observed_at: observed_at,
                                   source_message_id: source_message_id, source_inbox_id: source_inbox_id)
      end
      return active_facts(contact, now: now, account: account, conversation: conversation) if entries.empty?

      persist_facts!(contact, entries, now: now, account: account)
    end

    def extract_facts_from_text(text, sent_at: Time.current, time_zone: nil)
      Captain::Memory::ProfileFactExtractor.extract(text, sent_at: sent_at, time_zone: time_zone)
    end

    def sync_from_message!(contact, text:, sent_at: Time.current, now: nil, time_zone: nil, source: 'chat', # rubocop:disable Metrics/ParameterLists
                           source_message_id: nil, source_inbox_id: nil, account: nil, conversation: nil)
      return {} if text.blank? || !Captain::Memory::ProfileAccess.valid_scope_context?(contact: contact, account: account, conversation: conversation)

      observed_at = Captain::Memory::TimeContext.parse_time(sent_at) || Time.current
      eval_now = now || observed_at
      facts = extract_facts_from_text(text, sent_at: observed_at, time_zone: time_zone)
      return active_facts(contact, now: eval_now, account: account, conversation: conversation) if facts.empty?

      upsert_facts!(contact, facts, now: eval_now, source: source, source_timestamp: observed_at,
                                    source_message_id: source_message_id, source_inbox_id: source_inbox_id,
                                    account: account, conversation: conversation)
    end

    def sync_from_messages!(contact, messages:, time_zone: nil, now: Time.current, source: 'chat', # rubocop:disable Metrics/ParameterLists
                            account: nil, conversation: nil, as_of: nil, cutoff_message_id: nil)
      return {} unless Captain::Memory::ProfileAccess.valid_scope_context?(contact: contact, account: account, conversation: conversation)

      entries = extract_entries_from_messages(
        messages, contact: contact, time_zone: time_zone, now: now, source: source,
                  as_of: as_of, cutoff_message_id: cutoff_message_id
      )
      return active_facts(contact, now: now, account: account, conversation: conversation) if entries.empty?

      persist_facts!(contact, entries, now: now, account: account)
    end

    def merge_contacts!(account:, base_contact:, mergee_contact:, now: Time.current)
      Captain::ContactMemory.merge_contacts!(account: account, base_contact: base_contact, mergee_contact: mergee_contact, now: now)
    end

    def prompt_lines(contact, now: Time.current, as_of: nil, cutoff_message_id: nil, user: nil, account: nil, conversation: nil) # rubocop:disable Metrics/ParameterLists
      facts = active_facts(contact, now: now, as_of: as_of, cutoff_message_id: cutoff_message_id,
                                    user: user, account: account, conversation: conversation)
      return [] if facts.empty?

      spent = 0
      facts.each_with_object([]) do |(key, entry), lines|
        line = format_fact_line(key, entry)
        break lines if spent + line.length + 1 > MAX_PROMPT_CHARS

        lines << line
        spent += line.length + 1
      end
    end

    def read_candidate_facts(contact, now:, as_of:, cutoff_message_id:, account: nil)
      read_raw(contact, account: account).each_with_object({}) do |(key, raw_entry), acc|
        entry = Captain::Memory::ProfileAccess.normalize_stored_entry(raw_entry)
        next if entry.blank? || Captain::Memory::ProfileAccess.expired_entry?(entry, now: now) ||
                Captain::Memory::ProfileAccess.after_as_of?(entry, as_of: as_of, cutoff_message_id: cutoff_message_id)

        normalized_key = normalize_key(key)
        acc[normalized_key] = entry if normalized_key.present?
      end.sort.to_h
    end

    def persist_facts!(contact, entries, now:, account: nil)
      return {} unless valid_persisted_contact?(contact, account: account)

      Captain::ContactMemory.with_locked_for(contact, now: now) do |memory|
        update_locked_memory!(memory, entries, now: now)
      end
    end

    def apply_superseding_upsert!(current, entry)
      key = entry[:key]
      previous = Captain::Memory::ProfileAccess.normalize_stored_entry(current[key])
      return if Captain::Memory::ProfileAccess.older_than_existing?(previous, entry)

      record = {
        'value' => entry[:value], 'category' => entry[:category], 'updated_at' => entry[:updated_at],
        'source_timestamp' => entry[:source_timestamp], 'source' => entry[:source], 'expires_at' => entry[:expires_at],
        'source_message_id' => entry[:source_message_id], 'source_inbox_id' => entry[:source_inbox_id]
      }.compact
      record['supersedes'] = previous['value'] if previous.present? && previous['value'] != entry[:value]
      current[key] = record
    end

    def extract_entries_from_messages(messages, contact:, time_zone:, now:, source:, as_of: nil, cutoff_message_id: nil) # rubocop:disable Metrics/ParameterLists
      eligible = ingestible_messages(messages, contact: contact, as_of: as_of, cutoff_message_id: cutoff_message_id)
      eligible.flat_map do |msg|
        observed_at = msg.created_at || now
        extract_facts_from_text(msg.content, sent_at: observed_at, time_zone: time_zone).filter_map do |fact|
          normalize_input_fact(fact, now: now, source: source, observed_at: observed_at,
                                     source_message_id: msg.try(:id), source_inbox_id: msg.try(:inbox_id))
        end
      end
    end

    def prune_expired(facts, now:)
      facts.each_with_object({}) do |(key, raw), acc|
        entry = Captain::Memory::ProfileAccess.normalize_stored_entry(raw)
        normalized_key = normalize_key(key)
        acc[normalized_key] = entry if normalized_key.present? && entry.present? && !Captain::Memory::ProfileAccess.expired_entry?(entry, now: now)
      end
    end

    def enforce_fact_limit(facts) = facts.size <= MAX_FACTS ? facts : prioritized_fact_pairs(facts).last(MAX_FACTS).to_h

    def prioritized_fact_pairs(facts)
      facts.sort_by { |_k, v| [v['expires_at'].present? ? 0 : 1, (v['source_timestamp'] || v['updated_at']).to_s, v['source_message_id'].to_i] }
    end

    def fit_profile_budget(facts, updated_at:, max_bytes: Captain::ContactMemory::MAX_PROFILE_BYTES)
      Captain::ContactMemory.fit_profile_budget(facts, updated_at: updated_at, max_bytes: max_bytes)
    end

    def normalize_input_fact(raw, now:, source:, observed_at: now, source_message_id: nil, source_inbox_id: nil) # rubocop:disable Metrics/ParameterLists
      Captain::Memory::ProfileFactExtractor.normalize_input_fact(
        raw, now: now, source: source, observed_at: observed_at,
             source_message_id: source_message_id, source_inbox_id: source_inbox_id
      )
    end

    def normalize_key(key) = Captain::Memory::ProfileFactExtractor.normalize_key(key)

    def format_fact_line(key, entry)
      label = FACT_LABELS[key] || normalize_key(key).tr('_', ' ').capitalize
      safe_val = Captain::Memory::ProfileFactExtractor.sanitize_prompt_text(
        Scheduling::IinValidator.tokenize_or_redact_text(entry['value'])
      )
      "- #{label}: #{safe_val}"
    end

    def extract_facts_hash(profile) = profile.is_a?(Hash) && profile['facts'].is_a?(Hash) ? profile['facts'] : {}

    def monotonic_updated_at_many(storages, now)
      timestamps = Array(storages).filter_map { |s| Captain::Memory::TimeContext.parse_time(s['updated_at']) if s.is_a?(Hash) }
      (timestamps + [now]).compact.max.utc.iso8601(6)
    end

    private

    def ingestible_messages(messages, contact:, as_of:, cutoff_message_id:)
      Array(messages)
        .select { |m| Captain::Memory::ProfileAccess.ingestible_message?(m, contact: contact, as_of: as_of, cutoff_message_id: cutoff_message_id) }
        .sort_by { |m| [m.created_at || Time.zone.at(0), m.id.to_i] }
    end

    def valid_persisted_contact?(contact, account: nil)
      contact.present? && contact.id.present? && contact.account_id.present? && (account.blank? || contact.account_id == account.id)
    end

    def update_locked_memory!(memory, entries, now:)
      existing_raw = extract_facts_hash(memory.profile)
      current = prune_expired(existing_raw, now: now)
      before = current.deep_dup
      entries.each { |entry| apply_superseding_upsert!(current, entry) }
      trimmed = enforce_fact_limit(current)
      return trimmed if unchanged_profile?(memory.profile, existing_raw, before, trimmed)

      profile = fit_profile_budget(trimmed, updated_at: monotonic_updated_at_many([memory.profile], now))
      memory.update!(profile: profile)
      profile['facts']
    end

    def unchanged_profile?(profile, existing_raw, before, trimmed)
      trimmed == before && existing_raw.size == trimmed.size && profile.is_a?(Hash) && profile['facts'].is_a?(Hash)
    end
  end
end

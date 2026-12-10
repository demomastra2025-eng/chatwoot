# frozen_string_literal: true

class Captain::ContactMemory < ApplicationRecord
  self.table_name = 'captain_contact_memories'
  UNIQUE_INDEX_NAME = :idx_captain_contact_memories_account_contact
  MAX_PROFILE_BYTES = 32_768

  belongs_to :account
  belongs_to :contact, inverse_of: :captain_contact_memory

  validates :account_id, presence: true
  validates :contact_id, presence: true, uniqueness: { scope: :account_id }
  validate :profile_must_be_hash
  validate :contact_belongs_to_account

  scope :for_account, ->(account_id) { where(account_id: account_id) }

  def self.with_locked_for(contact, now: Time.current)
    transaction do
      memory = locked_for(contact) || ensure_and_lock!(contact, now: now)
      return {} if memory.blank?

      yield memory
    end
  end

  def self.locked_for(contact)
    lock('FOR UPDATE').find_by(account_id: contact.account_id, contact_id: contact.id)
  end

  def self.ensure_and_lock!(contact, now: Time.current)
    insert_all( # rubocop:disable Rails/SkipsModelValidations
      [{ account_id: contact.account_id, contact_id: contact.id, profile: {}, lock_version: 0, created_at: now, updated_at: now }],
      unique_by: UNIQUE_INDEX_NAME
    )
    locked_for(contact)
  end

  def self.merge_contacts!(account:, base_contact:, mergee_contact:, now: Time.current)
    return {} unless valid_merge_context?(account: account, base_contact: base_contact, mergee_contact: mergee_contact)

    transaction do
      rows = where(account_id: account.id, contact_id: [base_contact.id, mergee_contact.id].sort).order(:contact_id).lock('FOR UPDATE').to_a
      mergee_memory = rows.find { |row| row.contact_id == mergee_contact.id }
      return Captain::Memory::CustomerProfileStore.read_raw(base_contact, account: account) if mergee_memory.blank?

      base_memory = rows.find { |row| row.contact_id == base_contact.id } || ensure_and_lock!(base_contact, now: now)
      merged = merge_memory_rows!(base_memory: base_memory, mergee_memory: mergee_memory, now: now)
      mergee_memory.destroy!
      merged
    end
  end

  def self.fit_profile_budget(facts, updated_at:, max_bytes: MAX_PROFILE_BYTES)
    store = Captain::Memory::CustomerProfileStore
    profile = build_profile_payload(store.enforce_fact_limit(facts), updated_at, store::SCHEMA_VERSION)
    return profile if profile.to_json.bytesize <= max_bytes

    stripped = profile['facts'].transform_values { |entry| entry.except('supersedes') }
    profile = build_profile_payload(stripped, updated_at, store::SCHEMA_VERSION)
    return profile if profile.to_json.bytesize <= max_bytes

    ordered = store.prioritized_fact_pairs(stripped)
    ordered.shift while ordered.any? && build_profile_payload(ordered.to_h, updated_at, store::SCHEMA_VERSION).to_json.bytesize > max_bytes
    build_profile_payload(ordered.to_h, updated_at, store::SCHEMA_VERSION)
  end

  def self.build_profile_payload(facts, updated_at, version)
    { 'version' => version, 'updated_at' => updated_at, 'facts' => facts }
  end
  private_class_method :build_profile_payload

  def self.valid_merge_context?(account:, base_contact:, mergee_contact:)
    account.present? && base_contact.present? && mergee_contact.present? &&
      base_contact.id != mergee_contact.id && base_contact.account_id == account.id && mergee_contact.account_id == account.id
  end
  private_class_method :valid_merge_context?

  def self.merge_memory_rows!(base_memory:, mergee_memory:, now:)
    store = Captain::Memory::CustomerProfileStore
    base_facts = store.prune_expired(store.extract_facts_hash(base_memory.profile), now: now)
    mergee_facts = store.prune_expired(store.extract_facts_hash(mergee_memory.profile), now: now)
    updated_at = store.monotonic_updated_at_many([base_memory.profile, mergee_memory.profile], now)
    profile = store.fit_profile_budget(merge_fact_maps(base_facts, mergee_facts), updated_at: updated_at)
    base_memory.update!(profile: profile)
    profile['facts']
  end
  private_class_method :merge_memory_rows!

  def self.merge_fact_maps(base_facts, mergee_facts)
    mergee_facts.each_with_object(base_facts.deep_dup) do |(key, mergee_entry), merged|
      existing = merged[key]
      if existing.blank?
        merged[key] = mergee_entry
      elsif strictly_newer_entry?(mergee_entry, existing)
        next_entry = mergee_entry.deep_dup
        next_entry['supersedes'] = existing['value'] if existing['value'] != next_entry['value']
        merged[key] = next_entry
      end
    end
  end
  private_class_method :merge_fact_maps

  def self.strictly_newer_entry?(candidate, existing)
    cand_ts = Captain::Memory::ProfileAccess.entry_timestamp(candidate)
    exist_ts = Captain::Memory::ProfileAccess.entry_timestamp(existing)
    return false if cand_ts.blank?
    return true if exist_ts.blank?
    return cand_ts > exist_ts unless cand_ts == exist_ts

    candidate['source_message_id'].to_i > existing['source_message_id'].to_i && candidate['source_message_id'].to_i.positive?
  end
  private_class_method :strictly_newer_entry?

  private

  def profile_must_be_hash
    unless profile.is_a?(Hash)
      errors.add(:profile, 'must be a JSON object')
      return
    end
    errors.add(:profile, 'exceeds maximum size') if profile.to_json.bytesize > MAX_PROFILE_BYTES
  end

  def contact_belongs_to_account
    return if contact.blank? || account_id.blank?
    return if contact.account_id == account_id

    errors.add(:contact_id, 'must belong to the same account')
  end
end

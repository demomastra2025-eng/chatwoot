class Contacts::ReferenceMergeService
  class UnsafeMergeError < StandardError; end

  # [table, column] pairs: one table may reference contacts through several columns.
  REFERENCE_COLUMNS = [
    %w[account_ai_usage_events contact_id],
    %w[account_ai_dialog_states contact_id],
    %w[assignment_client_ownerships contact_id],
    %w[assignment_quota_usages contact_id],
    %w[calls contact_id],
    *%w[campaign_audience_recipients campaign_deliveries captain_contact_memories].map { |table| [table, 'contact_id'] },
    *%w[communication_threads confirmation_requests contact_channel_profiles contact_inboxes conversations].map { |table| [table, 'contact_id'] },
    *%w[crm_deal_contacts crm_tasks].map { |table| [table, 'contact_id'] },
    %w[csat_survey_responses contact_id],
    %w[lead_submissions contact_id],
    %w[medelement_provider_commands contact_id],
    %w[meta_ad_referrals contact_id],
    %w[notes contact_id],
    %w[reminders target_contact_id],
    %w[scheduling_appointments contact_id],
    %w[scheduling_appointments patient_contact_id],
    %w[telephony_call_sessions contact_id],
    %w[telephony_contact_endpoints contact_id]
  ].freeze

  HANDLED_BY_CONTACT_MERGE = %w[
    account_ai_usage_events account_ai_dialog_states captain_contact_memories communication_threads contact_channel_profiles
    contact_inboxes conversations crm_deal_contacts notes
  ].freeze

  def initialize(account:, base_contact:, mergee_contact:, lock_patient_bindings: true, merge_ai_usage: true)
    @account = account
    @base_contact = base_contact
    @mergee_contact = mergee_contact
    @merge_options = { lock_patient_bindings: lock_patient_bindings, ai_usage: merge_ai_usage }
  end

  def perform
    ActiveRecord::Base.transaction do
      prepare!
      reassign_remaining_references!
    end
  end

  def prepare!
    Contacts::PhoneIdentityLock.acquire!(account_id: account.id)
    ensure_patient_bindings_are_settled!
    ensure_provider_commands_do_not_collide!
    ensure_assignment_ownerships_do_not_collide!
    ensure_campaign_deliveries_do_not_collide!
    @ai_usage_merge = Accounts::MergeAiUsageService.new(account: account, source: mergee_contact, target: base_contact).capture!
  end

  def reassign_remaining_references!
    @ai_usage_merge.perform if @merge_options[:ai_usage]
    deduplicate_assignment_quota_usages!
    merge_captain_contact_memories!
    self.class.merge_reminder_references!(base_contact: base_contact, mergee_contact: mergee_contact)
    self.class.merge_automation_rule_references!(base_contact: base_contact, mergee_contact: mergee_contact)

    remaining_references.each { |table, column| bulk_reassign(table, column) }
  end

  def self.merge_reminder_references!(base_contact:, mergee_contact:)
    raise UnsafeMergeError, 'Reminder contacts must belong to the same account.' unless base_contact.account_id == mergee_contact.account_id

    # An open appointment touch re-derives its target from its appointment when saved, so the appointment chat and
    # patient contacts move first; otherwise the touch would point back at the mergee that is about to be deleted.
    merge_appointment_references!(base_contact: base_contact, mergee_contact: mergee_contact)
    Reminder.where(account_id: base_contact.account_id, target_contact_id: mergee_contact.id).find_each do |reminder|
      reminder.update!(target_contact: base_contact)
    end
  end

  # The "Contact" condition of an automation rule lists contact ids inside its JSON conditions, which no foreign key
  # follows. The merged contact is swapped for the contact it was merged into, so a person a rule skips (or is limited
  # to) stays skipped (or listed) after the duplicate is merged and deleted. The rules are written without validations
  # and callbacks: the swap must not be refused because of an unrelated problem of the rule, and the touches that moved to
  # the base contact are held to the new list when they are about to go out.
  def self.merge_automation_rule_references!(base_contact:, mergee_contact:)
    raise UnsafeMergeError, 'Automation contacts must belong to the same account.' unless base_contact.account_id == mergee_contact.account_id

    AutomationRule.where(account_id: base_contact.account_id)
                  .where('conditions @> ?', [{ 'attribute_key' => AutomationRules::ContactCondition::KEY }].to_json)
                  .find_each do |rule|
      conditions = swap_listed_contact(rule.conditions, from: mergee_contact.id, to: base_contact.id)
      next if conditions == rule.conditions

      rule.update_columns(conditions: conditions, updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
    end
  end

  def self.swap_listed_contact(conditions, from:, to:)
    contact_condition = AutomationRules::ContactCondition
    Array(conditions).map do |condition|
      next condition unless contact_condition.contact_condition?(condition)

      condition.merge('values' => contact_condition.replace_id(condition['values'], from, to))
    end
  end
  private_class_method :swap_listed_contact

  def self.merge_appointment_references!(base_contact:, mergee_contact:)
    now = Time.current
    %w[contact_id patient_contact_id].each do |column|
      Scheduling::Appointment.where(account_id: base_contact.account_id).where(column => mergee_contact.id)
                             .update_all(column => base_contact.id, 'updated_at' => now) # rubocop:disable Rails/SkipsModelValidations
    end
  end

  def self.safe_to_delete?(contact) = no_direct_references?(contact) && !Message.exists?(sender_type: 'Contact', sender_id: contact.id)

  def self.no_direct_references?(contact)
    REFERENCE_COLUMNS.none? do |table, column|
      next false unless connection.data_source_exists?(table)

      connection.select_value(
        "SELECT 1 FROM #{connection.quote_table_name(table)} " \
        "WHERE #{connection.quote_column_name(column)} = #{connection.quote(contact.id)} LIMIT 1"
      ).present?
    end
  end

  def self.connection = ActiveRecord::Base.connection

  private

  attr_reader :account, :base_contact, :mergee_contact

  def remaining_references
    REFERENCE_COLUMNS.reject { |table, _column| table.in?(HANDLED_BY_CONTACT_MERGE) || table == 'reminders' }
  end

  def ensure_patient_bindings_are_settled!
    Contacts::PatientIdentityMergeGuard.lock_patient_bindings!(base_contact, mergee_contact) if @merge_options[:lock_patient_bindings]
    return unless Contacts::PatientIdentityMergeGuard.patient_binding_write_in_flight?(base_contact, mergee_contact)

    raise UnsafeMergeError, 'A MedElement write for this patient card is in progress or awaits verification. Finish it before merging.'
  end

  def ensure_provider_commands_do_not_collide!
    base_scope = unfinished_patient_identity_commands(base_contact)
    mergee_scope = unfinished_patient_identity_commands(mergee_contact)
    return if base_scope.none? || mergee_scope.none?

    raise UnsafeMergeError, 'Both contacts have unfinished MedElement patient commands. Finish or cancel one command before merging.'
  end

  def unfinished_patient_identity_commands(contact)
    return Integrations::Medelement::ProviderCommand.none unless table_exists?('medelement_provider_commands')

    Integrations::Medelement::ProviderCommand
      .where(account_id: account.id, contact_id: contact.id)
      .unfinished
      .patient_identity_writes
  end

  def ensure_assignment_ownerships_do_not_collide!
    return unless table_exists?('assignment_client_ownerships')

    base_exists = AssignmentClientOwnership.exists?(account_id: account.id, contact_id: base_contact.id)
    mergee_exists = AssignmentClientOwnership.exists?(account_id: account.id, contact_id: mergee_contact.id)
    return unless base_exists && mergee_exists

    raise UnsafeMergeError, 'Both contacts have assignment ownership. Resolve ownership before merging.'
  end

  def merge_captain_contact_memories!
    return unless defined?(Captain::Memory::CustomerProfileStore) && table_exists?('captain_contact_memories')

    Captain::Memory::CustomerProfileStore.merge_contacts!(account: account, base_contact: base_contact, mergee_contact: mergee_contact)
  end

  def deduplicate_assignment_quota_usages!
    return unless table_exists?('assignment_quota_usages')

    base_keys = AssignmentQuotaUsage.where(account_id: account.id, contact_id: base_contact.id)
                                    .pluck(:user_id, :period_start)
    base_keys.each do |user_id, period_start|
      AssignmentQuotaUsage.where(
        account_id: account.id,
        contact_id: mergee_contact.id,
        user_id: user_id,
        period_start: period_start
      ).delete_all
    end
  end

  def ensure_campaign_deliveries_do_not_collide!
    return unless table_exists?('campaign_deliveries')

    base_run_ids = CampaignDelivery.where(account_id: account.id, contact_id: base_contact.id)
                                   .where.not(campaign_run_id: nil)
                                   .pluck(:campaign_run_id)
    collision_exists = CampaignDelivery.exists?(
      account_id: account.id,
      contact_id: mergee_contact.id,
      campaign_run_id: base_run_ids
    )
    return unless collision_exists

    raise UnsafeMergeError, 'Both contacts have deliveries in the same campaign run. Preserve the delivery history before merging.'
  end

  def bulk_reassign(table, column)
    return unless table_exists?(table)

    assignments = { column => base_contact.id }
    assignments['updated_at'] = Time.current if connection.column_exists?(table, :updated_at)
    quoted_assignments = assignments.map do |attribute, value|
      "#{connection.quote_column_name(attribute)} = #{connection.quote(value)}"
    end.join(', ')
    connection.update(<<~SQL.squish)
      UPDATE #{connection.quote_table_name(table)}
      SET #{quoted_assignments}
      WHERE #{connection.quote_column_name(column)} = #{connection.quote(mergee_contact.id)}
    SQL
  end

  def table_exists?(table)
    connection.data_source_exists?(table)
  end

  def connection
    self.class.connection
  end
end

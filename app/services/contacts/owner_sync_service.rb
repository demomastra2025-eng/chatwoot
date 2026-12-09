class Contacts::OwnerSyncService
  def initialize(contact:)
    @contact = contact
  end

  def perform
    return if contact.blank? || contact.destroyed?

    ApplicationRecord.transaction do
      sync_assignment_client_ownership!
      sync_conversations!
      sync_communication_threads!
      sync_primary_contact_deals!
      sync_crm_tasks!
      sync_scheduling_appointments!
      sync_open_reminders!
    end
  end

  private

  attr_reader :contact

  def owner_id
    contact.owner_id
  end

  def sync_assignment_client_ownership!
    scope = AssignmentClientOwnership.where(account_id: contact.account_id, contact_id: contact.id)

    if owner_id.blank?
      scope.destroy_all
      return
    end

    scope.where.not(user_id: owner_id).find_each do |ownership|
      update_record_owner_isolated!(ownership, user_id: owner_id, last_assigned_at: Time.current)
    end
  end

  def sync_conversations!
    already_assigned = owner_id.present? &&
                       contact.conversations.exists?(account_id: contact.account_id, assignee_id: owner_id)
    event_id = SecureRandom.uuid
    emitted_activity = false

    conversations_requiring_owner_sync.find_each do |conversation|
      next unless owner_assignable_to_conversation?(conversation)

      conversation.skip_activity_messages = already_assigned || emitted_activity
      conversation.communication_thread_event_id ||= event_id
      conversation.assignee_id = owner_id
      next unless conversation.changed?

      run_isolated_owner_update!(conversation) do
        conversation.save!
        emitted_activity = true
      end
    end
  end

  def conversations_requiring_owner_sync
    scope = contact.conversations.where(account_id: contact.account_id)
    records_with_owner_mismatch(scope, :assignee_id)
  end

  def owner_assignable_to_conversation?(conversation)
    return true if owner_id.blank?
    return false unless conversation.inbox.members.exists?(id: owner_id)
    return true if conversation.team.blank?

    conversation.team.members.exists?(id: owner_id)
  end

  def sync_communication_threads!
    threads_requiring_owner_sync.find_each do |thread|
      update_record_owner_isolated!(thread, assignee_id: owner_id)
    end
  end

  def threads_requiring_owner_sync
    scope = CommunicationThread.where(account_id: contact.account_id, contact_id: contact.id)
    records_with_owner_mismatch(scope, :assignee_id)
  end

  def sync_primary_contact_deals!
    primary_contact_deals_requiring_owner_sync.find_each do |deal|
      update_record_owner_isolated!(deal, owner_id: owner_id)
    end
  end

  def primary_contact_deals_requiring_owner_sync
    scope = primary_contact_deals
    records_with_owner_mismatch(scope, :owner_id)
  end

  def primary_contact_deals
    Crm::Deal.joins(:deal_contacts).where(
      account_id: contact.account_id,
      crm_deal_contacts: {
        account_id: contact.account_id,
        contact_id: contact.id,
        primary: true
      }
    )
  end

  def sync_crm_tasks!
    crm_tasks_requiring_owner_sync.find_each do |task|
      update_record_owner_isolated!(task, assignee_id: owner_id)
    end
  end

  def crm_tasks_requiring_owner_sync
    scope = contact_crm_tasks.distinct
    records_with_owner_mismatch(scope, :assignee_id)
  end

  def contact_crm_tasks
    scope = Crm::Task.where(account_id: contact.account_id)
    deal_scope = scope.where(deal_id: primary_contact_deals.select(:id))
    conversation_scope = scope.where(
      originating_conversation_id: contact.conversations.where(account_id: contact.account_id).select(:id)
    )

    scope.where(contact_id: contact.id).or(deal_scope).or(conversation_scope)
  end

  def sync_scheduling_appointments!
    scheduling_appointments_requiring_owner_sync.find_each do |appointment|
      update_record_owner_isolated!(appointment, owner_id: owner_id)
    end
  end

  def scheduling_appointments_requiring_owner_sync
    scope = contact.scheduling_appointments.where(account_id: contact.account_id)
    records_with_owner_mismatch(scope, :owner_id)
  end

  def sync_open_reminders!
    open_reminders_requiring_owner_sync.find_each do |reminder|
      run_isolated_owner_update!(reminder) { reminder.sync_owner!(owner_id) }
    end
  end

  def contact_conversation_ids
    @contact_conversation_ids ||= contact.conversations.where(account_id: contact.account_id).select(:id)
  end

  def open_reminders_requiring_owner_sync
    scope = Reminder.open_statuses.where(account_id: contact.account_id)
    contact_reminders = scope.where(target_contact_id: contact.id)
    target_conversation_reminders = scope.where(target_conversation_id: contact_conversation_ids)
    conversation_reminders = scope.where(conversation_id: contact_conversation_ids)

    records_with_owner_mismatch(
      contact_reminders.or(target_conversation_reminders).or(conversation_reminders),
      :owner_id
    )
  end

  def update_record_owner_isolated!(record, attributes)
    run_isolated_owner_update!(record) { record.update!(attributes) }
  end

  def run_isolated_owner_update!(record, &)
    ApplicationRecord.transaction(requires_new: true, &)
    true
  rescue ActiveRecord::RecordInvalid => e
    Rails.logger.warn(
      "[Contacts::OwnerSyncService] Skipped invalid #{record.class.name} id=#{record.id} " \
      "contact_id=#{contact.id} account_id=#{contact.account_id}: #{e.record.errors.attribute_names.join(',')}"
    )
    false
  end

  def records_with_owner_mismatch(scope, column)
    return scope.where.not(column => nil) if owner_id.blank?

    scope.where(column => nil).or(scope.where.not(column => owner_id))
  end
end

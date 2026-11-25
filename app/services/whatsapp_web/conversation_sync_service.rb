class WhatsappWeb::ConversationSyncService
  pattr_initialize [:channel!, :contact_inbox!, { activity_at: nil, historical_outgoing: false, historical_import: false }]

  def perform
    existing_conversation = latest_contact_conversation
    return sync_existing_conversation(existing_conversation) if existing_conversation.present?
    return if historical_resolved_status? && activity_at.blank?

    contact_inbox.with_lock do
      existing_conversation = latest_contact_conversation
      return sync_existing_conversation(existing_conversation) if existing_conversation.present?

      create_conversation!
    end
  end

  private

  def latest_contact_conversation
    current_contact_inbox_conversation = contact_inbox.conversations.order(last_activity_at: :desc, id: :desc).first
    latest_contact_conversation = channel.inbox.conversations.where(contact_id: contact_inbox.contact_id)
                                         .order(last_activity_at: :desc, id: :desc).first

    [current_contact_inbox_conversation, latest_contact_conversation].compact.max_by do |conversation|
      [conversation.last_activity_at, conversation.id]
    end
  end

  def sync_existing_conversation(conversation)
    now = Time.current
    sync_existing_group_attributes!(conversation, now) if group_contact_inbox?
    return conversation if activity_at.blank?

    advance_existing_last_activity!(conversation, now)
    backfill_existing_seen_timestamps!(conversation, now)
    conversation
  end

  def sync_existing_group_attributes!(conversation, now)
    current_attrs = (conversation.additional_attributes || {}).deep_stringify_keys
    merged_attrs = current_attrs.merge(group_additional_attributes)
    return if merged_attrs == current_attrs

    conversation.update_columns(additional_attributes: merged_attrs, updated_at: now) # rubocop:disable Rails/SkipsModelValidations
  end

  def advance_existing_last_activity!(conversation, now)
    table = Conversation.arel_table
    rows = Conversation.where(id: conversation.id)
                       .where(table[:last_activity_at].eq(nil).or(table[:last_activity_at].lt(activity_at)))
                       .update_all(last_activity_at: activity_at, updated_at: now) # rubocop:disable Rails/SkipsModelValidations
    return assign_clean_attributes(conversation, last_activity_at: activity_at, updated_at: now) if rows.positive?

    db_activity = Conversation.where(id: conversation.id).pick(:last_activity_at)
    assign_clean_attributes(conversation, last_activity_at: db_activity) if db_activity.present?
  end

  def backfill_existing_seen_timestamps!(conversation, now)
    %i[agent_last_seen_at assignee_last_seen_at].each do |column|
      next if conversation[column].present?

      updates = { column => activity_at, :updated_at => now }
      rows = Conversation.where(id: conversation.id).where(column => nil)
                         .update_all(updates) # rubocop:disable Rails/SkipsModelValidations
      assign_clean_attributes(conversation, updates) if rows.positive?
    end
  end

  def assign_clean_attributes(conversation, attrs)
    conversation.assign_attributes(attrs)
    conversation.clear_attribute_changes(attrs.keys)
  end

  def create_conversation!
    timestamp = activity_at || Time.current
    additional_attrs = group_contact_inbox? ? group_additional_attributes : {}

    Conversation.new(
      account_id: channel.account_id,
      inbox_id: channel.inbox.id,
      contact_id: contact_inbox.contact_id,
      contact_inbox_id: contact_inbox.id,
      status: initial_conversation_status,
      additional_attributes: additional_attrs,
      created_at: timestamp,
      updated_at: timestamp,
      last_activity_at: timestamp,
      agent_last_seen_at: timestamp,
      assignee_last_seen_at: timestamp
    ).tap do |conversation|
      conversation.skip_runtime_events = true
      conversation.historical_import = true if historical_resolved_status?
      conversation.save!
    end
  end

  def historical_resolved_status?
    historical_outgoing || historical_import
  end

  def initial_conversation_status
    historical_resolved_status? ? :resolved : :open
  end

  def group_contact_inbox?
    contact_inbox.source_id.to_s.end_with?('@g.us')
  end

  def group_additional_attributes
    { 'is_group' => true, 'chat_type' => 'group' }
  end
end

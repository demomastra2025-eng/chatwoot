class Captain::Conversation::ControlService
  AI_CONTROL = 'ai'.freeze
  HUMAN_CONTROL = 'human'.freeze

  def self.human_response_after?(conversation, message_id)
    return false if message_id.blank?

    messages_scope(conversation).outgoing.where(private: false).where('messages.id > ?', message_id).find_each.any? do |message|
      message.send(:captain_public_human_reply?)
    end
  end

  def self.messages_scope(conversation)
    thread = conversation.communication_thread
    return conversation.messages.where(account_id: conversation.account_id) unless thread

    conversations = thread.conversations.where(account_id: conversation.account_id)
    Message.where(account_id: conversation.account_id, conversation_id: conversations.select(:id))
  end

  # Incoming buffers and response fences belong to one delivery conversation.
  # Thread history and human takeover remain shared across linked channels.
  def self.incoming_messages_scope(conversation)
    conversation.messages
                .where(account_id: conversation.account_id)
                .incoming
                .where("COALESCE(messages.additional_attributes ->> 'captain_noise_filtered', '') = ''")
  end

  def initialize(conversation, fresh_control_owner: false)
    @conversation = conversation
    @fresh_control_owner = fresh_control_owner
  end

  def stamp_generation!(message)
    generation = control_owner.captain_control_generation.to_i
    status_transition_id = conversation.status_transitions.maximum(:id).to_i
    message.with_lock do
      attributes = message.additional_attributes.to_h
      next if attributes.key?('captain_control_generation') && attributes['captain_control_generation'].to_i == generation

      # This internal fence must not trigger message-updated broadcasts or provider callbacks.
      message.update_column(
        :additional_attributes,
        attributes.merge('captain_control_generation' => generation, 'captain_status_transition_id' => status_transition_id)
      )
    end
    generation
  end

  def activate_human!(source:, actor: nil, before_control_save: nil, previously_activated_owner: nil,
                      previously_activated_generation: nil)
    changed = false
    publish_activation = false
    with_locked_conversation_preserving_changes do
      persist_control_owner!
      with_control_owner_lock do
        # Public reply callbacks require a pending Captain target in any channel.
        next if block_given? ? !yield(control_owner.captain_control_generation) : human_active?

        already_activated = previously_activated_owner == control_owner_identity &&
                            previously_activated_generation.to_i == control_owner.captain_control_generation.to_i
        Captain::RolloutRuntime.human_takeover(conversation, emergency: actor.is_a?(::User))
        mirror_legacy_control_state(HUMAN_CONTROL)
        unless already_activated
          control_owner.captain_control_generation += 1
          publish_activation = true
        end
        before_control_save&.call
        control_owner.save! if control_owner.has_changes_to_save?
        changed = true
      end
    end

    if changed
      begin
        Captain::Conversation::FollowUpChainService.cancel_for!(conversation, reason: 'Human control was activated')
      rescue StandardError => e
        Rails.logger.warn("[CAPTAIN][FollowUpJob] Could not cancel a stale human-control chain: #{e.class.name}")
      end
      publish('captain.control.human_activated', source: source, actor: actor) if publish_activation
    end
    changed
  end

  def prepare_ai!
    changed = false
    persist_control_owner!
    control_owner.with_lock do
      next unless human_active?

      mirror_legacy_control_state(AI_CONTROL)
      control_owner.captain_control_generation += 1
      control_owner.captain_handoff_applied_at = nil
      control_owner.save!
      changed = true
    end
    changed
  end

  def with_control_lock(&)
    persist_control_owner!
    control_owner.with_lock(&)
  end

  def handoff!(status_reason:, actor:, source:, fence: nil, audit: {}, &)
    publish('captain.handoff.requested', source: source, actor: actor)
    result = apply_handoff(status_reason: status_reason, actor: actor, source: source, fence: fence, audit: audit, &)
    event_name = handoff_event_name(result)
    publish(event_name, source: source, actor: actor)
    result
  rescue StandardError => e
    publish('captain.handoff.failed', source: source, actor: actor, error_class: e.class.name)
    raise
  end

  def publish_ai_activated!(source:, actor: nil)
    publish('captain.control.ai_activated', source: source, actor: actor)
  end

  private

  attr_reader :conversation

  def control_owner
    @control_owner ||= @fresh_control_owner ? current_control_owner : conversation.captain_control_owner
  end

  def current_control_owner
    thread_id = CommunicationThreadConversation
                .joins(:communication_thread)
                .where(
                  account_id: conversation.account_id, conversation_id: conversation.id,
                  communication_threads: { account_id: conversation.account_id, contact_id: conversation.contact_id }
                )
                .pick(:communication_thread_id)
    return conversation if thread_id.blank?

    association = conversation.association(:communication_thread)
    cached_thread = association.target if association.loaded?
    return cached_thread if cached_thread&.id == thread_id

    CommunicationThread.find_by(id: thread_id, account_id: conversation.account_id, contact_id: conversation.contact_id) || conversation
  end

  def control_owner_identity
    [control_owner.class.name, control_owner.id]
  end

  def persist_control_owner!
    control_owner.save! if control_owner.new_record? || control_owner.has_changes_to_save?
  end

  def human_active?
    !conversation.pending?
  end

  # Write-only bridge for rolling upgrades and rollbacks: the previous release
  # image and its still-running workers decide AI vs human control from this
  # legacy column. Current code never reads it; only `pending?` decides.
  def mirror_legacy_control_state(state)
    control_owner.captain_control_state = state
  end

  def apply_handoff(status_reason:, actor:, source:, fence:, audit:, &callback)
    result = :already_applied

    with_locked_conversation_preserving_changes do
      persist_control_owner!
      with_control_owner_lock do
        result = apply_handoff_under_lock(
          status_reason: status_reason, actor: actor, source: source, fence: fence, audit: audit, &callback
        )
      end
    end

    result
  end

  def with_locked_conversation_preserving_changes
    pending_attributes = conversation.attributes.slice(*conversation.changed_attribute_names_to_save.excluding('status'))
    conversation.restore_attributes
    conversation.transaction do
      lock_preserving_associations!(conversation)
      @control_owner = nil
      conversation.assign_attributes(pending_attributes)
      yield
    end
  end

  def with_control_owner_lock
    return yield if control_owner.equal?(conversation)

    control_owner.transaction do
      lock_preserving_associations!(control_owner)
      yield
    end
  end

  # Row lock with fresh column values, like #lock!, without #reload: a reload
  # swaps the record's association cache, and callers such as a Message
  # before_create callback keep using the cached inbox, channel and thread.
  def lock_preserving_associations!(record)
    raise ActiveRecord::ActiveRecordError, 'Locking a record with unpersisted changes is not supported' if record.has_changes_to_save?

    locked = record.class.unscoped.lock.find(record.id)
    stale = locked.attributes.reject { |name, value| record[name] == value }
    stale.each { |name, value| record[name] = value }
    record.clear_attribute_changes(stale.keys)
  end

  def apply_handoff_under_lock(status_reason:, actor:, source:, fence:, audit:)
    return :stale if handoff_stale?(fence)
    return :already_applied if handoff_already_applied?

    event = Conversations::BotHandoff.new(conversation)
    handoff = audit.to_h.with_indifferent_access.fetch(:handoff, {})
    metadata = event.transition_metadata(
      inbound_message_id: fence.to_h.with_indifferent_access[:last_message_id],
      source: handoff.fetch(:source, 'system'), reason: handoff[:reason].presence || status_reason
    )
    handoff_audit = audit.to_h.with_indifferent_access.deep_merge(metadata: { bot_handoff: metadata })
    apply_handoff_transition!(status_reason: status_reason, actor: actor, source: source, audit: handoff_audit)
    generation = conversation.status_transitions.maximum(:id)
    yield if block_given?
    event.dispatch_after_commit(generation)
    :applied
  end

  def apply_handoff_transition!(status_reason:, actor:, source:, audit:)
    conversation.waiting_since ||= Time.current
    mirror_legacy_control_state(HUMAN_CONTROL)
    control_owner.captain_control_generation += 1
    control_owner.captain_handoff_applied_at = Time.current
    control_owner.save!
    Conversations::StatusTransitionService.new(
      conversation: conversation,
      params: { status: 'open', status_reason: status_reason },
      actor: actor,
      source: source,
      audit: audit
    ).perform
  end

  def handoff_stale?(fence)
    expected = fence.to_h.with_indifferent_access
    return false if expected.blank?
    return true unless conversation_allows_captain_response?
    return true if status_epoch_stale?(expected)
    return true if expected[:control_generation].present? && control_owner.captain_control_generation.to_i != expected[:control_generation].to_i
    return true if incoming_request_stale?(expected)

    self.class.human_response_after?(conversation, expected[:last_message_id])
  end

  def incoming_request_stale?(expected)
    return false unless expected[:require_current_incoming] == true

    self.class.incoming_messages_scope(conversation).reorder(created_at: :desc, id: :desc).pick(:id).to_i != expected[:last_message_id].to_i
  end

  def status_epoch_stale?(expected)
    return false unless expected.key?(:status_transition_id)

    conversation.status_transitions.maximum(:id).to_i != expected[:status_transition_id].to_i
  end

  def conversation_allows_captain_response?
    conversation.pending?
  end

  def handoff_event_name(result)
    {
      applied: 'captain.handoff.applied',
      stale: 'captain.handoff.skipped_stale'
    }.fetch(result, 'captain.handoff.skipped_duplicate')
  end

  def handoff_already_applied?
    return true if human_active?
    return false unless human_assigned?

    activate_human_for_existing_assignment!
    true
  end

  def human_assigned?
    conversation.assignee_id.present?
  end

  def activate_human_for_existing_assignment!
    mirror_legacy_control_state(HUMAN_CONTROL)
    control_owner.captain_control_generation += 1
    control_owner.save!
    Conversations::StatusTransitionService.new(
      conversation: conversation, params: { status: 'open' }, source: 'system'
    ).perform
  end

  def event_communication_thread_id
    return control_owner.id if @fresh_control_owner && !control_owner.equal?(conversation)
    return if @fresh_control_owner

    conversation.communication_thread&.id
  end

  def publish(event_name, source:, actor: nil, error_class: nil)
    Llm::EventBus.publish(
      event_name,
      feature: 'assistant',
      runtime_mode: 'captain_runtime',
      account_id: conversation.account_id,
      conversation_id: conversation.id,
      communication_thread_id: event_communication_thread_id,
      source: source,
      actor_type: actor&.class&.name,
      actor_id: actor&.id,
      control_state: conversation.current_captain_control_state,
      control_generation: control_owner.captain_control_generation,
      error_class: error_class
    )
  rescue StandardError => e
    Rails.logger.warn("[CAPTAIN][Control] Failed to publish #{event_name}: #{e.class}: #{e.message}")
  end
end

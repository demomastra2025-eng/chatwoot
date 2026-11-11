class Conversations::StatusTransitionService
  include DateRangeHelper

  # Staff status changes by an actor from these sources hand a conversation
  # back to Captain (ControlService#prepare_ai!). Auto-resolve, macros,
  # automations, contacts and reminders leave Captain control unchanged.
  CAPTAIN_CONTROL_RELEASE_SOURCES = %w[api manual bulk_action communication_thread copilot].freeze
  CAPTAIN_CONTROL_RELEASE_STATUSES = %w[pending resolved].freeze

  def initialize(conversation:, params: {}, actor: nil, source: 'manual', audit: {})
    @conversation = conversation
    @account = conversation.account
    @params = params.to_h.with_indifferent_access
    @actor = actor
    @source = source.to_s.presence || 'manual'
    @audit = audit.to_h.with_indifferent_access
  end

  def perform
    result = if explicit_captain_control_release?
               perform_captain_control_release_transition
             else
               with_locked_conversation_preserving_changes { perform_transition }
             end
    cancel_follow_up_chain_after_status_change if @status_transition_recorded
    result
  end

  private

  attr_reader :conversation, :account, :params, :actor, :source, :audit

  def perform_captain_control_release_transition
    with_locked_conversation_preserving_changes do
      control_owner = conversation.captain_control_owner
      if control_owner.equal?(conversation)
        perform_transition
      else
        conversation.with_captain_control_lock { perform_transition }
      end
    end
  end

  def with_locked_conversation_preserving_changes
    pending_attributes = conversation.attributes.slice(*conversation.changed_attribute_names_to_save.excluding('status'))
    conversation.restore_attributes

    conversation.with_lock do
      conversation.assign_attributes(pending_attributes)
      yield
    end
  end

  def perform_transition
    previous_status = conversation.status
    target_status = resolve_target_status(previous_status)
    status_changing = previous_status != target_status
    reason_override = captain_outcome_pending_reason(target_status) || audit[:reason_override].to_s.strip.presence
    reason = reason_override || reason_config.resolve_reason!(
      target_status,
      params[:status_reason],
      enforce_required: enforce_reason? && status_changing
    )

    prepare_captain_control_release!
    conversation.status = target_status
    assign_snoozed_until!
    if target_status == 'resolved' && conversation.assignee_id.blank? && actor.is_a?(User) &&
       account&.conversation_assign_on_note_or_resolve_enabled? && account.users.exists?(id: actor.id)
      conversation.assignee = actor
    end
    changed = conversation.changed?
    conversation.save! if changed

    if defined?(Captain::RolloutRuntime) && previous_status == 'pending' && target_status == 'open' && actor.is_a?(User)
      Captain::RolloutRuntime.human_takeover(conversation, emergency: true)
    end
    record_status_transition(previous_status, reason) if changed && status_changing
    publish_captain_control_release!
    true
  end

  def record_status_transition(previous_status, reason)
    record_transition!(previous_status: previous_status, target_status: conversation.status, reason: reason)
    @status_transition_recorded = true
  end

  def captain_outcome_pending_reason(target_status)
    return unless defined?(Captain::OutcomeReasonConfig) && actor.is_a?(Captain::Assistant)
    return unless actor.account_id == account.id && source.in?(%w[captain system]) && target_status.in?(%w[open resolved])

    Captain::OutcomeReasonConfig.new(actor).pending_label
  end

  def cancel_follow_up_chain_after_status_change
    return unless defined?(Captain::Conversation::FollowUpChainService)

    Captain::Conversation::FollowUpChainService.cancel_for!(conversation, reason: 'Conversation status changed')
  rescue StandardError => e
    Rails.logger.warn("[CAPTAIN][FollowUpJob] Could not cancel a stale status chain: #{e.class.name}")
  end

  def explicit_captain_control_release?
    params[:status].to_s.in?(CAPTAIN_CONTROL_RELEASE_STATUSES) && actor.present? && source.in?(CAPTAIN_CONTROL_RELEASE_SOURCES) &&
      conversation.respond_to?(:prepare_captain_ai_control!)
  end

  def prepare_captain_control_release!
    @captain_control_released = explicit_captain_control_release? && conversation.prepare_captain_ai_control!
  end

  def publish_captain_control_release!
    return unless @captain_control_released

    conversation.publish_captain_ai_control_activated!(source: source, actor: actor)
  end

  def resolve_target_status(previous_status)
    return params[:status].to_s if params[:status].present?

    previous_status == 'open' ? 'resolved' : 'open'
  end

  def assign_snoozed_until!
    return unless params.key?(:snoozed_until)

    conversation.snoozed_until = params[:snoozed_until].present? ? parse_date_time(params[:snoozed_until].to_s) : nil
  end

  def reason_config
    @reason_config ||= Conversations::StatusReasonConfig.new(account)
  end

  def record_transition!(previous_status:, target_status:, reason:)
    ConversationStatusTransition.create!(
      account: account,
      conversation: conversation,
      actor: actor,
      from_status: previous_status,
      to_status: target_status,
      reason: reason,
      source: normalized_source,
      metadata: transition_metadata
    )
  end

  def normalized_source
    return source if ConversationStatusTransition::VALID_SOURCES.include?(source)

    'manual'
  end

  def enforce_reason?
    %w[manual api bulk_action communication_thread captain copilot].include?(normalized_source)
  end

  def transition_metadata
    metadata = {}
    metadata[:snoozed_until] = conversation.snoozed_until.iso8601 if conversation.snoozed_until.present?
    metadata.deep_merge(audit[:metadata].to_h)
  end
end

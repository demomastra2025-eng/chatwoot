# frozen_string_literal: true

# Writes the fields of a person (status, priority, assignee, team, custom attributes) to the conversations of the thread the
# actor can reach, then refreshes the thread, which holds the one status of the person (the most urgent status of its
# conversations, see Conversations::CommunicationThreadResolver).
#
# The status is not written to every conversation:
# - resolve resolves every conversation, as before;
# - open, pending and snooze write the status to ONE conversation, so one click gives one status event (the one automation
#   rules, webhooks and reports hang on): the open or pending conversation of the person, else the snoozed one a person is
#   reached in, and when every conversation is resolved the one with the latest activity (see
#   CommunicationThreads::SingleOpenDialogPlanner#conversation_to_keep). The old channels of a person (resolved long ago) are
#   never reopened or snoozed;
# - the other conversations that are not resolved (a snoozed channel left by the old rule, which snoozed every channel of a
#   person) are resolved silently after the commit, without status events, see CommunicationThreads::SingleOpenDialogService.
class CommunicationThreads::UpdateService
  # Statuses that are written to one conversation of the person. Any other status (resolved, or a blank one that toggles) is
  # written to every conversation.
  ACTIVE_STATUS_TARGETS = %w[open pending snoozed].freeze

  def initialize(communication_thread:, params:, accessible_links:, actor: Current.user, source: 'communication_thread')
    @communication_thread = communication_thread
    @current_account = communication_thread.account
    @params = params.to_h.with_indifferent_access
    @accessible_links = accessible_links
    @actor = actor
    @source = source.to_s.presence || 'communication_thread'
  end

  def perform
    updated_thread, source_conversation = CommunicationThread.transaction do
      @accessible_links = lock_accessible_links
      conversation = sync_and_refresh!
      [communication_thread.reload, conversation]
    end
    updated_thread = settle_other_dialogs(updated_thread)

    enqueue_realtime_update(updated_thread, source_conversation)
    updated_thread
  end

  private

  attr_reader :communication_thread, :current_account, :params, :accessible_links, :actor, :source

  def lock_accessible_links
    links = accessible_links.to_a
    conversations = current_account.conversations.where(id: links.map(&:conversation_id), contact_id: communication_thread.contact_id)
                                   .order(:id).lock.index_by(&:id)
    links.filter_map do |link|
      conversation = conversations[link.conversation_id]
      next unless conversation

      link.conversation = conversation
      link
    end
  end

  def sync_and_refresh!
    conversation = ordered_links.first&.conversation
    return unless conversation

    # Status transitions can lock the thread for Captain control before refreshing the projection.
    CommunicationThreads::PersonLock.lock!(account_id: conversation.account_id, contact_id: conversation.contact_id)
    sync_accessible_conversations!
    Conversations::CommunicationThreadResolver.new(conversation: conversation).perform
    conversation
  end

  def sync_accessible_conversations!
    ordered_links.each_with_index do |link, index|
      sync_conversation!(link.conversation, skip_activity: index.positive?)
    end
  end

  # The links in the order they are written. The conversation whose status changes goes first, so the one activity note of the
  # change ("agent X marked the dialog pending") lands in the conversation that really changed.
  def ordered_links
    @ordered_links ||= begin
      links = accessible_links.to_a.sort_by(&:id)
      links.partition { |link| status_target_ids.include?(link.conversation_id) }.flatten
    end
  end

  def sync_conversation!(conversation, skip_activity: false)
    conversation.skip_communication_thread_refresh = true
    conversation.skip_communication_thread_realtime = true
    conversation.skip_activity_messages = skip_activity
    conversation.communication_thread_event_id = communication_thread_event_id
    assign_priority!(conversation)
    assign_agent!(conversation)
    assign_team!(conversation)
    assign_custom_attributes!(conversation)
    if status_target_ids.include?(conversation.id)
      assign_status!(conversation)
    elsif conversation.changed?
      conversation.save!
    end
  end

  # Ids of the conversations that get the requested status; empty when the request carries no status.
  def status_target_ids
    @status_target_ids ||= params.key?(:status) ? status_target_conversations.map(&:id) : []
  end

  def status_target_conversations
    conversations = accessible_links.to_a.map(&:conversation)
    return conversations unless active_status_request?

    active = conversations.reject(&:resolved?)
    target = dialog_of_person(active.presence || conversations)
    @dialogs_to_settle = active - [target]
    Array(target)
  end

  def active_status_request?
    params.key?(:status) && ACTIVE_STATUS_TARGETS.include?(params[:status].to_s)
  end

  # The one conversation that gets the status: the open or pending one, else the snoozed one a person is reached in; when every
  # channel is resolved, the person comes back in one of them, not in all.
  def dialog_of_person(conversations)
    CommunicationThreads::SingleOpenDialogPlanner.new(thread: communication_thread, conversations: conversations).conversation_to_keep
  end

  # The conversations that were not resolved besides the one that got the status.
  def dialogs_to_settle
    status_target_ids
    @dialogs_to_settle || []
  end

  # After the commit, so the status event of the conversation that changed is dispatched first and no sibling row is locked under the
  # contact advisory lock of the refresh. The rule of the thread resolver already merges a snoozed channel next to an open or
  # pending dialog; a snoozed person (all_snoozed) is merged here, into the conversation that was just snoozed.
  def settle_other_dialogs(updated_thread)
    return updated_thread if dialogs_to_settle.empty?

    conversations = Conversation.where(
      account_id: updated_thread.account_id,
      id: CommunicationThreadConversation.where(communication_thread_id: updated_thread.id).select(:conversation_id)
    ).to_a
    CommunicationThreads::SingleOpenDialogService.enforce(updated_thread, conversations, status_target_ids.first, all_snoozed: true).reload
  end

  def assign_status!(conversation)
    Conversations::StatusTransitionService.new(
      conversation: conversation,
      params: status_transition_params,
      actor: actor,
      source: source
    ).perform
  end

  def assign_priority!(conversation)
    return unless params.key?(:priority)

    conversation.priority = params[:priority]
  end

  def assign_agent!(conversation)
    return unless params.key?(:assignee_id)

    conversation.assignee = human_assignee
  end

  def assign_team!(conversation)
    return unless params.key?(:team_id)

    conversation.team = target_team
  end

  def assign_custom_attributes!(conversation)
    return unless params.key?(:custom_attributes) || params.key?(:destroy_custom_attributes)

    custom_attributes = conversation.custom_attributes || {}
    if params.key?(:custom_attributes)
      custom_attributes = CustomAttributes::MutationService.merge(
        custom_attributes,
        params[:custom_attributes]
      )
    end
    if params.key?(:destroy_custom_attributes)
      custom_attributes = CustomAttributes::MutationService.destroy(
        custom_attributes,
        params[:destroy_custom_attributes]
      )
    end

    conversation.custom_attributes = custom_attributes
  end

  def target_team
    return @target_team if defined?(@target_team)

    @target_team = params[:team_id].present? ? current_account.teams.find_by(id: params[:team_id]) : nil
  end

  def human_assignee
    return @human_assignee if defined?(@human_assignee)

    @human_assignee = if params[:assignee_id].blank?
                        nil
                      else
                        current_account.account_users.find_by(user_id: params[:assignee_id])&.user
                      end
  end

  def status_transition_params
    params.slice(:status, :status_reason, :snoozed_until)
  end

  def communication_thread_event_id
    @communication_thread_event_id ||= SecureRandom.uuid
  end

  def enqueue_realtime_update(updated_thread, source_conversation)
    return if source_conversation.blank?

    CommunicationThreads::RealtimeUpdateJob.perform_later(
      communication_thread_id: updated_thread.id,
      source_conversation_id: source_conversation.id,
      source_event: params.key?(:status) ? 'conversation.status_changed' : 'conversation.updated',
      performer_id: actor&.id
    )
  end
end

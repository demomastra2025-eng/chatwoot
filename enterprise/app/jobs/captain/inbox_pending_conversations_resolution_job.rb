class Captain::InboxPendingConversationsResolutionJob < ApplicationJob
  CAPTAIN_INFERENCE_RESOLVE_ACTIVITY_REASON = 'no outstanding questions'.freeze
  CAPTAIN_INFERENCE_HANDOFF_ACTIVITY_REASON = 'pending clarification from customer'.freeze

  queue_as :low

  def perform(inbox)
    return if inbox.account.captain_auto_resolve_disabled?
    return if inbox.account.auto_resolve_after.blank?

    if evaluate_conversation_completion?(inbox.account)
      perform_with_evaluation(inbox)
    else
      perform_time_based(inbox)
    end
  ensure
    Current.reset
  end

  private

  def evaluate_conversation_completion?(account)
    account.feature_enabled?('captain_tasks') && account.captain_auto_resolve_evaluated?
  end

  def perform_time_based(inbox)
    resolvable_pending_conversations(inbox).each do |conversation|
      context = auto_completion_context(conversation)
      next unless context

      notice = notice_for(conversation, context[:assistant])
      with_current_agent(conversation, context) do |assistant|
        create_resolution_message(conversation, assistant, notice)
        transition_conversation_status!(conversation, 'resolved', actor: assistant, source: 'system')
      end
    end
  end

  # A conversation the evaluation does not find complete (including a failed
  # evaluation) leaves pending through a system handoff, so people see it and it
  # is not evaluated again every run.
  def perform_with_evaluation(inbox)
    resolvable_pending_conversations(inbox).each do |conversation|
      context = auto_completion_context(conversation)
      next unless context

      Current.executed_by = context[:assistant]
      evaluation = evaluate_conversation(conversation, inbox)

      activity_reason = evaluation[:complete] ? CAPTAIN_INFERENCE_RESOLVE_ACTIVITY_REASON : CAPTAIN_INFERENCE_HANDOFF_ACTIVITY_REASON
      # A closing notice is prepared before any lock is held.
      notice = notice_for(conversation, context[:assistant]) if evaluation[:complete]
      # Status activity is created after commit, so its context must outlive the
      # transaction opened by the final ownership check.
      conversation.with_captain_activity_context(reason: activity_reason, reason_type: :inference) do
        with_current_agent(conversation, context) do |assistant|
          if evaluation[:complete]
            resolve_conversation(conversation, assistant, evaluation[:reason], notice)
          else
            handoff_conversation(conversation, assistant, evaluation[:reason], context[:fence])
          end
        end
      end
    end
  end

  # The closing notice is prepared outside the conversation lock because the notice model can take seconds.
  def notice_for(conversation, assistant)
    notice = Captain::CustomerNoticeService.new(conversation: conversation, agent: assistant, kind: :resolution)
    notice.prepare
  rescue StandardError => e
    Rails.logger.warn("[CAPTAIN][CustomerNotice] could not prepare a notice: #{e.class.name}")
    notice
  end

  def evaluate_conversation(conversation, inbox)
    Captain::ConversationCompletionService.new(
      account: inbox.account,
      conversation_display_id: conversation.display_id
    ).perform
  end

  # Oldest activity first, so a batch never keeps skipping the conversations
  # that have waited longest. Inactivity is measured on the person: a
  # conversation stays while its contact is talking in another channel.
  def resolvable_pending_conversations(inbox)
    cutoff_time = auto_resolve_cutoff_time(inbox.account)
    return Conversation.none unless cutoff_time

    inbox.conversations.pending
         .where('last_activity_at < ?', cutoff_time)
         .without_recent_messages_in_other_conversations_of_contact(cutoff_time)
         .reorder(last_activity_at: :asc, id: :asc)
         .limit(Limits::BULK_ACTIONS_LIMIT)
  end

  def still_resolvable_after_evaluation?(conversation)
    cutoff_time = auto_resolve_cutoff_time(conversation.account)
    return false unless cutoff_time

    conversation.reload
    conversation.pending? && conversation.last_activity_at < cutoff_time &&
      Conversation.where(id: conversation.id).without_recent_messages_in_other_conversations_of_contact(cutoff_time).exists?
  rescue ActiveRecord::RecordNotFound
    false
  end

  def auto_resolve_cutoff_time(account)
    auto_resolve_after = account.auto_resolve_after.to_i
    return if auto_resolve_after <= 0

    Time.now.utc - auto_resolve_after.minutes
  end

  # Closing a conversation is a workspace setting (handoff.auto_completion_enabled), the same for every agent. The conversation is
  # closed as the agent that holds it, or as the AI itself when nobody does.
  def auto_completion_context(conversation)
    return unless auto_completion_enabled?(conversation.account)

    ownership = Captain::Conversation::AgentOwnership.new(conversation: conversation)
    {
      assistant: ownership.current_assistant,
      fence: handoff_fence(conversation).merge(routing_revision: ownership.routing_revision)
    }
  end

  # Evaluation runs without database locks. Only the final messages and status
  # change hold the conversation, shared control owner and inbox assignment, so
  # a transfer or reassignment cannot race the final ownership check.
  def with_current_agent(conversation, context)
    conversation.with_lock do
      conversation.with_captain_control_lock do
        Telephony::AiVoice::AssistantAssignmentLock.acquire!(conversation.inbox_id)
        ownership = Captain::Conversation::AgentOwnership.new(conversation: conversation, assistant: context[:assistant])
        fence = context[:fence]
        next unless holder_unchanged?(ownership, context[:assistant], fence[:routing_revision])
        next unless control_fence_current?(conversation, fence) && still_resolvable_after_evaluation?(conversation)
        # The workspace switch is read again: staff may have turned the completion off while the evaluation ran.
        next unless auto_completion_enabled?(conversation.account)

        assistant = ownership.current_assistant
        Current.executed_by = assistant
        yield assistant
      end
    end
  end

  def auto_completion_enabled?(account)
    Captain::AccountSettings.new(account).section('handoff')['auto_completion_enabled']
  end

  # The same agent still holds the conversation at the same routing revision, or still nobody does.
  def holder_unchanged?(ownership, assistant, routing_revision)
    return ownership.current_actor_id.blank? && ownership.routing_revision == routing_revision.to_i if assistant.blank?

    ownership.current?(expected_revision: routing_revision, enforce_revision: true)
  end

  def control_fence_current?(conversation, fence)
    conversation.current_captain_control_generation.to_i == fence[:control_generation].to_i &&
      conversation.status_transitions.maximum(:id).to_i == fence[:status_transition_id].to_i
  end

  def resolve_conversation(conversation, assistant, reason, notice)
    create_private_note(conversation, assistant, "Auto-resolved: #{reason}")
    create_resolution_message(conversation, assistant, notice)
    transition_conversation_status!(conversation, 'resolved', actor: assistant, source: 'system')
    conversation.dispatch_captain_inference_resolved_event
  end

  # Taken before the evaluation: a human takeover, a staff release or any other
  # status change while the evaluation runs makes the handoff stale. The last
  # message is left out on purpose: a staff reply in another channel of the
  # thread keeps this conversation pending and must not block its handoff.
  def handoff_fence(conversation)
    {
      control_generation: conversation.current_captain_control_generation.to_i,
      status_transition_id: conversation.status_transitions.maximum(:id).to_i
    }
  end

  # System safety net, independent of the handoff tool: the note and open
  # transition happen once, under the same fence.
  def handoff_conversation(conversation, assistant, reason, fence)
    note = "Auto-handoff: #{reason.presence || 'completion could not be confirmed'}"
    result = conversation.bot_handoff!(actor: assistant, source: 'system', fence: fence, audit: { handoff: { reason: note } }) do
      create_private_note(conversation, assistant, note)
    end
    return unless result == :applied

    conversation.dispatch_captain_inference_handoff_event
    # Reloading here would clear the status change before after_commit activity.
  end

  def transition_conversation_status!(conversation, status, actor:, source:)
    Conversations::StatusTransitionService.new(
      conversation: conversation,
      params: { status: status },
      actor: actor,
      source: source
    ).perform
  end

  def create_private_note(conversation, assistant, content)
    conversation.messages.create!(
      message_type: :outgoing,
      private: true,
      sender: assistant,
      account_id: conversation.account_id,
      inbox_id: conversation.inbox_id,
      content: content
    )
  end

  # The text is the workspace closing message from the notice service: nothing while it is disabled or has no text.
  def create_resolution_message(conversation, assistant, notice)
    content = notice.text
    return if content.blank?

    I18n.with_locale(conversation.account.locale) do
      conversation.messages.create!(
        {
          message_type: :outgoing,
          account_id: conversation.account_id,
          inbox_id: conversation.inbox_id,
          content: content,
          sender: assistant
        }
      )
    end
  end
end

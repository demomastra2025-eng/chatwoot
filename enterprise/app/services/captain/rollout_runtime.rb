# frozen_string_literal: true

module Captain::RolloutRuntime
  def self.block_message?(message)
    return false unless message.sender_type == 'Captain::Assistant' && !message.private?
    return false if live_message?(message)

    return true if message.source_id.present? || %w[delivered read].include?(message.status)

    message.update!(status: :failed, external_error: 'AI paused')
    true
  end

  def self.live_message?(message)
    ids = message_actor_ids(message)
    return false if ids.empty?

    actors = Captain::Assistant.where(account_id: message.account_id, id: ids).to_a
    enrollment = Captain::RolloutEnrollment.for(message.conversation)
    actors.length == ids.length && actors.all? { |actor| enrollment.live?(actor) }
  end

  # Writers take conversation/control/assignment/account before sorted rollout rows.
  # Follow-up guards also take assistant/reminder before entering here.
  # Never acquire those writer locks from inside a rollout lock.
  def self.with_rollout_locks(actors)
    Captain::Rollout.transaction do
      ids = actors.map { |actor| Captain::Rollout.for(actor).id }
      Captain::Rollout.where(id: ids).order(:id).lock.load
      yield
    end
  end

  def self.message_actor_ids(message)
    contributors = message.content_attributes.to_h['council_contributors'] || message.additional_attributes.to_h['council_contributors']
    [message.sender_id, *Array(contributors).map { |row| row.to_h.with_indifferent_access[:id] }].compact.uniq
  end

  def self.with_message_boundary(message)
    return yield unless message.sender_type == 'Captain::Assistant' && !message.private?

    ids = message_actor_ids(message)
    actors = Captain::Assistant.where(account_id: message.account_id, id: ids).to_a
    # Pre-flight DB fence only; release row locks and close transaction before external provider HTTP I/O.
    blocked = with_execution_boundary(message.conversation, actors) do
      block_message?(message)
    end
    return false if blocked

    yield
  end

  def self.with_tool_boundary(context)
    state = (context[:state] || {}).with_indifferent_access
    return yield if state[:captain_response_fence].blank? || state[:source].to_s == 'reply_suggestion'

    conversation = ::Conversation.find_by!(account_id: state[:account_id], id: state.dig(:conversation, :id))
    assistant = Captain::Assistant.find_by(id: state[:assistant_id], account_id: state[:account_id])
    # Pre-flight DB fence only; release row locks and close transaction before external mutating tool I/O.
    with_execution_boundary(conversation, Array(assistant)) do
      Captain::Conversation::RunFenceService.new(assistant: assistant, state: state).ensure_current!
    end
    yield
  end

  def self.with_execution_boundary(conversation, actors, &)
    conversation.with_lock do
      conversation.with_captain_control_lock do
        Telephony::AiVoice::AssistantAssignmentLock.acquire!(conversation.inbox_id)
        conversation.account.with_lock do
          with_rollout_locks(actors, &)
        end
      end
    end
  end

  def self.human_takeover(conversation, emergency: false)
    enrollment = Captain::RolloutEnrollment.find_by(conversation_id: conversation.id)
    return unless enrollment && !enrollment.human_owned?

    enrollment.update!(human_owned: true)
    return unless emergency

    enrollment.cohort.each do |id, selection|
      assistant = Captain::Assistant.find_by(id: id, account_id: conversation.account_id)
      next unless assistant && selection['selected']

      Captain::RolloutService.new(assistant).record!(conversation: conversation, kind: 'takeover',
                                                     source_key: "takeover:#{conversation.id}:#{id}")
    end
  end

  def self.draft?(conversation, actors)
    return true if actors.empty?

    enrollment = Captain::RolloutEnrollment.for(conversation)
    actors.any? { |actor| !enrollment.live?(actor) }
  end

  def self.ensure_live!(conversation, assistant)
    return unless assistant
    return if Captain::RolloutEnrollment.for(conversation).live?(assistant)

    raise Captain::Conversation::ControlGenerationStaleError, 'rollout_not_live'
  end

  def self.capture_booking(context, done, key)
    return unless done.to_h['label'] == 'Booked'
    return if Captain::Runtime::Runner.reply_suggestion?(context) || context[:playground_session]

    state = context[:state]
    assistant = Captain::Assistant.find_by(id: state[:assistant_id], account_id: state[:account_id])
    conversation = ::Conversation.find_by(id: state.dig(:conversation, :id), account_id: state[:account_id])
    return unless assistant && conversation

    Captain::RolloutService.new(assistant).record!(conversation: conversation, kind: 'booking', source_key: "booking:#{key}")
  rescue StandardError => e
    Rails.logger.warn("[CAPTAIN][Rollout] Booking counter unavailable: #{e.class.name}")
  end

  def self.capture_shadow(run)
    return unless run.status == 'completed' && run.assistant

    verdict = run.comparison['verdict']
    return unless %w[equivalent discrepancy].include?(verdict)

    kind = verdict == 'discrepancy' && run.comparison['severity'] == 'critical' ? 'critical' : verdict
    Captain::RolloutService.new(run.assistant).record!(conversation: run.conversation, kind: kind, source_key: "shadow:#{run.id}")
  end
end

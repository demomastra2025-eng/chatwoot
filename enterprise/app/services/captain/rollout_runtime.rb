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
    contributors = message.content_attributes.to_h['council_contributors'] || message.additional_attributes.to_h['council_contributors']
    ids = [message.sender_id, *Array(contributors).map { |row| row.to_h.with_indifferent_access[:id] }].compact.uniq
    return false if ids.empty?

    actors = Captain::Assistant.where(account_id: message.account_id, id: ids).to_a
    enrollment = Captain::RolloutEnrollment.for(message.conversation)
    actors.length == ids.length && actors.all? { |actor| enrollment.live?(actor) }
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

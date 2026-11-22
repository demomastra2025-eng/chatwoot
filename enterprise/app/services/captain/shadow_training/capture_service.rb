# frozen_string_literal: true

class Captain::ShadowTraining::CaptureService
  def self.call(message)
    new(message).call
  end

  def self.draft_assistant(record, agents)
    id = record&.dig('result', 'agent', 'id')
    return agents.find { |agent| agent.id.to_s == id.to_s } if id.present?

    agents.first if record.nil? && agents.one?
  end

  def initialize(message)
    @message = message
  end

  def call
    return unless Captain::ShadowTraining::Eligibility.human_reply?(@message)

    # Message callbacks may have loaded the account or contact before sampling or consent policy changed.
    @message.account.reload
    return unless Captain::ShadowTraining::Eligibility.allowed?(@message.account)

    @message.conversation.account.reload
    @message.conversation.contact&.reload
    return if Compliance::ExplicitAiConsentGate.blocked?(@message.conversation)

    run = capture
    Captain::ShadowTraining::RunJob.perform_later(run.id) if run&.status == 'queued'
    run
  end

  private

  def capture
    @message.conversation.with_lock do
      inbound = matching_inbound
      return unless inbound && first_reply?(inbound)
      return unless Captain::ShadowTraining::SamplingPolicy.new(@message.account).selected?(
        inbound, forced: inbound.shadow_training_capture_reason.present?
      )

      existing = Captain::ShadowTraining::Run.find_by(account_id: @message.account_id, inbound_message_id: inbound.id)
      return upgrade_forced(existing, inbound) if existing

      create_run(inbound)
    end
  end

  def upgrade_forced(run, inbound)
    run.with_lock do
      retryable = %w[queued awaiting_comparison pending_routing pending_input failed skipped interrupted_pending_review]
      if inbound.shadow_training_capture_reason.present? && run.status.in?(retryable)
        run.update!(status: 'queued', comparison: run.comparison.merge('source' => 'forced_capture',
                                                                       'capture_reason' => inbound.shadow_training_capture_reason))
      end
    end
    run
  end

  def matching_inbound
    inbound = before(@message).where(message_type: :incoming, sender_type: 'Contact', private: false).reorder(created_at: :desc, id: :desc).first
    inbound if inbound&.content.present? && inbound.sender_id == @message.conversation.contact_id
  end

  # Async events can arrive out of order: choose by persisted send order, never event delivery order.
  def first_reply?(inbound)
    human = after(inbound).where(message_type: :outgoing, sender_type: 'User', private: false).where.not(status: :failed)
                          .where(Message.person_activity_sql).reorder(:created_at, :id).first
    human&.id == @message.id
  end

  def create_run(inbound)
    scope = Captain::ChannelScope.for_conversation(@message.conversation)
    agents = Captain::AgentGraph.new(scope).candidates
    holder = Captain::Conversation::AgentOwnership.new(conversation: @message.conversation).current_assistant
    record = actual_draft(inbound)
    Captain::ShadowTraining::Run.create!(
      account: @message.account, conversation: @message.conversation, user: @message.sender,
      assistant: self.class.draft_assistant(record, agents), inbound_message: inbound, human_message: @message,
      human_reply: @message.content, shadow_reply: record&.dig('result', 'message'),
      comparison: comparison_source(inbound, record),
      snapshot: Captain::ShadowTraining::Snapshot.new(inbound, agents, current_assistant_id: holder&.id).call
    )
  end

  def comparison_source(inbound, record)
    if inbound.shadow_training_capture_reason.present?
      return { 'source' => 'forced_capture', 'capture_reason' => inbound.shadow_training_capture_reason }
    end

    { 'source' => record ? 'background_draft' : 'shadow_capture' }
  end

  def actual_draft(inbound)
    record = Captain::ReplySuggestion::RequestStore.fetch_raw(
      Captain::ReplySuggestion::RequestStore.latest_id(@message.account_id, @message.sender_id, @message.conversation_id)
    )
    if record && record['based_on_message_id'] == inbound.id
      # Interactive requests also own the turn while generation is in flight.
      inbound.update_column(:shadow_training_prefetch_request_id, record['id']) # rubocop:disable Rails/SkipsModelValidations
    end
    return record if draft_matches?(record, inbound)

    cached = Captain::ReplySuggestion::BackgroundDraft.read(@message.conversation, @message.sender_id)
    record = cached&.fetch('record', nil)
    record if draft_matches?(record, inbound)
  end

  def draft_matches?(record, inbound)
    record && record['status'] == 'draft' && record['based_on_message_id'] == inbound.id &&
      Captain::ReplySuggestion::HistoryBuilder.safe_for_shadow?(record, inbound: inbound, human: @message)
  end

  def messages
    @message.conversation.messages.where(account_id: @message.account_id).without_imported_history
  end

  def before(message)
    messages.where('(created_at, id) < (?, ?)', message.created_at, message.id)
  end

  def after(message)
    messages.where('(created_at, id) > (?, ?)', message.created_at, message.id)
  end
end

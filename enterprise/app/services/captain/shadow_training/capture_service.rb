# frozen_string_literal: true

class Captain::ShadowTraining::CaptureService # rubocop:disable Metrics/ClassLength
  HUMAN_REPLY_AGGREGATION_WINDOW = 2.minutes

  def self.call(message, refreshed: false)
    new(message, refreshed: refreshed).call
  end

  def self.draft_assistant(record, agents)
    id = record&.dig('result', 'agent', 'id')
    return agents.find { |agent| agent.id.to_s == id.to_s } if id.present?

    agents.first if record.nil? && agents.one?
  end

  def initialize(message, refreshed: false)
    @message = message
    @refreshed = refreshed
  end

  def call
    return unless Captain::ShadowTraining::Eligibility.human_message_candidate?(@message)
    return if skip_non_evaluable_human_reply?

    account = refreshed_account
    return unless eligible_turn?(account)

    run = capture(Captain::ShadowTraining::SamplingPolicy.new(account))
    enqueue_run(run) if run&.status == 'queued'
    run
  end

  private

  def eligible_turn?(account)
    return false unless Captain::ShadowTraining::Eligibility.allowed?(account)
    return false unless Captain::ShadowTraining::Eligibility.human_reply?(@message)
    return false if monthly_budget_exceeded?(account)

    conversation = refreshed_conversation(account)
    !Compliance::ExplicitAiConsentGate.blocked?(conversation)
  end

  def skip_non_evaluable_human_reply?
    reason = Captain::ShadowTraining::Prefilter.human_reply_skip_reason(@message)
    return false if reason.blank?

    Rails.logger.info("[CAPTAIN][ShadowTraining] capture skipped account_id=#{@message.account_id} reason=#{reason}")
    true
  end

  def monthly_budget_exceeded?(account)
    return false unless Captain::ShadowTraining::MonthlySpend.new(account).budget_exceeded?

    Rails.logger.info("[CAPTAIN][ShadowTraining] capture skipped account_id=#{account.id} reason=monthly_budget_exceeded")
    true
  end

  def refreshed_account
    return @message.account if @refreshed || !@message.association(:account).loaded?

    @message.account.reload
  end

  def refreshed_conversation(account)
    conversation = @message.conversation
    conversation.account = account
    conversation.contact.reload if !@refreshed && conversation.association(:contact).loaded? && conversation.contact
    conversation
  end

  def capture(policy = Captain::ShadowTraining::SamplingPolicy.new(@message.account))
    policy.rate
    @message.conversation.with_lock do
      @message.conversation.account = @message.account
      inbound = matching_inbound
      return unless inbound && first_reply?(inbound)
      return unless policy.selected?(inbound, forced: inbound.shadow_training_capture_reason.present?)

      existing = Captain::ShadowTraining::Run.find_by(account_id: @message.account_id, inbound_message_id: inbound.id)
      return advance_or_upgrade(existing, inbound) if existing

      create_run(inbound)
    end
  end

  def advance_or_upgrade(existing, inbound)
    existing.lock!
    return upgrade_forced(existing, inbound) unless replaceable_non_substantive_run?(existing)

    preserved = { shadow_reply: existing.shadow_reply, assistant: existing.assistant, comparison: existing.comparison }
    existing.destroy!
    create_run(inbound, preserved: preserved)
  end

  def replaceable_non_substantive_run?(run)
    return false if Captain::ShadowTraining::Prefilter.short_non_substantive_human_reply?(@message.content)
    return true if run.status == 'skipped' && run.error_code == 'short_non_substantive_human_reply'

    run.status == 'queued' &&
      Captain::ShadowTraining::Prefilter.short_non_substantive_human_reply?(run.human_reply) &&
      run.human_message.present? &&
      @message.created_at > run.human_message.created_at + HUMAN_REPLY_AGGREGATION_WINDOW
  end

  def upgrade_forced(run, inbound)
    retryable = %w[queued awaiting_comparison pending_routing pending_input failed skipped interrupted_pending_review]
    if inbound.shadow_training_capture_reason.present? && run.status.in?(retryable)
      run.update!(status: 'queued', comparison: run.comparison.merge('source' => 'forced_capture',
                                                                     'capture_reason' => inbound.shadow_training_capture_reason))
    end
    run
  end

  def matching_inbound
    inbound = before(@message).where(message_type: :incoming, sender_type: 'Contact', private: false).reorder(created_at: :desc, id: :desc).first
    inbound if inbound&.content.present? && inbound.sender_id == @message.conversation.contact_id
  end

  # Async events can arrive out of order: choose by persisted send order, never event delivery order.
  def first_reply?(inbound)
    preceding = Captain::ShadowTraining::Eligibility.human_replies_scope(after(inbound))
                                                    .where('(created_at, id) < (?, ?)', @message.created_at, @message.id)
                                                    .reorder(:created_at, :id)
                                                    .limit(10)
    preceding.none? do |candidate|
      candidate.conversation = @message.conversation
      Captain::ShadowTraining::Eligibility.human_message_candidate?(candidate) &&
        !Captain::ShadowTraining::Prefilter.auto_greeting_reply?(candidate.content) &&
        !Captain::ShadowTraining::Prefilter.short_non_substantive_human_reply?(candidate.content)
    end
  end

  def create_run(inbound, preserved: nil)
    agents = Captain::AgentGraph.new(Captain::ChannelScope.for_conversation(@message.conversation)).candidates
    holder = Captain::Conversation::AgentOwnership.new(conversation: @message.conversation).current_assistant
    draft = resolve_run_draft(inbound, agents, preserved)
    Captain::ShadowTraining::Run.create!(
      account: @message.account, conversation: @message.conversation, user: run_user,
      inbound_message: inbound, human_message: @message, human_reply: @message.content,
      snapshot: Captain::ShadowTraining::Snapshot.new(inbound, agents, current_assistant_id: holder&.id).call,
      **draft
    )
  end

  def run_user
    @message.sender if @message.sender_type == 'User'
  end

  def resolve_run_draft(inbound, agents, preserved)
    record = actual_draft(inbound)
    reused = preserved if record.nil? && preserved&.dig(:shadow_reply).present?
    {
      assistant: reused ? reused[:assistant] : self.class.draft_assistant(record, agents),
      shadow_reply: reused ? reused[:shadow_reply] : record&.dig('result', 'message'),
      comparison: comparison_source(inbound, record, preserved: reused)
    }
  end

  def comparison_source(inbound, record, preserved: nil)
    base = comparison_base(inbound, record, preserved)
    draft_generated_at = Captain::ShadowTraining::SlotRaceGuard.draft_timestamp_from_record(record) ||
                         preserved&.dig(:comparison, 'draft_generated_at')
    draft_generated_at ? base.merge('draft_generated_at' => draft_generated_at) : base
  end

  def comparison_base(inbound, record, preserved)
    reason = inbound.shadow_training_capture_reason
    return { 'source' => 'forced_capture', 'capture_reason' => reason } if reason.present?

    if preserved
      preserved[:comparison].to_h.slice('source', 'capture_reason', 'draft_generated_at').presence ||
        { 'source' => 'background_draft' }
    else
      { 'source' => record ? 'background_draft' : 'shadow_capture' }
    end
  end

  def actual_draft(inbound)
    latest = nil
    if @message.sender_id.present?
      latest = latest_user_draft(inbound)
      draft = matching_user_draft(inbound, latest)
      return draft if draft
    end

    prefetch_draft(inbound, skip_id: latest&.fetch('id', nil))
  end

  def matching_user_draft(inbound, latest)
    return latest if draft_matches?(latest, inbound)

    cached = Captain::ReplySuggestion::BackgroundDraft.read(@message.conversation, @message.sender_id)&.fetch('record', nil)
    cached if draft_matches?(cached, inbound)
  end

  def prefetch_draft(inbound, skip_id:)
    prefetch_id = inbound.shadow_training_prefetch_request_id
    if prefetch_id.present? && prefetch_id != skip_id
      record = Captain::ReplySuggestion::RequestStore.fetch_raw(prefetch_id)
      return record if draft_matches?(record, inbound)
    end

    assignee_background_draft(inbound, skip_id: skip_id)
  end

  def assignee_background_draft(inbound, skip_id: nil)
    assignee_id = @message.conversation.assignee_id
    return if assignee_id.blank? || assignee_id == @message.sender_id

    lookup_request_store_draft(assignee_id, inbound, skip_id: skip_id) ||
      lookup_background_draft(assignee_id, inbound)
  rescue Redis::BaseError, StandardError => e
    Rails.logger.warn("[CAPTAIN][ShadowTraining] assignee background draft read failed: #{e.class.name}")
    nil
  end

  def lookup_request_store_draft(user_id, inbound, skip_id: nil)
    latest_id = Captain::ReplySuggestion::RequestStore.latest_id(@message.account_id, user_id, @message.conversation_id)
    return if latest_id.blank? || latest_id == skip_id

    record = Captain::ReplySuggestion::RequestStore.fetch_raw(latest_id)
    record if draft_matches?(record, inbound)
  end

  def lookup_background_draft(user_id, inbound)
    cached = Captain::ReplySuggestion::BackgroundDraft.read(@message.conversation, user_id)&.fetch('record', nil)
    cached if draft_matches?(cached, inbound)
  end

  def latest_user_draft(inbound)
    record = Captain::ReplySuggestion::RequestStore.fetch_raw(
      Captain::ReplySuggestion::RequestStore.latest_id(@message.account_id, @message.sender_id, @message.conversation_id)
    )
    if record && record['based_on_message_id'] == inbound.id
      # Interactive requests also own the turn while generation is in flight.
      inbound.update_column(:shadow_training_prefetch_request_id, record['id']) # rubocop:disable Rails/SkipsModelValidations
    end
    record
  end

  def enqueue_run(run)
    Captain::ShadowTraining::RunJob.set(wait: HUMAN_REPLY_AGGREGATION_WINDOW).perform_later(run.id)
  end

  def draft_matches?(record, inbound)
    return false unless record && record['status'] == 'draft'
    return false if non_agent_draft?(record)

    record.values_at('account_id', 'conversation_id', 'based_on_message_id') == [@message.account_id, @message.conversation_id, inbound.id] &&
      record.dig('result', 'message').present? &&
      Captain::ReplySuggestion::HistoryBuilder.safe_for_shadow?(record, inbound: inbound, human: @message)
  end

  def non_agent_draft?(record)
    record['engine'].present? && record['engine'].to_s != 'agent' && record.dig('result', 'agent', 'id').blank?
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

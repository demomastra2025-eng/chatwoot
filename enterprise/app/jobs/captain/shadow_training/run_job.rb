# frozen_string_literal: true

class Captain::ShadowTraining::RunJob < ApplicationJob # rubocop:disable Metrics/ClassLength
  PHASE_LEASE = 15.minutes
  queue_as :low

  def perform(run_id, resume: false)
    return unless ready_run?(run_id)

    return compare_actual_draft(resume: resume) if @run.comparison['source'].in?(%w[background_draft forced_capture shadow_capture])

    run_local_judge_pipeline(resume: resume)
  rescue Captain::ShadowTraining::LocalJudge::Unavailable => e
    update_owned!(status: 'awaiting_comparison', error_code: e.message)
  rescue Captain::Runtime::DecisionRouter::UnavailableError
    update_owned!(status: 'pending_routing', error_code: 'routing_unavailable')
  rescue Captain::ShadowTraining::Eligibility::Revoked, Llm::EgressGuard::Blocked
    update_owned!(status: 'skipped', error_code: 'no_longer_eligible')
  rescue StandardError => e
    update_owned!(status: 'failed', error_code: e.class.name)
  ensure
    release_shadow_budget_reservation!
  end

  private

  HUMAN_REPLY_AGGREGATION_WINDOW = Captain::ShadowTraining::CaptureService::HUMAN_REPLY_AGGREGATION_WINDOW
  MAX_AGGREGATED_FOLLOWUPS = 10
  MAX_AGGREGATED_REPLY_CHARS = 32_000

  def ready_run?(run_id)
    @run = Captain::ShadowTraining::Run.find_by(id: run_id)
    return false unless @run
    return false if skip_legacy_unconfigured_pending_input!
    return false unless eligible_before_aggregation? && aggregate_human_reply!

    !skip_before_execution?
  end

  def skip_before_execution?
    skip_unstarted_non_evaluable_human_reply? || prefetch_pending_or_unusable? ||
      skip_tool_less_live_schedule_run? || Captain::ShadowTraining::MonthlySpend.skip_run_if_exceeded!(@run)
  end

  def skip_legacy_unconfigured_pending_input!
    return false unless @run.status == 'pending_input' && @run.error_code == 'draft_author_unknown'
    return false if @run.snapshot.to_h['agent_contexts'].present?

    @run.with_lock do
      return false unless @run.status == 'pending_input' && @run.error_code == 'draft_author_unknown'

      @run.update!(status: 'skipped', error_code: 'no_assistant_configured')
    end
    true
  end

  def eligible_before_aggregation?
    return true unless @run.status.in?(%w[queued awaiting_comparison pending_routing])
    return true if permitted?

    @run.with_lock do
      return true unless @run.status.in?(%w[queued awaiting_comparison pending_routing])

      @run.update!(status: 'skipped', error_code: 'no_longer_eligible')
    end
    false
  end

  # Admins frequently split one WhatsApp answer across several rapid messages ("Здравствуйте" ->
  # "Приём 12 000" -> "Есть 10:00"). Aggregate consecutive outgoing human messages within the
  # 2-minute window before the next inbound patient message so the judge sees the full answer.
  def aggregate_human_reply!
    return true unless @run.status.in?(%w[queued awaiting_comparison pending_routing])
    return true unless @run.human_message && @run.conversation

    combined = aggregated_human_reply_text
    return true if combined.blank? || combined == @run.human_reply

    persist_aggregated_human_reply!(combined)
  end

  def persist_aggregated_human_reply!(combined)
    persisted = true
    ActiveRecord::Base.transaction do
      Contact.where(account_id: @run.account_id, id: @run.conversation&.contact_id).lock.first
      @run.lock!
      next unless @run.status.in?(%w[queued awaiting_comparison pending_routing])

      if permitted?
        @run.update!(human_reply: combined)
      else
        @run.update!(status: 'skipped', error_code: 'no_longer_eligible')
        persisted = false
      end
    end
    persisted
  end

  def aggregated_human_reply_text
    anchor = @run.human_message
    followups = consecutive_human_followups(anchor)
    return nil if followups.empty?

    parts = [anchor.content.to_s.strip, *followups.map { |msg| msg.content.to_s.strip }].reject(&:blank?)
    scope = Captain::ShadowTraining::DataScope
    redacted_parts = scope.with(@run) { parts.map { |part| scope.redact_payload(part) } }
    bounded_aggregated_reply(redacted_parts)
  end

  def bounded_aggregated_reply(parts)
    joined = parts.join("\n")
    return joined if joined.length <= MAX_AGGREGATED_REPLY_CHARS

    separator = "\n...\n"
    head_budget = (MAX_AGGREGATED_REPLY_CHARS - separator.length) / 2
    tail_budget = MAX_AGGREGATED_REPLY_CHARS - separator.length - head_budget
    "#{joined.first(head_budget)}#{separator}#{joined.last(tail_budget)}"
  end

  def consecutive_human_followups(anchor)
    followup_messages_scope(anchor).reorder(:created_at, :id).limit(MAX_AGGREGATED_FOLLOWUPS * 2).select do |candidate|
      candidate.conversation = @run.conversation
      Captain::ShadowTraining::Eligibility.human_reply?(candidate) &&
        !Captain::ShadowTraining::Prefilter.auto_greeting_reply?(candidate.content)
    end.first(MAX_AGGREGATED_FOLLOWUPS)
  end

  def followup_messages_scope(anchor)
    base = @run.conversation.messages.where(account_id: @run.account_id).without_imported_history
               .where('(created_at, id) > (?, ?)', anchor.created_at, anchor.id)
    next_inbound = base.where(message_type: :incoming, sender_type: 'Contact', private: false).reorder(:created_at, :id).first
    scope = Captain::ShadowTraining::Eligibility.human_replies_scope(base)
                                                .where('created_at <= ?', anchor.created_at + HUMAN_REPLY_AGGREGATION_WINDOW)
    next_inbound ? scope.where('(created_at, id) < (?, ?)', next_inbound.created_at, next_inbound.id) : scope
  end

  def skip_unstarted_non_evaluable_human_reply?
    return false unless @run.status.in?(%w[queued awaiting_comparison pending_routing])

    reason = Captain::ShadowTraining::Prefilter.human_reply_skip_reason(@run.human_message, @run.human_reply, include_short_ack: true)
    return false if reason.blank?

    @run.with_lock do
      return false unless @run.status.in?(%w[queued awaiting_comparison pending_routing])

      @run.update!(status: 'skipped', error_code: reason)
    end
    true
  end

  def skip_tool_less_live_schedule_run?
    return false unless @run.status.in?(%w[queued awaiting_comparison pending_routing])
    return false unless Captain::ShadowTraining::SlotRaceGuard.tool_less_live_schedule_skip?(@run)

    @run.with_lock do
      return false unless @run.status.in?(%w[queued awaiting_comparison pending_routing])
      return false unless Captain::ShadowTraining::SlotRaceGuard.tool_less_live_schedule_skip?(@run)

      @run.update!(status: 'skipped', error_code: 'live_schedule_requires_background_draft')
    end
    true
  end

  def reserve_shadow_budget!
    reserved = Captain::ShadowTraining::MonthlySpend.new(@run.account).reserve_inflight!(shadow_budget_reservation_id)
    if reserved
      @shadow_budget_reserved = true
      @shadow_budget_cost_incurred = false
    end
    reserved
  end

  def release_shadow_budget_reservation!
    return unless @shadow_budget_reserved && @run&.account

    Captain::ShadowTraining::MonthlySpend.new(@run.account).release_inflight!(
      shadow_budget_reservation_id, cost_incurred: @shadow_budget_cost_incurred != false
    )
    @shadow_budget_reserved = false
  rescue StandardError => e
    Rails.logger.warn("[CAPTAIN][ShadowTraining] shadow budget release skipped: #{e.class}")
  end

  def shadow_budget_reservation_id
    "shadow_run:#{@run.id}"
  end

  def prefetch_pending_or_unusable?
    @run.with_lock { check_prefetch }
  end

  def check_prefetch
    return false unless @run.status.in?(%w[queued awaiting_comparison pending_routing])

    if @run.shadow_reply.present?
      backfill_background_draft_timestamp!
      return false
    end

    inbound = @run.inbound_message.reload
    request_id = inbound.shadow_training_prefetch_request_id
    return false unless prefetch_started?(request_id, inbound)

    record = Captain::ReplySuggestion::RequestStore.fetch_raw(request_id)
    return false if reuse_prefetch(record, inbound, request_id)

    if pending_prefetch?(record)
      @run.update!(status: 'awaiting_comparison', error_code: 'prefetch_pending')
      self.class.set(wait: 10.seconds).perform_later(@run.id)
      return true
    end
    return false if @run.comparison['capture_reason'].present?

    @run.update!(status: 'skipped', error_code: 'prefetch_unavailable_without_regeneration')
    true
  end

  def prefetch_started?(request_id, inbound)
    request_id.present? || Redis::Alfred.get("captain:prefetch:#{@run.account_id}:#{inbound.id}").present?
  end

  def pending_prefetch?(record)
    (record.nil? || record['status'].in?(Captain::ReplySuggestion::RequestStore::ACTIVE_STATUSES)) && @run.created_at > 10.minutes.ago
  end

  def reuse_prefetch(record, inbound, request_id)
    adopt_prefetch(record, inbound) || adopt_prefetch(find_alternate_saved_draft(inbound, skip_id: request_id), inbound)
  end

  def adopt_prefetch(record, inbound)
    return false unless usable_prefetch?(record, inbound)

    agents = Captain::AgentGraph.new(Captain::ChannelScope.for_conversation(@run.conversation)).candidates
    actor = Captain::ShadowTraining::CaptureService.draft_assistant(record, agents)
    comparison = @run.comparison.merge('source' => 'background_draft')
    draft_generated_at = Captain::ShadowTraining::SlotRaceGuard.draft_timestamp_from_record(record)
    comparison['draft_generated_at'] = draft_generated_at if draft_generated_at
    @run.update!(assistant: actor, shadow_reply: record.dig('result', 'message'), comparison: comparison)
  end

  def usable_prefetch?(record, inbound)
    return false unless record&.dig('status') == 'draft' && !non_agent_task_draft?(record)

    record.values_at('account_id', 'conversation_id', 'based_on_message_id') == [@run.account_id, @run.conversation_id, inbound.id] &&
      record.dig('result', 'message').present? &&
      Captain::ReplySuggestion::HistoryBuilder.safe_for_shadow?(record, inbound: inbound, human: @run.human_message)
  end

  def non_agent_task_draft?(record)
    record['engine'].present? && record['engine'].to_s != 'agent' && record.dig('result', 'agent', 'id').blank?
  end

  def backfill_background_draft_timestamp!
    return unless @run.comparison['source'] == 'background_draft' && @run.comparison['draft_generated_at'].blank?

    record = find_matching_saved_draft
    draft_generated_at = Captain::ShadowTraining::SlotRaceGuard.draft_timestamp_from_record(record)
    return if draft_generated_at.blank?

    @run.update!(comparison: @run.comparison.merge('draft_generated_at' => draft_generated_at))
  rescue Redis::BaseError, StandardError => e
    Rails.logger.warn("[CAPTAIN][ShadowTraining] draft_generated_at backfill skipped: #{e.class.name}")
  end

  def find_matching_saved_draft
    inbound = @run.inbound_message.reload
    prefetch_id = inbound.shadow_training_prefetch_request_id
    if prefetch_id.present?
      record = Captain::ReplySuggestion::RequestStore.fetch_raw(prefetch_id)
      return record if matching_saved_draft?(record, inbound)
    end

    find_alternate_saved_draft(inbound, skip_id: prefetch_id)
  end

  def find_alternate_saved_draft(inbound, skip_id:)
    find_user_saved_draft(inbound, skip_id: skip_id) || find_assignee_saved_draft(inbound, skip_id: skip_id)
  rescue Redis::BaseError
    nil
  end

  def find_user_saved_draft(inbound, skip_id:)
    return if @run.user_id.blank?

    find_saved_draft_for_user(@run.user_id, inbound, skip_id: skip_id)
  end

  def find_assignee_saved_draft(inbound, skip_id: nil)
    assignee_id = @run.conversation&.assignee_id
    return if assignee_id.blank? || assignee_id == @run.user_id

    find_saved_draft_for_user(assignee_id, inbound, skip_id: skip_id)
  end

  def find_saved_draft_for_user(user_id, inbound, skip_id: nil)
    latest_id = Captain::ReplySuggestion::RequestStore.latest_id(@run.account_id, user_id, @run.conversation_id)
    if latest_id.present? && latest_id != skip_id
      record = Captain::ReplySuggestion::RequestStore.fetch_raw(latest_id)
      return record if matching_saved_draft?(record, inbound)
    end
    cached = Captain::ReplySuggestion::BackgroundDraft.read(@run.conversation, user_id)&.fetch('record', nil)
    cached if matching_saved_draft?(cached, inbound)
  end

  def matching_saved_draft?(record, inbound)
    return usable_prefetch?(record, inbound) if @run.shadow_reply.nil?
    return false unless record.is_a?(Hash) && record['status'] == 'draft'

    draft_text = record.dig('result', 'message').to_s.strip
    return false if draft_text.blank? ||
                    record.values_at('account_id', 'conversation_id', 'based_on_message_id') != [@run.account_id, @run.conversation_id, inbound.id]

    scope = Captain::ShadowTraining::DataScope
    scope.with(@run) { scope.reply_text(draft_text).strip == scope.reply_text(@run.shadow_reply).strip }
  end

  def compare_actual_draft(resume: false)
    @run.with_lock do
      recover_stale_phase!
      return unless claimable?(resume)

      @execution_token = SecureRandom.uuid
      @run.update!(status: 'comparing', execution_token: @execution_token, phase_started_at: Time.current)
    end
    Captain::ShadowTraining::Eligibility.ensure_run!(@run)
    return unless reserve_or_skip_budget!
    return unless ready_for_actual_comparison?

    @shadow_budget_cost_incurred = true
    comparison = Captain::ShadowTraining::Decider.compare(@run)
    complete(comparison.merge(@run.comparison.slice('source', 'capture_reason', 'draft_generated_at')))
  rescue Llm::DecisionChain::ExhaustedError
    update_owned!(status: 'awaiting_comparison', error_code: 'semantic_gate_unavailable')
  end

  def run_local_judge_pipeline(resume:)
    judge = Captain::ShadowTraining::LocalJudge.new
    return unless claim(judge, resume: resume)
    return update_owned!(status: 'pending_input', error_code: 'comparison_input_too_large') unless judge.representable?(@run)
    return unless judge_ready?(judge) && reserve_or_skip_budget!

    run_pipeline(judge)
  end

  def reserve_or_skip_budget!
    return true if reserve_shadow_budget!

    update_owned!(status: 'skipped', error_code: 'monthly_budget_exceeded')
    false
  end

  def ready_for_actual_comparison?
    return false if skip_non_evaluable_human_reply!
    return update_owned!(status: 'skipped', error_code: 'non_substantive') && false unless semantic_substantive?
    return handle_missing_draft_author! if @run.shadow_reply.present? && @run.assistant.nil?

    native_draft_ready?
  end

  def handle_missing_draft_author!
    if @run.snapshot.to_h['agent_contexts'].blank?
      update_owned!(status: 'skipped', error_code: 'no_assistant_configured')
    else
      update_owned!(status: 'pending_input', error_code: 'draft_author_unknown')
    end
    false
  end

  def skip_non_evaluable_human_reply!
    reason = Captain::ShadowTraining::Prefilter.human_reply_skip_reason(@run.human_message, @run.human_reply, include_short_ack: true)
    return false if reason.blank?

    update_owned!(status: 'skipped', error_code: reason)
    true
  end

  def native_draft_ready?
    @run.shadow_reply.present? || (select_agent && generate)
  end

  def semantic_substantive?
    return true if @run.shadow_reply.present? || @run.comparison['capture_reason'].present?

    @shadow_budget_cost_incurred = true
    Captain::ShadowTraining::Decider.substantive?(@run.inbound_message)
  end

  def run_pipeline(judge)
    Captain::ShadowTraining::Eligibility.ensure_run!(@run)
    return if skip_non_evaluable_human_reply!
    return unless select_agent

    Captain::ShadowTraining::Eligibility.ensure_run!(@run)
    return unless @run.shadow_reply || generate

    Captain::ShadowTraining::Eligibility.ensure_run!(@run)
    @shadow_budget_cost_incurred = true
    complete(judge.compare(@run).merge(@run.comparison.slice('source', 'capture_reason', 'draft_generated_at')))
  end

  def permitted?
    Captain::ShadowTraining::Eligibility.ensure_run!(@run)
    true
  rescue Captain::ShadowTraining::Eligibility::Revoked
    false
  end

  def judge_ready?(judge)
    return true if @run.shadow_reply || judge.ready?

    update_owned!(status: 'awaiting_comparison', error_code: 'local_judge_not_ready')
    false
  end

  def claim(judge, resume:)
    @run.with_lock do
      recover_stale_phase!
      return false unless claimable?(resume)
      return @run.update!(status: 'skipped', error_code: 'no_longer_eligible') && false unless permitted?
      return @run.update!(status: 'awaiting_comparison', error_code: 'local_judge_not_configured') && false unless judge.configured?

      @execution_token = SecureRandom.uuid
      @run.update!(status: @run.shadow_reply.nil? ? 'generating' : 'comparing', error_code: nil,
                   execution_token: @execution_token, phase_started_at: Time.current)
    end
    true
  end

  def claimable?(resume)
    @run.status.in?(%w[queued awaiting_comparison]) || (resume && @run.status == 'pending_routing')
  end

  def generate
    @shadow_budget_cost_incurred = true
    text = Captain::ShadowTraining::Generator.new(@run).call
    comparison = @run.comparison.merge('draft_generated_at' => Time.current.utc.iso8601(3))
    update_owned!(shadow_reply: text, status: 'comparing', phase_started_at: Time.current, comparison: comparison)
  end

  def select_agent
    if @run.shadow_reply
      graph = Captain::AgentGraph.new(Captain::ChannelScope.for_conversation(@run.conversation))
      return true if graph.find(@run.assistant_id)

      update_owned!(status: 'pending_routing', error_code: 'routing_configuration_changed')
      return false
    end

    @shadow_budget_cost_incurred = true
    actor, reason = Captain::ShadowTraining::Routing.select(@run)
    if actor.nil?
      update_owned!(status: 'pending_routing', error_code: reason || 'routing_agent_unavailable')
      return false
    end

    update_owned!(assistant: actor)
  end

  def complete(comparison)
    @run.with_lock do
      return unless owns_phase?
      return @run.update!(status: 'skipped', error_code: 'no_longer_eligible') unless permitted?

      create_candidates(comparison) if comparison.fetch('verdict') == 'discrepancy'
      @run.update!(status: 'completed', completed_at: Time.current, comparison: comparison, error_code: nil)
      Captain::ShadowTraining::SupportWebhookJob.perform_later(@run.id) if comparison['verdict'] == 'discrepancy'
    end
  end

  def owns_phase?
    @execution_token.present? && @run.execution_token == @execution_token
  end

  def update_owned!(**attributes)
    return false unless @run

    @run.with_lock do
      return false unless owns_phase?

      @run.update!(**attributes)
    end
    true
  rescue ActiveRecord::RecordNotFound
    false
  end

  def recover_stale_phase!
    return unless @run.status.in?(%w[generating comparing])
    return if @run.phase_started_at && @run.phase_started_at > PHASE_LEASE.ago

    status = @run.shadow_reply.nil? ? 'interrupted_pending_review' : 'awaiting_comparison'
    @run.update!(status: status, execution_token: nil, error_code: 'interrupted_worker')
  end

  def create_candidates(comparison)
    common = { 'mode' => @run.snapshot.fetch('mode'), 'limitations' => @run.snapshot.fetch('limitations'),
               'review_required' => true, 'operator_is_ground_truth' => false }
    @run.candidates.create!(account_id: @run.account_id, kind: 'regression', proposal: common.merge(
      'discrepancies' => comparison.fetch('discrepancies'), 'expected_behavior_status' => 'requires_fact_review',
      'input_source' => 'run.snapshot', 'human_reply_source' => 'run.human_reply'
    ))
    faq = comparison.fetch('faq_candidates').first
    @run.candidates.create!(account_id: @run.account_id, kind: 'faq', proposal: common.merge(faq)) if faq
  end
end

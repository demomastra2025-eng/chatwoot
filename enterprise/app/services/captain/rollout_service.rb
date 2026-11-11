# frozen_string_literal: true

class Captain::RolloutService
  STEPS = [0, 10, 30, 60, 100].freeze
  GOOD = %w[exemplar equivalent success].freeze
  BAD = %w[error critical discrepancy takeover].freeze
  class NotReady < StandardError; end

  def initialize(assistant)
    @assistant = assistant
    @rollout = Captain::Rollout.for(assistant)
  end

  def summary
    @rollout.reload
    counts = readiness_counts
    { assistant_id: @assistant.id, percentage: @rollout.percentage, accuracy: counts[:accuracy].floor,
      evaluated: counts[:evaluated], stage_clean: counts[:stage_clean], open_critical: counts[:critical], pause: @rollout.pause,
      can_advance: advance_allowed?(counts), counters: counters,
      critical_reviews: evidence.where(kind: 'critical', resolved_at: nil).limit(20).pluck(:id, :created_at) }
  end

  def advance!
    @rollout.with_lock do
      raise NotReady, 'readiness_threshold_not_met' unless summary[:can_advance]

      @rollout.update!(percentage: STEPS[STEPS.index(@rollout.percentage) + 1], stage_started_at: Time.current, pause: { history: pause_history })
    end
    summary
  end

  def pause!(reason:, actor: nil, conversation_id: nil)
    @rollout.with_lock do
      previous = @rollout.pause
      same_actor = previous['user_id'] == actor&.id && previous['conversation_id'] == conversation_id
      return summary if @rollout.percentage.zero? && previous['reason'] == reason && same_actor

      audit = pause_history
      @rollout.update!(percentage: 0, generation: @rollout.generation + 1, stage_started_at: Time.current,
                       pause: { generation: @rollout.generation + 1, history: audit, reason: reason, user_id: actor&.id, actor_name: actor&.name,
                                at: Time.current.iso8601, conversation_id: conversation_id })
    end
    Captain::RolloutSupportJob.perform_later(@rollout.id, @rollout.generation)
    summary
  end

  def resolve!(row, actor:, reason:)
    row.with_lock do
      return if row.resolved_at.present?

      raise ArgumentError, 'resolution_reason_required' if reason.blank? || reason.length > 1000

      row.update!(resolved_at: Time.current, resolved_by_id: actor.id, resolution_reason: reason)
    end
  end

  # rubocop:disable Metrics/ParameterLists
  def record!(conversation:, kind:, source_key:, message: nil, actor: nil, category: nil, correction: nil)
    raise ArgumentError, 'cross_account_evidence' unless conversation.account_id == @assistant.account_id

    @rollout.with_lock do
      row = evidence.find_or_initialize_by(source_key: source_key)
      return row if row.persisted?

      row.assign_attributes(conversation_id: conversation.id, message_id: message&.id, user_id: actor&.id, kind: kind,
                            category: category, correction: correction, generation: @rollout.generation)
      row.save!
      circuit_breaker!(conversation.id)
      row
    end
  end

  # rubocop:enable Metrics/ParameterLists

  private

  def readiness_counts
    bad_dialogs = evidence.where(kind: BAD).select(:conversation_id)
    clean = evidence.where(kind: GOOD).where.not(conversation_id: bad_dialogs)
    evaluated = evidence.where(kind: GOOD + BAD).distinct.count(:conversation_id)
    accuracy = evaluated.zero? ? 0 : 100.0 * clean.distinct.count(:conversation_id) / evaluated
    stage_clean = stage_clean_dialogs(clean)
    { evaluated: evaluated, accuracy: accuracy, stage_clean: stage_clean,
      critical: evidence.where(kind: 'critical', resolved_at: nil).count }
  end

  def counters
    counts = evidence.group(:kind).count
    counts['error'] = counts.values_at('error', 'discrepancy').sum(&:to_i)
    counts['shadow'] = Captain::ShadowTraining::Run.where(account_id: @assistant.account_id, assistant_id: @assistant.id, status: 'completed').count
    selected = { @assistant.id.to_s => { selected: true, generation: @rollout.generation } }
    open_ids = ::Conversation.where(account_id: @assistant.account_id).where.not(status: :resolved).select(:id)
    counts['live'] = Captain::RolloutEnrollment.where(account_id: @assistant.account_id, human_owned: false, conversation_id: open_ids)
                                               .where('cohort @> ?', selected.to_json).count
    counts
  end

  def pause_history
    entries = @rollout.pause.to_h.fetch('history', [])
    @rollout.pause['reason'] ? entries + [@rollout.pause.except('history')] : entries
  end

  def stage_clean_dialogs(clean)
    completed = ::Conversation.where(account_id: @assistant.account_id, status: :resolved).select(:id)
    clean.where(conversation_id: stage_dialogs).where(conversation_id: completed)
         .where(created_at: @rollout.stage_started_at..).distinct.count(:conversation_id)
  end

  def stage_dialogs
    cohort = { @assistant.id.to_s => { selected: true, percentage: @rollout.percentage, generation: @rollout.generation } }
    Captain::RolloutEnrollment.where(account_id: @assistant.account_id, human_owned: false)
                              .where('cohort @> ?', cohort.to_json).select(:conversation_id)
  end

  def advance_allowed?(counts)
    return false unless @rollout.percentage < 100 && counts[:evaluated] >= 50 && counts[:accuracy] >= 85 && counts[:critical].zero?

    @rollout.percentage.zero? || counts[:stage_clean] >= 30
  end

  def evidence
    Captain::RolloutEvidence.where(account_id: @assistant.account_id, assistant_id: @assistant.id)
  end

  def circuit_breaker!(conversation_id)
    recent = evidence.where(created_at: 60.minutes.ago..)
    critical = recent.where(kind: 'critical').count >= 2
    takeovers = recent.where(kind: 'takeover').distinct.count(:conversation_id) >= 5
    return unless critical || takeovers
    return if @rollout.percentage.zero? && @rollout.pause.present?

    pause!(reason: critical ? 'critical_errors' : 'takeover_series', conversation_id: conversation_id)
  end
end

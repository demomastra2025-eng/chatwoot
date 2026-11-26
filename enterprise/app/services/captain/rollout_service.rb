# frozen_string_literal: true

class Captain::RolloutService
  STEPS = [0, 10, 30, 60, 100].freeze
  GOOD = %w[exemplar equivalent booking].freeze
  BAD = %w[error discrepancy critical takeover].freeze

  READY_FOR_ACCOUNT_SQL = <<~SQL.squish.freeze
    WITH per_conv AS (
      SELECT assistant_id,
             conversation_id,
             BOOL_OR(kind IN ('exemplar', 'equivalent', 'booking')) AS has_good,
             BOOL_OR(kind IN ('error', 'discrepancy', 'critical', 'takeover')) AS has_bad,
             COUNT(*) FILTER (WHERE kind = 'critical' AND resolved_at IS NULL) AS open_critical
      FROM captain_rollout_evidence
      WHERE account_id = ? AND assistant_id IN (?)
      GROUP BY assistant_id, conversation_id
    )
    SELECT assistant_id,
           COUNT(*) FILTER (WHERE has_good OR has_bad) AS evaluated,
           COUNT(*) FILTER (WHERE has_good AND NOT has_bad) AS clean,
           COALESCE(SUM(open_critical), 0) AS open_critical
    FROM per_conv
    GROUP BY assistant_id
  SQL

  class NotReady < StandardError; end

  def self.ready_for_account?(account_id)
    assistant_ids = Captain::Assistant.where(account_id: account_id).entry_eligible.pluck(:id)
    return false if assistant_ids.empty?

    sql = ActiveRecord::Base.sanitize_sql_array([READY_FOR_ACCOUNT_SQL, account_id, assistant_ids])
    rows = ActiveRecord::Base.connection.select_all(sql).to_a
    return false if rows.size < assistant_ids.size

    rows.all? do |row|
      evaluated = row['evaluated'].to_i
      evaluated >= 50 && (100.0 * row['clean'].to_i / evaluated) >= 85 && row['open_critical'].to_i.zero?
    end
  end

  def initialize(assistant)
    @assistant = assistant
    @rollout = Captain::Rollout.for(assistant)
  end

  def summary
    @rollout.reload
    counts = readiness_counts
    shadow = shadow_summary
    { assistant_id: @assistant.id, percentage: @rollout.percentage, accuracy: counts[:accuracy].floor,
      evaluated: counts[:evaluated], clean_count: counts[:clean], stage_clean: counts[:stage_clean],
      open_critical: counts[:critical], pause: @rollout.pause, can_advance: advance_allowed?(counts),
      counters: counters(shadow),
      critical_reviews: evidence.where(kind: 'critical', resolved_at: nil).limit(20).pluck(:id, :created_at) }.merge(shadow_summary_fields(shadow))
  end

  def advance!
    @rollout.with_lock do
      raise NotReady, 'readiness_threshold_not_met' unless summary[:can_advance]

      @rollout.update!(percentage: STEPS[STEPS.index(@rollout.percentage) + 1], stage_started_at: Time.current, pause: { history: pause_history })
    end
    summary
  end

  def pause!(reason:, actor: nil, conversation_id: nil)
    enqueued_generation = nil
    @rollout.with_lock do
      enqueued_generation = apply_pause!(reason: reason, actor: actor, conversation_id: conversation_id)
    end
    Captain::RolloutSupportJob.perform_later(@rollout.id, enqueued_generation) if enqueued_generation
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

    enqueued_generation = nil
    row = @rollout.with_lock do
      entry = evidence.find_or_initialize_by(source_key: source_key)
      break entry if entry.persisted?

      entry.assign_attributes(conversation_id: conversation.id, message_id: message&.id, user_id: actor&.id, kind: kind,
                              category: category, correction: correction, generation: @rollout.generation)
      entry.save!
      enqueued_generation = circuit_breaker!(conversation.id)
      entry
    end
    Captain::RolloutSupportJob.perform_later(@rollout.id, enqueued_generation) if enqueued_generation
    row
  end

  # rubocop:enable Metrics/ParameterLists

  private

  def apply_pause!(reason:, actor: nil, conversation_id: nil)
    previous = @rollout.pause
    same_actor = previous['user_id'] == actor&.id && previous['conversation_id'] == conversation_id
    return nil if @rollout.percentage.zero? && previous['reason'] == reason && same_actor

    audit = pause_history
    next_generation = @rollout.generation + 1
    @rollout.update!(percentage: 0, generation: next_generation, stage_started_at: Time.current,
                     pause: { generation: next_generation, history: audit, reason: reason, user_id: actor&.id, actor_name: actor&.name,
                              at: Time.current.iso8601, conversation_id: conversation_id })
    next_generation
  end

  def readiness_counts
    bad_dialogs = evidence.where(kind: BAD).select(:conversation_id)
    clean = evidence.where(kind: GOOD).where.not(conversation_id: bad_dialogs)
    clean_count = clean.distinct.count(:conversation_id)
    evaluated = evidence.where(kind: GOOD + BAD).distinct.count(:conversation_id)
    accuracy = evaluated.zero? ? 0 : 100.0 * clean_count / evaluated
    stage_clean = stage_clean_dialogs(clean)
    { evaluated: evaluated, clean: clean_count, accuracy: accuracy, stage_clean: stage_clean,
      critical: evidence.where(kind: 'critical', resolved_at: nil).count }
  end

  def shadow_summary
    Captain::ShadowTraining::AccuracySummary.new(account: @assistant.account_id, assistant_id: @assistant.id).call
  end

  def shadow_summary_fields(shadow)
    { shadow_accuracy: shadow[:accuracy], shadow_accuracy_percent: shadow[:accuracy_percent],
      evaluated_count: shadow[:evaluated_count], verifiable_count: shadow[:verifiable_count],
      equivalent_count: shadow[:equivalent_count], discrepancy_count: shadow[:discrepancy_count],
      uncertain_count: shadow[:uncertain_count], factual_errors: shadow[:factual_errors], shadow_training: shadow }
  end

  def counters(shadow = shadow_summary)
    counts = evidence.group(:kind).count
    counts['error'] = counts.values_at('error', 'discrepancy').sum(&:to_i)
    counts['shadow'] = shadow[:completed_count]
    counts['uncertain'] = shadow[:uncertain_count]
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
    return nil unless critical || takeovers
    return nil if @rollout.percentage.zero? && @rollout.pause.present?

    apply_pause!(reason: critical ? 'critical_errors' : 'takeover_series', conversation_id: conversation_id)
  end
end

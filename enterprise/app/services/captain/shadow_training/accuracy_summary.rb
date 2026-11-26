# frozen_string_literal: true

# Computes fair Shadow Training accuracy over verifiable runs (`equivalent` + `discrepancy`),
# excluding `uncertain` runs from the denominator so short/unverifiable admin replies
# are never penalized as AI errors.
class Captain::ShadowTraining::AccuracySummary
  FACTUAL_CATEGORIES = %w[price specialist rules availability].freeze

  def initialize(account:, assistant_id: nil, period: nil)
    @account_id = account.is_a?(Integer) ? account : account.id
    @assistant_id = assistant_id
    @period = period
  end

  def call
    grouped = scoped_runs.group(Arel.sql("comparison ->> 'verdict'"), Arel.sql("comparison ->> 'category'")).count
    format_summary(tally_verdicts(grouped))
  end

  private

  def scoped_runs
    scope = Captain::ShadowTraining::Run.where(account_id: @account_id, status: 'completed')
    scope = scope.where(assistant_id: @assistant_id) if @assistant_id.present?
    scope = scope.where(completed_at: @period) if @period.present?
    scope
  end

  def tally_verdicts(grouped)
    tallies = { completed: 0, equivalent: 0, discrepancy: 0, uncertain: 0, factual: FACTUAL_CATEGORIES.index_with(0) }
    grouped.each do |(verdict, category), count|
      tallies[:completed] += count
      record_verdict!(tallies, verdict, category, count)
    end
    tallies
  end

  def record_verdict!(tallies, verdict, category, count)
    case verdict
    when 'equivalent' then tallies[:equivalent] += count
    when 'discrepancy'
      tallies[:discrepancy] += count
      tallies[:factual][category] += count if tallies[:factual].key?(category)
    when 'uncertain' then tallies[:uncertain] += count
    end
  end

  def format_summary(tallies)
    verifiable = tallies[:equivalent] + tallies[:discrepancy]
    {
      completed_count: tallies[:completed],
      evaluated_count: verifiable,
      verifiable_count: verifiable,
      equivalent_count: tallies[:equivalent],
      discrepancy_count: tallies[:discrepancy],
      uncertain_count: tallies[:uncertain],
      accuracy: verifiable.zero? ? nil : (tallies[:equivalent].to_f / verifiable).round(4),
      accuracy_percent: verifiable.zero? ? nil : (100.0 * tallies[:equivalent] / verifiable).round(2),
      factual_errors: tallies[:factual].transform_keys(&:to_sym)
    }
  end
end

# frozen_string_literal: true

# Case text and expected behavior come exclusively from the reviewed synthetic bank.
class Captain::ShadowTraining::RegressionExport
  def self.call(bank:, mapping:, include_pending: false)
    raise ArgumentError, 'Expected a version 1 case bank' unless bank.fetch('schema_version') == 1

    candidates(bank, include_pending).find(candidate_ids(mapping))
    cases = bank.fetch('cases').index_by { |item| item.fetch('id') }
    bank.merge('cases' => mapping.values.map { |case_id| cases.fetch(case_id) })
  end

  def self.candidate_ids(mapping)
    unless mapping.is_a?(Hash) && mapping.present? && mapping.values.uniq.size == mapping.size
      raise ArgumentError, 'CASE_MAP must map candidate ids to distinct case ids'
    end
    raise ArgumentError, 'Candidate ids must be positive integers' unless mapping.keys.all? { |id| id.match?(/\A[1-9]\d*\z/) }

    mapping.keys.map(&:to_i)
  end

  def self.candidates(bank, include_pending)
    statuses = Captain::ShadowTraining::Candidate::CLOSED_STATUSES
    statuses += ['pending'] if include_pending
    account_id = bank.fetch('account_id')
    Captain::ShadowTraining::Candidate.joins(:run).where(
      account_id: account_id, kind: 'regression', status: statuses,
      captain_shadow_training_runs: { account_id: account_id, assistant_id: bank.fetch('assistant_id') }
    )
  end
  private_class_method :candidate_ids, :candidates
end

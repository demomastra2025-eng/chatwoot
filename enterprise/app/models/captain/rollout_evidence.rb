# frozen_string_literal: true

class Captain::RolloutEvidence < ApplicationRecord
  self.table_name = 'captain_rollout_evidence'
  KINDS = %w[exemplar error critical equivalent discrepancy success takeover booking].freeze
  validates :kind, inclusion: { in: KINDS }
  validates :category, inclusion: { in: %w[price scheduling tone critical] }, allow_nil: true
  validates :correction, length: { maximum: 1000 }
end

# frozen_string_literal: true

class Captain::Rollout < ApplicationRecord
  self.table_name = 'captain_rollouts'
  belongs_to :account
  belongs_to :assistant, class_name: 'Captain::Assistant'
  validates :percentage, inclusion: { in: [0, 10, 30, 60, 100] }

  def self.for(assistant)
    create_or_find_by!(account_id: assistant.account_id, assistant_id: assistant.id) do |row|
      row.stage_started_at = Time.current
    end
  end
end

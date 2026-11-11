class AddCaptainRolloutResolutionAudit < ActiveRecord::Migration[7.1]
  def change
    add_column :captain_rollout_evidence, :resolved_by_id, :bigint
    add_column :captain_rollout_evidence, :resolution_reason, :text
  end
end

class AddShadowTrainingSamplingControls < ActiveRecord::Migration[7.1]
  def change
    add_column :accounts, :shadow_training_settings, :jsonb, default: {}, null: false
    add_column :messages, :shadow_training_capture_reason, :string
    # nil means this turn has not been sampled yet.
    add_column :messages, :shadow_training_sampled, :boolean # rubocop:disable Rails/ThreeStateBooleanColumn
    add_column :messages, :shadow_training_prefetch_request_id, :string
    add_column :captain_shadow_training_runs, :completed_at, :datetime
    add_index :captain_shadow_training_runs, [:account_id, :status, :completed_at], name: 'idx_shadow_training_monthly_completed'
  end
end

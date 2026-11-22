class AddShadowTrainingSamplingControls < ActiveRecord::Migration[7.1]
  disable_ddl_transaction!

  def change
    add_column :accounts, :shadow_training_settings, :jsonb, default: {}, null: false, if_not_exists: true
    add_column :messages, :shadow_training_capture_reason, :string, if_not_exists: true
    # nil means this turn has not been sampled yet.
    add_column :messages, :shadow_training_sampled, :boolean, if_not_exists: true # rubocop:disable Rails/ThreeStateBooleanColumn
    add_column :messages, :shadow_training_prefetch_request_id, :string, if_not_exists: true
    add_column :captain_shadow_training_runs, :completed_at, :datetime, if_not_exists: true
    add_index :captain_shadow_training_runs, [:account_id, :status, :completed_at],
              name: 'idx_shadow_training_monthly_completed', algorithm: :concurrently, if_not_exists: true
  end
end

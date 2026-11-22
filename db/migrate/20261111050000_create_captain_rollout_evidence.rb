class CreateCaptainRolloutEvidence < ActiveRecord::Migration[7.1]
  # rubocop:disable Metrics/AbcSize, Metrics/MethodLength
  def change
    create_table :captain_rollouts do |t|
      t.bigint :account_id, null: false
      t.bigint :assistant_id, null: false
      t.integer :percentage, null: false, default: 0
      t.integer :generation, null: false, default: 0
      t.datetime :stage_started_at, null: false
      t.jsonb :pause, null: false, default: {}
      t.timestamps
    end
    add_index :captain_rollouts, [:account_id, :assistant_id], unique: true
    reversible do |dir|
      dir.up do
        execute <<~SQL.squish
          INSERT INTO captain_rollouts (account_id, assistant_id, percentage, generation, stage_started_at, pause, created_at, updated_at)
          SELECT account_id,
                 id,
                 100,
                 0,
                 COALESCE(created_at, TIMESTAMP '2020-01-01 00:00:00'),
                 '{}'::jsonb,
                 NOW(),
                 NOW()
          FROM captain_assistants
          ON CONFLICT (account_id, assistant_id) DO NOTHING
        SQL
      end
    end
    create_table :captain_rollout_evidence do |t|
      t.bigint :account_id, null: false
      t.bigint :assistant_id, null: false
      t.bigint :conversation_id, null: false
      t.bigint :message_id
      t.bigint :user_id
      t.string :source_key, null: false
      t.string :kind, null: false
      t.string :category
      t.text :correction
      t.datetime :resolved_at
      t.integer :generation, null: false, default: 0
      t.timestamps
    end
    add_index :captain_rollout_evidence, [:account_id, :source_key], unique: true
    add_index :captain_rollout_evidence, [:assistant_id, :created_at]
    create_table :captain_rollout_enrollments do |t|
      t.bigint :account_id, null: false
      t.bigint :conversation_id, null: false
      t.jsonb :cohort, null: false, default: {}
      t.boolean :human_owned, null: false, default: false
      t.timestamps
    end
    add_index :captain_rollout_enrollments, :conversation_id, unique: true
  end
  # rubocop:enable Metrics/AbcSize, Metrics/MethodLength
end

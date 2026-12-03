class CreateTelephonyAutodialer < ActiveRecord::Migration[7.2]
  def change
    create_settings
    create_attempts
    create_callback_receipts
    create_clips
    add_autodialer_foreign_keys
  end

  private

  def create_settings
    create_table :telephony_autodialer_settings do |t|
      t.references :account, null: false, index: { unique: true }
      t.boolean :enabled, null: false, default: false
      t.integer :lead_minutes, null: false, default: 120
      t.integer :retry_delay_minutes, null: false, default: 15
      t.integer :max_attempts, null: false, default: 2
      t.integer :concurrency_limit, null: false, default: 1
      t.boolean :amd_enabled, null: false, default: false
      t.jsonb :quiet_hours, null: false, default: {
        days: [1, 2, 3, 4, 5], starts_at: '09:00', ends_at: '20:00', timezone: 'Asia/Almaty'
      }
      t.string :voice_id_ru
      t.string :voice_id_kk
      t.text :script_template_ru
      t.text :script_template_kk
      t.string :allowlisted_numbers, array: true, null: false, default: []
      t.timestamps
    end
  end

  def create_attempts
    create_table :telephony_autodialer_attempts do |t|
      # Keep the original visit and recipient IDs even if the source records are deleted.
      t.references :account, null: false, index: false
      t.bigint :appointment_id, null: false
      t.bigint :contact_id
      t.bigint :conversation_id
      t.string :appointment_version, limit: 64, null: false
      t.integer :attempt_number, null: false
      t.string :status, null: false, default: 'queued'
      add_dispatch_fields(t)
      t.timestamps
      t.index [:account_id, :appointment_id, :attempt_number], unique: true, name: :idx_autodialer_visit_attempt
      t.index [:account_id, :scheduled_at, :id], name: :idx_autodialer_account_history
      t.index [:scheduled_at, :id], where: "status = 'queued'", name: :idx_autodialer_queue
      t.index :idempotency_key, unique: true
      t.index :line_reserved, unique: true, where: 'line_reserved', name: :idx_autodialer_pilot_line
      t.check_constraint 'attempt_number IN (1, 2)', name: :autodialer_attempt_number
    end
  end

  def add_dispatch_fields(table)
    table.uuid :idempotency_key, null: false
    table.string :ari_channel_id, null: false
    table.string :sip_channel_id
    table.integer :sip_hangup_cause
    table.string :sip_reason
    table.string :dtmf_digit, limit: 1
    table.string :reason
    table.string :language, limit: 2
    table.string :clip_sha256, limit: 64
    table.boolean :line_reserved, null: false, default: false
    table.datetime :scheduled_at, null: false
    table.datetime :started_at
    table.datetime :completed_at
  end

  def create_callback_receipts
    create_table :telephony_autodialer_callback_receipts do |t|
      t.references :attempt, null: false, index: true
      t.string :event_id, limit: 128, null: false
      t.string :body_sha256, limit: 64, null: false
      t.string :result, null: false
      t.timestamps
      t.index :event_id, unique: true
    end
  end

  def create_clips
    create_table :telephony_autodialer_clips do |t|
      t.references :account, null: false, index: false
      t.string :language, limit: 2, null: false
      t.string :input_sha256, limit: 64, null: false
      t.string :sha256, limit: 64
      t.integer :duration_ms
      t.timestamps
      t.index [:account_id, :input_sha256], unique: true
    end
  end

  def add_autodialer_foreign_keys
    add_foreign_key :telephony_autodialer_settings, :accounts, on_delete: :cascade, validate: false
    add_foreign_key :telephony_autodialer_attempts, :accounts, on_delete: :cascade, validate: false
    add_foreign_key :telephony_autodialer_callback_receipts, :telephony_autodialer_attempts,
                    column: :attempt_id, on_delete: :cascade, validate: false
    add_foreign_key :telephony_autodialer_clips, :accounts, on_delete: :cascade, validate: false
  end
end

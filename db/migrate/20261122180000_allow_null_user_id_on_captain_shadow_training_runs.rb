# frozen_string_literal: true

class AllowNullUserIdOnCaptainShadowTrainingRuns < ActiveRecord::Migration[7.1]
  disable_ddl_transaction!

  LOCK_TIMEOUT = '4s'
  LOCK_ATTEMPTS = 5

  def up
    with_short_lock_timeout do
      change_column_null :captain_shadow_training_runs, :user_id, true
    end
  end

  def down
    if select_value('SELECT 1 FROM captain_shadow_training_runs WHERE user_id IS NULL LIMIT 1').present?
      raise ActiveRecord::IrreversibleMigration, 'Cannot restore NOT NULL on captain_shadow_training_runs.user_id while NULL rows exist'
    end

    with_short_lock_timeout do
      change_column_null :captain_shadow_training_runs, :user_id, false
    end
  end

  private

  def with_short_lock_timeout
    attempt = 0
    begin
      attempt += 1
      transaction do
        execute("SET LOCAL lock_timeout = '#{LOCK_TIMEOUT}'")
        yield
      end
    rescue ActiveRecord::LockWaitTimeout
      raise if attempt >= LOCK_ATTEMPTS

      sleep(attempt)
      retry
    end
  end
end

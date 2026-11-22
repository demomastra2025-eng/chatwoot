class AddCaptainRolloutResolutionAudit < ActiveRecord::Migration[7.1]
  disable_ddl_transaction!

  LOCK_TIMEOUT = '4s'.freeze
  LOCK_ATTEMPTS = 5

  def up
    with_short_lock_timeout do
      execute <<~SQL.squish
        ALTER TABLE captain_rollout_evidence
          ADD COLUMN IF NOT EXISTS resolved_by_id bigint,
          ADD COLUMN IF NOT EXISTS resolution_reason text
      SQL
    end
  end

  def down
    with_short_lock_timeout do
      execute <<~SQL.squish
        ALTER TABLE captain_rollout_evidence
          DROP COLUMN IF EXISTS resolution_reason,
          DROP COLUMN IF EXISTS resolved_by_id
      SQL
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

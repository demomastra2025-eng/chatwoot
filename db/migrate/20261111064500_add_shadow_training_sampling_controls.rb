class AddShadowTrainingSamplingControls < ActiveRecord::Migration[7.1]
  disable_ddl_transaction!

  LOCK_TIMEOUT = '4s'.freeze
  LOCK_ATTEMPTS = 5
  INDEX_NAME = 'idx_shadow_training_monthly_completed'.freeze

  def up
    with_short_lock_timeout do
      add_column :accounts, :shadow_training_settings, :jsonb, default: {}, null: false, if_not_exists: true
    end
    with_short_lock_timeout do
      # nil shadow_training_sampled means the turn has not been sampled yet.
      execute <<~SQL.squish
        ALTER TABLE messages
          ADD COLUMN IF NOT EXISTS shadow_training_capture_reason character varying,
          ADD COLUMN IF NOT EXISTS shadow_training_sampled boolean,
          ADD COLUMN IF NOT EXISTS shadow_training_prefetch_request_id character varying
      SQL
    end
    with_short_lock_timeout do
      add_column :captain_shadow_training_runs, :completed_at, :datetime, if_not_exists: true
    end
    ensure_monthly_completed_index!
  end

  def down
    with_session_lock_timeout do
      execute "DROP INDEX CONCURRENTLY IF EXISTS #{quote_table_name(INDEX_NAME)}"
    end
    with_short_lock_timeout do
      execute 'ALTER TABLE captain_shadow_training_runs DROP COLUMN IF EXISTS completed_at'
    end
    with_short_lock_timeout do
      execute <<~SQL.squish
        ALTER TABLE messages
          DROP COLUMN IF EXISTS shadow_training_prefetch_request_id,
          DROP COLUMN IF EXISTS shadow_training_sampled,
          DROP COLUMN IF EXISTS shadow_training_capture_reason
      SQL
    end
    with_short_lock_timeout do
      execute 'ALTER TABLE accounts DROP COLUMN IF EXISTS shadow_training_settings'
    end
  end

  private

  def ensure_monthly_completed_index!
    with_session_lock_timeout do
      repair_invalid_monthly_completed_index!
      add_index :captain_shadow_training_runs, [:account_id, :status, :completed_at],
                name: INDEX_NAME, algorithm: :concurrently, if_not_exists: true
      definition = monthly_completed_index_definition
      unless definition && definition['indisvalid'] && definition['indisready'] && definition['indislive']
        raise ActiveRecord::MigrationError, "#{INDEX_NAME} is not ready and valid"
      end
    end
  end

  def repair_invalid_monthly_completed_index!
    definition = monthly_completed_index_definition
    return unless definition && !definition['indisvalid']

    execute "DROP INDEX CONCURRENTLY IF EXISTS #{quote_table_name(INDEX_NAME)}"
  end

  def monthly_completed_index_definition
    select_one <<~SQL.squish
      SELECT idx.indisvalid, idx.indisready, idx.indislive
      FROM pg_index idx
      WHERE idx.indexrelid = to_regclass(quote_ident(current_schema()) || '.#{INDEX_NAME}')
        AND idx.indrelid = to_regclass(quote_ident(current_schema()) || '.captain_shadow_training_runs')
    SQL
  end

  def with_session_lock_timeout
    previous_lock_timeout = select_value('SHOW lock_timeout')
    execute "SET lock_timeout = '#{LOCK_TIMEOUT}'"
    yield
  ensure
    execute "SET lock_timeout = #{connection.quote(previous_lock_timeout)}" if previous_lock_timeout
  end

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

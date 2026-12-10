class AddAccountStartedAtIndexToTelephonyCallSessions < ActiveRecord::Migration[7.1]
  disable_ddl_transaction!

  def change
    add_index :telephony_call_sessions,
              [:account_id, :started_at],
              name: 'index_telephony_call_sessions_on_account_started_at',
              algorithm: :concurrently,
              if_not_exists: true
  end
end

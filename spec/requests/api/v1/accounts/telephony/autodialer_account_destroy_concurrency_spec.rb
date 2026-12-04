require 'rails_helper'

RSpec.describe 'Autodialer account destruction concurrency', type: :request do
  self.use_transactional_tests = false

  let(:due_at) { ActiveSupport::TimeZone['Asia/Almaty'].local(2026, 12, 1, 10) }

  around { |example| travel_to(due_at) { example.run } }

  it 'returns 404 and leaves zero orphaned settings when Account#destroy locks first and AutodialerController#update races concurrently' do
    doomed_account = create(:account)
    doomed_account.enable_features!('channel_voice')
    administrator = create(:user, account: doomed_account, role: :administrator)
    headers = administrator.create_new_auth_token
    healthy_account = create_healthy_account_with_due_visit

    destroy_locked = Queue.new
    release_destroy = Queue.new
    destroyer = start_paused_destroy(doomed_account.id, destroy_locked, release_destroy)
    destroy_pid = Timeout.timeout(15) { destroy_locked.pop }
    releaser = release_when_accounts_lock_waits(destroy_pid, release_destroy)

    patch "/api/v1/accounts/#{doomed_account.id}/telephony/autodialer",
          params: { autodialer: { enabled: true } }, headers: headers, as: :json

    [destroyer, releaser].each { |thread| Timeout.timeout(20) { thread.value } }

    expect(response).to have_http_status(:not_found)
    expect(Account.exists?(doomed_account.id)).to be false
    expect(Telephony::Autodialer::Setting.where(account_id: doomed_account.id).count).to eq(0)
    expect { Telephony::Autodialer::Scheduler.new.perform }.to have_enqueued_job(Telephony::Autodialer::DispatchJob)
    expect(Telephony::Autodialer::Attempt.where(account_id: healthy_account.id).count).to eq(1)
  ensure
    release_destroy << true if release_destroy
    [destroyer, releaser].compact.each { |thread| thread.join(20) }
  end

  it 'destroys a newly enabled setting when Setting upsert locks first and Account#destroy waits on the account lock' do
    doomed_account = create(:account)
    doomed_account.enable_features!('channel_voice')
    healthy_account = create_healthy_account_with_due_visit

    update_locked = Queue.new
    release_update = Queue.new
    destroy_pid = Queue.new
    updater = start_paused_setting_enable(doomed_account.id, update_locked, release_update)
    Timeout.timeout(15) { update_locked.pop }

    destroyer = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        destroy_pid << connection.select_value('SELECT pg_backend_pid()')
        account = Account.find(doomed_account.id)
        account.autodialer_setting # Preload nil to verify lock! clears stale association cache.
        account.destroy!
      end
    end

    wait_for_backend_lock(Timeout.timeout(15) { destroy_pid.pop })
    release_update << true
    [updater, destroyer].each { |thread| Timeout.timeout(20) { thread.value } }

    expect(Account.exists?(doomed_account.id)).to be false
    expect(Telephony::Autodialer::Setting.where(account_id: doomed_account.id).count).to eq(0)
    expect { Telephony::Autodialer::Scheduler.new.perform }.to have_enqueued_job(Telephony::Autodialer::DispatchJob)
    expect(Telephony::Autodialer::Attempt.where(account_id: healthy_account.id).count).to eq(1)
  ensure
    release_update << true if release_update
    [updater, destroyer].compact.each { |thread| thread.join(20) }
  end

  def create_healthy_account_with_due_visit
    healthy = create(:account)
    healthy.enable_features!('channel_voice')
    create(:telephony_autodialer_setting, account: healthy, enabled: true)
    create(:scheduling_appointment, account: healthy, starts_at: 2.hours.from_now, ends_at: 150.minutes.from_now, status: 'scheduled')
    healthy
  end

  def start_paused_destroy(account_id, destroy_locked, release_destroy)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        pid = connection.select_value('SELECT pg_backend_pid()')
        account = Account.find(account_id)
        account.define_singleton_method(:lock_for_destroy) do
          super()
          destroy_locked << pid
          Timeout.timeout(15) { release_destroy.pop }
        end
        account.destroy!
      end
    end
  end

  def start_paused_setting_enable(account_id, update_locked, release_update)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        Account.find(account_id).with_lock do
          update_locked << true
          Timeout.timeout(15) { release_update.pop }
          Telephony::Autodialer::Setting.find_or_initialize_by(account_id: account_id).update!(enabled: true)
        end
      end
    end
  end

  def release_when_accounts_lock_waits(destroy_pid, release_destroy)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        Timeout.timeout(15) do
          loop do
            waiting = connection.select_value(<<~SQL.squish)
              SELECT 1 FROM pg_stat_activity
              WHERE pid <> #{Integer(destroy_pid)}
                AND wait_event_type = 'Lock'
                AND query ILIKE '%FROM "accounts"%'
                AND query ILIKE '%FOR UPDATE%'
              LIMIT 1
            SQL
            break if waiting

            sleep 0.02
          end
        end
      ensure
        release_destroy << true
      end
    end
  end

  def wait_for_backend_lock(backend_pid)
    Timeout.timeout(15) do
      loop do
        waiting = ActiveRecord::Base.connection.select_value(
          "SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{Integer(backend_pid)}"
        )
        break if waiting == 'Lock'

        sleep 0.02
      end
    end
  end
end

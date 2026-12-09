require 'rails_helper'

RSpec.describe Integrations::Medelement::ReceptionsDeltaJob do
  let(:account) { create(:account).tap { |record| record.enable_features!('scheduling') } }
  let(:hook) { create(:integrations_hook, :medelement, account: account) }
  let(:delta_lock) { instance_double(Redis::LockManager, lock: true, unlock: true, renew: true) }
  let(:poller) { instance_double(Integrations::Medelement::ReceptionsDeltaService, perform: true) }

  before do
    hook.update!(settings: hook.settings.merge('incremental_receptions_enabled' => true))
    allow(Redis::LockManager).to receive(:new).and_return(delta_lock)
    allow(Integrations::Medelement::ReceptionsDeltaService).to receive(:new).and_return(poller)
  end

  it 'keeps one poll per hook without acquiring the long full-sync mutex' do
    described_class.perform_now(hook.id)

    expect(delta_lock).to have_received(:lock).with("MEDELEMENT_RECEPTIONS_DELTA_MUTEX::#{hook.id}", 30.minutes)
    expect(delta_lock).to have_received(:lock).once
    expect(poller).to have_received(:perform).once
    expect(delta_lock).to have_received(:unlock).once
  end

  it 'does not start a second poll when the per-hook lock is held' do
    allow(delta_lock).to receive(:lock).and_return(false)

    described_class.perform_now(hook.id)

    expect(poller).not_to have_received(:perform)
    expect(delta_lock).not_to have_received(:unlock)
  end

  it 'backs off on rate limiting and restores the interval after a successful poll' do
    lower_bound = 10.minutes.ago
    cursor = Integrations::Medelement::SyncCursor.create!(
      hook: hook, name: 'receptions_delta', value: lower_bound
    )
    allow(poller).to receive(:perform).and_raise(
      Integrations::Medelement::Client::ApiError.new('rate limited', status: 429)
    )
    described_class.perform_now(hook.id)
    cursor.reload
    expect(cursor.current_interval_seconds).to be_between(121, 173)
    expect(cursor.value).to be_within(1.second).of(lower_bound)
    expect(cursor.last_success_at).to be_nil

    cursor.update!(last_poll_at: 3.minutes.ago)
    allow(poller).to receive(:perform) do
      cursor.update!(current_interval_seconds: 60, last_poll_at: Time.current)
    end
    described_class.perform_now(hook.id)
    expect(cursor.reload.current_interval_seconds).to eq(60)
  end

  it 'schedules capped rate-limit retries at different times for different hooks', :aggregate_failures do
    second_account = create(:account).tap { |record| record.enable_features!('scheduling') }
    second_hook = create(:integrations_hook, :medelement, account: second_account)
    hooks = [hook, second_hook]
    started_at = ActiveSupport::TimeZone['Asia/Almaty'].parse('2026-11-02 14:10:00')
    cursors = hooks.map do |integration|
      Integrations::Medelement::SyncCursor.create!(
        hook: integration, name: 'receptions_delta', current_interval_seconds: 300, last_poll_at: started_at - 6.minutes
      )
    end
    allow(poller).to receive(:perform).and_raise(Integrations::Medelement::Client::RateLimitedError.new(retry_after_ms: 60_000))

    travel_to(started_at) { hooks.each { |integration| described_class.perform_now(integration.id) } }

    intervals = cursors.map { |cursor| cursor.reload.current_interval_seconds }
    expect(intervals).to all(be_between(301, 353))
    expect(intervals.uniq.size).to eq(hooks.size)
    cursors.zip(intervals).each do |cursor, interval|
      expect(described_class).to have_been_enqueued.with(cursor.hook_id).on_queue('medelement_delta').at(started_at + interval.seconds)
    end

    travel_to(started_at + 300.seconds) { hooks.each { |integration| described_class.perform_now(integration.id) } }
    expect(poller).to have_received(:perform).twice
  end

  it 'continues polling while another full sync holds the account mutex' do
    key = format(Redis::Alfred::MEDELEMENT_SYNC_MUTEX, account_id: account.id)
    Redis::Alfred.set(key, 'full-sync-test-owner', ex: 60)

    described_class.perform_now(hook.id)

    expect(poller).to have_received(:perform).once
    expect(Redis::Alfred.get(key)).to eq('full-sync-test-owner')
  ensure
    Redis::Alfred.delete_if_value(key, 'full-sync-test-owner') if key
  end

  it 'does not report a provider error when the integration changes during a poll' do
    allow(poller).to receive(:perform).and_raise(Integrations::Medelement::ReceptionsDeltaService::IntegrationChangedError)

    described_class.perform_now(hook.id)

    expect(Integrations::Medelement::DeltaMiss.where(hook: hook)).to be_empty
    expect(Integrations::Medelement::SyncCursor.where(hook: hook)).to be_empty
  end

  it 'caps repeated retryable failures at five minutes' do
    allow(poller).to receive(:perform).and_raise(
      Integrations::Medelement::Client::ApiError.new('server failure', status: 503)
    )

    4.times do
      cursor = Integrations::Medelement::SyncCursor.find_by(hook: hook)
      cursor&.update!(last_poll_at: 6.minutes.ago)
      described_class.perform_now(hook.id)
    end

    expect(Integrations::Medelement::SyncCursor.find_by!(hook: hook).current_interval_seconds).to eq(300)
  end

  it 'self-schedules sub-minute polls during working hours and pauses self-chaining during clinic off-hours' do
    hook.update!(settings: hook.settings.merge('incremental_receptions_interval_seconds' => 30))

    travel_to ActiveSupport::TimeZone['Asia/Almaty'].parse('2026-11-02 14:10:00') do
      expect { described_class.perform_now(hook.id) }.to have_enqueued_job(described_class).with(hook.id)
    end

    ActiveJob::Base.queue_adapter.enqueued_jobs.clear

    travel_to ActiveSupport::TimeZone['Asia/Almaty'].parse('2026-11-02 22:10:00') do
      expect { described_class.perform_now(hook.id) }.not_to have_enqueued_job(described_class)
    end
  end

  it 'doubles backoff only once when DB reconnect retries record_poll_error! after a 503 failure (M3)' do
    cursor = Integrations::Medelement::SyncCursor.create!(
      hook: hook, name: 'receptions_delta', current_interval_seconds: 60, last_poll_at: 2.minutes.ago
    )
    allow(poller).to receive(:perform).and_raise(
      Integrations::Medelement::Client::ApiError.new('service unavailable', status: 503)
    )
    allow(Integrations::Medelement::DbConnection).to receive(:open_transactions_zero?).and_return(true)
    allow(Integrations::Medelement::DbConnection).to receive(:reset_connection!)
    audit_calls = 0
    allow(Integrations::Medelement::DeltaMissAudit).to receive(:new).and_wrap_original do |orig_new, **kwargs|
      audit = orig_new.call(**kwargs)
      allow(audit).to receive(:record_poll_error!).and_wrap_original do |orig, *args, **options|
        audit_calls += 1
        raise ActiveRecord::ConnectionNotEstablished, 'connection lost' if audit_calls == 1

        orig.call(*args, **options)
      end
      audit
    end

    described_class.perform_now(hook.id)

    expect(audit_calls).to eq(2)
    expect(cursor.reload.current_interval_seconds).to eq(120)
    expect(Integrations::Medelement::DeltaMiss.where(hook: hook, kind: 'poll_error').count).to eq(1)
  end

  describe 'Redis cron schedule sync after PG disconnect during 503 backoff reset (QA R3 M4)' do
    self.use_transactional_tests = false

    it 're-runs CronScheduleService#sync! on retry and reconciles stale Redis cron schedules' do
      acc = create(:account).tap { |record| record.enable_features!('scheduling') }
      hk = create(:integrations_hook, :medelement, account: acc)
      hk.update!(settings: hk.settings.merge('incremental_receptions_enabled' => true))
      delta_cursor = Integrations::Medelement::SyncCursor.create!(
        hook: hk, name: 'receptions_delta', current_interval_seconds: 60, last_poll_at: 2.minutes.ago
      )
      backoff_cursor = Integrations::Medelement::SyncCursor.create!(
        hook: hk, name: Integrations::Medelement::Configuration::FULL_SWEEP_BACKOFF_CURSOR_NAME, current_interval_seconds: 240
      )
      failing_poller = instance_double(Integrations::Medelement::ReceptionsDeltaService)
      allow(Integrations::Medelement::ReceptionsDeltaService).to receive(:new).and_return(failing_poller)
      allow(failing_poller).to receive(:perform).and_raise(
        Integrations::Medelement::Client::ApiError.new('service unavailable', status: 503)
      )

      sync_calls = 0
      cron_service = instance_double(Integrations::Medelement::CronScheduleService)
      allow(Integrations::Medelement::CronScheduleService).to receive(:new).with(hook: hk).and_return(cron_service)
      allow(cron_service).to receive(:sync!) do
        sync_calls += 1
        expect(ActiveRecord::Base.connection.open_transactions).to eq(0)
        if sync_calls == 1
          pid = ActiveRecord::Base.connection.select_value('SELECT pg_backend_pid()').to_i
          Thread.new do
            ActiveRecord::Base.connection_pool.with_connection { |c| c.execute("SELECT pg_terminate_backend(#{pid})") }
          end.join
          ActiveRecord::Base.connection.select_value('SELECT 1')
        end
        true
      end

      described_class.perform_now(hk.id)

      expect(delta_cursor.reload.current_interval_seconds).to eq(120)
      expect(backoff_cursor.reload.current_interval_seconds).to eq(120)
      expect(sync_calls).to eq(2)

      # Also verify a brand-new DeltaMissAudit instance reconciles Redis cron if Redis still holds */4 while DB is 120s.
      allow(Integrations::Medelement::CronScheduleService).to receive(:cron_enabled?).and_return(true)
      stale_job = instance_double(Sidekiq::Cron::Job, cron: '*/4 * * * *')
      allow(Sidekiq::Cron::Job).to receive(:find).with("integrations_medelement_hook_#{hk.id}_realtime").and_return(stale_job)
      Integrations::Medelement::DeltaMissAudit.new(hook: hk).reset_full_sweep_backoff!(reason: 'retry')
      expect(sync_calls).to eq(3)
    ensure
      ActiveRecord::Base.connection_pool.release_connection
    end
  end

  describe 'publishing the full-sweep schedule after a completed poll' do
    let(:cron_class) { Integrations::Medelement::CronScheduleService }
    let(:schedule_service) { cron_class.new(hook: hook) }
    let(:schedule_name) { "#{cron_class.job_name_for(hook.id)}_realtime" }
    let(:configuration) { Integrations::Medelement::Configuration.new(hook: hook) }
    let!(:cursor) do
      Integrations::Medelement::SyncCursor.create!(
        hook: hook, name: 'receptions_delta', value: 10.minutes.ago, last_poll_at: 10.minutes.ago, last_success_at: 10.minutes.ago
      )
    end
    let!(:backoff) do
      Integrations::Medelement::SyncCursor.create!(
        hook: hook, name: Integrations::Medelement::DeltaMissAudit::BACKOFF_CURSOR_NAME, current_interval_seconds: 900
      )
    end

    before do
      provider = instance_double(Integrations::Medelement::Client, receptions_by_update_date: [])
      allow(Integrations::Medelement::Client).to receive(:new).and_return(provider)
      allow(Integrations::Medelement::ReceptionsDeltaService).to receive(:new).and_call_original
      allow(cron_class).to receive(:cron_enabled?).and_return(true)
      schedule_service.sync!
    end

    after { schedule_service.destroy! }

    [RedisClient::ReadTimeoutError, Redis::TimeoutError].each do |error|
      it "commits before publishing and retries a schedule after #{error.name} (M2)", :aggregate_failures do
        original_cron = configuration.receptions_sync_cron_expression
        candidate = Integrations::Medelement::DeltaMissCandidate.create!(
          hook: hook, reception_code: 'rx-m2', kind: 'changed', change_marker: 'new-marker', detected_at: 3.minutes.ago, changed_fields: ['status']
        )
        transaction_depth = ApplicationRecord.connection.open_transactions
        allow(cron_class).to receive(:new).with(hook: hook).and_return(schedule_service)
        allow(schedule_service).to receive(:sync!) do
          expect(ApplicationRecord.connection.open_transactions).to eq(transaction_depth)
          raise error, 'schedule write timed out'
        end

        expect(described_class.perform_now(hook.id)).to include(complete: true)
        expect(cursor.reload.value).to be_within(2.seconds).of(Time.current)
        expect(backoff.reload.current_interval_seconds).to eq(120)
        expect(Integrations::Medelement::DeltaMissCandidate.exists?(candidate.id)).to be(false)
        expect(Integrations::Medelement::DeltaMiss.where(hook: hook).pluck(:classification)).to eq(['unexplained'])
        expect(Sidekiq::Cron::Job.find(schedule_name).cron).to eq(original_cron)

        allow(schedule_service).to receive(:sync!).and_call_original
        travel 2.minutes do
          expect(described_class.perform_now(hook.id)).to include(complete: true)
        end

        expect(Integrations::Medelement::DeltaMiss.where(hook: hook).pluck(:classification)).to eq(['unexplained'])
        expect(Sidekiq::Cron::Job.find(schedule_name).cron).to eq(configuration.receptions_sync_cron_expression)
      end
    end

    it 'restores the committed longer interval after a rollback left Redis on the shorter schedule (M2)', :aggregate_failures do
      expected_cron = configuration.receptions_sync_cron_expression
      backoff.update!(current_interval_seconds: 120)
      schedule_service.sync!
      expect(Sidekiq::Cron::Job.find(schedule_name).cron).not_to eq(expected_cron)
      backoff.update!(current_interval_seconds: 900)

      expect(described_class.perform_now(hook.id)).to include(complete: true)

      expect(Sidekiq::Cron::Job.find(schedule_name).cron).to eq(expected_cron)
      expect(backoff.reload.current_interval_seconds).to eq(900)
      expect(Integrations::Medelement::DeltaMiss.where(hook: hook)).to be_empty
    end

    it 'aborts on a local Redis client error while renewing the poll lease (M2)' do
      original_watermark = cursor.value
      allow(delta_lock).to receive(:renew).and_raise(RedisClient::ReadTimeoutError, 'renewal timed out')

      expect(described_class.perform_now(hook.id)).to include(complete: false)
      expect(cursor.reload.value).to eq(original_watermark)
      expect(Integrations::Medelement::DeltaMiss.where(hook: hook)).to be_empty
    end
  end
end

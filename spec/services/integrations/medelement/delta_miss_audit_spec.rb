require 'rails_helper'

RSpec.describe Integrations::Medelement::DeltaMissAudit do
  include ActiveSupport::Testing::TimeHelpers

  let(:account) { create(:account).tap { |record| record.enable_features!('scheduling') } }
  let(:hook) { create(:integrations_hook, :medelement, account: account) }
  let(:audit) { described_class.new(hook: hook) }

  before do
    hook.update!(settings: hook.settings.merge('incremental_receptions_enabled' => true))
    Integrations::Medelement::SyncCursor.create!(
      hook: hook, name: 'receptions_delta', value: 1.minute.ago, last_success_at: Time.current
    )
  end

  def record_change
    audit.record_change!(
      reception_code: 'reception-1', change_marker: 'marker-1', kind: 'changed',
      changed_fields: %w[starts_at status]
    )
  end

  def complete_delta_poll!
    Integrations::Medelement::SyncCursor.find_by!(hook: hook, name: 'receptions_delta').update!(
      value: Time.current, last_success_at: Time.current, last_poll_at: Time.current
    )
  end

  it 'records one unexplained miss after a complete poll and the grace period' do
    record_change
    record_change
    travel 2.minutes + 1.second do
      complete_delta_poll!
      audit.resolve_candidates!(poll_completed_at: Time.current)
    end

    miss = Integrations::Medelement::DeltaMiss.find_by!(hook: hook)
    expect(miss).to have_attributes(classification: 'unexplained', kind: 'changed')
    expect(miss.changed_fields).to eq(%w[starts_at status])
    expect(Integrations::Medelement::DeltaMiss.where(hook: hook).count).to eq(1)
  end

  it 'classifies a recent successful own provider command separately' do
    Integrations::Medelement::ProviderCommand.create!(
      account: account, hook: hook, operation: 'remove_reception', status: 'succeeded',
      provider_reception_code: 'reception-1', idempotency_key: 'fake-command-1'
    )
    record_change
    travel 2.minutes + 1.second do
      complete_delta_poll!
      audit.resolve_candidates!(poll_completed_at: Time.current)
    end

    expect(Integrations::Medelement::DeltaMiss.find_by!(hook: hook).classification).to eq('own_api_change')
  end

  it 'does not record a miss for a matching delta marker' do
    record_change
    Integrations::Medelement::DeltaSeenReception.create!(
      hook: hook, reception_code: 'reception-1', change_marker: 'marker-1', processed_at: Time.current
    )
    travel 2.minutes + 1.second do
      complete_delta_poll!
      audit.resolve_candidates!(poll_completed_at: Time.current)
    end

    expect(Integrations::Medelement::DeltaMiss.where(hook: hook)).to be_empty
  end

  %w[retry out_of_scope].each do |service_marker|
    it "keeps the successful observation visible after #{service_marker} (M1)", :aggregate_failures do
      backoff = Integrations::Medelement::SyncCursor.create!(
        hook: hook, name: described_class::BACKOFF_CURSOR_NAME, current_interval_seconds: 1800
      )
      seen = Integrations::Medelement::DeltaSeenReception
      seen.create!(hook: hook, reception_code: 'reception-1', change_marker: 'marker-1', processed_at: 2.minutes.ago)
      seen.record!(hook: hook, reception_code: 'reception-1', change_marker: "#{service_marker}:{}")

      audit.record_change!(reception_code: 'reception-1', change_marker: 'marker-1', kind: 'changed',
                           changed_fields: ['status'], provider_updated_at: 3.minutes.ago)
      expect(Integrations::Medelement::DeltaMissCandidate.where(hook: hook)).to be_empty

      travel 3.minutes do
        complete_delta_poll!
        expect(audit.resolve_candidates!(poll_completed_at: Time.current)).to eq(0)
      end
      expect(Integrations::Medelement::DeltaMiss.where(hook: hook)).to be_empty
      expect(backoff.reload.current_interval_seconds).to eq(1800)

      audit.record_change!(reception_code: 'reception-1', change_marker: 'marker-2', kind: 'changed',
                           changed_fields: ['status'], provider_updated_at: 1.minute.ago)
      expect(Integrations::Medelement::DeltaMissCandidate.find_by!(hook: hook).change_marker).to eq('marker-2')

      seen.record!(hook: hook, reception_code: 'reception-1', change_marker: 'marker-2')
      audit.record_change!(reception_code: 'reception-1', change_marker: 'marker-1', kind: 'changed', changed_fields: ['status'])
      expect(Integrations::Medelement::DeltaMissCandidate.where(hook: hook).pluck(:change_marker)).to match_array(%w[marker-1 marker-2])
    end
  end

  it 'reconciles an unchanged sweep interval with a healthy cursor and a candidate still in grace (M2)' do
    record_change
    backoff = Integrations::Medelement::SyncCursor.create!(
      hook: hook, name: described_class::BACKOFF_CURSOR_NAME, current_interval_seconds: 900
    )
    cron = Integrations::Medelement::CronScheduleService
    schedule_service = instance_double(cron)
    allow(cron).to receive(:cron_enabled?).and_return(true)
    allow(cron).to receive(:new).with(hook: hook).and_return(schedule_service)
    stale_job = instance_double(Sidekiq::Cron::Job, cron: '*/2 * * * *')
    allow(Sidekiq::Cron::Job).to receive(:find).with("#{cron.job_name_for(hook.id)}_realtime").and_return(stale_job)
    allow(schedule_service).to receive(:sync!).and_raise(RedisClient::ReadTimeoutError, 'timeout')

    audit.record_full_sweep_result!

    expect(schedule_service).to have_received(:sync!).once
    expect(backoff.reload.current_interval_seconds).to eq(900)
    expect(Integrations::Medelement::DeltaMiss.where(hook: hook)).to be_empty
  end

  it 'does not create a candidate when the delta feature is off' do
    hook.update!(settings: hook.settings.merge('incremental_receptions_enabled' => false))
    record_change

    expect(Integrations::Medelement::DeltaMissCandidate.where(hook: hook)).to be_empty
  end

  it 'prunes only seen markers older than seven days' do
    old = Integrations::Medelement::DeltaSeenReception.create!(
      hook: hook, reception_code: 'old', change_marker: 'old', processed_at: 8.days.ago
    )
    recent = Integrations::Medelement::DeltaSeenReception.create!(
      hook: hook, reception_code: 'recent', change_marker: 'recent', processed_at: 6.days.ago
    )

    audit.prune_seen!

    expect(Integrations::Medelement::DeltaSeenReception.exists?(old.id)).to be(false)
    expect(Integrations::Medelement::DeltaSeenReception.exists?(recent.id)).to be(true)
  end

  it 'logarithmically increases full sweep interval on clean sweeps and resets to 2 minutes on errors or misses' do
    schedule_service = instance_double(Integrations::Medelement::CronScheduleService, sync!: true)
    allow(Integrations::Medelement::CronScheduleService).to receive(:new).with(hook: hook).and_return(schedule_service)
    config = Integrations::Medelement::Configuration.new(hook: hook)

    [4, 8, 15, 30, 60, 60].each do |expected_minutes|
      Integrations::Medelement::SyncCursor.find_by!(hook: hook, name: 'receptions_delta').update!(
        last_poll_at: Time.current, last_success_at: Time.current
      )
      audit.record_full_sweep_result!
      expect(config.receptions_full_sweep_interval_minutes).to eq(expected_minutes)
    end

    record_change
    travel 2.minutes + 1.second do
      complete_delta_poll!
      audit.resolve_candidates!(poll_completed_at: Time.current)
    end
    expect(config.receptions_full_sweep_interval_minutes).to eq(2)

    Integrations::Medelement::SyncCursor.find_by!(hook: hook, name: 'receptions_delta').update!(
      last_poll_at: Time.current, last_success_at: Time.current
    )
    audit.record_full_sweep_result!
    expect(config.receptions_full_sweep_interval_minutes).to eq(4)

    error = Integrations::Medelement::Client::ApiError.new('Delta forbidden', status: 401)
    audit.record_poll_error!(error)
    expect(config.receptions_full_sweep_interval_minutes).to eq(2)
    expect(
      Integrations::Medelement::DeltaMiss.where(
        hook: hook, kind: 'poll_error', classification: 'provider_error', reception_code: 'poll_error:http_401'
      )
    ).to exist
  end

  it 'does not reset full-sweep backoff when the delta poll fails with HTTP 429 or RateLimitedError' do
    schedule_service = instance_double(Integrations::Medelement::CronScheduleService, sync!: true)
    allow(Integrations::Medelement::CronScheduleService).to receive(:new).with(hook: hook).and_return(schedule_service)
    config = Integrations::Medelement::Configuration.new(hook: hook)

    Integrations::Medelement::SyncCursor.find_by!(hook: hook, name: 'receptions_delta').update!(
      last_poll_at: Time.current, last_success_at: Time.current
    )
    audit.record_full_sweep_result!
    expect(config.receptions_full_sweep_interval_minutes).to eq(4)

    audit.record_poll_error!(Integrations::Medelement::Client::ApiError.new('Too many requests', status: 429))
    audit.record_poll_error!(Integrations::Medelement::Client::RateLimitedError.new(operation: 'receptions_delta', retry_after_ms: 5000))

    expect(config.receptions_full_sweep_interval_minutes).to eq(4)
    expect(
      Integrations::Medelement::DeltaMiss.where(
        hook: hook, kind: 'poll_error', classification: 'provider_error', reception_code: 'poll_error:http_429'
      )
    ).to exist
  end

  it 'keeps a candidate pending while a full sync finishes ahead of a paused delta cursor' do
    cursor = Integrations::Medelement::SyncCursor.find_by!(hook: hook, name: 'receptions_delta')
    cursor.update!(value: 25.minutes.ago, last_success_at: 25.minutes.ago,
                   last_poll_at: Time.current, current_interval_seconds: 15)
    run = Integrations::Medelement::SyncRun.create!(
      hook: hook, account: account, trigger: 'scheduled', status: 'running', started_at: 20.minutes.ago
    )
    audit.record_change!(reception_code: 'reception-1', change_marker: 'marker-1', kind: 'changed',
                         changed_fields: ['status'], full_sweep_run: run)

    travel 3.minutes do
      audit.record_full_sweep_result!
      expect(Integrations::Medelement::DeltaMiss.where(hook: hook)).to be_empty
      expect(Integrations::Medelement::DeltaMissCandidate.where(hook: hook).count).to eq(1)

      Integrations::Medelement::DeltaSeenReception.create!(
        hook: hook, reception_code: 'reception-1', change_marker: 'marker-1', processed_at: Time.current
      )
      complete_delta_poll!
      expect(audit.resolve_candidates!(poll_completed_at: Time.current)).to eq(0)
    end

    expect(Integrations::Medelement::DeltaMiss.where(hook: hook)).to be_empty
    expect(Integrations::Medelement::DeltaMissCandidate.where(hook: hook)).to be_empty
  end

  it 'ignores source creation metadata without losing real fields from a mixed change' do
    fields = ['custom_attributes.medelement_source_created_at']
    audit.record_change!(reception_code: 'metadata-only', change_marker: 'marker-1', kind: 'changed', changed_fields: fields)
    expect(Integrations::Medelement::DeltaMissCandidate.where(hook: hook)).to be_empty

    audit.record_change!(reception_code: 'real-change', change_marker: 'marker-2', kind: 'changed',
                         changed_fields: fields + ['status'])
    expect(Integrations::Medelement::DeltaMissCandidate.find_by!(hook: hook).changed_fields).to eq(['status'])
  end

  it 'discards an already queued metadata-only candidate after a completed delta poll' do
    Integrations::Medelement::DeltaMissCandidate.create!(
      hook: hook, reception_code: 'metadata-only', change_marker: 'marker-1', kind: 'changed',
      detected_at: 3.minutes.ago, changed_fields: ['custom_attributes.medelement_source_created_at']
    )
    complete_delta_poll!

    expect(audit.resolve_candidates!(poll_completed_at: Time.current)).to eq(0)
    expect(Integrations::Medelement::DeltaMiss.where(hook: hook)).to be_empty
    expect(Integrations::Medelement::DeltaMissCandidate.where(hook: hook)).to be_empty
  end

  it 'treats a 12-minute-old delta cursor as healthy during off-hours and the 07:05 morning transition' do
    schedule_service = instance_double(Integrations::Medelement::CronScheduleService, sync!: true)
    allow(Integrations::Medelement::CronScheduleService).to receive(:new).with(hook: hook).and_return(schedule_service)
    Integrations::Medelement::SyncCursor.create!(
      hook: hook,
      name: Integrations::Medelement::Configuration::FULL_SWEEP_BACKOFF_CURSOR_NAME,
      current_interval_seconds: 3600
    )

    [
      ActiveSupport::TimeZone['Asia/Almaty'].parse('2026-11-02 02:30:00'),
      ActiveSupport::TimeZone['Asia/Almaty'].parse('2026-11-02 07:05:00')
    ].each do |check_time|
      travel_to check_time do
        Integrations::Medelement::SyncCursor.find_by!(hook: hook, name: 'receptions_delta').update!(
          value: 12.minutes.ago,
          last_poll_at: 12.minutes.ago,
          last_success_at: 12.minutes.ago
        )

        audit.record_full_sweep_result!

        backoff = Integrations::Medelement::SyncCursor.find_by!(
          hook: hook,
          name: Integrations::Medelement::Configuration::FULL_SWEEP_BACKOFF_CURSOR_NAME
        )
        expect(backoff.current_interval_seconds).to eq(3600)
      end
    end

    travel_to ActiveSupport::TimeZone['Asia/Almaty'].parse('2026-11-02 14:00:00') do
      Integrations::Medelement::SyncCursor.find_by!(hook: hook, name: 'receptions_delta').update!(
        value: 12.minutes.ago,
        last_poll_at: 12.minutes.ago,
        last_success_at: 12.minutes.ago
      )

      audit.record_full_sweep_result!

      backoff = Integrations::Medelement::SyncCursor.find_by!(
        hook: hook,
        name: Integrations::Medelement::Configuration::FULL_SWEEP_BACKOFF_CURSOR_NAME
      )
      expect(backoff.current_interval_seconds).to eq(120)
    end
  end

  it 'closes candidate A with 0 misses when delta saw A after detection and later saw B (QA R3 M3)' do
    audit.record_change!(reception_code: 'rx-m3', change_marker: 'marker-a', kind: 'changed', changed_fields: ['status'])
    expect(Integrations::Medelement::DeltaMissCandidate.where(hook: hook, reception_code: 'rx-m3').count).to eq(1)

    travel 5.seconds do
      Integrations::Medelement::DeltaSeenReception.record!(hook: hook, reception_code: 'rx-m3', change_marker: 'marker-a')
    end
    travel 20.seconds do
      Integrations::Medelement::DeltaSeenReception.record!(hook: hook, reception_code: 'rx-m3', change_marker: 'marker-b')
    end

    travel 3.minutes do
      complete_delta_poll!
      expect(audit.resolve_candidates!(poll_completed_at: Time.current)).to eq(0)
    end

    expect(Integrations::Medelement::DeltaMiss.where(hook: hook, reception_code: 'rx-m3')).to be_empty
    expect(Integrations::Medelement::DeltaMissCandidate.where(hook: hook, reception_code: 'rx-m3')).to be_empty
  end
end

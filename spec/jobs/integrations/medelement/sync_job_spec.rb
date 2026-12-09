require 'rails_helper'
require 'erb'
require 'sidekiq/capsule'

RSpec.describe Integrations::Medelement::SyncJob, type: :job do
  let(:account) { create(:account) }
  let(:hook) { create(:integrations_hook, account: account) }
  let(:run) do
    Integrations::Medelement::SyncRun.create!(
      account: account,
      hook: hook,
      trigger: 'manual',
      requested_phases: ['services']
    )
  end
  let(:coordinator) { instance_double(Integrations::Medelement::SyncCoordinatorService) }
  let(:job) { described_class.new }

  before do
    allow(job).to receive(:with_lock).and_yield(-> { true })
    allow(Integrations::Medelement::SyncCoordinatorService).to receive(:new).with(hook: hook).and_return(coordinator)
    allow(coordinator).to receive(:perform) do |sync_run:, phases:|
      phases.each { |phase| sync_run.complete_phase!(phase, imported_count: 1, skipped_count: 0) }
      sync_run.finish!
    end
  end

  describe 'Sidekiq queue isolation' do
    def rendered_config(path)
      YAML.safe_load(
        ERB.new(Rails.root.join(path).read).result,
        permitted_classes: [Symbol],
        aliases: true
      )
    end

    it 'routes full sync and cleanup to the sync queue and delta polls to the delta queue' do
      jobs = [
        described_class,
        Integrations::Medelement::PatientEnrichmentJob,
        Integrations::Medelement::CleanupJob,
        Integrations::Medelement::DispatchJob
      ]

      expect(jobs.map(&:queue_name).uniq).to eq(['medelement_sync'])
      expect(Integrations::Medelement::ReceptionsDeltaJob.queue_name).to eq('medelement_delta')
    end

    it 'routes provider writes and their dispatcher to the isolated commands queue' do
      jobs = [
        Integrations::Medelement::ProviderCommandDispatcherJob,
        Integrations::Medelement::ProviderCommandJob,
        Integrations::Medelement::ProviderCommandConfirmationJob,
        Integrations::Medelement::ProviderCommandReconciliationJob,
        Integrations::Medelement::OutboundChangeJob
      ]

      expect(jobs.map(&:queue_name).uniq).to eq(['medelement_provider_commands'])
    end

    it 'serves each MedElement queue from a dedicated worker only' do
      with_modified_env(
        MEDELEMENT_SYNC_SIDEKIQ_CONCURRENCY: nil,
        MEDELEMENT_COMMANDS_SIDEKIQ_CONCURRENCY: nil
      ) do
        sync_config = rendered_config('config/sidekiq_medelement_sync.yml')
        commands_config = rendered_config('config/sidekiq_medelement_commands.yml')
        shared_config = rendered_config('config/sidekiq.yml')

        expect(sync_config[:queues]).to eq([['medelement_delta', 3], ['medelement_sync', 1]])
        expect(sync_config[:concurrency]).to eq(1)
        expect(commands_config[:queues]).to eq(['medelement_provider_commands'])
        expect(commands_config[:concurrency]).to eq(5)
        shared_queues = shared_config[:queues].map { |entry| Array(entry).first }
        expect(shared_queues).not_to include('medelement_sync', 'medelement_delta', 'medelement_provider_commands')
      end
    end

    it 'gives delta polls priority in both consolidated worker profiles' do
      queues = [['medelement_provider_commands', 5], ['medelement_delta', 3], ['medelement_sync', 1]]
      dedicated = rendered_config('config/sidekiq_capsule_medelement.yml')
      consolidated = rendered_config('config/sidekiq_capsules.yml')

      expect(dedicated[:queues]).to eq(queues)
      expect(consolidated.dig(:capsules, 'medelement', :queues)).to eq(queues)
    end
  end

  it 'reroutes jobs serialized on the legacy shared queue without running provider work' do
    legacy_job = described_class.new
    legacy_job.queue_name = 'medium'
    configured_job = instance_double(ActiveJob::ConfiguredJob)
    rerouted_job = instance_double(described_class, successfully_enqueued?: true)
    allow(described_class).to receive(:set).with(queue: 'medelement_sync').and_return(configured_job)
    allow(configured_job).to receive(:perform_later).and_return(rerouted_job)

    legacy_job.perform(hook.id, run.id, ['services'])

    expect(configured_job).to have_received(:perform_later).with(hook.id, run.id, ['services'])
    expect(coordinator).not_to have_received(:perform)
  end

  it 'raises when a legacy queue reroute cannot be enqueued' do
    legacy_job = described_class.new
    legacy_job.queue_name = 'medium'
    configured_job = instance_double(ActiveJob::ConfiguredJob)
    allow(described_class).to receive(:set).with(queue: 'medelement_sync').and_return(configured_job)
    rerouted_job = instance_double(described_class, successfully_enqueued?: false)
    allow(configured_job).to receive(:perform_later).and_return(rerouted_job)

    expect { legacy_job.perform(hook.id, run.id, ['services']) }
      .to raise_error(ActiveJob::EnqueueError, 'Failed to reroute legacy Medelement sync job')
    expect(coordinator).not_to have_received(:perform)
  end

  it 'executes and completes the exact persisted run passed by the launcher' do
    job.perform(hook.id, run.id)

    expect(run.reload).to be_succeeded
    expect(run.phase_results.dig('services', 'imported_count')).to eq(1)
    expect(coordinator).to have_received(:perform).with(sync_run: run, phases: ['services'])
    expect(job).to have_received(:with_lock).with(
      format(Redis::Alfred::MEDELEMENT_SYNC_MUTEX, account_id: account.id),
      30.minutes
    )
  end

  it 'retries uncovered scheduled phases when another sync run is active' do
    run

    expect do
      job.perform(hook.id, nil, %w[specialists contacts receptions])
    end.to raise_error(described_class::ScheduledSyncBusyError)

    expect(run.reload).to be_queued
    expect(coordinator).not_to have_received(:perform)
  end

  it 'records the Sidekiq process and job identity for its protected execution' do
    capsule = instance_double(Sidekiq::Capsule, identity: 'worker-process')
    job.provider_job_id = 'sidekiq-jid'
    allow(Thread.current).to receive(:[]).and_call_original
    allow(Thread.current).to receive(:[]).with(:sidekiq_capsule).and_return(capsule)

    job.perform(hook.id, run.id)

    expect(run.reload.worker_state).to include(
      'job_id' => job.job_id, 'provider_job_id' => 'sidekiq-jid', 'process_id' => 'worker-process'
    )
    expect(run.worker_state['token']).to be_present
    expect(run.worker_heartbeat_at).to be > 1.minute.ago
  end

  it 'coalesces scheduled phases already covered by the active run' do
    run

    job.perform(hook.id, nil, ['services'])

    expect(run.reload).to be_queued
    expect(coordinator).not_to have_received(:perform)
  end

  it 'resumes a retrying scheduled run instead of coalescing its retry away' do
    scheduled_run = Integrations::Medelement::SyncRun.create!(
      account: account,
      hook: hook,
      trigger: 'scheduled',
      status: 'retrying',
      requested_phases: ['services'],
      phase_results: { 'services' => { 'status' => 'failed' } }
    )

    job.perform(hook.id, nil, ['services'])

    expect(scheduled_run.reload).to be_succeeded
    expect(coordinator).to have_received(:perform).with(sync_run: scheduled_run, phases: ['services'])
  end

  it 'keeps a failing run active until the job chooses its retry state' do
    error = Integrations::Medelement::Client::ApiError.new('Provider request failed')
    allow(coordinator).to receive(:perform) do |sync_run:, **|
      sync_run.start_phase!('services')
      sync_run.record_phase_failure!('services', error)

      expect(job.send(:create_scheduled_sync_run, hook, ['services'])).to be_nil
      raise error
    end

    expect do
      described_class.perform_now(hook.id, run.id)
    end.to have_enqueued_job(described_class).with(hook.id, run.id)

    expect(run.reload).to have_attributes(status: 'retrying', completed_at: nil)
    expect(Integrations::Medelement::SyncRun.where(hook: hook)).to contain_exactly(run)
  end

  it 'retries the durable run after losing the owner lock lease' do
    error = Integrations::Medelement::SyncRunHeartbeat::LockLeaseLostError.new('lease lost')
    allow(coordinator).to receive(:perform).and_raise(error)

    expect do
      described_class.perform_now(hook.id, run.id)
    end.to have_enqueued_job(described_class).with(hook.id, run.id)

    expect(run.reload).to have_attributes(status: 'retrying', completed_at: nil)
  end

  it 'preserves scheduled phases when ActiveJob retries a collision' do
    run
    phases = %w[specialists contacts receptions]

    expect do
      described_class.perform_now(hook.id, nil, phases)
    end.to have_enqueued_job(described_class).with(hook.id, nil, phases)
  end

  it 'persists and executes only the phases assigned to an entity schedule' do
    job.perform(hook.id, nil, %w[specialists contacts receptions])

    scheduled_run = Integrations::Medelement::SyncRun.where(hook: hook, trigger: 'scheduled').sole
    expect(scheduled_run.requested_phases).to eq(%w[specialists contacts receptions])
    expect(coordinator).to have_received(:perform).with(
      sync_run: scheduled_run,
      phases: %w[specialists contacts receptions]
    )
  end

  it 'does not replay a persisted run that already reached a terminal state' do
    run.update!(status: 'succeeded', completed_at: Time.current)

    job.perform(hook.id, run.id)

    expect(run.reload).to be_succeeded
    expect(coordinator).not_to have_received(:perform)
  end

  it 'resumes at the failed phase without replaying successful phases' do
    completed_at = 5.minutes.ago.iso8601
    run.update!(
      status: 'retrying',
      requested_phases: %w[services contacts],
      phase_results: {
        'services' => { 'status' => 'succeeded', 'completed_at' => completed_at },
        'contacts' => { 'status' => 'failed', 'completed_at' => 1.minute.ago.iso8601 }
      }
    )

    job.perform(hook.id, run.id)

    expect(coordinator).to have_received(:perform).with(sync_run: run, phases: ['contacts'])
    expect(run.reload.phase_results.dig('services', 'completed_at')).to eq(completed_at)
    expect(run.phase_results.dig('contacts', 'status')).to eq('succeeded')
  end

  it 'finishes without replay when all persisted phases already succeeded' do
    run.update!(
      status: 'retrying',
      phase_results: { 'services' => { 'status' => 'succeeded', 'completed_at' => 1.minute.ago.iso8601 } }
    )

    job.perform(hook.id, run.id)

    expect(coordinator).to have_received(:perform).with(sync_run: run, phases: [])
    expect(run.reload).to be_succeeded
  end

  it 'uses bounded exponential jitter for the provider API fallback retries' do
    allow(Kernel).to receive(:rand, &:end)

    waits = (1..7).map { |executions| described_class::API_RETRY_WAIT.call(executions) }

    expect(waits).to eq([30.0, 60.0, 120.0, 240.0, 300.0, 300.0, 300.0])
    expect(job.send(:retry_attempts_for, Integrations::Medelement::Client::ApiError.new('failed'))).to eq(6)
  end

  it 'tracks provider retries independently from prior lock retries' do
    error = Integrations::Medelement::Client::ApiError.new('Provider request failed', status: 429)
    retry_job = described_class.new(hook.id, run.id)
    retry_job.executions = 6
    retry_job.exception_executions = {
      [MutexApplicationJob::LockAcquisitionError].to_s => 1,
      [Integrations::Medelement::Client::ApiError].to_s => 4
    }
    allow(retry_job).to receive(:with_lock).and_yield(-> { true })
    allow(coordinator).to receive(:perform).and_raise(error)

    expect { retry_job.perform_now }.to have_enqueued_job(described_class).with(hook.id, run.id)

    expect(run.reload).to have_attributes(status: 'retrying', completed_at: nil)
  end

  it 'fails the run only when the provider retry handler is exhausted' do
    error = Integrations::Medelement::Client::ApiError.new('Provider request failed', status: 429)
    retry_job = described_class.new(hook.id, run.id)
    retry_job.executions = 6
    retry_job.exception_executions = { [Integrations::Medelement::Client::ApiError].to_s => 5 }
    allow(retry_job).to receive(:with_lock).and_yield(-> { true })
    allow(coordinator).to receive(:perform).and_raise(error)

    expect { retry_job.perform_now }.to raise_error(error)

    expect(run.reload).to be_failed
  end

  it 'anchors one <= 20s wall-clock near deadline at lock acquisition for schedules and operational syncs' do
    [
      ['schedules'],
      Integrations::Medelement::CronScheduleService::OPERATIONAL_PHASES
    ].each do |requested_phases|
      observed_remaining = nil
      allow(coordinator).to receive(:perform) do |sync_run:, phases:|
        observed_remaining = Integrations::Medelement::RequestRetryPolicy.current_near_deadline&.remaining
        sync_run.finish!
        { phases: phases }
      end

      described_class.new.perform(hook.id, nil, requested_phases)

      expect(observed_remaining).to be_between(0.0, 19.0)
      expect(Integrations::Medelement::RequestRetryPolicy.current_near_deadline).to be_nil
    end
  end

  it 'prefetches specialists snapshot outside the account lock and validates credentials on lock entry (R8 H2)' do
    account.enable_features!('scheduling')
    med_hook = create(:integrations_hook, :medelement, account: account)
    events = []
    cfg = Integrations::Medelement::Configuration.new(hook: med_hook)
    prefetched_payload = {
      rows: [{ 'specialistCode' => 'doc-1' }],
      fingerprint: Integrations::Medelement::SpecialistsSnapshotService.credentials_fingerprint(med_hook, cfg)
    }
    allow(Integrations::Medelement::SpecialistsSnapshotService).to receive(:prefetch).with(hook: med_hook) do
      events << :prefetch
      prefetched_payload
    end
    allow(Integrations::Medelement::SyncCoordinatorService).to receive(:new).with(hook: med_hook).and_return(coordinator)
    allow(job).to receive(:with_lock) do |_key, _timeout, &blk|
      events << :lock_enter
      blk.call(-> { true })
    end
    received_prefetch = nil
    allow(coordinator).to receive(:perform) do |sync_run:, phases:, prefetched_specialists: nil|
      received_prefetch = prefetched_specialists
      phases.each { |phase| sync_run.complete_phase!(phase, imported_count: 1, skipped_count: 0) }
      sync_run.finish!
    end

    job.perform(med_hook.id, nil, %w[specialists schedules])

    expect(events).to eq(%i[prefetch lock_enter])
    expect(received_prefetch).to eq(prefetched_payload)
  end

  it 'discards prefetched specialists when hook credentials change before lock acquisition and skips prefetch on schedules-only (R8 H2)' do
    account.enable_features!('scheduling')
    med_hook = create(:integrations_hook, :medelement, account: account)
    stale_payload = { rows: [{ 'specialistCode' => 'doc-1' }], fingerprint: %w[enabled clinic old-pw key org-1] }
    allow(Integrations::Medelement::SpecialistsSnapshotService).to receive(:prefetch).and_return(stale_payload)
    allow(Integrations::Medelement::SyncCoordinatorService).to receive(:new).with(hook: med_hook).and_return(coordinator)
    allow(coordinator).to receive(:perform) do |sync_run:, phases:, **|
      phases.each { |phase| sync_run.complete_phase!(phase, imported_count: 1, skipped_count: 0) }
      sync_run.finish!
    end

    job.perform(med_hook.id, nil, %w[specialists schedules])
    expect(coordinator).to have_received(:perform).with(sync_run: anything, phases: %w[specialists schedules])

    expect(Integrations::Medelement::SpecialistsSnapshotService).to have_received(:prefetch).once
    job.perform(med_hook.id, nil, ['schedules'])
    expect(Integrations::Medelement::SpecialistsSnapshotService).to have_received(:prefetch).once
  end

  it 'keeps near-deadline and prefetch active on specialists retry when schedules already succeeded (R8 M1)' do
    account.enable_features!('scheduling')
    med_hook = create(:integrations_hook, :medelement, account: account)
    retrying_run = Integrations::Medelement::SyncRun.create!(
      account: account,
      hook: med_hook,
      trigger: 'scheduled',
      status: 'retrying',
      requested_phases: %w[specialists schedules],
      phase_results: {
        'schedules' => { 'status' => 'succeeded', 'request_count' => 1 },
        'specialists' => { 'status' => 'failed' }
      }
    )
    observed_remaining = nil
    allow(Integrations::Medelement::SpecialistsSnapshotService).to receive(:prefetch).with(hook: med_hook).and_return(nil)
    allow(Integrations::Medelement::SyncCoordinatorService).to receive(:new).with(hook: med_hook).and_return(coordinator)
    allow(coordinator).to receive(:perform) do |sync_run:, phases:|
      observed_remaining = Integrations::Medelement::RequestRetryPolicy.current_near_deadline&.remaining
      phases.each { |phase| sync_run.complete_phase!(phase, imported_count: 1, skipped_count: 0) }
      sync_run.finish!
    end

    job.perform(med_hook.id, retrying_run.id)

    expect(Integrations::Medelement::SpecialistsSnapshotService).to have_received(:prefetch).with(hook: med_hook).once
    expect(observed_remaining).to be_between(0.0, 19.0)
  end

  it 'skips specialists prefetch when cached specialists are fresh and schedules run first so 429 cannot starve schedules (R9 H1)' do
    account.enable_features!('scheduling')
    med_hook = create(:integrations_hook, :medelement, account: account)
    create(
      :scheduling_resource,
      account: account,
      active: true,
      custom_attributes: { 'medelement_specialist_code' => 'doc-fresh', 'medelement_last_seen_at' => 2.hours.ago.iso8601 }
    )
    allow(Integrations::Medelement::SpecialistsSnapshotService).to receive(:prefetch)
    allow(Integrations::Medelement::SyncCoordinatorService).to receive(:new).with(hook: med_hook).and_return(coordinator)
    allow(coordinator).to receive(:perform) do |sync_run:, phases:, **|
      phases.each { |phase| sync_run.complete_phase!(phase, imported_count: 1, skipped_count: 0) }
      sync_run.finish!
    end

    job.perform(med_hook.id, nil, %w[specialists schedules])

    expect(Integrations::Medelement::SpecialistsSnapshotService).not_to have_received(:prefetch)
    expect(coordinator).to have_received(:perform).with(sync_run: anything, phases: %w[specialists schedules])
  end

  it 'prefetches specialists outside lock when prior run skipped specialists due to deadline_exceeded even with fresh list (R11 M1)' do
    account.enable_features!('scheduling')
    med_hook = create(:integrations_hook, :medelement, account: account)
    create(
      :scheduling_resource,
      account: account, active: true,
      custom_attributes: { 'medelement_specialist_code' => 'doc-fresh', 'medelement_last_seen_at' => 2.hours.ago.iso8601 }
    )
    Integrations::Medelement::SyncRun.create!(
      account: account, hook: med_hook, trigger: 'scheduled', status: 'succeeded',
      requested_phases: %w[specialists schedules],
      phase_results: {
        'schedules' => { 'status' => 'succeeded', 'request_count' => 1, 'skipped_count' => 0 },
        'specialists' => { 'status' => 'skipped', 'reason' => 'deadline_exceeded', 'skipped_count' => 1 }
      }
    )
    fp = Integrations::Medelement::SpecialistsSnapshotService.credentials_fingerprint(
      med_hook, Integrations::Medelement::Configuration.new(hook: med_hook)
    )
    prefetched = { specialists: [{ 'code' => 'doc-fresh' }, { 'code' => 'doc-new' }], fingerprint: fp }
    allow(Integrations::Medelement::SpecialistsSnapshotService).to receive(:prefetch).with(hook: med_hook).and_return(prefetched)
    allow(Integrations::Medelement::SyncCoordinatorService).to receive(:new).with(hook: med_hook).and_return(coordinator)
    allow(coordinator).to receive(:perform) do |sync_run:, phases:, **|
      phases.each { |phase| sync_run.complete_phase!(phase, imported_count: 1, skipped_count: 0) }
      sync_run.finish!
    end

    job.perform(med_hook.id, nil, %w[specialists schedules])

    expect(Integrations::Medelement::SpecialistsSnapshotService).to have_received(:prefetch).with(hook: med_hook).once
    expect(coordinator).to have_received(:perform).with(sync_run: anything, phases: %w[specialists schedules], prefetched_specialists: prefetched)
  end

  it 'does not drop a schedules retry as covered when active run already finished schedules with skipped work (R11 M4)' do
    account.enable_features!('scheduling')
    med_hook = create(:integrations_hook, :medelement, account: account)
    Integrations::Medelement::SyncRun.create!(
      account: account, hook: med_hook, trigger: 'scheduled', status: 'running',
      current_phase: 'receptions',
      requested_phases: %w[specialists schedules receptions],
      phase_results: {
        'specialists' => { 'status' => 'succeeded', 'imported_count' => 5, 'skipped_count' => 0 },
        'schedules' => { 'status' => 'succeeded', 'request_count' => 4, 'skipped_count' => 2 }
      }
    )
    allow(Integrations::Medelement::SyncCoordinatorService).to receive(:new).with(hook: med_hook).and_return(coordinator)

    expect { job.perform(med_hook.id, nil, ['schedules']) }.to raise_error(Integrations::Medelement::SyncJob::ScheduledSyncBusyError)
    expect(coordinator).not_to have_received(:perform)
  end

  it 'binds sync_run_id on retry so a deferred specialists+schedules job resumes its own run after 404 (R12 H2)' do
    error = Integrations::Medelement::Client::ApiError.new('Not found', status: 404)
    attempt = 0
    allow(coordinator).to receive(:perform) do |sync_run:, phases:, **|
      attempt += 1
      if attempt == 1
        sync_run.complete_phase!('schedules', request_count: 1, skipped_count: 4)
        sync_run.record_phase_failure!('specialists', error)
        raise error
      end
      phases.each { |phase| sync_run.complete_phase!(phase, imported_count: 1, skipped_count: 0) }
      sync_run.finish!
    end
    allow_any_instance_of(described_class).to receive(:with_lock).and_yield(-> { true }) # rubocop:disable RSpec/AnyInstance

    described_class.perform_now(hook.id, nil, %w[specialists schedules])
    created_run = Integrations::Medelement::SyncRun.where(hook: hook, trigger: 'scheduled').sole
    expect(created_run).to be_retrying
    expect(ActiveJob::Base.queue_adapter.enqueued_jobs.last[:args]).to eq([hook.id, created_run.id, %w[specialists schedules]])

    created_run.update!(requested_phases: %w[specialists schedules receptions])
    described_class.perform_now(*ActiveJob::Base.queue_adapter.enqueued_jobs.last[:args])
    expect(created_run.reload).to be_partial
    expect(coordinator).to have_received(:perform).with(sync_run: created_run, phases: %w[specialists receptions])
  end

  it 'resumes its own retrying run by worker job_id even with skipped schedules while keeping other jobs gated (R12 H2)' do
    retrying_run = Integrations::Medelement::SyncRun.create!(
      account: account, hook: hook, trigger: 'scheduled', status: 'retrying',
      requested_phases: %w[specialists schedules],
      summary: { 'worker' => { 'job_id' => job.job_id } },
      phase_results: {
        'schedules' => { 'status' => 'succeeded', 'request_count' => 1, 'skipped_count' => 4 },
        'specialists' => { 'status' => 'failed' }
      }
    )

    other_job = described_class.new
    expect { other_job.perform(hook.id, nil, ['schedules']) }.to raise_error(described_class::ScheduledSyncBusyError)

    job.perform(hook.id, nil, %w[specialists schedules])
    expect(retrying_run.reload).to be_partial
    expect(coordinator).to have_received(:perform).with(sync_run: retrying_run, phases: ['specialists'])
  end

  it 'retries transient ActiveRecord::ConnectionNotEstablished and ActiveRecord::Deadlocked errors' do
    [
      ActiveRecord::ConnectionNotEstablished.new("PQsocket() can't get socket descriptor"),
      ActiveRecord::Deadlocked.new('PG::TRDeadlockDetected: deadlock detected')
    ].each do |error|
      retry_job = described_class.new(hook.id, run.id)
      allow(retry_job).to receive(:with_lock).and_yield(-> { true })
      allow(coordinator).to receive(:perform).and_raise(error)

      expect { retry_job.perform_now }.to have_enqueued_job(described_class).with(hook.id, run.id)
      expect(run.reload).to have_attributes(status: 'retrying', completed_at: nil)
      run.update!(status: 'queued')
    end
  end
end

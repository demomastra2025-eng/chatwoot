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
        account.autodialer_setting # Preload nil to verify lock_for_destroy resets stale association cache.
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

  it 'destroys a dirty Account with unsaved changes and handles a stale already-deleted instance cleanly' do
    dirty_account = create(:account)
    dirty_account.name = 'unsaved-tmp-name'

    expect { dirty_account.destroy! }.not_to raise_error
    expect(Account.exists?(dirty_account.id)).to be false

    account = create(:account)
    stale_account = Account.find(account.id)
    stale_account.autodialer_setting
    account.destroy!

    expect { stale_account.destroy! }.not_to raise_error
    expect(stale_account).to be_destroyed
  end

  it 'runs Callback.for_digit(attempt, "2") concurrently with Scheduler#perform without SQLSTATE 40P01 deadlock' do
    account, _appointment, attempt = create_answered_reschedule_context
    callback_paused = Queue.new
    release_callback = Queue.new
    scheduler_pid = Queue.new

    pause_before_crm_task_upsert(callback_paused, release_callback)

    callback_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection { Telephony::Autodialer::Callback.for_digit(attempt, '2') }
    end
    Timeout.timeout(15) { callback_paused.pop }

    scheduler_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        scheduler_pid << connection.select_value('SELECT pg_backend_pid()')
        Telephony::Autodialer::Scheduler.new.perform
      end
    end

    wait_for_backend_lock(Timeout.timeout(15) { scheduler_pid.pop })
    release_callback << true

    expect(Timeout.timeout(20) { callback_thread.value }).to eq('reschedule_requested')
    expect { Timeout.timeout(20) { scheduler_thread.value } }.not_to raise_error
    expect(attempt.reload).to have_attributes(status: 'reschedule_requested', dtmf_digit: '2')
    expect(account.crm_tasks.count).to eq(1)
  ensure
    release_callback << true if release_callback
    [callback_thread, scheduler_thread].compact.each { |thread| thread.join(20) }
  end

  it 'runs Callback.for_digit(attempt, "2") concurrently with Account#destroy without SQLSTATE 40P01 deadlock' do
    account, _appointment, attempt = create_answered_reschedule_context
    callback_paused = Queue.new
    release_callback = Queue.new
    destroy_pid = Queue.new

    pause_before_crm_task_upsert(callback_paused, release_callback)

    callback_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection { Telephony::Autodialer::Callback.for_digit(attempt, '2') }
    end
    Timeout.timeout(15) { callback_paused.pop }

    destroy_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        destroy_pid << connection.select_value('SELECT pg_backend_pid()')
        Account.find(account.id).destroy!
      rescue ActiveRecord::InvalidForeignKey
        :fk_blocked
      end
    end

    wait_for_backend_lock(Timeout.timeout(15) { destroy_pid.pop })
    release_callback << true

    expect(Timeout.timeout(20) { callback_thread.value }).to eq('reschedule_requested')
    expect { Timeout.timeout(20) { destroy_thread.value } }.not_to raise_error
    expect(attempt.reload).to have_attributes(status: 'reschedule_requested', dtmf_digit: '2')
    expect(account.crm_tasks.count).to eq(1)
  ensure
    release_callback << true if release_callback
    [callback_thread, destroy_thread].compact.each { |thread| thread.join(20) }
  end

  it 'leaves zero orphan ActiveStorage attachments or blobs when Account#destroy runs during ClipCache#fetch! synthesis' do
    doomed_account = create(:account)
    setting = create(:telephony_autodialer_setting, account: doomed_account, voice_id_ru: 'VoiceRU', script_template_ru: 'Тест.')
    pcm = [0, 1000, 0, -1000].pack('s<*') * 4000
    blobs_before = ActiveStorage::Blob.count

    synthesis_started = Queue.new
    release_synthesis = Queue.new
    stub_paused_elevenlabs_synthesis(pcm, synthesis_started, release_synthesis)

    fetch_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        Telephony::Autodialer::ClipCache.new(setting, 'ru').fetch!
      rescue ActiveRecord::RecordNotFound => e
        e
      end
    end

    Timeout.timeout(15) { synthesis_started.pop }
    created_clip_id = Telephony::Autodialer::Clip.where(account_id: doomed_account.id).pick(:id)
    expect(created_clip_id).to be_present

    destroy_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection { Account.find(doomed_account.id).destroy! }
    end
    Timeout.timeout(20) { destroy_thread.value }

    release_synthesis << true
    expect(Timeout.timeout(20) { fetch_thread.value }).to be_a(ActiveRecord::RecordNotFound)
    expect(Account.exists?(doomed_account.id)).to be false
    expect(Telephony::Autodialer::Clip.where(account_id: doomed_account.id).count).to eq(0)
    expect(ActiveStorage::Attachment.where(record_type: 'Telephony::Autodialer::Clip', record_id: created_clip_id).count).to eq(0)
    expect(ActiveStorage::Blob.count).to eq(blobs_before)
  ensure
    release_synthesis << true if release_synthesis
    [fetch_thread, destroy_thread].compact.each { |thread| thread.join(20) }
  end

  it 'preserves the committed WAV file and serves audio when AnalyzeJob enqueue fails after COMMIT' do
    account = create(:account)
    account.enable_features!('channel_voice')
    administrator = create(:user, account: account, role: :administrator)
    setting = create(:telephony_autodialer_setting, account: account, voice_id_ru: 'VoiceRU', script_template_ru: 'Тест.')
    pcm = [0, 1000, 0, -1000].pack('s<*') * 4000
    client = instance_double(Telephony::Autodialer::ElevenLabsClient)
    allow(Telephony::Autodialer::ElevenLabsClient).to receive(:new).and_return(client)
    allow(client).to receive(:synthesize).and_return(pcm)
    allow(ActiveStorage::AnalyzeJob).to receive(:perform_later).and_raise(RedisClient::CannotConnectError, 'redis unavailable')

    expect { Telephony::Autodialer::ClipCache.new(setting, 'ru').fetch! }.to raise_error(RedisClient::CannotConnectError, /redis unavailable/)

    clip = Telephony::Autodialer::Clip.where(account_id: account.id).sole
    expect(clip).to be_ready
    expect(clip.audio.blob.service.exist?(clip.audio.blob.key)).to be(true)
    expect(Telephony::Autodialer::ClipCache.new(setting, 'ru').fetch!).to eq(clip)
    expect(client).to have_received(:synthesize).once
    verify_preserved_clip_audio(clip, administrator.create_new_auth_token)
  end

  it 'returns 200 for both concurrent first PATCH requests on an account without settings and persists both updates' do
    account = create(:account)
    account.enable_features!('channel_voice')
    admin_one = create(:user, account: account, role: :administrator)
    admin_two = create(:user, account: account, role: :administrator)
    expect(Telephony::Autodialer::Setting.where(account_id: account.id).count).to eq(0)

    barrier = Concurrent::CyclicBarrier.new(2)
    synchronize_first_setting_insert(account.id, barrier)

    first_thread = send_concurrent_patch(account.id, admin_one.create_new_auth_token, { enabled: true })
    second_thread = send_concurrent_patch(
      account.id, admin_two.create_new_auth_token, { lead_minutes: 125, allowlisted_numbers: ['+77011234567'] }
    )

    statuses = [first_thread, second_thread].map { |thread| Timeout.timeout(20) { thread.value } }
    expect(statuses).to eq([200, 200])
    expect(Telephony::Autodialer::Setting.where(account_id: account.id).count).to eq(1)
    expect(Telephony::Autodialer::Setting.find_by!(account_id: account.id)).to have_attributes(
      enabled: true, lead_minutes: 125, allowlisted_numbers: ['+77011234567']
    )
  ensure
    barrier&.reset
    [first_thread, second_thread].compact.each { |thread| thread.join(20) }
  end

  it 'synthesizes ElevenLabs once across concurrent ClipCache#fetch! calls for the same uncached clip' do
    with_shared_alfred_pool do
      account = create(:account)
      setting = create(:telephony_autodialer_setting, account: account, voice_id_ru: 'VoiceRU', script_template_ru: 'Тест.')
      pcm = [0, 1000, 0, -1000].pack('s<*') * 4000
      blobs_before = ActiveStorage::Blob.count

      synthesis_calls = Concurrent::AtomicFixnum.new(0)
      synthesis_started = Queue.new
      release_synthesis = Queue.new
      contended = Queue.new
      stub_counted_paused_synthesis(pcm, synthesis_calls, synthesis_started, release_synthesis)
      track_synthesis_lock_contention(contended)

      first_thread = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection { Telephony::Autodialer::ClipCache.new(setting, 'ru').fetch! }
      end
      Timeout.timeout(15) { synthesis_started.pop }

      second_thread = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection { Telephony::Autodialer::ClipCache.new(setting, 'ru').fetch! }
      end
      Timeout.timeout(15) { contended.pop }
      release_synthesis << true

      clips = [first_thread, second_thread].map { |thread| Timeout.timeout(20) { thread.value } }
      expect(synthesis_calls.value).to eq(1)
      expect(clips.map(&:id).uniq.size).to eq(1)
      expect(clips).to all(be_ready)
      expect(ActiveStorage::Attachment.where(record_type: 'Telephony::Autodialer::Clip', record_id: clips.first.id).count).to eq(1)
      expect(ActiveStorage::Blob.count).to eq(blobs_before + 1)
      expect(Redis::LockManager.new.locked?(Telephony::Autodialer::ClipCache.new(setting, 'ru').send(:synthesis_lock_key))).to be(false)
    ensure
      release_synthesis << true if release_synthesis
      [first_thread, second_thread].compact.each { |thread| thread.join(20) }
    end
  end

  it 'raises SynthesisInProgressError on second concurrent fetch! when wait times out while live lock is held' do
    stub_const('Telephony::Autodialer::ClipCache::SYNTHESIS_LOCK_WAIT_TIMEOUT', 0.2)
    with_shared_alfred_pool do
      account = create(:account)
      setting = create(:telephony_autodialer_setting, account: account, voice_id_ru: 'VoiceRU', script_template_ru: 'Тест.')
      pcm = [0, 1000, 0, -1000].pack('s<*') * 4000
      synthesis_calls = Concurrent::AtomicFixnum.new(0)
      synthesis_started = Queue.new
      release_synthesis = Queue.new
      stub_counted_paused_synthesis(pcm, synthesis_calls, synthesis_started, release_synthesis)

      first_thread = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection { Telephony::Autodialer::ClipCache.new(setting, 'ru').fetch! }
      end
      Timeout.timeout(15) { synthesis_started.pop }

      second_result = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          Telephony::Autodialer::ClipCache.new(setting, 'ru').fetch!
        rescue Telephony::Autodialer::ClipCache::SynthesisInProgressError => e
          e
        end
      end

      expect(Timeout.timeout(15) { second_result.value }).to be_a(Telephony::Autodialer::ClipCache::SynthesisInProgressError)
      expect(synthesis_calls.value).to eq(1)
      expect(Redis::LockManager.new.locked?(Telephony::Autodialer::ClipCache.new(setting, 'ru').send(:synthesis_lock_key))).to be(true)

      release_synthesis << true
      clip = Timeout.timeout(20) { first_thread.value }
      expect(clip).to be_ready
      expect(Telephony::Autodialer::ClipCache.new(setting, 'ru').fetch!).to eq(clip)
      expect(synthesis_calls.value).to eq(1)
    ensure
      release_synthesis << true if release_synthesis
      [first_thread, second_result].compact.each { |thread| thread.join(20) }
    end
  end

  it 'returns 503 with Retry-After under default 15s Rack::Timeout when a concurrent refresh waits on a live lock' do
    with_shared_alfred_pool do
      account = create(:account)
      account.enable_features!('channel_voice')
      administrator = create(:user, account: account, role: :administrator)
      headers = administrator.create_new_auth_token
      setting = create(:telephony_autodialer_setting, account: account, voice_id_ru: 'VoiceRU', script_template_ru: 'Тест.')
      pcm = [0, 1000, 0, -1000].pack('s<*') * 4000
      synthesis_calls = Concurrent::AtomicFixnum.new(0)
      synthesis_started = Queue.new
      release_synthesis = Queue.new
      stub_counted_paused_synthesis(pcm, synthesis_calls, synthesis_started, release_synthesis)

      first_thread = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection { Telephony::Autodialer::ClipCache.new(setting, 'ru').fetch! }
      end
      Timeout.timeout(15) { synthesis_started.pop }

      timed_app = Rack::Timeout.new(Rails.application, service_timeout: 15)
      session = ActionDispatch::Integration::Session.new(timed_app)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      session.post("/api/v1/accounts/#{account.id}/telephony/autodialer/clips/ru/refresh", headers: headers, as: :json)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

      expect(session.response).to have_http_status(:service_unavailable)
      expect(session.response.headers['Retry-After']).to eq(Telephony::Autodialer::ClipCache::SYNTHESIS_RETRY_AFTER_SECONDS.to_s)
      expect(session.response.parsed_body).to include('code' => 'SYNTHESIS_IN_PROGRESS')
      expect(elapsed).to be < 12.0
      expect(synthesis_calls.value).to eq(1)

      release_synthesis << true
      expect(Timeout.timeout(20) { first_thread.value }).to be_ready
      expect(synthesis_calls.value).to eq(1)
    ensure
      release_synthesis << true if release_synthesis
      first_thread&.join(20)
    end
  end

  def create_healthy_account_with_due_visit
    healthy = create(:account)
    healthy.enable_features!('channel_voice')
    create(:telephony_autodialer_setting, account: healthy, enabled: true)
    create(:scheduling_appointment, account: healthy, starts_at: 2.hours.from_now, ends_at: 150.minutes.from_now, status: 'scheduled')
    healthy
  end

  def create_answered_reschedule_context
    account = create(:account)
    account.enable_features!('channel_voice', 'crm_tasks')
    create(:user, account: account, role: :administrator)
    create(:telephony_autodialer_setting, account: account, enabled: true)
    conversation = create(:conversation, account: account)
    appointment = create(
      :scheduling_appointment,
      account: account, contact: conversation.contact, conversation: conversation,
      starts_at: 2.hours.from_now, ends_at: 150.minutes.from_now, status: 'scheduled'
    )
    attempt = create(:telephony_autodialer_attempt, :answered, appointment: appointment)
    [account, appointment, attempt]
  end

  def pause_before_crm_task_upsert(callback_paused, release_callback)
    allow(Crm::Tasks::UpsertService).to receive(:new).and_wrap_original do |original, **kwargs|
      service = original.call(**kwargs)
      allow(service).to receive(:perform).and_wrap_original do |perform_method, *args|
        callback_paused << true
        Timeout.timeout(15) { release_callback.pop }
        perform_method.call(*args)
      end
      service
    end
  end

  def stub_paused_elevenlabs_synthesis(pcm, synthesis_started, release_synthesis)
    client = instance_double(Telephony::Autodialer::ElevenLabsClient)
    allow(Telephony::Autodialer::ElevenLabsClient).to receive(:new).and_return(client)
    allow(client).to receive(:synthesize) do
      synthesis_started << true
      Timeout.timeout(15) { release_synthesis.pop }
      pcm
    end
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
        Account.transaction do
          Account.lock('FOR KEY SHARE').find(account_id)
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
                AND query ILIKE '%FOR KEY SHARE%'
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

  def synchronize_first_setting_insert(account_id, barrier)
    allow(Telephony::Autodialer::Setting).to receive(:create!).and_wrap_original do |original, *args, **kwargs, &block|
      barrier.wait(15) if kwargs[:account_id] == account_id
      original.call(*args, **kwargs, &block)
    end
  end

  def send_concurrent_patch(account_id, headers, attributes)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        session = ActionDispatch::Integration::Session.new(Rails.application)
        session.patch(
          "/api/v1/accounts/#{account_id}/telephony/autodialer",
          params: { autodialer: attributes }, headers: headers, as: :json
        )
        session.response.status
      end
    end
  end

  def with_shared_alfred_pool
    original_pool = $alfred # rubocop:disable Style/GlobalVars
    shared_redis = MockRedis.new
    $alfred = ConnectionPool.new(size: 1, timeout: 5) do # rubocop:disable Style/GlobalVars
      Redis::Namespace.new('alfred', redis: shared_redis, warning: true)
    end
    yield
  ensure
    $alfred = original_pool # rubocop:disable Style/GlobalVars
  end

  def stub_counted_paused_synthesis(pcm, synthesis_calls, synthesis_started, release_synthesis)
    client = instance_double(Telephony::Autodialer::ElevenLabsClient)
    allow(Telephony::Autodialer::ElevenLabsClient).to receive(:new).and_return(client)
    allow(client).to receive(:synthesize) do
      synthesis_calls.increment
      synthesis_started << true
      Timeout.timeout(15) { release_synthesis.pop }
      pcm
    end
  end

  def verify_preserved_clip_audio(clip, headers)
    expect(ActiveStorage::Attachment.where(record_type: 'Telephony::Autodialer::Clip', record_id: clip.id).count).to eq(1)
    expect(ActiveStorage::Blob.exists?(clip.audio.blob.id)).to be(true)
    wav = clip.wav_bytes
    verify_preview_audio(clip, headers, wav)
    verify_webhook_audio(clip, wav)
  end

  def verify_preview_audio(clip, headers, wav)
    get "/api/v1/accounts/#{clip.account_id}/telephony/autodialer/clips/#{clip.language}", headers: headers
    expect(response).to have_http_status(:ok)
    expect(response.body.b).to eq(wav.b)
  end

  def verify_webhook_audio(clip, wav)
    expect(wav.byteslice(0, 4)).to eq('RIFF')
    token = clip.signed_id(purpose: Telephony::Autodialer::Clip::MEDIA_PURPOSE, expires_in: 3.minutes)
    get '/webhooks/autodialer/audio.wav', params: { token: token }
    expect(response).to have_http_status(:ok)
    expect(response.body.b).to eq(wav.b)
  end

  def track_synthesis_lock_contention(contended)
    allow(Redis::LockManager).to receive(:new).and_wrap_original do |original|
      manager = original.call
      allow(manager).to receive(:lock).and_wrap_original do |lock_method, *args|
        acquired = lock_method.call(*args)
        contended << true unless acquired
        acquired
      end
      manager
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

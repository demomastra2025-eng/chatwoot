# MEDELEMENT_SCHEDULE_REQUEST_CAP (default 600) limits all windows per hook and run.
# MEDELEMENT_SCHEDULE_FIRST_FILL_CAP (default 40) separately limits windows with no shadow row.
class Integrations::Medelement::SchedulesSyncService
  SCHEDULE_HORIZON_DAYS = 90
  NEAR_HORIZON_DAYS = 2
  REQUEST_CAP = 600
  FIRST_FILL_CAP = 40
  FAILURE_BACKOFF = 15.minutes
  MAX_FAILURE_BACKOFF = 6.hours
  NEAR_REFRESH = 1.hour
  FAR_REFRESH = 12.hours
  NEAR_RETRY_DELAY = 5.minutes
  NEAR_RETRY_PAUSE_BUFFER_SECONDS = 5
  MAX_INTERACTIVE_LOCK_TIMEOUT_MS = 500
  MIN_INTERACTIVE_LOCK_TIMEOUT_MS = 50
  LIVE_NEAR_REFRESH_COOLDOWN = 2.minutes
  LONG_REFRESH = 48.hours
  LAST_SEEN_MAX_AGE = 1.hour
  SPECIALIST_CODE_KEY = Integrations::Medelement::SpecialistsSyncService::SPECIALIST_CODE_KEY
  LAST_SEEN_AT_KEY = Integrations::Medelement::SpecialistsSyncService::LAST_SEEN_AT_KEY

  def self.refresh_interval(offset)
    return NEAR_REFRESH if offset < NEAR_HORIZON_DAYS
    return FAR_REFRESH if offset < 15

    LONG_REFRESH
  end

  def self.refresh_guard(pool: nil)
    Integrations::Medelement::ScheduleRefreshGuard.new(pool: pool)
  end

  def self.live_refresh_cooldown_key(hook:, resource:)
    refresh_guard.cooldown_key(hook.id, resource.id)
  end

  def self.live_refresh_cooling_down?(hook:, resource:, pool: nil)
    refresh_guard(pool: pool).cooling_down?(hook: hook, resource: resource)
  end

  def self.clear_near_retry_dedupe!(hook:, pool: nil)
    refresh_guard(pool: pool).clear_near_retry_dedupe!(hook: hook)
  end

  attr_reader :lock_fallback_days

  def self.deadline_expired?(deadline)
    deadline.present? && !deadline.remaining.positive?
  end

  def self.refresh_near_days(hook:, resource:, dates:, deadline:, pool: nil)
    sorted_dates = Array(dates).map(&:to_date).uniq.sort
    return false if sorted_dates.empty? || deadline_expired?(deadline)

    guard = refresh_guard(pool: pool)
    outcome = guard.with_live_refresh_lock(hook: hook, resource: resource, dates: sorted_dates) do
      configuration = Integrations::Medelement::Configuration.new(hook: hook)
      client = Integrations::Medelement::Client.new(
        configuration: configuration, retry_profile: :lookup, deadline: deadline, lane: :live_refresh
      )
      service = new(hook: hook, client: client, configuration: configuration, pool: pool)
      service.refresh_resource_days(resource, sorted_dates, deadline: deadline)
      service.lock_fallback_days.presence || true
    end
    return outcome unless outcome == :locked

    guard.wait_for_live_refresh_release(hook: hook, resource: resource, deadline: deadline)
  rescue StandardError => e
    guard.mark_cooldown!(hook: hook, resource: resource)
    Rails.logger.warn("[MEDELEMENT::SCHEDULE_LIVE_REFRESH] account=#{resource.account_id} resource=#{resource.id} error=#{e.class}")
    false
  end

  def initialize(hook:, client:, configuration:, now: Time.current, **options)
    @hook = hook
    @client = client
    @configuration = configuration
    @now = now
    @near_only = options.fetch(:near_only, false)
    @pool = options[:pool]
    @refresh_guard = self.class.refresh_guard(pool: @pool)
    @lock_fallback_days = {}
  end

  def perform
    @today = now.in_time_zone(configuration.time_zone).to_date
    @counters = { created_count: 0, updated_count: 0, unverified_count: 0, skipped_count: 0, request_count: 0 }
    @near_refreshed_count = 0
    @lock_fallback_days = {}
    due = due_days
    selected = select_windows(due)
    @counters[:skipped_count] = due.size
    first_error, rate_limit_error, near_days_remaining = refresh_selected(selected)
    raise first_error if first_error

    @refresh_guard.reset_near_retry_chain!(hook: hook) unless near_days_remaining
    if rate_limit_error
      schedule_near_retry!(rate_limit_error) if near_days_remaining
      return @counters
    end

    prune_old_days unless @near_only
    @counters
  end

  def refresh_resource_days(resource, dates, deadline: nil)
    sorted_dates = Array(dates).map(&:to_date).uniq.sort
    return if sorted_dates.empty?

    @today = now.in_time_zone(configuration.time_zone).to_date
    @counters = { created_count: 0, updated_count: 0, unverified_count: 0, skipped_count: 0, request_count: 0 }
    @near_refreshed_count = 0
    @lock_fallback_days = {}
    stored = Integrations::Medelement::ScheduleDay.where(
      account_id: hook.account_id, hook_id: hook.id, resource_id: resource.id, date: sorted_dates
    ).index_by(&:date)
    refresh(sorted_dates.map { |date| [resource, date, stored[date]] }, lane: :live_refresh, retry_429: false, deadline: deadline)
    @counters
  end

  private

  attr_reader :client, :configuration, :hook, :now, :today

  def due_days
    candidates = []
    resources.find_in_batches(batch_size: 100) { |batch| candidates.concat(due_days_for_batch(batch)) }
    candidates.sort_by do |resource, date, stored|
      checked_at = stored&.status == 'unverified' ? stored.last_attempted_at : stored&.source_checked_at
      [date < today + 2 ? 0 : 1, stored.nil? ? 1 : 0, checked_at || Time.zone.at(0), date, resource.id]
    end
  end

  def horizon_days
    @near_only ? NEAR_HORIZON_DAYS : SCHEDULE_HORIZON_DAYS
  end

  def due_days_for_batch(batch)
    existing = Integrations::Medelement::ScheduleDay.where(
      account_id: hook.account_id, hook_id: hook.id, resource_id: batch.map(&:id),
      date: today...(today + horizon_days)
    ).index_by { |day| [day.resource_id, day.date] }
    batch.flat_map { |resource| due_days_for_resource(resource, existing) }
  end

  def due_days_for_resource(resource, existing)
    return [] unless recently_polled?(resource)

    changes = Integrations::Medelement::ScheduleChangeTracker.new(hook: hook).changes_for(resource.id)
    horizon_days.times.filter_map do |offset|
      date = today + offset
      stored = existing[[resource.id, date]]
      [resource, date, stored] if due?(stored, offset, changes[date.iso8601])
    end
  end

  def resources
    hook.account.scheduling_resources.available_for_scheduling
        .where("NULLIF(custom_attributes ->> '#{SPECIALIST_CODE_KEY}', '') IS NOT NULL")
  end

  def recently_polled?(resource)
    value = resource.custom_attributes[LAST_SEEN_AT_KEY]
    value.present? && Time.iso8601(value) >= now - LAST_SEEN_MAX_AGE
  rescue ArgumentError, TypeError
    false
  end

  def due?(stored, offset, changed_at = nil)
    return false if retry_backoff?(stored)

    checked_at = stored&.source_checked_at
    refresh_interval = self.class.refresh_interval(offset)
    return true if checked_at.nil? || checked_at <= now - refresh_interval

    changed_at.present? && Time.iso8601(changed_at) > checked_at
  rescue ArgumentError
    false
  end

  def retry_backoff?(stored)
    return false unless stored&.last_attempted_at

    if stored.status.in?(%w[confirmed empty_confirmed])
      return false unless stored.source_checked_at && stored.last_attempted_at > stored.source_checked_at

      return stored.last_attempted_at > now - FAILURE_BACKOFF
    end
    return false unless stored.status == 'unverified'

    exponent = (stored.consecutive_empty_count - 1).clamp(0, 5)
    delay = [FAILURE_BACKOFF * (2**exponent), MAX_FAILURE_BACKOFF].min
    stored.last_attempted_at > now - delay
  end

  def due_windows(due)
    priority = due.each_with_index.to_h { |(resource, date, _stored), index| [[resource.id, date], index] }
    windows = due.group_by { |resource, _date, _stored| resource.id }.values.flat_map { |days| windows_for_resource(days) }
    windows.sort_by { |days| days.map { |resource, date, _stored| priority.fetch([resource.id, date]) }.min }
  end

  def select_windows(due)
    total_cap = env_cap('MEDELEMENT_SCHEDULE_REQUEST_CAP', REQUEST_CAP)
    fill_cap = env_cap('MEDELEMENT_SCHEDULE_FIRST_FILL_CAP', FIRST_FILL_CAP)
    selected = []
    fills = 0
    due_windows(due).each do |window|
      break if selected.size >= total_cap
      next if window.first.last.nil? && fills >= fill_cap

      selected << window
      fills += 1 if window.first.last.nil?
    end
    selected
  end

  def env_cap(name, default)
    value = Integer(ENV.fetch(name, default))
    value.positive? ? value : default
  rescue ArgumentError, TypeError
    default
  end

  def windows_for_resource(days)
    days.sort_by { |_resource, date, _stored| date }.each_with_object([]) do |day, windows|
      window = windows.last
      if window && day[2].nil? == window.last[2].nil? &&
         day[1] == window.last[1] + 1 &&
         day[1] <= window.first[1] + Integrations::Medelement::Client::MAX_TIMETABLE_DAYS - 1
        window << day
      else
        windows << [day]
      end
    end
  end

  def prune_old_days
    scope = Integrations::Medelement::ScheduleDay.where(account_id: hook.account_id, hook_id: hook.id)
    scope.where('date < ?', today - 1).delete_all
  end

  def refresh_selected(selected)
    first_error = nil
    selected.each_with_index do |days, index|
      @counters[:skipped_count] -= days.size
      refresh(days)
    rescue Integrations::Medelement::Client::ApiError => e
      return [first_error, e, selected[index..].any? { |window| near_window?(window) }] if rate_limit_error?(e)

      first_error ||= e
    end
    [first_error, nil, false]
  end

  def rate_limit_error?(error)
    error.status == 429 || error.is_a?(Integrations::Medelement::Client::RateLimitedError)
  end

  def near_window?(days)
    days.any? { |_resource, date, _stored| date < today + 2 }
  end

  def schedule_near_retry!(rate_limit_error = nil)
    return unless hook.enabled?

    delay_seconds = near_retry_delay_seconds(rate_limit_error)
    return unless @refresh_guard.reserve_near_retry!(hook: hook, dedupe_ttl: near_retry_dedupe_ttl(delay_seconds))

    job = Integrations::Medelement::ScheduledSyncJob.set(wait: delay_seconds.seconds).perform_later(hook.id, %w[schedules], near_only: true)
    @refresh_guard.rollback_near_retry!(hook: hook) if job.respond_to?(:successfully_enqueued?) && !job.successfully_enqueued?
  rescue StandardError => e
    @refresh_guard.rollback_near_retry!(hook: hook)
    Rails.logger.warn("[MEDELEMENT::SCHEDULES_SYNC] Failed to schedule near retry hook=#{hook.id} error=#{e.class}")
  end

  def near_retry_dedupe_ttl(delay_seconds)
    [Integrations::Medelement::ScheduleRefreshGuard::NEAR_RETRY_DEDUPE_TTL_SECONDS, delay_seconds + 2.minutes.to_i].max
  end

  def near_retry_delay_seconds(rate_limit_error)
    min_delay = rate_limit_error&.status == 429 ? FAILURE_BACKOFF.to_i + NEAR_RETRY_PAUSE_BUFFER_SECONDS : NEAR_RETRY_DELAY.to_i
    pause_seconds = active_pause_seconds(rate_limit_error)
    pause_delay = pause_seconds.positive? ? (pause_seconds + NEAR_RETRY_PAUSE_BUFFER_SECONDS).ceil : 0
    [min_delay, pause_delay].max
  end

  def active_pause_seconds(rate_limit_error)
    error_pause = rate_limit_error.respond_to?(:retry_after_ms) ? rate_limit_error.retry_after_ms.to_f / 1000.0 : 0.0
    [error_pause, current_rate_limiter_pause_seconds].max
  end

  def current_rate_limiter_pause_seconds
    return 0.0 unless configuration.respond_to?(:integrator_key)

    Integrations::Medelement::RequestRateLimiter.new(
      integrator_key: configuration.integrator_key,
      account_login: configuration.company_login,
      interval_ms: configuration.throttle_ms,
      budget_per_minute: configuration.request_budget_per_minute,
      live_reserve_per_minute: configuration.live_reserve_per_minute,
      connection_pool: @pool
    ).active_pause_ms.to_f / 1000.0
  rescue StandardError
    0.0
  end

  def refresh(days, lane: nil, retry_429: nil, deadline: nil)
    @active_deadline = deadline
    resource = days.first.first
    dates = days.map { |_resource, date, _stored| date }
    @counters[:request_count] += 1
    payload = fetch_timetable(resource, dates, timetable_options(days, lane, retry_429), deadline)
    deadline&.check!
    apply_timetable_payload(days, resource, payload)
  rescue Integrations::Medelement::Client::ApiError => e
    record_api_failure(days, resource, e) unless %w[live live_refresh].include?(lane.to_s)
    raise
  ensure
    @active_deadline = nil
  end

  def fetch_timetable(resource, dates, options, deadline)
    request = lambda do
      client.timetable(specialist_code: resource.custom_attributes[SPECIALIST_CODE_KEY].to_s,
                       starts_on: dates.min, ends_on: dates.max, **options)
    end
    return request.call unless deadline

    deadline.check!
    Timeout.timeout(deadline.remaining) { request.call }
  end

  def apply_timetable_payload(days, resource, payload)
    days.each do |_day_resource, date, stored|
      day = payload[date.strftime('%d.%m.%Y')] if payload.is_a?(Hash)
      kind, windows = classify_day(day, date)
      kind == :unverified ? mark_unverified(resource, date, stored) : persist_day(resource, date, stored, windows, day)
    end
  end

  def timetable_options(days, lane, retry_429)
    effective_lane = lane || (near_window?(days) ? :sync_near : :sync_far)
    { allow_partial: true, lane: effective_lane, retry_429: retry_429.nil? ? effective_lane == :sync_near : retry_429 }
  end

  def record_api_failure(days, resource, error = nil)
    if error.is_a?(Integrations::Medelement::Client::RateLimitedError)
      @counters[:skipped_count] += days.size
      return
    end

    days.each do |_day_resource, date, stored|
      with_locked_schedule_day(resource, date) do |current|
        next if newer_confirmation?(current, stored)

        if current&.status.in?(%w[confirmed empty_confirmed])
          current.update!(last_attempted_at: now)
        else
          mark_unverified_record(current, resource, date)
        end
      end
    end
  end

  def classify_day(day, date)
    rows = timetable_rows(day)
    return [:unverified, nil] unless rows
    return [:day_off, []] if rows.empty? && day_off_marker?(day)
    return [:unverified, nil] if rows.empty? || !valid_working_hours?(day['specialistWorkingHours'], date)

    windows = normalized_windows(rows, date)
    return [:unverified, nil] if windows.nil?
    return [:day_off, []] if windows.empty?

    [:working, windows]
  end

  def day_off_marker?(day)
    day['specialistWorkingHours'] == 'day off' || day['clinicWorkingHours'] == 'day off'
  end

  def valid_working_hours?(hours, date)
    return false unless hours.is_a?(Hash)

    start_minute = minute_of_day(hours['start'], date)
    end_minute = minute_of_day(hours['end'], date, allow_next_midnight: true)
    start_minute && end_minute && end_minute > start_minute
  end

  def normalized_windows(rows, date)
    windows = rows.filter_map { |row| normalized_window(row, date) }
    return if windows.include?(:invalid)

    windows.sort_by { |window| window[:start_minute] }
  end

  def timetable_rows(day)
    return unless day.is_a?(Hash) && day['timetable'].is_a?(Array)

    rows = day['timetable']
    return unless rows.all?(Hash)
    return unless rows.all? { |row| !Integrations::Medelement::TimetableWorking.normalize(row['working']).nil? }

    rows
  end

  def normalized_window(row, date)
    return unless Integrations::Medelement::TimetableWorking.working?(row['working'])

    start_minute = minute_of_day(row['start'], date)
    end_minute = minute_of_day(row['end'], date, allow_next_midnight: true)
    return :invalid if start_minute.nil? || end_minute.nil? || end_minute <= start_minute

    {
      start_minute: start_minute, end_minute: end_minute,
      cabinet_code: row['cabinetCode'] || row['cabinet_code'],
      working: row['working'], type: row['type']
    }.compact
  end

  def minute_of_day(value, date, allow_next_midnight: false)
    parsed = DateTime.strptime(value.to_s, '%d.%m.%Y %H:%M')
    return (parsed.hour * 60) + parsed.minute if parsed.to_date == date
    return 1440 if allow_next_midnight && parsed.to_date == date + 1 && parsed.hour.zero? && parsed.minute.zero?
  rescue ArgumentError, TypeError
    nil
  end

  def with_locked_schedule_day(resource, date)
    retried = false
    begin
      Integrations::Medelement::ScheduleDay.transaction(requires_new: true) do
        apply_interactive_lock_timeout!(@active_deadline) if @active_deadline
        current = Integrations::Medelement::ScheduleDay.lock.find_by(
          account_id: hook.account_id, hook_id: hook.id,
          specialist_code: resource.custom_attributes[SPECIALIST_CODE_KEY].to_s, date: date
        )
        yield current
      end
    rescue ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid => e
      raise if retried || (e.is_a?(ActiveRecord::RecordInvalid) && !uniqueness_conflict?(e))

      retried = true
      retry
    end
  end

  def apply_interactive_lock_timeout!(deadline)
    remaining_ms = (deadline.remaining * 1000).floor
    raise ActiveRecord::LockWaitTimeout, 'Interactive deadline exhausted before row lock' if remaining_ms < MIN_INTERACTIVE_LOCK_TIMEOUT_MS

    lock_ms = (remaining_ms - 25).clamp(1, MAX_INTERACTIVE_LOCK_TIMEOUT_MS)
    Integrations::Medelement::ScheduleDay.connection.execute("SET LOCAL lock_timeout = '#{lock_ms}ms'")
  end

  def uniqueness_conflict?(error)
    error.record.is_a?(Integrations::Medelement::ScheduleDay) && error.record.errors.of_kind?(:specialist_code, :taken)
  end

  def confirmed_row?(record)
    record.present? && record.status.in?(%w[confirmed empty_confirmed]) && record.source_checked_at.present?
  end

  def newer_confirmation?(current, stored)
    return false unless confirmed_row?(current)
    return true if current.source_checked_at >= now

    stored_checked_at = stored&.source_checked_at
    stored_checked_at.nil? || current.source_checked_at > stored_checked_at
  end

  def stale_write?(current, stored, windows)
    return true if current&.source_checked_at.present? && current.source_checked_at > now

    windows.empty? && newer_confirmation?(current, stored)
  end

  def next_empty_count(record, windows)
    return 0 if windows.any?
    return 1 if record.status == 'unverified'

    record.consecutive_empty_count + 1
  end

  def persist_day(resource, date, stored, windows, day)
    with_locked_schedule_day(resource, date) do |current|
      next if stale_write?(current, stored, windows)

      save_day_record(current, resource, date, windows, day)
    end
  rescue ActiveRecord::LockWaitTimeout
    raise unless @active_deadline

    @lock_fallback_days[date] = build_fallback_day(resource, date, stored, windows)
  end

  def build_fallback_day(resource, date, stored, windows)
    record = stored ? stored.dup : new_day(resource, date)
    empty_count = next_empty_count(record, windows)
    status = day_status(windows, empty_count)
    stringified = windows.map(&:stringify_keys)
    record.assign_attributes(
      windows: status == 'empty_confirmed' || stringified.any? ? stringified : record.windows,
      status: status, consecutive_empty_count: empty_count,
      source_checked_at: now, last_attempted_at: now
    )
    record
  end

  def save_day_record(current, resource, date, windows, day)
    record = current || new_day(resource, date)
    empty_count = next_empty_count(record, windows)
    status = day_status(windows, empty_count)
    record.update!(
      windows: status == 'empty_confirmed' || windows.any? ? windows : record.windows,
      status: status, consecutive_empty_count: empty_count,
      source_checked_at: now, last_attempted_at: now,
      raw_digest: Digest::SHA256.hexdigest(JSON.generate(day))
    )
    @counters[current ? :updated_count : :created_count] += 1
    @near_refreshed_count += 1 if date < today + NEAR_HORIZON_DAYS
  end

  def day_status(windows, empty_count)
    return 'confirmed' if windows.any?
    return 'empty_confirmed' if empty_count >= 2

    'empty_unconfirmed'
  end

  def mark_unverified(resource, date, stored)
    with_locked_schedule_day(resource, date) do |current|
      next if newer_confirmation?(current, stored)

      mark_unverified_record(current, resource, date)
    end
  rescue ActiveRecord::LockWaitTimeout
    raise unless @active_deadline
  end

  def mark_unverified_record(current, resource, date)
    record = current || new_day(resource, date)
    failures = record.status == 'unverified' ? record.consecutive_empty_count + 1 : 1
    record.update!(status: 'unverified', consecutive_empty_count: failures, last_attempted_at: now)
    @counters[:unverified_count] += 1
    Rails.logger.warn(
      "[MEDELEMENT::SCHEDULES_SYNC] Unverified day account=#{hook.account_id} hook=#{hook.id} " \
      "resource_id=#{resource.id} date=#{date}"
    )
  end

  def new_day(resource, date)
    Integrations::Medelement::ScheduleDay.new(
      account: hook.account, hook: hook, resource: resource,
      specialist_code: resource.custom_attributes[SPECIALIST_CODE_KEY].to_s, date: date
    )
  end
end

# MEDELEMENT_SCHEDULE_REQUEST_CAP (default 600) limits all windows per hook and run.
# MEDELEMENT_SCHEDULE_FIRST_FILL_CAP (default 40) separately limits windows with no shadow row.
class Integrations::Medelement::SchedulesSyncService
  SCHEDULE_HORIZON_DAYS = 90
  REQUEST_CAP = 600
  FIRST_FILL_CAP = 40
  FAILURE_BACKOFF = 15.minutes
  MAX_FAILURE_BACKOFF = 6.hours
  NEAR_REFRESH = 4.hours
  FAR_REFRESH = 12.hours
  LONG_REFRESH = 48.hours
  REFRESH_LEEWAY = 10.minutes
  INTERRUPTED_RETRY_DELAY = 5.minutes
  LAST_SEEN_MAX_AGE = 90.minutes
  CACHED_LAST_SEEN_MAX_AGE = 24.hours
  SPECIALIST_CODE_KEY = Integrations::Medelement::SpecialistsSyncService::SPECIALIST_CODE_KEY
  LAST_SEEN_AT_KEY = Integrations::Medelement::SpecialistsSyncService::LAST_SEEN_AT_KEY
  CLAIM_RETRY_LUA = <<~LUA.freeze
    local cur, cur_ttl, req, ttl = redis.call('GET', KEYS[1]), redis.call('TTL', KEYS[1]), ARGV[1], tonumber(ARGV[2])
    if not cur then redis.call('SET', KEYS[1], req, 'EX', ttl); return {'created', '', 0, req} end
    local have, missing, merged = {}, false, {}
    for p in string.gmatch(cur, '[^,]+') do have[p] = true end
    for p in string.gmatch(req, '[^,]+') do if not have[p] then missing = true; have[p] = true end end
    if not missing then return {'covered'} end
    for p in string.gmatch(ARGV[3], '[^,]+') do if have[p] then merged[#merged + 1] = p end end
    local val = table.concat(merged, ',')
    redis.call('SET', KEYS[1], val, 'EX', math.max(cur_ttl, ttl))
    return {'upgraded', cur, cur_ttl, val}
  LUA

  def self.refresh_interval(offset)
    return NEAR_REFRESH if offset < 2

    offset < 15 ? FAR_REFRESH : LONG_REFRESH
  end

  def initialize(hook:, client:, configuration:, now: Time.current, **options)
    @hook = hook
    @client = client
    @configuration = configuration
    @now = now
    @near_deadline = options[:near_deadline]
    @last_seen_max_age = options.fetch(:last_seen_max_age, LAST_SEEN_MAX_AGE)
    @specialist_codes, @request_cap, @first_fill_cap = options.values_at(:specialist_codes, :request_cap, :first_fill_cap)
  end

  def schedule_followup_retry!(phases: %w[schedules]) = schedule_interrupted_retry!(:deadline, phases: phases)

  def remaining_budget
    { request_cap: [effective_cap(@request_cap, 'MEDELEMENT_SCHEDULE_REQUEST_CAP', REQUEST_CAP) - @counters[:request_count].to_i, 0].max,
      first_fill_cap: [effective_cap(@first_fill_cap, 'MEDELEMENT_SCHEDULE_FIRST_FILL_CAP', FIRST_FILL_CAP) - @first_fill_used.to_i, 0].max }
  end

  def perform
    @today = now.in_time_zone(configuration.time_zone).to_date
    @counters = { created_count: 0, updated_count: 0, unverified_count: 0, skipped_count: 0, request_count: 0 }
    @first_fill_used = 0
    deadline = effective_near_deadline
    Integrations::Medelement::RequestRetryPolicy.with_near_deadline(deadline) do
      due = due_days
      @counters[:skipped_count] = due.size
      first_error, stop_error, missed_near = refresh_selected(select_windows(due), deadline)
      raise first_error if first_error
      return @counters.tap { schedule_interrupted_retry!(stop_error) if missed_near } if stop_error

      prune_old_days
      @counters
    end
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

  def due_days_for_batch(batch)
    existing = Integrations::Medelement::ScheduleDay.where(account_id: hook.account_id, hook_id: hook.id, resource_id: batch.map(&:id),
                                                           date: today...(today + SCHEDULE_HORIZON_DAYS)).index_by { |d| [d.resource_id, d.date] }
    batch.flat_map { |resource| due_days_for_resource(resource, existing) }
  end

  def due_days_for_resource(resource, existing)
    return [] unless recently_polled?(resource)

    changes = Integrations::Medelement::ScheduleChangeTracker.new(hook: hook).changes_for(resource.id)
    SCHEDULE_HORIZON_DAYS.times.filter_map do |offset|
      date = today + offset
      [resource, date, existing[[resource.id, date]]] if due?(existing[[resource.id, date]], offset, changes[date.iso8601])
    end
  end

  def resources
    scope = hook.account.scheduling_resources.available_for_scheduling.where("NULLIF(custom_attributes ->> '#{SPECIALIST_CODE_KEY}', '') IS NOT NULL")
    @specialist_codes ? scope.where("custom_attributes ->> '#{SPECIALIST_CODE_KEY}' IN (?)", @specialist_codes) : scope
  end

  def recently_polled?(resource)
    value = resource.custom_attributes[LAST_SEEN_AT_KEY]
    value.present? && Time.iso8601(value) >= now - @last_seen_max_age
  rescue ArgumentError, TypeError
    false
  end

  def due?(stored, offset, changed_at = nil)
    return false if retry_backoff?(stored)

    checked_at = stored&.source_checked_at
    refresh_interval = [self.class.refresh_interval(offset) - REFRESH_LEEWAY, 1.minute].max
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
    total_cap = effective_cap(@request_cap, 'MEDELEMENT_SCHEDULE_REQUEST_CAP', REQUEST_CAP)
    fill_cap = effective_cap(@first_fill_cap, 'MEDELEMENT_SCHEDULE_FIRST_FILL_CAP', FIRST_FILL_CAP)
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

  def effective_cap(override, name, default) = override.nil? ? env_cap(name, default) : [override.to_i, 0].max

  def env_cap(name, default)
    value = Integer(ENV.fetch(name, default))
    value.positive? ? value : default
  rescue ArgumentError, TypeError
    default
  end

  def windows_for_resource(days)
    max_span = Integrations::Medelement::Client::MAX_TIMETABLE_DAYS - 1
    days.sort_by { |_r, date, _s| date }.each_with_object([]) do |day, windows|
      w = windows.last
      if w && day[2].nil? == w.last[2].nil? && day[1] == w.last[1] + 1 && day[1] <= w.first[1] + max_span
        w << day
      else
        windows << [day]
      end
    end
  end

  def prune_old_days
    Integrations::Medelement::ScheduleDay.where(account_id: hook.account_id, hook_id: hook.id).where('date < ?', today - 1).delete_all
  end

  def effective_near_deadline
    @near_deadline || Integrations::Medelement::RequestRetryPolicy.current_near_deadline ||
      Integrations::Medelement::RequestDeadline.new(seconds: Integrations::Medelement::RequestRetryPolicy::SYNC_NEAR_MAX_WAIT_SECONDS)
  end

  def refresh_selected(selected, deadline)
    first_error = nil
    had_near = false
    selected.each_with_index do |days, index|
      near = near_window?(days)
      had_near ||= near
      return [first_error, :deadline, near_remaining?(selected, index)] if deadline_expired?(had_near, deadline)

      @counters[:skipped_count] -= days.size
      refresh(days, near: near, deadline: deadline)
    rescue Integrations::Medelement::RequestDeadline::ExceededError => e
      return [first_error, e, near_remaining?(selected, index)]
    rescue Integrations::Medelement::Client::ApiError => e
      return [first_error, e, near_remaining?(selected, index)] if stop_on_error?(e, near, deadline)

      first_error ||= e
    end
    [first_error, nil, false]
  end

  def stop_on_error?(error, near, deadline)
    error.status == 429 || error.is_a?(Integrations::Medelement::Client::RateLimitedError) || deadline_expired?(near, deadline)
  end

  def deadline_expired?(near, deadline) = near && deadline&.db_expired?
  def near_window?(days) = days.any? { |_resource, date, _stored| date < today + 2 }
  def near_remaining?(selected, index) = selected[index..].any? { |window| near_window?(window) }

  def schedule_interrupted_retry!(error, phases: %w[schedules])
    return if hook.disabled?

    delay = retry_delay_seconds(error)
    key = "MEDELEMENT_SCHEDULES_RETRY::#{hook.id}"
    claim = claim_retry_phases(key, ordered_retry_phases(phases), [delay, 1].max)
    enqueue_retry_job(key, delay, claim) unless claim.first == 'covered'
  rescue StandardError => e
    restore_retry_phases(key, *claim) if claim && claim.first != 'covered'
    Rails.logger.warn("[MEDELEMENT::SCHEDULES_SYNC] Failed to enqueue delayed retry hook=#{hook.id} error=#{e.class}")
  end

  def ordered_retry_phases(phases) = Integrations::Medelement::SyncRun::PHASES.select { |p| p.in?(Array(phases).map(&:to_s)) }

  def enqueue_retry_job(key, delay, claim)
    job = Integrations::Medelement::SyncJob.set(wait: delay.seconds).perform_later(hook.id, nil, claim.last.split(','))
    restore_retry_phases(key, *claim) unless job&.successfully_enqueued?
  end

  def claim_retry_phases(key, ordered, ttl)
    $alfred.with do |conn| # rubocop:disable Style/GlobalVars
      next claim_retry_phases_mock(conn, key, ordered, ttl) if defined?(::MockRedis) && conn.redis.instance_of?(::MockRedis)

      argv = [ordered.join(','), ttl, Integrations::Medelement::SyncRun::PHASES.join(',')]
      conn.call_with_namespace(:eval, CLAIM_RETRY_LUA, keys: [key], argv: argv)
    end
  end

  def claim_retry_phases_mock(conn, key, ordered, ttl)
    cur = conn.get(key)
    return conn.set(key, ordered.join(','), ex: ttl) && ['created', '', 0, ordered.join(',')] unless cur
    return ['covered'] if (ordered - cur.split(',')).empty?

    cur_ttl = conn.ttl(key).to_i
    merged = ordered_retry_phases(cur.split(',') | ordered).join(',')
    conn.set(key, merged, ex: [cur_ttl, ttl].max) && ['upgraded', cur, cur_ttl, merged]
  end

  def restore_retry_phases(key, status, prev, prev_ttl, _merged = nil)
    status == 'upgraded' && prev_ttl.to_i.positive? ? Redis::Alfred.set(key, prev, ex: prev_ttl.to_i) : Redis::Alfred.delete(key)
  end

  def retry_delay_seconds(error)
    pause = [error.respond_to?(:retry_after_ms) ? error.retry_after_ms.to_f / 1000.0 : 0.0, active_pause_seconds].max
    base = error.respond_to?(:status) && error.status == 429 ? FAILURE_BACKOFF.to_i + 5 : nil
    base ||= error.is_a?(Integrations::Medelement::Client::RateLimitedError) ? 60 : INTERRUPTED_RETRY_DELAY.to_i
    [base, pause.positive? ? (pause + 5).ceil : 0].max.clamp(60, 1.hour.to_i + 5)
  end

  def active_pause_seconds
    return 0.0 unless configuration.respond_to?(:integrator_key)

    Integrations::Medelement::RequestRateLimiter.new(
      integrator_key: configuration.integrator_key, account_login: configuration.company_login, interval_ms: configuration.throttle_ms,
      budget_per_minute: configuration.request_budget_per_minute, live_reserve_per_minute: configuration.live_reserve_per_minute
    ).active_pause_ms.to_f / 1000.0
  rescue StandardError
    0.0
  end

  def refresh(days, near: near_window?(days), deadline: nil)
    resource = days.first.first
    dates = days.map { |_resource, date, _stored| date }
    @db_deadline = near ? deadline : nil
    @counters[:request_count] += 1
    @first_fill_used += 1 if days.first.last.nil?
    payload = client.timetable(specialist_code: resource.custom_attributes[SPECIALIST_CODE_KEY].to_s, starts_on: dates.min,
                               ends_on: dates.max, allow_partial: true, retry_429: near, lane: near ? :sync_near : :sync_far)
    apply_timetable_payload(days, resource, payload)
  rescue Integrations::Medelement::Client::ApiError => e
    deadline_expired?(near, deadline) ? @counters[:skipped_count] += days.size : record_api_failure(days, resource, e)
    raise
  ensure
    @db_deadline = nil
  end

  def apply_timetable_payload(days, resource, payload)
    each_day_within_deadline(days) do |date, stored|
      day = payload[date.strftime('%d.%m.%Y')] if payload.is_a?(Hash)
      kind, windows = classify_day(day, date)
      kind == :unverified ? mark_unverified(resource, date, stored) : persist_day(resource, date, stored, windows, day)
    end
  end

  def record_api_failure(days, resource, error = nil)
    return @counters[:skipped_count] += days.size if error.is_a?(Integrations::Medelement::Client::RateLimitedError)

    rate_limited = error&.status == 429
    each_day_within_deadline(days, preserve_429: error) do |date, stored|
      with_locked_schedule_day(resource, date) do |current|
        next if newer_confirmation?(current, stored)

        if current&.status.in?(%w[confirmed empty_confirmed])
          current.update!(last_attempted_at: now)
        else
          mark_unverified_record(current, resource, date, escalate: !rate_limited)
        end
        @counters[:skipped_count] += 1 if rate_limited
      end
    end
  end

  def each_day_within_deadline(days, preserve_429: nil)
    done = 0
    days.each do |_day_resource, date, stored|
      @db_deadline&.remaining_db_ms!
      yield date, stored
      done += 1
    end
  rescue Integrations::Medelement::RequestDeadline::ExceededError => e
    @counters[:skipped_count] += days.size - done
    raise preserve_429&.status == 429 ? preserve_429 : e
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

  def day_off_marker?(day) = day['specialistWorkingHours'] == 'day off' || day['clinicWorkingHours'] == 'day off'

  def valid_working_hours?(hours, date)
    return false unless hours.is_a?(Hash)

    start_minute = minute_of_day(hours['start'], date)
    end_minute = minute_of_day(hours['end'], date, allow_next_midnight: true)
    start_minute && end_minute && end_minute > start_minute
  end

  def normalized_windows(rows, date)
    windows = rows.filter_map { |row| normalized_window(row, date) }
    windows.sort_by { |window| window[:start_minute] } unless windows.include?(:invalid)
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

    { start_minute: start_minute, end_minute: end_minute,
      cabinet_code: row['cabinetCode'] || row['cabinet_code'], working: row['working'], type: row['type'] }.compact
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
      Integrations::Medelement::RequestDeadline.with_db_transaction(Integrations::Medelement::ScheduleDay, @db_deadline, always_tx: true) do |refresh|
        current = locked_schedule_day(resource, date)
        refresh.call
        yield current
      end
    rescue ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid => e
      raise if retried || (e.is_a?(ActiveRecord::RecordInvalid) && !uniqueness_conflict?(e))

      retried = true
      retry
    end
  end

  def locked_schedule_day(resource, date)
    Integrations::Medelement::ScheduleDay.lock.find_by(account_id: hook.account_id, hook_id: hook.id,
                                                       specialist_code: resource.custom_attributes[SPECIALIST_CODE_KEY].to_s, date: date)
  end

  def uniqueness_conflict?(error)
    error.record.is_a?(Integrations::Medelement::ScheduleDay) && error.record.errors.of_kind?(:specialist_code, :taken)
  end

  def confirmed_row?(record) = record.present? && record.status.in?(%w[confirmed empty_confirmed]) && record.source_checked_at.present?

  def newer_confirmation?(current, stored)
    return false unless confirmed_row?(current)
    return true if current.source_checked_at >= now

    stored&.source_checked_at.nil? || current.source_checked_at > stored.source_checked_at
  end

  def stale_write?(current, stored, windows)
    return true if current&.source_checked_at.present? && current.source_checked_at > now

    windows.empty? && newer_confirmation?(current, stored)
  end

  def next_empty_count(record, windows)
    return 0 if windows.any?

    record.status == 'unverified' ? 1 : record.consecutive_empty_count + 1
  end

  def persist_day(resource, date, stored, windows, day)
    with_locked_schedule_day(resource, date) do |current|
      next if stale_write?(current, stored, windows)

      record = current || new_day(resource, date)
      empty_count = next_empty_count(record, windows)
      status = day_status(windows, empty_count)
      record.update!(windows: status == 'empty_confirmed' || windows.any? ? windows : record.windows,
                     status: status, consecutive_empty_count: empty_count, source_checked_at: now,
                     last_attempted_at: now, raw_digest: Digest::SHA256.hexdigest(JSON.generate(day)))
      @counters[current ? :updated_count : :created_count] += 1
    end
  end

  def day_status(windows, empty_count)
    return 'confirmed' if windows.any?

    empty_count >= 2 ? 'empty_confirmed' : 'empty_unconfirmed'
  end

  def mark_unverified(resource, date, stored)
    with_locked_schedule_day(resource, date) { |cur| mark_unverified_record(cur, resource, date) unless newer_confirmation?(cur, stored) }
  end

  def mark_unverified_record(current, resource, date, escalate: true)
    record = current || new_day(resource, date)
    failures = escalate && record.status == 'unverified' ? record.consecutive_empty_count + 1 : 1
    record.update!(status: 'unverified', consecutive_empty_count: failures, last_attempted_at: now)
    @counters[:unverified_count] += 1
    msg = "account=#{hook.account_id} hook=#{hook.id} resource_id=#{resource.id} date=#{date}"
    Rails.logger.warn("[MEDELEMENT::SCHEDULES_SYNC] Unverified day #{msg}")
  end

  def new_day(resource, date)
    Integrations::Medelement::ScheduleDay.new(account: hook.account, hook: hook, resource: resource,
                                              specialist_code: resource.custom_attributes[SPECIALIST_CODE_KEY].to_s, date: date)
  end
end

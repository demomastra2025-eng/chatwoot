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
    local cur, ct, req, ttl, rem, miss = redis.call('GET', KEYS[1]), redis.call('TTL', KEYS[1]), ARGV[1], tonumber(ARGV[2]), {}, false
    if cur and ct > 0 then for it in string.gmatch(string.match(cur, '|(.*)$') or cur, '[^,]+') do
      local p, o = string.match(it, '^([^:]+):?(%d*)$'); o = tonumber(o) or 0; if p and ct > o then rem[p] = ct - o end
    end end
    for p in string.gmatch(req, '[^,]+') do if not rem[p] then miss = true end end
    if not miss then return {'covered'} end
    for p in string.gmatch(req, '[^,]+') do rem[p] = math.max(rem[p] or 0, ttl) end
    local nt, names, entries = ttl, {}, {}; for _, r in pairs(rem) do nt = math.max(nt, r) end
    for p in string.gmatch(ARGV[3], '[^,]+') do if rem[p] then names[#names + 1], entries[#entries + 1] = p, p .. ':' .. (nt - rem[p]) end end
    redis.call('SET', KEYS[1], ARGV[4] .. '|' .. table.concat(entries, ','), 'EX', nt)
    return { cur and ct > 0 and 'upgraded' or 'created', cur or '', ct > 0 and ct or 0, table.concat(names, ',') }
  LUA
  RESTORE_RETRY_LUA = <<~LUA.freeze
    local cur, t, pt = redis.call('GET', KEYS[1]), redis.call('TTL', KEYS[1]), tonumber(ARGV[4])
    if not cur or string.sub(cur, 1, #ARGV[1]) ~= ARGV[1] then return 0 end
    if ARGV[2] == 'upgraded' and pt > 0 then redis.call('SET', KEYS[1], ARGV[3], 'EX', t > 0 and math.min(t, pt) or pt)
    else redis.call('DEL', KEYS[1]) end; return 1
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
    @specialist_codes, @request_cap, @first_fill_cap, @near_only = options.values_at(:specialist_codes, :request_cap, :first_fill_cap, :near_only)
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
    @cap_missed_near = false
    deadline = effective_near_deadline
    Integrations::Medelement::RequestRetryPolicy.with_near_deadline(deadline) do
      due = due_days
      @counters[:skipped_count] = due.size
      first_error, stop_error, missed_near = refresh_selected(select_windows(due), deadline)
      raise first_error if first_error
      return @counters.tap { schedule_interrupted_retry!(stop_error) if missed_near || @cap_missed_near } if stop_error

      schedule_followup_retry! if @cap_missed_near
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
      d = today + offset
      [resource, d, existing[[resource.id, d]]] if due?(existing[[resource.id, d]], offset, changes[d.iso8601])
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
    return true if checked_at.nil? || checked_at <= now - [self.class.refresh_interval(offset) - REFRESH_LEEWAY, 1.minute].max

    changed_at.present? && Time.iso8601(changed_at) > checked_at
  rescue ArgumentError
    false
  end

  def retry_backoff?(stored)
    return false unless stored&.last_attempted_at
    if stored.status.in?(%w[confirmed empty_confirmed])
      return stored.source_checked_at && stored.last_attempted_at > stored.source_checked_at && stored.last_attempted_at > now - FAILURE_BACKOFF
    end
    return false unless stored.status == 'unverified'

    stored.last_attempted_at > now - [FAILURE_BACKOFF * (2**(stored.consecutive_empty_count - 1).clamp(0, 5)), MAX_FAILURE_BACKOFF].min
  end

  def due_windows(due)
    pri = due.each_with_index.to_h { |(res, date, _s), idx| [[res.id, date], idx] }
    due.group_by { |res, _d, _s| res.id }.values.flat_map { |days| windows_for_resource(days) }
       .sort_by { |days| days.map { |res, date, _s| pri.fetch([res.id, date]) }.min }
  end

  def select_windows(due)
    pool = @near_only ? due_windows(due).select { |w| near_window?(w) } : due_windows(due)
    selected = pick_windows(pool, effective_cap(@request_cap, 'MEDELEMENT_SCHEDULE_REQUEST_CAP', REQUEST_CAP),
                            effective_cap(@first_fill_cap, 'MEDELEMENT_SCHEDULE_FIRST_FILL_CAP', FIRST_FILL_CAP))
    @cap_missed_near = (pool - selected).any? { |w| near_window?(w) }
    selected
  end

  def pick_windows(pool, total_cap, fill_cap)
    fills = 0
    pool.each_with_object([]) do |w, sel|
      break sel if sel.size >= total_cap
      next if w.first.last.nil? && fills >= fill_cap

      fills += 1 if w.first.last.nil?
      sel << w
    end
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
      contiguous = w && day[2].nil? == w.last[2].nil? && day[1] == w.last[1] + 1 && day[1] <= w.first[1] + max_span
      contiguous ? w << day : windows << [day]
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
    token = SecureRandom.hex(8)
    claim = claim_retry_phases(key, ordered_retry_phases(phases), [delay, 1].max, token)
    enqueue_retry_job(key, delay, claim, token) unless claim.first == 'covered'
  rescue StandardError => e
    restore_retry_phases(key, claim, token) if claim && claim.first != 'covered'
    Rails.logger.warn("[MEDELEMENT::SCHEDULES_SYNC] Failed to enqueue delayed retry hook=#{hook.id} error=#{e.class}")
  end

  def ordered_retry_phases(phases) = Integrations::Medelement::SyncRun::PHASES.select { |p| p.in?(Array(phases).map(&:to_s)) }
  def mock_redis?(conn) = defined?(::MockRedis) && conn.redis.instance_of?(::MockRedis)

  def enqueue_retry_job(key, delay, claim, token)
    job = Integrations::Medelement::SyncJob.set(wait: delay.seconds).perform_later(hook.id, nil, claim.last.split(','))
    restore_retry_phases(key, claim, token) unless job&.successfully_enqueued?
  end

  def claim_retry_phases(key, ordered, ttl, token)
    $alfred.with do |conn| # rubocop:disable Style/GlobalVars
      next claim_retry_phases_mock(conn, key, ordered, ttl, token) if mock_redis?(conn)

      argv = [ordered.join(','), ttl, Integrations::Medelement::SyncRun::PHASES.join(','), token]
      conn.call_with_namespace(:eval, CLAIM_RETRY_LUA, keys: [key], argv: argv)
    end
  end

  def claim_retry_phases_mock(conn, key, ordered, ttl, token)
    cur, cur_ttl = mock_retry_state(conn, key)
    rem = parse_retry_rem(cur, cur_ttl)
    return ['covered'] if ordered.all? { |p| rem.key?(p) }

    ordered.each { |p| rem[p] = [rem[p].to_i, ttl].max }
    nt = [ttl, *rem.values].max
    names = ordered_retry_phases(rem.keys)
    conn.set(key, "#{token}|#{names.map { |p| "#{p}:#{nt - rem[p]}" }.join(',')}", ex: nt)
    [cur_ttl.positive? ? 'upgraded' : 'created', cur.to_s, cur_ttl, names.join(',')]
  end

  def mock_retry_state(conn, key) = (cur = conn.get(key)) ? [cur, [conn.ttl(key).to_i, 0].max] : [nil, 0]

  def parse_retry_rem(cur, ttl)
    cur.to_s.sub(/\A[^|]*\|/, '').split(',').each_with_object({}) do |item, rem|
      p, off = item.split(':', 2)
      rem[p] = ttl - off.to_i if p.present? && ttl > off.to_i
    end
  end

  def restore_retry_phases(key, claim, token)
    st, prev, pt = claim
    $alfred.with do |conn| # rubocop:disable Style/GlobalVars
      next restore_retry_phases_mock(conn, key, claim, token) if mock_redis?(conn)

      conn.call_with_namespace(:eval, RESTORE_RETRY_LUA, keys: [key], argv: ["#{token}|", st, prev.to_s, pt.to_i])
    end
  end

  def restore_retry_phases_mock(conn, key, claim, token)
    st, prev, pt = claim
    return unless conn.get(key)&.start_with?("#{token}|")
    return conn.del(key) unless st == 'upgraded' && pt.to_i.positive?

    conn.set(key, prev, ex: [conn.ttl(key).to_i, pt.to_i].select(&:positive?).min || pt.to_i)
  end

  def retry_delay_seconds(error)
    pause = [error.respond_to?(:retry_after_ms) ? error.retry_after_ms.to_f / 1000.0 : 0.0, active_pause_seconds].max
    base = error.respond_to?(:status) && error.status == 429 ? FAILURE_BACKOFF.to_i + 5 : nil
    base ||= error.is_a?(Integrations::Medelement::Client::RateLimitedError) ? 60 : INTERRUPTED_RETRY_DELAY.to_i
    [base, pause.positive? ? (pause + 5).ceil : 0].max.clamp(60, 1.hour.to_i + 5)
  end

  def active_pause_seconds
    return 0.0 unless configuration.respond_to?(:integrator_key)

    c = configuration
    opts = { integrator_key: c.integrator_key, account_login: c.company_login, interval_ms: c.throttle_ms,
             budget_per_minute: c.request_budget_per_minute, live_reserve_per_minute: c.live_reserve_per_minute }
    Integrations::Medelement::RequestRateLimiter.new(**opts).active_pause_ms.to_f / 1000.0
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

    s_min = minute_of_day(hours['start'], date)
    e_min = minute_of_day(hours['end'], date, allow_next_midnight: true)
    s_min && e_min && e_min > s_min
  end

  def normalized_windows(rows, date)
    (w = rows.filter_map { |row| normalized_window(row, date) }).include?(:invalid) ? nil : w.sort_by { |win| win[:start_minute] }
  end

  def timetable_rows(day)
    rows = day.is_a?(Hash) && day['timetable'].is_a?(Array) ? day['timetable'] : nil
    rows if rows&.all? { |row| row.is_a?(Hash) && !Integrations::Medelement::TimetableWorking.normalize(row['working']).nil? }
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
    retried ||= false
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

    current.source_checked_at >= now || stored&.source_checked_at.nil? || current.source_checked_at > stored.source_checked_at
  end

  def stale_write?(current, stored, windows)
    (current&.source_checked_at.present? && current.source_checked_at > now) || (windows.empty? && newer_confirmation?(current, stored))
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

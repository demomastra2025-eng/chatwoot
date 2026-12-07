class Scheduling::ScheduleDayAvailabilityService
  Result = Data.define(:slots, :state, :checked_at, :source, :last_bookable_date, :verification_scope) do
    def initialize(slots:, state:, checked_at:, source:, last_bookable_date:, verification_scope: nil) = super
  end

  # The sync refreshes days 0-1 hourly, days 2-13 every 12 hours and later days daily.
  FRESHNESS_MARGIN_MINUTES = [Integer(ENV.fetch('MEDELEMENT_SCHEDULE_FRESHNESS_MARGIN_MINUTES', 240), exception: false) || 240, 0].max
  LIVE_NEAR_REFRESH_TIMEOUT_SECONDS = 2.0
  LIVE_NEAR_REFRESH_COOLDOWN = 2.minutes
  NOT_PROVIDED = Scheduling::ResourceHoursPolicy::NOT_PROVIDED

  def self.fresh_day?(day, provider_zone:)
    checked_at = day.source_checked_at
    return false unless checked_at

    offset = (day.date - Time.current.in_time_zone(provider_zone).to_date).to_i
    checked_at > Time.current - Integrations::Medelement::SchedulesSyncService.refresh_interval(offset) - FRESHNESS_MARGIN_MINUTES.minutes
  end

  def initialize(resource:, from:, to:, **options)
    @resource = resource
    @from = from
    @to = to
    @service = options[:service]
    @duration_min = options[:duration_min]
    @cabinet_code = options[:cabinet_code].to_s.presence
    @allow_live = options.fetch(:allow_live, true)
    @preloaded_hook = options.fetch(:hook, NOT_PROVIDED)
    @preloaded_schedule_days = options[:schedule_days]
    @live_refresh_budget = options[:live_refresh_budget]
    @live_deadline = options[:live_deadline]
    @preloaded_availability = options.slice(:holidays, :workday_overrides, :time_offs, :appointments).compact
  end

  def perform
    policy = Scheduling::ResourceHoursPolicy.new(resource: @resource, hook: @preloaded_hook)
    return local_result unless policy.provider_hours?

    provider_result(policy)
  end

  private

  def provider_result(policy)
    range = policy.clipped_range(from: @from, to: @to)
    return result([], 'schedule_not_confirmed', nil) unless range
    return result([], 'provider_unavailable', nil) unless hook&.feature_allowed? && cabinets.present?

    resolve_provider_days(policy, range)
  end

  def resolve_provider_days(policy, range)
    days = schedule_days(range.first, range.last)
    return provider_days_result(range, days) unless @allow_live

    cached = policy.cached_range?(from: range.first, to: range.last)
    days = refresh_stale_near_days(days, range) if cached && !confirmed_days?(days)
    return provider_days_result(range, days) if cached || confirmed_days?(days)

    live_provider_result(range)
  end

  def confirmed_days?(days) = days.all? { |day| fresh?(day) && day.status.in?(%w[confirmed empty_confirmed]) }

  def provider_days_result(range, days)
    usable = days.select { |day| fresh?(day) && day.status == 'confirmed' }
    checked_at = days.select { |day| fresh?(day) && day.status.in?(%w[confirmed empty_confirmed]) }.filter_map(&:source_checked_at).min
    result(slots_for(usable, range), state_for(days), checked_at, verification_scope: 'working_hours_only')
  end

  def state_for(days)
    return 'schedule_not_confirmed' if days.any? { |day| !fresh?(day) || day.status.in?(%w[empty_unconfirmed unverified]) }
    return 'closed_day' if days.all? { |day| day.status == 'empty_confirmed' }

    'ok'
  end

  def refresh_stale_near_days(days, range)
    stale = stale_near_days(days)
    return days if stale.empty? || !can_live_refresh? || live_refresh_cooling_down?

    @live_refresh_budget[:remaining] -= 1 if @live_refresh_budget
    outcome = run_live_refresh(stale)
    outcome ? overlay_refreshed_days(range, outcome) : days
  end

  def overlay_refreshed_days(range, outcome)
    reloaded = schedule_days(range.first, range.last, reload: true)
    return reloaded unless outcome.is_a?(Hash) && outcome.any?

    reloaded.map { |day| outcome[day.date] || day }
  end

  def live_refresh_cooling_down? = Integrations::Medelement::SchedulesSyncService.live_refresh_cooling_down?(hook: hook, resource: @resource)

  def run_live_refresh(stale)
    deadline = @live_deadline || Integrations::Medelement::RequestDeadline.new(seconds: LIVE_NEAR_REFRESH_TIMEOUT_SECONDS)
    near_dates = stale_near_refresh_dates(stale)
    Integrations::Medelement::SchedulesSyncService.refresh_near_days(hook: hook, resource: @resource, dates: near_dates, deadline: deadline)
  end

  def stale_near_refresh_dates(stale)
    today = Time.current.in_time_zone(provider_zone).to_date
    extra_dates = [today, today + 1] - stale.map(&:date)
    return stale.map(&:date) if extra_dates.empty?

    extra_rows = Integrations::Medelement::ScheduleDay.where(
      account_id: @resource.account_id, hook_id: hook.id, resource_id: @resource.id,
      specialist_code: @resource.custom_attributes.to_h['medelement_specialist_code'].to_s,
      date: extra_dates
    ).to_a
    (stale.map(&:date) | stale_near_days(extra_rows).map(&:date)).sort
  end

  def stale_near_days(days)
    today = Time.current.in_time_zone(provider_zone).to_date
    days.select do |day|
      (day.date - today).to_i.between?(0, 1) && !fresh?(day) && day.status.in?(%w[confirmed empty_confirmed]) &&
        (day.last_attempted_at.nil? || day.last_attempted_at <= LIVE_NEAR_REFRESH_COOLDOWN.ago)
    end
  end

  def can_live_refresh?
    (@live_refresh_budget.nil? || @live_refresh_budget[:remaining].to_i.positive?) &&
      (@live_deadline.nil? || @live_deadline.remaining.positive?)
  end

  def slots_for(days, range)
    windows = days.flat_map { |day| windows_for_day(day) }
    slots = cabinets.flat_map { |code| slots_for_cabinet(code, windows, range) }
    slots.sort_by! { |slot| [slot[:starts_at], slot[:cabinet_code]] }
    slots.uniq! { |slot| [slot[:starts_at], slot[:ends_at]] } unless @cabinet_code
    slots
  end

  def live_provider_result(range)
    deadline = @live_deadline || Scheduling::AvailableSlotSearchService.build_live_refresh_deadline
    return result([], 'provider_unavailable', Time.current) unless deadline.remaining.positive?

    windows, availability = fetch_live_availability(range, deadline)
    return result([], live_unavailable_state(availability.reason), availability.checked_at) unless availability.status == 'fresh'

    slots = availability.slots.map { |slot| slot.merge(cabinet_code: slot[:medelement_cabinet_code]) }
    slots.uniq! { |slot| [slot[:starts_at], slot[:ends_at]] } unless @cabinet_code
    result(slots, windows.blank? ? 'closed_day' : 'ok', availability.checked_at, verification_scope: 'working_hours_and_receptions')
  end

  def fetch_live_availability(range, deadline)
    windows = nil
    availability = Integrations::Medelement::ResourceAvailabilityService.new(
      resource: @resource, from: range.first, to: range.last, slots: [], cabinet_code: @cabinet_code, deadline: deadline,
      candidate_slots: lambda do |provider_windows|
        windows = provider_windows
        cabinets.flat_map { |code| slots_for_cabinet(code, provider_windows, range) }
      end
    ).perform
    [windows, availability]
  end

  def live_unavailable_state(reason)
    { 'provider_response_invalid' => 'schedule_not_confirmed', 'internal_failure' => 'internal_failure' }.fetch(reason, 'provider_unavailable')
  end

  def windows_for_day(day)
    Array(day.windows).filter_map do |window|
      start_minute = Integer(window['start_minute'], exception: false)
      end_minute = Integer(window['end_minute'], exception: false)
      next unless start_minute && end_minute && end_minute > start_minute

      date = day.date
      midnight = provider_zone.local(date.year, date.month, date.day)
      [midnight + start_minute.minutes, midnight + end_minute.minutes, window['cabinet_code'].to_s.presence]
    end
  end

  def slots_for_cabinet(code, windows, range)
    matching = windows.filter_map do |start_at, end_at, window_cabinet|
      [start_at, end_at] if window_cabinet.blank? || window_cabinet == code
    end
    return [] if matching.empty?

    Scheduling::ResourceAvailabilityQueryService.new(
      resource: @resource, from: range.first, to: range.last, service: @service,
      duration_min: @duration_min, provider_working_windows: matching,
      replace_work_rules: true, uncapped: true, **@preloaded_availability
    ).perform.fetch(:slots).map { |slot| slot.merge(cabinet_code: code) }
  end

  def local_result
    slots = Scheduling::ResourceAvailabilityQueryService.new(
      resource: @resource, from: @from, to: @to, service: @service,
      duration_min: @duration_min, uncapped: true, **@preloaded_availability
    ).perform.fetch(:slots)
    Result.new(slots: slots, state: 'ok', checked_at: Time.current,
               source: 'local_rules', last_bookable_date: nil, verification_scope: 'local_rules')
  end

  def result(slots, state, checked_at, verification_scope: nil)
    Result.new(slots: slots, state: state, checked_at: checked_at,
               source: 'provider_schedule', last_bookable_date: nil, verification_scope: verification_scope)
  end

  def hook
    return @hook if defined?(@hook)

    @hook = if @preloaded_hook.equal?(NOT_PROVIDED)
              @resource.account.hooks.enabled.find_by(app_id: 'medelement')
            elsif @preloaded_hook&.enabled?
              @preloaded_hook
            end
  end

  def provider_zone = @provider_zone ||= ActiveSupport::TimeZone[Integrations::Medelement::Configuration.new(hook: hook).time_zone] || Time.zone

  def cabinets
    @cabinets ||= begin
      codes = Array(@resource.custom_attributes.to_h['medelement_cabinets']).filter_map do |payload|
        Integrations::Medelement::CabinetAttributes.code(payload).to_s.presence
      end.uniq.sort
      @cabinet_code ? codes.select { |code| code == @cabinet_code } : codes
    end
  end

  def schedule_days(from, to, reload: false)
    first_date = from.in_time_zone(provider_zone).to_date
    last_date = (to - 1.second).in_time_zone(provider_zone).to_date
    stored = (!reload && @preloaded_schedule_days) || Integrations::Medelement::ScheduleDay.where(
      account_id: @resource.account_id, hook_id: hook.id, resource_id: @resource.id,
      specialist_code: @resource.custom_attributes.to_h['medelement_specialist_code'].to_s,
      date: first_date..last_date
    ).index_by(&:date)
    (first_date..last_date).map { |date| stored[date] || missing_day(date) }
  end

  def missing_day(date) = Integrations::Medelement::ScheduleDay.new(date: date, status: 'unverified')

  def fresh?(day) = self.class.fresh_day?(day, provider_zone: provider_zone)
end

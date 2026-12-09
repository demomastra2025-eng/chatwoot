class Scheduling::ScheduleDayAvailabilityService
  Result = Data.define(:slots, :state, :checked_at, :source, :last_bookable_date)

  # The sync refreshes days 0-1 every 4 hours, days 2-14 every 12 hours and later days every 48 hours.
  FRESHNESS_MARGIN_MINUTES = [Integer(ENV.fetch('MEDELEMENT_SCHEDULE_FRESHNESS_MARGIN_MINUTES', 2880), exception: false) || 2880, 0].max

  NOT_PROVIDED = Scheduling::ResourceHoursPolicy::NOT_PROVIDED

  def initialize(resource:, from:, to:, **options)
    @resource = resource
    @from = from
    @to = to
    @requested_to = options[:requested_to] || to
    @service = options[:service]
    @duration_min = options[:duration_min]
    @cabinet_code = options[:cabinet_code].to_s.presence
    @allow_live = options.fetch(:allow_live, true)
    @preloaded_hook = options.fetch(:hook, NOT_PROVIDED)
    @preloaded_schedule_days = options[:schedule_days]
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
    return result([], 'provider_unavailable', nil) unless provider_available?

    days = schedule_days(range.first, range.last)
    req_days = requested_days(days, range)
    return provider_days_result(range, days, req_days) if !@allow_live || cache_usable?(policy, range, req_days)

    live_provider_result(range)
  end

  def provider_available?
    hook&.feature_allowed? && cabinets.present?
  end

  def cache_usable?(policy, range, requested_days)
    policy.cached_range?(from: range.first, to: range.last) ||
      requested_days.all? { |day| fresh?(day) && day.status.in?(%w[confirmed empty_confirmed]) }
  end

  def provider_days_result(range, days, req_days = days)
    usable = days.select { |day| fresh?(day) && day.status == 'confirmed' }
    checked_at = req_days.select { |day| fresh?(day) && day.status.in?(%w[confirmed empty_confirmed]) }
                         .filter_map(&:source_checked_at).min
    result(slots_for(usable, range), state_for(req_days), checked_at)
  end

  def requested_days(days, range)
    return [] if days.empty?

    last_date = [exclusive_end_date([@requested_to, range.last].min, range.first), days.first.date].max
    days.select { |day| day.date <= last_date }
  end

  def state_for(days)
    return 'schedule_not_confirmed' if days.any? { |day| !fresh?(day) || day.status.in?(%w[empty_unconfirmed unverified]) }
    return 'closed_day' if days.all? { |day| day.status == 'empty_confirmed' }

    'ok'
  end

  def slots_for(days, range)
    windows = days.flat_map { |day| windows_for_day(day) }
    slots = cabinets.flat_map { |code| slots_for_cabinet(code, windows, range) }
    slots.sort_by! { |slot| [slot[:starts_at], slot[:cabinet_code]] }
    slots.uniq! { |slot| [slot[:starts_at], slot[:ends_at]] } unless @cabinet_code
    slots
  end

  def live_provider_result(range)
    windows = nil
    availability = Integrations::Medelement::ResourceAvailabilityService.new(
      resource: @resource, from: range.first, to: range.last, slots: [], cabinet_code: @cabinet_code,
      candidate_slots: lambda do |provider_windows|
        windows = provider_windows
        cabinets.flat_map { |code| slots_for_cabinet(code, provider_windows, range) }
      end
    ).perform
    return unavailable_live_result(availability) unless availability.status == 'fresh'

    slots = availability.slots.map do |slot|
      slot.merge(cabinet_code: slot[:medelement_cabinet_code])
    end
    slots.uniq! { |slot| [slot[:starts_at], slot[:ends_at]] } unless @cabinet_code
    result(slots, windows.blank? ? 'closed_day' : 'ok', availability.checked_at)
  end

  def unavailable_live_result(availability)
    state = case availability.reason
            when 'provider_response_invalid' then 'schedule_not_confirmed'
            when 'internal_failure' then 'internal_failure'
            else 'provider_unavailable'
            end
    result([], state, availability.checked_at)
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
               source: 'local_rules', last_bookable_date: nil)
  end

  def result(slots, state, checked_at)
    Result.new(slots: slots, state: state, checked_at: checked_at,
               source: 'provider_schedule', last_bookable_date: nil)
  end

  def hook
    return @hook if defined?(@hook)

    @hook = if @preloaded_hook.equal?(NOT_PROVIDED)
              @resource.account.hooks.enabled.find_by(app_id: 'medelement')
            elsif @preloaded_hook&.enabled?
              @preloaded_hook
            end
  end

  def provider_zone
    @provider_zone ||= ActiveSupport::TimeZone[Integrations::Medelement::Configuration.new(hook: hook).time_zone] || Time.zone
  end

  def cabinets
    @cabinets ||= begin
      codes = Array(@resource.custom_attributes.to_h['medelement_cabinets']).filter_map do |payload|
        Integrations::Medelement::CabinetAttributes.code(payload).to_s.presence
      end.uniq.sort
      @cabinet_code ? codes.select { |code| code == @cabinet_code } : codes
    end
  end

  def schedule_days(from, to)
    return [] if to <= from

    first_date = from.in_time_zone(provider_zone).to_date
    last_date = exclusive_end_date(to, from)
    stored = @preloaded_schedule_days || Integrations::Medelement::ScheduleDay.where(
      account_id: @resource.account_id, hook_id: hook.id, resource_id: @resource.id,
      specialist_code: @resource.custom_attributes.to_h['medelement_specialist_code'].to_s,
      date: first_date..last_date
    ).index_by(&:date)
    (first_date..last_date).map { |date| stored[date] || missing_day(date) }
  end

  def exclusive_end_date(time, min_time = nil)
    instant = time.in_time_zone(provider_zone) - Rational(1, 1_000_000)
    (min_time ? [instant, min_time.in_time_zone(provider_zone)].max : instant).to_date
  end

  def missing_day(date)
    Integrations::Medelement::ScheduleDay.new(date: date, status: 'unverified')
  end

  def fresh?(day)
    checked_at = day.source_checked_at
    return false unless checked_at

    offset = (day.date - Time.current.in_time_zone(provider_zone).to_date).to_i
    interval = Integrations::Medelement::SchedulesSyncService.refresh_interval(offset)
    checked_at > Time.current - interval - FRESHNESS_MARGIN_MINUTES.minutes
  end
end

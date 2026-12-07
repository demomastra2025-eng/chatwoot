class Integrations::Medelement::ResourceAvailabilityService
  PAGE_SIZE = 50
  MAX_PAGES = 20
  PROVIDER_TIME_FORMAT = '%d.%m.%Y %H:%M:%S'.freeze

  Result = Data.define(:status, :checked_at, :slots, :reason, :occupied_intervals) do
    def initialize(status:, checked_at:, slots:, reason:, occupied_intervals: [])
      super
    end
  end

  def initialize(resource:, from:, to:, slots:, **options)
    @resource = resource
    @from = from
    @to = to
    @slots = slots
    @candidate_slots = options[:candidate_slots]
    @configuration = configuration
    @client = options[:client]
    @cabinet_code = options[:cabinet_code].to_s.presence
    @exclude_reception_code = options[:exclude_reception_code].to_s.presence
    @deadline = options[:deadline]
  end

  def perform
    checked_at = Time.current
    return unavailable(checked_at, 'provider_configuration_missing') if @configuration.blank?
    return unavailable(checked_at, 'provider_cabinet_missing') if cabinets.blank?

    provider_windows = provider_working_windows
    receptions = cabinets.to_h { |cabinet| [cabinet.fetch(:code), provider_receptions(cabinet.fetch(:code))] }

    slots = @candidate_slots ? @candidate_slots.call(provider_windows) : @slots
    fresh_result(provider_windows, receptions, checked_at, slots)
  rescue StandardError => e
    log_unavailable(e)
    unavailable(checked_at || Time.current, unavailable_reason(e))
  end

  private

  def fresh_result(provider_windows, receptions, checked_at, slots)
    Result.new(
      status: 'fresh',
      checked_at: checked_at,
      slots: provider_slots(provider_windows, receptions, checked_at, slots),
      reason: nil,
      occupied_intervals: @cabinet_code || cabinets.one? ? receptions.fetch(@cabinet_code || cabinets.first.fetch(:code), []) : []
    )
  end

  def configuration
    hook = resource.account.hooks.enabled.find_by(app_id: 'medelement')
    return if hook.blank? || !hook.feature_allowed?

    Integrations::Medelement::Configuration.new(hook: hook)
  end

  def specialist_code
    resource.custom_attributes.to_h['medelement_specialist_code'].to_s.presence
  end

  def cabinets
    @cabinets ||= begin
      values = Array(resource.custom_attributes.to_h['medelement_cabinets']).filter_map do |payload|
        attributes = payload.to_h.with_indifferent_access
        code = Integrations::Medelement::CabinetAttributes.code(payload)
        next if code.blank?

        { code: code, name: attributes['cabinetName'].to_s.presence }
      end
      values = restrict_cabinets(values)
      values.uniq { |cabinet| cabinet.fetch(:code) }.sort_by { |cabinet| cabinet.fetch(:code) }
    end
  end

  def restrict_cabinets(values)
    return values if @cabinet_code.blank?

    values.select { |cabinet| cabinet.fetch(:code) == @cabinet_code }
  end

  def provider_working_windows
    starts_on = @from.in_time_zone(provider_time_zone).to_date
    ends_on = (@to - 1.second).in_time_zone(provider_time_zone).to_date
    method = if (ends_on - starts_on).to_i >= Integrations::Medelement::Client::MAX_TIMETABLE_DAYS
               :timetable_range
             else
               :timetable
             end
    payload = with_deadline { client.public_send(method, specialist_code: specialist_code, starts_on: starts_on, ends_on: ends_on) }

    Integrations::Medelement::ScheduleWindowReader.new(
      payload: payload, starts_on: starts_on, ends_on: ends_on, time_zone: provider_time_zone
    ).perform
  end

  def provider_receptions(cabinet_code)
    rows = []
    range = Integrations::Medelement::ReceptionCalendarRange.for(@from, @to, time_zone: provider_time_zone.name)

    MAX_PAGES.times do |page|
      batch = Array(
        with_deadline do
          client.get_receptions(
            company_cabinet_code: cabinet_code,
            specialist_code: specialist_code,
            begin_datetime: provider_time(range.begin),
            end_datetime: provider_time(range.end),
            skip: page * PAGE_SIZE
          )
        end
      )
      rows.concat(batch)
      return occupied_intervals(rows) if batch.length < PAGE_SIZE
    end

    raise Integrations::Medelement::Client::ApiError, 'Medelement reception pagination limit reached'
  end

  def occupied_intervals(rows)
    rows.filter_map do |row|
      attributes = row.to_h.with_indifferent_access
      removed = Integer(attributes['REMOVED'], exception: false)
      raise ArgumentError, 'Invalid Medelement reception state' unless removed.in?([0, 1])
      next if removed == 1
      next if attributes['RECEPTION_CODE'].to_s == @exclude_reception_code

      interval(attributes['STARTTIME'], attributes['ENDTIME'])
    end
  end

  def provider_slots(provider_windows, receptions, checked_at, slots)
    slots.filter_map do |slot|
      starts_at = parse_time(slot.fetch(:starts_at))
      ends_at = parse_time(slot.fetch(:ends_at))
      cabinet = cabinets.find do |candidate|
        code = candidate.fetch(:code)
        windows = provider_windows.filter_map do |window_start, window_end, window_cabinet|
          [window_start, window_end] if window_cabinet.blank? || window_cabinet == code
        end
        fully_covered?(starts_at, ends_at, windows) &&
          receptions.fetch(code).none? { |occupied| overlaps?(starts_at, ends_at, occupied) }
      end
      next if cabinet.blank?

      slot.merge(
        availability_source: 'medelement',
        provider_checked_at: checked_at.iso8601(6),
        medelement_cabinet_code: cabinet.fetch(:code),
        medelement_cabinet_name: cabinet[:name]
      ).compact
    end
  end

  def fully_covered?(starts_at, ends_at, windows)
    cursor = starts_at
    windows.each do |window_start, window_end|
      next if window_end <= cursor
      break if window_start > cursor

      cursor = [cursor, window_end].max
      return true if cursor >= ends_at
    end
    false
  end

  def overlaps?(starts_at, ends_at, interval)
    starts_at < interval.last && ends_at > interval.first
  end

  def interval(start_value, end_value)
    starts_at = parse_time(start_value)
    ends_at = parse_time(end_value)
    raise ArgumentError, 'Invalid Medelement time interval' if starts_at.blank? || ends_at.blank? || ends_at <= starts_at

    [starts_at, ends_at]
  end

  def parse_time(value)
    return value.in_time_zone(provider_time_zone) if value.respond_to?(:in_time_zone)

    provider_time_zone.parse(value.to_s)
  end

  def provider_time(value)
    value.in_time_zone(provider_time_zone).strftime(PROVIDER_TIME_FORMAT)
  end

  def provider_time_zone
    @provider_time_zone ||= ActiveSupport::TimeZone[@configuration.time_zone] || Time.zone
  end

  def client
    @client ||= begin
      client_options = { configuration: @configuration, lane: :live }
      if @deadline
        client_options[:retry_profile] = :lookup
        client_options[:deadline] = @deadline
      end
      Integrations::Medelement::Client.new(**client_options)
    end
  end

  def with_deadline
    return yield unless @deadline

    @deadline.check!
    Timeout.timeout(@deadline.remaining) { |_sec| yield }
  end

  def unavailable(checked_at, reason)
    Result.new(status: 'unavailable', checked_at: checked_at, slots: [], reason: reason, occupied_intervals: [])
  end

  def unavailable_reason(error)
    return 'provider_response_invalid' if error.is_a?(Integrations::Medelement::Client::InvalidTimetableError)
    return 'provider_unavailable' if error.is_a?(Integrations::Medelement::Client::ApiError) || error.is_a?(Timeout::Error)
    return 'provider_response_invalid' if error.is_a?(ArgumentError) || error.is_a?(KeyError) || error.is_a?(TypeError)

    'internal_failure'
  end

  def log_unavailable(error)
    Rails.logger.warn(
      "[MEDELEMENT::AVAILABILITY] account=#{resource.account_id} resource=#{resource.id} " \
      "error=#{error.class.name}"
    )
  end

  attr_reader :resource
end

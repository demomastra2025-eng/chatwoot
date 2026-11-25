class Scheduling::ResourceAvailabilityQueryService
  MAX_LIMIT = 50
  MAX_RANGE_DAYS = Scheduling::RangeValidator::MAX_RANGE_DAYS

  # The length of one visit: the requested minutes, else the service's (for a MedElement service the median length of the
  # specialist's visits with it), else the resource's own slot. See Scheduling::VisitDuration.
  def self.duration_for(resource:, service:, duration_min:, stats: nil)
    Scheduling::VisitDuration.minutes(resource: resource, service: service, requested: duration_min, stats: stats)
  end

  def initialize(resource:, from:, to:, **options)
    @resource = resource
    @account = resource.account
    @from = from
    @to = to
    @service = options[:service]
    @duration_min = self.class.duration_for(resource: @resource, service: @service, duration_min: options[:duration_min])
    @limit = normalize_limit(options[:limit])
    @provider_working_windows = options[:provider_working_windows]
    @replace_work_rules = options.fetch(:replace_work_rules, false)
    @uncapped = options.fetch(:uncapped, false)
    @availability_service = options[:availability_service]
  end

  def perform
    validate_range!

    slots = available_slots

    {
      resource: Scheduling::PayloadBuilder.public_resource(@resource),
      service: @service.present? ? Scheduling::VisitDuration.service_payload(@service, duration_min: @duration_min) : nil,
      timezone: time_zone.tzinfo.name,
      range: {
        from: @from.iso8601,
        to: @to.iso8601
      },
      duration_min: @duration_min,
      slots: slots,
      total_slots: slots.length
    }.compact
  end

  private

  def available_slots
    @available_slots ||= begin
      slots = availability_service.slots(duration_min: @duration_min)
      slots = slots.first(@limit) unless @uncapped
      slots.map do |slot|
        {
          resource_id: slot[:resource_id],
          starts_at: Time.zone.parse(slot[:starts_at]).in_time_zone(time_zone).iso8601,
          ends_at: Time.zone.parse(slot[:ends_at]).in_time_zone(time_zone).iso8601,
          duration_min: @duration_min,
          status: slot[:status]
        }
      end
    end
  end

  def availability_service
    @availability_service ||= Scheduling::AvailabilityService.new(
      resource: @resource,
      from: @from,
      to: @to,
      holidays: @account.scheduling_holidays.ordered.to_a,
      workday_overrides: @resource.workday_overrides.where(date: local_date_window).ordered.to_a,
      time_offs: @account.scheduling_time_offs.where(resource_id: [nil, @resource.id]).where('starts_at < ? AND ends_at > ?', @to,
                                                                                             @from).ordered.to_a,
      appointments: @account.scheduling_appointments.where(resource_id: @resource.id).where('starts_at < ? AND ends_at > ?', @to, @from).ordered.to_a,
      provider_working_windows: @provider_working_windows,
      replace_work_rules: @replace_work_rules
    )
  end

  def validate_range!
    Scheduling::RangeValidator.validate!(from: @from, to: @to, max_days: MAX_RANGE_DAYS)
  end

  def normalize_limit(value)
    numeric = value.to_i
    return MAX_LIMIT if numeric <= 0

    [numeric, MAX_LIMIT].min
  end

  def local_date_window
    (@from.to_date - 1)..(@to.to_date + 1)
  end

  def time_zone
    @time_zone ||= ActiveSupport::TimeZone[@resource.timezone] || Time.zone
  end
end

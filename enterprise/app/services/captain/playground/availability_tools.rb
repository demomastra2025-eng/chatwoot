module Captain::Playground::AvailabilityTools
  private

  def parse_time(value, field_name: 'datetime', end_of_day: false)
    parsed = Time.use_zone(scheduling_time_zone) { Scheduling::InputValidation.datetime(value, field_name: field_name) }
    end_of_day && Scheduling::InputValidation.parse_date(value) ? parsed.end_of_day : parsed
  end

  def parse_from_time = parse_time(@args.fetch('from'), field_name: 'from')
  def parse_to_time = parse_time(@args.fetch('to'), field_name: 'to', end_of_day: true)

  def scheduling_time_zone
    Captain::PromptClock.zone_for(@session.try(:routing_inbox)&.timezone, @session.account&.reporting_timezone, @data['timezone'])
  end

  def duration_for(resource, service_id, duration_min)
    service = service!(service_id, resource: resource) if service_id.present?
    duration = Integer(duration_min || service&.fetch('duration_min', nil) || 30)
    unless duration.between?(Scheduling::Constants::MIN_DURATION_MINUTES, Scheduling::Constants::MAX_DURATION_MINUTES)
      raise ArgumentError, 'Duration is outside the supported scheduling range'
    end

    duration
  end

  def slot_available?(resource, starts_at, ends_at, exclude_id: nil, service_id: nil)
    real_catalog = Captain::Playground::SimulationCatalog.new(@session).available?(
      local_resource_id: resource['id'], local_service_id: service_id,
      starts_at: starts_at, ends_at: ends_at, exclude_id: exclude_id
    )
    return real_catalog unless real_catalog.nil?

    availability_service(resource, from: starts_at, to: ends_at, exclude_id: exclude_id).available?(starts_at: starts_at, ends_at: ends_at)
  end

  def availability_service(resource, from:, to:, exclude_id: nil)
    Captain::Playground::AvailabilitySnapshot.build(resource: resource, appointments: @data['appointments'], from: from, to: to,
                                                    ignore_appointment_id: exclude_id)
  end

  def available_slots
    raw_from = parse_from_time
    to = parse_to_time
    now = Time.current.to_time.localtime(raw_from.utc_offset)
    if to <= now
      return {
        total_slots: 0, slots: [], range: { from: raw_from.iso8601, to: to.iso8601 },
        requested_range_status: 'range_passed', simulated: true
      }
    end

    from = [raw_from, now].max
    payload = Scheduling::AvailableSlotSearchService.new(
      account: @session.account, from: from, to: to, snapshots: scheduling_snapshots,
      **@args.slice('resource_ids', 'service_id', 'duration_min', 'limit').symbolize_keys
    ).perform
    filtered = Array(payload[:slots]).select { |slot| Time.iso8601(slot[:starts_at].to_s) >= now }
    payload.merge(total_slots: filtered.size, slots: filtered, simulated: true)
  end

  def resource_schedule
    from = parse_from_time
    to = parse_to_time
    scheduling_snapshots.schedule(resource_id: @args.fetch('resource_id'), from: from, to: to,
                                  **@args.slice('include_breaks', 'include_holidays', 'include_time_offs').symbolize_keys).merge(simulated: true)
  end

  def resource_availability
    resource = scheduling_snapshots.resources.find { |item| item.id == @args.fetch('resource_id') }
    raise ArgumentError, 'Record is not available' unless resource

    service = scheduling_snapshots.service(@args['service_id'])
    if service && !scheduling_snapshots.linked_resource_ids(service.id).include?(resource.id)
      raise ArgumentError, 'No recorded service-price link for this resource; provider eligibility is unverified'
    end

    raw_from = parse_from_time
    to = parse_to_time
    now = Time.current.to_time.localtime(raw_from.utc_offset)
    if to <= now
      return {
        resource: Scheduling::PayloadBuilder.resource(resource), timezone: resource.timezone,
        total_slots: 0, slots: [], requested_range_status: 'range_passed', simulated: true
      }
    end

    payload = scheduling_snapshots.availability(
      resource: resource, from: [raw_from, now].max, to: to, service: service,
      **@args.slice('duration_min', 'limit').symbolize_keys
    )
    filtered = Array(payload[:slots]).select { |slot| Time.iso8601(slot[:starts_at].to_s) >= now }
    payload.merge(
      total_slots: filtered.size, slots: filtered,
      simulated: true, availability_source: 'local_rules', provider_checked: false, provider_required: false,
      service_link_status: service ? 'local_configured' : 'not_requested'
    )
  end

  def scheduling_snapshots
    @scheduling_snapshots ||= Captain::Playground::SchedulingSnapshots.new(@data)
  end
end

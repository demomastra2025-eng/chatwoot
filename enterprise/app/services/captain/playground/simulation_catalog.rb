# A session-owned projection of real catalogue IDs into the synthetic namespace.
# Only catalogue fields and offered slot coordinates are retained, never patients
# or provider credentials. A projection cannot be used by RealToolExecutor.
class Captain::Playground::SimulationCatalog
  def self.refresh_bound_resources!(session)
    return unless session.read_enabled?

    bindings = session.data.dig('catalog_bindings', 'resources').to_h
    apply_live_resource_names!(session, bindings) if bindings.present?
  end

  def self.apply_live_resource_names!(session, bindings)
    live_by_id = session.account.scheduling_resources.where(id: bindings.keys.map(&:to_i)).index_by(&:id)
    resources = Array(session.scenario.data['resources'])
    bindings.each do |real_id, local_id|
      live = live_by_id[real_id.to_i]
      snapshot = resources.find { |item| item['id'] == local_id } if live
      snapshot['name'] = live.public_display_name if snapshot
    end
  end
  private_class_method :apply_live_resource_names!

  def initialize(session)
    @session = session
    @scenario = session.scenario
    @bindings = session.data['catalog_bindings'] ||= { 'resources' => {}, 'services' => {} }
    @offers = Captain::Playground::SchedulingOffers.new(session)
  end

  def arguments(arguments, tool_id:)
    result = arguments.to_h.deep_stringify_keys
    return result unless @session.read_enabled?

    authorize_operator!(tool_id)
    import_arguments!(result)
    decoded = @session.namespace.decode(result)
    bind_appointment!(result, decoded, tool_id: tool_id)
    infer_duration!(result, decoded, tool_id: tool_id)
    result
  end

  def available?(local_resource_id:, local_service_id:, starts_at:, ends_at:, exclude_id: nil)
    real_id = real_id_for('resources', local_resource_id)
    return nil unless real_id

    raise ArgumentError, 'Reading real data is disabled' unless @session.read_enabled?

    resource = @session.account.scheduling_resources.available_for_scheduling.find(real_id)
    service = resolve_service(resource, local_service_id)
    return false if synthetic_conflict?(local_resource_id, starts_at, ends_at, exclude_id)

    options = provider_options(resource, service, starts_at, ends_at)
    return false if options.nil?

    current_slot_available?(resource, service, starts_at, ends_at, **options)
  end

  private

  def import_arguments!(result)
    { 'resource_id' => 'resources', 'service_id' => 'services' }.each do |key, collection|
      result[key] = encode_imported_id(collection, result[key]) if result.key?(key)
    end
    return unless result.key?('service_ids')

    ids = Captain::Playground::CustomFieldTools.normalize_service_ids(result['service_ids'])
    result['service_ids'] = ids.map { |val| encode_imported_id('services', val) }.uniq
    result['service_id'] = result['service_ids'].first
  end

  def encode_imported_id(collection, val)
    stripped = val.to_s.strip
    stripped.match?(/\A[1-9]\d*\z/) ? @session.namespace.encode({ id: import(collection, stripped.to_i) })[:id] : val
  end

  def bind_appointment!(result, decoded, tool_id:)
    resource_id, service_ids = appointment_references(decoded)
    real_resource = real_id_for('resources', resource_id)
    if real_resource
      resource = bind_real_resource_services!(real_resource, service_ids)
      validate_simulated_medelement_cabinet!(resource, result, decoded, tool_id: tool_id)
    elsif service_ids.any? { |sid| real_id_for('services', sid) }
      raise ArgumentError, 'Real and synthetic catalogue references cannot be mixed'
    end
  end

  def bind_real_resource_services!(real_resource, service_ids)
    import('resources', real_resource)
    resource = @session.account.scheduling_resources.available_for_scheduling.find(real_resource)
    service_ids.each do |sid|
      real_sid = real_id_for('services', sid)
      import('services', real_sid) if real_sid
      resolve_service(resource, sid)
    end
    resource
  end

  def validate_simulated_medelement_cabinet!(resource, result, decoded, tool_id:)
    attrs = resource.custom_attributes.to_h
    incoming = parse_simulated_custom_attributes(decoded['custom_attributes'])
    return unless medelement_cabinet_check_required?(attrs, decoded, incoming, tool_id)

    valid_codes = Array(attrs['medelement_cabinets']).filter_map { |c| Integrations::Medelement::CabinetAttributes.code(c).to_s.presence }.uniq
    cabinet_code = effective_simulated_cabinet_code!(result, incoming, decoded, valid_codes, tool_id: tool_id)
    raise ArgumentError, 'Medelement cabinet must be selected' if cabinet_code.blank?
    raise ArgumentError, 'Medelement cabinet must belong to the selected specialist' unless cabinet_code.in?(valid_codes)
  end

  def medelement_cabinet_check_required?(attrs, decoded, incoming, tool_id)
    attrs['medelement_specialist_code'].present? &&
      [tool_id == 'create_appointment', decoded.key?('resource_id'), incoming.key?('medelement_cabinet_code')].any?
  end

  def effective_simulated_cabinet_code!(result, incoming, decoded, valid_codes, tool_id:)
    code = if incoming.key?('medelement_cabinet_code')
             incoming['medelement_cabinet_code'].to_s.strip.presence
           else
             @scenario.data['appointments'].find { |item| item['id'] == decoded['appointment_id'] }
                      .to_h.dig('custom_attributes', 'medelement_cabinet_code').to_s.strip.presence
           end
    return code unless code.blank? && tool_id == 'create_appointment' && valid_codes.one?

    result['custom_attributes'] = incoming.merge('medelement_cabinet_code' => valid_codes.first)
    valid_codes.first
  end

  def parse_simulated_custom_attributes(raw_custom_attributes)
    return {} if raw_custom_attributes.nil?

    attrs = raw_custom_attributes.is_a?(String) ? JSON.parse(raw_custom_attributes) : raw_custom_attributes
    raise ArgumentError, 'Custom attributes must be an object' unless attrs.is_a?(Hash)

    attrs.deep_stringify_keys
  rescue JSON::ParserError
    raise ArgumentError, 'Custom attributes must be valid JSON'
  end

  def current_slot_available?(resource, service, starts_at, ends_at, **)
    payload = Scheduling::ResourceAvailabilityQueryService.new(
      resource: resource, service: service, from: starts_at, to: ends_at,
      duration_min: ((ends_at - starts_at) / 60).to_i, **
    ).perform
    payload[:slots].any? { |slot| Time.iso8601(slot[:starts_at]) == starts_at && Time.iso8601(slot[:ends_at]) == ends_at }
  end

  def provider_options(resource, service, starts_at, ends_at)
    return {} unless Scheduling::AvailableSlotSearchService.provider_related?(resource)
    return unless Scheduling::ResourceHoursPolicy.new(resource: resource).provider_hours?
    return unless @offers.available?(resource_id: resource.id, service_id: service&.id, starts_at: starts_at, ends_at: ends_at)

    { provider_working_windows: [[starts_at, ends_at]], replace_work_rules: true }
  end

  def infer_duration!(arguments, decoded, tool_id:)
    appointment = @scenario.data['appointments'].find { |item| item['id'] == decoded['appointment_id'] }.to_h
    starts_at = arguments['starts_at'].presence || appointment['starts_at']
    return unless duration_inference_needed?(arguments, decoded, appointment, tool_id, starts_at)

    resource_id, service_ids = appointment_references(decoded)
    real_id = real_id_for('resources', resource_id)
    return unless real_id

    resource = @session.account.scheduling_resources.available_for_scheduling.find(real_id)
    services = service_ids.filter_map { |sid| real_service(sid) }.uniq(&:id)
    arguments['duration_min'] = inferred_real_duration(resource, services, starts_at)
  end

  def inferred_real_duration(resource, services, raw_starts_at)
    return services.sum { |svc| Scheduling::VisitDuration.minutes(resource: resource, service: svc).to_i } if services.many?

    parser = Captain::Tools::Agent::AppointmentTimeInput
    zone = parser.timezone(resource_timezone: resource.timezone, account_timezone: @session.account.reporting_timezone)
    starts_at = parser.parse(raw_starts_at, timezone: zone, field_name: 'starts_at')
    service = services.first
    @offers.duration_for(resource_id: resource.id, service_id: service&.id, starts_at: starts_at) ||
      Scheduling::ResourceAvailabilityQueryService.duration_for(resource: resource, service: service, duration_min: nil)
  end

  def appointment_references(decoded)
    appointment = @scenario.data['appointments'].find { |item| item['id'] == decoded['appointment_id'] }.to_h
    [decoded['resource_id'] || appointment['resource_id'], referenced_service_ids(decoded, appointment)]
  end

  def referenced_service_ids(decoded, appointment)
    raw = if decoded.key?('service_ids')
            decoded['service_ids']
          elsif decoded.key?('service_id')
            [decoded['service_id']]
          else
            Array(appointment.dig('custom_attributes', 'service_ids')).presence || [appointment['service_id']]
          end
    Captain::Playground::CustomFieldTools.normalize_service_ids(raw)
  end

  def duration_inference_needed?(arguments, decoded, appointment, tool_id, starts_at)
    return false if explicit_slot_span?(arguments) || starts_at.blank?
    return true if tool_id == 'create_appointment'

    tool_id == 'update_appointment' && service_or_resource_updated?(decoded, appointment)
  end

  def explicit_slot_span?(arguments)
    arguments['duration_min'].present? || arguments['ends_at'].present?
  end

  def service_or_resource_updated?(decoded, appointment)
    decoded.keys.intersect?(%w[service_ids service_id]) ||
      (decoded.key?('resource_id') && decoded['resource_id'] != appointment['resource_id'])
  end

  def real_service(local_id)
    real_id = real_id_for('services', local_id)
    @session.account.scheduling_services.active.find(real_id) if real_id
  end

  def authorize_operator!(tool_id)
    definition = Captain::ToolRegistry.definition_for(tool_id)
    allowed = Captain::ToolPolicy.execution_allowed?(
      definition.to_h, assistant: @session.assistant, scope_name: Captain::ToolAccess::SCOPE_ASSISTANT, user: @session.user
    )
    raise ArgumentError, 'Tool permission is not available for the current operator' unless allowed
  end

  def real_id_for(collection, local_id)
    @bindings.fetch(collection).key(local_id.to_i)&.to_i
  end

  def import(collection, real_id)
    acct = @session.account
    relation = collection == 'resources' ? acct.scheduling_resources.available_for_scheduling : acct.scheduling_services.active
    record = relation.find(real_id)
    local_id = local_id_for!(collection, real_id)
    save_snapshot(collection, local_id, record)
    local_id
  end

  def local_id_for!(collection, real_id)
    existing = @bindings.fetch(collection)[real_id.to_s]
    return existing if existing

    full = @scenario.data.fetch(collection).size >= Captain::Playground::Scenario.max_records_for(collection)
    raise ArgumentError, 'The session catalogue is full; reset Playground' if full

    @bindings.fetch(collection)[real_id.to_s] = @scenario.next_id!
  end

  def save_snapshot(collection, local_id, record)
    fields = catalogue_fields(record, collection)
    existing = @scenario.data.fetch(collection).find { |item| item['id'] == local_id }
    # Historical simulated appointments retain their snapshot links. Eligibility
    # of the requested action is checked against the live link in resolve_service.
    fields['service_ids'] = existing['service_ids'] if existing && collection == 'resources'
    existing ? existing.merge!(fields) : @scenario.data.fetch(collection).push(fields.merge('id' => local_id))
  end

  def catalogue_fields(record, collection)
    return record.attributes.slice('name', 'active', 'duration_min', 'service_type').merge('amount' => record.base_price) if collection == 'services'

    record.attributes.slice('timezone', 'active', 'specialty', 'slot_duration_min').merge(
      'name' => record.public_display_name,
      'service_ids' => [], 'work_rules' => rules(record.work_rules), 'break_rules' => rules(record.break_rules)
    )
  end

  def rules(relation)
    relation.active.map { |rule| rule.attributes.slice('weekday', 'start_minute', 'end_minute') }
  end

  def resolve_service(resource, local_id)
    return if local_id.blank?

    real_id = real_id_for('services', local_id)
    raise ArgumentError, 'A real specialist requires a service from the same real catalogue' unless real_id

    service = @session.account.scheduling_services.active.find(real_id)
    raise ArgumentError, 'Service is not available for this specialist' unless resource.service_prices.active.exists?(service_id: service.id)

    snapshot = @scenario.data.fetch('resources').find { |item| item['id'] == @bindings['resources'][resource.id.to_s] }
    snapshot['service_ids'] |= [local_id.to_i]
    service
  end

  def synthetic_conflict?(local_id, starts_at, ends_at, exclude_id)
    @scenario.data.fetch('appointments').any? do |item|
      item['resource_id'] == local_id && item['id'] != exclude_id && item['status'] != 'cancelled' &&
        Time.iso8601(item['starts_at']) < ends_at && starts_at < Time.iso8601(item['ends_at'])
    end
  end
end

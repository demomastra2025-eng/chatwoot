module Captain::Playground::CustomFieldTools
  def self.normalize_service_ids(values)
    Array(values).filter_map do |val|
      text = val.to_s.strip
      text.present? ? Integer(text) : nil
    end.uniq
  rescue ArgumentError, TypeError
    raise ArgumentError, 'service_ids must be integers'
  end

  private

  def field_catalog(kind, context: nil)
    definitions = Array(@data['custom_fields']).select { |item| item['entity_kind'] == kind && item['active'] != false }.map do |item|
      Crm::FieldDefinition.new(item.slice('entity_kind', 'key', 'label', 'field_type', 'required', 'default_value', 'description', 'options',
                                          'rules', 'active', 'position'))
    end
    Crm::FieldCatalog.new(account: @session.account, entity_kind: kind, context: context, definitions: definitions)
  end

  def custom_field_catalog
    kind = @tool_id.delete_prefix('list_').delete_suffix('_custom_fields')
    fields = Captain::Tools::CrmCustomFieldCatalog.new(account: @session.account, entity_kind: kind,
                                                       catalog: field_catalog(kind, context: @args['context'])).fields
    { entity_kind: kind, fields: fields, total_count: fields.size, simulated: true }
  end

  def custom_attributes_for(kind, record: nil, context: nil, new_record: record.nil?)
    incoming = @args['custom_attributes']
    incoming = JSON.parse(incoming) if incoming.is_a?(String)
    raise ArgumentError, 'Custom attributes must be an object' unless incoming.nil? || incoming.is_a?(Hash)

    return resolve_appointment_custom_attributes(incoming, record: record, context: context, new_record: new_record) if kind == 'appointment'

    field_catalog(kind, context: context).resolve_custom_attributes(
      current_attributes: record.to_h['custom_attributes'], incoming_attributes: incoming, apply_defaults: new_record
    )
  rescue JSON::ParserError
    raise ArgumentError, 'Custom attributes must be valid JSON'
  end

  def resolve_appointment_custom_attributes(incoming, record:, context:, new_record: record.nil?)
    upsert = Scheduling::Appointments::UpsertService
    stripped_keys = upsert::DERIVED_SYSTEM_CUSTOM_ATTRIBUTE_KEYS + upsert::INTAKE_SYSTEM_CUSTOM_ATTRIBUTE_KEYS
    current = record.to_h['custom_attributes'].to_h.deep_stringify_keys
    catalog = field_catalog('appointment', context: appointment_field_context(incoming, new_record, context))
    preserved = current.except(*catalog.definitions.map(&:key), *upsert::DERIVED_SYSTEM_CUSTOM_ATTRIBUTE_KEYS)
    incoming_fields = incoming.to_h.deep_stringify_keys.except(*stripped_keys) if incoming
    resolved = preserved.merge(
      catalog.resolve_custom_attributes(current_attributes: current, incoming_attributes: incoming_fields, apply_defaults: new_record)
    )
    merge_intake_system_attributes!(resolved, incoming, upsert::INTAKE_SYSTEM_CUSTOM_ATTRIBUTE_KEYS)
    resolved.merge(derived_appointment_service_attributes(current, record))
  end

  def derived_appointment_service_attributes(current, record)
    ids = effective_appointment_service_ids(record, current: current)
    return {} if ids.empty?

    { 'service_ids' => ids, 'services' => ids.map { |sid| build_simulated_service_entry(sid, current) } }
  end

  def effective_appointment_service_ids(record, current: record.to_h['custom_attributes'].to_h)
    raw_ids = if @args.key?('service_ids')
                @args['service_ids']
              elsif @args.key?('service_id')
                [@args['service_id']]
              else
                Array(current['service_ids']).presence || [record.to_h['service_id']]
              end
    normalize_appointment_service_ids(raw_ids)
  end

  def normalize_appointment_service_ids(values)
    Captain::Playground::CustomFieldTools.normalize_service_ids(values)
  end

  def build_simulated_service_entry(service_id, current)
    prev = Array(current['services']).find { |item| item.is_a?(Hash) && item['id'].to_i == service_id }.to_h
    cat = Array(@data['services']).find { |item| item['id'].to_i == service_id }.to_h
    merged = prev.merge(cat.compact)
    { 'id' => service_id, 'name' => merged['name'], 'service_type' => merged['service_type'], 'duration_min' => merged['duration_min'] }
  end

  def appointment_field_context(incoming, new_record, context)
    return context if context
    return Scheduling::Appointments::UpsertService::APPOINTMENT_BOOKING_INTAKE_CONTEXT if new_record || !incoming.nil?

    nil
  end

  def merge_intake_system_attributes!(resolved, incoming, keys)
    return resolved if incoming.nil?

    raw = incoming.to_h.deep_stringify_keys
    keys.each do |key|
      next unless raw.key?(key)

      value = raw[key].to_s.strip.presence
      value.nil? ? resolved.delete(key) : resolved[key] = value
    end
    resolved
  end
end

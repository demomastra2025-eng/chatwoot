module Captain::Playground::CustomFieldTools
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

  def custom_attributes_for(kind, record: nil, context: nil)
    incoming = @args['custom_attributes']
    incoming = JSON.parse(incoming) if incoming.is_a?(String)
    raise ArgumentError, 'Custom attributes must be an object' unless incoming.nil? || incoming.is_a?(Hash)

    return resolve_appointment_custom_attributes(incoming, record: record, context: context) if kind == 'appointment'

    field_catalog(kind, context: context).resolve_custom_attributes(
      current_attributes: record.to_h['custom_attributes'], incoming_attributes: incoming, apply_defaults: record.nil?
    )
  rescue JSON::ParserError
    raise ArgumentError, 'Custom attributes must be valid JSON'
  end

  def resolve_appointment_custom_attributes(incoming, record:, context:)
    upsert = Scheduling::Appointments::UpsertService
    effective_context = context || (record.nil? || !incoming.nil? ? upsert::APPOINTMENT_BOOKING_INTAKE_CONTEXT : nil)
    stripped_keys = upsert::DERIVED_SYSTEM_CUSTOM_ATTRIBUTE_KEYS + upsert::INTAKE_SYSTEM_CUSTOM_ATTRIBUTE_KEYS
    resolved = field_catalog('appointment', context: effective_context).resolve_custom_attributes(
      current_attributes: record.to_h['custom_attributes'].to_h.deep_stringify_keys,
      incoming_attributes: incoming&.to_h&.deep_stringify_keys&.except(*stripped_keys),
      apply_defaults: record.nil?
    )
    merge_intake_system_attributes!(resolved, incoming, upsert::INTAKE_SYSTEM_CUSTOM_ATTRIBUTE_KEYS)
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

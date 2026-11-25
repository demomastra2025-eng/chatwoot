module Captain::Playground::PatientTools
  PATIENT_FIELDS = %w[first_name last_name middle_name iin birth_date gender phone].freeze

  private

  def resolve_patient
    return caller unless @args['patient'].present?

    patient = @args['patient'].to_h.slice(*PATIENT_FIELDS)
    raise ArgumentError, 'Patient first and last names are required' if patient['first_name'].blank? || patient['last_name'].blank?

    patient['iin'] = normalized_iin(patient['iin']) if patient['iin'].present?
    if patient['birth_date'].present?
      raise ArgumentError, 'Patient birth date must use YYYY-MM-DD' unless patient['birth_date'].match?(/\A\d{4}-\d{2}-\d{2}\z/)

      Date.iso8601(patient['birth_date'])
    end
    existing_patient(patient) || matching_caller_patient(patient) || create_patient(patient)
  end

  def normalized_iin(value)
    normalized = Scheduling::IinValidator.normalize(value)
    raise ArgumentError, 'Invalid IIN' unless Scheduling::IinValidator.valid?(normalized)

    normalized
  end

  def existing_patient(patient)
    return if patient['iin'].blank?

    candidates = @data['contacts'].select do |record|
      record['identifier'] == patient['iin'] && record.dig('custom_attributes', 'medelement_patient_card') == true
    end
    raise ArgumentError, 'Patient identity is ambiguous' if candidates.size > 1

    record = candidates.first
    return unless record

    validate_patient_identity!(patient, record)
    record
  end

  def validate_patient_identity!(patient, record)
    names = record['custom_attributes']
    %w[first_name last_name middle_name].each do |field|
      supplied = patient.fetch(field, names["medelement_#{field}"])
      unless supplied.to_s.squish.casecmp?(names["medelement_#{field}"].to_s.squish)
        raise ArgumentError, 'Patient name does not match the recorded IIN'
      end
    end
    recorded_birth_date = recorded_card_birth_date(record)
    return if patient['birth_date'].blank? || recorded_birth_date.blank? || same_iso_birth_date?(patient['birth_date'], recorded_birth_date)

    raise ArgumentError, 'Patient birth date does not match the recorded card'
  end

  def create_patient(patient)
    fingerprint = Digest::SHA256.hexdigest(JSON.generate(patient.sort.to_h))
    requests = @data['patient_creation_requests'] ||= {}
    return record!('contacts', requests[fingerprint]) if requests.key?(fingerprint)

    phone = patient['phone'].presence || caller['phone_number']
    holder = @data['contacts'].find { |record| record['phone_number'].present? && record['phone_number'] == phone }
    attributes = patient_custom_attributes(patient, phone: phone, holder: holder)
    record = { 'id' => @scenario.next_id!, 'name' => %w[first_name last_name middle_name].filter_map { |field| patient[field].presence }.join(' '),
               'identifier' => patient['iin'], 'phone_number' => holder ? nil : phone,
               'custom_attributes' => attributes, 'additional_attributes' => {} }
    @data['contacts'] << record
    requests[fingerprint] = record['id']
    record
  end

  def patient_custom_attributes(patient, phone:, holder:)
    attributes = { 'medelement_patient_card' => true, 'birth_date' => patient['birth_date'], 'iin' => patient['iin'] }.compact
    %w[first_name last_name middle_name].each { |field| attributes["medelement_#{field}"] = patient[field] if patient[field].present? }
    return attributes unless holder

    attributes.merge('secondary_phones' => [phone], 'medelement_shared_phone_number' => phone,
                     'medelement_shared_phone_owner_contact_id' => holder['id'], 'medelement_shared_phone_via' => 'owner_primary',
                     'medelement_shared_phone_conversation_id' => @data['conversation']['id'])
  end

  def matching_caller_patient(patient)
    return if caller_identity_conflict?(patient) || !caller_full_name_match?(patient)

    enrich_caller_from_patient!(patient)
  end

  def caller_identity_conflict?(patient)
    caller_iin = caller['identifier'].to_s.presence || caller.dig('custom_attributes', 'iin').to_s.presence
    return true if patient['iin'].present? && caller_iin.present? && patient['iin'] != caller_iin

    caller_birth_date = recorded_card_birth_date(caller)
    patient['birth_date'].present? && caller_birth_date.present? && !same_iso_birth_date?(patient['birth_date'], caller_birth_date)
  end

  def recorded_card_birth_date(record)
    attrs = record['custom_attributes'].to_h
    attrs['medelement_birth_date'].to_s.presence || attrs['birth_date'].to_s.presence
  end

  def same_iso_birth_date?(left, right)
    Date.iso8601(left.to_s) == Date.iso8601(right.to_s)
  rescue Date::Error
    left.to_s == right.to_s
  end

  def caller_full_name_match?(patient)
    return false unless caller_first_last_match?(patient)

    caller_middle_match?(patient['middle_name'].to_s.squish)
  end

  def caller_first_last_match?(patient)
    first, last = caller_name_parts
    first.present? && last.present? &&
      first.casecmp?(patient['first_name'].to_s.squish) &&
      last.casecmp?(patient['last_name'].to_s.squish)
  end

  def caller_middle_match?(patient_middle)
    caller_middle = caller['middle_name'].to_s.squish.presence || caller.dig('custom_attributes', 'medelement_middle_name').to_s.squish.presence
    patient_middle.blank? || caller_middle.blank? || caller_middle.casecmp?(patient_middle)
  end

  def enrich_caller_from_patient!(patient)
    assign_missing_caller_identity!(patient)
    attrs = (caller['custom_attributes'] ||= {})
    patient.slice('iin', 'birth_date', 'gender').compact_blank.each { |key, val| attrs[key] ||= val }
    caller
  end

  def assign_missing_caller_identity!(patient)
    caller['identifier'] ||= patient['iin'] if patient['iin'].present?
    middle = patient['middle_name'].to_s.squish.presence
    caller['middle_name'] ||= middle if middle
  end

  def caller_name_parts
    if caller['last_name'].to_s.squish.present?
      [caller['name'].to_s.squish, caller['last_name'].to_s.squish]
    else
      parts = caller['name'].to_s.squish.split
      [parts.first.to_s, parts.second.to_s]
    end
  end

  def patient_phone(patient)
    patient['phone_number'].presence || Array(patient.dig('custom_attributes', 'secondary_phones')).first || caller['phone_number']
  end
end

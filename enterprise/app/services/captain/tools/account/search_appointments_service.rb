class Captain::Tools::Account::SearchAppointmentsService < Captain::Tools::Account::BaseAccountTool
  def self.name
    'search_appointments'
  end

  description 'Search current caller appointments. For a specifically named other patient, provide their exact IIN, or exact full name, ' \
              'doctor resource_id and appointment date (from/to range of at most one day). Results provide an opaque task token; ' \
              'confirm the specific patient and appointment before requesting a change. A phone match alone is not patient identity.'
  param :client_name, type: :string, desc: 'Client name query', required: false
  param :client_identifier, type: :string, desc: 'Exact client IIN; formatting characters are ignored', required: false
  param :status, type: :string, desc: 'Appointment status: scheduled, confirmed, completed, cancelled, or no_show', required: false
  param :contact_id, type: :number, desc: 'Contact ID', required: false
  param :resource_id, type: :number, desc: 'Specialist resource ID', required: false
  param :from, type: :string, desc: 'Start of range datetime', required: false
  param :to, type: :string, desc: 'End of range datetime', required: false
  param :limit, type: :number, desc: 'Maximum number of appointments to return', required: false

  def execute(client_name: nil, client_identifier: nil, status: nil, contact_id: nil, resource_id: nil, from: nil, to: nil,
              limit: nil)
    if patient_scope && (client_identifier.present? || (client_name.present? && resource_id.present? && from.present?))
      patient_scope.require_contact_filter!(contact_id, tool: 'search_appointments')
      verified_optional_record_id(resource_id, scope: account.scheduling_resources, field_name: 'resource_id')
      return formatted_payload(Captain::Tools::Agent::AppointmentLookup.new(
        assistant: assistant, conversation: patient_scope.conversation,
        params: { client_name: client_name, client_identifier: client_identifier, resource_id: resource_id,
                  status: status, from: from, to: to }
      ).perform)
    end
    contact_id = if patient_scope
                   patient_scope.require_contact_filter!(contact_id, tool: 'search_appointments')
                   patient_scope.contact_id
                 else
                   verified_optional_record_id(contact_id, scope: account.contacts, field_name: 'contact_id')
                 end
    resource_id = verified_optional_record_id(resource_id, scope: account.scheduling_resources, field_name: 'resource_id')

    appointments = (patient_scope ? patient_scope.booked_appointments : account.scheduling_appointments).includes(
      :resource,
      :service,
      :company,
      :contact,
      conversation: [:inbox, :communication_thread]
    )
    appointments = appointments.where(contact_id: contact_id) if contact_id.present? && patient_scope.nil?
    appointments = appointments.where(resource_id: resource_id) if resource_id.present?
    appointments = appointments.where(status: status) if status.present?
    appointments = appointments.where('LOWER(client_name) ILIKE ?', "%#{client_name.to_s.downcase}%") if client_name.present?
    appointments = appointments.where(normalized_identifier_condition(client_identifier)) if client_identifier.present?

    range_from = parse_datetime(from, field_name: 'from', required: false)
    range_to = parse_datetime(to, field_name: 'to', required: false)
    appointments = appointments.where('starts_at >= ?', range_from) if range_from.present?
    appointments = appointments.where('starts_at < ?', range_to) if range_to.present?

    if patient_scope
      records = appointments.order(starts_at: :desc, id: :desc).limit(Captain::Tools::Agent::AppointmentResult::MAX_SEARCH_RESULTS + 1).to_a
      payload = {
        success: true,
        appointments: records.first(Captain::Tools::Agent::AppointmentResult::MAX_SEARCH_RESULTS).map do |appointment|
          Llm::PiiSessionPseudonymizer.seed_appointment!(appointment)
          Captain::Tools::Agent::AppointmentResult.appointment(appointment).merge(
            patient_name: Llm::PiiSessionPseudonymizer.tokenize_name(appointment.client_name),
            appointment_access_token: Captain::Tools::Agent::AppointmentAccess.issue(
              assistant: assistant, conversation: patient_scope.conversation, appointment: appointment
            )
          )
        end,
        has_more: records.size > Captain::Tools::Agent::AppointmentResult::MAX_SEARCH_RESULTS
      }
      return formatted_payload(records.empty? ? payload.merge(note: Captain::AppointmentContext::NOTHING_FOUND_NOTE) : payload)
    end

    total_count = appointments.count
    records = appointment_records(appointments, limit: parse_limit(limit), include_client_name: client_name.present?)

    formatted_payload(
      filters: {
        client_name: Llm::PiiSessionPseudonymizer.tokenize_name(client_name),
        client_identifier_match: client_identifier.present? ? 'exact_normalized' : nil,
        status: status,
        contact_id: contact_id,
        resource_id: resource_id,
        from: from,
        to: to
      }.compact,
      total_count: total_count,
      appointments: records
    )
  rescue Captain::Tools::Agent::PatientScope::Denied
    formatted_payload(success: false, reason: 'not_found')
  rescue StandardError => e
    patient_scope ? formatted_payload(Captain::Tools::Agent::AppointmentResult.failure(e)) : tool_failure(e)
  end

  def active?
    @user.present? && assistant.account.feature_enabled?('scheduling')
  end

  private

  def normalized_identifier_condition(client_identifier)
    normalized = Scheduling::IinValidator.normalize(client_identifier)
    unless normalized.present? && Scheduling::IinValidator.valid?(normalized)
      raise Scheduling::Error.new(code: 'INVALID_IIN', message: 'Invalid IIN', status: :unprocessable_content)
    end

    Scheduling::Appointment.sanitize_sql_array(
      ["regexp_replace(client_identifier, '[^0-9]', '', 'g') = ?", normalized]
    )
  end

  def appointment_records(appointments, limit:, include_client_name:)
    appointments.order(starts_at: :desc, id: :desc).limit(limit).map do |appointment|
      appointment_payload(appointment, include_client_name: include_client_name)
    end
  end

  def appointment_payload(appointment, include_client_name:)
    payload = Scheduling::ToolPayloadBuilder.sanitized_appointment(appointment)
    client_keys = payload.keys.select { |key| key.to_s.start_with?('client_') }
    payload = payload.except(*client_keys)
    payload[:client_name] = Llm::PiiSessionPseudonymizer.tokenize_name(appointment.client_name) if include_client_name
    payload
  end
end

class Captain::Tools::Account::CreateAppointmentService < Captain::Tools::Account::BaseAccountTool
  include Captain::Tools::Account::SchedulingQueryValidation
  def self.name
    'create_appointment'
  end

  description 'Create an appointment using a selected specialist and confirmed time details. ' \
              'For a named relative or another patient, pass explicit patient details; the communication chat stays unchanged. ' \
              'For provider-backed appointments, pending_provider_confirmation is not a confirmed booking; do not tell the patient ' \
              'they are booked until provider_confirmed is true. ' \
              'A start that is not on the specialist\'s schedule grid fails with START_OFF_GRID and nearest_starts: offer one of them ' \
              'once search_available_slots shows it is free.'
  param :resource_id, type: :number, desc: 'Specialist resource ID', required: true
  param :starts_at, type: :string, desc: 'Appointment start datetime in ISO 8601 format', required: true
  param :ends_at, type: :string, desc: 'Optional appointment end datetime in ISO 8601 format', required: false
  param :duration_min, type: :number, desc: 'Optional appointment duration in minutes when ends_at is not provided', required: false
  param :service_id, type: :number, desc: 'Optional local service ID returned by search_scheduling_services', required: false
  param :appointment_type,
        type: :string,
        desc: 'Appointment type: primary, secondary, or other. Do not pass a specialty, service, or cabinet name.',
        required: false
  param :client_comment, type: :string, desc: 'Client comment', required: false
  param :crm_deal_id, type: :number, desc: 'Optional verified existing deal ID for this communication contact', required: false
  param :crm_pipeline_id, type: :number, desc: 'Optional pipeline ID when creating a deal according to its appointment settings', required: false
  param :patient, type: :object, required: false,
                  desc: 'Optional explicitly named patient: first_name and last_name required; middle_name, iin ([IIN_TOKEN_...]), birth_date (YYYY-MM-DD), ' \
                        'gender and phone optional. Ask for missing details; do not copy the caller identity to another patient.'
  param :custom_attributes,
        type: :object,
        desc: 'Optional scheduling custom attributes object. For Medelement, pass the selected ' \
              'resource.custom_attributes.medelement_cabinets[].companyCabinetCode as medelement_cabinet_code. For other keys, use the matching ' \
              'list_*_custom_fields tool first; only returned keys are accepted, and select/multiselect values must match option.value exactly.',
        required: false

  def execute(resource_id:, starts_at:, ends_at: nil, duration_min: nil, service_id: nil, appointment_type: nil, client_comment: nil,
              custom_attributes: nil, patient: nil, crm_deal_id: nil, crm_pipeline_id: nil)
    operation = appointment_operations
    appointment = operation.create_appointment(
      resource_id: resource_id,
      service_id: service_id,
      starts_at: starts_at,
      ends_at: ends_at,
      duration_min: duration_min,
      appointment_type: appointment_type,
      client_comment: client_comment,
      custom_attributes: custom_attributes,
      patient: patient,
      crm_deal_id: crm_deal_id,
      crm_pipeline_id: crm_pipeline_id
    )
    if patient_scope
      Captain::Tools::ProviderBookingOutcomeService.new(appointment: appointment, assistant: assistant).perform
      return formatted_payload(Captain::Tools::Agent::AppointmentResult.success(appointment, action: self.class.name))
    end

    formatted_payload(
      ::Scheduling::ToolPayloadBuilder.appointment_payload(action: 'create_appointment', appointment: appointment)
    )
  rescue Scheduling::Error => e
    return formatted_payload(Captain::Tools::Agent::AppointmentResult.failure(e, account: account).except(:audit)) if patient_scope

    Captain::ToolResult.failure_output(error: e.message, data: { code: e.code, reason: e.details.to_h[:reason] }.compact, retryable: false)
  rescue StandardError => e
    return formatted_payload(Captain::Tools::Agent::AppointmentResult.failure(e, account: account).except(:audit)) if patient_scope

    e.is_a?(ArgumentError) || e.is_a?(ActiveRecord::RecordInvalid) || e.is_a?(ActiveRecord::RecordNotFound) ? tool_failure(e) : scheduling_tool_failure(e)
  end

  def active?
    @user.present? && assistant.account.feature_enabled?('scheduling')
  end

  private

  def appointment_operations
    Captain::Tools::Operations::AppointmentOperations.new(
      assistant: assistant,
      conversation: current_conversation,
      actor: @user
    )
  end
end

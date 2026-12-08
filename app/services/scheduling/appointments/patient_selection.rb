class Scheduling::Appointments::PatientSelection
  def initialize(account:, appointment:, contact:, params:, actor:)
    @account = account
    @appointment = appointment
    @contact = contact
    @params = params
    @actor = actor
  end

  def perform
    return unless params.key?(:patient_contact_id)

    conflict!('A patient card must be selected') if params[:patient_contact_id].blank?
    conflict!('Patient selection requires an authorized account actor') unless authorized_actor?
    Contacts::PhoneIdentityLock.acquire!(account_id: account.id)
    card = account.contacts.lock('FOR NO KEY UPDATE').find(params[:patient_contact_id])
    validate_selected_card!(card)
    apply_card_defaults!(card)
    validate_linked_identity!
    record_selected_attributes!(card)
    card
  end

  private

  attr_reader :account, :appointment, :contact, :params, :actor

  def policy = Integrations::Medelement::AppointmentPatientIdentity
  def iin = Scheduling::IinValidator
  def attrs_of(record) = record&.custom_attributes.to_h

  def validate_selected_card!(card)
    conflict!('Select a recorded patient card') unless recorded_card?(card)
    validate_recorded_references!(card)
    validate_communication_patient!(card) if card.id == contact&.id
    validate_current_target!(card)
    validate_identifier!(card)
  end

  def record_selected_attributes!(card)
    attrs = attrs_of(appointment).merge(policy::OWNED_IDENTITY_KEY => true).except('medelement_patient_code')
    code = attrs_of(card)['medelement_patient_code'].presence
    attrs['medelement_patient_code'] = code if code
    appointment.custom_attributes = attrs
  end

  def authorized_actor?
    return account.users.exists?(id: actor.id) if actor.is_a?(User)
    return false unless defined?(Captain::Assistant) && actor.is_a?(Captain::Assistant) && actor.account_id == account.id

    Captain::Tools::Agent::AppointmentAccess.valid_patient_selection?(
      token: params[:patient_selection_token], assistant: actor, contact: contact, patient_id: params[:patient_contact_id]
    )
  end

  def recorded_card?(card) = Contacts::SharedPhone.card_identity_recorded?(card) || iin.valid?(attrs_of(card)['medelement_iin'])

  def validate_recorded_references!(card)
    selected = attrs_of(card)['medelement_patient_code'].to_s.presence
    recorded = [attrs_of(appointment)['medelement_patient_code'],
                attrs_of(appointment.patient_contact)['medelement_patient_code']].filter_map { |c| c.to_s.presence }
    conflict!('The recorded provider references identify another patient') if recorded.any? { |code| code != selected }
  end

  def validate_communication_patient!(card)
    attrs = attrs_of(card)
    verified = attrs['medelement_patient_code'].present? && iin.valid?(attrs['medelement_iin'])
    conflict!('The communication contact is not a verified patient card') unless verified
    known = iin.normalize(attrs['medelement_iin'])
    conflicting = [card.identifier, attrs['iin']].any? { |v| iin.valid?(v) && iin.normalize(v) != known }
    conflict!('The communication contact has conflicting recorded patient identifiers') if conflicting
  end

  def validate_current_target!(card)
    return if appointment.new_record? || appointment.patient_contact_id == card.id || !provider_write_started?

    conflict!('The recorded appointment patient cannot be changed after a provider write starts')
  end

  def provider_write_started?
    appointment.external_ref.to_s.start_with?('medelement:reception:') || attrs_of(appointment)['medelement_reception_code'].present? ||
      Integrations::Medelement::ProviderCommand.where(account_id: account.id, appointment_id: appointment.id).any?(&:provider_write_started?) ||
      Integrations::Medelement::AppointmentPatientBindingSnapshot.writes_in_flight([appointment.id]).exists?
  end

  def validate_identifier!(card)
    return if (known = policy.contact_iin(card)).blank?

    validate_known_iin!(known)
    validate_authored_names!(card)
  end

  def validate_known_iin!(known)
    cleared = params.key?(:client_identifier) && iin.normalize(params[:client_identifier]).blank?
    conflict!('The selected patient recorded IIN cannot be cleared') if cleared
    values = [params[:client_identifier], appointment.client_identifier].filter_map { |v| iin.normalize(v).presence }
    conflict!('The selected card does not match the recorded patient IIN') if values.any? { |v| v != known }
  end

  def validate_authored_names!(card)
    names = policy.contact_names(card)
    policy::NAME_KEYS.each do |key|
      field = "client_#{key}".to_sym
      next unless params[field].present? && names[key].present?
      next if policy.normalize(field.to_s, params[field]) == policy.normalize(field.to_s, names[key])

      conflict!('The selected card does not match the authored patient name')
    end
  end

  def validate_linked_identity!
    identity = policy::NAME_KEYS.index_with { |key| params["client_#{key}".to_sym] }.symbolize_keys
    Integrations::Medelement::AppointmentPatientIdentityDecision.new(
      appointment: appointment, contact: contact, params: params, identity: identity, mapped: false
    ).validate_selected!
  end

  def apply_card_defaults!(card)
    apply_name_defaults!(card)
    apply_demographic_defaults!(card)
    params[:client_phone] = default_client_phone(card) unless params.key?(:client_phone)
  end

  def apply_name_defaults!(card)
    names = policy.contact_names(card)
    policy::NAME_KEYS.each { |k| params["client_#{k}".to_sym] = names[k] unless params.key?("client_#{k}".to_sym) }
    params[:client_name] = [params[:client_first_name], params[:client_last_name], params[:client_middle_name]].compact_blank.join(' ')
  end

  def apply_demographic_defaults!(card)
    params[:client_identifier] = policy.contact_iin(card) unless params.key?(:client_identifier)
    params[:client_birth_date] = card_birth_date(card) unless params.key?(:client_birth_date)
    params[:client_gender] = attrs_of(card).values_at('medelement_gender', 'gender').find(&:present?) unless params.key?(:client_gender)
  end

  def default_client_phone(card)
    appointment.client_phone.presence || card.phone_number.presence || Contacts::SharedPhone.share_of(card)&.phone || contact&.phone_number
  end

  # The dashboard date attribute stores 1990-05-01T00:00:00.000Z; the appointment date takes only YYYY-MM-DD.
  def card_birth_date(card) = Scheduling::BirthDate.normalize(attrs_of(card).values_at('medelement_birth_date', 'birth_date').find(&:present?))
  def conflict!(message) = raise(Scheduling::Error.new(code: 'MEDELEMENT_PATIENT_IDENTITY_CONFLICT', message: message, status: :conflict))
end

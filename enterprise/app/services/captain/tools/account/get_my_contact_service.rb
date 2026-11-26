class Captain::Tools::Account::GetMyContactService < Captain::Tools::Account::BaseAccountTool
  def self.name
    'get_my_contact'
  end

  description 'Read the current conversation contact profile'

  def execute
    contact = patient_scope&.contacts&.first || (current_contact unless patient_scope)
    return formatted_payload(success: false, reason: 'not_found') if contact.blank?

    formatted_payload(success: true, contact: self.class.payload(contact))
  end

  def active?
    user_has_permission('contact_manage')
  end

  def self.payload(contact)
    custom = contact.custom_attributes.to_h
    raw_iin = [contact.identifier, custom['iin'], custom['medelement_iin']].find { |value| Scheduling::IinValidator.valid?(value) }
    result = {
      id: contact.id,
      first_name: Llm::PiiSessionPseudonymizer.tokenize_name(contact.name),
      last_name: Llm::PiiSessionPseudonymizer.tokenize_name(contact.last_name),
      middle_name: Llm::PiiSessionPseudonymizer.tokenize_name(contact.middle_name),
      birth_date: custom['birth_date'], gender: custom['gender'],
      phone_number: Llm::PiiSessionPseudonymizer.tokenize_phone(contact.phone_number),
      email: Llm::PiiSessionPseudonymizer.tokenize_email(contact.email)
    }
    result[:iin] = Llm::IinTokenVault.tokenize(raw_iin) if raw_iin.present? && defined?(Llm::IinTokenVault) && Llm::IinTokenVault.active?
    result
  end
end

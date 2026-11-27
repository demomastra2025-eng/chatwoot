module LlmFormatter::Scheduling
  class AppointmentLlmFormatter < LlmFormatter::DefaultLlmFormatter
    def format(*)
      sections = []
      sections << "Appointment ID: ##{@record.id}"
      sections << "Status: #{@record.status}"
      sections << "Appointment Type: #{@record.appointment_type}"
      sections << "Starts At: #{@record.starts_at}"
      sections << "Ends At: #{@record.ends_at}"
      sections << "Client Name: #{Llm::PiiSessionPseudonymizer.tokenize_name(@record.client_name)}"
      client_phone = @record.client_phone.present? ? Llm::PiiSessionPseudonymizer.tokenize_phone(@record.client_phone) : 'Not set'
      sections << "Client Phone: #{client_phone}"
      sections << "Specialist: #{@record.resource&.public_display_name || 'Not set'}"
      sections << "Service: #{@record.service_name_snapshot.presence || @record.service&.name || 'Not set'}"
      sections << "Service Amount: #{@record.service_amount}"
      sections << "Company: #{@record.company&.name || 'Not set'}"
      sections << "Custom Attributes: #{Scheduling::IinValidator.tokenize_or_sanitize_custom_attributes(@record.custom_attributes).to_json}"
      Llm::PiiSessionPseudonymizer.mask_text(Scheduling::IinValidator.tokenize_or_redact_text(sections.join("\n")))
    end
  end
end

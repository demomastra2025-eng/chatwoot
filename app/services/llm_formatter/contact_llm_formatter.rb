class LlmFormatter::ContactLlmFormatter < LlmFormatter::DefaultLlmFormatter
  def format(*)
    sections = []
    sections << "Contact ID: ##{@record.id}"
    sections << 'Contact Attributes:'
    sections << build_attributes
    sections << 'Contact Notes:'
    sections << if @record.notes.any?
                  build_notes
                else
                  'No notes for this contact'
                end

    Llm::PiiSessionPseudonymizer.mask_text(Scheduling::IinValidator.tokenize_or_redact_text(sections.join("\n")))
  end

  private

  def build_notes
    @record.notes.all.map { |note| " - #{note.content}" }.join("\n")
  end

  def build_attributes
    attributes = []
    attributes << "Name: #{Llm::PiiSessionPseudonymizer.tokenize_name(@record.name)}"
    attributes << "Email: #{Llm::PiiSessionPseudonymizer.tokenize_email(@record.email)}"
    attributes << "Phone: #{Llm::PiiSessionPseudonymizer.tokenize_phone(@record.phone_number)}"
    attributes << "Location: #{@record.location}"
    attributes << "Country Code: #{@record.country_code}"
    @record.account.custom_attribute_definitions.with_attribute_model('contact_attribute').each do |attribute|
      next if Scheduling::IinValidator.sensitive_attribute_key?(attribute.attribute_key)

      attributes << "#{attribute.attribute_display_name}: #{@record.custom_attributes[attribute.attribute_key]}"
    end
    attributes.join("\n")
  end
end

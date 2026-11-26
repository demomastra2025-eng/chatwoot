class Captain::Llm::ContactNotesService < Llm::BaseAiService
  include Integrations::LlmInstrumentation

  MAX_OUTPUT_TOKENS = 2048

  def initialize(assistant, conversation, conversation_content: nil, raise_on_error: false)
    super()
    @assistant = assistant
    @conversation = conversation
    @contact = conversation.contact
    @raise_on_error = raise_on_error
    conversation_content ||= @conversation.to_llm_text
    @content = "#Contact\n\n#{@contact.to_llm_text} \n\n#Conversation\n\n#{conversation_content}"
  end

  def generate_and_update_notes
    generate_notes.each do |note|
      @contact.notes.create!(content: note)
    end
  end

  private

  attr_reader :content

  def generate_notes
    scope_id = Llm::IinTokenVault.conversation_scope_id(@conversation)
    Llm::PiiSessionPseudonymizer.with_session_scope(
      account_id: @conversation.account_id, scope_id: scope_id, conversation: @conversation, contact: @contact
    ) do
      response = instrument_llm_call(instrumentation_params) do
        llm_chat = apply_chat_features(
          chat,
          schema: Captain::Llm::Schemas::NoteCollection
        ).with_instructions(system_prompt).with_params(max_tokens: MAX_OUTPUT_TOKENS)

        ask_chat(llm_chat, @content)
      end
      Scheduling::IinValidator.redact_customer_payload(parse_response(response.content))
    end
  rescue RubyLLM::Error, Llm::StructuredOutputPolicy::StructuredOutputError => e
    raise if @raise_on_error

    ChatwootExceptionTracker.new(e, account: @conversation.account).capture_exception
    []
  end

  def instrumentation_params
    {
      span_name: 'llm.captain.contact_notes',
      model: model,
      temperature: @temperature,
      account_id: @conversation.account_id,
      conversation_id: @conversation.display_id,
      feature_name: 'contact_notes',
      messages: [
        { role: 'system', content: system_prompt },
        { role: 'user', content: @content }
      ],
      metadata: { assistant_id: @assistant.id, contact_id: @contact.id }
    }
  end

  def system_prompt
    account_language = @conversation.account.locale_english_name
    Captain::Llm::SystemPromptsService.notes_generator(account_language)
  end

  def llm_feature_key
    :assistant
  end

  def llm_model_account
    @conversation.account
  end

  def parse_response(response)
    return [] unless response.is_a?(Hash)

    Array(response.with_indifferent_access[:notes]).map(&:to_s).reject(&:blank?)
  rescue StandardError => e
    Rails.logger.error "Error in parsing contact notes response: #{e.message}"
    []
  end
end

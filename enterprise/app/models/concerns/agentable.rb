module Concerns::Agentable
  extend ActiveSupport::Concern

  def agent(model_override: nil, temperature_override: nil, read_only_tools: false, suggestion_tools: false)
    built_tools = time_agent_phase('agent_tools') do
      filter_agent_tools(agent_tools, read_only_tools: read_only_tools, suggestion_tools: suggestion_tools)
    end
    Captain::Runtime::Agent.new(
      name: agent_name,
      instructions: ->(context) { agent_instructions(context) },
      instruction_parts: ->(context) { agent_instruction_parts(context) },
      tools: built_tools,
      model: time_agent_phase('agent_model') { model_override.presence || agent_model },
      temperature: time_agent_phase('agent_temperature') { temperature_override.nil? ? agent_temperature : temperature_override.to_f },
      response_schema: time_agent_phase('agent_response_schema') { agent_output_schema(suggestion_tools) },
      read_only_tools: read_only_tools,
      suggestion_tools: suggestion_tools
    ).tap do |runtime_agent|
      resolved_id = resolved_agent_assistant_id
      runtime_agent.assistant_id = resolved_id if resolved_id.present?
    end
  end

  def resolved_agent_model
    agent_model
  end

  def agent_instructions(context = nil)
    agent_instruction_parts(context).to_s
  end

  # The system prompt of the agent in the order the provider caches it (Captain::PromptParts): the part that is the same for every
  # request first (platform rules, shared rules, clinic instructions), the clock and the patient data last.
  def agent_instruction_parts(context = nil)
    state = context&.context&.[](:state) || {}
    prompt_state = state[:prompt_context] || {}
    enhanced_context = time_agent_phase('prompt_context') { prompt_context_for_runtime_state(state) }.merge(default_prompt_runtime_context)
    enhanced_context[:scenarios] = [] if state[:mesh_routing]
    if compact_prompt_template?
      part = context&.context&.[](:part_run).present?
      suggestion = (state[:source] || state['source']).to_s == 'reply_suggestion'
      enhanced_context[:patient_language] = context&.context&.[](:patient_language)
      enhanced_context[:staff_reply_signature] = context&.context&.[](:staff_reply_signature) if suggestion
      if context.respond_to?(:static_system_prefix_safe=)
        context.static_system_prefix_safe = static_prompt_texts_free_of_patient_fields?(enhanced_context)
      end
      step_bound_tool_ids = step_bound_tool_ids_for(context&.context)
      return compact_agent_instructions(
        enhanced_context, state, prompt_state, part: part, suggestion: suggestion, done: Captain::DoneActions.for_run(context&.context),
                                               preload: (context&.context&.[](:suggestion_preload) if suggestion),
                                               step_bound_tool_ids: step_bound_tool_ids
      )
    end

    if state.present?
      explicit_prompt_context = state.key?(:prompt_context)
      conversation_data = explicit_prompt_context ? prompt_state[:conversation].presence : state[:conversation].presence
      contact_data = explicit_prompt_context ? prompt_state[:contact].presence : state[:contact].presence
      deal_data = explicit_prompt_context ? prompt_state[:deal].presence : state[:deal].presence
      task_data = explicit_prompt_context ? prompt_state[:task].presence : state[:task].presence
      appointment_data = explicit_prompt_context ? prompt_state[:appointment].presence : state[:appointment].presence
      communication_thread_data = explicit_prompt_context ? prompt_state[:communication_thread].presence : state[:communication_thread].presence
      visible_fields =
        if explicit_prompt_context
          prompt_state[:visible_fields] || {}
        else
          {
            conversation: Array(conversation_data&.keys).map(&:to_s),
            contact: Array(contact_data&.keys).map(&:to_s),
            deal: Array(deal_data&.keys).map(&:to_s),
            task: Array(task_data&.keys).map(&:to_s),
            appointment: Array(appointment_data&.keys).map(&:to_s)
          }
        end

      enhanced_context = enhanced_context.merge(
        runtime_clock: state[:runtime_clock] || {},
        reply_window: state[:reply_window] || {},
        conversation: conversation_data,
        contact: contact_data,
        deal: deal_data,
        task: task_data,
        appointment: appointment_data,
        communication_thread: communication_thread_data,
        campaign: state[:campaign] || {},
        conversation_visible_fields: visible_fields[:conversation] || [],
        contact_visible_fields: visible_fields[:contact] || [],
        deal_visible_fields: visible_fields[:deal] || [],
        task_visible_fields: visible_fields[:task] || [],
        appointment_visible_fields: visible_fields[:appointment] || [],
        **runtime_custom_attribute_label_context(
          explicit_prompt_context: explicit_prompt_context,
          prompt_state: prompt_state
        )
      )

    end

    if respond_to?(:resolve_runtime_prompt_context, true)
      enhanced_context = time_agent_phase('resolve_runtime_prompt_context') do
        resolve_runtime_prompt_context(enhanced_context, prompt_state)
      end
    end

    append_appointment_context_blocks(enhanced_context, prompt_state)
    append_context_summaries(enhanced_context, prompt_state)

    context.static_system_prefix_safe = false if context.respond_to?(:static_system_prefix_safe=)
    Captain::PromptParts.stable_only(
      time_agent_phase('prompt_render') { Captain::PromptRenderer.render(template_name, enhanced_context.with_indifferent_access) }
    )
  end

  private

  # The agent template (assistant.liquid) is the compact prompt: the rules, the clinic instruction, the time and the patient.
  # The prompt-text parts are built by Captain::AssistantPrompt; the run state itself (prompt_state, runtime_clock) stays complete
  # data for tools and notices. Every other template (the legacy scenario one) keeps its snippets and the path below.
  def resolved_agent_assistant_id
    return assistant_id if respond_to?(:assistant_id) && assistant_id.present?
    return id if respond_to?(:id) && id.present?

    nil
  end

  def static_prompt_texts_free_of_patient_fields?(enhanced_context)
    %i[instruction global_system_instruction clinic_context].all? do |key|
      Captain::ContextFields.extract_field_ids_from_text(enhanced_context[key]).empty?
    end
  end

  def compact_prompt_template?
    template_name == 'assistant'
  end

  # The run of a council part (part: true) has no handoff tool: the rules do not tell it to hand over, and the texts name only the tools
  # it gets (Captain::AssistantPrompt). Staff take a part over structurally, after the council.
  def step_bound_tool_ids_for(runtime_context)
    return unless runtime_context.is_a?(Hash) && runtime_context[:captain_v2_bound_tool_gate]

    Array(runtime_context[:captain_v2_bound_tool_ids]).map(&:to_s)
  end

  def compact_agent_instructions(enhanced_context, state, prompt_state, part: false, suggestion: false, # rubocop:disable Metrics/ParameterLists
                                 done: nil, preload: nil, step_bound_tool_ids: nil)
    variables = time_agent_phase('prompt_variables') do
      Captain::AssistantPrompt.new(
        assistant: self, context: enhanced_context, state: state, prompt_state: prompt_state,
        part: part, suggestion: suggestion, done: done, preload: preload, step_bound_tool_ids: step_bound_tool_ids
      ).variables
    end
    variables = variables.merge(human_handoff_enabled: false) if part || suggestion
    # A council part answers with the structured result of a part (Captain::Runtime::PartSchema): it gets no rule about
    # response_mode or operator_note, which only the reply of a suggestion has.
    variables = variables.merge(reply_suggestion_mode: suggestion ? true : false, council_part: part ? true : false)
    rendered_variables = enhanced_context.merge(variables)

    time_agent_phase('prompt_render') do
      Captain::PromptParts.new(
        stable: render_prompt_section(rendered_variables, 'stable'),
        volatile: render_prompt_section(rendered_variables, 'volatile')
      )
    end
  end

  # assistant.liquid renders the rules, the shared rules and the clinic instructions for section 'stable' and the clock and the patient
  # data for section 'volatile'.
  def render_prompt_section(variables, section)
    Captain::PromptRenderer.render(template_name, variables.merge(prompt_section: section).with_indifferent_access)
  end

  def append_context_summaries(context, prompt_state)
    lines = prompt_state[:context_summaries].to_h.map do |scope, summary|
      "#{scope}.summary (данные): #{JSON.generate(Captain::EncodingNormalizer.utf8(summary))}"
    end
    lines += Array(prompt_state[:context_warnings]).map do |warning|
      "Context migration: #{warning[:field_id]} — #{warning[:message]}"
    end
    return if lines.empty?

    context[:current_context_rule] = [context[:current_context_rule], *lines].compact.join("\n")
  end

  def append_appointment_context_blocks(context, prompt_state)
    blocks = prompt_state[:appointment_context_blocks].to_h
    return if blocks.blank?

    lines = Captain::ContextFields::APPOINTMENT_BLOCK_DEFINITIONS.filter_map do |definition|
      value = blocks[definition[:key]]
      "#{definition[:title]} (данные): #{value}" if value
    end
    context[:current_context_rule] = [context[:current_context_rule], *lines].compact.join("\n")
  end

  def agent_name
    raise NotImplementedError, "#{self.class} must implement agent_name"
  end

  def template_name
    self.class.name.demodulize.underscore
  end

  def agent_tools
    []  # Default implementation, override if needed
  end

  def filter_agent_tools(tools, read_only_tools: false, suggestion_tools: false)
    return Captain::Runtime::PartTools.filter_read_only(tools) if read_only_tools
    return Captain::Runtime::PartTools.filter(tools) if suggestion_tools

    tools
  end

  def agent_temperature
    nil
  end

  def agent_model
    agent_account = respond_to?(:account) ? account : nil
    Llm::Config.model_for(
      feature: :assistant,
      account: agent_account
    )
  end

  def agent_response_schema
    Captain::ResponseSchema
  end

  # A reply suggestion can also answer "no reply needed" or "a staff member must answer", with a note for the operator.
  def agent_output_schema(suggestion_tools)
    suggestion_tools ? Captain::SuggestionResponseSchema : agent_response_schema
  end

  def prompt_context
    raise NotImplementedError, "#{self.class} must implement prompt_context"
  end

  def default_prompt_runtime_context
    {
      conversation: nil,
      contact: nil,
      deal: nil,
      task: nil,
      appointment: nil,
      communication_thread: nil,
      campaign: {},
      current_context_rule: '',
      runtime_clock: {},
      reply_window: {},
      conversation_visible_fields: [],
      contact_visible_fields: [],
      deal_visible_fields: [],
      task_visible_fields: [],
      appointment_visible_fields: [],
      contact_custom_attribute_labels: {},
      conversation_custom_attribute_labels: {},
      deal_custom_attribute_labels: {},
      task_custom_attribute_labels: {},
      appointment_custom_attribute_labels: {}
    }
  end

  def prompt_context_for_runtime_state(state = {})
    return runtime_prompt_context(state) unless voice_ai_runtime_state?(state)

    Rails.cache.fetch(voice_prompt_context_cache_key(state), expires_in: 2.minutes) { runtime_prompt_context(state) }
  rescue StandardError
    runtime_prompt_context(state)
  end

  # The prompt context of one run. A class whose context has a part that some
  # runs never use (the peer list of a mesh run) narrows it here.
  def runtime_prompt_context(_state = {})
    prompt_context
  end

  def voice_ai_runtime_state?(state)
    state.to_h[:source].to_s == 'voice_ai' || state.to_h['source'].to_s == 'voice_ai'
  end

  def voice_prompt_context_cache_key(state = {})
    [
      'captain',
      'voice_prompt_context',
      state.to_h[:mesh_routing] ? 'mesh' : 'plain',
      self.class.name,
      respond_to?(:id) ? id : nil,
      respond_to?(:cache_key_with_version) ? cache_key_with_version : nil,
      respond_to?(:account_id) ? account_id : nil
    ].compact.join(':')
  end

  def runtime_custom_attribute_label_context(explicit_prompt_context:, prompt_state:)
    label_context =
      if explicit_prompt_context
        scoped_custom_attribute_label_context(prompt_state)
      else
        scoped_custom_attribute_label_context(default_custom_attribute_label_maps)
      end

    default_prompt_runtime_context.slice(
      :contact_custom_attribute_labels,
      :conversation_custom_attribute_labels,
      :deal_custom_attribute_labels,
      :task_custom_attribute_labels,
      :appointment_custom_attribute_labels
    ).merge(label_context)
  end

  def scoped_custom_attribute_label_context(source)
    Captain::ContextFields::SCOPES.each_with_object({}) do |scope, context|
      context[:"#{scope}_custom_attribute_labels"] =
        source[:"#{scope}_custom_attribute_labels"] ||
        source[scope.to_sym] ||
        source[scope.to_s] ||
        {}
    end
  end

  def default_custom_attribute_label_maps
    definitions =
      if respond_to?(:allowed_context_fields)
        allowed_context_fields
      elsif respond_to?(:assistant) && assistant.respond_to?(:allowed_context_fields)
        assistant.allowed_context_fields
      else
        []
      end

    Captain::ContextFields.custom_attribute_label_maps_for_definitions(definitions)
  end

  def time_agent_phase(name)
    started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
  ensure
    duration_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at) * 1000).round
    if duration_ms >= 250
      Rails.logger.info(
        "[CAPTAIN][Timing] record=#{self.class.name} id=#{respond_to?(:id) ? id : nil} " \
        "phase=#{name} duration_ms=#{duration_ms}"
      )
    end
  end
end

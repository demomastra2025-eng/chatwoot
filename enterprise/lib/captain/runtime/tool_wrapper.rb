# frozen_string_literal: true

require 'digest'
require 'json_schemer'

class Captain::Runtime::ToolWrapper
  class InvalidToolArgumentsError < ArgumentError
    attr_reader :missing_arg_keys

    def initialize(message, missing_arg_keys: [])
      @missing_arg_keys = missing_arg_keys
      super(message)
    end
  end

  TOOL_NOT_BOUND_ERROR = 'Tool is not available for the current agent runtime'
  PARALLEL_MUTATING_TOOL_ERROR = 'Only one action tool can run per assistant tool-call batch'
  TECHNICAL_STOP_MESSAGE = 'A technical failure ended this run; staff take over the conversation. Write nothing to the customer.'
  DUPLICATE_FAILED_TOOL_ERROR = 'This exact tool call already failed. Change the arguments or stop retrying it.'
  TOOL_RESULT_CACHE_KEY = :captain_v2_tool_result_cache
  TOOL_FAILURE_CACHE_KEY = :captain_v2_tool_failure_cache
  TOOL_ATTEMPT_COUNTS_KEY = :captain_v2_tool_attempt_counts
  TOOL_REQUEST_COUNTS_KEY = Captain::Runtime::ToolLoopGuard::REQUEST_COUNTS_KEY
  TERMINAL_TOOL_STOP_KEY = Captain::Runtime::ToolLoopGuard::TERMINAL_STOP_KEY
  MUTATING_TOOL_EXECUTIONS_KEY = :captain_v2_mutating_tool_executions
  COMPLETED_ACTIONS_KEY = :captain_v2_completed_actions
  SERVICE_SPECIFIC_SCHEDULING_KEY = :captain_v2_service_specific_scheduling
  NULL_SENTINEL_ARGUMENT_KEYS = {
    'search_conversations' => %i[status priority].freeze
  }.freeze
  NON_SEMANTIC_FAILURE_ARGUMENT_KEYS = {
    'get_channel_health' => %i[limit].freeze,
    'list_campaigns' => %i[limit].freeze,
    'list_captain_knowledge_documents' => %i[limit].freeze,
    'list_captain_knowledge_entries' => %i[limit].freeze,
    'list_captain_scenarios' => %i[limit].freeze,
    'list_channel_templates' => %i[limit].freeze,
    'list_scheduling_resources' => %i[limit].freeze,
    'search_appointments' => %i[limit].freeze,
    'search_articles' => %i[limit].freeze,
    'search_available_slots' => %i[limit].freeze,
    'search_conversations' => %i[limit].freeze,
    'search_deals' => %i[limit].freeze,

    'search_scheduling_resources' => %i[limit].freeze,
    'search_tasks' => %i[limit].freeze
  }.freeze
  TERMINAL_FAILURE_REASONS = %w[duplicate_failed_tool_call handoff_not_authorized mutation_retry_blocked].freeze
  # A reply suggestion changes nothing in the clinic system (an action tool only prepares an approval card), so a repeated call is
  # answered and the agent finishes its draft: these refusals do not stop a suggestion run.
  SUGGESTION_NON_TERMINAL_REASONS = %w[duplicate_failed_tool_call mutation_retry_blocked].freeze
  SUGGESTION_READ_CACHE_KEY = :captain_suggestion_read_result_cache
  # A repeated identical read of a reply suggestion is answered from the first result. One repeat of a call is free; every further
  # one counts against the request limits of the loop guard, so a model stuck on one read still stops after a few requests.
  SUGGESTION_FREE_READ_REPEATS = 1
  # The note of such a repeat. A JSON answer carries it in its own fields, so the answer stays JSON and the excerpt that replaces
  # it later in the history keeps its ids and times (see Captain::Runtime::ToolResultExcerpt); a text answer ends with it.
  REPEATED_READ_KEY = 'repeated_call'
  REPEATED_READ_NOTE_KEY = 'repeated_call_note'
  REPEATED_READ_NOTE = 'Repeated call: the same call already ran in this run and this is its result again. Do not call it again: ' \
                       'finish the draft with the results you have.'
  # A repeat of an action with other arguments in a reply suggestion is a new approval card (nothing ran). A change or a cancellation
  # keeps one card per appointment, and a booking one card per patient, specialist and service: a corrected card replaces the earlier
  # one. Any other card, a booking with another specialist or service too, counts against this many cards of the claim in a run.
  SUGGESTION_CARDS_PER_TOOL = 3
  SUGGESTION_CARD_LIMIT_ERROR = 'NOT prepared: the cards of this action listed in data already wait for the operator in this run, ' \
                                'and these new arguments were not prepared. Do not call the tool again. Finish the draft and mention ' \
                                'only the listed cards.'
  # A turn whose message needs no answer (the router's no_reply_needed: a plain thanks, ok, goodbye or emoji; see
  # Captain::Runtime::TurnDispatcher). Its agent may write a courtesy reply, but an action tool refuses: in the suggestion eval of
  # 26.10 agents booked visits on a closing «Спасибо».
  ACKNOWLEDGEMENT_TURN_KEY = :routing_acknowledgement
  ACKNOWLEDGEMENT_ACTION_ERROR = 'NOT done: the latest patient message only thanks, says ok or says goodbye, so no booking, ' \
                                 'change, cancellation or other action is made for it. Do not call action tools; reply briefly or ' \
                                 'not at all.'
  MAX_IDENTICAL_TOOL_EXECUTIONS = 3
  MAX_TOOL_EXECUTIONS_PER_TOOL = 12
  MAX_TOOL_REQUESTS_PER_TOOL = Captain::Runtime::ToolLoopGuard::MAX_REQUESTS_PER_TOOL
  MAX_TOOL_REQUESTS_PER_RUN = Captain::Runtime::ToolLoopGuard::MAX_REQUESTS_PER_RUN

  def initialize(tool, context_wrapper)
    @tool = tool
    @context_wrapper = context_wrapper
    @name = tool.name
    @description = agent_text_override&.description || tool.description
  end

  def call(args)
    Llm::OutboundIinRedactor.with_static_system_prefix(enabled: false) do
      next call_tool(args) unless mutating_tool?

      @context_wrapper.with_mutating_tool_execution { call_tool(args) }
    end
  end

  def call_tool(args)
    stop = stopped_tool_call(args)
    return stop if stop

    normalized_args = prepare_tool_call(args)
    repeated_read = repeated_read_entry(normalized_args)
    request_stop = requested_tool_stop_result(normalized_args, count: counted_request?(repeated_read))
    return refuse_or_halt(request_stop) if request_stop

    early_result = completed_early_call(normalized_args, repeated_read)
    return early_result if early_result

    attempt_error = register_tool_execution_attempt(normalized_args)
    return refuse_or_halt(attempt_error) if attempt_error

    execute_registered_tool(normalized_args)
  rescue Captain::Conversation::ControlGenerationStaleError
    raise
  rescue InvalidToolArgumentsError => e
    invalid_tool_arguments_result(e)
  rescue StandardError => e
    handle_execution_error(e)
  end
  private :call_tool

  def name
    @name || @tool.name
  end

  def description
    @description || @tool.description
  end

  def parameters
    @tool.parameters
  end

  # The schema the model sees: the tool's own schema with the agent text override applied (short English parameter texts, hidden
  # parameters removed). Arguments are validated against validation_params_schema, which keeps the hidden parameters.
  def params_schema
    @params_schema ||= agent_params_schema(validation_params_schema)
  end

  def provider_params
    params = @tool.respond_to?(:provider_params) ? @tool.provider_params.to_h.deep_symbolize_keys : {}
    strict_mode = provider_strict_mode
    return params if strict_mode.nil?

    params.deep_merge(function: { strict: strict_mode })
  end

  def metadata
    return @tool.send(:metadata) if @tool.respond_to?(:metadata, true)
    return @tool.send(:tool_definition) if @tool.respond_to?(:tool_definition, true)
    return @tool.send(:to_tool_metadata) if @tool.respond_to?(:to_tool_metadata, true)

    {}
  end

  alias tool_definition metadata

  def to_s
    name
  end

  private

  def stopped_tool_call(raw_args = nil)
    Captain::ReplySuggestion::RunControl.checkpoint!(:tool)
    ensure_response_run_current!
    if context_wrapper_context[:pending_response_cancellation] || context_wrapper_context[:technical_failure]
      return RubyLLM::Tool::Halt.new('Control has been transferred; remaining calls in this batch were not executed.')
    end
    return unless context_wrapper_context[:pending_human_handoff]
    return if allowed_after_handoff_tool?

    existing_stop = existing_terminal_tool_stop_result
    return halt_completed_result(existing_stop) if existing_stop.present?

    limit_stop = register_post_handoff_skipped_call(raw_args)
    return refuse_or_halt(limit_stop) if limit_stop

    Captain::ToolResult.render(
      Captain::ToolResult.success(
        message: 'Control has been transferred; remaining calls in this batch were not executed.',
        data: { status: 'skipped_after_handoff' }
      )
    )
  end

  def register_post_handoff_skipped_call(raw_args)
    raw_hash = safe_raw_args_hash(raw_args)
    signature = tool_result_cache_digest(raw_hash)
    guard = Captain::Runtime::ToolLoopGuard.new(@context_wrapper, @tool.name, coordination: false)
    guard.register_request(signature: signature) || register_skipped_handoff_attempt(signature)
  end

  def register_skipped_handoff_attempt(signature)
    @context_wrapper.tool_loop_guard_mutex.synchronize do
      attempt_key = mutation_execution_key
      counts = tool_attempt_counts.fetch(attempt_key) { { total: 0, by_signature: {} } }
      signature_count = counts[:by_signature].fetch(signature, 0)
      if counts[:total] >= MAX_TOOL_EXECUTIONS_PER_TOOL || signature_count >= MAX_IDENTICAL_TOOL_EXECUTIONS
        next tool_attempt_limit_result(counts, signature_count)
      end

      counts[:total] += 1
      counts[:by_signature][signature] = signature_count + 1
      tool_attempt_counts[attempt_key] = counts
      nil
    end
  end

  def safe_raw_args_hash(raw_args)
    return {} unless raw_args.respond_to?(:to_h)

    converted = raw_args.to_h
    converted.is_a?(Hash) ? converted : {}
  rescue StandardError
    {}
  end

  def prepare_tool_call(args)
    @operation_scope = Captain::Runtime::OperationScope.operation(context_wrapper_context) if context_wrapper_context[:agent_session]
    @operation_target = nil
    normalized_args = normalize_args(args)
    @operation_target = Captain::Runtime::OperationTarget.of(@tool.name, normalized_args)
    normalized_args
  end

  def completed_early_call(normalized_args, repeated_read)
    early_result = early_tool_result(normalized_args)
    return complete_and_halt(early_result) if terminal_early_result?(early_result)
    return complete_and_render(early_result) if early_result

    complete_repeated_read(repeated_read) if repeated_read
  end

  def ensure_response_run_current!
    state = @context_wrapper.context[:state] || {}
    fence = state[:captain_response_fence] || state['captain_response_fence']
    return if fence.blank?

    assistant_id = state[:assistant_id] || state['assistant_id']
    assistant = Captain::Assistant.find_by(id: assistant_id)
    Captain::Conversation::RunFenceService.new(assistant: assistant, state: state).ensure_current!
  end

  def execute_registered_tool(normalized_args)
    @operation_guard = Captain::Runtime::OperationGuard.new(context_wrapper_context, @tool, normalized_args, scope: @operation_scope)
    existing = @operation_guard.reserve
    return complete_and_halt(existing) if terminal_early_result?(existing)
    return complete_and_render(existing) if existing

    tool_context = Captain::Runtime::ToolContext.new(run_context: @context_wrapper)
    @context_wrapper.callback_manager.emit_tool_start(@tool.name, normalized_args, @context_wrapper)
    track_mutating_tool_execution(normalized_args)
    execute_tool(tool_context, normalized_args)
  end

  # An exception of a tool (or of the code around it) is an internal failure: the run ends and staff take over.
  def handle_execution_error(error)
    failure = Captain::ToolResult.failure(error: error, retryable: false, audit: { failure_metadata: Captain::ToolResult.exception_metadata(error) })
    record_mutating_tool_result(failure)
    Captain::OutcomeFacts.record_tool(context_wrapper_context, @tool.name, failure)
    register_technical_failure('tool' => Captain::Runtime::ToolFailure.canonical_name(@tool.name), 'kind' => Captain::Runtime::ToolFailure::TECHNICAL,
                               'reason' => 'exception', 'error_class' => error.class.name)
    @context_wrapper.callback_manager.emit_tool_complete(
      @tool.name,
      failure,
      @context_wrapper
    )
    raise error
  end

  def early_tool_result(normalized_args)
    pre_execution_error(normalized_args) ||
      reserve_mutating_tool_call(normalized_args) ||
      repeated_failed_tool_result(normalized_args) ||
      cached_mutating_tool_result(normalized_args) ||
      repeated_mutating_tool_result(normalized_args)
  end

  def reserve_mutating_tool_call(normalized_args)
    return unless mutating_tool? && current_tool_batch_id.present?

    @context_wrapper.mutating_tool_guard.synchronize do
      error = parallel_mutating_tool_error
      next error if error

      remember_mutating_tool_call(normalized_args)
      nil
    end
  end

  def execute_tool(tool_context, normalized_args)
    result = if mutating_tool? && Captain::Runtime::Runner.reply_suggestion?(tool_context&.context)
               intercept_for_approval(tool_context, normalized_args)
             else
               Captain::Playground::ExecutionBoundary.execute(@tool, tool_context, normalized_args) do
                 if mutating_tool?
                   Captain::RolloutRuntime.with_tool_boundary(context_wrapper_context) { @tool.execute(tool_context, **normalized_args) }
                 else
                   @tool.execute(tool_context, **normalized_args)
                 end
               end
             end
    result_error = tool_safety_error_for(:tool_results, safety_checked_result(result))
    final_result = result_error || result
    @operation_guard&.finish(final_result) unless halt_result?(final_result)
    cache_successful_mutating_tool_result(normalized_args, final_result)
    cache_suggestion_read_result(normalized_args, final_result)
    cache_non_retryable_failure(normalized_args, final_result)
    record_mutating_tool_result(final_result)
    record_completed_action(final_result)
    Captain::OutcomeFacts.record_tool(context_wrapper_context, @tool.name, final_result) unless halt_result?(final_result)
    @context_wrapper.callback_manager.emit_tool_complete(@tool.name, final_result, @context_wrapper)
    return final_result if halt_result?(final_result)

    technical_stop = technical_failure_halt(final_result)
    return technical_stop if technical_stop
    return halt_completed_result(final_result) if terminal_failure_result?(final_result)

    Captain::ToolResult.render(final_result)
  end

  # A technical failure of a tool (the provider rejected the call or did not answer, a timeout, an unknown outcome; see
  # ToolFailure) ends the run at once. The customer gets no text about it: the conversation goes to staff, who are told what
  # failed. A business outcome (a taken slot, a patient who was not found, an argument to fix) is rendered to the agent as before.
  def technical_failure_halt(result)
    return unless reportable_failure_tool? && Captain::Runtime::ToolFailure.technical?(result)

    register_technical_failure(Captain::Runtime::ToolFailure.summary(@tool.name, result))
    RubyLLM::Tool::Halt.new(TECHNICAL_STOP_MESSAGE)
  end

  # The names of the actions this run has performed (a successful write that is not an annotation): staff are told which of them
  # came before a failure.
  def record_completed_action(result)
    return if Captain::Runtime::Runner.reply_suggestion?(context_wrapper_context)
    return unless domain_mutating_tool? && reportable_failure_tool? && !halt_result?(result)
    return if Captain::Runtime::ToolFailure.annotation_tool?(@tool.name) || Captain::Runtime::ToolFailure.failure?(result)

    (context_wrapper_context[COMPLETED_ACTIONS_KEY] ||= []) << Captain::Runtime::ToolFailure.canonical_name(@tool.name)
  end

  # The first failure of a run is the one that is reported. The record holds names and codes only, never arguments or messages.
  def register_technical_failure(summary)
    return unless reportable_failure_tool?
    return if context_wrapper_context[:technical_failure].present?

    context_wrapper_context[:technical_failure] = summary.merge('mutating' => mutating_tool?)
    Captain::Runtime::CoordinationEvents.technical_failure(context: context_wrapper_context, failure: context_wrapper_context[:technical_failure])
  end

  # The tools that move the conversation (the human handoff, the resolution, a cancelled reply) are not business tools: what they
  # report is not a failure of the work for the customer. A Playground run has no
  # customer and no staff to hand over to: the failures of its simulated tools are scenario outcomes that the person who tests
  # sees as they are.
  def reportable_failure_tool?
    !terminal_control_tool? && !@tool.is_a?(Captain::Tools::CancelResponseTool) &&
      context_wrapper_context[:playground_session].nil?
  end

  def invalid_tool_arguments_result(error)
    normalized_args = {}
    request_stop = requested_tool_stop_result(normalized_args)
    return refuse_or_halt(request_stop) if request_stop

    complete_and_render(
      Captain::ToolResult.failure(
        error: error.message,
        retryable: false,
        audit: { failure_stage: 'tool_arguments',
                 failure_metadata: Captain::ToolResult.failure_metadata(code: 'invalid_tool_arguments', missing_arg_keys: error.missing_arg_keys),
                 failure_reason: 'invalid_tool_arguments' }
      )
    )
  end

  def normalize_args(args)
    return {} if args.nil?

    raise InvalidToolArgumentsError, 'Tool arguments must be an object' unless args.respond_to?(:to_h)

    raw_args = args.to_h
    raise InvalidToolArgumentsError, 'Tool arguments must be an object' unless raw_args.is_a?(Hash)

    normalized = raw_args.deep_symbolize_keys
    normalized = normalized_tool_call_envelope(normalized)

    normalized = unwrap_nested_tool_call_envelopes(normalized)
    normalized = omit_null_sentinel_arguments(normalized)
    normalized = omit_hidden_arguments(normalized)
    normalized = normalize_tool_specific_arguments(normalized)
    validate_normalized_args!(normalized)
    normalized
  rescue InvalidToolArgumentsError
    raise
  rescue StandardError => e
    raise InvalidToolArgumentsError, "Tool arguments are invalid: #{e.message}"
  end

  def normalized_tool_call_envelope(args)
    return args unless args[:name].present? && args.key?(:parameters)
    raise InvalidToolArgumentsError, 'Tool call parameters must be an object' unless args[:parameters].is_a?(Hash)

    args[:parameters].deep_symbolize_keys
  end

  def unwrap_nested_tool_call_envelopes(args)
    args.each_with_object({}) do |(key, value), normalized|
      normalized[key] = nested_tool_call_parameter_value(key, value)
    end
  end

  def nested_tool_call_parameter_value(key, value)
    return value unless value.is_a?(Hash)

    parameters = value.with_indifferent_access[:parameters]
    return value unless parameters.is_a?(Hash)

    parameters.with_indifferent_access.fetch(key, value)
  end

  def omit_null_sentinel_arguments(args)
    keys = NULL_SENTINEL_ARGUMENT_KEYS.fetch(@tool.name.to_s, [])
    args.except(*keys.select { |key| null_sentinel?(args[key]) })
  end

  def normalize_tool_specific_arguments(args)
    return args unless @tool.respond_to?(:normalize_runtime_arguments)

    @tool.normalize_runtime_arguments(args, context: context_wrapper_context)
  end

  def null_sentinel?(value)
    value.is_a?(String) && %w[nil null undefined].include?(value.strip.downcase)
  end

  def raw_params_schema
    @tool.respond_to?(:params_schema) ? @tool.params_schema : nil
  end

  def validation_params_schema
    @validation_params_schema ||= schema_with_positive_id_constraints(raw_params_schema)
  end

  # Short English tool texts of the customer-facing agent runtime (config/captain/agent_tool_texts.yml). Only the built-in
  # registry tools take them: a custom HTTP tool, an MCP tool or a skill script keeps the text its author wrote, whatever its
  # name is.
  def agent_text_override
    return @agent_text_override if defined?(@agent_text_override)

    @agent_text_override = built_in_registry_tool? ? Captain::Runtime::AgentToolTexts.for_tool(@name) : nil
  end

  def built_in_registry_tool?
    return true if @tool.is_a?(Captain::Tools::Agent::AccountToolAdapter)

    @tool.is_a?(Captain::Tools::BasePublicTool) &&
      !@tool.is_a?(Captain::Tools::McpTool) && !@tool.is_a?(Captain::Tools::SkillScriptTool)
  end

  def agent_params_schema(schema)
    override = agent_text_override
    return schema if override.nil? || !schema.is_a?(Hash)

    result = schema.deep_dup
    properties = result['properties']
    return result unless properties.is_a?(Hash)

    override.params.each do |param_name, text|
      properties[param_name]['description'] = text if properties[param_name].is_a?(Hash)
    end
    hidden = override.hidden_params
    properties.except!(*hidden)
    result['required'] = Array(result['required']).map(&:to_s) - hidden if result.key?('required')
    result
  end

  def omit_hidden_arguments(args)
    hidden = agent_text_override&.hidden_params
    return args if hidden.blank?

    args.except(*hidden.map(&:to_sym))
  end

  def schema_with_positive_id_constraints(schema)
    return schema unless schema.is_a?(Hash)

    normalized = schema.deep_stringify_keys.deep_dup
    normalized.delete('strict')
    required_names = Array(normalized['required']).map(&:to_s)
    normalized.fetch('properties', {}).each do |name, property_schema|
      normalize_property_schema!(name, property_schema, required_names)
    end
    normalized
  end

  # An omitted optional value, an unverified id and the other global argument rules are stated once in the system prompt; the
  # schema only carries the shape: a null is accepted for an optional value and an id is at least 1.
  def normalize_property_schema!(name, property_schema, required_names)
    allow_explicit_null!(property_schema) unless required_names.include?(name.to_s)
    if positive_id_schema?(name, property_schema)
      constrain_reference_schema!(property_schema)
    elsif id_array_schema?(name, property_schema)
      item_schema = property_schema['items']
      constrain_reference_schema!(item_schema) if Array(item_schema['type']).intersect?(%w[integer number])
    end
  end

  def constrain_reference_schema!(schema)
    unless playground_session
      schema['minimum'] = [schema['minimum'].to_i, 1].max
      return
    end

    # Keep the production tool shape and integer type. Only a server-bound
    # Playground can additionally use negative references, checked before call.
    schema.delete('minimum')
    schema['anyOf'] = [{ 'minimum' => 1 }, { 'maximum' => -1 }]
  end

  def playground_session
    session = context_wrapper_context[:playground_session]
    return unless session.is_a?(Captain::Playground::Session)

    session.assert_context!(context_wrapper_context[:state])
    session
  end

  def allow_explicit_null!(property_schema)
    property_types = Array(property_schema['type']).map(&:to_s)
    return if property_types.empty?

    property_schema['type'] = (property_types | ['null'])
  end

  def provider_strict_mode
    schema = raw_params_schema
    return unless schema.is_a?(Hash)

    normalized = schema.deep_stringify_keys
    return unless normalized.key?('strict')

    required_names = Array(normalized['required']).map(&:to_s)
    optional_names = normalized.fetch('properties', {}).keys.map(&:to_s) - required_names
    return false if optional_names.any?

    ActiveModel::Type::Boolean.new.cast(normalized['strict'])
  end

  def positive_id_schema?(name, property_schema)
    return false unless name.to_s.end_with?('_id')
    return false unless property_schema.is_a?(Hash)

    Array(property_schema['type']).intersect?(%w[integer number])
  end

  def id_array_schema?(name, property_schema)
    return false unless name.to_s.end_with?('_ids')
    return false unless property_schema.is_a?(Hash) && property_schema['items'].is_a?(Hash)

    Array(property_schema['type']).include?('array')
  end

  def validate_normalized_args!(args)
    playground_session&.namespace&.decode(args)
    schema = validation_params_schema
    return unless schema.is_a?(Hash)

    error = JSONSchemer.schema(schema).validate(args.deep_stringify_keys).first
    return if error.blank?

    pointer = error['data_pointer'].presence || '/'
    error_type = error['type'].presence || 'schema violation'
    raise InvalidToolArgumentsError.new("Invalid tool arguments at #{pointer}: #{error_type}#{allowed_values_note(error)}",
                                        missing_arg_keys: missing_argument_keys(schema, args))
  end

  def missing_argument_keys(schema, args)
    Array(schema['required']) - args.keys.map(&:to_s)
  end

  # A value outside an enum is told with the values the schema allows, so that the model can correct the call.
  def allowed_values_note(error)
    allowed = error['schema'].is_a?(Hash) ? error['schema']['enum'] : nil
    allowed.is_a?(Array) && error['type'] == 'enum' ? " (allowed: #{allowed.first(12).map(&:to_s).join(', ')})" : ''
  end

  # An agent's own actions (booking, rescheduling, card updates, the human handoff). The owner of a council part acts with its own
  # tools in the same way, so nothing here looks at the part.
  def pre_execution_error(normalized_args)
    bound_tool_error_for_current_agent ||
      acknowledgement_action_error ||
      tool_safety_error_for(:tool_arguments, normalized_args) ||
      scheduling_context_error(normalized_args) ||
      unsearched_slot_error(normalized_args)
  end

  # A booking or a move that a reply suggestion prepares starts at a time that the slot search of the run returned for that specialist
  # (Captain::ReplySuggestion::SlotSearchGuard). It is refused here, before the call is claimed or its failure remembered, so that
  # the same call after the search the answer names is prepared as usual.
  def unsearched_slot_error(normalized_args)
    return unless mutating_tool? && reply_suggestion_run? && slot_search_available?

    Captain::ReplySuggestion::SlotSearchGuard.refusal(
      tool_name: Captain::Runtime::ToolFailure.canonical_name(@tool.name), arguments: normalized_args, context: context_wrapper_context
    )
  end

  # An agent that has no slot search cannot search first: its bookings are not held to a search.
  def slot_search_available?
    return true unless enforce_bound_tools?

    bound_tool_ids_for_current_agent.any? do |tool_id|
      Captain::Runtime::ToolFailure.canonical_name(tool_id) == Captain::ReplySuggestion::SearchedSlots::SEARCH_TOOL
    end
  end

  # An action on a turn the router found needs no answer: refused and shown to the agent, the run goes on (ACKNOWLEDGEMENT_TURN_KEY).
  # The tools that move the conversation (the human handoff, the resolution) are not actions of the clinic system and stay as they are.
  def acknowledgement_action_error
    return unless mutating_tool? && !terminal_control_tool? && context_wrapper_context[ACKNOWLEDGEMENT_TURN_KEY] == true

    Captain::ToolResult.failure(
      error: ACKNOWLEDGEMENT_ACTION_ERROR, data: { status: 'not_done' }, retryable: false,
      audit: { failure_stage: 'tool_arguments', failure_reason: 'acknowledgement_turn', tool_name: canonical_tool_name,
               provider_call_blocked: true, mutation_executed: false,
               failure_metadata: Captain::ToolResult.failure_metadata(code: 'acknowledgement_turn') }
    )
  end

  def scheduling_context_error(normalized_args)
    return remember_booking_search_service_context(normalized_args) if canonical_tool_name == 'search_booking_options'
    return unless canonical_tool_name == 'search_available_slots'

    @context_wrapper.tool_loop_guard_mutex.synchronize do
      return remember_service_specific_scheduling! if positive_service_id?(normalized_args[:service_id])

      publish_generic_after_service_specific_attempt if service_specific_scheduling?
      nil
    end
  end

  # Remember service-specific searches for audit context. Later generic searches still run.
  def remember_booking_search_service_context(normalized_args)
    remember_service_specific_scheduling! if normalized_args[:services].present?
    nil
  end

  def positive_service_id?(value)
    return true if value.present? && value.to_i.positive?
    return false unless value.present? && value.to_i.negative? && playground_session

    local_id = playground_session.namespace.decode({ service_id: value }).fetch(:service_id)
    playground_session.scenario.data['services'].any? { |item| item['id'] == local_id && item['active'] }
  end

  def remember_service_specific_scheduling!
    context_wrapper_context[SERVICE_SPECIFIC_SCHEDULING_KEY] = true
    nil
  end

  def service_specific_scheduling?
    ActiveModel::Type::Boolean.new.cast(context_wrapper_context[SERVICE_SPECIFIC_SCHEDULING_KEY])
  end

  def canonical_tool_name
    name = @tool.name.to_s
    %w[search_available_slots search_booking_options search_scheduling_resources search_scheduling_services].find do |candidate|
      name == candidate || name.end_with?("__#{candidate}") || name.end_with?(":#{candidate}")
    end || name
  end

  def publish_generic_after_service_specific_attempt
    state = context_wrapper_context[:state].to_h.with_indifferent_access
    Llm::EventBus.publish(
      'captain.generic_after_service_specific_attempt',
      feature: 'assistant',
      runtime_mode: 'captain_runtime',
      account_id: state[:account_id],
      conversation_id: state.dig(:conversation, :id),
      tool_name: canonical_tool_name,
      enforced: false,
      provider_call_blocked: false
    )
  rescue StandardError => e
    Rails.logger.warn("[CAPTAIN][ToolWrapper] Failed to publish scheduling context event: #{e.class}: #{e.message}")
  end

  def complete_and_render(result)
    Captain::OutcomeFacts.record_tool(context_wrapper_context, @tool.name, result)
    @context_wrapper.callback_manager.emit_tool_complete(@tool.name, result, @context_wrapper)
    Captain::ToolResult.render(result)
  end

  # A refusal of the loop guard (a request budget, the attempt limit) ends the tool loop: the run takes no further step, and in a
  # reply suggestion a second call without tools has to write the draft (AgentRunnerService#finalization_only_retry_response). A
  # model that asks for more calls in one step than a budget allows must still be able to answer, so the first refusal of a reply
  # suggestion is only the result of its call: the model sees it, the calls after it run as usual, and the model writes the draft in
  # its next step, in the same chat. A refusal in a later step, or after the loop already ended, ends the run (ToolLoopGuard#first_strike?).
  def refuse_or_halt(result)
    if reply_suggestion_run? && !terminal_tool_stop? && tool_loop_guard.first_strike?(current_tool_batch_id)
      return complete_and_render(Captain::ToolResult.normalize(result, retryable: false))
    end

    complete_and_halt(result)
  end

  def complete_and_halt(result)
    normalized_result = Captain::ToolResult.normalize(result, retryable: false)
    Captain::OutcomeFacts.record_tool(context_wrapper_context, @tool.name, normalized_result)
    @context_wrapper.callback_manager.emit_tool_complete(@tool.name, normalized_result, @context_wrapper)
    halt_completed_result(normalized_result)
  end

  def halt_completed_result(result)
    normalized_result = Captain::ToolResult.normalize(result, retryable: false)
    remember_terminal_tool_stop(normalized_result)
    RubyLLM::Tool::Halt.new(Captain::ToolResult.render(normalized_result))
  end

  def emit_tool_requested(normalized_args)
    @context_wrapper.callback_manager.emit_tool_requested(@tool.name, normalized_args, @context_wrapper)
  end

  # count: false for the free repeat of a read of a reply suggestion (see counted_request?).
  def requested_tool_stop_result(normalized_args, count: true)
    emit_tool_requested(normalized_args)
    request_error = register_tool_request(normalized_args) if count

    existing_terminal_tool_stop_result || request_error
  end

  def terminal_early_result?(result)
    terminal_failure_result?(result)
  end

  def terminal_failure_result?(result)
    return false if result.blank? || halt_result?(result)

    failure_reason = Captain::ToolResult.normalize(result).dig(:audit, :failure_reason).to_s
    return false if failure_reason.in?(SUGGESTION_NON_TERMINAL_REASONS) && reply_suggestion_run?

    failure_reason.in?(TERMINAL_FAILURE_REASONS)
  end

  def reply_suggestion_run?
    Captain::Runtime::Runner.reply_suggestion?(context_wrapper_context)
  end

  # A reply suggestion changes nothing in the clinic system, so within its run the same read with the same arguments has the same
  # answer: a repeat (a slot search the model asks again) gets the first result without another provider call. A live run reads
  # again, because its own actions change the data. The checks before a call (the bound tools, the scheduling guard) run first.
  def repeated_read_entry(normalized_args)
    return unless suggestion_read_cache?

    suggestion_read_cache[tool_result_cache_digest(normalized_args)]
  end

  # Whether the call is a request of the loop guard (6 per tool, 16 per run). Every call is, except the first repeat of a read of a
  # reply suggestion: a model that keeps asking the same thing (answered from the cache or refused by a check) still stops and
  # writes its draft.
  def counted_request?(repeated_read)
    return true if repeated_read.nil?

    @context_wrapper.tool_loop_guard_mutex.synchronize do
      repeated_read[:repeats] = repeated_read[:repeats].to_i + 1
      repeated_read[:repeats] > SUGGESTION_FREE_READ_REPEATS
    end
  end

  # The first result again, with a note that tells the model it already has it.
  def complete_repeated_read(entry)
    with_repeated_read_note(complete_and_render(entry[:result].deep_dup))
  end

  # A JSON object gets the note as its first fields, a JSON list goes under `result` next to them, and a text ends with the note.
  def with_repeated_read_note(rendered)
    data = JSON.parse(rendered) if rendered.lstrip.start_with?('{', '[')
    note = { REPEATED_READ_KEY => true, REPEATED_READ_NOTE_KEY => REPEATED_READ_NOTE }
    return JSON.generate(note.merge(data.except(*note.keys))) if data.is_a?(Hash)
    return JSON.generate(note.merge('result' => data)) if data.is_a?(Array)

    "#{rendered}\n#{REPEATED_READ_NOTE}"
  rescue JSON::ParserError
    "#{rendered}\n#{REPEATED_READ_NOTE}"
  end

  def cache_suggestion_read_result(normalized_args, result)
    return unless suggestion_read_cache?
    return unless result.is_a?(String) || result.is_a?(Hash)
    return if Captain::ToolResult.error?(result)

    # The tool name: the check of the times a draft offers reads the scheduling results of the run (ReplySuggestion::DraftTimes).
    suggestion_read_cache[tool_result_cache_digest(normalized_args)] = {
      result: result.deep_dup, tool: Captain::Runtime::ToolFailure.canonical_name(@tool.name)
    }
  rescue StandardError
    nil
  end

  def suggestion_read_cache?
    !mutating_tool? && !terminal_control_tool? && reply_suggestion_run?
  end

  def suggestion_read_cache
    context_wrapper_context[SUGGESTION_READ_CACHE_KEY] ||= {}
  end

  def terminal_tool_stop?
    existing_terminal_tool_stop_result.present?
  end

  def existing_terminal_tool_stop_result
    tool_loop_guard.terminal_result
  end

  def remember_terminal_tool_stop(result)
    tool_loop_guard.stop!(result)
  end

  def bound_tool_error_for_current_agent
    return nil unless enforce_bound_tools?

    bound_ids = bound_tool_ids_for_current_agent
    return nil if bound_ids.include?(@tool.name.to_s)

    Captain::ToolResult.failure(
      error: TOOL_NOT_BOUND_ERROR, retryable: false,
      audit: { failure_stage: 'tool_execution', failure_metadata: Captain::ToolResult.failure_metadata(code: 'tool_not_bound'),
               failure_reason: 'tool_not_bound', mutation_executed: false }
    )
  end

  def enforce_bound_tools?
    context = @context_wrapper.context
    ActiveModel::Type::Boolean.new.cast(context[:captain_v2_bound_tool_gate] || context['captain_v2_bound_tool_gate']) ||
      context.key?(:captain_v2_bound_tool_ids_by_agent) ||
      context.key?('captain_v2_bound_tool_ids_by_agent') ||
      context.key?(:captain_v2_bound_tool_ids) ||
      context.key?('captain_v2_bound_tool_ids')
  end

  def bound_tool_ids_for_current_agent
    context = @context_wrapper.context
    by_agent = bound_tool_ids_by_agent
    current_agent = context[:current_agent] || context['current_agent']
    return normalize_bound_tool_ids(by_agent[current_agent.to_s]) if current_agent.present? && by_agent.key?(current_agent.to_s)
    return [] if current_agent.present? && by_agent.present?

    normalize_bound_tool_ids(context[:captain_v2_bound_tool_ids] || context['captain_v2_bound_tool_ids'])
  end

  def bound_tool_ids_by_agent
    (context_wrapper_context[:captain_v2_bound_tool_ids_by_agent] ||
      context_wrapper_context['captain_v2_bound_tool_ids_by_agent'] ||
      {}).with_indifferent_access
  end

  def normalize_bound_tool_ids(bound_ids)
    Array(bound_ids).filter_map { |tool_id| tool_id.to_s.presence }
  end

  def context_wrapper_context
    @context_wrapper.context
  end

  def cached_mutating_tool_result(normalized_args)
    return unless cache_mutating_tool_results?

    cached_entry = tool_result_cache[tool_result_cache_digest(normalized_args)]
    return unless cached_entry.respond_to?(:[])

    result = cached_entry[:result] || cached_entry['result']
    return unless result.respond_to?(:to_h)

    cached_normalized = result.to_h.deep_symbolize_keys
    cached_normalized[:audit] = cached_normalized.fetch(:audit, {}).to_h.merge(cached_result_reused: true)
    cached_normalized
  rescue StandardError
    nil
  end

  def cache_successful_mutating_tool_result(normalized_args, result)
    return unless cache_mutating_tool_results?
    return if halt_result?(result)

    normalized_result = Captain::ToolResult.normalize(result)
    return if Captain::ToolResult.error?(normalized_result)

    tool_result_cache[tool_result_cache_digest(normalized_args)] = {
      tool_name: @tool.name.to_s,
      arguments: normalized_args.deep_dup,
      result: normalized_result.deep_dup,
      stored_at: Time.current.iso8601
    }
  rescue StandardError
    nil
  end

  def repeated_failed_tool_result(normalized_args)
    cached_entry = tool_failure_cache[semantic_tool_call_digest(normalized_args)]
    return if cached_entry.blank?

    Captain::ToolResult.failure(
      error: DUPLICATE_FAILED_TOOL_ERROR,
      retryable: false,
      audit: {
        failure_stage: 'tool_execution',
        failure_metadata: Captain::ToolResult.failure_metadata(code: 'duplicate_failed_tool_call'), failure_reason: 'duplicate_failed_tool_call',
        original_error: cached_entry[:error] || cached_entry['error']
      }.compact
    )
  end

  def cache_non_retryable_failure(normalized_args, result)
    normalized_result = Captain::ToolResult.normalize(result)
    return unless Captain::ToolResult.error?(normalized_result)
    return if normalized_result[:retryable]

    tool_failure_cache[semantic_tool_call_digest(normalized_args)] = {
      error: normalized_result[:error],
      stored_at: Time.current.iso8601
    }
  rescue StandardError
    nil
  end

  def tool_result_cache
    context_wrapper_context[TOOL_RESULT_CACHE_KEY] ||= {}
  end

  def tool_failure_cache
    context_wrapper_context[TOOL_FAILURE_CACHE_KEY] ||= {}
  end

  def register_tool_execution_attempt(normalized_args)
    attempt_key = mutation_execution_key
    counts = tool_attempt_counts.fetch(attempt_key) { { total: 0, by_signature: {} } }
    signature = tool_result_cache_digest(normalized_args)
    signature_count = counts[:by_signature].fetch(signature, 0)
    max_total = annotation_or_control_tool? ? Captain::Runtime::ToolLoopGuard::MAX_COORDINATION_REQUESTS : MAX_TOOL_EXECUTIONS_PER_TOOL
    return tool_attempt_limit_result(counts, signature_count) if counts[:total] >= max_total ||
                                                                 signature_count >= MAX_IDENTICAL_TOOL_EXECUTIONS

    counts[:total] += 1
    counts[:by_signature][signature] = signature_count + 1
    tool_attempt_counts[attempt_key] = counts
    nil
  end

  def tool_attempt_limit_result(counts, signature_count)
    Captain::ToolResult.failure(
      error: 'Tool execution attempt limit reached. Change the arguments or stop calling this tool.',
      retryable: false,
      audit: {
        failure_stage: 'tool_execution',
        failure_metadata: Captain::ToolResult.failure_metadata(code: 'tool_attempt_limit'), failure_reason: 'tool_attempt_limit',
        total_attempts: counts[:total],
        identical_attempts: signature_count
      }
    )
  end

  def tool_attempt_counts
    context_wrapper_context[TOOL_ATTEMPT_COUNTS_KEY] ||= {}
  end

  def register_tool_request(normalized_args)
    tool_loop_guard.register_request(signature: tool_result_cache_digest(normalized_args))
  end

  def tool_loop_guard
    Captain::Runtime::ToolLoopGuard.new(@context_wrapper, @tool.name, coordination: annotation_or_control_tool?)
  end

  def repeated_mutating_tool_result(normalized_args)
    return unless domain_mutating_tool?

    entry = mutating_tool_executions[mutation_claim_key]
    return if entry.blank?
    return suggestion_card_repeat_result(entry) if reply_suggestion_run? && suggestion_cards(entry).any?
    return if mutation_retry_allowed?(entry, normalized_args)

    Captain::ToolResult.failure(
      error: 'This action tool already ran in the current assistant run. Do not retry it with alternate arguments.',
      retryable: false,
      audit: { failure_stage: 'tool_execution', failure_metadata: Captain::ToolResult.failure_metadata(code: 'mutation_retry_blocked'),
               failure_reason: 'mutation_retry_blocked' }
    )
  end

  # A reply suggestion runs nothing before the operator allows it, so the same action with other arguments (an identical repeat is
  # answered from the cache before this) is a new card: a change or a cancellation of an appointment replaces the claim's card
  # (another time or reason for the same appointment), a booking at a corrected date or time replaces the card of the same specialist
  # and service (the approval service finds it), and the claim keeps up to SUGGESTION_CARDS_PER_TOOL cards (a booking of the same
  # person with another specialist or service, a second task, another field of the contact). Past that the call is answered with the
  # cards that wait, and nothing new is prepared. nil: prepare it.
  def suggestion_card_repeat_result(entry)
    return if card_replacing_tool?

    cards = suggestion_cards(entry)
    return if cards.size < SUGGESTION_CARDS_PER_TOOL

    Captain::ToolResult.failure(
      error: SUGGESTION_CARD_LIMIT_ERROR,
      data: { status: 'not_prepared', waiting_cards: waiting_suggestion_cards(cards) },
      retryable: false,
      audit: { failure_stage: 'tool_execution', failure_metadata: Captain::ToolResult.failure_metadata(code: 'suggestion_card_limit'),
               failure_reason: 'suggestion_card_limit', mutation_executed: false }
    )
  end

  # The approval cards this claim prepared in the run, as { action_id:, digest: } (digest: the key of the cached result of the call).
  def suggestion_cards(entry)
    Array(entry.to_h[:suggestion_cards])
  end

  # The cards of the claim as the run lists them (title, summary, details), never another target's card or a card kept from an
  # earlier suggestion.
  def waiting_suggestion_cards(cards)
    ids = cards.map { |card| card[:action_id].to_s }
    Array(context_wrapper_context[Captain::ReplySuggestion::ActionApprovalService::CONTEXT_KEY]).filter_map do |item|
      card = item.to_h.stringify_keys
      card.slice('action_id', 'title', 'description', 'details') if ids.include?(card['action_id'].to_s)
    end
  end

  # In a reply suggestion an action tool prepares an approval card for the operator instead of running. A new card of a change or a
  # cancellation replaces the cards of the same appointment (the same claim): the approval service withdraws them once the new card
  # exists. A booking replaces the card of the same patient, specialist and service, which the approval service finds itself (it
  # knows the specialist and the service the booking resolves to, and the kept cards of earlier suggestions); a booking with another
  # specialist or service is a card of its own, and an identical booking reuses its card.
  def intercept_for_approval(tool_context, normalized_args)
    @replaced_card_ids = card_replacing_tool? ? suggestion_cards(mutating_tool_executions[mutation_claim_key]).pluck(:action_id).map(&:to_s) : []
    can_detokenize = built_in_registry_tool? && Llm::IinTokenVault.detokenizable_tool?(@tool)
    approval_args = can_detokenize ? Llm::PiiSessionPseudonymizer.unmask_deep(Llm::IinTokenVault.detokenize_deep(normalized_args)) : normalized_args
    raw_card = Captain::ReplySuggestion::ActionApprovalService.intercept(
      tool: @tool, tool_context: tool_context, arguments: approval_args, replaces: @replaced_card_ids
    )
    Llm::OutboundIinRedactor.redact_payload(raw_card)
  end

  # A change or a cancellation of an appointment: one appointment takes one change, so its new card replaces the claim's cards.
  def card_replacing_tool?
    Captain::Runtime::OperationTarget::APPOINTMENT_TOOLS.include?(Captain::Runtime::ToolFailure.canonical_name(@tool.name))
  end

  # Keeps the card a reply suggestion prepared on its claim, and drops the cards it replaced (the ones the call named, and the ones
  # the approval service withdrew, see SUPERSEDED_CONTEXT_KEY) with their cached results, so an identical repeat of a replaced call
  # prepares its card again instead of answering with a withdrawn one.
  def record_suggestion_card(entry, result)
    action_id = pending_card_id(result) if reply_suggestion_run?
    return if action_id.blank?

    withdrawn = Array(@replaced_card_ids) + superseded_card_ids
    cards = suggestion_cards(entry).reject { |card| card[:action_id].to_s == action_id }
    replaced, kept = cards.partition { |card| withdrawn.include?(card[:action_id].to_s) }
    replaced.each { |card| tool_result_cache.delete(card[:digest]) }
    entry[:suggestion_cards] = kept + [{ action_id: action_id, digest: entry[:arguments_digest] }]
  end

  def superseded_card_ids
    Array(context_wrapper_context[Captain::ReplySuggestion::ActionApprovalService::SUPERSEDED_CONTEXT_KEY]).map(&:to_s)
  end

  def pending_card_id(result)
    body = result.is_a?(String) ? JSON.parse(result) : result
    return unless body.is_a?(Hash)

    body = body.with_indifferent_access
    body[:action_id].to_s.presence if body[:status].to_s == 'pending_operator_approval'
  rescue JSON::ParserError
    nil
  end

  def mutation_retry_allowed?(entry, normalized_args)
    return true if entry[:safe_to_correct] && entry[:arguments_digest] != tool_result_cache_digest(normalized_args)

    idempotency_key = normalized_args[:idempotency_key].presence
    entry[:retryable] == true && idempotency_key.present? && entry[:idempotency_key] == idempotency_key
  end

  def track_mutating_tool_execution(normalized_args)
    return unless domain_mutating_tool?

    cards = suggestion_cards(mutating_tool_executions[mutation_claim_key])
    mutating_tool_executions[mutation_claim_key] = {
      arguments_digest: tool_result_cache_digest(normalized_args),
      idempotency_key: normalized_args[:idempotency_key].presence,
      retryable: false,
      suggestion_cards: cards.presence
    }.compact
  end

  def record_mutating_tool_result(result)
    entry = mutating_tool_executions[mutation_claim_key]
    return if entry.blank?

    normalized_result = Captain::ToolResult.normalize(result)
    entry[:retryable] = normalized_result[:retryable] == true
    entry[:failure_stage] = normalized_result.dig(:audit, :failure_stage).to_s.presence
    entry[:failure_reason] = normalized_result.dig(:audit, :failure_reason).to_s.presence
    entry[:safe_to_correct] = unexecuted_argument_failure?(normalized_result) || Captain::Runtime::ToolFailure.business_answer?(result)
    record_suggestion_card(entry, result)
  rescue StandardError
    entry[:retryable] = false
  end

  # A call that changed nothing may be answered with a corrected call of the same tool in the same run: validation proved that
  # nothing began, or the tool gave a business answer (the slot is taken, the patient was not found, the time is outside working
  # hours) that the agent acts on by choosing another slot or by asking. A call that may have changed something stays claimed.
  def unexecuted_argument_failure?(normalized_result)
    normalized_result[:success] == false && normalized_result.dig(:audit, :mutation_executed) == false &&
      normalized_result.dig(:audit, :failure_stage) == 'tool_arguments'
  end

  def mutating_tool_executions
    context_wrapper_context[MUTATING_TOOL_EXECUTIONS_KEY] ||= {}
  end

  def tool_result_cache_digest(normalized_args)
    Digest::SHA256.hexdigest(JSON.generate(canonical_json_value({
                                                                  tool_name: @tool.name.to_s, arguments: normalized_args,
                                                                  actor_id: context_wrapper_context.dig(:state, :assistant_id),
                                                                  operation_scope: run_operation_scope
                                                                })))
  end

  def mutation_execution_key
    return @tool.name.to_s unless context_wrapper_context[:agent_session]

    "#{run_operation_scope}:#{@tool.name}"
  end

  # The claim of an action in a request: the tool, and the target of the call when it has one (the person a booking is for, the
  # appointment a change is for). A second call for another target is another operation; the same target with other arguments is
  # a retry, which the claim refuses.
  def mutation_claim_key
    [mutation_execution_key, @operation_target].compact.join(':')
  end

  def run_operation_scope
    return unless context_wrapper_context[:agent_session]

    @operation_scope || Captain::Runtime::OperationScope.operation(context_wrapper_context)
  end

  def semantic_tool_call_digest(normalized_args)
    ignored_keys = mutating_tool? ? [] : NON_SEMANTIC_FAILURE_ARGUMENT_KEYS.fetch(@tool.name.to_s, [])
    semantic_args = normalized_args.except(*ignored_keys)
    tool_result_cache_digest(semantic_args)
  end

  def canonical_json_value(value)
    case value
    when Hash
      value.to_h.stringify_keys.sort.to_h.transform_values { |nested| canonical_json_value(nested) }
    when Array
      value.map { |nested| canonical_json_value(nested) }
    else
      value.respond_to?(:as_json) ? value.as_json : value
    end
  end

  def cache_mutating_tool_results?
    domain_mutating_tool?
  end

  def domain_mutating_tool?
    mutating_tool?
  end

  def mutating_tool?
    Llm::ToolRiskPolicy.mutating?(@tool)
  end

  def terminal_control_tool?
    @tool.is_a?(Captain::Tools::HandoffTool) || @tool.is_a?(Captain::Tools::ResolveConversationTool)
  end

  def annotation_or_control_tool?
    terminal_control_tool? ||
      Captain::Runtime::ToolFailure.annotation_tool?(@tool.name) ||
      Captain::Runtime::ToolFailure.canonical_name(@tool.name) == 'remove_label_from_conversation'
  end

  def allowed_after_handoff_tool?
    !mutating_tool? ||
      @tool.is_a?(Captain::Tools::HandoffTool) ||
      Captain::Runtime::ToolFailure.annotation_tool?(@tool.name) ||
      Captain::Runtime::ToolFailure.canonical_name(@tool.name) == 'remove_label_from_conversation'
  end

  def parallel_mutating_tool_error
    return if !mutating_tool? || annotation_or_control_tool?
    return if current_tool_batch_id.blank?
    return if mutating_tool_calls_for_current_batch.blank?

    Captain::ToolResult.failure(
      error: PARALLEL_MUTATING_TOOL_ERROR,
      retryable: false,
      audit: {
        failure_stage: 'tool_arguments',
        failure_metadata: Captain::ToolResult.failure_metadata(code: 'parallel_mutating_tool_call'), failure_reason: 'parallel_mutating_tool_call',
        batch_id: current_tool_batch_id,
        existing_tool_calls: mutating_tool_calls_for_current_batch.pluck(:tool_name)
      }
    )
  end

  def remember_mutating_tool_call(normalized_args)
    return if !mutating_tool? || annotation_or_control_tool?
    return if current_tool_batch_id.blank?

    mutating_tool_calls_for_current_batch << {
      tool_name: @tool.name.to_s,
      arguments: normalized_args.deep_dup,
      started_at: Time.current.iso8601
    }
  rescue StandardError
    nil
  end

  def current_tool_batch_id
    context_wrapper_context[:captain_v2_current_tool_batch_id] ||
      context_wrapper_context['captain_v2_current_tool_batch_id']
  end

  def mutating_tool_calls_for_current_batch
    calls_by_batch = context_wrapper_context[:captain_v2_mutating_tool_calls_by_batch] ||
                     context_wrapper_context['captain_v2_mutating_tool_calls_by_batch']
    return [] unless calls_by_batch.respond_to?(:[])

    calls_by_batch[current_tool_batch_id] ||= []
  end

  def tool_safety_error_for(stage, content)
    case stage
    when :tool_arguments
      check_tool_arguments!(content)
    when :tool_results
      check_tool_results!(content)
    end

    nil
  rescue Llm::SafetyPolicy::UnsafeContentError, Llm::SafetyPolicy::UnavailableError => e
    Captain::ToolResult.failure(
      error: Captain::ToolSafety.blocked_message(stage: e.stage, error: e),
      retryable: false,
      audit: { failure_stage: e.stage.to_s, failure_reason: e.reason.to_s,
               failure_metadata: Captain::ToolResult.failure_metadata(code: safety_error_code(e, stage)) }
    )
  end

  def safety_error_code(error, stage)
    return 'safety_unavailable' if error.is_a?(Llm::SafetyPolicy::UnavailableError)

    stage == :tool_arguments ? 'safety_arguments_blocked' : 'safety_result_blocked'
  end

  # The runtime guardrails scan tool data only for external tools (see Captain::ToolSafety.external_tool?); built-in system
  # tools are skipped.
  def check_tool_arguments!(arguments)
    return unless external_content_tool?

    Captain::ToolSafety.check_arguments!(
      feature: :assistant,
      arguments: arguments,
      preferences: tool_data_preferences
    )
  end

  def check_tool_results!(result)
    return unless external_content_tool?

    Captain::ToolSafety.check_result!(
      feature: :assistant,
      result: result,
      preferences: tool_data_preferences
    )
  end

  def external_content_tool?
    return @external_content_tool unless @external_content_tool.nil?

    @external_content_tool = Captain::ToolSafety.external_tool?(@tool)
  end

  # Provider moderation (an LLM call) covers the customer input and the agent output, never tool data, so it is switched off
  # for these checks whatever the workspace chose for the input and output.
  def tool_data_preferences
    captain_runtime_preferences.to_h.merge('assistant_moderation' => false)
  end

  def captain_runtime_preferences
    @context_wrapper.context.dig(:state, :captain_runtime)
  end

  def halt_result?(result)
    defined?(RubyLLM::Tool::Halt) && result.is_a?(RubyLLM::Tool::Halt)
  end

  def safety_checked_result(result)
    return result.content if halt_result?(result)

    result
  end
end

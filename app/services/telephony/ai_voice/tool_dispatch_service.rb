require 'timeout'

class Telephony::AiVoice::ToolDispatchService
  class UnknownToolError < StandardError; end

  REALTIME_FAQ_LOOKUP_TIMEOUT_MS = 10_000
  REALTIME_CAPTAIN_TOOL_TIMEOUT_MS = 15_000
  # Keep sub-second knowledge lookups on the direct response path. Fish needs
  # roughly one second to make a queued acknowledgement audible, so starting a
  # filler earlier only adds latency and races the already-ready FAQ result.
  REALTIME_FAQ_LOOKUP_FOREGROUND_WAIT_MS = 2_800
  VOICE_CONTEXT_CAPTAIN_CATALOG_TIMEOUT_SECONDS = 0.5
  VOICE_CONTEXT_CAPTAIN_CATALOG_CACHE_TTL_SECONDS = 5.0
  VOICE_CONTEXT_CAPTAIN_CATALOG_CACHE_MAX_ENTRIES = 128
  VOICE_CANONICAL_KNOWLEDGE_TOOL = 'faq_lookup'.freeze
  VOICE_OVERLAPPING_KNOWLEDGE_TOOLS = %w[search_documentation].freeze
  CAPTAIN_SELECTED_DEAL_METADATA_KEY = 'captain_selected_deal'.freeze
  CAPTAIN_DEAL_SELECTION_SEQUENCE_METADATA_KEY = 'captain_deal_selection_sequence'.freeze
  CAPTAIN_ACTIVE_DEAL_SELECTION_METADATA_KEY = 'captain_active_deal_selection'.freeze
  CAPTAIN_DEAL_SELECTION_TOOLS = %w[get_deal search_deals].freeze
  CONVERSATION_MUTATING_TOOL_IDS = %w[
    add_label_to_conversation add_private_note assign_conversation create_note edit_message handoff merge_contacts
    remove_label_from_conversation request_confirmation request_transfer resolve_conversation retry_failed_message
    send_message_to_conversation update_conversation update_priority
  ].freeze
  @captain_catalog_cache = {}
  @captain_catalog_cache_mutex = Mutex.new

  VOICE_CRM_MUTATION_GUIDANCE = {
    'add_contact_note' => [
      'For voice calls, write customer-provided phone data only after the caller finishes,',
      'the full country-code number is repeated back, and the caller explicitly confirms it.'
    ].join(' '),
    'create_deal' => [
      'For voice calls, use the actual call channel as the CRM source;',
      'never infer Telegram, WhatsApp, or another messaging source from a template.',
      'When all required values are known, call create_deal in the same turn without first promising to do it.',
      'If the caller delegates an optional title, choose a short neutral title and call the tool immediately; do not ask for that title again.'
    ].join(' ')
  }.freeze
  CRM_CHANNEL_SOURCE_PATTERNS = {
    telegram: /(?:(?:лид|заявк[а-я]*|обращени[а-я]*|lead)\s+(?:из|с|from)\s+|(?:источник|source)\s*[:=-]?\s*)(?:telegram|телеграм)/i,
    whatsapp: /(?:(?:лид|заявк[а-я]*|обращени[а-я]*|lead)\s+(?:из|с|from)\s+|(?:источник|source)\s*[:=-]?\s*)(?:whatsapp|ватсап|вотсап)/i,
    instagram: /(?:(?:лид|заявк[а-я]*|обращени[а-я]*|lead)\s+(?:из|с|from)\s+|(?:источник|source)\s*[:=-]?\s*)(?:instagram|инстаграм)/i,
    facebook: /(?:(?:лид|заявк[а-я]*|обращени[а-я]*|lead)\s+(?:из|с|from)\s+|(?:источник|source)\s*[:=-]?\s*)(?:facebook|фейсбук)/i
  }.freeze
  VOICE_PHONE_CONTEXT_PATTERN = /(?:телефон|phone|мобильн|whatsapp|ватсап)/i
  VOICE_PHONE_CANDIDATE_PATTERN = /\+?[\d\s().-]{5,}/

  VOICE_TOOL_CATALOG = [
    {
      name: 'find_contact',
      description: 'Find contacts in the current account by phone number, contact id, or text query.',
      timeout_ms: 500,
      realtime_safe: true,
      parameters: {
        type: 'object',
        properties: {
          phone_number: { type: 'string', description: 'Caller or customer phone number' },
          contact_id: { type: 'string', description: 'Existing Chatwoot contact id' },
          query: { type: 'string', description: 'Free-form contact search query' }
        }
      }
    },
    {
      name: 'create_contact',
      description: 'Create or update the caller contact in the current account.',
      timeout_ms: 800,
      realtime_safe: true,
      parameters: {
        type: 'object',
        properties: {
          phone_number: { type: 'string', description: 'Customer phone number' },
          name: { type: 'string', description: 'Customer name' },
          email: { type: 'string', description: 'Customer email' },
          voice_caller_confirmed: {
            type: 'boolean',
            description: 'True only after the caller explicitly confirms a dictated phone number'
          }
        }
      }
    },
    {
      name: 'create_note',
      description: 'Create a private note on the current conversation. The caller does not hear this note.',
      timeout_ms: 800,
      realtime_safe: true,
      parameters: {
        type: 'object',
        properties: { content: { type: 'string', description: 'Private note content' } },
        required: ['content']
      }
    },
    {
      name: 'update_conversation',
      description: 'Update the current Chatwoot conversation status or additional attributes.',
      timeout_ms: 800,
      realtime_safe: true,
      parameters: {
        type: 'object',
        properties: {
          status: { type: 'string', description: 'Conversation status' },
          additional_attributes: { type: 'object', description: 'Additional conversation attributes' }
        }
      }
    },
    {
      name: 'request_transfer',
      description: 'Ask the voice runtime to transfer this call to the configured human operator.',
      timeout_ms: 300,
      realtime_safe: true,
      parameters: {
        type: 'object',
        properties: { reason: { type: 'string', description: 'Reason for transferring to a human operator' } }
      }
    },
    {
      name: 'end_call',
      description: 'End the current voice call when the caller asks to hang up or the conversation is complete. ' \
                   'Never ask for confirmation and do not announce the hangup: runtime speaks the configured closing message before disconnecting.',
      timeout_ms: 5_000,
      realtime_safe: true,
      parameters: {
        type: 'object',
        properties: {
          reason: { type: 'string', description: 'Reason for ending the call' },
          ended_by: { type: 'string', description: 'Actor ending the call' }
        }
      }
    }
  ].freeze

  TOOL_CATALOG = VOICE_TOOL_CATALOG.freeze

  def self.catalog(policy: nil, captain_assistant: nil, voice_settings: nil)
    settings = normalized_voice_settings(policy, captain_assistant, voice_settings)
    voice_tools = VOICE_TOOL_CATALOG.filter_map do |tool|
      next if tool[:name] == 'request_transfer' && settings['manager_handoff_mode'] == 'disabled'

      contextualized_tool = tool.deep_dup
      if contextualized_tool[:name] == 'request_transfer'
        contextualized_tool[:description] = transfer_tool_description(settings['manager_handoff_mode'])
      end
      contextualized_tool.merge(enabled: true, source: 'voice', scope: 'default').deep_stringify_keys
    end

    tools = (voice_tools + bounded_captain_tool_catalog(captain_assistant)).uniq { |tool| tool['name'] }
    canonicalize_voice_knowledge_tools(tools)
  end

  def self.canonicalize_voice_knowledge_tools(tools)
    return tools unless tools.any? { |tool| tool['name'] == VOICE_CANONICAL_KNOWLEDGE_TOOL }

    tools.reject { |tool| VOICE_OVERLAPPING_KNOWLEDGE_TOOLS.include?(tool['name']) }
  end

  def self.normalized_voice_settings(policy, captain_assistant, explicit_settings)
    policy_settings = (policy&.ai_voice_settings || {}).deep_stringify_keys
    assistant_settings = (captain_assistant&.config&.dig('voice_settings') || {}).deep_stringify_keys
    settings = policy_settings.merge(assistant_settings).merge(explicit_settings.to_h.deep_stringify_keys)
    Telephony::AiVoice::PlatformPolicy.new(account: captain_assistant&.account || policy&.account, settings: settings).resolve
  end

  def self.transfer_tool_description(mode)
    if mode == 'callback'
      'Hand the conversation to a manager for a callback. Use only after the caller agrees; OneLink will announce the callback and end this call.'
    else
      'Transfer the current call to a manager. Use only after the caller agrees; OneLink will announce and perform the live transfer.'
    end
  end

  def self.bounded_captain_tool_catalog(captain_assistant)
    return [] if captain_assistant.blank?

    cache_entry = captain_catalog_cache_entry(captain_assistant)
    cache_entry[:mutex].synchronize do
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      cache_version = captain_assistant.cache_key_with_version
      return cache_entry[:value].deep_dup if cache_entry[:version] == cache_version && cache_entry[:expires_at].to_f > now

      catalog = build_bounded_captain_tool_catalog(captain_assistant, cache_entry: cache_entry, cache_version: cache_version)
      cache_entry[:version] = cache_version
      cache_entry[:value] = catalog
      cache_entry[:expires_at] = Process.clock_gettime(Process::CLOCK_MONOTONIC) +
                                 VOICE_CONTEXT_CAPTAIN_CATALOG_CACHE_TTL_SECONDS
      catalog.deep_dup
    end
  end

  def self.build_bounded_captain_tool_catalog(captain_assistant, cache_entry:, cache_version:)
    local_catalog = Captain::Mcp::ToolCatalog.without_discovery do
      captain_tool_catalog(captain_assistant)
    end
    return local_catalog unless captain_assistant.account.captain_mcp_servers.enabled.exists?

    bounded_captain_discovery(captain_assistant, cache_entry: cache_entry, cache_version: cache_version) || local_catalog
  rescue StandardError => e
    raise if local_catalog.nil?

    Rails.logger.warn(
      "#{name}: Captain MCP catalog failed for assistant_id=#{captain_assistant.id}; " \
      "returning local Captain tools (#{e.class})"
    )
    local_catalog
  end

  def self.bounded_captain_discovery(captain_assistant, cache_entry:, cache_version:)
    state = reusable_captain_discovery(cache_entry, cache_version)
    state ||= start_captain_discovery(captain_assistant, cache_entry, cache_version)

    return captain_discovery_timeout(captain_assistant) unless state[:thread].join(VOICE_CONTEXT_CAPTAIN_CATALOG_TIMEOUT_SECONDS)
    return if state[:version] != cache_version

    raise state[:error] if state[:error]

    state[:catalog]
  end

  def self.start_captain_discovery(captain_assistant, cache_entry, cache_version)
    state = { version: cache_version }
    state[:thread] = Thread.new do
      Thread.current.report_on_exception = false
      Rails.application.executor.wrap do
        state[:catalog] = Captain::Mcp::ToolCatalog.with_runtime_cache do
          captain_tool_catalog(captain_assistant)
        end
      end
    rescue StandardError => e
      state[:error] = e
    ensure
      state[:completed_at] = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
    cache_entry[:discovery] = state
  end

  def self.reusable_captain_discovery(cache_entry, cache_version)
    state = cache_entry[:discovery]
    return if state.nil?
    return state if state[:thread].alive?
    return if state[:version] != cache_version

    completed_at = state[:completed_at].to_f
    state if completed_at + VOICE_CONTEXT_CAPTAIN_CATALOG_CACHE_TTL_SECONDS > Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  def self.captain_discovery_timeout(captain_assistant)
    Rails.logger.warn("#{name}: Captain MCP catalog timed out for assistant_id=#{captain_assistant.id}; returning local Captain tools")
    nil
  end

  def self.captain_catalog_cache_entry(captain_assistant)
    cache_key = captain_assistant.id || captain_assistant.object_id
    @captain_catalog_cache_mutex.synchronize do
      prune_captain_catalog_cache(cache_key)
      @captain_catalog_cache[cache_key] ||= { mutex: Mutex.new }
    end
  end

  def self.prune_captain_catalog_cache(cache_key)
    return if @captain_catalog_cache.size < VOICE_CONTEXT_CAPTAIN_CATALOG_CACHE_MAX_ENTRIES
    return if @captain_catalog_cache.key?(cache_key)

    now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    @captain_catalog_cache.delete_if { |_key, entry| captain_catalog_cache_entry_expired?(entry, now) }
  end

  def self.captain_catalog_cache_entry_expired?(entry, now)
    discovery_running = entry.dig(:discovery, :thread)&.alive?
    entry[:expires_at].to_f <= now && !entry[:mutex].locked? && !discovery_running
  end

  private_class_method :normalized_voice_settings,
                       :canonicalize_voice_knowledge_tools,
                       :transfer_tool_description,
                       :bounded_captain_tool_catalog,
                       :build_bounded_captain_tool_catalog,
                       :bounded_captain_discovery,
                       :start_captain_discovery,
                       :reusable_captain_discovery,
                       :captain_discovery_timeout,
                       :captain_catalog_cache_entry,
                       :prune_captain_catalog_cache,
                       :captain_catalog_cache_entry_expired?

  def self.captain_tool_catalog(captain_assistant)
    return [] if captain_assistant.blank?

    Array(captain_tool_definitions(captain_assistant)).filter_map do |tool_definition|
      tool = tool_definition.with_indifferent_access
      tool_id = tool[:id].to_s
      next if tool_id.blank?

      {
        name: tool_id,
        title: tool[:title].presence || tool_id.humanize,
        description: captain_tool_description(tool_id, agent_tool_text_override(tool)&.description.presence || tool[:description]),
        source: 'captain',
        scope: Captain::ToolAccess::SCOPE_AGENT,
        enabled: true,
        realtime_safe: true,
        timeout_ms: tool_id == 'faq_lookup' ? REALTIME_FAQ_LOOKUP_TIMEOUT_MS : REALTIME_CAPTAIN_TOOL_TIMEOUT_MS,
        foreground_wait_ms: tool_id == 'faq_lookup' ? REALTIME_FAQ_LOOKUP_FOREGROUND_WAIT_MS : nil,
        risk_level: tool[:risk_level],
        parameters: captain_tool_parameters(captain_assistant, tool)
      }.compact.deep_stringify_keys
    end
  end

  def self.captain_tool_definitions(captain_assistant)
    return [] if captain_assistant.blank?

    definitions = if captain_assistant.respond_to?(:voice_runtime_agent_tools)
                    captain_assistant.voice_runtime_agent_tools
                  elsif captain_assistant.respond_to?(:prompt_runtime_agent_tools) && captain_assistant.respond_to?(:direct_agent_tools)
                    (captain_assistant.direct_agent_tools + captain_assistant.prompt_runtime_agent_tools).uniq { |tool| tool[:id].to_s }
                  elsif captain_assistant.respond_to?(:prompt_runtime_agent_tools)
                    captain_assistant.prompt_runtime_agent_tools
                  elsif captain_assistant.respond_to?(:direct_agent_tools)
                    captain_assistant.direct_agent_tools
                  elsif captain_assistant.respond_to?(:allowed_agent_tools)
                    captain_assistant.allowed_agent_tools
                  else
                    []
                  end

    Array(definitions).reject { |tool| tool.with_indifferent_access[:id].to_s == 'handoff' }
  end

  def self.captain_tool_parameters(captain_assistant, tool)
    parameter_definitions = captain_parameter_definitions(captain_assistant, tool)
    properties = {}
    required = []

    parameter_definitions.each do |definition|
      definition = definition.deep_stringify_keys
      name = definition['name'].to_s
      next if name.blank?

      type = json_schema_type(definition['type'])
      properties[name] = {
        type: type,
        description: definition['description'].to_s
      }.compact
      properties[name][:items] = { type: 'string' } if type == 'array'
      required << name if ActiveModel::Type::Boolean.new.cast(definition['required'])
    end

    if tool.with_indifferent_access[:id].to_s == 'add_contact_note'
      properties['voice_caller_confirmed'] = {
        type: 'boolean',
        description: 'Set true only after the caller explicitly confirms the complete phone number repeated back by the assistant.'
      }
    end

    { type: 'object', properties: properties, required: required.presence }.compact
  end

  def self.agent_tool_text_override(tool)
    return nil unless defined?(Captain::Runtime::AgentToolTexts)

    entry = tool.to_h.with_indifferent_access
    tool_id = entry[:id].to_s
    return nil if tool_id == 'faq_lookup' || ActiveModel::Type::Boolean.new.cast(entry[:custom])
    return nil if %w[mcp skill_script].include?(entry[:provider].to_s)

    Captain::Runtime::AgentToolTexts.for_tool(tool_id)
  end

  def self.voice_safe_param_description(name, text)
    return text unless %w[iin identifier client_identifier].include?(name)

    'Existing [IIN_TOKEN_...] placeholder from caller context only; never ask the caller to dictate a 12-digit IIN on a voice call.'
  end

  def self.captain_parameter_definitions(captain_assistant, tool)
    runtime_tool = Captain::ToolCatalog.build_tool(
      tool,
      assistant: captain_assistant,
      scope_name: Captain::ToolAccess::SCOPE_AGENT
    )
    return [] unless runtime_tool.respond_to?(:parameters)

    override = agent_tool_text_override(tool)
    hidden = Array(override&.hidden_params).map(&:to_s)
    param_texts = override&.params || {}

    runtime_tool.parameters.values.filter_map do |parameter|
      name = parameter.name.to_s
      next if hidden.include?(name)

      {
        'name' => name,
        'type' => parameter.type.to_s,
        'description' => voice_safe_param_description(name, (param_texts[name].presence || parameter.description).to_s),
        'required' => parameter.required
      }
    end
  rescue ArgumentError, KeyError, NameError
    []
  end

  def self.captain_tool_description(tool_id, description)
    if tool_id == 'faq_lookup'
      return 'Search approved FAQ and knowledge base before answering factual company, service, tariff, document, or slogan questions.'
    end

    [description.to_s, VOICE_CRM_MUTATION_GUIDANCE[tool_id]].compact.join(' ')
  end

  def self.json_schema_type(type)
    case type.to_s
    when 'number', 'boolean', 'array', 'object'
      type.to_s
    else
      'string'
    end
  end

  def initialize(tool_name:, payload:)
    @tool_name = tool_name.to_s
    @payload = payload.deep_stringify_keys
  end

  def perform
    ensure_call_session!
    exclude_voice_patient_phones!
    return send("perform_#{tool_name}") if voice_tool?
    return perform_captain_tool if captain_tool_definition.present?

    raise UnknownToolError, "Unknown voice AI tool: #{tool_name}"
  end

  def captain_assistant_id
    ensure_call_session!
    captain_assistant&.id
  end

  def with_captain_assistant_assignment_lock(&)
    ensure_call_session!
    call_session.reload
    return with_current_assignment_lock { yield(captain_assistant&.id) } unless conversation_mutation?

    Conversation.transaction { with_locked_voice_conversations(&) }
  end

  private

  def with_locked_voice_conversations(&)
    call_session.reload
    Contacts::PhoneIdentityLock.acquire!(account_id: account.id) if tool_name.to_s.split(/--|__/).last == 'merge_contacts'
    conversations = account.conversations.where(id: conversation_mutation_conversation_ids).order(:id).lock.to_a
    current_conversation = conversations.find { |target| target.id == call_session.conversation_id }
    raise_call_conversation_missing! if call_session.conversation_id.present? && current_conversation.blank?

    verify_conversation_scope!(current_conversation) if current_conversation
    @conversation = current_conversation || conversations.first
    with_captain_control_locks(conversations) do
      lock_voice_assignment_inboxes(conversations, call_session) do
        with_current_voice_configuration_lock(&)
      end
    end
  end

  def raise_call_conversation_missing!
    raise Telephony::Error.new(
      code: 'CONVERSATION_NOT_FOUND',
      message: 'Unable to resolve the call session conversation for a mutating voice tool',
      status: :not_found
    )
  end

  attr_reader :tool_name, :payload

  def perform_find_contact
    args = unmasked_arguments
    query = (args['phone_number'].presence || args['query'].presence || call_session&.from_number).to_s.strip.presence
    scope = account.contacts
    contacts = if args['contact_id'].present?
                 scope.where(id: args['contact_id'])
               elsif query.present?
                 normalized = Contacts::PhoneNumberNormalizer.normalize(query)
                 phones = [query, normalized].compact.uniq
                 scope.where(
                   'contacts.phone_number IN (:phones) OR contacts.name ILIKE :q OR EXISTS (' \
                   'SELECT 1 FROM contact_phones cp WHERE cp.contact_id = contacts.id ' \
                   'AND cp.account_id = contacts.account_id AND cp.phone_number IN (:phones) AND cp.shared = FALSE)',
                   phones: phones,
                   q: "%#{query}%"
                 )
               else
                 scope.none
               end

    {
      contacts: contacts.limit(5).map { |contact| contact_payload(contact) }
    }
  end

  def perform_create_contact
    args = unmasked_arguments
    explicit_phone_number = args['phone_number'].to_s.strip.presence
    unmasked_name = args['name'].to_s.strip.presence
    unmasked_email = args['email'].to_s.strip.presence
    phone_number = explicit_phone_number || call_session&.from_number
    if phone_number.blank?
      raise Telephony::Error.new(code: 'PHONE_NUMBER_REQUIRED', message: 'phone_number is required',
                                 status: :unprocessable_content)
    end
    if explicit_phone_number.present?
      ensure_confirmed_voice_phone!(
        [explicit_phone_number],
        caller_confirmed: args['voice_caller_confirmed']
      )
    end

    contact = Contacts::PhoneLookup.find_owner_contact(account, phone_number) ||
              account.contacts.find_or_initialize_by(phone_number: phone_number)
    contact.name = unmasked_name || phone_number if contact.name.blank? || unmasked_name.present?
    contact.email = unmasked_email if unmasked_email.present?
    contact.save!
    { contact: contact_payload(contact) }
  end

  def perform_create_note
    ensure_conversation!
    content = unmasked_arguments['content'].to_s.strip
    raise Telephony::Error.new(code: 'NOTE_CONTENT_REQUIRED', message: 'content is required', status: :unprocessable_content) if content.blank?

    message = conversation.messages.create!(
      account_id: account.id,
      inbox_id: conversation.inbox_id,
      message_type: :activity,
      content_type: :text,
      private: true,
      content: content,
      content_attributes: { data: { type: 'ai_voice_note', call_ref: call_session.external_call_ref } }
    )

    { message_id: message.id }
  end

  def perform_update_conversation
    ensure_conversation!
    args = unmasked_arguments
    updates = {}
    status = args['status'].to_s.presence
    updates[:status] = status if status.present? && Conversation.statuses.key?(status)

    additional_attributes = (conversation.additional_attributes || {}).deep_dup
    additional_attributes.merge!(args['additional_attributes']) if args['additional_attributes'].is_a?(Hash)
    additional_attributes['ai_voice_last_tool_at'] = Time.current.iso8601
    updates[:additional_attributes] = additional_attributes

    conversation.update!(updates)
    { conversation_id: conversation.id, status: conversation.status }
  end

  def perform_request_transfer
    reason = arguments['reason'].presence || 'voice_ai_requested_transfer'
    mode = voice_settings['manager_handoff_mode']
    if mode == 'disabled'
      raise Telephony::Error.new(code: 'MANAGER_HANDOFF_DISABLED', message: 'manager handoff is disabled', status: :unprocessable_content)
    end
    return perform_callback_handoff(reason) if mode == 'callback'

    operator_aor = routing_policy&.resolved_operator_agent_aor
    return transfer_target_missing_result(reason) if operator_aor.blank?

    handoff_conversation(reason)

    {
      action: 'transfer',
      status: 'accepted',
      operator_agent_aor: operator_aor,
      reason: reason,
      message: voice_settings['transfer_message'],
      fallback_action: voice_settings['transfer_failure_mode'],
      fallback_message: voice_settings['transfer_failure_message']
    }
  end

  def perform_callback_handoff(reason)
    ensure_conversation!
    handoff_conversation(reason)

    {
      action: 'callback_handoff',
      status: 'accepted',
      reason: reason,
      message: voice_settings['callback_message']
    }
  end

  def transfer_target_missing_result(reason)
    fallback_mode = voice_settings['transfer_failure_mode']
    if fallback_mode == 'callback'
      return perform_callback_handoff(reason).merge(
        fallback_from: 'transfer',
        message: voice_settings['transfer_failure_message']
      )
    end
    if fallback_mode == 'end_call'
      return {
        action: 'end_call',
        status: 'accepted',
        reason: reason,
        fallback_from: 'transfer',
        message: voice_settings['transfer_failure_message']
      }
    end

    raise Telephony::Error.new(code: 'TRANSFER_TARGET_MISSING', message: 'operator transfer target is not configured',
                               status: :unprocessable_content)
  end

  def handoff_conversation(reason)
    return if conversation.blank?

    conversation.with_lock do
      next if conversation.status == 'open' && conversation.waiting_since.present?

      if captain_assistant.present?
        Captain::Tools::Operations::ConversationOperations.new(
          assistant: captain_assistant,
          conversation: conversation,
          actor: captain_assistant
        ).handoff(reason: reason)
      else
        conversation.with_captain_activity_context(reason: reason, reason_type: :tool) do
          conversation.bot_handoff!(source: 'captain', audit: { handoff: { source: 'tool', reason: reason } })
        end
      end
    end
  end

  def perform_end_call
    call_session.reload
    raise_call_session_terminal! if call_session.terminal?

    transport_result = terminate_transport_call
    call_session.with_lock do
      call_session.reload
      unless call_session.terminal?
        call_session.update!(
          status: 'completed',
          ended_at: Time.current,
          ended_by: arguments['ended_by'].presence || 'ai_agent',
          end_reason: arguments['reason'].presence || 'ai_voice_end_call'
        )
      end
    end

    { action: 'end_call', status: call_session.status }.merge(transport_result)
  end

  def raise_call_session_terminal!
    raise Telephony::Error.new(
      code: 'CALL_SESSION_TERMINAL',
      message: 'tool execution is not allowed for a terminal call',
      status: :conflict
    )
  end

  def perform_captain_tool
    selection_attempt = begin_selected_deal_attempt!
    result = nil
    ensure_voice_crm_source!
    tool = Captain::ToolCatalog.build_tool(
      captain_tool_definition,
      assistant: captain_assistant,
      scope_name: Captain::ToolAccess::SCOPE_AGENT,
      conversation: conversation
    )
    raise UnknownToolError, "Unknown voice AI tool: #{tool_name}" unless tool

    @claimed_selected_deal_context = claim_selected_deal_context! if tool_name == 'update_deal'
    result = tool.execute(captain_tool_context, **captain_tool_execution_arguments(tool))
    captain_tool_result_envelope(result)
  rescue ArgumentError => e
    captain_tool_result_envelope(Captain::ToolResult.failure_output(error: e, retryable: false))
  ensure
    finalize_selected_deal_attempt!(selection_attempt, result) if selection_attempt
  end

  def captain_tool_result_envelope(result)
    envelope = {
      action: 'captain_tool',
      tool_name: tool_name,
      result: result
    }
    normalized = Captain::ToolResult.normalize(result)
    return envelope unless Captain::ToolResult.error?(normalized)

    envelope.merge(
      status: 'failed',
      error: 'captain_tool_business_failed',
      code: 'CAPTAIN_TOOL_BUSINESS_FAILED',
      retryable: normalized[:retryable] == true,
      message: normalized[:error].to_s.delete_prefix(Captain::ToolResult::ERROR_PREFIX).strip.first(500)
    )
  end

  def begin_selected_deal_attempt!
    return unless CAPTAIN_DEAL_SELECTION_TOOLS.include?(tool_name)

    attempt = nil
    update_call_session_metadata do |metadata|
      attempt = metadata[CAPTAIN_DEAL_SELECTION_SEQUENCE_METADATA_KEY].to_i + 1
      metadata.except(CAPTAIN_SELECTED_DEAL_METADATA_KEY).merge(
        CAPTAIN_DEAL_SELECTION_SEQUENCE_METADATA_KEY => attempt,
        CAPTAIN_ACTIVE_DEAL_SELECTION_METADATA_KEY => attempt
      )
    end
    attempt
  end

  def finalize_selected_deal_attempt!(attempt, result)
    deal = selected_deal_from_result(result)
    update_call_session_metadata do |metadata|
      next metadata unless metadata[CAPTAIN_ACTIVE_DEAL_SELECTION_METADATA_KEY].to_i == attempt

      finalized = metadata.except(CAPTAIN_SELECTED_DEAL_METADATA_KEY, CAPTAIN_ACTIVE_DEAL_SELECTION_METADATA_KEY)
      next finalized if deal.blank? || conversation.blank? || conversation.contact_id.blank?

      finalized.merge(CAPTAIN_SELECTED_DEAL_METADATA_KEY => selected_deal_context_payload(deal).stringify_keys)
    end
  end

  def selected_deal_context_payload(deal)
    {
      deal_id: deal.id,
      account_id: account.id,
      conversation_id: conversation.id,
      contact_id: conversation.contact_id,
      source_tool: tool_name,
      selected_at: Time.current.iso8601
    }
  end

  def selected_deal_from_result(result)
    payload = JSON.parse(result.to_s)
    return if payload['status'] == 'failed' || payload['success'] == false || payload['error'].present?

    deal_payload = if tool_name == 'get_deal'
                     payload['deal']
                   elsif payload['total_count'].to_i == 1 && Array(payload['deals']).one?
                     payload['deals'].first
                   end
    return unless deal_payload.is_a?(Hash)

    account.crm_deals.find_by(id: deal_payload['id'])
  rescue JSON::ParserError
    nil
  end

  def claim_selected_deal_context!
    claimed_context = nil
    update_call_session_metadata do |metadata|
      claimed_context = metadata[CAPTAIN_SELECTED_DEAL_METADATA_KEY]
      metadata.except(CAPTAIN_SELECTED_DEAL_METADATA_KEY)
    end
    claimed_context
  end

  def update_call_session_metadata
    call_session.with_lock do
      call_session.reload
      call_session.update!(metadata: yield(call_session.metadata.to_h))
    end
  end

  def ensure_voice_crm_source!
    return unless tool_name == 'create_deal'

    declared_source = CRM_CHANNEL_SOURCE_PATTERNS.find do |_source, pattern|
      arguments['title'].to_s.match?(pattern)
    end&.first
    return if declared_source.blank? || declared_source == voice_crm_source

    raise Telephony::Error.new(
      code: 'VOICE_CRM_SOURCE_MISMATCH',
      message: 'CRM deal source does not match the current voice call channel',
      status: :unprocessable_content
    )
  end

  def voice_crm_source
    whatsapp_cloud_runtime? ? :whatsapp : :phone
  end

  def allowed_tool?
    voice_tool? || captain_tool_definition.present?
  end

  def voice_tool?
    VOICE_TOOL_CATALOG.any? { |tool| tool[:name] == tool_name }
  end

  def captain_tool_definition
    @captain_tool_definition ||= begin
      definition = self.class.captain_tool_definitions(captain_assistant).find do |tool_definition|
        tool_definition.with_indifferent_access[:id].to_s == tool_name
      end
      definition&.with_indifferent_access
    end
  end

  def captain_tool_context
    run_context = Captain::Runtime::RunContext.new(
      {
        state: captain_runtime_state,
        current_agent: 'voice_ai'
      }
    )
    Captain::Runtime::ToolContext.new(run_context: run_context)
  end

  def captain_runtime_state
    @captain_runtime_state ||= tool_name == 'faq_lookup' ? realtime_faq_runtime_state : full_captain_runtime_state
  end

  def full_captain_runtime_state
    state = Captain::ContextFields.runtime_state_for(**captain_runtime_context)
    state.merge!(captain_runtime_metadata)
    state[:reply_window] ||= reply_window_state if conversation.present?
    state.compact!
    state[:prompt_context] = captain_assistant.prompt_context_state(state)
    pseudonymize_external_tool_runtime_state(state)
  end

  def pseudonymize_external_tool_runtime_state(state)
    return state unless external_captain_tool_definition?
    return state unless Llm::PiiSessionPseudonymizer.active? || Llm::IinTokenVault.active?

    exclude_voice_patient_phones!
    context_keys = %i[contact conversation communication_thread deal task appointment prompt_context]
    redacted = state.dup
    context_keys.each do |key|
      redacted[key] = Llm::OutboundIinRedactor.redact_payload(state[key]) if state.key?(key)
    end
    redacted
  end

  def exclude_voice_patient_phones!
    return unless Llm::PiiSessionPseudonymizer.active? && call_session.present?

    Llm::PiiSessionPseudonymizer.exclude_public_phones!(
      call_session.contact&.phone_number,
      conversation&.contact&.phone_number,
      call_session.direction == 'outbound' ? call_session.to_number : call_session.from_number
    )
  end

  def captain_runtime_context
    {
      account: account,
      conversation: conversation,
      assistant: captain_assistant,
      channel_type: conversation&.inbox&.channel_type
    }
  end

  def captain_runtime_metadata
    {
      account_id: account.id,
      assistant_id: captain_assistant.id,
      assistant_config: captain_assistant.config,
      captain_runtime: account.captain_runtime_preferences,
      runtime_clock: runtime_clock_state,
      source: 'voice_ai',
      call_session: { id: call_session.id, external_call_ref: call_session.external_call_ref },
      selected_deal_context: selected_deal_context_for_runtime
    }.compact
  end

  def selected_deal_context_for_runtime
    return @claimed_selected_deal_context if tool_name == 'update_deal'

    call_session.metadata.to_h[CAPTAIN_SELECTED_DEAL_METADATA_KEY]
  end

  def realtime_faq_runtime_state
    {
      account_id: account.id,
      assistant_id: captain_assistant.id,
      assistant_config: captain_assistant.config,
      captain_runtime: account.captain_runtime_preferences,
      source: 'voice_ai',
      conversation: {
        id: conversation&.id,
        display_id: conversation&.display_id
      }.compact,
      call_session: {
        id: call_session.id,
        external_call_ref: call_session.external_call_ref
      }
    }.compact
  end

  def runtime_clock_state
    timezone = conversation&.inbox&.timezone.presence || Time.zone.name
    timezone = 'UTC' if Time.find_zone(timezone).blank?
    now = Time.current
    local_now = now.in_time_zone(timezone)

    {
      now_utc: now.utc.iso8601,
      now_local: local_now.iso8601,
      timezone: timezone,
      date_local: local_now.to_date.iso8601,
      time_local: local_now.strftime('%H:%M:%S')
    }
  rescue StandardError
    { timezone: 'UTC' }
  end

  def reply_window_state
    return {} unless conversation&.inbox&.channel.is_a?(Channel::Whatsapp)

    # The window is the customer's number's, not the conversation's, see Conversations::MessageWindowService.
    last_incoming_at = Conversations::MessageWindowService.last_incoming_timestamps([conversation])[conversation.id]
    closes_at = last_incoming_at&.+(Conversations::MessageWindowService::MESSAGING_WINDOW_24_HOURS)

    {
      channel: 'official_whatsapp',
      last_incoming_at: last_incoming_at&.iso8601,
      closes_at: closes_at&.iso8601,
      open_now: closes_at.present? && Time.current < closes_at,
      requires_template_after_close: true
    }.compact
  end

  def captain_tool_arguments(tool = nil)
    raw_source = detokenizable_captain_tool?(tool) ? unmasked_arguments : arguments
    tool_arguments = raw_source.to_h.deep_dup
    return tool_arguments.transform_keys(&:to_sym) unless tool_name == 'add_contact_note'

    caller_confirmed = tool_arguments.delete('voice_caller_confirmed')
    phone_candidates = voice_phone_candidates(tool_arguments)
    return tool_arguments.transform_keys(&:to_sym) if phone_candidates.blank?

    ensure_confirmed_voice_phone!(phone_candidates, caller_confirmed: caller_confirmed)
    tool_arguments.transform_keys(&:to_sym)
  end

  def detokenizable_captain_tool?(tool)
    return false if tool.nil? || external_captain_tool_definition?

    target = tool.is_a?(Captain::Tools::Agent::AccountToolAdapter) ? tool.send(:account_tool_class) : tool
    Llm::IinTokenVault.detokenizable_tool?(target)
  end

  def external_captain_tool_definition?
    defn = captain_tool_definition
    ActiveModel::Type::Boolean.new.cast(defn&.dig(:custom)) ||
      %w[mcp skill_script].include?(defn&.dig(:provider).to_s)
  end

  def ensure_confirmed_voice_phone!(phone_candidates, caller_confirmed:)
    full_phone_present = phone_candidates.any? do |candidate|
      candidate.strip.start_with?('+') && candidate.gsub(/\D/, '').length.between?(10, 15)
    end
    unless full_phone_present
      raise Telephony::Error.new(
        code: 'VOICE_CRM_PHONE_INCOMPLETE',
        message: 'Confirmed phone number must include a full country code',
        status: :unprocessable_content
      )
    end
    return if ActiveModel::Type::Boolean.new.cast(caller_confirmed)

    raise Telephony::Error.new(
      code: 'VOICE_CRM_PHONE_CONFIRMATION_REQUIRED',
      message: 'Caller confirmation is required before storing phone data',
      status: :unprocessable_content
    )
  end

  def voice_phone_candidates(tool_arguments)
    content = tool_arguments.values_at('content', 'note', 'body').compact.join(' ')
    candidates = content.scan(VOICE_PHONE_CANDIDATE_PATTERN)
    phone_context = content.match?(VOICE_PHONE_CONTEXT_PATTERN)
    explicit_international_number = candidates.any? { |candidate| candidate.strip.start_with?('+') }
    return [] unless phone_context || explicit_international_number

    candidates
  end

  def captain_tool_execution_arguments(tool = nil)
    hidden = Array(self.class.agent_tool_text_override(captain_tool_definition)&.hidden_params).map(&:to_sym)
    base_args = captain_tool_arguments(tool)
    args = hidden.present? ? base_args.except(*hidden) : base_args
    return args unless tool_name == 'faq_lookup'

    args.merge(semantic: false, voice_realtime: true)
  end

  def terminate_transport_call
    return { transport_terminate_requested: false } unless whatsapp_cloud_runtime?

    whatsapp_call = whatsapp_cloud_call
    return { transport_terminate_requested: false, transport_reason: 'whatsapp_call_not_found' } if whatsapp_call.blank?

    Whatsapp::CallService.new(call: whatsapp_call, agent: nil).terminate
    { transport_terminate_requested: true, whatsapp_call_id: whatsapp_call.id }
  rescue StandardError => e
    Rails.logger.error "[AI VOICE TOOL] Failed to terminate WhatsApp call for session #{call_session.id}: #{e.class.name}: #{e.message}"
    { transport_terminate_requested: false, transport_error: e.class.name }
  end

  def whatsapp_cloud_runtime?
    call_session.provider == 'whatsapp_cloud' ||
      call_session.metadata&.dig('ai_voice', 'transport') == 'whatsapp_cloud' ||
      call_session.metadata&.dig('whatsapp_cloud', 'provider_call_id').present? ||
      call_session.external_call_ref.to_s.start_with?('whatsapp:')
  end

  def whatsapp_cloud_call
    provider_call_id = whatsapp_provider_call_id
    return if provider_call_id.blank?

    scope = Call.whatsapp.where(account_id: account.id, provider_call_id: provider_call_id)
    scope = scope.where(conversation_id: call_session.conversation_id) if call_session.conversation_id.present?
    scope = scope.where(inbox_id: call_session.inbox_id) if call_session.inbox_id.present?
    scope.order(updated_at: :desc).first
  end

  def whatsapp_provider_call_id
    @whatsapp_provider_call_id ||= begin
      metadata_provider_call_id = call_session.metadata&.dig('whatsapp_cloud', 'provider_call_id').presence
      if metadata_provider_call_id.present?
        metadata_provider_call_id
      else
        ref = call_session.external_call_ref.to_s
        if ref.start_with?('whatsapp:')
          ref.delete_prefix('whatsapp:').presence
        elsif call_session.provider == 'whatsapp_cloud'
          ref.presence
        end
      end
    end
  end

  def captain_assistant
    return @captain_assistant if instance_variable_defined?(:@captain_assistant)

    assistant = inbox_captain_assistant || routing_policy&.captain_assistant
    @captain_assistant = assistant&.account_id == account.id ? assistant : nil
  end

  def reset_assistant_assignment_cache!
    clear_assignment_memoization!
    reset_inbox_assignment_cache!
    reset_routing_policy_cache!
  end

  def reset_inbox_assignment_cache!
    inbox = assignment_inbox
    inbox.association(:captain_inbox).reset if inbox.respond_to?(:captain_inbox)
    inbox.association(:captain_assistant).reset if inbox.respond_to?(:captain_assistant)
  end

  def reset_routing_policy_cache!
    inbox = assignment_inbox
    binding = call_session&.number_binding || inbox&.telephony_number_binding
    binding.association(:routing_policy).reset if binding.respond_to?(:routing_policy)
    remove_instance_variable(:@routing_policy) if defined?(@routing_policy)
  end

  def clear_assignment_memoization!
    %i[@assignment_inbox @captain_assistant @captain_tool_definition @captain_runtime_state].each do |variable|
      remove_instance_variable(variable) if instance_variable_defined?(variable)
    end
  end

  def conversation_mutation?
    CONVERSATION_MUTATING_TOOL_IDS.include?(tool_name.to_s.split(/--|__/).last)
  end

  def conversation_mutation_conversation_ids
    mutation_tool = tool_name.to_s.split(/--|__/).last
    explicit_conversation = voice_target_conversation(arguments['conversation_id'] || arguments['conversationId'])
    ids = [call_session.conversation_id, conversation&.id, explicit_conversation&.id]
    ids << voice_target_message_conversation_id if %w[edit_message retry_failed_message].include?(mutation_tool)

    if mutation_tool == 'send_message_to_conversation'
      thread = voice_target_communication_thread(arguments['communication_thread_id'], explicit_conversation || conversation)
      ids.concat(voice_thread_conversation_ids(thread))
    elsif mutation_tool == 'merge_contacts'
      ids.concat(voice_merge_contact_conversation_ids)
    end

    ids.compact.uniq.sort
  end

  def voice_merge_contact_conversation_ids
    mergee_contact_id = arguments['mergee_contact_id'] || arguments['mergeeContactId']
    return [] if mergee_contact_id.blank?

    mergee_contact = account.contacts.find_by(id: mergee_contact_id)
    return [] if mergee_contact.blank?

    account.conversations.where(contact_id: mergee_contact.id).order(:id).pluck(:id)
  end

  def voice_target_message_conversation_id
    message_id = arguments['message_id'] || arguments['messageId']
    return if message_id.blank?

    Message.joins(:conversation)
           .where(account_id: account.id, id: message_id, conversations: { account_id: account.id })
           .pick(:conversation_id)
  end

  def voice_target_conversation(raw_id)
    return if raw_id.blank?

    scope = account.conversations
    scope.find_by(display_id: raw_id) || scope.find_by(id: raw_id)
  end

  def voice_target_communication_thread(raw_id, target_conversation)
    scope = CommunicationThread.where(account_id: account.id)
    return scope.find_by(display_id: raw_id) || scope.find_by(id: raw_id) if raw_id.present?

    target_conversation&.communication_thread
  end

  def voice_thread_conversation_ids(thread)
    return [] if thread.blank? || thread.account_id != account.id

    thread.communication_thread_conversations
          .where(conversation_id: account.conversations.select(:id))
          .pluck(:conversation_id)
  end

  def with_captain_control_locks(conversations, index = 0, &)
    return yield if index >= conversations.length

    conversations[index].with_captain_control_lock do
      with_captain_control_locks(conversations, index + 1, &)
    end
  end

  def with_current_assignment_lock
    with_assignment_inbox_locks(current_assignment_inbox_ids) do
      reset_assistant_assignment_cache!
      yield
    end
  end

  def with_current_voice_configuration_lock
    account.with_lock do
      account.reload
      reset_assistant_assignment_cache!
      assistant = captain_assistant
      if assistant.blank?
        yield(nil)
      else
        assistant.with_lock do
          assistant.reload
          clear_captain_runtime_config_cache!
          @captain_assistant = assistant
          yield(assistant.id)
        end
      end
    end
  end

  def clear_captain_runtime_config_cache!
    %i[@captain_tool_definition @captain_runtime_state @voice_settings].each do |variable|
      remove_instance_variable(variable) if instance_variable_defined?(variable)
    end
  end

  def lock_voice_assignment_inboxes(current_conversations, current_call_session)
    inbox_ids = [current_call_session.inbox_id, *current_conversations.map(&:inbox_id)].compact.uniq.sort
    inbox_ids.each { |inbox_id| Telephony::AiVoice::AssistantAssignmentLock.acquire!(inbox_id) }
    yield
  end

  def with_assignment_inbox_locks(inbox_ids, &)
    return yield if inbox_ids.blank?

    first_id, *remaining_ids = inbox_ids
    Telephony::AiVoice::AssistantAssignmentLock.with_lock!(first_id) do
      with_assignment_inbox_locks(remaining_ids, &)
    end
  end

  def current_assignment_inbox_ids
    [call_session&.inbox_id, conversation&.inbox_id].compact.uniq.sort
  end

  def verify_conversation_scope!(current_conversation)
    return if current_conversation.account_id == call_session.account_id &&
              current_conversation.id == call_session.conversation_id

    raise Telephony::Error.new(
      code: 'CALL_SESSION_TENANT_MISMATCH',
      message: 'call session and conversation scope are inconsistent',
      status: :forbidden
    )
  end

  def assignment_inbox
    @assignment_inbox ||= call_session&.inbox || conversation&.inbox
  end

  def inbox_captain_assistant
    inbox = assignment_inbox
    return unless inbox.respond_to?(:captain_assistant)

    inbox.captain_assistant
  end

  def contact_payload(contact)
    Llm::PiiSessionPseudonymizer.seed_contact!(contact)
    {
      id: contact.id,
      name: Llm::PiiSessionPseudonymizer.tokenize_name(contact.name),
      phone_number: Llm::PiiSessionPseudonymizer.tokenize_phone(contact.phone_number),
      email: Llm::PiiSessionPseudonymizer.tokenize_email(contact.email)
    }.compact
  end

  def ensure_conversation!
    return if conversation.present?

    raise Telephony::Error.new(code: 'CONVERSATION_NOT_FOUND', message: 'Unable to resolve conversation for voice tool', status: :not_found)
  end

  def ensure_call_session!
    return if call_session.present?

    raise Telephony::Error.new(code: 'CALL_SESSION_NOT_FOUND', message: 'Unable to resolve call session for voice tool', status: :not_found)
  end

  def arguments
    @arguments ||= (payload['arguments'].is_a?(Hash) ? payload['arguments'] : {}).deep_stringify_keys
  end

  def unmasked_arguments
    @unmasked_arguments ||= begin
      import_runtime_pii_tokens!
      Llm::PiiSessionPseudonymizer.unmask_deep(
        Llm::IinTokenVault.detokenize_deep(arguments)
      )
    end
  end

  def import_runtime_pii_tokens!
    token_map = payload['pii_token_map']
    return unless token_map.is_a?(Hash) && token_map.present?

    Llm::PiiSessionPseudonymizer.import_external_token_map!(token_map)
    Llm::IinTokenVault.import_external_token_map!(token_map)
  end

  def account
    @account ||= call_session.account
  end

  def conversation
    @conversation ||= call_session&.conversation || account.conversations.find_by(id: payload['conversation_id'])
  end

  def routing_policy
    @routing_policy ||= call_session&.number_binding&.routing_policy || conversation&.inbox&.telephony_number_binding&.routing_policy
  end

  def voice_settings
    @voice_settings ||= self.class.send(:normalized_voice_settings, routing_policy, captain_assistant, nil)
  end

  def call_session
    @call_session ||= Telephony::AiVoice::CallSessionResolver.new(payload: payload).call_session
  end
end

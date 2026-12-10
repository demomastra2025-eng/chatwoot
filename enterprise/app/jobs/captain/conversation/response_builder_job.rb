# rubocop:disable Metrics/ClassLength
class Captain::Conversation::ResponseBuilderJob < ApplicationJob
  include FileTypeHelper

  MAX_MESSAGE_LENGTH = 10_000
  MAX_RESPONSE_ARTIFACT_ATTACHMENTS = 10
  SINGLE_ATTACHMENT_MESSAGE_CHANNELS = %w[Channel::Whatsapp Channel::WhatsappWeb].freeze
  AUDIO_TRANSCRIPTION_WAIT_TIMEOUT = 5.seconds
  AUDIO_TRANSCRIPTION_WAIT_INTERVAL = 0.25.seconds
  DOCUMENT_PARSE_WAIT_TIMEOUT = 6.seconds
  DOCUMENT_PARSE_WAIT_INTERVAL = 0.25.seconds
  PROVIDER_ERROR_HANDOFF_RESPONSE = Captain::Assistant::AgentRunnerService::PROVIDER_ERROR_RESPONSE
  DEFAULT_HANDOFF_PRIVATE_NOTE = 'Captain transferred the conversation to a human agent.'.freeze
  # Staff-facing note of the system handoff after a failed Captain turn. It can
  # surface in agent-side previews, so it names no provider, error or quota.
  FAILED_TURN_HANDOFF_NOTE = 'Automatic reply could not be generated. Handoff to human agent was triggered.'.freeze
  MODERATION_HANDOFF_NOTE = 'Automatic reply was stopped by the content safety check. Handoff to human agent was triggered.'.freeze
  PROMPT_INJECTION_HANDOFF_NOTE = 'Automatic reply was stopped by a prompt injection check. Staff will continue.'.freeze
  CREDENTIALS_HANDOFF_NOTE = 'Automatic reply was stopped by a credential safety check. Staff will continue.'.freeze
  SAFETY_HANDOFF_NOTES = {
    'prompt_injection' => PROMPT_INJECTION_HANDOFF_NOTE,
    'sensitive_info' => CREDENTIALS_HANDOFF_NOTE
  }.freeze
  MODERATION_BLOCKED_KEY = Captain::Assistant::AgentRunnerService::MODERATION_BLOCKED_KEY
  CUSTOM_GUARDRAIL_KEY = Captain::Safety::CustomRulesRuntime::RESPONSE_KEY
  CUSTOM_GUARDRAIL_HANDOFF_NOTE = 'Automatic reply was stopped by a configured agent check. Handoff to human agent was triggered.'.freeze
  ARTIFACT_UNAVAILABLE_RESPONSE = 'The requested file is no longer available. Please ask me to fetch it again.'.freeze
  DOCUMENT_DELIVERY_REQUEST_PATTERN = Regexp.new(
    '((отправ|пришл|вышл|скин|прикреп).{0,80}(документ|файл|pdf|пдф))|' \
    '((документ|файл|pdf|пдф).{0,80}(отправ|пришл|вышл|скин|прикреп))|' \
    '((send|share|attach).{0,80}(document|file|pdf))|' \
    '((document|file|pdf).{0,80}(send|share|attach))',
    Regexp::IGNORECASE
  )
  RECEIPT_ATTACHMENT_CONTEXT = 'The user sent an image after being asked to share a payment receipt/proof. ' \
                               'Treat the image as the requested receipt/payment confirmation unless it clearly shows otherwise; ' \
                               'acknowledge the receipt and continue the active booking/confirmation flow.'.freeze
  RECEIPT_REQUEST_ACTION = '(пришл|отправ|загруз|прикреп|скин|send|share|upload|attach)'.freeze
  RECEIPT_CONTEXT_TERMS = [
    'чек',
    'квитанц',
    'receipt',
    'payment\s+proof',
    'proof\s+of\s+payment',
    'подтвержден\w*\s+оплат\w*',
    'оплат\w*.{0,30}(скрин|фото|proof)',
    'скрин.{0,30}оплат\w*',
    'фото.{0,30}оплат\w*'
  ].freeze
  RECEIPT_CONTEXT_TERM = RECEIPT_CONTEXT_TERMS.join('|').freeze
  RECEIPT_REQUEST_PATTERN = Regexp.new(
    "((#{RECEIPT_REQUEST_ACTION}).{0,80}(#{RECEIPT_CONTEXT_TERM}))|" \
    "((#{RECEIPT_CONTEXT_TERM}).{0,80}(#{RECEIPT_REQUEST_ACTION}))",
    Regexp::IGNORECASE
  )
  queue_as :captain_runtime
  retry_on ActiveStorage::FileNotFoundError, attempts: 3, wait: 2.seconds
  class PostReplyHandoffError < StandardError; end

  PENDING_POST_REPLY_HANDOFF_KEY = 'captain_pending_handoff'.freeze
  HANDOFF_NOTE_TOKEN_KEY = 'captain_handoff_token'.freeze

  retry_on Faraday::BadRequestError, attempts: 3, wait: 2.seconds
  retry_on PostReplyHandoffError, attempts: 3, wait: 2.seconds do |job, error|
    job.send(:finalize_exhausted_post_reply_handoff!, error)
  end

  def serialize
    payload = super
    payload[PENDING_POST_REPLY_HANDOFF_KEY] = @pending_handoff_snapshot.deep_dup if @pending_handoff_snapshot.present?
    payload
  end

  def deserialize(payload)
    super
    snapshot = payload[PENDING_POST_REPLY_HANDOFF_KEY]
    @pending_handoff_snapshot = snapshot.deep_dup if snapshot.is_a?(Hash)
  end

  # The job belongs to the channel of the conversation, not to an agent: the router picks the agent that answers. The agent argument
  # of a job that an earlier release queued is accepted and ignored.
  def perform(conversation, _legacy_assistant = nil, buffer_token: nil, expected_last_message_id: nil, expected_control_generation: nil)
    initialize_response_context(conversation, buffer_token, expected_last_message_id, expected_control_generation)
    return resume_pending_post_reply_handoff! if pending_post_reply_handoff_present?

    execute_guarded_response_turn(conversation)
  rescue Captain::Conversation::ControlGenerationStaleError => e
    Rails.logger.info("[CAPTAIN][RunFence] Stopped stale response conversation_id=#{conversation.id}: #{e.message}")
  rescue PostReplyHandoffError
    raise
  rescue ActiveStorage::FileNotFoundError, Faraday::BadRequestError => e
    cancelled = response_cancelled?
    handle_error(e)
    raise e unless cancelled
  rescue StandardError => e
    handle_error(e)
  ensure
    clear_typing_indicator
    Current.executed_by = nil
  end

  private

  delegate :account, :inbox, to: :@conversation

  # The agent that held the conversation when the job started, nil when nobody did.
  attr_reader :input_assistant

  def execute_guarded_response_turn(conversation)
    ensure_response_fence_current!(stage: 'job_start')
    return unless current_buffer_state_valid? && conversation_allows_captain_response?
    return if Compliance::ExplicitAiConsentGate.blocked?(conversation)

    Current.executed_by = input_assistant
    return process_cancelled_response if response_cancelled?

    maintain_typing_indicator
    generate_and_process_response
  end

  def initialize_response_context(conversation, buffer_token, expected_last_message_id, expected_control_generation)
    @conversation = conversation
    @inbox = conversation.inbox
    @scope = Captain::ChannelScope.for_conversation(conversation)
    @input_assistant = current_input_assistant
    @buffer_token = buffer_token
    @expected_last_message_id = expected_last_message_id ||
                                Captain::Conversation::ControlService.incoming_messages_scope(conversation)
                                                                     .reorder(created_at: :desc, id: :desc)
                                                                     .pick(:id)
    @expected_control_generation = expected_control_generation || message_control_generation || conversation.current_captain_control_generation
    @expected_status_transition_id = message_status_transition_id
  end

  def generate_and_process_response
    wait_for_audio_transcriptions
    wait_for_document_parsing

    callbacks, tool_trace_steps = build_tool_trace_callbacks
    @response = Captain::Assistant::AgentRunnerService.new(
      scope: @scope,
      conversation: @conversation,
      incoming_message_id: @expected_last_message_id,
      callbacks: callbacks,
      response_fence: response_fence
    ).generate_response(
      message_history: collect_previous_messages
    )
    resolve_response_assistant!
    Current.executed_by = response_assistant
    attach_tool_trace_to_response!(tool_trace_steps)
    if @response['rollout_draft']
      create_private_note(@response['response']) if @response['response'].present?
      return
    end
    process_response
    return unless response_assistant && v2_resolve_tool_fired? && @conversation.reload.resolved?

    Captain::RolloutService.new(response_assistant).record!(conversation: @conversation, kind: 'success',
                                                            source_key: "resolved:#{@conversation.id}")
  end

  # The agent the reply is sent as: the one that produced it, else the one that holds the conversation. nil: no agent produced it and
  # nobody holds the conversation, so it is sent as the AI itself (no sender, no agent id).
  def response_assistant
    @response_assistant || input_assistant
  end

  def current_input_assistant
    Captain::Conversation::AgentOwnership.new(conversation: @conversation).current_assistant
  end

  def channel_graph
    Captain::AgentGraph.new(Captain::ChannelScope.for_conversation(@conversation))
  end

  def resolve_response_assistant!
    actor_id = @response['agent_id'].presence || Captain::Conversation::AgentOwnership.new(conversation: @conversation).current_actor_id
    return if actor_id.blank?

    @response_assistant = channel_graph.find(actor_id)
    return if @response_assistant

    raise Captain::Conversation::ControlGenerationStaleError, 'Captain response agent is no longer reachable'
  end

  def ensure_response_actor_current!
    response_assistant.reload
    ownership = Captain::Conversation::AgentOwnership.new(conversation: @conversation, assistant: response_assistant)
    return if ownership.current?

    raise Captain::Conversation::ControlGenerationStaleError, 'Captain response agent no longer owns this conversation'
  end

  # The AI may hand the conversation to staff when the agent that acts may (its handoff tool is on); when no agent acts, when any
  # agent of the channel may.
  def handoff_tool_allowed?
    agents = response_assistant ? [response_assistant] : channel_graph.candidates
    agents.any? { |agent| agent.handoff_enabled? && agent.selected_agent_tool_ids.include?('handoff') }
  end

  def process_response
    sync_resolved_status_transition_fence!
    ensure_response_fence_current!(stage: 'response_processing')
    return unless current_buffer_state_valid?

    normalize_moderation_blocked_response!
    return process_non_public_response if non_public_response?

    normalize_blank_public_response!
    return process_failed_turn if failed_turn?

    clear_buffer_state_if_current if process_public_response
  end

  def process_public_response
    if handoff_requested?
      prepare_handoff_notice
      handoff_applied = process_action(handoff_action_name)
      account.increment_token_usage(@response.dig('usage', 'total_tokens')) if handoff_applied
      handoff_applied
    elsif conversation_allows_captain_response? || conversation_resolved_by_tool?
      process_pending_response
    else
      false
    end
  end

  def non_public_response?
    response_cancelled? || response_suppressed?
  end

  def process_non_public_response
    return process_cancelled_response if response_cancelled?

    process_suppressed_response
  end

  def process_suppressed_response
    account.increment_token_usage(@response.dig('usage', 'total_tokens'))
    clear_buffer_state_if_current
    Llm::EventBus.publish(
      'captain.response.suppressed',
      feature: 'assistant',
      runtime_mode: 'captain_runtime',
      account_id: account.id,
      assistant_id: response_assistant&.id,
      conversation_id: @conversation.id,
      communication_thread_id: @conversation.communication_thread&.id,
      job_id: job_id
    )
    finish_council_reply
    true
  end

  def response_suppressed?
    @response&.dig('response_suppressed') == true || @response&.dig('response_mode') == 'suppress'
  end

  def process_pending_response
    attachment_ids = response_attachment_ids
    return process_cancelled_response if response_cancelled?

    ensure_response_content_for_artifact_failure!(attachment_ids)

    with_response_persistence_lock(stage: 'response_persistence') do
      # These exits intentionally stop the full response persistence method after the cancellation cleanup.
      return process_cancelled_response unless current_buffer_state_valid?
      return process_cancelled_response if response_cancelled?

      ActiveRecord::Base.transaction do
        @created_outgoing_message = outgoing_message = create_messages(attachment_ids: attachment_ids)
        remember_pending_handoff_snapshot!(outgoing_message)
        schedule_first_follow_up(outgoing_message) unless defer_follow_up_for_post_reply_handoff?
        Rails.logger.info("[CAPTAIN][ResponseBuilderJob] Incrementing response usage for #{account.id}")
        account.increment_response_usage
        account.increment_token_usage(@response.dig('usage', 'total_tokens'))
      end
    end
    finish_council_reply
    true
  end

  # What follows a council reply, or the silence of a council whose parts had no text of their own.
  def finish_council_reply
    hand_off_after_agent_reply
    hand_off_after_council_reply
    note_council_parts
  end

  def defer_follow_up_for_post_reply_handoff?
    authorized_v2_handoff_after_reply? || @response&.dig('council_handoff').present?
  end

  def remember_pending_handoff_snapshot!(message)
    marker = pending_handoff_marker_from(message&.additional_attributes)
    return unless marker

    @pending_handoff_snapshot = { 'message_id' => message.id, 'marker' => marker.deep_dup }
  end

  def pending_handoff_marker_from(raw_attrs)
    marker = Message.attributes_hash(raw_attrs)[PENDING_POST_REPLY_HANDOFF_KEY]
    marker if marker.is_a?(Hash)
  end

  def hand_off_after_agent_reply
    return unless authorized_v2_handoff_after_reply?

    @current_handoff_token ||= pending_handoff_token_for(@created_outgoing_message)
    applied = process_action('v2_handoff_after_reply')
    settle_or_retry_post_reply_handoff!(@created_outgoing_message, applied: applied)
  rescue Captain::Conversation::ControlGenerationStaleError => e
    Rails.logger.info("[CAPTAIN][RunFence] Skipped post-reply handoff conversation_id=#{@conversation.id}: #{e.message}")
    settle_stale_post_reply_handoff!(@created_outgoing_message, e.message)
  rescue PostReplyHandoffError
    raise
  rescue StandardError => e
    log_error(e)
    next_step = apply_fallback_post_reply_handoff_transition!(@created_outgoing_message)
    return clear_pending_post_reply_handoff_marker!(@created_outgoing_message) if next_step.in?(%i[settled already_completed])

    raise PostReplyHandoffError, e.message
  end

  def settle_or_retry_post_reply_handoff!(message, applied:)
    return clear_pending_post_reply_handoff_marker!(message) if applied || non_pending_handoff_settled?
    return false if handoff_turn_superseded? && !unresolved_handoff_note_obligation?

    raise PostReplyHandoffError, 'Post-reply handoff remained unapplied while conversation stayed pending'
  end

  def settle_stale_post_reply_handoff!(message, reason)
    return clear_pending_post_reply_handoff_marker!(message) if non_pending_handoff_settled?
    return false if handoff_turn_superseded? && !unresolved_handoff_note_obligation?

    raise PostReplyHandoffError, reason
  end

  def non_pending_handoff_settled?(marker = nil)
    !@conversation.reload.pending? && !unresolved_handoff_note_obligation?(marker)
  end

  def handoff_turn_superseded?
    return true if Captain::Conversation::ControlService.human_response_after?(@conversation, @expected_last_message_id)
    return false if @expected_last_message_id.blank?

    latest_id = Captain::Conversation::ControlService.incoming_messages_scope(@conversation)
                                                     .reorder(created_at: :desc, id: :desc).pick(:id)
    latest_id.to_i > @expected_last_message_id.to_i
  end

  def apply_fallback_post_reply_handoff_transition!(message, fallback_marker = nil)
    guard = live_handoff_marker_guard(message, fallback_marker)
    result = bot_handoff_with_activity_reason(
      handoff_reason_for('v2_handoff_after_reply'), **handoff_context_for('v2_handoff_after_reply'), guard: guard
    ) { try_mark_pending_post_reply_handoff_transition_applied!(message) }
    return :already_completed if result == :already_completed
    return finish_applied_fallback_handoff! if result == :applied

    fallback_non_applied_step
  rescue Captain::Conversation::ControlGenerationStaleError => e
    Rails.logger.info("[CAPTAIN][RunFence] Skipped fallback post-reply handoff conversation_id=#{@conversation.id}: #{e.message}")
    fallback_non_applied_step
  rescue StandardError => e
    log_error(e)
    :retry_all
  end

  def live_handoff_marker_guard(message, fallback_marker)
    return unless message&.persisted? || fallback_marker.present?

    -> { fresh_pending_handoff_marker(message, fallback_marker).present? }
  end

  def finish_applied_fallback_handoff!
    remember_snapshot_transition_applied!
    record_staff_handoff
    :retry_note
  end

  def fallback_non_applied_step
    return :unapplied if @conversation.reload.pending?

    unresolved_handoff_note_obligation? ? :retry_note : :settled
  end

  def pending_post_reply_handoff_present?
    _msg, marker = locate_pending_post_reply_handoff
    marker.present?
  end

  def locate_pending_post_reply_handoff(reload: false)
    return @located_pending_handoff if defined?(@located_pending_handoff) && !reload

    @located_pending_handoff = find_correlated_pending_handoff_on_messages || fallback_snapshot_pending_handoff
  end

  def find_correlated_pending_handoff_on_messages
    attrs_sql = Message.attributes_object_sql('additional_attributes', Message.table_name)
    scope = @conversation.messages.outgoing.where(private: false)
                         .where("#{attrs_sql} ? :key", key: PENDING_POST_REPLY_HANDOFF_KEY)
                         .reorder(id: :desc)
    scope.each do |candidate|
      marker = pending_handoff_marker_from(candidate.additional_attributes)
      return [candidate, marker.deep_dup] if matching_pending_post_reply_handoff?(marker)
    end
    nil
  end

  def fallback_snapshot_pending_handoff
    return unless @pending_handoff_snapshot.is_a?(Hash)

    snapshot_msg_id = @pending_handoff_snapshot['message_id']
    return if snapshot_msg_id.present? && @conversation.messages.exists?(id: snapshot_msg_id)

    marker = @pending_handoff_snapshot['marker']
    marker.is_a?(Hash) ? [nil, marker.deep_dup] : nil
  end

  def matching_pending_post_reply_handoff?(marker)
    return false unless marker.is_a?(Hash)
    return marker['handoff_token'] == snapshot_handoff_token if matching_snapshot_token_required?(marker)
    return false if mismatched_marker_buffer_token?(marker)

    marker['incoming_message_id']&.to_i == @expected_last_message_id&.to_i
  end

  def snapshot_handoff_token
    @pending_handoff_snapshot&.dig('marker', 'handoff_token')
  end

  def matching_snapshot_token_required?(marker)
    snapshot_handoff_token.present? && marker['handoff_token'].present?
  end

  def mismatched_marker_buffer_token?(marker)
    @buffer_token.present? && marker['buffer_token'].present? && marker['buffer_token'] != @buffer_token
  end

  def resume_pending_post_reply_handoff!
    message, marker = locate_pending_post_reply_handoff(reload: true)
    return finish_already_completed_post_reply_handoff! if marker.blank?

    hydrate_context_from_pending_handoff_marker!(marker, message: message)
    outcome = complete_pending_post_reply_handoff!(message, marker)
    return finish_already_completed_post_reply_handoff! if outcome == :already_completed

    finish_resumed_post_reply_handoff!(message, marker, outcome: outcome)
  rescue Captain::Conversation::ControlGenerationStaleError => e
    Rails.logger.info("[CAPTAIN][RunFence] Skipped resumed post-reply handoff conversation_id=#{@conversation.id}: #{e.message}")
    finish_stale_resumed_post_reply_handoff!(message, marker, e.message)
  rescue PostReplyHandoffError
    raise
  rescue StandardError => e
    handle_resumed_post_reply_handoff_error!(e, message, marker)
  end

  def finish_already_completed_post_reply_handoff!
    @pending_handoff_snapshot = nil
    clear_buffer_state_if_current
    true
  end

  def finish_resumed_post_reply_handoff!(message, marker, outcome:)
    return settle_resumed_post_reply_handoff!(message, result: true) if outcome == true || non_pending_handoff_settled?(marker)
    return false if handoff_turn_superseded? && !unresolved_handoff_note_obligation?(marker)

    raise PostReplyHandoffError, 'Resumed post-reply handoff remained unapplied while conversation stayed pending'
  end

  def finish_stale_resumed_post_reply_handoff!(message, marker, reason)
    return settle_resumed_post_reply_handoff!(message, result: false) if non_pending_handoff_settled?(marker)
    return false if handoff_turn_superseded? && !unresolved_handoff_note_obligation?(marker)

    raise PostReplyHandoffError, reason
  end

  def settle_resumed_post_reply_handoff!(message, result:)
    clear_pending_post_reply_handoff_marker!(message)
    clear_buffer_state_if_current
    result
  end

  def handle_resumed_post_reply_handoff_error!(error, message, marker)
    log_error(error)
    fresh_marker = fresh_pending_handoff_marker(message, marker)
    return finish_already_completed_post_reply_handoff! if fresh_marker.blank?

    next_step = handoff_transition_applied?(fresh_marker) ? :retry_note : apply_fallback_post_reply_handoff_transition!(message, fresh_marker)
    return finish_already_completed_post_reply_handoff! if next_step == :already_completed
    return settle_resumed_post_reply_handoff!(message, result: false) if next_step == :settled

    raise PostReplyHandoffError, error.message
  end

  def hydrate_context_from_pending_handoff_marker!(marker, message: nil)
    @current_handoff_token = marker['handoff_token'].presence || pending_handoff_token_for(message)
    @expected_control_generation = marker['control_generation'] if marker.key?('control_generation')
    @expected_status_transition_id = marker['status_transition_id'] if marker.key?('status_transition_id')
    @response = hydrated_handoff_response(marker)
    @response_assistant = channel_graph.find(marker['agent_id']) if marker['agent_id'].present?
    Current.executed_by = response_assistant
  end

  def hydrated_handoff_response(marker)
    marker.slice(
      'agent_id', 'handoff_reason', 'reasoning', 'handoff_outcome_signal',
      'outcome_run_facts', 'captain_request_id', 'captain_trace'
    ).merge('handoff_tool_called' => true, 'handoff_authorized' => true).compact
  end

  def pending_handoff_token_for(message)
    return unless message

    marker = pending_handoff_marker_from(message.additional_attributes)
    (marker && marker['handoff_token'].presence) || "msg:#{message.id}"
  end

  def complete_pending_post_reply_handoff!(message, marker)
    @conversation.with_lock do
      active_marker = fresh_pending_handoff_marker(message, marker)
      next :already_completed if active_marker.blank?

      hydrate_context_from_pending_handoff_marker!(active_marker, message: message)
      if handoff_transition_applied?(active_marker)
        try_mark_pending_post_reply_handoff_transition_applied!(message) unless active_marker['transition_applied'] == true
        complete_pending_handoff_note_only!
        next true
      end

      process_action('v2_handoff_after_reply')
    end
  end

  def fresh_pending_handoff_marker(message, fallback_marker)
    return fallback_marker unless message&.persisted?

    row = Message.uncached { Message.where(id: message.id).pick(:id, :additional_attributes) }
    return fallback_marker unless row

    marker = pending_handoff_marker_from(row[1])
    marker if marker && matching_pending_post_reply_handoff?(marker)
  end

  def complete_pending_handoff_note_only!
    return if handoff_private_note_exists?(@current_handoff_token)

    I18n.with_locale(account.locale) { create_handoff_private_note }
  end

  def handoff_private_note_exists?(token)
    return false if token.blank?

    attrs_sql = Message.attributes_object_sql('additional_attributes', Message.table_name)
    @conversation.messages.where(private: true).exists?(["#{attrs_sql} ->> :key = :token", { key: HANDOFF_NOTE_TOKEN_KEY, token: token.to_s }])
  end

  def handoff_transition_applied?(marker = nil)
    return true if marker.to_h['transition_applied'] == true
    return true if snapshot_transition_applied_for?(marker)

    handoff_status_transition_exists?(@current_handoff_token)
  end

  def snapshot_transition_applied_for?(marker)
    snap = @pending_handoff_snapshot&.dig('marker')
    return false unless snap.is_a?(Hash) && snap['transition_applied'] == true
    return true if marker.blank? || marker['handoff_token'].blank?

    snap['handoff_token'] == marker['handoff_token']
  end

  def handoff_status_transition_exists?(token)
    return false if token.blank?

    @conversation.status_transitions.exists?(['metadata ->> :key = :token', { key: HANDOFF_NOTE_TOKEN_KEY, token: token.to_s }])
  end

  def unresolved_handoff_note_obligation?(marker = nil)
    handoff_transition_applied?(marker) && !handoff_private_note_exists?(@current_handoff_token)
  end

  def build_pending_handoff_marker
    @current_handoff_token ||= SecureRandom.uuid
    {
      'handoff_token' => @current_handoff_token,
      'buffer_token' => @buffer_token,
      'incoming_message_id' => @expected_last_message_id,
      'control_generation' => @expected_control_generation,
      'status_transition_id' => @expected_status_transition_id,
      'agent_id' => response_assistant&.id,
      'handoff_reason' => @response['handoff_reason'],
      'reasoning' => @response['reasoning'],
      'handoff_outcome_signal' => @response['handoff_outcome_signal'],
      'outcome_run_facts' => @response['outcome_run_facts'],
      'captain_request_id' => @response['captain_request_id'],
      'captain_trace' => @response['captain_trace'],
      'transition_applied' => false
    }.compact
  end

  def try_mark_pending_post_reply_handoff_transition_applied!(message)
    ActiveRecord::Base.transaction(requires_new: true) do
      mark_pending_post_reply_handoff_transition_applied!(message)
    end
  rescue StandardError => e
    log_error(e)
  end

  def remember_snapshot_transition_applied!
    return unless @pending_handoff_snapshot.is_a?(Hash) && @pending_handoff_snapshot['marker'].is_a?(Hash)

    @pending_handoff_snapshot['marker']['transition_applied'] = true
  end

  def mark_pending_post_reply_handoff_transition_applied!(message)
    update_pending_post_reply_handoff_marker!(message) do |attrs|
      next false unless attrs[PENDING_POST_REPLY_HANDOFF_KEY].is_a?(Hash)

      attrs[PENDING_POST_REPLY_HANDOFF_KEY]['transition_applied'] = true
      @pending_handoff_snapshot = { 'message_id' => message.id, 'marker' => attrs[PENDING_POST_REPLY_HANDOFF_KEY].deep_dup }
      true
    end
  end

  def clear_pending_post_reply_handoff_marker!(message)
    @pending_handoff_snapshot = nil
    update_pending_post_reply_handoff_marker!(message) do |attrs|
      next false unless attrs.key?(PENDING_POST_REPLY_HANDOFF_KEY)

      attrs.delete(PENDING_POST_REPLY_HANDOFF_KEY)
      true
    end
  end

  def update_pending_post_reply_handoff_marker!(message)
    return unless message&.persisted?

    message.with_lock do
      attrs = Message.attributes_hash(message.additional_attributes).deep_dup
      next unless yield(attrs)

      message.update_columns(additional_attributes: attrs) # rubocop:disable Rails/SkipsModelValidations
    end
  rescue ActiveRecord::RecordNotFound
    nil
  end

  def finalize_exhausted_post_reply_handoff!(error = nil)
    ensure_context_from_arguments!
    return if @conversation.blank?

    msg, marker = locate_pending_post_reply_handoff(reload: true)
    return finish_already_completed_post_reply_handoff! if marker.blank?

    hydrate_context_from_pending_handoff_marker!(marker, message: msg)
    outcome = attempt_final_post_reply_handoff!(msg, marker)
    settle_or_escalate_exhausted_handoff!(msg, outcome, error)
  end

  def ensure_context_from_arguments!
    return if @conversation.present?

    conv, _legacy, opts = arguments
    return unless conv.is_a?(Conversation)

    kw = opts.is_a?(Hash) ? opts.symbolize_keys : {}
    initialize_response_context(conv, kw[:buffer_token], kw[:expected_last_message_id], kw[:expected_control_generation])
  end

  def attempt_final_post_reply_handoff!(msg, marker)
    fresh_marker = fresh_pending_handoff_marker(msg, marker)
    return :already_completed if fresh_marker.blank?

    step = apply_fallback_post_reply_handoff_transition!(msg, fresh_marker) if @conversation.reload.pending?
    return :already_completed if step == :already_completed
    return :pending if @conversation.reload.pending?
    return :settled unless final_handoff_note_required?(fresh_marker, step)

    complete_final_handoff_note!(msg, fresh_marker)
  rescue StandardError => e
    log_error(e)
    :note_failed
  end

  def complete_final_handoff_note!(msg, fallback_marker)
    @conversation.with_lock do
      next :already_completed if fresh_pending_handoff_marker(msg, fallback_marker).blank?

      complete_pending_handoff_note_only!
      :settled
    end
  end

  def final_handoff_note_required?(marker, step)
    @current_handoff_token.present? && (handoff_transition_applied?(marker) || step == :retry_note)
  end

  def settle_or_escalate_exhausted_handoff!(msg, outcome, error)
    return finish_already_completed_post_reply_handoff! if outcome == :already_completed
    return escalate_unapplied_post_reply_handoff!(error, outcome) unless outcome == :settled

    clear_pending_post_reply_handoff_marker!(msg)
    clear_buffer_state_if_current
  end

  def escalate_unapplied_post_reply_handoff!(error, outcome)
    err = error || PostReplyHandoffError.new("Post-reply handoff retries exhausted (#{outcome})")
    log_error(err)
    Rails.logger.error(
      "[CAPTAIN][Handoff] Exhausted post-reply handoff (#{outcome}) conversation_id=#{@conversation.id}: #{err.class}: #{err.message}"
    )
    raise err
  end

  # A council reply leaves out the part that could not be resolved, and the conversation is handed to staff after it.
  # The handoff adds one staff note and the clinic's configured customer notice, when enabled.
  # A part that failed technically is not mentioned in the reply. Its handoff does not depend on the handoff tool.
  def hand_off_after_council_reply
    request = @response&.dig('council_handoff')
    return if request.blank?

    technical = request['technical'] == true
    return unless technical || council_handoff_allowed?

    prepare_handoff_notice
    @response['handoff_reason'] = council_handoff_reason(request, technical)
    @council_handoff_applied = process_action('council_handoff')
  rescue Captain::Conversation::ControlGenerationStaleError => e
    Rails.logger.info("[CAPTAIN][RunFence] Skipped council handoff conversation_id=#{@conversation.id}: #{e.message}")
  rescue StandardError => e
    # The customer already has the reply. A failed handoff must not run the failed-turn path (a second public message).
    log_error(e)
  end

  def council_handoff_allowed?
    handoff_tool_allowed?
  end

  # The staff-facing reason: what was left unanswered (the parts, else the reason the planning agent gave when it asked for staff),
  # or what failed technically (names and codes, no arguments, no patient).
  def council_handoff_reason(request, technical)
    I18n.with_locale(account.locale) do
      if technical
        I18n.t('captain.coordination.technical_failure_note', details: technical_failure_details(request['failures']))
      else
        unanswered = council_note_parts(request['parts']).presence || council_note_parts([request['staff_reason']]).presence
        I18n.t('captain.coordination.unresolved_handoff', parts: unanswered || request['reason'])
      end
    end
  end

  # A private note for staff that the council asked for, apart from a handoff: the actions that no text told the patient about,
  # and the parts nobody will answer because the conversation cannot go to staff. Requests, no patient data.
  def note_council_parts
    return if @council_handoff_applied

    note = @response&.dig('council_note')
    return if note.blank?

    I18n.with_locale(account.locale) do
      { 'unreported' => 'unreported_action_note', 'unanswered' => 'unresolved_handoff' }.each do |kind, key|
        parts = council_note_parts(note[kind])
        create_private_note(I18n.t("captain.coordination.#{key}", parts: parts)) if parts.present?
      end
    end
  rescue StandardError => e
    # The customer already has the reply, and the action is on record: a failed note must not run the failed-turn path.
    log_error(e)
  end

  def council_note_parts(parts)
    Array(parts).map { |part| part.to_s.squish.first(160) }.reject(&:blank?).join('; ')
  end

  def technical_failure_details(failures)
    Array(failures).map { |failure| technical_failure_label(failure) }.uniq.join('; ').presence || 'unknown'
  end

  def technical_failure_label(failure)
    failure = failure.to_h
    [failure['tool'], failure['stage'], failure['reason']].filter_map { |value| value.to_s.squish.first(80).presence }.join(' / ')
  end

  def with_response_persistence_lock(stage:)
    @conversation.with_lock do
      @conversation.with_captain_control_lock do
        Telephony::AiVoice::AssistantAssignmentLock.acquire!(@conversation.inbox_id)
        # Response accounting updates this row; lock it before rollout, as provider/tool boundaries do.
        @conversation.account.lock!
        ensure_response_fence_current!(stage: stage)
        ensure_rollout_actors_live!
        yield
      end
    end
  end

  def ensure_rollout_actors_live!
    contributors = Array(@response.to_h['council_contributors']).map { |actor| actor.to_h.with_indifferent_access[:id] }
    ids = [response_assistant&.id, *contributors].compact.uniq
    actors = ids.map { |id| channel_graph.find(id) || raise(Captain::Conversation::ControlGenerationStaleError, 'rollout_actor_missing') }
    rollout_ids = actors.map { |actor| Captain::Rollout.for(actor).id }
    Captain::Rollout.where(id: rollout_ids).order(:id).lock.load
    actors.each { |actor| Captain::RolloutRuntime.ensure_live!(@conversation, actor) }
  end

  def sync_resolved_status_transition_fence!
    return unless v2_resolve_tool_fired?
    return if @response['resolved_status_transition_id'].blank? || @expected_status_transition_id.blank?

    @expected_status_transition_id = @response['resolved_status_transition_id']
  end

  def ensure_response_fence_current!(stage:)
    ensure_response_actor_current! if @response_assistant
    Captain::Conversation::RunFenceService.new(
      assistant: response_assistant,
      state: {
        account_id: account.id,
        assistant_id: response_assistant&.id,
        conversation: { id: @conversation.id },
        captain_response_fence: response_fence,
        captain_resolved_by_tool: v2_resolve_tool_fired?
      },
      stage: stage
    ).ensure_current!
  end

  def response_fence
    {
      control_generation: @expected_control_generation,
      status_transition_id: @expected_status_transition_id,
      buffer_token: @buffer_token,
      last_message_id: @expected_last_message_id
    }.compact
  end

  def collect_previous_messages
    messages, protected_ids = history_messages
    budget = Captain::Conversation::HistoryBudget.new
    reference_time = Time.current

    messages.each_with_index.to_a.reverse.filter_map do |message, index|
      history_entry(message, messages, index, budget, protected_ids, reference_time)
    end.reverse
  end

  def history_messages
    scope = conversation_messages_scope
    latest_inbound = scope.where(message_type: :incoming).reorder(created_at: :desc, id: :desc).first
    cutoff = (latest_inbound&.created_at || Time.current) - Captain::Memory::TimeContext::DEFAULT_HISTORY_LOOKBACK
    messages = scope.where('messages.created_at >= ?', cutoff).reorder(created_at: :desc, id: :desc).limit(history_message_limit).to_a.reverse
    required = required_history_messages(scope, messages, latest_inbound: latest_inbound)
    append_required_messages!(messages, required)
    messages.sort_by! { |message| [message.created_at, message.id] }
    ActiveRecord::Associations::Preloader.new(records: messages, associations: :conversation).call
    sync_customer_profile(messages)
    [messages, required.map(&:id).uniq]
  end

  def append_required_messages!(messages, required)
    ids = messages.to_set(&:id)
    required.compact.each do |message|
      next if ids.include?(message.id)

      messages << message
      ids << message.id
    end
  end

  def required_history_messages(scope, recent_messages, latest_inbound: nil)
    latest_inbound ||= scope.where(message_type: :incoming).reorder(created_at: :desc, id: :desc).first
    quoted_replies = Captain::Conversation::ContextMemory.quoted_reply_messages(scope, recent_messages: recent_messages)
    ([latest_inbound] + quoted_replies).compact.uniq(&:id)
  end

  def history_entry(message, messages, index, budget, protected_ids, reference_time = Time.current) # rubocop:disable Metrics/ParameterLists
    previous_assistant_message = previous_assistant_message_for(messages, index)
    message_hash = {
      content: prepare_multimodal_message_content(message, previous_assistant_message: previous_assistant_message, budget: budget),
      role: determine_role(message)
    }
    is_protected = protected_ids.include?(message.id)
    return unless budget.include_message?(message_hash[:content], protected: is_protected)

    message_hash[:protected] = true if is_protected
    # The runner writes each message after its send time (see Captain::Assistant::RunPayloadHelper#stamped_content).
    message_hash[:sent_at] = message.created_at

    agent_name = message_agent_name_for_history(message)
    message_hash[:agent_name] = agent_name if agent_name.present?
    annotate_history_memory!(message_hash, message, reference_time)

    message_hash
  end

  def annotate_history_memory!(message_hash, message, reference_time)
    Captain::Memory::TimeContext.annotate_history_entry!(
      message_hash, message, now: reference_time, time_zone: @conversation&.inbox&.timezone
    )
  end

  def sync_customer_profile(messages)
    contact = @conversation&.contact
    return if messages.blank? || !Captain::Memory::CustomerProfileStore.valid_conversation_contact?(
      conversation: @conversation, contact: contact, account: @conversation&.account
    )

    Captain::Memory::CustomerProfileStore.sync_from_messages!(
      contact,
      messages: messages,
      time_zone: @conversation.inbox&.timezone,
      now: Time.current,
      account: @conversation.account,
      conversation: @conversation
    )
  rescue StandardError => e
    Rails.logger.warn("Captain memory profile sync skipped: #{e.class}: #{e.message}")
  end

  def conversation_messages_scope
    Captain::Conversation::ContextMemory.exclude_cross_inbox_campaign_broadcasts(
      Captain::Conversation::ControlService
        .messages_scope(@conversation)
        .where(message_type: [:incoming, :outgoing])
        .where(private: false),
      conversation: @conversation
    )
  end

  def history_message_limit
    Captain::Assistant::HISTORY_MESSAGE_LIMIT
  end

  def determine_role(message)
    message.message_type == 'incoming' ? 'user' : 'assistant'
  end

  def prepare_multimodal_message_content(message, previous_assistant_message: nil, budget: nil)
    message_builder = Captain::OpenAiMessageBuilderService.new(message: message, budget: budget)
    content = message_builder.generate_content
    return content unless receipt_image_after_request?(message, previous_assistant_message)

    append_receipt_attachment_context(content)
  end

  def previous_assistant_message_for(messages, index)
    messages.first(index).reverse.find { |message| message.message_type == 'outgoing' }
  end

  def receipt_image_after_request?(message, previous_assistant_message)
    return false unless message.message_type == 'incoming'
    return false unless previous_assistant_message&.content.to_s.match?(RECEIPT_REQUEST_PATTERN)

    message.attachments.exists?(file_type: :image)
  end

  def append_receipt_attachment_context(content)
    context_part = { type: 'text', text: RECEIPT_ATTACHMENT_CONTEXT }
    return [context_part, *content] if content.is_a?(Array)

    [context_part, { type: 'text', text: content.to_s }]
  end

  def wait_for_audio_transcriptions
    return unless account.audio_transcriptions_enabled?
    return unless Captain::AccountSettings.new(account).section('understanding')['voice_messages']
    return unless pending_audio_transcription?

    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + AUDIO_TRANSCRIPTION_WAIT_TIMEOUT.to_f

    while pending_audio_transcription?
      break if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

      sleep AUDIO_TRANSCRIPTION_WAIT_INTERVAL.to_f
    end
  end

  def pending_audio_transcription?
    incoming_messages_pending_response.any? do |message|
      message.attachments.any? do |attachment|
        attachment.file_type == 'audio' && attachment.meta.to_h['transcribed_text'].blank?
      end
    end
  end

  def wait_for_document_parsing
    return unless Messages::DocumentParsingService.enabled_for_account?(account)
    return unless pending_document_parsing?

    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + DOCUMENT_PARSE_WAIT_TIMEOUT.to_f

    while pending_document_parsing?
      break if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

      sleep DOCUMENT_PARSE_WAIT_INTERVAL.to_f
    end
  end

  def pending_document_parsing?
    incoming_messages_pending_response.any? do |message|
      message.attachments.any? do |attachment|
        Messages::DocumentParsingService.pending_attachment?(attachment, account: account)
      end
    end
  end

  def incoming_messages_pending_response
    messages = conversation_messages_scope.includes(:attachments).to_a
    latest_outgoing_at = messages.select { |message| message.message_type == 'outgoing' }.filter_map(&:created_at).max

    messages.select do |message|
      message.message_type == 'incoming' && (latest_outgoing_at.blank? || message.created_at > latest_outgoing_at)
    end
  end

  def handoff_requested?
    authorized_v2_handoff_requested?
  end

  # A handoff the agent asked for with its handoff tool, or the router's decision that the patient asked for a live staff member
  # (routing_handoff): both need an agent that may hand conversations to staff.
  def authorized_v2_handoff_authorized?
    handoff_tool_allowed? &&
      ActiveModel::Type::Boolean.new.cast(@response['handoff_authorized']) &&
      (v2_handoff_tool_fired? || routing_handoff?)
  end

  def authorized_v2_handoff_requested?
    authorized_v2_handoff_authorized? && @response['response'] == 'conversation_handoff'
  end

  def authorized_v2_handoff_after_reply?
    authorized_v2_handoff_authorized? &&
      @response['response'].to_s.strip.present? &&
      ['conversation_handoff', PROVIDER_ERROR_HANDOFF_RESPONSE].exclude?(@response['response'].to_s)
  end

  def routing_handoff?
    ActiveModel::Type::Boolean.new.cast(@response&.[]('routing_handoff'))
  end

  def response_cancelled?
    assistant_cancelled_response? || manager_cancelled_response? || unauthorized_handoff_response?
  end

  def unauthorized_handoff_response?
    @response&.[]('response') == 'conversation_handoff' && !authorized_v2_handoff_requested?
  end

  def assistant_cancelled_response?
    return false if @response.blank?

    ActiveModel::Type::Boolean.new.cast(@response['response_cancelled']) || @response['response'] == 'response_cancelled'
  end

  def manager_cancelled_response?
    return false if @conversation.blank?

    response_cancellation_service.cancelled?(
      buffer_token: @buffer_token,
      expected_last_message_id: @expected_last_message_id,
      expected_control_generation: @expected_control_generation,
      expected_status_transition_id: @expected_status_transition_id
    )
  end

  def process_cancelled_response
    account.increment_token_usage(@response.dig('usage', 'total_tokens')) if @response&.dig('usage', 'total_tokens').present?
    clear_buffer_state_if_current
    response_cancellation_service.clear_if_current!(
      buffer_token: @buffer_token,
      expected_last_message_id: @expected_last_message_id,
      expected_control_generation: @expected_control_generation,
      expected_status_transition_id: @expected_status_transition_id
    )
    true
  end

  def response_cancellation_service
    @response_cancellation_service ||= Captain::Conversation::ResponseCancellationService.new(conversation: @conversation)
  end

  def handoff_action_name
    v2_handoff_tool_fired? ? 'v2_handoff' : 'handoff'
  end

  # The runtime reports every turn without a valid reply the same way: provider
  # or runtime errors, a blank reply and semantic output errors, including the
  # model's own "conversation_handoff" value without the handoff tool.
  def failed_turn?
    @response['response'] == PROVIDER_ERROR_HANDOFF_RESPONSE
  end

  def process_failed_turn
    handoff_failed_turn
    clear_buffer_state_if_current
    true
  end

  # System safety net: the customer got no reply and the conversation must not
  # stay pending unseen. This is not an AI handoff request, so it does not depend
  # on the handoff tool. It is fenced like every Captain result: a human reply,
  # a status or control change, or a newer customer message wins.
  def handoff_failed_turn
    prepare_handoff_notice if failed_turn_customer_notice_allowed?
    result = @conversation.with_captain_activity_context(reason: provider_error_note_content, reason_type: :inference) do
      with_response_persistence_lock(stage: 'failed_turn_handoff') do
        audit = outcome_reason_config.pending_transition_options(:handoff, explanation: provider_error_note_content).fetch(:audit)
        audit[:metadata][:outcome_run_facts] = @response['outcome_run_facts'] if @response['outcome_run_facts'].present?
        @conversation.bot_handoff!(
          actor: response_assistant, source: 'system', fence: current_response_fence,
          audit: audit.merge(handoff: { reason: provider_error_note_content })
        ) do
          create_failed_turn_notifications
        end
      end
    end
    record_staff_handoff if result == :applied
    result
  rescue Captain::Conversation::ControlGenerationStaleError => e
    Rails.logger.info("[CAPTAIN][RunFence] Skipped failed-turn handoff conversation_id=#{@conversation.id}: #{e.message}")
    nil
  end

  def create_failed_turn_notifications
    I18n.with_locale(account.locale) do
      create_provider_error_private_note
      handoff_notice_service.perform if failed_turn_customer_notice_allowed?
    end
  end

  # Provider/runtime error handoffs are silent in both live channels and Playground; only safety-blocked turns
  # (reported as conversation_handoff with MODERATION_BLOCKED_KEY) share the configured customer handoff notice.
  def failed_turn_customer_notice_allowed?
    @response&.dig(MODERATION_BLOCKED_KEY) == true
  end

  def prepare_handoff_notice
    handoff_notice_service.prepare
  rescue StandardError => e
    Rails.logger.warn("[CAPTAIN][CustomerNotice] could not prepare handoff notice: #{e.class.name}")
  end

  def handoff_notice_service
    @handoff_notice_service ||= Captain::SystemHandoffMessageService.new(conversation: @conversation, agent: response_assistant)
  end

  # A turn the safety policy blocked, or could not check, has no reply to send.
  # The runtime reports it with the handoff value but without the handoff tool,
  # so it is a failed turn for the system safety net, not an AI handoff request.
  def normalize_moderation_blocked_response!
    return unless @response&.[]('response') == 'conversation_handoff' && @response[MODERATION_BLOCKED_KEY] == true

    @response = provider_fallback_response(error_class: 'Llm::SafetyPolicy', error_message: @response['reasoning'].to_s)
                .merge(MODERATION_BLOCKED_KEY => true, 'safety_reason' => @response['safety_reason'])
  end

  def normalize_blank_public_response!
    return unless blank_public_response?

    @response = provider_fallback_response(
      error_class: Captain::Assistant::AgentRunnerService::BlankResponseError.name,
      error_message: 'Assistant runtime returned a blank response'
    )
  end

  def blank_public_response?
    return false if @response.blank?
    return false if handoff_requested?
    return false if response_artifact_ids.present?

    @response['response'].blank?
  end

  def v2_handoff_tool_fired?
    @response&.[]('handoff_tool_called')
  end

  def v2_resolve_tool_fired?
    ActiveModel::Type::Boolean.new.cast(@response&.[]('resolve_tool_called'))
  end

  def conversation_resolved_by_tool?
    v2_resolve_tool_fired? && @conversation.resolved?
  end

  def process_action(action)
    result = bot_handoff_with_activity_reason(
      handoff_reason_for(action),
      **handoff_context_for(action)
    ) do
      create_action_notifications(action)
    end
    record_staff_handoff if result == :applied
    result == :applied
  end

  def record_staff_handoff
    Llm::EventBus.publish('captain.agent.staff_handoff',
                          account_id: account.id, assistant_id: response_assistant&.id, conversation_id: @conversation.id,
                          request_id: @response['captain_request_id'], run_source: 'live', feature: 'assistant')
  end

  def handoff_reason_for(_action)
    handoff_activity_reason
  end

  def handoff_context_for(_action)
    { status_reason: handoff_status_reason, audit: handoff_transition_audit, reason_type: nil }
  end

  def create_action_notifications(action)
    case action
    when 'handoff', 'v2_handoff' then create_handoff_notifications
    when 'v2_handoff_after_reply' then I18n.with_locale(account.locale) { create_handoff_private_note }
    when 'council_handoff' then create_council_handoff_notifications
    end
  end

  def create_council_handoff_notifications
    I18n.with_locale(account.locale) do
      create_private_note(council_handoff_note_content)
      handoff_notice_service.perform
    end
  end

  def council_handoff_note_content
    reason = @response['handoff_reason'].to_s.strip.presence || DEFAULT_HANDOFF_PRIVATE_NOTE
    note = @response['council_note'].to_h
    details = %w[unreported unanswered].filter_map do |kind|
      parts = council_note_parts(note[kind])
      I18n.t("captain.coordination.#{kind == 'unreported' ? 'unreported_action_note' : 'unresolved_handoff'}", parts: parts) if parts.present?
    end
    ([reason] + details).join("\n")
  end

  def create_handoff_notifications
    I18n.with_locale(account.locale) do
      create_handoff_private_note
      handoff_notice_service.perform
    end
  end

  def bot_handoff_with_activity_reason(reason = handoff_activity_reason, status_reason: handoff_status_reason, reason_type: nil,
                                       audit: {}, guard: nil, &)
    source = status_reason.present? ? 'captain' : 'system'
    handoff = -> { execute_locked_bot_handoff(status_reason: status_reason, source: source, audit: audit, guard: guard, &) }
    return handoff.call if reason.blank?

    @conversation.with_captain_activity_context(
      reason: reason, reason_type: reason_type || (v2_handoff_tool_fired? ? :tool : :inference), &handoff
    )
  end

  def execute_locked_bot_handoff(status_reason:, source:, audit:, guard:, &)
    with_response_persistence_lock(stage: 'response_handoff') do
      next :already_completed if guard && !guard.call

      @conversation.bot_handoff!(
        status_reason: status_reason, actor: response_assistant, source: source, fence: current_response_fence,
        audit: audit.merge(handoff: { source: handoff_webhook_source, reason: @response['handoff_reason'] }), &
      )
    end
  end

  def handoff_webhook_source
    return 'tool' if v2_handoff_tool_fired?
    return 'router' if routing_handoff?

    'system'
  end

  def current_response_fence
    {
      control_generation: @expected_control_generation,
      status_transition_id: @expected_status_transition_id,
      last_message_id: @expected_last_message_id
    }.compact
  end

  def handoff_activity_reason
    @response['handoff_reason'].to_s.strip.presence || @response['reasoning'].to_s.strip.presence
  end

  def handoff_status_reason
    outcome_reason_config.pending_label
  end

  def outcome_reason_config
    @outcome_reason_config ||= Captain::OutcomeReasonConfig.new(response_assistant, account: account)
  end

  def handoff_transition_audit
    audit = outcome_reason_config.pending_transition_options(
      :handoff,
      explanation: handoff_activity_reason,
      signal: v2_handoff_tool_fired? || routing_handoff? ? @response['handoff_outcome_signal'] : nil
    ).fetch(:audit, {})
    audit[:metadata] ||= {}
    audit[:metadata][:outcome_run_facts] = @response['outcome_run_facts'] if @response['outcome_run_facts'].present?
    audit[:metadata][HANDOFF_NOTE_TOKEN_KEY.to_sym] = @current_handoff_token if @current_handoff_token.present?
    audit
  end

  def create_handoff_private_note
    return if @current_handoff_token.present? && handoff_private_note_exists?(@current_handoff_token)

    reason = @response['handoff_reason'].to_s.strip.presence || DEFAULT_HANDOFF_PRIVATE_NOTE
    create_private_note(reason)
  end

  def schedule_first_follow_up(outgoing_message)
    return if @conversation.resolved?
    return schedule_council_follow_ups(outgoing_message) if @response['council_contributors'].present?
    return if response_assistant.blank?

    settings = response_assistant.config.to_h.deep_stringify_keys.fetch('follow_up_settings', {}).to_h
    first_step = Array(settings['steps']).first.to_h.deep_stringify_keys
    delay_seconds = first_step['delay_seconds'].to_i
    return unless first_step_schedulable?(settings, first_step, outgoing_message, delay_seconds)

    Captain::Conversation::FollowUpJob.schedule!(
      conversation: @conversation,
      assistant: response_assistant,
      anchor_message: outgoing_message,
      step: { index: 0, delay_seconds: delay_seconds },
      control_fence: current_response_fence
    )
  end

  def schedule_council_follow_ups(outgoing_message)
    return unless account.feature_enabled?('captain_integration')

    session = Captain::Conversation::AgentSession.new(conversation: @conversation).read
    Array(@response['part_refs']).each do |ref|
      part = Array(session['parts']).find { |item| item['id'] == ref['id'] && item['version'].to_i == ref['version'].to_i }
      next unless part && part['state'].in?(%w[answered waiting_customer done])

      actor = channel_graph.find(part['executor_agent_id'])
      next unless actor

      settings = actor.config.to_h.deep_stringify_keys.fetch('follow_up_settings', {}).to_h
      first_step = Array(settings['steps']).first.to_h.deep_stringify_keys
      delay = first_step['delay_seconds'].to_i
      next unless settings['enabled'] == true && delay.positive? && follow_up_step_configured?(settings, first_step)

      Captain::Conversation::FollowUpJob.schedule!(
        conversation: @conversation, assistant: actor, anchor_message: outgoing_message,
        step: { index: 0, delay_seconds: delay }, control_fence: current_response_fence, part_ref: ref
      )
    end
  end

  def first_step_schedulable?(settings, step, outgoing_message, delay_seconds)
    settings['enabled'] == true && outgoing_message.present? && delay_seconds.positive? &&
      assistant_can_schedule_follow_up? && follow_up_step_configured?(settings, step)
  end

  def assistant_can_schedule_follow_up?
    response_assistant.external_agent? && response_assistant.active? && account.feature_enabled?('captain_integration') &&
      Captain::Conversation::AgentOwnership.new(conversation: @conversation, assistant: response_assistant).current?
  end

  def follow_up_step_configured?(settings, step)
    static_step = step['mode'].to_s == 'static' || (step['mode'].blank? && step['message'].present?)
    return step['message'].to_s.strip.present? if static_step

    settings['prompt'].to_s.strip.present? && step['objective'].to_s.strip.present?
  end

  def create_messages(attachment_ids: [])
    validate_message_content!(@response['response'], attachment_ids: attachment_ids)
    return create_split_attachment_messages(attachment_ids) if split_response_attachments?(attachment_ids)

    create_outgoing_message(
      @response['response'],
      agent_name: @response['agent_name'],
      attachment_ids: attachment_ids,
      captain_reply: true
    )
  end

  def create_split_attachment_messages(attachment_ids)
    first_attachment_id, *remaining_attachment_ids = Array(attachment_ids)
    first_message = create_outgoing_message(
      @response['response'],
      agent_name: @response['agent_name'],
      attachment_ids: [first_attachment_id],
      captain_reply: true
    )

    remaining_attachment_ids.each do |attachment_id|
      create_outgoing_message(
        nil,
        agent_name: @response['agent_name'],
        attachment_ids: [attachment_id],
        include_trace: false
      )
    end

    first_message
  end

  def create_provider_error_private_note
    create_private_note(provider_error_note_content)
  end

  def provider_error_note_content
    return CUSTOM_GUARDRAIL_HANDOFF_NOTE if @response&.dig(CUSTOM_GUARDRAIL_KEY).is_a?(Hash)
    return technical_failure_note if @response&.dig('technical_failure').present?
    return SAFETY_HANDOFF_NOTES.fetch(@response['safety_reason'], MODERATION_HANDOFF_NOTE) if @response&.dig(MODERATION_BLOCKED_KEY) == true

    FAILED_TURN_HANDOFF_NOTE
  end

  def missing_routing_cards?
    @response&.dig('technical_failure', 'reason') == 'no_routing_cards'
  end

  def missing_routing_cards_notice
    I18n.with_locale(account.locale) { I18n.t('captain.reply_suggestion.errors.no_routing_cards') }
  end

  # A tool of the agent failed technically and the customer got no reply: the note says which tool and what kind of failure, and
  # which actions had already been performed, so that staff know the state of the request. Names and codes only.
  def technical_failure_note
    return missing_routing_cards_notice if missing_routing_cards?

    failure = @response['technical_failure'].to_h
    note = "Automatic reply was stopped by a technical error (#{technical_failure_label(failure)}). Handoff to human agent was triggered."
    completed = Array(failure['completed']).map { |name| name.to_s.first(80) }.uniq
    completed.any? ? "#{note} Completed before the error: #{completed.join(', ')}." : note
  end

  def validate_message_content!(content, attachment_ids: [])
    raise ArgumentError, 'Message content cannot be blank' if content.blank? && attachment_ids.blank?
  end

  def create_outgoing_message(message_content, options = {})
    options = options.symbolize_keys
    message = build_outgoing_message(message_content, options)
    Array(options[:attachment_ids]).each { |attachment_id| build_message_attachment(message, attachment_id) }
    message.save!
    record_part_delivery(message) if options[:captain_reply]
    message
  end

  def record_part_delivery(message)
    refs = Array(@response['part_refs'])
    return if refs.empty?

    session = Captain::Conversation::AgentSession.new(conversation: @conversation)
    session.change do |data|
      refs.each do |ref|
        part = Array(data['parts']).find { |item| item['id'] == ref['id'] && item['version'].to_i == ref['version'].to_i }
        next unless part

        part['delivered'] ||= []
        next if part['delivered'].any? { |delivery| delivery['message_id'] == message.id }

        # The version is recorded: a new version of the part starts with the deliveries of the one before it, and only a delivery
        # of its own version tells that its action reached the customer (see PartRegistry.undelivered_outcomes).
        part['delivered'] << { 'message_id' => message.id, 'content' => message.content.to_s,
                               'at' => message.created_at.iso8601, 'version' => part['version'].to_i }
      end
    end
  end

  def build_outgoing_message(message_content, options)
    @conversation.messages.build(
      message_type: :outgoing,
      account_id: account.id,
      inbox_id: inbox.id,
      sender: response_assistant,
      content: message_content,
      content_attributes: council_content_attributes(options),
      additional_attributes: additional_message_attributes(
        agent_name: options[:agent_name],
        include_trace: options.fetch(:include_trace, true),
        captain_reply: options.fetch(:captain_reply, false)
      ),
      preserve_waiting_since: options.fetch(:preserve_waiting_since, false)
    )
  end

  def council_content_attributes(options)
    return {} unless options.fetch(:captain_reply, false)

    contributors = @response&.dig('council_contributors')
    contributors.present? ? { council_contributors: contributors } : {}
  end

  def additional_message_attributes(agent_name:, include_trace:, captain_reply: false)
    {}.tap do |attributes|
      add_agent_name_attributes(attributes, agent_name)
      add_captain_reply_attributes(attributes) if captain_reply
      attributes[:captain_trace] = @response['captain_trace'] if include_trace && @response&.dig('captain_trace').present?
    end
  end

  def add_captain_reply_attributes(attributes)
    attributes[:captain_ai_reply] = captain_ai_reply_marker
    attributes[:captain_part_refs] = @response['part_refs'] if @response&.dig('part_refs').present?
    attributes[PENDING_POST_REPLY_HANDOFF_KEY.to_sym] = build_pending_handoff_marker if authorized_v2_handoff_after_reply?
  end

  # Names the agent that wrote the reply; a reply no agent wrote (nobody holds the conversation) is the AI's own and names none.
  def captain_ai_reply_marker
    { assistant_id: response_assistant&.id }.compact
  end

  def add_agent_name_attributes(attributes, agent_name)
    return if agent_name.blank?

    attributes[:agent_name] = agent_name
    display_agent_name = display_agent_name_for(agent_name)
    attributes[:agentName] = display_agent_name if display_agent_name.present?
  end

  def split_response_attachments?(attachment_ids)
    Array(attachment_ids).many? && SINGLE_ATTACHMENT_MESSAGE_CHANNELS.include?(inbox.channel_type)
  end

  def build_message_attachment(message, attachment_id)
    attachment = message.attachments.build(
      account_id: message.account_id,
      file: attachment_id
    )
    attachment.file_type = file_type_by_signed_id(attachment_id)
  end

  def response_attachment_ids
    artifact_ids = response_artifact_ids
    return [] if artifact_ids.blank?

    attachment_resolver.resolve(artifact_ids: artifact_ids)
  rescue Captain::Tools::DocumentArtifactToken::InvalidToken,
         Captain::Tools::HttpArtifactToken::InvalidToken,
         Captain::Tools::HttpArtifactMaterializer::DownloadError,
         AccountLimits::StorageUsageService::LimitExceeded,
         ArgumentError => e
    remember_artifact_resolution_error(e)
    []
  end

  def ensure_response_content_for_artifact_failure!(attachment_ids)
    return if attachment_ids.present?
    return if @artifact_resolution_error.blank?
    return if @response['response'].present?

    @response['response'] = ARTIFACT_UNAVAILABLE_RESPONSE
  end

  def remember_artifact_resolution_error(error)
    @artifact_resolution_error ||= error
    Rails.logger.warn(
      "[CAPTAIN][ARTIFACT] Skipping unavailable response artifact: #{error.class} #{error.message} " \
      "conversation_id=#{@conversation.id} assistant_id=#{response_assistant&.id} account_id=#{account.id}"
    )
  end

  def response_artifact_ids
    ids = explicit_response_artifact_ids
    ids = inferred_document_artifact_ids if ids.blank?

    ids.filter_map { |artifact_id| artifact_id.to_s.strip.presence }.uniq.first(MAX_RESPONSE_ARTIFACT_ATTACHMENTS)
  end

  def explicit_response_artifact_ids
    raw_artifact_ids = @response&.dig('artifact_ids')
    case raw_artifact_ids
    when Array
      raw_artifact_ids
    when String
      parse_artifact_ids_string(raw_artifact_ids)
    else
      []
    end
  end

  def inferred_document_artifact_ids
    return [] unless document_delivery_requested?

    artifact_ids = listed_sendable_document_artifact_ids
    return [] unless artifact_ids.one?

    Rails.logger.info(
      '[CAPTAIN][DOCUMENT_ARTIFACT] Auto-attaching the only listed sendable document ' \
      "conversation_id=#{@conversation.id} assistant_id=#{response_assistant&.id} account_id=#{account.id}"
    )
    artifact_ids
  end

  def parse_artifact_ids_string(raw_artifact_ids)
    artifact_ids = raw_artifact_ids.to_s.strip
    return [] if artifact_ids.blank?

    parsed_artifact_ids = JSON.parse(artifact_ids)
    return parsed_artifact_ids if parsed_artifact_ids.is_a?(Array)

    [artifact_ids]
  rescue JSON::ParserError
    artifact_ids.split(/[,\s]+/)
  end

  def document_delivery_requested?
    latest_incoming_message_content.to_s.match?(DOCUMENT_DELIVERY_REQUEST_PATTERN) ||
      @response&.dig('response').to_s.match?(DOCUMENT_DELIVERY_REQUEST_PATTERN)
  end

  def latest_incoming_message_content
    Captain::Conversation::ControlService.incoming_messages_scope(@conversation)
                                         .reorder(created_at: :desc, id: :desc)
                                         .pick(:content)
  end

  def listed_sendable_document_artifact_ids
    tool_steps = @response&.dig('captain_trace', 'tool_steps') || @response&.dig('captain_trace', :tool_steps)
    Array(tool_steps).flat_map { |step| document_artifact_ids_from_tool_step(step) }.uniq
  end

  def document_artifact_ids_from_tool_step(step)
    return [] unless completed_document_list_step?(step)

    document_artifact_ids(document_tool_payload(tool_value(step, 'output')))
  end

  def completed_document_list_step?(step)
    step.respond_to?(:[]) && tool_value(step, 'event').to_s == 'finish' &&
      tool_value(step, 'tool_name').to_s == 'list_captain_documents'
  end

  def document_artifact_ids(payload)
    Array(tool_value(payload, 'documents')).filter_map { |document| document_artifact_id(document) }
  end

  def document_artifact_id(document)
    return unless document.respond_to?(:[])

    sendable = ActiveModel::Type::Boolean.new.cast(tool_value(document, 'sendable'))
    artifact_id = tool_value(document, 'artifact_id').to_s
    artifact_id if sendable && artifact_id.start_with?(Captain::Tools::DocumentArtifactToken::PREFIX)
  end

  def tool_value(payload, key)
    return unless payload.respond_to?(:key?)

    payload[key] || payload[key.to_sym]
  end

  def document_tool_payload(output)
    normalized_output = output.respond_to?(:to_h) ? output.to_h : {}
    data = tool_value(normalized_output, 'data')
    data_hash = data.respond_to?(:to_h) ? data.to_h : {}
    return data_hash if document_data_present?(data_hash)

    JSON.parse(tool_value(normalized_output, 'message').to_s).to_h
  rescue JSON::ParserError
    {}
  end

  def document_data_present?(data)
    tool_value(data, 'documents').present?
  end

  def attachment_resolver
    @attachment_resolver ||= Captain::Tools::AttachmentResolver.new(account: account, assistant: response_assistant)
  end

  def create_private_note(message_content)
    @conversation.messages.create!(
      message_type: :outgoing,
      private: true,
      account_id: account.id,
      inbox_id: inbox.id,
      sender: response_assistant,
      content: message_content,
      additional_attributes: private_note_additional_attributes
    )
  end

  def private_note_additional_attributes
    additional_attrs = {}
    additional_attrs[:captain_trace] = @response['captain_trace'] if @response&.dig('captain_trace').present?
    additional_attrs[HANDOFF_NOTE_TOKEN_KEY.to_sym] = @current_handoff_token if @current_handoff_token.present?
    additional_attrs
  end

  def message_agent_name_for_history(message)
    attrs = Message.attributes_hash(message.additional_attributes)
    explicit_agent_name = attrs['agent_name'].presence
    return explicit_agent_name if explicit_agent_name.present?
    return unless message.sender_type == 'Captain::Assistant'

    inferred_agent_name_from_trace(attrs['captain_trace']) || "assistant_#{message.sender_id}"
  end

  def display_agent_name_for(agent_name)
    channel_graph.resolve(agent_name)&.name ||
      response_assistant&.scenarios&.find { |scenario| scenario.handoff_key == agent_name }&.title
  end

  def inferred_agent_name_from_trace(trace_payload)
    Captain::HandoffNaming.target_key_for(last_handoff_tool_name(trace_payload))
  end

  def last_handoff_tool_name(trace_payload)
    tool_steps = tool_value(trace_payload, 'tool_steps')
    Array(tool_steps).reverse.filter_map { |step| completed_handoff_tool_name(step) }.first
  end

  def completed_handoff_tool_name(step)
    return unless tool_value(step, 'event').to_s == 'complete'

    name = tool_value(step, 'tool_name').to_s
    name if Captain::HandoffNaming.transfer_tool_name?(name)
  end

  def handle_error(error)
    return process_cancelled_response if assistant_cancelled_response? || manager_cancelled_response?

    log_error(error)
    return true unless current_buffer_state_valid?

    if conversation_allows_captain_response?
      @response = provider_fallback_response(error_class: error.class.name, error_message: error.message)
      publish_provider_fallback_without_status_reason
      process_failed_turn
    end
    clear_buffer_state_if_current
    true
  end

  def provider_fallback_response(error_class:, error_message:)
    {
      'response' => PROVIDER_ERROR_HANDOFF_RESPONSE,
      'error_class' => error_class,
      'error_message' => error_message,
      'outcome_run_facts' => @response&.[]('outcome_run_facts')
    }.compact
  end

  def publish_provider_fallback_without_status_reason
    Llm::EventBus.publish(
      'captain.provider_fallback_without_status_reason',
      feature: 'assistant',
      runtime_mode: 'captain_runtime',
      account_id: account.id,
      conversation_id: @conversation.id,
      job_id: job_id
    )
  rescue StandardError => e
    Rails.logger.warn("[CAPTAIN][Handoff] Failed to publish provider fallback: #{e.class}: #{e.message}")
  end

  def log_error(error)
    ChatwootExceptionTracker.new(error, account: account).capture_exception
  end

  def build_tool_trace_callbacks
    tool_trace_steps = []
    tool_trace_sequence = 0

    callbacks = {
      on_agent_thinking: lambda { |_agent_name, *_args|
        maintain_typing_indicator
      },
      on_tool_start: lambda { |tool_name, args = nil, *_rest|
        tool_trace_sequence = append_tool_start_trace(tool_trace_steps, tool_trace_sequence, tool_name, args)
      },
      on_tool_progress: lambda { |tool_name, details = nil, *_rest|
        tool_trace_sequence = append_tool_progress_trace(tool_trace_steps, tool_trace_sequence, tool_name, details)
      },
      on_tool_complete: lambda { |tool_name, result = nil, *_rest|
        tool_trace_sequence = append_tool_completion_trace(tool_trace_steps, tool_trace_sequence, tool_name, result)
      }
    }

    [callbacks, tool_trace_steps]
  end

  def append_tool_start_trace(tool_trace_steps, sequence, tool_name, args)
    maintain_typing_indicator
    sequence += 1
    append_runtime_tool_trace_step(
      tool_trace_steps,
      tool_name: tool_name,
      event: 'start',
      sequence: sequence,
      input: args
    )
    sequence
  end

  def append_tool_progress_trace(tool_trace_steps, sequence, tool_name, details)
    maintain_typing_indicator
    sequence += 1
    append_runtime_tool_trace_step(
      tool_trace_steps,
      tool_name: tool_name,
      event: 'progress',
      sequence: sequence,
      output: details
    )
    sequence
  end

  def append_tool_completion_trace(tool_trace_steps, sequence, tool_name, result)
    maintain_typing_indicator
    normalized_result = Captain::ToolResult.normalize(result)
    sequence += 1
    append_runtime_tool_trace_step(
      tool_trace_steps,
      tool_name: tool_name,
      event: Captain::ToolResult.error?(normalized_result) ? 'failed' : 'finish',
      sequence: sequence,
      output: normalized_result
    )
    sequence
  end

  def append_runtime_tool_trace_step(tool_trace_steps, **)
    tool_trace_steps << Captain::ToolTraceBuilder.step(**)
  end

  def maintain_typing_indicator
    return if @conversation.blank?
    return clear_typing_indicator if response_cancelled?

    Captain::Conversation::TypingIndicatorService.turn_on(conversation: @conversation)
    @typing_indicator_active = true
  end

  def clear_typing_indicator
    return unless @typing_indicator_active

    Captain::Conversation::TypingIndicatorService.turn_off(conversation: @conversation)
    @typing_indicator_active = false
  end

  def attach_tool_trace_to_response!(tool_trace_steps = nil)
    return if @response.blank?

    if @response['captain_trace'].present?
      @response['captain_trace'] = Captain::ToolTraceBuilder.sanitize_payload(
        trace_with_reasoning(@response['captain_trace'])
      )
      return
    end

    payload = Captain::ToolTraceBuilder.payload(tool_trace_steps, **reasoning_trace_attributes)
    @response['captain_trace'] = payload if payload.present?
  end

  def trace_with_reasoning(trace)
    trace_hash = trace.respond_to?(:to_h) ? trace.to_h : {}
    payload = Captain::ToolTraceBuilder.payload(nil, **reasoning_trace_attributes)
    return trace if payload.blank?

    merge_trace_reasoning(trace_hash, payload)
  end

  def reasoning_trace_attributes
    separated_attributes = {
      native_reasoning: response_value(:native_reasoning),
      structured_reasoning: response_value(:structured_reasoning),
      system_fallback_reason: response_value(:system_fallback_reason)
    }.compact_blank
    return separated_attributes if separated_attributes.present?

    { reasoning: response_value(:reasoning) }
  end

  def response_value(key)
    @response[key.to_s] || @response[key]
  end

  def merge_trace_reasoning(trace_hash, payload)
    merged = trace_hash.merge('version' => trace_hash['version'] || trace_hash[:version] || payload['version'])
    payload.except('version').each do |key, value|
      merged[key] = value if value.present? && merged[key].blank? && merged[key.to_sym].blank?
    end
    merged
  end

  def conversation_pending?
    conversation_status == 'pending' || conversation_status == Conversation.statuses[:pending]
  end

  def conversation_open?
    conversation_status == 'open' || conversation_status == Conversation.statuses[:open]
  end

  def conversation_allows_captain_response?
    conversation_pending? && @conversation.inbox.captain_active?
  end

  def conversation_status
    @conversation.status
  end

  def current_buffer_state_valid?
    @conversation.reload
    return false unless conversation_eligible_for_response?
    return false unless control_generation_current?

    current_last_incoming_message_id = Captain::Conversation::ControlService
                                       .incoming_messages_scope(@conversation)
                                       .reorder(created_at: :desc, id: :desc)
                                       .pick(:id)
    return bufferless_state_valid?(current_last_incoming_message_id) if @buffer_token.blank?

    buffered_state_valid?(current_last_incoming_message_id)
  end

  def bufferless_state_valid?(current_last_incoming_message_id)
    return true if @expected_last_message_id.blank?

    current_last_incoming_message_id.to_i == @expected_last_message_id.to_i
  end

  def buffered_state_valid?(current_last_incoming_message_id)
    state = current_buffer_state
    return false if state.blank?

    state['token'] == @buffer_token &&
      state['last_message_id'].to_i == @expected_last_message_id.to_i &&
      current_last_incoming_message_id.to_i == @expected_last_message_id.to_i
  end

  def clear_buffer_state_if_current
    return if @buffer_token.blank?

    raw_state = Redis::Alfred.get(buffer_state_key)
    state = JSON.parse(raw_state.to_s)
    return unless state.is_a?(Hash) && state['token'] == @buffer_token

    Redis::Alfred.delete_if_value(buffer_state_key, raw_state)
  rescue JSON::ParserError
    nil
  end

  def current_buffer_state
    raw_state = Redis::Alfred.get(buffer_state_key)
    return if raw_state.blank?

    JSON.parse(raw_state)
  rescue JSON::ParserError
    nil
  end

  def buffer_state_key
    format(::Redis::Alfred::CAPTAIN_MESSAGE_BUFFER_STATE, conversation_id: @conversation.id)
  end

  def conversation_eligible_for_response?
    return false unless conversation_allows_captain_response? || v2_handoff_tool_fired? || conversation_resolved_by_tool?

    @conversation.inbox.captain_active?
  end

  def control_generation_current?
    (@conversation.captain_ai_control_active? || conversation_resolved_by_tool?) &&
      !Captain::Conversation::ControlService.human_response_after?(@conversation, @expected_last_message_id) &&
      @conversation.current_captain_control_generation.to_i == @expected_control_generation.to_i
  end

  def message_control_generation
    message_fence_attributes['captain_control_generation']
  end

  # A message stamped by the previous release carries only the control
  # generation. A missing status epoch means no epoch fence for that run (the
  # generation, status, human-reply and last-message fences still apply); it is
  # not a stale epoch that would drop the reply.
  def message_status_transition_id
    return if @expected_last_message_id.blank?

    message_fence_attributes['captain_status_transition_id']
  end

  def message_fence_attributes
    return {} if @expected_last_message_id.blank?

    @message_fence_attributes ||= Message.attributes_hash(
      Message.where(id: @expected_last_message_id, conversation_id: @conversation.id).pick(:additional_attributes)
    )
  end
end
# rubocop:enable Metrics/ClassLength

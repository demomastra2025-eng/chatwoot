# frozen_string_literal: true

class Captain::ShadowTraining::Routing
  CACHE_TTL = 6.hours.to_i

  def self.select(run)
    rows = run.snapshot.fetch('routing_agents')
    return [nil, 'no_routing_candidates'] if rows.empty?

    graph = Captain::AgentGraph.new(Captain::ChannelScope.for_conversation(run.conversation))
    return [nil, 'routing_configuration_changed'] unless matching_candidates?(graph, rows)
    return [graph.find(rows.first.fetch('id')), nil] if rows.one?

    resolve_decision(graph, cached_decision(run, rows) || decide_and_cache(run, rows))
  end

  def self.cache_from_suggestion(conversation, snapshot, decision, account_id: nil)
    message_id = suggestion_message_id
    return if [conversation, snapshot, decision, message_id].any?(&:blank?)

    cache_decision!(
      account_id: account_id || conversation.account_id, conversation_id: conversation.id, message_id: message_id,
      candidate_ids: snapshot.agents.map(&:id), current_assistant_id: snapshot.current_agent_id, decision: decision
    )
  rescue StandardError
    nil
  end

  def self.cache_decision!(account_id:, conversation_id:, message_id:, candidate_ids:, current_assistant_id:, decision:) # rubocop:disable Metrics/ParameterLists
    return if [account_id, conversation_id, message_id, decision].any?(&:blank?)

    payload = cache_payload(decision, candidate_ids, current_assistant_id)
    Redis::Alfred.set(cache_key(account_id, conversation_id, message_id), JSON.generate(payload), ex: CACHE_TTL)
  rescue StandardError
    nil
  end

  def self.cache_payload(decision, candidate_ids, current_assistant_id)
    {
      'kind' => decision.kind.to_s, 'agent_ids' => Array(decision.agent_ids).map(&:to_i),
      'candidate_ids' => Array(candidate_ids).map(&:to_i).sort, 'current_assistant_id' => current_assistant_id&.to_i
    }
  end

  def self.matching_candidates?(graph, rows)
    graph.candidates.map(&:id).sort == rows.pluck('id').sort
  end

  def self.resolve_decision(graph, decision)
    return [nil, "routing_#{decision.kind}_requires_review"] unless decision.agent? || decision.stay?

    [graph.find(decision.agent_id), nil]
  end

  def self.suggestion_message_id
    request_id = Captain::ReplySuggestion::RunControl.current&.request_id
    Captain::ReplySuggestion::RequestStore.fetch_raw(request_id)&.fetch('based_on_message_id', nil)
  end

  def self.decide_and_cache(run, rows)
    decision = Captain::ShadowTraining::DataScope.with(run) { decide(run, rows) }
    cache_decision!(
      account_id: run.account_id, conversation_id: run.conversation_id, message_id: run.inbound_message_id,
      candidate_ids: rows.pluck('id'), current_assistant_id: run.snapshot['current_assistant_id'], decision: decision
    )
    decision
  end

  def self.cached_decision(run, rows)
    payload = read_cache_payload(run)
    return unless matching_cache_payload?(payload, run, rows)

    Captain::Runtime::DecisionRouter::Decision.new(kind: payload['kind'], agent_ids: Array(payload['agent_ids']))
  rescue StandardError
    nil
  end

  def self.read_cache_payload(run)
    return if run.inbound_message_id.blank?

    raw = Redis::Alfred.get(cache_key(run.account_id, run.conversation_id, run.inbound_message_id))
    JSON.parse(raw) if raw.present?
  end

  def self.matching_cache_payload?(payload, run, rows)
    payload.is_a?(Hash) &&
      payload['candidate_ids'] == rows.pluck('id').map(&:to_i).sort &&
      payload['current_assistant_id'] == run.snapshot['current_assistant_id']&.to_i
  end

  def self.cache_key(account_id, conversation_id, message_id)
    "captain:shadow_training:routing:#{account_id}:#{conversation_id}:#{message_id}"
  end
  private_class_method :cache_payload, :matching_candidates?, :resolve_decision, :suggestion_message_id, :decide_and_cache,
                       :cached_decision, :read_cache_payload, :matching_cache_payload?, :cache_key

  def self.decide(run, rows)
    Captain::ShadowTraining::Eligibility.ensure_run!(run)
    context = { conversation_history: run.snapshot.fetch('history'), routing_current_agent_id: run.snapshot['current_assistant_id'],
                state: { source: 'shadow_training' } }
    routing = Captain::Runtime::RoutingSnapshot.from_context(context, candidates: [])
    # Rehydrate the already captured cards, rather than reading changed routing instructions or live sessions.
    routing = Captain::Runtime::RoutingSnapshot.new(
      agents: rows.map { |row| Captain::Runtime::RoutingSnapshot::Agent.new(**row.symbolize_keys) },
      latest_message: routing.latest_message, recent_messages: routing.recent_messages,
      current_agent_id: run.snapshot['current_assistant_id'], source: 'shadow_training', human_available: true
    )
    decision = Captain::Runtime::DecisionRouter.new(
      routing, account: run.account, request: { session_id: "shadow:#{run.id}" },
               observability: { project_case_id: 'shadow_training', account_id: run.account_id,
                                shadow_training_run_id: run.id, source: 'shadow_training' }
    ).decide
    Captain::ShadowTraining::Eligibility.ensure_run!(run)
    decision
  end
end

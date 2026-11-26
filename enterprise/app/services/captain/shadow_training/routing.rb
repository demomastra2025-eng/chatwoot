# frozen_string_literal: true

require 'digest'

class Captain::ShadowTraining::Routing
  CACHE_TTL = 6.hours.to_i

  def self.select(run)
    rows = run.snapshot.fetch('routing_agents')
    return [nil, 'no_routing_candidates'] if rows.empty?

    graph = Captain::AgentGraph.new(Captain::ChannelScope.for_conversation(run.conversation))
    return [nil, 'routing_configuration_changed'] unless matching_candidates?(graph, rows)
    return [graph.find(rows.first.fetch('id')), nil] if rows.one?

    routing_snapshot = build_routing_snapshot(run, rows)
    resolve_decision(graph, cached_decision(run, rows, routing_snapshot) || decide_and_cache(run, rows, routing_snapshot))
  end

  def self.cache_from_suggestion(conversation, snapshot, decision, account_id: nil)
    record = suggestion_record
    return unless matching_suggestion_boundary?(record)

    message_id = record['based_on_message_id']
    fingerprint = input_fingerprint_for(snapshot)
    return if [conversation, snapshot, decision, message_id, fingerprint].any?(&:blank?)

    cache_decision!(
      account_id: account_id || conversation.account_id, conversation_id: conversation.id, message_id: message_id,
      candidate_ids: snapshot.agents.map(&:id), current_assistant_id: snapshot.current_agent_id, decision: decision,
      last_message_id: record['last_message_id'], input_fingerprint: fingerprint
    )
  rescue StandardError
    nil
  end

  def self.cache_decision!(account_id:, conversation_id:, message_id:, candidate_ids:, current_assistant_id:, decision:, # rubocop:disable Metrics/ParameterLists
                           last_message_id: message_id, input_fingerprint: nil, snapshot: nil)
    fingerprint = input_fingerprint.presence || input_fingerprint_for(snapshot)
    return if [account_id, conversation_id, message_id, decision, last_message_id, fingerprint].any?(&:blank?)

    payload = cache_payload(decision, candidate_ids, current_assistant_id, last_message_id, fingerprint)
    Redis::Alfred.set(cache_key(account_id, conversation_id, message_id), JSON.generate(payload), ex: CACHE_TTL)
  rescue StandardError
    nil
  end

  def self.input_fingerprint_for(snapshot)
    return if snapshot.blank?

    latest = Captain::PromptClock.unstamped(snapshot.latest_message.to_s).squish
    recent = Array(snapshot.recent_messages).map do |entry|
      entry = entry.to_h
      role = (entry[:role] || entry['role']).to_s
      text = Captain::PromptClock.unstamped((entry[:text] || entry['text']).to_s).squish
      [role, text]
    end
    Digest::SHA256.hexdigest(JSON.generate([latest, recent]))[0, 16]
  end

  def self.cache_payload(decision, candidate_ids, current_assistant_id, last_message_id, input_fingerprint)
    {
      'kind' => decision.kind.to_s, 'agent_ids' => Array(decision.agent_ids).map(&:to_i),
      'candidate_ids' => Array(candidate_ids).map(&:to_i).sort, 'current_assistant_id' => current_assistant_id&.to_i,
      'last_message_id' => last_message_id.to_i, 'input_fingerprint' => input_fingerprint
    }
  end

  def self.matching_candidates?(graph, rows)
    graph.candidates.map(&:id).sort == rows.pluck('id').sort
  end

  def self.resolve_decision(graph, decision)
    return [nil, "routing_#{decision.kind}_requires_review"] unless decision.agent? || decision.stay?

    [graph.find(decision.agent_id), nil]
  end

  def self.suggestion_record
    request_id = Captain::ReplySuggestion::RunControl.current&.request_id
    Captain::ReplySuggestion::RequestStore.fetch_raw(request_id)
  end

  def self.matching_suggestion_boundary?(record)
    return false unless record.is_a?(Hash) && record['history_cutoff'] == true

    based_on = record['based_on_message_id']
    last_id = record['last_message_id']
    based_on.present? && last_id.present? && last_id.to_i == based_on.to_i
  end

  def self.run_last_message_id(run)
    last_entry = Array(run.snapshot['history']).last
    entry_id = last_entry.is_a?(Hash) ? (last_entry['message_id'] || last_entry[:message_id]) : nil
    (entry_id || run.inbound_message_id)&.to_i
  end

  def self.decide_and_cache(run, rows, routing_snapshot)
    decision = Captain::ShadowTraining::DataScope.with(run) { decide(run, routing_snapshot) }
    cache_decision!(
      account_id: run.account_id, conversation_id: run.conversation_id, message_id: run.inbound_message_id,
      candidate_ids: rows.pluck('id'), current_assistant_id: run.snapshot['current_assistant_id'], decision: decision,
      last_message_id: run_last_message_id(run), input_fingerprint: input_fingerprint_for(routing_snapshot)
    )
    decision
  end

  def self.cached_decision(run, rows, routing_snapshot)
    payload = read_cache_payload(run)
    return unless matching_cache_payload?(payload, run, rows, routing_snapshot)

    Captain::Runtime::DecisionRouter::Decision.new(kind: payload['kind'], agent_ids: Array(payload['agent_ids']))
  rescue StandardError
    nil
  end

  def self.read_cache_payload(run)
    return if run.inbound_message_id.blank?

    raw = Redis::Alfred.get(cache_key(run.account_id, run.conversation_id, run.inbound_message_id))
    JSON.parse(raw) if raw.present?
  end

  def self.matching_cache_payload?(payload, run, rows, routing_snapshot)
    return false unless payload.is_a?(Hash)

    matching_cache_candidates?(payload, run, rows) && matching_cache_boundary?(payload, run, routing_snapshot)
  end

  def self.matching_cache_candidates?(payload, run, rows)
    payload['candidate_ids'] == rows.pluck('id').map(&:to_i).sort &&
      payload['current_assistant_id'] == run.snapshot['current_assistant_id']&.to_i
  end

  def self.matching_cache_boundary?(payload, run, routing_snapshot)
    payload['last_message_id'] == run_last_message_id(run) &&
      payload['input_fingerprint'].present? &&
      payload['input_fingerprint'] == input_fingerprint_for(routing_snapshot)
  end

  def self.cache_key(account_id, conversation_id, message_id)
    "captain:shadow_training:routing:#{account_id}:#{conversation_id}:#{message_id}"
  end

  def self.build_routing_snapshot(run, rows)
    context = { conversation_history: run.snapshot.fetch('history'), routing_current_agent_id: run.snapshot['current_assistant_id'],
                state: { source: 'shadow_training' } }
    routing = Captain::Runtime::RoutingSnapshot.from_context(context, candidates: [])
    # Rehydrate the already captured cards, rather than reading changed routing instructions or live sessions.
    Captain::Runtime::RoutingSnapshot.new(
      agents: rows.map { |row| Captain::Runtime::RoutingSnapshot::Agent.new(**row.symbolize_keys) },
      latest_message: routing.latest_message, recent_messages: routing.recent_messages,
      current_agent_id: run.snapshot['current_assistant_id'], source: 'shadow_training', human_available: true
    )
  end
  private_class_method :cache_payload, :matching_candidates?, :resolve_decision, :suggestion_record, :matching_suggestion_boundary?,
                       :run_last_message_id, :decide_and_cache, :cached_decision, :read_cache_payload, :matching_cache_payload?,
                       :matching_cache_candidates?, :matching_cache_boundary?, :cache_key, :build_routing_snapshot

  def self.decide(run, routing)
    Captain::ShadowTraining::Eligibility.ensure_run!(run)
    decision = Captain::Runtime::DecisionRouter.new(
      routing, account: run.account, request: { session_id: "shadow:#{run.id}" },
               chain_models: Llm::TaskModelTier.fast_zdr_decision_models,
               observability: { project_case_id: 'shadow_training', account_id: run.account_id,
                                shadow_training_run_id: run.id, source: 'shadow_training' }
    ).decide
    Captain::ShadowTraining::Eligibility.ensure_run!(run)
    decision
  end
end

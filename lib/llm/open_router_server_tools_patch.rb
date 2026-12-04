# frozen_string_literal: true

module Llm; end

require_relative 'open_router_stream_tool_matcher'

module Llm::OpenRouterServerToolsPatch
  SERVER_TOOLS_PARAM = :openrouter_server_tools_payload
  OMIT_TEMPERATURE_PARAM = :openrouter_omit_temperature
  STREAM_STACK_KEY = :onelink_openrouter_stream_meta_stack
  MESSAGE_STOP_INFO_IVAR = :@onelink_provider_stop_info
  STREAM_TOOL_DELTAS_IVAR = :@onelink_stream_tool_deltas
  STREAM_CHUNK_STATUS_IVAR = :@onelink_stream_chunk_status

  module StreamAccumulatorPatch
    private

    def handle_chunk_content(chunk) = (d = patch.stream_tool_deltas(chunk)).is_a?(Array) && d.any? ? accumulate_indexed_tool_deltas(d) : super

    def accumulate_indexed_tool_deltas(deltas)
      init_indexed_tool_state! unless @tool_call_order
      reserved = reserved_call_oids(deltas)
      event_seq = deltas.size > 1 ? (@tool_event_seq += 1) : nil
      seen = patch.event_seen_state(reserved, track_keys: :slots, event_seq: event_seq)
      deltas.each_with_index { |delta, pos| accumulate_indexed_tool_delta(delta, patch.item_seen_state(seen, reserved, pos)) }
      reconcile_deferred_provisional_calls!
    end

    def reconcile_deferred_provisional_calls!
      return if @provisional_tool_call_ids.empty?

      by_oid = @tool_calls.values.index_by(&:object_id)
      patch.deferred_provisional_reconciliations(@tool_calls.values.map { call_info(it) }).each do |rec_oid, don_oid|
        next unless (rec = by_oid[rec_oid]) && (don = by_oid[don_oid])

        merge_call_events!(don.id, rec.id)
        retire_call_id!(don.id, rec.id)
        append_indexed_tool_delta(rec, { name: don.name, arguments: don.arguments, thought_signature: don.thought_signature })
      end
    end

    def retire_call_id!(old_id, fallback_id)
      [@tool_calls, @provisional_tool_call_ids, @indexed_tool_call_ids, @tool_call_order, @tool_call_events].each { it.delete(old_id) }
      @latest_tool_call_id = fallback_id if @latest_tool_call_id == old_id
    end

    def merge_call_events!(from_id, to_id) = patch.merge_event_map!(@tool_call_events, from_id, to_id)

    def reserved_call_oids(deltas)
      patch.reserve_event_tool_slots(deltas, slots: @tool_calls.values.map { call_info(it) },
                                             by_index: ->(i, id) { indexed_or_unindexed_call(i, id)&.object_id },
                                             by_id: ->(id) { @tool_calls[id]&.object_id }, active_index: ->(i) { @tool_calls_by_index[i]&.object_id })
    end

    def init_indexed_tool_state!
      @tool_calls_by_index = {}
      @provisional_tool_call_ids = Set.new
      @indexed_tool_call_ids = Set.new
      @tool_call_order = {}
      @tool_call_events = {}
      @tool_event_seq = 0
      @next_tool_call_seq = 0
    end

    def accumulate_indexed_tool_delta(delta, seen)
      existing = patch.duplicate_event_entry?(seen[:slots], delta) ? nil : resolve_indexed_tool_call(delta, seen)
      call = resolve_target_tool_call((existing unless seen[:touched].include?(existing&.object_id)), delta, seen)
      (@tool_call_events[call.id] ||= Set.new) << seen[:event_seq] if seen[:event_seq]
      seen[:touched] << call.object_id
    end

    def resolve_target_tool_call(existing, delta, seen)
      return start_indexed_tool_call(delta) unless existing
      return reconcile_provisional_call!(existing, delta, seen) if seen[:own_reconcile] && reconcilable_target(seen)

      cont = patch.continuation_tool_delta?(existing, normalized_delta_id(delta), delta[:name], provisional: provisional?(existing))
      cont ? append_indexed_tool_delta(existing, delta) : start_indexed_tool_call(delta)
    end

    def reconcilable_target(seen) = @tool_calls.values.find { it.object_id == seen[:own_reconcile] && seen[:touched].exclude?(it.object_id) }

    def reconcile_provisional_call!(placeholder, delta, seen)
      target = reconcilable_target(seen)
      merge_call_events!(placeholder.id, target.id)
      retire_call_id!(placeholder.id, nil)
      @tool_calls_by_index.delete_if { |_, tc| tc.equal?(placeholder) }
      merged = patch.merge_reconciled_delta(delta, name: placeholder.name, thought_signature: placeholder.thought_signature)
      append_indexed_tool_delta(target, merged).tap { @latest_tool_call_id ||= it.id }
    end

    def normalized_delta_id(delta) = patch.normalized_tool_token(delta[:id])
    def available_calls(seen, name = nil) = @tool_calls.values.select { patch.compatible_slot?(it.object_id, it.name, seen, name) }
    def provisional?(tool_call) = tool_call && @provisional_tool_call_ids&.include?(tool_call.id)
    def patch = Llm::OpenRouterServerToolsPatch
    def call_info(call) = patch.call_slot_info(call, @indexed_tool_call_ids, @provisional_tool_call_ids, @tool_call_events[call.id])
    def indexed_or_unindexed_call(idx, id) = @tool_calls_by_index[idx] || (id && @indexed_tool_call_ids.exclude?(id) ? @tool_calls[id] : nil)
    def pick_provisional(delta, seen, &) = patch.unique_provisional_slot(available_calls(seen, delta[:name]), &)

    def resolve_indexed_tool_call(delta, seen)
      id = normalized_delta_id(delta)
      return indexed_or_unindexed_call(delta[:index], id) || new_index_slot(delta, id, seen) unless delta[:index].nil?
      return blank_id_call(delta, seen) if id.nil?
      return (patch.known_id_available?(@tool_calls[id].object_id, seen) ? @tool_calls[id] : nil) if @tool_calls[id]

      pick_provisional(delta, seen) { provisional?(it) && patch.continuable_slot_args?(it.arguments, delta[:arguments]) }
    end

    def new_index_slot(delta, id, seen) = id && @tool_calls.key?(id) ? nil : pick_provisional(delta, seen) { new_idx_ok?(it, id, delta) }
    def new_idx_ok?(call, id, delta) = patch.continuable_new_index_slot?(call_info(call), id, delta[:arguments])

    def blank_id_call(delta, seen)
      cands = patch.continuation_tail_candidates(
        available_calls(seen, delta[:name]).select { patch.continuable_slot_args?(it.arguments, delta[:arguments]) }, delta[:arguments], &:arguments
      )
      patch.pick_blank_id_slot(cands, latest: @tool_calls[@latest_tool_call_id]) { provisional?(it) }
    end

    def append_indexed_tool_delta(existing, delta) = patch.append_tool_delta_fields!(update_existing_tool_call(existing, delta), delta)

    def update_existing_tool_call(existing, delta)
      new_id = (provisional?(existing) && normalized_delta_id(delta)) || existing.id
      new_name = existing.name.presence || patch.normalized_tool_token(delta[:name])
      return bind_existing_index!(existing, delta[:index]) if new_id == existing.id && new_name == existing.name

      updated = RubyLLM::ToolCall.new(id: new_id, name: new_name, arguments: existing.arguments, thought_signature: existing.thought_signature)
      promote_key!(existing, updated, new_id, delta[:index])
    end

    def bind_existing_index!(call, index) = index.nil? || @tool_calls_by_index[index].equal?(call) ? call : promote_key!(call, call, call.id, index)

    def promote_key!(existing, updated, new_id, index)
      patch.rekey_tool_call_state!(existing.id, new_id, index, [@provisional_tool_call_ids, @tool_calls], @indexed_tool_call_ids)
      merge_call_events!(existing.id, new_id)
      @tool_call_order[new_id] = patch.next_tool_call_order(@tool_call_order.delete(existing.id), index) { @next_tool_call_seq += 1 }
      @tool_calls_by_index.transform_values! { |tc| tc.equal?(existing) ? updated : tc }
      @latest_tool_call_id = new_id if @latest_tool_call_id == existing.id
      store_tool_call!(new_id, updated, index)
    end

    def start_indexed_tool_call(delta)
      id = (provider_id = normalized_delta_id(delta)) || SecureRandom.uuid
      @provisional_tool_call_ids << id if provider_id.nil?
      @indexed_tool_call_ids << id unless delta[:index].nil?
      @tool_call_order[id] = [patch.tool_call_index_rank(delta[:index]), (@next_tool_call_seq += 1)]
      store_tool_call!(@latest_tool_call_id = id, patch.build_stream_tool_call(id, delta), delta[:index])
    end

    def store_tool_call!(id, tool_call, index)
      @tool_calls[id] = tool_call
      @tool_calls.replace(@tool_calls.sort_by { |key, _| @tool_call_order[key] || [Float::INFINITY, Float::INFINITY] }.to_h)
      index.nil? ? tool_call : (@tool_calls_by_index[index] = tool_call)
    end
  end

  def self.read_ivar(target, ivar) = target.instance_variable_defined?(ivar) ? target.instance_variable_get(ivar) : nil
  def self.provider_stop_info(message) = read_ivar(message, MESSAGE_STOP_INFO_IVAR) || {}
  def self.stream_tool_deltas(chunk) = read_ivar(chunk, STREAM_TOOL_DELTAS_IVAR)
  def self.stream_chunk_status(chunk) = read_ivar(chunk, STREAM_CHUNK_STATUS_IVAR)
  def self.normalized_tool_token(value) = value.to_s.strip.presence
  def self.tool_entry_field(item, key) = item.key?(key) ? item[key] : item[key.to_s]

  def self.tool_entry_function_field(item, key)
    return item[key] if item.key?(key)
    return item[key.to_s] if item.key?(key.to_s)

    fn = item['function'] || item[:function]
    fn.is_a?(Hash) ? tool_entry_field(fn, key) : nil
  end

  def self.call_slot_info(call, indexed_ids, provisional_ids, events = nil)
    provisional = provisional_ids.include?(call.id)
    { ref: call.object_id, id: provisional ? nil : call.id, name: call.name, arguments: call.arguments,
      indexed: indexed_ids.include?(call.id), provisional: provisional, events: events }
  end

  def self.merge_reconciled_delta(delta, name:, thought_signature:)
    delta.merge(
      name: normalized_tool_token(delta[:name]) || normalized_tool_token(name),
      thought_signature: delta[:thought_signature] || thought_signature
    )
  end

  def self.duplicate_event_entry?(seen_keys, item) = (key = event_entry_key(item)) ? !seen_keys.add?(key) : false

  def self.append_tool_delta_fields!(target, delta)
    target.arguments << delta[:arguments] if delta[:arguments].is_a?(String) && !delta[:arguments].empty?
    target.thought_signature = delta[:thought_signature] if delta[:thought_signature] && target.thought_signature.nil?
    target
  end

  def self.build_stream_tool_call(id, delta)
    args = delta[:arguments].is_a?(String) ? delta[:arguments].dup : +''
    RubyLLM::ToolCall.new(id: id, name: normalized_tool_token(delta[:name]), arguments: args, thought_signature: delta[:thought_signature])
  end

  def self.compatible_tool_name?(slot_name, delta_name)
    norm_slot = normalized_tool_token(slot_name)
    norm_delta = normalized_tool_token(delta_name)
    norm_delta.nil? || norm_slot.nil? || norm_slot == norm_delta
  end

  def self.exact_tool_name?(slot_name, delta_name)
    norm_slot = normalized_tool_token(slot_name)
    norm_delta = normalized_tool_token(delta_name)
    !norm_slot.nil? && norm_slot == norm_delta
  end

  def self.non_blank_string?(value) = value.is_a?(String) && !value.strip.empty?

  def self.complete_json_object?(raw)
    return false unless raw.is_a?(String)

    trimmed = raw.strip
    return false unless trimmed.start_with?('{') && trimmed.end_with?('}')

    JSON.parse(trimmed).is_a?(Hash)
  rescue JSON::ParserError
    false
  end

  def self.continuable_slot_args?(slot_args, incoming_args)
    !(complete_json_object?(slot_args) && non_blank_string?(incoming_args))
  end

  def self.continuable_for_new_index?(slot_args, incoming_args, provisional:, incoming_id:)
    return true unless complete_json_object?(slot_args)

    provisional && incoming_id.present? && !non_blank_string?(incoming_args)
  end

  def self.continuable_new_index_slot?(slot_info, incoming_id, incoming_args)
    !slot_info[:indexed] && (incoming_id.nil? || slot_info[:provisional]) &&
      continuable_for_new_index?(slot_info[:arguments], incoming_args, provisional: slot_info[:provisional], incoming_id: incoming_id)
  end

  def self.compatible_slot?(ref, slot_name, seen, name)
    return false if seen[:touched].include?(ref)
    return ref == seen[:own_reserved] if seen[:own_reserved]

    seen[:reserved].exclude?(ref) && compatible_tool_name?(slot_name, name)
  end

  def self.known_id_available?(ref, seen) = seen[:reserved_indexed].exclude?(ref) && seen[:touched].exclude?(ref)

  def self.empty_provisional_slot?(slot_info)
    slot_info[:provisional] && !non_blank_string?(slot_info[:arguments])
  end

  def self.reconcilable_indexed_slot?(current_info, delta_info)
    !delta_info[:id].nil? &&
      empty_provisional_slot?(current_info) &&
      compatible_tool_name?(current_info[:name], delta_info[:name])
  end

  def self.event_seen_state(reserved, track_keys: nil, event_seq: nil)
    state = { touched: Set.new, reserved: reserved[:exact], reserved_indexed: reserved[:indexed], event_seq: event_seq }
    state[track_keys] = Set.new if track_keys
    state
  end

  def self.item_seen_state(seen, reserved, pos)
    seen.merge(own_reserved: reserved[:by_pos][pos], own_reconcile: reserved[:reconcile_by_pos][pos])
  end

  def self.rekey_tool_call_state!(old_id, new_id, index, collections, indexed_ids)
    collections.each { it.delete(old_id) } if old_id != new_id
    indexed_ids << new_id if indexed_ids.delete?(old_id) || !index.nil?
  end

  def self.next_tool_call_order(prev, index)
    base = prev || [Float::INFINITY, yield]
    [index.nil? ? base.first : [base.first, tool_call_index_rank(index)].min, base.last]
  end

  def self.continuation_tool_delta?(existing, id, name, provisional:)
    (id.nil? || existing.id == id || provisional) && compatible_tool_name?(existing.name, name)
  end

  def self.immediate_final_conflict?(total_keys:, final_keys:, placeholders:, unindexed_finals:, non_final_seen:)
    return false unless final_conflict?(total_keys: total_keys, final_keys: final_keys, non_final_seen: non_final_seen)
    return true if non_final_seen || placeholders.empty? || placeholders.size > unindexed_finals

    active_final_conflict?(total_keys, final_keys, placeholders)
  end

  def self.final_conflict?(total_keys:, final_keys:, non_final_seen:)
    final_keys.any? && (non_final_seen || total_keys > 1 || final_keys.size > 1)
  end

  def self.active_final_conflict?(total_keys, final_keys, placeholders)
    (total_keys - placeholders.size) > 1 || final_keys.count { |slot_key, _| placeholders.exclude?(slot_key) } > 1
  end

  def self.reconcile_compatible_target?(target_info, current_info, delta_info)
    target_info[:ref] != current_info[:ref] &&
      !Llm::OpenRouterStreamToolMatcher.disjoint_events?(target_info[:events], current_info[:events]) &&
      compatible_tool_name?(target_info[:name], current_info[:name]) &&
      compatible_tool_name?(target_info[:name], delta_info[:name]) &&
      continuable_slot_args?(target_info[:arguments], delta_info[:arguments])
  end

  def self.merge_event_map!(events_map, from_key, to_key)
    return if from_key == to_key || !(events = events_map.delete(from_key))

    (events_map[to_key] ||= Set.new).merge(events)
  end

  def self.continuation_tail_candidates(candidates, incoming_args, &)
    return candidates unless non_blank_string?(incoming_args) && !incoming_args.lstrip.start_with?('{')

    open_slots = candidates.select { |slot| non_blank_string?(yield(slot)) }
    open_slots.empty? ? candidates : open_slots
  end

  def self.reserve_event_tool_slots(items, **) = Llm::OpenRouterStreamToolMatcher.reserve(items, **)
  def self.deferred_provisional_reconciliations(slot_infos) = Llm::OpenRouterStreamToolMatcher.deferred_reconciliations(slot_infos)
  def self.unresolved_provisional_contention?(slot_infos) = Llm::OpenRouterStreamToolMatcher.unresolved_contention?(slot_infos)

  def self.register_stream_end_callback!(&callback)
    meta = Thread.current[STREAM_STACK_KEY]&.last
    return false unless meta && callback

    meta[:on_stream_end] << callback
    true
  end

  def self.first_event_key_positions(items)
    items.each_with_index.with_object({}) do |(item, pos), map|
      key = event_entry_key(item)
      map[key] ||= pos if key
    end
  end

  def self.event_entry_key(item)
    idx = tool_entry_field(item, :index)
    return [:index, idx] unless idx.nil?

    id = normalized_tool_token(tool_entry_field(item, :id))
    [:id, id] if id
  end

  def self.event_delta_info(item, index = tool_entry_field(item, :index), id = normalized_tool_token(tool_entry_field(item, :id)))
    { index: index, id: id, name: normalized_tool_token(tool_entry_function_field(item, :name)),
      arguments: tool_entry_function_field(item, :arguments) }
  end

  def self.duplicate_event_pos?(item, pos, first_pos)
    (key = event_entry_key(item)) && first_pos[key] != pos
  end

  def self.pick_blank_id_slot(available, latest:, &)
    return nil if available.empty?
    return latest if latest && available.any? { |slot| slot.equal?(latest) }
    return available.first if available.size == 1

    unique_provisional_slot(available, &)
  end

  def self.unique_provisional_slot(available, &)
    candidates = available.select(&)
    candidates.first if candidates.size == 1
  end

  def self.tool_call_index_rank(index)
    return Float::INFINITY if index.nil?

    index.is_a?(Integer) ? index : Integer(index.to_s, 10)
  rescue ArgumentError, TypeError
    Float::INFINITY
  end

  def self.attach_stop_info!(message, **info)
    return message unless message

    payload = build_stop_info_payload(info)
    message.instance_variable_set(MESSAGE_STOP_INFO_IVAR, payload) if payload.any?
    message
  end

  def self.build_stop_info_payload(info)
    calls = normalize_stop_tool_calls(info[:tool_calls])
    {
      finish_reasons: normalize_finish_reasons(info[:finish_reasons]),
      refusal: stripped_string_presence(info[:refusal]),
      tool_call_names: normalized_stop_tool_names(info[:tool_call_names], calls).presence,
      tool_calls: calls.presence,
      ambiguous_tool_calls: (true if info[:ambiguous_tool_calls]),
      content: stripped_string_presence(info[:content])
    }.compact
  end

  def self.normalize_finish_reasons(reasons) = Array(reasons).filter_map { |item| item.to_s.strip.downcase.presence }.uniq.presence
  def self.stripped_string_presence(value) = value.is_a?(String) ? value.strip.presence : nil

  def self.normalized_stop_tool_names(raw_names, calls)
    names = Array(raw_names).filter_map { |item| item.to_s.strip.presence }
    names.empty? ? calls.filter_map { |slot| slot[:name] } : names
  end

  def self.normalize_stop_tool_calls(tool_calls)
    Array(tool_calls).filter_map do |slot|
      next unless slot.is_a?(Hash)

      id = (slot[:id] || slot['id']).to_s.strip.presence
      name = (slot[:name] || slot['name']).to_s.strip.presence
      { id: id, name: name } if id || name
    end
  end

  def complete(messages, tools:, temperature:, model:, params: {}, headers: {}, schema: nil, thinking: nil, tool_prefs: nil, &block)
    normalized_params = params.respond_to?(:to_h) ? params.to_h.deep_dup : {}
    if disable_reasoning_with_flag?(model, thinking)
      normalized_params.except!(:reasoning, 'reasoning', :reasoning_effort, 'reasoning_effort')
      normalized_params[:reasoning] = { enabled: false }
      thinking = nil
    end
    server_tools = Array(normalized_params.delete(SERVER_TOOLS_PARAM) || normalized_params.delete(SERVER_TOOLS_PARAM.to_s)).compact_blank
    omit_temperature = normalized_params.delete(OMIT_TEMPERATURE_PARAM) || normalized_params.delete(OMIT_TEMPERATURE_PARAM.to_s)
    normalized_temperature = omit_temperature ? nil : maybe_normalize_temperature(temperature, model)
    if server_tools.blank?
      return super(
        messages,
        tools: tools,
        temperature: normalized_temperature,
        model: model,
        params: normalized_params,
        headers: headers,
        schema: schema,
        thinking: thinking,
        tool_prefs: tool_prefs,
        &block
      )
    end

    payload = render_payload(
      messages,
      tools: tools,
      tool_prefs: tool_prefs,
      temperature: normalized_temperature,
      model: model,
      stream: block.present?,
      schema: schema,
      thinking: thinking
    )
    payload[:tools] = Array(payload[:tools]) + server_tools
    payload = RubyLLM::Utils.deep_merge(payload, normalized_params)

    if block
      stream_response @connection, payload, headers, &block
    else
      sync_response @connection, payload, headers
    end
  end

  def stream_response(connection, payload, additional_headers = {}, &)
    stack = (Thread.current[STREAM_STACK_KEY] ||= [])
    meta = fresh_stream_meta
    stack.push(meta)
    completed = false
    message = attach_stream_stop_info!(super, meta)
    completed = true
    notify_stream_end!(meta, completed: true)
    message
  rescue JSON::ParserError => e
    attach_stream_stop_info!(e, meta, include_content: true)
    raise
  ensure
    notify_stream_end!(meta, completed: false) unless completed
    stack&.pop
    Thread.current[STREAM_STACK_KEY] = nil if stack&.empty?
  end

  def build_chunk(data)
    capture_stream_stop_info!(data)
    chunk = super
    attach_stream_tool_deltas!(chunk, data)
    attach_stream_chunk_status!(chunk, data)
    chunk
  end

  def parse_completion_response(response)
    message = super
    attach_sync_stop_info!(message, response)
  rescue JSON::ParserError => e
    attach_sync_stop_info!(e, response, include_content: true)
    raise
  end

  private

  def capture_stream_stop_info!(data)
    meta = Thread.current[STREAM_STACK_KEY]&.last
    choice = data.is_a?(Hash) ? Array(data['choices']).first : nil
    return unless meta && choice.is_a?(Hash)

    delta = choice['delta'].is_a?(Hash) ? choice['delta'] : {}
    meta[:finish_reasons].concat(choice_finish_reasons(choice, delta))
    append_stream_text_fields!(meta, delta)
    capture_stream_tool_calls!(meta, delta['tool_calls'])
  end

  def append_stream_text_fields!(meta, delta)
    %w[refusal content].each { |k| meta[k.to_sym] << delta[k] if delta[k].is_a?(String) }
  end

  def choice_finish_reasons(choice, nested)
    nested_hash = nested.is_a?(Hash) ? nested : {}
    [
      choice['finish_reason'], choice['native_finish_reason'],
      nested_hash['finish_reason'], nested_hash['native_finish_reason']
    ].compact
  end

  def fresh_stream_meta
    { finish_reasons: [], refusal: +'', content: +'', stream_tool_calls: [], stream_tool_calls_by_index: {},
      on_stream_end: [], tool_event_seq: 0 }
  end

  def notify_stream_end!(meta, completed:)
    return if meta[:on_stream_end].empty?

    payload = { completed: completed, finish_reasons: patch.normalize_finish_reasons(meta[:finish_reasons]) || [],
                refusal: patch.stripped_string_presence(meta[:refusal]), ambiguous_tool_calls: ambiguous_stream_tool_calls?(meta) }
    meta[:on_stream_end].each { |callback| callback.call(payload) }
  ensure
    meta[:on_stream_end].clear
  end

  def capture_stream_tool_calls!(meta, raw_calls)
    entries = Array(raw_calls).grep(Hash)
    return if entries.empty?

    slots = meta[:stream_tool_calls]
    active_by_index = meta[:stream_tool_calls_by_index]
    reserved = reserved_stream_tool_oids(entries, slots, active_by_index)
    event_seq = entries.size > 1 ? (meta[:tool_event_seq] += 1) : nil
    seen = patch.event_seen_state(reserved, track_keys: :keys, event_seq: event_seq)
    entries.each_with_index { |entry, pos| record_stream_tool_entry!(slots, active_by_index, patch.item_seen_state(seen, reserved, pos), entry) }
    reconcile_deferred_stream_slots!(slots)
  end

  def reconcile_deferred_stream_slots!(slots)
    pairs = patch.deferred_provisional_reconciliations(slots.map { stream_slot_info(it) })
    return if pairs.empty?

    by_oid = slots.index_by(&:object_id)
    pairs.each { |rec_oid, don_oid| absorb_deferred_stream_slot!(slots, by_oid[rec_oid], by_oid[don_oid]) }
  end

  def absorb_deferred_stream_slot!(slots, recipient, donor)
    return unless recipient && donor

    slots.delete_if { it.equal?(donor) }
    recipient[:name] ||= donor[:name]
    recipient[:arguments] << donor[:arguments] if donor[:arguments].is_a?(String) && !donor[:arguments].empty?
    merge_stream_slot_events!(recipient, donor)
  end

  def merge_stream_slot_events!(target, source)
    return unless source[:events]&.any?

    (target[:events] ||= Set.new).merge(source[:events])
  end

  def reserved_stream_tool_oids(entries, slots, active_by_index)
    patch.reserve_event_tool_slots(
      entries,
      slots: slots.map { stream_slot_info(it) },
      by_index: ->(idx, id) { (active_by_index[idx] || unindexed_stream_slot_for_id(slots, id))&.object_id },
      by_id: ->(id) { latest_stream_slot_for_id(slots, id)&.object_id },
      active_index: ->(idx) { active_by_index[idx]&.object_id }
    )
  end

  def stream_slot_info(slot)
    { ref: slot.object_id, id: slot[:id], name: slot[:name], arguments: slot[:arguments],
      indexed: !slot[:index].nil?, provisional: slot[:id].blank?, events: slot[:events] }
  end

  def record_stream_tool_entry!(slots, active_by_index, seen, entry)
    attrs = extract_stream_tool_attrs(entry, seen[:keys])
    slot = resolve_stream_tool_slot(slots, active_by_index, seen, attrs)
    apply_stream_tool_attrs!(slot, attrs, seen)
  end

  def extract_stream_tool_attrs(entry, seen_keys)
    index = entry['index']
    id = entry['id'].to_s.strip.presence
    { index: index, id: id, name: entry.dig('function', 'name').to_s.strip.presence,
      arguments: entry.dig('function', 'arguments'), force_new: duplicate_raw_event_entry?(seen_keys, index, id) }
  end

  def apply_stream_tool_attrs!(slot, attrs, seen)
    slot[:id] ||= attrs[:id]
    slot[:name] ||= attrs[:name]
    args = attrs[:arguments]
    slot[:arguments] << args if args.is_a?(String) && !args.empty?
    (slot[:events] ||= Set.new) << seen[:event_seq] if seen[:event_seq]
    seen[:touched] << slot.object_id
  end

  def duplicate_raw_event_entry?(seen_in_event, index, id) = (key = raw_event_entry_key(index, id)) ? !seen_in_event.add?(key) : false
  def raw_event_entry_key(index, id) = index.nil? ? ([:id, id] if id) : [:index, index]

  def resolve_stream_tool_slot(slots, active_by_index, seen, attrs)
    index = attrs[:index]
    current = find_stream_tool_slot(slots, active_by_index, seen, attrs)
    if current && seen[:touched].exclude?(current.object_id)
      reconciled = reconcile_stream_tool_slot!(slots, active_by_index, current, seen, attrs)
      return reconciled if reconciled
      return current.tap { bind_stream_tool_index!(it, active_by_index, index) } if reuse_stream_tool_slot?(current, attrs)
    end

    slot = { index: index, id: carried_stream_tool_id(current, attrs), name: carried_stream_tool_name(current, attrs), arguments: +'' }
    slots << slot
    active_by_index[index] = slot unless index.nil?
    slot
  end

  def reconcile_stream_tool_slot!(slots, active_by_index, placeholder, seen, attrs)
    return nil if attrs[:force_new] || seen[:own_reconcile].nil?

    target = slots.find { it.object_id == seen[:own_reconcile] }
    return nil unless target && seen[:touched].exclude?(target.object_id)

    slots.delete_if { it.equal?(placeholder) }
    active_by_index.delete_if { |_, slot| slot.equal?(placeholder) }
    target[:name] ||= placeholder[:name]
    merge_stream_slot_events!(target, placeholder)
    bind_stream_tool_index!(target, active_by_index, attrs[:index])
    target
  end

  def bind_stream_tool_index!(slot, active_by_index, index)
    return if index.nil?

    slot[:index] = index if slot[:index].nil?
    active_by_index[index] = slot
  end

  def find_stream_tool_slot(slots, active_by_index, seen, attrs)
    unless attrs[:index].nil?
      return active_by_index[attrs[:index]] ||
             unindexed_stream_slot_for_id(slots, attrs[:id]) ||
             unindexed_stream_slot_for_new_index(slots, seen, attrs)
    end

    unindexed_stream_tool_slot(slots, seen, attrs)
  end

  def unindexed_stream_slot_for_id(slots, id)
    id.blank? ? nil : patch.unique_provisional_slot(slots) { it[:id] == id && it[:index].nil? }
  end

  def unindexed_stream_slot_for_new_index(slots, seen, attrs)
    id = attrs[:id]
    return nil if id.present? && slots.any? { it[:id] == id }

    patch.unique_provisional_slot(available_stream_slots(slots, seen, attrs[:name])) do |slot|
      slot[:index].nil? && (id.blank? || slot[:id].blank?) &&
        patch.continuable_for_new_index?(slot[:arguments], attrs[:arguments], provisional: slot[:id].blank?, incoming_id: id)
    end
  end

  def unindexed_stream_tool_slot(slots, seen, attrs)
    id = attrs[:id]
    return blank_id_stream_tool_slot(slots, seen, attrs[:name], attrs[:arguments]) if id.blank?

    existing = latest_stream_slot_for_id(slots, id)
    return patch.known_id_available?(existing.object_id, seen) ? existing : nil if existing

    patch.unique_provisional_slot(available_stream_slots(slots, seen, attrs[:name])) do |slot|
      slot[:id].blank? && patch.continuable_slot_args?(slot[:arguments], attrs[:arguments])
    end
  end

  def patch = Llm::OpenRouterServerToolsPatch
  def latest_stream_slot_for_id(slots, id) = slots.reverse_each.find { it[:id] == id }

  def blank_id_stream_tool_slot(slots, seen, name, arguments)
    candidates = available_stream_slots(slots, seen, name).select { patch.continuable_slot_args?(it[:arguments], arguments) }
    candidates = patch.continuation_tail_candidates(candidates, arguments) { it[:arguments] }
    patch.pick_blank_id_slot(candidates, latest: slots.last) { it[:id].blank? }
  end

  def available_stream_slots(slots, seen, name = nil) = slots.select { patch.compatible_slot?(it.object_id, it[:name], seen, name) }
  def reuse_stream_tool_slot?(current, attrs) = current && !attrs[:force_new] && !new_stream_tool_slot?(current, attrs)
  def carried_stream_tool_name(current, attrs) = attrs[:name] || (current[:name] if attrs[:force_new] && current)

  def carried_stream_tool_id(current, attrs)
    return attrs[:id] if attrs[:id].present?
    return current[:id] if current && (attrs[:force_new] || switched_stream_tool_name?(current[:name], attrs[:name]))

    nil
  end

  def new_stream_tool_slot?(current, attrs)
    distinct_stream_tool_id?(current[:id], id: attrs[:id]) || switched_stream_tool_name?(current[:name], attrs[:name])
  end

  def distinct_stream_tool_id?(current_id, id:) = id.present? && current_id.present? && current_id != id
  def switched_stream_tool_name?(current_name, name) = name.present? && current_name.present? && current_name != name

  def attach_stream_stop_info!(target, meta, include_content: false)
    patch.attach_stop_info!(
      target,
      finish_reasons: meta[:finish_reasons],
      refusal: meta[:refusal],
      tool_calls: include_content ? [] : meta[:stream_tool_calls],
      ambiguous_tool_calls: !include_content && ambiguous_stream_tool_calls?(meta),
      content: include_content ? meta[:content] : nil
    )
  end

  def ambiguous_stream_tool_calls?(meta)
    patch.unresolved_provisional_contention?(meta[:stream_tool_calls].map { stream_slot_info(it) })
  end

  def attach_stream_tool_deltas!(chunk, data)
    return unless chunk && data.is_a?(Hash)

    raw_calls = Array(data.dig('choices', 0, 'delta', 'tool_calls')).grep(Hash)
    return if raw_calls.empty?

    deltas = raw_calls.map { |entry| build_stream_tool_delta(entry) }
    chunk.instance_variable_set(STREAM_TOOL_DELTAS_IVAR, deltas)
  end

  def build_stream_tool_delta(entry)
    {
      index: entry['index'],
      id: entry['id'],
      name: entry.dig('function', 'name'),
      arguments: entry.dig('function', 'arguments'),
      thought_signature: (extract_tool_call_thought_signature(entry) if respond_to?(:extract_tool_call_thought_signature, true))
    }
  end

  def attach_stream_chunk_status!(chunk, data)
    return unless chunk && data.is_a?(Hash)

    choice = Array(data['choices']).first
    choice_hash = choice.is_a?(Hash) ? choice : {}
    delta = choice_hash['delta'].is_a?(Hash) ? choice_hash['delta'] : {}
    chunk.instance_variable_set(STREAM_CHUNK_STATUS_IVAR, build_stream_chunk_status(choice_hash, delta))
  end

  def build_stream_chunk_status(choice_hash, delta)
    {
      finish_reasons: patch.normalize_finish_reasons(choice_finish_reasons(choice_hash, delta)) || [],
      refusal: patch.stripped_string_presence(delta['refusal']),
      stream_managed: !Thread.current[STREAM_STACK_KEY].nil?
    }
  end

  def attach_sync_stop_info!(message, response, include_content: false)
    choice = parsed_sync_choice(response)
    return message unless message && choice

    msg = choice['message'].is_a?(Hash) ? choice['message'] : {}
    Llm::OpenRouterServerToolsPatch.attach_stop_info!(
      message,
      finish_reasons: choice_finish_reasons(choice, msg),
      refusal: msg['refusal'],
      tool_calls: extract_raw_tool_calls(msg['tool_calls']),
      content: include_content ? msg['content'] : nil
    )
  end

  def parsed_sync_choice(response)
    body = response.respond_to?(:body) ? response.body : nil
    body = JSON.parse(body) if body.is_a?(String)
    choice = body.is_a?(Hash) ? Array(body['choices']).first : nil
    choice if choice.is_a?(Hash)
  rescue JSON::ParserError
    nil
  end

  def extract_raw_tool_calls(raw_calls)
    Array(raw_calls).grep(Hash).filter_map do |tc|
      id = tc['id'].to_s.strip.presence
      name = tc.dig('function', 'name').to_s.strip.presence
      { id: id, name: name } if id || name
    end
  end

  def disable_reasoning_with_flag?(model, thinking)
    effort = thinking.respond_to?(:effort) ? thinking.effort : thinking.to_h[:effort] || thinking.to_h['effort']
    return false unless effort.to_s == 'none'

    model_id = model.respond_to?(:id) ? model.id : model
    Llm::ModelParameters.for(model_id).disabled_reasoning_uses_flag?
  end
end

RubyLLM::Providers::OpenRouter.prepend(Llm::OpenRouterServerToolsPatch) if defined?(RubyLLM::Providers::OpenRouter)
RubyLLM::StreamAccumulator.prepend(Llm::OpenRouterServerToolsPatch::StreamAccumulatorPatch) if defined?(RubyLLM::StreamAccumulator)

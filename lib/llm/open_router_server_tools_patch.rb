# frozen_string_literal: true

module Llm; end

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
      seen = patch.event_seen_state(reserved, track_keys: :slots)
      deltas.each_with_index { |delta, pos| accumulate_indexed_tool_delta(delta, patch.item_seen_state(seen, reserved, pos)) }
    end

    def reserved_call_oids(deltas)
      patch.reserve_event_tool_slots(
        deltas,
        slots: @tool_calls.values.map { call_info(it) },
        by_index: ->(idx, id) { indexed_or_unindexed_call(idx, id)&.object_id },
        by_id: ->(id) { @tool_calls[id]&.object_id },
        active_index: ->(idx) { @tool_calls_by_index[idx]&.object_id }
      )
    end

    def init_indexed_tool_state!
      @tool_calls_by_index = {}
      @provisional_tool_call_ids = Set.new
      @indexed_tool_call_ids = Set.new
      @tool_call_order = {}
      @next_tool_call_seq = 0
    end

    def accumulate_indexed_tool_delta(delta, seen)
      existing = patch.duplicate_event_entry?(seen[:slots], delta) ? nil : resolve_indexed_tool_call(delta, seen)
      existing = nil if existing && seen[:touched].include?(existing.object_id)
      target = resolve_target_tool_call(existing, delta, seen)
      seen[:touched] << target.object_id
    end

    def resolve_target_tool_call(existing, delta, seen)
      return start_indexed_tool_call(delta) unless existing

      reconciled = reconcile_provisional_call!(existing, delta, seen)
      return reconciled if reconciled

      cont = patch.continuation_tool_delta?(existing, normalized_delta_id(delta), delta[:name], provisional: provisional?(existing))
      cont ? append_indexed_tool_delta(existing, delta) : start_indexed_tool_call(delta)
    end

    def reconcile_provisional_call!(placeholder, delta, seen)
      target = seen[:own_reconcile] && @tool_calls.values.find { it.object_id == seen[:own_reconcile] }
      return nil unless target && seen[:touched].exclude?(target.object_id)

      [@tool_calls, @provisional_tool_call_ids, @indexed_tool_call_ids, @tool_call_order].each { it.delete(placeholder.id) }
      @tool_calls_by_index.delete_if { |_, tc| tc.equal?(placeholder) }
      merged = patch.merge_reconciled_delta(delta, name: placeholder.name, thought_signature: placeholder.thought_signature)
      append_indexed_tool_delta(target, merged).tap { @latest_tool_call_id = it.id if @latest_tool_call_id == placeholder.id }
    end

    def normalized_delta_id(delta) = patch.normalized_tool_token(delta[:id])
    def available_calls(seen, name = nil) = @tool_calls.values.select { patch.compatible_slot?(it.object_id, it.name, seen, name) }
    def provisional?(tool_call) = tool_call && @provisional_tool_call_ids&.include?(tool_call.id)
    def patch = Llm::OpenRouterServerToolsPatch
    def call_info(call) = patch.call_slot_info(call, @indexed_tool_call_ids, @provisional_tool_call_ids)

    def indexed_or_unindexed_call(idx, id) = @tool_calls_by_index[idx] || (id && @indexed_tool_call_ids.exclude?(id) ? @tool_calls[id] : nil)

    def resolve_indexed_tool_call(delta, seen)
      id = normalized_delta_id(delta)
      return indexed_or_unindexed_call(delta[:index], id) || unindexed_call_for_new_index(delta, id, seen) unless delta[:index].nil?
      return blank_id_call(delta, seen) if id.nil?
      return (patch.known_id_available?(@tool_calls[id].object_id, seen) ? @tool_calls[id] : nil) if @tool_calls[id]

      args = delta[:arguments]
      patch.unique_provisional_slot(available_calls(seen, delta[:name])) { provisional?(it) && patch.continuable_slot_args?(it.arguments, args) }
    end

    def unindexed_call_for_new_index(delta, id, seen)
      return nil if id && @tool_calls.key?(id)

      patch.unique_provisional_slot(available_calls(seen, delta[:name])) { patch.continuable_new_index_slot?(call_info(it), id, delta[:arguments]) }
    end

    def blank_id_call(delta, seen)
      cands = available_calls(seen, delta[:name]).select { patch.continuable_slot_args?(it.arguments, delta[:arguments]) }
      patch.pick_blank_id_slot(cands, latest: @tool_calls[@latest_tool_call_id]) { provisional?(it) }
    end

    def append_indexed_tool_delta(existing, delta) = patch.append_tool_delta_fields!(update_existing_tool_call(existing, delta), delta)

    def update_existing_tool_call(existing, delta)
      new_id = provisional?(existing) && normalized_delta_id(delta) ? normalized_delta_id(delta) : existing.id
      new_name = existing.name.presence || patch.normalized_tool_token(delta[:name])
      return bind_existing_index!(existing, delta[:index]) if new_id == existing.id && new_name == existing.name

      updated = RubyLLM::ToolCall.new(id: new_id, name: new_name, arguments: existing.arguments, thought_signature: existing.thought_signature)
      promote_key!(existing, updated, new_id, delta[:index])
    end

    def bind_existing_index!(call, index) = index.nil? || @tool_calls_by_index[index].equal?(call) ? call : promote_key!(call, call, call.id, index)

    def promote_key!(existing, updated, new_id, index)
      patch.rekey_tool_call_state!(existing.id, new_id, index, [@provisional_tool_call_ids, @tool_calls], @indexed_tool_call_ids)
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
      @latest_tool_call_id = id
      store_tool_call!(id, patch.build_stream_tool_call(id, delta), delta[:index])
    end

    def store_tool_call!(id, tool_call, index)
      @tool_calls[id] = tool_call
      @tool_calls.replace(@tool_calls.sort_by { |key, _| @tool_call_order[key] || [Float::INFINITY, Float::INFINITY] }.to_h)
      @tool_calls_by_index[index] = tool_call unless index.nil?
      tool_call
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

  def self.call_slot_info(call, indexed_ids, provisional_ids)
    provisional = provisional_ids.include?(call.id)
    { ref: call.object_id, id: provisional ? nil : call.id, name: call.name, arguments: call.arguments,
      indexed: indexed_ids.include?(call.id), provisional: provisional }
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

  def self.named_slot_match?(slot_info, delta_info)
    return false unless exact_tool_name?(slot_info[:name], delta_info[:name])
    return continuable_new_index_slot?(slot_info, delta_info[:id], delta_info[:arguments]) unless delta_info[:index].nil?

    (delta_info[:id].nil? || slot_info[:provisional]) && continuable_slot_args?(slot_info[:arguments], delta_info[:arguments])
  end

  def self.unique_named_slot_ref(slot_infos, delta_info, reserved)
    return nil if delta_info[:id] && slot_infos.any? { it[:id] == delta_info[:id] }

    candidates = slot_infos.filter_map { it[:ref] if reserved.exclude?(it[:ref]) && named_slot_match?(it, delta_info) }
    candidates.first if candidates.size == 1
  end

  def self.unique_provisional_slot_ref(slot_infos, delta_info, reserved)
    return nil if delta_info[:id].nil? || slot_infos.any? { it[:id] == delta_info[:id] }

    candidates = slot_infos.filter_map { it[:ref] if reserved.exclude?(it[:ref]) && provisional_event_slot_match?(it, delta_info) }
    candidates.first if candidates.size == 1
  end

  def self.provisional_event_slot_match?(info, delta_info)
    return false unless compatible_tool_name?(info[:name], delta_info[:name])
    return continuable_new_index_slot?(info, delta_info[:id], delta_info[:arguments]) unless delta_info[:index].nil?

    info[:provisional] && continuable_slot_args?(info[:arguments], delta_info[:arguments])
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

  def self.event_seen_state(reserved, track_keys: nil)
    state = { touched: Set.new, reserved: reserved[:exact], reserved_indexed: reserved[:indexed] }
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

  def self.reconcile_target_for_slot(slot_infos, current_info, delta_info, excluded, mode: :all)
    return nil unless reconcilable_indexed_slot?(current_info, delta_info)

    if mode != :provisional
      by_id = reconcile_known_id_target(slot_infos, current_info, delta_info, excluded)
      return by_id unless by_id.nil?
      return nil if mode == :known_id
    end
    return nil if non_blank_string?(delta_info[:arguments]) || slot_infos.any? { it[:id] == delta_info[:id] }

    reconcile_provisional_target(slot_infos, current_info, delta_info, excluded)
  end

  def self.reconcile_known_id_target(slot_infos, current_info, delta_info, excluded)
    matches = slot_infos.select do |info|
      info[:id] == delta_info[:id] && !info[:indexed] && excluded.exclude?(info[:ref]) &&
        reconcile_compatible_target?(info, current_info, delta_info)
    end
    matches.first[:ref] if matches.size == 1
  end

  def self.reconcile_provisional_target(slot_infos, current_info, delta_info, excluded)
    matches = slot_infos.select { reconcile_provisional_match?(it, current_info, delta_info, excluded) }
    return matches.first&.dig(:ref) if matches.size <= 1

    unique_exact_named_ref(matches, normalized_tool_token(delta_info[:name]) || normalized_tool_token(current_info[:name]))
  end

  def self.reconcile_provisional_match?(info, current_info, delta_info, excluded)
    info[:provisional] && !info[:indexed] && non_blank_string?(info[:arguments]) &&
      excluded.exclude?(info[:ref]) && reconcile_compatible_target?(info, current_info, delta_info)
  end

  def self.unique_exact_named_ref(matches, name)
    exact = name ? matches.select { exact_tool_name?(it[:name], name) } : []
    exact.first[:ref] if exact.size == 1
  end

  def self.reconcile_compatible_target?(target_info, current_info, delta_info)
    target_info[:ref] != current_info[:ref] &&
      compatible_tool_name?(target_info[:name], current_info[:name]) &&
      compatible_tool_name?(target_info[:name], delta_info[:name]) &&
      continuable_slot_args?(target_info[:arguments], delta_info[:arguments])
  end

  def self.reserve_event_tool_slots(items, slots:, by_index:, by_id:, active_index: nil)
    state = { acc: { indexed: Set.new, exact: Set.new, by_pos: {}, reconcile_by_pos: {} },
              claimed: Set.new, indexed_pos: [], first_pos: first_event_key_positions(items),
              slots: slots, info_by_ref: slots.index_by { it[:ref] }, active_index: active_index }
    reserve_indexed_event_slots!(items, state, by_index)
    reserve_id_event_slots!(items, state, by_id)
    reserve_reconcile_event_slots!(state, mode: :known_id)
    reserve_provisional_and_reconcile!(items, state)
    state[:acc]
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

  def self.reserve_indexed_event_slots!(items, state, by_index)
    items.each_with_index do |item, pos|
      idx = tool_entry_field(item, :index)
      next if idx.nil? || duplicate_event_pos?(item, pos, state[:first_pos])

      id = normalized_tool_token(tool_entry_field(item, :id))
      next unless (ref = by_index.call(idx, id))

      state[:acc][:indexed] << ref
      state[:acc][:exact] << ref
      state[:claimed] << pos
      state[:indexed_pos] << [pos, idx, event_delta_info(item, idx, id)]
    end
  end

  def self.claim_reconciled_slot!(state, pos, target_ref)
    state[:acc][:indexed] << target_ref
    state[:acc][:exact] << target_ref
    state[:acc][:reconcile_by_pos][pos] = target_ref
  end

  def self.reserve_id_event_slots!(items, state, by_id)
    items.each_with_index do |item, pos|
      next unless tool_entry_field(item, :index).nil?
      next if duplicate_event_pos?(item, pos, state[:first_pos])

      id = normalized_tool_token(tool_entry_field(item, :id))
      next unless id && (ref = by_id.call(id))
      next if state[:acc][:indexed].include?(ref)

      state[:acc][:exact] << ref
      state[:claimed] << pos
    end
  end

  def self.reserve_reconcile_event_slots!(state, mode:)
    return unless state[:active_index]

    loop do
      break unless reserve_one_reconcile!(state, mode: mode)
    end
  end

  def self.reserve_provisional_and_reconcile!(items, state)
    loop do
      progressed = reserve_named_event_slots!(items, state)
      progressed = true if reserve_provisional_event_slots!(items, state)
      next if progressed
      break unless state[:active_index] && reserve_one_reconcile!(state, mode: :provisional)
    end
  end

  def self.reserve_one_reconcile!(state, mode:)
    state[:indexed_pos].each do |pos, idx, info|
      next if state[:acc][:reconcile_by_pos].key?(pos)

      cur_info = state[:info_by_ref][state[:active_index].call(idx)]
      next unless cur_info

      target_ref = reconcile_target_for_slot(state[:slots], cur_info, info, state[:acc][:exact], mode: mode)
      next unless target_ref

      claim_reconciled_slot!(state, pos, target_ref)
      return true
    end
    false
  end

  def self.reserve_named_event_slots!(items, state)
    reserve_unclaimed_event_slots!(items, state) do |info, reserved|
      unique_named_slot_ref(state[:slots], info, reserved) if info[:name]
    end
  end

  def self.reserve_provisional_event_slots!(items, state)
    reserve_unclaimed_event_slots!(items, state) do |info, reserved|
      unique_provisional_slot_ref(state[:slots], info, reserved) if info[:id]
    end
  end

  def self.reserve_unclaimed_event_slots!(items, state)
    any_progressed = false
    loop do
      progressed = false
      items.each_with_index do |item, pos|
        next if state[:claimed].include?(pos) || duplicate_event_pos?(item, pos, state[:first_pos])
        next unless (ref = yield(event_delta_info(item), state[:acc][:exact]))

        state[:acc][:exact] << ref
        state[:acc][:by_pos][pos] = ref
        state[:claimed] << pos
        progressed = true
        any_progressed = true
      end
      break unless progressed
    end
    any_progressed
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
    meta = { finish_reasons: [], refusal: +'', content: +'', stream_tool_calls: [], stream_tool_calls_by_index: {} }
    stack.push(meta)
    attach_stream_stop_info!(super, meta)
  rescue JSON::ParserError => e
    attach_stream_stop_info!(e, meta, include_content: true)
    raise
  ensure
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

  def capture_stream_tool_calls!(meta, raw_calls)
    entries = Array(raw_calls).grep(Hash)
    slots = meta[:stream_tool_calls]
    active_by_index = meta[:stream_tool_calls_by_index]
    reserved = reserved_stream_tool_oids(entries, slots, active_by_index)
    seen = patch.event_seen_state(reserved, track_keys: :keys)
    entries.each_with_index { |entry, pos| record_stream_tool_entry!(slots, active_by_index, patch.item_seen_state(seen, reserved, pos), entry) }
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
      indexed: !slot[:index].nil?, provisional: slot[:id].blank? }
  end

  def record_stream_tool_entry!(slots, active_by_index, seen, entry)
    index = entry['index']
    id = entry['id'].to_s.strip.presence
    name = entry.dig('function', 'name').to_s.strip.presence
    arguments = entry.dig('function', 'arguments')
    duplicate = duplicate_raw_event_entry?(seen[:keys], index, id)
    slot = resolve_stream_tool_slot(slots, active_by_index, seen,
                                    { index: index, id: id, name: name, arguments: arguments, force_new: duplicate })
    slot[:id] ||= id
    slot[:name] ||= name
    slot[:arguments] << arguments if arguments.is_a?(String) && !arguments.empty?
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
    Llm::OpenRouterServerToolsPatch.attach_stop_info!(
      target,
      finish_reasons: meta[:finish_reasons],
      refusal: meta[:refusal],
      tool_calls: include_content ? [] : meta[:stream_tool_calls],
      content: include_content ? meta[:content] : nil
    )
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
    status = {
      finish_reasons: choice_finish_reasons(choice_hash, delta).filter_map { |r| r.to_s.strip.downcase.presence }.uniq,
      refusal: delta['refusal'].is_a?(String) ? delta['refusal'].strip.presence : nil
    }
    chunk.instance_variable_set(STREAM_CHUNK_STATUS_IVAR, status)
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

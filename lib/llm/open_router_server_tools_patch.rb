# frozen_string_literal: true

module Llm; end

require_relative 'open_router_stream_json_prefix'
require_relative 'open_router_stream_tool_matcher'
require_relative 'open_router_stream_slot_helpers'
require_relative 'open_router_stream_accumulator_reconciler'

module Llm::OpenRouterServerToolsPatch
  extend Llm::OpenRouterStreamSlotHelpers

  SERVER_TOOLS_PARAM = :openrouter_server_tools_payload
  OMIT_TEMPERATURE_PARAM = :openrouter_omit_temperature
  STREAM_STACK_KEY = :onelink_openrouter_stream_meta_stack
  MESSAGE_STOP_INFO_IVAR = :@onelink_provider_stop_info
  STREAM_TOOL_DELTAS_IVAR = :@onelink_stream_tool_deltas
  STREAM_CHUNK_STATUS_IVAR = :@onelink_stream_chunk_status

  def self.read_ivar(target, ivar) = target.instance_variable_defined?(ivar) ? target.instance_variable_get(ivar) : nil
  def self.provider_stop_info(message) = read_ivar(message, MESSAGE_STOP_INFO_IVAR) || {}
  def self.stream_tool_deltas(chunk) = read_ivar(chunk, STREAM_TOOL_DELTAS_IVAR)
  def self.stream_chunk_status(chunk) = read_ivar(chunk, STREAM_CHUNK_STATUS_IVAR)
  def self.normalized_tool_token(value) = value.nil? ? nil : stripped_string_presence(value.to_s)
  def self.tool_entry_field(item, key) = item.key?(key) ? item[key] : item[key.to_s]

  def self.tool_entry_function_field(item, key)
    return item[key] if item.key?(key)
    return item[key.to_s] if item.key?(key.to_s)

    fn = item['function'] || item[:function]
    fn.is_a?(Hash) ? tool_entry_field(fn, key) : nil
  end

  def self.call_slot_info(call, indexed_ids, provisional_ids, events = nil, cursor = nil)
    provisional = provisional_ids.include?(call.id)
    { ref: call.object_id, slot: call, id: provisional ? nil : call.id, name: call.name, arguments: call.arguments,
      cursor: cursor, indexed: indexed_ids.include?(call.id), provisional: provisional, events: events }
  end

  def self.merge_reconciled_delta(delta, name:, thought_signature:)
    delta.merge(name: normalized_tool_token(delta[:name]) || normalized_tool_token(name),
                thought_signature: delta[:thought_signature] || thought_signature)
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

  def self.final_conflict?(total_keys:, final_keys:, non_final_seen:) = final_keys.any? && (non_final_seen || total_keys > 1 || final_keys.size > 1)

  def self.active_final_conflict?(total_keys, final_keys, placeholders)
    (total_keys - placeholders.size) > 1 || final_keys.count { |slot_key, _| placeholders.exclude?(slot_key) } > 1
  end

  def self.reconcile_compatible_target?(target_info, current_info, delta_info)
    target_info[:ref] != current_info[:ref] &&
      !Llm::OpenRouterStreamToolMatcher.disjoint_events?(target_info[:events], current_info[:events]) &&
      compatible_tool_name?(target_info[:name], current_info[:name]) &&
      compatible_tool_name?(target_info[:name], delta_info[:name]) &&
      continuable_slot_args?(target_info[:arguments], delta_info[:arguments], target_info[:cursor])
  end

  def self.merge_event_map!(events_map, from_key, to_key)
    return if from_key == to_key || !(events = events_map.delete(from_key))

    (events_map[to_key] ||= Set.new).merge(events)
  end

  def self.continuation_tail_candidates(*, **, &) = Llm::OpenRouterStreamToolMatcher.continuation_tail_candidates(*, **, &)
  def self.unique_continuation_slot(*, **, &) = Llm::OpenRouterStreamToolMatcher.unique_continuation_slot(*, **, &)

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

  def self.duplicate_event_pos?(item, pos, first_pos) = (key = event_entry_key(item)) && first_pos[key] != pos

  def self.pick_blank_id_slot(available, latest:, &)
    return nil if available.empty?
    return latest if latest && available.any? { |slot| slot.equal?(latest) }
    return available.first if available.size == 1

    unique_provisional_slot(available, &)
  end

  def self.unique_provisional_slot(available, &) = ((cands = available.select(&)).size == 1 ? cands.first : nil)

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

  def self.stripped_string_presence(value)
    return nil unless value.is_a?(String)
    return value.strip.presence if value.valid_encoding?

    value if non_blank_string?(value)
  end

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
      stream_tool_calls_by_id: {}, stream_unindexed_by_id: {}, stream_tool_order: {}.compare_by_identity, stream_tool_seq: 0,
      stream_tool_cursors: {}.compare_by_identity, on_stream_end: [], tool_event_seq: 0 }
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
    reserved = reserved_stream_tool_oids(entries, meta)
    event_seq = entries.size > 1 ? (meta[:tool_event_seq] += 1) : nil
    seen = patch.event_seen_state(reserved, track_keys: :keys, event_seq: event_seq)
                .merge(cursors: meta[:stream_tool_cursors], meta: meta, unindexed: [slots.any? { it[:index].nil? }])
    entries.each_with_index { |entry, pos| record_stream_tool_entry!(slots, active_by_index, patch.item_seen_state(seen, reserved, pos), entry) }
    reconcile_deferred_stream_slots!(meta)
  end

  def reconcile_deferred_stream_slots!(meta)
    slots = meta[:stream_tool_calls]
    pairs = patch.deferred_provisional_reconciliations(slots.map { stream_slot_info(it, meta[:stream_tool_cursors]) })
    return if pairs.empty?

    by_oid = slots.index_by(&:object_id)
    pairs.each { |rec_oid, don_oid| absorb_deferred_stream_slot!(meta, by_oid[rec_oid], by_oid[don_oid]) }
  end

  def absorb_deferred_stream_slot!(meta, recipient, donor)
    return unless recipient && donor

    transfer_stream_cursor!(meta[:stream_tool_cursors], donor, recipient)
    retire_stream_slot_id!(meta, donor)
    meta[:stream_tool_calls].delete_if { it.equal?(donor) }
    recipient[:name] ||= donor[:name]
    recipient[:arguments] << donor[:arguments] if patch.non_empty_string?(donor[:arguments])
    merge_stream_slot_events!(recipient, donor)
  end

  def transfer_stream_cursor!(cursors, donor, recipient)
    return unless cursors

    cursor = cursors.delete(donor)
    cursors[recipient] = cursor if cursor && recipient[:arguments].empty?
  end

  def merge_stream_slot_events!(target, source)
    return unless source[:events]&.any?

    (target[:events] ||= Set.new).merge(source[:events])
  end

  def reserved_stream_tool_oids(entries, meta)
    active_by_index = meta[:stream_tool_calls_by_index]
    by_id = meta[:stream_tool_calls_by_id]
    unindexed_by_id = meta[:stream_unindexed_by_id]
    patch.reserve_event_tool_slots(
      entries,
      slots: meta[:stream_tool_calls].map { stream_slot_info(it, meta[:stream_tool_cursors]) },
      by_index: ->(idx, id) { (active_by_index[idx] || unindexed_stream_slot_for_id(unindexed_by_id, id))&.object_id },
      by_id: ->(id) { latest_stream_slot_for_id(by_id, id)&.object_id },
      active_index: ->(idx) { active_by_index[idx]&.object_id }
    )
  end

  def stream_slot_cursor(cursors, slot) = cursors ? (cursors[slot] ||= Llm::OpenRouterStreamJsonPrefix::Cursor.new) : nil

  def stream_slot_info(slot, cursors = nil)
    { ref: slot.object_id, slot: slot, id: slot[:id], name: slot[:name], arguments: slot[:arguments],
      cursor: stream_slot_cursor(cursors, slot), indexed: !slot[:index].nil?, provisional: slot[:id].blank?, events: slot[:events] }
  end

  def record_stream_tool_entry!(slots, active_by_index, seen, entry)
    attrs = extract_stream_tool_attrs(entry, seen[:keys])
    slot = resolve_stream_tool_slot(slots, active_by_index, seen, attrs)
    apply_stream_tool_attrs!(slot, attrs, seen)
  end

  def extract_stream_tool_attrs(entry, seen_keys)
    index = entry['index']
    id = patch.normalized_tool_token(entry['id'])
    { index: index, id: id, name: patch.normalized_tool_token(entry.dig('function', 'name')),
      arguments: entry.dig('function', 'arguments'), force_new: duplicate_raw_event_entry?(seen_keys, index, id) }
  end

  def apply_stream_tool_attrs!(slot, attrs, seen)
    bind_stream_slot_id!(seen[:meta], slot, attrs[:id])
    slot[:name] ||= attrs[:name]
    slot[:arguments] << attrs[:arguments] if patch.non_empty_string?(attrs[:arguments])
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
      return current.tap { bind_stream_tool_index!(seen[:meta], it, active_by_index, index) } if reuse_stream_tool_slot?(current, attrs)
    end

    slot = { index: index, id: carried_stream_tool_id(current, attrs), name: carried_stream_tool_name(current, attrs), arguments: +'' }
    slots << slot
    register_stream_slot_id!(seen[:meta], slot)
    index.nil? ? (seen[:unindexed][0] = true) : (active_by_index[index] = slot)
    slot
  end

  def bind_stream_slot_id!(meta, slot, id) = (slot[:id].nil? && id ? register_stream_slot_id!(meta, slot.tap { it[:id] = id }) : nil)
  def register_stream_slot_id!(meta, slot) = patch.register_ordered_slot!(meta, slot)
  def retire_stream_slot_id!(meta, slot) = patch.retire_ordered_slot!(meta, slot)

  def reconcile_stream_tool_slot!(slots, active_by_index, placeholder, seen, attrs)
    target = attrs[:force_new] ? nil : seen[:own_reconcile_slot]
    return nil unless target && seen[:touched].exclude?(target.object_id)

    seen[:cursors]&.delete(placeholder)
    retire_stream_slot_id!(seen[:meta], placeholder)
    slots.delete_if { it.equal?(placeholder) }
    active_by_index.delete_if { |_, slot| slot.equal?(placeholder) }
    target[:name] ||= placeholder[:name]
    merge_stream_slot_events!(target, placeholder)
    bind_stream_tool_index!(seen[:meta], target, active_by_index, attrs[:index])
    target
  end

  def bind_stream_tool_index!(meta, slot, active_by_index, index)
    return if index.nil?

    if slot[:index].nil?
      slot[:index] = index
      patch.unindex_unindexed_slot_id!(meta[:stream_unindexed_by_id], slot[:id], slot)
    end
    active_by_index[index] = slot
  end

  def find_stream_tool_slot(slots, active_by_index, seen, attrs)
    return unindexed_stream_tool_slot(slots, seen, attrs) if attrs[:index].nil?

    active_by_index[attrs[:index]] || unindexed_fallback_slot(slots, seen, attrs)
  end

  def unindexed_fallback_slot(slots, seen, attrs)
    return nil unless seen[:unindexed][0]

    unindexed_stream_slot_for_id(seen[:meta][:stream_unindexed_by_id], attrs[:id]) || unindexed_stream_slot_for_new_index(slots, seen, attrs)
  end

  def unindexed_stream_slot_for_id(unindexed_by_id, id) = patch.unique_unindexed_slot_for_id(unindexed_by_id, id)

  def unindexed_stream_slot_for_new_index(slots, seen, attrs)
    id = attrs[:id]
    return nil if patch.ordered_slot_id_present?(seen[:meta][:stream_tool_calls_by_id], id)

    patch.unique_provisional_slot(available_stream_slots(slots, seen, attrs[:name])) do |slot|
      slot[:index].nil? && (id.blank? || slot[:id].blank?) &&
        patch.continuable_for_new_index?(slot[:arguments], attrs[:arguments],
                                         provisional: slot[:id].blank?, incoming_id: id, cursor: stream_slot_cursor(seen[:cursors], slot))
    end
  end

  def unindexed_stream_tool_slot(slots, seen, attrs)
    return blank_id_stream_tool_slot(slots, seen, attrs[:name], attrs[:arguments]) if attrs[:id].blank?

    existing = latest_stream_slot_for_id(seen[:meta][:stream_tool_calls_by_id], attrs[:id])
    return (patch.known_id_available?(existing.object_id, seen) ? existing : nil) if existing

    provisional_id_stream_slot(slots, seen, attrs)
  end

  def provisional_id_stream_slot(slots, seen, attrs)
    return seen[:own_slot] if seen[:own_verified] && patch.reserved_slot_ready?(seen)
    return nil if seen[:own_reserved] == :deferred

    cands = available_stream_slots(slots, seen, attrs[:name]).select do |slot|
      slot[:id].blank? && patch.continuable_slot_args?(slot[:arguments], attrs[:arguments], stream_slot_cursor(seen[:cursors], slot))
    end
    patch.unique_continuation_slot(cands, attrs[:arguments], **stream_tail_opts(attrs[:name], seen)) { it[:arguments] }
  end

  def patch = Llm::OpenRouterServerToolsPatch
  def latest_stream_slot_for_id(by_id, id) = patch.latest_ordered_slot_for_id(by_id, id)
  def stream_tail_opts(name, seen) = { name: name, slot_name: ->(s) { s[:name] }, slot_cursor: ->(s) { stream_slot_cursor(seen[:cursors], s) } }

  def blank_id_stream_tool_slot(slots, seen, name, arguments)
    return seen[:own_slot] if seen[:own_verified] && patch.reserved_slot_ready?(seen)
    return nil if seen[:own_reserved] == :deferred

    cands = available_stream_slots(slots, seen, name).select do |slot|
      patch.continuable_slot_args?(slot[:arguments], arguments, stream_slot_cursor(seen[:cursors], slot))
    end
    cands = patch.continuation_tail_candidates(cands, arguments, **stream_tail_opts(name, seen)) { it[:arguments] }
    patch.pick_blank_id_slot(cands, latest: slots.last) { it[:id].blank? }
  end

  def available_stream_slots(slots, seen, name = nil)
    return (slot = patch.direct_reserved_slot(seen)) ? [slot] : [] if seen[:own_reserved]

    slots.select { patch.compatible_slot?(it.object_id, it[:name], seen, name) }
  end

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
    patch.unresolved_provisional_contention?(meta[:stream_tool_calls].map { stream_slot_info(it, meta[:stream_tool_cursors]) })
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

require_relative 'open_router_server_tools_patch/stream_accumulator_patch'

RubyLLM::Providers::OpenRouter.prepend(Llm::OpenRouterServerToolsPatch) if defined?(RubyLLM::Providers::OpenRouter)
RubyLLM::StreamAccumulator.prepend(Llm::OpenRouterServerToolsPatch::StreamAccumulatorPatch) if defined?(RubyLLM::StreamAccumulator)

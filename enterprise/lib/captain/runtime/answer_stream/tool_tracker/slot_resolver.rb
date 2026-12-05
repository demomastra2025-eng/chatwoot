# frozen_string_literal: true

# Resolves streamed tool-call delta keys and reconciles provisional placeholders for ToolTracker.
module Captain::Runtime::AnswerStream::ToolTracker::SlotResolver
  private

  def resolve_delta_key(index, id, name, args, seen)
    return resolve_indexed_delta_key(index, id, name, args, seen) unless index.nil?

    [id.nil? ? resolve_blank_id_key(name, args, seen) : resolve_unindexed_id_key(id, name, args, seen), nil]
  end

  def resolve_indexed_delta_key(index, id, name, args, seen)
    reconcile_placeholder_key!(index, seen) || [bind_index_to_key!(index, reusable_indexed_key(index, id, name, args, seen) || next_slot_key!), nil]
  end

  def reusable_indexed_key(index, id, name, args, seen)
    existing = @key_by_index[index] || unindexed_key_for_id(id) || unindexed_key_for_new_index(id, name, args, seen)
    existing if existing && seen[:touched].exclude?(existing) && !switched_name?(existing, name) && !distinct_id?(existing, id)
  end

  def reconcile_placeholder_key!(index, seen)
    placeholder = @key_by_index[index]
    target = seen[:own_reconcile]
    return nil unless placeholder && target && @id_by_key.key?(target) && [placeholder, target].none? { seen[:touched].include?(it) }

    carried_name = @name_by_key[placeholder]
    merge_slot_events!(placeholder, target)
    retire_placeholder_key!(placeholder, target)
    [bind_index_to_key!(index, target), carried_name]
  end

  def merge_slot_events!(from_key, to_key)
    return if from_key == to_key || !(events = @events_by_key.delete(from_key))

    (@events_by_key[to_key] ||= Set.new).merge(events)
  end

  def retire_placeholder_key!(placeholder, target)
    prev_id = @id_by_key[placeholder]
    patch.unindex_ordered_slot_id!(@keys_by_id, @slot_order_by_key, prev_id, placeholder)
    patch.unindex_unindexed_slot_id!(@unindexed_keys_by_id, prev_id, placeholder)
    [@id_by_key, @slot_order_by_key, @name_by_key, @args_by_key, @cursor_by_key, @final_by_key, @index_by_key, @events_by_key].each do |map|
      map.delete(placeholder)
    end
    @key_by_index.delete_if { |_, value| value == placeholder }
    @final_keys.delete_if { |slot_key, _| slot_key == placeholder }
    @last_key = target if @last_key == placeholder
  end

  def reindex_key_id!(key, prev_id, new_id)
    if prev_id
      patch.unindex_ordered_slot_id!(@keys_by_id, @slot_order_by_key, prev_id, key)
      patch.unindex_unindexed_slot_id!(@unindexed_keys_by_id, prev_id, key)
    end
    patch.index_ordered_slot_id!(@keys_by_id, @slot_order_by_key, new_id, key)
    patch.index_unindexed_slot_id!(@unindexed_keys_by_id, @slot_order_by_key, new_id, key) unless @index_by_key.key?(key)
  end

  def known_id_present?(id) = patch.ordered_slot_id_present?(@keys_by_id, id)

  def unindexed_key_for_new_index(id, name, args, seen)
    return nil if @index_by_key.size == @id_by_key.size || known_id_present?(id)

    patch.unique_provisional_slot(available_keys(seen, name)) do |key|
      !@index_by_key.key?(key) && (id.nil? || @id_by_key[key].nil?) &&
        patch.continuable_for_new_index?(@args_by_key[key], args, provisional: @id_by_key[key].nil?, incoming_id: id, cursor: cursor_for_key(key))
    end
  end

  def resolve_unindexed_id_key(id, name, args, seen)
    if (existing = latest_key_for_id(id))
      return patch.known_id_available?(existing, seen) && !switched_name?(existing, name) ? existing : next_slot_key!
    end

    unindexed_provisional_id_key(name, args, seen)
  end

  def unindexed_provisional_id_key(name, args, seen)
    return seen[:own_slot] if verified_reserved_key?(seen)
    return next_slot_key! if seen[:own_reserved] == :deferred

    cands = available_keys(seen, name).select { @id_by_key[it].nil? && patch.continuable_slot_args?(@args_by_key[it], args, cursor_for_key(it)) }
    patch.unique_continuation_slot(cands, args, **tail_slot_opts(name)) { @args_by_key[it] } || next_slot_key!
  end

  def resolve_blank_id_key(name, args, seen)
    return seen[:own_slot] if verified_reserved_key?(seen)
    return next_slot_key! if seen[:own_reserved] == :deferred

    candidates = available_keys(seen, name).select { patch.continuable_slot_args?(@args_by_key[it], args, cursor_for_key(it)) }
    candidates = patch.continuation_tail_candidates(candidates, args, **tail_slot_opts(name)) { @args_by_key[it] }
    patch.pick_blank_id_slot(candidates, latest: @last_key) { |slot_key| @id_by_key[slot_key].nil? } || next_slot_key!
  end

  def tail_slot_opts(name) = { name: name, slot_name: ->(slot_key) { @name_by_key[slot_key] }, slot_cursor: method(:cursor_for_key) }
  def verified_reserved_key?(seen) = seen[:own_verified] && patch.reserved_slot_ready?(seen) && @id_by_key.key?(seen[:own_slot])

  def unindexed_key_for_id(id)
    return nil unless id && @index_by_key.size < @id_by_key.size

    patch.unique_unindexed_slot_for_id(@unindexed_keys_by_id, id)
  end

  def bind_index_to_key!(index, key)
    @key_by_index[index] = key
    unless @index_by_key.key?(key)
      @index_by_key[key] = index
      patch.unindex_unindexed_slot_id!(@unindexed_keys_by_id, @id_by_key[key], key)
    end
    key
  end

  def latest_key_for_id(id) = patch.latest_ordered_slot_for_id(@keys_by_id, id)

  def available_keys(seen, name = nil)
    if seen[:own_reserved]
      reserved_key = patch.direct_reserved_slot(seen)
      return reserved_key && @id_by_key.key?(reserved_key) ? [reserved_key] : []
    end

    @id_by_key.each_key.select { |slot_key| patch.compatible_slot?(slot_key, @name_by_key[slot_key], seen, name) }
  end

  def distinct_id?(key, id) = !id.nil? && !@id_by_key[key].nil? && @id_by_key[key] != id
  def next_slot_key! = [:slot, (@slot_seq += 1)]
  def switched_name?(key, name) = !patch.compatible_tool_name?(@name_by_key[key], name)
end

# frozen_string_literal: true

# Lazy, incrementally updated indexed candidate lookup for fragment application across stream layers.
class Llm::OpenRouterStreamToolMatcher::ApplyIndex
  VALUE_GROUPS = %i[val arr_val].freeze
  EMPTY_STATIC_BUCKETS = [%i[all_empty], %i[prov_empty]].freeze
  WS_STATIC_BUCKETS = [%i[all_empty all_complete], %i[prov_empty prov_complete]].freeze

  def initialize(index: nil, raw_slots: nil)
    @index = index
    @raw_slots = raw_slots&.empty? ? nil : raw_slots
    @removed = nil
  end

  def empty?
    return @index.empty? if @index

    !@raw_slots || (@removed ? @raw_slots.all? { @removed.include?(it[:ref]) } : false)
  end

  def remove_ref!(ref)
    return if ref.nil?
    return @index.remove_ref!(ref) if @index

    (@removed ||= Set.new) << ref if @raw_slots
  end

  def provisional_id_slot(name:, arguments:)
    return nil unless (idx = materialize_non_empty!)

    norm_name = patch.normalized_tool_token(name)
    return unique_compatible_in_bucket(idx, :prov, norm_name)&.[](:slot) unless patch.non_empty_string?(arguments)
    return provisional_non_blank_slot(idx, norm_name, arguments) if patch.non_blank_string?(arguments)

    provisional_ws_slot(idx, norm_name, arguments)
  end

  def blank_id_slot(name:, arguments:, latest:, latest_ref:)
    return nil unless (idx = materialize_non_empty!)

    norm_name = patch.normalized_tool_token(name)
    latest_tgt = latest_target(idx, latest, latest_ref, norm_name)
    return pick_from_static_buckets(idx, [%i[all], %i[prov]], norm_name, latest_tgt) unless patch.non_empty_string?(arguments)
    return blank_non_blank_slot(idx, norm_name, arguments, latest_tgt) if patch.non_blank_string?(arguments)

    blank_open_then_static(idx, norm_name, arguments, latest_tgt, WS_STATIC_BUCKETS)
  end

  def new_index_slot(id:, name:, arguments:)
    return nil unless (idx = materialize_non_empty!)

    norm_id = patch.normalized_tool_token(id)
    norm_name = patch.normalized_tool_token(name)
    return unique_compatible_in_bucket(idx, norm_id ? :unidx_prov : :unidx_inc, norm_name)&.[](:slot) unless patch.non_empty_string?(arguments)

    static_bkeys, open_bkey = new_index_buckets(norm_id, arguments)
    unique_static_or_open(idx, static_bkeys, open_bkey, norm_name, arguments)
  end

  private

  def patch = Llm::OpenRouterServerToolsPatch

  def materialize_non_empty!
    return (@index.empty? ? nil : @index) if @index
    return nil unless @raw_slots

    raw = @removed ? @raw_slots.reject { @removed.include?(it[:ref]) } : @raw_slots
    @raw_slots = @removed = nil
    @index = Llm::OpenRouterStreamToolMatcher::TargetIndex.new(raw.map { Llm::OpenRouterStreamToolMatcher::SlotPrep.prepare_slot(it) })
    @index.empty? ? nil : @index
  end

  def provisional_non_blank_slot(idx, norm_name, arguments)
    e_count = compatible_pool_size(idx, :prov_empty, norm_name)
    if e_count.positive? && prefer_exact_empty?(idx, :prov_empty, norm_name, arguments)
      return provisional_prefer_exact_empty(idx, norm_name, arguments, e_count)
    end

    open = unique_valid_compatible_open(idx, :prov_open, norm_name, arguments)
    return nil if open == :many
    return open[:slot] unless open == :none

    e_count == 1 ? unique_compatible_in_bucket(idx, :prov_empty, norm_name)&.[](:slot) : nil
  end

  def provisional_prefer_exact_empty(idx, norm_name, arguments, e_count)
    pref = unique_valid_named_value_open(idx, :prov_open, norm_name, arguments)
    return nil if pref == :many
    return pref[:slot] unless pref == :none
    return nil unless e_count == 1

    any_open = unique_valid_compatible_open(idx, :prov_open, norm_name, arguments) != :none
    any_open ? nil : unique_compatible_in_bucket(idx, :prov_empty, norm_name)&.[](:slot)
  end

  def provisional_ws_slot(idx, norm_name, arguments)
    open = unique_valid_compatible_open(idx, :prov_open, norm_name, arguments)
    open == :none ? unique_compatible_in_buckets(idx, %i[prov_empty prov_complete], norm_name)&.[](:slot) : (open[:slot] unless open == :many)
  end

  def blank_non_blank_slot(idx, norm_name, arguments, latest_tgt)
    return blank_prefer_exact_empty(idx, norm_name, arguments, latest_tgt) if prefer_exact_empty?(idx, :all_empty, norm_name, arguments)

    blank_open_then_static(idx, norm_name, arguments, latest_tgt, EMPTY_STATIC_BUCKETS)
  end

  def blank_open_then_static(idx, norm_name, arguments, latest_tgt, static_pair)
    return latest_tgt[:slot] if latest_open_match?(idx, latest_tgt, arguments)

    open = unique_valid_compatible_open(idx, :all_open, norm_name, arguments)
    return open[:slot] unless open.is_a?(Symbol)
    return pick_from_static_buckets(idx, static_pair, norm_name, latest_tgt) if open == :none

    prov_open = unique_valid_compatible_open(idx, :prov_open, norm_name, arguments)
    prov_open.is_a?(Symbol) ? nil : prov_open[:slot]
  end

  def blank_prefer_exact_empty(idx, norm_name, arguments, latest_tgt)
    return latest_tgt[:slot] if latest_preferred_value_open?(idx, latest_tgt, norm_name, arguments)

    pref = unique_valid_named_value_open(idx, :all_open, norm_name, arguments)
    return pref[:slot] unless pref.is_a?(Symbol)
    return pick_unique_prov_value_open(idx, norm_name, arguments) if pref == :many

    blank_prefer_exact_empty_fallback(idx, norm_name, arguments, latest_tgt)
  end

  def pick_unique_prov_value_open(idx, name, args) = ((r = unique_valid_named_value_open(idx, :prov_open, name, args)).is_a?(Symbol) ? nil : r[:slot])

  def blank_prefer_exact_empty_fallback(idx, norm_name, arguments, latest_tgt)
    return latest_tgt[:slot] if latest_empty_or_open?(idx, latest_tgt, arguments)

    e_count = compatible_pool_size(idx, :all_empty, norm_name)
    if e_count == 1 && unique_valid_compatible_open(idx, :all_open, norm_name, arguments) == :none
      return unique_compatible_in_bucket(idx, :all_empty, norm_name)&.[](:slot)
    end

    unique_static_or_open(idx, %i[prov_empty], :prov_open, norm_name, arguments)
  end

  def latest_open_match?(idx, latest_tgt, arguments) = latest_tgt && latest_tgt[:open] && idx.target_valid_open_continuation?(latest_tgt, arguments)

  def latest_empty_or_open?(idx, latest_tgt, arguments)
    latest_tgt && (idx.bucket(:all_empty).key?(latest_tgt) || latest_open_match?(idx, latest_tgt, arguments))
  end

  def latest_preferred_value_open?(idx, latest_tgt, norm_name, arguments)
    latest_open_match?(idx, latest_tgt, arguments) && latest_tgt[:name] == norm_name &&
      Llm::OpenRouterStreamJsonPrefix.accepts_value?(latest_tgt[:arguments], latest_tgt[:cursor])
  end

  def new_index_buckets(norm_id, arguments)
    return [%i[unidx_empty], :unidx_open] unless norm_id

    [patch.non_blank_string?(arguments) ? %i[unidx_prov_empty] : %i[unidx_prov_empty unidx_prov_complete], :unidx_prov_open]
  end

  def unique_static_or_open(idx, static_bkeys, open_bkey, norm_name, arguments)
    s_count = static_bkeys.sum { compatible_pool_size(idx, it, norm_name) }
    return nil if s_count > 1

    open = unique_valid_compatible_open(idx, open_bkey, norm_name, arguments)
    return unique_compatible_in_buckets(idx, static_bkeys, norm_name)&.[](:slot) if open == :none && s_count == 1

    open[:slot] if s_count.zero? && !open.is_a?(Symbol)
  end

  def pick_from_static_buckets(idx, static_pair, norm_name, latest_tgt)
    all_bkeys, prov_bkeys = static_pair
    return latest_tgt[:slot] if latest_tgt && all_bkeys.any? { idx.bucket(it).key?(latest_tgt) }

    total = all_bkeys.sum { compatible_pool_size(idx, it, norm_name) }
    return nil if total.zero?
    return unique_compatible_in_buckets(idx, all_bkeys, norm_name)&.[](:slot) if total == 1

    unique_compatible_in_buckets(idx, prov_bkeys, norm_name)&.[](:slot)
  end

  def prefer_exact_empty?(idx, empty_bkey, norm_name, arguments)
    !norm_name.nil? && !idx.named_pool(empty_bkey, norm_name).empty? && patch.complete_json_object?(arguments)
  end

  def latest_target(idx, latest, latest_ref, norm_name)
    return nil if latest.nil?

    target = idx.target_for_ref(latest_ref)
    target if target && target[:slot].equal?(latest) && patch.compatible_tool_name?(target[:name], norm_name)
  end

  def compatible_pool_size(idx, bkey, name) = name.nil? ? idx.bucket(bkey).size : (idx.named_pool(bkey, name).size + idx.unnamed_pool(bkey).size)

  def unique_compatible_in_bucket(idx, bkey, name)
    return ((pool = idx.bucket(bkey)).size == 1 ? pool.each_key.first : nil) if name.nil?

    named = idx.named_pool(bkey, name)
    unnamed = idx.unnamed_pool(bkey)
    return nil unless (named.size + unnamed.size) == 1

    (named.empty? ? unnamed : named).each_key.first
  end

  def unique_compatible_in_buckets(idx, bkeys, name)
    found = nil
    bkeys.each do |bkey|
      size = compatible_pool_size(idx, bkey, name)
      next if size.zero?
      return nil if size > 1 || found

      found = unique_compatible_in_bucket(idx, bkey, name)
    end
    found
  end

  def unique_valid_compatible_open(idx, bkey, name, incoming_args)
    return idx.unique_valid_in_indexed_pool(bkey, :all, idx.bucket(bkey), incoming_args) if name.nil?

    named = idx.unique_valid_in_indexed_pool(bkey, [:named, name], idx.named_pool(bkey, name), incoming_args)
    return :many if named == :many

    unnamed = idx.unique_valid_in_indexed_pool(bkey, :unnamed, idx.unnamed_pool(bkey), incoming_args)
    return :many if unnamed == :many || (named != :none && unnamed != :none)

    named == :none ? unnamed : named
  end

  def unique_valid_named_value_open(idx, bkey, name, incoming_args)
    pool = idx.named_pool(bkey, name)
    return :none if pool.empty?

    ctx = idx.open_lookup_ctx(incoming_args)
    groups = idx.phase_index_for(bkey, [:named, name], pool)
    found = nil
    VALUE_GROUPS.each do |group|
      next unless (entry = groups[group])

      found = idx.scan_indexed_group(group, entry, ctx, found)
      return :many if found == :many
    end
    found || :none
  end
end

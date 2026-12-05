# frozen_string_literal: true

require_relative 'close_prefix_trie'

# Open partial-JSON continuation matching helpers for TargetIndex.
module Llm::OpenRouterStreamToolMatcher::OpenCandidateLookup
  EMPTY_BUCKET_FOR_OPEN = { all_open: :all_empty, prov_open: :prov_empty }.freeze
  CLOSE_SCAN_MODES = {
    str_key: [:str, true, false], str_val_obj: [:str, true, false], str_val_arr: [:str, true, false],
    utf8_split: [:str, true, false], str_esc: [:str_esc, true, true],
    str_hex: [:str, true, false], str_low_bs: [:str, true, false]
  }.freeze

  def open_lookup_ctx(incoming_args)
    { lead: Llm::OpenRouterStreamJsonPrefix.leading_bytes(incoming_args), closes: {}, incoming: incoming_args, str_mask: nil }
  end

  def unique_valid_in_indexed_pool(bkey, scope, pool, incoming_args)
    return :none if pool.empty?
    return target_valid_open_continuation?(pool.each_key.first, incoming_args) ? pool.each_key.first : :none if pool.size == 1

    ctx = open_lookup_ctx(incoming_args)
    found = nil
    phase_index_for(bkey, scope, pool).each do |group, entry|
      found = scan_indexed_group(group, entry, ctx, found)
      return :many if found == :many
    end
    found || :none
  end

  def target_valid_open_continuation?(target, incoming_args, ctx = open_lookup_ctx(incoming_args))
    group_accepts_incoming?(Llm::OpenRouterStreamJsonPrefix.phase_group(target[:arguments], target[:cursor]), ctx) &&
      Llm::OpenRouterStreamJsonPrefix.valid_continuation?(target[:arguments], incoming_args, target[:cursor])
  end

  def phase_index_for(bkey, scope, pool)
    @open_phase_cache[[bkey, scope]] ||= pool.each_key.with_object({}) do |target, map|
      group = Llm::OpenRouterStreamJsonPrefix.phase_group(target[:arguments], target[:cursor])
      (map[group] ||= { targets: {}.compare_by_identity, by_prefix: nil })[:targets][target] = true
    end
  end

  def scan_indexed_group(group, entry, ctx, found)
    return found if entry[:targets].empty? || !group_accepts_incoming?(group, ctx)
    return scan_valid_open_targets(entry[:targets], ctx[:incoming], found) if entry[:targets].size <= 1

    closes = cached_required_closes(group, ctx[:incoming], ctx[:closes])
    return found if closes == :invalid
    return scan_valid_open_targets(entry[:targets], ctx[:incoming], found) if closes.empty?

    scan_trie_targets(close_trie_for(entry), closes, ctx[:incoming], found)
  end

  private

  def unique_open_candidate(claimant)
    return :none unless claimant[:index].nil? && claimant[:has_args] && (bkey = open_bucket_key(claimant))

    name = claimant[:name]
    return unique_value_open_candidate(bkey, name) if claimant[:complete] && name && named_pool(EMPTY_BUCKET_FOR_OPEN[bkey], name).any?

    unique_valid_open_candidate(bkey, name, claimant[:arguments])
  end

  def open_bucket_key(claimant) = claimant[:kind] == :named_blank_id ? :all_open : (:prov_open if claimant[:kind] == :event_provisional)

  def unique_value_open_candidate(bkey, name)
    found = nil
    named_pool(bkey, name).each_key do |target|
      next unless Llm::OpenRouterStreamJsonPrefix.accepts_value?(target[:arguments], target[:cursor])
      return :many if found

      found = target
    end
    found || :none
  end

  def unique_valid_open_candidate(bkey, name, incoming_args)
    return unique_valid_in_indexed_pool(bkey, :all, bucket(bkey), incoming_args) unless name

    exact = unique_valid_in_indexed_pool(bkey, [:named, name], named_pool(bkey, name), incoming_args)
    exact == :none ? unique_valid_in_indexed_pool(bkey, :unnamed, unnamed_pool(bkey), incoming_args) : exact
  end

  def group_accepts_incoming?(group, ctx)
    prefix = Llm::OpenRouterStreamJsonPrefix
    str_ok = prefix.normal_str_group?(group) ? (ctx[:str_mask] ||= prefix.str_continuation_mask(ctx[:incoming])) : true
    prefix.phase_group_accepts?(group, *ctx[:lead], str_ok: str_ok)
  end

  def cached_required_closes(group, incoming_args, closes_cache)
    key, in_str, escaped = CLOSE_SCAN_MODES.fetch(group, [:out, false, false])
    closes_cache[key] ||= Llm::OpenRouterStreamJsonPrefix.required_closes(incoming_args, in_string: in_str, escaped: escaped)
  end

  def close_trie_for(entry)
    entry[:by_prefix] ||= entry[:targets].each_key.with_object(Llm::OpenRouterStreamToolMatcher::ClosePrefixTrie.new) do |target, trie|
      trie.insert(Llm::OpenRouterStreamJsonPrefix.closing_signature(target[:arguments], target[:cursor]), target)
    end
  end

  def remove_from_open_index!(bkey, target)
    return if @open_phase_cache.empty?

    [:all, target[:name] ? [:named, target[:name]] : :unnamed].each { |scope| remove_from_scope_index!(bkey, scope, target) }
  end

  def remove_from_scope_index!(bkey, scope, target)
    groups = @open_phase_cache[[bkey, scope]]
    return unless groups && (entry = groups[Llm::OpenRouterStreamJsonPrefix.phase_group(target[:arguments], target[:cursor])])

    entry[:targets].delete(target)
    entry[:by_prefix]&.delete(Llm::OpenRouterStreamJsonPrefix.closing_signature(target[:arguments], target[:cursor]), target)
  end

  def scan_valid_open_targets(targets, incoming_args, found)
    targets.each_key do |target|
      next unless Llm::OpenRouterStreamJsonPrefix.valid_continuation?(target[:arguments], incoming_args, target[:cursor])
      return :many if found

      found = target
    end
    found
  end

  def scan_trie_targets(trie, closes, incoming_args, found)
    trie.each_matching(closes) do |target|
      next unless Llm::OpenRouterStreamJsonPrefix.valid_continuation?(target[:arguments], incoming_args, target[:cursor])
      return :many if found

      found = target
    end
    found
  end
end

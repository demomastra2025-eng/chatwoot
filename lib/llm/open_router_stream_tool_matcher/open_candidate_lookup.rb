# frozen_string_literal: true

# Open partial-JSON continuation matching helpers for TargetIndex.
module Llm::OpenRouterStreamToolMatcher::OpenCandidateLookup
  EMPTY_BUCKET_FOR_OPEN = { all_open: :all_empty, prov_open: :prov_empty }.freeze
  MAX_CLOSE_PREFIX = 16
  UNINDEXED_CLOSE_GROUPS = %i[str_esc utf8_split].freeze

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
    return exact unless exact == :none

    unique_valid_in_indexed_pool(bkey, :unnamed, unnamed_pool(bkey), incoming_args)
  end

  def unique_valid_in_indexed_pool(bkey, scope, pool, incoming_args)
    return :none if pool.empty?
    return unique_valid_open_in_pool(pool, incoming_args) if pool.size == 1

    ctx = { lead: Llm::OpenRouterStreamJsonPrefix.leading_bytes(incoming_args), closes: {}, incoming: incoming_args }
    found = nil
    phase_index_for(bkey, scope, pool).each do |group, entry|
      found = scan_indexed_group(group, entry, ctx, found)
      return :many if found == :many
    end
    found || :none
  end

  def scan_indexed_group(group, entry, ctx, found)
    return found if entry[:targets].empty? || !Llm::OpenRouterStreamJsonPrefix.phase_group_accepts?(group, *ctx[:lead])

    targets = narrowed_group_targets(group, entry, ctx[:incoming], ctx[:closes])
    targets.present? ? scan_valid_open_targets(targets, ctx[:incoming], found) : found
  end

  def narrowed_group_targets(group, entry, incoming_args, closes_cache)
    return entry[:targets] if entry[:targets].size <= 1 || UNINDEXED_CLOSE_GROUPS.include?(group)

    closes = cached_required_closes(group == :str, incoming_args, closes_cache)
    return nil if closes == :invalid
    return entry[:targets] if closes.empty?

    prefix = closes.bytesize > MAX_CLOSE_PREFIX ? closes.byteslice(0, MAX_CLOSE_PREFIX) : closes
    close_prefix_index_for(entry)[prefix]
  end

  def cached_required_closes(in_str, incoming_args, closes_cache)
    key = in_str ? :str : :out
    closes_cache.fetch(key) { closes_cache[key] = Llm::OpenRouterStreamJsonPrefix.required_closes(incoming_args, in_string: in_str) }
  end

  def phase_index_for(bkey, scope, pool)
    @open_phase_cache[[bkey, scope]] ||= pool.each_key.with_object({}) do |target, map|
      group = Llm::OpenRouterStreamJsonPrefix.phase_group(target[:arguments], target[:cursor])
      (map[group] ||= { targets: {}.compare_by_identity, by_prefix: nil })[:targets][target] = true
    end
  end

  def close_prefix_index_for(entry)
    entry[:by_prefix] ||= entry[:targets].each_key.with_object({}) do |target, map|
      sig = Llm::OpenRouterStreamJsonPrefix.closing_signature(target[:arguments], target[:cursor])
      1.upto([sig.bytesize, MAX_CLOSE_PREFIX].min) { |len| (map[sig.byteslice(0, len)] ||= {}.compare_by_identity)[target] = true }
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
    delete_close_prefixes!(entry[:by_prefix], target) if entry[:by_prefix]
  end

  def delete_close_prefixes!(by_prefix, target)
    sig = Llm::OpenRouterStreamJsonPrefix.closing_signature(target[:arguments], target[:cursor])
    1.upto([sig.bytesize, MAX_CLOSE_PREFIX].min) { |len| by_prefix[sig.byteslice(0, len)]&.delete(target) }
  end

  def unique_valid_open_in_pool(pool, incoming_args) = pool.empty? ? :none : (scan_valid_open_targets(pool, incoming_args, nil) || :none)

  def scan_valid_open_targets(targets, incoming_args, found)
    targets.each_key do |target|
      next unless Llm::OpenRouterStreamJsonPrefix.valid_continuation?(target[:arguments], incoming_args, target[:cursor])
      return :many if found

      found = target
    end
    found
  end
end

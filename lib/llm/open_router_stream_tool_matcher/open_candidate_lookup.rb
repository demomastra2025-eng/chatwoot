# frozen_string_literal: true

# Open partial-JSON continuation matching helpers for TargetIndex.
module Llm::OpenRouterStreamToolMatcher::OpenCandidateLookup
  EMPTY_BUCKET_FOR_OPEN = { all_open: :all_empty, prov_open: :prov_empty }.freeze

  private

  def unique_open_candidate(claimant)
    return :none unless claimant[:index].nil? && claimant[:has_args] && (bkey = open_bucket_key(claimant))

    name = claimant[:name]
    return unique_value_open_candidate(bkey, name) if claimant[:complete] && name && named_pool(EMPTY_BUCKET_FOR_OPEN[bkey], name).any?

    unique_valid_open_candidate(bkey, name, claimant[:arguments])
  end

  def open_bucket_key(claimant)
    case claimant[:kind]
    when :named_blank_id then :all_open
    when :event_provisional then :prov_open
    end
  end

  def unique_value_open_candidate(bkey, name)
    found = nil
    named_pool(bkey, name).each do |target|
      next unless Llm::OpenRouterStreamJsonPrefix.accepts_value?(target[:arguments])
      return :many if found

      found = target
    end
    found || :none
  end

  def unique_valid_open_candidate(bkey, name, incoming_args)
    return unique_valid_in_indexed_pool(bkey, :all, bucket(bkey), incoming_args) unless name

    exact = unique_valid_open_in_pool(named_pool(bkey, name), incoming_args)
    return exact unless exact == :none

    unique_valid_in_indexed_pool(bkey, :unnamed, unnamed_pool(bkey), incoming_args)
  end

  def unique_valid_in_indexed_pool(bkey, scope, pool, incoming_args)
    return :none if pool.empty?
    return unique_valid_open_in_pool(pool, incoming_args) if pool.size == 1

    first_byte, non_ws_byte = Llm::OpenRouterStreamJsonPrefix.leading_bytes(incoming_args)
    found = nil
    phase_index_for(bkey, scope, pool).each do |group, targets|
      next unless Llm::OpenRouterStreamJsonPrefix.phase_group_accepts?(group, first_byte, non_ws_byte)

      found = scan_valid_open_targets(targets, incoming_args, found)
      return :many if found == :many
    end
    found || :none
  end

  def phase_index_for(bkey, scope, pool)
    key = [bkey, scope]
    @open_phase_cache[key] ||= pool.each_with_object(Hash.new { |h, k| h[k] = [] }) do |target, map|
      map[Llm::OpenRouterStreamJsonPrefix.phase_group(target[:arguments])] << target
    end
  end

  def unique_valid_open_in_pool(pool, incoming_args)
    return :none if pool.empty?

    scan_valid_open_targets(pool, incoming_args, nil) || :none
  end

  def scan_valid_open_targets(targets, incoming_args, found)
    targets.each do |target|
      next unless Llm::OpenRouterStreamJsonPrefix.valid_continuation?(target[:arguments], incoming_args)
      return :many if found

      found = target
    end
    found
  end
end

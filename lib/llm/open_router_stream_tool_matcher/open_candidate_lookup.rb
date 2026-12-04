# frozen_string_literal: true

# Open partial-JSON continuation matching helpers for TargetIndex.
module Llm::OpenRouterStreamToolMatcher::OpenCandidateLookup
  private

  def unique_open_candidate(claimant)
    return :none unless claimant[:index].nil? && claimant[:has_args] && (bkey = open_bucket_key(claimant))
    return unique_complete_open_candidate(bkey, claimant) if claimant[:complete]

    pools = claimant[:name] ? [@named_buckets[bkey][claimant[:name]], @unnamed_buckets[bkey]] : [@buckets[bkey]]
    unique_valid_open_in_pools(pools, claimant[:arguments])
  end

  def open_bucket_key(claimant)
    case claimant[:kind]
    when :named_blank_id then claimant[:complete] ? :all_open_val : :all_open
    when :event_provisional then claimant[:complete] ? :prov_open_val : :prov_open
    end
  end

  def unique_complete_open_candidate(bkey, claimant)
    name = claimant[:name]
    return simple_candidate(@buckets[bkey]) unless name

    empty_bkey = bkey == :all_open_val ? :all_empty : :prov_empty
    return :none if @named_buckets[bkey][name].empty? && @named_buckets[empty_bkey][name].any?

    unique_compatible_pool(bkey, name)
  end

  def unique_valid_open_in_pools(pools, incoming_args)
    found = nil
    pools.each do |pool|
      pool.each do |target|
        next unless Llm::OpenRouterStreamJsonPrefix.valid_continuation?(target[:arguments], incoming_args)
        return :many if found

        found = target
      end
    end
    found || :none
  end

  def unique_compatible_pool(bkey, name)
    named = @named_buckets[bkey][name]
    unnamed = @unnamed_buckets[bkey]
    total = named.size + unnamed.size
    return :none if total.zero?

    total > 1 ? :many : (named.first || unnamed.first)
  end
end

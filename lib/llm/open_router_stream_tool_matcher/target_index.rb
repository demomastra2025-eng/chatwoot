# frozen_string_literal: true

require_relative 'open_candidate_lookup'

# O(1)-indexed pool of still-available target slots for a single SSE matching pass.
class Llm::OpenRouterStreamToolMatcher::TargetIndex
  include Llm::OpenRouterStreamToolMatcher::OpenCandidateLookup

  BUCKET_KEYS = %i[donors complete_donors prov prov_inc unidx_prov unidx_prov_inc].freeze
  DONOR_BUCKET_KEYS = %i[donors complete_donors].freeze
  OPEN_BUCKET_KEYS = %i[all_open prov_open].freeze
  OPEN_KEY_MAP = { all: %i[all_open all_empty], prov: %i[prov_open prov_empty] }.freeze
  EMPTY_POOL = {}.compare_by_identity.freeze

  def initialize(targets)
    @buckets = {}
    @named_buckets = {}
    @unnamed_buckets = {}
    @bucket_events = {}
    @named_events = {}
    @unnamed_events = {}
    @event_cache = {}.compare_by_identity
    @open_phase_cache = {}
    targets.each { |target| add!(target) }
  end

  def bucket(key) = @buckets[key] || EMPTY_POOL
  def named_pool(bkey, name) = @named_buckets.dig(bkey, name) || EMPTY_POOL
  def unnamed_pool(bkey) = @unnamed_buckets[bkey] || EMPTY_POOL
  def bucket_has_any_event?(bkey, events) = (map = @bucket_events[bkey]) && events.any? { |ev| map[ev]&.any? }
  def remove!(target) = target_bucket_keys(target).each { |bkey| remove_from_bucket!(bkey, target) }

  def unique_candidate(claimant)
    open = unique_open_candidate(claimant)
    return (open.is_a?(Symbol) ? nil : open) unless open == :none

    candidate = fallback_unique_candidate(claimant)
    candidate unless candidate && unverified_open_fallback?(claimant, candidate)
  end

  def unnamed_bucket_key(claimant)
    return :complete_donors if claimant[:kind] == :passive
    return :donors if %i[reconcile recipient].include?(claimant[:kind])
    return claimant[:non_blank] ? :prov_inc : :prov if claimant[:index].nil?

    claimant[:non_blank] ? :unidx_prov_inc : :unidx_prov
  end

  private

  def new_pool = {}.compare_by_identity
  def add!(target) = target_bucket_keys(target).each { |bkey| add_to_bucket!(bkey, target) }

  def target_bucket_keys(target)
    keys = [:all]
    unless target[:complete]
      keys << :all_inc
      add_open_or_empty_key(keys, target, :all)
      keys << :unidx_inc unless target[:indexed]
    end
    add_provisional_keys(keys, target) if target[:provisional]
    keys
  end

  def add_provisional_keys(keys, target)
    keys << :prov
    unless target[:complete]
      keys << :prov_inc
      add_open_or_empty_key(keys, target, :prov)
    end
    return if target[:indexed]

    keys << :unidx_prov
    keys << :unidx_prov_inc unless target[:complete]
    return unless target[:non_blank]

    keys << :donors
    keys << :complete_donors if target[:complete]
  end

  def add_open_or_empty_key(keys, target, scope)
    open_key, empty_key = OPEN_KEY_MAP[scope]
    keys << (target[:open] ? open_key : empty_key)
  end

  def add_to_bucket!(bkey, target)
    pool = mutable_pool_for_target(bkey, target)
    (@buckets[bkey] ||= new_pool)[target] = true
    pool[target] = true
    invalidate_event_cache!(bkey, pool)
    @open_phase_cache.clear if OPEN_BUCKET_KEYS.include?(bkey) && !@open_phase_cache.empty?
    index_target_events!(bkey, target) if target[:events] && DONOR_BUCKET_KEYS.include?(bkey)
  end

  def remove_from_bucket!(bkey, target)
    pool = existing_pool_for_target(bkey, target)
    @buckets[bkey]&.delete(target)
    pool&.delete(target)
    invalidate_event_cache!(bkey, pool)
    remove_from_open_index!(bkey, target) if OPEN_BUCKET_KEYS.include?(bkey)
    unindex_target_events!(bkey, target) if target[:events] && DONOR_BUCKET_KEYS.include?(bkey)
  end

  def invalidate_event_cache!(bkey, pool)
    @event_cache.delete(@buckets[bkey]) if @buckets[bkey]
    @event_cache.delete(pool) if pool
  end

  def mutable_pool_for_target(bkey, target)
    name = target[:name]
    name ? ((@named_buckets[bkey] ||= {})[name] ||= new_pool) : (@unnamed_buckets[bkey] ||= new_pool)
  end

  def existing_pool_for_target(bkey, target) = target[:name] ? @named_buckets.dig(bkey, target[:name]) : @unnamed_buckets[bkey]

  def mutable_event_map(bkey, name)
    name ? ((@named_events[bkey] ||= {})[name] ||= {}) : (@unnamed_events[bkey] ||= {})
  end

  def index_target_events!(bkey, target)
    b_events = (@bucket_events[bkey] ||= {})
    name_map = mutable_event_map(bkey, target[:name])
    target[:events].each do |ev|
      (b_events[ev] ||= new_pool)[target] = true
      (name_map[ev] ||= new_pool)[target] = true
    end
  end

  def unindex_target_events!(bkey, target)
    name = target[:name]
    b_events = @bucket_events[bkey]
    name_map = name ? @named_events.dig(bkey, name) : @unnamed_events[bkey]
    target[:events].each do |ev|
      b_events&.[](ev)&.delete(target)
      name_map&.[](ev)&.delete(target)
    end
  end

  def named_blank_bucket_key(claimant)
    return :unidx_inc unless claimant[:index].nil?

    claimant[:non_blank] ? :all_empty : :all
  end

  def named_pool_bucket_key(claimant)
    return :prov_empty if claimant[:kind] == :event_provisional && claimant[:index].nil? && claimant[:non_blank]

    unnamed_bucket_key(claimant)
  end

  def fallback_unique_candidate(claimant)
    return unique_from_bucket(claimant) if claimant[:name].nil?
    return unique_named_blank(claimant) if claimant[:kind] == :named_blank_id

    unique_named_pool(named_pool_bucket_key(claimant), claimant[:name], claimant[:events])
  end

  def unverified_open_fallback?(claimant, target) = claimant[:index].nil? && claimant[:has_args] && target[:open]

  def unique_named_blank(claimant)
    pool = named_pool(named_blank_bucket_key(claimant), claimant[:name])
    pool.each_key.first if pool.size == 1
  end

  def unique_from_bucket(claimant)
    bkey = unnamed_bucket_key(claimant)
    res = compatible_candidate(bucket(bkey), claimant[:events], @bucket_events[bkey])
    res unless res.is_a?(Symbol) || res[:ref] == claimant[:cur_ref]
  end

  def unique_named_pool(bkey, name, events)
    exact = compatible_candidate(named_pool(bkey, name), events, @named_events.dig(bkey, name))
    return nil if exact == :many
    return exact unless exact == :none

    fallback = compatible_candidate(unnamed_pool(bkey), events, @unnamed_events[bkey])
    fallback.is_a?(Symbol) ? nil : fallback
  end

  def compatible_candidate(pool, events, by_event)
    return simple_candidate(pool) if events.blank?
    return single_event_candidate(pool, events.first, by_event) if by_event && events.size == 1

    multi_event_candidate(pool, events)
  end

  def simple_candidate(pool)
    return :none if pool.empty?

    pool.size == 1 ? pool.each_key.first : :many
  end

  def single_event_candidate(pool, event_seq, by_event)
    cached_event_candidate(pool, event_seq) { compute_single_event_candidate(pool, event_seq, by_event) }
  end

  def compute_single_event_candidate(pool, event_seq, by_event)
    excluded = by_event[event_seq]
    return simple_candidate(pool) if excluded.blank?

    remaining = pool.size - excluded.size
    return :none if remaining <= 0

    remaining > 1 ? :many : pool.each_key.find { !excluded.key?(it) }
  end

  def multi_event_candidate(pool, events) = cached_event_candidate(pool, events) { compute_multi_event_candidate(pool, events) }

  def compute_multi_event_candidate(pool, events)
    found = nil
    pool.each_key do |target|
      next if Llm::OpenRouterStreamToolMatcher.disjoint_events?(events, target[:events])
      return :many if found

      found = target
    end
    found || :none
  end

  def cached_event_candidate(pool, event_key)
    cache = (@event_cache[pool] ||= {})
    return cache[event_key] if cache.key?(event_key)

    cache[event_key] = yield
  end
end

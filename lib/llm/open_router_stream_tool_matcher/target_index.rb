# frozen_string_literal: true

# O(1)-indexed pool of still-available target slots for a single SSE matching pass.
class Llm::OpenRouterStreamToolMatcher::TargetIndex
  BUCKET_KEYS = %i[donors complete_donors prov prov_inc unidx_prov unidx_prov_inc].freeze
  ALL_BUCKET_KEYS = (BUCKET_KEYS + %i[all all_inc unidx_inc]).freeze
  DONOR_BUCKET_KEYS = %i[donors complete_donors].freeze

  def initialize(targets)
    @buckets = ALL_BUCKET_KEYS.index_with { Set.new }
    @named_buckets = ALL_BUCKET_KEYS.index_with { Hash.new { |h, k| h[k] = Set.new } }
    @unnamed_buckets = ALL_BUCKET_KEYS.index_with { Set.new }
    @bucket_events = DONOR_BUCKET_KEYS.index_with { {} }
    @named_events = DONOR_BUCKET_KEYS.index_with { {} }
    @unnamed_events = DONOR_BUCKET_KEYS.index_with { {} }
    targets.each { |target| add!(target) }
  end

  def bucket(key) = @buckets[key]
  def bucket_has_any_event?(bkey, events) = (map = @bucket_events[bkey]) && events.any? { |ev| map[ev]&.any? }

  def remove!(target)
    target_bucket_keys(target).each { |bkey| remove_from_bucket!(bkey, target) }
  end

  def unique_candidate(claimant)
    return unique_from_bucket(claimant) if claimant[:name].nil?
    return unique_named_blank(claimant) if claimant[:kind] == :named_blank_id

    unique_named_pool(unnamed_bucket_key(claimant), claimant[:name], claimant[:events])
  end

  def unnamed_bucket_key(claimant)
    return :complete_donors if claimant[:kind] == :passive
    return :donors if %i[reconcile recipient].include?(claimant[:kind])
    return claimant[:non_blank] ? :prov_inc : :prov if claimant[:index].nil?

    claimant[:non_blank] ? :unidx_prov_inc : :unidx_prov
  end

  private

  def add!(target)
    target_bucket_keys(target).each { |bkey| add_to_bucket!(bkey, target) }
  end

  def target_bucket_keys(target)
    keys = [:all]
    unless target[:complete]
      keys << :all_inc
      keys << :unidx_inc unless target[:indexed]
    end
    add_provisional_keys(keys, target) if target[:provisional]
    keys
  end

  def add_provisional_keys(keys, target)
    keys << :prov
    keys << :prov_inc unless target[:complete]
    return if target[:indexed]

    keys << :unidx_prov
    keys << :unidx_prov_inc unless target[:complete]
    return unless target[:non_blank]

    keys << :donors
    keys << :complete_donors if target[:complete]
  end

  def add_to_bucket!(bkey, target)
    @buckets[bkey] << target
    pool_for_target(bkey, target) << target
    index_target_events!(bkey, target) if target[:events] && DONOR_BUCKET_KEYS.include?(bkey)
  end

  def remove_from_bucket!(bkey, target)
    @buckets[bkey].delete(target)
    pool_for_target(bkey, target).delete(target)
    unindex_target_events!(bkey, target) if target[:events] && DONOR_BUCKET_KEYS.include?(bkey)
  end

  def pool_for_target(bkey, target)
    target[:name] ? @named_buckets[bkey][target[:name]] : @unnamed_buckets[bkey]
  end

  def index_target_events!(bkey, target)
    name = target[:name]
    name_map = name ? (@named_events[bkey][name] ||= {}) : @unnamed_events[bkey]
    target[:events].each do |ev|
      (@bucket_events[bkey][ev] ||= Set.new) << target
      (name_map[ev] ||= Set.new) << target
    end
  end

  def unindex_target_events!(bkey, target)
    name = target[:name]
    name_map = name ? @named_events[bkey][name] : @unnamed_events[bkey]
    target[:events].each do |ev|
      @bucket_events[bkey][ev]&.delete(target)
      name_map&.[](ev)&.delete(target)
    end
  end

  def named_blank_bucket_key(claimant)
    return :unidx_inc unless claimant[:index].nil?

    claimant[:non_blank] ? :all_inc : :all
  end

  def unique_named_blank(claimant)
    pool = @named_buckets[named_blank_bucket_key(claimant)][claimant[:name]]
    pool.first if pool.size == 1
  end

  def unique_from_bucket(claimant)
    bkey = unnamed_bucket_key(claimant)
    res = compatible_candidate(@buckets[bkey], claimant[:events], @bucket_events[bkey])
    res unless res.is_a?(Symbol) || res[:ref] == claimant[:cur_ref]
  end

  def unique_named_pool(bkey, name, events)
    exact = compatible_candidate(@named_buckets[bkey][name], events, @named_events.dig(bkey, name))
    return nil if exact == :many
    return exact unless exact == :none

    fallback = compatible_candidate(@unnamed_buckets[bkey], events, @unnamed_events[bkey])
    fallback.is_a?(Symbol) ? nil : fallback
  end

  def compatible_candidate(pool, events, by_event)
    return simple_candidate(pool) if events.blank?
    return single_event_candidate(pool, events.first, by_event) if by_event && events.size == 1

    multi_event_candidate(pool, events)
  end

  def simple_candidate(pool)
    return :none if pool.empty?

    pool.size == 1 ? pool.first : :many
  end

  def single_event_candidate(pool, event_seq, by_event)
    excluded = by_event[event_seq]
    return simple_candidate(pool) if excluded.blank?

    remaining = pool.size - excluded.size
    return :none if remaining <= 0
    return :many if remaining > 1

    pool.find { excluded.exclude?(it) }
  end

  def multi_event_candidate(pool, events)
    found = nil
    pool.each do |target|
      next if Llm::OpenRouterStreamToolMatcher.disjoint_events?(events, target[:events])
      return :many if found

      found = target
    end
    found || :none
  end
end

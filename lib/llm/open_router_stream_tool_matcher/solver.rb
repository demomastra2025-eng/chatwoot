# frozen_string_literal: true

# Worklist propagator that commits unique claims and defers contended or oversubscribed targets.
class Llm::OpenRouterStreamToolMatcher::Solver
  BUCKET_KEYS = Llm::OpenRouterStreamToolMatcher::TargetIndex::BUCKET_KEYS

  def initialize(index, claimants)
    @index = index
    @named = Hash.new { |h, k| h[k] = [] }
    @unnamed = Hash.new { |h, k| h[k] = [] }
    @unnamed_compat = {}
    @event_unnamed = []
    partition_claimants!(claimants)
    @dirty = Set.new(@named.keys)
    @matches = []
    @contended = Set.new
    @deferred_pos = Set.new
  end

  def solve
    loop do
      forced = collect_forced
      break if forced.empty?
      break unless apply_round!(forced)
    end
    { matches: @matches, contended: @contended, deferred_pos: @deferred_pos }
  end

  private

  def partition_claimants!(claimants)
    claimants.each do |claimant|
      if claimant[:name]
        @named[claimant[:name]] << claimant
      else
        bkey = @index.unnamed_bucket_key(claimant)
        @unnamed[bkey] << claimant
        @event_unnamed << claimant if claimant[:events] && @index.bucket_has_any_event?(bkey, claimant[:events])
      end
    end
  end

  def collect_forced
    forced = Hash.new { |h, k| h[k] = [] }.compare_by_identity
    collect_named_forced!(forced)
    collect_unnamed_forced!(forced)
    forced
  end

  def collect_named_forced!(forced)
    names = @dirty.to_a
    @dirty.clear
    names.each { |name| check_named_bucket!(name, forced) }
  end

  def check_named_bucket!(name, forced)
    @named[name].each do |claimant|
      next if claimant[:done]
      next unless (target = @index.unique_candidate(claimant))

      add_forced!(forced, target, claimant)
    end
  end

  def collect_unnamed_forced!(forced)
    @unnamed.each_key do |bkey|
      pool = @index.bucket(bkey)
      next unless pool.size == 1

      only = pool.each_key.first
      next unless add_unnamed_forced!(bkey, only, forced)

      check_named_bucket!(only[:name], forced) if only[:name] && @named.key?(only[:name])
    end
    collect_event_unnamed_forced!(forced)
  end

  def collect_event_unnamed_forced!(forced)
    @event_unnamed.each do |claimant|
      next if claimant[:done]
      next unless (target = @index.unique_candidate(claimant))

      add_forced!(forced, target, claimant)
      check_named_bucket!(target[:name], forced) if target[:name] && @named.key?(target[:name])
    end
  end

  def add_unnamed_forced!(bkey, only, forced)
    added = false
    unnamed_candidates_for_target(bkey, only).each do |claimant|
      next if claimant[:done] || claimant[:cur_ref] == only[:ref]
      next if Llm::OpenRouterStreamToolMatcher.disjoint_events?(claimant[:events], only[:events])
      next unless compatible_unnamed_target?(claimant, only)

      add_forced!(forced, only, claimant)
      added = true
    end
    added
  end

  def compatible_unnamed_target?(claimant, target)
    return true unless target[:open] && claimant[:has_args]

    Llm::OpenRouterStreamJsonPrefix.valid_continuation?(target[:arguments], claimant[:arguments], target[:cursor])
  end

  def add_forced!(forced, target, claimant)
    list = forced[target]
    list << claimant unless list.any? { it.equal?(claimant) }
  end

  def apply_round!(forced)
    counts = round_counts(forced)
    progressed = false
    forced.each { |target, list| progressed = true if resolve_target!(target, list, counts) }
    progressed
  end

  def round_counts(forced)
    singles = Hash.new(0)
    forced.each do |target, list|
      next unless list.size == 1 && list.first[:active]

      BUCKET_KEYS.each { |bkey| singles[bkey] += 1 if @index.bucket(bkey).key?(target) }
    end
    { singles: singles, pool_sizes: BUCKET_KEYS.index_with { |bkey| @index.bucket(bkey).size },
      live_unnamed: @unnamed.transform_values { |list| list.count { !it[:done] } } }
  end

  def resolve_target!(target, list, counts)
    if list.size > 1 || (list.first[:active] && oversubscribed?(target, list.first, counts))
      mark_contended!(target, list)
      return true
    end
    return false unless list.first[:active]

    commit_match!(list.first, target)
    true
  end

  def oversubscribed?(target, claimant, counts)
    @unnamed.each_key.any? { |bkey| bucket_oversubscribed?(bkey, target, claimant, counts) }
  end

  def bucket_oversubscribed?(bkey, target, claimant, counts)
    return false unless @index.bucket(bkey).key?(target)

    u_live = counts[:live_unnamed][bkey]
    u_live -= 1 if claimant[:name].nil? && @index.unnamed_bucket_key(claimant) == bkey
    u_live.positive? && u_live > (counts[:pool_sizes][bkey] - counts[:singles][bkey]) &&
      any_unnamed_compatible?(bkey, target, claimant)
  end

  def any_unnamed_compatible?(bkey, target, claimant)
    return true if target[:events].nil? && !target[:open]

    unnamed_candidates_for_target(bkey, target).any? { |u| unnamed_claimant_matches?(u, target, claimant) }
  end

  def unnamed_candidates_for_target(bkey, target)
    return @unnamed[bkey] unless target[:open]

    index = (@unnamed_compat[bkey] ||= build_unnamed_compat(@unnamed[bkey]))
    no_args = trim_done_prefix!(index[:no_args])
    by_group = trim_done_prefix!(index[:by_group][Llm::OpenRouterStreamJsonPrefix.phase_group(target[:arguments], target[:cursor])])
    return no_args if by_group.blank?

    no_args.empty? ? by_group : no_args + by_group
  end

  def trim_done_prefix!(list) = list&.tap { it.shift while it.first&.[](:done) }

  def build_unnamed_compat(list)
    idx = { no_args: [], by_group: {} }
    list.each { |c| c[:has_args] ? index_unnamed_claimant_groups!(idx[:by_group], c) : (idx[:no_args] << c) }
    idx
  end

  def index_unnamed_claimant_groups!(by_group, claimant)
    lead = Llm::OpenRouterStreamJsonPrefix.leading_bytes(claimant[:arguments])
    str_ok = Llm::OpenRouterStreamJsonPrefix.str_continuation_possible?(claimant[:arguments])
    Llm::OpenRouterStreamJsonPrefix.phase_groups.each do |group|
      next unless Llm::OpenRouterStreamJsonPrefix.phase_group_accepts?(group, *lead, str_ok: str_ok)

      (by_group[group] ||= []) << claimant
    end
  end

  def unnamed_claimant_matches?(other, target, claimant)
    !other[:done] && !other.equal?(claimant) && other[:cur_ref] != target[:ref] &&
      !Llm::OpenRouterStreamToolMatcher.disjoint_events?(other[:events], target[:events]) &&
      compatible_unnamed_target?(other, target)
  end

  def mark_contended!(target, list)
    @index.remove!(target)
    @contended << target[:ref]
    list.each { |claimant| defer_claimant!(claimant) }
    enqueue_affected!(target)
  end

  def defer_claimant!(claimant)
    return unless claimant[:active]

    claimant[:done] = true
    @deferred_pos << claimant[:pos] if claimant[:pos] && claimant[:kind] != :reconcile
  end

  def commit_match!(claimant, target)
    @index.remove!(target)
    claimant[:done] = true
    @matches << [claimant, target]
    enqueue_affected!(target)
  end

  def enqueue_affected!(target)
    target[:name] ? (@dirty << target[:name] if @named.key?(target[:name])) : @dirty.merge(@named.keys)
  end
end

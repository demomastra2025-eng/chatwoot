# frozen_string_literal: true

# O(1)-indexed pool of still-available target slots for a single SSE matching pass.
class Llm::OpenRouterStreamToolMatcher::TargetIndex
  BUCKET_KEYS = %i[donors complete_donors prov prov_inc unidx_prov unidx_prov_inc].freeze

  def initialize(targets)
    @by_name = Hash.new { |h, k| h[k] = Set.new }
    @unnamed = Set.new
    @donors_by_name = Hash.new { |h, k| h[k] = Set.new }
    @unnamed_donors = Set.new
    @complete_donors_by_name = Hash.new { |h, k| h[k] = Set.new }
    @unnamed_complete_donors = Set.new
    @buckets = BUCKET_KEYS.index_with { Set.new }
    targets.each { |target| add!(target) }
  end

  def bucket(key) = @buckets[key]

  def remove!(target)
    remove_from_name_sets!(target, @by_name, @unnamed)
    remove_donor!(target) if donor?(target)
    @buckets.each_value { |set| set.delete(target) }
  end

  def unique_candidate(claimant)
    return unique_from_bucket(claimant) if claimant[:name].nil?

    case claimant[:kind]
    when :reconcile, :recipient then unique_named_pool(claimant[:name], @donors_by_name, @unnamed_donors)
    when :passive then unique_named_pool(claimant[:name], @complete_donors_by_name, @unnamed_complete_donors)
    when :named_blank_id then unique_filtered(@by_name[claimant[:name]]) { named_blank_match?(it, claimant) }
    else unique_provisional_named(claimant)
    end
  end

  def unnamed_bucket_key(claimant)
    return :complete_donors if claimant[:kind] == :passive
    return :donors if %i[reconcile recipient].include?(claimant[:kind])
    return claimant[:non_blank] ? :prov_inc : :prov if claimant[:index].nil?

    claimant[:non_blank] ? :unidx_prov_inc : :unidx_prov
  end

  private

  def add!(target)
    add_to_name_sets!(target, @by_name, @unnamed)
    add_donor!(target) if donor?(target)
    add_provisional_buckets!(target) if target[:provisional]
  end

  def add_donor!(target)
    @buckets[:donors] << target
    add_to_name_sets!(target, @donors_by_name, @unnamed_donors)
    return unless target[:complete]

    @buckets[:complete_donors] << target
    add_to_name_sets!(target, @complete_donors_by_name, @unnamed_complete_donors)
  end

  def remove_donor!(target)
    remove_from_name_sets!(target, @donors_by_name, @unnamed_donors)
    remove_from_name_sets!(target, @complete_donors_by_name, @unnamed_complete_donors) if target[:complete]
  end

  def add_to_name_sets!(target, by_name, unnamed) = (target[:name] ? by_name[target[:name]] : unnamed) << target
  def remove_from_name_sets!(target, by_name, unnamed) = (target[:name] ? by_name[target[:name]] : unnamed).delete(target)

  def add_provisional_buckets!(target)
    @buckets[:prov] << target
    @buckets[:prov_inc] << target unless target[:complete]
    return if target[:indexed]

    @buckets[:unidx_prov] << target
    @buckets[:unidx_prov_inc] << target unless target[:complete]
  end

  def donor?(target) = target[:provisional] && !target[:indexed] && target[:non_blank]

  def unique_from_bucket(claimant)
    pool = @buckets[unnamed_bucket_key(claimant)]
    return nil unless pool.size == 1

    only = pool.first
    only unless only[:ref] == claimant[:cur_ref]
  end

  def unique_named_pool(name, by_name, unnamed)
    exact = by_name[name]
    return exact.first if exact.size == 1
    return nil if exact.size > 1

    unnamed.first if unnamed.size == 1
  end

  def unique_provisional_named(claimant)
    found = nil
    @by_name[claimant[:name]].each do |target|
      next unless provisional_match?(target, claimant)
      return nil if found

      found = target
    end
    found || unique_filtered(@unnamed) { provisional_match?(it, claimant) }
  end

  def unique_filtered(pool, &)
    found = nil
    pool.each do |target|
      next unless yield(target)
      return nil if found

      found = target
    end
    found
  end

  def named_blank_match?(target, claimant)
    return !target[:indexed] && !target[:complete] unless claimant[:index].nil?

    !(target[:complete] && claimant[:non_blank])
  end

  def provisional_match?(target, claimant)
    return false unless target[:provisional]
    return !target[:indexed] && (!target[:complete] || !claimant[:non_blank]) unless claimant[:index].nil?

    !(target[:complete] && claimant[:non_blank])
  end
end

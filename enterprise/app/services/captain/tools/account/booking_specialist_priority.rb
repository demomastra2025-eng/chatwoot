# frozen_string_literal: true

module Captain::Tools::Account::BookingSpecialistPriority
  # Compact specialist preview cap in the specialists block after checking slots across all matching specialists.
  SPECIALIST_PREVIEW_LIMIT = 6
  # Bound extra priority lookups beyond the base specialist page so batch availability queries stay fast without
  # evicting any candidate from the regular page before slot checking.
  MAX_EXTRA_PRIORITY_SPECIALISTS = 10

  private

  def specialist_lookup_summary(specialists)
    return [[], nil] unless specialists

    [Array(specialists['resources']).pluck('id'), specialists['total_count'].to_i]
  end

  def build_specialists_section(specialists, ids, results)
    # A catalog miss does not make a named specialist's availability disappear. Keep it separate from any unmatched service.
    matched_service = results.any? { |result| result['status'] == Captain::Tools::Account::SearchSchedulingServicesService::FOUND }
    available_ids = results.flat_map { |result| Array(result['days']).pluck('resource_id') }.uniq
    specialists_block(specialists, ids, with_slots: !matched_service, available_ids: available_ids)
  end

  def specialists_block(specialists, ids, with_slots:, available_ids: [])
    return unless specialists

    total_matching = specialists['total_count'].to_i
    block = specialists.slice('total_count', 'has_more', 'search_status', 'resources', 'instruction')
                       .merge('total_matching_specialists' => total_matching, 'checked_specialists' => ids.size)
    if with_slots && ids.any?
      fields = slot_fields(nil, ids, total_matching: total_matching)
      return fields if failure_response?(fields)

      available_ids = Array(fields['days']).pluck('resource_id').uniq
      block = block.merge(fields)
    end
    compact_specialist_resources(block, available_ids: available_ids)
  end

  def compact_specialist_resources(block, available_ids:)
    resources = Array(block['resources'])
    return block if resources.size <= SPECIALIST_PREVIEW_LIMIT && available_ids.empty? && @priority_ids.blank?

    preview = rank_specialist_resources(resources, available_ids: available_ids).first(SPECIALIST_PREVIEW_LIMIT)
    block.merge('resources' => preview, 'has_more' => block['has_more'] || resources.size > preview.size)
  end

  def rank_specialist_resources(resources, available_ids:)
    available_rank = available_ids.each_with_index.to_h
    priority_rank = Array(@priority_ids).each_with_index.to_h
    resources.each_with_index.sort_by do |resource, index|
      id = resource['id'].to_i
      [available_rank.key?(id) ? 0 : 1, priority_rank.fetch(id, priority_rank.size), available_rank.fetch(id, available_rank.size), index]
    end.map(&:first)
  end

  def append_specialist_counts!(fields, checked_count, total_matching)
    resolved_total = (total_matching || checked_count).to_i
    checked = checked_count.to_i
    fields['total_matching_specialists'] = resolved_total if resolved_total.positive?
    fields['checked_specialists'] = checked if checked.positive?
    fields['specialists_not_checked'] = resolved_total - checked if checked.positive? && resolved_total > checked
  end

  def resolve_priority_resource_ids(specialists)
    ids = Array(@priority_resource_ids_input).filter_map { |value| positive_integer_id(value) }
    resources = Array(specialists&.fetch('resources', nil))
    Array(@preferred_doctors).each { |entry| ids.concat(resolve_preferred_doctor_entry(entry, resources)) }
    ids.uniq
  end

  def resolve_preferred_doctor_entry(entry, resources)
    numeric = positive_integer_id(entry)
    return [numeric] if numeric
    return [] unless entry.is_a?(String) && !entry.strip.match?(/\A-?\d+\z/)

    resolve_preferred_doctor_name(entry, resources)
  end

  def positive_integer_id(value)
    return value if value.is_a?(Integer) && value.positive?
    return unless value.is_a?(String) && (text = value.strip).match?(/\A\d+\z/)

    text.to_i.then { |number| number if number.positive? }
  end

  def resolve_preferred_doctor_name(name, loaded_resources)
    tokens = Scheduling::SearchText.tokens(Scheduling::SearchText.normalize(name))
    return [] if tokens.empty?

    matched = match_loaded_resources(tokens, loaded_resources)
    return matched if matched.any?

    Scheduling::ResourceSearchService.new(account: account, query: name, search_by: 'name', limit: 5).perform
                                     .fetch(:resources).filter_map { |resource| resource[:id].to_i }
  rescue StandardError
    []
  end

  def match_loaded_resources(tokens, loaded_resources)
    loaded_resources.filter_map do |resource|
      haystack = Scheduling::SearchText.normalize(resource['name'])
      resource['id'].to_i if tokens.all? { |token| haystack.include?(token) }
    end
  end

  def include_missing_priority_specialists(specialists, doctor)
    missing_ids = missing_priority_ids(specialists, doctor)
    return specialists if missing_ids.empty?

    extra = Scheduling::ResourceSearchService.new(
      account: account, query: doctor, resource_ids: missing_ids, limit: missing_ids.size
    ).perform.fetch(:resources).map { |row| Captain::Tools::Agent::CatalogPayload.resource(row).deep_stringify_keys }
    return specialists if extra.empty?

    combined = (extra + Array(specialists['resources'])).uniq { |resource| resource['id'] }
    specialists.merge('resources' => combined, 'has_more' => specialists['total_count'].to_i > combined.size)
  rescue StandardError
    specialists
  end

  def missing_priority_ids(specialists, doctor)
    return [] unless specialists&.fetch('has_more', false) && doctor.present? && @priority_ids.present?

    (@priority_ids - Array(specialists['resources']).map { |resource| resource['id'].to_i }).first(MAX_EXTRA_PRIORITY_SPECIALISTS)
  end
end

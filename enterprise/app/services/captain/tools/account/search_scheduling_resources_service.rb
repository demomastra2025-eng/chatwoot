class Captain::Tools::Account::SearchSchedulingResourcesService < Captain::Tools::Account::BaseAccountTool
  NAME_DIFFERS_INSTRUCTION = 'The name differs from the request. Choose the best match from the patient\'s words (first visit = ' \
                             'primary; a named doctor = that specialist) and use its exact name in your reply or booking. ' \
                             'Ask the patient only when two or more entries fit equally.'.freeze
  SAME_NAME_INSTRUCTION = 'Several resources have exactly this name. Ask the patient which one is meant.'.freeze
  PARTIAL_TOKEN_FALLBACK_INSTRUCTION = 'Only part of the requested name matched; this may be a different specialist. ' \
                                       'Do not book automatically — ask the patient to confirm whether they want one of ' \
                                       'these specialists.'.freeze
  SINGLE_MATCH_INSTRUCTION = 'Exactly one specialist or room matches; you may book it when the patient asked to book, and name ' \
                             'this exact specialist or room in your booking confirmation.'.freeze
  SERVICE_FILTER_NOT_APPLIED_INSTRUCTION = 'No specialist is recorded for this service, so the list is not narrowed by it. ' \
                                           'Choose the specialist whose specialty performs the service, or the one the patient ' \
                                           'named, and pass that ID as resource_ids to search_available_slots.'.freeze

  def self.name
    'search_scheduling_resources'
  end

  description 'Search scheduling resources (specialists and diagnostic rooms) by name words in any order or by stored specialty. ' \
              'Call it first to choose the specialist before searching slots or booking; a service link is never required. ' \
              'A service_id filter uses recorded price links, which are not clinical proof; page through results with offset'
  param :query, type: :string,
                desc: 'Resource name or stored specialty query. Write a surname and a specialty as a staff list does, not in the ' \
                      'case of the customer\'s sentence: "Асланова", not "Аслановой"; "хирург", not "хирургу"',
                required: false
  param :search_by, type: :string, desc: 'Search mode: name, specialty, or all', required: false
  param :service_id, type: :number,
                     desc: 'Optional service ID to filter recorded active price links (not clinical eligibility); ' \
                           'a service with no link filters nothing', required: false
  param :include_inactive, type: :boolean, desc: 'Whether to include inactive resources', required: false
  param :limit, type: :number, desc: 'Maximum number of specialists to return', required: false
  param :offset, type: :number, desc: 'Pagination offset for matching resources; pass next_offset of the previous answer', required: false

  def execute(query: nil, search_by: 'all', service_id: nil, include_inactive: false, limit: nil, offset: nil) # rubocop:disable Metrics/ParameterLists
    service_id = verified_optional_record_id(service_id, scope: account.scheduling_services, field_name: 'service_id')
    offset = parse_offset(offset)
    search_params = {
      account: account, query: query, search_by: search_by, service_id: service_id,
      include_inactive: include_inactive, limit: parse_limit(limit), offset: offset, resource_ids: nil
    }
    original_query = query
    result = Scheduling::ResourceSearchService.new(**search_params).perform
    result, query = fallback_agent_search(result, search_params) if agent_scope? && result[:total_count].zero? && query.to_s.strip.present?

    filters = { query: query.to_s.presence, search_by: search_by.to_s.presence || 'all', service_id: service_id,
                include_inactive: cast_boolean(include_inactive), offset: offset }.compact
    formatted_search_payload(result, filters, original_query: original_query)
  rescue StandardError => e
    tool_failure(e)
  end

  def active?
    @user.present? && assistant.account.feature_enabled?('scheduling')
  end

  private

  def fallback_agent_search(result, search_params)
    query = search_params[:query]
    if search_params[:service_id].present? && search_params[:resource_ids].present?
      fallback = Scheduling::ResourceSearchService.new(**search_params, query: nil, search_by: nil).perform
      return [fallback, nil] if fallback[:total_count].positive?
    end

    tokens = Scheduling::SearchText.tokens(Scheduling::SearchText.normalize(query))
    non_patronymic = Scheduling::NameFuzzyMatcher.drop_patronymics(tokens)
    ordered_tokens = (non_patronymic + (tokens - non_patronymic)).uniq
    if ordered_tokens.size > 1
      ordered_tokens.each do |token|
        fallback = Scheduling::ResourceSearchService.new(**search_params, query: token, allow_fuzzy: false).perform
        return [fallback.merge(exact_name_matches: 0, partial_token_fallback: true), token] if fallback[:total_count].positive?
      end
    end

    [result, query]
  end

  # Staff and Copilot get the admin payload of the specialists with the search filters, the ambiguous flag and the link label. The
  # patient agent gets a compact answer (see agent_search_payload): the label named no action and gave the model a reason to doubt
  # the filter and to hand the conversation over, and the flag next to the instruction "choose the best match" told it to ask the
  # patient to confirm a name.
  def formatted_search_payload(result, filters, original_query: nil)
    sole = sole_match?(result, filters, original_query: original_query)
    status = search_status(result, filters, sole)
    instruction = instruction_for(status, result, sole) || service_filter_instruction(filters, result)
    return agent_search_payload(result, status, instruction) if agent_scope?

    payload = {
      filters: filters,
      total_count: result[:total_count],
      returned_count: result[:returned_count],
      has_more: result[:has_more],
      next_offset: result[:next_offset],
      page_status: page_status(result),
      search_status: status,
      ambiguous: status == 'ambiguous',
      exact_name_matches: result[:exact_name_matches].to_i,
      resources: result[:resources]
    }
    payload[:link_status] = link_status(status, filters[:service_id], result)
    payload[:instruction] = instruction if instruction
    formatted_payload(payload)
  end

  def agent_search_payload(result, status, instruction)
    payload = Captain::Tools::Agent::CatalogPayload.search_envelope(
      total_count: result[:total_count], has_more: result[:has_more], next_offset: result[:next_offset],
      page_status: page_status(result), exact_name_matches: result[:exact_name_matches]
    ).merge(search_status: status, resources: result[:resources].map { |row| Captain::Tools::Agent::CatalogPayload.resource(row) })
    payload[:instruction] = instruction if instruction
    compact_payload(payload)
  end

  def page_status(result)
    result[:resources].empty? && result[:total_count].positive? ? 'offset_out_of_range' : 'returned'
  end

  def search_status(result, filters, sole)
    total_count = result[:total_count]
    return matched_status(result, filters, sole) if total_count.positive?
    return 'no_recorded_link' if service_filter_applied?(result) && filters[:query].blank?
    return 'no_match_with_recorded_link_filter' if service_filter_applied?(result)
    return 'catalog_empty' if filters[:query].blank?

    'no_name_or_specialty_match'
  end

  # Every text match holds all words of the request. candidate: the one active resource that matched (sole), or exactly one
  # resource whose name has exactly the words of the request among several; ambiguous: every other text match.
  def matched_status(result, filters, sole)
    return 'candidates' if filters[:query].blank?
    return 'candidate' if sole || (result[:exact_name_matches] == 1 && !result[:exact_name_truncated])

    'ambiguous'
  end

  # The only active resource that matched is a confident candidate even when its name is longer than the request: the
  # customer is told its exact name in the booking confirmation. The search finds a word anywhere inside a name, so every word
  # of the request must also stand as a whole word of the name (and of the specialty unless only names were searched),
  # numbers in the same order: "Асланов" is not "Асланова", and "Кабинет 2" is not "Кабинет 12".
  def sole_match?(result, filters, original_query: nil)
    check_query = original_query.to_s.presence || filters[:query]
    row = single_active_resource(result)
    return false unless check_query.present? && row
    return false if Scheduling::SearchText.truncated?(check_query)

    text = [row[:name], (row[:specialty] unless filters[:search_by] == 'name')].compact_blank.join(' ')
    Scheduling::SearchText.request_covered?(Scheduling::SearchText.normalize(check_query),
                                            [Scheduling::SearchText.normalize(text, max_length: nil)])
  end

  def single_active_resource(result)
    row = result[:resources].first
    row if result[:total_count] == 1 && row && row[:active] == true
  end

  def instruction_for(status, result, sole)
    return SINGLE_MATCH_INSTRUCTION if status == 'candidate' && sole
    return unless status == 'ambiguous'
    return PARTIAL_TOKEN_FALLBACK_INSTRUCTION if result[:partial_token_fallback]

    result[:exact_name_matches].to_i > 1 ? SAME_NAME_INSTRUCTION : NAME_DIFFERS_INSTRUCTION
  end

  # A service with no recorded link at all does not narrow the list (Scheduling::ResourceSearchService): not_applied.
  def link_status(status, service_id, result)
    return 'not_checked' if service_id.blank?
    return 'not_applied' unless service_filter_applied?(result)
    return 'no_recorded_link' if status == 'no_recorded_link'

    'price_link_unverified'
  end

  def service_filter_applied?(result)
    result[:service_filter] == 'applied'
  end

  def service_filter_instruction(filters, result)
    return if filters[:service_id].blank? || service_filter_applied?(result) || result[:total_count].to_i.zero?

    SERVICE_FILTER_NOT_APPLIED_INSTRUCTION
  end
end

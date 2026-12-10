class Scheduling::ResourceSearchService
  MAX_LIMIT = 50
  MAX_OFFSET = 1_000_000_000
  # The equal-name test reads at most this many rows; it only bounds the work, never the words that are compared.
  EXACT_CANDIDATE_LIMIT = 500

  # rubocop:disable Metrics/ParameterLists
  def initialize(account:, query: nil, search_by: 'all', include_inactive: false, service_id: nil,
                 limit: nil, offset: 0, resource_ids: nil, allow_fuzzy: true)
    # rubocop:enable Metrics/ParameterLists
    @account = account
    @query = Scheduling::SearchText.normalize(query)
    @query_truncated = Scheduling::SearchText.truncated?(query)
    @search_by = search_by.to_s.presence || 'all'
    @include_inactive = ActiveModel::Type::Boolean.new.cast(include_inactive)
    @service_id = Scheduling::IntegerNumericNormalizer.optional_positive_id(service_id)
    @limit = normalize_limit(limit)
    @offset = normalize_offset(offset)
    @resource_ids = resource_ids
    @allow_fuzzy = allow_fuzzy
  end

  def perform
    scope = @account.scheduling_resources.not_deleted_from_scheduling
    scope = scope.where(id: @resource_ids) unless @resource_ids.nil?
    scope = scope.active unless @include_inactive
    scope = filter_by_service(scope)
    scope = filter_by_query(scope)

    total_count = scope.count
    equal = equal_rows(scope)
    resources = equal_first(scope, equal).offset(@offset).limit(@limit).map { |resource| resource_row(resource, equal) }
    next_offset = @offset + resources.length
    has_more = next_offset < total_count

    { total_count: total_count, resources: resources, returned_count: resources.length, offset: @offset,
      has_more: has_more, next_offset: has_more ? next_offset : nil,
      exact_name_matches: equal[:ids].size, exact_name_truncated: equal[:truncated], service_filter: service_filter }
  end

  private

  # The service filter keeps the resources with an active price link to the service. A service that has no such link at all
  # filters nothing (service_filter 'not_applied'): a link is never required, and an empty list would hide every specialist.
  def filter_by_service(scope)
    return scope if @service_id.blank?

    links = Scheduling::ServicePrice.active.where(account_id: @account.id, service_id: @service_id)
    return scope unless links.exists?

    @service_filter = 'applied'
    scope.where(id: links.select(:resource_id))
  end

  def service_filter
    return 'not_requested' if @service_id.blank?

    @service_filter || 'not_applied'
  end

  # Every query word must appear in the name (and specialty, for the "all" mode) in any order;
  # a hyphen or punctuation splits the query into separate words.
  # When strict substring matching yields 0 rows (e.g. MedElement stored Last+First without patronymic,
  # or KZ/RU case/spelling variants like "Назгүл Халилуллаевна" / "Назгуль" -> "Онгарбаева Назгуля"
  # or "Сардар Рауан Анарбекович" / "Сардара Рауана" -> "Сардар Рауан"), fall back cleanly without
  # relaxing exact-match / sole-match confidence rules.
  def filter_by_query(scope)
    return scope if @query.blank?

    text_sql = Scheduling::SearchText.fold_sql(searched_columns_sql)
    tokens = Scheduling::SearchText.tokens(@query).presence || [@query]
    verified_multi_token_scope(scope, text_sql, tokens) ||
      fallback_query_scope(scope, text_sql, tokens) ||
      scope.none
  end

  def fallback_query_scope(scope, text_sql, tokens)
    without_patronymics = patronymic_dropped_tokens(tokens)
    if without_patronymics
      dropped_match = verified_multi_token_scope(scope, text_sql, without_patronymics)
      return dropped_match if dropped_match
    end

    [tokens, without_patronymics].compact.each do |original_tokens|
      matched = stemmed_matched_scope(scope, text_sql, original_tokens)
      return matched if matched
    end

    fuzzy_ids = fuzzy_name_match_ids(scope, tokens)
    scope.where(id: fuzzy_ids) if fuzzy_ids.any?
  end

  def match_tokens_scope(scope, text_sql, tokens)
    patterns = tokens.map { |token| "%#{ActiveRecord::Base.sanitize_sql_like(token)}%" }
    scope.where(patterns.map { "#{text_sql} ILIKE ?" }.join(' AND '), *patterns)
  end

  def verified_multi_token_scope(scope, text_sql, candidate_tokens)
    matched = match_tokens_scope(scope, text_sql, candidate_tokens)
    return nil unless matched.exists?
    return matched if candidate_tokens.size <= 1

    ids = []
    matched.in_batches(of: EXACT_CANDIDATE_LIMIT) do |batch|
      batch.pluck(:id, Arel.sql(searched_columns_sql)).each do |id, text|
        ids << id if Scheduling::NameFuzzyMatcher.distinct_substring_match?(text, candidate_tokens)
      end
    end
    scope.where(id: ids) if ids.any?
  end

  def stemmed_matched_scope(scope, text_sql, original_tokens)
    stemmed = stemmed_tokens(original_tokens)
    return nil unless stemmed

    matched = match_tokens_scope(scope, text_sql, stemmed)
    return nil unless matched.exists?

    ids = []
    matched.in_batches(of: EXACT_CANDIDATE_LIMIT) do |batch|
      batch.pluck(:id, Arel.sql(searched_columns_sql)).each do |id, text|
        ids << id if Scheduling::NameFuzzyMatcher.matches?(text, original_tokens, stemmed, fuzzy: false)
      end
    end
    scope.where(id: ids) if ids.any?
  end

  def patronymic_dropped_tokens(tokens)
    return nil if tokens.size <= 1

    dropped = Scheduling::NameFuzzyMatcher.drop_patronymics(tokens)
    dropped if dropped.any? && dropped.size < tokens.size
  end

  def stemmed_tokens(tokens)
    return nil if @search_by == 'specialty' || !Scheduling::NameFuzzyMatcher.eligible_query_tokens?(tokens)

    stemmed = tokens.map { |token| Scheduling::SearchText.stem(token) }
    stemmed if stemmed != tokens && stemmed.uniq.size == tokens.size
  end

  def fuzzy_name_match_ids(scope, tokens)
    return [] if !@allow_fuzzy || @search_by == 'specialty'

    query_tokens = Scheduling::NameFuzzyMatcher.query_tokens(tokens)
    return [] if query_tokens.empty?

    stemmed_query = query_tokens.map { |token| Scheduling::SearchText.stem(token) }
    rows = scope.reorder(:id).limit(EXACT_CANDIDATE_LIMIT)
                .pluck(:id, Arel.sql(Scheduling::Resource.public_display_name_sql))
    rows.filter_map { |id, name| id if Scheduling::NameFuzzyMatcher.matches?(name, query_tokens, stemmed_query) }
  end

  def searched_columns_sql
    display_name_sql = Scheduling::Resource.public_display_name_sql
    case @search_by
    when 'name' then display_name_sql
    when 'specialty' then 'scheduling_resources.specialty'
    else "CONCAT_WS(' ', #{display_name_sql}, scheduling_resources.specialty)"
    end
  end

  # A specialty can rank a resource first, but only its name can establish a confident match.
  def equal_rows(scope)
    return { ids: [], specialty_ids: [], truncated: false } if @query.blank? || @query_truncated

    rows = scope.reorder(:id).limit(EXACT_CANDIDATE_LIMIT + 1)
                .pluck(:id, Arel.sql(Scheduling::Resource.public_display_name_sql), :specialty)
    candidates = rows.first(EXACT_CANDIDATE_LIMIT)
    ids = candidates.filter_map { |id, name, _specialty| id if equal_text?(name) }
    { ids: ids, specialty_ids: equal_specialty_ids(candidates), truncated: rows.size > EXACT_CANDIDATE_LIMIT }
  end

  def equal_specialty_ids(candidates)
    return [] if @search_by == 'name'

    candidates.filter_map { |id, _name, specialty| id if equal_text?(specialty) }
  end

  def equal_text?(name)
    Scheduling::SearchText.same_words?(@query, Scheduling::SearchText.normalize(name, max_length: nil))
  end

  # Full name matches lead; equal specialties follow before partial matches. Each group keeps name order.
  def equal_first(scope, equal)
    name_ids = equal[:ids]
    specialty_ids = equal[:specialty_ids]
    display_name_order = Arel.sql(Scheduling::Resource.public_display_name_sql)
    return scope.order(display_name_order, :id) if name_ids.empty? && specialty_ids.empty?

    resource_id = Scheduling::Resource.arel_table[:id]
    equal_rank = Arel::Nodes::Case.new.when(resource_id.in(name_ids)).then(0)
    equal_rank = equal_rank.when(resource_id.in(specialty_ids)).then(1).else(2)
    scope.order(equal_rank.asc, display_name_order, :id)
  end

  def resource_row(resource, equal)
    row = Scheduling::PayloadBuilder.public_resource(resource)
    row[:exact_name_match] = true if equal[:ids].include?(resource.id)
    row[:best_match] = true if equal[:ids].include?(resource.id) || equal[:specialty_ids].include?(resource.id)
    row
  end

  def normalize_limit(value)
    numeric = value.to_i
    return MAX_LIMIT if numeric <= 0

    [numeric, MAX_LIMIT].min
  end

  def normalize_offset(value)
    numeric = value.to_i
    return 0 if numeric.negative?

    [numeric, MAX_OFFSET].min
  end
end

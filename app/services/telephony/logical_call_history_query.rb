class Telephony::LogicalCallHistoryQuery
  BATCH_SIZE = 200
  MAX_BATCH_SIZE = 10_000
  MAX_SQL_WINDOW_CLAUSES = 20
  WINDOW_TIME_CONDITION = '(COALESCE(started_at, created_at) BETWEEN ? AND ? OR answered_at BETWEEN ? AND ?)'.freeze
  CANONICAL_SIBLING_TIME_PADDING = 2.days
  GROUP_PARENT_KEYS = Telephony::LogicalCallHistoryProjection::GROUP_PARENT_KEYS
  GROUP_PARENT_PATHS = Telephony::LogicalCallHistoryProjection::GROUP_PARENT_PATHS
  CANONICAL_GROUP_KEY_PATHS = {
    history_group_ref: Telephony::LogicalCallHistoryProjection::HISTORY_GROUP_REF_PATHS,
    logical_call_key: Telephony::LogicalCallHistoryProjection::LOGICAL_CALL_KEY_PATHS
  }.freeze
  WINDOW_SIBLING_LEFT_PADDING = 1.hour

  STATUS_PRIORITY = {
    'in_progress' => 0,
    'completed' => 1,
    'connecting' => 2,
    'ringing' => 3,
    'created' => 4,
    'missed' => 5,
    'no_answer' => 5,
    'busy' => 5,
    'cancelled' => 5,
    'rejected' => 5,
    'failed' => 5
  }.freeze

  # rubocop:disable Metrics/ParameterLists
  def initialize(relation:, limit:, status: nil, candidate_relation: nil, include_group_siblings: false,
                 include_canonical_group_siblings: false, compact_select: false, candidate_window: nil)
    @relation = apply_select(relation.reorder(nil), compact_select)
    @candidate_relation = apply_select((candidate_relation || relation).reorder(nil), compact_select)
    @limit = limit
    @status = Telephony::CallSession.normalize_status(status) || status.to_s.presence
    @candidate_relation = @candidate_relation.where(status: status_values) if status.present?
    @include_group_siblings = include_group_siblings
    @include_canonical_group_siblings = include_canonical_group_siblings
    @candidate_window = candidate_window if @status.blank? && candidate_window.is_a?(Array) && candidate_window.size == 2
    @window_completely_loaded = false
    @candidate_ids = Set.new
  end
  # rubocop:enable Metrics/ParameterLists

  def call
    selected_groups.map { |group| group.fetch(:representative) }
  end

  def call_with_groups
    selected_groups.map do |group|
      {
        representative: group.fetch(:representative),
        sessions: group.fetch(:sessions)
      }
    end
  end

  private

  def selected_groups
    groups = scan_groups

    matching_groups(groups)
      .sort_by { |group| group_sort_key(group) }
      .first(limit)
  end

  attr_reader :candidate_relation, :candidate_ids, :candidate_window, :include_canonical_group_siblings,
              :include_group_siblings, :relation, :limit, :status

  def apply_select(scope, compact_select)
    compact_select ? Telephony::LogicalCallHistoryProjection.apply_compact_select(scope) : scope
  end

  def scan_groups
    return scan_window_groups if candidate_window.present?

    sessions_by_id = {}
    cursor = nil
    groups = []

    loop do
      batch = load_batch(cursor)
      break if batch.empty?

      batch.each { |session| sessions_by_id[session.id] = session }
      candidate_ids.merge(batch.map(&:id))
      load_missing_group_parents(sessions_by_id, batch)
      load_group_siblings(sessions_by_id, batch)
      groups = build_groups(sessions_by_id.values)
      break if matching_groups(groups).size >= limit
      break if batch.size < batch_size

      cursor = [batch.last.created_at, batch.last.id]
    end

    groups
  end

  def scan_window_groups
    sessions_by_id, cursor = load_all_window_candidates
    return [] if sessions_by_id.empty?

    candidates = sessions_by_id.values
    load_missing_group_parents(sessions_by_id, candidates)
    load_group_siblings(sessions_by_id, candidates)
    groups = build_groups(sessions_by_id.values)
    return groups if @window_completely_loaded || matching_groups(groups).size >= limit

    continue_window_scan(sessions_by_id, cursor, groups)
  end

  def continue_window_scan(sessions_by_id, cursor, groups)
    loop do
      batch = load_batch(cursor)
      break if batch.empty?

      batch.each { |session| sessions_by_id[session.id] = session }
      candidate_ids.merge(batch.map(&:id))
      load_missing_group_parents(sessions_by_id, batch)
      load_group_siblings(sessions_by_id, batch)
      groups = build_groups(sessions_by_id.values)
      break if matching_groups(groups).size >= limit || batch.size < batch_size

      cursor = [batch.last.created_at, batch.last.id]
    end
    groups
  end

  def load_all_window_candidates
    sessions_by_id = {}
    cursor = nil
    max_rows = [limit * 4, MAX_BATCH_SIZE].max

    loop do
      batch = load_batch(cursor)
      if batch.empty?
        @window_completely_loaded = true
        break
      end

      batch.each { |session| sessions_by_id[session.id] = session }
      candidate_ids.merge(batch.map(&:id))
      cursor = [batch.last.created_at, batch.last.id]
      if batch.size < batch_size
        @window_completely_loaded = true
        break
      end
      break if sessions_by_id.size >= max_rows
    end

    [sessions_by_id, cursor]
  end

  def batch_size
    @batch_size ||= (limit * 4).clamp(BATCH_SIZE, MAX_BATCH_SIZE)
  end

  def load_batch(cursor)
    scope = candidate_relation.order(created_at: :desc, id: :desc)
    if cursor.present?
      created_at, id = cursor
      scope = scope.where('created_at < ? OR (created_at = ? AND id < ?)', created_at, created_at, id)
    end

    scope.limit(batch_size).to_a
  end

  def status_values
    aliases = Telephony::CallSession::STATUS_ALIASES.filter_map do |candidate, canonical|
      candidate if canonical == status
    end
    [status, *aliases]
  end

  # A status filter loads only the rows that have that status. The group of such
  # a row must be complete before its representative is chosen: the leg that was
  # answered (and so has another status) decides what the logical call is, and
  # without it an answered call would be shown as missed. Legs of one logical
  # call are created within seconds of each other, so the rows around the
  # selected ones are loaded and the grouping itself is left to build_groups.
  def load_group_siblings(sessions_by_id, batch)
    return if status.blank? && !include_group_siblings

    inbound = batch.select { |session| session.direction == 'inbound' }
    return if inbound.empty?

    windows = sibling_windows(inbound)
    siblings = query_window_siblings(inbound, windows, sessions_by_id)
    siblings.concat(report_group_siblings(inbound, sessions_by_id)) if include_canonical_group_siblings
    siblings = siblings.uniq(&:id).reject { |session| sessions_by_id.key?(session.id) }
    return if siblings.empty?

    siblings.each { |session| sessions_by_id[session.id] = session }
    load_missing_group_parents(sessions_by_id, siblings)
  end

  def query_window_siblings(inbound, windows, sessions_by_id)
    return [] if windows.empty?
    return query_boundary_window_siblings(inbound, windows, sessions_by_id) if @window_completely_loaded

    base_scope = sibling_window_base_scope(inbound, sessions_by_id)
    return query_exact_window_siblings(base_scope, windows) if windows.size <= MAX_SQL_WINDOW_CLAUSES

    query_spanning_window_siblings(base_scope, windows)
  end

  def query_boundary_window_siblings(inbound, windows, sessions_by_id)
    win_from, win_until = candidate_window
    padding = Telephony::CallSession::LogicalGrouping::LOGICAL_GROUP_WINDOW
    bands = [[win_from - WINDOW_SIBLING_LEFT_PADDING, win_from, :exclusive], [win_until, win_until + padding, :inclusive]]
    base_scope = relation.where(direction: 'inbound', provider: inbound.map(&:provider).uniq, inbox_id: inbound.map(&:inbox_id).uniq)
    scoped = Telephony::LogicalCallHistoryProjection.apply_window_sibling_bands(
      base_scope, bands, answer_range: windows.first[0]..windows.last[1], window: candidate_window
    )
    scoped.to_a.select { |session| !sessions_by_id.key?(session.id) && session_in_any_window?(session, windows) }
  end

  def sibling_window_base_scope(inbound, sessions_by_id)
    relation.where(
      direction: 'inbound',
      provider: inbound.map(&:provider).uniq,
      inbox_id: inbound.map(&:inbox_id).uniq
    ).where.not(id: sessions_by_id.keys)
  end

  def query_exact_window_siblings(base_scope, windows)
    clauses = Array.new(windows.size, WINDOW_TIME_CONDITION).join(' OR ')
    binds = windows.flat_map { |from, to| [from, to, from, to] }
    base_scope.where(clauses, *binds).to_a
  end

  def query_spanning_window_siblings(base_scope, windows)
    min_from = windows.first[0]
    max_to = windows.last[1]
    base_scope.where(WINDOW_TIME_CONDITION, min_from, max_to, min_from, max_to).to_a.select do |session|
      session_in_any_window?(session, windows)
    end
  end

  def session_in_any_window?(session, windows)
    in_any_window?(session_event_time(session), windows) || in_any_window?(session.answered_at, windows)
  end

  def session_event_time(session)
    session.started_at || session.created_at
  end

  def in_any_window?(timestamp, windows)
    return false if timestamp.nil?

    idx = windows.bsearch_index { |(_from, to)| to >= timestamp }
    idx.present? && timestamp >= windows[idx][0]
  end

  def report_group_siblings(batch, sessions_by_id)
    load_canonical_group_siblings(batch, sessions_by_id) + load_explicit_group_children(batch, sessions_by_id)
  end

  def load_canonical_group_siblings(batch, sessions_by_id)
    # Reports assign grouped calls to their first leg, so a keyed handoff may
    # need context from outside the nearby-leg window or date range.
    signatures = batch.filter_map { |session| canonical_group_signature(session) }.to_set
    return [] if signatures.empty?

    time_range = canonical_sibling_time_range(batch)
    scopes = signatures.group_by { |provider, inbox_id, key_type, _logical_key| [provider, inbox_id, key_type] }
    scopes.flat_map do |(provider, inbox_id, key_type), scoped_signatures|
      keys = scoped_signatures.map(&:last).uniq
      scope = canonical_sibling_scope(provider, inbox_id, time_range, sessions_by_id)
      query_metadata_chunks(scope, CANONICAL_GROUP_KEY_PATHS.fetch(key_type), keys)
    end.uniq(&:id).select { |session| !sessions_by_id.key?(session.id) && signatures.include?(canonical_group_signature(session)) }
  end

  def canonical_sibling_time_range(batch)
    times = batch.filter_map { |session| session_event_time(session) }
    (times.min - CANONICAL_SIBLING_TIME_PADDING)..(times.max + CANONICAL_SIBLING_TIME_PADDING)
  end

  def canonical_sibling_scope(provider, inbox_id, range, sessions_by_id)
    scope = relation.where(direction: 'inbound', provider: provider, inbox_id: inbox_id)
    if @window_completely_loaded
      bands = Telephony::LogicalCallHistoryProjection.outside_window_bands(range, candidate_window[0], candidate_window[1])
      return Telephony::LogicalCallHistoryProjection.apply_start_bands(scope, bands)
    end

    scope.where.not(id: sessions_by_id.keys).where(started_at: range).or(
      scope.where.not(id: sessions_by_id.keys).where(started_at: nil, created_at: range)
    )
  end

  def query_metadata_chunks(scope, paths, values)
    chunk_size = Telephony::LogicalCallHistoryProjection::METADATA_VALUE_CHUNK_SIZE
    values.each_slice(chunk_size).flat_map do |chunk|
      scope.where(Telephony::LogicalCallHistoryProjection.metadata_coalesce_condition(paths, chunk)).to_a
    end
  end

  def load_explicit_group_children(batch, sessions_by_id)
    time_range = canonical_sibling_time_range(batch)
    batch.group_by { |row| [row.provider, row.inbox_id] }.flat_map do |(provider, inbox_id), parents|
      refs = parents.filter_map(&:external_call_ref).uniq
      next [] if refs.empty?

      ref_set = refs.to_set
      scope = canonical_sibling_scope(provider, inbox_id, time_range, sessions_by_id)
      query_metadata_chunks(scope, GROUP_PARENT_PATHS, refs).select do |child|
        !sessions_by_id.key?(child.id) && ref_set.include?(child.logical_call_group_ref)
      end
    end
  end

  def canonical_group_signature(session)
    return unless session.direction == 'inbound'

    group_ref = session.logical_history_group_ref
    key_type = group_ref.present? ? :history_group_ref : :logical_call_key
    logical_key = group_ref.presence || session.logical_call_key
    return if logical_key.blank?

    canonical_key = ['logical', session.provider, session.inbox_id, logical_key].join(':')
    return unless session.logical_history_key == canonical_key

    # Keep the source type in the signature so a raw key cannot bridge distinct
    # persisted history groups that happen to reuse the same value.
    [session.provider, session.inbox_id, key_type, logical_key]
  end

  def sibling_windows(sessions)
    window = Telephony::CallSession::LogicalGrouping::LOGICAL_GROUP_WINDOW
    timestamps = sessions.flat_map { |session| [session_event_time(session), session.answered_at] }.compact.sort
    timestamps.each_with_object([]) do |event_time, windows|
      from = event_time - window
      to = event_time + window
      if windows.any? && from <= windows.last[1]
        windows.last[1] = to
      else
        windows << [from, to]
      end
    end
  end

  def load_missing_group_parents(sessions_by_id, initial_sessions)
    known_refs = sessions_by_id.values.index_by(&:external_call_ref)
    pending_sessions = initial_sessions

    loop do
      parent_refs = missing_parent_refs(pending_sessions, known_refs)
      break if parent_refs.empty?

      parents = parent_refs.each_slice(Telephony::LogicalCallHistoryProjection::METADATA_VALUE_CHUNK_SIZE).flat_map do |chunk|
        relation.where(external_call_ref: chunk).to_a
      end
      break if parents.empty?

      store_parent_sessions!(sessions_by_id, known_refs, parents)
      pending_sessions = parents
    end
  end

  def missing_parent_refs(sessions, known_refs)
    sessions.filter_map do |session|
      parent_ref = session.logical_call_group_ref
      parent_ref if missing_parent_ref?(session, parent_ref, known_refs)
    end.uniq
  end

  def missing_parent_ref?(session, parent_ref, known_refs)
    parent_ref.present? && parent_ref != session.external_call_ref && !known_refs.key?(parent_ref)
  end

  def store_parent_sessions!(sessions_by_id, known_refs, parents)
    parents.each do |parent|
      sessions_by_id[parent.id] = parent
      known_refs[parent.external_call_ref] = parent
    end
  end

  def build_groups(sessions)
    disjoint_set = sessions.to_h { |session| [session.id, session.id] }
    union_matching_logical_keys!(disjoint_set, sessions)
    union_parent_chains!(disjoint_set, sessions)
    union_overlapping_answered_sibling_legs!(disjoint_set, sessions)

    sessions.group_by { |session| root_id(disjoint_set, session.id) }.values.map do |group_sessions|
      build_group(group_sessions)
    end
  end

  def union_matching_logical_keys!(disjoint_set, sessions)
    sessions_by_logical_key = {}
    sessions.each do |session|
      logical_key = session.logical_history_key
      next unless logical_key.start_with?('logical:')

      existing = sessions_by_logical_key[logical_key]
      existing ? union!(disjoint_set, session.id, existing.id) : sessions_by_logical_key[logical_key] = session
    end
  end

  def union_parent_chains!(disjoint_set, sessions)
    sessions_by_ref = sessions.index_by(&:external_call_ref)
    sessions.each do |session|
      parent = sessions_by_ref[session.logical_call_group_ref]
      next unless parent.present? && groupable_together?(session, parent)
      next if Telephony::OverlappingSiblingReconciler.heuristically_reconciled?(parent)

      union!(disjoint_set, session.id, parent.id)
    end
  end

  def union_overlapping_answered_sibling_legs!(disjoint_set, sessions)
    answered_roots = answered_group_roots(disjoint_set, sessions)
    id_context = build_overlap_id_context(disjoint_set, sessions)
    overlap_buckets(sessions).each_value do |bucket|
      answered_legs = bucket.select { |session| Telephony::OverlappingAnsweredSiblingMatcher.answered_target?(session) }
      next if answered_legs.empty?

      union_bucket_overlapping_legs!(disjoint_set, bucket, answered_legs, answered_roots, id_context)
    end
  end

  def build_overlap_id_context(disjoint_set, sessions)
    original_roots = sessions.to_h { |session| [session.id, root_id(disjoint_set, session.id)] }
    {
      original_roots: original_roots,
      sessions_by_root: sessions.group_by { |session| original_roots.fetch(session.id) },
      answered_ids_by_id: {}
    }
  end

  def answered_group_roots(disjoint_set, sessions)
    sessions.each_with_object(Set.new) do |session, roots|
      roots.add(root_id(disjoint_set, session.id)) if session.answered_at.present?
    end
  end

  def overlap_buckets(sessions)
    sessions.each_with_object(Hash.new { |hash, key| hash[key] = [] }) do |session, buckets|
      next unless Telephony::SiblingLegGrouping.applies?(provider: session.provider, direction: session.direction)

      identity = overlap_caller_identity(session)
      next if identity.blank?

      buckets[[session.provider, session.inbox_id, identity]] << session
    end
  end

  def overlap_caller_identity(session)
    digits = Telephony::SiblingLegGrouping.caller_digits(session.from_number)
    return digits if digits.present?

    physical_id = Telephony::PhysicalCallIdentity.for_session(session)
    [:physical, session.number_binding_id, physical_id] if physical_id.present? && session.number_binding_id.present?
  end

  def union_bucket_overlapping_legs!(disjoint_set, bucket, answered_legs, answered_roots, id_context)
    bucket.each do |candidate|
      next unless Telephony::OverlappingAnsweredSiblingMatcher.unanswered_candidate?(candidate)

      candidate_root = root_id(disjoint_set, candidate.id)
      next if answered_roots.include?(candidate_root)

      match = find_matching_answered_leg(candidate, answered_legs, id_context)
      next if match.blank?

      merge_overlapping_sibling_roots!(disjoint_set, candidate, match, answered_roots)
    end
  end

  def find_matching_answered_leg(candidate, answered_legs, id_context)
    candidate_ids = confirmed_ids_for_session(candidate, id_context)
    answered_legs.find do |answered|
      answered_ids = id_context[:answered_ids_by_id][answered.id] ||= confirmed_ids_for_session(answered, id_context)
      Telephony::OverlappingAnsweredSiblingMatcher.match?(
        candidate, answered, candidate_group_ids: candidate_ids, answered_group_ids: answered_ids
      )
    end
  end

  def confirmed_ids_for_session(session, id_context)
    group_sessions = id_context[:sessions_by_root].fetch(id_context[:original_roots].fetch(session.id), [session])
    Telephony::OverlappingAnsweredSiblingMatcher.confirmed_group_physical_call_ids(group_sessions, owner: session)
  end

  def merge_overlapping_sibling_roots!(disjoint_set, candidate, match, answered_roots)
    union!(disjoint_set, candidate.id, match.id)
    answered_roots.add(root_id(disjoint_set, candidate.id))
  end

  def build_group(sessions)
    {
      representative: sessions.reduce { |current, candidate| preferred_session(current, candidate) },
      newest_created_at: sessions.filter_map(&:created_at).max,
      sessions: sessions,
      session_ids: sessions.to_set(&:id)
    }
  end

  def groupable_together?(session, parent)
    session.direction == 'inbound' &&
      parent.direction == 'inbound' &&
      session.provider == parent.provider &&
      session.inbox_id == parent.inbox_id
  end

  def union!(disjoint_set, left_id, right_id)
    left_root = root_id(disjoint_set, left_id)
    right_root = root_id(disjoint_set, right_id)
    disjoint_set[left_root] = right_root unless left_root == right_root
  end

  def root_id(disjoint_set, id)
    parent = disjoint_set.fetch(id)
    return id if parent == id

    disjoint_set[id] = root_id(disjoint_set, parent)
  end

  def preferred_session(current, candidate)
    [current, candidate].min_by { |session| representative_sort_key(session) }
  end

  def representative_sort_key(session)
    [
      session.answered_at.present? ? 0 : 1,
      STATUS_PRIORITY.fetch(session.canonical_status, 6),
      duplicate_branch?(session) ? 1 : 0,
      canonical_group_branch?(session) ? 0 : 1,
      -(session.last_event_at || session.updated_at || session.created_at).to_f,
      -session.id
    ]
  end

  def duplicate_branch?(session)
    top_meta = session.metadata.is_a?(Hash) ? session.metadata : session.metadata.to_h
    inner = top_meta['metadata'] || top_meta[:metadata]
    inner.is_a?(Hash) && (inner['route_reason'] || inner[:route_reason]) == 'duplicate_broadcast_branch'
  end

  def canonical_group_branch?(session)
    group_ref = session.logical_call_group_ref
    group_ref.present? && group_ref == session.external_call_ref
  end

  def matching_groups(groups)
    return groups if status.blank? && !include_group_siblings

    groups.select do |group|
      is_candidate = group.fetch(:session_ids).intersect?(candidate_ids)
      is_candidate && (status.blank? || group.fetch(:representative).canonical_status == status)
    end
  end

  def group_sort_key(group)
    representative = group.fetch(:representative)
    [
      -group.fetch(:newest_created_at).to_f,
      -representative.id
    ]
  end
end

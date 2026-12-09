# frozen_string_literal: true

class Captain::Knowledge::Graph::UpsertService
  def initialize(account:, assistant_id: nil, visibility: :general)
    @account = account
    @assistant_id = assistant_id
    @visibility = visibility
  end

  def upsert_node(node_type:, canonical_name:, source_key:, **options)
    normalized_key = Captain::Knowledge::Graph::Stemmer.normalize_key(canonical_name)
    return if normalized_key.blank?

    persist_upserted_node(node_type, canonical_name, source_key, options.merge(_normalized_key: normalized_key))
  end

  def upsert_edge(source_node:, target_node:, relation_type:, response_id: nil, properties: {})
    return if source_node.blank? || target_node.blank? || source_node.id == target_node.id

    triplet = { account_id: @account.id, source_node_id: source_node.id, target_node_id: target_node.id, relation_type: relation_type.to_s }
    persist_upserted_edge(triplet, response_id, properties)
  end

  def remove_response_evidence!(response_id, except_node_ids: [])
    response_id = response_id.to_i
    source_key = "faq:#{response_id}"
    scope = node_scope_for_response(response_id, source_key)
    scope = scope.where.not(id: except_node_ids) if except_node_ids.present?

    Captain::KnowledgeNode.transaction(requires_new: true) do
      prune_response_edges!(response_id)
      scope.lock.find_each { |node| prune_node_observation!(node, response_id, source_key) }
    end
  end

  def prune_catalog_edges!(node, relation_type: nil, except_target_ids: [])
    scope = node.outgoing_edges
    scope = scope.where(relation_type: relation_type.to_s) if relation_type.present?
    scope = scope.where.not(target_node_id: except_target_ids) if except_target_ids.present?
    scope.find_each { |edge| strip_catalog_backing_from_edge!(edge) }
  end

  def remove_catalog_source!(node)
    meta = node.metadata.to_h.deep_dup
    obs = Array(meta['source_observations']).reject { |item| item['source_key'].to_s.start_with?('scheduling_') }
    ids = Array(meta['evidence_response_ids']).map(&:to_i)
    prune_catalog_edges!(node)
    node.incoming_edges.find_each { |edge| strip_catalog_backing_from_edge!(edge) }

    if obs.empty? && ids.empty?
      node.destroy!
    else
      node.source_type = nil
      node.source_id = nil
      rebuild_node_from_observations!(node, obs, ids, refresh_aliases: true)
      node.save!
    end
  end

  def reconcile_specialty_node!(node, active_source_keys)
    meta = node.metadata.to_h.deep_dup
    kept_obs, changed, unavailable = specialty_reconciliation_state(meta, active_source_keys)
    return unless changed

    ids = Array(meta['evidence_response_ids']).map(&:to_i)
    return node.destroy! if kept_obs.empty? && ids.empty?

    node.metadata = unavailable ? meta.merge('catalog_unavailable' => true) : meta.except('catalog_unavailable')
    rebuild_node_from_observations!(node, kept_obs, ids, refresh_aliases: true)
    node.save!
  end

  private

  def specialty_reconciliation_state(meta, active_source_keys)
    all_obs = Array(meta['source_observations'])
    kept_obs = all_obs.reject { |obs| stale_specialty_observation?(obs, active_source_keys) }
    pruned = kept_obs.size < all_obs.size
    was_unavailable = meta['catalog_unavailable'] == true
    unavailable = active_source_keys.empty? && (pruned || was_unavailable)
    [kept_obs, pruned || was_unavailable != unavailable, unavailable]
  end

  def stale_specialty_observation?(obs, active_source_keys)
    key = obs['source_key'].to_s
    key.start_with?('scheduling_resource_specialty:') && active_source_keys.exclude?(key)
  end

  def persist_upserted_node(node_type, canonical_name, source_key, options, force_disambiguated: false)
    normalized_key = options.fetch(:_normalized_key)
    node = find_or_build_node(node_type, normalized_key, options, force_disambiguated: force_disambiguated)
    Captain::KnowledgeNode.transaction(requires_new: true) do
      node = lock_and_verify_target_node(node, node_type, normalized_key, options, force_disambiguated: force_disambiguated)
      apply_node_attributes!(node, canonical_name, options)
      merge_observation!(node, source_key: source_key, canonical_name: canonical_name, options: options)
      node.save!
    end
    node
  rescue ActiveRecord::RecordNotUnique
    raise if force_disambiguated

    persist_upserted_node(node_type, canonical_name, source_key, options, force_disambiguated: true)
  end

  def lock_and_verify_target_node(node, node_type, normalized_key, options, force_disambiguated:)
    return node unless node.persisted?

    node.reload(lock: true)
    return node unless catalog_source?(options)
    return find_or_build_catalog_node(node_type, normalized_key, options, force_disambiguated: true) if claimed_by_other_source?(node, options)

    node.normalized_key = catalog_normalized_key(node, normalized_key, options, force_disambiguated: force_disambiguated)
    node
  end

  def claimed_by_other_source?(node, options)
    node.source_type.present? &&
      (node.source_type != options[:source_type].to_s || node.source_id.to_i != options[:source_id].to_i)
  end

  def catalog_source?(options)
    options[:source_type].present? && options[:source_id].present?
  end

  def replace_identity_option?(options)
    options.fetch(:replace_identity) { options[:source_type].to_s == 'Scheduling::Resource' } == true
  end

  def persist_upserted_edge(triplet, response_id, properties, retried: false)
    edge = Captain::KnowledgeEdge.find_or_initialize_by(triplet)
    Captain::KnowledgeEdge.transaction(requires_new: true) do
      edge = lock_edge_for_upsert(edge, triplet)
      merge_edge_source!(edge, response_id: response_id, extra_props: properties)
      edge.tap(&:save!)
    end
  rescue ActiveRecord::RecordNotUnique
    raise if retried

    persist_upserted_edge(triplet, response_id, properties, retried: true)
  end

  def lock_edge_for_upsert(edge, triplet)
    Captain::KnowledgeEdge.uncached { Captain::KnowledgeEdge.lock.find_by(triplet) } ||
      (edge.persisted? ? Captain::KnowledgeEdge.new(triplet) : edge)
  end

  def merge_edge_source!(edge, response_id:, extra_props: {})
    source_props = edge_source_properties(edge)
    source_key = response_id.nil? ? 'catalog' : "faq:#{response_id.to_i}"
    cleaned = clean_edge_public_properties(extra_props)
    cleaned.present? ? (source_props[source_key] = cleaned) : source_props.delete(source_key)
    catalog = edge.catalog_backed? || response_id.nil?
    resp_ids = (edge.evidence_response_ids + [response_id]).compact.map(&:to_i).uniq
    apply_edge_backing!(edge, catalog: catalog, resp_ids: resp_ids, source_props: source_props)
  end

  def remove_edge_source!(edge, source_key:, response_id: nil)
    catalog = source_key == 'catalog' ? false : edge.catalog_backed?
    resp_ids = response_id ? (edge.evidence_response_ids - [response_id.to_i]) : edge.evidence_response_ids
    return edge.destroy! if !catalog && resp_ids.empty?

    apply_edge_backing!(edge, catalog: catalog, resp_ids: resp_ids, source_props: edge_source_properties(edge).except(source_key))
    edge.save!
  end

  def edge_source_properties(edge)
    raw = edge.properties.to_h
    return raw['_source_properties'].deep_dup if raw['_source_properties'].is_a?(Hash)
    return {} if edge.public_properties.empty?

    key = edge.catalog_backed? ? 'catalog' : ("faq:#{edge.evidence_response_ids.first}" if edge.evidence_response_ids.one?)
    key ? { key => edge.public_properties.deep_dup } : {}
  end

  def clean_edge_public_properties(extra_props)
    extra_props.to_h.deep_stringify_keys.except(*Captain::KnowledgeEdge::INTERNAL_PROPERTY_KEYS).reject do |_k, val|
      val.nil? || (val.respond_to?(:empty?) && val.empty?)
    end
  end

  def apply_edge_backing!(edge, catalog:, resp_ids:, source_props: {})
    active_keys = active_edge_source_keys(catalog, resp_ids)
    kept_sources = source_props.slice(*active_keys).reject { |_k, val| val.to_h.empty? }
    edge.evidence_response_id = catalog ? nil : resp_ids.first
    edge.properties = rebuilt_edge_properties(active_keys, kept_sources, catalog: catalog, resp_ids: resp_ids)
  end

  def active_edge_source_keys(catalog, resp_ids)
    keys = resp_ids.map { |id| "faq:#{id}" }
    catalog ? keys + ['catalog'] : keys
  end

  def rebuilt_edge_properties(active_keys, kept_sources, catalog:, resp_ids:)
    props = active_keys.each_with_object({}) { |key, acc| acc.merge!(kept_sources[key].to_h) }
    props['_catalog_backed'] = true if catalog
    props['_evidence_response_ids'] = resp_ids if resp_ids.any?
    props['_source_properties'] = kept_sources if kept_sources.any?
    props
  end

  def strip_catalog_backing_from_edge!(edge)
    Captain::KnowledgeEdge.transaction(requires_new: true) do
      locked = Captain::KnowledgeEdge.uncached { Captain::KnowledgeEdge.lock.find_by(id: edge.id) }
      next unless locked&.catalog_backed?

      remove_edge_source!(locked, source_key: 'catalog')
    end
  end

  def prune_response_edges!(response_id)
    edge_scope_for_response(response_id).lock.find_each do |edge|
      remove_edge_source!(edge, source_key: "faq:#{response_id}", response_id: response_id)
    end
  end

  def edge_scope_for_response(response_id)
    Captain::KnowledgeEdge.where(account_id: @account.id).where(
      "evidence_response_id = :rid OR properties -> '_evidence_response_ids' @> CAST(:json_rid AS jsonb)",
      rid: response_id, json_rid: [response_id].to_json
    )
  end

  def find_or_build_node(node_type, normalized_key, options, force_disambiguated: false)
    return find_or_build_catalog_node(node_type, normalized_key, options, force_disambiguated: force_disambiguated) if catalog_source?(options)

    matched = catalog_specialist_node_for(node_type, options[:catalog_resource_id], normalized_key)
    return matched if matched

    scope = Captain::KnowledgeNode.where(account_id: @account.id, node_type: node_type.to_s, normalized_key: normalized_key)
    force_disambiguated ? scope.lock.first! : scope.first_or_initialize
  end

  def catalog_specialist_node_for(node_type, resource_id, normalized_key = nil)
    return if resource_id.blank?

    Captain::KnowledgeNode.find_by(
      account_id: @account.id, node_type: node_type.to_s, source_type: 'Scheduling::Resource', source_id: resource_id
    ) || unowned_disambiguated_specialist_node(node_type, resource_id, normalized_key)
  end

  def unowned_disambiguated_specialist_node(node_type, resource_id, normalized_key)
    return if normalized_key.blank?

    key = disambiguated_normalized_key(normalized_key, 'Scheduling::Resource', resource_id)
    Captain::KnowledgeNode.find_by(account_id: @account.id, node_type: node_type.to_s, source_type: nil, normalized_key: key)
  end

  def find_or_build_catalog_node(node_type, normalized_key, options, force_disambiguated: false)
    source_type = options[:source_type].to_s
    source_id = options[:source_id]
    node = Captain::KnowledgeNode.find_by(account_id: @account.id, node_type: node_type.to_s, source_type: source_type, source_id: source_id)
    node ||= adoptable_unowned_node(node_type, normalized_key, options) unless force_disambiguated
    node ||= Captain::KnowledgeNode.new(account_id: @account.id, node_type: node_type.to_s)
    node.normalized_key = catalog_normalized_key(node, normalized_key, options, force_disambiguated: force_disambiguated)
    node
  end

  def adoptable_unowned_node(node_type, normalized_key, options = {})
    legacy = Array(options[:legacy_keys]).filter_map { |k| Captain::Knowledge::Graph::Stemmer.normalize_key(k).presence }
    keys = [normalized_key, *legacy].uniq
    Captain::KnowledgeNode.where(account_id: @account.id, node_type: node_type.to_s, source_type: nil, normalized_key: keys).first
  end

  def catalog_normalized_key(node, normalized_key, options, force_disambiguated: false)
    disambiguated = disambiguated_normalized_key(normalized_key, options[:source_type].to_s, options[:source_id])
    return disambiguated if force_disambiguated

    collision_scope = Captain::KnowledgeNode.where(account_id: @account.id, node_type: node.node_type, normalized_key: normalized_key)
    collision_scope = collision_scope.where.not(id: node.id) if node.persisted?
    collision_scope.exists? ? disambiguated : normalized_key
  end

  def disambiguated_normalized_key(normalized_key, source_type, source_id)
    "#{normalized_key}##{source_type.underscore.tr('/', '_')}:#{source_id}"
  end

  def apply_node_attributes!(node, canonical_name, options)
    node.assistant_id = @assistant_id if node.new_record?
    node.visibility = :general if @visibility.to_s == 'general' || node.new_record?
    node.canonical_name = canonical_name if update_canonical_name?(node, canonical_name, options)
    assign_source_reference!(node, options[:source_type], options[:source_id])
  end

  def update_canonical_name?(node, canonical_name, options)
    return true if catalog_source?(options) || replace_identity_option?(options)
    return false if node.source_type.present?

    node.new_record? || canonical_name.length > node.canonical_name.to_s.length
  end

  def normalized_aliases(existing, incoming, canonical_name)
    (Array(existing) + Array(incoming) + [canonical_name]).map(&:to_s).map(&:squish).reject(&:blank?).uniq
  end

  def assign_source_reference!(node, source_type, source_id)
    return if source_type.blank? || source_id.blank?

    node.source_type = source_type
    node.source_id = source_id
  end

  def node_scope_for_response(response_id, source_key)
    @account.captain_knowledge_nodes.where(<<~SQL.squish, observation: [{ source_key: source_key }].to_json, rid: response_id)
      metadata -> 'source_observations' @> CAST(:observation AS jsonb)
      OR metadata -> 'evidence_response_ids' @> to_jsonb(ARRAY[CAST(:rid AS bigint)])
      OR metadata -> 'evidence_response_ids' @> to_jsonb(ARRAY[CAST(:rid AS text)])
      OR :rid = ANY(evidence_response_ids)
    SQL
  end

  def prune_node_observation!(node, response_id, source_key)
    observations = Array(node.metadata['source_observations'])
    remaining = observations.reject { |item| item['source_key'] == source_key }
    ids = node.evidence_response_ids
    legacy_ids = node[:evidence_response_ids]
    return if remaining.size == observations.size && (ids | legacy_ids).exclude?(response_id)

    ids -= [response_id]
    node[:evidence_response_ids] = legacy_ids - [response_id]
    return node.destroy! if unreferenced_node?(node, remaining, ids)

    rebuild_node_from_observations!(node, remaining, ids, refresh_aliases: remaining.any? { |item| item.key?('aliases') })
    node.save!
  end

  def unreferenced_node?(node, observations, evidence_ids)
    observations.empty? && evidence_ids.empty? && node[:evidence_response_ids].empty? &&
      node.source_type.blank? && node.source_id.nil? && !node.outgoing_edges.exists? && !node.incoming_edges.exists?
  end

  def merge_observation!(node, source_key:, canonical_name:, options:)
    meta = node.metadata.to_h.deep_dup
    kept_observations = Array(meta['source_observations']).reject { |item| item['source_key'] == source_key }
    kept_observations = scrub_replaced_identity_observations(kept_observations, canonical_name, options) if replace_identity_option?(options)
    legacy_aliases = legacy_untracked_aliases_for(node, kept_observations, catalog_source?(options))
    observations = kept_observations + [build_observation_entry(source_key, canonical_name, options)]
    ids = (Array(meta['evidence_response_ids']) + [options[:response_id]]).compact.map(&:to_i).uniq
    rebuild_node_from_observations!(node, observations, ids, refresh_aliases: true, extra_aliases: legacy_aliases)
  end

  def scrub_replaced_identity_observations(observations, canonical_name, options)
    aliases = normalized_aliases([], options[:aliases], canonical_name)
    observations.map { |obs| obs.merge('canonical_name' => canonical_name, 'aliases' => aliases) }
  end

  def legacy_untracked_aliases_for(node, kept_observations, catalog_backed)
    return [] if catalog_backed || kept_observations.any? { |item| item['replace_identity'] == true }
    return [] if kept_observations.all? { |item| item.key?('aliases') }

    node.aliases
  end

  def build_observation_entry(source_key, canonical_name, options)
    {
      'source_key' => source_key,
      'canonical_name' => canonical_name,
      'aliases' => normalized_aliases([], options[:aliases], canonical_name),
      'replace_identity' => (true if replace_identity_option?(options)),
      'response_id' => options[:response_id],
      'attributes' => options[:attributes].to_h.deep_stringify_keys.compact
    }.compact
  end

  def rebuild_node_from_observations!(node, observations, evidence_ids, refresh_aliases: false, extra_aliases: [])
    refresh_node_aliases!(node, observations, extra_aliases) if refresh_aliases
    node.search_stems = Captain::Knowledge::Graph::Stemmer.extract_stems(node.canonical_name, node.aliases)
    meta = reconciled_observation_metadata(node, observations)
    attrs = merged_observation_attributes(observations)
    attrs['available'] = false if meta['catalog_unavailable'] == true
    node.attributes_data = attrs
    node.metadata = meta.merge(
      'source_observations' => observations,
      'evidence_response_ids' => evidence_ids,
      'conflicts' => Captain::Knowledge::Graph::ConflictDetectorService.detect_for_observations(observations)
    )
  end

  def reconciled_observation_metadata(node, observations)
    meta = node.metadata.to_h
    return meta.except('catalog_unavailable') if observations.any? { |obs| obs['source_key'].to_s.start_with?('scheduling_resource_specialty:') }
    return meta.merge('catalog_unavailable' => true) if node.node_type == 'specialty' && deactivated_catalog_specialty?(node.normalized_key)

    meta
  end

  def deactivated_catalog_specialty?(normalized_key)
    matching = @account.scheduling_resources.where.not(specialty: [nil, '']).select do |res|
      Captain::Knowledge::Graph::Stemmer.normalize_key(res.specialty) == normalized_key
    end
    matching.any? && matching.none? { |res| res.active? && !res.deleted_from_scheduling? }
  end

  def refresh_node_aliases!(node, observations, extra_aliases)
    auth_obs = observations.select { |obs| obs['replace_identity'] == true }
    return apply_authoritative_identity!(node, auth_obs) if auth_obs.any?

    latest_name = observations.reverse_each.filter_map { |obs| obs['canonical_name'].presence }.first
    node.canonical_name = latest_name if node.canonical_name.blank? && latest_name.present?
    obs_aliases = observations.flat_map { |obs| Array(obs['aliases']) }
    node.aliases = normalized_aliases(extra_aliases, obs_aliases, node.canonical_name)
  end

  def apply_authoritative_identity!(node, auth_obs)
    latest_name = auth_obs.reverse_each.filter_map { |obs| obs['canonical_name'].presence }.first
    node.canonical_name = latest_name if latest_name.present?
    node.aliases = normalized_aliases([], auth_obs.flat_map { |obs| Array(obs['aliases']) }, node.canonical_name)
  end

  def merged_observation_attributes(observations)
    observations.each_with_object({}) do |obs, acc|
      obs['attributes'].to_h.each do |key, val|
        acc[key] = val unless val.nil? || (val.respond_to?(:empty?) && val.empty?)
      end
    end
  end
end

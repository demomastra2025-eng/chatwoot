# frozen_string_literal: true

class Captain::Knowledge::Graph::CatalogSyncService
  PRICE_KEYS = %w[price_kzt primary_price_kzt repeat_price_kzt].freeze

  def self.sync_account!(account)
    new(account).sync!
  end

  def self.resolve_specialist_identity(account, name_parts, resources: nil)
    Captain::Knowledge::Graph::SpecialistIdentity.resolve(account, name_parts, resources: resources)
  end

  def self.match_specialist_resource(resources, extracted_name)
    Captain::Knowledge::Graph::SpecialistIdentity.match_resource(resources, extracted_name)
  end

  def self.sanitize_attributes(attrs, resources)
    attrs = attrs.reject { |key, value| PRICE_KEYS.include?(key.to_s) && !Scheduling::Service.quoted_price(value) } if attrs.is_a?(Hash)

    Captain::Knowledge::Graph::SpecialistIdentity.sanitize_attributes(attrs, resources)
  end

  def initialize(account)
    @account = account
    @upserter = Captain::Knowledge::Graph::UpsertService.new(account: account, assistant_id: nil, visibility: :general)
  end

  def sync!
    service_nodes = sync_services
    sync_resources(service_nodes)
  end

  private

  def sync_services
    active_ids = []
    nodes = @account.scheduling_services.active.each_with_object({}) do |service, acc|
      active_ids << service.id
      node = upsert_service_node(service)
      acc[service.id] = node if node
    end
    prune_removed_catalog_nodes('Scheduling::Service', active_ids)
    nodes
  end

  def upsert_service_node(service)
    attrs = { available: true, scheduling_service_id: service.id, duration_min: service.duration_min,
              primary_price_kzt: Scheduling::Service.quoted_price(service.base_price) }.compact
    @upserter.upsert_node(
      node_type: :service, canonical_name: service.name, aliases: [service.name], attributes: attrs,
      source_key: "scheduling_service:#{service.id}", source_type: 'Scheduling::Service', source_id: service.id
    )
  end

  def sync_resources(service_nodes)
    active_ids = []
    specialty_keys_by_node = Hash.new { |hash, key| hash[key] = [] }
    @account.scheduling_resources.available_for_scheduling.includes(:service_prices).find_each do |resource|
      active_ids << resource.id
      specialist_node = upsert_resource_node(resource)
      next unless specialist_node

      sync_resource_specialty(specialist_node, resource, specialty_keys_by_node)
      sync_resource_services(specialist_node, resource, service_nodes)
    end
    prune_removed_catalog_nodes('Scheduling::Resource', active_ids)
    reconcile_specialty_nodes(specialty_keys_by_node)
  end

  def upsert_resource_node(resource)
    display_name = resource.public_display_name
    legacy_keys = resource.public_display_name_overridden? ? [resource.name] : []
    attrs = { available: true, scheduling_resource_id: resource.id, slot_duration_min: resource.slot_duration_min }.compact
    @upserter.upsert_node(
      node_type: :specialist, canonical_name: display_name, replace_identity: true, legacy_keys: legacy_keys,
      aliases: [display_name, display_name.to_s.split.first].compact.uniq, attributes: attrs,
      source_key: "scheduling_resource:#{resource.id}", source_type: 'Scheduling::Resource', source_id: resource.id
    )
  end

  def prune_removed_catalog_nodes(source_type, active_ids)
    scope = Captain::KnowledgeNode.where(account_id: @account.id, source_type: source_type)
    scope = scope.where.not(source_id: active_ids) if active_ids.any?
    scope.find_each do |node|
      @upserter.remove_catalog_source!(node)
    end
  end

  def reconcile_specialty_nodes(specialty_keys_by_node)
    Captain::KnowledgeNode.where(account_id: @account.id, node_type: 'specialty').find_each do |node|
      @upserter.reconcile_specialty_node!(node, specialty_keys_by_node[node.id])
    end
  end

  def sync_resource_specialty(specialist_node, resource, specialty_keys_by_node)
    return @upserter.prune_catalog_edges!(specialist_node, relation_type: 'has_specialty') if resource.specialty.blank?

    source_key = "scheduling_resource_specialty:#{resource.id}"
    spec_node = upsert_specialty_node(resource.specialty, source_key)
    return unless spec_node

    specialty_keys_by_node[spec_node.id] << source_key
    @upserter.prune_catalog_edges!(specialist_node, relation_type: 'has_specialty', except_target_ids: [spec_node.id])
    @upserter.upsert_edge(source_node: specialist_node, target_node: spec_node, relation_type: :has_specialty)
  end

  def upsert_specialty_node(specialty, source_key)
    @upserter.upsert_node(
      node_type: :specialty, canonical_name: specialty, aliases: [specialty],
      attributes: { available: true }, source_key: source_key
    )
  end

  def sync_resource_services(specialist_node, resource, service_nodes)
    kept_target_ids = []
    resource.service_prices.each do |sp|
      next if sp.respond_to?(:active?) && !sp.active?

      service_node = service_nodes[sp.service_id]
      next unless service_node

      kept_target_ids << service_node.id
      @upserter.upsert_edge(
        source_node: specialist_node,
        target_node: service_node,
        relation_type: :performs_service,
        properties: { price_kzt: Scheduling::Service.quoted_price(sp.price) }.compact
      )
    end
    @upserter.prune_catalog_edges!(specialist_node, relation_type: 'performs_service', except_target_ids: kept_target_ids)
  end
end

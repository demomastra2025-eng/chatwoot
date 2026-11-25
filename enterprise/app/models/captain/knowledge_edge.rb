# frozen_string_literal: true

class Captain::KnowledgeEdge < ApplicationRecord
  self.table_name = 'captain_knowledge_edges'

  RELATION_TYPES = %w[
    has_specialty
    performs_service
    located_in
    treats_symptom
    requires_preparation
    contraindicated_for
    alternative_for
  ].freeze

  belongs_to :account
  belongs_to :source_node, class_name: 'Captain::KnowledgeNode', inverse_of: :outgoing_edges
  belongs_to :target_node, class_name: 'Captain::KnowledgeNode', inverse_of: :incoming_edges
  belongs_to :evidence_response, class_name: 'Captain::AssistantResponse', optional: true
  belongs_to :evidence_document, class_name: 'Captain::Document', optional: true

  INTERNAL_PROPERTY_KEYS = %w[_catalog_backed _evidence_response_ids _source_properties].freeze

  validates :relation_type, inclusion: { in: RELATION_TYPES }

  def public_properties
    properties.to_h.except(*INTERNAL_PROPERTY_KEYS)
  end
  alias attributes_data public_properties

  def evidence_response_ids
    (Array(properties.to_h['_evidence_response_ids']) + [evidence_response_id]).compact.map(&:to_i).uniq
  end

  def catalog_backed?
    raw = properties.to_h
    return raw['_catalog_backed'] == true if raw.key?('_catalog_backed')

    persisted? && evidence_response_id.nil? && Array(raw['_evidence_response_ids']).empty?
  end
end

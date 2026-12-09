# frozen_string_literal: true

module Crm::TaskContext
  extend ActiveSupport::Concern

  included do
    belongs_to :contact, ->(task) { where(account_id: task.account_id) }, class_name: '::Contact', optional: true, inverse_of: :crm_tasks
    belongs_to :appointment, ->(task) { where(account_id: task.account_id) },
               class_name: '::Scheduling::Appointment', optional: true, inverse_of: :crm_tasks

    validate :validate_entity_links
    after_save :reset_explicit_context_kind
  end

  def context_kind=(value)
    @context_kind_explicitly_assigned = !value.nil?
    super
  end

  def reload(*)
    @context_kind_explicitly_assigned = false
    super
  end

  private

  def normalize_context_kind
    normalized = context_kind.to_s.strip.downcase.presence
    should_infer = normalized.blank? || (will_save_change_to_deal_id? && !@context_kind_explicitly_assigned && !will_save_change_to_context_kind?)
    self[:context_kind] = should_infer ? inferred_context_kind : normalized
  end

  def reset_explicit_context_kind
    @context_kind_explicitly_assigned = false
  end

  def inferred_context_kind
    deal_id.present? ? 'sales' : 'personal'
  end

  def validate_entity_links
    validate_entity_link(:contact, contact)
    validate_entity_link(:appointment, appointment)
  end

  def validate_entity_link(attribute_name, record)
    foreign_key = "#{attribute_name}_id"
    return if self[foreign_key].blank? || record&.account_id == account_id
    return if persisted? && !will_save_change_to_attribute?(foreign_key) && !will_save_change_to_account_id?

    errors.add(attribute_name, 'must belong to the current account')
  end
end

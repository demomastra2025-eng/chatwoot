module Crm::Tasks::ContextResolver
  private

  def resolve_context_kind(deal:)
    context_kind = resolved_context_kind_value(deal: deal)
    message = "must be one of: #{Crm::Task::CONTEXT_KINDS.join(', ')}"
    validation_error!('context_kind', message) unless Crm::Task::CONTEXT_KINDS.include?(context_kind)
    validation_error!('deal_id', 'is required for sales tasks') if context_kind == 'sales' && deal.blank?

    context_kind
  end

  def resolved_context_kind_value(deal:)
    return params[:context_kind].to_s.strip.downcase if params.key?(:context_kind)
    return inferred_context_kind(deal) if task.new_record? || (params.key?(:deal_id) && deal.present?)

    task.context_kind.presence || inferred_context_kind(deal)
  end

  def inferred_context_kind(deal)
    deal.present? ? 'sales' : 'personal'
  end
end

class Crm::Pipelines::UpdateService
  def initialize(pipeline:, attributes:, stage_draft: nil, auto_create_stage_id: nil, pipeline_order: nil)
    @pipeline = pipeline
    @attributes = attributes.to_h.deep_symbolize_keys
    @stage_draft = stage_draft
    @auto_create_stage_id = auto_create_stage_id
    @pipeline_order = pipeline_order
    @stage_id_map = {}
  end

  def perform
    ApplicationRecord.transaction do
      # Match pipeline default updates: account first, then all pipelines in id ASC order, then stages.
      account.lock!('FOR NO KEY UPDATE')
      account.crm_pipelines.order(:id).lock('FOR NO KEY UPDATE').load
      pipeline.reload
      apply_updates!
    end
    pipeline.reload
  end

  private

  attr_reader :pipeline, :attributes, :stage_draft, :auto_create_stage_id, :pipeline_order, :stage_id_map

  def account = pipeline.account

  def apply_updates!
    was_default = pipeline.active? && pipeline.default?
    apply_stage_draft!
    set_auto_create_stage!
    pipeline.update!(resolved_attributes)
    persist_pipeline_order! unless pipeline_order.nil?
    promote_default_pipeline! if was_default && (!pipeline.active? || !pipeline.default?)
  end

  def apply_stage_draft!
    return if stage_draft.nil?

    service = Crm::Stages::BatchUpdateService.new(pipeline: pipeline, attributes: stage_draft)
    service.perform
    @stage_id_map = service.stage_id_map
  end

  def resolved_attributes
    return attributes unless attributes.key?(:appointment_automation)

    previous = pipeline.appointment_automation.to_h.deep_stringify_keys
    config = previous.merge(attributes[:appointment_automation].to_h.deep_stringify_keys)
    config['rules'] = resolved_automation_rules(config['rules']) if rewrite_automation_rules?(config, previous)
    attributes.merge(appointment_automation: config)
  end

  def rewrite_automation_rules?(config, previous) = config['rules'].is_a?(Array) && (config['rules'] != previous['rules'] || stage_id_map.present?)

  def resolved_automation_rules(rules)
    rules.map { |rule| rule.is_a?(Hash) && rule['stage_id'].present? ? rule.merge('stage_id' => resolve_stage_reference!(rule['stage_id'])) : rule }
  end

  def set_auto_create_stage!
    return if auto_create_stage_id.blank?

    pipeline.stages.reorder(:id).lock.load
    stage = pipeline.stages.active.find_by(id: resolve_stage_reference!(auto_create_stage_id), outcome: 'open')
    raise_crm_error!('INVALID_AUTO_CREATE_STAGE', 'Auto-created deals require an active open stage from the selected pipeline.') unless stage

    stage.update!(default: true)
  end

  def resolve_stage_reference!(value)
    return stage_id_map.fetch(value) if stage_id_map.key?(value)
    return value.to_i if value.to_s.match?(/\A\d+\z/)

    raise_crm_error!('INVALID_STAGE_REFERENCE', 'Select a stage ID or a new stage client ID from this draft.')
  end

  def promote_default_pipeline! = account.crm_pipelines.active.ordered.first&.update!(default: true)

  def persist_pipeline_order!
    records = account.crm_pipelines.active.order(:id).to_a
    ids = normalized_pipeline_order_ids
    unless valid_pipeline_order?(ids, records)
      raise_crm_error!('INVALID_PIPELINE_ORDER', 'Pipeline order must contain every active pipeline in this account exactly once.')
    end

    by_id = records.index_by(&:id)
    ids.each_with_index { |id, index| by_id.fetch(id).update!(position: (index + 1) * 10) }
  end

  def normalized_pipeline_order_ids = Array(pipeline_order).map { |id| id.to_i if id.to_s.match?(/\A[1-9]\d*\z/) }

  def valid_pipeline_order?(ids, records)
    pipeline_order.is_a?(Array) && ids.none?(&:nil?) && ids.length == records.length && ids.sort == records.map(&:id).sort
  end

  def raise_crm_error!(code, message) = raise(Crm::Error.new(code: code, message: message, status: :unprocessable_content))
end

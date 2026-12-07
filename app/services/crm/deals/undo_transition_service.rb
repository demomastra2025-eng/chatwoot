class Crm::Deals::UndoTransitionService
  WINDOW = 30.minutes

  def initialize(account:, deal:, actor:, params: {})
    @account = account
    @deal = deal
    @actor = actor
    @params = params
  end

  def perform
    Crm::Deals::StageTransition.with_locked_deal(@account, @deal, -> { undo_target_stage_ids }) do |locked|
      source_event = find_source_event
      ensure_target_stage_locked!(locked, source_event.before_data['stage_id'].to_i)
      transition_params = transition_params_for(source_event)
      receipt = find_undo_receipt(transition_params)
      next receipt if receipt.present?

      validate_latest_source_event!(source_event)
      validate_source_event!(source_event)
      Crm::Deals::TransitionService.new(account: @account, deal: @deal, actor: @actor, params: transition_params).perform
    end
  end

  private

  def ensure_target_stage_locked!(locked, target_id)
    return unless target_id.positive? && locked.exclude?(target_id) && @account.crm_stages.exists?(id: target_id)

    raise Crm::Deals::StageTransition::StageLockMismatch
  end

  def source_events_scope = @deal.events.where(event_type: 'deal_stage_changed').where.not("meta->>'command_type' = ?", 'undo_transition')
  def find_source_event = @params[:event_id].present? ? source_events_scope.find(@params[:event_id]) : source_events_scope.ordered.first!
  def canonical_undo_reason(params, stage) = params[:transition_reason].present? ? stage.canonical_transition_reason(params[:transition_reason]) : nil
  def validate_latest_source_event!(event) = (raise_not_undoable! unless source_events_scope.ordered.first&.id == event.id)

  def validate_source_event!(event)
    raise_not_undoable! unless event.created_at >= WINDOW.ago && event.after_data['stage_id'].to_i == @deal.stage_id
  end

  def undo_target_stage_ids
    event = @params[:event_id].present? ? source_events_scope.find_by(id: @params[:event_id]) : source_events_scope.ordered.first
    [event&.before_data&.dig('stage_id')&.to_i].compact.select(&:positive?)
  end

  def transition_params_for(source_event)
    { stage_id: source_event.before_data['stage_id'], lock_version: @params[:lock_version], idempotency_key: @params[:idempotency_key],
      transition_reason: @params[:transition_reason], command_type: 'undo_transition', causation_id: source_event.correlation_id }.compact
  end

  def find_undo_receipt(transition_params)
    return if transition_params[:idempotency_key].blank?
    return if (event = @deal.events.find_by(command_key: transition_params[:idempotency_key])).blank?

    target_stage = @account.crm_stages.find(transition_params[:stage_id])
    return @deal.reload if matching_undo_receipt?(event, transition_params, target_stage)

    raise_idempotency_key_reused!(transition_params)
  end

  def matching_undo_receipt?(event, transition_params, target_stage)
    fp = Crm::Deals::TransitionService.fingerprint_for(
      params: transition_params, target_stage_id: target_stage.id, position: nil,
      transition_reason: canonical_undo_reason(transition_params, target_stage)
    )
    event.meta['command_type'] == 'undo_transition' && event.meta['command_fingerprint'] == fp
  end

  def raise_idempotency_key_reused!(transition_params)
    raise Crm::Error.new(code: 'IDEMPOTENCY_KEY_REUSED', message: 'Idempotency key was already used with different command parameters',
                         status: :conflict, details: { idempotency_key: transition_params[:idempotency_key] })
  end

  def raise_not_undoable!
    raise Crm::Error.new(
      code: 'DEAL_TRANSITION_NOT_UNDOABLE', message: 'The transition is no longer the current recent transition', status: :conflict
    )
  end
end

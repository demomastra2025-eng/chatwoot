class Crm::Appointments::AutomationService
  def initialize(deal:, now: Time.current)
    @deal = deal
    @now = now
  end

  def perform
    Crm::TaskCatalogs::Provisioner.new(account: deal.account).perform if deal.account.feature_enabled?('crm_tasks')
    Crm::Deals::StageTransition.with_locked_deal(deal.account, deal, -> { automation_target_stage_ids }) do |locked|
      Crm::Appointments::DeliveryPolicy.with(deal) { evaluate_current_state!(locked) }
    end
    deal
  end

  private

  attr_reader :deal, :now

  def evaluate_current_state!(locked)
    config = Crm::Appointments::Configuration.for(deal.pipeline)
    return clear_due_check! unless enabled?(config)

    facts = Crm::Appointments::Facts.new(deal: deal, now: now)
    return save_check!(deal.appointment_automation_state.to_h, facts.next_check_at) if already_evaluated?(facts.fingerprint)

    apply_matching_rule!(config, facts, locked)
  rescue Crm::Error => e
    record_evaluation_error!(e)
  end

  def already_evaluated?(fingerprint)
    state = deal.appointment_automation_state.to_h
    state['manual_fingerprint'] == fingerprint || state['evaluated_fingerprint'] == fingerprint
  end

  def apply_matching_rule!(config, facts, locked)
    rule = config['rules'].find { |candidate| matching_rule?(candidate, facts) }
    transition!(rule, facts.fingerprint, locked) if rule && rule['stage_id'].to_i != deal.stage_id
    state = deal.appointment_automation_state.to_h.except('last_error')
                .merge('evaluated_fingerprint' => facts.fingerprint, 'evaluated_at' => now.iso8601(6))
    save_check!(state, deal.closed? ? nil : facts.next_check_at)
  end

  def matching_rule?(candidate, facts)
    stage = deal.pipeline.stages.active.find_by(id: candidate['stage_id'])
    stage && facts.rule_matches?(candidate) && (!stage.outcome_won? || facts.success?)
  end

  def record_evaluation_error!(error)
    state = deal.appointment_automation_state.to_h.merge('last_error' => error.code, 'evaluated_at' => now.iso8601(6))
    save_check!(state, 1.hour.from_now)
    Rails.logger.warn("CRM appointment stage skipped: account_id=#{deal.account_id} deal_id=#{deal.id} code=#{error.code}")
  end

  def enabled?(config)
    config['enabled'] && deal.account.feature_enabled?('crm_deals') && deal.pipeline.active? && !deal.closed? &&
      deal.archived_at.blank? && deal.stage.outcome_open? && deal.appointment_automation_state.to_h['paused_at'].blank?
  end

  def clear_due_check! = (deal.update!(appointment_automation_next_check_at: nil) unless deal.appointment_automation_next_check_at.nil?)

  def save_check!(state, next_check)
    return if deal.appointment_automation_state == state && deal.appointment_automation_next_check_at == next_check

    deal.update!(appointment_automation_state: state, appointment_automation_next_check_at: next_check)
  end

  def automation_target_stage_ids
    pipeline = deal.account.crm_pipelines.find_by(id: deal.account.crm_deals.where(id: deal.id).pick(:pipeline_id) || deal.pipeline_id)
    pipeline ? Array(Crm::Appointments::Configuration.for(pipeline)['rules']).map { |r| r['stage_id'].to_i }.select(&:positive?) : []
  end

  def transition!(rule, fingerprint, locked)
    raise Crm::Deals::StageTransition::StageLockMismatch if locked.exclude?(rule['stage_id'].to_i)

    Crm::Deals::StageCommandService.new(
      account: deal.account, deal: deal, actor: nil, catalogs_provisioned: deal.account.feature_enabled?('crm_tasks'),
      params: {
        stage_id: rule['stage_id'], lock_version: deal.lock_version, closing_reasons: rule['closing_reasons'],
        idempotency_key: "appointment_stage:#{fingerprint}:#{deal.lock_version}:#{rule['stage_id']}", appointment_automation: true
      }
    ).perform
  end
end

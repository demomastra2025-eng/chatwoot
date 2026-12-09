class Crm::Deals::StageTransition
  Context = Data.define(:account, :actor, :correlation_id, :deal, :params, :requested_position, :target_stage)
  MAX_LOCK_ATTEMPTS = 5
  StageLockMismatch = Class.new(StandardError)

  def self.with_contact_link_lock(account, contact_id)
    ApplicationRecord.transaction do
      conn = ActiveRecord::Base.connection
      key = Digest::SHA256.digest("crm-contact-link:#{account.id}:#{contact_id}").unpack1('q>')
      conn.execute("SELECT pg_advisory_xact_lock(#{conn.quote(key)})")
      yield
    end
  end

  def self.lock_stages!(account, *stage_ids)
    ids = stage_ids.flatten.compact.uniq.sort
    ids.empty? ? [] : account.crm_stages.where(id: ids).reorder(:id).lock.pluck(:id)
  end

  def self.with_locked_deal(account, deal, *extra_stage_ids, &)
    attempts = 0
    loop do
      extra = extra_stage_ids.flat_map { |entry| entry.respond_to?(:call) ? entry.call : entry }.compact
      return run_locked_deal_tx(account, deal, extra, &)
    rescue StageLockMismatch
      raise ActiveRecord::StaleObjectError.new(deal, 'lock') if (attempts += 1) >= MAX_LOCK_ATTEMPTS
    end
  end

  def self.run_locked_deal_tx(account, deal, extra_stage_ids)
    ApplicationRecord.transaction(requires_new: ActiveRecord::Base.connection.open_transactions.positive?) do
      locked = lock_stages!(account, account.crm_deals.where(id: deal.id).pick(:stage_id) || deal.stage_id, *extra_stage_ids)
      deal.lock!
      raise StageLockMismatch unless locked.include?(deal.stage_id)

      yield locked
    end
  end

  def initialize(context)
    @context = context
  end

  def perform(closing_reasons)
    self.class.lock_stages!(account, deal.stage_id, target_stage.id)
    previous = previous_stage_state
    assign_stage!(closing_reasons)
    update_stage_visit!(previous[:stage_id])
    reposition_deal!(previous[:stage_id])
    record_event!(previous)
    deal.reload
  end

  private

  attr_reader :context

  delegate :account, :actor, :correlation_id, :deal, :params, :requested_position, :target_stage, to: :context

  def previous_stage_state = { stage_id: deal.stage_id, pipeline_id: deal.pipeline_id, closing_reasons: deal.closing_reasons }

  def assign_stage!(closing_reasons)
    deal.assign_attributes(
      stage: target_stage,
      pipeline: target_stage.pipeline,
      position: requested_position.presence || deal.position,
      closed_at: target_stage.outcome_open? ? nil : Time.zone.now,
      closing_reasons: closing_reasons
    )
    clear_waiting_state unless target_stage.outcome_open?
    if Crm::Appointments::AutomationState.explicit_actor?(actor) && params[:appointment_automation] != true
      Crm::Appointments::AutomationState.manual_change!(deal)
    end
    deal.save!
  end

  def update_stage_visit!(from_id) = ::Crm::StageVisits::Tracker.transition!(deal: deal, from_stage_id: from_id, correlation_id: correlation_id)

  def reposition_deal!(from_stage_id)
    return place_in_target_stage! if from_stage_id == target_stage.id

    [from_stage_id, target_stage.id].sort.each do |stage_id|
      stage_id == from_stage_id ? normalize_source_stage!(from_stage_id) : place_in_target_stage!
    end
  end

  def place_in_target_stage!
    ::Crm::BoardPositioner.place!(scope: account.crm_deals.kept.where(stage_id: target_stage.id), record: deal, target_position: requested_position)
  end

  def normalize_source_stage!(from_stage_id) = ::Crm::BoardPositioner.normalize!(scope: account.crm_deals.kept.where(stage_id: from_stage_id))

  def record_event!(previous)
    ::Crm::Events::Writer.record!(
      account: account,
      eventable: deal,
      actor: actor,
      event_type: 'deal_stage_changed',
      correlation_id: correlation_id,
      causation_id: params[:causation_id],
      command_key: params[:idempotency_key],
      meta: event_meta(previous),
      before_data: previous,
      after_data: current_stage_state
    )
  end

  def event_meta(previous)
    {
      command_type: params[:command_type].presence || 'transition',
      command_fingerprint: command_fingerprint,
      from_stage_id: previous[:stage_id],
      to_stage_id: target_stage.id,
      from_pipeline_id: previous[:pipeline_id],
      to_pipeline_id: target_stage.pipeline_id,
      from_closing_reasons: previous[:closing_reasons],
      closing_reasons: deal.closing_reasons,
      stage_rule_override: params[:stage_rule_override],
      appointment_automation: params[:appointment_automation]
    }.compact
  end

  def current_stage_state = { stage_id: target_stage.id, pipeline_id: target_stage.pipeline_id, closing_reasons: deal.closing_reasons }
  def command_fingerprint = params.fetch(:command_fingerprint)
  def clear_waiting_state = deal.assign_attributes(waiting_until: nil, waiting_reason: nil, waiting_started_at: nil, waiting_set_by: nil)
end

class Crm::Appointments::LinkService
  RESULT_ATTRIBUTE = 'crm_link_result'.freeze
  OPTIONAL_SELECTION_ERRORS = %w[CRM_DEAL_SELECTION_REQUIRED CRM_PIPELINE_NO_OPEN_STAGE].freeze

  def initialize(appointment:, params: {}, actor: nil, newly_imported: false)
    @appointment = appointment
    @params = params.to_h.deep_symbolize_keys
    @actor = actor
    @newly_imported = newly_imported
  end

  def perform
    return appointment.crm_deal if appointment.crm_deal_id.present?
    return unless appointment.new_record? || newly_imported
    return unless account.feature_enabled?('crm_deals')
    return unless appointment.contact && appointment.contact.account_id == account.id

    Crm::Deals::StageTransition.with_contact_link_lock(account, appointment.contact_id) { link_with_savepoint }
  end

  private

  attr_reader :appointment, :params, :actor, :newly_imported

  def account = appointment.account

  def link_with_savepoint
    # A CRM validation failure rolls back its own deal/contact/event writes,
    # while leaving the surrounding appointment transaction usable.
    ApplicationRecord.transaction(requires_new: true) { resolve_and_link! }
  rescue Crm::Error, ActiveRecord::RecordInvalid => e
    record_unlinked_result!(e)
  rescue Scheduling::Error => e
    raise unless e.code.in?(OPTIONAL_SELECTION_ERRORS)

    record_unlinked_result!(e)
  end

  def resolve_and_link!
    @created_deal = false
    deal = resolve_deal
    return unless deal
    return assign_deal!(deal) if @created_deal

    bootstrap_split_defaults!(deal)
    Crm::Deals::StageTransition.with_locked_deal(account, deal, -> { split_stage_id(deal) }) do |locked|
      assign_deal!(split_target_deal(deal, locked))
    end
  end

  def assign_deal!(target)
    appointment.crm_deal = target
    appointment.custom_attributes = appointment.custom_attributes.to_h.except(RESULT_ATTRIBUTE)
    target
  end

  def resolve_deal
    return explicit_deal! if params[:crm_deal_id].present?
    return create_deal!(account.crm_pipelines.active.find(params[:crm_pipeline_id])) if params[:crm_deal_selection] == 'create'
    return explicit_pipeline_deal if params[:crm_pipeline_id].present?

    newly_imported || appointment.conversation.blank? ? direct_source_deal : dialog_deal
  end

  def explicit_deal!
    candidates.find_by(id: params[:crm_deal_id]) ||
      raise_scheduling_error!('CRM_DEAL_CONTACT_MISMATCH', 'Select an active deal for the communication contact')
  end

  def candidates = Crm::Appointments::CandidateScope.resolve(account: account, contact: appointment.contact, pipeline_id: params[:crm_pipeline_id])

  def explicit_pipeline_deal
    pipeline = account.crm_pipelines.active.find(params[:crm_pipeline_id])
    matches = candidates.order(:id).limit(2).to_a
    return matches.first if matches.one?

    require_selection! if matches.many?
    create_deal!(pipeline) if Crm::Appointments::Configuration.for(pipeline)['auto_create_deals'] == true
  end

  def dialog_deal
    matches = candidates.order(:id).limit(2).to_a
    return matches.first if matches.one?

    require_selection! if matches.many?
    direct_source_deal
  end

  def direct_source_deal
    key = newly_imported ? 'auto_create_from_medelement' : 'auto_create_from_calendar'
    pipeline = auto_create_pipeline(key)
    return unless pipeline && prospective?(pipeline, key)

    resolve_direct_source_deal(pipeline)
  end

  def resolve_direct_source_deal(pipeline)
    matches = Crm::Appointments::CandidateScope.resolve(account: account, contact: appointment.contact, pipeline_id: pipeline.id)
                                               .order(:id).limit(2).to_a
    return create_deal!(pipeline) if Crm::Appointments::Configuration.for(pipeline)['cardinality'] == 'appointment' || matches.empty?
    return matches.first if matches.one?

    # A provider import has no interactive chooser. Keep the new reception separate when requests are ambiguous.
    newly_imported ? create_deal!(pipeline) : require_selection!
  end

  def auto_create_pipeline(key)
    account.crm_pipelines.active.where("appointment_automation ->> ? = 'true'", key).ordered
           .detect { |c| Crm::Appointments::Configuration.for(c)['auto_create_deals'] == true }
  end

  def prospective?(pipeline, key)
    enabled_at = Time.iso8601(pipeline.appointment_automation.fetch("#{key}_enabled_at"))
    return true unless newly_imported

    source_created = Crm::Appointments::SourceCreationTime.for(appointment)
    source_created.present? && source_created >= enabled_at && appointment.created_at >= enabled_at
  rescue ArgumentError, KeyError
    false
  end

  def bootstrap_split_defaults!(deal)
    ::Crm::Bootstrap::AccountService.new(account: account).perform if account.feature_enabled?('crm_deals') && split_config?(deal.pipeline)
  end

  def split_target_deal(deal, locked)
    return deal unless split_config?(deal.pipeline) && deal.appointments.exists?

    stage = open_stage_for(deal.pipeline)
    raise Crm::Deals::StageTransition::StageLockMismatch if stage && locked.exclude?(stage.id)

    create_deal!(deal.pipeline, source_deal: deal, stage: stage, defaults_bootstrapped: true)
  end

  def split_stage_id(deal)
    pipeline = account.crm_pipelines.find_by(id: account.crm_deals.where(id: deal.id).pick(:pipeline_id) || deal.pipeline_id)
    open_stage_for(pipeline)&.id if pipeline && split_config?(pipeline)
  end

  def split_config?(pipeline) = Crm::Appointments::Configuration.for(pipeline).values_at('auto_create_deals', 'cardinality') == [true, 'appointment']
  def open_stage_for(pipeline) = (s = pipeline.stages.active.where(outcome: 'open')).find_by(default: true) || s.ordered.first

  def create_deal!(pipeline, source_deal: nil, stage: open_stage_for(pipeline), defaults_bootstrapped: false)
    raise_scheduling_error!('CRM_PIPELINE_NO_OPEN_STAGE', 'Select a pipeline with an active open stage') unless stage

    key = "appointment_deal:#{appointment.id || appointment.idempotency_key.presence || SecureRandom.uuid}:pipeline:#{pipeline.id}"
    existing = account.crm_deals.find_by(idempotency_key: key)
    return existing if existing

    @created_deal = true
    Crm::Deals::UpsertService.new(
      account: account, actor: (actor if actor.is_a?(User)), defaults_bootstrapped: defaults_bootstrapped,
      params: deal_params(pipeline, stage, source_deal, key)
    ).perform
  end

  def deal_params(pipeline, stage, source_deal, key)
    {
      pipeline_id: pipeline.id, stage_id: stage.id,
      title: source_deal&.title.presence || appointment.contact.name.presence || appointment.client_name,
      contact_ids: [appointment.contact_id, appointment.patient_contact_id].compact.uniq, primary_contact_id: appointment.contact_id,
      originating_conversation_id: appointment.conversation_id || source_deal&.originating_conversation_id,
      originating_communication_thread_id: source_deal&.originating_communication_thread_id, idempotency_key: key
    }
  end

  def require_selection! = raise_scheduling_error!('CRM_DEAL_SELECTION_REQUIRED', 'Choose a deal or create a new deal for this appointment')
  def raise_scheduling_error!(code, message) = raise(Scheduling::Error.new(code: code, message: message, status: :unprocessable_content))

  def record_unlinked_result!(error)
    code = error.respond_to?(:code) ? error.code : 'CRM_DEAL_VALIDATION_ERROR'
    details = error.is_a?(ActiveRecord::RecordInvalid) ? error.record.errors.to_hash : error.details
    appointment.custom_attributes = appointment.custom_attributes.to_h.merge(
      RESULT_ATTRIBUTE => {
        'status' => 'not_linked', 'code' => code,
        'message' => 'The appointment was saved without a CRM deal. Review the deal requirements or select an existing deal.',
        'details' => details
      }.compact
    )
    Rails.logger.info("Appointment CRM link skipped: account_id=#{account.id} appointment_id=#{appointment.id} code=#{code}")
    nil
  end
end

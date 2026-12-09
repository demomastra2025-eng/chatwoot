class Crm::Deals::AutoCreateFromChannelContactService
  AUTO_IDEMPOTENCY_KEY_PREFIX = 'auto_channel_contact'.freeze

  pattr_initialize [:contact_inbox!, { conversation: nil, message: nil }]

  def perform
    return [] unless eligible_context?

    Crm::Deals::StageTransition.with_contact_link_lock(account, contact.id) do
      next [] if (pipelines = auto_create_pipelines.to_a).empty?

      Crm::Bootstrap::AccountService.new(account: account).perform
      stages = pipelines.index_with { |pipeline| default_stage_for(pipeline) }
      Crm::Deals::StageTransition.lock_stages!(account, stages.values.compact.map(&:id))
      pipelines.filter_map { |pipeline| create_deal_for_pipeline(pipeline, stages[pipeline]) }
    end
  end

  private

  def eligible_context?
    account.feature_enabled?('crm_deals') && contact.present? && contact.account_id == account.id &&
      valid_conversation? && valid_message?
  end

  def valid_conversation? = !conversation || (conversation.account_id == account.id && conversation.contact_id == contact.id)
  def account = (@account ||= contact_inbox.inbox.account)

  def valid_message?
    message.blank? || (message.incoming? && !message.private? && message.account_id == account.id && message.conversation_id == conversation&.id)
  end

  def contact = (@contact ||= contact_inbox.contact)

  def auto_create_pipelines
    lead_form_pipeline ? [lead_form_pipeline] : account.crm_pipelines.active.where(auto_create_deal_on_channel_contact: true).ordered
  end

  def lead_form
    return @lead_form if defined?(@lead_form)

    id = [message, conversation].compact.filter_map { |r| r.additional_attributes&.dig('lead_form_id') }.first
    @lead_form = id.present? ? account.lead_forms.find_by(id: id) : nil
  end

  def lead_form_pipeline
    @lead_form_pipeline = lead_form&.target_pipeline.then { |pl| pl if pl&.active? } unless defined?(@lead_form_pipeline)
    @lead_form_pipeline
  end

  def create_deal_for_pipeline(pipeline, stage = default_stage_for(pipeline))
    return if processed_event?(pipeline)

    ApplicationRecord.transaction(requires_new: true) do
      deal = create_when_no_active_deal(pipeline, stage)
      record_processed_event!(pipeline)
      deal
    end
  rescue ActiveRecord::RecordNotUnique
    raise unless account.crm_deals.exists?(idempotency_key: idempotency_key_for(pipeline))

    nil
  rescue ActiveRecord::RecordInvalid
    nil
  rescue ::Crm::Error => e
    # Inbound delivery has already committed. A required field can skip CRM creation; logs carry only codes and ids.
    log_skipped_deal(pipeline, e)
    nil
  end

  def create_when_no_active_deal(pipeline, stage)
    return if existing_deal_for_pipeline?(pipeline) || superseded_message?(pipeline) || stage.blank?

    ::Crm::Deals::UpsertService.new(
      account: account, params: deal_params(pipeline: pipeline, stage: stage), actor: nil, defaults_bootstrapped: true
    ).perform
  end

  def processed_event?(pipeline)
    return false if message.blank?

    account.crm_events.exists?(eventable: contact, event_type: 'channel_contact_checked', command_key: idempotency_key_for(pipeline))
  end

  def record_processed_event!(pipeline)
    return if message.blank?

    Crm::Events::Writer.record!(
      account: account, eventable: contact, actor: nil, event_type: 'channel_contact_checked',
      command_key: idempotency_key_for(pipeline), meta: { pipeline_id: pipeline.id, message_id: message.id }
    )
  end

  def log_skipped_deal(pipeline, error)
    Rails.logger.warn(
      "Crm auto-create deal skipped: account_id=#{account.id} pipeline_id=#{pipeline.id} " \
      "error=#{error.class.name} code=#{error.code}"
    )
  end

  def existing_deal_for_pipeline?(pipeline)
    account.crm_deals.kept.where(closed_at: nil, pipeline_id: pipeline.id).joins(:deal_contacts, :stage)
           .exists?(crm_deal_contacts: { contact_id: contact.id, primary: true }, crm_stages: { outcome: 'open' })
  end

  def superseded_message?(pipeline)
    return false if message.blank?

    account.crm_deals.joins(:deal_contacts).where(pipeline_id: pipeline.id, crm_deal_contacts: { contact_id: contact.id, primary: true })
           .exists?(['crm_deals.closed_at >= :event_at OR crm_deals.archived_at >= :event_at', { event_at: message.created_at }])
  end

  def default_stage_for(pipeline)
    if lead_form_pipeline&.id == pipeline.id && lead_form&.stage_id.present?
      explicit_stage = pipeline.stages.active.where(outcome: 'open').find_by(id: lead_form.stage_id)
      return explicit_stage if explicit_stage.present?
    end

    pipeline.stages.active.where(outcome: 'open').find_by(default: true) ||
      pipeline.stages.active.where(outcome: 'open').ordered.first
  end

  def deal_params(pipeline:, stage:)
    { pipeline_id: pipeline.id, stage_id: stage.id, contact_ids: [contact.id], primary_contact_id: contact.id,
      title: deal_title, idempotency_key: idempotency_key_for(pipeline), originating_conversation_id: conversation&.id }.compact
  end

  def deal_title = contact.name.presence || contact.email.presence || contact.phone_number.presence || "Contact ##{contact.id}"

  def idempotency_key_for(pipeline)
    return "#{AUTO_IDEMPOTENCY_KEY_PREFIX}:pipeline:#{pipeline.id}:message:#{message.id}" if message.present?

    @invocation_key ||= SecureRandom.uuid
    "#{AUTO_IDEMPOTENCY_KEY_PREFIX}:pipeline:#{pipeline.id}:invocation:#{@invocation_key}"
  end
end

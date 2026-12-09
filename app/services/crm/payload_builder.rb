# rubocop:disable Metrics/ModuleLength
module Crm::PayloadBuilder
  module_function

  def pipeline(pipeline, include_stages: true, include_inactive_stages: true)
    deal_counts_by_stage_id = pipeline.deals.kept.group(:stage_id).count
    dialog_deal_counts_by_stage_id = pipeline_dialog_deal_counts_by_stage_id(pipeline)

    pipeline_attributes(pipeline).merge(
      deal_count: deal_counts_by_stage_id.values.sum,
      dialog_deal_count: dialog_deal_counts_by_stage_id.values.sum,
      stages: pipeline_stages_payload(
        pipeline,
        include_stages: include_stages,
        include_inactive_stages: include_inactive_stages,
        deal_counts_by_stage_id: deal_counts_by_stage_id,
        dialog_deal_counts_by_stage_id: dialog_deal_counts_by_stage_id
      )
    ).compact
  end

  def stage(stage, deal_count: nil, dialog_deal_count: nil)
    stage_attributes(stage).tap do |payload|
      payload[:deal_count] = deal_count unless deal_count.nil?
      payload[:dialog_deal_count] = dialog_deal_count unless dialog_deal_count.nil?
    end
  end

  def pipeline_attributes(pipeline)
    {
      id: pipeline.id,
      account_id: pipeline.account_id,
      name: pipeline.name,
      code: pipeline.code,
      position: pipeline.position,
      active: pipeline.active,
      default: pipeline.default,
      auto_create_deal_on_channel_contact: pipeline.auto_create_deal_on_channel_contact,
      appointment_automation: Crm::Appointments::Configuration.for(pipeline),
      restrict_stage_skipping: pipeline.restrict_stage_skipping,
      restrict_backward_move: pipeline.restrict_backward_move,
      allow_stage_rule_override: pipeline.allow_stage_rule_override,
      created_at: pipeline.created_at&.iso8601,
      updated_at: pipeline.updated_at&.iso8601
    }
  end

  def stage_attributes(stage)
    stage_attributes_without_requirements(stage).merge(field_requirements: field_requirements(stage))
  end

  def stage_attributes_without_requirements(stage)
    stage_identity_attributes(stage)
      .merge(stage_reason_attributes(stage))
      .merge(stage_state_attributes(stage))
  end

  def stage_identity_attributes(stage)
    {
      id: stage.id,
      account_id: stage.account_id,
      pipeline_id: stage.pipeline_id,
      name: stage.name,
      code: stage.code,
      color: stage.color,
      position: stage.position,
      outcome: stage.outcome,
      system: stage.system_stage?,
      position_locked: stage.position_locked?
    }
  end

  def stage_reason_attributes(stage)
    {
      closing_reason_options: stage.outcome_lost? ? stage.closing_reason_options : [],
      closing_reason_required: stage.outcome_lost? && stage.closing_reason_required,
      transition_reason_options: [],
      transition_reason_required: false
    }
  end

  def stage_state_attributes(stage)
    {
      active: stage.active,
      default: stage.default,
      created_at: stage.created_at&.iso8601,
      updated_at: stage.updated_at&.iso8601
    }
  end

  def field_requirements(stage)
    stage.field_requirements.map do |requirement|
      {
        id: requirement.id,
        field_key: requirement.field_key,
        required: requirement.required,
        validation: requirement.validation,
        role_exemptions: requirement.role_exemptions
      }
    end
  end

  def task_status(task_status)
    {
      id: task_status.id,
      account_id: task_status.account_id,
      name: task_status.name,
      code: task_status.code,
      color: task_status.color,
      position: task_status.position,
      category: task_status.category,
      active: task_status.active,
      default: task_status.default,
      created_at: task_status.created_at&.iso8601,
      updated_at: task_status.updated_at&.iso8601
    }
  end

  def task_type(task_type)
    task_type_summary(task_type).merge(
      outcomes: task_type.outcomes.map { |outcome| task_outcome(outcome) },
      created_at: task_type.created_at&.iso8601,
      updated_at: task_type.updated_at&.iso8601
    )
  end

  def task_type_summary(task_type)
    return if task_type.blank?

    {
      id: task_type.id,
      account_id: task_type.account_id,
      name: task_type.name,
      code: task_type.code,
      icon: task_type.icon,
      color: task_type.color,
      position: task_type.position,
      active: task_type.active,
      default: task_type.default
    }
  end

  def task_outcome(task_outcome)
    {
      id: task_outcome.id,
      account_id: task_outcome.account_id,
      task_type_id: task_outcome.task_type_id,
      name: task_outcome.name,
      code: task_outcome.code,
      position: task_outcome.position,
      active: task_outcome.active,
      default: task_outcome.default,
      requires_note: task_outcome.requires_note,
      created_at: task_outcome.created_at&.iso8601,
      updated_at: task_outcome.updated_at&.iso8601
    }
  end

  def field_definition(field_definition)
    {
      id: field_definition.id,
      account_id: field_definition.account_id,
      entity_kind: field_definition.entity_kind,
      key: field_definition.key,
      label: field_definition.label,
      description: field_definition.description,
      field_type: field_definition.field_type,
      required: field_definition.required,
      active: field_definition.active,
      system: field_definition.system?,
      position: field_definition.position,
      default_value: field_definition.default_value,
      options: field_definition.options,
      rules: field_definition.rules,
      created_at: field_definition.created_at&.iso8601,
      updated_at: field_definition.updated_at&.iso8601
    }
  end

  # rubocop:disable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/MethodLength, Metrics/PerceivedComplexity
  def deal(deal, catalog_snapshot: nil)
    primary_contact =
      deal.deal_contacts.detect(&:primary?)&.contact || deal.deal_contacts.first&.contact
    dialog_context = compact_dialog_context(deal)

    {
      id: deal.id,
      account_id: deal.account_id,
      pipeline_id: deal.pipeline_id,
      stage_id: deal.stage_id,
      owner_id: deal.owner_id,
      creator_id: deal.creator_id,
      team_id: deal.team_id,
      company_id: deal.company_id,
      originating_conversation_id: deal.originating_conversation_id,
      originating_conversation_display_id: deal.originating_conversation&.display_id,
      originating_communication_thread_id: deal.originating_communication_thread_id,
      originating_communication_thread_display_id: deal.originating_communication_thread&.display_id,
      dialog_id: dialog_context&.fetch(:id, nil),
      dialog_display_id: dialog_context&.fetch(:display_id, nil),
      dialog_kind: dialog_context&.fetch(:kind, nil),
      dialog_status: dialog_context&.fetch(:status, nil),
      title: deal.title,
      description: deal.description,
      amount: amount_for(deal),
      amount_minor: deal.amount_minor,
      currency: deal.currency,
      expected_close_on: deal.expected_close_on&.iso8601,
      closed_at: deal.closed_at&.iso8601,
      waiting_until: deal.waiting_until&.iso8601,
      waiting_reason: deal.waiting_reason,
      waiting_started_at: deal.waiting_started_at&.iso8601,
      waiting_set_by_id: deal.waiting_set_by_id,
      next_action: Crm::Deals::NextActionService.new(deal: deal, catalog_snapshot: catalog_snapshot).perform,
      closing_reasons: deal.stage&.outcome_lost? ? deal.closing_reasons : [],
      position: deal.position,
      win_probability: deal.win_probability,
      external_ref: deal.external_ref,
      idempotency_key: deal.idempotency_key,
      lock_version: deal.lock_version,
      custom_attributes: deal.custom_attributes,
      appointment_automation_state: deal.appointment_automation_state.to_h.except(Crm::Appointments::DeliveryPolicy::KEY),
      archived_at: deal.archived_at&.iso8601,
      company: compact_company(deal.company),
      deal_contacts: deal.deal_contacts.map do |deal_contact|
        {
          contact_id: deal_contact.contact_id,
          primary: deal_contact.primary
        }
      end,
      primary_contact: compact_contact(primary_contact),
      primary_contact_id: deal.primary_contact_id,
      created_at: deal.created_at&.iso8601,
      updated_at: deal.updated_at&.iso8601
    }
  end
  # rubocop:enable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/MethodLength, Metrics/PerceivedComplexity

  def ai_deal(deal)
    payload = deal(deal).except(:amount_minor)
    return payload unless Llm::PiiSessionPseudonymizer.active?

    primary_contact = deal.primary_contact
    return payload if primary_contact.blank? || !payload[:primary_contact].is_a?(Hash)

    Llm::PiiSessionPseudonymizer.seed_contact!(primary_contact)
    payload.merge(
      primary_contact: payload[:primary_contact].merge(
        name: Llm::PiiSessionPseudonymizer.tokenize_name(primary_contact.name),
        email: Llm::PiiSessionPseudonymizer.tokenize_email(primary_contact.email),
        phone_number: Llm::PiiSessionPseudonymizer.tokenize_phone(primary_contact.phone_number)
      )
    )
  end

  def compact_company(company)
    return if company.blank?

    {
      id: company.id,
      name: company.name,
      domain: company.domain,
      contacts_count: company_contacts_count(company),
      last_activity_at: company.last_activity_at&.iso8601
    }.compact
  end

  def company(company)
    {
      id: company.id,
      account_id: company.account_id,
      name: company.name,
      domain: company.domain,
      description: company.description,
      contacts_count: company_contacts_count(company),
      additional_attributes: company.additional_attributes,
      custom_attributes: company.custom_attributes,
      last_activity_at: company.last_activity_at&.iso8601,
      created_at: company.created_at&.iso8601,
      updated_at: company.updated_at&.iso8601
    }
  end

  def comment(comment)
    {
      id: comment.id,
      account_id: comment.account_id,
      commentable_type: comment.commentable_type,
      commentable_id: comment.commentable_id,
      user_id: comment.user_id,
      body: comment.body,
      deleted_at: comment.deleted_at&.iso8601,
      user: compact_user(comment.user),
      created_at: comment.created_at&.iso8601,
      updated_at: comment.updated_at&.iso8601
    }
  end

  def compact_contact(contact)
    return if contact.blank?

    {
      id: contact.id,
      name: contact.name,
      email: contact.email,
      phone_number: contact.phone_number
    }
  end

  def compact_dialog_context(deal)
    if deal.originating_communication_thread.present?
      return {
        display_id: deal.originating_communication_thread.display_id,
        id: deal.originating_communication_thread_id,
        kind: 'communication_thread',
        status: deal.originating_communication_thread.status
      }
    end

    return if deal.originating_conversation.blank?

    {
      display_id: deal.originating_conversation.display_id,
      id: deal.originating_conversation_id,
      kind: 'conversation',
      status: deal.originating_conversation.status
    }
  end

  def pipeline_stages_payload(pipeline, include_stages: true, include_inactive_stages: true,
                              deal_counts_by_stage_id: {}, dialog_deal_counts_by_stage_id: {})
    return unless include_stages

    stages_for_pipeline(pipeline, include_inactive_stages: include_inactive_stages).map do |crm_stage|
      stage(
        crm_stage,
        deal_count: deal_counts_by_stage_id.fetch(crm_stage.id, 0),
        dialog_deal_count: dialog_deal_counts_by_stage_id.fetch(crm_stage.id, 0)
      )
    end
  end

  def pipeline_dialog_deal_counts_by_stage_id(pipeline)
    dialog_deals_for_pipeline(pipeline).group(:stage_id).count
  end

  def dialog_deals_for_pipeline(pipeline)
    deals = pipeline.deals.kept
    direct_conversation_ids = deals.where.not(originating_conversation_id: nil).select(:id)
    direct_thread_ids = deals.where.not(originating_communication_thread_id: nil).select(:id)
    contact_dialog_ids = deals.where(
      id: ::Crm::DealContact
        .where(account_id: pipeline.account_id, contact_id: dialog_contact_ids(pipeline.account_id))
        .select(:deal_id)
    ).select(:id)

    union_sql = [direct_conversation_ids, direct_thread_ids, contact_dialog_ids].map { |rel| "(#{rel.to_sql})" }.join(' UNION ')
    deals.where("crm_deals.id IN (#{union_sql})")
  end

  def dialog_contact_ids(account_id)
    conv_contacts = ::Conversation.where(account_id: account_id).where.not(contact_id: nil).select(:contact_id)
    thread_contacts = ::CommunicationThread.where(account_id: account_id).where.not(contact_id: nil).select(:contact_id)
    union_sql = "(#{conv_contacts.to_sql}) UNION (#{thread_contacts.to_sql})"

    ::Contact.where(account_id: account_id).where("contacts.id IN (#{union_sql})").select(:id)
  end

  def stages_for_pipeline(pipeline, include_inactive_stages: true)
    stages = pipeline.stages
    return stages if include_inactive_stages

    stages.select(&:active?)
  end

  def compact_conversation(conversation)
    return if conversation.blank?

    {
      id: conversation.id,
      display_id: conversation.display_id,
      inbox_id: conversation.inbox_id,
      contact_id: conversation.contact_id,
      status: conversation.status,
      last_activity_at: conversation.last_activity_at&.iso8601,
      created_at: conversation.created_at&.iso8601,
      contact: compact_contact(conversation.contact)
    }
  end

  def amount_for(deal)
    Crm::AmountFormatter.major_from_minor(deal.amount_minor)
  end

  def company_contacts_count(company)
    return company.effective_contacts_count if company.respond_to?(:effective_contacts_count)

    company.contacts_count.to_i
  end

  def compact_user(user)
    return if user.blank?
    return unless user.respond_to?(:id) && user.respond_to?(:name) && user.respond_to?(:email)

    {
      id: user.id,
      name: user.name,
      email: user.email
    }
  end

  def compact_account_user(user, account_id:)
    return if account_id.blank?
    return if user.is_a?(ActiveRecord::Base) && !user.is_a?(User)

    payload = compact_user(user)
    return if payload&.fetch(:id).blank?

    payload if account_user_member?(user, account_id)
  end

  def account_user_member?(user, account_id)
    if user.respond_to?(:association) && user.association(:account_users).loaded?
      user.account_users.any? { |account_user| account_user.account_id == account_id }
    elsif user.is_a?(User)
      AccountUser.exists?(account_id: account_id, user_id: user.id)
    else
      user.try(:account_ids)&.include?(account_id)
    end
  end

  def event(event)
    {
      id: event.id,
      account_id: event.account_id,
      eventable_type: event.eventable_type,
      eventable_id: event.eventable_id,
      actor_id: event.actor_id,
      actor_kind: event.actor_kind,
      actor: compact_account_user(event.actor, account_id: event.account_id),
      event_type: event.event_type,
      source: event.source,
      before_data: event.before_data,
      after_data: event.after_data,
      correlation_id: event.correlation_id,
      causation_id: event.causation_id,
      schema_version: event.schema_version,
      meta: event.meta.to_h.except('automation_matching_snapshot', :automation_matching_snapshot),
      created_at: event.created_at&.iso8601
    }
  end

  # rubocop:disable Metrics/AbcSize, Metrics/MethodLength
  def task(task, catalog_snapshot: nil)
    read_model = Crm::Tasks::ReadModel.new(task: task, catalog_snapshot: catalog_snapshot)
    contact = same_account_record(task, task.contact)
    appointment = same_account_record(task, task.appointment)
    {
      id: task.id,
      account_id: task.account_id,
      context_kind: read_model.context_kind,
      deal_id: task.deal_id,
      contact_id: contact&.id,
      appointment_id: appointment&.id,
      contact: compact_contact(contact),
      appointment: compact_appointment(appointment),
      status_id: task.status_id,
      task_type_id: read_model.task_type&.id,
      task_outcome_id: read_model.task_outcome&.id,
      assignee_id: task.assignee_id,
      creator_id: task.creator_id,
      completed_by_id: task.completed_by_id,
      cancelled_by_id: task.cancelled_by_id,
      completed_by: compact_account_user(task.completed_by, account_id: task.account_id),
      cancelled_by: compact_account_user(task.cancelled_by, account_id: task.account_id),
      team_id: task.team_id,
      originating_conversation_id: task.originating_conversation_id,
      title: task.title,
      description: task.description,
      activity_type: task.activity_type,
      outcome: read_model.outcome,
      outcome_note: task.outcome_note,
      priority: task.priority,
      all_day: task.all_day,
      start_at: iso8601(task.start_at),
      due_at: iso8601(task.due_at),
      due_on: iso8601(task.due_on),
      schedule_timezone: task.schedule_timezone,
      completed_at: iso8601(task.completed_at),
      cancelled_at: iso8601(task.cancelled_at),
      cancellation_reason: task.cancellation_reason,
      reschedule_count: task.reschedule_count,
      task_type: task_type_summary(read_model.task_type) || legacy_task_type_summary(task),
      task_outcome: task_outcome_summary(read_model.task_outcome),
      position: task.position,
      external_ref: task.external_ref,
      idempotency_key: task.idempotency_key,
      lock_version: task.lock_version,
      custom_attributes: task.custom_attributes,
      archived_at: iso8601(task.archived_at),
      created_at: iso8601(task.created_at),
      updated_at: iso8601(task.updated_at)
    }
  end
  # rubocop:enable Metrics/AbcSize, Metrics/MethodLength

  def timeline_item(item_type, payload, occurred_at:)
    {
      item_type: item_type,
      occurred_at: occurred_at&.iso8601,
      payload: payload
    }
  end

  def same_account_record(owner, record)
    return if record.blank?
    return if owner.account_id.blank? || record.account_id != owner.account_id

    record
  end

  def compact_appointment(appointment)
    return if appointment.blank?

    {
      id: appointment.id,
      starts_at: iso8601(appointment.starts_at),
      ends_at: iso8601(appointment.ends_at),
      status: appointment.status,
      client_name: appointment.client_name,
      service_name_snapshot: appointment.service_name_snapshot
    }
  end

  def legacy_task_type_summary(task)
    return if task.activity_type.blank?

    {
      id: nil,
      account_id: task.account_id,
      name: task.activity_type.humanize,
      code: task.activity_type,
      icon: ::Crm::TaskType::DEFAULT_ICON,
      color: ::Crm::TaskType.default_color_for(code: task.activity_type),
      position: nil,
      active: true,
      default: task.activity_type == 'task'
    }
  end

  def task_outcome_summary(outcome)
    task_outcome(outcome) if outcome.present?
  end

  def iso8601(value)
    value&.iso8601
  end
end
# rubocop:enable Metrics/ModuleLength

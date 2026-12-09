class AutomationRules::CrmActionService
  STAGE_NOTIFICATION_ACTIONS = %w[send_webhook_event send_rating_survey].freeze

  def initialize(rule, account, record, entity_kind:, options: {})
    @rule = rule
    @account = account
    @record = record
    @entity_kind = entity_kind.to_s
    @changed_attributes = options[:changed_attributes]
    @stage_notifications_only = options[:stage_notifications_only]
    @source_webhook_data = AutomationRules::CrmMatchingSnapshot.webhook_data_from(options[:source_snapshot], entity_kind: @entity_kind)
    Current.executed_by = rule
  end

  def perform
    actions.each do |action|
      @record.reload
      action = action.with_indifferent_access
      begin
        @current_action_id = action[:action_id]
        send(action[:action_name], action[:action_params])
      rescue StandardError => e
        ChatwootExceptionTracker.new(e, account: @account).capture_exception
      ensure
        @current_action_id = nil
      end
    end
  ensure
    Current.reset_preserving_playground_policy!
  end

  private

  attr_reader :account, :record, :rule, :entity_kind, :source_webhook_data

  # A stage set by another automation can notify, but must not trigger further CRM mutations.
  def actions
    return rule.actions unless @stage_notifications_only

    rule.actions.select { |action| STAGE_NOTIFICATION_ACTIONS.include?(action['action_name']) }
  end

  def send_webhook_event(webhook_url)
    payload = (source_webhook_data || record.automation_webhook_data).deep_dup
    payload[:event] = "automation_event.#{rule.event_name}"
    payload[:changed_attributes] = formatted_changed_attributes if formatted_changed_attributes.present?
    url = webhook_url.first

    # Enable after all medium workers support signed CRM jobs. Before downgrading, disable this flag on all producers,
    # then drain signed jobs from the queue, scheduled set and retry set while compatible workers still run.
    webhook = account.webhooks.account_type.find_by(url: url) if ENV['CRM_AUTOMATION_SIGNED_WEBHOOKS_ENABLED'] == 'true'
    return WebhookJob.perform_later(url, payload) unless webhook || @stage_notifications_only
    return unless webhook

    WebhookJob.perform_later(url, payload, :crm_automation_webhook, webhook_id: webhook.id, delivery_id: SecureRandom.uuid)
  end

  def send_rating_survey(action_params)
    ensure_entity_kind!('deal')
    event_stage_id = source_webhook_data&.dig(:deal, :stage_id)
    return if event_stage_id.present? && event_stage_id != record.stage_id

    AutomationRules::DealRatingSurveyService.new(deal: record, rule: rule, action_params: action_params).perform
  end

  def change_deal_stage(action_params)
    transition_deal!(stage_id: normalize_required_action_param(action_params, 'change_deal_stage'))
  end

  def assign_deal_owner(action_params)
    mutate_deal!(owner_id: normalize_optional_action_param(action_params))
  end

  def assign_deal_team(action_params)
    mutate_deal!(team_id: normalize_optional_action_param(action_params))
  end

  def archive_deal(_action_params)
    archive_deal!(true)
  end

  def unarchive_deal(_action_params)
    archive_deal!(false)
  end

  def change_task_status(action_params)
    transition_task!(status_id: normalize_required_action_param(action_params, 'change_task_status'))
  end

  def assign_task_assignee(action_params)
    mutate_task!(assignee_id: normalize_optional_action_param(action_params))
  end

  def assign_task_team(action_params)
    mutate_task!(team_id: normalize_optional_action_param(action_params))
  end

  def change_task_priority(action_params)
    mutate_task!(priority: normalize_required_action_param(action_params, 'change_task_priority'))
  end

  def archive_task(_action_params)
    archive_task!(true)
  end

  def unarchive_task(_action_params)
    archive_task!(false)
  end

  def apply_touch_plan(action_params)
    touch_action_service.apply_touch_plan(action_params)
  end

  def create_touch(action_params)
    touch_action_service.create_touch(action_params, action_id: @current_action_id)
  end

  def cancel_touches(action_params)
    touch_action_service.cancel_touches(action_params)
  end

  def archive_deal!(archived)
    ensure_entity_kind!('deal')

    @record = ::Crm::Deals::ArchiveService.new(
      account: account,
      deal: record,
      params: { lock_version: record.lock_version },
      archived: archived,
      actor: nil
    ).perform
  end

  def archive_task!(archived)
    ensure_entity_kind!('task')

    @record = ::Crm::Tasks::ArchiveService.new(
      account: account,
      task: record,
      params: { lock_version: record.lock_version },
      archived: archived,
      actor: nil
    ).perform
  end

  def mutate_deal!(params)
    ensure_entity_kind!('deal')

    @record = ::Crm::Deals::UpsertService.new(
      account: account,
      params: params.merge(lock_version: record.lock_version),
      deal: record,
      actor: nil
    ).perform
  end

  def mutate_task!(params)
    ensure_entity_kind!('task')

    @record = ::Crm::Tasks::UpsertService.new(
      account: account,
      params: params.merge(lock_version: record.lock_version),
      task: record,
      actor: nil
    ).perform
  end

  def transition_deal!(params)
    ensure_entity_kind!('deal')

    @record = ::Crm::Deals::TransitionService.new(
      account: account,
      deal: record,
      params: params.merge(lock_version: record.lock_version),
      actor: nil
    ).perform
  end

  def transition_task!(params)
    ensure_entity_kind!('task')

    @record = ::Crm::Tasks::StatusTransitionService.new(
      account: account,
      task: record,
      params: params.merge(lock_version: record.lock_version),
      actor: nil
    ).perform
  end

  def formatted_changed_attributes
    return if @changed_attributes.blank?

    @changed_attributes.map do |key, value|
      { key => { previous_value: value[0], current_value: value[1] } }
    end
  end

  def normalize_optional_action_param(action_params)
    value = Array(action_params).first.to_s.strip
    return nil if value.blank? || value == 'nil'

    value
  end

  def normalize_required_action_param(action_params, action_name)
    value = normalize_optional_action_param(action_params)
    raise ArgumentError, "#{action_name} requires a value" if value.blank?

    value
  end

  def ensure_entity_kind!(expected_kind)
    return if entity_kind == expected_kind

    raise ArgumentError, "#{expected_kind} automation action cannot run for #{entity_kind}"
  end

  def touch_action_service
    @touch_action_service ||= AutomationRules::TouchActionService.new(
      rule: rule,
      account: account,
      record: record,
      entity_kind: entity_kind
    )
  end
end

# == Schema Information
#
# Table name: automation_rules
#
#  id          :bigint           not null, primary key
#  actions     :jsonb            not null
#  active      :boolean          default(TRUE), not null
#  conditions  :jsonb            not null
#  description :text
#  event_name  :string           not null
#  name        :string           not null
#  created_at  :datetime         not null
#  updated_at  :datetime         not null
#  account_id  :bigint           not null
#
# Indexes
#
#  index_automation_rules_on_account_id  (account_id)
#
# rubocop:disable Metrics/ClassLength
class AutomationRule < ApplicationRecord
  include AccountStorageLimitable

  CONVERSATION_EVENT_NAMES = %w[
    conversation_created
    conversation_updated
    conversation_resolved
    conversation_opened
    conversation_pending
    conversation_transferred_to_ai
    message_created
  ].freeze
  DEAL_EVENT_NAMES = %w[
    deal_created
    deal_updated
    deal_stage_changed
    deal_waiting_set
    deal_waiting_cleared
    deal_archived
    deal_unarchived
  ].freeze
  TASK_EVENT_NAMES = %w[
    task_created
    task_updated
    task_status_changed
    task_assigned
    task_rescheduled
    task_completed
    task_cancelled
    task_reopened
    task_waiting_changed
    task_archived
    task_unarchived
  ].freeze
  CRM_EVENT_NAMES = (DEAL_EVENT_NAMES + TASK_EVENT_NAMES).freeze
  APPOINTMENT_EVENT_NAMES = %w[
    appointment_created
    appointment_updated
    appointment_rescheduled
    appointment_cancelled
    appointment_completed
    appointment_no_show
  ].freeze
  SUPPORTED_EVENT_NAMES = (
    CONVERSATION_EVENT_NAMES +
    DEAL_EVENT_NAMES +
    TASK_EVENT_NAMES +
    APPOINTMENT_EVENT_NAMES
  ).freeze
  CONVERSATION_ACTION_ATTRIBUTES = %w[
    send_message add_label remove_label send_email_to_team assign_team assign_agent remove_assigned_agent remove_assigned_team
    send_webhook_event mute_conversation
    send_attachment change_status resolve_conversation open_conversation pending_conversation snooze_conversation change_priority
    send_email_transcript add_private_note apply_touch_plan create_touch cancel_touches
  ].freeze
  APPOINTMENT_ACTION_ATTRIBUTES = %w[
    send_webhook_event
    change_appointment_status
    cancel_appointment_payment
    apply_touch_plan
    create_touch
    cancel_touches
  ].freeze
  DEAL_ACTION_ATTRIBUTES = %w[
    send_webhook_event
    send_rating_survey
    change_deal_stage
    assign_deal_owner
    assign_deal_team
    archive_deal
    unarchive_deal
    apply_touch_plan
    create_touch
    cancel_touches
  ].freeze
  STAGE_REFERENCE_ERROR_CODE = 'ARCHIVED_OR_DELETED_STAGE_REFERENCE'.freeze
  STAGE_REFERENCE_ERROR_MESSAGE = 'Referenced follow-up stage is archived or deleted. Select an active stage before saving this automation.'.freeze
  LEGACY_TOUCH_PLAN_ACTION = 'apply_touch_plan'.freeze
  LEGACY_TOUCH_PLAN_CANCEL_ACTION = 'cancel_touches'.freeze
  LEGACY_TOUCH_PLAN_ACTION_ERROR = [
    'Touch plans are only supported by existing legacy automation rules. ',
    'Use create_touch and plan-independent cancel_touches actions instead.'
  ].join.freeze
  TASK_ACTION_ATTRIBUTES = %w[
    send_webhook_event
    change_task_status
    assign_task_assignee
    assign_task_team
    change_task_priority
    archive_task
    unarchive_task
    apply_touch_plan
    create_touch
    cancel_touches
  ].freeze
  CONVERSATION_CONDITION_ATTRIBUTES = %w[
    content email country_code status message_type browser_language assignee_id team_id referer city company inbox_id
    mail_subject phone_number priority conversation_language labels private_note contact_id
    meta_ad_referral meta_ad_source_id
  ].freeze
  APPOINTMENT_CONDITION_ATTRIBUTES = %w[
    status payment_status appointment_type source appointment_source lead_time_minutes starts_at_weekday starts_at_time service_id
    resource_id medelement_cabinet_code contact_id
  ].freeze
  MIN_MINUTES_BEFORE_APPOINTMENT_EVENTS = %w[
    appointment_created
    appointment_updated
    appointment_rescheduled
  ].freeze
  MIN_MINUTES_BEFORE_APPOINTMENT_KEY = 'min_minutes_before_appointment'.freeze
  MIN_MINUTES_UPDATED_AT_KEY = 'min_minutes_updated_at'.freeze
  ACTION_MIN_MINUTES_UPDATED_AT_KEY = 'action_min_minutes_updated_at'.freeze
  MIN_MINUTES_BEFORE_APPOINTMENT_RANGE = (1..43_200)

  include Rails.application.routes.url_helpers
  include Reauthorizable

  belongs_to :account
  has_many :touch_plan_enrollments, dependent: :nullify
  has_many_attached :files
  account_storage_attachments :files

  validate :json_conditions_format
  validate :json_actions_format
  validate :event_name_supported
  validate :feature_enabled_for_event
  validate :appointment_condition_operators_supported
  validate :appointment_condition_values_supported
  validate :contact_condition_supported
  validate :appointment_action_params_supported
  validate :conversation_action_params_supported
  validate :crm_condition_operators_supported
  validate :crm_action_params_supported
  validate :crm_stage_references_active
  validate :new_touch_plan_actions_not_supported
  validate :query_operator_presence
  validate :query_operator_value
  validate :appointment_schedule_override_valid
  validate :appointment_min_minutes_before_valid
  validate :appointment_template_fields_available
  validate :calendar_managed_appointment_event
  validates :account_id, presence: true

  before_validation :normalize_action_ids
  before_destroy :cancel_live_touch_enrollments, prepend: true
  before_destroy :cancel_open_rule_touches, prepend: true
  after_save :reset_min_minutes_assignment_state
  after_update_commit :reauthorized!, if: -> { saved_change_to_conditions? }
  after_update_commit :reconcile_live_touch_enrollments,
                      if: lambda {
                        saved_change_to_actions? || saved_change_to_active? ||
                          saved_change_to_conditions? || saved_change_to_execution_schedule?
                      }
  after_update_commit :cancel_removed_or_inactive_touches,
                      if: -> { saved_change_to_actions? || saved_change_to_active? }
  after_commit :backfill_live_appointment_enrollments, on: %i[create update], if: :backfill_live_appointment_enrollments?

  scope :active, -> { where(active: true) }

  def calendar_managed_appointment_event
    return unless calendar_managed?

    errors.add(:event_name, :invalid) unless appointment_event?
    errors.add(:actions, :invalid) unless actions.any? { |action| action['action_name'] == 'create_touch' }
  end

  def conditions_attributes
    return APPOINTMENT_CONDITION_ATTRIBUTES if appointment_event?
    return crm_condition_catalog.standard_field_keys if crm_event?
    return CONVERSATION_CONDITION_ATTRIBUTES if conversation_event?

    []
  end

  def actions_attributes
    return appointment_actions_attributes if appointment_event?
    return crm_actions_attributes if crm_event?
    return CONVERSATION_ACTION_ATTRIBUTES if conversation_event?

    []
  end

  def public_actions_attributes
    actions_attributes - [LEGACY_TOUCH_PLAN_ACTION]
  end

  def actions=(value)
    @actions_explicitly_assigned = true
    super
  end

  def min_minutes_before_appointment
    return @parsed_min_minutes_before_appointment if @min_minutes_before_appointment_assigned
    return unless min_minutes_before_appointment_event?

    schedule_value = parse_min_minutes_value(execution_schedule.to_h[MIN_MINUTES_BEFORE_APPOINTMENT_KEY])
    return schedule_value if schedule_value.present?

    uniform_touch_min_minutes_before_appointment
  end

  def min_minutes_updated_at(action: nil)
    action_id = action.to_h.with_indifferent_access[:action_id].to_s.presence
    schedule = execution_schedule.to_h
    raw = (schedule.dig(ACTION_MIN_MINUTES_UPDATED_AT_KEY, action_id) if action_id) || schedule[MIN_MINUTES_UPDATED_AT_KEY]
    parse_schedule_timestamp(raw)
  end

  def min_minutes_before_appointment=(raw_value)
    @min_minutes_before_appointment_assigned = true
    if blank_min_minutes_value?(raw_value)
      @min_minutes_before_appointment_invalid = false
      @parsed_min_minutes_before_appointment = nil
      self.execution_schedule = execution_schedule.to_h.except(MIN_MINUTES_BEFORE_APPOINTMENT_KEY)
      return
    end

    parsed = parse_min_minutes_value(raw_value)
    @min_minutes_before_appointment_invalid = parsed.nil?
    @parsed_min_minutes_before_appointment = parsed
    return if parsed.nil?

    self.execution_schedule = execution_schedule.to_h.merge(MIN_MINUTES_BEFORE_APPOINTMENT_KEY => parsed)
  end

  def reload(*)
    reset_min_minutes_assignment_state
    super
  end

  def appointment_event?
    event_name.in?(APPOINTMENT_EVENT_NAMES)
  end

  def min_minutes_before_appointment_event?
    event_name.in?(MIN_MINUTES_BEFORE_APPOINTMENT_EVENTS)
  end

  def crm_event?
    event_name.in?(CRM_EVENT_NAMES)
  end

  def crm_entity_kind
    return 'deal' if event_name.in?(DEAL_EVENT_NAMES)
    return 'task' if event_name.in?(TASK_EVENT_NAMES)
  end

  def file_base_data
    files.map do |file|
      {
        id: file.id,
        automation_rule_id: id,
        file_type: file.content_type,
        account_id: account_id,
        file_url: url_for(file),
        blob_id: file.blob_id,
        filename: file.filename.to_s
      }
    end
  end

  private

  def normalize_action_ids
    @action_min_minutes_invalid = false
    existing_actions = actions_in_database
    seen_action_ids = Set.new
    normalized_actions = Array(actions).each_with_index.map do |raw_action, index|
      action = raw_action.to_h.deep_stringify_keys
      next action unless action['action_name'] == 'create_touch'

      action_id = action['action_id'].presence || existing_actions[index].to_h.deep_stringify_keys['action_id'].presence
      action_id = SecureRandom.uuid if action_id.blank? || seen_action_ids.include?(action_id)
      seen_action_ids << action_id
      normalized_touch_action(action, action_id)
    end
    self[:actions] = normalized_actions
    sync_min_minutes_before_appointment
  end

  def normalized_touch_action(action, action_id)
    action['action_id'] = action_id
    if action.key?('action_params')
      action['action_params'] = if appointment_event?
                                  normalize_appointment_touch_params(action['action_params'])
                                else
                                  without_non_appointment_touch_flags(action['action_params'])
                                end
    end
    action
  end

  def normalize_appointment_touch_params(action_params)
    return action_params.map { |params| normalize_appointment_touch_param(params) } if action_params.is_a?(Array)

    normalize_appointment_touch_param(action_params)
  end

  def normalize_appointment_touch_param(params)
    return params unless params.is_a?(Hash)

    params = params.deep_stringify_keys
    params.delete('manual_schedule_override') if params['scheduled_at'].blank?
    params['timezone'] = account.workspace_working_hours_timezone if account.present?
    if min_minutes_before_appointment_event?
      normalize_touch_min_minutes_param!(params) if params.key?(MIN_MINUTES_BEFORE_APPOINTMENT_KEY)
    else
      strip_min_minutes_from_param!(params)
    end
    params
  end

  def strip_min_minutes_from_param!(params)
    params.delete(MIN_MINUTES_BEFORE_APPOINTMENT_KEY)
    params['metadata'] = params['metadata'].except(MIN_MINUTES_BEFORE_APPOINTMENT_KEY) if params['metadata'].is_a?(Hash)
  end

  def normalize_touch_min_minutes_param!(params)
    raw = params[MIN_MINUTES_BEFORE_APPOINTMENT_KEY]
    if blank_min_minutes_value?(raw)
      params.delete(MIN_MINUTES_BEFORE_APPOINTMENT_KEY)
      return
    end

    parsed = parse_min_minutes_value(raw)
    if parsed.nil?
      @action_min_minutes_invalid = true
    else
      params[MIN_MINUTES_BEFORE_APPOINTMENT_KEY] = parsed
    end
  end

  def sync_min_minutes_before_appointment
    if @min_minutes_before_appointment_assigned
      sync_assigned_min_minutes_to_schedule_and_actions
    elsif !min_minutes_before_appointment_event?
      clear_schedule_min_minutes!
    elsif @actions_explicitly_assigned && !@action_min_minutes_invalid
      sync_schedule_from_explicit_actions
    end
    record_min_minutes_updated_timestamps
  end

  def sync_schedule_from_explicit_actions
    if touch_action_present?
      apply_schedule_min_minutes(uniform_touch_min_minutes_before_appointment)
    elsif database_touch_actions.any?
      clear_schedule_min_minutes!
    end
  end

  def sync_assigned_min_minutes_to_schedule_and_actions
    return if @min_minutes_before_appointment_invalid
    return clear_schedule_min_minutes! unless min_minutes_before_appointment_event?

    apply_schedule_min_minutes(@parsed_min_minutes_before_appointment)
    return unless touch_action_present?

    updated_actions = Array(actions).map { |action| apply_min_minutes_to_touch_action(action, @parsed_min_minutes_before_appointment) }
    self[:actions] = updated_actions
  end

  def clear_schedule_min_minutes!
    self.execution_schedule = execution_schedule.to_h.except(
      MIN_MINUTES_BEFORE_APPOINTMENT_KEY, MIN_MINUTES_UPDATED_AT_KEY, ACTION_MIN_MINUTES_UPDATED_AT_KEY
    )
  end

  def apply_schedule_min_minutes(minutes)
    self.execution_schedule = if minutes.present?
                                execution_schedule.to_h.merge(MIN_MINUTES_BEFORE_APPOINTMENT_KEY => minutes)
                              else
                                execution_schedule.to_h.except(MIN_MINUTES_BEFORE_APPOINTMENT_KEY)
                              end
  end

  def record_min_minutes_updated_timestamps
    return unless persisted? && min_minutes_before_appointment_event?
    return if @min_minutes_before_appointment_invalid || @action_min_minutes_invalid

    schedule = execution_schedule.to_h.deep_dup
    update_schedule_min_minutes_timestamp!(schedule)
    update_action_min_minutes_timestamps!(schedule)
    self.execution_schedule = schedule
  end

  def update_schedule_min_minutes_timestamp!(schedule)
    new_min = parse_min_minutes_value(schedule[MIN_MINUTES_BEFORE_APPOINTMENT_KEY])
    old_min = parse_min_minutes_value(execution_schedule_in_database.to_h[MIN_MINUTES_BEFORE_APPOINTMENT_KEY])
    if new_min.present? && new_min > old_min.to_i
      schedule[MIN_MINUTES_UPDATED_AT_KEY] = Time.current.iso8601(6)
    elsif new_min.nil? && touch_action_min_minutes_map(actions).values.compact.empty?
      schedule.delete(MIN_MINUTES_UPDATED_AT_KEY)
    end
  end

  def update_action_min_minutes_timestamps!(schedule)
    old_map = previous_touch_min_minutes_map
    new_map = touch_action_min_minutes_map(actions)
    timestamps = schedule[ACTION_MIN_MINUTES_UPDATED_AT_KEY].to_h.slice(*new_map.keys)
    now_iso = Time.current.iso8601(6)
    new_map.each do |action_id, new_min|
      next timestamps.delete(action_id) if new_min.nil?

      timestamps[action_id] = now_iso if new_min > old_map[action_id].to_i
    end
    timestamps.present? ? schedule[ACTION_MIN_MINUTES_UPDATED_AT_KEY] = timestamps : schedule.delete(ACTION_MIN_MINUTES_UPDATED_AT_KEY)
  end

  def previous_touch_min_minutes_map
    fallback = parse_min_minutes_value(execution_schedule_in_database.to_h[MIN_MINUTES_BEFORE_APPOINTMENT_KEY])
    raw_map = touch_action_min_minutes_map(actions_in_database)
    return raw_map if raw_map.values.any?(&:present?) || fallback.nil?

    raw_map.transform_values { fallback }
  end

  def touch_action_min_minutes_map(action_list)
    Array(action_list).each_with_object({}) do |raw_action, map|
      action = raw_action.to_h.deep_stringify_keys
      next unless action['action_name'] == 'create_touch' && action['action_id'].present?

      map[action['action_id']] = extract_min_minutes_from_touch_action(action)
    end
  end

  def execution_schedule_in_database
    value = attribute_in_database('execution_schedule')
    value = JSON.parse(value) if value.is_a?(String)
    value.to_h
  rescue JSON::ParserError
    {}
  end

  def parse_schedule_timestamp(raw)
    Time.zone.parse(raw.to_s) if raw.present?
  rescue ArgumentError
    nil
  end

  def apply_min_minutes_to_touch_action(action, minutes)
    return action unless action.is_a?(Hash) && action['action_name'] == 'create_touch' && action.key?('action_params')

    raw_params = action['action_params']
    updated_params = if raw_params.is_a?(Array)
                       raw_params.map { |entry| apply_min_minutes_to_param_hash(entry, minutes) }
                     else
                       apply_min_minutes_to_param_hash(raw_params, minutes)
                     end
    action.merge('action_params' => updated_params)
  end

  def apply_min_minutes_to_param_hash(params, minutes)
    return params unless params.is_a?(Hash)

    hash = params.deep_stringify_keys
    minutes.present? ? hash.merge(MIN_MINUTES_BEFORE_APPOINTMENT_KEY => minutes) : hash.except(MIN_MINUTES_BEFORE_APPOINTMENT_KEY)
  end

  def touch_action_present?
    Array(actions).any? { |action| action.is_a?(Hash) && action['action_name'] == 'create_touch' }
  end

  def database_touch_actions
    actions_in_database.select { |action| action.to_h['action_name'] == 'create_touch' }
  end

  def uniform_touch_min_minutes_before_appointment
    touches = Array(actions).select { |action| action.is_a?(Hash) && action['action_name'] == 'create_touch' }
    return if touches.empty?

    values = touches.map { |action| extract_min_minutes_from_touch_action(action) }.uniq
    values.first if values.one?
  end

  def extract_min_minutes_from_touch_action(action)
    return unless action.is_a?(Hash) && action['action_name'] == 'create_touch'

    Array.wrap(action['action_params']).each do |params|
      next unless params.is_a?(Hash)

      hash = params.with_indifferent_access
      parsed = parse_min_minutes_value(hash[MIN_MINUTES_BEFORE_APPOINTMENT_KEY] || hash.dig(:metadata, MIN_MINUTES_BEFORE_APPOINTMENT_KEY))
      return parsed if parsed.present?
    end
    nil
  end

  def appointment_min_minutes_before_valid
    message = I18n.t('appointment_notifications.min_minutes_before_appointment')
    if @min_minutes_before_appointment_assigned &&
       (@min_minutes_before_appointment_invalid || (!min_minutes_before_appointment_event? && @parsed_min_minutes_before_appointment.present?))
      errors.add(:min_minutes_before_appointment, message)
    end
    return unless @action_min_minutes_invalid

    errors.add(:min_minutes_before_appointment, message)
    errors.add(:actions, message)
  end

  def blank_min_minutes_value?(raw_value)
    raw_value.nil? || (raw_value.is_a?(String) && raw_value.strip.empty?)
  end

  def parse_min_minutes_value(raw_value)
    value = case raw_value
            when Integer
              raw_value
            when String
              stripped = raw_value.strip
              stripped.to_i if stripped.match?(/\A\+?\d+\z/)
            end
    value if value && MIN_MINUTES_BEFORE_APPOINTMENT_RANGE.cover?(value)
  end

  def reset_min_minutes_assignment_state
    @min_minutes_before_appointment_assigned = false
    @min_minutes_before_appointment_invalid = false
    @parsed_min_minutes_before_appointment = nil
    @actions_explicitly_assigned = false
    @action_min_minutes_invalid = false
  end

  def appointment_schedule_override_valid
    return unless appointment_event?

    invalid = actions.any? { |action| invalid_appointment_override?(action) }
    errors.add(:actions, I18n.t('appointment_notifications.schedule_override')) if invalid
  end

  def invalid_appointment_override?(action)
    return false unless action['action_name'] == 'create_touch'

    Array.wrap(action['action_params']).any? do |params|
      params.is_a?(Hash) && params['scheduled_at'].blank? &&
        ActiveModel::Type::Boolean.new.cast(params['manual_schedule_override']) == true
    end
  end

  def appointment_template_fields_available
    AutomationRules::AppointmentTemplateFieldPolicy.new(rule: self).errors.each do |message|
      errors.add(:actions, message)
    end
  end

  # The touch editor has no manual-time control, so the flag can only be a leftover of a legacy action: it is dropped
  # from a relative timing instead of rejecting a save the user cannot fix (AutomationRules::TouchScheduleOverride).
  def without_non_appointment_touch_flags(action_params)
    cleaned = without_relative_schedule_override(action_params)
    return cleaned.map { |entry| strip_min_minutes_key(entry) } if cleaned.is_a?(Array)

    strip_min_minutes_key(cleaned)
  end

  def strip_min_minutes_key(params)
    return params unless params.is_a?(Hash)

    cleaned = params.deep_stringify_keys
    strip_min_minutes_from_param!(cleaned)
    cleaned
  end

  def without_relative_schedule_override(action_params)
    return AutomationRules::TouchScheduleOverride.without_relative_override(action_params) unless action_params.is_a?(Array)

    action_params.map { |params| AutomationRules::TouchScheduleOverride.without_relative_override(params) }
  end

  def actions_in_database
    value = attribute_in_database('actions')
    value = JSON.parse(value) if value.is_a?(String)
    Array(value)
  rescue JSON::ParserError
    []
  end

  def reconcile_live_touch_enrollments
    Reminders::ReconcileSourceEnrollmentsJob.perform_later('AutomationRule', id)
  end

  def backfill_live_appointment_enrollments
    Reminders::BackfillAutomationRuleEnrollmentsJob.perform_later(id, updated_at)
  end

  def backfill_live_appointment_enrollments?
    (previously_new_record? || saved_change_to_active?) && active? && event_name == 'appointment_created'
  end

  def cancel_open_rule_touches
    Reminders::CancelRuleTouchesService.new(rule: self, reason: 'automation_rule_deleted').perform
  end

  def cancel_removed_or_inactive_touches
    unless active?
      Reminders::CancelRuleTouchesService.new(rule: self, reason: 'automation_rule_inactive').perform
      return
    end

    old_ids = touch_action_ids(saved_change_to_actions&.first)
    removed_ids = old_ids - touch_action_ids(actions)
    return if removed_ids.empty?

    Reminders::CancelRuleTouchesService.new(rule: self, reason: 'automation_action_removed', action_ids: removed_ids).perform
  end

  def touch_action_ids(action_list)
    Array(action_list).filter_map do |action|
      action['action_id'].to_s if action['action_name'] == 'create_touch' && action['action_id'].present?
    end
  end

  def cancel_live_touch_enrollments
    touch_plan_enrollments.find_each do |enrollment|
      Reminders::CancelEnrollmentService.new(
        enrollment: enrollment,
        reason: 'live automation action was deleted'
      ).perform
    end
  end

  # rubocop:disable Metrics/CyclomaticComplexity
  def json_conditions_format
    return if conditions.blank? || !supported_event_name?

    attributes = conditions.map { |obj, _| obj['attribute_key'] }
    conditions = attributes - conditions_attributes
    conditions -= account.custom_attribute_definitions.pluck(:attribute_key) if conversation_event?
    conditions -= appointment_condition_catalog.custom_field_keys if appointment_event?
    conditions -= crm_condition_catalog.custom_field_keys if crm_event?
    errors.add(:conditions, "Automation conditions #{conditions.join(',')} not supported.") if conditions.any?
  end
  # rubocop:enable Metrics/CyclomaticComplexity

  def json_actions_format
    return if actions.blank? || !supported_event_name?

    attributes = actions.map { |obj, _| obj['action_name'] }
    actions = attributes - actions_attributes

    errors.add(:actions, "Automation actions #{actions.join(',')} not supported.") if actions.any?
  end

  def appointment_condition_operators_supported
    return unless appointment_event?
    return if conditions.blank?

    unsupported_conditions = conditions.filter_map do |condition|
      key = condition['attribute_key'].to_s
      operator = condition['filter_operator'].to_s
      next unless appointment_condition_catalog.supported_attribute?(key)
      next if appointment_condition_catalog.operator_supported?(key, operator)

      "#{key}:#{operator}"
    end

    return if unsupported_conditions.blank?

    errors.add(:conditions, "Automation condition operators #{unsupported_conditions.join(',')} not supported.")
  end

  def appointment_condition_values_supported
    return unless appointment_event?
    return if conditions.blank?

    unsupported_conditions = conditions.filter_map do |condition|
      condition['attribute_key'].to_s unless appointment_condition_value_supported?(condition)
    end

    return if unsupported_conditions.blank?

    errors.add(:conditions, "Automation condition values #{unsupported_conditions.uniq.join(',')} not supported.")
  end

  def appointment_condition_value_supported?(condition)
    key = condition['attribute_key'].to_s
    return true unless appointment_condition_catalog.standard_field?(key)
    return true if stored_cabinet_condition?(key)

    appointment_condition_catalog.values_supported?(key, condition['values'])
  end

  # MedElement can drop a cabinet from the catalog after a rule picked it: such a rule still has to
  # save (for example when it is switched off), only newly submitted cabinets are checked.
  def stored_cabinet_condition?(key)
    key == AutomationRules::AppointmentFieldCatalog::CABINET_CODE_KEY && persisted? && !will_save_change_to_conditions?
  end

  # The "Contact" condition (conversation, appointment, deal and task events): the values are ids of contacts of this
  # account. The operators of appointment, deal and task rules are checked with the other conditions of their catalog.
  def contact_condition_supported
    return unless contact_condition_event? && account.present?

    contact_conditions = Array(conditions).select { |condition| AutomationRules::ContactCondition.contact_condition?(condition) }
    return if contact_conditions.blank?

    add_contact_operator_errors(contact_conditions) if conversation_event?
    add_contact_value_errors(contact_conditions)
  end

  def contact_condition_event?
    conversation_event? || appointment_event? || crm_event?
  end

  def add_contact_value_errors(contact_conditions)
    return if contact_conditions.all? { |condition| contact_condition_values_supported?(condition['values']) }

    errors.add(:conditions, "Automation condition values #{AutomationRules::ContactCondition::KEY} not supported.")
  end

  def add_contact_operator_errors(contact_conditions)
    operators = contact_conditions.map { |condition| condition['filter_operator'].to_s }.uniq - AutomationRules::ContactCondition::OPERATORS
    return if operators.blank?

    key = AutomationRules::ContactCondition::KEY
    errors.add(:conditions, "Automation condition operators #{operators.map { |operator| "#{key}:#{operator}" }.join(',')} not supported.")
  end

  # A contact of another account is never accepted. A contact that no longer exists stays acceptable only while the
  # rule already lists it, so a rule keeps saving (and can be switched off or edited) after a contact is deleted.
  def contact_condition_values_supported?(values)
    return false unless AutomationRules::ContactCondition.ids_well_formed?(values)

    ids = AutomationRules::ContactCondition.normalize_ids(values)
    missing = ids - account.contacts.where(id: ids).pluck(:id)
    return true if missing.empty?
    return false if Contact.where(id: missing).where.not(account_id: account_id).exists?

    (missing - stored_contact_condition_ids).empty?
  end

  def stored_contact_condition_ids
    return [] unless persisted?

    stored = attribute_in_database('conditions')
    stored = JSON.parse(stored) if stored.is_a?(String)
    Array(stored).select { |condition| AutomationRules::ContactCondition.contact_condition?(condition) }
                 .flat_map { |condition| AutomationRules::ContactCondition.normalize_ids(condition['values']) }
  rescue JSON::ParserError
    []
  end

  def crm_condition_operators_supported
    return unless crm_event?
    return if conditions.blank?

    unsupported_conditions = conditions.filter_map do |condition|
      key = condition['attribute_key'].to_s
      operator = condition['filter_operator'].to_s
      next unless crm_condition_catalog.supported_attribute?(key)
      next if crm_condition_catalog.operator_supported?(key, operator)

      "#{key}:#{operator}"
    end

    return if unsupported_conditions.blank?

    errors.add(:conditions, "Automation condition operators #{unsupported_conditions.join(',')} not supported.")
  end

  def query_operator_presence
    return if conditions.blank?

    operators = conditions.select { |obj, _| obj['query_operator'].nil? }
    errors.add(:conditions, 'Automation conditions should have query operator.') if operators.length > 1
  end

  # This validation ensures logical operators are being used correctly in automation conditions.
  # And we don't push any unsanitized query operators to the database.
  def query_operator_value
    conditions.each do |obj|
      validate_single_condition(obj)
    end
  end

  def validate_single_condition(condition)
    query_operator = condition['query_operator']

    return if query_operator.nil?
    return if query_operator.empty?

    operator = query_operator.upcase
    errors.add(:conditions, 'Query operator must be either "AND" or "OR"') unless %w[AND OR].include?(operator)
  end

  def appointment_condition_catalog
    @appointment_condition_catalog ||= AutomationRules::AppointmentFieldCatalog.new(account: account)
  end

  def crm_condition_catalog
    @crm_condition_catalog ||= AutomationRules::CrmFieldCatalog.new(
      account: account,
      entity_kind: crm_entity_kind
    )
  end

  def appointment_actions_attributes
    APPOINTMENT_ACTION_ATTRIBUTES
  end

  def crm_actions_attributes
    crm_entity_kind == 'deal' ? DEAL_ACTION_ATTRIBUTES : TASK_ACTION_ATTRIBUTES
  end

  def appointment_action_params_supported
    return unless appointment_event?
    return if actions.blank?

    unsupported_actions = actions.filter_map do |action|
      action_name = action['action_name'].to_s
      next unless actions_attributes.include?(action_name)
      next if appointment_action_params_supported?(action_name, action['action_params'])

      action_name
    end

    return if unsupported_actions.blank?

    errors.add(:actions, "Automation action parameters #{unsupported_actions.join(',')} not supported.")
  end

  def conversation_action_params_supported
    return unless conversation_event?
    return if actions.blank?

    unsupported_actions = actions.filter_map do |action|
      action_name = action['action_name'].to_s
      next unless actions_attributes.include?(action_name)
      next if conversation_action_params_supported?(action_name, action['action_params'])

      action_name
    end

    return if unsupported_actions.blank?

    errors.add(:actions, "Automation action parameters #{unsupported_actions.join(',')} not supported.")
  end

  def crm_action_params_supported
    return unless crm_event?
    return if actions.blank?

    unsupported_actions = actions.filter_map do |action|
      action_name = action['action_name'].to_s
      next unless actions_attributes.include?(action_name)
      next if crm_action_params_supported?(action_name, action['action_params'])

      action_name
    end

    return if unsupported_actions.blank?

    errors.add(:actions, "Automation action parameters #{unsupported_actions.join(',')} not supported.")
  end

  def appointment_action_params_supported?(action_name, action_params)
    case action_name
    when 'change_appointment_status'
      Scheduling::Constants::APPOINTMENT_STATUSES.include?(normalized_action_param(action_params))
    when 'apply_touch_plan'
      touch_plan_action_params_supported?(action_params, 'appointment')
    when 'create_touch'
      create_touch_action_params_supported?(action_params)
    when 'cancel_touches'
      cancel_touches_action_params_supported?(action_params, 'appointment')
    else
      true
    end
  end

  # rubocop:disable Metrics/CyclomaticComplexity, Metrics/MethodLength
  def crm_action_params_supported?(action_name, action_params)
    case action_name
    when 'send_rating_survey'
      event_name == 'deal_stage_changed' && AutomationRules::DealRatingSurveyService.valid_params?(action_params)
    when 'change_deal_stage'
      normalized_action_param(action_params).present?
    when 'assign_deal_owner', 'assign_task_assignee'
      optional_reference_supported?(account.users, action_params)
    when 'assign_deal_team', 'assign_task_team'
      optional_reference_supported?(account.teams, action_params)
    when 'change_task_status'
      account.crm_task_statuses.active.exists?(id: normalized_action_param(action_params))
    when 'change_task_priority'
      normalized_action_param(action_params).in?(::Crm::Task::PRIORITIES)
    when 'apply_touch_plan'
      touch_plan_action_params_supported?(action_params, crm_entity_kind)
    when 'create_touch'
      create_touch_action_params_supported?(action_params)
    when 'cancel_touches'
      cancel_touches_action_params_supported?(action_params, crm_entity_kind)
    else
      true
    end
  end
  # rubocop:enable Metrics/CyclomaticComplexity, Metrics/MethodLength

  def conversation_action_params_supported?(action_name, action_params)
    case action_name
    when 'apply_touch_plan'
      touch_plan_action_params_supported?(action_params, 'conversation')
    when 'create_touch'
      create_touch_action_params_supported?(action_params)
    when 'cancel_touches'
      cancel_touches_action_params_supported?(action_params, 'conversation')
    else
      true
    end
  end

  def new_touch_plan_actions_not_supported
    current_actions = legacy_touch_plan_actions(actions)
    return if current_actions.blank? || errors[:actions].present?
    return if persisted_legacy_touch_plan_actions_unchanged?(current_actions)

    errors.add(:actions, LEGACY_TOUCH_PLAN_ACTION_ERROR)
  end

  def persisted_legacy_touch_plan_actions_unchanged?(current_actions)
    return false unless persisted? && event_name == attribute_in_database('event_name')

    persisted_actions = legacy_touch_plan_actions(attribute_in_database('actions')).tally
    current_actions.all? do |action|
      remaining = persisted_actions[action].to_i
      persisted_actions[action] = remaining - 1
      remaining.positive?
    end
  end

  def legacy_touch_plan_actions(value)
    Array(value).select do |action|
      action_name = action['action_name'].to_s
      next true if action_name == LEGACY_TOUCH_PLAN_ACTION
      next false unless action_name == LEGACY_TOUCH_PLAN_CANCEL_ACTION

      normalized_cancel_touches_plan_param(action['action_params']).present?
    end
  end

  def crm_stage_references_active
    return unless crm_entity_kind == 'deal'
    return if account.blank?
    return if deactivating_without_definition_changes?

    validate_crm_stage_condition_references
    validate_crm_stage_action_references
  end

  def deactivating_without_definition_changes?
    return false unless persisted?
    return false unless active == false

    (changed_attribute_names_to_save.map(&:to_s) - ['active']).blank?
  end

  def validate_crm_stage_condition_references
    Array(conditions).each_with_index do |condition, condition_index|
      next unless condition['attribute_key'].to_s == 'stage_id'
      next if condition['filter_operator'].to_s.in?(%w[is_present is_not_present])

      Array(condition['values']).each_with_index do |value, value_index|
        next if value.to_s.strip.blank?
        next if active_crm_stage_reference?(value)

        add_stage_reference_error(:conditions, "conditions[#{condition_index}].values[#{value_index}]")
      end
    end
  end

  def validate_crm_stage_action_references
    Array(actions).each_with_index do |action, action_index|
      next unless action['action_name'].to_s == 'change_deal_stage'

      value = normalized_action_param(action['action_params'])
      next if value.blank?
      next if active_crm_stage_reference?(value)

      add_stage_reference_error(:actions, "actions[#{action_index}].action_params[0]")
    end
  end

  def active_crm_stage_reference?(value)
    stage_id = normalized_reference_id(value)
    return false if stage_id.blank?

    account.crm_stages.active.exists?(id: stage_id)
  end

  def normalized_reference_id(value)
    value = value.to_s.strip
    return if value.blank?
    return unless value.match?(/\A\d+\z/)

    value
  end

  def add_stage_reference_error(attribute, path)
    errors.add(
      attribute,
      :archived_or_deleted_stage_reference,
      message: STAGE_REFERENCE_ERROR_MESSAGE,
      code: STAGE_REFERENCE_ERROR_CODE,
      path: path
    )
  end

  def touch_plan_action_params_supported?(action_params, entity_kind)
    reminder_group = account.reminder_groups.kept.find_by(id: normalized_action_param(action_params))
    reminder_group.present? && reminder_group.entity_kind_supported?(entity_kind)
  end

  def cancel_touches_action_params_supported?(action_params, entity_kind)
    value = normalized_cancel_touches_plan_param(action_params)
    return true if value.blank?

    reminder_group = account.reminder_groups.kept.find_by(id: value)
    reminder_group.present? && reminder_group.entity_kind_supported?(entity_kind)
  end

  def create_touch_action_params_supported?(action_params)
    params = normalized_action_hash(action_params)
    return false if params.blank?
    return false unless create_touch_content_supported?(params)
    return false unless create_touch_timing_supported?(params)
    return false unless create_touch_post_delivery_action_supported?(params)

    true
  end

  def create_touch_post_delivery_action_supported?(params)
    action = params[:post_delivery_action].to_s.presence
    return true if action.blank?
    return false unless conversation_event?
    return false unless action.in?(Reminder::POST_DELIVERY_ACTIONS)
    return false unless (params[:action_type].presence || 'send_message').to_s == 'send_message'

    params[:repeat_mode].blank? || params[:repeat_mode].to_s == 'once'
  end

  def create_touch_content_supported?(params) # rubocop:disable Metrics/AbcSize, Metrics/CyclomaticComplexity
    action_type = params[:action_type].presence || 'send_message'
    return true if action_type.to_s == 'ai_agent_wakeup'

    content_kind = params[:content_kind].presence || 'free_text'
    text_mode = Reminders::TextModeResolver.call(
      action_type: action_type,
      body: params[:body],
      instructions: params[:instructions],
      text_mode: params[:text_mode]
    )

    return params[:instructions].to_s.strip.present? if text_mode.to_s == 'agent'
    return params[:template_params].respond_to?(:to_h) && params[:template_params].to_h.present? if content_kind.to_s == 'channel_template'

    params[:body].to_s.strip.present? || Array(params[:attachments]).any?
  end

  def create_touch_timing_supported?(params) # rubocop:disable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
    return false unless delay_minutes_supported?(params[:delay_minutes])
    return false unless repeat_mode_supported?(params[:repeat_mode])
    return false if params[:timing_mode].to_s == 'relative' && params[:relative_anchor].blank?
    return false if params[:timing_mode].to_s == 'relative' && params[:relative_offset_seconds].blank?
    return false if params[:timing_mode].to_s == 'relative' && params[:repeat_mode].present? && params[:repeat_mode].to_s != 'once'
    return false if fixed_time_of_day_timing?(params) && params[:relative_time_of_day].to_s !~ Reminder::RELATIVE_TIME_OF_DAY_FORMAT

    true
  end

  def fixed_time_of_day_timing?(params)
    params[:timing_mode].to_s == 'relative' &&
      params[:relative_time_mode].to_s == Reminder::RELATIVE_TIME_MODE_FIXED_TIME_OF_DAY
  end

  def repeat_mode_supported?(value)
    value.blank? || value.to_s.in?(Reminder.repeat_modes.keys)
  end

  def optional_reference_supported?(scope, action_params)
    value = normalized_optional_action_param(action_params)
    return true if value.nil?

    scope.exists?(id: value)
  end

  def normalized_action_param(action_params)
    raw = first_action_param(action_params)
    raw = raw.with_indifferent_access if raw.is_a?(Hash)
    value = raw.is_a?(Hash) ? (raw[:id] || raw[:reminder_group_id] || raw[:touch_plan_id]) : raw
    value.to_s.presence
  end

  def normalized_action_hash(action_params)
    value = first_action_param(action_params)
    return unless value.is_a?(Hash)

    value.with_indifferent_access
  end

  def normalized_cancel_touches_plan_param(action_params)
    params = normalized_action_hash(action_params)
    value = if params.present?
              params[:reminder_group_id] || params[:touch_plan_id]
            else
              normalized_action_param(action_params)
            end

    value = value.to_s.strip
    return nil if value.blank? || value == 'nil'

    value
  end

  def normalized_optional_action_param(action_params)
    value = first_action_param(action_params).to_s.strip
    return nil if value.blank? || value == 'nil'

    value
  end

  def first_action_param(action_params)
    value = action_params
    value = value.to_unsafe_h if value.is_a?(ActionController::Parameters)
    value = value.to_h if value.respond_to?(:to_h) && !value.is_a?(Hash) && !value.is_a?(Array)
    return value if value.is_a?(Hash)
    return value.first if value.is_a?(Array)

    value
  end

  def delay_minutes_supported?(value)
    return true if value.blank?

    Integer(value) >= 0
  rescue ArgumentError, TypeError
    false
  end

  def conversation_event?
    event_name.in?(CONVERSATION_EVENT_NAMES)
  end

  def supported_event_name?
    event_name.in?(SUPPORTED_EVENT_NAMES)
  end

  def event_name_supported
    return unless validating_event_name_constraints?
    return if supported_event_name?

    errors.add(:event_name, 'Automation event not supported.')
  end

  # rubocop:disable Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
  def feature_enabled_for_event
    return unless validating_event_name_constraints?
    return if account.blank?
    return unless appointment_event? || crm_event?

    feature_name =
      if appointment_event?
        'scheduling'
      elsif crm_entity_kind == 'deal'
        'crm_deals'
      else
        'crm_tasks'
      end

    return if account.feature_enabled?(feature_name)

    errors.add(:event_name, "Automation event requires #{feature_name} feature.")
  end
  # rubocop:enable Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity

  def validating_event_name_constraints?
    new_record? || will_save_change_to_event_name?
  end
end
# rubocop:enable Metrics/ClassLength

AutomationRule.include_mod_with('Audit::AutomationRule')
AutomationRule.prepend_mod_with('AutomationRule')

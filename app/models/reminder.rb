# == Schema Information
#
# Table name: reminders
#
#  id                          :bigint           not null, primary key
#  action_type                 :integer          default("send_message"), not null
#  attachments                 :jsonb            not null
#  attempts_count              :integer          default(0), not null
#  auto_cancel_on_incoming     :boolean          default(FALSE), not null
#  body                        :text
#  cancelled_at                :datetime
#  completed_at                :datetime
#  content_kind                :integer          default("free_text"), not null
#  fingerprint                 :string
#  instructions                :text
#  last_error                  :text
#  last_materialized_anchor_at :datetime
#  manual_schedule_override    :boolean          default(FALSE), not null
#  metadata                    :jsonb            not null
#  post_delivery_action        :string
#  processing_started_at       :datetime
#  relative_anchor             :string
#  relative_offset_seconds     :integer          default(0), not null
#  relative_time_mode          :string           default("inherit_anchor_time"), not null
#  relative_time_of_day        :string
#  remindable_type             :string
#  repeat_mode                 :integer          default("once"), not null
#  repeat_until_at             :datetime
#  response_action             :string
#  response_button_index       :integer
#  schedule_revision           :integer          default(0), not null
#  scheduled_at                :datetime
#  status                      :integer          default("draft"), not null
#  template_params             :jsonb            not null
#  text_mode                   :integer          default("static"), not null
#  timezone                    :string           default("UTC"), not null
#  timing_mode                 :integer          default("absolute"), not null
#  created_at                  :datetime         not null
#  updated_at                  :datetime         not null
#  account_id                  :bigint           not null
#  conversation_id             :bigint
#  creator_id                  :bigint
#  owner_id                    :bigint
#  remindable_id               :bigint
#  reminder_group_id           :bigint
#  target_contact_id           :bigint
#  target_contact_inbox_id     :bigint
#  target_conversation_id      :bigint
#  target_inbox_id             :bigint
#
# Indexes
#
#  idx_reminders_on_account_fingerprint        (account_id,fingerprint)
#  idx_reminders_on_account_owner_scheduled    (account_id,owner_id,scheduled_at)
#  idx_reminders_on_account_repeat_scheduled   (account_id,repeat_mode,scheduled_at)
#  idx_reminders_on_account_status_scheduled   (account_id,status,scheduled_at)
#  index_reminders_on_account_id               (account_id)
#  index_reminders_on_conversation_id          (conversation_id)
#  index_reminders_on_creator_id               (creator_id)
#  index_reminders_on_owner_id                 (owner_id)
#  index_reminders_on_remindable               (remindable_type,remindable_id)
#  index_reminders_on_reminder_group_id        (reminder_group_id)
#  index_reminders_on_target_contact_id        (target_contact_id)
#  index_reminders_on_target_contact_inbox_id  (target_contact_inbox_id)
#  index_reminders_on_target_conversation_id   (target_conversation_id)
#  index_reminders_on_target_inbox_id          (target_inbox_id)
#
# Foreign Keys
#
#  fk_rails_...  (account_id => accounts.id)
#  fk_rails_...  (conversation_id => conversations.id)
#  fk_rails_...  (creator_id => users.id)
#  fk_rails_...  (owner_id => users.id)
#  fk_rails_...  (reminder_group_id => reminder_groups.id)
#  fk_rails_...  (target_contact_id => contacts.id)
#  fk_rails_...  (target_contact_inbox_id => contact_inboxes.id)
#  fk_rails_...  (target_conversation_id => conversations.id)
#  fk_rails_...  (target_inbox_id => inboxes.id)
#
# rubocop:disable Metrics/ClassLength
class Reminder < ApplicationRecord
  include AccountStorageLimitable

  OPEN_STATUSES = %w[draft pending processing].freeze
  DUPLICATE_OPEN_TOUCH_ERROR = :duplicate_open_touch
  DUPLICATE_OPEN_TOUCH_MESSAGE = 'An open touch with the same content already exists'.freeze
  PROCESSING_CLAIM_KEY = 'processing_claim_token'.freeze
  DELIVERY_MATERIALIZED_MESSAGE_ID_KEY = 'delivery_materialized_message_id'.freeze
  DELIVERY_DISPATCHED_MESSAGE_ID_KEY = 'delivery_dispatched_message_id'.freeze
  DELIVERY_DISPATCH_STARTED_MESSAGE_ID_KEY = 'delivery_dispatch_started_message_id'.freeze
  DELIVERY_STAGE_KEY = 'delivery_stage'.freeze
  DELIVERY_STAGE_UPDATED_AT_KEY = 'delivery_stage_updated_at'.freeze
  DELIVERY_FAILURE_CATEGORY_KEY = 'delivery_failure_category'.freeze
  CAPTAIN_FOLLOW_UP_DELIVERY_SUPPRESSED_KEY = 'captain_follow_up_delivery_suppressed'.freeze
  DELIVERY_STAGES = %w[materialized provider_accepted provider_unknown retry_scheduled delivered read failed template_rejected].freeze
  DELIVERY_STAGE_RANKS = {
    'materialized' => 0,
    'provider_unknown' => 1,
    'retry_scheduled' => 1,
    'provider_accepted' => 2,
    'delivered' => 3,
    'read' => 4,
    'failed' => 4,
    'template_rejected' => 4
  }.freeze
  DELIVERY_TERMINAL_STAGES = %w[read failed template_rejected].freeze
  DEFAULT_DELIVERY_ERROR = 'Provider delivery failed'.freeze
  POST_DELIVERY_ACTION_MESSAGE_ID_KEY = 'post_delivery_action_message_id'.freeze
  POST_DELIVERY_ACTION_EXECUTED_AT_KEY = 'post_delivery_action_executed_at'.freeze
  POST_DELIVERY_ACTION_RESOLVE_CONVERSATION = 'resolve_conversation'.freeze
  POST_DELIVERY_ACTIONS = [POST_DELIVERY_ACTION_RESOLVE_CONVERSATION].freeze
  RESPONSE_ACTION_CONFIRM_APPOINTMENT = 'confirm_appointment'.freeze
  RESPONSE_ACTIONS = [RESPONSE_ACTION_CONFIRM_APPOINTMENT].freeze
  POST_DELIVERY_AUDIT_SOURCE_KEY = 'post_delivery_audit_source'.freeze
  POST_DELIVERY_AUTOMATION_RULE_ID_KEY = 'post_delivery_automation_rule_id'.freeze
  AUTOMATION_EVENT_NAME_KEY = 'automation_event_name'.freeze
  AUTOMATION_TRIGGER_MESSAGE_ID_KEY = 'automation_trigger_message_id'.freeze
  AUTOMATION_ACTION_KEY = 'automation_action_key'.freeze
  AUTOMATION_ACTION_SIGNATURE_KEY = 'automation_action_signature'.freeze
  ROUTE_ERROR_CODE_KEY = 'route_error_code'.freeze
  TRANSIENT_METADATA_KEYS = [
    PROCESSING_CLAIM_KEY,
    DELIVERY_MATERIALIZED_MESSAGE_ID_KEY,
    DELIVERY_DISPATCHED_MESSAGE_ID_KEY,
    DELIVERY_DISPATCH_STARTED_MESSAGE_ID_KEY,
    DELIVERY_STAGE_KEY,
    DELIVERY_STAGE_UPDATED_AT_KEY,
    DELIVERY_FAILURE_CATEGORY_KEY,
    CAPTAIN_FOLLOW_UP_DELIVERY_SUPPRESSED_KEY,
    POST_DELIVERY_ACTION_MESSAGE_ID_KEY,
    POST_DELIVERY_ACTION_EXECUTED_AT_KEY
  ].freeze
  APPOINTMENT_PROVIDER_RETRY_KEY = 'appointment_provider_retry'.freeze
  INTERNAL_METADATA_KEYS = (
    TRANSIENT_METADATA_KEYS + [
      POST_DELIVERY_AUDIT_SOURCE_KEY,
      POST_DELIVERY_AUTOMATION_RULE_ID_KEY,
      AUTOMATION_EVENT_NAME_KEY,
      AUTOMATION_TRIGGER_MESSAGE_ID_KEY,
      AUTOMATION_ACTION_KEY,
      AUTOMATION_ACTION_SIGNATURE_KEY,
      ROUTE_ERROR_CODE_KEY,
      APPOINTMENT_PROVIDER_RETRY_KEY,
      'captain_playground'
    ]
  ).freeze
  RELATIVE_TIME_MODE_INHERIT_ANCHOR_TIME = 'inherit_anchor_time'.freeze
  RELATIVE_TIME_MODE_FIXED_TIME_OF_DAY = 'fixed_time_of_day'.freeze
  RELATIVE_TIME_MODES = [
    RELATIVE_TIME_MODE_INHERIT_ANCHOR_TIME,
    RELATIVE_TIME_MODE_FIXED_TIME_OF_DAY
  ].freeze
  RELATIVE_TIME_OF_DAY_FORMAT = /\A(?:[01]\d|2[0-3]):[0-5]\d\z/
  CONVERSATION_RELATIVE_ANCHORS = %w[
    conversation.created_at
    conversation.last_activity_at
    conversation.last_incoming_message_at
    conversation.last_outgoing_message_at
    conversation.waiting_since
  ].freeze
  CONVERSATION_DYNAMIC_RELATIVE_ANCHORS = (
    CONVERSATION_RELATIVE_ANCHORS - ['conversation.created_at']
  ).freeze
  RELATIVE_ANCHORS = %w[
    touch.created_at
    appointment.created_at
    appointment.starts_at
    appointment.ends_at
    task.created_at
    task.due_at
    deal.created_at
    deal.expected_close_on
  ].concat(CONVERSATION_RELATIVE_ANCHORS).freeze

  belongs_to :account
  belongs_to :creator, class_name: 'User', optional: true
  belongs_to :owner, class_name: 'User', optional: true
  belongs_to :conversation, optional: true
  belongs_to :target_inbox, class_name: 'Inbox', optional: true
  belongs_to :target_contact, class_name: 'Contact', optional: true
  belongs_to :target_contact_inbox, class_name: 'ContactInbox', optional: true
  belongs_to :target_conversation, class_name: 'Conversation', optional: true
  belongs_to :reminder_group, optional: true
  belongs_to :remindable, polymorphic: true, optional: true

  attr_accessor :internal_captain_follow_up_write

  has_one :confirmation_request, dependent: :nullify

  has_many_attached :files
  account_storage_attachments :files

  enum :status, {
    draft: 0,
    pending: 1,
    processing: 2,
    completed: 3,
    cancelled: 4,
    failed: 5
  }
  enum :action_type, {
    send_message: 0,
    ai_agent_wakeup: 1,
    captain_follow_up: 2
  }
  enum :content_kind, {
    free_text: 0,
    channel_template: 1
  }
  enum :text_mode, {
    static: 0,
    dynamic: 1,
    agent: 2
  }
  enum :timing_mode, {
    absolute: 0,
    relative: 1
  }
  enum :repeat_mode, {
    once: 0,
    daily: 1,
    weekly: 2,
    monthly: 3,
    weekdays: 4
  }

  validates :timezone, inclusion: { in: TZInfo::Timezone.all_identifiers }
  validates :idempotency_key, uniqueness: { scope: :account_id }, allow_nil: true
  validates :relative_time_mode, inclusion: { in: RELATIVE_TIME_MODES }
  validates :relative_anchor, inclusion: { in: RELATIVE_ANCHORS }, allow_blank: true
  validates :post_delivery_action, inclusion: { in: POST_DELIVERY_ACTIONS }, allow_blank: true
  validates :response_action, inclusion: { in: RESPONSE_ACTIONS }, allow_blank: true
  validate :validate_account_matches
  validate :validate_target_associations
  validate :validate_json_field_shapes
  validate :validate_content_requirements
  validate :validate_captain_follow_up_requirements
  validate :validate_delivery_policy, unless: :owner_sync_update?
  validate :validate_repeat_requirements
  validate :validate_post_delivery_action
  validate :validate_response_action, unless: :owner_sync_update?
  validate :validate_relative_time_of_day
  validate :validate_open_duplicate_absence, unless: :owner_sync_update?

  before_validation :normalize_json_fields, unless: :owner_sync_update?
  before_validation :preserve_internal_metadata, unless: :owner_sync_update?
  before_validation :stamp_playground_delivery_policy, on: :create
  before_validation :normalize_text_mode, unless: :owner_sync_update?
  before_validation :sync_account_from_associations, unless: :owner_sync_update?
  before_validation :hydrate_target_defaults, unless: :owner_sync_update?
  before_validation :assign_owner_default, on: :create
  before_validation :pick_captain_writer, on: :create
  before_validation :normalize_repeat_fields, unless: :owner_sync_update?
  before_validation :normalize_relative_time_fields, unless: :owner_sync_update?
  before_validation :materialize_schedule, unless: :owner_sync_update?
  before_validation :assign_default_status, unless: :owner_sync_update?
  before_validation :refresh_fingerprint, unless: :owner_sync_update?
  before_save :increment_schedule_revision, if: :will_save_change_to_scheduled_at?
  after_create :retain_attachment_blobs
  after_save :reset_route_metadata_write

  scope :ordered, -> { order(scheduled_at: :asc, created_at: :asc, id: :asc) }
  scope :open_statuses, -> { where(status: OPEN_STATUSES) }
  scope :active_delivery_or_open, lambda {
    open_statuses.or(
      where(status: %w[processing completed]).where(
        [
          "metadata ->> '#{DELIVERY_MATERIALIZED_MESSAGE_ID_KEY}' IS NOT NULL",
          "COALESCE(metadata ->> '#{DELIVERY_STAGE_KEY}', '') IN (?)"
        ].join(' AND '),
        %w[materialized retry_scheduled provider_unknown]
      )
    )
  }
  scope :due, -> { where('scheduled_at <= ?', Time.current) }

  def ready_for_pending?
    scheduled_at.present? && route_resolved? && content_ready?
  end

  def mark_route_reassignment_required!
    @route_metadata_write = true
    self.status = :draft
    self.last_error = Reminders::TargetRouteResolver::ROUTE_REASSIGNMENT_MESSAGE
    self.metadata = metadata.to_h.merge(
      ROUTE_ERROR_CODE_KEY => Reminders::TargetRouteResolver::ROUTE_REASSIGNMENT_REQUIRED
    )
  end

  def clear_route_error!
    return unless metadata.to_h.key?(ROUTE_ERROR_CODE_KEY) ||
                  last_error == Reminders::TargetRouteResolver::ROUTE_REASSIGNMENT_MESSAGE

    @route_metadata_write = true
    self.metadata = metadata.to_h.except(ROUTE_ERROR_CODE_KEY)
    self.last_error = nil
  end

  def route_reassignment_required?
    metadata.to_h[ROUTE_ERROR_CODE_KEY] == Reminders::TargetRouteResolver::ROUTE_REASSIGNMENT_REQUIRED
  end

  def approve!
    return approve_unsaved! unless persisted?

    with_lock do
      reload
      next unless draft? || failed?

      raise_invalid_record! unless ready_for_pending?
      with_internal_metadata_write do
        update!(
          status: :pending,
          cancelled_at: nil,
          processing_started_at: nil,
          last_error: nil,
          metadata: metadata.to_h.except(*TRANSIENT_METADATA_KEYS)
        )
      end
    end
    self
  end

  def cancel!(reason = nil)
    return cancel_unsaved!(reason) unless persisted?

    with_lock do
      reload
      next unless OPEN_STATUSES.include?(status)
      next if delivery_materialized?

      update!(
        status: :cancelled,
        cancelled_at: Time.current,
        processing_started_at: nil,
        last_error: reason.presence || last_error
      )
    end
    self
  end

  def mark_processing!
    claim_token = SecureRandom.uuid
    claim_metadata = metadata.to_h.except(*TRANSIENT_METADATA_KEYS)
    with_internal_metadata_write do
      update!(
        status: :processing,
        processing_started_at: Time.current,
        last_error: nil,
        metadata: claim_metadata.merge(PROCESSING_CLAIM_KEY => claim_token)
      )
    end
    claim_token
  end

  def complete_captain_follow_up_without_delivery!(processing_claim:)
    return false unless captain_follow_up?

    completed = false
    with_lock do
      reload
      next unless processing? && processing_claim_token == processing_claim.to_s
      next if delivery_materialized?

      with_internal_metadata_write do
        update!(
          status: :completed,
          completed_at: Time.current,
          processing_started_at: nil,
          metadata: metadata.to_h.except(PROCESSING_CLAIM_KEY)
        )
      end
      completed = true
    end
    completed
  end

  def processing_claim_token
    metadata.to_h[PROCESSING_CLAIM_KEY].presence
  end

  def delivery_materialized?
    processing? && metadata.to_h[DELIVERY_MATERIALIZED_MESSAGE_ID_KEY].present?
  end

  def delivery_materialized_for?(message_id)
    metadata.to_h[DELIVERY_MATERIALIZED_MESSAGE_ID_KEY].to_s == message_id.to_s
  end

  def post_delivery_conversation
    return unless remindable.is_a?(Conversation)
    return unless conversation_id == remindable.id
    return unless target_conversation_id == remindable.id

    remindable
  end

  def mark_automation_provenance!(automation_rule, trigger_message: nil, action_key: nil, action_signature: nil)
    unless automation_rule.is_a?(AutomationRule) && automation_rule.account_id == account_id
      raise ArgumentError, 'Automation rule must belong to the reminder account'
    end

    validate_automation_trigger_message!(trigger_message)
    provenance = automation_provenance(automation_rule, trigger_message, action_key, action_signature)

    with_internal_metadata_write do
      update!(metadata: metadata.to_h.merge(provenance))
    end
  end

  def mark_delivery_materialized!(message_id)
    with_internal_metadata_write do
      update!(metadata: metadata.to_h.merge(
        DELIVERY_MATERIALIZED_MESSAGE_ID_KEY => message_id,
        DELIVERY_STAGE_KEY => 'materialized',
        DELIVERY_STAGE_UPDATED_AT_KEY => Time.current.iso8601
      ))
    end
  end

  def delivery_stage
    metadata.to_h[DELIVERY_STAGE_KEY].presence
  end

  def delivery_dispatched_for?(message_id)
    metadata.to_h[DELIVERY_DISPATCHED_MESSAGE_ID_KEY].to_s == message_id.to_s
  end

  def delivery_dispatch_started_for?(message_id)
    metadata.to_h[DELIVERY_DISPATCH_STARTED_MESSAGE_ID_KEY].to_s == message_id.to_s
  end

  def mark_delivery_dispatch_started!(message_id)
    return false unless captain_follow_up? && delivery_materialized_for?(message_id)
    return false if delivery_dispatched_for?(message_id) || captain_follow_up_delivery_suppressed?

    with_internal_metadata_write do
      update!(metadata: metadata.to_h.merge(DELIVERY_DISPATCH_STARTED_MESSAGE_ID_KEY => message_id))
    end
    true
  end

  def mark_delivery_dispatched!(message_id, stage: 'provider_accepted')
    raise ArgumentError, 'Invalid delivery stage' unless stage.in?(DELIVERY_STAGES)

    effective_stage = delivery_stage_transition_allowed?(delivery_stage, stage) ? stage : delivery_stage
    with_internal_metadata_write do
      update!(
        processing_started_at: nil,
        metadata: metadata.to_h.except(PROCESSING_CLAIM_KEY).merge(
          DELIVERY_DISPATCHED_MESSAGE_ID_KEY => message_id,
          DELIVERY_STAGE_KEY => effective_stage,
          DELIVERY_STAGE_UPDATED_AT_KEY => Time.current.iso8601
        )
      )
    end
  end

  def suppress_captain_follow_up_delivery!(message_id:, reason:)
    return false unless captain_follow_up? && delivery_materialized_for?(message_id)
    return false if delivery_dispatched_for?(message_id) && delivery_stage != 'retry_scheduled'
    return false unless processing? || completed?

    with_internal_metadata_write do
      update!(
        status: :cancelled,
        cancelled_at: Time.current,
        processing_started_at: nil,
        last_error: reason,
        metadata: metadata.to_h.merge(CAPTAIN_FOLLOW_UP_DELIVERY_SUPPRESSED_KEY => true)
      )
    end
    true
  end

  def captain_follow_up_delivery_suppressed?
    metadata.to_h[CAPTAIN_FOLLOW_UP_DELIVERY_SUPPRESSED_KEY] == true
  end

  def record_delivery_status!(message_id:, stage:, error: nil)
    raise ArgumentError, 'Invalid delivery stage' unless stage.in?(DELIVERY_STAGES)

    with_lock do
      reload
      next unless delivery_materialized_for?(message_id)

      if delivery_stage_transition_allowed?(delivery_stage, stage)
        persist_delivery_status!(stage, error)
      else
        refine_delivery_error!(stage, error)
      end
    end
  end

  def refine_delivery_error!(stage, error)
    return unless delivery_stage.in?(%w[failed template_rejected]) && stage.in?(%w[failed template_rejected])
    return unless last_error.blank? || last_error == DEFAULT_DELIVERY_ERROR
    return if error.blank? || error == DEFAULT_DELIVERY_ERROR

    update!(last_error: error)
  end

  def persist_delivery_status!(stage, error)
    attributes = metadata.to_h.merge(
      DELIVERY_STAGE_KEY => stage,
      DELIVERY_STAGE_UPDATED_AT_KEY => Time.current.iso8601
    )
    failure_stage = stage.in?(%w[failed template_rejected])
    attributes[DELIVERY_FAILURE_CATEGORY_KEY] = stage if failure_stage
    update_attributes = { metadata: attributes }
    update_attributes[:status] = :failed if failure_stage
    update_attributes[:last_error] = error.presence || DEFAULT_DELIVERY_ERROR if failure_stage
    with_internal_metadata_write { update!(update_attributes) }
  end

  def post_delivery_action_executed_for?(message_id)
    metadata.to_h[POST_DELIVERY_ACTION_MESSAGE_ID_KEY].to_s == message_id.to_s
  end

  def mark_post_delivery_action_executed!(message_id)
    with_internal_metadata_write do
      update!(
        metadata: metadata.to_h.merge(
          POST_DELIVERY_ACTION_MESSAGE_ID_KEY => message_id,
          POST_DELIVERY_ACTION_EXECUTED_AT_KEY => Time.current.iso8601
        )
      )
    end
  end

  def complete!
    update!(
      status: :completed,
      completed_at: Time.current
    )
  end

  def fail!(message, delivery_stage: nil)
    attributes = {
      status: :failed,
      last_error: message,
      attempts_count: attempts_count.to_i + 1
    }
    if delivery_stage.present?
      raise ArgumentError, 'Invalid delivery stage' unless delivery_stage.in?(%w[failed template_rejected])
      return false unless delivery_stage_transition_allowed?(self.delivery_stage, delivery_stage)

      attributes[:metadata] = metadata.to_h.merge(
        DELIVERY_STAGE_KEY => delivery_stage,
        DELIVERY_STAGE_UPDATED_AT_KEY => Time.current.iso8601,
        DELIVERY_FAILURE_CATEGORY_KEY => delivery_stage
      )
    end

    return update!(attributes) if delivery_stage.blank?

    with_internal_metadata_write { update!(attributes) }
  end

  def delivery_stage_transition_allowed?(current_stage, candidate_stage)
    return true if current_stage.blank?
    return false if current_stage.in?(DELIVERY_TERMINAL_STAGES)
    return false if current_stage == 'delivered' && candidate_stage.in?(%w[failed template_rejected])

    DELIVERY_STAGE_RANKS.fetch(candidate_stage) > DELIVERY_STAGE_RANKS.fetch(current_stage)
  end

  def sync_owner!(new_owner_id)
    with_owner_sync_write do
      update!(owner_id: new_owner_id)
    end
  end

  def update_if_editable!
    updated = false
    with_lock do
      next unless editable?

      attributes = yield.with_indifferent_access
      clear_implicit_target_routes!(attributes)
      assign_attributes(attributes)
      Reminders::TargetRouteResolver.new(reminder: self).perform
      save!
      approve! if draft? && ready_for_pending?
      updated = true
    end
    updated
  end

  def clear_implicit_target_routes!(attributes)
    route_changed = attributes.key?(:target_inbox_id) || attributes.key?(:target_contact_id)
    return unless route_changed

    self.target_contact_inbox = nil unless attributes.key?(:target_contact_inbox_id)
    self.target_conversation = nil unless attributes.key?(:target_conversation_id)
  end

  # Re-applies the appointment's current delivery contact in memory (a separate patient's own primary number wins over
  # the shared owner's route) before a route is resolved or a touch is sent; routes of the previous contact are dropped.
  # A touch whose route is already settled (sent, delivering or finished) keeps it.
  def align_notification_contact
    return self unless remindable.is_a?(Scheduling::Appointment)

    route = notification_route
    hydrate_from_appointment(remindable, route: route) if route.contact.present? && target_contact_id != route.contact.id
    self
  end

  # The appointment's current notification route (Reminders::PatientSubjectGuard.notification_route) for this touch's
  # delivery inbox.
  def notification_route
    Reminders::PatientSubjectGuard.notification_route(remindable, inbox: target_inbox)
  end

  # The route of a touch that was materialized, delivered, failed or cancelled is history: later saves (delivery
  # receipts, dispatch marks, completion, merges) keep it even when the appointment notification contact changes.
  def delivery_route_settled?
    persisted? && target_contact.present? && (completed? || failed? || cancelled? || delivery_materialized?)
  end

  def destroy_if_allowed!
    destroyed = false
    with_lock do
      next unless destroyable?

      destroy!
      destroyed = true
    end
    destroyed
  end

  def editable?
    OPEN_STATUSES.include?(status) && !delivery_materialized?
  end

  def destroyable?
    draft? || pending? || failed? || cancelled?
  end

  def renderable_body(conversation: nil, sender: nil)
    if channel_template? && template_params.present?
      resolved_params = renderable_template_params(conversation: conversation, sender: sender)
      resolver = Whatsapp::TemplateLanguageResolver.new(
        reminder: self,
        template_params: template_params,
        conversation: conversation
      )
      switched_body = resolver.render_switched_body(resolved_params)
      return switched_body if switched_body.present?

      if body.blank?
        rendered_tpl_body = resolver.render_template_body(resolved_params)
        return rendered_tpl_body if rendered_tpl_body.present?
      end
    end

    render_text(body, conversation: conversation, sender: sender)
  end

  def renderable_template_params(conversation: nil, sender: nil)
    params = Whatsapp::TemplateLanguageResolver.new(
      reminder: self,
      template_params: template_params,
      conversation: conversation
    ).call
    return params if params['processed_params'].blank?

    params['processed_params'] = render_template_param_value(
      params['processed_params'],
      conversation: conversation,
      sender: sender
    )
    params
  end

  def recurring?
    !once?
  end

  def confirm_appointment_on_reply?
    response_action == RESPONSE_ACTION_CONFIRM_APPOINTMENT
  end

  def fixed_relative_time_of_day?
    relative_time_mode == RELATIVE_TIME_MODE_FIXED_TIME_OF_DAY
  end

  def relative_due_at
    anchor = relative_anchor_time
    materialized_schedule_at(anchor) if anchor
  end

  def relative_schedule_stale?
    return false unless relative? && !manual_schedule_override?

    current_anchor = relative_anchor_time
    return false if current_anchor.blank? && last_materialized_anchor_at.blank?

    current_anchor.blank? || last_materialized_anchor_at.blank? ||
      current_anchor.to_i != last_materialized_anchor_at.to_i
  end

  # rubocop:disable Metrics/CyclomaticComplexity
  def message_sender
    owner || creator || conversation&.assignee || account&.administrators&.order(:id)&.first
  end
  # rubocop:enable Metrics/CyclomaticComplexity

  def open_duplicate_scope
    scope = self.class.where(account_id: account_id, fingerprint: fingerprint, status: self.class.statuses.slice(*OPEN_STATUSES).values)
    persisted? ? scope.where.not(id: id) : scope
  end

  private

  def render_template_param_value(value, conversation:, sender:)
    case value
    when Hash
      value.transform_values { |item| render_template_param_value(item, conversation: conversation, sender: sender) }
    when Array
      value.map { |item| render_template_param_value(item, conversation: conversation, sender: sender) }
    when String
      render_text(value, conversation: conversation, sender: sender)
    else
      value
    end
  end

  def render_text(content, conversation:, sender:)
    Outbound::RenderedTextService.new(
      content: content,
      conversation: conversation || target_conversation || self.conversation,
      contact: rendering_contact,
      inbox: target_inbox,
      account: account,
      sender: sender || message_sender,
      appointment: appointment_context,
      deal: deal_context
    ).render
  end

  # Patient identity belongs to the visit; target_contact remains the delivery recipient.
  def rendering_contact
    appointment = appointment_context
    return target_contact || remindable.try(:contact) unless appointment

    patient = appointment.patient_contact
    patient = nil unless patient&.account_id == account_id
    return patient if patient&.name.present?

    appointment_name_contact(appointment, patient)
  end

  def appointment_name_contact(appointment, patient)
    base = patient || appointment.contact || Contact.new(account_id: account_id)
    return unless base&.account_id == account_id
    return base if appointment.client_first_name.blank? && appointment.client_name.blank?

    build_rendering_contact(base, appointment, patient)
  end

  def build_rendering_contact(base, appointment, patient)
    subject = base.dup
    subject.id = base.id
    subject.name = appointment.client_first_name.presence || appointment.client_name
    subject.last_name = patient&.last_name.presence || appointment.client_last_name.to_s
    subject.middle_name = patient&.middle_name.presence || appointment.client_middle_name.to_s
    # The appointment snapshot replaces the card identity, including imported name parts.
    subject.custom_attributes = subject.custom_attributes.to_h.except('medelement_first_name', 'medelement_last_name', 'medelement_middle_name')
    subject.readonly!
    subject
  end

  def appointment_context
    remindable if remindable.is_a?(Scheduling::Appointment)
  end

  def deal_context
    remindable if remindable.is_a?(Crm::Deal)
  end

  def approve_unsaved!
    raise_invalid_record! unless ready_for_pending?

    update!(status: :pending, cancelled_at: nil, processing_started_at: nil, last_error: nil)
    self
  end

  def cancel_unsaved!(reason)
    update!(
      status: :cancelled,
      cancelled_at: Time.current,
      processing_started_at: nil,
      last_error: reason.presence || last_error
    )
    self
  end

  # rubocop:disable Metrics/CyclomaticComplexity
  def assign_default_status
    return if cancelled? || completed? || failed?

    self.status ||= ready_for_pending? ? :pending : :draft
    self.status = :draft if pending? && !ready_for_pending?
  end
  # rubocop:enable Metrics/CyclomaticComplexity

  def assign_owner_default
    return if owner.present?

    self.owner = case remindable
                 when Conversation, Crm::Task
                   remindable.assignee
                 when Crm::Deal
                   remindable.owner
                 when Scheduling::Appointment
                   remindable.owner || remindable.created_by
                 end
  end

  # Existing readiness rules predate the Captain follow-up port and are retained unchanged.
  # rubocop:disable Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
  def content_ready?
    return target_conversation_id.present? || conversation_id.present? if ai_agent_wakeup? || captain_follow_up?
    return false unless send_message?
    return instructions.present? if agent?
    return template_params.present? if channel_template?

    body.present? || attachments.present? || files.attached?
  end

  # rubocop:enable Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity

  def materialize_schedule
    return unless relative?
    return if manual_schedule_override?

    anchor_time = relative_anchor_time
    if anchor_time.blank?
      self.scheduled_at = nil
      self.status = :draft if status.blank? || pending?
      return
    end

    self.last_materialized_anchor_at = anchor_time
    self.scheduled_at = materialized_schedule_at(anchor_time)
  end

  def materialized_schedule_at(anchor_time)
    candidate = anchor_time + relative_offset_seconds.to_i.seconds
    return candidate unless fixed_relative_time_of_day?
    return candidate unless relative_time_of_day.to_s.match?(RELATIVE_TIME_OF_DAY_FORMAT)

    zone = Time.find_zone(timezone) || Time.zone
    hour, minute = relative_time_of_day.to_s.split(':').map(&:to_i)
    candidate_in_zone = candidate.in_time_zone(zone)
    zone.local(
      candidate_in_zone.year,
      candidate_in_zone.month,
      candidate_in_zone.day,
      hour,
      minute
    )
  end

  def normalize_relative_time_fields
    self.relative_time_mode = relative_time_mode.presence || RELATIVE_TIME_MODE_INHERIT_ANCHOR_TIME
    self.relative_time_of_day = relative_time_of_day.to_s.strip.presence
    self.relative_time_of_day = nil unless fixed_relative_time_of_day?
    self.manual_schedule_override = ActiveModel::Type::Boolean.new.cast(manual_schedule_override)
    self.schedule_revision = schedule_revision.to_i
  end

  def normalize_json_fields
    self.attachments = Array(attachments).compact
    self.template_params = (template_params || {}).to_h
    self.metadata = (metadata || {}).to_h
    self.post_delivery_action = post_delivery_action.presence
  end

  def stamp_playground_delivery_policy
    policy = Outbound::PlaygroundDeliveryPolicy.policy_for(reminder: remindable)
    return if policy.nil?

    self.metadata = metadata.to_h.merge(Outbound::PlaygroundDeliveryPolicy::ATTRIBUTE_KEY => policy.deep_dup)
  end

  def preserve_internal_metadata
    return if @internal_metadata_write

    visible_metadata = metadata.to_h.except(*INTERNAL_METADATA_KEYS)
    stored_keys = INTERNAL_METADATA_KEYS - [ROUTE_ERROR_CODE_KEY]
    stored_metadata = persisted? ? metadata_in_database.to_h.slice(*stored_keys) : {}
    route_metadata = if @route_metadata_write
                       metadata.to_h.slice(ROUTE_ERROR_CODE_KEY)
                     elsif persisted?
                       metadata_in_database.to_h.slice(ROUTE_ERROR_CODE_KEY)
                     else
                       {}
                     end
    self.metadata = visible_metadata.merge(stored_metadata).merge(route_metadata)
  end

  def reset_route_metadata_write
    @route_metadata_write = false
  end

  def with_internal_metadata_write
    previous_value = @internal_metadata_write
    @internal_metadata_write = true
    yield
  ensure
    @internal_metadata_write = previous_value
  end

  def with_owner_sync_write
    previous_value = @owner_sync_write
    @owner_sync_write = persisted? &&
                        (changed_attribute_names_to_save - ['owner_id']).empty? &&
                        attachment_changes.blank? &&
                        !internal_captain_follow_up_write
    yield
  ensure
    @owner_sync_write = previous_value
  end

  def retain_attachment_blobs
    return if attachments.blank?

    files.attach(attachments)
  end

  # A touch with an AI text that nobody has given an agent (staff or an automation rule set it up) is written by the agent the router
  # picks from its instruction. The choice is made once, here, and stored; a touch an agent made already names its writer.
  def pick_captain_writer
    return unless agent? || ai_agent_wakeup?
    return if metadata.to_h['captain_assistant_id'].present?
    return unless defined?(Captain::Routing::WriterPicker) && account.present?

    writer = Captain::Routing::WriterPicker.pick(account: account, instruction: instructions, source: 'touch')
    self.metadata = metadata.to_h.merge('captain_assistant_id' => writer.id) if writer
  end

  def normalize_text_mode
    self.text_mode = Reminders::TextModeResolver.call(
      action_type: action_type,
      body: body,
      instructions: instructions,
      text_mode: text_mode
    )
  end

  def normalize_repeat_fields
    self.repeat_mode ||= :once
    self.repeat_until_at = nil if once?
  end

  # Existing reminder fingerprint construction is preserved unchanged.
  # rubocop:disable Metrics/AbcSize, Metrics/MethodLength
  def refresh_fingerprint
    digest_source = [
      remindable_type,
      remindable_id,
      action_type,
      target_inbox_id,
      target_contact_id,
      target_contact_inbox_id,
      target_conversation_id,
      scheduled_at&.utc&.iso8601,
      timing_mode,
      relative_anchor,
      relative_offset_seconds,
      relative_time_mode,
      relative_time_of_day,
      content_kind,
      text_mode,
      post_delivery_action,
      response_fingerprint,
      body.to_s.strip,
      instructions.to_s.strip,
      template_params.to_json,
      attachments.to_json
    ].join('|')

    self.fingerprint = Digest::SHA256.hexdigest(digest_source)
  end

  # rubocop:enable Metrics/AbcSize, Metrics/MethodLength

  # Existing reminder anchor mapping is preserved unchanged.
  # rubocop:disable Metrics/AbcSize, Metrics/MethodLength, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
  def relative_anchor_time
    case relative_anchor
    when 'touch.created_at'
      # New delayed messages do not have created_at yet during before_validation.
      # Use the current server time so "after creation" touches materialize immediately.
      created_at || Time.current
    when 'appointment.created_at', 'task.created_at', 'deal.created_at'
      remindable.try(:created_at)
    when 'appointment.starts_at'
      remindable.try(:starts_at)
    when 'appointment.ends_at'
      remindable.try(:ends_at)
    when 'task.due_at'
      remindable.try(:due_at)
    when 'deal.expected_close_on'
      remindable.try(:expected_close_on)&.in_time_zone
    when 'conversation.created_at'
      anchor_conversation&.created_at
    when 'conversation.last_activity_at'
      anchor_conversation&.last_activity_at
    when 'conversation.last_incoming_message_at'
      last_conversation_message_at(:incoming)
    when 'conversation.last_outgoing_message_at'
      last_conversation_message_at(:outgoing)
    when 'conversation.waiting_since'
      anchor_conversation&.waiting_since
    end
  end
  # rubocop:enable Metrics/AbcSize, Metrics/MethodLength, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity

  def anchor_conversation
    conversation || (remindable if remindable.is_a?(Conversation)) || target_conversation
  end

  def automation_conversation_id
    conversation_id || (remindable_id if remindable_type == 'Conversation') || target_conversation_id
  end

  def automation_provenance(automation_rule, trigger_message, action_key, action_signature)
    {
      POST_DELIVERY_AUTOMATION_RULE_ID_KEY => automation_rule.id,
      POST_DELIVERY_AUDIT_SOURCE_KEY => 'automation',
      AUTOMATION_EVENT_NAME_KEY => automation_rule.event_name,
      AUTOMATION_TRIGGER_MESSAGE_ID_KEY => trigger_message&.id,
      AUTOMATION_ACTION_KEY => action_key.presence&.to_s,
      AUTOMATION_ACTION_SIGNATURE_KEY => action_signature.presence&.to_s
    }.compact
  end

  def validate_automation_trigger_message!(trigger_message)
    return if trigger_message.blank?
    return if trigger_message.account_id == account_id && trigger_message.conversation_id == automation_conversation_id

    raise ArgumentError, 'Automation trigger message must belong to the reminder conversation'
  end

  def last_conversation_message_at(message_type)
    return if anchor_conversation.blank?

    scope = anchor_conversation.messages
                               .where(account_id: account_id, message_type: Message.message_types.fetch(message_type.to_s), private: false)
                               .reorder(created_at: :desc, id: :desc)
    return scope.limit(1).pick(:created_at) unless message_type.to_s == 'incoming'

    latest = scope.limit(5).to_a.find { |msg| !msg.whatsapp_recoverable_placeholder? }
    return latest.created_at if latest

    scope.where(Message.non_placeholder_message_sql).limit(1).pick(:created_at)
  end

  # Existing route resolution behavior predates Captain follow-ups and is retained unchanged.
  # rubocop:disable Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
  def route_resolved?
    return false if route_reassignment_required?
    return target_conversation_id.present? || conversation_id.present? if ai_agent_wakeup? || captain_follow_up?

    return false if target_inbox_id.blank?
    return true if target_contact_inbox_id.present?
    return true if active_target_conversation?
    return false if target_contact.blank?

    Campaigns::TargetResolver.new(inbox: target_inbox, contact: target_contact).resolve.present?
  end

  # rubocop:enable Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity

  def active_target_conversation?
    target_conversation.present? && !target_conversation.resolved? &&
      target_conversation.inbox_id == target_inbox_id &&
      target_conversation.contact_id == target_contact_id
  end

  def sync_account_from_associations
    self.account ||= remindable.try(:account) || conversation&.account || target_inbox&.account
  end

  def hydrate_target_defaults
    return if remindable.blank?

    case remindable
    when Conversation
      hydrate_from_conversation(remindable)
    when Crm::Deal
      hydrate_from_deal(remindable)
    when Crm::Task
      hydrate_from_task(remindable)
    when Scheduling::Appointment
      hydrate_from_appointment(remindable)
    end
  end

  def hydrate_from_appointment(appointment, route: nil)
    # A settled route keeps its contact; only associations that no longer belong to that contact are dropped.
    return clear_stale_contact_routes(target_contact) if delivery_route_settled?

    route ||= Reminders::PatientSubjectGuard.notification_route(appointment, inbox: target_inbox)
    hydrate_from_current_entity_contact(contact: route.contact, conversation: route.conversation || appointment.conversation)
  end

  def hydrate_from_conversation(record)
    return if record.blank?

    hydrate_source_conversation(record)
    hydrate_delivery_from_conversation(record)
  end

  def hydrate_source_conversation(record)
    self.conversation ||= record
  end

  def hydrate_delivery_from_conversation(record)
    self.target_inbox ||= record.inbox
    self.target_contact ||= record.contact
    return unless source_matches_delivery_target?(record)

    self.target_conversation ||= record
    self.target_contact_inbox ||= record.contact_inbox
  end

  def source_matches_delivery_target?(record)
    target_inbox_id == record.inbox_id && target_contact_id == record.contact_id
  end

  def hydrate_from_deal(deal)
    hydrate_from_current_entity_contact(
      contact: deal.primary_contact || deal.contacts.first,
      conversation: deal.originating_conversation
    )
  end

  def hydrate_from_current_entity_contact(contact:, conversation:)
    return hydrate_from_conversation(conversation) if contact.blank?

    self.target_contact = contact
    self.target_inbox ||= conversation&.inbox
    clear_stale_contact_routes(contact)
    hydrate_from_conversation(conversation) if conversation&.contact_id == contact.id
  end

  def clear_stale_contact_routes(contact)
    self.conversation = nil if self.conversation&.contact_id != contact.id
    self.target_conversation = nil if target_conversation&.contact_id != contact.id
    self.target_contact_inbox = nil if target_contact_inbox&.contact_id != contact.id
  end

  def hydrate_from_task(task)
    hydrate_from_conversation(task.originating_conversation) if task.originating_conversation.present?
    self.target_contact ||= task.deal&.contacts&.first
  end

  def validate_account_matches
    validate_account_match(:creator, creator)
    validate_account_match(:owner, owner)
    validate_account_match(:conversation, conversation)
    validate_account_match(:target_inbox, target_inbox)
    validate_account_match(:target_contact, target_contact)
    validate_account_match(:target_contact_inbox, target_contact_inbox)
    validate_account_match(:target_conversation, target_conversation)
    validate_account_match(:reminder_group, reminder_group)
    validate_account_match(:remindable, remindable)
  end

  def validate_target_associations
    validate_consistent_target(:target_contact, target_contact_id, target_contact_inbox&.contact_id, target_conversation&.contact_id)
    validate_consistent_target(:target_inbox, target_inbox_id, target_contact_inbox&.inbox_id, target_conversation&.inbox_id)
    validate_consistent_target(:target_contact_inbox, target_contact_inbox_id, target_conversation&.contact_inbox_id)
  end

  def validate_consistent_target(attribute, *ids)
    return if ids.compact.uniq.length <= 1

    errors.add(attribute, 'must match the other target associations')
  end

  def validate_json_field_shapes
    errors.add(:attachments, 'must be an array') unless attachments.is_a?(Array)
    errors.add(:template_params, 'must be an object') unless template_params.is_a?(Hash)
    errors.add(:metadata, 'must be an object') unless metadata.is_a?(Hash)
  end

  # rubocop:disable Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
  def validate_account_match(attribute_name, record)
    return if record.blank? || account.blank?
    return if record.is_a?(User) && user_valid_for_account_match?(attribute_name, record)
    return if record.is_a?(ContactInbox) && record.inbox&.account_id == account_id
    return if record.respond_to?(:account_id) && record.account_id == account_id
    return if record.is_a?(ReminderGroup) && record.account_id == account_id

    errors.add(attribute_name, 'must belong to the current account')
  end
  # rubocop:enable Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity

  def user_valid_for_account_match?(attribute_name, record)
    historical_user_on_cancelled_touch?(attribute_name, record) || account.users.exists?(id: record.id)
  end

  def historical_user_on_cancelled_touch?(attribute_name, record)
    foreign_key = "#{attribute_name}_id"
    persisted? &&
      cancelled? &&
      !will_save_change_to_account_id? &&
      !will_save_change_to_attribute?(foreign_key) &&
      record.id.present? &&
      record.id == attribute_in_database(foreign_key)
  end

  # Existing TouchPlan content checks are retained unchanged.
  # rubocop:disable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
  def validate_content_requirements
    return unless send_message?

    if agent? && instructions.blank?
      errors.add(:instructions, 'must be present for agent touches')
    elsif channel_template? && template_params.blank?
      errors.add(:template_params, 'must be present for channel template touches')
    elsif free_text? && template_params.present?
      errors.add(:template_params, 'must be blank for free-text touches')
    elsif free_text? && !agent? && body.blank? && attachments.blank? && !files.attached?
      errors.add(:body, 'must be present for message touches')
    end
  end

  # rubocop:enable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity

  def validate_captain_follow_up_requirements
    return unless captain_follow_up?

    validate_follow_up_write_permission
    follow_up = captain_follow_up_metadata
    return unless valid_captain_follow_up_metadata?(follow_up)

    identifiers_changed = captain_follow_up_identifiers_changed?(follow_up)
    validate_captain_follow_up_key_and_policy(follow_up, identifiers_changed)
    validate_follow_up_records(follow_up) if follow_up_records_changed?(identifiers_changed)
  end

  def validate_follow_up_write_permission
    return unless (new_record? || will_save_change_to_action_type?) && !internal_captain_follow_up_write

    errors.add(:action_type, 'is reserved for Captain follow-up scheduling')
  end

  def captain_follow_up_metadata
    metadata.to_h.deep_stringify_keys['captain_follow_up']
  end

  def valid_captain_follow_up_metadata?(follow_up)
    valid = follow_up.is_a?(Hash) && follow_up['assistant_id'].present? &&
            follow_up['anchor_message_id'].present? && follow_up['step_index'].present?
    errors.add(:metadata, 'must include Captain follow-up identifiers') unless valid
    valid
  end

  def captain_follow_up_identifiers_changed?(follow_up)
    return false unless persisted?

    original = self.class.attribute_types['metadata'].deserialize(attribute_in_database('metadata')).to_h.deep_stringify_keys
    original['captain_follow_up'] != follow_up
  end

  def validate_captain_follow_up_key_and_policy(follow_up, identifiers_changed)
    expected_key = "captain_follow_up:#{follow_up['assistant_id']}:#{follow_up['anchor_message_id']}:#{follow_up['step_index']}"
    errors.add(:metadata, 'Captain follow-up identifiers cannot be changed') if identifiers_changed
    errors.add(:idempotency_key, 'does not match the Captain follow-up step') unless idempotency_key == expected_key
    errors.add(:auto_cancel_on_incoming, 'must be enabled for Captain follow-up steps') unless auto_cancel_on_incoming?
    errors.add(:metadata, 'must mark incoming-reply cancellation as explicit') unless
      Reminders::BooleanParam.truthy?(metadata.to_h['auto_cancel_on_incoming_explicit'])
  end

  def follow_up_records_changed?(identifiers_changed)
    new_record? || identifiers_changed || will_save_change_to_account_id? ||
      will_save_change_to_conversation_id? || will_save_change_to_target_conversation_id? ||
      will_save_change_to_idempotency_key?
  end

  def validate_follow_up_records(follow_up)
    target = target_conversation || conversation
    assistant = Captain::Assistant.find_by(id: follow_up['assistant_id'])
    anchor = Message.find_by(id: follow_up['anchor_message_id'])

    validate_follow_up_target(target)
    validate_follow_up_assistant(assistant, target, follow_up)
    validate_follow_up_anchor(anchor, assistant, target)
  end

  def validate_follow_up_target(target)
    validate_follow_up_target_account(target)
    validate_follow_up_target_link
    validate_follow_up_target_status(target)
  end

  def validate_follow_up_target_account(target)
    errors.add(:account, 'must match the follow-up conversation') if target.blank? || target.account_id != account_id
  end

  def validate_follow_up_target_link
    errors.add(:conversation, 'and target conversation must match') if
      conversation_id.blank? || target_conversation_id.blank? || conversation_id != target_conversation_id
  end

  def validate_follow_up_target_status(target)
    errors.add(:conversation, 'must be pending under Captain control') if target.present? && !target.pending?
  end

  def validate_follow_up_assistant(assistant, target, follow_up)
    if assistant.blank?
      errors.add(:metadata, 'references a missing Captain assistant')
      return
    end

    errors.add(:account, 'must match the Captain assistant') unless assistant.account_id == account_id
    errors.add(:assistant, 'must be a customer-facing agent') unless assistant.external_agent?
    owns_conversation = if target.present? && follow_up['part_id'].present?
                          Captain::Conversation::PartDeliveryGuard.current?(
                            conversation: target, assistant: assistant,
                            part_id: follow_up['part_id'], version: follow_up['part_version']
                          )
                        elsif target.present?
                          Captain::Conversation::AgentOwnership.new(conversation: target, assistant: assistant).current?(
                            expected_revision: follow_up['routing_revision'], enforce_revision: true
                          )
                        end
    errors.add(:assistant, 'must currently control the follow-up conversation') unless owns_conversation && target.pending?
  end

  def validate_follow_up_anchor(anchor, assistant, target)
    if anchor.blank?
      errors.add(:metadata, 'references a missing anchor message')
      return
    end

    errors.add(:anchor_message, 'must belong to the follow-up conversation') unless target.present? && anchor.conversation_id == target.id
    errors.add(:anchor_message, 'must be an eligible public Captain reply') unless eligible_follow_up_anchor?(anchor, assistant, target)
  end

  def eligible_follow_up_anchor?(anchor, assistant, target)
    assistant.present? && target.present? && follow_up_anchor_scope_matches?(anchor, assistant, target) &&
      follow_up_anchor_is_public?(anchor) && eligible_captain_follow_up_anchor?(anchor, assistant)
  end

  def follow_up_anchor_scope_matches?(anchor, assistant, target)
    anchor.account_id == account_id && anchor.inbox_id == target.inbox_id &&
      anchor.sender_type == assistant.class.name &&
      (anchor.sender_id == assistant.id || council_follow_up_anchor?(anchor, assistant))
  end

  def follow_up_anchor_is_public?(anchor)
    anchor.outgoing? && !anchor.private? && !anchor.failed?
  end

  def eligible_captain_follow_up_anchor?(anchor, assistant)
    attributes = anchor.additional_attributes.to_h.deep_stringify_keys
    ai_reply = attributes['captain_ai_reply'].is_a?(Hash) ? attributes['captain_ai_reply'].deep_stringify_keys : {}
    follow_up = attributes['captain_follow_up'].is_a?(Hash) ? attributes['captain_follow_up'].deep_stringify_keys : {}

    ai_reply['assistant_id'].to_i == assistant.id || council_follow_up_anchor?(anchor, assistant) ||
      (follow_up['assistant_id'].to_i == assistant.id && follow_up['step_index'].present?)
  end

  def council_follow_up_anchor?(anchor, assistant)
    return false unless anchor.additional_attributes.to_h.dig('captain_ai_reply', 'assistant_id').to_i == anchor.sender_id

    Array(anchor.content_attributes.to_h['council_contributors']).any? do |participant|
      participant['id'].to_i == assistant.id
    end
  end

  def validate_delivery_policy
    return unless delivery_policy_ready_for_validation?

    ::Outbound::DeliveryPolicy.ensure!(
      conversation: delivery_policy_conversation,
      inbox: target_inbox,
      content_kind: delivery_policy_content_kind,
      template_params: template_params,
      attachments: attachments,
      scheduled_at: scheduled_at
    )
    Campaigns::TemplateParamsValidator.validate!(inbox: target_inbox, template_params: template_params) if channel_template?
  rescue ArgumentError => e
    errors.add(:base, e.message)
  end

  # Existing outbound policy readiness checks are retained unchanged.
  # rubocop:disable Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
  def delivery_policy_ready_for_validation?
    return false if delivery_policy_validation_blocked?
    return false unless send_message?
    return false if target_inbox.blank? || scheduled_at.blank?
    return true if channel_template? && template_params.present?
    return true if agent? && instructions.present?

    free_text? && (body.present? || attachments.present? || files.attached?)
  end

  # rubocop:enable Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity

  def delivery_policy_validation_blocked?
    cancelled? || completed? || failed? || route_reassignment_required?
  end

  def owner_sync_update?
    @owner_sync_write == true && owner_only_update?
  end

  def owner_only_update?
    persisted? &&
      changed_attribute_names_to_save == ['owner_id'] &&
      attachment_changes.blank? &&
      !internal_captain_follow_up_write
  end

  def delivery_policy_content_kind
    return 'channel_template' if channel_template? || template_params.present?

    'free_text'
  end

  def delivery_policy_conversation
    return target_conversation if matches_delivery_target?(target_conversation)

    source = conversation || (remindable if remindable.is_a?(Conversation))
    source if matches_delivery_target?(source)
  end

  def matches_delivery_target?(candidate)
    candidate.present? && candidate.inbox_id == target_inbox_id && candidate.contact_id == target_contact_id
  end

  def validate_repeat_requirements
    return unless recurring?

    errors.add(:repeat_mode, 'is only supported for absolute touches') unless absolute?

    return unless repeat_until_at.present? && scheduled_at.present? && repeat_until_at <= scheduled_at

    errors.add(:repeat_until_at, 'must be after the first scheduled time')
  end

  def validate_post_delivery_action
    return if post_delivery_action.blank?

    errors.add(:post_delivery_action, 'is only supported for message touches') unless send_message?
    errors.add(:post_delivery_action, 'is only supported for one-time touches') unless once?
    errors.add(:post_delivery_action, 'is only supported for conversation touches') unless remindable.is_a?(Conversation)
    errors.add(:post_delivery_action, 'requires matching conversation references') if post_delivery_conversation.blank?
  end

  def validate_response_action
    return if response_action.blank? && response_button_index.blank?

    validate_response_action_shape
    validate_response_action_context
  end

  def validate_response_action_shape
    errors.add(:response_action, 'is only supported for appointment confirmations') unless confirm_appointment_on_reply?
    errors.add(:response_action, 'is only supported for message touches') unless send_message?
    errors.add(:response_action, 'is only supported for channel templates') unless channel_template?
    errors.add(:response_action, 'is only supported for one-time touches') unless once?
  end

  def validate_response_action_context
    errors.add(:response_action, 'is only supported for appointment touches') unless remindable.is_a?(Scheduling::Appointment)
    errors.add(:response_button_index, 'must be 0') unless response_button_index.to_s == '0'
    errors.add(:target_inbox, 'must be an official WhatsApp Cloud inbox') unless whatsapp_cloud_target?
    errors.add(:template_params, 'must select an approved template with exactly one quick-reply button') unless valid_confirmation_template?
  end

  def valid_confirmation_template?
    Reminders::ConfirmationTemplateValidator.new(
      account: account,
      inbox: target_inbox,
      template_params: template_params,
      button_index: response_button_index
    ).valid?
  end

  def response_fingerprint
    [response_action, response_button_index].join(':')
  end

  def whatsapp_cloud_target?
    target_inbox&.channel.is_a?(Channel::Whatsapp) && target_inbox.channel.provider == 'whatsapp_cloud'
  end

  def validate_relative_time_of_day
    return unless relative? && fixed_relative_time_of_day?

    if relative_time_of_day.blank?
      errors.add(:relative_time_of_day, 'must be present for fixed time of day relative touches')
      return
    end

    return if relative_time_of_day.match?(RELATIVE_TIME_OF_DAY_FORMAT)

    errors.add(:relative_time_of_day, 'must be in HH:MM format')
  end

  def increment_schedule_revision
    self.schedule_revision = schedule_revision.to_i + 1
  end

  def validate_open_duplicate_absence
    return if fingerprint.blank? || account_id.blank?
    return unless OPEN_STATUSES.include?(status)

    with_open_duplicate_lock do
      next unless open_duplicate_scope.exists?

      errors.add(:base, DUPLICATE_OPEN_TOUCH_ERROR, message: DUPLICATE_OPEN_TOUCH_MESSAGE)
    end
  end

  def with_open_duplicate_lock
    lock_key = Digest::SHA256.hexdigest("reminder-open-duplicate:#{account_id}:#{fingerprint}").first(16).to_i(16) % ((2**63) - 1)
    self.class.connection.execute("SELECT pg_advisory_xact_lock(#{lock_key})")
    yield
  end

  # rubocop:disable Style/RaiseArgs
  def raise_invalid_record!
    raise ActiveRecord::RecordInvalid.new(self)
  end
  # rubocop:enable Style/RaiseArgs
end
# rubocop:enable Metrics/ClassLength

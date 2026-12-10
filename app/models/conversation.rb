# == Schema Information
#
# Table name: conversations
#
#  id                     :integer          not null, primary key
#  additional_attributes  :jsonb
#  agent_last_seen_at     :datetime
#  assignee_last_seen_at  :datetime
#  cached_label_list      :text
#  contact_last_seen_at   :datetime
#  custom_attributes      :jsonb
#  first_reply_created_at :datetime
#  identifier             :string
#  last_activity_at       :datetime         not null
#  priority               :integer
#  snoozed_until          :datetime
#  status                 :integer          default("open"), not null
#  uuid                   :uuid             not null
#  waiting_since          :datetime
#  created_at             :datetime         not null
#  updated_at             :datetime         not null
#  account_id             :integer          not null
#  assignee_agent_bot_id  :bigint
#  assignee_id            :integer
#  campaign_id            :bigint
#  contact_id             :bigint
#  contact_inbox_id       :bigint
#  display_id             :integer          not null
#  inbox_id               :integer          not null
#  sla_policy_id          :bigint
#  team_id                :bigint
#
# Indexes
#
#  conv_acid_inbid_stat_asgnid_idx                    (account_id,inbox_id,status,assignee_id)
#  index_conversations_on_account_id                  (account_id)
#  index_conversations_on_account_id_and_display_id   (account_id,display_id) UNIQUE
#  index_conversations_on_assignee_id_and_account_id  (assignee_id,account_id)
#  index_conversations_on_campaign_id                 (campaign_id)
#  index_conversations_on_contact_id                  (contact_id)
#  index_conversations_on_contact_inbox_id            (contact_inbox_id)
#  index_conversations_on_first_reply_created_at      (first_reply_created_at)
#  index_conversations_on_id_and_account_id           (account_id,id)
#  index_conversations_on_identifier_and_account_id   (identifier,account_id)
#  index_conversations_on_inbox_id                    (inbox_id)
#  index_conversations_on_priority                    (priority)
#  index_conversations_on_status_and_account_id       (status,account_id)
#  index_conversations_on_status_and_priority         (status,priority)
#  index_conversations_on_team_id                     (team_id)
#  index_conversations_on_uuid                        (uuid) UNIQUE
#  index_conversations_on_waiting_since               (waiting_since)
#

class Conversation < ApplicationRecord
  include Labelable
  include LlmFormattable
  include AssignmentHandler
  include AutoAssignmentHandler
  include ActivityMessageHandler
  include UrlHelper
  include SortHandler
  include PushDataHelper
  include ConversationMuteHelpers

  # additional_attributes key of a conversation that exists only to carry automated outbound messages (appointment
  # reminders, touches). Reminders::ConversationResolver creates it already resolved; see #automated_outbound_conversation?.
  AUTOMATED_OUTBOUND_ATTRIBUTE = 'outbound_automated'.freeze

  # The columns of the removed Agent Bots feature stay in the database for one more release (dropped later).
  self.ignored_columns += ['assignee_agent_bot_id']

  # started_by_staff: a staff member started this conversation himself (the first message, call or note of a person's dialog, see
  # ConversationBuilder). Such a conversation is open and in his hands: no bot or AI takes it over on creation, and nobody is
  # waiting for a reply yet, because the person has not written.
  attr_accessor :skip_runtime_events, :skip_communication_thread_refresh, :skip_communication_thread_realtime,
                :communication_thread_event_id, :skip_activity_messages, :started_by_staff, :historical_import

  validates :account_id, presence: true
  validates :inbox_id, presence: true
  validates :contact_id, presence: true
  before_validation :validate_additional_attributes
  before_validation :inherit_contact_owner, on: :create
  validates :additional_attributes, jsonb_attributes_length: true
  validates :custom_attributes, jsonb_attributes_length: true
  validates :uuid, uniqueness: true
  validate :validate_referer_url

  enum status: { open: 0, resolved: 1, pending: 2, snoozed: 3 }
  enum priority: { low: 0, medium: 1, high: 2, urgent: 3 }

  scope :unassigned, -> { where(assignee_id: nil) }
  scope :assigned, -> { where.not(assignee_id: nil) }
  scope :assigned_to, ->(agent) { where(assignee_id: agent.id) }
  scope :unattended, -> { where(first_reply_created_at: nil).or(where.not(waiting_since: nil)) }
  # Inactivity belongs to the person, not to one channel: a conversation is not quiet while the same contact wrote or
  # was answered by a human in another conversation since the cutoff (Message.person_activity_sql). What the system
  # sends on its own does not count (the closing notice, AI follow-ups, reminders, campaigns, surveys), nor do activity
  # lines, private notes and templates, so resolving one channel never keeps the next one alive.
  scope :without_recent_messages_in_other_conversations_of_contact, lambda { |since|
    where(
      <<~SQL.squish,
        NOT EXISTS (
          SELECT 1 FROM conversations sibling_conversations
          INNER JOIN messages sibling_messages
            ON sibling_messages.account_id = sibling_conversations.account_id
           AND sibling_messages.conversation_id = sibling_conversations.id
          WHERE sibling_conversations.account_id = conversations.account_id
            AND sibling_conversations.contact_id = conversations.contact_id
            AND sibling_conversations.id <> conversations.id
            AND sibling_messages.created_at >= :since
            AND #{Message.person_activity_sql('sibling_messages')}
        )
      SQL
      since: since
    )
  }
  scope :resolvable_not_waiting, lambda { |auto_resolve_after|
    return none if auto_resolve_after.to_i.zero?

    cutoff = Time.now.utc - auto_resolve_after.minutes
    open.where('last_activity_at < ? AND waiting_since IS NULL', cutoff)
        .without_recent_messages_in_other_conversations_of_contact(cutoff)
  }
  scope :resolvable_all, lambda { |auto_resolve_after|
    return none if auto_resolve_after.to_i.zero?

    cutoff = Time.now.utc - auto_resolve_after.minutes
    open.where('last_activity_at < ?', cutoff)
        .without_recent_messages_in_other_conversations_of_contact(cutoff)
  }

  scope :last_user_message_at, lambda {
    joins(
      "INNER JOIN (#{last_messaged_conversations.to_sql}) AS grouped_conversations
      ON grouped_conversations.conversation_id = conversations.id"
    ).sort_on_last_user_message_at
  }

  belongs_to :account
  belongs_to :inbox
  belongs_to :assignee, class_name: 'User', optional: true, inverse_of: :assigned_conversations
  belongs_to :contact
  belongs_to :contact_inbox
  belongs_to :team, optional: true
  belongs_to :campaign, optional: true

  has_many :mentions, dependent: :destroy_async
  has_many :messages, dependent: :destroy_async, autosave: true
  has_many :meta_ad_referrals, dependent: :nullify
  has_many :status_transitions, class_name: 'ConversationStatusTransition', dependent: :destroy_async
  has_many :telephony_call_sessions, class_name: 'Telephony::CallSession', dependent: :nullify
  has_one :csat_survey_response, dependent: :destroy_async
  has_many :conversation_participants, dependent: :destroy_async
  has_many :conversation_user_read_states, dependent: :delete_all
  has_many :notifications, as: :primary_actor, dependent: :destroy_async
  has_many :attachments, through: :messages
  has_many :reporting_events, dependent: :destroy_async
  has_many :reminders, as: :remindable, dependent: :nullify
  has_one :communication_thread_conversation, dependent: :destroy
  has_one :communication_thread, through: :communication_thread_conversation

  before_save :ensure_snooze_until_reset
  before_create :determine_conversation_status
  before_create :ensure_waiting_since

  after_update_commit :execute_after_update_commit_callbacks
  after_create_commit :notify_conversation_creation
  after_create_commit :load_attributes_created_by_db_triggers
  after_create_commit :sync_contact_owner_from_assignee
  after_create_commit :ensure_communication_thread, if: :communication_threads_enabled?

  delegate :auto_resolve_after, to: :account

  def can_reply?
    return false if inbox.blank?

    Conversations::MessageWindowService.new(self).can_reply?
  end

  def language
    additional_attributes&.dig('conversation_language')
  end

  # Be aware: The precision of created_at and last_activity_at may differ from Ruby's Time precision.
  # Our DB column (see schema) stores timestamps with second-level precision (no microseconds), so
  # if you assign a Ruby Time with microseconds, the DB will truncate it. This may cause subtle differences
  # if you compare or copy these values in Ruby, also in our specs
  # So in specs rely on to be_with(1.second) instead of to eq()
  # TODO: Migrate to use a timestamp with microsecond precision
  def last_activity_at
    self[:last_activity_at] || created_at
  end

  def last_incoming_message
    messages.where(account_id: account_id)&.incoming&.last
  end

  def toggle_status
    Conversations::StatusTransitionService.new(
      conversation: self,
      actor: Current.user || Current.executed_by,
      source: 'system'
    ).perform
  end

  def toggle_priority(priority = nil)
    self.priority = priority.presence
    save
  end

  def bot_handoff!(status_reason: nil, actor: Current.user || Current.executed_by, source: 'system')
    self.waiting_since = Time.current if waiting_since.blank?
    Conversations::StatusTransitionService.new(
      conversation: self,
      params: { status: 'open', status_reason: status_reason }.compact,
      actor: actor,
      source: source
    ).perform
    dispatcher_dispatch(CONVERSATION_BOT_HANDOFF)
  end

  def unread_messages
    scope = agent_last_seen_at.present? ? messages.created_since(agent_last_seen_at) : messages
    scope.without_imported_history
  end

  def last_seen_at_for(_user)
    agent_last_seen_at
  end

  def unread_messages_for(_user)
    unread_messages
  end

  def assignee_unread_messages
    scope = assignee_last_seen_at.present? ? messages.created_since(assignee_last_seen_at) : messages
    scope.without_imported_history
  end

  def unread_incoming_messages
    unread_incoming_message_scope.last(10)
  end

  def unread_incoming_messages_count
    unread_incoming_message_scope.count
  end

  def cached_label_list_array
    (cached_label_list || '').split(',').map(&:strip)
  end

  def notifiable_assignee_change?
    return false unless saved_change_to_assignee_id?
    return false if assignee_id.blank?
    return false if self_assign?(assignee_id)

    true
  end

  # Virtual attribute till we switch completely to polymorphic assignee
  def assignee_type
    return 'User' if assignee_id.present?

    nil
  end

  def assigned_entity
    assignee
  end

  def tweet?
    inbox.inbox_type == 'Twitter' && additional_attributes['type'] == 'tweet'
  end

  def recent_messages
    messages.chat.last(5)
  end

  def csat_survey_link
    "#{ENV.fetch('FRONTEND_URL', nil)}/survey/responses/#{uuid}"
  end

  def dispatch_conversation_updated_event(previous_changes = nil)
    dispatcher_dispatch(CONVERSATION_UPDATED, previous_changes)
  end

  def communication_thread
    thread = super
    return if thread.blank?
    return thread if thread.account_id == account_id && thread.contact_id == contact_id
  end

  def refresh_communication_thread!
    return unless communication_threads_enabled?

    Conversations::CommunicationThreadResolver.new(
      conversation: self,
      preferred_conversation_id: (id if reopened_by_user?)
    ).perform
  end

  # True for a conversation that was created closed only to carry automated notifications. Such a conversation is never
  # moved to pending by an active bot on creation and is reopened only by the contact's reply (see Message#reopen_conversation).
  def automated_outbound_conversation?
    return false unless additional_attributes.is_a?(Hash)

    marker = additional_attributes[AUTOMATED_OUTBOUND_ATTRIBUTE]
    marker = additional_attributes[AUTOMATED_OUTBOUND_ATTRIBUTE.to_sym] if marker.nil?
    ActiveModel::Type::Boolean.new.cast(marker) == true
  end

  # The owner of the person is the natural assignee of a new conversation of that person: he works in this inbox (and in
  # the team, if the conversation has one). Public because the creation of a conversation by a staff member (see
  # ConversationBuilder) needs the same answer before the record exists.
  def contact_owner_assignable_to_conversation?
    return false if contact&.owner_id.blank?
    return false unless inbox&.members&.exists?(id: contact.owner_id)
    return true if team.blank?

    team.members.exists?(id: contact.owner_id)
  end

  def dispatch_read_state_update(actor: Current.user)
    dispatcher_dispatch(CONVERSATION_READ, nil, performer: actor)
  end

  def ai_pending_handler_present?(fresh_inbox: false)
    return false if group_conversation?
    return inbox_active_bot? || inbox_ai_runtime_enabled? unless fresh_inbox

    fresh_inbox_record = ::Inbox.find_by(id: inbox_id)
    fresh_inbox_record&.active_bot? || inbox_ai_runtime_enabled?
  end

  def group_conversation?
    group_attributes_hash?(additional_attributes) ||
      group_attributes_hash?(contact&.additional_attributes) ||
      contact_inbox&.source_id.to_s.end_with?('@g.us')
  end

  def public_additional_attributes
    Telephony::CallTranscript.sanitize_conversation_attributes(additional_attributes)
  end

  def last_reaction_payload(last_message: :unset)
    raw = additional_attributes['last_reaction'] || additional_attributes[:last_reaction] if additional_attributes.is_a?(Hash)
    Conversations::LastReactionSyncService.active_payload(raw, last_message: last_message)
  end

  DEFERRED_WHATSAPP_CONVERSATION_CREATED_KEY = 'whatsapp_deferred_conversation_created'.freeze

  def whatsapp_deferred_conversation_created?
    additional_attributes.is_a?(Hash) &&
      ActiveModel::Type::Boolean.new.cast(
        additional_attributes[DEFERRED_WHATSAPP_CONVERSATION_CREATED_KEY] ||
          additional_attributes[:whatsapp_deferred_conversation_created]
      ) == true
  end

  def whatsapp_recoverable_placeholder_only?
    sample = messages.limit(2).to_a
    return false if sample.empty?
    return sample.first.whatsapp_recoverable_placeholder? if sample.size == 1

    sample.all?(&:whatsapp_recoverable_placeholder?) &&
      messages.where(Message.non_placeholder_message_sql).none? &&
      messages.all?(&:whatsapp_recoverable_placeholder?)
  end

  def dispatch_deferred_conversation_created!
    return unless claim_deferred_whatsapp_conversation_created!

    Rails.configuration.dispatcher.async_dispatcher.dispatch(CONVERSATION_CREATED, Time.zone.now, conversation: self,
                                                                                                  performed_by: Current.executed_by)
  end

  private

  def group_attributes_hash?(attrs)
    return false unless attrs.is_a?(Hash)

    ActiveModel::Type::Boolean.new.cast(attrs['is_group'] || attrs[:is_group]) == true ||
      (attrs['chat_type'] || attrs[:chat_type]).to_s.in?(%w[group supergroup])
  end

  def ensure_communication_thread
    refresh_communication_thread!
  end

  # A person reopened this conversation by hand (not an incoming message, a bot or a timer). When another conversation of
  # the same thread is open, this one is the dialog that stays, see CommunicationThreads::SingleOpenDialogService.
  def reopened_by_user?
    return false if Current.user.blank?

    previous_status, current_status = saved_change_to_status
    previous_status.to_s.in?(%w[resolved snoozed]) && current_status.to_s.in?(%w[open pending])
  end

  def communication_threads_enabled?
    account&.feature_enabled?('communication_threads')
  end

  def unread_incoming_message_scope
    unread_messages.where(account_id: account_id, private: false).incoming
  end

  def execute_after_update_commit_callbacks
    handle_resolved_status_change
    runtime_events_suppressed = runtime_events_suppressed?
    notify_status_change unless runtime_events_suppressed
    refresh_communication_thread! if communication_threads_enabled? && !skip_communication_thread_refresh
    sync_contact_owner_from_assignee
    return if runtime_events_suppressed

    notify_ai_transfer
    create_activity
    notify_conversation_updation
  end

  def handle_resolved_status_change
    # When conversation is resolved, clear waiting_since using update_column to avoid callbacks
    return unless saved_change_to_status? && status == 'resolved'

    # rubocop:disable Rails/SkipsModelValidations
    update_column(:waiting_since, nil)
    # rubocop:enable Rails/SkipsModelValidations
  end

  def ensure_snooze_until_reset
    self.snoozed_until = nil unless snoozed?
  end

  def ensure_waiting_since
    self.waiting_since = created_at unless started_by_staff || historical_resolved_conversation?
  end

  def validate_additional_attributes
    self.additional_attributes = {} unless additional_attributes.is_a?(Hash)
  end

  def inherit_contact_owner
    return if assignee_id.present?
    return unless contact_owner_assignable_to_conversation?

    self.assignee = contact.owner
  end

  def sync_contact_owner_from_assignee
    return unless saved_change_to_assignee_id?

    reload_contact if Current.bulk_action_batch
    return if contact_owner_synced?
    return unless contact_owner_sync_allowed?

    contact.sync_owner!(assignee_id)
  end

  def contact_owner_synced?
    contact.blank? || contact.owner_id == assignee_id
  end

  def contact_owner_sync_allowed?
    return false if auto_assignment_fallback_for_existing_owner?
    return true if assignee_id.blank?

    account.users.exists?(id: assignee_id)
  end

  def auto_assignment_fallback_for_existing_owner?
    contact&.owner_id.present? && (Current.executed_by.is_a?(AssignmentPolicy) || Current.executed_by.is_a?(Inbox))
  end

  def determine_conversation_status
    self.status = :resolved and return if contact.blocked?

    return if outbound_resolved_conversation?
    return if started_by_staff

    return handle_campaign_status if campaign.present?

    # TODO: make this an inbox config instead of assuming bot conversations should start as pending
    self.status = :pending if inbox.active_bot? && !group_conversation?
  end

  def handle_campaign_status
    return if outbound_campaign_conversation? && resolved?

    # If campaign has no sender (bot-initiated) and inbox has active bot, let bot handle it
    self.status = :pending if campaign.sender_id.nil? && campaign.captain_assistant_id.nil? && inbox.active_bot?
  end

  def outbound_campaign_conversation?
    additional_attributes&.dig('outbound_campaign_id').present? || additional_attributes&.dig(:outbound_campaign_id).present?
  end

  # A conversation created closed on purpose (a campaign, an automated notification, or a historical import) keeps its
  # status on creation, even in an inbox with an active bot that would otherwise start every new conversation as pending.
  def outbound_resolved_conversation?
    resolved? && (outbound_campaign_conversation? || automated_outbound_conversation? || historical_import == true)
  end

  def historical_resolved_conversation?
    resolved? && historical_import == true
  end

  def notify_conversation_creation
    return if runtime_events_suppressed?

    if defer_whatsapp_conversation_creation?
      return Rails.configuration.dispatcher.sync_dispatcher.dispatch(CONVERSATION_CREATED, Time.zone.now, conversation: self,
                                                                                                          performed_by: Current.executed_by)
    end

    dispatcher_dispatch(CONVERSATION_CREATED)
  end

  def defer_whatsapp_conversation_creation?
    return false unless whatsapp_recoverable_placeholder_only?

    self.class.transaction do
      locked = self.class.lock.find(id)
      next false unless locked.whatsapp_recoverable_placeholder_only?

      attrs = (locked.additional_attributes || {}).merge(DEFERRED_WHATSAPP_CONVERSATION_CREATED_KEY => true)
      locked.update_column(:additional_attributes, attrs) # rubocop:disable Rails/SkipsModelValidations
      self[:additional_attributes] = attrs
      clear_attribute_changes(%w[additional_attributes])
      true
    end
  end

  def claim_deferred_whatsapp_conversation_created!
    updated = self.class.where(id: id)
                  .where("additional_attributes->>'#{DEFERRED_WHATSAPP_CONVERSATION_CREATED_KEY}' = 'true'")
                  .update_all("additional_attributes = additional_attributes - '#{DEFERRED_WHATSAPP_CONVERSATION_CREATED_KEY}'") # rubocop:disable Rails/SkipsModelValidations
    return false unless updated.positive?

    self[:additional_attributes] = (additional_attributes || {}).except(DEFERRED_WHATSAPP_CONVERSATION_CREATED_KEY)
    clear_attribute_changes(%w[additional_attributes])
    true
  end

  def notify_conversation_updation
    return if runtime_events_suppressed?
    return unless previous_changes.keys.present? && allowed_keys?

    dispatch_conversation_updated_event(previous_changes)
  end

  def list_of_keys
    %w[team_id assignee_id status snoozed_until custom_attributes label_list waiting_since
       first_reply_created_at priority]
  end

  def allowed_keys?
    (
      previous_changes.keys.intersect?(list_of_keys) ||
      (previous_changes['additional_attributes'].present? && previous_changes['additional_attributes'][1].keys.intersect?(%w[conversation_language]))
    )
  end

  def load_attributes_created_by_db_triggers
    # Display id is set via a trigger in the database
    # So we need to specifically fetch it after the record is created
    # We can't use reload because it will clear the previous changes, which we need for the dispatcher
    obj_from_db = self.class.find(id)
    self[:display_id] = obj_from_db[:display_id]
    self[:uuid] = obj_from_db[:uuid]
    clear_attribute_changes(%w[display_id uuid])
  end

  def runtime_events_suppressed?
    skip_runtime_events || Current.suppress_runtime_events
  end

  def notify_status_change
    {
      CONVERSATION_OPENED => -> { saved_change_to_status? && open? },
      CONVERSATION_RESOLVED => -> { saved_change_to_status? && resolved? },
      CONVERSATION_PENDING => -> { saved_change_to_status? && pending? },
      CONVERSATION_STATUS_CHANGED => -> { saved_change_to_status? },
      CONVERSATION_READ => -> { saved_change_to_contact_last_seen_at? },
      CONVERSATION_CONTACT_CHANGED => -> { saved_change_to_contact_id? }
    }.each do |event, condition|
      condition.call && dispatcher_dispatch(event, status_change)
    end
  end

  def notify_ai_transfer
    return unless ai_pending_state_entered?

    dispatcher_dispatch(CONVERSATION_TRANSFERRED_TO_AI, status_change)
  end

  def ai_pending_state_entered?
    saved_change_to_status? && pending? && ai_pending_handler_present?
  end

  def inbox_active_bot?
    inbox.respond_to?(:active_bot?) && inbox.active_bot?
  end

  # The AI may answer in this inbox by itself (the same rule as CaptainInbox.enabled_for_runtime).
  def inbox_ai_runtime_enabled?
    return false unless Object.const_defined?('CaptainInbox')

    CaptainInbox.enabled_for_runtime.exists?(inbox_id: inbox_id)
  end

  def dispatcher_dispatch(event_name, changed_attributes = nil, performer: Current.executed_by)
    Rails.configuration.dispatcher.dispatch(event_name, Time.zone.now, conversation: self, notifiable_assignee_change: notifiable_assignee_change?,
                                                                       changed_attributes: changed_attributes,
                                                                       performed_by: performer)
  end

  def conversation_status_changed_to_open?
    return false unless open?
    # saved_change_to_status? method only works in case of update
    return true if previous_changes.key?(:id) || saved_change_to_status?
  end

  def create_label_change(user_name)
    return unless user_name

    previous_labels, current_labels = previous_changes[:label_list]
    return unless (previous_labels.is_a? Array) && (current_labels.is_a? Array)

    create_label_added(user_name, current_labels - previous_labels)
    create_label_removed(user_name, previous_labels - current_labels)
  end

  def validate_referer_url
    return unless additional_attributes['referer']

    self['additional_attributes']['referer'] = nil unless url_valid?(additional_attributes['referer'])
  end

  # creating db triggers
  trigger.before(:insert).for_each(:row) do
    "NEW.display_id := nextval('conv_dpid_seq_' || NEW.account_id);"
  end
end

Conversation.include_mod_with('Audit::Conversation')
Conversation.include_mod_with('Concerns::Conversation')
Conversation.prepend_mod_with('Conversation')

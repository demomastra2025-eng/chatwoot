# == Schema Information
#
# Table name: accounts
#
#  id                     :integer          not null, primary key
#  auto_resolve_duration  :integer
#  custom_attributes      :jsonb
#  domain                 :string(100)
#  feature_flags          :bigint           default(0), not null
#  feature_flags_overflow :jsonb            not null
#  internal_attributes    :jsonb            not null
#  limits                 :jsonb
#  locale                 :integer          default("en")
#  name                   :string           not null
#  organization_id        :bigint
#  settings               :jsonb
#  status                 :integer          default("active")
#  support_email          :string(100)
#  created_at             :datetime         not null
#  updated_at             :datetime         not null
#
# Indexes
#
#  index_accounts_on_organization_id  (organization_id)
#  index_accounts_on_status           (status)
#
# Foreign Keys
#
#  fk_rails_...  (organization_id => organizations.id)
#

# rubocop:disable Metrics/ClassLength
class Account < ApplicationRecord
  # What a new trial grants: the base plan plus the trial modules of config/account_plans.yml.
  TRIAL_FEATURES = Accounts::Plans.trial_features
  # The fixed list that trials granted before the plans existed (it names a `channel_whatsapp` flag that never
  # existed). A trial that started then has no list in its snapshot and keeps ending with exactly this one.
  LEGACY_TRIAL_FEATURES = %w[
    channel_website channel_whatsapp channel_voice voice_recorder
    captain_integration agent_bots crm help_center macros canned_responses
    inbox_management team_management custom_attributes automations
  ].freeze
  TRIAL_SNAPSHOT_KEY = 'trial_snapshot'.freeze
  TRIAL_LOCKED_LIMITS = %w[agents inboxes].freeze

  include Rails.application.routes.url_helpers
  include AccountStorageLimitable
  # used for single column multi flags
  include FlagShihTzu
  include Reportable
  include Featurable
  include CacheKeys
  include CaptainFeaturable
  include AccountEmailRateLimitable

  include AccountSettingsSchema
  include AccountWorkspaceWorkingHours
  include AccountWorkspaceReplies
  # The "# Clinic" block of every external AI agent of the account (internal_attributes, edited only by the platform team)
  include AccountCaptainClinicContext

  DEFAULT_QUERY_SETTING = {
    flag_query_mode: :bit_operator,
    check_for_column: false
  }.freeze

  validates :name, presence: true
  validates_with JsonSchemaValidator,
                 schema: SETTINGS_PARAMS_SCHEMA,
                 attribute_resolver: ->(record) { record.settings }
  validate :validate_shadow_training_settings
  validate :validate_reporting_timezone

  store_accessor :settings, :auto_resolve_after, :auto_resolve_message, :auto_resolve_ignore_waiting

  store_accessor :settings, :audio_transcriptions, :call_transcriptions, :auto_resolve_label
  store_accessor :settings, :captain_models, :captain_features, :captain_runtime
  store_accessor :settings, :captain_observability, :mcp_access
  store_accessor :settings, :captain_agent_settings
  store_accessor :settings, :reporting_timezone
  store_accessor :settings, :keep_pending_on_bot_failure
  store_accessor :settings, :captain_auto_resolve_mode
  store_accessor :settings, :conversation_status_reason_config
  store_accessor :settings, :scheduling_contact_required, :scheduling_company_enabled, :scheduling_last_booking_time
  store_accessor :settings, :scheduling_last_booking_time_by_weekday
  store_accessor :settings, :client_languages, :bilingual_templates_enabled
  store_accessor :settings, :conversation_assignment_policy_id
  store_accessor :settings, :conversation_auto_assignment_enabled, :conversation_assign_on_first_reply_enabled,
                 :conversation_assign_on_note_or_resolve_enabled
  include AccountCaptainAutoResolve

  # The paying parent (requisites, BIN, contract); an account without one works as before
  belongs_to :organization, optional: true

  has_many :account_users, dependent: :destroy_async
  has_many :api_channels, dependent: :destroy_async, class_name: '::Channel::Api'
  has_many :articles, dependent: :destroy_async, class_name: '::Article'
  has_many :attachments, dependent: :destroy_async
  has_many :assignment_policies, dependent: :destroy_async
  has_many :automation_rules, dependent: :destroy_async
  has_many :bulk_action_runs, dependent: :destroy_async
  has_many :macros, dependent: :destroy_async
  has_many :campaigns, dependent: :destroy_async
  has_many :campaign_audience_imports, dependent: :destroy_async
  has_many :campaign_deliveries, dependent: :delete_all
  has_many :confirmation_requests, dependent: :destroy_async
  has_many :reminders, dependent: :destroy_async
  has_one :autodialer_setting, class_name: 'Telephony::Autodialer::Setting', dependent: :destroy, inverse_of: :account
  has_many :autodialer_attempts, class_name: 'Telephony::Autodialer::Attempt', dependent: :destroy, inverse_of: :account
  has_many :autodialer_clips, class_name: 'Telephony::Autodialer::Clip', dependent: :destroy, inverse_of: :account
  has_many :reminder_groups, dependent: :destroy_async
  has_many :touch_plan_enrollments, dependent: :destroy_async
  has_many :touch_occurrence_claims, dependent: :destroy_async
  has_many :canned_responses, dependent: :destroy_async
  has_many :categories, dependent: :destroy_async, class_name: '::Category'
  has_many :contacts, dependent: :destroy_async
  has_many :conversations, dependent: :destroy_async
  has_many :conversation_status_transitions, dependent: :destroy_async
  has_many :crm_pipelines, dependent: :destroy_async, class_name: '::Crm::Pipeline'
  has_many :crm_stages, dependent: :destroy_async, class_name: '::Crm::Stage'
  has_many :crm_task_statuses, dependent: :destroy_async, class_name: '::Crm::TaskStatus'
  has_many :crm_task_types, dependent: :destroy_async, class_name: '::Crm::TaskType'
  has_many :crm_task_outcomes, dependent: :destroy_async, class_name: '::Crm::TaskOutcome'
  has_many :crm_field_definitions, dependent: :destroy_async, class_name: '::Crm::FieldDefinition'
  has_many :crm_deals, dependent: :destroy_async, class_name: '::Crm::Deal'
  has_many :crm_deal_contacts, dependent: :destroy_async, class_name: '::Crm::DealContact'
  has_many :crm_tasks, dependent: :destroy_async, class_name: '::Crm::Task'
  has_many :crm_events, dependent: :destroy_async, class_name: '::Crm::Event'
  has_many :crm_stage_visits, dependent: :delete_all, class_name: '::Crm::StageVisit'
  has_many :crm_stage_field_requirements, dependent: :delete_all, class_name: '::Crm::StageFieldRequirement'
  has_many :crm_comments, dependent: :destroy_async, class_name: '::Crm::Comment'
  has_many :csat_survey_responses, dependent: :destroy_async
  has_many :custom_attribute_definitions, dependent: :destroy_async
  has_many :custom_filters, dependent: :destroy_async
  has_many :dashboard_apps, dependent: :destroy_async
  has_many :data_imports, dependent: :destroy_async
  has_many :email_channels, dependent: :destroy_async, class_name: '::Channel::Email'
  has_many :facebook_pages, dependent: :destroy_async, class_name: '::Channel::FacebookPage'
  has_many :instagram_channels, dependent: :destroy_async, class_name: '::Channel::Instagram'
  has_many :tiktok_channels, dependent: :destroy_async, class_name: '::Channel::Tiktok'
  has_many :hooks, dependent: :destroy_async, class_name: 'Integrations::Hook'
  has_many :kaspi_pay_payments, dependent: :destroy_async, class_name: 'Integrations::KaspiPay::Payment'
  has_one :billing_account_profile, dependent: :destroy, class_name: '::Billing::AccountProfile', inverse_of: :account
  has_many :billing_invoices, dependent: :destroy, class_name: '::Billing::Invoice', inverse_of: :account
  has_many :billing_payment_events, dependent: :nullify, class_name: '::Billing::PaymentEvent', inverse_of: :account
  has_many :inboxes, dependent: :destroy_async
  has_many :lead_forms, dependent: :destroy_async
  has_many :lead_submissions, dependent: :destroy_async
  has_many :labels, dependent: :destroy_async
  has_many :line_channels, dependent: :destroy_async, class_name: '::Channel::Line'

  has_many :llm_events, dependent: :destroy_async
  has_many :llm_event_annotations, dependent: :destroy_async
  has_many :mentions, dependent: :destroy_async
  has_many :messages, dependent: :destroy_async
  has_many :meta_ad_referrals, dependent: :delete_all
  has_many :notes, dependent: :destroy_async
  has_many :notification_settings, dependent: :destroy_async
  has_many :notifications, dependent: :destroy_async
  has_many :portals, dependent: :destroy_async, class_name: '::Portal'
  has_many :scheduling_appointments, dependent: :destroy_async, class_name: 'Scheduling::Appointment'
  has_many :scheduling_break_rules, dependent: :destroy_async, class_name: 'Scheduling::BreakRule'
  has_many :scheduling_expenses, dependent: :destroy_async, class_name: 'Scheduling::Expense'
  has_many :scheduling_holidays, dependent: :destroy_async, class_name: 'Scheduling::Holiday'
  has_many :scheduling_payments, dependent: :destroy_async, class_name: 'Scheduling::Payment'

  has_many :scheduling_resources, dependent: :destroy_async, class_name: 'Scheduling::Resource'
  has_many :scheduling_resource_service_stats, dependent: :destroy_async, class_name: 'Scheduling::ResourceServiceStat'
  has_many :scheduling_service_prices, dependent: :destroy_async, class_name: 'Scheduling::ServicePrice'
  has_many :scheduling_products, dependent: :destroy_async, class_name: 'Scheduling::Product'
  has_many :scheduling_services, dependent: :destroy_async, class_name: 'Scheduling::Service'
  has_many :scheduling_time_offs, dependent: :destroy_async, class_name: 'Scheduling::TimeOff'
  has_many :scheduling_work_rules, dependent: :destroy_async, class_name: 'Scheduling::WorkRule'
  has_many :scheduling_workday_overrides, dependent: :destroy_async, class_name: 'Scheduling::WorkdayOverride'
  has_many :sms_channels, dependent: :destroy_async, class_name: '::Channel::Sms'
  # rubocop:disable Rails/HasManyOrHasOneDependent
  has_many :teams
  # rubocop:enable Rails/HasManyOrHasOneDependent
  has_many :telegram_channels, dependent: :destroy_async, class_name: '::Channel::Telegram'
  has_many :telegram_personal_channels, dependent: :destroy_async, class_name: '::Channel::TelegramPersonal'
  has_many :twilio_sms, dependent: :destroy_async, class_name: '::Channel::TwilioSms'
  has_many :twitter_profiles, dependent: :destroy_async, class_name: '::Channel::TwitterProfile'
  has_many :users, through: :account_users
  has_many :vk_community_channels, dependent: :destroy_async, class_name: '::Channel::VkCommunity'
  has_many :web_widgets, dependent: :destroy_async, class_name: '::Channel::WebWidget'
  has_many :webhooks, dependent: :destroy_async
  has_many :whatsapp_channels, dependent: :destroy_async, class_name: '::Channel::Whatsapp'
  has_many :whatsapp_web_channels, dependent: :destroy_async, class_name: '::Channel::WhatsappWeb'
  has_many :working_hours, dependent: :destroy_async

  has_one_attached :contacts_export
  has_one_attached :logo
  has_one_attached :ai_agent_avatar
  account_storage_attachments :logo, :ai_agent_avatar

  enum :locale, LANGUAGES_CONFIG.map { |key, val| [val[:iso_639_1_code], key] }.to_h, prefix: true
  enum :status, { active: 0, suspended: 1 }

  scope :with_auto_resolve, -> { where("(settings ->> 'auto_resolve_after')::int IS NOT NULL") }

  before_validation :validate_limit_keys
  before_validation :normalize_default_settings
  after_create_commit :notify_creation
  after_update_commit :refresh_crm_appointment_timezone, if: :saved_change_to_reporting_timezone?
  after_update_commit :sync_workspace_working_hours!, if: :workspace_schedule_changed?

  def workspace_schedule_changed?
    return false unless saved_change_to_settings?

    keys = %w[workspace_timezone workspace_working_hours workspace_breaks workspace_days_off]
    before, after = saved_change_to_settings
    before.to_h.slice(*keys) != after.to_h.slice(*keys)
  end
  before_destroy :lock_for_destroy, prepend: true
  after_destroy :remove_account_sequences

  def agents
    users.where(account_users: { role: :agent })
  end

  def administrators
    users.where(account_users: { role: :administrator })
  end

  def all_conversation_tags
    # returns array of tags
    conversation_ids = conversations.pluck(:id)
    ActsAsTaggableOn::Tagging.includes(:tag)
                             .where(context: 'labels',
                                    taggable_type: 'Conversation',
                                    taggable_id: conversation_ids)
                             .map { |tagging| tagging.tag.name }
  end

  def webhook_data
    {
      id: id,
      name: name
    }
  end

  def inbound_email_domain
    GlobalConfig.get('MAILER_INBOUND_EMAIL_DOMAIN')['MAILER_INBOUND_EMAIL_DOMAIN'] || ENV.fetch('MAILER_INBOUND_EMAIL_DOMAIN', false)
  end

  def support_email
    ENV.fetch('MAILER_SENDER_EMAIL') { GlobalConfig.get('MAILER_SUPPORT_EMAIL')['MAILER_SUPPORT_EMAIL'] }
  end

  def logo_url
    return unless logo.attached?

    url_for(logo)
  end

  def scheduling_contact_required?
    return true unless settings.is_a?(Hash)

    value = settings['scheduling_contact_required']
    value.nil? || ActiveModel::Type::Boolean.new.cast(value)
  end

  def scheduling_company_enabled?
    return true unless settings.is_a?(Hash)

    value = settings['scheduling_company_enabled']
    value.nil? || ActiveModel::Type::Boolean.new.cast(value)
  end

  def client_languages
    Whatsapp::SupportedLanguages.normalize_list(settings.to_h['client_languages'])
  end
  alias resolved_client_languages client_languages

  def primary_client_language
    resolved_client_languages.first || 'ru'
  end

  def bilingual_templates_enabled?
    ActiveModel::Type::Boolean.new.cast(settings.to_h['bilingual_templates_enabled']) == true
  end

  def audio_transcriptions_enabled?
    ActiveModel::Type::Boolean.new.cast(settings.to_h['audio_transcriptions'])
  end

  def call_transcriptions_enabled?
    value = settings.to_h['call_transcriptions']
    value = settings.to_h['audio_transcriptions'] if value.nil?
    ActiveModel::Type::Boolean.new.cast(value)
  end

  def workspace_assignment_policy_selected?
    conversation_assignment_policy_id.present?
  end

  def conversation_auto_assignment_enabled?
    value = conversation_auto_assignment_enabled
    value.nil? || ActiveModel::Type::Boolean.new.cast(value)
  end

  def conversation_assign_on_first_reply_enabled?
    ActiveModel::Type::Boolean.new.cast(conversation_assign_on_first_reply_enabled)
  end

  def conversation_assign_on_note_or_resolve_enabled?
    ActiveModel::Type::Boolean.new.cast(conversation_assign_on_note_or_resolve_enabled)
  end

  def workspace_assignment_policy
    return unless workspace_assignment_policy_selected?

    assignment_policies.find_by(id: conversation_assignment_policy_id, enabled: true)
  end

  def workspace_assignment_policy_available?
    !workspace_assignment_policy_selected? || workspace_assignment_policy.present?
  end

  def usage_limits
    {
      agents: ChatwootApp.max_limit.to_i,
      inboxes: ChatwootApp.max_limit.to_i
    }
  end

  def locale_english_name
    # the locale can also be something like pt_BR, en_US, fr_FR, etc.
    # the format is `<locale_code>_<country_code>`
    # we need to extract the language code from the locale
    account_locale = locale&.split('_')&.first
    ISO_639.find(account_locale)&.english_name&.downcase || 'english'
  end

  def trial?
    custom_attributes&.dig('plan_type') == 'trial'
  end

  def trial_expires_at
    Time.zone.parse(custom_attributes['trial_expires_at'].to_s) if custom_attributes&.dig('trial_expires_at').present?
  rescue ArgumentError
    nil
  end

  def trial_active?
    trial? && trial_expires_at.present? && trial_expires_at > Time.current
  end

  def trial_expired?
    trial? && (trial_expires_at.blank? || trial_expires_at <= Time.current)
  end

  def trial_snapshot?
    snapshot = custom_attributes&.[](TRIAL_SNAPSHOT_KEY)
    snapshot.is_a?(Hash) && snapshot['features'].is_a?(Array)
  end

  # The flags the running or ended trial of this account granted; empty when there is no snapshot-backed trial.
  # Trials that started before the list was stored get the legacy fixed list.
  def granted_trial_features
    snapshot = custom_attributes&.[](TRIAL_SNAPSHOT_KEY)
    return [] unless snapshot.is_a?(Hash) && snapshot['features'].is_a?(Array)

    trial_features_for(snapshot)
  end

  def extend_trial!(days = Accounts::Plans.trial_days)
    with_lock do
      reload
      raise ArgumentError, 'Only a snapshot-backed trial can be extended' unless trial? && trial_snapshot?

      attrs = (custom_attributes || {}).deep_dup
      now = Time.current
      current_expiry = trial_expires_at
      base_time = current_expiry && current_expiry > now ? current_expiry : now
      reopening = attrs.delete('trial_expired_at').present?
      attrs['plan_type'] = 'trial'
      attrs['trial_expires_at'] = (base_time + days.days).iso8601
      self.custom_attributes = attrs
      reopen_trial! if reopening
      save!
    end
  end

  # Starts a full-feature trial. The snapshot, feature activation and expiry write happen under one row lock.
  #
  # What the end of the trial does to the limits is decided here. By default it blocks new operators and channels
  # (agents and inboxes go to 0): that is the rule for a clinic that signs up by itself or comes through the Platform
  # API. A super admin who starts a trial on a clinic that has a plan passes `keep_limits: true`: the trial then only
  # lends modules and its end leaves the limits alone (see #trial_locks_limits?).
  def activate_trial!(days = Accounts::Plans.trial_days, keep_limits: false)
    with_lock do
      reload
      current_plan = custom_attributes.to_h['plan_type']
      raise ArgumentError, 'A paid or manually assigned plan cannot be replaced by a trial' if current_plan.present? && current_plan != 'trial'

      snapshot_trial_state!(TRIAL_FEATURES, keep_limits: keep_limits)
      enable_features(*TRIAL_FEATURES)
      attrs = (custom_attributes || {}).deep_dup
      attrs['plan_type'] = 'trial'
      attrs['trial_expires_at'] = (Time.current + days.days).iso8601
      attrs.delete('trial_expired_at')
      self.custom_attributes = attrs
      save!
    end
  end

  # Ends only a snapshot-backed trial. Scheduled expiry rechecks expiry under this lock; an explicit
  # superadmin action may end an active trial early, but cannot mutate a manually assigned plan.
  #
  # The functions the trial granted are taken back, except the ones the plan of the clinic wants (a module applied
  # during the trial belongs to the clinic). The clinic is also locked out of new operators and channels (limits 0, the
  # earlier values stay in the snapshot) unless the trial does not lock the limits, see #trial_locks_limits?.
  def expire_trial!(only_if_expired: false)
    with_lock do
      reload
      attrs = (custom_attributes || {}).deep_dup
      snapshot = attrs[TRIAL_SNAPSHOT_KEY]
      return false unless eligible_for_trial_expiry?(attrs, snapshot, only_if_expired)

      mark_trial_expired(attrs, snapshot)
      save!
      true
    end
  end

  # Whether the end of the trial of this clinic blocks new operators and channels (agents and inboxes limits go to 0).
  # It does, unless a super admin started the trial on a clinic that has a plan (`keep_limits` in the trial snapshot):
  # a trial that nobody chose for the clinic (self-registration, the Platform API) keeps ending the way it always did.
  #
  # `assuming_plan: true` answers for the moment after a plan has been applied (the preview of the plan uses it).
  def trial_locks_limits?(assuming_plan: false)
    locks_limits_at_trial_end?(custom_attributes.to_h, assuming_plan: assuming_plan)
  end

  # The operator and channel limits that the end of a trial put at 0 and that still sit there, each with the value it had before the
  # trial (nil: the limit was not set, so it is taken off again): { 'agents' => 5, 'inboxes' => nil }. Empty while the trial runs,
  # when the trial has no snapshot (a trial typed in by hand locked nothing), when its end kept the limits, and once the limits
  # have been given back (a limit that is not 0 now is somebody's decision and is left alone). A snapshot from before the
  # `limits_locked` mark always locked them. Applying a plan gives these back (Accounts::ApplyPlan).
  def trial_held_limits
    snapshot = custom_attributes.to_h[TRIAL_SNAPSHOT_KEY]
    return {} unless snapshot.is_a?(Hash) && snapshot['limits_locked'] != false && trial_expired?

    before = Hash(snapshot['limits'])
    held = trial_lockable_limits.select { |key| zero_limit?(key) }.index_with { |key| before[key] }
    held.reject { |_key, value| value.is_a?(Numeric) && value.zero? }
  end

  # Upload/quota reads use the last background measurement. A cold HTTP read must never traverse recording directories.
  def local_recordings_bytes
    overview = Accounts::StorageOverviewService.new(account: self)
    overview.schedule_refresh
    measured = overview.snapshot&.dig(:recording_total_bytes)
    measured.nil? ? Redis::Alfred.get(local_recordings_last_good_cache_key).to_i : measured.to_i
  end

  def local_recordings_bytes_cache_key
    "account:#{id}:local_recordings_bytes"
  end

  def local_recordings_last_good_cache_key
    "account:#{id}:local_recordings_bytes_last_good"
  end

  def storage_breakdown(force_refresh: false, heavy_recordings: nil, recording_usage: nil)
    unless force_refresh || recording_usage
      cached = Accounts::StorageOverviewService.new(account: self).schedule_refresh
      return cached[:breakdown] if cached

      return %i[recordings audio images videos documents captain other trash total last_updated_at]
             .index_with { nil }.merge(calculating: true, by_inbox: [])
    end

    calculate_storage_breakdown(heavy_recordings: heavy_recordings, recording_usage: recording_usage)
  end

  # rubocop:disable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity, Metrics/MethodLength
  def calculate_storage_breakdown(heavy_recordings: nil, recording_usage: nil)
    recording_usage ||= Storage::RecordingInventory.new(account: self).calculate
    recording_usage[:primary_rows].each { |session, bytes| heavy_recordings&.add(session: session, byte_size: bytes) }
    usage_by_type = owned_attachment_usage_rows.each_with_object(Hash.new(0)) do |(_blob_id, size, file_type), totals|
      type = Attachment.file_types.key(file_type)
      totals[type] += size.to_i if type
    end
    audio_bytes = usage_by_type['audio'].to_i
    image_bytes = usage_by_type['image'].to_i
    video_bytes = usage_by_type['video'].to_i
    doc_bytes = usage_by_type['file'].to_i

    active_attachment_blob_ids = tenant_attachment_records_scope.where("(attachments.meta->'trash') IS NULL")
                                                                .select('active_storage_attachments.blob_id').distinct
    trash_attachment_blob_ids = tenant_attachment_records_scope.where("(attachments.meta->'trash') IS NOT NULL")
                                                               .select('active_storage_attachments.blob_id').distinct
    has_captain_docs = defined?(Captain::Document) && Captain::Document.table_exists? &&
                       Captain::Document.exists?(account_id: id)
    if has_captain_docs
      captain_source_blob_ids = ActiveStorage::Attachment.where(record_type: 'Captain::Document', name: %w[pdf_file source_file])
                                                         .where(record_id: Captain::Document.where(account_id: id).select(:id))
                                                         .select(:blob_id).distinct
      captain_blob_ids_sql = if defined?(ActiveStorage::VariantRecord) && ActiveStorage::VariantRecord.table_exists?
                               AccountLimits::StorageUsageService.source_with_variants_cte_sql(captain_source_blob_ids)
                             else
                               captain_source_blob_ids.to_sql
                             end
      shared_active_captain_blob_ids = active_attachment_blob_ids
                                       .where("active_storage_attachments.blob_id IN (#{captain_blob_ids_sql})")
      exclusive_captain_blob_ids_sql = "SELECT blob_id FROM (#{captain_blob_ids_sql}) captain_blobs " \
                                       "EXCEPT (#{shared_active_captain_blob_ids.to_sql})"
      captain_bytes = ActiveStorage::Blob.where("active_storage_blobs.id IN (#{exclusive_captain_blob_ids_sql})")
                                         .sum(:byte_size).to_i
    else
      captain_bytes = 0
    end

    shared_active_trash_blob_ids = active_attachment_blob_ids
                                   .where(active_storage_attachments: { blob_id: trash_attachment_blob_ids })
    exclusive_trash_blob_ids_sql = "(#{trash_attachment_blob_ids.to_sql}) EXCEPT (#{shared_active_trash_blob_ids.to_sql})"
    if has_captain_docs
      exclusive_trash_blob_ids_sql = "#{exclusive_trash_blob_ids_sql} " \
                                     "EXCEPT SELECT blob_id FROM (#{captain_blob_ids_sql}) captain_blobs"
    end
    trash_att_bytes = ActiveStorage::Blob.where("active_storage_blobs.id IN (#{exclusive_trash_blob_ids_sql})")
                                         .sum(:byte_size).to_i

    storage_service = AccountLimits::StorageUsageService.new(account: self)
    rec_bytes = recording_usage[:total]
    active_recordings_bytes = recording_usage[:active]
    trashed_recordings_bytes = recording_usage[:trash]
    active_bytes = storage_service.active_storage_bytes
    total_bytes = active_bytes + rec_bytes

    trash_bytes = trashed_recordings_bytes + trash_att_bytes
    active_storage_known = audio_bytes + image_bytes + video_bytes + doc_bytes + captain_bytes + trash_att_bytes
    other_bytes = [active_bytes - active_storage_known, 0].max

    {
      recordings: active_recordings_bytes,
      audio: audio_bytes,
      images: image_bytes,
      videos: video_bytes,
      documents: doc_bytes,
      captain: captain_bytes,
      other: other_bytes,
      trash: trash_bytes,
      total: total_bytes,
      by_inbox: calculate_inbox_storage_breakdown(recording_usage: recording_usage, total_bytes: total_bytes),
      recordings_reconciled_at: Time.zone.at(recording_usage[:reconciled_at]).iso8601,
      last_updated_at: Time.current.iso8601
    }
  end
  # rubocop:enable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity, Metrics/MethodLength

  def owned_attachment_usage_rows
    scope = active_attachment_scope.where("(attachments.meta->'trash') IS NULL")
                                   .select(
                                     'DISTINCT ON (active_storage_blobs.id) active_storage_blobs.id, ' \
                                     'active_storage_blobs.byte_size, attachments.file_type'
                                   )
                                   .order('active_storage_blobs.id, attachments.file_type')

    ActiveRecord::Base.connection.select_rows(scope.to_sql)
  end

  def tenant_attachment_records_scope
    ActiveStorage::Attachment.joins(
      'INNER JOIN attachments ON attachments.id = active_storage_attachments.record_id ' \
      "AND active_storage_attachments.record_type = 'Attachment'"
    ).where(attachments: { account_id: id })
  end

  def active_attachment_scope
    tenant_attachment_records_scope.joins(:blob)
  end

  # rubocop:disable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity, Metrics/MethodLength
  def calculate_inbox_storage_breakdown(recording_usage: nil, total_bytes: nil)
    inbox_scope = active_attachment_scope.joins('INNER JOIN messages ON messages.id = attachments.message_id')
                                         .select(
                                           'DISTINCT ON (active_storage_blobs.id) active_storage_blobs.id, ' \
                                           'active_storage_blobs.byte_size, messages.inbox_id, attachments.id'
                                         )
                                         .where(messages: { account_id: id })
                                         .order('active_storage_blobs.id, messages.inbox_id NULLS LAST, attachments.id')
    inbox_rows = ActiveRecord::Base.connection.select_rows(inbox_scope.to_sql)
    inbox_usage = Hash.new { |usage, inbox_id| usage[inbox_id] = { bytes: 0, count: 0 } }
    inbox_rows.each do |_blob_id, bytes, inbox_id|
      inbox_usage[inbox_id][:bytes] += bytes.to_i
      inbox_usage[inbox_id][:count] += 1
    end

    recording_usage ||= Storage::RecordingInventory.new(account: self).calculate
    recordings_by_inbox = recording_usage[:by_inbox]

    rows = inboxes.select(:id, :name, :channel_type).map do |inbox|
      attachments = inbox_usage[inbox.id] || { bytes: 0, count: 0 }
      recordings = recordings_by_inbox[inbox.id] || { bytes: 0, count: 0 }
      {
        id: inbox.id,
        name: inbox.name,
        channel_type: inbox.channel_type,
        bytes: attachments[:bytes] + recordings[:bytes],
        files_count: attachments[:count] + recordings[:count]
      }
    end

    # Captain files, unattached blobs and unlinked local recordings still belong to the shared physical
    # quota. Keep them in a clearly named bucket so the inbox totals add up to the account total.
    known_bytes = rows.sum { |row| row[:bytes] }
    usage = AccountLimits::StorageUsageService.new(account: self)
    # Same physical total as the breakdown: it does not depend on whether recordings count towards the quota.
    total_bytes ||= usage.active_storage_bytes + recording_usage[:total]
    unassigned_bytes = [total_bytes - known_bytes, 0].max
    if unassigned_bytes.positive?
      rows << {
        id: nil,
        name: I18n.t('storage_management.no_channel'),
        channel_type: nil,
        bytes: unassigned_bytes,
        files_count: 0
      }
    end
    rows
  end
  # rubocop:enable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity, Metrics/MethodLength

  def domain
    nil
  end

  private

  def refresh_crm_appointment_timezone
    return unless feature_enabled?('crm_deals')

    crm_pipelines.active.where("appointment_automation ->> 'enabled' = 'true'").find_each do |pipeline|
      Crm::Appointments::RefreshPipelineJob.perform_later(id, pipeline.id)
    end
  rescue StandardError => e
    Rails.logger.warn("CRM timezone refresh enqueue failed: account_id=#{id} error=#{e.class.name}")
  end

  # Remembers the enabled features and the agent/inbox limits from before the trial. The first snapshot wins,
  # so repeated activations or expirations never overwrite what the account originally had.
  # The first snapshot must win; the only nested branch upgrades a legacy limits-only snapshot on explicit opt-in.
  # rubocop:disable Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
  def snapshot_pre_trial_state!(limits_only: false)
    attrs = (custom_attributes || {}).dup
    snapshot = attrs[TRIAL_SNAPSHOT_KEY].is_a?(Hash) ? attrs[TRIAL_SNAPSHOT_KEY].deep_dup : nil
    if snapshot
      complete_explicit_trial_snapshot!(attrs, snapshot) unless limits_only || snapshot['features'].is_a?(Array)
      return
    end

    snapshot = { 'limits' => (limits || {}).slice(*TRIAL_LOCKED_LIMITS), 'taken_at' => Time.current.iso8601 }
    snapshot['features'] = selected_feature_flags.map(&:to_s) unless limits_only
    self.custom_attributes = attrs.merge(TRIAL_SNAPSHOT_KEY => snapshot)
  end
  # rubocop:enable Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity

  # Writes the end of the trial into the (unsaved) account: the dates, the functions taken back and, unless the trial
  # keeps the limits, the locked limits. `snapshot` is the trial snapshot inside `attrs`.
  def mark_trial_expired(attrs, snapshot)
    lock_limits = locks_limits_at_trial_end?(attrs)
    snapshot['limits_locked'] = lock_limits
    attrs['trial_expires_at'] = 1.minute.ago.iso8601
    attrs['trial_expired_at'] = Time.current.iso8601
    self.custom_attributes = attrs
    disable_features(*(trial_features_for(snapshot) - snapshot['features'] - planned_features(attrs)))
    self.limits = (limits || {}).merge(trial_lockable_limits(attrs).index_with { 0 }) if lock_limits
  end

  # The limits the end of a trial may put at 0: not the ones a super admin chose for this account (a number or «без ограничений»,
  # see Accounts::LimitSettings), which no trial overwrites
  def trial_lockable_limits(attributes = custom_attributes)
    TRIAL_LOCKED_LIMITS - Accounts::LimitSettings.marks_in(attributes).keys
  end

  def zero_limit?(key)
    value = limits.to_h[key]
    value.is_a?(Numeric) && value.zero?
  end

  # `keep_limits` is written into the snapshot by #activate_trial!; it only counts for a clinic that has a plan.
  def locks_limits_at_trial_end?(attrs, assuming_plan: false)
    snapshot = attrs[TRIAL_SNAPSHOT_KEY]
    keeps = snapshot.is_a?(Hash) && snapshot['keep_limits'] == true
    !(keeps && (assuming_plan || attrs[Accounts::ApplyPlan::PLAN_KEY].present?))
  end

  # The functions the plan of the clinic wants on (base, its modules, the always-on ones); none without a plan. A
  # module applied during the trial is in this list, so the end of the trial leaves it switched on.
  def planned_features(attrs)
    return [] if attrs[Accounts::ApplyPlan::PLAN_KEY].blank?

    Accounts::Plans.features_for(Accounts::Plans.known_modules(attrs[Accounts::ApplyPlan::MODULES_KEY]))
  end

  def eligible_for_trial_expiry?(attrs, snapshot, only_if_expired)
    trial? && snapshot.is_a?(Hash) && snapshot['features'].is_a?(Array) &&
      attrs['trial_expired_at'].blank? &&
      (!only_if_expired || trial_expires_at.blank? || trial_expires_at <= Time.current)
  end

  def complete_explicit_trial_snapshot!(attrs, snapshot)
    # Preserve the first feature snapshot; a legacy limits-only snapshot gains features only on explicit opt-in.
    snapshot['features'] = selected_feature_flags.map(&:to_s)
    snapshot['taken_at'] ||= Time.current.iso8601
    snapshot['limits'] ||= (limits || {}).slice(*TRIAL_LOCKED_LIMITS)
    self.custom_attributes = attrs.merge(TRIAL_SNAPSHOT_KEY => snapshot)
  end

  # An expired trial that gets extended gets its trial features and, if the end of the trial locked them, its previous
  # limits back. A trial that ended on a clinic with a plan did not touch the limits, so there is nothing to give back
  # (an older snapshot has no `limits_locked` and always locked them).
  def reopen_trial!
    snapshot = custom_attributes[TRIAL_SNAPSHOT_KEY] || {}
    enable_features(*trial_features_for(snapshot)) if snapshot.key?('features')
    return if snapshot['limits_locked'] == false

    chosen = Accounts::LimitSettings.marks_in(custom_attributes).keys
    self.limits = (limits || {}).except(*trial_lockable_limits).merge((snapshot['limits'] || {}).except(*chosen))
  end

  # The exact list a trial granted is stored in its snapshot when the trial starts, so later changes of the plans
  # never change what an already running trial takes back. A snapshot without a list is a trial from before that.
  def trial_features_for(snapshot)
    stored = snapshot['trial_features']
    stored.is_a?(Array) && stored.any? ? stored : LEGACY_TRIAL_FEATURES
  end

  # Takes the pre-trial snapshot and stores in it the exact list of flags this trial grants and whether its end keeps the
  # limits. A snapshot that already existed without a list stands for the legacy grant, which stays part of what this
  # trial hands out and takes back.
  def snapshot_trial_state!(features, keep_limits: false)
    had_snapshot = custom_attributes.to_h[TRIAL_SNAPSHOT_KEY].is_a?(Hash)
    snapshot_pre_trial_state!

    attrs = (custom_attributes || {}).deep_dup
    snapshot = attrs[TRIAL_SNAPSHOT_KEY]
    return unless snapshot.is_a?(Hash)

    snapshot['trial_features'] = (snapshot['trial_features'] || (had_snapshot ? LEGACY_TRIAL_FEATURES : [])) | features
    snapshot['keep_limits'] = keep_limits
    self.custom_attributes = attrs
  end

  def storage_limit_account
    self
  end

  def notify_creation
    Rails.configuration.dispatcher.dispatch(ACCOUNT_CREATED, Time.zone.now, account: self)
  end

  trigger.after(:insert).for_each(:row) do
    "execute format('create sequence IF NOT EXISTS conv_dpid_seq_%s', NEW.id);"
  end

  trigger.name('camp_dpid_before_insert').after(:insert).for_each(:row) do
    "execute format('create sequence IF NOT EXISTS camp_dpid_seq_%s', NEW.id);"
  end

  def validate_limit_keys
    # method overridden in enterprise module
  end

  def normalize_default_settings
    self.settings = (settings || {}).dup
    settings['audio_transcriptions'] = true if settings['audio_transcriptions'].nil?
    # Call transcription follows audio_transcriptions while unset; new accounts start with it off.
    settings['call_transcriptions'] = false if new_record? && settings['call_transcriptions'].nil?
  end

  def validate_shadow_training_settings
    values = shadow_training_settings
    valid = values.is_a?(Hash) && valid_shadow_training_values?(values)
    errors.add(:shadow_training_settings, 'invalid sampling settings') unless valid
  rescue ArgumentError, TypeError
    errors.add(:shadow_training_settings, 'invalid ramp-up start')
  end

  def valid_shadow_training_values?(values)
    keys = %w[mode percentage ramp_up_days auto_transition ramp_up_started_at ramp_up_daily_cap monthly_budget_usd]
    return false if (values.keys - keys).any?
    return false unless %w[auto off ramp_up maintenance custom].include?(values.fetch('mode', 'auto'))
    return false unless [14, 30].include?(values.fetch('ramp_up_days', 14))
    return false unless [true, false].include?(values.fetch('auto_transition', true))

    Time.iso8601(values['ramp_up_started_at']) if values.key?('ramp_up_started_at')
    valid_shadow_training_caps?(values)
  end

  def valid_shadow_training_caps?(values)
    percentage = values.fetch('percentage', 10)
    percentage.is_a?(Integer) && percentage.between?(0, 100) &&
      valid_shadow_daily_cap?(values['ramp_up_daily_cap']) && valid_shadow_monthly_budget?(values['monthly_budget_usd'])
  end

  def valid_shadow_daily_cap?(cap)
    cap.nil? || (cap.is_a?(Integer) && cap >= 0) || %w[unlimited none off].include?(cap.to_s.strip.downcase)
  end

  def valid_shadow_monthly_budget?(budget)
    budget.nil? || (budget.is_a?(Numeric) && budget >= 0) || %w[unlimited none off].include?(budget.to_s.strip.downcase)
  end

  def validate_reporting_timezone
    return if reporting_timezone.blank? || ActiveSupport::TimeZone[reporting_timezone].present?

    errors.add(:reporting_timezone, I18n.t('errors.account.reporting_timezone.invalid'))
  end

  def lock_for_destroy
    return unless persisted?

    self.class.where(id: id).lock('FOR UPDATE').pick(:id)
    %i[autodialer_setting autodialer_attempts autodialer_clips].each do |name|
      association(name).reset if association_cached?(name)
    end
  end

  def remove_account_sequences
    ActiveRecord::Base.connection.exec_query("drop sequence IF EXISTS camp_dpid_seq_#{id}")
    ActiveRecord::Base.connection.exec_query("drop sequence IF EXISTS conv_dpid_seq_#{id}")
  end
end

Account.prepend_mod_with('Account')
Account.prepend_mod_with('Account::PlanUsageAndLimits')
Account.include_mod_with('Concerns::Account')
Account.include_mod_with('Audit::Account')

# rubocop:enable Metrics/ClassLength

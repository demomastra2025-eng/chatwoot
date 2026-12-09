# rubocop:disable Layout/LineLength

# == Schema Information
#
# Table name: contacts
#
#  id                    :integer          not null, primary key
#  additional_attributes :jsonb
#  blocked               :boolean          default(FALSE), not null
#  contact_type          :integer          default("visitor")
#  country_code          :string           default("")
#  custom_attributes     :jsonb
#  email                 :string
#  identifier            :string
#  last_activity_at      :datetime
#  last_name             :string           default("")
#  location              :string           default("")
#  middle_name           :string           default("")
#  name                  :string           default("")
#  notifications_muted   :boolean          default(FALSE), not null
#  phone_number          :string
#  created_at            :datetime         not null
#  updated_at            :datetime         not null
#  account_id            :integer          not null
#  company_id            :bigint
#  owner_id              :bigint
#
# Indexes
#
#  idx_contacts_account_medelement_patient_code          (account_id, ((custom_attributes ->> 'medelement_patient_code'::text))) UNIQUE WHERE ((custom_attributes ->> 'medelement_patient_code'::text) IS NOT NULL)
#  index_contacts_on_account_id                          (account_id)
#  index_contacts_on_account_id_and_contact_type         (account_id,contact_type)
#  index_contacts_on_account_id_and_last_activity_at     (account_id,last_activity_at DESC NULLS LAST)
#  index_contacts_on_blocked                             (blocked)
#  index_contacts_on_company_id                          (company_id)
#  index_contacts_on_lower_email_account_id              (lower((email)::text), account_id)
#  index_contacts_on_name_email_phone_number_identifier  (name,email,phone_number,identifier) USING gin
#  index_contacts_on_nonempty_fields                     (account_id,email,phone_number,identifier) WHERE (((email)::text <> ''::text) OR ((phone_number)::text <> ''::text) OR ((identifier)::text <> ''::text))
#  index_contacts_on_owner_id                            (owner_id)
#  index_contacts_on_phone_number_and_account_id         (phone_number,account_id)
#  index_resolved_contact_account_id                     (account_id) WHERE (((email)::text <> ''::text) OR ((phone_number)::text <> ''::text) OR ((identifier)::text <> ''::text))
#  uniq_email_per_account_contact                        (email,account_id) UNIQUE
#  uniq_identifier_per_account_contact                   (identifier,account_id) UNIQUE
#
# Foreign Keys
#
#  fk_rails_...  (owner_id => users.id)
#

# rubocop:enable Layout/LineLength

class Contact < ApplicationRecord
  DISPLAY_PREFERENCES_KEY = 'display_preferences'.freeze
  PRIMARY_NAME_SOURCE_KEY = 'primary_name_source'.freeze
  PRIMARY_AVATAR_SOURCE_KEY = 'primary_avatar_source'.freeze
  DISPLAY_SOURCE_KIND_MANUAL = 'manual'.freeze
  DISPLAY_SOURCE_KIND_CONTACT_AVATAR = 'contact_avatar'.freeze
  DISPLAY_SOURCE_KIND_CHANNEL_PROFILE = 'channel_profile'.freeze
  CLIENT_LANGUAGE_KEY = 'client_language'.freeze
  CLIENT_LANGUAGE_SOURCE_KEY = 'client_language_source'.freeze
  CLIENT_LANGUAGE_CONFIDENCE_KEY = 'client_language_confidence'.freeze
  CLIENT_LANGUAGE_COUNTS_KEY = 'client_language_counts'.freeze
  CLIENT_LANGUAGE_BREAKDOWN_KEY = 'client_language_breakdown'.freeze
  CLIENT_LANGUAGE_SOURCE_MANUAL = 'manual'.freeze
  CLIENT_LANGUAGE_SOURCE_AI = 'ai'.freeze
  SERVER_OWNED_CLIENT_LANGUAGE_KEYS = [
    CLIENT_LANGUAGE_KEY,
    CLIENT_LANGUAGE_SOURCE_KEY,
    CLIENT_LANGUAGE_CONFIDENCE_KEY,
    CLIENT_LANGUAGE_COUNTS_KEY,
    CLIENT_LANGUAGE_BREAKDOWN_KEY
  ].freeze

  include Avatarable
  include AvailabilityStatusable
  include Labelable
  include LlmFormattable

  attr_accessor :skip_runtime_events, :preserve_demoted_primary_phone

  validates :account_id, presence: true
  validates :email, allow_blank: true, uniqueness: { scope: [:account_id], case_sensitive: false },
                    format: { with: Devise.email_regexp, message: I18n.t('errors.contacts.email.invalid') },
                    unless: :owner_sync_update?
  validates :identifier, allow_blank: true, uniqueness: { scope: [:account_id] }, unless: :owner_sync_update?
  validates :phone_number,
            allow_blank: true, uniqueness: { scope: [:account_id] },
            format: { with: /\+[1-9]\d{1,14}\z/, message: I18n.t('errors.contacts.phone_number.invalid') },
            unless: :owner_sync_update?
  validate :phone_number_not_owned_by_other_contact_phone, unless: :owner_sync_update?
  validate :owner_belongs_to_account

  belongs_to :account
  belongs_to :owner, class_name: 'User', optional: true
  has_many :assignment_client_ownerships, dependent: :delete_all
  has_many :assignment_quota_usages, dependent: :delete_all
  has_many :campaign_deliveries, dependent: :delete_all
  has_many :campaign_audience_recipients, dependent: :nullify
  has_many :communication_threads, dependent: :destroy
  has_many :conversations, dependent: :destroy_async
  has_many :contact_inboxes, dependent: :destroy_async
  has_many :contact_channel_profiles, dependent: :destroy
  has_many :contact_phones, dependent: :delete_all
  has_many :shared_phone_dependents, class_name: 'ContactPhone', foreign_key: :owner_contact_id,
                                     dependent: :nullify, inverse_of: :owner_contact
  has_many :crm_deal_contacts, class_name: 'Crm::DealContact', dependent: :destroy_async
  has_many :crm_deals, through: :crm_deal_contacts, source: :deal
  has_many :crm_tasks, class_name: 'Crm::Task', dependent: :nullify, inverse_of: :contact
  has_many :csat_survey_responses, dependent: :destroy_async
  has_many :inboxes, through: :contact_inboxes
  has_many :messages, as: :sender, dependent: :destroy_async
  has_many :meta_ad_referrals, dependent: :nullify
  has_many :notes, dependent: :destroy_async
  has_many :scheduling_appointments, dependent: :nullify, class_name: 'Scheduling::Appointment'
  has_many :patient_scheduling_appointments, dependent: :nullify, class_name: 'Scheduling::Appointment',
                                             foreign_key: :patient_contact_id, inverse_of: :patient_contact
  before_validation :prepare_contact_attributes, :normalize_phone_number, :lock_phone_identity, unless: :owner_sync_update?
  before_save -> { Contacts::PatientSharedPhonePolicy.apply!(self) }, unless: :owner_sync_update?
  before_save :sync_contact_attributes, unless: :owner_sync_update?
  after_save :sync_contact_phones_from_contact!, unless: :owner_sync_saved?
  after_commit :sync_unified_owner, if: :saved_change_to_owner_id?
  after_commit :enqueue_shared_phone_release, on: [:update, :destroy]
  after_create_commit :dispatch_create_event, :ip_lookup
  after_update_commit :dispatch_update_event
  after_update_commit :cancel_suppressed_automation_touches, if: :automation_notifications_newly_suppressed?
  after_destroy_commit :dispatch_destroy_event

  enum contact_type: { visitor: 0, lead: 1, customer: 2 }

  scope :order_on_last_activity_at, lambda { |direction|
    order(
      Arel::Nodes::SqlLiteral.new(
        sanitize_sql_for_order("\"contacts\".\"last_activity_at\" #{direction}
          NULLS LAST")
      )
    )
  }
  scope :order_on_created_at, lambda { |direction|
    order(
      Arel::Nodes::SqlLiteral.new(
        sanitize_sql_for_order("\"contacts\".\"created_at\" #{direction}
          NULLS LAST")
      )
    )
  }
  scope :order_on_company_name, lambda { |direction|
    order(
      Arel::Nodes::SqlLiteral.new(
        sanitize_sql_for_order(
          "\"contacts\".\"additional_attributes\"->>'company_name' #{direction}
          NULLS LAST"
        )
      )
    )
  }
  scope :order_on_city, lambda { |direction|
    order(
      Arel::Nodes::SqlLiteral.new(
        sanitize_sql_for_order(
          "\"contacts\".\"additional_attributes\"->>'city' #{direction}
          NULLS LAST"
        )
      )
    )
  }
  scope :order_on_country_name, lambda { |direction|
    order(
      Arel::Nodes::SqlLiteral.new(
        sanitize_sql_for_order(
          "\"contacts\".\"additional_attributes\"->>'country' #{direction}
          NULLS LAST"
        )
      )
    )
  }

  scope :order_on_name, lambda { |direction|
    order(
      Arel::Nodes::SqlLiteral.new(
        sanitize_sql_for_order(
          "CASE
           WHEN \"contacts\".\"name\" ~~* '^+\d*' THEN 'z'
           WHEN \"contacts\".\"name\"  ~~*  '^\b*' THEN 'z'
           ELSE LOWER(\"contacts\".\"name\")
           END #{direction}"
        )
      )
    )
  }

  # Find contacts that:
  # 1. Have no identification (email, phone_number, and identifier are NULL or empty string)
  # 2. Have no conversations
  # 3. Are older than the specified time period
  scope :stale_without_conversations, lambda { |time_period|
    where('contacts.email IS NULL OR contacts.email = ?', '')
      .where('contacts.phone_number IS NULL OR contacts.phone_number = ?', '')
      .where('contacts.identifier IS NULL OR contacts.identifier = ?', '')
      .where('contacts.created_at < ?', time_period)
      .where.missing(:conversations)
  }

  def sync_owner!(new_owner_id)
    with_owner_sync_write do
      update!(owner_id: new_owner_id)
    end
  end

  def get_source_id(inbox_id)
    contact_inboxes.find_by!(inbox_id: inbox_id).source_id
  end

  def display_full_name
    med_parts = medelement_full_name_parts
    return med_parts.join(' ') if med_parts.present?

    structured_contact_full_name
  end

  def structured_full_name_present?
    attrs = custom_attributes.to_h
    last_name.present? || middle_name.present? || attrs['medelement_last_name'].present? || attrs['medelement_middle_name'].present?
  end

  def self.strip_structured_name_suffix(value, *suffixes)
    return if value.blank?

    tokens = value.to_s.split
    suffixes.compact_blank.each { |suffix| tokens = trim_trailing_name_tokens(tokens, suffix.to_s.split) }
    tokens.join(' ').presence || value.to_s.squish.presence
  end

  def self.trim_trailing_name_tokens(tokens, suffix_tokens)
    return tokens if tokens.length <= suffix_tokens.length
    return tokens unless tokens.last(suffix_tokens.length).map(&:downcase) == suffix_tokens.map(&:downcase)

    tokens.first(tokens.length - suffix_tokens.length)
  end

  # The name and the avatar here are always the person's own (display_full_name / resolved_avatar_url), whatever
  # channel the event came from, so a list row, a dialog header and a contact panel never swap pictures between
  # events. The profile of the given contact_inbox is carried apart, as channel_profile, for per-channel places.
  def push_event_data(contact_inbox: nil, include_phone_relations: false)
    data = {
      additional_attributes: Contacts::IinPrivacy.mask_attributes_hash(additional_attributes),
      custom_attributes: Contacts::IinPrivacy.mask_attributes_hash(custom_attributes),
      email: email,
      id: id,
      identifier: Contacts::IinPrivacy.mask_identifier(identifier),
      last_name: last_name,
      middle_name: middle_name,
      name: display_full_name,
      owner_id: owner_id,
      owner: owner&.push_event_data,
      phone_number: phone_number,
      thumbnail: resolved_avatar_url,
      blocked: blocked,
      notifications_muted: notifications_muted,
      type: 'contact'
    }
    data[:phone_numbers] = Contacts::PhonePresenter.present(self, include_related: true) if include_phone_relations

    attach_channel_profile(data, contact_inbox)
  end

  # Tells open dashboards that a contact's number routing or history changed (number transfer, promotion hint).
  def dispatch_shared_phone_update_event
    Rails.configuration.dispatcher.dispatch(CONTACT_UPDATED, Time.zone.now, contact: self, changed_attributes: {},
                                                                            performed_by: Current.executed_by)
  end

  def webhook_data
    {
      account: account.webhook_data,
      additional_attributes: additional_attributes,
      avatar: resolved_avatar_url,
      custom_attributes: custom_attributes,
      email: email,
      id: id,
      identifier: identifier,
      name: display_full_name,
      owner_id: owner_id,
      owner: owner&.webhook_data,
      phone_number: phone_number,
      thumbnail: resolved_avatar_url,
      blocked: blocked,
      notifications_muted: notifications_muted
    }
  end

  def self.resolved_contacts(use_crm_v2: false)
    return where(contact_type: 'lead') if use_crm_v2

    where(contact_type: [:lead, :customer])
      .or(where("contacts.email <> '' OR contacts.phone_number <> '' OR contacts.identifier <> ''"))
  end

  def client_language
    Whatsapp::SupportedLanguages.normalize_code((additional_attributes || {})[CLIENT_LANGUAGE_KEY])
  end

  def client_language_source
    (additional_attributes || {})[CLIENT_LANGUAGE_SOURCE_KEY].to_s.presence
  end

  def client_language_confidence
    raw = (additional_attributes || {})[CLIENT_LANGUAGE_CONFIDENCE_KEY]
    return nil if raw.nil?

    Integer(raw.to_s, 10, exception: false)&.clamp(1, 100)
  end

  def preferred_client_language
    return client_language if client_language.present?

    conversations.reorder(id: :desc).limit(3).filter_map do |conv|
      Whatsapp::SupportedLanguages.normalize_code(conv.additional_attributes.to_h['captain_patient_language'])
    end.first
  end

  def client_language_breakdown
    Contacts::LanguageStatsService.resolve_stored_breakdown(additional_attributes, client_language)
  end

  def record_detected_language!(raw_code)
    normalized = Whatsapp::SupportedLanguages.normalize_code(raw_code)
    return false if normalized.blank?

    Contacts::LanguageStatsService.refresh!(self, fallback_language: normalized)
  rescue StandardError => e
    Rails.logger.warn("[Contact#record_detected_language!] failed contact_id=#{id} error=#{e.class.name}")
    false
  end

  def display_preferences
    (additional_attributes || {}).with_indifferent_access[DISPLAY_PREFERENCES_KEY].to_h.deep_stringify_keys
  end

  def primary_name_source
    display_preferences[PRIMARY_NAME_SOURCE_KEY].to_h.deep_stringify_keys
  end

  def primary_avatar_source
    display_preferences[PRIMARY_AVATAR_SOURCE_KEY].to_h.deep_stringify_keys
  end

  def resolved_primary_name_source
    resolve_display_source(primary_name_source) || inferred_primary_name_source
  end

  def resolved_primary_avatar_source
    resolve_display_source(primary_avatar_source) || inferred_primary_avatar_source
  end

  def display_source_for_contact_inbox(contact_inbox, kind: DISPLAY_SOURCE_KIND_CHANNEL_PROFILE)
    return if contact_inbox.blank?

    profile = channel_profile_for(contact_inbox)
    {
      'kind' => kind,
      'contact_inbox_id' => contact_inbox.id,
      'inbox_id' => contact_inbox.inbox_id,
      'channel_type' => contact_inbox.inbox&.channel_type,
      'provider' => profile&.provider.presence || contact_inbox.inbox&.channel_type.to_s.demodulize.underscore,
      'source_id' => contact_inbox.source_id,
      'identifier' => profile&.identifier
    }.compact
  end

  def merge_display_source(additional_attributes:, key:, source:)
    attrs = (additional_attributes || {}).deep_stringify_keys
    next_source = source.to_h.deep_stringify_keys
    return attrs if next_source.blank?

    prefs = (attrs[DISPLAY_PREFERENCES_KEY] || {}).deep_stringify_keys
    attrs.merge(DISPLAY_PREFERENCES_KEY => prefs.merge(key => next_source))
  end

  def name_updates_allowed_for?(contact_inbox:, replaceable_current_name:, equivalent_contact_inbox: nil)
    source = resolve_display_source(primary_name_source)
    source ||= primary_name_source if declared_whatsapp_name_source?(primary_name_source, contact_inbox)
    if source.present?
      return true if display_source_matches_contact_inbox?(source, contact_inbox)

      return replaceable_current_name && display_source_matches_contact_inbox?(source, equivalent_contact_inbox)
    end

    replaceable_current_name
  end

  def avatar_updates_allowed_for?(contact_inbox:)
    source = resolve_display_source(primary_avatar_source)
    return display_source_matches_contact_inbox?(source, contact_inbox) if source.present?

    !linked_to_other_channel_type?(contact_inbox)
  end

  def resolved_avatar_url
    explicit_source = resolve_display_source(primary_avatar_source)
    explicit_avatar = avatar_url_from_source(explicit_source)
    return explicit_avatar if explicit_avatar.present?

    current_avatar = attached_avatar_url
    return current_avatar if current_avatar.present?

    name_avatar = avatar_url_from_source(resolve_display_source(primary_name_source))
    return name_avatar if name_avatar.present?

    fallback_avatar = stable_avatar_profile&.avatar_url.to_s
    return fallback_avatar if fallback_avatar.present?

    ''
  end

  def contact_avatar_url
    attached_avatar_url
  end

  def discard_invalid_attrs
    phone_number_format
    email_format
  end

  def self.from_email(email)
    find_by(email: email&.downcase)
  end

  def automation_notifications_suppressed?
    notifications_muted? || blocked?
  end

  def self.automation_contact_ids_for(record_or_contacts)
    Array.wrap(record_or_contacts).flat_map do |item|
      case item
      when nil then []
      when Integer, String then Array(AutomationRules::ContactCondition.normalize_id(item))
      when Contact then [item.id]
      when Reminder then reminder_automation_contact_ids(item)
      else AutomationRules::ContactCondition.contact_ids_of(item)
      end
    end.compact.uniq
  end

  def self.reminder_automation_contact_ids(reminder)
    ids = [reminder.target_contact_id]
    ids.concat(AutomationRules::ContactCondition.contact_ids_of(reminder.remindable)) if reminder.remindable.present?
    if ids.compact.empty?
      ids << reminder.target_conversation&.contact_id
      ids << reminder.conversation&.contact_id
    end
    ids.compact.uniq
  end
  private_class_method :reminder_automation_contact_ids

  def self.automation_notifications_suppressed_for?(record_or_contacts, account_id: nil)
    Reminders::SuppressedContactPolicy.suppressed_contact_for(record_or_contacts, account_id: account_id).present?
  end

  private

  def medelement_full_name_parts
    attrs = custom_attributes.to_h
    med_names = attrs.values_at('medelement_first_name', 'medelement_last_name', 'medelement_middle_name').map { |v| v.to_s.strip.presence }
    return [] if med_names.compact.empty?

    [
      med_names[0] || name.to_s.strip.presence,
      med_names[1] || last_name.to_s.strip.presence,
      med_names[2] || middle_name.to_s.strip.presence
    ].compact
  end

  def structured_contact_full_name
    parts = [name, last_name, middle_name].filter_map { |v| v.to_s.strip.presence }
    return name if parts.size <= 1

    first_tokens = parts.first.downcase.split
    [parts.first, *parts.drop(1).reject { |part| first_tokens.include?(part.downcase) }].join(' ')
  end

  def attach_channel_profile(data, contact_inbox)
    profile = channel_profile_for(contact_inbox)
    data[:channel_profile] = profile.push_event_data if profile.present?
    data
  end

  def channel_profile_for(contact_inbox)
    return if contact_inbox.blank?

    if contact_inbox.association(:channel_profile).loaded?
      profile = contact_inbox.channel_profile
      return profile if profile.present?
    end
    return contact_channel_profiles.find { |cp| cp.contact_inbox_id == contact_inbox.id } if association(:contact_channel_profiles).loaded?

    contact_channel_profiles.find_by(contact_inbox_id: contact_inbox.id)
  end

  def ip_lookup
    return if runtime_events_suppressed?
    return unless account.feature_enabled?('ip_lookup')

    ContactIpLookupJob.perform_later(self)
  end

  def phone_number_format
    return if phone_number.blank?

    self.phone_number = phone_number_was unless phone_number.match?(/\+[1-9]\d{1,14}\z/)
  end

  def email_format
    return if email.blank?

    self.email = email_was unless email.match(Devise.email_regexp)
  end

  def prepare_contact_attributes
    prepare_email_attribute
    prepare_jsonb_attributes
  end

  def normalize_phone_number
    return self.phone_number = nil if phone_number.blank?

    normalized_phone_number = ::Contacts::PhoneNumberNormalizer.normalize(
      phone_number,
      default_country: phone_number_default_country
    )
    self.phone_number = normalized_phone_number if normalized_phone_number.present?
  end

  def lock_phone_identity
    return unless account_id.present? && (new_record? || will_save_change_to_phone_number?)
    return if phone_number_in_database.blank? && phone_number.blank?
    return unless ActiveRecord::Base.connection.transaction_open?

    Contacts::PhoneIdentityLock.acquire!(account_id: account_id)
  end

  def prepare_email_attribute
    # So that the db unique constraint won't throw error when email is ''
    self.email = email.present? ? email.downcase : nil
  end

  def prepare_jsonb_attributes
    self.additional_attributes = {} if additional_attributes.blank?
    self.custom_attributes = {} if custom_attributes.blank?
  end

  def phone_number_default_country
    additional_attributes_country_code =
      additional_attributes.with_indifferent_access[:country_code].presence
    legacy_country_code = additional_attributes.with_indifferent_access[:country].to_s
    legacy_country_code = nil unless legacy_country_code.match?(/\A[a-z]{2}\z/i)

    country_code.presence || additional_attributes_country_code || legacy_country_code
  end

  def resolve_display_source(source)
    candidate = source.to_h.deep_stringify_keys
    return if candidate.blank?

    kind = candidate['kind'].to_s
    return candidate if kind == DISPLAY_SOURCE_KIND_MANUAL
    return candidate if kind == DISPLAY_SOURCE_KIND_CONTACT_AVATAR && attached_avatar_url.present?
    return candidate if kind == DISPLAY_SOURCE_KIND_CHANNEL_PROFILE && channel_profile_for_display_source(candidate).present?

    nil
  end

  def inferred_primary_name_source
    normalized_name = name.to_s.strip
    return if normalized_name.blank?

    profile = sorted_channel_profiles.find do |channel_profile|
      channel_profile.display_name.to_s.strip == normalized_name
    end

    display_source_for_channel_profile(profile)
  end

  def inferred_primary_avatar_source
    return({ 'kind' => DISPLAY_SOURCE_KIND_CONTACT_AVATAR }) if attached_avatar_url.present?

    profile = stable_avatar_profile
    display_source_for_channel_profile(profile)
  end

  def avatar_url_from_source(source)
    return '' if source.blank?

    case source['kind']
    when DISPLAY_SOURCE_KIND_CONTACT_AVATAR
      attached_avatar_url
    when DISPLAY_SOURCE_KIND_CHANNEL_PROFILE
      channel_profile_for_display_source(source)&.avatar_url.to_s
    else
      ''
    end
  end

  def attached_avatar_url
    return '' unless avatar.attached? && avatar.representable?

    url_for(avatar.representation(resize_to_fill: [250, nil]))
  end

  # The last avatar tier, when nothing is pinned or attached. Both personal-channel sync services stamp last_synced_at
  # on every incoming message, so ordering by sync recency here would swap the person's picture as messages alternate
  # between channels. The oldest linked channel that has an avatar wins instead, and it stays the same until that
  # channel loses its avatar or is unlinked. Also used for the primary avatar source that is reported, so the source
  # shown always matches the picture shown.
  def stable_avatar_profile
    channel_profiles_by_link_order.find { |profile| profile.avatar_url.present? }
  end

  # Fixed order that no sync touches: the contact inbox is created once per channel and a profile never moves to
  # another one. The profile id only breaks a tie that the unique contact_inbox_id index already rules out.
  def channel_profiles_by_link_order
    contact_channel_profiles.to_a.sort_by { |profile| [profile.contact_inbox_id, profile.id] }
  end

  # Newest sync first. Only for choices that mean "the channel that was active last" (which profile carries the
  # person's name); the avatar must not use it, see stable_avatar_profile.
  # Not memoized on the record: a copy made before a profile was created or synced would keep answering with the old
  # list after reload, and a payload built from it would show another avatar than the next one.
  def sorted_channel_profiles
    contact_channel_profiles.to_a.sort_by do |profile|
      [profile.last_synced_at || profile.updated_at || Time.zone.at(0), profile.id]
    end.reverse
  end

  def display_source_for_channel_profile(profile)
    return if profile.blank?

    {
      'kind' => DISPLAY_SOURCE_KIND_CHANNEL_PROFILE,
      'contact_inbox_id' => profile.contact_inbox_id,
      'inbox_id' => profile.inbox_id,
      'channel_type' => profile.channel_type,
      'provider' => profile.provider,
      'source_id' => profile.source_id,
      'identifier' => profile.identifier
    }.compact
  end

  def channel_profile_for_display_source(source)
    return if source.blank?

    source = source.to_h.deep_stringify_keys
    return unless source['kind'] == DISPLAY_SOURCE_KIND_CHANNEL_PROFILE

    return find_channel_profile_by_contact_inbox(source['contact_inbox_id']) if source['contact_inbox_id'].present?

    if source['identifier'].present?
      profile = find_channel_profile_by_identifier(source['identifier'])
      return profile if profile.present?
    end

    return if source['source_id'].blank?

    scope = contact_channel_profiles.where(source_id: source['source_id'])
    scope = scope.where(provider: source['provider']) if source['provider'].present?
    scope.order(last_synced_at: :desc, updated_at: :desc, id: :desc).first
  end

  def find_channel_profile_by_contact_inbox(contact_inbox_id)
    return contact_channel_profiles.find { |cp| cp.contact_inbox_id == contact_inbox_id.to_i } if association(:contact_channel_profiles).loaded?

    contact_channel_profiles.find_by(contact_inbox_id: contact_inbox_id)
  end

  def find_channel_profile_by_identifier(identifier)
    return contact_channel_profiles.find { |cp| cp.identifier == identifier.to_s } if association(:contact_channel_profiles).loaded?

    contact_channel_profiles.find_by(identifier: identifier)
  end

  def display_source_matches_contact_inbox?(source, contact_inbox)
    return false if source.blank? || contact_inbox.blank?
    return false unless source['kind'] == DISPLAY_SOURCE_KIND_CHANNEL_PROFILE

    return source['contact_inbox_id'].to_s == contact_inbox.id.to_s if source['contact_inbox_id'].present?

    source['source_id'].to_s == contact_inbox.source_id.to_s &&
      source['inbox_id'].to_s == contact_inbox.inbox_id.to_s
  end

  def declared_whatsapp_name_source?(source, contact_inbox)
    return false if contact_inbox.blank? || contact_inbox.inbox.account_id != account_id
    return false unless contact_inbox.inbox.channel_type == 'Channel::WhatsappWeb'

    expected = {
      'kind' => DISPLAY_SOURCE_KIND_CHANNEL_PROFILE,
      'provider' => 'whatsapp_web',
      'inbox_id' => contact_inbox.inbox_id.to_s,
      'source_id' => contact_inbox.source_id
    }
    return false unless expected.all? { |key, value| source[key].to_s == value }

    contact_inboxes.exists?(id: contact_inbox.id, inbox_id: contact_inbox.inbox_id, source_id: contact_inbox.source_id)
  end

  def linked_to_other_channel_type?(contact_inbox)
    return false if contact_inbox.blank?

    contact_inboxes.joins(:inbox).where.not(inboxes: { channel_type: contact_inbox.inbox.channel_type }).exists?
  end

  def sync_contact_attributes
    ::Contacts::SyncAttributes.new(self).perform
  end

  # M5(b): a primary number that this contact no longer holds may be promoted for a relative that has it as доп. номер.
  def enqueue_shared_phone_release
    released = destroyed? ? phone_number : (phone_number_before_last_save if saved_change_to_phone_number?)
    return if released.blank?
    return if !destroyed? && contact_phones.exists?(phone_number: released, primary: false, shared: false)

    Contacts::SharedPhoneReleasedJob.enqueue(account_id: account_id, phone: released, previous_holder_id: id)
  end

  def phone_number_not_owned_by_other_contact_phone
    return if phone_number.blank? || account_id.blank? || !ContactPhone.table_exists?

    scope = ContactPhone.where(account_id: account_id, phone_number: phone_number, primary: false, shared: false)
    scope = scope.where.not(contact_id: id) if id.present?
    errors.add(:phone_number, :taken) if scope.exists?
  end

  def sync_contact_phones_from_contact!
    return unless ContactPhone.table_exists?

    sync_primary_contact_phone!
    sync_shared_contact_phone!
  ensure
    self.preserve_demoted_primary_phone = false
  end

  def sync_primary_contact_phone!
    handle_previous_primary_contact_phone! if saved_change_to_phone_number?
    return clear_blank_primary_contact_phones! if phone_number.blank?

    ContactPhone.prune_stale_primary_mirrors!(account_id: account_id, phone_numbers: [phone_number])
    demote_other_primary_contact_phones!
    upsert_primary_contact_phone!
  end

  def clear_blank_primary_contact_phones!
    contact_phones.where(primary: true, shared: false).delete_all unless preserve_demoted_primary_phone
  end

  def demote_other_primary_contact_phones!
    contact_phones.where(primary: true).where.not(phone_number: phone_number)
                  .update_all(primary: false, updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
  end

  def upsert_primary_contact_phone!
    existing = contact_phones.find_by(phone_number: phone_number)
    if existing
      return if existing.primary? && !existing.shared? && existing.owner_contact_id.nil?

      existing.update_columns(primary: true, shared: false, owner_contact_id: nil, updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
    else
      contact_phones.create!(account_id: account_id, phone_number: phone_number, primary: true, shared: false)
    end
  end

  def handle_previous_primary_contact_phone!
    old_phone = phone_number_before_last_save.presence
    return if old_phone.blank? || old_phone == phone_number

    if preserve_demoted_primary_phone
      contact_phones.where(phone_number: old_phone, primary: true)
                    .update_all(primary: false, updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
    else
      contact_phones.where(phone_number: old_phone, primary: true, shared: false).delete_all
    end
  end

  def sync_shared_contact_phone!
    share = Contacts::SharedPhone.share_of(self)
    upsert_shared_contact_phone!(share) if share.present? && share.phone.to_s.match?(ContactPhone::E164_FORMAT) && share.phone != phone_number
    cleanup_cleared_shared_contact_phone!(share) if saved_change_to_custom_attributes?
  end

  def upsert_shared_contact_phone!(share)
    owner_id = share.owner_id if share.owner_id.present? && Contact.exists?(id: share.owner_id, account_id: account_id)
    existing = contact_phones.find_by(phone_number: share.phone)
    if existing.nil?
      contact_phones.create!(
        account_id: account_id,
        phone_number: share.phone,
        primary: false,
        shared: true,
        owner_contact_id: owner_id
      )
    elsif existing.shared? && owner_id.present? && existing.owner_contact_id != owner_id
      existing.update_columns(owner_contact_id: owner_id, updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
    end
  end

  def cleanup_cleared_shared_contact_phone!(active_share)
    return if phone_number.present?

    prev_shared = custom_attributes_before_last_save.to_h[Contacts::SharedPhone::SHARED_PHONE_KEY].presence
    return if prev_shared.blank? || prev_shared == phone_number || active_share&.phone == prev_shared
    return if Array(custom_attributes.to_h[Contacts::SharedPhone::SECONDARY_PHONES_KEY]).include?(prev_shared)

    contact_phones.where(phone_number: prev_shared, shared: true).delete_all
  end

  def sync_unified_owner
    return if destroyed?

    ::Contacts::OwnerSyncService.new(contact: self).perform
  end

  def owner_belongs_to_account
    return if owner_id.blank?
    return if account&.users&.exists?(id: owner_id)

    errors.add(:owner_id, 'must belong to the current account')
  end

  def with_owner_sync_write
    previous_value = @owner_sync_write
    @owner_sync_write = owner_only_update?
    yield
  ensure
    @owner_sync_write = previous_value
  end

  def owner_sync_update?
    @owner_sync_write == true && owner_only_update?
  end

  def owner_only_update?
    persisted? &&
      (changed_attribute_names_to_save - ['owner_id']).empty? &&
      attachment_changes.blank?
  end

  def owner_sync_saved?
    @owner_sync_write == true &&
      (saved_changes.keys - %w[owner_id updated_at]).empty? &&
      attachment_changes.blank?
  end

  def dispatch_create_event
    return if runtime_events_suppressed?

    Rails.configuration.dispatcher.dispatch(
      CONTACT_CREATED,
      Time.zone.now,
      contact: self,
      performed_by: Current.executed_by,
      medelement_outbound_snapshot: medelement_outbound_snapshot
    )
  end

  def dispatch_update_event
    return if runtime_events_suppressed?

    Rails.configuration.dispatcher.dispatch(
      CONTACT_UPDATED,
      Time.zone.now,
      contact: self,
      changed_attributes: previous_changes,
      performed_by: Current.executed_by,
      medelement_outbound_snapshot: medelement_outbound_snapshot
    )
  end

  def dispatch_destroy_event
    # Pass serialized data instead of ActiveRecord object to avoid DeserializationError
    # when the async EventDispatcherJob runs after the contact has been deleted
    contact_payload = Current.without_account_user { push_event_data.merge(account_id: account_id) }
    Rails.configuration.dispatcher.dispatch(
      CONTACT_DELETED,
      Time.zone.now,
      contact_data: contact_payload
    )
  end

  def runtime_events_suppressed?
    skip_runtime_events || Current.suppress_runtime_events
  end

  def medelement_outbound_snapshot
    return unless Current.executed_by.is_a?(User)

    Integrations::Medelement::OutboundChangeService.contact_event_snapshot(self)
  end

  def automation_notifications_newly_suppressed?
    (saved_change_to_notifications_muted? && notifications_muted?) ||
      (saved_change_to_blocked? && blocked?)
  end

  def cancel_suppressed_automation_touches
    Reminders::CancelSuppressedContactTouchesService.new(contact: self).perform
  end
end
Contact.include_mod_with('Concerns::Contact')

# frozen_string_literal: true

require 'digest'
require 'securerandom'

# == Schema Information
#
# Table name: telephony_sip_profiles
#
#  id                       :bigint           not null, primary key
#  agent_aor                :string
#  agent_ref                :string
#  availability_mode        :string           default("external_extension"), not null
#  credentials_ref          :string
#  enabled                  :boolean          default(TRUE), not null
#  fonoster_agent_ref       :string
#  fonoster_credentials_ref :string
#  internal_extension       :string           not null
#  last_synced_at           :datetime
#  managed_by               :string           default("onelink"), not null
#  metadata                 :jsonb            not null
#  ownership_status         :string           default("local"), not null
#  password_secret_ref      :string
#  profile_kind             :string           default("human_operator"), not null
#  sip_host                 :string
#  sip_password             :text
#  sip_username             :string
#  status                   :string           default("draft"), not null
#  created_at               :datetime         not null
#  updated_at               :datetime         not null
#  account_id               :bigint           not null
#  inbox_id                 :bigint
#  provider_connection_id   :bigint
#  user_id                  :bigint
#
# Indexes
#
#  idx_tel_sip_profiles_account_agent_aor                  (account_id,agent_aor) UNIQUE WHERE (agent_aor IS NOT NULL)
#  idx_tel_sip_profiles_account_agent_ref                  (account_id,agent_ref) UNIQUE WHERE (agent_ref IS NOT NULL)
#  idx_tel_sip_profiles_account_inbox_ext                  (account_id,inbox_id,internal_extension) UNIQUE
#  idx_tel_sip_profiles_account_provider_connection        (account_id,provider_connection_id)
#  idx_tel_sip_profiles_one_voice_agent_per_inbox          (account_id,inbox_id) UNIQUE WHERE ((profile_kind)::text = 'voice_agent'::text)
#  index_telephony_sip_profiles_on_account_id              (account_id)
#  index_telephony_sip_profiles_on_inbox_id                (inbox_id)
#  index_telephony_sip_profiles_on_provider_connection_id  (provider_connection_id)
#  index_telephony_sip_profiles_on_user_id                 (user_id)
#
# Foreign Keys
#
#  fk_rails_...  (account_id => accounts.id)
#  fk_rails_...  (inbox_id => inboxes.id)
#  fk_rails_...  (provider_connection_id => telephony_provider_connections.id)
#  fk_rails_...  (user_id => users.id)
#
class Telephony::SipProfile < ApplicationRecord
  self.table_name = 'telephony_sip_profiles'

  encrypts :sip_password if Chatwoot.encryption_configured?

  AVAILABILITY_MODES = %w[browser_webphone external_extension provider_extension].freeze
  PROFILE_KIND_HUMAN_OPERATOR = 'human_operator'
  PROFILE_KIND_VOICE_AGENT = 'voice_agent'
  PROFILE_KINDS = [PROFILE_KIND_HUMAN_OPERATOR, PROFILE_KIND_VOICE_AGENT].freeze
  STATUSES = %w[draft active disabled deleting failed].freeze
  OWNERSHIP_STATUSES = %w[local managed legacy_reference read_only deleting].freeze
  MANAGED_BY_ONELINK = 'onelink'

  belongs_to :account, class_name: '::Account'
  belongs_to :inbox, class_name: '::Inbox', optional: true
  belongs_to :user, class_name: '::User', optional: true
  belongs_to :provider_connection, class_name: '::Telephony::ProviderConnection', optional: true, inverse_of: :sip_profiles

  validates :internal_extension, presence: true
  validates :profile_kind, presence: true, inclusion: { in: PROFILE_KINDS }
  validates :availability_mode, presence: true, inclusion: { in: AVAILABILITY_MODES }
  validates :status, presence: true, inclusion: { in: STATUSES }
  validates :managed_by, presence: true
  validates :ownership_status, presence: true, inclusion: { in: OWNERSHIP_STATUSES }
  validates :internal_extension, uniqueness: { scope: %i[account_id inbox_id] }
  validates :profile_kind, uniqueness: { scope: %i[account_id inbox_id], conditions: -> { where(profile_kind: PROFILE_KIND_VOICE_AGENT) } },
                           if: :voice_agent?
  validates :agent_ref, uniqueness: { scope: :account_id, allow_blank: true }
  validates :agent_aor, uniqueness: { scope: :account_id, allow_blank: true }
  validate :validate_profile_kind_requirements
  validate :ensure_associations_belong_to_account

  before_validation :normalize_values
  before_save :refresh_registration_config_version, if: :registration_config_changed?

  scope :enabled, -> { where(enabled: true) }
  scope :recent, -> { order(updated_at: :desc, id: :desc) }
  scope :managed, -> { where(managed_by: MANAGED_BY_ONELINK, ownership_status: %w[local managed]) }
  scope :human_operator, -> { where(profile_kind: PROFILE_KIND_HUMAN_OPERATOR) }
  scope :voice_agent, -> { where(profile_kind: PROFILE_KIND_VOICE_AGENT) }

  def managed?
    managed_by == MANAGED_BY_ONELINK && ownership_status.in?(%w[local managed])
  end

  def human_operator?
    profile_kind == PROFILE_KIND_HUMAN_OPERATOR
  end

  def voice_agent?
    profile_kind == PROFILE_KIND_VOICE_AGENT
  end

  def read_only?
    !managed?
  end

  def to_telephony_h
    payload = {
      id: id,
      inbox_id: inbox_id,
      profile_kind: profile_kind,
      voice_agent: voice_agent?,
      user_id: user_id,
      user_name: user&.name,
      provider_connection_id: provider_connection_id,
      internal_extension: internal_extension,
      sip_username: sip_username,
      sip_password_configured: sip_password_configured?,
      sip_host: sip_host,
      agent_ref: agent_ref,
      agent_aor: agent_aor,
      credentials_ref: credentials_ref,
      enabled: enabled,
      availability_mode: availability_mode,
      status: status,
      registered_for_routing: registered_for_routing?,
      registration_state: exposed_registration_state,
      last_presence_source: metadata_value('last_presence_source'),
      last_presence_event_at: metadata_value('last_presence_event_at'),
      last_registration_failure: metadata_value(LAST_REGISTRATION_FAILURE_KEY),
      managed_by: managed_by,
      ownership_status: ownership_status,
      last_synced_at: last_synced_at,
      metadata: exposed_metadata
    }
    payload.compact
  end

  DEFAULT_REGISTRATION_TTL = 2.minutes
  DEFAULT_REGISTRATION_STABILITY_WINDOW = 10.seconds
  OFFLINE_REGISTRATION_METADATA = {
    'registration_state' => 'offline', 'presence' => 'offline', 'registered' => false, 'available' => false
  }.freeze
  private_constant :OFFLINE_REGISTRATION_METADATA
  BROWSER_REGISTRATION_LEASE_KEY = 'browser_registration_lease'
  LAST_BROWSER_TAKEOVER_KEY = 'last_browser_takeover'
  LEASE_TAKEOVER_REFUSED_CALL_IN_PROGRESS = 'call_in_progress'
  BrowserLeaseRequest = Data.define(:client_instance_id, :browser_instance_id, :user_id, :occurred_at, :takeover)
  private_constant :BrowserLeaseRequest
  LAST_REGISTRATION_FAILURE_KEY = 'last_registration_failure'
  REGISTRATION_CONFIG_VERSION_KEY = 'registration_config_version'
  REGISTRATION_CONTEXT_SIGNATURE_KEY = 'registration_context_signature'
  REGISTRATION_CONTEXT_KEYS = %w[
    id
    account_id
    inbox_id
    user_id
    profile_kind
    internal_extension
    sip_username
    sip_host
    agent_aor
    credentials_ref
    password_secret_ref
    availability_mode
    enabled
    status
    registration_config_version
  ].freeze
  # SIP host names are case-insensitive (RFC 3261 19.1.4). The webphone token gives the browser the
  # provider SIP domain as configured (Beeline: VPBX-COMPANY-….CLOUDPBX.BEELINE.KZ) while sip_host is
  # stored downcased, so the browser presence must not be refused over letter case.
  CASE_INSENSITIVE_REGISTRATION_CONTEXT_KEYS = %w[sip_host].freeze
  REGISTRATION_INSTANCE_CONTEXT_KEYS = %w[
    registration_instance_id
    janus_session_id
    janus_handle_id
    janus_unique_id
    janus_master_id
  ].freeze
  REQUIRED_BROWSER_REGISTRATION_CONTEXT_KEYS = %w[
    registration_instance_id
    janus_session_id
    janus_handle_id
  ].freeze
  REGISTRATION_CONFIG_ATTRIBUTES = %w[
    account_id
    inbox_id
    user_id
    profile_kind
    internal_extension
    sip_username
    sip_host
    agent_aor
    credentials_ref
    password_secret_ref
    availability_mode
    enabled
    status
    sip_password
  ].freeze

  def registration_config_version
    metadata_value(REGISTRATION_CONFIG_VERSION_KEY, 'registrationConfigVersion')
  end

  def ensure_registration_config_version!
    return registration_config_version if registration_config_version.present?

    with_lock do
      reload
      next if registration_config_version.present?

      update!(metadata: (metadata || {}).merge(REGISTRATION_CONFIG_VERSION_KEY => SecureRandom.uuid))
    end

    registration_config_version
  end

  def registration_context_payload
    {
      id: id,
      account_id: account_id,
      inbox_id: inbox_id,
      user_id: user_id,
      profile_kind: profile_kind,
      internal_extension: internal_extension,
      sip_username: sip_username,
      sip_host: sip_host,
      agent_aor: agent_aor,
      credentials_ref: credentials_ref,
      password_secret_ref: password_secret_ref,
      availability_mode: availability_mode,
      enabled: enabled,
      status: status,
      registration_config_version: registration_config_version
    }.stringify_keys
  end

  def registration_context_signature
    Digest::SHA256.hexdigest(JSON.generate(registration_context_payload))
  end

  def registration_context_matches?(context)
    registration_context_mismatched_keys(context).empty?
  end

  def registration_context_mismatched_keys(context)
    source = context.to_h.with_indifferent_access
    expected = registration_context_payload.with_indifferent_access

    REGISTRATION_CONTEXT_KEYS.reject do |key|
      source_value = first_present(source[key], source[key.camelize(:lower)])
      expected_value = expected[key]
      next source_value.blank? if expected_value.blank?

      comparable_registration_value(key, source_value) == comparable_registration_value(key, expected_value)
    end
  end

  def browser_registration_context_matches?(context)
    registered_context = metadata_value('registration_context', 'registrationContext').to_h.with_indifferent_access
    return true if registered_context.blank?

    source = context.to_h.with_indifferent_access
    comparable_keys = REGISTRATION_INSTANCE_CONTEXT_KEYS.select { |key| registered_context[key].present? }
    return true if comparable_keys.blank?

    comparable_keys.all? do |key|
      source_value = first_present(source[key], source[key.camelize(:lower)])
      source_value.to_s == registered_context[key].to_s
    end
  end

  def browser_presence_sequence(registration_instance_id)
    return 0 if registration_instance_id.blank?
    return 0 unless metadata_value('last_registration_instance_id').to_s == registration_instance_id.to_s

    metadata_value('last_presence_sequence').to_i
  end

  def browser_registration_context_complete?(context)
    source = context.to_h.with_indifferent_access

    REQUIRED_BROWSER_REGISTRATION_CONTEXT_KEYS.all? do |key|
      first_present(source[key], source[key.camelize(:lower)]).present?
    end
  end

  # `takeover` is the user's explicit "move the line here" from another
  # computer: it takes the line from that user's other browser at once instead
  # of waiting for the lease to expire. Automatic retries never set it.
  def acquire_browser_registration_lease!(client_instance_id:, user_id:, browser_instance_id: nil, occurred_at: Time.current, takeover: false)
    return { acquired: false, registration_instance_id: nil } if client_instance_id.blank?

    request = BrowserLeaseRequest.new(
      client_instance_id: client_instance_id, browser_instance_id: browser_instance_id, user_id: user_id,
      occurred_at: occurred_at, takeover: takeover == true
    )
    result = nil
    with_browser_registration_lock(browser_instance_id) do
      with_operator_call_lock do
        with_lock do
          reload
          result = browser_registration_lease_refusal(request) || grant_browser_registration_lease!(request)
        end
      end

      release_other_users_in_browser!(browser_instance_id, user_id, occurred_at) if result[:acquired]
    end

    result
  end

  # A closing tab, or a tab signed out by a sign-in elsewhere, gives its line up
  # at once instead of keeping it until the lease expires. Only the current
  # lease is released: a late request of an older tab changes nothing.
  def release_browser_registration_lease!(registration_instance_id:, occurred_at: Time.current)
    released = false
    with_lock do
      reload
      next unless browser_registration_lease_valid?(registration_instance_id, occurred_at: occurred_at)

      registration_metadata = (metadata || {}).deep_dup
      release_browser_registration!(registration_metadata, occurred_at)
      registration_metadata.delete(BROWSER_REGISTRATION_LEASE_KEY)
      update!(metadata: registration_metadata)
      released = true
    end
    released
  end

  # One browser profile shares its cookies, so it serves one signed-in user at a
  # time: the phone another user registered from this browser goes offline now
  # instead of waiting for its lease to expire.
  def release_browser_registration_for_other_user!(browser_instance_id:, by_user_id:, occurred_at: Time.current)
    with_lock do
      reload
      lease = browser_registration_lease
      next unless lease['browser_instance_id'].to_s == browser_instance_id.to_s
      next if lease['user_id'].to_s == by_user_id.to_s
      next unless browser_registration_lease_active?(lease, occurred_at)
      # A call in progress is never cut: its tab gives the phone up when the call ends.
      next if browser_call_in_progress?

      registration_metadata = (metadata || {}).deep_dup
      release_browser_registration!(registration_metadata, occurred_at)
      registration_metadata.delete(BROWSER_REGISTRATION_LEASE_KEY)
      registration_metadata['last_browser_release'] = {
        'reason' => 'browser_taken_over_by_other_user', 'by_user_id' => by_user_id, 'at' => occurred_at.iso8601,
        'client_instance_id' => lease['client_instance_id'], 'browser_instance_id' => lease['browser_instance_id']
      }
      update!(metadata: registration_metadata)
    end
  end

  def browser_registration_lease_valid?(registration_instance_id, occurred_at: Time.current)
    lease = browser_registration_lease
    browser_registration_lease_active?(lease, occurred_at) &&
      registration_instance_id.present? &&
      ActiveSupport::SecurityUtils.secure_compare(
        lease['registration_instance_id'].to_s,
        registration_instance_id.to_s
      )
  end

  def update_browser_registration!(registered:, occurred_at: Time.current, registration_context: nil, registration_failure: nil)
    outcome = nil

    with_operator_call_lock do
      with_lock do
        reload
        outcome = browser_registration_update_rejection(registered, registration_context)
        next if outcome

        persist_browser_registration!(
          registered: registered,
          occurred_at: occurred_at,
          registration_context: registration_context,
          registration_failure: registration_failure
        )
        outcome = :updated
      end
    end

    outcome
  end

  def persist_browser_registration!(registered:, occurred_at:, registration_context:, registration_failure: nil)
    registration_metadata = metadata_with_registration_failure(registered, registration_failure, occurred_at)
    registration_metadata['registration_state'] = registered ? 'registered' : 'offline'
    registration_metadata['presence'] = registered ? 'online' : 'offline'
    registration_metadata['registered'] = registered
    registration_metadata['available'] = registered
    registration_metadata['last_presence_source'] = 'browser_webphone'
    registration_metadata['last_presence_event_at'] = occurred_at.iso8601
    registration_metadata['last_unregistered_event_at'] = occurred_at.iso8601 unless registered
    persist_browser_presence_fence!(registration_metadata, registration_context)
    if registered
      registration_metadata[REGISTRATION_CONTEXT_SIGNATURE_KEY] = registration_context_signature
      registration_metadata['registration_context'] = registration_context_payload.merge(registration_context.to_h).compact
      renew_browser_registration_lease!(registration_metadata, registration_context, occurred_at)
    else
      registration_metadata.delete(REGISTRATION_CONTEXT_SIGNATURE_KEY)
      registration_metadata.delete('registration_context')
      registration_metadata.delete(BROWSER_REGISTRATION_LEASE_KEY) if browser_registration_lease_matches?(registration_context)
    end

    update!(metadata: registration_metadata, last_synced_at: occurred_at)
  end
  private :persist_browser_registration!

  # A successful registration clears the last failure; a plain offline report keeps it.
  def metadata_with_registration_failure(registered, registration_failure, occurred_at)
    (metadata || {}).deep_dup.tap do |registration_metadata|
      if registered
        registration_metadata.delete(LAST_REGISTRATION_FAILURE_KEY)
      elsif registration_failure.present?
        registration_metadata[LAST_REGISTRATION_FAILURE_KEY] = registration_failure.to_h.stringify_keys.merge('at' => occurred_at.iso8601)
      end
    end
  end
  private :metadata_with_registration_failure

  def registered_for_routing?
    return false unless enabled?
    return false unless Telephony::ProviderPolicy.enabled_for_profile?(self)
    return false if status.in?(%w[disabled deleting failed])
    return browser_registered? if availability_mode == 'browser_webphone'

    true
  end

  def browser_registered?
    return false unless availability_mode == 'browser_webphone'

    reported_online? && registration_fresh? && registration_stable? && registration_context_current? &&
      browser_registration_instance_context_present?
  end

  private

  def reported_online?
    return truthy_metadata?('registered', 'online', 'available') if registration_state.blank?

    %w[registered online available reachable active].include?(registration_state.to_s.strip.downcase)
  end

  # Only heartbeats keep a browser phone online and nothing flips the stored
  # flags when they stop, so what is shown follows the freshness the routing
  # uses. The stored fields stay as they are.
  def stale_browser_registration?
    availability_mode == 'browser_webphone' && reported_online? && !registration_fresh?
  end

  def exposed_registration_state
    return 'offline' if stale_browser_registration?

    metadata_value('registration_state', 'registrationState', 'registration', 'presence', 'status', 'state')
  end

  def exposed_metadata
    return metadata unless stale_browser_registration?

    metadata.to_h.merge(OFFLINE_REGISTRATION_METADATA)
  end

  def browser_call_in_progress?
    return false if user.blank?

    Telephony::OperatorBusyService.new(account: account, user: user).busy?
  end

  def with_browser_registration_lock(browser_instance_id)
    self.class.transaction do
      if browser_instance_id.present?
        # Serialize different users' profile rows until the displaced phone is released.
        lock_key = Digest::SHA256.digest("telephony:browser:#{browser_instance_id}").unpack1('q>')
        self.class.connection.select_value(self.class.sanitize_sql_array(['SELECT pg_advisory_xact_lock(?)', lock_key]))
      end
      yield
    end
  end

  def release_other_users_in_browser!(browser_instance_id, user_id, occurred_at)
    return if browser_instance_id.blank?

    self.class.where.not(id: id)
        .where("metadata -> 'browser_registration_lease' ->> 'browser_instance_id' = ?", browser_instance_id.to_s)
        .find_each do |other_profile|
      other_profile.release_browser_registration_for_other_user!(
        browser_instance_id: browser_instance_id, by_user_id: user_id, occurred_at: occurred_at
      )
    end
  end

  def released_browser_tab_still_displaced?(client_instance_id, browser_instance_id, user_id, occurred_at)
    return false if browser_instance_id.blank?

    release = metadata.to_h['last_browser_release'].to_h
    return false unless release['client_instance_id'].to_s == client_instance_id.to_s &&
                        release['browser_instance_id'].to_s == browser_instance_id.to_s

    self.class.where.not(user_id: user_id)
        .where("metadata -> 'browser_registration_lease' ->> 'browser_instance_id' = ?", browser_instance_id.to_s)
        .select(:id, :metadata)
        .find_each.any? do |profile|
      lease = profile.metadata.to_h[BROWSER_REGISTRATION_LEASE_KEY].to_h
      profile.browser_registration_lease_valid?(lease['registration_instance_id'], occurred_at: occurred_at)
    end
  end

  def normalize_values
    self.profile_kind = profile_kind.to_s.strip.downcase.presence || PROFILE_KIND_HUMAN_OPERATOR
    self.internal_extension = internal_extension.to_s.strip.presence
    self.sip_username = sip_username.to_s.strip.presence
    self.sip_password = sip_password.to_s.presence
    self.sip_host = sip_host.to_s.strip.downcase.presence
    self.agent_aor = agent_aor.to_s.strip.presence
    self.availability_mode = availability_mode.to_s.strip.downcase.presence || 'external_extension'
    self.status = status.to_s.strip.downcase.presence || 'draft'
    self.managed_by = managed_by.to_s.strip.presence || MANAGED_BY_ONELINK
    self.ownership_status = ownership_status.to_s.strip.downcase.presence || 'local'
    self.metadata = (metadata || {}).deep_stringify_keys
  end

  def refresh_registration_config_version
    registration_metadata = (metadata || {}).deep_dup
    registration_metadata[REGISTRATION_CONFIG_VERSION_KEY] = SecureRandom.uuid
    registration_metadata['registration_state'] = 'offline'
    registration_metadata['presence'] = 'offline'
    registration_metadata['registered'] = false
    registration_metadata['available'] = false
    registration_metadata['last_presence_source'] = 'profile_config'
    registration_metadata['last_unregistered_event_at'] = Time.current.iso8601 if persisted?
    registration_metadata.delete(REGISTRATION_CONTEXT_SIGNATURE_KEY)
    registration_metadata.delete('registration_context')
    registration_metadata.delete(BROWSER_REGISTRATION_LEASE_KEY)
    registration_metadata.delete('last_registration_instance_id')
    registration_metadata.delete('last_presence_sequence')
    registration_metadata.delete(LAST_REGISTRATION_FAILURE_KEY)
    self.metadata = registration_metadata
  end

  def registration_config_changed?
    new_record? || REGISTRATION_CONFIG_ATTRIBUTES.any? { |attr_name| public_send("will_save_change_to_#{attr_name}?") }
  end

  def validate_profile_kind_requirements
    errors.add(:user, 'is required for human operator SIP profiles') if human_operator? && user_id.blank?

    return unless voice_agent?

    errors.add(:user, 'must be blank for voice agent SIP profiles') if user_id.present?
    errors.add(:sip_username, 'is required for voice agent SIP profiles') if sip_username.blank?
    return if sip_password.present? || password_secret_ref.present? || credentials_ref.present?

    errors.add(:sip_password, 'is required for voice agent SIP profiles')
  end

  def ensure_associations_belong_to_account
    errors.add(:inbox, 'must belong to account') if inbox.present? && inbox.account_id != account_id
    errors.add(:user, 'must belong to account') if user.present? && !account.account_users.exists?(user_id: user_id)
    return if provider_connection.blank? || provider_connection.account_id == account_id

    errors.add(:provider_connection, 'must belong to account')
  end

  def registration_state
    metadata_value('registration_state', 'registrationState', 'registration', 'presence', 'status', 'state')
  end

  def registration_context_current?
    signature = metadata_value(REGISTRATION_CONTEXT_SIGNATURE_KEY, 'registrationContextSignature')
    return registration_config_version.blank? if signature.blank?

    signature == registration_context_signature
  end

  def browser_registration_conflict?(context)
    registered_context = metadata_value('registration_context', 'registrationContext').to_h
    return browser_call_in_progress? if registered_context.blank?
    return false if browser_registration_context_matches?(context)
    return true if browser_call_in_progress?
    return false unless browser_registered?

    # A lost Janus session can be replaced by the lease holder, but never during a call.
    sequence = context_value(context, 'presence_sequence').to_i
    !(browser_registration_lease_matches?(context) &&
      sequence > browser_presence_sequence(context_value(context, 'registration_instance_id')))
  end

  def browser_registration_lease
    metadata_value(BROWSER_REGISTRATION_LEASE_KEY).to_h.deep_stringify_keys
  end

  def browser_registration_lease_active?(lease = browser_registration_lease, reference_time = Time.current)
    expires_at = Time.zone.parse(lease['expires_at'].to_s) if lease['expires_at'].present?
    expires_at.present? && expires_at >= reference_time
  rescue ArgumentError, TypeError
    false
  end

  # The browser elects a single owner tab with a Web Lock, so a different tab of
  # the same browser asking for the lease means the previous owner already
  # closed, reloaded or handed the phone over. Waiting for the lease to expire
  # would only leave the operator unreachable.
  def same_browser_lease_takeover?(lease, request)
    return false if request.browser_instance_id.blank? || lease.blank?
    return false if lease['client_instance_id'].to_s == request.client_instance_id.to_s
    # A displaced tab must not silently take the line back on bootstrap/reconnect.
    return false if metadata_value(LAST_BROWSER_TAKEOVER_KEY).to_h['client_instance_id'].to_s == request.client_instance_id.to_s

    lease['browser_instance_id'].to_s == request.browser_instance_id.to_s && lease['user_id'].to_s == request.user_id.to_s
  end

  def with_operator_call_lock(&)
    return yield if user.blank?

    account.account_users.find_by!(user_id: user_id).with_lock(&)
  end

  def browser_registration_lease_refusal(request)
    lease = browser_registration_lease
    return blank_browser_registration_lease_refusal(request) if lease.blank?
    return if lease['client_instance_id'].to_s == request.client_instance_id.to_s

    if browser_call_in_progress?
      return { acquired: false, registration_instance_id: lease['registration_instance_id'],
               expires_at: lease['expires_at'], takeover_refused: LEASE_TAKEOVER_REFUSED_CALL_IN_PROGRESS }
    end
    return unless browser_registration_lease_held_elsewhere?(lease, request)

    takeover = explicit_browser_lease_takeover?(lease, request) || same_browser_lease_takeover?(lease, request)
    return if takeover

    { acquired: false, registration_instance_id: lease['registration_instance_id'], expires_at: lease['expires_at'] }
  end

  def blank_browser_registration_lease_refusal(request)
    return { acquired: false, registration_instance_id: nil, takeover_refused: LEASE_TAKEOVER_REFUSED_CALL_IN_PROGRESS } if browser_call_in_progress?

    displaced = released_browser_tab_still_displaced?(
      request.client_instance_id, request.browser_instance_id, request.user_id, request.occurred_at
    )
    return { acquired: false, registration_instance_id: nil } if displaced
    return unless browser_registered?

    { acquired: false, registration_instance_id: metadata.to_h.dig('registration_context', 'registration_instance_id') }
  end

  # All competing tabs pass through the active-call guard before a transfer.
  def browser_registration_lease_held_elsewhere?(lease, request)
    browser_registration_lease_active?(lease, request.occurred_at) &&
      lease['client_instance_id'].to_s != request.client_instance_id.to_s
  end

  def explicit_browser_lease_takeover?(lease, request)
    request.takeover && lease['user_id'].present? && lease['user_id'].to_s == request.user_id.to_s
  end

  # The active lease of another tab ends when the same user explicitly moves the
  # line here, whether that tab is in this browser or in another one.
  def explicit_browser_lease_displacement?(lease, request)
    browser_registration_lease_active?(lease, request.occurred_at) &&
      lease['client_instance_id'].to_s != request.client_instance_id.to_s &&
      explicit_browser_lease_takeover?(lease, request)
  end

  def grant_browser_registration_lease!(request)
    previous = browser_registration_lease
    takeover = explicit_browser_lease_displacement?(previous, request)
    lease = next_browser_registration_lease(previous, request)
    store_browser_registration_lease!(
      lease,
      release_previous: takeover || same_browser_lease_takeover?(previous, request),
      occurred_at: request.occurred_at,
      takeover_record: (browser_lease_takeover_record(previous, request) if takeover)
    )
    { acquired: true, registration_instance_id: lease['registration_instance_id'], expires_at: lease['expires_at'],
      taken_over_registration_instance_id: (previous['registration_instance_id'] if takeover) }.compact
  end

  def browser_lease_takeover_record(previous, request)
    {
      'at' => request.occurred_at.iso8601,
      'client_instance_id' => previous['client_instance_id'],
      'browser_instance_id' => previous['browser_instance_id'],
      'by_client_instance_id' => request.client_instance_id,
      'by_browser_instance_id' => request.browser_instance_id
    }.compact
  end

  # The same tab keeps its registration instance; any other tab gets a new one.
  def next_browser_registration_lease(lease, request)
    registration_instance_id = if lease['client_instance_id'].to_s == request.client_instance_id.to_s
                                 lease['registration_instance_id'].presence || SecureRandom.uuid
                               else
                                 SecureRandom.uuid
                               end
    {
      'client_instance_id' => request.client_instance_id,
      'browser_instance_id' => request.browser_instance_id.presence,
      'registration_instance_id' => registration_instance_id,
      'user_id' => request.user_id,
      'acquired_at' => request.occurred_at.iso8601,
      'expires_at' => (request.occurred_at + registration_ttl.seconds).iso8601
    }.compact
  end

  def store_browser_registration_lease!(lease, release_previous:, occurred_at:, takeover_record: nil)
    registration_metadata = (metadata || {}).deep_dup
    release_browser_registration!(registration_metadata, occurred_at) if release_previous
    registration_metadata[LAST_BROWSER_TAKEOVER_KEY] = takeover_record if takeover_record
    registration_metadata[BROWSER_REGISTRATION_LEASE_KEY] = lease
    update!(metadata: registration_metadata)
  end

  def release_browser_registration!(registration_metadata, occurred_at)
    registration_metadata['registration_state'] = 'offline'
    registration_metadata['presence'] = 'offline'
    registration_metadata['registered'] = false
    registration_metadata['available'] = false
    registration_metadata['last_unregistered_event_at'] = occurred_at.iso8601
    registration_metadata.delete(REGISTRATION_CONTEXT_SIGNATURE_KEY)
    registration_metadata.delete('registration_context')
    registration_metadata.delete('last_registration_instance_id')
    registration_metadata.delete('last_presence_sequence')
  end

  def browser_registration_lease_matches?(context)
    lease_instance_id = browser_registration_lease['registration_instance_id']
    return true if lease_instance_id.blank?

    lease_instance_id.to_s == context_value(context, 'registration_instance_id').to_s
  end

  def renew_browser_registration_lease!(registration_metadata, context, occurred_at)
    return unless browser_registration_lease_matches?(context)
    return unless browser_registration_lease_active?

    lease = registration_metadata[BROWSER_REGISTRATION_LEASE_KEY].to_h
    return if lease.blank?

    lease['expires_at'] = (occurred_at + registration_ttl.seconds).iso8601
    registration_metadata[BROWSER_REGISTRATION_LEASE_KEY] = lease
  end

  def browser_presence_event_stale?(context)
    source = context.to_h.with_indifferent_access
    incoming_instance_id = context_value(source, 'registration_instance_id')
    incoming_sequence = context_value(source, 'presence_sequence')
    current_instance_id = metadata_value('last_registration_instance_id')
    current_sequence = metadata_value('last_presence_sequence')
    return false if incoming_instance_id.blank? || incoming_sequence.blank?
    return false if current_instance_id.blank? || current_sequence.blank?
    return false unless incoming_instance_id.to_s == current_instance_id.to_s

    incoming_sequence.to_i <= current_sequence.to_i
  end

  def browser_registration_update_rejection(registered, context)
    return :stale if browser_presence_event_stale?(context)
    return :conflict if registered && !browser_registration_lease_matches?(context)
    return :conflict if registered && !browser_registration_lease_active?
    return :stale if !registered && !browser_registration_lease_matches?(context)
    return :conflict if registered && browser_registration_conflict?(context)
    return :stale unless registered || browser_registration_context_matches?(context)
  end

  def persist_browser_presence_fence!(registration_metadata, context)
    registration_instance_id = context_value(context, 'registration_instance_id')
    presence_sequence = context_value(context, 'presence_sequence')
    registration_metadata['last_registration_instance_id'] = registration_instance_id if registration_instance_id.present?
    registration_metadata['last_presence_sequence'] = presence_sequence.to_i if presence_sequence.present?
  end

  def context_value(context, key)
    source = context.to_h.with_indifferent_access
    first_present(source[key], source[key.camelize(:lower)])
  end

  def browser_registration_instance_context_present?
    registered_context = metadata_value('registration_context', 'registrationContext').to_h.with_indifferent_access
    return registration_config_version.blank? if registered_context.blank?

    browser_registration_context_complete?(registered_context)
  end

  def registration_fresh?
    timestamp = registration_timestamp
    return false if timestamp.blank?

    timestamp >= registration_ttl.seconds.ago
  end

  def registration_stable?
    last_unregistered_at = parsed_metadata_time('last_unregistered_event_at', 'lastUnregisteredEventAt')
    return true if last_unregistered_at.blank?

    last_registered_at = registration_timestamp
    return true if last_registered_at.present? && last_unregistered_at <= last_registered_at

    last_unregistered_at < registration_stability_window.seconds.ago
  end

  def registration_timestamp
    parsed_metadata_time('last_presence_event_at', 'lastPresenceEventAt') || last_synced_at
  end

  def parsed_metadata_time(*keys)
    raw_timestamp = metadata_value(*keys)
    return if raw_timestamp.blank?
    return raw_timestamp.to_time if raw_timestamp.respond_to?(:to_time)

    Time.zone.parse(raw_timestamp.to_s)
  rescue ArgumentError, TypeError
    nil
  end

  def registration_ttl
    ENV.fetch('TELEPHONY_WEBPHONE_REGISTRATION_TTL_SECONDS', DEFAULT_REGISTRATION_TTL.to_i).to_i
  end

  def registration_stability_window
    ENV.fetch('TELEPHONY_WEBPHONE_REGISTRATION_STABILITY_SECONDS', DEFAULT_REGISTRATION_STABILITY_WINDOW.to_i).to_i
  end

  def metadata_value(*keys)
    source = metadata || {}
    keys.lazy.map { |key| source[key.to_s] || source[key.to_sym] }.find(&:present?)
  end

  def truthy_metadata?(*keys)
    keys.any? { |key| ActiveModel::Type::Boolean.new.cast(metadata_value(key)) }
  end

  def first_present(*values)
    values.find(&:present?)
  end

  def comparable_registration_value(key, value)
    return value.to_s.strip.downcase if CASE_INSENSITIVE_REGISTRATION_CONTEXT_KEYS.include?(key)

    value.to_s
  end

  def sip_password_configured?
    sip_password.present? || password_secret_ref.present?
  end

  public :sip_password_configured?
end

# == Schema Information
#
# Table name: installation_configs
#
#  id               :bigint           not null, primary key
#  locked           :boolean          default(TRUE), not null
#  name             :string           not null
#  serialized_value :jsonb            not null
#  created_at       :datetime         not null
#  updated_at       :datetime         not null
#
# Indexes
#
#  index_installation_configs_on_name                 (name) UNIQUE
#  index_installation_configs_on_name_and_created_at  (name,created_at) UNIQUE
#
class InstallationConfig < ApplicationRecord
  # Legacy rows store YAML blobs inside a jsonb string value. A custom type keeps
  # those readable while letting new writes use native jsonb objects.
  SerializedValueType = Class.new(ActiveRecord::Type::Json) do
    def cast(value)
      normalize(value)
    end

    def deserialize(value)
      normalize(super)
    rescue JSON::ParserError, TypeError
      normalize(value)
    end

    def serialize(value)
      super(normalize(value).to_h)
    end

    private

    def normalize(value)
      case value
      when ActiveSupport::HashWithIndifferentAccess
        value
      when Hash
        value.with_indifferent_access
      when String
        load_legacy_yaml(value)
      else
        {}.with_indifferent_access
      end
    end

    def load_legacy_yaml(value)
      parsed = YAML.safe_load(
        value,
        permitted_classes: Rails.application.config.active_record.yaml_column_permitted_classes,
        aliases: true
      )

      case parsed
      when ActiveSupport::HashWithIndifferentAccess
        parsed
      when Hash
        parsed.with_indifferent_access
      else
        {}.with_indifferent_access
      end
    rescue Psych::Exception, TypeError
      {}.with_indifferent_access
    end
  end

  attribute :serialized_value, SerializedValueType.new, default: -> { {}.with_indifferent_access }

  before_validation :set_lock
  before_save :encrypt_secret_serialized_value
  validates :name, presence: true
  validate :saml_sso_users_check, if: -> { name == 'ENABLE_SAML_SSO_LOGIN' }

  # TODO: Get rid of default scope
  # https://stackoverflow.com/a/1834250/939299
  default_scope { order(created_at: :desc) }
  scope :editable, -> { where(locked: false) }

  after_commit :clear_cache

  SECRET_ENCRYPTED_PREFIX = 'enc:v1:'.freeze
  SECRET_NAME_SUFFIX = /(?:_API_KEY|_SECRET|_SECRET_KEY|_PASSWORD|_SA_JSON|_CREDENTIALS|_PRIVATE_KEY)\z/
  EXPLICIT_SECRET_NAMES = %w[
    FB_VERIFY_TOKEN IG_VERIFY_TOKEN WHATSAPP_WEBHOOK_VERIFY_TOKEN
    WHATSAPP_WEBHOOK_PUBLIC_VERIFY_TOKEN CHATWOOT_INBOX_TOKEN CHATWOOT_INBOX_HMAC_KEY
    CLOUD_ANALYTICS_TOKEN CHATWOOT_SUPPORT_WEBSITE_TOKEN CHATWOOT_SUPPORT_IDENTIFIER_HASH
    INSTAGRAM_VERIFY_TOKEN CAPTAIN_ONELINK_DECIDER_SA_JSON LANGFUSE_PUBLIC_KEY
  ].freeze

  def self.secret_name?(config_name)
    key = config_name.to_s
    EXPLICIT_SECRET_NAMES.include?(key) || SECRET_NAME_SUFFIX.match?(key)
  end

  def self.secret_encryptor
    primary_key = ActiveRecord::Encryption.config.primary_key
    return nil if primary_key.blank?

    derived_key = ActiveSupport::KeyGenerator.new(primary_key.to_s).generate_key('installation_config_secret_v1', 32)
    ActiveSupport::MessageEncryptor.new(derived_key, cipher: 'aes-256-gcm')
  end

  def self.encrypt_secret_value(plaintext)
    encryptor = secret_encryptor
    return plaintext if encryptor.nil? || !plaintext.is_a?(String) || plaintext.empty? || plaintext.start_with?(SECRET_ENCRYPTED_PREFIX)

    "#{SECRET_ENCRYPTED_PREFIX}#{encryptor.encrypt_and_sign(plaintext)}"
  end

  def self.decrypt_secret_value(stored)
    return stored unless stored.is_a?(String) && stored.start_with?(SECRET_ENCRYPTED_PREFIX)

    encryptor = secret_encryptor
    return stored if encryptor.nil?

    encryptor.decrypt_and_verify(stored.delete_prefix(SECRET_ENCRYPTED_PREFIX))
  rescue ActiveSupport::MessageEncryptor::InvalidMessage, ActiveSupport::MessageVerifier::InvalidSignature
    stored
  end

  def secret?
    self.class.secret_name?(name)
  end

  def encrypted_secret_stored?
    raw = serialized_value[:value]
    raw.is_a?(String) && raw.start_with?(SECRET_ENCRYPTED_PREFIX)
  end

  def self.encrypt_secret_writes_enabled?
    ENV.fetch('ENCRYPT_INSTALLATION_CONFIG_SECRETS', nil).to_s.strip.casecmp('true').zero?
  end

  def encrypt_secret_in_place!
    return false unless secret_write_encryption_active?

    with_lock do
      reload
      raw = serialized_value[:value]
      return false unless raw.is_a?(String) && raw.present? && !raw.start_with?(SECRET_ENCRYPTED_PREFIX)

      update_column(:serialized_value, { value: self.class.encrypt_secret_value(raw) }) # rubocop:disable Rails/SkipsModelValidations
      true
    end
  end

  def value
    self.class.decrypt_secret_value(serialized_value[:value])
  end

  # The settings page of the super admin that edits this parameter (the `config` param of its address), nil when none does
  def settings_page
    SuperAdmin::InstallationConfigs.page_for(name)
  end

  def value=(value_to_assigned)
    stored = if secret_write_encryption_active? && value_to_assigned.is_a?(String) && value_to_assigned.present?
               self.class.encrypt_secret_value(value_to_assigned)
             else
               value_to_assigned
             end
    self.serialized_value = {
      value: stored
    }.with_indifferent_access
  end

  private

  def secret_write_encryption_active?
    secret? && Chatwoot.encryption_configured? && self.class.encrypt_secret_writes_enabled?
  end

  def encrypt_secret_serialized_value
    return unless secret_write_encryption_active?

    raw = serialized_value[:value]
    return unless raw.is_a?(String) && raw.present? && !raw.start_with?(SECRET_ENCRYPTED_PREFIX)

    self.serialized_value = { value: self.class.encrypt_secret_value(raw) }.with_indifferent_access
  end

  def set_lock
    self.locked = true if locked.nil?
  end

  def clear_cache
    GlobalConfig.clear_cache
  end

  def saml_sso_users_check
    return unless value == false || value == 'false'
    return unless User.exists?(provider: 'saml')

    errors.add(:base, 'Cannot disable SAML SSO login while users are using SAML authentication')
  end
end

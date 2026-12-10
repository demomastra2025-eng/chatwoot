# frozen_string_literal: true

module SecurityEncryptionBackfill
  MODEL_TARGETS = [
    ['Channel::Telegram', %i[bot_token]],
    ['Telephony::SipProfile', %i[sip_password]],
    ['Integrations::Hook', %i[access_token]],
    ['Channel::TelegramPersonal', %i[api_hash string_session]],
    ['Webhook', %i[secret]],
    ['Channel::Instagram', %i[access_token]],
    ['Channel::FacebookPage', %i[page_access_token user_access_token]],
    ['Channel::TwilioSms', %i[auth_token]],
    ['Channel::VkCommunity', %i[access_token secret confirmation_token]],
    ['Channel::Weixin', %i[ilink_token context_token context_tokens webhook_secret]],
    ['Channel::TwitterProfile', %i[twitter_access_token twitter_access_token_secret]],
    ['Channel::Tiktok', %i[access_token refresh_token]],
    ['Channel::Line', %i[line_channel_secret line_channel_token]],
    ['Channel::Email', %i[imap_password smtp_password]],
    ['Billing::AccountProfile', %i[bcc_card_token]],
    ['User', %i[otp_secret otp_backup_codes]],
    ['Captain::McpServer', %i[oauth_token_data oauth_client_info_data oauth_pkce_data oauth_resource_metadata_data]]
  ].freeze

  module_function

  def encrypted_ar_payload?(raw)
    return false unless raw.is_a?(String) && raw.start_with?('{')

    parsed = JSON.parse(raw)
    parsed.is_a?(Hash) && parsed.key?('p') && parsed.key?('h')
  rescue JSON::ParserError
    false
  end

  def status_report
    rows = MODEL_TARGETS.flat_map { |class_name, attrs| model_status_rows(class_name, attrs) }
    rows << installation_config_status_row
  end

  def model_status_rows(class_name, attrs)
    klass = class_name.safe_constantize
    return [] unless klass&.table_exists?

    attrs.filter_map { |attr| attr_status_row(klass, class_name, attr) }
  end

  def attr_status_row(klass, class_name, attr)
    return nil unless klass.column_names.include?(attr.to_s)

    counts = { encrypted: 0, plaintext: 0 }
    quoted_col = "#{klass.quoted_table_name}.#{klass.connection.quote_column_name(attr)}"
    klass.unscoped.where("#{quoted_col} IS NOT NULL AND #{quoted_col}::text <> ''").find_each do |record|
      raw = record.read_attribute_before_type_cast(attr)
      next if raw.blank?

      counts[encrypted_ar_payload?(raw) ? :encrypted : :plaintext] += 1
    end
    return nil unless (counts[:encrypted] + counts[:plaintext]).positive?

    counts.merge(target: "#{class_name}.#{attr}")
  end

  def installation_config_status_row
    counts = { encrypted: 0, plaintext: 0 }
    InstallationConfig.unscoped.find_each do |cfg|
      next unless cfg.secret? && cfg.serialized_value[:value].is_a?(String) && cfg.serialized_value[:value].present?

      counts[cfg.encrypted_secret_stored? ? :encrypted : :plaintext] += 1
    end
    counts.merge(target: 'InstallationConfig(secrets)')
  end

  def backfill!(apply: false)
    raise 'ActiveRecord encryption keys are not configured!' unless Chatwoot.encryption_configured?

    totals = { encrypted: 0, errors: 0 }
    MODEL_TARGETS.each { |class_name, attrs| backfill_model!(class_name, attrs, apply: apply, totals: totals) }
    backfill_installation_configs!(apply: apply, totals: totals)
    GlobalConfig.clear_cache if apply
    totals
  end

  def backfill_model!(class_name, attrs, apply:, totals:)
    klass = class_name.safe_constantize
    return unless klass&.table_exists?

    encrypted_attrs = attrs.select { |attr| klass.encrypted_attributes&.include?(attr) }
    return if encrypted_attrs.empty?

    klass.unscoped.find_each do |record|
      next unless record_needs_encryption?(record, encrypted_attrs)

      encrypt_record!(record, class_name, apply: apply, totals: totals)
    end
  end

  def record_needs_encryption?(record, encrypted_attrs)
    encrypted_attrs.any? do |attr|
      raw = record.read_attribute_before_type_cast(attr)
      raw.present? && !encrypted_ar_payload?(raw)
    end
  end

  def encrypt_record!(record, class_name, apply:, totals:)
    record.encrypt if apply
    totals[:encrypted] += 1
  rescue StandardError => e
    totals[:errors] += 1
    Rails.logger.error("[SecurityEncryptionBackfill] Failed #{class_name}##{record.id}: #{e.class}: #{e.message}")
  end

  def plaintext_secret_config?(cfg)
    raw = cfg.serialized_value[:value]
    cfg.secret? && raw.is_a?(String) && raw.present? && !cfg.encrypted_secret_stored?
  end

  def backfill_installation_configs!(apply:, totals:)
    return if apply && !InstallationConfig.encrypt_secret_writes_enabled?

    InstallationConfig.unscoped.find_each do |cfg|
      next unless plaintext_secret_config?(cfg)

      cfg.encrypt_secret_in_place! if apply
      totals[:encrypted] += 1
    end
  end
end

namespace :security do
  desc 'Show ActiveRecord encryption and secret InstallationConfig coverage'
  task encryption_status: :environment do
    rows = SecurityEncryptionBackfill.status_report
    rows.each do |row|
      puts format('%<target>-42s encrypted=%<encrypted>-4d plaintext=%<plaintext>d', row)
    end
    puts "TOTAL_PLAINTEXT=#{rows.sum { |r| r[:plaintext] }}"
  end

  desc 'Backfill ActiveRecord encryption for legacy plaintext rows and secret InstallationConfigs (pass APPLY=1 to write)'
  task backfill_encryption: :environment do
    apply = ENV['APPLY'] == '1'
    puts "[security:backfill_encryption] mode=#{apply ? 'APPLY' : 'DRY_RUN'}"
    result = SecurityEncryptionBackfill.backfill!(apply: apply)
    puts "[security:backfill_encryption] records_targeted=#{result[:encrypted]} errors=#{result[:errors]}"
    Rake::Task['security:encryption_status'].invoke
  end
end

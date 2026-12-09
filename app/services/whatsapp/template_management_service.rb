# rubocop:disable Metrics/ClassLength
class Whatsapp::TemplateManagementService
  DUPLICATE_TEMPLATE_ERROR_PATTERN = /already exists|duplicate|same name/i
  EDITABLE_STATUSES = %w[APPROVED REJECTED PAUSED].freeze
  EDIT_RATE_LIMIT_SUBCODES = [2_388_072, 2_388_109, 2_388_107].freeze
  EDIT_RATE_LIMIT_PATTERN = /24\s*hours?|30\s*days?|10\s*times|edit\s*limit|rate\s*limit/i
  META_EDIT_KEYS = %w[
    category add_security_recommendation code_expiration_minutes
    header_type header_text body_text footer_text sample_media_url sample_media_blob_id
    body_examples header_examples buttons carousel_cards
  ].freeze

  pattr_initialize [:whatsapp_channel!]

  def create_template(template_config)
    request_body = template_request_builder(template_config).call
    response = whatsapp_channel.provider_service.create_template(request_body)

    return handle_template_create_failure(response, request_body, template_config) unless response.success?

    create_success_result(response.parsed_response, request_body, template_config)
  rescue ArgumentError => e
    failure_result(sanitized_provider_data(e.message))
  rescue StandardError => e
    return handle_timeout_recovery(request_body, template_config, e) if request_body && recoverable_timeout_error?(e)

    Rails.logger.error(
      "[WHATSAPP TEMPLATE MANAGEMENT] create failed for channel=#{whatsapp_channel.id}: #{e.class}: #{sanitized_provider_data(e.message)}"
    )
    internal_failure_result(e)
  end

  def update_template(template_name, template_config)
    config = template_config.to_h.with_indifferent_access
    existing_template = find_local_template(template_name, language: config[:language], template_id: config[:id])
    return failure_result('WhatsApp template not found', status: :not_found) if existing_template.blank?

    return update_display_name_only(template_name, config) if display_name_only?(config)

    validation_error = validate_template_editable(existing_template, config)
    return validation_error if validation_error

    perform_meta_template_update(existing_template, config)
  rescue ArgumentError => e
    failure_result(sanitized_provider_data(e.message))
  rescue StandardError => e
    Rails.logger.error(
      "[WHATSAPP TEMPLATE MANAGEMENT] update failed for channel=#{whatsapp_channel.id}: #{e.class}: #{sanitized_provider_data(e.message)}"
    )
    internal_failure_result(e)
  end

  def delete_template(template_name)
    response = whatsapp_channel.provider_service.delete_template(template_name)

    return provider_failure_result(response, default_message: 'Template deletion failed') unless response.success?

    template_media_source_store.delete!(template_name)
    whatsapp_channel.remove_template_display_name!(template_name)
    remove_local_template(template_name)
    enqueue_sync

    { success: true }
  rescue StandardError => e
    Rails.logger.error(
      "[WHATSAPP TEMPLATE MANAGEMENT] delete failed for channel=#{whatsapp_channel.id}: #{e.class}: #{sanitized_provider_data(e.message)}"
    )
    internal_failure_result(e)
  end

  private

  def update_display_name_only(template_name, config)
    updated = whatsapp_channel.update_template_display_name!(template_name, display_name: config[:display_name])
    return failure_result('WhatsApp template not found', status: :not_found) unless updated

    { success: true, local_only: true }
  end

  def display_name_only?(config)
    return true if ActiveModel::Type::Boolean.new.cast(config[:display_name_only]) == true

    config.key?(:display_name) && META_EDIT_KEYS.none? { |key| config.key?(key) }
  end

  def find_local_template(template_name, language: nil, template_id: nil)
    candidates = Array(whatsapp_channel.message_templates).select do |template|
      template.is_a?(Hash) && template['name'] == template_name
    end
    return if candidates.empty?

    match_by_id(candidates, template_id) || match_by_language(candidates, language) || candidates.first
  end

  def match_by_id(candidates, template_id)
    return if template_id.blank?

    candidates.find { |template| template['id'].to_s == template_id.to_s }
  end

  def match_by_language(candidates, language)
    return if language.blank?

    candidates.find { |template| template['language'].to_s.casecmp?(language.to_s) }
  end

  def validate_template_editable(existing_template, config)
    status = existing_template['status'].to_s.upcase
    return failure_result("Templates with status #{status} cannot be edited in Meta") unless EDITABLE_STATUSES.include?(status)
    return failure_result('Template ID is missing. Sync templates from Meta and try again.') if existing_template['id'].to_s.strip.blank?

    existing_category = existing_template['category'].to_s.upcase
    requested_category = config[:category].to_s.strip.upcase
    if status == 'APPROVED' && requested_category.present? && requested_category != existing_category
      return failure_result('Category cannot be changed for an approved template')
    end

    nil
  end

  def perform_meta_template_update(existing_template, config)
    status = existing_template['status'].to_s.upcase
    merged_config = build_edit_template_config(existing_template, config, status)
    built_request = template_request_builder(merged_config).call

    meta_payload = { components: built_request[:components] }
    meta_payload[:category] = built_request[:category] if status != 'APPROVED'

    response = whatsapp_channel.provider_service.update_template(existing_template['id'].to_s, meta_payload)
    return provider_edit_failure_result(response) unless response.success?

    update_success_result(response.parsed_response, existing_template, built_request, config)
  end

  def build_edit_template_config(existing_template, config, status)
    existing_category = existing_template['category'].to_s.upcase
    merged = config.merge(
      name: existing_template['name'],
      language: existing_template['language'],
      category: status == 'APPROVED' ? existing_category : (config[:category].presence || existing_category)
    )
    attach_existing_header_handle(merged, existing_template)
  end

  def attach_existing_header_handle(merged, existing_template)
    header = Array(existing_template['components']).find { |component| component['type'] == 'HEADER' }
    return merged unless header.is_a?(Hash)

    requested_type = merged[:header_type].to_s.downcase
    existing_format = header['format'].to_s.downcase
    existing_handle = Array(header.dig('example', 'header_handle')).first
    merged[:existing_header_handle] = existing_handle if requested_type == existing_format && existing_handle.present?
    merged
  end

  def update_success_result(response_body, existing_template, built_request, config)
    parsed = response_body.is_a?(Hash) ? response_body : {}
    updated_template = existing_template.deep_dup.merge(
      'status' => parsed['status'].presence || 'PENDING',
      'category' => built_request[:category],
      'components' => built_request[:components].map(&:deep_stringify_keys)
    )
    retain_template_media_sources!(config, updated_template)
    upsert_local_template(updated_template)
    apply_optional_display_name!(updated_template, config)
    enqueue_sync

    { success: true, template: updated_template }
  end

  def apply_optional_display_name!(template, template_config)
    config = template_config.to_h.with_indifferent_access
    return unless config.key?(:display_name)

    whatsapp_channel.update_template_display_name!(template['name'], display_name: config[:display_name])
    normalized = config[:display_name].to_s.strip
    if normalized.present?
      template['display_name'] = normalized
    else
      template.delete('display_name')
    end
  end

  def provider_edit_failure_result(response)
    error_payload = parse_provider_error(response.body)
    subcode = error_payload.dig(:details, :subcode)&.to_i
    raw_message = error_payload[:user_message].to_s

    message = if EDIT_RATE_LIMIT_SUBCODES.include?(subcode) || raw_message.match?(EDIT_RATE_LIMIT_PATTERN)
                raw_message.presence || 'Meta allows editing an approved template at most once per 24 hours and up to 10 times per 30 days.'
              else
                raw_message.presence || 'Template update failed'
              end

    failure_result(
      sanitized_provider_data(message),
      details: sanitized_provider_data(error_payload[:details]),
      response_body: sanitized_provider_data(response.body)
    )
  end

  def template_request_builder(template_config)
    Whatsapp::TemplateRequestBuilderService.new(
      template_config: template_config,
      asset_upload_service: Whatsapp::TemplateAssetUploadService.new(whatsapp_channel: whatsapp_channel)
    )
  end

  def create_success_result(response_body, request_body, template_config)
    template = build_local_template(response_body, request_body)
    retain_template_media_sources!(template_config, template)
    upsert_local_template(template)
    apply_optional_display_name!(template, template_config)
    enqueue_sync

    { success: true, template: template }
  end

  def handle_template_create_failure(response, request_body, template_config)
    recovery_result = recover_remote_template(request_body, template_config, response: response)
    return recovery_result if recovery_result[:success]

    provider_failure_result(response, default_message: 'Template creation failed')
  end

  def handle_timeout_recovery(request_body, template_config, error)
    recovery_result = recover_remote_template(request_body, template_config, exception: error)
    return recovery_result if recovery_result[:success]

    enqueue_sync
    failure_result(
      'Template creation is taking longer than expected. Template sync has been queued. Please sync templates again in a minute.',
      details: { retryable: true, sync_queued: true, error_class: error.class.name }
    )
  end

  def recover_remote_template(request_body, template_config, response: nil, exception: nil)
    return failure_result(nil) unless recoverable_template_result?(response, exception)

    remote_template = find_remote_template(request_body[:name], request_body[:language])
    return failure_result(nil) if remote_template.blank?

    template = normalize_remote_template(remote_template, request_body)
    retain_template_media_sources!(template_config, template)
    upsert_local_template(template)
    apply_optional_display_name!(template, template_config)
    enqueue_sync

    { success: true, recovered: true, template: template }
  rescue StandardError => e
    Rails.logger.warn(
      "[WHATSAPP TEMPLATE MANAGEMENT] recovery failed for channel=#{whatsapp_channel.id}: #{e.class}: #{sanitized_provider_data(e.message)}"
    )
    failure_result(nil)
  end

  def recoverable_template_result?(response, exception)
    return true if exception && recoverable_timeout_error?(exception)
    return false if response.blank?

    error_payload = parse_provider_error(response.body)
    error_message = [error_payload[:user_message], error_payload[:details]].compact.join(' ')
    error_message.match?(DUPLICATE_TEMPLATE_ERROR_PATTERN)
  end

  def recoverable_timeout_error?(error)
    error.is_a?(Net::OpenTimeout) ||
      error.is_a?(Net::ReadTimeout) ||
      error.is_a?(Timeout::Error) ||
      rack_timeout_error?(error)
  end

  def rack_timeout_error?(error) = defined?(::Rack::Timeout::RequestTimeoutException) && error.instance_of?(::Rack::Timeout::RequestTimeoutException)

  def find_remote_template(template_name, language)
    Array(whatsapp_channel.provider_service.fetch_templates).find do |template|
      template['name'].to_s.casecmp?(template_name.to_s) &&
        template['language'].to_s.casecmp?(language.to_s)
    end
  end

  def normalize_remote_template(remote_template, request_body)
    remote_template = remote_template.deep_stringify_keys
    components = remote_template['components'].presence || request_body[:components]
    defaults = {
      'name' => request_body[:name],
      'status' => 'PENDING',
      'category' => request_body[:category],
      'language' => request_body[:language],
      'parameter_format' => 'POSITIONAL'
    }
    remote_attributes = remote_template.slice('id', 'name', 'status', 'category', 'language', 'parameter_format').compact

    defaults.merge(remote_attributes).merge('components' => Array(components).map(&:deep_stringify_keys))
  end

  def build_local_template(response_body, request_body)
    {
      'id' => response_body['id'],
      'name' => request_body[:name],
      'status' => response_body['status'] || 'PENDING',
      'category' => request_body[:category],
      'language' => request_body[:language],
      'parameter_format' => 'POSITIONAL',
      'components' => request_body[:components].map(&:deep_stringify_keys)
    }.compact
  end

  def upsert_local_template(template)
    templates = Array(whatsapp_channel.message_templates).dup
    template_index = templates.find_index do |existing_template|
      existing_template['name'] == template['name'] &&
        existing_template['language'].to_s.casecmp?(template['language'].to_s)
    end

    if template_index
      templates[template_index] = template
    else
      templates.unshift(template)
    end

    update_local_cache!(templates)
  end

  def remove_local_template(template_name)
    templates = Array(whatsapp_channel.message_templates).reject do |template|
      template['name'] == template_name
    end

    update_local_cache!(templates)
  end

  def update_local_cache!(templates) = whatsapp_channel.update_message_templates_cache!(templates)

  def retain_template_media_sources!(template_config, template)
    return if template_config.to_h.with_indifferent_access[:carousel_cards].blank?

    template_media_source_store.replace!(template_config, template: template)
  end

  def template_media_source_store = @template_media_source_store ||= Whatsapp::TemplateMediaSourceStore.new(whatsapp_channel: whatsapp_channel)

  def enqueue_sync = Channels::Whatsapp::TemplatesSyncJob.perform_later(whatsapp_channel)

  def provider_failure_result(response, default_message:)
    error_payload = parse_provider_error(response.body)
    failure_result(
      sanitized_provider_data(error_payload[:user_message].presence || default_message),
      details: sanitized_provider_data(error_payload[:details]),
      response_body: sanitized_provider_data(response.body)
    )
  end

  def parse_provider_error(response_body)
    return { user_message: nil, details: nil } if response_body.blank?

    response_json = JSON.parse(response_body)
    provider_error = response_json['error'] || {}

    {
      user_message: provider_error['error_user_msg'] || provider_error['message'],
      details: {
        code: provider_error['code'],
        subcode: provider_error['error_subcode'],
        type: provider_error['type'],
        title: provider_error['error_user_title']
      }.compact
    }
  rescue JSON::ParserError
    { user_message: nil, details: nil }
  end

  def failure_result(error, details: nil, response_body: nil, status: nil)
    { success: false, error: error, details: details, response_body: response_body, status: status }.compact
  end

  def internal_failure_result(_error) = failure_result('Template operation failed. Please try again.', details: nil, response_body: nil)

  def sanitized_provider_data(data)
    Meta::CredentialDataSanitizer.sanitize(
      data,
      secrets: Meta::CredentialDataSanitizer.channel_secrets(whatsapp_channel)
    )
  end
end
# rubocop:enable Metrics/ClassLength

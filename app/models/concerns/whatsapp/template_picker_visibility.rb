# Lets admins hide individual WhatsApp templates from the conversation reply
# picker and assign a human-friendly display_name alias without DB migrations.
# Visibility lives on each cached template hash as 'visible_in_conversation_picker'
# (absent means visible); display names live in provider_config['template_display_names']
# and are mirrored onto cached template hashes as 'display_name'. Both survive
# provider template syncs.
module Whatsapp::TemplatePickerVisibility
  extend ActiveSupport::Concern

  TEMPLATE_DISPLAY_NAMES_CONFIG_KEY = 'template_display_names'.freeze

  def update_message_templates_cache!(templates)
    updated = with_lock do
      persist_message_templates_cache!(preserve_template_picker_visibility(templates))
    end
    inbox&.update_account_cache if updated
    updated
  end

  def update_template_picker_visibility!(template_name, visible:)
    updated = with_lock do
      templates = Array(message_templates).deep_dup
      matching_templates = templates.select { |template| template.is_a?(Hash) && template['name'] == template_name }
      next false if matching_templates.empty?

      matching_templates.each { |template| template['visible_in_conversation_picker'] = visible }
      # Not a provider sync: keep message_templates_last_updated, which the
      # sync scheduler reads.
      persist_message_templates_cache!(templates, synced: false)
    end
    inbox&.update_account_cache if updated
    updated
  end

  def update_template_display_name!(template_name, display_name:)
    normalized_name = display_name.to_s.strip
    updated = with_lock do
      templates = Array(message_templates).deep_dup
      matching = templates.select { |template| template.is_a?(Hash) && template['name'] == template_name }
      next false if matching.empty?

      apply_display_name_to_templates(matching, normalized_name)
      persist_template_display_name_config!(template_name, normalized_name, templates)
    end
    inbox&.update_account_cache if updated
    updated
  end

  def remove_template_display_name!(template_name)
    updated = with_lock do
      current_config = provider_config.is_a?(Hash) ? provider_config.deep_dup : {}
      display_names = current_config[TEMPLATE_DISPLAY_NAMES_CONFIG_KEY]
      next false unless display_names.is_a?(Hash) && display_names.key?(template_name)

      display_names.delete(template_name)
      current_config.delete(TEMPLATE_DISPLAY_NAMES_CONFIG_KEY) if display_names.empty?
      update_columns(provider_config: current_config) # rubocop:disable Rails/SkipsModelValidations
    end
    inbox&.update_account_cache if updated
    updated
  end

  def template_display_names
    raw = provider_config.is_a?(Hash) ? provider_config[TEMPLATE_DISPLAY_NAMES_CONFIG_KEY] : nil
    raw.is_a?(Hash) ? raw : {}
  end

  private

  def apply_display_name_to_templates(templates, normalized_name)
    templates.each do |template|
      if normalized_name.present?
        template['display_name'] = normalized_name
      else
        template.delete('display_name')
      end
    end
  end

  def persist_template_display_name_config!(template_name, normalized_name, templates)
    current_config = provider_config.is_a?(Hash) ? provider_config.deep_dup : {}
    raw_names = current_config[TEMPLATE_DISPLAY_NAMES_CONFIG_KEY]
    display_names = raw_names.is_a?(Hash) ? raw_names.dup : {}

    if normalized_name.present?
      display_names[template_name] = normalized_name
    else
      display_names.delete(template_name)
    end

    if display_names.empty?
      current_config.delete(TEMPLATE_DISPLAY_NAMES_CONFIG_KEY)
    else
      current_config[TEMPLATE_DISPLAY_NAMES_CONFIG_KEY] = display_names
    end

    update_columns(provider_config: current_config, message_templates: templates) # rubocop:disable Rails/SkipsModelValidations
  end

  def preserve_template_picker_visibility(templates)
    visibility_by_name = cached_template_field_map('visible_in_conversation_picker', include_false: true)
    display_names_by_name = cached_template_field_map('display_name').merge(template_display_names)

    Array(templates).map do |template|
      merge_preserved_template_metadata(template, visibility_by_name, display_names_by_name)
    end
  end

  def cached_template_field_map(field, include_false: false)
    Array(message_templates).filter_map do |template|
      next unless template.is_a?(Hash)
      next unless include_false ? template.key?(field) : template[field].present?

      [template['name'], template[field]]
    end.to_h
  end

  def merge_preserved_template_metadata(template, visibility_by_name, display_names_by_name)
    return template unless template.is_a?(Hash)

    name = template['name']
    merged = visibility_by_name.key?(name) ? template.merge('visible_in_conversation_picker' => visibility_by_name[name]) : template
    display_names_by_name[name].present? ? merged.merge('display_name' => display_names_by_name[name]) : merged
  end

  def persist_message_templates_cache!(templates, synced: true)
    # Provider template sync already validated the upstream payload. Avoid running
    # provider validations again while updating the local cache.
    attributes = { message_templates: templates }
    attributes[:message_templates_last_updated] = Time.current.utc if synced
    update_columns(attributes) # rubocop:disable Rails/SkipsModelValidations
  end
end

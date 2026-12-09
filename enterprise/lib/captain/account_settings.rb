# frozen_string_literal: true

# Customer-facing Captain settings shared by every agent in an account. The
# legacy assistant config is deliberately left intact for rollback.
class Captain::AccountSettings
  KEY = 'captain_agent_settings'
  BOOLEAN_FIELDS = {
    'understanding' => %w[voice_messages images documents web_search web_page_reading],
    'handoff' => %w[auto_completion_enabled auto_reply_on_last_incoming],
    'faq' => %w[generate_from_resolved],
    'safety' => %w[moderation_enabled require_explicit_ai_consent],
    'routing' => %w[ai_enabled]
  }.freeze
  INSTAGRAM_NOISE_FILTER_FLAGS = %w[
    ignore_story_mentions
    ignore_empty_reels
    ignore_emoji_story_replies
    ignore_all_story_replies
  ].freeze
  INSTAGRAM_NOISE_FILTER_INBOX_ID_PATTERN = /\A[1-9]\d*\z/
  BOOLEAN_VALUES = [true, false].freeze
  MESSAGE_FIELDS = %w[handoff_message resolution_message].freeze
  # The owner's short "how to write" guide for an AI-written handoff or closing message.
  MESSAGE_INSTRUCTION_MAX_LENGTH = 500
  REASON_FIELDS = %w[handoff_reasons completion_reasons].freeze
  ACTION_TO_API = { 'disabled' => 'off', 'flag' => 'flag', 'block' => 'block' }.freeze
  ACTION_FROM_API = ACTION_TO_API.invert.freeze
  RULE_DIRECTION_TO_API = { 'input' => 'inbound', 'output' => 'outbound' }.freeze
  RULE_DIRECTION_FROM_API = RULE_DIRECTION_TO_API.invert.freeze
  RULE_ACTION_TO_API = { 'handoff' => 'handoff', 'block' => 'handoff', 'rewrite' => 'rewrite_once' }.freeze
  RULE_ACTION_FROM_API = { 'handoff' => 'handoff', 'rewrite_once' => 'rewrite' }.freeze
  MESSAGE_MODE_TO_API = { 'static' => 'fixed', 'ai' => 'generated' }.freeze
  MESSAGE_MODE_FROM_API = MESSAGE_MODE_TO_API.invert.freeze

  class Invalid < StandardError
    attr_reader :errors

    def initialize(errors)
      @errors = errors
      super('Invalid Captain account settings')
    end
  end

  def initialize(account)
    @account = account
  end

  def value
    result = defaults.deep_merge(@account.settings.to_h.fetch(KEY, {}).to_h.deep_stringify_keys)
    result['routing']['auto_reply_mode'] = 'always' unless @account.workspace_working_hours_configured?
    result
  end

  def section(name)
    key = name.to_s
    @section_defaults ||= defaults(include_availability: false)
    @section_defaults.fetch(key).deep_merge(@account.settings.to_h.fetch(KEY, {}).to_h.deep_stringify_keys.fetch(key, {}))
  end

  # How long the AI waits for more messages of a customer before it answers (0: it answers each message at once).
  def message_collapse_window_seconds
    section('conversation')['message_collapse_window_seconds'].to_i
  end

  def instagram_noise_filter_for(inbox = nil)
    config = section('conversation')['instagram_noise_filter']
    config = {} unless config.is_a?(Hash)
    resolved = INSTAGRAM_NOISE_FILTER_FLAGS.index_with { |flag| config[flag] == true }
    inbox_id = inbox.respond_to?(:id) ? inbox.id : inbox
    override = config['inbox_overrides'].is_a?(Hash) ? config['inbox_overrides'][inbox_id.to_s] : nil
    return resolved unless override.is_a?(Hash)

    INSTAGRAM_NOISE_FILTER_FLAGS.each do |flag|
      resolved[flag] = override[flag] if BOOLEAN_VALUES.include?(override[flag])
    end
    resolved
  end

  def update!(patch)
    patch = patch.to_unsafe_h if patch.respond_to?(:to_unsafe_h)
    patch = patch.deep_stringify_keys if patch.is_a?(Hash)
    errors = update_errors(patch)
    raise Invalid, errors if errors.any?

    @account.with_lock do
      @account.reload
      merged = merge_patch(value, patch)
      @account.update!(settings: @account.settings.to_h.merge(KEY => merged.except('availability')))
    end
    value
  end

  def sync_ai_enabled!(enabled)
    return if @account.captain_ai_enabled? == enabled

    stored = @account.settings.to_h.deep_stringify_keys
    agent_settings = stored.fetch(KEY, {}).to_h
    routing = agent_settings.fetch('routing', {}).to_h.merge('ai_enabled' => enabled)
    @account.update!(settings: stored.merge(KEY => agent_settings.merge('routing' => routing)))
  end

  def defaults(include_availability: true)
    result = {
      'understanding' => { 'voice_messages' => true, 'images' => true, 'documents' => true,
                           'web_search' => false, 'web_page_reading' => false },
      'handoff' => { 'handoff_reasons' => default_reasons('handoff'), 'completion_reasons' => default_reasons('completion'),
                     'handoff_message' => default_message(true), 'resolution_message' => default_message(false),
                     'auto_completion_enabled' => true, 'auto_reply_on_last_incoming' => false },
      'faq' => { 'generate_from_resolved' => false },
      'conversation' => { 'message_collapse_window_seconds' => 15,
                          'instagram_noise_filter' => default_instagram_noise_filter },
      'routing' => { 'ai_enabled' => true, 'auto_reply_mode' => 'always' },
      # Workspace-wide safety checks edited on the AI settings page. The switch
      # and the two actions are read at run time by
      # Captain::AssistantSafetyPreferences, the custom_rules by
      # Captain::Safety::CustomRulesEvaluator (runtime_rules).
      'safety' => { 'moderation_enabled' => false, 'require_explicit_ai_consent' => false,
                    'prompt_injection_action' => 'block', 'sensitive_info_action' => 'block', 'custom_rules' => [] }
    }
    result['availability'] = { 'web_access_configured' => web_access_configured? } if include_availability
    result
  end

  def self.from_assistant(assistant)
    Captain::AccountSettingsSnapshot.new(assistant).value
  end

  def runtime_rules
    section('safety')['custom_rules'].map do |rule|
      rule.merge('direction' => RULE_DIRECTION_FROM_API.fetch(rule['direction']),
                 'action' => RULE_ACTION_FROM_API.fetch(rule['action']))
    end
  end

  private

  def update_errors(patch)
    errors = Captain::AccountSettingsValidation.new(defaults).errors(patch)
    routing = patch.is_a?(Hash) && patch['routing'].is_a?(Hash) ? patch['routing'] : {}
    if routing['auto_reply_mode'].in?(%w[working_hours outside_working_hours]) &&
       !@account.workspace_working_hours_configured?
      errors << { field: 'routing.auto_reply_mode', code: 'schedule_required', message: 'Configure workspace working hours first' }
    end
    errors
  end

  def default_reasons(type)
    Captain::OutcomeReasonConfig::BUILTIN_IDS.fetch(type).map do |id|
      { 'id' => id, 'label' => I18n.t("captain.outcome_reasons.#{id}", locale: @account.locale, default: id.humanize),
        'enabled' => true, 'builtin' => true }
    end
  end

  def default_message(enabled)
    { 'enabled' => enabled, 'mode' => 'fixed', 'text' => '', 'instruction' => '' }
  end

  def default_instagram_noise_filter
    INSTAGRAM_NOISE_FILTER_FLAGS.index_with { false }.merge('inbox_overrides' => {})
  end

  def merge_patch(current, patch)
    merged = current.deep_merge(patch)
    noise_patch = patch.dig('conversation', 'instagram_noise_filter')
    if noise_patch.is_a?(Hash) && noise_patch.key?('inbox_overrides')
      merged['conversation']['instagram_noise_filter']['inbox_overrides'] = noise_patch['inbox_overrides']
    end
    merged
  end

  def web_access_configured?
    Captain::Tools::FirecrawlService.configured?
  end
end

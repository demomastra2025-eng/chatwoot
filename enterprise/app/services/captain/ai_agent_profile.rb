# frozen_string_literal: true

# The name and the picture of the workspace's one AI agent. The clinic may set both; without a
# custom value the first external agent of the account lends its name and avatar.
class Captain::AiAgentProfile
  KEY = 'ai_agent_profile'
  DISPLAY_NAME_MAX_LENGTH = 80

  class Invalid < StandardError
    attr_reader :code

    def initialize(code)
      @code = code
      super(code)
    end
  end

  def initialize(account)
    @account = account
  end

  def value
    {
      display_name: stored['display_name'].presence || primary&.name.to_s,
      avatar_url: avatar_url,
      custom_name: stored['display_name'].present?,
      custom_avatar: @account.ai_agent_avatar.attached?
    }
  end

  def update!(display_name:)
    raise Invalid, 'display_name_required' unless display_name.is_a?(String)

    name = display_name.strip
    raise Invalid, 'display_name_required' if name.blank?
    raise Invalid, 'display_name_too_long' if name.length > DISPLAY_NAME_MAX_LENGTH

    @account.with_lock do
      @account.update!(settings: @account.settings.to_h.merge(KEY => { 'display_name' => name }))
    end
    value
  end

  def attach_avatar!(file)
    raise Invalid, 'avatar_required' unless file.respond_to?(:content_type) && file.respond_to?(:size) && file.respond_to?(:read)
    raise Invalid, 'avatar_type_not_supported' unless Avatarable::ALLOWED_AVATAR_CONTENT_TYPES.include?(file.content_type)
    raise Invalid, 'avatar_too_big' if file.size > 15.megabytes

    raise Invalid, @account.errors.full_messages.join(', ') unless @account.ai_agent_avatar.attach(file)

    value
  end

  def purge_avatar!
    @account.ai_agent_avatar.purge if @account.ai_agent_avatar.attached?
    value
  end

  private

  def stored
    @account.settings.to_h.fetch(KEY, nil).to_h
  end

  # The same role that the summary lists first: the enabled roles before the paused ones, oldest first.
  def primary
    return @primary if defined?(@primary)

    @primary = @account.captain_assistants.external_agent.order(active: :desc, created_at: :asc, id: :asc).first
  end

  def avatar_url
    attachment = @account.ai_agent_avatar
    if attachment.attached? && attachment.representable?
      return Rails.application.routes.url_helpers.url_for(attachment.representation(resize_to_fill: [250, nil]))
    end

    primary&.avatar_url.to_s
  end
end

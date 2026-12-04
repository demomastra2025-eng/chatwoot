class Api::V1::Accounts::Telephony::AutodialerController < Api::V1::Accounts::Telephony::BaseController
  Setting = Telephony::Autodialer::Setting
  Attempt = Telephony::Autodialer::Attempt
  Cache = Telephony::Autodialer::ClipCache
  SETTING_FIELDS = %w[
    enabled lead_minutes retry_delay_minutes max_attempts concurrency_limit amd_enabled quiet_hours
    voice_id_ru voice_id_kk script_template_ru script_template_kk allowlisted_numbers
  ].freeze
  ATTEMPT_FIELDS = %w[
    id appointment_id contact_id conversation_id attempt_number status reason language clip_sha256 ari_channel_id
    sip_hangup_cause sip_reason dtmf_digit line_reserved scheduled_at started_at completed_at
  ].freeze

  before_action :check_admin_authorization?
  rescue_from Cache::SynthesisInProgressError, with: :render_synthesis_in_progress

  def show
    render_payload(setting_payload)
  end

  def update
    attributes = setting_params
    @setting = Account.transaction do
      Account.lock('FOR KEY SHARE').find(Current.account.id)
      record = find_or_create_locked_setting!
      record.update!(attributes)
      record
    end
    render_payload(setting_payload)
  end

  def preview
    clip = clip_cache.cached
    return head :not_found unless clip&.ready?

    response.headers['Cache-Control'] = 'no-store'
    send_data clip.wav_bytes, type: 'audio/wav', disposition: 'inline', filename: "#{clip.sha256}.wav"
  rescue ActiveStorage::FileNotFoundError
    head :not_found
  end

  def refresh
    render_payload(clip_cache.fetch!.metadata)
  rescue Cache::Unconfigured => e
    render_unprocessable_entity(e)
  rescue Telephony::Autodialer::ElevenLabsClient::Error => e
    render_error(code: 'SYNTHESIS_UNAVAILABLE', error: e.message, status: :service_unavailable)
  end

  def attempts
    scope = filter_attempts(attempt_scope)
    limit = bounded_param(:limit, 25, 1..100)
    items = scope.order(id: :desc).limit(limit + 1).to_a
    has_more = items.length > limit
    items = items.take(limit)
    render_payload(items.map { |item| item.slice(*ATTEMPT_FIELDS) }, meta: { next_before_id: (items.last.id if has_more) })
  end

  def stats
    counts = attempt_scope.group(:status).count
    render_payload({ total: counts.values.sum, by_status: Attempt::STATUSES.index_with { |status| counts.fetch(status, 0) } })
  end

  private

  def render_synthesis_in_progress(error)
    response.set_header('Retry-After', error.retry_after.to_s)
    render_error(code: 'SYNTHESIS_IN_PROGRESS', error: error.message, status: :service_unavailable)
  end

  def find_or_create_locked_setting!
    record = Setting.lock.find_by(account_id: Current.account.id)
    return record if record

    Setting.transaction(requires_new: true) { Setting.create!(account_id: Current.account.id) }
    Setting.uncached { Setting.lock.find_by!(account_id: Current.account.id) }
  rescue ActiveRecord::RecordNotUnique
    Setting.uncached { Setting.lock.find_by!(account_id: Current.account.id) }
  end

  def setting
    @setting ||= Setting.find_or_initialize_by(account_id: Current.account.id)
  end

  def setting_payload
    setting.slice(*SETTING_FIELDS).merge(
      ari_configured: Telephony::Autodialer::AriClient.configured? && Telephony::Autodialer::MediaUrl.configured_origin.present?,
      clips: Setting::LANGUAGES.index_with { |language| clip_status(language) }
    )
  end

  def clip_status(language)
    cache = Cache.new(setting, language)
    clip = cache.cached
    return clip.metadata.merge(status: 'ready') if clip&.ready?

    { status: cache.configured? ? 'missing' : 'unconfigured' }
  end

  def clip_cache
    Cache.new(setting, params[:language].to_s)
  end

  def setting_params
    input = params.require(:autodialer)
    raise ArgumentError, 'autodialer must be an object' unless input.is_a?(ActionController::Parameters)

    permitted = input.permit(
      *(SETTING_FIELDS - %w[allowlisted_numbers quiet_hours]),
      allowlisted_numbers: [], quiet_hours: [:starts_at, :ends_at, :timezone, { days: [] }]
    )
    validate_setting_shape(input, permitted)
    permitted
  end

  def validate_setting_shape(input, permitted)
    unless input.keys.intersect?(SETTING_FIELDS) && (input.keys & SETTING_FIELDS).all? { |key| permitted.key?(key) }
      raise ArgumentError, 'autodialer contains no valid setting changes'
    end

    %w[enabled amd_enabled].each do |key|
      raise ArgumentError, "#{key} must be a boolean" if input.key?(key) && !input[key].in?([true, false])
    end
  end

  def filter_attempts(scope)
    if params[:status].present?
      raise ArgumentError, 'unsupported attempt status' unless Attempt::STATUSES.include?(params[:status])

      scope = scope.where(status: params[:status])
    end
    return scope if params[:before_id].blank?

    scope.where(id: ...bounded_param(:before_id, nil, 1..((2**63) - 1)))
  end

  def attempt_scope
    days = bounded_param(:days, 7, 1..31)
    Attempt.where(account_id: Current.account.id, scheduled_at: days.days.ago..)
  end

  def bounded_param(key, default, range)
    return default if params[key].blank?

    value = Integer(params[key].to_s, exception: false)
    raise ArgumentError, "#{key} must be an integer in #{range}" unless value && range.cover?(value)

    value
  end
end

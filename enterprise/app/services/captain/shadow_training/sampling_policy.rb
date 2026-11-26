# frozen_string_literal: true

require 'zlib'

class Captain::ShadowTraining::SamplingPolicy
  MODES = %w[auto off ramp_up maintenance custom].freeze
  AI_TARIFFS = %w[ai_agent_rop voice_ai enterprise pro max].freeze
  MAINTENANCE_RATE = 10
  DEFAULT_RAMP_UP_DAILY_CAP = 50
  RAMP_UP_DAILY_TTL = 48.hours.to_i
  ALMATY_TZ = 'Asia/Almaty'
  UNLIMITED_CAP_VALUES = %w[unlimited none off inf infinity].freeze

  def initialize(account, now: Time.current)
    @account = account
    @now = now
    @settings = account.shadow_training_settings.to_h
  end

  def mode
    @mode ||= begin
      requested = requested_mode
      requested == 'ramp_up' && auto_transition? && ramp_up_complete? ? 'maintenance' : requested
    end
  end

  def rate
    { 'off' => 0, 'ramp_up' => 100, 'maintenance' => MAINTENANCE_RATE, 'custom' => @settings.fetch('percentage', 0).to_i }.fetch(mode, 0)
  end

  def active?
    case requested_mode
    when 'ramp_up', 'maintenance' then true
    when 'custom' then @settings.fetch('percentage', 0).to_i.positive?
    else false
    end
  end

  def sampled?(inbound, forced: false)
    active? && (forced || bucket(inbound) < rate)
  end

  def ramp_up_daily_cap
    raw = raw_ramp_up_daily_cap
    return DEFAULT_RAMP_UP_DAILY_CAP if raw.blank?
    return nil if UNLIMITED_CAP_VALUES.include?(raw.to_s.strip.downcase)

    parsed = Integer(raw.to_s, 10)
    parsed.positive? ? parsed : nil
  rescue ArgumentError, TypeError
    DEFAULT_RAMP_UP_DAILY_CAP
  end

  def ramp_up_daily_key
    day = @now.in_time_zone(ALMATY_TZ).strftime('%Y-%m-%d')
    "captain:shadow_training:ramp_up_daily:#{@account.id}:#{day}"
  end

  def ramp_up_daily_count
    Redis::Alfred.get(ramp_up_daily_key).to_i
  rescue StandardError
    0
  end

  def ramp_up_daily_cap_reached?
    cap = ramp_up_daily_cap
    mode == 'ramp_up' && cap.present? && ramp_up_daily_count >= cap
  end

  def release_ramp_up_slot!
    return unless mode == 'ramp_up' && ramp_up_daily_cap.present?

    decrement_ramp_up_slot!
  end

  # Persist the cohort once: readiness, the window or a later form save cannot split a turn.
  def selected?(inbound, forced: false)
    return false unless active?
    return true if forced
    return inbound.shadow_training_sampled unless inbound.shadow_training_sampled.nil?

    selection, reserved = decide_selection(inbound)
    # Compare-and-set keeps competing capture/prefetch workers in one cohort without message delivery callbacks.
    updated = ::Message.where(id: inbound.id, shadow_training_sampled: nil).update_all(shadow_training_sampled: selection) # rubocop:disable Rails/SkipsModelValidations
    release_ramp_up_slot! if reserved && updated.zero?
    inbound.reload.shadow_training_sampled
  end

  def bucket(inbound)
    Zlib.crc32("shadow-sample:#{@account.id}:#{inbound.conversation_id}:#{inbound.id}") % 100
  end

  private

  def decide_selection(inbound)
    selection = sampled?(inbound)
    return [false, false] unless selection
    return [true, false] unless mode == 'ramp_up' && ramp_up_daily_cap.present?

    reserved = reserve_ramp_up_slot!
    [reserved, reserved]
  end

  def reserve_ramp_up_slot!
    cap = ramp_up_daily_cap
    return true if cap.nil?

    count = Redis::Alfred.incr(ramp_up_daily_key)
    Redis::Alfred.expire(ramp_up_daily_key, RAMP_UP_DAILY_TTL) if count == 1
    return true if count <= cap

    decrement_ramp_up_slot!
    false
  rescue StandardError
    true
  end

  def raw_ramp_up_daily_cap
    @settings['ramp_up_daily_cap'].presence || ENV.fetch('SHADOW_TRAINING_RAMP_UP_DAILY_CAP', nil)
  end

  def decrement_ramp_up_slot!
    Redis::Alfred.decr(ramp_up_daily_key) if ramp_up_daily_count.positive?
  rescue StandardError
    nil
  end

  def requested_mode
    requested = @settings.fetch('mode', 'auto')
    return requested unless requested == 'auto'

    ai_plan? ? 'ramp_up' : 'off'
  end

  def ai_plan?
    AI_TARIFFS.include?(@account.custom_attributes.to_h['plan_tariff'])
  end

  def auto_transition?
    @settings.fetch('auto_transition', true) == true
  end

  def ramp_up_complete?
    started_at = @settings['ramp_up_started_at'].present? ? Time.iso8601(@settings['ramp_up_started_at']) : @account.created_at
    @now >= started_at + @settings.fetch('ramp_up_days', 14).to_i.days || ready?
  end

  def ready?
    return false unless defined?(Captain::RolloutService)
    return Captain::RolloutService.ready_for_account?(@account.id) if Captain::RolloutService.respond_to?(:ready_for_account?)

    assistants = Captain::Assistant.where(account_id: @account.id).entry_eligible.to_a
    return false if assistants.empty?

    assistants.all? do |assistant|
      summary = Captain::RolloutService.new(assistant).summary
      summary[:evaluated] >= 50 && summary[:accuracy] >= 85 && summary[:open_critical].zero?
    end
  end
end

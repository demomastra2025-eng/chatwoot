class Telephony::Autodialer::Dispatch
  Attempt = Telephony::Autodialer::Attempt
  Setting = Telephony::Autodialer::Setting
  Eligibility = Telephony::Autodialer::Eligibility
  Grant = Data.define(:setting, :number, :contact_id, :conversation_id, :language, :clip_sha256, :media_url)

  def initialize(attempt)
    @attempt = attempt
  end

  def perform
    return unless due?

    provider_version = verified_provider_version
    @grant = claim(provider_version)
    return unless @grant

    @call = Telephony::Autodialer::AriCall.new(@attempt)
    outcome = @call.perform(number: @grant.number, setting: @grant.setting, media_url: @grant.media_url) do |&dial|
      authorize_dial(provider_version, &dial)
    end
  ensure
    finish(outcome || { status: 'dispatch_unknown' }, released: !@call || @call.release_line) if @grant
  end

  private

  def due?
    @attempt.queued? && @attempt.scheduled_at <= Time.current
  end

  def verified_provider_version
    appointment = appointment_scope.find_by(id: @attempt.appointment_id)
    return unless @attempt.current_version?(appointment)

    setting = Setting.find_by(account_id: @attempt.account_id)
    return if scheduling_skip(setting, appointment)

    eligibility = Eligibility.new(appointment)
    return unless eligibility.provider_visit? && !eligibility.reason(setting) && !eligibility.provider_reason

    Attempt.version_for(appointment)
  end

  def claim(provider_version)
    lock_context do |setting, appointment|
      next unless due?

      grant = validated_grant(setting, appointment, provider_version)
      next unless grant
      next reject_capacity if Attempt.reserved.exists?

      reserve_attempt!(grant)
    end
  rescue ActiveRecord::RecordNotUnique
    reject_capacity_safely
  rescue ActiveRecord::RecordNotFound
    nil
  end

  def reserve_attempt!(grant)
    @attempt.update!(
      status: 'dialing', started_at: Time.current, line_reserved: true,
      contact_id: grant.contact_id, conversation_id: grant.conversation_id, language: grant.language, clip_sha256: grant.clip_sha256
    )
    grant
  end

  def reject_capacity
    @attempt.finish!('capacity_rejected', reason: 'pilot_line_occupied')
    nil
  end

  def reject_capacity_safely
    Attempt.transaction(requires_new: true) do
      Account.lock('FOR KEY SHARE').find(@attempt.account_id)
      @attempt.lock!
      reject_capacity if @attempt.queued?
    end
  rescue ActiveRecord::RecordNotFound
    nil
  end

  def authorize_dial(provider_version)
    lock_context do |setting, appointment|
      next false unless @attempt.dialing? && @attempt.line_reserved?

      Contacts::PhoneIdentityLock.acquire!(account_id: @attempt.account_id)
      grant = validated_grant(setting, appointment, provider_version)
      next false unless grant && same_recipient_and_clip?(grant)

      next stop('skipped_quiet_hours', 'outside_calling_hours') unless setting.calling_hours?(Time.current)

      yield
      true
    end
  rescue ActiveRecord::RecordNotFound
    false
  end

  def validated_grant(setting, appointment, provider_version)
    status, reason = scheduling_skip(setting, appointment)
    return stop(status, reason) if status

    eligibility = Eligibility.new(appointment)
    reason = eligibility.reason(setting)
    return stop('cancelled', reason) if reason
    return stop('cancelled', 'provider_not_fresh') if eligibility.provider_visit? && provider_version != @attempt.appointment_version

    cached_grant(setting, eligibility)
  end

  def stop(status, reason)
    return if reason == 'waiting_for_whatsapp' && @attempt.queued?

    @attempt.finish!(status, reason: reason)
    nil
  end

  def scheduling_skip(setting, appointment)
    return %w[stale appointment_changed] unless @attempt.current_version?(appointment)
    return %w[cancelled disabled] unless enabled_for_account?(setting)
    return %w[skipped_quiet_hours outside_calling_hours] unless setting.calling_hours?(Time.current)
    return %w[cancelled dispatch_window_elapsed] if @attempt.scheduled_at < Time.current - Attempt::DISPATCH_WINDOW
    return %w[cancelled retry_window_closed] if retry_window_closed?(setting, appointment)
    return %w[cancelled ari_not_configured] unless Telephony::Autodialer::AriClient.configured?

    nil
  end

  def enabled_for_account?(setting)
    setting&.enabled? && setting.account&.active? && setting.account.feature_enabled?('channel_voice')
  end

  def retry_window_closed?(setting, appointment)
    @attempt.attempt_number > 1 &&
      (setting.max_attempts < @attempt.attempt_number || appointment.starts_at < Time.current + Attempt::RETRY_MINIMUM_LEAD)
  end

  def cached_grant(setting, eligibility)
    language = eligibility.language
    clip = Telephony::Autodialer::ClipCache.new(setting, language).cached
    return stop('cancelled', 'clip_not_ready') unless clip&.ready?

    media_url = Telephony::Autodialer::MediaUrl.for(clip)
    return stop('cancelled', 'media_not_configured') unless media_url

    Grant.new(setting: setting, number: eligibility.number, contact_id: eligibility.contact.id,
              conversation_id: eligibility.conversation.id, language: language, clip_sha256: clip.sha256, media_url: media_url)
  end

  def same_recipient_and_clip?(grant)
    return true if grant.to_h.except(:setting, :media_url) == @grant.to_h.except(:setting, :media_url)

    @attempt.finish!('stale', reason: 'dispatch_context_changed')
    false
  end

  def lock_context
    Attempt.transaction(requires_new: true) do
      Account.lock('FOR KEY SHARE').find(@attempt.account_id)
      setting = Setting.lock.find_by(account_id: @attempt.account_id)
      appointment = appointment_scope.lock.find_by(id: @attempt.appointment_id)
      @attempt.lock!
      yield(setting, appointment)
    end
  end

  def appointment_scope
    Scheduling::Appointment.where(account_id: @attempt.account_id)
  end

  def finish(outcome, released:)
    retry_attempt = lock_context do |setting, appointment|
      @attempt.line_reserved = !released
      unless @attempt.status.in?(Attempt::LIVE_STATUSES)
        @attempt.save!
        next
      end

      status = @attempt.current_version?(appointment) ? outcome[:status] : 'stale'
      @attempt.finish!(status, **outcome.except(:status))
      Telephony::Autodialer::RetryAttempt.new(@attempt).schedule(setting, appointment)
    end
    return unless retry_attempt

    Telephony::Autodialer::DispatchJob.set(wait_until: retry_attempt.scheduled_at).perform_later(retry_attempt.id)
  rescue ActiveRecord::RecordNotFound
    # Account deletion removes the attempt after the ARI cleanup.
    nil
  end
end

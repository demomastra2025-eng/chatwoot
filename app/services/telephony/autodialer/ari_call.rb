class Telephony::Autodialer::AriCall
  Client = Telephony::Autodialer::AriClient
  Callback = Telephony::Autodialer::Callback
  SETUP_TIMEOUT = 3.seconds
  CALL_TIMEOUT = 75.seconds
  OUTCOME_POLL_INTERVAL = 0.1

  def initialize(attempt, client: Client.new)
    @attempt = attempt
    @client = client
    @state = Telephony::Autodialer::AriCallState.new(attempt, client)
  end

  def perform(number:, setting:, media_url:, &authorize_dial)
    @events = @client.events
    @client.subscribe_endpoint
    setup_channels!(number, setting)
    return unless authorize_dial.call { dial_once! }

    watch(media_url)
  rescue Client::Error
    reconcile_after_interruption
    { status: @dial_sent ? 'dispatch_unknown' : 'network_error' }
  ensure
    @events&.close
  end

  def release_line
    return true unless @create_sent

    @client.terminate(channel_ids)
  rescue Client::Error
    false
  end

  private

  def setup_channels!(number, setting)
    create_once!(number, setting)
    read_events_until(now + SETUP_TIMEOUT) { @state.stasis_started }
    raise Client::Error, 'missing StasisStart' unless @state.stasis_started

    @client.subscribe_channel(@attempt.other_channel_id)
    verify_local_channels!
  end

  def create_once!(number, setting)
    @create_sent = true
    @client.create(@attempt, number, setting)
  rescue Client::TransportError
    raise unless @client.reconcile(local_ids).values.all?
  end

  def verify_local_channels!
    members = @client.channels_in_application
    snapshots = @client.reconcile(local_ids)
    return if (local_ids - members).empty? &&
              local_channel?(snapshots[@attempt.ari_channel_id], @attempt.ari_channel_id, ';1', 'Down') &&
              local_channel?(snapshots[@attempt.other_channel_id], @attempt.other_channel_id, ';2', 'Ring')

    raise Client::Error, 'ARI Local channel binding mismatch'
  end

  def local_channel?(snapshot, id, suffix, state)
    snapshot && snapshot['id'] == id && snapshot['name'].to_s.end_with?(suffix) && snapshot['state'] == state
  end

  def dial_once!
    @dial_sent = true
    @client.dial(@attempt)
  rescue Client::TransportError
    raise unless @client.reconcile(channel_ids).values.any?
  end

  def watch(media_url)
    read_events_until(now + CALL_TIMEOUT) do
      break_condition(media_url)
    end
    return @stopped if @stopped

    return @state.outcome unless @state.digit

    Callback.for_digit(@attempt, @state.digit)
    @state.outcome.merge(status: @attempt.reload.status)
  end

  def break_condition(media_url)
    return true if poll_cancellation

    start_menu!(media_url) if @state.ready_for_menu?
    @state.finished?(now)
  end

  def poll_cancellation
    return if @next_status_check && now < @next_status_check

    @next_status_check = now + 1
    @attempt.reload
    @stopped = cancellation_outcome
  end

  def cancellation_outcome
    return { status: 'cancelled' } unless @attempt.status.in?(Telephony::Autodialer::Attempt::LIVE_STATUSES)
    return { status: 'cancelled', reason: 'disabled' } unless Telephony::Autodialer::Setting.exists?(account_id: @attempt.account_id, enabled: true)

    appointment = Scheduling::Appointment.find_by(id: @attempt.appointment_id, account_id: @attempt.account_id)
    { status: 'stale', reason: 'appointment_changed' } unless @attempt.current_version?(appointment)
  end

  def start_menu!(media_url)
    @attempt.with_lock do
      next unless @attempt.dialing?

      @attempt.update!(status: 'answered')
      @client.play(@attempt, @state.playback_id, media_url)
      @state.menu_sent!
    end
  end

  def reconcile_after_interruption
    @client.reconcile(channel_ids) if @create_sent
  rescue Client::Error
    nil
  end

  def read_events_until(deadline)
    until yield
      remaining = deadline - now
      break unless remaining.positive?

      event = @events.next_event([OUTCOME_POLL_INTERVAL, remaining].min)
      @state.observe(event, now) if event.is_a?(Hash)
    end
  end

  def local_ids
    [@attempt.ari_channel_id, @attempt.other_channel_id]
  end

  def channel_ids
    [*local_ids, @attempt.sip_channel_id].compact
  end

  def now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end

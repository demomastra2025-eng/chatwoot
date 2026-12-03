class Telephony::Autodialer::AriCallState
  Client = Telephony::Autodialer::AriClient
  DTMF_WINDOW = 2.seconds
  TERMINAL_EVENT_GRACE = 0.25.seconds
  SAFE_SIP_REASON = /\ASIP \d{3}(?: [a-zA-Z .()_-]+)?\z/

  EVENT_HANDLERS = {
    'StasisStart' => :observe_stasis, 'Dial' => :observe_dial, 'ChannelStateChange' => :observe_channel_state,
    'ChannelDestroyed' => :observe_destroyed, 'ChannelUserevent' => :observe_result, 'PlaybackFinished' => :observe_playback,
    'ChannelDtmfReceived' => :observe_digit
  }.freeze

  attr_reader :stasis_started, :menu_sent, :playback_id, :digit

  def initialize(attempt, client)
    @attempt = attempt
    @client = client
    @playback_id = "#{attempt.idempotency_key}-menu"
  end

  def observe(event, now)
    raise Client::TransportError, 'ARI Stasis subscription was replaced' if event['type'] == 'ApplicationReplaced'

    handler = EVENT_HANDLERS[event['type']]
    return unless handler

    @now = now
    send(handler, event.fetch('channel', {}), event)
  end

  def ready_for_menu?
    @local_up && @sip_up && !@menu_sent
  end

  def menu_sent!
    @menu_sent = true
  end

  def finished?(now)
    @digit.present? || (@digit_deadline && now >= @digit_deadline) || (@terminal_at && now >= @terminal_at)
  end

  def outcome
    {
      status: status, sip_hangup_cause: cause(@q850 || @dial_result&.fetch('Q850', nil)),
      sip_reason: sip_reason
    }
  end

  private

  def observe_stasis(channel, event)
    @stasis_started = true if channel['id'] == @attempt.ari_channel_id && event['args'] == [@attempt.idempotency_key]
  end

  def observe_dial(_channel, event)
    return unless event.dig('caller', 'id') == @attempt.other_channel_id

    peer = event.fetch('peer', {})
    return unless @client.sip_peer?(peer['name']) && Telephony::Autodialer::Callback::EVENT_ID.match?(peer['id'].to_s)

    bind_sip(peer)
    return unless peer['id'] == @attempt.sip_channel_id

    @sip_rang = true if event['dialstatus'] == 'RINGING'
    @sip_up = @answered = true if event['dialstatus'] == 'ANSWER'
  end

  def bind_sip(peer)
    return if @attempt.sip_channel_id.present?

    @sip_name = peer['name']
    @attempt.update!(sip_channel_id: peer['id'])
  end

  def observe_channel_state(channel, _event)
    return unless channel['state'] == 'Up'

    @local_up = true if channel['id'] == @attempt.ari_channel_id
    @sip_up = @answered = true if sip_leg?(channel)
  end

  def observe_destroyed(channel, event)
    return unless sip_leg?(channel)

    @q850 = event['cause']
    @tech_cause = event['tech_cause']
    @sip_up = false
    @terminal_at ||= @now + TERMINAL_EVENT_GRACE if @answered
  end

  def observe_result(channel, event)
    return unless channel['id'] == @attempt.other_channel_id && event['eventname'] == Client::RESULT_EVENT

    result = event.fetch('userevent', {})
    return unless result['Status'] == 'CAPACITY' || (@sip_name && result['SipName'] == @sip_name)

    @dial_result = result
    @terminal_at = [@terminal_at, @now + TERMINAL_EVENT_GRACE].compact.min
  end

  def observe_playback(_channel, event)
    return if @digit_deadline || !@menu_sent || event.dig('playback', 'id') != playback_id

    if event.dig('playback', 'state') == 'failed'
      @playback_failed = true
      @terminal_at = @now
      return
    end

    @digit_deadline = @now + DTMF_WINDOW
  end

  def observe_digit(channel, event)
    digit = event['digit']
    return if @digit || !digit.in?(%w[1 2]) || !dtmf_leg_ready?(channel)
    return if @digit_deadline && @now >= @digit_deadline

    @digit = digit
  end

  def dtmf_leg_ready?(channel)
    @menu_sent && @sip_up && channel['state'] == 'Up' && sip_leg?(channel)
  end

  def sip_leg?(channel)
    @attempt.sip_channel_id.present? && @attempt.sip_channel_id == channel['id']
  end

  def status
    return 'network_error' if @playback_failed
    return 'answered_no_dtmf' if @answered
    return 'dispatch_unknown' unless @dial_result

    dial_outcome(@dial_result['Status'])
  end

  def dial_outcome(status)
    return 'capacity_rejected' if status == 'CAPACITY'
    return 'busy' if status == 'BUSY' && busy?
    return 'no_answer' if status == 'NOANSWER' && @sip_rang

    'network_error'
  end

  def busy?
    @tech_cause.to_s == '486' || sip_reason.to_s.match?(/\ASIP 486(?: |\z)/)
  end

  def sip_reason
    reason = @dial_result&.fetch('Tech', nil).to_s.strip
    return reason if reason.length <= 100 && SAFE_SIP_REASON.match?(reason)

    "SIP #{@tech_cause}" if @tech_cause.to_s.match?(/\A\d{3}\z/)
  end

  def cause(value)
    number = Integer(value, exception: false)
    number if number&.between?(0, 255)
  end
end

require 'openssl'

class Telephony::Autodialer::Callback
  Attempt = Telephony::Autodialer::Attempt
  Receipt = Telephony::Autodialer::CallbackReceipt
  MAX_BODY_BYTES = 4096
  EVENT_ID = /\A[a-zA-Z0-9._:-]{1,128}\z/
  UUID = /\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/
  REVISION = /\A[0-9a-f]{64}\z/
  VISIT_ID = /\A[1-9]\d{0,18}\z/

  class Rejected < StandardError
    attr_reader :status

    def initialize(message, status)
      super(message)
      @status = status
    end
  end

  def self.receive(body, signature)
    new(body).verify!(signature).perform
  end

  def self.for_digit(attempt, digit)
    new({
      id: "#{attempt.idempotency_key}-dtmf", attempt: attempt.idempotency_key, visit: attempt.appointment_id.to_s,
      channel: attempt.sip_channel_id, revision: attempt.appointment_version, digit: digit, sent_at: Time.current.to_i
    }.to_json).perform
  end

  def initialize(body)
    @body = body
  end

  def verify!(signature)
    key = ENV.fetch('AUTODIALER_CALLBACK_SECRET', nil)
    reject!('bad_event', :bad_request) if @body.bytesize > MAX_BODY_BYTES
    reject!('bad_signature', :unauthorized) if key.blank?

    expected = "sha256=#{OpenSSL::HMAC.hexdigest('SHA256', key, @body)}"
    reject!('bad_signature', :unauthorized) unless ActiveSupport::SecurityUtils.secure_compare(expected, signature.to_s)

    self
  end

  def perform
    parse_event!
    @attempt = Attempt.find_by(idempotency_key: @event['attempt'])
    authorize_leg!
    Attempt.transaction do
      Account.lock('FOR KEY SHARE').find(@attempt.account_id)
      appointment = Scheduling::Appointment.lock.find_by(account_id: @attempt.account_id, id: @attempt.appointment_id)
      @attempt.lock!
      authorize_leg!
      record_result(appointment)
    end
  rescue ActiveRecord::RecordNotFound
    reject!('unknown_leg', :forbidden)
  end

  private

  def parse_event!
    @event = JSON.parse(@body)
    reject!('bad_event', :bad_request) unless valid_event?
    reject!('expired', :unauthorized) unless (Time.current.to_i - @event['sent_at']).between?(-5, 300)
  rescue JSON::ParserError
    reject!('bad_event', :bad_request)
  end

  def valid_event?
    return false unless @event.is_a?(Hash) && @event['sent_at'].is_a?(Integer) && @event['digit'].in?(%w[1 2])

    {
      'id' => EVENT_ID, 'attempt' => UUID, 'visit' => VISIT_ID, 'revision' => REVISION, 'channel' => EVENT_ID
    }.all? { |key, pattern| @event[key].is_a?(String) && pattern.match?(@event[key]) }
  end

  def authorize_leg!
    return if @attempt&.sip_channel_id.present? &&
              @event.values_at('visit', 'revision', 'channel') ==
              [@attempt.appointment_id.to_s, @attempt.appointment_version, @attempt.sip_channel_id]

    reject!('unknown_leg', :forbidden)
  end

  def record_result(appointment)
    hash = Digest::SHA256.hexdigest(@body)
    receipt = Receipt.find_by(event_id: @event['id']) || Receipt.create_or_find_by!(event_id: @event['id']) do |row|
      row.assign_attributes(attempt: @attempt, body_sha256: hash, result: 'pending')
    end
    reject!('event_conflict', :conflict) unless receipt.attempt_id == @attempt.id && receipt.body_sha256 == hash
    return receipt.result unless receipt.result == 'pending'

    receipt.update!(result: Telephony::Autodialer::PatientDecision.new(@attempt, appointment).perform(@event['digit']))
    receipt.result
  end

  def reject!(message, status)
    raise Rejected.new(message, status)
  end
end

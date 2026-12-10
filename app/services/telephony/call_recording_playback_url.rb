# frozen_string_literal: true

class Telephony::CallRecordingPlaybackUrl
  TOKEN_PARAM = :recording_token
  PURPOSE = :telephony_call_recording_playback
  TOKEN_TTL = 15.minutes

  def self.path_for(call_session, storage_key:)
    path_params = {
      account_id: call_session.account_id,
      call_ref: call_session.external_call_ref
    }
    path_params[TOKEN_PARAM] = token_for(call_session, storage_key: storage_key)

    Rails.application.routes.url_helpers.recording_api_v1_account_telephony_call_path(
      path_params
    )
  end

  def self.token_for(call_session, storage_key:, expires_in: TOKEN_TTL)
    verifier.generate(payload_for(call_session, storage_key: storage_key), purpose: PURPOSE, expires_in: expires_in)
  end

  def self.valid?(token:, call_session:, storage_key:)
    payload = verified_payload(token)
    return false unless payload
    return false if reject_legacy_tokens? && payload[:issued_at].blank?

    matches_call_session?(payload, call_session, storage_key)
  rescue ActiveSupport::MessageVerifier::InvalidSignature
    false
  end

  def self.verified_payload(token)
    payload = verifier.verified(token.to_s, purpose: PURPOSE)
    payload.is_a?(Hash) ? payload.with_indifferent_access : nil
  end

  def self.matches_call_session?(payload, call_session, storage_key)
    payload[:account_id].to_i == call_session.account_id &&
      payload[:call_session_id].to_i == call_session.id &&
      payload[:call_ref].to_s == call_session.external_call_ref.to_s &&
      payload[:storage_key].to_s == storage_key.to_s
  end

  def self.reject_legacy_tokens?
    ENV.fetch('REJECT_LEGACY_RECORDING_TOKENS', nil).to_s.strip.casecmp('true').zero?
  end

  def self.payload_for(call_session, storage_key:)
    {
      account_id: call_session.account_id,
      call_session_id: call_session.id,
      call_ref: call_session.external_call_ref,
      storage_key: storage_key,
      issued_at: Time.current.to_i
    }
  end

  def self.verifier
    Rails.application.message_verifier(:telephony_call_recording_playback)
  end

  private_class_method :payload_for, :verifier, :verified_payload, :matches_call_session?
end

class Webhooks::AutodialerController < ActionController::API
  def callback
    result = Telephony::Autodialer::Callback.receive(request.raw_post, request.headers['X-Signature'])
    render json: { result: result }
  rescue Telephony::Autodialer::Callback::Rejected => e
    render json: { error: e.message }, status: e.status
  rescue ActiveRecord::RecordInvalid
    render json: { error: 'decision_persist_failed' }, status: :service_unavailable
  end

  def audio
    token = params[:token]
    return head :not_found unless token.is_a?(String) && token.present?

    clip = Telephony::Autodialer::Clip.find_signed(token, purpose: Telephony::Autodialer::Clip::MEDIA_PURPOSE)
    return head :not_found unless clip&.ready?

    response.headers['Cache-Control'] = 'no-store'
    send_data clip.wav_bytes, type: 'audio/wav', disposition: 'inline', filename: "#{clip.sha256}.wav"
  rescue ActiveStorage::FileNotFoundError
    head :not_found
  end
end

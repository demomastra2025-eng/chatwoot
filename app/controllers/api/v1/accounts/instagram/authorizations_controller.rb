class Api::V1::Accounts::Instagram::AuthorizationsController < Api::V1::Accounts::OauthAuthorizationController
  include InstagramConcern
  include Instagram::IntegrationHelper
  include ChannelAvailabilityGuard

  # With an inbox_id this reauthorizes an existing inbox, which is never guarded; without one it starts a new connection.
  before_action -> { ensure_channel_available!('instagram') }, only: [:create], if: -> { params[:inbox_id].blank? }

  def create
    # https://developers.facebook.com/docs/instagram-platform/instagram-api-with-instagram-login/business-login#step-1--get-authorization
    redirect_url = instagram_client.auth_code.authorize_url(
      {
        redirect_uri: "#{base_url}/instagram/callback",
        scope: REQUIRED_SCOPES.join(','),
        enable_fb_login: '0',
        force_authentication: '1',
        response_type: 'code',
        state: generate_instagram_token(Current.account.id, inbox_id: instagram_reauthorization_inbox_id)
      }
    )
    if redirect_url
      render json: { success: true, url: append_weblink_fragment(redirect_url) }
    else
      render json: { success: false }, status: :unprocessable_content
    end
  end

  private

  def append_weblink_fragment(url)
    uri = URI.parse(url)
    uri.fragment = 'weblink'
    uri.to_s
  rescue URI::InvalidURIError
    url.include?('#weblink') ? url : "#{url}#weblink"
  end

  def instagram_reauthorization_inbox_id
    return if params[:inbox_id].blank?

    inbox = Current.account.inboxes.find(params[:inbox_id])
    return inbox.id if inbox.instagram?

    raise Pundit::NotAuthorizedError
  end
end

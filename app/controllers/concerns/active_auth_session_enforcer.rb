module ActiveAuthSessionEnforcer
  extend ActiveSupport::Concern

  private

  def ensure_active_auth_session!
    user = current_user
    return unless user.is_a?(User)

    client_id = current_auth_client_id
    return if client_id.present? && active_auth_session?(user, client_id)

    render_session_replaced_error
  end

  def active_auth_session?(user, client_id)
    if client_id.start_with?(SuperAdmin::ImpersonationService::CLIENT_PREFIX)
      @super_admin_impersonation = SuperAdmin::ImpersonationService.context_for_request(
        client_id, target_user_id: user.id
      )
      return false unless @super_admin_impersonation

      return true unless user.multi_device_auth_allowed?
    end

    if !user.multi_device_auth_allowed? && user.active_auth_client_ids.blank?
      user.activate_auth_client!(client_id, device_type: current_auth_device_type)
      return true
    end

    user.active_auth_client?(client_id)
  end

  def current_auth_client_id
    @token&.client.presence || request.headers[DeviseTokenAuth.headers_names[:client]].presence
  end

  def current_auth_device_type
    Auth::SessionDeviceClassifier.call(request.user_agent)
  end

  def render_session_replaced_error
    render json: {
      error: I18n.t('auth.session_replaced'),
      code: 'session_replaced'
    }, status: :unauthorized
  end
end

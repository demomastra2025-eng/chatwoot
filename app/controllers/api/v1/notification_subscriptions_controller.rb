class Api::V1::NotificationSubscriptionsController < Api::BaseController
  before_action :set_user

  def create
    if browser_push_create_request? && !VapidService.valid_endpoint?(browser_push_create_endpoint)
      return render json: {
        error: I18n.t('errors.notification_subscriptions.invalid_endpoint',
                      default: 'Invalid push subscription endpoint')
      }, status: :unprocessable_entity
    end

    notification_subscription = NotificationSubscriptionBuilder.new(user: @user, params: notification_subscription_params).perform

    render json: notification_subscription
  end

  def destroy
    notification_subscription = find_subscription_to_destroy
    notification_subscription&.destroy!
    head :ok
  end

  def test_push
    endpoint = params[:endpoint].to_s.strip
    return render_test_push_error(:invalid_endpoint, 'Invalid push subscription endpoint') unless VapidService.valid_endpoint?(endpoint)

    subscription = find_browser_subscription_by_endpoint(endpoint)
    return render_test_push_error(:not_found, 'No active push subscription found on this device') if subscription.blank?

    results = Notification::PushTestService.new(user: current_user, subscription_ids: [subscription.id]).perform
    return render json: { sent: true }, status: :ok if results.any? { |item| item[:status] == :success }

    render_test_push_error(:delivery_failed, 'Push delivery failed')
  end

  private

  def set_user
    @user = current_user
  end

  def render_test_push_error(key, fallback)
    render json: {
      sent: false,
      error: I18n.t("errors.notification_subscriptions.#{key}", default: fallback)
    }, status: :unprocessable_entity
  end

  def browser_push_create_request?
    notification_subscription_params[:subscription_type].to_s == 'browser_push'
  end

  def browser_push_create_endpoint
    notification_subscription_params.dig(:subscription_attributes, :endpoint)
  end

  def find_subscription_to_destroy
    if params[:endpoint].present?
      current_user.notification_subscriptions.find_by(identifier: params[:endpoint]) ||
        current_user.notification_subscriptions.where("subscription_attributes->>'endpoint' = ?", params[:endpoint]).first
    elsif params[:push_token].present?
      current_user.notification_subscriptions.where("subscription_attributes->>'push_token' = ?", params[:push_token]).first
    end
  end

  def find_browser_subscription_by_endpoint(endpoint)
    scope = current_user.notification_subscriptions.where(subscription_type: 'browser_push')
    scope.find_by(identifier: endpoint) ||
      scope.where("subscription_attributes->>'endpoint' = ?", endpoint).first
  end

  def notification_subscription_params
    params.require(:notification_subscription).permit(:subscription_type, subscription_attributes: {})
  end
end

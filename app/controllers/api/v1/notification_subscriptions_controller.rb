class Api::V1::NotificationSubscriptionsController < Api::BaseController
  before_action :set_user

  def create
    notification_subscription = NotificationSubscriptionBuilder.new(user: @user, params: notification_subscription_params).perform

    render json: notification_subscription
  end

  def destroy
    notification_subscription = find_subscription_to_destroy
    notification_subscription&.destroy!
    head :ok
  end

  def test_push
    subscriptions = target_browser_subscriptions
    if subscriptions.empty?
      return render json: { error: I18n.t('errors.notification_subscriptions.not_found',
                                          default: 'No active push subscription found on this device') },
                    status: :unprocessable_entity
    end

    results = Notification::PushTestService.new(
      user: current_user,
      subscription_ids: subscriptions.map(&:id)
    ).perform

    render json: { sent: results.any? { |item| item[:status] == :success }, results: results }
  end

  private

  def set_user
    @user = current_user
  end

  def find_subscription_to_destroy
    if params[:endpoint].present?
      current_user.notification_subscriptions.find_by(identifier: params[:endpoint]) ||
        current_user.notification_subscriptions.where("subscription_attributes->>'endpoint' = ?", params[:endpoint]).first
    elsif params[:push_token].present?
      current_user.notification_subscriptions.where("subscription_attributes->>'push_token' = ?", params[:push_token]).first
    end
  end

  def target_browser_subscriptions
    scope = current_user.notification_subscriptions.where(subscription_type: 'browser_push').order(updated_at: :desc)
    return scope.to_a if params[:endpoint].blank?

    matched = scope.find_by(identifier: params[:endpoint]) ||
              scope.where("subscription_attributes->>'endpoint' = ?", params[:endpoint]).first
    matched ? [matched] : []
  end

  def notification_subscription_params
    params.require(:notification_subscription).permit(:subscription_type, subscription_attributes: {})
  end
end

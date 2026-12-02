class RoomChannel < ApplicationCable::Channel
  def subscribed
    current_user
    current_account
    ensure_stream
    update_subscription
    broadcast_presence
  rescue ActiveRecord::RecordNotFound
    reject
  end

  def update_presence
    return unless active_room_session?

    update_subscription
    broadcast_presence
  end

  private

  def broadcast_presence
    return if @current_account.blank?

    data = { account_id: @current_account.id, users: ::OnlineStatusTracker.get_available_users(@current_account.id) }
    data[:contacts] = ::OnlineStatusTracker.get_available_contacts(@current_account.id) if @current_user.is_a? User
    ActionCable.server.broadcast(pubsub_token, { event: 'presence.update', data: data })
  end

  ACCOUNT_USER_CACHE_TTL = 5.seconds

  def ensure_stream
    if @impersonation_context
      callback = ->(payload) { transmit_support_payload(payload) }
      stream_from pubsub_token, coder: ActiveSupport::JSON, &callback
      stream_from "account_#{@current_account.id}", coder: ActiveSupport::JSON, &callback
      return
    end

    stream_primary_channels
    stream_from @current_user.auth_session_stream_name(auth_client_id) if @current_user.is_a?(User)
  end

  def stream_primary_channels
    if @current_user.is_a?(User)
      callback = ->(payload) { transmit_user_payload(payload) }
      stream_from pubsub_token, coder: ActiveSupport::JSON, &callback
      stream_from "account_#{@current_account.id}", coder: ActiveSupport::JSON, &callback if @current_account.present?
      return
    end

    stream_from pubsub_token
  end

  def transmit_user_payload(payload)
    return unless active_room_session?

    transmit(mask_payload_for_recipient(payload))
  end

  def transmit_support_payload(payload)
    return unless active_room_session?

    event = payload.respond_to?(:with_indifferent_access) ? payload.with_indifferent_access : {}
    data = event[:data]
    return unless data.respond_to?(:[])
    return unless data[:account_id].to_s == @current_account.id.to_s

    transmit(mask_payload_for_recipient(payload, target_account_id: @current_account.id))
  end

  def mask_payload_for_recipient(payload, target_account_id: extract_payload_account_id(payload))
    membership = account_user_for(target_account_id)
    return payload if membership.present? && Contacts::IinPrivacy.can_view_iin?(account_user: membership)

    Contacts::IinPrivacy.mask_realtime_payload(payload, account_user: membership, force_mask: true)
  end

  def extract_payload_account_id(payload)
    return @current_account&.id unless payload.is_a?(Hash)

    data = payload['data'] || payload[:data]
    account_id = data['account_id'] || data[:account_id] if data.is_a?(Hash)
    account_id.presence || @current_account&.id
  end

  def account_user_for(target_account_id)
    return nil if target_account_id.blank? || !@current_user.is_a?(User)

    cache_key = target_account_id.to_i
    now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    @account_user_cache ||= {}
    cached = @account_user_cache[cache_key]
    return cached[:membership] if cached && cached[:expires_at] > now

    membership = AccountUser.includes(:custom_role).find_by(account_id: cache_key, user_id: @current_user.id)
    @account_user_cache[cache_key] = { membership: membership, expires_at: now + ACCOUNT_USER_CACHE_TTL }
    membership
  end

  def refresh_impersonation_context!
    context = SuperAdmin::ImpersonationService.context_for_websocket(
      auth_client_id,
      target_user_id: @current_user.id,
      account_id: params[:account_id],
      pubsub_token: pubsub_token
    )
    return false unless context && context['account_id'].to_s == @current_account&.id.to_s

    @impersonation_context = context
    true
  end

  def active_room_session?
    valid_context = @impersonation_context.nil? || refresh_impersonation_context!
    return true if valid_context && active_multi_device_client?

    stop_all_streams
    reject
    false
  end

  def active_multi_device_client?
    return true unless @current_user.is_a?(User) && @current_user.multi_device_auth_allowed?

    @current_user.class.find_by(id: @current_user.id)&.active_auth_client?(auth_client_id)
  end

  def update_subscription
    return if @current_account.blank?

    ::OnlineStatusTracker.update_presence(@current_account.id, @current_user.class.name, @current_user.id)
  end

  def pubsub_token
    @pubsub_token ||= params[:pubsub_token]
  end

  def auth_client_id
    @auth_client_id ||= params[:auth_client_id].presence
  end

  def current_user
    @current_user ||= if params[:user_id].blank?
                        ContactInbox.find_by!(pubsub_token: pubsub_token).contact
                      else
                        find_authenticated_user!
                      end
  end

  def find_authenticated_user!
    user = User.find(params[:user_id])
    if auth_client_id.to_s.start_with?(SuperAdmin::ImpersonationService::CLIENT_PREFIX)
      @impersonation_context = SuperAdmin::ImpersonationService.context_for_websocket(
        auth_client_id,
        target_user_id: user.id,
        account_id: params[:account_id],
        pubsub_token: pubsub_token
      )
      raise ActiveRecord::RecordNotFound unless @impersonation_context
    else
      user = User.find_by!(pubsub_token: pubsub_token, id: params[:user_id])
    end

    return user if @impersonation_context && !user.multi_device_auth_allowed?

    raise ActiveRecord::RecordNotFound unless user.active_auth_client?(auth_client_id)

    user
  end

  def current_account
    return if current_user.blank?

    @current_account ||= if @current_user.is_a? Contact
                           @current_user.account
                         elsif @impersonation_context
                           Account.find(@impersonation_context['account_id'])
                         else
                           @current_user.accounts.find(params[:account_id])
                         end
  end
end

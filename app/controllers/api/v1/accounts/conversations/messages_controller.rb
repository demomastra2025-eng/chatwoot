class Api::V1::Accounts::Conversations::MessagesController < Api::V1::Accounts::Conversations::BaseController
  def enrich_media
    @message = Messages::EnrichHistoryMediaService.new(message: message).perform
    render 'api/v1/accounts/conversations/messages/update'
  rescue MutexApplicationJob::LockAcquisitionError
    render json: { error: 'history_media_busy' }, status: :conflict
  rescue Messages::EnrichHistoryMediaService::Error, TelegramPersonal::GatewayClient::GatewayError, ActiveRecord::RecordInvalid,
         WhatsappWeb::Providers::EvolutionService::RequestError
    render json: { error: 'history_media_unavailable' }, status: :unprocessable_content
  end

  def index
    return render_handoff_snapshot if params.key?(:handoff_generation)

    @messages = message_finder.perform
    @has_more_before = message_finder.has_more_before
    @has_more_after = message_finder.has_more_after
    @first_unread_message_id = first_unread_message_id if first_unread_cursor_requested?
  end

  def search
    result = Messages::InChatSearchService.new(
      messages_scope: message_finder.searchable_scope,
      query: params[:q],
      limit: params[:limit]
    ).perform
    render json: result
  end

  def create
    user = Current.user || @resource
    key = request.headers['Idempotency-Key']
    @message = key.nil? ? build_message(user, params) : create_idempotent_reply(user, key)
  rescue StandardError => e
    render_could_not_create_error(e.message)
  end

  def update
    if content_update_requested?
      update_message_content
    elsif status_update_requested?
      ensure_api_inbox!
      return if performed?

      Messages::StatusUpdateService.new(message, permitted_params[:status], permitted_params[:external_error]).perform
      @message = message
    else
      render json: { error: 'No supported message update params were provided' }, status: :unprocessable_content
    end
  end

  def destroy
    @message = Messages::DeleteService.new(message: message).perform
  rescue Messages::DeleteService::Error => e
    render_could_not_create_error(e.message)
  end

  def retry
    return if message.blank?

    retried = Reminders::AppointmentProviderGuard.prepare_current_delivery(message) { reset_message_for_retry }
    return render_could_not_create_error(retry_error) unless retried

    ::SendReplyJob.perform_later(message.id)
  rescue StandardError => e
    render_could_not_create_error(e.message)
  end

  def translate
    return head :ok if already_translated_content_available?

    translated_content = Integrations::GoogleTranslate::ProcessorService.new(
      message: message,
      target_language: permitted_params[:target_language]
    ).perform

    if translated_content.present?
      translations = {}
      translations[permitted_params[:target_language]] = translated_content
      translations = message.translations.merge!(translations) if message.translations.present?
      message.update!(translations: translations)
    end

    render json: { content: translated_content }
  end

  def react
    @message = Messages::ReactionService.new(
      message: message,
      user: Current.user || @resource,
      emoji: permitted_params[:emoji]
    ).perform
  rescue Messages::ReactionService::Error => e
    render_could_not_create_error(e.message)
  end

  private

  def retry_error
    return I18n.t('errors.messages.retry_provider_accepted') if message.source_id.present?

    message.external_error
  end

  def reset_message_for_retry
    message.with_lock do
      # Resetting an accepted message would only hide its failure.
      next false if message.source_id.present?

      Messages::StatusUpdateService.new(message, 'sent').perform
      message.update!(content_attributes: message.content_attributes.to_h.except('external_error'))
    end
  end

  def create_idempotent_reply(user, key)
    unless key.match?(/\A[\w:-]{1,128}\z/) && params[:message_type].in?([nil, 'outgoing']) && !ActiveModel::Type::Boolean.new.cast(params[:private])
      raise ArgumentError, 'Idempotency-Key is only supported for public outgoing messages and must be 1–128 characters'
    end

    echo_id = "rest-reply:#{Digest::SHA256.hexdigest(key)}"
    reply = @conversation.with_lock do
      @conversation.messages.outgoing.where(account_id: @conversation.account_id, sender: user, private: false)
                   .find_by("messages.additional_attributes ->> 'echo_id' = ?", echo_id) ||
        build_message(user, params.merge(echo_id: echo_id), track_reply_enqueue: true)
    end
    reply.enqueue_pending_reply!
    reply
  end

  def build_message(user, message_params, track_reply_enqueue: false)
    Messages::MessageBuilder.new(
      user,
      @conversation,
      message_params,
      track_reply_enqueue: track_reply_enqueue
    ).perform
  end

  def render_handoff_snapshot
    generation = params[:handoff_generation].to_s.to_i
    after_id = params[:after].to_s.to_i
    message_id = params[:handoff_message_id].to_s.to_i
    render json: Conversations::BotHandoff.new(@conversation).snapshot(generation, after_id: after_id, message_id: message_id)
  end

  def message
    @message ||= @conversation.messages.find(permitted_params[:id])
  end

  def message_finder
    @message_finder ||= MessageFinder.new(@conversation, params)
  end

  def first_unread_message_id
    @conversation.unread_messages_for(Current.user)
                 .where(account_id: @conversation.account_id, private: false)
                 .incoming
                 .reorder(:created_at, :id)
                 .limit(1)
                 .pick(:id)
  end

  def first_unread_cursor_requested?
    params[:after].blank? && params[:before].blank? && params[:around].blank?
  end

  def permitted_params
    params.permit(:id, :target_language, :status, :external_error, :content, :emoji)
  end

  def already_translated_content_available?
    message.translations.present? && message.translations[permitted_params[:target_language]].present?
  end

  def content_update_requested?
    params.key?(:content)
  end

  def status_update_requested?
    permitted_params[:status].present? || permitted_params[:external_error].present?
  end

  def update_message_content
    @message = Messages::UpdateContentService.new(
      message: message,
      content: permitted_params[:content]
    ).perform
  rescue Messages::UpdateContentService::Error => e
    render_could_not_create_error(e.message)
  end

  def ensure_api_inbox!
    return if @conversation.inbox.api?

    render json: { error: 'Message status update is only allowed for API inboxes' }, status: :forbidden
  end
end

class Api::V1::Accounts::EmailChannelsController < Api::V1::Accounts::BaseController
  EMAIL_MANUAL_SYNC_COOLDOWN_SECONDS = 10

  before_action :fetch_inbox
  before_action :authorize_sync_emails
  before_action :render_pending_deletion_response

  def sync_emails
    return render_imap_sync_unavailable unless email_imap_sync_available?
    return render_imap_sync_reauthorization_required if @inbox.channel.reauthorization_required?
    return render json: { status: 'already_running', inbox_id: @inbox.id }, status: :ok if imap_sync_already_running?

    rate_limit_key = format(Redis::Alfred::EMAIL_MANUAL_SYNC_RATE_LIMIT, inbox_id: @inbox.id)
    unless Redis::Alfred.set(rate_limit_key, Time.current.to_i.to_s, nx: true, ex: EMAIL_MANUAL_SYNC_COOLDOWN_SECONDS)
      retry_after = [Redis::Alfred.ttl(rate_limit_key).to_i, 1].max
      render json: { status: 'rate_limited', retry_after: retry_after, inbox_id: @inbox.id }, status: :too_many_requests
      return
    end

    Inboxes::FetchImapEmailsJob.perform_later(@inbox.channel)
    render json: { status: 'queued', inbox_id: @inbox.id, cooldown_seconds: EMAIL_MANUAL_SYNC_COOLDOWN_SECONDS }, status: :accepted
  end

  private

  def fetch_inbox
    @inbox = Current.account.inboxes.find(params[:id])
  end

  def authorize_sync_emails
    authorize @inbox, :sync_emails?
  end

  def render_pending_deletion_response
    return unless @inbox.deleting?

    render json: {
      status: 'pending_deletion',
      error: I18n.t('errors.inboxes.imap.pending_deletion')
    }, status: :unprocessable_content
  end

  def email_imap_sync_available?
    @inbox.email? && @inbox.channel&.imap_enabled?
  end

  def imap_sync_already_running?
    lock_key = format(Redis::Alfred::EMAIL_MESSAGE_MUTEX, inbox_id: @inbox.id)
    Redis::LockManager.new.locked?(lock_key)
  end

  def render_imap_sync_unavailable
    render json: { error: I18n.t('errors.inboxes.imap.not_enabled') }, status: :unprocessable_content
  end

  def render_imap_sync_reauthorization_required
    render json: {
      status: 'reauthorization_required',
      error: I18n.t('errors.inboxes.imap.reauthorization_required')
    }, status: :unprocessable_content
  end
end

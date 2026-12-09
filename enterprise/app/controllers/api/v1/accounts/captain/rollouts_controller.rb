# frozen_string_literal: true

class Api::V1::Accounts::Captain::RolloutsController < Api::V1::Accounts::BaseController
  before_action :set_assistant, except: [:workspace_summary]
  before_action :check_admin_authorization?, only: [:advance, :resolve]

  def show
    render json: service.summary
  end

  def workspace_summary
    platform = Captain::PromptInspectorAccess.allowed?(user: Current.user, impersonation: @super_admin_impersonation)
    render json: Captain::WorkspaceSummary.new(Current.account, platform: platform).value
  end

  def advance
    render json: service.advance!
  rescue Captain::RolloutService::NotReady => e
    render json: { error: e.message }, status: :unprocessable_entity
  end

  def resolve
    evidence = Captain::RolloutEvidence.find_by!(id: params[:evidence_id], account_id: Current.account.id,
                                                 assistant_id: @assistant.id, kind: 'critical')
    service.resolve!(evidence, actor: Current.user, reason: params[:reason].to_s)
    render json: service.summary
  rescue ArgumentError => e
    render json: { error: e.message }, status: :unprocessable_entity
  end

  def pause
    conversation = Current.account.conversations.find_by!(display_id: params[:conversation_id]) if params[:conversation_id].present?
    if conversation
      authorize conversation, :show?
    else
      authorize_global_pause!
    end
    render json: service.pause!(reason: conversation ? 'critical_feedback' : 'manager_pause', actor: Current.user, conversation_id: conversation&.id)
  end

  def feedback
    conversation = Current.account.conversations.find_by!(display_id: params[:conversation_id])
    authorize conversation, :show?
    message = feedback_message(conversation)
    return head :unprocessable_entity unless message

    kind = params[:kind].to_s
    return head :unprocessable_entity unless %w[exemplar error critical].include?(kind)

    record_feedback(conversation, message, kind)
    render json: service.summary
  rescue ActiveRecord::RecordInvalid
    head :unprocessable_entity
  end

  private

  def record_feedback(conversation, message, kind)
    service.record!(conversation: conversation, message: message, actor: Current.user, kind: kind,
                    category: params[:category], correction: params[:correction], source_key: "feedback:#{message.id}:#{kind}")
  end

  def feedback_message(conversation)
    message = conversation.messages.find(params[:message_id])
    message if message.sender_type == 'Captain::Assistant' && message.sender_id == @assistant.id
  end

  def set_assistant
    @assistant = Current.account.captain_assistants.find(params[:assistant_id])
  end

  def authorize_global_pause!
    return if Current.account_user&.administrator?
    return if Current.user.inbox_members.joins(:inbox).exists?(inboxes: { account_id: Current.account.id })

    raise Pundit::NotAuthorizedError
  end

  def service
    @service ||= Captain::RolloutService.new(@assistant)
  end
end

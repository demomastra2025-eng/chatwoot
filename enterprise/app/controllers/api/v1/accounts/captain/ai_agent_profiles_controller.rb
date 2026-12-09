# frozen_string_literal: true

# The clinic administrator's controls of the workspace's one AI agent: its name, its picture and
# the one switch of all internal roles. Every action answers with the workspace summary, so the
# screen re-renders from one shape.
class Api::V1::Accounts::Captain::AiAgentProfilesController < Api::V1::Accounts::BaseController
  before_action :check_admin_authorization?

  def update
    attributes = params[:ai_agent_profile]
    name = attributes[:display_name] if attributes.is_a?(ActionController::Parameters)
    profile.update!(display_name: name)
    render json: summary.value
  rescue Captain::AiAgentProfile::Invalid => e
    render json: { error: e.code }, status: :unprocessable_entity
  end

  def avatar
    if request.patch?
      profile.attach_avatar!(params[:avatar])
    elsif request.delete?
      profile.purge_avatar!
    end
    render json: summary.value
  rescue Captain::AiAgentProfile::Invalid => e
    render json: { error: e.code }, status: :unprocessable_entity
  end

  def toggle
    active = params[:active]
    return render json: { error: 'active_required' }, status: :unprocessable_entity unless [true, false].include?(active)

    render json: summary.set_active!(active, actor_user_id: Current.user.id)
  end

  private

  def profile
    @profile ||= Captain::AiAgentProfile.new(Current.account)
  end

  def summary
    @summary ||= Captain::WorkspaceSummary.new(Current.account, platform: platform_access?)
  end

  def platform_access?
    Captain::PromptInspectorAccess.allowed?(user: Current.user, impersonation: @super_admin_impersonation)
  end
end

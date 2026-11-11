class Captain::McpServerPolicy < ApplicationPolicy
  def index?
    Captain::PromptInspectorAccess.allowed?(user: user, impersonation: user_context[:super_admin_impersonation])
  end

  alias show? index?

  alias create? index?

  alias update? index?

  alias test? index?

  alias surface? index?

  alias read_resource? index?

  alias fetch_resource_template? index?

  alias fetch_prompt? index?

  alias task_get? index?

  alias task_result? index?

  alias task_cancel? index?

  alias oauth_start? index?

  alias oauth_disconnect? index?

  alias destroy? index?
end

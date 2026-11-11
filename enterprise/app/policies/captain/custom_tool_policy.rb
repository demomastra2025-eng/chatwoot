class Captain::CustomToolPolicy < ApplicationPolicy
  def index?
    Captain::PromptInspectorAccess.allowed?(user: user, impersonation: user_context[:super_admin_impersonation])
  end

  alias show? index?
  alias create? index?
  alias update? index?
  alias test? index?
  alias destroy? index?
end

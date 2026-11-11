class Captain::AssistantPolicy < ApplicationPolicy
  def index?
    true
  end

  def show?
    true
  end

  def tools?
    voice_preview?
  end

  def context_fields?
    update?
  end

  def create?
    @account_user.administrator?
  end

  def update?
    @account_user.administrator?
  end

  def avatar?
    update?
  end

  def destroy?
    @account_user.administrator?
  end

  def playground?
    true
  end

  # Compiled prompts belong to the platform team, including verified impersonation.
  def prompt_preview?
    voice_preview?
  end

  def voice_preview?
    Captain::PromptInspectorAccess.allowed?(user: user, impersonation: user_context[:super_admin_impersonation])
  end

  def preview?
    update?
  end

  def resync?
    update?
  end

  def refresh_changed_only?
    update?
  end

  def retry_failed?
    update?
  end

  def source_text?
    show?
  end
end

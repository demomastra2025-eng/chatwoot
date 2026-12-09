class Api::V1::Accounts::AuditLogsController < Api::V1::Accounts::EnterpriseAccountsController
  before_action :check_admin_authorization?
  before_action :fetch_audit

  RESULTS_PER_PAGE = 25
  ALLOWED_ACTION_TYPES = %w[create update destroy sign_in sign_out].freeze
  ALLOWED_AUDITABLE_TYPES = %w[
    Account AccountUser AutomationRule Conversation Inbox InboxMember Macro Team TeamMember User Webhook
  ].freeze

  def show
    @audit_logs = @audit_logs.page(params[:page]).per(RESULTS_PER_PAGE)
    @current_page = @audit_logs.current_page
    @total_entries = @audit_logs.total_count
    @per_page = RESULTS_PER_PAGE
  end

  private

  def fetch_audit
    unless audit_logs_enabled?
      @audit_logs = Current.account.associated_audits.none
      Rails.logger.warn("Audit logs are disabled for account #{Current.account.id}")
      return
    end

    scope = Current.account.associated_audits.order(created_at: :desc)
    scope = apply_date_filters(scope)
    scope = apply_action_filter(scope)
    scope = apply_auditable_type_filter(scope)
    @audit_logs = apply_search_filter(scope)
  end

  def apply_date_filters(scope)
    from_time = parse_date_boundary(params[:from], boundary: :start)
    to_time = parse_date_boundary(params[:to], boundary: :end)
    scope = scope.where(created_at: from_time..) if from_time
    scope = scope.where(created_at: ..to_time) if to_time
    scope
  end

  def parse_date_boundary(raw_value, boundary:)
    value = raw_value.to_s.strip
    return if value.blank?

    if value.match?(/\A\d{4}-\d{2}-\d{2}\z/)
      date = Date.iso8601(value)
      return boundary == :start ? date.beginning_of_day : date.end_of_day
    end

    Time.zone.parse(value)
  rescue ArgumentError
    nil
  end

  def apply_action_filter(scope)
    action_type = params[:action_type].to_s.strip
    return scope unless ALLOWED_ACTION_TYPES.include?(action_type)

    scope.where(action: action_type)
  end

  def apply_auditable_type_filter(scope)
    auditable_type = params[:auditable_type].to_s.strip
    return scope unless ALLOWED_AUDITABLE_TYPES.include?(auditable_type)

    scope.where(auditable_type: auditable_type)
  end

  def apply_search_filter(scope)
    query = params[:q].to_s.strip
    return scope if query.blank?

    pattern = "%#{ActiveRecord::Base.sanitize_sql_like(query)}%"
    matching_user_ids = Current.account.users.where('users.name ILIKE :q OR users.email ILIKE :q', q: pattern).select(:id)

    scope.where(
      'audits.username ILIKE :q OR audits.remote_address ILIKE :q OR audits.auditable_type ILIKE :q ' \
      'OR audits.action ILIKE :q OR audits.comment ILIKE :q OR audits.user_id IN (:user_ids)',
      q: pattern,
      user_ids: matching_user_ids
    )
  end

  def audit_logs_enabled?
    Current.account.feature_enabled?(:audit_logs)
  end
end

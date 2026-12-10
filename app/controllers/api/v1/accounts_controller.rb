class Api::V1::AccountsController < Api::BaseController
  # Company-wide left sidebar: hidden sections, their order and the pipeline
  # shown inside Conversations. Administrators set them for every employee.
  DASHBOARD_NAVIGATION_SETTINGS_PARAMS = [
    :dashboard_sidebar_hidden_items_version,
    { dashboard_sidebar_hidden_items: [] },
    { dashboard_sidebar_item_order: [] },
    {
      dashboard_conversation_sidebar_pipeline_visibility: [
        :configured,
        { pipelines: [:id, :enabled, { hidden_stage_ids: [] }] }
      ]
    }
  ].freeze

  include AuthHelper
  include CacheKeysHelper

  skip_before_action :authenticate_user!, :set_current_user, :handle_with_exception,
                     only: [:create], raise: false
  before_action :check_signup_enabled, only: [:create]
  before_action :ensure_account_name, only: [:create]
  before_action :validate_captcha, only: [:create]
  before_action :fetch_account, except: [:create]
  before_action :check_authorization, except: [:create]

  rescue_from CustomExceptions::Account::InvalidEmail,
              CustomExceptions::Account::InvalidParams,
              CustomExceptions::Account::UserExists,
              CustomExceptions::Account::UserErrors,
              with: :render_error_response

  def show
    @latest_chatwoot_version = ::Redis::Alfred.get(::Redis::Alfred::LATEST_CHATWOOT_VERSION)
    render 'api/v1/accounts/show', format: :json
  end

  def create
    @user, @account = AccountBuilder.new(
      account_name: account_params[:account_name],
      contact_phone: account_params[:contact_phone],
      company_size: account_params[:company_size],
      industry: account_params[:industry],
      industry_other: account_params[:industry_other],
      user_full_name: account_params[:user_full_name],
      email: account_params[:email],
      user_password: account_params[:password],
      locale: account_params[:locale],
      user: current_user
    ).perform
    if @user
      send_auth_headers(@user)
      render 'api/v1/accounts/create', format: :json, locals: { resource: @user }
    else
      render_error_response(CustomExceptions::Account::SignupFailed.new({}))
    end
  end

  def cache_keys
    expires_in 10.seconds, public: false, stale_while_revalidate: 5.minutes
    render json: { cache_keys: cache_keys_for_account }, status: :ok
  end

  def update
    @account.with_lock('FOR NO KEY UPDATE') do
      permitted_settings = settings_params
      validate_conversation_assignment_policy!(permitted_settings)

      @account.assign_attributes(account_params.slice(:name, :locale, :logo))
      @account.custom_attributes.merge!(custom_attributes_params)
      @account.settings.merge!(permitted_settings)
      @account.custom_attributes['onboarding_step'] = 'invite_team' if @account.custom_attributes['onboarding_step'] == 'account_update'
      @account.save!
    end
  end

  def logo
    @account.logo.purge if @account.logo.attached?
    @account.reload
    render 'api/v1/accounts/show', format: :json
  end

  def update_active_at
    @current_account_user.active_at = Time.now.utc
    @current_account_user.save!
    head :ok
  end

  private

  def ensure_account_name
    # ensure that account_name and user_full_name is present
    # this is becuase the account builder and the models validations are not triggered
    # this change is to align the behaviour with the v2 accounts controller
    # since these values are not required directly there
    return if account_params[:account_name].present?

    raise CustomExceptions::Account::InvalidParams.new({})
  end

  def cache_keys_for_account
    {
      label: fetch_value_for_key(params[:id], Label.name.underscore),
      inbox: fetch_value_for_key(params[:id], Inbox.name.underscore),
      'crm/stage': fetch_value_for_key(params[:id], Crm::Stage.name.underscore)
    }
  end

  def fetch_account
    @account = current_user.accounts.find(params[:id])
    @current_account_user = @account.account_users.find_by(user_id: current_user.id)
  end

  def account_params
    params.permit(:account_name, :contact_phone, :company_size, :industry, :industry_other,
                  :email, :name, :password, :locale, :user_full_name, :logo)
  end

  def custom_attributes_params
    params.permit(:industry, :company_size, :timezone)
  end

  def settings_params
    permitted = params.permit(*permitted_settings_attributes)
    if params.key?(:client_languages)
      raw_languages = permitted[:client_languages].presence || params[:client_languages]
      permitted[:client_languages] = Whatsapp::SupportedLanguages.normalize_list(raw_languages)
    end
    if permitted.key?(:bilingual_templates_enabled)
      permitted[:bilingual_templates_enabled] =
        ActiveModel::Type::Boolean.new.cast(permitted[:bilingual_templates_enabled]) == true
    end
    return permitted unless permitted.key?(:conversation_assignment_policy_id)

    value = permitted[:conversation_assignment_policy_id]
    permitted[:conversation_assignment_policy_id] = value.present? ? Integer(value) : nil
    permitted
  rescue ArgumentError, TypeError
    raise ActionController::BadRequest, 'Invalid conversation assignment policy'
  end

  def validate_conversation_assignment_policy!(permitted_settings)
    policy_id = permitted_settings[:conversation_assignment_policy_id]
    return if policy_id.blank?

    @account.assignment_policies.where(enabled: true).find(policy_id)
  end

  def permitted_settings_attributes
    [
      :auto_resolve_after,
      :auto_resolve_message,
      :auto_resolve_ignore_waiting,
      :audio_transcriptions,
      :call_transcriptions,
      :auto_resolve_label,
      :scheduling_contact_required,
      :scheduling_company_enabled,
      :bilingual_templates_enabled,
      { client_languages: [] },
      :workspace_timezone,
      { workspace_greeting: [:enabled, :message, { excluded_inbox_ids: [] }] },
      { workspace_out_of_office: %i[enabled message break_enabled break_message] },
      { workspace_working_hours: %i[day_of_week closed_all_day open_all_day open_hour open_minutes close_hour close_minutes] },
      { workspace_breaks: [:title, :start_time, :end_time, { days: [] }] },
      { workspace_days_off: %i[date title recurring_yearly] },
      :conversation_assignment_policy_id,
      :conversation_auto_assignment_enabled,
      :conversation_assign_on_first_reply_enabled,
      :conversation_assign_on_note_or_resolve_enabled,
      *DASHBOARD_NAVIGATION_SETTINGS_PARAMS
    ]
  end

  def check_signup_enabled
    raise ActionController::RoutingError, 'Not Found' unless GlobalConfigService.account_signup_enabled?
  end

  def validate_captcha
    raise ActionController::InvalidAuthenticityToken, 'Invalid Captcha' unless ChatwootCaptcha.new(params[:h_captcha_client_response]).valid?
  end

  def pundit_user
    {
      user: current_user,
      account: @account,
      account_user: @current_account_user
    }
  end
end

Api::V1::AccountsController.prepend_mod_with('Api::V1::AccountsSettings')

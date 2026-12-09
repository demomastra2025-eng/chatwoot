class Api::V1::Accounts::AutomationRulesController < Api::V1::Accounts::BaseController
  include AttachmentConcern

  before_action :check_authorization
  before_action :fetch_automation_rule, only: [:show, :update, :destroy, :clone, :adopt_calendar_notification]

  def index
    @automation_rules = Current.account.automation_rules
  end

  def show; end

  def create
    blobs, actions, error = validate_and_prepare_attachments(params[:actions])
    return render_could_not_create_error(error) if error

    build_automation_rule_for_create(actions)
    return render_automation_rule_validation_error(@automation_rule) unless @automation_rule.valid?

    persist_rule_with_blobs!(blobs)
  rescue ActiveRecord::RecordInvalid => e
    render_automation_rule_validation_error(e.record)
  end

  def update
    blobs, actions, error = validate_and_prepare_attachments(params[:actions], @automation_rule)
    return render_could_not_create_error(error) if error

    assign_automation_rule_updates(actions)
    return render_automation_rule_validation_error(@automation_rule) unless @automation_rule.valid?

    persist_rule_with_blobs!(blobs)
  rescue StandardError => e
    Rails.logger.error e
    render_automation_rule_validation_error(@automation_rule)
  end

  def destroy
    @automation_rule.destroy!
    head :ok
  end

  def clone
    automation_rule = @automation_rule
    new_rule = automation_rule.dup
    new_rule.save!
    @automation_rule = new_rule
  end

  def adopt_calendar_notification
    result = AutomationRules::CalendarNotificationAdoption.new(@automation_rule).perform
    return render json: { errors: result.errors }, status: :unprocessable_content unless result.success?

    render json: { id: @automation_rule.id, calendar_managed: true }
  end

  # Contacts for the "Contact" condition: a page found by text (q, page) or the contacts behind saved ids (ids).
  def contact_options
    render json: AutomationRules::ContactOptionsService.new(
      account: Current.account, query: params[:q], ids: contact_option_ids, page: params[:page]
    ).perform
  end

  private

  def build_automation_rule_for_create(actions)
    @automation_rule = Current.account.automation_rules.new(automation_rules_permit)
    @automation_rule.actions = actions
    apply_min_minutes_before_appointment
    @automation_rule.conditions = params[:conditions]
    @automation_rule.calendar_managed =
      boolean_param?(:calendar_managed) || calendar_context_touch_rule?(actions)
  end

  def assign_automation_rule_updates(actions)
    @automation_rule.assign_attributes(automation_rules_permit)
    @automation_rule.actions = actions if params[:actions]
    apply_min_minutes_before_appointment
    @automation_rule.conditions = params[:conditions] if params[:conditions]
    if boolean_param?(:calendar_managed)
      @automation_rule.calendar_managed = true
    elsif @automation_rule.calendar_managed? && !calendar_managed_compatible_rule?
      @automation_rule.calendar_managed = false
    end
  end

  def persist_rule_with_blobs!(blobs)
    ActiveRecord::Base.transaction do
      @automation_rule.save!
      attach_blobs!(@automation_rule, blobs)
    end
  end

  def calendar_context_touch_rule?(action_list)
    boolean_param?(:calendar_context) &&
      @automation_rule.appointment_event? &&
      Array(action_list).any? { |action| action.to_h['action_name'] == 'create_touch' }
  end

  def boolean_param?(key)
    ActiveModel::Type::Boolean.new.cast(params[key]) == true
  end

  def calendar_managed_compatible_rule?
    @automation_rule.appointment_event? &&
      Array(@automation_rule.actions).any? { |action| action.to_h['action_name'] == 'create_touch' }
  end

  def apply_min_minutes_before_appointment
    return unless params.key?(:min_minutes_before_appointment)

    @automation_rule.min_minutes_before_appointment = params[:min_minutes_before_appointment]
  end

  def automation_rules_permit
    params.permit(
      :name, :description, :event_name, :active, :min_minutes_before_appointment,
      conditions: [:attribute_key, :filter_operator, :query_operator, :custom_attribute_type, { values: [] }],
      actions: [:action_id, :action_name, { action_params: [] }]
    )
  end

  def contact_option_ids
    Array.wrap(params[:ids]).flat_map { |value| value.is_a?(String) ? value.split(',') : value }
  end

  def fetch_automation_rule
    @automation_rule = Current.account.automation_rules.find(params[:id] || params[:automation_rule_id])
  end

  def render_automation_rule_validation_error(automation_rule)
    render json: {
      error: automation_rule.errors.messages,
      error_code: 'AUTOMATION_RULE_VALIDATION_FAILED',
      message: 'Automation rule validation failed',
      errors: automation_rule_validation_errors(automation_rule)
    }, status: :unprocessable_content
  end

  def automation_rule_validation_errors(automation_rule)
    automation_rule.errors.map do |error|
      {
        field: error.attribute.to_s,
        path: error.options[:path],
        code: (error.options[:code] || error.type).to_s.upcase,
        message: error.message
      }.compact
    end
  end
end

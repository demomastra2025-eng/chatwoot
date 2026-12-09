class Api::V1::Accounts::InboxWhatsappTemplatesController < Api::V1::Accounts::BaseController
  TEMPLATE_FIELDS = %i[
    id name display_name display_name_only language category
    add_security_recommendation code_expiration_minutes
    header_type header_text body_text footer_text sample_media_url sample_media_blob_id
  ].freeze
  BUTTON_FIELDS = %i[type text url example phone_number flow_id flow_action navigate_screen].freeze
  CAROUSEL_CARD_FIELDS = [
    :header_type,
    :sample_media_url,
    :sample_media_blob_id,
    :body_text,
    { body_examples: {} },
    { buttons: %i[type text url example phone_number] }
  ].freeze

  before_action :fetch_inbox
  before_action :validate_whatsapp_cloud_channel
  before_action :prevent_csat_template_deletion!, only: [:destroy]
  before_action :prevent_csat_template_meta_edit!, only: [:update]

  def create
    result = template_management_service.create_template(template_params.to_h)
    return render_failure(result) unless result[:success]

    @inbox.reload
    render 'api/v1/accounts/inboxes/show', status: :created
  rescue ActionController::ParameterMissing
    render json: { error: 'Template parameters are required' }, status: :unprocessable_content
  end

  def update
    result = template_management_service.update_template(params[:template_name], template_params.to_h)
    return render_failure(result) unless result[:success]

    @inbox.reload
    render 'api/v1/accounts/inboxes/show', status: :ok
  rescue ActionController::ParameterMissing
    render json: { error: 'Template parameters are required' }, status: :unprocessable_content
  end

  def destroy
    result = template_management_service.delete_template(params[:template_name])
    return render_failure(result) unless result[:success]

    @inbox.reload
    render 'api/v1/accounts/inboxes/show', status: :ok
  end

  def visibility
    unless params.key?(:visible_in_conversation_picker)
      return render json: { error: 'Template visibility is required' }, status: :unprocessable_content
    end

    updated = @inbox.channel.update_template_picker_visibility!(
      params[:template_name],
      visible: ActiveModel::Type::Boolean.new.cast(params[:visible_in_conversation_picker])
    )
    return render json: { error: 'WhatsApp template not found' }, status: :not_found unless updated

    @inbox.reload
    render 'api/v1/accounts/inboxes/show', status: :ok
  end

  private

  def fetch_inbox
    @inbox = Current.account.inboxes.find(params[:inbox_id])
    authorize @inbox, :whatsapp_templates?
  end

  def validate_whatsapp_cloud_channel
    return if @inbox.whatsapp? && @inbox.channel.provider == 'whatsapp_cloud'

    render json: { error: 'WhatsApp template management is only available for WhatsApp Cloud channels' }, status: :bad_request
  end

  def prevent_csat_template_deletion!
    return unless csat_managed_template?

    render json: { error: 'CSAT-managed templates cannot be deleted from the template library' }, status: :unprocessable_content
  end

  def prevent_csat_template_meta_edit!
    return unless csat_managed_template?
    return if display_name_only_update?

    render json: { error: 'CSAT-managed templates cannot be edited from the template library' }, status: :unprocessable_content
  end

  def csat_managed_template?
    params[:template_name] == @inbox.csat_config&.dig('template', 'name')
  end

  def display_name_only_update?
    raw = params[:template]
    return false unless raw.is_a?(ActionController::Parameters) || raw.is_a?(Hash)

    permitted = raw.to_unsafe_h.with_indifferent_access
    return true if ActiveModel::Type::Boolean.new.cast(permitted[:display_name_only]) == true

    permitted.key?(:display_name) && Whatsapp::TemplateManagementService::META_EDIT_KEYS.none? { |key| permitted.key?(key) }
  end

  def render_failure(result)
    status = result[:status] || :unprocessable_content
    safe_result = Meta::CredentialDataSanitizer.sanitize(
      result.slice(:error, :details),
      secrets: Meta::CredentialDataSanitizer.channel_secrets(@inbox.channel)
    )
    render json: {
      error: safe_result[:error],
      details: safe_result[:details]
    }, status: status
  end

  def template_management_service
    @template_management_service ||= Whatsapp::TemplateManagementService.new(whatsapp_channel: @inbox.channel)
  end

  def template_params
    params.require(:template).permit(
      *TEMPLATE_FIELDS,
      body_examples: {},
      header_examples: {},
      buttons: BUTTON_FIELDS,
      carousel_cards: CAROUSEL_CARD_FIELDS
    )
  end
end

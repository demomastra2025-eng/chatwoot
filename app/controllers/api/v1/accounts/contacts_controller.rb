class Api::V1::Accounts::ContactsController < Api::V1::Accounts::BaseController
  include Sift
  rescue_from ::Crm::Error, ::Scheduling::Error, with: :render_crm_error
  sort_on :email, type: :string
  sort_on :name, internal_name: :order_on_name, type: :scope, scope_params: [:direction]
  sort_on :phone_number, type: :string
  sort_on :last_activity_at, internal_name: :order_on_last_activity_at, type: :scope, scope_params: [:direction]
  sort_on :created_at, internal_name: :order_on_created_at, type: :scope, scope_params: [:direction]
  sort_on :company, internal_name: :order_on_company_name, type: :scope, scope_params: [:direction]
  sort_on :city, internal_name: :order_on_city, type: :scope, scope_params: [:direction]
  sort_on :country, internal_name: :order_on_country_name, type: :scope, scope_params: [:direction]

  RESULTS_PER_PAGE = 15

  skip_before_action :authenticate_access_token!, :validate_bot_access_token!,
                     :authenticate_user!, :ensure_active_auth_session!,
                     :enforce_super_admin_impersonation_scope!, :mark_interactive_ui_request,
                     only: [:download_export], raise: false
  before_action :authenticate_export_download_request!, only: [:download_export]
  before_action :check_authorization, unless: :signed_export_download_request?
  before_action :set_current_page, only: [:index, :active, :search, :filter]
  before_action :fetch_contact, only: [:show, :update, :destroy, :avatar, :contactable_inboxes, :destroy_custom_attributes]
  before_action :set_include_contact_inboxes, only: [:index, :active, :search, :filter, :show, :update]
  around_action :with_contact_actor, only: [:create, :update, :destroy_custom_attributes]

  def index
    @contacts = fetch_contacts(resolved_contacts)
    @contacts_count = @contacts.total_count
    @contact_channels_by_contact_id = load_contact_channels(@contacts)
  end

  def search
    render json: { error: 'Specify search string with parameter q' }, status: :unprocessable_content if params[:q].blank? && return

    # The text in the name, e-mail, phone or identifier as before, plus a phone number typed in any format (found by its
    # digits) and "е"/"ё" interchangeable in names; see Search::ContactQuery.
    contacts = if !Contacts::IinPrivacy.can_view_iin? && Contacts::IinPrivacy.iin_search_query?(params[:q])
                 Current.account.contacts.none
               else
                 Search::ContactQuery.new(params[:q], identifier_case_sensitive: true).apply(Current.account.contacts)
               end
    @contacts = fetch_contacts_with_has_more(contacts)
    @contact_channels_by_contact_id = load_contact_channels(@contacts)
  end

  def import
    render json: { error: I18n.t('errors.contacts.import.failed') }, status: :unprocessable_content and return if params[:import_file].blank?
    unless storage_limit_available?(params[:import_file].size)
      return render_payment_required(AccountLimits::StorageUsageService::LIMIT_EXCEEDED_MESSAGE)
    end

    ActiveRecord::Base.transaction do
      import = Current.account.data_imports.create!(data_type: 'contacts')
      import.import_file.attach(params[:import_file])
    end

    head :ok
  end

  def export
    column_names = params['column_names']
    filter_params = { :payload => params.permit!['payload'], :label => params.permit!['label'] }
    Account::ContactsExportJob.perform_later(Current.account.id, Current.user.id, column_names, filter_params)
    head :ok, message: I18n.t('errors.contacts.export.success')
  end

  def download_export
    return head(:not_found) unless Current.account.contacts_export.attached?

    blob = Current.account.contacts_export.blob
    actor_user_id = authorize_contacts_export_download!(blob)
    return if performed?

    response.headers['Cache-Control'] = 'private, no-store'
    Rails.logger.info(
      "SECURITY_AUDIT event=contacts_export_download account_id=#{Current.account.id} " \
      "user_id=#{actor_user_id} blob_id=#{blob.id} ip=#{request.remote_ip}"
    )
    send_data(
      Current.account.contacts_export.download,
      filename: blob.filename.to_s,
      type: 'text/csv; charset=utf-8',
      disposition: 'attachment'
    )
  end

  # returns online contacts
  def active
    contacts = Current.account.contacts.where(id: ::OnlineStatusTracker
                  .get_available_contact_ids(Current.account.id))
    @contacts = fetch_contacts(contacts)
    @contacts_count = @contacts.total_count
    @contact_channels_by_contact_id = load_contact_channels(@contacts)
  end

  def show
    @contact_channels_by_contact_id = load_contact_channels([@contact])
  end

  def filter
    result = ::Contacts::FilterService.new(Current.account, Current.user, params.permit!).perform
    contacts = result[:contacts]
    @contacts_count = result[:count]
    @contacts = fetch_contacts(contacts)
    @contact_channels_by_contact_id = load_contact_channels(@contacts)
  rescue CustomExceptions::CustomFilter::InvalidAttribute,
         CustomExceptions::CustomFilter::InvalidOperator,
         CustomExceptions::CustomFilter::InvalidQueryOperator,
         CustomExceptions::CustomFilter::InvalidValue => e
    render_could_not_create_error(e.message)
  end

  def contactable_inboxes
    @all_contactable_inboxes = Contacts::ContactableInboxesService.new(contact: @contact).get
    @contactable_inboxes = @all_contactable_inboxes.select { |contactable_inbox| policy(contactable_inbox[:inbox]).show? }
  end

  # TODO : refactor this method into dedicated contacts/custom_attributes controller class and routes
  def destroy_custom_attributes
    attributes_to_destroy = Array(params.permit(custom_attributes: [])[:custom_attributes])
    attributes_to_destroy -= Contacts::IinPrivacy::EXPLICIT_IIN_KEYS unless Contacts::IinPrivacy.can_view_iin?
    Integrations::Medelement::ProviderOwnedAttributesGuard.validate!(
      incoming: Array(attributes_to_destroy).index_with(nil),
      current: @contact.custom_attributes
    )
    @contact.custom_attributes = CustomAttributes::MutationService.destroy(
      @contact.custom_attributes,
      attributes_to_destroy
    )
    @contact.save!
  end

  def create
    validate_custom_attributes!(current: {})
    ActiveRecord::Base.transaction do
      @contact = Current.account.contacts.new(contact_create_params)
      @contact.save!
      @contact_inbox = build_contact_inbox
      process_avatar_from_url
    end
  end

  def update
    ActiveRecord::Base.transaction do
      Contacts::PhoneIdentityLock.acquire!(account_id: Current.account.id)
      @contact.reload
      @contact.assign_attributes(contact_update_params)
      @contact.save!
    end
    process_avatar_from_url
    @contact_channels_by_contact_id = load_contact_channels([@contact])
  end

  def destroy
    if ::OnlineStatusTracker.get_presence(
      @contact.account.id, 'Contact', @contact.id
    )
      return render_error({ message: I18n.t('contacts.online.delete', contact_name: @contact.name.capitalize) },
                          :unprocessable_content)
    end

    @contact.destroy!
    head :ok
  end

  def avatar
    @contact.avatar.purge if @contact.avatar.attached?
    @contact
  end

  private

  def signed_export_download_request?
    action_name == 'download_export' && params[Contacts::ExportDownloadUrl::TOKEN_PARAM].present?
  end

  def authenticate_export_download_request!
    return if signed_export_download_request?

    if authenticate_by_access_token?
      authenticate_access_token!
      validate_bot_access_token!
      return
    end

    authenticate_user!
    ensure_active_auth_session!
    enforce_super_admin_impersonation_scope!
  end

  def authorize_contacts_export_download!(blob)
    return Current.user.id unless signed_export_download_request?

    user_id = Contacts::ExportDownloadUrl.verify(
      token: params[Contacts::ExportDownloadUrl::TOKEN_PARAM],
      account: Current.account,
      blob: blob
    )
    unless user_id
      head :gone
      return nil
    end

    membership = Current.account.account_users.find_by(user_id: user_id)
    unless membership&.administrator?
      head :forbidden
      return nil
    end

    user_id
  end

  def with_contact_actor
    previous_actor = Current.executed_by
    Current.executed_by = Current.user if Current.user.present?
    yield
  ensure
    Current.executed_by = previous_actor
  end

  # TODO: Move this to a finder class
  def resolved_contacts
    return @resolved_contacts if @resolved_contacts

    @resolved_contacts = Current.account.contacts.resolved_contacts(use_crm_v2: Current.account.feature_enabled?('crm_v2'))

    @resolved_contacts = @resolved_contacts.tagged_with(params[:labels], any: true) if params[:labels].present?
    @resolved_contacts
  end

  def set_current_page
    @current_page = params[:page] || 1
  end

  def fetch_contacts(contacts)
    filtrate(contacts)
      .includes(*contact_includes)
      .page(@current_page)
      .per(RESULTS_PER_PAGE)
  end

  def fetch_contacts_with_has_more(contacts)
    # Calculate offset manually to fetch one extra record for has_more check
    offset = (@current_page.to_i - 1) * RESULTS_PER_PAGE
    results = filtrate(contacts)
              .includes(*contact_includes)
              .offset(offset)
              .limit(RESULTS_PER_PAGE + 1)
              .to_a

    @has_more = results.size > RESULTS_PER_PAGE
    results = results.first(RESULTS_PER_PAGE) if @has_more
    @contacts_count = results.size
    results
  end

  def build_contact_inbox
    return if params[:inbox_id].blank?

    inbox = Current.account.inboxes.find(params[:inbox_id])
    ContactInboxBuilder.new(
      contact: @contact,
      inbox: inbox,
      source_id: params[:source_id]
    ).perform
  end

  def permitted_params
    raw = params.permit(
      :name, :last_name, :middle_name, :identifier, :email, :phone_number, :avatar, :blocked, :notifications_muted, :avatar_url,
      :owner_id,
      additional_attributes: {}, custom_attributes: {}
    )
    sanitize_iin_write_params(raw)
  end

  def sanitize_iin_write_params(raw)
    raw.delete(:identifier) if raw.key?(:identifier) && Contacts::IinPrivacy.masked_placeholder?(raw[:identifier])
    raw[:custom_attributes] = Contacts::IinPrivacy.strip_masked_iin_entries(raw[:custom_attributes]) if raw[:custom_attributes].present?
    raw[:additional_attributes] = Contacts::IinPrivacy.strip_masked_iin_entries(raw[:additional_attributes]) if raw[:additional_attributes].present?
    return raw if Contacts::IinPrivacy.can_view_iin?

    raw.delete(:identifier) if raw.key?(:identifier) && protected_identifier_write?(raw[:identifier])
    raw[:custom_attributes] = strip_iin_keys(raw[:custom_attributes]) if raw[:custom_attributes].present?
    raw[:additional_attributes] = strip_iin_keys(raw[:additional_attributes]) if raw[:additional_attributes].present?
    raw
  end

  def protected_identifier_write?(incoming_identifier)
    Contacts::IinPrivacy.masked_placeholder?(incoming_identifier) ||
      Contacts::IinPrivacy.iin_like?(incoming_identifier) ||
      Contacts::IinPrivacy.iin_like?(@contact&.identifier)
  end

  def strip_iin_keys(attrs)
    attrs.except(*Contacts::IinPrivacy::EXPLICIT_IIN_KEYS)
  end

  def contact_custom_attributes
    if permitted_params[:custom_attributes]
      return CustomAttributes::MutationService.merge(@contact.custom_attributes,
                                                     permitted_params[:custom_attributes])
    end

    @contact.custom_attributes
  end

  def contact_additional_attributes
    current_attributes = (@contact.additional_attributes || {}).deep_stringify_keys
    incoming_attributes = permitted_params[:additional_attributes].to_h
                                                                  .deep_stringify_keys
                                                                  .except(*Contact::SERVER_OWNED_CLIENT_LANGUAGE_KEYS)
    merged_attributes = current_attributes.merge(incoming_attributes)
    display_preferences = resolve_updated_display_preferences(merged_attributes)
    merged_attributes[Contact::DISPLAY_PREFERENCES_KEY] = display_preferences if display_preferences.present?
    merged_attributes
  end

  def resolve_updated_display_preferences(merged_attributes)
    prefs = (merged_attributes[Contact::DISPLAY_PREFERENCES_KEY] || {}).deep_stringify_keys
    if resolved_update_name.present? && resolved_update_name != @contact.name && !explicit_primary_name_source?
      prefs[Contact::PRIMARY_NAME_SOURCE_KEY] = { 'kind' => Contact::DISPLAY_SOURCE_KIND_MANUAL }
    end
    if (permitted_params[:avatar].present? || params[:avatar_url].present?) && prefs[Contact::PRIMARY_AVATAR_SOURCE_KEY].blank?
      prefs[Contact::PRIMARY_AVATAR_SOURCE_KEY] = { 'kind' => Contact::DISPLAY_SOURCE_KIND_CONTACT_AVATAR }
    end
    prefs
  end

  def explicit_primary_name_source?
    attributes = permitted_params[:additional_attributes].to_h.with_indifferent_access
    attributes.dig(Contact::DISPLAY_PREFERENCES_KEY, Contact::PRIMARY_NAME_SOURCE_KEY).present?
  end

  def contact_create_params
    attrs = permitted_params.except(:avatar_url)
    if attrs[:additional_attributes].present?
      attrs[:additional_attributes] = attrs[:additional_attributes].to_h
                                                                   .deep_stringify_keys
                                                                   .except(*Contact::SERVER_OWNED_CLIENT_LANGUAGE_KEYS)
    end
    attrs
  end

  def contact_update_params
    validate_custom_attributes!(current: @contact.custom_attributes)
    attrs = permitted_params.except(:custom_attributes, :avatar_url)
    attrs[:name] = resolved_update_name if attrs.key?(:name)
    attrs.merge({ custom_attributes: contact_custom_attributes })
         .merge({ additional_attributes: contact_additional_attributes })
  end

  def resolved_update_name
    raw_name = permitted_params[:name]
    return raw_name if raw_name.blank?

    Contact.strip_structured_name_suffix(
      raw_name,
      effective_name_part(:middle_name),
      effective_name_part(:last_name)
    ) || raw_name
  end

  def effective_name_part(key)
    permitted_params.key?(key) ? permitted_params[key].to_s.strip.presence : @contact.public_send(key)
  end

  def validate_custom_attributes!(current:)
    Integrations::Medelement::ProviderOwnedAttributesGuard.validate!(
      incoming: permitted_params[:custom_attributes],
      current: current
    )
    Scheduling::BirthDate.validate_attributes!(permitted_params[:custom_attributes], current: current)
  end

  def storage_limit_available?(extra_bytes)
    AccountLimits::StorageUsageService.new(account: Current.account).within_limit?(extra_bytes: extra_bytes)
  end

  def set_include_contact_inboxes
    @include_contact_inboxes = if params[:include_contact_inboxes].present?
                                 params[:include_contact_inboxes] == 'true'
                               else
                                 true
                               end
  end

  def fetch_contact
    contact_scope = Current.account.contacts.includes(:contact_phones)
    contact_scope = contact_scope.includes(*contact_includes) if @include_contact_inboxes
    @contact = contact_scope.find(params[:id])
  end

  def contact_includes
    includes = [:owner, :contact_phones, { avatar_attachment: [:blob] }]
    return includes unless @include_contact_inboxes

    includes << :contact_channel_profiles
    includes << { contact_inboxes: [{ inbox: :channel }, :channel_profile] }
    includes
  end

  def load_contact_channels(contacts)
    contact_ids = Array(contacts).filter_map(&:id)
    return {} if contact_ids.empty?

    allowed_inbox_ids = Current.user.assigned_inboxes.pluck(:id)
    return contact_ids.index_with { [] } if allowed_inbox_ids.empty?

    grouped = contact_ids.index_with { [] }
    seen = Hash.new { |hash, key| hash[key] = Set.new }
    fetch_allowed_contact_inboxes(contact_ids, allowed_inbox_ids).each do |contact_inbox|
      append_contact_channel(grouped, seen, contact_inbox)
    end
    grouped
  end

  def fetch_allowed_contact_inboxes(contact_ids, allowed_inbox_ids)
    ContactInbox.where(contact_id: contact_ids, inbox_id: allowed_inbox_ids)
                .includes(inbox: :channel)
                .order(:id)
  end

  def append_contact_channel(grouped, seen, contact_inbox)
    inbox = contact_inbox.inbox
    return if inbox.blank? || !seen[contact_inbox.contact_id].add?(inbox.id)

    summary = {
      id: inbox.id,
      name: inbox.name,
      channel_type: inbox.display_channel_type
    }
    medium = inbox.twilio? ? inbox.channel.try(:medium) : nil
    summary[:medium] = medium if medium.present?
    grouped[contact_inbox.contact_id] << summary
  end

  def process_avatar_from_url
    ::Avatar::AvatarFromUrlJob.perform_later(@contact, params[:avatar_url]) if params[:avatar_url].present?
  end

  def render_error(error, error_status)
    render json: error, status: error_status
  end

  def render_crm_error(error)
    body = { code: error.code, error: error.message }
    body[:details] = error.details if error.details.present?
    render json: body, status: error.status
  end
end

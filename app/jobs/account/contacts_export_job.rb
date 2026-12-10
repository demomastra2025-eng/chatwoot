class Account::ContactsExportJob < ApplicationJob
  queue_as :low

  def perform(account_id, user_id, column_names, params)
    @account = Account.find(account_id)
    @params = params
    @account_user = @account.users.find(user_id)
    @membership = @account.account_users.find_by!(user_id: user_id)

    headers = valid_headers(column_names)
    generate_csv(headers)
    send_mail
  end

  private

  def generate_csv(headers)
    csv_data = CSV.generate do |csv|
      csv << headers
      contacts.each do |contact|
        csv << headers.map { |header| exported_contact_field(contact, header) }
      end
    end

    attach_export_file(csv_data)
  end

  def exported_contact_field(contact, header)
    value = contact.public_send(header)
    case header.to_s
    when 'identifier'
      Contacts::IinPrivacy.mask_identifier(value, account_user: @membership)
    when 'custom_attributes', 'additional_attributes'
      Contacts::IinPrivacy.mask_attributes_hash(value, account_user: @membership)
    else
      value
    end
  end

  def contacts
    if @params.present? && @params[:payload].present? && @params[:payload].any?
      result = ::Contacts::FilterService.new(@account, @account_user, @params).perform
      result[:contacts]
    elsif @params[:label].present?
      @account.contacts.resolved_contacts(use_crm_v2: @account.feature_enabled?('crm_v2')).tagged_with(@params[:label], any: true)
    else
      @account.contacts.resolved_contacts(use_crm_v2: @account.feature_enabled?('crm_v2'))
    end
  end

  def valid_headers(column_names)
    (column_names.presence || default_columns) & Contact.column_names
  end

  def attach_export_file(csv_data)
    return if csv_data.blank?

    # Prepend UTF-8 BOM so spreadsheet apps correctly detect non-ASCII CSV exports.
    bom = "\xEF\xBB\xBF"

    @account.contacts_export.attach(
      io: StringIO.new("#{bom}#{csv_data}"),
      filename: "#{@account.name}_#{@account.id}_contacts.csv",
      content_type: 'text/csv'
    )
    Account::ContactsExportPurgeJob.set(wait: Contacts::ExportDownloadUrl::TOKEN_TTL).perform_later(
      @account.id,
      @account.contacts_export.blob_id
    )
  end

  def send_mail
    file_url = account_contact_export_url
    mailer = AdministratorNotifications::AccountNotificationMailer.with(account: @account)
    mailer.contact_export_complete(file_url, @account_user.email)&.deliver_later
  end

  def account_contact_export_url
    Contacts::ExportDownloadUrl.url_for(
      account: @account,
      user: @account_user,
      blob: @account.contacts_export.blob
    )
  end

  def default_columns
    %w[id name email phone_number]
  end
end

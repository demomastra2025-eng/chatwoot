# frozen_string_literal: true

class Account::ContactsExportPurgeJob < ApplicationJob
  queue_as :low

  def perform(account_id, expected_blob_id)
    account = Account.find_by(id: account_id)
    if account&.contacts_export&.attached? && account.contacts_export.blob_id == expected_blob_id
      account.contacts_export.purge
      return
    end

    blob = ActiveStorage::Blob.find_by(id: expected_blob_id)
    blob.purge if blob.present? && blob.attachments.none?
  end
end

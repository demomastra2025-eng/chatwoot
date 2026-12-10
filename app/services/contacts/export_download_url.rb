# frozen_string_literal: true

class Contacts::ExportDownloadUrl
  TOKEN_PARAM = :export_token
  PURPOSE = :contacts_export_download
  TOKEN_TTL = 24.hours

  def self.url_for(account:, user:, blob:, expires_in: TOKEN_TTL)
    Rails.application.routes.url_helpers.download_export_api_v1_account_contacts_url(
      :account_id => account.id,
      TOKEN_PARAM => token_for(account: account, user: user, blob: blob, expires_in: expires_in)
    )
  end

  def self.token_for(account:, user:, blob:, expires_in: TOKEN_TTL)
    verifier.generate(
      {
        account_id: account.id,
        user_id: user.id,
        blob_id: blob.id
      },
      purpose: PURPOSE,
      expires_in: expires_in
    )
  end

  def self.verify(token:, account:, blob:)
    payload = verifier.verified(token.to_s, purpose: PURPOSE)
    return nil unless payload.is_a?(Hash)

    payload = payload.with_indifferent_access
    return nil unless payload[:account_id].to_i == account.id
    return nil unless payload[:blob_id].to_i == blob.id

    payload[:user_id].to_i
  rescue ActiveSupport::MessageVerifier::InvalidSignature
    nil
  end

  def self.verifier
    Rails.application.message_verifier(:contacts_export_download)
  end

  private_class_method :verifier
end

# == Schema Information
#
# Table name: users
#
#  id                                    :integer          not null, primary key
#  active_auth_client_set_at             :datetime
#  active_web_desktop_auth_client_set_at :datetime
#  active_web_mobile_auth_client_set_at  :datetime
#  availability                          :integer          default("online")
#  confirmation_sent_at                  :datetime
#  confirmation_token                    :string
#  confirmed_at                          :datetime
#  consumed_timestep                     :integer
#  current_sign_in_at                    :datetime
#  current_sign_in_ip                    :string
#  custom_attributes                     :jsonb
#  display_name                          :string
#  email                                 :string
#  encrypted_password                    :string           default(""), not null
#  last_sign_in_at                       :datetime
#  last_sign_in_ip                       :string
#  message_signature                     :text
#  name                                  :string           not null
#  otp_backup_codes                      :text
#  otp_required_for_login                :boolean          default(FALSE)
#  otp_secret                            :string
#  provider                              :string           default("email"), not null
#  pubsub_token                          :string
#  remember_created_at                   :datetime
#  reset_password_sent_at                :datetime
#  reset_password_token                  :string
#  sign_in_count                         :integer          default(0), not null
#  tokens                                :json
#  type                                  :string
#  ui_settings                           :jsonb
#  uid                                   :string           default(""), not null
#  unconfirmed_email                     :string
#  created_at                            :datetime         not null
#  updated_at                            :datetime         not null
#  active_auth_client_id                 :string
#  active_web_desktop_auth_client_id     :string
#  active_web_mobile_auth_client_id      :string
#
# Indexes
#
#  index_users_on_email                   (email)
#  index_users_on_otp_required_for_login  (otp_required_for_login)
#  index_users_on_otp_secret              (otp_secret) UNIQUE
#  index_users_on_pubsub_token            (pubsub_token) UNIQUE
#  index_users_on_reset_password_token    (reset_password_token) UNIQUE
#  index_users_on_uid_and_provider        (uid,provider) UNIQUE
#
class SuperAdmin < User
  # Devise signs a person in right after a password reset. For a super admin that would skip the second step of the
  # sign-in (SuperAdmin::Devise::SessionsController), so after a reset he is sent to the sign-in page instead.
  self.sign_in_after_reset_password = false

  def multi_device_auth_allowed?
    true
  end

  def active_auth_client?(client_id)
    normalized_client_id = client_id.to_s
    return false if normalized_client_id.blank? || !tokens.is_a?(Hash) || !tokens.key?(normalized_client_id)

    token = tokens[normalized_client_id]
    token.is_a?(Hash) && (token['expiry'] || token[:expiry]).to_i > Time.current.to_i
  end

  def active_auth_client_ids
    return [] unless tokens.is_a?(Hash)

    tokens.keys.select { |client_id| active_auth_client?(client_id) }
  end

  def activate_auth_client!(_client_id, **)
    # DeviseTokenAuth already persisted the device token.
    nil
  end

  def clear_active_auth_client!(client_id = nil)
    with_lock do
      if client_id.blank?
        clear_all_active_auth_clients!
      elsif tokens.is_a?(Hash) && tokens.key?(client_id.to_s)
        update!(tokens: tokens.except(client_id.to_s))
      end
    end
  end

  protected

  def remove_tokens_after_password_reset
    return unless should_remove_tokens_after_password_reset?

    # Persist the revocation even if the instance was loaded before the first device signed in.
    tokens_will_change!
    self.tokens = {}
  end
end

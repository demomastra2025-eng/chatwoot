# Be sure to restart your server when you modify this file.

# Configure sensitive parameters which will be filtered from the log file.
Rails.application.config.filter_parameters += [
  :password, :secret, :_key, :auth, :crypt, :salt, :certificate, :otp, :access, :private, :protected, :ssn,
  :otp_secret, :otp_code, :backup_code, :mfa_token, :otp_backup_codes,
  :data, :base64, :qrcode, :media_data, :raw_payload, :janus_ticket,
  :api_hash, :string_session, :session_string, :pending_phone_code_hash, :qr_login_url, :verification_pin,
  :webhook_secret, :contact,
  :allowlisted_numbers, :script_template_ru, :script_template_kk,
  # WebRTC SDP can include local network candidates/fingerprints and is too large/noisy for app logs.
  :sdp_answer, :sdp_offer,
  # Telegram notification binding uses profile access tokens inside incoming message text.
  :text,
  'pairingCode', 'pairing_code', 'disconnectionObject'
]

# Meta OAuth / WhatsApp Embedded Signup: the exchangeable auth code and the signup
# attempt nonce. Exact key match only, so keys like country_code stay readable.
Rails.application.config.filter_parameters += [/\A(?:code|signup_nonce)\z/]

# Text typed into a search box (a name, a phone number, a word from a conversation) is personal data and must not be
# written to the request log. Exact key match only: a partial match on "q" or "search" would hide unrelated keys.
Rails.application.config.filter_parameters += [/\A(?:q|search|query|search_query)\z/, :query]

# Regex to filter all occurrences of 'token' in keys except for 'website_token'
filter_regex = /\A(?!.*\bwebsite_token\b).*token/i

# Apply the regex for filtering
Rails.application.config.filter_parameters += [filter_regex]

# Kaspi Pay & patient/cashier phone numbers must not appear unmasked in request logs.
Rails.application.config.filter_parameters += [/\A(?:payer_phone|phone_number)\z/]

module Redis::RedisKeys
  ## Inbox Keys
  # Array storing the ordered ids for agent round robin assignment
  ROUND_ROBIN_AGENTS = 'ROUND_ROBIN_AGENTS:%<inbox_id>d'.freeze

  ## Conversation keys
  # Detect whether to send an email reply to the conversation
  CONVERSATION_MAILER_KEY = 'CONVERSATION::%<conversation_id>d'.freeze
  # Whether a conversation is muted ?
  CONVERSATION_MUTE_KEY = 'CONVERSATION::%<id>d::MUTED'.freeze
  CONVERSATION_DRAFT_MESSAGE = 'CONVERSATION::%<id>d::DRAFT_MESSAGE'.freeze
  CAPTAIN_MESSAGE_BUFFER_STATE = 'CAPTAIN_MESSAGE_BUFFER_STATE::%<conversation_id>d'.freeze
  CAPTAIN_MESSAGE_BUFFER_LOCK = 'CAPTAIN_MESSAGE_BUFFER_LOCK::%<conversation_id>d'.freeze
  CAPTAIN_RESPONSE_CANCELLATION_STATE = 'CAPTAIN_RESPONSE_CANCELLATION_STATE::%<conversation_id>d'.freeze

  ## User Keys
  # SSO Auth Tokens
  USER_SSO_AUTH_TOKEN = 'USER_SSO_AUTH_TOKEN::%<user_id>d::%<token>s'.freeze
  # Codes tried at the second step of a super admin sign-in, per super admin (not per cookie or per address)
  SUPER_ADMIN_TWO_FACTOR_ATTEMPTS = 'SUPER_ADMIN_TWO_FACTOR_ATTEMPTS::%<super_admin_id>d'.freeze

  ## Online Status Keys
  # hash containing user_id key and status as value
  ONLINE_STATUS = 'ONLINE_STATUS::%<account_id>d'.freeze
  # sorted set storing online presense of account contacts
  ONLINE_PRESENCE_CONTACTS = 'ONLINE_PRESENCE::%<account_id>d::CONTACTS'.freeze
  # sorted set storing online presense of account users
  ONLINE_PRESENCE_USERS = 'ONLINE_PRESENCE::%<account_id>d::USERS'.freeze

  ## Authorization Status Keys
  # Used to track token expiry and such issues for facebook slack integrations etc
  AUTHORIZATION_ERROR_COUNT = 'AUTHORIZATION_ERROR_COUNT:%<obj_type>s:%<obj_id>d'.freeze
  REAUTHORIZATION_REQUIRED =  'REAUTHORIZATION_REQUIRED:%<obj_type>s:%<obj_id>d'.freeze

  ## Internal Installation related keys
  CHATWOOT_INSTALLATION_ONBOARDING = 'CHATWOOT_INSTALLATION_ONBOARDING'.freeze
  CHATWOOT_INSTALLATION_CONFIG_RESET_WARNING = 'CHATWOOT_CONFIG_RESET_WARNING'.freeze
  LATEST_CHATWOOT_VERSION = 'LATEST_CHATWOOT_VERSION'.freeze
  # Check if a message create with same source-id is in progress?
  MESSAGE_SOURCE_KEY = 'MESSAGE_SOURCE_KEY::%<id>s'.freeze
  OPENAI_CONVERSATION_KEY = 'OPEN_AI_CONVERSATION_KEY::V1::%<event_name>s::%<conversation_id>d::%<updated_at>d'.freeze

  ## Sempahores / Locks
  # We don't want to process messages from the same sender concurrently to prevent creating double conversations
  FACEBOOK_MESSAGE_MUTEX = 'FB_MESSAGE_CREATE_LOCK::%<sender_id>s::%<recipient_id>s'.freeze
  IG_MESSAGE_MUTEX = 'IG_MESSAGE_CREATE_LOCK::%<sender_id>s::%<ig_account_id>s'.freeze
  WHATSAPP_MESSAGE_MUTEX = 'WHATSAPP_MESSAGE_CREATE_LOCK::%<inbox_id>s::%<sender_id>s'.freeze
  TIKTOK_MESSAGE_MUTEX = 'TIKTOK_MESSAGE_CREATE_LOCK::%<business_id>s::%<conversation_id>s'.freeze
  TIKTOK_REFRESH_TOKEN_MUTEX = 'TIKTOK_REFRESH_TOKEN_LOCK::%<channel_id>s'.freeze
  SLACK_MESSAGE_MUTEX = 'SLACK_MESSAGE_LOCK::%<conversation_id>s::%<reference_id>s'.freeze
  EMAIL_MESSAGE_MUTEX = 'EMAIL_CHANNEL_LOCK::%<inbox_id>s'.freeze
  EMAIL_MANUAL_SYNC_RATE_LIMIT = 'EMAIL_MANUAL_SYNC_RATE_LIMIT::%<inbox_id>s'.freeze
  WHATSAPP_WEB_HISTORY_SYNC_MUTEX = 'WHATSAPP_WEB_HISTORY_SYNC_LOCK::%<channel_id>s'.freeze
  WHATSAPP_WEB_LIFECYCLE_MUTEX = 'WHATSAPP_WEB_LIFECYCLE_LOCK::%<channel_id>s'.freeze
  WHATSAPP_WEB_MESSAGE_EVENT_MUTEX = 'WHATSAPP_WEB_MESSAGE_EVENT_LOCK::%<channel_id>s::%<source_id>s'.freeze
  WHATSAPP_WEB_EVENT_MUTEX = 'WHATSAPP_WEB_EVENT_LOCK::%<channel_id>s::%<remote_jid>s'.freeze
  WHATSAPP_WEB_EVENT_IN_FLIGHT = 'WHATSAPP_WEB_EVENT_IN_FLIGHT::%<channel_id>s::%<fingerprint>s'.freeze
  WHATSAPP_WEB_PENDING_MESSAGE_STATUS = 'WHATSAPP_WEB_PENDING_MESSAGE_STATUS::%<inbox_id>s::%<source_id>s'.freeze
  WHATSAPP_WEB_PENDING_MESSAGE_REVOKE = 'WHATSAPP_WEB_PENDING_MESSAGE_REVOKE::%<inbox_id>s::%<source_id>s'.freeze
  WHATSAPP_WEB_RECENT_OUTBOUND_EDIT = 'WHATSAPP_WEB_RECENT_OUTBOUND_EDIT::%<inbox_id>s::%<source_id>s'.freeze
  # WhatsApp Cloud Embedded Signup attempt (state + single-use completion claim), keyed by nonce digest
  WHATSAPP_EMBEDDED_SIGNUP_ATTEMPT = 'WHATSAPP_EMBEDDED_SIGNUP_ATTEMPT::%<account_id>d::%<user_id>d::%<digest>s'.freeze
  WHATSAPP_EMBEDDED_SIGNUP_ATTEMPT_CLAIM = 'WHATSAPP_EMBEDDED_SIGNUP_ATTEMPT_CLAIM::%<account_id>d::%<user_id>d::%<digest>s'.freeze
  CRM_PROCESS_MUTEX = 'CRM_PROCESS_MUTEX::%<hook_id>s'.freeze
  MACROCRM_SYNC_MUTEX = 'MACROCRM_SYNC_MUTEX::%<hook_id>s::%<conversation_id>s'.freeze
  MACROCRM_MANAGER_CHANGED_MUTEX = 'MACROCRM_MANAGER_CHANGED_MUTEX::%<hook_id>s::%<estate_id>s'.freeze
  MEDELEMENT_SYNC_MUTEX = 'MEDELEMENT_SYNC_MUTEX::%<account_id>s'.freeze
  MEDELEMENT_STALE_STATUS_MUTEX = 'MEDELEMENT_STALE_STATUS_MUTEX::%<hook_id>s'.freeze
  MEDELEMENT_PATIENT_ENRICHMENT_MUTEX = 'MEDELEMENT_PATIENT_ENRICHMENT_MUTEX::%<hook_id>s::%<contact_id>s'.freeze
  MEDELEMENT_PATIENT_ENRICHMENT_QUEUED = 'MEDELEMENT_PATIENT_ENRICHMENT_QUEUED::%<hook_id>s::%<contact_id>s'.freeze
  MEDELEMENT_PROVIDER_COMMAND_MUTEX = 'MEDELEMENT_PROVIDER_COMMAND_MUTEX::%<hook_id>s::%<target_id>s'.freeze

  ## Auto Assignment Keys
  # Track conversation assignments to agents for rate limiting
  ASSIGNMENT_KEY = 'ASSIGNMENT::%<inbox_id>d::AGENT::%<agent_id>d::CONVERSATION::%<conversation_id>d'.freeze
  ASSIGNMENT_KEY_PATTERN = 'ASSIGNMENT::%<inbox_id>d::AGENT::%<agent_id>d::*'.freeze
  AUTO_ASSIGNMENT_JOB_QUEUED = 'AUTO_ASSIGNMENT_JOB::%<inbox_id>d::QUEUED'.freeze
  AUTO_ASSIGNMENT_JOB_RUNNING = 'AUTO_ASSIGNMENT_JOB::%<inbox_id>d::RUNNING'.freeze
  AUTO_ASSIGNMENT_LEGACY_DRAIN = 'AUTO_ASSIGNMENT_JOB::%<inbox_id>d::LEGACY_DRAIN'.freeze
  REMINDER_DELIVERY_MUTEX = 'REMINDER_DELIVERY::%<reminder_id>d'.freeze

  ## Scheduling service embeddings
  # Set while a (delayed) refresh of the service vectors of an account is queued: later saves of that account join it
  SCHEDULING_SERVICE_EMBEDDING_QUEUED = 'SCHEDULING_SERVICE_EMBEDDING::%<account_id>d::QUEUED'.freeze

  ## Account Email Rate Limiting
  ACCOUNT_OUTBOUND_EMAIL_COUNT_KEY = 'OUTBOUND_EMAIL_COUNT::%<account_id>d::%<date>s'.freeze
end

# == Schema Information
#
# Table name: messages
#
#  id                        :integer          not null, primary key
#  additional_attributes     :jsonb
#  content                   :text
#  content_attributes        :json
#  content_type              :integer          default("text"), not null
#  external_source_ids       :jsonb
#  message_type              :integer          not null
#  private                   :boolean          default(FALSE), not null
#  processed_message_content :text
#  sender_type               :string
#  sentiment                 :jsonb
#  status                    :integer          default("sent")
#  created_at                :datetime         not null
#  updated_at                :datetime         not null
#  account_id                :integer          not null
#  conversation_id           :integer          not null
#  inbox_id                  :integer          not null
#  sender_id                 :bigint
#  source_id                 :text
#
# Indexes
#
#  idx_messages_account_content_created                 (account_id,content_type,created_at)
#  idx_messages_unique_inbox_source_id                  (inbox_id,source_id) UNIQUE WHERE (source_id IS NOT NULL)
#  index_messages_on_account_created_type               (account_id,created_at,message_type)
#  index_messages_on_account_id                         (account_id)
#  index_messages_on_account_id_and_inbox_id            (account_id,inbox_id)
#  index_messages_on_additional_attributes_campaign_id  (((additional_attributes -> 'campaign_id'::text))) USING gin
#  index_messages_on_content                            (content) USING gin
#  index_messages_on_conversation_account_type_created  (conversation_id,account_id,message_type,created_at)
#  index_messages_on_conversation_id                    (conversation_id)
#  index_messages_on_created_at                         (created_at)
#  index_messages_on_inbox_id                           (inbox_id)
#  index_messages_on_sender_type_and_sender_id          (sender_type,sender_id)
#  index_messages_on_source_id                          (source_id)
#

class Message < ApplicationRecord
  CONVERSATION_UNREAD_COUNT_UNSET = Object.new.freeze
  DELIVERY_ENQUEUE_PENDING_KEY = 'delivery_enqueue_pending'.freeze
  INTERNAL_RUNTIME_ATTRIBUTE_KEYS = (%w[captain_pending_handoff captain_handoff_token] + [DELIVERY_ENQUEUE_PENDING_KEY]).freeze
  INTERNAL_AI_ATTRIBUTE_KEYS = (%w[
    captain_trace captainTrace captain_ai_reply agent_name agentName
    reasoning native_reasoning structured_reasoning thinking
    tool_steps tool_calls tool_results handoff_text prompt
    captain_follow_up captain_control_generation captain_status_transition_id
    captain_playground captain_part_refs
  ] + INTERNAL_RUNTIME_ATTRIBUTE_KEYS).freeze
  # How many of a notification conversation's latest messages are looked at to find where the unanswered automated messages begin.
  UNANSWERED_AUTOMATED_LOOKBACK = 100
  NOT_IMPORTED_HISTORY_SQL_TEMPLATE = <<~'SQL'.squish.freeze
    NOT CASE json_typeof(%<table>s.content_attributes)
    WHEN 'object' THEN LOWER(COALESCE(%<table>s.content_attributes ->> 'imported_history', 'false')) = 'true'
    WHEN 'string' THEN COALESCE(%<table>s.content_attributes #>> '{}', '') ~*
      '"imported_history"\s*:\s*(true|"true")'
    ELSE false
    END
  SQL

  def self.not_imported_history_sql(table_alias = table_name)
    format(NOT_IMPORTED_HISTORY_SQL_TEMPLATE, table: connection.quote_table_name(table_alias))
  end

  # What the system puts on the messages it sends on its own (see #automated_outbound_message?); a confirmation request
  # is delivered by the system too.
  AUTOMATED_CONTENT_ATTRIBUTE_KEYS = %w[touch_id automation_rule_id confirmation_request_id].freeze
  AUTOMATED_ADDITIONAL_ATTRIBUTE_KEYS = %w[touch_id campaign_id].freeze

  # An attributes column as a jsonb object: the column holds the object itself or a JSON string of it.
  def self.attributes_object_sql(column, table_alias)
    reference = "#{connection.quote_table_name(table_alias)}.#{column}"
    "(CASE WHEN (#{reference} #>> '{}') IS JSON OBJECT THEN (#{reference} #>> '{}')::jsonb ELSE '{}'::jsonb END)"
  end

  # An attributes expression as PostgreSQL json (without casting to jsonb) so valid JSON numbers
  # outside PostgreSQL numeric range (e.g. 1e131072) never raise numeric overflow errors.
  def self.json_object_sql(expr)
    "(CASE WHEN (#{expr} #>> '{}') IS JSON OBJECT THEN (#{expr} #>> '{}')::json ELSE '{}'::json END)"
  end

  def self.attributes_json_object_sql(column, table_alias)
    json_object_sql("#{connection.quote_table_name(table_alias)}.#{column}")
  end

  UNICODE_WHITESPACE_CODEPOINTS = [
    *0x0009..0x000D, 0x0020, 0x0085, 0x00A0, 0x1680, *0x2000..0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000
  ].freeze
  UNICODE_WHITESPACE_CHARS = UNICODE_WHITESPACE_CODEPOINTS.pack('U*').freeze
  UNICODE_BLANK_STRING_REGEX = /\A[#{Regexp.escape(UNICODE_WHITESPACE_CHARS)}]*\z/
  UNICODE_WHITESPACE_SQL = "U&'#{UNICODE_WHITESPACE_CODEPOINTS.map { |cp| format('\\%<cp>04X', cp: cp) }.join}'".freeze

  def self.json_attribute_blank?(value)
    case value
    when nil, false then true
    when String, Symbol then value.to_s.match?(UNICODE_BLANK_STRING_REGEX)
    when Array, Hash then value.empty?
    else false
    end
  end

  def self.json_attribute_present?(value)
    !json_attribute_blank?(value)
  end

  def self.jsonb_blank_sql(jsonb_expr, key)
    val = "(#{jsonb_expr} -> '#{key}')"
    "(#{val} IS NULL OR #{val} IN ('null'::jsonb, 'false'::jsonb, '[]'::jsonb, '{}'::jsonb) " \
      "OR (jsonb_typeof(#{val}) = 'string' AND BTRIM(#{jsonb_expr} ->> '#{key}', #{UNICODE_WHITESPACE_SQL}) = ''))"
  end

  def self.jsonb_present_sql(jsonb_expr, key)
    "(NOT #{jsonb_blank_sql(jsonb_expr, key)})"
  end

  def self.json_blank_sql(json_expr, key)
    val = "(#{json_expr} -> '#{key}')"
    <<~SQL.squish
      (CASE json_typeof(#{val})
        WHEN 'null' THEN TRUE
        WHEN 'boolean' THEN (#{json_expr} ->> '#{key}') = 'false'
        WHEN 'string' THEN BTRIM(#{json_expr} ->> '#{key}', #{UNICODE_WHITESPACE_SQL}) = ''
        WHEN 'array' THEN json_array_length(#{val}) = 0
        WHEN 'object' THEN NOT EXISTS (SELECT 1 FROM json_object_keys(#{val}))
        WHEN 'number' THEN FALSE
        ELSE TRUE
      END)
    SQL
  end

  def self.json_present_sql(json_expr, key)
    "(NOT #{json_blank_sql(json_expr, key)})"
  end

  def self.not_imported_history_jsonb_sql(content)
    val = "(#{content} -> 'imported_history')"
    txt = "(#{content} ->> 'imported_history')"
    <<~SQL.squish
      (#{val} IS NULL
        OR #{val} IN ('null'::jsonb, 'false'::jsonb)
        OR (jsonb_typeof(#{val}) = 'number' AND #{txt} = '0')
        OR (jsonb_typeof(#{val}) = 'string' AND #{txt} IN ('', '0', 'f', 'F', 'false', 'FALSE', 'off', 'OFF')))
    SQL
  end

  def self.uint32_jsonb_word_sql(word_expr, default_zero: false)
    missing_clause = default_zero ? "WHEN w_val IS NULL OR w_val IN ('null'::jsonb, 'false'::jsonb) THEN 0::bigint" : ''
    signed_expr = "CASE WHEN LENGTH(mag) <= 10 THEN (CASE WHEN is_neg AND mag <> '0' THEN ('-' || mag) ELSE mag END)::bigint END"
    format(<<~'SQL'.squish, word: word_expr, missing_clause: missing_clause, signed_expr: signed_expr)
      (SELECT CASE
        %<missing_clause>s
        WHEN jsonb_typeof(w_val) IN ('number', 'string') AND w_txt ~ '\A-?[0-9]+\Z' THEN (
          SELECT CASE WHEN LENGTH(mag) <= 10 AND s_num BETWEEN -2147483648 AND 4294967295 THEN (s_num & 4294967295) END
          FROM (
            SELECT mag, (%<signed_expr>s) AS s_num
            FROM (SELECT (LEFT(w_txt, 1) = '-') AS is_neg, COALESCE(NULLIF(LTRIM(LTRIM(w_txt, '-'), '0'), ''), '0') AS mag) norm_w
          ) parsed_w
        )
      END FROM (SELECT %<word>s AS w_val, (%<word>s #>> '{}') AS w_txt) raw_w)
    SQL
  end

  def self.long_hash_timestamp_sql(val_expr)
    low_sql = uint32_jsonb_word_sql("(#{val_expr} -> 'low')", default_zero: false)
    high_sql = uint32_jsonb_word_sql("(#{val_expr} -> 'high')", default_zero: true)
    format(<<~SQL.squish, low_sql: low_sql, high_sql: high_sql)
      (SELECT CASE
        WHEN low_u32 IS NOT NULL AND high_u32 IS NOT NULL
        THEN ((high_u32::numeric * 4294967296) + low_u32::numeric)::text
      END FROM (SELECT %<low_sql>s AS low_u32, %<high_sql>s AS high_u32) long_parts)
    SQL
  end

  def self.attribute_raw_timestamp_sql(val_expr)
    format(<<~'SQL'.squish, val: val_expr, long_sql: long_hash_timestamp_sql(val_expr))
      (CASE jsonb_typeof(%<val>s)
        WHEN 'object' THEN %<long_sql>s
        WHEN 'number' THEN (CASE WHEN (%<val>s #>> '{}') ~ '\A[0-9]+\Z' THEN (%<val>s #>> '{}') END)
        WHEN 'string' THEN (%<val>s #>> '{}')
        ELSE NULL
      END)
    SQL
  end

  ASCII_WHITESPACE_TRIM_REGEX = /\A[ \t\r\n\f\v]+|[ \t\r\n\f\v]+\z/
  ISO8601_DATE_SQL = '(000[1-9]|00[1-9][0-9]|0[1-9][0-9]{2}|[1-9][0-9]{3})-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])'.freeze
  ISO8601_TIME_SQL = '[Tt ]([01][0-9]|2[0-3]):([0-5][0-9]):([0-5][0-9])(\.[0-9]{1,9})?'.freeze
  ISO8601_DATETIME_CORE_SQL = "#{ISO8601_DATE_SQL}#{ISO8601_TIME_SQL}".freeze
  ISO8601_TZ_SQL = '([Zz]| [Uu][Tt][Cc]| ?[+-](0[0-9]|1[0-5])(:?[0-5][0-9])?)'.freeze
  ISO8601_WITH_TZ_SQL_REGEX = "\\A#{ISO8601_DATETIME_CORE_SQL}#{ISO8601_TZ_SQL}\\Z".freeze
  ISO8601_NO_TZ_SQL_REGEX = "\\A#{ISO8601_DATETIME_CORE_SQL}\\Z".freeze
  ISO8601_ATTRIBUTE_TIME_REGEX = Regexp.new(
    '\\A(?<year>000[1-9]|00[1-9][0-9]|0[1-9][0-9]{2}|[1-9][0-9]{3})-(?<mon>0[1-9]|1[0-2])-(?<day>0[1-9]|[12][0-9]|3[01])' \
    '[Tt ](?<hour>[01][0-9]|2[0-3]):(?<min>[0-5][0-9]):(?<sec>[0-5][0-9])(?:\\.(?<frac>[0-9]{1,9}))?' \
    '(?<tz>[Zz]| [Uu][Tt][Cc]| ?(?<sign>[+-])(?<tz_h>0[0-9]|1[0-5])(?::?(?<tz_m>[0-5][0-9]))?)?\\z'
  ).freeze

  PG_LOCAL_EPOCH_SQL = "SELECT CASE WHEN pg_input_is_valid(?, 'timestamp') " \
                       'THEN EXTRACT(EPOCH FROM ((?::timestamp) AT TIME ZONE ?))::text END'.freeze

  def self.parsed_iso8601_epoch_sql
    tz_sql = connection.quote((Time.zone || ActiveSupport::TimeZone['UTC']).tzinfo.name)
    with_tz = connection.quote(ISO8601_WITH_TZ_SQL_REGEX)
    no_tz = connection.quote(ISO8601_NO_TZ_SQL_REGEX)
    <<~SQL.squish
      WHEN btrimmed_ts ~ #{with_tz} AND pg_input_is_valid(trunc_iso_ts, 'timestamptz')
        THEN EXTRACT(EPOCH FROM (trunc_iso_ts::timestamptz))
      WHEN btrimmed_ts ~ #{no_tz} AND pg_input_is_valid(trunc_iso_ts, 'timestamp')
        THEN EXTRACT(EPOCH FROM ((trunc_iso_ts::timestamp) AT TIME ZONE #{tz_sql}))
    SQL
  end

  def self.parsed_attribute_epoch_sql(val_expr, now_epoch)
    min_ts = Whatsapp::ProviderTimestamp::MINIMUM_TIMESTAMP
    ms_threshold = Whatsapp::ProviderTimestamp::MILLISECOND_THRESHOLD
    norm_num = "CASE WHEN trimmed_ts::numeric >= #{ms_threshold} THEN DIV(trimmed_ts::numeric, 1000) ELSE trimmed_ts::numeric END"
    args = { raw: attribute_raw_timestamp_sql(val_expr), norm_num: norm_num,
             iso_sql: parsed_iso8601_epoch_sql, min_ts: min_ts, max_ts: now_epoch.to_i + 86_400 }
    format(<<~'SQL'.squish, args)
      (SELECT CASE
        WHEN raw_ts IS NULL OR btrimmed_ts = '' THEN NULL
        WHEN raw_ts ~ '\A[0-9]+\Z' THEN (
          SELECT CASE WHEN LENGTH(trimmed_ts) <= 20 AND norm_ts BETWEEN %<min_ts>d AND %<max_ts>d THEN norm_ts::numeric END
          FROM (SELECT trimmed_ts, (CASE WHEN LENGTH(trimmed_ts) <= 20 THEN (%<norm_num>s) END) AS norm_ts
                FROM (SELECT COALESCE(NULLIF(LTRIM(raw_ts, '0'), ''), '0') AS trimmed_ts) trim_src) num_src
        )
        %<iso_sql>s
      END FROM (
        SELECT raw_ts, btrimmed_ts, REGEXP_REPLACE(btrimmed_ts, '(\.[0-9]{6})[0-9]+', '\1') AS trunc_iso_ts
        FROM (SELECT raw_ts, BTRIM(raw_ts, E' \t\r\n\f\x0B') AS btrimmed_ts FROM (SELECT %<raw>s AS raw_ts) raw_src) trim_ws
      ) ts_src)
    SQL
  end

  def self.eligible_first_reply_sql(table_alias = table_name, now: Time.current)
    quoted = connection.quote_table_name(table_alias)
    content = attributes_object_sql('content_attributes', table_alias)
    additional = attributes_object_sql('additional_attributes', table_alias)
    echo = jsonb_present_sql(content, 'external_echo')
    non_automated = eligible_first_reply_non_automated_sql(content, additional)
    fresh_echo = eligible_first_reply_fresh_echo_sql(content, echo, now)

    <<~SQL.squish
      (#{quoted}.message_type = #{message_types[:outgoing]}
        AND #{quoted}.private = FALSE
        AND ((#{quoted}.sender_type = 'User' AND #{quoted}.sender_id IS NOT NULL) OR #{echo})
        AND #{non_automated}
        AND #{fresh_echo})
    SQL
  end

  def self.eligible_first_reply_non_automated_sql(content, additional)
    <<~SQL.squish
      #{not_imported_history_jsonb_sql(content)}
      AND #{jsonb_blank_sql(content, 'automation_rule_id')}
      AND #{jsonb_blank_sql(additional, 'campaign_id')}
      AND #{jsonb_blank_sql(content, 'touch_id')}
      AND #{jsonb_blank_sql(additional, 'touch_id')}
    SQL
  end

  def self.usec_truncated_time(time)
    zone = Time.zone || ActiveSupport::TimeZone['UTC']
    zoned = time.in_time_zone(zone)
    Time.at(zoned.to_i, zoned.usec, :usec).in_time_zone(zone)
  end

  def self.eligible_first_reply_fresh_echo_sql(content, echo, now)
    now_usec = usec_truncated_time(now)
    now_int = now_usec.to_i
    now_num = format('%.6f', now_usec.to_r)
    ext_epoch = parsed_attribute_epoch_sql("(#{content} -> 'external_created_at')", now_int)
    ing_epoch = "COALESCE(#{parsed_attribute_epoch_sql("(#{content} -> 'whatsapp_ingested_at')", now_int)}, #{now_num})"
    "(NOT #{echo} OR #{ext_epoch} IS NULL OR #{ext_epoch} >= (#{ing_epoch} - #{LIVE_ECHO_MAX_AGE.to_i}))"
  end

  def self.parse_attributes_object(value)
    return JsonStoreCoder.sanitize(value) if value.is_a?(Hash)
    return unless value.is_a?(String)

    parsed = JSON.parse(value, max_nesting: JsonStoreCoder::MAX_NESTING)
    JsonStoreCoder.sanitize(parsed) if parsed.is_a?(Hash)
  rescue JSON::ParserError
    nil
  end

  def self.attributes_hash(value)
    parse_attributes_object(value) || {}
  end

  # SQL for a public message that is the person's own activity in the chat: a message from the person, or a reply of a
  # human (a user, or an echo of the native app). What the system sends on its own is not: touches (reminders and
  # follow-ups), automation actions, campaigns and confirmation requests, even when a user stands as their sender, nor
  # what a bot or Captain writes (the closing notice, the handoff text), nor surveys and templates. The same markers as
  # #automated_outbound_message? and #human_response?.
  def self.person_activity_sql(table_alias = table_name)
    quoted_alias = connection.quote_table_name(table_alias)
    content = attributes_object_sql('content_attributes', table_alias)
    additional = attributes_object_sql('additional_attributes', table_alias)
    automated = AUTOMATED_CONTENT_ATTRIBUTE_KEYS.map { |key| "COALESCE(#{content} ->> '#{key}', '') <> ''" } +
                AUTOMATED_ADDITIONAL_ATTRIBUTE_KEYS.map { |key| "COALESCE(#{additional} ->> '#{key}', '') <> ''" }

    <<~SQL.squish
      (#{quoted_alias}.private = FALSE AND (
        #{quoted_alias}.message_type = #{message_types[:incoming]}
        OR (#{quoted_alias}.message_type = #{message_types[:outgoing]}
            AND (#{quoted_alias}.sender_type = 'User' OR #{content} ->> 'external_echo' = 'true')
            AND NOT (#{automated.join(' OR ')}))
      ))
    SQL
  end

  searchkick callbacks: false if ChatwootApp.advanced_search_allowed?

  include MessageFilterHelpers
  include Liquidable
  NUMBER_OF_PERMITTED_ATTACHMENTS = 15
  LIVE_ECHO_MAX_AGE = 10.minutes

  TEMPLATE_PARAMS_SCHEMA = {
    'type': 'object',
    'properties': {
      'template_params': {
        'type': 'object',
        'properties': {
          'name': { 'type': 'string' },
          'category': { 'type': 'string' },
          'language': { 'type': 'string' },
          'namespace': { 'type': 'string' },
          'processed_params': { 'type': 'object' }
        },
        'required': %w[name]
      }
    }
  }.to_json.freeze

  before_validation :ensure_content_type
  before_validation :prevent_message_flooding
  before_save :ensure_processed_message_content
  before_save :ensure_in_reply_to

  validates :account_id, presence: true
  validates :inbox_id, presence: true
  validates :conversation_id, presence: true
  validates_with ContentAttributeValidator
  validates_with JsonSchemaValidator,
                 schema: TEMPLATE_PARAMS_SCHEMA,
                 attribute_resolver: ->(record) { Message.attributes_hash(record.additional_attributes) }

  validates :content_type, presence: true
  validates :content, length: { maximum: 150_000 }
  validates :processed_message_content, length: { maximum: 150_000 }

  # when you have a temperory id in your frontend and want it echoed back via action cable
  attr_accessor :echo_id
  # Transient flag used to skip waiting_since clearing for specific bot/system messages.
  attr_accessor :preserve_waiting_since
  attr_accessor :skip_runtime_events, :skip_send_reply, :preserve_initial_pending_status, :track_reply_enqueue
  # Transient flag for an activity message about something that is not a change of the conversation (a label of the
  # person): it moves the last activity of the conversation but not its updated_at, see set_conversation_activity.
  attr_accessor :preserve_conversation_updated_at, :preserve_conversation_activity, :defer_update_event

  enum message_type: { incoming: 0, outgoing: 1, activity: 2, template: 3 }
  enum content_type: {
    text: 0,
    input_text: 1,
    input_textarea: 2,
    input_email: 3,
    input_select: 4,
    cards: 5,
    form: 6,
    article: 7,
    incoming_email: 8,
    input_csat: 9,
    integrations: 10,
    sticker: 11,
    voice_call: 12
  }
  enum status: { sent: 0, delivered: 1, read: 2, failed: 3 }
  # [:submitted_email, :items, :submitted_values] : Used for bot message types
  # [:email] : Used by conversation_continuity incoming email messages
  # [:in_reply_to] : Used to reply to a particular tweet in threads
  # [:deleted] : Used to denote whether the message was deleted by the agent
  # [:external_created_at] : Can specify if the message was created at a different timestamp externally
  # [:external_error : Can specify if the message creation failed due to an error at external API
  # [:data] : Used for structured content types such as voice_call
  # ActiveRecord::Store defaults to JSON.load, which raises TypeError when PostgreSQL json
  # columns hold raw JSON objects/arrays instead of JSON-encoded strings.
  module JsonStoreCoder
    MAX_NESTING = 2048

    module_function

    def dump(obj)
      JSON.generate(sanitize(obj), max_nesting: MAX_NESTING)
    end

    def load(value)
      parsed = case value
               when Hash then value
               when String
                 value.present? ? JSON.parse(value, max_nesting: MAX_NESTING) : {}
               else
                 {}
               end
      parsed.is_a?(Hash) ? sanitize(parsed) : {}
    rescue JSON::ParserError
      {}
    end

    def sanitize(value)
      case value
      when Float, BigDecimal
        value.finite? ? value : nil
      when Hash
        value.transform_values { |item| sanitize(item) }
      when Array
        value.map { |item| sanitize(item) }
      else
        value
      end
    end
  end

  store :content_attributes, accessors: [:submitted_email, :items, :submitted_values, :email, :in_reply_to, :deleted,
                                         :external_created_at, :story_sender, :story_id, :external_error,
                                         :translations, :in_reply_to_external_id, :is_unsupported, :data,
                                         :meta_referral, :meta_ad_referral_id], coder: JsonStoreCoder

  # ActiveRecord::Store can persist this JSON column as a JSON string. Search its serialized root
  # for candidate aliases; callers inspect the decoded payload and confirm exact field ownership.
  def self.with_recording_reference_candidates(references)
    references = Array(references).compact_blank.uniq
    return none if references.empty?

    patterns = references.map { |reference| "%#{sanitize_sql_like(reference.to_s)}%" }
    serialized_root = Arel::Nodes::InfixOperation.new('#>>', arel_table[:content_attributes], Arel::Nodes.build_quoted('{}'))
    where(serialized_root.matches_any(patterns, nil, true))
  end

  store :external_source_ids, accessors: [:slack], coder: JSON, prefix: :external_source_id

  scope :created_since, ->(datetime) { where('created_at > ?', datetime) }
  scope :chat, -> { where.not(message_type: :activity).where(private: false) }
  scope :non_activity_messages, -> { where.not(message_type: :activity).reorder('created_at desc') }
  scope :today, -> { where("date_trunc('day', created_at) = ?", Date.current) }
  scope :voice_calls, -> { where(content_type: :voice_call) }
  scope :without_imported_history, -> { where(not_imported_history_sql) }

  # TODO: Get rid of default scope
  # https://stackoverflow.com/a/1834250/939299
  # if you want to change order, use `reorder`
  default_scope { order(created_at: :asc) }

  belongs_to :account
  belongs_to :inbox
  belongs_to :conversation
  belongs_to :sender, polymorphic: true, optional: true

  has_many :attachments, dependent: :destroy, autosave: true, before_add: :validate_attachments_limit
  has_one :meta_ad_referral, dependent: :nullify
  has_one :csat_survey_response, dependent: :destroy_async
  has_many :notifications, as: :primary_actor, dependent: :destroy_async

  REACTION_CONTENT_ATTRIBUTE_KEYS = %w[
    reaction_actors whatsapp_reactions whatsapp_reaction_events agent_reactions telegram_reactions meta_reactions
  ].freeze
  RECOVERABLE_WHATSAPP_ERROR_CODES = %w[131060].freeze
  PERMANENT_WHATSAPP_UNSUPPORTED_PATTERN = /\b131051\b|message type is not (?:currently )?supported/i
  PERMANENT_WHATSAPP_UNSUPPORTED_SQL_PATTERN = '\y131051\y|message type is not (?:currently )?supported'.freeze
  STALE_WHATSAPP_PLACEHOLDER_KEYS = %w[
    whatsapp_unavailable_message is_unsupported whatsapp_error_code whatsapp_error_title whatsapp_error_message
  ].freeze
  WHATSAPP_PLACEHOLDER_STATE_KEYS = %w[
    edited_at whatsapp_edited_at whatsapp_edit_event_id whatsapp_revoked_at whatsapp_revoke_event_id whatsapp_recovered_at
  ].freeze

  def self.non_placeholder_message_sql(table_alias = table_name)
    content = attributes_json_object_sql('content_attributes', table_alias)
    quoted_table = connection.quote_table_name(table_alias)
    "NOT (#{recoverable_whatsapp_placeholder_sql(quoted_table, content)})"
  end

  def self.recoverable_whatsapp_placeholder_sql(quoted_table, content)
    codes = RECOVERABLE_WHATSAPP_ERROR_CODES.map { |code| connection.quote(code) }.join(', ')
    pattern = connection.quote(PERMANENT_WHATSAPP_UNSUPPORTED_SQL_PATTERN)
    state_clear = WHATSAPP_PLACEHOLDER_STATE_KEYS.map { |key| "COALESCE(BTRIM(#{content} ->> '#{key}'), '') IN ('', 'false')" }.join(' AND ')
    <<~SQL.squish
      #{quoted_table}.message_type = #{message_types.fetch('incoming')} AND COALESCE(#{quoted_table}.private, FALSE) = FALSE
      AND (COALESCE(LOWER(#{content} ->> 'whatsapp_unavailable_message'), '') = 'true'
           OR (COALESCE(LOWER(#{content} ->> 'is_unsupported'), '') = 'true' AND COALESCE(#{content} ->> 'whatsapp_message_type', '') = 'unsupported'))
      AND COALESCE(LOWER(#{content} ->> 'deleted'), '') <> 'true' AND COALESCE(LOWER(#{content} ->> 'external_echo'), '') <> 'true'
      AND COALESCE(LOWER(#{content} ->> 'edited'), '') <> 'true' AND COALESCE(#{content} ->> 'whatsapp_history_original_type', '') <> 'media_placeholder'
      AND #{state_clear}
      AND (CASE WHEN BTRIM(COALESCE(#{content} ->> 'whatsapp_error_code', '')) <> '' THEN BTRIM(#{content} ->> 'whatsapp_error_code') IN (#{codes})
           ELSE COALESCE(#{content} ->> 'whatsapp_error_title', '') !~* #{pattern}
                AND COALESCE(#{content} ->> 'whatsapp_error_message', '') !~* #{pattern}
                AND COALESCE(#{quoted_table}.content, '') !~* #{pattern} END)
    SQL
  end

  before_save :stamp_reaction_actor_watermarks, if: :will_save_change_to_content_attributes?
  before_create :activate_captain_human_control_for_human_response
  before_create :stamp_playground_delivery_policy
  before_create :mark_ai_usage_version
  before_create :mark_reply_enqueue_pending, if: :track_reply_enqueue
  after_destroy :sync_conversation_last_reaction_on_destroy
  after_save :stage_sent_ai_usage
  after_save :sync_conversation_last_reaction
  after_commit :reconcile_sent_ai_usage, on: [:create, :update]

  after_create_commit :execute_after_create_commit_callbacks

  after_update_commit :dispatch_update_event
  after_update_commit :execute_whatsapp_hydration_callbacks
  after_commit :refresh_communication_thread, on: [:update, :destroy], if: :communication_thread_refresh_required?
  after_commit :reindex_for_search, if: :should_index?, on: [:create, :update]
  after_rollback :clear_whatsapp_hydration_flag

  def channel_token
    @token ||= inbox.channel.try(:page_access_token)
  end

  def whatsapp_recoverable_placeholder?
    return false unless incoming? && !private?

    attrs = self.class.attributes_hash(content_attributes)
    return false unless whatsapp_unavailable_placeholder_attributes?(attrs)
    return false if whatsapp_placeholder_blocked_by_state?(attrs)

    error_code = attrs['whatsapp_error_code'].to_s.strip
    return RECOVERABLE_WHATSAPP_ERROR_CODES.include?(error_code) if error_code.present?

    !permanent_whatsapp_unsupported_text?(attrs)
  end

  def apply_whatsapp_placeholder_hydration(content:, attributes:, provider_time: nil)
    existing = self.class.attributes_hash(content_attributes).deep_stringify_keys
    merged = existing.except(*STALE_WHATSAPP_PLACEHOLDER_KEYS).merge(attributes.deep_stringify_keys)
    existing_time = parse_whatsapp_external_time(merged['external_created_at'])
    merged['external_created_at'] = provider_time.iso8601 if provider_time.present? && (existing_time.blank? || provider_time > existing_time)
    recovery = {
      'whatsapp_recovered_from_unavailable' => true,
      'whatsapp_recovered_at' => Time.current.iso8601(6),
      'whatsapp_recovered_error_code' => existing['whatsapp_error_code']
    }.compact
    @whatsapp_hydrated_from_placeholder = true
    assign_attributes(content: content, content_attributes: merged.merge(recovery))
  end

  def register_pending_hydration_blob(blob)
    @pending_hydration_blob = blob ? [blob.service, blob.key] : nil
  end

  def purge_pending_hydration_blob!
    service, key = @pending_hydration_blob
    @pending_hydration_blob = nil
    (service || ActiveStorage::Blob.service)&.delete(key) if key.present?
  rescue StandardError
    nil
  end

  def defer_next_update_event!
    self.defer_update_event = true
    @update_event_dispatched = false
  end

  def update_event_dispatched?
    @update_event_dispatched == true
  end

  def push_event_data(include_communication_thread: true, conversation_unread_count: CONVERSATION_UNREAD_COUNT_UNSET, resolve_reaction_authors: true)
    data = {
      **attributes.except('shadow_training_sampled', 'shadow_training_capture_reason', 'shadow_training_prefetch_request_id').symbolize_keys,
      additional_attributes: public_additional_attributes,
      content_attributes: public_content_attributes(resolve_reaction_authors: resolve_reaction_authors),
      content: content_for_display,
      processed_message_content: processed_message_content_for_display,
      created_at: created_at.to_i,
      message_type: message_type_before_type_cast,
      conversation_id: conversation&.display_id,
      conversation: conversation.present? ? conversation_push_event_data(conversation_unread_count) : nil
    }
    data.merge!(communication_thread_push_event_data) if include_communication_thread && communication_threads_enabled?
    data[:echo_id] = echo_id if echo_id.present?
    data[:attachments] = attachments.map(&:push_event_data) if attachments.present?
    merge_sender_attributes(data)
  end

  def content_for_display
    return Telephony::CallTranscript.sanitize_ai_voice_turn_text(content, content_attributes) if ai_voice_transcript_turn?
    return '' if transcript_text_artifact?(content, content_attributes)
    return content if content.present?

    Whatsapp::TemplateMessageDisplayContent.new(self).render.presence || content
  end

  def processed_message_content_for_display
    return content_for_display if ai_voice_transcript_turn?
    return '' if transcript_text_artifact?(processed_message_content, content_attributes)

    processed_message_content
  end

  def external_push_event_data(**)
    data = push_event_data(resolve_reaction_authors: false, **).merge(
      additional_attributes: external_additional_attributes,
      content_attributes: external_content_attributes
    )
    data[:conversation] = external_conversation_push_event_data(data[:conversation]) if data[:conversation].is_a?(Hash)
    data
  end

  def external_additional_attributes
    external_attributes(additional_attributes)
  end

  def external_content_attributes
    external_attributes(public_content_attributes(resolve_reaction_authors: false))
  end

  def public_additional_attributes
    public_additional_attributes_for(additional_attributes)
  end

  def public_content_attributes(resolve_reaction_authors: true)
    projected = Messages::HistoryMediaProjection.call(content_attributes, outgoing? ? 'outbound' : 'inbound', content)
    return projected unless resolve_reaction_authors

    Messages::ReactionAuthorsResolver.call(projected, message: self)
  end

  def public_previous_changes(changes)
    raw = changes.to_h
    attrs_pair = raw['content_attributes'] || raw[:content_attributes]
    content_pair = raw['content'] || raw[:content]
    raw.each_with_object({}) do |(key, values), filtered|
      filtered[key] = project_previous_change_values(key.to_s, values, attrs_pair, content_pair)
    end
  end

  def external_previous_changes(changes)
    public_previous_changes(changes).each_with_object({}) do |(key, values), filtered|
      filtered[key] = if %w[additional_attributes content_attributes].include?(key.to_s)
                        Array(values).map { |value| external_attributes(value) }
                      else
                        values
                      end
    end
  end

  def communication_thread_push_event_data
    return {} unless communication_threads_enabled?
    return {} if conversation.blank?

    {
      communication_thread_id: conversation.communication_thread&.display_id,
      inbox_name: inbox&.name,
      channel: inbox&.channel_type,
      medium: inbox&.channel.respond_to?(:medium) ? inbox.channel.medium : nil,
      contact_inbox_id: conversation.contact_inbox_id
    }
  end

  def conversation_push_event_data(preloaded_unread_count = CONVERSATION_UNREAD_COUNT_UNSET)
    unread_count = if preloaded_unread_count.equal?(CONVERSATION_UNREAD_COUNT_UNSET)
                     conversation.unread_incoming_messages_count
                   else
                     preloaded_unread_count
                   end

    {
      assignee_id: conversation.assignee_id,
      campaign_id: conversation.campaign_id,
      campaign: campaign_push_event_data,
      unread_count: unread_count,
      last_activity_at: conversation.last_activity_at.to_i,
      last_reaction: conversation.last_reaction_payload,
      contact_inbox: { source_id: conversation.contact_inbox.source_id }
    }
  end

  def merge_sender_attributes(data)
    data[:sender] = sender.push_event_data(contact_inbox: conversation.contact_inbox) if sender.is_a?(Contact)
    data[:sender] = sender.push_event_data if sender && !sender.is_a?(Contact)
    data
  end

  def webhook_push_event_data
    external_push_event_data.merge(
      content: Messages::WebhookContentNormalizer.normalize(call_transcript_attributes? ? content_for_display : content),
      processed_message_content: Messages::WebhookContentNormalizer.normalize(processed_message_content_for_display)
    )
  end

  def webhook_data
    data = {
      account: account.webhook_data,
      account_id: account_id,
      additional_attributes: external_additional_attributes,
      content_attributes: external_content_attributes,
      content_type: content_type,
      content: webhook_content,
      conversation: conversation.webhook_data,
      created_at: created_at,
      id: id,
      inbox: inbox.webhook_data,
      message_type: message_type,
      private: private,
      sender: sender.try(:webhook_data),
      source_id: source_id,
      status: status
    }
    data[:attachments] = attachments.map(&:push_event_data) if attachments.present?
    data
  end

  # Method to get content with survey URL for outgoing channel delivery
  def outgoing_content
    MessageContentPresenter.new(self).outgoing_content
  end

  # Raw content with survey URL (no markdown rendering) for webhook consumers
  def webhook_content
    MessageContentPresenter.new(self).webhook_content
  end

  def public_additional_attributes_for(value)
    filter_attributes_object(value, INTERNAL_RUNTIME_ATTRIBUTE_KEYS)
  end

  def external_attributes(value)
    excluded = INTERNAL_AI_ATTRIBUTE_KEYS + Conversations::EventDataPresenter::INTERNAL_CACHE_ATTRIBUTE_KEYS
    filter_attributes_object(value, excluded)
  end

  def filter_attributes_object(value, excluded_keys)
    return if value.nil?

    parsed = self.class.parse_attributes_object(value)
    return {} unless parsed

    parsed.except(*excluded_keys, *excluded_keys.map(&:to_sym))
  end

  def external_conversation_push_event_data(conv_data)
    cleaned = conv_data.except(:last_reaction, 'last_reaction')
    [:additional_attributes, 'additional_attributes'].each do |key|
      cleaned[key] = Conversations::EventDataPresenter.external_additional_attributes(cleaned[key]) if cleaned[key].is_a?(Hash)
    end
    cleaned
  end

  def email_notifiable_message?
    return false if private?
    return false if %w[outgoing template].exclude?(message_type)
    return false if template? && %w[input_csat text].exclude?(content_type)

    true
  end

  def auto_reply_email?
    return false unless incoming_email? || inbox.email?

    content_attributes.dig(:email, :auto_reply) == true
  end

  def valid_first_reply?
    return false unless first_reply_eligible_message?
    return false if conversation.first_reply_created_at.present? || !clear_waiting_since_allowed?
    return false if prior_eligible_first_reply_exists?

    true
  end

  def prior_eligible_first_reply_exists?
    prior_eligible_first_reply_scope.exists?
  end

  def prior_eligible_first_reply_scope
    scope = conversation.messages.reorder(nil).where(self.class.eligible_first_reply_sql(now: Time.current))
    if id.present?
      cutoff_sql = 'COALESCE((SELECT self_msg.created_at FROM messages self_msg WHERE self_msg.id = :self_id), :created_at)'
      return scope.where("(messages.created_at, messages.id) < (#{cutoff_sql}, :self_id)",
                         self_id: id, created_at: created_at || Time.current)
    end
    created_at.present? ? scope.where('messages.created_at <= ?', created_at) : scope
  end

  def first_reply_eligible_message?
    human_response? && !private? && !scheduled_touch_message? && !imported_history_message? && !stale_external_echo?
  end

  def save_story_info(story_info)
    self.content_attributes = content_attributes.merge(
      {
        story_id: story_info['id'],
        story_sender: inbox.channel.instagram_id,
        story_url: story_info['url']
      }
    )
    save!
  end

  def send_update_event
    Rails.configuration.dispatcher.dispatch(MESSAGE_UPDATED, Time.zone.now, message: self, performed_by: Current.executed_by,
                                                                            previous_changes: previous_changes)
  end

  def reaction_only_update?(changes = previous_changes)
    normalized = changes.to_h.stringify_keys.except('updated_at')
    return false unless normalized.keys == ['content_attributes']

    old_attrs, new_attrs = Array(normalized['content_attributes']).map { |v| message_attributes_hash(v) }
    diff_keys = (old_attrs.keys | new_attrs.keys).reject { |k| old_attrs[k] == new_attrs[k] }
    diff_keys.present? && (diff_keys - REACTION_CONTENT_ATTRIBUTE_KEYS).empty?
  end

  def should_index?
    return false unless ChatwootApp.advanced_search_allowed?
    return false unless incoming? || outgoing?
    # For Chatwoot Cloud:
    #   - Enable indexing only if the account is paid.
    #   - The `advanced_search_indexing` feature flag is used only in the cloud.
    #
    # For Self-hosted:
    #   - Adding an extra feature flag here would cause confusion.
    #   - If the user has configured Elasticsearch, enabling `advanced_search`
    #     should automatically work without any additional flags.
    return false if ChatwootApp.chatwoot_cloud? && !account.feature_enabled?('advanced_search_indexing')

    true
  end

  def search_data
    Messages::SearchDataPresenter.new(self).search_data
  end

  # Returns message content suitable for LLM consumption
  # Falls back to audio transcription or attachment placeholder when content is nil
  def content_for_llm
    voice_call_llm = voice_call_content_for_llm
    return voice_call_llm if voice_call_llm.present?
    return content if content.present?

    attachment_content_for_llm
  end

  def voice_call_content_for_llm
    return unless voice_call?

    transcript = voice_call_transcript_for_llm
    "[Voice Call] #{transcript}" if transcript.present?
  end

  def attachment_content_for_llm
    audio_transcription = audio_attachment_transcription_for_llm
    return "[Voice Message] #{audio_transcription}" if audio_transcription.present?

    document_text = document_attachment_text_for_llm
    return "[File Attachment] #{document_text}" if document_text.present?

    '[Attachment]' if attachments.any?
  end

  def audio_attachment_transcription_for_llm
    attachments.where(file_type: :audio).filter_map { |att| att.meta&.dig('transcribed_text') }.join(' ').presence
  end

  def document_attachment_text_for_llm
    return unless Llm::RuntimePolicy.web_access_enabled?(:document_parse, account: account)

    attachments
      .where(file_type: :file)
      .filter_map { |att| att.meta&.dig('parsed_text').presence || att.meta&.dig('transcribed_text').presence }
      .join(' ')
      .presence
  end

  def voice_call_transcript_for_llm
    data = message_attributes_hash(message_attributes_hash(content_attributes)[:data])
    transcription = message_attributes_hash(message_attributes_hash(data[:recording])[:transcription])
    lines = voice_call_context_lines(data, transcription)
    lines.concat(Array(voice_call_dialogue_for_llm(data, transcription)))
    lines.join("\n").strip.presence
  end

  def voice_call_context_lines(data, transcription)
    summary = data[:transcript_summary].presence || transcription[:summary].presence
    topics = data[:transcript_topics].presence || transcription[:topics].presence
    lines = []
    lines << "Итог звонка: #{summary}" if summary.present?
    lines << "Темы: #{Array(topics).join(', ')}" if topics.present?
    lines
  end

  def voice_call_dialogue_for_llm(data, transcription)
    entries = data[:transcript_items].presence || transcription[:transcript_items]
    dialogue = Array(entries).filter_map { |item| voice_call_turn_for_llm(item) }
    dialogue.presence || voice_call_plain_text_for_llm(data, transcription)
  end

  def voice_call_turn_for_llm(item)
    entry = message_attributes_hash(item)
    text = entry[:text].to_s.strip
    return if text.blank?

    speaker = if entry[:speaker].to_s.in?(%w[caller customer contact user client])
                'Клиент'
              elsif entry[:speaker].to_s.in?(%w[ai assistant bot])
                'AI Voice Agent'
              else
                'Сотрудник'
              end
    timestamp = entry[:timestamp].presence || timestamp_from_seconds(entry[:start_sec])
    "#{"[#{timestamp}] " if timestamp.present?}#{speaker}: #{text}"
  end

  def voice_call_plain_text_for_llm(data, transcription)
    raw_text = data[:transcript].presence || transcription[:text]
    parsed = Telephony::CallTranscript.parse_lines(raw_text)
    parsed.present? ? Telephony::CallTranscript.format(parsed) : raw_text
  end

  def timestamp_from_seconds(seconds)
    return if seconds.nil?

    Kernel.format('%<minutes>02d:%<seconds>02d', minutes: seconds.to_i / 60, seconds: seconds.to_i % 60)
  end

  def ai_voice_transcript_turn?(attrs = content_attributes)
    data = message_data_hash(attrs)
    data.present? && (data['type'] || data[:type]).to_s == 'ai_voice_transcript_turn'
  end

  def verified_handoff_reply?
    return false unless public_human_text_reply? && !automated_outbound_message?
    return verified_handoff_user_delivery? if sender.is_a?(User)

    sender_type.nil? && source_id.present? && status.in?(%w[delivered read]) &&
      message_attributes_hash(content_attributes)['external_echo'].to_s == 'true'
  end

  def enqueue_pending_reply!
    return unless delivery_enqueue_pending?

    with_lock do
      next unless delivery_enqueue_pending?

      # New messages default to sent even before the queue accepts a job.
      delivery_attempted = source_id.present? || status.in?(%w[delivered read failed])
      raise ActiveJob::EnqueueError, 'Could not enqueue outbound reply' if !delivery_attempted && !enqueue_reply_job

      update_columns(additional_attributes: self.class.attributes_hash(additional_attributes).except(DELIVERY_ENQUEUE_PENDING_KEY)) # rubocop:disable Rails/SkipsModelValidations
    end
  end

  # A public outgoing message the system sends on its own: a touch (reminder, follow-up), an automation rule action or a
  # campaign message.
  def automated_outbound_message?
    return false unless outgoing? && !private?

    content_metadata = message_attributes_hash(content_attributes)
    additional_metadata = message_attributes_hash(additional_attributes)
    [
      content_metadata['touch_id'], content_metadata['automation_rule_id'],
      content_metadata['confirmation_request_id'],
      additional_metadata['touch_id'], additional_metadata['campaign_id']
    ].any? { |val| json_attribute_present?(val) }
  end

  private

  def project_previous_change_values(key_name, values, attrs_pair, content_pair)
    case key_name
    when 'content_attributes'
      project_content_attributes_changes(values, content_pair)
    when 'additional_attributes'
      Array(values).map { |value| public_additional_attributes_for(value) }
    when 'content', 'processed_message_content'
      Array(values).map.with_index do |value, idx|
        sanitize_transcript_text_change(value, change_pair_value(attrs_pair, idx, content_attributes))
      end
    else
      values
    end
  end

  def project_content_attributes_changes(values, content_pair)
    fallback_dir = outgoing? ? 'outbound' : 'inbound'
    Array(values).map.with_index do |value, idx|
      Messages::HistoryMediaProjection.call(value, fallback_dir, change_pair_value(content_pair, idx, content))
    end
  end

  def change_pair_value(pair, idx, fallback)
    pair.is_a?(Array) && idx < pair.length ? pair[idx] : fallback
  end

  def sanitize_transcript_text_change(value, snapshot_attrs)
    return value unless value.is_a?(String)
    return Telephony::CallTranscript.sanitize_ai_voice_turn_text(value, snapshot_attrs) if ai_voice_transcript_turn?(snapshot_attrs)
    return Telephony::CallTranscript.sanitize_ai_voice_turn_text(value, content_attributes) if ai_voice_transcript_turn?
    return '' if transcript_text_artifact?(value, snapshot_attrs)

    value
  end

  def transcript_text_artifact?(value, snapshot_attrs)
    (call_transcript_attributes?(snapshot_attrs) || call_transcript_attributes?) &&
      Telephony::CallTranscriptSchema.raw_json_artifact?(value.to_s)
  end

  def call_transcript_attributes?(attrs = content_attributes)
    return true if voice_call?

    data = message_data_hash(attrs)
    data.present? && Telephony::CallTranscriptSanitizer.relevant_message_data?(data.deep_stringify_keys)
  end

  def message_data_hash(attrs = content_attributes)
    parsed = attrs.is_a?(String) ? message_attributes_hash(attrs) : attrs
    return unless parsed.is_a?(Hash)

    raw_data = parsed['data'] || parsed[:data]
    raw_data if raw_data.is_a?(Hash)
  end

  def verified_handoff_user_delivery?
    # Some channels only report provider acceptance, and the web widget reads the committed message locally.
    delivered? || read? || (sent? && (source_id.present? || inbox.web_widget?))
  end

  def prevent_message_flooding
    # Added this to cover the validation specs in messages
    # We can revisit and see if we can remove this later
    return if conversation.blank?

    # there are cases where automations can result in message loops, we need to prevent such cases.
    if conversation.messages.where('created_at >= ?', 1.minute.ago).count >= Limits.conversation_message_per_minute_limit
      Rails.logger.error "Too many message: Account Id - #{account_id} : Conversation id - #{conversation_id}"
      errors.add(:base, 'Too many messages')
    end
  end

  def ensure_processed_message_content
    text_content_quoted = content_attributes.dig(:email, :text_content, :quoted)
    html_content_quoted = content_attributes.dig(:email, :html_content, :quoted)

    message_content = text_content_quoted || html_content_quoted || content
    self.processed_message_content = message_content&.truncate(150_000)
  end

  def campaign_push_event_data
    return unless conversation.campaign.present?

    {
      id: conversation.campaign.display_id,
      title: conversation.campaign.title,
      campaign_type: conversation.campaign.campaign_type
    }
  end

  # fetch the in_reply_to message and set the external id
  def ensure_in_reply_to
    in_reply_to = content_attributes[:in_reply_to]
    in_reply_to_external_id = content_attributes[:in_reply_to_external_id]

    Messages::InReplyToMessageBuilder.new(
      message: self,
      in_reply_to: in_reply_to,
      in_reply_to_external_id: in_reply_to_external_id
    ).perform
  end

  def ensure_content_type
    self.content_type ||= Message.content_types[:text]
  end

  def mark_ai_usage_version
    self.ai_usage_version = 1 if outgoing? && !private?
  end

  def stage_sent_ai_usage
    Accounts::AiUsageOutbox.stage!(self) if outgoing? && !private?
  end

  def reconcile_sent_ai_usage
    Accounts::AiUsageOutbox.deliver(id) if outgoing? && !private?
  end

  def execute_after_create_commit_callbacks
    # The activity goes first: the status changes below refresh the communication thread, which keeps one open dialog per
    # person by the latest activity, and a reopened conversation must already carry the time of this message.
    set_conversation_activity
    refresh_contact_language_stats
    return execute_suppressed_after_create_callbacks if runtime_events_suppressed?

    # rails issue with order of active record callbacks being executed https://github.com/rails/rails/issues/20911
    reopen_conversation
    mark_pending_conversation_as_open_for_human_response
    assign_conversation_to_responding_agent
    Telephony::MissedCallCallbackTracker.clear_on_outgoing_message!(self)
    ensure_communication_thread_for_create_event
    dispatch_create_events
    sync_related_touches
    execute_message_template_hooks
    enqueue_smart_auto_tagging
    update_contact_activity(runtime_events: true)
    refresh_communication_thread
    send_reply
  end

  def enqueue_smart_auto_tagging
    return if whatsapp_recoverable_placeholder?
    return unless defined?(Captain::Labels::SmartTaggingService)
    return unless Captain::Labels::SmartTaggingService.meaningful_message?(self)
    return unless Captain::Labels::SmartTaggingService.enabled_for_account?(account)

    Captain::Labels::AutoTagConversationJob
      .set(wait: 5.seconds)
      .perform_later(conversation_id, trigger_message_id: id)
  rescue StandardError => e
    Rails.logger.warn("[Message] Smart auto-tagging enqueue skipped: #{e.class}: #{e.message}")
  end

  def refresh_contact_language_stats
    return unless language_stats_eligible?

    target = language_stats_target_contact
    return unless target

    Contacts::LanguageStatsService.refresh!(target)
    sender.reload if sender.is_a?(Contact) && sender.id == target.id
  end

  def language_stats_eligible?
    !private? && (incoming? || voice_call?) && !whatsapp_recoverable_placeholder?
  end

  def language_stats_target_contact
    return conversation.contact if conversation&.contact

    sender if sender.is_a?(Contact)
  end

  def update_contact_activity(runtime_events: true)
    return unless contact_activity_updatable?

    activity_time = created_at || Time.current
    current_activity = sender[:last_activity_at]
    return if current_activity.present? && current_activity >= activity_time

    # An inbound message only moves the contact's last activity. Writing it with update_columns skips the
    # contact callbacks, so it does not fire contact.updated (a job plus a broadcast to every open dashboard)
    # on each message. The dashboard orders contacts on the server and contact.updated carries no activity time.
    if runtime_events && sender.changed?
      sender.update(last_activity_at: activity_time)
    else
      sender.update_columns(last_activity_at: activity_time, updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
    end
  end

  def update_waiting_since
    clear_waiting_since_on_outgoing_response if conversation.waiting_since.present? && !private
    set_waiting_since_on_incoming_message
  end

  def clear_waiting_since_on_outgoing_response
    return unless clear_waiting_since_allowed?

    if human_response?
      Rails.configuration.dispatcher.dispatch(
        REPLY_CREATED, Time.zone.now, waiting_since: conversation.waiting_since, message: self
      )
      clear_conversation_waiting_since_atomically!
      return
    end

    # Bot responses also clear waiting_since (simpler than checking on next customer message)
    clear_conversation_waiting_since_atomically! if bot_response? && !preserve_waiting_since
  end

  def clear_conversation_waiting_since_atomically!
    initial_waiting = conversation.waiting_since
    now = Time.current
    skew_at = clock_skew_clearable_waiting_since(initial_waiting, initial_waiting)
    rows = clearable_waiting_since_scope(skew_at).update_all(waiting_since: nil, updated_at: now) # rubocop:disable Rails/SkipsModelValidations
    return sync_preserved_conversation_waiting_since unless rows.positive?

    apply_in_memory_conversation_changes({ waiting_since: nil, updated_at: now }, notify: true)
  end

  def clearable_waiting_since_scope(skew_at)
    scope = Conversation.where(id: conversation.id).where.not(waiting_since: nil)
    return scope if created_at.blank?
    return scope.where('waiting_since <= ? OR waiting_since = ?', created_at, skew_at) if skew_at.present?

    scope.where('waiting_since <= ?', created_at)
  end

  def sync_preserved_conversation_waiting_since
    live_waiting = Conversation.uncached { Conversation.where(id: conversation.id).pick(:waiting_since) }
    conversation.assign_attributes(waiting_since: live_waiting)
    conversation.clear_attribute_changes([:waiting_since])
  end

  def clear_waiting_since_allowed?(waiting_since = conversation.waiting_since)
    return true unless echo_or_imported_attributes?(content_attributes)
    return false if imported_history_message? || stale_external_echo?

    created_at.blank? || waiting_since.blank? || created_at >= waiting_since
  end

  def set_waiting_since_on_incoming_message
    # Set waiting_since when customer sends a message (if currently blank)
    conversation.update(waiting_since: created_at) if incoming? && conversation.waiting_since.blank?
  end

  def human_response?
    # if the sender is not a user, it's not a human response
    # if automation rule id is present, it's not a human response
    # if campaign id is present, it's not a human response
    # external echo messages are responses sent from the native app (WhatsApp Business, Instagram)
    content_metadata = message_attributes_hash(content_attributes)
    additional_metadata = message_attributes_hash(additional_attributes)

    outgoing? &&
      json_attribute_blank?(content_metadata['automation_rule_id']) &&
      json_attribute_blank?(additional_metadata['campaign_id']) &&
      (sender.is_a?(User) || json_attribute_present?(content_metadata['external_echo']))
  end

  def json_attribute_blank?(value)
    self.class.json_attribute_blank?(value)
  end

  def json_attribute_present?(value)
    self.class.json_attribute_present?(value)
  end

  def message_attributes_hash(attributes)
    self.class.attributes_hash(attributes).with_indifferent_access
  end

  def bot_response?
    # Check if this is a response from Captain::Assistant
    outgoing? && sender_type == 'Captain::Assistant'
  end

  def dispatch_create_events
    if whatsapp_recoverable_placeholder?
      return Rails.configuration.dispatcher.sync_dispatcher.dispatch(MESSAGE_CREATED, Time.zone.now, message: self, performed_by: Current.executed_by)
    end

    conversation&.dispatch_deferred_conversation_created!
    Rails.configuration.dispatcher.dispatch(MESSAGE_CREATED, Time.zone.now, message: self, performed_by: Current.executed_by)

    if claim_first_reply!
      Rails.configuration.dispatcher.dispatch(FIRST_REPLY_CREATED, Time.zone.now, message: self, performed_by: Current.executed_by)
    else
      update_waiting_since
    end
  end

  def claim_first_reply!
    return false unless valid_first_reply?

    initial_waiting_since = conversation.waiting_since
    applied_changes = nil
    Conversation.transaction do
      acquire_first_reply_advisory_lock!
      current_first_reply, current_waiting_since = locked_conversation_first_reply_state
      sync_in_memory_conversation_first_reply(current_first_reply, current_waiting_since)
      next if current_first_reply.present?
      next unless clear_waiting_since_allowed?(current_waiting_since) && !prior_eligible_first_reply_exists?

      applied_changes = persist_claimed_first_reply!(current_waiting_since, initial_waiting_since)
    end
    finalize_conversation_update_side_effects(applied_changes) if applied_changes
    !applied_changes.nil?
  end

  def locked_conversation_first_reply_state
    Conversation.uncached { Conversation.where(id: conversation.id).pick(:first_reply_created_at, :waiting_since) }
  end

  def persist_claimed_first_reply!(current_waiting_since, initial_waiting_since)
    now = Time.current
    skew_at = clock_skew_clearable_waiting_since(current_waiting_since, initial_waiting_since)
    updated, final_waiting = execute_atomic_first_reply_update(now, skew_at)
    return nil unless updated

    sync_in_memory_conversation_first_reply(conversation.first_reply_created_at, final_waiting) if final_waiting.present?
    apply_in_memory_conversation_changes(
      { first_reply_created_at: created_at, waiting_since: final_waiting, updated_at: now },
      notify: false
    )
  end

  def execute_atomic_first_reply_update(now, skew_at)
    query = <<~SQL.squish
      UPDATE conversations
      SET first_reply_created_at = ?, waiting_since = #{atomic_waiting_since_case_sql(skew_at)}, updated_at = ?
      WHERE id = ? AND first_reply_created_at IS NULL
      RETURNING waiting_since
    SQL
    sql = self.class.send(:sanitize_sql_array, [query, created_at, now, conversation.id])
    row = Conversation.uncached { Conversation.connection.select_one(sql) }
    Conversation.connection.clear_query_cache
    return [false, nil] if row.nil?

    [true, Conversation.type_for_attribute(:waiting_since).deserialize(row['waiting_since'])]
  end

  def atomic_waiting_since_case_sql(skew_at)
    return 'NULL' if created_at.blank?

    if skew_at.present?
      return self.class.send(:sanitize_sql_array,
                             ['CASE WHEN waiting_since <= ? OR waiting_since = ? THEN NULL ELSE waiting_since END',
                              created_at, skew_at])
    end

    self.class.send(:sanitize_sql_array, ['CASE WHEN waiting_since <= ? THEN NULL ELSE waiting_since END', created_at])
  end

  def apply_in_memory_conversation_changes(attrs, notify: true)
    attr_names = attrs.keys.map(&:to_s)
    conversation.assign_attributes(attrs)
    applied_changes = conversation.changes.slice(*attr_names)
    record_applied_conversation_mutations(attr_names)
    finalize_conversation_update_side_effects(applied_changes) if notify && applied_changes.present?
    applied_changes
  end

  def record_applied_conversation_mutations(attr_names)
    saved_attrs = conversation.instance_variable_get(:@attributes).deep_dup
    (conversation.changed - attr_names).each do |unpersisted_attr|
      saved_attrs[unpersisted_attr] = saved_attrs[unpersisted_attr].forgetting_assignment
    end
    conversation.instance_variable_set(:@mutations_before_last_save, ActiveModel::AttributeMutationTracker.new(saved_attrs))
    conversation.clear_attribute_changes(attr_names)
  end

  def finalize_conversation_update_side_effects(applied_changes)
    return if applied_changes.blank?

    if conversation.send(:communication_threads_enabled?) && !conversation.skip_communication_thread_refresh
      conversation.refresh_communication_thread!
    end
    conversation.dispatch_conversation_updated_event(applied_changes) unless conversation.send(:runtime_events_suppressed?)
  end

  def clock_skew_clearable_waiting_since(current_waiting_since, initial_waiting_since)
    return if created_at.blank? || current_waiting_since.blank? || current_waiting_since <= created_at

    current_waiting_since if prior_clock_skewed_incoming_waiting_since?(current_waiting_since, initial_waiting_since)
  end

  def prior_clock_skewed_incoming_waiting_since?(current_waiting_since, initial_waiting_since)
    return false if id.blank? || initial_waiting_since.blank? || !same_db_timestamp?(initial_waiting_since, current_waiting_since)
    return false if echo_or_imported_attributes?(content_attributes)

    skew_window = (current_waiting_since - 1.second)..(current_waiting_since + 1.second)
    conversation.messages.incoming.where('id < ?', id).exists?(created_at: skew_window) &&
      !conversation.messages.incoming.exists?(['id > ?', id])
  end

  def same_db_timestamp?(left, right)
    left.present? && right.present? && left.to_i == right.to_i && left.usec == right.usec
  end

  def acquire_first_reply_advisory_lock!
    sql = self.class.send(:sanitize_sql_array,
                          ['SELECT pg_advisory_xact_lock(hashtextextended(?, 0))', "first_reply:#{conversation.id}"])
    Conversation.connection.execute(sql)
  end

  def sync_in_memory_conversation_first_reply(first_reply_at, waiting_since_at)
    conversation.assign_attributes(first_reply_created_at: first_reply_at, waiting_since: waiting_since_at)
    conversation.clear_attribute_changes(%i[first_reply_created_at waiting_since])
  end

  def dispatch_update_event
    if defer_update_event
      self.defer_update_event = false
      return
    end
    return if runtime_events_suppressed?
    # ref: https://github.com/rails/rails/issues/44500
    # we want to skip the update event if the message is not updated
    return if previous_changes.blank? && !@whatsapp_hydrated_from_placeholder

    @update_event_dispatched = true
    send_update_event
  end

  def execute_whatsapp_hydration_callbacks
    @pending_hydration_blob = nil
    return unless @whatsapp_hydrated_from_placeholder

    @whatsapp_hydrated_from_placeholder = false
    refresh_contact_language_stats
    return if runtime_events_suppressed?

    conversation&.reload
    reopen_conversation
    conversation&.dispatch_deferred_conversation_created!
    Rails.configuration.dispatcher.async_dispatcher.dispatch(MESSAGE_CREATED, Time.zone.now, message: self, performed_by: Current.executed_by)
    update_waiting_since
    sync_related_touches
    execute_message_template_hooks
    enqueue_smart_auto_tagging
  end

  def clear_whatsapp_hydration_flag
    purge_pending_hydration_blob!
    @whatsapp_hydrated_from_placeholder = false
    self.defer_update_event = false
  end

  def whatsapp_unavailable_placeholder_attributes?(attrs)
    truthy_content_attribute?(attrs['whatsapp_unavailable_message']) ||
      (truthy_content_attribute?(attrs['is_unsupported']) && attrs['whatsapp_message_type'].to_s == 'unsupported')
  end

  def whatsapp_placeholder_blocked_by_state?(attrs)
    truthy_content_attribute?(attrs['deleted']) ||
      truthy_content_attribute?(attrs['external_echo']) ||
      truthy_content_attribute?(attrs['edited']) ||
      attrs['whatsapp_history_original_type'].to_s == 'media_placeholder' ||
      WHATSAPP_PLACEHOLDER_STATE_KEYS.any? { |key| attrs[key].present? }
  end

  def permanent_whatsapp_unsupported_text?(attrs)
    [attrs['whatsapp_error_title'], attrs['whatsapp_error_message'], content].any? do |value|
      value.to_s.match?(PERMANENT_WHATSAPP_UNSUPPORTED_PATTERN)
    end
  end

  def truthy_content_attribute?(value)
    value == true || value.to_s.casecmp?('true')
  end

  def parse_whatsapp_external_time(value)
    Time.zone.parse(value.to_s) if value.present?
  rescue ArgumentError
    nil
  end

  def send_reply
    return unless outgoing?
    return if skip_send_reply
    return enqueue_pending_reply! if track_reply_enqueue || delivery_enqueue_pending?

    enqueue_reply_job
  end

  def enqueue_reply_job
    Outbound::PlaygroundDeliveryPolicy.ensure!(
      conversation: conversation,
      policy: Outbound::PlaygroundDeliveryPolicy.policy_for(conversation: conversation, message: self),
      private_note: private?
    )

    # FIXME: Giving it few seconds for the attachment to be uploaded to the service
    # active storage attaches the file only after commit
    attachments.blank? ? ::SendReplyJob.perform_later(id) : ::SendReplyJob.set(wait: 2.seconds).perform_later(id)
  rescue Outbound::PlaygroundDeliveryPolicy::Blocked => e
    update_columns(status: Message.statuses.fetch('failed'), external_error: e.message) # rubocop:disable Rails/SkipsModelValidations
  end

  def mark_reply_enqueue_pending
    return if !outgoing? || private? || skip_send_reply || runtime_events_suppressed?

    self.additional_attributes = self.class.attributes_hash(additional_attributes).merge(DELIVERY_ENQUEUE_PENDING_KEY => true)
  end

  def delivery_enqueue_pending?
    additional_attributes.is_a?(Hash) && additional_attributes[DELIVERY_ENQUEUE_PENDING_KEY] == true
  end

  def stamp_playground_delivery_policy
    return unless outgoing?

    policy = Outbound::PlaygroundDeliveryPolicy.policy_for(conversation: conversation, message: self)
    return if policy.nil?

    self.additional_attributes = self.class.attributes_hash(additional_attributes).merge(
      Outbound::PlaygroundDeliveryPolicy::ATTRIBUTE_KEY => policy.deep_dup
    )
    return if private?
    return if Outbound::PlaygroundDeliveryPolicy.allowed?(policy, conversation: conversation)

    self.status = :failed
    self.external_error = Outbound::PlaygroundDeliveryPolicy::BLOCKED_MESSAGE
    self.skip_send_reply = true
  end

  def reopen_conversation
    return if conversation.muted? || whatsapp_recoverable_placeholder?
    return reopen_for_incoming_message if incoming?

    reopen_for_manual_human_outgoing if manual_human_outgoing_reopen_candidate?
  end

  def execute_suppressed_after_create_callbacks
    reopen_for_suppressed_live_echo
    mark_pending_conversation_as_open_for_human_response(runtime_events: false)
    update_contact_activity(runtime_events: false)
    refresh_communication_thread
  end

  def reopen_for_suppressed_live_echo
    return if Current.suppress_runtime_events || conversation.muted?

    reopen_for_manual_human_outgoing if manual_human_outgoing_reopen_candidate?
  end

  def reopen_for_incoming_message
    transition_conversation_status!('open', source: 'contact') if conversation.snoozed?
    reopen_resolved_conversation if communication_threads_enabled? || conversation.resolved?
  end

  def reopen_for_manual_human_outgoing
    reopen_resolved_conversation(by_human_outgoing: true) if communication_threads_enabled? || conversation.resolved?
  end

  def manual_human_outgoing_reopen_candidate?
    return false unless public_human_text_reply?
    return false if non_interactive_outgoing_context?

    interactive_ui_human_sender? || live_external_echo_reply?
  end

  def public_human_text_reply?
    human_response? && !private? && !voice_call? && !ai_voice_transcript_turn? && !imported_history_message?
  end

  def non_interactive_outgoing_context?
    Current.api_access_token_authenticated || Current.macro_execution ||
      automated_outbound_message? || scheduled_touch_message?
  end

  def interactive_ui_human_sender?
    Current.interactive_ui_request == true && sender.is_a?(User)
  end

  def live_external_echo_reply?
    return false if json_attribute_blank?(message_attributes_hash(content_attributes)['external_echo'])
    return false if stale_external_echo?

    !recent_in_flight_unsourced_outgoing?
  end

  def stale_external_echo?
    attrs = message_attributes_hash(content_attributes)
    return false if json_attribute_blank?(attrs['external_echo'])

    now = self.class.usec_truncated_time(Time.current)
    external_time = parse_message_attribute_time(attrs['external_created_at'], now: now)
    return false if external_time.blank?

    ingested_time = parse_message_attribute_time(attrs['whatsapp_ingested_at'], now: now) || now
    external_time < (ingested_time - LIVE_ECHO_MAX_AGE)
  end

  def parse_message_attribute_time(value, now: Time.current)
    return if json_attribute_blank?(value)
    return Whatsapp::ProviderTimestamp.time(value, now: now) if provider_epoch_attribute_value?(value)
    return parse_iso8601_attribute_time(value) if value.is_a?(String)

    self.class.usec_truncated_time(value) if value.respond_to?(:in_time_zone)
  rescue ArgumentError, TypeError
    nil
  end

  def parse_iso8601_attribute_time(raw_value)
    match = ISO8601_ATTRIBUTE_TIME_REGEX.match(raw_value.gsub(ASCII_WHITESPACE_TRIM_REGEX, ''))
    return unless match

    year, mon, day = match.values_at(:year, :mon, :day).map(&:to_i)
    return unless Date.valid_date?(year, mon, day, Date::GREGORIAN)

    build_iso8601_attribute_time(match, year, mon, day)
  end

  def build_iso8601_attribute_time(match, year, mon, day)
    parts = [year, mon, day, *match.values_at(:hour, :min, :sec).map(&:to_i)]
    delta = iso8601_usec_delta(match[:frac])
    zone = Time.zone || ActiveSupport::TimeZone['UTC']
    base = match[:tz].blank? ? pg_compatible_local_time(zone, parts) : Time.new(*parts, iso8601_offset_seconds(match)).utc
    (base + delta).in_time_zone(zone) if base
  end

  def pg_compatible_local_time(zone, parts)
    local_utc = Time.utc(*parts)
    key = [zone.tzinfo.name, local_utc.strftime('%04Y-%m-%dT%H:%M:%S')]
    cache = (@pg_local_times ||= {})
    cache.fetch(key) { cache[key] = query_pg_local_time(key[1], key[0]) }
  rescue ActiveRecord::ActiveRecordError, PG::Error
    local_utc - pg_local_utc_offset(zone.tzinfo, local_utc)
  end

  def query_pg_local_time(local_ts, tz_name)
    sql = self.class.send(:sanitize_sql_array, [PG_LOCAL_EPOCH_SQL, local_ts, local_ts, tz_name])
    epoch = self.class.connection.select_value(sql)
    epoch && Time.at(Rational(epoch)).utc
  end

  def pg_local_utc_offset(tzinfo, local_utc)
    periods = tzinfo.periods_for_local(local_utc)
    return periods.last.utc_total_offset if periods.any?

    pg_gap_utc_offset(tzinfo, local_utc) || tzinfo.period_for_utc(local_utc).utc_total_offset
  end

  def pg_gap_utc_offset(tzinfo, local_utc)
    sec = local_utc.to_i
    tzinfo.transitions_up_to(local_utc + 2.days, local_utc - 2.days).each do |tr|
      prev_off = tr.previous_offset.utc_total_offset
      return prev_off if sec.between?(tr.at.to_i + prev_off, tr.at.to_i + tr.offset.utc_total_offset - 1)
    end
    nil
  end

  def iso8601_usec_delta(frac)
    return 0r if frac.blank?

    Rational(frac[0, 6].ljust(6, '0').to_i, 1_000_000)
  end

  def iso8601_offset_seconds(match)
    return 0 unless match[:sign]

    minutes = (match[:tz_h].to_i * 60) + match[:tz_m].to_i
    match[:sign] == '-' ? -(minutes * 60) : minutes * 60
  end

  def provider_epoch_attribute_value?(value)
    value.is_a?(Numeric) || value.is_a?(Hash) || value.to_s.match?(/\A\d+\z/)
  end

  def recent_in_flight_unsourced_outgoing?
    recent_unsourced_public_outgoing_candidates.any? do |candidate|
      !echo_or_imported_attributes?(candidate.content_attributes)
    end
  end

  def recent_unsourced_public_outgoing_candidates
    conversation.messages.outgoing
                .where(private: false, source_id: [nil, ''])
                .where.not(id: id)
                .where.not(status: :failed)
                .where('created_at >= ?', 45.seconds.ago)
                .select(:id, :content_attributes)
                .limit(10)
  end

  def echo_or_imported_attributes?(raw_attributes)
    attrs = message_attributes_hash(raw_attributes)
    json_attribute_present?(attrs['external_echo']) || ActiveModel::Type::Boolean.new.cast(attrs['imported_history'])
  end

  def imported_history_message?
    ActiveModel::Type::Boolean.new.cast(message_attributes_hash(content_attributes)['imported_history'])
  end

  def undated_imported_history_message?
    imported_history_message? && json_attribute_blank?(message_attributes_hash(content_attributes)['external_created_at'])
  end

  def contact_activity_updatable?
    sender.is_a?(Contact) && !undated_imported_history_message?
  end

  def mark_pending_conversation_as_open_for_human_response(runtime_events: true)
    return unless runtime_events && captain_pending_conversation? && pending_openable_human_response?

    transition_conversation_status!('open', source: 'system')
  end

  def pending_openable_human_response?
    human_response? && !private? && !scheduled_touch_message? && !imported_history_message? && !stale_external_echo?
  end

  def assign_conversation_to_responding_agent
    return if scheduled_touch_message?

    if private?
      return unless account&.conversation_assign_on_note_or_resolve_enabled?
      return if message_attributes_hash(content_attributes)['automation_rule_id'].present?
    else
      return unless account&.conversation_assign_on_first_reply_enabled? && human_response?
    end
    return unless sender.is_a?(User) && conversation.assignee_id.blank?
    return unless account.users.exists?(id: sender.id)

    conversation.update(assignee: sender)
  end
  public :assign_conversation_to_responding_agent

  def activate_captain_human_control_for_human_response; end

  def scheduled_touch_message?
    touch_content_attributes = message_attributes_hash(content_attributes)
    touch_additional_attributes = message_attributes_hash(additional_attributes)

    json_attribute_present?(touch_content_attributes['touch_id']) || json_attribute_present?(touch_additional_attributes['touch_id'])
  end

  def captain_pending_conversation?
    false
  end

  def reopen_resolved_conversation(by_human_outgoing: false)
    return perform_reopen_transition(by_human_outgoing: by_human_outgoing) if !communication_threads_enabled? && conversation.resolved?

    conversation.restore_attributes if conversation.has_changes_to_save?
    conversation.with_lock do
      communication_thread = conversation.communication_thread
      if communication_thread
        communication_thread.with_lock { reopen_locked_conversation(communication_thread, by_human_outgoing: by_human_outgoing) }
      elsif conversation.resolved?
        perform_reopen_transition(by_human_outgoing: by_human_outgoing)
      end
    end
  end

  def reopen_locked_conversation(communication_thread, by_human_outgoing: false)
    return unless conversation.resolved?

    communication_thread.update!(session_started_at: communication_session_started_at) if communication_thread.resolved?
    perform_reopen_transition(by_human_outgoing: by_human_outgoing)
  end

  # A reply to a closed notification conversation keeps the notification in view. It was sent while the thread was closed, so
  # a session that starts at the reply would hide it from the default thread view (the session filter); the session starts
  # at the oldest automated message that nothing has answered yet instead.
  def communication_session_started_at
    return created_at unless conversation.automated_outbound_conversation?

    [unanswered_automated_message_created_at, created_at].compact.min
  end

  # The conversation's latest public messages, newest first, up to the first one that is not an automated outbound message
  # (an incoming message, or a reply of an agent or a bot, answers the notifications before it).
  def unanswered_automated_message_created_at
    latest_messages = conversation.messages.where.not(id: id)
                                  .where(message_type: %i[incoming outgoing], private: false)
                                  .reorder(id: :desc).limit(UNANSWERED_AUTOMATED_LOOKBACK).to_a
    latest_messages.take_while(&:automated_outbound_message?).last&.created_at
  end

  def perform_reopen_transition(by_human_outgoing: false)
    return transition_conversation_status!('open', source: 'system') if by_human_outgoing
    return transition_conversation_status!('pending', source: 'contact') if bot_reopen_pending_candidate?

    Current.executed_by = sender if conversation.inbox.api? && reopened_by_contact?
    transition_conversation_status!('open', source: reopened_by_contact? ? 'contact' : 'system')
  end

  def bot_reopen_pending_candidate?
    conversation.inbox.active_bot? && !conversation.group_conversation?
  end

  def transition_conversation_status!(target_status, source: 'system')
    Conversations::StatusTransitionService.new(
      conversation: conversation,
      params: { status: target_status },
      actor: Current.user || Current.executed_by || status_transition_sender_actor,
      source: source
    ).perform
  end

  def status_transition_sender_actor
    sender if reopened_by_contact? || sender.is_a?(User)
  end

  def reopened_by_contact?
    incoming? && !private? && Current.user.class != sender.class && sender.instance_of?(Contact)
  end

  def execute_message_template_hooks
    ::MessageTemplates::HookExecutionService.new(message: self).perform
  end

  def ensure_communication_thread_for_create_event
    return unless communication_threads_enabled?
    return if conversation.blank? || conversation.communication_thread.present?

    refresh_communication_thread
  end

  def sync_related_touches
    return if private? || activity? || whatsapp_recoverable_placeholder?

    Reminders::SyncConversationTimingService.new(
      conversation: conversation,
      exclude_touch_id: self.class.attributes_hash(content_attributes)['touch_id']
    ).perform
  end

  def validate_attachments_limit(_attachment)
    errors.add(:attachments, message: 'exceeded maximum allowed') if attachments.size >= NUMBER_OF_PERMITTED_ATTACHMENTS
  end

  def set_conversation_activity
    return if undated_imported_history_message? || preserve_conversation_activity

    activity_time = created_at || Time.current
    current_activity = conversation[:last_activity_at]
    return if current_activity.present? && current_activity >= activity_time

    # Among the person's conversations of the same status, updated_at decides which one is in front and reports a change
    # of the whole person (Conversations::CommunicationThreadResolver.front_first). A message that only records a change
    # of the person keeps it, or the least active channel would come in front of its equals.
    columns = { last_activity_at: activity_time }
    columns[:updated_at] = Time.current unless preserve_conversation_updated_at
    advance_conversation_activity_columns!(activity_time, columns)
  end

  def advance_conversation_activity_columns!(activity_time, columns)
    table = Conversation.arel_table
    rows = Conversation.where(id: conversation.id)
                       .where(table[:last_activity_at].eq(nil).or(table[:last_activity_at].lt(activity_time)))
                       .update_all(columns) # rubocop:disable Rails/SkipsModelValidations
    return unless rows.positive?

    conversation.assign_attributes(columns)
    conversation.clear_attribute_changes(columns.keys)
  end

  def refresh_communication_thread
    return unless communication_threads_enabled?

    thread = conversation&.refresh_communication_thread!
    conversation&.association(:communication_thread_conversation)&.reset
    conversation&.association(:communication_thread)&.reset
    thread
  end

  def communication_threads_enabled?
    account&.feature_enabled?('communication_threads')
  end

  def communication_thread_refresh_required?
    communication_threads_enabled? && (
      destroyed? ||
      saved_change_to_conversation_id? ||
      saved_change_to_created_at? ||
      saved_change_to_message_type? ||
      saved_change_to_private?
    )
  end

  def stamp_reaction_actor_watermarks
    Conversations::LastReactionSyncService.stamp_watermarks!(self)
  end

  def sync_conversation_last_reaction
    return if conversation.blank? || !last_reaction_sync_needed?

    Conversations::LastReactionSyncService.new(conversation).perform
  end

  def sync_conversation_last_reaction_on_destroy
    return if conversation.blank? || private? || activity?
    return if conversation.additional_attributes.to_h['last_reaction'].blank?

    Conversations::LastReactionSyncService.new(conversation).perform
  end

  def last_reaction_sync_needed?
    return true if reaction_attributes_changed?

    cached = conversation.additional_attributes.to_h['last_reaction']
    return false if cached.blank?
    return true if saved_change_to_id? && !private? && !activity?

    cached['message_id'].to_i == id && reaction_target_fields_changed?
  end

  def reaction_target_fields_changed?
    saved_change_to_content? || saved_change_to_private? || saved_change_to_message_type? || saved_change_to_content_attributes?
  end

  def reaction_attributes_changed?
    return false unless saved_change_to_content_attributes?

    old_attrs, new_attrs = saved_change_to_content_attributes.map { |v| message_attributes_hash(v) }
    REACTION_CONTENT_ATTRIBUTE_KEYS.any? { |key| old_attrs[key] != new_attrs[key] }
  end

  def reindex_for_search
    return if reaction_only_update?(previous_changes)

    reindex(mode: :async)
  end

  def runtime_events_suppressed?
    skip_runtime_events || Current.suppress_runtime_events
  end
end

Message.prepend_mod_with('Message')
Message.include_mod_with('Concerns::Message')

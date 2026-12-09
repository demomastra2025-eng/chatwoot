class Calls::JournalQuery
  DEFAULT_PER_PAGE = 25
  MAX_PER_PAGE = 50
  UNANSWERED_STATUSES = Calls::JournalEntrySerializer::UNANSWERED_STATUSES
  MISSED_EXACT_STATUSES = %w[missed no_answer no-answer].freeze
  CONTENT_ATTRIBUTES_OBJECT_SQL = <<~SQL.squish.freeze
    (CASE json_typeof(messages.content_attributes)
      WHEN 'object' THEN messages.content_attributes
      WHEN 'string' THEN CASE
        WHEN (messages.content_attributes #>> '{}') IS JSON OBJECT THEN (messages.content_attributes #>> '{}')::json
        ELSE '{}'::json
      END
      ELSE '{}'::json
    END)
  SQL

  def initialize(user:, account:, params: {})
    @user = user
    @account = account
    @params = params || {}
  end

  def perform
    base_scope = filtered_scope(include_missed: false)
    list_scope = missed_only? ? apply_missed_filter(base_scope) : base_scope
    rows = fetch_page_rows(list_scope)
    total_count = list_scope.count
    missed_count = missed_only? ? total_count : apply_missed_filter(base_scope).count

    {
      calls: serialize_rows(rows.first(per_page)),
      meta: build_meta(total_count: total_count, missed_count: missed_count, has_more: rows.size > per_page)
    }
  end

  private

  attr_reader :user, :account, :params

  def fetch_page_rows(scope)
    ordered_scope(scope)
      .includes(:inbox, conversation: [{ contact: { avatar_attachment: :blob } }, :inbox, :communication_thread])
      .offset(offset)
      .limit(per_page + 1)
      .to_a
  end

  def serialize_rows(rows)
    enabled = communication_threads_enabled?
    rows.map { |message| Calls::JournalEntrySerializer.new(message: message, communication_threads_enabled: enabled).perform }
  end

  def build_meta(total_count:, missed_count:, has_more:)
    {
      count: total_count,
      missed_count: missed_count,
      page: page,
      per_page: per_page,
      has_more: has_more
    }
  end

  def filtered_scope(include_missed: true)
    scope = Messages::TimelineVisibility.apply(
      Message.voice_calls.where(account_id: account.id, conversation_id: accessible_conversations.select(:id))
    )
    scope = scope.where(inbox_id: inbox_id) if inbox_id.present?
    scope = apply_search_filter(scope) if search_query.present?
    scope = apply_missed_filter(scope) if include_missed && missed_only?
    scope
  end

  def accessible_conversations
    @accessible_conversations ||= begin
      scope = account.conversations.where(inbox_id: allowed_inbox_ids)
      Conversations::PermissionFilterService.new(scope, user, account).perform
    end
  end

  def allowed_inbox_ids
    base = administrator? ? account.inboxes : user.inboxes.where(account_id: account.id)
    base = base.where(id: inbox_id) if inbox_id.present?
    base.select(:id)
  end

  def administrator?
    account_user = AccountUser.find_by(account_id: account.id, user_id: user.id)
    account_user&.administrator? == true
  end

  def apply_missed_filter(scope)
    status_sql = "BTRIM(LOWER(COALESCE(#{CONTENT_ATTRIBUTES_OBJECT_SQL} -> 'data' ->> 'status', '')))"
    direction_sql = "BTRIM(LOWER(COALESCE(#{CONTENT_ATTRIBUTES_OBJECT_SQL} -> 'data' ->> 'call_direction', '')))"
    sql = [
      "(#{direction_sql} = 'inbound' AND #{status_sql} IN (:unanswered))",
      "(#{direction_sql} NOT IN ('inbound', 'outbound') AND messages.message_type = :incoming AND #{status_sql} IN (:unanswered))",
      "#{status_sql} IN (:missed_exact)"
    ].join(' OR ')

    scope.where(
      sql,
      unanswered: UNANSWERED_STATUSES,
      missed_exact: MISSED_EXACT_STATUSES,
      incoming: Message.message_types[:incoming]
    )
  end

  def apply_search_filter(scope)
    conditions, bind = build_search_conditions
    scope.joins(conversation: :contact).where(conditions.join(' OR '), bind)
  end

  def build_search_conditions
    pattern = "%#{ActiveRecord::Base.sanitize_sql_like(search_query)}%"
    conditions = text_search_conditions
    bind = { pattern: pattern }

    digits = search_query.gsub(/[^0-9]/, '')
    if digits.length >= 3
      conditions.concat(digit_search_conditions)
      bind[:digits_pattern] = "%#{ActiveRecord::Base.sanitize_sql_like(digits)}%"
    end

    [conditions, bind]
  end

  def text_search_conditions
    [
      'contacts.name ILIKE :pattern',
      'contacts.phone_number ILIKE :pattern',
      'contacts.email ILIKE :pattern',
      "COALESCE(#{CONTENT_ATTRIBUTES_OBJECT_SQL} -> 'data' ->> 'from_number', '') ILIKE :pattern",
      "COALESCE(#{CONTENT_ATTRIBUTES_OBJECT_SQL} -> 'data' ->> 'to_number', '') ILIKE :pattern",
      "COALESCE(#{CONTENT_ATTRIBUTES_OBJECT_SQL} -> 'data' ->> 'transcript_summary', '') ILIKE :pattern"
    ]
  end

  def digit_search_conditions
    obj = CONTENT_ATTRIBUTES_OBJECT_SQL
    [
      "REGEXP_REPLACE(COALESCE(contacts.phone_number, ''), '[^0-9]', '', 'g') LIKE :digits_pattern",
      "REGEXP_REPLACE(COALESCE(#{obj} -> 'data' ->> 'from_number', ''), '[^0-9]', '', 'g') LIKE :digits_pattern",
      "REGEXP_REPLACE(COALESCE(#{obj} -> 'data' ->> 'to_number', ''), '[^0-9]', '', 'g') LIKE :digits_pattern"
    ]
  end

  def ordered_scope(scope)
    if sort_ascending?
      scope.reorder('messages.created_at ASC', 'messages.id ASC')
    else
      scope.reorder('messages.created_at DESC', 'messages.id DESC')
    end
  end

  def communication_threads_enabled?
    return @communication_threads_enabled if defined?(@communication_threads_enabled)

    @communication_threads_enabled = account.feature_enabled?('communication_threads')
  end

  def inbox_id
    params[:inbox_id].presence&.to_i
  end

  def missed_only?
    ActiveModel::Type::Boolean.new.cast(params[:missed_only].presence || params[:waiting_for_callback].presence)
  end

  def search_query
    @search_query ||= params[:q].to_s.strip
  end

  def sort_ascending?
    params[:sort_by].to_s.end_with?('_asc')
  end

  def page
    raw = params[:page].presence&.to_i
    raw&.positive? ? raw : 1
  end

  def per_page
    raw = params[:per_page].presence&.to_i
    return DEFAULT_PER_PAGE unless raw&.positive?

    raw.clamp(1, MAX_PER_PAGE)
  end

  def offset
    (page - 1) * per_page
  end
end

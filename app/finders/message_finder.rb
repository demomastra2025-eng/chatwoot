class MessageFinder
  DEFAULT_LIMIT = 20
  MAX_AFTER_LIMIT = 100
  MAX_BETWEEN_LIMIT = 1000
  DEFAULT_AROUND_LIMIT = 20
  MAX_AROUND_LIMIT = 50

  attr_reader :has_more_before, :has_more_after

  def initialize(conversation, params)
    @conversation = conversation
    @params = params
    @has_more_before = false
    @has_more_after = false
  end

  def perform
    current_messages
  end

  def searchable_scope
    scope = visible_conversation_messages.where(account_id: @conversation.account_id)
    return scope if @params[:filter_internal_messages].blank?

    scope.where.not('private = ? OR message_type = ?', true, 2)
  end

  private

  def conversation_messages
    visible_conversation_messages.includes(
      :conversation,
      { attachments: { file_attachment: :blob } },
      :sender,
      sender: { avatar_attachment: [:blob] }
    )
  end

  def visible_conversation_messages
    Messages::TimelineVisibility.apply(@conversation.messages)
  end

  def messages
    return conversation_messages if @params[:filter_internal_messages].blank?

    conversation_messages.where.not('private = ? OR message_type = ?', true, 2)
  end

  def current_messages
    return messages_around(around_id) if around_id
    return messages_between(after_id, before_id) if after_id && before_id
    return messages_before(before_id) if before_id
    return messages_after(after_id) if after_id

    messages_latest
  end

  def around_id
    value = @params[:around].presence&.to_i
    value if value&.positive?
  end

  def around_limit
    raw = @params[:around_limit].presence&.to_i
    return DEFAULT_AROUND_LIMIT unless raw&.positive?

    raw.clamp(1, MAX_AROUND_LIMIT)
  end

  def after_id
    @params[:after].presence&.to_i
  end

  def before_id
    @params[:before].presence&.to_i
  end

  def messages_around(target_id)
    target = visible_cursor_message(target_id)
    return messages_latest if target.blank?

    before_rows = around_before_rows(target)
    after_rows = around_after_rows(target)
    before_rows + messages.where(id: target.id).to_a + after_rows
  end

  def around_before_rows(target)
    limit = around_limit
    batch = messages_before_cursor(ordered_messages(:desc), target).limit(limit + 1).to_a
    @has_more_before = batch.size > limit
    batch.first(limit).reverse
  end

  def around_after_rows(target)
    limit = around_limit
    batch = messages_after_cursor(ordered_messages(:asc), target, inclusive: false).limit(limit + 1).to_a
    @has_more_after = batch.size > limit
    batch.first(limit)
  end

  def messages_after(message_id)
    batch = ordered_messages(:asc)
            .then { |scope| apply_after_cursor(scope, message_id) }
            .limit(MAX_AFTER_LIMIT + 1)
            .to_a
    @has_more_after = batch.size > MAX_AFTER_LIMIT
    batch.first(MAX_AFTER_LIMIT)
  end

  def messages_before(message_id)
    batch = ordered_messages(:desc)
            .then { |scope| apply_before_cursor(scope, message_id) }
            .limit(DEFAULT_LIMIT + 1)
            .to_a
    @has_more_before = batch.size > DEFAULT_LIMIT
    batch.first(DEFAULT_LIMIT).reverse
  end

  def messages_between(after_message_id, before_message_id)
    ordered_messages(:asc)
      .then { |scope| apply_after_cursor(scope, after_message_id, inclusive: true) }
      .then { |scope| apply_before_cursor(scope, before_message_id) }
      .limit(MAX_BETWEEN_LIMIT)
  end

  def messages_latest
    batch = ordered_messages(:desc).limit(DEFAULT_LIMIT + 1).to_a
    @has_more_before = batch.size > DEFAULT_LIMIT
    @has_more_after = false
    batch.first(DEFAULT_LIMIT).reverse
  end

  def ordered_messages(direction)
    sort_direction = direction == :desc ? 'desc' : 'asc'
    messages.reorder("created_at #{sort_direction}", "id #{sort_direction}")
  end

  def cursor_message(message_id)
    cursor_messages.reorder(nil).select(:id, :created_at).find_by(id: message_id)
  end

  def visible_cursor_message(message_id)
    scope = visible_conversation_messages
    scope = scope.where.not('private = ? OR message_type = ?', true, 2) if @params[:filter_internal_messages].present?
    scope.reorder(nil).select(:id, :created_at).find_by(id: message_id)
  end

  def cursor_messages
    return @conversation.messages if @params[:filter_internal_messages].blank?

    @conversation.messages.where.not('private = ? OR message_type = ?', true, 2)
  end

  def apply_after_cursor(scope, message_id, inclusive: false)
    cursor = cursor_message(message_id)
    return scope.where('messages.id >= ?', message_id) if cursor.blank? && inclusive
    return scope.where('messages.id > ?', message_id) if cursor.blank?

    messages_after_cursor(scope, cursor, inclusive: inclusive)
  end

  def apply_before_cursor(scope, message_id)
    cursor = cursor_message(message_id)
    return scope.where('messages.id < ?', message_id) if cursor.blank?

    messages_before_cursor(scope, cursor)
  end

  def messages_after_cursor(scope, cursor, inclusive: false)
    id_operator = inclusive ? '>=' : '>'
    scope.where(
      "messages.created_at > ? OR (messages.created_at = ? AND messages.id #{id_operator} ?)",
      cursor.created_at,
      cursor.created_at,
      cursor.id
    )
  end

  def messages_before_cursor(scope, cursor)
    scope.where(
      'messages.created_at < ? OR (messages.created_at = ? AND messages.id < ?)',
      cursor.created_at,
      cursor.created_at,
      cursor.id
    )
  end
end

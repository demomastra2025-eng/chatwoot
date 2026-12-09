class CommunicationThreadMessageFinder
  DEFAULT_LIMIT = 20
  MAX_AFTER_LIMIT = 100
  DEFAULT_AROUND_LIMIT = 20
  MAX_AROUND_LIMIT = 50

  attr_reader :has_more_before, :has_more_after

  def initialize(communication_thread:, current_user:, params: {})
    @communication_thread = communication_thread
    @current_user = current_user
    @current_account = communication_thread.account
    @params = params
    @has_more_before = false
    @has_more_after = false
  end

  def perform
    current_messages
  end

  def searchable_scope
    Messages::TimelineVisibility.apply(
      Message.where(
        account_id: communication_thread.account_id,
        conversation_id: accessible_conversations.select(:id)
      )
    )
  end

  private

  attr_reader :communication_thread, :current_user, :current_account, :params

  def current_messages
    return messages_around(around_id) if around_id
    return messages_between(after_id, before_id) if after_id && before_id
    return messages_after(after_id) if after_id
    return messages_before(before_id) if before_id

    latest_messages
  end

  def messages
    @messages ||= Messages::TimelineVisibility
                  .apply(scoped_messages)
                  .includes(
                    :conversation,
                    { inbox: :channel },
                    { attachments: { file_attachment: :blob } },
                    :sender,
                    sender: { avatar_attachment: [:blob] }
                  )
  end

  def scoped_messages
    Message.where(
      account_id: current_account.id,
      conversation_id: accessible_conversations.select(:id)
    )
  end

  def around_id
    value = params[:around].presence&.to_i
    value if value&.positive?
  end

  def around_limit
    raw = params[:around_limit].presence&.to_i
    return DEFAULT_AROUND_LIMIT unless raw&.positive?

    raw.clamp(1, MAX_AROUND_LIMIT)
  end

  def messages_around(target_id)
    target = visible_cursor_message(target_id)
    return latest_messages if target.blank?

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

  def messages_after(after_id)
    after_message = cursor_message(after_id)
    scope = ordered_messages(:asc)
    batch = if after_message.blank?
              operator = include_target? ? '>=' : '>'
              scope.where("messages.id #{operator} ?", after_id).limit(MAX_AFTER_LIMIT + 1).to_a
            else
              messages_after_cursor(scope, after_message, inclusive: include_target?).limit(MAX_AFTER_LIMIT + 1).to_a
            end
    @has_more_after = batch.size > MAX_AFTER_LIMIT
    batch.first(MAX_AFTER_LIMIT)
  end

  def include_target?
    ActiveModel::Type::Boolean.new.cast(params[:include_target])
  end

  def messages_before(before_id)
    before_message = cursor_message(before_id)
    scope = ordered_messages(:desc)
    batch = if before_message.blank?
              scope.where('messages.id < ?', before_id).limit(DEFAULT_LIMIT + 1).to_a
            else
              messages_before_cursor(scope, before_message).limit(DEFAULT_LIMIT + 1).to_a
            end
    @has_more_before = batch.size > DEFAULT_LIMIT
    batch.first(DEFAULT_LIMIT).reverse
  end

  def messages_between(after_id, before_id)
    scope = ordered_messages(:asc)
    scope = apply_after_cursor(scope, after_id, inclusive: true)
    scope = apply_before_cursor(scope, before_id)
    scope.limit(1000)
  end

  def after_id
    params[:after].presence&.to_i
  end

  def before_id
    params[:before].presence&.to_i
  end

  def latest_messages
    batch = messages.reorder('created_at desc', 'id desc').limit(DEFAULT_LIMIT + 1).to_a
    @has_more_before = batch.size > DEFAULT_LIMIT
    @has_more_after = false
    batch.first(DEFAULT_LIMIT).reverse
  end

  def cursor_message(message_id)
    scoped_messages.reorder(nil).find_by(id: message_id)
  end

  def visible_cursor_message(message_id)
    Messages::TimelineVisibility.apply(scoped_messages).reorder(nil).select(:id, :created_at).find_by(id: message_id)
  end

  def ordered_messages(direction)
    sort_direction = direction == :desc ? 'desc' : 'asc'
    messages.reorder("created_at #{sort_direction}", "id #{sort_direction}")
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

  def accessible_conversations
    @accessible_conversations ||= Conversations::PermissionFilterService.new(
      communication_thread.conversations,
      current_user,
      current_account
    ).perform
  end
end

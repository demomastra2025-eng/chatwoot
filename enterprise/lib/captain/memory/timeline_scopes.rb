# frozen_string_literal: true

class Captain::Memory::TimelineScopes
  NOT_SOFT_DELETED_SQL = "LOWER(TRIM(COALESCE((CASE WHEN (messages.content_attributes #>> '{}') IS JSON OBJECT " \
                         "THEN (messages.content_attributes #>> '{}')::jsonb ELSE '{}'::jsonb END)->>'deleted', ''))) " \
                         "IN ('', 'false', 'f', '0', 'off')"

  pattr_initialize [:account!, :contact!, { user: nil, as_of: nil, cutoff_message_id: nil }]

  def messages_scope(channel_filter: nil)
    return Message.none if contact_conversation_ids.empty?

    scope = Message.where(account_id: @account.id, conversation_id: contact_conversation_ids, private: false)
                   .where(message_type: [:incoming, :outgoing, :template])
                   .where(NOT_SOFT_DELETED_SQL)
                   .includes(:attachments, inbox: :channel)
    scope = apply_message_channel_filter(scope, channel_filter)
    apply_message_as_of_bound(scope)
  end

  def telephony_calls_scope
    scope = join_call_links(Telephony::CallSession.where(account_id: @account.id, contact_id: @contact.id), 'LEFT OUTER', 'telephony_call_sessions')
            .where('telephony_call_sessions.inbox_id IS NULL OR call_inboxes.account_id = ?', @account.id)
            .where('telephony_call_sessions.conversation_id IS NULL OR (call_conversations.id IS NOT NULL ' \
                   "AND call_contact_inboxes.id IS NOT NULL AND #{valid_call_link_sql('telephony_call_sessions')})",
                   acc_id: @account.id, contact_id: @contact.id)
    apply_user_telephony_scope(apply_telephony_as_of_bound(scope))
      .includes(:inbox, :contact, :number_binding, :agent_binding, conversation: [:inbox, :contact, :contact_inbox])
  end

  def legacy_calls_scope
    return Call.none unless defined?(Call)

    scope = join_call_links(Call.where(account_id: @account.id, contact_id: @contact.id), 'INNER', 'calls')
            .where("call_inboxes.account_id = :acc_id AND #{valid_call_link_sql('calls')}", acc_id: @account.id, contact_id: @contact.id)
    apply_user_legacy_calls_scope(apply_legacy_as_of_bound(scope)).includes(:inbox, :contact, conversation: [:inbox, :contact, :contact_inbox])
  end

  def valid_call_record?(call_record)
    return false if call_record.blank?
    return valid_telephony_session?(call_record) if call_record.is_a?(Telephony::CallSession)
    return valid_legacy_call?(call_record) if defined?(Call) && call_record.is_a?(Call)

    false
  end

  def conversation_accessible?(conversation)
    return false if conversation.blank?
    return true if unrestricted_user?
    return false unless operator_has_access?

    contact_conversation_ids.include?(conversation.id)
  end

  def unrestricted_user?
    return true if @user.nil?
    return @user.external_agent? && @user.account_id == @account.id if defined?(Captain::Assistant) && @user.is_a?(Captain::Assistant)

    operator_account_user&.role == 'administrator' && operator_account_user.custom_role_id.blank?
  end

  def operator_has_access?
    @user.is_a?(User) && operator_account_user.present?
  end

  def user_can_view_unlinked_inbox_calls?
    operator_has_access? && (operator_account_user.custom_role_id.blank? || Array(operator_account_user.permissions).include?('conversation_manage'))
  end

  def accessible_inbox_ids
    @accessible_inbox_ids ||= operator_has_access? ? @user.inboxes.where(account_id: @account.id).pluck(:id) : []
  end

  def contact_conversation_ids
    @contact_conversation_ids ||= contact_conversations_scope.pluck(:id)
  end

  def collect_keyset_batches(scope, limit:, cursor_for:, after_cursor:, batch_size:, max_batches:, &) # rubocop:disable Metrics/ParameterLists
    results = []
    cursor = nil
    max_batches.times do
      batch = (cursor ? after_cursor.call(scope, cursor) : scope).limit(batch_size).to_a
      break if batch.empty?

      append_keyset_matches!(results, batch, limit, &)
      break if results.size >= limit || batch.size < batch_size

      cursor = cursor_for.call(batch.last)
    end
    results
  end

  private

  def join_call_links(scope, join_type, table)
    scope.joins("#{join_type} JOIN conversations AS call_conversations ON call_conversations.id = #{table}.conversation_id")
         .joins("#{join_type} JOIN inboxes AS call_inboxes ON call_inboxes.id = #{table}.inbox_id")
         .joins("#{join_type} JOIN contact_inboxes AS call_contact_inboxes ON call_contact_inboxes.id = call_conversations.contact_inbox_id")
  end

  def valid_call_link_sql(table)
    "call_conversations.account_id = :acc_id AND call_conversations.contact_id = :contact_id AND call_conversations.inbox_id = #{table}.inbox_id " \
      'AND call_contact_inboxes.inbox_id = call_conversations.inbox_id AND call_contact_inboxes.contact_id = call_conversations.contact_id'
  end

  def valid_telephony_session?(call_record)
    call_record.contact_id == @contact.id && call_record.tenant_links_match?(@account)
  end

  def valid_legacy_call?(call_record)
    conv = call_record.conversation
    records = [call_record, call_record.inbox, call_record.contact, conv, conv&.inbox, conv&.contact]
    return false unless records.all? { |r| r.present? && r.account_id == @account.id }

    valid_legacy_links?(call_record, conv) && valid_contact_inbox?(conv)
  end

  def valid_legacy_links?(call_record, conv)
    call_record.contact_id == @contact.id && conv.contact_id == @contact.id && conv.inbox_id == call_record.inbox_id
  end

  def valid_contact_inbox?(conv)
    ci = conv.contact_inbox
    ci.present? && ci.inbox_id == conv.inbox_id && ci.contact_id == conv.contact_id
  end

  def contact_conversations_scope
    base = @account.conversations.where(contact_id: @contact.id)
    return base if @user.nil?

    Conversations::PermissionFilterService.new(base, @user, @account).perform
  end

  def apply_message_channel_filter(scope, channel_filter)
    return scope if channel_filter.blank?
    return scope.none if channel_filter == 'звонок'
    return apply_whatsapp_or_sms_filter(scope, channel_filter) if %w[whatsapp sms].include?(channel_filter)
    return apply_fallback_chat_channel_filter(scope) if channel_filter == 'чат'

    types = Captain::Memory::MessageClassifier.channel_types_for(channel_filter)
    types.empty? ? scope.none : scope.joins(:inbox).where(inboxes: { account_id: @account.id, channel_type: types })
  end

  def apply_whatsapp_or_sms_filter(scope, channel_filter)
    wa_medium = Channel::TwilioSms.media.fetch('whatsapp')
    exists_op = channel_filter == 'whatsapp' ? 'EXISTS' : 'NOT EXISTS'
    direct_types = channel_filter == 'whatsapp' ? %w[Channel::Whatsapp Channel::WhatsappWeb] : ['Channel::Sms']
    scope.joins(:inbox).where(
      'inboxes.account_id = :acc_id AND (inboxes.channel_type IN (:types) OR ' \
      "(inboxes.channel_type = 'Channel::TwilioSms' AND #{exists_op} " \
      '(SELECT 1 FROM channel_twilio_sms WHERE channel_twilio_sms.id = inboxes.channel_id AND channel_twilio_sms.medium = :wa)))',
      acc_id: @account.id, types: direct_types, wa: wa_medium
    )
  end

  def apply_fallback_chat_channel_filter(scope)
    known = Captain::Memory::MessageClassifier::CHANNEL_LABELS.keys - ['call']
    scope.joins(:inbox).where('inboxes.account_id = :id AND (inboxes.channel_type IS NULL OR inboxes.channel_type NOT IN (:k))',
                              id: @account.id, k: known)
  end

  def apply_message_as_of_bound(scope)
    return scope if @as_of.blank?
    return scope.where('(messages.created_at, messages.id) <= (?, ?)', @as_of, @cutoff_message_id) if @cutoff_message_id.present?

    scope.where('messages.created_at <= ?', @as_of)
  end

  def apply_telephony_as_of_bound(scope)
    return scope if @as_of.blank?

    scope.where(
      'COALESCE(telephony_call_sessions.started_at, telephony_call_sessions.created_at) <= :as_of ' \
      'AND telephony_call_sessions.updated_at <= :as_of ' \
      'AND (telephony_call_sessions.ended_at IS NULL OR telephony_call_sessions.ended_at <= :as_of)',
      as_of: @as_of
    )
  end

  def append_keyset_matches!(results, batch, limit)
    batch.each do |record|
      item = yield(record)
      results << item if item.present?
      break if results.size >= limit
    end
  end

  def apply_legacy_as_of_bound(scope)
    @as_of.present? ? scope.where('COALESCE(calls.started_at, calls.created_at) <= :as_of AND calls.updated_at <= :as_of', as_of: @as_of) : scope
  end

  def apply_user_telephony_scope(scope)
    return scope if unrestricted_user?
    return Telephony::CallSession.none unless operator_has_access?

    if user_can_view_unlinked_inbox_calls? && accessible_inbox_ids.any?
      return scope.where(
        'telephony_call_sessions.conversation_id IN (:c) OR ' \
        '(telephony_call_sessions.conversation_id IS NULL AND telephony_call_sessions.inbox_id IN (:i))',
        c: contact_conversation_ids.presence || [-1], i: accessible_inbox_ids
      )
    end

    contact_conversation_ids.any? ? scope.where(conversation_id: contact_conversation_ids) : Telephony::CallSession.none
  end

  def apply_user_legacy_calls_scope(scope)
    return scope if unrestricted_user?
    return Call.none unless operator_has_access? && contact_conversation_ids.any? && accessible_inbox_ids.any?

    scope.where(conversation_id: contact_conversation_ids, inbox_id: accessible_inbox_ids)
  end

  def operator_account_user
    return @operator_account_user if defined?(@operator_account_user)

    @operator_account_user = (@user.is_a?(User) ? AccountUser.find_by(account_id: @account.id, user_id: @user.id) : nil)
  end
end

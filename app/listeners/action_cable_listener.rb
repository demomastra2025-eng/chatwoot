class ActionCableListener < BaseListener # rubocop:disable Metrics/ClassLength
  include Events::Types

  COMMUNICATION_THREAD_FEATURE = 'communication_threads'.freeze

  def notification_created(event)
    notification, account, unread_count, count = extract_notification_and_account(event)
    tokens = [event.data[:notification].user.pubsub_token]
    broadcast(account, tokens, NOTIFICATION_CREATED, {
                notification: notification.push_event_data,
                unread_count: unread_count,
                count: count,
                inbox_notification_enabled: inbox_notification_enabled?(notification)
              })
  end

  def notification_updated(event)
    notification, account, unread_count, count = extract_notification_and_account(event)
    tokens = [event.data[:notification].user.pubsub_token]
    broadcast(account, tokens, NOTIFICATION_UPDATED, { notification: notification.push_event_data, unread_count: unread_count, count: count })
  end

  def notification_deleted(event)
    notification_data = event.data[:notification_data]

    user = User.find_by(id: notification_data[:user_id])
    account = Account.find_by(id: notification_data[:account_id])
    return if user.blank? || account.blank?

    notification_finder = NotificationFinder.new(user, account)
    tokens = [user.pubsub_token]
    broadcast(account, tokens, NOTIFICATION_DELETED, {
                notification: { id: notification_data[:id] },
                unread_count: notification_finder.unread_count,
                count: notification_finder.count
              })
  end

  def account_cache_invalidated(event)
    account = event.data[:account]
    tokens = user_tokens(account, account.agents)

    broadcast(account, tokens, ACCOUNT_CACHE_INVALIDATED, {
                cache_keys: event.data[:cache_keys]
              })
  end

  def message_created(event)
    message, account = extract_message_and_account(event)
    ensure_communication_thread_for_message_broadcast(message)
    conversation = message.conversation
    dashboard_tokens = user_tokens(account, conversation.inbox.members)
    customer_tokens = contact_tokens(conversation.contact_inbox, message)

    broadcast(account, dashboard_tokens, MESSAGE_CREATED, message.push_event_data)
    broadcast(account, customer_tokens, MESSAGE_CREATED, message.external_push_event_data(include_communication_thread: false))
    broadcast_communication_thread_update(conversation, MESSAGE_CREATED, message: message)
  end

  def message_updated(event)
    message, account = extract_message_and_account(event)
    ensure_communication_thread_for_message_broadcast(message)
    conversation = message.conversation
    dashboard_tokens = user_tokens(account, conversation.inbox.members)
    customer_tokens = contact_tokens(conversation.contact_inbox, message)

    broadcast(account, dashboard_tokens, MESSAGE_UPDATED,
              message.push_event_data.merge(previous_changes: message.public_previous_changes(event.data[:previous_changes])))
    broadcast(
      account,
      customer_tokens,
      MESSAGE_UPDATED,
      message.external_push_event_data(include_communication_thread: false).merge(
        previous_changes: message.external_previous_changes(event.data[:previous_changes])
      )
    )
    broadcast_communication_thread_update(conversation, MESSAGE_UPDATED, message: message)
  end

  def first_reply_created(event)
    message, account = extract_message_and_account(event)
    conversation = message.conversation
    tokens = user_tokens(account, conversation.inbox.members)

    broadcast(account, tokens, FIRST_REPLY_CREATED, message.push_event_data)
    broadcast_communication_thread_update(conversation, FIRST_REPLY_CREATED, message: message)
  end

  def conversation_created(event)
    conversation, account = extract_conversation_and_account(event)
    broadcast_conversation_to_dashboard_and_contact(account, conversation, CONVERSATION_CREATED)
    broadcast_communication_thread_update(conversation, CONVERSATION_CREATED)
  end

  def conversation_read(event)
    conversation, account = extract_conversation_and_account(event)
    tokens = conversation_read_tokens(account, conversation)

    broadcast_dashboard_conversation(account, tokens, CONVERSATION_READ, conversation)
    broadcast_communication_thread_update(conversation, CONVERSATION_READ)
  end

  def conversation_status_changed(event)
    conversation, account = extract_conversation_and_account(event)
    broadcast_conversation_to_dashboard_and_contact(account, conversation, CONVERSATION_STATUS_CHANGED)
    broadcast_communication_thread_update(conversation, CONVERSATION_STATUS_CHANGED)
  end

  def conversation_updated(event)
    conversation, account = extract_conversation_and_account(event)
    broadcast_conversation_to_dashboard_and_contact(account, conversation, CONVERSATION_UPDATED)
    broadcast_communication_thread_update(conversation, CONVERSATION_UPDATED)
  end

  # Appointment dispatches after commit. Message snapshots can precede a confirmation,
  # so the status change must refresh its dialogs independently of the next message.
  def appointment_updated(event)
    status_change = event.data[:changed_attributes].to_h['status']
    return if status_change.blank? || status_change.first == status_change.last

    appointment, account = extract_appointment_and_account(event)
    return unless account.feature_enabled?('scheduling')

    conversations = appointment_status_conversations(appointment, account)
    return if conversations.empty?

    broadcast_appointment_status_conversations(account, conversations)
    return unless account.feature_enabled?(COMMUNICATION_THREAD_FEATURE)

    enqueue_appointment_status_threads(account, conversations, appointment)
  end

  def conversation_typing_on(event)
    broadcast_typing_event(event, CONVERSATION_TYPING_ON)
  end

  def conversation_typing_off(event)
    broadcast_typing_event(event, CONVERSATION_TYPING_OFF)
  end

  def assignee_changed(event)
    conversation, account = extract_conversation_and_account(event)
    tokens = user_tokens(account, conversation.inbox.members)

    broadcast_dashboard_conversation(account, tokens, ASSIGNEE_CHANGED, conversation)
    broadcast_communication_thread_update(conversation, ASSIGNEE_CHANGED)
  end

  def team_changed(event)
    conversation, account = extract_conversation_and_account(event)
    tokens = user_tokens(account, conversation.inbox.members)

    broadcast_dashboard_conversation(account, tokens, TEAM_CHANGED, conversation)
    broadcast_communication_thread_update(conversation, TEAM_CHANGED)
  end

  def conversation_contact_changed(event)
    conversation, account = extract_conversation_and_account(event)
    tokens = user_tokens(account, conversation.inbox.members)

    broadcast(account, tokens, CONVERSATION_CONTACT_CHANGED, conversation.push_event_data)
    broadcast_communication_thread_update(conversation, CONVERSATION_CONTACT_CHANGED)
  end

  def contact_created(event)
    contact, account = extract_contact_and_account(event)
    broadcast(account, [account_token(account)], CONTACT_CREATED, contact.push_event_data(include_phone_relations: true))
  end

  def contact_updated(event)
    contact, account = extract_contact_and_account(event)
    broadcast(account, [account_token(account)], CONTACT_UPDATED, contact.push_event_data(include_phone_relations: true))
  end

  def contact_merged(event)
    contact, account = extract_contact_and_account(event)
    broadcast(account, [account_token(account)], CONTACT_MERGED, contact.push_event_data(include_phone_relations: true))
  end

  def contact_deleted(event)
    contact_data = event.data[:contact_data]
    account = Account.find_by(id: contact_data[:account_id])
    return if account.blank?

    broadcast(account, [account_token(account)], CONTACT_DELETED, contact_data)
  end

  def crm_deal_created(event)
    broadcast_crm_deal_event(event, CRM_DEAL_CREATED)
  end

  def crm_deal_updated(event)
    broadcast_crm_deal_event(event, CRM_DEAL_UPDATED)
  end

  def crm_deal_stage_changed(event)
    broadcast_crm_deal_event(event, CRM_DEAL_STAGE_CHANGED)
  end

  def crm_deal_archived(event)
    broadcast_crm_deal_event(event, CRM_DEAL_ARCHIVED)
  end

  def crm_deal_unarchived(event)
    broadcast_crm_deal_event(event, CRM_DEAL_UNARCHIVED)
  end

  def crm_task_created(event)
    broadcast_crm_task_event(event, CRM_TASK_CREATED)
  end

  def crm_task_updated(event)
    broadcast_crm_task_event(event, CRM_TASK_UPDATED)
  end

  def crm_task_archived(event)
    broadcast_crm_task_event(event, CRM_TASK_ARCHIVED)
  end

  def crm_task_unarchived(event)
    broadcast_crm_task_event(event, CRM_TASK_UNARCHIVED)
  end

  def conversation_mentioned(event)
    conversation, account = extract_conversation_and_account(event)
    user = event.data[:user]

    broadcast(account, [user.pubsub_token], CONVERSATION_MENTIONED, conversation.push_event_data)
  end

  private

  def broadcast_conversation_to_dashboard_and_contact(account, conversation, event_name)
    broadcast_dashboard_conversation(account, user_tokens(account, conversation.inbox.members), event_name, conversation)
    broadcast(
      account,
      contact_inbox_tokens(conversation.contact_inbox),
      event_name,
      conversation_broadcast_snapshot(conversation, event_name, external: true),
      external_payload: true
    )
  end

  def broadcast_dashboard_conversation(account, tokens, event_name, conversation)
    return if tokens.blank?

    broadcast(account, tokens, event_name, conversation_broadcast_snapshot(conversation, event_name))
  end

  def conversation_broadcast_snapshot(conversation, event_name, external: false)
    # The broadcast job rebuilds these updates from the latest conversation.
    compact_update = Current.bulk_action_batch && ActionCableBroadcastJob::CONVERSATION_UPDATE_EVENTS.include?(event_name)
    return { id: conversation.display_id, bulk_action_compact: true } if compact_update

    external ? conversation.external_push_event_data : conversation.push_event_data
  end

  def broadcast_typing_event(event, event_name)
    conversation = event.data[:conversation]
    account = conversation.account
    user = event.data[:user]
    tokens = typing_event_listener_tokens(account, conversation, user)
    data = { user: user.push_event_data, is_private: event.data[:is_private] || false }

    broadcast(account, tokens & user_tokens(account, conversation.inbox.members), event_name,
              data.merge(conversation: conversation.push_event_data))
    broadcast(account, tokens & contact_inbox_tokens(conversation.contact_inbox), event_name,
              data.merge(conversation: conversation.external_push_event_data))
  end

  def inbox_notification_enabled?(notification)
    setting = notification.user.notification_settings.find_by(account_id: notification.account_id)
    return true if setting.blank?

    setting.public_send("inbox_#{notification.notification_type}?")
  end

  def conversation_read_tokens(account, conversation)
    candidates = conversation.inbox.members.to_a + Array(conversation.team&.members&.to_a) + account.administrators.to_a
    account_users = account.account_users.where(user_id: candidates.map(&:id)).index_by(&:user_id)
    authorized_conversation_tokens(account, conversation, candidates, account_users)
  end

  def authorized_conversation_tokens(account, conversation, candidates, account_users)
    candidates.uniq.filter_map do |user|
      account_user = account_users[user.id]
      next if account_user.blank?

      user_context = { user: user, account: account, account_user: account_user }
      user.pubsub_token if ConversationPolicy.new(user_context, conversation).show?
    end
  end

  def appointment_status_conversations(appointment, account)
    scope = account.conversations.where(id: appointment.conversation_id)
    scope = scope.or(account.conversations.where(contact_id: appointment.contact_id)) if appointment.contact_id.present?
    scope.includes(:contact, :contact_inbox, inbox: :members, team: :members).to_a
  end

  def broadcast_appointment_status_conversations(account, conversations)
    statuses = Scheduling::AppointmentDialogStatusContextBuilder.new(account: account).for_conversations(conversations)
    tokens_by_conversation_id = appointment_status_tokens(account, conversations)
    conversations.each do |conversation|
      tokens = tokens_by_conversation_id.fetch(conversation.id)
      next if tokens.empty?

      payload = conversation.push_event_data.merge(scheduling_appointment_statuses: statuses.fetch(conversation.id, []))
      broadcast(account, tokens, CONVERSATION_UPDATED, payload)
    end
  end

  def appointment_status_tokens(account, conversations)
    administrators = account.administrators.to_a
    candidates = conversations.to_h { |conversation| [conversation.id, appointment_status_candidates(conversation, administrators)] }
    user_ids = candidates.values.flatten.map(&:id).uniq
    account_users = account.account_users.where(user_id: user_ids).includes(:custom_role).index_by(&:user_id)
    conversations.to_h do |conversation|
      [conversation.id, authorized_conversation_tokens(account, conversation, candidates.fetch(conversation.id), account_users)]
    end
  end

  def enqueue_appointment_status_threads(account, conversations, appointment)
    thread_ids = CommunicationThreadConversation.where(account_id: account.id, conversation_id: conversations.map(&:id))
                                                .distinct.pluck(:communication_thread_id)
    return if thread_ids.empty?

    threads_scope = CommunicationThread.where(account_id: account.id, id: thread_ids)
    # rubocop:disable Rails/SkipsModelValidations
    threads_scope.update_all(['updated_at = GREATEST(updated_at, ?)', appointment.updated_at || Time.current])
    # rubocop:enable Rails/SkipsModelValidations
    threads_scope.find_each do |thread|
      enqueue_thread_realtime(thread, source_conversation_id: nil, source_event: APPOINTMENT_UPDATED)
    end
  end

  def appointment_status_candidates(conversation, administrators)
    conversation.inbox.members.to_a + Array(conversation.team&.members&.to_a) + administrators
  end

  def account_token(account)
    "account_#{account.id}"
  end

  def broadcast_communication_thread_update(conversation, source_event, message: nil)
    return unless communication_thread_realtime_enabled?(conversation, message)

    enqueue_communication_thread_realtime(conversation, source_event, message)
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotFound => e
    Rails.logger.warn("[CommunicationThreads] realtime refresh skipped conversation=#{conversation&.id}: #{e.class}: #{e.message}")
  end

  def enqueue_communication_thread_realtime(conversation, source_event, message)
    communication_thread = conversation.communication_thread || conversation.refresh_communication_thread!
    return if communication_thread.blank?

    enqueue_thread_realtime(communication_thread, source_conversation_id: conversation.id, source_event: source_event, message: message)
  end

  def enqueue_thread_realtime(communication_thread, source_conversation_id:, source_event:, message: nil)
    if message.nil?
      seq_key = CommunicationThreads::RealtimeUpdateJob.coalesce_seq_key(
        communication_thread.id,
        source_conversation_id,
        source_event
      )
      Redis::Alfred.incr(seq_key)
      Redis::Alfred.expire(seq_key, 10)
    end

    CommunicationThreads::RealtimeUpdateJob.perform_later(
      **{
        communication_thread_id: communication_thread.id,
        source_conversation_id: source_conversation_id,
        source_event: source_event,
        message_id: message&.id,
        performer_id: Current.user&.id
      }.compact
    )
  end

  def aggregate_activity_message?(message)
    message&.additional_attributes.to_h['communication_thread_event_id'].present?
  end

  def communication_thread_realtime_enabled?(conversation, message)
    return false if conversation.blank?
    return false if conversation.skip_communication_thread_realtime
    return false if aggregate_activity_message?(message)

    conversation.account.feature_enabled?(COMMUNICATION_THREAD_FEATURE)
  end

  def ensure_communication_thread_for_message_broadcast(message)
    conversation = message_communication_thread_conversation(message)
    return if conversation.blank?

    communication_thread = conversation.communication_thread || conversation.refresh_communication_thread!
    reset_communication_thread_associations(conversation) if communication_thread.present?
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotFound => e
    Rails.logger.warn("[CommunicationThreads] message payload refresh skipped message=#{message&.id}: #{e.class}: #{e.message}")
  end

  def message_communication_thread_conversation(message)
    return if message.blank?

    conversation = message.conversation
    return if conversation.blank?
    return unless conversation.account.feature_enabled?(COMMUNICATION_THREAD_FEATURE)

    conversation
  end

  def reset_communication_thread_associations(conversation)
    conversation.association(:communication_thread_conversation).reset
    conversation.association(:communication_thread).reset
  end

  def typing_event_listener_tokens(account, conversation, user)
    current_user_token = if user.is_a?(Contact)
                           conversation.contact_inbox.pubsub_token
                         elsif user.respond_to?(:pubsub_token)
                           user.pubsub_token
                         end

    tokens = user_tokens(account, conversation.inbox.members) + [conversation.contact_inbox.pubsub_token]
    current_user_token.present? ? tokens - [current_user_token] : tokens
  end

  def user_tokens(account, agents)
    agent_tokens = agents.pluck(:pubsub_token)
    admin_tokens = account.administrators.pluck(:pubsub_token)
    (agent_tokens + admin_tokens).uniq
  end

  def contact_tokens(contact_inbox, message)
    return [] if message.private?
    return [] if message.activity?
    return [] if contact_inbox.nil?

    contact_inbox_tokens(contact_inbox)
  end

  def contact_inbox_tokens(contact_inbox)
    return [contact_inbox.pubsub_token] unless contact_inbox.hmac_verified?

    contact_inbox.contact.contact_inboxes.where(hmac_verified: true).filter_map(&:pubsub_token)
  end

  def broadcast_crm_deal_event(event, event_name)
    deal = event.data[:deal]
    account = event.data[:account] || deal&.account
    return if account.blank? || deal.blank?

    tokens = ::Crm::Deals::RealtimeRecipients.new(
      account: account,
      deal: deal,
      changes: event.data.dig(:meta, :changes) || {}
    ).tokens
    broadcast(
      account,
      tokens,
      event_name,
      {
        deal: ::Crm::PayloadBuilder.deal(deal),
        meta: event.data[:meta] || {}
      }
    )
  end

  def broadcast_crm_task_event(event, event_name)
    task = event.data[:task]
    account = event.data[:account] || task&.account
    return if account.blank? || task.blank?

    recipients = ::Crm::Tasks::RealtimeRecipients.new(account: account, task: task)
    broadcast_authorized_task_payload(account, recipients, task, event, event_name)
    broadcast_task_invalidation(account, recipients, task, event, event_name)
  end

  def broadcast_authorized_task_payload(account, recipients, task, event, event_name)
    broadcast(
      account,
      recipients.tokens,
      event_name,
      { task_id: task.id, task: ::Crm::PayloadBuilder.task(task), meta: event.data[:meta] || {} }
    )
  end

  def broadcast_task_invalidation(account, recipients, task, event, event_name)
    event_type = event.data.dig(:meta, :event_type).presence || event_name
    broadcast(
      account,
      recipients.relay_tokens,
      event_name,
      { task_id: task.id, meta: { event_type: event_type } },
      include_performer: false
    )
  end

  def broadcast(account, tokens, event_name, data = nil, **options)
    include_performer = options.delete(:include_performer) { true }
    return if tokens.blank?

    data = (data || {}).merge(options)
    payload = data.merge(account_id: account.id)
    # So the frontend knows who performed the action.
    # Useful in cases like conversation assignment for generating a notification with assigner name.
    payload[:performer] = Current.user&.push_event_data if include_performer && Current.user.present?

    job = if Telephony::RealtimeEventQueue.telephony?(event_name, data)
            ::ActionCableBroadcastJob.set(queue: :telephony_realtime)
          else
            ::ActionCableBroadcastJob
          end
    job.perform_later(tokens.uniq, event_name, payload)
  end
end

ActionCableListener.prepend_mod_with('ActionCableListener')

# frozen_string_literal: true

class CommunicationThreads::RealtimeUpdateService # rubocop:disable Metrics/ClassLength
  EVENT_NAME = 'communication_thread.updated'
  FEATURE_NAME = 'communication_threads'

  def initialize(communication_thread_id:, source_event:, source_conversation_id: nil, message_id: nil, performer_id: nil)
    if source_conversation_id.nil? && (source_event != Events::Types::APPOINTMENT_UPDATED || message_id.present?)
      raise ArgumentError, 'Only appointment status refreshes may omit a source conversation'
    end

    @communication_thread_id = communication_thread_id
    @source_conversation_id = source_conversation_id
    @source_event = source_event
    @message_id = message_id
    @performer_id = performer_id
  end

  def perform
    communication_thread = load_communication_thread
    return unless communication_thread.account.feature_enabled?(FEATURE_NAME)

    links = load_links(communication_thread)
    source_conversation = find_source_conversation(communication_thread, links)
    message = source_message(source_conversation, communication_thread.account)
    broadcast_dashboard_updates(communication_thread, links, source_conversation, message)
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotFound => e
    Rails.logger.warn(
      "[CommunicationThreads] realtime refresh retryable failure thread=#{communication_thread_id} " \
      "conversation=#{source_conversation_id}: #{e.class}: #{e.message}"
    )
    raise
  end

  private

  attr_reader :communication_thread_id, :source_conversation_id, :source_event, :message_id, :performer_id

  def load_communication_thread
    CommunicationThread.includes(
      :account, :team, assignee: :avatar_attachment,
                       contact: [:owner, :avatar_attachment, { contact_channel_profiles: :avatar_attachment }]
    ).find(communication_thread_id)
  end

  def load_links(communication_thread)
    links = communication_thread.communication_thread_conversations.includes(
      { conversation: :labels }, { contact_inbox: :channel_profile }, inbox: [:members, :channel]
    ).to_a
    CommunicationThreads::RealtimeRecipientGroups.hydrate_links(links)
  end

  def find_source_conversation(communication_thread, links)
    return if source_conversation_id.nil?

    links.find { |l| l.conversation_id == source_conversation_id }&.conversation ||
      communication_thread.conversations.find(source_conversation_id)
  end

  def source_message(source_conversation, account)
    return if message_id.blank?

    source_conversation.messages.find(message_id).tap do |record|
      record.association(:account).target = account
    end
  end

  def broadcast_dashboard_updates(communication_thread, links, source_conversation, message)
    account = communication_thread.account
    members_by_payload = Hash.new { |hash, key| hash[key] = [] }
    groups = recipient_groups(account, links, source_conversation)
    return if groups.empty?

    read_states = preload_broadcast_context(communication_thread, links, groups)
    groups.each_value do |group|
      payload = recipient_payload(communication_thread, group, source_conversation, message, read_states)
      group[:users].each { |user| members_by_payload[payload] << user.pubsub_token }
    end

    members_by_payload.each { |payload, members| broadcast(account, members, payload) }
  end

  def recipient_payload(communication_thread, group, source_conversation, message, read_states)
    links = group[:links]
    # A status refresh belongs to the dialog. Use a visible channel for each group,
    # never the identity of another inbox the recipient cannot see.
    visible_source = source_conversation || links.first.conversation
    shared_payload = shared_realtime_payload(communication_thread, links, visible_source, message)
    realtime_payload(communication_thread, group, shared_payload, read_states)
  end

  def recipient_groups(account, links, source_conversation)
    CommunicationThreads::RealtimeRecipientGroups.new(account: account, links: links, source_conversation: source_conversation).perform
  end

  def preload_broadcast_context(communication_thread, links, groups)
    account = communication_thread.account
    preload_conversation_directional_timestamps(account, links)
    preload_last_non_activity_messages(communication_thread, links)
    preload_meta_ad_referrals(account, links)
    preload_call_conversation_ids(account, links)
    read_states = batch_read_states(account, links)
    preload_channel_capabilities(communication_thread, links, groups, read_states)
    read_states
  end

  def batch_read_states(account, links)
    Conversations::SharedUnreadStateBatchPreloader.new(account: account, conversation_ids: links.map(&:conversation_id)).perform
  end

  def shared_realtime_payload(communication_thread, links, source_conversation, message)
    payload = thread_identity_payload(communication_thread, links, source_conversation)
              .merge(thread_invariant_state_payload(communication_thread, links))
              .merge(thread_timing_payload(communication_thread, links))
    payload[:message_id] = message&.id
    payload[:message] = message_payload(message, communication_thread) if message.present?
    payload
  end

  def realtime_payload(communication_thread, group, shared_payload, read_states)
    links = group[:links]
    channels = channel_payloads_for_group(group)
    latest_message = latest_non_activity_message(links)
    conversations = links.filter_map(&:conversation)
    shared_payload.merge(
      user_thread_state_payload(channels),
      updated_at: CommunicationThread.effective_updated_at(
        communication_thread,
        last_non_activity_message: latest_message,
        conversations: conversations,
        appointment_updated_at: @scheduling_appointment_updated_at
      ),
      last_non_activity_message: format_last_non_activity_message(communication_thread, latest_message, read_states),
      last_reaction: CommunicationThread.last_reaction_for(
        conversations, session_started_at: communication_thread.session_started_at, last_message: latest_message
      )
    )
  end

  def thread_identity_payload(communication_thread, links, source_conversation)
    {
      id: communication_thread.display_id, communication_thread_id: communication_thread.display_id,
      is_communication_thread: true, meta: thread_meta(communication_thread, links),
      source_event: source_event, conversation_id: source_conversation.display_id,
      conversation_ids: links.map { |link| link.conversation.display_id },
      contact_id: communication_thread.contact_id, inbox_id: source_conversation.inbox_id,
      inbox_name: source_conversation.inbox&.name, contact_inbox_id: source_conversation.contact_inbox_id,
      channel: source_conversation.inbox&.channel_type, medium: thread_medium(source_conversation.inbox)
    }
  end

  def thread_invariant_state_payload(communication_thread, links)
    {
      status: communication_thread.status, priority: communication_thread.priority,
      assignee_id: communication_thread.assignee_id, team_id: communication_thread.team_id,
      labels: label_list(communication_thread, links), scheduling_appointment_statuses: scheduling_appointment_statuses(communication_thread),
      snoozed_until: CommunicationThread.snoozed_until_for(links.filter_map(&:conversation)),
      has_calls: links.any? { |link| (@call_conversation_ids || Set.new).include?(link.conversation_id) }
    }
  end

  def user_thread_state_payload(channels)
    {
      channels: channels, channels_complete: true,
      can_reply: channels.any? { |channel| channel_replyable?(channel) },
      unread_count: channels.sum { |channel| channel[:unread_count].to_i }
    }
  end

  def thread_timing_payload(communication_thread, links)
    timestamps = directional_message_timestamps(communication_thread, links)
    {
      last_activity_at: communication_thread.last_activity_at.to_i, last_incoming_message_at: timestamps[:incoming]&.to_i,
      last_outgoing_message_at: timestamps[:outgoing]&.to_i, timestamp: communication_thread.last_activity_at.to_i,
      session_started_at: communication_thread.session_started_at&.to_i,
      captain_handoff_applied_at: communication_thread.captain_handoff_applied_at&.to_i,
      updated_at: communication_thread.updated_at.to_f
    }
  end

  def message_payload(message, communication_thread)
    message.push_event_data.merge(communication_thread_id: communication_thread.display_id)
  end

  def thread_medium(inbox)
    inbox&.channel.respond_to?(:medium) ? inbox.channel.medium : nil
  end

  # The thread belongs to one person: its name and avatar must not depend on the channel the event came from, or the
  # list row and the dialog header would swap pictures on every event. Per-channel profiles travel in channels[].
  def thread_meta(communication_thread, links = [])
    base_meta = @base_thread_meta ||= {
      sender: communication_thread.contact.push_event_data,
      channel: 'CommunicationThread', assignee: communication_thread.assignee&.push_event_data,
      assignee_type: communication_thread.assignee.present? ? 'User' : nil, team: communication_thread.team&.push_event_data
    }
    referral = meta_ad_referral_for_links(links)
    return base_meta if referral.blank?

    base_meta.merge(meta_ad_referral: referral.summary(communication_thread: communication_thread))
  end

  def preload_call_conversation_ids(account, links)
    @call_conversation_ids = Conversations::CallsOnlyScope.conversation_ids_with_calls(
      account_id: account.id,
      conversations: links.filter_map(&:conversation).uniq
    )
  end

  def preload_meta_ad_referrals(account, links)
    conversation_ids = links.filter_map(&:conversation_id).uniq
    @meta_ad_referrals = if conversation_ids.empty?
                           []
                         else
                           MetaAdReferral
                             .where(account_id: account.id, conversation_id: conversation_ids)
                             .preload(:conversation)
                             .reorder(Arel.sql('COALESCE(received_at, created_at) DESC, id DESC'))
                             .to_a
                         end
  end

  def meta_ad_referral_for_links(links)
    return if @meta_ad_referrals.blank?

    allowed_conversation_ids = links.filter_map(&:conversation_id).to_set
    @meta_ad_referrals.find { |referral| allowed_conversation_ids.include?(referral.conversation_id) }
  end

  def preload_channel_capabilities(communication_thread, links, groups, read_states)
    linked = build_channel_capabilities(
      communication_thread, read_states, links: links, include_unlinked: false
    )
    @linked_channels_by_link_id = links.zip(linked).to_h { |link, payload| [link.id, payload] }
    unlinked_inboxes = unlinked_candidate_inboxes_for(groups)
    @precomputed_unlinked_channels = if unlinked_inboxes.empty?
                                       []
                                     else
                                       build_channel_capabilities(
                                         communication_thread, read_states,
                                         links: [], available_inboxes: unlinked_inboxes, include_unlinked: true
                                       )
                                     end
  end

  def build_channel_capabilities(communication_thread, read_states, links:, include_unlinked:, available_inboxes: [])
    CommunicationThreads::ChannelCapabilitiesBuilder.new(
      links: links, contact: communication_thread.contact, available_inboxes: available_inboxes,
      include_unlinked: include_unlinked, deduplicate_linked: false,
      unread_counts: read_states.unread_counts, last_incoming_message_timestamps: @last_incoming_message_timestamps,
      last_seen_timestamps: read_states.last_seen_timestamps
    ).perform
  end

  def unlinked_candidate_inboxes_for(groups)
    groups.each_value.with_object({}) do |group, map|
      linked_inbox_ids = group[:links].to_set(&:inbox_id)
      group[:available_inboxes].each do |inbox|
        next if linked_inbox_ids.include?(inbox.id)

        map[inbox.id] ||= inbox
      end
    end.values
  end

  def channel_payloads_for_group(group)
    linked = group[:links].map { |link| @linked_channels_by_link_id.fetch(link.id) }
    linked_inbox_ids = group[:links].to_set(&:inbox_id)
    allowed_inbox_ids = group[:available_inboxes].to_set(&:id)
    unlinked = @precomputed_unlinked_channels.select do |channel|
      allowed_inbox_ids.include?(channel[:inbox_id]) && linked_inbox_ids.exclude?(channel[:inbox_id])
    end
    linked + unlinked
  end

  def preload_last_non_activity_messages(communication_thread, links)
    conversation_ids = links.filter_map(&:conversation_id).uniq
    return @last_non_activity_messages_by_conversation_id = {} if conversation_ids.empty?

    scope = non_activity_public_messages_scope(communication_thread, conversation_ids)
    messages = scope.select('DISTINCT ON (messages.conversation_id) messages.*')
                    .reorder(Arel.sql('messages.conversation_id, messages.created_at DESC, messages.id DESC'))
                    .preload(:sender, :attachments, inbox: :channel, conversation: [:contact_inbox, :communication_thread, :campaign])
                    .to_a
    messages.each { |record| record.association(:account).target = communication_thread.account }
    @last_non_activity_messages_by_conversation_id = messages.index_by(&:conversation_id)
  end

  def non_activity_public_messages_scope(communication_thread, conversation_ids)
    scope = Message.where(account_id: communication_thread.account_id, conversation_id: conversation_ids, private: false)
                   .where.not(message_type: Message.message_types[:activity])
    return scope unless communication_thread.session_started_at?

    scope.where('messages.created_at >= ?', communication_thread.session_started_at)
  end

  def latest_non_activity_message(links)
    messages = links.filter_map { |link| (@last_non_activity_messages_by_conversation_id || {})[link.conversation_id] }
    messages.max_by { |candidate| [candidate.created_at, candidate.id] }
  end

  def format_last_non_activity_message(communication_thread, latest, read_states)
    return if latest.blank?

    unread_count = read_states.unread_counts.fetch(latest.conversation_id, 0)
    latest.push_event_data(conversation_unread_count: unread_count).merge(communication_thread_id: communication_thread.display_id)
  end

  def preload_conversation_directional_timestamps(account, links)
    preloader = Conversations::DirectionalMessageTimestampPreloader.new(account: account)
    @conversation_directional_timestamps = preloader.for_conversations(links.filter_map(&:conversation))
    # The reply window is the customer's, not the conversation's, see Conversations::MessageWindowService.
    @last_incoming_message_timestamps = Conversations::MessageWindowService.last_incoming_timestamps(links.filter_map(&:conversation))
  end

  def directional_message_timestamps(communication_thread, links)
    return aggregate_directional_timestamps(links) if defined?(@conversation_directional_timestamps)

    preloader = Conversations::DirectionalMessageTimestampPreloader.new(account: communication_thread.account)
    preloader.for_communication_threads(communication_thread.id => links).fetch(communication_thread.id, {})
  end

  def aggregate_directional_timestamps(links)
    links.each_with_object({}) do |link, result|
      @conversation_directional_timestamps.fetch(link.conversation_id, {}).each do |side, created_at|
        result[side] = created_at if result[side].blank? || created_at > result[side]
      end
    end
  end

  def scheduling_appointment_statuses(communication_thread)
    return @scheduling_appointment_statuses if defined?(@scheduling_appointment_statuses)

    builder = Scheduling::AppointmentDialogStatusContextBuilder.new(account: communication_thread.account)
    @scheduling_appointment_statuses = builder.for_communication_threads([communication_thread]).fetch(communication_thread.id, [])
    @scheduling_appointment_updated_at = builder.max_updated_at_by_record_id[communication_thread.id]
    @scheduling_appointment_statuses
  end

  def channel_replyable?(channel)
    channel[:can_reply] || channel[:can_send_text] || channel[:requires_template] ||
      (channel[:channel] == 'Channel::Voice' && !channel[:disabled])
  end

  # The person's labels: the contact card and the channels this group of recipients can open. The card alone carries
  # labels that no conversation has, so leaving it out would make them vanish from an open dialog.
  def label_list(communication_thread, links)
    linked = links.filter_map(&:conversation).flat_map { |conv| conv.association(:labels).loaded? ? conv.labels.map(&:name) : conv.label_list }
    Labels::UnifiedAssignmentService.normalize(contact_label_list(communication_thread.contact) + linked)
  end

  def contact_label_list(contact)
    @contact_label_list ||= contact.label_list.to_a
  end

  def broadcast(account, members, data)
    payload = data.merge(account_id: account.id)
    payload[:performer] = performer(account).push_event_data if performer(account).present?
    ActionCableBroadcastJob.perform_later(members.uniq, EVENT_NAME, payload)
  end

  def performer(account)
    return @performer if defined?(@performer)
    return @performer = nil if performer_id.blank?

    @performer = account.users.find_by(id: performer_id)
  end
end

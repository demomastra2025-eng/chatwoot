class ConversationFinder # rubocop:disable Metrics/ClassLength
  attr_reader :current_user, :current_account, :params

  DEFAULT_STATUS = 'open'.freeze
  COUNT_RELATION_FILTERS = {
    include_status: true,
    include_inbox: true,
    include_assignee: false,
    include_team: true,
    include_labels: true,
    include_crm_deal_context: true,
    include_scheduling_appointment_context: true,
    include_unread: true,
    include_waiting_for_callback: true,
    include_calls_only: true
  }.freeze
  SORT_OPTIONS = {
    'last_activity_at_asc' => %w[sort_on_last_message_at asc],
    'last_activity_at_desc' => %w[sort_on_last_message_at desc],
    'last_event_activity_at_asc' => %w[sort_on_last_activity_at asc],
    'last_event_activity_at_desc' => %w[sort_on_last_activity_at desc],
    'created_at_asc' => %w[sort_on_created_at asc],
    'created_at_desc' => %w[sort_on_created_at desc],
    'priority_asc' => %w[sort_on_priority asc],
    'priority_desc' => %w[sort_on_priority desc],
    'waiting_since_asc' => %w[sort_on_waiting_since asc],
    'waiting_since_desc' => %w[sort_on_waiting_since desc],
    'priority_desc_created_at_asc' => %w[sort_on_priority_created_at desc],

    # To be removed in v3.5.0
    'latest' => %w[sort_on_last_message_at desc],
    'sort_on_created_at' => %w[sort_on_created_at asc],
    'sort_on_priority' => %w[sort_on_priority desc],
    'sort_on_waiting_since' => %w[sort_on_waiting_since asc]
  }.with_indifferent_access
  # assumptions
  # inbox_id if not given, take from all conversations, else specific to inbox
  # assignee_type if not given, take 'all'
  # conversation_status if not given, take 'open'

  # response of this class will be of type
  # {conversations: [array of conversations], count: {open: count, resolved: count}}

  # params
  # assignee_type, inbox_id, :status

  def initialize(current_user, params, current_account = current_user.account)
    @current_user = current_user
    @current_account = current_account
    @is_admin = current_account.account_users.find_by(user_id: current_user.id)&.administrator?
    @params = params
  end

  def perform
    set_up

    count = include_meta? ? conversation_counts : {}

    filter_by_assignee_type
    filter_by_awaiting_reply

    {
      conversations: conversations,
      count: count
    }
  end

  def perform_meta_only
    set_up

    { count: conversation_counts }
  end

  # Returns the full permission-filtered list scope without loading pages or
  # conversation content. Used by bounded server-side bulk selection.
  def selection_scope
    set_up
    filter_by_assignee_type
    filter_by_awaiting_reply
    @conversations
  end

  private

  def set_up
    set_inboxes
    set_team
    set_assignee_type

    find_all_conversations
    filter_by_status unless params[:q]
    filter_by_team
    filter_by_labels
    filter_by_crm_deal_context
    filter_by_scheduling_appointment_context
    filter_by_unread
    filter_by_waiting_for_callback
    filter_by_calls_only
    filter_by_query
    filter_by_source_id
    filter_by_thread_rows
  end

  def set_inboxes
    @inbox_ids = if params[:inbox_id]
                   assigned_inboxes.where(id: params[:inbox_id])
                 else
                   assigned_inboxes.pluck(:id)
                 end
  end

  # Same rule as User#assigned_inboxes, but for the account the finder was built
  # with: bulk selection runs without Current.account (service and job callers).
  def assigned_inboxes
    @is_admin ? current_account.inboxes : @current_user.inboxes.where(account_id: current_account.id)
  end

  def set_assignee_type
    @assignee_type = params[:assignee_type]
  end

  def set_team
    @team = current_account.teams.find(params[:team_id]) if params[:team_id]
  end

  def find_conversation_by_inbox
    @conversations = current_account.conversations

    return unless params[:inbox_id]

    @conversations = @conversations.where(inbox_id: @inbox_ids)
  end

  def find_all_conversations
    find_conversation_by_inbox
    # Apply permission-based filtering
    @conversations = Conversations::PermissionFilterService.new(
      @conversations,
      current_user,
      current_account
    ).perform
    filter_by_conversation_type if params[:conversation_type]
    @conversations
  end

  def filter_by_awaiting_reply
    return unless ActiveModel::Type::Boolean.new.cast(params[:awaiting_reply].presence || params[:awaitingReply].presence)

    @conversations = Conversations::AwaitingReplyScope.apply_to_conversations(@conversations)
  end

  def filter_by_assignee_type
    case @assignee_type
    when 'me'
      @conversations = @conversations.assigned_to(current_user)
    when 'unassigned'
      @conversations = @conversations.unassigned
    when 'assigned'
      @conversations = @conversations.assigned
    end
    @conversations
  end

  def filter_by_conversation_type
    case @params[:conversation_type]
    when 'mention'
      conversation_ids = current_account.mentions.where(user: current_user).pluck(:conversation_id)
      @conversations = @conversations.where(id: conversation_ids)
    when 'participating'
      @conversations = @conversations.where(id: current_user.participating_conversations.select(:id))
    when 'unattended'
      @conversations = @conversations.unattended
    end
    @conversations
  end

  def filter_by_query
    return unless params[:q]

    allowed_message_types = [Message.message_types[:incoming], Message.message_types[:outgoing]]
    @conversations = conversations.joins(:messages).where('messages.content ILIKE :search', search: "%#{params[:q]}%")
                                  .where(messages: { message_type: allowed_message_types }).includes(:messages)
  end

  def filter_by_status
    return if params[:status] == 'all'

    @conversations = @conversations.where(status: params[:status] || DEFAULT_STATUS)
  end

  def filter_by_team
    if @team
      @conversations = @conversations.where(team: @team)
      return
    end

    @conversations = @conversations.where.not(team_id: nil) if team_scope_any?
  end

  def filter_by_labels
    if params[:labels].present?
      @conversations = Labels::ConversationScope.with_labels(@conversations, params[:labels])
      return
    end

    @conversations = conversations_with_any_label(@conversations) if labels_scope_any?
  end

  def filter_by_crm_deal_context
    @conversations = current_crm_deal_dialog_scope.filter_conversations(@conversations)
  end

  def filter_by_scheduling_appointment_context
    @conversations = current_scheduling_appointment_dialog_scope.filter_conversations(@conversations)
  end

  def filter_by_unread
    @conversations = apply_unread_filter(@conversations)
  end

  def filter_by_waiting_for_callback
    @conversations = apply_waiting_for_callback_filter(@conversations)
  end

  def filter_by_calls_only
    @conversations = apply_calls_only_filter(@conversations)
  end

  def filter_by_source_id
    return unless params[:source_id]

    @conversations = @conversations.joins(:contact_inbox)
    @conversations = @conversations.where(contact_inboxes: { source_id: params[:source_id] })
  end

  # One row per person, as in the list of threads. A text search keeps every conversation that matches.
  def filter_by_thread_rows
    return if params[:q]

    @conversations = Conversations::ThreadRowDeduplicator.apply(@conversations, account: current_account)
  end

  def set_count_for_all_conversations
    assignee_counts_for(@conversations).values_at(:mine_count, :unassigned_count, :all_count)
  end

  def conversation_counts
    filtered_counts = assignee_counts_for(@conversations)

    filtered_counts.merge(
      awaiting_reply_count: Conversations::AwaitingReplyScope.count_conversations(@conversations),
      **calls_stream_meta,
      assignee_counts: assignee_counts_for(base_count_scope),
      unread_counts: unread_counts
    )
  end

  def calls_stream_meta
    accessible = Conversations::PermissionFilterService.new(current_account.conversations, current_user, current_account).perform
    Conversations::CallsStreamMeta.for_conversations(account: current_account, scope: accessible)
  end

  def assignee_counts_for(scope)
    counts = Conversations::AssigneeCountsAggregator.new(scope, user_id: current_user.id).perform

    {
      mine_count: counts[:mine_count],
      assigned_count: counts[:all_count] - counts[:unassigned_count],
      unassigned_count: counts[:unassigned_count],
      all_count: counts[:all_count]
    }
  end

  # Only the team badge is shown in the dashboard, see Conversations::SidebarUnreadCountService.
  def unread_counts
    Conversations::SidebarUnreadCountService.unread_counts_with(teams: team_unread_counts)
  end

  def team_unread_counts
    {}
  end

  def unread_conversation_scope(scope)
    Conversations::UnreadScopeBuilder.new(scope: scope, account: current_account).perform
  end

  def normalize_counts(counts)
    counts.each_with_object({}) do |(key, value), result|
      next if key.blank?

      result[key.to_s] = value
    end
  end

  def include_meta?
    !params.key?(:include_meta) || ActiveModel::Type::Boolean.new.cast(params[:include_meta])
  end

  def scoped_count_relation(filters = {})
    filters = COUNT_RELATION_FILTERS.merge(filters)

    [
      [:include_inbox, method(:apply_inbox_filter)],
      [:include_status, method(:apply_status_count_filter)],
      [:include_team, method(:apply_team_filter)],
      [:include_labels, method(:apply_labels_filter)],
      [:include_crm_deal_context, method(:apply_crm_deal_context_filter)],
      [:include_scheduling_appointment_context, method(:apply_scheduling_appointment_context_filter)],
      [:include_source_id, method(:apply_source_id_filter)],
      [:include_unread, method(:apply_unread_filter)],
      [:include_waiting_for_callback, method(:apply_waiting_for_callback_filter)],
      [:include_calls_only, method(:apply_calls_only_filter)],
      [:include_assignee, method(:apply_assignee_filter)]
    ].reduce(base_count_scope) do |scope, (filter_key, filter_method)|
      filters.fetch(filter_key, true) ? filter_method.call(scope) : scope
    end
  end

  def base_count_scope
    scope = Conversations::PermissionFilterService.new(
      current_account.conversations,
      current_user,
      current_account
    ).perform
    apply_conversation_type_filter(scope)
  end

  def apply_conversation_type_filter(scope)
    case @params[:conversation_type]
    when 'mention'
      conversation_ids = current_account.mentions.where(user: current_user).pluck(:conversation_id)
      scope.where(id: conversation_ids)
    when 'participating'
      scope.where(id: current_user.participating_conversations.select(:id))
    when 'unattended'
      scope.unattended
    else
      scope
    end
  end

  def apply_inbox_filter(scope)
    return scope unless params[:inbox_id]

    scope.where(inbox_id: @inbox_ids)
  end

  def apply_status_filter(scope, status = nil)
    selected_status = status || params[:status]
    return scope if selected_status == 'all'

    scope.where(status: selected_status.presence || DEFAULT_STATUS)
  end

  def apply_status_count_filter(scope)
    return scope if params[:q]

    apply_status_filter(scope)
  end

  def apply_team_filter(scope)
    return scope.where(team: @team) if @team
    return scope.where.not(team_id: nil) if team_scope_any?

    scope
  end

  def apply_labels_filter(scope)
    return Labels::ConversationScope.with_labels(scope, params[:labels]) if params[:labels].present?
    return conversations_with_any_label(scope) if labels_scope_any?

    scope
  end

  def apply_crm_deal_context_filter(scope)
    current_crm_deal_dialog_scope.filter_conversations(scope)
  end

  def apply_scheduling_appointment_context_filter(scope)
    current_scheduling_appointment_dialog_scope.filter_conversations(scope)
  end

  def apply_unread_filter(scope)
    return scope unless unread_only?

    scope.where(id: unread_conversation_scope(scope).reselect('conversations.id'))
  end

  def apply_waiting_for_callback_filter(scope)
    return scope unless waiting_for_callback_only?

    scope.where(
      "COALESCE(conversations.additional_attributes ->> 'waiting_for_callback', " \
      "conversations.custom_attributes ->> 'waiting_for_callback') = 'true'"
    )
  end

  def apply_calls_only_filter(scope)
    return scope unless calls_only?

    Conversations::CallsOnlyScope.apply(scope, account_id: current_account&.id)
  end

  def apply_source_id_filter(scope)
    return scope unless params[:source_id]

    scope.joins(:contact_inbox).where(contact_inboxes: { source_id: params[:source_id] })
  end

  def apply_assignee_filter(scope)
    case @assignee_type
    when 'me'
      scope.assigned_to(current_user)
    when 'unassigned'
      scope.unassigned
    when 'assigned'
      scope.assigned
    else
      scope
    end
  end

  def crm_pipeline_id
    params[:crm_pipeline_id].presence || params[:crmPipelineId].presence
  end

  def crm_stage_id
    params[:crm_stage_id].presence || params[:crmStageId].presence
  end

  def scheduling_appointment_status
    params[:appointment_status].presence || params[:appointmentStatus].presence
  end

  def labels_scope_any?
    (params[:labels_scope].presence || params[:labelsScope].presence).to_s == 'any'
  end

  def team_scope_any?
    (params[:team_scope].presence || params[:teamScope].presence).to_s == 'any'
  end

  def unread_only?
    ActiveModel::Type::Boolean.new.cast(
      params[:unread].presence || params[:unread_only].presence || params[:unreadOnly].presence
    )
  end

  def waiting_for_callback_only?
    ActiveModel::Type::Boolean.new.cast(
      params[:waiting_for_callback].presence || params[:waitingForCallback].presence
    )
  end

  def calls_only?
    ActiveModel::Type::Boolean.new.cast(
      params[:calls_only].presence || params[:callsOnly].presence
    )
  end

  # The label is on the conversation or on its contact (labels belong to the person).
  def conversations_with_any_label(scope)
    Labels::ConversationScope.with_any_label(scope)
  end

  def current_crm_deal_dialog_scope
    crm_deal_dialog_scope(pipeline_id: crm_pipeline_id, stage_id: crm_stage_id)
  end

  def crm_deal_dialog_scope(pipeline_id: nil, stage_id: nil)
    Crm::DealDialogScopeBuilder.new(
      account: current_account,
      pipeline_id: pipeline_id,
      stage_id: stage_id
    )
  end

  def current_scheduling_appointment_dialog_scope
    scheduling_appointment_dialog_scope(status: scheduling_appointment_status)
  end

  def scheduling_appointment_dialog_scope(status: nil)
    Scheduling::AppointmentDialogScopeBuilder.new(
      account: current_account,
      status: status
    )
  end

  def search_query_last_message_sort?(sort_by)
    params[:q].present? && sort_by == 'sort_on_last_message_at'
  end

  def current_page
    params[:page] || 1
  end

  def conversations_base_query
    @conversations.includes(
      :taggings, :inbox, { assignee: { avatar_attachment: [:blob] } }, { contact: { avatar_attachment: [:blob] } },
      :team, :conversation_participants, { contact_inbox: :channel_profile }
    )
  end

  def conversations
    @conversations = conversations_base_query

    sort_by, sort_order = SORT_OPTIONS[params[:sort_by]] || SORT_OPTIONS['last_activity_at_desc']
    sort_by, sort_order = SORT_OPTIONS['last_event_activity_at_desc'] if search_query_last_message_sort?(sort_by)
    @conversations = @conversations.send(sort_by, sort_order)

    if params[:updated_within].present?
      @conversations.where('conversations.updated_at > ?', Time.zone.now - params[:updated_within].to_i.seconds)
    else
      @conversations.page(current_page).per(ENV.fetch('CONVERSATION_RESULTS_PER_PAGE', '25').to_i)
    end
  end
end
ConversationFinder.prepend_mod_with('ConversationFinder')

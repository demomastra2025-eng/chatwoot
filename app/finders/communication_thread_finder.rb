class CommunicationThreadFinder # rubocop:disable Metrics/ClassLength
  class InvalidParameter < StandardError; end

  attr_reader :current_user, :current_account, :params

  DEFAULT_STATUS = 'open'.freeze
  RESULTS_PER_PAGE = ENV.fetch('CONVERSATION_RESULTS_PER_PAGE', '25').to_i
  THREAD_RELATION_FILTERS = {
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
    'last_activity_at_asc' => 'last_message_activity_sort_at ASC NULLS LAST, communication_threads.id ASC',
    'last_activity_at_desc' => 'last_message_activity_sort_at DESC NULLS LAST, communication_threads.id DESC',
    'last_event_activity_at_asc' => 'communication_threads.last_activity_at ASC NULLS LAST, communication_threads.id ASC',
    'last_event_activity_at_desc' => 'communication_threads.last_activity_at DESC NULLS LAST, communication_threads.id DESC',
    'latest' => 'last_message_activity_sort_at DESC NULLS LAST, communication_threads.id DESC',
    'created_at_asc' => 'communication_threads.created_at ASC, communication_threads.id ASC',
    'created_at_desc' => 'communication_threads.created_at DESC, communication_threads.id DESC',
    'priority_asc' => [
      'communication_threads.priority ASC NULLS LAST',
      'communication_threads.last_activity_at DESC NULLS LAST',
      'communication_threads.id DESC'
    ].join(', '),
    'priority_desc' => [
      'communication_threads.priority DESC NULLS LAST',
      'communication_threads.last_activity_at DESC NULLS LAST',
      'communication_threads.id DESC'
    ].join(', '),
    'priority_desc_created_at_asc' => [
      'communication_threads.priority DESC NULLS LAST',
      'communication_threads.created_at ASC',
      'communication_threads.id ASC'
    ].join(', '),
    'waiting_since_asc' => [
      'thread_waiting_since_sort_at ASC NULLS LAST',
      'communication_threads.created_at ASC',
      'communication_threads.id ASC'
    ].join(', '),
    'waiting_since_desc' => [
      'thread_waiting_since_sort_at DESC NULLS LAST',
      'communication_threads.created_at ASC',
      'communication_threads.id ASC'
    ].join(', ')
  }.with_indifferent_access
  MESSAGE_SORT_KEYS = %w[last_activity_at_asc last_activity_at_desc latest].freeze
  WAITING_SORT_KEYS = %w[waiting_since_asc waiting_since_desc].freeze
  def self.message_sort?(sort_key)
    MESSAGE_SORT_KEYS.include?(sort_key.to_s)
  end

  def self.with_last_message_activity_sort(relation, conversation_scope)
    relation.joins(<<~SQL.squish).select(Arel.sql(<<~SELECT.squish))
      LEFT JOIN LATERAL (#{last_message_activity_subquery_sql(conversation_scope)}) sort_thread_messages ON TRUE
    SQL
      communication_threads.*,
      COALESCE(sort_thread_messages.last_message_at, communication_threads.created_at) AS last_message_activity_sort_at
    SELECT
  end

  def self.last_message_activity_subquery_sql(conversation_scope)
    accessible_join_sql = if unrestricted_account_conversation_scope?(conversation_scope)
                            ''
                          else
                            conversation_ids_sql = conversation_scope.reselect('conversations.id', 'conversations.account_id').to_sql
                            <<~SQL.squish
                              INNER JOIN (#{conversation_ids_sql}) sort_accessible_conversations
                                ON sort_accessible_conversations.id = sort_thread_links.conversation_id
                               AND sort_accessible_conversations.account_id = sort_thread_links.account_id
                            SQL
                          end

    <<~SQL.squish
      SELECT MAX(sort_latest_messages.created_at) AS last_message_at
      FROM communication_thread_conversations sort_thread_links
      #{accessible_join_sql}
      INNER JOIN LATERAL (#{latest_public_message_sql}) sort_latest_messages ON TRUE
      WHERE sort_thread_links.communication_thread_id = communication_threads.id
        AND sort_thread_links.account_id = communication_threads.account_id
    SQL
  end

  def self.latest_public_message_sql
    <<~SQL.squish
      SELECT messages.created_at
      FROM messages
      WHERE messages.conversation_id = sort_thread_links.conversation_id
        AND messages.account_id = sort_thread_links.account_id
        AND messages.private = FALSE
        AND messages.message_type != #{Message.message_types[:activity]}
      ORDER BY messages.created_at DESC
      LIMIT 1
    SQL
  end

  def self.waiting_since_sort_sql(conversation_scope)
    accessible_join_sql = if unrestricted_account_conversation_scope?(conversation_scope)
                            ''
                          else
                            conversation_ids_sql = conversation_scope.reselect('conversations.id').to_sql
                            <<~SQL.squish
                              INNER JOIN (#{conversation_ids_sql}) sort_accessible_conversations
                                ON sort_accessible_conversations.id = sort_waiting_links.conversation_id
                            SQL
                          end

    <<~SQL.squish
      SELECT MIN(sort_waiting_conversations.waiting_since)
      FROM communication_thread_conversations sort_waiting_links
      INNER JOIN conversations sort_waiting_conversations
        ON sort_waiting_conversations.id = sort_waiting_links.conversation_id
       AND sort_waiting_conversations.account_id = communication_threads.account_id
      #{accessible_join_sql}
      WHERE sort_waiting_links.communication_thread_id = communication_threads.id
        AND sort_waiting_links.account_id = communication_threads.account_id
    SQL
  end

  def self.unrestricted_account_conversation_scope?(conversation_scope)
    account_id = conversation_scope.where_values_hash['account_id']
    return false unless account_id.is_a?(Integer)

    conversation_scope.reselect('conversations.id').to_sql ==
      Conversation.where(account_id: account_id).select('conversations.id').to_sql
  end

  def initialize(current_user, params, current_account = current_user.account)
    @current_user = current_user
    @current_account = current_account
    @params = params
  end

  def perform
    set_up
    count = include_meta? ? thread_counts : {}
    filter_by_assignee_type
    filter_by_awaiting_reply

    {
      communication_threads: communication_threads,
      count: count
    }
  end

  def perform_meta_only
    set_up

    { count: thread_counts }
  end

  # Returns the full permission-filtered thread scope without loading pages or
  # thread content. Used by bounded server-side bulk selection.
  def selection_scope
    set_up
    filter_by_assignee_type
    filter_by_awaiting_reply
    @communication_threads
  end

  def perform_sidebar_unread_counts
    validate_params!
    unread_counts
  end

  private

  def set_up
    validate_params!
    find_accessible_threads
    filter_by_status
    filter_by_inbox
    filter_by_team
    filter_by_labels
    filter_by_crm_deal_context
    filter_by_scheduling_appointment_context
    filter_by_unread
    filter_by_waiting_for_callback
    filter_by_calls_only
  end

  def validate_params!
    validate_status!
    validate_sort_by!
  end

  def validate_status!
    status = params[:status]
    return if status.blank? || status == 'all'
    return if CommunicationThread.statuses.key?(status)

    raise InvalidParameter, "Invalid communication thread status: #{status}"
  end

  def validate_sort_by!
    sort_by = params[:sort_by]
    return if sort_by.blank? || SORT_OPTIONS.key?(sort_by)

    raise InvalidParameter, "Invalid communication thread sort_by: #{sort_by}"
  end

  def find_accessible_threads
    @communication_threads = base_thread_scope
  end

  def filter_by_status
    @communication_threads = apply_status_filter(@communication_threads)
  end

  def filter_by_inbox
    @communication_threads = apply_inbox_filter(@communication_threads)
  end

  def filter_by_team
    if params[:team_id].present?
      @communication_threads = @communication_threads.where(team_id: params[:team_id])
      return
    end

    @communication_threads = @communication_threads.where.not(team_id: nil) if team_scope_any?
  end

  def filter_by_labels
    @communication_threads = apply_labels_filter(@communication_threads)
  end

  def filter_by_crm_deal_context
    @communication_threads = current_crm_deal_dialog_scope.filter_communication_threads(@communication_threads)
  end

  def filter_by_scheduling_appointment_context
    @communication_threads = current_scheduling_appointment_dialog_scope.filter_communication_threads(@communication_threads)
  end

  def filter_by_unread
    @communication_threads = apply_unread_filter(@communication_threads)
  end

  def filter_by_waiting_for_callback
    @communication_threads = apply_waiting_for_callback_filter(@communication_threads)
  end

  def filter_by_calls_only
    @communication_threads = apply_calls_only_filter(@communication_threads)
  end

  def filter_by_awaiting_reply
    return unless ActiveModel::Type::Boolean.new.cast(params[:awaiting_reply].presence || params[:awaitingReply].presence)

    @communication_threads = Conversations::AwaitingReplyScope.apply_to_threads(
      @communication_threads, accessible_conversations: accessible_conversations
    )
  end

  def filter_by_assignee_type
    case params[:assignee_type]
    when 'me'
      @communication_threads = @communication_threads.where(assignee_id: current_user.id)
    when 'unassigned'
      @communication_threads = @communication_threads.where(assignee_id: nil)
    when 'assigned'
      @communication_threads = @communication_threads.where.not(assignee_id: nil)
    end
  end

  def set_count_for_all_threads
    counts = aggregate_assignment_counts(@communication_threads, include_unread: true)

    [
      counts[:mine_count],
      counts[:unassigned_count],
      counts[:all_count],
      counts[:mine_unread_count],
      counts[:unassigned_unread_count],
      counts[:all_unread_count]
    ]
  end

  def thread_counts
    mine_count, unassigned_count, all_count, mine_unread_count, unassigned_unread_count, all_unread_count =
      set_count_for_all_threads

    {
      mine_count: mine_count,
      assigned_count: all_count - unassigned_count,
      unassigned_count: unassigned_count,
      all_count: all_count,
      mine_unread_count: mine_unread_count,
      assigned_unread_count: all_unread_count - unassigned_unread_count,
      unassigned_unread_count: unassigned_unread_count,
      all_unread_count: all_unread_count,
      awaiting_reply_count: Conversations::AwaitingReplyScope.count_threads(
        unnested_thread_relation(@communication_threads), accessible_conversations: accessible_conversations
      ),
      **Conversations::CallsStreamMeta.for_threads(account: current_account, scope: accessible_conversations),
      assignee_counts: thread_assignee_counts(mine_count, unassigned_count, all_count),
      unread_counts: unread_counts
    }
  end

  def thread_assignee_counts(mine_count, unassigned_count, all_count)
    if @communication_threads.to_sql == base_thread_scope.to_sql
      return {
        mine_count: mine_count,
        assigned_count: all_count - unassigned_count,
        unassigned_count: unassigned_count,
        all_count: all_count
      }
    end

    assignee_counts_for(base_thread_scope)
  end

  def assignee_counts_for(scope)
    counts = aggregate_assignment_counts(scope)
    mine_count = counts[:mine_count]
    unassigned_count = counts[:unassigned_count]
    all_count = counts[:all_count]

    {
      mine_count: mine_count,
      assigned_count: all_count - unassigned_count,
      unassigned_count: unassigned_count,
      all_count: all_count
    }
  end

  def aggregate_assignment_counts(scope, include_unread: false)
    relation = unnested_thread_relation(scope)
    return basic_assignment_counts(relation) unless include_unread

    # With the unread filter on, every thread of the scope is already unread: recounting would only nest the
    # unread subqueries once more.
    if unread_only?
      counts = basic_assignment_counts(relation)
      return counts.merge(
        all_unread_count: counts[:all_count],
        mine_unread_count: counts[:mine_count],
        unassigned_unread_count: counts[:unassigned_count]
      )
    end

    combined_assignment_and_unread_counts(relation)
  end

  def combined_assignment_and_unread_counts(relation)
    joined_relation = relation.joins(unread_thread_lateral_join_sql)
    all_count, mine_count, unassigned_count, all_unread_count, mine_unread_count, unassigned_unread_count =
      Array(joined_relation.pick(*assignment_count_columns, *unread_assignment_count_columns)).map(&:to_i)

    {
      all_count: all_count,
      mine_count: mine_count,
      unassigned_count: unassigned_count,
      all_unread_count: all_unread_count,
      mine_unread_count: mine_unread_count,
      unassigned_unread_count: unassigned_unread_count
    }
  end

  def unread_thread_lateral_join_sql
    <<~SQL.squish
      LEFT JOIN LATERAL (
        SELECT 1 AS is_unread
        WHERE #{unread_thread_exists_sql}
      ) unread_thread_links ON TRUE
    SQL
  end

  def unread_thread_exists_sql
    unread_convs_sql = Conversations::UnreadScopeBuilder.new(
      scope: accessible_conversations,
      account: current_account
    ).perform.reselect('1').where('conversations.id = unread_ctc.conversation_id').to_sql

    <<~SQL.squish
      EXISTS (
        SELECT 1
        FROM communication_thread_conversations unread_ctc
        WHERE unread_ctc.account_id = #{current_account.id.to_i}
          AND unread_ctc.communication_thread_id = communication_threads.id
          AND EXISTS (#{unread_convs_sql})
      )
    SQL
  end

  def unnested_thread_relation(scope)
    if scope.joins_values.empty? && !scope.distinct_value
      scope.except(:order)
    else
      CommunicationThread.where(id: scope.except(:order).select(:id))
    end
  end

  def basic_assignment_counts(relation)
    all_count, mine_count, unassigned_count = Array(relation.pick(*assignment_count_columns)).map(&:to_i)
    { all_count: all_count, mine_count: mine_count, unassigned_count: unassigned_count }
  end

  def assignment_count_columns
    [
      Arel.sql('COUNT(*)'),
      Arel.sql("COUNT(*) FILTER (WHERE communication_threads.assignee_id = #{current_user.id.to_i})"),
      Arel.sql('COUNT(*) FILTER (WHERE communication_threads.assignee_id IS NULL)')
    ]
  end

  def unread_assignment_count_columns
    unread_filter = 'unread_thread_links.is_unread IS NOT NULL'
    [
      Arel.sql("COUNT(*) FILTER (WHERE #{unread_filter})"),
      Arel.sql("COUNT(*) FILTER (WHERE #{unread_filter} AND communication_threads.assignee_id = #{current_user.id.to_i})"),
      Arel.sql("COUNT(*) FILTER (WHERE #{unread_filter} AND communication_threads.assignee_id IS NULL)")
    ]
  end

  # Only the team badge is shown in the dashboard, see Conversations::SidebarUnreadCountService.
  def unread_counts
    Conversations::SidebarUnreadCountService.unread_counts_with(teams: team_unread_counts)
  end

  def team_unread_counts
    {}
  end

  def unread_thread_scope(scope)
    unnested_thread_relation(scope).where(unread_thread_exists_sql)
  end

  def unread_thread_ids_relation(thread_scope = nil)
    conversation_scope = accessible_conversations
    unless thread_scope.nil?
      scoped_thread_ids = thread_scope.except(:order, :select).select(:id)
      conversation_scope = conversation_scope.where(
        id: CommunicationThreadConversation
          .where(account_id: current_account.id, communication_thread_id: scoped_thread_ids)
          .select(:conversation_id)
      )
    end
    unread_conversations = Conversations::UnreadScopeBuilder.new(
      scope: conversation_scope,
      account: current_account
    ).perform.select(:id)
    thread_ids_for_conversations(unread_conversations)
  end

  def thread_ids_for_conversations(conversations)
    CommunicationThreadConversation
      .where(account_id: current_account.id, conversation_id: conversations)
      .select(:communication_thread_id)
  end

  def normalize_counts(counts)
    counts.each_with_object({}) do |(key, value), result|
      next if key.blank?

      result[key.to_s] = value
    end
  end

  def unread_scoped_thread_relation(filters = {})
    scoped_thread_relation(
      filters.merge(include_unread: false),
      base_scope: unread_thread_scope(base_thread_scope)
    )
  end

  def scoped_thread_relation(filters = {}, base_scope: base_thread_scope)
    filters = THREAD_RELATION_FILTERS.merge(filters)

    [
      [:include_status, method(:apply_status_filter)],
      [:include_inbox, method(:apply_inbox_filter)],
      [:include_team, method(:apply_team_filter)],
      [:include_labels, method(:apply_labels_filter)],
      [:include_crm_deal_context, method(:apply_crm_deal_context_filter)],
      [:include_scheduling_appointment_context, method(:apply_scheduling_appointment_context_filter)],
      [:include_unread, method(:apply_unread_filter)],
      [:include_waiting_for_callback, method(:apply_waiting_for_callback_filter)],
      [:include_calls_only, method(:apply_calls_only_filter)],
      [:include_assignee, method(:apply_assignee_filter)]
    ].reduce(base_scope) do |scope, (filter_key, filter_method)|
      filters[filter_key] ? filter_method.call(scope) : scope
    end
  end

  def base_thread_scope
    CommunicationThread
      .where(account_id: current_account.id)
      .where(id: linked_thread_ids)
  end

  def linked_thread_ids(conversation_ids: nil, inbox_id: nil)
    relation = CommunicationThreadConversation.where(account_id: current_account.id)
    if !conversation_ids.nil?
      relation = relation.where(conversation_id: conversation_ids)
    elsif !self.class.unrestricted_account_conversation_scope?(accessible_conversations)
      relation = relation.where(conversation_id: accessible_conversations.select(:id))
    end
    relation = relation.where(inbox_id: inbox_id) if inbox_id.present?

    relation.select(:communication_thread_id)
  end

  def apply_status_filter(scope, status = nil)
    selected_status = status || params[:status]
    return scope if selected_status == 'all'

    # One person, one status: a person sits in exactly one status tab, the one of the thread itself (the most urgent status
    # of the channels, see Conversations::CommunicationThreadResolver). The statuses of the single channels do not count, or
    # a person who is open in one channel and resolved in another would be in "open" and "resolved" at once.
    scope.where(status: CommunicationThread.statuses.fetch(selected_status.presence || DEFAULT_STATUS))
  end

  def apply_inbox_filter(scope)
    return scope if params[:inbox_id].blank?

    scope.where(id: linked_thread_ids(inbox_id: params[:inbox_id]))
  end

  def apply_team_filter(scope)
    return scope.where(team_id: params[:team_id]) if params[:team_id].present?
    return scope.where.not(team_id: nil) if team_scope_any?

    scope
  end

  def apply_labels_filter(scope)
    return scope.with_labels(params[:labels], accessible_conversations: accessible_conversations) if params[:labels].present?
    return scope.with_any_label(accessible_conversations: accessible_conversations) if labels_scope_any?

    scope
  end

  def apply_crm_deal_context_filter(scope)
    current_crm_deal_dialog_scope.filter_communication_threads(scope)
  end

  def apply_scheduling_appointment_context_filter(scope)
    current_scheduling_appointment_dialog_scope.filter_communication_threads(scope)
  end

  def apply_unread_filter(scope)
    return scope unless unread_only?

    unread_thread_scope(scope)
  end

  def apply_waiting_for_callback_filter(scope)
    return scope unless waiting_for_callback_only?

    matching_conversation_ids = accessible_conversations
                                .where(
                                  "COALESCE(conversations.additional_attributes ->> 'waiting_for_callback', " \
                                  "conversations.custom_attributes ->> 'waiting_for_callback') = 'true'"
                                )
                                .select(:id)
    scope.where(id: linked_thread_ids(conversation_ids: matching_conversation_ids))
  end

  def apply_calls_only_filter(scope)
    return scope unless calls_only?

    matching_conversation_ids = Conversations::CallsOnlyScope.apply(
      accessible_conversations,
      account_id: current_account&.id
    ).select(:id)
    scope.where(id: linked_thread_ids(conversation_ids: matching_conversation_ids))
  end

  def apply_assignee_filter(scope)
    case params[:assignee_type]
    when 'me'
      scope.where(assignee_id: current_user.id)
    when 'unassigned'
      scope.where(assignee_id: nil)
    when 'assigned'
      scope.where.not(assignee_id: nil)
    else
      scope
    end
  end

  def communication_threads
    relation = @communication_threads
    relation = with_last_message_activity_sort(relation) if message_sort?
    relation = with_waiting_since_sort(relation) if waiting_sort?

    relation
      .includes(thread_list_preloads)
      .order(Arel.sql(sort_clause))
      .page(params[:page] || 1)
      .per(RESULTS_PER_PAGE)
  end

  def sort_clause
    SORT_OPTIONS[sort_key]
  end

  def sort_key
    params[:sort_by].presence || 'last_activity_at_desc'
  end

  def message_sort?
    self.class.message_sort?(sort_key)
  end

  def waiting_sort?
    WAITING_SORT_KEYS.include?(sort_key.to_s)
  end

  def with_last_message_activity_sort(relation)
    self.class.with_last_message_activity_sort(relation, accessible_conversations)
  end

  def with_waiting_since_sort(relation)
    sort_sql = self.class.waiting_since_sort_sql(accessible_conversations)

    relation.select(
      Arel.sql("communication_threads.*, (#{sort_sql}) AS thread_waiting_since_sort_at")
    )
  end

  def include_meta?
    !params.key?(:include_meta) || ActiveModel::Type::Boolean.new.cast(params[:include_meta])
  end

  def thread_list_preloads
    [
      {
        contact: [
          { contact_channel_profiles: { avatar_attachment: :blob } },
          { avatar_attachment: :blob },
          { owner: [:account_users, { avatar_attachment: :blob }] }
        ]
      },
      { assignee: [:account_users, { avatar_attachment: :blob }] },
      :team
    ]
  end

  def accessible_conversations
    @accessible_conversations ||= Conversations::PermissionFilterService.new(
      current_account.conversations,
      current_user,
      current_account
    ).perform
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
end

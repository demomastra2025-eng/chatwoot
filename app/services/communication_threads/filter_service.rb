# frozen_string_literal: true

class CommunicationThreads::FilterService < FilterService # rubocop:disable Metrics/ClassLength
  include CommunicationThreads::FilterService::Counters
  ATTRIBUTE_MODEL = 'conversation_attribute'
  DEFAULT_SORT = 'last_activity_at_desc'

  def initialize(params, user, account)
    @account = account
    super(params, user)
  end

  def perform
    set_up
    counts = include_meta? ? thread_counts : {}
    filter_by_awaiting_reply

    { communication_threads: meta_only? ? CommunicationThread.none : communication_threads, count: counts }
  end

  def perform_sidebar_unread_counts
    set_up
    filter_by_awaiting_reply
    unread_counts
  end

  # Returns the complete matching scope using the same advanced, CRM,
  # appointment, sidebar, and permission filters as the paginated list.
  def selection_scope
    set_up
    filter_by_awaiting_reply
    @communication_threads
  end

  def base_relation
    Conversations::PermissionFilterService.new(
      @account.conversations,
      @user,
      @account
    ).perform
  end

  private

  def set_up
    validate_query_operator
    validate_sort_by!
    @base_matching_conversations = apply_conversation_scopes(query_builder(@filters['conversations']))
    @base_thread_scope = thread_scope_for(@base_matching_conversations)
    @communication_threads = apply_thread_scopes(
      apply_scheduling_appointment_context(
        apply_crm_deal_context(@base_thread_scope)
      )
    )
  end

  def current_page
    @params[:page] || 1
  end

  def include_meta?
    !@params.key?(:include_meta) || ActiveModel::Type::Boolean.new.cast(@params[:include_meta])
  end

  def meta_only?
    ActiveModel::Type::Boolean.new.cast(@params[:meta_only])
  end

  def filter_config
    {
      entity: 'Conversation',
      table_name: 'conversations'
    }
  end

  def communication_threads
    relation = @communication_threads
    relation = with_last_message_activity_sort(relation) if message_sort?
    relation = with_waiting_since_sort(relation) if waiting_sort?

    relation
      .includes(thread_list_preloads)
      .order(Arel.sql(sort_clause))
      .page(current_page)
      .per(CommunicationThreadFinder::RESULTS_PER_PAGE)
  end

  def validate_sort_by!
    return if CommunicationThreadFinder::SORT_OPTIONS.key?(sort_key)

    raise CommunicationThreadFinder::InvalidParameter, "Invalid communication thread sort_by: #{sort_key}"
  end

  def thread_scope_for(conversation_scope)
    CommunicationThread
      .where(account_id: @account.id)
      .joins(:communication_thread_conversations)
      .where(communication_thread_conversations: { conversation_id: conversation_scope.select(:id) })
      .distinct
  end

  def apply_crm_deal_context(scope)
    Crm::DealDialogScopeBuilder.new(
      account: @account,
      pipeline_id: crm_pipeline_id,
      stage_id: crm_stage_id
    ).filter_communication_threads(scope)
  end

  def apply_scheduling_appointment_context(scope)
    Scheduling::AppointmentDialogScopeBuilder.new(
      account: @account,
      status: scheduling_appointment_status
    ).filter_communication_threads(scope)
  end

  def apply_conversation_scopes(scope)
    scope = conversations_with_any_label(scope) if labels_scope_any?
    scope = conversations_waiting_for_callback(scope) if waiting_for_callback_only?
    scope
  end

  def conversations_waiting_for_callback(scope)
    scope.where(
      "COALESCE(conversations.additional_attributes ->> 'waiting_for_callback', " \
      "conversations.custom_attributes ->> 'waiting_for_callback') = 'true'"
    )
  end

  def filter_by_awaiting_reply
    return unless ActiveModel::Type::Boolean.new.cast(@params[:awaiting_reply].presence || @params[:awaitingReply].presence)

    @communication_threads = Conversations::AwaitingReplyScope.apply_to_threads(@communication_threads, accessible_conversations: base_relation)
  end

  def apply_thread_scopes(scope, include_unread: true)
    scope = scope.where.not(team_id: nil) if team_scope_any?
    scope = apply_calls_only_thread_filter(scope) if calls_only?
    scope = unread_thread_scope(scope) if include_unread && unread_only?
    scope
  end

  def apply_calls_only_thread_filter(scope)
    call_conversation_ids = Conversations::CallsOnlyScope.apply(
      base_relation.except(:includes, :eager_load, :preload),
      account_id: @account&.id
    ).reselect(:id)
    scope.where(
      id: CommunicationThreadConversation
        .where(account_id: @account.id, conversation_id: call_conversation_ids)
        .select(:communication_thread_id)
    )
  end

  def crm_pipeline_id
    @params[:crm_pipeline_id].presence || @params[:crmPipelineId].presence
  end

  def crm_stage_id
    @params[:crm_stage_id].presence || @params[:crmStageId].presence
  end

  def labels_scope_any?
    (@params[:labels_scope].presence || @params[:labelsScope].presence).to_s == 'any'
  end

  def team_scope_any?
    (@params[:team_scope].presence || @params[:teamScope].presence).to_s == 'any'
  end

  def unread_only?
    ActiveModel::Type::Boolean.new.cast(
      @params[:unread].presence || @params[:unread_only].presence || @params[:unreadOnly].presence
    )
  end

  def waiting_for_callback_only?
    ActiveModel::Type::Boolean.new.cast(
      @params[:waiting_for_callback].presence || @params[:waitingForCallback].presence
    )
  end

  def calls_only?
    ActiveModel::Type::Boolean.new.cast(
      @params[:calls_only].presence || @params[:callsOnly].presence
    )
  end

  # The label is on the conversation or on its contact (labels belong to the person),
  # or on any accessible channel conversation of the same communication thread.
  def conversations_with_any_label(scope)
    scope.where(Arel.sql(labels_exist_sql))
  end

  def labels_exist_sql(tag_ids_sql = nil)
    direct_match_sql = Labels::ConversationScope.match_tags_sql(tag_ids_sql)
    accessible_labeled_ids_sql = base_relation
                                 .where(Arel.sql(direct_match_sql))
                                 .reselect('conversations.id')
                                 .to_sql
    account_id = @account.id.to_i

    "(#{direct_match_sql} OR conversations.id = ANY (ARRAY(" \
      'SELECT ctc_peer.conversation_id FROM communication_thread_conversations ctc_peer ' \
      "WHERE ctc_peer.account_id = #{account_id} " \
      'AND ctc_peer.conversation_id IS NOT NULL ' \
      'AND ctc_peer.communication_thread_id IN (' \
      'SELECT ctc_labeled.communication_thread_id FROM communication_thread_conversations ctc_labeled ' \
      "WHERE ctc_labeled.account_id = #{account_id} " \
      "AND ctc_labeled.conversation_id IN (#{accessible_labeled_ids_sql})))))"
  end

  # A label condition of the advanced filter also matches the labels of the conversation's contact, see FilterService#tag_filter_query.
  def match_contact_labels?
    true
  end

  def match_thread_meta_ad_referrals?
    true
  end

  def sort_clause
    CommunicationThreadFinder::SORT_OPTIONS.fetch(sort_key)
  end

  def sort_key
    @params[:sort_by].presence || DEFAULT_SORT
  end

  def message_sort?
    CommunicationThreadFinder.message_sort?(sort_key)
  end

  def waiting_sort?
    CommunicationThreadFinder::WAITING_SORT_KEYS.include?(sort_key.to_s)
  end

  def with_last_message_activity_sort(relation)
    CommunicationThreadFinder.with_last_message_activity_sort(relation, base_relation)
  end

  def with_waiting_since_sort(relation)
    sort_sql = CommunicationThreadFinder.waiting_since_sort_sql(base_relation)

    relation.select(
      Arel.sql("communication_threads.*, (#{sort_sql}) AS thread_waiting_since_sort_at")
    )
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

  def scheduling_appointment_status
    @params[:appointment_status].presence || @params[:appointmentStatus].presence
  end
end

/* global axios */
import ApiClient from '../ApiClient';
import { buildCreatePayload } from './message';

const inFlightMetaRequests = new Map();
const inFlightListRequests = new Map();

const singleFlightListRequest = (key, fetch) => {
  const currentRequest = inFlightListRequests.get(key);
  if (currentRequest) return currentRequest;

  const request = fetch().finally(() => {
    if (inFlightListRequests.get(key) === request) {
      inFlightListRequests.delete(key);
    }
  });
  inFlightListRequests.set(key, request);
  return request;
};

// The body of a message of a person's dialog: the same for a message into a thread and for the first message of a person who
// has no thread yet (api/personDialog.js).
export const buildDialogMessageData = ({
  conversation_id: conversationId,
  conversationId: camelConversationId,
  message,
  private: isPrivate,
  contentAttributes,
  echo_id: echoId,
  files,
  ccEmails = '',
  bccEmails = '',
  toEmails = '',
  mailSubject = '',
  templateParams,
  channelKey,
  channel_key: channelKeySnake,
  targetInboxId,
  target_inbox_id: targetInboxIdSnake,
  inboxId,
  targetContactInboxId,
  target_contact_inbox_id: targetContactInboxIdSnake,
  contactInboxId,
  contentKind,
}) => {
  const resolvedChannelKey = channelKey || channelKeySnake;
  const resolvedTargetInboxId = targetInboxId ?? targetInboxIdSnake;
  const resolvedTargetContactInboxId =
    targetContactInboxId ?? targetContactInboxIdSnake;
  const isUnlinkedInboxChannel = String(resolvedChannelKey || '').startsWith(
    'inbox:'
  );
  const resolvedConversationId = isUnlinkedInboxChannel
    ? undefined
    : (conversationId ?? camelConversationId);

  return buildCreatePayload({
    message,
    isPrivate,
    contentAttributes,
    echoId,
    files,
    ccEmails,
    bccEmails,
    toEmails,
    mailSubject,
    templateParams,
    extraParams: {
      conversation_id: resolvedConversationId,
      channel_key: resolvedChannelKey,
      target_inbox_id: resolvedTargetInboxId,
      inbox_id: inboxId,
      target_contact_inbox_id: resolvedTargetContactInboxId,
      contact_inbox_id: contactInboxId,
      content_kind: contentKind,
    },
  });
};

class CommunicationThreadApi extends ApiClient {
  constructor() {
    super('communication_threads', { accountScoped: true });
  }

  show(id, context = null, options = {}) {
    const url = context ? `${context.baseUrl}/communication_threads` : this.url;
    return Object.keys(options).length
      ? axios.get(`${url}/${id}`, options)
      : axios.get(`${url}/${id}`);
  }

  // eslint-disable-next-line class-methods-use-this
  invalidateListRequests() {
    inFlightListRequests.clear();
  }

  get({
    inboxId,
    status,
    assigneeType,
    page,
    labels,
    teamId,
    sortBy,
    crmPipelineId,
    crmStageId,
    appointmentStatus,
    labelsScope,
    teamScope,
    unread,
    waitingForCallback,
    callsOnly,
    awaitingReply,
    includeMeta = true,
  } = {}) {
    const url = this.url;
    const config = {
      params: {
        inbox_id: inboxId,
        status,
        assignee_type: assigneeType,
        page,
        labels,
        team_id: teamId,
        sort_by: sortBy,
        crm_pipeline_id: crmPipelineId,
        crm_stage_id: crmStageId,
        appointment_status: appointmentStatus,
        labels_scope: labelsScope,
        team_scope: teamScope,
        unread,
        waiting_for_callback: waitingForCallback,
        calls_only: callsOnly,
        awaiting_reply: awaitingReply,
        include_meta: includeMeta,
      },
    };
    return singleFlightListRequest(JSON.stringify(['get', url, config]), () =>
      axios.get(url, config)
    );
  }

  // Search box of the conversation list: the server ignores every list filter, so only the query and page are sent.
  listSearch({ q, page = 1 }) {
    return axios.get(`${this.url}/list_search`, { params: { q, page } });
  }

  meta({
    inboxId,
    status,
    assigneeType,
    labels,
    teamId,
    sortBy,
    crmPipelineId,
    crmStageId,
    appointmentStatus,
    labelsScope,
    teamScope,
    unread,
    waitingForCallback,
    callsOnly,
    awaitingReply,
  } = {}) {
    const url = `${this.url}/meta`;
    const params = {
      inbox_id: inboxId,
      status,
      assignee_type: assigneeType,
      labels,
      team_id: teamId,
      sort_by: sortBy,
      crm_pipeline_id: crmPipelineId,
      crm_stage_id: crmStageId,
      appointment_status: appointmentStatus,
      labels_scope: labelsScope,
      team_scope: teamScope,
      unread,
      waiting_for_callback: waitingForCallback,
      calls_only: callsOnly,
      awaiting_reply: awaitingReply,
    };
    const requestKey = JSON.stringify([url, params]);
    const currentRequest = inFlightMetaRequests.get(requestKey);
    if (currentRequest) return currentRequest;

    let request;
    request = axios.get(url, { params }).finally(() => {
      if (inFlightMetaRequests.get(requestKey) === request) {
        inFlightMetaRequests.delete(requestKey);
      }
    });
    inFlightMetaRequests.set(requestKey, request);
    return request;
  }

  sidebarUnreadCounts({
    inboxId,
    status,
    assigneeType,
    labels,
    teamId,
    crmPipelineId,
    crmStageId,
    appointmentStatus,
    labelsScope,
    teamScope,
    unread,
    waitingForCallback,
    callsOnly,
    awaitingReply,
  } = {}) {
    return axios.get(`${this.url}/sidebar_unread_counts`, {
      params: {
        inbox_id: inboxId,
        status,
        assignee_type: assigneeType,
        labels,
        team_id: teamId,
        crm_pipeline_id: crmPipelineId,
        crm_stage_id: crmStageId,
        appointment_status: appointmentStatus,
        labels_scope: labelsScope,
        team_scope: teamScope,
        unread,
        waiting_for_callback: waitingForCallback,
        calls_only: callsOnly,
        awaiting_reply: awaitingReply,
      },
    });
  }

  filterSidebarUnreadCounts(payload) {
    return axios.post(
      `${this.url}/filter_sidebar_unread_counts`,
      payload.queryData,
      {
        params: {
          crm_pipeline_id: payload.crmPipelineId || payload.crm_pipeline_id,
          crm_stage_id: payload.crmStageId || payload.crm_stage_id,
          appointment_status:
            payload.appointmentStatus || payload.appointment_status,
          labels_scope: payload.labelsScope || payload.labels_scope,
          team_scope: payload.teamScope || payload.team_scope,
          unread: payload.unread,
          waiting_for_callback:
            payload.waitingForCallback || payload.waiting_for_callback,
          calls_only: payload.callsOnly || payload.calls_only,
          awaiting_reply: payload.awaitingReply || payload.awaiting_reply,
        },
      }
    );
  }

  filter(payload, { includeMeta = false, metaOnly = false } = {}) {
    const url = `${this.url}/filter`;
    const config = {
      params: {
        page: payload.page,
        crm_pipeline_id: payload.crmPipelineId || payload.crm_pipeline_id,
        crm_stage_id: payload.crmStageId || payload.crm_stage_id,
        appointment_status:
          payload.appointmentStatus || payload.appointment_status,
        labels_scope: payload.labelsScope || payload.labels_scope,
        team_scope: payload.teamScope || payload.team_scope,
        unread: payload.unread,
        waiting_for_callback:
          payload.waitingForCallback || payload.waiting_for_callback,
        calls_only: payload.callsOnly || payload.calls_only,
        awaiting_reply: payload.awaitingReply || payload.awaiting_reply,
        sort_by: payload.sortBy || payload.sort_by,
        include_meta: includeMeta,
        meta_only: metaOnly,
      },
    };
    return singleFlightListRequest(
      JSON.stringify(['post', url, payload.queryData, config]),
      () => axios.post(url, payload.queryData, config)
    );
  }

  filterMeta(payload) {
    return this.filter(payload, { includeMeta: true, metaOnly: true });
  }

  channels(id) {
    return axios.get(`${this.url}/${id}/channels`);
  }

  // The first page needs no parameter; further pages ask for it explicitly.
  attachments(id, { page } = {}) {
    return page > 1
      ? axios.get(`${this.url}/${id}/attachments`, { params: { page } })
      : axios.get(`${this.url}/${id}/attachments`);
  }

  labels(id) {
    return axios.get(`${this.url}/${id}/labels`);
  }

  // Sends the whole list. Prefer changeLabels: a list that is out of date erases labels it never saw.
  updateLabels(id, labels) {
    return axios.post(`${this.url}/${id}/labels`, { labels });
  }

  // Labels belong to the person: add / remove are applied to the contact and to all its conversations.
  changeLabels(id, { add = [], remove = [] } = {}) {
    return axios.post(`${this.url}/${id}/labels`, { add, remove });
  }

  deleteConversations(id, conversationIds, requestKey, context = null) {
    const url = context ? `${context.baseUrl}/communication_threads` : this.url;
    return axios.delete(`${url}/${id}/conversations`, {
      data: { conversation_ids: conversationIds, request_key: requestKey },
      timeout: 10000,
    });
  }

  markMessageRead({ id }) {
    return axios.post(`${this.url}/${id}/update_last_seen`);
  }

  markMessagesUnread({ id }) {
    return axios.post(`${this.url}/${id}/unread`);
  }

  messages(threadId, params = {}) {
    const normalizedParams = Object.fromEntries(
      Object.entries(params).filter(
        ([, value]) => value !== undefined && value !== null
      )
    );

    if (
      normalizedParams.after &&
      Number(normalizedParams.after) === Number(normalizedParams.before)
    ) {
      delete normalizedParams.after;
    }

    return axios.get(`${this.url}/${threadId}/messages`, {
      params: normalizedParams,
    });
  }

  searchMessages(threadId, { q, limit } = {}, config = {}) {
    const params = { q };
    if (limit) params.limit = limit;

    return axios.get(`${this.url}/${threadId}/messages/search`, {
      ...config,
      params,
    });
  }

  createMessage(threadId, message) {
    return axios({
      method: 'post',
      url: `${this.url}/${threadId}/messages`,
      data: buildDialogMessageData(message),
    });
  }
}

export default new CommunicationThreadApi();

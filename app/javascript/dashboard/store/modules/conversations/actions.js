import types from '../../mutation-types';
import ConversationApi from '../../../api/inbox/conversation';
import CommunicationThreadApi from '../../../api/inbox/communicationThread';
import MessageApi from '../../../api/inbox/message';
import { MESSAGE_STATUS, MESSAGE_TYPE } from 'shared/constants/messages';
import {
  applyUnreadSnapshotPatch,
  createReconcileInFlightBuffer,
  getMessageEchoId,
  hasNewerIncomingMessageSinceBaseline,
  hasPersistedServerMessageId,
  isStaleConversationSnapshot,
  isTemporaryClientMessage,
  readScopedAttachmentEntry,
  recordInFlightReconcileEvent,
  releaseReconcileInFlightBuffer,
  resolveInFlightMessageReplay,
} from './helpers';
import { createPendingMessage } from 'dashboard/helper/commons';
import { createSingleFlight } from 'dashboard/helper/singleFlight';
import {
  buildCommunicationThreadConversation,
  isCommunicationThread,
  isMessageInCommunicationThread,
  isPersonDialogSending,
} from 'dashboard/helper/communicationThreadHelper';
import {
  buildConversationList,
  setContacts,
  isOnMentionsView,
  isOnParticipatingView,
  isOnUnattendedView,
  isOnFoldersView,
} from './helpers/actionHelpers';
import messageReadActions from './actions/messageReadActions';
import messageTranslateActions from './actions/messageTranslateActions';
import conversationDeletionActions from './actions/conversationDeletionActions';
import personDialogActions from './actions/personDialogActions';
import {
  blockedDeletionIds,
  projectDeletedConversation,
  requiresDeletionAuthority,
} from './helpers/deletionState';
import BulkActionsAPI from '../../../api/bulkActions';
import * as Sentry from '@sentry/vue';
import {
  handleVoiceCallCreated,
  handleVoiceCallUpdated,
} from 'dashboard/helper/voice';
import { isCaptainToolActivityMessage } from 'dashboard/components-next/message/timelineMessageVisibility';

let conversationListRequestGeneration = 0;
const deletionAuthorityFlight = createSingleFlight();
const deletionAuthorityConversation = async (context, conversation) => {
  const captured = BulkActionsAPI.captureContext();
  const userId = context.rootGetters?.getCurrentUser?.id;
  const deletionScope = context.state.deletionScope;
  const deletionRevision = context.state.deletionRevision;
  const threaded = isCommunicationThread(conversation);
  const kind = threaded ? 'communication_threads' : 'conversations';
  const key = `${captured.accountId}:${userId}:${deletionScope?.generation}:${deletionRevision}:${kind}:${conversation.id}`;
  try {
    const response = await deletionAuthorityFlight(key, () =>
      (threaded ? CommunicationThreadApi : ConversationApi).show(
        conversation.id,
        captured,
        { timeout: 5000 }
      )
    );
    if (
      !BulkActionsAPI.isContextCurrent(captured) ||
      context.rootGetters?.getCurrentUser?.id !== userId ||
      context.state.deletionScope !== deletionScope ||
      context.state.deletionRevision !== deletionRevision
    )
      return null;
    return response.data;
  } catch {
    return null;
  }
};

// A message page started before deletion can contain an obsolete channel even
// after its bounded receipt is compacted. Refresh once after an epoch change;
// another change leaves the current page intact until the next normal read.
const readDeletionStablePage = async (context, read) => {
  const captured = BulkActionsAPI.captureContext();
  const userId = context.rootGetters?.getCurrentUser?.id;
  const scope = context.state.deletionScope;
  let revision = context.state.deletionRevision;
  const current = () =>
    BulkActionsAPI.isContextCurrent(captured) &&
    context.rootGetters?.getCurrentUser?.id === userId &&
    context.state.deletionScope === scope;
  let response = await read();
  if (!current()) return null;
  if (context.state.deletionRevision !== revision) {
    revision = context.state.deletionRevision;
    response = await read();
  }
  return current() && context.state.deletionRevision === revision
    ? response
    : null;
};

const projectMessagePage = (state, chat, meta, payload) => {
  const projected = projectDeletedConversation(
    {
      ...chat,
      ...(isCommunicationThread(chat)
        ? { channels: meta.channels || chat.channels || [] }
        : {}),
      messages: payload,
    },
    blockedDeletionIds(state)
  );
  if (!projected) return null;
  return {
    meta: isCommunicationThread(chat)
      ? { ...meta, channels: projected.channels }
      : meta,
    payload: projected.messages,
  };
};
const findMatchingChatInState = (
  state,
  id,
  conversationType = 'conversation'
) => {
  const expectedThread = conversationType === 'communication_thread';
  return (state?.allConversations || []).find(
    chat =>
      String(chat.id) === String(id) &&
      Boolean(isCommunicationThread(chat)) === expectedThread
  );
};

const latestUnreadEventByKey = events => {
  const map = new Map();
  events.forEach(event => {
    if (event.type !== 'unread_update' || event.payload?.id === undefined) {
      return;
    }
    const prefix =
      (event.payload.conversationType || 'conversation') ===
      'communication_thread'
        ? 'communication_thread'
        : 'conversation';
    map.set(`${prefix}:${event.payload.id}`, event);
  });
  return map;
};

const prepareConversationListPayload = (
  conversations,
  state,
  inFlightBuffer,
  { dropStale = false } = {}
) => {
  if (!Array.isArray(conversations) || !conversations.length) {
    return conversations;
  }
  const hasExisting = Boolean(state?.allConversations?.length);
  const unreadByKey = latestUnreadEventByKey(inFlightBuffer.events);
  if (!hasExisting && !unreadByKey.size) {
    return conversations;
  }

  let changed = false;
  const prepared = [];
  conversations.forEach(incoming => {
    const incomingIsThread = Boolean(isCommunicationThread(incoming));
    const conversationType = incomingIsThread
      ? 'communication_thread'
      : 'conversation';
    const key = `${conversationType}:${incoming.id}`;
    const touchedInFlight = inFlightBuffer.touchedKeys.has(key);
    const existing = findMatchingChatInState(
      state,
      incoming.id,
      conversationType
    );
    if (
      existing &&
      (dropStale || touchedInFlight) &&
      isStaleConversationSnapshot(existing, incoming, {
        touchedInFlight,
      })
    ) {
      changed = true;
      if (!dropStale) {
        prepared.push(existing);
      }
      return;
    }

    const unreadEvent = unreadByKey.get(key);
    if (
      unreadEvent &&
      !hasNewerIncomingMessageSinceBaseline(
        incoming,
        unreadEvent.baseline,
        unreadEvent.payload
      )
    ) {
      changed = true;
      prepared.push(applyUnreadSnapshotPatch(incoming, unreadEvent.payload));
      return;
    }

    prepared.push(incoming);
  });

  return changed ? prepared : conversations;
};

const replayInFlightListEvents = async (
  inFlightBuffer,
  { commit, state, dispatch, rootState },
  actionHandlers
) => {
  for (
    let eventIndex = 0;
    eventIndex < inFlightBuffer.events.length;
    eventIndex += 1
  ) {
    const event = inFlightBuffer.events[eventIndex];
    if (event.type === 'thread_realtime') {
      const threadId =
        event.payload.communication_thread_id || event.payload.id;
      const current = findMatchingChatInState(
        state,
        threadId,
        'communication_thread'
      );
      if (
        !(
          current?.updated_at !== undefined &&
          event.payload.updated_at < current.updated_at
        )
      ) {
        // eslint-disable-next-line no-await-in-loop
        await actionHandlers.updateCommunicationThreadRealtime(
          { commit, state, dispatch, rootState },
          event.payload
        );
      }
    } else if (event.type === 'conversation_update') {
      const current = findMatchingChatInState(
        state,
        event.payload.id,
        'conversation'
      );
      if (
        !(
          current?.updated_at !== undefined &&
          event.payload.updated_at < current.updated_at
        )
      ) {
        // eslint-disable-next-line no-await-in-loop
        await actionHandlers.updateConversation(
          { commit, state, dispatch, rootState },
          event.payload
        );
      }
    } else if (event.type === 'conversation_add') {
      // eslint-disable-next-line no-await-in-loop
      await actionHandlers.addConversation(
        { commit, state, dispatch, rootState },
        event.payload
      );
    } else if (event.type === 'message' && event.payload) {
      const msg = event.payload;
      const currentConv = findMatchingChatInState(
        state,
        msg.conversation_id,
        'conversation'
      );
      if (currentConv) {
        const { apply, preserveUnread } = resolveInFlightMessageReplay(
          currentConv,
          msg
        );
        if (apply) {
          const previousUnreadCount = currentConv.unread_count;
          commit(types.ADD_MESSAGE, msg);
          if (preserveUnread) {
            currentConv.unread_count = previousUnreadCount;
          }
        }
      }
      (state?.allConversations || []).forEach(chat => {
        if (
          isMessageInCommunicationThread(chat, msg) &&
          resolveInFlightMessageReplay(chat, msg).apply
        ) {
          commit(types.ADD_MESSAGE_TO_CHAT, { chatId: chat.id, message: msg });
        }
      });
    } else if (event.type === 'unread_update' && event.payload) {
      const conversationType = event.payload.conversationType || 'conversation';
      const current = findMatchingChatInState(
        state,
        event.payload.id,
        conversationType
      );
      if (
        !hasNewerIncomingMessageSinceBaseline(
          current,
          event.baseline,
          event.payload
        )
      ) {
        commit(types.UPDATE_MESSAGE_UNREAD_COUNT, event.payload);
      }
    }
  }
};

const SYNC_AFTER_PAGE_LIMIT = 100;
const MAX_SYNC_CATCH_UP_PAGES = 50;
const UNSETTLED_OUTGOING_STATUSES = new Set([
  MESSAGE_STATUS.PROGRESS,
  MESSAGE_STATUS.SENT,
  MESSAGE_STATUS.DELIVERED,
]);

const lastPersistedMessageId = (messages = []) => {
  for (let index = messages.length - 1; index >= 0; index -= 1) {
    if (hasPersistedServerMessageId(messages[index])) {
      return messages[index].id;
    }
  }
  return null;
};

const isUnsettledOutgoingMessage = message =>
  hasPersistedServerMessageId(message) &&
  [MESSAGE_TYPE.OUTGOING, MESSAGE_TYPE.TEMPLATE].includes(
    Number(message?.message_type)
  ) &&
  UNSETTLED_OUTGOING_STATUSES.has(message?.status);
let sidebarUnreadCountsRequestId = 0;
const sidebarUnreadCountsFlight = createSingleFlight();

const startConversationListRequest = () => {
  conversationListRequestGeneration += 1;
  sidebarUnreadCountsRequestId += 1;
  return conversationListRequestGeneration;
};

const invalidateConversationListRequest = commit => {
  startConversationListRequest();
  CommunicationThreadApi.invalidateListRequests();
  commit(types.CLEAR_LIST_LOADING_STATUS);
};

const isExpectedRouteCurrent = (rootState, expectedRouteFullPath) =>
  !expectedRouteFullPath ||
  rootState?.route?.fullPath === expectedRouteFullPath;

const requestContext = request =>
  request && typeof request === 'object'
    ? request
    : { conversationId: request };

const preserveConversationState = (conversation, previousState) => {
  if (!previousState) return conversation;

  return {
    ...conversation,
    ...(previousState.messages ? { messages: previousState.messages } : {}),
    ...(previousState.allMessagesLoaded !== undefined
      ? { allMessagesLoaded: previousState.allMessagesLoaded }
      : {}),
    ...(previousState.dataFetched !== undefined
      ? { dataFetched: previousState.dataFetched }
      : {}),
    ...(previousState.firstUnreadMessageId !== undefined
      ? {
          meta: {
            ...conversation.meta,
            first_unread_message_id: previousState.firstUnreadMessageId,
          },
        }
      : {}),
  };
};

const SIDEBAR_UNREAD_COUNT_FILTER_KEYS = [
  'inboxId',
  'status',
  'assigneeType',
  'labels',
  'labelsScope',
  'teamId',
  'teamScope',
  'conversationType',
  'communicationThreadMode',
  'crmPipelineId',
  'crmStageId',
  'appointmentStatus',
];

const hasFilterValue = value => {
  if (Array.isArray(value)) return value.length > 0;
  return (
    value !== undefined && value !== null && value !== '' && value !== false
  );
};

const hasSidebarUnreadCountFilters = params =>
  SIDEBAR_UNREAD_COUNT_FILTER_KEYS.some(key => hasFilterValue(params?.[key]));

const communicationThreadIdsForMessage = (state, message) => {
  return (state?.allConversations || [])
    .filter(chat => isMessageInCommunicationThread(chat, message))
    .map(chat => chat.id);
};

const CONFIRMED_OUTGOING_STATUSES = new Set([
  MESSAGE_STATUS.SENT,
  MESSAGE_STATUS.DELIVERED,
  MESSAGE_STATUS.READ,
]);

const findPersistedMessageForPending = (
  state,
  pendingMessage,
  { communicationThreadId, conversationId }
) => {
  const conversations = state?.allConversations;
  if (!Array.isArray(conversations) || !conversations.length) return null;

  const pendingEchoId = getMessageEchoId(pendingMessage);
  const pendingHasPersistedId = hasPersistedServerMessageId(pendingMessage);
  if (!pendingEchoId && !pendingHasPersistedId) return null;

  const isThreadSend =
    communicationThreadId !== undefined && communicationThreadId !== null;
  if (
    !isThreadSend &&
    (conversationId === undefined || conversationId === null)
  ) {
    return null;
  }

  const targetChat = conversations.find(chat =>
    isThreadSend
      ? isCommunicationThread(chat) &&
        String(chat.id) === String(communicationThreadId)
      : !isCommunicationThread(chat) &&
        String(chat.id) === String(conversationId)
  );
  if (!targetChat) return null;

  const messages = Array.isArray(targetChat.messages)
    ? targetChat.messages
    : [];
  return (
    messages.find(item => {
      if (!hasPersistedServerMessageId(item)) return false;
      if (pendingEchoId && getMessageEchoId(item) === pendingEchoId) {
        return true;
      }
      if (
        pendingHasPersistedId &&
        String(item.id) === String(pendingMessage.id)
      ) {
        return true;
      }
      return false;
    }) || null
  );
};

const addMessageToCommunicationThreads = (commit, state, message) => {
  communicationThreadIdsForMessage(state, message).forEach(chatId => {
    commit(types.ADD_MESSAGE_TO_CHAT, { chatId, message });
  });
};

const messageDeletionAuthorityTarget = (state, message) => {
  return (state?.allConversations || []).find(
    chat =>
      isMessageInCommunicationThread(chat, message) &&
      requiresDeletionAuthority(state, {
        id: chat.id,
        is_communication_thread: true,
        conversation_id: message.conversation_id,
      })
  );
};

const admitMessageDeletionAuthority = async (context, message) => {
  const target = messageDeletionAuthorityTarget(context.state, message);
  if (!target) return true;
  const data = await deletionAuthorityConversation(context, target);
  if (!data || String(data.id) !== String(target.id)) return false;

  // A normal list/message refresh may replace this row while the read is pending.
  const current = (context.state.allConversations || []).find(
    chat => isCommunicationThread(chat) && String(chat.id) === String(target.id)
  );
  if (!current) return false;
  const canonical = buildCommunicationThreadConversation({
    ...data,
    channels_complete: data?.channels_complete !== false,
  });
  const channelIds = new Set(
    (canonical.channels || []).map(channel => String(channel.conversation_id))
  );
  context.commit(
    types.SET_CONVERSATION_DELETION_AUTHORITY,
    preserveConversationState(canonical, {
      ...current,
      messages: (current.messages || []).filter(
        item =>
          !item.conversation_id || channelIds.has(String(item.conversation_id))
      ),
    })
  );
  return channelIds.has(String(message.conversation_id));
};

// A thread that is already in the store keeps its dataFetched flag, so a search hit that jumps to an older message
// would find the window without that message. Fetch the window of the target when it is not loaded yet.
const needsMessageWindow = (data, after) =>
  data.dataFetched === undefined ||
  (!after && Boolean(data.hasMoreAfterMessages)) ||
  Boolean(
    after &&
      !data.messages?.some(message => String(message.id) === String(after))
  );
const isDeletedMessage = message =>
  Boolean(message?.content_attributes?.deleted || message?.deleted);

const conversationStoreType = conversation =>
  isCommunicationThread(conversation) ? 'communication_thread' : 'conversation';

const conversationIdMatches = (conversation, conversationId) =>
  String(conversation?.id) === String(conversationId);

const findChatByIdAndType = (state, conversationId, conversationType) =>
  (state?.allConversations || []).find(
    chat =>
      conversationIdMatches(chat, conversationId) &&
      conversationStoreType(chat) === conversationType
  );

const findActiveChatById = (state, conversationId, conversationType = null) => {
  if (conversationType) {
    return findChatByIdAndType(state, conversationId, conversationType);
  }

  if (
    String(state?.selectedChatId) === String(conversationId) &&
    state?.selectedChatType
  ) {
    const selectedChat = findChatByIdAndType(
      state,
      conversationId,
      state.selectedChatType
    );
    if (selectedChat) return selectedChat;
  }

  return (state?.allConversations || []).find(chat =>
    conversationIdMatches(chat, conversationId)
  );
};

const activeChatTypeForPayload = (state, payload) => {
  if (payload?.conversationType) return payload.conversationType;
  if (
    String(state?.selectedChatId) === String(payload?.conversationId) &&
    state?.selectedChatType
  ) {
    return state.selectedChatType;
  }
  return null;
};

const withConversationType = (payload, conversationType) =>
  conversationType ? { ...payload, conversationType } : payload;

// Opening a conversation loads only the newest page. The server cursor of the
// first unread message is kept on the chat so the unread divider and the
// "N unread" jump can load the older unread range on demand.
const withFirstUnreadCursor = (chatMeta, request, responseMeta) => {
  if (request.after || request.before || request.around) return chatMeta || {};

  return {
    ...(chatMeta || {}),
    first_unread_message_id: responseMeta?.first_unread_message_id || null,
  };
};

const getCommunicationThreadById = (state, conversationId) => {
  if (
    String(state?.selectedChatId) === String(conversationId) &&
    state?.selectedChatType === 'conversation'
  ) {
    return null;
  }

  return (state?.allConversations || []).find(
    chat =>
      String(chat.id) === String(conversationId) && isCommunicationThread(chat)
  );
};

const getCommunicationThreadTarget = (
  state,
  conversationId,
  conversationType = null
) => {
  if (conversationType === 'communication_thread') {
    return findChatByIdAndType(state, conversationId, 'communication_thread');
  }
  if (conversationType === 'conversation') {
    return null;
  }

  return getCommunicationThreadById(state, conversationId);
};

const resolveAttachmentTarget = (state, payload) => {
  const conversationState = state || {};
  const hasPayloadObject = payload && typeof payload === 'object';
  const conversationId = hasPayloadObject ? payload.conversationId : payload;
  const hasExplicitThreadFlag =
    hasPayloadObject &&
    Object.prototype.hasOwnProperty.call(payload, 'isCommunicationThread');

  if (hasExplicitThreadFlag) {
    return {
      conversationId,
      isCommunicationThread: Boolean(payload.isCommunicationThread),
    };
  }

  const explicitType =
    hasPayloadObject &&
    (payload.conversationType || payload.expectedSelectedChatType);
  if (explicitType) {
    return {
      conversationId,
      isCommunicationThread: explicitType === 'communication_thread',
    };
  }

  if (
    conversationState.selectedChatType &&
    String(conversationState.selectedChatId) === String(conversationId)
  ) {
    return {
      conversationId,
      isCommunicationThread:
        conversationState.selectedChatType === 'communication_thread',
    };
  }

  const matchingChats = (conversationState.allConversations || []).filter(
    conversation => Number(conversation.id) === Number(conversationId)
  );
  const selectedChat =
    matchingChats.find(conversation => isCommunicationThread(conversation)) ||
    matchingChats[0];

  return {
    conversationId,
    isCommunicationThread: isCommunicationThread(selectedChat),
  };
};

const hasFullCommunicationThreadPayload = payload => {
  return ['contact', 'channels', 'messages'].some(key =>
    Object.prototype.hasOwnProperty.call(payload || {}, key)
  );
};

const buildCommunicationThreadRealtimePatch = payload => {
  const threadPayload = { ...(payload || {}) };
  delete threadPayload.message;
  delete threadPayload.messages;

  const threadId = threadPayload.communication_thread_id || threadPayload.id;
  return {
    ...threadPayload,
    id: threadId,
    display_id: threadId,
    communication_thread_id: threadId,
    is_communication_thread: true,
  };
};

const communicationThreadRealtimeMessages = payload => {
  const messages = [];
  if (payload?.message) messages.push(payload.message);
  if (Array.isArray(payload?.messages)) messages.push(...payload.messages);

  return messages.filter(Boolean);
};

const commitCommunicationThreadUpdate = (
  commit,
  payload,
  { realtime = false } = {}
) => {
  const threadId = payload.communication_thread_id || payload.id;
  const communicationThread =
    !realtime && hasFullCommunicationThreadPayload(payload)
      ? buildCommunicationThreadConversation({
          ...payload,
          id: threadId,
        })
      : buildCommunicationThreadRealtimePatch(payload);
  commit(types.UPDATE_CONVERSATION, communicationThread);
  return communicationThread;
};

const refreshSidebarUnreadCounts = async (
  { commit, dispatch, state = {} },
  params = null
) => {
  sidebarUnreadCountsRequestId += 1;
  const requestId = sidebarUnreadCountsRequestId;
  const requestGeneration = conversationListRequestGeneration;
  try {
    const requestParams = params || state.conversationFilters || {};
    let counts = {};
    let metaData;

    if (hasSidebarUnreadCountFilters(requestParams)) {
      let meta;
      if (requestParams.communicationThreadMode && requestParams.queryData) {
        const response = await CommunicationThreadApi.filterMeta(requestParams);
        meta = response.data?.data?.meta;
      } else {
        const statsApi = requestParams.communicationThreadMode
          ? CommunicationThreadApi
          : ConversationApi;
        const response = await statsApi.meta(requestParams);
        meta = response.data?.meta;
      }
      metaData = meta;
      counts = meta?.unread_counts || {};
    } else {
      const {
        data: { counts: globalCounts },
      } = await ConversationApi.sidebarUnreadCounts();
      counts = globalCounts;
    }

    if (requestGeneration !== conversationListRequestGeneration) {
      return undefined;
    }

    if (requestParams.communicationThreadMode && metaData) {
      dispatch('conversationStats/set', metaData);
    }
    if (requestId !== sidebarUnreadCountsRequestId) return undefined;

    commit(types.SET_CONVERSATION_SIDEBAR_UNREAD_COUNTS, counts || {});
    return counts || {};
  } catch (error) {
    // Keep the last known sidebar counts if the refresh fails.
    return undefined;
  }
};

export const hasMessageFailedWithExternalError = pendingMessage => {
  // This helper is used to check if the message has failed with an external error.
  // We have two cases
  // 1. Messages that fail from the UI itself (due to large attachments or a failed network):
  //    In this case, the message will have a status of failed but no external error. So we need to create that message again
  // 2. Messages sent from Chatwoot but failed to deliver to the customer for some reason (user blocking or client system down):
  //    In this case, the message will have a status of failed and an external error. So we need to retry that message
  const { content_attributes: contentAttributes, status } = pendingMessage;
  const externalError = contentAttributes?.external_error ?? '';
  return status === MESSAGE_STATUS.FAILED && externalError !== '';
};

// The attachments endpoint returns 100 rows a page. The cap only stops a runaway loop on a broken total.
const MAX_ATTACHMENT_PAGES = 500;

const toCount = value => {
  if (value === undefined || value === null || value === '') return undefined;
  const count = Number(value);
  return Number.isFinite(count) ? count : undefined;
};

const optionalTotal = total => (total === undefined ? {} : { total });

// A later page extends the list; an attachment that is already known is replaced by its fresher copy.
const mergeAttachmentPage = (attachments, pageAttachments) => {
  const pageById = new Map(pageAttachments.map(item => [item.id, item]));
  const known = new Set(attachments.map(item => item.id));
  return [
    ...attachments.map(item => pageById.get(item.id) || item),
    ...pageAttachments.filter(item => !known.has(item.id)),
  ];
};

// actions
const actions = {
  invalidateConversationListRequests({ commit }) {
    invalidateConversationListRequest(commit);
  },

  getConversation: async (
    { commit, dispatch, state, rootState, rootGetters },
    request
  ) => {
    const accountContext = BulkActionsAPI.captureContext();
    const actorId = rootGetters?.getCurrentUser?.id;
    const deletionRevision = state.deletionRevision;
    const deletionScope = state.deletionScope;
    const {
      conversationId,
      expectedRouteFullPath,
      preserveConversationState: previousState,
      resumeActiveConversation = false,
    } = requestContext(request);
    if (
      !conversationId ||
      !isExpectedRouteCurrent(rootState, expectedRouteFullPath)
    ) {
      return null;
    }

    try {
      const response = await ConversationApi.show(conversationId);
      if (
        !BulkActionsAPI.isContextCurrent(accountContext) ||
        rootGetters?.getCurrentUser?.id !== actorId ||
        state.deletionRevision !== deletionRevision ||
        state.deletionScope !== deletionScope
      )
        return null;
      if (!isExpectedRouteCurrent(rootState, expectedRouteFullPath))
        return null;

      const conversation = preserveConversationState(
        response.data,
        previousState
      );
      const exists = state.allConversations.some(
        existingConversation =>
          existingConversation.id === conversation.id &&
          !isCommunicationThread(existingConversation)
      );

      if (exists) {
        commit(types.UPDATE_CONVERSATION, conversation);
      } else {
        commit(types.ADD_CONVERSATION, conversation);
      }

      commit(`contacts/${types.SET_CONTACT_ITEM}`, conversation.meta.sender);
      if (resumeActiveConversation) {
        await dispatch('setActiveChat', {
          data: conversation,
          expectedRouteFullPath,
          resumeActiveConversation: true,
        });
      }
      return conversation;
    } catch (error) {
      // Ignore error
      return null;
    }
  },

  fetchAllConversations: async (
    { commit, state, dispatch, rootState },
    { expectedRouteFullPath } = {}
  ) => {
    if (!isExpectedRouteCurrent(rootState, expectedRouteFullPath)) return;
    const requestGeneration = startConversationListRequest();
    const inFlightBuffer = createReconcileInFlightBuffer();
    commit(types.SET_LIST_LOADING_STATUS);
    try {
      const params = state.conversationFilters;
      const isFirstPage = Number(params.page || 1) === 1;
      const {
        data: { data },
      } = await ConversationApi.get({ ...params, includeMeta: isFirstPage });
      if (requestGeneration !== conversationListRequestGeneration) return;
      if (!isExpectedRouteCurrent(rootState, expectedRouteFullPath)) {
        commit(types.CLEAR_LIST_LOADING_STATUS);
        return;
      }
      releaseReconcileInFlightBuffer(inFlightBuffer);
      const preparedPayload = prepareConversationListPayload(
        data.payload,
        state,
        inFlightBuffer
      );
      buildConversationList(
        { commit, dispatch },
        params,
        preparedPayload === data.payload
          ? data
          : { ...data, payload: preparedPayload },
        params.assigneeType,
        isFirstPage
      );
      await replayInFlightListEvents(
        inFlightBuffer,
        { commit, state, dispatch, rootState },
        actions
      );
    } catch (error) {
      if (requestGeneration === conversationListRequestGeneration) {
        commit(types.CLEAR_LIST_LOADING_STATUS, { error: true });
      }
    } finally {
      releaseReconcileInFlightBuffer(inFlightBuffer);
    }
  },

  fetchCommunicationThreads: async (
    { commit, state, dispatch, rootState },
    { expectedRouteFullPath } = {}
  ) => {
    if (!isExpectedRouteCurrent(rootState, expectedRouteFullPath)) return;
    const requestGeneration = startConversationListRequest();
    const inFlightBuffer = createReconcileInFlightBuffer();
    commit(types.SET_LIST_LOADING_STATUS);
    try {
      const params = state.conversationFilters;
      const isFirstPage = Number(params.page || 1) === 1;
      if (isFirstPage) dispatch('fetchSidebarUnreadCounts', params);
      const {
        data: { data },
      } = await CommunicationThreadApi.get({
        ...params,
        includeMeta: false,
      });
      if (requestGeneration !== conversationListRequestGeneration) return;
      if (!isExpectedRouteCurrent(rootState, expectedRouteFullPath)) {
        commit(types.CLEAR_LIST_LOADING_STATUS);
        return;
      }
      releaseReconcileInFlightBuffer(inFlightBuffer);
      const mappedThreads = (data.payload || []).map(
        buildCommunicationThreadConversation
      );
      buildConversationList(
        { commit, dispatch },
        params,
        {
          meta: data.meta || {},
          payload: prepareConversationListPayload(
            mappedThreads,
            state,
            inFlightBuffer
          ),
        },
        params.assigneeType,
        isFirstPage
      );
      await replayInFlightListEvents(
        inFlightBuffer,
        { commit, state, dispatch, rootState },
        actions
      );
    } catch (error) {
      if (requestGeneration === conversationListRequestGeneration) {
        commit(types.CLEAR_LIST_LOADING_STATUS, { error: true });
      }
    } finally {
      releaseReconcileInFlightBuffer(inFlightBuffer);
    }
  },

  getCommunicationThread: async (
    { commit, dispatch, rootState, state = {}, rootGetters },
    request
  ) => {
    const accountContext = BulkActionsAPI.captureContext();
    const actorId = rootGetters?.getCurrentUser?.id;
    const deletionRevision = state.deletionRevision;
    const deletionScope = state.deletionScope;
    const {
      conversationId,
      expectedRouteFullPath,
      preserveConversationState: previousState,
      resumeActiveConversation = false,
    } = requestContext(request);
    if (
      !conversationId ||
      !isExpectedRouteCurrent(rootState, expectedRouteFullPath)
    ) {
      return null;
    }

    try {
      const response = await CommunicationThreadApi.show(conversationId);
      if (
        !BulkActionsAPI.isContextCurrent(accountContext) ||
        rootGetters?.getCurrentUser?.id !== actorId ||
        state.deletionRevision !== deletionRevision ||
        state.deletionScope !== deletionScope
      )
        return null;
      if (!isExpectedRouteCurrent(rootState, expectedRouteFullPath))
        return null;

      const communicationThread = preserveConversationState(
        buildCommunicationThreadConversation({
          ...response.data,
          channels_complete: response.data?.channels_complete !== false,
        }),
        previousState
      );
      commit(types.SET_ALL_CONVERSATION, [communicationThread]);
      commit(
        `contacts/${types.SET_CONTACT_ITEM}`,
        communicationThread.meta.sender
      );
      if (resumeActiveConversation) {
        await dispatch('setActiveChat', {
          data: communicationThread,
          expectedRouteFullPath,
          resumeActiveConversation: true,
        });
      }
      return communicationThread;
    } catch (error) {
      return null;
    }
  },

  // Overlapping refreshes with the same filters share one request instead of each asking the server.
  fetchSidebarUnreadCounts: (context, params = null) => {
    const requestParams = params || context.state?.conversationFilters || {};
    return sidebarUnreadCountsFlight(
      JSON.stringify([conversationListRequestGeneration, requestParams]),
      () => refreshSidebarUnreadCounts(context, params)
    );
  },

  fetchRealtimeSidebarUnreadCounts: async (
    { commit, dispatch, state = {} },
    params = null
  ) => {
    const requestParams = params || state.conversationFilters || {};
    if (!requestParams.communicationThreadMode) {
      return dispatch('fetchSidebarUnreadCounts', requestParams);
    }

    sidebarUnreadCountsRequestId += 1;
    const requestId = sidebarUnreadCountsRequestId;
    const requestGeneration = conversationListRequestGeneration;
    try {
      const response = requestParams.queryData
        ? await CommunicationThreadApi.filterSidebarUnreadCounts(requestParams)
        : await CommunicationThreadApi.sidebarUnreadCounts(requestParams);
      if (
        requestGeneration !== conversationListRequestGeneration ||
        requestId !== sidebarUnreadCountsRequestId
      ) {
        return undefined;
      }

      const counts = response.data?.counts || {};
      commit(types.SET_CONVERSATION_SIDEBAR_UNREAD_COUNTS, counts);
      return counts;
    } catch (error) {
      // Keep the last known sidebar counts if the lightweight refresh fails.
      return undefined;
    }
  },

  // Search box of the conversation list. The server searches all statuses and assignees, so the results are only
  // added to the store (to open them and keep them live); the list, its pagination and its counters stay as they were.
  fetchListSearchResults: async (
    { commit, dispatch },
    { q, page = 1, communicationThreadMode = false }
  ) => {
    const api = communicationThreadMode
      ? CommunicationThreadApi
      : ConversationApi;
    const {
      data: { data },
    } = await api.listSearch({ q, page });
    const payload = data.payload || [];
    const conversations = communicationThreadMode
      ? payload.map(buildCommunicationThreadConversation)
      : payload;

    commit(types.SET_ALL_CONVERSATION, conversations);
    dispatch('conversationLabels/setBulkConversationLabels', conversations);
    setContacts(commit, conversations);
    return { conversations, meta: data.meta || {} };
  },

  fetchFilteredConversations: async (
    { commit, state, dispatch, rootState },
    params
  ) => {
    const { expectedRouteFullPath, ...requestParams } = params || {};
    if (!isExpectedRouteCurrent(rootState, expectedRouteFullPath)) return;

    const requestGeneration = startConversationListRequest();
    const inFlightBuffer = createReconcileInFlightBuffer();
    commit(types.SET_LIST_LOADING_STATUS);
    try {
      const isFirstPage = Number(requestParams.page || 1) === 1;
      const filterApi = requestParams?.communicationThreadMode
        ? CommunicationThreadApi
        : ConversationApi;
      if (requestParams?.communicationThreadMode && isFirstPage) {
        dispatch('fetchSidebarUnreadCounts', requestParams);
      }
      // Thread filters never carry counts (fetched apart); native ones only on the first page.
      const { data } = requestParams?.communicationThreadMode
        ? await filterApi.filter(requestParams)
        : await filterApi.filter(requestParams, { includeMeta: isFirstPage });
      if (requestGeneration !== conversationListRequestGeneration) return;
      if (!isExpectedRouteCurrent(rootState, expectedRouteFullPath)) {
        commit(types.CLEAR_LIST_LOADING_STATUS);
        return;
      }
      releaseReconcileInFlightBuffer(inFlightBuffer);
      const rawResponseData = requestParams?.communicationThreadMode
        ? {
            meta: data.data?.meta || {},
            payload: (data.data?.payload || []).map(
              buildCommunicationThreadConversation
            ),
          }
        : data;
      const preparedPayload = prepareConversationListPayload(
        rawResponseData?.payload,
        state,
        inFlightBuffer
      );
      const responseData =
        preparedPayload === rawResponseData?.payload
          ? rawResponseData
          : { ...rawResponseData, payload: preparedPayload };
      buildConversationList(
        { commit, dispatch },
        requestParams,
        responseData,
        'appliedFilters',
        isFirstPage
      );
      await replayInFlightListEvents(
        inFlightBuffer,
        { commit, state, dispatch, rootState },
        actions
      );
    } catch (error) {
      if (requestGeneration === conversationListRequestGeneration) {
        commit(types.CLEAR_LIST_LOADING_STATUS, { error: true });
      }
    } finally {
      releaseReconcileInFlightBuffer(inFlightBuffer);
    }
  },

  reconcileConversationList: async (
    { commit, state, dispatch, rootState },
    {
      communicationThreadMode = false,
      queryData = null,
      expectedRouteFullPath,
    } = {}
  ) => {
    if (!isExpectedRouteCurrent(rootState, expectedRouteFullPath)) return;

    const requestGeneration = conversationListRequestGeneration;
    const deletionRevision = state.deletionRevision;
    const deletionScope = state.deletionScope;
    const baseFilters = state.conversationFilters || {};
    const inFlightBuffer = createReconcileInFlightBuffer();

    try {
      let conversations = [];
      if (queryData) {
        const {
          crmPipelineId,
          crmStageId,
          appointmentStatus,
          labelsScope,
          teamScope,
          unread,
          waitingForCallback,
          callsOnly,
          awaitingReply,
          sortBy,
        } = baseFilters;
        const routeFilters = Object.fromEntries(
          Object.entries({
            crmPipelineId,
            crmStageId,
            appointmentStatus,
            labelsScope,
            teamScope,
            unread,
            waitingForCallback,
            callsOnly,
            awaitingReply,
            sortBy,
          }).filter(([, value]) => value !== undefined)
        );
        const filterParams = {
          ...routeFilters,
          queryData,
          page: 1,
          communicationThreadMode,
        };
        const filterApi = communicationThreadMode
          ? CommunicationThreadApi
          : ConversationApi;
        const { data } = communicationThreadMode
          ? await filterApi.filter(filterParams)
          : await filterApi.filter(filterParams, { includeMeta: false });
        const payload = communicationThreadMode
          ? data?.data?.payload || []
          : data?.payload || [];
        conversations = communicationThreadMode
          ? payload.map(buildCommunicationThreadConversation)
          : payload;
      } else if (communicationThreadMode) {
        const {
          data: { data },
        } = await CommunicationThreadApi.get({
          ...baseFilters,
          page: 1,
          includeMeta: false,
        });
        conversations = (data?.payload || []).map(
          buildCommunicationThreadConversation
        );
      } else {
        const {
          data: { data },
        } = await ConversationApi.get({
          ...baseFilters,
          page: 1,
          updatedWithin: null,
          includeMeta: false,
        });
        conversations = data?.payload || [];
      }

      if (
        requestGeneration !== conversationListRequestGeneration ||
        state.deletionRevision !== deletionRevision ||
        state.deletionScope !== deletionScope ||
        !isExpectedRouteCurrent(rootState, expectedRouteFullPath)
      ) {
        return;
      }

      releaseReconcileInFlightBuffer(inFlightBuffer);

      const freshConversations = prepareConversationListPayload(
        conversations,
        state,
        inFlightBuffer,
        { dropStale: true }
      );

      if (freshConversations.length || !conversations.length) {
        commit(types.SET_ALL_CONVERSATION, freshConversations);
        dispatch(
          'conversationLabels/setBulkConversationLabels',
          freshConversations
        );
        setContacts(commit, freshConversations);
      }

      // Replay realtime and read-state updates received while the HTTP snapshot was in flight.
      await replayInFlightListEvents(
        inFlightBuffer,
        { commit, state, dispatch, rootState },
        actions
      );
    } catch (error) {
      // Keep existing list state on transient background reconciliation errors.
    } finally {
      releaseReconcileInFlightBuffer(inFlightBuffer);
    }
  },

  emptyAllConversations({ commit }) {
    commit(types.EMPTY_ALL_CONVERSATION);
  },

  clearSelectedState({ commit }) {
    commit(types.CLEAR_CURRENT_CHAT_WINDOW);
  },

  fetchPreviousMessages: async (context, data) => {
    const { commit, state, rootState } = context;
    if (!isExpectedRouteCurrent(rootState, data.expectedRouteFullPath)) return;
    try {
      const conversationType = activeChatTypeForPayload(state, data);
      const selectedChat = findActiveChatById(
        state,
        data.conversationId,
        conversationType
      );

      const threaded =
        isCommunicationThread(selectedChat) ||
        conversationType === 'communication_thread';
      const response = await readDeletionStablePage(context, () =>
        threaded
          ? CommunicationThreadApi.messages(data.conversationId, {
              after: data.after,
              before: data.before,
              ...(data.around ? { around: data.around } : {}),
              ...(data.aroundLimit ? { around_limit: data.aroundLimit } : {}),
              include_history: true,
              ...(data.includeTarget ? { include_target: true } : {}),
            })
          : MessageApi.getPreviousMessages(data)
      );
      if (
        !response ||
        !isExpectedRouteCurrent(rootState, data.expectedRouteFullPath)
      )
        return;
      const currentChat = findActiveChatById(
        state,
        data.conversationId,
        conversationType
      );
      if (selectedChat && !currentChat) return;
      const page = projectMessagePage(
        state,
        currentChat || {
          id: data.conversationId,
          is_communication_thread: threaded,
        },
        response.data.meta,
        response.data.payload
      );
      if (!page) return;
      const { meta, payload: messagesPayload } = page;
      if (currentChat) {
        commit(types.UPDATE_CONVERSATION, {
          id: currentChat.id,
          ...(threaded
            ? {
                is_communication_thread: true,
                channels: meta.channels,
                ...(meta.channels_complete === true
                  ? { channels_complete: true }
                  : {}),
              }
            : {}),
          meta: {
            ...withFirstUnreadCursor(currentChat.meta, data, meta),
            ...(threaded
              ? { sender: meta.contact || currentChat.meta?.sender || {} }
              : {}),
          },
        });
      }
      commit(`conversationMetadata/${types.SET_CONVERSATION_METADATA}`, {
        id: data.conversationId,
        data: meta,
      });
      const isAroundRequest = Boolean(data.around);
      const isForwardRequest = Boolean(
        data.after && !data.before && !data.around
      );
      const isLatestReload = Boolean(
        data.replaceWindow && !data.around && !data.after && !data.before
      );
      let hasMoreAfter;
      if (typeof meta?.has_more_after === 'boolean') {
        hasMoreAfter = meta.has_more_after;
      } else if (isLatestReload) {
        hasMoreAfter = false;
      }
      const hasMoreBefore =
        typeof meta?.has_more_before === 'boolean'
          ? meta.has_more_before
          : undefined;
      commit(
        types.SET_PREVIOUS_CONVERSATIONS,
        withConversationType(
          {
            id: data.conversationId,
            data: messagesPayload,
            ...(isAroundRequest || data.replaceWindow
              ? { replaceWindow: true }
              : {}),
            ...(typeof hasMoreAfter === 'boolean' ? { hasMoreAfter } : {}),
            ...(typeof hasMoreBefore === 'boolean' ? { hasMoreBefore } : {}),
          },
          conversationType
        )
      );
      if (!messagesPayload.length && !isForwardRequest && !isAroundRequest) {
        commit(
          types.SET_ALL_MESSAGES_LOADED,
          withConversationType({ id: data.conversationId }, conversationType)
        );
      }
    } catch (error) {
      // Handle error
    }
  },

  fetchAllAttachments: async ({ commit, state = {}, rootState }, payload) => {
    let attachments = [];
    let requestSucceeded = false;
    const { conversationId, isCommunicationThread: isThreadAttachmentTarget } =
      resolveAttachmentTarget(state, payload);
    const attachmentConversationType = isThreadAttachmentTarget
      ? 'communication_thread'
      : 'conversation';
    const expectedContext =
      payload && typeof payload === 'object' ? payload : {};
    const hasExpectedContext = Boolean(
      expectedContext.expectedRouteFullPath ||
        expectedContext.expectedAccountId !== undefined ||
        expectedContext.expectedSelectedChatId !== undefined ||
        expectedContext.expectedSelectedChatType !== undefined
    );
    const isExpectedContextCurrent = () => {
      if (!hasExpectedContext) return true;

      const currentRoute = rootState?.route;
      if (
        expectedContext.expectedRouteFullPath &&
        currentRoute?.fullPath !== expectedContext.expectedRouteFullPath
      ) {
        return false;
      }
      if (
        expectedContext.expectedAccountId !== undefined &&
        String(currentRoute?.params?.accountId) !==
          String(expectedContext.expectedAccountId)
      ) {
        return false;
      }
      if (
        expectedContext.expectedSelectedChatId !== undefined &&
        String(state.selectedChatId) !==
          String(expectedContext.expectedSelectedChatId)
      ) {
        return false;
      }
      if (
        expectedContext.expectedSelectedChatType !== undefined &&
        state.selectedChatType !== expectedContext.expectedSelectedChatType
      ) {
        return false;
      }
      return true;
    };

    if (!isExpectedContextCurrent()) return attachments;
    const fetchPage = page => {
      // The first page is the default one, so only later pages name the page.
      const pageOptions = page > 1 ? [{ page }] : [];
      return isThreadAttachmentTarget
        ? CommunicationThreadApi.attachments(conversationId, ...pageOptions)
        : ConversationApi.getAllAttachments(conversationId, ...pageOptions);
    };
    let totalCount;
    let isComplete = false;

    // The realtime feed adds new attachments to the store while the pages load. They are the newest ones, so they come
    // before every page that is fetched later and are never on one: they are kept. What the store held before is
    // replaced only when every page is loaded.
    const getCurrentAttachments = () =>
      readScopedAttachmentEntry(
        state.attachments,
        conversationId,
        attachmentConversationType
      ) || [];
    const idsAtStart = new Set(getCurrentAttachments().map(({ id }) => id));
    const commitLoaded = () => {
      if (!isExpectedContextCurrent()) return;

      const fetchedIds = new Set(attachments.map(({ id }) => id));
      const kept = getCurrentAttachments().filter(
        ({ id }) => !fetchedIds.has(id) && !(isComplete && idsAtStart.has(id))
      );
      const data = [...attachments, ...kept];
      commit(types.SET_ALL_ATTACHMENTS, {
        id: conversationId,
        conversationType: attachmentConversationType,
        data,
        ...optionalTotal(
          totalCount === undefined
            ? undefined
            : Math.max(totalCount, data.length)
        ),
      });
    };

    try {
      const { data } = await fetchPage(1);
      attachments = data.payload;
      totalCount = toCount(data.meta?.total_count);
      requestSucceeded = true;

      // The endpoint is paged, so a person with a long history has more than the first page. Keep loading until
      // every attachment is here, and show each page as soon as it is loaded. A failing later page leaves the pages
      // loaded so far; the panel reports the shortfall. Only the chat itself ends the loop: a change of the route
      // query (a list filter) must not throw away a load that is half done.
      let page = 1;
      while (
        totalCount !== undefined &&
        attachments.length < totalCount &&
        page < MAX_ATTACHMENT_PAGES &&
        isExpectedContextCurrent()
      ) {
        commitLoaded();
        page += 1;
        // eslint-disable-next-line no-await-in-loop
        const { data: pageData } = await fetchPage(page);
        const pageAttachments = pageData.payload || [];
        if (!pageAttachments.length) break;

        attachments = mergeAttachmentPage(attachments, pageAttachments);
      }
      isComplete = true;
    } catch (error) {
      // in case of error, log the error and continue
      Sentry.setContext('Conversation', {
        id: conversationId,
        type: isThreadAttachmentTarget
          ? 'communication_thread'
          : 'conversation',
      });
      Sentry.captureException(error);
    } finally {
      // A delayed request must not replace the current chat's attachments after
      // the account, route, or selected chat changes.
      if (requestSucceeded) {
        commitLoaded();
      } else if (isExpectedContextCurrent()) {
        commit(types.SET_ALL_ATTACHMENTS, {
          id: conversationId,
          conversationType: attachmentConversationType,
          data: getCurrentAttachments(),
          ...optionalTotal(
            readScopedAttachmentEntry(
              state.attachmentTotals,
              conversationId,
              attachmentConversationType
            )
          ),
        });
      }
    }

    return requestSucceeded && isExpectedContextCurrent() ? attachments : [];
  },

  syncActiveConversationMessages: async (
    context,
    {
      conversationId,
      conversationType: requestedConversationType,
      expectedRouteFullPath,
    }
  ) => {
    const { commit, state, dispatch, rootState } = context;
    if (!isExpectedRouteCurrent(rootState, expectedRouteFullPath)) return;
    const { syncConversationsMessages } = state;
    const selectedChat = findActiveChatById(
      state,
      conversationId,
      requestedConversationType
    );
    if (!selectedChat) return;
    const conversationType =
      activeChatTypeForPayload(state, {
        conversationId,
        conversationType: requestedConversationType,
      }) ||
      (isCommunicationThread(selectedChat) ? 'communication_thread' : null);
    const syncKey = conversationType
      ? `${conversationType}:${conversationId}`
      : conversationId;
    const initialMessages = [...(selectedChat.messages || [])];
    const initialLoadedIdSet = new Set(
      initialMessages
        .filter(hasPersistedServerMessageId)
        .map(msg => String(msg.id))
    );
    const initialUnsettledOutgoing = initialMessages.filter(
      isUnsettledOutgoingMessage
    );
    const rawStoredCursor =
      syncConversationsMessages[syncKey] ??
      syncConversationsMessages[conversationId] ??
      null;
    const storedCursor =
      rawStoredCursor !== null &&
      !initialMessages.some(
        msg =>
          isTemporaryClientMessage(msg) &&
          String(msg.id).trim() === String(rawStoredCursor).trim()
      )
        ? rawStoredCursor
        : null;
    let afterCursor =
      storedCursor ?? lastPersistedMessageId(initialMessages) ?? undefined;
    const reconciledIds = new Set();
    const fetchedNewMessages = [];

    try {
      let currentChat = selectedChat;
      let pageCount = 0;
      let hasMoreForwardPages = true;

      // 1. Continuous forward catch-up from the last persisted message cursor
      // until the server returns fewer than SYNC_AFTER_PAGE_LIMIT records.
      while (hasMoreForwardPages && pageCount < MAX_SYNC_CATCH_UP_PAGES) {
        pageCount += 1;
        const cursorForPage = afterCursor;
        // eslint-disable-next-line no-await-in-loop
        const response = await readDeletionStablePage(context, () =>
          selectedChat.is_communication_thread
            ? CommunicationThreadApi.messages(conversationId, {
                after: cursorForPage,
                include_history: true,
              })
            : MessageApi.getPreviousMessages({
                conversationId,
                after: cursorForPage,
              })
        );
        if (
          !response ||
          !isExpectedRouteCurrent(rootState, expectedRouteFullPath)
        ) {
          return;
        }
        currentChat = findActiveChatById(
          state,
          conversationId,
          conversationType
        );
        if (!currentChat) return;

        const rawPayload = Array.isArray(response.data?.payload)
          ? response.data.payload
          : [];
        const page = projectMessagePage(
          state,
          currentChat,
          response.data.meta,
          rawPayload
        );
        if (!page) return;

        const { meta, payload } = page;
        payload.forEach(msg => {
          if (msg?.id !== undefined && msg?.id !== null) {
            reconciledIds.add(String(msg.id));
          }
          fetchedNewMessages.push(msg);
        });

        commit(`conversationMetadata/${types.SET_CONVERSATION_METADATA}`, {
          id: conversationId,
          data: meta,
        });
        if (currentChat.is_communication_thread) {
          commit(types.UPDATE_CONVERSATION, {
            id: currentChat.id,
            is_communication_thread: true,
            channels: meta.channels,
            ...(meta.channels_complete === true
              ? { channels_complete: true }
              : {}),
          });
        }

        if (
          payload.length > 0 ||
          (pageCount === 1 && !initialUnsettledOutgoing.length)
        ) {
          commit(
            types.SET_PREVIOUS_CONVERSATIONS,
            withConversationType(
              {
                id: conversationId,
                data: payload,
              },
              conversationType
            )
          );
        }

        const nextCursor = lastPersistedMessageId(rawPayload);
        if (
          cursorForPage !== undefined &&
          cursorForPage !== null &&
          rawPayload.length >= SYNC_AFTER_PAGE_LIMIT &&
          nextCursor !== null &&
          String(nextCursor) !== String(cursorForPage)
        ) {
          afterCursor = nextCursor;
          commit(types.SET_LAST_MESSAGE_ID_IN_SYNC_CONVERSATION, {
            conversationId,
            ...(conversationType ? { conversationType } : {}),
            messageId: afterCursor,
          });
        } else {
          hasMoreForwardPages = false;
        }
      }

      if (hasMoreForwardPages) return;

      // 2. Separately reconcile delivery/read/failed statuses on already-loaded
      // unsettled outgoing messages without moving the forward cursor or creating gaps.
      const unreconciledOutgoing = initialUnsettledOutgoing.filter(
        msg => !reconciledIds.has(String(msg.id))
      );
      if (unreconciledOutgoing.length > 0) {
        const firstUnsettled = unreconciledOutgoing[0];
        const lastUnsettled =
          unreconciledOutgoing[unreconciledOutgoing.length - 1];
        const lastUnsettledNumericId = Number(lastUnsettled.id);
        const allKnownMessages = [
          ...initialMessages,
          ...fetchedNewMessages,
          ...(currentChat.messages || []),
        ];
        const nextAnchorIds = allKnownMessages
          .filter(
            msg =>
              hasPersistedServerMessageId(msg) &&
              Number(msg.id) > lastUnsettledNumericId
          )
          .map(msg => Number(msg.id))
          .sort((a, b) => a - b);
        const nextAnchorId = nextAnchorIds[0] ?? null;

        const statusResponse = await readDeletionStablePage(context, () => {
          if (currentChat.is_communication_thread) {
            return CommunicationThreadApi.messages(
              conversationId,
              nextAnchorId !== null
                ? {
                    after: firstUnsettled.id,
                    before: nextAnchorId,
                    include_history: true,
                  }
                : {
                    after: firstUnsettled.id,
                    include_target: true,
                    include_history: true,
                  }
            );
          }
          return MessageApi.getPreviousMessages({
            conversationId,
            after: firstUnsettled.id,
            before:
              nextAnchorId !== null ? nextAnchorId : lastUnsettledNumericId + 1,
          });
        });

        if (
          statusResponse &&
          isExpectedRouteCurrent(rootState, expectedRouteFullPath)
        ) {
          const refreshedChat = findActiveChatById(
            state,
            conversationId,
            conversationType
          );
          if (!refreshedChat) return;
          const statusPage = projectMessagePage(
            state,
            refreshedChat,
            statusResponse.data.meta,
            statusResponse.data.payload
          );
          const statusUpdates = (statusPage?.payload || []).filter(msg =>
            initialLoadedIdSet.has(String(msg?.id))
          );
          if (statusUpdates.length > 0) {
            commit(
              types.SET_PREVIOUS_CONVERSATIONS,
              withConversationType(
                {
                  id: conversationId,
                  data: statusUpdates,
                },
                conversationType
              )
            );
          }
        } else if (!isExpectedRouteCurrent(rootState, expectedRouteFullPath)) {
          return;
        }
      }

      commit(types.SET_LAST_MESSAGE_ID_IN_SYNC_CONVERSATION, {
        conversationId,
        ...(conversationType ? { conversationType } : {}),
        messageId: null,
      });
      if (currentChat.is_communication_thread) {
        await dispatch(
          'markCommunicationThreadRead',
          { id: currentChat.id },
          { root: true }
        );
      } else {
        await dispatch(
          'markMessagesRead',
          { id: conversationId },
          { root: true }
        );
      }
    } catch (error) {
      // Handle error
    }
  },

  setConversationLastMessageId: async (
    { commit, state },
    { conversationId, conversationType: requestedConversationType }
  ) => {
    const selectedChat = findActiveChatById(
      state,
      conversationId,
      requestedConversationType
    );
    if (!selectedChat) return;
    const conversationType =
      activeChatTypeForPayload(state, {
        conversationId,
        conversationType: requestedConversationType,
      }) ||
      (isCommunicationThread(selectedChat) ? 'communication_thread' : null);
    const messageId = lastPersistedMessageId(selectedChat.messages || []);
    if (messageId === null) return;
    commit(types.SET_LAST_MESSAGE_ID_IN_SYNC_CONVERSATION, {
      conversationId,
      ...(conversationType ? { conversationType } : {}),
      messageId,
    });
  },

  async fetchMessagesAround(
    { dispatch },
    {
      conversationId,
      conversationType,
      messageId,
      aroundLimit,
      expectedRouteFullPath,
    }
  ) {
    if (!conversationId || !messageId) return;
    await dispatch('fetchPreviousMessages', {
      conversationId,
      ...(conversationType ? { conversationType } : {}),
      around: messageId,
      ...(aroundLimit ? { aroundLimit } : {}),
      ...(expectedRouteFullPath !== undefined ? { expectedRouteFullPath } : {}),
    });
  },

  async fetchNextMessages(
    { dispatch },
    { conversationId, conversationType, after, expectedRouteFullPath }
  ) {
    if (!conversationId || !after) return;
    await dispatch('fetchPreviousMessages', {
      conversationId,
      ...(conversationType ? { conversationType } : {}),
      after,
      ...(expectedRouteFullPath !== undefined ? { expectedRouteFullPath } : {}),
    });
  },

  async reloadLatestMessages(
    { dispatch, commit },
    { conversationId, conversationType, expectedRouteFullPath }
  ) {
    if (!conversationId) return;
    commit(types.CLEAR_ALL_MESSAGES_LOADED, {
      id: conversationId,
      conversationType,
    });
    await dispatch('fetchPreviousMessages', {
      conversationId,
      ...(conversationType ? { conversationType } : {}),
      replaceWindow: true,
      ...(expectedRouteFullPath !== undefined ? { expectedRouteFullPath } : {}),
    });
  },

  async setActiveChat(
    { commit, dispatch, rootState },
    { data, after, expectedRouteFullPath, resumeActiveConversation = false }
  ) {
    if (!isExpectedRouteCurrent(rootState, expectedRouteFullPath)) return;

    commit(
      types.SET_CURRENT_CHAT_WINDOW,
      resumeActiveConversation ? { ...data, preserveUnreadCursor: true } : data
    );
    const conversationType = conversationStoreType(data);
    if (!resumeActiveConversation) {
      commit(types.CLEAR_ALL_MESSAGES_LOADED, {
        id: data.id,
        conversationType,
      });
    }
    if (needsMessageWindow(data, after)) {
      try {
        const fetchParams = {
          after,
          ...(!after && data.hasMoreAfterMessages
            ? { replaceWindow: true }
            : {}),
          ...(after && data.is_communication_thread
            ? { includeTarget: true }
            : {}),
          conversationId: data.id,
          conversationType,
          ...(expectedRouteFullPath !== undefined
            ? { expectedRouteFullPath }
            : {}),
        };

        if (
          after &&
          (!data.is_communication_thread ||
            Number(after) < Number(data.messages?.[0]?.id))
        ) {
          fetchParams.before = data.messages?.[0]?.id;
        }

        await dispatch('fetchPreviousMessages', fetchParams);
        if (!isExpectedRouteCurrent(rootState, expectedRouteFullPath)) return;
        commit(types.SET_CHAT_DATA_FETCHED, {
          id: data.id,
          conversationType,
        });
      } catch (error) {
        // Ignore error
      }
    }
  },

  assignAgent: async (
    { commit, dispatch, state, rootState },
    { conversationId, agentId, conversationType = null, throwOnError = false }
  ) => {
    try {
      const communicationThread = getCommunicationThreadTarget(
        state,
        conversationId,
        conversationType
      );
      if (communicationThread) {
        const response = await CommunicationThreadApi.update(conversationId, {
          assignee_id: agentId,
        });
        CommunicationThreadApi.invalidateListRequests();
        commitCommunicationThreadUpdate(commit, response.data);
        dispatch(
          'conversationStats/get',
          {
            ...(rootState?.conversations?.conversationFilters || {}),
            refreshPriority: 'realtime',
          },
          { root: true }
        );
        return;
      }

      const response = await ConversationApi.assignAgent({
        conversationId,
        agentId,
      });
      dispatch('setCurrentChatAssignee', {
        conversationId,
        assignee: response.data,
      });
    } catch (error) {
      if (throwOnError) throw error;
    }
  },

  setCurrentChatAssignee({ commit }, { conversationId, assignee }) {
    commit(types.ASSIGN_AGENT, { conversationId, assignee });
  },

  assignTeam: async (
    { commit, dispatch, state },
    { conversationId, teamId }
  ) => {
    try {
      const communicationThread = getCommunicationThreadById(
        state,
        conversationId
      );
      if (communicationThread) {
        const response = await CommunicationThreadApi.update(conversationId, {
          team_id: teamId,
        });
        commitCommunicationThreadUpdate(commit, response.data);
        return;
      }

      const response = await ConversationApi.assignTeam({
        conversationId,
        teamId,
      });
      dispatch('setCurrentChatTeam', { team: response.data, conversationId });
    } catch (error) {
      // Handle error
    }
  },

  setCurrentChatTeam({ commit }, { team, conversationId }) {
    commit(types.ASSIGN_TEAM, { team, conversationId });
  },

  toggleStatus: async (
    { commit, dispatch, rootState, state },
    {
      conversationId,
      status,
      snoozedUntil = null,
      customAttributes = null,
      statusReason = null,
      conversationType = null,
    }
  ) => {
    invalidateConversationListRequest(commit);
    try {
      const communicationThread = getCommunicationThreadTarget(
        state,
        conversationId,
        conversationType
      );
      if (communicationThread) {
        const response = await CommunicationThreadApi.update(conversationId, {
          status,
          snoozed_until: snoozedUntil,
          status_reason: statusReason,
        });
        commitCommunicationThreadUpdate(commit, response.data);
        dispatch(
          'conversationStats/get',
          {
            ...(rootState?.conversations?.conversationFilters || {}),
            refreshPriority: 'realtime',
          },
          { root: true }
        );
        return;
      }

      // Update custom attributes first if provided
      if (customAttributes) {
        const response = await ConversationApi.updateCustomAttributes({
          conversationId,
          customAttributes,
        });
        const { custom_attributes } = response.data;
        commit(types.UPDATE_CONVERSATION_CUSTOM_ATTRIBUTES, {
          conversationId,
          customAttributes: custom_attributes,
        });
      }

      const {
        data: {
          payload: {
            current_status: updatedStatus,
            snoozed_until: updatedSnoozedUntil,
          } = {},
        } = {},
      } = await ConversationApi.toggleStatus({
        conversationId,
        status,
        snoozedUntil,
        statusReason,
      });
      commit(types.CHANGE_CONVERSATION_STATUS, {
        conversationId,
        conversationType: 'conversation',
        status: updatedStatus,
        snoozedUntil: updatedSnoozedUntil,
      });
      dispatch(
        'conversationStats/get',
        {
          ...(rootState?.conversations?.conversationFilters || {}),
          refreshPriority: 'realtime',
        },
        { root: true }
      );
    } catch (error) {
      if (conversationType === 'communication_thread') throw error;
    }
  },

  // Pass add / remove (what changed) rather than labels (the whole list): the server writes the change to the
  // person's contact and all its conversations, and a list that is out of date can no longer erase a label.
  updateCommunicationThreadLabels: async (
    { commit },
    { conversationId, labels, add, remove }
  ) => {
    const isChange = Array.isArray(add) || Array.isArray(remove);
    const response = isChange
      ? await CommunicationThreadApi.changeLabels(conversationId, {
          add,
          remove,
        })
      : await CommunicationThreadApi.updateLabels(conversationId, labels);
    const updatedLabels = response.data?.payload || labels || [];
    commitCommunicationThreadUpdate(commit, {
      id: conversationId,
      labels: updatedLabels,
    });
    return updatedLabels;
  },

  createPendingMessageAndSend: async ({ dispatch }, data) => {
    const pendingMessage = createPendingMessage(data);
    return dispatch('sendMessageWithData', pendingMessage);
  },

  sendMessageWithData: async (context, pendingMessage) => {
    // The first message of a person who has no dialog yet: the draft turns into the dialog when the server has made it.
    if (pendingMessage.person_contact_id) {
      return context.dispatch('sendPersonDialogMessage', pendingMessage);
    }
    const { commit } = context;
    const { conversation_id: conversationId, id } = pendingMessage;
    const communicationThreadId =
      pendingMessage.communication_thread_id ||
      pendingMessage.communicationThreadId;
    const addMessage = message => {
      recordInFlightReconcileEvent(
        { type: 'message', payload: message },
        context.state
      );
      commit(types.ADD_MESSAGE, message);
      if (communicationThreadId) {
        commit(types.ADD_MESSAGE_TO_CHAT, {
          chatId: communicationThreadId,
          message,
        });
      }
    };

    try {
      addMessage({
        ...pendingMessage,
        status: MESSAGE_STATUS.PROGRESS,
      });
      let response;
      if (hasMessageFailedWithExternalError(pendingMessage)) {
        response = await MessageApi.retry(conversationId, id);
      } else if (communicationThreadId) {
        response = await CommunicationThreadApi.createMessage(
          communicationThreadId,
          pendingMessage
        );
      } else {
        response = await MessageApi.create(pendingMessage);
      }
      const threadMessage = {
        ...response.data,
        communication_thread_id: communicationThreadId,
      };
      if (
        communicationThreadId &&
        messageDeletionAuthorityTarget(context.state, threadMessage) &&
        !(await admitMessageDeletionAuthority(context, threadMessage))
      )
        return null;
      if (response.data?.communication_thread) {
        commitCommunicationThreadUpdate(
          commit,
          response.data.communication_thread
        );
      }
      const targetThread = communicationThreadId
        ? (context.state?.allConversations || []).find(
            chat =>
              isCommunicationThread(chat) &&
              String(chat.id) === String(communicationThreadId)
          )
        : null;
      const needsThreadTag =
        Boolean(communicationThreadId) &&
        !response.data?.communication_thread_id &&
        (!targetThread ||
          !isMessageInCommunicationThread(targetThread, response.data));
      const resolvedStatus =
        typeof response.data?.status === 'string' &&
        response.data.status.trim() !== ''
          ? response.data.status
          : MESSAGE_STATUS.SENT;
      addMessage({
        ...response.data,
        ...(needsThreadTag
          ? { communication_thread_id: communicationThreadId }
          : {}),
        status: resolvedStatus,
      });
      commit(types.ADD_CONVERSATION_ATTACHMENTS, {
        ...response.data,
        status: resolvedStatus,
      });
      return response.data;
    } catch (error) {
      const persistedMessage = findPersistedMessageForPending(
        context.state,
        pendingMessage,
        { communicationThreadId, conversationId }
      );
      if (
        persistedMessage &&
        CONFIRMED_OUTGOING_STATUSES.has(persistedMessage.status)
      ) {
        if (persistedMessage.attachments?.length) {
          commit(types.ADD_CONVERSATION_ATTACHMENTS, persistedMessage);
        }
        return persistedMessage;
      }
      if (
        persistedMessage &&
        persistedMessage.status === MESSAGE_STATUS.FAILED &&
        (!hasPersistedServerMessageId(pendingMessage) ||
          Boolean(persistedMessage.content_attributes?.external_error))
      ) {
        throw error;
      }
      const errorMessage = error.response
        ? error.response.data?.error
        : undefined;
      addMessage({
        ...pendingMessage,
        meta: {
          error: errorMessage,
        },
        status: MESSAGE_STATUS.FAILED,
      });
      throw error;
    }
  },

  async addMessage(context, message) {
    const { commit, rootGetters, state } = context;
    // Hidden timeline events must not move the open conversation or its unread state.
    if (isCaptainToolActivityMessage(message)) return;
    if (
      messageDeletionAuthorityTarget(state, message) &&
      !(await admitMessageDeletionAuthority(context, message))
    )
      return;

    recordInFlightReconcileEvent({ type: 'message', payload: message }, state);
    commit(types.ADD_MESSAGE, message);
    addMessageToCommunicationThreads(commit, state, message);
    if (message.message_type === MESSAGE_TYPE.INCOMING) {
      commit(types.SET_CONVERSATION_CAN_REPLY, {
        conversationId: message.conversation_id,
        canReply: true,
      });
    }
    if (isDeletedMessage(message)) {
      commit(types.DELETE_CONVERSATION_ATTACHMENTS, message);
    } else if (
      message.message_type === MESSAGE_TYPE.INCOMING ||
      message.attachments?.length
    ) {
      commit(types.ADD_CONVERSATION_ATTACHMENTS, message);
    }
    handleVoiceCallCreated(message, rootGetters?.getCurrentUserID);
  },

  async updateMessage(context, message) {
    const { commit, rootGetters, state } = context;
    if (isCaptainToolActivityMessage(message)) return;
    if (
      messageDeletionAuthorityTarget(state, message) &&
      !(await admitMessageDeletionAuthority(context, message))
    )
      return;

    recordInFlightReconcileEvent({ type: 'message', payload: message }, state);
    commit(types.ADD_MESSAGE, message);
    addMessageToCommunicationThreads(commit, state, message);
    if (isDeletedMessage(message)) {
      commit(types.DELETE_CONVERSATION_ATTACHMENTS, message);
    } else if (message.attachments?.length) {
      commit(types.ADD_CONVERSATION_ATTACHMENTS, message);
    }
    handleVoiceCallUpdated(commit, message, rootGetters?.getCurrentUserID);
  },

  updateMessageContent: async (
    { commit, state },
    { conversationId, messageId, content }
  ) => {
    const { data } = await MessageApi.update(conversationId, messageId, {
      content,
    });
    recordInFlightReconcileEvent({ type: 'message', payload: data }, state);
    commit(types.ADD_MESSAGE, data);
    addMessageToCommunicationThreads(commit, state, data);
    return data;
  },

  toggleMessageReaction: async (
    { commit, state },
    { conversationId, messageId, emoji }
  ) => {
    const { data } = await MessageApi.reactToMessage(
      conversationId,
      messageId,
      emoji
    );
    recordInFlightReconcileEvent({ type: 'message', payload: data }, state);
    commit(types.ADD_MESSAGE, data);
    addMessageToCommunicationThreads(commit, state, data);
    return data;
  },

  deleteMessage: async function deleteLabels(
    { commit, state },
    { conversationId, messageId }
  ) {
    try {
      const { data } = await MessageApi.delete(conversationId, messageId);
      recordInFlightReconcileEvent({ type: 'message', payload: data }, state);
      commit(types.ADD_MESSAGE, data);
      addMessageToCommunicationThreads(commit, state, data);
      commit(types.DELETE_CONVERSATION_ATTACHMENTS, data);
    } catch (error) {
      throw new Error(error);
    }
  },

  ...conversationDeletionActions,

  async addConversation(context, conversation) {
    const { commit, state, dispatch, rootState } = context;
    if (requiresDeletionAuthority(state, conversation)) {
      conversation = await deletionAuthorityConversation(context, conversation);
      if (!conversation) return;
    }
    const { currentInbox, appliedFilters } = state;
    const {
      inbox_id: inboxId,
      meta: { sender },
    } = conversation;
    const hasAppliedFilters = !!appliedFilters.length;
    const isMatchingInboxFilter =
      !currentInbox || Number(currentInbox) === inboxId;
    if (
      !hasAppliedFilters &&
      !isOnFoldersView(rootState) &&
      !isOnMentionsView(rootState) &&
      !isOnParticipatingView(rootState) &&
      !isOnUnattendedView(rootState) &&
      isMatchingInboxFilter
    ) {
      recordInFlightReconcileEvent(
        { type: 'conversation_add', payload: conversation },
        state
      );
      commit(types.ADD_CONVERSATION, conversation);
      dispatch('contacts/setContact', sender);
    }
  },

  addMentions({ dispatch, rootState }, conversation) {
    if (isOnMentionsView(rootState)) {
      dispatch('updateConversation', conversation);
    }
  },

  addUnattended({ dispatch, rootState }, conversation) {
    if (isOnUnattendedView(rootState)) {
      dispatch('updateConversation', conversation);
    }
  },

  async updateConversation(context, conversation) {
    const { commit, dispatch, state } = context;
    if (state && requiresDeletionAuthority(state, conversation)) {
      conversation = await deletionAuthorityConversation(context, conversation);
      if (!conversation) return;
    }
    const {
      meta: { sender },
    } = conversation;

    recordInFlightReconcileEvent(
      { type: 'conversation_update', payload: conversation },
      state
    );
    commit(types.UPDATE_CONVERSATION, conversation);

    dispatch('conversationLabels/setConversationLabel', {
      id: conversation.id,
      data: conversation.labels,
    });

    dispatch('contacts/setContact', sender);
  },

  async updateCommunicationThreadRealtime(context, payload) {
    const { commit, dispatch, state } = context;
    const identityPayload = {
      ...payload,
      id: payload.communication_thread_id || payload.id,
      is_communication_thread: true,
    };
    if (state && requiresDeletionAuthority(state, identityPayload)) {
      const authoritative = await deletionAuthorityConversation(
        context,
        identityPayload
      );
      if (authoritative) commitCommunicationThreadUpdate(commit, authoritative);
      return;
    }
    // Keep realtime patches received during this list request. Replay them
    // after its snapshot rather than dropping the page or starting more GETs.
    recordInFlightReconcileEvent({ type: 'thread_realtime', payload }, state);
    CommunicationThreadApi.invalidateListRequests();
    const communicationThread = commitCommunicationThreadUpdate(
      commit,
      payload,
      { realtime: true }
    );
    communicationThreadRealtimeMessages(payload).forEach(message => {
      commit(types.ADD_MESSAGE_TO_CHAT, {
        chatId: communicationThread.id,
        message,
      });
    });
    const sender = payload?.meta?.sender;
    if (sender?.id) {
      dispatch('contacts/setContact', sender);
    }
    // The person wrote, or a colleague wrote first, while their empty dialog was open: it is a real dialog now.
    if (
      state?.personDialog &&
      !isPersonDialogSending(state.personDialog) &&
      String(payload?.contact_id) === String(state.personDialog.contactId)
    ) {
      dispatch('promotePersonDialog', {
        contactId: payload.contact_id,
        communicationThreadId: communicationThread.id,
      });
    }
    if (Object.prototype.hasOwnProperty.call(payload || {}, 'labels')) {
      dispatch('conversationLabels/setConversationLabel', {
        id: communicationThread.id,
        data: payload.labels,
      });
    }
    if (payload?.source_event === 'conversation.contact_changed') {
      dispatch('fetchCommunicationThreads');
    }
  },

  updateConversationLastActivity(
    { commit },
    { conversationId, lastActivityAt }
  ) {
    commit(types.UPDATE_CONVERSATION_LAST_ACTIVITY, {
      lastActivityAt,
      conversationId,
    });
  },

  setChatStatusFilter({ commit }, data) {
    commit(types.CHANGE_CHAT_STATUS_FILTER, data);
  },

  setChatSortFilter({ commit }, data) {
    commit(types.CHANGE_CHAT_SORT_FILTER, data);
  },

  updateAssignee({ commit }, data) {
    commit(types.UPDATE_ASSIGNEE, data);
  },

  updateConversationContact({ commit }, data) {
    if (data.id) {
      commit(`contacts/${types.SET_CONTACT_ITEM}`, data);
    }
    commit(types.UPDATE_CONVERSATION_CONTACT, data);
  },

  updateContactInConversations({ commit }, contact) {
    commit(types.UPDATE_CONTACT_IN_CONVERSATIONS, contact);
  },

  setActiveInbox({ commit }, inboxId) {
    commit(types.SET_ACTIVE_INBOX, inboxId);
  },

  muteConversation: async ({ commit }, conversationId) => {
    try {
      await ConversationApi.mute(conversationId);
      commit(types.MUTE_CONVERSATION);
    } catch (error) {
      //
    }
  },

  unmuteConversation: async ({ commit }, conversationId) => {
    try {
      await ConversationApi.unmute(conversationId);
      commit(types.UNMUTE_CONVERSATION);
    } catch (error) {
      //
    }
  },

  sendEmailTranscript: async (_, { conversationId, email }) => {
    await ConversationApi.sendEmailTranscript({ conversationId, email });
  },

  updateCustomAttributes: async (
    { commit },
    { conversationId, customAttributes }
  ) => {
    const response = await ConversationApi.updateCustomAttributes({
      conversationId,
      customAttributes,
    });
    const { custom_attributes } = response.data;
    commit(types.UPDATE_CONVERSATION_CUSTOM_ATTRIBUTES, {
      conversationId,
      customAttributes: custom_attributes,
    });
  },

  setCommunicationThreadPinned: async (
    { commit },
    { conversationId, pinned }
  ) => {
    const payload = pinned
      ? { custom_attributes: { pinned: true } }
      : { destroy_custom_attributes: ['pinned'] };
    const response = await CommunicationThreadApi.update(
      conversationId,
      payload
    );
    commitCommunicationThreadUpdate(commit, response.data);
  },

  setConversationPinned: async (
    { dispatch, state },
    { conversationId, pinned, conversationType = null }
  ) => {
    const communicationThread = getCommunicationThreadTarget(
      state,
      conversationId,
      conversationType
    );
    if (communicationThread) {
      await dispatch('setCommunicationThreadPinned', {
        conversationId,
        pinned,
      });
      return;
    }

    if (pinned) {
      await dispatch('updateCustomAttributes', {
        conversationId,
        customAttributes: { pinned: true },
      });
      return;
    }

    await dispatch('deleteCustomAttributes', {
      conversationId,
      customAttributes: ['pinned'],
    });
  },

  deleteCustomAttributes: async (
    { commit },
    { conversationId, customAttributes }
  ) => {
    const response = await ConversationApi.destroyCustomAttributes({
      conversationId,
      customAttributes,
    });
    const { custom_attributes } = response.data;
    commit(types.UPDATE_CONVERSATION_CUSTOM_ATTRIBUTES, {
      conversationId,
      customAttributes: custom_attributes,
    });
  },

  setConversationFilters({ commit }, data) {
    commit(types.SET_CONVERSATION_FILTERS, data);
  },

  clearConversationFilters({ commit }) {
    commit(types.CLEAR_CONVERSATION_FILTERS);
  },

  setChatListFilters({ commit }, data) {
    commit(types.SET_CHAT_LIST_FILTERS, data);
  },

  updateChatListFilters({ commit }, data) {
    commit(types.UPDATE_CHAT_LIST_FILTERS, data);
  },

  assignPriority: async (
    { commit, dispatch, state },
    { conversationId, priority }
  ) => {
    try {
      const communicationThread = getCommunicationThreadById(
        state,
        conversationId
      );
      if (communicationThread) {
        const response = await CommunicationThreadApi.update(conversationId, {
          priority,
        });
        commitCommunicationThreadUpdate(commit, response.data);
        return;
      }

      await ConversationApi.togglePriority({
        conversationId,
        priority,
      });

      dispatch('setCurrentChatPriority', {
        priority,
        conversationId,
      });
    } catch (error) {
      // Handle error
    }
  },

  setCurrentChatPriority({ commit }, { priority, conversationId }) {
    commit(types.ASSIGN_PRIORITY, { priority, conversationId });
  },

  setContextMenuChatId({ commit }, chatId) {
    commit(types.SET_CONTEXT_MENU_CHAT_ID, chatId);
  },

  getInboxCaptainAssistantById: async ({ commit }, conversationId) => {
    try {
      const response = await ConversationApi.getInboxAssistant(conversationId);
      commit(types.SET_INBOX_CAPTAIN_ASSISTANT, response.data);
    } catch (error) {
      // Handle error
    }
  },

  ...messageReadActions,
  ...messageTranslateActions,
  ...personDialogActions,
};

export default actions;

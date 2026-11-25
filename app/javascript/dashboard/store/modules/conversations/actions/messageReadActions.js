import { throwErrorMessage } from 'dashboard/store/utils/api';
import { isCommunicationThread } from 'dashboard/helper/communicationThreadHelper';
import CommunicationThreadApi from '../../../../api/inbox/communicationThread';
import ConversationApi from '../../../../api/inbox/conversation';
import mutationTypes from '../../../mutation-types';
import { recordInFlightReconcileEvent } from '../helpers';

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

const shouldUseCommunicationThreadApi = (state, { id, conversationType }) => {
  if (conversationType === 'communication_thread') return true;
  if (conversationType === 'conversation') return false;

  return Boolean(getCommunicationThreadById(state, id));
};

const pendingCommunicationThreadReadRequests = new Map();

const executeCommunicationThreadRead = async (
  { commit, dispatch, state },
  data
) => {
  try {
    const { data: communicationThread } =
      await CommunicationThreadApi.markMessageRead(data);
    const lastSeen =
      communicationThread.agent_last_seen_at || Math.floor(Date.now() / 1000);
    const unreadPayload = {
      id: communicationThread.id,
      lastSeen,
      unreadCount: communicationThread.unread_count,
      conversationType: 'communication_thread',
    };
    if (communicationThread.channels) {
      unreadPayload.channels = communicationThread.channels;
    }
    recordInFlightReconcileEvent(
      { type: 'unread_update', payload: unreadPayload },
      state
    );
    commit(mutationTypes.UPDATE_MESSAGE_UNREAD_COUNT, unreadPayload);
    if (communicationThread.sidebar_counts_refresh_required !== false) {
      dispatch('fetchRealtimeSidebarUnreadCounts', {
        ...(state?.conversationFilters || {}),
        communicationThreadMode: true,
      });
    }
  } catch (error) {
    // Keep read state unchanged when the request fails.
  }
};

const markCommunicationThreadRead = (context, data) => {
  const requestKey = String(data.id);
  const pendingRequest = pendingCommunicationThreadReadRequests.get(requestKey);
  if (pendingRequest) return pendingRequest;

  const request = executeCommunicationThreadRead(context, data);
  pendingCommunicationThreadReadRequests.set(requestKey, request);
  request.finally(() => {
    if (pendingCommunicationThreadReadRequests.get(requestKey) === request) {
      pendingCommunicationThreadReadRequests.delete(requestKey);
    }
  });
  return request;
};

export default {
  markMessagesRead: async ({ commit, dispatch, state }, data) => {
    try {
      const {
        data: { id, agent_last_seen_at: lastSeen },
      } = await ConversationApi.markMessageRead(data);
      const unreadPayload = {
        id,
        lastSeen,
        unreadCount: 0,
      };
      recordInFlightReconcileEvent(
        { type: 'unread_update', payload: unreadPayload },
        state
      );
      commit(mutationTypes.UPDATE_MESSAGE_UNREAD_COUNT, unreadPayload);
      dispatch('fetchSidebarUnreadCounts');
    } catch (error) {
      // Handle error
    }
  },

  markCommunicationThreadRead,

  markMessagesUnread: async ({ commit, dispatch, state }, data) => {
    const { id } = data;
    try {
      if (shouldUseCommunicationThreadApi(state, data)) {
        const { data: communicationThread } =
          await CommunicationThreadApi.markMessagesUnread({ id });
        const unreadPayload = {
          id: communicationThread.id || id,
          lastSeen: communicationThread.agent_last_seen_at,
          unreadCount: communicationThread.unread_count,
          conversationType: 'communication_thread',
        };
        if (communicationThread.channels) {
          unreadPayload.channels = communicationThread.channels;
        }
        recordInFlightReconcileEvent(
          { type: 'unread_update', payload: unreadPayload },
          state
        );
        commit(mutationTypes.UPDATE_MESSAGE_UNREAD_COUNT, unreadPayload);
        dispatch('fetchSidebarUnreadCounts');
        return;
      }

      const response = await ConversationApi.markMessagesUnread({ id });
      const responseData = response?.data || {};
      const existingChat = (state?.allConversations || []).find(
        chat => String(chat.id) === String(id) && !isCommunicationThread(chat)
      );
      const fallbackLastSeen =
        existingChat?.last_incoming_message_at !== undefined &&
        existingChat?.last_incoming_message_at !== null
          ? Number(existingChat.last_incoming_message_at) - 1
          : existingChat?.agent_last_seen_at;
      const lastSeen =
        responseData.agent_last_seen_at !== undefined
          ? responseData.agent_last_seen_at
          : fallbackLastSeen;
      const unreadCount =
        responseData.unread_count !== undefined
          ? responseData.unread_count
          : Math.max(Number(existingChat?.unread_count) || 0, 1);
      const unreadPayload = {
        id,
        lastSeen,
        unreadCount,
      };
      recordInFlightReconcileEvent(
        { type: 'unread_update', payload: unreadPayload },
        state
      );
      commit(mutationTypes.UPDATE_MESSAGE_UNREAD_COUNT, unreadPayload);
      dispatch('fetchSidebarUnreadCounts');
    } catch (error) {
      throwErrorMessage(error);
    }
  },
};

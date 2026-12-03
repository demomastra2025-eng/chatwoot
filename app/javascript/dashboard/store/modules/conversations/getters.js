import { MESSAGE_TYPE } from 'shared/constants/messages';
import {
  applyPageFilters,
  applyRoleFilter,
  readScopedAttachmentEntry,
  sortComparator,
} from './helpers';
import filterQueryGenerator from 'dashboard/helper/filterQueryGenerator';
import { matchesFilters } from './helpers/filterHelpers';
import {
  getUserPermissions,
  getUserRole,
} from '../../../helper/permissionsHelper';
import camelcaseKeys from 'camelcase-keys';
import {
  PERSON_DIALOG_CHAT_TYPE,
  buildPersonDialogChat,
  isCommunicationThread,
} from 'dashboard/helper/communicationThreadHelper';
import { getUnreadIncomingMessages } from 'dashboard/helper/conversationHelper';

const conversationStoreType = conversation =>
  isCommunicationThread(conversation) ? 'communication_thread' : 'conversation';

const selectedChatAttachmentScope = ({
  selectedChatId,
  selectedChatType,
  allConversations = [],
}) => {
  if (selectedChatType) return selectedChatType;
  if (selectedChatId === undefined || selectedChatId === null) return null;

  const matched = allConversations.find(
    conversation => String(conversation?.id) === String(selectedChatId)
  );
  return matched ? conversationStoreType(matched) : null;
};

const selectedChatMatches = (
  conversation,
  selectedChatId,
  selectedChatType
) => {
  return (
    conversation.id === selectedChatId &&
    (!selectedChatType ||
      conversationStoreType(conversation) === selectedChatType)
  );
};

export const getSelectedChatConversation = ({
  allConversations,
  selectedChatId,
  selectedChatType,
}) =>
  allConversations.filter(conversation =>
    selectedChatMatches(conversation, selectedChatId, selectedChatType)
  );

const isConversationPinned = conversation =>
  Boolean(conversation?.custom_attributes?.pinned);

const sortPinnedFirst = (leftConversation, rightConversation) => {
  const leftPinned = isConversationPinned(leftConversation);
  const rightPinned = isConversationPinned(rightConversation);

  if (leftPinned === rightPinned) {
    return 0;
  }

  return leftPinned ? -1 : 1;
};

const sortConversations = (conversations, sortKey) => {
  return [...conversations].sort((leftConversation, rightConversation) => {
    const pinSort = sortPinnedFirst(leftConversation, rightConversation);
    if (pinSort !== 0) {
      return pinSort;
    }

    return sortComparator(leftConversation, rightConversation, sortKey);
  });
};

const getters = {
  getConversationDeletionOperations: _state => _state.deletionOperations || [],
  getConversationDeletionRevision: _state => _state.deletionRevision || 0,
  getAllConversations: ({ allConversations, chatSortFilter: sortKey }) => {
    return sortConversations(allConversations, sortKey);
  },
  getConversationSidebarUnreadCounts: ({ sidebarUnreadCounts }) => {
    return sidebarUnreadCounts;
  },
  getFilteredConversations: (
    { allConversations, chatSortFilter, appliedFilters },
    _,
    __,
    rootGetters
  ) => {
    const currentUser = rootGetters.getCurrentUser;
    const currentUserId = rootGetters.getCurrentUser.id;
    const currentAccountId = rootGetters.getCurrentAccountId;

    const permissions = getUserPermissions(currentUser, currentAccountId);
    const userRole = getUserRole(currentUser, currentAccountId);
    const filteredConversations = allConversations.filter(conversation => {
      const matchesFilterResult = matchesFilters(conversation, appliedFilters);
      const allowedForRole = applyRoleFilter(
        conversation,
        userRole,
        permissions,
        currentUserId
      );

      return matchesFilterResult && allowedForRole;
    });

    return sortConversations(filteredConversations, chatSortFilter);
  },
  getSelectedChat: ({
    selectedChatId,
    selectedChatType,
    allConversations,
    personDialog,
  }) => {
    if (selectedChatType === PERSON_DIALOG_CHAT_TYPE) {
      return buildPersonDialogChat(personDialog);
    }
    const selectedChat = allConversations.find(conversation =>
      selectedChatMatches(conversation, selectedChatId, selectedChatType)
    );
    return selectedChat || {};
  },
  getSelectedChatAttachments: _state => {
    const { selectedChatId, attachments } = _state;
    const scope = selectedChatAttachmentScope(_state);
    return readScopedAttachmentEntry(attachments, selectedChatId, scope) || [];
  },
  // True once the full-list load attempt settles (SET_ALL_ATTACHMENTS). A
  // failed refresh retains the current partial data so the panel can render it.
  // A list started by a message during the open chat is partial until fetched.
  getSelectedChatAttachmentsLoaded: _state => {
    const { selectedChatId, fullyLoadedAttachments = {} } = _state;
    if (selectedChatId === null || selectedChatId === undefined) return false;
    const scope = selectedChatAttachmentScope(_state);
    return Boolean(
      readScopedAttachmentEntry(fullyLoadedAttachments, selectedChatId, scope)
    );
  },
  // Real number of attachments of the open chat, 0 while it is not known.
  getSelectedChatAttachmentsTotal: _state => {
    const { selectedChatId, attachmentTotals = {} } = _state;
    const scope = selectedChatAttachmentScope(_state);
    return (
      readScopedAttachmentEntry(attachmentTotals, selectedChatId, scope) || 0
    );
  },
  getChatListFilters: ({ conversationFilters }) => conversationFilters,
  getLastEmailInSelectedChat: (stage, _getters) => {
    const selectedChat = _getters.getSelectedChat;
    const { messages = [] } = selectedChat;
    const lastEmail = [...messages].reverse().find(message => {
      const { message_type: messageType } = message;
      if (message.private) return false;

      return [MESSAGE_TYPE.OUTGOING, MESSAGE_TYPE.INCOMING].includes(
        messageType
      );
    });

    return lastEmail;
  },
  getMineChats: (_state, _, __, rootGetters) => activeFilters => {
    const currentUserID = rootGetters.getCurrentUser?.id;
    const filteredConversations = _state.allConversations.filter(
      conversation => {
        const { assignee } = conversation.meta || {};
        const isAssignedToMe = assignee && assignee.id === currentUserID;
        const shouldFilter = applyPageFilters(conversation, activeFilters);
        const isChatMine = isAssignedToMe && shouldFilter;

        return isChatMine;
      }
    );

    return sortConversations(filteredConversations, _state.chatSortFilter);
  },
  getAppliedConversationFiltersV2: _state => {
    // TODO: Replace existing one with V2 after migrating the filters to use camelcase
    return _state.appliedFilters.map(camelcaseKeys);
  },
  getAppliedConversationFilters: _state => {
    return _state.appliedFilters;
  },
  getAppliedConversationFiltersQuery: _state => {
    const hasAppliedFilters = _state.appliedFilters.length !== 0;
    return hasAppliedFilters ? filterQueryGenerator(_state.appliedFilters) : [];
  },
  getUnAssignedChats: _state => activeFilters => {
    const filteredConversations = _state.allConversations.filter(
      conversation => {
        const isUnAssigned = !conversation.meta?.assignee;
        const shouldFilter = applyPageFilters(conversation, activeFilters);
        return isUnAssigned && shouldFilter;
      }
    );

    return sortConversations(filteredConversations, _state.chatSortFilter);
  },
  getParticipatingChats: (_state, _, __, rootGetters) => activeFilters => {
    const currentUserId = rootGetters.getCurrentUser?.id;
    const getWatchers = rootGetters['conversationWatchers/getByConversationId'];
    return _state.allConversations.filter(conversation => {
      const watchers = getWatchers?.(conversation.id);
      // Watchers are only loaded for the conversation open in the detail
      // panel. If loaded and current user is not in them, filter it out.
      if (watchers && !watchers.some(w => w.id === currentUserId)) {
        return false;
      }
      return applyPageFilters(conversation, activeFilters);
    });
  },
  getAllStatusChats: (_state, _, __, rootGetters) => activeFilters => {
    const currentUser = rootGetters.getCurrentUser;
    const currentUserId = rootGetters.getCurrentUser.id;
    const currentAccountId = rootGetters.getCurrentAccountId;

    const permissions = getUserPermissions(currentUser, currentAccountId);
    const userRole = getUserRole(currentUser, currentAccountId);

    const filteredConversations = _state.allConversations.filter(
      conversation => {
        const shouldFilter = applyPageFilters(conversation, activeFilters);
        const allowedForRole = applyRoleFilter(
          conversation,
          userRole,
          permissions,
          currentUserId
        );

        return shouldFilter && allowedForRole;
      }
    );

    return sortConversations(filteredConversations, _state.chatSortFilter);
  },
  getChatListLoadingStatus: ({ listLoadingStatus }) => listLoadingStatus,
  getChatListLoadingError: ({ listLoadingError }) => Boolean(listLoadingError),
  getAllMessagesLoaded(_state) {
    const [chat] = getSelectedChatConversation(_state);
    return !chat || chat.allMessagesLoaded === undefined
      ? false
      : chat.allMessagesLoaded;
  },
  getUnreadCount(_state) {
    const [chat] = getSelectedChatConversation(_state);
    if (!chat) return [];
    return getUnreadIncomingMessages(chat.messages, chat.agent_last_seen_at)
      .length;
  },
  getChatStatusFilter: ({ chatStatusFilter }) => chatStatusFilter,
  getChatSortFilter: ({ chatSortFilter }) => chatSortFilter,
  getSelectedInbox: ({ currentInbox }) => currentInbox,
  getConversationById:
    _state =>
    (conversationId, selectedType = null) => {
      const matchingConversations = _state.allConversations.filter(
        conversation => String(conversation.id) === String(conversationId)
      );

      if (selectedType) {
        return matchingConversations.find(
          conversation => conversationStoreType(conversation) === selectedType
        );
      }

      const selectedChatType =
        String(_state.selectedChatId) === String(conversationId)
          ? _state.selectedChatType
          : null;

      if (selectedChatType) {
        return (
          matchingConversations.find(
            conversation =>
              conversationStoreType(conversation) === selectedChatType
          ) || matchingConversations[0]
        );
      }

      return (
        matchingConversations.find(
          conversation => conversationStoreType(conversation) === 'conversation'
        ) || matchingConversations[0]
      );
    },
  getConversationParticipants: _state => {
    return _state.conversationParticipants;
  },
  getConversationLastSeen: _state => {
    return _state.conversationLastSeen;
  },

  getContextMenuChatId: _state => {
    return _state.contextMenuChatId;
  },

  getContextMenuChatType: _state => {
    return _state.contextMenuChatType;
  },

  getCopilotAssistant: _state => {
    return _state.copilotAssistant;
  },
};

export default getters;

import {
  CONVERSATION_PRIORITY_ORDER,
  MESSAGE_STATUS,
  MESSAGE_TYPE,
} from 'shared/constants/messages';
import { isImportedHistoryMessage } from 'dashboard/helper/conversationHelper';
import { timestampInSeconds } from 'dashboard/helper/timestampHelper';
import {
  isCommunicationThread,
  isMessageInCommunicationThread,
} from 'dashboard/helper/communicationThreadHelper';

const PENDING_MESSAGE_MATCH_WINDOW_SECONDS = 5 * 60;
const ACCEPTED_OUTGOING_STATUSES = new Set([
  MESSAGE_STATUS.SENT,
  MESSAGE_STATUS.DELIVERED,
  MESSAGE_STATUS.READ,
]);

const hasAttachments = message =>
  Array.isArray(message?.attachments) && message.attachments.length > 0;

const timestampsAreClose = (leftMessage, rightMessage) => {
  const leftTimestamp = timestampInSeconds(leftMessage?.created_at);
  const rightTimestamp = timestampInSeconds(rightMessage?.created_at);
  if (leftTimestamp === null || rightTimestamp === null) return false;

  return (
    Math.abs(leftTimestamp - rightTimestamp) <=
    PENDING_MESSAGE_MATCH_WINDOW_SECONDS
  );
};

const sameConversation = (leftMessage, rightMessage) => {
  if (!leftMessage?.conversation_id || !rightMessage?.conversation_id) {
    return false;
  }

  return (
    String(leftMessage.conversation_id) === String(rightMessage.conversation_id)
  );
};

const normalizedContent = message => String(message?.content || '').trim();

const sameNonEmptyContent = (leftMessage, rightMessage) => {
  const leftContent = normalizedContent(leftMessage);
  if (!leftContent) return false;

  return leftContent === normalizedContent(rightMessage);
};

const isOutgoingTextMessage = message =>
  message?.message_type === MESSAGE_TYPE.OUTGOING && !hasAttachments(message);

const normalizeMessageIdentifier = value => {
  if (value === undefined || value === null) return null;
  const normalized = String(value).trim();
  return normalized || null;
};

const POSITIVE_INTEGER_ID_REGEX = /^[1-9]\d*$/;

export const getMessageEchoId = message =>
  normalizeMessageIdentifier(message?.echo_id) ||
  normalizeMessageIdentifier(message?.additional_attributes?.echo_id);

const hasValidServerNumericId = message => {
  const normalizedId = normalizeMessageIdentifier(message?.id);
  if (!normalizedId || !POSITIVE_INTEGER_ID_REGEX.test(normalizedId)) {
    return false;
  }
  const numericId = Number(normalizedId);
  return Number.isSafeInteger(numericId) && numericId > 0;
};

export const isTemporaryClientMessage = message => {
  if (!message) return false;
  const normalizedId = normalizeMessageIdentifier(message.id);
  const echoId = getMessageEchoId(message);
  if (normalizedId && echoId && normalizedId === echoId) {
    return true;
  }
  return !hasValidServerNumericId(message);
};

export const hasPersistedServerMessageId = message =>
  Boolean(message) && !isTemporaryClientMessage(message);

export const isSameMessageByIdOrEchoId = (left, right) => {
  if (!left || !right) return false;

  const leftId = normalizeMessageIdentifier(left.id);
  const rightId = normalizeMessageIdentifier(right.id);
  const leftEchoId = getMessageEchoId(left);
  const rightEchoId = getMessageEchoId(right);

  return Boolean(
    (leftId && rightId && leftId === rightId) ||
      (leftId && rightEchoId && leftId === rightEchoId) ||
      (leftEchoId && rightId && leftEchoId === rightId) ||
      (leftEchoId && rightEchoId && leftEchoId === rightEchoId)
  );
};

export const isStalePendingMessageMatch = (pendingMessage, serverMessage) => {
  if (!isTemporaryClientMessage(pendingMessage)) return false;
  if (!hasPersistedServerMessageId(serverMessage)) return false;
  if (pendingMessage?.status !== MESSAGE_STATUS.PROGRESS) return false;
  if (!ACCEPTED_OUTGOING_STATUSES.has(serverMessage?.status)) return false;
  if (!isOutgoingTextMessage(pendingMessage)) return false;
  if (!isOutgoingTextMessage(serverMessage)) return false;
  const pendingEchoId = getMessageEchoId(pendingMessage);
  const serverEchoId = getMessageEchoId(serverMessage);
  if (pendingEchoId && serverEchoId && pendingEchoId !== serverEchoId) {
    return false;
  }
  if (!sameConversation(pendingMessage, serverMessage)) return false;
  if (!sameNonEmptyContent(pendingMessage, serverMessage)) return false;

  return timestampsAreClose(pendingMessage, serverMessage);
};

export const findMatchingMessageIndices = (chat, message) => {
  const messages = Array.isArray(chat?.messages) ? chat.messages : [];
  const matchedIndexSet = new Set();
  const matchedEchoIds = new Set();

  messages.forEach((existingMessage, index) => {
    if (isSameMessageByIdOrEchoId(existingMessage, message)) {
      matchedIndexSet.add(index);
      const existingEchoId = getMessageEchoId(existingMessage);
      if (existingEchoId) matchedEchoIds.add(existingEchoId);
    }
  });

  if (matchedIndexSet.size && matchedEchoIds.size) {
    messages.forEach((existingMessage, index) => {
      if (matchedIndexSet.has(index)) return;
      const existingId = normalizeMessageIdentifier(existingMessage?.id);
      const existingEchoId = getMessageEchoId(existingMessage);
      if (
        (existingId && matchedEchoIds.has(existingId)) ||
        (existingEchoId && matchedEchoIds.has(existingEchoId))
      ) {
        matchedIndexSet.add(index);
      }
    });
  }

  if (matchedIndexSet.size) {
    return [...matchedIndexSet].sort((left, right) => left - right);
  }

  const stalePendingIndex = messages.findIndex(m =>
    isStalePendingMessageMatch(m, message)
  );
  return stalePendingIndex !== -1 ? [stalePendingIndex] : [];
};

export const findPendingMessageIndex = (chat, message) => {
  const matchingIndices = findMatchingMessageIndices(chat, message);
  return matchingIndices.length ? matchingIndices[0] : -1;
};

export const filterByStatus = (chatStatus, filterStatus) =>
  filterStatus === 'all' ? true : chatStatus === filterStatus;

const communicationThreadScopes = conversation => {
  const channels = Array.isArray(conversation.channels)
    ? conversation.channels
    : [];
  return [conversation, ...channels];
};

// One person, one status: a communication thread sits in the status tab of the thread itself (the most urgent status of its
// channels, set by the server), never in the tab of one of its channels, or a person who is open in WhatsApp and resolved in
// Telegram would be in "open" and "resolved" at once. Only the inbox is matched by any channel, like the server does.
const communicationThreadMatchesPageScope = (
  conversation,
  { status, inboxId }
) => {
  const statusMatches = status === 'all' || conversation.status === status;
  const inboxMatches = scope =>
    !inboxId || Number(scope.inbox_id) === Number(inboxId);

  return (
    statusMatches && communicationThreadScopes(conversation).some(inboxMatches)
  );
};

export const filterByInbox = (shouldFilter, inboxId, chatInboxId) => {
  const isOnInbox = Number(inboxId) === chatInboxId;
  return inboxId ? isOnInbox && shouldFilter : shouldFilter;
};

export const filterByTeam = (shouldFilter, teamId, chatTeamId) => {
  const isOnTeam = Number(teamId) === chatTeamId;
  return teamId ? isOnTeam && shouldFilter : shouldFilter;
};

export const filterByLabel = (shouldFilter, labels, chatLabels) => {
  const isOnLabel = labels.every(label => chatLabels.includes(label));
  return labels.length ? isOnLabel && shouldFilter : shouldFilter;
};

const truthyFilterValue = value =>
  value === true || value === 'true' || value === '1' || value === 1;

export const filterByUnread = (shouldFilter, unread, unreadCount = 0) => {
  return truthyFilterValue(unread)
    ? Number(unreadCount || 0) > 0 && shouldFilter
    : shouldFilter;
};

export const conversationHasCalls = conversation => {
  if (!conversation) return false;
  if (conversation.has_calls === true) return true;
  if (
    conversation.is_communication_thread &&
    typeof conversation.has_calls === 'boolean'
  ) {
    return conversation.has_calls;
  }

  const inboxChannel =
    conversation?.meta?.channel || conversation?.channel || '';
  if (inboxChannel === 'Channel::Voice') return true;

  const channels = Array.isArray(conversation.channels)
    ? conversation.channels
    : [];
  if (channels.some(channel => channel?.channel === 'Channel::Voice')) {
    return true;
  }

  const additional = conversation.additional_attributes || {};
  if (
    additional.call_status ||
    additional.call_provider ||
    additional.call_direction
  ) {
    return true;
  }

  const messages = [
    conversation.last_non_activity_message,
    ...(Array.isArray(conversation.messages) ? conversation.messages : []),
  ].filter(Boolean);
  return messages.some(message => message?.content_type === 'voice_call');
};

export const filterByCallsOnly = (shouldFilter, callsOnly, conversation) => {
  return truthyFilterValue(callsOnly)
    ? conversationHasCalls(conversation) && shouldFilter
    : shouldFilter;
};

export const filterByUnattended = (
  shouldFilter,
  conversationType,
  firstReplyOn,
  waitingSince
) => {
  return conversationType === 'unattended'
    ? (!firstReplyOn || !!waitingSince) && shouldFilter
    : shouldFilter;
};

/**
 * Filters conversations based on user role and permissions
 *
 * @param {Object} conversation - The conversation object to check permissions for
 * @param {string} role - The user's role (administrator, agent, etc.)
 * @param {Array<string>} permissions - List of permission strings the user has
 * @param {number|string} currentUserId - The ID of the current user
 * @returns {boolean} - Whether the user has permissions to access this conversation
 */
export const applyRoleFilter = (
  conversation,
  role,
  permissions,
  currentUserId
) => {
  // the role === "agent" check is typically not correct on it's own
  // the backend handles this by checking the custom_role_id at the user model
  // here however, the `getUserRole` returns "custom_role" if the id is present,
  // so we can check the role === "agent" directly
  if (['administrator', 'agent'].includes(role)) {
    return true;
  }

  // Check for full conversation management permission
  if (permissions.includes('conversation_manage')) {
    return true;
  }

  const conversationMeta = conversation.meta || {};
  const conversationAssignee = conversationMeta.assignee;
  const isUnassigned = !conversationAssignee;
  const isAssignedToUser = conversationAssignee?.id === currentUserId;
  const isCurrentUserParticipant = Boolean(
    conversationMeta.current_user_participant
  );

  // Check unassigned management permission
  if (permissions.includes('conversation_unassigned_manage')) {
    return isUnassigned || isAssignedToUser;
  }

  // Check participating conversation management permission
  if (permissions.includes('conversation_participating_manage')) {
    return isAssignedToUser || isCurrentUserParticipant;
  }

  return false;
};

const SORT_OPTIONS = {
  last_activity_at_asc: ['sortOnLastMessageAt', 'asc'],
  last_activity_at_desc: ['sortOnLastMessageAt', 'desc'],
  last_event_activity_at_asc: ['sortOnLastActivityAt', 'asc'],
  last_event_activity_at_desc: ['sortOnLastActivityAt', 'desc'],
  latest: ['sortOnLastMessageAt', 'desc'],
  created_at_asc: ['sortOnCreatedAt', 'asc'],
  created_at_desc: ['sortOnCreatedAt', 'desc'],
  priority_asc: ['sortOnPriority', 'asc'],
  priority_desc: ['sortOnPriority', 'desc'],
  waiting_since_asc: ['sortOnWaitingSince', 'asc'],
  waiting_since_desc: ['sortOnWaitingSince', 'desc'],
  priority_desc_created_at_asc: ['sortOnPriorityCreatedAt', 'desc'],
};
const sortAscending = (valueA, valueB) => valueA - valueB;
const sortDescending = (valueA, valueB) => valueB - valueA;

const isActivityMessage = message =>
  message?.message_type === MESSAGE_TYPE.ACTIVITY ||
  message?.message_type === 'activity' ||
  message?.messageType === MESSAGE_TYPE.ACTIVITY ||
  message?.messageType === 'activity';

const isSortEligibleMessage = message =>
  Boolean(message) &&
  !message.private &&
  !isActivityMessage(message) &&
  (timestampInSeconds(message.created_at ?? message.createdAt) ?? 0) > 0;

export const getLastNonActivityMessage = (
  conversation,
  messages = conversation?.messages
) => {
  if (!conversation) return undefined;

  const sessionStartedAt = timestampInSeconds(
    conversation.session_started_at ?? conversation.sessionStartedAt
  );
  const isThread = Boolean(
    conversation?.communication_thread_id ||
      Array.isArray(conversation?.channels)
  );
  const conversationIds = Array.isArray(conversation?.conversation_ids)
    ? conversation.conversation_ids
    : null;

  const messageList = Array.isArray(messages) ? messages : [];
  const candidates = [
    conversation.lastNonActivityMessage,
    conversation.last_non_activity_message,
    ...messageList,
  ].filter(candidate => {
    if (!isSortEligibleMessage(candidate)) return false;
    if (
      isThread &&
      conversationIds &&
      candidate?.conversation_id != null &&
      !conversationIds.some(
        id => String(id) === String(candidate.conversation_id)
      )
    ) {
      return false;
    }
    if (!sessionStartedAt) return true;
    const candidateTimestamp = timestampInSeconds(
      candidate.created_at ?? candidate.createdAt
    );
    return (
      candidateTimestamp !== null && candidateTimestamp >= sessionStartedAt
    );
  });

  let latestMessage;
  let latestTimestamp = -Infinity;

  candidates.forEach(candidate => {
    const candidateTimestamp = timestampInSeconds(
      candidate.created_at ?? candidate.createdAt
    );
    if (candidateTimestamp > latestTimestamp) {
      latestMessage = candidate;
      latestTimestamp = candidateTimestamp;
      return;
    }
    if (candidateTimestamp === latestTimestamp && latestMessage) {
      const candidateId = Number(candidate.id);
      const latestId = Number(latestMessage.id);
      const canCompareNumericIds =
        hasPersistedServerMessageId(candidate) &&
        hasPersistedServerMessageId(latestMessage) &&
        candidateId !== latestId;

      if (canCompareNumericIds ? candidateId > latestId : true) {
        latestMessage = candidate;
      }
    }
  });

  return latestMessage;
};

const lastMessageAt = conversation => {
  const lastMessage = getLastNonActivityMessage(conversation);
  return (
    timestampInSeconds(lastMessage?.created_at ?? lastMessage?.createdAt) ||
    timestampInSeconds(conversation?.created_at ?? conversation?.createdAt) ||
    0
  );
};

const getSortOrderFunction = sortOrder =>
  sortOrder === 'asc' ? sortAscending : sortDescending;

const sortConfig = {
  sortOnLastMessageAt: (a, b, sortDirection) =>
    getSortOrderFunction(sortDirection)(lastMessageAt(a), lastMessageAt(b)),

  sortOnLastActivityAt: (a, b, sortDirection) =>
    getSortOrderFunction(sortDirection)(
      timestampInSeconds(a?.last_activity_at ?? a?.lastActivityAt) ?? 0,
      timestampInSeconds(b?.last_activity_at ?? b?.lastActivityAt) ?? 0
    ),

  sortOnCreatedAt: (a, b, sortDirection) =>
    getSortOrderFunction(sortDirection)(a.created_at, b.created_at),

  sortOnPriority: (a, b, sortDirection) => {
    const DEFAULT_FOR_NULL = sortDirection === 'asc' ? 5 : 0;

    const p1 = CONVERSATION_PRIORITY_ORDER[a.priority] || DEFAULT_FOR_NULL;
    const p2 = CONVERSATION_PRIORITY_ORDER[b.priority] || DEFAULT_FOR_NULL;

    return getSortOrderFunction(sortDirection)(p1, p2);
  },

  sortOnPriorityCreatedAt: (a, b) => {
    const DEFAULT_FOR_NULL = 0;
    const p1 = CONVERSATION_PRIORITY_ORDER[a.priority] || DEFAULT_FOR_NULL;
    const p2 = CONVERSATION_PRIORITY_ORDER[b.priority] || DEFAULT_FOR_NULL;
    if (p1 !== p2) return p2 - p1;
    return a.created_at - b.created_at;
  },

  sortOnWaitingSince: (a, b, sortDirection) => {
    const sortFunc = getSortOrderFunction(sortDirection);
    if (!a.waiting_since || !b.waiting_since) {
      if (!a.waiting_since && !b.waiting_since) {
        return sortFunc(a.created_at, b.created_at);
      }
      return sortFunc(a.waiting_since ? 0 : 1, b.waiting_since ? 0 : 1);
    }

    return sortFunc(a.waiting_since, b.waiting_since);
  },
};

export const sortComparator = (a, b, sortKey) => {
  const [sortMethod, sortDirection] =
    SORT_OPTIONS[sortKey] || SORT_OPTIONS.last_activity_at_desc;
  return sortConfig[sortMethod](a, b, sortDirection);
};

const hasOwnKey = (object, key) =>
  Boolean(object) && Object.prototype.hasOwnProperty.call(object, key);

const isOptimisticPendingSnapshotMessage = message =>
  Boolean(
    message &&
      message.status === MESSAGE_STATUS.PROGRESS &&
      isTemporaryClientMessage(message)
  );

const isPublicPreviewMessage = message => {
  if (!message || message.private) return false;
  const type = message.message_type ?? message.messageType;
  return type !== MESSAGE_TYPE.ACTIVITY && type !== 'activity';
};

const samePreviewMessageIdentity = (left, right) =>
  isSameMessageByIdOrEchoId(left, right);

const isPreviewStrictlyNewer = (candidate, reference) => {
  const candidateTs = timestampInSeconds(
    candidate?.created_at ?? candidate?.createdAt
  );
  const referenceTs = timestampInSeconds(
    reference?.created_at ?? reference?.createdAt
  );
  if (candidateTs === null) return false;
  if (referenceTs === null) return true;
  if (candidateTs !== referenceTs) return candidateTs > referenceTs;
  if (
    hasPersistedServerMessageId(candidate) &&
    hasPersistedServerMessageId(reference)
  ) {
    return Number(candidate.id) > Number(reference.id);
  }
  return false;
};

const didChannelSetShrink = (existing, incoming) => {
  if (
    !existing?.is_communication_thread ||
    !Array.isArray(existing?.conversation_ids) ||
    !Array.isArray(incoming?.conversation_ids)
  ) {
    return false;
  }
  const nextIds = new Set(incoming.conversation_ids.map(id => String(id)));
  return existing.conversation_ids.some(id => !nextIds.has(String(id)));
};

export const isStaleConversationSnapshot = (
  existingConversation,
  incomingConversation,
  { touchedInFlight = false } = {}
) => {
  if (!existingConversation || !incomingConversation) return false;

  const existingUpdatedAt = timestampInSeconds(existingConversation.updated_at);
  const incomingUpdatedAt = timestampInSeconds(incomingConversation.updated_at);
  if (
    existingUpdatedAt !== null &&
    incomingUpdatedAt !== null &&
    incomingUpdatedAt < existingUpdatedAt
  ) {
    return true;
  }

  const prevSessionStartedAt = timestampInSeconds(
    existingConversation.session_started_at ??
      existingConversation.sessionStartedAt
  );
  const nextSessionStartedAt = timestampInSeconds(
    incomingConversation.session_started_at ??
      incomingConversation.sessionStartedAt
  );
  const sessionAdvanced =
    nextSessionStartedAt !== null &&
    (prevSessionStartedAt === null ||
      nextSessionStartedAt > prevSessionStartedAt);
  if (
    sessionAdvanced ||
    didChannelSetShrink(existingConversation, incomingConversation)
  ) {
    return false;
  }

  const existingActivityAt = timestampInSeconds(
    existingConversation.last_activity_at ?? existingConversation.lastActivityAt
  );
  const incomingActivityAt = timestampInSeconds(
    incomingConversation.last_activity_at ?? incomingConversation.lastActivityAt
  );
  if (
    existingActivityAt !== null &&
    incomingActivityAt !== null &&
    incomingActivityAt < existingActivityAt
  ) {
    return true;
  }

  const storedLast =
    existingConversation.last_non_activity_message ??
    existingConversation.lastNonActivityMessage ??
    null;
  const latestLoadedPublic = Array.isArray(existingConversation.messages)
    ? [...existingConversation.messages]
        .reverse()
        .find(
          msg =>
            isPublicPreviewMessage(msg) &&
            !isOptimisticPendingSnapshotMessage(msg) &&
            (nextSessionStartedAt === null ||
              (timestampInSeconds(msg.created_at ?? msg.createdAt) ?? 0) >=
                nextSessionStartedAt)
        )
    : null;
  const referenceLast =
    storedLast &&
    isPublicPreviewMessage(storedLast) &&
    !isOptimisticPendingSnapshotMessage(storedLast)
      ? storedLast
      : latestLoadedPublic;
  if (!referenceLast) return false;

  const hasSnakeLast = hasOwnKey(
    incomingConversation,
    'last_non_activity_message'
  );
  const hasCamelLast = hasOwnKey(
    incomingConversation,
    'lastNonActivityMessage'
  );
  if (!hasSnakeLast && !hasCamelLast) return false;

  const incomingLast = hasSnakeLast
    ? incomingConversation.last_non_activity_message
    : incomingConversation.lastNonActivityMessage;

  if (incomingLast && isPublicPreviewMessage(incomingLast)) {
    return (
      !samePreviewMessageIdentity(referenceLast, incomingLast) &&
      isPreviewStrictlyNewer(referenceLast, incomingLast)
    );
  }

  if (incomingLast === null) {
    if (touchedInFlight) return true;
    const referenceCreatedAt = timestampInSeconds(
      referenceLast.created_at ?? referenceLast.createdAt
    );
    if (
      incomingUpdatedAt !== null &&
      referenceCreatedAt !== null &&
      referenceCreatedAt >= incomingUpdatedAt
    ) {
      return true;
    }
    if (
      incomingActivityAt !== null &&
      referenceCreatedAt !== null &&
      referenceCreatedAt >= incomingActivityAt
    ) {
      return true;
    }
  }

  return false;
};

const reconcileListInFlightBuffers = new Set();

const isIncomingPublicPreviewMessage = message => {
  if (
    !isPublicPreviewMessage(message) ||
    isOptimisticPendingSnapshotMessage(message)
  ) {
    return false;
  }
  const type = message.message_type ?? message.messageType;
  return Number(type) === MESSAGE_TYPE.INCOMING || type === 'incoming';
};

export const captureUnreadBaseline = chat => {
  if (!chat) {
    return {
      hadChat: false,
      explicitNullLast: false,
      lastIncomingAt: null,
      referenceMessage: null,
      ceilingAt: 0,
    };
  }
  const explicitNullLast = hasOwnKey(chat, 'last_non_activity_message')
    ? chat.last_non_activity_message === null
    : hasOwnKey(chat, 'lastNonActivityMessage') &&
      chat.lastNonActivityMessage === null;
  const storedLast =
    chat.last_non_activity_message ?? chat.lastNonActivityMessage ?? null;
  const latestLoadedPublic = Array.isArray(chat.messages)
    ? [...chat.messages]
        .reverse()
        .find(
          msg =>
            isPublicPreviewMessage(msg) &&
            !isOptimisticPendingSnapshotMessage(msg)
        )
    : null;
  const referenceMessage =
    storedLast &&
    isPublicPreviewMessage(storedLast) &&
    !isOptimisticPendingSnapshotMessage(storedLast)
      ? storedLast
      : latestLoadedPublic;
  const lastIncomingAt = timestampInSeconds(
    chat.last_incoming_message_at ?? chat.lastIncomingMessageAt
  );
  const ceilingAt = Math.max(
    lastIncomingAt ?? 0,
    timestampInSeconds(chat.last_activity_at ?? chat.lastActivityAt) ?? 0,
    timestampInSeconds(chat.updated_at) ?? 0,
    timestampInSeconds(
      referenceMessage?.created_at ?? referenceMessage?.createdAt
    ) ?? 0
  );
  return {
    hadChat: true,
    explicitNullLast,
    lastIncomingAt,
    referenceMessage,
    ceilingAt,
  };
};

export const hasNewerIncomingMessageSinceBaseline = (
  chat,
  baseline,
  unreadPayload = null
) => {
  if (!chat) return false;

  const readWatermarkAt =
    unreadPayload && Number(unreadPayload.unreadCount ?? 0) === 0
      ? timestampInSeconds(unreadPayload.lastSeen)
      : null;

  const currentLast =
    chat.last_non_activity_message ?? chat.lastNonActivityMessage ?? null;
  const latestLoadedIncoming = Array.isArray(chat.messages)
    ? [...chat.messages].reverse().find(isIncomingPublicPreviewMessage)
    : null;
  const currentIncomingAt = timestampInSeconds(
    chat.last_incoming_message_at ?? chat.lastIncomingMessageAt
  );

  if (readWatermarkAt !== null && readWatermarkAt > 0) {
    const isAfterReadWatermark = candidate =>
      Boolean(candidate) &&
      (timestampInSeconds(candidate.created_at ?? candidate.createdAt) ?? 0) >
        readWatermarkAt;
    if (
      (isIncomingPublicPreviewMessage(currentLast) &&
        isAfterReadWatermark(currentLast)) ||
      (latestLoadedIncoming && isAfterReadWatermark(latestLoadedIncoming)) ||
      (currentIncomingAt !== null && currentIncomingAt > readWatermarkAt)
    ) {
      return true;
    }
  }

  if (!baseline?.hadChat) return false;

  const isNewerThanBaseline = candidate => {
    if (!candidate) return false;
    if (baseline.referenceMessage) {
      return (
        !samePreviewMessageIdentity(candidate, baseline.referenceMessage) &&
        isPreviewStrictlyNewer(candidate, baseline.referenceMessage)
      );
    }
    if (baseline.explicitNullLast) return true;
    return (
      baseline.ceilingAt > 0 &&
      (timestampInSeconds(candidate.created_at ?? candidate.createdAt) ?? 0) >
        baseline.ceilingAt
    );
  };

  if (
    isIncomingPublicPreviewMessage(currentLast) &&
    isNewerThanBaseline(currentLast)
  ) {
    return true;
  }

  if (latestLoadedIncoming && isNewerThanBaseline(latestLoadedIncoming)) {
    return true;
  }

  if (
    baseline.lastIncomingAt !== null &&
    currentIncomingAt !== null &&
    currentIncomingAt > baseline.lastIncomingAt
  ) {
    return true;
  }

  return false;
};

export const resolveInFlightMessageReplay = (chat, message) => {
  if (!chat || !message) return { apply: false, preserveUnread: false };
  const matchingIndices = findMatchingMessageIndices(chat, message);
  if (matchingIndices.length) {
    const hasPersistedMatch = matchingIndices.some(index =>
      hasPersistedServerMessageId(chat.messages?.[index])
    );
    if (hasPersistedMatch && isTemporaryClientMessage(message)) {
      return { apply: false, preserveUnread: false };
    }
    return { apply: true, preserveUnread: false };
  }

  const currentLast =
    chat.last_non_activity_message ?? chat.lastNonActivityMessage ?? null;
  if (currentLast) {
    if (samePreviewMessageIdentity(currentLast, message)) {
      if (
        hasPersistedServerMessageId(currentLast) &&
        isTemporaryClientMessage(message)
      ) {
        return { apply: false, preserveUnread: false };
      }
      return { apply: true, preserveUnread: true };
    }
    if (isPreviewStrictlyNewer(currentLast, message)) {
      return { apply: false, preserveUnread: false };
    }
    return { apply: true, preserveUnread: false };
  }

  const chatUpdatedAt = timestampInSeconds(chat.updated_at);
  const messageEventAt = Math.max(
    timestampInSeconds(message.updated_at ?? message.updatedAt) ?? 0,
    timestampInSeconds(message.created_at ?? message.createdAt) ?? 0
  );
  if (
    chatUpdatedAt !== null &&
    messageEventAt > 0 &&
    messageEventAt < chatUpdatedAt
  ) {
    return { apply: false, preserveUnread: false };
  }

  return { apply: true, preserveUnread: false };
};

export const applyUnreadSnapshotPatch = (conversation, unreadPayload) => {
  if (!conversation || !unreadPayload) return conversation;

  const { lastSeen, unreadCount = 0, channels = [] } = unreadPayload;
  const patchedChannels =
    Array.isArray(conversation.channels) && channels.length
      ? conversation.channels.map(channel => {
          const updatedChannel = channels.find(
            item =>
              String(item.conversation_id) === String(channel.conversation_id)
          );
          return updatedChannel ? { ...channel, ...updatedChannel } : channel;
        })
      : null;

  return {
    ...conversation,
    ...(lastSeen !== undefined ? { agent_last_seen_at: lastSeen } : {}),
    unread_count: unreadCount,
    ...(patchedChannels ? { channels: patchedChannels } : {}),
  };
};

export const createReconcileInFlightBuffer = () => {
  const buffer = { events: [], touchedKeys: new Set() };
  reconcileListInFlightBuffers.add(buffer);
  return buffer;
};

export const releaseReconcileInFlightBuffer = buffer => {
  reconcileListInFlightBuffers.delete(buffer);
};

export const recordInFlightReconcileEvent = (event, state = null) => {
  if (!reconcileListInFlightBuffers.size || !event) return;

  let enrichedEvent = event;
  if (event.type === 'unread_update' && event.payload?.id !== undefined) {
    const conversationType = event.payload.conversationType || 'conversation';
    const isThread = conversationType === 'communication_thread';
    const targetChat = (state?.allConversations || []).find(
      chat =>
        String(chat.id) === String(event.payload.id) &&
        Boolean(isCommunicationThread(chat)) === isThread
    );
    enrichedEvent = {
      ...event,
      baseline: event.baseline || captureUnreadBaseline(targetChat),
    };
  }

  reconcileListInFlightBuffers.forEach(buffer => {
    if (enrichedEvent.type === 'unread_update') {
      const lastEvent = buffer.events[buffer.events.length - 1];
      if (
        lastEvent?.type === 'unread_update' &&
        lastEvent.payload === enrichedEvent.payload
      ) {
        return;
      }
      const prefix =
        (enrichedEvent.payload?.conversationType || 'conversation') ===
        'communication_thread'
          ? 'communication_thread'
          : 'conversation';
      buffer.touchedKeys.add(`${prefix}:${enrichedEvent.payload.id}`);
      buffer.events.push(enrichedEvent);
      return;
    }

    if (enrichedEvent.type === 'message') {
      const lastEvent = buffer.events[buffer.events.length - 1];
      if (
        lastEvent?.type === 'message' &&
        lastEvent.payload === enrichedEvent.payload
      ) {
        return;
      }
    }
    buffer.events.push(enrichedEvent);
    if (enrichedEvent.type === 'message' && enrichedEvent.payload) {
      const msg = enrichedEvent.payload;
      if (msg.conversation_id !== undefined && msg.conversation_id !== null) {
        buffer.touchedKeys.add(`conversation:${msg.conversation_id}`);
      }
      const explicitThreadId =
        msg.communication_thread_id ?? msg.communicationThreadId;
      if (explicitThreadId !== undefined && explicitThreadId !== null) {
        buffer.touchedKeys.add(`communication_thread:${explicitThreadId}`);
      }
      (state?.allConversations || []).forEach(chat => {
        if (isMessageInCommunicationThread(chat, msg)) {
          buffer.touchedKeys.add(`communication_thread:${chat.id}`);
        }
      });
    } else if (
      enrichedEvent.type === 'thread_realtime' &&
      enrichedEvent.payload
    ) {
      const threadId =
        enrichedEvent.payload.communication_thread_id ||
        enrichedEvent.payload.id;
      if (threadId !== undefined && threadId !== null) {
        buffer.touchedKeys.add(`communication_thread:${threadId}`);
      }
    } else if (
      (enrichedEvent.type === 'conversation_update' ||
        enrichedEvent.type === 'conversation_add') &&
      enrichedEvent.payload?.id !== undefined
    ) {
      const prefix = isCommunicationThread(enrichedEvent.payload)
        ? 'communication_thread'
        : 'conversation';
      buffer.touchedKeys.add(`${prefix}:${enrichedEvent.payload.id}`);
    }
  });
};

export const normalizeAttachmentConversationType = (
  conversationType = null,
  isThread = false
) => {
  if (conversationType === 'communication_thread' || isThread) {
    return 'communication_thread';
  }
  return conversationType || 'conversation';
};

export const attachmentStoreKey = (id, conversationType = 'conversation') => {
  if (id === undefined || id === null || id === '') return null;
  const scope = normalizeAttachmentConversationType(conversationType);
  return `${scope}:${String(id)}`;
};

export const readScopedAttachmentEntry = (map, id, conversationType = null) => {
  if (!map || id === undefined || id === null || id === '') return undefined;
  const scopedKey = attachmentStoreKey(id, conversationType || 'conversation');
  if (Object.prototype.hasOwnProperty.call(map, scopedKey)) {
    return map[scopedKey];
  }
  if (!conversationType && Object.prototype.hasOwnProperty.call(map, id)) {
    return map[id];
  }
  return undefined;
};

const isIncomingMessage = message =>
  message?.message_type === MESSAGE_TYPE.INCOMING ||
  message?.message_type === 'incoming' ||
  message?.messageType === MESSAGE_TYPE.INCOMING ||
  message?.messageType === 'incoming';

const isOutgoingHumanMessage = message => {
  if (!message || message.private) return false;
  const isOutgoing =
    message?.message_type === MESSAGE_TYPE.OUTGOING ||
    message?.message_type === 'outgoing' ||
    message?.messageType === MESSAGE_TYPE.OUTGOING ||
    message?.messageType === 'outgoing';
  if (!isOutgoing) return false;
  const senderType = message?.sender_type ?? message?.sender?.type ?? '';
  return String(senderType).toLowerCase() === 'user';
};

const isConversationReplyTurnMessage = message =>
  Boolean(
    message &&
      !message.private &&
      !isImportedHistoryMessage(message) &&
      (isIncomingMessage(message) ||
        message.message_type === MESSAGE_TYPE.OUTGOING ||
        message.message_type === 'outgoing')
  );

export const isConversationAwaitingReply = conversation => {
  if (!conversation) return false;
  if (conversation.status && conversation.status !== 'open') return false;

  const hasServerAwaitingReply =
    typeof conversation.awaiting_reply === 'boolean';
  const handoffAt = timestampInSeconds(
    conversation.captain_handoff_applied_at ??
      conversation.captainHandoffAppliedAt
  );

  const replyTurnMessages = [
    conversation.lastNonActivityMessage,
    conversation.last_non_activity_message,
    ...(Array.isArray(conversation.messages) ? conversation.messages : []),
  ].filter(isConversationReplyTurnMessage);

  const lastMessage = getLastNonActivityMessage(
    {
      ...conversation,
      lastNonActivityMessage: undefined,
      last_non_activity_message: undefined,
    },
    replyTurnMessages
  );

  if (lastMessage) {
    if (isIncomingMessage(lastMessage)) {
      return true;
    }

    if (handoffAt) {
      const hasHumanReplySinceHandoff = replyTurnMessages.some(message => {
        if (!isOutgoingHumanMessage(message)) return false;
        const msgTs = timestampInSeconds(
          message.created_at ?? message.createdAt
        );
        return msgTs !== null && msgTs >= handoffAt;
      });
      if (hasHumanReplySinceHandoff) {
        return false;
      }
      if (hasServerAwaitingReply && conversation.awaiting_reply === false) {
        return false;
      }
      return true;
    }

    return false;
  }

  if (hasServerAwaitingReply) {
    return conversation.awaiting_reply;
  }

  const sessionStartedAt = timestampInSeconds(
    conversation.session_started_at ?? conversation.sessionStartedAt
  );
  const lastIncomingAt = timestampInSeconds(
    conversation.last_incoming_message_at ?? conversation.lastIncomingMessageAt
  );
  const lastOutgoingAt = timestampInSeconds(
    conversation.last_outgoing_message_at ?? conversation.lastOutgoingMessageAt
  );
  const incomingInSession =
    lastIncomingAt !== null &&
    (!sessionStartedAt || lastIncomingAt >= sessionStartedAt);
  if (
    incomingInSession &&
    (lastOutgoingAt === null || lastIncomingAt > lastOutgoingAt)
  ) {
    return true;
  }

  return Boolean(handoffAt);
};

export const filterByAwaitingReply = (
  shouldFilter,
  awaitingReply,
  conversation
) => {
  return truthyFilterValue(awaitingReply)
    ? isConversationAwaitingReply(conversation) && shouldFilter
    : shouldFilter;
};

export const applyPageFilters = (conversation, filters) => {
  const {
    inboxId,
    status,
    labels = [],
    teamId,
    conversationType,
    unread,
    callsOnly,
    calls_only: snakeCallsOnly,
    awaitingReply,
    awaiting_reply: snakeAwaitingReply,
  } = filters;
  const {
    status: chatStatus,
    inbox_id: chatInboxId,
    unread_count: unreadCount,
    labels: chatLabels = [],
    meta = {},
    first_reply_created_at: firstReplyOn,
    waiting_since: waitingSince,
  } = conversation;
  const team = meta.team || {};
  const { id: chatTeamId } = team;

  const isThread = Boolean(conversation?.is_communication_thread);
  let shouldFilter = isThread
    ? communicationThreadMatchesPageScope(conversation, { status, inboxId })
    : filterByStatus(chatStatus, status);
  shouldFilter = isThread
    ? shouldFilter
    : filterByInbox(shouldFilter, inboxId, chatInboxId);
  shouldFilter = filterByTeam(shouldFilter, teamId, chatTeamId);
  shouldFilter = filterByLabel(shouldFilter, labels, chatLabels);
  shouldFilter = filterByUnread(shouldFilter, unread, unreadCount);
  shouldFilter = filterByCallsOnly(
    shouldFilter,
    callsOnly ?? snakeCallsOnly,
    conversation
  );
  shouldFilter = filterByAwaitingReply(
    shouldFilter,
    awaitingReply ?? snakeAwaitingReply,
    conversation
  );
  shouldFilter = filterByUnattended(
    shouldFilter,
    conversationType,
    firstReplyOn,
    waitingSince
  );

  return shouldFilter;
};

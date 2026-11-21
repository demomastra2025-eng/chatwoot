import { timestampInSeconds } from 'dashboard/helper/timestampHelper';

/**
 * Determines the last non-activity message between store and API messages.
 * @param {Object} messageInStore - The last non-activity message from the store.
 * @param {Object} messageFromAPI - The last non-activity message from the API.
 * @returns {Object} The latest non-activity message.
 */
const getLastNonActivityMessage = (messageInStore, messageFromAPI) => {
  // If both API value and store value for last non activity message
  // are available, then return the latest one.
  if (messageInStore && messageFromAPI) {
    const storeTimestamp =
      timestampInSeconds(
        messageInStore.created_at ?? messageInStore.createdAt
      ) ?? 0;
    const apiTimestamp =
      timestampInSeconds(
        messageFromAPI.created_at ?? messageFromAPI.createdAt
      ) ?? 0;
    if (storeTimestamp !== apiTimestamp) {
      return storeTimestamp > apiTimestamp ? messageInStore : messageFromAPI;
    }
    const storeId = Number(messageInStore.id);
    const apiId = Number(messageFromAPI.id);
    if (
      messageInStore.id !== undefined &&
      messageInStore.id !== null &&
      messageFromAPI.id !== undefined &&
      messageFromAPI.id !== null &&
      Number.isFinite(storeId) &&
      Number.isFinite(apiId) &&
      storeId !== apiId
    ) {
      return storeId > apiId ? messageInStore : messageFromAPI;
    }
    return messageInStore;
  }
  // Otherwise, return whichever is available
  return messageInStore || messageFromAPI;
};

/**
 * Filters out duplicate source messages from an array of messages.
 * @param {Array} messages - The array of messages to filter.
 * @returns {Array} An array of messages without duplicates.
 */
export const filterDuplicateSourceMessages = (messages = []) => {
  const messagesWithoutDuplicates = [];
  // We cannot use Map or any short hand method as it returns the last message with the duplicate ID
  // We should return the message with smaller id when there is a duplicate
  messages.forEach(m1 => {
    if (m1.source_id) {
      const index = messagesWithoutDuplicates.findIndex(
        m2 => m1.source_id === m2.source_id
      );

      if (index < 0) {
        messagesWithoutDuplicates.push(m1);
      }
    } else {
      messagesWithoutDuplicates.push(m1);
    }
  });
  return messagesWithoutDuplicates;
};

const isActivityMessage = message =>
  Number(message?.message_type ?? message?.messageType) === 2;

/**
 * Retrieves the latest non-system message for conversation-list previews.
 * Activity messages are timeline events: they must not replace the actual
 * message preview, its delivery status or its timestamp in conversation lists.
 * @param {Object} m - The conversation object containing messages.
 * @returns {Object} The last message of the conversation.
 */
export const getLastMessage = m => {
  const messages = Array.isArray(m?.messages) ? m.messages : [];
  const sessionStartedAt = timestampInSeconds(
    m?.session_started_at ?? m?.sessionStartedAt
  );
  const isThread = Boolean(
    m?.communication_thread_id || Array.isArray(m?.channels)
  );
  const conversationIds = Array.isArray(m?.conversation_ids)
    ? m.conversation_ids
    : null;

  const isPermittedInThread = message => {
    if (!isThread || !conversationIds || message?.conversation_id == null) {
      return true;
    }
    return conversationIds.some(
      id => String(id) === String(message.conversation_id)
    );
  };

  const isWithinCurrentSession = message => {
    if (!sessionStartedAt) return true;
    const createdAt = timestampInSeconds(
      message?.created_at ?? message?.createdAt
    );
    return createdAt !== null && createdAt >= sessionStartedAt;
  };
  const nonActivityMessages = messages.filter(
    message =>
      !isActivityMessage(message) &&
      isWithinCurrentSession(message) &&
      isPermittedInThread(message)
  );
  const lastNonActivityMessageInStore =
    nonActivityMessages[nonActivityMessages.length - 1];

  const apiMessage = m?.last_non_activity_message;
  const lastNonActivityMessageFromAPI =
    isActivityMessage(apiMessage) ||
    (apiMessage && !isWithinCurrentSession(apiMessage)) ||
    (apiMessage && !isPermittedInThread(apiMessage))
      ? undefined
      : apiMessage;

  return getLastNonActivityMessage(
    lastNonActivityMessageInStore,
    lastNonActivityMessageFromAPI
  );
};

/**
 * Filters messages that have been read by the agent.
 * @param {Array} messages - The array of messages to filter.
 * @param {number} agentLastSeenAt - The timestamp of when the agent last saw the messages.
 * @returns {Array} An array of read messages.
 */
export const getReadMessages = (messages, agentLastSeenAt) => {
  return messages.filter(
    message => message.created_at * 1000 <= agentLastSeenAt * 1000
  );
};

/**
 * Filters messages that have not been read by the agent.
 * @param {Array} messages - The array of messages to filter.
 * @param {number} agentLastSeenAt - The timestamp of when the agent last saw the messages.
 * @returns {Array} An array of unread messages.
 */
export const getUnreadMessages = (messages, agentLastSeenAt) => {
  return messages.filter(
    message => message.created_at * 1000 > agentLastSeenAt * 1000
  );
};

export const isPublicIncomingMessage = message =>
  message?.message_type === 0 && message?.private !== true;

export const isImportedHistoryMessage = message => {
  let contentAttributes = message?.content_attributes;
  if (typeof contentAttributes === 'string') {
    try {
      contentAttributes = JSON.parse(contentAttributes);
    } catch {
      return false;
    }
  }

  const importedHistory = contentAttributes?.imported_history;
  return (
    importedHistory === true ||
    (typeof importedHistory === 'string' &&
      importedHistory.toLowerCase() === 'true')
  );
};

export const getUnreadIncomingMessages = (messages, agentLastSeenAt) => {
  return messages.filter(
    message =>
      isPublicIncomingMessage(message) &&
      !isImportedHistoryMessage(message) &&
      message.created_at * 1000 > Number(agentLastSeenAt || 0) * 1000
  );
};

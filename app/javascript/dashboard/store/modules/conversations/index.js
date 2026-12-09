import types from '../../mutation-types';
import getters, { getSelectedChatConversation } from './getters';
import actions from './actions';
import {
  attachmentStoreKey,
  findMatchingMessageIndices,
  getMessageEchoId,
  hasPersistedServerMessageId,
  isStaleConversationSnapshot,
  isStalePendingMessageMatch,
  isTemporaryClientMessage,
  normalizeAttachmentConversationType,
  recordInFlightReconcileEvent,
} from './helpers';
import { MESSAGE_STATUS, MESSAGE_TYPE } from 'shared/constants/messages';
import wootConstants from 'dashboard/constants/globals';
import { BUS_EVENTS } from '../../../../shared/constants/busEvents';
import { emitter } from 'shared/helpers/mitt';
import { CONTENT_TYPES } from 'dashboard/components-next/message/constants.js';
import {
  PERSON_DIALOG_CHAT_TYPE,
  personDialogChatId,
  buildCommunicationChannelFromRealtimePayload,
  buildCommunicationChannelFromMessage,
  getCommunicationThreadDisplayInboxId,
  getDefaultReplyChannel,
  getPrimaryCommunicationChannel,
  getUniqueCommunicationChannels,
  isCommunicationChannelReplyable,
  isCommunicationThread,
  isMessageInCommunicationThread,
} from 'dashboard/helper/communicationThreadHelper';
import { timestampInSeconds } from 'dashboard/helper/timestampHelper';
import {
  blockedDeletionIds,
  projectDeletedConversation,
  retainDeletionOperations,
  requiresDeletionAuthority,
} from './helpers/deletionState';

const state = {
  deletionScope: null,
  deletionOperations: [],
  deletionObservedIds: [],
  deletionRevision: 0,
  allConversations: [],
  attachments: {},
  // Chats whose full attachment load attempt settled; failed refreshes retain
  // any attachment data already in the store.
  fullyLoadedAttachments: {},
  // Real number of attachments of a chat (meta.total_count of the attachments endpoint). The list can hold fewer
  // while later pages are loading or when loading them failed.
  attachmentTotals: {},
  listLoadingStatus: true,
  listLoadingError: false,
  chatStatusFilter: wootConstants.STATUS_TYPE.OPEN,
  chatSortFilter: wootConstants.SORT_BY_TYPE.LATEST,
  currentInbox: null,
  selectedChatId: null,
  selectedChatType: null,
  // The dialog of a person who has none yet: { contactId, contact, channels, messages, sharedPhoneHolder, blocked }. It is never
  // a row of allConversations, so it is in no list, count or unread total, and nothing of it is stored on the server.
  personDialog: null,
  appliedFilters: [],
  contextMenuChatId: null,
  contextMenuChatType: null,
  conversationParticipants: [],
  conversationLastSeen: null,
  syncConversationsMessages: {},
  conversationFilters: {},
  copilotAssistant: {},
  sidebarUnreadCounts: {
    all: 0,
    statuses: {},
    inboxes: {},
    teams: {},
    labels: {},
    pipelines: {},
    stages: {},
    appointment_statuses: {},
  },
};

const conversationIdMatches = (conversation, conversationId) =>
  String(conversation?.id) === String(conversationId);

const conversationStoreType = conversation =>
  isCommunicationThread(conversation) ? 'communication_thread' : 'conversation';

const findConversationByIdAndType = (
  _state,
  conversationId,
  conversationType
) =>
  _state.allConversations.find(
    conversation =>
      conversationIdMatches(conversation, conversationId) &&
      conversationStoreType(conversation) === conversationType
  );

const findConversationById = (
  _state,
  conversationId,
  conversationType = null
) => {
  if (conversationType) {
    return findConversationByIdAndType(
      _state,
      conversationId,
      conversationType
    );
  }

  const selectedType = conversationIdMatches(
    { id: _state.selectedChatId },
    conversationId
  )
    ? _state.selectedChatType
    : null;

  if (selectedType) {
    return (
      findConversationByIdAndType(_state, conversationId, selectedType) ||
      _state.allConversations.find(conversation =>
        conversationIdMatches(conversation, conversationId)
      )
    );
  }

  return (
    findConversationByIdAndType(_state, conversationId, 'conversation') ||
    _state.allConversations.find(conversation =>
      conversationIdMatches(conversation, conversationId)
    )
  );
};

const getConversationById =
  _state =>
  (conversationId, conversationType = null) =>
    findConversationById(_state, conversationId, conversationType);

const conversationTargetFromPayload = payload => {
  if (payload && typeof payload === 'object') {
    return {
      id: payload.id ?? payload.conversationId,
      conversationType: payload.conversationType || null,
    };
  }

  return { id: payload, conversationType: null };
};

const conversationSyncKey = (conversationId, conversationType = null) =>
  conversationType ? `${conversationType}:${conversationId}` : conversationId;

const normalizedTimelineTimestamp = value => timestampInSeconds(value) ?? 0;

const sortMessagesByTimeline = (leftMessage, rightMessage) => {
  const createdAtDifference =
    normalizedTimelineTimestamp(leftMessage.created_at) -
    normalizedTimelineTimestamp(rightMessage.created_at);
  if (createdAtDifference !== 0) return createdAtDifference;

  return String(leftMessage.id || '').localeCompare(
    String(rightMessage.id || '')
  );
};

const mergeUniqueIds = (...idLists) => {
  const ids = idLists.flat().filter(id => id !== undefined && id !== null);
  return [...new Set(ids.map(id => String(id)))].map(id => {
    const numberId = Number(id);
    return Number.isNaN(numberId) ? id : numberId;
  });
};

const messageTimestamp = message => {
  return normalizedTimelineTimestamp(message?.created_at);
};

const PROVIDER_CONFIRMED_STATUSES = [
  MESSAGE_STATUS.SENT,
  MESSAGE_STATUS.DELIVERED,
  MESSAGE_STATUS.READ,
];

const MESSAGE_STATUS_RANK = {
  [MESSAGE_STATUS.PROGRESS]: 0,
  [MESSAGE_STATUS.SENT]: 1,
  [MESSAGE_STATUS.DELIVERED]: 2,
  [MESSAGE_STATUS.READ]: 3,
};

const messageSourceId = message =>
  message?.source_id ?? message?.sourceId ?? null;

const shouldPreserveConfirmedStatus = (currentMessage, incomingMessage) => {
  const currentStatus = currentMessage?.status;
  const incomingStatus = incomingMessage?.status;
  if (!currentStatus || !incomingStatus || currentStatus === incomingStatus) {
    return false;
  }
  if (currentStatus === MESSAGE_STATUS.FAILED) return false;
  if (incomingStatus === MESSAGE_STATUS.FAILED) {
    return currentStatus === MESSAGE_STATUS.READ;
  }

  const currentRank = MESSAGE_STATUS_RANK[currentStatus];
  const incomingRank = MESSAGE_STATUS_RANK[incomingStatus];
  if (currentRank === undefined || incomingRank === undefined) return false;

  return currentRank > incomingRank;
};

const isDeletedMessage = message =>
  Boolean(message?.content_attributes?.deleted || message?.deleted);

const messageContentVersion = message => {
  const rawVersion = message?.content_attributes?.content_version;
  if (rawVersion === undefined || rawVersion === null || rawVersion === '') {
    return null;
  }
  const parsed = Number(rawVersion);
  return Number.isFinite(parsed) && parsed > 0 ? parsed : null;
};

const isEditedMessage = message => {
  const attrs = message?.content_attributes;
  if (!attrs) return false;
  return Boolean(
    attrs.edited ||
      attrs.is_edited ||
      attrs.edited_at ||
      attrs.whatsapp_edited_at ||
      messageContentVersion(message) !== null
  );
};

const messageEditedTimestamp = message => {
  const attrs = message?.content_attributes;
  if (!attrs) return null;
  return timestampInSeconds(attrs.edited_at ?? attrs.whatsapp_edited_at);
};

const CONTENT_EDIT_META = Symbol('contentEditMeta');

const withContentEditMeta = (message, meta) => {
  if (!message || !meta) return message;
  Object.defineProperty(message, CONTENT_EDIT_META, {
    value: meta,
    enumerable: false,
    configurable: true,
    writable: true,
  });
  return message;
};

const copyContentEditMeta = (source, target) => {
  if (!source || !target || source === target) return target;
  const meta = source[CONTENT_EDIT_META];
  return meta ? withContentEditMeta(target, meta) : target;
};

const hasPreviousChanges = message =>
  Boolean(
    message?.previous_changes &&
      typeof message.previous_changes === 'object' &&
      Object.keys(message.previous_changes).length > 0
  );

const isContentEditEvent = message => {
  if (!hasPreviousChanges(message)) return false;
  const changes = message.previous_changes;
  if (Object.prototype.hasOwnProperty.call(changes, 'content')) return true;
  if (Object.prototype.hasOwnProperty.call(changes, 'content_attributes')) {
    const pair = changes.content_attributes;
    const oldAttrs = Array.isArray(pair) ? pair[0] || {} : {};
    const newAttrs = Array.isArray(pair) ? pair[1] || {} : {};
    if (
      Boolean(oldAttrs.edited || oldAttrs.is_edited) !==
        Boolean(newAttrs.edited || newAttrs.is_edited) ||
      (oldAttrs.edited_at ?? null) !== (newAttrs.edited_at ?? null) ||
      (oldAttrs.whatsapp_edited_at ?? null) !==
        (newAttrs.whatsapp_edited_at ?? null) ||
      (oldAttrs.content_version ?? null) !== (newAttrs.content_version ?? null)
    ) {
      return true;
    }
  }
  return false;
};

const isStatusOnlyEvent = message => {
  if (!hasPreviousChanges(message)) return false;
  if (isContentEditEvent(message)) return false;
  const changes = message.previous_changes;
  if (Object.prototype.hasOwnProperty.call(changes, 'content_attributes')) {
    const pair = changes.content_attributes;
    const newAttrs = Array.isArray(pair) ? pair[1] || {} : {};
    if (newAttrs.deleted) return false;
  }
  return (
    Object.prototype.hasOwnProperty.call(changes, 'status') ||
    Object.prototype.hasOwnProperty.call(changes, 'source_id') ||
    Object.prototype.hasOwnProperty.call(changes, 'external_source_ids')
  );
};

const previousContentFromChanges = message => {
  if (!isContentEditEvent(message)) return undefined;
  const pair = message?.previous_changes?.content;
  return Array.isArray(pair) && pair.length >= 2 ? pair[0] : undefined;
};

const mergeSupersededContents = (...lists) => {
  const merged = [];
  lists.forEach(list => {
    (list || []).forEach(value => {
      if (value !== undefined && !merged.includes(value)) {
        merged.push(value);
      }
    });
  });
  return merged;
};

const getContentEditMeta = message => {
  if (!message) {
    return {
      edited: false,
      contentVersion: null,
      editedAt: null,
      explicitEditedAt: null,
      fromStatusOnly: false,
      fromContentEditEvent: false,
      previousContent: undefined,
      supersededContents: [],
    };
  }
  const stored = message[CONTENT_EDIT_META];
  if (stored) return stored;

  const edited = isEditedMessage(message);
  const contentVersion = messageContentVersion(message);
  const explicitEditedAt = messageEditedTimestamp(message);
  const statusOnly = isStatusOnlyEvent(message);
  const contentEditEvent = isContentEditEvent(message);
  const previousContent = previousContentFromChanges(message);
  const updatedAt = timestampInSeconds(
    message?.updated_at ?? message?.updatedAt
  );
  let editedAt = null;
  if (explicitEditedAt !== null) {
    editedAt = explicitEditedAt;
  } else if (edited && !statusOnly) {
    editedAt = updatedAt;
  }

  return {
    edited,
    contentVersion,
    editedAt,
    explicitEditedAt,
    fromStatusOnly:
      edited &&
      statusOnly &&
      contentVersion === null &&
      explicitEditedAt === null,
    fromContentEditEvent: edited && contentEditEvent,
    previousContent,
    supersededContents: previousContent !== undefined ? [previousContent] : [],
  };
};

// Prevent stale HTTP pages or out-of-order broadcasts from resurrecting deleted
// messages, reverting edited text/flags, clearing confirmed failures, regressing
// delivery/read status, or dropping provider source_id.
const preserveProviderConfirmation = (
  currentMessage,
  incomingMessage,
  { fromRealtimeOrSend = false } = {}
) => {
  if (!currentMessage || !incomingMessage) return incomingMessage;

  if (
    hasPersistedServerMessageId(currentMessage) &&
    isTemporaryClientMessage(incomingMessage)
  ) {
    return currentMessage;
  }
  if (
    isTemporaryClientMessage(currentMessage) &&
    hasPersistedServerMessageId(incomingMessage)
  ) {
    return incomingMessage;
  }

  const currentDeleted = isDeletedMessage(currentMessage);
  const incomingDeleted = isDeletedMessage(incomingMessage);
  const keepDeleted = currentDeleted && !incomingDeleted;
  const isDeletedResult = currentDeleted || incomingDeleted;

  const currentUpdatedAt = timestampInSeconds(
    currentMessage?.updated_at ?? currentMessage?.updatedAt
  );
  const incomingUpdatedAt = timestampInSeconds(
    incomingMessage?.updated_at ?? incomingMessage?.updatedAt
  );
  const incomingOlderByTimestamp =
    currentUpdatedAt !== null &&
    incomingUpdatedAt !== null &&
    incomingUpdatedAt < currentUpdatedAt;

  const currentMeta = getContentEditMeta(currentMessage);
  const incomingMeta = getContentEditMeta(incomingMessage);
  const currentEdited = currentMeta.edited;
  const incomingEdited = incomingMeta.edited;
  const currentContentVersion = currentMeta.contentVersion;
  const incomingContentVersion = incomingMeta.contentVersion;
  const currentExplicitEditedAt = currentMeta.explicitEditedAt;
  const incomingExplicitEditedAt = incomingMeta.explicitEditedAt;

  let keepEdited = false;
  if (!incomingDeleted && currentEdited) {
    if (!incomingEdited) {
      keepEdited = true;
    } else if (
      currentContentVersion !== null &&
      incomingContentVersion !== null &&
      incomingContentVersion !== currentContentVersion
    ) {
      keepEdited = incomingContentVersion < currentContentVersion;
    } else if (
      currentContentVersion !== null &&
      incomingContentVersion === null
    ) {
      if (incomingMeta.fromStatusOnly) {
        keepEdited = true;
      } else if (
        currentExplicitEditedAt !== null &&
        incomingExplicitEditedAt !== null &&
        incomingExplicitEditedAt !== currentExplicitEditedAt
      ) {
        keepEdited = incomingExplicitEditedAt < currentExplicitEditedAt;
      } else {
        keepEdited = !incomingMeta.fromContentEditEvent;
      }
    } else if (
      currentContentVersion === null &&
      incomingContentVersion !== null
    ) {
      if (currentMeta.fromStatusOnly) {
        keepEdited = false;
      } else if (
        currentExplicitEditedAt !== null &&
        incomingExplicitEditedAt !== null &&
        incomingExplicitEditedAt !== currentExplicitEditedAt
      ) {
        keepEdited = incomingExplicitEditedAt < currentExplicitEditedAt;
      } else {
        keepEdited = false;
      }
    } else if (
      currentExplicitEditedAt !== null &&
      incomingExplicitEditedAt !== null
    ) {
      if (incomingExplicitEditedAt !== currentExplicitEditedAt) {
        keepEdited = incomingExplicitEditedAt < currentExplicitEditedAt;
      } else {
        keepEdited =
          incomingOlderByTimestamp ||
          (!fromRealtimeOrSend &&
            currentUpdatedAt !== null &&
            incomingUpdatedAt === null);
      }
    } else if (
      currentExplicitEditedAt !== null &&
      incomingExplicitEditedAt === null
    ) {
      if (incomingMeta.fromStatusOnly) {
        keepEdited = true;
      } else {
        keepEdited =
          incomingMeta.editedAt !== null
            ? incomingMeta.editedAt <= currentExplicitEditedAt
            : true;
      }
    } else if (
      currentExplicitEditedAt === null &&
      incomingExplicitEditedAt !== null
    ) {
      if (currentMeta.fromStatusOnly) {
        keepEdited = false;
      } else {
        keepEdited =
          currentMeta.editedAt !== null
            ? incomingExplicitEditedAt < currentMeta.editedAt
            : false;
      }
    } else if (incomingMeta.fromStatusOnly && !currentMeta.fromStatusOnly) {
      keepEdited = true;
    } else if (currentMeta.fromStatusOnly && !incomingMeta.fromStatusOnly) {
      keepEdited = false;
    } else if (
      incomingMeta.fromContentEditEvent &&
      !currentMeta.fromContentEditEvent &&
      incomingMeta.previousContent !== undefined &&
      incomingMeta.previousContent === currentMessage.content &&
      incomingMessage.content !== currentMessage.content
    ) {
      keepEdited = false;
    } else if (
      !incomingMeta.fromContentEditEvent &&
      currentMeta.supersededContents.includes(incomingMessage.content) &&
      incomingMessage.content !== currentMessage.content
    ) {
      keepEdited = true;
    } else if (
      currentMeta.editedAt !== null &&
      incomingMeta.editedAt !== null
    ) {
      if (incomingMeta.editedAt !== currentMeta.editedAt) {
        keepEdited = incomingMeta.editedAt < currentMeta.editedAt;
      } else {
        keepEdited =
          incomingOlderByTimestamp ||
          (!fromRealtimeOrSend &&
            currentUpdatedAt !== null &&
            incomingUpdatedAt === null);
      }
    } else if (
      currentMeta.editedAt !== null &&
      incomingMeta.editedAt === null
    ) {
      keepEdited = true;
    } else if (
      currentMeta.editedAt === null &&
      incomingMeta.editedAt !== null
    ) {
      keepEdited = false;
    } else {
      keepEdited =
        incomingOlderByTimestamp ||
        (!fromRealtimeOrSend &&
          currentUpdatedAt !== null &&
          incomingUpdatedAt === null);
    }
  }

  const takeIncomingEdit = !incomingDeleted && incomingEdited && !keepEdited;
  const keepOlderSnapshot =
    incomingOlderByTimestamp && !incomingDeleted && !takeIncomingEdit;

  const currentSourceId = messageSourceId(currentMessage);
  const incomingSourceId = messageSourceId(incomingMessage);
  const keepSourceId = Boolean(currentSourceId) && !incomingSourceId;

  let keepFailed = false;
  if (currentMessage.status === MESSAGE_STATUS.FAILED) {
    const canLeaveFailed =
      (!currentDeleted && incomingMessage.status === MESSAGE_STATUS.PROGRESS) ||
      [MESSAGE_STATUS.DELIVERED, MESSAGE_STATUS.READ].includes(
        incomingMessage.status
      ) ||
      (fromRealtimeOrSend &&
        !currentSourceId &&
        incomingMessage.status === MESSAGE_STATUS.SENT &&
        !incomingMessage?.content_attributes?.external_error &&
        (Boolean(incomingSourceId) ||
          (currentUpdatedAt !== null &&
            incomingUpdatedAt !== null &&
            incomingUpdatedAt > currentUpdatedAt)));
    keepFailed = !canLeaveFailed;
  }

  const incomingFailedIsStale =
    incomingMessage.status === MESSAGE_STATUS.FAILED &&
    currentMessage.status !== MESSAGE_STATUS.FAILED &&
    incomingOlderByTimestamp;

  const keepStatus =
    keepFailed ||
    incomingFailedIsStale ||
    shouldPreserveConfirmedStatus(currentMessage, incomingMessage);
  const keepLateSendAttrs =
    keepSourceId &&
    PROVIDER_CONFIRMED_STATUSES.includes(currentMessage.status) &&
    [MESSAGE_STATUS.PROGRESS, MESSAGE_STATUS.SENT].includes(
      incomingMessage.status
    );

  const supersededByIncomingEdit =
    takeIncomingEdit &&
    currentMessage.content !== undefined &&
    currentMessage.content !== incomingMessage.content
      ? [currentMessage.content]
      : [];
  const combinedSupersededContents = mergeSupersededContents(
    currentMeta.supersededContents,
    incomingMeta.supersededContents,
    supersededByIncomingEdit
  );
  let resolvedEditMeta;
  if (incomingDeleted && !keepDeleted) {
    resolvedEditMeta = {
      edited: false,
      contentVersion: null,
      editedAt: null,
      explicitEditedAt: null,
      fromStatusOnly: false,
      fromContentEditEvent: false,
      previousContent: undefined,
      supersededContents: [],
    };
  } else if (keepDeleted || keepEdited || keepOlderSnapshot) {
    resolvedEditMeta = {
      ...currentMeta,
      supersededContents: combinedSupersededContents,
    };
  } else {
    resolvedEditMeta = {
      ...incomingMeta,
      supersededContents: combinedSupersededContents,
    };
  }

  const shouldClearDeletedAttachments =
    isDeletedResult &&
    (Object.prototype.hasOwnProperty.call(currentMessage, 'attachments') ||
      Object.prototype.hasOwnProperty.call(incomingMessage, 'attachments'));

  if (
    !keepDeleted &&
    !keepEdited &&
    !keepOlderSnapshot &&
    !keepStatus &&
    !keepSourceId
  ) {
    if (shouldClearDeletedAttachments) {
      return withContentEditMeta(
        { ...incomingMessage, attachments: [] },
        resolvedEditMeta
      );
    }
    if (
      combinedSupersededContents.length >
        incomingMeta.supersededContents.length ||
      incomingMessage[CONTENT_EDIT_META]
    ) {
      return withContentEditMeta({ ...incomingMessage }, resolvedEditMeta);
    }
    return incomingMessage;
  }

  const preserveContent = keepDeleted || keepEdited || keepOlderSnapshot;
  const preferCurrentAttrs =
    keepDeleted ||
    keepEdited ||
    keepOlderSnapshot ||
    keepFailed ||
    keepLateSendAttrs;
  const hasAnyContentAttributes = Boolean(
    currentMessage.content_attributes ||
      incomingMessage.content_attributes ||
      keepDeleted
  );
  let mergedContentAttributes;
  if (hasAnyContentAttributes) {
    if (takeIncomingEdit) {
      mergedContentAttributes = {
        ...(currentMessage.content_attributes || {}),
        ...(incomingMessage.content_attributes || {}),
        ...(keepFailed && currentMessage.content_attributes?.external_error
          ? { external_error: currentMessage.content_attributes.external_error }
          : {}),
      };
    } else if (preferCurrentAttrs) {
      mergedContentAttributes = {
        ...(incomingMessage.content_attributes || {}),
        ...(currentMessage.content_attributes || {}),
        ...(keepDeleted ? { deleted: true } : {}),
      };
    } else if (keepStatus) {
      mergedContentAttributes = {
        ...(currentMessage.content_attributes || {}),
        ...(incomingMessage.content_attributes || {}),
      };
    }
  }

  const keepCurrentUpdatedAt =
    incomingOlderByTimestamp ||
    ((keepEdited || keepDeleted) && incomingMessage.updated_at === undefined);
  const keepCurrentUpdatedAtCamel =
    incomingOlderByTimestamp ||
    ((keepEdited || keepDeleted) && incomingMessage.updatedAt === undefined);

  const baseMessage = keepOlderSnapshot
    ? {
        ...incomingMessage,
        ...currentMessage,
        ...(incomingSourceId && !currentSourceId
          ? { source_id: incomingSourceId }
          : {}),
        ...(!keepStatus && incomingMessage.status
          ? { status: incomingMessage.status }
          : {}),
      }
    : incomingMessage;

  return withContentEditMeta(
    {
      ...baseMessage,
      ...(preserveContent && !keepOlderSnapshot
        ? {
            content: currentMessage.content,
            ...(currentMessage.content_type !== undefined
              ? { content_type: currentMessage.content_type }
              : {}),
          }
        : {}),
      ...(shouldClearDeletedAttachments ? { attachments: [] } : {}),
      ...(keepCurrentUpdatedAt && currentMessage.updated_at !== undefined
        ? { updated_at: currentMessage.updated_at }
        : {}),
      ...(keepCurrentUpdatedAtCamel && currentMessage.updatedAt !== undefined
        ? { updatedAt: currentMessage.updatedAt }
        : {}),
      ...(keepStatus ? { status: currentMessage.status } : {}),
      ...(keepFailed && currentMessage.meta
        ? {
            meta: {
              ...(incomingMessage.meta || {}),
              ...currentMessage.meta,
            },
          }
        : {}),
      ...(keepSourceId ? { source_id: currentSourceId } : {}),
      ...(mergedContentAttributes !== undefined
        ? { content_attributes: mergedContentAttributes }
        : {}),
    },
    resolvedEditMeta
  );
};

const updateDirectionalMessageTimestamp = (chat, message) => {
  if (!chat || message?.private) return;

  const timestamp = messageTimestamp(message);
  if (!timestamp) return;

  if (Number(message.message_type) === MESSAGE_TYPE.INCOMING) {
    chat.last_incoming_message_at = Math.max(
      normalizedTimelineTimestamp(chat.last_incoming_message_at),
      timestamp
    );
    return;
  }

  if (
    [MESSAGE_TYPE.OUTGOING, MESSAGE_TYPE.TEMPLATE].includes(
      Number(message.message_type)
    )
  ) {
    chat.last_outgoing_message_at = Math.max(
      normalizedTimelineTimestamp(chat.last_outgoing_message_at),
      timestamp
    );
  }
};

const isUnlinkedCommunicationChannel = channel =>
  Boolean(channel) &&
  (channel.conversation_id === undefined || channel.conversation_id === null) &&
  channel.inbox_id !== undefined &&
  channel.inbox_id !== null;

const mergeIncomingCommunicationChannels = (
  existingChannels = [],
  incomingChannels = [],
  { incomingComplete = false } = {}
) => {
  const existing = Array.isArray(existingChannels) ? existingChannels : [];
  const incoming = Array.isArray(incomingChannels) ? incomingChannels : [];
  if (incomingComplete) return incoming;
  if (!existing.length) return incoming;

  const existingUnlinked = existing.filter(isUnlinkedCommunicationChannel);
  if (!existingUnlinked.length) return incoming;

  const incomingHasUnlinked = incoming.some(isUnlinkedCommunicationChannel);
  if (incomingHasUnlinked) return incoming;

  const incomingInboxIds = new Set(
    incoming
      .filter(
        channel => channel?.inbox_id !== undefined && channel?.inbox_id !== null
      )
      .map(channel => String(channel.inbox_id))
  );
  const preservedUnlinked = existingUnlinked.filter(
    channel => !incomingInboxIds.has(String(channel.inbox_id))
  );
  if (!preservedUnlinked.length) return incoming;

  return [...incoming, ...preservedUnlinked];
};

const communicationThreadUpdatesWithRealtimeChannel = (
  selectedConversation,
  updates
) => {
  if (
    !isCommunicationThread(selectedConversation) ||
    !isCommunicationThread(updates)
  ) {
    return updates;
  }

  const mergedUpdates = updates.meta
    ? {
        ...updates,
        meta: { ...(selectedConversation.meta || {}), ...updates.meta },
      }
    : updates;
  const incomingChannels = Array.isArray(updates.channels)
    ? updates.channels
    : null;
  if (incomingChannels) {
    const mergedChannels = mergeIncomingCommunicationChannels(
      selectedConversation.channels,
      incomingChannels,
      { incomingComplete: updates.channels_complete === true }
    );
    return {
      ...mergedUpdates,
      channels: mergedChannels,
      conversation_ids:
        updates.conversation_ids ||
        mergeUniqueIds(
          mergedChannels.map(incomingChannel => incomingChannel.conversation_id)
        ),
    };
  }

  const channel = buildCommunicationChannelFromRealtimePayload(updates);
  if (!channel) return mergedUpdates;

  return {
    ...mergedUpdates,
    channels: getUniqueCommunicationChannels([
      ...(selectedConversation.channels || []),
      channel,
    ]),
    conversation_ids: mergeUniqueIds(
      selectedConversation.conversation_ids || [],
      updates.conversation_ids || [],
      [channel.conversation_id]
    ),
  };
};

// Moves the known total of a chat together with attachments that arrive or disappear after the list was loaded.
const adjustAttachmentTotal = (_state, storeKey, delta) => {
  if (!storeKey) return;
  const total = _state.attachmentTotals?.[storeKey];
  if (total === undefined || !delta) return;

  _state.attachmentTotals = {
    ..._state.attachmentTotals,
    [storeKey]: Math.max(total + delta, 0),
  };
};

const addAttachmentsForChat = (
  _state,
  id,
  message,
  conversationType = 'conversation'
) => {
  if (
    !_state?.attachments ||
    isDeletedMessage(message) ||
    !PROVIDER_CONFIRMED_STATUSES.includes(message?.status) ||
    !message?.attachments?.length
  ) {
    return;
  }

  const storeKey = attachmentStoreKey(id, conversationType);
  if (!storeKey) return;

  const existingAttachments = _state.attachments[storeKey] || [];
  const attachmentsToAdd = message.attachments.filter(attachment => {
    return !existingAttachments.some(
      existingAttachment => existingAttachment.id === attachment.id
    );
  });

  _state.attachments[storeKey] = [...existingAttachments, ...attachmentsToAdd];
  adjustAttachmentTotal(_state, storeKey, attachmentsToAdd.length);
};

const deleteAttachmentsForChat = (
  _state,
  id,
  message,
  conversationType = 'conversation'
) => {
  if (
    !_state?.attachments ||
    message?.id === undefined ||
    message?.id === null
  ) {
    return;
  }

  const storeKey = attachmentStoreKey(id, conversationType);
  if (!storeKey) return;

  const existingAttachments = _state.attachments[storeKey] || [];
  if (!existingAttachments.length) return;

  _state.attachments[storeKey] = existingAttachments.filter(attachment => {
    return String(attachment.message_id) !== String(message.id);
  });
  adjustAttachmentTotal(
    _state,
    storeKey,
    _state.attachments[storeKey].length - existingAttachments.length
  );
};

const deleteAttachmentsForMessageAcrossChats = (
  _state,
  message,
  explicitThreadId = null
) => {
  if (!_state?.attachments || !message) return;

  if (
    message.conversation_id !== undefined &&
    message.conversation_id !== null
  ) {
    deleteAttachmentsForChat(
      _state,
      message.conversation_id,
      message,
      'conversation'
    );
  }

  const matchingThreadIds = new Set();
  if (explicitThreadId !== undefined && explicitThreadId !== null) {
    matchingThreadIds.add(explicitThreadId);
  }
  (_state.allConversations || []).forEach(chat => {
    if (
      isCommunicationThread(chat) &&
      isMessageInCommunicationThread(chat, message)
    ) {
      matchingThreadIds.add(chat.id);
    }
  });
  if (message?.communication_thread_id) {
    matchingThreadIds.add(message.communication_thread_id);
  }
  matchingThreadIds.forEach(threadId => {
    deleteAttachmentsForChat(_state, threadId, message, 'communication_thread');
  });
};

const identityKey = (type, value) => `${type}:${String(value)}`;

const messageIdentityKeys = message => {
  const keys = [];
  if (
    message?.id !== undefined &&
    message?.id !== null &&
    String(message.id).trim() !== ''
  ) {
    keys.push(identityKey('id', String(message.id).trim()));
  }
  const echoId = getMessageEchoId(message);
  if (echoId) {
    keys.push(identityKey('echo', echoId));
  }
  return keys;
};

const messageLookupKeys = message => {
  const keys = messageIdentityKeys(message);
  const echoId = getMessageEchoId(message);
  if (echoId) {
    keys.push(identityKey('id', echoId));
  }
  if (
    message?.id !== undefined &&
    message?.id !== null &&
    String(message.id).trim() !== ''
  ) {
    keys.push(identityKey('echo', String(message.id).trim()));
  }
  return keys;
};

const PUBLIC_NON_ACTIVITY_MESSAGE_TYPES = new Set([
  MESSAGE_TYPE.INCOMING,
  MESSAGE_TYPE.OUTGOING,
  MESSAGE_TYPE.TEMPLATE,
  'incoming',
  'outgoing',
  'template',
]);

const isActivityMessage = message =>
  message?.message_type === MESSAGE_TYPE.ACTIVITY ||
  message?.message_type === 'activity' ||
  message?.messageType === MESSAGE_TYPE.ACTIVITY ||
  message?.messageType === 'activity';

const isPublicNonActivityMessage = message => {
  if (!message || message.private || isActivityMessage(message)) return false;
  const messageType = message.message_type ?? message.messageType;
  return (
    messageType === undefined ||
    PUBLIC_NON_ACTIVITY_MESSAGE_TYPES.has(messageType)
  );
};

const sameMessageIdentity = (leftMessage, rightMessage) => {
  if (!leftMessage || !rightMessage) return false;
  const leftKeys = messageLookupKeys(leftMessage);
  if (!leftKeys.length) return false;
  const rightKeySet = new Set(messageLookupKeys(rightMessage));
  return leftKeys.some(key => rightKeySet.has(key));
};

const hasOwnKey = (object, key) =>
  Boolean(object) && Object.prototype.hasOwnProperty.call(object, key);

const isStrictlyNewerMessage = (candidate, reference) => {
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

const isNewerOrEqualMessage = (candidate, reference) => {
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
    hasPersistedServerMessageId(reference) &&
    Number(candidate.id) !== Number(reference.id)
  ) {
    return Number(candidate.id) > Number(reference.id);
  }
  return true;
};

const isMessagePermittedInConversation = (
  conversation,
  message,
  sessionStartedAt = undefined
) => {
  if (!message) return false;
  if (
    isCommunicationThread(conversation) &&
    Array.isArray(conversation.conversation_ids) &&
    message.conversation_id !== undefined &&
    message.conversation_id !== null &&
    !conversation.conversation_ids.some(
      id => String(id) === String(message.conversation_id)
    )
  ) {
    return false;
  }

  const effectiveSessionStartedAt =
    sessionStartedAt === undefined
      ? timestampInSeconds(
          conversation?.session_started_at ?? conversation?.sessionStartedAt
        )
      : sessionStartedAt;
  if (effectiveSessionStartedAt) {
    const messageTs = timestampInSeconds(
      message.created_at ?? message.createdAt
    );
    if (messageTs === null || messageTs < effectiveSessionStartedAt) {
      return false;
    }
  }
  return true;
};

const assignLastNonActivityMessage = (chat, message) => {
  if (!chat) return;
  chat.last_non_activity_message = message;
  chat.lastNonActivityMessage = message;
};

const isOptimisticPendingMessage = message =>
  message?.status === MESSAGE_STATUS.PROGRESS &&
  isTemporaryClientMessage(message);

const updateLastNonActivityMessage = (
  chat,
  message,
  replacedMessage = null,
  { fromRealtimeOrSend = false } = {}
) => {
  if (!chat || !isPublicNonActivityMessage(message)) return;

  const incomingTimestamp = normalizedTimelineTimestamp(
    message.created_at ?? message.createdAt
  );
  if (!incomingTimestamp) return;
  if (!isMessagePermittedInConversation(chat, message)) return;

  const hasExplicitMessageType =
    (message.message_type ?? message.messageType) !== undefined;
  const hasSnakeKey = hasOwnKey(chat, 'last_non_activity_message');
  const hasCamelKey = hasOwnKey(chat, 'lastNonActivityMessage');
  if (!hasExplicitMessageType && !hasSnakeKey && !hasCamelKey) return;

  const current = chat.last_non_activity_message ?? chat.lastNonActivityMessage;
  const replacedCurrent =
    Boolean(replacedMessage) &&
    (current === replacedMessage ||
      sameMessageIdentity(current, replacedMessage));
  const shouldReplace =
    !current ||
    !isPublicNonActivityMessage(current) ||
    !isMessagePermittedInConversation(chat, current) ||
    replacedCurrent ||
    sameMessageIdentity(current, message) ||
    isNewerOrEqualMessage(message, current);

  if (!shouldReplace) return;

  const resolvedMessage =
    current && sameMessageIdentity(current, message)
      ? preserveProviderConfirmation(current, message, { fromRealtimeOrSend })
      : message;
  assignLastNonActivityMessage(chat, resolvedMessage);
};

const isMessageInCurrentSession = (message, sessionStartedAt) => {
  if (sessionStartedAt === null) return true;
  const msgTs = timestampInSeconds(message?.created_at ?? message?.createdAt);
  return msgTs !== null && msgTs >= sessionStartedAt;
};

const reconcileUpdatedLastNonActivityMessage = (
  nextConversation,
  storedConversation,
  normalizedUpdates,
  rawUpdates = normalizedUpdates
) => {
  const prevSessionStartedAt = timestampInSeconds(
    storedConversation?.session_started_at ??
      storedConversation?.sessionStartedAt
  );
  const nextSessionStartedAt = timestampInSeconds(
    nextConversation?.session_started_at ?? nextConversation?.sessionStartedAt
  );
  const sessionAdvanced =
    nextSessionStartedAt !== null &&
    (prevSessionStartedAt === null ||
      nextSessionStartedAt > prevSessionStartedAt);

  const hasExplicitChannels =
    isCommunicationThread(nextConversation) &&
    (Array.isArray(rawUpdates?.channels) ||
      Array.isArray(rawUpdates?.conversation_ids)) &&
    Array.isArray(nextConversation.conversation_ids);

  if (Array.isArray(nextConversation.messages) && hasExplicitChannels) {
    nextConversation.messages = nextConversation.messages.filter(msg => {
      if (
        msg?.conversation_id !== undefined &&
        msg?.conversation_id !== null &&
        !nextConversation.conversation_ids.some(
          id => String(id) === String(msg.conversation_id)
        )
      ) {
        return false;
      }
      return true;
    });
  }

  const hasExplicitSnake = hasOwnKey(
    normalizedUpdates,
    'last_non_activity_message'
  );
  const hasExplicitCamel = hasOwnKey(
    normalizedUpdates,
    'lastNonActivityMessage'
  );
  const hasExplicitIncoming = hasExplicitSnake || hasExplicitCamel;
  const incoming = hasExplicitSnake
    ? normalizedUpdates.last_non_activity_message
    : normalizedUpdates.lastNonActivityMessage;

  const hasStoredKey =
    hasOwnKey(storedConversation, 'last_non_activity_message') ||
    hasOwnKey(storedConversation, 'lastNonActivityMessage');
  const stored =
    storedConversation?.last_non_activity_message ??
    storedConversation?.lastNonActivityMessage ??
    null;
  const storedEligible =
    !sessionAdvanced &&
    isPublicNonActivityMessage(stored) &&
    isMessagePermittedInConversation(
      nextConversation,
      stored,
      nextSessionStartedAt
    );

  if (!hasExplicitIncoming) {
    if (!hasStoredKey && !sessionAdvanced && !hasExplicitChannels) return;
    assignLastNonActivityMessage(
      nextConversation,
      storedEligible ? stored : null
    );
    return;
  }

  if (!incoming || !isPublicNonActivityMessage(incoming)) {
    const keepStoredOverNull =
      storedEligible && isOptimisticPendingMessage(stored);

    assignLastNonActivityMessage(
      nextConversation,
      keepStoredOverNull ? stored : null
    );

    if (Array.isArray(nextConversation.messages)) {
      nextConversation.messages = nextConversation.messages.filter(msg => {
        if (!isPublicNonActivityMessage(msg)) return true;
        if (isOptimisticPendingMessage(msg)) return true;
        return !isMessageInCurrentSession(msg, nextSessionStartedAt);
      });
    }
    return;
  }

  const keepStoredOverIncoming =
    storedEligible &&
    !sameMessageIdentity(stored, incoming) &&
    isStrictlyNewerMessage(stored, incoming);
  const resolvedIncoming =
    storedEligible && sameMessageIdentity(stored, incoming)
      ? preserveProviderConfirmation(stored, incoming, {
          fromRealtimeOrSend: true,
        })
      : incoming;

  assignLastNonActivityMessage(
    nextConversation,
    keepStoredOverIncoming ? stored : resolvedIncoming
  );

  if (!keepStoredOverIncoming && Array.isArray(nextConversation.messages)) {
    const matchingIndex = nextConversation.messages.findIndex(existing =>
      sameMessageIdentity(existing, resolvedIncoming)
    );
    if (matchingIndex !== -1) {
      const existingMsg = nextConversation.messages[matchingIndex];
      const updatedMessages = [...nextConversation.messages];
      const resolvedMsg = preserveProviderConfirmation(
        existingMsg,
        resolvedIncoming,
        {
          fromRealtimeOrSend: true,
        }
      );
      updatedMessages[matchingIndex] =
        isTemporaryClientMessage(existingMsg) &&
        hasPersistedServerMessageId(resolvedMsg)
          ? resolvedMsg
          : copyContentEditMeta(resolvedMsg, {
              ...existingMsg,
              ...resolvedMsg,
            });
      nextConversation.messages = updatedMessages;
    }
  }
};

const prunePreservedMessages = (messages, conversation) => {
  if (!Array.isArray(messages)) return messages;

  const isThread = isCommunicationThread(conversation);
  const conversationIds = Array.isArray(conversation?.conversation_ids)
    ? conversation.conversation_ids
    : null;
  const sessionStartedAt = timestampInSeconds(
    conversation?.session_started_at ?? conversation?.sessionStartedAt
  );
  const hasNullLastNonActivity =
    (hasOwnKey(conversation, 'last_non_activity_message') &&
      conversation.last_non_activity_message === null) ||
    (hasOwnKey(conversation, 'lastNonActivityMessage') &&
      conversation.lastNonActivityMessage === null);

  return messages.filter(msg => {
    if (
      isThread &&
      conversationIds &&
      msg?.conversation_id !== undefined &&
      msg?.conversation_id !== null &&
      !conversationIds.some(id => String(id) === String(msg.conversation_id))
    ) {
      return false;
    }

    if (
      hasNullLastNonActivity &&
      isPublicNonActivityMessage(msg) &&
      !isOptimisticPendingMessage(msg) &&
      isMessageInCurrentSession(msg, sessionStartedAt)
    ) {
      return false;
    }

    return true;
  });
};

const reconcileUnselectedConversationPreview = (
  conversation,
  existingConversation
) => {
  const storedLast =
    existingConversation?.last_non_activity_message ??
    existingConversation?.lastNonActivityMessage;
  const incomingLast =
    conversation?.last_non_activity_message ??
    conversation?.lastNonActivityMessage;
  if (
    !storedLast ||
    !incomingLast ||
    !sameMessageIdentity(storedLast, incomingLast)
  ) {
    return conversation;
  }
  const resolvedLast = preserveProviderConfirmation(storedLast, incomingLast);
  if (resolvedLast === incomingLast) return conversation;

  let nextMessages = conversation.messages;
  if (Array.isArray(conversation.messages)) {
    const matchingIndex = conversation.messages.findIndex(existing =>
      sameMessageIdentity(existing, resolvedLast)
    );
    if (matchingIndex !== -1) {
      const existingInIncoming = conversation.messages[matchingIndex];
      nextMessages = [...conversation.messages];
      const resolvedExisting = preserveProviderConfirmation(
        resolvedLast,
        existingInIncoming
      );
      nextMessages[matchingIndex] = copyContentEditMeta(resolvedExisting, {
        ...existingInIncoming,
        ...resolvedExisting,
      });
    }
  }

  return {
    ...conversation,
    ...(nextMessages !== conversation.messages
      ? { messages: nextMessages }
      : {}),
    last_non_activity_message: resolvedLast,
    ...(hasOwnKey(conversation, 'lastNonActivityMessage')
      ? { lastNonActivityMessage: resolvedLast }
      : {}),
  };
};

const refreshCommunicationThreadReplyState = chat => {
  if (!isCommunicationThread(chat)) return;

  const channels = Array.isArray(chat.channels) ? chat.channels : [];
  const replyChannel =
    getDefaultReplyChannel(channels, chat.messages || []) ||
    getPrimaryCommunicationChannel(channels);

  chat.active_reply_channel = replyChannel || null;
  chat.active_reply_channel_conversation_id =
    replyChannel?.conversation_id || null;
  chat.active_reply_channel_key = replyChannel?.channel_key || null;
  chat.active_reply_channel_inbox_id = replyChannel?.inbox_id || null;
  // The list item shows where the dialog happens, not the reply channel.
  chat.inbox_id = getCommunicationThreadDisplayInboxId(chat) || null;
  chat.can_reply = channels.some(isCommunicationChannelReplyable);
};

const reconcilePreservedConversation = (
  incomingConversation,
  existingConversation
) => {
  const prunedMessages = prunePreservedMessages(
    existingConversation?.messages,
    incomingConversation
  );
  const mergedChannels =
    isCommunicationThread(incomingConversation) &&
    Array.isArray(incomingConversation.channels) &&
    Array.isArray(existingConversation?.channels)
      ? mergeIncomingCommunicationChannels(
          existingConversation.channels,
          incomingConversation.channels,
          { incomingComplete: incomingConversation.channels_complete === true }
        )
      : incomingConversation.channels;
  const nextConversation = {
    ...incomingConversation,
    ...(mergedChannels !== incomingConversation.channels
      ? { channels: mergedChannels }
      : {}),
    allMessagesLoaded: existingConversation?.allMessagesLoaded,
    messages: prunedMessages,
    dataFetched: existingConversation?.dataFetched,
  };
  if (
    mergedChannels !== incomingConversation.channels ||
    (isCommunicationThread(nextConversation) &&
      incomingConversation.channels_complete === true)
  ) {
    refreshCommunicationThreadReplyState(nextConversation);
  }

  const storedLast =
    existingConversation?.last_non_activity_message ??
    existingConversation?.lastNonActivityMessage;
  const hasNullLastNonActivity =
    (hasOwnKey(incomingConversation, 'last_non_activity_message') &&
      incomingConversation.last_non_activity_message === null) ||
    (hasOwnKey(incomingConversation, 'lastNonActivityMessage') &&
      incomingConversation.lastNonActivityMessage === null);

  const incomingHasSnakeLast = hasOwnKey(
    incomingConversation,
    'last_non_activity_message'
  );
  const incomingHasCamelLast = hasOwnKey(
    incomingConversation,
    'lastNonActivityMessage'
  );
  const incomingLast = incomingHasSnakeLast
    ? incomingConversation.last_non_activity_message
    : incomingConversation.lastNonActivityMessage;

  if (
    hasNullLastNonActivity &&
    isOptimisticPendingMessage(storedLast) &&
    isMessagePermittedInConversation(incomingConversation, storedLast)
  ) {
    assignLastNonActivityMessage(nextConversation, storedLast);
  } else if (hasNullLastNonActivity) {
    assignLastNonActivityMessage(nextConversation, null);
  } else if ((incomingHasSnakeLast || incomingHasCamelLast) && incomingLast) {
    const resolvedLast =
      storedLast && sameMessageIdentity(storedLast, incomingLast)
        ? preserveProviderConfirmation(storedLast, incomingLast)
        : incomingLast;
    if (resolvedLast !== incomingLast) {
      assignLastNonActivityMessage(nextConversation, resolvedLast);
    }
    if (Array.isArray(nextConversation.messages)) {
      const matchingIndex = nextConversation.messages.findIndex(existing =>
        sameMessageIdentity(existing, resolvedLast)
      );
      if (matchingIndex !== -1) {
        const existingMsg = nextConversation.messages[matchingIndex];
        const updatedMessages = [...nextConversation.messages];
        const resolvedMsg = preserveProviderConfirmation(
          existingMsg,
          resolvedLast
        );
        updatedMessages[matchingIndex] =
          isTemporaryClientMessage(existingMsg) &&
          hasPersistedServerMessageId(resolvedMsg)
            ? resolvedMsg
            : copyContentEditMeta(resolvedMsg, {
                ...existingMsg,
                ...resolvedMsg,
              });
        nextConversation.messages = updatedMessages;
      }
    }
  }

  return nextConversation;
};

const syncConversationLastReaction = (chat, message) => {
  if (!chat || !hasOwnKey(message?.conversation, 'last_reaction')) return;

  chat.last_reaction = message.conversation.last_reaction;
  if (hasOwnKey(chat, 'lastReaction')) {
    chat.lastReaction = message.conversation.last_reaction;
  }
};

const syncCommunicationThreadLastReaction = (chat, message) => {
  if (!chat || !hasOwnKey(message?.conversation, 'last_reaction')) return;

  const incoming = message.conversation.last_reaction;
  const current = chat.last_reaction ?? chat.lastReaction ?? null;
  if (incoming) {
    const incomingTs = normalizedTimelineTimestamp(incoming.reacted_at);
    const currentTs = normalizedTimelineTimestamp(current?.reacted_at);
    const sameSource =
      String(current?.conversation_display_id ?? '') ===
        String(message.conversation_id ?? '') ||
      Number(current?.message_id) === Number(incoming.message_id);
    if (!current || sameSource || incomingTs >= currentTs) {
      chat.last_reaction = incoming;
    }
    return;
  }

  if (
    current &&
    (String(current.conversation_display_id ?? '') ===
      String(message.conversation_id ?? '') ||
      Number(current.message_id) === Number(message.id))
  ) {
    chat.last_reaction = null;
  }
};

const updateLastActivityTimestamp = (chat, message) => {
  if (!chat) return;

  const nextActivityAt = Math.max(
    normalizedTimelineTimestamp(chat.last_activity_at),
    normalizedTimelineTimestamp(message?.conversation?.last_activity_at),
    messageTimestamp(message)
  );
  if (
    nextActivityAt > 0 &&
    (Object.prototype.hasOwnProperty.call(chat, 'last_activity_at') ||
      message?.conversation?.last_activity_at)
  ) {
    chat.last_activity_at = nextActivityAt;
  }
};

const registerMessageIdentity = (indexByIdentity, message, index) => {
  messageIdentityKeys(message).forEach(key => {
    indexByIdentity.set(key, index);
  });
};

const preservePersistedEchoId = (matchedExisting, resolvedMessage) => {
  const existingEchoId = getMessageEchoId(matchedExisting);
  if (
    !existingEchoId ||
    getMessageEchoId(resolvedMessage) ||
    !hasPersistedServerMessageId(matchedExisting) ||
    String(matchedExisting.id) !== String(resolvedMessage?.id)
  ) {
    return resolvedMessage;
  }

  return copyContentEditMeta(resolvedMessage, {
    ...resolvedMessage,
    additional_attributes: {
      ...(resolvedMessage.additional_attributes || {}),
      echo_id: existingEchoId,
    },
  });
};

const mergeDuplicatePersistedMessages = (current, candidate) => {
  if (!current) return candidate;
  if (!candidate) return current;

  let merged = preserveProviderConfirmation(current, candidate);
  if (shouldPreserveConfirmedStatus(candidate, merged)) {
    merged = copyContentEditMeta(merged, {
      ...merged,
      status: candidate.status,
    });
  }
  const candidateSourceId = messageSourceId(candidate);
  if (candidateSourceId && !messageSourceId(merged)) {
    merged = copyContentEditMeta(merged, {
      ...merged,
      source_id: candidateSourceId,
    });
  }
  return preservePersistedEchoId(
    current,
    preservePersistedEchoId(candidate, merged)
  );
};

const selectAuthoritativeMatchedMessage = (
  messages,
  matchingIndices,
  incoming
) => {
  const matchedMessages = matchingIndices.map(idx => messages[idx]);
  const exactPersisted = hasPersistedServerMessageId(incoming)
    ? matchedMessages.filter(
        candidate =>
          hasPersistedServerMessageId(candidate) &&
          String(candidate.id) === String(incoming.id)
      )
    : [];
  const persistedCandidates = exactPersisted.length
    ? exactPersisted
    : matchedMessages.filter(candidate =>
        hasPersistedServerMessageId(candidate)
      );

  if (persistedCandidates.length === 1) {
    return persistedCandidates[0];
  }
  if (persistedCandidates.length > 1) {
    return persistedCandidates.reduce((best, candidate) =>
      mergeDuplicatePersistedMessages(best, candidate)
    );
  }

  return matchedMessages[0];
};

const upsertChatMessage = (
  chat,
  message,
  { mergeSamePersistedId = false } = {}
) => {
  const matchingIndices = findMatchingMessageIndices(chat, message);
  if (!matchingIndices.length) {
    chat.messages.push(message);
    return {
      inserted: true,
      matchedExisting: null,
      resolvedMessage: message,
    };
  }

  const matchedExisting = selectAuthoritativeMatchedMessage(
    chat.messages,
    matchingIndices,
    message
  );

  let finalMessage;
  if (
    hasPersistedServerMessageId(matchedExisting) &&
    isTemporaryClientMessage(message)
  ) {
    finalMessage = matchedExisting;
  } else {
    const preserved = preserveProviderConfirmation(matchedExisting, message, {
      fromRealtimeOrSend: true,
    });
    const isPersistedSameId =
      mergeSamePersistedId &&
      hasPersistedServerMessageId(matchedExisting) &&
      hasPersistedServerMessageId(message) &&
      String(matchedExisting.id) === String(message.id);
    const mergedMessage = isPersistedSameId
      ? copyContentEditMeta(preserved, { ...matchedExisting, ...preserved })
      : preserved;
    finalMessage = preservePersistedEchoId(matchedExisting, mergedMessage);
  }

  const primaryIndex = matchingIndices[0];
  chat.messages[primaryIndex] = finalMessage;
  for (let i = matchingIndices.length - 1; i >= 1; i -= 1) {
    chat.messages.splice(matchingIndices[i], 1);
  }

  return {
    inserted: false,
    matchedExisting,
    resolvedMessage: finalMessage,
  };
};

const mergeMessagesWithReplacements = (
  existingMessages = [],
  incomingMessages = []
) => {
  const mergedMessages = [];
  const indexByIdentity = new Map();
  const replacedByIncoming = new Map();

  const applyEntry = (message, isIncoming) => {
    const identityKeys = messageIdentityKeys(message);
    if (!identityKeys.length) {
      mergedMessages.push(message);
      return;
    }

    const matchedIdentityIndices = [
      ...new Set(
        messageLookupKeys(message)
          .map(key => indexByIdentity.get(key))
          .filter(
            index => index !== undefined && mergedMessages[index] !== null
          )
      ),
    ].sort((left, right) => left - right);
    const pendingIndex = !matchedIdentityIndices.length
      ? mergedMessages.findIndex(
          existingMessage =>
            existingMessage !== null &&
            isStalePendingMessageMatch(existingMessage, message)
        )
      : -1;
    let matchingIndices = matchedIdentityIndices;
    if (!matchingIndices.length && pendingIndex !== -1) {
      matchingIndices = [pendingIndex];
    }

    if (!matchingIndices.length) {
      registerMessageIdentity(indexByIdentity, message, mergedMessages.length);
      mergedMessages.push(message);
      return;
    }

    const existingIndex = matchingIndices[0];
    const existingMessage = selectAuthoritativeMatchedMessage(
      mergedMessages,
      matchingIndices,
      message
    );
    if (isIncoming) {
      replacedByIncoming.set(message, existingMessage);
    }

    let nextMessage;
    if (
      hasPersistedServerMessageId(existingMessage) &&
      isTemporaryClientMessage(message)
    ) {
      nextMessage = existingMessage;
    } else {
      const resolvedMessage = preserveProviderConfirmation(
        existingMessage,
        message
      );
      const shouldReplacePlaceholder =
        (pendingIndex === existingIndex && !matchedIdentityIndices.length) ||
        (isTemporaryClientMessage(existingMessage) &&
          hasPersistedServerMessageId(message));
      const mergedMessage = shouldReplacePlaceholder
        ? resolvedMessage
        : copyContentEditMeta(resolvedMessage, {
            ...existingMessage,
            ...resolvedMessage,
          });
      nextMessage = preservePersistedEchoId(existingMessage, mergedMessage);
    }

    mergedMessages[existingIndex] = nextMessage;
    for (let i = 1; i < matchingIndices.length; i += 1) {
      mergedMessages[matchingIndices[i]] = null;
    }
    registerMessageIdentity(indexByIdentity, nextMessage, existingIndex);
    matchingIndices.forEach(idx => {
      if (idx === existingIndex) return;
      indexByIdentity.forEach((mappedIdx, key) => {
        if (mappedIdx === idx) indexByIdentity.set(key, existingIndex);
      });
    });
  };

  existingMessages.forEach(message => applyEntry(message, false));
  incomingMessages.forEach(message => applyEntry(message, true));

  return {
    messages: mergedMessages.filter(Boolean).sort(sortMessagesByTimeline),
    replacedByIncoming,
  };
};

const sameConversationType = (existingConversation, incomingConversation) => {
  return (
    conversationStoreType(existingConversation) ===
    conversationStoreType(incomingConversation)
  );
};

const isSelectedConversation = (_state, conversation) => {
  return (
    conversationIdMatches(conversation, _state.selectedChatId) &&
    (!_state.selectedChatType ||
      conversationStoreType(conversation) === _state.selectedChatType)
  );
};

const findConversationIndexByIdAndType = (_state, conversation) => {
  return _state.allConversations.findIndex(
    existingConversation =>
      conversationIdMatches(existingConversation, conversation.id) &&
      sameConversationType(existingConversation, conversation)
  );
};

// mutations
const applyDeletionProjection = _state => {
  const blocked = blockedDeletionIds(_state);
  if (!blocked.size) return;
  _state.allConversations = _state.allConversations
    .map(conversation => {
      const projected = projectDeletedConversation(conversation, blocked);
      if (projected && isCommunicationThread(projected))
        refreshCommunicationThreadReplyState(projected);
      return projected;
    })
    .filter(Boolean);
  if (
    _state.selectedChatId != null &&
    !_state.allConversations.some(conversation =>
      isSelectedConversation(_state, conversation)
    )
  ) {
    _state.selectedChatId = null;
    _state.selectedChatType = null;
  }
};

export const mutations = {
  [types.REGISTER_CONVERSATION_DELETION_EVENT](_state, id) {
    _state.deletionObservedIds = [
      ...new Set([...(_state.deletionObservedIds || []), id]),
    ].slice(-10000);
    _state.deletionRevision = (_state.deletionRevision || 0) + 1;
    applyDeletionProjection(_state);
  },
  [types.SET_CONVERSATION_DELETION_AUTHORITY](_state, conversation) {
    const index = findConversationIndexByIdAndType(_state, conversation);
    if (index < 0) _state.allConversations.push(conversation);
    else _state.allConversations[index] = conversation;
    applyDeletionProjection(_state);
  },
  [types.SET_CONVERSATION_DELETION_SCOPE](
    _state,
    { scope, operations, observedIds = [] }
  ) {
    _state.deletionScope = scope;
    _state.deletionOperations = retainDeletionOperations(operations);
    _state.deletionObservedIds = observedIds;
    applyDeletionProjection(_state);
  },
  [types.SET_CONVERSATION_DELETION_OPERATION](_state, operation) {
    const operations = _state.deletionOperations || [];
    const index = operations.findIndex(
      entry => entry.requestKey === operation.requestKey
    );
    if (index < 0) operations.push(operation);
    else operations[index] = operation;
    _state.deletionOperations = retainDeletionOperations(operations);
    _state.deletionRevision = (_state.deletionRevision || 0) + 1;
    applyDeletionProjection(_state);
  },
  [types.SET_ALL_CONVERSATION](_state, conversationList) {
    const newAllConversations = [..._state.allConversations];
    conversationList.forEach(conversation => {
      const indexInCurrentList = newAllConversations.findIndex(
        existingConversation =>
          conversationIdMatches(existingConversation, conversation.id) &&
          sameConversationType(existingConversation, conversation)
      );
      if (indexInCurrentList < 0) {
        newAllConversations.push(conversation);
        return;
      }
      const existingConversation = newAllConversations[indexInCurrentList];
      if (isStaleConversationSnapshot(existingConversation, conversation)) {
        return;
      }
      if (!isSelectedConversation(_state, conversation)) {
        newAllConversations[indexInCurrentList] =
          reconcileUnselectedConversationPreview(
            conversation,
            existingConversation
          );
      } else {
        // If the conversation is already in the list and selectedChatId is the same,
        // replace all data except the messages array, attachments, dataFetched, allMessagesLoaded
        newAllConversations[indexInCurrentList] =
          reconcilePreservedConversation(conversation, existingConversation);
      }
    });
    _state.allConversations = newAllConversations;
    applyDeletionProjection(_state);
  },
  [types.REPLACE_ALL_CONVERSATION](_state, conversationList) {
    conversationList = conversationList
      .map(conversation =>
        projectDeletedConversation(conversation, blockedDeletionIds(_state))
      )
      .filter(Boolean);
    const selectedConversation = _state.allConversations.find(conversation =>
      isSelectedConversation(_state, conversation)
    );
    const selectedConversationInNextList = conversationList.find(conversation =>
      isSelectedConversation(_state, conversation)
    );

    _state.allConversations = conversationList.map(conversation => {
      if (!isSelectedConversation(_state, conversation)) {
        const existingConversation = _state.allConversations.find(
          existing =>
            conversationIdMatches(existing, conversation.id) &&
            sameConversationType(existing, conversation)
        );
        return existingConversation
          ? reconcileUnselectedConversationPreview(
              conversation,
              existingConversation
            )
          : conversation;
      }

      return reconcilePreservedConversation(conversation, selectedConversation);
    });

    if (
      _state.selectedChatId !== null &&
      _state.selectedChatId !== undefined &&
      !selectedConversationInNextList
    ) {
      _state.selectedChatId = null;
      _state.selectedChatType = null;
    }
    applyDeletionProjection(_state);
  },
  [types.EMPTY_ALL_CONVERSATION](_state) {
    _state.allConversations = [];
    _state.selectedChatId = null;
    _state.selectedChatType = null;
  },
  [types.SET_ALL_MESSAGES_LOADED](_state, payload) {
    const { id, conversationType } = conversationTargetFromPayload(payload);
    const chat = getConversationById(_state)(id, conversationType);
    if (chat) {
      chat.allMessagesLoaded = true;
    }
  },

  [types.CLEAR_ALL_MESSAGES_LOADED](_state, payload) {
    const { id, conversationType } = conversationTargetFromPayload(payload);
    const chat = getConversationById(_state)(id, conversationType);
    if (chat) {
      chat.allMessagesLoaded = false;
    }
  },
  [types.CLEAR_CURRENT_CHAT_WINDOW](_state) {
    _state.selectedChatId = null;
    _state.selectedChatType = null;
    _state.personDialog = null;
  },

  [types.SET_PERSON_DIALOG](_state, personDialog) {
    _state.personDialog = {
      messages: [],
      ...personDialog,
    };
    _state.selectedChatId = personDialogChatId(personDialog.contactId);
    _state.selectedChatType = PERSON_DIALOG_CHAT_TYPE;
  },

  // The draft stops being the open chat: the first message made a thread (the caller selects it first) or the screen was left.
  [types.CLEAR_PERSON_DIALOG](_state) {
    _state.personDialog = null;
    if (_state.selectedChatType === PERSON_DIALOG_CHAT_TYPE) {
      _state.selectedChatId = null;
      _state.selectedChatType = null;
    }
  },

  // A bubble of the draft: pending, then sent or failed. A retry has the same echo_id, so it replaces its own bubble.
  [types.UPSERT_PERSON_DIALOG_MESSAGE](_state, message) {
    if (!_state.personDialog) return;

    const messages = [...(_state.personDialog.messages || [])];
    const incomingEchoId = getMessageEchoId(message);
    const index = messages.findIndex(
      item =>
        String(item.id) === String(message.id) ||
        (incomingEchoId && getMessageEchoId(item) === incomingEchoId)
    );
    if (index === -1) {
      messages.push(message);
    } else {
      messages[index] = message;
    }
    _state.personDialog.messages = messages;
  },

  [types.SET_PREVIOUS_CONVERSATIONS](
    _state,
    {
      id,
      data,
      conversationType,
      replaceWindow = false,
      hasMoreAfter,
      hasMoreBefore,
    }
  ) {
    const chat = getConversationById(_state)(id, conversationType);
    if (!chat) return;

    const overlapsWindow =
      replaceWindow &&
      data.some(message =>
        (chat.messages || []).some(existing =>
          sameMessageIdentity(existing, message)
        )
      );
    const replace =
      replaceWindow && (hasMoreAfter === false || !overlapsWindow);
    if (
      typeof hasMoreAfter === 'boolean' &&
      (replace || !overlapsWindow || chat.hasMoreAfterMessages)
    ) {
      chat.hasMoreAfterMessages = hasMoreAfter;
    }
    if (hasMoreBefore === false) chat.allMessagesLoaded = true;
    if (replace && hasMoreBefore === true) chat.allMessagesLoaded = false;

    if (data.length) {
      const previousLast =
        chat.last_non_activity_message ?? chat.lastNonActivityMessage ?? null;
      const { messages, replacedByIncoming } = mergeMessagesWithReplacements(
        replace ? [] : chat.messages,
        data
      );
      chat.messages = messages;
      data.forEach(incomingMessage => {
        const mergedMessage =
          chat.messages.find(item =>
            sameMessageIdentity(item, incomingMessage)
          ) || incomingMessage;
        const replacedExisting = replacedByIncoming.get(incomingMessage);
        const replacedPending =
          previousLast &&
          replacedExisting &&
          (replacedExisting === previousLast ||
            sameMessageIdentity(replacedExisting, previousLast))
            ? previousLast
            : null;
        updateLastNonActivityMessage(chat, mergedMessage, replacedPending);
      });
      applyDeletionProjection(_state);
      refreshCommunicationThreadReplyState(chat);
    }
  },
  [types.SET_ALL_ATTACHMENTS](
    _state,
    {
      id,
      data,
      total,
      conversationType = 'conversation',
      isCommunicationThread: isThread = false,
    }
  ) {
    const storeKey = attachmentStoreKey(
      id,
      normalizeAttachmentConversationType(conversationType, isThread)
    );
    if (!storeKey) return;

    _state.attachments[storeKey] = [...data];
    _state.fullyLoadedAttachments = {
      ...(_state.fullyLoadedAttachments || {}),
      [storeKey]: true,
    };
    if (total !== undefined) {
      _state.attachmentTotals = {
        ...(_state.attachmentTotals || {}),
        [storeKey]: total,
      };
    } else if (_state.attachmentTotals?.[storeKey] !== undefined) {
      const totals = { ..._state.attachmentTotals };
      delete totals[storeKey];
      _state.attachmentTotals = totals;
    }
  },
  [types.SET_MISSING_MESSAGES](_state, { id, data, conversationType }) {
    const chat = getConversationById(_state)(id, conversationType);
    if (!chat) return;
    chat.messages = data;
    applyDeletionProjection(_state);
    refreshCommunicationThreadReplyState(chat);
  },

  [types.SET_CHAT_DATA_FETCHED](_state, payload) {
    const { id, conversationType } = conversationTargetFromPayload(payload);
    const chat = getConversationById(_state)(id, conversationType);
    if (chat) {
      chat.dataFetched = true;
    }
  },

  [types.SET_CURRENT_CHAT_WINDOW](_state, activeChat) {
    if (activeChat) {
      _state.selectedChatId = activeChat.id;
      _state.selectedChatType = conversationStoreType(activeChat);

      // The first-unread cursor belongs to one open of the chat. A new open
      // either loads the newest page again (which returns a fresh cursor) or
      // reuses loaded messages, where an old cursor points to a message that
      // was already read.
      const chat = _state.allConversations
        ? getConversationById(_state)(activeChat.id, _state.selectedChatType)
        : null;
      if (
        !activeChat.preserveUnreadCursor &&
        chat?.meta?.first_unread_message_id
      ) {
        chat.meta.first_unread_message_id = null;
      }
    }
  },

  [types.ASSIGN_AGENT](_state, { conversationId, assignee }) {
    const chat = getConversationById(_state)(conversationId, 'conversation');
    if (chat) {
      chat.meta.assignee = assignee;
    }
  },

  [types.ASSIGN_TEAM](_state, { team, conversationId }) {
    const chat = getConversationById(_state)(conversationId, 'conversation');
    if (chat) {
      chat.meta.team = team;
    }
  },

  [types.UPDATE_CONVERSATION_LAST_ACTIVITY](
    _state,
    { lastActivityAt, conversationId }
  ) {
    const chat = getConversationById(_state)(conversationId, 'conversation');
    if (chat) {
      chat.last_activity_at = lastActivityAt;
    }
  },
  [types.ASSIGN_PRIORITY](_state, { priority, conversationId }) {
    const chat = getConversationById(_state)(conversationId, 'conversation');
    if (chat) {
      chat.priority = priority;
    }
  },

  [types.UPDATE_CONVERSATION_CUSTOM_ATTRIBUTES](
    _state,
    { conversationId, customAttributes }
  ) {
    const conversation = getConversationById(_state)(
      conversationId,
      'conversation'
    );
    if (conversation) {
      conversation.custom_attributes = customAttributes || {};
    }
  },

  [types.CHANGE_CONVERSATION_STATUS](
    _state,
    { conversationId, status, snoozedUntil, conversationType = 'conversation' }
  ) {
    const conversation =
      getters.getConversationById(_state)(conversationId, conversationType) ||
      {};
    conversation.snoozed_until = snoozedUntil;
    conversation.status = status;

    if (conversationType !== 'conversation') return;

    _state.allConversations
      .filter(isCommunicationThread)
      .flatMap(chat => chat.channels || [])
      .filter(
        channel => String(channel.conversation_id) === String(conversationId)
      )
      .forEach(channel => {
        channel.status = status;
      });
  },

  [types.MUTE_CONVERSATION](_state) {
    const [chat] = getSelectedChatConversation(_state);
    chat.muted = true;
  },

  [types.UNMUTE_CONVERSATION](_state) {
    const [chat] = getSelectedChatConversation(_state);
    chat.muted = false;
  },

  [types.ADD_CONVERSATION_ATTACHMENTS](_state, message) {
    const ordinaryChat = Array.isArray(_state?.allConversations)
      ? getConversationById(_state)(message?.conversation_id, 'conversation')
      : null;
    const storedOrdinaryMessage = ordinaryChat?.messages?.find(item =>
      sameMessageIdentity(item, message)
    );
    let storedDeletedMessage = isDeletedMessage(storedOrdinaryMessage)
      ? storedOrdinaryMessage
      : null;
    if (!storedDeletedMessage) {
      (_state.allConversations || []).forEach(chat => {
        if (
          storedDeletedMessage ||
          !isCommunicationThread(chat) ||
          !isMessageInCommunicationThread(chat, message)
        ) {
          return;
        }
        const match = (chat.messages || []).find(item =>
          sameMessageIdentity(item, message)
        );
        if (isDeletedMessage(match)) {
          storedDeletedMessage = match;
        }
      });
    }
    if (isDeletedMessage(message) || storedDeletedMessage) {
      deleteAttachmentsForMessageAcrossChats(
        _state,
        storedDeletedMessage || message
      );
      return;
    }

    const effectiveMessage = storedOrdinaryMessage || message;
    addAttachmentsForChat(
      _state,
      message.conversation_id,
      effectiveMessage,
      'conversation'
    );
  },

  [types.DELETE_CONVERSATION_ATTACHMENTS](_state, message) {
    if (
      !isDeletedMessage(message) &&
      !PROVIDER_CONFIRMED_STATUSES.includes(message?.status)
    ) {
      return;
    }

    deleteAttachmentsForMessageAcrossChats(_state, message);
  },

  [types.ADD_MESSAGE](_state, message) {
    recordInFlightReconcileEvent({ type: 'message', payload: message }, _state);
    const { conversation_id: conversationId } = message;
    const { selectedChatId } = _state;
    const chat = getConversationById(_state)(conversationId, 'conversation');
    if (!chat) return;

    chat.messages ||= [];
    const {
      inserted,
      matchedExisting: matchedPendingMessage,
      resolvedMessage,
    } = upsertChatMessage(chat, message);
    if (isDeletedMessage(resolvedMessage)) {
      deleteAttachmentsForMessageAcrossChats(_state, resolvedMessage);
    }
    updateDirectionalMessageTimestamp(chat, resolvedMessage);
    if (inserted) {
      const { conversation: { unread_count: unreadCount = 0 } = {} } = message;
      chat.unread_count = unreadCount;
      if (
        String(selectedChatId) === String(conversationId) &&
        _state.selectedChatType !== 'communication_thread'
      ) {
        emitter.emit(BUS_EVENTS.SCROLL_TO_MESSAGE);
      }
    }
    syncConversationLastReaction(chat, resolvedMessage);
    updateLastNonActivityMessage(chat, resolvedMessage, matchedPendingMessage, {
      fromRealtimeOrSend: true,
    });
    updateLastActivityTimestamp(chat, resolvedMessage);
    chat.messages.sort(sortMessagesByTimeline);
    chat.timestamp = Math.max(
      normalizedTimelineTimestamp(chat.timestamp),
      messageTimestamp(resolvedMessage)
    );
  },

  [types.ADD_MESSAGE_TO_CHAT](_state, { chatId, message }) {
    if (blockedDeletionIds(_state).has(String(message.conversation_id))) return;
    const chat = getConversationById(_state)(chatId, 'communication_thread');
    if (!chat) return;
    if (
      requiresDeletionAuthority(_state, {
        id: chatId,
        is_communication_thread: true,
        conversation_id: message.conversation_id,
      })
    )
      return;
    if (!isMessageInCommunicationThread(chat, message)) return;

    chat.messages ||= [];
    const { matchedExisting: matchedPendingMessage, resolvedMessage } =
      upsertChatMessage(chat, message, { mergeSamePersistedId: true });
    updateDirectionalMessageTimestamp(chat, resolvedMessage);

    syncCommunicationThreadLastReaction(chat, resolvedMessage);
    updateLastNonActivityMessage(chat, resolvedMessage, matchedPendingMessage, {
      fromRealtimeOrSend: true,
    });
    updateLastActivityTimestamp(chat, resolvedMessage);
    chat.messages.sort(sortMessagesByTimeline);
    chat.timestamp = Math.max(
      normalizedTimelineTimestamp(chat.timestamp),
      messageTimestamp(resolvedMessage)
    );

    let channel =
      message.conversation_id !== undefined && message.conversation_id !== null
        ? (chat.channels || []).find(
            item =>
              String(item.conversation_id) === String(message.conversation_id)
          )
        : null;
    if (!channel && chat.is_communication_thread && message.inbox_id) {
      channel = (chat.channels || []).find(
        item => String(item.inbox_id) === String(message.inbox_id)
      );
      if (channel && !channel.conversation_id && message.conversation_id) {
        channel.conversation_id = message.conversation_id;
        channel.contact_inbox_id ||= message.contact_inbox_id;
        channel.channel_key = `conversation:${message.conversation_id}`;
        chat.conversation_ids ||= [];
        if (
          !chat.conversation_ids.some(
            conversationId =>
              String(conversationId) === String(message.conversation_id)
          )
        ) {
          chat.conversation_ids.push(message.conversation_id);
        }
      }
    }
    if (!channel && chat.is_communication_thread) {
      channel = buildCommunicationChannelFromMessage(message);
      if (channel) {
        chat.channels ||= [];
        chat.channels.push(channel);
        chat.conversation_ids ||= [];
        if (
          !chat.conversation_ids.some(
            conversationId =>
              String(conversationId) === String(channel.conversation_id)
          )
        ) {
          chat.conversation_ids.push(channel.conversation_id);
        }
      }
    }
    if (channel) {
      channel.last_activity_at = Math.max(
        normalizedTimelineTimestamp(channel.last_activity_at),
        messageTimestamp(message)
      );
      if (message.message_type === MESSAGE_TYPE.INCOMING) {
        channel.can_reply = true;
        channel.can_send_text = true;
        channel.can_send_attachments = true;
        channel.reply_window_open = true;
        channel.disabled = false;
        channel.disabled_reason = null;
      }
    }
    if (isDeletedMessage(resolvedMessage)) {
      deleteAttachmentsForMessageAcrossChats(_state, resolvedMessage, chatId);
    } else {
      addAttachmentsForChat(
        _state,
        chatId,
        resolvedMessage,
        'communication_thread'
      );
    }
    refreshCommunicationThreadReplyState(chat);

    if (
      String(_state.selectedChatId) === String(chatId) &&
      _state.selectedChatType === 'communication_thread'
    ) {
      emitter.emit(BUS_EVENTS.SCROLL_TO_MESSAGE);
    }
  },

  [types.ADD_CONVERSATION](_state, conversation) {
    conversation = projectDeletedConversation(
      conversation,
      blockedDeletionIds(_state)
    );
    if (!conversation) return;
    const exists = _state.allConversations.some(
      existingConversation =>
        conversationIdMatches(existingConversation, conversation.id) &&
        sameConversationType(existingConversation, conversation)
    );
    if (!exists) {
      _state.allConversations.push(conversation);
    }
    applyDeletionProjection(_state);
  },

  [types.DELETE_CONVERSATION](_state, conversationId) {
    _state.allConversations = _state.allConversations.filter(
      conversation =>
        !conversationIdMatches(conversation, conversationId) ||
        isCommunicationThread(conversation)
    );
  },

  [types.DELETE_COMMUNICATION_THREAD_CONVERSATIONS](
    _state,
    { threadId, conversationIds }
  ) {
    const deletedIdSet = new Set(
      (conversationIds || []).map(conversationId => String(conversationId))
    );
    if (!deletedIdSet.size) return;

    let removedSelectedThread = false;
    _state.allConversations = _state.allConversations
      .map(conversation => {
        if (
          !conversationIdMatches(conversation, threadId) ||
          !isCommunicationThread(conversation)
        ) {
          return conversation;
        }

        const channels = (conversation.channels || []).filter(
          channel => !deletedIdSet.has(String(channel.conversation_id))
        );
        if (!channels.length) {
          removedSelectedThread =
            removedSelectedThread ||
            (String(_state.selectedChatId) === String(threadId) &&
              _state.selectedChatType === 'communication_thread');
          return null;
        }

        const shouldClearLastReaction = deletedIdSet.has(
          String(conversation.last_reaction?.conversation_display_id)
        );
        const shouldClearSnakeLastMessage = deletedIdSet.has(
          String(conversation.last_non_activity_message?.conversation_id)
        );
        const shouldClearCamelLastMessage = deletedIdSet.has(
          String(conversation.lastNonActivityMessage?.conversation_id)
        );
        const updatedConversation = {
          ...conversation,
          channels,
          ...(shouldClearLastReaction ? { last_reaction: null } : {}),
          ...(shouldClearSnakeLastMessage
            ? { last_non_activity_message: null }
            : {}),
          ...(hasOwnKey(conversation, 'lastNonActivityMessage') &&
          (shouldClearCamelLastMessage || shouldClearSnakeLastMessage)
            ? { lastNonActivityMessage: null }
            : {}),
          conversation_ids: (conversation.conversation_ids || []).filter(
            conversationId => !deletedIdSet.has(String(conversationId))
          ),
          messages: (conversation.messages || []).filter(
            message => !deletedIdSet.has(String(message.conversation_id))
          ),
        };
        refreshCommunicationThreadReplyState(updatedConversation);
        return updatedConversation;
      })
      .filter(Boolean);

    if (removedSelectedThread) {
      _state.selectedChatId = null;
      _state.selectedChatType = null;
    }
  },

  [types.UPDATE_CONVERSATION](_state, conversation) {
    if (
      !isCommunicationThread(conversation) &&
      blockedDeletionIds(_state).has(String(conversation.id))
    )
      return;
    const { allConversations } = _state;
    const index = findConversationIndexByIdAndType(_state, conversation);

    if (index > -1) {
      const selectedConversation = allConversations[index];

      // ignore out of order events
      if (conversation.updated_at < selectedConversation.updated_at) {
        return;
      }

      const { messages, ...updates } = conversation;
      const normalizedUpdates = communicationThreadUpdatesWithRealtimeChannel(
        selectedConversation,
        updates
      );
      const nextConversation = {
        ...selectedConversation,
        ...normalizedUpdates,
      };
      if (
        typeof normalizedUpdates.awaiting_reply !== 'boolean' &&
        normalizedUpdates.captain_handoff_applied_at !== undefined &&
        normalizedUpdates.captain_handoff_applied_at !==
          selectedConversation.captain_handoff_applied_at
      ) {
        delete nextConversation.awaiting_reply;
      }
      reconcileUpdatedLastNonActivityMessage(
        nextConversation,
        selectedConversation,
        normalizedUpdates,
        updates
      );
      allConversations[index] = nextConversation;
      refreshCommunicationThreadReplyState(allConversations[index]);
    } else {
      const hasSameIdDifferentType = allConversations.some(
        existingConversation =>
          conversationIdMatches(existingConversation, conversation.id) &&
          !sameConversationType(existingConversation, conversation)
      );
      if (hasSameIdDifferentType) return;

      if (
        isCommunicationThread(conversation) &&
        !conversation.meta &&
        !conversation.channels
      ) {
        return;
      }

      const { conversationType } = _state.conversationFilters || {};
      const { MENTION, PARTICIPATING } = wootConstants.CONVERSATION_TYPE;
      if (![MENTION, PARTICIPATING].includes(conversationType)) {
        _state.allConversations.push(conversation);
      }
    }
    applyDeletionProjection(_state);
  },

  [types.SET_LIST_LOADING_STATUS](_state) {
    _state.listLoadingStatus = true;
    _state.listLoadingError = false;
  },

  [types.CLEAR_LIST_LOADING_STATUS](_state, { error = false } = {}) {
    _state.listLoadingStatus = false;
    _state.listLoadingError = error;
  },

  [types.UPDATE_MESSAGE_UNREAD_COUNT](_state, payload) {
    const {
      id,
      lastSeen,
      unreadCount = 0,
      conversationType = 'conversation',
      channels = [],
    } = payload || {};
    recordInFlightReconcileEvent({ type: 'unread_update', payload }, _state);
    const chat = getConversationById(_state)(id, conversationType);
    if (chat) {
      chat.agent_last_seen_at = lastSeen;
      chat.unread_count = unreadCount;
      if (Array.isArray(chat.channels) && channels.length) {
        chat.channels = chat.channels.map(channel => {
          const updatedChannel = channels.find(
            item =>
              String(item.conversation_id) === String(channel.conversation_id)
          );
          return updatedChannel ? { ...channel, ...updatedChannel } : channel;
        });
      }
    }
  },
  [types.SET_CONVERSATION_SIDEBAR_UNREAD_COUNTS](_state, counts) {
    _state.sidebarUnreadCounts = {
      all: Number(counts?.all || 0),
      statuses: counts?.statuses || {},
      inboxes: counts?.inboxes || {},
      teams: counts?.teams || {},
      labels: counts?.labels || {},
      pipelines: counts?.pipelines || {},
      stages: counts?.stages || {},
      appointment_statuses: counts?.appointment_statuses || {},
    };
  },
  [types.CHANGE_CHAT_STATUS_FILTER](_state, data) {
    _state.chatStatusFilter = data;
  },

  [types.CHANGE_CHAT_SORT_FILTER](_state, data) {
    _state.chatSortFilter = data;
  },

  // Update assignee on action cable message
  [types.UPDATE_ASSIGNEE](_state, payload) {
    const chat = getConversationById(_state)(payload.id, 'conversation');
    if (chat) {
      chat.meta.assignee = payload.assignee;
    }
  },

  [types.UPDATE_CONVERSATION_CONTACT](_state, { conversationId, ...payload }) {
    const chat = getConversationById(_state)(conversationId, 'conversation');
    if (chat) {
      chat.meta.sender = payload;
    }
  },

  [types.UPDATE_CONTACT_IN_CONVERSATIONS](_state, contact) {
    if (!contact?.id) return;

    _state.allConversations.forEach(chat => {
      if (String(chat?.meta?.sender?.id) !== String(contact.id)) return;

      chat.meta.sender = {
        ...chat.meta.sender,
        ...contact,
      };
    });
  },

  [types.UPDATE_CONVERSATION_CALL_STATUS](
    _state,
    { conversationId, callSid, callStatus }
  ) {
    const chat = getConversationById(_state)(conversationId, 'conversation');
    if (!chat) return;

    const currentCallRef =
      chat.additional_attributes?.telephony_call_ref ||
      chat.additional_attributes?.fonoster_call_ref;
    if (
      currentCallRef &&
      callSid &&
      String(currentCallRef) !== String(callSid)
    ) {
      return;
    }

    chat.additional_attributes = {
      ...chat.additional_attributes,
      call_status: callStatus,
    };
  },

  [types.UPDATE_MESSAGE_CALL_STATUS](
    _state,
    { conversationId, callSid, callStatus, callData }
  ) {
    const chat = getConversationById(_state)(conversationId, 'conversation');
    if (!chat) return;

    const voiceCalls = (chat.messages || []).filter(
      message => message.content_type === CONTENT_TYPES.VOICE_CALL
    );
    const lastCall = callSid
      ? voiceCalls.findLast(message => {
          const data = message.content_attributes?.data || {};
          return (
            String(data.call_sid || data.callSid || '') === String(callSid) ||
            String(message.source_id || '') === `voice_call:${callSid}`
          );
        })
      : voiceCalls.at(-1);

    if (!lastCall) return;

    lastCall.content_attributes ??= {};
    const incomingData =
      callData && typeof callData === 'object' ? callData : {};
    lastCall.content_attributes.data = {
      ...lastCall.content_attributes.data,
      ...incomingData,
      status: callStatus,
    };
  },

  [types.SET_ACTIVE_INBOX](_state, inboxId) {
    _state.currentInbox = inboxId ? parseInt(inboxId, 10) : null;
  },

  [types.SET_CONVERSATION_CAN_REPLY](_state, { conversationId, canReply }) {
    const chat = getConversationById(_state)(conversationId, 'conversation');
    if (chat) {
      chat.can_reply = canReply;
    }
  },

  [types.CLEAR_CONTACT_CONVERSATIONS](_state, contactId) {
    const chats = _state.allConversations.filter(
      c => c.meta.sender.id !== contactId
    );
    _state.allConversations = chats;
  },

  [types.SET_CONVERSATION_FILTERS](_state, data) {
    _state.appliedFilters = data;
  },

  [types.CLEAR_CONVERSATION_FILTERS](_state) {
    _state.appliedFilters = [];
  },

  [types.SET_LAST_MESSAGE_ID_IN_SYNC_CONVERSATION](
    _state,
    { conversationId, conversationType, messageId }
  ) {
    _state.syncConversationsMessages[
      conversationSyncKey(conversationId, conversationType)
    ] = messageId;
  },

  [types.SET_CONTEXT_MENU_CHAT_ID](_state, payload) {
    const hasPayloadObject = payload && typeof payload === 'object';
    _state.contextMenuChatId = hasPayloadObject ? payload.id : payload;
    _state.contextMenuChatType = hasPayloadObject
      ? payload.conversationType || null
      : null;
  },

  [types.SET_CHAT_LIST_FILTERS](_state, data) {
    _state.conversationFilters = data;
  },
  [types.UPDATE_CHAT_LIST_FILTERS](_state, data) {
    _state.conversationFilters = { ..._state.conversationFilters, ...data };
  },
  [types.SET_INBOX_CAPTAIN_ASSISTANT](_state, data) {
    _state.copilotAssistant = data.assistant;
  },
};

export default {
  state,
  getters,
  actions,
  mutations,
};

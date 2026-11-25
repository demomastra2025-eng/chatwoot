<script setup>
import { computed, reactive } from 'vue';
import { useI18n } from 'vue-i18n';
import Message from './Message.vue';
import { MESSAGE_TYPES } from './constants.js';
import { useCamelCase } from 'dashboard/composables/useTransformKeys';
import { useMapGetter } from 'dashboard/composables/store.js';
import MessageApi from 'dashboard/api/inbox/message.js';
import {
  getCommunicationChannelLabel,
  isCommunicationThread,
} from 'dashboard/helper/communicationThreadHelper';
import {
  CHANNEL_ICON_NEUTRAL_CLASS,
  getInboxIconByType,
} from 'dashboard/helper/inbox';
import {
  formatMessageDateDivider,
  messageDateKey,
} from './messageDateDivider.js';
import { isAutomationTouchMessage } from './helpers/messageProvenance';
import {
  deduplicateThreadActivityMessages,
  isUsefulTimelineMessage,
} from './timelineMessageVisibility';

/**
 * Props definition for the component
 * @typedef {Object} Props
 * @property {Array} readMessages - Array of read messages
 * @property {Array} unReadMessages - Array of unread messages
 * @property {Number} currentUserId - ID of the current user
 * @property {Boolean} isAnEmailChannel - Whether this is an email channel
 * @property {Object} inboxSupportsReplyTo - Inbox reply support configuration
 * @property {Array} messages - Array of all messages [These are not in camelcase]
 * @property {Array} unreadMessageIds - IDs of messages counted as unread
 */
const props = defineProps({
  currentUserId: {
    type: Number,
    required: true,
  },
  firstUnreadId: {
    type: [Number, String],
    default: null,
  },
  isAnEmailChannel: {
    type: Boolean,
    default: false,
  },
  inboxSupportsReplyTo: {
    type: Object,
    default: () => ({ incoming: false, outgoing: false }),
  },
  messages: {
    type: Array,
    default: () => [],
  },
  unreadMessageIds: {
    type: Array,
    default: () => [],
  },
});

const emit = defineEmits(['retry']);
const { t, locale } = useI18n();

const isHiddenDuplicateMessage = message => {
  const data = message.contentAttributes?.data || {};
  return data.hidden === true && Boolean(data.duplicateOf);
};

const currentChat = useMapGetter('getSelectedChat');

const isCommunicationThreadContext = computed(() =>
  isCommunicationThread(currentChat.value)
);

const camelCaseMessageCache = new WeakMap();

const toCamelCaseMessage = rawMessage => {
  if (!rawMessage || typeof rawMessage !== 'object') return rawMessage;
  const contentAttrs = rawMessage.content_attributes;
  const contentAttrsData = contentAttrs?.data;
  const contentAttrsStatus = contentAttrsData?.status;
  const contentAttrsTranslations = contentAttrs?.translations;
  const sourceId = rawMessage.source_id;
  const attachmentsLen = Array.isArray(rawMessage.attachments)
    ? rawMessage.attachments.length
    : 0;

  const cached = camelCaseMessageCache.get(rawMessage);
  if (
    cached &&
    cached.status === rawMessage.status &&
    cached.sourceId === sourceId &&
    cached.content === rawMessage.content &&
    cached.updatedAt === rawMessage.updated_at &&
    cached.contentAttrs === contentAttrs &&
    cached.contentAttrsData === contentAttrsData &&
    cached.contentAttrsStatus === contentAttrsStatus &&
    cached.contentAttrsTranslations === contentAttrsTranslations &&
    cached.attachmentsLen === attachmentsLen
  ) {
    return cached.transformed;
  }

  const transformed = useCamelCase(rawMessage, {
    deep: true,
    stopPaths: ['content_attributes.translations'],
  });
  camelCaseMessageCache.set(rawMessage, {
    transformed,
    status: rawMessage.status,
    sourceId,
    content: rawMessage.content,
    updatedAt: rawMessage.updated_at,
    contentAttrs,
    contentAttrsData,
    contentAttrsStatus,
    contentAttrsTranslations,
    attachmentsLen,
  });
  return transformed;
};

const allMessages = computed(() => {
  const visibleMessages = (props.messages || [])
    .map(toCamelCaseMessage)
    .filter(
      message =>
        !isHiddenDuplicateMessage(message) && isUsefulTimelineMessage(message)
    );

  return isCommunicationThreadContext.value
    ? deduplicateThreadActivityMessages(visibleMessages)
    : visibleMessages;
});

const messagesByIdMap = computed(() => {
  const map = new Map();
  (props.messages || []).forEach(msg => {
    if (msg?.id !== undefined) map.set(msg.id, toCamelCaseMessage(msg));
  });
  (currentChat.value?.messages || []).forEach(msg => {
    if (msg?.id !== undefined && !map.has(msg.id)) {
      map.set(msg.id, toCamelCaseMessage(msg));
    }
  });
  return map;
});

const shouldShowDateDivider = (message, index, messages) => {
  const currentDateKey = messageDateKey(message?.createdAt);
  if (!currentDateKey) return false;

  const previousMessage = messages[index - 1];
  return (
    !previousMessage ||
    messageDateKey(previousMessage.createdAt) !== currentDateKey
  );
};

const dateDividerLabelForMessage = message =>
  formatMessageDateDivider(message?.createdAt, { t, locale });

const dateTimeForMessage = message => messageDateKey(message?.createdAt);

const unreadMessageIdSet = computed(
  () => new Set(props.unreadMessageIds.map(id => String(id)))
);

const communicationChannels = computed(() =>
  Array.isArray(currentChat.value?.channels) ? currentChat.value.channels : []
);

const channelForMessage = message => {
  return communicationChannels.value.find(
    channel =>
      String(channel.conversation_id) === String(message?.conversationId)
  );
};

const withoutNeutralChannelColor = iconName =>
  iconName?.replace(CHANNEL_ICON_NEUTRAL_CLASS, '').trim() || '';

const channelIconForMessage = message => {
  const channel = channelForMessage(message);
  if (!channel?.channel) return '';
  return withoutNeutralChannelColor(
    getInboxIconByType(channel.channel, channel.medium, 'line')
  );
};

const channelLabelForMessage = message => {
  return getCommunicationChannelLabel(channelForMessage(message));
};

const channelDividerIdentity = message => {
  const channel = channelForMessage(message);
  return String(
    channel?.inbox_id ??
      channelLabelForMessage(message) ??
      message?.conversationId ??
      ''
  );
};

const previousNonActivityMessage = (index, messages) => {
  for (let cursor = index - 1; cursor >= 0; cursor -= 1) {
    const candidate = messages[cursor];
    if (candidate?.messageType !== MESSAGE_TYPES.ACTIVITY) {
      return candidate;
    }
  }
  return null;
};

const shouldShowChannelDivider = (message, index, messages) => {
  if (!isCommunicationThreadContext.value) return false;
  if (message?.messageType === MESSAGE_TYPES.ACTIVITY) return false;

  const channelLabel = channelLabelForMessage(message);
  if (!channelLabel) return false;

  const previousMessage = previousNonActivityMessage(index, messages);
  return (
    !previousMessage ||
    channelDividerIdentity(previousMessage) !== channelDividerIdentity(message)
  );
};

// Cache for fetched reply messages to avoid duplicate API calls
const fetchedReplyMessages = reactive(new Map());
const inFlightReplyMessages = new Set();

/**
 * Fetches a specific message from the API by trying to get messages around it
 * @param {number} messageId - The ID of the message to fetch
 * @param {number} conversationId - The ID of the conversation
 * @returns {Promise<Object|null>} - The fetched message or null if not found/error
 */
const fetchReplyMessage = async (messageId, conversationId) => {
  // Return cached result if already fetched
  if (fetchedReplyMessages.has(messageId)) {
    return fetchedReplyMessages.get(messageId);
  }
  const requestKey = `${conversationId}:${messageId}`;
  if (inFlightReplyMessages.has(requestKey)) {
    return null;
  }
  inFlightReplyMessages.add(requestKey);

  try {
    const response = await MessageApi.getPreviousMessages({
      conversationId,
      before: messageId + 100,
      after: messageId - 100,
    });

    const messages = response.data?.payload || [];
    const targetMessage = messages.find(msg => msg.id === messageId);

    if (targetMessage) {
      const camelCaseMessage = toCamelCaseMessage(targetMessage);
      fetchedReplyMessages.set(messageId, camelCaseMessage);
      return camelCaseMessage;
    }

    // Cache null result to avoid repeated API calls
    fetchedReplyMessages.set(messageId, null);
    return null;
  } catch (error) {
    fetchedReplyMessages.set(messageId, null);
    return null;
  } finally {
    inFlightReplyMessages.delete(requestKey);
  }
};

const getGroupSenderKey = message => {
  const groupSender =
    message?.contentAttributes?.groupSender ||
    message?.contentAttributes?.group_sender ||
    message?.content_attributes?.group_sender ||
    null;
  if (!groupSender || typeof groupSender !== 'object') return null;

  return (
    groupSender.id ||
    groupSender.username ||
    groupSender.phoneNumber ||
    groupSender.phone_number ||
    groupSender.name ||
    null
  );
};

/**
 * Determines if a message should be grouped with the next message
 * @param {Number} index - Index of the current message
 * @param {Array} searchList - Array of messages to check
 * @returns {Boolean} - Whether the message should be grouped with next
 */
const shouldGroupWithNext = (index, searchList) => {
  if (index === searchList.length - 1) return false;

  const current = searchList[index];
  const next = searchList[index + 1];

  if (next.status === 'failed') return false;

  const hasSameAutomationProvenance =
    isAutomationTouchMessage(current.additionalAttributes) ===
    isAutomationTouchMessage(next.additionalAttributes);
  if (!hasSameAutomationProvenance) return false;

  const nextSenderId = next.senderId ?? next.sender?.id;
  const currentSenderId = current.senderId ?? current.sender?.id;
  const hasSameSender = nextSenderId === currentSenderId;
  const hasSameGroupSender =
    getGroupSenderKey(current) === getGroupSenderKey(next);

  const nextMessageType = next.messageType;
  const currentMessageType = current.messageType;

  const areBothTemplates =
    nextMessageType === MESSAGE_TYPES.TEMPLATE &&
    currentMessageType === MESSAGE_TYPES.TEMPLATE;

  if (!hasSameSender || !hasSameGroupSender || areBothTemplates) return false;

  if (currentMessageType !== nextMessageType) return false;
  if (current.conversationId !== next.conversationId) return false;

  // Check if messages are in the same minute by rounding down to nearest minute
  return Math.floor(next.createdAt / 60) === Math.floor(current.createdAt / 60);
};

/**
 * Gets the message that was replied to
 * @param {Object} parentMessage - The message containing the reply reference
 * @returns {Object|null} - The message being replied to, or null if not found
 */
const getInReplyToMessage = parentMessage => {
  if (!parentMessage) return null;

  const inReplyToMessageId =
    parentMessage.contentAttributes?.inReplyTo ??
    parentMessage.content_attributes?.in_reply_to;

  if (!inReplyToMessageId) return null;

  // Lookup in O(1) memoized map (covers props.messages and currentChat.value.messages)
  let replyMessage = messagesByIdMap.value.get(inReplyToMessageId) || null;

  // Then check fetch cache
  if (!replyMessage && fetchedReplyMessages.has(inReplyToMessageId)) {
    replyMessage = fetchedReplyMessages.get(inReplyToMessageId);
  }

  // If still not found and we have conversation context, fetch it
  const replyConversationId =
    parentMessage.conversationId || currentChat.value?.id;
  if (!replyMessage && replyConversationId) {
    fetchReplyMessage(inReplyToMessageId, replyConversationId);
    return null; // Let UI handle loading state
  }

  return replyMessage;
};

const messageReadStateClass = message =>
  unreadMessageIdSet.value.has(String(message.id))
    ? 'message--unread'
    : 'message--read';
</script>

<template>
  <ul class="px-4 bg-n-surface-1">
    <slot name="beforeAll" />
    <template v-for="(message, index) in allMessages" :key="message.id">
      <li
        v-if="shouldShowDateDivider(message, index, allMessages)"
        class="my-4 flex items-center gap-3"
      >
        <span class="h-px flex-1 bg-n-weak" />
        <time
          :datetime="dateTimeForMessage(message)"
          class="shrink-0 px-2 text-xs font-medium text-n-slate-11"
        >
          {{ dateDividerLabelForMessage(message) }}
        </time>
        <span class="h-px flex-1 bg-n-weak" />
      </li>
      <slot
        v-if="firstUnreadId && message.id === firstUnreadId"
        name="unreadBadge"
      />
      <li
        v-if="shouldShowChannelDivider(message, index, allMessages)"
        class="my-3 flex justify-center"
      >
        <span
          class="inline-flex items-center gap-1.5 rounded-full border border-n-weak px-2.5 py-1 text-xs font-medium text-n-slate-11"
        >
          <span
            v-if="channelIconForMessage(message)"
            :class="channelIconForMessage(message)"
            class="size-3.5 shrink-0"
          />
          {{ channelLabelForMessage(message) }}
        </span>
      </li>
      <Message
        v-bind="message"
        :class="messageReadStateClass(message)"
        :is-email-inbox="isAnEmailChannel"
        :in-reply-to="getInReplyToMessage(message)"
        :group-with-next="shouldGroupWithNext(index, allMessages)"
        :inbox-supports-reply-to="inboxSupportsReplyTo"
        :current-user-id="currentUserId"
        data-clarity-mask="True"
        @retry="emit('retry', message)"
      />
    </template>
    <slot name="after" />
  </ul>
</template>

import { isNonDisplayableVoiceIdentity } from './phoneDialNumber';
import { MESSAGE_STATUS, MESSAGE_TYPE } from 'shared/constants/messages';
import { timestampInSeconds } from './timestampHelper';

export const THREAD_CAPABLE_CONVERSATION_ROUTES = [
  'label_conversations',
  'conversations_through_label',
  'team_conversations',
  'conversations_through_team',
  'folder_conversations',
  'conversations_through_folders',
];

export const isCommunicationThread = chat => {
  return Boolean(
    chat?.is_communication_thread || chat?.communication_thread_id
  );
};

// Thread display id attached by the notifications API (raw or camelCased) when
// the notified conversation belongs to a communication thread.
export const getNotificationCommunicationThreadId = notification =>
  notification?.communicationThreadId ||
  notification?.communication_thread_id ||
  notification?.primaryActor?.communicationThreadId ||
  notification?.primary_actor?.communication_thread_id;

export const matchesCommunicationThreadMode = (
  conversation,
  communicationThreadMode = false
) => isCommunicationThread(conversation) === Boolean(communicationThreadMode);

export const filterConversationsByCommunicationThreadMode = (
  conversations = [],
  communicationThreadMode = false
) => {
  const conversationList = Array.isArray(conversations) ? conversations : [];

  return conversationList.filter(conversation =>
    matchesCommunicationThreadMode(conversation, communicationThreadMode)
  );
};

const sortByNewestMessage = (firstMessage, secondMessage) => {
  const createdAtDifference =
    (timestampInSeconds(secondMessage?.created_at) ?? 0) -
    (timestampInSeconds(firstMessage?.created_at) ?? 0);
  if (createdAtDifference !== 0) return createdAtDifference;

  return Number(secondMessage?.id || 0) - Number(firstMessage?.id || 0);
};

const sortByNewestChannelActivity = (firstChannel, secondChannel) => {
  const activityDifference =
    (timestampInSeconds(secondChannel?.last_activity_at) ?? 0) -
    (timestampInSeconds(firstChannel?.last_activity_at) ?? 0);
  if (activityDifference !== 0) return activityDifference;

  return (
    Number(secondChannel?.conversation_id || 0) -
    Number(firstChannel?.conversation_id || 0)
  );
};

export const isCommunicationVoiceChannel = channel =>
  channel?.channel === 'Channel::Voice';

export const COMMUNICATION_CHANNEL_ACTIONS = {
  MESSAGE: 'message',
  CALL: 'call',
};

const ACTION_KEY_SEPARATOR = ':action:';

const splitCommunicationChannelActionKey = identifier => {
  const value = String(identifier || '');
  const [baseKey, action] = value.split(ACTION_KEY_SEPARATOR);

  return {
    baseKey,
    action: action || null,
  };
};

const communicationChannelBaseKey = channel => {
  if (channel?.message_channel_key) return channel.message_channel_key;
  if (channel?.channel_key) {
    return splitCommunicationChannelActionKey(channel.channel_key).baseKey;
  }
  if (channel?.conversation_id) {
    return `conversation:${channel.conversation_id}`;
  }
  if (channel?.inbox_id) return `inbox:${channel.inbox_id}`;
  return null;
};

const communicationChannelAction = channel => {
  if (channel?.communication_action) return channel.communication_action;
  if (channel?.channel_key) {
    const { action } = splitCommunicationChannelActionKey(channel.channel_key);
    if (action) return action;
  }
  return COMMUNICATION_CHANNEL_ACTIONS.MESSAGE;
};

const communicationChannelActionKey = (
  channel,
  action = COMMUNICATION_CHANNEL_ACTIONS.MESSAGE
) => {
  const baseKey = communicationChannelBaseKey(channel);
  if (!baseKey) return null;

  if (action === COMMUNICATION_CHANNEL_ACTIONS.CALL) {
    return `${baseKey}${ACTION_KEY_SEPARATOR}${action}`;
  }

  return baseKey;
};

export const isCommunicationWhatsappCallChannel = channel =>
  channel?.channel === 'Channel::Whatsapp' &&
  communicationChannelAction(channel) === COMMUNICATION_CHANNEL_ACTIONS.CALL;

export const isCommunicationTelegramPersonalCallChannel = channel =>
  channel?.channel === 'Channel::TelegramPersonal' &&
  communicationChannelAction(channel) === COMMUNICATION_CHANNEL_ACTIONS.CALL;

export const isCommunicationMessengerCallChannel = channel =>
  isCommunicationWhatsappCallChannel(channel) ||
  isCommunicationTelegramPersonalCallChannel(channel);

export const isCommunicationCallChannel = channel =>
  isCommunicationVoiceChannel(channel) ||
  isCommunicationMessengerCallChannel(channel);

const isCommunicationMessengerCallAvailable = channel =>
  ['Channel::Whatsapp', 'Channel::TelegramPersonal'].includes(
    channel?.channel
  ) &&
  channel?.can_call === true &&
  channel?.conversation_id &&
  channel?.disabled !== true;

const isCommunicationMessageActionable = channel =>
  Boolean(
    channel?.can_reply || channel?.can_send_text || channel?.requires_template
  );

export const isLinkedCommunicationChannel = channel =>
  channel?.conversation_id !== undefined && channel?.conversation_id !== null;

export const isCommunicationChannelReplyable = channel => {
  if (
    channel?.reauthorization_required === true ||
    channel?.disabled_reason === 'reauthorization_required'
  ) {
    return false;
  }

  const canCall =
    (isCommunicationVoiceChannel(channel) ||
      isCommunicationMessengerCallAvailable(channel) ||
      isCommunicationCallChannel(channel)) &&
    channel?.disabled !== true;

  return Boolean(
    channel?.can_reply ||
      channel?.can_send_text ||
      channel?.requires_template ||
      canCall
  );
};

// Keep every replyable channel plus every existing linked conversation inbox
// (even when its reply window is currently closed) so the switcher never drops
// the thread's own channel. Older closed duplicates in an inbox that already
// has a replyable linked conversation stay collapsed into that inbox.
const filterSelectableCommunicationChannels = channels => {
  const replyableLinkedInboxIds = new Set(
    channels
      .filter(
        channel =>
          isLinkedCommunicationChannel(channel) &&
          isCommunicationChannelReplyable(channel) &&
          channel?.inbox_id
      )
      .map(channel => String(channel.inbox_id))
  );
  const keptRestrictedLinkedInboxIds = new Set();

  return channels.filter(channel => {
    if (isCommunicationChannelReplyable(channel)) return true;
    if (!isLinkedCommunicationChannel(channel)) return false;

    const inboxKey = channel?.inbox_id ? String(channel.inbox_id) : null;
    if (inboxKey) {
      if (replyableLinkedInboxIds.has(inboxKey)) return false;
      if (keptRestrictedLinkedInboxIds.has(inboxKey)) return false;
      keptRestrictedLinkedInboxIds.add(inboxKey);
    }

    return true;
  });
};

const communicationChannelIdentity = channel => {
  return communicationChannelBaseKey(channel);
};

const isBetterCommunicationChannel = (candidate, current) => {
  if (!current) return true;

  const candidateScore = [
    isCommunicationChannelReplyable(candidate) ? 1 : 0,
    candidate?.can_send_text ? 1 : 0,
    candidate?.reply_window_open ? 1 : 0,
    timestampInSeconds(candidate?.last_activity_at) ?? 0,
    Number(candidate?.conversation_id || 0),
  ];
  const currentScore = [
    isCommunicationChannelReplyable(current) ? 1 : 0,
    current?.can_send_text ? 1 : 0,
    current?.reply_window_open ? 1 : 0,
    timestampInSeconds(current?.last_activity_at) ?? 0,
    Number(current?.conversation_id || 0),
  ];

  for (let index = 0; index < candidateScore.length; index += 1) {
    if (candidateScore[index] !== currentScore[index]) {
      return candidateScore[index] > currentScore[index];
    }
  }

  return false;
};

export const getUniqueCommunicationChannels = (channels = []) => {
  const channelByIdentity = new Map();
  const sourceChannels = Array.isArray(channels) ? channels : [];

  sourceChannels.filter(Boolean).forEach(channel => {
    const identity = communicationChannelIdentity(channel);
    if (!identity) return;

    const currentChannel = channelByIdentity.get(identity);
    if (isBetterCommunicationChannel(channel, currentChannel)) {
      channelByIdentity.set(identity, channel);
    }
  });

  return Array.from(channelByIdentity.values()).sort(
    sortByNewestChannelActivity
  );
};

export const getCommunicationReplyChannels = (
  channels = [],
  { includeRestricted = false } = {}
) => {
  const sourceChannels = Array.isArray(channels) ? channels : [];
  const select = includeRestricted
    ? filterSelectableCommunicationChannels
    : candidates => candidates.filter(isCommunicationChannelReplyable);
  if (sourceChannels.some(channel => channel?.communication_action)) {
    return select(sourceChannels);
  }

  return select(getUniqueCommunicationChannels(sourceChannels)).flatMap(
    channel => {
      if (isCommunicationVoiceChannel(channel)) return [channel];
      if (!isCommunicationMessengerCallAvailable(channel)) return [channel];

      const actionChannels = [];
      const baseKey = communicationChannelActionKey(channel);

      if (isCommunicationMessageActionable(channel)) {
        actionChannels.push({
          ...channel,
          communication_action: COMMUNICATION_CHANNEL_ACTIONS.MESSAGE,
          message_channel_key: baseKey,
          channel_key: baseKey,
        });
      }

      if (isCommunicationMessengerCallAvailable(channel)) {
        actionChannels.push({
          ...channel,
          communication_action: COMMUNICATION_CHANNEL_ACTIONS.CALL,
          message_channel_key: baseKey,
          channel_key: communicationChannelActionKey(
            channel,
            COMMUNICATION_CHANNEL_ACTIONS.CALL
          ),
          can_reply: true,
          can_send_text: false,
          can_send_attachments: false,
          requires_template: false,
          disabled: false,
          disabled_reason: null,
        });
      }

      return actionChannels;
    }
  );
};

const normalizeChannelStatus = status => String(status || '').trim();

const channelMatchesStatus = (channel, status) => {
  const normalizedStatus = normalizeChannelStatus(status);
  if (!normalizedStatus) return true;
  if (!channel?.status) return true;

  return normalizeChannelStatus(channel.status) === normalizedStatus;
};

const channelInboxLabel = inbox => inbox.name || `#${inbox.id}`;

const channelInboxDuplicateKey = inbox =>
  [
    inbox.channel_type || '',
    channelInboxLabel(inbox).trim().toLowerCase(),
  ].join(':');

const disambiguateDuplicateChannelInboxLabels = inboxes => {
  const labelCounts = inboxes.reduce((counts, inbox) => {
    const key = channelInboxDuplicateKey(inbox);
    counts.set(key, (counts.get(key) || 0) + 1);
    return counts;
  }, new Map());

  return inboxes.map(inbox => {
    const key = channelInboxDuplicateKey(inbox);
    if (labelCounts.get(key) <= 1) return inbox;

    return {
      ...inbox,
      display_name: `${channelInboxLabel(inbox)} #${inbox.id}`,
    };
  });
};

export const getCommunicationThreadChannelFilterInboxes = (inboxes = []) => {
  const inboxesById = new Map();
  const sourceInboxes = Array.isArray(inboxes) ? inboxes : [];

  sourceInboxes
    .filter(inbox => inbox?.id)
    .forEach(inbox => {
      const inboxId = Number(inbox.id);
      if (inboxesById.has(inboxId)) return;

      inboxesById.set(inboxId, {
        ...inbox,
        id: inboxId,
      });
    });

  const sortedInboxes = Array.from(inboxesById.values()).sort(
    (leftInbox, rightInbox) => {
      const nameComparison = (leftInbox.name || '').localeCompare(
        rightInbox.name || ''
      );
      if (nameComparison !== 0) return nameComparison;

      return Number(leftInbox.id || 0) - Number(rightInbox.id || 0);
    }
  );

  return disambiguateDuplicateChannelInboxLabels(sortedInboxes);
};

export const getCommunicationThreadChannelInboxes = (
  threads = [],
  activeStatus = null
) => {
  const inboxesById = new Map();
  const threadList = Array.isArray(threads) ? threads : [];

  threadList
    .filter(isCommunicationThread)
    .flatMap(thread =>
      getUniqueCommunicationChannels(
        (thread.channels || []).filter(channel =>
          channelMatchesStatus(channel, activeStatus)
        )
      )
    )
    .filter(channel => channel?.inbox_id)
    .forEach(channel => {
      const inboxId = Number(channel.inbox_id);
      if (inboxesById.has(inboxId)) return;

      inboxesById.set(inboxId, {
        id: inboxId,
        name: channel.inbox_name,
        channel_type: channel.channel,
        medium: channel.medium,
      });
    });

  const sortedInboxes = Array.from(inboxesById.values()).sort(
    (leftInbox, rightInbox) => {
      const nameComparison = (leftInbox.name || '').localeCompare(
        rightInbox.name || ''
      );
      if (nameComparison !== 0) return nameComparison;

      return Number(leftInbox.id || 0) - Number(rightInbox.id || 0);
    }
  );

  return disambiguateDuplicateChannelInboxLabels(sortedInboxes);
};

const isIncomingMessage = message => {
  return (
    message?.message_type === MESSAGE_TYPE.INCOMING ||
    message?.message_type === 'incoming'
  );
};

const isOutgoingMessage = message => {
  return (
    message?.message_type === MESSAGE_TYPE.OUTGOING ||
    message?.message_type === 'outgoing'
  );
};

const channelForMessage = (channels, message) => {
  const exactChannel = channels.find(
    channel =>
      String(channel.conversation_id) === String(message?.conversation_id)
  );
  if (exactChannel) return exactChannel;

  return channels.find(
    channel =>
      channel.inbox_id && String(channel.inbox_id) === String(message?.inbox_id)
  );
};

// The channel of the last activity of the person, whoever made it: a message of the person or of the staff. A private note is
// not a conversation with the person and a call card is not a channel to write in, so neither one decides it.
const getLatestActivityChannel = (channels, messages = []) => {
  const latestMessage = [...messages]
    .filter(message => {
      if (message?.private || message?.content_type === 'voice_call') {
        return false;
      }
      if (!isIncomingMessage(message) && !isOutgoingMessage(message)) {
        return false;
      }
      const channel = channelForMessage(channels, message);
      return Boolean(channel) && !isCommunicationVoiceChannel(channel);
    })
    .sort(sortByNewestMessage)[0];

  return latestMessage ? channelForMessage(channels, latestMessage) : null;
};

export const getPrimaryCommunicationChannel = channels => {
  const uniqueChannels = getUniqueCommunicationChannels(channels);
  if (!uniqueChannels.length) return null;
  return uniqueChannels.find(channel => channel.primary) || uniqueChannels[0];
};

export const getDefaultReplyChannel = (
  channels,
  messages = [],
  options = {}
) => {
  const uniqueChannels = getUniqueCommunicationChannels(channels);
  if (!uniqueChannels.length) return null;

  const replyChannels = getCommunicationReplyChannels(uniqueChannels, options);
  const latestActivityChannel = getLatestActivityChannel(
    replyChannels,
    messages
  );
  if (latestActivityChannel) return latestActivityChannel;

  // Never silently auto-switch away from an existing thread conversation to an
  // unrelated unlinked capability (e.g. Channel::Api with conversation_id: null).
  if (options?.includeRestricted) {
    const latestLinkedChannel = replyChannels.find(
      isLinkedCommunicationChannel
    );
    if (latestLinkedChannel) return latestLinkedChannel;
  }

  if (replyChannels.length) {
    return replyChannels[0];
  }

  return getPrimaryCommunicationChannel(uniqueChannels);
};

const isActivityMessage = message =>
  message?.message_type === MESSAGE_TYPE.ACTIVITY ||
  message?.message_type === 'activity';

const displayChannelForMessage = (channels, message) => {
  if (message?.conversation_id) {
    const exactChannel = channels.find(
      channel =>
        String(channel.conversation_id) === String(message.conversation_id)
    );
    if (exactChannel) return exactChannel;
  }
  if (!message?.inbox_id) return null;

  return (
    channels.find(
      channel =>
        channel.inbox_id &&
        String(channel.inbox_id) === String(message.inbox_id)
    ) || null
  );
};

// The inbox a thread list item shows. It describes where the dialog really
// happens: the channel of the latest message, then the most recent linked
// conversation. It must not follow the channel picked for replying, because a
// reply capability without a dialog (WhatsApp by the contact phone number, a
// call) can be the default reply channel of a thread that lives in Instagram.
export const getCommunicationThreadDisplayInboxId = thread => {
  const channels = getUniqueCommunicationChannels(thread?.channels);
  const messages = Array.isArray(thread?.messages) ? thread.messages : [];
  const latestMessage = [thread?.last_non_activity_message, ...messages]
    .filter(
      message => message && !message.private && !isActivityMessage(message)
    )
    .sort(sortByNewestMessage)
    .find(message => {
      if (!channels.length) return Boolean(message.inbox_id);
      return Boolean(displayChannelForMessage(channels, message));
    });

  if (latestMessage) {
    return (
      displayChannelForMessage(channels, latestMessage)?.inbox_id ||
      latestMessage.inbox_id
    );
  }

  const dialogChannel = channels.find(
    channel => channel.conversation_id && channel.inbox_id
  );
  return (
    dialogChannel?.inbox_id ||
    getPrimaryCommunicationChannel(channels)?.inbox_id
  );
};

// The inbox the agent replies through. For a thread it is the reply channel,
// not chat.inbox_id (which only describes the thread on the list).
export const getCommunicationReplyInboxId = chat =>
  chat?.active_reply_channel_inbox_id || chat?.inbox_id;

const sameCommunicationChannel = (channel, identifier) => {
  const { baseKey: identifierBaseKey, action: identifierAction } =
    splitCommunicationChannelActionKey(identifier);
  const channelBaseKey = communicationChannelBaseKey(channel);
  const channelAction = communicationChannelAction(channel);
  const hasExplicitAction = Boolean(channel?.communication_action);

  if (identifierAction) {
    if (!channelBaseKey || channelBaseKey !== identifierBaseKey) return false;
    return hasExplicitAction ? channelAction === identifierAction : true;
  }

  if (
    hasExplicitAction &&
    channelAction !== COMMUNICATION_CHANNEL_ACTIONS.MESSAGE
  ) {
    return false;
  }

  return (
    String(channelBaseKey) === String(identifierBaseKey) ||
    String(channel?.conversation_id) === String(identifier) ||
    String(channel?.inbox_id) === String(identifier)
  );
};

const sameCommunicationInbox = (leftChannel, rightChannel) => {
  if (!leftChannel?.inbox_id || !rightChannel?.inbox_id) return false;
  return String(leftChannel.inbox_id) === String(rightChannel.inbox_id);
};

export const getCommunicationReplyChannel = (
  chat,
  conversationId = null,
  options = {}
) => {
  const rawChannels = Array.isArray(chat?.channels) ? chat.channels : [];
  const channels = getUniqueCommunicationChannels(rawChannels);
  if (!channels.length) return null;

  const replyChannels = getCommunicationReplyChannels(channels, options);
  const selectableChannels = replyChannels.length ? replyChannels : channels;

  if (conversationId) {
    const selectedRawChannel = rawChannels.find(channel =>
      sameCommunicationChannel(channel, conversationId)
    );
    const selectedChannel = selectableChannels.find(channel =>
      sameCommunicationChannel(channel, conversationId)
    );
    if (selectedChannel) return selectedChannel;

    const { action: selectedAction } =
      splitCommunicationChannelActionKey(conversationId);
    if (!selectedAction) {
      const selectedInboxChannel = selectableChannels.find(channel =>
        sameCommunicationInbox(channel, selectedRawChannel)
      );
      if (selectedInboxChannel) return selectedInboxChannel;

      // A channel picked before the dialog had a conversation in it ("inbox:12") is the same channel once the first message
      // has made the conversation ("conversation:34" in inbox 12).
      const selectedInboxId = String(conversationId).startsWith('inbox:')
        ? String(conversationId).slice('inbox:'.length)
        : null;
      const promotedChannel = selectedInboxId
        ? selectableChannels.find(
            channel =>
              channel.conversation_id &&
              String(channel.inbox_id) === selectedInboxId
          )
        : null;
      if (promotedChannel) return promotedChannel;
    }
  }

  return getDefaultReplyChannel(channels, chat?.messages || [], options);
};

const CHANNEL_LABELS = {
  'Channel::WebWidget': 'Web',
  'Channel::Api': 'API',
  'Channel::Email': 'Email',
  'Channel::TwilioSms': 'SMS',
  'Channel::Sms': 'SMS',
  'Channel::Telegram': 'Telegram',
  'Channel::TelegramPersonal': 'Telegram',
  'Channel::Whatsapp': 'WhatsApp',
  'Channel::WhatsappWeb': 'WhatsApp',
  'Channel::Line': 'LINE',
  'Channel::FacebookPage': 'Facebook',
  'Channel::Instagram': 'Instagram',
  'Channel::Voice': 'Voice',
};

export const getCommunicationChannelLabel = channel => {
  if (!channel) return '';

  return (
    channel.inbox_name ||
    CHANNEL_LABELS[channel.channel] ||
    channel.channel?.replace('Channel::', '') ||
    `#${channel.inbox_id}`
  );
};

const UUID_PATTERN =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const RAW_NUMERIC_ID_PATTERN = /^\d{6,}$/;
const TECHNICAL_JID_PATTERN =
  /@(?:s\.whatsapp\.net|lid|g\.us|c\.us|broadcast)$/i;
const LONG_HEX_ID_PATTERN = /^[0-9a-f]{16,}$/i;
const PREFIXED_TECHNICAL_ID_PATTERN =
  /^(?:ig|fb|wa|tg|psid|igsid|scid|cid|uid|user|contact)[_-]?[0-9a-f]{6,}$/i;

export const isTechnicalContactIdentity = value => {
  const normalized = String(value || '').trim();
  if (!normalized) return true;
  if (UUID_PATTERN.test(normalized)) return true;
  if (TECHNICAL_JID_PATTERN.test(normalized)) return true;
  if (RAW_NUMERIC_ID_PATTERN.test(normalized)) return true;
  if (LONG_HEX_ID_PATTERN.test(normalized)) return true;
  if (PREFIXED_TECHNICAL_ID_PATTERN.test(normalized)) return true;
  return false;
};

const normalizePhoneIdentity = value => {
  const trimmed = String(value || '').trim();
  if (!trimmed || isTechnicalContactIdentity(trimmed)) return '';
  if (!/^\+\d[\d*\s()-]{5,}$/.test(trimmed)) return '';
  return trimmed;
};

const normalizeUsernameIdentity = value => {
  const trimmed = String(value || '').trim();
  if (!trimmed) return '';
  const withoutUrl = trimmed
    .replace(
      /^https?:\/\/(?:www\.)?(?:instagram\.com|t\.me|telegram\.me|x\.com|twitter\.com|tiktok\.com)\//i,
      ''
    )
    .replace(/\/.*$/, '')
    .replace(/^@+/, '')
    .trim();
  if (!withoutUrl || isTechnicalContactIdentity(withoutUrl)) return '';
  if (/\s/.test(withoutUrl)) return '';
  return `@${withoutUrl}`;
};

const normalizeEmailIdentity = value => {
  const trimmed = String(value || '').trim();
  if (!trimmed || isTechnicalContactIdentity(trimmed)) return '';
  if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(trimmed)) return '';
  return trimmed;
};

export const getPrimaryContactIdentity = ({
  contact = {},
  channels = [],
  contactInbox = null,
} = {}) => {
  const channelProfiles = [
    ...(Array.isArray(channels) ? channels : []),
    ...(contactInbox ? [contactInbox] : []),
  ].map(item => item?.channel_profile || item?.channelProfile || {});

  const phone = [
    contact?.phone_number,
    ...channelProfiles.map(profile => profile.phone_number),
    ...(Array.isArray(channels) ? channels.map(ch => ch?.source_id) : []),
    contactInbox?.source_id,
  ]
    .map(normalizePhoneIdentity)
    .find(Boolean);
  if (phone) return phone;

  const socialProfiles = contact?.additional_attributes?.social_profiles || {};
  const socialKeys = ['instagram', 'telegram', 'twitter', 'tiktok', 'facebook'];
  const username = [
    ...socialKeys.map(key => socialProfiles[key]),
    ...Object.entries(socialProfiles)
      .filter(([key]) => !socialKeys.includes(key))
      .map(([, val]) => val),
    ...channelProfiles.map(profile => profile.username),
  ]
    .map(normalizeUsernameIdentity)
    .find(Boolean);
  if (username) return username;

  const email = [
    contact?.email,
    ...channelProfiles.map(profile => profile.email),
  ]
    .map(normalizeEmailIdentity)
    .find(Boolean);
  return email || '';
};

export const getCommunicationContactIdentityLabel = channel => {
  if (!channel) return '';

  const channelProfile =
    channel.channel_profile || channel.channelProfile || {};

  return (
    [
      channelProfile.phone_number,
      channelProfile.username,
      channelProfile.email,
      channelProfile.identifier,
      channelProfile.source_id,
      channel.source_id,
      channel.contact_source_id,
      channel.contact_identifier,
      channelProfile.display_name,
      channelProfile.name,
    ].find(value => value && !isNonDisplayableVoiceIdentity(value)) || ''
  );
};

export const isMessageInCommunicationThread = (chat, message) => {
  if (!isCommunicationThread(chat)) return false;
  const messageThreadId =
    message?.communication_thread_id || message?.communicationThreadId;
  if (messageThreadId) {
    return String(chat.id) === String(messageThreadId);
  }

  if (
    message?.conversation_id === undefined ||
    message?.conversation_id === null
  ) {
    return false;
  }

  const conversationIds = chat.conversation_ids || [];
  return conversationIds.some(
    conversationId => String(conversationId) === String(message.conversation_id)
  );
};

export const getCommunicationThreadTypingTargetIds = chat => {
  const ids = [chat?.id];
  if (isCommunicationThread(chat)) {
    ids.push(...(chat.conversation_ids || []));
  }

  return [...new Set(ids.filter(id => id !== undefined && id !== null))];
};

export const buildCommunicationChannelFromRealtimePayload = payload => {
  if (!payload?.conversation_id || !payload?.inbox_id) return null;

  return {
    conversation_id: payload.conversation_id,
    inbox_id: payload.inbox_id,
    inbox_name: payload.inbox_name,
    contact_inbox_id: payload.contact_inbox_id,
    channel: payload.channel,
    medium: payload.medium,
    can_reply: payload.can_reply,
    can_send_text: payload.can_send_text ?? payload.can_reply,
    can_send_attachments: payload.can_send_attachments ?? payload.can_reply,
    can_call: payload.can_call ?? false,
    requires_template: payload.requires_template || false,
    reply_window_open: payload.reply_window_open ?? payload.can_reply,
    reauthorization_required: payload.reauthorization_required || false,
    disabled: payload.disabled ?? payload.can_reply === false,
    disabled_reason: payload.disabled_reason || null,
    primary: payload.primary || false,
    last_activity_at: payload.last_activity_at || payload.timestamp || 0,
    media_server_enabled: payload.media_server_enabled ?? false,
    channel_key: `conversation:${payload.conversation_id}`,
  };
};

export const buildCommunicationChannelFromMessage = message => {
  if (!message?.conversation_id || !message?.inbox_id) return null;

  return {
    conversation_id: message.conversation_id,
    inbox_id: message.inbox_id,
    inbox_name: message.inbox_name,
    contact_inbox_id: message.contact_inbox_id,
    channel: message.channel,
    medium: message.medium,
    can_reply: isIncomingMessage(message),
    can_send_text: isIncomingMessage(message),
    can_send_attachments: isIncomingMessage(message),
    can_call: message.can_call ?? false,
    requires_template: false,
    reply_window_open: isIncomingMessage(message),
    reauthorization_required: false,
    disabled: !isIncomingMessage(message),
    disabled_reason: isIncomingMessage(message) ? null : 'not_replyable',
    primary: false,
    last_activity_at: message.created_at || 0,
    media_server_enabled: message.media_server_enabled ?? false,
    channel_key: `conversation:${message.conversation_id}`,
  };
};

const compactPayload = payload => {
  return Object.fromEntries(
    Object.entries(payload).filter(
      ([, value]) => value !== undefined && value !== null && value !== ''
    )
  );
};

// The dialog of a person who has none yet (see buildPersonDialogChat).
export const isDraftDialog = chat => Boolean(chat?.is_draft);

export const isUnlinkedCommunicationChannel = channel => {
  const channelKey = String(
    channel?.message_channel_key || channel?.channel_key || ''
  );
  return !channel?.conversation_id || channelKey.startsWith('inbox:');
};

export const decoratePayloadWithCommunicationThread = (
  payload,
  chat,
  selectedChannelIdentifier = null
) => {
  if (!isCommunicationThread(chat)) return payload;

  const selectedChannel =
    selectedChannelIdentifier || payload.channelKey || payload.conversationId;
  const ownedNoteChannel =
    payload.private && payload.conversationId
      ? chat.channels?.find(
          channel =>
            !isUnlinkedCommunicationChannel(channel) &&
            String(channel.conversation_id) === String(payload.conversationId)
        )
      : null;
  const replyChannel =
    ownedNoteChannel || getCommunicationReplyChannel(chat, selectedChannel);
  if (!replyChannel) {
    // Without a channel the server refuses it in plain words; it must not fall through to a conversation endpoint.
    return isDraftDialog(chat)
      ? { ...payload, person_contact_id: chat.person_contact_id }
      : payload;
  }

  const isDraft = isDraftDialog(chat);
  let targetChannel = replyChannel;
  if (
    payload.private &&
    !isDraft &&
    isUnlinkedCommunicationChannel(replyChannel)
  ) {
    const existingLinkedChannel = getUniqueCommunicationChannels(
      chat?.channels || []
    ).find(channel => !isUnlinkedCommunicationChannel(channel));
    if (existingLinkedChannel) {
      targetChannel = existingLinkedChannel;
    }
  }

  const {
    conversationId: _staleConversationId,
    conversation_id: _staleConversationSnakeId,
    channelKey: _staleChannelKey,
    targetInboxId: _staleTargetInboxId,
    targetContactInboxId: _staleTargetContactInboxId,
    inbox_id: _staleInboxId,
    contact_inbox_id: _staleContactInboxId,
    ...basePayload
  } = payload;
  const resolvedChannelKey =
    targetChannel.message_channel_key || targetChannel.channel_key;
  const isUnlinked = isUnlinkedCommunicationChannel(targetChannel);

  return {
    ...basePayload,
    ...compactPayload({
      conversationId: isUnlinked ? null : targetChannel.conversation_id,
      // A person without a dialog has no thread yet: the message goes to the person, and the first one makes the dialog.
      communicationThreadId: isDraft ? null : chat.id,
      person_contact_id: isDraft ? chat.person_contact_id : null,
      channelKey: resolvedChannelKey,
      targetInboxId: targetChannel.inbox_id,
      targetContactInboxId: targetChannel.contact_inbox_id,
      inbox_id: targetChannel.inbox_id,
      inbox_name: targetChannel.inbox_name,
      contact_inbox_id: targetChannel.contact_inbox_id,
      channel: targetChannel.channel,
      medium: targetChannel.medium,
    }),
  };
};

export const buildCommunicationThreadConversation = thread => {
  const channels = getUniqueCommunicationChannels(
    Array.isArray(thread?.channels) ? thread.channels : []
  );
  const messages = Array.isArray(thread?.messages) ? thread.messages : [];
  const primaryChannel = getPrimaryCommunicationChannel(channels) || {};
  const replyChannel =
    getDefaultReplyChannel(channels, messages) || primaryChannel;

  return {
    ...thread,
    channels,
    id: thread.id,
    display_id: thread.id,
    communication_thread_id: thread.id,
    is_communication_thread: true,
    inbox_id:
      getCommunicationThreadDisplayInboxId({ ...thread, channels, messages }) ||
      null,
    active_reply_channel_conversation_id: replyChannel?.conversation_id || null,
    active_reply_channel_key: replyChannel?.channel_key || null,
    active_reply_channel_inbox_id: replyChannel?.inbox_id || null,
    active_reply_channel: replyChannel || null,
    can_reply: channels.some(isCommunicationChannelReplyable),
    conversation_ids:
      thread.conversation_ids ||
      channels.map(channel => channel.conversation_id).filter(Boolean),
    labels: thread.labels || [],
    custom_attributes: thread.custom_attributes || {},
    additional_attributes: thread.additional_attributes || {},
    agent_last_seen_at: thread.agent_last_seen_at || 0,
    first_reply_created_at: thread.first_reply_created_at || null,
    waiting_since: thread.waiting_since || null,
    messages,
    meta: {
      ...(thread.meta || {}),
      sender: thread.meta?.sender || thread.contact || {},
      assignee: thread.meta?.assignee || null,
      team: thread.meta?.team || null,
    },
  };
};

// The dialog of a person who has none yet. It lives only in the screen: nothing is stored for it until the first message, call or
// note, and it is never a row of any list.
export const PERSON_DIALOG_CHAT_TYPE = 'person_dialog';

export const personDialogChatId = contactId => `draft-${contactId}`;

// The first message of the draft is on its way: the answer of the server makes the dialog, nothing else may, or the screen would
// show the message twice (the server's copy and the bubble that is still waiting).
export const isPersonDialogSending = personDialog =>
  (personDialog?.messages || []).some(
    message => message?.status === MESSAGE_STATUS.PROGRESS
  );

export const buildPersonDialogChat = personDialog => {
  if (!personDialog) return {};

  const thread = buildCommunicationThreadConversation({
    id: personDialogChatId(personDialog.contactId),
    contact: personDialog.contact,
    channels: personDialog.channels,
    messages: personDialog.messages || [],
  });

  return {
    ...thread,
    display_id: null,
    communication_thread_id: null,
    is_draft: true,
    person_contact_id: personDialog.contactId,
    shared_phone_holder: personDialog.sharedPhoneHolder || null,
    blocked: Boolean(personDialog.blocked),
    status: null,
    labels: [],
    dataFetched: true,
    allMessagesLoaded: true,
    meta: {
      ...thread.meta,
      sender: personDialog.contact || {},
    },
  };
};

export const isDelegatedChannelForChat = (channel, chat) => {
  if (!channel?.target_contact_id) return false;
  const chatContactId =
    chat?.person_contact_id ||
    chat?.contact_id ||
    chat?.meta?.sender?.id ||
    null;
  return String(channel.target_contact_id) !== String(chatContactId || '');
};

import {
  isCommunicationChannelReplyable,
  isCommunicationThread,
} from './communicationThreadHelper';
import { INBOX_TYPES, TWILIO_CHANNEL_MEDIUM } from './inbox';

const isWhatsAppTemplateInbox = inbox =>
  inbox.channel_type === INBOX_TYPES.WHATSAPP ||
  (inbox.channel_type === INBOX_TYPES.TWILIO &&
    inbox.medium === TWILIO_CHANNEL_MEDIUM.WHATSAPP);

export const needsAlternativeReply = (
  chat,
  inbox,
  { sourceInboxUnavailable = false } = {}
) => {
  if (!chat?.id || chat.is_draft || isCommunicationThread(chat)) return false;
  if (sourceInboxUnavailable) return true;

  const channelType = inbox?.channel_type || chat.channel || chat.meta?.channel;
  return (
    !isWhatsAppTemplateInbox({
      channel_type: channelType,
      medium: inbox?.medium,
    }) &&
    (chat.can_reply === false ||
      chat.meta?.channel === null ||
      Boolean(chat.inbox_id && !inbox?.id && !channelType) ||
      channelType === INBOX_TYPES.VOICE ||
      Boolean(chat.additional_attributes?.telephony_provider))
  );
};

const storedChannels = chat =>
  Array.isArray(chat.channels) ? chat.channels : [];

const isStoredTextInbox = inbox =>
  Object.values(INBOX_TYPES).includes(inbox.channel_type) &&
  inbox.channel_type !== INBOX_TYPES.VOICE &&
  !inbox.channel_missing &&
  !inbox.deleting &&
  !inbox.reauthorization_required;

// Use only known contact conversations and inboxes available to this user.
// The contact dialog API then supplies the authoritative delivery capabilities.
export const getStoredPersonReplyChannels = ({
  accountId,
  contactId,
  contact,
  currentChat,
  conversations = [],
  inboxes = [],
}) => {
  if (contact?.blocked || currentChat?.meta?.sender?.blocked) return [];

  const inboxById = new Map(
    inboxes.filter(isStoredTextInbox).map(inbox => [String(inbox.id), inbox])
  );
  const channelsByInbox = new Map();
  const contactChats = conversations.filter(
    chat =>
      String(chat.account_id) === String(accountId) &&
      String(chat.contact_id || chat.meta?.sender?.id) === String(contactId)
  );

  [
    ...storedChannels(currentChat),
    ...contactChats.flatMap(storedChannels),
  ].forEach(channel => {
    const inboxKey = String(channel.inbox_id);
    if (inboxById.has(inboxKey) && !channelsByInbox.has(inboxKey)) {
      channelsByInbox.set(inboxKey, channel);
    }
  });

  const addChannel = (inbox, chat = null) => {
    const canReply = chat?.can_reply === true;
    const requiresTemplate = !canReply && isWhatsAppTemplateInbox(inbox);
    const id = chat?.id;
    channelsByInbox.set(String(inbox.id), {
      conversation_id: id ?? null,
      channel_key: id ? `conversation:${id}` : `inbox:${inbox.id}`,
      inbox_id: inbox.id,
      inbox_name: inbox.name,
      channel: inbox.channel_type,
      medium: inbox.medium,
      provider: inbox.provider,
      last_activity_at: chat?.last_activity_at ?? chat?.timestamp,
      can_reply: canReply,
      can_send_text: canReply,
      can_send_attachments: canReply,
      requires_template: requiresTemplate,
    });
  };

  contactChats.forEach(chat => {
    const inboxKey = String(chat.inbox_id);
    const inbox = inboxById.get(inboxKey);
    if (
      !inbox ||
      channelsByInbox.has(inboxKey) ||
      isCommunicationThread(chat) ||
      chat.additional_attributes?.telephony_provider ||
      chat.meta?.channel === null ||
      !chat.id ||
      (chat.can_reply !== true &&
        !(chat.can_reply === false && isWhatsAppTemplateInbox(inbox)))
    )
      return;

    addChannel(inbox, chat);
  });

  // A known WhatsApp inbox can offer a template to a contact with a phone.
  // Bot and personal messenger inboxes still need a known dialog identity.
  if (contact?.phone_number || currentChat?.meta?.sender?.phone_number) {
    inboxById.forEach((inbox, inboxKey) => {
      if (!channelsByInbox.has(inboxKey) && isWhatsAppTemplateInbox(inbox)) {
        addChannel(inbox);
      }
    });
  }

  return [...channelsByInbox.values()];
};

// The dialog of a person is opened by the person: /communication_threads/contact/:contactId. A person who has a dialog is sent on to
// it, a person who has none sees the empty screen of a draft, see store/modules/conversations/actions/personDialogActions.js.

export const PERSON_DIALOG_ROUTE_NAME = 'communication_thread_contact';

// The query that names the channel the reply box starts on: the person was opened from one of their channels (the card lists them).
export const REPLY_INBOX_QUERY = 'replyInbox';

// patientContactId: the patient the dialog is about when it is held with someone else (a child whose mother's number it is). The
// sidebar of the dialog shows that patient's card (patientContactId) next to the chat of the one written to (patientChatContactId).
// replyInboxId: the inbox of the channel the reply box starts on, instead of the channel of the last activity.
export const personDialogRoute = ({
  accountId,
  contactId,
  patientContactId = null,
  replyInboxId = null,
}) => {
  const hasPatient =
    patientContactId && Number(patientContactId) !== Number(contactId);

  return {
    name: PERSON_DIALOG_ROUTE_NAME,
    params: { accountId, contact_id: contactId },
    query: {
      ...(hasPatient
        ? {
            patientContactId: String(patientContactId),
            patientChatContactId: String(contactId),
          }
        : {}),
      ...(replyInboxId ? { [REPLY_INBOX_QUERY]: String(replyInboxId) } : {}),
    },
  };
};

// The codes of a refused first message (422 { error, code }) that have a text of their own in the screen.
const PERSON_DIALOG_ERROR_CODES = [
  'foreign_chat_identity',
  'template_required',
  'channel_unavailable',
  'no_reachable_channel',
  'contact_blocked',
];

// The plain-words text of a refused send, or null for an error the screen has no words for (it shows the server's message).
export const personDialogErrorText = (error, t) => {
  const data = error?.response?.data;
  const code = data?.code;
  if (!PERSON_DIALOG_ERROR_CODES.includes(code)) return null;

  return t(`PERSON_DIALOG.ERRORS.${code}`, {
    name: data?.details?.contact_name || '',
  });
};

// What the empty screen of a person says, in the order of what stops the first message:
//   blocked        the contact is blocked
//   shared_phone   the person has no number of their own, it is someone else's (the mother's): offer to write to that one
//   needs_phone    nobody can be written to without a phone number (or an email) in the card
//   no_access      the person can be written to, but the user is in none of the channels for it
//   whatsapp_template   the channel in front is WhatsApp and the person has never written: only a template can open it
//   default        the first message can be written
export const personDialogEmptyStateKind = ({
  blocked = false,
  sharedPhoneHolder = null,
  channels = [],
  activeChannel = null,
  contact = {},
} = {}) => {
  if (blocked) return 'blocked';

  const list = Array.isArray(channels) ? channels : [];
  if (!list.some(isCommunicationChannelReplyable)) {
    if (sharedPhoneHolder?.id) return 'shared_phone';

    const lacksContactData = list.some(channel =>
      String(channel?.disabled_reason || '').startsWith('missing_contact_')
    );
    if (lacksContactData || (!contact?.phone_number && !contact?.email)) {
      return 'needs_phone';
    }
    return 'no_access';
  }

  return activeChannel?.requires_template ? 'whatsapp_template' : 'default';
};

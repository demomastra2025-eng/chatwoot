import { REPLY_EDITOR_MODES } from 'dashboard/components/widgets/WootWriter/constants';
import { isDraftDialog } from 'dashboard/helper/communicationThreadHelper';

export const resolveDraftEntityKind = chat => {
  if (isDraftDialog(chat)) return 'draft';
  if (chat?.is_communication_thread) return 'thread';
  return 'conversation';
};

export const resolveDraftContactId = chat =>
  chat?.person_contact_id || chat?.contact_id || chat?.meta?.sender?.id;

export const resolveComposerChatContext = chat => {
  if (!chat || chat.id == null || chat.id === '') {
    return null;
  }
  return {
    chatId: chat.id,
    entityKind: resolveDraftEntityKind(chat),
    contactId: resolveDraftContactId(chat) ?? null,
  };
};

export const isMatchingComposerChatContext = (origin, current) => {
  if (!origin || !current) return false;
  if (
    origin.chatId == null ||
    origin.chatId === '' ||
    current.chatId == null ||
    current.chatId === ''
  ) {
    return false;
  }
  if (!origin.entityKind || origin.entityKind !== current.entityKind) {
    return false;
  }
  return (
    String(origin.chatId) === String(current.chatId) &&
    String(origin.contactId ?? '') === String(current.contactId ?? '')
  );
};

export const isMatchingCopilotContext = (origin, current) => {
  if (!origin && !current) return true;
  if (!origin || !current) return false;
  if (!isMatchingComposerChatContext(origin, current)) return false;
  if (
    origin.draftKey != null &&
    current.draftKey != null &&
    origin.draftKey !== current.draftKey
  ) {
    return false;
  }
  if (
    origin.targetConversationId != null &&
    current.targetConversationId != null &&
    String(origin.targetConversationId) !== String(current.targetConversationId)
  ) {
    return false;
  }
  if (
    origin.replyType != null &&
    current.replyType != null &&
    origin.replyType !== current.replyType
  ) {
    return false;
  }
  return true;
};

export const resolveMatchingDraftContext = (
  activeDraftContext,
  chat,
  replyMode = null
) => {
  if (!activeDraftContext || typeof activeDraftContext !== 'object') {
    return null;
  }
  const currentContext = resolveComposerChatContext(chat);
  if (!isMatchingComposerChatContext(activeDraftContext, currentContext)) {
    return null;
  }
  if (replyMode && activeDraftContext.replyType !== replyMode) {
    return null;
  }
  return activeDraftContext;
};

export const buildDraftKey = ({
  conversationId,
  replyType = REPLY_EDITOR_MODES.REPLY,

  entityKind = 'conversation',
  contactId = null,
} = {}) => {
  const normalizedEntityKind = entityKind || 'conversation';
  const normalizedReplyType = replyType || REPLY_EDITOR_MODES.REPLY;
  const contactSegment =
    contactId != null && contactId !== '' ? `-contact-${contactId}` : '';
  return `draft-${normalizedEntityKind}-${conversationId}${contactSegment}-${normalizedReplyType}`;
};

export const buildDraftContext = ({
  accountId,
  userId,
  conversationId,
  replyType = REPLY_EDITOR_MODES.REPLY,

  entityKind = 'conversation',
  contactId = null,
} = {}) => {
  const normalizedEntityKind = entityKind || 'conversation';
  const normalizedReplyType = replyType || REPLY_EDITOR_MODES.REPLY;
  return {
    accountId,
    userId,
    conversationId,
    replyType: normalizedReplyType,
    entityKind: normalizedEntityKind,
    ...(contactId != null && contactId !== '' ? { contactId } : {}),
  };
};

export const ownsDraftContext = (context, expected) => {
  if (!context || typeof context !== 'object') return false;
  if (!expected || typeof expected !== 'object') return false;
  const requiredMatch = Object.keys(expected).every(
    key =>
      expected[key] != null && String(context[key]) === String(expected[key])
  );
  if (!requiredMatch) return false;
  if (String(context.contactId ?? '') !== String(expected.contactId ?? '')) {
    return false;
  }
  return true;
};

export const readOwnedDraft = ({
  getRecord,
  getMessage,
  chat = null,
  conversationId = chat?.id,
  replyType = REPLY_EDITOR_MODES.REPLY,

  entityKind = resolveDraftEntityKind(chat),
  contactId = resolveDraftContactId(chat),
  accountId = null,
  userId = null,
} = {}) => {
  if (conversationId == null || conversationId === '') {
    return { key: '', record: null, owned: false, message: '' };
  }

  const normalizedReplyType = replyType || REPLY_EDITOR_MODES.REPLY;
  const key = buildDraftKey({
    conversationId,
    replyType: normalizedReplyType,

    entityKind,
    contactId,
  });
  const expectedContext = buildDraftContext({
    accountId,
    userId,
    conversationId,
    replyType: normalizedReplyType,

    entityKind,
    contactId,
  });

  const rawRecord =
    typeof getRecord === 'function' ? getRecord(key) : undefined;
  const fallbackMessage =
    rawRecord === undefined && typeof getMessage === 'function'
      ? getMessage(key) || ''
      : '';
  const record =
    rawRecord !== undefined
      ? rawRecord || { message: '' }
      : { message: fallbackMessage };
  const owned = ownsDraftContext(record?.context, expectedContext);

  if (record?.context && !owned) {
    return { key, record, owned: false, message: '' };
  }

  return {
    key,
    record,
    owned,
    message: record?.message || '',
  };
};

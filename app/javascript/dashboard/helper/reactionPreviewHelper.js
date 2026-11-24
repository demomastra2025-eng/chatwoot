import { MESSAGE_STATUS } from 'shared/constants/messages';
import { replaceEmojisWithAppleImages } from 'shared/helpers/appleEmoji';

const MAX_TARGET_LENGTH = 80;

const ALLOWED_MEDIA_TYPES = new Set([
  'photo',
  'video',
  'voice',
  'audio',
  'file',
  'sticker',
  'location',
  'contact',
  'ig_reel',
  'story',
  'message',
]);

const MEDIA_ALIAS_MAP = {
  image: 'photo',
  document: 'file',
  story_mention: 'story',
  ig_story: 'story',
};

const escapeHtml = value =>
  String(value || '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');

const toUnixSeconds = value => {
  const num = Number(value);
  if (!Number.isFinite(num) || num <= 0) return 0;
  return num > 10_000_000_000 ? Math.floor(num / 1000) : Math.floor(num);
};

const isTargetMessageHiddenLocally = (chat, messageId) => {
  if (!messageId || !Array.isArray(chat?.messages)) return false;

  const target = chat.messages.find(m => Number(m?.id) === Number(messageId));
  if (!target) return false;

  const attrs = target.content_attributes || target.contentAttributes || {};
  return Boolean(target.private || attrs.deleted);
};

export const normalizeReactionMediaType = rawType => {
  const key = String(rawType || '')
    .trim()
    .toLowerCase();
  const mapped = MEDIA_ALIAS_MAP[key] || key;
  return ALLOWED_MEDIA_TYPES.has(mapped) ? mapped : 'message';
};

export const truncateReactionTarget = value => {
  const normalized = String(value || '')
    .replace(/\s+/g, ' ')
    .trim();
  if (!normalized) return '';
  if (normalized.length <= MAX_TARGET_LENGTH) return normalized;

  return `${normalized.slice(0, MAX_TARGET_LENGTH - 1).trimEnd()}…`;
};

export const getActiveLastReaction = (chat, lastMessage) => {
  const raw = chat?.last_reaction ?? chat?.lastReaction ?? null;
  if (!raw || typeof raw !== 'object') return null;

  const emoji = String(raw.emoji || '').trim();
  if (!emoji) return null;

  const reactedAt = toUnixSeconds(raw.reacted_at ?? raw.reactedAt);
  if (!reactedAt) return null;

  const sessionStartedAt = toUnixSeconds(
    chat?.session_started_at ?? chat?.sessionStartedAt
  );
  if (sessionStartedAt && reactedAt < sessionStartedAt) return null;

  const messageId = raw.message_id ?? raw.messageId ?? null;
  if (isTargetMessageHiddenLocally(chat, messageId)) return null;

  if (lastMessage) {
    const lastMsgTs = toUnixSeconds(
      lastMessage.created_at ?? lastMessage.createdAt
    );
    if (lastMsgTs && reactedAt < lastMsgTs) return null;
    if (
      lastMessage.status === MESSAGE_STATUS.PROGRESS &&
      (!lastMsgTs || lastMsgTs >= reactedAt)
    ) {
      return null;
    }

    const afterMessageId = Number(
      raw.after_message_id ?? raw.afterMessageId ?? 0
    );
    const lastMsgId = Number(lastMessage.id);
    if (
      lastMsgTs === reactedAt &&
      afterMessageId > 0 &&
      Number.isFinite(lastMsgId) &&
      lastMsgId > afterMessageId
    ) {
      return null;
    }
  }

  return {
    emoji,
    isOutgoing: Boolean(raw.is_outgoing ?? raw.isOutgoing),
    reactedAt,
    messageId,
    targetPreview: truncateReactionTarget(
      raw.target_preview ?? raw.targetPreview
    ),
    targetMediaType: normalizeReactionMediaType(
      raw.target_media_type ?? raw.targetMediaType
    ),
  };
};

export const formatReactionPreviewText = (reaction, t) => {
  if (!reaction?.emoji || typeof t !== 'function') return '';

  const isOutgoing = Boolean(reaction.isOutgoing ?? reaction.is_outgoing);
  const target = truncateReactionTarget(
    reaction.targetPreview ?? reaction.target_preview
  );

  if (target) {
    const textKey = isOutgoing
      ? 'CHAT_LIST.REACTION.OUTGOING_TEXT'
      : 'CHAT_LIST.REACTION.INCOMING_TEXT';
    return t(textKey, { emoji: reaction.emoji, target });
  }

  const mediaType = normalizeReactionMediaType(
    reaction.targetMediaType ?? reaction.target_media_type
  );
  const mediaLabelKey = isOutgoing
    ? `CHAT_LIST.REACTION.MEDIA.${mediaType}`
    : `CHAT_LIST.REACTION.INCOMING_MEDIA_TARGETS.${mediaType}`;
  const media = t(mediaLabelKey);
  const templateKey = isOutgoing
    ? 'CHAT_LIST.REACTION.OUTGOING_MEDIA'
    : 'CHAT_LIST.REACTION.INCOMING_MEDIA';

  return t(templateKey, { emoji: reaction.emoji, media });
};

export const formatReactionPreviewHtml = (reaction, t) => {
  const plainText = formatReactionPreviewText(reaction, t);
  return plainText ? replaceEmojisWithAppleImages(escapeHtml(plainText)) : '';
};

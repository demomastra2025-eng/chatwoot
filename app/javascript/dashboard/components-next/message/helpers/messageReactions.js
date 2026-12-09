const VARIATION_SELECTOR_REGEX = /\uFE0F/g;
const OPAQUE_NUMERIC_ID_REGEX = /^\d{5,}$/;
const WHATSAPP_JID_REGEX = /@(s\.whatsapp\.net|lid|g\.us|c\.us|broadcast)$/i;
const AGENT_KEY_REGEX = /^user:\d+$/;

function normalizeEmojiKey(emoji) {
  return String(emoji || '').replace(VARIATION_SELECTOR_REGEX, '');
}

export function isOpaqueReactionActor(value) {
  const str = String(value || '').trim();
  if (!str) return true;
  return (
    OPAQUE_NUMERIC_ID_REGEX.test(str) ||
    WHATSAPP_JID_REGEX.test(str) ||
    AGENT_KEY_REGEX.test(str)
  );
}

function lookupParticipantName(actorId, participantNameMap) {
  if (!actorId || !participantNameMap) return '';

  const raw = String(actorId).trim();
  if (!raw) return '';

  const direct = participantNameMap[raw];
  if (direct && !isOpaqueReactionActor(direct)) return direct;

  const prefix = raw.split('@')[0]?.split(':')[0] || '';
  if (
    prefix &&
    participantNameMap[prefix] &&
    !isOpaqueReactionActor(participantNameMap[prefix])
  ) {
    return participantNameMap[prefix];
  }

  const digits = prefix.replace(/\D/g, '');
  if (digits.length >= 6) {
    const byDigits =
      participantNameMap[digits] ||
      participantNameMap[`+${digits}`] ||
      participantNameMap[`${digits}@s.whatsapp.net`];
    if (byDigits && !isOpaqueReactionActor(byDigits)) return byDigits;
  }

  return '';
}

function resolveActorName(rawName, actorId, participantNameMap) {
  const trimmed = String(rawName || '').trim();
  if (trimmed && !isOpaqueReactionActor(trimmed)) {
    return trimmed;
  }
  return lookupParticipantName(actorId, participantNameMap);
}

function addUniqueActor(group, name) {
  const clean = String(name || '').trim();
  if (!clean || isOpaqueReactionActor(clean)) return;
  if (!group.actors.includes(clean)) {
    group.actors.push(clean);
  }
}

export function buildParticipantNameMap(messages = []) {
  const map = {};
  if (!Array.isArray(messages)) return map;

  messages.forEach(msg => {
    const attrs = msg?.content_attributes || msg?.contentAttributes || {};
    const groupSender = attrs.group_sender || attrs.groupSender;
    if (!groupSender || typeof groupSender !== 'object') return;

    const rawName = String(groupSender.name || '').trim();
    const rawUsername = String(groupSender.username || '').trim();
    const rawPhone = String(
      groupSender.phone_number || groupSender.phoneNumber || ''
    ).trim();
    let formattedUsername = '';
    if (rawUsername) {
      formattedUsername = rawUsername.startsWith('@')
        ? rawUsername
        : `@${rawUsername}`;
    }
    const displayName =
      (!isOpaqueReactionActor(rawName) && rawName) ||
      formattedUsername ||
      rawPhone;

    if (!displayName) return;

    const rawId = String(groupSender.id || '').trim();
    if (rawId && !map[rawId]) {
      map[rawId] = displayName;
    }

    const digits = (rawId.split('@')[0]?.split(':')[0] || rawPhone).replace(
      /\D/g,
      ''
    );
    if (digits.length >= 6) {
      if (!map[digits]) map[digits] = displayName;
      if (!map[`+${digits}`]) map[`+${digits}`] = displayName;
      if (!map[`${digits}@s.whatsapp.net`]) {
        map[`${digits}@s.whatsapp.net`] = displayName;
      }
    }
  });

  return map;
}

export function extractNormalizedReactions({
  contentAttributes = {},
  currentUserId = null,
  participantNameMap = null,
  t = k => k,
} = {}) {
  const attrs = contentAttributes || {};
  const whatsappReactions =
    attrs.whatsappReactions || attrs.whatsapp_reactions || {};
  const metaReactions = attrs.metaReactions || attrs.meta_reactions || {};
  const telegramReactions =
    attrs.telegramReactions || attrs.telegram_reactions || {};
  const agentReactions = attrs.agentReactions || attrs.agent_reactions || {};

  const grouped = new Map();
  const emojiKeyToGroupKey = new Map();

  const ensureGroup = (key, labelEmoji) => {
    const normalizedEmoji = labelEmoji ? normalizeEmojiKey(labelEmoji) : '';
    const existingKey =
      (normalizedEmoji && emojiKeyToGroupKey.get(normalizedEmoji)) || key;

    if (!grouped.has(existingKey)) {
      grouped.set(existingKey, {
        key: existingKey,
        emoji: labelEmoji,
        count: 0,
        reactedByMe: false,
        actors: [],
        interactive: true,
      });
      if (
        normalizedEmoji &&
        !key.startsWith('custom:') &&
        key !== 'paid' &&
        key !== 'telegram_reaction'
      ) {
        emojiKeyToGroupKey.set(normalizedEmoji, existingKey);
      }
    }
    return grouped.get(existingKey);
  };

  const findGroupForReaction = reaction => {
    if (!reaction || typeof reaction !== 'object') return null;
    if (reaction.emoji) {
      const normalized = normalizeEmojiKey(reaction.emoji);
      const groupKey = emojiKeyToGroupKey.get(normalized);
      return groupKey ? grouped.get(groupKey) : null;
    }
    if (reaction.type === 'custom_emoji') {
      const customId = reaction.custom_emoji_id || reaction.customEmojiId;
      return grouped.get(`custom:${customId}`) || null;
    }
    if (reaction.type === 'paid') {
      return grouped.get('paid') || null;
    }
    return null;
  };

  const mergeMatchingAgentActors = () => {
    if (!agentReactions || typeof agentReactions !== 'object') return;
    Object.values(agentReactions).forEach(data => {
      const emoji = data?.emoji;
      if (!emoji) return;
      const groupKey = emojiKeyToGroupKey.get(normalizeEmojiKey(emoji));
      if (!groupKey) return;
      const group = grouped.get(groupKey);
      if (!group) return;
      const name = resolveActorName(
        data?.userName ?? data?.user_name,
        null,
        participantNameMap
      );
      addUniqueActor(group, name);
    });
  };

  const hasTelegramResults =
    Array.isArray(telegramReactions?.results) &&
    telegramReactions.results.length > 0;
  const hasWhatsappReactions =
    whatsappReactions &&
    typeof whatsappReactions === 'object' &&
    Object.keys(whatsappReactions).length > 0;
  const hasMetaReactions =
    metaReactions &&
    typeof metaReactions === 'object' &&
    Object.keys(metaReactions).length > 0;

  if (hasTelegramResults) {
    telegramReactions.results.forEach(item => {
      const reaction = item?.reaction || {};
      const count = Number(item?.count || 0);
      if (count <= 0) return;

      if (reaction.emoji) {
        const group = ensureGroup(reaction.emoji, reaction.emoji);
        group.count += count;
        if (item.chosen) {
          group.reactedByMe = true;
        }
      } else if (reaction.type === 'custom_emoji') {
        const label = t('CONVERSATION.TELEGRAM.CUSTOM_EMOJI');
        const customId =
          reaction.custom_emoji_id || reaction.customEmojiId || label;
        const group = ensureGroup(`custom:${customId}`, '✨');
        group.label = label;
        group.count += count;
        group.interactive = false;
      } else if (reaction.type === 'paid') {
        const label = t('CONVERSATION.TELEGRAM.PAID_REACTION');
        const group = ensureGroup('paid', '⭐');
        group.label = label;
        group.count += count;
        group.interactive = false;
      } else {
        const label = t('CONVERSATION.TELEGRAM.REACTION');
        const group = ensureGroup('telegram_reaction', '👍');
        group.label = label;
        group.count += count;
        group.interactive = false;
      }
    });

    const recentReactions =
      telegramReactions.recentReactions ||
      telegramReactions.recent_reactions ||
      [];
    if (Array.isArray(recentReactions)) {
      recentReactions.forEach(entry => {
        const group = findGroupForReaction(entry?.reaction);
        if (!group) return;
        const peer = entry?.peerId || entry?.peer_id || {};
        const actorId = peer?.id ?? entry?.userId ?? entry?.user_id;
        const rawName =
          entry?.userName ?? entry?.user_name ?? entry?.name ?? entry?.username;
        const actorName = resolveActorName(
          rawName,
          actorId,
          participantNameMap
        );
        addUniqueActor(group, actorName);
      });
    }

    mergeMatchingAgentActors();
  } else if (hasWhatsappReactions || hasMetaReactions) {
    const channelReactions = hasWhatsappReactions
      ? whatsappReactions
      : metaReactions;
    Object.entries(channelReactions).forEach(([actorId, data]) => {
      const emoji = data?.emoji;
      if (!emoji) return;

      const group = ensureGroup(emoji, emoji);
      group.count += 1;
      const reactionUserId = data?.userId ?? data?.user_id;
      const reactionUserName =
        data?.userName ??
        data?.user_name ??
        data?.senderName ??
        data?.sender_name;
      if (
        actorId === 'business' ||
        (currentUserId && Number(reactionUserId) === Number(currentUserId))
      ) {
        group.reactedByMe = true;
      }
      const actorName = resolveActorName(
        reactionUserName,
        actorId === 'business' ? null : actorId,
        participantNameMap
      );
      addUniqueActor(group, actorName);
    });

    mergeMatchingAgentActors();
  } else if (agentReactions && typeof agentReactions === 'object') {
    Object.entries(agentReactions).forEach(([actorKey, data]) => {
      const emoji = data?.emoji;
      if (!emoji) return;

      const group = ensureGroup(emoji, emoji);
      group.count += 1;
      const reactionUserId = data?.userId ?? data?.user_id;
      const reactionUserName = data?.userName ?? data?.user_name;
      if (
        (currentUserId && Number(reactionUserId) === Number(currentUserId)) ||
        actorKey === `user:${currentUserId}` ||
        actorKey === 'agent'
      ) {
        group.reactedByMe = true;
      }
      const actorName = resolveActorName(
        reactionUserName,
        null,
        participantNameMap
      );
      addUniqueActor(group, actorName);
    });
  }

  return Array.from(grouped.values());
}

export function getCurrentUserReactionEmoji(
  contentAttributes = {},
  currentUserId = null
) {
  const attrs = contentAttributes || {};
  const agentReactions = attrs.agentReactions || attrs.agent_reactions || {};
  if (currentUserId && agentReactions[`user:${currentUserId}`]?.emoji) {
    return agentReactions[`user:${currentUserId}`].emoji;
  }

  const whatsappReactions =
    attrs.whatsappReactions || attrs.whatsapp_reactions || {};
  if (whatsappReactions?.business?.emoji) {
    return whatsappReactions.business.emoji;
  }

  const telegramReactions =
    attrs.telegramReactions || attrs.telegram_reactions || {};
  if (Array.isArray(telegramReactions?.results)) {
    const chosen = telegramReactions.results.find(item => item?.chosen);
    if (chosen?.reaction?.emoji) {
      return chosen.reaction.emoji;
    }
  }

  return '';
}

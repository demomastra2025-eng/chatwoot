import { describe, it, expect } from 'vitest';
import {
  buildParticipantNameMap,
  extractNormalizedReactions,
  getCurrentUserReactionEmoji,
} from './messageReactions';

describe('messageReactions helpers', () => {
  it('groups WhatsApp reactions and identifies current user reaction', () => {
    const contentAttributes = {
      whatsappReactions: {
        77010000000: { emoji: '❤️', timestamp: 1700000000 },
        business: {
          emoji: '❤️',
          userId: 15,
          userName: 'Айгерим',
          timestamp: 1700000005,
        },
        77020000000: { emoji: '👍', timestamp: 1700000010 },
      },
    };

    const result = extractNormalizedReactions({
      contentAttributes,
      currentUserId: 15,
    });

    expect(result).toEqual([
      {
        key: '❤️',
        emoji: '❤️',
        count: 2,
        reactedByMe: true,
        actors: ['Айгерим'],
        interactive: true,
      },
      {
        key: '👍',
        emoji: '👍',
        count: 1,
        reactedByMe: false,
        actors: [],
        interactive: true,
      },
    ]);
    expect(getCurrentUserReactionEmoji(contentAttributes, 15)).toBe('❤️');
  });

  it('resolves WhatsApp group reaction authors from user_name and participantNameMap without leaking raw JIDs', () => {
    const participantNameMap = buildParticipantNameMap([
      {
        content_attributes: {
          group_sender: {
            id: '77019998877@s.whatsapp.net',
            name: 'Асет К.',
            phone_number: '+77019998877',
          },
        },
      },
    ]);

    const contentAttributes = {
      whatsapp_reactions: {
        '77019998877@s.whatsapp.net': { emoji: '🔥', timestamp: 1700000001 },
        '24536829@lid': {
          emoji: '🔥',
          user_name: 'Ерман Абдулов',
          timestamp: 1700000002,
        },
        '99887766@lid': { emoji: '🔥', timestamp: 1700000003 },
      },
    };

    const result = extractNormalizedReactions({
      contentAttributes,
      participantNameMap,
    });

    expect(result).toHaveLength(1);
    expect(result[0].count).toBe(3);
    expect(result[0].actors).toEqual(['Асет К.', 'Ерман Абдулов']);
  });

  it('normalizes Telegram reactions including recent_reactions authors, variation selectors, and agent_reactions', () => {
    const participantNameMap = buildParticipantNameMap([
      {
        content_attributes: {
          group_sender: {
            id: '148055071',
            name: 'Yerman Abdulov',
            username: 'abduloverman',
          },
        },
      },
    ]);

    const contentAttributes = {
      telegram_reactions: {
        results: [
          { count: 3, chosen: true, reaction: { emoji: '❤' } },
          {
            count: 1,
            chosen: false,
            reaction: { type: 'custom_emoji', custom_emoji_id: '555' },
          },
          { count: 2, chosen: false, reaction: { type: 'paid' } },
        ],
        recent_reactions: [
          {
            peer_id: { type: 'user', id: '148055071' },
            reaction: { type: 'emoji', emoji: '❤️' },
          },
          {
            peer_id: { type: 'user', id: '200001' },
            user_name: 'Айгерим',
            reaction: { type: 'emoji', emoji: '❤' },
          },
          {
            peer_id: { type: 'user', id: '99999999' },
            reaction: { type: 'emoji', emoji: '❤' },
          },
        ],
      },
      agent_reactions: {
        'user:15': {
          emoji: '❤️',
          user_id: 15,
          user_name: 'Оператор Алия',
        },
      },
    };

    const result = extractNormalizedReactions({
      contentAttributes,
      currentUserId: 15,
      participantNameMap,
      t: key => key,
    });

    expect(result).toHaveLength(3);
    expect(result[0]).toMatchObject({
      emoji: '❤',
      count: 3,
      reactedByMe: true,
      actors: ['Yerman Abdulov', 'Айгерим', 'Оператор Алия'],
      interactive: true,
    });
    expect(result[1]).toMatchObject({
      emoji: '✨',
      label: 'CONVERSATION.TELEGRAM.CUSTOM_EMOJI',
      count: 1,
      interactive: false,
    });
    expect(result[2]).toMatchObject({
      emoji: '⭐',
      label: 'CONVERSATION.TELEGRAM.PAID_REACTION',
      count: 2,
      interactive: false,
    });
    expect(getCurrentUserReactionEmoji(contentAttributes, 15)).toBe('❤️');
  });

  it('falls back to agentReactions when channel-specific maps are empty', () => {
    const contentAttributes = {
      agent_reactions: {
        'user:42': {
          emoji: '🙏',
          user_id: 42,
          user_name: 'Оператор Алия',
        },
      },
    };

    const result = extractNormalizedReactions({
      contentAttributes,
      currentUserId: 42,
    });

    expect(result).toEqual([
      {
        key: '🙏',
        emoji: '🙏',
        count: 1,
        reactedByMe: true,
        actors: ['Оператор Алия'],
        interactive: true,
      },
    ]);
    expect(getCurrentUserReactionEmoji(contentAttributes, 42)).toBe('🙏');
  });
});

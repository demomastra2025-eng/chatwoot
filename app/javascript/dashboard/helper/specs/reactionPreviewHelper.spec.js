import { describe, expect, it } from 'vitest';
import enChatlist from 'dashboard/i18n/locale/en/chatlist.json';
import ruChatlist from 'dashboard/i18n/locale/ru/chatlist.json';
import kkChatlist from 'dashboard/i18n/locale/kk/chatlist.json';
import {
  getActiveLastReaction,
  formatReactionPreviewText,
  formatReactionPreviewHtml,
} from '../reactionPreviewHelper';

const createTranslator =
  dict =>
  (key, params = {}) => {
    const raw = key
      .split('.')
      .reduce(
        (acc, part) => (acc && acc[part] !== undefined ? acc[part] : undefined),
        dict
      );
    if (typeof raw !== 'string') return key;
    return raw.replace(/\{(\w+)\}/g, (_, k) =>
      params[k] !== undefined ? String(params[k]) : `{${k}}`
    );
  };

const tRu = createTranslator(ruChatlist);
const tKk = createTranslator(kkChatlist);
const tEn = createTranslator(enChatlist);

describe('reactionPreviewHelper', () => {
  describe('formatReactionPreviewText — exact RU / KK / EN phrasing', () => {
    it('formats outgoing and incoming text reactions in RU, KK, and EN', () => {
      const outgoing = {
        emoji: '❤️',
        is_outgoing: true,
        target_preview: 'Привет',
      };
      const incoming = {
        emoji: '❤️',
        is_outgoing: false,
        target_preview: 'Привет',
      };

      expect(formatReactionPreviewText(outgoing, tRu)).toBe(
        'Вы отреагировали ❤️ на "Привет"'
      );
      expect(formatReactionPreviewText(incoming, tRu)).toBe(
        'Отреагировал(-а) ❤️ на "Привет"'
      );

      expect(
        formatReactionPreviewText({ ...outgoing, target_preview: 'Сәлем' }, tKk)
      ).toBe('Сіз "Сәлем" хабарламасына ❤️ реакция білдірдіңіз');
      expect(
        formatReactionPreviewText({ ...incoming, target_preview: 'Сәлем' }, tKk)
      ).toBe('"Сәлем" хабарламасына ❤️ реакция білдірді');

      expect(
        formatReactionPreviewText({ ...outgoing, target_preview: 'Hello' }, tEn)
      ).toBe('You reacted ❤️ to "Hello"');
      expect(
        formatReactionPreviewText({ ...incoming, target_preview: 'Hello' }, tEn)
      ).toBe('Reacted ❤️ to "Hello"');
    });

    it('formats media-only targets cleanly without empty quotes in RU, KK, and EN', () => {
      expect(
        formatReactionPreviewText(
          { emoji: '❤️', is_outgoing: true, target_media_type: 'photo' },
          tRu
        )
      ).toBe('Вы отреагировали ❤️ на фото');
      expect(
        formatReactionPreviewText(
          { emoji: '👍', is_outgoing: true, target_media_type: 'voice' },
          tRu
        )
      ).toBe('Вы отреагировали 👍 на голосовое сообщение');
      expect(
        formatReactionPreviewText(
          { emoji: '❤️', is_outgoing: false, target_media_type: 'photo' },
          tRu
        )
      ).toBe('Отреагировал(-а) ❤️ на фото');
      expect(
        formatReactionPreviewText(
          { emoji: '👍', is_outgoing: false, target_media_type: 'voice' },
          tRu
        )
      ).toBe('Отреагировал(-а) 👍 на голосовое сообщение');

      expect(
        formatReactionPreviewText(
          { emoji: '❤️', is_outgoing: true, target_media_type: 'photo' },
          tKk
        )
      ).toBe('Сіз фотоға ❤️ реакция білдірдіңіз');
      expect(
        formatReactionPreviewText(
          { emoji: '👍', is_outgoing: true, target_media_type: 'voice' },
          tKk
        )
      ).toBe('Сіз дауыстық хабарламаға 👍 реакция білдірдіңіз');
      expect(
        formatReactionPreviewText(
          { emoji: '❤️', is_outgoing: false, target_media_type: 'photo' },
          tKk
        )
      ).toBe('Фотоға ❤️ реакция білдірді');
      expect(
        formatReactionPreviewText(
          { emoji: '👍', is_outgoing: false, target_media_type: 'voice' },
          tKk
        )
      ).toBe('Дауыстық хабарламаға 👍 реакция білдірді');

      expect(
        formatReactionPreviewText(
          { emoji: '❤️', is_outgoing: true, target_media_type: 'photo' },
          tEn
        )
      ).toBe('You reacted ❤️ to a photo');
      expect(
        formatReactionPreviewText(
          { emoji: '👍', is_outgoing: true, target_media_type: 'voice' },
          tEn
        )
      ).toBe('You reacted 👍 to a voice message');
      expect(
        formatReactionPreviewText(
          { emoji: '❤️', is_outgoing: false, target_media_type: 'photo' },
          tEn
        )
      ).toBe('Reacted ❤️ to a photo');

      // All other media types produce clean non-empty phrases without quotes
      [
        'video',
        'audio',
        'file',
        'sticker',
        'location',
        'contact',
        'ig_reel',
        'story',
        'unknown_kind',
      ].forEach(kind => {
        [tRu, tKk, tEn].forEach(translator => {
          const out = formatReactionPreviewText(
            { emoji: '🔥', is_outgoing: false, target_media_type: kind },
            translator
          );
          expect(out).not.toContain('""');
          expect(out).not.toContain('CHAT_LIST.');
        });
      });
    });

    it('escapes HTML safely in formatReactionPreviewHtml', () => {
      const html = formatReactionPreviewHtml(
        {
          emoji: '👍',
          is_outgoing: false,
          target_preview: '<img src=x onerror=alert(1)>',
        },
        tEn
      );
      expect(html).toContain('&lt;img src=x onerror=alert(1)&gt;');
      expect(html).not.toContain('<img src=x');
    });
  });

  describe('getActiveLastReaction — recency, unreact, deleted, and session invariants', () => {
    const baseMsg = { id: 50, created_at: 1700000100, content: 'Hello' };

    it('returns active reaction when reacted_at >= lastMessage.created_at', () => {
      const chat = {
        last_reaction: {
          emoji: '❤️',
          is_outgoing: false,
          reacted_at: 1700000100,
          message_id: 50,
          after_message_id: 50,
          target_preview: 'Hello',
        },
      };
      expect(getActiveLastReaction(chat, baseMsg)).toMatchObject({
        emoji: '❤️',
        isOutgoing: false,
        reactedAt: 1700000100,
        targetPreview: 'Hello',
      });
    });

    it('preserves reaction across channels when lastMessage is older despite having a higher id, and tie-breaks same-second by after_message_id', () => {
      const crossChannelChat = {
        last_reaction: {
          emoji: '🔥',
          is_outgoing: false,
          reacted_at: 1700000200,
          message_id: 10,
          after_message_id: 10,
          target_preview: 'WA offer',
        },
      };

      // Older sibling-channel message (t=150, id=20 > after_message_id=10) does NOT suppress newer reaction (t=200)
      expect(
        getActiveLastReaction(crossChannelChat, {
          id: 20,
          created_at: 1700000150,
        })
      ).toMatchObject({
        emoji: '🔥',
        reactedAt: 1700000200,
        targetPreview: 'WA offer',
      });

      // Same-second sibling-channel message BEFORE reaction (stamped thread-wide after_message_id=20) keeps reaction
      const sameSecReactionWins = {
        last_reaction: {
          ...crossChannelChat.last_reaction,
          after_message_id: 20,
        },
      };
      expect(
        getActiveLastReaction(sameSecReactionWins, {
          id: 20,
          created_at: 1700000200,
        })
      ).toMatchObject({ emoji: '🔥' });

      // Same-second sibling-channel message AFTER reaction (id=21 > after_message_id=20) suppresses reaction
      expect(
        getActiveLastReaction(sameSecReactionWins, {
          id: 21,
          created_at: 1700000200,
        })
      ).toBeNull();
    });

    it('returns null when a newer message arrives afterwards (later timestamp or higher id in same second)', () => {
      const chat = {
        last_reaction: {
          emoji: '❤️',
          is_outgoing: false,
          reacted_at: 1700000100,
          message_id: 50,
          after_message_id: 50,
          target_preview: 'Hello',
        },
      };

      expect(
        getActiveLastReaction(chat, { id: 51, created_at: 1700000105 })
      ).toBeNull();
      expect(
        getActiveLastReaction(chat, { id: 51, created_at: 1700000100 })
      ).toBeNull();
      expect(
        getActiveLastReaction(chat, {
          echo_id: 'tmp-1',
          status: 'progress',
          created_at: 1700000100,
        })
      ).toBeNull();
    });

    it('returns null for empty emoji, null reaction, pre-session reaction, or locally deleted/private target', () => {
      expect(
        getActiveLastReaction({ last_reaction: null }, baseMsg)
      ).toBeNull();
      expect(
        getActiveLastReaction(
          { last_reaction: { emoji: '  ', reacted_at: 1700000200 } },
          baseMsg
        )
      ).toBeNull();
      expect(
        getActiveLastReaction(
          {
            session_started_at: 1700000300,
            last_reaction: {
              emoji: '👍',
              reacted_at: 1700000200,
              target_preview: 'Old',
            },
          },
          null
        )
      ).toBeNull();
      expect(
        getActiveLastReaction(
          {
            messages: [
              {
                id: 50,
                content_attributes: { deleted: true },
                created_at: 1700000100,
              },
            ],
            last_reaction: {
              emoji: '👍',
              reacted_at: 1700000200,
              message_id: 50,
              target_preview: 'Secret',
            },
          },
          baseMsg
        )
      ).toBeNull();
    });
  });
});

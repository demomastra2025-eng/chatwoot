import { describe, expect, it } from 'vitest';
import {
  applyPageFilters,
  filterByAwaitingReply,
  isConversationAwaitingReply,
} from './helpers';

describe('Awaiting Reply helpers (isConversationAwaitingReply / filterByAwaitingReply)', () => {
  it('returns true for an open conversation whose latest visible message is incoming', () => {
    const chat = {
      status: 'open',
      messages: [
        { id: 1, message_type: 1, private: false, created_at: 100 },
        { id: 2, message_type: 0, private: false, created_at: 200 },
      ],
    };

    expect(isConversationAwaitingReply(chat)).toBe(true);
  });

  it('returns false once a human agent or AI sends a visible outgoing reply', () => {
    const humanReplied = {
      status: 'open',
      messages: [
        { id: 1, message_type: 0, private: false, created_at: 100 },
        {
          id: 2,
          message_type: 1,
          private: false,
          sender_type: 'User',
          created_at: 200,
        },
      ],
    };
    const aiReplied = {
      status: 'open',
      messages: [
        { id: 1, message_type: 0, private: false, created_at: 100 },
        {
          id: 2,
          message_type: 1,
          private: false,
          sender_type: 'AgentBot',
          created_at: 200,
        },
      ],
    };

    expect(isConversationAwaitingReply(humanReplied)).toBe(false);
    expect(isConversationAwaitingReply(aiReplied)).toBe(false);
  });

  it('ignores private notes, activity, and template messages after an incoming message', () => {
    const chat = {
      status: 'open',
      messages: [
        { id: 1, message_type: 0, private: false, created_at: 100 },
        { id: 2, message_type: 1, private: true, created_at: 150 },
        { id: 3, message_type: 2, private: false, created_at: 200 },
        { id: 4, message_type: 3, private: false, created_at: 250 },
      ],
    };

    expect(isConversationAwaitingReply(chat)).toBe(true);
  });

  it('returns false for resolved or snoozed conversations', () => {
    const resolved = {
      status: 'resolved',
      messages: [{ id: 1, message_type: 0, private: false, created_at: 100 }],
    };
    const snoozed = {
      status: 'snoozed',
      messages: [{ id: 1, message_type: 0, private: false, created_at: 100 }],
    };

    expect(isConversationAwaitingReply(resolved)).toBe(false);
    expect(isConversationAwaitingReply(snoozed)).toBe(false);
  });

  it('returns true for an open AI handoff until a human User sends a visible reply after handoff', () => {
    const handedOffChat = {
      status: 'open',
      captain_handoff_applied_at: 1000,
      messages: [
        { id: 1, message_type: 0, private: false, created_at: 990 },
        {
          id: 2,
          message_type: 1,
          private: false,
          sender_type: 'AgentBot',
          created_at: 1005,
        },
      ],
    };
    expect(isConversationAwaitingReply(handedOffChat)).toBe(true);

    const humanAnsweredAfterHandoff = {
      ...handedOffChat,
      messages: [
        ...handedOffChat.messages,
        {
          id: 3,
          message_type: 1,
          private: false,
          sender_type: 'User',
          created_at: 1050,
        },
      ],
    };
    expect(isConversationAwaitingReply(humanAnsweredAfterHandoff)).toBe(false);
  });

  it('enforces filterByAwaitingReply and applyPageFilters when awaitingReply is enabled', () => {
    const incomingChat = {
      status: 'open',
      inbox_id: 1,
      messages: [{ id: 1, message_type: 0, private: false, created_at: 100 }],
    };
    const repliedChat = {
      status: 'open',
      inbox_id: 1,
      messages: [
        { id: 1, message_type: 0, private: false, created_at: 100 },
        {
          id: 2,
          message_type: 1,
          private: false,
          sender_type: 'User',
          created_at: 200,
        },
      ],
    };

    expect(filterByAwaitingReply(true, false, repliedChat)).toBe(true);
    expect(filterByAwaitingReply(true, true, incomingChat)).toBe(true);
    expect(filterByAwaitingReply(true, true, repliedChat)).toBe(false);

    expect(
      applyPageFilters(incomingChat, { status: 'open', awaitingReply: true })
    ).toBe(true);
    expect(
      applyPageFilters(repliedChat, { status: 'open', awaitingReply: true })
    ).toBe(false);
  });

  it('keeps Web Widget chat visible when single serialized message is a template and server sets awaiting_reply: true', () => {
    const webWidgetChat = {
      status: 'open',
      awaiting_reply: true,
      last_incoming_message_at: 100,
      last_outgoing_message_at: 101,
      messages: [{ id: 2, message_type: 3, private: false, created_at: 101 }],
      last_non_activity_message: {
        id: 2,
        message_type: 3,
        private: false,
        created_at: 101,
      },
    };

    expect(isConversationAwaitingReply(webWidgetChat)).toBe(true);
    expect(
      applyPageFilters(webWidgetChat, { status: 'open', awaitingReply: true })
    ).toBe(true);
  });

  it('falls back to last_incoming_message_at vs last_outgoing_message_at when awaiting_reply is absent and only template message is serialized', () => {
    const webWidgetFallback = {
      status: 'open',
      last_incoming_message_at: 100,
      last_outgoing_message_at: null,
      messages: [{ id: 2, message_type: 3, private: false, created_at: 101 }],
    };

    expect(isConversationAwaitingReply(webWidgetFallback)).toBe(true);
  });

  it('respects server awaiting_reply: false for single-message AI handoff truncation when only a later AI message is serialized', () => {
    const truncatedHandoffChat = {
      status: 'open',
      captain_handoff_applied_at: 1000,
      awaiting_reply: false,
      messages: [
        {
          id: 3,
          message_type: 1,
          private: false,
          sender_type: 'AgentBot',
          created_at: 1020,
        },
      ],
    };

    expect(isConversationAwaitingReply(truncatedHandoffChat)).toBe(false);
  });

  it('ignores string-encoded JSON imported_history messages in content_attributes', () => {
    const importedOnlyChat = {
      status: 'open',
      messages: [
        {
          id: 1,
          message_type: 0,
          private: false,
          created_at: 100,
          content_attributes: '{"imported_history":true}',
        },
      ],
    };

    expect(isConversationAwaitingReply(importedOnlyChat)).toBe(false);
  });
});

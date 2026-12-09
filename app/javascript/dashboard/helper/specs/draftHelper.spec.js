import { createStore } from 'vuex';
import draftMessages from 'dashboard/store/modules/draftMessages';
import { REPLY_EDITOR_MODES } from 'dashboard/components/widgets/WootWriter/constants';
import { LOCAL_STORAGE_KEYS } from 'dashboard/constants/localStorage';
import { LocalStorage } from 'shared/helpers/localStorage';
import {
  buildDraftContext,
  buildDraftKey,
  ownsDraftContext,
  isMatchingComposerChatContext,
  isMatchingCopilotContext,
  readOwnedDraft,
  resolveComposerChatContext,
  resolveDraftContactId,
  resolveDraftEntityKind,
  resolveMatchingDraftContext,
} from '../draftHelper';

const createRealDraftStore = (initialRecords = {}) =>
  createStore({
    modules: {
      draftMessages: {
        ...draftMessages,
        state: () => ({
          records: { ...initialRecords },
          replyEditorMode: REPLY_EDITOR_MODES.REPLY,
        }),
      },
    },
  });

describe('draftHelper', () => {
  afterEach(() => {
    LocalStorage.remove(LOCAL_STORAGE_KEYS.DRAFT_MESSAGES);
  });

  it('resolves entity kind and contact id consistently across conversation, thread, and draft dialog', () => {
    const regularChat = {
      id: 42,
      is_communication_thread: false,
      meta: { sender: { id: 20 } },
    };
    const threadChat = {
      id: 42,
      is_communication_thread: true,
      person_contact_id: 10,
      meta: { sender: { id: 10 } },
    };
    const draftDialog = {
      id: 'draft-5',
      is_draft: true,
      is_communication_thread: true,
      person_contact_id: 5,
    };

    expect(resolveDraftEntityKind(regularChat)).toBe('conversation');
    expect(resolveDraftContactId(regularChat)).toBe(20);
    expect(resolveDraftEntityKind(threadChat)).toBe('thread');
    expect(resolveDraftContactId(threadChat)).toBe(10);
    expect(resolveDraftEntityKind(draftDialog)).toBe('draft');
    expect(resolveDraftContactId(draftDialog)).toBe(5);
  });

  it('builds scoped draft keys and verifies full context ownership', () => {
    const key = buildDraftKey({
      conversationId: 42,
      replyType: REPLY_EDITOR_MODES.REPLY,
      entityKind: 'conversation',
      contactId: 20,
    });
    expect(key).toBe('draft-conversation-42-contact-20-REPLY');

    const expected = buildDraftContext({
      accountId: 1,
      userId: 7,
      conversationId: 42,
      replyType: REPLY_EDITOR_MODES.REPLY,
      entityKind: 'conversation',
      contactId: 20,
    });

    expect(ownsDraftContext({ ...expected }, expected)).toBe(true);
    expect(
      ownsDraftContext(
        { ...expected, accountId: '1', contactId: '20' },
        expected
      )
    ).toBe(true);
    expect(ownsDraftContext({ ...expected, accountId: 2 }, expected)).toBe(
      false
    );
    expect(ownsDraftContext({ ...expected, userId: 8 }, expected)).toBe(false);
    expect(
      ownsDraftContext({ ...expected, entityKind: 'thread' }, expected)
    ).toBe(false);
    expect(ownsDraftContext({ ...expected, contactId: 10 }, expected)).toBe(
      false
    );
  });

  it('ignores legacy keys and foreign-owned scoped records, while reading valid scoped drafts', async () => {
    const regularChat = {
      id: 42,
      is_communication_thread: false,
      meta: { sender: { id: 20 } },
    };
    const scopedKey = buildDraftKey({
      conversationId: 42,
      replyType: REPLY_EDITOR_MODES.REPLY,
      entityKind: 'conversation',
      contactId: 20,
    });
    const store = createRealDraftStore({
      'draft-42-REPLY': {
        message: 'Foreign thread reply',
        context: buildDraftContext({
          accountId: 1,
          userId: 7,
          conversationId: 42,
          replyType: REPLY_EDITOR_MODES.REPLY,
          entityKind: 'thread',
          contactId: 10,
        }),
      },
      'draft-42-NOTE': 'Raw legacy note',
    });

    expect(
      readOwnedDraft({
        getRecord: store.getters['draftMessages/getRecord'],
        getMessage: store.getters['draftMessages/get'],
        chat: regularChat,
        replyType: REPLY_EDITOR_MODES.REPLY,
        accountId: 1,
        userId: 7,
      }).message
    ).toBe('');

    await store.dispatch('draftMessages/set', {
      key: scopedKey,
      message: 'Foreign user draft on same key',
      context: buildDraftContext({
        accountId: 1,
        userId: 99,
        conversationId: 42,
        replyType: REPLY_EDITOR_MODES.REPLY,
        entityKind: 'conversation',
        contactId: 20,
      }),
    });

    expect(
      readOwnedDraft({
        getRecord: store.getters['draftMessages/getRecord'],
        getMessage: store.getters['draftMessages/get'],
        chat: regularChat,
        replyType: REPLY_EDITOR_MODES.REPLY,
        accountId: 1,
        userId: 7,
      })
    ).toMatchObject({ owned: false, message: '' });

    await store.dispatch('draftMessages/set', {
      key: scopedKey,
      message: 'Owned scoped reply',
      context: buildDraftContext({
        accountId: 1,
        userId: 7,
        conversationId: 42,
        replyType: REPLY_EDITOR_MODES.REPLY,
        entityKind: 'conversation',
        contactId: 20,
      }),
    });

    expect(
      readOwnedDraft({
        getRecord: store.getters['draftMessages/getRecord'],
        getMessage: store.getters['draftMessages/get'],
        chat: regularChat,
        replyType: REPLY_EDITOR_MODES.REPLY,
        accountId: 1,
        userId: 7,
      })
    ).toMatchObject({
      key: scopedKey,
      owned: true,
      message: 'Owned scoped reply',
    });
  });

  it('matches activeDraftContext only for the exact chat, entityKind, contactId, and reply mode', () => {
    const threadChat = {
      id: 42,
      is_communication_thread: true,
      person_contact_id: 10,
      active_reply_channel_conversation_id: 501,
    };
    const activeContext = {
      chatId: 42,
      targetConversationId: 702,

      entityKind: 'thread',
      contactId: 10,
      replyType: REPLY_EDITOR_MODES.REPLY,
    };

    expect(
      resolveMatchingDraftContext(
        activeContext,
        threadChat,
        REPLY_EDITOR_MODES.REPLY
      )
    ).toEqual(activeContext);

    expect(
      resolveMatchingDraftContext(
        activeContext,
        { ...threadChat, id: 99 },
        REPLY_EDITOR_MODES.REPLY
      )
    ).toBeNull();

    expect(
      resolveMatchingDraftContext(
        activeContext,
        {
          id: 42,
          is_communication_thread: false,
          meta: { sender: { id: 10 } },
        },
        REPLY_EDITOR_MODES.REPLY
      )
    ).toBeNull();

    expect(
      resolveMatchingDraftContext(
        activeContext,
        { ...threadChat, person_contact_id: 20 },
        REPLY_EDITOR_MODES.REPLY
      )
    ).toBeNull();

    expect(
      resolveMatchingDraftContext(
        {
          chatId: 42,
          targetConversationId: 702,

          entityKind: 'thread',
          contactId: 10,
        },
        threadChat,
        REPLY_EDITOR_MODES.NOTE
      )
    ).toBeNull();

    // Rejects context missing entityKind
    expect(
      resolveMatchingDraftContext(
        {
          chatId: 84,
          targetConversationId: 702,

          contactId: 20,
          replyType: REPLY_EDITOR_MODES.REPLY,
        },
        {
          id: 84,
          is_communication_thread: false,
          meta: { sender: { id: 20 } },
        },
        REPLY_EDITOR_MODES.REPLY
      )
    ).toBeNull();

    const origin = resolveComposerChatContext(threadChat);
    expect(origin).toEqual({
      chatId: 42,
      entityKind: 'thread',
      contactId: 10,
    });
    expect(isMatchingComposerChatContext(origin, { ...origin })).toBe(true);
    expect(
      isMatchingComposerChatContext(origin, { ...origin, contactId: 20 })
    ).toBe(false);
    expect(
      isMatchingComposerChatContext(origin, {
        ...origin,
        entityKind: 'conversation',
      })
    ).toBe(false);
    expect(isMatchingComposerChatContext(origin, null)).toBe(false);
  });

  it('validates full copilot composer context tuples strictly across chat, contact, target, and draftKey', () => {
    const origin = {
      chatId: 712,
      entityKind: 'conversation',
      contactId: 91,
      targetConversationId: 712,

      replyType: REPLY_EDITOR_MODES.REPLY,
      draftKey: 'draft-conversation-712-contact-91-REPLY',
    };
    expect(isMatchingCopilotContext(origin, { ...origin })).toBe(true);
    expect(isMatchingCopilotContext(null, null)).toBe(true);
    expect(isMatchingCopilotContext(origin, null)).toBe(false);
    expect(isMatchingCopilotContext(origin, { ...origin, contactId: 93 })).toBe(
      false
    );
    expect(isMatchingCopilotContext(origin, { ...origin, chatId: 84 })).toBe(
      false
    );
    expect(
      isMatchingCopilotContext(origin, { ...origin, entityKind: 'thread' })
    ).toBe(false);
    expect(
      isMatchingCopilotContext(origin, {
        ...origin,
        draftKey: 'draft-conversation-712-contact-91-NOTE',
      })
    ).toBe(false);
    expect(
      isMatchingCopilotContext(origin, {
        ...origin,
        replyType: REPLY_EDITOR_MODES.NOTE,
      })
    ).toBe(false);
  });
});

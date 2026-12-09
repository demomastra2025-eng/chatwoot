import { useCaptain } from '../useCaptain';
import { computed, ref } from 'vue';
import { createStore } from 'vuex';
import { useMapGetter, useStore } from 'dashboard/composables/store';
import conversationsModule from 'dashboard/store/modules/conversations';
import draftMessages from 'dashboard/store/modules/draftMessages';
import types from 'dashboard/store/mutation-types';
import { REPLY_EDITOR_MODES } from 'dashboard/components/widgets/WootWriter/constants';
import { LOCAL_STORAGE_KEYS } from 'dashboard/constants/localStorage';
import { LocalStorage } from 'shared/helpers/localStorage';
import { buildDraftContext, buildDraftKey } from 'dashboard/helper/draftHelper';
import { useAccount } from 'dashboard/composables/useAccount';
import { useConfig } from 'dashboard/composables/useConfig';
import { useI18n } from 'vue-i18n';
import TasksAPI from 'dashboard/api/captain/tasks';
import { useAlert } from 'dashboard/composables';

vi.mock('dashboard/composables', () => ({
  useAlert: vi.fn(),
  useTrack: vi.fn(),
}));
vi.mock('dashboard/composables/store');
vi.mock('dashboard/composables/useAccount');
vi.mock('dashboard/composables/useConfig');
vi.mock('vue-i18n');
vi.mock('dashboard/api/captain/tasks');
vi.mock('dashboard/helper/AnalyticsHelper/index', async importOriginal => {
  const actual = await importOriginal();
  actual.default = {
    track: vi.fn(),
  };
  return actual;
});
vi.mock('dashboard/helper/AnalyticsHelper/events', () => ({
  CAPTAIN_EVENTS: {
    TEST_EVENT: 'captain_test_event',
  },
}));

describe('useCaptain', () => {
  const mockStore = {
    dispatch: vi.fn(),
  };

  beforeEach(() => {
    vi.clearAllMocks();
    useStore.mockReturnValue(mockStore);
    useMapGetter.mockImplementation(getter => {
      const mockValues = {
        'accounts/getUIFlags': { isFetchingLimits: false },
        getSelectedChat: { id: '123' },
        getCurrentAccountId: 1,
        getCurrentUser: { id: 7 },
        getCurrentUserID: 7,
        'draftMessages/getReplyEditorMode': REPLY_EDITOR_MODES.REPLY,
        'draftMessages/getRecord': () => ({
          message: 'Draft message',
          context: buildDraftContext({
            accountId: 1,
            userId: 7,
            conversationId: '123',
            replyType: REPLY_EDITOR_MODES.REPLY,
            entityKind: 'conversation',
          }),
        }),
        'draftMessages/get': () => 'Draft message',
      };
      return { value: mockValues[getter] };
    });
    useI18n.mockReturnValue({ t: vi.fn() });
    useAccount.mockReturnValue({
      isCloudFeatureEnabled: vi.fn().mockReturnValue(true),
      currentAccount: { value: { limits: { captain: {} } } },
    });
    useConfig.mockReturnValue({
      isEnterprise: false,
    });
  });

  it('initializes computed properties correctly', async () => {
    const { captainEnabled, captainTasksEnabled, currentChat, draftMessage } =
      useCaptain();

    expect(captainEnabled.value).toBe(true);
    expect(captainTasksEnabled.value).toBe(true);
    expect(currentChat.value).toEqual({ id: '123' });
    expect(draftMessage.value).toBe('Draft message');
  });

  describe('captainTextImprovementEnabled', () => {
    const mockAccount = ({ tasksFlag = true, captainFeatures } = {}) => {
      useAccount.mockReturnValue({
        isCloudFeatureEnabled: vi.fn().mockReturnValue(tasksFlag),
        currentAccount: {
          value: {
            limits: { captain: {} },
            settings:
              captainFeatures === undefined
                ? {}
                : { captain_features: captainFeatures },
          },
        },
      });
    };

    it('keeps the AI writing tools on when the account never set the switch', () => {
      mockAccount();

      expect(useCaptain().captainTextImprovementEnabled.value).toBe(true);
    });

    it('keeps the AI writing tools on when the switch is on', () => {
      mockAccount({ captainFeatures: { text_improvement: true } });

      expect(useCaptain().captainTextImprovementEnabled.value).toBe(true);
    });

    it('turns the AI writing tools off when an admin switched text improvement off', () => {
      mockAccount({
        captainFeatures: { text_improvement: false, label_suggestion: true },
      });

      const { captainTasksEnabled, captainTextImprovementEnabled } =
        useCaptain();

      expect(captainTextImprovementEnabled.value).toBe(false);
      expect(captainTasksEnabled.value).toBe(true);
    });

    // The old per-feature AI settings switch (2026-01..05) stored editor.
    it('ignores a legacy editor=false stored by the old per-feature switch', () => {
      mockAccount({ captainFeatures: { editor: false } });

      expect(useCaptain().captainTextImprovementEnabled.value).toBe(true);
    });

    it('stays off when the captain_tasks feature flag is off', () => {
      mockAccount({
        tasksFlag: false,
        captainFeatures: { text_improvement: true },
      });

      expect(useCaptain().captainTextImprovementEnabled.value).toBe(false);
    });
  });

  it('returns token limits and dispatches limits fetch in cloud enterprise mode', async () => {
    useAccount.mockReturnValue({
      isCloudFeatureEnabled: vi.fn().mockReturnValue(true),
      isOnChatwootCloud: { value: true },
      currentAccount: {
        value: {
          limits: {
            captain: {
              tokens: {
                total_count: 1200,
                current_available: 900,
                consumed: 300,
                unlimited: false,
              },
            },
          },
        },
      },
    });
    useConfig.mockReturnValue({
      isEnterprise: true,
    });
    mockStore.dispatch.mockResolvedValue();

    const { tokenLimits, fetchLimits } = useCaptain();
    await fetchLimits();

    expect(tokenLimits.value).toEqual({
      totalCount: 1200,
      currentAvailable: 900,
      consumed: 300,
      unlimited: false,
    });
    expect(mockStore.dispatch).toHaveBeenCalledWith('accounts/limits', {
      silent: true,
    });
  });

  it('rewrites content', async () => {
    TasksAPI.rewrite.mockResolvedValue({
      data: { message: 'Rewritten content', follow_up_context: { id: 'ctx1' } },
    });

    const { rewriteContent } = useCaptain();
    const result = await rewriteContent('Original content', 'improve', {});

    expect(TasksAPI.rewrite).toHaveBeenCalledWith(
      {
        content: 'Original content',
        operation: 'improve',
        conversationId: '123',
      },
      undefined
    );
    expect(result).toEqual({
      message: 'Rewritten content',
      followUpContext: { id: 'ctx1' },
    });
  });

  it('summarizes conversation', async () => {
    TasksAPI.summarize.mockResolvedValue({
      data: { message: 'Summary', follow_up_context: { id: 'ctx2' } },
    });

    const { summarizeConversation } = useCaptain();
    const result = await summarizeConversation({});

    expect(TasksAPI.summarize).toHaveBeenCalledWith('123', undefined);
    expect(result).toEqual({
      message: 'Summary',
      followUpContext: { id: 'ctx2' },
    });
  });

  describe('reply suggestion background run', () => {
    const queuedState = {
      suggestion_request_id: 'sr-1',
      status: 'queued',
      reused: false,
      engine: 'agent',
      conversation_id: 123,
      created_at: '2026-10-24T09:12:03Z',
      budget_seconds: 60,
      stale: false,
      progress: null,
      result: null,
    };

    it('starts a run and returns the 202 state without waiting for a draft', async () => {
      TasksAPI.replySuggestion.mockResolvedValue({
        status: 202,
        data: queuedState,
      });

      const { startReplySuggestion } = useCaptain();
      const result = await startReplySuggestion({});

      expect(TasksAPI.replySuggestion).toHaveBeenCalledWith('123', undefined);
      expect(result).toEqual({ state: queuedState });
    });

    it('starts the run for the conversation it is given', async () => {
      TasksAPI.replySuggestion.mockResolvedValue({ data: queuedState });

      const { startReplySuggestion } = useCaptain();
      await startReplySuggestion({ conversationId: 456 });

      expect(TasksAPI.replySuggestion).toHaveBeenCalledWith(456, undefined);
    });

    it('returns the error code and text of a refused request and shows no alert', async () => {
      TasksAPI.replySuggestion.mockRejectedValue({
        response: {
          status: 422,
          data: {
            error: 'В звонке нельзя отправить текст.',
            error_code: 'voice_channel_unsupported',
          },
        },
      });

      const { startReplySuggestion } = useCaptain();
      const result = await startReplySuggestion({});

      expect(result).toEqual({
        errorCode: 'voice_channel_unsupported',
        error: 'В звонке нельзя отправить текст.',
        errorType: 'http_422',
      });
      expect(useAlert).not.toHaveBeenCalled();
    });

    it('returns an error for a transport failure and for a body without a request id', async () => {
      const { startReplySuggestion } = useCaptain();

      TasksAPI.replySuggestion.mockRejectedValueOnce(new Error('Network'));
      expect(await startReplySuggestion({})).toEqual({
        errorCode: null,
        error: null,
        errorType: 'api_error',
      });

      TasksAPI.replySuggestion.mockResolvedValueOnce({
        data: { message: 'old synchronous body' },
      });
      expect(await startReplySuggestion({})).toEqual({
        errorCode: null,
        error: null,
        errorType: 'api_error',
      });
      expect(useAlert).not.toHaveBeenCalled();
    });

    it('reads the latest state of the open conversation', async () => {
      TasksAPI.replySuggestionStatus.mockResolvedValue({
        data: { suggestion: { ...queuedState, status: 'running' } },
      });

      const { getReplySuggestionStatus } = useCaptain();
      const result = await getReplySuggestionStatus();

      expect(TasksAPI.replySuggestionStatus).toHaveBeenCalledWith(
        { conversationId: '123', suggestionRequestId: undefined },
        undefined
      );
      expect(result.suggestion.status).toBe('running');
    });

    it('reads a specific run of a given conversation', async () => {
      TasksAPI.replySuggestionStatus.mockResolvedValue({
        data: { suggestion: queuedState },
      });

      const { getReplySuggestionStatus } = useCaptain();
      await getReplySuggestionStatus({
        conversationId: 456,
        suggestionRequestId: 'sr-1',
      });

      expect(TasksAPI.replySuggestionStatus).toHaveBeenCalledWith(
        { conversationId: 456, suggestionRequestId: 'sr-1' },
        undefined
      );
    });

    it('returns null for an empty answer and flags failures and unknown runs', async () => {
      const { getReplySuggestionStatus } = useCaptain();

      TasksAPI.replySuggestionStatus.mockResolvedValueOnce({
        data: { suggestion: null },
      });
      expect(await getReplySuggestionStatus()).toEqual({ suggestion: null });

      TasksAPI.replySuggestionStatus.mockRejectedValueOnce({
        response: { status: 404 },
      });
      expect(await getReplySuggestionStatus()).toEqual({
        suggestion: null,
        failed: true,
        notFound: true,
      });

      TasksAPI.replySuggestionStatus.mockRejectedValueOnce(new Error('x'));
      expect(await getReplySuggestionStatus()).toEqual({
        suggestion: null,
        failed: true,
        notFound: false,
      });
    });

    it('cancels a run and never throws', async () => {
      const { cancelReplySuggestion } = useCaptain();

      TasksAPI.cancelReplySuggestion.mockResolvedValueOnce({
        data: { suggestion_request_id: 'sr-1', status: 'cancelling' },
      });
      expect(
        await cancelReplySuggestion({ suggestionRequestId: 'sr-1' })
      ).toEqual({ ok: true, status: 'cancelling' });
      expect(TasksAPI.cancelReplySuggestion).toHaveBeenCalledWith({
        conversationId: '123',
        suggestionRequestId: 'sr-1',
      });

      TasksAPI.cancelReplySuggestion.mockRejectedValueOnce(new Error('x'));
      expect(
        await cancelReplySuggestion({
          conversationId: 7,
          suggestionRequestId: 'sr-2',
        })
      ).toEqual({ ok: false });
    });
  });

  it('sends follow-up message', async () => {
    TasksAPI.followUp.mockResolvedValue({
      data: {
        message: 'Follow-up response',
        follow_up_context: { id: 'ctx4' },
      },
    });

    const { followUp } = useCaptain();
    const result = await followUp({
      followUpContext: { id: 'ctx3' },
      message: 'Make it shorter',
    });

    expect(TasksAPI.followUp).toHaveBeenCalledWith(
      {
        followUpContext: { id: 'ctx3' },
        message: 'Make it shorter',
        conversationId: '123',
      },
      undefined
    );
    expect(result).toEqual({
      message: 'Follow-up response',
      followUpContext: { id: 'ctx4' },
    });
  });

  it('processes event and routes to correct method', async () => {
    TasksAPI.summarize.mockResolvedValue({
      data: { message: 'Summary' },
    });
    TasksAPI.replySuggestion.mockResolvedValue({
      data: { suggestion_request_id: 'sr-1', status: 'queued' },
    });
    TasksAPI.rewrite.mockResolvedValue({
      data: { message: 'Rewritten' },
    });

    const { processEvent } = useCaptain();

    // Test summarize
    await processEvent('summarize', '', {});
    expect(TasksAPI.summarize).toHaveBeenCalled();

    // Test reply_suggestion
    await processEvent('reply_suggestion', '', {});
    expect(TasksAPI.replySuggestion).toHaveBeenCalled();

    // Test rewrite (improve)
    await processEvent('improve', 'content', {});
    expect(TasksAPI.rewrite).toHaveBeenCalled();
  });

  describe('scoped draft isolation with real Vuex draftMessages store', () => {
    const setupRealStore = ({
      records = {},
      chat,
      replyMode = REPLY_EDITOR_MODES.REPLY,
      accountId = 1,
      userId = 7,
    }) => {
      const realStore = createStore({
        modules: {
          draftMessages: {
            ...draftMessages,
            state: () => ({
              records: { ...records },
              replyEditorMode: replyMode,
              activeDraftContext: null,
            }),
          },
        },
      });
      const currentChatRef = ref(chat);
      useStore.mockReturnValue(realStore);
      useAccount.mockReturnValue({
        accountId: computed(() => accountId),
        isCloudFeatureEnabled: vi.fn().mockReturnValue(true),
        currentAccount: computed(() => ({
          id: accountId,
          limits: { captain: {} },
        })),
      });
      useMapGetter.mockImplementation(getter => {
        if (getter === 'getSelectedChat') {
          return computed(() => currentChatRef.value);
        }
        if (getter === 'getCurrentAccountId') {
          return computed(() => accountId);
        }
        if (getter === 'getCurrentUser') {
          return computed(() => ({ id: userId }));
        }
        if (getter === 'getCurrentUserID') {
          return computed(() => userId);
        }
        if (getter === 'accounts/getUIFlags') {
          return computed(() => ({ isFetchingLimits: false }));
        }
        return computed(() => realStore.getters[getter]);
      });

      return { realStore, currentChatRef };
    };

    afterEach(() => {
      LocalStorage.remove(LOCAL_STORAGE_KEYS.DRAFT_MESSAGES);
    });

    it('never reads or sends legacy draft-42-REPLY or draft-42-NOTE from another contact thread', async () => {
      const regularConversation = {
        id: 42,
        is_communication_thread: false,
        meta: { sender: { id: 20 } },
      };
      const { realStore } = setupRealStore({
        chat: regularConversation,
        replyMode: REPLY_EDITOR_MODES.REPLY,
        records: {
          'draft-42-REPLY': {
            message: 'Foreign thread reply secret',
            context: buildDraftContext({
              accountId: 1,
              userId: 7,
              conversationId: 42,
              replyType: REPLY_EDITOR_MODES.REPLY,
              entityKind: 'thread',
              contactId: 10,
            }),
          },
          'draft-42-NOTE': 'Foreign raw legacy note secret',
        },
      });

      const { draftMessage, rewriteContent } = useCaptain();

      expect(draftMessage.value).toBe('');
      expect(await rewriteContent('', 'fix_spelling_grammar')).toEqual({
        message: '',
      });
      expect(TasksAPI.rewrite).not.toHaveBeenCalled();

      await realStore.dispatch('draftMessages/setReplyEditorMode', {
        mode: REPLY_EDITOR_MODES.NOTE,
      });

      expect(draftMessage.value).toBe('');
      expect(await rewriteContent('', 'fix_spelling_grammar')).toEqual({
        message: '',
      });
      expect(TasksAPI.rewrite).not.toHaveBeenCalled();
    });

    it('rejects a scoped record owned by a different account or user', async () => {
      const regularConversation = {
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
      setupRealStore({
        chat: regularConversation,
        replyMode: REPLY_EDITOR_MODES.REPLY,
        accountId: 1,
        userId: 7,
        records: {
          [scopedKey]: {
            message: 'Another agent draft',
            context: buildDraftContext({
              accountId: 1,
              userId: 99,
              conversationId: 42,
              replyType: REPLY_EDITOR_MODES.REPLY,
              entityKind: 'conversation',
              contactId: 20,
            }),
          },
        },
      });

      const { draftMessage, rewriteContent } = useCaptain();

      expect(draftMessage.value).toBe('');
      expect(await rewriteContent('', 'fix_spelling_grammar')).toEqual({
        message: '',
      });
      expect(TasksAPI.rewrite).not.toHaveBeenCalled();
    });

    it('reads and passes valid scoped drafts to TasksAPI.rewrite for regular conversation and thread in REPLY and NOTE modes', async () => {
      TasksAPI.rewrite.mockResolvedValue({
        data: { message: 'Fixed text' },
      });

      const regularConversation = {
        id: 42,
        is_communication_thread: false,
        meta: { sender: { id: 20 } },
      };
      const threadConversation = {
        id: 42,
        is_communication_thread: true,
        person_contact_id: 10,
        active_reply_channel_conversation_id: 501,
        meta: { sender: { id: 10 } },
      };

      const { realStore, currentChatRef } = setupRealStore({
        chat: regularConversation,
        replyMode: REPLY_EDITOR_MODES.REPLY,
      });

      await realStore.dispatch('draftMessages/set', {
        key: buildDraftKey({
          conversationId: 42,
          replyType: REPLY_EDITOR_MODES.REPLY,
          entityKind: 'conversation',
          contactId: 20,
        }),
        message: 'Regular reply draft',
        context: buildDraftContext({
          accountId: 1,
          userId: 7,
          conversationId: 42,
          replyType: REPLY_EDITOR_MODES.REPLY,
          entityKind: 'conversation',
          contactId: 20,
        }),
      });
      await realStore.dispatch('draftMessages/set', {
        key: buildDraftKey({
          conversationId: 42,
          replyType: REPLY_EDITOR_MODES.NOTE,
          entityKind: 'conversation',
          contactId: 20,
        }),
        message: 'Regular note draft',
        context: buildDraftContext({
          accountId: 1,
          userId: 7,
          conversationId: 42,
          replyType: REPLY_EDITOR_MODES.NOTE,
          entityKind: 'conversation',
          contactId: 20,
        }),
      });
      await realStore.dispatch('draftMessages/set', {
        key: buildDraftKey({
          conversationId: 42,
          replyType: REPLY_EDITOR_MODES.REPLY,
          entityKind: 'thread',
          contactId: 10,
        }),
        message: 'Thread reply draft',
        context: buildDraftContext({
          accountId: 1,
          userId: 7,
          conversationId: 42,
          replyType: REPLY_EDITOR_MODES.REPLY,
          entityKind: 'thread',
          contactId: 10,
        }),
      });
      await realStore.dispatch('draftMessages/set', {
        key: buildDraftKey({
          conversationId: 42,
          replyType: REPLY_EDITOR_MODES.NOTE,
          entityKind: 'thread',
          contactId: 10,
        }),
        message: 'Thread note draft',
        context: buildDraftContext({
          accountId: 1,
          userId: 7,
          conversationId: 42,
          replyType: REPLY_EDITOR_MODES.NOTE,
          entityKind: 'thread',
          contactId: 10,
        }),
      });

      const { draftMessage, rewriteContent } = useCaptain();

      expect(draftMessage.value).toBe('Regular reply draft');
      await rewriteContent('', 'fix_spelling_grammar');
      expect(TasksAPI.rewrite).toHaveBeenLastCalledWith(
        {
          content: 'Regular reply draft',
          operation: 'fix_spelling_grammar',
          conversationId: 42,
        },
        undefined
      );

      await realStore.dispatch('draftMessages/setReplyEditorMode', {
        mode: REPLY_EDITOR_MODES.NOTE,
      });
      expect(draftMessage.value).toBe('Regular note draft');
      await rewriteContent('', 'fix_spelling_grammar');
      expect(TasksAPI.rewrite).toHaveBeenLastCalledWith(
        {
          content: 'Regular note draft',
          operation: 'fix_spelling_grammar',
          conversationId: 42,
        },
        undefined
      );

      currentChatRef.value = threadConversation;
      await realStore.dispatch('draftMessages/setReplyEditorMode', {
        mode: REPLY_EDITOR_MODES.REPLY,
      });
      expect(draftMessage.value).toBe('Thread reply draft');
      await rewriteContent('', 'fix_spelling_grammar');
      expect(TasksAPI.rewrite).toHaveBeenLastCalledWith(
        {
          content: 'Thread reply draft',
          operation: 'fix_spelling_grammar',
          conversationId: 501,
        },
        undefined
      );

      await realStore.dispatch('draftMessages/setReplyEditorMode', {
        mode: REPLY_EDITOR_MODES.NOTE,
      });
      expect(draftMessage.value).toBe('Thread note draft');
      await rewriteContent('', 'fix_spelling_grammar');
      expect(TasksAPI.rewrite).toHaveBeenLastCalledWith(
        {
          content: 'Thread note draft',
          operation: 'fix_spelling_grammar',
          conversationId: 501,
        },
        undefined
      );
    });

    it('immediately rejects stale activeDraftContext right at real Vuex SET_CURRENT_CHAT_WINDOW and UPDATE_CONVERSATION_CONTACT mutations', async () => {
      const multiChannelThread = {
        id: 42,
        account_id: 1,
        is_communication_thread: true,
        person_contact_id: 10,
        active_reply_channel_conversation_id: 501,
        conversation_ids: [501, 702],
        meta: { sender: { id: 10, name: 'Client 10' } },
      };
      const conv84 = {
        id: 84,
        account_id: 1,
        is_communication_thread: false,
        meta: { sender: { id: 20, name: 'Client 84' } },
      };
      const conv702 = {
        id: 702,
        account_id: 1,
        is_communication_thread: false,

        meta: { sender: { id: 10, name: 'Client 10' } },
      };

      const realStore = createStore({
        getters: {
          getCurrentAccountId: () => 1,
          getCurrentUser: () => ({ id: 7 }),
          getCurrentUserID: () => 7,
        },
        modules: {
          conversations: {
            ...conversationsModule,
            state: () => ({
              ...conversationsModule.state,
              allConversations: [multiChannelThread, conv84, conv702],
            }),
          },
          draftMessages: {
            ...draftMessages,
            state: () => ({
              records: {},
              replyEditorMode: REPLY_EDITOR_MODES.REPLY,
              activeDraftContext: null,
            }),
          },
        },
      });

      realStore.commit(types.SET_CURRENT_CHAT_WINDOW, multiChannelThread);
      useStore.mockReturnValue(realStore);
      useMapGetter.mockImplementation(getter =>
        computed(() => realStore.getters[getter])
      );

      await realStore.dispatch('draftMessages/set', {
        key: buildDraftKey({
          conversationId: 84,
          replyType: REPLY_EDITOR_MODES.REPLY,
          entityKind: 'conversation',
          contactId: 20,
        }),
        message: 'Conv 84 own draft',
        context: buildDraftContext({
          accountId: 1,
          userId: 7,
          conversationId: 84,
          replyType: REPLY_EDITOR_MODES.REPLY,
          entityKind: 'conversation',
          contactId: 20,
        }),
      });
      await realStore.dispatch('draftMessages/set', {
        key: buildDraftKey({
          conversationId: 702,
          replyType: REPLY_EDITOR_MODES.REPLY,
          entityKind: 'conversation',
          contactId: 20,
        }),
        message: 'Conv 702 new contact draft',
        context: buildDraftContext({
          accountId: 1,
          userId: 7,
          conversationId: 702,
          replyType: REPLY_EDITOR_MODES.REPLY,
          entityKind: 'conversation',
          contactId: 20,
        }),
      });

      const { conversationId, draftMessage } = useCaptain();

      await realStore.dispatch('draftMessages/setActiveDraftContext', {
        chatId: 42,
        targetConversationId: 702,

        entityKind: 'thread',
        contactId: 10,
        replyType: REPLY_EDITOR_MODES.REPLY,
      });
      expect(conversationId.value).toBe(702);

      // 1. Real Vuex SET_CURRENT_CHAT_WINDOW switch: stale activeDraftContext is rejected synchronously
      realStore.commit(types.SET_CURRENT_CHAT_WINDOW, conv84);
      expect(conversationId.value).toBe(84);
      expect(draftMessage.value).toBe('Conv 84 own draft');

      // 2. Real Vuex UPDATE_CONVERSATION_CONTACT in-place mutation: stale contactId context is rejected synchronously
      realStore.commit(types.SET_CURRENT_CHAT_WINDOW, conv702);
      await realStore.dispatch('draftMessages/setActiveDraftContext', {
        chatId: 702,
        targetConversationId: 702,

        entityKind: 'conversation',
        contactId: 10,
        replyType: REPLY_EDITOR_MODES.REPLY,
      });
      expect(draftMessage.value).toBe('');

      realStore.commit(types.UPDATE_CONVERSATION_CONTACT, {
        conversationId: 702,
        id: 20,
        name: 'Client 20',
      });
      expect(conversationId.value).toBe(702);
      expect(draftMessage.value).toBe('Conv 702 new contact draft');
    });
  });
});

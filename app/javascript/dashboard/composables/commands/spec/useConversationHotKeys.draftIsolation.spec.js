import { computed, ref } from 'vue';
import { createStore } from 'vuex';
import { useI18n } from 'vue-i18n';
import { useRoute } from 'vue-router';
import { useStore, useMapGetter } from 'dashboard/composables/store';
import { useAccount } from 'dashboard/composables/useAccount';
import { useConfig } from 'dashboard/composables/useConfig';
import { useConversationLabels } from 'dashboard/composables/useConversationLabels';
import { useAgentsList } from 'dashboard/composables/useAgentsList';
import { useCaptain } from 'dashboard/composables/useCaptain';
import { useConversationHotKeys } from '../useConversationHotKeys';
import draftMessages from 'dashboard/store/modules/draftMessages';
import TasksAPI from 'dashboard/api/captain/tasks';
import { emitter } from 'shared/helpers/mitt';
import { CMD_AI_ASSIST } from 'dashboard/helper/commandbar/events';
import { REPLY_EDITOR_MODES } from 'dashboard/components/widgets/WootWriter/constants';
import { LOCAL_STORAGE_KEYS } from 'dashboard/constants/localStorage';
import { LocalStorage } from 'shared/helpers/localStorage';
import { buildDraftContext, buildDraftKey } from 'dashboard/helper/draftHelper';

vi.mock('dashboard/composables/store');
vi.mock('dashboard/composables/useAccount');
vi.mock('dashboard/composables/useConfig');
vi.mock('dashboard/composables/useConversationLabels');
vi.mock('dashboard/composables/useAgentsList');
vi.mock('vue-i18n');
vi.mock('vue-router');
vi.mock('dashboard/api/captain/tasks');

describe('useConversationHotKeys + useCaptain scoped draft integration', () => {
  const ACCOUNT_ID = 1;
  const USER_ID = 7;

  const setupIntegration = ({
    initialRecords = {},
    chat,
    replyMode = REPLY_EDITOR_MODES.REPLY,
  }) => {
    const selectedChat = ref(chat);
    const realStore = createStore({
      modules: {
        draftMessages: {
          ...draftMessages,
          state: () => ({
            records: { ...initialRecords },
            replyEditorMode: replyMode,
            activeDraftContext: null,
          }),
        },
      },
    });

    useStore.mockReturnValue(realStore);
    useMapGetter.mockImplementation(key => {
      if (key === 'getSelectedChat') return computed(() => selectedChat.value);
      if (key === 'getCurrentAccountId') return computed(() => ACCOUNT_ID);
      if (key === 'getCurrentUser') return computed(() => ({ id: USER_ID }));
      if (key === 'getCurrentUserID') return computed(() => USER_ID);
      if (key === 'getContextMenuChatId') return computed(() => null);
      if (key === 'teams/getTeams') return computed(() => []);
      if (key === 'accounts/getUIFlags') {
        return computed(() => ({ isFetchingLimits: false }));
      }
      return computed(() => realStore.getters[key]);
    });
    useAccount.mockReturnValue({
      accountId: computed(() => ACCOUNT_ID),
      isCloudFeatureEnabled: vi.fn().mockReturnValue(true),
      currentAccount: computed(() => ({
        id: ACCOUNT_ID,
        settings: { captain_features: { text_improvement: true } },
        limits: { captain: {} },
      })),
      isOnChatwootCloud: computed(() => false),
    });
    useConfig.mockReturnValue({ isEnterprise: false });
    useI18n.mockReturnValue({ t: vi.fn(key => key) });
    useRoute.mockReturnValue({ name: 'inbox_conversation' });
    useConversationLabels.mockReturnValue({
      activeLabels: computed(() => []),
      inactiveLabels: computed(() => []),
      addLabelToConversation: vi.fn(),
      removeLabelFromConversation: vi.fn(),
    });
    useAgentsList.mockReturnValue({
      agentsList: computed(() => []),
      assignableAgents: computed(() => []),
    });

    return { realStore, selectedChat };
  };

  beforeEach(() => {
    vi.clearAllMocks();
    TasksAPI.rewrite.mockResolvedValue({ data: { message: 'Rewritten' } });
  });

  afterEach(() => {
    emitter.off(CMD_AI_ASSIST);
    LocalStorage.remove(LOCAL_STORAGE_KEYS.DRAFT_MESSAGES);
  });

  it('hides Cmd+K rewrite commands and never sends foreign text when only legacy draft-42-REPLY / draft-42-NOTE exist', async () => {
    const regularConversation = {
      id: 42,
      status: 'open',
      is_communication_thread: false,
      meta: { sender: { id: 20 } },
    };

    const { realStore } = setupIntegration({
      chat: regularConversation,
      replyMode: REPLY_EDITOR_MODES.REPLY,
      initialRecords: {
        'draft-42-REPLY': {
          message: 'Foreign thread reply draft',
          context: buildDraftContext({
            accountId: ACCOUNT_ID,
            userId: USER_ID,
            conversationId: 42,
            replyType: REPLY_EDITOR_MODES.REPLY,
            entityKind: 'thread',
            contactId: 10,
          }),
        },
        'draft-42-NOTE': {
          message: 'Foreign thread note draft',
          context: buildDraftContext({
            accountId: ACCOUNT_ID,
            userId: USER_ID,
            conversationId: 42,
            replyType: REPLY_EDITOR_MODES.NOTE,
            entityKind: 'thread',
            contactId: 10,
          }),
        },
      },
    });

    const { conversationHotKeys } = useConversationHotKeys();
    const captain = useCaptain();

    const aiAssistReply = conversationHotKeys.value.find(
      action => action.id === 'ai_assist'
    );
    expect(aiAssistReply.children).toEqual(['ai-assist-reply_suggestion']);
    expect(
      conversationHotKeys.value.find(
        action => action.id === 'ai-assist-fix_spelling_grammar'
      )
    ).toBeUndefined();

    await captain.processEvent('fix_spelling_grammar');
    expect(TasksAPI.rewrite).not.toHaveBeenCalled();

    await realStore.dispatch('draftMessages/setReplyEditorMode', {
      mode: REPLY_EDITOR_MODES.NOTE,
    });

    const aiAssistNote = conversationHotKeys.value.find(
      action => action.id === 'ai_assist'
    );
    expect(aiAssistNote.children).toEqual(['ai-assist-summarize']);
    expect(
      conversationHotKeys.value.find(
        action => action.id === 'ai-assist-fix_spelling_grammar'
      )
    ).toBeUndefined();

    await captain.processEvent('fix_spelling_grammar');
    expect(TasksAPI.rewrite).not.toHaveBeenCalled();
  });

  it('shows Cmd+K rewrite commands and passes current scoped draft to Captain for regular conversation and thread in REPLY and NOTE modes', async () => {
    const regularConversation = {
      id: 42,
      status: 'open',
      is_communication_thread: false,
      meta: { sender: { id: 20 } },
    };
    const threadConversation = {
      id: 42,
      status: 'open',
      is_communication_thread: true,
      person_contact_id: 10,
      active_reply_channel_conversation_id: 501,
      meta: { sender: { id: 10 } },
    };

    const { realStore, selectedChat } = setupIntegration({
      chat: regularConversation,
      replyMode: REPLY_EDITOR_MODES.REPLY,
    });

    const seedScopedDraft = (entityKind, contactId, replyType, message) =>
      realStore.dispatch('draftMessages/set', {
        key: buildDraftKey({
          conversationId: 42,
          replyType,
          entityKind,
          contactId,
        }),
        message,
        context: buildDraftContext({
          accountId: ACCOUNT_ID,
          userId: USER_ID,
          conversationId: 42,
          replyType,
          entityKind,
          contactId,
        }),
      });

    await seedScopedDraft(
      'conversation',
      20,
      REPLY_EDITOR_MODES.REPLY,
      'Scoped conversation reply'
    );
    await seedScopedDraft(
      'conversation',
      20,
      REPLY_EDITOR_MODES.NOTE,
      'Scoped conversation note'
    );
    await seedScopedDraft(
      'thread',
      10,
      REPLY_EDITOR_MODES.REPLY,
      'Scoped thread reply'
    );
    await seedScopedDraft(
      'thread',
      10,
      REPLY_EDITOR_MODES.NOTE,
      'Scoped thread note'
    );

    const { conversationHotKeys } = useConversationHotKeys();
    const captain = useCaptain();
    const pendingRequests = [];
    emitter.on(CMD_AI_ASSIST, action => {
      pendingRequests.push(captain.processEvent(action));
    });

    const triggerGrammarFix = async () => {
      const grammarAction = conversationHotKeys.value.find(
        action => action.id === 'ai-assist-fix_spelling_grammar'
      );
      expect(grammarAction).toBeDefined();
      grammarAction.handler();
      await Promise.all(pendingRequests.splice(0));
    };

    // 1. Regular conversation REPLY
    await triggerGrammarFix();
    expect(TasksAPI.rewrite).toHaveBeenLastCalledWith(
      {
        content: 'Scoped conversation reply',
        operation: 'fix_spelling_grammar',
        conversationId: 42,
      },
      undefined
    );

    // 2. Regular conversation NOTE
    await realStore.dispatch('draftMessages/setReplyEditorMode', {
      mode: REPLY_EDITOR_MODES.NOTE,
    });
    await triggerGrammarFix();
    expect(TasksAPI.rewrite).toHaveBeenLastCalledWith(
      {
        content: 'Scoped conversation note',
        operation: 'fix_spelling_grammar',
        conversationId: 42,
      },
      undefined
    );

    // 3. Thread REPLY
    selectedChat.value = threadConversation;
    await realStore.dispatch('draftMessages/setReplyEditorMode', {
      mode: REPLY_EDITOR_MODES.REPLY,
    });
    await triggerGrammarFix();
    expect(TasksAPI.rewrite).toHaveBeenLastCalledWith(
      {
        content: 'Scoped thread reply',
        operation: 'fix_spelling_grammar',
        conversationId: 501,
      },
      undefined
    );

    // 4. Thread NOTE
    await realStore.dispatch('draftMessages/setReplyEditorMode', {
      mode: REPLY_EDITOR_MODES.NOTE,
    });
    await triggerGrammarFix();
    expect(TasksAPI.rewrite).toHaveBeenLastCalledWith(
      {
        content: 'Scoped thread note',
        operation: 'fix_spelling_grammar',
        conversationId: 501,
      },
      undefined
    );
  });
});

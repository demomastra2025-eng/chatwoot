import { flushPromises, shallowMount } from '@vue/test-utils';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { reactive, ref } from 'vue';

import ChatList from './ChatList.vue';
import ChatListHeader from './ChatListHeader.vue';
import CallJournalItem from './widgets/conversation/CallJournalItem.vue';
import { FEATURE_FLAGS } from 'dashboard/featureFlags';

const mocks = vi.hoisted(() => ({
  route: null,
  router: null,
  uiSettings: null,
  updateUISettings: null,
  bulkActions: null,
  callsJournalGet: vi.fn(),
}));

vi.mock('dashboard/api/callsJournal', () => ({
  default: {
    get: (...args) => mocks.callsJournalGet(...args),
  },
}));

vi.mock('vue-router', async importOriginal => ({
  ...(await importOriginal()),
  useRoute: () => mocks.route,
  useRouter: () => mocks.router,
}));

vi.mock('dashboard/composables/useUISettings', async importOriginal => ({
  ...(await importOriginal()),
  useUISettings: () => ({
    uiSettings: mocks.uiSettings,
    updateUISettings: updates => mocks.updateUISettings(updates),
  }),
}));

vi.mock(
  'dashboard/composables/chatlist/useBulkActions',
  async importOriginal => ({
    ...(await importOriginal()),
    useBulkActions: () => mocks.bulkActions,
  })
);

vi.mock(
  'dashboard/composables/chatlist/useChatListKeyboardEvents',
  async importOriginal => ({
    ...(await importOriginal()),
    useChatListKeyboardEvents: () => {},
  })
);

vi.mock('shared/composables/useFilter', async importOriginal => ({
  ...(await importOriginal()),
  useFilter: () => ({
    initializeStatusAndAssigneeFilterToModal: () => null,
    initializeInboxTeamAndLabelFilterToModal: () => [],
  }),
}));

vi.mock(
  'dashboard/composables/useConversationRequiredAttributes',
  async importOriginal => ({
    ...(await importOriginal()),
    useConversationRequiredAttributes: () => ({
      checkMissingAttributes: () => ({ hasMissing: false, missing: [] }),
    }),
  })
);

vi.mock('dashboard/stores/crm/references', async importOriginal => ({
  ...(await importOriginal()),
  useCrmReferencesStore: () => ({
    pipelines: [],
    ui: {},
    loadPipelines: () => Promise.resolve(),
  }),
}));

const buildStore = ({
  chats = [],
  stats = {},
  inboxes = [],
  enabledFeatures = [FEATURE_FLAGS.COMMUNICATION_THREADS],
} = {}) => ({
  state: {},
  getters: reactive({
    getCurrentUser: { id: 1, name: 'Agent' },
    getSelectedChat: {},
    getFilteredConversations: [],
    getMineChats: () => chats,
    getAllStatusChats: () => chats,
    getUnAssignedChats: () => chats,
    getParticipatingChats: () => chats,
    getChatListLoadingStatus: false,
    getChatListLoadingError: false,
    getSelectedInbox: null,
    'conversationStats/getStats': stats,
    getAppliedConversationFiltersV2: [],
    'customViews/getConversationCustomViews': [],
    'agents/getAgents': [],
    'teams/getTeams': [],
    'inboxes/getInboxes': inboxes,
    'campaigns/getAllCampaigns': [],
    'labels/getLabels': [],
    getCurrentAccountId: 1,
    'accounts/getAccount': () => ({ id: 1, settings: {} }),
    'accounts/isFeatureEnabledonAccount': (_accountId, flag) =>
      enabledFeatures.includes(flag),
    'contacts/getContact': () => ({}),
    'teams/getTeam': () => ({}),
    getConversationById: () => null,

    'inboxes/getInbox': () => ({}),
    'conversationPage/getCurrentPageFilter': () => 0,
    'conversationPage/getHasEndReached': () => false,
    'attributes/getAttributesByModel': () => [],
  }),
  dispatch: vi.fn(() => Promise.resolve()),
});

const setRoute = ({
  name = 'communication_threads_dashboard',
  params = {},
  query = {},
}) => {
  mocks.route = reactive({ name, params: { accountId: 1, ...params }, query });
};

const storePlugin = store => ({
  install(app) {
    app.config.globalProperties.$store = store;
    app.provide('store', store);
  },
});

const mountChatList = ({ store, props = {} }) =>
  shallowMount(ChatList, {
    props,
    global: {
      plugins: [storePlugin(store)],
      mocks: { $t: key => key },
    },
  });

describe('ChatList Honest Calls Event Journal & All/Missed sub-filter', () => {
  beforeEach(() => {
    mocks.callsJournalGet.mockReset();
    mocks.callsJournalGet.mockResolvedValue({
      data: {
        payload: [
          {
            id: 14785,
            message_id: 14785,
            conversation_id: 1250,
            communication_thread_id: 115,
            direction: 'outbound',
            status: 'cancelled',
            missed: false,
            duration_seconds: 26,
            called_at: 1791388973,
            contact: { id: 1, name: 'Amina', phone_number: '+77071112233' },
          },
          {
            id: 14629,
            message_id: 14629,
            conversation_id: 1295,
            communication_thread_id: 195,
            direction: 'inbound',
            status: 'no_answer',
            missed: true,
            duration_seconds: 0,
            called_at: 1791017091,
            contact: { id: 2, name: 'Timur', phone_number: '+77019998877' },
          },
        ],
        meta: {
          count: 2,
          missed_count: 1,
          page: 1,
          per_page: 25,
          has_more: false,
        },
      },
    });
    mocks.router = {
      push: vi.fn(() => Promise.resolve()),
      replace: vi.fn(() => Promise.resolve()),
    };
    mocks.uiSettings = ref({});
    mocks.updateUISettings = vi.fn(updates => {
      mocks.uiSettings.value = { ...mocks.uiSettings.value, ...updates };
    });
    mocks.bulkActions = {
      selectedConversations: ref([]),
      selectedCount: ref(0),
      selectedInboxes: ref([]),
      allMatchingSelection: ref(null),
      isSelectingAll: ref(false),
      selectionVersion: ref(0),
      selectConversation: () => {},
      deSelectConversation: () => {},
      selectAllConversations: () => {},
      selectAllMatching: () => {},
      setSelectionContext: vi.fn(),
      resetBulkActions: () => {},
      isConversationSelected: () => false,
      onAssignAgent: () => {},
      onAssignLabels: () => {},
      onRemoveLabels: () => {},
      onAssignTeamsForBulk: () => {},
      onUpdateConversations: () => {},
    };
  });

  it('toggles Calls journal via header button, fetches CallsJournalAPI, supports All | Missed, and opens target thread at messageId', async () => {
    setRoute({
      query: { status: 'open', assignee_type: 'all' },
    });
    const store = buildStore({
      stats: { hasCallsStream: true, missedCallsCount: 4 },
    });
    const wrapper = mountChatList({
      store,
      props: { communicationThreadMode: true },
    });
    await flushPromises();

    const header = wrapper.findComponent(ChatListHeader);
    expect(header.props('showCallsAction')).toBe(true);
    expect(header.props('missedCallsCount')).toBe(4);
    expect(wrapper.find('[data-testid="calls-subfilter-tabs"]').exists()).toBe(
      false
    );

    // Click Calls icon in header
    header.vm.$emit('toggleCalls');
    expect(mocks.router.push).toHaveBeenCalledWith(
      expect.objectContaining({
        name: 'communication_threads_dashboard',
        query: expect.objectContaining({
          status: 'open',
          assignee_type: 'all',
          calls_only: 'true',
        }),
      })
    );

    // Activate calls_only=true
    mocks.router.push.mockClear();
    mocks.route.query = {
      status: 'open',
      assignee_type: 'all',
      calls_only: 'true',
    };
    await flushPromises();

    expect(wrapper.find('[data-testid="calls-subfilter-tabs"]').exists()).toBe(
      true
    );
    expect(wrapper.find('[data-testid="calls-journal-list"]').exists()).toBe(
      true
    );
    expect(mocks.callsJournalGet).toHaveBeenCalledWith(
      expect.objectContaining({ page: 1 })
    );

    const items = wrapper.findAllComponents(CallJournalItem);
    expect(items).toHaveLength(2);

    // Clicking a call row navigates to unified thread with ?messageId=<call.message_id>
    items[0].vm.$emit('select', items[0].props('call'));
    expect(mocks.router.push).toHaveBeenCalledWith(
      '/app/accounts/1/communication_threads/115?status=open&calls_only=true&messageId=14785'
    );

    // Switch to Missed sub-filter
    mocks.router.push.mockClear();
    await wrapper
      .get('[data-testid="calls-subfilter-missed"]')
      .trigger('click');
    const missedQuery = mocks.router.push.mock.calls.at(-1)[0].query;
    expect(missedQuery.waiting_for_callback).toBe('true');
    expect(missedQuery.calls_only).toBeUndefined();

    mocks.callsJournalGet.mockClear();
    mocks.route.query = missedQuery;
    await flushPromises();
    expect(mocks.callsJournalGet).toHaveBeenCalledWith(
      expect.objectContaining({ missedOnly: true, page: 1 })
    );

    // Toggle Calls off via header button returns to Chats
    header.vm.$emit('toggleCalls');
    const chatsQuery = mocks.router.push.mock.calls.at(-1)[0].query;
    expect(chatsQuery.calls_only).toBeUndefined();
    expect(chatsQuery.waiting_for_callback).toBeUndefined();
  });
});

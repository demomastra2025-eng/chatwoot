import { flushPromises, shallowMount } from '@vue/test-utils';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { reactive, ref } from 'vue';

import ChatList from './ChatList.vue';
import ChatListHeader from './ChatListHeader.vue';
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
  inboxes = [],
  enabledFeatures = [],
  stats = {},

  folders = [],
} = {}) => ({
  state: {},
  getters: reactive({
    getCurrentUser: { id: 1, name: 'Agent' },
    getSelectedChat: {},
    getFilteredConversations: chats,
    getMineChats: () => chats,
    getAllStatusChats: () => chats,
    getUnAssignedChats: () => chats,
    getParticipatingChats: () => chats,
    getChatListLoadingStatus: false,
    getChatListLoadingError: false,
    getSelectedInbox: null,
    'conversationStats/getStats': stats,
    getAppliedConversationFiltersV2: [],
    'customViews/getConversationCustomViews': folders,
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

const storePlugin = store => ({
  install(app) {
    app.config.globalProperties.$store = store;
    app.provide('store', store);
  },
});

const mountChatList = ({ store, props = {} }) =>
  shallowMount(ChatList, {
    props: {
      showConversationList: true,
      communicationThreadMode: true,
      ...props,
    },
    global: {
      plugins: [storePlugin(store)],
      mocks: { $t: key => key },
    },
  });

const lastListFilters = store =>
  store.dispatch.mock.calls
    .filter(([action]) => action === 'updateChatListFilters')
    .at(-1)?.[1];

describe('ChatList Compact Top-Row Header Redesign (Zero Legacy Strips)', () => {
  beforeEach(() => {
    mocks.callsJournalGet.mockResolvedValue({
      data: {
        payload: [],
        meta: { count: 0, missed_count: 0, has_more: false },
      },
    });
    mocks.route = reactive({
      name: 'communication_threads_dashboard',
      params: { accountId: '1' },
      query: { status: 'open', assignee_type: 'all' },
    });
    mocks.router = {
      push: vi.fn(() => Promise.resolve()),
      replace: vi.fn(() => Promise.resolve()),
    };
    mocks.uiSettings = ref({});
    mocks.updateUISettings = vi.fn();
    mocks.bulkActions = {
      selectedConversations: ref([]),
      selectedCount: ref(0),
      selectedInboxes: ref([]),
      allMatchingSelection: ref(false),
      isSelectingAll: ref(false),
      selectionVersion: ref(0),
      selectConversation: vi.fn(),
      deSelectConversation: vi.fn(),
      selectAllConversations: vi.fn(),
      selectAllMatching: vi.fn(),
      setSelectionContext: vi.fn(),
      resetBulkActions: vi.fn(),
      isConversationSelected: () => false,
      onAssignAgent: vi.fn(),
      onAssignLabels: vi.fn(),
      onRemoveLabels: vi.fn(),
      onAssignTeamsForBulk: vi.fn(),
      onUpdateConversations: vi.fn(),
      onMarkConversationsRead: vi.fn(),
    };
  });

  describe('Legacy strip removal & top-row action props', () => {
    it('never renders legacy segment-tabs or working-tabs strips', () => {
      const store = buildStore({
        inboxes: [{ id: 2, channel_type: 'Channel::Voice' }],
        enabledFeatures: [FEATURE_FLAGS.COMMUNICATION_THREADS],
        stats: {
          hasCallsStream: true,
          missedCallsCount: 3,
          awaitingReplyCount: 6,
        },
      });

      const wrapper = mountChatList({ store });
      expect(
        wrapper.find('[data-testid="conversation-list-segment-tabs"]').exists()
      ).toBe(false);
      expect(
        wrapper.find('[data-testid="chatlist-working-tabs"]').exists()
      ).toBe(false);

      const header = wrapper.findComponent(ChatListHeader);
      expect(header.props('showAwaitingReplyAction')).toBe(true);
      expect(header.props('awaitingReplyCount')).toBe(6);
      expect(header.props('showCallsAction')).toBe(true);
      expect(header.props('missedCallsCount')).toBe(3);
    });

    it('hides the Calls action when calling is unavailable', () => {
      const store = buildStore({
        inboxes: [{ id: 1, channel_type: 'Channel::Whatsapp' }],
        stats: { hasCallsStream: false, missedCallsCount: 0 },
      });

      const wrapper = mountChatList({ store });
      const header = wrapper.findComponent(ChatListHeader);
      expect(header.props('showCallsAction')).toBe(false);

      expect(header.props('showAwaitingReplyAction')).toBe(true);
    });
  });

  describe('Awaiting Reply header toggle & assignee filter', () => {
    it('toggles awaiting_reply=true on and off via header button and keeps live filter accurate', async () => {
      const store = buildStore({
        stats: { allCount: 18, mineCount: 4, awaitingReplyCount: 6 },
      });

      const wrapper = mountChatList({ store });
      await flushPromises();

      const header = wrapper.findComponent(ChatListHeader);
      header.vm.$emit('toggleAwaitingReply');

      expect(mocks.router.push).toHaveBeenCalledWith(
        expect.objectContaining({
          query: expect.objectContaining({
            assignee_type: 'all',
            awaiting_reply: 'true',
          }),
        })
      );

      mocks.route.query = mocks.router.push.mock.calls.at(-1)[0].query;
      await flushPromises();
      expect(lastListFilters(store)).toMatchObject({ awaitingReply: true });
      expect(wrapper.vm.totalConversationCount).toBe(6);

      // Clicking again turns awaiting_reply off
      header.vm.$emit('toggleAwaitingReply');
      const clearedQuery = mocks.router.push.mock.calls.at(-1)[0].query;
      expect(clearedQuery.awaiting_reply).toBeUndefined();
    });

    it('filters conversations live when awaiting_reply=true', async () => {
      const awaitingChat = {
        id: 1,
        status: 'open',
        is_communication_thread: true,
        messages: [
          {
            id: 10,
            message_type: 0,
            private: false,
            created_at: 1700000100,
          },
        ],
      };
      const repliedChat = {
        id: 2,
        status: 'open',
        is_communication_thread: true,
        messages: [
          {
            id: 11,
            message_type: 0,
            private: false,
            created_at: 1700000100,
          },
          {
            id: 12,
            message_type: 1,
            private: false,
            sender_type: 'User',
            created_at: 1700000200,
          },
        ],
      };

      mocks.route.query = {
        status: 'open',
        assignee_type: 'all',
        awaiting_reply: 'true',
      };
      const store = buildStore({ chats: [awaitingChat, repliedChat] });
      const wrapper = mountChatList({ store });
      await flushPromises();

      expect(wrapper.vm.conversationList.map(c => c.id)).toEqual([1]);
    });

    it('keeps Unassigned accessible via the Filter menu assigneeFilterChange event', async () => {
      const store = buildStore();
      const wrapper = mountChatList({ store });
      await flushPromises();

      wrapper
        .findComponent(ChatListHeader)
        .vm.$emit('assigneeFilterChange', 'unassigned');

      expect(mocks.router.push).toHaveBeenCalledWith(
        expect.objectContaining({
          query: expect.objectContaining({
            assignee_type: 'unassigned',
          }),
        })
      );
      expect(
        mocks.router.push.mock.calls.at(-1)[0].query.awaiting_reply
      ).toBeUndefined();
    });

    it('hides Awaiting Reply action inside saved folders', async () => {
      const store = buildStore({
        folders: [{ id: 9, name: 'VIP', query: { payload: [] } }],
      });
      const wrapper = mountChatList({ store, props: { foldersId: 9 } });
      await flushPromises();

      expect(
        wrapper.findComponent(ChatListHeader).props('showAwaitingReplyAction')
      ).toBe(false);
    });
  });

  describe('QA regression fixes (stream query cleanup & atomic filter reset)', () => {
    it('resets status, assignee, sort, unread, and advanced filters atomically in a single router.push', async () => {
      mocks.route.query = {
        status: 'resolved',
        assignee_type: 'unassigned',
        unread: 'true',
        awaiting_reply: 'true',
      };
      const store = buildStore();
      store.getters.getAppliedConversationFiltersV2 = [
        {
          attribute_key: 'status',
          filter_operator: 'equal_to',
          values: ['resolved'],
        },
      ];
      const wrapper = mountChatList({ store });
      await flushPromises();

      wrapper
        .findComponent(ChatListHeader)
        .vm.$emit('basicFilterChange', 'created_at_asc', 'sort');
      await flushPromises();
      mocks.router.push.mockClear();

      wrapper.findComponent(ChatListHeader).vm.$emit('resetFilters');
      await flushPromises();

      expect(mocks.router.push).toHaveBeenCalledTimes(1);
      const resetQuery = mocks.router.push.mock.calls[0][0].query;
      expect(resetQuery.status).toBe('open');
      expect(resetQuery.assignee_type).toBe('all');
      expect(resetQuery.unread).toBeUndefined();
      expect(resetQuery.awaiting_reply).toBeUndefined();
      expect(store.dispatch).toHaveBeenCalledWith('clearConversationFilters');
      expect(store.dispatch).toHaveBeenCalledWith(
        'setChatSortFilter',
        'last_activity_at_desc'
      );
    });
  });
});

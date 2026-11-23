import { flushPromises, shallowMount } from '@vue/test-utils';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { defineComponent, h, reactive, ref } from 'vue';
import { createStore } from 'vuex';

import ChatList from './ChatList.vue';
import ConversationItem from './ConversationItem.vue';
import conversationsModule from 'dashboard/store/modules/conversations';
import types from 'dashboard/store/mutation-types';
import { MESSAGE_TYPE } from 'shared/constants/messages';

const AT_0956 = 1732179360;
const AT_1030 = 1732181400;
const AT_1146 = 1732185960;

const mocks = vi.hoisted(() => ({
  route: null,
  router: null,
  uiSettings: null,
  bulkActions: null,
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
    updateUISettings: vi.fn(),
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

vi.mock('virtua/vue', () => ({
  Virtualizer: defineComponent({
    name: 'Virtualizer',
    props: {
      data: {
        type: Array,
        default: () => [],
      },
    },
    setup(props, { slots }) {
      return () =>
        h(
          'div',
          props.data.map((item, index) => slots.default?.({ item, index }))
        );
    },
  }),
}));

const createRealtimeChatListStore = initialChats => {
  const convState = {
    ...conversationsModule.state,
    allConversations: initialChats,
    listLoadingStatus: false,
    listLoadingError: false,
    chatStatusFilter: 'open',
    chatSortFilter: 'last_activity_at_desc',
    appliedFilters: [],
    attachments: {},
  };

  return createStore({
    modules: {
      conversations: {
        namespaced: false,
        state: () => convState,
        getters: conversationsModule.getters,
        mutations: conversationsModule.mutations,
        actions: {
          ...conversationsModule.actions,
          fetchAllConversations: vi.fn(() => Promise.resolve()),
          fetchCommunicationThreads: vi.fn(() => Promise.resolve()),
          fetchFilteredConversations: vi.fn(() => Promise.resolve()),
        },
      },
      auth: {
        namespaced: false,
        getters: {
          getCurrentUser: () => ({
            id: 1,
            name: 'Agent',
            accounts: [{ id: 1, role: 'administrator', permissions: [] }],
          }),
          getCurrentAccountId: () => 1,
        },
      },
      conversationStats: {
        namespaced: true,
        getters: { getStats: () => ({ allCount: 2 }) },
        actions: { get: vi.fn() },
      },
      customViews: {
        namespaced: true,
        getters: { getConversationCustomViews: () => [] },
      },
      agents: { namespaced: true, getters: { getAgents: () => [] } },
      teams: {
        namespaced: true,
        getters: { getTeams: () => [], getTeam: () => () => ({}) },
      },
      inboxes: {
        namespaced: true,
        getters: { getInboxes: () => [], getInbox: () => () => ({}) },
      },
      campaigns: { namespaced: true, getters: { getAllCampaigns: () => [] } },
      labels: { namespaced: true, getters: { getLabels: () => [] } },
      accounts: {
        namespaced: true,
        getters: {
          getAccount: () => () => ({ id: 1, settings: {} }),
          isFeatureEnabledonAccount: () => () => true,
        },
      },
      contacts: {
        namespaced: true,
        getters: { getContact: () => () => ({}) },
        actions: { setContact: vi.fn() },
      },
      conversationLabels: {
        namespaced: true,
        actions: { setConversationLabel: vi.fn() },
      },
      conversationPage: {
        namespaced: true,
        getters: {
          getCurrentPageFilter: () => () => 1,
          getHasEndReached: () => () => true,
        },
        actions: { setCurrentPage: vi.fn(), reset: vi.fn() },
      },
      attributes: {
        namespaced: true,
        getters: { getAttributesByModel: () => () => [] },
      },
    },
  });
};

const renderedIds = wrapper =>
  wrapper
    .findAllComponents(ConversationItem)
    .map(item => item.props('source').id);

describe('ChatList real-time sorting without F5 reload', () => {
  beforeEach(() => {
    mocks.router = {
      push: vi.fn(() => Promise.resolve()),
      replace: vi.fn(() => Promise.resolve()),
    };
    mocks.uiSettings = ref({});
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
      onMarkConversationsRead: () => {},
    };
  });

  it('reorders regular conversations in real time on incoming/outgoing/template WS messages and ignores private/activity', async () => {
    mocks.route = reactive({
      name: 'home',
      params: { accountId: 1 },
      query: { status: 'open', assignee_type: 'all' },
    });
    const store = createRealtimeChatListStore([
      {
        id: 101,
        status: 'open',
        inbox_id: 5,
        created_at: AT_0956,
        last_activity_at: AT_0956,
        last_non_activity_message: {
          id: 1,
          conversation_id: 101,
          created_at: AT_0956,
          message_type: MESSAGE_TYPE.INCOMING,
        },
        messages: [],
        meta: {},
      },
      {
        id: 102,
        status: 'open',
        inbox_id: 5,
        created_at: AT_1030,
        last_activity_at: AT_1030,
        last_non_activity_message: {
          id: 2,
          conversation_id: 102,
          created_at: AT_1030,
          message_type: MESSAGE_TYPE.INCOMING,
        },
        messages: [],
        meta: {},
      },
    ]);

    const wrapper = shallowMount(ChatList, {
      props: { communicationThreadMode: false },
      global: {
        plugins: [store],
        stubs: { Virtualizer: false },
      },
    });
    await flushPromises();

    expect(renderedIds(wrapper)).toEqual([102, 101]);

    // Private note and activity message on 101 must NOT jump 101 above 102
    store.commit(types.ADD_MESSAGE, {
      id: 10,
      conversation_id: 101,
      created_at: AT_1146,
      message_type: MESSAGE_TYPE.OUTGOING,
      private: true,
    });
    store.commit(types.ADD_MESSAGE, {
      id: 11,
      conversation_id: 101,
      created_at: AT_1146 + 5,
      message_type: MESSAGE_TYPE.ACTIVITY,
    });
    await flushPromises();
    expect(renderedIds(wrapper)).toEqual([102, 101]);

    // Public incoming WS message at 11:46 immediately moves 101 above 102
    store.commit(types.ADD_MESSAGE, {
      id: 12,
      conversation_id: 101,
      created_at: AT_1146 + 10,
      message_type: MESSAGE_TYPE.INCOMING,
      private: false,
    });
    await flushPromises();
    expect(renderedIds(wrapper)).toEqual([101, 102]);
  });

  it('reorders unified communication_threads in real time on both message WS and communication_thread.updated events', async () => {
    mocks.route = reactive({
      name: 'communication_threads_dashboard',
      params: { accountId: 1 },
      query: { status: 'open', assignee_type: 'all' },
    });
    const store = createRealtimeChatListStore([
      {
        id: 201,
        is_communication_thread: true,
        status: 'open',
        inbox_id: 5,
        conversation_ids: [501],
        channels: [{ conversation_id: 501, inbox_id: 5, status: 'open' }],
        created_at: AT_0956,
        updated_at: AT_0956,
        last_activity_at: AT_0956,
        last_non_activity_message: {
          id: 1,
          conversation_id: 501,
          communication_thread_id: 201,
          created_at: AT_0956,
          message_type: MESSAGE_TYPE.INCOMING,
        },
        messages: [],
        meta: {},
      },
      {
        id: 202,
        is_communication_thread: true,
        status: 'open',
        inbox_id: 5,
        conversation_ids: [502],
        channels: [{ conversation_id: 502, inbox_id: 5, status: 'open' }],
        created_at: AT_1030,
        updated_at: AT_1030,
        last_activity_at: AT_1030,
        last_non_activity_message: {
          id: 2,
          conversation_id: 502,
          communication_thread_id: 202,
          created_at: AT_1030,
          message_type: MESSAGE_TYPE.INCOMING,
        },
        messages: [],
        meta: {},
      },
    ]);

    const wrapper = shallowMount(ChatList, {
      props: { communicationThreadMode: true },
      global: {
        plugins: [store],
        stubs: { Virtualizer: false },
      },
    });
    await flushPromises();

    expect(renderedIds(wrapper)).toEqual([202, 201]);

    // Private note via communication_thread.updated must NOT move 201 above 202
    await store.dispatch('updateCommunicationThreadRealtime', {
      id: 201,
      communication_thread_id: 201,
      updated_at: AT_1146,
      last_activity_at: AT_1146,
      last_non_activity_message: {
        id: 1,
        conversation_id: 501,
        communication_thread_id: 201,
        created_at: AT_0956,
        message_type: MESSAGE_TYPE.INCOMING,
      },
      message: {
        id: 20,
        conversation_id: 501,
        communication_thread_id: 201,
        inbox_id: 5,
        created_at: AT_1146,
        message_type: MESSAGE_TYPE.OUTGOING,
        private: true,
      },
    });
    await flushPromises();
    expect(renderedIds(wrapper)).toEqual([202, 201]);

    // Template/public message via communication_thread.updated moves 201 above 202 immediately
    await store.dispatch('updateCommunicationThreadRealtime', {
      id: 201,
      communication_thread_id: 201,
      updated_at: AT_1146 + 10,
      last_activity_at: AT_1146 + 10,
      last_non_activity_message: {
        id: 21,
        conversation_id: 501,
        communication_thread_id: 201,
        created_at: AT_1146 + 10,
        message_type: MESSAGE_TYPE.TEMPLATE,
        private: false,
      },
      message: {
        id: 21,
        conversation_id: 501,
        communication_thread_id: 201,
        inbox_id: 5,
        created_at: AT_1146 + 10,
        message_type: MESSAGE_TYPE.TEMPLATE,
        private: false,
      },
    });
    await flushPromises();
    expect(renderedIds(wrapper)).toEqual([201, 202]);

    // Soft-delete on the same message id via communication_thread.updated updates preview state without reverting
    await store.dispatch('updateCommunicationThreadRealtime', {
      id: 201,
      communication_thread_id: 201,
      updated_at: AT_1146 + 20,
      last_activity_at: AT_1146 + 10,
      channels: [{ conversation_id: 501, inbox_id: 5, status: 'open' }],
      last_non_activity_message: {
        id: 21,
        conversation_id: 501,
        communication_thread_id: 201,
        created_at: AT_1146 + 10,
        message_type: MESSAGE_TYPE.TEMPLATE,
        private: false,
        content: 'This message was deleted',
        content_attributes: { deleted: true },
      },
    });
    await flushPromises();
    expect(
      store.state.conversations.allConversations.find(c => c.id === 201)
        .last_non_activity_message.content
    ).toBe('This message was deleted');

    // Advancing session_started_at with null last_non_activity_message drops 201 below 202 while keeping historical messages in timeline
    await store.dispatch('updateCommunicationThreadRealtime', {
      id: 201,
      communication_thread_id: 201,
      updated_at: AT_1146 + 30,
      last_activity_at: AT_1146 + 30,
      session_started_at: AT_1146 + 30,
      channels: [{ conversation_id: 501, inbox_id: 5, status: 'open' }],
      last_non_activity_message: null,
    });
    await flushPromises();
    expect(renderedIds(wrapper)).toEqual([202, 201]);
    expect(
      store.state.conversations.allConversations
        .find(c => c.id === 201)
        .messages.some(m => m.id === 21 && !m.private)
    ).toBe(true);

    // Deleting/moving the sole public message when session_started_at is cleared and last_non_activity_message is null
    // prunes the deleted current-session message and keeps 201 below 202
    await store.dispatch('updateCommunicationThreadRealtime', {
      id: 201,
      communication_thread_id: 201,
      updated_at: AT_1146 + 40,
      last_activity_at: AT_0956,
      timestamp: AT_0956,
      session_started_at: null,
      channels: [{ conversation_id: 501, inbox_id: 5, status: 'open' }],
      last_non_activity_message: null,
    });
    await flushPromises();
    const thread201 = store.state.conversations.allConversations.find(
      c => c.id === 201
    );
    expect(thread201.last_non_activity_message).toBeNull();
    expect(thread201.lastNonActivityMessage).toBeNull();
    expect(thread201.messages.some(m => m.id === 21 && !m.private)).toBe(false);
    expect(renderedIds(wrapper)).toEqual([202, 201]);
  });
});

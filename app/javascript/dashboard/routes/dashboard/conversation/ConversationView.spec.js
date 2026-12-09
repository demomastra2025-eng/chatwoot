import { describe, expect, it, vi, beforeEach } from 'vitest';
import { nextTick, reactive, watch } from 'vue';
import { flushPromises } from '@vue/test-utils';
import conversations from 'dashboard/store/modules/conversations';
import types from 'dashboard/store/mutation-types';

import ConversationView from './ConversationView.vue';
import { BUS_EVENTS } from 'shared/constants/busEvents';
import { emitter } from 'shared/helpers/mitt';

vi.mock('shared/helpers/mitt', () => ({
  emitter: {
    emit: vi.fn(),
    // The webphone client in the import chain subscribes on load.
    on: vi.fn(),
    off: vi.fn(),
  },
}));

describe('ConversationView', () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  describe('#setActiveChat', () => {
    it('highlights a linked message once when opening the already active conversation', () => {
      const selectedConversation = { id: 42 };
      const context = {
        conversationId: 42,
        communicationThreadMode: false,
        currentChat: { id: 42 },
        findConversation: vi.fn(() => selectedConversation),
        $route: { query: { messageId: '23' } },
        $store: { dispatch: vi.fn() },
      };

      ConversationView.methods.setActiveChat.call(context);

      ConversationView.methods.setActiveChat.call(context);

      expect(context.$store.dispatch).not.toHaveBeenCalled();
      expect(emitter.emit).toHaveBeenCalledTimes(1);
      expect(emitter.emit).toHaveBeenCalledWith(BUS_EVENTS.SCROLL_TO_MESSAGE, {
        messageId: '23',
        highlight: true,
      });
    });
  });

  describe('route selection after the first list completes', () => {
    it.each([2, 1])(
      'opens thread 1 when it replaces cached channel conversation %s without changing list length',
      async cachedConversationId => {
        // The wide Deal panel preloads a channel conversation. Its cleanup
        // releases selection but retains that row in the shared store.
        const state = reactive({
          ...conversations.state,
          allConversations: [{ id: cachedConversationId, messages: [] }],
          selectedChatId: null,
          selectedChatType: null,
        });
        const routeState = reactive({ route: { fullPath: '/threads/1' } });
        const commit = (type, payload) =>
          conversations.mutations[type](state, payload);
        const dispatch = vi.fn((action, payload) => {
          if (action === 'setActiveChat') {
            return conversations.actions.setActiveChat(
              { commit, dispatch, rootState: routeState },
              payload
            );
          }
          return Promise.resolve();
        });
        const stopWatches = [];
        const context = {
          conversationId: '1',
          communicationThreadMode: true,
          isLeavingConversationRoute: false,
          get chatList() {
            return state.allConversations;
          },
          get currentChat() {
            return conversations.getters.getSelectedChat(state);
          },
          $route: { query: {} },
          $store: {
            state: routeState,
            getters: { 'agents/getAgents': [{}] },
            dispatch,
          },
          $watch(source, callback) {
            stopWatches.push(
              watch(
                () =>
                  source.split('.').reduce((value, key) => value[key], context),
                callback
              )
            );
          },
        };
        [
          'initialize',
          'setActiveChat',
          'findConversation',
          'isThreadMode',
          'fetchConversationIfUnavailable',
          'normalizeConversationRoute',
        ].forEach(method => {
          context[method] = ConversationView.methods[method].bind(context);
        });

        try {
          ConversationView.mounted.call(context);
          expect(context.currentChat.id).toBeUndefined();

          // The real first-page mutation changes entity type/identity, but 1
          // row remains 1 row: the chatList.length watcher cannot select it.
          commit(types.REPLACE_ALL_CONVERSATION, [
            { id: 1, is_communication_thread: true, messages: [] },
          ]);
          await nextTick();
          expect(context.chatList).toHaveLength(1);
          ConversationView.methods.onConversationLoad.call(context);
          await flushPromises();

          expect(context.currentChat.id).toBe(1);
          expect(context.currentChat.is_communication_thread).toBe(true);
          expect(dispatch).not.toHaveBeenCalledWith(
            'getCommunicationThread',
            expect.anything()
          );
          expect(dispatch).toHaveBeenCalledWith('setActiveChat', {
            data: expect.objectContaining({
              id: 1,
              is_communication_thread: true,
            }),
            after: undefined,
          });
        } finally {
          stopWatches.forEach(stop => stop());
        }
      }
    );

    it('keeps list completion from reopening the separate person-dialog route', () => {
      const context = {
        conversationId: null,
        personContactId: 42,
        isLeavingConversationRoute: false,
        $store: { dispatch: vi.fn() },
        setActiveChat: vi.fn(),
      };
      context.fetchConversationIfUnavailable =
        ConversationView.methods.fetchConversationIfUnavailable.bind(context);

      ConversationView.methods.onConversationLoad.call(context);

      expect(context.$store.dispatch).not.toHaveBeenCalled();
      expect(context.setActiveChat).not.toHaveBeenCalled();
    });

    it('ignores list completion from a view whose route is leaving', () => {
      const context = {
        isLeavingConversationRoute: true,
        conversationId: '1',
        fetchConversationIfUnavailable: vi.fn(),
        setActiveChat: vi.fn(),
      };

      ConversationView.methods.onConversationLoad.call(context);

      expect(context.fetchConversationIfUnavailable).not.toHaveBeenCalled();
      expect(context.setActiveChat).not.toHaveBeenCalled();
    });
  });

  describe('#shouldShowSidebar', () => {
    const closedPanels = {
      is_contact_sidebar_open: false,
      is_crm_deal_panel_open: false,
      is_scheduling_appointments_panel_open: false,
    };

    it.each(['contact', 'deals', 'appointments'])(
      'opens the route sidebar for an available %s panel',
      activePanel => {
        const context = {
          currentChat: { id: 42 },
          activePanel,
          uiSettings: closedPanels,
        };

        expect(ConversationView.computed.shouldShowSidebar.call(context)).toBe(
          true
        );
      }
    );

    it('keeps the route sidebar closed for an unavailable persisted panel', () => {
      const context = {
        currentChat: { id: 42 },
        activePanel: null,
        uiSettings: { ...closedPanels, is_crm_deal_panel_open: true },
      };

      expect(ConversationView.computed.shouldShowSidebar.call(context)).toBe(
        false
      );
    });

    it('ignores a persisted reminders panel flag', () => {
      const context = {
        currentChat: { id: 42 },
        activePanel: null,
        uiSettings: { ...closedPanels, is_touch_sidebar_open: true },
      };

      expect(ConversationView.computed.shouldShowSidebar.call(context)).toBe(
        false
      );
    });

    it('never opens the sidebar without a selected chat', () => {
      const context = {
        currentChat: {},
        activePanel: 'contact',
        uiSettings: closedPanels,
      };

      expect(ConversationView.computed.shouldShowSidebar.call(context)).toBe(
        false
      );
    });
  });

  describe('panes on a phone', () => {
    const paneContext = (displayType, conversationId) => {
      const context = {
        conversationId,
        uiSettings: { conversation_display_type: displayType },
      };
      context.isOnExpandedLayout =
        ConversationView.computed.isOnExpandedLayout.call(context);
      return context;
    };

    it('shows only the open dialog under the expanded layout', () => {
      const context = paneContext('expanded', 13890);

      expect(context.isOnExpandedLayout).toBe(true);
      expect(ConversationView.computed.showConversationList.call(context)).toBe(
        false
      );
      expect(ConversationView.computed.showMessageView.call(context)).toBe(
        true
      );
    });

    it('shows only the list under the expanded layout when no dialog is open', () => {
      const context = paneContext('expanded', 0);

      expect(ConversationView.computed.showConversationList.call(context)).toBe(
        true
      );
      expect(ConversationView.computed.showMessageView.call(context)).toBe(
        false
      );
    });

    it('shows the list and the dialog side by side under the condensed layout', () => {
      // The desktop layout: a phone must never be left in it.
      const context = paneContext('condensed', 13890);

      expect(ConversationView.computed.showConversationList.call(context)).toBe(
        true
      );
      expect(ConversationView.computed.showMessageView.call(context)).toBe(
        true
      );
    });
  });

  describe('route leave lifecycle', () => {
    it('marks route leave in-flight without blanking out selected chat before unmount', () => {
      const next = vi.fn();
      const context = {
        conversationId: 3889,
        isLeavingConversationRoute: false,
        $store: { dispatch: vi.fn() },
      };

      ConversationView.beforeRouteLeave.call(context, {}, {}, next);

      expect(context.isLeavingConversationRoute).toBe(true);
      expect(context.$store.dispatch).not.toHaveBeenCalledWith(
        'clearSelectedState'
      );
      expect(next).toHaveBeenCalledWith();
    });

    it('clears selected chat state when ConversationView unmounts', () => {
      const context = {
        conversationId: 3889,
        currentChat: { id: 3889 },
        isLeavingConversationRoute: false,
        $store: { dispatch: vi.fn() },
      };

      ConversationView.beforeUnmount.call(context);

      expect(context.isLeavingConversationRoute).toBe(true);
      expect(context.$store.dispatch).toHaveBeenCalledWith(
        'clearSelectedState'
      );
    });

    it('does not replace the route while leaving ConversationView', () => {
      const context = {
        isLeavingConversationRoute: true,
        communicationThreadMode: false,
        conversationId: 3889,
        currentChat: { id: 3889, inbox_id: 7 },
        $route: { name: 'inbox_conversation', params: {}, query: {}, hash: '' },
        $router: { replace: vi.fn() },
      };

      ConversationView.methods.normalizeConversationRoute.call(context);

      expect(context.$router.replace).not.toHaveBeenCalled();
    });
  });

  describe('#mounted', () => {
    it('does not fetch portals on mount and skips agents/get when agents are already loaded', () => {
      const context = {
        initialize: vi.fn(),
        setActiveChat: vi.fn(),
        $watch: vi.fn(),
        $store: {
          getters: {
            'agents/getAgents': [{ id: 1, name: 'Agent' }],
            'agents/getUIFlags': { isFetching: false },
          },
          dispatch: vi.fn(),
        },
      };

      ConversationView.mounted.call(context);

      expect(context.$store.dispatch).not.toHaveBeenCalledWith('agents/get');
      expect(context.$store.dispatch).not.toHaveBeenCalledWith('portals/index');
      expect(context.initialize).toHaveBeenCalledTimes(1);
    });

    it('dispatches agents/get on mount only when agents store is empty and not fetching', () => {
      const context = {
        initialize: vi.fn(),
        setActiveChat: vi.fn(),
        $watch: vi.fn(),
        $store: {
          getters: {
            'agents/getAgents': [],
            'agents/getUIFlags': { isFetching: false },
          },
          dispatch: vi.fn(),
        },
      };

      ConversationView.mounted.call(context);

      expect(context.$store.dispatch).toHaveBeenCalledWith('agents/get');
      expect(context.$store.dispatch).not.toHaveBeenCalledWith('portals/index');
    });
  });

  describe('the dialog of a person', () => {
    const personContext = (overrides = {}) => {
      const context = {
        personContactId: 5,
        conversationId: 0,
        currentChat: {},
        $route: { params: { accountId: 3 }, query: { patientContactId: '8' } },
        $router: { replace: vi.fn() },
        $store: { dispatch: vi.fn() },
        $t: key => key,
        ...overrides,
      };
      Object.assign(context, {
        isChatOfPerson: ConversationView.methods.isChatOfPerson.bind(context),
        isOpenThreadOfPerson:
          ConversationView.methods.isOpenThreadOfPerson.bind(context),
        replaceRouteWithPromotedThread:
          ConversationView.methods.replaceRouteWithPromotedThread.bind(context),
        openPersonDialog:
          ConversationView.methods.openPersonDialog.bind(context),
      });
      return context;
    };

    it('shows the dialog and not the list under the expanded layout', () => {
      const context = {
        personContactId: 5,
        conversationId: 0,
        uiSettings: { conversation_display_type: 'expanded' },
      };
      context.isOnExpandedLayout =
        ConversationView.computed.isOnExpandedLayout.call(context);

      expect(ConversationView.computed.showConversationList.call(context)).toBe(
        false
      );
      expect(ConversationView.computed.showMessageView.call(context)).toBe(
        true
      );
    });

    it('opens the dialog of the person instead of looking for a conversation', () => {
      const context = personContext();

      ConversationView.methods.setActiveChat.call(context);

      expect(context.$store.dispatch).toHaveBeenCalledWith('openPersonDialog', {
        contactId: 5,
      });
    });

    it('goes on to the thread when the person already has a dialog and keeps the query', async () => {
      const context = personContext();
      context.$store.dispatch.mockResolvedValue({ communicationThreadId: 77 });

      await context.openPersonDialog();

      expect(context.$router.replace).toHaveBeenCalledWith({
        name: 'communication_thread_conversation',
        params: { accountId: 3, communication_thread_id: 77 },
        query: { patientContactId: '8' },
      });
    });

    it('stays on the empty screen of a person who has no dialog', async () => {
      const context = personContext();
      context.$store.dispatch.mockResolvedValue({
        communicationThreadId: null,
      });

      await context.openPersonDialog();

      expect(context.$router.replace).not.toHaveBeenCalled();
    });

    it('does not read the draft again when it is the open chat, so failed bubbles stay', async () => {
      const context = personContext({
        currentChat: { id: 'draft-5', is_draft: true, person_contact_id: 5 },
      });

      await context.openPersonDialog();

      expect(context.$store.dispatch).not.toHaveBeenCalled();
    });

    it('ignores the answer for a person the screen has already left', async () => {
      const context = personContext();
      context.$store.dispatch.mockImplementation(async () => {
        context.personContactId = 9;
        return { communicationThreadId: 77 };
      });

      await context.openPersonDialog();

      expect(context.$router.replace).not.toHaveBeenCalled();
    });

    it('replaces the address when the first message made the thread of the person', () => {
      const context = personContext({
        currentChat: {
          id: 77,
          is_communication_thread: true,
          contact_id: 5,
          meta: { sender: { id: 5 } },
        },
      });

      context.replaceRouteWithPromotedThread();

      expect(context.$router.replace).toHaveBeenCalledWith({
        name: 'communication_thread_conversation',
        params: { accountId: 3, communication_thread_id: 77 },
        query: { patientContactId: '8' },
      });
    });

    it('does not replace the address for the draft or for a thread of another person', () => {
      const draft = personContext({
        currentChat: { id: 'draft-5', is_draft: true, person_contact_id: 5 },
      });
      draft.replaceRouteWithPromotedThread();

      const other = personContext({
        currentChat: {
          id: 88,
          is_communication_thread: true,
          contact_id: 6,
          meta: { sender: { id: 6 } },
        },
      });
      other.replaceRouteWithPromotedThread();

      expect(draft.$router.replace).not.toHaveBeenCalled();
      expect(other.$router.replace).not.toHaveBeenCalled();
    });

    it('does not clear the open draft of the person when the list of chats changes', () => {
      const context = personContext({
        currentChat: { id: 'draft-5', is_draft: true, person_contact_id: 5 },
      });

      ConversationView.methods.setActiveChat.call(context);

      expect(context.$store.dispatch).not.toHaveBeenCalledWith(
        'clearSelectedState'
      );
    });
  });

  describe('effectiveCommunicationThreadMode on scoped label/team/folder routes', () => {
    it('resolves thread mode dynamically from account feature flag on conversations_through_label and fetches communication thread', () => {
      const context = {
        communicationThreadMode: false,
        conversationId: '42',
        chatList: [],
        $route: {
          name: 'conversations_through_label',
          params: { accountId: '1', label: 'vip', conversation_id: '42' },
        },
        $store: {
          dispatch: vi.fn(),
          getters: {
            'accounts/isFeatureEnabledonAccount': (accountId, flag) =>
              String(accountId) === '1' && flag === 'communication_threads',
          },
        },
      };
      context.effectiveCommunicationThreadMode =
        ConversationView.computed.effectiveCommunicationThreadMode.call(
          context
        );
      context.isThreadMode = () =>
        ConversationView.methods.isThreadMode.call(context);
      context.findConversation = () =>
        ConversationView.methods.findConversation.call(context);

      expect(context.effectiveCommunicationThreadMode).toBe(true);
      ConversationView.methods.fetchConversationIfUnavailable.call(context);
      expect(context.$store.dispatch).toHaveBeenCalledWith(
        'getCommunicationThread',
        '42'
      );
    });
  });
});

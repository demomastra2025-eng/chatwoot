import commonHelpers from '../../../../helper/commons';
import getters from '../../conversations/getters';
import { MESSAGE_TYPE } from '../../../../../shared/constants/messages';
/*
  Order of conversations in the fixture is as follows:
  - lastActivity: c0 < c3 < c2 < c1
  - createdAt: c3 < c2 < c1 < c0
  - priority: c1 < c2 < c0 < c3
  - waitingSince: c1 > c3 > c0 < c2
*/
import conversations from './conversations.fixtures';

// loads .last() helper
commonHelpers();

describe('#getters', () => {
  describe('#getAllConversations', () => {
    it('returns conversations ordered by latest public non-activity message in descending order if no sort order is available', () => {
      const state = { allConversations: [...conversations] };
      expect(getters.getAllConversations(state)).toEqual([
        conversations[1],
        conversations[2],
        conversations[3],
        conversations[0],
      ]);
    });

    it('returns conversations ordered by latest public non-activity message in descending order if invalid sort order is available', () => {
      const state = {
        allConversations: [...conversations],
        chatSortFilter: 'latest',
      };
      expect(getters.getAllConversations(state)).toEqual([
        conversations[1],
        conversations[2],
        conversations[3],
        conversations[0],
      ]);
    });

    it('returns conversations ordered by latest public non-activity message in descending order if chatStatusFilter = last_activity_at_desc', () => {
      const state = {
        allConversations: [...conversations],
        chatSortFilter: 'last_activity_at_desc',
      };
      expect(getters.getAllConversations(state)).toEqual([
        conversations[1],
        conversations[2],
        conversations[3],
        conversations[0],
      ]);
    });

    it('returns conversations ordered by latest public non-activity message in ascending order if chatStatusFilter = last_activity_at_asc', () => {
      const state = {
        allConversations: [...conversations],
        chatSortFilter: 'last_activity_at_asc',
      };
      expect(getters.getAllConversations(state)).toEqual([
        conversations[0],
        conversations[3],
        conversations[2],
        conversations[1],
      ]);
    });

    it('keeps legacy event activity sorting as an explicit sort option', () => {
      const eventFirstConversation = {
        ...conversations[0],
        last_activity_at: 200,
        last_non_activity_message: { created_at: 1 },
      };
      const messageFirstConversation = {
        ...conversations[1],
        last_activity_at: 100,
        last_non_activity_message: { created_at: 300 },
      };

      expect(
        getters.getAllConversations({
          allConversations: [eventFirstConversation, messageFirstConversation],
          chatSortFilter: 'last_activity_at_desc',
        })
      ).toEqual([messageFirstConversation, eventFirstConversation]);
      expect(
        getters.getAllConversations({
          allConversations: [eventFirstConversation, messageFirstConversation],
          chatSortFilter: 'last_event_activity_at_desc',
        })
      ).toEqual([eventFirstConversation, messageFirstConversation]);
    });

    it('uses thread last_non_activity_message instead of activity-only preview messages for message sorting', () => {
      const eventFirstThread = {
        id: 10,
        is_communication_thread: true,
        created_at: 1,
        last_activity_at: 500,
        last_non_activity_message: { created_at: 100 },
        messages: [{ created_at: 500, message_type: MESSAGE_TYPE.ACTIVITY }],
      };
      const messageFirstThread = {
        id: 11,
        is_communication_thread: true,
        created_at: 1,
        last_activity_at: 200,
        last_non_activity_message: { created_at: 300 },
        messages: [{ created_at: 300, message_type: MESSAGE_TYPE.INCOMING }],
      };

      expect(
        getters.getAllConversations({
          allConversations: [eventFirstThread, messageFirstThread],
          chatSortFilter: 'last_activity_at_desc',
        })
      ).toEqual([messageFirstThread, eventFirstThread]);
      expect(
        getters.getAllConversations({
          allConversations: [eventFirstThread, messageFirstThread],
          chatSortFilter: 'last_event_activity_at_desc',
        })
      ).toEqual([eventFirstThread, messageFirstThread]);
    });

    it('reorders conversations and communication_threads immediately when a newer WS message arrives without mutating apiMessage first', () => {
      const chatAt1030 = {
        id: 1,
        created_at: 1732170000,
        last_activity_at: 1732181400,
        last_non_activity_message: {
          id: 10,
          created_at: 1732181400,
          message_type: MESSAGE_TYPE.INCOMING,
        },
        messages: [],
      };
      const chatWithWsMessageAt1146 = {
        id: 2,
        created_at: 1732170000,
        last_activity_at: 1732185960,
        last_non_activity_message: {
          id: 9,
          created_at: 1732179360,
          message_type: MESSAGE_TYPE.INCOMING,
        },
        messages: [
          {
            id: 20,
            created_at: 1732185960,
            message_type: MESSAGE_TYPE.INCOMING,
            private: false,
          },
        ],
      };

      expect(
        getters
          .getAllConversations({
            allConversations: [chatAt1030, chatWithWsMessageAt1146],
            chatSortFilter: 'last_activity_at_desc',
          })
          .map(chat => chat.id)
      ).toEqual([2, 1]);
    });

    it('returns conversations ordered by createdAt in descending order if chatStatusFilter = created_at_desc', () => {
      const state = {
        allConversations: [...conversations],
        chatSortFilter: 'created_at_desc',
      };
      expect(getters.getAllConversations(state)).toEqual([
        conversations[0],
        conversations[1],
        conversations[2],
        conversations[3],
      ]);
    });

    it('returns conversations ordered by createdAt in ascending order if chatStatusFilter = created_at_asc', () => {
      const state = {
        allConversations: [...conversations],
        chatSortFilter: 'created_at_asc',
      };
      expect(getters.getAllConversations(state)).toEqual([
        conversations[3],
        conversations[2],
        conversations[1],
        conversations[0],
      ]);
    });

    it('returns conversations ordered by priority in descending order if chatStatusFilter = priority_desc', () => {
      const state = {
        allConversations: [...conversations],
        chatSortFilter: 'priority_desc',
      };
      expect(getters.getAllConversations(state)).toEqual([
        conversations[3],
        conversations[0],
        conversations[1],
        conversations[2],
      ]);
    });

    it('returns conversations ordered by priority in ascending order if chatStatusFilter = priority_asc', () => {
      const state = {
        allConversations: [...conversations],
        chatSortFilter: 'priority_asc',
      };
      expect(getters.getAllConversations(state)).toEqual([
        conversations[1],
        conversations[2],
        conversations[0],
        conversations[3],
      ]);
    });

    it('returns conversations ordered by longest waiting if chatStatusFilter = waiting_since_asc', () => {
      const state = {
        allConversations: [...conversations],
        chatSortFilter: 'waiting_since_asc',
      };
      expect(getters.getAllConversations(state)).toEqual([
        conversations[1],
        conversations[3],
        conversations[2],
        conversations[0],
      ]);
    });
  });
  describe('#getConversationSidebarUnreadCounts', () => {
    it('returns authoritative sidebar unread counts from state', () => {
      const sidebarUnreadCounts = {
        all: 5,
        statuses: { open: 2, pending: 3 },
        inboxes: { 10: 5 },
        teams: { 100: 2, 101: 3 },
        labels: { vip: 5, sales: 2 },
      };
      const state = { sidebarUnreadCounts };

      expect(getters.getConversationSidebarUnreadCounts(state)).toEqual(
        sidebarUnreadCounts
      );
    });
  });

  describe('#getUnreadCount', () => {
    it('excludes imported history from object and JSON-string messages', () => {
      const state = {
        selectedChatId: 1,
        allConversations: [
          {
            id: 1,
            agent_last_seen_at: 1,
            messages: [
              { id: 1, message_type: 0, private: false, created_at: 2 },
              {
                id: 2,
                message_type: 0,
                private: false,
                created_at: 2,
                content_attributes: { imported_history: true },
              },
              {
                id: 3,
                message_type: 0,
                private: false,
                created_at: 2,
                content_attributes: '{"imported_history":true}',
              },
            ],
          },
        ],
      };

      expect(getters.getUnreadCount(state)).toBe(1);
    });
  });

  describe('#getUnAssignedChats', () => {
    it('order returns only chats assigned to user', () => {
      const conversationList = [
        {
          id: 1,
          inbox_id: 2,
          status: 1,
          meta: { assignee: { id: 1 } },
          labels: ['sales', 'dev'],
        },
        {
          id: 2,
          inbox_id: 2,
          status: 1,
          meta: {},
          labels: ['dev'],
        },
        {
          id: 11,
          inbox_id: 3,
          status: 1,
          meta: { assignee: { id: 1 } },
          labels: [],
        },
        {
          id: 22,
          inbox_id: 4,
          status: 1,
          meta: { team: { id: 5 } },
          labels: ['sales'],
        },
      ];

      expect(
        getters.getUnAssignedChats({ allConversations: conversationList })({
          status: 1,
        })
      ).toEqual([
        {
          id: 2,
          inbox_id: 2,
          status: 1,
          meta: {},
          labels: ['dev'],
        },
        {
          id: 22,
          inbox_id: 4,
          status: 1,
          meta: { team: { id: 5 } },
          labels: ['sales'],
        },
      ]);
    });
  });

  describe('#getMineChats', () => {
    it('ignores conversations without meta instead of throwing', () => {
      const assignedConversation = {
        id: 1,
        inbox_id: 2,
        status: 'open',
        meta: { assignee: { id: 1 } },
        labels: [],
        last_activity_at: 2,
      };
      const syntheticThread = {
        id: 7,
        status: 'open',
        is_communication_thread: true,
        labels: [],
        last_activity_at: 1,
      };
      const state = {
        allConversations: [syntheticThread, assignedConversation],
        chatSortFilter: 'last_activity_at_desc',
      };
      const rootGetters = { getCurrentUser: { id: 1 } };

      expect(
        getters.getMineChats(state, {}, {}, rootGetters)({ status: 'open' })
      ).toEqual([assignedConversation]);
    });
  });

  describe('#getParticipatingChats', () => {
    const conversationList = [
      { id: 1, inbox_id: 2, status: 1, meta: { assignee: { id: 1 } } },
      { id: 2, inbox_id: 2, status: 1, meta: {} },
      { id: 3, inbox_id: 3, status: 1, meta: { assignee: { id: 2 } } },
    ];

    it('returns all conversations when watchers are not loaded', () => {
      const state = {
        allConversations: conversationList,
        participatingConversationIds: {},
      };
      const rootGetters = {
        getCurrentUser: { id: 1 },
        'conversationWatchers/getByConversationId': () => undefined,
      };
      const result = getters.getParticipatingChats(
        state,
        {},
        {},
        rootGetters
      )({ status: 1 });
      expect(result).toEqual(conversationList);
    });

    it('filters out conversation when watchers loaded and user not participating', () => {
      const state = {
        allConversations: conversationList,
        participatingConversationIds: {},
      };
      const rootGetters = {
        getCurrentUser: { id: 1 },
        'conversationWatchers/getByConversationId': id => {
          if (id === 2) return [{ id: 3 }];
          return undefined;
        },
      };
      const result = getters.getParticipatingChats(
        state,
        {},
        {},
        rootGetters
      )({ status: 1 });
      expect(result).toEqual([conversationList[0], conversationList[2]]);
    });

    it('keeps conversation when watchers loaded and user is participating', () => {
      const state = {
        allConversations: conversationList,
        participatingConversationIds: {},
      };
      const rootGetters = {
        getCurrentUser: { id: 1 },
        'conversationWatchers/getByConversationId': id => {
          if (id === 1) return [{ id: 1 }, { id: 2 }];
          return undefined;
        },
      };
      const result = getters.getParticipatingChats(
        state,
        {},
        {},
        rootGetters
      )({ status: 1 });
      expect(result).toEqual(conversationList);
    });
  });
  describe('#getConversationById', () => {
    it('get conversations based on id', () => {
      const state = {
        allConversations: [
          {
            id: 1,
          },
        ],
      };
      expect(getters.getConversationById(state)(1)).toEqual({ id: 1 });
    });

    it('uses explicit type to disambiguate same-id conversations and threads', () => {
      const conversation = { id: 3, meta: { sender: { id: 1 } } };
      const thread = {
        id: 3,
        is_communication_thread: true,
        meta: { sender: { id: 2 } },
      };
      const state = {
        allConversations: [thread, conversation],
      };

      expect(getters.getConversationById(state)(3, 'conversation')).toEqual(
        conversation
      );
      expect(
        getters.getConversationById(state)(3, 'communication_thread')
      ).toEqual(thread);
    });

    it('uses selected chat type when no explicit type is passed', () => {
      const conversation = { id: 3, meta: { sender: { id: 1 } } };
      const thread = {
        id: 3,
        is_communication_thread: true,
        meta: { sender: { id: 2 } },
      };
      const state = {
        allConversations: [conversation, thread],
        selectedChatId: 3,
        selectedChatType: 'communication_thread',
      };

      expect(getters.getConversationById(state)(3)).toEqual(thread);
    });
  });

  describe('#getSelectedChat', () => {
    it('uses selected chat type to disambiguate communication threads from conversations', () => {
      const conversation = { id: 3, meta: { sender: { id: 1 } } };
      const thread = {
        id: 3,
        is_communication_thread: true,
        meta: { sender: { id: 2 } },
      };
      const state = {
        allConversations: [conversation, thread],
        selectedChatId: 3,
        selectedChatType: 'communication_thread',
      };

      expect(getters.getSelectedChat(state)).toEqual(thread);
    });
  });

  describe('#getAppliedConversationFilters', () => {
    it('getAppliedConversationFilters', () => {
      const filtersList = [
        {
          attribute_key: 'status',
          filter_operator: 'equal_to',
          values: [{ id: 'snoozed', name: 'Snoozed' }],
          query_operator: 'and',
        },
      ];
      const state = {
        appliedFilters: filtersList,
      };
      expect(getters.getAppliedConversationFilters(state)).toEqual(filtersList);
    });
  });

  describe('#getLastEmailInSelectedChat', () => {
    it('Returns cc in last email', () => {
      const state = {};
      const getSelectedChat = {
        messages: [
          {
            message_type: 1,
            content_attributes: {
              email: {
                from: 'why@how.my',
                cc: ['nithin@me.co', 'we@who.why'],
              },
            },
          },
        ],
      };
      expect(
        getters.getLastEmailInSelectedChat(state, { getSelectedChat })
      ).toEqual({
        message_type: 1,
        content_attributes: {
          email: {
            from: 'why@how.my',
            cc: ['nithin@me.co', 'we@who.why'],
          },
        },
      });
    });
  });

  describe('#getSelectedChatAttachments', () => {
    it('Returns attachments in selected chat', () => {
      const attachments = {
        1: [
          { id: 1, file_name: 'test1' },
          { id: 2, file_name: 'test2' },
        ],
      };
      const selectedChatId = 1;
      expect(
        getters.getSelectedChatAttachments({ selectedChatId, attachments })
      ).toEqual([
        { id: 1, file_name: 'test1' },
        { id: 2, file_name: 'test2' },
      ]);
    });
  });

  describe('#getSelectedChatAttachmentsTotal', () => {
    it('returns the real total of the selected chat', () => {
      const state = { selectedChatId: 1, attachmentTotals: { 1: 240, 2: 3 } };
      expect(getters.getSelectedChatAttachmentsTotal(state)).toBe(240);
    });

    it('returns 0 while the total is not known', () => {
      expect(
        getters.getSelectedChatAttachmentsTotal({
          selectedChatId: 1,
          attachmentTotals: {},
        })
      ).toBe(0);
      expect(
        getters.getSelectedChatAttachmentsTotal({ selectedChatId: 1 })
      ).toBe(0);
    });
  });

  describe('#getSelectedChatAttachmentsLoaded', () => {
    it('returns true when attachments have been fetched for the selected chat', () => {
      const state = {
        selectedChatId: 1,
        attachments: { 1: [] },
        fullyLoadedAttachments: { 1: true },
      };
      expect(getters.getSelectedChatAttachmentsLoaded(state)).toBe(true);
    });

    it('returns true when the fetched attachment list is non-empty', () => {
      const state = {
        selectedChatId: 1,
        attachments: { 1: [{ id: 1, file_name: 'test' }] },
        fullyLoadedAttachments: { 1: true },
      };
      expect(getters.getSelectedChatAttachmentsLoaded(state)).toBe(true);
    });

    it('returns false for a partial list built from new or sent messages only', () => {
      // ADD_CONVERSATION_ATTACHMENTS creates attachments[id] for a message
      // that arrives while the chat is open; that is not the chat's full list.
      const state = {
        selectedChatId: 1,
        attachments: { 1: [{ id: 9, file_name: 'new-photo' }] },
        fullyLoadedAttachments: {},
      };
      expect(getters.getSelectedChatAttachmentsLoaded(state)).toBe(false);
    });

    it('returns false when attachments have not been fetched yet', () => {
      const state = { selectedChatId: 1, attachments: {} };
      expect(getters.getSelectedChatAttachmentsLoaded(state)).toBe(false);
    });

    it('returns false when no chat is selected', () => {
      const state = { selectedChatId: null, attachments: {} };
      expect(getters.getSelectedChatAttachmentsLoaded(state)).toBe(false);
    });

    it('isolates attachments, totals, and loaded state between a communication thread and conversation sharing the same numeric id', () => {
      const state = {
        selectedChatId: 501,
        selectedChatType: 'communication_thread',
        allConversations: [
          { id: 501, is_communication_thread: true, conversation_ids: [888] },
          { id: 501, is_communication_thread: false },
        ],
        attachments: {
          'communication_thread:501': [],
          'conversation:501': [{ id: 901, file_name: 'foreign.pdf' }],
        },
        attachmentTotals: {
          'communication_thread:501': 0,
          'conversation:501': 1,
        },
        fullyLoadedAttachments: {
          'communication_thread:501': true,
          'conversation:501': false,
        },
      };

      expect(getters.getSelectedChatAttachments(state)).toEqual([]);
      expect(getters.getSelectedChatAttachmentsTotal(state)).toBe(0);
      expect(getters.getSelectedChatAttachmentsLoaded(state)).toBe(true);

      state.selectedChatType = 'conversation';
      expect(getters.getSelectedChatAttachments(state)).toEqual([
        { id: 901, file_name: 'foreign.pdf' },
      ]);
      expect(getters.getSelectedChatAttachmentsTotal(state)).toBe(1);
      expect(getters.getSelectedChatAttachmentsLoaded(state)).toBe(false);
    });
  });

  describe('#getContextMenuChatId', () => {
    it('returns the context menu chat id', () => {
      const state = { contextMenuChatId: 1 };
      expect(getters.getContextMenuChatId(state)).toEqual(1);
    });
  });

  describe('#getContextMenuChatType', () => {
    it('returns the context menu chat type', () => {
      const state = { contextMenuChatType: 'communication_thread' };
      expect(getters.getContextMenuChatType(state)).toEqual(
        'communication_thread'
      );
    });
  });

  describe('#getChatListFilters', () => {
    it('get chat list filters', () => {
      const conversationFilters = {
        inboxId: 1,
        assigneeType: 'me',
        status: 'open',
        sortBy: 'created_at',
        page: 1,
        labels: ['label'],
        teamId: 1,
        conversationType: 'mention',
      };
      const state = { conversationFilters: conversationFilters };
      expect(getters.getChatListFilters(state)).toEqual(conversationFilters);
    });
  });

  describe('#getAppliedConversationFiltersQuery', () => {
    it('get applied conversation filters query', () => {
      const filtersList = [
        {
          attribute_key: 'status',
          filter_operator: 'equal_to',
          values: [{ id: 'snoozed', name: 'Snoozed' }],
          query_operator: 'and',
        },
      ];
      const state = { appliedFilters: filtersList };
      expect(getters.getAppliedConversationFiltersQuery(state)).toEqual({
        payload: [
          {
            attribute_key: 'status',
            filter_operator: 'equal_to',
            query_operator: undefined,
            values: ['snoozed'],
          },
        ],
      });
    });
  });

  describe('#getCopilotAssistant', () => {
    it('get copilot assistant', () => {
      const state = {
        copilotAssistant: {
          id: 1,
          name: 'Assistant',
          description: 'Assistant description',
        },
      };
      expect(getters.getCopilotAssistant(state)).toEqual({
        id: 1,
        name: 'Assistant',
        description: 'Assistant description',
      });
    });
  });

  describe('#getFilteredConversations', () => {
    const mockConversations = [
      {
        id: 1,
        status: 'open',
        meta: { assignee: { id: 1 } },
        last_activity_at: 1000,
        last_non_activity_message: { created_at: 1000 },
      },
      {
        id: 2,
        status: 'open',
        meta: { current_user_participant: true },
        last_activity_at: 2000,
        last_non_activity_message: { created_at: 2000 },
      },
      {
        id: 3,
        status: 'resolved',
        meta: { assignee: { id: 2 } },
        last_activity_at: 3000,
        last_non_activity_message: { created_at: 3000 },
      },
    ];

    const mockRootGetters = {
      getCurrentUser: {
        id: 1,
        accounts: [{ id: 1, role: 'agent', permissions: [] }],
      },
      getCurrentAccountId: 1,
    };

    it('filters conversations based on role permissions for administrator', () => {
      const state = {
        allConversations: mockConversations,
        chatSortFilter: 'last_activity_at_desc',
        appliedFilters: [],
      };

      const rootGetters = {
        ...mockRootGetters,
        getCurrentUser: {
          ...mockRootGetters.getCurrentUser,
          accounts: [{ id: 1, role: 'administrator', permissions: [] }],
        },
      };

      const result = getters.getFilteredConversations(
        state,
        {},
        {},
        rootGetters
      );

      expect(result).toEqual([
        mockConversations[2],
        mockConversations[1],
        mockConversations[0],
      ]);
    });

    it('filters conversations based on role permissions for agent', () => {
      const state = {
        allConversations: mockConversations,
        chatSortFilter: 'last_activity_at_desc',
        appliedFilters: [],
      };

      const rootGetters = {
        ...mockRootGetters,
        getCurrentUser: {
          ...mockRootGetters.getCurrentUser,
          accounts: [{ id: 1, role: 'agent', permissions: [] }],
        },
      };

      const result = getters.getFilteredConversations(
        state,
        {},
        {},
        rootGetters
      );

      expect(result).toEqual([
        mockConversations[2],
        mockConversations[1],
        mockConversations[0],
      ]);
    });

    it('filters conversations for custom role with conversation_manage permission', () => {
      const state = {
        allConversations: mockConversations,
        chatSortFilter: 'last_activity_at_desc',
        appliedFilters: [],
      };

      const rootGetters = {
        ...mockRootGetters,
        getCurrentUser: {
          ...mockRootGetters.getCurrentUser,
          accounts: [
            {
              id: 1,
              custom_role_id: 5,
              permissions: ['conversation_manage'],
            },
          ],
        },
      };

      const result = getters.getFilteredConversations(
        state,
        {},
        {},
        rootGetters
      );

      expect(result).toEqual([
        mockConversations[2],
        mockConversations[1],
        mockConversations[0],
      ]);
    });

    it('filters conversations for custom role with conversation_unassigned_manage permission', () => {
      const state = {
        allConversations: mockConversations,
        chatSortFilter: 'last_activity_at_desc',
        appliedFilters: [],
      };

      const rootGetters = {
        ...mockRootGetters,
        getCurrentUser: {
          ...mockRootGetters.getCurrentUser,
          accounts: [
            {
              id: 1,
              custom_role_id: 5,
              permissions: ['conversation_unassigned_manage'],
            },
          ],
        },
      };

      const result = getters.getFilteredConversations(
        state,
        {},
        {},
        rootGetters
      );

      // Should include conversation assigned to user (id: 1) and unassigned conversation
      expect(result).toEqual([mockConversations[1], mockConversations[0]]);
    });

    it('filters conversations for custom role with conversation_participating_manage permission', () => {
      const state = {
        allConversations: mockConversations,
        chatSortFilter: 'last_activity_at_desc',
        appliedFilters: [],
      };

      const rootGetters = {
        ...mockRootGetters,
        getCurrentUser: {
          ...mockRootGetters.getCurrentUser,
          accounts: [
            {
              id: 1,
              custom_role_id: 5,
              permissions: ['conversation_participating_manage'],
            },
          ],
        },
      };

      const result = getters.getFilteredConversations(
        state,
        {},
        {},
        rootGetters
      );

      // Should include conversations assigned to the user and where the user participates
      expect(result).toEqual([mockConversations[1], mockConversations[0]]);
    });

    it('filters conversations for custom role with no permissions', () => {
      const state = {
        allConversations: mockConversations,
        chatSortFilter: 'last_activity_at_desc',
        appliedFilters: [],
      };

      const rootGetters = {
        ...mockRootGetters,
        getCurrentUser: {
          ...mockRootGetters.getCurrentUser,
          accounts: [
            {
              id: 1,
              custom_role_id: 5,
              permissions: [],
            },
          ],
        },
      };

      const result = getters.getFilteredConversations(
        state,
        {},
        {},
        rootGetters
      );

      // Should return empty array as user has no permissions
      expect(result).toEqual([]);
    });

    it('applies filters and role permissions together', () => {
      const state = {
        allConversations: mockConversations,
        chatSortFilter: 'last_activity_at_desc',
        appliedFilters: [
          {
            attribute_key: 'status',
            filter_operator: 'equal_to',
            values: ['open'],
            query_operator: 'and',
          },
        ],
      };

      const rootGetters = {
        ...mockRootGetters,
        getCurrentUser: {
          ...mockRootGetters.getCurrentUser,
          accounts: [
            {
              id: 1,
              custom_role_id: 5,
              permissions: ['conversation_participating_manage'],
            },
          ],
        },
      };

      const result = getters.getFilteredConversations(
        state,
        {},
        {},
        rootGetters
      );

      // Should include open conversations assigned to the user and where the user participates
      expect(result).toEqual([mockConversations[1], mockConversations[0]]);
    });

    it('returns empty array when no conversations match filters', () => {
      const state = {
        allConversations: mockConversations,
        chatSortFilter: 'last_activity_at_desc',
        appliedFilters: [
          {
            attribute_key: 'status',
            filter_operator: 'equal_to',
            values: ['pending'],
            query_operator: 'and',
          },
        ],
      };

      const result = getters.getFilteredConversations(
        state,
        {},
        {},
        mockRootGetters
      );

      expect(result).toEqual([]);
    });

    it('sorts filtered conversations according to chatSortFilter', () => {
      const state = {
        allConversations: mockConversations,
        chatSortFilter: 'last_activity_at_asc',
        appliedFilters: [],
      };

      const result = getters.getFilteredConversations(
        state,
        {},
        {},
        mockRootGetters
      );

      expect(result).toEqual([
        mockConversations[0],
        mockConversations[1],
        mockConversations[2],
      ]);
    });
  });
});

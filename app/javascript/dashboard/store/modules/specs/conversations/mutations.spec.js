import { describe } from 'vitest';
import types from '../../../mutation-types';
import { mutations } from '../../conversations';

vi.mock('shared/helpers/mitt', () => ({
  emitter: {
    emit: vi.fn(),
    on: vi.fn(),
    off: vi.fn(),
  },
}));

import { emitter } from 'shared/helpers/mitt';

describe('#mutations', () => {
  describe('#EMPTY_ALL_CONVERSATION', () => {
    it('empty conversations', () => {
      const state = { allConversations: [{ id: 1 }], selectedChatId: 1 };
      mutations[types.EMPTY_ALL_CONVERSATION](state);
      expect(state.allConversations).toEqual([]);
      expect(state.selectedChatId).toEqual(null);
    });
  });

  describe('#UPDATE_MESSAGE_UNREAD_COUNT', () => {
    it('mark conversation as read', () => {
      const state = { allConversations: [{ id: 1 }] };
      const lastSeen = new Date().getTime() / 1000;
      mutations[types.UPDATE_MESSAGE_UNREAD_COUNT](state, { id: 1, lastSeen });
      expect(state.allConversations).toEqual([
        { id: 1, agent_last_seen_at: lastSeen, unread_count: 0 },
      ]);
    });

    it('doesnot send any mutation if chat doesnot exist', () => {
      const state = { allConversations: [] };
      const lastSeen = new Date().getTime() / 1000;
      mutations[types.UPDATE_MESSAGE_UNREAD_COUNT](state, { id: 1, lastSeen });
      expect(state.allConversations).toEqual([]);
    });
    it('updates communication thread channel unread metadata', () => {
      const state = {
        allConversations: [
          {
            id: 7,
            is_communication_thread: true,
            channels: [
              { conversation_id: 11, agent_last_seen_at: 1, unread_count: 3 },
              { conversation_id: 12, agent_last_seen_at: 1, unread_count: 4 },
            ],
          },
        ],
      };

      mutations[types.UPDATE_MESSAGE_UNREAD_COUNT](state, {
        id: 7,
        lastSeen: 123,
        unreadCount: 1,
        conversationType: 'communication_thread',
        channels: [
          { conversation_id: 11, agent_last_seen_at: 123, unread_count: 0 },
        ],
      });

      expect(state.allConversations[0]).toEqual({
        id: 7,
        is_communication_thread: true,
        agent_last_seen_at: 123,
        unread_count: 1,
        channels: [
          { conversation_id: 11, agent_last_seen_at: 123, unread_count: 0 },
          { conversation_id: 12, agent_last_seen_at: 1, unread_count: 4 },
        ],
      });
    });
  });

  describe('#CLEAR_CURRENT_CHAT_WINDOW', () => {
    it('clears current chat window', () => {
      const state = { selectedChatId: 1 };
      mutations[types.CLEAR_CURRENT_CHAT_WINDOW](state);
      expect(state.selectedChatId).toEqual(null);
    });
  });

  describe('#ASSIGN_TEAM', () => {
    it('clears current chat window', () => {
      const state = { allConversations: [{ id: 1, meta: {} }] };
      mutations[types.UPDATE_CONVERSATION_LAST_ACTIVITY](state, {
        lastActivityAt: 1602256198,
        conversationId: 1,
      });

      expect(state.allConversations).toEqual([
        { id: 1, meta: {}, last_activity_at: 1602256198 },
      ]);
    });
  });
  describe('#UPDATE_CONVERSATION_LAST_ACTIVITY', () => {
    it('update conversation last activity', () => {
      const state = { allConversations: [{ id: 1, meta: {} }] };
      mutations[types.ASSIGN_TEAM](state, {
        team: { id: 1, name: 'Team 1' },
        conversationId: 1,
      });
      expect(state.allConversations).toEqual([
        { id: 1, meta: { team: { id: 1, name: 'Team 1' } } },
      ]);
    });
  });

  describe('#CHANGE_CHAT_SORT_FILTER', () => {
    it('update conversation sort filter', () => {
      const state = { chatSortFilter: 'latest' };
      mutations[types.CHANGE_CHAT_SORT_FILTER](state, {
        data: 'sort_on_created_at',
      });
      expect(state.chatSortFilter).toEqual({ data: 'sort_on_created_at' });
    });
  });

  describe('#SET_CONVERSATION_SIDEBAR_UNREAD_COUNTS', () => {
    it('keeps CRM and appointment sidebar counts in state', () => {
      const state = { sidebarUnreadCounts: {} };

      mutations[types.SET_CONVERSATION_SIDEBAR_UNREAD_COUNTS](state, {
        all: 5,
        statuses: { open: 2 },
        inboxes: { 10: 1 },
        teams: { 20: 2 },
        labels: { vip: 3 },
        pipelines: { 30: 4 },
        stages: { 40: 5 },
        appointment_statuses: { confirmed: 6 },
      });

      expect(state.sidebarUnreadCounts).toEqual({
        all: 5,
        statuses: { open: 2 },
        inboxes: { 10: 1 },
        teams: { 20: 2 },
        labels: { vip: 3 },
        pipelines: { 30: 4 },
        stages: { 40: 5 },
        appointment_statuses: { confirmed: 6 },
      });
    });
  });

  describe('#SET_CURRENT_CHAT_WINDOW', () => {
    it('set current chat window', () => {
      const state = { selectedChatId: 1 };
      mutations[types.SET_CURRENT_CHAT_WINDOW](state, { id: 2 });
      expect(state.selectedChatId).toEqual(2);
      expect(state.selectedChatType).toEqual('conversation');
    });

    it('does not set current chat window', () => {
      const state = { selectedChatId: 1, selectedChatType: 'conversation' };
      mutations[types.SET_CURRENT_CHAT_WINDOW](state);
      expect(state.selectedChatId).toEqual(1);
      expect(state.selectedChatType).toEqual('conversation');
    });

    it('stores communication thread selection type separately from conversation ids', () => {
      const state = { selectedChatId: 1, selectedChatType: 'conversation' };
      mutations[types.SET_CURRENT_CHAT_WINDOW](state, {
        id: 2,
        is_communication_thread: true,
      });
      expect(state.selectedChatId).toEqual(2);
      expect(state.selectedChatType).toEqual('communication_thread');
    });
  });

  describe('#SET_CONVERSATION_CAN_REPLY', () => {
    it('set canReply flag', () => {
      const state = { allConversations: [{ id: 1, can_reply: false }] };
      mutations[types.SET_CONVERSATION_CAN_REPLY](state, {
        conversationId: 1,
        canReply: true,
      });
      expect(state.allConversations[0].can_reply).toEqual(true);
    });
  });

  describe('#ADD_MESSAGE', () => {
    it('does not add message to the store if conversation does not exist', () => {
      const state = { allConversations: [] };
      mutations[types.ADD_MESSAGE](state, { conversationId: 1 });
      expect(state.allConversations).toEqual([]);
    });

    it('does not add an unrelated child conversation message to a same-id communication thread', () => {
      const state = {
        allConversations: [
          {
            id: 1,
            is_communication_thread: true,
            conversation_ids: [99],
            messages: [],
          },
        ],
        selectedChatId: -1,
      };

      mutations[types.ADD_MESSAGE](state, {
        id: 10,
        conversation_id: 1,
        content: 'Wrong namespace',
        created_at: 1602256198,
      });

      expect(state.allConversations[0].messages).toEqual([]);
    });

    it('updates the concrete conversation when a same-id communication thread is also cached', () => {
      const thread = {
        id: 1,
        is_communication_thread: true,
        conversation_ids: [99],
        messages: [],
      };
      const conversation = { id: 1, messages: [] };
      const state = {
        allConversations: [thread, conversation],
        selectedChatId: 1,
        selectedChatType: 'communication_thread',
      };

      mutations[types.ADD_MESSAGE](state, {
        id: 20,
        conversation_id: 1,
        content: 'Concrete child conversation',
        created_at: 1602256199,
      });

      expect(thread.messages).toEqual([]);
      expect(conversation.messages).toEqual([
        {
          id: 20,
          conversation_id: 1,
          content: 'Concrete child conversation',
          created_at: 1602256199,
        },
      ]);
    });

    it('add message to the conversation if it does not exist in the store', () => {
      global.bus = { $emit: vi.fn() };
      const state = {
        allConversations: [{ id: 1, messages: [] }],
        selectedChatId: -1,
      };
      mutations[types.ADD_MESSAGE](state, {
        conversation_id: 1,
        content: 'Test message',
        created_at: 1602256198,
      });
      expect(state.allConversations).toEqual([
        {
          id: 1,
          messages: [
            {
              conversation_id: 1,
              content: 'Test message',
              created_at: 1602256198,
            },
          ],
          unread_count: 0,
          timestamp: 1602256198,
        },
      ]);
      expect(emitter.emit).not.toHaveBeenCalled();
    });

    it('add message to the conversation and emit scrollToMessage if it does not exist in the store', () => {
      global.bus = { $emit: vi.fn() };
      const state = {
        allConversations: [{ id: 1, messages: [] }],
        selectedChatId: 1,
      };
      mutations[types.ADD_MESSAGE](state, {
        conversation_id: 1,
        content: 'Test message',
        created_at: 1602256198,
      });
      expect(state.allConversations).toEqual([
        {
          id: 1,
          messages: [
            {
              conversation_id: 1,
              content: 'Test message',
              created_at: 1602256198,
            },
          ],
          unread_count: 0,
          timestamp: 1602256198,
        },
      ]);
      expect(emitter.emit).toHaveBeenCalledWith('SCROLL_TO_MESSAGE');
    });

    it('update message if it exist in the store', () => {
      global.bus = { $emit: vi.fn() };
      const state = {
        allConversations: [
          {
            id: 1,
            messages: [
              {
                id: 10,
                conversation_id: 1,
                content: 'Test message',
                created_at: 1602256198,
              },
            ],
          },
        ],
        selectedChatId: 1,
      };
      mutations[types.ADD_MESSAGE](state, {
        id: 10,
        conversation_id: 1,
        content: 'Test message 1',
        created_at: 1602256198,
      });
      expect(state.allConversations).toEqual([
        {
          id: 1,
          messages: [
            {
              id: 10,
              conversation_id: 1,
              content: 'Test message 1',
              created_at: 1602256198,
            },
          ],
          timestamp: 1602256198,
        },
      ]);
      expect(emitter.emit).not.toHaveBeenCalled();
    });

    it('updates directional activity timestamps from realtime conversation messages', () => {
      const state = {
        allConversations: [
          {
            id: 1,
            messages: [],
            last_incoming_message_at: 100,
            last_outgoing_message_at: 200,
          },
        ],
        selectedChatId: -1,
      };

      mutations[types.ADD_MESSAGE](state, {
        id: 10,
        conversation_id: 1,
        message_type: 0,
        created_at: 300,
      });
      mutations[types.ADD_MESSAGE](state, {
        id: 11,
        conversation_id: 1,
        message_type: 1,
        created_at: 400,
      });

      expect(state.allConversations[0].last_incoming_message_at).toBe(300);
      expect(state.allConversations[0].last_outgoing_message_at).toBe(400);
    });
  });

  describe('#ADD_MESSAGE_TO_CHAT', () => {
    it('keeps communication thread reply state on the latest incoming channel', () => {
      const state = {
        allConversations: [
          {
            id: 3,
            is_communication_thread: true,
            conversation_ids: [3508],
            messages: [],
            channels: [
              {
                conversation_id: 3508,
                inbox_id: 4674,
                channel: 'Channel::Telegram',
                can_reply: false,
                can_send_text: false,
                can_send_attachments: false,
                reply_window_open: false,
                disabled: true,
                disabled_reason: 'not_replyable',
                last_activity_at: 100,
                channel_key: 'conversation:3508',
              },
            ],
            meta: { sender: { id: 42, name: 'Customer' } },
            inbox_id: null,
            active_reply_channel: null,
            can_reply: false,
          },
        ],
        selectedChatId: 3,
        selectedChatType: 'communication_thread',
      };

      mutations[types.ADD_MESSAGE_TO_CHAT](state, {
        chatId: 3,
        message: {
          id: 10,
          conversation_id: 3508,
          inbox_id: 4674,
          message_type: 0,
          created_at: 200,
        },
      });

      const thread = state.allConversations[0];
      expect(thread.meta.sender).toEqual({ id: 42, name: 'Customer' });
      expect(thread.last_incoming_message_at).toBe(200);
      expect(thread.can_reply).toBe(true);
      expect(thread.inbox_id).toBe(4674);
      expect(thread.active_reply_channel).toMatchObject({
        conversation_id: 3508,
        inbox_id: 4674,
        channel: 'Channel::Telegram',
        can_reply: true,
        disabled: false,
      });
    });

    it('updates the communication thread when a same-id conversation is also cached', () => {
      const conversation = { id: 3, messages: [] };
      const thread = {
        id: 3,
        is_communication_thread: true,
        conversation_ids: [3508],
        messages: [],
        channels: [
          {
            conversation_id: 3508,
            inbox_id: 4674,
            channel: 'Channel::Telegram',
            channel_key: 'conversation:3508',
          },
        ],
      };
      const state = {
        allConversations: [conversation, thread],
        selectedChatId: 3,
        selectedChatType: 'communication_thread',
        attachments: {},
      };

      mutations[types.ADD_MESSAGE_TO_CHAT](state, {
        chatId: 3,
        message: {
          id: 30,
          conversation_id: 3508,
          inbox_id: 4674,
          message_type: 0,
          created_at: 201,
        },
      });

      expect(conversation.messages).toEqual([]);
      expect(thread.messages).toEqual([
        {
          id: 30,
          conversation_id: 3508,
          inbox_id: 4674,
          message_type: 0,
          created_at: 201,
        },
      ]);
    });

    it('updates thread-scoped attachment cache from linked child messages', () => {
      const state = {
        allConversations: [
          {
            id: 3,
            is_communication_thread: true,
            conversation_ids: [3508],
            messages: [],
            channels: [{ conversation_id: 3508, inbox_id: 4674 }],
          },
        ],
        attachments: { 'communication_thread:3': [{ id: 1 }] },
      };
      const message = {
        id: 30,
        conversation_id: 3508,
        inbox_id: 4674,
        message_type: 1,
        status: 'sent',
        attachments: [{ id: 2 }],
        created_at: 201,
      };

      mutations[types.ADD_MESSAGE_TO_CHAT](state, { chatId: 3, message });

      expect(state.attachments['communication_thread:3']).toEqual([
        { id: 1 },
        { id: 2 },
      ]);
    });
  });

  describe('#CHANGE_CONVERSATION_STATUS', () => {
    it('updates the conversation status correctly', () => {
      const state = {
        allConversations: [
          {
            id: 1,
            messages: [],
            status: 'open',
          },
        ],
      };

      mutations[types.CHANGE_CONVERSATION_STATUS](state, {
        conversationId: '1',
        status: 'resolved',
      });

      expect(state.allConversations).toEqual([
        {
          id: 1,
          messages: [],
          status: 'resolved',
        },
      ]);
    });

    describe('#UPDATE_CONVERSATION_CUSTOM_ATTRIBUTES', () => {
      it('update conversation custom attributes', () => {
        const custom_attributes = { order_id: 1001 };
        const state = { allConversations: [{ id: 1, custom_attributes: {} }] };
        mutations[types.UPDATE_CONVERSATION_CUSTOM_ATTRIBUTES](state, {
          conversationId: 1,
          customAttributes: custom_attributes,
        });
        expect(state.allConversations[0].custom_attributes).toEqual(
          custom_attributes
        );
      });
    });
  });

  describe('#SET_CONVERSATION_FILTERS', () => {
    it('set conversation filter', () => {
      const appliedFilters = [
        {
          attribute_key: 'status',
          filter_operator: 'equal_to',
          values: [{ id: 'snoozed', name: 'Snoozed' }],
          query_operator: 'and',
        },
      ];
      mutations[types.SET_CONVERSATION_FILTERS](appliedFilters);
      expect(appliedFilters).toEqual([
        {
          attribute_key: 'status',
          filter_operator: 'equal_to',
          values: [{ id: 'snoozed', name: 'Snoozed' }],
          query_operator: 'and',
        },
      ]);
    });
  });

  describe('#CLEAR_CONVERSATION_FILTERS', () => {
    it('clears applied conversation filters', () => {
      const state = {
        appliedFilters: [
          {
            attribute_key: 'status',
            filter_operator: 'equal_to',
            values: [{ id: 'snoozed', name: 'Snoozed' }],
            query_operator: 'and',
          },
        ],
      };
      mutations[types.CLEAR_CONVERSATION_FILTERS](state);
      expect(state.appliedFilters).toEqual([]);
    });
  });

  describe('#SET_ALL_CONVERSATION', () => {
    it('set all conversation', () => {
      const state = { allConversations: [{ id: 1 }] };
      const data = [{ id: 1, name: 'test' }];
      mutations[types.SET_ALL_CONVERSATION](state, data);
      expect(state.allConversations).toEqual(data);
    });

    it('keeps communication threads and conversations in separate id namespaces', () => {
      const conversation = { id: 3, messages: [], meta: { sender: { id: 1 } } };
      const thread = {
        id: 3,
        is_communication_thread: true,
        messages: [],
        meta: { sender: { id: 2 } },
      };
      const state = { allConversations: [conversation] };

      mutations[types.SET_ALL_CONVERSATION](state, [thread]);

      expect(state.allConversations).toEqual([conversation, thread]);
    });

    it('set all conversation in reconnect if selected chat id and conversation id is the same', () => {
      const state = {
        allConversations: [{ id: 1, status: 'open' }],
        selectedChatId: 1,
      };
      const data = [{ id: 1, name: 'test', status: 'resolved' }];
      mutations[types.SET_ALL_CONVERSATION](state, data);
      expect(state.allConversations).toEqual(data);
    });

    it('set all conversation in reconnect if selected chat id and conversation id is the same then do not update messages, attachments, dataFetched, allMessagesLoaded', () => {
      const state = {
        allConversations: [
          {
            id: 1,
            messages: [{ id: 1, content: 'test' }],
            dataFetched: true,
            allMessagesLoaded: true,
          },
        ],
        selectedChatId: 1,
      };
      const data = [
        {
          id: 1,
          name: 'test',
          messages: [{ id: 1, content: 'updated message' }],
          dataFetched: true,
          allMessagesLoaded: true,
        },
      ];
      const expected = [
        {
          id: 1,
          name: 'test',
          messages: [{ id: 1, content: 'test' }],
          dataFetched: true,
          allMessagesLoaded: true,
        },
      ];
      mutations[types.SET_ALL_CONVERSATION](state, data);
      expect(state.allConversations).toEqual(expected);
    });

    it('set all conversation in reconnect if selected chat id and conversation id is not the same', () => {
      const state = {
        allConversations: [{ id: 1, status: 'open' }],
        selectedChatId: 2,
      };
      const data = [{ id: 1, name: 'test', status: 'resolved' }];
      mutations[types.SET_ALL_CONVERSATION](state, data);
      expect(state.allConversations).toEqual(data);
    });

    it('set all conversation in reconnect if selected chat id and conversation id is not the same then update messages', () => {
      const state = {
        allConversations: [{ id: 1, messages: [{ id: 1, content: 'test' }] }],
        selectedChatId: 2,
      };
      const data = [
        { id: 1, name: 'test', messages: [{ id: 1, content: 'tested' }] },
      ];
      mutations[types.SET_ALL_CONVERSATION](state, data);
      expect(state.allConversations).toEqual(data);
    });
  });

  describe('#REPLACE_ALL_CONVERSATION', () => {
    it('preserves selected conversation details when replacing the list', () => {
      const state = {
        allConversations: [
          {
            id: 1,
            messages: [{ id: 1 }],
            dataFetched: true,
            allMessagesLoaded: true,
          },
        ],
        selectedChatId: 1,
        selectedChatType: null,
      };
      const data = [{ id: 1, status: 'resolved' }, { id: 2 }];

      mutations[types.REPLACE_ALL_CONVERSATION](state, data);

      expect(state.allConversations).toEqual([
        {
          id: 1,
          status: 'resolved',
          messages: [{ id: 1 }],
          dataFetched: true,
          allMessagesLoaded: true,
        },
        { id: 2 },
      ]);
      expect(state.selectedChatId).toBe(1);
    });

    it('clears selection when the selected conversation is not in the new list', () => {
      const state = {
        allConversations: [{ id: 1 }],
        selectedChatId: 1,
        selectedChatType: 'conversation',
      };

      mutations[types.REPLACE_ALL_CONVERSATION](state, [{ id: 2 }]);

      expect(state.allConversations).toEqual([{ id: 2 }]);
      expect(state.selectedChatId).toBeNull();
      expect(state.selectedChatType).toBeNull();
    });

    it('clears stale selection even when it is absent from the current list', () => {
      const state = {
        allConversations: [{ id: 2 }],
        selectedChatId: 1,
        selectedChatType: 'conversation',
      };

      mutations[types.REPLACE_ALL_CONVERSATION](state, [{ id: 2 }]);

      expect(state.selectedChatId).toBeNull();
      expect(state.selectedChatType).toBeNull();
    });
  });

  describe('#SET_ALL_ATTACHMENTS', () => {
    it('set all attachments', () => {
      const state = {
        allConversations: [{ id: 1 }],
        attachments: {},
      };
      const data = [{ id: 1, name: 'test' }];
      mutations[types.SET_ALL_ATTACHMENTS](state, { id: 1, data });
      expect(state.attachments['conversation:1']).toEqual(data);
    });
    it('set attachments key even if the attachments are empty', () => {
      const state = {
        allConversations: [{ id: 1 }],
        attachments: {},
      };
      const data = [];
      mutations[types.SET_ALL_ATTACHMENTS](state, { id: 1, data });
      expect(state.attachments['conversation:1']).toEqual([]);
    });
    it('marks the full list as loaded, unlike an attachment of a new message', () => {
      const state = {
        allConversations: [{ id: 1 }, { id: 2 }],
        attachments: {},
        fullyLoadedAttachments: {},
      };
      mutations[types.ADD_CONVERSATION_ATTACHMENTS](state, {
        id: 5,
        conversation_id: 2,
        status: 'sent',
        attachments: [{ id: 9, message_id: 5 }],
      });
      mutations[types.SET_ALL_ATTACHMENTS](state, { id: 1, data: [] });

      expect(state.fullyLoadedAttachments).toEqual({ 'conversation:1': true });
      expect(state.attachments['conversation:2']).toEqual([
        { id: 9, message_id: 5 },
      ]);
    });
  });

  describe('attachment totals', () => {
    it('stores the real total reported with the full list', () => {
      const state = { attachments: {}, attachmentTotals: {} };

      mutations[types.SET_ALL_ATTACHMENTS](state, {
        id: 1,
        data: [{ id: 1 }],
        total: 120,
      });

      expect(state.attachmentTotals).toEqual({ 'conversation:1': 120 });
    });

    it('forgets a stale total when the list is loaded without one', () => {
      const state = {
        attachments: {},
        attachmentTotals: { 'conversation:1': 120, 'conversation:2': 5 },
      };

      mutations[types.SET_ALL_ATTACHMENTS](state, { id: 1, data: [] });

      expect(state.attachmentTotals).toEqual({ 'conversation:2': 5 });
    });

    it('moves the total with attachments that arrive or are deleted later', () => {
      const state = {
        attachments: { 'conversation:1': [{ id: 1, message_id: 10 }] },
        attachmentTotals: { 'conversation:1': 1 },
      };

      mutations[types.ADD_CONVERSATION_ATTACHMENTS](state, {
        conversation_id: 1,
        status: 'sent',
        attachments: [
          { id: 1, message_id: 10 },
          { id: 2, message_id: 11 },
        ],
      });
      expect(state.attachmentTotals['conversation:1']).toBe(2);

      mutations[types.DELETE_CONVERSATION_ATTACHMENTS](state, {
        conversation_id: 1,
        status: 'sent',
        id: 11,
      });
      expect(state.attachmentTotals['conversation:1']).toBe(1);
    });

    it('does not invent a total for a list whose total is unknown', () => {
      const state = { attachments: {}, attachmentTotals: {} };

      mutations[types.ADD_CONVERSATION_ATTACHMENTS](state, {
        conversation_id: 1,
        status: 'sent',
        attachments: [{ id: 2, message_id: 11 }],
      });

      expect(state.attachmentTotals).toEqual({});
    });
  });

  describe('#ADD_CONVERSATION_ATTACHMENTS', () => {
    it('add conversation attachments', () => {
      const state = {
        allConversations: [{ id: 1 }],
        attachments: {},
      };
      const message = {
        conversation_id: 1,
        status: 'sent',
        attachments: [{ id: 1, name: 'test' }],
      };

      mutations[types.ADD_CONVERSATION_ATTACHMENTS](state, message);
      expect(state.attachments['conversation:1']).toEqual(message.attachments);
    });

    it('should not add duplicate attachments', () => {
      const state = {
        allConversations: [{ id: 1 }],
        attachments: { 'conversation:1': [{ id: 1, name: 'existing' }] },
      };
      const message = {
        conversation_id: 1,
        status: 'sent',
        attachments: [
          { id: 1, name: 'existing' },
          { id: 2, name: 'new' },
        ],
      };

      mutations[types.ADD_CONVERSATION_ATTACHMENTS](state, message);
      expect(state.attachments['conversation:1']).toHaveLength(2);
      expect(state.attachments['conversation:1']).toContainEqual({
        id: 1,
        name: 'existing',
      });
      expect(state.attachments['conversation:1']).toContainEqual({
        id: 2,
        name: 'new',
      });
    });

    it('should not add attachments if chat not found', () => {
      const state = {
        allConversations: [{ id: 1, attachments: [] }],
        attachments: {
          'conversation:1': [],
        },
      };
      const message = {
        conversation_id: 2,
        status: 'sent',
        attachments: [{ id: 1, name: 'test' }],
      };

      mutations[types.ADD_CONVERSATION_ATTACHMENTS](state, message);
      expect(state.attachments['conversation:1']).toHaveLength(0);
    });
  });

  describe('#DELETE_CONVERSATION_ATTACHMENTS', () => {
    it('delete conversation attachments', () => {
      const state = {
        allConversations: [{ id: 1 }],
        attachments: {
          'conversation:1': [{ id: 1, message_id: 1 }],
        },
      };
      const message = {
        conversation_id: 1,
        status: 'sent',
        id: 1,
      };

      mutations[types.DELETE_CONVERSATION_ATTACHMENTS](state, message);
      expect(state.attachments['conversation:1']).toHaveLength(0);
    });

    it('should not delete attachments for non-matching message id', () => {
      const state = {
        allConversations: [{ id: 1 }],
        attachments: {
          'conversation:1': [{ id: 1, message_id: 1 }],
        },
      };
      const message = {
        conversation_id: 1,
        status: 'sent',
        id: 2,
      };

      mutations[types.DELETE_CONVERSATION_ATTACHMENTS](state, message);
      expect(state.attachments['conversation:1']).toHaveLength(1);
    });

    it('should not delete attachments if chat not found', () => {
      const state = {
        allConversations: [{ id: 1 }],
        attachments: { 'conversation:1': [{ id: 1, message_id: 1 }] },
      };
      const message = {
        conversation_id: 2,
        status: 'sent',
        id: 1,
      };

      mutations[types.DELETE_CONVERSATION_ATTACHMENTS](state, message);
      expect(state.attachments['conversation:1']).toHaveLength(1);
    });
  });

  describe('#SET_CONTEXT_MENU_CHAT_ID', () => {
    it('sets the context menu chat id', () => {
      const state = {
        contextMenuChatId: 1,
        contextMenuChatType: 'conversation',
      };
      mutations[types.SET_CONTEXT_MENU_CHAT_ID](state, 2);
      expect(state.contextMenuChatId).toEqual(2);
      expect(state.contextMenuChatType).toBeNull();
    });

    it('sets the context menu chat type from object payload', () => {
      const state = { contextMenuChatId: 1, contextMenuChatType: null };
      mutations[types.SET_CONTEXT_MENU_CHAT_ID](state, {
        id: 2,
        conversationType: 'communication_thread',
      });
      expect(state.contextMenuChatId).toEqual(2);
      expect(state.contextMenuChatType).toEqual('communication_thread');
    });
  });

  describe('#SET_CHAT_LIST_FILTERS', () => {
    it('set chat list filters', () => {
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
      mutations[types.SET_CHAT_LIST_FILTERS](state, conversationFilters);
      expect(state.conversationFilters).toEqual(conversationFilters);
    });
  });

  describe('#UPDATE_CHAT_LIST_FILTERS', () => {
    it('update chat list filters', () => {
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
      mutations[types.UPDATE_CHAT_LIST_FILTERS](state, {
        inboxId: 2,
        updatedWithin: 20,
        assigneeType: 'all',
      });
      expect(state.conversationFilters).toEqual({
        inboxId: 2,
        assigneeType: 'all',
        status: 'open',
        sortBy: 'created_at',
        page: 1,
        labels: ['label'],
        teamId: 1,
        conversationType: 'mention',
        updatedWithin: 20,
      });
    });
  });

  describe('#SET_INBOX_CAPTAIN_ASSISTANT', () => {
    it('set inbox captain assistant', () => {
      const state = { copilotAssistant: {} };
      const data = {
        assistant: {
          id: 1,
          name: 'Assistant',
          description: 'Assistant description',
        },
      };
      mutations[types.SET_INBOX_CAPTAIN_ASSISTANT](state, data);
      expect(state.copilotAssistant).toEqual(data.assistant);
    });
  });

  describe('#SET_CHAT_DATA_FETCHED', () => {
    it('should set dataFetched to true on the conversation by ID', () => {
      const state = {
        allConversations: [{ id: 1 }, { id: 2 }],
      };
      mutations[types.SET_CHAT_DATA_FETCHED](state, 1);
      expect(state.allConversations[0].dataFetched).toBe(true);
      expect(state.allConversations[1].dataFetched).toBeUndefined();
    });

    it('should do nothing if conversation is not found', () => {
      const state = { allConversations: [{ id: 1 }] };
      mutations[types.SET_CHAT_DATA_FETCHED](state, 999);
      expect(state.allConversations[0].dataFetched).toBeUndefined();
    });

    it('should survive the race: SET_ALL_CONVERSATION replaces the object, then SET_CHAT_DATA_FETCHED still works', () => {
      // 1. Initial state: conversation exists with dataFetched undefined
      const state = {
        allConversations: [{ id: 1, messages: [{ id: 'm1' }] }],
        selectedChatId: 1,
      };
      const originalRef = state.allConversations[0];

      // 2. Simulate SET_ALL_CONVERSATION replacing the object (WebSocket/polling)
      //    This copies dataFetched from the old object (still undefined)
      mutations[types.SET_ALL_CONVERSATION](state, [
        { id: 1, name: 'refreshed', messages: [{ id: 'm2' }] },
      ]);

      // The store now holds a NEW object, old reference is detached
      const newRef = state.allConversations[0];
      expect(newRef).not.toBe(originalRef);
      expect(newRef.dataFetched).toBeUndefined();

      // 3. SET_CHAT_DATA_FETCHED finds by ID — works on the current store object
      mutations[types.SET_CHAT_DATA_FETCHED](state, 1);
      expect(state.allConversations[0].dataFetched).toBe(true);

      // Old detached reference is unaffected
      expect(originalRef.dataFetched).toBeUndefined();
    });
  });

  describe('#SET_ALL_MESSAGES_LOADED', () => {
    it('should set allMessagesLoaded to true on the conversation by ID', () => {
      const state = {
        allConversations: [{ id: 1, allMessagesLoaded: false }, { id: 2 }],
      };
      mutations[types.SET_ALL_MESSAGES_LOADED](state, 1);
      expect(state.allConversations[0].allMessagesLoaded).toBe(true);
      expect(state.allConversations[1].allMessagesLoaded).toBeUndefined();
    });

    it('should do nothing if conversation is not found', () => {
      const state = { allConversations: [{ id: 1 }] };
      mutations[types.SET_ALL_MESSAGES_LOADED](state, 999);
      expect(state.allConversations[0].allMessagesLoaded).toBeUndefined();
    });
  });

  describe('#CLEAR_ALL_MESSAGES_LOADED', () => {
    it('should set allMessagesLoaded to false on the conversation by ID', () => {
      const state = {
        allConversations: [
          { id: 1, allMessagesLoaded: true },
          { id: 2, allMessagesLoaded: true },
        ],
      };
      mutations[types.CLEAR_ALL_MESSAGES_LOADED](state, 1);
      expect(state.allConversations[0].allMessagesLoaded).toBe(false);
      expect(state.allConversations[1].allMessagesLoaded).toBe(true);
    });

    it('should do nothing if conversation is not found', () => {
      const state = { allConversations: [{ id: 1, allMessagesLoaded: true }] };
      mutations[types.CLEAR_ALL_MESSAGES_LOADED](state, 999);
      expect(state.allConversations[0].allMessagesLoaded).toBe(true);
    });
  });

  describe('#SET_PREVIOUS_CONVERSATIONS', () => {
    it('should prepend messages to conversation messages array', () => {
      const state = {
        allConversations: [{ id: 1, messages: [{ id: 'msg2' }] }],
      };
      const payload = { id: 1, data: [{ id: 'msg1' }] };

      mutations[types.SET_PREVIOUS_CONVERSATIONS](state, payload);
      expect(state.allConversations[0].messages).toEqual([
        { id: 'msg1' },
        { id: 'msg2' },
      ]);
    });

    it('should not modify messages if data is empty', () => {
      const state = {
        allConversations: [{ id: 1, messages: [{ id: 'msg2' }] }],
      };
      const payload = { id: 1, data: [] };

      mutations[types.SET_PREVIOUS_CONVERSATIONS](state, payload);
      expect(state.allConversations[0].messages).toEqual([{ id: 'msg2' }]);
    });

    it('should merge messages by id and keep chronological order', () => {
      const state = {
        allConversations: [
          {
            id: 1,
            messages: [
              { id: 2, content: 'stale latest', created_at: 20 },
              { id: 3, content: 'local newest', created_at: 30 },
            ],
          },
        ],
      };
      const payload = {
        id: 1,
        data: [
          { id: 1, content: 'older', created_at: 10 },
          { id: 2, content: 'fresh latest', created_at: 20 },
        ],
      };

      mutations[types.SET_PREVIOUS_CONVERSATIONS](state, payload);

      expect(state.allConversations[0].messages).toEqual([
        { id: 1, content: 'older', created_at: 10 },
        { id: 2, content: 'fresh latest', created_at: 20 },
        { id: 3, content: 'local newest', created_at: 30 },
      ]);
    });

    it('replaces a pending communication thread message when fetched server message has the same echo_id', () => {
      const state = {
        allConversations: [
          {
            id: 321,
            is_communication_thread: true,
            messages: [
              {
                id: 'temp-echo-id',
                echo_id: 'temp-echo-id',
                status: 'progress',
                content: 'hello',
                created_at: 10,
              },
            ],
            channels: [],
          },
        ],
      };

      mutations[types.SET_PREVIOUS_CONVERSATIONS](state, {
        id: 321,
        conversationType: 'communication_thread',
        data: [
          {
            id: 393095,
            echo_id: 'temp-echo-id',
            status: 'read',
            content: 'hello',
            created_at: 10,
            source_id: 'wamid.example',
          },
        ],
      });

      expect(state.allConversations[0].messages).toEqual([
        {
          id: 393095,
          echo_id: 'temp-echo-id',
          status: 'read',
          content: 'hello',
          created_at: 10,
          source_id: 'wamid.example',
        },
      ]);
    });

    it('replaces a stale pending communication thread message when fetched server message has no echo_id', () => {
      const state = {
        allConversations: [
          {
            id: 321,
            is_communication_thread: true,
            messages: [
              {
                id: 'temp-local-id',
                echo_id: 'temp-local-id',
                status: 'progress',
                message_type: 1,
                conversation_id: 22,
                content: 'Здравствуйте',
                created_at: 100,
              },
            ],
            channels: [],
          },
        ],
      };

      mutations[types.SET_PREVIOUS_CONVERSATIONS](state, {
        id: 321,
        conversationType: 'communication_thread',
        data: [
          {
            id: 393095,
            status: 'delivered',
            message_type: 1,
            conversation_id: 22,
            content: 'Здравствуйте',
            created_at: 104,
            source_id: 'wamid.example',
          },
        ],
      });

      expect(state.allConversations[0].messages).toEqual([
        {
          id: 393095,
          status: 'delivered',
          message_type: 1,
          conversation_id: 22,
          content: 'Здравствуйте',
          created_at: 104,
          source_id: 'wamid.example',
        },
      ]);
    });

    it('updates the typed communication thread when a same-id conversation is present first', () => {
      const conversation = { id: 3, messages: [{ id: 'conversation-old' }] };
      const thread = {
        id: 3,
        is_communication_thread: true,
        messages: [{ id: 'thread-old', created_at: 2 }],
        channels: [],
      };
      const state = {
        allConversations: [conversation, thread],
      };

      mutations[types.SET_PREVIOUS_CONVERSATIONS](state, {
        id: 3,
        conversationType: 'communication_thread',
        data: [{ id: 'thread-new', created_at: 1 }],
      });

      expect(conversation.messages).toEqual([{ id: 'conversation-old' }]);
      expect(thread.messages).toEqual([
        { id: 'thread-new', created_at: 1 },
        { id: 'thread-old', created_at: 2 },
      ]);
    });
  });

  describe('#SET_MISSING_MESSAGES', () => {
    it('should replace message array with new data', () => {
      const state = {
        allConversations: [{ id: 1, messages: [{ id: 'old' }] }],
      };
      const payload = { id: 1, data: [{ id: 'new' }] };

      mutations[types.SET_MISSING_MESSAGES](state, payload);
      expect(state.allConversations[0].messages).toEqual([{ id: 'new' }]);
    });

    it('should do nothing if conversation is not found', () => {
      const state = {
        allConversations: [],
      };
      const payload = { id: 1, data: [{ id: 'new' }] };

      mutations[types.SET_MISSING_MESSAGES](state, payload);
      expect(state.allConversations).toEqual([]);
    });

    it('replaces messages on the typed communication thread when ids collide', () => {
      const conversation = { id: 3, messages: [{ id: 'conversation-old' }] };
      const thread = {
        id: 3,
        is_communication_thread: true,
        messages: [{ id: 'thread-old' }],
        channels: [],
      };
      const state = {
        allConversations: [conversation, thread],
      };
      const payload = {
        id: 3,
        conversationType: 'communication_thread',
        data: [{ id: 'thread-new' }],
      };

      mutations[types.SET_MISSING_MESSAGES](state, payload);

      expect(conversation.messages).toEqual([{ id: 'conversation-old' }]);
      expect(thread.messages).toEqual([{ id: 'thread-new' }]);
    });
  });

  describe('#ASSIGN_AGENT', () => {
    it('should assign agent to the correct conversation by ID', () => {
      const assignee = { id: 1, name: 'Agent' };
      const state = {
        allConversations: [
          { id: 1, meta: {} },
          { id: 2, meta: {} },
        ],
        selectedChatId: 2,
      };

      mutations[types.ASSIGN_AGENT](state, {
        conversationId: 1,
        assignee,
      });
      expect(state.allConversations[0].meta.assignee).toEqual(assignee);
      expect(state.allConversations[1].meta.assignee).toBeUndefined();
    });
  });

  describe('#ASSIGN_PRIORITY', () => {
    it('should assign priority to conversation', () => {
      const priority = { title: 'Urgent', value: 'urgent' };
      const state = {
        allConversations: [{ id: 1 }],
      };

      mutations[types.ASSIGN_PRIORITY](state, {
        priority,
        conversationId: 1,
      });
      expect(state.allConversations[0].priority).toEqual(priority);
    });
  });

  describe('#MUTE_CONVERSATION', () => {
    it('should mute selected conversation', () => {
      const state = {
        allConversations: [{ id: 1, muted: false }],
        selectedChatId: 1,
      };

      mutations[types.MUTE_CONVERSATION](state);
      expect(state.allConversations[0].muted).toBe(true);
    });
  });

  describe('#UNMUTE_CONVERSATION', () => {
    it('should unmute selected conversation', () => {
      const state = {
        allConversations: [{ id: 1, muted: true }],
        selectedChatId: 1,
      };

      mutations[types.UNMUTE_CONVERSATION](state);
      expect(state.allConversations[0].muted).toBe(false);
    });
  });

  describe('#UPDATE_CONVERSATION', () => {
    it('should update existing conversation', () => {
      const state = {
        allConversations: [
          {
            id: 1,
            status: 'open',
            updated_at: 100,
            messages: [{ id: 'msg1' }],
          },
        ],
      };

      const conversation = {
        id: 1,
        status: 'resolved',
        updated_at: 200,
        messages: [{ id: 'msg2' }],
      };

      mutations[types.UPDATE_CONVERSATION](state, conversation);
      expect(state.allConversations[0]).toEqual({
        id: 1,
        status: 'resolved',
        updated_at: 200,
        messages: [{ id: 'msg1' }],
      });
    });

    it('merges partial communication thread realtime updates without wiping detail state', () => {
      const state = {
        allConversations: [
          {
            id: 3,
            is_communication_thread: true,
            status: 'pending',
            updated_at: 100,
            unread_count: 0,
            conversation_ids: [3508],
            channels: [
              {
                conversation_id: 3508,
                inbox_id: 4674,
                channel: 'Channel::Telegram',
                can_reply: true,
                can_send_text: true,
                last_activity_at: 100,
                channel_key: 'conversation:3508',
              },
            ],
            active_reply_channel: {
              conversation_id: 3508,
              inbox_id: 4674,
              channel: 'Channel::Telegram',
              can_reply: true,
              channel_key: 'conversation:3508',
            },
            inbox_id: 4674,
            can_reply: true,
            messages: [{ id: 1, conversation_id: 3508, created_at: 100 }],
            meta: { sender: { id: 42, name: 'Customer' } },
          },
        ],
        selectedChatId: 3,
        selectedChatType: 'communication_thread',
      };

      mutations[types.UPDATE_CONVERSATION](state, {
        id: 3,
        communication_thread_id: 3,
        is_communication_thread: true,
        status: 'open',
        unread_count: 1,
        updated_at: 200,
        timestamp: 200,
        source_event: 'message.created',
      });

      expect(state.allConversations[0]).toMatchObject({
        id: 3,
        is_communication_thread: true,
        status: 'open',
        unread_count: 1,
        updated_at: 200,
        inbox_id: 4674,
        can_reply: true,
        meta: { sender: { id: 42, name: 'Customer' } },
        active_reply_channel: {
          conversation_id: 3508,
          inbox_id: 4674,
          channel: 'Channel::Telegram',
          can_reply: true,
        },
      });
      expect(state.allConversations[0].channels).toHaveLength(1);
      expect(state.allConversations[0].messages).toEqual([
        { id: 1, conversation_id: 3508, created_at: 100 },
      ]);
    });

    it('merges new linked child channels from partial thread realtime patches', () => {
      const state = {
        allConversations: [
          {
            id: 3,
            is_communication_thread: true,
            status: 'open',
            updated_at: 100,
            conversation_ids: [3508],
            channels: [
              {
                conversation_id: 3508,
                inbox_id: 4674,
                channel: 'Channel::Telegram',
                channel_key: 'conversation:3508',
                last_activity_at: 100,
              },
            ],
            messages: [],
            meta: {
              sender: { id: 42, name: 'Customer' },
              channel: 'CommunicationThread',
              assignee: { id: 9, name: 'Agent' },
            },
          },
        ],
      };

      mutations[types.UPDATE_CONVERSATION](state, {
        id: 3,
        communication_thread_id: 3,
        is_communication_thread: true,
        conversation_id: 630,
        conversation_ids: [3508, 630],
        inbox_id: 4675,
        inbox_name: 'WhatsApp',
        channel: 'Channel::Whatsapp',
        contact_inbox_id: 880,
        can_reply: true,
        meta: {
          sender: { id: 43, name: 'Merged customer' },
          channel: 'CommunicationThread',
        },
        updated_at: 200,
        timestamp: 200,
      });

      expect(state.allConversations[0].conversation_ids).toEqual([3508, 630]);
      expect(state.allConversations[0].channels).toEqual(
        expect.arrayContaining([
          expect.objectContaining({
            conversation_id: 630,
            inbox_id: 4675,
            inbox_name: 'WhatsApp',
            channel: 'Channel::Whatsapp',
            can_reply: true,
          }),
        ])
      );
      expect(state.allConversations[0].meta).toEqual({
        sender: { id: 43, name: 'Merged customer' },
        channel: 'CommunicationThread',
        assignee: { id: 9, name: 'Agent' },
      });
    });

    it('replaces stale channels with the server channel list from full realtime patches', () => {
      const state = {
        allConversations: [
          {
            id: 3,
            is_communication_thread: true,
            updated_at: 100,
            conversation_ids: [3508, 630],
            channels: [
              {
                conversation_id: 3508,
                inbox_id: 4674,
                channel: 'Channel::Telegram',
                channel_key: 'conversation:3508',
              },
              {
                conversation_id: 630,
                inbox_id: 4675,
                channel: 'Channel::Whatsapp',
                channel_key: 'conversation:630',
              },
            ],
            messages: [],
            meta: { sender: { id: 42, name: 'Customer' } },
          },
        ],
      };

      mutations[types.UPDATE_CONVERSATION](state, {
        id: 3,
        communication_thread_id: 3,
        is_communication_thread: true,
        conversation_id: 630,
        conversation_ids: [630],
        inbox_id: 4675,
        inbox_name: 'WhatsApp',
        channel: 'Channel::Whatsapp',
        can_reply: false,
        can_send_text: false,
        requires_template: true,
        disabled: false,
        channels: [
          {
            conversation_id: 630,
            inbox_id: 4675,
            inbox_name: 'WhatsApp',
            channel: 'Channel::Whatsapp',
            can_reply: false,
            can_send_text: false,
            requires_template: true,
            disabled: false,
            channel_key: 'conversation:630',
          },
        ],
        updated_at: 200,
        timestamp: 200,
      });

      expect(state.allConversations[0].conversation_ids).toEqual([630]);
      expect(state.allConversations[0].channels).toHaveLength(1);
      expect(state.allConversations[0].channels[0]).toMatchObject({
        conversation_id: 630,
        inbox_id: 4675,
        requires_template: true,
      });
      expect(state.allConversations[0].channels).not.toEqual(
        expect.arrayContaining([
          expect.objectContaining({ conversation_id: 3508 }),
        ])
      );
      expect(state.allConversations[0].can_reply).toBe(true);
    });

    it('does not replace a same-display-id communication thread with a child conversation update', () => {
      const thread = {
        id: 3,
        is_communication_thread: true,
        status: 'pending',
        updated_at: 100,
        conversation_ids: [3508],
        channels: [],
        messages: [],
        meta: { sender: { id: 42, name: 'Customer' } },
      };
      const state = {
        allConversations: [thread],
        selectedChatId: 3,
        selectedChatType: 'communication_thread',
      };

      mutations[types.UPDATE_CONVERSATION](state, {
        id: 3,
        status: 'open',
        updated_at: 200,
        inbox_id: 4674,
        can_reply: false,
        meta: { sender: { id: 999, name: 'Unknown subscriber' } },
      });

      expect(state.allConversations).toEqual([thread]);
    });

    it('should add conversation if not found on normal view', () => {
      const state = {
        allConversations: [],
        conversationFilters: {},
      };

      const conversation = {
        id: 1,
        status: 'open',
      };

      mutations[types.UPDATE_CONVERSATION](state, conversation);
      expect(state.allConversations).toEqual([conversation]);
    });

    it('should not add conversation if not found on participating view', () => {
      const state = {
        allConversations: [],
        conversationFilters: { conversationType: 'participating' },
      };

      const conversation = {
        id: 1,
        status: 'open',
      };

      mutations[types.UPDATE_CONVERSATION](state, conversation);
      expect(state.allConversations).toEqual([]);
    });

    it('should not add conversation if not found on mention view', () => {
      const state = {
        allConversations: [],
        conversationFilters: { conversationType: 'mention' },
      };

      const conversation = {
        id: 1,
        status: 'open',
      };

      mutations[types.UPDATE_CONVERSATION](state, conversation);
      expect(state.allConversations).toEqual([]);
    });

    it('should add conversation if not found on unattended view', () => {
      const state = {
        allConversations: [],
        conversationFilters: { conversationType: 'unattended' },
      };

      const conversation = {
        id: 1,
        status: 'open',
      };

      mutations[types.UPDATE_CONVERSATION](state, conversation);
      expect(state.allConversations).toEqual([conversation]);
    });

    it('should not emit scroll events for selected conversation metadata updates', () => {
      const state = {
        allConversations: [
          {
            id: 1,
            status: 'open',
            updated_at: 100,
          },
        ],
        selectedChatId: 1,
      };

      const conversation = {
        id: 1,
        status: 'resolved',
        updated_at: 200,
      };

      emitter.emit.mockClear();
      mutations[types.UPDATE_CONVERSATION](state, conversation);
      expect(emitter.emit).not.toHaveBeenCalledWith('SCROLL_TO_MESSAGE');
    });

    it('should ignore updates with older timestamps', () => {
      const state = {
        allConversations: [
          {
            id: 1,
            status: 'open',
            updated_at: 200,
          },
        ],
      };

      const conversation = {
        id: 1,
        status: 'resolved',
        updated_at: 100,
      };

      mutations[types.UPDATE_CONVERSATION](state, conversation);
      expect(state.allConversations[0].status).toEqual('open');
    });

    it('should allow updates with same timestamps', () => {
      const state = {
        allConversations: [
          {
            id: 1,
            status: 'open',
            updated_at: 100,
          },
        ],
      };

      const conversation = {
        id: 1,
        status: 'resolved',
        updated_at: 100,
      };

      mutations[types.UPDATE_CONVERSATION](state, conversation);
      expect(state.allConversations[0].status).toEqual('resolved');
    });

    it('should preserve dataFetched and allMessagesLoaded during update', () => {
      const state = {
        allConversations: [
          {
            id: 1,
            status: 'open',
            updated_at: 100,
            messages: [{ id: 'msg1' }],
            dataFetched: true,
            allMessagesLoaded: true,
          },
        ],
      };

      const conversation = {
        id: 1,
        status: 'resolved',
        updated_at: 200,
        messages: [{ id: 'msg2' }],
      };

      mutations[types.UPDATE_CONVERSATION](state, conversation);
      expect(state.allConversations[0].status).toEqual('resolved');
      expect(state.allConversations[0].dataFetched).toBe(true);
      expect(state.allConversations[0].allMessagesLoaded).toBe(true);
      expect(state.allConversations[0].messages).toEqual([{ id: 'msg1' }]);
    });
  });

  describe('#UPDATE_CONVERSATION_CONTACT', () => {
    it('should update conversation contact data', () => {
      const state = {
        allConversations: [
          { id: 1, meta: { sender: { id: 1, name: 'Old Name' } } },
        ],
      };

      const payload = {
        conversationId: 1,
        id: 1,
        name: 'New Name',
      };

      mutations[types.UPDATE_CONVERSATION_CONTACT](state, payload);
      // The mutation extracts all properties except conversationId
      const { conversationId, ...contact } = payload;
      expect(state.allConversations[0].meta.sender).toEqual(contact);
    });

    it('should do nothing if conversation is not found', () => {
      const state = {
        allConversations: [],
      };

      const payload = {
        conversationId: 1,
        id: 1,
        name: 'New Name',
      };

      mutations[types.UPDATE_CONVERSATION_CONTACT](state, payload);
      expect(state.allConversations).toEqual([]);
    });
  });

  describe('#UPDATE_CONTACT_IN_CONVERSATIONS', () => {
    it('updates loaded direct conversations and communication threads for a contact update', () => {
      const state = {
        allConversations: [
          { id: 1, meta: { sender: { id: 42, name: 'Old direct' } } },
          {
            id: 3,
            is_communication_thread: true,
            meta: {
              sender: { id: 42, name: 'Old thread', phone_number: '+7700' },
            },
          },
          { id: 9, meta: { sender: { id: 99, name: 'Other' } } },
        ],
      };

      mutations[types.UPDATE_CONTACT_IN_CONVERSATIONS](state, {
        id: 42,
        name: 'Updated customer',
      });

      expect(state.allConversations[0].meta.sender).toEqual({
        id: 42,
        name: 'Updated customer',
      });
      expect(state.allConversations[1].meta.sender).toEqual({
        id: 42,
        name: 'Updated customer',
        phone_number: '+7700',
      });
      expect(state.allConversations[2].meta.sender).toEqual({
        id: 99,
        name: 'Other',
      });
    });
  });

  describe('#SET_ACTIVE_INBOX', () => {
    it('should set current inbox as integer', () => {
      const state = {
        currentInbox: null,
      };

      mutations[types.SET_ACTIVE_INBOX](state, '1');
      expect(state.currentInbox).toBe(1);
    });

    it('should set null if no inbox ID provided', () => {
      const state = {
        currentInbox: 1,
      };

      mutations[types.SET_ACTIVE_INBOX](state, null);
      expect(state.currentInbox).toBe(null);
    });
  });

  describe('#CLEAR_CONTACT_CONVERSATIONS', () => {
    it('should remove all conversations with matching contact ID', () => {
      const state = {
        allConversations: [
          { id: 1, meta: { sender: { id: 1 } } },
          { id: 2, meta: { sender: { id: 2 } } },
          { id: 3, meta: { sender: { id: 1 } } },
        ],
      };

      mutations[types.CLEAR_CONTACT_CONVERSATIONS](state, 1);
      expect(state.allConversations).toHaveLength(1);
      expect(state.allConversations[0].id).toBe(2);
    });
  });

  describe('#ADD_CONVERSATION', () => {
    it('should add a new conversation', () => {
      const state = {
        allConversations: [],
      };

      const conversation = { id: 1, messages: [] };
      mutations[types.ADD_CONVERSATION](state, conversation);
      expect(state.allConversations).toEqual([conversation]);
    });

    it('should not add a duplicate conversation', () => {
      const conversation = { id: 1, messages: [] };
      const state = {
        allConversations: [conversation],
      };

      mutations[types.ADD_CONVERSATION](state, { id: 1, messages: [] });
      expect(state.allConversations).toHaveLength(1);
    });
  });

  describe('#DELETE_CONVERSATION', () => {
    it('should delete a conversation', () => {
      const state = {
        allConversations: [{ id: 1, messages: [] }],
      };

      mutations[types.DELETE_CONVERSATION](state, 1);
      expect(state.allConversations).toEqual([]);
    });

    it('does not delete a same-id communication thread when deleting a concrete conversation', () => {
      const thread = {
        id: 1,
        is_communication_thread: true,
        messages: [],
      };
      const state = {
        allConversations: [{ id: 1, messages: [] }, thread],
      };

      mutations[types.DELETE_CONVERSATION](state, 1);

      expect(state.allConversations).toEqual([thread]);
    });
  });

  describe('#SET_LIST_LOADING_STATUS', () => {
    it('should set listLoadingStatus to true', () => {
      const state = {
        listLoadingStatus: false,
      };

      mutations[types.SET_LIST_LOADING_STATUS](state);
      expect(state.listLoadingStatus).toBe(true);
    });
  });

  describe('#CLEAR_LIST_LOADING_STATUS', () => {
    it('preserves loaded chats on failure and clears the error on retry or invalidation', () => {
      const chats = [{ id: 7, messages: [{ id: 42 }] }];
      const state = { allConversations: chats, listLoadingStatus: true };
      mutations[types.CLEAR_LIST_LOADING_STATUS](state, { error: true });
      expect(state.listLoadingError).toBe(true);
      expect(state.allConversations).toBe(chats);
      mutations[types.SET_LIST_LOADING_STATUS](state);
      expect(state.listLoadingError).toBe(false);
      mutations[types.CLEAR_LIST_LOADING_STATUS](state, { error: true });
      mutations[types.CLEAR_LIST_LOADING_STATUS](state);
      expect(state.listLoadingError).toBe(false);
    });

    it('should set listLoadingStatus to false', () => {
      const state = {
        listLoadingStatus: true,
      };

      mutations[types.CLEAR_LIST_LOADING_STATUS](state);
      expect(state.listLoadingStatus).toBe(false);
    });
  });

  describe('#CHANGE_CHAT_STATUS_FILTER', () => {
    it('should update chat status filter', () => {
      const state = {
        chatStatusFilter: 'open',
      };

      mutations[types.CHANGE_CHAT_STATUS_FILTER](state, 'resolved');
      expect(state.chatStatusFilter).toBe('resolved');
    });
  });

  describe('#UPDATE_ASSIGNEE', () => {
    it('should update assignee on conversation', () => {
      const state = {
        allConversations: [{ id: 1, meta: { assignee: null } }],
      };

      const payload = {
        id: 1,
        assignee: { id: 1, name: 'Agent' },
      };

      mutations[types.UPDATE_ASSIGNEE](state, payload);
      expect(state.allConversations[0].meta.assignee).toEqual(payload.assignee);
    });
  });

  describe('#SET_LAST_MESSAGE_ID_IN_SYNC_CONVERSATION', () => {
    it('should update the sync conversation message ID', () => {
      const state = {
        syncConversationsMessages: {},
      };

      mutations[types.SET_LAST_MESSAGE_ID_IN_SYNC_CONVERSATION](state, {
        conversationId: 1,
        messageId: 100,
      });

      expect(state.syncConversationsMessages[1]).toBe(100);
    });

    it('keeps sync cursors separate for typed communication threads', () => {
      const state = {
        syncConversationsMessages: {},
      };

      mutations[types.SET_LAST_MESSAGE_ID_IN_SYNC_CONVERSATION](state, {
        conversationId: 1,
        conversationType: 'communication_thread',
        messageId: 100,
      });

      expect(state.syncConversationsMessages['communication_thread:1']).toBe(
        100
      );
      expect(state.syncConversationsMessages[1]).toBeUndefined();
    });
  });

  describe('communication thread list inbox', () => {
    // The only dialog is in Instagram (reply window closed). WhatsApp is just a
    // reply capability through the contact phone number, so it is the default
    // reply channel but must never become the inbox of the list item.
    const instagramMessage = {
      id: 5,
      conversation_id: 77,
      inbox_id: 707,
      message_type: 0,
      created_at: 400,
    };

    const buildThreadState = () => ({
      allConversations: [
        {
          id: 3,
          is_communication_thread: true,
          communication_thread_id: 3,
          conversation_ids: [77],
          inbox_id: 707,
          updated_at: 400,
          channels: [
            {
              conversation_id: 77,
              inbox_id: 707,
              channel: 'Channel::Instagram',
              can_reply: false,
              can_send_text: false,
              last_activity_at: 400,
              channel_key: 'conversation:77',
            },
            {
              conversation_id: null,
              inbox_id: 101,
              channel: 'Channel::WhatsappWeb',
              can_reply: true,
              can_send_text: true,
              last_activity_at: 0,
              channel_key: 'inbox:101',
            },
          ],
          messages: [instagramMessage],
          last_non_activity_message: instagramMessage,
          meta: { sender: { id: 42, name: 'Customer' } },
        },
      ],
      selectedChatId: 3,
      selectedChatType: 'communication_thread',
    });

    it('keeps the Instagram inbox after the thread history is loaded', () => {
      const state = buildThreadState();

      mutations[types.SET_PREVIOUS_CONVERSATIONS](state, {
        id: 3,
        conversationType: 'communication_thread',
        data: [{ ...instagramMessage, id: 4, created_at: 300 }],
      });

      const thread = state.allConversations[0];
      expect(thread.inbox_id).toBe(707);
      expect(thread.active_reply_channel_inbox_id).toBe(101);
    });

    it('keeps the Instagram inbox when the missing messages are synced', () => {
      const state = buildThreadState();

      mutations[types.SET_MISSING_MESSAGES](state, {
        id: 3,
        conversationType: 'communication_thread',
        data: [instagramMessage],
      });

      expect(state.allConversations[0].inbox_id).toBe(707);
    });

    it('keeps the Instagram inbox on realtime thread patches', () => {
      const state = buildThreadState();

      mutations[types.UPDATE_CONVERSATION](state, {
        id: 3,
        communication_thread_id: 3,
        is_communication_thread: true,
        status: 'open',
        unread_count: 2,
        updated_at: 500,
        timestamp: 500,
      });

      const thread = state.allConversations[0];
      expect(thread.unread_count).toBe(2);
      expect(thread.inbox_id).toBe(707);
      expect(thread.active_reply_channel_inbox_id).toBe(101);
    });

    it('keeps the Instagram inbox for a new Instagram message', () => {
      const state = buildThreadState();

      mutations[types.ADD_MESSAGE_TO_CHAT](state, {
        chatId: 3,
        message: { ...instagramMessage, id: 6, created_at: 500 },
      });

      expect(state.allConversations[0].inbox_id).toBe(707);
    });

    it('shows WhatsApp once the latest message came through WhatsApp', () => {
      const state = buildThreadState();

      mutations[types.ADD_MESSAGE_TO_CHAT](state, {
        chatId: 3,
        message: {
          id: 7,
          conversation_id: 88,
          communication_thread_id: 3,
          inbox_id: 101,
          message_type: 0,
          created_at: 600,
        },
      });

      const thread = state.allConversations[0];
      expect(thread.inbox_id).toBe(101);
      expect(thread.active_reply_channel_inbox_id).toBe(101);
    });
  });

  describe('PWA sync regressions (P1 #2, P1 #3, P2 #2)', () => {
    it('P1 #2: SET_ALL_CONVERSATION keeps fresher card state and does not prune active chat messages on stale null preview', () => {
      const state = {
        selectedChatId: 7,
        selectedChatType: 'communication_thread',
        allConversations: [
          {
            id: 5,
            is_communication_thread: true,
            updated_at: 30,
            last_activity_at: 30,
            unread_count: 2,
            last_non_activity_message: {
              id: 22,
              conversation_id: 50,
              message_type: 0,
              content: 'Fresh message 22',
              created_at: 30,
            },
          },
          {
            id: 7,
            is_communication_thread: true,
            updated_at: 30,
            last_activity_at: 30,
            conversation_ids: [70],
            dataFetched: true,
            allMessagesLoaded: true,
            last_non_activity_message: {
              id: 22,
              conversation_id: 70,
              message_type: 1,
              status: 'sent',
              content: 'Active chat public message',
              created_at: 30,
            },
            messages: [
              {
                id: 22,
                conversation_id: 70,
                message_type: 1,
                status: 'sent',
                content: 'Active chat public message',
                created_at: 30,
              },
            ],
          },
        ],
      };

      mutations[types.SET_ALL_CONVERSATION](state, [
        {
          id: 5,
          is_communication_thread: true,
          updated_at: 20,
          last_activity_at: 20,
          unread_count: 0,
          last_non_activity_message: {
            id: 21,
            conversation_id: 50,
            message_type: 0,
            content: 'Stale message 21',
            created_at: 20,
          },
        },
        {
          id: 7,
          is_communication_thread: true,
          updated_at: 20,
          last_activity_at: 20,
          conversation_ids: [70],
          last_non_activity_message: null,
        },
      ]);

      expect(state.allConversations[0].updated_at).toBe(30);
      expect(state.allConversations[0].unread_count).toBe(2);
      expect(state.allConversations[0].last_non_activity_message).toMatchObject(
        {
          id: 22,
          content: 'Fresh message 22',
        }
      );
      expect(state.allConversations[1].messages).toHaveLength(1);
      expect(state.allConversations[1].messages[0].id).toBe(22);
      expect(state.allConversations[1].last_non_activity_message).toMatchObject(
        {
          id: 22,
          content: 'Active chat public message',
        }
      );
    });

    it('P1 #3: stale HTTP page does not resurrect deleted message content or attachments', () => {
      const state = {
        allConversations: [
          {
            id: 11,
            messages: [
              {
                id: 101,
                conversation_id: 11,
                message_type: 1,
                status: 'sent',
                content: 'Secret text before delete',
                content_type: 'text',
                content_attributes: {},
                attachments: [{ id: 9, file_type: 'image' }],
                created_at: 100,
              },
            ],
            last_non_activity_message: {
              id: 101,
              conversation_id: 11,
              message_type: 1,
              status: 'sent',
              content: 'Secret text before delete',
              content_attributes: {},
              created_at: 100,
            },
          },
        ],
      };

      mutations[types.ADD_MESSAGE](state, {
        id: 101,
        conversation_id: 11,
        message_type: 1,
        status: 'sent',
        content: 'This message was deleted',
        content_type: 'text',
        content_attributes: { deleted: true },
        attachments: [],
        created_at: 100,
        updated_at: 110,
      });

      mutations[types.SET_PREVIOUS_CONVERSATIONS](state, {
        id: 11,
        conversationType: 'conversation',
        data: [
          {
            id: 101,
            conversation_id: 11,
            message_type: 1,
            status: 'sent',
            content: 'Secret text before delete',
            content_type: 'text',
            content_attributes: {},
            attachments: [{ id: 9, file_type: 'image' }],
            created_at: 100,
          },
        ],
      });

      expect(state.allConversations[0].messages[0]).toMatchObject({
        id: 101,
        content: 'This message was deleted',
        content_attributes: { deleted: true },
        attachments: [],
      });
      expect(state.allConversations[0].last_non_activity_message).toMatchObject(
        {
          id: 101,
          content: 'This message was deleted',
          content_attributes: { deleted: true },
        }
      );
    });

    it('P1 #3: stale HTTP page keeps confirmed failed status and provider source_id while explicit retry still transitions', () => {
      const state = {
        allConversations: [
          {
            id: 12,
            messages: [
              {
                id: 202,
                conversation_id: 12,
                message_type: 1,
                status: 'failed',
                source_id: 'wamid.provider.202',
                content: 'Outbound failed',
                content_attributes: {
                  external_error: '131026: Message undeliverable',
                },
                meta: { error: '131026: Message undeliverable' },
                created_at: 200,
                updated_at: 210,
              },
            ],
            last_non_activity_message: {
              id: 202,
              conversation_id: 12,
              message_type: 1,
              status: 'failed',
              source_id: 'wamid.provider.202',
              content: 'Outbound failed',
              content_attributes: {
                external_error: '131026: Message undeliverable',
              },
              created_at: 200,
              updated_at: 210,
            },
          },
        ],
      };

      mutations[types.SET_PREVIOUS_CONVERSATIONS](state, {
        id: 12,
        conversationType: 'conversation',
        data: [
          {
            id: 202,
            conversation_id: 12,
            message_type: 1,
            status: 'sent',
            source_id: null,
            content: 'Outbound failed',
            content_attributes: {},
            created_at: 200,
          },
        ],
      });

      expect(state.allConversations[0].messages[0]).toMatchObject({
        id: 202,
        status: 'failed',
        source_id: 'wamid.provider.202',
        content_attributes: {
          external_error: '131026: Message undeliverable',
        },
      });
      expect(state.allConversations[0].last_non_activity_message).toMatchObject(
        {
          id: 202,
          status: 'failed',
          source_id: 'wamid.provider.202',
        }
      );

      // Explicit retry sets status to progress first, then sent.
      mutations[types.ADD_MESSAGE](state, {
        id: 202,
        conversation_id: 12,
        message_type: 1,
        status: 'progress',
        content: 'Outbound failed',
        created_at: 200,
      });
      mutations[types.ADD_MESSAGE](state, {
        id: 202,
        conversation_id: 12,
        message_type: 1,
        status: 'sent',
        source_id: 'wamid.retry.202',
        content: 'Outbound failed',
        content_attributes: {},
        created_at: 200,
      });

      expect(state.allConversations[0].messages[0]).toMatchObject({
        id: 202,
        status: 'sent',
        source_id: 'wamid.retry.202',
      });
    });

    it('P2 #2: repeated outgoing text does not switch card preview to an older read message unless pending message was replaced', () => {
      const olderReadMessage = {
        id: 1,
        conversation_id: 15,
        message_type: 1,
        status: 'read',
        content: 'Same text',
        created_at: 1000,
      };
      const pendingRepeatMessage = {
        id: 'temp-repeat',
        echo_id: 'temp-repeat',
        conversation_id: 15,
        message_type: 1,
        status: 'progress',
        content: 'Same text',
        created_at: 1020,
      };
      const state = {
        allConversations: [
          {
            id: 15,
            messages: [olderReadMessage],
            last_non_activity_message: olderReadMessage,
          },
        ],
      };

      mutations[types.ADD_MESSAGE](state, pendingRepeatMessage);
      expect(state.allConversations[0].last_non_activity_message).toMatchObject(
        {
          id: 'temp-repeat',
          status: 'progress',
        }
      );

      // Page repeats the already-known read message while temp-repeat is still pending.
      mutations[types.SET_PREVIOUS_CONVERSATIONS](state, {
        id: 15,
        conversationType: 'conversation',
        data: [olderReadMessage],
      });

      expect(state.allConversations[0].messages).toHaveLength(2);
      expect(state.allConversations[0].last_non_activity_message).toMatchObject(
        {
          id: 'temp-repeat',
          status: 'progress',
        }
      );

      // Subsequent page delivers the newly persisted second message, replacing temp-repeat.
      mutations[types.SET_PREVIOUS_CONVERSATIONS](state, {
        id: 15,
        conversationType: 'conversation',
        data: [
          olderReadMessage,
          {
            id: 2,
            conversation_id: 15,
            message_type: 1,
            status: 'sent',
            content: 'Same text',
            created_at: 1019,
          },
        ],
      });

      expect(state.allConversations[0].messages).toHaveLength(2);
      expect(state.allConversations[0].last_non_activity_message).toMatchObject(
        {
          id: 2,
          status: 'sent',
        }
      );
    });

    it('QA R2 P1 #2: SET_PREVIOUS_CONVERSATIONS preserves edited text/attributes without updated_at while advancing delivery status', () => {
      const editedWhatsappMessage = {
        id: 801,
        conversation_id: 21,
        message_type: 1,
        content_type: 'text',
        status: 'sent',
        source_id: 'wamid.801',
        content: 'Edited price: 250 EUR',
        content_attributes: {
          whatsapp_edited_at: 1795637010,
        },
        created_at: 1795637000,
        updated_at: '2026-11-25T20:03:30.000Z',
      };
      const state = {
        allConversations: [
          {
            id: 21,
            messages: [editedWhatsappMessage],
            last_non_activity_message: editedWhatsappMessage,
          },
        ],
      };

      // Stale history page has no updated_at and pre-edit content, even if status is read
      mutations[types.SET_PREVIOUS_CONVERSATIONS](state, {
        id: 21,
        conversationType: 'conversation',
        data: [
          {
            id: 801,
            conversation_id: 21,
            message_type: 1,
            content_type: 'text',
            status: 'read',
            source_id: 'wamid.801',
            content: 'Old price: 200 EUR',
            content_attributes: {},
            created_at: 1795637000,
          },
        ],
      });

      expect(state.allConversations[0].messages[0]).toMatchObject({
        id: 801,
        status: 'read',
        source_id: 'wamid.801',
        content: 'Edited price: 250 EUR',
        content_attributes: {
          whatsapp_edited_at: 1795637010,
        },
        updated_at: '2026-11-25T20:03:30.000Z',
      });
      expect(state.allConversations[0].last_non_activity_message).toMatchObject(
        {
          id: 801,
          status: 'read',
          content: 'Edited price: 250 EUR',
        }
      );
    });

    it('QA R2 P1 #2: subsequent fresher edits and soft-deletes still advance over an earlier edit', () => {
      const firstEdit = {
        id: 802,
        conversation_id: 22,
        message_type: 1,
        content_type: 'text',
        status: 'delivered',
        source_id: 'wamid.802',
        content: 'Edit v1',
        content_attributes: {
          is_edited: true,
          edited_at: '2026-11-25T20:05:01.000Z',
        },
        created_at: 1795637100,
        updated_at: '2026-11-25T20:05:01.000Z',
      };
      const state = {
        allConversations: [
          {
            id: 22,
            messages: [firstEdit],
            last_non_activity_message: firstEdit,
          },
        ],
      };

      // Newer edit arrives via HTTP page (even without updated_at, newer edited_at wins)
      mutations[types.SET_PREVIOUS_CONVERSATIONS](state, {
        id: 22,
        conversationType: 'conversation',
        data: [
          {
            id: 802,
            conversation_id: 22,
            message_type: 1,
            content_type: 'text',
            status: 'delivered',
            source_id: 'wamid.802',
            content: 'Edit v2',
            content_attributes: {
              is_edited: true,
              edited_at: '2026-11-25T20:05:09.000Z',
            },
            created_at: 1795637100,
          },
        ],
      });
      expect(state.allConversations[0].messages[0].content).toBe('Edit v2');

      // Soft-delete still overrides edited message
      mutations[types.SET_PREVIOUS_CONVERSATIONS](state, {
        id: 22,
        conversationType: 'conversation',
        data: [
          {
            id: 802,
            conversation_id: 22,
            message_type: 1,
            content_type: 'text',
            status: 'delivered',
            source_id: 'wamid.802',
            content: 'This message was deleted',
            content_attributes: { deleted: true },
            created_at: 1795637100,
          },
        ],
      });
      expect(state.allConversations[0].messages[0]).toMatchObject({
        id: 802,
        content: 'This message was deleted',
        content_attributes: { deleted: true },
      });
    });

    it('admits an optimistic pending message without conversation_id and promotes the unlinked inbox channel on sent response', () => {
      const state = {
        allConversations: [
          {
            id: 14581,
            is_communication_thread: true,
            conversation_ids: [29280],
            channels: [
              {
                conversation_id: 29280,
                inbox_id: 194,
                channel: 'Channel::Voice',
                channel_key: 'conversation:29280',
              },
              {
                conversation_id: null,
                inbox_id: 199,
                channel: 'Channel::Whatsapp',
                channel_key: 'inbox:199',
              },
            ],
            messages: [],
          },
        ],
      };

      mutations[types.ADD_MESSAGE_TO_CHAT](state, {
        chatId: 14581,
        message: {
          id: 'echo-wa-996',
          echo_id: 'echo-wa-996',
          conversation_id: undefined,
          communicationThreadId: 14581,
          inbox_id: 199,
          content: 'Missed call template',
          message_type: 1,
          status: 'progress',
          created_at: 1796315000,
        },
      });

      expect(state.allConversations[0].messages).toHaveLength(1);
      expect(state.allConversations[0].messages[0]).toMatchObject({
        id: 'echo-wa-996',
        status: 'progress',
      });
      expect(state.allConversations[0].channels[1].channel_key).toBe(
        'inbox:199'
      );

      mutations[types.ADD_MESSAGE_TO_CHAT](state, {
        chatId: 14581,
        message: {
          id: 7001,
          echo_id: 'echo-wa-996',
          conversation_id: 29999,
          communication_thread_id: 14581,
          inbox_id: 199,
          contact_inbox_id: 888,
          content: 'Missed call template',
          message_type: 1,
          status: 'sent',
          created_at: 1796315001,
        },
      });

      expect(state.allConversations[0].messages).toHaveLength(1);
      expect(state.allConversations[0].messages[0]).toMatchObject({
        id: 7001,
        conversation_id: 29999,
        status: 'sent',
      });
      expect(state.allConversations[0].channels[1]).toMatchObject({
        conversation_id: 29999,
        contact_inbox_id: 888,
        channel_key: 'conversation:29999',
      });
      expect(state.allConversations[0].conversation_ids).toContain(29999);
    });

    it('reconciles realtime persisted additional_attributes.echo_id and subsequent HTTP 200 into a single sent row', () => {
      const state = {
        allConversations: [
          {
            id: 14581,
            is_communication_thread: true,
            conversation_ids: [29280],
            channels: [
              {
                conversation_id: 29280,
                inbox_id: 194,
                channel_key: 'conversation:29280',
              },
              {
                conversation_id: null,
                inbox_id: 199,
                channel_key: 'inbox:199',
              },
            ],
            messages: [
              {
                id: 'echo-wa-996-rt',
                echo_id: 'echo-wa-996-rt',
                conversation_id: undefined,
                communicationThreadId: 14581,
                inbox_id: 199,
                content: 'Missed call template',
                message_type: 1,
                status: 'progress',
                created_at: 1796315000,
              },
            ],
          },
        ],
      };

      mutations[types.ADD_MESSAGE_TO_CHAT](state, {
        chatId: 14581,
        message: {
          id: 7010,
          conversation_id: 29999,
          communication_thread_id: 14581,
          inbox_id: 199,
          content: 'Missed call template',
          message_type: 1,
          status: 'sent',
          source_id: 'wamid.7010',
          additional_attributes: { echo_id: 'echo-wa-996-rt' },
          created_at: 1796315001,
        },
      });

      expect(state.allConversations[0].messages).toHaveLength(1);
      expect(state.allConversations[0].messages[0]).toMatchObject({
        id: 7010,
        status: 'sent',
        source_id: 'wamid.7010',
      });

      mutations[types.ADD_MESSAGE_TO_CHAT](state, {
        chatId: 14581,
        message: {
          id: 7010,
          echo_id: 'echo-wa-996-rt',
          conversation_id: 29999,
          communication_thread_id: 14581,
          inbox_id: 199,
          content: 'Missed call template',
          message_type: 1,
          status: 'sent',
          created_at: 1796315001,
        },
      });

      expect(state.allConversations[0].messages).toHaveLength(1);
      expect(state.allConversations[0].messages[0]).toMatchObject({
        id: 7010,
        status: 'sent',
        source_id: 'wamid.7010',
      });
    });

    it('collapses existing duplicate pending and persisted rows sharing server id or echo_id and ignores stale optimistic failed writes', () => {
      const state = {
        allConversations: [
          {
            id: 14581,
            is_communication_thread: true,
            conversation_ids: [29280, 29999],
            channels: [
              {
                conversation_id: 29999,
                inbox_id: 199,
                channel_key: 'conversation:29999',
              },
            ],
            messages: [
              {
                id: 'echo-dup-collapse',
                echo_id: 'echo-dup-collapse',
                communicationThreadId: 14581,
                inbox_id: 199,
                content: 'Hello',
                message_type: 1,
                status: 'progress',
                created_at: 1796315000,
              },
              {
                id: 7015,
                conversation_id: 29999,
                inbox_id: 199,
                content: 'Hello',
                message_type: 1,
                status: 'delivered',
                source_id: 'wamid.7015',
                created_at: 1796315001,
              },
            ],
          },
        ],
      };

      mutations[types.ADD_MESSAGE_TO_CHAT](state, {
        chatId: 14581,
        message: {
          id: 7015,
          echo_id: 'echo-dup-collapse',
          conversation_id: 29999,
          communication_thread_id: 14581,
          inbox_id: 199,
          content: 'Hello',
          message_type: 1,
          status: 'sent',
          created_at: 1796315001,
        },
      });

      expect(state.allConversations[0].messages).toHaveLength(1);
      expect(state.allConversations[0].messages[0]).toMatchObject({
        id: 7015,
        status: 'delivered',
        source_id: 'wamid.7015',
      });

      mutations[types.ADD_MESSAGE_TO_CHAT](state, {
        chatId: 14581,
        message: {
          id: 'echo-dup-collapse',
          echo_id: 'echo-dup-collapse',
          communicationThreadId: 14581,
          inbox_id: 199,
          content: 'Hello',
          message_type: 1,
          status: 'failed',
          created_at: 1796315000,
        },
      });

      expect(state.allConversations[0].messages).toHaveLength(1);
      expect(state.allConversations[0].messages[0]).toMatchObject({
        id: 7015,
        status: 'delivered',
        source_id: 'wamid.7015',
      });
    });

    it('supersedes a temporary local HTTP-failure row with persisted sent status from realtime without source_id and from history fetch while preserving persisted server delivery failures', () => {
      const tempFailed = {
        id: 'echo-local-timeout',
        echo_id: 'echo-local-timeout',
        communicationThreadId: 14581,
        inbox_id: 199,
        content: 'Retry after timeout',
        message_type: 1,
        status: 'failed',
        meta: { error: 'Network Error' },
        created_at: 1796315000,
      };
      const persistedFailed = {
        id: 7020,
        conversation_id: 29999,
        communication_thread_id: 14581,
        inbox_id: 199,
        content: 'Blocked by provider',
        message_type: 1,
        status: 'failed',
        content_attributes: { external_error: 'Recipient blocked' },
        additional_attributes: { echo_id: 'echo-persisted-fail' },
        created_at: 1796315005,
      };
      const state = {
        allConversations: [
          {
            id: 14581,
            is_communication_thread: true,
            conversation_ids: [29280, 29999],
            channels: [
              {
                conversation_id: 29999,
                inbox_id: 199,
                channel_key: 'conversation:29999',
              },
            ],
            last_non_activity_message: tempFailed,
            messages: [tempFailed, persistedFailed],
          },
        ],
      };

      // Realtime event WITHOUT source_id supersedes local HTTP-failure temporary row
      mutations[types.ADD_MESSAGE_TO_CHAT](state, {
        chatId: 14581,
        message: {
          id: 7019,
          conversation_id: 29999,
          communication_thread_id: 14581,
          inbox_id: 199,
          content: 'Retry after timeout',
          message_type: 1,
          status: 'sent',
          source_id: null,
          additional_attributes: { echo_id: 'echo-local-timeout' },
          created_at: 1796315001,
        },
      });

      const confirmedMsg = state.allConversations[0].messages.find(
        m => m.id === 7019
      );
      expect(confirmedMsg).toMatchObject({
        id: 7019,
        status: 'sent',
      });
      expect(confirmedMsg.meta).toBeUndefined();
      expect(state.allConversations[0].last_non_activity_message).toMatchObject(
        {
          id: 7019,
          status: 'sent',
        }
      );

      // History fetch supersedes another temporary local HTTP-failure row AND preserves persisted server delivery failure
      state.allConversations[0].messages.push({
        id: 'echo-history-timeout',
        echo_id: 'echo-history-timeout',
        communicationThreadId: 14581,
        inbox_id: 199,
        content: 'Confirmed in history',
        message_type: 1,
        status: 'failed',
        meta: { error: 'Timeout' },
        created_at: 1796315010,
      });

      mutations[types.SET_PREVIOUS_CONVERSATIONS](state, {
        id: 14581,
        conversationType: 'communication_thread',
        data: [
          {
            id: 7020,
            conversation_id: 29999,
            inbox_id: 199,
            content: 'Blocked by provider',
            message_type: 1,
            status: 'sent',
            additional_attributes: { echo_id: 'echo-persisted-fail' },
            created_at: 1796315005,
          },
          {
            id: 7021,
            conversation_id: 29999,
            inbox_id: 199,
            content: 'Confirmed in history',
            message_type: 1,
            status: 'sent',
            source_id: 'wamid.7021',
            additional_attributes: { echo_id: 'echo-history-timeout' },
            created_at: 1796315011,
          },
        ],
      });

      expect(state.allConversations[0].messages).toHaveLength(3);
      const historyConfirmed = state.allConversations[0].messages.find(
        m => m.id === 7021
      );
      expect(historyConfirmed).toMatchObject({
        id: 7021,
        status: 'sent',
        source_id: 'wamid.7021',
      });
      expect(historyConfirmed.meta).toBeUndefined();
      const keptProviderFailure = state.allConversations[0].messages.find(
        m => m.id === 7020
      );
      expect(keptProviderFailure).toMatchObject({
        id: 7020,
        status: 'failed',
        content_attributes: { external_error: 'Recipient blocked' },
      });
    });

    it('never overwrites persisted server ID 1001 when a temporary all-numeric echo_id 222222224222 is re-emitted', () => {
      const serverMessage = {
        id: 1001,
        conversation_id: 29999,
        communication_thread_id: 14581,
        inbox_id: 199,
        content: 'Numeric echo message',
        message_type: 1,
        status: 'sent',
        additional_attributes: { echo_id: '222222224222' },
        created_at: 1796315001,
      };
      const state = {
        allConversations: [
          {
            id: 14581,
            is_communication_thread: true,
            conversation_ids: [29999],
            channels: [
              {
                conversation_id: 29999,
                inbox_id: 199,
                channel_key: 'conversation:29999',
              },
            ],
            last_non_activity_message: serverMessage,
            messages: [serverMessage],
          },
        ],
      };

      const replayedTemp = {
        id: '222222224222',
        echo_id: '222222224222',
        conversation_id: 29999,
        communicationThreadId: 14581,
        inbox_id: 199,
        content: 'Numeric echo message',
        message_type: 1,
        status: 'progress',
        created_at: 1796315000,
      };

      mutations[types.ADD_MESSAGE_TO_CHAT](state, {
        chatId: 14581,
        message: replayedTemp,
      });
      mutations[types.SET_PREVIOUS_CONVERSATIONS](state, {
        id: 14581,
        conversationType: 'communication_thread',
        data: [replayedTemp],
      });

      expect(state.allConversations[0].messages).toHaveLength(1);
      expect(state.allConversations[0].messages[0]).toMatchObject({
        id: 1001,
        status: 'sent',
      });
      expect(state.allConversations[0].last_non_activity_message).toMatchObject(
        {
          id: 1001,
          status: 'sent',
        }
      );
    });

    it('collapses a stale pending progress row when a partial update matches only by server ID', () => {
      const state = {
        allConversations: [
          {
            id: 14581,
            is_communication_thread: true,
            conversation_ids: [29999],
            channels: [
              {
                conversation_id: 29999,
                inbox_id: 199,
                channel_key: 'conversation:29999',
              },
            ],
            messages: [
              {
                id: 'echo-partial-collapse',
                echo_id: 'echo-partial-collapse',
                communicationThreadId: 14581,
                inbox_id: 199,
                content: 'Partial update test',
                message_type: 1,
                status: 'progress',
                created_at: 1796315000,
              },
              {
                id: 7501,
                conversation_id: 29999,
                inbox_id: 199,
                content: 'Partial update test',
                message_type: 1,
                status: 'sent',
                additional_attributes: { echo_id: 'echo-partial-collapse' },
                created_at: 1796315001,
              },
            ],
          },
        ],
      };

      mutations[types.ADD_MESSAGE_TO_CHAT](state, {
        chatId: 14581,
        message: {
          id: 7501,
          conversation_id: 29999,
          communication_thread_id: 14581,
          inbox_id: 199,
          status: 'delivered',
          source_id: 'wamid.7501',
          created_at: 1796315001,
        },
      });

      expect(state.allConversations[0].messages).toHaveLength(1);
      expect(state.allConversations[0].messages[0]).toMatchObject({
        id: 7501,
        status: 'delivered',
        source_id: 'wamid.7501',
        additional_attributes: { echo_id: 'echo-partial-collapse' },
      });
    });

    it('keeps fresher read status and edited content when collapsing duplicate server rows on an older sent event', () => {
      const state = {
        allConversations: [
          {
            id: 14581,
            is_communication_thread: true,
            conversation_ids: [29999],
            channels: [
              {
                conversation_id: 29999,
                inbox_id: 199,
                channel_key: 'conversation:29999',
              },
            ],
            messages: [
              {
                id: 7601,
                conversation_id: 29999,
                inbox_id: 199,
                content: 'Original text',
                message_type: 1,
                status: 'sent',
                updated_at: 1796315000,
                created_at: 1796315000,
              },
              {
                id: 7601,
                conversation_id: 29999,
                inbox_id: 199,
                content: 'Edited text',
                message_type: 1,
                status: 'read',
                source_id: 'wamid.7601',
                content_attributes: {
                  edited: true,
                  edited_at: 1796315020,
                },
                updated_at: 1796315020,
                created_at: 1796315000,
              },
            ],
          },
        ],
      };

      mutations[types.ADD_MESSAGE_TO_CHAT](state, {
        chatId: 14581,
        message: {
          id: 7601,
          conversation_id: 29999,
          communication_thread_id: 14581,
          inbox_id: 199,
          content: 'Original text',
          message_type: 1,
          status: 'sent',
          updated_at: 1796315000,
          created_at: 1796315000,
        },
      });

      expect(state.allConversations[0].messages).toHaveLength(1);
      expect(state.allConversations[0].messages[0]).toMatchObject({
        id: 7601,
        status: 'read',
        content: 'Edited text',
        source_id: 'wamid.7601',
        content_attributes: {
          edited: true,
          edited_at: 1796315020,
        },
      });
    });

    it('adds confirmed attachments for sent, delivered, and read statuses while excluding failed and progress', () => {
      const state = {
        allConversations: [
          {
            id: 14581,
            is_communication_thread: true,
            conversation_ids: [29999],
            channels: [
              {
                conversation_id: 29999,
                inbox_id: 199,
                channel_key: 'conversation:29999',
              },
            ],
            messages: [],
          },
        ],
        attachments: {
          'communication_thread:14581': [],
          'conversation:29999': [],
        },
        attachmentTotals: {
          'communication_thread:14581': 0,
          'conversation:29999': 0,
        },
      };

      const makeAttachmentMessage = (id, status, attachmentId) => ({
        id,
        conversation_id: 29999,
        communication_thread_id: 14581,
        inbox_id: 199,
        message_type: 1,
        status,
        created_at: 1796316000 + id,
        attachments: [
          {
            id: attachmentId,
            message_id: id,
            file_type: 'file',
            data_url: `https://example.com/file-${attachmentId}.pdf`,
          },
        ],
      });

      const failedMsg = makeAttachmentMessage(1010, 'failed', 501);
      const progressMsg = makeAttachmentMessage(1011, 'progress', 502);
      const deliveredMsg = makeAttachmentMessage(1012, 'delivered', 503);
      const readMsg = makeAttachmentMessage(1013, 'read', 504);

      [failedMsg, progressMsg, deliveredMsg, readMsg].forEach(msg => {
        mutations[types.ADD_MESSAGE_TO_CHAT](state, {
          chatId: 14581,
          message: msg,
        });
        mutations[types.ADD_CONVERSATION_ATTACHMENTS](state, msg);
      });

      expect(
        state.attachments['communication_thread:14581'].map(item => item.id)
      ).toEqual([503, 504]);
      expect(state.attachmentTotals['communication_thread:14581']).toBe(2);
      expect(
        state.attachments['conversation:29999'].map(item => item.id)
      ).toEqual([503, 504]);
      expect(state.attachmentTotals['conversation:29999']).toBe(2);

      mutations[types.DELETE_CONVERSATION_ATTACHMENTS](state, failedMsg);
      expect(
        state.attachments['conversation:29999'].map(item => item.id)
      ).toEqual([503, 504]);

      mutations[types.DELETE_CONVERSATION_ATTACHMENTS](state, deliveredMsg);
      expect(
        state.attachments['conversation:29999'].map(item => item.id)
      ).toEqual([504]);
      expect(state.attachmentTotals['conversation:29999']).toBe(1);
      expect(
        state.attachments['communication_thread:14581'].map(item => item.id)
      ).toEqual([504]);
      expect(state.attachmentTotals['communication_thread:14581']).toBe(1);
    });

    it('never lets incoming message 1002 with same text and no echo_id overwrite persisted message 1001 retrying in progress', () => {
      const persistedRetrying = {
        id: 1001,
        conversation_id: 29999,
        communication_thread_id: 14581,
        inbox_id: 199,
        content: 'Duplicate text',
        message_type: 1,
        status: 'progress',
        created_at: 1796315000,
      };
      const incomingSameText = {
        id: 1002,
        conversation_id: 29999,
        communication_thread_id: 14581,
        inbox_id: 199,
        content: 'Duplicate text',
        message_type: 1,
        status: 'sent',
        created_at: 1796315002,
      };
      const state = {
        allConversations: [
          {
            id: 14581,
            is_communication_thread: true,
            conversation_ids: [29999],
            channels: [
              {
                conversation_id: 29999,
                inbox_id: 199,
                channel_key: 'conversation:29999',
              },
            ],
            messages: [persistedRetrying],
            last_non_activity_message: persistedRetrying,
          },
          {
            id: 29999,
            is_communication_thread: false,
            messages: [persistedRetrying],
            last_non_activity_message: persistedRetrying,
          },
        ],
        attachments: {},
      };

      mutations[types.ADD_MESSAGE](state, incomingSameText);
      mutations[types.ADD_MESSAGE_TO_CHAT](state, {
        chatId: 14581,
        message: incomingSameText,
      });

      expect(state.allConversations[0].messages.map(m => m.id)).toEqual([
        1001, 1002,
      ]);
      expect(state.allConversations[1].messages.map(m => m.id)).toEqual([
        1001, 1002,
      ]);

      mutations[types.SET_PREVIOUS_CONVERSATIONS](state, {
        id: 14581,
        conversationType: 'communication_thread',
        data: [incomingSameText],
      });
      expect(state.allConversations[0].messages.map(m => m.id)).toEqual([
        1001, 1002,
      ]);
    });

    it('merges read status and edited content order-independently across live mutations, history merge, and duplicate collapse', () => {
      const readOldText = {
        id: 1001,
        conversation_id: 29999,
        communication_thread_id: 14581,
        inbox_id: 199,
        message_type: 1,
        content: 'Old text',
        status: 'read',
        source_id: 'tg.1001',
        content_attributes: {},
        created_at: 1796310000,
        updated_at: 1796310003,
      };
      const sentEditedText = {
        id: 1001,
        conversation_id: 29999,
        communication_thread_id: 14581,
        inbox_id: 199,
        message_type: 1,
        content: 'Edited text',
        status: 'sent',
        source_id: 'tg.1001',
        content_attributes: { edited: true },
        created_at: 1796310000,
        updated_at: 1796310002,
      };

      const makeThreadState = (initialMessages = []) => ({
        allConversations: [
          {
            id: 14581,
            is_communication_thread: true,
            conversation_ids: [29999],
            channels: [
              {
                conversation_id: 29999,
                inbox_id: 199,
                channel_key: 'conversation:29999',
              },
            ],
            messages: initialMessages,
            last_non_activity_message: initialMessages[0] || null,
          },
        ],
        attachments: {},
      });

      const expectedMerged = {
        id: 1001,
        status: 'read',
        content: 'Edited text',
        source_id: 'tg.1001',
        content_attributes: { edited: true },
        updated_at: 1796310003,
      };

      // 1. Live mutations: [read, edit] and [edit, read]
      [
        [readOldText, sentEditedText],
        [sentEditedText, readOldText],
      ].forEach(([first, second]) => {
        const state = makeThreadState();
        mutations[types.ADD_MESSAGE_TO_CHAT](state, {
          chatId: 14581,
          message: first,
        });
        mutations[types.ADD_MESSAGE_TO_CHAT](state, {
          chatId: 14581,
          message: second,
        });

        expect(state.allConversations[0].messages).toHaveLength(1);
        expect(state.allConversations[0].messages[0]).toMatchObject(
          expectedMerged
        );
        expect(
          state.allConversations[0].last_non_activity_message
        ).toMatchObject(expectedMerged);
      });

      // 2. History merge via SET_PREVIOUS_CONVERSATIONS: [read, edit] and [edit, read]
      [
        [readOldText, sentEditedText],
        [sentEditedText, readOldText],
      ].forEach(([existing, incoming]) => {
        const state = makeThreadState([existing]);
        mutations[types.SET_PREVIOUS_CONVERSATIONS](state, {
          id: 14581,
          conversationType: 'communication_thread',
          data: [incoming],
        });

        expect(state.allConversations[0].messages).toHaveLength(1);
        expect(state.allConversations[0].messages[0]).toMatchObject(
          expectedMerged
        );
        expect(
          state.allConversations[0].last_non_activity_message
        ).toMatchObject(expectedMerged);
      });

      // 3. Duplicate server rows already in chat.messages in both orders
      [
        [readOldText, sentEditedText],
        [sentEditedText, readOldText],
      ].forEach(duplicates => {
        const state = makeThreadState(duplicates);
        mutations[types.ADD_MESSAGE_TO_CHAT](state, {
          chatId: 14581,
          message: {
            ...readOldText,
            status: 'delivered',
            updated_at: 1796310001,
          },
        });

        expect(state.allConversations[0].messages).toHaveLength(1);
        expect(state.allConversations[0].messages[0]).toMatchObject(
          expectedMerged
        );
      });
    });

    it('keeps latest consecutive edit2 across out-of-order read status events in live, history, and duplicate paths', () => {
      const makeThreadState = (messages = []) => ({
        allConversations: [
          {
            id: 14581,
            is_communication_thread: true,
            conversation_ids: [29999],
            channels: [{ conversation_id: 29999, inbox_id: 199 }],
            messages: [...messages],
            last_non_activity_message: messages[messages.length - 1] || null,
          },
        ],
        attachments: {},
        attachmentTotals: {},
      });

      const edit1 = {
        id: 8801,
        conversation_id: 29999,
        communication_thread_id: 14581,
        inbox_id: 199,
        content: 'edit1',
        message_type: 1,
        status: 'sent',
        source_id: 'wamid.8801',
        content_attributes: { edited: true },
        created_at: 1796310000,
        updated_at: 1796310002,
      };
      const edit2 = {
        id: 8801,
        conversation_id: 29999,
        communication_thread_id: 14581,
        inbox_id: 199,
        content: 'edit2',
        message_type: 1,
        status: 'sent',
        source_id: 'wamid.8801',
        content_attributes: { edited: true },
        created_at: 1796310000,
        updated_at: 1796310003,
      };
      const readOriginalText = {
        id: 8801,
        conversation_id: 29999,
        communication_thread_id: 14581,
        inbox_id: 199,
        content: 'orig',
        message_type: 1,
        status: 'read',
        source_id: 'wamid.8801',
        content_attributes: {},
        created_at: 1796310000,
        updated_at: 1796310004,
      };
      const readStaleEdit1StatusEvent = {
        id: 8801,
        conversation_id: 29999,
        communication_thread_id: 14581,
        inbox_id: 199,
        content: 'edit1',
        message_type: 1,
        status: 'read',
        source_id: 'wamid.8801',
        content_attributes: { edited: true },
        previous_changes: { status: ['sent', 'read'] },
        created_at: 1796310000,
        updated_at: 1796310004,
      };
      const edit2WithPreviousChanges = {
        ...edit2,
        previous_changes: { content: ['edit1', 'edit2'] },
      };
      const readStaleEdit1WithoutChanges = {
        id: 8801,
        conversation_id: 29999,
        communication_thread_id: 14581,
        inbox_id: 199,
        content: 'edit1',
        message_type: 1,
        status: 'read',
        source_id: 'wamid.8801',
        content_attributes: { edited: true },
        created_at: 1796310000,
        updated_at: 1796310004,
      };
      const expected = {
        id: 8801,
        content: 'edit2',
        status: 'read',
        content_attributes: { edited: true },
      };

      const sequences = [
        [readOriginalText, edit1, edit2],
        [readOriginalText, edit2, edit1],
        [edit1, readOriginalText, edit2],
        [edit2, readStaleEdit1StatusEvent],
        [readStaleEdit1StatusEvent, edit2],
        [readStaleEdit1StatusEvent, edit1, edit2],
        [edit1, readStaleEdit1StatusEvent, edit2],
        [edit2WithPreviousChanges, readStaleEdit1WithoutChanges],
        [readStaleEdit1WithoutChanges, edit2WithPreviousChanges],
      ];

      sequences.forEach(sequence => {
        // 1. Live updates path
        const liveState = makeThreadState();
        sequence.forEach(snapshot => {
          mutations[types.ADD_MESSAGE_TO_CHAT](liveState, {
            chatId: 14581,
            message: { ...snapshot },
          });
        });
        expect(liveState.allConversations[0].messages).toHaveLength(1);
        expect(liveState.allConversations[0].messages[0]).toMatchObject(
          expected
        );
        expect(
          liveState.allConversations[0].last_non_activity_message
        ).toMatchObject(expected);

        // 2. History merge path
        const historyState = makeThreadState([{ ...sequence[0] }]);
        sequence.slice(1).forEach(snapshot => {
          mutations[types.SET_PREVIOUS_CONVERSATIONS](historyState, {
            id: 14581,
            conversationType: 'communication_thread',
            data: [{ ...snapshot }],
          });
        });
        expect(historyState.allConversations[0].messages).toHaveLength(1);
        expect(historyState.allConversations[0].messages[0]).toMatchObject(
          expected
        );

        // 3. Duplicate persisted consolidation path
        const dupState = makeThreadState(sequence.map(item => ({ ...item })));
        mutations[types.ADD_MESSAGE_TO_CHAT](dupState, {
          chatId: 14581,
          message: {
            ...edit1,
            status: 'delivered',
            updated_at: 1796310001,
          },
        });
        expect(dupState.allConversations[0].messages).toHaveLength(1);
        expect(dupState.allConversations[0].messages[0]).toMatchObject(
          expected
        );
      });
    });

    it('preserves existing unlinked channels in UPDATE_CONVERSATION and list reconciliation while updating linked channel metadata', () => {
      const linkedInstagram = {
        conversation_id: 29999,
        inbox_id: 101,
        channel_key: 'conversation:29999',
        channel: 'Channel::Instagram',
        status: 'open',
        unread_count: 3,
        last_activity_at: 1796310000,
        can_reply: false,
      };
      const unlinkedWhatsapp = {
        conversation_id: null,
        inbox_id: 199,
        channel_key: 'inbox:199',
        channel: 'Channel::Whatsapp',
        status: null,
        can_reply: true,
        requires_template: true,
      };

      const state = {
        selectedChatId: 14581,
        selectedChatType: 'communication_thread',
        allConversations: [
          {
            id: 14581,
            communication_thread_id: 14581,
            is_communication_thread: true,
            conversation_ids: [29999],
            channels: [linkedInstagram, unlinkedWhatsapp],
            unread_count: 3,
            status: 'open',
            can_reply: true,
            updated_at: 1796310000,
            messages: [],
          },
        ],
      };

      // 1. Linked-only realtime update (e.g. update_last_seen / labels / status) must preserve unlinked inbox 199
      mutations[types.UPDATE_CONVERSATION](state, {
        id: 14581,
        communication_thread_id: 14581,
        is_communication_thread: true,
        unread_count: 0,
        status: 'resolved',
        updated_at: 1796310010,
        channels: [
          {
            ...linkedInstagram,
            unread_count: 0,
            status: 'resolved',
            last_activity_at: 1796310010,
          },
        ],
      });

      expect(state.allConversations[0].channels).toEqual([
        expect.objectContaining({
          conversation_id: 29999,
          inbox_id: 101,
          unread_count: 0,
          status: 'resolved',
          last_activity_at: 1796310010,
        }),
        expect.objectContaining({
          conversation_id: null,
          inbox_id: 199,
          channel_key: 'inbox:199',
        }),
      ]);
      expect(state.allConversations[0].can_reply).toBe(true);
      expect(state.allConversations[0].conversation_ids).toEqual([29999]);

      // 2. List reconciliation (SET_ALL_CONVERSATION) carrying linked-only index payload preserves unlinked inbox 199 on selected thread
      mutations[types.SET_ALL_CONVERSATION](state, [
        {
          id: 14581,
          communication_thread_id: 14581,
          is_communication_thread: true,
          conversation_ids: [29999],
          unread_count: 0,
          status: 'resolved',
          can_reply: false,
          updated_at: 1796310015,
          channels: [
            {
              ...linkedInstagram,
              unread_count: 0,
              status: 'resolved',
              last_activity_at: 1796310015,
            },
          ],
        },
      ]);
      expect(state.allConversations[0].channels).toHaveLength(2);
      expect(
        state.allConversations[0].channels.find(ch => ch.inbox_id === 199)
      ).toMatchObject({ conversation_id: null, channel_key: 'inbox:199' });
      expect(state.allConversations[0].can_reply).toBe(true);

      // 3. When inbox 199 becomes linked, the old unlinked entry is replaced without duplication
      mutations[types.UPDATE_CONVERSATION](state, {
        id: 14581,
        communication_thread_id: 14581,
        is_communication_thread: true,
        updated_at: 1796310020,
        channels: [
          { ...linkedInstagram, status: 'open', unread_count: 0 },
          {
            conversation_id: 30001,
            inbox_id: 199,
            channel_key: 'conversation:30001',
            channel: 'Channel::Whatsapp',
            status: 'open',
            unread_count: 0,
            last_activity_at: 1796310020,
            can_reply: true,
          },
        ],
      });
      expect(state.allConversations[0].channels).toHaveLength(2);
      expect(
        state.allConversations[0].channels.filter(ch => ch.inbox_id === 199)
      ).toEqual([
        expect.objectContaining({
          conversation_id: 30001,
          inbox_id: 199,
          channel_key: 'conversation:30001',
        }),
      ]);
      expect(state.allConversations[0].conversation_ids).toEqual([
        29999, 30001,
      ]);

      // 4. Authoritative payload that includes unlinked channels replaces unlinked list cleanly
      const updatedUnlinkedSms = {
        conversation_id: null,
        inbox_id: 205,
        channel_key: 'inbox:205',
        channel: 'Channel::Sms',
        status: null,
        can_reply: true,
      };
      mutations[types.UPDATE_CONVERSATION](state, {
        id: 14581,
        communication_thread_id: 14581,
        is_communication_thread: true,
        updated_at: 1796310030,
        channels: [
          { ...linkedInstagram, status: 'open', unread_count: 0 },
          updatedUnlinkedSms,
        ],
      });
      expect(state.allConversations[0].channels).toEqual([
        expect.objectContaining({ conversation_id: 29999, inbox_id: 101 }),
        expect.objectContaining({
          conversation_id: null,
          inbox_id: 205,
          channel_key: 'inbox:205',
        }),
      ]);

      // 5. Full payload with channels_complete: true removes the last unlinked channel cleanly
      mutations[types.UPDATE_CONVERSATION](state, {
        id: 14581,
        communication_thread_id: 14581,
        is_communication_thread: true,
        updated_at: 1796310040,
        channels_complete: true,
        channels: [
          {
            ...linkedInstagram,
            status: 'resolved',
            can_reply: false,
            can_send_text: false,
            requires_template: false,
          },
        ],
      });
      expect(state.allConversations[0].channels).toEqual([
        expect.objectContaining({ conversation_id: 29999, inbox_id: 101 }),
      ]);
      expect(state.allConversations[0].can_reply).toBe(false);
    });

    it('never reverts edit2 back to edit1 on repeated read-receipt snapshot without previous_changes (with or without content_version)', () => {
      [true, false].forEach(withVersion => {
        const state = {
          selectedChatId: 14581,
          selectedChatType: 'communication_thread',
          allConversations: [
            {
              id: 14581,
              communication_thread_id: 14581,
              is_communication_thread: true,
              conversation_ids: [29999],
              channels: [{ conversation_id: 29999, inbox_id: 199 }],
              messages: [
                {
                  id: 7001,
                  conversation_id: 29999,
                  communication_thread_id: 14581,
                  inbox_id: 199,
                  content: 'original',
                  status: 'sent',
                  created_at: 1796315000,
                  updated_at: 1796315000,
                  content_attributes: {},
                },
              ],
            },
          ],
        };

        const edit1Attrs = withVersion
          ? {
              edited: true,
              content_version: 1,
              edited_at: '2026-12-04T10:00:01.000Z',
            }
          : { edited: true };
        const edit2Attrs = withVersion
          ? {
              edited: true,
              content_version: 2,
              edited_at: '2026-12-04T10:00:02.000Z',
            }
          : { edited: true };

        // edit1 -> edit2 via ordinary message.updated with previous_changes
        mutations[types.ADD_MESSAGE_TO_CHAT](state, {
          chatId: 14581,
          message: {
            id: 7001,
            conversation_id: 29999,
            communication_thread_id: 14581,
            inbox_id: 199,
            content: 'edit 1',
            status: 'sent',
            created_at: 1796315000,
            updated_at: 1796315001,
            content_attributes: edit1Attrs,
            previous_changes: { content: ['original', 'edit 1'] },
          },
        });
        mutations[types.ADD_MESSAGE_TO_CHAT](state, {
          chatId: 14581,
          message: {
            id: 7001,
            conversation_id: 29999,
            communication_thread_id: 14581,
            inbox_id: 199,
            content: 'edit 2',
            status: 'sent',
            created_at: 1796315000,
            updated_at: 1796315002,
            content_attributes: edit2Attrs,
            previous_changes: { content: ['edit 1', 'edit 2'] },
          },
        });

        // Ordinary read receipt carrying stale edit 1 advances status -> read
        mutations[types.ADD_MESSAGE_TO_CHAT](state, {
          chatId: 14581,
          message: {
            id: 7001,
            conversation_id: 29999,
            communication_thread_id: 14581,
            inbox_id: 199,
            content: 'edit 1',
            status: 'read',
            created_at: 1796315000,
            updated_at: 1796315003,
            content_attributes: edit1Attrs,
            previous_changes: { status: ['sent', 'read'] },
          },
        });

        // Repeated stale thread snapshot WITHOUT previous_changes (status already read)
        mutations[types.ADD_MESSAGE_TO_CHAT](state, {
          chatId: 14581,
          message: {
            id: 7001,
            conversation_id: 29999,
            communication_thread_id: 14581,
            inbox_id: 199,
            content: 'edit 1',
            status: 'read',
            created_at: 1796315000,
            updated_at: 1796315004,
            content_attributes: edit1Attrs,
          },
        });

        expect(state.allConversations[0].messages[0].content).toBe('edit 2');
        expect(state.allConversations[0].messages[0].status).toBe('read');
      });
    });

    it('never reverts edit2 when edit1 and edit2 arrive as snapshots followed by stale read snapshot with newer updated_at', () => {
      [true, false].forEach(withVersion => {
        const state = {
          selectedChatId: 14581,
          selectedChatType: 'communication_thread',
          allConversations: [
            {
              id: 14581,
              communication_thread_id: 14581,
              is_communication_thread: true,
              conversation_ids: [29999],
              channels: [{ conversation_id: 29999, inbox_id: 199 }],
              messages: [
                {
                  id: 7002,
                  conversation_id: 29999,
                  communication_thread_id: 14581,
                  inbox_id: 199,
                  content: 'original',
                  status: 'sent',
                  created_at: 1796316000,
                  updated_at: 1796316000,
                  content_attributes: {},
                },
              ],
            },
          ],
        };

        const edit1Attrs = withVersion
          ? {
              edited: true,
              content_version: 1,
              edited_at: '2026-12-04T10:10:01.000Z',
            }
          : { edited: true };
        const edit2Attrs = withVersion
          ? {
              edited: true,
              content_version: 2,
              edited_at: '2026-12-04T10:10:02.000Z',
            }
          : { edited: true };

        // Snapshot edit 1 (no previous_changes)
        mutations[types.ADD_MESSAGE_TO_CHAT](state, {
          chatId: 14581,
          message: {
            id: 7002,
            conversation_id: 29999,
            communication_thread_id: 14581,
            inbox_id: 199,
            content: 'edit 1',
            status: 'sent',
            created_at: 1796316000,
            updated_at: 1796316001,
            content_attributes: edit1Attrs,
          },
        });
        // Snapshot edit 2 (no previous_changes)
        mutations[types.ADD_MESSAGE_TO_CHAT](state, {
          chatId: 14581,
          message: {
            id: 7002,
            conversation_id: 29999,
            communication_thread_id: 14581,
            inbox_id: 199,
            content: 'edit 2',
            status: 'sent',
            created_at: 1796316000,
            updated_at: 1796316002,
            content_attributes: edit2Attrs,
          },
        });
        // Stale read snapshot with edit 1 and newer updated_at (no previous_changes)
        mutations[types.ADD_MESSAGE_TO_CHAT](state, {
          chatId: 14581,
          message: {
            id: 7002,
            conversation_id: 29999,
            communication_thread_id: 14581,
            inbox_id: 199,
            content: 'edit 1',
            status: 'read',
            created_at: 1796316000,
            updated_at: 1796316010,
            content_attributes: edit1Attrs,
          },
        });

        expect(state.allConversations[0].messages[0].content).toBe('edit 2');
        expect(state.allConversations[0].messages[0].status).toBe('read');

        if (withVersion) {
          // Intentional third edit back to "edit 1" with content_version: 3 succeeds
          mutations[types.ADD_MESSAGE_TO_CHAT](state, {
            chatId: 14581,
            message: {
              id: 7002,
              conversation_id: 29999,
              communication_thread_id: 14581,
              inbox_id: 199,
              content: 'edit 1',
              status: 'read',
              created_at: 1796316000,
              updated_at: 1796316015,
              content_attributes: {
                edited: true,
                content_version: 3,
                edited_at: '2026-12-04T10:10:15.000Z',
              },
            },
          });
          expect(state.allConversations[0].messages[0].content).toBe('edit 1');
        }
      });
    });

    it('clears attachments on a deleted message even when the deletion snapshot arrives with status sent after read', () => {
      const state = {
        selectedChatId: 14581,
        selectedChatType: 'communication_thread',
        attachments: {
          'communication_thread:14581': [
            {
              id: 901,
              message_id: 8001,
              data_url: 'https://example.com/a.pdf',
            },
          ],
          'conversation:29999': [
            {
              id: 901,
              message_id: 8001,
              data_url: 'https://example.com/a.pdf',
            },
          ],
        },
        attachmentTotals: {
          'communication_thread:14581': 1,
          'conversation:29999': 1,
        },
        allConversations: [
          {
            id: 14581,
            communication_thread_id: 14581,
            is_communication_thread: true,
            conversation_ids: [29999],
            channels: [{ conversation_id: 29999, inbox_id: 199 }],
            messages: [
              {
                id: 8001,
                conversation_id: 29999,
                communication_thread_id: 14581,
                inbox_id: 199,
                content: 'Attached report',
                status: 'read',
                created_at: 1796317000,
                updated_at: 1796317005,
                content_attributes: {},
                attachments: [
                  {
                    id: 901,
                    message_id: 8001,
                    data_url: 'https://example.com/a.pdf',
                  },
                ],
              },
            ],
          },
        ],
      };

      // Deletion snapshot arrives with status: 'sent' (regressed relative to 'read') and omits attachments
      mutations[types.ADD_MESSAGE_TO_CHAT](state, {
        chatId: 14581,
        message: {
          id: 8001,
          conversation_id: 29999,
          communication_thread_id: 14581,
          inbox_id: 199,
          content: 'This message was deleted',
          status: 'sent',
          created_at: 1796317000,
          updated_at: 1796317010,
          content_attributes: { deleted: true },
        },
      });

      const merged = state.allConversations[0].messages[0];
      expect(merged.content_attributes.deleted).toBe(true);
      expect(merged.status).toBe('read');
      expect(merged.attachments).toEqual([]);
      expect(state.attachments['communication_thread:14581']).toEqual([]);
      expect(state.attachmentTotals['communication_thread:14581']).toBe(0);
      expect(state.attachments['conversation:29999']).toEqual([]);
      expect(state.attachmentTotals['conversation:29999']).toBe(0);
    });

    it('applies the 4th saved text cleanly across monotonic content_version 1 -> 2 -> 3 -> 4', () => {
      const state = {
        selectedChatId: 14581,
        selectedChatType: 'communication_thread',
        allConversations: [
          {
            id: 14581,
            communication_thread_id: 14581,
            is_communication_thread: true,
            conversation_ids: [29999],
            channels: [{ conversation_id: 29999, inbox_id: 199 }],
            messages: [
              {
                id: 7004,
                conversation_id: 29999,
                communication_thread_id: 14581,
                inbox_id: 199,
                content: 'original text',
                status: 'sent',
                created_at: 1796318000,
                updated_at: 1796318000,
                content_attributes: {},
              },
            ],
          },
        ],
      };

      [
        {
          version: 1,
          content: 'edit 1',
          ts: 1796318005,
          editedAt: '2026-12-04T10:20:05.000Z',
        },
        {
          version: 2,
          content: 'edit 2',
          ts: 1796318006,
          editedAt: '2026-12-04T10:20:06.000Z',
        },
        {
          version: 3,
          content: 'edit 3',
          ts: 1796318007,
          editedAt: '2026-12-04T10:20:07.000Z',
        },
        {
          version: 4,
          content: 'edit 4 slow',
          ts: 1796318008,
          editedAt: '2026-12-04T10:20:08.000Z',
        },
      ].forEach(({ version, content, ts, editedAt }) => {
        mutations[types.ADD_MESSAGE_TO_CHAT](state, {
          chatId: 14581,
          message: {
            id: 7004,
            conversation_id: 29999,
            communication_thread_id: 14581,
            inbox_id: 199,
            content,
            status: 'read',
            created_at: 1796318000,
            updated_at: ts,
            content_attributes: {
              edited: true,
              content_version: version,
              edited_at: editedAt,
            },
          },
        });
      });

      expect(state.allConversations[0].messages[0].content).toBe('edit 4 slow');
      expect(
        state.allConversations[0].messages[0].content_attributes.content_version
      ).toBe(4);
    });
  });
});

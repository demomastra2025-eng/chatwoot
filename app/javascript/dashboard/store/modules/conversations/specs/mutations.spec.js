import { afterEach, describe, expect, it, vi } from 'vitest';

import { getLastMessage } from 'dashboard/helper/conversationHelper';
import { getLastNonActivityMessage } from '../helpers';
import { mutations } from '../index';
import types from '../../../mutation-types';
import { BUS_EVENTS } from '../../../../../shared/constants/busEvents';
import { emitter } from 'shared/helpers/mitt';

describe('#mutations', () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  describe('#SET_CURRENT_CHAT_WINDOW', () => {
    it('drops the first-unread cursor of an earlier open of the same chat', () => {
      const chat = {
        id: 7,
        is_communication_thread: true,
        dataFetched: true,
        messages: [{ id: 150 }],
        meta: { sender: { id: 3 }, first_unread_message_id: 77 },
      };
      const state = {
        selectedChatId: null,
        selectedChatType: null,
        allConversations: [
          { id: 7, meta: { first_unread_message_id: 5 } },
          chat,
        ],
      };

      mutations[types.SET_CURRENT_CHAT_WINDOW](state, chat);

      expect(state.selectedChatId).toBe(7);
      expect(state.selectedChatType).toBe('communication_thread');
      expect(chat.meta).toEqual({
        sender: { id: 3 },
        first_unread_message_id: null,
      });
      // a direct conversation with the same id keeps its own cursor
      expect(state.allConversations[0].meta.first_unread_message_id).toBe(5);
    });

    it('preserves the unread cursor when resuming an already open chat', () => {
      const chat = {
        id: 7,
        is_communication_thread: true,
        messages: [{ id: 150 }],
        meta: { sender: { id: 3 }, first_unread_message_id: 77 },
      };
      const state = {
        selectedChatId: null,
        selectedChatType: null,
        allConversations: [chat],
      };

      mutations[types.SET_CURRENT_CHAT_WINDOW](state, {
        ...chat,
        preserveUnreadCursor: true,
      });

      expect(state.selectedChatId).toBe(7);
      expect(state.selectedChatType).toBe('communication_thread');
      expect(chat.meta.first_unread_message_id).toBe(77);
    });

    it('selects a chat without meta', () => {
      const chat = { id: 11, messages: [] };
      const state = { allConversations: [chat] };

      mutations[types.SET_CURRENT_CHAT_WINDOW](state, chat);

      expect(state.selectedChatId).toBe(11);
      expect(state.selectedChatType).toBe('conversation');
      expect(chat.meta).toBeUndefined();
    });
  });

  describe('#UPDATE_CONVERSATION', () => {
    it('updates selected conversation metadata without forcing the message list to bottom', () => {
      const emitSpy = vi.spyOn(emitter, 'emit');
      const state = {
        selectedChatId: 7,
        selectedChatType: 'communication_thread',
        allConversations: [
          {
            id: 7,
            is_communication_thread: true,
            updated_at: 1,
            messages: [],
            channels: [],
          },
        ],
      };

      mutations[types.UPDATE_CONVERSATION](state, {
        id: 7,
        is_communication_thread: true,
        updated_at: 2,
        unread_count: 0,
      });

      expect(state.allConversations[0].unread_count).toBe(0);
      expect(emitSpy).not.toHaveBeenCalledWith(BUS_EVENTS.SCROLL_TO_MESSAGE);
    });

    it('does not scroll a selected communication thread for same-id child conversation messages', () => {
      const emitSpy = vi.spyOn(emitter, 'emit');
      const state = {
        selectedChatId: 7,
        selectedChatType: 'communication_thread',
        allConversations: [
          {
            id: 7,
            messages: [],
          },
        ],
      };

      mutations[types.ADD_MESSAGE](state, {
        id: 99,
        conversation_id: 7,
        created_at: 2,
        conversation: { unread_count: 1 },
      });

      expect(emitSpy).not.toHaveBeenCalledWith(BUS_EVENTS.SCROLL_TO_MESSAGE);
    });

    it('preserves communication thread assignee when realtime meta omits assignee', () => {
      const state = {
        selectedChatId: 7,
        selectedChatType: 'communication_thread',
        allConversations: [
          {
            id: 7,
            is_communication_thread: true,
            updated_at: 1,
            meta: {
              sender: { id: 42, name: 'Old customer' },
              assignee: { id: 179, name: 'John' },
              team: { id: 5, name: 'Sales' },
            },
            messages: [],
            channels: [{ conversation_id: 11, inbox_id: 101 }],
          },
        ],
      };

      mutations[types.UPDATE_CONVERSATION](state, {
        id: 7,
        communication_thread_id: 7,
        is_communication_thread: true,
        updated_at: 2,
        source_event: 'message.created',
        meta: {
          sender: { id: 42, name: 'New customer' },
          channel: 'CommunicationThread',
        },
        channels: [{ conversation_id: 11, inbox_id: 101 }],
      });

      expect(state.allConversations[0].meta).toMatchObject({
        sender: { id: 42, name: 'New customer' },
        assignee: { id: 179, name: 'John' },
        team: { id: 5, name: 'Sales' },
      });
    });

    it('replaces and clears communication thread assignment from realtime meta', () => {
      const state = {
        selectedChatId: 7,
        selectedChatType: 'communication_thread',
        allConversations: [
          {
            id: 7,
            is_communication_thread: true,
            updated_at: 1,
            meta: {
              sender: { id: 42, name: 'Customer' },
              assignee: { id: 179, name: 'John' },
              assignee_type: 'User',
              team: { id: 5, name: 'Sales' },
            },
            messages: [],
            channels: [{ conversation_id: 11, inbox_id: 101 }],
          },
        ],
      };

      mutations[types.UPDATE_CONVERSATION](state, {
        id: 7,
        communication_thread_id: 7,
        is_communication_thread: true,
        updated_at: 2,
        source_event: 'conversation.assignee_changed',
        meta: {
          assignee: { id: 87, name: 'Жандаулет Гусман' },
          assignee_type: 'User',
          channel: 'CommunicationThread',
          team: { id: 9, name: 'Support' },
        },
        channels: [{ conversation_id: 11, inbox_id: 101 }],
      });

      expect(state.allConversations[0].meta).toMatchObject({
        assignee: { id: 87, name: 'Жандаулет Гусман' },
        assignee_type: 'User',
        team: { id: 9, name: 'Support' },
      });

      mutations[types.UPDATE_CONVERSATION](state, {
        id: 7,
        communication_thread_id: 7,
        is_communication_thread: true,
        updated_at: 3,
        source_event: 'conversation.assignee_changed',
        meta: {
          assignee: null,
          assignee_type: null,
          channel: 'CommunicationThread',
          team: null,
        },
        channels: [{ conversation_id: 11, inbox_id: 101 }],
      });

      expect(state.allConversations[0].meta).toMatchObject({
        assignee: null,
        assignee_type: null,
        team: null,
      });
    });
  });

  describe('#ADD_MESSAGE', () => {
    const confirmedState = () => ({
      selectedChatId: 11,
      selectedChatType: 'conversation',
      allConversations: [
        {
          id: 11,
          timestamp: 1710000010,
          messages: [
            {
              id: 501,
              conversation_id: 11,
              content: 'Provider-confirmed message',
              content_attributes: { provider_message_id: 'external-501' },
              source_id: 'external-501',
              status: 'delivered',
              created_at: 1710000010,
            },
          ],
        },
      ],
    });

    it('does not let a late send response move a provider-confirmed message back to sending', () => {
      const state = confirmedState();

      mutations[types.ADD_MESSAGE](state, {
        id: 501,
        conversation_id: 11,
        content: 'Provider-confirmed message',
        content_attributes: {},
        status: 'sent',
        created_at: 1710000010,
      });

      expect(state.allConversations[0].messages).toHaveLength(1);
      expect(state.allConversations[0].messages[0]).toMatchObject({
        source_id: 'external-501',
        status: 'delivered',
        content_attributes: { provider_message_id: 'external-501' },
      });
    });

    it('still applies a provider failure that arrives after the confirmation', () => {
      const state = confirmedState();

      mutations[types.ADD_MESSAGE](state, {
        id: 501,
        conversation_id: 11,
        content: 'Provider-confirmed message',
        status: 'failed',
        created_at: 1710000010,
      });

      expect(state.allConversations[0].messages[0].status).toBe('failed');
    });

    it('keeps the thread copy confirmed when the realtime creation event is late', () => {
      const state = {
        allConversations: [
          {
            id: 7,
            is_communication_thread: true,
            conversation_ids: [11],
            channels: [{ conversation_id: 11, inbox_id: 3 }],
            messages: [
              {
                id: 601,
                conversation_id: 11,
                source_id: 'wamid.601',
                status: 'read',
                created_at: 1710000020,
              },
            ],
          },
        ],
      };

      mutations[types.ADD_MESSAGE_TO_CHAT](state, {
        chatId: 7,
        message: {
          id: 601,
          conversation_id: 11,
          status: 'sent',
          created_at: 1710000020,
        },
      });

      expect(state.allConversations[0].messages[0]).toMatchObject({
        source_id: 'wamid.601',
        status: 'read',
      });
    });

    it('keeps direct conversation messages ordered and deduplicated for mixed id types', () => {
      const state = {
        selectedChatId: null,
        selectedChatType: null,
        allConversations: [
          {
            id: 11,
            timestamp: 1710000020,
            messages: [{ id: 2, conversation_id: 11, created_at: 1710000020 }],
          },
        ],
      };

      mutations[types.ADD_MESSAGE](state, {
        id: 1,
        conversation_id: 11,
        created_at: 1710000010,
      });
      mutations[types.ADD_MESSAGE](state, {
        id: '1',
        conversation_id: 11,
        created_at: 1710000010,
      });

      expect(
        state.allConversations[0].messages.map(message => message.id)
      ).toEqual(['1', 2]);
      expect(state.allConversations[0].timestamp).toBe(1710000020);
    });

    it('orders ISO and epoch timestamps without poisoning the conversation timestamp', () => {
      const state = {
        selectedChatId: null,
        selectedChatType: null,
        allConversations: [
          {
            id: 11,
            timestamp: '2024-03-09T16:00:20.000Z',
            last_incoming_message_at: '2024-03-09T16:00:20.000Z',
            messages: [
              {
                id: 2,
                conversation_id: 11,
                created_at: '2024-03-09T16:00:20.000Z',
              },
            ],
          },
        ],
      };

      mutations[types.ADD_MESSAGE](state, {
        id: 1,
        conversation_id: 11,
        created_at: 1710000010,
        message_type: 0,
      });

      expect(
        state.allConversations[0].messages.map(message => message.id)
      ).toEqual([1, 2]);
      expect(state.allConversations[0].timestamp).toBe(1710000020);
      expect(state.allConversations[0].last_incoming_message_at).toBe(
        1710000020
      );
      expect(Number.isNaN(state.allConversations[0].timestamp)).toBe(false);
    });
  });

  describe('#ADD_MESSAGE_TO_CHAT', () => {
    it('does not duplicate the same realtime message when native and thread events both arrive', () => {
      const message = {
        id: 99,
        conversation_id: 11,
        communication_thread_id: 7,
        inbox_id: 101,
        message_type: 0,
        created_at: 1710000001,
      };
      const state = {
        selectedChatId: null,
        selectedChatType: null,
        allConversations: [
          {
            id: 7,
            is_communication_thread: true,
            conversation_ids: [11],
            channels: [{ conversation_id: 11, inbox_id: 101 }],
            messages: [],
          },
        ],
        attachments: {},
      };

      mutations[types.ADD_MESSAGE_TO_CHAT](state, { chatId: 7, message });
      mutations[types.ADD_MESSAGE_TO_CHAT](state, { chatId: 7, message });

      expect(state.allConversations[0].messages).toHaveLength(1);
      expect(state.allConversations[0].messages[0]).toEqual(message);
    });

    it('normalizes ISO channel activity when adding a thread message', () => {
      const message = {
        id: 100,
        conversation_id: 11,
        communication_thread_id: 7,
        inbox_id: 101,
        message_type: 0,
        created_at: 1710000030,
      };
      const state = {
        selectedChatId: null,
        selectedChatType: null,
        allConversations: [
          {
            id: 7,
            timestamp: '2024-03-09T16:00:20.000Z',
            is_communication_thread: true,
            conversation_ids: [11],
            channels: [
              {
                conversation_id: 11,
                inbox_id: 101,
                last_activity_at: '2024-03-09T16:00:20.000Z',
              },
            ],
            messages: [],
          },
        ],
        attachments: {},
      };

      mutations[types.ADD_MESSAGE_TO_CHAT](state, { chatId: 7, message });

      expect(state.allConversations[0].timestamp).toBe(1710000030);
      expect(state.allConversations[0].channels[0].last_activity_at).toBe(
        1710000030
      );
    });
  });

  describe('#DELETE_COMMUNICATION_THREAD_CONVERSATIONS', () => {
    it('removes only the selected child channels from a communication thread', () => {
      const state = {
        allConversations: [
          {
            id: 7,
            is_communication_thread: true,
            conversation_ids: [11, 12],
            channels: [
              { conversation_id: 11, inbox_id: 101, primary: true },
              { conversation_id: 12, inbox_id: 102 },
            ],
          },
        ],
      };

      mutations[types.DELETE_COMMUNICATION_THREAD_CONVERSATIONS](state, {
        threadId: 7,
        conversationIds: [12],
      });

      expect(state.allConversations).toHaveLength(1);
      expect(state.allConversations[0].conversation_ids).toEqual([11]);
      expect(state.allConversations[0].channels).toEqual([
        { conversation_id: 11, inbox_id: 101, primary: true },
      ]);
    });

    it('removes the aggregate thread when its last selected channel is removed', () => {
      const state = {
        allConversations: [
          {
            id: 7,
            is_communication_thread: true,
            conversation_ids: [11],
            channels: [{ conversation_id: 11, inbox_id: 101 }],
          },
          { id: 7, is_communication_thread: false },
        ],
      };

      mutations[types.DELETE_COMMUNICATION_THREAD_CONVERSATIONS](state, {
        threadId: 7,
        conversationIds: [11],
      });

      expect(state.allConversations).toEqual([
        { id: 7, is_communication_thread: false },
      ]);
    });

    it('clears the selected chat when the selected aggregate thread loses its last channel', () => {
      const state = {
        selectedChatId: 7,
        selectedChatType: 'communication_thread',
        allConversations: [
          {
            id: 7,
            is_communication_thread: true,
            conversation_ids: [11],
            channels: [{ conversation_id: 11, inbox_id: 101 }],
          },
        ],
      };

      mutations[types.DELETE_COMMUNICATION_THREAD_CONVERSATIONS](state, {
        threadId: 7,
        conversationIds: [11],
      });

      expect(state.allConversations).toEqual([]);
      expect(state.selectedChatId).toBeNull();
      expect(state.selectedChatType).toBeNull();
    });
  });

  describe('#CHANGE_CONVERSATION_STATUS', () => {
    it('updates the source conversation and every linked communication-thread channel', () => {
      const nativeConversation = {
        id: 11,
        status: 'open',
        is_communication_thread: false,
      };
      const thread = {
        id: 7,
        status: 'open',
        is_communication_thread: true,
        channels: [
          { conversation_id: 11, status: 'open' },
          { conversation_id: 22, status: 'pending' },
        ],
      };
      const state = { allConversations: [nativeConversation, thread] };

      mutations[types.CHANGE_CONVERSATION_STATUS](state, {
        conversationId: 11,
        conversationType: 'conversation',
        status: 'pending',
        snoozedUntil: null,
      });

      expect(nativeConversation.status).toBe('pending');
      expect(thread.status).toBe('open');
      expect(thread.channels).toEqual([
        { conversation_id: 11, status: 'pending' },
        { conversation_id: 22, status: 'pending' },
      ]);
    });

    it('does not rewrite child channel statuses when the aggregate thread changes', () => {
      const thread = {
        id: 7,
        status: 'open',
        is_communication_thread: true,
        channels: [{ conversation_id: 11, status: 'open' }],
      };
      const state = { allConversations: [thread] };

      mutations[types.CHANGE_CONVERSATION_STATUS](state, {
        conversationId: 7,
        conversationType: 'communication_thread',
        status: 'pending',
        snoozedUntil: null,
      });

      expect(thread.status).toBe('pending');
      expect(thread.channels[0].status).toBe('open');
    });
  });

  describe('#UPDATE_CONVERSATION_CALL_STATUS', () => {
    it('does nothing if conversation is not found', () => {
      const state = { allConversations: [] };
      mutations[types.UPDATE_CONVERSATION_CALL_STATUS](state, {
        conversationId: 1,
        callStatus: 'ringing',
      });
      expect(state.allConversations).toEqual([]);
    });

    it('updates call_status preserving existing additional_attributes', () => {
      const state = {
        allConversations: [
          { id: 1, additional_attributes: { other_attr: 'value' } },
        ],
      };
      mutations[types.UPDATE_CONVERSATION_CALL_STATUS](state, {
        conversationId: 1,
        callStatus: 'in-progress',
      });
      expect(state.allConversations[0].additional_attributes).toEqual({
        other_attr: 'value',
        call_status: 'in-progress',
      });
    });

    it('creates additional_attributes if it does not exist', () => {
      const state = { allConversations: [{ id: 1 }] };
      mutations[types.UPDATE_CONVERSATION_CALL_STATUS](state, {
        conversationId: 1,
        callStatus: 'completed',
      });
      expect(state.allConversations[0].additional_attributes).toEqual({
        call_status: 'completed',
      });
    });

    it('does not update current telephony call_status from an older call ref', () => {
      const state = {
        allConversations: [
          {
            id: 1,
            additional_attributes: {
              telephony_call_ref: 'current-call',
              call_status: 'ringing',
            },
          },
        ],
      };
      mutations[types.UPDATE_CONVERSATION_CALL_STATUS](state, {
        conversationId: 1,
        callSid: 'old-call',
        callStatus: 'completed',
      });
      expect(state.allConversations[0].additional_attributes).toEqual({
        telephony_call_ref: 'current-call',
        call_status: 'ringing',
      });
    });
  });

  describe('#UPDATE_MESSAGE_CALL_STATUS', () => {
    it('does nothing if conversation is not found', () => {
      const state = { allConversations: [] };
      mutations[types.UPDATE_MESSAGE_CALL_STATUS](state, {
        conversationId: 1,
        callStatus: 'ringing',
      });
      expect(state.allConversations).toEqual([]);
    });

    it('does nothing if no voice call message exists', () => {
      const state = {
        allConversations: [
          { id: 1, messages: [{ id: 1, content_type: 'text' }] },
        ],
      };
      mutations[types.UPDATE_MESSAGE_CALL_STATUS](state, {
        conversationId: 1,
        callStatus: 'ringing',
      });
      expect(state.allConversations[0].messages[0]).toEqual({
        id: 1,
        content_type: 'text',
      });
    });

    it('updates the last voice call message status', () => {
      const state = {
        allConversations: [
          {
            id: 1,
            messages: [
              {
                id: 1,
                content_type: 'voice_call',
                content_attributes: { data: { status: 'ringing' } },
              },
              {
                id: 2,
                content_type: 'voice_call',
                content_attributes: { data: { status: 'ringing' } },
              },
            ],
          },
        ],
      };
      mutations[types.UPDATE_MESSAGE_CALL_STATUS](state, {
        conversationId: 1,
        callStatus: 'in-progress',
      });
      expect(
        state.allConversations[0].messages[0].content_attributes.data.status
      ).toBe('ringing');
      expect(
        state.allConversations[0].messages[1].content_attributes.data.status
      ).toBe('in-progress');
    });

    it('updates only the voice call message matching callSid', () => {
      const state = {
        allConversations: [
          {
            id: 1,
            messages: [
              {
                id: 1,
                source_id: 'voice_call:old-call',
                content_type: 'voice_call',
                content_attributes: {
                  data: { call_sid: 'old-call', status: 'ringing' },
                },
              },
              {
                id: 2,
                source_id: 'voice_call:current-call',
                content_type: 'voice_call',
                content_attributes: {
                  data: { call_sid: 'current-call', status: 'ringing' },
                },
              },
            ],
          },
        ],
      };
      mutations[types.UPDATE_MESSAGE_CALL_STATUS](state, {
        conversationId: 1,
        callSid: 'old-call',
        callStatus: 'no_answer',
      });
      expect(
        state.allConversations[0].messages[0].content_attributes.data.status
      ).toBe('no_answer');
      expect(
        state.allConversations[0].messages[1].content_attributes.data.status
      ).toBe('ringing');
    });

    it('does not update another voice call message when callSid is unknown', () => {
      const state = {
        allConversations: [
          {
            id: 1,
            messages: [
              {
                id: 1,
                content_type: 'voice_call',
                content_attributes: {
                  data: { call_sid: 'current-call', status: 'ringing' },
                },
              },
            ],
          },
        ],
      };
      mutations[types.UPDATE_MESSAGE_CALL_STATUS](state, {
        conversationId: 1,
        callSid: 'old-call',
        callStatus: 'completed',
      });
      expect(
        state.allConversations[0].messages[0].content_attributes.data.status
      ).toBe('ringing');
    });

    it('creates content_attributes.data if it does not exist', () => {
      const state = {
        allConversations: [
          {
            id: 1,
            messages: [{ id: 1, content_type: 'voice_call' }],
          },
        ],
      };
      mutations[types.UPDATE_MESSAGE_CALL_STATUS](state, {
        conversationId: 1,
        callStatus: 'completed',
      });
      expect(
        state.allConversations[0].messages[0].content_attributes.data.status
      ).toBe('completed');
    });

    it('preserves existing data in content_attributes.data', () => {
      const state = {
        allConversations: [
          {
            id: 1,
            messages: [
              {
                id: 1,
                content_type: 'voice_call',
                content_attributes: {
                  data: { call_sid: 'CA123', status: 'ringing' },
                },
              },
            ],
          },
        ],
      };
      mutations[types.UPDATE_MESSAGE_CALL_STATUS](state, {
        conversationId: 1,
        callStatus: 'in-progress',
      });
      expect(
        state.allConversations[0].messages[0].content_attributes.data
      ).toEqual({
        call_sid: 'CA123',
        status: 'in-progress',
      });
    });

    it('merges terminal voice call data so recordings appear without a reload', () => {
      const state = {
        allConversations: [
          {
            id: 1,
            messages: [
              {
                id: 1,
                source_id: 'voice_call:sipuni:call-1',
                content_type: 'voice_call',
                content_attributes: {
                  data: {
                    call_sid: 'sipuni:call-1',
                    status: 'ringing',
                    provider: 'sipuni',
                  },
                },
              },
            ],
          },
        ],
      };

      mutations[types.UPDATE_MESSAGE_CALL_STATUS](state, {
        conversationId: 1,
        callSid: 'sipuni:call-1',
        callStatus: 'completed',
        callData: {
          status: 'completed',
          duration: 6,
          recording_url:
            '/api/v1/accounts/530/telephony/calls/sipuni%3Acall-1/recording?recording_token=token',
          recording: {
            content_type: 'audio/mpeg',
          },
        },
      });

      expect(
        state.allConversations[0].messages[0].content_attributes.data
      ).toEqual({
        call_sid: 'sipuni:call-1',
        status: 'completed',
        provider: 'sipuni',
        duration: 6,
        recording_url:
          '/api/v1/accounts/530/telephony/calls/sipuni%3Acall-1/recording?recording_token=token',
        recording: {
          content_type: 'audio/mpeg',
        },
      });
    });

    it('handles empty messages array', () => {
      const state = {
        allConversations: [{ id: 1, messages: [] }],
      };
      mutations[types.UPDATE_MESSAGE_CALL_STATUS](state, {
        conversationId: 1,
        callStatus: 'ringing',
      });
      expect(state.allConversations[0].messages).toEqual([]);
    });
  });

  describe('realtime last_non_activity_message synchronization', () => {
    const AT_0956 = 1732179360;
    const AT_1146 = 1732185960;

    it.each([
      ['incoming', 0],
      ['outgoing', 1],
      ['template', 3],
    ])(
      'updates last_non_activity_message, lastNonActivityMessage, and last_activity_at on ADD_MESSAGE for %s (%s)',
      (_label, messageType) => {
        const oldMessage = {
          id: 10,
          conversation_id: 11,
          created_at: AT_0956,
          message_type: 0,
        };
        const state = {
          selectedChatId: null,
          allConversations: [
            {
              id: 11,
              last_activity_at: AT_0956,
              last_non_activity_message: oldMessage,
              lastNonActivityMessage: oldMessage,
              messages: [oldMessage],
            },
          ],
        };
        const freshMessage = {
          id: 25,
          conversation_id: 11,
          created_at: AT_1146,
          message_type: messageType,
          private: false,
          content: 'Realtime update',
        };

        mutations[types.ADD_MESSAGE](state, freshMessage);

        expect(state.allConversations[0].last_non_activity_message).toEqual(
          freshMessage
        );
        expect(state.allConversations[0].lastNonActivityMessage).toEqual(
          freshMessage
        );
        expect(state.allConversations[0].last_activity_at).toBe(AT_1146);
      }
    );

    it('does not overwrite last_non_activity_message on private notes or activity messages in ADD_MESSAGE', () => {
      const publicMessage = {
        id: 10,
        conversation_id: 11,
        created_at: AT_0956,
        message_type: 0,
      };
      const state = {
        selectedChatId: null,
        allConversations: [
          {
            id: 11,
            last_activity_at: AT_0956,
            last_non_activity_message: publicMessage,
            messages: [publicMessage],
          },
        ],
      };

      mutations[types.ADD_MESSAGE](state, {
        id: 26,
        conversation_id: 11,
        created_at: AT_1146,
        message_type: 1,
        private: true,
        content: 'Internal note',
      });
      mutations[types.ADD_MESSAGE](state, {
        id: 27,
        conversation_id: 11,
        created_at: AT_1146 + 10,
        message_type: 2,
        private: false,
        content: 'Conversation assigned',
      });

      expect(state.allConversations[0].last_non_activity_message).toEqual(
        publicMessage
      );
      expect(state.allConversations[0].last_activity_at).toBe(AT_1146 + 10);
    });

    it.each([
      ['incoming', 0],
      ['outgoing', 1],
      ['template', 3],
    ])(
      'updates communication_thread last_non_activity_message on ADD_MESSAGE_TO_CHAT for %s (%s) while ignoring private/activity',
      (_label, messageType) => {
        const oldMessage = {
          id: 10,
          conversation_id: 11,
          communication_thread_id: 7,
          inbox_id: 101,
          created_at: AT_0956,
          message_type: 0,
        };
        const state = {
          selectedChatId: null,
          selectedChatType: null,
          attachments: {},
          allConversations: [
            {
              id: 7,
              is_communication_thread: true,
              conversation_ids: [11],
              channels: [{ conversation_id: 11, inbox_id: 101 }],
              last_activity_at: AT_0956,
              last_non_activity_message: oldMessage,
              messages: [oldMessage],
            },
          ],
        };
        const freshMessage = {
          id: 30,
          conversation_id: 11,
          communication_thread_id: 7,
          inbox_id: 101,
          created_at: AT_1146,
          message_type: messageType,
          private: false,
          content: 'Thread message',
        };

        mutations[types.ADD_MESSAGE_TO_CHAT](state, {
          chatId: 7,
          message: freshMessage,
        });
        mutations[types.ADD_MESSAGE_TO_CHAT](state, {
          chatId: 7,
          message: {
            id: 31,
            conversation_id: 11,
            communication_thread_id: 7,
            inbox_id: 101,
            created_at: AT_1146 + 20,
            message_type: 1,
            private: true,
          },
        });
        mutations[types.ADD_MESSAGE_TO_CHAT](state, {
          chatId: 7,
          message: {
            id: 32,
            conversation_id: 11,
            communication_thread_id: 7,
            inbox_id: 101,
            created_at: AT_1146 + 30,
            message_type: 2,
          },
        });

        expect(state.allConversations[0].last_non_activity_message).toEqual(
          freshMessage
        );
        expect(state.allConversations[0].last_activity_at).toBe(AT_1146 + 30);
      }
    );

    it('keeps a newer in-store last_non_activity_message when UPDATE_CONVERSATION carries a stale one', () => {
      const freshMessage = {
        id: 55,
        conversation_id: 11,
        created_at: AT_1146,
        message_type: 0,
      };
      const staleMessage = {
        id: 10,
        conversation_id: 11,
        created_at: AT_0956,
        message_type: 0,
      };
      const state = {
        allConversations: [
          {
            id: 7,
            is_communication_thread: true,
            updated_at: 100,
            conversation_ids: [11],
            channels: [{ conversation_id: 11, inbox_id: 101 }],
            last_non_activity_message: freshMessage,
            messages: [freshMessage],
          },
        ],
      };

      mutations[types.UPDATE_CONVERSATION](state, {
        id: 7,
        is_communication_thread: true,
        updated_at: 105,
        last_non_activity_message: staleMessage,
        channels: [{ conversation_id: 11, inbox_id: 101 }],
      });

      expect(state.allConversations[0].last_non_activity_message).toEqual(
        freshMessage
      );
    });

    it('updates last_non_activity_message, lastNonActivityMessage, and messages on soft-delete or content edit with the same id in UPDATE_CONVERSATION', () => {
      const originalMessage = {
        id: 100,
        conversation_id: 11,
        created_at: AT_1146,
        message_type: 1,
        content: 'Original message',
        content_attributes: {},
      };
      const softDeletedMessage = {
        ...originalMessage,
        content: 'This message was deleted',
        content_attributes: { deleted: true },
      };
      const state = {
        allConversations: [
          {
            id: 7,
            is_communication_thread: true,
            updated_at: 100,
            conversation_ids: [11],
            channels: [{ conversation_id: 11, inbox_id: 101 }],
            last_non_activity_message: originalMessage,
            lastNonActivityMessage: originalMessage,
            messages: [originalMessage],
          },
        ],
      };

      mutations[types.UPDATE_CONVERSATION](state, {
        id: 7,
        is_communication_thread: true,
        updated_at: 105,
        last_non_activity_message: softDeletedMessage,
        channels: [{ conversation_id: 11, inbox_id: 101 }],
      });

      expect(state.allConversations[0].last_non_activity_message).toEqual(
        softDeletedMessage
      );
      expect(state.allConversations[0].lastNonActivityMessage).toEqual(
        softDeletedMessage
      );
      expect(state.allConversations[0].messages).toEqual([softDeletedMessage]);
    });

    it('clears last_non_activity_message and stale persisted public messages when deleting the sole public message, while preserving optimistic progress messages', () => {
      const soleMessage = {
        id: 100,
        conversation_id: 11,
        created_at: AT_1146,
        message_type: 0,
        status: 'sent',
        content: 'Sole public message',
      };
      const activityMessage = {
        id: 101,
        conversation_id: 11,
        created_at: AT_1146 + 5,
        message_type: 2,
        content: 'Conversation reopened',
      };
      const state = {
        allConversations: [
          {
            id: 7,
            is_communication_thread: true,
            updated_at: 100,
            last_activity_at: AT_1146,
            conversation_ids: [11],
            channels: [{ conversation_id: 11, inbox_id: 101 }],
            last_non_activity_message: soleMessage,
            lastNonActivityMessage: soleMessage,
            messages: [soleMessage, activityMessage],
          },
        ],
      };

      mutations[types.UPDATE_CONVERSATION](state, {
        id: 7,
        is_communication_thread: true,
        updated_at: 105,
        last_activity_at: AT_1146 + 5,
        timestamp: AT_1146 + 5,
        last_non_activity_message: null,
        channels: [{ conversation_id: 11, inbox_id: 101 }],
      });

      expect(state.allConversations[0].last_non_activity_message).toBeNull();
      expect(state.allConversations[0].lastNonActivityMessage).toBeNull();
      expect(state.allConversations[0].messages).toEqual([activityMessage]);

      const optimisticMessage = {
        id: 'temp-1',
        echo_id: 'temp-1',
        conversation_id: 11,
        created_at: AT_1146 + 10,
        message_type: 1,
        status: 'progress',
        content: 'Sending...',
      };
      state.allConversations[0].last_non_activity_message = optimisticMessage;
      state.allConversations[0].messages = [optimisticMessage];

      mutations[types.UPDATE_CONVERSATION](state, {
        id: 7,
        is_communication_thread: true,
        updated_at: 110,
        last_activity_at: AT_1146 + 5,
        last_non_activity_message: null,
        channels: [{ conversation_id: 11, inbox_id: 101 }],
      });

      expect(state.allConversations[0].last_non_activity_message).toEqual(
        optimisticMessage
      );
    });

    it('deletes/moves the sole public message (created_at = AT_1146) when UPDATE_CONVERSATION arrives with last_non_activity_message: null and last_activity_at / timestamp = AT_0956 (< AT_1146)', () => {
      const soleMessage = {
        id: 100,
        conversation_id: 11,
        created_at: AT_1146,
        message_type: 0,
        content: 'Sole public message',
      };
      const activityMessage = {
        id: 101,
        conversation_id: 11,
        created_at: AT_0956,
        message_type: 2,
        content: 'Conversation created',
      };
      const state = {
        allConversations: [
          {
            id: 7,
            is_communication_thread: true,
            updated_at: 100,
            last_activity_at: AT_1146,
            conversation_ids: [11],
            channels: [{ conversation_id: 11, inbox_id: 101 }],
            last_non_activity_message: soleMessage,
            lastNonActivityMessage: soleMessage,
            messages: [activityMessage, soleMessage],
          },
        ],
      };

      mutations[types.UPDATE_CONVERSATION](state, {
        id: 7,
        is_communication_thread: true,
        updated_at: 105,
        last_activity_at: AT_0956,
        timestamp: AT_0956,
        last_non_activity_message: null,
        channels: [{ conversation_id: 11, inbox_id: 101 }],
      });

      const updatedChat = state.allConversations[0];
      expect(updatedChat.last_non_activity_message).toBeNull();
      expect(updatedChat.lastNonActivityMessage).toBeNull();
      expect(updatedChat.messages).toEqual([activityMessage]);
      expect(getLastNonActivityMessage(updatedChat)).toBeUndefined();
      expect(getLastMessage(updatedChat)).toBeNull();

      // When a private note also exists, deleted public message is pruned while private note is retained as non-deleted
      const privateNote = {
        id: 102,
        conversation_id: 11,
        created_at: AT_1146,
        message_type: 0,
        private: true,
        content: 'Private note',
      };
      updatedChat.last_non_activity_message = soleMessage;
      updatedChat.lastNonActivityMessage = soleMessage;
      updatedChat.messages = [activityMessage, soleMessage, privateNote];

      mutations[types.UPDATE_CONVERSATION](state, {
        id: 7,
        is_communication_thread: true,
        updated_at: 110,
        last_activity_at: AT_0956,
        timestamp: AT_0956,
        last_non_activity_message: null,
        channels: [{ conversation_id: 11, inbox_id: 101 }],
      });

      const secondUpdatedChat = state.allConversations[0];
      expect(secondUpdatedChat.last_non_activity_message).toBeNull();
      expect(secondUpdatedChat.lastNonActivityMessage).toBeNull();
      expect(secondUpdatedChat.messages).toEqual([
        activityMessage,
        privateNote,
      ]);
      expect(getLastNonActivityMessage(secondUpdatedChat)).toBeUndefined();
      expect(getLastMessage(secondUpdatedChat)).toEqual(privateNote);
    });

    it('accepts a same-second newer message id (501 over 500) and never reverts 501 back to 500 on UPDATE_CONVERSATION', () => {
      const msg500 = {
        id: 500,
        conversation_id: 11,
        created_at: AT_1146,
        message_type: 0,
        content: 'First in second',
      };
      const msg501 = {
        id: 501,
        conversation_id: 11,
        created_at: AT_1146,
        message_type: 0,
        content: 'Second in second',
      };
      const state = {
        allConversations: [
          {
            id: 7,
            is_communication_thread: true,
            updated_at: 100,
            conversation_ids: [11],
            channels: [{ conversation_id: 11, inbox_id: 101 }],
            last_non_activity_message: msg500,
            messages: [msg500],
          },
        ],
      };

      mutations[types.UPDATE_CONVERSATION](state, {
        id: 7,
        is_communication_thread: true,
        updated_at: 105,
        last_non_activity_message: msg501,
        channels: [{ conversation_id: 11, inbox_id: 101 }],
      });
      expect(state.allConversations[0].last_non_activity_message).toEqual(
        msg501
      );

      mutations[types.UPDATE_CONVERSATION](state, {
        id: 7,
        is_communication_thread: true,
        updated_at: 110,
        last_non_activity_message: msg500,
        channels: [{ conversation_id: 11, inbox_id: 101 }],
      });
      expect(state.allConversations[0].last_non_activity_message).toEqual(
        msg501
      );
    });

    it('does not resurrect a revoked channel message in UPDATE_CONVERSATION and clears camelCase lastNonActivityMessage on channel deletion', () => {
      const visibleMsg = {
        id: 10,
        conversation_id: 11,
        created_at: AT_0956,
        message_type: 0,
        content: 'Visible channel',
      };
      const revokedMsg = {
        id: 20,
        conversation_id: 12,
        created_at: AT_1146,
        message_type: 0,
        content: 'Revoked channel',
      };
      const state = {
        allConversations: [
          {
            id: 7,
            is_communication_thread: true,
            updated_at: 100,
            conversation_ids: [11, 12],
            channels: [
              { conversation_id: 11, inbox_id: 101 },
              { conversation_id: 12, inbox_id: 102 },
            ],
            last_non_activity_message: revokedMsg,
            lastNonActivityMessage: revokedMsg,
            messages: [visibleMsg, revokedMsg],
          },
        ],
      };

      mutations[types.UPDATE_CONVERSATION](state, {
        id: 7,
        is_communication_thread: true,
        updated_at: 105,
        conversation_ids: [11],
        channels: [{ conversation_id: 11, inbox_id: 101 }],
        last_non_activity_message: visibleMsg,
      });

      expect(state.allConversations[0].last_non_activity_message).toEqual(
        visibleMsg
      );
      expect(state.allConversations[0].lastNonActivityMessage).toEqual(
        visibleMsg
      );
      expect(state.allConversations[0].messages).toEqual([visibleMsg]);

      state.allConversations[0].channels.push({
        conversation_id: 13,
        inbox_id: 103,
      });
      state.allConversations[0].conversation_ids = [11, 13];
      mutations[types.DELETE_COMMUNICATION_THREAD_CONVERSATIONS](state, {
        threadId: 7,
        conversationIds: [11],
      });

      expect(state.allConversations[0].last_non_activity_message).toBeNull();
      expect(state.allConversations[0].lastNonActivityMessage).toBeNull();
    });

    it('preserves historical timeline messages while clearing pre-reset last_non_activity_message when session_started_at advances', () => {
      const preResetMessage = {
        id: 40,
        conversation_id: 11,
        created_at: AT_0956,
        message_type: 0,
        content: 'Previous session message',
      };
      const state = {
        allConversations: [
          {
            id: 7,
            is_communication_thread: true,
            updated_at: 100,
            session_started_at: null,
            conversation_ids: [11],
            channels: [{ conversation_id: 11, inbox_id: 101 }],
            last_non_activity_message: preResetMessage,
            lastNonActivityMessage: preResetMessage,
            messages: [preResetMessage],
          },
        ],
      };

      mutations[types.UPDATE_CONVERSATION](state, {
        id: 7,
        is_communication_thread: true,
        updated_at: 105,
        session_started_at: AT_1146,
        last_non_activity_message: null,
        channels: [{ conversation_id: 11, inbox_id: 101 }],
      });

      expect(state.allConversations[0].session_started_at).toBe(AT_1146);
      expect(state.allConversations[0].last_non_activity_message).toBeNull();
      expect(state.allConversations[0].lastNonActivityMessage).toBeNull();
      expect(state.allConversations[0].messages).toEqual([preResetMessage]);
    });

    it('replaces a heuristic-matched pending message in last_non_activity_message even when client clock is ahead of server', () => {
      const pendingMsg = {
        id: 'local-pending-1',
        conversation_id: 11,
        communication_thread_id: 7,
        inbox_id: 101,
        created_at: AT_1146 + 5,
        message_type: 1,
        status: 'progress',
        content: 'Clock skewed outgoing text',
      };
      const serverMsg = {
        id: 700,
        conversation_id: 11,
        communication_thread_id: 7,
        inbox_id: 101,
        created_at: AT_1146,
        message_type: 1,
        status: 'sent',
        content: 'Clock skewed outgoing text',
      };
      const state = {
        selectedChatId: null,
        selectedChatType: null,
        attachments: {},
        allConversations: [
          {
            id: 11,
            last_non_activity_message: pendingMsg,
            lastNonActivityMessage: pendingMsg,
            messages: [pendingMsg],
          },
          {
            id: 7,
            is_communication_thread: true,
            conversation_ids: [11],
            channels: [{ conversation_id: 11, inbox_id: 101 }],
            last_non_activity_message: pendingMsg,
            lastNonActivityMessage: pendingMsg,
            messages: [{ ...pendingMsg }],
          },
        ],
      };

      mutations[types.ADD_MESSAGE](state, serverMsg);
      mutations[types.ADD_MESSAGE_TO_CHAT](state, {
        chatId: 7,
        message: serverMsg,
      });

      expect(state.allConversations[0].last_non_activity_message).toEqual(
        serverMsg
      );
      expect(state.allConversations[0].lastNonActivityMessage).toEqual(
        serverMsg
      );
      expect(state.allConversations[1].last_non_activity_message).toEqual(
        serverMsg
      );
      expect(state.allConversations[1].lastNonActivityMessage).toEqual(
        serverMsg
      );
    });
  });

  describe('#SET_ALL_CONVERSATION selected chat pruning', () => {
    it('prunes stale public messages when refreshing a selected conversation with last_non_activity_message: null', () => {
      const AT_1146 = 1732185960;
      const AT_0956 = 1732179360;
      const soleMessage = {
        id: 100,
        conversation_id: 11,
        created_at: AT_1146,
        message_type: 0,
        content: 'Public message',
      };
      const activityMessage = {
        id: 102,
        conversation_id: 11,
        created_at: AT_0956,
        message_type: 2,
        content: 'Created',
      };
      const state = {
        selectedChatId: 7,
        selectedChatType: 'communication_thread',
        allConversations: [
          {
            id: 7,
            is_communication_thread: true,
            allMessagesLoaded: true,
            dataFetched: true,
            last_non_activity_message: soleMessage,
            messages: [activityMessage, soleMessage],
          },
        ],
      };

      mutations[types.SET_ALL_CONVERSATION](state, [
        {
          id: 7,
          is_communication_thread: true,
          last_non_activity_message: null,
        },
      ]);

      const updated = state.allConversations[0];
      expect(updated.last_non_activity_message).toBeNull();
      expect(updated.messages).toEqual([activityMessage]);
      expect(getLastNonActivityMessage(updated)).toBeUndefined();
      expect(getLastMessage(updated)).toBeNull();

      // When private note exists, public is pruned while private note is returned by getLastMessage
      const privateNote = {
        id: 101,
        conversation_id: 11,
        created_at: AT_1146,
        message_type: 0,
        private: true,
        content: 'Private note',
      };
      state.allConversations[0].messages = [
        activityMessage,
        soleMessage,
        privateNote,
      ];
      state.allConversations[0].last_non_activity_message = soleMessage;

      mutations[types.SET_ALL_CONVERSATION](state, [
        {
          id: 7,
          is_communication_thread: true,
          last_non_activity_message: null,
        },
      ]);

      expect(state.allConversations[0].messages).toEqual([
        activityMessage,
        privateNote,
      ]);
      expect(getLastMessage(state.allConversations[0])).toEqual(privateNote);
    });

    it('prunes messages from revoked channels while keeping pre-session_started_at history on selected thread', () => {
      const AT_1146 = 1732185960;
      const AT_0956 = 1732179360;
      const oldMsg = {
        id: 99,
        conversation_id: 11,
        created_at: AT_0956,
        message_type: 0,
      };
      const activeMsg = {
        id: 100,
        conversation_id: 11,
        created_at: AT_1146,
        message_type: 0,
      };
      const revokedMsg = {
        id: 101,
        conversation_id: 12,
        created_at: AT_1146 + 10,
        message_type: 0,
      };
      const state = {
        selectedChatId: 7,
        selectedChatType: 'communication_thread',
        allConversations: [
          {
            id: 7,
            is_communication_thread: true,
            conversation_ids: [11, 12],
            channels: [{ conversation_id: 11 }, { conversation_id: 12 }],
            messages: [oldMsg, activeMsg, revokedMsg],
          },
        ],
      };

      mutations[types.SET_ALL_CONVERSATION](state, [
        {
          id: 7,
          is_communication_thread: true,
          conversation_ids: [11],
          channels: [{ conversation_id: 11 }],
          session_started_at: AT_1146,
          last_non_activity_message: activeMsg,
        },
      ]);

      const updated = state.allConversations[0];
      expect(updated.messages).toEqual([oldMsg, activeMsg]);
      expect(getLastNonActivityMessage(updated)).toEqual(activeMsg);
    });
  });

  describe('#REPLACE_ALL_CONVERSATION selected chat pruning', () => {
    it('prunes stale public messages when refreshing selected conversation with last_non_activity_message: null', () => {
      const AT_1146 = 1732185960;
      const soleMessage = {
        id: 100,
        conversation_id: 11,
        created_at: AT_1146,
        message_type: 0,
      };
      const activityMessage = {
        id: 101,
        conversation_id: 11,
        created_at: AT_1146,
        message_type: 2,
      };
      const state = {
        selectedChatId: 7,
        selectedChatType: 'communication_thread',
        allConversations: [
          {
            id: 7,
            is_communication_thread: true,
            allMessagesLoaded: true,
            dataFetched: true,
            last_non_activity_message: soleMessage,
            messages: [activityMessage, soleMessage],
          },
        ],
      };

      mutations[types.REPLACE_ALL_CONVERSATION](state, [
        {
          id: 7,
          is_communication_thread: true,
          last_non_activity_message: null,
        },
      ]);

      const updated = state.allConversations[0];
      expect(updated.last_non_activity_message).toBeNull();
      expect(updated.messages).toEqual([activityMessage]);
    });

    it('prunes messages from revoked channels on selected thread', () => {
      const AT_1146 = 1732185960;
      const activeMsg = {
        id: 100,
        conversation_id: 11,
        created_at: AT_1146,
        message_type: 0,
      };
      const revokedMsg = {
        id: 101,
        conversation_id: 12,
        created_at: AT_1146 + 10,
        message_type: 0,
      };
      const state = {
        selectedChatId: 7,
        selectedChatType: 'communication_thread',
        allConversations: [
          {
            id: 7,
            is_communication_thread: true,
            conversation_ids: [11, 12],
            channels: [{ conversation_id: 11 }, { conversation_id: 12 }],
            messages: [activeMsg, revokedMsg],
          },
        ],
      };

      mutations[types.REPLACE_ALL_CONVERSATION](state, [
        {
          id: 7,
          is_communication_thread: true,
          conversation_ids: [11],
          channels: [{ conversation_id: 11 }],
          last_non_activity_message: activeMsg,
        },
      ]);

      const updated = state.allConversations[0];
      expect(updated.messages).toEqual([activeMsg]);
    });
  });

  describe('#ADD_MESSAGE and #ADD_MESSAGE_TO_CHAT last_reaction sync', () => {
    it('updates and clears chat.last_reaction in real time for conversations and communication threads', () => {
      const msg = {
        id: 500,
        conversation_id: 21,
        created_at: 1700000000,
        message_type: 1,
        content: 'Invoice sent',
      };
      const state = {
        selectedChatId: null,
        selectedChatType: null,
        allConversations: [
          {
            id: 21,
            messages: [msg],
            last_non_activity_message: msg,
            last_reaction: null,
          },
          {
            id: 9,
            is_communication_thread: true,
            conversation_ids: [21],
            channels: [{ conversation_id: 21, inbox_id: 3 }],
            messages: [msg],
            last_non_activity_message: msg,
            last_reaction: null,
          },
        ],
      };

      const reactionPayload = {
        emoji: '❤️',
        is_outgoing: false,
        reacted_at: 1700000040,
        message_id: 500,
        after_message_id: 500,
        conversation_display_id: 21,
        target_preview: 'Invoice sent',
      };

      const reactedMessage = {
        ...msg,
        conversation: { unread_count: 0, last_reaction: reactionPayload },
      };

      mutations[types.ADD_MESSAGE](state, reactedMessage);
      mutations[types.ADD_MESSAGE_TO_CHAT](state, {
        chatId: 9,
        message: reactedMessage,
      });

      expect(state.allConversations[0].last_reaction).toEqual(reactionPayload);
      expect(state.allConversations[1].last_reaction).toEqual(reactionPayload);

      // Unreact -> clears last_reaction immediately without page reload
      const unreactedMessage = {
        ...msg,
        conversation: { unread_count: 0, last_reaction: null },
      };
      mutations[types.ADD_MESSAGE](state, unreactedMessage);
      mutations[types.ADD_MESSAGE_TO_CHAT](state, {
        chatId: 9,
        message: unreactedMessage,
      });

      expect(state.allConversations[0].last_reaction).toBeNull();
      expect(state.allConversations[1].last_reaction).toBeNull();
    });
  });

  describe('delivery and read status reconciliation & non-regression', () => {
    it('advances existing message and last_non_activity_message to read in SET_PREVIOUS_CONVERSATIONS and prevents regression', () => {
      const sentMsg = {
        id: 777,
        conversation_id: 21,
        content: 'Outbound check',
        message_type: 1,
        status: 'sent',
        source_id: 'wamid.777',
        created_at: 1710000100,
      };
      const state = {
        selectedChatId: 344,
        selectedChatType: 'communication_thread',
        allConversations: [
          {
            id: 344,
            is_communication_thread: true,
            conversation_ids: [21],
            channels: [{ conversation_id: 21, inbox_id: 5 }],
            messages: [sentMsg],
            last_non_activity_message: sentMsg,
            lastNonActivityMessage: sentMsg,
          },
        ],
      };

      const readMsg = {
        ...sentMsg,
        status: 'read',
        updated_at: 1710000250,
      };
      mutations[types.SET_PREVIOUS_CONVERSATIONS](state, {
        id: 344,
        conversationType: 'communication_thread',
        data: [readMsg],
      });

      const thread = state.allConversations[0];
      expect(thread.messages[0]).toMatchObject({
        id: 777,
        status: 'read',
        source_id: 'wamid.777',
      });
      expect(thread.last_non_activity_message).toMatchObject({
        id: 777,
        status: 'read',
      });
      expect(thread.lastNonActivityMessage).toMatchObject({
        id: 777,
        status: 'read',
      });

      // Stale page carrying status: 'sent' or 'delivered' must never regress 'read'
      mutations[types.SET_PREVIOUS_CONVERSATIONS](state, {
        id: 344,
        conversationType: 'communication_thread',
        data: [{ ...sentMsg, status: 'sent', source_id: null }],
      });

      expect(thread.messages[0]).toMatchObject({
        id: 777,
        status: 'read',
        source_id: 'wamid.777',
      });
      expect(thread.last_non_activity_message).toMatchObject({
        id: 777,
        status: 'read',
        source_id: 'wamid.777',
      });
    });

    it('advances same-id last_non_activity_message to read in UPDATE_CONVERSATION and never regresses read -> sent/delivered', () => {
      const sentMsg = {
        id: 888,
        conversation_id: 21,
        content: 'Status check',
        message_type: 1,
        status: 'sent',
        source_id: 'wamid.888',
        created_at: 1710000100,
      };
      const state = {
        selectedChatId: null,
        selectedChatType: null,
        allConversations: [
          {
            id: 344,
            is_communication_thread: true,
            conversation_ids: [21],
            channels: [{ conversation_id: 21, inbox_id: 5 }],
            updated_at: 1710000100,
            messages: [sentMsg],
            last_non_activity_message: sentMsg,
          },
        ],
      };

      mutations[types.UPDATE_CONVERSATION](state, {
        id: 344,
        is_communication_thread: true,
        updated_at: 1710000500,
        last_non_activity_message: { ...sentMsg, status: 'read' },
      });

      expect(state.allConversations[0].last_non_activity_message).toMatchObject(
        {
          id: 888,
          status: 'read',
        }
      );
      expect(state.allConversations[0].messages[0]).toMatchObject({
        id: 888,
        status: 'read',
      });

      // Out-of-order status payload with newer thread updated_at must still not regress message status
      mutations[types.UPDATE_CONVERSATION](state, {
        id: 344,
        is_communication_thread: true,
        updated_at: 1710000600,
        last_non_activity_message: { ...sentMsg, status: 'delivered' },
      });

      expect(state.allConversations[0].last_non_activity_message).toMatchObject(
        {
          id: 888,
          status: 'read',
        }
      );
      expect(state.allConversations[0].messages[0]).toMatchObject({
        id: 888,
        status: 'read',
      });
    });
  });
});

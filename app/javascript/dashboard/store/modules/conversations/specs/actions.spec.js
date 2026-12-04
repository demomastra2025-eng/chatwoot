import { afterEach, describe, expect, it, vi } from 'vitest';

import CommunicationThreadApi from '../../../../api/inbox/communicationThread';
import ConversationApi from '../../../../api/inbox/conversation';
import types from '../../../mutation-types';
import actions from '../actions';
import { mutations } from '../index';

describe('conversation actions', () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  describe('#updateCommunicationThreadRealtime', () => {
    it('commits realtime thread events as partial patches so assignee tab membership is preserved', () => {
      const commit = vi.fn();
      const dispatch = vi.fn();
      const payload = {
        id: 7,
        communication_thread_id: 7,
        is_communication_thread: true,
        source_event: 'message.created',
        meta: {
          sender: { id: 42, name: 'Customer' },
          channel: 'CommunicationThread',
        },
        channels: [{ conversation_id: 11, inbox_id: 101 }],
        messages: [{ id: 99, conversation_id: 11, content: 'new' }],
        updated_at: 1710000000.25,
      };

      actions.updateCommunicationThreadRealtime({ commit, dispatch }, payload);

      expect(commit).toHaveBeenCalledWith(
        types.UPDATE_CONVERSATION,
        expect.objectContaining({
          id: 7,
          communication_thread_id: 7,
          is_communication_thread: true,
          meta: {
            sender: { id: 42, name: 'Customer' },
            channel: 'CommunicationThread',
          },
        })
      );
      expect(commit.mock.calls[0][1].meta).not.toHaveProperty('assignee');
      expect(dispatch).toHaveBeenCalledWith('contacts/setContact', {
        id: 42,
        name: 'Customer',
      });
    });
    it('commits realtime thread messages so aggregate windows do not depend only on child-channel message.created', () => {
      const commit = vi.fn();
      const dispatch = vi.fn();
      const message = {
        id: 99,
        conversation_id: 11,
        communication_thread_id: 7,
        inbox_id: 101,
        inbox_name: 'WhatsApp',
        channel: 'Channel::Whatsapp',
        message_type: 0,
        created_at: 1710000001,
      };
      const payload = {
        id: 7,
        communication_thread_id: 7,
        is_communication_thread: true,
        source_event: 'message.created',
        meta: { sender: { id: 42, name: 'Customer' } },
        channels: [{ conversation_id: 11, inbox_id: 101 }],
        message,
        updated_at: 1710000001.25,
      };

      actions.updateCommunicationThreadRealtime({ commit, dispatch }, payload);

      expect(commit).toHaveBeenCalledWith(
        types.UPDATE_CONVERSATION,
        expect.objectContaining({ id: 7, is_communication_thread: true })
      );
      const [, threadPatch] = commit.mock.calls.find(
        ([type]) => type === types.UPDATE_CONVERSATION
      );
      expect(threadPatch).not.toHaveProperty('message');
      expect(threadPatch).not.toHaveProperty('messages');
      expect(commit).toHaveBeenCalledWith(types.ADD_MESSAGE_TO_CHAT, {
        chatId: 7,
        message,
      });
    });
  });

  describe('#markCommunicationThreadRead', () => {
    it('marks the thread read and refreshes sidebar counts only through the lightweight thread endpoint', async () => {
      const commit = vi.fn();
      const state = {
        conversationFilters: {
          communicationThreadMode: true,
          status: 'open',
        },
      };
      const dispatch = vi.fn((actionName, payload) =>
        actions[actionName]({ commit, dispatch, state }, payload)
      );
      vi.spyOn(Date, 'now').mockReturnValue(1712345678000);
      vi.spyOn(CommunicationThreadApi, 'markMessageRead').mockResolvedValue({
        data: {
          id: 7,
          unread_count: 0,
          read_state_changed: true,
          sidebar_counts_refresh_required: true,
          messages: [],
          channels: [{ conversation_id: 11, inbox_id: 101 }],
          meta: { sender: { id: 42 } },
        },
      });
      const sidebarUnreadCounts = vi
        .spyOn(CommunicationThreadApi, 'sidebarUnreadCounts')
        .mockResolvedValue({ data: { counts: { all: 0 } } });
      const meta = vi.spyOn(CommunicationThreadApi, 'meta');

      await actions.markCommunicationThreadRead(
        { commit, dispatch, state },
        { id: 7 }
      );

      expect(CommunicationThreadApi.markMessageRead).toHaveBeenCalledWith({
        id: 7,
      });
      expect(commit).toHaveBeenCalledWith(types.UPDATE_MESSAGE_UNREAD_COUNT, {
        id: 7,
        lastSeen: 1712345678,
        unreadCount: 0,
        conversationType: 'communication_thread',
        channels: [{ conversation_id: 11, inbox_id: 101 }],
      });
      expect(commit).not.toHaveBeenCalledWith(
        types.UPDATE_CONVERSATION,
        expect.anything()
      );
      expect(dispatch).toHaveBeenCalledTimes(1);
      expect(dispatch).toHaveBeenCalledWith(
        'fetchRealtimeSidebarUnreadCounts',
        {
          communicationThreadMode: true,
          status: 'open',
        }
      );
      expect(sidebarUnreadCounts).toHaveBeenCalledOnce();
      expect(meta).not.toHaveBeenCalled();
    });

    it('commits repeated no-op responses without refreshing sidebar metadata', async () => {
      const commit = vi.fn();
      const dispatch = vi.fn();
      vi.spyOn(CommunicationThreadApi, 'markMessageRead').mockResolvedValue({
        data: {
          id: 7,
          agent_last_seen_at: 1712345678,
          unread_count: 0,
          read_state_changed: false,
          sidebar_counts_refresh_required: false,
          channels: [{ conversation_id: 11, inbox_id: 101 }],
        },
      });
      const meta = vi.spyOn(CommunicationThreadApi, 'meta');

      await actions.markCommunicationThreadRead(
        { commit, dispatch },
        { id: 7 }
      );
      await actions.markCommunicationThreadRead(
        { commit, dispatch },
        { id: 7 }
      );

      expect(commit).toHaveBeenCalledTimes(2);
      expect(dispatch).not.toHaveBeenCalled();
      expect(meta).not.toHaveBeenCalled();
    });

    it('uses the lightweight refresh for an aggregate-only unread repair', async () => {
      const commit = vi.fn();
      const state = { conversationFilters: { status: 'open' } };
      const dispatch = vi.fn((actionName, payload) =>
        actions[actionName]({ commit, dispatch, state }, payload)
      );
      vi.spyOn(CommunicationThreadApi, 'markMessageRead').mockResolvedValue({
        data: {
          id: 7,
          agent_last_seen_at: 1712345678,
          unread_count: 0,
          read_state_changed: false,
          sidebar_counts_refresh_required: true,
        },
      });
      const sidebarUnreadCounts = vi
        .spyOn(CommunicationThreadApi, 'sidebarUnreadCounts')
        .mockResolvedValue({ data: { counts: { all: 0 } } });
      const meta = vi.spyOn(CommunicationThreadApi, 'meta');

      await actions.markCommunicationThreadRead(
        { commit, dispatch, state },
        { id: 7 }
      );

      expect(dispatch).toHaveBeenCalledOnce();
      expect(dispatch).toHaveBeenCalledWith(
        'fetchRealtimeSidebarUnreadCounts',
        { communicationThreadMode: true, status: 'open' }
      );
      expect(sidebarUnreadCounts).toHaveBeenCalledOnce();
      expect(meta).not.toHaveBeenCalled();
    });

    it('falls back to a lightweight refresh when an older response omits the refresh signal', async () => {
      const commit = vi.fn();
      const state = { conversationFilters: { status: 'open' } };
      const dispatch = vi.fn((actionName, payload) =>
        actions[actionName]({ commit, dispatch, state }, payload)
      );
      vi.spyOn(CommunicationThreadApi, 'markMessageRead').mockResolvedValue({
        data: {
          id: 7,
          agent_last_seen_at: 1712345678,
          unread_count: 0,
        },
      });
      const sidebarUnreadCounts = vi
        .spyOn(CommunicationThreadApi, 'sidebarUnreadCounts')
        .mockResolvedValue({ data: { counts: { all: 0 } } });
      const meta = vi.spyOn(CommunicationThreadApi, 'meta');

      await actions.markCommunicationThreadRead(
        { commit, dispatch, state },
        { id: 7 }
      );

      expect(dispatch).toHaveBeenCalledOnce();
      expect(dispatch).toHaveBeenCalledWith(
        'fetchRealtimeSidebarUnreadCounts',
        { communicationThreadMode: true, status: 'open' }
      );
      expect(sidebarUnreadCounts).toHaveBeenCalledOnce();
      expect(meta).not.toHaveBeenCalled();
    });

    it('coalesces concurrent read requests for the same thread', async () => {
      const commit = vi.fn();
      const dispatch = vi.fn();
      let resolveRequest;
      const request = new Promise(resolve => {
        resolveRequest = resolve;
      });
      vi.spyOn(CommunicationThreadApi, 'markMessageRead').mockReturnValue(
        request
      );

      const firstCall = actions.markCommunicationThreadRead(
        { commit, dispatch },
        { id: 7 }
      );
      const secondCall = actions.markCommunicationThreadRead(
        { commit, dispatch },
        { id: 7 }
      );

      expect(CommunicationThreadApi.markMessageRead).toHaveBeenCalledTimes(1);
      resolveRequest({
        data: {
          id: 7,
          agent_last_seen_at: 1712345678,
          unread_count: 0,
          read_state_changed: true,
          sidebar_counts_refresh_required: true,
        },
      });
      await Promise.all([firstCall, secondCall]);

      expect(commit).toHaveBeenCalledTimes(1);
      expect(dispatch).toHaveBeenCalledTimes(1);
      expect(dispatch).toHaveBeenCalledWith(
        'fetchRealtimeSidebarUnreadCounts',
        {
          communicationThreadMode: true,
        }
      );
    });
  });

  describe('#markMessagesUnread', () => {
    it('uses the communication-thread unread endpoint when explicitly targeting a thread', async () => {
      const commit = vi.fn();
      const dispatch = vi.fn();
      vi.spyOn(CommunicationThreadApi, 'markMessagesUnread').mockResolvedValue({
        data: {
          id: 7,
          agent_last_seen_at: 1712345600,
          unread_count: 2,
        },
      });

      await actions.markMessagesUnread(
        { commit, dispatch, state: { allConversations: [] } },
        { id: 7, conversationType: 'communication_thread' }
      );

      expect(CommunicationThreadApi.markMessagesUnread).toHaveBeenCalledWith({
        id: 7,
      });
      expect(commit).toHaveBeenCalledWith(types.UPDATE_MESSAGE_UNREAD_COUNT, {
        id: 7,
        lastSeen: 1712345600,
        unreadCount: 2,
        conversationType: 'communication_thread',
      });
      expect(dispatch).toHaveBeenCalledWith('fetchSidebarUnreadCounts');
    });
  });

  describe('#fetchPreviousMessages', () => {
    it('asks the thread API to include an explicit search target', async () => {
      const commit = vi.fn();
      const state = {
        selectedChatId: 7,
        selectedChatType: 'communication_thread',
        allConversations: [
          {
            id: 7,
            is_communication_thread: true,
            messages: [],
            channels: [],
            meta: {},
          },
        ],
      };
      vi.spyOn(CommunicationThreadApi, 'messages').mockResolvedValue({
        data: { meta: { channels: [] }, payload: [{ id: 91 }] },
      });

      await actions.fetchPreviousMessages(
        { commit, state },
        {
          conversationId: 7,
          conversationType: 'communication_thread',
          after: 91,
          includeTarget: true,
        }
      );

      expect(CommunicationThreadApi.messages).toHaveBeenCalledWith(7, {
        after: 91,
        before: undefined,
        include_history: true,
        include_target: true,
      });
    });

    it('keeps full communication-thread history available while paginating backwards', async () => {
      const commit = vi.fn();
      const state = {
        selectedChatId: 7,
        selectedChatType: 'communication_thread',
        allConversations: [
          {
            id: 7,
            is_communication_thread: true,
            unread_count: 0,
            messages: [],
            channels: [],
            meta: {},
          },
        ],
      };
      vi.spyOn(CommunicationThreadApi, 'messages').mockResolvedValue({
        data: {
          meta: { channels: [] },
          payload: [{ id: 180, created_at: 180 }],
        },
      });

      await actions.fetchPreviousMessages(
        { commit, state },
        {
          conversationId: 7,
          conversationType: 'communication_thread',
          before: 200,
        }
      );

      expect(CommunicationThreadApi.messages).toHaveBeenCalledWith(7, {
        after: undefined,
        before: 200,
        include_history: true,
      });
      expect(commit).toHaveBeenCalledWith(types.SET_PREVIOUS_CONVERSATIONS, {
        id: 7,
        conversationType: 'communication_thread',
        data: [{ id: 180, created_at: 180 }],
      });
    });
  });

  describe('#setCommunicationThreadPinned', () => {
    it('updates thread pin state through the communication-thread update endpoint', async () => {
      const commit = vi.fn();
      vi.spyOn(CommunicationThreadApi, 'update').mockResolvedValue({
        data: {
          id: 7,
          is_communication_thread: true,
          custom_attributes: { pinned: true },
          channels: [],
          messages: [],
          meta: { sender: { id: 42 } },
        },
      });

      await actions.setCommunicationThreadPinned(
        { commit },
        { conversationId: 7, pinned: true }
      );

      expect(CommunicationThreadApi.update).toHaveBeenCalledWith(7, {
        custom_attributes: { pinned: true },
      });
      expect(commit).toHaveBeenCalledWith(
        types.UPDATE_CONVERSATION,
        expect.objectContaining({
          id: 7,
          is_communication_thread: true,
          custom_attributes: { pinned: true },
        })
      );
    });
  });

  describe('#fetchAllAttachments', () => {
    it('uses the communication thread attachments endpoint for thread records', async () => {
      const commit = vi.fn();
      vi.spyOn(CommunicationThreadApi, 'attachments').mockResolvedValue({
        data: { payload: [{ id: 99, file_type: 'image' }] },
      });
      const conversationAttachmentsSpy = vi
        .spyOn(ConversationApi, 'getAllAttachments')
        .mockResolvedValue({ data: { payload: [] } });

      await actions.fetchAllAttachments(
        {
          commit,
          state: {
            allConversations: [{ id: 7, is_communication_thread: true }],
          },
        },
        7
      );

      expect(CommunicationThreadApi.attachments).toHaveBeenCalledWith(7);
      expect(conversationAttachmentsSpy).not.toHaveBeenCalled();
      expect(commit).toHaveBeenCalledWith(types.SET_ALL_ATTACHMENTS, {
        id: 7,
        conversationType: 'communication_thread',
        data: [{ id: 99, file_type: 'image' }],
      });
    });

    it('uses an explicit communication thread attachment payload to avoid id collisions with native conversations', async () => {
      const commit = vi.fn();
      vi.spyOn(CommunicationThreadApi, 'attachments').mockResolvedValue({
        data: { payload: [{ id: 100, file_type: 'file' }] },
      });
      const conversationAttachmentsSpy = vi
        .spyOn(ConversationApi, 'getAllAttachments')
        .mockResolvedValue({ data: { payload: [] } });

      await actions.fetchAllAttachments(
        {
          commit,
          state: {
            allConversations: [
              { id: 7, is_communication_thread: false },
              { id: 7, is_communication_thread: true },
            ],
          },
        },
        { conversationId: 7, isCommunicationThread: true }
      );

      expect(CommunicationThreadApi.attachments).toHaveBeenCalledWith(7);
      expect(conversationAttachmentsSpy).not.toHaveBeenCalled();
      expect(commit).toHaveBeenCalledWith(types.SET_ALL_ATTACHMENTS, {
        id: 7,
        conversationType: 'communication_thread',
        data: [{ id: 100, file_type: 'file' }],
      });
    });

    describe('when the person has more attachments than one page', () => {
      const conversationState = {
        allConversations: [{ id: 7 }],
        attachments: {},
        selectedChatId: 7,
        selectedChatType: 'conversation',
      };
      const page = (ids, total) => ({
        data: {
          payload: ids.map(id => ({ id, file_type: 'file' })),
          meta: { total_count: total },
        },
      });

      it('loads every page of a conversation and commits the whole list with its real total', async () => {
        const commit = vi.fn();
        const request = vi
          .spyOn(ConversationApi, 'getAllAttachments')
          .mockResolvedValueOnce(page([1, 2], 5))
          .mockResolvedValueOnce(page([3, 4], 5))
          .mockResolvedValueOnce(page([5], 5));

        const result = await actions.fetchAllAttachments(
          { commit, state: conversationState },
          7
        );

        expect(request).toHaveBeenNthCalledWith(1, 7);
        expect(request).toHaveBeenNthCalledWith(2, 7, { page: 2 });
        expect(request).toHaveBeenNthCalledWith(3, 7, { page: 3 });
        expect(request).toHaveBeenCalledTimes(3);
        expect(result.map(item => item.id)).toEqual([1, 2, 3, 4, 5]);
        expect(commit).toHaveBeenLastCalledWith(types.SET_ALL_ATTACHMENTS, {
          id: 7,
          conversationType: 'conversation',
          data: result,
          total: 5,
        });
      });

      it('shows each page as soon as it is loaded', async () => {
        const commit = vi.fn();
        const state = { ...conversationState, attachments: {} };
        let finishSecondPage;
        vi.spyOn(ConversationApi, 'getAllAttachments')
          .mockResolvedValueOnce(page([1, 2], 4))
          .mockReturnValueOnce(
            new Promise(resolve => {
              finishSecondPage = () => resolve(page([3, 4], 4));
            })
          );

        const request = actions.fetchAllAttachments({ commit, state }, 7);
        await vi.waitFor(() => expect(finishSecondPage).toBeDefined());

        expect(commit).toHaveBeenCalledTimes(1);
        expect(commit).toHaveBeenCalledWith(types.SET_ALL_ATTACHMENTS, {
          id: 7,
          conversationType: 'conversation',
          data: [
            { id: 1, file_type: 'file' },
            { id: 2, file_type: 'file' },
          ],
          total: 4,
        });

        finishSecondPage();
        await request;
        expect(commit).toHaveBeenLastCalledWith(
          types.SET_ALL_ATTACHMENTS,
          expect.objectContaining({ total: 4 })
        );
        expect(commit.mock.calls.at(-1)[1].data).toHaveLength(4);
      });

      describe('while the pages are loading', () => {
        const buildContext = (fullPath = '/app/accounts/3/conversations/7') => {
          const state = {
            allConversations: [{ id: 7 }],
            attachments: {},
            attachmentTotals: {},
            fullyLoadedAttachments: {},
            selectedChatId: 7,
            selectedChatType: 'conversation',
          };
          const rootState = {
            route: { fullPath, params: { accountId: '3' } },
          };
          const commit = vi.fn((type, payload) =>
            mutations[type](state, payload)
          );
          return { state, rootState, commit };
        };
        const identity = {
          conversationId: 7,
          isCommunicationThread: false,
          expectedAccountId: '3',
          expectedSelectedChatId: 7,
          expectedSelectedChatType: 'conversation',
        };

        it('keeps loading when only the route query changes', async () => {
          const { state, rootState, commit } = buildContext(
            '/app/accounts/3/conversations/7?status=open'
          );
          const request = vi
            .spyOn(ConversationApi, 'getAllAttachments')
            .mockResolvedValueOnce(page([1, 2], 4))
            .mockImplementationOnce(async () => {
              // The agent switches a list filter while the next page is on its way.
              rootState.route.fullPath =
                '/app/accounts/3/conversations/7?status=pending';
              return page([3, 4], 4);
            });

          // The shared files panel names the chat and the account, but not the route.
          await actions.fetchAllAttachments(
            { commit, state, rootState },
            identity
          );

          expect(request).toHaveBeenCalledTimes(2);
          expect(
            state.attachments['conversation:7'].map(item => item.id)
          ).toEqual([1, 2, 3, 4]);
          expect(state.fullyLoadedAttachments['conversation:7']).toBe(true);
        });

        it('stops loading and keeps the loaded pages when another chat is opened', async () => {
          const { state, rootState, commit } = buildContext();
          const request = vi
            .spyOn(ConversationApi, 'getAllAttachments')
            .mockResolvedValueOnce(page([1, 2], 6))
            .mockImplementationOnce(async () => {
              state.selectedChatId = 8;
              return page([3, 4], 6);
            });

          await actions.fetchAllAttachments(
            { commit, state, rootState },
            identity
          );

          expect(request).toHaveBeenCalledTimes(2);
          expect(
            state.attachments['conversation:7'].map(item => item.id)
          ).toEqual([1, 2]);
        });

        it('keeps an attachment that the realtime feed added and counts it in the total', async () => {
          const { state, rootState, commit } = buildContext();
          vi.spyOn(ConversationApi, 'getAllAttachments')
            .mockResolvedValueOnce(page([4, 3], 4))
            .mockImplementationOnce(async () => {
              // A new file arrives: it is first in the list, so the later pages shift by one.
              state.attachments['conversation:7'] = [
                ...state.attachments['conversation:7'],
                { id: 9 },
              ];
              state.attachmentTotals = { 'conversation:7': 5 };
              return page([3, 2], 4);
            })
            .mockResolvedValueOnce(page([1], 4));

          await actions.fetchAllAttachments(
            { commit, state, rootState },
            identity
          );

          expect(
            state.attachments['conversation:7'].map(item => item.id).sort()
          ).toEqual([1, 2, 3, 4, 9]);
          expect(state.attachmentTotals['conversation:7']).toBe(5);
        });

        it('drops an attachment that is gone from the server once every page is loaded', async () => {
          const { state, rootState, commit } = buildContext();
          state.attachments['conversation:7'] = [
            { id: 1 },
            { id: 2 },
            { id: 50 },
          ];
          vi.spyOn(ConversationApi, 'getAllAttachments')
            .mockResolvedValueOnce(page([1, 2], 3))
            .mockResolvedValueOnce(page([3], 3));

          await actions.fetchAllAttachments(
            { commit, state, rootState },
            identity
          );

          expect(
            state.attachments['conversation:7'].map(item => item.id)
          ).toEqual([1, 2, 3]);
        });

        it('keeps what the store already had when a later page fails', async () => {
          const { state, rootState, commit } = buildContext();
          state.attachments['conversation:7'] = [
            { id: 1 },
            { id: 2 },
            { id: 3 },
            { id: 4 },
          ];
          vi.spyOn(ConversationApi, 'getAllAttachments')
            .mockResolvedValueOnce(page([1, 2], 4))
            .mockRejectedValueOnce(new Error('timeout'));

          await actions.fetchAllAttachments(
            { commit, state, rootState },
            identity
          );

          expect(
            state.attachments['conversation:7'].map(item => item.id).sort()
          ).toEqual([1, 2, 3, 4]);
          expect(state.attachmentTotals['conversation:7']).toBe(4);
        });
      });

      it('loads every page of a communication thread', async () => {
        const commit = vi.fn();
        const request = vi
          .spyOn(CommunicationThreadApi, 'attachments')
          .mockResolvedValueOnce(page([1, 2], 3))
          .mockResolvedValueOnce(page([3], 3));

        const result = await actions.fetchAllAttachments(
          { commit, state: conversationState },
          { conversationId: 7, isCommunicationThread: true }
        );

        expect(request).toHaveBeenNthCalledWith(1, 7);
        expect(request).toHaveBeenNthCalledWith(2, 7, { page: 2 });
        expect(result.map(item => item.id)).toEqual([1, 2, 3]);
      });

      it('does not list an attachment twice when a new one shifted the pages', async () => {
        const commit = vi.fn();
        vi.spyOn(ConversationApi, 'getAllAttachments')
          .mockResolvedValueOnce(page([3, 2], 4))
          .mockResolvedValueOnce(page([2, 1], 4));

        const result = await actions.fetchAllAttachments(
          { commit, state: conversationState },
          7
        );

        expect(result.map(item => item.id)).toEqual([3, 2, 1]);
      });

      it('keeps the pages loaded so far when a later page fails', async () => {
        const commit = vi.fn();
        vi.spyOn(ConversationApi, 'getAllAttachments')
          .mockResolvedValueOnce(page([1, 2], 5))
          .mockRejectedValueOnce(new Error('timeout'));

        const result = await actions.fetchAllAttachments(
          { commit, state: conversationState },
          7
        );

        expect(result.map(item => item.id)).toEqual([1, 2]);
        expect(commit).toHaveBeenCalledWith(types.SET_ALL_ATTACHMENTS, {
          id: 7,
          conversationType: 'conversation',
          data: result,
          total: 5,
        });
      });

      it('stops on an empty page instead of looping on a total that is too high', async () => {
        const commit = vi.fn();
        const request = vi
          .spyOn(ConversationApi, 'getAllAttachments')
          .mockResolvedValueOnce(page([1, 2], 9))
          .mockResolvedValueOnce(page([], 9));

        const result = await actions.fetchAllAttachments(
          { commit, state: conversationState },
          7
        );

        expect(request).toHaveBeenCalledTimes(2);
        expect(result.map(item => item.id)).toEqual([1, 2]);
      });

      it('requests one page when the response has no total', async () => {
        const commit = vi.fn();
        const request = vi
          .spyOn(ConversationApi, 'getAllAttachments')
          .mockResolvedValue({ data: { payload: [{ id: 1 }] } });

        await actions.fetchAllAttachments(
          { commit, state: conversationState },
          7
        );

        expect(request).toHaveBeenCalledTimes(1);
        expect(commit).toHaveBeenCalledWith(types.SET_ALL_ATTACHMENTS, {
          id: 7,
          conversationType: 'conversation',
          data: [{ id: 1 }],
        });
      });

      it('keeps the known total when the first page fails', async () => {
        const commit = vi.fn();
        vi.spyOn(ConversationApi, 'getAllAttachments').mockRejectedValue(
          new Error('offline')
        );

        await actions.fetchAllAttachments(
          {
            commit,
            state: {
              ...conversationState,
              attachments: { 'conversation:7': [{ id: 1 }] },
              attachmentTotals: { 'conversation:7': 4 },
            },
          },
          7
        );

        expect(commit).toHaveBeenCalledWith(types.SET_ALL_ATTACHMENTS, {
          id: 7,
          conversationType: 'conversation',
          data: [{ id: 1 }],
          total: 4,
        });
      });
    });

    it('returns the permission-scoped attachment payload for failure recovery', async () => {
      const commit = vi.fn();
      const attachments = [{ id: 44, file_purged: true, data_url: '' }];
      vi.spyOn(ConversationApi, 'getAllAttachments').mockResolvedValue({
        data: { payload: attachments },
      });
      const context = {
        commit,
        state: {
          allConversations: [{ id: 7 }],
          selectedChatId: 7,
          selectedChatType: 'conversation',
        },
        rootState: {
          route: {
            fullPath: '/app/accounts/3/conversations/7',
            params: { accountId: '3' },
          },
        },
      };

      const result = await actions.fetchAllAttachments(context, {
        conversationId: 7,
        isCommunicationThread: false,
        expectedRouteFullPath: '/app/accounts/3/conversations/7',
        expectedAccountId: '3',
        expectedSelectedChatId: 7,
        expectedSelectedChatType: 'conversation',
      });

      expect(result).toEqual(attachments);
      expect(commit).toHaveBeenCalledWith(types.SET_ALL_ATTACHMENTS, {
        id: 7,
        conversationType: 'conversation',
        data: attachments,
      });
    });

    it('preserves the populated attachment list when a refresh request fails', async () => {
      const commit = vi.fn();
      const existingAttachments = [{ id: 51, data_url: 'previously-loaded' }];
      vi.spyOn(ConversationApi, 'getAllAttachments').mockRejectedValue(
        new Error('temporary network failure')
      );

      const result = await actions.fetchAllAttachments(
        {
          commit,
          state: {
            allConversations: [{ id: 7 }],
            attachments: { 'conversation:7': existingAttachments },
            selectedChatId: 7,
            selectedChatType: 'conversation',
          },
          rootState: {
            route: {
              fullPath: '/app/accounts/3/conversations/7',
              params: { accountId: '3' },
            },
          },
        },
        {
          conversationId: 7,
          expectedRouteFullPath: '/app/accounts/3/conversations/7',
          expectedAccountId: '3',
          expectedSelectedChatId: 7,
          expectedSelectedChatType: 'conversation',
        }
      );

      expect(result).toEqual([]);
      expect(commit).toHaveBeenCalledWith(types.SET_ALL_ATTACHMENTS, {
        id: 7,
        conversationType: 'conversation',
        data: existingAttachments,
      });
    });

    it('marks an initial empty attachment request complete after failure', async () => {
      const commit = vi.fn();
      vi.spyOn(ConversationApi, 'getAllAttachments').mockRejectedValue(
        new Error('temporary network failure')
      );

      const result = await actions.fetchAllAttachments(
        {
          commit,
          state: { allConversations: [{ id: 7 }], attachments: {} },
        },
        7
      );

      expect(result).toEqual([]);
      expect(commit).toHaveBeenCalledWith(types.SET_ALL_ATTACHMENTS, {
        id: 7,
        conversationType: 'conversation',
        data: [],
      });
    });

    it('does not commit a delayed attachment response after account or chat changes', async () => {
      const commit = vi.fn();
      let resolveRequest;
      vi.spyOn(ConversationApi, 'getAllAttachments').mockReturnValue(
        new Promise(resolve => {
          resolveRequest = resolve;
        })
      );
      const state = {
        allConversations: [{ id: 7 }],
        selectedChatId: 7,
        selectedChatType: 'conversation',
      };
      const rootState = {
        route: {
          fullPath: '/app/accounts/3/conversations/7',
          params: { accountId: '3' },
        },
      };
      const request = actions.fetchAllAttachments(
        { commit, state, rootState },
        {
          conversationId: 7,
          isCommunicationThread: false,
          expectedRouteFullPath: '/app/accounts/3/conversations/7',
          expectedAccountId: '3',
          expectedSelectedChatId: 7,
          expectedSelectedChatType: 'conversation',
        }
      );

      state.selectedChatId = 8;
      rootState.route.fullPath = '/app/accounts/4/conversations/8';
      rootState.route.params.accountId = '4';
      resolveRequest({
        data: { payload: [{ id: 44, file_purged: true, data_url: '' }] },
      });

      await expect(request).resolves.toEqual([]);
      expect(commit).not.toHaveBeenCalled();
    });
  });

  describe('#toggleStatus', () => {
    it('targets the native conversation when its id collides with a communication thread', async () => {
      const nativeConversation = {
        id: 7,
        status: 'open',
        meta: {},
        is_communication_thread: false,
      };
      const communicationThread = {
        id: 7,
        status: 'open',
        is_communication_thread: true,
        channels: [{ conversation_id: 7, status: 'open' }],
      };
      const state = {
        selectedChatId: 7,
        selectedChatType: 'communication_thread',
        allConversations: [nativeConversation, communicationThread],
      };
      const commit = vi.fn((type, payload) => mutations[type](state, payload));
      const dispatch = vi.fn();
      const conversationToggleSpy = vi
        .spyOn(ConversationApi, 'toggleStatus')
        .mockResolvedValue({
          data: {
            payload: {
              current_status: 'pending',
              snoozed_until: null,
            },
          },
        });
      const threadUpdateSpy = vi.spyOn(CommunicationThreadApi, 'update');

      await actions.toggleStatus(
        {
          commit,
          dispatch,
          rootState: {
            conversations: {
              conversationFilters: { status: 'open', inboxId: 4 },
            },
          },
          state,
        },
        {
          conversationId: 7,
          conversationType: 'conversation',
          status: 'pending',
        }
      );

      expect(conversationToggleSpy).toHaveBeenCalledWith({
        conversationId: 7,
        status: 'pending',
        snoozedUntil: null,
        statusReason: null,
      });
      expect(threadUpdateSpy).not.toHaveBeenCalled();
      expect(commit).toHaveBeenCalledWith(types.CHANGE_CONVERSATION_STATUS, {
        conversationId: 7,
        conversationType: 'conversation',
        status: 'pending',
        snoozedUntil: null,
      });
      expect(dispatch).toHaveBeenCalledWith(
        'conversationStats/get',
        { status: 'open', inboxId: 4, refreshPriority: 'realtime' },
        { root: true }
      );
      expect(nativeConversation.status).toBe('pending');
      expect(communicationThread.status).toBe('open');
      expect(communicationThread.channels[0].status).toBe('pending');
    });
  });

  describe('#assignAgent', () => {
    it('targets the native conversation when its id collides with a communication thread', async () => {
      const commit = vi.fn();
      const assignment = { id: 9, name: 'Agent' };
      const nativeConversation = {
        id: 7,
        meta: { assignee: null },
        is_communication_thread: false,
      };
      const communicationThread = {
        id: 7,
        meta: { assignee: { id: 3, name: 'Thread agent' } },
        is_communication_thread: true,
      };
      const state = {
        selectedChatId: 7,
        selectedChatType: 'communication_thread',
        allConversations: [nativeConversation, communicationThread],
      };
      const dispatch = vi.fn((type, payload) => {
        if (type === 'setCurrentChatAssignee') {
          mutations[types.ASSIGN_AGENT](state, payload);
        }
      });
      const conversationAssignmentSpy = vi
        .spyOn(ConversationApi, 'assignAgent')
        .mockResolvedValue({ data: assignment });
      const threadUpdateSpy = vi.spyOn(CommunicationThreadApi, 'update');

      await actions.assignAgent(
        {
          commit,
          dispatch,
          state,
        },
        {
          conversationId: 7,
          conversationType: 'conversation',
          agentId: 9,
        }
      );

      expect(conversationAssignmentSpy).toHaveBeenCalledWith({
        conversationId: 7,
        agentId: 9,
      });
      expect(threadUpdateSpy).not.toHaveBeenCalled();
      expect(dispatch).toHaveBeenCalledWith('setCurrentChatAssignee', {
        conversationId: 7,
        assignee: assignment,
      });
      expect(nativeConversation.meta.assignee).toEqual(assignment);
      expect(communicationThread.meta.assignee).toEqual({
        id: 3,
        name: 'Thread agent',
      });
    });

    it('rethrows assignment failures when the caller requests fail-fast behavior', async () => {
      const error = new Error('assignment failed');
      vi.spyOn(ConversationApi, 'assignAgent').mockRejectedValue(error);

      await expect(
        actions.assignAgent(
          {
            commit: vi.fn(),
            dispatch: vi.fn(),
            state: { allConversations: [] },
          },
          {
            conversationId: 7,
            conversationType: 'conversation',
            agentId: 9,
            throwOnError: true,
          }
        )
      ).rejects.toThrow('assignment failed');
    });
  });
});

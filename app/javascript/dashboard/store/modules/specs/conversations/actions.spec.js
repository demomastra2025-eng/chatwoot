import axios from 'axios';
import MessageApi from 'dashboard/api/inbox/message';
import CommunicationThreadApi from 'dashboard/api/inbox/communicationThread';
import ConversationApi from 'dashboard/api/inbox/conversation';
import actions, {
  hasMessageFailedWithExternalError,
} from '../../conversations/actions';
import types from '../../../mutation-types';
import { mutations } from '../../conversations';
import getters from '../../conversations/getters';
const dataToSend = {
  payload: [
    {
      attribute_key: 'status',
      filter_operator: 'equal_to',
      values: ['open'],
      query_operator: null,
    },
  ],
};
import { dataReceived } from './testConversationResponse';

const commit = vi.fn();
const dispatch = vi.fn();
global.axios = axios;
vi.mock('axios');

describe('#hasMessageFailedWithExternalError', () => {
  it('returns false if message is sent', () => {
    const pendingMessage = {
      status: 'sent',
      content_attributes: {},
    };
    expect(hasMessageFailedWithExternalError(pendingMessage)).toBe(false);
  });
  it('returns false if status is not failed', () => {
    const pendingMessage = {
      status: 'progress',
      content_attributes: {},
    };
    expect(hasMessageFailedWithExternalError(pendingMessage)).toBe(false);
  });

  it('returns false if status is failed but no external error', () => {
    const pendingMessage = {
      status: 'failed',
      content_attributes: {},
    };
    expect(hasMessageFailedWithExternalError(pendingMessage)).toBe(false);
  });

  it('returns true if status is failed and has external error', () => {
    const pendingMessage = {
      status: 'failed',
      content_attributes: {
        external_error: 'error',
      },
    };
    expect(hasMessageFailedWithExternalError(pendingMessage)).toBe(true);
  });
});

describe('#actions', () => {
  describe('#getConversation', () => {
    it('sends correct actions if API is success', async () => {
      axios.get.mockResolvedValue({
        data: { id: 1, meta: { sender: { id: 1, name: 'Contact 1' } } },
      });
      await actions.getConversation(
        { commit, state: { allConversations: [{ id: 1 }] } },
        1
      );
      expect(commit.mock.calls).toEqual([
        [
          types.UPDATE_CONVERSATION,
          { id: 1, meta: { sender: { id: 1, name: 'Contact 1' } } },
        ],
        ['contacts/SET_CONTACT_ITEM', { id: 1, name: 'Contact 1' }],
      ]);
    });
    it('sends correct actions if API is error', async () => {
      axios.get.mockRejectedValue({ message: 'Incorrect header' });
      const result = await actions.getConversation(
        {
          commit,
          state: {
            allConversations: [],
            deletionRevision: 0,
            deletionScope: null,
          },
        },
        1
      );
      expect(result).toBeNull();
      expect(axios.get).toHaveBeenCalled();
      expect(commit.mock.calls).toEqual([]);
    });
  });
  describe('#muteConversation', () => {
    it('sends correct actions if API is success', async () => {
      axios.get.mockResolvedValue(null);
      await actions.muteConversation({ commit }, 1);
      expect(commit.mock.calls).toEqual([[types.MUTE_CONVERSATION]]);
    });
    it('sends correct actions if API is error', async () => {
      axios.get.mockRejectedValue({ message: 'Incorrect header' });
      const result = await actions.getConversation(
        {
          commit,
          state: {
            allConversations: [],
            deletionRevision: 0,
            deletionScope: null,
          },
        },
        1
      );
      expect(result).toBeNull();
      expect(axios.get).toHaveBeenCalled();
      expect(commit.mock.calls).toEqual([]);
    });
  });

  describe('#updateConversation', () => {
    it('setContact action and update_conversation mutation', () => {
      const conversation = {
        id: 1,
        messages: [],
        meta: { sender: { id: 1, name: 'john-doe' } },
        labels: ['support'],
      };
      actions.updateConversation(
        { commit, rootState: { route: { name: 'home' } }, dispatch },
        conversation
      );
      expect(commit.mock.calls).toEqual([
        [types.UPDATE_CONVERSATION, conversation],
      ]);
      expect(dispatch.mock.calls).toEqual([
        [
          'conversationLabels/setConversationLabel',
          { id: 1, data: ['support'] },
        ],
        [
          'contacts/setContact',
          {
            id: 1,
            name: 'john-doe',
          },
        ],
      ]);
    });
  });

  describe('#updateCommunicationThreadRealtime', () => {
    it('commits partial thread realtime payload without fabricating empty meta/channels', () => {
      const payload = {
        id: 7,
        communication_thread_id: 7,
        is_communication_thread: true,
        conversation_ids: [11, 22],
        unread_count: 3,
        timestamp: 1710000000,
        updated_at: 1710000000.25,
      };

      actions.updateCommunicationThreadRealtime({ commit }, payload);

      expect(commit.mock.calls).toEqual([
        [
          types.UPDATE_CONVERSATION,
          {
            ...payload,
            display_id: 7,
          },
        ],
      ]);
    });

    it('keeps the thread label side panel in sync from realtime patches', () => {
      const localCommit = vi.fn();
      const localDispatch = vi.fn();
      const payload = {
        id: 7,
        communication_thread_id: 7,
        is_communication_thread: true,
        labels: ['support'],
        updated_at: 1710000000.25,
      };

      actions.updateCommunicationThreadRealtime(
        { commit: localCommit, dispatch: localDispatch },
        payload
      );

      expect(localCommit).toHaveBeenCalledWith(
        types.UPDATE_CONVERSATION,
        expect.objectContaining({ id: 7, labels: ['support'] })
      );
      expect(localDispatch).toHaveBeenCalledWith(
        'conversationLabels/setConversationLabel',
        { id: 7, data: ['support'] }
      );
    });

    it('stores the latest thread sender from contact-change realtime patches', () => {
      const localCommit = vi.fn();
      const localDispatch = vi.fn();
      const sender = { id: 42, name: 'Updated customer' };
      const payload = {
        id: 7,
        communication_thread_id: 7,
        is_communication_thread: true,
        meta: { sender, channel: 'CommunicationThread' },
        updated_at: 1710000000.25,
      };

      actions.updateCommunicationThreadRealtime(
        { commit: localCommit, dispatch: localDispatch },
        payload
      );

      expect(localCommit).toHaveBeenCalledWith(
        types.UPDATE_CONVERSATION,
        expect.objectContaining({
          id: 7,
          meta: expect.objectContaining(payload.meta),
        })
      );
      expect(localDispatch).toHaveBeenCalledWith('contacts/setContact', sender);
    });

    it('refreshes the thread list after contact-change patches so stale old groups are removed', () => {
      const localCommit = vi.fn();
      const localDispatch = vi.fn();
      const payload = {
        id: 8,
        communication_thread_id: 8,
        is_communication_thread: true,
        source_event: 'conversation.contact_changed',
        meta: { sender: { id: 51, name: 'New contact' } },
        updated_at: 1710000000.25,
      };

      actions.updateCommunicationThreadRealtime(
        { commit: localCommit, dispatch: localDispatch },
        payload
      );

      expect(localDispatch).toHaveBeenCalledWith('fetchCommunicationThreads');
    });
  });

  describe('#fetchCommunicationThreads', () => {
    it('loads the first page without waiting for communication thread meta', async () => {
      const getSpy = vi.spyOn(CommunicationThreadApi, 'get').mockResolvedValue({
        data: { data: { payload: [] } },
      });
      const pendingMetaRequest = new Promise(() => {});
      const localCommit = vi.fn();
      const localDispatch = vi.fn(action => {
        if (action === 'fetchSidebarUnreadCounts') return pendingMetaRequest;
        return undefined;
      });
      const conversationFilters = {
        page: 1,
        status: 'open',
        communicationThreadMode: true,
      };

      await actions.fetchCommunicationThreads({
        commit: localCommit,
        dispatch: localDispatch,
        state: { conversationFilters },
      });

      expect(getSpy).toHaveBeenCalledWith({
        ...conversationFilters,
        includeMeta: false,
      });
      expect(localCommit).toHaveBeenCalledWith(types.CLEAR_LIST_LOADING_STATUS);
      expect(localDispatch).toHaveBeenCalledWith(
        'fetchSidebarUnreadCounts',
        conversationFilters
      );

      getSpy.mockRestore();
    });

    it('does not refresh communication thread meta for later pages', async () => {
      const getSpy = vi.spyOn(CommunicationThreadApi, 'get').mockResolvedValue({
        data: { data: { payload: [] } },
      });
      const localDispatch = vi.fn();
      const conversationFilters = {
        page: 2,
        status: 'open',
        communicationThreadMode: true,
      };

      await actions.fetchCommunicationThreads({
        commit: vi.fn(),
        dispatch: localDispatch,
        state: { conversationFilters },
      });

      expect(getSpy).toHaveBeenCalledWith({
        ...conversationFilters,
        includeMeta: false,
      });
      expect(localDispatch).not.toHaveBeenCalledWith(
        'fetchSidebarUnreadCounts',
        expect.anything()
      );

      getSpy.mockRestore();
    });
  });

  describe('#addConversation', () => {
    it('doesnot send mutation if conversation is from a different inbox', () => {
      const conversation = {
        id: 1,
        messages: [],
        meta: { sender: { id: 1, name: 'john-doe' } },
        inbox_id: 2,
      };
      actions.addConversation(
        {
          commit,
          rootState: { route: { name: 'home' } },
          dispatch,
          state: { currentInbox: 1, appliedFilters: [] },
        },
        conversation
      );
      expect(commit.mock.calls).toEqual([]);
      expect(dispatch.mock.calls).toEqual([]);
    });

    it('doesnot send mutation if conversation filters are applied', () => {
      const conversation = {
        id: 1,
        messages: [],
        meta: { sender: { id: 1, name: 'john-doe' } },
        inbox_id: 1,
      };
      actions.addConversation(
        {
          commit,
          rootState: { route: { name: 'home' } },
          dispatch,
          state: { currentInbox: 1, appliedFilters: [{ id: 'random-filter' }] },
        },
        conversation
      );
      expect(commit.mock.calls).toEqual([]);
      expect(dispatch.mock.calls).toEqual([]);
    });

    it('doesnot send mutation if the view is conversation mentions', () => {
      const conversation = {
        id: 1,
        messages: [],
        meta: { sender: { id: 1, name: 'john-doe' } },
        inbox_id: 1,
      };
      actions.addConversation(
        {
          commit,
          rootState: { route: { name: 'conversation_mentions' } },
          dispatch,
          state: { currentInbox: 1, appliedFilters: [{ id: 'random-filter' }] },
        },
        conversation
      );
      expect(commit.mock.calls).toEqual([]);
      expect(dispatch.mock.calls).toEqual([]);
    });

    it('doesnot send mutation if the view is conversation folders', () => {
      const conversation = {
        id: 1,
        messages: [],
        meta: { sender: { id: 1, name: 'john-doe' } },
        inbox_id: 1,
      };
      actions.addConversation(
        {
          commit,
          rootState: { route: { name: 'folder_conversations' } },
          dispatch,
          state: { currentInbox: 1, appliedFilters: [{ id: 'random-filter' }] },
        },
        conversation
      );
      expect(commit.mock.calls).toEqual([]);
      expect(dispatch.mock.calls).toEqual([]);
    });

    it('sends correct mutations', () => {
      const conversation = {
        id: 1,
        messages: [],
        meta: { sender: { id: 1, name: 'john-doe' } },
        inbox_id: 1,
      };
      actions.addConversation(
        {
          commit,
          rootState: { route: { name: 'home' } },
          dispatch,
          state: { currentInbox: 1, appliedFilters: [] },
        },
        conversation
      );
      expect(commit.mock.calls).toEqual([
        [types.ADD_CONVERSATION, conversation],
      ]);
      expect(dispatch.mock.calls).toEqual([
        [
          'contacts/setContact',
          {
            id: 1,
            name: 'john-doe',
          },
        ],
      ]);
    });

    it('sends correct mutations if inbox filter is not available', () => {
      const conversation = {
        id: 1,
        messages: [],
        meta: { sender: { id: 1, name: 'john-doe' } },
        inbox_id: 1,
      };
      actions.addConversation(
        {
          commit,
          rootState: { route: { name: 'home' } },
          dispatch,
          state: { appliedFilters: [] },
        },
        conversation
      );
      expect(commit.mock.calls).toEqual([
        [types.ADD_CONVERSATION, conversation],
      ]);
      expect(dispatch.mock.calls).toEqual([
        [
          'contacts/setContact',
          {
            id: 1,
            name: 'john-doe',
          },
        ],
      ]);
    });
  });

  describe('#addMessage', () => {
    it('sends correct mutations if message is incoming', () => {
      const message = {
        id: 1,
        message_type: 0,
        conversation_id: 1,
      };
      actions.addMessage({ commit }, message);
      expect(commit.mock.calls).toEqual([
        [types.ADD_MESSAGE, message],
        [
          types.SET_CONVERSATION_CAN_REPLY,
          { conversationId: 1, canReply: true },
        ],
        [types.ADD_CONVERSATION_ATTACHMENTS, message],
      ]);
    });
    it('sends correct mutations if message is not an incoming message', () => {
      const message = {
        id: 1,
        message_type: 1,
        conversation_id: 1,
      };
      actions.addMessage({ commit }, message);
      expect(commit.mock.calls).toEqual([[types.ADD_MESSAGE, message]]);
    });

    it('ignores a realtime Captain tool line so it cannot move the open chat', () => {
      const localCommit = vi.fn();

      actions.addMessage(
        { commit: localCommit },
        {
          id: 1,
          message_type: 2,
          conversation_id: 1,
          source_id: 'captain-tool:5f2c',
          content_attributes: { data: { type: 'captain_tool_event' } },
        }
      );

      expect(localCommit).not.toHaveBeenCalled();
    });

    it('still adds the handoff activity to the open chat', () => {
      const localCommit = vi.fn();
      const message = { id: 2, message_type: 2, conversation_id: 1 };

      actions.addMessage({ commit: localCommit }, message);

      expect(localCommit.mock.calls).toEqual([[types.ADD_MESSAGE, message]]);
    });

    it('updates the attachment panel for outgoing realtime messages with attachments', () => {
      const localCommit = vi.fn();
      const message = {
        id: 1,
        message_type: 1,
        conversation_id: 1,
        status: 'sent',
        attachments: [{ id: 10 }],
      };

      actions.addMessage({ commit: localCommit }, message);

      expect(localCommit.mock.calls).toEqual([
        [types.ADD_MESSAGE, message],
        [types.ADD_CONVERSATION_ATTACHMENTS, message],
      ]);
    });
  });

  describe('#updateMessage', () => {
    it('ignores updates of a Captain tool line', () => {
      const localCommit = vi.fn();

      actions.updateMessage(
        { commit: localCommit },
        {
          id: 1,
          message_type: 2,
          conversation_id: 1,
          source_id: 'captain-tool:5f2c',
          content_attributes: { data: { type: 'captain_tool_event' } },
        }
      );

      expect(localCommit).not.toHaveBeenCalled();
    });
  });

  describe('#fetchSidebarUnreadCounts', () => {
    it('commits sidebar unread counts from the API', async () => {
      const localCommit = vi.fn();
      const counts = { all: 2, statuses: { open: 2 } };
      axios.get.mockResolvedValue({ data: { counts } });

      const result = await actions.fetchSidebarUnreadCounts({
        commit: localCommit,
      });

      expect(localCommit).toHaveBeenCalledWith(
        types.SET_CONVERSATION_SIDEBAR_UNREAD_COUNTS,
        counts
      );
      expect(result).toEqual(counts);
    });

    it('commits filtered sidebar unread counts from conversation meta', async () => {
      const localCommit = vi.fn();
      const counts = {
        all: 3,
        statuses: { open: 2, pending: 1 },
        inboxes: { 1: 2 },
      };
      axios.get.mockResolvedValue({
        data: { meta: { unread_counts: counts } },
      });

      await actions.fetchSidebarUnreadCounts({
        commit: localCommit,
        state: {
          conversationFilters: {
            status: 'open',
            assigneeType: 'me',
            inboxId: 1,
          },
        },
      });

      expect(localCommit).toHaveBeenCalledWith(
        types.SET_CONVERSATION_SIDEBAR_UNREAD_COUNTS,
        counts
      );
    });

    it('uses communication thread meta for filtered thread unread counts', async () => {
      const localCommit = vi.fn();
      const localDispatch = vi.fn();
      const counts = { all: 2, inboxes: { 1: 2 } };
      const meta = { all_count: 7, unread_counts: counts };
      const metaSpy = vi
        .spyOn(CommunicationThreadApi, 'meta')
        .mockResolvedValue({ data: { meta } });

      await actions.fetchSidebarUnreadCounts({
        commit: localCommit,
        dispatch: localDispatch,
        state: {
          conversationFilters: {
            status: 'open',
            assigneeType: 'me',
            communicationThreadMode: true,
          },
        },
      });

      expect(metaSpy).toHaveBeenCalledWith({
        status: 'open',
        assigneeType: 'me',
        communicationThreadMode: true,
      });
      expect(localCommit).toHaveBeenCalledWith(
        types.SET_CONVERSATION_SIDEBAR_UNREAD_COUNTS,
        counts
      );
      expect(localDispatch).toHaveBeenCalledWith('conversationStats/set', meta);

      metaSpy.mockRestore();
    });

    it('uses exact advanced-filter thread meta for counters', async () => {
      const localCommit = vi.fn();
      const localDispatch = vi.fn();
      const counts = { all: 1, inboxes: { 1: 1 } };
      const meta = { all_count: 1, unread_counts: counts };
      const filterMetaSpy = vi
        .spyOn(CommunicationThreadApi, 'filterMeta')
        .mockResolvedValue({ data: { data: { meta } } });
      const conversationFilters = {
        page: 1,
        status: 'open',
        communicationThreadMode: true,
        queryData: { payload: [{ attribute_key: 'status' }] },
      };

      await actions.fetchSidebarUnreadCounts(
        { commit: localCommit, dispatch: localDispatch, state: {} },
        conversationFilters
      );

      expect(filterMetaSpy).toHaveBeenCalledWith(conversationFilters);
      expect(localDispatch).toHaveBeenCalledWith('conversationStats/set', meta);
      expect(localCommit).toHaveBeenCalledWith(
        types.SET_CONVERSATION_SIDEBAR_UNREAD_COUNTS,
        counts
      );

      filterMetaSpy.mockRestore();
    });

    it('ignores stale sidebar unread count responses', async () => {
      const localCommit = vi.fn();
      let resolveFirst;
      let resolveSecond;
      axios.get
        .mockImplementationOnce(
          () =>
            new Promise(resolve => {
              resolveFirst = resolve;
            })
        )
        .mockImplementationOnce(
          () =>
            new Promise(resolve => {
              resolveSecond = resolve;
            })
        );

      const firstRequest = actions.fetchSidebarUnreadCounts(
        { commit: localCommit },
        { status: 'open' }
      );
      const secondRequest = actions.fetchSidebarUnreadCounts(
        { commit: localCommit },
        { status: 'pending' }
      );

      resolveSecond({ data: { meta: { unread_counts: { all: 3 } } } });
      await secondRequest;
      expect(localCommit).toHaveBeenCalledWith(
        types.SET_CONVERSATION_SIDEBAR_UNREAD_COUNTS,
        { all: 3 }
      );

      resolveFirst({ data: { meta: { unread_counts: { all: 1 } } } });
      await firstRequest;
      expect(localCommit).toHaveBeenCalledTimes(1);
    });

    it('shares one request between overlapping refreshes and repeats it once afterwards', async () => {
      const localCommit = vi.fn();
      let resolveFirst;
      axios.get
        .mockImplementationOnce(
          () =>
            new Promise(resolve => {
              resolveFirst = resolve;
            })
        )
        .mockResolvedValueOnce({ data: { counts: { all: 3 } } });

      const firstRequest = actions.fetchSidebarUnreadCounts({
        commit: localCommit,
      });
      const secondRequest = actions.fetchSidebarUnreadCounts({
        commit: localCommit,
      });
      const thirdRequest = actions.fetchSidebarUnreadCounts({
        commit: localCommit,
      });
      expect(axios.get).toHaveBeenCalledTimes(1);

      resolveFirst({ data: { counts: { all: 1 } } });
      const results = await Promise.all([
        firstRequest,
        secondRequest,
        thirdRequest,
      ]);

      expect(axios.get).toHaveBeenCalledTimes(2);
      expect(results).toEqual([{ all: 3 }, { all: 3 }, { all: 3 }]);
      expect(localCommit).toHaveBeenLastCalledWith(
        types.SET_CONVERSATION_SIDEBAR_UNREAD_COUNTS,
        { all: 3 }
      );
    });

    it('invalidates a pending thread meta response when another list starts', async () => {
      let resolveMeta;
      const staleCommit = vi.fn();
      const staleDispatch = vi.fn();
      const metaSpy = vi
        .spyOn(CommunicationThreadApi, 'meta')
        .mockImplementation(
          () =>
            new Promise(resolve => {
              resolveMeta = resolve;
            })
        );

      const pendingMeta = actions.fetchSidebarUnreadCounts({
        commit: staleCommit,
        dispatch: staleDispatch,
        state: {
          conversationFilters: {
            status: 'open',
            communicationThreadMode: true,
          },
        },
      });
      await vi.waitFor(() => expect(metaSpy).toHaveBeenCalledOnce());

      axios.get.mockResolvedValue({
        data: { data: { meta: {}, payload: [] } },
      });
      await actions.fetchAllConversations({
        commit: vi.fn(),
        dispatch: vi.fn(),
        state: { conversationFilters: { page: 1, status: 'open' } },
      });

      resolveMeta({
        data: { meta: { all_count: 4, unread_counts: { all: 4 } } },
      });
      await pendingMeta;

      expect(staleDispatch).not.toHaveBeenCalled();
      expect(staleCommit).not.toHaveBeenCalled();
      metaSpy.mockRestore();
    });
  });

  describe('#fetchAllConversations', () => {
    it('asks for the counts only with the first page', async () => {
      const getSpy = vi
        .spyOn(ConversationApi, 'get')
        .mockResolvedValue({ data: { data: { meta: {}, payload: [] } } });
      const context = {
        commit: vi.fn(),
        dispatch: vi.fn(),
        state: { conversationFilters: { page: 3, status: 'open' } },
      };

      await actions.fetchAllConversations(context);
      expect(getSpy).toHaveBeenLastCalledWith(
        expect.objectContaining({ page: 3, includeMeta: false })
      );

      context.state.conversationFilters = { page: 1, status: 'open' };
      await actions.fetchAllConversations(context);
      expect(getSpy).toHaveBeenLastCalledWith(
        expect.objectContaining({ page: 1, includeMeta: true })
      );
      getSpy.mockRestore();
    });
  });

  describe('#fetchRealtimeSidebarUnreadCounts', () => {
    it('uses the lightweight communication thread endpoint without replacing full stats', async () => {
      const localCommit = vi.fn();
      const localDispatch = vi.fn();
      const counts = { all: 2, statuses: { open: 2 } };
      const sidebarSpy = vi
        .spyOn(CommunicationThreadApi, 'sidebarUnreadCounts')
        .mockResolvedValue({ data: { counts } });
      const requestParams = {
        status: 'open',
        assigneeType: 'me',
        communicationThreadMode: true,
      };

      const result = await actions.fetchRealtimeSidebarUnreadCounts({
        commit: localCommit,
        dispatch: localDispatch,
        state: { conversationFilters: requestParams },
      });

      expect(sidebarSpy).toHaveBeenCalledWith(requestParams);
      expect(localDispatch).not.toHaveBeenCalledWith(
        'conversationStats/set',
        expect.anything()
      );
      expect(localCommit).toHaveBeenCalledWith(
        types.SET_CONVERSATION_SIDEBAR_UNREAD_COUNTS,
        counts
      );
      expect(result).toEqual(counts);
      sidebarSpy.mockRestore();
    });

    it('uses lightweight advanced-filter counts for communication threads', async () => {
      const localCommit = vi.fn();
      const counts = { all: 1 };
      const sidebarSpy = vi
        .spyOn(CommunicationThreadApi, 'filterSidebarUnreadCounts')
        .mockResolvedValue({ data: { counts } });
      const requestParams = {
        communicationThreadMode: true,
        queryData: { payload: [{ attribute_key: 'status' }] },
      };

      await actions.fetchRealtimeSidebarUnreadCounts({
        commit: localCommit,
        dispatch: vi.fn(),
        state: { conversationFilters: requestParams },
      });

      expect(sidebarSpy).toHaveBeenCalledWith(requestParams);
      expect(localCommit).toHaveBeenCalledWith(
        types.SET_CONVERSATION_SIDEBAR_UNREAD_COUNTS,
        counts
      );
      sidebarSpy.mockRestore();
    });

    it('keeps native conversation refresh behavior outside thread mode', async () => {
      const localDispatch = vi.fn();
      const requestParams = { status: 'open' };

      await actions.fetchRealtimeSidebarUnreadCounts({
        commit: vi.fn(),
        dispatch: localDispatch,
        state: { conversationFilters: requestParams },
      });

      expect(localDispatch).toHaveBeenCalledWith(
        'fetchSidebarUnreadCounts',
        requestParams
      );
    });

    it('keeps full thread stats from an older request without overwriting fresher unread counts', async () => {
      let resolveMeta;
      const localCommit = vi.fn();
      const localDispatch = vi.fn();
      const requestParams = { communicationThreadMode: true };
      const metaSpy = vi.spyOn(CommunicationThreadApi, 'meta').mockReturnValue(
        new Promise(resolve => {
          resolveMeta = resolve;
        })
      );
      const realtimeSpy = vi
        .spyOn(CommunicationThreadApi, 'sidebarUnreadCounts')
        .mockResolvedValue({ data: { counts: { all: 3 } } });

      const fullRefresh = actions.fetchSidebarUnreadCounts(
        {
          commit: localCommit,
          dispatch: localDispatch,
          state: { conversationFilters: requestParams },
        },
        requestParams
      );
      await actions.fetchRealtimeSidebarUnreadCounts(
        {
          commit: localCommit,
          dispatch: localDispatch,
          state: { conversationFilters: requestParams },
        },
        requestParams
      );
      resolveMeta({
        data: { meta: { all_count: 4, unread_counts: { all: 2 } } },
      });
      await fullRefresh;

      expect(localDispatch).toHaveBeenCalledWith('conversationStats/set', {
        all_count: 4,
        unread_counts: { all: 2 },
      });
      expect(localCommit).toHaveBeenCalledTimes(1);
      expect(localCommit).toHaveBeenCalledWith(
        types.SET_CONVERSATION_SIDEBAR_UNREAD_COUNTS,
        { all: 3 }
      );
      metaSpy.mockRestore();
      realtimeSpy.mockRestore();
    });
  });

  describe('#markMessagesRead', () => {
    it('sends correct mutations if api is successful', async () => {
      const lastSeen = new Date().getTime() / 1000;
      axios.post.mockResolvedValue({
        data: { id: 1, agent_last_seen_at: lastSeen },
      });
      const refreshDispatch = vi.fn();
      await actions.markMessagesRead(
        { commit, dispatch: refreshDispatch },
        { id: 1 }
      );
      expect(commit).toHaveBeenCalledTimes(1);
      expect(commit.mock.calls).toEqual([
        [
          types.UPDATE_MESSAGE_UNREAD_COUNT,
          { id: 1, lastSeen, unreadCount: 0 },
        ],
      ]);
      expect(refreshDispatch).toHaveBeenCalledWith('fetchSidebarUnreadCounts');
    });
    it('sends correct mutations if api is unsuccessful', async () => {
      axios.post.mockRejectedValue({ message: 'Incorrect header' });
      await actions.markMessagesRead({ commit }, { id: 1 });
      expect(commit.mock.calls).toEqual([]);
    });
  });

  describe('#markCommunicationThreadRead', () => {
    it('updates only unread state if API is successful', async () => {
      const localCommit = vi.fn();
      const localDispatch = vi.fn();
      axios.post.mockResolvedValue({
        data: {
          id: 7,
          agent_last_seen_at: 123,
          unread_count: 0,
          read_state_changed: true,
          sidebar_counts_refresh_required: true,
          channels: [{ conversation_id: 11, agent_last_seen_at: 123 }],
          messages: [],
          meta: { sender: { id: 1 } },
        },
      });

      await actions.markCommunicationThreadRead(
        { commit: localCommit, dispatch: localDispatch },
        { id: 7 }
      );

      expect(localCommit).toHaveBeenCalledTimes(1);
      expect(localCommit).toHaveBeenCalledWith(
        types.UPDATE_MESSAGE_UNREAD_COUNT,
        {
          id: 7,
          lastSeen: 123,
          unreadCount: 0,
          conversationType: 'communication_thread',
          channels: [{ conversation_id: 11, agent_last_seen_at: 123 }],
        }
      );
      expect(localDispatch).toHaveBeenCalledWith(
        'fetchRealtimeSidebarUnreadCounts',
        { communicationThreadMode: true }
      );
    });
  });

  describe('#markMessagesUnread', () => {
    it('sends correct mutations if API is successful', async () => {
      const lastSeen = new Date().getTime() / 1000;
      axios.post.mockResolvedValue({
        data: { id: 1, agent_last_seen_at: lastSeen, unread_count: 1 },
      });
      const refreshDispatch = vi.fn();
      await actions.markMessagesUnread(
        { commit, dispatch: refreshDispatch },
        { id: 1 }
      );
      expect(commit).toHaveBeenCalledTimes(1);
      expect(commit.mock.calls).toEqual([
        [
          types.UPDATE_MESSAGE_UNREAD_COUNT,
          { id: 1, lastSeen, unreadCount: 1 },
        ],
      ]);
      expect(refreshDispatch).toHaveBeenCalledWith('fetchSidebarUnreadCounts');
    });
    it('sends correct mutations if API is unsuccessful', async () => {
      axios.post.mockRejectedValue({ message: 'Incorrect header' });
      await expect(
        actions.markMessagesUnread({ commit }, { id: 1 })
      ).rejects.toThrow(Error);
    });
  });

  describe('#sendEmailTranscript', () => {
    it('sends correct mutations if api is successful', async () => {
      axios.post.mockResolvedValue({});
      await actions.sendEmailTranscript(
        { commit },
        { conversationId: 1, email: 'testemail@example.com' }
      );
      expect(commit).toHaveBeenCalledTimes(0);
      expect(commit.mock.calls).toEqual([]);
    });
  });

  describe('#assignAgent', () => {
    it('sends correct mutations if assignment is successful', async () => {
      axios.post.mockResolvedValue({
        data: { id: 1, name: 'User' },
      });
      await actions.assignAgent(
        { dispatch },
        { conversationId: 1, agentId: 1 }
      );
      expect(dispatch).toHaveBeenCalledWith('setCurrentChatAssignee', {
        conversationId: 1,
        assignee: { id: 1, name: 'User' },
      });
    });
  });

  describe('#setCurrentChatAssignee', () => {
    it('sends correct mutations if assignment is successful', async () => {
      const payload = {
        conversationId: 1,
        assignee: { id: 1, name: 'User' },
      };
      await actions.setCurrentChatAssignee({ commit }, payload);
      expect(commit).toHaveBeenCalledTimes(1);
      expect(commit.mock.calls).toEqual([['ASSIGN_AGENT', payload]]);
    });
  });

  describe('#toggleStatus', () => {
    it('sends correct mutations if toggle status is successful', async () => {
      axios.post.mockResolvedValue({
        data: {
          payload: {
            conversation_id: 1,
            current_status: 'snoozed',
            snoozed_until: null,
          },
        },
      });
      await actions.toggleStatus(
        { commit },
        { conversationId: 1, status: 'snoozed' }
      );
      expect(commit).toHaveBeenCalledTimes(2);
      expect(commit.mock.calls).toEqual([
        ['CLEAR_LIST_LOADING_STATUS'],
        [
          'CHANGE_CONVERSATION_STATUS',
          {
            conversationId: 1,
            conversationType: 'conversation',
            status: 'snoozed',
            snoozedUntil: null,
          },
        ],
      ]);
    });

    it('commits server custom attributes before toggling status when provided', async () => {
      axios.post
        .mockResolvedValueOnce({
          data: {
            custom_attributes: {
              existing_key: 'existing value',
              required_key: 'new value',
            },
          },
        })
        .mockResolvedValueOnce({
          data: {
            payload: {
              conversation_id: 1,
              current_status: 'resolved',
              snoozed_until: null,
            },
          },
        });

      await actions.toggleStatus(
        { commit },
        {
          conversationId: 1,
          status: 'resolved',
          customAttributes: { required_key: 'new value' },
        }
      );

      expect(commit.mock.calls).toEqual([
        ['CLEAR_LIST_LOADING_STATUS'],
        [
          types.UPDATE_CONVERSATION_CUSTOM_ATTRIBUTES,
          {
            conversationId: 1,
            customAttributes: {
              existing_key: 'existing value',
              required_key: 'new value',
            },
          },
        ],
        [
          types.CHANGE_CONVERSATION_STATUS,
          {
            conversationId: 1,
            conversationType: 'conversation',
            status: 'resolved',
            snoozedUntil: null,
          },
        ],
      ]);
    });

    it('rejects failed communication thread updates so the UI cannot report false success', async () => {
      const error = new Error('Thread update failed');
      const updateSpy = vi
        .spyOn(CommunicationThreadApi, 'update')
        .mockRejectedValue(error);
      const communicationThread = {
        id: 77,
        communication_thread_id: 77,
        is_communication_thread: true,
      };

      await expect(
        actions.toggleStatus(
          { commit, state: { allConversations: [communicationThread] } },
          {
            conversationId: 77,
            status: 'resolved',
            conversationType: 'communication_thread',
          }
        )
      ).rejects.toThrow('Thread update failed');

      updateSpy.mockRestore();
    });
  });

  describe('#assignTeam', () => {
    it('sends correct mutations if assignment is successful', async () => {
      axios.post.mockResolvedValue({
        data: { id: 1, name: 'Team' },
      });
      await actions.assignTeam({ commit }, { conversationId: 1, teamId: 1 });
      expect(commit).toHaveBeenCalledTimes(0);
      expect(commit.mock.calls).toEqual([]);
    });
  });

  describe('#setCurrentChatTeam', () => {
    it('sends correct mutations if assignment is successful', async () => {
      axios.post.mockResolvedValue({
        data: { id: 1, name: 'Team' },
      });
      await actions.setCurrentChatTeam(
        { commit },
        { team: { id: 1, name: 'Team' }, conversationId: 1 }
      );
      expect(commit).toHaveBeenCalledTimes(1);
      expect(commit.mock.calls).toEqual([
        ['ASSIGN_TEAM', { team: { id: 1, name: 'Team' }, conversationId: 1 }],
      ]);
    });
  });

  describe('#fetchFilteredConversations', () => {
    it('fetches filtered conversations with a mock commit', async () => {
      axios.post.mockResolvedValue({
        data: dataReceived,
      });
      await actions.fetchFilteredConversations(
        { commit, dispatch },
        dataToSend
      );
      expect(commit).toHaveBeenCalledTimes(4);
      expect(commit.mock.calls).toEqual([
        ['SET_LIST_LOADING_STATUS'],
        ['REPLACE_ALL_CONVERSATION', dataReceived.payload],
        ['CLEAR_LIST_LOADING_STATUS'],
        [
          'contacts/SET_CONTACTS',
          dataReceived.payload.map(chat => chat.meta.sender),
        ],
      ]);
    });

    it('asks for the counts only with the first page of native filtered conversations', async () => {
      const filterSpy = vi
        .spyOn(ConversationApi, 'filter')
        .mockResolvedValue({ data: { payload: [], meta: {} } });
      const context = { commit: vi.fn(), dispatch: vi.fn() };

      await actions.fetchFilteredConversations(context, {
        ...dataToSend,
        page: 2,
      });
      expect(filterSpy).toHaveBeenLastCalledWith(
        expect.objectContaining({ page: 2 }),
        { includeMeta: false }
      );

      await actions.fetchFilteredConversations(context, {
        ...dataToSend,
        page: 1,
      });
      expect(filterSpy).toHaveBeenLastCalledWith(
        expect.objectContaining({ page: 1 }),
        { includeMeta: true }
      );
      filterSpy.mockRestore();
    });

    it('loads the first filtered thread page without waiting for meta', async () => {
      const filterSpy = vi
        .spyOn(CommunicationThreadApi, 'filter')
        .mockResolvedValue({ data: { data: { payload: [] } } });
      const pendingMetaRequest = new Promise(() => {});
      const localCommit = vi.fn();
      const localDispatch = vi.fn(action => {
        if (action === 'fetchSidebarUnreadCounts') return pendingMetaRequest;
        return undefined;
      });
      const params = {
        page: 1,
        communicationThreadMode: true,
        queryData: { payload: [] },
      };

      await actions.fetchFilteredConversations(
        { commit: localCommit, dispatch: localDispatch },
        params
      );

      expect(filterSpy).toHaveBeenCalledWith(params);
      expect(localCommit).toHaveBeenCalledWith(types.CLEAR_LIST_LOADING_STATUS);
      expect(localDispatch).toHaveBeenCalledWith(
        'fetchSidebarUnreadCounts',
        params
      );

      filterSpy.mockRestore();
    });

    it('does not refresh communication thread meta for later filtered pages', async () => {
      const filterSpy = vi
        .spyOn(CommunicationThreadApi, 'filter')
        .mockResolvedValue({ data: { data: { payload: [] } } });
      const localDispatch = vi.fn();
      const params = {
        page: 2,
        communicationThreadMode: true,
        queryData: { payload: [] },
      };

      await actions.fetchFilteredConversations(
        { commit: vi.fn(), dispatch: localDispatch },
        params
      );

      expect(localDispatch).not.toHaveBeenCalledWith(
        'fetchSidebarUnreadCounts',
        expect.anything()
      );

      filterSpy.mockRestore();
    });
  });

  it('ignores a stale filtered conversations response', async () => {
    let resolveFirstRequest;
    const firstRequest = new Promise(resolve => {
      resolveFirstRequest = resolve;
    });
    const secondResponse = {
      data: {
        ...dataReceived,
        payload: [{ ...dataReceived.payload[0], id: 999 }],
      },
    };

    commit.mockClear();
    dispatch.mockClear();
    axios.post
      .mockImplementationOnce(() => firstRequest)
      .mockResolvedValueOnce(secondResponse);

    const firstFetch = actions.fetchFilteredConversations(
      { commit, dispatch },
      dataToSend
    );
    const secondFetch = actions.fetchFilteredConversations(
      { commit, dispatch },
      dataToSend
    );

    await secondFetch;
    resolveFirstRequest({ data: dataReceived });
    await firstFetch;

    expect(
      commit.mock.calls.filter(
        ([mutation]) => mutation === 'REPLACE_ALL_CONVERSATION'
      )
    ).toEqual([['REPLACE_ALL_CONVERSATION', secondResponse.data.payload]]);
  });

  it('clears loading when the latest filtered request fails', async () => {
    commit.mockClear();
    dispatch.mockClear();
    axios.post.mockRejectedValueOnce(new Error('request failed'));

    await actions.fetchFilteredConversations({ commit, dispatch }, dataToSend);

    expect(commit.mock.calls).toEqual([
      ['SET_LIST_LOADING_STATUS'],
      ['CLEAR_LIST_LOADING_STATUS', { error: true }],
    ]);
  });

  it('does not apply an older success after the latest request fails', async () => {
    let resolveFirstRequest;
    const firstRequest = new Promise(resolve => {
      resolveFirstRequest = resolve;
    });

    commit.mockClear();
    dispatch.mockClear();
    axios.post
      .mockImplementationOnce(() => firstRequest)
      .mockRejectedValueOnce(new Error('latest request failed'));

    const firstFetch = actions.fetchFilteredConversations(
      { commit, dispatch },
      dataToSend
    );
    const secondFetch = actions.fetchFilteredConversations(
      { commit, dispatch },
      dataToSend
    );

    await secondFetch;
    resolveFirstRequest({ data: dataReceived });
    await firstFetch;

    expect(
      commit.mock.calls.filter(
        ([mutation]) => mutation === 'SET_ALL_CONVERSATION'
      )
    ).toEqual([]);
    expect(
      commit.mock.calls.filter(
        ([mutation]) => mutation === 'CLEAR_LIST_LOADING_STATUS'
      )
    ).toEqual([['CLEAR_LIST_LOADING_STATUS', { error: true }]]);
  });

  it('invalidates an in-flight list response when status is mutated', async () => {
    let resolveListRequest;
    const listRequest = new Promise(resolve => {
      resolveListRequest = resolve;
    });

    commit.mockClear();
    dispatch.mockClear();
    axios.post
      .mockImplementationOnce(() => listRequest)
      .mockResolvedValueOnce({
        data: {
          payload: {
            conversation_id: 1,
            current_status: 'resolved',
            snoozed_until: null,
          },
        },
      });

    const listFetch = actions.fetchFilteredConversations(
      { commit, dispatch },
      dataToSend
    );
    await actions.toggleStatus(
      { commit, state: { allConversations: [] } },
      { conversationId: 1, status: 'resolved' }
    );

    resolveListRequest({ data: dataReceived });
    await listFetch;

    expect(commit.mock.calls).toEqual([
      ['SET_LIST_LOADING_STATUS'],
      ['CLEAR_LIST_LOADING_STATUS'],
      [
        'CHANGE_CONVERSATION_STATUS',
        {
          conversationId: 1,
          conversationType: 'conversation',
          status: 'resolved',
          snoozedUntil: null,
        },
      ],
    ]);
  });

  describe('#setConversationFilter', () => {
    it('commits the correct mutation and sets filter state', () => {
      const filters = [
        {
          attribute_key: 'status',
          filter_operator: 'equal_to',
          values: [{ id: 'snoozed', name: 'Snoozed' }],
          query_operator: 'and',
        },
      ];
      actions.setConversationFilters({ commit }, filters);
      expect(commit.mock.calls).toEqual([
        [types.SET_CONVERSATION_FILTERS, filters],
      ]);
    });
  });

  describe('#clearConversationFilter', () => {
    it('commits the correct mutation and clears filter state', () => {
      actions.clearConversationFilters({ commit });
      expect(commit.mock.calls).toEqual([[types.CLEAR_CONVERSATION_FILTERS]]);
    });
  });

  describe('#updateConversationLastActivity', () => {
    it('sends correct action', async () => {
      await actions.updateConversationLastActivity(
        { commit },
        { conversationId: 1, lastActivityAt: 12121212 }
      );
      expect(commit.mock.calls).toEqual([
        [
          'UPDATE_CONVERSATION_LAST_ACTIVITY',
          { conversationId: 1, lastActivityAt: 12121212 },
        ],
      ]);
    });
  });

  describe('#setChatSortFilter', () => {
    it('sends correct action', async () => {
      await actions.setChatSortFilter(
        { commit },
        { data: 'sort_on_created_at' }
      );
      expect(commit.mock.calls).toEqual([
        ['CHANGE_CHAT_SORT_FILTER', { data: 'sort_on_created_at' }],
      ]);
    });
  });
});

describe('#deleteMessage', () => {
  it('sends correct actions if API is success', async () => {
    const [conversationId, messageId] = [1, 1];
    axios.delete.mockResolvedValue({
      data: { id: 1, content: 'deleted' },
    });
    await actions.deleteMessage({ commit }, { conversationId, messageId });
    expect(commit.mock.calls).toEqual([
      [types.ADD_MESSAGE, { id: 1, content: 'deleted' }],
      [types.DELETE_CONVERSATION_ATTACHMENTS, { id: 1, content: 'deleted' }],
    ]);
  });
  it('sends no actions if API is error', async () => {
    const [conversationId, messageId] = [1, 1];
    axios.delete.mockRejectedValue({ message: 'Incorrect header' });
    await expect(
      actions.deleteMessage({ commit }, { conversationId, messageId })
    ).rejects.toThrow(Error);
    expect(commit.mock.calls).toEqual([]);
  });

  describe('#updateCustomAttributes', () => {
    it('update conversation custom attributes', async () => {
      axios.post.mockResolvedValue({
        data: { custom_attributes: { order_d: '1001', existing_key: 'value' } },
      });
      await actions.updateCustomAttributes(
        { commit },
        {
          conversationId: 1,
          customAttributes: { order_d: '1001' },
        }
      );
      expect(commit.mock.calls).toEqual([
        [
          types.UPDATE_CONVERSATION_CUSTOM_ATTRIBUTES,
          {
            conversationId: 1,
            customAttributes: { order_d: '1001', existing_key: 'value' },
          },
        ],
      ]);
    });

    it('delete conversation custom attributes', async () => {
      axios.post.mockResolvedValue({
        data: { custom_attributes: { existing_key: 'value' } },
      });
      await actions.deleteCustomAttributes(
        { commit },
        {
          conversationId: 1,
          customAttributes: ['order_d'],
        }
      );
      expect(commit.mock.calls).toEqual([
        [
          types.UPDATE_CONVERSATION_CUSTOM_ATTRIBUTES,
          {
            conversationId: 1,
            customAttributes: { existing_key: 'value' },
          },
        ],
      ]);
    });
  });

  describe('#updateCommunicationThreadLabels', () => {
    it('sends a change, not the whole list, and stores the labels the server answers with', async () => {
      const localCommit = vi.fn();
      const changeSpy = vi
        .spyOn(CommunicationThreadApi, 'changeLabels')
        .mockResolvedValue({ data: { payload: ['vip', 'card_only'] } });
      const wholeListSpy = vi.spyOn(CommunicationThreadApi, 'updateLabels');

      try {
        const labels = await actions.updateCommunicationThreadLabels(
          { commit: localCommit },
          { conversationId: 7, add: ['vip'] }
        );

        expect(changeSpy).toHaveBeenCalledWith(7, {
          add: ['vip'],
          remove: undefined,
        });
        expect(wholeListSpy).not.toHaveBeenCalled();
        expect(labels).toEqual(['vip', 'card_only']);
        expect(localCommit).toHaveBeenCalledWith(
          types.UPDATE_CONVERSATION,
          expect.objectContaining({ id: 7, labels: ['vip', 'card_only'] })
        );
      } finally {
        changeSpy.mockRestore();
        wholeListSpy.mockRestore();
      }
    });

    it('still sends the whole list when it is given one', async () => {
      const localCommit = vi.fn();
      const wholeListSpy = vi
        .spyOn(CommunicationThreadApi, 'updateLabels')
        .mockResolvedValue({ data: { payload: ['paid'] } });

      try {
        await actions.updateCommunicationThreadLabels(
          { commit: localCommit },
          { conversationId: 7, labels: ['paid'] }
        );

        expect(wholeListSpy).toHaveBeenCalledWith(7, ['paid']);
      } finally {
        wholeListSpy.mockRestore();
      }
    });
  });

  describe('#sendMessageWithData', () => {
    it('uses the communication thread endpoint when a thread id is present', async () => {
      const localCommit = vi.fn();
      const pendingMessage = {
        id: 'echo-1',
        conversation_id: 12,
        communication_thread_id: 99,
        message: 'Hello from thread',
      };
      const response = {
        data: {
          id: 501,
          conversation_id: 12,
          content: 'Hello from thread',
        },
      };
      const threadCreateSpy = vi
        .spyOn(CommunicationThreadApi, 'createMessage')
        .mockResolvedValue(response);
      const messageCreateSpy = vi
        .spyOn(MessageApi, 'create')
        .mockResolvedValue(response);

      try {
        await actions.sendMessageWithData(
          { commit: localCommit },
          pendingMessage
        );

        expect(threadCreateSpy).toHaveBeenCalledWith(99, pendingMessage);
        expect(messageCreateSpy).not.toHaveBeenCalled();
        expect(localCommit).toHaveBeenCalledWith(types.ADD_MESSAGE_TO_CHAT, {
          chatId: 99,
          message: expect.objectContaining({
            id: 'echo-1',
            status: 'progress',
          }),
        });
      } finally {
        threadCreateSpy.mockRestore();
        messageCreateSpy.mockRestore();
      }
    });

    it('sends an unlinked inbox template without conversation_id and tags the sent response with communication_thread_id', async () => {
      const localCommit = vi.fn();
      const pendingMessage = {
        id: 'echo-wa-996',
        echo_id: 'echo-wa-996',
        conversation_id: undefined,
        communicationThreadId: 14581,
        channelKey: 'inbox:199',
        targetInboxId: 199,
        inbox_id: 199,
        message: 'Missed call template',
        templateParams: { name: 'missed_call', language: 'ru' },
      };
      const response = {
        data: {
          id: 7001,
          echo_id: 'echo-wa-996',
          conversation_id: 29999,
          inbox_id: 199,
          content: 'Missed call template',
        },
      };
      const threadCreateSpy = vi
        .spyOn(CommunicationThreadApi, 'createMessage')
        .mockResolvedValue(response);

      try {
        await actions.sendMessageWithData(
          { commit: localCommit },
          pendingMessage
        );

        expect(threadCreateSpy).toHaveBeenCalledWith(
          14581,
          expect.objectContaining({
            channelKey: 'inbox:199',
            targetInboxId: 199,
            conversation_id: undefined,
          })
        );
        expect(localCommit).toHaveBeenCalledWith(types.ADD_MESSAGE_TO_CHAT, {
          chatId: 14581,
          message: expect.objectContaining({
            id: 7001,
            conversation_id: 29999,
            communication_thread_id: 14581,
            status: 'sent',
          }),
        });
      } finally {
        threadCreateSpy.mockRestore();
      }
    });

    it('reconciles realtime thread event with additional_attributes.echo_id followed by HTTP 200 into strictly 1 sent message', async () => {
      const thread = {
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
      };
      const state = { allConversations: [thread], attachments: {} };
      const localCommit = vi.fn((type, payload) => {
        if (mutations[type]) mutations[type](state, payload);
      });
      const localDispatch = vi.fn();

      let resolveHttp;
      const threadCreateSpy = vi
        .spyOn(CommunicationThreadApi, 'createMessage')
        .mockImplementation(
          () =>
            new Promise(resolve => {
              resolveHttp = resolve;
            })
        );

      const pendingMessage = {
        id: 'echo-rt-first',
        echo_id: 'echo-rt-first',
        conversation_id: undefined,
        communicationThreadId: 14581,
        channelKey: 'inbox:199',
        targetInboxId: 199,
        inbox_id: 199,
        content: 'First WhatsApp reply',
        message: 'First WhatsApp reply',
        message_type: 1,
        created_at: 1796315000,
      };

      try {
        const sendPromise = actions.sendMessageWithData(
          { commit: localCommit, dispatch: localDispatch, state },
          pendingMessage
        );

        expect(state.allConversations[0].messages).toHaveLength(1);
        expect(state.allConversations[0].messages[0]).toMatchObject({
          id: 'echo-rt-first',
          status: 'progress',
        });

        await actions.updateCommunicationThreadRealtime(
          { commit: localCommit, dispatch: localDispatch, state },
          {
            communication_thread_id: 14581,
            conversation_ids: [29280, 29999],
            channels: [
              thread.channels[0],
              {
                conversation_id: 29999,
                inbox_id: 199,
                channel: 'Channel::Whatsapp',
                channel_key: 'conversation:29999',
              },
            ],
            message: {
              id: 7101,
              conversation_id: 29999,
              inbox_id: 199,
              content: 'First WhatsApp reply',
              message_type: 1,
              status: 'sent',
              additional_attributes: { echo_id: 'echo-rt-first' },
              created_at: 1796315001,
            },
          }
        );

        expect(state.allConversations[0].messages).toHaveLength(1);
        expect(state.allConversations[0].messages[0]).toMatchObject({
          id: 7101,
          status: 'sent',
        });

        resolveHttp({
          data: {
            id: 7101,
            echo_id: 'echo-rt-first',
            conversation_id: 29999,
            inbox_id: 199,
            content: 'First WhatsApp reply',
            message_type: 1,
            status: 'sent',
            additional_attributes: { echo_id: 'echo-rt-first' },
            created_at: 1796315001,
          },
        });
        await sendPromise;

        expect(state.allConversations[0].messages).toHaveLength(1);
        expect(state.allConversations[0].messages[0]).toMatchObject({
          id: 7101,
          status: 'sent',
        });
      } finally {
        threadCreateSpy.mockRestore();
      }
    });

    it('reconciles an idempotent retry returning persisted DB message with additional_attributes.echo_id into strictly 1 sent message', async () => {
      const thread = {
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
        messages: [],
      };
      const state = { allConversations: [thread], attachments: {} };
      const localCommit = vi.fn((type, payload) => {
        if (mutations[type]) mutations[type](state, payload);
      });

      const pendingMessage = {
        id: 'echo-retry-db',
        echo_id: 'echo-retry-db',
        conversation_id: undefined,
        communicationThreadId: 14581,
        channelKey: 'inbox:199',
        targetInboxId: 199,
        inbox_id: 199,
        content: 'Retry me',
        message: 'Retry me',
        message_type: 1,
        created_at: 1796315100,
      };

      const threadCreateSpy = vi
        .spyOn(CommunicationThreadApi, 'createMessage')
        .mockRejectedValueOnce(new Error('Network Error'))
        .mockResolvedValueOnce({
          data: {
            id: 7102,
            conversation_id: 29999,
            inbox_id: 199,
            content: 'Retry me',
            message_type: 1,
            status: 'sent',
            additional_attributes: { echo_id: 'echo-retry-db' },
            created_at: 1796315101,
          },
        });

      try {
        await expect(
          actions.sendMessageWithData(
            { commit: localCommit, state },
            pendingMessage
          )
        ).rejects.toThrow('Network Error');

        expect(state.allConversations[0].messages).toHaveLength(1);
        expect(state.allConversations[0].messages[0]).toMatchObject({
          id: 'echo-retry-db',
          status: 'failed',
        });

        await actions.sendMessageWithData(
          { commit: localCommit, state },
          state.allConversations[0].messages[0]
        );

        expect(state.allConversations[0].messages).toHaveLength(1);
        expect(state.allConversations[0].messages[0]).toMatchObject({
          id: 7102,
          status: 'sent',
        });
      } finally {
        threadCreateSpy.mockRestore();
      }
    });

    it('does not append a false failed row when late HTTP network error rejects after realtime confirmation, while preserving genuine failures and delivery errors', async () => {
      const thread = {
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
        messages: [],
      };
      const state = { allConversations: [thread], attachments: {} };
      const localCommit = vi.fn((type, payload) => {
        if (mutations[type]) mutations[type](state, payload);
      });
      const localDispatch = vi.fn();

      let rejectFirstHttp;
      let rejectSecondHttp;
      let rejectDeliveryErrorHttp;
      const threadCreateSpy = vi
        .spyOn(CommunicationThreadApi, 'createMessage')
        .mockImplementationOnce(
          () =>
            new Promise((_resolve, reject) => {
              rejectFirstHttp = reject;
            })
        )
        .mockImplementationOnce(
          () =>
            new Promise((_resolve, reject) => {
              rejectSecondHttp = reject;
            })
        )
        .mockImplementationOnce(
          () =>
            new Promise((_resolve, reject) => {
              rejectDeliveryErrorHttp = reject;
            })
        );

      try {
        // 1) Realtime confirms with top-level echo_id, then HTTP rejects with network error
        const firstSend = actions.sendMessageWithData(
          { commit: localCommit, dispatch: localDispatch, state },
          {
            id: 'echo-late-net-1',
            echo_id: 'echo-late-net-1',
            conversation_id: 29280,
            communicationThreadId: 14581,
            inbox_id: 194,
            content: 'Confirmed via realtime',
            message_type: 1,
            created_at: 1796315200,
          }
        );

        await actions.addMessage(
          { commit: localCommit, state, rootGetters: {} },
          {
            id: 7103,
            echo_id: 'echo-late-net-1',
            conversation_id: 29280,
            inbox_id: 194,
            content: 'Confirmed via realtime',
            message_type: 1,
            status: 'sent',
            created_at: 1796315201,
          }
        );

        rejectFirstHttp(new Error('Network Error'));
        const resolved = await firstSend;

        expect(resolved).toMatchObject({ id: 7103, status: 'sent' });
        expect(state.allConversations[0].messages).toHaveLength(1);
        expect(state.allConversations[0].messages[0]).toMatchObject({
          id: 7103,
          status: 'sent',
        });

        // 2) Realtime thread event confirms via additional_attributes.echo_id on unlinked inbox, then HTTP rejects
        const secondSend = actions.sendMessageWithData(
          { commit: localCommit, dispatch: localDispatch, state },
          {
            id: 'echo-late-net-2',
            echo_id: 'echo-late-net-2',
            conversation_id: undefined,
            communicationThreadId: 14581,
            channelKey: 'inbox:199',
            targetInboxId: 199,
            inbox_id: 199,
            content: 'Confirmed via thread realtime',
            message_type: 1,
            created_at: 1796315210,
          }
        );

        await actions.updateCommunicationThreadRealtime(
          { commit: localCommit, dispatch: localDispatch, state },
          {
            communication_thread_id: 14581,
            conversation_ids: [29280, 29999],
            channels: [
              thread.channels[0],
              {
                conversation_id: 29999,
                inbox_id: 199,
                channel_key: 'conversation:29999',
              },
            ],
            message: {
              id: 7104,
              conversation_id: 29999,
              inbox_id: 199,
              content: 'Confirmed via thread realtime',
              message_type: 1,
              status: 'sent',
              additional_attributes: { echo_id: 'echo-late-net-2' },
              created_at: 1796315211,
            },
          }
        );

        rejectSecondHttp(new Error('timeout of 10000ms exceeded'));
        await secondSend;

        expect(state.allConversations[0].messages).toHaveLength(2);
        expect(
          state.allConversations[0].messages.map(m => ({
            id: m.id,
            status: m.status,
          }))
        ).toEqual([
          { id: 7103, status: 'sent' },
          { id: 7104, status: 'sent' },
        ]);

        // 3) Provider delivery error after confirmation is preserved, and late HTTP error does not overwrite it
        const thirdSend = actions.sendMessageWithData(
          { commit: localCommit, dispatch: localDispatch, state },
          {
            id: 'echo-delivery-err',
            echo_id: 'echo-delivery-err',
            conversation_id: 29999,
            communicationThreadId: 14581,
            inbox_id: 199,
            content: 'Provider rejected',
            message_type: 1,
            created_at: 1796315220,
          }
        );

        await actions.addMessage(
          { commit: localCommit, state, rootGetters: {} },
          {
            id: 7105,
            conversation_id: 29999,
            inbox_id: 199,
            content: 'Provider rejected',
            message_type: 1,
            status: 'failed',
            additional_attributes: { echo_id: 'echo-delivery-err' },
            content_attributes: { external_error: 'WhatsApp 131047' },
            created_at: 1796315221,
          }
        );

        rejectDeliveryErrorHttp(new Error('Network Error'));
        await expect(thirdSend).rejects.toThrow('Network Error');

        expect(state.allConversations[0].messages).toHaveLength(3);
        expect(state.allConversations[0].messages[2]).toMatchObject({
          id: 7105,
          status: 'failed',
          content_attributes: { external_error: 'WhatsApp 131047' },
        });
      } finally {
        threadCreateSpy.mockRestore();
      }
    });

    it('reconciles two identical texts with distinct echo_ids confirmed in reverse order without leaking to sibling thread or regular chat', async () => {
      const targetThread = {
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
        messages: [],
      };
      const siblingThread = {
        id: 14582,
        is_communication_thread: true,
        conversation_ids: [29281],
        channels: [
          {
            conversation_id: 29281,
            inbox_id: 194,
            channel_key: 'conversation:29281',
          },
        ],
        messages: [],
      };
      const regularVoiceChat = {
        id: 29280,
        is_communication_thread: false,
        inbox_id: 194,
        messages: [],
      };
      const state = {
        allConversations: [targetThread, siblingThread, regularVoiceChat],
        attachments: {},
      };
      const localCommit = vi.fn((type, payload) => {
        if (mutations[type]) mutations[type](state, payload);
      });
      const localDispatch = vi.fn();

      let resolveFirst;
      let resolveSecond;
      const threadCreateSpy = vi
        .spyOn(CommunicationThreadApi, 'createMessage')
        .mockImplementationOnce(
          () =>
            new Promise(resolve => {
              resolveFirst = resolve;
            })
        )
        .mockImplementationOnce(
          () =>
            new Promise(resolve => {
              resolveSecond = resolve;
            })
        );

      try {
        const firstSend = actions.sendMessageWithData(
          { commit: localCommit, dispatch: localDispatch, state },
          {
            id: 'echo-same-1',
            echo_id: 'echo-same-1',
            conversation_id: undefined,
            communicationThreadId: 14581,
            channelKey: 'inbox:199',
            targetInboxId: 199,
            inbox_id: 199,
            content: 'Identical text',
            message_type: 1,
            created_at: 1796315300,
          }
        );
        const secondSend = actions.sendMessageWithData(
          { commit: localCommit, dispatch: localDispatch, state },
          {
            id: 'echo-same-2',
            echo_id: 'echo-same-2',
            conversation_id: undefined,
            communicationThreadId: 14581,
            channelKey: 'inbox:199',
            targetInboxId: 199,
            inbox_id: 199,
            content: 'Identical text',
            message_type: 1,
            created_at: 1796315301,
          }
        );

        expect(state.allConversations[0].messages).toHaveLength(2);

        // Confirm second message FIRST via persisted additional_attributes.echo_id
        resolveSecond({
          data: {
            id: 7202,
            conversation_id: 29999,
            inbox_id: 199,
            content: 'Identical text',
            message_type: 1,
            status: 'sent',
            additional_attributes: { echo_id: 'echo-same-2' },
            created_at: 1796315302,
          },
        });
        await secondSend;

        expect(
          state.allConversations[0].messages.map(m => ({
            id: m.id,
            status: m.status,
          }))
        ).toEqual([
          { id: 'echo-same-1', status: 'progress' },
          { id: 7202, status: 'sent' },
        ]);

        // Confirm first message SECOND via persisted additional_attributes.echo_id
        resolveFirst({
          data: {
            id: 7201,
            conversation_id: 29999,
            inbox_id: 199,
            content: 'Identical text',
            message_type: 1,
            status: 'sent',
            additional_attributes: { echo_id: 'echo-same-1' },
            created_at: 1796315301,
          },
        });
        await firstSend;

        expect(state.allConversations[0].messages).toHaveLength(2);
        expect(
          state.allConversations[0].messages.map(m => ({
            id: m.id,
            status: m.status,
          }))
        ).toEqual([
          { id: 7201, status: 'sent' },
          { id: 7202, status: 'sent' },
        ]);
        expect(state.allConversations[1].messages).toHaveLength(0);
        expect(state.allConversations[2].messages).toHaveLength(0);
      } finally {
        threadCreateSpy.mockRestore();
      }
    });

    it('replaces a local HTTP-timeout failed row with sent when realtime without source_id or history fetch confirms the message', async () => {
      const thread = {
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
        messages: [],
      };
      const state = { allConversations: [thread], attachments: {} };
      const localCommit = vi.fn((type, payload) => {
        if (mutations[type]) mutations[type](state, payload);
      });
      const localDispatch = vi.fn();

      const threadCreateSpy = vi
        .spyOn(CommunicationThreadApi, 'createMessage')
        .mockRejectedValueOnce(new Error('timeout of 15000ms exceeded'))
        .mockRejectedValueOnce(new Error('timeout of 15000ms exceeded'));

      try {
        await expect(
          actions.sendMessageWithData(
            { commit: localCommit, dispatch: localDispatch, state },
            {
              id: 'echo-timeout-rt',
              echo_id: 'echo-timeout-rt',
              conversation_id: undefined,
              communicationThreadId: 14581,
              channelKey: 'inbox:199',
              targetInboxId: 199,
              inbox_id: 199,
              content: 'Timeout then realtime',
              message_type: 1,
              created_at: 1796316000,
            }
          )
        ).rejects.toThrow('timeout of 15000ms exceeded');

        expect(state.allConversations[0].messages).toHaveLength(1);
        expect(state.allConversations[0].messages[0]).toMatchObject({
          id: 'echo-timeout-rt',
          status: 'failed',
        });

        await actions.updateCommunicationThreadRealtime(
          { commit: localCommit, dispatch: localDispatch, state },
          {
            communication_thread_id: 14581,
            conversation_ids: [29280, 29999],
            channels: [
              thread.channels[0],
              {
                conversation_id: 29999,
                inbox_id: 199,
                channel_key: 'conversation:29999',
              },
            ],
            message: {
              id: 7301,
              conversation_id: 29999,
              communication_thread_id: 14581,
              inbox_id: 199,
              content: 'Timeout then realtime',
              message_type: 1,
              status: 'sent',
              source_id: null,
              additional_attributes: { echo_id: 'echo-timeout-rt' },
              created_at: 1796316001,
            },
          }
        );

        expect(state.allConversations[0].messages).toHaveLength(1);
        expect(state.allConversations[0].messages[0]).toMatchObject({
          id: 7301,
          status: 'sent',
        });

        await expect(
          actions.sendMessageWithData(
            { commit: localCommit, dispatch: localDispatch, state },
            {
              id: 'echo-timeout-history',
              echo_id: 'echo-timeout-history',
              conversation_id: 29999,
              communicationThreadId: 14581,
              channelKey: 'conversation:29999',
              targetInboxId: 199,
              inbox_id: 199,
              content: 'Timeout then history',
              message_type: 1,
              created_at: 1796316010,
            }
          )
        ).rejects.toThrow('timeout of 15000ms exceeded');

        mutations[types.SET_PREVIOUS_CONVERSATIONS](state, {
          id: 14581,
          conversationType: 'communication_thread',
          data: [
            {
              id: 7302,
              conversation_id: 29999,
              inbox_id: 199,
              content: 'Timeout then history',
              message_type: 1,
              status: 'sent',
              source_id: 'wamid.7302',
              additional_attributes: { echo_id: 'echo-timeout-history' },
              created_at: 1796316011,
            },
          ],
        });

        const historyConfirmed = state.allConversations[0].messages.find(
          m => m.id === 7302
        );
        expect(historyConfirmed).toMatchObject({
          id: 7302,
          status: 'sent',
          source_id: 'wamid.7302',
        });
        expect(historyConfirmed.meta).toBeUndefined();
      } finally {
        threadCreateSpy.mockRestore();
      }
    });

    it('preserves persisted failed status from idempotent HTTP 200 retry so the next Retry routes to MessageApi.retry', async () => {
      const thread = {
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
        messages: [],
      };
      const state = { allConversations: [thread], attachments: {} };
      const localCommit = vi.fn((type, payload) => {
        if (mutations[type]) mutations[type](state, payload);
      });
      const localDispatch = vi.fn();

      const persistedFailedResponse = {
        data: {
          id: 7310,
          conversation_id: 29999,
          inbox_id: 199,
          content: 'Template retry',
          message_type: 1,
          status: 'failed',
          content_attributes: { external_error: 'Recipient blocked' },
          additional_attributes: { echo_id: 'echo-idempotent-failed' },
          created_at: 1796316101,
        },
      };

      const threadCreateSpy = vi
        .spyOn(CommunicationThreadApi, 'createMessage')
        .mockRejectedValueOnce(new Error('Network Error'))
        .mockResolvedValueOnce(persistedFailedResponse);
      const retrySpy = vi.spyOn(MessageApi, 'retry').mockResolvedValueOnce({
        data: {
          ...persistedFailedResponse.data,
          status: 'sent',
          source_id: 'wamid.7310',
          content_attributes: {},
        },
      });

      const initialPending = {
        id: 'echo-idempotent-failed',
        echo_id: 'echo-idempotent-failed',
        conversation_id: undefined,
        communicationThreadId: 14581,
        channelKey: 'inbox:199',
        targetInboxId: 199,
        inbox_id: 199,
        content: 'Template retry',
        message_type: 1,
        created_at: 1796316100,
      };

      try {
        // Attempt 1: network response lost
        await expect(
          actions.sendMessageWithData(
            { commit: localCommit, dispatch: localDispatch, state },
            initialPending
          )
        ).rejects.toThrow('Network Error');

        // Attempt 2: idempotent POST retry returns HTTP 200 with persisted status="failed" + external_error
        await actions.sendMessageWithData(
          { commit: localCommit, dispatch: localDispatch, state },
          state.allConversations[0].messages[0]
        );

        expect(state.allConversations[0].messages).toHaveLength(1);
        expect(state.allConversations[0].messages[0]).toMatchObject({
          id: 7310,
          conversation_id: 29999,
          status: 'failed',
          content_attributes: { external_error: 'Recipient blocked' },
        });

        // Attempt 3: clicking Retry on the persisted failed row calls MessageApi.retry, NOT createMessage
        await actions.sendMessageWithData(
          { commit: localCommit, dispatch: localDispatch, state },
          {
            ...state.allConversations[0].messages[0],
            communication_thread_id: 14581,
          }
        );

        expect(threadCreateSpy).toHaveBeenCalledTimes(2);
        expect(retrySpy).toHaveBeenCalledTimes(1);
        expect(retrySpy).toHaveBeenCalledWith(29999, 7310);
        expect(state.allConversations[0].messages).toHaveLength(1);
        expect(state.allConversations[0].messages[0]).toMatchObject({
          id: 7310,
          status: 'sent',
          source_id: 'wamid.7310',
        });
      } finally {
        threadCreateSpy.mockRestore();
        retrySpy.mockRestore();
      }
    });

    it('does not let a stale ordinary conversation sent copy hide a real HTTP 422 failure on the open thread', async () => {
      const staleOrdinaryConversation = {
        id: 29999,
        is_communication_thread: false,
        messages: [
          {
            id: 7401,
            conversation_id: 29999,
            inbox_id: 199,
            content: 'Retry me',
            message_type: 1,
            status: 'sent',
            additional_attributes: { echo_id: 'echo-thread-422' },
            created_at: 1796316200,
          },
        ],
      };
      const openThread = {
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
            id: 7401,
            conversation_id: 29999,
            communication_thread_id: 14581,
            inbox_id: 199,
            content: 'Retry me',
            message_type: 1,
            status: 'failed',
            content_attributes: { external_error: 'Provider rejected' },
            additional_attributes: { echo_id: 'echo-thread-422' },
            created_at: 1796316200,
          },
        ],
      };
      // Stale ordinary conversation appears BEFORE the open thread in allConversations
      const state = {
        allConversations: [staleOrdinaryConversation, openThread],
        attachments: {},
      };
      const localCommit = vi.fn((type, payload) => {
        if (mutations[type]) mutations[type](state, payload);
      });
      const localDispatch = vi.fn();

      const retryError = {
        response: { status: 422, data: { error: 'Cannot retry message' } },
      };
      const retrySpy = vi
        .spyOn(MessageApi, 'retry')
        .mockRejectedValueOnce(retryError);

      try {
        await expect(
          actions.sendMessageWithData(
            { commit: localCommit, dispatch: localDispatch, state },
            openThread.messages[0]
          )
        ).rejects.toBe(retryError);

        expect(openThread.messages).toHaveLength(1);
        expect(openThread.messages[0]).toMatchObject({
          id: 7401,
          status: 'failed',
          meta: { error: 'Cannot retry message' },
        });
      } finally {
        retrySpy.mockRestore();
      }
    });

    it('preserves server ID 1001 during realtime confirm and in-flight list refresh when generated echo_id is all-numeric 222222224222', async () => {
      const existingThread = {
        id: 14581,
        is_communication_thread: true,
        status: 'open',
        updated_at: 1796316290,
        last_activity_at: 1796316290,
        conversation_ids: [29280, 29999],
        channels: [
          {
            conversation_id: 29999,
            inbox_id: 199,
            channel_key: 'conversation:29999',
          },
        ],
        messages: [],
      };
      const state = {
        selectedChatId: 14581,
        selectedChatType: 'communication_thread',
        allConversations: [existingThread],
        attachments: {},
        conversationFilters: { status: 'open', assigneeType: 'all', page: 1 },
      };
      const rootState = {
        conversations: state,
      };
      const localCommit = vi.fn((type, payload) => {
        if (mutations[type]) mutations[type](state, payload);
      });
      const localDispatch = vi.fn();

      let resolveListFetch;
      const listFetchSpy = vi
        .spyOn(CommunicationThreadApi, 'get')
        .mockImplementationOnce(
          () =>
            new Promise(resolve => {
              resolveListFetch = resolve;
            })
        );
      const sidebarSpy = vi
        .spyOn(CommunicationThreadApi, 'sidebarUnreadCounts')
        .mockResolvedValue({ data: { counts: {} } });
      let resolvePost;
      const threadCreateSpy = vi
        .spyOn(CommunicationThreadApi, 'createMessage')
        .mockImplementationOnce(
          () =>
            new Promise(resolve => {
              resolvePost = resolve;
            })
        );

      try {
        const listPromise = actions.fetchCommunicationThreads({
          commit: localCommit,
          dispatch: localDispatch,
          state,
          rootState,
        });

        const sendPromise = actions.sendMessageWithData(
          { commit: localCommit, dispatch: localDispatch, state },
          {
            id: '222222224222',
            echo_id: '222222224222',
            conversation_id: 29999,
            communicationThreadId: 14581,
            channelKey: 'conversation:29999',
            targetInboxId: 199,
            inbox_id: 199,
            content: 'Numeric echo_id message',
            message_type: 1,
            created_at: 1796316300,
          }
        );

        const serverConfirmedMessage = {
          id: 1001,
          conversation_id: 29999,
          communication_thread_id: 14581,
          inbox_id: 199,
          content: 'Numeric echo_id message',
          message_type: 1,
          status: 'sent',
          additional_attributes: { echo_id: '222222224222' },
          created_at: 1796316301,
        };

        await actions.updateCommunicationThreadRealtime(
          { commit: localCommit, dispatch: localDispatch, state },
          {
            id: 14581,
            communication_thread_id: 14581,
            updated_at: 1796316301,
            last_activity_at: 1796316301,
            conversation_ids: [29280, 29999],
            channels: existingThread.channels,
            last_non_activity_message: serverConfirmedMessage,
            message: serverConfirmedMessage,
          }
        );

        resolveListFetch({
          data: {
            data: {
              meta: {},
              payload: [
                {
                  id: 14581,
                  is_communication_thread: true,
                  status: 'open',
                  updated_at: 1796316290,
                  last_activity_at: 1796316290,
                  conversation_ids: [29280, 29999],
                  channels: existingThread.channels,
                  messages: [],
                },
              ],
            },
          },
        });
        await listPromise;

        const refreshedThread = state.allConversations.find(
          chat => chat.id === 14581
        );
        expect(refreshedThread.messages).toHaveLength(1);
        expect(refreshedThread.messages[0]).toMatchObject({
          id: 1001,
          status: 'sent',
        });
        expect(refreshedThread.last_non_activity_message).toMatchObject({
          id: 1001,
          status: 'sent',
        });

        resolvePost({ data: serverConfirmedMessage });
        await sendPromise;

        expect(refreshedThread.messages).toHaveLength(1);
        expect(refreshedThread.messages[0]).toMatchObject({
          id: 1001,
          status: 'sent',
        });
      } finally {
        listFetchSpy.mockRestore();
        sidebarSpy.mockRestore();
        threadCreateSpy.mockRestore();
      }
    });

    it('uses server ID 1000 (never temporary numeric echo_id 222222224222) as reconnect cursor and reconciles 1001/sent cleanly', async () => {
      const serverMsg1000 = {
        id: 1000,
        conversation_id: 29999,
        inbox_id: 199,
        content: 'Previous persisted message',
        message_type: 1,
        status: 'read',
        created_at: 1796316000,
      };
      const localFailedNumericEcho = {
        id: '222222224222',
        echo_id: '222222224222',
        conversation_id: 29999,
        communicationThreadId: 14581,
        inbox_id: 199,
        content: 'Lost HTTP response message',
        message_type: 1,
        status: 'failed',
        created_at: 1796316010,
      };
      const state = {
        selectedChatId: 14581,
        selectedChatType: 'communication_thread',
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
            messages: [serverMsg1000, localFailedNumericEcho],
            last_non_activity_message: localFailedNumericEcho,
          },
        ],
        syncConversationsMessages: {},
        attachments: {},
      };
      const localCommit = vi.fn((type, payload) => {
        if (mutations[type]) mutations[type](state, payload);
      });
      const localDispatch = vi.fn().mockResolvedValue();

      const messagesSpy = vi
        .spyOn(CommunicationThreadApi, 'messages')
        .mockResolvedValueOnce({
          data: {
            meta: {
              channels: state.allConversations[0].channels,
            },
            payload: [
              {
                id: 1001,
                conversation_id: 29999,
                inbox_id: 199,
                content: 'Lost HTTP response message',
                message_type: 1,
                status: 'sent',
                additional_attributes: { echo_id: '222222224222' },
                created_at: 1796316011,
              },
            ],
          },
        });

      try {
        await actions.setConversationLastMessageId(
          { commit: localCommit, state },
          { conversationId: 14581, conversationType: 'communication_thread' }
        );
        expect(
          state.syncConversationsMessages['communication_thread:14581']
        ).toBe(1000);

        await actions.syncActiveConversationMessages(
          {
            commit: localCommit,
            dispatch: localDispatch,
            state,
            rootState: {},
          },
          { conversationId: 14581, conversationType: 'communication_thread' }
        );

        expect(messagesSpy).toHaveBeenCalledTimes(1);
        expect(messagesSpy).toHaveBeenCalledWith(14581, {
          after: 1000,
          include_history: true,
        });
        expect(state.allConversations[0].messages).toHaveLength(2);
        expect(state.allConversations[0].messages.map(m => m.id)).toEqual([
          1000, 1001,
        ]);
        expect(state.allConversations[0].messages[1]).toMatchObject({
          id: 1001,
          status: 'sent',
          additional_attributes: { echo_id: '222222224222' },
        });
      } finally {
        messagesSpy.mockRestore();
      }
    });

    it('ignores a stale numeric temporary echo_id stored cursor and still fetches after=1000 on reconnect', async () => {
      const serverMsg1000 = {
        id: 1000,
        conversation_id: 29999,
        inbox_id: 199,
        content: 'Persisted',
        message_type: 1,
        status: 'read',
        created_at: 1796316000,
      };
      const pendingNumericEcho = {
        id: '222222224222',
        echo_id: '222222224222',
        conversation_id: 29999,
        inbox_id: 199,
        content: 'Still in progress locally',
        message_type: 1,
        status: 'progress',
        created_at: 1796316010,
      };
      const state = {
        selectedChatId: 14581,
        selectedChatType: 'communication_thread',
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
            messages: [serverMsg1000, pendingNumericEcho],
          },
        ],
        syncConversationsMessages: {
          'communication_thread:14581': '222222224222',
        },
        attachments: {},
      };
      const localCommit = vi.fn((type, payload) => {
        if (mutations[type]) mutations[type](state, payload);
      });
      const localDispatch = vi.fn().mockResolvedValue();

      const messagesSpy = vi
        .spyOn(CommunicationThreadApi, 'messages')
        .mockResolvedValueOnce({
          data: {
            meta: { channels: state.allConversations[0].channels },
            payload: [
              {
                id: 1001,
                conversation_id: 29999,
                inbox_id: 199,
                content: 'Still in progress locally',
                message_type: 1,
                status: 'sent',
                additional_attributes: { echo_id: '222222224222' },
                created_at: 1796316011,
              },
            ],
          },
        });

      try {
        await actions.syncActiveConversationMessages(
          {
            commit: localCommit,
            dispatch: localDispatch,
            state,
            rootState: {},
          },
          { conversationId: 14581, conversationType: 'communication_thread' }
        );

        expect(messagesSpy).toHaveBeenCalledTimes(1);
        expect(messagesSpy).toHaveBeenCalledWith(14581, {
          after: 1000,
          include_history: true,
        });
        expect(state.allConversations[0].messages.map(m => m.id)).toEqual([
          1000, 1001,
        ]);
      } finally {
        messagesSpy.mockRestore();
      }
    });

    it('adds attachment to open SharedFiles on idempotent HTTP 200 with delivered/read status while excluding failed', async () => {
      const state = {
        selectedChatId: 14581,
        selectedChatType: 'communication_thread',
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
          {
            id: 29999,
            is_communication_thread: false,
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
      const localCommit = vi.fn((type, payload) => {
        if (mutations[type]) mutations[type](state, payload);
      });

      const threadCreateSpy = vi
        .spyOn(CommunicationThreadApi, 'createMessage')
        .mockResolvedValueOnce({
          data: {
            id: 1020,
            conversation_id: 29999,
            inbox_id: 199,
            message_type: 1,
            status: 'delivered',
            additional_attributes: { echo_id: 'echo-att-delivered' },
            created_at: 1796316100,
            attachments: [
              {
                id: 901,
                message_id: 1020,
                file_type: 'image',
                data_url: 'https://example.com/901.png',
              },
            ],
          },
        })
        .mockResolvedValueOnce({
          data: {
            id: 1021,
            conversation_id: 29999,
            inbox_id: 199,
            message_type: 1,
            status: 'read',
            additional_attributes: { echo_id: 'echo-att-read' },
            created_at: 1796316105,
            attachments: [
              {
                id: 902,
                message_id: 1021,
                file_type: 'file',
                data_url: 'https://example.com/902.pdf',
              },
            ],
          },
        })
        .mockResolvedValueOnce({
          data: {
            id: 1022,
            conversation_id: 29999,
            inbox_id: 199,
            message_type: 1,
            status: 'failed',
            content_attributes: { external_error: 'Provider rejected' },
            additional_attributes: { echo_id: 'echo-att-failed' },
            created_at: 1796316110,
            attachments: [
              {
                id: 903,
                message_id: 1022,
                file_type: 'file',
                data_url: 'https://example.com/903.pdf',
              },
            ],
          },
        });

      try {
        await actions.sendMessageWithData(
          { commit: localCommit, state },
          {
            id: 'echo-att-delivered',
            echo_id: 'echo-att-delivered',
            conversation_id: 29999,
            communicationThreadId: 14581,
            inbox_id: 199,
            message_type: 1,
            created_at: 1796316100,
          }
        );
        await actions.sendMessageWithData(
          { commit: localCommit, state },
          {
            id: 'echo-att-read',
            echo_id: 'echo-att-read',
            conversation_id: 29999,
            communicationThreadId: 14581,
            inbox_id: 199,
            message_type: 1,
            created_at: 1796316105,
          }
        );
        await actions.sendMessageWithData(
          { commit: localCommit, state },
          {
            id: 'echo-att-failed',
            echo_id: 'echo-att-failed',
            conversation_id: 29999,
            communicationThreadId: 14581,
            inbox_id: 199,
            message_type: 1,
            created_at: 1796316110,
          }
        );

        expect(
          state.attachments['communication_thread:14581'].map(item => item.id)
        ).toEqual([901, 902]);
        expect(state.attachmentTotals['communication_thread:14581']).toBe(2);
        expect(
          state.attachments['conversation:29999'].map(item => item.id)
        ).toEqual([901, 902]);
        expect(state.attachmentTotals['conversation:29999']).toBe(2);
      } finally {
        threadCreateSpy.mockRestore();
      }
    });

    it('keeps persisted message 1001 intact during delivery retry when another message 1002 with the same text and no echo_id arrives', async () => {
      const persistedFailed1001 = {
        id: 1001,
        conversation_id: 29999,
        communication_thread_id: 14581,
        inbox_id: 199,
        content: 'Same text',
        message_type: 1,
        status: 'failed',
        content_attributes: { external_error: 'Temporary failure' },
        created_at: 1796316200,
      };
      const state = {
        selectedChatId: 14581,
        selectedChatType: 'communication_thread',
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
            messages: [persistedFailed1001],
            last_non_activity_message: persistedFailed1001,
          },
          {
            id: 29999,
            is_communication_thread: false,
            messages: [persistedFailed1001],
            last_non_activity_message: persistedFailed1001,
          },
        ],
        attachments: {},
      };
      const localCommit = vi.fn((type, payload) => {
        if (mutations[type]) mutations[type](state, payload);
      });

      let resolveRetry;
      const retrySpy = vi.spyOn(MessageApi, 'retry').mockImplementationOnce(
        () =>
          new Promise(resolve => {
            resolveRetry = resolve;
          })
      );

      try {
        const retryPromise = actions.sendMessageWithData(
          { commit: localCommit, state },
          persistedFailed1001
        );

        await actions.addMessage(
          { commit: localCommit, state, rootGetters: {} },
          {
            id: 1002,
            conversation_id: 29999,
            inbox_id: 199,
            content: 'Same text',
            message_type: 1,
            status: 'sent',
            created_at: 1796316202,
          }
        );

        expect(state.allConversations[0].messages.map(m => m.id)).toEqual([
          1001, 1002,
        ]);
        expect(state.allConversations[0].messages[0].status).toBe('progress');
        expect(state.allConversations[0].messages[1].status).toBe('sent');
        expect(state.allConversations[1].messages.map(m => m.id)).toEqual([
          1001, 1002,
        ]);

        resolveRetry({
          data: {
            ...persistedFailed1001,
            status: 'sent',
            content_attributes: {},
          },
        });
        await retryPromise;

        expect(state.allConversations[0].messages.map(m => m.id)).toEqual([
          1001, 1002,
        ]);
        expect(state.allConversations[0].messages[0].status).toBe('sent');
      } finally {
        retrySpy.mockRestore();
      }
    });
  });
});

describe('#addMentions', () => {
  it('does not send mutations if the view is not mentions', () => {
    actions.addMentions(
      { commit, dispatch, rootState: { route: { name: 'home' } } },
      { id: 1 }
    );
    expect(commit.mock.calls).toEqual([]);
    expect(dispatch.mock.calls).toEqual([]);
  });

  it('send mutations if the view is mentions', () => {
    actions.addMentions(
      {
        dispatch,
        rootState: { route: { name: 'conversation_mentions' } },
      },
      { id: 1, meta: { sender: { id: 1 } } }
    );
    expect(dispatch.mock.calls).toEqual([
      ['updateConversation', { id: 1, meta: { sender: { id: 1 } } }],
    ]);
  });

  it('#syncActiveConversationMessages', async () => {
    const conversations = [
      {
        id: 1,
        messages: [
          {
            id: 1,
            content: 'Hello',
          },
        ],
        meta: { sender: { id: 1, name: 'john-doe' } },
        inbox_id: 1,
      },
    ];
    axios.get.mockResolvedValue({
      data: {
        payload: [{ id: 2, content: 'Welcome' }],
        meta: {
          agent_last_seen_at: '2023-04-20T05:22:42.990Z',
        },
      },
    });
    await actions.syncActiveConversationMessages(
      {
        commit,
        dispatch,
        state: {
          allConversations: conversations,
          syncConversationsMessages: {
            1: 1,
          },
        },
      },
      { conversationId: 1 }
    );
    expect(commit.mock.calls).toEqual([
      [
        'conversationMetadata/SET_CONVERSATION_METADATA',
        {
          id: 1,
          data: {
            agent_last_seen_at: '2023-04-20T05:22:42.990Z',
          },
        },
      ],
      [
        types.SET_PREVIOUS_CONVERSATIONS,
        {
          id: 1,
          data: [{ id: 2, content: 'Welcome' }],
        },
      ],
      [
        'SET_LAST_MESSAGE_ID_FOR_SYNC_CONVERSATION',
        { conversationId: 1, messageId: null },
      ],
    ]);
  });

  it('#syncActiveConversationMessages forwards updated status on already-loaded messages', async () => {
    const conversations = [
      {
        id: 42,
        is_communication_thread: true,
        messages: [
          {
            id: 501,
            content: 'Outbound',
            message_type: 1,
            status: 'sent',
            source_id: 'wamid.501',
          },
        ],
        meta: { sender: { id: 1, name: 'Customer' } },
      },
    ];
    axios.get.mockResolvedValue({
      data: {
        payload: [
          {
            id: 501,
            content: 'Outbound',
            message_type: 1,
            status: 'read',
            source_id: 'wamid.501',
          },
        ],
        meta: { channels: [] },
      },
    });
    await actions.syncActiveConversationMessages(
      {
        commit,
        dispatch,
        state: {
          allConversations: conversations,
          syncConversationsMessages: {},
        },
      },
      { conversationId: 42, conversationType: 'communication_thread' }
    );
    expect(commit).toHaveBeenCalledWith(types.SET_PREVIOUS_CONVERSATIONS, {
      id: 42,
      conversationType: 'communication_thread',
      data: [
        {
          id: 501,
          content: 'Outbound',
          message_type: 1,
          status: 'read',
          source_id: 'wamid.501',
        },
      ],
    });
  });

  it('#setConversationLastMessageId keeps the last persisted numeric message id even when outgoing messages are unsettled', async () => {
    const messages = [
      { id: 1, message_type: 1, status: 'sent' },
      {
        id: 'temp-echo',
        echo_id: 'temp-echo',
        message_type: 1,
        status: 'progress',
      },
    ];
    await actions.setConversationLastMessageId(
      {
        commit,
        state: {
          allConversations: [
            {
              id: 7,
              is_communication_thread: true,
              messages,
            },
          ],
        },
      },
      { conversationId: 7, conversationType: 'communication_thread' }
    );
    expect(commit).toHaveBeenCalledWith(
      types.SET_LAST_MESSAGE_ID_IN_SYNC_CONVERSATION,
      {
        conversationId: 7,
        conversationType: 'communication_thread',
        messageId: 1,
      }
    );
  });

  it('#reconcileConversationList merges page 1 via SET_ALL_CONVERSATION without toggling loading status', async () => {
    axios.get.mockResolvedValue({
      data: {
        data: {
          payload: [
            {
              id: 344,
              channels: [],
              meta: { sender: { id: 696, name: 'Customer' } },
              last_non_activity_message: {
                id: 901,
                message_type: 1,
                status: 'read',
                source_id: 'wamid.901',
                created_at: 1710000100,
              },
            },
          ],
          meta: {},
        },
      },
    });
    await actions.reconcileConversationList(
      {
        commit,
        dispatch,
        state: {
          conversationFilters: { status: 'open', page: 3 },
          deletionRevision: 0,
          deletionScope: null,
        },
        rootState: {
          route: { fullPath: '/app/accounts/1/communication_threads' },
        },
      },
      {
        communicationThreadMode: true,
        expectedRouteFullPath: '/app/accounts/1/communication_threads',
      }
    );

    expect(commit).not.toHaveBeenCalledWith(types.SET_LIST_LOADING_STATUS);
    expect(commit).not.toHaveBeenCalledWith(
      types.REPLACE_ALL_CONVERSATION,
      expect.anything()
    );
    expect(commit).toHaveBeenCalledWith(
      types.SET_ALL_CONVERSATION,
      expect.arrayContaining([
        expect.objectContaining({
          id: 344,
          is_communication_thread: true,
          last_non_activity_message: expect.objectContaining({
            id: 901,
            status: 'read',
          }),
        }),
      ])
    );
  });

  describe('#fetchAllAttachments', () => {
    it('fetches all attachments', async () => {
      axios.get.mockResolvedValue({
        data: {
          payload: [
            {
              id: 1,
              message_id: 1,
              file_type: 'image',
              data_url: '',
              thumb_url: '',
            },
          ],
        },
      });
      await actions.fetchAllAttachments({ commit }, 1);
      expect(commit.mock.calls).toEqual([
        [
          types.SET_ALL_ATTACHMENTS,
          {
            id: 1,
            conversationType: 'conversation',
            data: [
              {
                id: 1,
                message_id: 1,
                file_type: 'image',
                data_url: '',
                thumb_url: '',
              },
            ],
          },
        ],
      ]);
    });
  });

  describe('#setContextMenuChatId', () => {
    it('sets the context menu chat id', () => {
      actions.setContextMenuChatId({ commit }, 1);
      expect(commit.mock.calls).toEqual([[types.SET_CONTEXT_MENU_CHAT_ID, 1]]);
    });
  });

  describe('#setChatListFilters', () => {
    it('set chat list filters', () => {
      const filters = {
        inboxId: 1,
        assigneeType: 'me',
        status: 'open',
        sortBy: 'created_at',
        page: 1,
        labels: ['label'],
        teamId: 1,
        conversationType: 'mention',
      };
      actions.setChatListFilters({ commit }, filters);
      expect(commit.mock.calls).toEqual([
        [types.SET_CHAT_LIST_FILTERS, filters],
      ]);
    });
  });

  describe('#updateChatListFilters', () => {
    it('update chat list filters', () => {
      actions.updateChatListFilters({ commit }, { updatedWithin: 20 });
      expect(commit.mock.calls).toEqual([
        [types.UPDATE_CHAT_LIST_FILTERS, { updatedWithin: 20 }],
      ]);
    });
  });

  describe('#setActiveChat', () => {
    it('should fetch the latest page without a before cursor on normal open', async () => {
      const localCommit = vi.fn();
      const localDispatch = vi.fn().mockResolvedValue();
      const data = { id: 42, messages: [{ id: 100 }] };

      await actions.setActiveChat(
        { commit: localCommit, dispatch: localDispatch },
        { data }
      );

      expect(localCommit.mock.calls).toEqual([
        [types.SET_CURRENT_CHAT_WINDOW, data],
        [
          types.CLEAR_ALL_MESSAGES_LOADED,
          { id: 42, conversationType: 'conversation' },
        ],
        [
          types.SET_CHAT_DATA_FETCHED,
          { id: 42, conversationType: 'conversation' },
        ],
      ]);
      expect(localDispatch).toHaveBeenCalledWith('fetchPreviousMessages', {
        after: undefined,
        conversationId: 42,
        conversationType: 'conversation',
      });
    });

    it('should include before cursor when opening around a target message', async () => {
      const localCommit = vi.fn();
      const localDispatch = vi.fn().mockResolvedValue();
      const data = { id: 42, messages: [{ id: 100 }] };

      await actions.setActiveChat(
        { commit: localCommit, dispatch: localDispatch },
        { data, after: 99 }
      );

      expect(localCommit.mock.calls).toEqual([
        [types.SET_CURRENT_CHAT_WINDOW, data],
        [
          types.CLEAR_ALL_MESSAGES_LOADED,
          { id: 42, conversationType: 'conversation' },
        ],
        [
          types.SET_CHAT_DATA_FETCHED,
          { id: 42, conversationType: 'conversation' },
        ],
      ]);
      expect(localDispatch).toHaveBeenCalledWith('fetchPreviousMessages', {
        after: 99,
        before: 100,
        conversationId: 42,
        conversationType: 'conversation',
      });
    });

    it('includes the target when opening a thread around an older message', async () => {
      const localDispatch = vi.fn().mockResolvedValue();
      const data = {
        id: 8,
        is_communication_thread: true,
        messages: [{ id: 100 }],
      };

      await actions.setActiveChat(
        { commit: vi.fn(), dispatch: localDispatch },
        { data, after: 91 }
      );

      expect(localDispatch).toHaveBeenCalledWith('fetchPreviousMessages', {
        after: 91,
        before: 100,
        includeTarget: true,
        conversationId: 8,
        conversationType: 'communication_thread',
      });
    });

    it('does not bound a newer thread target by its older public preview', async () => {
      const localDispatch = vi.fn().mockResolvedValue();
      const data = {
        id: 8,
        is_communication_thread: true,
        messages: [{ id: 100 }],
      };

      await actions.setActiveChat(
        { commit: vi.fn(), dispatch: localDispatch },
        { data, after: 101 }
      );

      expect(localDispatch).toHaveBeenCalledWith('fetchPreviousMessages', {
        after: 101,
        includeTarget: true,
        conversationId: 8,
        conversationType: 'communication_thread',
      });
    });

    it('should not dispatch fetchPreviousMessages if dataFetched is already set', async () => {
      const localCommit = vi.fn();
      const localDispatch = vi.fn();
      const data = { id: 42, messages: [{ id: 100 }], dataFetched: true };

      await actions.setActiveChat(
        { commit: localCommit, dispatch: localDispatch },
        { data }
      );

      expect(localCommit.mock.calls).toEqual([
        [types.SET_CURRENT_CHAT_WINDOW, data],
        [
          types.CLEAR_ALL_MESSAGES_LOADED,
          { id: 42, conversationType: 'conversation' },
        ],
      ]);
      expect(localDispatch).not.toHaveBeenCalled();
    });

    it('fetches the window of the target message when the chat is loaded but the target message is not', async () => {
      const localCommit = vi.fn();
      const localDispatch = vi.fn().mockResolvedValue();
      const data = { id: 42, messages: [{ id: 100 }], dataFetched: true };
      await actions.setActiveChat(
        { commit: localCommit, dispatch: localDispatch },
        { data, after: 99 }
      );
      expect(localDispatch).toHaveBeenCalledWith('fetchPreviousMessages', {
        after: 99,
        before: 100,
        conversationId: 42,
        conversationType: 'conversation',
      });
      expect(localCommit).toHaveBeenCalledWith(types.SET_CHAT_DATA_FETCHED, {
        id: 42,
        conversationType: 'conversation',
      });
    });
    it('fetches the target of a loaded thread when its message is missing from the window', async () => {
      const localDispatch = vi.fn().mockResolvedValue();
      const data = {
        id: 8,
        is_communication_thread: true,
        messages: [{ id: 100 }],
        dataFetched: true,
      };
      await actions.setActiveChat(
        { commit: vi.fn(), dispatch: localDispatch },
        { data, after: '91' }
      );
      expect(localDispatch).toHaveBeenCalledWith('fetchPreviousMessages', {
        after: '91',
        before: 100,
        includeTarget: true,
        conversationId: 8,
        conversationType: 'communication_thread',
      });
    });
    it('does not fetch again when the target message is already loaded, whatever the id type', async () => {
      const localDispatch = vi.fn();
      const data = {
        id: 42,
        messages: [{ id: 99 }, { id: 100 }],
        dataFetched: true,
      };
      await actions.setActiveChat(
        { commit: vi.fn(), dispatch: localDispatch },
        { data, after: '99' }
      );
      expect(localDispatch).not.toHaveBeenCalled();
    });
    it('does not reuse the first-unread cursor of an earlier open when no page is fetched', async () => {
      const chat = {
        id: 7,
        is_communication_thread: true,
        dataFetched: true,
        unread_count: 3,
        messages: [{ id: 150 }, { id: 151 }],
        meta: { first_unread_message_id: 77 },
      };
      const state = {
        selectedChatId: null,
        selectedChatType: null,
        allConversations: [chat],
      };
      const localDispatch = vi.fn();

      await actions.setActiveChat(
        {
          commit: (type, payload) => mutations[type](state, payload),
          dispatch: localDispatch,
        },
        { data: chat }
      );

      expect(localDispatch).not.toHaveBeenCalled();
      expect(state.selectedChatId).toBe(7);
      expect(chat.meta.first_unread_message_id).toBeNull();
    });

    it('keeps the fresh cursor returned by the newest page of this open', async () => {
      const chat = {
        id: 1,
        unread_count: 3,
        messages: [{ id: 150, created_at: 150 }],
        meta: { first_unread_message_id: 77 },
      };
      const state = {
        selectedChatId: null,
        selectedChatType: null,
        allConversations: [chat],
        deletionScope: null,
        deletionRevision: 0,
        deletionOperations: [],
        deletionObservedIds: [],
      };
      // namespaced metadata commits are not part of this module
      const localCommit = (type, payload) => mutations[type]?.(state, payload);
      const localDispatch = vi.fn(async (name, payload) => {
        expect(name).toBe('fetchPreviousMessages');
        // the cursor of the earlier open is gone before the page request
        expect(chat.meta.first_unread_message_id).toBeNull();
        axios.get.mockResolvedValueOnce({
          data: {
            meta: { first_unread_message_id: 145 },
            payload: [{ id: 150, created_at: 150 }],
          },
        });
        await actions.fetchPreviousMessages(
          { commit: localCommit, state },
          payload
        );
      });

      await actions.setActiveChat(
        { commit: localCommit, dispatch: localDispatch },
        { data: chat }
      );

      expect(localDispatch).toHaveBeenCalledTimes(1);
      expect(axios.get).toHaveBeenCalledTimes(1);
      const currentChat = state.allConversations[0];
      expect(currentChat.dataFetched).toBe(true);
      expect(currentChat.meta.first_unread_message_id).toBe(145);
    });

    it('should commit SET_CHAT_DATA_FETCHED by ID, not mutate the data object directly (race condition fix)', async () => {
      const localCommit = vi.fn();
      const localDispatch = vi.fn().mockResolvedValue();
      const data = { id: 42, messages: [{ id: 100 }] };

      await actions.setActiveChat(
        { commit: localCommit, dispatch: localDispatch },
        { data }
      );

      // The action must NOT set dataFetched on the data object directly
      expect(data.dataFetched).toBeUndefined();

      // Instead it commits a mutation that finds the conversation by ID in the store
      expect(localCommit).toHaveBeenCalledWith(types.SET_CHAT_DATA_FETCHED, {
        id: 42,
        conversationType: 'conversation',
      });
    });
  });

  describe('#getInboxCaptainAssistantById', () => {
    it('fetches inbox assistant by id', async () => {
      axios.get.mockResolvedValue({
        data: {
          id: 1,
          name: 'Assistant',
          description: 'Assistant description',
        },
      });
      await actions.getInboxCaptainAssistantById({ commit }, 1);
      expect(commit.mock.calls).toEqual([
        [
          types.SET_INBOX_CAPTAIN_ASSISTANT,
          { id: 1, name: 'Assistant', description: 'Assistant description' },
        ],
      ]);
    });
  });

  describe('#fetchPreviousMessages first unread cursor', () => {
    it('opens a direct conversation with the newest page only and keeps the unread cursor', async () => {
      axios.get.mockReset();
      const chat = {
        id: 1,
        unread_count: 3,
        messages: [],
        meta: { sender: { id: 5 } },
      };
      const state = {
        allConversations: [chat],
        selectedChatId: 1,
        selectedChatType: 'conversation',
        deletionScope: null,
        deletionRevision: 0,
        deletionOperations: [],
        deletionObservedIds: [],
      };
      const localCommit = vi.fn((type, payload) =>
        mutations[type]?.(state, payload)
      );
      axios.get.mockResolvedValueOnce({
        data: {
          meta: { first_unread_message_id: 10 },
          payload: [{ id: 30, created_at: 30 }],
        },
      });

      await actions.fetchPreviousMessages(
        { commit: localCommit, state },
        { conversationId: 1, conversationType: 'conversation' }
      );

      expect(axios.get).toHaveBeenCalledTimes(1);
      expect(state.allConversations[0].meta).toEqual({
        sender: { id: 5 },
        first_unread_message_id: 10,
      });
      expect(localCommit).toHaveBeenCalledWith(
        types.SET_PREVIOUS_CONVERSATIONS,
        {
          id: 1,
          conversationType: 'conversation',
          data: [{ id: 30, created_at: 30 }],
        }
      );
    });

    it('opens a communication thread with the newest page only and keeps the unread cursor', async () => {
      axios.get.mockReset();
      const thread = {
        id: 7,
        is_communication_thread: true,
        unread_count: 2,
        messages: [],
        channels: [],
        meta: {},
      };
      const state = {
        allConversations: [thread],
        selectedChatId: 7,
        selectedChatType: 'communication_thread',
        deletionScope: null,
        deletionRevision: 0,
        deletionOperations: [],
        deletionObservedIds: [],
      };
      const localCommit = vi.fn((type, payload) =>
        mutations[type]?.(state, payload)
      );
      axios.get.mockResolvedValueOnce({
        data: {
          meta: {
            contact: { id: 1 },
            channels: [],
            first_unread_message_id: 100,
          },
          payload: [{ id: 300, created_at: 300 }],
        },
      });

      await actions.fetchPreviousMessages(
        { commit: localCommit, state },
        { conversationId: 7, conversationType: 'communication_thread' }
      );

      expect(axios.get).toHaveBeenCalledTimes(1);
      expect(axios.get.mock.calls[0][1].params).toEqual({
        include_history: true,
      });
      expect(state.allConversations[0].meta).toEqual({
        sender: { id: 1 },
        first_unread_message_id: 100,
      });
      expect(localCommit).toHaveBeenCalledWith(
        types.SET_PREVIOUS_CONVERSATIONS,
        {
          id: 7,
          conversationType: 'communication_thread',
          data: [{ id: 300, created_at: 300 }],
        }
      );
    });

    it('clears a stale cursor when a later newest-page load has nothing unread', async () => {
      axios.get.mockReset();
      const chat = {
        id: 1,
        unread_count: 0,
        messages: [],
        meta: { first_unread_message_id: 10 },
      };
      const state = {
        allConversations: [chat],
        selectedChatId: 1,
        selectedChatType: 'conversation',
        deletionScope: null,
        deletionRevision: 0,
        deletionOperations: [],
        deletionObservedIds: [],
      };
      const localCommit = vi.fn((type, payload) =>
        mutations[type]?.(state, payload)
      );
      axios.get.mockResolvedValueOnce({
        data: { meta: {}, payload: [{ id: 30, created_at: 30 }] },
      });

      await actions.fetchPreviousMessages(
        { commit: localCommit, state },
        { conversationId: 1, conversationType: 'conversation' }
      );

      expect(state.allConversations[0].meta.first_unread_message_id).toBeNull();
    });

    it('keeps the cursor while loading an older or unread range', async () => {
      axios.get.mockReset();
      const chat = {
        id: 1,
        unread_count: 3,
        messages: [{ id: 30, created_at: 30 }],
        meta: { first_unread_message_id: 10 },
      };
      const state = {
        allConversations: [chat],
        selectedChatId: 1,
        selectedChatType: 'conversation',
        deletionScope: null,
        deletionRevision: 0,
        deletionOperations: [],
        deletionObservedIds: [],
      };
      const localCommit = vi.fn((type, payload) =>
        mutations[type]?.(state, payload)
      );
      axios.get.mockResolvedValueOnce({
        data: { meta: {}, payload: [{ id: 10, created_at: 10 }] },
      });

      await actions.fetchPreviousMessages(
        { commit: localCommit, state },
        {
          conversationId: 1,
          conversationType: 'conversation',
          after: 10,
          before: 30,
        }
      );

      expect(axios.get).toHaveBeenCalledTimes(1);
      expect(axios.get.mock.calls[0][1].params).toEqual({
        after: 10,
        before: 30,
      });
      expect(state.allConversations[0].meta.first_unread_message_id).toBe(10);
    });
  });

  describe('PWA sync regressions (P1 #1, P1 #2, P1 #5)', () => {
    it('P1 #1: catches up across multi-page bursts without gaps when only 1 sent message was loaded before sleep and reconciles its status separately', async () => {
      axios.get.mockReset();
      const state = {
        allConversations: [
          {
            id: 9,
            messages: [
              {
                id: 1,
                conversation_id: 9,
                message_type: 1,
                status: 'sent',
                content: 'Before sleep',
                created_at: 1,
              },
            ],
            meta: { sender: { id: 1, name: 'Customer' } },
          },
        ],
        selectedChatId: 9,
        selectedChatType: 'conversation',
        syncConversationsMessages: {},
        deletionScope: null,
        deletionRevision: 0,
        deletionOperations: [],
        deletionObservedIds: [],
      };
      const localCommit = vi.fn((type, payload) => {
        mutations[type]?.(state, payload);
      });
      const localDispatch = vi.fn().mockResolvedValue();

      await actions.setConversationLastMessageId(
        { commit: localCommit, state },
        { conversationId: 9, conversationType: 'conversation' }
      );
      expect(state.syncConversationsMessages['conversation:9']).toBe(1);

      const firstPage = Array.from({ length: 100 }, (_, idx) => ({
        id: idx + 2,
        conversation_id: 9,
        message_type: 0,
        content: `Msg ${idx + 2}`,
        created_at: idx + 2,
      }));
      const secondPage = Array.from({ length: 25 }, (_, idx) => ({
        id: idx + 102,
        conversation_id: 9,
        message_type: 0,
        content: `Msg ${idx + 102}`,
        created_at: idx + 102,
      }));

      axios.get
        .mockResolvedValueOnce({ data: { meta: {}, payload: firstPage } })
        .mockResolvedValueOnce({ data: { meta: {}, payload: secondPage } })
        .mockResolvedValueOnce({
          data: {
            meta: {},
            payload: [
              {
                id: 1,
                conversation_id: 9,
                message_type: 1,
                status: 'read',
                content: 'Before sleep',
                created_at: 1,
              },
            ],
          },
        });

      await actions.syncActiveConversationMessages(
        { commit: localCommit, dispatch: localDispatch, state },
        { conversationId: 9, conversationType: 'conversation' }
      );

      expect(axios.get).toHaveBeenCalledTimes(3);
      expect(axios.get.mock.calls[0][1].params).toEqual({
        after: 1,
        before: undefined,
      });
      expect(axios.get.mock.calls[1][1].params).toEqual({
        after: 101,
        before: undefined,
      });
      expect(axios.get.mock.calls[2][1].params).toEqual({
        after: 1,
        before: 2,
      });

      const loadedIds = state.allConversations[0].messages.map(m => m.id);
      expect(loadedIds).toHaveLength(126);
      expect(loadedIds).toEqual(
        Array.from({ length: 126 }, (_, idx) => idx + 1)
      );
      expect(state.allConversations[0].messages[0].status).toBe('read');
      expect(state.syncConversationsMessages['conversation:9']).toBeNull();
      expect(localDispatch).toHaveBeenCalledWith(
        'markMessagesRead',
        { id: 9 },
        { root: true }
      );
    });

    it('P1 #1: does not mark messages read when multi-page forward catch-up fails mid-way', async () => {
      axios.get.mockReset();
      const state = {
        allConversations: [
          {
            id: 10,
            messages: [
              {
                id: 1,
                conversation_id: 10,
                message_type: 1,
                status: 'sent',
                created_at: 1,
              },
            ],
            meta: {},
          },
        ],
        selectedChatId: 10,
        selectedChatType: 'conversation',
        syncConversationsMessages: { 'conversation:10': 1 },
        deletionScope: null,
        deletionRevision: 0,
        deletionOperations: [],
        deletionObservedIds: [],
      };
      const localCommit = vi.fn((type, payload) => {
        mutations[type]?.(state, payload);
      });
      const localDispatch = vi.fn().mockResolvedValue();

      const firstPage = Array.from({ length: 100 }, (_, idx) => ({
        id: idx + 2,
        conversation_id: 10,
        message_type: 0,
        created_at: idx + 2,
      }));
      axios.get
        .mockResolvedValueOnce({ data: { meta: {}, payload: firstPage } })
        .mockRejectedValueOnce(new Error('Network error'));

      await actions.syncActiveConversationMessages(
        { commit: localCommit, dispatch: localDispatch, state },
        { conversationId: 10, conversationType: 'conversation' }
      );

      expect(state.syncConversationsMessages['conversation:10']).toBe(101);
      expect(localDispatch).not.toHaveBeenCalledWith(
        'markMessagesRead',
        expect.anything(),
        expect.anything()
      );
    });

    it('P1 #2: reconcileConversationList protects fresher realtime cards, labels, and active chat messages from stale snapshots', async () => {
      axios.get.mockReset();
      let resolveListRequest;
      axios.get.mockImplementation(
        () =>
          new Promise(resolve => {
            resolveListRequest = resolve;
          })
      );

      const state = {
        selectedChatId: 42,
        selectedChatType: 'communication_thread',
        conversationFilters: { status: 'open', page: 1 },
        deletionRevision: 0,
        deletionScope: null,
        deletionOperations: [],
        deletionObservedIds: [],
        allConversations: [
          {
            id: 42,
            is_communication_thread: true,
            updated_at: 20,
            last_activity_at: 20,
            conversation_ids: [420],
            channels: [{ conversation_id: 420, inbox_id: 3 }],
            dataFetched: true,
            allMessagesLoaded: true,
            last_non_activity_message: null,
            messages: [],
          },
          {
            id: 50,
            is_communication_thread: true,
            updated_at: 20,
            last_activity_at: 20,
            unread_count: 0,
            labels: ['old'],
            conversation_ids: [500],
            channels: [{ conversation_id: 500, inbox_id: 3 }],
            last_non_activity_message: {
              id: 21,
              conversation_id: 500,
              message_type: 0,
              content: 'Message 21',
              created_at: 20,
            },
          },
        ],
      };
      const localCommit = vi.fn((type, payload) => {
        mutations[type]?.(state, payload);
      });
      const localDispatch = vi.fn().mockResolvedValue();
      const rootState = {
        route: { fullPath: '/app/accounts/1/communication_threads/42' },
      };

      const reconcilePromise = actions.reconcileConversationList(
        { commit: localCommit, dispatch: localDispatch, state, rootState },
        {
          communicationThreadMode: true,
          expectedRouteFullPath: '/app/accounts/1/communication_threads/42',
        }
      );

      // While HTTP snapshot is in flight:
      // 1) Card 50 receives realtime event with message 22 and version 30 + fresh labels.
      await actions.updateCommunicationThreadRealtime(
        { commit: localCommit, dispatch: localDispatch, state, rootState },
        {
          id: 50,
          communication_thread_id: 50,
          is_communication_thread: true,
          updated_at: 30,
          last_activity_at: 30,
          unread_count: 1,
          labels: ['fresh'],
          conversation_ids: [500],
          channels: [{ conversation_id: 500, inbox_id: 3 }],
          last_non_activity_message: {
            id: 22,
            conversation_id: 500,
            message_type: 0,
            content: 'Message 22',
            created_at: 30,
          },
        }
      );
      // 2) Selected chat 42 receives public message 99 in flight.
      await actions.addMessage(
        { commit: localCommit, dispatch: localDispatch, state, rootState },
        {
          id: 99,
          conversation_id: 420,
          communication_thread_id: 42,
          message_type: 1,
          status: 'sent',
          content: 'Fresh outbound in active chat',
          created_at: 31,
        }
      );

      // Stale snapshot resolves with version 20 (message 21 on card 50, null preview on card 42).
      resolveListRequest({
        data: {
          data: {
            payload: [
              {
                id: 42,
                updated_at: 20,
                last_activity_at: 20,
                conversation_ids: [420],
                channels: [{ conversation_id: 420, inbox_id: 3 }],
                last_non_activity_message: null,
                labels: ['stale-active'],
                meta: { sender: { id: 1, name: 'Customer' } },
              },
              {
                id: 50,
                updated_at: 20,
                last_activity_at: 20,
                unread_count: 0,
                conversation_ids: [500],
                channels: [{ conversation_id: 500, inbox_id: 3 }],
                labels: ['stale'],
                last_non_activity_message: {
                  id: 21,
                  conversation_id: 500,
                  message_type: 0,
                  content: 'Message 21',
                  created_at: 20,
                },
                meta: { sender: { id: 2, name: 'Customer 2' } },
              },
            ],
          },
        },
      });
      await reconcilePromise;

      const card50 = state.allConversations.find(c => c.id === 50);
      const card42 = state.allConversations.find(c => c.id === 42);
      expect(card50.updated_at).toBe(30);
      expect(card50.unread_count).toBe(1);
      expect(card50.last_non_activity_message).toMatchObject({
        id: 22,
        content: 'Message 22',
      });
      expect(card42.messages).toHaveLength(1);
      expect(card42.messages[0].id).toBe(99);
      expect(localDispatch).not.toHaveBeenCalledWith(
        'conversationLabels/setBulkConversationLabels',
        expect.anything()
      );
    });

    it('P1 #5: reconcileConversationList passes both callsOnly and waitingForCallback matching primary filtered fetch', async () => {
      axios.post.mockReset();
      axios.post.mockResolvedValue({
        data: { data: { payload: [], meta: {} }, payload: [] },
      });

      const queryData = {
        payload: [
          {
            attribute_key: 'status',
            filter_operator: 'equal_to',
            values: ['open'],
          },
        ],
      };
      const sharedFilters = {
        crmPipelineId: 3,
        crmStageId: 8,
        appointmentStatus: 'confirmed',
        labelsScope: 'vip',
        teamScope: '2',
        unread: true,
        waitingForCallback: true,
        callsOnly: true,
        sortBy: 'last_activity_at_desc',
      };

      await actions.fetchFilteredConversations(
        {
          commit: vi.fn(),
          dispatch: vi.fn(),
          state: { deletionRevision: 0, deletionScope: null },
          rootState: { route: { fullPath: '/app/accounts/1/custom_view/5' } },
        },
        {
          ...sharedFilters,
          queryData,
          page: 1,
          communicationThreadMode: true,
          expectedRouteFullPath: '/app/accounts/1/custom_view/5',
        }
      );
      const [primaryUrl, primaryBody, primaryConfig] = axios.post.mock.calls[0];

      axios.post.mockClear();
      await actions.reconcileConversationList(
        {
          commit: vi.fn(),
          dispatch: vi.fn(),
          state: {
            conversationFilters: sharedFilters,
            deletionRevision: 0,
            deletionScope: null,
            allConversations: [],
          },
          rootState: { route: { fullPath: '/app/accounts/1/custom_view/5' } },
        },
        {
          communicationThreadMode: true,
          queryData,
          expectedRouteFullPath: '/app/accounts/1/custom_view/5',
        }
      );
      const [backgroundUrl, backgroundBody, backgroundConfig] =
        axios.post.mock.calls[0];

      expect(backgroundUrl).toBe(primaryUrl);
      expect(backgroundBody).toEqual(primaryBody);
      expect(backgroundConfig.params).toEqual(primaryConfig.params);
      expect(backgroundConfig.params).toMatchObject({
        calls_only: true,
        waiting_for_callback: true,
      });
    });
  });

  describe('QA R2 P1 #1 & P1 #2 regressions', () => {
    const createHarness = initialState => {
      const state = {
        allConversations: [],
        selectedChatId: null,
        selectedChatType: 'conversation',
        conversationFilters: { status: 'open', page: 1 },
        syncConversationsMessages: {},
        deletionRevision: 0,
        deletionScope: null,
        deletionOperations: [],
        deletionObservedIds: [],
        ...initialState,
      };
      const localCommit = vi.fn((type, payload) => {
        mutations[type]?.(state, payload);
      });
      const rootState = {
        route: { fullPath: '/app/accounts/1/dashboard' },
      };
      const localDispatch = vi.fn((actionName, payload) => {
        if (typeof actions[actionName] === 'function') {
          return actions[actionName](
            {
              commit: localCommit,
              dispatch: localDispatch,
              state,
              rootState,
            },
            payload
          );
        }
        return Promise.resolve();
      });
      return { state, localCommit, localDispatch, rootState };
    };

    it('P1 #1 (0 -> 1): markMessagesUnread survives stale in-flight reconcileConversationList in conversation and communication thread', async () => {
      axios.get.mockReset();
      axios.post.mockReset();

      const sharedMsg = {
        id: 501,
        conversation_id: 77,
        message_type: 0,
        status: 'sent',
        content: 'Need follow-up',
        created_at: 1700000100,
      };

      // Part A: standard conversation 0 -> 1 while background list refresh is in flight
      const convHarness = createHarness({
        allConversations: [
          {
            id: 77,
            status: 'open',
            meta: {},
            updated_at: 1700000100,
            last_activity_at: 1700000100,
            last_incoming_message_at: 1700000100,
            agent_last_seen_at: 1700000105,
            unread_count: 0,
            last_non_activity_message: sharedMsg,
            messages: [sharedMsg],
          },
        ],
      });

      let resolveConvList;
      axios.get.mockImplementationOnce(
        () =>
          new Promise(resolve => {
            resolveConvList = resolve;
          })
      );
      axios.post.mockResolvedValueOnce({
        data: {
          id: 77,
          unread_count: 1,
          agent_last_seen_at: 1700000099,
        },
      });

      const convReconcilePromise = actions.reconcileConversationList(
        {
          commit: convHarness.localCommit,
          dispatch: convHarness.localDispatch,
          state: convHarness.state,
          rootState: convHarness.rootState,
        },
        { communicationThreadMode: false }
      );

      await actions.markMessagesUnread(
        {
          commit: convHarness.localCommit,
          dispatch: convHarness.localDispatch,
          state: convHarness.state,
        },
        { id: 77, conversationType: 'conversation' }
      );
      expect(convHarness.state.allConversations[0].unread_count).toBe(1);

      // Stale snapshot has identical updated_at & last_non_activity_message, but old unread_count: 0
      resolveConvList({
        data: {
          data: {
            meta: {},
            payload: [
              {
                id: 77,
                status: 'open',
                meta: {},
                updated_at: 1700000100,
                last_activity_at: 1700000100,
                last_incoming_message_at: 1700000100,
                agent_last_seen_at: 1700000105,
                unread_count: 0,
                last_non_activity_message: sharedMsg,
                messages: [sharedMsg],
              },
            ],
          },
        },
      });
      await convReconcilePromise;

      expect(convHarness.state.allConversations[0]).toMatchObject({
        id: 77,
        unread_count: 1,
        agent_last_seen_at: 1700000099,
      });

      // Part B: communication thread 0 -> 1 while background thread refresh is in flight
      const threadHarness = createHarness({
        allConversations: [
          {
            id: 88,
            is_communication_thread: true,
            status: 'open',
            meta: {},
            updated_at: 1700000100,
            last_activity_at: 1700000100,
            agent_last_seen_at: 1700000105,
            unread_count: 0,
            conversation_ids: [77],
            channels: [
              {
                conversation_id: 77,
                inbox_id: 3,
                unread_count: 0,
                agent_last_seen_at: 1700000105,
              },
            ],
            last_non_activity_message: sharedMsg,
            messages: [sharedMsg],
          },
        ],
      });

      let resolveThreadList;
      axios.get.mockImplementationOnce(
        () =>
          new Promise(resolve => {
            resolveThreadList = resolve;
          })
      );
      axios.post.mockResolvedValueOnce({
        data: {
          id: 88,
          unread_count: 1,
          agent_last_seen_at: 1700000099,
          channels: [
            {
              conversation_id: 77,
              inbox_id: 3,
              unread_count: 1,
              agent_last_seen_at: 1700000099,
            },
          ],
        },
      });

      const threadReconcilePromise = actions.reconcileConversationList(
        {
          commit: threadHarness.localCommit,
          dispatch: threadHarness.localDispatch,
          state: threadHarness.state,
          rootState: threadHarness.rootState,
        },
        { communicationThreadMode: true }
      );

      await actions.markMessagesUnread(
        {
          commit: threadHarness.localCommit,
          dispatch: threadHarness.localDispatch,
          state: threadHarness.state,
        },
        { id: 88, conversationType: 'communication_thread' }
      );

      resolveThreadList({
        data: {
          data: {
            meta: {},
            payload: [
              {
                id: 88,
                is_communication_thread: true,
                status: 'open',
                meta: {},
                updated_at: 1700000100,
                last_activity_at: 1700000100,
                agent_last_seen_at: 1700000105,
                unread_count: 0,
                conversation_ids: [77],
                channels: [
                  {
                    conversation_id: 77,
                    inbox_id: 3,
                    unread_count: 0,
                    agent_last_seen_at: 1700000105,
                  },
                ],
                last_non_activity_message: sharedMsg,
                messages: [sharedMsg],
              },
            ],
          },
        },
      });
      await threadReconcilePromise;

      expect(threadHarness.state.allConversations[0]).toMatchObject({
        id: 88,
        unread_count: 1,
        agent_last_seen_at: 1700000099,
      });
      expect(threadHarness.state.allConversations[0].channels[0]).toMatchObject(
        {
          conversation_id: 77,
          unread_count: 1,
          agent_last_seen_at: 1700000099,
        }
      );
    });

    it('P1 #1 (1 -> 0): markMessagesRead & focus-return syncActiveConversationMessages survive stale in-flight reconcileConversationList while still counting newer incoming messages', async () => {
      axios.get.mockReset();
      axios.post.mockReset();

      const msg502 = {
        id: 502,
        conversation_id: 78,
        message_type: 0,
        status: 'sent',
        content: 'Unread customer question',
        created_at: 1700000100,
      };

      // Focus-return flow: reconcileConversationList and syncActiveConversationMessages start together
      const harness = createHarness({
        selectedChatId: 78,
        selectedChatType: 'conversation',
        syncConversationsMessages: { 'conversation:78': 502 },
        allConversations: [
          {
            id: 78,
            status: 'open',
            meta: {},
            updated_at: 1700000100,
            last_activity_at: 1700000100,
            last_incoming_message_at: 1700000100,
            agent_last_seen_at: 1700000050,
            unread_count: 1,
            last_non_activity_message: msg502,
            messages: [msg502],
          },
          {
            id: 79,
            status: 'open',
            meta: {},
            updated_at: 1700000100,
            last_activity_at: 1700000100,
            last_incoming_message_at: 1700000100,
            agent_last_seen_at: 1700000050,
            unread_count: 1,
            last_non_activity_message: {
              ...msg502,
              id: 602,
              conversation_id: 79,
            },
            messages: [{ ...msg502, id: 602, conversation_id: 79 }],
          },
        ],
      });

      let resolveListRequest;
      axios.get
        .mockImplementationOnce(
          () =>
            new Promise(resolve => {
              resolveListRequest = resolve;
            })
        )
        .mockResolvedValueOnce({
          data: { meta: {}, payload: [] },
        })
        .mockResolvedValueOnce({
          data: { meta: {}, payload: [msg502] },
        });
      axios.post
        .mockResolvedValueOnce({
          data: { id: 78, agent_last_seen_at: 1700000120 },
        })
        .mockResolvedValueOnce({
          data: { id: 79, agent_last_seen_at: 1700000121 },
        });

      const reconcilePromise = actions.reconcileConversationList(
        {
          commit: harness.localCommit,
          dispatch: harness.localDispatch,
          state: harness.state,
          rootState: harness.rootState,
        },
        { communicationThreadMode: false }
      );

      // Active conversation 78 synced & marked read (1 -> 0)
      await actions.syncActiveConversationMessages(
        {
          commit: harness.localCommit,
          dispatch: harness.localDispatch,
          state: harness.state,
        },
        { conversationId: 78, conversationType: 'conversation' }
      );
      expect(
        harness.state.allConversations.find(c => c.id === 78).unread_count
      ).toBe(0);

      // Unselected conversation 79 is marked read (1 -> 0), then receives a genuinely NEWER incoming message
      await actions.markMessagesRead(
        {
          commit: harness.localCommit,
          dispatch: harness.localDispatch,
          state: harness.state,
        },
        { id: 79 }
      );
      expect(
        harness.state.allConversations.find(c => c.id === 79).unread_count
      ).toBe(0);

      await actions.addMessage(
        { commit: harness.localCommit, state: harness.state },
        {
          id: 603,
          conversation_id: 79,
          message_type: 0,
          status: 'sent',
          content: 'Brand new message after mark-read',
          created_at: 1700000200,
          conversation: { unread_count: 1, last_activity_at: 1700000200 },
        }
      );
      expect(
        harness.state.allConversations.find(c => c.id === 79).unread_count
      ).toBe(1);

      // Now stale background list snapshot resolves with old unread_count: 1 for 78 and old message 602 for 79
      resolveListRequest({
        data: {
          data: {
            meta: {},
            payload: [
              {
                id: 78,
                status: 'open',
                meta: {},
                updated_at: 1700000100,
                last_activity_at: 1700000100,
                last_incoming_message_at: 1700000100,
                agent_last_seen_at: 1700000050,
                unread_count: 1,
                last_non_activity_message: msg502,
                messages: [msg502],
              },
              {
                id: 79,
                status: 'open',
                meta: {},
                updated_at: 1700000100,
                last_activity_at: 1700000100,
                last_incoming_message_at: 1700000100,
                agent_last_seen_at: 1700000050,
                unread_count: 1,
                last_non_activity_message: {
                  ...msg502,
                  id: 602,
                  conversation_id: 79,
                },
                messages: [{ ...msg502, id: 602, conversation_id: 79 }],
              },
            ],
          },
        },
      });
      await reconcilePromise;

      const card78 = harness.state.allConversations.find(c => c.id === 78);
      const card79 = harness.state.allConversations.find(c => c.id === 79);
      expect(card78).toMatchObject({
        id: 78,
        unread_count: 0,
        agent_last_seen_at: 1700000120,
      });
      expect(card79.unread_count).toBe(1);
      expect(card79.last_non_activity_message.id).toBe(603);
    });

    it('P1 #1 (1 -> 0 thread & bulk commit): markCommunicationThreadRead and direct UPDATE_MESSAGE_UNREAD_COUNT survive stale list snapshots', async () => {
      axios.get.mockReset();
      axios.post.mockReset();

      const threadMsg = {
        id: 701,
        conversation_id: 890,
        message_type: 0,
        status: 'sent',
        content: 'Thread ping',
        created_at: 1700000100,
      };
      const harness = createHarness({
        allConversations: [
          {
            id: 89,
            is_communication_thread: true,
            status: 'open',
            meta: {},
            updated_at: 1700000100,
            last_activity_at: 1700000100,
            agent_last_seen_at: 1700000050,
            unread_count: 2,
            conversation_ids: [890],
            channels: [
              {
                conversation_id: 890,
                inbox_id: 4,
                unread_count: 2,
                agent_last_seen_at: 1700000050,
              },
            ],
            last_non_activity_message: threadMsg,
            messages: [threadMsg],
          },
          {
            id: 90,
            is_communication_thread: true,
            status: 'open',
            meta: {},
            updated_at: 1700000100,
            last_activity_at: 1700000100,
            agent_last_seen_at: 1700000105,
            unread_count: 0,
            conversation_ids: [900],
            channels: [{ conversation_id: 900, inbox_id: 4, unread_count: 0 }],
            last_non_activity_message: {
              ...threadMsg,
              id: 702,
              conversation_id: 900,
            },
            messages: [],
          },
        ],
      });

      let resolveThreadList;
      axios.get.mockImplementationOnce(
        () =>
          new Promise(resolve => {
            resolveThreadList = resolve;
          })
      );
      axios.post.mockResolvedValueOnce({
        data: {
          id: 89,
          unread_count: 0,
          agent_last_seen_at: 1700000150,
          sidebar_counts_refresh_required: false,
          channels: [
            {
              conversation_id: 890,
              inbox_id: 4,
              unread_count: 0,
              agent_last_seen_at: 1700000150,
            },
          ],
        },
      });

      const reconcilePromise = actions.reconcileConversationList(
        {
          commit: harness.localCommit,
          dispatch: harness.localDispatch,
          state: harness.state,
          rootState: harness.rootState,
        },
        { communicationThreadMode: true }
      );

      await actions.markCommunicationThreadRead(
        {
          commit: harness.localCommit,
          dispatch: harness.localDispatch,
          state: harness.state,
        },
        { id: 89 }
      );

      // Simulate bulk action direct store.commit(UPDATE_MESSAGE_UNREAD_COUNT) 0 -> 1 on thread 90
      harness.localCommit(types.UPDATE_MESSAGE_UNREAD_COUNT, {
        id: 90,
        lastSeen: 1700000099,
        unreadCount: 1,
        conversationType: 'communication_thread',
      });

      resolveThreadList({
        data: {
          data: {
            meta: {},
            payload: [
              {
                id: 89,
                is_communication_thread: true,
                status: 'open',
                meta: {},
                updated_at: 1700000100,
                last_activity_at: 1700000100,
                agent_last_seen_at: 1700000050,
                unread_count: 2,
                conversation_ids: [890],
                channels: [
                  {
                    conversation_id: 890,
                    inbox_id: 4,
                    unread_count: 2,
                    agent_last_seen_at: 1700000050,
                  },
                ],
                last_non_activity_message: threadMsg,
                messages: [threadMsg],
              },
              {
                id: 90,
                is_communication_thread: true,
                status: 'open',
                meta: {},
                updated_at: 1700000100,
                last_activity_at: 1700000100,
                agent_last_seen_at: 1700000105,
                unread_count: 0,
                conversation_ids: [900],
                channels: [
                  { conversation_id: 900, inbox_id: 4, unread_count: 0 },
                ],
                last_non_activity_message: {
                  ...threadMsg,
                  id: 702,
                  conversation_id: 900,
                },
                messages: [],
              },
            ],
          },
        },
      });
      await reconcilePromise;

      const thread89 = harness.state.allConversations.find(c => c.id === 89);
      const thread90 = harness.state.allConversations.find(c => c.id === 90);
      expect(thread89).toMatchObject({
        id: 89,
        unread_count: 0,
        agent_last_seen_at: 1700000150,
      });
      expect(thread89.channels[0]).toMatchObject({
        conversation_id: 890,
        unread_count: 0,
        agent_last_seen_at: 1700000150,
      });
      expect(thread90).toMatchObject({
        id: 90,
        unread_count: 1,
        agent_last_seen_at: 1700000099,
      });
    });

    it('P1 #2: edited message text & attributes survive stale history page (both without and with updated_at) in conversation and communication thread', async () => {
      axios.get.mockReset();
      axios.patch.mockReset();
      axios.post.mockReset();

      // Exact _message.json.jbuilder shape BEFORE updated_at existed (msg 301) and WITH ISO updated_at (msg 302)
      const preEditMsg301WithoutUpdatedAt = {
        id: 301,
        content: 'Original typo',
        inbox_id: 5,
        conversation_id: 55,
        message_type: 1,
        content_type: 'text',
        status: 'sent',
        content_attributes: {},
        created_at: 1795635000,
        private: false,
        source_id: 'wamid.301',
      };
      const preEditMsg302SameSecondIso = {
        id: 302,
        content: 'Telegram initial',
        inbox_id: 5,
        conversation_id: 55,
        message_type: 0,
        content_type: 'text',
        status: 'delivered',
        content_attributes: {},
        created_at: 1795635005,
        updated_at: '2026-11-25T19:30:05.100Z',
        private: false,
        source_id: 'tg.302',
      };

      const harness = createHarness({
        selectedChatId: 550,
        selectedChatType: 'communication_thread',
        syncConversationsMessages: {
          'conversation:55': 302,
          'communication_thread:550': 302,
        },
        allConversations: [
          {
            id: 55,
            status: 'open',
            meta: {},
            updated_at: 1795635005,
            last_non_activity_message: { ...preEditMsg302SameSecondIso },
            messages: [
              { ...preEditMsg301WithoutUpdatedAt },
              { ...preEditMsg302SameSecondIso },
            ],
          },
          {
            id: 550,
            is_communication_thread: true,
            status: 'open',
            meta: {},
            updated_at: 1795635005,
            conversation_ids: [55],
            channels: [
              {
                conversation_id: 55,
                inbox_id: 5,
                channel_type: 'Channel::Whatsapp',
              },
            ],
            last_non_activity_message: {
              ...preEditMsg302SameSecondIso,
              channel_inbox_id: 5,
              channel_type: 'Channel::Whatsapp',
            },
            messages: [
              {
                ...preEditMsg301WithoutUpdatedAt,
                channel_inbox_id: 5,
                channel_type: 'Channel::Whatsapp',
              },
              {
                ...preEditMsg302SameSecondIso,
                channel_inbox_id: 5,
                channel_type: 'Channel::Whatsapp',
              },
            ],
          },
        ],
      });

      // Start fetchPreviousMessages in flight for BOTH conversation 55 and communication thread 550
      let resolveConvHistory;
      let resolveThreadHistory;
      axios.get
        .mockImplementationOnce(
          () =>
            new Promise(resolve => {
              resolveConvHistory = resolve;
            })
        )
        .mockImplementationOnce(
          () =>
            new Promise(resolve => {
              resolveThreadHistory = resolve;
            })
        );

      const convHistoryPromise = actions.fetchPreviousMessages(
        { commit: harness.localCommit, state: harness.state },
        { id: 55, before: 999 }
      );
      const threadHistoryPromise = actions.fetchPreviousMessages(
        { commit: harness.localCommit, state: harness.state },
        {
          id: 550,
          before: 999,
          conversationType: 'communication_thread',
        }
      );

      // Operator edits msg 301 via updateMessageContent while history requests are in flight
      axios.patch.mockResolvedValueOnce({
        data: {
          ...preEditMsg301WithoutUpdatedAt,
          content: 'Corrected operator text',
          content_attributes: {
            is_edited: true,
            edited_at: '2026-11-25T19:30:06.250Z',
          },
          updated_at: '2026-11-25T19:30:06.250Z',
        },
      });
      await actions.updateMessageContent(
        { commit: harness.localCommit, state: harness.state },
        {
          conversationId: 55,
          messageId: 301,
          content: 'Corrected operator text',
        }
      );

      // Realtime message.updated arrives for msg 302 within the SAME integer second (5.600Z > 5.100Z)
      await actions.updateMessage(
        {
          commit: harness.localCommit,
          dispatch: harness.localDispatch,
          state: harness.state,
        },
        {
          ...preEditMsg302SameSecondIso,
          content: 'Telegram edited in same second',
          content_attributes: { edited: true },
          updated_at: '2026-11-25T19:30:05.600Z',
        }
      );

      // Now both stale HTTP history pages resolve with pre-edit payloads
      resolveConvHistory({
        data: {
          meta: {},
          payload: [preEditMsg301WithoutUpdatedAt, preEditMsg302SameSecondIso],
        },
      });
      resolveThreadHistory({
        data: {
          meta: {},
          payload: [
            {
              ...preEditMsg301WithoutUpdatedAt,
              channel_inbox_id: 5,
              channel_type: 'Channel::Whatsapp',
            },
            {
              ...preEditMsg302SameSecondIso,
              channel_inbox_id: 5,
              channel_type: 'Channel::Whatsapp',
            },
          ],
        },
      });
      await Promise.all([convHistoryPromise, threadHistoryPromise]);

      const conv = harness.state.allConversations.find(c => c.id === 55);
      const thread = harness.state.allConversations.find(c => c.id === 550);

      [conv, thread].forEach(target => {
        const m301 = target.messages.find(m => m.id === 301);
        const m302 = target.messages.find(m => m.id === 302);
        expect(m301).toMatchObject({
          id: 301,
          content: 'Corrected operator text',
          content_attributes: {
            is_edited: true,
            edited_at: '2026-11-25T19:30:06.250Z',
          },
          updated_at: '2026-11-25T19:30:06.250Z',
        });
        expect(m302).toMatchObject({
          id: 302,
          content: 'Telegram edited in same second',
          content_attributes: { edited: true },
          updated_at: '2026-11-25T19:30:05.600Z',
        });
        expect(target.last_non_activity_message).toMatchObject({
          id: 302,
          content: 'Telegram edited in same second',
        });
      });

      // Thread channel display badges remain intact after edit + stale history sync
      expect(thread.messages.find(m => m.id === 301).channel_inbox_id).toBe(5);
      expect(thread.messages.find(m => m.id === 302).channel_inbox_id).toBe(5);
    });

    it('P1 #2: updateMessageContent during in-flight reconcileConversationList preserves edited card preview and message', async () => {
      axios.get.mockReset();
      axios.patch.mockReset();

      const preEditPreview = {
        id: 401,
        conversation_id: 66,
        message_type: 1,
        content_type: 'text',
        status: 'sent',
        content: 'Before operator edit',
        content_attributes: {},
        created_at: 1795636000,
        source_id: 'wamid.401',
      };

      const harness = createHarness({
        allConversations: [
          {
            id: 66,
            status: 'open',
            meta: {},
            updated_at: 1795636000,
            last_activity_at: 1795636000,
            last_non_activity_message: { ...preEditPreview },
            messages: [{ ...preEditPreview }],
          },
        ],
      });

      let resolveList;
      axios.get.mockImplementationOnce(
        () =>
          new Promise(resolve => {
            resolveList = resolve;
          })
      );
      axios.patch.mockResolvedValueOnce({
        data: {
          ...preEditPreview,
          content: 'After operator edit',
          content_attributes: {
            is_edited: true,
            edited_at: '2026-11-25T19:46:42.000Z',
          },
          updated_at: '2026-11-25T19:46:42.000Z',
        },
      });

      const reconcilePromise = actions.reconcileConversationList(
        {
          commit: harness.localCommit,
          dispatch: harness.localDispatch,
          state: harness.state,
          rootState: harness.rootState,
        },
        { communicationThreadMode: false }
      );

      await actions.updateMessageContent(
        { commit: harness.localCommit, state: harness.state },
        { conversationId: 66, messageId: 401, content: 'After operator edit' }
      );

      resolveList({
        data: {
          data: {
            meta: {},
            payload: [
              {
                id: 66,
                status: 'open',
                meta: {},
                updated_at: 1795636000,
                last_activity_at: 1795636000,
                last_non_activity_message: { ...preEditPreview },
                messages: [{ ...preEditPreview }],
              },
            ],
          },
        },
      });
      await reconcilePromise;

      const card66 = harness.state.allConversations[0];
      expect(card66.last_non_activity_message).toMatchObject({
        id: 401,
        content: 'After operator edit',
        content_attributes: { is_edited: true },
      });
      expect(card66.messages[0]).toMatchObject({
        id: 401,
        content: 'After operator edit',
      });
    });

    describe('QA R3 P1: page-1 list loaders preserve post-read incoming messages and read/unread transitions', () => {
      afterEach(() => {
        vi.restoreAllMocks();
      });

      const buildMsg = (
        id,
        conversationId,
        createdAt,
        content = `Msg ${id}`
      ) => ({
        id,
        conversation_id: conversationId,
        message_type: 0,
        content_type: 'text',
        status: 'sent',
        content,
        created_at: createdAt,
      });

      const buildConvCard = (id, msg, unreadCount, overrides = {}) => ({
        id,
        status: 'open',
        meta: { sender: { id: id * 10, name: `Contact ${id}` } },
        updated_at: 1700000100,
        last_activity_at: 1700000100,
        last_incoming_message_at: 1700000100,
        agent_last_seen_at: unreadCount > 0 ? 1700000050 : 1700000105,
        unread_count: unreadCount,
        last_non_activity_message: { ...msg },
        messages: [{ ...msg }],
        ...overrides,
      });

      it.each([
        { loaderName: 'fetchAllConversations', filtered: false },
        { loaderName: 'fetchFilteredConversations', filtered: true },
      ])(
        '$loaderName (page 1): preserves message 603 + unread_count 1 after markMessagesRead -> addMessage(603) -> stale page 1, plus (a) read-only, (b) unread-only, (c) incoming-only',
        async ({ filtered }) => {
          const msg79Old = buildMsg(602, 79, 1700000100, 'Previous incoming');
          const msg80Old = buildMsg(602, 80, 1700000100, 'Read without reply');
          const msg81Old = buildMsg(602, 81, 1700000100, 'Marked unread');
          const msg82Old = buildMsg(
            602,
            82,
            1700000100,
            'Incoming without read'
          );

          const harness = createHarness({
            selectedChatId: null,
            conversationFilters: {
              status: 'open',
              assigneeType: 'all',
              page: 1,
            },
            allConversations: [
              buildConvCard(79, msg79Old, 1),
              buildConvCard(80, msg80Old, 1),
              buildConvCard(81, msg81Old, 0),
              buildConvCard(82, msg82Old, 0),
            ],
          });

          vi.spyOn(ConversationApi, 'meta').mockResolvedValue({
            data: { meta: {} },
          });

          let resolvePage1;
          const page1Promise = new Promise(resolve => {
            resolvePage1 = resolve;
          });
          if (filtered) {
            vi.spyOn(ConversationApi, 'filter').mockReturnValueOnce(
              page1Promise
            );
          } else {
            vi.spyOn(ConversationApi, 'get').mockReturnValueOnce(page1Promise);
          }

          vi.spyOn(ConversationApi, 'markMessageRead').mockImplementation(
            ({ id }) =>
              Promise.resolve({
                data: { id, agent_last_seen_at: 1700000120 },
              })
          );
          vi.spyOn(ConversationApi, 'markMessagesUnread').mockResolvedValueOnce(
            {
              data: { id: 81, unread_count: 1, agent_last_seen_at: 1700000099 },
            }
          );

          const context = {
            commit: harness.localCommit,
            dispatch: harness.localDispatch,
            state: harness.state,
            rootState: harness.rootState,
          };

          const fetchPromise = filtered
            ? actions.fetchFilteredConversations(context, {
                queryData: [{ attribute_key: 'status', values: ['open'] }],
                page: 1,
              })
            : actions.fetchAllConversations(context);

          // Exact P1 sequence on unselected card 79: markMessagesRead (1 -> 0), then new incoming 603 (-> 1)
          await actions.markMessagesRead(context, { id: 79 });
          expect(
            harness.state.allConversations.find(c => c.id === 79).unread_count
          ).toBe(0);

          const msg603 = {
            ...buildMsg(603, 79, 1700000200, 'New incoming after mark-read'),
            conversation: { unread_count: 1, last_activity_at: 1700000200 },
          };
          await actions.addMessage(context, msg603);
          expect(
            harness.state.allConversations.find(c => c.id === 79)
          ).toMatchObject({
            unread_count: 1,
            last_non_activity_message: expect.objectContaining({ id: 603 }),
          });

          // (a) Card 80: markMessagesRead WITHOUT subsequent incoming message
          await actions.markMessagesRead(context, { id: 80 });
          // (b) Card 81: markMessagesUnread (0 -> 1)
          await actions.markMessagesUnread(context, { id: 81 });
          // (c) Card 82: new incoming message 604 WITHOUT markMessagesRead
          await actions.addMessage(context, {
            ...buildMsg(604, 82, 1700000210, 'Fresh incoming without read'),
            conversation: { unread_count: 1, last_activity_at: 1700000210 },
          });

          const stalePayload = [
            // Stale snapshot for 79 carries old message 602 and unread_count 0
            buildConvCard(79, msg79Old, 0, {
              updated_at: 1700000120,
              agent_last_seen_at: 1700000120,
            }),
            // Stale snapshot for 80 still has unread_count 1
            buildConvCard(80, msg80Old, 1),
            // Stale snapshot for 81 still has unread_count 0
            buildConvCard(81, msg81Old, 0),
            // Stale snapshot for 82 still has old message 602 and unread_count 0
            buildConvCard(82, msg82Old, 0),
          ];

          resolvePage1(
            filtered
              ? { data: { meta: {}, payload: stalePayload } }
              : { data: { data: { meta: {}, payload: stalePayload } } }
          );
          await fetchPromise;

          const card79 = harness.state.allConversations.find(c => c.id === 79);
          const card80 = harness.state.allConversations.find(c => c.id === 80);
          const card81 = harness.state.allConversations.find(c => c.id === 81);
          const card82 = harness.state.allConversations.find(c => c.id === 82);

          expect(card79.unread_count).toBe(1);
          expect(card79.last_non_activity_message.id).toBe(603);

          expect(card80.unread_count).toBe(0);
          expect(card80.last_non_activity_message.id).toBe(602);

          expect(card81.unread_count).toBe(1);

          expect(card82.unread_count).toBe(1);
          expect(card82.last_non_activity_message.id).toBe(604);
        }
      );

      it.each([
        { loaderName: 'fetchCommunicationThreads', filtered: false },
        {
          loaderName: 'fetchFilteredConversations (communicationThreadMode)',
          filtered: true,
        },
      ])(
        '$loaderName (page 1): preserves message 603 + unread_count 1 after markCommunicationThreadRead -> incoming 603 -> stale page 1, plus (a)/(b)/(c)',
        async ({ filtered }) => {
          const buildRawThread = (
            id,
            childConvId,
            msg,
            unreadCount,
            extra = {}
          ) => ({
            id,
            status: 'open',
            updated_at: 1700000100,
            last_activity_at: 1700000100,
            last_incoming_message_at: 1700000100,
            agent_last_seen_at: unreadCount > 0 ? 1700000050 : 1700000105,
            unread_count: unreadCount,
            contact: { id: id * 10, name: `Thread Contact ${id}` },
            conversation_ids: [childConvId],
            channels: [
              {
                conversation_id: childConvId,
                inbox_id: 4,
                unread_count: unreadCount,
                agent_last_seen_at: unreadCount > 0 ? 1700000050 : 1700000105,
              },
            ],
            last_non_activity_message: { ...msg },
            messages: [{ ...msg }],
            ...extra,
          });

          const raw79 = buildRawThread(
            179,
            1790,
            buildMsg(602, 1790, 1700000100),
            1
          );
          const raw80 = buildRawThread(
            180,
            1800,
            buildMsg(602, 1800, 1700000100),
            1
          );
          const raw81 = buildRawThread(
            181,
            1810,
            buildMsg(602, 1810, 1700000100),
            0
          );
          const raw82 = buildRawThread(
            182,
            1820,
            buildMsg(602, 1820, 1700000100),
            0
          );

          const harness = createHarness({
            selectedChatId: null,
            selectedChatType: 'communication_thread',
            conversationFilters: {
              status: 'open',
              assigneeType: 'all',
              page: 1,
              communicationThreadMode: true,
            },
            allConversations: [raw79, raw80, raw81, raw82].map(item => ({
              ...item,
              is_communication_thread: true,
              meta: { sender: item.contact },
            })),
          });

          vi.spyOn(
            CommunicationThreadApi,
            'sidebarUnreadCounts'
          ).mockResolvedValue({ data: { counts: {} } });
          vi.spyOn(
            CommunicationThreadApi,
            'filterSidebarUnreadCounts'
          ).mockResolvedValue({ data: { counts: {} } });

          let resolvePage1;
          const page1Promise = new Promise(resolve => {
            resolvePage1 = resolve;
          });
          if (filtered) {
            vi.spyOn(CommunicationThreadApi, 'filter').mockReturnValueOnce(
              page1Promise
            );
          } else {
            vi.spyOn(CommunicationThreadApi, 'get').mockReturnValueOnce(
              page1Promise
            );
          }

          vi.spyOn(
            CommunicationThreadApi,
            'markMessageRead'
          ).mockImplementation(({ id }) =>
            Promise.resolve({
              data: {
                id,
                unread_count: 0,
                agent_last_seen_at: 1700000120,
                sidebar_counts_refresh_required: false,
              },
            })
          );
          vi.spyOn(
            CommunicationThreadApi,
            'markMessagesUnread'
          ).mockResolvedValueOnce({
            data: {
              id: 181,
              unread_count: 1,
              agent_last_seen_at: 1700000099,
            },
          });

          const context = {
            commit: harness.localCommit,
            dispatch: harness.localDispatch,
            state: harness.state,
            rootState: harness.rootState,
          };

          const fetchPromise = filtered
            ? actions.fetchFilteredConversations(context, {
                communicationThreadMode: true,
                queryData: [{ attribute_key: 'status', values: ['open'] }],
                page: 1,
              })
            : actions.fetchCommunicationThreads(context);

          // Exact P1 on unselected thread 179: markCommunicationThreadRead -> new incoming 603 -> stale page 1
          await actions.markCommunicationThreadRead(context, { id: 179 });
          expect(
            harness.state.allConversations.find(c => c.id === 179).unread_count
          ).toBe(0);

          const msg603 = {
            ...buildMsg(603, 1790, 1700000200, 'Thread incoming after read'),
            communication_thread_id: 179,
          };
          await actions.updateCommunicationThreadRealtime(context, {
            id: 179,
            communication_thread_id: 179,
            updated_at: 1700000200,
            last_activity_at: 1700000200,
            unread_count: 1,
            last_non_activity_message: msg603,
            message: msg603,
          });
          expect(
            harness.state.allConversations.find(c => c.id === 179)
          ).toMatchObject({
            unread_count: 1,
            last_non_activity_message: expect.objectContaining({ id: 603 }),
          });

          // (a) Thread 180: markCommunicationThreadRead alone
          await actions.markCommunicationThreadRead(context, { id: 180 });
          // (b) Thread 181: markMessagesUnread (0 -> 1)
          await actions.markMessagesUnread(context, {
            id: 181,
            conversationType: 'communication_thread',
          });
          // (c) Thread 182: new incoming 604 without markCommunicationThreadRead
          const msg604 = {
            ...buildMsg(604, 1820, 1700000210, 'Thread incoming without read'),
            communication_thread_id: 182,
          };
          await actions.updateCommunicationThreadRealtime(context, {
            id: 182,
            communication_thread_id: 182,
            updated_at: 1700000210,
            last_activity_at: 1700000210,
            unread_count: 1,
            last_non_activity_message: msg604,
            message: msg604,
          });

          resolvePage1({
            data: {
              data: {
                meta: {},
                payload: [
                  buildRawThread(
                    179,
                    1790,
                    buildMsg(602, 1790, 1700000100),
                    0,
                    { updated_at: 1700000120, agent_last_seen_at: 1700000120 }
                  ),
                  raw80,
                  raw81,
                  raw82,
                ],
              },
            },
          });
          await fetchPromise;

          const thread179 = harness.state.allConversations.find(
            c => c.id === 179
          );
          const thread180 = harness.state.allConversations.find(
            c => c.id === 180
          );
          const thread181 = harness.state.allConversations.find(
            c => c.id === 181
          );
          const thread182 = harness.state.allConversations.find(
            c => c.id === 182
          );

          expect(thread179.unread_count).toBe(1);
          expect(thread179.last_non_activity_message.id).toBe(603);

          expect(thread180.unread_count).toBe(0);
          expect(thread180.last_non_activity_message.id).toBe(602);

          expect(thread181.unread_count).toBe(1);

          expect(thread182.unread_count).toBe(1);
          expect(thread182.last_non_activity_message.id).toBe(604);
        }
      );

      it('preserves message 603 + unread_count 1 via chronological replay even when allConversations was empty before stale page 1 resolved', async () => {
        const msg602 = buildMsg(602, 79, 1700000100, 'Older snapshot message');
        const harness = createHarness({
          selectedChatId: null,
          conversationFilters: { status: 'open', assigneeType: 'all', page: 1 },
          allConversations: [],
        });

        vi.spyOn(ConversationApi, 'meta').mockResolvedValue({
          data: { meta: {} },
        });
        let resolvePage1;
        vi.spyOn(ConversationApi, 'get').mockReturnValueOnce(
          new Promise(resolve => {
            resolvePage1 = resolve;
          })
        );
        vi.spyOn(ConversationApi, 'markMessageRead').mockResolvedValueOnce({
          data: { id: 79, agent_last_seen_at: 1700000120 },
        });

        const context = {
          commit: harness.localCommit,
          dispatch: harness.localDispatch,
          state: harness.state,
          rootState: harness.rootState,
        };

        const fetchPromise = actions.fetchAllConversations(context);
        await actions.markMessagesRead(context, { id: 79 });
        await actions.addMessage(context, {
          ...buildMsg(
            603,
            79,
            1700000200,
            'Arrived before first list resolved'
          ),
          conversation: { unread_count: 1, last_activity_at: 1700000200 },
        });

        resolvePage1({
          data: {
            data: {
              meta: {},
              payload: [
                buildConvCard(79, msg602, 0, {
                  updated_at: 1700000120,
                  agent_last_seen_at: 1700000120,
                }),
              ],
            },
          },
        });
        await fetchPromise;

        const card79 = harness.state.allConversations.find(c => c.id === 79);
        expect(card79.unread_count).toBe(1);
        expect(card79.last_non_activity_message.id).toBe(603);
      });

      it('does not leak foreign conversation attachments into an open communication thread sharing the same numeric id', async () => {
        const state = {
          allConversations: [
            {
              id: 501,
              is_communication_thread: true,
              conversation_ids: [900],
              channels: [{ conversation_id: 900, inbox_id: 199 }],
              messages: [],
            },
            {
              id: 501,
              is_communication_thread: false,
              inbox_id: 42,
              messages: [],
            },
          ],
          attachments: {},
          attachmentTotals: {},
          fullyLoadedAttachments: {},
          selectedChatId: 501,
          selectedChatType: 'communication_thread',
        };
        const localCommit = (type, payload) => mutations[type](state, payload);
        const threadAttachmentsSpy = vi
          .spyOn(CommunicationThreadApi, 'attachments')
          .mockResolvedValue({
            data: { payload: [], meta: { total_count: 0 } },
          });

        try {
          await actions.fetchAllAttachments(
            { commit: localCommit, state },
            { conversationId: 501, isCommunicationThread: true }
          );

          expect(getters.getSelectedChatAttachments(state)).toEqual([]);
          expect(getters.getSelectedChatAttachmentsTotal(state)).toBe(0);
          expect(getters.getSelectedChatAttachmentsLoaded(state)).toBe(true);

          await ['sent', 'delivered', 'read'].reduce(
            (chain, status, idx) =>
              chain.then(() =>
                actions.updateMessage(
                  { commit: localCommit, state, rootGetters: {} },
                  {
                    id: 700 + idx,
                    conversation_id: 501,
                    inbox_id: 42,
                    message_type: 1,
                    status,
                    created_at: 1796320000 + idx,
                    attachments: [
                      {
                        id: 800 + idx,
                        message_id: 700 + idx,
                        file_type: 'file',
                        data_url: `https://example.com/foreign-${idx}.pdf`,
                      },
                    ],
                  }
                )
              ),
            Promise.resolve()
          );

          // Open thread 501 remains completely unaffected (0 files, 0 total)
          expect(state.allConversations[0].messages).toHaveLength(0);
          expect(getters.getSelectedChatAttachments(state)).toEqual([]);
          expect(getters.getSelectedChatAttachmentsTotal(state)).toBe(0);
          expect(getters.getSelectedChatAttachmentsLoaded(state)).toBe(true);

          // Ordinary conversation 501 keeps its own isolated attachments
          state.selectedChatType = 'conversation';
          expect(
            getters.getSelectedChatAttachments(state).map(item => item.id)
          ).toEqual([800, 801, 802]);
        } finally {
          threadAttachmentsSpy.mockRestore();
        }
      });

      it('removes the last unlinked channel on HTTP show and full realtime event while preserving it on partial payloads', async () => {
        const linkedInstagram = {
          conversation_id: 29999,
          inbox_id: 101,
          channel_key: 'conversation:29999',
          channel: 'Channel::Instagram',
          status: 'resolved',
          can_reply: false,
          can_send_text: false,
          requires_template: false,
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

        const createState = () => ({
          selectedChatId: 14581,
          selectedChatType: 'communication_thread',
          allConversations: [
            {
              id: 14581,
              communication_thread_id: 14581,
              is_communication_thread: true,
              conversation_ids: [29999],
              channels: [linkedInstagram, unlinkedWhatsapp],
              can_reply: true,
              updated_at: 1796310000,
              messages: [],
              meta: { sender: { id: 77 } },
            },
          ],
          attachments: {},
          attachmentTotals: {},
          fullyLoadedAttachments: {},
          deletionRevision: 0,
          deletionScope: null,
        });

        // 1. HTTP show removes last unlinked channel even with 0 unlinked channels in response
        const httpState = createState();
        const httpCommit = (type, payload) => {
          if (mutations[type]) mutations[type](httpState, payload);
        };
        const showSpy = vi
          .spyOn(CommunicationThreadApi, 'show')
          .mockResolvedValue({
            data: {
              id: 14581,
              conversation_ids: [29999],
              channels: [linkedInstagram],
              updated_at: 1796310010,
              meta: { sender: { id: 77 } },
            },
          });

        try {
          await actions.getCommunicationThread(
            {
              commit: httpCommit,
              dispatch: vi.fn(),
              rootState: {},
              state: httpState,
              rootGetters: { getCurrentUser: { id: 1 } },
            },
            14581
          );
          expect(httpState.allConversations[0].channels).toEqual([
            expect.objectContaining({ conversation_id: 29999, inbox_id: 101 }),
          ]);
          expect(httpState.allConversations[0].can_reply).toBe(false);
        } finally {
          showSpy.mockRestore();
        }

        // 2. Full realtime event (channels_complete: true) removes last unlinked channel
        const rtState = createState();
        const rtCommit = (type, payload) => {
          if (mutations[type]) mutations[type](rtState, payload);
        };
        await actions.updateCommunicationThreadRealtime(
          { commit: rtCommit, dispatch: vi.fn(), state: rtState },
          {
            id: 14581,
            communication_thread_id: 14581,
            is_communication_thread: true,
            conversation_ids: [29999],
            channels_complete: true,
            channels: [linkedInstagram],
            updated_at: 1796310020,
          }
        );
        expect(rtState.allConversations[0].channels).toEqual([
          expect.objectContaining({ conversation_id: 29999, inbox_id: 101 }),
        ]);
        expect(rtState.allConversations[0].can_reply).toBe(false);

        // 3. Partial realtime payload (without channels_complete: true) still preserves unlinked channel
        const partialState = createState();
        const partialCommit = (type, payload) => {
          if (mutations[type]) mutations[type](partialState, payload);
        };
        await actions.updateCommunicationThreadRealtime(
          { commit: partialCommit, dispatch: vi.fn(), state: partialState },
          {
            id: 14581,
            communication_thread_id: 14581,
            is_communication_thread: true,
            conversation_ids: [29999],
            channels: [linkedInstagram],
            updated_at: 1796310020,
          }
        );
        expect(partialState.allConversations[0].channels).toHaveLength(2);
        expect(partialState.allConversations[0].can_reply).toBe(true);
      });

      it('clears deleted files from both thread and conversation caches on remote delete and blocks delayed read re-addition', async () => {
        const attachment = {
          id: 951,
          message_id: 8501,
          file_type: 'file',
          data_url: 'https://example.com/contract.pdf',
        };
        const initialMessage = {
          id: 8501,
          conversation_id: 29999,
          communication_thread_id: 14581,
          inbox_id: 199,
          content: 'Contract',
          message_type: 1,
          status: 'sent',
          created_at: 1796321000,
          updated_at: 1796321000,
          content_attributes: {},
          attachments: [attachment],
        };

        const buildState = () => ({
          selectedChatId: 14581,
          selectedChatType: 'communication_thread',
          allConversations: [
            {
              id: 14581,
              communication_thread_id: 14581,
              is_communication_thread: true,
              conversation_ids: [29999],
              channels: [{ conversation_id: 29999, inbox_id: 199 }],
              messages: [{ ...initialMessage }],
            },
            {
              id: 29999,
              is_communication_thread: false,
              inbox_id: 199,
              messages: [{ ...initialMessage }],
            },
          ],
          attachments: {
            'communication_thread:14581': [attachment],
            'conversation:29999': [attachment],
          },
          attachmentTotals: {
            'communication_thread:14581': 1,
            'conversation:29999': 1,
          },
          fullyLoadedAttachments: {
            'communication_thread:14581': true,
            'conversation:29999': true,
          },
        });

        // (a) Another operator deletes the file -> realtime updateMessage clears BOTH caches
        const remoteState = buildState();
        const remoteCommit = (type, payload) => {
          if (mutations[type]) mutations[type](remoteState, payload);
        };
        await actions.updateMessage(
          { commit: remoteCommit, state: remoteState, rootGetters: {} },
          {
            ...initialMessage,
            content: 'This message was deleted',
            status: 'read',
            updated_at: 1796321005,
            content_attributes: { deleted: true },
            attachments: undefined,
          }
        );
        expect(remoteState.attachments['communication_thread:14581']).toEqual(
          []
        );
        expect(remoteState.attachmentTotals['communication_thread:14581']).toBe(
          0
        );
        expect(remoteState.attachments['conversation:29999']).toEqual([]);
        expect(remoteState.attachmentTotals['conversation:29999']).toBe(0);

        // (a2) Another operator deletes via communication_thread.updated only -> clears BOTH caches
        const threadOnlyState = buildState();
        const threadOnlyCommit = (type, payload) => {
          if (mutations[type]) mutations[type](threadOnlyState, payload);
        };
        await actions.updateCommunicationThreadRealtime(
          {
            commit: threadOnlyCommit,
            dispatch: vi.fn(),
            state: threadOnlyState,
          },
          {
            id: 14581,
            communication_thread_id: 14581,
            is_communication_thread: true,
            conversation_ids: [29999],
            updated_at: 1796321006,
            message: {
              ...initialMessage,
              content: 'This message was deleted',
              status: 'sent',
              updated_at: 1796321006,
              content_attributes: { deleted: true },
              attachments: undefined,
            },
          }
        );
        expect(
          threadOnlyState.attachments['communication_thread:14581']
        ).toEqual([]);
        expect(threadOnlyState.attachments['conversation:29999']).toEqual([]);

        // (b) Local delete followed by delayed read event carrying stale attachment must NOT re-add to either cache
        const localState = buildState();
        const localCommit = (type, payload) => {
          if (mutations[type]) mutations[type](localState, payload);
        };
        const deleteSpy = vi.spyOn(MessageApi, 'delete').mockResolvedValue({
          data: {
            ...initialMessage,
            content: 'This message was deleted',
            status: 'sent',
            updated_at: 1796321010,
            content_attributes: { deleted: true },
            attachments: [],
          },
        });
        try {
          await actions.deleteMessage(
            { commit: localCommit, state: localState },
            { conversationId: 29999, messageId: 8501 }
          );
          expect(localState.attachments['communication_thread:14581']).toEqual(
            []
          );
          expect(localState.attachments['conversation:29999']).toEqual([]);

          // Delayed read receipt arrives with pre-delete attachments
          await actions.updateMessage(
            { commit: localCommit, state: localState, rootGetters: {} },
            {
              ...initialMessage,
              status: 'read',
              updated_at: 1796321015,
              content_attributes: {},
              attachments: [attachment],
            }
          );
          expect(localState.attachments['communication_thread:14581']).toEqual(
            []
          );
          expect(
            localState.attachmentTotals['communication_thread:14581']
          ).toBe(0);
          expect(localState.attachments['conversation:29999']).toEqual([]);
          expect(localState.attachmentTotals['conversation:29999']).toBe(0);
          expect(
            localState.allConversations[0].messages[0].attachments
          ).toEqual([]);
          expect(
            localState.allConversations[1].messages[0].attachments
          ).toEqual([]);
        } finally {
          deleteSpy.mockRestore();
        }
      });
    });
  });
});

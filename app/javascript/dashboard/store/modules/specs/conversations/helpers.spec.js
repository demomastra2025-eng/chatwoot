import { MESSAGE_TYPE } from 'shared/constants/messages';
import {
  findPendingMessageIndex,
  applyPageFilters,
  filterByInbox,
  filterByTeam,
  filterByLabel,
  filterByUnread,
  filterByUnattended,
  applyRoleFilter,
  getLastNonActivityMessage,
  sortComparator,
} from '../../conversations/helpers';

const conversationList = [
  {
    id: 1,
    inbox_id: 2,
    status: 'open',
    meta: {},
    labels: ['sales', 'dev'],
  },
  {
    id: 2,
    inbox_id: 2,
    status: 'open',
    meta: {},
    labels: ['dev'],
  },
  {
    id: 11,
    inbox_id: 3,
    status: 'resolved',
    meta: { team: { id: 5 } },
    labels: [],
  },
  {
    id: 22,
    inbox_id: 4,
    status: 'pending',
    meta: { team: { id: 5 } },
    labels: ['sales'],
  },
];

describe('#findPendingMessageIndex', () => {
  it('returns the correct index of pending message with id', () => {
    const chat = {
      messages: [{ id: 1, status: 'progress' }],
    };
    const message = { echo_id: 1 };
    expect(findPendingMessageIndex(chat, message)).toEqual(0);
  });

  it('returns -1 if pending message with id is not present', () => {
    const chat = {
      messages: [{ id: 1, status: 'progress' }],
    };
    const message = { echo_id: 2 };
    expect(findPendingMessageIndex(chat, message)).toEqual(-1);
  });

  it('matches a stale outgoing pending message to an accepted server message without echo_id', () => {
    const chat = {
      messages: [
        {
          id: 'temp-1',
          status: 'progress',
          message_type: 1,
          conversation_id: 22,
          content: 'Здравствуйте',
          created_at: 100,
        },
      ],
    };
    const message = {
      id: 393095,
      status: 'delivered',
      message_type: 1,
      conversation_id: 22,
      content: 'Здравствуйте',
      created_at: 104,
      source_id: 'wamid.example',
    };

    expect(findPendingMessageIndex(chat, message)).toEqual(0);
  });

  it('does not match a stale pending message when content differs', () => {
    const chat = {
      messages: [
        {
          id: 'temp-1',
          status: 'progress',
          message_type: 1,
          conversation_id: 22,
          content: 'Первое сообщение',
          created_at: 100,
        },
      ],
    };
    const message = {
      id: 393095,
      status: 'delivered',
      message_type: 1,
      conversation_id: 22,
      content: 'Другое сообщение',
      created_at: 104,
      source_id: 'wamid.example',
    };

    expect(findPendingMessageIndex(chat, message)).toEqual(-1);
  });

  it('does not match a stale pending message from another child conversation', () => {
    const chat = {
      messages: [
        {
          id: 'temp-1',
          status: 'progress',
          message_type: 1,
          conversation_id: 22,
          content: 'Здравствуйте',
          created_at: 100,
        },
      ],
    };
    const message = {
      id: 393095,
      status: 'delivered',
      message_type: 1,
      conversation_id: 23,
      content: 'Здравствуйте',
      created_at: 104,
      source_id: 'wamid.example',
    };

    expect(findPendingMessageIndex(chat, message)).toEqual(-1);
  });
});

describe('#applyPageFilters', () => {
  describe('#filter-team', () => {
    it('returns true if conversation has team and team filter is active', () => {
      const filters = {
        status: 'resolved',
        teamId: 5,
      };
      expect(applyPageFilters(conversationList[2], filters)).toEqual(true);
    });
    it('returns true if conversation has no team and team filter is active', () => {
      const filters = {
        status: 'open',
        teamId: 5,
      };
      expect(applyPageFilters(conversationList[0], filters)).toEqual(false);
    });
  });

  describe('#filter-inbox', () => {
    it('returns true if conversation has inbox and inbox filter is active', () => {
      const filters = {
        status: 'pending',
        inboxId: 4,
      };
      expect(applyPageFilters(conversationList[3], filters)).toEqual(true);
    });
    it('returns true if conversation has no inbox and inbox filter is active', () => {
      const filters = {
        status: 'open',
        inboxId: 5,
      };
      expect(applyPageFilters(conversationList[0], filters)).toEqual(false);
    });
  });

  describe('#filter-labels', () => {
    it('returns true if conversation has labels and labels filter is active', () => {
      const filters = {
        status: 'open',
        labels: ['dev'],
      };
      expect(applyPageFilters(conversationList[0], filters)).toEqual(true);
    });
    it('returns true if conversation has no inbox and inbox filter is active', () => {
      const filters = {
        status: 'open',
        labels: ['dev'],
      };
      expect(applyPageFilters(conversationList[2], filters)).toEqual(false);
    });
  });

  describe('#filter-unread', () => {
    it('returns true when unread filter is active and unread_count is greater than zero', () => {
      const conversation = { ...conversationList[0], unread_count: 2 };

      expect(
        applyPageFilters(conversation, { status: 'open', unread: true })
      ).toEqual(true);
    });

    it('returns false when unread filter is active and unread_count is zero', () => {
      const conversation = { ...conversationList[0], unread_count: 0 };

      expect(
        applyPageFilters(conversation, { status: 'open', unread: true })
      ).toEqual(false);
    });
  });

  describe('#filter-status', () => {
    it('returns true if conversation has status and status filter is active', () => {
      const filters = {
        status: 'open',
      };
      expect(applyPageFilters(conversationList[1], filters)).toEqual(true);
    });
    it('returns true if conversation has status and status filter is all', () => {
      const filters = {
        status: 'all',
      };
      expect(applyPageFilters(conversationList[1], filters)).toEqual(true);
    });

    it('matches a communication thread only by its own status, never by the status of a channel', () => {
      const communicationThread = {
        id: 2148,
        is_communication_thread: true,
        status: 'open',
        inbox_id: 158,
        channels: [
          { conversation_id: 20688, status: 'pending', inbox_id: 24 },
          { conversation_id: 20871, status: 'open', inbox_id: 158 },
          { conversation_id: 20990, status: 'resolved', inbox_id: 31 },
        ],
        meta: {},
      };

      expect(applyPageFilters(communicationThread, { status: 'open' })).toEqual(
        true
      );
      expect(applyPageFilters(communicationThread, { status: 'all' })).toEqual(
        true
      );
      ['pending', 'snoozed', 'resolved'].forEach(status => {
        expect(applyPageFilters(communicationThread, { status })).toEqual(
          false
        );
      });
    });
    it('keeps ordinary child conversations on their own status even when communication_thread_id is present', () => {
      const childConversation = {
        id: 20688,
        communication_thread_id: 2148,
        status: 'open',
        inbox_id: 158,
        channels: [{ conversation_id: 20688, status: 'pending', inbox_id: 24 }],
        meta: {},
      };

      expect(
        applyPageFilters(childConversation, {
          status: 'pending',
          inboxId: 24,
        })
      ).toEqual(false);
    });
    it('returns false when the status is not the one of the thread, even if a channel in that inbox has it', () => {
      const communicationThread = {
        id: 2148,
        is_communication_thread: true,
        status: 'open',
        inbox_id: 158,
        channels: [
          { conversation_id: 20688, status: 'pending', inbox_id: 24 },
          { conversation_id: 20871, status: 'open', inbox_id: 158 },
        ],
        meta: {},
      };

      expect(
        applyPageFilters(communicationThread, {
          status: 'pending',
          inboxId: 158,
        })
      ).toEqual(false);
    });
  });

  describe('#filter-communication-thread-inbox', () => {
    it('returns true if communication thread has a channel in the inbox, whatever the status of that channel', () => {
      const communicationThread = {
        id: 2148,
        is_communication_thread: true,
        status: 'open',
        inbox_id: 158,
        channels: [
          { conversation_id: 20688, status: 'resolved', inbox_id: 24 },
          { conversation_id: 20871, status: 'open', inbox_id: 158 },
        ],
        meta: {},
      };

      expect(
        applyPageFilters(communicationThread, {
          status: 'open',
          inboxId: 24,
        })
      ).toEqual(true);
      expect(
        applyPageFilters(communicationThread, {
          status: 'open',
          inboxId: 99,
        })
      ).toEqual(false);
    });
  });
});

describe('#filterByInbox', () => {
  it('returns true if conversation has inbox filter active', () => {
    const inboxId = '1';
    const chatInboxId = 1;
    expect(filterByInbox(true, inboxId, chatInboxId)).toEqual(true);
  });
  it('returns false if inbox filter is not active', () => {
    const inboxId = '1';
    const chatInboxId = 13;
    expect(filterByInbox(true, inboxId, chatInboxId)).toEqual(false);
  });
});

describe('#filterByTeam', () => {
  it('returns true if conversation has team and team filter is active', () => {
    const [teamId, chatTeamId] = ['1', 1];
    expect(filterByTeam(true, teamId, chatTeamId)).toEqual(true);
  });
  it('returns false if team filter is not active', () => {
    const [teamId, chatTeamId] = ['1', 12];
    expect(filterByTeam(true, teamId, chatTeamId)).toEqual(false);
  });
});

describe('#filterByLabel', () => {
  it('returns true if conversation has labels and labels filter is active', () => {
    const labels = ['dev', 'cs'];
    const chatLabels = ['dev', 'cs', 'sales'];
    expect(filterByLabel(true, labels, chatLabels)).toEqual(true);
  });
  it('returns false if conversation has not all labels', () => {
    const labels = ['dev', 'cs', 'sales'];
    const chatLabels = ['cs', 'sales'];
    expect(filterByLabel(true, labels, chatLabels)).toEqual(false);
  });
});

describe('#filterByUnread', () => {
  it('returns true if unread filter is active and unread_count is greater than zero', () => {
    expect(filterByUnread(true, 'true', 1)).toEqual(true);
  });

  it('returns false if unread filter is active and unread_count is zero', () => {
    expect(filterByUnread(true, 'true', 0)).toEqual(false);
  });

  it('keeps previous filter result if unread filter is inactive', () => {
    expect(filterByUnread(true, undefined, 0)).toEqual(true);
  });
});

describe('#filterByUnattended', () => {
  it('returns true if conversation type is unattended and has no first reply', () => {
    expect(filterByUnattended(true, 'unattended', undefined)).toEqual(true);
  });
  it('returns false if conversation type is not unattended and has no first reply', () => {
    expect(filterByUnattended(false, 'mentions', undefined)).toEqual(false);
  });
  it('returns true if conversation type is unattended and has first reply', () => {
    expect(filterByUnattended(true, 'mentions', 123)).toEqual(true);
  });
});

describe('#applyRoleFilter', () => {
  it('treats conversations without meta as unassigned for custom roles', () => {
    expect(
      applyRoleFilter(
        { id: 7 },
        'custom_role',
        ['conversation_unassigned_manage'],
        1
      )
    ).toBe(true);
  });
});

describe('#getLastNonActivityMessage and #sortComparator', () => {
  const AT_0850 = 1732175400;
  const AT_0956 = 1732179360;
  const AT_1030 = 1732181400;
  const AT_1146 = 1732185960;

  it('selects a newer WebSocket message in messages (11:46) over stale apiMessage (09:56) and sorts it above an older chat', () => {
    const staleApiChatWithFreshWsMessage = {
      id: 1,
      created_at: AT_0850,
      last_non_activity_message: {
        id: 101,
        created_at: AT_0956,
        message_type: MESSAGE_TYPE.INCOMING,
        private: false,
      },
      messages: [
        {
          id: 101,
          created_at: AT_0956,
          message_type: MESSAGE_TYPE.INCOMING,
          private: false,
        },
        {
          id: 205,
          created_at: AT_1146,
          message_type: MESSAGE_TYPE.INCOMING,
          private: false,
        },
      ],
    };
    const otherChatAt1030 = {
      id: 2,
      created_at: AT_0850,
      last_non_activity_message: {
        id: 150,
        created_at: AT_1030,
        message_type: MESSAGE_TYPE.INCOMING,
        private: false,
      },
      messages: [],
    };

    expect(getLastNonActivityMessage(staleApiChatWithFreshWsMessage)?.id).toBe(
      205
    );

    const sorted = [otherChatAt1030, staleApiChatWithFreshWsMessage].sort(
      (a, b) => sortComparator(a, b, 'last_activity_at_desc')
    );
    expect(sorted.map(chat => chat.id)).toEqual([1, 2]);

    const sortedLatest = [otherChatAt1030, staleApiChatWithFreshWsMessage].sort(
      (a, b) => sortComparator(a, b, 'latest')
    );
    expect(sortedLatest.map(chat => chat.id)).toEqual([1, 2]);
  });

  it('ignores private notes and activity messages in both apiMessage and messages', () => {
    const conversation = {
      id: 3,
      created_at: AT_0850,
      last_non_activity_message: {
        id: 99,
        created_at: AT_1146,
        message_type: MESSAGE_TYPE.ACTIVITY,
      },
      messages: [
        {
          id: 50,
          created_at: AT_0956,
          message_type: MESSAGE_TYPE.OUTGOING,
          private: false,
        },
        {
          id: 51,
          created_at: AT_1146,
          message_type: MESSAGE_TYPE.OUTGOING,
          private: true,
        },
        {
          id: 52,
          created_at: AT_1146,
          message_type: 'activity',
          private: false,
        },
      ],
    };

    expect(getLastNonActivityMessage(conversation)?.id).toBe(50);
  });

  it('normalizes millisecond and ISO timestamps against unix seconds and tie-breaks deterministically', () => {
    const conversation = {
      id: 4,
      created_at: AT_0850,
      lastNonActivityMessage: {
        id: 10,
        created_at: AT_0956 * 1000,
        message_type: MESSAGE_TYPE.INCOMING,
      },
      messages: [
        {
          id: 11,
          created_at: new Date(AT_1146 * 1000).toISOString(),
          message_type: MESSAGE_TYPE.TEMPLATE,
        },
        {
          id: 12,
          created_at: AT_1146,
          message_type: MESSAGE_TYPE.OUTGOING,
        },
      ],
    };

    expect(getLastNonActivityMessage(conversation)?.id).toBe(12);
  });

  it('ignores messages older than session_started_at when sorting reset communication threads', () => {
    const resetThreadWithPreSessionHistory = {
      id: 10,
      is_communication_thread: true,
      created_at: AT_0850,
      session_started_at: AT_1146,
      last_non_activity_message: null,
      messages: [
        {
          id: 88,
          created_at: AT_1030,
          message_type: MESSAGE_TYPE.INCOMING,
          private: false,
        },
      ],
    };
    const activeThreadAt0956 = {
      id: 11,
      is_communication_thread: true,
      created_at: AT_0850,
      session_started_at: null,
      last_non_activity_message: {
        id: 89,
        created_at: AT_0956,
        message_type: MESSAGE_TYPE.INCOMING,
        private: false,
      },
      messages: [],
    };

    expect(
      getLastNonActivityMessage(resetThreadWithPreSessionHistory)
    ).toBeUndefined();

    const sorted = [resetThreadWithPreSessionHistory, activeThreadAt0956].sort(
      (a, b) => sortComparator(a, b, 'last_activity_at_desc')
    );
    expect(sorted.map(chat => chat.id)).toEqual([11, 10]);
  });

  it('ignores messages from a conversation_id absent from thread.conversation_ids', () => {
    const thread = {
      id: 7,
      communication_thread_id: 7,
      is_communication_thread: true,
      conversation_ids: [11],
      channels: [{ conversation_id: 11, inbox_id: 101 }],
      last_non_activity_message: {
        id: 99,
        conversation_id: 12,
        created_at: AT_1146 + 20,
        message_type: MESSAGE_TYPE.INCOMING,
      },
      messages: [
        {
          id: 100,
          conversation_id: 12,
          created_at: AT_1146 + 10,
          message_type: MESSAGE_TYPE.OUTGOING,
        },
        {
          id: 101,
          conversation_id: 11,
          created_at: AT_1146,
          message_type: MESSAGE_TYPE.INCOMING,
        },
      ],
    };

    expect(getLastNonActivityMessage(thread)?.id).toBe(101);

    const threadWithoutPermittedMessages = {
      ...thread,
      messages: [
        {
          id: 100,
          conversation_id: 12,
          created_at: AT_1146 + 10,
          message_type: MESSAGE_TYPE.OUTGOING,
        },
      ],
    };
    expect(
      getLastNonActivityMessage(threadWithoutPermittedMessages)
    ).toBeUndefined();
  });
});

import { describe, it, expect } from 'vitest';
import {
  applyRoleFilter,
  findMatchingMessageIndices,
  findPendingMessageIndex,
  getMessageEchoId,
  hasPersistedServerMessageId,
  isStalePendingMessageMatch,
  isTemporaryClientMessage,
  resolveInFlightMessageReplay,
} from '../helpers';

describe('Conversation Helpers', () => {
  describe('#getMessageEchoId', () => {
    it('reads top-level echo_id and falls back to additional_attributes.echo_id', () => {
      expect(getMessageEchoId({ echo_id: 'echo-top' })).toBe('echo-top');
      expect(
        getMessageEchoId({ additional_attributes: { echo_id: 'echo-attr' } })
      ).toBe('echo-attr');
      expect(
        getMessageEchoId({
          echo_id: '   ',
          additional_attributes: { echo_id: 'echo-fallback' },
        })
      ).toBe('echo-fallback');
      expect(
        getMessageEchoId({
          echo_id: '',
          additional_attributes: { echo_id: '   ' },
        })
      ).toBeNull();
    });
  });

  describe('#findPendingMessageIndex', () => {
    it('matches the same server message when its id changes JSON type', () => {
      const chat = { messages: [{ id: 42 }] };

      expect(findPendingMessageIndex(chat, { id: '42' })).toBe(0);
    });

    it('matches an optimistic pending message against a persisted message carrying additional_attributes.echo_id', () => {
      const chat = {
        messages: [
          {
            id: 'echo-wa-1',
            echo_id: 'echo-wa-1',
            status: 'progress',
            conversation_id: undefined,
          },
        ],
      };

      expect(
        findPendingMessageIndex(chat, {
          id: 7001,
          conversation_id: 29999,
          status: 'sent',
          additional_attributes: { echo_id: 'echo-wa-1' },
        })
      ).toBe(0);
    });

    it('returns all matching indices when pending and persisted duplicates share id or echo_id', () => {
      const chat = {
        messages: [
          { id: 'echo-wa-1', echo_id: 'echo-wa-1', status: 'progress' },
          { id: 7001, status: 'sent' },
        ],
      };

      expect(
        findMatchingMessageIndices(chat, {
          id: 7001,
          additional_attributes: { echo_id: 'echo-wa-1' },
          status: 'sent',
        })
      ).toEqual([0, 1]);
    });

    it('does not stale-match identical texts that have different echo_ids', () => {
      const pendingMessage = {
        id: 'echo-1',
        echo_id: 'echo-1',
        conversation_id: 100,
        message_type: 1,
        content: 'Same text',
        status: 'progress',
        created_at: 1796315000,
      };
      const serverMessage = {
        id: 7002,
        conversation_id: 100,
        message_type: 1,
        content: 'Same text',
        status: 'sent',
        created_at: 1796315001,
        additional_attributes: { echo_id: 'echo-2' },
      };

      expect(isStalePendingMessageMatch(pendingMessage, serverMessage)).toBe(
        false
      );
      expect(
        findPendingMessageIndex({ messages: [pendingMessage] }, serverMessage)
      ).toBe(-1);
    });

    it('restricts text-fallback matching strictly to temporary rows so a retrying persisted message 1001 is never overwritten by 1002 without echo_id', () => {
      const persistedRetrying = {
        id: 1001,
        conversation_id: 100,
        message_type: 1,
        content: 'Same text',
        status: 'progress',
        created_at: 1796315000,
      };
      const numericTemporary = {
        id: '222222224222',
        echo_id: '222222224222',
        conversation_id: 100,
        message_type: 1,
        content: 'Same text',
        status: 'progress',
        created_at: 1796315000,
      };
      const incomingWithoutEcho = {
        id: 1002,
        conversation_id: 100,
        message_type: 1,
        content: 'Same text',
        status: 'sent',
        created_at: 1796315002,
      };

      expect(
        isStalePendingMessageMatch(persistedRetrying, incomingWithoutEcho)
      ).toBe(false);
      expect(
        findPendingMessageIndex(
          { messages: [persistedRetrying] },
          incomingWithoutEcho
        )
      ).toBe(-1);

      expect(
        isStalePendingMessageMatch(numericTemporary, incomingWithoutEcho)
      ).toBe(true);
      expect(
        findPendingMessageIndex(
          { messages: [numericTemporary] },
          incomingWithoutEcho
        )
      ).toBe(0);
    });

    it('collapses a stale pending row sharing the matched server row echo_id on partial server-ID-only updates', () => {
      const chat = {
        messages: [
          {
            id: 'echo-partial-1',
            echo_id: 'echo-partial-1',
            status: 'progress',
          },
          {
            id: 7501,
            additional_attributes: { echo_id: 'echo-partial-1' },
            status: 'sent',
          },
        ],
      };

      expect(
        findMatchingMessageIndices(chat, {
          id: 7501,
          status: 'delivered',
        })
      ).toEqual([0, 1]);

      const reversedChat = {
        messages: [...chat.messages].reverse(),
      };
      expect(
        findMatchingMessageIndices(reversedChat, {
          id: 7501,
          status: 'delivered',
        })
      ).toEqual([0, 1]);
    });
  });

  describe('#isTemporaryClientMessage / #hasPersistedServerMessageId', () => {
    it('classifies all-numeric echo_id temporary rows as temporary and real server rows as persisted', () => {
      const numericPending = {
        id: '222222224222',
        echo_id: '222222224222',
        status: 'progress',
      };
      const numericLocalFailed = {
        id: '222222224222',
        additional_attributes: { echo_id: '222222224222' },
        status: 'failed',
      };
      const numericCoercedPending = {
        id: 222222224222,
        echo_id: '222222224222',
        status: 'progress',
      };
      const leadingZeroPending = {
        id: '000012344567',
        status: 'progress',
      };
      const alphaPending = {
        id: 'a1b2c3d44e5f',
        echo_id: 'a1b2c3d44e5f',
        status: 'progress',
      };
      const persistedWithNumericEcho = {
        id: 1001,
        additional_attributes: { echo_id: '222222224222' },
        status: 'sent',
      };
      const persistedRetryInProgress = {
        id: 1001,
        status: 'progress',
        content_attributes: { external_error: 'Provider timeout' },
      };

      expect(isTemporaryClientMessage(numericPending)).toBe(true);
      expect(hasPersistedServerMessageId(numericPending)).toBe(false);
      expect(isTemporaryClientMessage(numericLocalFailed)).toBe(true);
      expect(hasPersistedServerMessageId(numericLocalFailed)).toBe(false);
      expect(isTemporaryClientMessage(numericCoercedPending)).toBe(true);
      expect(hasPersistedServerMessageId(numericCoercedPending)).toBe(false);
      expect(isTemporaryClientMessage(leadingZeroPending)).toBe(true);
      expect(hasPersistedServerMessageId(leadingZeroPending)).toBe(false);
      expect(isTemporaryClientMessage(alphaPending)).toBe(true);
      expect(hasPersistedServerMessageId(alphaPending)).toBe(false);

      expect(isTemporaryClientMessage(persistedWithNumericEcho)).toBe(false);
      expect(hasPersistedServerMessageId(persistedWithNumericEcho)).toBe(true);
      expect(isTemporaryClientMessage(persistedRetryInProgress)).toBe(false);
      expect(hasPersistedServerMessageId(persistedRetryInProgress)).toBe(true);
    });

    it('skips in-flight replay of a temporary all-numeric echo row once server ID 1001 is present', () => {
      const temporaryNumeric = {
        id: '222222224222',
        echo_id: '222222224222',
        status: 'progress',
        created_at: 1796315000,
      };
      const serverMessage = {
        id: 1001,
        additional_attributes: { echo_id: '222222224222' },
        status: 'sent',
        created_at: 1796315001,
      };

      expect(
        resolveInFlightMessageReplay(
          {
            messages: [serverMessage],
            last_non_activity_message: serverMessage,
          },
          temporaryNumeric
        )
      ).toEqual({ apply: false, preserveUnread: false });

      expect(
        resolveInFlightMessageReplay(
          { messages: [], last_non_activity_message: serverMessage },
          temporaryNumeric
        )
      ).toEqual({ apply: false, preserveUnread: false });
    });
  });

  describe('#applyRoleFilter', () => {
    // Test data for conversations
    const conversationWithAssignee = {
      meta: {
        assignee: {
          id: 1,
        },
      },
    };

    const conversationWithDifferentAssignee = {
      meta: {
        assignee: {
          id: 2,
        },
      },
    };

    const conversationWithoutAssignee = {
      meta: {
        assignee: null,
      },
    };

    const conversationWithCurrentUserParticipant = {
      meta: {
        assignee: null,
        current_user_participant: true,
      },
    };

    // Test for administrator role
    it('always returns true for administrator role regardless of permissions', () => {
      const role = 'administrator';
      const permissions = [];
      const currentUserId = 1;

      expect(
        applyRoleFilter(
          conversationWithAssignee,
          role,
          permissions,
          currentUserId
        )
      ).toBe(true);
      expect(
        applyRoleFilter(
          conversationWithDifferentAssignee,
          role,
          permissions,
          currentUserId
        )
      ).toBe(true);
      expect(
        applyRoleFilter(
          conversationWithoutAssignee,
          role,
          permissions,
          currentUserId
        )
      ).toBe(true);
    });

    // Test for agent role
    it('always returns true for agent role regardless of permissions', () => {
      const role = 'agent';
      const permissions = [];
      const currentUserId = 1;

      expect(
        applyRoleFilter(
          conversationWithAssignee,
          role,
          permissions,
          currentUserId
        )
      ).toBe(true);
      expect(
        applyRoleFilter(
          conversationWithDifferentAssignee,
          role,
          permissions,
          currentUserId
        )
      ).toBe(true);
      expect(
        applyRoleFilter(
          conversationWithoutAssignee,
          role,
          permissions,
          currentUserId
        )
      ).toBe(true);
    });

    // Test for custom role with 'conversation_manage' permission
    it('returns true for any user with conversation_manage permission', () => {
      const role = 'custom_role';
      const permissions = ['conversation_manage'];
      const currentUserId = 1;

      expect(
        applyRoleFilter(
          conversationWithAssignee,
          role,
          permissions,
          currentUserId
        )
      ).toBe(true);
      expect(
        applyRoleFilter(
          conversationWithDifferentAssignee,
          role,
          permissions,
          currentUserId
        )
      ).toBe(true);
      expect(
        applyRoleFilter(
          conversationWithoutAssignee,
          role,
          permissions,
          currentUserId
        )
      ).toBe(true);
    });

    // Test for custom role with 'conversation_unassigned_manage' permission
    describe('with conversation_unassigned_manage permission', () => {
      const role = 'custom_role';
      const permissions = ['conversation_unassigned_manage'];
      const currentUserId = 1;

      it('returns true for conversations assigned to the user', () => {
        expect(
          applyRoleFilter(
            conversationWithAssignee,
            role,
            permissions,
            currentUserId
          )
        ).toBe(true);
      });

      it('returns true for unassigned conversations', () => {
        expect(
          applyRoleFilter(
            conversationWithoutAssignee,
            role,
            permissions,
            currentUserId
          )
        ).toBe(true);
      });

      it('returns false for conversations assigned to other users', () => {
        expect(
          applyRoleFilter(
            conversationWithDifferentAssignee,
            role,
            permissions,
            currentUserId
          )
        ).toBe(false);
      });
    });

    // Test for custom role with 'conversation_participating_manage' permission
    describe('with conversation_participating_manage permission', () => {
      const role = 'custom_role';
      const permissions = ['conversation_participating_manage'];
      const currentUserId = 1;

      it('returns true for conversations assigned to the user', () => {
        expect(
          applyRoleFilter(
            conversationWithAssignee,
            role,
            permissions,
            currentUserId
          )
        ).toBe(true);
      });

      it('returns false for unassigned conversations', () => {
        expect(
          applyRoleFilter(
            conversationWithoutAssignee,
            role,
            permissions,
            currentUserId
          )
        ).toBe(false);
      });

      it('returns true for conversations where the user is a participant', () => {
        expect(
          applyRoleFilter(
            conversationWithCurrentUserParticipant,
            role,
            permissions,
            currentUserId
          )
        ).toBe(true);
      });

      it('returns false for conversations assigned to other users', () => {
        expect(
          applyRoleFilter(
            conversationWithDifferentAssignee,
            role,
            permissions,
            currentUserId
          )
        ).toBe(false);
      });
    });

    // Test for user with no relevant permissions
    it('returns false for custom role without any relevant permissions', () => {
      const role = 'custom_role';
      const permissions = ['some_other_permission'];
      const currentUserId = 1;

      expect(
        applyRoleFilter(
          conversationWithAssignee,
          role,
          permissions,
          currentUserId
        )
      ).toBe(false);
      expect(
        applyRoleFilter(
          conversationWithDifferentAssignee,
          role,
          permissions,
          currentUserId
        )
      ).toBe(false);
      expect(
        applyRoleFilter(
          conversationWithoutAssignee,
          role,
          permissions,
          currentUserId
        )
      ).toBe(false);
    });

    // Test edge cases for meta.assignee
    describe('handles edge cases with meta.assignee', () => {
      const role = 'custom_role';
      const permissions = ['conversation_unassigned_manage'];
      const currentUserId = 1;

      it('treats undefined assignee as unassigned', () => {
        const conversationWithUndefinedAssignee = {
          meta: {
            assignee: undefined,
          },
        };

        expect(
          applyRoleFilter(
            conversationWithUndefinedAssignee,
            role,
            permissions,
            currentUserId
          )
        ).toBe(true);
      });

      it('handles empty meta object', () => {
        const conversationWithEmptyMeta = {
          meta: {},
        };

        expect(
          applyRoleFilter(
            conversationWithEmptyMeta,
            role,
            permissions,
            currentUserId
          )
        ).toBe(true);
      });
    });
  });
});

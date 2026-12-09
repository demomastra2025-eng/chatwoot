import types from '../../../mutation-types';
import { mutations } from '../../draftMessages';

describe('#mutations', () => {
  describe('#SET_DRAFT_MESSAGES', () => {
    it('sets the draft messages', () => {
      const state = {
        records: {},
      };
      mutations[types.SET_DRAFT_MESSAGES](state, {
        key: 'draft-32-REPLY',
        message: 'Hey how ',
      });
      expect(state.records).toEqual({
        'draft-32-REPLY': {
          message: 'Hey how ',
          context: null,
          aiIdentity: null,
        },
      });
    });
  });

  describe('#REMOVE_DRAFT_MESSAGES', () => {
    it('removes the draft messages', () => {
      const state = {
        records: {
          'draft-32-REPLY': 'Hey how ',
        },
      };
      mutations[types.REMOVE_DRAFT_MESSAGES](state, {
        key: 'draft-32-REPLY',
      });
      expect(state.records).toEqual({});
    });
  });

  describe('#SET_REPLY_EDITOR_MODE', () => {
    it('sets the reply editor mode and drops stale activeDraftContext from previous mode', () => {
      const state = {
        replyEditorMode: 'reply',
        activeDraftContext: {
          chatId: 42,
          targetConversationId: 702,

          entityKind: 'thread',
          contactId: 10,
          replyType: 'reply',
        },
      };
      mutations[types.SET_REPLY_EDITOR_MODE](state, {
        mode: 'note',
      });
      expect(state.replyEditorMode).toEqual('note');
      expect(state.activeDraftContext).toBeNull();
    });

    it('preserves activeDraftContext already synced for the incoming mode', () => {
      const syncedNoteContext = {
        chatId: 42,
        targetConversationId: 501,

        entityKind: 'thread',
        contactId: 10,
        replyType: 'note',
      };
      const state = {
        replyEditorMode: 'reply',
        activeDraftContext: syncedNoteContext,
      };
      mutations[types.SET_REPLY_EDITOR_MODE](state, {
        mode: 'note',
      });
      expect(state.replyEditorMode).toEqual('note');
      expect(state.activeDraftContext).toEqual(syncedNoteContext);
    });
  });

  describe('#SET_ACTIVE_DRAFT_CONTEXT', () => {
    it('sets and clears activeDraftContext', () => {
      const state = { activeDraftContext: null };
      const context = {
        chatId: 42,
        targetConversationId: 702,

        entityKind: 'thread',
        contactId: 10,
      };
      mutations[types.SET_ACTIVE_DRAFT_CONTEXT](state, context);
      expect(state.activeDraftContext).toEqual(context);

      mutations[types.SET_ACTIVE_DRAFT_CONTEXT](state, null);
      expect(state.activeDraftContext).toBeNull();
    });
  });
});

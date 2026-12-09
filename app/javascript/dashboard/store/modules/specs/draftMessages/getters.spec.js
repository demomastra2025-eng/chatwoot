import { getters } from '../../draftMessages';
import { data } from './fixtures';

describe('#getters', () => {
  it('return the payload if key is present', () => {
    const state = {
      records: data,
    };
    expect(getters.get(state)('draft-32-REPLY')).toEqual('Hey how ');
  });

  it('return empty string if key is not present', () => {
    const state = {
      records: data,
    };
    expect(getters.get(state)('draft-22-REPLY')).toEqual('');
  });

  it('return replyEditorMode', () => {
    const state = {
      replyEditorMode: 'reply',
    };
    expect(getters.getReplyEditorMode(state)).toEqual('reply');
  });

  it('return activeDraftContext', () => {
    const activeDraftContext = {
      chatId: 42,
      targetConversationId: 702,

      entityKind: 'thread',
      contactId: 10,
      replyType: 'reply',
    };
    const state = { activeDraftContext };
    expect(getters.getActiveDraftContext(state)).toEqual(activeDraftContext);
  });
});

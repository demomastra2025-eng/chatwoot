import { describe, expect, it } from 'vitest';

import MessagesView from './MessagesView.vue';

describe('MessagesView closed reply window cleanup', () => {
  it('removes the red closed-reply-window banner from MessagesView (handled in ReplyBox Layer 1)', () => {
    expect(MessagesView.computed.shouldShowReplyWindowBanner).toBeUndefined();
    expect(MessagesView.computed.replyWindowBannerMessage).toBeUndefined();
    expect(MessagesView.computed.replyWindowLink).toBeUndefined();
    expect(MessagesView.computed.replyWindowLinkText).toBeUndefined();
  });

  it('keeps the duplicate Instagram inbox breakage alert helper', () => {
    expect(typeof MessagesView.computed.hasDuplicateInstagramInbox).toBe(
      'function'
    );
  });
});

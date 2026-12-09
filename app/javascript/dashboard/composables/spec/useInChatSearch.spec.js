import { describe, it, expect, beforeEach } from 'vitest';
import {
  useInChatSearch,
  openInChatSearch,
  closeInChatSearch,
  toggleInChatSearch,
  resetInChatSearch,
  setInChatSearchHighlight,
} from '../useInChatSearch';

describe('useInChatSearch', () => {
  beforeEach(() => {
    resetInChatSearch();
  });

  it('manages open/close/toggle and highlight state cleanly', () => {
    const state = useInChatSearch();
    expect(state.isInChatSearchOpen.value).toBe(false);
    expect(state.inChatSearchQuery.value).toBe('');

    const initialTrigger = state.searchFocusTrigger.value;
    openInChatSearch();
    expect(state.isInChatSearchOpen.value).toBe(true);
    expect(state.searchFocusTrigger.value).toBe(initialTrigger + 1);

    setInChatSearchHighlight({
      query: '  номер 47  ',
      matchId: 15543,
      matchSource: 'audio_transcript',
    });
    expect(state.inChatSearchQuery.value).toBe('номер 47');
    expect(state.activeSearchMatchId.value).toBe('15543');
    expect(state.activeSearchMatchSource.value).toBe('audio_transcript');

    toggleInChatSearch();
    expect(state.isInChatSearchOpen.value).toBe(false);
    expect(state.inChatSearchQuery.value).toBe('');
    expect(state.activeSearchMatchId.value).toBeNull();
    expect(state.activeSearchMatchSource.value).toBeNull();

    closeInChatSearch();
    expect(state.isInChatSearchOpen.value).toBe(false);
  });
});

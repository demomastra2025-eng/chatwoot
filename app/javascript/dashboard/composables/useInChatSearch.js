import { ref } from 'vue';

const isInChatSearchOpen = ref(false);
const inChatSearchQuery = ref('');
const activeSearchMatchId = ref(null);
const activeSearchMatchSource = ref(null);
const searchFocusTrigger = ref(0);

export const openInChatSearch = () => {
  isInChatSearchOpen.value = true;
  searchFocusTrigger.value += 1;
};

export const closeInChatSearch = () => {
  isInChatSearchOpen.value = false;
  inChatSearchQuery.value = '';
  activeSearchMatchId.value = null;
  activeSearchMatchSource.value = null;
};

export const toggleInChatSearch = () => {
  if (isInChatSearchOpen.value) {
    closeInChatSearch();
  } else {
    openInChatSearch();
  }
};

export const resetInChatSearch = () => {
  closeInChatSearch();
};

export const setInChatSearchHighlight = ({
  query = '',
  matchId = null,
  matchSource = null,
} = {}) => {
  inChatSearchQuery.value = String(query || '').trim();
  activeSearchMatchId.value =
    matchId === undefined || matchId === null || matchId === ''
      ? null
      : String(matchId);
  activeSearchMatchSource.value = matchSource || null;
};

export const useInChatSearch = () => ({
  isInChatSearchOpen,
  inChatSearchQuery,
  activeSearchMatchId,
  activeSearchMatchSource,
  searchFocusTrigger,
  openInChatSearch,
  closeInChatSearch,
  toggleInChatSearch,
  resetInChatSearch,
  setInChatSearchHighlight,
});

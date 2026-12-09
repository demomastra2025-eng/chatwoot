<script setup>
import {
  computed,
  nextTick,
  onBeforeUnmount,
  onMounted,
  ref,
  watch,
} from 'vue';
import { useI18n } from 'vue-i18n';
import Input from 'dashboard/components-next/input/Input.vue';
import Button from 'dashboard/components-next/button/Button.vue';
import CommunicationThreadApi from 'dashboard/api/inbox/communicationThread';
import MessageApi from 'dashboard/api/inbox/message';
import {
  isCommunicationThread,
  isDraftDialog,
} from 'dashboard/helper/communicationThreadHelper';
import { useInChatSearch } from 'dashboard/composables/useInChatSearch';

const props = defineProps({
  chat: {
    type: Object,
    default: () => ({}),
  },
});

const emit = defineEmits(['jumpToMatch']);

const SEARCH_DEBOUNCE_MS = 220;
const BLOCKING_MODAL_SELECTOR =
  '[role="dialog"][aria-modal="true"], dialog[open], .modal-mask, .woot-modal--open';
const MAX_SEARCH_QUERY_LENGTH = 200;

const { t } = useI18n();
const {
  isInChatSearchOpen,
  searchFocusTrigger,
  openInChatSearch,
  closeInChatSearch,
  setInChatSearchHighlight,
} = useInChatSearch();

const inputRef = ref(null);
const queryInput = ref('');
const appliedQuery = ref('');
const matches = ref([]);
const totalCount = ref(0);
const isTruncated = ref(false);
const activeIndex = ref(-1);
const isSearching = ref(false);
const hasSearched = ref(false);
const hasError = ref(false);

let debounceTimerId = null;
let activeAbortController = null;
let searchSeq = 0;

const trimmedQuery = computed(() => queryInput.value.trim());

const chatTargetKey = computed(() => {
  if (!props.chat?.id || isDraftDialog(props.chat)) return '';
  const type = isCommunicationThread(props.chat) ? 'thread' : 'conversation';
  return `${type}:${props.chat.id}`;
});

// Display position counts from newest match (1) backward through history (N).
const displayPosition = computed(() => {
  if (!matches.value.length || activeIndex.value < 0) return 0;
  return matches.value.length - activeIndex.value;
});

const counterText = computed(() => {
  if (!trimmedQuery.value || !hasSearched.value || isSearching.value) return '';
  if (hasError.value) return '';
  if (!matches.value.length) return '0 / 0';

  const totalLabel = isTruncated.value
    ? `${matches.value.length}+`
    : String(totalCount.value || matches.value.length);
  return `${displayPosition.value} / ${totalLabel}`;
});

const cancelPendingSearch = () => {
  if (debounceTimerId !== null) {
    clearTimeout(debounceTimerId);
    debounceTimerId = null;
  }
  if (activeAbortController) {
    activeAbortController.abort();
    activeAbortController = null;
  }
};

const clearSearchResults = ({ resetQuery = false } = {}) => {
  cancelPendingSearch();
  searchSeq += 1;
  if (resetQuery) queryInput.value = '';
  appliedQuery.value = '';
  matches.value = [];
  totalCount.value = 0;
  isTruncated.value = false;
  activeIndex.value = -1;
  isSearching.value = false;
  hasSearched.value = false;
  hasError.value = false;
  setInChatSearchHighlight({ query: '', matchId: null, matchSource: null });
};

const selectMatchAtIndex = index => {
  if (!matches.value.length) return;
  const wrapped =
    ((index % matches.value.length) + matches.value.length) %
    matches.value.length;
  activeIndex.value = wrapped;
  const match = matches.value[wrapped];
  setInChatSearchHighlight({
    query: appliedQuery.value || trimmedQuery.value,
    matchId: match.id,
    matchSource: match.match_source,
  });
  emit('jumpToMatch', match);
};

// Move up in chat timeline (older match, counter increments 1 -> 2 -> ... -> N)
const goToOlderMatch = () => {
  if (!matches.value.length) return;
  if (matches.value.length === 1) {
    selectMatchAtIndex(0);
    return;
  }
  selectMatchAtIndex(activeIndex.value - 1);
};

// Move down in chat timeline (newer match, counter decrements 2 -> 1 -> N)
const goToNewerMatch = () => {
  if (!matches.value.length) return;
  if (matches.value.length === 1) {
    selectMatchAtIndex(0);
    return;
  }
  selectMatchAtIndex(activeIndex.value + 1);
};

const isCanceledError = error =>
  error?.code === 'ERR_CANCELED' ||
  error?.name === 'CanceledError' ||
  error?.name === 'AbortError';

const executeSearch = async rawQuery => {
  const query = String(rawQuery || '').trim();
  const targetKey = chatTargetKey.value;
  if (!query || !targetKey || !props.chat?.id) {
    clearSearchResults();
    return;
  }

  cancelPendingSearch();
  const requestSeq = searchSeq + 1;
  searchSeq = requestSeq;
  const controller = new AbortController();
  activeAbortController = controller;

  isSearching.value = true;
  hasError.value = false;

  try {
    const response = isCommunicationThread(props.chat)
      ? await CommunicationThreadApi.searchMessages(
          props.chat.id,
          { q: query },
          { signal: controller.signal }
        )
      : await MessageApi.searchMessages(
          props.chat.id,
          { q: query },
          { signal: controller.signal }
        );

    if (requestSeq !== searchSeq || chatTargetKey.value !== targetKey) return;

    const payload = Array.isArray(response?.data?.payload)
      ? response.data.payload
      : [];
    const meta = response?.data?.meta || {};

    appliedQuery.value = String(meta.query || query).trim();
    matches.value = payload;
    totalCount.value = Number(meta.total_count ?? payload.length);
    isTruncated.value = Boolean(meta.truncated);
    hasSearched.value = true;
    isSearching.value = false;

    if (payload.length > 0) {
      selectMatchAtIndex(payload.length - 1);
    } else {
      activeIndex.value = -1;
      setInChatSearchHighlight({
        query: appliedQuery.value,
        matchId: null,
        matchSource: null,
      });
    }
  } catch (error) {
    if (
      isCanceledError(error) ||
      requestSeq !== searchSeq ||
      chatTargetKey.value !== targetKey
    ) {
      return;
    }
    matches.value = [];
    totalCount.value = 0;
    isTruncated.value = false;
    activeIndex.value = -1;
    hasSearched.value = true;
    hasError.value = true;
    isSearching.value = false;
    setInChatSearchHighlight({ query, matchId: null, matchSource: null });
  } finally {
    if (activeAbortController === controller) {
      activeAbortController = null;
    }
  }
};

const focusSearchInput = async () => {
  await nextTick();
  const input = inputRef.value?.$el?.querySelector('input');
  input?.focus();
  input?.select();
};

const onInputKeydown = event => {
  if (event.key === 'Escape') {
    event.preventDefault();
    closeInChatSearch();
    return;
  }

  if (event.key === 'Enter') {
    event.preventDefault();
    if (!trimmedQuery.value) return;
    if (debounceTimerId !== null) {
      clearTimeout(debounceTimerId);
      debounceTimerId = null;
      executeSearch(queryInput.value);
      return;
    }
    if (isSearching.value) return;
    if (hasError.value || !hasSearched.value) {
      executeSearch(queryInput.value);
      return;
    }
    if (event.shiftKey) {
      goToNewerMatch();
    } else {
      goToOlderMatch();
    }
  }
};

const onGlobalKeydown = event => {
  if (!chatTargetKey.value) return;

  const hasBlockingModal =
    typeof document !== 'undefined' &&
    Boolean(document.querySelector(BLOCKING_MODAL_SELECTOR));

  const isFindShortcut =
    (event.ctrlKey || event.metaKey) &&
    !event.altKey &&
    !event.shiftKey &&
    (event.key?.toLowerCase() === 'f' || event.code === 'KeyF');

  if (isFindShortcut) {
    if (hasBlockingModal) return;
    event.preventDefault();
    openInChatSearch();
    focusSearchInput();
    return;
  }

  if (event.key === 'Escape' && isInChatSearchOpen.value) {
    if (hasBlockingModal) return;
    event.preventDefault();
    closeInChatSearch();
  }
};

watch(queryInput, value => {
  if (!isInChatSearchOpen.value) return;
  const normalized = value.trim();
  if (!normalized) {
    clearSearchResults();
    return;
  }

  cancelPendingSearch();
  hasError.value = false;
  debounceTimerId = setTimeout(() => {
    debounceTimerId = null;
    executeSearch(normalized);
  }, SEARCH_DEBOUNCE_MS);
});

watch(
  [isInChatSearchOpen, searchFocusTrigger],
  ([isOpen]) => {
    if (isOpen) {
      focusSearchInput();
    } else {
      clearSearchResults({ resetQuery: true });
    }
  },
  { immediate: true }
);

watch(chatTargetKey, () => {
  clearSearchResults({ resetQuery: true });
});

onMounted(() => {
  if (typeof window !== 'undefined') {
    window.addEventListener('keydown', onGlobalKeydown);
  }
});

onBeforeUnmount(() => {
  cancelPendingSearch();
  setInChatSearchHighlight({ query: '', matchId: null, matchSource: null });
  if (typeof window !== 'undefined') {
    window.removeEventListener('keydown', onGlobalKeydown);
  }
});
</script>

<template>
  <div
    v-if="isInChatSearchOpen && chatTargetKey"
    data-testid="in-chat-search-bar"
    class="flex w-full shrink-0 items-center gap-1.5 border-b border-n-weak bg-n-surface-1 px-3 py-1"
  >
    <div
      class="flex min-w-0 flex-1 items-center gap-2"
      @keydown="onInputKeydown"
    >
      <span
        data-testid="in-chat-search-icon"
        aria-hidden="true"
        class="pointer-events-none inline-flex shrink-0 items-center text-n-slate-10"
      >
        <span
          v-if="isSearching"
          class="i-lucide-loader-circle size-3.5 animate-spin text-n-brand"
        />
        <span v-else class="i-lucide-search size-3.5" />
      </span>

      <Input
        ref="inputRef"
        v-model="queryInput"
        size="sm"
        type="text"
        data-testid="in-chat-search-input"
        :placeholder="t('CONVERSATION.IN_CHAT_SEARCH.PLACEHOLDER')"
        :aria-label="t('CONVERSATION.IN_CHAT_SEARCH.PLACEHOLDER')"
        autocomplete="off"
        spellcheck="false"
        :maxlength="MAX_SEARCH_QUERY_LENGTH"
        class="min-w-0 flex-1"
      />

      <span
        v-if="counterText"
        data-testid="in-chat-search-counter"
        class="cursor-default shrink-0 select-none text-[11px] font-medium tabular-nums"
        :class="matches.length === 0 ? 'text-n-ruby-11' : 'text-n-slate-10'"
        :title="
          isTruncated
            ? t('CONVERSATION.IN_CHAT_SEARCH.TRUNCATED_TOOLTIP', {
                shown: matches.length,
                total: totalCount,
              })
            : undefined
        "
      >
        {{ counterText }}
      </span>
      <span
        v-else-if="hasError && trimmedQuery"
        data-testid="in-chat-search-error"
        class="cursor-default shrink-0 select-none text-[11px] font-medium text-n-ruby-11"
        :title="t('CONVERSATION.IN_CHAT_SEARCH.ERROR')"
      >
        {{ t('CONVERSATION.IN_CHAT_SEARCH.ERROR_SHORT') }}
      </span>
    </div>

    <div class="flex shrink-0 items-center gap-0.5">
      <Button
        type="button"
        data-testid="in-chat-search-prev"
        :title="t('CONVERSATION.IN_CHAT_SEARCH.PREV_MATCH')"
        :aria-label="t('CONVERSATION.IN_CHAT_SEARCH.PREV_MATCH')"
        :disabled="matches.length < 2 || isSearching"
        variant="ghost"
        color="slate"
        size="sm"
        icon="i-lucide-chevron-up"
        @click="goToOlderMatch"
      />
      <Button
        type="button"
        data-testid="in-chat-search-next"
        :title="t('CONVERSATION.IN_CHAT_SEARCH.NEXT_MATCH')"
        :aria-label="t('CONVERSATION.IN_CHAT_SEARCH.NEXT_MATCH')"
        :disabled="matches.length < 2 || isSearching"
        variant="ghost"
        color="slate"
        size="sm"
        icon="i-lucide-chevron-down"
        @click="goToNewerMatch"
      />
      <span class="mx-0.5 h-4 w-px bg-n-weak" aria-hidden="true" />
      <Button
        type="button"
        data-testid="in-chat-search-close"
        :title="t('CONVERSATION.IN_CHAT_SEARCH.CLOSE')"
        :aria-label="t('CONVERSATION.IN_CHAT_SEARCH.CLOSE')"
        variant="ghost"
        color="slate"
        size="sm"
        icon="i-lucide-x"
        @click="closeInChatSearch"
      />
    </div>
  </div>
</template>

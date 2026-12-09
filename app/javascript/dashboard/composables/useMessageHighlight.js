import { computed, ref, unref } from 'vue';

export const DEFAULT_MESSAGE_HIGHLIGHT_DURATION_MS = 2800;

const highlightedMessageId = ref(null);
const highlightGeneration = ref(0);
let highlightTimeoutId = null;

export const clearMessageHighlight = () => {
  if (highlightTimeoutId !== null) {
    clearTimeout(highlightTimeoutId);
    highlightTimeoutId = null;
  }
  highlightedMessageId.value = null;
};

export const triggerMessageHighlight = (
  messageId,
  durationMs = DEFAULT_MESSAGE_HIGHLIGHT_DURATION_MS
) => {
  if (messageId === undefined || messageId === null || messageId === '') {
    return;
  }

  if (highlightTimeoutId !== null) {
    clearTimeout(highlightTimeoutId);
    highlightTimeoutId = null;
  }

  highlightedMessageId.value = String(messageId);
  highlightGeneration.value += 1;
  const activeGeneration = highlightGeneration.value;

  highlightTimeoutId = setTimeout(() => {
    if (highlightGeneration.value === activeGeneration) {
      highlightedMessageId.value = null;
      highlightTimeoutId = null;
    }
  }, durationMs);
};

export const useMessageHighlight = messageIdSource => {
  const isHighlighted = computed(() => {
    const id = unref(messageIdSource);
    if (id === undefined || id === null || id === '') return false;
    return highlightedMessageId.value === String(id);
  });

  return {
    isHighlighted,
    highlightedMessageId,
    highlightGeneration,
    triggerMessageHighlight,
    clearMessageHighlight,
  };
};

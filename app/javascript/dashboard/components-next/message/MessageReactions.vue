<script setup>
import { computed, ref } from 'vue';
import { useI18n } from 'vue-i18n';
import { useStore } from 'dashboard/composables/store';
import { useAlert } from 'dashboard/composables';
import AppleEmoji from 'shared/components/emoji/AppleEmoji.vue';
import { ORIENTATION } from './constants';
import { useMessageContext } from './provider.js';
import {
  buildParticipantNameMap,
  extractNormalizedReactions,
} from './helpers/messageReactions';
import { recordReactionUsage } from 'shared/helpers/emojiUsage';

const MAX_VISIBLE_TOOLTIP_ACTORS = 8;

const {
  id: messageId,
  conversationId,
  contentAttributes,
  currentUserId,
  canReact,
  orientation,
} = useMessageContext();
const { t } = useI18n();
const store = useStore();
const pendingEmoji = ref('');
const hoveredKey = ref(null);

const participantNameMap = computed(() => {
  const selectedChat = store.getters?.getSelectedChat;
  return buildParticipantNameMap(selectedChat?.messages || []);
});

const reactions = computed(() =>
  extractNormalizedReactions({
    contentAttributes: contentAttributes.value,
    currentUserId: currentUserId.value,
    participantNameMap: participantNameMap.value,
    t,
  })
);

const hasReactions = computed(() => reactions.value.length > 0);
const isChannelReactionAllowed = computed(() => Boolean(canReact?.value));

const tooltipPositionClass = computed(() =>
  orientation?.value === ORIENTATION.RIGHT
    ? 'ltr:right-0 rtl:left-0'
    : 'ltr:left-0 rtl:right-0'
);

function isPillInteractive(item) {
  return Boolean(item.interactive && isChannelReactionAllowed.value);
}

function visibleActors(item) {
  return (item.actors || []).slice(0, MAX_VISIBLE_TOOLTIP_ACTORS);
}

function hiddenActorsCount(item) {
  const total = item.actors?.length || 0;
  return total > MAX_VISIBLE_TOOLTIP_ACTORS
    ? total - MAX_VISIBLE_TOOLTIP_ACTORS
    : 0;
}

function hasTooltipContent(item) {
  return Boolean(item.actors?.length || item.label);
}

function reactionAriaLabel(item) {
  if (item.actors?.length) {
    return `${item.emoji} ${item.actors.join(', ')}`;
  }
  if (item.label) {
    return `${item.label} (${item.count})`;
  }
  return `${item.emoji} ${item.count}`;
}

async function handleToggleReaction(item) {
  if (!isPillInteractive(item) || !item.emoji || pendingEmoji.value) return;

  pendingEmoji.value = item.emoji;
  try {
    if (!item.reactedByMe) {
      recordReactionUsage(item.emoji);
    }
    await store.dispatch('toggleMessageReaction', {
      conversationId: conversationId.value,
      messageId: messageId.value,
      emoji: item.emoji,
    });
  } catch {
    useAlert(t('CONVERSATION.REACTIONS.ERROR'));
  } finally {
    pendingEmoji.value = '';
  }
}
</script>

<!-- eslint-disable-next-line vue/no-root-v-if -->
<template>
  <div
    v-if="hasReactions"
    class="flex flex-wrap items-center gap-1 select-none skip-context-menu"
    data-testid="message-reactions"
    @click.stop
  >
    <div
      v-for="item in reactions"
      :key="item.key"
      class="relative inline-flex skip-context-menu"
      @mouseenter="hoveredKey = item.key"
      @mouseleave="hoveredKey = null"
      @focusin="hoveredKey = item.key"
      @focusout="hoveredKey = null"
    >
      <button
        type="button"
        :aria-label="reactionAriaLabel(item)"
        :disabled="!isPillInteractive(item) || pendingEmoji === item.emoji"
        data-testid="reaction-pill"
        class="inline-flex items-center gap-0.5 px-1.5 py-px rounded-full text-[10px] leading-tight font-medium transition-all duration-150 skip-context-menu border"
        :class="[
          item.reactedByMe
            ? 'bg-n-brand/15 text-n-brand border-n-brand/40 hover:bg-n-brand/25'
            : 'bg-n-alpha-black2 dark:bg-n-solid-3 text-n-slate-12 border-n-weak hover:bg-n-alpha-3',
          isPillInteractive(item)
            ? 'cursor-pointer active:scale-95'
            : 'cursor-default',
        ]"
        @click.stop="handleToggleReaction(item)"
      >
        <AppleEmoji :emoji="item.emoji" size-class="size-3.5" />
        <span v-if="item.label" class="text-[10px] skip-context-menu">
          {{ item.label }}
        </span>
        <span
          v-if="item.count > 1 || item.label"
          class="text-[10px] font-semibold leading-none tabular-nums skip-context-menu"
        >
          {{ item.count }}
        </span>
      </button>

      <div
        v-if="hoveredKey === item.key && hasTooltipContent(item)"
        role="tooltip"
        data-testid="reaction-tooltip"
        class="pointer-events-none absolute bottom-full z-30 mb-1.5 min-w-max max-w-60 rounded-lg border border-n-weak bg-n-solid-3 px-2.5 py-1.5 text-left text-xs leading-4 text-n-slate-12 shadow-md transition-opacity duration-150"
        :class="tooltipPositionClass"
      >
        <div v-if="item.actors?.length" class="flex flex-col gap-0.5">
          <div
            v-for="actor in visibleActors(item)"
            :key="actor"
            class="flex items-center gap-1.5 truncate"
          >
            <AppleEmoji :emoji="item.emoji" size-class="size-3.5 shrink-0" />
            <span class="truncate font-medium">{{ actor }}</span>
          </div>
          <div
            v-if="hiddenActorsCount(item) > 0"
            class="pl-5 text-[11px] text-n-slate-11 tabular-nums"
          >
            +{{ hiddenActorsCount(item) }}
          </div>
        </div>
        <div v-else class="flex items-center gap-1.5 whitespace-nowrap">
          <AppleEmoji :emoji="item.emoji" size-class="size-3.5 shrink-0" />
          <span class="font-medium">{{ item.label }}</span>
          <span class="text-n-slate-11 tabular-nums">({{ item.count }})</span>
        </div>
      </div>
    </div>
  </div>
</template>

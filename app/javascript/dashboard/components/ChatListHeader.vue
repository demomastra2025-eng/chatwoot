<script setup>
import { computed, nextTick, useTemplateRef } from 'vue';
import { useI18n } from 'vue-i18n';
import { useEmitter } from 'dashboard/composables/emitter';
import wootConstants from 'dashboard/constants/globals';

import Button from 'dashboard/components-next/button/Button.vue';
import Input from 'dashboard/components-next/input/Input.vue';
import ConversationStatusFilter from './widgets/conversation/ConversationStatusFilter.vue';
import EmailSyncButton from './EmailSyncButton.vue';

const props = defineProps({
  pageTitle: { type: String, required: true },
  hasAppliedFilters: { type: Boolean, required: true },
  hasActiveFolders: { type: Boolean, required: true },
  isOnExpandedLayout: { type: Boolean, required: true },
  isFilterOpen: { type: Boolean, default: false },
  activeUnreadOnly: { type: Boolean, default: false },
  activeAwaitingReplyOnly: { type: Boolean, default: false },
  awaitingReplyCount: { type: Number, default: 0 },
  showAwaitingReplyAction: { type: Boolean, default: false },
  activeCallsStream: { type: Boolean, default: false },
  missedCallsCount: { type: Number, default: 0 },
  showCallsAction: { type: Boolean, default: false },

  activeStatus: { type: String, default: wootConstants.STATUS_TYPE.OPEN },
  showStatusFilter: { type: Boolean, default: false },
  showAiStatus: { type: Boolean, default: false },
  emailSyncInboxId: { type: [Number, String], default: null },
  searchPlaceholder: { type: String, default: '' },
});

const emit = defineEmits([
  'addFolders',
  'deleteFolders',
  'resetFilters',
  'filtersModal',
  'statusFilterChange',
  'toggleAwaitingReply',
  'toggleCalls',
]);

const localSearchQuery = defineModel('localSearchQuery', {
  type: String,
  default: '',
});

const { t } = useI18n();
const searchInputRef = useTemplateRef('searchInputRef');

const hasSearchQuery = computed(() =>
  Boolean(String(localSearchQuery.value || '').trim())
);

const resolvedSearchPlaceholder = computed(
  () =>
    props.searchPlaceholder || t('CHAT_LIST.LOCAL_SEARCH.INLINE_PLACEHOLDER')
);

const activeFilterIndicatorCount = computed(() => {
  let count = 0;
  if (props.hasAppliedFilters) count += 1;
  if (props.activeUnreadOnly) count += 1;
  return count;
});

const hasActiveFilterIndicator = computed(
  () => activeFilterIndicatorCount.value > 0
);

const filterButtonTooltip = computed(() =>
  props.hasActiveFolders
    ? t('CHAT_LIST.FILTER_MENU.EDIT_FOLDER')
    : t('CHAT_LIST.FILTER_MENU.BUTTON_LABEL')
);

const formatBadgeCount = count => {
  const n = Number(count || 0);
  if (n > 99) return '99+';
  return String(n);
};

const clearLocalSearch = async () => {
  localSearchQuery.value = '';
  await nextTick();
  searchInputRef.value?.$el.querySelector('input')?.focus();
};

useEmitter('clearSearchInput', () => {
  localSearchQuery.value = '';
});

const handleStatusChange = value => {
  if (value !== props.activeStatus) {
    emit('statusFilterChange', value);
  }
};
</script>

<template>
  <div
    data-testid="chatlist-header"
    class="relative flex flex-col gap-2 px-3 pt-3 pb-2 border-b border-n-weak"
  >
    <!-- Row 1: Status switcher on left + compact icon actions on right -->
    <div
      data-testid="chatlist-header-top-row"
      class="flex h-8 min-w-0 items-center justify-between gap-2"
    >
      <div class="flex min-w-0 flex-1 items-center gap-1.5">
        <ConversationStatusFilter
          v-if="showStatusFilter"
          :model-value="activeStatus"
          :show-ai="showAiStatus"
          :title="pageTitle"
          @update:model-value="handleStatusChange"
        />
        <h1
          v-else
          data-testid="chatlist-folder-title"
          class="min-w-0 truncate text-[15px] font-medium leading-5 text-n-slate-12"
          :title="pageTitle"
        >
          {{ pageTitle }}
        </h1>
      </div>

      <div class="flex shrink-0 items-center gap-1">
        <EmailSyncButton v-if="emailSyncInboxId" :inbox-id="emailSyncInboxId" />

        <!-- Awaiting Reply / Unanswered single toggle -->
        <Button
          v-if="showAwaitingReplyAction"
          v-tooltip.top-end="
            t('CHAT_LIST.HEADER_ACTIONS.AWAITING_REPLY_TOOLTIP')
          "
          type="button"
          icon="i-lucide-clock"
          data-testid="chatlist-awaiting-reply-button"
          :aria-label="t('CHAT_LIST.HEADER_ACTIONS.AWAITING_REPLY_TOOLTIP')"
          :aria-pressed="activeAwaitingReplyOnly"
          class="relative"
          size="xs"
          variant="faded"
          :color="activeAwaitingReplyOnly ? 'blue' : 'slate'"
          @click="emit('toggleAwaitingReply')"
        >
          <template #icon>
            <span class="i-lucide-clock size-3" aria-hidden="true" />
            <span
              v-if="awaitingReplyCount > 0"
              data-testid="chatlist-awaiting-reply-badge"
              class="pointer-events-none absolute -top-1 -right-1 inline-flex h-[13px] min-w-[13px] items-center justify-center rounded-full bg-n-slate-3 px-0.5 text-[9px] font-medium leading-none text-n-slate-11 tabular-nums ring-1 ring-n-surface-1"
            >
              {{ formatBadgeCount(awaitingReplyCount) }}
            </span>
          </template>
        </Button>

        <!-- Calls Event Journal toggle -->
        <Button
          v-if="showCallsAction"
          v-tooltip.top-end="t('CHAT_LIST.HEADER_ACTIONS.CALLS_TOOLTIP')"
          type="button"
          icon="i-lucide-phone"
          data-testid="chatlist-calls-button"
          :aria-label="t('CHAT_LIST.HEADER_ACTIONS.CALLS_TOOLTIP')"
          :aria-pressed="activeCallsStream"
          class="relative"
          size="xs"
          variant="faded"
          :color="activeCallsStream ? 'blue' : 'slate'"
          @click="emit('toggleCalls')"
        >
          <template #icon>
            <span class="i-lucide-phone size-3" aria-hidden="true" />
            <span
              v-if="missedCallsCount > 0"
              data-testid="chatlist-calls-missed-badge"
              class="pointer-events-none absolute -top-1 -right-1 inline-flex h-[13px] min-w-[13px] items-center justify-center rounded-full bg-n-slate-3 px-0.5 text-[9px] font-medium leading-none text-n-slate-11 tabular-nums ring-1 ring-n-surface-1"
            >
              {{ formatBadgeCount(missedCallsCount) }}
            </span>
          </template>
        </Button>

        <!-- Save view / Clear filters / Delete folder quick icon actions (only when active) -->
        <Button
          v-if="hasAppliedFilters && !hasActiveFolders"
          v-tooltip.top-end="t('CHAT_LIST.FILTER_MENU.SAVE_VIEW')"
          type="button"
          icon="i-lucide-save"
          data-testid="chatlist-save-folder-button"
          :aria-label="t('CHAT_LIST.FILTER_MENU.SAVE_VIEW')"
          size="xs"
          variant="faded"
          color="slate"
          @click="emit('addFolders')"
        >
          <template #icon>
            <span class="i-lucide-save size-3" aria-hidden="true" />
          </template>
        </Button>

        <Button
          v-if="hasAppliedFilters && !hasActiveFolders"
          v-tooltip.top-end="t('CHAT_LIST.FILTER_MENU.CLEAR_ALL')"
          type="button"
          icon="i-lucide-rotate-ccw"
          data-testid="chatlist-reset-filters-button"
          :aria-label="t('CHAT_LIST.FILTER_MENU.CLEAR_ALL')"
          size="xs"
          variant="faded"
          color="ruby"
          @click="emit('resetFilters')"
        >
          <template #icon>
            <span class="i-lucide-rotate-ccw size-3" aria-hidden="true" />
          </template>
        </Button>

        <Button
          v-if="hasActiveFolders"
          v-tooltip.top-end="t('CHAT_LIST.FILTER_MENU.DELETE_FOLDER')"
          type="button"
          icon="i-lucide-trash-2"
          data-testid="chatlist-delete-folder-button"
          :aria-label="t('CHAT_LIST.FILTER_MENU.DELETE_FOLDER')"
          size="xs"
          variant="faded"
          color="ruby"
          @click="emit('deleteFolders')"
        >
          <template #icon>
            <span class="i-lucide-trash-2 size-3" aria-hidden="true" />
          </template>
        </Button>

        <!-- Direct ConversationFilter toggle (no intermediate popover) -->
        <div class="relative shrink-0">
          <Button
            id="toggleConversationFilterButton"
            v-tooltip.top-end="filterButtonTooltip"
            icon="i-lucide-list-filter"
            type="button"
            data-testid="chatlist-filter-button"
            :aria-label="filterButtonTooltip"
            :aria-expanded="isFilterOpen"
            aria-haspopup="dialog"
            class="relative"
            size="xs"
            variant="faded"
            :color="hasActiveFilterIndicator || isFilterOpen ? 'blue' : 'slate'"
            @click="emit('filtersModal')"
          >
            <template #icon>
              <span class="i-lucide-list-filter size-3" aria-hidden="true" />
              <span
                v-if="hasActiveFilterIndicator"
                data-testid="chatlist-filter-active-indicator"
                class="pointer-events-none absolute -top-1 -right-1 inline-flex h-[13px] min-w-[13px] items-center justify-center rounded-full bg-n-slate-3 px-0.5 text-[9px] font-medium leading-none text-n-slate-11 tabular-nums ring-1 ring-n-surface-1"
              >
                {{ activeFilterIndicatorCount }}
              </span>
            </template>
          </Button>

          <div
            id="conversationFilterTeleportTarget"
            class="absolute z-50 mt-1.5"
            :class="{ 'ltr:right-0 rtl:left-0': isOnExpandedLayout }"
          />
          <div
            id="saveFilterTeleportTarget"
            class="absolute z-50 mt-1.5"
            :class="{ 'ltr:right-0 rtl:left-0': isOnExpandedLayout }"
          />
        </div>
      </div>
    </div>

    <!-- Row 2: Search input directly above the chat list with inline counter inside right edge -->
    <div
      data-testid="chatlist-search-row"
      class="flex h-8 w-full min-w-0 items-center gap-1.5 rounded-lg bg-n-alpha-1 px-2.5 focus-within:ring-1 focus-within:ring-n-brand"
    >
      <span
        class="i-lucide-search size-3.5 shrink-0 text-n-slate-10"
        aria-hidden="true"
      />
      <Input
        ref="searchInputRef"
        v-model="localSearchQuery"
        variant="flat"
        size="sm"
        class="min-w-0 flex-1"
        type="text"
        data-testid="chatlist-inline-search-input"
        :placeholder="resolvedSearchPlaceholder"
        :aria-label="t('CHAT_LIST.LOCAL_SEARCH.TOOLTIP_LABEL')"
        @keydown.escape.prevent="clearLocalSearch"
      />
      <div
        v-if="$slots['search-count'] || $slots.default"
        data-testid="chatlist-inline-search-count"
        class="flex shrink-0 items-center"
      >
        <slot name="search-count">
          <slot />
        </slot>
      </div>
      <button
        v-if="hasSearchQuery"
        type="button"
        data-testid="chatlist-inline-search-clear"
        class="inline-flex size-5 shrink-0 items-center justify-center rounded-full p-0 text-n-slate-11 transition-colors duration-150 hover:bg-n-alpha-2 hover:text-n-slate-12 active:scale-95"
        :aria-label="t('CHAT_LIST.LOCAL_SEARCH.CLEAR_BUTTON_LABEL')"
        @click="clearLocalSearch"
      >
        <span class="i-lucide-x size-3.5 shrink-0" aria-hidden="true" />
      </button>
    </div>
  </div>
</template>

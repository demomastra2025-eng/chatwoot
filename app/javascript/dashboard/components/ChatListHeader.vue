<script setup>
import { computed, nextTick, ref, useTemplateRef } from 'vue';
import { useI18n } from 'vue-i18n';
import { vOnClickOutside } from '@vueuse/components';
import { useUISettings } from 'dashboard/composables/useUISettings';
import { useMapGetter, useStore } from 'dashboard/composables/store';
import { useEmitter } from 'dashboard/composables/emitter';
import wootConstants from 'dashboard/constants/globals';

import Button from 'dashboard/components-next/button/Button.vue';
import Input from 'dashboard/components-next/input/Input.vue';
import SelectMenu from 'dashboard/components-next/selectmenu/SelectMenu.vue';
import ConversationStatusFilter from './widgets/conversation/ConversationStatusFilter.vue';
import EmailSyncButton from './EmailSyncButton.vue';

const props = defineProps({
  pageTitle: { type: String, required: true },
  hasAppliedFilters: { type: Boolean, required: true },
  hasActiveFolders: { type: Boolean, required: true },
  isOnExpandedLayout: { type: Boolean, required: true },
  activeUnreadOnly: { type: Boolean, default: false },
  activeAwaitingReplyOnly: { type: Boolean, default: false },
  awaitingReplyCount: { type: Number, default: 0 },
  showAwaitingReplyAction: { type: Boolean, default: false },
  activeCallsStream: { type: Boolean, default: false },
  missedCallsCount: { type: Number, default: 0 },
  showCallsAction: { type: Boolean, default: false },

  activeStatus: { type: String, default: wootConstants.STATUS_TYPE.OPEN },
  activeAssigneeTab: {
    type: String,
    default: wootConstants.ASSIGNEE_TYPE.ALL,
  },
  activeSortBy: {
    type: String,
    default: wootConstants.SORT_BY_TYPE.LAST_ACTIVITY_AT_DESC,
  },
  showStatusFilter: { type: Boolean, default: false },
  showAiStatus: { type: Boolean, default: false },
  showAssigneeFilter: { type: Boolean, default: true },
  emailSyncInboxId: { type: [Number, String], default: null },
  searchPlaceholder: { type: String, default: '' },
});

const emit = defineEmits([
  'addFolders',
  'deleteFolders',
  'resetFilters',
  'basicFilterChange',
  'filtersModal',
  'statusFilterChange',
  'assigneeFilterChange',
  'toggleAwaitingReply',
  'toggleCalls',
]);

const localSearchQuery = defineModel('localSearchQuery', {
  type: String,
  default: '',
});

const { t } = useI18n();
const store = useStore();
const { uiSettings, updateUISettings } = useUISettings();

const chatSortFilter = useMapGetter('getChatSortFilter');

const isFilterMenuOpen = ref(false);
const searchInputRef = useTemplateRef('searchInputRef');

const { STATUS_TYPE, ASSIGNEE_TYPE, SORT_BY_TYPE } = wootConstants;

const hasSearchQuery = computed(() =>
  Boolean(String(localSearchQuery.value || '').trim())
);

const resolvedSearchPlaceholder = computed(
  () =>
    props.searchPlaceholder || t('CHAT_LIST.LOCAL_SEARCH.INLINE_PLACEHOLDER')
);

const hasAppliedFiltersOrActiveFolders = computed(
  () => props.hasAppliedFilters || props.hasActiveFolders
);

const currentSortBy = computed(
  () =>
    props.activeSortBy ||
    chatSortFilter.value ||
    SORT_BY_TYPE.LAST_ACTIVITY_AT_DESC
);

const isDefaultSort = computed(
  () =>
    !currentSortBy.value ||
    currentSortBy.value === SORT_BY_TYPE.LAST_ACTIVITY_AT_DESC ||
    currentSortBy.value === 'latest'
);

const assigneeOptions = computed(() => [
  {
    value: ASSIGNEE_TYPE.ALL,
    label: t('CHAT_LIST.ASSIGNEE_TYPE_TABS.all'),
  },
  {
    value: ASSIGNEE_TYPE.ME,
    label: t('CHAT_LIST.ASSIGNEE_TYPE_TABS.me'),
  },
  {
    value: ASSIGNEE_TYPE.UNASSIGNED,
    label: t('CHAT_LIST.ASSIGNEE_TYPE_TABS.unassigned'),
  },
]);

const chatSortOptions = computed(() => [
  {
    label: t('CHAT_LIST.SORT_ORDER_ITEMS.last_activity_at_desc.TEXT'),
    value: 'last_activity_at_desc',
  },
  {
    label: t('CHAT_LIST.SORT_ORDER_ITEMS.last_activity_at_asc.TEXT'),
    value: 'last_activity_at_asc',
  },
  {
    label: t('CHAT_LIST.SORT_ORDER_ITEMS.last_event_activity_at_desc.TEXT'),
    value: 'last_event_activity_at_desc',
  },
  {
    label: t('CHAT_LIST.SORT_ORDER_ITEMS.last_event_activity_at_asc.TEXT'),
    value: 'last_event_activity_at_asc',
  },
  {
    label: t('CHAT_LIST.SORT_ORDER_ITEMS.created_at_desc.TEXT'),
    value: 'created_at_desc',
  },
  {
    label: t('CHAT_LIST.SORT_ORDER_ITEMS.created_at_asc.TEXT'),
    value: 'created_at_asc',
  },
  {
    label: t('CHAT_LIST.SORT_ORDER_ITEMS.priority_desc.TEXT'),
    value: 'priority_desc',
  },
  {
    label: t('CHAT_LIST.SORT_ORDER_ITEMS.priority_asc.TEXT'),
    value: 'priority_asc',
  },
  {
    label: t('CHAT_LIST.SORT_ORDER_ITEMS.priority_desc_created_at_asc.TEXT'),
    value: 'priority_desc_created_at_asc',
  },
  {
    label: t('CHAT_LIST.SORT_ORDER_ITEMS.waiting_since_asc.TEXT'),
    value: 'waiting_since_asc',
  },
  {
    label: t('CHAT_LIST.SORT_ORDER_ITEMS.waiting_since_desc.TEXT'),
    value: 'waiting_since_desc',
  },
]);

const activeChatSortLabel = computed(
  () =>
    chatSortOptions.value.find(option => option.value === currentSortBy.value)
      ?.label || ''
);

const activeFilterIndicatorCount = computed(() => {
  let count = 0;
  if (props.hasAppliedFilters) count += 1;
  if (
    props.showAssigneeFilter &&
    !props.hasActiveFolders &&
    props.activeAssigneeTab !== ASSIGNEE_TYPE.ALL
  ) {
    count += 1;
  }
  if (!hasAppliedFiltersOrActiveFolders.value && !isDefaultSort.value) {
    count += 1;
  }
  if (props.activeUnreadOnly) {
    count += 1;
  }
  return count;
});

const hasActiveFilterIndicator = computed(
  () => activeFilterIndicatorCount.value > 0
);

const formatBadgeCount = count => {
  const n = Number(count || 0);
  if (n > 99) return '99+';
  return String(n);
};

const closeFilterMenu = () => {
  isFilterMenuOpen.value = false;
};

const toggleFilterMenu = () => {
  isFilterMenuOpen.value = !isFilterMenuOpen.value;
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

const handleAssigneeChange = value => {
  if (value !== props.activeAssigneeTab) {
    emit('assigneeFilterChange', value);
  }
};

const handleSortChange = value => {
  const currentSavedStatus =
    uiSettings.value?.conversations_filter_by?.status || STATUS_TYPE.OPEN;

  emit('basicFilterChange', value, 'sort');
  store.dispatch('setChatSortFilter', value);
  updateUISettings({
    conversations_filter_by: {
      status: currentSavedStatus,
      order_by: value,
    },
  });
};

const openAdvancedFilters = () => {
  closeFilterMenu();
  emit('filtersModal');
};

const handleSaveView = () => {
  closeFilterMenu();
  emit('addFolders');
};

const handleDeleteFolder = () => {
  closeFilterMenu();
  emit('deleteFolders');
};

const handleResetFilters = () => {
  closeFilterMenu();
  emit('resetFilters');
};

const filterPopoverOutsideClick = [
  closeFilterMenu,
  { ignore: ['#toggleConversationFilterButton'] },
];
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

        <!-- Filter popover trigger -->
        <div class="relative shrink-0">
          <Button
            id="toggleConversationFilterButton"
            v-tooltip.top-end="t('CHAT_LIST.FILTER_MENU.BUTTON_LABEL')"
            icon="i-lucide-list-filter"
            type="button"
            data-testid="chatlist-filter-button"
            :aria-label="t('CHAT_LIST.FILTER_MENU.BUTTON_LABEL')"
            :aria-expanded="isFilterMenuOpen"
            aria-haspopup="dialog"
            class="relative"
            size="xs"
            variant="faded"
            :color="
              hasActiveFilterIndicator || isFilterMenuOpen ? 'blue' : 'slate'
            "
            @click="toggleFilterMenu"
            @keydown.escape.stop.prevent="closeFilterMenu"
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
            class="absolute z-50 mt-2"
            :class="{ 'ltr:right-0 rtl:left-0': isOnExpandedLayout }"
          />
          <div
            id="saveFilterTeleportTarget"
            class="absolute z-50 mt-2"
            :class="{ 'ltr:right-0 rtl:left-0': isOnExpandedLayout }"
          />

          <Transition
            enter-active-class="transition duration-150 ease-out"
            enter-from-class="opacity-0 scale-95"
            enter-to-class="opacity-100 scale-100"
            leave-active-class="transition duration-100 ease-in"
            leave-from-class="opacity-100 scale-100"
            leave-to-class="opacity-0 scale-95"
          >
            <div
              v-if="isFilterMenuOpen"
              v-on-click-outside="filterPopoverOutsideClick"
              data-testid="chatlist-filter-popover"
              role="dialog"
              :aria-label="t('CHAT_LIST.FILTER_MENU.BUTTON_LABEL')"
              class="absolute top-full z-40 mt-1.5 w-[280px] origin-top-right rounded-xl border border-n-weak bg-n-solid-2 p-3 shadow-lg ltr:right-0 rtl:left-0"
              @keydown.escape.stop.prevent="closeFilterMenu"
            >
              <div class="flex flex-col gap-3">
                <!-- Assignee row -->
                <div
                  v-if="showAssigneeFilter && !hasActiveFolders"
                  data-testid="filter-menu-assignee-row"
                  class="flex flex-col gap-1.5"
                >
                  <span class="text-xs font-medium text-n-slate-11">
                    {{ t('CHAT_LIST.FILTER_MENU.ASSIGNEE_LABEL') }}
                  </span>
                  <div
                    role="radiogroup"
                    :aria-label="t('CHAT_LIST.FILTER_MENU.ASSIGNEE_LABEL')"
                    class="grid grid-cols-3 gap-1 rounded-lg bg-n-alpha-2 p-0.5"
                  >
                    <button
                      v-for="option in assigneeOptions"
                      :key="option.value"
                      type="button"
                      role="radio"
                      :data-testid="`filter-menu-assignee-${option.value}`"
                      :aria-checked="activeAssigneeTab === option.value"
                      class="inline-flex h-7 items-center justify-center rounded-md px-1.5 text-[11px] font-medium whitespace-nowrap transition-all duration-150 ease-out active:scale-[0.98]"
                      :class="
                        activeAssigneeTab === option.value
                          ? 'bg-n-solid-1 text-n-slate-12 shadow-sm'
                          : 'text-n-slate-11 hover:text-n-slate-12'
                      "
                      @click="handleAssigneeChange(option.value)"
                    >
                      <span class="truncate">{{ option.label }}</span>
                    </button>
                  </div>
                </div>

                <!-- Sort row -->
                <div
                  v-if="!hasAppliedFiltersOrActiveFolders"
                  data-testid="filter-menu-sort-row"
                  class="flex items-center justify-between gap-2"
                >
                  <span class="shrink-0 text-xs font-medium text-n-slate-11">
                    {{ t('CHAT_LIST.FILTER_MENU.SORT_LABEL') }}
                  </span>
                  <SelectMenu
                    data-testid="filter-menu-sort-select"
                    :model-value="currentSortBy"
                    :options="chatSortOptions"
                    :label="activeChatSortLabel"
                    :sub-menu-position="isOnExpandedLayout ? 'left' : 'right'"
                    @update:model-value="handleSortChange"
                  />
                </div>

                <div
                  v-if="
                    (showAssigneeFilter && !hasActiveFolders) ||
                    !hasAppliedFiltersOrActiveFolders
                  "
                  data-testid="filter-menu-divider"
                  class="h-px bg-n-weak"
                />

                <!-- Advanced Filters & Saved Folder actions -->
                <div class="flex flex-col gap-1">
                  <template v-if="hasActiveFolders">
                    <button
                      type="button"
                      data-testid="filter-menu-edit-folder"
                      class="flex h-8 w-full items-center gap-2 rounded-lg px-2 text-left text-xs font-medium text-n-slate-12 transition-colors duration-150 hover:bg-n-alpha-2"
                      @click="openAdvancedFilters"
                    >
                      <span
                        class="i-lucide-pen-line size-3.5 text-n-slate-10"
                        aria-hidden="true"
                      />
                      <span>{{ t('CHAT_LIST.FILTER_MENU.EDIT_FOLDER') }}</span>
                    </button>
                    <button
                      type="button"
                      data-testid="filter-menu-delete-folder"
                      class="flex h-8 w-full items-center gap-2 rounded-lg px-2 text-left text-xs font-medium text-n-ruby-11 transition-colors duration-150 hover:bg-n-ruby-3"
                      @click="handleDeleteFolder"
                    >
                      <span
                        class="i-lucide-trash-2 size-3.5"
                        aria-hidden="true"
                      />
                      <span>{{
                        t('CHAT_LIST.FILTER_MENU.DELETE_FOLDER')
                      }}</span>
                    </button>
                  </template>
                  <template v-else>
                    <button
                      type="button"
                      data-testid="filter-menu-advanced-filters"
                      class="flex h-8 w-full items-center justify-between gap-2 rounded-lg px-2 text-left text-xs font-medium text-n-slate-12 transition-colors duration-150 hover:bg-n-alpha-2"
                      @click="openAdvancedFilters"
                    >
                      <span class="inline-flex items-center gap-2">
                        <span
                          class="i-lucide-sliders-horizontal size-3.5 text-n-slate-10"
                          aria-hidden="true"
                        />
                        <span>{{
                          t('CHAT_LIST.FILTER_MENU.ADVANCED_FILTERS')
                        }}</span>
                      </span>
                      <span
                        class="i-lucide-chevron-right size-3.5 text-n-slate-10"
                        aria-hidden="true"
                      />
                    </button>
                    <button
                      v-if="hasAppliedFilters"
                      type="button"
                      data-testid="filter-menu-save-view"
                      class="flex h-8 w-full items-center gap-2 rounded-lg px-2 text-left text-xs font-medium text-n-slate-12 transition-colors duration-150 hover:bg-n-alpha-2"
                      @click="handleSaveView"
                    >
                      <span
                        class="i-lucide-save size-3.5 text-n-slate-10"
                        aria-hidden="true"
                      />
                      <span>{{ t('CHAT_LIST.FILTER_MENU.SAVE_VIEW') }}</span>
                    </button>
                    <button
                      v-if="hasActiveFilterIndicator || activeAwaitingReplyOnly"
                      type="button"
                      data-testid="filter-menu-reset-filters"
                      class="flex h-8 w-full items-center gap-2 rounded-lg px-2 text-left text-xs font-medium text-n-ruby-11 transition-colors duration-150 hover:bg-n-ruby-3"
                      @click="handleResetFilters"
                    >
                      <span
                        class="i-lucide-rotate-ccw size-3.5"
                        aria-hidden="true"
                      />
                      <span>{{ t('CHAT_LIST.FILTER_MENU.CLEAR_ALL') }}</span>
                    </button>
                  </template>
                </div>
              </div>
            </div>
          </Transition>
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

<script setup>
import { computed, ref } from 'vue';
import { useRoute } from 'vue-router';

import ContactListHeaderWrapper from 'dashboard/components-next/Contacts/ContactsHeader/ContactListHeaderWrapper.vue';
import ContactsActiveFiltersPreview from 'dashboard/components-next/Contacts/ContactsHeader/components/ContactsActiveFiltersPreview.vue';
import PaginationFooter from 'dashboard/components-next/pagination/PaginationFooter.vue';
import ContactsLoadMore from 'dashboard/components-next/Contacts/ContactsLoadMore.vue';

const props = defineProps({
  searchValue: { type: String, default: '' },
  companyFilterValue: { type: String, default: '' },
  companyFilterOptions: { type: Array, default: () => [] },
  headerTitle: { type: String, default: '' },
  showPaginationFooter: { type: Boolean, default: true },
  currentPage: { type: Number, default: 1 },
  totalItems: { type: Number, default: null },
  itemsPerPage: { type: Number, default: 15 },
  activeSort: { type: String, default: '' },
  activeOrdering: { type: String, default: '' },
  activeSegment: { type: Object, default: null },
  segmentsId: { type: [String, Number], default: 0 },
  hasAppliedFilters: { type: Boolean, default: false },
  isFetchingList: { type: Boolean, default: false },
  useInfiniteScroll: { type: Boolean, default: false },
  hasMore: { type: Boolean, default: false },
  isLoadingMore: { type: Boolean, default: false },
});

const emit = defineEmits([
  'update:currentPage',
  'update:sort',
  'search',
  'applyFilter',
  'clearFilters',
  'loadMore',
  'update:companyFilter',
]);

const route = useRoute();

const contactListHeaderWrapper = ref(null);

const isNotSegmentView = computed(() => {
  return route.name !== 'contacts_dashboard_segments_index';
});

const isActiveView = computed(() => {
  return route.name === 'contacts_dashboard_active';
});

const isLabelView = computed(
  () => route.name === 'contacts_dashboard_labels_index'
);

const showActiveFiltersPreview = computed(() => {
  return (
    (props.hasAppliedFilters || !isNotSegmentView.value) &&
    !props.isFetchingList &&
    !isLabelView.value &&
    !isActiveView.value
  );
});

const updateCurrentPage = page => {
  emit('update:currentPage', page);
};

const openFilter = () => {
  contactListHeaderWrapper.value?.onToggleFilters();
};

const openCreateNewContactDialog = prefill => {
  contactListHeaderWrapper.value?.openCreateNewContactDialog(prefill);
};

const showLoadMore = computed(() => {
  return props.useInfiniteScroll && props.hasMore;
});

const showPagination = computed(() => {
  return !props.useInfiniteScroll && props.showPaginationFooter;
});

defineExpose({
  openCreateNewContactDialog,
});
</script>

<template>
  <section class="flex h-full w-full flex-col overflow-hidden bg-n-surface-1">
    <ContactListHeaderWrapper
      ref="contactListHeaderWrapper"
      :show-search="isNotSegmentView && !isActiveView"
      :search-value="searchValue"
      :company-filter-value="companyFilterValue"
      :company-filter-options="companyFilterOptions"
      :active-sort="activeSort"
      :active-ordering="activeOrdering"
      :header-title="headerTitle"
      :total-items="totalItems"
      :active-segment="activeSegment"
      :segments-id="segmentsId"
      :has-applied-filters="hasAppliedFilters"
      :is-label-view="isLabelView"
      :is-active-view="isActiveView"
      @update:sort="emit('update:sort', $event)"
      @search="emit('search', $event)"
      @update:company-filter="emit('update:companyFilter', $event)"
      @apply-filter="emit('applyFilter', $event)"
      @clear-filters="emit('clearFilters')"
    />

    <div class="relative flex min-h-0 flex-1 overflow-hidden">
      <div class="flex min-w-0 flex-1 flex-col overflow-hidden">
        <div
          v-if="showActiveFiltersPreview"
          class="shrink-0 border-b border-n-weak bg-n-surface-1 px-6 py-2"
        >
          <ContactsActiveFiltersPreview
            :active-segment="activeSegment"
            @clear-filters="emit('clearFilters')"
            @open-filter="openFilter"
          />
        </div>

        <slot name="toolbar" />

        <main class="min-h-0 flex-1 overflow-auto bg-n-surface-1">
          <div class="w-full">
            <slot name="default" />
            <div v-if="showLoadMore" class="px-6 py-3">
              <ContactsLoadMore
                :is-loading="isLoadingMore"
                @load-more="emit('loadMore')"
              />
            </div>
          </div>
        </main>

        <footer v-if="showPagination" class="shrink-0">
          <PaginationFooter
            compact
            current-page-info="CONTACTS_LAYOUT.PAGINATION_FOOTER.SHOWING"
            :current-page="currentPage"
            :total-items="totalItems"
            :items-per-page="itemsPerPage"
            class="w-full"
            @update:current-page="updateCurrentPage"
          />
        </footer>
      </div>

      <slot name="drawer" />
    </div>
  </section>
</template>

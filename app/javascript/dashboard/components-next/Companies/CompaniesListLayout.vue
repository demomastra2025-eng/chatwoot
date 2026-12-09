<script setup>
import CompanyHeader from './CompaniesHeader/CompanyHeader.vue';
import PaginationFooter from 'dashboard/components-next/pagination/PaginationFooter.vue';

defineProps({
  searchValue: { type: String, default: '' },
  headerTitle: { type: String, default: '' },
  currentPage: { type: Number, default: 1 },
  totalItems: { type: Number, default: 0 },
  showCreateButton: { type: Boolean, default: true },
  createButtonLabel: { type: String, default: '' },
  activeSort: { type: String, default: 'name' },
  activeOrdering: { type: String, default: '' },
  showPaginationFooter: { type: Boolean, default: true },
});

const emit = defineEmits([
  'update:currentPage',
  'update:sort',
  'search',
  'create',
]);

const updateCurrentPage = page => {
  emit('update:currentPage', page);
};
</script>

<template>
  <section class="flex h-full w-full flex-col overflow-hidden bg-n-surface-1">
    <CompanyHeader
      :search-value="searchValue"
      :header-title="headerTitle"
      :total-items="totalItems"
      :show-create-button="showCreateButton"
      :create-button-label="createButtonLabel"
      :active-sort="activeSort"
      :active-ordering="activeOrdering"
      @search="emit('search', $event)"
      @update:sort="emit('update:sort', $event)"
      @create="emit('create')"
    />

    <div class="relative flex min-h-0 flex-1 overflow-hidden">
      <div class="flex min-w-0 flex-1 flex-col overflow-hidden">
        <slot name="toolbar" />

        <main class="min-h-0 flex-1 overflow-auto bg-n-surface-1">
          <div class="w-full">
            <slot name="default" />
          </div>
        </main>

        <footer v-if="showPaginationFooter" class="shrink-0">
          <PaginationFooter
            compact
            current-page-info="COMPANIES_LAYOUT.PAGINATION_FOOTER.SHOWING"
            :current-page="currentPage"
            :total-items="totalItems"
            :items-per-page="25"
            class="w-full"
            @update:current-page="updateCurrentPage"
          />
        </footer>
      </div>

      <slot name="drawer" />
    </div>
  </section>
</template>

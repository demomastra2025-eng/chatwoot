<script setup>
import DsPageHeader from 'dashboard/components-next/ds/DsPageHeader.vue';
import Button from 'dashboard/components-next/button/Button.vue';
import ComboBox from 'dashboard/components-next/combobox/ComboBox.vue';
import Input from 'dashboard/components-next/input/Input.vue';
import Icon from 'dashboard/components-next/icon/Icon.vue';
import ContactSortMenu from './components/ContactSortMenu.vue';
import ContactMoreActions from './components/ContactMoreActions.vue';
import ComposeConversation from 'dashboard/components-next/NewConversation/ComposeConversation.vue';

defineProps({
  showSearch: { type: Boolean, default: true },
  searchValue: { type: String, default: '' },
  headerTitle: { type: String, required: true },
  buttonLabel: { type: String, default: '' },
  companyFilterValue: { type: String, default: '' },
  companyFilterOptions: { type: Array, default: () => [] },
  activeSort: { type: String, default: 'last_activity_at' },
  activeOrdering: { type: String, default: '' },
  isSegmentsView: { type: Boolean, default: false },
  hasActiveFilters: { type: Boolean, default: false },
  isLabelView: { type: Boolean, default: false },
  isActiveView: { type: Boolean, default: false },
});

const emit = defineEmits([
  'search',
  'filter',
  'update:sort',
  'add',
  'import',
  'export',
  'createSegment',
  'deleteSegment',
  'update:companyFilter',
]);
</script>

<template>
  <DsPageHeader :title="headerTitle">
    <template #actions>
      <div
        v-if="showSearch"
        class="flex min-w-0 flex-wrap items-center gap-2 sm:flex-nowrap"
      >
        <ComboBox
          v-if="companyFilterOptions.length"
          :model-value="companyFilterValue"
          :options="companyFilterOptions"
          size="sm"
          :placeholder="$t('CONTACTS_LAYOUT.HEADER.COMPANY_FILTER.PLACEHOLDER')"
          :search-placeholder="
            $t('CONTACTS_LAYOUT.HEADER.COMPANY_FILTER.SEARCH_PLACEHOLDER')
          "
          class="w-48"
          @update:model-value="emit('update:companyFilter', $event)"
        />
        <Input
          :model-value="searchValue"
          type="search"
          size="sm"
          :placeholder="$t('CONTACTS_LAYOUT.HEADER.SEARCH_PLACEHOLDER')"
          :custom-input-class="[
            '!h-8 bg-n-solid-1 ltr:!pl-3 ltr:!pr-8 !py-1 rtl:!pr-3 rtl:!pl-8',
          ]"
          class="w-56 min-w-0"
          @input="emit('search', $event.target.value)"
        >
          <template #suffix>
            <Icon
              icon="i-lucide-search"
              class="pointer-events-none absolute top-1/2 size-4 -translate-y-1/2 text-n-slate-10 dark:text-n-slate-11 ltr:right-2 rtl:left-2"
            />
          </template>
        </Input>
      </div>

      <div class="flex shrink-0 items-center gap-2">
        <div v-if="!isLabelView && !isActiveView" class="relative">
          <Button
            id="toggleContactsFilterButton"
            :icon="
              isSegmentsView ? 'i-lucide-pen-line' : 'i-lucide-list-filter'
            "
            color="slate"
            size="sm"
            class="relative w-8"
            variant="ghost"
            @click="emit('filter')"
          >
            <div
              v-if="hasActiveFilters && !isSegmentsView"
              class="absolute top-0 right-0 size-2 rounded-full bg-n-brand-solid"
            />
          </Button>
          <slot name="filter" />
        </div>
        <Button
          v-if="
            hasActiveFilters && !isSegmentsView && !isLabelView && !isActiveView
          "
          icon="i-lucide-save"
          color="slate"
          size="sm"
          variant="ghost"
          @click="emit('createSegment')"
        />
        <Button
          v-if="isSegmentsView && !isLabelView && !isActiveView"
          icon="i-lucide-trash"
          color="slate"
          size="sm"
          variant="ghost"
          @click="emit('deleteSegment')"
        />
        <ContactSortMenu
          :active-sort="activeSort"
          :active-ordering="activeOrdering"
          @update:sort="emit('update:sort', $event)"
        />
        <ContactMoreActions
          @add="emit('add')"
          @import="emit('import')"
          @export="emit('export')"
        />
        <div class="h-4 w-px bg-n-weak" />
        <ComposeConversation>
          <template #trigger="{ toggle }">
            <Button :label="buttonLabel" size="sm" @click="toggle" />
          </template>
        </ComposeConversation>
      </div>
    </template>
  </DsPageHeader>
</template>

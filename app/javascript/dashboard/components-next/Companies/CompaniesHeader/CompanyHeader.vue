<script setup>
import DsPageHeader from 'dashboard/components-next/ds/DsPageHeader.vue';
import Input from 'dashboard/components-next/input/Input.vue';
import Icon from 'dashboard/components-next/icon/Icon.vue';
import Button from 'dashboard/components-next/button/Button.vue';
import CompanySortMenu from './components/CompanySortMenu.vue';

defineProps({
  showSearch: { type: Boolean, default: true },
  searchValue: { type: String, default: '' },
  headerTitle: { type: String, required: true },
  showCreateButton: { type: Boolean, default: true },
  createButtonLabel: { type: String, default: '' },
  activeSort: { type: String, default: 'name' },
  activeOrdering: { type: String, default: '' },
});

const emit = defineEmits(['search', 'update:sort', 'create']);
</script>

<template>
  <DsPageHeader :title="headerTitle">
    <template #actions>
      <div v-if="showSearch" class="flex min-w-0 items-center">
        <Input
          :model-value="searchValue"
          type="search"
          size="sm"
          :aria-label="$t('COMPANIES.SEARCH_PLACEHOLDER')"
          :placeholder="$t('COMPANIES.SEARCH_PLACEHOLDER')"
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
        <CompanySortMenu
          :active-sort="activeSort"
          :active-ordering="activeOrdering"
          @update:sort="emit('update:sort', $event)"
        />
        <div v-if="showCreateButton" class="h-4 w-px bg-n-weak" />
        <Button
          v-if="showCreateButton"
          size="sm"
          class="shrink-0"
          :label="createButtonLabel || $t('COMPANIES.ACTIONS.ADD')"
          @click="emit('create')"
        />
      </div>
    </template>
  </DsPageHeader>
</template>

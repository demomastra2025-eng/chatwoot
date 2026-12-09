<script setup>
import { computed, onBeforeUnmount, onMounted, ref } from 'vue';
import { OnClickOutside } from '@vueuse/components';
import { useI18n } from 'vue-i18n';

import Button from 'dashboard/components-next/button/Button.vue';
import SelectMenu from 'dashboard/components-next/selectmenu/SelectMenu.vue';

const props = defineProps({
  activeSort: { type: String, required: true },
  activeOrdering: { type: String, default: '' },
  options: { type: Array, required: true },
});

const emit = defineEmits(['update:sort']);

const { t } = useI18n();
const isMenuOpen = ref(false);

const orderingMenus = computed(() => [
  {
    label: t('SCHEDULING.CATALOG_SORT.ASCENDING'),
    value: '',
  },
  {
    label: t('SCHEDULING.CATALOG_SORT.DESCENDING'),
    value: '-',
  },
]);

const activeSortLabel = computed(() => {
  const match = props.options.find(option => option.value === props.activeSort);
  return match?.label || t('SCHEDULING.CATALOG_SORT.SORT_BY');
});

const activeOrderingLabel = computed(() => {
  const match = orderingMenus.value.find(
    option => option.value === props.activeOrdering
  );
  return match?.label || t('SCHEDULING.CATALOG_SORT.ORDER');
});

const handleSortChange = value => {
  emit('update:sort', { sort: value, order: props.activeOrdering });
};

const handleOrderChange = value => {
  emit('update:sort', { sort: props.activeSort, order: value });
};

const handleKeydown = event => {
  if (isMenuOpen.value && event.key === 'Escape') {
    isMenuOpen.value = false;
  }
};

onMounted(() => {
  window.addEventListener('keydown', handleKeydown);
});

onBeforeUnmount(() => {
  window.removeEventListener('keydown', handleKeydown);
});
</script>

<template>
  <OnClickOutside class="relative" @trigger="isMenuOpen = false">
    <Button
      icon="i-lucide-arrow-down-up"
      color="slate"
      size="sm"
      variant="ghost"
      :aria-label="t('SCHEDULING.CATALOG_SORT.SORT_BY')"
      :aria-expanded="isMenuOpen"
      :class="isMenuOpen ? 'bg-n-alpha-2' : ''"
      data-test="catalog-sort-trigger"
      @click="isMenuOpen = !isMenuOpen"
    />
    <div
      v-if="isMenuOpen"
      data-test="catalog-sort-popover"
      data-ds-overlay-menu="true"
      class="absolute z-30 top-full mt-1 ltr:right-0 rtl:left-0 flex flex-col gap-4 bg-n-alpha-3 backdrop-blur-[100px] border border-n-weak w-[calc(100vw-2rem)] sm:w-max sm:min-w-[320px] max-w-[calc(100vw-2rem)] rounded-xl p-4"
    >
      <div class="flex items-center justify-between gap-3">
        <span class="whitespace-nowrap shrink-0 text-sm text-n-slate-12">
          {{ t('SCHEDULING.CATALOG_SORT.SORT_BY') }}
        </span>
        <SelectMenu
          :model-value="activeSort"
          :options="options"
          :label="activeSortLabel"
          unconstrained-trigger
          sub-menu-position="bottom"
          sub-menu-align="end"
          data-test="catalog-sort-field"
          @update:model-value="handleSortChange"
        />
      </div>
      <div class="flex items-center justify-between gap-3">
        <span class="whitespace-nowrap shrink-0 text-sm text-n-slate-12">
          {{ t('SCHEDULING.CATALOG_SORT.ORDER') }}
        </span>
        <SelectMenu
          :model-value="activeOrdering"
          :options="orderingMenus"
          :label="activeOrderingLabel"
          unconstrained-trigger
          sub-menu-position="bottom"
          sub-menu-align="end"
          data-test="catalog-sort-order"
          @update:model-value="handleOrderChange"
        />
      </div>
    </div>
  </OnClickOutside>
</template>

<script setup>
import { computed } from 'vue';
import { useI18n } from 'vue-i18n';
import { useNumberFormatter } from 'shared/composables/useNumberFormatter';

import Button from 'dashboard/components-next/button/Button.vue';

const props = defineProps({
  currentPage: {
    type: Number,
    required: true,
  },
  totalItems: {
    type: Number,
    required: true,
  },
  itemsPerPage: {
    type: Number,
    default: 16,
  },
  currentPageInfo: {
    type: String,
    default: '',
  },
  compact: {
    type: Boolean,
    default: false,
  },
});
const emit = defineEmits(['update:currentPage']);
const { t, locale } = useI18n();
const { formatCompactNumber, formatFullNumber } = useNumberFormatter();

const totalPages = computed(() =>
  Math.max(1, Math.ceil(props.totalItems / props.itemsPerPage))
);
const startItem = computed(
  () => (props.currentPage - 1) * props.itemsPerPage + 1
);
const endItem = computed(() =>
  Math.min(startItem.value + props.itemsPerPage - 1, props.totalItems)
);
const isFirstPage = computed(() => props.currentPage === 1);
const isLastPage = computed(() => props.currentPage === totalPages.value);
const changePage = newPage => {
  if (newPage >= 1 && newPage <= totalPages.value) {
    emit('update:currentPage', newPage);
  }
};

const currentPageInformation = computed(() => {
  const translationKey = props.currentPageInfo || 'PAGINATION_FOOTER.SHOWING';
  return t(
    translationKey,
    {
      startItem: formatFullNumber(startItem.value),
      endItem: formatFullNumber(endItem.value),
      totalItems: formatCompactNumber(props.totalItems),
    },
    Number(props.totalItems)
  );
});

const isRussianSingularCount = count => {
  const normalizedCount = Math.abs(Number(count));
  if (!Number.isFinite(normalizedCount)) return false;
  return normalizedCount % 10 === 1 && normalizedCount % 100 !== 11;
};

const resolveTwoFormPluralCount = count => {
  const numericCount = Number(count);
  const localeBase = String(locale?.value || '').split('-')[0];
  if (localeBase === 'ru') {
    return isRussianSingularCount(numericCount) ? 1 : 2;
  }
  return numericCount;
};

const pageInfo = computed(() => {
  return t(
    'PAGINATION_FOOTER.CURRENT_PAGE_INFO',
    {
      currentPage: '',
      totalPages: formatCompactNumber(totalPages.value),
    },
    resolveTwoFormPluralCount(totalPages.value)
  );
});
</script>

<template>
  <div
    class="flex flex-col sm:flex-row justify-between w-full border-t border-n-weak mx-auto bg-n-surface-1 px-6 gap-2 items-stretch sm:items-center"
    :class="
      compact
        ? 'min-h-11 sm:h-11 py-1.5'
        : 'min-h-[3.375rem] sm:h-[3.375rem] py-3 before:absolute before:inset-x-0 before:-top-4 before:bg-gradient-to-t before:from-n-surface-1 before:from-0% before:to-transparent before:h-4 before:pointer-events-none'
    "
  >
    <div class="flex min-w-0 items-center gap-3">
      <span
        class="min-w-0 line-clamp-1 text-n-slate-11 tabular-nums"
        :class="compact ? 'text-label-small' : 'text-body-main'"
      >
        {{ currentPageInformation }}
      </span>
    </div>
    <div
      class="flex min-w-0 max-w-full items-center justify-end gap-1 sm:gap-2"
    >
      <Button
        icon="i-lucide-chevrons-left"
        :aria-label="$t('GENERAL.PAGINATION.FIRST_PAGE')"
        variant="ghost"
        size="sm"
        color="slate"
        class="shrink-0 !w-8 !h-6"
        :disabled="isFirstPage"
        @click="changePage(1)"
      />
      <Button
        icon="i-lucide-chevron-left"
        :aria-label="$t('GENERAL.PAGINATION.PREVIOUS_PAGE')"
        variant="ghost"
        color="slate"
        size="sm"
        class="shrink-0 !w-8 !h-6"
        :disabled="isFirstPage"
        @click="changePage(currentPage - 1)"
      />
      <div class="inline-flex min-w-0 items-center gap-2 text-sm">
        <span
          class="shrink-0 px-3 tabular-nums py-0.5 font-420 bg-n-input-background text-body-main text-n-slate-12 rounded-md"
        >
          {{ formatFullNumber(currentPage) }}
        </span>
        <span class="truncate text-body-main text-n-slate-11">
          {{ pageInfo }}
        </span>
      </div>
      <Button
        icon="i-lucide-chevron-right"
        :aria-label="$t('GENERAL.PAGINATION.NEXT_PAGE')"
        variant="ghost"
        color="slate"
        size="sm"
        class="shrink-0 !w-8 !h-6"
        :disabled="isLastPage"
        @click="changePage(currentPage + 1)"
      />
      <Button
        icon="i-lucide-chevrons-right"
        :aria-label="$t('GENERAL.PAGINATION.LAST_PAGE')"
        variant="ghost"
        color="slate"
        size="sm"
        class="shrink-0 !w-8 !h-6"
        :disabled="isLastPage"
        @click="changePage(totalPages)"
      />
    </div>
  </div>
</template>

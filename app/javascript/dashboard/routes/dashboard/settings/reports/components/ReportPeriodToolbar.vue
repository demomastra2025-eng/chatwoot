<script setup>
import { computed } from 'vue';
import { useI18n } from 'vue-i18n';
import DsPageHeader from 'dashboard/components-next/ds/DsPageHeader.vue';
import DsSegmented from 'dashboard/components-next/ds/DsSegmented.vue';
import Input from 'dashboard/components-next/input/Input.vue';

const props = defineProps({
  title: {
    type: String,
    required: true,
  },
  preset: {
    type: String,
    default: '30d',
  },
  fromDate: {
    type: String,
    default: '',
  },
  toDate: {
    type: String,
    default: '',
  },
});

const emit = defineEmits(['update:preset', 'update:fromDate', 'update:toDate']);

const { t } = useI18n();

const periodOptions = computed(() => [
  { value: 'today', label: t('REPORTS_V2.PERIODS.TODAY') },
  { value: '7d', label: t('REPORTS_V2.PERIODS.LAST_7_DAYS') },
  { value: '30d', label: t('REPORTS_V2.PERIODS.LAST_30_DAYS') },
  { value: 'custom', label: t('REPORTS_V2.PERIODS.CUSTOM') },
]);

const selectedPreset = computed({
  get: () => props.preset,
  set: value => emit('update:preset', value),
});
</script>

<template>
  <div class="-mx-6 min-w-0">
    <DsPageHeader
      :title="title"
      :sticky="false"
      :bordered="preset !== 'custom'"
    >
      <template v-if="$slots.back" #back>
        <slot name="back" />
      </template>

      <template #title>
        <h1
          class="m-0 truncate text-heading-1 text-n-slate-12"
          data-test-id="report-toolbar-title"
        >
          {{ title }}
        </h1>
      </template>

      <template #actions>
        <div class="max-w-full overflow-x-auto">
          <DsSegmented
            v-model="selectedPreset"
            :options="periodOptions"
            :label="t('REPORTS_V2.PERIODS.ARIA_LABEL')"
            data-test-id="report-period-segmented"
          />
        </div>
        <slot name="filters" />
        <slot name="actions" />
      </template>
    </DsPageHeader>

    <div
      v-if="preset === 'custom'"
      class="grid grid-cols-1 min-[380px]:grid-cols-2 sm:flex sm:flex-wrap items-center gap-2 sm:gap-3 min-w-0 border-b border-n-weak bg-n-surface-1 px-6 py-2.5"
      data-test-id="report-custom-date-inputs"
    >
      <div class="flex items-center gap-1.5 min-w-0">
        <label
          for="report-period-from"
          class="shrink-0 text-xs font-normal text-n-slate-11"
        >
          {{ t('REPORTS_V2.PERIODS.FROM') }}
        </label>
        <Input
          id="report-period-from"
          type="date"
          size="sm"
          :model-value="fromDate"
          :max="toDate || ''"
          :aria-label="t('REPORTS_V2.PERIODS.FROM')"
          @update:model-value="emit('update:fromDate', $event)"
        />
      </div>
      <div class="flex items-center gap-1.5 min-w-0">
        <label
          for="report-period-to"
          class="shrink-0 text-xs font-normal text-n-slate-11"
        >
          {{ t('REPORTS_V2.PERIODS.TO') }}
        </label>
        <Input
          id="report-period-to"
          type="date"
          size="sm"
          :model-value="toDate"
          :min="fromDate || ''"
          :aria-label="t('REPORTS_V2.PERIODS.TO')"
          @update:model-value="emit('update:toDate', $event)"
        />
      </div>
    </div>
  </div>
</template>

<script setup>
import { computed } from 'vue';
import { useI18n } from 'vue-i18n';

// Compact hairline meter. Supports start-aligned (default) and end-aligned
// executive table share mini-bars.
const props = defineProps({
  value: { type: Number, required: true },
  max: { type: Number, default: 100 },
  tone: {
    type: String,
    default: 'accent',
    validator: value =>
      ['accent', 'slate', 'warn', 'bad', 'auto'].includes(value),
  },
  align: {
    type: String,
    default: 'start',
    validator: value => ['start', 'end'].includes(value),
  },
  warnAt: { type: Number, default: 80 },
  badAt: { type: Number, default: 95 },
  showValue: { type: Boolean, default: true },
  formattedValue: { type: String, default: '' },
  label: { type: String, default: '' },
  valueText: { type: String, default: '' },
});

const { t } = useI18n();

const percent = computed(() => {
  if (!props.max) return 0;
  const raw = (props.value / props.max) * 100;
  if (!Number.isFinite(raw)) return 0;
  return Math.min(100, Math.max(0, Math.round(raw * 100) / 100));
});

const resolvedTone = computed(() => {
  if (props.tone !== 'auto') return props.tone;
  if (percent.value >= props.badAt) return 'bad';
  if (percent.value >= props.warnAt) return 'warn';
  return 'accent';
});

const TONE_CLASSES = {
  accent: { track: 'bg-n-brand/15', fill: 'bg-n-brand' },
  slate: { track: 'bg-n-alpha-2', fill: 'bg-n-slate-12' },
  warn: { track: 'bg-n-status-warn/15', fill: 'bg-n-status-warn' },
  bad: { track: 'bg-n-status-bad/15', fill: 'bg-n-status-bad' },
};

const computedValueText = computed(
  () =>
    props.valueText ||
    props.formattedValue ||
    t('DESIGN_SYSTEM.METER.VALUE', { value: percent.value })
);
</script>

<template>
  <div
    class="flex min-w-0 items-center gap-2.5"
    :class="align === 'end' ? 'justify-end' : ''"
    :data-tone="resolvedTone"
  >
    <div
      role="meter"
      :aria-label="label || undefined"
      aria-valuemin="0"
      aria-valuemax="100"
      :aria-valuenow="percent"
      :aria-valuetext="computedValueText"
      class="overflow-hidden rounded-full"
      :class="[
        align === 'end' ? 'h-1.5 w-16 flex-none' : 'h-1 min-w-12 flex-1',
        TONE_CLASSES[resolvedTone].track,
      ]"
    >
      <div
        class="h-full rounded-full transition-[width] duration-200 ease-out"
        :class="TONE_CLASSES[resolvedTone].fill"
        :style="{ width: `${percent}%` }"
        data-test-id="ds-meter-fill"
      />
    </div>
    <span
      v-if="showValue"
      class="flex-shrink-0 text-xs tabular-nums"
      :class="
        align === 'end'
          ? 'min-w-[44px] text-end text-n-slate-11'
          : 'text-ds-caption text-n-slate-12'
      "
    >
      {{ computedValueText }}
    </span>
  </div>
</template>

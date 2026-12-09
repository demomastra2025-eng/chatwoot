<script setup>
// Key indicators:
// - variant="strip" (default): ONE card split by thin vertical dividers.
// - variant="cards": uniform hairline KPI cards with optional delta pills
//   (no colored top/left border stripes).
defineProps({
  reserveSpace: { type: Boolean, default: false },
  variant: {
    type: String,
    default: 'strip',
    validator: value => ['strip', 'cards'].includes(value),
  },
  items: {
    type: Array,
    required: true,
    validator: items => items.every(item => item.label !== undefined),
  },
});

const deltaToneClass = tone => {
  if (tone === 'up') return 'bg-n-teal-2 text-n-teal-11';
  if (tone === 'down') return 'bg-n-ruby-2 text-n-ruby-11';
  return 'bg-n-alpha-2 text-n-slate-11';
};
</script>

<template>
  <dl
    v-if="variant === 'cards'"
    class="m-0 grid grid-cols-1 gap-3.5 sm:grid-cols-2 lg:grid-cols-[repeat(var(--ds-stat-columns),minmax(0,1fr))]"
    :style="{ '--ds-stat-columns': items.length }"
    data-test-id="ds-stat-cards"
  >
    <div
      v-for="(item, index) in items"
      :key="item.key || index"
      class="flex min-w-0 flex-col justify-between rounded-ds-card border border-solid border-n-weak bg-n-solid-2 px-5 py-[18px]"
      data-test-id="ds-stat"
    >
      <dt class="text-xs font-medium tracking-[0.01em] text-n-slate-11">
        {{ item.label }}
      </dt>
      <dd
        class="m-0 mt-2.5 flex flex-wrap items-baseline justify-between gap-2"
      >
        <span
          class="min-w-0 break-words text-[26px] font-semibold leading-[1.1] tracking-[-0.025em] text-n-slate-12 tabular-nums xl:text-[28px]"
          data-test-id="ds-stat-value"
        >
          <slot name="value" :item="item">{{ item.value }}</slot>
        </span>
        <span
          v-if="item.delta && item.delta.label"
          class="inline-flex shrink-0 items-center rounded-[5px] px-1.5 py-0.5 text-xs font-semibold tabular-nums"
          :class="deltaToneClass(item.delta.tone)"
          data-test-id="ds-stat-delta"
        >
          {{ item.delta.label }}
        </span>
      </dd>
      <dd
        v-if="item.note || $slots.note"
        class="m-0 mt-2 text-xs text-n-slate-10 tabular-nums"
        data-test-id="ds-stat-note"
      >
        <slot name="note" :item="item">{{ item.note }}</slot>
      </dd>
    </div>
  </dl>

  <dl
    v-else
    class="m-0 grid grid-cols-2 overflow-hidden rounded-ds-card border border-solid border-n-weak bg-n-solid-2 md:grid-cols-[repeat(var(--ds-stat-columns),minmax(0,1fr))]"
    :style="{ '--ds-stat-columns': items.length }"
  >
    <div
      v-for="(item, index) in items"
      :key="item.key || index"
      class="min-w-0 border-0 border-solid border-n-weak px-5 py-[18px] md:border-e md:last:border-e-0 max-md:odd:border-e max-md:[&:nth-child(n+3)]:border-t"
      data-test-id="ds-stat"
    >
      <dt
        class="text-ds-caption text-n-slate-11"
        :class="{ 'min-h-[2lh]': reserveSpace }"
      >
        {{ item.label }}
      </dt>
      <dd
        :class="{ 'min-h-[2lh]': reserveSpace }"
        class="m-0 mt-1.5 break-words whitespace-normal text-ds-figure text-n-slate-12"
      >
        <slot name="value" :item="item">{{ item.value }}</slot>
      </dd>
      <dd
        v-if="item.note || $slots.note"
        :class="{ 'min-h-[3lh] md:min-h-[2lh]': reserveSpace }"
        class="m-0 mt-1 text-ds-caption text-n-slate-11"
      >
        <slot name="note" :item="item">{{ item.note }}</slot>
      </dd>
    </div>
  </dl>
</template>

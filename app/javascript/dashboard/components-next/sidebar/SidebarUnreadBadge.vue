<script setup>
import { computed, useAttrs } from 'vue';

const props = defineProps({
  value: { type: [Number, String], default: 0 },
  variant: {
    type: String,
    default: 'soft',
    validator: value => ['soft', 'solid'].includes(value),
  },
});

defineOptions({ inheritAttrs: false });

const attrs = useAttrs();
const count = computed(() => Number(props.value) || 0);
const label = computed(() =>
  count.value > 999 ? '999+' : String(count.value)
);
</script>

<template>
  <span class="contents">
    <span
      v-if="count > 0"
      v-bind="attrs"
      data-test-id="sidebar-unread-badge"
      class="shrink-0 px-1.5 text-xs font-medium leading-5"
      :class="
        props.variant === 'solid'
          ? 'rounded-full bg-n-violet-9 text-white ring-2 ring-n-rail-bg'
          : 'rounded-md bg-n-brand/10 text-n-brand'
      "
    >
      {{ label }}
    </span>
  </span>
</template>

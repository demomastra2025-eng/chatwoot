<script setup>
import { computed } from 'vue';

// Unified 56px full-width page header (OneLink UI Standards v1.0):
// 100% width, px-6 outer gutter, 1px border-n-weak, text-heading-1, 32px controls.
const props = defineProps({
  title: { type: String, default: '' },
  count: { type: [Number, String], default: null },
  description: { type: String, default: '' },
  sticky: { type: Boolean, default: true },
  bordered: { type: Boolean, default: true },
  contentClass: { type: String, default: '' },
  titleClass: { type: String, default: '' },
  centerClass: { type: String, default: '' },
  actionsClass: { type: String, default: '' },
});

const hasCount = computed(
  () => props.count !== null && props.count !== undefined && props.count !== ''
);
</script>

<template>
  <header
    class="box-border flex min-h-14 w-full shrink-0 items-center bg-n-surface-1 px-6"
    :class="[
      sticky ? 'sticky top-0 z-20' : '',
      bordered ? 'border-b border-n-weak' : '',
    ]"
  >
    <div
      class="flex w-full min-w-0 flex-wrap items-center justify-between gap-x-4 gap-y-2 py-2"
      :class="contentClass"
    >
      <div
        data-test-id="ds-page-header-title-wrap"
        class="flex min-w-[min(100%,12rem)] flex-1 flex-col gap-0.5"
        :class="titleClass"
      >
        <div class="flex min-w-0 flex-wrap items-center gap-2.5">
          <slot name="back" />

          <div class="flex min-w-0 items-center gap-2">
            <slot name="title">
              <h1 class="m-0 truncate text-heading-1 text-n-slate-12">
                {{ title }}
              </h1>
            </slot>

            <span
              v-if="hasCount"
              data-test-id="ds-page-header-count"
              class="inline-flex shrink-0 items-center rounded-md bg-n-alpha-2 px-2 py-0.5 text-label-small font-medium tabular-nums text-n-slate-11"
            >
              {{ count }}
            </span>

            <slot name="title-actions" />
          </div>

          <div
            v-if="$slots.left"
            class="flex min-w-0 flex-wrap items-center gap-2"
          >
            <slot name="left" />
          </div>
        </div>

        <p v-if="description" class="mb-0 text-body-main text-n-slate-11">
          {{ description }}
        </p>
      </div>

      <div
        v-if="$slots.center"
        class="flex min-w-0 flex-wrap items-center justify-center gap-2"
        :class="centerClass"
      >
        <slot name="center" />
      </div>

      <div
        v-if="$slots.actions"
        class="flex min-w-0 flex-wrap items-center gap-2 md:ms-auto md:justify-end"
        :class="actionsClass"
      >
        <slot name="actions" />
      </div>
    </div>
  </header>
</template>

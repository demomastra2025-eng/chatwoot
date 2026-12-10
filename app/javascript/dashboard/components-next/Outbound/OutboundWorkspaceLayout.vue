<script setup>
import DsPageHeader from 'dashboard/components-next/ds/DsPageHeader.vue';

defineProps({
  title: {
    type: String,
    default: '',
  },
  description: {
    type: String,
    default: '',
  },
  flush: {
    type: Boolean,
    default: false,
  },
});
</script>

<template>
  <section
    class="flex h-full min-h-0 w-full flex-col overflow-hidden bg-n-background"
  >
    <DsPageHeader
      :title="title"
      :description="description"
      :bordered="!$slots.tabs"
    >
      <template v-if="$slots.meta || $slots['header-meta']" #title-actions>
        <div
          class="inline-flex shrink-0 items-center gap-1.5 rounded-full bg-n-alpha-2 px-2.5 py-0.5 text-xs font-medium tabular-nums text-n-slate-11"
        >
          <slot name="meta" />
          <slot name="header-meta" />
        </div>
      </template>
      <template v-if="$slots.actions || $slots['header-actions']" #actions>
        <slot name="actions" />
        <slot name="header-actions" />
      </template>
    </DsPageHeader>

    <div
      v-if="$slots.tabs"
      class="shrink-0 border-b border-n-weak bg-n-surface-1 px-6 pb-3"
    >
      <slot name="tabs" />
    </div>

    <div v-if="flush" class="min-h-0 flex-1 overflow-auto bg-n-surface-1">
      <slot />
    </div>
    <div v-else class="min-h-0 flex-1 overflow-y-auto px-6 py-4">
      <div class="flex w-full flex-col gap-4">
        <slot />
      </div>
    </div>
  </section>
</template>

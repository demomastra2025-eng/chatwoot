<script setup>
import { computed } from 'vue';

const props = defineProps({
  headers: {
    type: Array,
    default: () => [],
  },
  items: {
    type: Array,
    default: () => [],
  },
  noDataMessage: {
    type: String,
    default: '',
  },
  loading: {
    type: Boolean,
    default: false,
  },
  showHeaderTopBorder: {
    type: Boolean,
    default: true,
  },
});

const hasHeaderSlot = computed(() => !!props.headers.length);
const showHeaders = computed(
  () => hasHeaderSlot.value && props.items.length > 0
);
</script>

<template>
  <div class="w-full min-w-0 overflow-x-auto">
    <table class="min-w-full table-auto border-collapse divide-y divide-n-weak">
      <thead
        v-if="showHeaders"
        class="bg-n-surface-1 border-b border-n-weak"
        :class="props.showHeaderTopBorder ? 'border-t border-n-weak' : ''"
      >
        <tr class="h-9">
          <th
            v-for="(header, index) in headers"
            :key="index"
            class="h-9 px-3 first:ltr:pl-0 first:rtl:pr-0 last:ltr:pr-0 last:rtl:pl-0 py-2 text-start text-xs font-medium text-n-slate-11 whitespace-nowrap"
          >
            <slot :name="`header-${index}`" :header="header">
              {{ header }}
            </slot>
          </th>
        </tr>
      </thead>
      <tbody class="divide-y divide-n-weak text-n-slate-11">
        <template v-if="items.length">
          <slot name="row" :items="items" />
        </template>
        <tr v-else-if="noDataMessage && !loading">
          <td
            :colspan="headers.length || 1"
            class="py-20 text-center text-body-main !text-base text-n-slate-11"
          >
            {{ noDataMessage }}
          </td>
        </tr>
      </tbody>
    </table>
  </div>
</template>

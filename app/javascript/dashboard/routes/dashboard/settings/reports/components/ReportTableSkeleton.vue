<script setup>
import { computed } from 'vue';

const props = defineProps({
  columns: {
    type: Array,
    required: true,
  },
  rowCount: {
    type: Number,
    default: 5,
  },
  fixedHeight: {
    type: Number,
    default: null,
  },
});

const skeletonRows = computed(() =>
  Array.from({ length: Math.max(1, props.rowCount) }, (_, idx) => idx + 1)
);

const containerStyle = computed(() =>
  props.fixedHeight ? { height: `${props.fixedHeight}px` } : undefined
);

const alignClass = column =>
  column.numeric || column.align === 'end' ? 'text-end' : 'text-start';
</script>

<template>
  <div
    class="w-full overflow-x-auto"
    :class="fixedHeight ? 'overflow-y-hidden' : 'min-h-[248px]'"
    :style="containerStyle"
    aria-busy="true"
    data-test-id="report-table-skeleton"
  >
    <table class="w-full border-collapse text-sm text-n-slate-12">
      <thead>
        <tr>
          <th
            v-for="column in columns"
            :key="column.key"
            scope="col"
            class="whitespace-nowrap border-0 border-b border-solid border-n-weak px-3 py-2 text-xs font-medium text-n-slate-11 first:ps-5 last:pe-5"
            :class="alignClass(column)"
          >
            {{ column.label }}
          </th>
        </tr>
      </thead>
      <tbody>
        <tr
          v-for="rowIndex in skeletonRows"
          :key="rowIndex"
          class="[&:last-child>td]:border-b-0"
        >
          <td
            v-for="(column, colIndex) in columns"
            :key="column.key"
            class="border-0 border-b border-solid border-n-weak px-3 py-[13px] align-middle first:ps-5 last:pe-5"
            :class="alignClass(column)"
          >
            <span
              class="inline-block h-3.5 animate-pulse bg-n-alpha-2 align-middle"
              :class="colIndex === 0 ? 'w-32' : 'w-14'"
              aria-hidden="true"
            />
          </td>
        </tr>
      </tbody>
    </table>
  </div>
</template>

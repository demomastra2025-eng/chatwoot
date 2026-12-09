<script setup>
import { computed } from 'vue';
import { useI18n } from 'vue-i18n';
import Checkbox from 'dashboard/components-next/checkbox/Checkbox.vue';
import DsState from './DsState.vue';

// Shared data table: thin 1px row lines, muted header, numeric columns aligned
// to the end with tabular figures. Supports `workspace` variant (36px sticky
// header, 44px rows, selection checkboxes, sortable headers, clickable rows).
const props = defineProps({
  columns: {
    type: Array,
    required: true,
    validator: columns => columns.every(column => column.key && column.label),
  },
  rows: { type: Array, default: () => [] },
  footerRow: { type: Object, default: null },
  rowKey: { type: [String, Function], default: 'id' },
  caption: { type: String, default: '' },
  emptyText: { type: String, default: '' },
  emptyDescription: { type: String, default: '' },
  loadingText: { type: String, default: '' },
  showEmptyState: { type: Boolean, default: true },
  variant: {
    type: String,
    default: 'default',
    validator: value => ['default', 'workspace'].includes(value),
  },
  stickyHeader: { type: Boolean, default: false },
  selectable: { type: Boolean, default: false },
  selectedIds: { type: Array, default: () => [] },
  activeRowKey: { type: [String, Number], default: null },
  clickableRows: { type: Boolean, default: false },
  sortKey: { type: String, default: '' },
  sortOrder: { type: String, default: '' },
  loading: { type: Boolean, default: false },
});

const emit = defineEmits([
  'rowClick',
  'sort',
  'toggleSelect',
  'toggleSelectAll',
]);

const { t } = useI18n();

const isWorkspace = computed(() => props.variant === 'workspace');
const useStickyHeader = computed(() => props.stickyHeader || isWorkspace.value);

const keyFor = (row, index) => {
  if (typeof props.rowKey === 'function') return props.rowKey(row);
  return row[props.rowKey] ?? index;
};

const selectedIdSet = computed(() => new Set(props.selectedIds || []));

const visibleRowKeys = computed(() =>
  props.rows.map((row, index) => keyFor(row, index))
);

const allSelected = computed(
  () =>
    visibleRowKeys.value.length > 0 &&
    visibleRowKeys.value.every(key => selectedIdSet.value.has(key))
);

const someSelected = computed(
  () =>
    !allSelected.value &&
    visibleRowKeys.value.some(key => selectedIdSet.value.has(key))
);

const isRowSelected = (row, index) =>
  selectedIdSet.value.has(keyFor(row, index));

const isRowActive = (row, index) => {
  if (props.activeRowKey === null || props.activeRowKey === undefined) {
    return false;
  }
  return String(keyFor(row, index)) === String(props.activeRowKey);
};

const alignClass = column =>
  column.numeric || column.align === 'end' ? 'text-end' : 'text-start';

const sortFieldFor = column => column.sortKey || column.key;

const isColumnSorted = column =>
  Boolean(column.sortable) && props.sortKey === sortFieldFor(column);

const ariaSortFor = column => {
  if (!column.sortable) return undefined;
  if (!isColumnSorted(column)) return 'none';
  return props.sortOrder === '-' ? 'descending' : 'ascending';
};

const handleSortClick = column => {
  if (!column.sortable) return;
  const field = sortFieldFor(column);
  const nextOrder =
    props.sortKey === field && props.sortOrder === '' ? '-' : '';
  emit('sort', { sort: field, order: nextOrder });
};

const handleSelectAllChange = event => {
  emit('toggleSelectAll', Boolean(event.target.checked));
};

const handleRowCheckboxChange = (row, index, event) => {
  emit('toggleSelect', {
    id: keyFor(row, index),
    row,
    checked: Boolean(event.target.checked),
  });
};

const handleRowClick = (row, index) => {
  if (!props.clickableRows) return;
  emit('rowClick', { id: keyFor(row, index), row });
};

const formatCellValue = value => {
  if (value === null || value === undefined || value === '') {
    return isWorkspace.value ? '—' : '';
  }
  return value;
};

const isEmptyValue = value =>
  value === null || value === undefined || value === '';
</script>

<template>
  <div
    class="relative w-full bg-n-surface-1"
    :class="useStickyHeader ? '' : 'overflow-x-auto'"
  >
    <div
      v-if="loading && rows.length"
      data-test-id="ds-table-loading-bar"
      class="pointer-events-none z-20 h-0.5 animate-pulse bg-n-brand"
      :class="
        useStickyHeader
          ? 'sticky top-0 -mb-0.5 w-full'
          : 'absolute inset-x-0 top-0'
      "
    />
    <table class="w-full border-collapse text-sm text-n-slate-12">
      <caption v-if="caption" class="sr-only">
        {{
          caption
        }}
      </caption>
      <thead>
        <tr>
          <th
            v-if="selectable"
            scope="col"
            class="w-11 border-0 border-b border-solid border-n-weak ps-6 pe-2 align-middle"
            :class="[
              isWorkspace ? 'h-9 bg-n-solid-2 py-0' : 'py-2.5',
              useStickyHeader
                ? isWorkspace
                  ? 'sticky top-0 z-10 bg-n-solid-2'
                  : 'sticky top-0 z-10 bg-n-surface-1'
                : '',
            ]"
          >
            <div class="flex items-center">
              <Checkbox
                :model-value="allSelected"
                :indeterminate="someSelected"
                :aria-label="t('DESIGN_SYSTEM.TABLE.SELECT_ALL')"
                @change="handleSelectAllChange"
              />
            </div>
          </th>
          <th
            v-for="column in columns"
            :key="column.key"
            scope="col"
            :aria-sort="ariaSortFor(column)"
            class="whitespace-nowrap border-0 border-b border-solid border-n-weak px-3 text-label-small font-medium text-n-slate-11"
            :class="[
              alignClass(column),
              isWorkspace
                ? 'h-9 bg-n-solid-2 py-0 uppercase tracking-wide first:ps-6 last:pe-6'
                : 'py-2.5 text-xs first:ps-5 last:pe-5',
              useStickyHeader
                ? isWorkspace
                  ? 'sticky top-0 z-10 bg-n-solid-2'
                  : 'sticky top-0 z-10 bg-n-surface-1'
                : '',
              column.headerClass,
            ]"
          >
            <button
              v-if="column.sortable"
              type="button"
              :aria-label="
                t('DESIGN_SYSTEM.TABLE.SORT_BY', { column: column.label })
              "
              class="inline-flex items-center gap-1 p-0 text-label-small font-medium transition-colors hover:text-n-slate-12"
              :class="[
                isWorkspace ? 'uppercase tracking-wide' : '',
                isColumnSorted(column) ? 'text-n-slate-12' : 'text-n-slate-11',
                column.numeric || column.align === 'end'
                  ? 'flex-row-reverse'
                  : '',
              ]"
              @click="handleSortClick(column)"
            >
              <span>{{ column.label }}</span>
              <span
                class="size-3.5 shrink-0"
                :class="
                  isColumnSorted(column)
                    ? sortOrder === '-'
                      ? 'i-lucide-arrow-down text-n-slate-12'
                      : 'i-lucide-arrow-up text-n-slate-12'
                    : 'i-lucide-arrow-up-down text-n-slate-11/70 dark:text-n-slate-11/85'
                "
                aria-hidden="true"
              />
            </button>
            <template v-else>
              {{ column.label }}
            </template>
          </th>
        </tr>
      </thead>
      <tbody v-if="rows.length">
        <tr
          v-for="(row, index) in rows"
          :key="keyFor(row, index)"
          :data-row-key="keyFor(row, index)"
          :data-active="isRowActive(row, index) ? 'true' : undefined"
          :data-selected="isRowSelected(row, index) ? 'true' : undefined"
          class="group transition-colors duration-100"
          :class="[
            !isWorkspace ? '[&:last-child>td]:border-b-0' : '',
            clickableRows ? 'cursor-pointer' : '',
            isRowActive(row, index)
              ? 'bg-n-blue-2'
              : isRowSelected(row, index)
                ? 'bg-n-blue-2/70'
                : clickableRows
                  ? 'hover:bg-n-alpha-1'
                  : '',
          ]"
          @click="handleRowClick(row, index)"
        >
          <td
            v-if="selectable"
            class="w-11 border-t-0 border-e-0 border-b border-solid border-n-weak ps-6 pe-2 align-middle"
            :class="[
              isWorkspace ? 'h-11 py-0' : 'py-3',
              isRowActive(row, index)
                ? 'border-s-2 border-s-n-brand'
                : 'border-s-0',
            ]"
            @click.stop
          >
            <div class="flex items-center">
              <Checkbox
                :model-value="isRowSelected(row, index)"
                :aria-label="t('DESIGN_SYSTEM.TABLE.SELECT_ROW')"
                @change="event => handleRowCheckboxChange(row, index, event)"
              />
            </div>
          </td>
          <td
            v-for="(column, colIndex) in columns"
            :key="column.key"
            class="border-t-0 border-e-0 border-b border-solid border-n-weak px-3 align-middle"
            :class="[
              alignClass(column),
              isWorkspace
                ? 'h-11 py-0 whitespace-nowrap text-body-main first:ps-6 last:pe-6'
                : 'py-3 first:ps-5 last:pe-5',
              !selectable && colIndex === 0 && isRowActive(row, index)
                ? 'border-s-2 border-s-n-brand'
                : 'border-s-0',
              { 'tabular-nums': column.numeric },
              column.cellClass,
            ]"
          >
            <slot
              :name="`cell-${column.key}`"
              :row="row"
              :value="row[column.key]"
            >
              <span
                :class="isEmptyValue(row[column.key]) ? 'text-n-slate-10' : ''"
              >
                {{ formatCellValue(row[column.key]) }}
              </span>
            </slot>
          </td>
        </tr>
      </tbody>
      <tfoot v-if="footerRow && rows.length" data-test-id="ds-table-footer">
        <tr class="bg-n-alpha-1 font-semibold text-n-slate-12">
          <td
            v-if="selectable"
            class="border-0 border-t border-solid border-n-weak ps-6 pe-2 align-middle"
          />
          <td
            v-for="column in columns"
            :key="column.key"
            class="border-0 border-t border-solid border-n-weak px-3 py-3 align-middle"
            :class="[
              alignClass(column),
              isWorkspace ? 'first:ps-6 last:pe-6' : 'first:ps-5 last:pe-5',
              { 'tabular-nums': column.numeric },
            ]"
          >
            <slot
              :name="`footer-${column.key}`"
              :row="footerRow"
              :value="footerRow[column.key]"
            >
              {{ footerRow[column.key] ?? '' }}
            </slot>
          </td>
        </tr>
      </tfoot>
    </table>
    <DsState
      v-if="!rows.length && loading"
      state="loading"
      compact
      :title="loadingText || t('DESIGN_SYSTEM.STATE.LOADING')"
    />
    <DsState
      v-else-if="!rows.length && showEmptyState"
      state="empty"
      compact
      :title="emptyText || t('DESIGN_SYSTEM.TABLE.EMPTY')"
      :description="emptyDescription"
    />
  </div>
</template>

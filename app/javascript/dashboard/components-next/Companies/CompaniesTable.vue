<script setup>
import { computed } from 'vue';
import { useI18n } from 'vue-i18n';
import { dynamicTime } from 'shared/helpers/timeHelper';

import DsTable from 'dashboard/components-next/ds/DsTable.vue';
import Avatar from 'dashboard/components-next/avatar/Avatar.vue';

const props = defineProps({
  companies: {
    type: Array,
    required: true,
  },
  selectedCompanyIds: {
    type: Array,
    default: () => [],
  },
  activeCompanyId: {
    type: [Number, String],
    default: null,
  },
  activeSort: {
    type: String,
    default: 'name',
  },
  activeOrdering: {
    type: String,
    default: '',
  },
  isLoading: {
    type: Boolean,
    default: false,
  },
});

const emit = defineEmits([
  'toggleCompany',
  'toggleAll',
  'selectCompany',
  'sort',
]);

const { t } = useI18n();

const dealsValueFor = company => {
  if (company?.dealsCount !== undefined && company?.dealsCount !== null) {
    return Number(company.dealsCount);
  }
  if (
    company?.activeDealsCount !== undefined &&
    company?.activeDealsCount !== null
  ) {
    return Number(company.activeDealsCount);
  }
  return null;
};

// Show Deals column ONLY when the actual API payload includes deal counts — never fake data.
const hasDealsField = computed(() =>
  props.companies.some(company => dealsValueFor(company) !== null)
);

const columns = computed(() => [
  {
    key: 'name',
    label: t('COMPANIES.TABLE.COLUMNS.COMPANY'),
    sortable: true,
    sortKey: 'name',
  },
  {
    key: 'domain',
    label: t('COMPANIES.TABLE.COLUMNS.DOMAIN'),
    sortable: true,
    sortKey: 'domain',
  },
  {
    key: 'contactsCount',
    label: t('COMPANIES.TABLE.COLUMNS.CONTACTS'),
    sortable: true,
    sortKey: 'contacts_count',
    numeric: true,
    align: 'end',
  },
  ...(hasDealsField.value
    ? [
        {
          key: 'dealsCount',
          label: t('COMPANIES.TABLE.COLUMNS.DEALS'),
          numeric: true,
          align: 'end',
        },
      ]
    : []),
  {
    key: 'lastActivityAt',
    label: t('COMPANIES.TABLE.COLUMNS.ACTIVITY'),
    sortable: true,
    sortKey: 'last_activity_at',
    numeric: true,
    align: 'end',
  },
]);

const displayName = company => company?.name || t('COMPANIES.UNNAMED');

const normalizeDomainHref = domain => {
  const trimmed = String(domain || '').trim();
  if (!trimmed) return '';
  return /^https?:\/\//i.test(trimmed) ? trimmed : `https://${trimmed}`;
};

const formattedActivity = company =>
  company?.lastActivityAt ? dynamicTime(company.lastActivityAt) : '';

const handleRowClick = ({ row }) => {
  emit('selectCompany', row);
};

const handleToggleSelect = ({ id, checked }) => {
  emit('toggleCompany', { id, value: checked });
};

const handleToggleSelectAll = checked => {
  emit('toggleAll', checked);
};

const handleSort = payload => {
  emit('sort', payload);
};
</script>

<template>
  <DsTable
    variant="workspace"
    :columns="columns"
    :rows="companies"
    :selected-ids="selectedCompanyIds"
    :active-row-key="activeCompanyId"
    :sort-key="activeSort"
    :sort-order="activeOrdering"
    :loading="isLoading"
    :show-empty-state="false"
    selectable
    clickable-rows
    :caption="t('COMPANIES.HEADER')"
    @row-click="handleRowClick"
    @toggle-select="handleToggleSelect"
    @toggle-select-all="handleToggleSelectAll"
    @sort="handleSort"
  >
    <template #cell-name="{ row }">
      <div class="flex min-w-0 max-w-[20rem] items-center gap-2.5">
        <Avatar
          :name="displayName(row)"
          :src="row.avatarUrl || ''"
          :size="28"
          hide-offline-status
          class="shrink-0"
        />
        <button
          type="button"
          data-test-id="company-name-button"
          :data-company-row-trigger="row.id"
          class="min-w-0 truncate p-0 text-start text-heading-3 text-n-slate-12 transition-colors hover:text-n-blue-11 focus-visible:outline-none focus-visible:underline"
          @click.stop="emit('selectCompany', row)"
        >
          {{ displayName(row) }}
        </button>
      </div>
    </template>

    <template #cell-domain="{ row }">
      <a
        v-if="row.domain"
        :href="normalizeDomainHref(row.domain)"
        target="_blank"
        rel="noopener noreferrer"
        data-test-id="company-domain-link"
        class="inline-flex max-w-[16rem] items-center gap-1.5 text-body-main text-n-slate-11 transition-colors hover:text-n-blue-11"
        @click.stop
      >
        <span
          class="i-lucide-globe size-3.5 shrink-0 text-n-slate-10"
          aria-hidden="true"
        />
        <span class="truncate">{{ row.domain }}</span>
      </a>
      <span v-else class="text-n-slate-11">—</span>
    </template>

    <template #cell-contactsCount="{ row }">
      <span class="text-body-main tabular-nums text-n-slate-12">
        {{ Number(row.contactsCount || 0) }}
      </span>
    </template>

    <template #cell-dealsCount="{ row }">
      <span
        v-if="dealsValueFor(row) !== null"
        class="text-body-main tabular-nums text-n-slate-12"
      >
        {{ dealsValueFor(row) }}
      </span>
      <span v-else class="text-n-slate-11">—</span>
    </template>

    <template #cell-lastActivityAt="{ row }">
      <span
        v-if="formattedActivity(row)"
        class="text-label-small tabular-nums text-n-slate-11"
      >
        {{ formattedActivity(row) }}
      </span>
      <span v-else class="text-n-slate-11">—</span>
    </template>
  </DsTable>
</template>

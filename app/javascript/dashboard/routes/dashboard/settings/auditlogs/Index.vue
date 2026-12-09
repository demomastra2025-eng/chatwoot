<script setup>
import { computed, nextTick, onMounted, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import { useRoute, useRouter } from 'vue-router';
import { useDebounceFn } from '@vueuse/core';
import { OnClickOutside } from '@vueuse/components';
import { useAlert } from 'dashboard/composables';
import { messageTimestamp } from 'shared/helpers/timeHelper';
import { useStoreGetters, useStore } from 'dashboard/composables/store';
import Button from 'dashboard/components-next/button/Button.vue';
import ComboBox from 'dashboard/components-next/combobox/ComboBox.vue';
import Icon from 'dashboard/components-next/icon/Icon.vue';
import Input from 'dashboard/components-next/input/Input.vue';
import DsPageHeader from 'dashboard/components-next/ds/DsPageHeader.vue';
import DsTable from 'dashboard/components-next/ds/DsTable.vue';
import PaginationFooter from 'dashboard/components-next/pagination/PaginationFooter.vue';
import {
  generateTranslationPayload,
  generateLogActionKey,
  getAuditLogChannelTypeSuffix,
} from 'dashboard/helper/auditlogHelper';

const ACTION_TYPES = ['create', 'update', 'destroy', 'sign_in', 'sign_out'];
const ENTITY_TYPES = [
  'Account',
  'AccountUser',
  'AutomationRule',
  'Conversation',
  'Inbox',
  'InboxMember',
  'Macro',
  'Team',
  'TeamMember',
  'User',
  'Webhook',
];

const getters = useStoreGetters();
const store = useStore();
const router = useRouter();
const route = useRoute();
const { t } = useI18n();

const records = computed(() => getters['auditlogs/getAuditLogs'].value);
const uiFlags = computed(() => getters['auditlogs/getUIFlags'].value);
const meta = computed(() => getters['auditlogs/getMeta'].value);
const agentList = computed(() => getters['agents/getAgents'].value);
const globalConfig = computed(() => getters['globalConfig/get'].value);

const searchQuery = ref(String(route.query.q || ''));
const selectedActionType = ref(String(route.query.action_type || ''));
const selectedEntityType = ref(String(route.query.auditable_type || ''));
const dateFrom = ref(String(route.query.from || ''));
const dateTo = ref(String(route.query.to || ''));
const isDatePopoverOpen = ref(false);

const routerPage = computed(() => {
  const parsed = Number(route.query.page ?? 1);
  return Number.isInteger(parsed) && parsed > 0 ? parsed : 1;
});

const hasDateFilter = computed(() => Boolean(dateFrom.value || dateTo.value));

const hasActiveFilters = computed(() =>
  Boolean(
    searchQuery.value.trim() ||
      selectedActionType.value ||
      selectedEntityType.value ||
      hasDateFilter.value
  )
);

const formatShortDate = value => {
  const parts = String(value || '').split('-');
  if (parts.length !== 3) return value;
  return `${parts[2]}.${parts[1]}`;
};

const dateRangeLabel = computed(() => {
  if (dateFrom.value && dateTo.value) {
    return `${formatShortDate(dateFrom.value)} - ${formatShortDate(dateTo.value)}`;
  }
  if (dateFrom.value) {
    return formatShortDate(dateFrom.value);
  }
  if (dateTo.value) {
    return formatShortDate(dateTo.value);
  }
  return t('AUDIT_LOGS.FILTERS.PERIOD');
});

const actionOptions = computed(() => [
  { value: '', label: t('AUDIT_LOGS.FILTERS.ALL_ACTIONS') },
  ...ACTION_TYPES.map(action => ({
    value: action,
    // eslint-disable-next-line @intlify/vue-i18n/no-dynamic-keys
    label: t(`AUDIT_LOGS.FILTERS.ACTIONS.${action}`),
  })),
]);

const entityOptions = computed(() => [
  { value: '', label: t('AUDIT_LOGS.FILTERS.ALL_ENTITIES') },
  ...ENTITY_TYPES.map(entity => ({
    value: entity,
    // eslint-disable-next-line @intlify/vue-i18n/no-dynamic-keys
    label: t(`AUDIT_LOGS.FILTERS.ENTITIES.${entity}`),
  })),
]);

const currentFilterParams = (page = routerPage.value) => ({
  page,
  q: searchQuery.value.trim() || undefined,
  from: dateFrom.value || undefined,
  to: dateTo.value || undefined,
  actionType: selectedActionType.value || undefined,
  auditableType: selectedEntityType.value || undefined,
});

const fetchAuditLogs = async (page = routerPage.value) => {
  try {
    await store.dispatch('auditlogs/fetch', currentFilterParams(page));
  } catch (error) {
    const errorMessage = error?.message || t('AUDIT_LOGS.API.ERROR_MESSAGE');
    useAlert(errorMessage);
  }
};

const normalizeQuery = query => {
  const normalized = {};
  const parsedPage = Number(query?.page ?? 1);
  if (Number.isInteger(parsedPage) && parsedPage > 1) {
    normalized.page = String(parsedPage);
  }
  const q = String(query?.q || '').trim();
  if (q) normalized.q = q;
  const actionType = String(query?.action_type || '');
  if (actionType) normalized.action_type = actionType;
  const auditableType = String(query?.auditable_type || '');
  if (auditableType) normalized.auditable_type = auditableType;
  const from = String(query?.from || '');
  if (from) normalized.from = from;
  const to = String(query?.to || '');
  if (to) normalized.to = to;
  return normalized;
};

const serializeQuery = query =>
  JSON.stringify([
    query.page || '',
    query.q || '',
    query.action_type || '',
    query.auditable_type || '',
    query.from || '',
    query.to || '',
  ]);

let lastSyncedQueryKey = serializeQuery(normalizeQuery(route.query));
let isApplyingRouteQuery = false;

const syncQueryAndFetch = (page = 1) => {
  const query = normalizeQuery({
    page,
    q: searchQuery.value,
    action_type: selectedActionType.value,
    auditable_type: selectedEntityType.value,
    from: dateFrom.value,
    to: dateTo.value,
  });

  lastSyncedQueryKey = serializeQuery(query);
  router.replace({ name: 'auditlogs_list', query });
  fetchAuditLogs(page);
};

const debouncedSearch = useDebounceFn(() => {
  syncQueryAndFetch(1);
}, 300);

const onSearchInput = value => {
  searchQuery.value = value;
  debouncedSearch();
};

const clearDateRange = () => {
  dateFrom.value = '';
  dateTo.value = '';
  isDatePopoverOpen.value = false;
};

const resetFilters = () => {
  const hasWatchedFilter = Boolean(
    selectedActionType.value ||
      selectedEntityType.value ||
      dateFrom.value ||
      dateTo.value
  );
  searchQuery.value = '';
  selectedActionType.value = '';
  selectedEntityType.value = '';
  dateFrom.value = '';
  dateTo.value = '';
  isDatePopoverOpen.value = false;
  if (!hasWatchedFilter) {
    syncQueryAndFetch(1);
  }
};

const generateLogText = auditLogItem => {
  const payload = generateTranslationPayload(auditLogItem, agentList.value);
  const translationKey = generateLogActionKey(auditLogItem);
  if (!translationKey) {
    return [
      auditLogItem.auditable_type,
      auditLogItem.action,
      `#${auditLogItem.auditable_id}`,
    ]
      .filter(Boolean)
      .join(' ');
  }

  const joinIfArray = value => {
    return Array.isArray(value) ? value.join(', ') : value;
  };

  const mergedPayload = {
    ...payload,
    attributes: joinIfArray(payload.attributes),
    values: joinIfArray(payload.values),
    channelTypeSuffix: getAuditLogChannelTypeSuffix(
      auditLogItem,
      t,
      globalConfig.value
    ),
  };
  // eslint-disable-next-line @intlify/vue-i18n/no-dynamic-keys
  return t(translationKey, mergedPayload);
};

const onPageChange = page => {
  syncQueryAndFetch(page);
};

onMounted(() => {
  store.dispatch('agents/get');
  fetchAuditLogs(routerPage.value);
});

watch([selectedActionType, selectedEntityType, dateFrom, dateTo], () => {
  if (isApplyingRouteQuery) return;
  syncQueryAndFetch(1);
});

watch(
  () => serializeQuery(normalizeQuery(route.query)),
  incomingKey => {
    if (route.name && route.name !== 'auditlogs_list') return;
    if (incomingKey === lastSyncedQueryKey) return;

    const normalized = normalizeQuery(route.query);
    lastSyncedQueryKey = incomingKey;
    isApplyingRouteQuery = true;
    searchQuery.value = normalized.q || '';
    selectedActionType.value = normalized.action_type || '';
    selectedEntityType.value = normalized.auditable_type || '';
    dateFrom.value = normalized.from || '';
    dateTo.value = normalized.to || '';
    nextTick(() => {
      isApplyingRouteQuery = false;
    });
    fetchAuditLogs(Number(normalized.page || 1));
  }
);

const tableColumns = computed(() => [
  {
    key: 'activity',
    label: t('AUDIT_LOGS.LIST.TABLE_HEADER.ACTIVITY'),
    headerClass: 'w-[60%]',
  },
  {
    key: 'created_at',
    label: t('AUDIT_LOGS.LIST.TABLE_HEADER.TIME'),
    headerClass: 'w-[24%]',
  },
  {
    key: 'remote_address',
    label: t('AUDIT_LOGS.LIST.TABLE_HEADER.IP_ADDRESS'),
    headerClass: 'w-[16%]',
  },
]);
</script>

<template>
  <section class="flex h-full w-full flex-col overflow-hidden bg-n-surface-1">
    <DsPageHeader
      :title="$t('AUDIT_LOGS.HEADER')"
      content-class="lg:flex-nowrap"
      title-class="min-w-0 lg:flex-none lg:shrink-0"
      actions-class="w-full lg:w-auto lg:flex-nowrap"
    >
      <template #actions>
        <div
          class="flex w-full min-w-0 flex-wrap items-center gap-2 lg:w-auto lg:flex-nowrap"
          data-test="audit-logs-filters"
        >
          <Input
            :model-value="searchQuery"
            type="search"
            size="sm"
            :placeholder="$t('AUDIT_LOGS.SEARCH_PLACEHOLDER')"
            :custom-input-class="[
              '!h-8 bg-n-solid-1 ltr:!pl-3 ltr:!pr-8 !py-1 rtl:!pr-3 rtl:!pl-8',
            ]"
            class="w-full min-w-0 sm:w-44 lg:w-44 xl:w-52 shrink-0"
            data-test="audit-logs-search"
            @input="onSearchInput($event.target.value)"
          >
            <template #suffix>
              <Icon
                icon="i-lucide-search"
                class="pointer-events-none absolute top-1/2 size-4 -translate-y-1/2 text-n-slate-10 dark:text-n-slate-11 ltr:right-2 rtl:left-2"
              />
            </template>
          </Input>

          <div
            class="w-[calc(50%-0.25rem)] min-w-0 shrink-0 sm:w-36 lg:w-36 xl:w-40"
          >
            <ComboBox
              v-model="selectedEntityType"
              :options="entityOptions"
              size="sm"
              :placeholder="$t('AUDIT_LOGS.FILTERS.ALL_ENTITIES')"
              data-test="audit-logs-entity-filter"
            />
          </div>

          <div
            class="w-[calc(50%-0.25rem)] min-w-0 shrink-0 sm:w-36 lg:w-32 xl:w-36"
          >
            <ComboBox
              v-model="selectedActionType"
              :options="actionOptions"
              size="sm"
              :placeholder="$t('AUDIT_LOGS.FILTERS.ALL_ACTIONS')"
              data-test="audit-logs-action-filter"
            />
          </div>

          <OnClickOutside
            class="relative shrink-0"
            @trigger="isDatePopoverOpen = false"
          >
            <button
              type="button"
              data-test="audit-logs-date-trigger"
              :aria-expanded="isDatePopoverOpen"
              :aria-label="$t('AUDIT_LOGS.FILTERS.PERIOD')"
              class="inline-flex h-8 items-center gap-1.5 whitespace-nowrap rounded-lg border px-2.5 text-sm font-normal transition-colors focus-visible:outline focus-visible:outline-2 focus-visible:outline-n-brand"
              :class="
                hasDateFilter
                  ? 'border-n-brand bg-n-solid-1 text-n-slate-12'
                  : 'border-n-weak bg-n-solid-1 text-n-slate-11 hover:border-n-slate-6 hover:text-n-slate-12'
              "
              @click="isDatePopoverOpen = !isDatePopoverOpen"
              @keydown.esc.stop="isDatePopoverOpen = false"
            >
              <Icon
                icon="i-lucide-calendar"
                class="size-3.5 shrink-0 text-n-slate-10"
              />
              <span class="tabular-nums">{{ dateRangeLabel }}</span>
              <Icon
                icon="i-lucide-chevron-down"
                class="size-3.5 shrink-0 text-n-slate-10 transition-transform duration-150"
                :class="{ 'rotate-180': isDatePopoverOpen }"
              />
            </button>

            <div
              v-if="isDatePopoverOpen"
              data-test="audit-logs-date-popover"
              class="absolute top-full z-30 mt-1.5 w-64 max-w-[calc(100vw-2rem)] rounded-xl border border-n-weak bg-n-solid-2 p-3 shadow-md ltr:right-0 rtl:left-0"
              @keydown.esc.stop="isDatePopoverOpen = false"
            >
              <div class="flex flex-col gap-2.5">
                <label class="flex flex-col gap-1">
                  <span class="text-xs font-medium text-n-slate-11">
                    {{ $t('AUDIT_LOGS.FILTERS.DATE_FROM') }}
                  </span>
                  <input
                    v-model="dateFrom"
                    type="date"
                    data-test="audit-logs-date-from"
                    :aria-label="$t('AUDIT_LOGS.FILTERS.DATE_FROM')"
                    class="h-9 w-full rounded-lg border border-n-weak bg-n-solid-1 px-2.5 text-xs tabular-nums text-n-slate-12 focus:border-n-brand focus:outline-none"
                  />
                </label>

                <label class="flex flex-col gap-1">
                  <span class="text-xs font-medium text-n-slate-11">
                    {{ $t('AUDIT_LOGS.FILTERS.DATE_TO') }}
                  </span>
                  <input
                    v-model="dateTo"
                    type="date"
                    data-test="audit-logs-date-to"
                    :aria-label="$t('AUDIT_LOGS.FILTERS.DATE_TO')"
                    class="h-9 w-full rounded-lg border border-n-weak bg-n-solid-1 px-2.5 text-xs tabular-nums text-n-slate-12 focus:border-n-brand focus:outline-none"
                  />
                </label>

                <div
                  v-if="hasDateFilter"
                  class="flex justify-end border-t border-n-weak pt-2"
                >
                  <Button
                    variant="ghost"
                    color="slate"
                    size="xs"
                    icon="i-lucide-x"
                    data-test="audit-logs-date-clear"
                    :label="$t('AUDIT_LOGS.FILTERS.CLEAR_PERIOD')"
                    @click="clearDateRange"
                  />
                </div>
              </div>
            </div>
          </OnClickOutside>

          <Button
            v-if="hasActiveFilters"
            variant="ghost"
            color="slate"
            size="sm"
            icon="i-lucide-x"
            class="shrink-0"
            data-test="audit-logs-reset-filters"
            :aria-label="$t('AUDIT_LOGS.FILTERS.RESET')"
            :title="$t('AUDIT_LOGS.FILTERS.RESET')"
            @click="resetFilters"
          />
        </div>
      </template>
    </DsPageHeader>

    <div class="relative flex min-h-0 flex-1 overflow-hidden">
      <div class="flex min-w-0 flex-1 flex-col overflow-hidden">
        <main class="min-h-0 flex-1 overflow-auto bg-n-surface-1">
          <div class="w-full">
            <DsTable
              variant="workspace"
              :columns="tableColumns"
              :rows="records"
              row-key="id"
              :loading="uiFlags.fetchingList"
              :loading-text="$t('AUDIT_LOGS.LOADING')"
              :empty-text="
                hasActiveFilters
                  ? $t('AUDIT_LOGS.SEARCH_404')
                  : $t('AUDIT_LOGS.LIST.404')
              "
            >
              <template #cell-activity="{ row }">
                <span class="text-body-main text-n-slate-12">
                  {{ generateLogText(row) }}
                </span>
              </template>

              <template #cell-created_at="{ row }">
                <span
                  class="whitespace-nowrap text-body-main tabular-nums text-n-slate-11"
                >
                  {{ messageTimestamp(row.created_at, 'MMM dd, yyyy hh:mm a') }}
                </span>
              </template>

              <template #cell-remote_address="{ row }">
                <span class="font-mono text-xs tabular-nums text-n-slate-11">
                  {{ row.remote_address || '-' }}
                </span>
              </template>
            </DsTable>
          </div>
        </main>

        <footer v-if="meta.totalEntries > 0" class="shrink-0">
          <PaginationFooter
            compact
            :current-page="Number(meta.currentPage)"
            :total-items="Number(meta.totalEntries)"
            :items-per-page="Number(meta.perPage)"
            class="w-full"
            @update:current-page="onPageChange"
          />
        </footer>
      </div>
    </div>
  </section>
</template>

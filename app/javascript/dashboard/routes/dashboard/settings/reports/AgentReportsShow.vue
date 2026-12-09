<script setup>
import { computed, onBeforeUnmount, onMounted, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import { useRoute, useRouter } from 'vue-router';

import ReportsAPI from 'dashboard/api/reports';
import { useMapGetter, useStore } from 'dashboard/composables/store';
import {
  downloadCsvFile,
  generateFileName,
} from 'dashboard/helper/downloadHelper';

import Button from 'dashboard/components-next/button/Button.vue';
import SelectMenu from 'dashboard/components-next/selectmenu/SelectMenu.vue';
import {
  DsCard,
  DsChartFrame,
  DsMeter,
  DsStatGroup,
  DsState,
  DsStatusDot,
  DsTable,
} from 'dashboard/components-next/ds';

import ReportPeriodToolbar from './components/ReportPeriodToolbar.vue';
import ReportTableSkeleton from './components/ReportTableSkeleton.vue';
import {
  computeReportPeriods,
  formatComparisonWindow,
  formatCurrencyKzt,
  formatDurationCompact,
  formatNumber,
  formatPercent,
  resolveAccountTimezone,
  resolveLocaleCode,
  safePercent,
} from './helpers/reportV2Helper';

const { t, locale } = useI18n();
const route = useRoute();
const router = useRouter();
const store = useStore();

const agents = useMapGetter('agents/getAgents');
const inboxes = useMapGetter('inboxes/getInboxes');
const isFeatureEnabledonAccount = useMapGetter(
  'accounts/isFeatureEnabledonAccount'
);
const getAccount = useMapGetter('accounts/getAccount');

const accountId = computed(() => String(route?.params?.accountId || ''));
const numericAccountId = computed(() => Number(accountId.value) || 0);
const currentAccount = computed(() =>
  typeof getAccount.value === 'function'
    ? getAccount.value(numericAccountId.value)
    : null
);
const accountTimeZone = computed(() =>
  resolveAccountTimezone(currentAccount.value)
);
const agentId = computed(() => String(route?.params?.id || ''));
const localeCode = computed(() => resolveLocaleCode(locale.value));

const hasScheduling = computed(() =>
  Boolean(
    isFeatureEnabledonAccount.value?.(numericAccountId.value, 'scheduling')
  )
);
const hasCrmDeals = computed(() =>
  Boolean(
    isFeatureEnabledonAccount.value?.(numericAccountId.value, 'crm_deals')
  )
);

const preset = ref('30d');
const customFrom = ref('');
const customTo = ref('');
const selectedInboxId = ref('all');

const isLoading = ref(false);
const hasLoadedOnce = ref(false);
const hasError = ref(false);
let requestGeneration = 0;

const teamData = ref({});
const convSeriesRaw = ref([]);
const resSeriesRaw = ref([]);

const periods = computed(() =>
  computeReportPeriods({
    preset: preset.value,
    customFrom: customFrom.value,
    customTo: customTo.value,
    timeZone: accountTimeZone.value,
  })
);

const comparisonText = computed(() => {
  const windowLabel = formatComparisonWindow(
    periods.value.prevStartDate,
    periods.value.prevEndDate,
    localeCode.value,
    accountTimeZone.value
  );
  return windowLabel
    ? t('REPORTS_V2.COMPARISON_RANGE', { range: windowLabel })
    : '';
});

const teamAgents = computed(() => teamData.value?.agents || []);

const activeAgentRow = computed(() => {
  const numericId = Number(agentId.value);
  return (
    teamAgents.value.find(row => Number(row.user_id ?? row.id) === numericId) ||
    null
  );
});

const storeAgent = computed(() =>
  (agents.value || []).find(a => String(a.id) === agentId.value)
);

const agentTitle = computed(
  () =>
    activeAgentRow.value?.name ||
    storeAgent.value?.name ||
    t('REPORTS_V2.TEAM.SHOW.DEFAULT_TITLE')
);

const agentOptions = computed(() => {
  const map = new Map();
  (agents.value || []).forEach(a => {
    map.set(String(a.id), { value: String(a.id), label: a.name || `#${a.id}` });
  });
  teamAgents.value.forEach(a => {
    const id = String(a.user_id ?? a.id);
    if (!map.has(id)) {
      map.set(id, { value: id, label: a.name || `#${id}` });
    }
  });
  return Array.from(map.values());
});

const onSelectAgent = nextId => {
  if (!nextId || String(nextId) === agentId.value) return;
  router.push({
    name: 'agent_reports_show',
    params: { accountId: accountId.value, id: String(nextId) },
  });
};

const inboxOptions = computed(() => [
  { value: 'all', label: t('REPORTS_V2.FILTERS.ALL_CHANNELS') },
  ...(inboxes.value || []).map(ibx => ({
    value: String(ibx.id),
    label: ibx.name || `#${ibx.id}`,
  })),
]);

const selectedInboxLabel = computed(() => {
  const found = inboxOptions.value.find(o => o.value === selectedInboxId.value);
  return found?.label || t('REPORTS_V2.FILTERS.ALL_CHANNELS');
});

const backRoute = computed(() => ({
  name: 'agent_reports_index',
  params: { accountId: accountId.value },
}));

const isInitialLoading = computed(
  () => isLoading.value && !hasLoadedOnce.value
);

const thresholdSeconds = computed(() =>
  Number(teamData.value?.summary?.call_duration_threshold_seconds || 30)
);

const statItems = computed(() => {
  const row = activeAgentRow.value || {};
  const hasSla =
    row.sla_compliance_percent !== null &&
    row.sla_compliance_percent !== undefined;
  const overdue = Number(row.overdue_count || 0);
  const talkSecs = Number(row.talk_time_seconds || 0);
  const answeredCalls = Number(row.answered_calls_count || 0);
  const targetCalls = Number(row.calls_over_threshold_count || 0);
  const totalCalls = Number(row.calls_total_count || 0);
  const revKzt = Number(row.revenue_kzt || 0);
  const kaspiKzt = Number(row.kaspi_paid_kzt || 0);

  const items = [
    {
      key: 'sla',
      label: t('REPORTS_V2.TEAM.STATS.SLA_COMPLIANCE'),
      value: hasSla
        ? formatPercent(row.sla_compliance_percent, localeCode.value)
        : '—',
      note: t('REPORTS_V2.TEAM.SHOW.ROWS.SLA_RESULT', {
        overdue: formatNumber(overdue, localeCode.value),
      }),
    },
    {
      key: 'talk_time',
      label: t('REPORTS_V2.TEAM.STATS.TALK_TIME'),
      value: talkSecs > 0 ? formatDurationCompact(talkSecs, t) : '—',
      note: t('REPORTS_V2.TEAM.STATS.ANSWERED_CALLS_NOTE', {
        count: formatNumber(answeredCalls, localeCode.value),
      }),
    },
    {
      key: 'calls',
      label: t('REPORTS_V2.TEAM.STATS.TARGET_CALLS', {
        seconds: thresholdSeconds.value,
      }),
      value: formatNumber(targetCalls, localeCode.value),
      note: t('REPORTS_V2.TEAM.STATS.CALLS_TOTAL_NOTE', {
        total: formatNumber(totalCalls, localeCode.value),
      }),
    },
  ];

  if (hasScheduling.value || hasCrmDeals.value || revKzt > 0) {
    items.push({
      key: 'revenue',
      label: t('REPORTS_V2.TEAM.STATS.REVENUE'),
      value: formatCurrencyKzt(revKzt, localeCode.value),
      note: t('REPORTS_V2.TEAM.STATS.KASPI_NOTE', {
        amount: formatCurrencyKzt(kaspiKzt, localeCode.value),
      }),
    });
  } else {
    items.push({
      key: 'overdue',
      label: t('REPORTS_V2.TEAM.STATS.OVERDUE'),
      value: formatNumber(overdue, localeCode.value),
      note: t('REPORTS_V2.TEAM.STATS.OVERDUE_NOTE'),
    });
  }

  return items;
});

const shortDateFormatter = computed(
  () =>
    new Intl.DateTimeFormat(localeCode.value, {
      day: 'numeric',
      month: 'short',
      timeZone: 'UTC',
    })
);

const formatTimestampLabel = ts => {
  const num = Number(ts);
  if (!Number.isFinite(num) || num <= 0) return String(ts || '—');
  return shortDateFormatter.value.format(new Date(num * 1000));
};

const chartConfig = computed(() => {
  const convPoints = Array.isArray(convSeriesRaw.value)
    ? convSeriesRaw.value
    : [];
  const resMap = new Map(
    (Array.isArray(resSeriesRaw.value) ? resSeriesRaw.value : []).map(pt => [
      pt.timestamp,
      Number(pt.value || 0),
    ])
  );
  const labels = convPoints.map(pt => formatTimestampLabel(pt.timestamp));
  const convVals = convPoints.map(pt => Number(pt.value || 0));
  const resVals = convPoints.map(pt => resMap.get(pt.timestamp) || 0);

  return {
    labels,
    series: [
      {
        key: 'conversations',
        label: t('REPORTS_V2.TEAM.SHOW.CONVERSATIONS_SERIES'),
        values: convVals,
      },
    ],
    overlay: resVals.some(v => v > 0)
      ? {
          key: 'resolved',
          label: t('REPORTS_V2.TEAM.SHOW.RESOLVED_SECONDARY'),
          values: resVals,
        }
      : null,
  };
});

const formatChartValue = val => formatNumber(val, localeCode.value);

const detailColumns = computed(() => [
  { key: 'category', label: t('REPORTS_V2.TEAM.SHOW.CATEGORY') },
  { key: 'result', label: t('REPORTS_V2.TEAM.SHOW.RESULT') },
  { key: 'rate', label: t('REPORTS_V2.TEAM.SHOW.RATE'), numeric: true },
  { key: 'status', label: t('REPORTS_V2.TEAM.SHOW.STATUS'), numeric: true },
]);

const detailRows = computed(() => {
  const row = activeAgentRow.value;
  if (!row) return [];

  const detail = row.detail || {};
  const sla = detail.sla || {};
  const calls = detail.calls || {};
  const clinic = detail.clinic || {};
  const crm = detail.crm || {};
  const payments = detail.payments || {};

  const slaPct = sla.compliance_percent ?? row.sla_compliance_percent ?? null;
  const overdue = Number(sla.overdue_count ?? row.overdue_count ?? 0);

  const callsTotal = Number(calls.total_count ?? row.calls_total_count ?? 0);
  const callsOver = Number(
    calls.over_threshold_count ?? row.calls_over_threshold_count ?? 0
  );
  const callsRate = safePercent(callsOver, callsTotal);

  const list = [
    {
      id: 'sla',
      category: t('REPORTS_V2.TEAM.SHOW.ROWS.SLA'),
      result: t('REPORTS_V2.TEAM.SHOW.ROWS.SLA_RESULT', {
        overdue: formatNumber(overdue, localeCode.value),
      }),
      hasMeter: slaPct !== null && slaPct !== undefined,
      ratePercent: Number(slaPct || 0),
      rate:
        slaPct !== null && slaPct !== undefined
          ? formatPercent(slaPct, localeCode.value)
          : '—',
      statusTone: overdue > 0 ? 'bad' : 'good',
      status:
        overdue > 0
          ? t('REPORTS_V2.TEAM.SHOW.ROWS.STATUS_WARN')
          : t('REPORTS_V2.TEAM.SHOW.ROWS.STATUS_GOOD'),
    },
    {
      id: 'calls',
      category: t('REPORTS_V2.TEAM.SHOW.ROWS.CALLS', {
        seconds: thresholdSeconds.value,
      }),
      result: t('REPORTS_V2.TEAM.SHOW.ROWS.CALLS_RESULT', {
        over: formatNumber(callsOver, localeCode.value),
        total: formatNumber(callsTotal, localeCode.value),
        inbound: formatNumber(
          calls.inbound_over_threshold_count || 0,
          localeCode.value
        ),
        outbound: formatNumber(
          calls.outbound_over_threshold_count || 0,
          localeCode.value
        ),
      }),
      hasMeter: callsTotal > 0,
      ratePercent: callsRate,
      rate: callsTotal > 0 ? formatPercent(callsRate, localeCode.value) : '—',
      statusTone: 'good',
      status: t('REPORTS_V2.TEAM.SHOW.ROWS.STATUS_GOOD'),
    },
  ];

  const bookings = Number(clinic.bookings_count ?? row.bookings_count ?? 0);
  const visits = Number(clinic.visits_count ?? row.visits_count ?? 0);
  const noShows = Number(clinic.no_show_count || 0);
  if (hasScheduling.value || bookings > 0) {
    const visitPct = safePercent(visits, bookings);
    list.push({
      id: 'clinic',
      category: t('REPORTS_V2.TEAM.SHOW.ROWS.CLINIC'),
      result: t('REPORTS_V2.TEAM.SHOW.ROWS.CLINIC_RESULT', {
        visits: formatNumber(visits, localeCode.value),
        bookings: formatNumber(bookings, localeCode.value),
        noShows: formatNumber(noShows, localeCode.value),
      }),
      hasMeter: bookings > 0,
      ratePercent: visitPct,
      rate: bookings > 0 ? formatPercent(visitPct, localeCode.value) : '—',
      statusTone: noShows > 0 ? 'warn' : 'good',
      status:
        noShows > 0
          ? t('REPORTS_V2.TEAM.SHOW.ROWS.STATUS_WARN')
          : t('REPORTS_V2.TEAM.SHOW.ROWS.STATUS_GOOD'),
    });
  }

  const dealsTotal = Number(crm.deals_count ?? row.deals_count ?? 0);
  const dealsWon = Number(crm.won_count ?? row.won_deals_count ?? 0);
  const dealsLost = Number(crm.lost_count ?? row.lost_deals_count ?? 0);
  if (hasCrmDeals.value || dealsTotal > 0) {
    const winPct = Number(
      row.win_rate_percent ?? safePercent(dealsWon, dealsWon + dealsLost)
    );
    list.push({
      id: 'crm',
      category: t('REPORTS_V2.TEAM.SHOW.ROWS.CRM'),
      result: t('REPORTS_V2.TEAM.SHOW.ROWS.CRM_RESULT', {
        won: formatNumber(dealsWon, localeCode.value),
        total: formatNumber(dealsTotal, localeCode.value),
        lost: formatNumber(dealsLost, localeCode.value),
      }),
      hasMeter: dealsTotal > 0,
      ratePercent: winPct,
      rate: dealsTotal > 0 ? formatPercent(winPct, localeCode.value) : '—',
      statusTone: dealsLost > dealsWon ? 'warn' : 'good',
      status:
        dealsLost > dealsWon
          ? t('REPORTS_V2.TEAM.SHOW.ROWS.STATUS_WARN')
          : t('REPORTS_V2.TEAM.SHOW.ROWS.STATUS_GOOD'),
    });
  }

  const revKzt = Number(payments.revenue_kzt ?? row.revenue_kzt ?? 0);
  const kaspiKzt = Number(payments.kaspi_paid_kzt ?? row.kaspi_paid_kzt ?? 0);
  const lostKzt = Number(
    payments.lost_revenue_kzt ?? row.lost_revenue_kzt ?? 0
  );
  if (hasScheduling.value || hasCrmDeals.value || revKzt > 0 || lostKzt > 0) {
    const kaspiShare = safePercent(kaspiKzt, revKzt);
    list.push({
      id: 'payments',
      category: t('REPORTS_V2.TEAM.SHOW.ROWS.PAYMENTS'),
      result: t('REPORTS_V2.TEAM.SHOW.ROWS.PAYMENTS_RESULT', {
        revenue: formatCurrencyKzt(revKzt, localeCode.value),
        kaspi: formatCurrencyKzt(kaspiKzt, localeCode.value),
      }),
      hasMeter: revKzt > 0,
      ratePercent: Math.min(100, kaspiShare),
      rate: revKzt > 0 ? formatPercent(kaspiShare, localeCode.value) : '—',
      statusTone: lostKzt > 0 ? 'warn' : 'good',
      status:
        lostKzt > 0
          ? t('REPORTS_V2.TEAM.SHOW.ROWS.STATUS_LOSS', {
              amount: formatCurrencyKzt(lostKzt, localeCode.value),
            })
          : t('REPORTS_V2.TEAM.SHOW.ROWS.STATUS_GOOD'),
    });
  }

  return list;
});

const exportAgentCsv = () => {
  const cols = detailColumns.value;
  const escapeCsv = val => `"${String(val ?? '').replace(/"/g, '""')}"`;
  const lines = [
    cols.map(c => escapeCsv(c.label)).join(','),
    ...detailRows.value.map(row =>
      cols.map(c => escapeCsv(row[c.key])).join(',')
    ),
  ];
  downloadCsvFile(
    generateFileName({
      type: `agent-${agentId.value || 'detail'}`,
      to: periods.value.until,
    }),
    `\uFEFF${lines.join('\n')}`
  );
};

const fetchAgentData = async () => {
  requestGeneration += 1;
  const reqId = requestGeneration;
  const expectedAccount = accountId.value;
  isLoading.value = true;
  hasError.value = false;

  const { fromDate, toDate, since, untilExclusive, groupBy } = periods.value;
  const inboxParam =
    selectedInboxId.value !== 'all' ? selectedInboxId.value : undefined;
  const currentAgentId = agentId.value;
  const tzParam = accountTimeZone.value || undefined;

  try {
    const [e2eRes, convRes, resRes] = await Promise.allSettled([
      Promise.resolve().then(() =>
        ReportsAPI.getEndToEnd?.({
          from_date: fromDate,
          to_date: toDate,
          ...(inboxParam ? { inbox_id: inboxParam } : {}),
        })
      ),
      Promise.resolve().then(() =>
        ReportsAPI.getReports?.({
          metric: 'conversations_count',
          from: since,
          to: untilExclusive,
          type: 'agent',
          id: currentAgentId,
          ...(inboxParam ? { inboxId: inboxParam } : {}),
          groupBy,
          businessHours: false,
          timezone: tzParam,
        })
      ),
      Promise.resolve().then(() =>
        ReportsAPI.getReports?.({
          metric: 'resolutions_count',
          from: since,
          to: untilExclusive,
          type: 'agent',
          id: currentAgentId,
          ...(inboxParam ? { inboxId: inboxParam } : {}),
          groupBy,
          businessHours: false,
          timezone: tzParam,
        })
      ),
    ]);

    if (reqId !== requestGeneration || accountId.value !== expectedAccount) {
      return;
    }

    if (e2eRes.status === 'rejected' && convRes.status === 'rejected') {
      teamData.value = {};
      convSeriesRaw.value = [];
      resSeriesRaw.value = [];
      hasError.value = true;
      return;
    }

    teamData.value =
      e2eRes.status === 'fulfilled'
        ? e2eRes.value?.data?.team_end_to_end || {}
        : {};
    convSeriesRaw.value =
      convRes.status === 'fulfilled' && Array.isArray(convRes.value?.data)
        ? convRes.value.data
        : [];
    resSeriesRaw.value =
      resRes.status === 'fulfilled' && Array.isArray(resRes.value?.data)
        ? resRes.value.data
        : [];
    hasLoadedOnce.value = true;
  } catch {
    if (reqId === requestGeneration && accountId.value === expectedAccount) {
      hasError.value = true;
    }
  } finally {
    if (reqId === requestGeneration && accountId.value === expectedAccount) {
      isLoading.value = false;
    }
  }
};

watch(
  [preset, customFrom, customTo, selectedInboxId, agentId, accountId],
  () => {
    fetchAgentData();
  }
);

onMounted(() => {
  store.dispatch('agents/get');
  store.dispatch('inboxes/get');
  fetchAgentData();
});

onBeforeUnmount(() => {
  requestGeneration += 1;
});
</script>

<template>
  <div
    class="flex min-w-0 flex-col gap-5 pb-8"
    data-test-id="reports-agent-show-v2"
  >
    <ReportPeriodToolbar
      v-model:preset="preset"
      v-model:from-date="customFrom"
      v-model:to-date="customTo"
      :title="agentTitle"
    >
      <template #back>
        <router-link
          :to="backRoute"
          class="inline-flex shrink-0 items-center gap-1.5 rounded-lg border border-n-weak bg-n-solid-2 px-2.5 py-1 text-xs font-medium text-n-slate-11 transition-colors hover:bg-n-alpha-2 hover:text-n-slate-12"
          data-test-id="team-back-link"
        >
          <span
            class="i-lucide-arrow-left size-3.5 shrink-0"
            aria-hidden="true"
          />
          <span>{{ t('REPORTS_V2.TEAM.BACK_TO_TEAM') }}</span>
        </router-link>
      </template>
      <template #filters>
        <SelectMenu
          v-if="agentOptions.length > 1"
          :model-value="agentId"
          :options="agentOptions"
          :label="agentTitle"
          variant="outline"
          size="sm"
          sub-menu-position="bottom"
          sub-menu-align="start"
          data-test-id="agent-show-switcher"
          @update:model-value="onSelectAgent"
        />
        <SelectMenu
          v-if="(inboxes || []).length > 1"
          v-model="selectedInboxId"
          :options="inboxOptions"
          :label="selectedInboxLabel"
          variant="outline"
          size="sm"
          sub-menu-position="bottom"
          sub-menu-align="start"
          data-test-id="agent-show-inbox-select"
        />
      </template>

      <template #actions>
        <Button
          variant="outline"
          color="slate"
          size="sm"
          icon="i-lucide-download"
          :label="t('REPORTS_V2.EXPORT_CSV')"
          data-test-id="agent-show-export-button"
          @click="exportAgentCsv"
        />
      </template>
    </ReportPeriodToolbar>

    <DsStatGroup
      variant="cards"
      reserve-space
      :items="statItems"
      class="transition-opacity duration-150"
      :class="{ 'opacity-60': isLoading && hasLoadedOnce }"
    >
      <template #value="{ item }">
        <span
          v-if="isInitialLoading"
          class="inline-block h-[34px] w-24 animate-pulse bg-n-alpha-2 align-middle"
          data-test-id="report-stat-skeleton"
        />
        <template v-else>{{ item.value }}</template>
      </template>
    </DsStatGroup>

    <DsChartFrame
      :title="t('REPORTS_V2.TEAM.SHOW.CHART_TITLE')"
      :subtitle="comparisonText"
      kind="executive-bars"
      :show-table-toggle="false"
      :labels="chartConfig.labels"
      :series="chartConfig.series"
      :overlay="chartConfig.overlay"
      :category-label="t('REPORTS_V2.CONVERSATIONS.TABLE.DATE')"
      :format-value="formatChartValue"
      :loading="isLoading"
      :error="hasError"
      @retry="fetchAgentData"
    />

    <DsCard :padded="false" data-test-id="agent-detail-section">
      <template #header>
        <h2 class="m-0 text-sm font-semibold leading-5 text-n-slate-12">
          {{ t('REPORTS_V2.TEAM.SHOW.DETAIL_TITLE') }}
        </h2>
      </template>

      <ReportTableSkeleton v-if="isInitialLoading" :columns="detailColumns" />
      <DsState
        v-else-if="hasError && !detailRows.length"
        state="error"
        compact
        @retry="fetchAgentData"
      />
      <div
        v-else
        class="min-h-[248px] transition-opacity duration-150"
        :class="{ 'opacity-60': isLoading }"
      >
        <DsTable
          :columns="detailColumns"
          :rows="detailRows"
          row-key="id"
          :caption="t('REPORTS_V2.TEAM.SHOW.DETAIL_TITLE')"
          :empty-text="t('REPORTS_V2.TEAM.TABLE.EMPTY')"
        >
          <template #cell-rate="{ row }">
            <DsMeter
              v-if="row.hasMeter"
              :value="row.ratePercent"
              :label="row.category"
            />
            <span v-else class="text-n-slate-11">{{ row.rate }}</span>
          </template>

          <template #cell-status="{ row }">
            <DsStatusDot :status="row.statusTone" :label="row.status" />
          </template>
        </DsTable>
      </div>
    </DsCard>
  </div>
</template>

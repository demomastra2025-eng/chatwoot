<script setup>
import { computed, onBeforeUnmount, onMounted, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import { useRoute } from 'vue-router';

import ReportsAPI from 'dashboard/api/reports';

import CrmPipelinesAPI from 'dashboard/api/crm/pipelines';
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
  buildCoherentFunnelValues,
  clampPercent,
  computeReportPeriods,
  formatComparisonWindow,
  formatCurrencyKzt,
  formatDeltaBadge,
  formatNumber,
  formatPercent,
  hasNumericField,
  resolveAccountTimezone,
  resolveLocaleCode,
  safePercent,
  toFiniteNumber,
} from './helpers/reportV2Helper';

const { t, locale } = useI18n();
const route = useRoute();
const store = useStore();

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
const selectedPipelineId = ref('all');
const pipelines = ref([]);

const isLoading = ref(true);
const hasLoadedOnce = ref(false);
const hasError = ref(false);
let requestGeneration = 0;

const teamData = ref({});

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

const pipelineOptions = computed(() => [
  { value: 'all', label: t('REPORTS_V2.SALES.ALL_PIPELINES') },
  ...pipelines.value.map(p => ({
    value: String(p.id),
    label: p.name || `#${p.id}`,
  })),
]);

const selectedPipelineLabel = computed(() => {
  const found = pipelineOptions.value.find(
    o => o.value === selectedPipelineId.value
  );
  return found?.label || t('REPORTS_V2.SALES.ALL_PIPELINES');
});

const isInitialLoading = computed(
  () => isLoading.value && !hasLoadedOnce.value
);

const summary = computed(() => {
  const base = teamData.value?.summary || {};
  return {
    sla_compliance_percent: base.sla_compliance_percent ?? null,
    previous_sla_compliance_percent:
      base.previous_sla_compliance_percent ?? null,
    overdue_count: Number(base.overdue_count ?? 0),
    frt_minutes: Number(base.frt_minutes ?? 10),
    nrt_minutes: Number(base.nrt_minutes ?? 15),
    call_duration_threshold_seconds: Number(
      base.call_duration_threshold_seconds || 30
    ),
    calls_total_count: Number(base.calls_total_count || 0),
    calls_over_threshold_count: Number(base.calls_over_threshold_count || 0),
    bookings_count: Number(base.bookings_count || 0),
    visits_count: Number(base.visits_count || 0),
    visit_rate_percent: Number(base.visit_rate_percent || 0),
    deals_count: Number(base.deals_count || 0),
    won_deals_count: Number(base.won_deals_count || 0),
    win_rate_percent: Number(base.win_rate_percent || 0),
    revenue_kzt: Number(base.revenue_kzt || 0),
    kaspi_paid_kzt: Number(base.kaspi_paid_kzt || 0),
  };
});

const agentsRaw = computed(() => teamData.value?.agents || []);

const thresholdSeconds = computed(
  () => summary.value.call_duration_threshold_seconds || 30
);

const showRevenue = computed(
  () =>
    hasScheduling.value ||
    hasCrmDeals.value ||
    summary.value.revenue_kzt > 0 ||
    agentsRaw.value.some(a => Number(a.revenue_kzt || 0) > 0)
);

const statItems = computed(() => {
  const s = summary.value;
  const slaVal =
    s.sla_compliance_percent !== null && s.sla_compliance_percent !== undefined
      ? formatPercent(s.sla_compliance_percent, localeCode.value)
      : '—';
  const slaDelta =
    s.sla_compliance_percent !== null &&
    s.sla_compliance_percent !== undefined &&
    s.previous_sla_compliance_percent !== null &&
    s.previous_sla_compliance_percent !== undefined
      ? formatDeltaBadge(
          s.sla_compliance_percent,
          s.previous_sla_compliance_percent,
          t,
          { isPercentPoint: true, localeCode: localeCode.value }
        )
      : null;
  const slaNote = t('REPORTS_V2.TEAM.STATS.SLA_TARGET_NOTE', {
    frt: Math.round(s.frt_minutes || 10),
    nrt: Math.round(s.nrt_minutes || 15),
  });

  const items = [
    {
      key: 'sla',
      label: t('REPORTS_V2.TEAM.STATS.SLA_COMPLIANCE'),
      value: slaVal,
      delta: slaDelta,
      note: slaNote,
    },
    {
      key: 'overdue',
      label: t('REPORTS_V2.TEAM.STATS.OVERDUE'),
      value: formatNumber(s.overdue_count, localeCode.value),
      note: t('REPORTS_V2.TEAM.STATS.OVERDUE_NOTE'),
    },
    {
      key: 'calls',
      label: t('REPORTS_V2.TEAM.STATS.TARGET_CALLS', {
        seconds: thresholdSeconds.value,
      }),
      value: formatNumber(s.calls_over_threshold_count, localeCode.value),
      note: t('REPORTS_V2.TEAM.STATS.CALLS_TOTAL_NOTE', {
        total: formatNumber(s.calls_total_count, localeCode.value),
      }),
    },
  ];

  if (hasCrmDeals.value) {
    items.push({
      key: 'deals',
      label: t('REPORTS_V2.TEAM.STATS.WON_DEALS'),
      value: formatNumber(s.won_deals_count, localeCode.value),
      note: t('REPORTS_V2.TEAM.STATS.DEALS_NOTE', {
        deals: formatNumber(s.deals_count, localeCode.value),
        rate: formatPercent(s.win_rate_percent, localeCode.value),
      }),
    });
  } else if (hasScheduling.value) {
    items.push({
      key: 'visits',
      label: t('REPORTS_V2.TEAM.STATS.BOOKINGS_VISITS'),
      value: formatNumber(s.visits_count, localeCode.value),
      note: t('REPORTS_V2.TEAM.STATS.BOOKINGS_NOTE', {
        bookings: formatNumber(s.bookings_count, localeCode.value),
        rate: formatPercent(s.visit_rate_percent, localeCode.value),
      }),
    });
  }

  if (showRevenue.value) {
    items.push({
      key: 'revenue',
      label: t('REPORTS_V2.TEAM.STATS.REVENUE'),
      value: formatCurrencyKzt(s.revenue_kzt, localeCode.value),
      note: t('REPORTS_V2.TEAM.STATS.KASPI_NOTE', {
        amount: formatCurrencyKzt(s.kaspi_paid_kzt, localeCode.value),
      }),
    });
  }

  return items;
});

const chartByRevenue = computed(() =>
  agentsRaw.value.some(a => Number(a.revenue_kzt || 0) > 0)
);

const TEAM_TABLE_HEIGHT = 360;
const teamTableViewportStyle = { height: `${TEAM_TABLE_HEIGHT}px` };

const chartConfig = computed(() => {
  const sorted = agentsRaw.value
    .slice()
    .sort((a, b) =>
      chartByRevenue.value
        ? Number(b.revenue_kzt || 0) - Number(a.revenue_kzt || 0)
        : Number(b.calls_over_threshold_count || 0) -
          Number(a.calls_over_threshold_count || 0)
    );

  return {
    title: chartByRevenue.value
      ? t('REPORTS_V2.TEAM.CHART.REVENUE_TITLE')
      : t('REPORTS_V2.TEAM.CHART.CALLS_TITLE'),
    labels: sorted.map(a => a.name || `#${a.id}`),
    series: [
      {
        key: chartByRevenue.value ? 'revenue' : 'calls',
        label: chartByRevenue.value
          ? t('REPORTS_V2.TEAM.CHART.SERIES_REVENUE')
          : t('REPORTS_V2.TEAM.CHART.SERIES_CALLS'),
        values: sorted.map(a =>
          chartByRevenue.value
            ? Number(a.revenue_kzt || 0)
            : Number(a.calls_over_threshold_count || 0)
        ),
      },
    ],
  };
});

const funnelChartConfig = computed(() => {
  const s = summary.value;
  if (hasScheduling.value && (s.bookings_count > 0 || s.visits_count > 0)) {
    const values = buildCoherentFunnelValues([
      s.bookings_count,
      s.visits_count,
    ]);
    return {
      title: t('REPORTS_V2.TEAM.FUNNEL.TITLE_CLINIC'),
      labels: [
        t('REPORTS_V2.TEAM.FUNNEL.BOOKINGS'),
        t('REPORTS_V2.TEAM.FUNNEL.VISITS'),
      ],
      series: [
        {
          key: 'team_funnel',
          label: t('REPORTS_V2.OVERVIEW.FUNNEL.SERIES_LABEL'),
          values,
        },
      ],
      summaryLabel: t('REPORTS_V2.CHART.VISIT_RATE'),
      summaryValue: formatPercent(
        safePercent(values[1], values[0]),
        localeCode.value
      ),
    };
  }

  if (hasCrmDeals.value && (s.deals_count > 0 || s.won_deals_count > 0)) {
    const values = buildCoherentFunnelValues([
      s.deals_count,
      s.won_deals_count,
    ]);
    return {
      title: t('REPORTS_V2.TEAM.FUNNEL.TITLE_CRM'),
      labels: [
        t('REPORTS_V2.TEAM.FUNNEL.DEALS'),
        t('REPORTS_V2.TEAM.FUNNEL.WON_DEALS'),
      ],
      series: [
        {
          key: 'team_funnel',
          label: t('REPORTS_V2.OVERVIEW.FUNNEL.SERIES_LABEL'),
          values,
        },
      ],
      summaryLabel: t('REPORTS_V2.CHART.WIN_RATE'),
      summaryValue: formatPercent(
        safePercent(values[1], values[0]),
        localeCode.value
      ),
    };
  }

  const values = buildCoherentFunnelValues([
    s.calls_total_count,
    s.calls_over_threshold_count,
  ]);
  return {
    title: t('REPORTS_V2.TEAM.FUNNEL.TITLE_CALLS'),
    labels: [
      t('REPORTS_V2.TEAM.FUNNEL.CALLS_TOTAL'),
      t('REPORTS_V2.TEAM.FUNNEL.CALLS_TARGET', {
        seconds: thresholdSeconds.value,
      }),
    ],
    series: [
      {
        key: 'team_funnel',
        label: t('REPORTS_V2.OVERVIEW.FUNNEL.SERIES_LABEL'),
        values,
      },
    ],
    summaryLabel: t('REPORTS_V2.CHART.TARGET_CALL_SHARE'),
    summaryValue: formatPercent(
      safePercent(values[1], values[0]),
      localeCode.value
    ),
  };
});

const formatChartValue = val =>
  chartByRevenue.value
    ? formatCurrencyKzt(val, localeCode.value)
    : formatNumber(val, localeCode.value);

const formatFunnelValue = val => formatNumber(val, localeCode.value);

const tableColumns = computed(() => {
  const cols = [
    { key: 'agent', label: t('REPORTS_V2.TEAM.TABLE.AGENT') },
    { key: 'sla', label: t('REPORTS_V2.TEAM.TABLE.SLA'), numeric: true },
    {
      key: 'overdue',
      label: t('REPORTS_V2.TEAM.TABLE.OVERDUE'),
      numeric: true,
    },
    {
      key: 'calls',
      label: t('REPORTS_V2.TEAM.TABLE.CALLS', {
        seconds: thresholdSeconds.value,
      }),
      numeric: true,
    },
  ];
  if (hasScheduling.value) {
    cols.push({
      key: 'visits',
      label: t('REPORTS_V2.TEAM.TABLE.VISITS'),
      numeric: true,
    });
  }
  if (hasCrmDeals.value) {
    cols.push({
      key: 'deals',
      label: t('REPORTS_V2.TEAM.TABLE.DEALS'),
      numeric: true,
    });
  }
  if (showRevenue.value) {
    cols.push({
      key: 'revenue',
      label: t('REPORTS_V2.TEAM.TABLE.REVENUE'),
      numeric: true,
    });
  }
  return cols;
});

const tableRows = computed(() => {
  const rows = agentsRaw.value.map(agent => {
    const agentId = agent.user_id ?? agent.id;
    const slaPct =
      agent.sla_compliance_percent !== null &&
      agent.sla_compliance_percent !== undefined
        ? toFiniteNumber(agent.sla_compliance_percent)
        : 0;
    const hasSla =
      agent.sla_compliance_percent !== null &&
      agent.sla_compliance_percent !== undefined;
    const overdueCount = toFiniteNumber(agent.overdue_count);
    const callsOverRaw = toFiniteNumber(agent.calls_over_threshold_count);
    const callsTotalRaw = toFiniteNumber(agent.calls_total_count);
    const visitsRaw = toFiniteNumber(agent.visits_count);
    const bookingsRaw = toFiniteNumber(agent.bookings_count);
    const wonDealsRaw = toFiniteNumber(agent.won_deals_count);
    const dealsRaw = toFiniteNumber(agent.deals_count);
    const revenueRaw = toFiniteNumber(agent.revenue_kzt);

    return {
      id: agentId,
      isUnassigned: false,
      agent: agent.name || `#${agentId}`,
      email: agent.email || '',
      agentRoute: {
        name: 'agent_reports_show',
        params: { accountId: accountId.value, id: String(agentId) },
      },
      hasSla,
      slaPercent: slaPct,
      sla: hasSla ? formatPercent(slaPct, localeCode.value) : '—',
      overdueCount,
      overdue:
        overdueCount > 0
          ? t('REPORTS_V2.TEAM.TABLE.STATUS_OVERDUE', {
              count: formatNumber(overdueCount, localeCode.value),
            })
          : t('REPORTS_V2.TEAM.TABLE.STATUS_OK'),
      callsOverRaw,
      callsTotalRaw,
      visitsRaw,
      bookingsRaw,
      wonDealsRaw,
      dealsRaw,
      revenueRaw,
      calls: `${formatNumber(callsOverRaw, localeCode.value)} / ${formatNumber(callsTotalRaw, localeCode.value)}`,
      visits: `${formatNumber(visitsRaw, localeCode.value)} / ${formatNumber(bookingsRaw, localeCode.value)}`,
      deals: `${formatNumber(wonDealsRaw, localeCode.value)} / ${formatNumber(dealsRaw, localeCode.value)}`,
      revenue: formatCurrencyKzt(revenueRaw, localeCode.value),
    };
  });

  // Add explicit unassigned row when account summary includes activity without an active agent
  const s = summary.value;
  const sum = key => rows.reduce((acc, r) => acc + toFiniteNumber(r[key]), 0);
  const unassignedCallsOver = Math.max(
    0,
    toFiniteNumber(s.calls_over_threshold_count) - sum('callsOverRaw')
  );
  const unassignedCallsTotal = Math.max(
    0,
    toFiniteNumber(s.calls_total_count) - sum('callsTotalRaw')
  );
  const unassignedVisits = Math.max(
    0,
    toFiniteNumber(s.visits_count) - sum('visitsRaw')
  );
  const unassignedBookings = Math.max(
    0,
    toFiniteNumber(s.bookings_count) - sum('bookingsRaw')
  );
  const unassignedWonDeals = Math.max(
    0,
    toFiniteNumber(s.won_deals_count) - sum('wonDealsRaw')
  );
  const unassignedDeals = Math.max(
    0,
    toFiniteNumber(s.deals_count) - sum('dealsRaw')
  );
  const unassignedRevenue = Math.max(
    0,
    toFiniteNumber(s.revenue_kzt) - sum('revenueRaw')
  );
  const unassignedOverdue = Math.max(
    0,
    toFiniteNumber(s.overdue_count) - sum('overdueCount')
  );

  const hasUnassignedActivity =
    unassignedCallsTotal > 0 ||
    unassignedBookings > 0 ||
    unassignedVisits > 0 ||
    unassignedDeals > 0 ||
    unassignedWonDeals > 0 ||
    unassignedRevenue > 0 ||
    unassignedOverdue > 0;

  if (rows.length > 0 && hasUnassignedActivity) {
    rows.push({
      id: 'unassigned',
      isUnassigned: true,
      agent: t('REPORTS_V2.TEAM.TABLE.UNASSIGNED_ROW'),
      email: '',
      agentRoute: null,
      hasSla: false,
      slaPercent: 0,
      sla: '—',
      overdueCount: unassignedOverdue,
      overdue:
        unassignedOverdue > 0
          ? t('REPORTS_V2.TEAM.TABLE.STATUS_OVERDUE', {
              count: formatNumber(unassignedOverdue, localeCode.value),
            })
          : '—',
      callsOverRaw: unassignedCallsOver,
      callsTotalRaw: unassignedCallsTotal,
      visitsRaw: unassignedVisits,
      bookingsRaw: unassignedBookings,
      wonDealsRaw: unassignedWonDeals,
      dealsRaw: unassignedDeals,
      revenueRaw: unassignedRevenue,
      calls: `${formatNumber(unassignedCallsOver, localeCode.value)} / ${formatNumber(unassignedCallsTotal, localeCode.value)}`,
      visits: `${formatNumber(unassignedVisits, localeCode.value)} / ${formatNumber(unassignedBookings, localeCode.value)}`,
      deals: `${formatNumber(unassignedWonDeals, localeCode.value)} / ${formatNumber(unassignedDeals, localeCode.value)}`,
      revenue: formatCurrencyKzt(unassignedRevenue, localeCode.value),
    });
  }

  return rows;
});

const tableFooterRow = computed(() => {
  const rows = tableRows.value;
  if (!rows.length) return null;
  const s = summary.value;
  const sum = key => rows.reduce((acc, r) => acc + toFiniteNumber(r[key]), 0);
  return {
    agent: t('REPORTS_V2.TABLE.TOTAL'),
    sla:
      s.sla_compliance_percent !== null &&
      s.sla_compliance_percent !== undefined
        ? formatPercent(
            clampPercent(s.sla_compliance_percent),
            localeCode.value
          )
        : '—',
    overdue: formatNumber(sum('overdueCount'), localeCode.value),
    calls: `${formatNumber(sum('callsOverRaw'), localeCode.value)} / ${formatNumber(sum('callsTotalRaw'), localeCode.value)}`,
    visits: `${formatNumber(sum('visitsRaw'), localeCode.value)} / ${formatNumber(sum('bookingsRaw'), localeCode.value)}`,
    deals: `${formatNumber(sum('wonDealsRaw'), localeCode.value)} / ${formatNumber(sum('dealsRaw'), localeCode.value)}`,
    revenue: formatCurrencyKzt(
      hasNumericField(s, 'revenue_kzt')
        ? toFiniteNumber(s.revenue_kzt)
        : sum('revenueRaw'),
      localeCode.value
    ),
  };
});

const exportTeamCsv = async () => {
  const { fromDate, toDate, until } = periods.value;
  const inboxParam =
    selectedInboxId.value !== 'all' ? selectedInboxId.value : undefined;
  const pipelineParam =
    hasCrmDeals.value && selectedPipelineId.value !== 'all'
      ? selectedPipelineId.value
      : undefined;

  if (ReportsAPI.getEndToEndCsv) {
    try {
      const res = await ReportsAPI.getEndToEndCsv({
        section: 'team_end_to_end',
        from_date: fromDate,
        to_date: toDate,
        ...(inboxParam ? { inbox_id: inboxParam } : {}),
        ...(pipelineParam ? { pipeline_id: pipelineParam } : {}),
      });
      if (typeof res?.data === 'string' && res.data.trim()) {
        downloadCsvFile(
          generateFileName({ type: 'team-end-to-end', to: until }),
          res.data
        );
        return;
      }
    } catch {
      // Fallback to client CSV below
    }
  }

  const cols = tableColumns.value;
  const escapeCsv = val => `"${String(val ?? '').replace(/"/g, '""')}"`;
  const lines = [
    cols.map(c => escapeCsv(c.label)).join(','),
    ...tableRows.value.map(row =>
      cols.map(c => escapeCsv(row[c.key])).join(',')
    ),
  ];
  downloadCsvFile(
    generateFileName({ type: 'team-report', to: until }),
    `\uFEFF${lines.join('\n')}`
  );
};

const fetchPipelines = async () => {
  if (!hasCrmDeals.value) {
    pipelines.value = [];
    return;
  }
  try {
    const res = await CrmPipelinesAPI.get?.();
    const list = res?.data?.payload ?? res?.data;
    pipelines.value = Array.isArray(list) ? list : [];
  } catch {
    pipelines.value = [];
  }
};

const fetchTeamData = async () => {
  requestGeneration += 1;
  const reqId = requestGeneration;
  const expectedAccount = accountId.value;
  isLoading.value = true;
  hasError.value = false;

  const { fromDate, toDate } = periods.value;
  const inboxParam =
    selectedInboxId.value !== 'all' ? selectedInboxId.value : undefined;
  const pipelineParam =
    hasCrmDeals.value && selectedPipelineId.value !== 'all'
      ? selectedPipelineId.value
      : undefined;

  try {
    const [e2eRes] = await Promise.allSettled([
      Promise.resolve().then(() =>
        ReportsAPI.getEndToEnd?.({
          from_date: fromDate,
          to_date: toDate,
          ...(inboxParam ? { inbox_id: inboxParam } : {}),
          ...(pipelineParam ? { pipeline_id: pipelineParam } : {}),
        })
      ),
    ]);

    if (reqId !== requestGeneration || accountId.value !== expectedAccount) {
      return;
    }

    if (e2eRes.status === 'rejected') {
      teamData.value = {};

      hasError.value = true;
      return;
    }

    teamData.value =
      e2eRes.status === 'fulfilled'
        ? e2eRes.value?.data?.team_end_to_end || {}
        : {};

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
  [
    preset,
    customFrom,
    customTo,
    selectedInboxId,
    selectedPipelineId,
    accountId,
  ],
  () => {
    fetchTeamData();
  }
);

watch(hasCrmDeals, () => {
  fetchPipelines();
  fetchTeamData();
});

onMounted(() => {
  store.dispatch('inboxes/get');
  fetchPipelines();
  fetchTeamData();
});

onBeforeUnmount(() => {
  requestGeneration += 1;
});
</script>

<template>
  <div class="flex min-w-0 flex-col gap-5 pb-8" data-test-id="reports-team-v2">
    <ReportPeriodToolbar
      v-model:preset="preset"
      v-model:from-date="customFrom"
      v-model:to-date="customTo"
      :title="t('REPORTS_V2.TEAM.TITLE')"
    >
      <template #filters>
        <SelectMenu
          v-if="(inboxes || []).length > 1"
          v-model="selectedInboxId"
          :options="inboxOptions"
          :label="selectedInboxLabel"
          variant="outline"
          size="sm"
          sub-menu-position="bottom"
          sub-menu-align="start"
          data-test-id="team-inbox-select"
        />
        <SelectMenu
          v-if="hasCrmDeals && pipelines.length > 1"
          v-model="selectedPipelineId"
          :options="pipelineOptions"
          :label="selectedPipelineLabel"
          variant="outline"
          size="sm"
          sub-menu-position="bottom"
          sub-menu-align="start"
          data-test-id="team-pipeline-select"
        />
      </template>

      <template #actions>
        <Button
          variant="outline"
          color="slate"
          size="sm"
          icon="i-lucide-download"
          :label="t('REPORTS_V2.EXPORT_CSV')"
          data-test-id="team-export-button"
          @click="exportTeamCsv"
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
          class="block h-[1lh] w-24 animate-pulse rounded bg-n-alpha-2 align-middle"
          data-test-id="report-stat-skeleton"
        />
        <template v-else>{{ item.value }}</template>
      </template>
    </DsStatGroup>

    <div
      class="grid min-w-0 grid-cols-1 gap-4 xl:grid-cols-[minmax(0,1.48fr)_minmax(0,1fr)]"
      data-test-id="team-charts-grid"
    >
      <DsChartFrame
        :title="chartConfig.title"
        :subtitle="comparisonText"
        kind="executive-bars"
        :show-table-toggle="false"
        :labels="chartConfig.labels"
        :series="chartConfig.series"
        :category-label="t('REPORTS_V2.TEAM.CHART.AGENT_COLUMN')"
        :format-value="formatChartValue"
        :loading="isLoading"
        :initial-loading="isInitialLoading"
        :error="hasError"
        data-test-id="team-dynamics-chart"
        @retry="fetchTeamData"
      />

      <DsChartFrame
        :title="funnelChartConfig.title"
        kind="funnel"
        step-conversion
        :show-table-toggle="false"
        :labels="funnelChartConfig.labels"
        :series="funnelChartConfig.series"
        :summary-label="funnelChartConfig.summaryLabel"
        :summary-value="funnelChartConfig.summaryValue"
        :category-label="t('REPORTS_V2.CHART.STAGE_COLUMN')"
        :format-value="formatFunnelValue"
        :loading="isLoading"
        :initial-loading="isInitialLoading"
        :error="hasError"
        data-test-id="team-funnel-chart"
        @retry="fetchTeamData"
      />
    </div>

    <DsCard :padded="false" data-test-id="team-table-section">
      <template #header>
        <h2 class="m-0 text-sm font-semibold leading-5 text-n-slate-12">
          {{ t('REPORTS_V2.TEAM.TABLE.TITLE') }}
        </h2>
      </template>

      <ReportTableSkeleton
        v-if="isInitialLoading"
        :columns="tableColumns"
        :row-count="7"
        :fixed-height="TEAM_TABLE_HEIGHT"
      />
      <div
        v-else-if="hasError && !tableRows.length"
        class="flex flex-col justify-center"
        :style="teamTableViewportStyle"
        data-test-id="team-table-viewport"
      >
        <DsState state="error" compact @retry="fetchTeamData" />
      </div>
      <div
        v-else
        class="overflow-y-auto transition-opacity duration-150"
        :class="{ 'opacity-60': isLoading }"
        :style="teamTableViewportStyle"
        data-test-id="team-table-viewport"
      >
        <DsTable
          :columns="tableColumns"
          :rows="tableRows"
          :footer-row="tableFooterRow"
          row-key="id"
          :caption="t('REPORTS_V2.TEAM.TABLE.TITLE')"
          :empty-text="t('REPORTS_V2.TEAM.TABLE.EMPTY')"
        >
          <template #cell-agent="{ row }">
            <div class="flex flex-col gap-0.5">
              <router-link
                v-if="row.agentRoute"
                :to="row.agentRoute"
                class="inline-flex items-center gap-1 font-medium text-n-brand hover:underline"
                data-test-id="team-agent-link"
              >
                <span>{{ row.agent }}</span>
                <span
                  class="i-lucide-arrow-up-right size-3.5 shrink-0"
                  aria-hidden="true"
                />
              </router-link>
              <span
                v-else
                class="font-medium text-n-slate-11"
                data-test-id="team-unassigned-row"
              >
                {{ row.agent }}
              </span>
              <span v-if="row.email" class="text-xs text-n-slate-11">
                {{ row.email }}
              </span>
            </div>
          </template>

          <template #cell-sla="{ row }">
            <DsMeter
              v-if="row.hasSla"
              :value="row.slaPercent"
              :formatted-value="row.sla"
              align="end"
              :label="t('REPORTS_V2.TEAM.TABLE.SLA')"
            />
            <span v-else class="text-n-slate-11">{{ row.sla }}</span>
          </template>

          <template #cell-overdue="{ row }">
            <span
              v-if="row.isUnassigned && row.overdueCount === 0"
              class="text-n-slate-11"
            >
              {{ row.overdue }}
            </span>
            <DsStatusDot
              v-else
              :status="row.overdueCount > 0 ? 'bad' : 'good'"
              :label="row.overdue"
            />
          </template>
        </DsTable>
      </div>
    </DsCard>
  </div>
</template>

<script setup>
import { computed, onBeforeUnmount, onMounted, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import { useRoute, useRouter } from 'vue-router';

import ReportsAPI from 'dashboard/api/reports';
import StandaloneReportsAPI from 'dashboard/api/standaloneReports';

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
  DsSegmented,
  DsStatGroup,
  DsState,
  DsStatusDot,
  DsTable,
} from 'dashboard/components-next/ds';

import CallReports from './CallReports.vue';
import ReportPeriodToolbar from './components/ReportPeriodToolbar.vue';
import ReportTableSkeleton from './components/ReportTableSkeleton.vue';
import {
  buildCoherentFunnelValues,
  clampPercent,
  computeReportPeriods,
  formatComparisonWindow,
  formatDeltaBadge,
  formatDurationCompact,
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
const router = useRouter();
const store = useStore();

const inboxes = useMapGetter('inboxes/getInboxes');
const getAccount = useMapGetter('accounts/getAccount');

const accountId = computed(() => String(route?.params?.accountId || ''));
const currentAccount = computed(() =>
  typeof getAccount.value === 'function'
    ? getAccount.value(Number(accountId.value))
    : null
);
const accountTimeZone = computed(() =>
  resolveAccountTimezone(currentAccount.value)
);
const localeCode = computed(() => resolveLocaleCode(locale.value));

const preset = ref('30d');
const customFrom = ref('');
const customTo = ref('');
const selectedInboxId = ref('all');

const callsRef = ref(null);

const hasRecordedCalls = ref(false);
const activeView = ref(
  route.query.view === 'calls' ? 'calls' : 'conversations'
);

const isLoading = ref(false);
const hasLoadedOnce = ref(false);
const loadedContextKey = ref('');
const hasError = ref(false);
let requestGeneration = 0;

const summaryCurrent = ref({});
const summaryPrevious = ref({});

const dailyReport = ref({});
const sourceStatus = ref({});

const periods = computed(() =>
  computeReportPeriods({
    preset: preset.value,
    customFrom: customFrom.value,
    customTo: customTo.value,
    timeZone: accountTimeZone.value,
  })
);

const comparisonText = computed(() => {
  const { prevStartDate, prevEndDate } = periods.value;
  return t('REPORTS_V2.COMPARISON_RANGE', {
    range: formatComparisonWindow(
      prevStartDate,
      prevEndDate,
      localeCode.value,
      accountTimeZone.value
    ),
  });
});

const hasVoiceInbox = computed(() =>
  (inboxes.value || []).some(
    inbox =>
      String(inbox?.channel_type || '')
        .toLowerCase()
        .includes('voice') || Boolean(inbox?.calling_enabled)
  )
);

const showCallsSegment = computed(
  () =>
    hasVoiceInbox.value ||
    hasRecordedCalls.value ||
    route.query.view === 'calls'
);

const viewOptions = computed(() => [
  { value: 'conversations', label: t('REPORT_GROUPS.CONVERSATIONS') },
  { value: 'calls', label: t('REPORT_GROUPS.CALLS') },
]);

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

const selectedInboxParam = computed(() =>
  selectedInboxId.value !== 'all' ? selectedInboxId.value : ''
);

const isInitialLoading = computed(
  () => isLoading.value && !hasLoadedOnce.value
);

const dailyRowsRaw = computed(() => dailyReport.value?.rows || []);
const dailySummary = computed(() => dailyReport.value?.summary || {});

const prevCaption = formatted =>
  t('REPORTS_V2.OVERVIEW.PREVIOUS_VALUE', { value: formatted });

const statItems = computed(() => {
  const summaryFailed = sourceStatus.value.summaryCurrent === 'error';
  const prevSummaryFailed = sourceStatus.value.summaryPrevious === 'error';

  const dailyFailed = sourceStatus.value.dailyReport === 'error';

  const hasCurConvs =
    hasNumericField(summaryCurrent.value, 'conversations_count') ||
    hasNumericField(dailySummary.value, 'total') ||
    (!summaryFailed && !dailyFailed);
  const curConvs = toFiniteNumber(
    summaryCurrent.value?.conversations_count ?? dailySummary.value?.total ?? 0
  );
  const hasPrevConvs =
    !prevSummaryFailed &&
    hasNumericField(summaryPrevious.value, 'conversations_count');
  const prevConvs = toFiniteNumber(
    summaryPrevious.value?.conversations_count ?? 0
  );

  const curFrtSeconds = toFiniteNumber(
    summaryCurrent.value?.avg_first_response_time ??
      dailySummary.value?.avg_first_response_seconds ??
      0
  );
  const prevFrtSeconds = toFiniteNumber(
    summaryPrevious.value?.avg_first_response_time ?? 0
  );

  const hasResolvedMetric =
    !summaryFailed &&
    (hasNumericField(summaryCurrent.value, 'resolutions_count') ||
      sourceStatus.value.summaryCurrent !== 'error');
  const curResolved = toFiniteNumber(
    summaryCurrent.value?.resolutions_count ?? 0
  );
  const prevResolved = toFiniteNumber(
    summaryPrevious.value?.resolutions_count ?? 0
  );
  const resolvedRate = safePercent(curResolved, curConvs);

  return [
    {
      key: 'inquiries',
      label: t('REPORTS_V2.CONVERSATIONS.STATS.INQUIRIES'),
      value: hasCurConvs ? formatNumber(curConvs, localeCode.value) : '—',
      delta:
        hasCurConvs && hasPrevConvs
          ? formatDeltaBadge(curConvs, prevConvs, t, {
              localeCode: localeCode.value,
            })
          : null,
      note: hasPrevConvs
        ? prevCaption(formatNumber(prevConvs, localeCode.value))
        : '',
    },

    {
      key: 'frt',
      label: t('REPORTS_V2.CONVERSATIONS.STATS.FIRST_RESPONSE'),
      value: curFrtSeconds > 0 ? formatDurationCompact(curFrtSeconds, t) : '—',
      delta:
        prevFrtSeconds > 0 && curFrtSeconds > 0
          ? formatDeltaBadge(curFrtSeconds, prevFrtSeconds, t, {
              invert: true,
              localeCode: localeCode.value,
            })
          : null,
      note:
        prevFrtSeconds > 0
          ? prevCaption(formatDurationCompact(prevFrtSeconds, t))
          : t('REPORTS_V2.CONVERSATIONS.STATS.FIRST_RESPONSE_NOTE'),
    },
    {
      key: 'resolved',
      label: t('REPORTS_V2.CONVERSATIONS.STATS.RESOLVED'),
      value: hasResolvedMetric
        ? formatNumber(curResolved, localeCode.value)
        : '—',
      delta:
        hasResolvedMetric && !prevSummaryFailed
          ? formatDeltaBadge(curResolved, prevResolved, t, {
              localeCode: localeCode.value,
            })
          : null,
      note: hasResolvedMetric
        ? t('REPORTS_V2.CONVERSATIONS.STATS.RESOLVED_SHARE_NOTE', {
            rate: formatPercent(resolvedRate, localeCode.value),
          })
        : '',
    },
  ];
});

const shortDateFormatter = computed(
  () =>
    new Intl.DateTimeFormat(localeCode.value, {
      day: 'numeric',
      month: 'short',
      timeZone: 'UTC',
    })
);

const formatDateShort = isoDate => {
  if (!isoDate) return '—';
  const parsed = new Date(`${isoDate}T12:00:00Z`);
  return Number.isNaN(parsed.getTime())
    ? String(isoDate)
    : shortDateFormatter.value.format(parsed);
};

const chartConfig = computed(() => {
  const rows = dailyRowsRaw.value;
  const answeredVals = rows.map(row => Number(row.answered || 0));
  return {
    labels: rows.map(row => formatDateShort(row.date)),
    series: rows.length
      ? [
          {
            key: 'incoming',
            label: t('REPORTS_V2.CONVERSATIONS.CHART.INCOMING_SERIES'),
            values: rows.map(row => Number(row.total || 0)),
          },
        ]
      : [],
    overlay: answeredVals.some(v => v > 0)
      ? {
          key: 'answered',
          label: t('REPORTS_V2.CONVERSATIONS.CHART.ANSWERED_SERIES'),
          values: answeredVals,
        }
      : null,
  };
});

const funnelChartConfig = computed(() => {
  const hasDailySummaryCounts =
    hasNumericField(dailySummary.value, 'total') &&
    hasNumericField(dailySummary.value, 'answered');
  const hasDailyRows = dailyRowsRaw.value.length > 0;

  if (!hasDailySummaryCounts && !hasDailyRows) {
    return {
      title: t('REPORTS_V2.CONVERSATIONS.FUNNEL.TITLE'),
      subtitle: comparisonText.value,
      labels: [],
      series: [],
      summaryLabel: '',
      summaryValue: '',
      emptyTitle: t('REPORTS_V2.CHART.COHORT_UNAVAILABLE_TITLE'),
      emptyDescription: t('REPORTS_V2.CHART.COHORT_UNAVAILABLE_DESCRIPTION'),
    };
  }

  const dailyTotal = hasDailySummaryCounts
    ? toFiniteNumber(dailySummary.value.total)
    : dailyRowsRaw.value.reduce((sum, r) => sum + toFiniteNumber(r.total), 0);
  const dailyAnswered = hasDailySummaryCounts
    ? toFiniteNumber(dailySummary.value.answered)
    : dailyRowsRaw.value.reduce(
        (sum, r) => sum + toFiniteNumber(r.answered),
        0
      );
  const values = buildCoherentFunnelValues([dailyTotal, dailyAnswered]);
  const answeredRate = safePercent(values[1], values[0]);
  return {
    title: t('REPORTS_V2.CONVERSATIONS.FUNNEL.TITLE'),
    subtitle: comparisonText.value,
    labels: [
      t('REPORTS_V2.CONVERSATIONS.FUNNEL.INQUIRIES'),
      t('REPORTS_V2.CONVERSATIONS.FUNNEL.ANSWERED'),
    ],
    series: [
      {
        key: 'conversations_funnel',
        label: t('REPORTS_V2.OVERVIEW.FUNNEL.SERIES_LABEL'),
        values,
      },
    ],
    summaryLabel: t('REPORTS_V2.CHART.ANSWERED_RATE'),
    summaryValue: formatPercent(answeredRate, localeCode.value),
    emptyTitle: '',
    emptyDescription: '',
  };
});

const formatChartValue = val => formatNumber(val, localeCode.value);

const dailyColumns = computed(() => [
  { key: 'date', label: t('REPORTS_V2.CONVERSATIONS.TABLE.DATE') },
  {
    key: 'total',
    label: t('REPORTS_V2.CONVERSATIONS.TABLE.TOTAL'),
    numeric: true,
  },
  {
    key: 'answered',
    label: t('REPORTS_V2.CONVERSATIONS.TABLE.ANSWERED'),
    numeric: true,
  },
  {
    key: 'answeredShare',
    label: t('REPORTS_V2.CONVERSATIONS.TABLE.ANSWERED_SHARE'),
    numeric: true,
  },
  {
    key: 'avgFirstResponse',
    label: t('REPORTS_V2.CONVERSATIONS.TABLE.AVG_FIRST_RESPONSE'),
    numeric: true,
  },
  {
    key: 'unanswered',
    label: t('REPORTS_V2.CONVERSATIONS.TABLE.UNANSWERED'),
    numeric: true,
  },
]);

const dailyTableRows = computed(() =>
  dailyRowsRaw.value
    .slice()
    .reverse()
    .map(row => {
      const unansweredCount = Number(row.unanswered || 0);
      const sharePct =
        row.answered_share_percent !== null &&
        row.answered_share_percent !== undefined
          ? Number(row.answered_share_percent)
          : safePercent(row.answered || 0, row.total || 0);

      const safeShare = clampPercent(sharePct);
      return {
        id: row.date,
        date: formatDateShort(row.date),
        totalRaw: Number(row.total || 0),
        answeredRaw: Number(row.answered || 0),
        frtRaw:
          row.avg_first_response_seconds !== null &&
          row.avg_first_response_seconds !== undefined
            ? Number(row.avg_first_response_seconds)
            : null,
        total: formatNumber(row.total || 0, localeCode.value),
        answered: formatNumber(row.answered || 0, localeCode.value),
        answeredSharePercent: safeShare,
        answeredShare: formatPercent(safeShare, localeCode.value),
        avgFirstResponse:
          row.avg_first_response_seconds !== null &&
          row.avg_first_response_seconds !== undefined
            ? formatDurationCompact(row.avg_first_response_seconds, t)
            : '—',
        unansweredCount,
        unanswered:
          unansweredCount > 0
            ? t('REPORTS_V2.CONVERSATIONS.TABLE.STATUS_UNANSWERED', {
                count: formatNumber(unansweredCount, localeCode.value),
              })
            : t('REPORTS_V2.CONVERSATIONS.TABLE.STATUS_CLEAR'),
      };
    })
);

const activeTableTitle = computed(() =>
  t('REPORTS_V2.CONVERSATIONS.TABLE.DAILY_TITLE')
);

const activeEmptyText = computed(() =>
  t('REPORTS_V2.CONVERSATIONS.TABLE.EMPTY_DAILY')
);

const activeFooterRow = computed(() => {
  const rows = dailyTableRows.value;
  if (!rows.length) return null;

  const totalAll = rows.reduce((sum, r) => sum + (r.totalRaw || 0), 0);
  const totalAnswered = rows.reduce((sum, r) => sum + (r.answeredRaw || 0), 0);
  const totalUnanswered = rows.reduce(
    (sum, r) => sum + (r.unansweredCount || 0),
    0
  );
  let avgFrt = null;
  if (hasNumericField(dailySummary.value, 'avg_first_response_seconds')) {
    avgFrt = toFiniteNumber(dailySummary.value.avg_first_response_seconds);
  } else {
    const weightedRows = rows.filter(
      r =>
        typeof r.frtRaw === 'number' &&
        Number.isFinite(r.frtRaw) &&
        r.answeredRaw > 0
    );
    const totalWeight = weightedRows.reduce((sum, r) => sum + r.answeredRaw, 0);
    if (totalWeight > 0) {
      avgFrt =
        weightedRows.reduce((sum, r) => sum + r.frtRaw * r.answeredRaw, 0) /
        totalWeight;
    } else {
      const frtVals = rows
        .map(r => r.frtRaw)
        .filter(v => typeof v === 'number' && Number.isFinite(v));
      avgFrt = frtVals.length
        ? frtVals.reduce((sum, v) => sum + v, 0) / frtVals.length
        : null;
    }
  }
  return {
    date: t('REPORTS_V2.TABLE.TOTAL'),
    total: formatNumber(totalAll, localeCode.value),
    answered: formatNumber(totalAnswered, localeCode.value),
    answeredShare: formatPercent(
      safePercent(totalAnswered, totalAll),
      localeCode.value
    ),
    avgFirstResponse: avgFrt !== null ? formatDurationCompact(avgFrt, t) : '—',
    unanswered: formatNumber(totalUnanswered, localeCode.value),
  };
});

const dailyError = computed(
  () => hasError.value || sourceStatus.value.dailyReport === 'error'
);

const unavailableSources = computed(() => {
  const list = [];
  if (sourceStatus.value.summaryCurrent === 'error') {
    list.push(t('REPORTS_V2.ERRORS.SOURCES.SUMMARY'));
  }

  if (sourceStatus.value.dailyReport === 'error') {
    list.push(t('REPORTS_V2.ERRORS.SOURCES.DAILY_RESPONSE'));
  }
  return list;
});

const partialErrorMessage = computed(() => {
  if (isLoading.value || !unavailableSources.value.length) return '';
  return t('REPORTS_V2.ERRORS.PARTIAL_BANNER', {
    sources: unavailableSources.value.join(', '),
  });
});

const exportCsv = () => {
  if (activeView.value === 'calls') {
    callsRef.value?.exportCallsCsv?.();
    return;
  }
  const cols = dailyColumns.value;
  const escapeCsv = val => `"${String(val ?? '').replace(/"/g, '""')}"`;
  const lines = [
    cols.map(c => escapeCsv(c.label)).join(','),
    ...dailyTableRows.value.map(row =>
      cols.map(c => escapeCsv(row[c.key])).join(',')
    ),
  ];
  downloadCsvFile(
    generateFileName({
      type: 'conversations-daily',
      to: periods.value.until,
    }),
    `\uFEFF${lines.join('\n')}`
  );
};

const clearAllSources = () => {
  summaryCurrent.value = {};
  summaryPrevious.value = {};

  dailyReport.value = {};
};

const fetchConversationsData = async () => {
  if (activeView.value === 'calls') return;

  requestGeneration += 1;
  const reqId = requestGeneration;
  isLoading.value = true;
  hasError.value = false;

  const {
    since,
    untilExclusive,
    prevSince,
    prevUntilExclusive,
    fromDate,
    toDate,

    groupBy,
  } = periods.value;

  const inboxId = selectedInboxParam.value;
  const reportType = inboxId ? 'inbox' : 'account';
  const tzParam = accountTimeZone.value || undefined;
  const reqContextKey = `${accountId.value}|${fromDate}|${toDate}|${selectedInboxId.value}`;
  if (loadedContextKey.value !== reqContextKey) {
    clearAllSources();
    sourceStatus.value = {};
    hasLoadedOnce.value = false;
  }

  try {
    const results = await Promise.allSettled([
      Promise.resolve().then(() =>
        ReportsAPI.getSummary?.(
          since,
          untilExclusive,
          reportType,
          inboxId || undefined,
          groupBy,
          false,
          {
            timezone: tzParam,
            prevSince,
            prevUntil: prevUntilExclusive,
          }
        )
      ),
      Promise.resolve().then(() =>
        ReportsAPI.getSummary?.(
          prevSince,
          prevUntilExclusive,
          reportType,
          inboxId || undefined,
          groupBy,
          false,
          { timezone: tzParam }
        )
      ),

      Promise.resolve().then(() =>
        StandaloneReportsAPI.getDailyResponse?.({
          fromDate,
          toDate,
          ...(inboxId ? { inboxId } : {}),
        })
      ),
    ]);

    const currentContextKey = `${accountId.value}|${periods.value.fromDate}|${periods.value.toDate}|${selectedInboxId.value}`;
    if (reqId !== requestGeneration || reqContextKey !== currentContextKey) {
      return;
    }

    const [sumCur, sumPrev, dailyRes] = results;
    sourceStatus.value = {
      summaryCurrent: sumCur.status === 'fulfilled' ? 'ok' : 'error',
      summaryPrevious: sumPrev.status === 'fulfilled' ? 'ok' : 'error',

      dailyReport: dailyRes.status === 'fulfilled' ? 'ok' : 'error',
    };

    const allFailed = results.every(
      r => r.status === 'rejected' || !r.value?.data
    );
    const anyExplicitRejection = results.some(r => r.status === 'rejected');
    const allPrimaryRejected =
      sumCur.status === 'rejected' && dailyRes.status === 'rejected';
    loadedContextKey.value = reqContextKey;
    if ((allFailed && anyExplicitRejection) || allPrimaryRejected) {
      clearAllSources();
      hasError.value = true;
      return;
    }

    summaryCurrent.value =
      sumCur.status === 'fulfilled' ? sumCur.value?.data || {} : {};
    summaryPrevious.value =
      sumPrev.status === 'fulfilled' ? sumPrev.value?.data || {} : {};

    dailyReport.value =
      dailyRes.status === 'fulfilled'
        ? dailyRes.value?.data?.payload || dailyRes.value?.data || {}
        : {};
    hasLoadedOnce.value = true;
  } catch {
    if (reqId === requestGeneration) {
      clearAllSources();
      hasError.value = true;
    }
  } finally {
    if (reqId === requestGeneration) {
      isLoading.value = false;
    }
  }
};

const probeRecordedCalls = async () => {
  if (hasVoiceInbox.value) return;
  try {
    const res = await StandaloneReportsAPI.getCalls?.({
      fromDate: periods.value.fromDate,
      toDate: periods.value.toDate,
    });
    const count = Number(res?.data?.payload?.summary?.logical_call_count || 0);
    if (count > 0) hasRecordedCalls.value = true;
  } catch {
    hasRecordedCalls.value = false;
  }
};

watch(
  () => route.query.view,
  view => {
    const next = view === 'calls' ? 'calls' : 'conversations';
    if (activeView.value !== next) {
      activeView.value = next;
    }
  }
);

watch(activeView, view => {
  const nextQuery = { ...route.query };
  if (view === 'calls') nextQuery.view = 'calls';
  else delete nextQuery.view;
  router.replace({ query: nextQuery });
  if (view === 'conversations') {
    fetchConversationsData();
  }
});

watch([preset, customFrom, customTo, selectedInboxId, accountId], () => {
  fetchConversationsData();
});

onMounted(() => {
  store.dispatch('inboxes/get');
  probeRecordedCalls();
  fetchConversationsData();
});

onBeforeUnmount(() => {
  requestGeneration += 1;
});
</script>

<template>
  <div
    class="flex min-w-0 flex-col gap-5 pb-8"
    data-test-id="reports-conversations-v2"
  >
    <ReportPeriodToolbar
      v-model:preset="preset"
      v-model:from-date="customFrom"
      v-model:to-date="customTo"
      :title="t('REPORTS_V2.CONVERSATIONS.TITLE')"
    >
      <template #filters>
        <DsSegmented
          v-if="showCallsSegment"
          v-model="activeView"
          :options="viewOptions"
          :label="t('REPORTS_V2.CONVERSATIONS.MODE_ARIA')"
          data-test-id="conversations-calls-segmented"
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
          data-test-id="conversations-inbox-select"
        />
      </template>

      <template #actions>
        <Button
          variant="outline"
          color="slate"
          size="sm"
          icon="i-lucide-download"
          :label="t('REPORTS_V2.EXPORT_CSV')"
          data-test-id="conversations-export-button"
          @click="exportCsv"
        />
      </template>
    </ReportPeriodToolbar>

    <CallReports
      v-if="activeView === 'calls'"
      ref="callsRef"
      embedded
      :from-date="periods.fromDate"
      :to-date="periods.toDate"
      :inbox-id="selectedInboxParam"
    />

    <template v-else>
      <div
        v-if="partialErrorMessage"
        role="alert"
        data-state="error"
        data-test-id="conversations-partial-error"
        class="flex flex-wrap items-center justify-between gap-3 rounded-xl border border-n-weak bg-n-solid-2 px-4 py-3 text-sm text-n-slate-12"
      >
        <div class="flex items-center gap-2.5">
          <span
            class="size-[7px] shrink-0 rounded-full bg-n-status-bad"
            aria-hidden="true"
          />
          <span>{{ partialErrorMessage }}</span>
        </div>
        <Button
          size="xs"
          variant="outline"
          color="slate"
          :label="t('DESIGN_SYSTEM.STATE.RETRY')"
          @click="fetchConversationsData"
        />
      </div>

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
        data-test-id="conversations-charts-grid"
      >
        <DsChartFrame
          :title="t('REPORTS_V2.CONVERSATIONS.CHART.TITLE')"
          :subtitle="t('REPORTS_V2.CONVERSATIONS.CHART.SUBTITLE')"
          kind="executive-bars"
          :show-table-toggle="false"
          :labels="chartConfig.labels"
          :series="chartConfig.series"
          :overlay="chartConfig.overlay"
          :category-label="t('REPORTS_V2.CONVERSATIONS.TABLE.DATE')"
          :format-value="formatChartValue"
          :loading="isLoading"
          :initial-loading="isInitialLoading"
          :error="dailyError"
          data-test-id="conversations-dynamics-chart"
          @retry="fetchConversationsData"
        />

        <DsChartFrame
          :title="funnelChartConfig.title"
          :subtitle="funnelChartConfig.subtitle"
          kind="funnel"
          step-conversion
          :show-table-toggle="false"
          :labels="funnelChartConfig.labels"
          :series="funnelChartConfig.series"
          :summary-label="funnelChartConfig.summaryLabel"
          :summary-value="funnelChartConfig.summaryValue"
          :empty-title="funnelChartConfig.emptyTitle"
          :empty-description="funnelChartConfig.emptyDescription"
          :category-label="t('REPORTS_V2.CHART.STAGE_COLUMN')"
          :format-value="formatChartValue"
          :loading="isLoading"
          :initial-loading="isInitialLoading"
          :error="dailyError"
          data-test-id="conversations-funnel-chart"
          @retry="fetchConversationsData"
        />
      </div>

      <DsCard :padded="false" data-test-id="conversations-table-section">
        <template #header>
          <h2 class="m-0 text-sm font-semibold leading-5 text-n-slate-12">
            {{ activeTableTitle }}
          </h2>
        </template>

        <ReportTableSkeleton v-if="isInitialLoading" :columns="dailyColumns" />
        <DsState
          v-else-if="dailyError"
          state="error"
          compact
          @retry="fetchConversationsData"
        />
        <div
          v-else
          class="min-h-[248px] transition-opacity duration-150"
          :class="{ 'opacity-60': isLoading }"
        >
          <DsTable
            :columns="dailyColumns"
            :rows="dailyTableRows"
            :footer-row="activeFooterRow"
            row-key="id"
            :caption="activeTableTitle"
            :empty-text="activeEmptyText"
          >
            <template #cell-answeredShare="{ row }">
              <DsMeter
                :value="row.answeredSharePercent"
                :formatted-value="row.answeredShare"
                align="end"
                tone="slate"
                :label="t('REPORTS_V2.CONVERSATIONS.TABLE.ANSWERED_SHARE')"
              />
            </template>

            <template #cell-unanswered="{ row }">
              <DsStatusDot
                :status="row.unansweredCount > 0 ? 'warn' : 'good'"
                :label="row.unanswered"
              />
            </template>
          </DsTable>
        </div>
      </DsCard>
    </template>
  </div>
</template>

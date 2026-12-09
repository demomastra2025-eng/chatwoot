<script setup>
import {
  computed,
  getCurrentInstance,
  onBeforeUnmount,
  onMounted,
  ref,
  watch,
} from 'vue';
import { useI18n } from 'vue-i18n';
import { useRoute } from 'vue-router';

import StandaloneReportsAPI from 'dashboard/api/standaloneReports';
import Button from 'dashboard/components-next/button/Button.vue';
import {
  DsCard,
  DsChartFrame,
  DsSegmented,
  DsStatGroup,
  DsState,
  DsStatusDot,
  DsTable,
} from 'dashboard/components-next/ds';
import {
  downloadCsvFile,
  generateFileName,
} from 'dashboard/helper/downloadHelper';

import ReportPeriodToolbar from './components/ReportPeriodToolbar.vue';
import ReportTableSkeleton from './components/ReportTableSkeleton.vue';
import {
  buildCoherentFunnelValues,
  clampPercent,
  computeReportPeriods,
  formatComparisonWindow,
  formatDurationCompact,
  formatNumber,
  formatPercent,
  hasNumericField,
  isValidTimeZone,
  resolveAccountTimezone,
  resolveLocaleCode,
  safePercent,
  toFiniteNumber,
} from './helpers/reportV2Helper';

const props = defineProps({
  embedded: {
    type: Boolean,
    default: false,
  },
  fromDate: {
    type: String,
    default: '',
  },
  toDate: {
    type: String,
    default: '',
  },
  inboxId: {
    type: String,
    default: '',
  },
});

const PROVIDER_NAMES = {
  sipuni: 'Sipuni',
  asterisk: 'Asterisk',
  binotel: 'Binotel',
  onlinepbx: 'OnlinePBX',
  tele2: 'Tele2 / Altel',
  beeline: 'Beeline',
  kcell: 'Kcell',
  wazo: 'Wazo',
};

const instance = getCurrentInstance();
const { t, te, locale } = useI18n();
const route = useRoute();
const accountId = computed(() => String(route?.params?.accountId || ''));
const localeCode = computed(() => resolveLocaleCode(locale.value));

const preset = ref('30d');
const customFrom = ref('');
const customTo = ref('');
const chartMode = ref('daily');

const report = ref({});
const timezone = ref('Asia/Almaty');
const isLoading = ref(false);
const hasLoadedOnce = ref(false);
const hasError = ref(false);
let generation = 0;

const accountTimeZone = computed(() => {
  const getter =
    instance?.appContext?.config?.globalProperties?.$store?.getters?.[
      'accounts/getAccount'
    ];
  const account =
    typeof getter === 'function' ? getter(Number(accountId.value)) : null;
  const fromAccount = resolveAccountTimezone(account);
  if (fromAccount) return fromAccount;
  return isValidTimeZone(timezone.value) ? timezone.value : '';
});

const standalonePeriods = computed(() =>
  computeReportPeriods({
    preset: preset.value,
    customFrom: customFrom.value,
    customTo: customTo.value,
    timeZone: accountTimeZone.value,
  })
);

const effectiveFromDate = computed(() =>
  props.embedded && props.fromDate
    ? props.fromDate
    : standalonePeriods.value.fromDate
);
const effectiveToDate = computed(() =>
  props.embedded && props.toDate ? props.toDate : standalonePeriods.value.toDate
);

const comparisonText = computed(() => {
  if (props.embedded) return '';
  const { prevStartDate, prevEndDate } = standalonePeriods.value;
  return t('REPORTS_V2.COMPARISON_RANGE', {
    range: formatComparisonWindow(
      prevStartDate,
      prevEndDate,
      localeCode.value,
      accountTimeZone.value
    ),
  });
});

const isInitialLoading = computed(
  () => isLoading.value && !hasLoadedOnce.value
);

const diagnosticsTruncated = computed(() =>
  Boolean(
    report.value.diagnostics?.truncated ||
      report.value.diagnostics?.summary?.truncated
  )
);

const summary = computed(() => {
  const baseSummary = report.value.summary || {};
  const diagSummary = report.value.diagnostics?.summary || {};
  if (diagnosticsTruncated.value && Object.keys(baseSummary).length > 0) {
    return {
      ...diagSummary,
      ...baseSummary,
    };
  }
  return {
    ...baseSummary,
    ...diagSummary,
  };
});

const dailyRows = computed(
  () => report.value.daily || report.value.daily_breakdown || []
);

const hourlyRows = computed(
  () => report.value.diagnostics?.hourly_profile || []
);

const hasHourlyData = computed(() =>
  hourlyRows.value.some(row => Number(row.total_calls || 0) > 0)
);

const callRowsRaw = computed(() => {
  const diagRows = report.value.diagnostics?.call_log;
  if (Array.isArray(diagRows) && diagRows.length > 0) return diagRows;
  return report.value.rows || [];
});

const coverage = computed(() => {
  const base = report.value.coverage || { complete: true };
  if (diagnosticsTruncated.value) {
    return {
      ...base,
      complete: false,
      sampled_calls:
        base.sampled_calls ??
        report.value.diagnostics?.sampled_calls ??
        report.value.diagnostics?.summary?.logical_call_count ??
        0,
    };
  }
  return base;
});

const shortDateFormatter = computed(
  () =>
    new Intl.DateTimeFormat(localeCode.value, {
      day: 'numeric',
      month: 'short',
      timeZone: 'UTC',
    })
);

const dateTimeFormatter = computed(
  () =>
    new Intl.DateTimeFormat(localeCode.value, {
      dateStyle: 'medium',
      timeStyle: 'short',
      timeZone: timezone.value || 'Asia/Almaty',
    })
);

const formatDateShort = isoDate => {
  if (!isoDate) return '—';
  const parsed = new Date(`${isoDate}T12:00:00Z`);
  return Number.isNaN(parsed.getTime())
    ? String(isoDate)
    : shortDateFormatter.value.format(parsed);
};

const formatDateTime = value => {
  if (!value) return '—';
  const parsed = new Date(value);
  return Number.isNaN(parsed.getTime())
    ? String(value)
    : dateTimeFormatter.value.format(parsed);
};

const isCallAnswered = call => Boolean(call?.answered || call?.answered_at);

const effectiveStatusKey = call => {
  const raw = call?.status;
  if (raw === 'completed' && !isCallAnswered(call)) {
    return 'no_answer';
  }
  return raw || 'unknown';
};

const statusToneFor = call => {
  const key = effectiveStatusKey(call);
  if (key === 'completed' || key === 'answered') return 'good';
  if (key === 'no_answer' || key === 'busy' || key === 'cancelled') {
    return 'warn';
  }
  if (key === 'failed') return 'bad';
  return 'neutral';
};

const statusLabel = call => {
  const key = effectiveStatusKey(call);
  const v2Key = `REPORTS_V2.CONVERSATIONS.CALLS.TABLE.STATUSES.${String(key).toUpperCase()}`;
  if (te(v2Key)) return t(v2Key);
  const legacyKey = `REPORTS.CALLS.STATUSES.${key}`;
  if (te(legacyKey)) return t(legacyKey);
  return key || '—';
};

const formatProvider = provider => {
  if (!provider) return '';
  const normalized = String(provider).trim().toLowerCase();
  return PROVIDER_NAMES[normalized] || String(provider);
};

const callPhoneNumber = call => {
  if (call?.direction === 'outbound') {
    return call.to_number || call.from_number || '';
  }
  return call?.from_number || call?.to_number || '';
};

const conversationRefId = call =>
  call?.conversation_display_id ?? call?.conversation_id ?? null;

const conversationUrl = call => {
  const refId = conversationRefId(call);
  if (!refId || !accountId.value) return '';
  return `/app/accounts/${accountId.value}/conversations/${refId}`;
};

const statItems = computed(() => {
  const total = Number(summary.value.logical_call_count || 0);
  const answered = Number(summary.value.answered_count || 0);
  const missed = Number(
    summary.value.missed_calls_count ?? summary.value.unanswered_count ?? 0
  );
  const inbound = Number(summary.value.inbound_count || 0);
  const outbound = Number(summary.value.outbound_count || 0);
  const answerRate =
    summary.value.answer_rate_percent ??
    (total > 0 ? Math.round((answered / total) * 1000) / 10 : 0);
  const callbackPct = summary.value.callback_within_24h_percent;
  const afterHoursMissed = summary.value.after_hours_missed_count;

  return [
    {
      key: 'total',
      label: t('REPORTS_V2.CONVERSATIONS.CALLS.STATS.TOTAL'),
      value: formatNumber(total, localeCode.value),
      note: t('REPORTS_V2.CONVERSATIONS.CALLS.STATS.DIRECTION_NOTE', {
        inbound: formatNumber(inbound, localeCode.value),
        outbound: formatNumber(outbound, localeCode.value),
      }),
      trend: 'flat',
    },
    {
      key: 'answered',
      label: t('REPORTS_V2.CONVERSATIONS.CALLS.STATS.ANSWERED'),
      value: formatNumber(answered, localeCode.value),
      note: t('REPORTS_V2.CONVERSATIONS.CALLS.STATS.ANSWER_RATE_NOTE', {
        rate: formatPercent(answerRate, localeCode.value),
      }),
      trend: answered > 0 ? 'up' : 'flat',
    },
    {
      key: 'missed',
      label: t('REPORTS_V2.CONVERSATIONS.CALLS.STATS.MISSED'),
      value: formatNumber(missed, localeCode.value),
      note:
        callbackPct !== undefined && callbackPct !== null
          ? t('REPORTS_V2.CONVERSATIONS.CALLS.STATS.CALLBACK_NOTE', {
              rate: formatPercent(callbackPct, localeCode.value),
            })
          : '',
      trend: missed > 0 ? 'down' : 'flat',
    },
    {
      key: 'duration',
      label: t('REPORTS_V2.CONVERSATIONS.CALLS.STATS.AVG_DURATION'),
      value: formatDurationCompact(
        summary.value.average_answered_duration_seconds,
        t
      ),
      note:
        afterHoursMissed !== undefined && afterHoursMissed !== null
          ? t('REPORTS_V2.CONVERSATIONS.CALLS.STATS.AFTER_HOURS_NOTE', {
              count: formatNumber(afterHoursMissed, localeCode.value),
            })
          : '',
      trend: 'flat',
    },
  ];
});

const chartModeOptions = computed(() => [
  {
    value: 'daily',
    label: t('REPORTS_V2.CONVERSATIONS.CALLS.CHART.MODE_DAILY'),
  },
  {
    value: 'hourly',
    label: t('REPORTS_V2.CONVERSATIONS.CALLS.CHART.MODE_HOURLY'),
  },
]);

const chartConfig = computed(() => {
  if (chartMode.value === 'hourly' && hasHourlyData.value) {
    const answeredVals = hourlyRows.value.map(row =>
      Number(row.answered_count || 0)
    );
    return {
      title: t('REPORTS_V2.CONVERSATIONS.CALLS.CHART.HOURLY_TITLE'),
      categoryLabel: t('REPORTS_V2.CONVERSATIONS.CALLS.CHART.HOUR_COLUMN'),
      labels: hourlyRows.value.map(
        row => `${String(row.hour ?? 0).padStart(2, '0')}:00`
      ),
      series: [
        {
          key: 'total',
          label: t('REPORTS_V2.CONVERSATIONS.CALLS.CHART.TOTAL_SERIES'),
          values: hourlyRows.value.map(row => Number(row.total_calls || 0)),
        },
      ],
      overlay: answeredVals.some(v => v > 0)
        ? {
            key: 'answered',
            label: t('REPORTS_V2.CONVERSATIONS.CALLS.CHART.ANSWERED_SERIES'),
            values: answeredVals,
          }
        : null,
    };
  }

  const answeredVals = dailyRows.value.map(day =>
    Number(day.answered_count || 0)
  );
  return {
    title: t('REPORTS_V2.CONVERSATIONS.CALLS.CHART.DAILY_TITLE'),
    categoryLabel: t('REPORTS_V2.CONVERSATIONS.TABLE.DATE'),
    labels: dailyRows.value.map(day => formatDateShort(day.date)),
    series: dailyRows.value.length
      ? [
          {
            key: 'total',
            label: t('REPORTS_V2.CONVERSATIONS.CALLS.CHART.TOTAL_SERIES'),
            values: dailyRows.value.map(day =>
              Number(day.logical_call_count || 0)
            ),
          },
        ]
      : [],
    overlay: answeredVals.some(v => v > 0)
      ? {
          key: 'answered',
          label: t('REPORTS_V2.CONVERSATIONS.CALLS.CHART.ANSWERED_SERIES'),
          values: answeredVals,
        }
      : null,
  };
});

const funnelChartConfig = computed(() => {
  const total = toFiniteNumber(summary.value.logical_call_count);
  const answered = toFiniteNumber(summary.value.answered_count);
  const thresholdSeconds = toFiniteNumber(
    summary.value.call_duration_threshold_seconds,
    30
  );
  const hasBackendTarget = hasNumericField(
    summary.value,
    'calls_over_threshold_count'
  );
  const isLogCapped = total > callRowsRaw.value.length;

  let target = null;
  if (hasBackendTarget) {
    target = toFiniteNumber(summary.value.calls_over_threshold_count);
  } else if (!isLogCapped) {
    target = callRowsRaw.value.filter(
      c =>
        Boolean(c.answered) &&
        toFiniteNumber(c.duration_seconds) >= thresholdSeconds
    ).length;
  }

  const includeTargetStage = target !== null;
  const rawValues = includeTargetStage
    ? [total, answered, Math.min(answered, target)]
    : [total, answered];
  const values = buildCoherentFunnelValues(rawValues);
  const answerRate = clampPercent(
    summary.value.answer_rate_percent ?? safePercent(values[1], values[0])
  );
  const labels = includeTargetStage
    ? [
        t('REPORTS_V2.CONVERSATIONS.CALLS.FUNNEL.TOTAL'),
        t('REPORTS_V2.CONVERSATIONS.CALLS.FUNNEL.ANSWERED'),
        t('REPORTS_V2.CONVERSATIONS.CALLS.FUNNEL.TARGET'),
      ]
    : [
        t('REPORTS_V2.CONVERSATIONS.CALLS.FUNNEL.TOTAL'),
        t('REPORTS_V2.CONVERSATIONS.CALLS.FUNNEL.ANSWERED'),
      ];

  return {
    title: t('REPORTS_V2.CONVERSATIONS.CALLS.FUNNEL.TITLE'),
    labels,
    series: [
      {
        key: 'calls_funnel',
        label: t('REPORTS_V2.OVERVIEW.FUNNEL.SERIES_LABEL'),
        values,
      },
    ],
    summaryLabel: t('REPORTS_V2.CHART.TOTAL_ANSWER_RATE'),
    summaryValue: formatPercent(answerRate, localeCode.value),
  };
});

const formatChartValue = val => formatNumber(val, localeCode.value);

const hasCallbackData = computed(() =>
  callRowsRaw.value.some(row => row.callback_within_24h !== undefined)
);

const tableColumns = computed(() => {
  const cols = [
    { key: 'time', label: t('REPORTS_V2.CONVERSATIONS.CALLS.TABLE.TIME') },
    {
      key: 'contact',
      label: t('REPORTS_V2.CONVERSATIONS.CALLS.TABLE.CONTACT'),
    },
    {
      key: 'direction',
      label: t('REPORTS_V2.CONVERSATIONS.CALLS.TABLE.DIRECTION'),
    },
    { key: 'status', label: t('REPORTS_V2.CONVERSATIONS.CALLS.TABLE.STATUS') },
  ];
  if (hasCallbackData.value) {
    cols.push({
      key: 'callback',
      label: t('REPORTS_V2.CONVERSATIONS.CALLS.TABLE.CALLBACK'),
    });
  }
  cols.push(
    {
      key: 'channel',
      label: t('REPORTS_V2.CONVERSATIONS.CALLS.TABLE.CHANNEL'),
    },
    {
      key: 'duration',
      label: t('REPORTS_V2.CONVERSATIONS.CALLS.TABLE.DURATION'),
      numeric: true,
    }
  );
  return cols;
});

const tableRows = computed(() =>
  callRowsRaw.value.map((call, idx) => {
    const phone = callPhoneNumber(call);
    const providerLabel = formatProvider(call.provider);
    const inboxLabel = call.inbox_name || '';
    let channelText = '—';
    if (inboxLabel && providerLabel) {
      channelText = `${inboxLabel} · ${providerLabel}`;
    } else if (inboxLabel || providerLabel) {
      channelText = inboxLabel || providerLabel;
    }

    let callbackState = 'none';
    let callbackText = '—';
    if (call.callback_within_24h === true) {
      callbackState = 'good';
      callbackText = t('REPORTS_V2.CONVERSATIONS.CALLS.TABLE.CALLBACK_DONE');
    } else if (call.callback_within_24h === false) {
      callbackState = 'bad';
      callbackText = t('REPORTS_V2.CONVERSATIONS.CALLS.TABLE.CALLBACK_MISSED');
    }

    const directionLabel =
      call.direction === 'outbound'
        ? t('REPORTS_V2.CONVERSATIONS.CALLS.TABLE.OUTBOUND')
        : t('REPORTS_V2.CONVERSATIONS.CALLS.TABLE.INBOUND');

    const convRef = conversationRefId(call);
    const convId = convRef ? `#${convRef}` : '';

    return {
      id: call.id ?? idx,
      time: formatDateTime(call.started_at),
      contact: call.contact_name || phone || '—',
      contactName: call.contact_name || '',
      phone,
      conversationIdLabel: convId,
      conversationUrl: conversationUrl(call),
      direction: directionLabel,
      isOutbound: call.direction === 'outbound',
      status: statusLabel(call),
      statusTone: statusToneFor(call),
      callback: callbackText,
      callbackState,
      channel: channelText,
      duration:
        call.duration_seconds !== null && call.duration_seconds !== undefined
          ? formatDurationCompact(call.duration_seconds, t)
          : '—',
    };
  })
);

const isLogPreviewTruncated = computed(() => {
  const total = toFiniteNumber(summary.value.logical_call_count);
  return tableRows.value.length > 0 && total > tableRows.value.length;
});

const tableFooterRow = computed(() => {
  if (!tableRows.value.length) return null;
  const total = toFiniteNumber(
    summary.value.logical_call_count || tableRows.value.length
  );
  const answered = toFiniteNumber(summary.value.answered_count);
  return {
    time: isLogPreviewTruncated.value
      ? t('REPORTS_V2.CONVERSATIONS.CALLS.TABLE.TOTAL_PERIOD')
      : t('REPORTS_V2.TABLE.TOTAL'),
    contact: formatNumber(total, localeCode.value),
    direction: '',
    status: formatNumber(answered, localeCode.value),
    callback: '',
    channel: '',
    duration: formatDurationCompact(
      summary.value.average_answered_duration_seconds,
      t
    ),
  };
});

const logPreviewNote = computed(() => {
  if (!isLogPreviewTruncated.value) return '';
  return t('REPORTS_V2.CONVERSATIONS.CALLS.TABLE.LOG_PREVIEW_NOTE', {
    shown: formatNumber(tableRows.value.length, localeCode.value),
    total: formatNumber(
      toFiniteNumber(summary.value.logical_call_count),
      localeCode.value
    ),
  });
});

const coverageNote = computed(() => {
  if (coverage.value.complete) return '';
  return t('REPORTS_V2.CONVERSATIONS.CALLS.TABLE.COVERAGE_NOTE', {
    sampled: formatNumber(coverage.value.sampled_calls || 0, localeCode.value),
  });
});

const exportCallsCsv = () => {
  const cols = tableColumns.value;
  const escapeCsv = val => `"${String(val ?? '').replace(/"/g, '""')}"`;
  const lines = [
    cols.map(c => escapeCsv(c.label)).join(','),
    ...tableRows.value.map(row =>
      cols.map(c => escapeCsv(row[c.key])).join(',')
    ),
  ];
  downloadCsvFile(
    generateFileName({
      type: 'calls-report',
      to: Math.floor(Date.now() / 1000),
    }),
    `\uFEFF${lines.join('\n')}`
  );
};

defineExpose({ exportCallsCsv });

const fetchReport = async () => {
  const expectedAccountId = accountId.value;
  generation += 1;
  const currentGeneration = generation;
  isLoading.value = true;
  hasError.value = false;

  try {
    const response = await StandaloneReportsAPI.getCalls({
      fromDate: effectiveFromDate.value,
      toDate: effectiveToDate.value,
      inboxId: props.inboxId || undefined,
    });
    if (
      currentGeneration !== generation ||
      accountId.value !== expectedAccountId
    ) {
      return;
    }

    report.value = response?.data?.payload || {};
    const meta = response?.data?.meta || {};
    timezone.value = meta.timezone || timezone.value;
    hasLoadedOnce.value = true;
  } catch {
    if (
      currentGeneration === generation &&
      accountId.value === expectedAccountId
    ) {
      hasError.value = true;
    }
  } finally {
    if (
      currentGeneration === generation &&
      accountId.value === expectedAccountId
    ) {
      isLoading.value = false;
    }
  }
};

watch(
  [effectiveFromDate, effectiveToDate, () => props.inboxId, accountId],
  () => {
    fetchReport();
  }
);

onMounted(() => {
  fetchReport();
});

onBeforeUnmount(() => {
  generation += 1;
});
</script>

<template>
  <div class="flex min-w-0 flex-col gap-5" data-test-id="reports-calls-v2">
    <ReportPeriodToolbar
      v-if="!props.embedded"
      v-model:preset="preset"
      v-model:from-date="customFrom"
      v-model:to-date="customTo"
      :title="t('REPORTS_V2.CONVERSATIONS.CALLS.TITLE')"
    >
      <template #actions>
        <Button
          variant="outline"
          color="slate"
          size="sm"
          icon="i-lucide-download"
          :label="t('REPORTS_V2.EXPORT_CSV')"
          data-test-id="calls-export-button"
          @click="exportCallsCsv"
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
      data-test-id="calls-charts-grid"
    >
      <div class="flex min-w-0 flex-col gap-2">
        <div v-if="hasHourlyData" class="flex items-center justify-end">
          <DsSegmented
            v-model="chartMode"
            :options="chartModeOptions"
            :label="t('REPORTS_V2.CONVERSATIONS.CALLS.CHART.MODE_ARIA')"
            data-test-id="calls-chart-mode-segmented"
          />
        </div>
        <DsChartFrame
          :title="chartConfig.title"
          :subtitle="comparisonText"
          kind="executive-bars"
          :show-table-toggle="false"
          :labels="chartConfig.labels"
          :series="chartConfig.series"
          :overlay="chartConfig.overlay"
          :category-label="chartConfig.categoryLabel"
          :format-value="formatChartValue"
          :loading="isLoading"
          :initial-loading="isInitialLoading"
          :error="hasError"
          data-test-id="calls-dynamics-chart"
          @retry="fetchReport"
        />
      </div>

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
        :format-value="formatChartValue"
        :loading="isLoading"
        :initial-loading="isInitialLoading"
        :error="hasError"
        data-test-id="calls-funnel-chart"
        @retry="fetchReport"
      />
    </div>

    <DsCard :padded="false" data-test-id="calls-log-section">
      <template #header>
        <div class="flex min-w-0 flex-wrap items-center gap-3">
          <h2 class="m-0 text-sm font-semibold leading-5 text-n-slate-12">
            {{ t('REPORTS_V2.CONVERSATIONS.CALLS.TABLE.TITLE') }}
          </h2>
          <DsStatusDot
            v-if="logPreviewNote"
            status="info"
            :label="logPreviewNote"
            data-test-id="calls-log-preview-note"
          />
          <DsStatusDot
            v-if="coverageNote"
            status="warn"
            :label="coverageNote"
          />
        </div>
      </template>

      <ReportTableSkeleton v-if="isInitialLoading" :columns="tableColumns" />
      <DsState
        v-else-if="hasError && !tableRows.length"
        state="error"
        compact
        @retry="fetchReport"
      />
      <div
        v-else
        class="min-h-[248px] transition-opacity duration-150"
        :class="{ 'opacity-60': isLoading }"
      >
        <DsTable
          :columns="tableColumns"
          :rows="tableRows"
          :footer-row="tableFooterRow"
          row-key="id"
          :caption="t('REPORTS_V2.CONVERSATIONS.CALLS.TABLE.TITLE')"
          :empty-text="t('REPORTS_V2.CONVERSATIONS.CALLS.TABLE.EMPTY')"
        >
          <template #cell-contact="{ row }">
            <div class="flex flex-col gap-0.5">
              <div class="flex items-center gap-2">
                <span class="font-medium text-n-slate-12">
                  {{ row.contact }}
                </span>
                <router-link
                  v-if="row.conversationUrl"
                  :to="row.conversationUrl"
                  class="text-xs font-medium tabular-nums text-n-brand hover:underline"
                >
                  {{ row.conversationIdLabel }}
                </router-link>
              </div>
              <span
                v-if="row.contactName && row.phone"
                class="text-xs tabular-nums text-n-slate-11"
              >
                {{ row.phone }}
              </span>
            </div>
          </template>

          <template #cell-direction="{ row }">
            <span
              class="inline-flex items-center gap-1.5 text-xs text-n-slate-11"
            >
              <span
                class="size-3.5 shrink-0"
                :class="
                  row.isOutbound
                    ? 'i-lucide-phone-outgoing text-n-blue-11'
                    : 'i-lucide-phone-incoming text-n-teal-11'
                "
                aria-hidden="true"
              />
              <span>{{ row.direction }}</span>
            </span>
          </template>

          <template #cell-status="{ row }">
            <DsStatusDot :status="row.statusTone" :label="row.status" />
          </template>

          <template #cell-callback="{ row }">
            <DsStatusDot
              v-if="row.callbackState !== 'none'"
              :status="row.callbackState"
              :label="row.callback"
            />
            <span v-else class="text-n-slate-11">{{ row.callback }}</span>
          </template>
        </DsTable>
      </div>
    </DsCard>
  </div>
</template>

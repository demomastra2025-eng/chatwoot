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
import { usePromptInspectorAccess } from 'dashboard/composables/captain/usePromptInspectorAccess';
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

import ReportPeriodToolbar from './components/ReportPeriodToolbar.vue';
import ReportTableSkeleton from './components/ReportTableSkeleton.vue';
import {
  buildCoherentFunnelValues,
  clampPercent,
  computeReportPeriods,
  formatComparisonWindow,
  formatCurrencyKzt,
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

const CLASSIFICATION_STATES = [
  'completed',
  'pending',
  'processing',
  'failed',
  'insufficient_context',
  'unclassified',
];

const { t, locale } = useI18n();
const { canInspectPrompts } = usePromptInspectorAccess();
const instance = getCurrentInstance();
const route = useRoute();
const accountId = computed(() => String(route?.params?.accountId || ''));
const localeCode = computed(() => resolveLocaleCode(locale.value));

const preset = ref('30d');
const customFrom = ref('');
const customTo = ref('');
const selectedAssistantId = ref('all');
const tableMode = ref(canInspectPrompts.value ? 'agents' : 'reasons');

const report = ref({});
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
  const fromMeta = report.value?.meta?.timezone;
  return isValidTimeZone(fromMeta) ? fromMeta : '';
});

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

const isInitialLoading = computed(
  () => isLoading.value && !hasLoadedOnce.value
);

const totals = computed(() => report.value.totals || {});
const benefitSummary = computed(() => report.value.benefit?.summary || {});
const nightWeekend = computed(() => report.value.benefit?.night_weekend || {});
const agentRowsRaw = computed(() => report.value.agent_breakdown || []);
const reasonsRaw = computed(() => {
  const base = report.value.reasons || [];
  if (base.length > 0) return base;
  return (report.value.benefit?.escalation_reasons || []).map(r => ({
    type: 'handoff',
    reason_id: r.reason_id,
    label: r.label,
    count: r.count,
    share_percent: r.share_percent,
  }));
});

const formatAgentName = item => {
  if (item?.name) return item.name;
  const id = item?.assistant_id ?? item?.id;
  return id ? t('REPORTS_V2.AI.DELETED_AGENT', { id }) : '—';
};

const agentOptions = computed(() => {
  const options = [{ value: 'all', label: t('REPORTS_V2.AI.ALL_AGENTS') }];
  const seen = new Set();

  (report.value.agents || []).forEach(agent => {
    const value = String(agent.id);
    seen.add(value);
    options.push({ value, label: formatAgentName(agent) });
  });

  agentRowsRaw.value.forEach(row => {
    const value = String(row.assistant_id);
    if (!row.assistant_id || seen.has(value)) return;
    seen.add(value);
    options.push({ value, label: formatAgentName(row) });
  });

  return options;
});

const selectedAgentLabel = computed(() => {
  const match = agentOptions.value.find(
    opt => opt.value === selectedAssistantId.value
  );
  return match?.label || t('REPORTS_V2.AI.ALL_AGENTS');
});

const statItems = computed(() => {
  const convCount = Number(
    benefitSummary.value.ai_conversations_count ??
      totals.value.conversation_count ??
      0
  );
  const msgCount = Number(
    benefitSummary.value.ai_messages_count ?? totals.value.message_count ?? 0
  );
  const resolvedCount = Number(
    benefitSummary.value.ai_resolved_count ?? totals.value.completion_count ?? 0
  );
  const handoffCount = Number(
    benefitSummary.value.ai_handoff_count ?? totals.value.handoff_count ?? 0
  );
  const hasUniqueResolved = hasNumericField(
    benefitSummary.value,
    'ai_resolved_conversations_count'
  );
  const uniqueResolvedCount = hasUniqueResolved
    ? toFiniteNumber(benefitSummary.value.ai_resolved_conversations_count)
    : resolvedCount;
  const outcomeDenom =
    resolvedCount + handoffCount > 0 ? resolvedCount + handoffCount : convCount;
  let closedPct = 0;
  if (hasNumericField(benefitSummary.value, 'ai_autonomous_percent')) {
    closedPct = clampPercent(benefitSummary.value.ai_autonomous_percent);
  } else if (hasUniqueResolved) {
    closedPct = safePercent(uniqueResolvedCount, convCount);
  } else {
    closedPct = clampPercent(
      benefitSummary.value.ai_closed_percent ??
        safePercent(resolvedCount, outcomeDenom)
    );
  }

  const afterHoursCount = Number(
    nightWeekend.value.after_hours_conversations_count ?? 0
  );
  const afterHoursShare = Number(
    nightWeekend.value.after_hours_share_percent ??
      safePercent(afterHoursCount, convCount)
  );
  const weekendCount = Number(
    nightWeekend.value.weekend_conversations_count ?? 0
  );

  const minsPerConv = Number(
    benefitSummary.value.minutes_per_conversation ?? 4
  );
  const autonomousResolvedCount = Number(
    benefitSummary.value.ai_resolved_conversations_count ??
      benefitSummary.value.ai_resolved_count ??
      totals.value.completion_count ??
      0
  );
  const savedMinutes = Number(
    benefitSummary.value.saved_minutes ?? autonomousResolvedCount * minsPerConv
  );

  const aiBookings = Number(benefitSummary.value.ai_bookings_count || 0);
  const aiDeals = Number(benefitSummary.value.ai_won_deals_count || 0);
  const aiRevenueKzt = Number(benefitSummary.value.ai_revenue_kzt || 0);
  const hasCommercialOutcomes =
    aiRevenueKzt > 0 || aiBookings > 0 || aiDeals > 0;

  const items = [
    {
      key: 'closed_by_ai',
      label: t('REPORTS_V2.AI.STATS.CLOSED_BY_AI'),
      value: formatPercent(closedPct, localeCode.value),
      note: t('REPORTS_V2.AI.STATS.CLOSED_NOTE', {
        resolved: formatNumber(uniqueResolvedCount, localeCode.value),
        messages: formatNumber(msgCount, localeCode.value),
      }),
    },
    {
      key: 'after_hours',
      label: t('REPORTS_V2.AI.STATS.AFTER_HOURS'),
      value: formatNumber(afterHoursCount, localeCode.value),
      note: t('REPORTS_V2.AI.STATS.AFTER_HOURS_NOTE', {
        share: formatPercent(afterHoursShare, localeCode.value),
        weekend: formatNumber(weekendCount, localeCode.value),
      }),
    },
    {
      key: 'saved_time',
      label: t('REPORTS_V2.AI.STATS.SAVED_TIME'),
      value:
        savedMinutes > 0
          ? formatDurationCompact(savedMinutes * 60, t)
          : formatNumber(0, localeCode.value),
      note: t('REPORTS_V2.AI.STATS.SAVED_TIME_NOTE', {
        minutes: formatNumber(minsPerConv, localeCode.value),
        conversations: formatNumber(autonomousResolvedCount, localeCode.value),
      }),
    },
  ];

  if (hasCommercialOutcomes) {
    items.push({
      key: 'ai_revenue',
      label: t('REPORTS_V2.AI.STATS.AI_REVENUE'),
      value: formatCurrencyKzt(aiRevenueKzt, localeCode.value),
      note: t('REPORTS_V2.AI.STATS.AI_OUTCOMES_NOTE', {
        bookings: formatNumber(aiBookings, localeCode.value),
        deals: formatNumber(aiDeals, localeCode.value),
      }),
    });
  } else {
    items.push({
      key: 'handoffs',
      label: t('REPORTS_V2.AI.STATS.HANDOFFS'),
      value: formatNumber(handoffCount, localeCode.value),
      note: t('REPORTS_V2.AI.STATS.HANDOFFS_NOTE', {
        conversations: formatNumber(convCount, localeCode.value),
      }),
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

const formatDateShort = isoDate => {
  if (!isoDate) return '—';
  const parsed = new Date(`${isoDate}T12:00:00Z`);
  return Number.isNaN(parsed.getTime())
    ? String(isoDate)
    : shortDateFormatter.value.format(parsed);
};

const chartConfig = computed(() => {
  const dailySeries = report.value.benefit?.daily_series;
  const rows =
    Array.isArray(dailySeries) && dailySeries.length > 0
      ? dailySeries
      : report.value.series || [];

  const labels = rows.map(pt => formatDateShort(pt.date));
  const autonomousVals = rows.map(pt =>
    toFiniteNumber(
      pt.autonomous_resolved_count ??
        pt.resolved_count ??
        pt.completion_count ??
        0
    )
  );
  const handoffVals = rows.map(pt => toFiniteNumber(pt.handoff_count ?? 0));
  const messageVals = rows.map(pt =>
    toFiniteNumber(pt.messages_count ?? pt.message_count ?? 0)
  );
  const hasMessages = rows.some(
    pt =>
      hasNumericField(pt, 'messages_count') ||
      hasNumericField(pt, 'message_count')
  );

  return {
    labels,
    series: rows.length
      ? [
          {
            key: 'resolved',
            label: t('REPORTS_V2.AI.CHART.RESOLVED_SERIES'),
            values: autonomousVals,
          },
          {
            key: 'handoffs',
            label: t('REPORTS_V2.AI.CHART.HANDOFF_SERIES'),
            values: handoffVals,
          },
        ]
      : [],
    secondary:
      rows.length && hasMessages
        ? {
            key: 'messages',
            label: t('REPORTS_V2.AI.CHART.MESSAGES_SECONDARY'),
            values: messageVals,
          }
        : null,
  };
});

const funnelChartConfig = computed(() => {
  const convCount = toFiniteNumber(
    benefitSummary.value.ai_conversations_count ??
      totals.value.conversation_count
  );
  const hasUniqueResolved = hasNumericField(
    benefitSummary.value,
    'ai_resolved_conversations_count'
  );
  const hasUniqueClassified = hasNumericField(
    benefitSummary.value,
    'ai_classified_conversations_count'
  );
  const uniqueResolved = hasUniqueResolved
    ? toFiniteNumber(benefitSummary.value.ai_resolved_conversations_count)
    : Math.min(
        convCount,
        toFiniteNumber(
          benefitSummary.value.ai_resolved_count ??
            totals.value.completion_count
        )
      );

  if (hasUniqueClassified) {
    const uniqueClassified = toFiniteNumber(
      benefitSummary.value.ai_classified_conversations_count
    );
    const values = buildCoherentFunnelValues([
      convCount,
      uniqueClassified,
      uniqueResolved,
    ]);
    const autonomyRate = hasNumericField(
      benefitSummary.value,
      'ai_autonomous_percent'
    )
      ? clampPercent(benefitSummary.value.ai_autonomous_percent)
      : safePercent(values[2], values[0]);
    return {
      title: t('REPORTS_V2.AI.FUNNEL.TITLE'),
      subtitle: comparisonText.value,
      labels: [
        t('REPORTS_V2.AI.FUNNEL.DIALOGS'),
        t('REPORTS_V2.AI.FUNNEL.CLASSIFIED'),
        t('REPORTS_V2.AI.FUNNEL.RESOLVED'),
      ],
      series: [
        {
          key: 'ai_funnel',
          label: t('REPORTS_V2.OVERVIEW.FUNNEL.SERIES_LABEL'),
          values,
        },
      ],
      summaryLabel: t('REPORTS_V2.CHART.TOTAL_AUTONOMY'),
      summaryValue: formatPercent(autonomyRate, localeCode.value),
    };
  }

  const values = buildCoherentFunnelValues([convCount, uniqueResolved]);
  const autonomyRate = hasNumericField(
    benefitSummary.value,
    'ai_autonomous_percent'
  )
    ? clampPercent(benefitSummary.value.ai_autonomous_percent)
    : safePercent(values[1], values[0]);
  return {
    title: t('REPORTS_V2.AI.FUNNEL.TITLE'),
    subtitle: comparisonText.value,
    labels: [
      t('REPORTS_V2.AI.FUNNEL.DIALOGS'),
      t('REPORTS_V2.AI.FUNNEL.RESOLVED'),
    ],
    series: [
      {
        key: 'ai_funnel',
        label: t('REPORTS_V2.OVERVIEW.FUNNEL.SERIES_LABEL'),
        values,
      },
    ],
    summaryLabel: t('REPORTS_V2.CHART.TOTAL_AUTONOMY'),
    summaryValue: formatPercent(autonomyRate, localeCode.value),
  };
});

const formatChartValue = val => formatNumber(val, localeCode.value);

const tableModeOptions = computed(() => [
  ...(canInspectPrompts.value
    ? [{ value: 'agents', label: t('REPORTS_V2.AI.TABLE.MODE_AGENTS') }]
    : []),
  { value: 'reasons', label: t('REPORTS_V2.AI.TABLE.MODE_REASONS') },
  { value: 'quality', label: t('REPORTS_V2.AI.TABLE.MODE_QUALITY') },
]);

watch(canInspectPrompts, allowed => {
  if (!allowed) {
    selectedAssistantId.value = 'all';
    if (tableMode.value === 'agents') tableMode.value = 'reasons';
  }
});

const agentColumns = computed(() => [
  { key: 'agent', label: t('REPORTS_V2.AI.TABLE.AGENT') },
  {
    key: 'conversations',
    label: t('REPORTS_V2.AI.TABLE.CONVERSATIONS'),
    numeric: true,
  },
  {
    key: 'messages',
    label: t('REPORTS_V2.AI.TABLE.MESSAGES'),
    numeric: true,
  },
  {
    key: 'resolved',
    label: t('REPORTS_V2.AI.TABLE.RESOLVED'),
    numeric: true,
  },
  {
    key: 'handoffs',
    label: t('REPORTS_V2.AI.TABLE.HANDOFFS'),
    numeric: true,
  },
  {
    key: 'closureRate',
    label: t('REPORTS_V2.AI.TABLE.CLOSURE_RATE'),
    numeric: true,
  },
]);

const reasonColumns = computed(() => [
  { key: 'reason', label: t('REPORTS_V2.AI.TABLE.REASON') },
  { key: 'outcomeType', label: t('REPORTS_V2.AI.TABLE.OUTCOME_TYPE') },
  { key: 'count', label: t('REPORTS_V2.AI.TABLE.COUNT'), numeric: true },
  { key: 'share', label: t('REPORTS_V2.AI.TABLE.SHARE'), numeric: true },
]);

const qualityColumns = computed(() => [
  {
    key: 'classificationState',
    label: t('REPORTS_V2.AI.TABLE.CLASSIFICATION_STATE'),
  },
  { key: 'stateStatus', label: t('REPORTS_V2.AI.TABLE.STATE_STATUS') },
  { key: 'count', label: t('REPORTS_V2.AI.TABLE.COUNT'), numeric: true },
]);

const agentTableRows = computed(() =>
  agentRowsRaw.value.map((row, idx) => {
    const convs = Number(row.conversation_count || 0);
    const msgs = Number(row.message_count || 0);
    const comp = Number(row.completion_count || 0);
    const hand = Number(row.handoff_count || 0);
    const denom = comp + hand > 0 ? comp + hand : convs;
    const rate = safePercent(comp, denom);
    return {
      id: row.assistant_id ?? `agent-${idx}`,
      agent: formatAgentName(row),
      conversationsRaw: convs,
      messagesRaw: msgs,
      resolvedRaw: comp,
      handoffsRaw: hand,
      conversations: formatNumber(convs, localeCode.value),
      messages: formatNumber(msgs, localeCode.value),
      resolved: formatNumber(comp, localeCode.value),
      handoffs: formatNumber(hand, localeCode.value),
      closureRatePercent: rate,
      closureRate: formatPercent(rate, localeCode.value),
    };
  })
);

const reasonTableRows = computed(() => {
  const totalCount = reasonsRaw.value.reduce(
    (acc, r) => acc + Number(r.count || 0),
    0
  );
  return reasonsRaw.value.map((row, idx) => {
    const cnt = Number(row.count || 0);
    const sharePct = Number(row.share_percent ?? safePercent(cnt, totalCount));
    const isHandoff = row.type === 'handoff';
    return {
      id: `${row.assistant_id || 'all'}-${row.type}-${row.reason_id || idx}`,
      reason: row.label || row.reason_id || '—',
      outcomeTone: isHandoff ? 'warn' : 'good',
      outcomeType: isHandoff
        ? t('REPORTS_V2.AI.TABLE.TYPE_HANDOFF')
        : t('REPORTS_V2.AI.TABLE.TYPE_COMPLETION'),
      countRaw: cnt,
      count: formatNumber(cnt, localeCode.value),
      sharePercent: clampPercent(sharePct),
      share: formatPercent(clampPercent(sharePct), localeCode.value),
    };
  });
});

const qualityTableRows = computed(() => {
  const counts = totals.value.classification_counts || {};
  return CLASSIFICATION_STATES.map(stateKey => {
    const cnt = Number(counts[stateKey] || 0);
    let tone = 'neutral';
    if (stateKey === 'completed') tone = 'good';
    else if (stateKey === 'failed') tone = 'bad';
    else if (stateKey !== 'unclassified') tone = 'warn';

    const stateLabel = t(
      `REPORTS_V2.AI.TABLE.STATES.${stateKey.toUpperCase()}`
    );
    return {
      id: `state-${stateKey}`,
      stateKey,
      classificationState: stateLabel,
      statusTone: tone,
      stateStatus: stateLabel,
      countRaw: cnt,
      count: formatNumber(cnt, localeCode.value),
    };
  });
});

const activeColumns = computed(() => {
  if (tableMode.value === 'reasons') return reasonColumns.value;
  if (tableMode.value === 'quality') return qualityColumns.value;
  return agentColumns.value;
});

const activeRows = computed(() => {
  if (tableMode.value === 'reasons') return reasonTableRows.value;
  if (tableMode.value === 'quality') return qualityTableRows.value;
  return agentTableRows.value;
});

const activeTableTitle = computed(() => {
  if (tableMode.value === 'reasons') {
    return t('REPORTS_V2.AI.TABLE.REASONS_TITLE');
  }
  if (tableMode.value === 'quality') {
    return t('REPORTS_V2.AI.TABLE.QUALITY_TITLE');
  }
  return t('REPORTS_V2.AI.TABLE.AGENTS_TITLE');
});

const activeEmptyText = computed(() =>
  tableMode.value === 'reasons'
    ? t('REPORTS_V2.AI.TABLE.EMPTY_REASONS')
    : t('REPORTS_V2.AI.TABLE.EMPTY_AGENTS')
);

const activeFooterRow = computed(() => {
  const rows = activeRows.value;
  if (!rows.length) return null;

  if (tableMode.value === 'reasons') {
    const totalCnt = rows.reduce((sum, r) => sum + (r.countRaw || 0), 0);
    return {
      reason: t('REPORTS_V2.TABLE.TOTAL'),
      outcomeType: '',
      count: formatNumber(totalCnt, localeCode.value),
      share: formatPercent(totalCnt > 0 ? 100 : 0, localeCode.value),
    };
  }

  if (tableMode.value === 'quality') {
    const totalCnt = rows.reduce((sum, r) => sum + (r.countRaw || 0), 0);
    return {
      classificationState: t('REPORTS_V2.TABLE.TOTAL'),
      stateStatus: '',
      count: formatNumber(totalCnt, localeCode.value),
    };
  }

  const summedConvs = rows.reduce(
    (sum, r) => sum + (r.conversationsRaw || 0),
    0
  );
  const hasCanonicalConvs =
    hasNumericField(benefitSummary.value, 'ai_conversations_count') ||
    hasNumericField(totals.value, 'conversation_count');
  const totalConvs = hasCanonicalConvs
    ? toFiniteNumber(
        benefitSummary.value.ai_conversations_count ??
          totals.value.conversation_count
      )
    : summedConvs;
  const totalMsgs = rows.reduce((sum, r) => sum + (r.messagesRaw || 0), 0);
  const totalResolved = rows.reduce((sum, r) => sum + (r.resolvedRaw || 0), 0);
  const totalHandoffs = rows.reduce((sum, r) => sum + (r.handoffsRaw || 0), 0);
  const denom =
    totalResolved + totalHandoffs > 0
      ? totalResolved + totalHandoffs
      : totalConvs;
  return {
    agent: t('REPORTS_V2.TABLE.TOTAL'),
    conversations: formatNumber(totalConvs, localeCode.value),
    messages: formatNumber(totalMsgs, localeCode.value),
    resolved: formatNumber(totalResolved, localeCode.value),
    handoffs: formatNumber(totalHandoffs, localeCode.value),
    closureRate: formatPercent(
      safePercent(totalResolved, denom),
      localeCode.value
    ),
  };
});

const exportAiCsv = () => {
  const cols = activeColumns.value;
  const escapeCsv = val => `"${String(val ?? '').replace(/"/g, '""')}"`;
  const lines = [
    cols.map(c => escapeCsv(c.label)).join(','),
    ...activeRows.value.map(row =>
      cols.map(c => escapeCsv(row[c.key])).join(',')
    ),
  ];
  downloadCsvFile(
    generateFileName({
      type: `ai-benefit-${tableMode.value}`,
      to: periods.value.until,
    }),
    `\uFEFF${lines.join('\n')}`
  );
};

const fetchReport = async () => {
  const expectedAccountId = accountId.value;
  generation += 1;
  const currentGeneration = generation;
  isLoading.value = true;
  hasError.value = false;

  try {
    const response = await StandaloneReportsAPI.getAiAgents({
      fromDate: periods.value.fromDate,
      toDate: periods.value.toDate,
      assistantId:
        selectedAssistantId.value === 'all'
          ? undefined
          : selectedAssistantId.value,
      includeBenefit: true,
    });
    if (
      currentGeneration !== generation ||
      accountId.value !== expectedAccountId
    ) {
      return;
    }

    report.value = response?.data?.payload || {};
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

watch(accountId, () => {
  selectedAssistantId.value = 'all';
  hasLoadedOnce.value = false;
  report.value = {};
  fetchReport();
});

watch([preset, customFrom, customTo, selectedAssistantId], () => {
  fetchReport();
});

onMounted(() => {
  fetchReport();
});

onBeforeUnmount(() => {
  generation += 1;
});
</script>

<template>
  <div class="flex min-w-0 flex-col gap-5 pb-8" data-test-id="reports-ai-v2">
    <ReportPeriodToolbar
      v-model:preset="preset"
      v-model:from-date="customFrom"
      v-model:to-date="customTo"
      :title="t('REPORTS_V2.AI.TITLE')"
    >
      <template v-if="canInspectPrompts" #filters>
        <SelectMenu
          v-model="selectedAssistantId"
          :options="agentOptions"
          :label="selectedAgentLabel"
          variant="outline"
          size="sm"
          sub-menu-position="bottom"
          sub-menu-align="start"
          data-test-id="ai-agent-select"
        />
      </template>

      <template #actions>
        <Button
          variant="outline"
          color="slate"
          size="sm"
          icon="i-lucide-download"
          :label="t('REPORTS_V2.EXPORT_CSV')"
          data-test-id="ai-export-button"
          @click="exportAiCsv"
        />
      </template>
    </ReportPeriodToolbar>

    <DsState
      v-if="hasError && !hasLoadedOnce"
      state="error"
      role="alert"
      @retry="fetchReport"
    />

    <template v-else>
      <DsStatGroup
        variant="cards"
        reserve-space
        :items="statItems"
        class="transition-opacity duration-150"
        :class="{ 'opacity-60': isLoading && hasLoadedOnce }"
        data-testid="ai-report-totals"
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
        data-test-id="ai-charts-grid"
      >
        <DsChartFrame
          :title="t('REPORTS_V2.AI.CHART.TITLE')"
          :subtitle="t('REPORTS_V2.AI.CHART.SUBTITLE')"
          kind="line"
          :show-table-toggle="false"
          :labels="chartConfig.labels"
          :series="chartConfig.series"
          :secondary="chartConfig.secondary"
          :category-label="t('REPORTS_V2.CONVERSATIONS.TABLE.DATE')"
          :format-value="formatChartValue"
          :loading="isLoading"
          :initial-loading="isInitialLoading"
          :error="hasError"
          data-test-id="ai-dynamics-chart"
          @retry="fetchReport"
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
          :category-label="t('REPORTS_V2.CHART.STAGE_COLUMN')"
          :format-value="formatChartValue"
          :loading="isLoading"
          :initial-loading="isInitialLoading"
          :error="hasError"
          data-test-id="ai-funnel-chart"
          @retry="fetchReport"
        />
      </div>

      <DsCard :padded="false" data-test-id="ai-table-section">
        <template #header>
          <div class="flex min-w-0 flex-col gap-0.5">
            <h2 class="m-0 text-sm font-semibold leading-5 text-n-slate-12">
              {{ activeTableTitle }}
            </h2>
            <p class="m-0 text-xs text-n-slate-11">
              {{ t('REPORTS_V2.AI.COUNTING_NOTE') }}
            </p>
          </div>
        </template>

        <template #actions>
          <DsSegmented
            v-model="tableMode"
            :options="tableModeOptions"
            :label="t('REPORTS_V2.AI.TABLE.MODE_ARIA')"
            data-test-id="ai-table-mode-segmented"
          />
        </template>

        <ReportTableSkeleton v-if="isInitialLoading" :columns="activeColumns" />
        <div
          v-else
          class="min-h-[248px] transition-opacity duration-150"
          :class="{ 'opacity-60': isLoading }"
        >
          <DsTable
            :columns="activeColumns"
            :rows="activeRows"
            :footer-row="activeFooterRow"
            row-key="id"
            :caption="activeTableTitle"
            :empty-text="activeEmptyText"
          >
            <template #cell-closureRate="{ row }">
              <DsMeter
                :value="row.closureRatePercent"
                :formatted-value="row.closureRate"
                align="end"
                :label="t('REPORTS_V2.AI.TABLE.CLOSURE_RATE')"
              />
            </template>

            <template #cell-outcomeType="{ row }">
              <DsStatusDot :status="row.outcomeTone" :label="row.outcomeType" />
            </template>

            <template #cell-share="{ row }">
              <DsMeter
                :value="row.sharePercent"
                :formatted-value="row.share"
                align="end"
                tone="slate"
                :label="t('REPORTS_V2.AI.TABLE.SHARE')"
              />
            </template>

            <template #cell-stateStatus="{ row }">
              <DsStatusDot :status="row.statusTone" :label="row.stateStatus" />
            </template>

            <template #cell-count="{ row }">
              <span
                v-if="row.stateKey"
                :data-testid="`classification-${row.stateKey}`"
                class="tabular-nums"
              >
                {{ row.count }}
              </span>
              <span v-else class="tabular-nums">{{ row.count }}</span>
            </template>
          </DsTable>
        </div>
      </DsCard>
    </template>
  </div>
</template>

<script setup>
import { computed, onBeforeUnmount, onMounted, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import { useRoute } from 'vue-router';
import { format } from 'date-fns';

import { FEATURE_FLAGS } from 'dashboard/featureFlags';
import { useMapGetter } from 'dashboard/composables/store';
import { normalizePayload } from 'dashboard/stores/crm/shared';
import {
  downloadCsvFile,
  generateFileName,
} from 'dashboard/helper/downloadHelper';
import ReportsAPI from 'dashboard/api/reports';
import StandaloneReportsAPI from 'dashboard/api/standaloneReports';
import CrmReportsAPI from 'dashboard/api/crm/reports';
import CrmPipelinesAPI from 'dashboard/api/crm/pipelines';

import DsCard from 'dashboard/components-next/ds/DsCard.vue';
import DsStatGroup from 'dashboard/components-next/ds/DsStatGroup.vue';
import DsChartFrame from 'dashboard/components-next/ds/DsChartFrame.vue';
import DsMeter from 'dashboard/components-next/ds/DsMeter.vue';
import DsTable from 'dashboard/components-next/ds/DsTable.vue';
import DsState from 'dashboard/components-next/ds/DsState.vue';
import DsSegmented from 'dashboard/components-next/ds/DsSegmented.vue';
import DsStatusDot from 'dashboard/components-next/ds/DsStatusDot.vue';
import SelectMenu from 'dashboard/components-next/selectmenu/SelectMenu.vue';
import Button from 'dashboard/components-next/button/Button.vue';
import ReportPeriodToolbar from './components/ReportPeriodToolbar.vue';
import ReportTableSkeleton from './components/ReportTableSkeleton.vue';

import {
  buildCoherentFunnelValues,
  clampPercent,
  computeReportPeriods,
  formatComparisonWindow,
  formatCurrencyKzt,
  formatDeltaBadge,
  formatDurationCompact,
  formatMinorCurrency,
  formatNumber,
  formatPercent,
  formatReportSourceLabel,
  hasNumericField,
  diffIsoDays,
  resolveAccountTimezone,
  resolveLocaleCode,
  safePercent,
  shiftIsoDate,
  toFiniteNumber,
} from './helpers/reportV2Helper';

const { t, locale } = useI18n();
const route = useRoute();

const isFeatureEnabledonAccount = useMapGetter(
  'accounts/isFeatureEnabledonAccount'
);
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

const hasCrmDeals = computed(() =>
  Boolean(
    isFeatureEnabledonAccount.value?.(accountId.value, FEATURE_FLAGS.CRM_DEALS)
  )
);
const hasScheduling = computed(() =>
  Boolean(
    isFeatureEnabledonAccount.value?.(
      accountId.value,
      FEATURE_FLAGS.SCHEDULING || 'scheduling'
    )
  )
);

const preset = ref('30d');
const customFrom = ref(
  format(new Date(Date.now() - 29 * 86_400_000), 'yyyy-MM-dd')
);
const customTo = ref(format(new Date(), 'yyyy-MM-dd'));
const selectedPipelineId = ref('all');
const tableMode = ref('sources');
const clinicSlice = ref('doctors');

const isLoading = ref(true);
const hasLoadedOnce = ref(false);
const hasError = ref(false);

const isInitialLoading = computed(
  () => isLoading.value && !hasLoadedOnce.value
);

const pipelines = ref([]);
const leadsCurrent = ref({});
const leadsPrevious = ref({});
const crmCurrent = ref({});
const crmPrevious = ref({});
const endToEndData = ref({});
const endToEndPrevious = ref({});
const inquiriesSeriesCurrent = ref([]);
const inquiriesSeriesPrevious = ref([]);

let requestGeneration = 0;

watch(hasCrmDeals, enabled => {
  if (!enabled && tableMode.value === 'discipline') {
    tableMode.value = 'sources';
  }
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

const pipelineOptions = computed(() => [
  { value: 'all', label: t('REPORTS_V2.SALES.ALL_PIPELINES') },
  ...pipelines.value.map(pipeline => ({
    value: String(pipeline.id),
    label: pipeline.name,
  })),
]);

const selectedPipelineLabel = computed(() => {
  const match = pipelineOptions.value.find(
    opt => opt.value === selectedPipelineId.value
  );
  return match ? match.label : t('REPORTS_V2.SALES.ALL_PIPELINES');
});

const crmSummary = computed(() => crmCurrent.value?.summary || {});
const prevCrmSummary = computed(() => crmPrevious.value?.summary || {});
const crmCurrency = computed(() => crmSummary.value.currency || 'KZT');

const stuckDealsCount = computed(() => {
  if (!hasCrmDeals.value) return 0;
  const fromSummary =
    crmSummary.value.dealsWithoutNextActionCount ??
    crmSummary.value.deals_without_next_action_count;
  if (fromSummary !== undefined && fromSummary !== null) {
    return Number(fromSummary);
  }
  return Number(crmSummary.value.overdueDealsCount || 0);
});

const extractLeadMetrics = payload => {
  const appt = payload?.appointment_conversion || {};
  const scheduleStats = appt.schedule_breakdown || {};
  const refSummary = payload?.referrals?.meta_ads_summary || {};
  const refEvents = toFiniteNumber(payload?.referrals?.event_count);
  const formEvents = toFiniteNumber(payload?.form_submissions?.event_count);

  const allFunnel = appt.all_contacts_funnel || {};
  const hasAllFunnelCohort =
    hasNumericField(allFunnel, 'contacts_count') &&
    hasNumericField(allFunnel, 'booked_contacts_count') &&
    hasNumericField(allFunnel, 'attended_contacts_count');
  const hasApptCohort =
    hasNumericField(appt, 'leads_count') &&
    hasNumericField(appt, 'booked_leads_count') &&
    hasNumericField(appt, 'attended_leads_count');
  const hasCohort = hasAllFunnelCohort || hasApptCohort;

  const contactsCount = hasAllFunnelCohort
    ? toFiniteNumber(allFunnel.contacts_count)
    : toFiniteNumber(allFunnel.contacts_count ?? appt.leads_count);
  const bookedLeads = hasAllFunnelCohort
    ? toFiniteNumber(allFunnel.booked_contacts_count)
    : toFiniteNumber(appt.booked_leads_count);
  const attendedLeads = hasAllFunnelCohort
    ? toFiniteNumber(allFunnel.attended_contacts_count)
    : toFiniteNumber(appt.attended_leads_count);
  const inquiries = hasCohort
    ? contactsCount
    : contactsCount ||
      toFiniteNumber(refSummary.chats_count) ||
      refEvents + formEvents;

  const bookings = toFiniteNumber(
    scheduleStats.total_appointments_count ??
      appt.appointments_count ??
      (hasCohort ? bookedLeads : 0)
  );
  const attended = toFiniteNumber(
    scheduleStats.completed_count ??
      appt.attended_appointments_count ??
      (hasCohort ? attendedLeads : 0)
  );
  const answeredChats = toFiniteNumber(refSummary.answered_chats_count);
  const revenueKzt = toFiniteNumber(
    scheduleStats.completed_revenue_kzt ?? appt.completed_revenue_kzt
  );

  return {
    inquiries,
    cohortLeads: contactsCount,
    bookedLeads,
    attendedLeads,
    hasCohort,
    bookings,
    attended,
    answeredChats,
    revenueKzt,
  };
};

const mergeLeadMetricsWithE2e = (leadsPayload, e2ePayload) => {
  const base = extractLeadMetrics(leadsPayload);
  const e2eSummary = e2ePayload?.summary || {};
  const e2eAttendance = e2ePayload?.clinic_breakdown?.attendance || {};
  const e2eSrcSummary = e2ePayload?.source_attribution?.summary || {};

  const hasE2eSummaryCohort =
    hasNumericField(e2eSummary, 'leads_count') &&
    hasNumericField(e2eSummary, 'booked_leads_count') &&
    hasNumericField(e2eSummary, 'visited_leads_count');
  const hasE2eSrcCohort =
    hasNumericField(e2eSrcSummary, 'leads_count') &&
    hasNumericField(e2eSrcSummary, 'booked_leads_count') &&
    hasNumericField(e2eSrcSummary, 'visited_leads_count');

  let cohort = {
    available: false,
    leads: 0,
    booked: 0,
    visited: 0,
  };
  if (hasE2eSummaryCohort) {
    cohort = {
      available: true,
      leads: toFiniteNumber(e2eSummary.leads_count),
      booked: toFiniteNumber(e2eSummary.booked_leads_count),
      visited: toFiniteNumber(e2eSummary.visited_leads_count),
    };
  } else if (hasE2eSrcCohort) {
    cohort = {
      available: true,
      leads: toFiniteNumber(e2eSrcSummary.leads_count),
      booked: toFiniteNumber(e2eSrcSummary.booked_leads_count),
      visited: toFiniteNumber(e2eSrcSummary.visited_leads_count),
    };
  } else if (base.hasCohort) {
    cohort = {
      available: true,
      leads: base.cohortLeads,
      booked: base.bookedLeads,
      visited: base.attendedLeads,
    };
  }

  const inquiries = hasNumericField(e2eSummary, 'leads_count')
    ? toFiniteNumber(e2eSummary.leads_count)
    : base.inquiries;
  const pickNum = (pairs, fallback) => {
    const found = pairs.find(([obj, key]) => hasNumericField(obj, key));
    return found ? toFiniteNumber(found[0][found[1]]) : fallback;
  };
  const bookings = pickNum(
    [
      [e2eAttendance, 'total_appointments'],
      [e2eSummary, 'bookings_count'],
    ],
    base.bookings
  );
  const attended = pickNum(
    [
      [e2eAttendance, 'completed_count'],
      [e2eSummary, 'visits_count'],
    ],
    base.attended
  );
  const revenueKzt = pickNum(
    [
      [e2eAttendance, 'revenue_kzt'],
      [e2eSummary, 'revenue_kzt'],
    ],
    base.revenueKzt
  );

  return {
    inquiries,
    cohortLeads: cohort.leads,
    bookedLeads: cohort.booked,
    attendedLeads: cohort.visited,
    hasCohort: cohort.available,
    cohort,
    bookings,
    attended,
    answeredChats: base.answeredChats,
    revenueKzt,
    netAttendancePct:
      e2eAttendance.net_attendance_rate_percent ??
      e2eSummary.net_attendance_rate_percent ??
      null,
    lostRevenueKzt: toFiniteNumber(
      e2eAttendance.lost_revenue_kzt ?? e2eSummary.lost_revenue_kzt
    ),
  };
};

const currentLeadMetrics = computed(() =>
  mergeLeadMetricsWithE2e(leadsCurrent.value, endToEndData.value)
);
const prevLeadMetrics = computed(() =>
  mergeLeadMetricsWithE2e(leadsPrevious.value, endToEndPrevious.value)
);

const prevCaption = formatted =>
  t('REPORTS_V2.OVERVIEW.PREVIOUS_VALUE', { value: formatted });

const extractFallbackCohortWon = (summaryObj, payloadObj, fallbackWon) => {
  if (hasNumericField(summaryObj, 'createdCohortWonCount')) {
    return toFiniteNumber(summaryObj.createdCohortWonCount);
  }
  if (hasNumericField(summaryObj, 'created_cohort_won_count')) {
    return toFiniteNumber(summaryObj.created_cohort_won_count);
  }
  const sources =
    payloadObj?.sourcePerformance || payloadObj?.source_performance || [];
  if (Array.isArray(sources) && sources.length > 0) {
    const sourceDeals = sources.reduce(
      (sum, item) => sum + toFiniteNumber(item.dealCount ?? item.deal_count),
      0
    );
    if (sourceDeals > 0) {
      return sources.reduce(
        (sum, item) => sum + toFiniteNumber(item.wonCount ?? item.won_count),
        0
      );
    }
  }
  return fallbackWon;
};

const statItems = computed(() => {
  if (hasCrmDeals.value) {
    const isPipelineFiltered = selectedPipelineId.value !== 'all';
    const createdDeals = toFiniteNumber(crmSummary.value.createdDealsCount);
    const prevCreatedDeals = toFiniteNumber(
      prevCrmSummary.value.createdDealsCount
    );
    const inquiries = isPipelineFiltered
      ? currentLeadMetrics.value.inquiries
      : Math.max(currentLeadMetrics.value.inquiries, createdDeals);
    const prevInquiries = isPipelineFiltered
      ? prevLeadMetrics.value.inquiries
      : Math.max(prevLeadMetrics.value.inquiries, prevCreatedDeals);
    const wonDeals = toFiniteNumber(crmSummary.value.wonDealsCount);
    const prevWonDeals = toFiniteNumber(prevCrmSummary.value.wonDealsCount);

    const e2eSummary = endToEndData.value?.summary || {};
    const prevE2eSummary = endToEndPrevious.value?.summary || {};
    const hasCrmCohort =
      !isPipelineFiltered &&
      hasNumericField(e2eSummary, 'leads_count') &&
      hasNumericField(e2eSummary, 'won_leads_count');
    const hasPrevCrmCohort =
      !isPipelineFiltered &&
      hasNumericField(prevE2eSummary, 'leads_count') &&
      hasNumericField(prevE2eSummary, 'won_leads_count');

    let convPct = 0;
    let prevConvPct = null;
    if (hasCrmCohort) {
      convPct = safePercent(
        toFiniteNumber(e2eSummary.won_leads_count),
        toFiniteNumber(e2eSummary.leads_count)
      );
      prevConvPct = hasPrevCrmCohort
        ? safePercent(
            toFiniteNumber(prevE2eSummary.won_leads_count),
            toFiniteNumber(prevE2eSummary.leads_count)
          )
        : null;
    } else {
      const cohortWonDeals = extractFallbackCohortWon(
        crmSummary.value,
        crmCurrent.value,
        wonDeals
      );
      const prevCohortWonDeals = extractFallbackCohortWon(
        prevCrmSummary.value,
        crmPrevious.value,
        prevWonDeals
      );
      convPct = safePercent(cohortWonDeals, createdDeals);
      prevConvPct = hasNumericField(prevCrmSummary.value, 'createdDealsCount')
        ? safePercent(prevCohortWonDeals, prevCreatedDeals)
        : null;
    }

    const wonMinor = toFiniteNumber(crmSummary.value.wonAmountMinor);
    const prevWonMinor = toFiniteNumber(prevCrmSummary.value.wonAmountMinor);

    const dealsNote =
      stuckDealsCount.value > 0
        ? t('REPORTS_V2.SALES.STUCK_DEALS_NOTE', {
            count: formatNumber(stuckDealsCount.value, localeCode.value),
          })
        : prevCaption(formatNumber(prevCreatedDeals, localeCode.value));

    return [
      {
        key: 'inquiries',
        label: isPipelineFiltered
          ? t('REPORTS_V2.SALES.STATS.INQUIRIES_ACCOUNT_WIDE')
          : t('REPORTS_V2.SALES.STATS.INQUIRIES_LEADS'),
        value: formatNumber(inquiries, localeCode.value),
        delta: formatDeltaBadge(inquiries, prevInquiries, t, {
          localeCode: localeCode.value,
        }),
        note: prevCaption(formatNumber(prevInquiries, localeCode.value)),
      },
      {
        key: 'deals',
        label: t('REPORTS_V2.SALES.STATS.DEALS'),
        value: formatNumber(createdDeals, localeCode.value),
        delta: formatDeltaBadge(createdDeals, prevCreatedDeals, t, {
          localeCode: localeCode.value,
        }),
        note: dealsNote,
      },
      {
        key: 'outcomes',
        label: t('REPORTS_V2.SALES.STATS.WON_DEALS'),
        value: formatNumber(wonDeals, localeCode.value),
        delta: formatDeltaBadge(wonDeals, prevWonDeals, t, {
          localeCode: localeCode.value,
        }),
        note: prevCaption(formatNumber(prevWonDeals, localeCode.value)),
      },
      {
        key: 'conversion',
        label: t('REPORTS_V2.SALES.STATS.CONVERSION'),
        value: formatPercent(convPct, localeCode.value),
        delta:
          prevConvPct !== null
            ? formatDeltaBadge(convPct, prevConvPct, t, {
                isPercentPoint: true,
                localeCode: localeCode.value,
              })
            : null,
        note:
          prevConvPct !== null
            ? prevCaption(formatPercent(prevConvPct, localeCode.value))
            : '',
      },
      {
        key: 'revenue',
        label: t('REPORTS_V2.SALES.STATS.REVENUE'),
        value: formatMinorCurrency(
          wonMinor,
          crmCurrency.value,
          localeCode.value
        ),
        delta: formatDeltaBadge(wonMinor, prevWonMinor, t, {
          localeCode: localeCode.value,
          formatAbsolute: val =>
            formatMinorCurrency(val, crmCurrency.value, localeCode.value),
        }),
        note: prevCaption(
          formatMinorCurrency(prevWonMinor, crmCurrency.value, localeCode.value)
        ),
      },
    ];
  }

  // Account WITHOUT crm_deals (Clinic / Services / Meta Ads + Chats)
  const cur = currentLeadMetrics.value;
  const prev = prevLeadMetrics.value;
  const qualifiedCur =
    hasScheduling.value || cur.bookings > 0 ? cur.bookings : cur.answeredChats;
  const qualifiedPrev =
    hasScheduling.value || prev.bookings > 0
      ? prev.bookings
      : prev.answeredChats;
  const outcomeCur = cur.attended;
  const outcomePrev = prev.attended;
  let convCur = null;
  if (cur.cohort.available) {
    convCur = safePercent(cur.cohort.visited, cur.cohort.leads);
  } else if (!hasScheduling.value && cur.bookings === 0) {
    convCur = safePercent(qualifiedCur, cur.inquiries);
  }
  let convPrev = null;
  if (prev.cohort.available) {
    convPrev = safePercent(prev.cohort.visited, prev.cohort.leads);
  } else if (!hasScheduling.value && prev.bookings === 0) {
    convPrev = safePercent(qualifiedPrev, prev.inquiries);
  }

  return [
    {
      key: 'inquiries',
      label: t('REPORTS_V2.SALES.STATS.INQUIRIES_LEADS'),
      value: formatNumber(cur.inquiries, localeCode.value),
      delta: formatDeltaBadge(cur.inquiries, prev.inquiries, t, {
        localeCode: localeCode.value,
      }),
      note: prevCaption(formatNumber(prev.inquiries, localeCode.value)),
    },
    {
      key: 'bookings',
      label:
        hasScheduling.value || cur.bookings > 0
          ? t('REPORTS_V2.SALES.STATS.BOOKINGS')
          : t('REPORTS_V2.SALES.STATS.ANSWERED_LEADS'),
      value: formatNumber(qualifiedCur, localeCode.value),
      delta: formatDeltaBadge(qualifiedCur, qualifiedPrev, t, {
        localeCode: localeCode.value,
      }),
      note: prevCaption(formatNumber(qualifiedPrev, localeCode.value)),
    },
    {
      key: 'visits',
      label: t('REPORTS_V2.SALES.STATS.VISITS'),
      value: formatNumber(outcomeCur, localeCode.value),
      delta: formatDeltaBadge(outcomeCur, outcomePrev, t, {
        localeCode: localeCode.value,
      }),
      note: prevCaption(formatNumber(outcomePrev, localeCode.value)),
    },
    {
      key: 'conversion',
      label: t('REPORTS_V2.SALES.STATS.CONVERSION'),
      value: convCur !== null ? formatPercent(convCur, localeCode.value) : '—',
      delta:
        convCur !== null && convPrev !== null
          ? formatDeltaBadge(convCur, convPrev, t, {
              isPercentPoint: true,
              localeCode: localeCode.value,
            })
          : null,
      note:
        convPrev !== null
          ? prevCaption(formatPercent(convPrev, localeCode.value))
          : '',
    },
    {
      key: 'revenue',
      label: t('REPORTS_V2.SALES.STATS.REVENUE'),
      value: formatCurrencyKzt(cur.revenueKzt, localeCode.value),
      delta: formatDeltaBadge(cur.revenueKzt, prev.revenueKzt, t, {
        localeCode: localeCode.value,
        formatAbsolute: val => formatCurrencyKzt(val, localeCode.value),
      }),
      note: prevCaption(formatCurrencyKzt(prev.revenueKzt, localeCode.value)),
    },
  ];
});

const shortDateFormatter = computed(
  () =>
    new Intl.DateTimeFormat(localeCode.value, {
      day: 'numeric',
      month: 'short',
      ...(accountTimeZone.value ? { timeZone: accountTimeZone.value } : {}),
    })
);

const utcDateFormatter = computed(
  () =>
    new Intl.DateTimeFormat(localeCode.value, {
      day: 'numeric',
      month: 'short',
      timeZone: 'UTC',
    })
);

const formatSeriesLabel = pt => {
  if (pt?.timestamp) {
    const dt = new Date(Number(pt.timestamp) * 1000);
    if (!Number.isNaN(dt.getTime())) return shortDateFormatter.value.format(dt);
  }
  const rawDate = pt?.bucket || pt?.date || pt?.period || pt?.label;
  if (!rawDate) return '';
  const text = String(rawDate).trim();
  if (/^\d{4}-\d{2}-\d{2}$/.test(text)) {
    const dt = new Date(`${text}T12:00:00Z`);
    return Number.isNaN(dt.getTime())
      ? text
      : utcDateFormatter.value.format(dt);
  }
  const dt = new Date(text);
  return Number.isNaN(dt.getTime())
    ? text
    : shortDateFormatter.value.format(dt);
};

const extractCrmSeries = payload => {
  if (Array.isArray(payload?.series) && payload.series.length > 0) {
    return payload.series.map(pt => ({
      period: pt.period || pt.bucket || pt.date || pt.label || '',
      timestamp: pt.timestamp,
      totalCount: toFiniteNumber(
        pt.createdCount ?? pt.created_count ?? pt.createdDealsCount ?? pt.value
      ),
      wonCount: toFiniteNumber(pt.wonCount ?? pt.won_count ?? pt.wonDealsCount),
    }));
  }

  const createdRows =
    payload?.createdByPeriod || payload?.created_by_period || [];
  if (!createdRows.length) return [];

  const wonLost = payload?.wonLostByPeriod || payload?.won_lost_by_period || [];
  const buckets = new Map();
  const ensure = periodKey => {
    if (!buckets.has(periodKey)) {
      buckets.set(periodKey, {
        period: periodKey,
        createdCount: 0,
        wonCount: 0,
      });
    }
    return buckets.get(periodKey);
  };

  createdRows.forEach(item => {
    const key = String(item.period || item.date || '').slice(0, 10);
    if (!key) return;
    ensure(key).createdCount += toFiniteNumber(
      item.dealCount ??
        item.deal_count ??
        item.createdCount ??
        item.created_count
    );
  });

  wonLost.forEach(item => {
    if (String(item.outcome || '').toLowerCase() !== 'won') return;
    const key = String(item.period || '').slice(0, 10);
    if (!key) return;
    ensure(key).wonCount += toFiniteNumber(item.dealCount ?? item.deal_count);
  });

  return Array.from(buckets.values())
    .sort((a, b) => a.period.localeCompare(b.period))
    .map(b => ({
      period: b.period,
      totalCount: b.createdCount,
      wonCount: b.wonCount,
    }));
};

const isoDateForPoint = pt => {
  if (pt?.date) return String(pt.date).slice(0, 10);
  if (pt?.timestamp) {
    const dt = new Date(Number(pt.timestamp) * 1000);
    if (!Number.isNaN(dt.getTime())) {
      const parts = new Intl.DateTimeFormat('en-CA', {
        year: 'numeric',
        month: '2-digit',
        day: '2-digit',
        ...(accountTimeZone.value ? { timeZone: accountTimeZone.value } : {}),
      }).formatToParts(dt);
      const map = Object.fromEntries(parts.map(p => [p.type, p.value]));
      return `${map.year}-${map.month}-${map.day}`;
    }
  }
  return '';
};

const alignPreviousByCalendar = (curPts, prevPts, valueGetter) => {
  const prevByIso = new Map();
  prevPts.forEach(pt => {
    const iso = String(pt?.period || isoDateForPoint(pt) || '').slice(0, 10);
    if (iso && /^\d{4}-\d{2}-\d{2}$/.test(iso)) {
      prevByIso.set(iso, toFiniteNumber(valueGetter(pt)));
    }
  });
  const prevEntries = Array.from(prevByIso.entries());
  const { days, groupBy, fromDate, prevFromDate } = periods.value;
  return curPts.map((pt, idx) => {
    const curIso = String(pt?.period || isoDateForPoint(pt) || '').slice(0, 10);
    if (curIso && /^\d{4}-\d{2}-\d{2}$/.test(curIso) && prevByIso.size > 0) {
      if (groupBy === 'day') {
        const expectedPrevIso = shiftIsoDate(curIso, -days);
        return prevByIso.get(expectedPrevIso) || 0;
      }
      const offsetDays = diffIsoDays(fromDate, curIso);
      const targetPrevIso = shiftIsoDate(prevFromDate, offsetDays);
      if (prevByIso.has(targetPrevIso)) return prevByIso.get(targetPrevIso);
      const nearby = prevEntries.find(
        ([prevIso]) => Math.abs(diffIsoDays(targetPrevIso, prevIso)) <= 3
      );
      return nearby ? nearby[1] : 0;
    }
    return prevByIso.size > 0 ? 0 : toFiniteNumber(valueGetter(prevPts[idx]));
  });
};

const dynamicsChartConfig = computed(() => {
  if (hasCrmDeals.value) {
    const crmSeries = extractCrmSeries(crmCurrent.value);
    const prevCrmSeries = extractCrmSeries(crmPrevious.value);
    if (crmSeries.length > 0) {
      const labels = crmSeries.map(formatSeriesLabel);
      const createdVals = crmSeries.map(pt => pt.totalCount);
      const wonVals = crmSeries.map(pt => pt.wonCount);
      const prevVals = alignPreviousByCalendar(
        crmSeries,
        prevCrmSeries,
        pt => pt?.totalCount
      );
      return {
        title: t('REPORTS_V2.SALES.CHART.DYNAMICS_TITLE'),
        subtitle: comparisonText.value,
        labels,
        series: [
          {
            key: 'deals',
            label: t('REPORTS_V2.SALES.CHART.DEALS_SERIES'),
            values: createdVals,
          },
        ],
        overlay: wonVals.some(v => v > 0)
          ? {
              key: 'won',
              label: t('REPORTS_V2.SALES.CHART.WON_SERIES'),
              values: wonVals,
            }
          : null,
        baseline:
          prevCrmSeries.length > 0 && prevVals.some(v => v > 0)
            ? {
                key: 'previous',
                label: t('REPORTS_V2.CHART.PREVIOUS_PERIOD'),
                values: prevVals,
              }
            : null,
      };
    }

    // Never substitute account-wide inquiries under the CRM deals chart header
    return {
      title: t('REPORTS_V2.SALES.CHART.DYNAMICS_TITLE'),
      subtitle: comparisonText.value,
      labels: [],
      series: [],
      overlay: null,
      baseline: null,
    };
  }

  const curPts = Array.isArray(inquiriesSeriesCurrent.value)
    ? inquiriesSeriesCurrent.value
    : [];
  const prevPts = Array.isArray(inquiriesSeriesPrevious.value)
    ? inquiriesSeriesPrevious.value
    : [];
  const clinicDaily = Array.isArray(
    endToEndData.value?.clinic_breakdown?.daily_series
  )
    ? endToEndData.value.clinic_breakdown.daily_series
    : [];

  if (!hasCrmDeals.value && !curPts.length && clinicDaily.length > 0) {
    const labels = clinicDaily.map(pt => formatSeriesLabel({ date: pt.date }));
    const apptVals = clinicDaily.map(pt =>
      toFiniteNumber(pt.appointments_count)
    );
    const visitVals = clinicDaily.map(pt => toFiniteNumber(pt.completed_count));
    return {
      title: t('REPORTS_V2.SALES.CHART.DYNAMICS_TITLE_CLINIC'),
      subtitle: comparisonText.value,
      labels,
      series: [
        {
          key: 'bookings',
          label: t('REPORTS_V2.SALES.CHART.BOOKINGS_SERIES'),
          values: apptVals,
        },
      ],
      overlay: visitVals.some(v => v > 0)
        ? {
            key: 'visits',
            label: t('REPORTS_V2.SALES.STATS.VISITS'),
            values: visitVals,
          }
        : null,
      baseline: null,
    };
  }

  const labels = curPts.map(formatSeriesLabel);
  const curVals = curPts.map(pt => toFiniteNumber(pt.value));
  const prevVals = alignPreviousByCalendar(curPts, prevPts, pt => pt?.value);

  let clinicOverlay = null;
  if (!hasCrmDeals.value && curPts.length > 0 && clinicDaily.length > 0) {
    const dailyMap = new Map(
      clinicDaily.map(d => [
        String(d.date).slice(0, 10),
        toFiniteNumber(d.appointments_count),
      ])
    );
    const curDates = curPts.map(isoDateForPoint);
    const bookingVals = curPts.map((_pt, idx) => {
      const startIso = curDates[idx];
      if (!startIso) return 0;
      if (periods.value.groupBy === 'day') {
        return dailyMap.get(startIso) || 0;
      }
      const nextIso = curDates[idx + 1] || '9999-12-31';
      let sum = 0;
      dailyMap.forEach((val, dateIso) => {
        if (dateIso >= startIso && dateIso < nextIso) {
          sum += val;
        }
      });
      return sum;
    });
    if (bookingVals.some(v => v > 0)) {
      clinicOverlay = {
        key: 'bookings',
        label: t('REPORTS_V2.SALES.CHART.BOOKINGS_SERIES'),
        values: bookingVals,
      };
    }
  }

  return {
    title: hasCrmDeals.value
      ? t('REPORTS_V2.SALES.CHART.DYNAMICS_TITLE')
      : t('REPORTS_V2.SALES.CHART.DYNAMICS_TITLE_CLINIC'),
    subtitle: comparisonText.value,
    labels,
    series: curVals.length
      ? [
          {
            key: 'inquiries',
            label: t('REPORTS_V2.SALES.CHART.INQUIRIES_SERIES'),
            values: curVals,
          },
        ]
      : [],
    overlay: clinicOverlay,
    baseline:
      prevPts.length > 0 && prevVals.some(v => v > 0)
        ? {
            key: 'previous',
            label: t('REPORTS_V2.CHART.PREVIOUS_PERIOD'),
            values: prevVals,
          }
        : null,
  };
});

const computePipelineEnteredAndWon = (
  stageList,
  { valueField, outcomeField, isSnapshot = false }
) => {
  const sorted = [...stageList].sort(
    (a, b) =>
      toFiniteNumber(a.position ?? a.stage_position ?? a.stagePosition) -
      toFiniteNumber(b.position ?? b.stage_position ?? b.stagePosition)
  );
  const first = sorted[0] || {};
  const hasCanonicalPipelineTotals =
    (hasNumericField(first, 'pipeline_entered_deals_count') ||
      hasNumericField(first, 'pipelineEnteredDealsCount')) &&
    (hasNumericField(first, 'pipeline_won_deals_count') ||
      hasNumericField(first, 'pipelineWonDealsCount'));

  if (hasCanonicalPipelineTotals) {
    return {
      first,
      entered: toFiniteNumber(
        first.pipeline_entered_deals_count ?? first.pipelineEnteredDealsCount
      ),
      won: toFiniteNumber(
        first.pipeline_won_deals_count ?? first.pipelineWonDealsCount
      ),
    };
  }

  const outcomeOf = st =>
    st[outcomeField] ?? st.stage_outcome ?? st.stageOutcome ?? st.outcome;
  const wonStages = sorted.filter(st => outcomeOf(st) === 'won');
  const won = wonStages.reduce(
    (sum, st) => sum + toFiniteNumber(valueField(st)),
    0
  );

  if (isSnapshot) {
    const totalDeals = sorted.reduce(
      (sum, st) => sum + toFiniteNumber(valueField(st)),
      0
    );
    return { first, entered: totalDeals, won };
  }

  const nonLost = sorted.filter(st => outcomeOf(st) !== 'lost');
  const firstNonLost = nonLost[0] || first;
  const firstEntered = toFiniteNumber(valueField(firstNonLost));
  const hasFirstWon =
    hasNumericField(firstNonLost, 'won_deals_count') ||
    hasNumericField(firstNonLost, 'wonDealsCount');
  const firstWon = hasFirstWon
    ? toFiniteNumber(firstNonLost.won_deals_count ?? firstNonLost.wonDealsCount)
    : won;
  const directWins = hasFirstWon ? Math.max(0, won - firstWon) : 0;
  const hasFirstLost =
    hasNumericField(firstNonLost, 'lost_deals_count') ||
    hasNumericField(firstNonLost, 'lostDealsCount');
  const lostOnly = hasFirstLost
    ? sorted
        .filter(st => outcomeOf(st) === 'lost')
        .reduce(
          (sum, st) =>
            sum +
            Math.max(
              0,
              toFiniteNumber(valueField(st)) -
                toFiniteNumber(
                  firstNonLost.lost_deals_count ?? firstNonLost.lostDealsCount
                )
            ),
          0
        )
    : 0;
  const maxStageVal = nonLost.reduce(
    (maxVal, st) => Math.max(maxVal, toFiniteNumber(valueField(st))),
    0
  );
  const entered = Math.max(
    firstEntered + directWins + lostOnly,
    maxStageVal,
    won
  );
  return { first, entered, won };
};

const buildMultiPipelineSummaryConfig = (
  stages,
  { valueField, outcomeField, isSnapshot = false }
) => {
  const byPipeline = new Map();
  stages.forEach(st => {
    const pid = String(st.pipeline_id ?? st.pipelineId ?? 'default');
    if (!byPipeline.has(pid)) byPipeline.set(pid, []);
    byPipeline.get(pid).push(st);
  });

  const pipelineNameById = new Map(
    (pipelines.value || []).map(p => [String(p.id), p.name])
  );

  const items = Array.from(byPipeline.entries()).map(([pid, list]) => {
    const { first, entered, won } = computePipelineEnteredAndWon(list, {
      valueField,
      outcomeField,
      isSnapshot,
    });
    const name =
      first.pipeline_name ||
      first.pipelineName ||
      pipelineNameById.get(pid) ||
      `#${pid}`;
    return { pid, name, entered, won };
  });

  const totalEntered = items.reduce((sum, p) => sum + p.entered, 0);
  const totalWon = items.reduce((sum, p) => sum + p.won, 0);
  const combinedWinRate = safePercent(totalWon, totalEntered);

  return {
    kind: 'bars',
    stepConversion: false,
    stepPercents: null,
    title: t('REPORTS_V2.SALES.CHART.PIPELINES_SUMMARY_TITLE'),
    subtitle: t('REPORTS_V2.SALES.CHART.DEAL_STAGES_SUBTITLE', {
      pipelineAmount: formatMinorCurrency(
        crmSummary.value.pipelineAmountMinor,
        crmCurrency.value,
        localeCode.value
      ),
    }),
    labels: items.map(p => p.name),
    series: [
      {
        key: 'pipelines',
        label: t('REPORTS_V2.SALES.STATS.DEALS'),
        values: items.map(p => p.entered),
      },
    ],
    summaryLabel: t('REPORTS_V2.SALES.CHART.COMBINED_WIN_RATE'),
    summaryValue: formatPercent(combinedWinRate, localeCode.value),
    emptyTitle: '',
    emptyDescription: '',
  };
};

const chartConfig = computed(() => {
  if (hasCrmDeals.value) {
    const rawE2eStages =
      endToEndData.value?.crm_diagnostics?.stage_conversion_and_time ||
      crmCurrent.value?.diagnostics?.stageConversionAndTime ||
      crmCurrent.value?.diagnostics?.stage_conversion_and_time ||
      [];
    const filteredE2eStages =
      selectedPipelineId.value === 'all'
        ? rawE2eStages
        : rawE2eStages.filter(
            st =>
              String(st.pipeline_id ?? st.pipelineId ?? '') ===
              selectedPipelineId.value
          );
    const openOrWonE2e = filteredE2eStages.filter(
      st => (st.stage_outcome ?? st.stageOutcome ?? 'open') !== 'lost'
    );
    if (
      openOrWonE2e.length &&
      openOrWonE2e.some(
        st => toFiniteNumber(st.entered_deals_count ?? st.enteredDealsCount) > 0
      )
    ) {
      const distinctE2ePipelines = new Set(
        openOrWonE2e.map(st =>
          String(st.pipeline_id ?? st.pipelineId ?? 'default')
        )
      );
      if (selectedPipelineId.value === 'all' && distinctE2ePipelines.size > 1) {
        return buildMultiPipelineSummaryConfig(filteredE2eStages, {
          valueField: st => st.entered_deals_count ?? st.enteredDealsCount,
          outcomeField: 'stage_outcome',
        });
      }

      const values = openOrWonE2e.map(st =>
        toFiniteNumber(st.entered_deals_count ?? st.enteredDealsCount)
      );
      const isNonMonotonic = values.some(
        (v, idx) => idx > 0 && v > values[idx - 1]
      );
      const { entered: pipeEntered, won: pipeWon } =
        computePipelineEnteredAndWon(filteredE2eStages, {
          valueField: st => st.entered_deals_count ?? st.enteredDealsCount,
          outcomeField: 'stage_outcome',
        });
      const totalConv = safePercent(pipeWon, pipeEntered);
      return {
        kind: isNonMonotonic ? 'bars' : 'funnel',
        stepConversion: !isNonMonotonic,
        title: t('REPORTS_V2.SALES.CHART.DEAL_STAGES_TITLE'),
        subtitle: t('REPORTS_V2.SALES.CHART.DEAL_STAGES_SUBTITLE', {
          pipelineAmount: formatMinorCurrency(
            crmSummary.value.pipelineAmountMinor,
            crmCurrency.value,
            localeCode.value
          ),
        }),
        labels: openOrWonE2e.map(st => st.stage_name ?? st.stageName),
        series: [
          {
            key: 'stages',
            label: t('REPORTS_V2.SALES.STATS.DEALS'),
            values,
          },
        ],
        stepPercents: isNonMonotonic
          ? null
          : openOrWonE2e.map((_st, idx) => {
              if (idx === 0) return null;
              const prevRow = openOrWonE2e[idx - 1];
              const pct =
                prevRow?.conversion_to_next_percent ??
                prevRow?.conversionToNextPercent;
              return typeof pct === 'number' ? clampPercent(pct) : null;
            }),
        summaryLabel: t('REPORTS_V2.CHART.TOTAL_CONVERSION'),
        summaryValue: formatPercent(totalConv, localeCode.value),
        emptyTitle: '',
        emptyDescription: '',
      };
    }

    const allStages = crmCurrent.value?.stageDistribution || [];
    const filteredStages =
      selectedPipelineId.value === 'all'
        ? allStages
        : allStages.filter(
            st =>
              String(st.pipelineId ?? st.pipeline_id) ===
              selectedPipelineId.value
          );
    const activeStages = filteredStages.filter(
      st => (st.outcome || 'open') !== 'lost'
    );

    if (activeStages.length) {
      const distinctDistPipelines = new Set(
        activeStages.map(st =>
          String(st.pipelineId ?? st.pipeline_id ?? 'default')
        )
      );
      if (
        selectedPipelineId.value === 'all' &&
        distinctDistPipelines.size > 1
      ) {
        return buildMultiPipelineSummaryConfig(filteredStages, {
          valueField: st => st.dealCount ?? st.deal_count,
          outcomeField: 'outcome',
          isSnapshot: true,
        });
      }

      const values = activeStages.map(st =>
        toFiniteNumber(st.dealCount ?? st.deal_count)
      );
      const isNonMonotonic = values.some(
        (v, idx) => idx > 0 && v > values[idx - 1]
      );
      const { entered: pipeEntered, won: pipeWon } =
        computePipelineEnteredAndWon(filteredStages, {
          valueField: st => st.dealCount ?? st.deal_count,
          outcomeField: 'outcome',
          isSnapshot: true,
        });
      const totalConv = safePercent(pipeWon, pipeEntered);
      return {
        kind: isNonMonotonic ? 'bars' : 'funnel',
        stepConversion: !isNonMonotonic,
        title: t('REPORTS_V2.SALES.CHART.DEAL_STAGES_TITLE'),
        subtitle: t('REPORTS_V2.SALES.CHART.DEAL_STAGES_SUBTITLE', {
          pipelineAmount: formatMinorCurrency(
            crmSummary.value.pipelineAmountMinor,
            crmCurrency.value,
            localeCode.value
          ),
        }),
        labels: activeStages.map(st => st.stageName ?? st.stage_name),
        series: [
          {
            key: 'stages',
            label: t('REPORTS_V2.SALES.STATS.DEALS'),
            values,
          },
        ],
        summaryLabel: t('REPORTS_V2.CHART.TOTAL_CONVERSION'),
        summaryValue: formatPercent(totalConv, localeCode.value),
        emptyTitle: '',
        emptyDescription: '',
      };
    }

    const e2eSummary = endToEndData.value?.summary || {};
    const hasCrmCohort =
      selectedPipelineId.value === 'all' &&
      hasNumericField(e2eSummary, 'leads_count') &&
      hasNumericField(e2eSummary, 'dealt_leads_count') &&
      hasNumericField(e2eSummary, 'won_leads_count');
    if (hasCrmCohort) {
      const values = buildCoherentFunnelValues([
        toFiniteNumber(e2eSummary.leads_count),
        toFiniteNumber(e2eSummary.dealt_leads_count),
        toFiniteNumber(e2eSummary.won_leads_count),
      ]);
      const totalConv = safePercent(values[2], values[0]);
      return {
        kind: 'funnel',
        stepConversion: true,
        title: t('REPORTS_V2.SALES.CHART.DEAL_STAGES_TITLE'),
        subtitle: comparisonText.value,
        labels: [
          t('REPORTS_V2.SALES.STATS.INQUIRIES_LEADS'),
          t('REPORTS_V2.SALES.STATS.DEALS'),
          t('REPORTS_V2.SALES.STATS.WON_DEALS'),
        ],
        series: [
          {
            key: 'stages',
            label: t('REPORTS_V2.SALES.STATS.DEALS'),
            values,
          },
        ],
        summaryLabel: t('REPORTS_V2.CHART.TOTAL_CONVERSION'),
        summaryValue: formatPercent(totalConv, localeCode.value),
        emptyTitle: '',
        emptyDescription: '',
      };
    }

    return {
      kind: 'funnel',
      stepConversion: true,
      title: t('REPORTS_V2.SALES.CHART.DEAL_STAGES_TITLE'),
      subtitle: comparisonText.value,
      labels: [],
      series: [],
      summaryLabel: '',
      summaryValue: '',
      emptyTitle: t('REPORTS_V2.CHART.COHORT_UNAVAILABLE_TITLE'),
      emptyDescription: t('REPORTS_V2.CHART.COHORT_UNAVAILABLE_DESCRIPTION'),
    };
  }

  const cur = currentLeadMetrics.value;
  const subtitle = t('REPORTS_V2.OVERVIEW.FUNNEL.SUBTITLE_REVENUE', {
    revenue: formatCurrencyKzt(cur.revenueKzt, localeCode.value),
  });

  if (hasScheduling.value || cur.bookings > 0) {
    if (!cur.cohort.available) {
      return {
        kind: 'funnel',
        stepConversion: true,
        title: t('REPORTS_V2.SALES.CHART.BOOKING_FUNNEL_TITLE'),
        subtitle,
        labels: [],
        series: [],
        summaryLabel: '',
        summaryValue: '',
        emptyTitle: t('REPORTS_V2.CHART.COHORT_UNAVAILABLE_TITLE'),
        emptyDescription: t('REPORTS_V2.CHART.COHORT_UNAVAILABLE_DESCRIPTION'),
      };
    }

    const values = buildCoherentFunnelValues([
      cur.cohort.leads,
      cur.cohort.booked,
      cur.cohort.visited,
    ]);
    const totalConv = safePercent(values[2], values[0]);
    return {
      kind: 'funnel',
      stepConversion: true,
      title: t('REPORTS_V2.SALES.CHART.BOOKING_FUNNEL_TITLE'),
      subtitle,
      labels: [
        t('REPORTS_V2.SALES.STATS.INQUIRIES_LEADS'),
        t('REPORTS_V2.SALES.STATS.BOOKINGS'),
        t('REPORTS_V2.OVERVIEW.FUNNEL.COMPLETED_VISITS'),
      ],
      series: [
        {
          key: 'booking_funnel',
          label: t('REPORTS_V2.SALES.STATS.INQUIRIES_LEADS'),
          values,
        },
      ],
      summaryLabel: t('REPORTS_V2.CHART.TOTAL_CONVERSION'),
      summaryValue: formatPercent(totalConv, localeCode.value),
      emptyTitle: '',
      emptyDescription: '',
    };
  }

  const values = buildCoherentFunnelValues([cur.inquiries, cur.answeredChats]);
  const totalConv = safePercent(values[1], values[0]);
  return {
    kind: 'funnel',
    stepConversion: true,
    title: t('REPORTS_V2.SALES.CHART.BOOKING_FUNNEL_TITLE'),
    subtitle,
    labels: [
      t('REPORTS_V2.SALES.STATS.INQUIRIES_LEADS'),
      t('REPORTS_V2.SALES.STATS.ANSWERED_LEADS'),
    ],
    series: [
      {
        key: 'booking_funnel',
        label: t('REPORTS_V2.SALES.STATS.INQUIRIES_LEADS'),
        values,
      },
    ],
    summaryLabel: t('REPORTS_V2.CHART.ANSWERED_RATE'),
    summaryValue: formatPercent(totalConv, localeCode.value),
    emptyTitle: '',
    emptyDescription: '',
  };
});

const formatChartValue = value => formatNumber(value, localeCode.value);

const clinicDoctorRows = computed(() => {
  if (!hasScheduling.value) return [];
  const doctors = endToEndData.value?.clinic_breakdown?.doctors || [];
  return doctors
    .map(row => ({
      id: `doc-${row.resource_id || row.resource_name}`,
      entity: row.specialty
        ? `${row.resource_name} · ${row.specialty}`
        : String(row.resource_name || '—'),
      appointmentsRaw: toFiniteNumber(row.appointments_count),
      visitsRaw: toFiniteNumber(row.completed_count),
      rescheduledRaw: toFiniteNumber(row.rescheduled_count),
      earlyCancelledRaw: toFiniteNumber(row.early_cancelled_count),
      hasNetCounts:
        hasNumericField(row, 'rescheduled_count') ||
        hasNumericField(row, 'early_cancelled_count'),
      appointments: formatNumber(row.appointments_count, localeCode.value),
      visits: formatNumber(row.completed_count, localeCode.value),
      netAttendancePercent: clampPercent(row.net_attendance_rate_percent || 0),
      netAttendance: formatPercent(
        clampPercent(row.net_attendance_rate_percent || 0),
        localeCode.value
      ),
      revenue: formatCurrencyKzt(row.revenue_kzt, localeCode.value),
      lostRevenue: formatCurrencyKzt(row.lost_revenue_kzt, localeCode.value),
      revenueRaw: toFiniteNumber(row.revenue_kzt),
      lostRevenueRaw: toFiniteNumber(row.lost_revenue_kzt),
    }))
    .sort((a, b) => b.revenueRaw - a.revenueRaw);
});

const clinicServiceRows = computed(() => {
  if (!hasScheduling.value) return [];
  const services = endToEndData.value?.clinic_breakdown?.services || [];
  return services
    .map(row => ({
      id: `svc-${row.service_id || row.service_name}`,
      entity: row.category
        ? `${row.service_name} · ${row.category}`
        : String(row.service_name || '—'),
      appointmentsRaw: toFiniteNumber(row.appointments_count),
      visitsRaw: toFiniteNumber(row.completed_count),
      rescheduledRaw: toFiniteNumber(row.rescheduled_count),
      earlyCancelledRaw: toFiniteNumber(row.early_cancelled_count),
      hasNetCounts:
        hasNumericField(row, 'rescheduled_count') ||
        hasNumericField(row, 'early_cancelled_count'),
      appointments: formatNumber(row.appointments_count, localeCode.value),
      visits: formatNumber(row.completed_count, localeCode.value),
      netAttendancePercent: clampPercent(
        row.net_attendance_rate_percent ?? row.attendance_rate_percent ?? 0
      ),
      netAttendance: formatPercent(
        clampPercent(
          row.net_attendance_rate_percent ?? row.attendance_rate_percent ?? 0
        ),
        localeCode.value
      ),
      revenue: formatCurrencyKzt(row.revenue_kzt, localeCode.value),
      lostRevenue: formatCurrencyKzt(row.lost_revenue_kzt, localeCode.value),
      revenueRaw: toFiniteNumber(row.revenue_kzt),
      lostRevenueRaw: toFiniteNumber(row.lost_revenue_kzt),
    }))
    .sort((a, b) => b.revenueRaw - a.revenueRaw);
});

const clinicSliceOptions = computed(() => {
  const opts = [];
  if (clinicDoctorRows.value.length > 0) {
    opts.push({
      value: 'doctors',
      label: t('REPORTS_V2.SALES.TABLE.SLICE_DOCTORS'),
    });
  }
  if (clinicServiceRows.value.length > 0) {
    opts.push({
      value: 'services',
      label: t('REPORTS_V2.SALES.TABLE.SLICE_SERVICES'),
    });
  }
  return opts;
});

const effectiveClinicSlice = computed(() => {
  if (clinicSlice.value === 'services' && clinicServiceRows.value.length > 0) {
    return 'services';
  }
  if (clinicDoctorRows.value.length > 0) {
    return 'doctors';
  }
  if (clinicServiceRows.value.length > 0) {
    return 'services';
  }
  return 'doctors';
});

const clinicRows = computed(() =>
  effectiveClinicSlice.value === 'services'
    ? clinicServiceRows.value
    : clinicDoctorRows.value
);

const closingReasonRows = computed(() => {
  if (!hasCrmDeals.value) return [];
  const raw =
    endToEndData.value?.crm_diagnostics?.closing_reasons ||
    crmCurrent.value?.diagnostics?.closingReasons ||
    crmCurrent.value?.diagnostics?.closing_reasons ||
    [];
  return raw.map((row, idx) => {
    const rawReason = String(row.reason || '').trim();
    const label =
      !rawReason || rawReason === 'unspecified'
        ? t('REPORTS_V2.SALES.TABLE.UNSPECIFIED_REASON')
        : rawReason;
    const sharePct = Number(row.share_percent ?? row.sharePercent ?? 0);
    const dealsNum = Number(row.deals_count ?? row.dealsCount ?? 0);
    const lostNum = Number(row.lost_revenue_kzt ?? row.lostRevenueKzt ?? 0);
    const safeShare = clampPercent(sharePct);
    return {
      id: `reason-${idx}-${rawReason}`,
      reason: label,
      dealsCountRaw: dealsNum,
      dealsCount: formatNumber(dealsNum, localeCode.value),
      sharePercent: safeShare,
      share: formatPercent(safeShare, localeCode.value),
      lostRevenueRaw: lostNum,
      lostRevenue: formatCurrencyKzt(lostNum, localeCode.value),
    };
  });
});

const tableModeOptions = computed(() => {
  const opts = [
    { value: 'sources', label: t('REPORTS_V2.SALES.TABLE.MODE_SOURCES') },
  ];
  if (hasCrmDeals.value) {
    opts.push({
      value: 'discipline',
      label: t('REPORTS_V2.SALES.TABLE.MODE_DISCIPLINE'),
    });
    opts.push({
      value: 'reasons',
      label: t('REPORTS_V2.SALES.TABLE.MODE_REASONS'),
    });
  }
  if (hasScheduling.value) {
    opts.push({
      value: 'clinic',
      label: t('REPORTS_V2.SALES.TABLE.MODE_CLINIC'),
    });
  }
  return opts;
});

const sourceColumns = computed(() => [
  { key: 'sourceLabel', label: t('REPORTS_V2.SALES.TABLE.SOURCE') },
  {
    key: 'inquiries',
    label: t('REPORTS_V2.SALES.TABLE.INQUIRIES'),
    numeric: true,
  },
  {
    key: 'qualified',
    label: hasCrmDeals.value
      ? t('REPORTS_V2.SALES.STATS.DEALS')
      : t('REPORTS_V2.SALES.STATS.BOOKINGS'),
    numeric: true,
  },
  {
    key: 'outcomes',
    label: hasCrmDeals.value
      ? t('REPORTS_V2.SALES.STATS.WON_DEALS')
      : t('REPORTS_V2.SALES.STATS.VISITS'),
    numeric: true,
  },
  {
    key: 'conversion',
    label: t('REPORTS_V2.SALES.TABLE.CONVERSION'),
    numeric: true,
  },
  {
    key: 'revenue',
    label: t('REPORTS_V2.SALES.TABLE.REVENUE'),
    numeric: true,
  },
]);

const sourceRows = computed(() => {
  const bucketMap = new Map();

  const upsertBucket = (
    key,
    {
      label,
      inquiries = 0,
      qualified = 0,
      outcomes = 0,
      cohortOutcomes = outcomes,
      revenueMajor = 0,
      currency = 'KZT',
    }
  ) => {
    const existing = bucketMap.get(key) || {
      id: key,
      label,
      inquiries: 0,
      qualified: 0,
      outcomes: 0,
      cohortOutcomes: 0,
      revenueMajor: 0,
      currency,
    };
    existing.inquiries += inquiries;
    existing.qualified += qualified;
    existing.outcomes += outcomes;
    existing.cohortOutcomes += cohortOutcomes;
    existing.revenueMajor += revenueMajor;
    bucketMap.set(key, existing);
  };

  // Pick ONE canonical attribution dataset to avoid double-counting across overlapping APIs
  const e2eRows = endToEndData.value?.source_attribution?.rows || [];
  const crmSources = hasCrmDeals.value
    ? crmCurrent.value?.sourcePerformance || []
    : [];
  const apptBreakdown =
    leadsCurrent.value?.appointment_conversion?.attribution_breakdown || [];
  const creatives = leadsCurrent.value?.referrals?.creatives_breakdown || [];
  const forms = leadsCurrent.value?.form_submissions?.form_breakdown || [];
  const refAttr = leadsCurrent.value?.referrals?.attribution_breakdown || [];

  if (e2eRows.length > 0) {
    e2eRows.forEach((row, idx) => {
      let rawType = row.channel_type || 'direct';
      let headline = '';
      if (row.source_type === 'meta_ad') {
        rawType = 'meta_ads';
        headline = row.headline;
      } else if (row.source_type === 'lead_submission') {
        rawType = 'lead_form';
        headline = row.lead_form_name;
      }
      const label = formatReportSourceLabel(rawType, t, {
        inboxName: row.inbox_name,
        headline,
      });
      const rowOutcomes = hasCrmDeals.value
        ? toFiniteNumber(row.won_deals_count)
        : toFiniteNumber(row.visits_count);
      const rowCohortOutcomes = hasCrmDeals.value
        ? toFiniteNumber(
            hasNumericField(row, 'won_leads_count')
              ? row.won_leads_count
              : row.won_deals_count
          )
        : toFiniteNumber(
            hasNumericField(row, 'visited_leads_count')
              ? row.visited_leads_count
              : row.visits_count
          );
      upsertBucket(`e2e-${row.source_key || idx}`, {
        label,
        inquiries: toFiniteNumber(row.leads_count),
        qualified: hasCrmDeals.value
          ? toFiniteNumber(row.deals_count)
          : toFiniteNumber(row.bookings_count),
        outcomes: rowOutcomes,
        cohortOutcomes: rowCohortOutcomes,
        revenueMajor: toFiniteNumber(row.revenue_kzt),
        currency: 'KZT',
      });
    });
  } else if (hasCrmDeals.value && crmSources.length > 0) {
    crmSources.forEach(item => {
      const rawSource = String(item.source || '').trim() || 'manual';
      const normalizedSource = rawSource.toLowerCase();
      const label = formatReportSourceLabel(normalizedSource, t);
      const dealCount = toFiniteNumber(item.dealCount ?? item.deal_count);
      const wonCount = toFiniteNumber(item.wonCount ?? item.won_count);
      const wonMajor =
        toFiniteNumber(item.wonAmountMinor ?? item.won_amount_minor) / 100;

      upsertBucket(`crm-${normalizedSource}`, {
        label,
        inquiries: dealCount,
        qualified: dealCount,
        outcomes: wonCount,
        cohortOutcomes: wonCount,
        revenueMajor: wonMajor,
        currency: item.currency || crmCurrency.value,
      });
    });
  } else if (apptBreakdown.length > 0) {
    apptBreakdown.forEach((row, idx) => {
      const rawSource = row.source || 'unknown';
      const label = formatReportSourceLabel(rawSource, t, {
        inboxName: row.inbox_name,
      });
      const leads = toFiniteNumber(row.leads_count);
      const booked = toFiniteNumber(
        row.appointments_count ?? row.booked_leads_count
      );
      const attended = toFiniteNumber(
        row.attended_appointments_count ?? row.attended_leads_count
      );
      const deals = toFiniteNumber(row.deals_count);
      const won = toFiniteNumber(row.won_deals_count);
      const revKzt = toFiniteNumber(row.completed_revenue_kzt);

      const apptOutcomes = hasCrmDeals.value ? won : attended;
      const apptCohortOut = hasCrmDeals.value
        ? won
        : toFiniteNumber(
            hasNumericField(row, 'attended_leads_count')
              ? row.attended_leads_count
              : attended
          );
      upsertBucket(`appt-${row.inbox_id || idx}-${rawSource}`, {
        label,
        inquiries: leads,
        qualified: hasCrmDeals.value ? deals : booked,
        outcomes: apptOutcomes,
        cohortOutcomes: apptCohortOut,
        revenueMajor: revKzt,
        currency: 'KZT',
      });
    });
  } else if (creatives.length > 0 || forms.length > 0) {
    creatives.forEach((creative, idx) => {
      const headline = Array.isArray(creative.headlines)
        ? creative.headlines[0]
        : '';
      const chatsCount = toFiniteNumber(
        creative.chats_count || creative.event_count
      );
      if (!chatsCount) return;
      const label = formatReportSourceLabel('whatsapp_ctwa', t, { headline });
      upsertBucket(`creative-${creative.ad_id || idx}`, {
        label,
        inquiries: chatsCount,
      });
    });
    forms.forEach(form => {
      const count = toFiniteNumber(form.event_count);
      if (!count) return;
      const formName =
        form.lead_form_name && form.lead_form_name !== 'unknown'
          ? form.lead_form_name
          : '';
      upsertBucket(`form-${form.lead_form_id}`, {
        label: formatReportSourceLabel('lead_form', t, { headline: formName }),
        inquiries: count,
      });
    });
  } else {
    refAttr.forEach((row, idx) => {
      const rawKey =
        row.attribution_type !== 'unknown'
          ? row.attribution_type
          : row.provider;
      const count = toFiniteNumber(row.event_count);
      if (!count) return;
      upsertBucket(`ref-${idx}-${rawKey}`, {
        label: formatReportSourceLabel(rawKey, t),
        inquiries: count,
      });
    });
  }

  return Array.from(bucketMap.values())
    .sort(
      (a, b) => b.revenueMajor - a.revenueMajor || b.inquiries - a.inquiries
    )
    .map(row => {
      const conv = Math.min(
        100,
        safePercent(row.cohortOutcomes, row.inquiries)
      );
      const rowCurrency = String(row.currency || 'KZT').toUpperCase();
      return {
        id: row.id,
        sourceLabel: row.label,
        inquiriesCount: row.inquiries,
        qualifiedRaw: row.qualified,
        outcomesRaw: row.outcomes,
        cohortOutcomesRaw: row.cohortOutcomes,
        revenueMajorRaw: row.revenueMajor,
        currency: rowCurrency,
        inquiries: formatNumber(row.inquiries, localeCode.value),
        qualified: formatNumber(row.qualified, localeCode.value),
        outcomes: formatNumber(row.outcomes, localeCode.value),
        conversionPercent: conv,
        conversion: formatPercent(conv, localeCode.value),
        revenue:
          rowCurrency !== 'KZT'
            ? formatMinorCurrency(
                Math.round(row.revenueMajor * 100),
                rowCurrency,
                localeCode.value
              )
            : formatCurrencyKzt(row.revenueMajor, localeCode.value),
      };
    });
});

const disciplineColumns = computed(() => [
  {
    key: 'stageOwner',
    label: t('REPORTS_V2.SALES.TABLE.STAGE_AND_OWNER'),
  },
  {
    key: 'noNextAction',
    label: t('REPORTS_V2.SALES.TABLE.DEALS_WITHOUT_NEXT_STEP'),
    numeric: true,
  },
  {
    key: 'avgDuration',
    label: t('REPORTS_V2.SALES.TABLE.AVG_STAGE_DURATION'),
    numeric: true,
  },
  {
    key: 'atRiskAmount',
    label: t('REPORTS_V2.SALES.TABLE.AT_RISK_AMOUNT'),
    numeric: true,
  },
]);

const disciplineRows = computed(() => {
  if (!hasCrmDeals.value) return [];

  const rawRows =
    crmCurrent.value?.pipelineDiscipline ||
    crmCurrent.value?.pipeline_discipline ||
    [];

  if (rawRows.length) {
    return rawRows.map((row, idx) => {
      const stageId = row.stageId ?? row.stage_id;
      const pipelineId = row.pipelineId ?? row.pipeline_id;
      const ownerId = row.ownerId ?? row.owner_id;
      const stageName = row.stageName ?? row.stage_name ?? '—';
      const ownerName =
        row.ownerName ||
        row.owner_name ||
        t('REPORTS_V2.SALES.UNASSIGNED_OWNER');
      const noAction = Number(
        row.dealsWithoutNextActionCount ??
          row.deals_without_next_action_count ??
          0
      );
      const avgSecs = Number(
        row.avgStageDurationSeconds ?? row.avg_stage_duration_seconds ?? 0
      );
      const riskMinor = Number(
        row.atRiskAmountMinor ?? row.at_risk_amount_minor ?? 0
      );

      const baseQuery = {
        drilldown: '1',
        pipelineId: pipelineId ? String(pipelineId) : 'all',
        ...(stageId ? { stageId: String(stageId) } : {}),
        ownerId: ownerId ? String(ownerId) : 'none',
        view: 'list',
      };
      const query =
        noAction > 0 ? { ...baseQuery, nextAction: 'no_action' } : baseQuery;

      return {
        id: `${stageId || idx}-${ownerId || 'unassigned'}`,
        stageOwner: `${stageName} · ${ownerName}`,
        noNextActionCount: noAction,
        noNextAction: formatNumber(noAction, localeCode.value),
        avgDuration: formatDurationCompact(avgSecs, t),
        atRiskAmountMinorRaw: riskMinor,
        atRiskAmount: formatMinorCurrency(
          riskMinor,
          crmCurrency.value,
          localeCode.value
        ),
        noActionRoute:
          noAction > 0
            ? {
                name: 'crm_deals_index',
                params: { accountId: accountId.value },
                query: { ...baseQuery, nextAction: 'no_action' },
              }
            : null,
        dealsRoute: {
          name: 'crm_deals_index',
          params: { accountId: accountId.value },
          query,
        },
      };
    });
  }

  // Fallback when backend fixture only returns stageDistribution
  const openStages = (crmCurrent.value?.stageDistribution || []).filter(
    st =>
      (st.outcome || 'open') === 'open' &&
      Number(st.dealCount ?? st.deal_count ?? 0) > 0
  );
  return openStages.map(st => {
    const stageId = st.stageId ?? st.stage_id;
    const pipelineId = st.pipelineId ?? st.pipeline_id;
    return {
      id: `stage-${stageId}`,
      stageOwner: st.stageName ?? st.stage_name ?? '—',
      noNextActionCount: 0,
      noNextAction: '0',
      avgDuration: '—',
      atRiskAmountMinorRaw: toFiniteNumber(st.amountMinor ?? st.amount_minor),
      atRiskAmount: formatMinorCurrency(
        st.amountMinor ?? st.amount_minor ?? 0,
        crmCurrency.value,
        localeCode.value
      ),
      dealsRoute: {
        name: 'crm_deals_index',
        params: { accountId: accountId.value },
        query: {
          drilldown: '1',
          pipelineId: pipelineId ? String(pipelineId) : 'all',
          ...(stageId ? { stageId: String(stageId) } : {}),
          view: 'list',
        },
      },
    };
  });
});

const clinicColumns = computed(() => [
  { key: 'entity', label: t('REPORTS_V2.SALES.TABLE.SPECIALIST_OR_SERVICE') },
  {
    key: 'appointments',
    label: t('REPORTS_V2.SALES.TABLE.APPOINTMENTS'),
    numeric: true,
  },
  {
    key: 'visits',
    label: t('REPORTS_V2.SALES.TABLE.COMPLETED_VISITS'),
    numeric: true,
  },
  {
    key: 'netAttendance',
    label: t('REPORTS_V2.SALES.TABLE.NET_ATTENDANCE'),
    numeric: true,
  },
  { key: 'revenue', label: t('REPORTS_V2.SALES.TABLE.REVENUE'), numeric: true },
  {
    key: 'lostRevenue',
    label: t('REPORTS_V2.SALES.TABLE.LOST_REVENUE'),
    numeric: true,
  },
]);

const closingReasonColumns = computed(() => [
  { key: 'reason', label: t('REPORTS_V2.SALES.TABLE.REASON') },
  {
    key: 'dealsCount',
    label: t('REPORTS_V2.SALES.TABLE.LOST_DEALS'),
    numeric: true,
  },
  { key: 'share', label: t('REPORTS_V2.SALES.TABLE.SHARE'), numeric: true },
  {
    key: 'lostRevenue',
    label: t('REPORTS_V2.SALES.TABLE.LOST_REVENUE'),
    numeric: true,
  },
]);

const activeColumns = computed(() => {
  if (tableMode.value === 'discipline' && hasCrmDeals.value) {
    return disciplineColumns.value;
  }
  if (tableMode.value === 'reasons' && hasCrmDeals.value) {
    return closingReasonColumns.value;
  }
  if (tableMode.value === 'clinic' && hasScheduling.value) {
    return clinicColumns.value;
  }
  return sourceColumns.value;
});

const activeRows = computed(() => {
  if (tableMode.value === 'discipline' && hasCrmDeals.value) {
    return disciplineRows.value;
  }
  if (tableMode.value === 'reasons' && hasCrmDeals.value) {
    return closingReasonRows.value;
  }
  if (tableMode.value === 'clinic' && hasScheduling.value) {
    return clinicRows.value;
  }
  return sourceRows.value;
});

const activeTableTitle = computed(() => {
  if (tableMode.value === 'discipline' && hasCrmDeals.value) {
    return t('REPORTS_V2.SALES.TABLE.DISCIPLINE_TITLE');
  }
  if (tableMode.value === 'reasons' && hasCrmDeals.value) {
    return t('REPORTS_V2.SALES.TABLE.REASONS_TITLE');
  }
  if (tableMode.value === 'clinic' && hasScheduling.value) {
    return t('REPORTS_V2.SALES.TABLE.CLINIC_TITLE');
  }
  return t('REPORTS_V2.SALES.TABLE.SOURCES_TITLE');
});

const activeFooterRow = computed(() => {
  const rows = activeRows.value;
  if (!rows.length) return null;

  if (tableMode.value === 'discipline' && hasCrmDeals.value) {
    const totalNoAction = rows.reduce(
      (sum, r) => sum + toFiniteNumber(r.noNextActionCount),
      0
    );
    const totalAtRiskMinor = rows.reduce(
      (sum, r) => sum + toFiniteNumber(r.atRiskAmountMinorRaw),
      0
    );
    return {
      stageOwner: t('REPORTS_V2.TABLE.TOTAL'),
      noNextAction: formatNumber(totalNoAction, localeCode.value),
      avgDuration: '—',
      atRiskAmount: formatMinorCurrency(
        totalAtRiskMinor,
        crmCurrency.value,
        localeCode.value
      ),
    };
  }

  if (tableMode.value === 'reasons' && hasCrmDeals.value) {
    const diagSummary =
      endToEndData.value?.crm_diagnostics?.summary ||
      crmCurrent.value?.diagnostics?.summary ||
      {};
    const totalDeals = hasNumericField(diagSummary, 'lost_deals_count')
      ? toFiniteNumber(diagSummary.lost_deals_count)
      : rows.reduce((sum, r) => sum + Number(r.dealsCountRaw || 0), 0);
    const totalLost = hasNumericField(diagSummary, 'lost_revenue_kzt')
      ? toFiniteNumber(diagSummary.lost_revenue_kzt)
      : rows.reduce((sum, r) => sum + Number(r.lostRevenueRaw || 0), 0);
    return {
      reason: t('REPORTS_V2.TABLE.TOTAL'),
      dealsCount: formatNumber(totalDeals, localeCode.value),
      share: formatPercent(100, localeCode.value),
      lostRevenue: formatCurrencyKzt(totalLost, localeCode.value),
    };
  }

  if (tableMode.value === 'clinic' && hasScheduling.value) {
    const totalAppts = rows.reduce(
      (sum, r) => sum + toFiniteNumber(r.appointmentsRaw),
      0
    );
    const totalVisits = rows.reduce(
      (sum, r) => sum + toFiniteNumber(r.visitsRaw),
      0
    );
    const totalRescheduled = rows.reduce(
      (sum, r) => sum + toFiniteNumber(r.rescheduledRaw),
      0
    );
    const totalEarlyCancelled = rows.reduce(
      (sum, r) => sum + toFiniteNumber(r.earlyCancelledRaw),
      0
    );
    const totalRev = rows.reduce(
      (sum, r) => sum + toFiniteNumber(r.revenueRaw),
      0
    );
    const totalLost = rows.reduce(
      (sum, r) => sum + toFiniteNumber(r.lostRevenueRaw),
      0
    );
    const attendance = endToEndData.value?.clinic_breakdown?.attendance || {};
    const hasNetCounts = rows.some(r => r.hasNetCounts);
    let netAttendancePct = safePercent(totalVisits, totalAppts);
    if (hasNetCounts) {
      const netDenom = Math.max(
        0,
        totalAppts - totalRescheduled - totalEarlyCancelled
      );
      netAttendancePct = netDenom > 0 ? safePercent(totalVisits, netDenom) : 0;
    } else if (
      hasNumericField(attendance, 'net_attendance_rate_percent') &&
      toFiniteNumber(attendance.total_appointments) === totalAppts &&
      toFiniteNumber(attendance.completed_count) === totalVisits
    ) {
      netAttendancePct = clampPercent(attendance.net_attendance_rate_percent);
    } else if (rows.length === 1) {
      netAttendancePct = clampPercent(rows[0].netAttendancePercent);
    }
    return {
      entity: t('REPORTS_V2.TABLE.TOTAL'),
      appointments: formatNumber(totalAppts, localeCode.value),
      visits: formatNumber(totalVisits, localeCode.value),
      netAttendance: formatPercent(netAttendancePct, localeCode.value),
      revenue: formatCurrencyKzt(totalRev, localeCode.value),
      lostRevenue: formatCurrencyKzt(totalLost, localeCode.value),
    };
  }

  const totalInq = rows.reduce(
    (sum, r) => sum + Number(r.inquiriesCount || 0),
    0
  );
  const totalQual = rows.reduce(
    (sum, r) => sum + Number(r.qualifiedRaw || 0),
    0
  );
  const totalOut = rows.reduce((sum, r) => sum + Number(r.outcomesRaw || 0), 0);
  const totalCohortOut = rows.reduce(
    (sum, r) => sum + Number(r.cohortOutcomesRaw ?? r.outcomesRaw ?? 0),
    0
  );
  const totalRevMajor = rows.reduce(
    (sum, r) => sum + Number(r.revenueMajorRaw || 0),
    0
  );
  const footerCurrency = String(rows[0]?.currency || 'KZT').toUpperCase();
  return {
    sourceLabel: t('REPORTS_V2.TABLE.TOTAL'),
    inquiries: formatNumber(totalInq, localeCode.value),
    qualified: formatNumber(totalQual, localeCode.value),
    outcomes: formatNumber(totalOut, localeCode.value),
    conversion: formatPercent(
      safePercent(totalCohortOut, totalInq),
      localeCode.value
    ),
    revenue:
      footerCurrency !== 'KZT'
        ? formatMinorCurrency(
            Math.round(totalRevMajor * 100),
            footerCurrency,
            localeCode.value
          )
        : formatCurrencyKzt(totalRevMajor, localeCode.value),
  };
});

const exportTableCsv = () => {
  const cols = activeColumns.value;
  const rows = activeRows.value;
  const escapeCsv = val => {
    const text = String(val ?? '').replace(/"/g, '""');
    return `"${text}"`;
  };
  const headerLine = cols.map(c => escapeCsv(c.label)).join(',');
  const dataLines = rows.map(row =>
    cols.map(c => escapeCsv(row[c.key])).join(',')
  );
  const csvContent = `\uFEFF${[headerLine, ...dataLines].join('\n')}`;
  const fileName = generateFileName({
    type:
      tableMode.value === 'discipline' ? 'sales-discipline' : 'sales-sources',
    to: periods.value.until,
  });
  downloadCsvFile(fileName, csvContent);
};

const fetchPipelines = async () => {
  if (!hasCrmDeals.value) {
    pipelines.value = [];
    return;
  }
  try {
    const response = await CrmPipelinesAPI.get();
    const list = normalizePayload(response?.data);
    pipelines.value = Array.isArray(list) ? list : [];
  } catch {
    pipelines.value = [];
  }
};

const fetchData = async () => {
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
    prevFromDate,
    prevToDate,
    groupBy,
    timeZone,
  } = periods.value;

  const tzParam = timeZone || undefined;
  const pipelineParam =
    selectedPipelineId.value === 'all' ? undefined : selectedPipelineId.value;

  try {
    const leadsPromise = Promise.allSettled([
      StandaloneReportsAPI.getLeads({ fromDate, toDate }),
      StandaloneReportsAPI.getLeads({
        fromDate: prevFromDate,
        toDate: prevToDate,
      }),
    ]);

    const crmPromise = hasCrmDeals.value
      ? Promise.allSettled([
          CrmReportsAPI.deals({
            since,
            until: untilExclusive,
            group_by: groupBy,
            ...(tzParam ? { timezone: tzParam } : {}),
            ...(pipelineParam ? { pipeline_id: pipelineParam } : {}),
          }),
          CrmReportsAPI.deals({
            since: prevSince,
            until: prevUntilExclusive,
            group_by: groupBy,
            ...(tzParam ? { timezone: tzParam } : {}),
            ...(pipelineParam ? { pipeline_id: pipelineParam } : {}),
          }),
        ])
      : Promise.resolve([]);

    const e2ePromise = Promise.allSettled([
      Promise.resolve().then(() =>
        ReportsAPI.getEndToEnd?.({
          from_date: fromDate,
          to_date: toDate,
          ...(pipelineParam ? { pipeline_id: pipelineParam } : {}),
        })
      ),
      Promise.resolve().then(() =>
        ReportsAPI.getEndToEnd?.({
          from_date: prevFromDate,
          to_date: prevToDate,
          ...(pipelineParam ? { pipeline_id: pipelineParam } : {}),
        })
      ),
    ]);

    const inqTrendPromise = Promise.allSettled([
      Promise.resolve().then(
        () =>
          ReportsAPI.getReports?.({
            metric: 'conversations_count',
            from: since,
            to: untilExclusive,
            type: 'account',
            groupBy,
            businessHours: false,
            timezone: tzParam,
          }) ?? { data: [] }
      ),
      Promise.resolve().then(
        () =>
          ReportsAPI.getReports?.({
            metric: 'conversations_count',
            from: prevSince,
            to: prevUntilExclusive,
            type: 'account',
            groupBy,
            businessHours: false,
            timezone: tzParam,
          }) ?? { data: [] }
      ),
    ]);

    const [leadsResults, crmResults, e2eResults, inqTrendResults] =
      await Promise.all([
        leadsPromise,
        crmPromise,
        e2ePromise,
        inqTrendPromise,
      ]);

    if (reqId !== requestGeneration) return;

    const [leadsCurRes, leadsPrevRes] = leadsResults;
    const [crmCurRes, crmPrevRes] = crmResults;
    const [e2eCurRes, e2ePrevRes] = e2eResults || [];

    const leadsFailed = leadsCurRes?.status === 'rejected';
    const crmFailed = !hasCrmDeals.value || crmCurRes?.status === 'rejected';
    const e2eCurData =
      e2eCurRes?.status === 'fulfilled' ? e2eCurRes.value?.data || {} : {};
    const e2ePrevData =
      e2ePrevRes?.status === 'fulfilled' ? e2ePrevRes.value?.data || {} : {};
    const hasE2eData = Object.keys(e2eCurData).length > 0;

    if (leadsFailed && crmFailed && !hasE2eData) {
      leadsCurrent.value = {};
      leadsPrevious.value = {};
      crmCurrent.value = {};
      crmPrevious.value = {};
      endToEndData.value = {};
      endToEndPrevious.value = {};
      inquiriesSeriesCurrent.value = [];
      inquiriesSeriesPrevious.value = [];
      hasError.value = true;
      return;
    }

    leadsCurrent.value =
      leadsCurRes?.status === 'fulfilled'
        ? leadsCurRes.value?.data?.payload || {}
        : {};
    leadsPrevious.value =
      leadsPrevRes?.status === 'fulfilled'
        ? leadsPrevRes.value?.data?.payload || {}
        : {};

    crmCurrent.value =
      crmCurRes?.status === 'fulfilled'
        ? normalizePayload(crmCurRes.value?.data) || {}
        : {};
    crmPrevious.value =
      crmPrevRes?.status === 'fulfilled'
        ? normalizePayload(crmPrevRes.value?.data) || {}
        : {};
    endToEndData.value = e2eCurData;
    endToEndPrevious.value = e2ePrevData;
    const [inqCurRes, inqPrevRes] = inqTrendResults || [];
    inquiriesSeriesCurrent.value =
      inqCurRes?.status === 'fulfilled' && Array.isArray(inqCurRes.value?.data)
        ? inqCurRes.value.data
        : [];
    inquiriesSeriesPrevious.value =
      inqPrevRes?.status === 'fulfilled' &&
      Array.isArray(inqPrevRes.value?.data)
        ? inqPrevRes.value.data
        : [];
    hasLoadedOnce.value = true;
  } catch {
    if (reqId === requestGeneration) {
      hasError.value = true;
    }
  } finally {
    if (reqId === requestGeneration) {
      isLoading.value = false;
    }
  }
};

watch([preset, customFrom, customTo, selectedPipelineId, accountId], () => {
  fetchData();
});

watch(hasCrmDeals, () => {
  fetchPipelines();
  fetchData();
});

onMounted(() => {
  fetchPipelines();
  fetchData();
});

onBeforeUnmount(() => {
  requestGeneration += 1;
});
</script>

<template>
  <div class="flex min-w-0 flex-col gap-5 pb-8" data-test-id="reports-sales-v2">
    <ReportPeriodToolbar
      v-model:preset="preset"
      v-model:from-date="customFrom"
      v-model:to-date="customTo"
      :title="t('REPORTS_V2.SALES.TITLE')"
    >
      <template #filters>
        <SelectMenu
          v-if="hasCrmDeals && pipelines.length > 1"
          v-model="selectedPipelineId"
          :options="pipelineOptions"
          :label="selectedPipelineLabel"
          variant="outline"
          size="sm"
          sub-menu-position="bottom"
          sub-menu-align="start"
          data-test-id="sales-pipeline-select"
        />
      </template>

      <template #actions>
        <Button
          variant="outline"
          color="slate"
          size="sm"
          icon="i-lucide-download"
          :label="t('REPORTS_V2.EXPORT_CSV')"
          data-test-id="sales-export-button"
          @click="exportTableCsv"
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
      data-test-id="sales-charts-grid"
    >
      <DsChartFrame
        :title="dynamicsChartConfig.title"
        :subtitle="dynamicsChartConfig.subtitle"
        kind="executive-bars"
        :show-table-toggle="false"
        :labels="dynamicsChartConfig.labels"
        :series="dynamicsChartConfig.series"
        :overlay="dynamicsChartConfig.overlay"
        :baseline="dynamicsChartConfig.baseline"
        :format-value="formatChartValue"
        :loading="isLoading"
        :initial-loading="isInitialLoading"
        :error="hasError"
        data-test-id="sales-dynamics-chart"
        @retry="fetchData"
      />

      <DsChartFrame
        :title="chartConfig.title"
        :subtitle="chartConfig.subtitle"
        :kind="chartConfig.kind || 'funnel'"
        :step-conversion="chartConfig.stepConversion !== false"
        :show-table-toggle="false"
        :step-percents="chartConfig.stepPercents || null"
        :labels="chartConfig.labels"
        :series="chartConfig.series"
        :summary-label="chartConfig.summaryLabel"
        :summary-value="chartConfig.summaryValue"
        :empty-title="chartConfig.emptyTitle"
        :empty-description="chartConfig.emptyDescription"
        :category-label="t('REPORTS_V2.CHART.STAGE_COLUMN')"
        :format-value="formatChartValue"
        :loading="isLoading"
        :initial-loading="isInitialLoading"
        :error="hasError"
        data-test-id="sales-funnel-chart"
        @retry="fetchData"
      />
    </div>

    <DsCard :padded="false" data-test-id="sales-main-table-section">
      <template #header>
        <div class="flex min-w-0 flex-wrap items-center gap-3">
          <h2 class="m-0 text-sm font-semibold leading-5 text-n-slate-12">
            {{ activeTableTitle }}
          </h2>
          <DsStatusDot
            v-if="hasCrmDeals && stuckDealsCount > 0"
            status="warn"
            :label="
              t('REPORTS_V2.SALES.STUCK_DEALS_BADGE', {
                count: formatNumber(stuckDealsCount, localeCode),
              })
            "
            data-test-id="sales-stuck-deals-indicator"
          />
        </div>
      </template>

      <template
        v-if="
          tableModeOptions.length > 1 ||
          (tableMode === 'clinic' && clinicSliceOptions.length > 1)
        "
        #actions
      >
        <div class="flex flex-wrap items-center gap-2">
          <DsSegmented
            v-if="tableMode === 'clinic' && clinicSliceOptions.length > 1"
            v-model="clinicSlice"
            :options="clinicSliceOptions"
            :label="t('REPORTS_V2.SALES.TABLE.SLICE_ARIA')"
            data-test-id="sales-clinic-slice-segmented"
          />
          <DsSegmented
            v-if="tableModeOptions.length > 1"
            v-model="tableMode"
            :options="tableModeOptions"
            :label="t('REPORTS_V2.SALES.TABLE.MODE_ARIA')"
            data-test-id="sales-table-mode-segmented"
          />
        </div>
      </template>

      <ReportTableSkeleton v-if="isInitialLoading" :columns="activeColumns" />
      <DsState
        v-else-if="hasError && !activeRows.length"
        state="error"
        compact
        @retry="fetchData"
      />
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
          :empty-text="t('REPORTS_V2.SALES.TABLE.EMPTY')"
        >
          <template #cell-conversion="{ row }">
            <DsMeter
              :value="row.conversionPercent"
              :formatted-value="row.conversion"
              align="end"
              tone="slate"
              :label="t('REPORTS_V2.SALES.TABLE.CONVERSION')"
            />
          </template>

          <template #cell-netAttendance="{ row }">
            <DsMeter
              :value="row.netAttendancePercent"
              :formatted-value="row.netAttendance"
              align="end"
              :label="t('REPORTS_V2.SALES.TABLE.NET_ATTENDANCE')"
            />
          </template>

          <template #cell-share="{ row }">
            <DsMeter
              :value="row.sharePercent"
              :formatted-value="row.share"
              align="end"
              tone="slate"
              :label="t('REPORTS_V2.SALES.TABLE.SHARE')"
            />
          </template>

          <template #cell-noNextAction="{ row }">
            <router-link
              v-if="row.noNextActionCount > 0 && row.noActionRoute"
              :to="row.noActionRoute"
              class="inline-flex items-center hover:underline"
              data-test-id="discipline-no-action-link"
            >
              <DsStatusDot status="warn" :label="row.noNextAction" />
            </router-link>
            <span v-else class="tabular-nums text-n-slate-11">
              {{ row.noNextAction }}
            </span>
          </template>

          <template #cell-atRiskAmount="{ row }">
            <router-link
              v-if="row.dealsRoute"
              :to="row.dealsRoute"
              class="inline-flex items-center gap-1 font-medium tabular-nums text-n-brand hover:underline"
              data-test-id="discipline-deals-link"
            >
              <span>{{ row.atRiskAmount }}</span>
              <span
                class="i-lucide-arrow-up-right size-3.5 shrink-0"
                aria-hidden="true"
              />
            </router-link>
            <span v-else>{{ row.atRiskAmount }}</span>
          </template>
        </DsTable>
      </div>
    </DsCard>
  </div>
</template>

<script setup>
import { computed, onBeforeUnmount, onMounted, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import { useRoute } from 'vue-router';
import { format } from 'date-fns';
import { useMapGetter, useStore } from 'dashboard/composables/store';
import { FEATURE_FLAGS } from 'dashboard/featureFlags';
import ReportsAPI from 'dashboard/api/reports';

import StandaloneReportsAPI from 'dashboard/api/standaloneReports';
import CrmReportsAPI from 'dashboard/api/crm/reports';
import { normalizePayload } from 'dashboard/stores/crm/shared';
import {
  downloadCsvFile,
  generateFileName,
} from 'dashboard/helper/downloadHelper';
import Button from 'dashboard/components-next/button/Button.vue';
import SelectMenu from 'dashboard/components-next/selectmenu/SelectMenu.vue';
import DsCard from 'dashboard/components-next/ds/DsCard.vue';
import DsChartFrame from 'dashboard/components-next/ds/DsChartFrame.vue';
import DsMeter from 'dashboard/components-next/ds/DsMeter.vue';
import DsStatGroup from 'dashboard/components-next/ds/DsStatGroup.vue';
import DsState from 'dashboard/components-next/ds/DsState.vue';
import DsTable from 'dashboard/components-next/ds/DsTable.vue';
import ReportPeriodToolbar from './components/ReportPeriodToolbar.vue';
import ReportTableSkeleton from './components/ReportTableSkeleton.vue';
import {
  buildCoherentFunnelValues,
  channelDotColor,
  computeReportPeriods,
  formatComparisonWindow,
  formatCurrencyKzt,
  formatDeltaBadge,
  formatDurationCompact,
  formatMinorCurrency,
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
const currentAccount = computed(() =>
  typeof getAccount.value === 'function'
    ? getAccount.value(Number(accountId.value))
    : null
);
const accountTimeZone = computed(() =>
  resolveAccountTimezone(currentAccount.value)
);
const localeCode = computed(() => resolveLocaleCode(locale.value));

const hasScheduling = computed(() =>
  Boolean(
    isFeatureEnabledonAccount.value?.(
      accountId.value,
      FEATURE_FLAGS.SCHEDULING || 'scheduling'
    )
  )
);
const hasCrmDeals = computed(() =>
  Boolean(
    isFeatureEnabledonAccount.value?.(accountId.value, FEATURE_FLAGS.CRM_DEALS)
  )
);

const preset = ref('30d');
const customFrom = ref(
  format(new Date(Date.now() - 29 * 86_400_000), 'yyyy-MM-dd')
);
const customTo = ref(format(new Date(), 'yyyy-MM-dd'));
const selectedInboxId = ref('all');

const isLoading = ref(true);
const hasLoadedOnce = ref(false);
const loadedContextKey = ref('');
const hasError = ref(false);

const isInitialLoading = computed(
  () => isLoading.value && !hasLoadedOnce.value
);

const summaryData = ref({});
const inboxSummaryRows = ref([]);
const endToEndData = ref({});

const leadsCurrent = ref({});
const leadsPrevious = ref({});
const crmCurrent = ref({});
const crmPrevious = ref({});
const botMetrics = ref({});
const dailyResponseData = ref({});
const currentTimeseries = ref([]);
const previousTimeseries = ref([]);
const resolvedTimeseries = ref([]);
const sourceStatus = ref({});

let periodGeneration = 0;

const profileKind = computed(() => {
  const apptScheduling = Boolean(
    leadsCurrent.value?.appointment_conversion?.scheduling_enabled
  );
  const hasAppointments =
    Number(
      endToEndData.value?.clinic_breakdown?.attendance?.total_appointments || 0
    ) > 0;
  if (hasScheduling.value || apptScheduling || hasAppointments) {
    return 'clinic';
  }
  const hasDealsData =
    Number(crmCurrent.value?.summary?.createdDealsCount || 0) > 0 ||
    Number(
      endToEndData.value?.crm_diagnostics?.summary?.created_deals_count || 0
    ) > 0;
  if (hasCrmDeals.value || hasDealsData) {
    return 'crm';
  }
  return 'chats';
});

const periods = computed(() =>
  computeReportPeriods({
    preset: preset.value,
    customFrom: customFrom.value,
    customTo: customTo.value,
    timeZone: accountTimeZone.value,
  })
);

const currentContextKey = computed(() => {
  const { fromDate, toDate } = periods.value;
  return `${accountId.value}|${fromDate}|${toDate}|${selectedInboxId.value}`;
});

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
  ...(inboxes.value || []).map(inbox => ({
    value: String(inbox.id),
    label: inbox.name,
  })),
]);

const selectedInboxLabel = computed(() => {
  const match = inboxOptions.value.find(
    opt => opt.value === selectedInboxId.value
  );
  return match ? match.label : t('REPORTS_V2.FILTERS.ALL_CHANNELS');
});

const filterAttributionByInbox = appointmentConv => {
  const rows = appointmentConv?.attribution_breakdown || [];
  if (selectedInboxId.value === 'all') return null;
  const targetId = Number(selectedInboxId.value);
  return rows.filter(row => Number(row.inbox_id) === targetId);
};

const clinicMetricsFor = leadsPayload => {
  const appt = leadsPayload?.appointment_conversion || {};
  const filteredRows = filterAttributionByInbox(appt);
  if (filteredRows) {
    const allBreakdownRows = appt?.attribution_breakdown || [];
    const hasCohort =
      (filteredRows.length > 0 &&
        filteredRows.every(
          r =>
            hasNumericField(r, 'leads_count') &&
            hasNumericField(r, 'booked_leads_count') &&
            hasNumericField(r, 'attended_leads_count')
        )) ||
      (filteredRows.length === 0 &&
        allBreakdownRows.length > 0 &&
        allBreakdownRows.some(
          r =>
            hasNumericField(r, 'booked_leads_count') &&
            hasNumericField(r, 'attended_leads_count')
        ));
    const leads = filteredRows.reduce(
      (sum, r) => sum + toFiniteNumber(r.leads_count),
      0
    );
    const bookedLeads = filteredRows.reduce(
      (sum, r) => sum + toFiniteNumber(r.booked_leads_count),
      0
    );
    const attendedLeads = filteredRows.reduce(
      (sum, r) => sum + toFiniteNumber(r.attended_leads_count),
      0
    );
    const booked = filteredRows.reduce(
      (sum, r) =>
        sum + toFiniteNumber(r.appointments_count ?? r.booked_leads_count),
      0
    );
    const attended = filteredRows.reduce(
      (sum, r) =>
        sum +
        toFiniteNumber(r.attended_appointments_count ?? r.attended_leads_count),
      0
    );
    const revenue = filteredRows.reduce(
      (sum, r) => sum + toFiniteNumber(r.completed_revenue_kzt),
      0
    );
    return {
      leads,
      bookedLeads,
      attendedLeads,
      hasCohort,
      booked,
      attended,
      revenue,
    };
  }

  const scheduleStats = appt.schedule_breakdown || {};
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

  const leads = hasAllFunnelCohort
    ? toFiniteNumber(allFunnel.contacts_count)
    : toFiniteNumber(allFunnel.contacts_count ?? appt.leads_count);
  const bookedLeads = hasAllFunnelCohort
    ? toFiniteNumber(allFunnel.booked_contacts_count)
    : toFiniteNumber(appt.booked_leads_count);
  const attendedLeads = hasAllFunnelCohort
    ? toFiniteNumber(allFunnel.attended_contacts_count)
    : toFiniteNumber(appt.attended_leads_count);
  const booked = toFiniteNumber(
    scheduleStats.total_appointments_count ??
      appt.appointments_count ??
      (hasCohort ? bookedLeads : 0)
  );
  const attended = toFiniteNumber(
    scheduleStats.completed_count ??
      appt.attended_appointments_count ??
      (hasCohort ? attendedLeads : 0)
  );
  const revenue = toFiniteNumber(
    scheduleStats.completed_revenue_kzt ?? appt.completed_revenue_kzt
  );
  return {
    leads,
    bookedLeads,
    attendedLeads,
    hasCohort,
    booked,
    attended,
    revenue,
  };
};

const conversationsCount = computed(() =>
  Number(summaryData.value?.conversations_count || 0)
);
const prevConversationsCount = computed(() =>
  Number(summaryData.value?.previous?.conversations_count || 0)
);
const resolutionsCount = computed(() =>
  Number(summaryData.value?.resolutions_count || 0)
);
const prevResolutionsCount = computed(() =>
  Number(summaryData.value?.previous?.resolutions_count || 0)
);
const avgFirstResponseSeconds = computed(
  () => summaryData.value?.avg_first_response_time ?? null
);
const prevAvgFirstResponseSeconds = computed(
  () => summaryData.value?.previous?.avg_first_response_time ?? null
);

const currentClinic = computed(() => {
  const base = clinicMetricsFor(leadsCurrent.value);
  const e2eSummary = endToEndData.value?.summary || {};
  const e2eAttendance = endToEndData.value?.clinic_breakdown?.attendance || {};
  const e2eSrcSummary = endToEndData.value?.source_attribution?.summary || {};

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
      leads: base.leads,
      booked: base.bookedLeads,
      visited: base.attendedLeads,
    };
  }

  const leads = hasNumericField(e2eSummary, 'leads_count')
    ? toFiniteNumber(e2eSummary.leads_count)
    : base.leads;
  const pickNum = (pairs, fallback) => {
    const found = pairs.find(([obj, key]) => hasNumericField(obj, key));
    return found ? toFiniteNumber(found[0][found[1]]) : fallback;
  };
  const booked = pickNum(
    [
      [e2eAttendance, 'total_appointments'],
      [e2eSummary, 'bookings_count'],
    ],
    base.booked
  );
  const attended = pickNum(
    [
      [e2eAttendance, 'completed_count'],
      [e2eSummary, 'visits_count'],
    ],
    base.attended
  );
  const revenue = pickNum(
    [
      [e2eAttendance, 'revenue_kzt'],
      [e2eSummary, 'revenue_kzt'],
    ],
    base.revenue
  );

  return {
    leads,
    booked,
    attended,
    bookedLeads: cohort.booked,
    attendedLeads: cohort.visited,
    cohort,
    revenue,
    kaspiPaidKzt: toFiniteNumber(
      e2eAttendance.kaspi_paid_kzt ?? e2eSummary.kaspi_paid_kzt
    ),
    netAttendancePct:
      e2eAttendance.net_attendance_rate_percent ??
      e2eSummary.net_attendance_rate_percent ??
      null,
  };
});

const previousClinic = computed(() => clinicMetricsFor(leadsPrevious.value));

const crmSummary = computed(() => crmCurrent.value?.summary || {});
const prevCrmSummary = computed(() => crmPrevious.value?.summary || {});
const crmCurrency = computed(() => crmSummary.value.currency || 'KZT');

const prevCaption = formattedPrev =>
  t('REPORTS_V2.OVERVIEW.PREVIOUS_VALUE', { value: formattedPrev });

const statItems = computed(() => {
  if (profileKind.value === 'clinic') {
    const cur = currentClinic.value;
    const prev = previousClinic.value;
    const hasPrevClinic = sourceStatus.value.leadsPrevious !== 'error';
    const inquiries = conversationsCount.value || cur.leads;
    const prevInquiries = prevConversationsCount.value || prev.leads;

    return [
      {
        key: 'inquiries',
        label: t('REPORTS_V2.OVERVIEW.STATS.INQUIRIES'),
        value: formatNumber(inquiries, localeCode.value),
        delta: formatDeltaBadge(inquiries, prevInquiries, t, {
          localeCode: localeCode.value,
        }),
        note: prevCaption(formatNumber(prevInquiries, localeCode.value)),
      },
      {
        key: 'bookings',
        label: t('REPORTS_V2.OVERVIEW.STATS.BOOKINGS'),
        value: formatNumber(cur.booked, localeCode.value),
        delta: hasPrevClinic
          ? formatDeltaBadge(cur.booked, prev.booked, t, {
              localeCode: localeCode.value,
            })
          : null,
        note: prevCaption(formatNumber(prev.booked, localeCode.value)),
      },
      {
        key: 'visits',
        label: t('REPORTS_V2.OVERVIEW.STATS.VISITS'),
        value: formatNumber(cur.attended, localeCode.value),
        delta: hasPrevClinic
          ? formatDeltaBadge(cur.attended, prev.attended, t, {
              localeCode: localeCode.value,
            })
          : null,
        note:
          cur.netAttendancePct !== null
            ? t('REPORTS_V2.OVERVIEW.NET_ATTENDANCE_NOTE', {
                rate: formatPercent(cur.netAttendancePct, localeCode.value),
              })
            : prevCaption(formatNumber(prev.attended, localeCode.value)),
      },
      {
        key: 'revenue',
        label: t('REPORTS_V2.OVERVIEW.STATS.REVENUE'),
        value: formatCurrencyKzt(cur.revenue, localeCode.value),
        delta: hasPrevClinic
          ? formatDeltaBadge(cur.revenue, prev.revenue, t, {
              localeCode: localeCode.value,
              formatAbsolute: diff => formatCurrencyKzt(diff, localeCode.value),
            })
          : null,
        note:
          cur.kaspiPaidKzt > 0
            ? t('REPORTS_V2.OVERVIEW.KASPI_PAID_NOTE', {
                amount: formatCurrencyKzt(cur.kaspiPaidKzt, localeCode.value),
              })
            : prevCaption(formatCurrencyKzt(prev.revenue, localeCode.value)),
      },
    ];
  }

  if (profileKind.value === 'crm') {
    const e2eCrm = endToEndData.value?.crm_diagnostics?.summary || {};
    const hasPrevCrm = sourceStatus.value.crmPrevious !== 'error';
    const createdDeals = Number(
      crmSummary.value.createdDealsCount ?? e2eCrm.created_deals_count ?? 0
    );
    const prevCreatedDeals = Number(
      prevCrmSummary.value.createdDealsCount || 0
    );
    const wonDeals = Number(
      crmSummary.value.wonDealsCount ?? e2eCrm.won_deals_count ?? 0
    );
    const prevWonDeals = Number(prevCrmSummary.value.wonDealsCount || 0);
    const inquiries = conversationsCount.value || createdDeals;
    const prevInquiries = prevConversationsCount.value || prevCreatedDeals;
    const wonAmount = Number(crmSummary.value.wonAmountMinor || 0);
    const prevWonAmount = Number(prevCrmSummary.value.wonAmountMinor || 0);

    return [
      {
        key: 'inquiries',
        label: t('REPORTS_V2.OVERVIEW.STATS.INQUIRIES'),
        value: formatNumber(inquiries, localeCode.value),
        delta: formatDeltaBadge(inquiries, prevInquiries, t, {
          localeCode: localeCode.value,
        }),
        note: prevCaption(formatNumber(prevInquiries, localeCode.value)),
      },
      {
        key: 'deals',
        label: t('REPORTS_V2.OVERVIEW.STATS.DEALS'),
        value: formatNumber(createdDeals, localeCode.value),
        delta: hasPrevCrm
          ? formatDeltaBadge(createdDeals, prevCreatedDeals, t, {
              localeCode: localeCode.value,
            })
          : null,
        note: prevCaption(formatNumber(prevCreatedDeals, localeCode.value)),
      },
      {
        key: 'sales',
        label: t('REPORTS_V2.OVERVIEW.STATS.SALES'),
        value: formatNumber(wonDeals, localeCode.value),
        delta: hasPrevCrm
          ? formatDeltaBadge(wonDeals, prevWonDeals, t, {
              localeCode: localeCode.value,
            })
          : null,
        note: prevCaption(formatNumber(prevWonDeals, localeCode.value)),
      },
      {
        key: 'revenue',
        label: t('REPORTS_V2.OVERVIEW.STATS.REVENUE'),
        value: formatMinorCurrency(
          wonAmount,
          crmCurrency.value,
          localeCode.value
        ),
        delta: hasPrevCrm
          ? formatDeltaBadge(wonAmount, prevWonAmount, t, {
              localeCode: localeCode.value,
              formatAbsolute: diff =>
                formatMinorCurrency(diff, crmCurrency.value, localeCode.value),
            })
          : null,
        note: prevCaption(
          formatMinorCurrency(
            prevWonAmount,
            crmCurrency.value,
            localeCode.value
          )
        ),
      },
    ];
  }

  // Chats + AI fallback profile
  const resRate = safePercent(resolutionsCount.value, conversationsCount.value);
  const prevResRate = safePercent(
    prevResolutionsCount.value,
    prevConversationsCount.value
  );
  const frtCurrent = avgFirstResponseSeconds.value;
  const frtPrev = prevAvgFirstResponseSeconds.value;

  const summaryFailed = sourceStatus.value.summary === 'error';
  const hasDailyFallback = hasNumericField(
    dailyResponseData.value?.summary,
    'total'
  );
  let displayConvs = conversationsCount.value;
  if (summaryFailed) {
    displayConvs = hasDailyFallback
      ? toFiniteNumber(dailyResponseData.value.summary.total)
      : null;
  }

  return [
    {
      key: 'conversations',
      label: t('REPORTS_V2.OVERVIEW.STATS.INQUIRIES'),
      value:
        displayConvs !== null
          ? formatNumber(displayConvs, localeCode.value)
          : '—',
      delta: !summaryFailed
        ? formatDeltaBadge(
            conversationsCount.value,
            prevConversationsCount.value,
            t,
            { localeCode: localeCode.value }
          )
        : null,
      note: !summaryFailed
        ? prevCaption(
            formatNumber(prevConversationsCount.value, localeCode.value)
          )
        : '',
    },
    {
      key: 'resolved',
      label: t('REPORTS_V2.OVERVIEW.STATS.RESOLVED_DIALOGS'),
      value: !summaryFailed
        ? formatNumber(resolutionsCount.value, localeCode.value)
        : '—',
      delta: !summaryFailed
        ? formatDeltaBadge(
            resolutionsCount.value,
            prevResolutionsCount.value,
            t,
            { localeCode: localeCode.value }
          )
        : null,
      note: !summaryFailed
        ? prevCaption(
            formatNumber(prevResolutionsCount.value, localeCode.value)
          )
        : '',
    },
    {
      key: 'conversion',
      label: t('REPORTS_V2.OVERVIEW.STATS.RESOLUTION_RATE'),
      value: !summaryFailed ? formatPercent(resRate, localeCode.value) : '—',
      delta: !summaryFailed
        ? formatDeltaBadge(resRate, prevResRate, t, {
            isPercentPoint: true,
            localeCode: localeCode.value,
          })
        : null,
      note: !summaryFailed
        ? prevCaption(formatPercent(prevResRate, localeCode.value))
        : '',
    },
    {
      key: 'first_response',
      label: t('REPORTS_V2.OVERVIEW.STATS.FIRST_RESPONSE'),
      value: formatDurationCompact(frtCurrent, t),
      delta:
        frtCurrent && frtPrev
          ? formatDeltaBadge(frtCurrent, frtPrev, t, {
              invert: true,
              localeCode: localeCode.value,
            })
          : null,
      note:
        frtCurrent && frtPrev
          ? prevCaption(formatDurationCompact(frtPrev, t))
          : t('REPORTS_V2.OVERVIEW.FIRST_RESPONSE_NOTE'),
    },
  ];
});

const dynamicsChartConfig = computed(() => {
  const dateFmt = new Intl.DateTimeFormat(localeCode.value, {
    day: 'numeric',
    month: 'short',
    ...(accountTimeZone.value ? { timeZone: accountTimeZone.value } : {}),
  });
  const currentPts = Array.isArray(currentTimeseries.value)
    ? currentTimeseries.value
    : [];
  const prevPts = Array.isArray(previousTimeseries.value)
    ? previousTimeseries.value
    : [];
  const resPts = Array.isArray(resolvedTimeseries.value)
    ? resolvedTimeseries.value
    : [];

  const labels = currentPts.map(pt => {
    const ts = Number(pt.timestamp || 0) * 1000;
    return ts > 0 ? dateFmt.format(new Date(ts)) : '';
  });
  const currentValues = currentPts.map(pt => Number(pt.value || 0));
  const prevValues = currentPts.map((_pt, idx) =>
    Number(prevPts[idx]?.value || 0)
  );
  const resValues = currentPts.map((_pt, idx) =>
    Number(resPts[idx]?.value || 0)
  );
  const hasResolved = resPts.length > 0 && resValues.some(val => val > 0);
  const hasPrev = prevPts.length > 0 && prevValues.some(val => val > 0);

  return {
    title: t('REPORTS_V2.OVERVIEW.TREND_TITLE'),
    subtitle: comparisonText.value,
    labels,
    series: currentValues.length
      ? [
          {
            key: 'current',
            label: t('REPORTS_V2.OVERVIEW.STATS.INQUIRIES'),
            values: currentValues,
          },
        ]
      : [],
    overlay: hasResolved
      ? {
          key: 'resolved',
          label: t('REPORTS_V2.OVERVIEW.RESOLVED_SECONDARY'),
          values: resValues,
        }
      : null,
    baseline: hasPrev
      ? {
          key: 'previous',
          label: t('REPORTS_V2.CHART.PREVIOUS_PERIOD'),
          values: prevValues,
        }
      : null,
  };
});

const funnelChartConfig = computed(() => {
  if (profileKind.value === 'clinic') {
    const cur = currentClinic.value;
    const subtitle = t('REPORTS_V2.OVERVIEW.FUNNEL.SUBTITLE_REVENUE', {
      revenue: formatCurrencyKzt(cur.revenue, localeCode.value),
    });
    if (!cur.cohort.available) {
      return {
        title: t('REPORTS_V2.OVERVIEW.FUNNEL.TITLE_CLINIC'),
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
      title: t('REPORTS_V2.OVERVIEW.FUNNEL.TITLE_CLINIC'),
      subtitle,
      labels: [
        t('REPORTS_V2.OVERVIEW.FUNNEL.INQUIRIES'),
        t('REPORTS_V2.OVERVIEW.FUNNEL.BOOKINGS'),
        t('REPORTS_V2.OVERVIEW.FUNNEL.COMPLETED_VISITS'),
      ],
      series: [
        {
          key: 'funnel',
          label: t('REPORTS_V2.OVERVIEW.FUNNEL.SERIES_LABEL'),
          values,
        },
      ],
      summaryLabel: t('REPORTS_V2.CHART.TOTAL_CONVERSION'),
      summaryValue: formatPercent(totalConv, localeCode.value),
      emptyTitle: '',
      emptyDescription: '',
    };
  }

  if (profileKind.value === 'crm') {
    const e2eSummary = endToEndData.value?.summary || {};
    const e2eSrcSummary = endToEndData.value?.source_attribution?.summary || {};
    const subtitle = t('REPORTS_V2.OVERVIEW.FUNNEL.SUBTITLE_REVENUE', {
      revenue: formatMinorCurrency(
        crmSummary.value.wonAmountMinor,
        crmCurrency.value,
        localeCode.value
      ),
    });
    const hasSummaryCohort =
      hasNumericField(e2eSummary, 'leads_count') &&
      hasNumericField(e2eSummary, 'dealt_leads_count') &&
      hasNumericField(e2eSummary, 'won_leads_count');
    const hasSrcCohort =
      hasNumericField(e2eSrcSummary, 'leads_count') &&
      hasNumericField(e2eSrcSummary, 'dealt_leads_count') &&
      hasNumericField(e2eSrcSummary, 'won_leads_count');

    if (!hasSummaryCohort && !hasSrcCohort) {
      return {
        title: t('REPORTS_V2.OVERVIEW.FUNNEL.TITLE_CRM'),
        subtitle,
        labels: [],
        series: [],
        summaryLabel: '',
        summaryValue: '',
        emptyTitle: t('REPORTS_V2.CHART.COHORT_UNAVAILABLE_TITLE'),
        emptyDescription: t('REPORTS_V2.CHART.COHORT_UNAVAILABLE_DESCRIPTION'),
      };
    }

    const src = hasSummaryCohort ? e2eSummary : e2eSrcSummary;
    const values = buildCoherentFunnelValues([
      toFiniteNumber(src.leads_count),
      toFiniteNumber(src.dealt_leads_count),
      toFiniteNumber(src.won_leads_count),
    ]);
    const totalConv = safePercent(values[2], values[0]);

    return {
      title: t('REPORTS_V2.OVERVIEW.FUNNEL.TITLE_CRM'),
      subtitle,
      labels: [
        t('REPORTS_V2.OVERVIEW.FUNNEL.INQUIRIES'),
        t('REPORTS_V2.OVERVIEW.FUNNEL.DEALS'),
        t('REPORTS_V2.OVERVIEW.FUNNEL.SALES'),
      ],
      series: [
        {
          key: 'funnel',
          label: t('REPORTS_V2.OVERVIEW.FUNNEL.SERIES_LABEL'),
          values,
        },
      ],
      summaryLabel: t('REPORTS_V2.CHART.TOTAL_CONVERSION'),
      summaryValue: formatPercent(totalConv, localeCode.value),
      emptyTitle: '',
      emptyDescription: '',
    };
  }

  const aiResolved = toFiniteNumber(botMetrics.value?.resolution_count);
  const subtitle =
    aiResolved > 0
      ? t('REPORTS_V2.OVERVIEW.FUNNEL.SUBTITLE_AI', {
          count: formatNumber(aiResolved, localeCode.value),
        })
      : t('REPORTS_V2.OVERVIEW.FUNNEL.SUBTITLE_CHATS');
  const dailySummary = dailyResponseData.value?.summary || {};
  const hasDailyTotalAnswered =
    hasNumericField(dailySummary, 'total') &&
    hasNumericField(dailySummary, 'answered');
  const hasDailyConvAnswered =
    hasNumericField(dailySummary, 'conversations_count') &&
    hasNumericField(dailySummary, 'answered_conversations_count');
  const hasDailyCounts = hasDailyTotalAnswered || hasDailyConvAnswered;
  const hasSummaryAnswered = hasNumericField(
    summaryData.value,
    'answered_conversations_count'
  );

  if (!hasDailyCounts && !hasSummaryAnswered) {
    return {
      title: t('REPORTS_V2.OVERVIEW.FUNNEL.TITLE_CHATS'),
      subtitle,
      labels: [],
      series: [],
      summaryLabel: '',
      summaryValue: '',
      emptyTitle: t('REPORTS_V2.CHART.COHORT_UNAVAILABLE_TITLE'),
      emptyDescription: t('REPORTS_V2.CHART.COHORT_UNAVAILABLE_DESCRIPTION'),
    };
  }

  let totalInbound = conversationsCount.value;
  let answeredCount = toFiniteNumber(
    summaryData.value.answered_conversations_count
  );
  if (hasDailyTotalAnswered) {
    totalInbound = toFiniteNumber(dailySummary.total);
    answeredCount = toFiniteNumber(dailySummary.answered);
  } else if (hasDailyConvAnswered) {
    totalInbound = toFiniteNumber(dailySummary.conversations_count);
    answeredCount = toFiniteNumber(dailySummary.answered_conversations_count);
  }
  const values = buildCoherentFunnelValues([totalInbound, answeredCount]);
  const answeredPct = safePercent(values[1], values[0]);

  return {
    title: t('REPORTS_V2.OVERVIEW.FUNNEL.TITLE_CHATS'),
    subtitle,
    labels: [
      t('REPORTS_V2.OVERVIEW.FUNNEL.INBOUND'),
      t('REPORTS_V2.OVERVIEW.FUNNEL.ANSWERED'),
    ],
    series: [
      {
        key: 'funnel',
        label: t('REPORTS_V2.OVERVIEW.FUNNEL.SERIES_LABEL'),
        values,
      },
    ],
    summaryLabel: t('REPORTS_V2.CHART.ANSWERED_RATE'),
    summaryValue: formatPercent(answeredPct, localeCode.value),
    emptyTitle: '',
    emptyDescription: '',
  };
});

const formatChartValue = value => formatNumber(value, localeCode.value);

const showRevenueColumn = computed(
  () => profileKind.value === 'clinic' || profileKind.value === 'crm'
);

const targetColumnLabel = computed(() => {
  if (profileKind.value === 'clinic') {
    return t('REPORTS_V2.OVERVIEW.TABLE.TARGET_BOOKINGS');
  }
  if (profileKind.value === 'crm') {
    return t('REPORTS_V2.OVERVIEW.TABLE.TARGET_DEALS');
  }
  return t('REPORTS_V2.OVERVIEW.TABLE.TARGET_RESOLVED');
});

const channelColumns = computed(() => {
  const cols = [
    { key: 'channel', label: t('REPORTS_V2.OVERVIEW.TABLE.CHANNEL') },
    {
      key: 'conversations',
      label: t('REPORTS_V2.OVERVIEW.TABLE.INQUIRIES'),
      numeric: true,
    },
    { key: 'target', label: targetColumnLabel.value, numeric: true },
    {
      key: 'conversion',
      label: t('REPORTS_V2.OVERVIEW.TABLE.CONVERSION'),
      numeric: true,
    },
  ];
  if (showRevenueColumn.value) {
    cols.push({
      key: 'revenue',
      label: t('REPORTS_V2.OVERVIEW.TABLE.REVENUE'),
      numeric: true,
    });
  }
  return cols;
});

const channelRows = computed(() => {
  const inboxMap = new Map(
    (inboxes.value || []).map(inbox => [Number(inbox.id), inbox])
  );
  const summaryByInbox = new Map(
    (inboxSummaryRows.value || []).map(row => [Number(row.id), row])
  );

  const clinicByInbox = new Map();
  const e2eSourceAttr = endToEndData.value?.source_attribution || {};
  const e2eByInbox = Array.isArray(e2eSourceAttr.by_inbox)
    ? e2eSourceAttr.by_inbox
    : [];
  let e2eAllSourceRows = [
    ...(e2eSourceAttr.inboxes || []),
    ...(e2eSourceAttr.meta_ads || []),
    ...(e2eSourceAttr.lead_submissions || []),
  ];
  if (e2eByInbox.length > 0) {
    e2eAllSourceRows = e2eByInbox;
  } else if (
    Array.isArray(e2eSourceAttr.rows) &&
    e2eSourceAttr.rows.length > 0
  ) {
    e2eAllSourceRows = e2eSourceAttr.rows;
  }
  if (e2eAllSourceRows.length > 0) {
    e2eAllSourceRows.forEach(row => {
      const id = Number(row.inbox_id);
      if (!id) return;
      const existing = clinicByInbox.get(id) || {
        name: row.inbox_name,
        channelType: row.channel_type || '',
        leads: 0,
        booked: 0,
        revenue: 0,
      };
      if (!existing.name && row.inbox_name) existing.name = row.inbox_name;
      if (!existing.channelType && row.channel_type) {
        existing.channelType = row.channel_type;
      }
      existing.leads += toFiniteNumber(row.leads_count);
      existing.booked += toFiniteNumber(
        row.booked_leads_count ?? row.bookings_count
      );
      existing.revenue += toFiniteNumber(row.revenue_kzt);
      clinicByInbox.set(id, existing);
    });
  } else {
    const apptRows =
      leadsCurrent.value?.appointment_conversion?.attribution_breakdown || [];
    apptRows.forEach(row => {
      const id = Number(row.inbox_id);
      if (!id) return;
      const existing = clinicByInbox.get(id) || {
        name: row.inbox_name,
        channelType: row.channel_type || '',
        leads: 0,
        booked: 0,
        revenue: 0,
      };
      existing.leads += Number(row.leads_count || 0);
      existing.booked += Number(
        row.booked_leads_count ?? row.appointments_count ?? 0
      );
      existing.revenue += Number(row.completed_revenue_kzt || 0);
      clinicByInbox.set(id, existing);
    });
  }

  const crmByInbox = new Map();
  const rawCrmByInbox =
    crmCurrent.value?.byInbox || crmCurrent.value?.by_inbox || [];
  rawCrmByInbox.forEach(row => {
    const id = Number(row.inboxId ?? row.inbox_id);
    if (!id) return;
    crmByInbox.set(id, {
      name: row.inboxName ?? row.inbox_name,
      createdDeals: Number(
        row.createdDealsCount ?? row.created_deals_count ?? 0
      ),
      wonDeals: Number(row.wonDealsCount ?? row.won_deals_count ?? 0),
      wonAmountMinor: Number(row.wonAmountMinor ?? row.won_amount_minor ?? 0),
      currency: row.currency || crmCurrency.value,
    });
  });

  const allIds = new Set([
    ...inboxMap.keys(),
    ...summaryByInbox.keys(),
    ...clinicByInbox.keys(),
    ...crmByInbox.keys(),
  ]);

  const rows = [];
  allIds.forEach(id => {
    if (
      selectedInboxId.value !== 'all' &&
      Number(selectedInboxId.value) !== id
    ) {
      return;
    }
    const inbox = inboxMap.get(id);
    const sumRow = summaryByInbox.get(id) || {};

    const clinicRow = clinicByInbox.get(id) || {};
    const crmRow = crmByInbox.get(id) || {};

    const name = inbox?.name || crmRow.name || clinicRow.name || `#${id}`;
    const channelType = inbox?.channel_type || clinicRow.channelType || '';
    const convCount = Number(
      sumRow.conversations_count || clinicRow.leads || 0
    );
    const resolvedCount = Number(sumRow.resolved_conversations_count || 0);
    const crmCreatedCount = Number(crmRow.createdDeals || 0);

    let targetVal = resolvedCount;
    let revenueFormatted = '—';
    let revenueRaw = 0;

    if (profileKind.value === 'clinic') {
      targetVal = Number(clinicRow.booked || 0);
      revenueRaw = Number(clinicRow.revenue || 0);
      revenueFormatted = formatCurrencyKzt(revenueRaw, localeCode.value);
    } else if (profileKind.value === 'crm') {
      targetVal = Number(crmRow.wonDeals || 0);
      revenueRaw = Number(crmRow.wonAmountMinor || 0);
      revenueFormatted = formatMinorCurrency(
        revenueRaw,
        crmRow.currency || crmCurrency.value,
        localeCode.value
      );
    }

    const convPct = safePercent(targetVal, convCount);

    if (
      convCount === 0 &&
      targetVal === 0 &&
      crmCreatedCount === 0 &&
      revenueRaw === 0 &&
      !inbox
    ) {
      return;
    }

    rows.push({
      id,
      channel: name,
      dotColor: channelDotColor(channelType, name),
      conversationsCount: convCount,
      conversations: formatNumber(convCount, localeCode.value),
      targetCount: targetVal,
      target: formatNumber(targetVal, localeCode.value),
      conversionPercent: convPct,
      conversion: formatPercent(convPct, localeCode.value),

      revenueRaw,
      revenue: revenueFormatted,
    });
  });

  return rows.sort((a, b) => b.conversationsCount - a.conversationsCount);
});

const channelFooterRow = computed(() => {
  const rows = channelRows.value;
  if (!rows.length) return null;
  const totalConv = rows.reduce((sum, r) => sum + r.conversationsCount, 0);
  const totalTarget = rows.reduce((sum, r) => sum + r.targetCount, 0);
  const totalConvPct = safePercent(totalTarget, totalConv);

  const totalRevRaw = rows.reduce((sum, r) => sum + r.revenueRaw, 0);
  let totalRevenue = '—';
  if (profileKind.value === 'clinic') {
    totalRevenue = formatCurrencyKzt(totalRevRaw, localeCode.value);
  } else if (profileKind.value === 'crm') {
    totalRevenue = formatMinorCurrency(
      totalRevRaw,
      crmCurrency.value,
      localeCode.value
    );
  }

  return {
    channel: t('REPORTS_V2.TABLE.TOTAL'),
    conversations: formatNumber(totalConv, localeCode.value),
    target: formatNumber(totalTarget, localeCode.value),
    conversion: formatPercent(totalConvPct, localeCode.value),

    revenue: totalRevenue,
  };
});

const dynamicsError = computed(
  () => hasError.value || sourceStatus.value.trendCurrent === 'error'
);

const funnelError = computed(() => {
  if (hasError.value) return true;
  if (profileKind.value === 'clinic') {
    return (
      (sourceStatus.value.endToEnd === 'error' &&
        sourceStatus.value.leadsCurrent === 'error') ||
      (sourceStatus.value.endToEnd === 'error' &&
        !currentClinic.value.cohort.available)
    );
  }
  if (profileKind.value === 'crm') {
    return sourceStatus.value.endToEnd === 'error';
  }
  return (
    sourceStatus.value.dailyResponse === 'error' &&
    !hasNumericField(summaryData.value, 'answered_conversations_count')
  );
});

const tableError = computed(
  () =>
    hasError.value ||
    sourceStatus.value.inboxes === 'error' ||
    (profileKind.value === 'clinic' &&
      sourceStatus.value.endToEnd === 'error' &&
      sourceStatus.value.leadsCurrent === 'error') ||
    (profileKind.value === 'crm' && sourceStatus.value.crmCurrent === 'error')
);

const tableErrorTitle = computed(() =>
  sourceStatus.value.inboxes === 'error'
    ? t('REPORTS_V2.ERRORS.CHANNELS_UNAVAILABLE_TITLE')
    : ''
);

const tableErrorDescription = computed(() =>
  sourceStatus.value.inboxes === 'error'
    ? t('REPORTS_V2.ERRORS.CHANNELS_UNAVAILABLE_DESCRIPTION')
    : null
);

const unavailableSources = computed(() => {
  const list = [];
  if (sourceStatus.value.summary === 'error') {
    list.push(t('REPORTS_V2.ERRORS.SOURCES.SUMMARY'));
  }
  if (sourceStatus.value.inboxes === 'error') {
    list.push(t('REPORTS_V2.ERRORS.SOURCES.CHANNELS'));
  }

  if (sourceStatus.value.trendCurrent === 'error') {
    list.push(t('REPORTS_V2.ERRORS.SOURCES.DYNAMICS'));
  }
  if (sourceStatus.value.endToEnd === 'error') {
    list.push(t('REPORTS_V2.ERRORS.SOURCES.END_TO_END'));
  }
  if (
    profileKind.value === 'chats' &&
    sourceStatus.value.dailyResponse === 'error'
  ) {
    list.push(t('REPORTS_V2.ERRORS.SOURCES.DAILY_RESPONSE'));
  }
  if (
    profileKind.value === 'clinic' &&
    sourceStatus.value.leadsCurrent === 'error'
  ) {
    list.push(t('REPORTS_V2.ERRORS.SOURCES.CLINIC'));
  }
  if (
    profileKind.value === 'crm' &&
    sourceStatus.value.crmCurrent === 'error'
  ) {
    list.push(t('REPORTS_V2.ERRORS.SOURCES.CRM'));
  }
  return list;
});

const partialErrorMessage = computed(() => {
  if (isLoading.value || !unavailableSources.value.length) return '';
  return t('REPORTS_V2.ERRORS.PARTIAL_BANNER', {
    sources: unavailableSources.value.join(', '),
  });
});

const clearAllSources = () => {
  summaryData.value = {};
  inboxSummaryRows.value = [];

  currentTimeseries.value = [];
  previousTimeseries.value = [];
  resolvedTimeseries.value = [];
  endToEndData.value = {};
  dailyResponseData.value = {};
  leadsCurrent.value = {};
  leadsPrevious.value = {};
  crmCurrent.value = {};
  crmPrevious.value = {};
  botMetrics.value = {};
};

const fetchPeriodData = async () => {
  periodGeneration += 1;
  const reqId = periodGeneration;
  const reqContextKey = currentContextKey.value;
  if (loadedContextKey.value !== reqContextKey) {
    clearAllSources();
    sourceStatus.value = {};
    hasLoadedOnce.value = false;
  }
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
  } = periods.value;

  const reportType = selectedInboxId.value === 'all' ? 'account' : 'inbox';
  const reportEntityId =
    selectedInboxId.value === 'all' ? undefined : selectedInboxId.value;
  const tzParam = accountTimeZone.value || undefined;

  try {
    const requests = [
      ReportsAPI.getSummary?.(
        since,
        untilExclusive,
        reportType,
        reportEntityId,
        groupBy,
        false,
        {
          timezone: tzParam,
          prevSince,
          prevUntil: prevUntilExclusive,
        }
      ) ?? Promise.resolve({ data: {} }),
      ReportsAPI.getInboxSummary?.({
        since,
        until: untilExclusive,
        businessHours: false,
      }) ?? Promise.resolve({ data: [] }),

      ReportsAPI.getReports?.({
        metric: 'conversations_count',
        from: since,
        to: untilExclusive,
        type: reportType,
        id: reportEntityId,
        groupBy,
        businessHours: false,
        timezone: tzParam,
      }) ?? Promise.resolve({ data: [] }),
      ReportsAPI.getReports?.({
        metric: 'conversations_count',
        from: prevSince,
        to: prevUntilExclusive,
        type: reportType,
        id: reportEntityId,
        groupBy,
        businessHours: false,
        timezone: tzParam,
      }) ?? Promise.resolve({ data: [] }),
      ReportsAPI.getReports?.({
        metric: 'resolutions_count',
        from: since,
        to: untilExclusive,
        type: reportType,
        id: reportEntityId,
        groupBy,
        businessHours: false,
        timezone: tzParam,
      }) ?? Promise.resolve({ data: [] }),
      Promise.resolve().then(
        () =>
          ReportsAPI.getEndToEnd?.({
            from_date: fromDate,
            to_date: toDate,
            ...(reportEntityId ? { inbox_id: reportEntityId } : {}),
          }) ?? { data: {} }
      ),
      typeof StandaloneReportsAPI.getDailyResponse === 'function'
        ? StandaloneReportsAPI.getDailyResponse({
            fromDate,
            toDate,
            ...(reportEntityId ? { inboxId: reportEntityId } : {}),
          })
        : Promise.resolve(null),
    ];

    const clinicPromise = hasScheduling.value
      ? Promise.allSettled([
          StandaloneReportsAPI.getLeads({ fromDate, toDate }),
          StandaloneReportsAPI.getLeads({
            fromDate: prevFromDate,
            toDate: prevToDate,
          }),
        ])
      : Promise.resolve([
          { status: 'skipped', value: null },
          { status: 'skipped', value: null },
        ]);

    const crmInboxFilter = reportEntityId ? { inbox_id: reportEntityId } : {};
    const crmPromise = hasCrmDeals.value
      ? Promise.allSettled([
          CrmReportsAPI.deals({
            since,
            until: untilExclusive,
            group_by: groupBy,
            ...(tzParam ? { timezone: tzParam } : {}),
            ...crmInboxFilter,
          }),
          CrmReportsAPI.deals({
            since: prevSince,
            until: prevUntilExclusive,
            group_by: groupBy,
            ...(tzParam ? { timezone: tzParam } : {}),
            ...crmInboxFilter,
          }),
        ])
      : Promise.resolve([
          { status: 'skipped', value: null },
          { status: 'skipped', value: null },
        ]);

    const botPromise =
      !hasScheduling.value && !hasCrmDeals.value
        ? Promise.allSettled([
            ReportsAPI.getBotMetrics({ from: since, to: untilExclusive }),
          ]).then(res => res[0])
        : Promise.resolve({ status: 'skipped', value: null });

    const [
      coreSettled,
      [leadsCurSettled, leadsPrevSettled],
      [crmCurSettled, crmPrevSettled],
      botSettled,
    ] = await Promise.all([
      Promise.allSettled(requests),
      clinicPromise,
      crmPromise,
      botPromise,
    ]);

    if (
      reqId !== periodGeneration ||
      reqContextKey !== currentContextKey.value
    ) {
      return;
    }

    const [
      summaryRes,
      inboxRes,

      trendCurRes,
      trendPrevRes,
      resolvedTrendRes,
      endToEndRes,
      dailyRespRes,
    ] = coreSettled;

    const toStatus = item => {
      if (!item || item.status === 'skipped') return 'skipped';
      return item.status === 'fulfilled' ? 'ok' : 'error';
    };

    sourceStatus.value = {
      summary: toStatus(summaryRes),
      inboxes: toStatus(inboxRes),

      trendCurrent: toStatus(trendCurRes),
      trendPrevious: toStatus(trendPrevRes),
      trendResolved: toStatus(resolvedTrendRes),
      endToEnd: toStatus(endToEndRes),
      dailyResponse: toStatus(dailyRespRes),
      leadsCurrent: toStatus(leadsCurSettled),
      leadsPrevious: toStatus(leadsPrevSettled),
      crmCurrent: toStatus(crmCurSettled),
      crmPrevious: toStatus(crmPrevSettled),
      bot: toStatus(botSettled),
    };

    const leadsCurOk = leadsCurSettled?.status === 'fulfilled';
    const crmCurOk = crmCurSettled?.status === 'fulfilled';

    loadedContextKey.value = reqContextKey;
    if (
      summaryRes.status === 'rejected' &&
      inboxRes.status === 'rejected' &&
      endToEndRes.status === 'rejected' &&
      !leadsCurOk &&
      !crmCurOk
    ) {
      clearAllSources();
      hasError.value = true;
      return;
    }

    const applySource = (_key, ok, targetRef, value, emptyValue) => {
      targetRef.value = ok ? value : emptyValue;
    };

    applySource(
      'summary',
      summaryRes.status === 'fulfilled',
      summaryData,
      summaryRes.value?.data || {},
      {}
    );
    applySource(
      'inboxes',
      inboxRes.status === 'fulfilled',
      inboxSummaryRows,
      Array.isArray(inboxRes.value?.data) ? inboxRes.value.data : [],
      []
    );

    applySource(
      'trendCurrent',
      trendCurRes.status === 'fulfilled',
      currentTimeseries,
      Array.isArray(trendCurRes.value?.data) ? trendCurRes.value.data : [],
      []
    );
    applySource(
      'trendPrevious',
      trendPrevRes.status === 'fulfilled',
      previousTimeseries,
      Array.isArray(trendPrevRes.value?.data) ? trendPrevRes.value.data : [],
      []
    );
    applySource(
      'trendResolved',
      resolvedTrendRes?.status === 'fulfilled',
      resolvedTimeseries,
      Array.isArray(resolvedTrendRes?.value?.data)
        ? resolvedTrendRes.value.data
        : [],
      []
    );
    applySource(
      'endToEnd',
      endToEndRes?.status === 'fulfilled',
      endToEndData,
      endToEndRes?.value?.data || {},
      {}
    );
    applySource(
      'dailyResponse',
      Boolean(dailyRespRes?.status === 'fulfilled' && dailyRespRes.value),
      dailyResponseData,
      dailyRespRes?.value?.data?.payload || dailyRespRes?.value?.data || {},
      {}
    );
    applySource(
      'leadsCurrent',
      leadsCurOk,
      leadsCurrent,
      leadsCurSettled?.value?.data?.payload || {},
      {}
    );
    applySource(
      'leadsPrevious',
      leadsPrevSettled?.status === 'fulfilled',
      leadsPrevious,
      leadsPrevSettled?.value?.data?.payload || {},
      {}
    );
    applySource(
      'crmCurrent',
      crmCurOk,
      crmCurrent,
      normalizePayload(crmCurSettled?.value?.data) || {},
      {}
    );
    applySource(
      'crmPrevious',
      crmPrevSettled?.status === 'fulfilled',
      crmPrevious,
      normalizePayload(crmPrevSettled?.value?.data) || {},
      {}
    );
    applySource(
      'bot',
      botSettled?.status === 'fulfilled',
      botMetrics,
      botSettled?.value?.data || {},
      {}
    );

    hasLoadedOnce.value = true;
  } catch {
    if (reqId === periodGeneration) {
      clearAllSources();
      hasError.value = true;
    }
  } finally {
    if (reqId === periodGeneration) {
      isLoading.value = false;
    }
  }
};

const exportOverviewCsv = async () => {
  const { fromDate, toDate, until } = periods.value;
  const inboxParam =
    selectedInboxId.value === 'all' ? undefined : selectedInboxId.value;
  if (ReportsAPI.getEndToEndCsv) {
    try {
      const res = await ReportsAPI.getEndToEndCsv({
        from_date: fromDate,
        to_date: toDate,
        section: 'summary',
        ...(inboxParam ? { inbox_id: inboxParam } : {}),
      });
      if (typeof res?.data === 'string' && res.data.trim()) {
        downloadCsvFile(
          `end_to_end_overview_${fromDate}_${toDate}.csv`,
          res.data
        );
        return;
      }
    } catch {
      // Fall back to visible channel table export
    }
  }
  const cols = channelColumns.value;
  const escapeCsv = val => `"${String(val ?? '').replace(/"/g, '""')}"`;
  const lines = [
    cols.map(c => escapeCsv(c.label)).join(','),
    ...channelRows.value.map(row =>
      cols.map(c => escapeCsv(row[c.key])).join(',')
    ),
  ];
  downloadCsvFile(
    generateFileName({ type: 'overview-channels', to: until }),
    `\uFEFF${lines.join('\n')}`
  );
};

watch([preset, customFrom, customTo, selectedInboxId], () => {
  fetchPeriodData();
});

watch([accountId, hasCrmDeals, hasScheduling], () => {
  fetchPeriodData();
});

onMounted(() => {
  if (!(inboxes.value || []).length) {
    store.dispatch('inboxes/get').catch(() => {});
  }
  fetchPeriodData();
});

onBeforeUnmount(() => {
  periodGeneration += 1;
});
</script>

<template>
  <div
    class="flex min-w-0 flex-col gap-5 pb-8"
    data-test-id="reports-overview-v2"
  >
    <ReportPeriodToolbar
      v-model:preset="preset"
      v-model:from-date="customFrom"
      v-model:to-date="customTo"
      :title="t('REPORTS_V2.OVERVIEW.TITLE')"
    >
      <template #filters>
        <SelectMenu
          v-model="selectedInboxId"
          :options="inboxOptions"
          :label="selectedInboxLabel"
          variant="outline"
          size="sm"
          sub-menu-position="bottom"
          sub-menu-align="start"
        />
      </template>

      <template #actions>
        <Button
          variant="outline"
          color="slate"
          size="sm"
          icon="i-lucide-download"
          :label="t('REPORTS_V2.EXPORT_CSV')"
          data-test-id="overview-export-button"
          @click="exportOverviewCsv"
        />
      </template>
    </ReportPeriodToolbar>

    <div
      v-if="partialErrorMessage"
      role="alert"
      data-state="error"
      data-test-id="overview-partial-error"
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
        @click="fetchPeriodData"
      />
    </div>

    <!-- Row 1: Uniform hairline KPI cards -->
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

    <!-- Row 2: Dynamics (left 1.48fr) + Funnel (right 1fr) side-by-side -->
    <div
      class="grid min-w-0 grid-cols-1 gap-4 xl:grid-cols-[minmax(0,1.48fr)_minmax(0,1fr)]"
      data-test-id="overview-charts-grid"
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
        :error="dynamicsError"
        data-test-id="overview-dynamics-chart"
        @retry="fetchPeriodData"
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
        :error="funnelError"
        data-test-id="overview-funnel-chart"
        @retry="fetchPeriodData"
      />
    </div>

    <!-- Row 3: Executive channels breakdown table with bold total footer -->
    <DsCard
      :padded="false"
      :title="t('REPORTS_V2.OVERVIEW.TABLE.TITLE')"
      data-test-id="overview-channels-section"
    >
      <ReportTableSkeleton v-if="isInitialLoading" :columns="channelColumns" />
      <DsState
        v-else-if="tableError"
        state="error"
        compact
        :title="tableErrorTitle"
        :description="tableErrorDescription"
        @retry="fetchPeriodData"
      />
      <div
        v-else
        class="min-h-[248px] transition-opacity duration-150"
        :class="{ 'opacity-60': isLoading }"
      >
        <DsTable
          :columns="channelColumns"
          :rows="channelRows"
          :footer-row="channelFooterRow"
          row-key="id"
          :caption="t('REPORTS_V2.OVERVIEW.TABLE.TITLE')"
          :empty-text="t('REPORTS_V2.OVERVIEW.TABLE.EMPTY')"
        >
          <template #cell-channel="{ row }">
            <span
              class="inline-flex items-center gap-2 font-medium text-n-slate-12"
            >
              <span
                class="size-2 shrink-0 rounded-full"
                :style="{ backgroundColor: row.dotColor }"
                aria-hidden="true"
              />
              <span>{{ row.channel }}</span>
            </span>
          </template>
          <template #cell-conversion="{ row }">
            <DsMeter
              :value="row.conversionPercent"
              :formatted-value="row.conversion"
              align="end"
              tone="slate"
              :label="t('REPORTS_V2.OVERVIEW.TABLE.CONVERSION')"
            />
          </template>
        </DsTable>
      </div>
    </DsCard>
  </div>
</template>

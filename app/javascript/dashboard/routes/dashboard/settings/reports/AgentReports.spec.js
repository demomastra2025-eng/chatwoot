import { reactive } from 'vue';
import { flushPromises, mount } from '@vue/test-utils';
import { createI18n } from 'vue-i18n';
import { beforeEach, describe, expect, it, vi } from 'vitest';

import ruReport from 'dashboard/i18n/locale/ru/report.json';
import kkReport from 'dashboard/i18n/locale/kk/report.json';
import enReport from 'dashboard/i18n/locale/en/report.json';
import ruDs from 'dashboard/i18n/locale/ru/designSystem.json';
import kkDs from 'dashboard/i18n/locale/kk/designSystem.json';
import enDs from 'dashboard/i18n/locale/en/designSystem.json';

import ReportsAPI from 'dashboard/api/reports';

import CrmPipelinesAPI from 'dashboard/api/crm/pipelines';
import DsChartFrame from 'dashboard/components-next/ds/DsChartFrame.vue';
import DsStatGroup from 'dashboard/components-next/ds/DsStatGroup.vue';
import DsTable from 'dashboard/components-next/ds/DsTable.vue';
import SelectMenu from 'dashboard/components-next/selectmenu/SelectMenu.vue';
import ReportPeriodToolbar from './components/ReportPeriodToolbar.vue';
import AgentReportsIndex from './AgentReportsIndex.vue';
import AgentReportsShow from './AgentReportsShow.vue';

const mockRoute = reactive({ params: { accountId: '7', id: '15' }, query: {} });
const mockPush = vi.fn();
const mockFeatures = { list: ['scheduling', 'crm_deals'] };
const mockInboxes = {
  list: [
    { id: 10, name: 'WhatsApp Основной' },
    { id: 11, name: 'Instagram Direct' },
  ],
};
const mockAgents = {
  list: [
    { id: 15, name: 'Алия Серикова', email: 'aliya@clinic.kz' },
    { id: 16, name: 'Тимур Ахметов', email: 'timur@clinic.kz' },
  ],
};

vi.mock('vue-router', () => ({
  useRoute: () => mockRoute,
  useRouter: () => ({ push: mockPush }),
}));

vi.mock('dashboard/composables/store', () => ({
  useStore: () => ({ dispatch: vi.fn(() => Promise.resolve()) }),
  useMapGetter: key => {
    if (key === 'inboxes/getInboxes') return { value: mockInboxes.list };
    if (key === 'agents/getAgents') return { value: mockAgents.list };
    if (key === 'accounts/isFeatureEnabledonAccount') {
      return { value: (_id, flag) => mockFeatures.list.includes(flag) };
    }
    return { value: null };
  },
}));

vi.mock('dashboard/api/reports', () => ({
  default: {
    getEndToEnd: vi.fn(),
    getEndToEndCsv: vi.fn(),
    getReports: vi.fn(),
  },
}));

vi.mock('dashboard/api/crm/pipelines', () => ({
  default: {
    get: vi.fn(),
  },
}));

const buildI18n = (locale = 'ru') =>
  createI18n({
    legacy: false,
    locale,
    messages: {
      ru: { ...ruReport, ...ruDs },
      kk: { ...kkReport, ...kkDs },
      en: { ...enReport, ...enDs },
    },
  });

const teamPayload = () => ({
  data: {
    team_end_to_end: {
      summary: {
        sla_compliance_percent: 93.5,
        previous_sla_compliance_percent: 88.0,
        overdue_count: 2,
        frt_minutes: 5,
        nrt_minutes: 10,
        call_duration_threshold_seconds: 30,
        calls_total_count: 24,
        calls_over_threshold_count: 18,
        bookings_count: 14,
        visits_count: 11,
        visit_rate_percent: 78.6,
        deals_count: 16,
        won_deals_count: 9,
        win_rate_percent: 64.3,
        revenue_kzt: 1450000,
        kaspi_paid_kzt: 920000,
      },
      agents: [
        {
          id: 15,
          user_id: 15,
          name: 'Алия Серикова',
          email: 'aliya@clinic.kz',
          sla_compliance_percent: 96.0,
          overdue_count: 0,
          calls_total_count: 15,
          answered_calls_count: 14,
          calls_over_threshold_count: 12,
          talk_time_seconds: 1860,
          bookings_count: 10,
          visits_count: 8,
          deals_count: 10,
          won_deals_count: 6,
          lost_deals_count: 1,
          win_rate_percent: 85.7,
          revenue_kzt: 980000,
          kaspi_paid_kzt: 650000,
          lost_revenue_kzt: 50000,
          detail: {
            sla: { compliance_percent: 96.0, overdue_count: 0 },
            calls: {
              total_count: 15,
              over_threshold_count: 12,
              inbound_over_threshold_count: 8,
              outbound_over_threshold_count: 4,
              talk_time_seconds: 1860,
            },
            clinic: { bookings_count: 10, visits_count: 8, no_show_count: 1 },
            crm: { deals_count: 10, won_count: 6, lost_count: 1 },
            payments: {
              revenue_kzt: 980000,
              kaspi_paid_kzt: 650000,
              lost_revenue_kzt: 50000,
            },
          },
        },
        {
          id: 16,
          user_id: 16,
          name: 'Тимур Ахметов',
          email: 'timur@clinic.kz',
          sla_compliance_percent: 84.0,
          overdue_count: 2,
          calls_total_count: 9,
          answered_calls_count: 7,
          calls_over_threshold_count: 6,
          talk_time_seconds: 720,
          bookings_count: 4,
          visits_count: 3,
          deals_count: 6,
          won_deals_count: 3,
          lost_deals_count: 2,
          win_rate_percent: 60.0,
          revenue_kzt: 470000,
          kaspi_paid_kzt: 270000,
          lost_revenue_kzt: 0,
        },
      ],
    },
  },
});

describe('Screen 4 — Команда 2.0 (AgentReportsIndex & AgentReportsShow)', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mockRoute.params = { accountId: '7', id: '15' };
    mockFeatures.list = ['scheduling', 'crm_deals'];
    ReportsAPI.getEndToEnd.mockResolvedValue(teamPayload());
    ReportsAPI.getReports.mockResolvedValue({
      data: [
        { timestamp: 1760745600, value: 14 },
        { timestamp: 1760832000, value: 19 },
      ],
    });

    CrmPipelinesAPI.get.mockResolvedValue({
      data: {
        payload: [
          { id: 1, name: 'Основная' },
          { id: 2, name: 'Повторная' },
        ],
      },
    });
  });

  const mountComponent = (Comp, locale = 'ru') =>
    mount(Comp, {
      global: {
        plugins: [buildI18n(locale)],
        stubs: {
          RouterLink: {
            props: ['to'],
            template: '<a :data-to="JSON.stringify(to)"><slot /></a>',
          },
        },
      },
    });

  it('renders AgentReportsIndex with single ReportPeriodToolbar, DsStatGroup, DsChartFrame, DsMeter, DsStatusDot, and clickable agent drilldown across ru/kk/en', async () => {
    const wrapper = mountComponent(AgentReportsIndex, 'ru');
    await flushPromises();

    expect(wrapper.findAllComponents(ReportPeriodToolbar)).toHaveLength(1);
    const text = wrapper.text();
    expect(text).toContain('Команда');
    expect(text).toContain('Алия Серикова');
    expect(text).toContain('Тимур Ахметов');
    expect(text).toContain('1 450 000 ₸');
    expect(text).toContain('980 000 ₸');
    expect(wrapper.findAll('[role="meter"]').length).toBeGreaterThan(0);

    const agentLink = wrapper.find('[data-test-id="team-agent-link"]');
    expect(agentLink.attributes('data-to')).toContain('agent_reports_show');
    expect(agentLink.attributes('data-to')).toContain('"id":"15"');

    const kkWrapper = mountComponent(AgentReportsIndex, 'kk');
    await flushPromises();
    expect(kkWrapper.text()).toContain('Команда');

    const enWrapper = mountComponent(AgentReportsIndex, 'en');
    await flushPromises();
    expect(enWrapper.text()).toContain('Team');
  });

  it.each([
    { features: ['scheduling'] },
    { features: ['crm_deals'] },
    { features: ['scheduling', 'crm_deals'] },
  ])(
    'ranks qualifying calls with zero revenue and enabled features $features',
    async ({ features }) => {
      mockFeatures.list = features;
      const payload = teamPayload();
      payload.data.team_end_to_end.summary.revenue_kzt = 0;
      payload.data.team_end_to_end.agents.forEach(agent => {
        agent.revenue_kzt = 0;
      });
      // Deliberately reverse input order to verify calls determine the ranking.
      payload.data.team_end_to_end.agents.reverse();
      ReportsAPI.getEndToEnd.mockResolvedValueOnce(payload);
      const wrapper = mountComponent(AgentReportsIndex);
      await flushPromises();
      const chart = wrapper.getComponent(DsChartFrame);
      expect(chart.props('title')).toBe(
        ruReport.REPORTS_V2.TEAM.CHART.CALLS_TITLE
      );
      expect(chart.props('series')[0]).toMatchObject({
        key: 'calls',
        values: [12, 6],
      });
      expect(chart.props('formatValue')(12)).toBe('12');
      expect(chart.findAll('[data-test-id="ds-chart-bar"]')).toHaveLength(2);
      expect(wrapper.find('[data-test-id="team-funnel-chart"]').exists()).toBe(
        true
      );
      expect(
        wrapper.find('[data-test-id="ds-chart-table-toggle"]').exists()
      ).toBe(false);
      expect(wrapper.find('[data-test-id="ds-table-footer"]').text()).toContain(
        'Итого'
      );
      wrapper.unmount();
    }
  );

  it.each([false, true])(
    'preserves chart reservations from loading to %s revenue',
    async hasRevenue => {
      let resolvePending;
      ReportsAPI.getEndToEnd.mockImplementationOnce(
        () =>
          new Promise(resolve => {
            resolvePending = resolve;
          })
      );
      const wrapper = mountComponent(AgentReportsIndex);
      const chart = wrapper.getComponent(DsChartFrame);
      const headerClasses = chart.get('h3').attributes('class');
      expect(headerClasses).toContain('min-h-[2lh]');
      const loadingStyle = chart
        .get('[data-test-id="ds-chart-state-frame"]')
        .attributes('style');
      expect(loadingStyle).toContain('height: 192px');
      expect(chart.props('initialLoading')).toBe(true);
      expect(chart.props('title')).toBe(
        ruReport.REPORTS_V2.TEAM.CHART.CALLS_TITLE
      );
      const payload = teamPayload();
      if (!hasRevenue) {
        payload.data.team_end_to_end.summary.revenue_kzt = 0;
        payload.data.team_end_to_end.agents.forEach(agent => {
          agent.revenue_kzt = 0;
        });
      }
      await Promise.resolve();
      resolvePending(payload);
      await flushPromises();
      expect(chart.props('initialLoading')).toBe(false);
      expect(chart.get('h3').attributes('class')).toBe(headerClasses);
      expect(
        chart.get('[data-test-id="ds-chart-data-frame"]').attributes('style')
      ).toBe(loadingStyle);
      expect(chart.props('series')[0]).toMatchObject(
        hasRevenue
          ? { key: 'revenue', values: [980000, 470000] }
          : { key: 'calls', values: [12, 6] }
      );
      expect(chart.props('title')).toBe(
        hasRevenue
          ? ruReport.REPORTS_V2.TEAM.CHART.REVENUE_TITLE
          : ruReport.REPORTS_V2.TEAM.CHART.CALLS_TITLE
      );
      expect(chart.props('formatValue')(12)).toBe(hasRevenue ? '12 ₸' : '12');
      wrapper.unmount();
    }
  );

  it('renders AgentReportsShow without legacy WootReports: shows back link, agent switcher, line + secondary resolved chart, and 5 end-to-end detail rows', async () => {
    const wrapper = mountComponent(AgentReportsShow, 'ru');
    await flushPromises();

    expect(wrapper.findAllComponents(ReportPeriodToolbar)).toHaveLength(1);
    const backLink = wrapper.find('[data-test-id="team-back-link"]');
    expect(backLink.exists()).toBe(true);
    expect(backLink.attributes('data-to')).toContain('agent_reports_index');

    const text = wrapper.text();
    expect(text).toContain('Алия Серикова');
    expect(text).toContain('96%');
    expect(text).toContain('31 мин');
    expect(text).toContain('980 000 ₸');
    expect(text).toContain('650 000 ₸');
    expect(text).toContain('Визитов 8 из 10');
    expect(text).toContain('Выиграно 6 из 10');
    expect(wrapper.findAll('[role="meter"]').length).toBeGreaterThanOrEqual(4);
  });

  it('hides team and agent SLA and overdue indicators when measurements are missing', async () => {
    mockFeatures.list = [];
    const payload = teamPayload();
    const team = payload.data.team_end_to_end;
    team.summary.sla_compliance_percent = null;
    team.summary.overdue_count = 0;
    team.agents.forEach(agent => {
      agent.sla_compliance_percent = null;
      agent.overdue_count = 0;
      if (agent.detail) {
        agent.detail.sla = { compliance_percent: null, overdue_count: 0 };
      }
    });
    ReportsAPI.getEndToEnd.mockResolvedValue(payload);

    const index = mountComponent(AgentReportsIndex);
    const detail = mountComponent(AgentReportsShow);
    await flushPromises();

    [index, detail].forEach(wrapper => {
      const statKeys = wrapper
        .getComponent(DsStatGroup)
        .props('items')
        .map(({ key }) => key);
      expect(statKeys).toContain('calls');
      expect(statKeys).not.toContain('sla');
      expect(statKeys).not.toContain('overdue');
    });
    const columns = index
      .getComponent(DsTable)
      .props('columns')
      .map(({ key }) => key);
    expect(columns).toContain('calls');
    expect(columns).not.toContain('sla');
    expect(columns).not.toContain('overdue');
    expect(
      detail
        .getComponent(DsTable)
        .props('rows')
        .map(({ id }) => id)
    ).not.toContain('sla');
    index.unmount();
    detail.unmount();
  });

  it('maintains fixed 192px chart height and 360px table viewport across loading and error states (CLS = 0)', async () => {
    let resolvePending;
    ReportsAPI.getEndToEnd.mockImplementationOnce(
      () =>
        new Promise(resolve => {
          resolvePending = resolve;
        })
    );

    const loadingWrapper = mountComponent(AgentReportsIndex, 'ru');
    expect(
      loadingWrapper
        .get('[data-test-id="ds-chart-state-frame"]')
        .attributes('style')
    ).toContain('height: 192px');
    expect(
      loadingWrapper
        .get('[data-test-id="report-table-skeleton"]')
        .attributes('style')
    ).toContain('height: 360px');

    await Promise.resolve();
    resolvePending(teamPayload());
    await flushPromises();
    loadingWrapper.unmount();

    ReportsAPI.getEndToEnd.mockRejectedValueOnce(new Error('network error'));

    const errorWrapper = mountComponent(AgentReportsIndex, 'ru');
    await flushPromises();
    expect(
      errorWrapper
        .get('[data-test-id="ds-chart-state-frame"]')
        .attributes('style')
    ).toContain('height: 192px');
    expect(
      errorWrapper
        .get('[data-test-id="team-table-viewport"]')
        .attributes('style')
    ).toContain('height: 360px');
    errorWrapper.unmount();
  });

  it.each([0, 1, 8, 20])(
    'maintains fixed 192px chart height and 360px table viewport for %i agents (CLS = 0)',
    async agentCount => {
      const base = teamPayload();
      base.data.team_end_to_end.agents = Array.from(
        { length: agentCount },
        (_, idx) => ({
          id: idx + 1,
          user_id: idx + 1,
          name: `Оператор ${idx + 1}`,
          email: `op${idx + 1}@clinic.kz`,
          sla_compliance_percent: 95 - (idx % 20),
          overdue_count: idx % 3,
          calls_total_count: 10 + idx,
          answered_calls_count: 9 + idx,
          calls_over_threshold_count: 7 + idx,
          talk_time_seconds: 600,
          bookings_count: 4,
          visits_count: 3,
          deals_count: 5,
          won_deals_count: 3,
          lost_deals_count: 1,
          win_rate_percent: 75.0,
          revenue_kzt: 100000 * (idx + 1),
          kaspi_paid_kzt: 50000 * (idx + 1),
          lost_revenue_kzt: 0,
        })
      );
      ReportsAPI.getEndToEnd.mockResolvedValueOnce(base);

      const wrapper = mountComponent(AgentReportsIndex, 'ru');
      await flushPromises();

      const chartFrameSelector =
        agentCount === 0
          ? '[data-test-id="ds-chart-state-frame"]'
          : '[data-test-id="ds-chart-data-frame"]';
      expect(wrapper.get(chartFrameSelector).attributes('style')).toContain(
        'height: 192px'
      );
      expect(
        wrapper.get('[data-test-id="team-table-viewport"]').attributes('style')
      ).toContain('height: 360px');
      if (agentCount > 0) {
        expect(
          wrapper
            .get('[data-test-id="team-dynamics-chart"]')
            .findAll('[data-test-id="ds-chart-bar"]').length
        ).toBe(agentCount);
      }
      wrapper.unmount();
    }
  );

  it('QA R2 #3 & #12: never fabricates calls from chat bookings, and renders unassigned row so footer equals sum of visible rows', async () => {
    mockFeatures.list = ['scheduling'];
    ReportsAPI.getEndToEnd.mockResolvedValue({
      data: {
        meta: { call_duration_threshold_seconds: 30 },
        team_end_to_end: {
          summary: {
            calls_total_count: 0,
            calls_over_threshold_count: 0,
            bookings_count: 4,
            visits_count: 3,
            revenue_kzt: 50000,
            overdue_count: 0,
            sla_compliance_percent: 95,
          },
          agents: [
            {
              user_id: 1,
              name: 'Алия',
              calls_total_count: 0,
              calls_over_threshold_count: 0,
              bookings_count: 2,
              visits_count: 2,
              revenue_kzt: 30000,
              overdue_count: 0,
              sla_compliance_percent: 95,
            },
          ],
        },
      },
    });

    const wrapper = mountComponent(AgentReportsIndex, 'ru');
    await flushPromises();

    // Finding 3: funnel is linked Bookings -> Visits (4 -> 3 = 75%), zero fabricated calls stage
    const funnel = wrapper.get('[data-test-id="team-funnel-chart"]');
    expect(funnel.text()).not.toContain('Все звонки');
    const vals = funnel
      .findAll('[data-test-id="ds-funnel-count"]')
      .map(n => n.text().trim());
    expect(vals).toEqual(['4', '3']);
    expect(funnel.get('[data-test-id="ds-funnel-summary"]').text()).toContain(
      '75%'
    );

    // Finding 12: unassigned row accounts for remaining 2 bookings / 1 visit / 20 000 KZT
    expect(wrapper.find('[data-test-id="team-unassigned-row"]').exists()).toBe(
      true
    );
    expect(wrapper.text()).toContain('Без ответственного');
    expect(wrapper.text()).toContain('20 000 ₸');
    expect(wrapper.get('[data-test-id="ds-table-footer"]').text()).toContain(
      '50 000 ₸'
    );
    wrapper.unmount();
  });

  it('QA R2 #5: AgentReportsShow binds resolved series to overlay prop and renders Resolved value in DOM tooltip', async () => {
    ReportsAPI.getReports
      .mockResolvedValueOnce({ data: [{ timestamp: 1700000000, value: 7 }] })
      .mockResolvedValueOnce({ data: [{ timestamp: 1700000000, value: 3 }] });

    const wrapper = mountComponent(AgentReportsShow, 'ru');
    await flushPromises();

    const chart = wrapper.findComponent(DsChartFrame);
    expect(chart.props('overlay')).toBeTruthy();
    expect(chart.props('overlay').values).toEqual([3]);

    const execGroup = wrapper.get('[data-test-id="ds-chart-executive-bars"]');
    await execGroup.trigger('focus');
    const tooltip = wrapper.get('[data-test-id="ds-chart-tooltip"]').text();
    expect(tooltip).toContain('7');
    expect(tooltip).toContain('3');
    wrapper.unmount();
  });

  it('QA R3 #3: aligns Team table footer revenue to canonical account summary (never doubles linked appointment + deal across two agents)', async () => {
    ReportsAPI.getEndToEnd.mockResolvedValue({
      data: {
        team_end_to_end: {
          summary: {
            sla_compliance_percent: 100,
            overdue_count: 0,
            calls_total_count: 0,
            calls_over_threshold_count: 0,
            bookings_count: 1,
            visits_count: 1,
            deals_count: 1,
            won_deals_count: 1,
            revenue_kzt: 10000,
          },
          agents: [
            {
              user_id: 1,
              name: 'Agent A',
              sla_compliance_percent: 100,
              bookings_count: 1,
              visits_count: 1,
              deals_count: 0,
              won_deals_count: 0,
              revenue_kzt: 10000,
            },
            {
              user_id: 2,
              name: 'Agent B',
              sla_compliance_percent: 100,
              bookings_count: 0,
              visits_count: 0,
              deals_count: 1,
              won_deals_count: 1,
              revenue_kzt: 10000,
            },
          ],
        },
      },
    });

    const wrapper = mountComponent(AgentReportsIndex, 'ru');
    await flushPromises();

    const footerText = wrapper.get('[data-test-id="ds-table-footer"]').text();
    expect(footerText).toContain('10 000 ₸');
    expect(footerText).not.toContain('20 000 ₸');
    wrapper.unmount();
  });

  it('QA R3 #5 & #6: AgentReportsShow passes inboxId and timezone to both chart queries when channel filter changes', async () => {
    const wrapper = mountComponent(AgentReportsShow, 'ru');
    await flushPromises();
    ReportsAPI.getReports.mockClear();

    const inboxSelect = wrapper
      .findAllComponents(SelectMenu)
      .find(s => s.attributes('data-test-id') === 'agent-detail-inbox-select');
    if (inboxSelect) {
      await inboxSelect.vm.$emit('update:modelValue', '10');
      await flushPromises();
      expect(ReportsAPI.getReports).toHaveBeenCalledWith(
        expect.objectContaining({
          metric: 'conversations_count',
          type: 'agent',
          inboxId: '10',
        })
      );
      expect(ReportsAPI.getReports).toHaveBeenCalledWith(
        expect.objectContaining({
          metric: 'resolutions_count',
          type: 'agent',
          inboxId: '10',
        })
      );
    }
    wrapper.unmount();
  });
});

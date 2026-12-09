import { flushPromises, mount } from '@vue/test-utils';
import { beforeEach, describe, expect, it, vi } from 'vitest';

import { nextTick } from 'vue';
import CrmReportsAPI from 'dashboard/api/crm/reports';
import DealReports from './DealReports.vue';
import BarChart from 'shared/components/charts/BarChart.vue';
import DoughnutChart from 'shared/components/charts/DoughnutChart.vue';
import LineChart from 'shared/components/charts/LineChart.vue';
import CRMActivityReports from './components/CRMActivityReports.vue';
import { resolveCssRgbToken } from './helpers/chartThemeColors';

vi.mock('dashboard/api/crm/reports', () => ({
  default: {
    deals: vi.fn(),
    dealsWithoutNextAction: vi.fn(),
    funnels: vi.fn(),
    managerEffectiveness: vi.fn(),
    stageDurations: vi.fn(),
    taskResults: vi.fn(),
  },
}));

vi.mock('dashboard/composables', () => ({
  useAlert: vi.fn(),
}));

vi.mock('vue-i18n', () => ({
  useI18n: () => ({
    locale: { value: 'en' },
    t: key => key,
  }),
}));

const response = rows => ({ data: { meta: {}, payload: { rows } } });

describe('DealReports', () => {
  beforeEach(() => {
    vi.resetAllMocks();
    CrmReportsAPI.deals.mockRejectedValue(
      new Error('Deals report unavailable')
    );
    CrmReportsAPI.managerEffectiveness.mockResolvedValue(response([]));
    CrmReportsAPI.stageDurations.mockResolvedValue(response([]));
    CrmReportsAPI.taskResults.mockResolvedValue(response([]));
    CrmReportsAPI.dealsWithoutNextAction.mockResolvedValue(
      response([{ no_action_count: 1 }])
    );
  });

  it('keeps the activity section available after the existing deal report fails', async () => {
    const from = Math.floor(new Date(2026, 9, 1, 0, 0, 0).getTime() / 1000);
    const to = Math.floor(new Date(2026, 9, 4, 23, 59, 59).getTime() / 1000);
    const reportFiltersStub = {
      emits: ['filterChange'],
      mounted() {
        this.$emit('filterChange', { from, to, groupBy: { period: 'day' } });
      },
      template: '<div />',
    };

    const wrapper = mount(DealReports, {
      global: {
        mocks: { $t: key => key },
        stubs: {
          BarChart: true,
          DoughnutChart: true,
          LineChart: true,
          ReportFilters: reportFiltersStub,
          ReportHeader: true,
        },
      },
    });
    await flushPromises();

    const activityButton = wrapper
      .findAll('button')
      .find(button =>
        button.text().includes('CRM_DEAL_REPORTS.SECTIONS.ACTIVITY.TITLE')
      );
    expect(activityButton).toBeDefined();

    await activityButton.trigger('click');
    await flushPromises();

    expect(wrapper.findComponent(CRMActivityReports).exists()).toBe(true);
    expect(CrmReportsAPI.stageDurations).toHaveBeenCalledWith({
      as_of_date: '2026-10-04',
      from_date: '2026-10-01',
      to_date: '2026-10-04',
    });
    expect(CrmReportsAPI.dealsWithoutNextAction).toHaveBeenCalledWith();
  });

  it('resolves CSS token colors to valid Canvas2D rgb/rgba strings without var(--) across light and dark themes', () => {
    document.body.classList.remove('dark');
    document.documentElement.classList.remove('dark');
    document.documentElement.style.setProperty('--blue-9', '39 129 246');
    document.body.style.removeProperty('--solid-2');

    expect(resolveCssRgbToken('--blue-9')).toBe('rgb(39, 129, 246)');
    expect(resolveCssRgbToken('--blue-9', 0.12)).toBe(
      'rgba(39, 129, 246, 0.12)'
    );
    expect(resolveCssRgbToken('--solid-2')).toBe('rgb(255, 255, 255)');

    document.body.classList.add('dark');
    expect(resolveCssRgbToken('--solid-2')).toBe('rgb(29, 30, 36)');

    document.body.style.setProperty('--solid-2', '20 21 26');
    expect(resolveCssRgbToken('--solid-2')).toBe('rgb(20, 21, 26)');

    document.body.style.removeProperty('--solid-2');
    document.documentElement.style.removeProperty('--blue-9');
    document.body.classList.remove('dark');
  });

  it('passes resolved rgb/rgba colors (never raw var(--)) to all 6 Chart.js datasets and recomputes on theme switch', async () => {
    document.body.classList.remove('dark');
    CrmReportsAPI.deals.mockResolvedValue({
      data: {
        meta: { currency: 'KZT' },
        payload: {
          summary: {
            currency: 'KZT',
            total_deals_count: 6,
            open_deals_count: 3,
            won_deals_count: 2,
            lost_deals_count: 1,
            pipeline_amount_minor: 500000,
            weighted_pipeline_amount_minor: 320000,
            won_amount_minor: 200000,
            win_rate_percent: 66.7,
            average_cycle_days: 5,
          },
          stage_distribution: [
            { stage_name: 'New', deal_count: 3, amount_minor: 300000 },
            { stage_name: 'Won', deal_count: 2, amount_minor: 200000 },
          ],
          forecast_by_period: [
            {
              period: '2026-10',
              amount_minor: 500000,
              weighted_amount_minor: 320000,
            },
          ],
          won_lost_by_period: [
            { period: '2026-10', outcome: 'won', deal_count: 2 },
            { period: '2026-10', outcome: 'lost', deal_count: 1 },
          ],
          source_performance: [
            {
              source: 'whatsapp',
              deal_count: 4,
              open_count: 2,
              won_count: 1,
              lost_count: 1,
            },
          ],
          owner_performance: [
            {
              owner_id: 1,
              owner_name: 'Alice',
              deal_count: 4,
              amount_minor: 400000,
            },
          ],
        },
      },
    });

    const from = Math.floor(new Date(2026, 9, 1, 0, 0, 0).getTime() / 1000);
    const to = Math.floor(new Date(2026, 9, 4, 23, 59, 59).getTime() / 1000);
    const reportFiltersStub = {
      emits: ['filterChange'],
      mounted() {
        this.$emit('filterChange', { from, to, groupBy: { period: 'month' } });
      },
      template: '<div />',
    };
    const chartStub = {
      name: 'ChartStub',
      props: ['collection', 'chartOptions'],
      template: '<div class="chart-stub" />',
    };

    const wrapper = mount(DealReports, {
      global: {
        mocks: { $t: key => key },
        stubs: {
          BarChart: chartStub,
          DoughnutChart: chartStub,
          LineChart: chartStub,
          ReportFilters: reportFiltersStub,
          ReportHeader: true,
        },
      },
    });
    await flushPromises();

    const extractColors = collections =>
      collections
        .flatMap(collection =>
          (collection?.datasets || []).flatMap(dataset => [
            ...(Array.isArray(dataset.backgroundColor)
              ? dataset.backgroundColor
              : [dataset.backgroundColor]),
            ...(Array.isArray(dataset.borderColor)
              ? dataset.borderColor
              : [dataset.borderColor]),
          ])
        )
        .filter(Boolean);

    const assertResolvedChartColors = async sectionIndex => {
      const buttons = wrapper.findAll('button');
      const sectionKeys = [
        'CRM_DEAL_REPORTS.SECTIONS.OVERVIEW.TITLE',
        'CRM_DEAL_REPORTS.SECTIONS.FORECAST.TITLE',
        'CRM_DEAL_REPORTS.SECTIONS.SOURCES.TITLE',
        'CRM_DEAL_REPORTS.SECTIONS.TEAM.TITLE',
      ];
      const targetButton = buttons.find(btn =>
        btn.text().includes(sectionKeys[sectionIndex])
      );
      if (targetButton) {
        await targetButton.trigger('click');
        await flushPromises();
      }
      const stubs = [
        ...wrapper.findAllComponents(BarChart),
        ...wrapper.findAllComponents(LineChart),
        ...wrapper.findAllComponents(DoughnutChart),
      ];
      const colors = extractColors(stubs.map(s => s.props('collection')));
      expect(colors.length).toBeGreaterThan(0);
      colors.forEach(color => {
        expect(color).not.toContain('var(--');
        expect(color).toMatch(/^rgba?\(\d+, \d+, \d+(?:, [\d.]+)?\)$/);
      });
      return stubs;
    };

    await assertResolvedChartColors(0);
    await assertResolvedChartColors(1);
    await assertResolvedChartColors(2);
    const doughnut = wrapper.findComponent(DoughnutChart);
    expect(doughnut.exists()).toBe(true);
    expect(doughnut.props('collection').datasets[0].borderColor).toBe(
      'rgb(255, 255, 255)'
    );

    document.body.classList.add('dark');
    await nextTick();
    await flushPromises();
    expect(doughnut.props('collection').datasets[0].borderColor).toBe(
      'rgb(29, 30, 36)'
    );

    await assertResolvedChartColors(3);
    document.body.classList.remove('dark');
    wrapper.unmount();
  });
});

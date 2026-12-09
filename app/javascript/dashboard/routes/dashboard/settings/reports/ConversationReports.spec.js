import { computed } from 'vue';
import { flushPromises, mount } from '@vue/test-utils';
import { createI18n } from 'vue-i18n';
import { beforeEach, describe, expect, it, vi } from 'vitest';

import ruGeneral from 'dashboard/i18n/locale/ru/general.json';
import kkGeneral from 'dashboard/i18n/locale/kk/general.json';
import enGeneral from 'dashboard/i18n/locale/en/general.json';
import ruReport from 'dashboard/i18n/locale/ru/report.json';
import kkReport from 'dashboard/i18n/locale/kk/report.json';
import enReport from 'dashboard/i18n/locale/en/report.json';
import ruDs from 'dashboard/i18n/locale/ru/designSystem.json';
import kkDs from 'dashboard/i18n/locale/kk/designSystem.json';
import enDs from 'dashboard/i18n/locale/en/designSystem.json';

import ReportsAPI from 'dashboard/api/reports';
import StandaloneReportsAPI from 'dashboard/api/standaloneReports';

import SettingsTabsWrapper from '../components/SettingsTabsWrapper.vue';
import SelectMenu from 'dashboard/components-next/selectmenu/SelectMenu.vue';
import ReportPeriodToolbar from './components/ReportPeriodToolbar.vue';
import Index from './Index.vue';

const mockInboxes = { list: [] };
const mockReplace = vi.fn(() => Promise.resolve());
const mockQuery = { view: undefined };

vi.mock('vue-router', async importOriginal => {
  const actual = await importOriginal();
  return {
    ...actual,
    useRoute: () => ({ params: { accountId: '7' }, query: mockQuery }),
    useRouter: () => ({ replace: mockReplace }),
  };
});

vi.mock('dashboard/composables/store', () => ({
  useStore: () => ({ dispatch: vi.fn(() => Promise.resolve()) }),
  useMapGetter: key => {
    if (key === 'inboxes/getInboxes') return computed(() => mockInboxes.list);
    return { value: null };
  },
}));

vi.mock('dashboard/api/reports', () => ({
  default: {
    getSummary: vi.fn(),
  },
}));

vi.mock('dashboard/api/standaloneReports', () => ({
  default: {
    getCalls: vi.fn(),
    getDailyResponse: vi.fn(),
  },
}));

const buildI18n = (locale = 'ru') =>
  createI18n({
    legacy: false,
    locale,
    messages: {
      ru: { ...ruGeneral, ...ruReport, ...ruDs },
      kk: { ...kkGeneral, ...kkReport, ...kkDs },
      en: { ...enGeneral, ...enReport, ...enDs },
    },
  });

describe('Index.vue (Screen 3 — Обращения и звонки 2.0)', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mockInboxes.list = [];
    mockQuery.view = undefined;

    ReportsAPI.getSummary.mockResolvedValue({
      data: {
        conversations_count: 140,
        resolutions_count: 112,
        avg_first_response_time: 185,
      },
    });

    StandaloneReportsAPI.getDailyResponse.mockResolvedValue({
      data: {
        payload: {
          summary: {
            total: 140,
            answered: 132,
            unanswered: 8,
            answered_share_percent: 94.3,
            avg_first_response_seconds: 185,
          },
          rows: [
            {
              date: '2026-10-18',
              total: 40,
              answered: 37,
              unanswered: 3,
              answered_share_percent: 92.5,
              avg_first_response_seconds: 180,
            },
          ],
        },
      },
    });

    StandaloneReportsAPI.getCalls.mockResolvedValue({
      data: {
        payload: { summary: { logical_call_count: 0 }, daily: [], rows: [] },
      },
    });
  });

  const mountPage = (locale = 'ru') =>
    mount(Index, {
      global: {
        plugins: [buildI18n(locale)],
        stubs: {
          RouterLink: {
            props: ['to'],
            template: '<a :href="to"><slot /></a>',
          },
        },
      },
    });

  it('renders single ReportPeriodToolbar, DsStatGroup, DsChartFrame, and DsTable with DsMeter & DsStatusDot across ru/kk/en', async () => {
    const ruWrapper = mountPage('ru');
    await flushPromises();

    expect(ruWrapper.findComponent(SettingsTabsWrapper).exists()).toBe(false);
    expect(ruWrapper.findAllComponents(ReportPeriodToolbar)).toHaveLength(1);
    expect(ruWrapper.text()).toContain('Обращения и звонки');
    expect(ruWrapper.text()).toContain('140');
    expect(ruWrapper.findAll('[role="meter"]').length).toBeGreaterThan(0);

    const kkWrapper = mountPage('kk');
    await flushPromises();
    expect(kkWrapper.text()).toContain('Өтініштер мен қоңыраулар');

    const enWrapper = mountPage('en');
    await flushPromises();
    expect(enWrapper.text()).toContain('Conversations and calls');
  });

  it('switches cleanly to embedded CallReports without rendering a second ReportPeriodToolbar', async () => {
    mockInboxes.list = [
      { id: 5, name: 'Wazo Voice', channel_type: 'Channel::Voice' },
    ];
    StandaloneReportsAPI.getCalls.mockResolvedValue({
      data: {
        payload: {
          summary: {
            logical_call_count: 12,
            answered_count: 9,
            unanswered_count: 3,
          },
          daily: [
            {
              date: '2026-10-18',
              logical_call_count: 12,
              answered_count: 9,
              unanswered_count: 3,
            },
          ],
          rows: [],
        },
      },
    });

    const wrapper = mountPage('ru');
    await flushPromises();

    const seg = wrapper.find('[data-test-id="conversations-calls-segmented"]');
    expect(seg.exists()).toBe(true);

    const callsBtn = seg
      .findAll('button')
      .find(b => b.text().includes('Звонки'));
    await callsBtn.trigger('click');
    await flushPromises();

    expect(wrapper.find('[data-test-id="reports-calls-v2"]').exists()).toBe(
      true
    );
    expect(wrapper.findAllComponents(ReportPeriodToolbar)).toHaveLength(1);
    expect(mockReplace).toHaveBeenCalledWith({ query: { view: 'calls' } });
  });
  it('passes the selected inbox to the daily and summary requests', async () => {
    mockInboxes.list = [
      { id: 10, name: 'WhatsApp Основной', channel_type: 'Channel::Whatsapp' },
      { id: 20, name: 'Instagram Direct', channel_type: 'Channel::Instagram' },
    ];

    const wrapper = mountPage('ru');
    await flushPromises();
    vi.clearAllMocks();

    const selectComp = wrapper.findComponent(SelectMenu);
    expect(selectComp.exists()).toBe(true);
    await selectComp.vm.$emit('update:modelValue', 10);
    await flushPromises();

    expect(StandaloneReportsAPI.getDailyResponse).toHaveBeenCalledWith(
      expect.objectContaining({
        inboxId: 10,
      })
    );

    expect(ReportsAPI.getSummary).toHaveBeenCalledWith(
      expect.any(Number),
      expect.any(Number),
      'inbox',
      10,
      'day',
      false,
      expect.objectContaining({
        prevSince: expect.any(Number),
        prevUntil: expect.any(Number),
      })
    );
  });

  it('renders side-by-side dynamics + monotonic funnel with zero table toggle and Итого footer', async () => {
    const wrapper = mountPage('ru');
    await flushPromises();

    expect(
      wrapper.find('[data-test-id="conversations-dynamics-chart"]').exists()
    ).toBe(true);
    expect(
      wrapper.find('[data-test-id="conversations-funnel-chart"]').exists()
    ).toBe(true);
    expect(
      wrapper.find('[data-test-id="ds-chart-table-toggle"]').exists()
    ).toBe(false);
    expect(wrapper.find('[data-test-id="ds-table-footer"]').text()).toContain(
      'Итого'
    );

    const funnel = wrapper.get('[data-test-id="conversations-funnel-chart"]');
    const percentages = funnel
      .findAll(
        '[data-test-id="ds-funnel-step-conv"], [data-test-id="ds-funnel-pct"], [data-test-id="ds-funnel-summary"] strong'
      )
      .flatMap(node =>
        [...node.text().matchAll(/(\d+(?:[.,]\d+)?)%/g)].map(m =>
          Number(m[1].replace(',', '.'))
        )
      );
    expect(percentages.length).toBeGreaterThan(0);
    percentages.forEach(pct => {
      expect(pct).toBeLessThanOrEqual(100);
      expect(pct).toBeGreaterThanOrEqual(0);
    });
  });

  it('QA R2 #3, #7, #8: does not inflate funnel with backlog resolutions, uses weighted FRT footer (114s != 330s), and surfaces errors on subsequent period switches', async () => {
    ReportsAPI.getSummary.mockResolvedValue({
      data: { conversations_count: 2, resolutions_count: 5 },
    });
    StandaloneReportsAPI.getDailyResponse.mockResolvedValue({
      data: {
        payload: {
          summary: {
            total: 2,
            answered: 1,
            unanswered: 1,
            avg_first_response_seconds: 114,
          },
          rows: [
            {
              date: '2026-10-01',
              total: 9,
              answered: 9,
              unanswered: 0,
              answered_share_percent: 100,
              avg_first_response_seconds: 60,
            },
            {
              date: '2026-10-02',
              total: 1,
              answered: 1,
              unanswered: 0,
              answered_share_percent: 100,
              avg_first_response_seconds: 600,
            },
          ],
        },
      },
    });

    const wrapper = mountPage('ru');
    await flushPromises();

    // Finding 3: 2 -> 1 (50%), NEVER 5 -> 5 -> 5
    const funnel = wrapper.get('[data-test-id="conversations-funnel-chart"]');
    const vals = funnel
      .findAll('[data-test-id="ds-funnel-count"]')
      .map(n => n.text().trim());
    expect(vals).toEqual(['2', '1']);
    expect(funnel.get('[data-test-id="ds-funnel-summary"]').text()).toContain(
      '50%'
    );

    // Finding 7: weighted FRT 114s (~2m / 1m 54s), NEVER unweighted 330s (5m)
    const footerText = wrapper.get('[data-test-id="ds-table-footer"]').text();
    expect(footerText).not.toContain('5 мин');
    expect(footerText).not.toContain('5 м');

    // Finding 8: after initial load, switch period and reject all report requests => error state MUST show
    ReportsAPI.getSummary.mockRejectedValue(new Error('network down'));

    StandaloneReportsAPI.getDailyResponse.mockRejectedValue(
      new Error('network down')
    );

    const periodBtn = wrapper
      .get('[data-test-id="report-period-segmented"]')
      .findAll('button')
      .find(b => b.text().includes('7 дней'));
    await periodBtn.trigger('click');
    await flushPromises();

    expect(
      wrapper
        .get('[data-test-id="conversations-dynamics-chart"]')
        .find('[data-state="error"]')
        .exists()
    ).toBe(true);
    wrapper.unmount();
  });

  it('QA R3 #2: clears stale summary count (77) when summary fails on period switch next to new 3->1 funnel', async () => {
    ReportsAPI.getSummary.mockResolvedValue({
      data: {
        conversations_count: 77,
        resolutions_count: 60,
        avg_first_response_time: 120,
      },
    });
    StandaloneReportsAPI.getDailyResponse.mockResolvedValue({
      data: {
        payload: {
          summary: { total: 77, answered: 70, unanswered: 7 },
          rows: [
            { date: '2026-10-01', total: 77, answered: 70, unanswered: 7 },
          ],
        },
      },
    });

    const wrapper = mountPage('ru');
    await flushPromises();
    expect(wrapper.text()).toContain('77');

    ReportsAPI.getSummary.mockRejectedValue(new Error('summary down'));
    StandaloneReportsAPI.getDailyResponse.mockResolvedValue({
      data: {
        payload: {
          summary: { total: 3, answered: 1, unanswered: 2 },
          rows: [{ date: '2026-10-10', total: 3, answered: 1, unanswered: 2 }],
        },
      },
    });

    const periodBtn = wrapper
      .get('[data-test-id="report-period-segmented"]')
      .findAll('button')
      .find(b => b.text().includes('7 дней'));
    await periodBtn.trigger('click');
    await flushPromises();

    const funnelVals = wrapper
      .get('[data-test-id="conversations-funnel-chart"]')
      .findAll('[data-test-id="ds-funnel-count"]')
      .map(n => n.text().trim());
    expect(funnelVals).toEqual(['3', '1']);
    expect(wrapper.text()).not.toContain('77');
    expect(wrapper.text()).not.toContain('60');
    const partialAlert = wrapper.get(
      '[data-test-id="conversations-partial-error"]'
    );
    expect(partialAlert.attributes('role')).toBe('alert');
    expect(partialAlert.attributes('data-state')).toBe('error');
    expect(partialAlert.text()).toContain('сводка обращений');
    expect(partialAlert.text()).not.toContain('REPORTS_V2.');
    wrapper.unmount();
  });

  it('QA R4 #2: clears stale 77 immediately while period switch is in flight before requests settle', async () => {
    ReportsAPI.getSummary.mockResolvedValue({
      data: {
        conversations_count: 77,
        resolutions_count: 60,
        avg_first_response_time: 120,
      },
    });
    StandaloneReportsAPI.getDailyResponse.mockResolvedValue({
      data: {
        payload: {
          summary: { total: 77, answered: 70, unanswered: 7 },
          rows: [
            { date: '2026-10-01', total: 77, answered: 70, unanswered: 7 },
          ],
        },
      },
    });

    const wrapper = mountPage('ru');
    await flushPromises();
    expect(wrapper.text()).toContain('77');

    const rejectSummaries = [];
    let resolveDaily;
    ReportsAPI.getSummary.mockImplementation(
      () =>
        new Promise((_resolve, reject) => {
          rejectSummaries.push(reject);
        })
    );
    StandaloneReportsAPI.getDailyResponse.mockImplementation(
      () =>
        new Promise(resolve => {
          resolveDaily = resolve;
        })
    );

    const periodBtn = wrapper
      .get('[data-test-id="report-period-segmented"]')
      .findAll('button')
      .find(b => b.text().includes('7 дней'));
    await periodBtn.trigger('click');

    // While new period requests are STILL in flight, old 77 MUST NOT be visible
    expect(wrapper.text()).not.toContain('77');
    expect(
      wrapper.findAll('[data-test-id="report-stat-skeleton"]').length
    ).toBeGreaterThan(0);

    rejectSummaries.forEach(reject => reject(new Error('summary down')));
    resolveDaily({
      data: {
        payload: {
          summary: { total: 3, answered: 1, unanswered: 2 },
          rows: [{ date: '2026-10-10', total: 3, answered: 1, unanswered: 2 }],
        },
      },
    });
    await flushPromises();

    expect(wrapper.text()).not.toContain('77');
    expect(
      wrapper.get('[data-test-id="conversations-partial-error"]').text()
    ).toContain('сводка обращений');
    wrapper.unmount();
  });
});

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
import StandaloneReportsAPI from 'dashboard/api/standaloneReports';
import CrmReportsAPI from 'dashboard/api/crm/reports';
import CrmPipelinesAPI from 'dashboard/api/crm/pipelines';
import { buildNextDealListFilterState } from 'dashboard/routes/dashboard/crm/helpers/dealListFilterQuery';
import DsChartFrame from 'dashboard/components-next/ds/DsChartFrame.vue';
import SelectMenu from 'dashboard/components-next/selectmenu/SelectMenu.vue';
import ReportPeriodToolbar from './components/ReportPeriodToolbar.vue';
import SalesReports from './SalesReports.vue';

const mockFeatures = { list: [] };
const mockAccount = { timezone: null };

vi.mock('vue-router', () => ({
  useRoute: () => ({ params: { accountId: '7' }, query: {} }),
}));

vi.mock('dashboard/composables/store', () => ({
  useMapGetter: key => {
    if (key === 'accounts/isFeatureEnabledonAccount') {
      return {
        value: (_id, flag) => mockFeatures.list.includes(flag),
      };
    }
    if (key === 'accounts/getAccount') {
      return {
        value: () =>
          mockAccount.timezone
            ? { id: 7, settings: { reporting_timezone: mockAccount.timezone } }
            : null,
      };
    }
    return { value: null };
  },
}));

vi.mock('dashboard/api/reports', () => ({
  default: {
    getReports: vi.fn(),
    getEndToEnd: vi.fn(),
    getEndToEndCsv: vi.fn(),
  },
}));

vi.mock('dashboard/api/standaloneReports', () => ({
  default: {
    getLeads: vi.fn(),
  },
}));

vi.mock('dashboard/api/crm/reports', () => ({
  default: {
    deals: vi.fn(),
    dealsWithoutNextAction: vi.fn(),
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

const mountSales = (locale = 'ru') =>
  mount(SalesReports, {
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

describe('SalesReports (Screen 2 — Продажи и реклама 2.0)', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mockFeatures.list = [];
    mockAccount.timezone = null;

    ReportsAPI.getReports.mockResolvedValue({ data: [] });
    ReportsAPI.getEndToEnd.mockResolvedValue({ data: {} });

    StandaloneReportsAPI.getLeads.mockResolvedValue({
      data: {
        payload: {
          referrals: {
            event_count: 30,
            meta_ads_summary: { chats_count: 30, answered_chats_count: 26 },
            creatives_breakdown: [
              {
                ad_id: 'ad_101',
                headlines: ['Чистка зубов -30%'],
                chats_count: 18,
                event_count: 20,
              },
            ],
            attribution_breakdown: [
              {
                provider: 'whatsapp',
                attribution_type: 'click_to_whatsapp_ad',
                event_count: 30,
              },
            ],
          },
          form_submissions: { event_count: 0, form_breakdown: [] },
          appointment_conversion: {
            leads_count: 60,
            booked_leads_count: 25,
            attended_leads_count: 20,
            appointments_count: 28,
            attended_appointments_count: 22,
            schedule_breakdown: {
              total_appointments_count: 28,
              completed_count: 22,
              completed_revenue_kzt: 640000,
            },
            attribution_breakdown: [
              {
                inbox_id: 1,
                inbox_name: 'WhatsApp Клиника',
                source: 'META_ADS',
                leads_count: 40,
                appointments_count: 20,
                attended_appointments_count: 16,
                completed_revenue_kzt: 480000,
              },
              {
                inbox_id: 2,
                inbox_name: 'Instagram Direct',
                source: 'WHATSAPP_CTWA',
                leads_count: 20,
                appointments_count: 8,
                attended_appointments_count: 6,
                completed_revenue_kzt: 160000,
              },
            ],
          },
        },
      },
    });

    CrmPipelinesAPI.get.mockResolvedValue({
      data: {
        payload: [
          { id: 1, name: 'Основная воронка' },
          { id: 2, name: 'Повторные продажи' },
        ],
      },
    });

    CrmReportsAPI.deals.mockResolvedValue({
      data: {
        payload: {
          summary: {
            created_deals_count: 35,
            open_deals_count: 14,
            pipeline_amount_minor: 350000000,
            won_deals_count: 12,
            won_amount_minor: 180000000,
            win_rate: 54.5,
            deals_without_next_action_count: 4,
            currency: 'KZT',
          },
          stage_distribution: [
            {
              pipeline_id: 1,
              pipeline_name: 'Основная воронка',
              stage_id: 11,
              stage_name: 'Квалификация',
              outcome: 'open',
              deal_count: 9,
              amount_minor: 150000000,
            },
            {
              pipeline_id: 1,
              pipeline_name: 'Основная воронка',
              stage_id: 12,
              stage_name: 'Оплата',
              outcome: 'won',
              deal_count: 12,
              amount_minor: 180000000,
            },
          ],
          source_performance: [
            {
              source: 'META_ADS',
              deal_count: 20,
              won_count: 8,
              won_amount_minor: 120000000,
              win_rate: 57.1,
            },
            {
              source: 'WHATSAPP_CTWA',
              deal_count: 15,
              won_count: 4,
              won_amount_minor: 60000000,
              win_rate: 50.0,
            },
          ],
          pipeline_discipline: [
            {
              pipeline_id: 1,
              pipeline_name: 'Основная воронка',
              stage_id: 11,
              stage_name: 'Квалификация',
              owner_id: 5,
              owner_name: 'Алия Серикова',
              deals_without_next_action_count: 4,
              avg_stage_duration_seconds: 172800,
              at_risk_amount_minor: 95000000,
            },
          ],
        },
      },
    });

    CrmReportsAPI.dealsWithoutNextAction.mockResolvedValue({
      data: { payload: { rows: [{ no_action_count: 4 }] } },
    });
  });

  it('works cleanly WITHOUT crm_deals (Clinic profile) and maps META_ADS / WHATSAPP_CTWA to localized labels in ru, kk, en', async () => {
    mockFeatures.list = ['scheduling'];

    await Promise.all(
      [
        ['ru', 'Реклама Meta', 'Реклама Click-to-WhatsApp'],
        ['kk', 'Meta жарнамасы', 'Click-to-WhatsApp жарнамасы'],
        ['en', 'Meta Ads', 'Click-to-WhatsApp Ads'],
      ].map(async ([loc, expectedMeta, expectedCtwa]) => {
        const wrapper = mountSales(loc);
        await flushPromises();

        const text = wrapper.text();
        expect(text).not.toContain('META_ADS');
        expect(text).not.toContain('WHATSAPP_CTWA');
        expect(text).toContain(expectedMeta);
        expect(text).toContain(expectedCtwa);
        expect(text).toContain(loc === 'en' ? '640,000 ₸' : '640 000 ₸');

        expect(
          wrapper.find('[data-test-id="sales-pipeline-select"]').exists()
        ).toBe(false);
        expect(
          wrapper.find('[data-test-id="sales-table-mode-segmented"]').exists()
        ).toBe(true);
      })
    );
  });

  it('fetches both periods in one end-to-end request on mount and on a period change', async () => {
    ReportsAPI.getEndToEnd.mockResolvedValue({
      data: {
        summary: { leads_count: 70 },
        comparison: { summary: { leads_count: 37 } },
      },
    });

    const wrapper = mountSales('en');
    await flushPromises();

    expect(ReportsAPI.getEndToEnd).toHaveBeenCalledTimes(1);
    expect(ReportsAPI.getEndToEnd).toHaveBeenCalledWith({
      from_date: expect.any(String),
      to_date: expect.any(String),
      previous_from_date: expect.any(String),
      previous_to_date: expect.any(String),
    });
    expect(wrapper.text()).toContain('Previous period: 37');

    wrapper.getComponent(ReportPeriodToolbar).vm.$emit('update:preset', '7d');
    await flushPromises();

    expect(ReportsAPI.getEndToEnd).toHaveBeenCalledTimes(2);
    expect(ReportsAPI.getEndToEnd.mock.calls[1][0].from_date).not.toBe(
      ReportsAPI.getEndToEnd.mock.calls[0][0].from_date
    );
    wrapper.unmount();
  });

  it('keeps the available table modes stable while the initial data is pending', async () => {
    mockFeatures.list = ['crm_deals', 'scheduling'];
    let resolveData;
    ReportsAPI.getEndToEnd.mockImplementationOnce(
      () =>
        new Promise(resolve => {
          resolveData = resolve;
        })
    );
    const wrapper = mountSales('en');
    const modes = () =>
      wrapper
        .get('[data-test-id="sales-table-mode-segmented"]')
        .findAll('button')
        .map(button => button.text());
    const before = modes();
    expect(before).toHaveLength(4);
    await flushPromises();
    resolveData({ data: {} });
    await flushPromises();
    expect(modes()).toEqual(before);
    wrapper.unmount();
  });

  it('works WITH crm_deals: shows pipeline filter (>1 pipelines), stuck deals indicator, and switches Tier 3 to Pipeline Discipline with clickable deal links', async () => {
    mockFeatures.list = ['crm_deals'];
    const wrapper = mountSales('ru');
    await flushPromises();

    expect(wrapper.html()).not.toContain('min-w-[108rem]');
    expect(
      wrapper.find('[data-test-id="sales-pipeline-select"]').exists()
    ).toBe(true);
    expect(
      wrapper.find('[data-test-id="sales-stuck-deals-indicator"]').text()
    ).toContain('4');

    const textBefore = wrapper.text();
    expect(textBefore).toContain('Реклама Meta');
    expect(textBefore).not.toContain('META_ADS');

    const segmented = wrapper.find(
      '[data-test-id="sales-table-mode-segmented"]'
    );
    expect(segmented.exists()).toBe(true);

    const disciplineBtn = segmented
      .findAll('button')
      .find(btn => btn.text().includes('Дисциплина воронки'));
    await disciplineBtn.trigger('click');
    await flushPromises();

    // Tier 1 & 2 remain intact while Tier 3 switches to Discipline
    expect(wrapper.text()).toContain('Продажи и реклама');
    expect(wrapper.text()).toContain('Квалификация · Алия Серикова');
    expect(wrapper.text()).toContain('2 дн');

    const dealLink = wrapper.find('[data-test-id="discipline-deals-link"]');
    expect(dealLink.exists()).toBe(true);
    expect(dealLink.attributes('data-to')).toContain('crm_deals_index');
    expect(dealLink.attributes('data-to')).toContain('"stageId":"11"');
    expect(dealLink.attributes('data-to')).toContain('"ownerId":"5"');
  });

  it('hides pipeline selector when account has only 1 pipeline and handles Chats+AI profile cleanly', async () => {
    mockFeatures.list = ['crm_deals'];
    CrmPipelinesAPI.get.mockResolvedValue({
      data: { payload: [{ id: 1, name: 'Единственная воронка' }] },
    });

    const crmSingle = mountSales('ru');
    await flushPromises();
    expect(
      crmSingle.find('[data-test-id="sales-pipeline-select"]').exists()
    ).toBe(false);

    mockFeatures.list = [];
    ReportsAPI.getEndToEnd.mockResolvedValue({ data: {} });

    StandaloneReportsAPI.getLeads.mockResolvedValue({
      data: {
        payload: {
          referrals: {
            event_count: 12,
            meta_ads_summary: { chats_count: 12, answered_chats_count: 10 },
            creatives_breakdown: [],
            attribution_breakdown: [
              {
                provider: 'instagram',
                attribution_type: 'click_to_direct_ad',
                event_count: 12,
              },
            ],
          },
          form_submissions: { event_count: 0, form_breakdown: [] },
          appointment_conversion: {},
        },
      },
    });

    const chatsOnly = mountSales('ru');
    await flushPromises();
    expect(chatsOnly.text()).toContain('Реклама Instagram Direct');
    expect(chatsOnly.text()).toContain('Отвеченные чаты');
  });

  it('does NOT call dealsWithoutNextAction when crm_deals is ON and crm_tasks is OFF, and wires full discipline filter queries including unassigned owner', async () => {
    mockFeatures.list = ['crm_deals'];
    CrmReportsAPI.deals.mockResolvedValue({
      data: {
        payload: {
          summary: {
            created_deals_count: 14,
            open_deals_count: 6,
            won_deals_count: 5,
            won_amount_minor: 90000000,
            win_rate: 55.0,
            deals_without_next_action_count: 3,
            currency: 'KZT',
          },
          stage_distribution: [],
          source_performance: [],
          pipeline_discipline: [
            {
              pipeline_id: 2,
              pipeline_name: 'Повторные продажи',
              stage_id: 21,
              stage_name: 'Переговоры',
              owner_id: null,
              owner_name: null,
              deals_without_next_action_count: 3,
              avg_stage_duration_seconds: 86400,
              at_risk_amount_minor: 50000000,
            },
          ],
        },
      },
    });

    const wrapper = mountSales('ru');
    await flushPromises();

    expect(CrmReportsAPI.dealsWithoutNextAction).not.toHaveBeenCalled();
    expect(
      wrapper.find('[data-test-id="sales-stuck-deals-indicator"]').text()
    ).toContain('3');

    const disciplineBtn = wrapper
      .find('[data-test-id="sales-table-mode-segmented"]')
      .findAll('button')
      .find(btn => btn.text().includes('Дисциплина воронки'));
    await disciplineBtn.trigger('click');
    await flushPromises();

    const dealLink = wrapper.find('[data-test-id="discipline-deals-link"]');
    const toJson = JSON.parse(dealLink.attributes('data-to'));
    expect(toJson.query).toEqual({
      drilldown: '1',
      pipelineId: '2',
      stageId: '21',
      ownerId: 'none',
      nextAction: 'no_action',
      view: 'list',
    });

    const noActionLink = wrapper.find(
      '[data-test-id="discipline-no-action-link"]'
    );
    expect(JSON.parse(noActionLink.attributes('data-to')).query).toEqual({
      drilldown: '1',
      pipelineId: '2',
      stageId: '21',
      ownerId: 'none',
      nextAction: 'no_action',
      view: 'list',
    });

    const drilldownState = buildNextDealListFilterState({
      query: toJson.query,
      currentFilters: {
        archived: true,
        companyId: 5,
        contactId: 8,
        teamId: 2,
        aiOnly: true,
        showInactive: true,
        dateRange: { from: '2026-01-01', to: '2026-01-02', type: 'custom' },
        pipelineId: '1',
        stageId: '99',
        ownerId: '7',
        nextAction: 'overdue',
      },
      currentSearchQuery: 'foo',
      currentCustomFilters: { k: 'v' },
      currentPresentation: 'board',
      resolvePipelineId: id => String(id || '1'),
      resolveStageId: stageId => String(stageId || ''),
    });
    expect(drilldownState.filters.archived).toBe(false);
    expect(drilldownState.filters.companyId).toBe('');
    expect(drilldownState.filters.contactId).toBe('');
    expect(drilldownState.filters.teamId).toBe('');
    expect(drilldownState.filters.aiOnly).toBe(false);
    expect(drilldownState.filters.dateRange).toEqual({
      from: '',
      to: '',
      type: '',
    });
    expect(drilldownState.searchQuery).toBe('');
    expect(drilldownState.customFilters).toEqual({});
  });

  it('renders step-to-step funnel conversions, DsMeter bars, and clinic/closing-reason modes from end_to_end payload', async () => {
    mockFeatures.list = ['scheduling', 'crm_deals'];
    ReportsAPI.getEndToEnd.mockResolvedValue({
      data: {
        summary: {
          leads_count: 100,
          bookings_count: 50,
          visits_count: 40,
          revenue_kzt: 1200000,
        },
        clinic_breakdown: {
          doctors: [
            {
              resource_id: 9,
              resource_name: 'Д-р Смагулов',
              specialty: 'Терапевт',
              appointments_count: 30,
              completed_count: 25,
              no_show_count: 2,
              cancelled_count: 3,
              net_attendance_rate_percent: 83.3,
              revenue_kzt: 750000,
            },
          ],
          services: [],
        },
        crm_diagnostics: {
          closing_reasons: [
            {
              reason: 'Дорого',
              deals_count: 6,
              share_percent: 60.0,
              lost_revenue_kzt: 420000,
            },
          ],
        },
      },
    });

    const wrapper = mountSales('ru');
    await flushPromises();

    expect(wrapper.findAll('[role="meter"]').length).toBeGreaterThan(0);

    const segmented = wrapper.find(
      '[data-test-id="sales-table-mode-segmented"]'
    );
    const clinicBtn = segmented
      .findAll('button')
      .find(btn => btn.text().includes('Специалисты и услуги'));
    expect(clinicBtn).toBeTruthy();
    await clinicBtn.trigger('click');
    await flushPromises();
    expect(wrapper.text()).toContain('Д-р Смагулов');

    const reasonsBtn = segmented
      .findAll('button')
      .find(btn => btn.text().includes('Причины отказов'));
    expect(reasonsBtn).toBeTruthy();
    await reasonsBtn.trigger('click');
    await flushPromises();
    expect(wrapper.text()).toContain('Дорого');
  });

  it('renders side-by-side dynamics + monotonic funnel <= 100% with zero table toggle and Итого footer', async () => {
    mockFeatures.list = ['scheduling'];
    StandaloneReportsAPI.getLeads.mockResolvedValue({
      data: {
        payload: {
          referrals: { event_count: 8, meta_ads_summary: { chats_count: 8 } },
          form_submissions: { event_count: 0, form_breakdown: [] },
          appointment_conversion: {
            leads_count: 8,
            appointments_count: 80,
            attended_appointments_count: 40,
            completed_revenue_kzt: 400000,
          },
        },
      },
    });
    ReportsAPI.getEndToEnd.mockResolvedValue({
      data: {
        summary: {
          leads_count: 8,
          bookings_count: 80,
          visits_count: 40,
          revenue_kzt: 400000,
        },
        source_attribution: {
          rows: [
            {
              source_key: 'inbox:1',
              source_label: 'WhatsApp',
              leads_count: 8,
              bookings_count: 8,
              visits_count: 6,
              revenue_kzt: 400000,
            },
          ],
        },
      },
    });

    const wrapper = mountSales('ru');
    await flushPromises();

    expect(wrapper.find('[data-test-id="sales-dynamics-chart"]').exists()).toBe(
      true
    );
    expect(wrapper.find('[data-test-id="sales-funnel-chart"]').exists()).toBe(
      true
    );
    expect(
      wrapper.find('[data-test-id="ds-chart-table-toggle"]').exists()
    ).toBe(false);
    expect(wrapper.find('[data-test-id="ds-table-footer"]').text()).toContain(
      'Итого'
    );

    const funnel = wrapper.get('[data-test-id="sales-funnel-chart"]');
    expect(funnel.text()).not.toContain('1000%');
    expect(funnel.text()).toContain('Когортные данные недоступны');
  });

  it('QA R2 #2: never double-counts Doctors + Services or e2e + legacy source revenue, and computes 100% net attendance', async () => {
    mockFeatures.list = ['scheduling'];
    ReportsAPI.getEndToEnd.mockResolvedValue({
      data: {
        summary: {
          leads_count: 2,
          booked_leads_count: 2,
          visited_leads_count: 1,
          bookings_count: 2,
          visits_count: 1,
          revenue_kzt: 10000,
        },
        source_attribution: {
          rows: [
            {
              source_type: 'meta_ad',
              source_key: 'meta_ad:1',
              headline: 'Чистка зубов -30%',
              leads_count: 2,
              bookings_count: 2,
              visits_count: 1,
              revenue_kzt: 10000,
            },
          ],
        },
        clinic_breakdown: {
          attendance: {
            total_appointments: 2,
            completed_count: 1,
            rescheduled_count: 1,
            early_cancelled_count: 0,
            net_attendance_rate_percent: 100.0,
            revenue_kzt: 10000,
            lost_revenue_kzt: 0,
          },
          doctors: [
            {
              resource_id: 1,
              resource_name: 'Д-р Иванов',
              appointments_count: 2,
              completed_count: 1,
              rescheduled_count: 1,
              early_cancelled_count: 0,
              net_attendance_rate_percent: 100.0,
              revenue_kzt: 10000,
              lost_revenue_kzt: 0,
            },
          ],
          services: [
            {
              service_id: 2,
              service_name: 'Имплантация',
              appointments_count: 2,
              completed_count: 1,
              rescheduled_count: 1,
              early_cancelled_count: 0,
              net_attendance_rate_percent: 100.0,
              revenue_kzt: 10000,
              lost_revenue_kzt: 0,
            },
          ],
        },
      },
    });
    // Legacy attribution also returns 10 000 KZT — must NOT be added on top of e2e rows
    StandaloneReportsAPI.getLeads.mockResolvedValue({
      data: {
        payload: {
          appointment_conversion: {
            leads_count: 2,
            booked_leads_count: 2,
            attended_leads_count: 1,
            attribution_breakdown: [
              {
                inbox_id: 1,
                source: 'META_ADS',
                leads_count: 2,
                appointments_count: 2,
                attended_appointments_count: 1,
                completed_revenue_kzt: 10000,
              },
            ],
          },
        },
      },
    });

    const wrapper = mountSales('ru');
    await flushPromises();

    // Sources tab: single canonical e2e source (10 000 KZT, NEVER 20 000 KZT)
    const srcFooter = wrapper.get('[data-test-id="ds-table-footer"]').text();
    expect(srcFooter).toContain('10 000 ₸');
    expect(srcFooter).not.toContain('20 000');
    expect(wrapper.text()).toContain('Чистка зубов -30%');

    // Switch to Clinic tab: default slice = Doctors ONLY (2 / 1 / 100% / 10 000 KZT)
    const clinicTab = wrapper
      .get('[data-test-id="sales-table-mode-segmented"]')
      .findAll('button')
      .find(b => b.text().includes('Специалисты и услуги'));
    await clinicTab.trigger('click');
    await flushPromises();

    const docFooter = wrapper.get('[data-test-id="ds-table-footer"]').text();
    expect(wrapper.text()).toContain('Д-р Иванов');
    expect(wrapper.text()).not.toContain('Имплантация');
    expect(docFooter).toContain('10 000 ₸');
    expect(docFooter).toContain('100%');
    expect(docFooter).not.toContain('20 000');
    expect(docFooter).not.toContain('50%');

    // Switch slice to Services ONLY
    const svcSliceBtn = wrapper
      .get('[data-test-id="sales-clinic-slice-segmented"]')
      .findAll('button')
      .find(b => b.text().includes('Услуги'));
    await svcSliceBtn.trigger('click');
    await flushPromises();
    expect(wrapper.text()).toContain('Имплантация');
    expect(wrapper.text()).not.toContain('Д-р Иванов');
    expect(wrapper.get('[data-test-id="ds-table-footer"]').text()).toContain(
      '10 000 ₸'
    );
    wrapper.unmount();
  });

  it('QA R2 #4, #5, #7, #12: renders multi-pipeline summary (6/25=24%), binds won_lost_by_period & clinic daily_series, and sums at-risk discipline rows only', async () => {
    mockFeatures.list = ['crm_deals'];
    ReportsAPI.getEndToEnd.mockResolvedValue({
      data: {
        crm_diagnostics: {
          stage_conversion_and_time: [
            {
              pipeline_id: 1,
              pipeline_name: 'Воронка A',
              stage_name: 'Новый A',
              stage_outcome: 'open',
              position: 1,
              entered_deals_count: 5,
            },
            {
              pipeline_id: 1,
              pipeline_name: 'Воронка A',
              stage_name: 'Выиграно A',
              stage_outcome: 'won',
              position: 2,
              entered_deals_count: 1,
            },
            {
              pipeline_id: 2,
              pipeline_name: 'Воронка B',
              stage_name: 'Новый B',
              stage_outcome: 'open',
              position: 1,
              entered_deals_count: 20,
            },
            {
              pipeline_id: 2,
              pipeline_name: 'Воронка B',
              stage_name: 'Выиграно B',
              stage_outcome: 'won',
              position: 2,
              entered_deals_count: 5,
            },
          ],
        },
      },
    });
    CrmReportsAPI.deals.mockResolvedValue({
      data: {
        payload: {
          summary: {
            created_deals_count: 25,
            won_deals_count: 6,
            won_amount_minor: 600000,
            pipeline_amount_minor: 99900,
            win_rate: 24.0,
            currency: 'KZT',
          },
          series: [
            {
              period: '2026-10-01',
              created_count: 10,
              won_count: 6,
            },
          ],
          won_lost_by_period: [
            {
              period: '2026-10-01',
              outcome: 'won',
              deal_count: 6,
              amount_minor: 600000,
            },
          ],
          forecast_by_period: [
            {
              period: '2026-10-01',
              deal_count: 4,
              amount_minor: 400000,
            },
          ],
          pipeline_discipline: [
            {
              pipeline_id: 1,
              stage_id: 11,
              stage_name: 'Переговоры',
              owner_id: 1,
              owner_name: 'Алия',
              deals_without_next_action_count: 1,
              avg_stage_duration_seconds: 3600,
              at_risk_amount_minor: 10000,
            },
          ],
        },
      },
    });

    const wrapper = mountSales('ru');
    await flushPromises();

    // Finding 4: multi-pipeline renders bars with 24% combined win rate (NOT 20% chained funnel)
    const funnelEl = wrapper.get('[data-test-id="sales-funnel-chart"]');
    expect(funnelEl.text()).toContain('Воронка A');
    expect(funnelEl.text()).toContain('Воронка B');
    expect(funnelEl.text()).toContain('24%');
    expect(funnelEl.text()).not.toContain('20%');

    // Finding 5: CRM dynamics uses won_lost_by_period + forecast_by_period (10 total deals, 6 won)
    const dynChart = wrapper
      .findAllComponents(DsChartFrame)
      .find(c => c.attributes('data-test-id') === 'sales-dynamics-chart');
    expect(dynChart.props('series')[0].key).toBe('deals');
    expect(dynChart.props('series')[0].values).toEqual([10]);
    expect(dynChart.props('overlay').values).toEqual([6]);

    // Finding 7: Discipline footer sums visible at-risk rows (100 KZT, NOT 999 KZT open pipeline)
    const discBtn = wrapper
      .get('[data-test-id="sales-table-mode-segmented"]')
      .findAll('button')
      .find(b => b.text().includes('Дисциплина воронки'));
    await discBtn.trigger('click');
    await flushPromises();
    const discFooter = wrapper.get('[data-test-id="ds-table-footer"]').text();
    expect(discFooter).toContain('100 ₸');
    expect(discFooter).not.toContain('999');

    // Finding 12: Pipeline filter labels Card 1 as account-wide inquiries
    const pipeSelect = wrapper.findComponent(SelectMenu);
    await pipeSelect.vm.$emit('update:modelValue', '1');
    await flushPromises();
    expect(wrapper.text()).toContain('Обращения (весь аккаунт)');
    wrapper.unmount();

    // Finding 5 (Clinic): clinic_breakdown.daily_series binds as overlay bookings series
    mockFeatures.list = ['scheduling'];
    ReportsAPI.getReports.mockResolvedValue({
      data: [{ timestamp: 1790812800, value: 12 }],
    });
    ReportsAPI.getEndToEnd.mockResolvedValue({
      data: {
        summary: {
          leads_count: 12,
          booked_leads_count: 5,
          visited_leads_count: 4,
          revenue_kzt: 50000,
        },
        clinic_breakdown: {
          daily_series: [
            { date: '2026-10-01', appointments_count: 5, completed_count: 4 },
          ],
        },
      },
    });
    const clinicWrapper = mountSales('ru');
    await flushPromises();
    const clinicDyn = clinicWrapper
      .findAllComponents(DsChartFrame)
      .find(c => c.attributes('data-test-id') === 'sales-dynamics-chart');
    expect(clinicDyn.props('overlay')).toBeTruthy();
    expect(clinicDyn.props('overlay').key).toBe('bookings');
    expect(clinicDyn.props('overlay').values).toEqual([5]);
    clinicWrapper.unmount();
  });

  it('QA R3 #1, #5, #8, #9, #12: closes CRM funnel direct-wins/open-stage, created-deals dynamics, cohort conversion, currency/lost-reasons, and money zero-base delta', async () => {
    mockFeatures.list = ['crm_deals'];

    ReportsAPI.getEndToEnd.mockResolvedValue({
      data: {
        summary: {
          leads_count: 10,
          dealt_leads_count: 6,
          won_leads_count: 2,
        },
        source_attribution: {
          summary: {
            leads_count: 10,
            dealt_leads_count: 6,
            won_leads_count: 2,
          },
          rows: [
            {
              source_key: 'wa-1',
              source_type: 'inbox',
              source_name: 'WhatsApp',
              leads_count: 1,
              deals_count: 5,
              dealt_leads_count: 1,
              won_leads_count: 0,
              won_deals_count: 0,
              revenue_kzt: 10000,
            },
          ],
        },
        crm_diagnostics: {
          summary: {
            created_deals_count: 6,
            won_deals_count: 1,
            lost_deals_count: 1,
            lost_revenue_kzt: 10000,
          },
          closing_reasons: [
            { reason_name: 'Дорого', deals_count: 1, amount_kzt: 10000 },
            { reason_name: 'Нет ответа', deals_count: 1, amount_kzt: 10000 },
          ],
          stage_conversion_and_time: [
            {
              pipeline_id: 1,
              pipeline_name: 'Воронка A',
              stage_name: 'Новый A',
              stage_outcome: 'open',
              position: 1,
              entered_deals_count: 2,
              pipeline_entered_deals_count: 3,
              pipeline_won_deals_count: 1,
            },
            {
              pipeline_id: 1,
              pipeline_name: 'Воронка A',
              stage_name: 'Победа A',
              stage_outcome: 'won',
              position: 2,
              entered_deals_count: 1,
              pipeline_entered_deals_count: 3,
              pipeline_won_deals_count: 1,
            },
            {
              pipeline_id: 2,
              pipeline_name: 'Воронка B',
              stage_name: 'Новый B',
              stage_outcome: 'open',
              position: 1,
              entered_deals_count: 3,
              pipeline_entered_deals_count: 3,
              pipeline_won_deals_count: 0,
            },
          ],
        },
      },
    });
    CrmReportsAPI.deals
      .mockResolvedValueOnce({
        data: {
          payload: {
            summary: {
              created_deals_count: 6,
              won_deals_count: 1,
              won_amount_minor: 1000000,
              win_rate: 80.0,
              currency: 'USD',
            },
            series: [],
            forecast_by_period: [
              { period: '2026-10-01', deal_count: 9, amount_minor: 900000 },
            ],
            won_lost_by_period: [
              {
                period: '2026-10-01',
                outcome: 'won',
                deal_count: 4,
                amount_minor: 400000,
              },
            ],
          },
        },
      })
      .mockResolvedValueOnce({
        data: {
          payload: {
            summary: {
              created_deals_count: 0,
              won_deals_count: 0,
              won_amount_minor: 0,
              win_rate: 80.0,
              currency: 'USD',
            },
            series: [],
          },
        },
      });
    ReportsAPI.getReports.mockResolvedValue({
      data: [{ timestamp: 1759276800, value: 42 }],
    });

    const wrapper = mountSales('ru');
    await flushPromises();

    const funnelText = wrapper
      .get('[data-test-id="sales-funnel-chart"]')
      .text();
    expect(funnelText).toContain('16,7%');
    expect(funnelText).not.toContain('80%');

    const dynChart = wrapper
      .findAllComponents(DsChartFrame)
      .find(c => c.attributes('data-test-id') === 'sales-dynamics-chart');
    expect(dynChart.props('series')).toEqual([]);

    const tableText = wrapper
      .get('[data-test-id="sales-main-table-section"]')
      .text();
    expect(tableText).toContain('0%');
    expect(tableText).not.toContain('100%');
    expect(tableText).toContain('10 000 ₸');
    expect(tableText).not.toContain('$10');

    const lostBtn = wrapper
      .get('[data-test-id="sales-table-mode-segmented"]')
      .findAll('button')
      .find(b => b.text().includes('Причины'));
    await lostBtn.trigger('click');
    await flushPromises();
    const lostFooter = wrapper.get('[data-test-id="ds-table-footer"]').text();
    expect(lostFooter).toContain('10 000 ₸');
    expect(lostFooter).not.toContain('20 000 ₸');

    expect(wrapper.text()).not.toContain('+1 000 000');

    wrapper.unmount();

    ReportsAPI.getEndToEnd.mockResolvedValue({
      data: {
        crm_diagnostics: {
          stage_conversion_and_time: [
            {
              pipeline_id: 1,
              pipeline_name: 'Воронка A',
              stage_name: 'Этап 1',
              stage_outcome: 'open',
              position: 1,
              entered_deals_count: 2,
              pipeline_entered_deals_count: 3,
              pipeline_won_deals_count: 1,
            },
            {
              pipeline_id: 1,
              pipeline_name: 'Воронка A',
              stage_name: 'Этап 2',
              stage_outcome: 'open',
              position: 2,
              entered_deals_count: 0,
              pipeline_entered_deals_count: 3,
              pipeline_won_deals_count: 1,
            },
            {
              pipeline_id: 1,
              pipeline_name: 'Воронка A',
              stage_name: 'Победа',
              stage_outcome: 'won',
              position: 3,
              entered_deals_count: 1,
              pipeline_entered_deals_count: 3,
              pipeline_won_deals_count: 1,
            },
          ],
        },
      },
    });
    const singleWrapper = mountSales('ru');
    await flushPromises();
    const singleFunnel = singleWrapper
      .findAllComponents(DsChartFrame)
      .find(c => c.attributes('data-test-id') === 'sales-funnel-chart');
    expect(singleFunnel.props('series')[0].values).toEqual([2, 0, 1]);
    expect(singleFunnel.props('summaryValue')).toBe('33,3%');
    singleWrapper.unmount();
  });

  it('QA R4 #6 & #8: keeps Pacific/Auckland 2026-03-29 chart label without TZ shift and aligns fallback conversion card & table to 20% for 10 new deals / 2 wins', async () => {
    mockFeatures.list = ['crm_deals'];
    mockAccount.timezone = 'Pacific/Auckland';

    ReportsAPI.getEndToEnd.mockRejectedValue(new Error('e2e unavailable'));
    CrmReportsAPI.deals.mockResolvedValue({
      data: {
        payload: {
          summary: {
            created_deals_count: 10,
            won_deals_count: 2,
            lost_deals_count: 0,
            won_amount_minor: 200000,
            win_rate: 100.0,
            currency: 'KZT',
          },
          series: [{ period: '2026-03-29', created_count: 10, won_count: 2 }],
          source_performance: [
            {
              source: 'META_ADS',
              deal_count: 10,
              won_count: 2,
              won_amount_minor: 200000,
              win_rate: 100.0,
            },
          ],
        },
      },
    });

    const wrapper = mountSales('ru');
    await flushPromises();

    // Finding #6: Pacific/Auckland (UTC+13) must keep 2026-03-29 on 29, NOT shift to 30
    const dynChart = wrapper
      .findAllComponents(DsChartFrame)
      .find(c => c.attributes('data-test-id') === 'sales-dynamics-chart');
    expect(dynChart.props('labels')[0]).toContain('29');
    expect(dynChart.props('labels')[0]).not.toContain('30');

    // Finding #8: Fallback conversion KPI card AND table footer MUST both show 20% (NEVER 100% on card vs 20% in table)
    const statItems = wrapper.findAll('[data-test-id="ds-stat"]');
    const convCard = statItems.find(node => node.text().includes('Конверсия'));
    expect(convCard.text()).toContain('20%');
    expect(convCard.text()).not.toContain('100%');

    const footerText = wrapper.get('[data-test-id="ds-table-footer"]').text();
    expect(footerText).toContain('20%');
    expect(footerText).not.toContain('100%');
    wrapper.unmount();
  });

  it('QA R5 #2 & #3: renders 50% stage funnel when 1 of 2 deals won in period and aligns KPI card & table to 10% in HTTP 503 fallback with prior-period win', async () => {
    mockFeatures.list = ['crm_deals'];
    mockAccount.timezone = 'UTC';

    ReportsAPI.getEndToEnd.mockRejectedValue(new Error('HTTP 503'));
    CrmReportsAPI.deals.mockResolvedValue({
      data: {
        payload: {
          summary: {
            created_deals_count: 10,
            created_cohort_won_count: 1,
            won_deals_count: 2,
            lost_deals_count: 0,
            won_amount_minor: 200000,
            win_rate: 100.0,
            currency: 'KZT',
          },
          series: [{ period: '2026-03-29', created_count: 10, won_count: 2 }],
          source_performance: [
            {
              source: 'META_ADS',
              deal_count: 10,
              won_count: 1,
              won_amount_minor: 100000,
              win_rate: 100.0,
            },
          ],
          diagnostics: {
            summary: { created_deals_count: 2, won_deals_count: 1 },
            stage_conversion_and_time: [
              {
                pipeline_id: 1,
                pipeline_name: 'Main',
                stage_id: 1,
                stage_name: 'New',
                stage_outcome: 'open',
                position: 1,
                entered_deals_count: 1,
                won_deals_count: 0,
                pipeline_entered_deals_count: 2,
                pipeline_won_deals_count: 1,
              },
              {
                pipeline_id: 1,
                pipeline_name: 'Main',
                stage_id: 2,
                stage_name: 'Won',
                stage_outcome: 'won',
                position: 2,
                entered_deals_count: 1,
                won_deals_count: 1,
                pipeline_entered_deals_count: 2,
                pipeline_won_deals_count: 1,
              },
            ],
          },
        },
      },
    });

    const wrapper = mountSales('ru');
    await flushPromises();

    // Finding #2: Funnel conversion matches nested summary (1 / 2 = 50%, not 100%)
    const funnelChart = wrapper
      .findAllComponents(DsChartFrame)
      .find(c => c.attributes('data-test-id') === 'sales-funnel-chart');
    expect(funnelChart.props('summaryValue')).toBe('50%');

    // Finding #3: KPI conversion card and table footer BOTH show 10% (1/10 created cohort),
    // while total won deals KPI card keeps 2 (all closed-won in period).
    const statItems = wrapper.findAll('[data-test-id="ds-stat"]');
    const convCard = statItems.find(node => node.text().includes('Конверсия'));
    const wonCard = statItems.find(node => node.text().includes('Выиграно'));
    expect(convCard.text()).toContain('10%');
    expect(convCard.text()).not.toContain('20%');
    expect(wonCard.text()).toContain('2');

    const footerText = wrapper.get('[data-test-id="ds-table-footer"]').text();
    expect(footerText).toContain('10%');
    expect(footerText).not.toContain('20%');
    wrapper.unmount();
  });

  it('QA R6 #1: sums disjoint mixed-case CRM source groups (meta_ads + META_ADS) in HTTP 503 fallback table so KPI and table both show 10%', async () => {
    mockFeatures.list = ['crm_deals'];
    mockAccount.timezone = 'UTC';

    ReportsAPI.getEndToEnd.mockRejectedValue(new Error('HTTP 503'));
    CrmReportsAPI.deals.mockResolvedValue({
      data: {
        payload: {
          summary: {
            created_deals_count: 10,
            created_cohort_won_count: 1,
            won_deals_count: 2,
            lost_deals_count: 0,
            won_amount_minor: 200000,
            win_rate: 100.0,
            currency: 'KZT',
          },
          series: [{ period: '2026-03-29', created_count: 10, won_count: 2 }],
          source_performance: [
            {
              source: 'meta_ads',
              deal_count: 5,
              won_count: 1,
              won_amount_minor: 100000,
              win_rate: 100.0,
            },
            {
              source: 'META_ADS',
              deal_count: 5,
              won_count: 0,
              won_amount_minor: 0,
              win_rate: 0.0,
            },
          ],
        },
      },
    });

    const wrapper = mountSales('ru');
    await flushPromises();

    const statItems = wrapper.findAll('[data-test-id="ds-stat"]');
    const convCard = statItems.find(node => node.text().includes('Конверсия'));
    const wonCard = statItems.find(node => node.text().includes('Выиграно'));
    expect(convCard.text()).toContain('10%');
    expect(convCard.text()).not.toContain('20%');
    expect(wonCard.text()).toContain('2');

    const rows = wrapper.findAll('tbody tr');
    expect(rows).toHaveLength(1);
    expect(rows[0].text()).toContain('10');
    expect(rows[0].text()).toContain('10%');
    expect(rows[0].text()).not.toContain('20%');

    const footerText = wrapper.get('[data-test-id="ds-table-footer"]').text();
    expect(footerText).toContain('10%');
    expect(footerText).not.toContain('20%');
    wrapper.unmount();
  });
});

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
import Input from 'dashboard/components-next/input/Input.vue';
import SelectMenu from 'dashboard/components-next/selectmenu/SelectMenu.vue';
import StandaloneReportsAPI from 'dashboard/api/standaloneReports';
import CrmReportsAPI from 'dashboard/api/crm/reports';

import SettingsTabsWrapper from '../components/SettingsTabsWrapper.vue';
import LiveReports from './LiveReports.vue';

const mockState = {
  features: [],
  inboxes: [
    { id: 10, name: 'WhatsApp Основной', channel_type: 'Channel::Whatsapp' },
  ],
};

const mockDispatch = vi.fn(() => Promise.resolve());

vi.mock('vue-router', () => ({
  useRoute: () => ({ params: { accountId: '7' }, query: {} }),
}));

vi.mock('dashboard/composables/store', () => ({
  useStore: () => ({ dispatch: mockDispatch }),
  useMapGetter: key => {
    if (key === 'inboxes/getInboxes') {
      return { value: mockState.inboxes };
    }
    if (key === 'accounts/isFeatureEnabledonAccount') {
      return {
        value: (_id, flag) => mockState.features.includes(flag),
      };
    }
    return { value: null };
  },
}));

vi.mock('dashboard/api/reports', () => ({
  default: {
    getSummary: vi.fn(),
    getReports: vi.fn(),
    getBotMetrics: vi.fn(),
    getInboxReports: vi.fn(),
    getInboxSummary: vi.fn(),
    getEndToEnd: vi.fn(),
  },
}));

vi.mock('dashboard/api/standaloneReports', () => ({
  default: {
    getCalls: vi.fn(),
    getLeads: vi.fn(),
    getDailyResponse: vi.fn(),
  },
}));

vi.mock('dashboard/api/crm/reports', () => ({
  default: {
    deals: vi.fn(),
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

const mountOverview = (locale = 'ru') =>
  mount(LiveReports, {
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

describe('LiveReports (Screen 1 — Сводка 2.0 Deloitte Executive)', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mockState.features = [];
    mockState.inboxes = [
      { id: 10, name: 'WhatsApp Основной', channel_type: 'Channel::Whatsapp' },
    ];

    ReportsAPI.getSummary.mockResolvedValue({
      data: {
        conversations_count: 120,
        resolutions_count: 96,
        avg_first_response_time: 180,
        previous: {
          conversations_count: 100,
          resolutions_count: 80,
          avg_first_response_time: 240,
        },
      },
    });
    ReportsAPI.getReports.mockResolvedValue({
      data: [
        { timestamp: 1700000000, value: 40 },
        { timestamp: 1700086400, value: 80 },
      ],
    });
    ReportsAPI.getEndToEnd.mockResolvedValue({ data: {} });
    ReportsAPI.getBotMetrics.mockResolvedValue({
      data: { resolution_count: 35 },
    });
    ReportsAPI.getInboxSummary.mockResolvedValue({
      data: [
        {
          id: 10,
          conversations_count: 120,
          resolved_conversations_count: 96,
        },
      ],
    });

    StandaloneReportsAPI.getCalls.mockResolvedValue({
      data: {
        payload: { summary: { logical_call_count: 0, unanswered_count: 0 } },
      },
    });
    StandaloneReportsAPI.getDailyResponse.mockResolvedValue({
      data: {
        payload: {
          summary: {
            total: 120,
            answered: 108,
            unanswered: 12,
            avg_first_response_seconds: 180,
          },
          rows: [],
        },
      },
    });
    StandaloneReportsAPI.getLeads.mockResolvedValue({
      data: {
        payload: {
          appointment_conversion: {
            leads_count: 120,
            booked_leads_count: 45,
            attended_leads_count: 38,
            appointments_count: 48,
            attended_appointments_count: 38,
            schedule_breakdown: {
              total_appointments_count: 48,
              completed_count: 38,
              completed_revenue_kzt: 950000,
            },
            attribution_breakdown: [
              {
                inbox_id: 10,
                inbox_name: 'WhatsApp Основной',
                source: 'WHATSAPP_CTWA',
                leads_count: 120,
                appointments_count: 48,
                attended_appointments_count: 38,
                completed_revenue_kzt: 950000,
              },
            ],
          },
        },
      },
    });
    CrmReportsAPI.deals.mockResolvedValue({
      data: {
        payload: {
          summary: {
            created_deals_count: 40,
            open_deals_count: 15,
            won_deals_count: 18,
            won_amount_minor: 240000000,
            win_rate: 60.0,
            deals_without_next_action_count: 3,
            currency: 'KZT',
          },
          by_inbox: [
            {
              inbox_id: 10,
              inbox_name: 'WhatsApp Основной',
              created_deals_count: 40,
              won_deals_count: 18,
              won_amount_minor: 240000000,
              currency: 'KZT',
            },
          ],
        },
      },
    });
  });

  it('renders Scheduling/Clinic profile with uniform KPI cards, side-by-side Dynamics + Funnel, zero attention bar, zero toggles, and Итого footer', async () => {
    mockState.features = ['scheduling'];
    const wrapper = mountOverview('ru');
    await flushPromises();

    expect(wrapper.findComponent(SettingsTabsWrapper).exists()).toBe(false);
    expect(wrapper.find('[data-test-id="live-attention-bar"]').exists()).toBe(
      false
    );
    expect(
      wrapper.find('[data-test-id="overview-chart-mode-segmented"]').exists()
    ).toBe(false);
    expect(
      wrapper.find('[data-test-id="ds-chart-table-toggle"]').exists()
    ).toBe(false);
    expect(
      wrapper.find('[data-test-id="overview-dynamics-chart"]').exists()
    ).toBe(true);
    expect(
      wrapper.find('[data-test-id="overview-funnel-chart"]').exists()
    ).toBe(true);
    expect(wrapper.find('[data-test-id="ds-table-footer"]').exists()).toBe(
      true
    );

    const text = wrapper.text();
    expect(text).toContain('Сводка');
    expect(text).not.toContain('Сейчас требуют внимания');
    expect(text).not.toContain('Показать таблицей');
    expect(text).toContain('Записи');
    expect(text).toContain('Состоявшиеся визиты');
    expect(text).toContain('950');
    expect(text).toContain('₸');
    expect(text).toContain('WhatsApp Основной');
    expect(text).toContain('Итого');
  });

  it('auto-adapts to Sales/CRM profile (Обращения -> Сделки -> Продажи -> Выручка) without scheduling', async () => {
    mockState.features = ['crm_deals'];
    const wrapper = mountOverview('ru');
    await flushPromises();

    expect(wrapper.find('[data-test-id="live-attention-bar"]').exists()).toBe(
      false
    );
    expect(
      wrapper.find('[data-test-id="overview-dynamics-chart"]').exists()
    ).toBe(true);
    expect(
      wrapper.find('[data-test-id="overview-funnel-chart"]').exists()
    ).toBe(true);
    expect(wrapper.find('[data-test-id="ds-table-footer"]').text()).toContain(
      'Итого'
    );

    const text = wrapper.text();
    expect(text).toContain('Сделки');
    expect(text).toContain('Продажи');
    expect(text).toContain('2 400 000 ₸');
    expect(text).toContain('Сквозная воронка обращений и сделок');
  });

  it('renders Chats fallback profile across ru, kk, and en without revenue clutter or attention strip', async () => {
    mockState.features = [];

    const ruWrapper = mountOverview('ru');
    await flushPromises();
    expect(ruWrapper.find('[data-test-id="live-attention-bar"]').exists()).toBe(
      false
    );
    expect(ruWrapper.text()).toContain('Решённые диалоги');
    expect(ruWrapper.text()).toContain('Первый ответ');
    expect(ruWrapper.text()).not.toContain('Выручка');
    expect(ruWrapper.text()).not.toContain('Сейчас требуют внимания');

    const kkWrapper = mountOverview('kk');
    await flushPromises();
    expect(kkWrapper.text()).toContain('Жиынтық');
    expect(kkWrapper.text()).toContain('Шешілген диалогтар');
    expect(kkWrapper.text()).toContain('Барлығы');

    const enWrapper = mountOverview('en');
    await flushPromises();
    expect(enWrapper.text()).toContain('Overview');
    expect(enWrapper.text()).toContain('Resolved dialogs');
    expect(enWrapper.text()).toContain('Total');
  });

  it('enforces monotonic funnel math <= 100% even when mismatched bookings exceed leads (8 -> 80 never renders 1000%)', async () => {
    mockState.features = ['scheduling'];
    ReportsAPI.getSummary.mockResolvedValue({
      data: {
        conversations_count: 8,
        resolutions_count: 6,
        avg_first_response_time: 120,
        previous: { conversations_count: 5, resolutions_count: 4 },
      },
    });
    ReportsAPI.getEndToEnd.mockResolvedValue({
      data: {
        summary: {
          leads_count: 8,
          bookings_count: 80,
          visits_count: 45,
          revenue_kzt: 500000,
        },
      },
    });
    StandaloneReportsAPI.getLeads.mockResolvedValue({
      data: {
        payload: {
          appointment_conversion: {
            leads_count: 8,
            appointments_count: 80,
            attended_appointments_count: 45,
          },
        },
      },
    });

    const wrapper = mountOverview('ru');
    await flushPromises();

    const funnel = wrapper.get('[data-test-id="overview-funnel-chart"]');
    const funnelText = funnel.text();
    expect(funnelText).not.toContain('1000%');
    expect(funnelText).toContain('Когортные данные недоступны');
  });

  it('QA R2 #1: never switches off cohort mode when booked_leads_count/dealt_leads_count are 0 (clinic & CRM)', async () => {
    // Clinic: 2 leads with 0 cohort bookings/visits, 7 dialogs, 5 out-of-cohort appointments => must render 2 -> 0 -> 0 (0%)
    mockState.features = ['scheduling'];
    ReportsAPI.getSummary.mockResolvedValue({
      data: { conversations_count: 7, resolutions_count: 4 },
    });
    ReportsAPI.getEndToEnd.mockResolvedValue({
      data: {
        summary: {
          leads_count: 2,
          booked_leads_count: 0,
          visited_leads_count: 0,
          bookings_count: 5,
          visits_count: 4,
          revenue_kzt: 100000,
        },
        clinic_breakdown: {
          attendance: {
            total_appointments: 5,
            completed_count: 4,
            revenue_kzt: 100000,
          },
        },
      },
    });
    const clinicWrapper = mountOverview('ru');
    await flushPromises();
    const clinicFunnel = clinicWrapper.get(
      '[data-test-id="overview-funnel-chart"]'
    );
    expect(clinicFunnel.text()).not.toContain('57,1%');
    expect(
      clinicFunnel.get('[data-test-id="ds-funnel-summary"]').text()
    ).toContain('0%');
    const clinicVals = clinicFunnel
      .findAll('[data-test-id="ds-funnel-count"]')
      .map(n => n.text().trim());
    expect(clinicVals).toEqual(['2', '0', '0']);
    clinicWrapper.unmount();

    // CRM: 1 lead with 0 cohort deals/wins, 2 unrelated created deals, 5 old wins => must render 1 -> 0 -> 0 (0%)
    mockState.features = ['crm_deals'];
    ReportsAPI.getSummary.mockResolvedValue({
      data: { conversations_count: 2, resolutions_count: 1 },
    });
    ReportsAPI.getEndToEnd.mockResolvedValue({
      data: {
        summary: {
          leads_count: 1,
          dealt_leads_count: 0,
          won_leads_count: 0,
          deals_count: 2,
          won_deals_count: 5,
        },
      },
    });
    CrmReportsAPI.deals.mockResolvedValue({
      data: {
        payload: {
          summary: {
            created_deals_count: 2,
            won_deals_count: 5,
            won_amount_minor: 50000000,
            currency: 'KZT',
          },
          by_inbox: [],
        },
      },
    });
    const crmWrapper = mountOverview('ru');
    await flushPromises();
    const crmFunnel = crmWrapper.get('[data-test-id="overview-funnel-chart"]');
    expect(
      crmFunnel.get('[data-test-id="ds-funnel-summary"]').text()
    ).toContain('0%');
    const crmVals = crmFunnel
      .findAll('[data-test-id="ds-funnel-count"]')
      .map(n => n.text().trim());
    expect(crmVals).toEqual(['1', '0', '0']);
    crmWrapper.unmount();
  });

  it('QA R2 #7: aggregates organic + Meta ad rows per channel instead of dropping paid ad revenue', async () => {
    mockState.features = ['scheduling'];
    ReportsAPI.getEndToEnd.mockResolvedValue({
      data: {
        summary: {
          leads_count: 3,
          booked_leads_count: 1,
          visited_leads_count: 1,
          revenue_kzt: 10000,
        },
        source_attribution: {
          inboxes: [
            {
              source_type: 'inbox',
              inbox_id: 10,
              inbox_name: 'WhatsApp Основной',
              leads_count: 2,
              booked_leads_count: 0,
              revenue_kzt: 0,
            },
          ],
          meta_ads: [
            {
              source_type: 'meta_ad',
              inbox_id: 10,
              inbox_name: 'WhatsApp Основной',
              leads_count: 1,
              booked_leads_count: 1,
              revenue_kzt: 10000,
            },
          ],
          rows: [
            {
              source_type: 'inbox',
              inbox_id: 10,
              inbox_name: 'WhatsApp Основной',
              leads_count: 2,
              booked_leads_count: 0,
              revenue_kzt: 0,
            },
            {
              source_type: 'meta_ad',
              inbox_id: 10,
              inbox_name: 'WhatsApp Основной',
              leads_count: 1,
              booked_leads_count: 1,
              revenue_kzt: 10000,
            },
          ],
        },
      },
    });

    const wrapper = mountOverview('ru');
    await flushPromises();
    const tableText = wrapper
      .get('[data-test-id="overview-channels-section"]')
      .text();
    expect(tableText).toContain('10 000 ₸');
    wrapper.unmount();
  });

  it('QA R2 #8: preserves current period clinic data when previous period fails, and never treats incoming_messages_count as answered chats', async () => {
    mockState.features = ['scheduling'];
    StandaloneReportsAPI.getLeads
      .mockResolvedValueOnce({
        data: {
          payload: {
            appointment_conversion: {
              leads_count: 20,
              booked_leads_count: 8,
              attended_leads_count: 6,
              schedule_breakdown: {
                total_appointments_count: 8,
                completed_count: 6,
                completed_revenue_kzt: 420000,
              },
            },
          },
        },
      })
      .mockRejectedValueOnce(new Error('prev timeout'));

    const clinicWrapper = mountOverview('ru');
    await flushPromises();
    expect(clinicWrapper.text()).toContain('420 000 ₸');
    clinicWrapper.unmount();

    mockState.features = [];
    ReportsAPI.getSummary.mockResolvedValue({
      data: {
        conversations_count: 10,
        incoming_messages_count: 25,
        resolutions_count: 0,
      },
    });
    StandaloneReportsAPI.getDailyResponse.mockResolvedValue({
      data: {
        payload: {
          summary: { total: 10, answered: 0, unanswered: 10 },
          rows: [],
        },
      },
    });
    const chatsWrapper = mountOverview('ru');
    await flushPromises();
    const chatFunnel = chatsWrapper.get(
      '[data-test-id="overview-funnel-chart"]'
    );
    const vals = chatFunnel
      .findAll('[data-test-id="ds-funnel-count"]')
      .map(n => n.text().trim());
    expect(vals).toEqual(['10', '0']);
    chatsWrapper.unmount();
  });

  it('never substitutes resolved_conversations_count for CRM deals in channel table and handles zero inquiries safely', async () => {
    mockState.features = ['crm_deals'];
    mockState.inboxes = [
      { id: 10, name: 'WhatsApp Основной', channel_type: 'Channel::Whatsapp' },
      { id: 12, name: 'Instagram Direct', channel_type: 'Channel::Instagram' },
    ];
    ReportsAPI.getInboxSummary.mockResolvedValue({
      data: [
        {
          id: 10,
          conversations_count: 20,
          resolved_conversations_count: 96,
        },
        {
          id: 12,
          conversations_count: 0,
          resolved_conversations_count: 0,
        },
      ],
    });
    CrmReportsAPI.deals.mockResolvedValue({
      data: {
        payload: {
          summary: {
            created_deals_count: 10,
            open_deals_count: 4,
            won_deals_count: 6,
            won_amount_minor: 65000000,
            win_rate: 60.0,
            deals_without_next_action_count: 1,
            currency: 'KZT',
          },
          by_inbox: [
            {
              inbox_id: 10,
              inbox_name: 'WhatsApp Основной',
              created_deals_count: 8,
              won_deals_count: 4,
              won_amount_minor: 45000000,
              currency: 'KZT',
            },
            {
              inbox_id: 12,
              inbox_name: 'Instagram Direct',
              created_deals_count: 2,
              won_deals_count: 2,
              won_amount_minor: 20000000,
              currency: 'KZT',
            },
          ],
        },
      },
    });

    const wrapper = mountOverview('ru');
    await flushPromises();

    const channelSection = wrapper.find(
      '[data-test-id="overview-channels-section"]'
    );
    const tableText = channelSection.text();

    expect(tableText).not.toContain('96');
    expect(tableText).toContain('4');
    expect(tableText).toContain('450 000 ₸');
    expect(tableText).toContain('20%');
    expect(tableText).toContain('0%');
    expect(tableText).toContain('Итого');
    expect(tableText).not.toContain('NaN');
  });

  it('passes selected inbox_id to CRM deals requests and renders DS Input on custom period', async () => {
    mockState.features = ['crm_deals'];
    mockState.inboxes = [
      { id: 10, name: 'WhatsApp Основной', channel_type: 'Channel::Whatsapp' },
      { id: 12, name: 'Instagram Direct', channel_type: 'Channel::Instagram' },
    ];

    const wrapper = mountOverview('ru');
    await flushPromises();
    CrmReportsAPI.deals.mockClear();

    const inboxSelect = wrapper.findComponent(SelectMenu);
    await inboxSelect.vm.$emit('update:modelValue', '12');
    await flushPromises();

    const periodCalls = CrmReportsAPI.deals.mock.calls.filter(
      ([params]) => params?.since !== undefined
    );
    expect(periodCalls).toHaveLength(2);
    expect(periodCalls[0][0].inbox_id).toBe('12');
    expect(periodCalls[1][0].inbox_id).toBe('12');

    const customPresetBtn = wrapper
      .find('[data-test-id="report-period-segmented"]')
      .findAll('button')
      .find(btn => btn.text().includes('Период'));
    await customPresetBtn.trigger('click');
    await flushPromises();

    const dateInputs = wrapper.findAllComponents(Input);
    expect(dateInputs.length).toBeGreaterThanOrEqual(2);
    expect(dateInputs[0].props('type')).toBe('date');
  });

  it('QA R3 #2, #4, #12: clears stale endToEnd on channel filter partial failure, uses by_inbox & JSON inbox summary, and formats zero-base money deltas', async () => {
    mockState.features = ['scheduling'];
    mockState.inboxes = [
      { id: 10, name: 'WhatsApp Основной', channel_type: 'Channel::Whatsapp' },
      { id: 12, name: 'Instagram Direct', channel_type: 'Channel::Instagram' },
    ];
    ReportsAPI.getInboxSummary.mockResolvedValue({
      data: [
        { id: 10, conversations_count: 2, resolved_conversations_count: 1 },
        { id: 12, conversations_count: 4, resolved_conversations_count: 3 },
      ],
    });
    ReportsAPI.getEndToEnd.mockResolvedValueOnce({
      data: {
        summary: {
          leads_count: 21,
          booked_leads_count: 11,
          visited_leads_count: 10,
          revenue_kzt: 30000,
        },
        source_attribution: {
          by_inbox: [
            {
              inbox_id: 10,
              inbox_name: 'WhatsApp Основной',
              channel_type: 'Channel::Whatsapp',
              leads_count: 2,
              booked_leads_count: 1,
              revenue_kzt: 10000,
            },
            {
              inbox_id: 12,
              inbox_name: 'Instagram Direct',
              channel_type: 'Channel::Instagram',
              leads_count: 4,
              booked_leads_count: 2,
              revenue_kzt: 20000,
            },
          ],
          rows: [],
        },
      },
    });
    StandaloneReportsAPI.getLeads
      .mockResolvedValueOnce({
        data: {
          payload: {
            appointment_conversion: {
              scheduling_enabled: true,
              leads_count: 21,
              booked_leads_count: 11,
              attended_leads_count: 10,
              completed_revenue_kzt: 30000,
              attribution_breakdown: [
                {
                  inbox_id: 10,
                  inbox_name: 'WhatsApp Основной',
                  leads_count: 2,
                  booked_leads_count: 1,
                  attended_leads_count: 1,
                  completed_revenue_kzt: 10000,
                },
              ],
            },
          },
        },
      })
      .mockResolvedValueOnce({
        data: {
          payload: {
            appointment_conversion: {
              scheduling_enabled: true,
              leads_count: 0,
              booked_leads_count: 0,
              attended_leads_count: 0,
              completed_revenue_kzt: 0,
            },
          },
        },
      });

    const wrapper = mountOverview('ru');
    await flushPromises();

    const tableText = wrapper
      .get('[data-test-id="overview-channels-section"]')
      .text();
    expect(tableText).toContain('10 000 ₸');
    expect(tableText).toContain('20 000 ₸');
    expect(wrapper.text()).toContain('+30 000 ₸');

    // Switch to channel 10 and reject getEndToEnd => MUST show 2->1->1 (NEVER stale 21->11->10)
    ReportsAPI.getEndToEnd.mockRejectedValueOnce(new Error('e2e unavailable'));
    StandaloneReportsAPI.getLeads
      .mockResolvedValueOnce({
        data: {
          payload: {
            appointment_conversion: {
              scheduling_enabled: true,
              attribution_breakdown: [
                {
                  inbox_id: 10,
                  inbox_name: 'WhatsApp Основной',
                  leads_count: 2,
                  booked_leads_count: 1,
                  attended_leads_count: 1,
                  completed_revenue_kzt: 10000,
                },
              ],
            },
          },
        },
      })
      .mockResolvedValueOnce({ data: { payload: {} } });

    const inboxSelect = wrapper.findComponent(SelectMenu);
    await inboxSelect.vm.$emit('update:modelValue', '10');
    await flushPromises();

    const funnelVals = wrapper
      .get('[data-test-id="overview-funnel-chart"]')
      .findAll('[data-test-id="ds-funnel-count"]')
      .map(n => n.text().trim());
    expect(funnelVals).toEqual(['2', '1', '1']);
    expect(funnelVals).not.toEqual(['21', '11', '10']);
    wrapper.unmount();
  });

  it('QA R4 #2: clears stale overview metrics during period switch and shows explicit error state when channel breakdown fails even with cached inboxes', async () => {
    mockState.features = [];
    mockState.inboxes = [
      { id: 10, name: 'WhatsApp Основной', channel_type: 'Channel::Whatsapp' },
      { id: 12, name: 'Instagram Direct', channel_type: 'Channel::Instagram' },
    ];
    ReportsAPI.getSummary.mockResolvedValue({
      data: {
        conversations_count: 77,
        resolutions_count: 60,
        avg_first_response_time: 90,
      },
    });
    ReportsAPI.getInboxSummary.mockResolvedValue({
      data: [
        { id: 10, conversations_count: 40, resolved_conversations_count: 30 },
        { id: 12, conversations_count: 37, resolved_conversations_count: 30 },
      ],
    });

    const wrapper = mountOverview('ru');
    await flushPromises();
    expect(wrapper.text()).toContain('77');

    let resolveSummary;
    let rejectInboxes;
    ReportsAPI.getSummary.mockImplementation(
      () =>
        new Promise(resolve => {
          resolveSummary = resolve;
        })
    );
    ReportsAPI.getInboxSummary.mockImplementation(
      () =>
        new Promise((_resolve, reject) => {
          rejectInboxes = reject;
        })
    );

    const periodBtn = wrapper
      .get('[data-test-id="report-period-segmented"]')
      .findAll('button')
      .find(b => b.text().includes('7 дней'));
    await periodBtn.trigger('click');

    // Stale 77 must be cleared immediately while requests are in flight
    expect(wrapper.text()).not.toContain('77');

    resolveSummary({
      data: {
        conversations_count: 15,
        resolutions_count: 10,
        avg_first_response_time: 60,
      },
    });
    rejectInboxes(new Error('inbox summary down'));
    await flushPromises();

    // Channels table MUST show explicit error state even though Vuex inboxes store has 2 channels
    const channelsSection = wrapper.get(
      '[data-test-id="overview-channels-section"]'
    );
    const errorState = channelsSection.get('[data-state="error"]');
    expect(errorState.attributes('role')).toBe('alert');
    expect(errorState.text()).toContain(
      'Не удалось загрузить статистику по каналам'
    );
    expect(channelsSection.find('table').exists()).toBe(false);

    const partialAlert = wrapper.get('[data-test-id="overview-partial-error"]');
    expect(partialAlert.attributes('role')).toBe('alert');
    expect(partialAlert.text()).toContain('статистика по каналам');
    expect(partialAlert.text()).not.toContain('REPORTS_V2.');
    wrapper.unmount();
  });
});

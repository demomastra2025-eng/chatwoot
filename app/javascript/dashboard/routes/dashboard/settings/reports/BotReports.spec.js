import { reactive } from 'vue';
import { flushPromises, mount } from '@vue/test-utils';
import { createI18n } from 'vue-i18n';
import { createStore } from 'vuex';
import { beforeEach, describe, expect, it, vi } from 'vitest';

import ruReport from 'dashboard/i18n/locale/ru/report.json';
import kkReport from 'dashboard/i18n/locale/kk/report.json';
import enReport from 'dashboard/i18n/locale/en/report.json';
import ruDs from 'dashboard/i18n/locale/ru/designSystem.json';
import kkDs from 'dashboard/i18n/locale/kk/designSystem.json';
import enDs from 'dashboard/i18n/locale/en/designSystem.json';

import StandaloneReportsAPI from 'dashboard/api/standaloneReports';
import SelectMenu from 'dashboard/components-next/selectmenu/SelectMenu.vue';
import DsChartFrame from 'dashboard/components-next/ds/DsChartFrame.vue';
import ReportPeriodToolbar from './components/ReportPeriodToolbar.vue';
import BotReports from './BotReports.vue';

const route = reactive({ params: { accountId: '74' } });
vi.mock('vue-router', async importOriginal => ({
  ...(await importOriginal()),
  useRoute: () => route,
}));

vi.mock('dashboard/api/standaloneReports', () => ({
  default: { getAiAgents: vi.fn() },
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

const response = (messageCount = 12) => ({
  data: {
    payload: {
      totals: {
        message_count: messageCount,
        conversation_count: 10,
        completion_count: 6,
        handoff_count: 2,
        outcome_count: 8,
        classification_counts: { completed: 5, failed: 1, unclassified: 2 },
      },
      series: [
        {
          date: '2026-10-10',
          message_count: messageCount,
          completion_count: 6,
          handoff_count: 2,
        },
      ],
      agents: [{ id: 8, name: 'Consultant', active: true }],
      agent_breakdown: [
        {
          assistant_id: 8,
          name: 'Consultant',
          message_count: messageCount,
          conversation_count: 10,
          completion_count: 6,
          handoff_count: 2,
        },
      ],
      reasons: [
        {
          assistant_id: 8,
          type: 'handoff',
          reason_id: 'faq_no_answer',
          label: 'Нет ответа в FAQ',
          count: 2,
        },
      ],
      benefit: {
        summary: {
          ai_conversations_count: 10,
          ai_messages_count: messageCount,
          ai_resolved_count: 6,
          ai_resolved_conversations_count: 6,
          ai_handoff_count: 2,
          ai_closed_percent: 75.0,
          minutes_per_conversation: 4,
          saved_minutes: 24,
          saved_hours: 0.4,
          ai_bookings_count: 3,
          ai_won_deals_count: 2,
          ai_revenue_kzt: 320000,
        },
        night_weekend: {
          after_hours_conversations_count: 4,
          after_hours_share_percent: 40.0,
          weekend_conversations_count: 2,
        },
        daily_series: [
          {
            date: '2026-10-10',
            conversations_count: 10,
            messages_count: messageCount,
            resolved_count: 6,
            handoff_count: 2,
          },
        ],
        escalation_reasons: [],
      },
    },
    meta: {
      from_date: '2026-10-01',
      to_date: '2026-10-10',
      timezone: 'Asia/Almaty',
      max_range_days: 90,
    },
  },
});

const buildStore = ({ captainPlatformAccess = true } = {}) =>
  createStore({
    getters: {
      getCurrentUser: () => ({
        captain_platform_access: captainPlatformAccess,
      }),
    },
  });

const mountReport = (locale = 'ru', { captainPlatformAccess = true } = {}) =>
  mount(BotReports, {
    global: {
      plugins: [buildI18n(locale), buildStore({ captainPlatformAccess })],
    },
  });

describe('BotReports (Screen 5 — Польза ИИ 2.0)', () => {
  beforeEach(() => {
    vi.resetAllMocks();
    route.params.accountId = '74';
    StandaloneReportsAPI.getAiAgents.mockResolvedValue(response());
  });

  it('renders AI benefit KPIs, DsChartFrame (line + secondary messages), and DsTable modes (agents, escalation reasons, classification) across ru/kk/en', async () => {
    const wrapper = mountReport('ru');
    await flushPromises();

    expect(wrapper.findAllComponents(ReportPeriodToolbar)).toHaveLength(1);
    const totalsText = wrapper.get('[data-testid="ai-report-totals"]').text();
    expect(totalsText).toContain('60%');
    expect(totalsText).toContain('4');
    expect(totalsText).toContain('Вне смены: 40% · Выходные: 2');
    expect(totalsText).toContain('24 мин');
    expect(totalsText).toContain('По 4 мин на 6 диалогов');
    expect(totalsText).toContain('320 000 ₸');
    expect(totalsText).toContain('12');

    const chart = wrapper.findComponent(DsChartFrame);
    expect(chart.exists()).toBe(true);
    expect(chart.props('kind')).toBe('line');
    expect(chart.props('series')[0].values).toEqual([6]);
    expect(chart.props('series')[1].values).toEqual([2]);
    expect(chart.props('secondary').values).toEqual([12]);
    expect(wrapper.find('[data-test-id="ai-funnel-chart"]').exists()).toBe(
      true
    );
    expect(
      wrapper.find('[data-test-id="ds-chart-table-toggle"]').exists()
    ).toBe(false);
    expect(wrapper.find('[data-test-id="ds-table-footer"]').text()).toContain(
      'Итого'
    );

    // Defaults to the general summary (reasons) even for superadmin; agents breakdown is optional
    expect(wrapper.text()).toContain('Нет ответа в FAQ');
    expect(wrapper.findAll('[role="meter"]').length).toBeGreaterThan(0);

    const seg = wrapper.find('[data-test-id="ai-table-mode-segmented"]');
    const segButtons = seg.findAll('button');
    expect(segButtons[0].text()).toContain('Причины передач');
    expect(segButtons[segButtons.length - 1].text()).toContain('Ассистенты');

    const qualityBtn = segButtons.find(b => b.text().includes('Классификация'));
    await qualityBtn.trigger('click');
    await flushPromises();
    expect(
      wrapper.get('[data-testid="classification-failed"]').text()
    ).toContain('1');
    expect(
      wrapper.get('[data-testid="classification-unclassified"]').text()
    ).toContain('2');

    const agentsBtn = segButtons.find(b => b.text().includes('Ассистенты'));
    await agentsBtn.trigger('click');
    await flushPromises();
    expect(wrapper.text()).toContain('Consultant');
    expect(wrapper.findAll('[role="meter"]').length).toBeGreaterThan(0);

    const kkWrapper = mountReport('kk');
    await flushPromises();
    expect(kkWrapper.text()).toContain('ЖИ пайдасы');

    const enWrapper = mountReport('en');
    await flushPromises();
    expect(enWrapper.text()).toContain('AI impact');
  });

  it('requests includeBenefit=true and applies period and assistant filters cleanly', async () => {
    const wrapper = mountReport('ru');
    await flushPromises();

    expect(StandaloneReportsAPI.getAiAgents).toHaveBeenCalledWith(
      expect.objectContaining({
        includeBenefit: true,
        assistantId: undefined,
      })
    );

    const select = wrapper.findComponent(SelectMenu);
    await select.vm.$emit('update:modelValue', '8');
    await flushPromises();

    expect(StandaloneReportsAPI.getAiAgents).toHaveBeenLastCalledWith(
      expect.objectContaining({
        assistantId: '8',
        includeBenefit: true,
      })
    );
  });

  it('shows DsState error alert on failure and never displays false zero activity', async () => {
    StandaloneReportsAPI.getAiAgents.mockRejectedValue(
      new Error('unavailable')
    );
    const wrapper = mountReport('ru');
    await flushPromises();

    expect(wrapper.find('[role="alert"]').exists()).toBe(true);
    expect(wrapper.find('[data-testid="ai-report-totals"]').exists()).toBe(
      false
    );
  });

  it('discards a late response from another workspace', async () => {
    let finishOld;
    StandaloneReportsAPI.getAiAgents.mockImplementationOnce(
      () =>
        new Promise(resolve => {
          finishOld = resolve;
        })
    );
    const wrapper = mountReport('ru');
    route.params.accountId = '530';
    await flushPromises();
    finishOld(response(999));
    await flushPromises();

    expect(wrapper.get('[data-testid="ai-report-totals"]').text()).toContain(
      '12'
    );
    expect(wrapper.text()).not.toContain('999');
  });
  it('computes 0 saved time when AI conversations have 0 autonomous resolutions and uses 4m coefficient', async () => {
    const unresolvedPayload = response(15);
    unresolvedPayload.data.payload.totals.completion_count = 0;
    unresolvedPayload.data.payload.benefit.summary = {
      ai_conversations_count: 10,
      ai_messages_count: 15,
      ai_resolved_count: 0,
      ai_resolved_conversations_count: 0,
      ai_handoff_count: 4,
      ai_closed_percent: 0,
      minutes_per_conversation: 4,
      saved_minutes: 0,
      saved_hours: 0,
      ai_bookings_count: 0,
      ai_won_deals_count: 0,
      ai_revenue_kzt: 0,
    };
    StandaloneReportsAPI.getAiAgents.mockResolvedValueOnce(unresolvedPayload);

    const wrapper = mountReport('ru');
    await flushPromises();

    const totalsText = wrapper.get('[data-testid="ai-report-totals"]').text();
    expect(totalsText).toContain(
      'Сэкономлено времени команды0По 4 мин на 0 диалогов'
    );
    expect(totalsText).not.toContain('50 мин');
    expect(totalsText).not.toContain('По 5 мин');
  });

  it('hides multi-agent filter and agents table mode for regular client accounts', async () => {
    const wrapper = mountReport('ru', { captainPlatformAccess: false });
    await flushPromises();

    expect(wrapper.findComponent(SelectMenu).exists()).toBe(false);
    const seg = wrapper.find('[data-test-id="ai-table-mode-segmented"]');
    expect(seg.text()).not.toContain('По агентам');
    expect(wrapper.text()).toContain('Нет ответа в FAQ');
  });

  it('QA R2 #3: never inflates unique AI dialogs with raw resolution events and computes autonomy from unique dialogs', async () => {
    StandaloneReportsAPI.getAiAgents.mockResolvedValue({
      data: {
        payload: {
          totals: {
            conversation_count: 2,
            message_count: 10,
            completion_count: 5,
            handoff_count: 1,
          },
          agents: [],
          agent_breakdown: [],
          reasons: [],
          benefit: {
            summary: {
              ai_conversations_count: 2,
              ai_messages_count: 10,
              ai_resolved_count: 5,
              ai_handoff_count: 1,
              ai_resolved_conversations_count: 1,
              ai_handoff_conversations_count: 1,
              ai_classified_conversations_count: 2,
              ai_autonomous_percent: 50.0,
              ai_closed_percent: 83.3,
              minutes_per_conversation: 4,
              saved_minutes: 4,
            },
            night_weekend: {
              after_hours_conversations_count: 0,
              after_hours_share_percent: 0,
              weekend_conversations_count: 0,
            },
            daily_series: [],
            escalation_reasons: [],
          },
        },
        meta: { timezone: 'Asia/Almaty' },
      },
    });

    const wrapper = mountReport('ru');
    await flushPromises();

    const funnel = wrapper.get('[data-test-id="ai-funnel-chart"]');
    const vals = funnel
      .findAll('[data-test-id="ds-funnel-count"]')
      .map(n => n.text().trim());
    expect(vals).toEqual(['2', '2', '1']);
    expect(funnel.get('[data-test-id="ds-funnel-summary"]').text()).toContain(
      '50%'
    );
    expect(wrapper.get('[data-testid="ai-report-totals"]').text()).toContain(
      '50%'
    );
    expect(
      wrapper.get('[data-testid="ai-report-totals"]').text()
    ).not.toContain('83,3%');
    wrapper.unmount();
  });

  it('QA R3 #10: uses canonical unique conversation count in AI footer (1, not 2 across 2 assistants) and plots autonomous closures + messages', async () => {
    StandaloneReportsAPI.getAiAgents.mockResolvedValue({
      data: {
        payload: {
          totals: {
            conversation_count: 1,
            message_count: 8,
            completion_count: 2,
            handoff_count: 0,
          },
          agent_breakdown: [
            {
              assistant_id: 1,
              name: 'Bot A',
              conversation_count: 1,
              message_count: 5,
              completion_count: 1,
              handoff_count: 0,
            },
            {
              assistant_id: 2,
              name: 'Bot B',
              conversation_count: 1,
              message_count: 3,
              completion_count: 1,
              handoff_count: 0,
            },
          ],
          benefit: {
            summary: {
              ai_conversations_count: 1,
              ai_classified_conversations_count: 1,
              ai_resolved_conversations_count: 1,
              ai_resolved_count: 2,
              ai_handoff_count: 0,
              ai_autonomous_percent: 100,
            },
            daily_series: [
              {
                date: '2026-10-01',
                conversations_count: 1,
                messages_count: 8,
                resolved_count: 2,
                autonomous_resolved_count: 1,
                handoff_count: 0,
              },
            ],
            escalation_reasons: [],
          },
          meta: { timezone: 'Asia/Almaty' },
        },
      },
    });

    const wrapper = mountReport('ru');
    await flushPromises();

    const agentsBtn = wrapper
      .find('[data-test-id="ai-table-mode-segmented"]')
      .findAll('button')
      .find(b => b.text().includes('Ассистенты'));
    await agentsBtn.trigger('click');
    await flushPromises();

    const footerCells = wrapper
      .get('[data-test-id="ds-table-footer"]')
      .findAll('td')
      .map(td => td.text().trim());
    expect(footerCells[1]).toBe('1');
    expect(footerCells[2]).toBe('8');

    const chart = wrapper.findComponent(DsChartFrame);
    expect(chart.props('series')[0].values).toEqual([1]);
    expect(chart.props('series')[1].values).toEqual([0]);
    expect(chart.props('secondary').values).toEqual([8]);
    wrapper.unmount();
  });
});

import { reactive } from 'vue';
import { flushPromises, mount } from '@vue/test-utils';
import { createI18n } from 'vue-i18n';
import { beforeEach, describe, expect, it, vi } from 'vitest';

import ruReport from 'dashboard/i18n/locale/ru/report.json';
import ruDs from 'dashboard/i18n/locale/ru/designSystem.json';
import StandaloneReportsAPI from 'dashboard/api/standaloneReports';
import DsChartFrame from 'dashboard/components-next/ds/DsChartFrame.vue';
import CallReports from './CallReports.vue';

const route = reactive({ params: { accountId: '43' } });
vi.mock('vue-router', async importOriginal => ({
  ...(await importOriginal()),
  useRoute: () => route,
}));

vi.mock('dashboard/api/standaloneReports', () => ({
  default: { getCalls: vi.fn() },
}));

const sampleResponse = () => ({
  data: {
    payload: {
      summary: {
        logical_call_count: 10,
        answered_count: 8,
        unanswered_count: 2,
        inbound_count: 7,
        outbound_count: 3,
        answer_rate_percent: 80.0,
        average_answered_duration_seconds: 95,
      },
      daily: [
        {
          date: '2026-10-18',
          logical_call_count: 10,
          answered_count: 8,
          unanswered_count: 2,
        },
      ],
      rows: [],
      diagnostics: {
        summary: {
          missed_calls_count: 2,
          callback_within_24h_percent: 50.0,
          after_hours_missed_count: 1,
        },
        hourly_profile: [
          {
            hour: 9,
            total_calls: 6,
            answered_count: 5,
            missed_count: 1,
          },
          {
            hour: 10,
            total_calls: 4,
            answered_count: 3,
            missed_count: 1,
          },
        ],
        call_log: [
          {
            id: 101,
            direction: 'inbound',
            status: 'completed',
            started_at: '2026-10-18T09:15:00Z',
            answered: true,
            answered_at: '2026-10-18T09:15:05Z',
            duration_seconds: 95,
            provider: 'sipuni',
            inbox_name: 'Клиника Алматы',
            contact_id: 55,
            contact_name: 'Алия Серикова',
            conversation_id: 777,
            from_number: '+77015554433',
            to_number: '+77270001122',
            callback_within_24h: null,
          },
          {
            id: 102,
            direction: 'inbound',
            status: 'completed',
            started_at: '2026-10-18T10:00:00Z',
            answered: false,
            answered_at: null,
            duration_seconds: null,
            provider: 'binotel',
            inbox_name: 'Клиника Алматы',
            contact_id: null,
            contact_name: null,
            conversation_id: null,
            from_number: '+77029998877',
            to_number: '+77270001122',
            callback_within_24h: false,
          },
        ],
      },
      coverage: {
        complete: true,
        sampled_calls: 10,
        limit: 50000,
      },
    },
    meta: {
      from_date: '2026-10-12',
      to_date: '2026-10-18',
      timezone: 'Asia/Almaty',
      max_range_days: 90,
    },
  },
});

const mountReport = (props = {}) =>
  mount(CallReports, {
    props,
    global: {
      plugins: [
        createI18n({
          legacy: false,
          locale: 'ru',
          messages: { ru: { ...ruReport, ...ruDs } },
        }),
      ],
      stubs: {
        RouterLink: {
          props: ['to'],
          template: '<a :href="to"><slot /></a>',
        },
      },
    },
  });

describe('CallReports (Screen 3 — Звонки 2.0)', () => {
  beforeEach(() => {
    vi.resetAllMocks();
    route.params.accountId = '43';
    StandaloneReportsAPI.getCalls.mockResolvedValue(sampleResponse());
  });

  it('renders DsStatGroup with callback rate, DsChartFrame (daily/hourly + secondary missed), and DsTable with DsStatusDot', async () => {
    const wrapper = mountReport();
    await flushPromises();

    const text = wrapper.text();
    expect(text).toContain('80%');
    expect(text).toContain('50%');
    expect(text).toContain('Алия Серикова');
    expect(text).toContain('+77015554433');
    expect(text).toContain('#777');
    expect(text).toContain('Sipuni');
    expect(text).toContain('Binotel');
    expect(text).toContain('Принят');
    expect(text).toContain('Без ответа');
    expect(text).toContain('Не перезвонили');

    const chart = wrapper.findComponent(DsChartFrame);
    expect(chart.exists()).toBe(true);
    expect(chart.props('series')[0].values).toEqual([10]);
    expect(chart.props('overlay').values).toEqual([8]);
    expect(wrapper.find('[data-test-id="calls-funnel-chart"]').exists()).toBe(
      true
    );
    expect(
      wrapper.find('[data-test-id="ds-chart-table-toggle"]').exists()
    ).toBe(false);
    expect(wrapper.find('[data-test-id="ds-table-footer"]').text()).toContain(
      'Итого'
    );

    const hourlyBtn = wrapper
      .find('[data-test-id="calls-chart-mode-segmented"]')
      .findAll('button')
      .find(b => b.text().includes('По часам'));
    await hourlyBtn.trigger('click');
    await flushPromises();

    expect(chart.props('labels')).toEqual(['09:00', '10:00']);
    wrapper.unmount();
  });
  it('prefers conversation_display_id over internal conversation_id for links and falls back cleanly', async () => {
    const payload = sampleResponse();
    payload.data.payload.diagnostics.call_log[0].conversation_display_id = 42;
    StandaloneReportsAPI.getCalls.mockResolvedValueOnce(payload);

    const wrapper = mountReport({ inboxId: 9 });
    await flushPromises();

    expect(StandaloneReportsAPI.getCalls).toHaveBeenCalledWith(
      expect.objectContaining({ inboxId: 9 })
    );
    expect(wrapper.text()).toContain('#42');
    expect(wrapper.text()).not.toContain('#777');
    const convLink = wrapper
      .findAll('a')
      .find(node => node.text().includes('#42'));
    expect(convLink.attributes('href')).toBe(
      '/app/accounts/43/conversations/42'
    );
    wrapper.unmount();
  });

  it('QA R2 #6: uses backend full-period calls_over_threshold_count (150, not capped 100) and labels preview vs period total', async () => {
    const rows = Array.from({ length: 100 }, (_, i) => ({
      id: `call-${i}`,
      started_at: '2026-03-29T10:00:00Z',
      direction: 'inbound',
      answered: true,
      status: 'completed',
      duration_seconds: 45,
      phone_number: `+77010000${String(i).padStart(3, '0')}`,
    }));
    StandaloneReportsAPI.getCalls.mockResolvedValueOnce({
      data: {
        payload: {
          summary: {
            logical_call_count: 150,
            answered_count: 150,
            unanswered_count: 0,
            answer_rate_percent: 100,
            average_answered_duration_seconds: 45,
            calls_over_threshold_count: 150,
            call_duration_threshold_seconds: 30,
          },
          daily: [],
          rows,
          coverage: { complete: true, sampled_calls: 150 },
          diagnostics: {
            summary: {
              logical_call_count: 150,
              answered_count: 150,
              calls_over_threshold_count: 150,
              call_duration_threshold_seconds: 30,
            },
            hourly_profile: [],
            call_log: rows,
          },
        },
        meta: { timezone: 'Asia/Almaty' },
      },
    });

    const wrapper = mountReport();
    await flushPromises();

    const funnel = wrapper.get('[data-test-id="calls-funnel-chart"]');
    const vals = funnel
      .findAll('[data-test-id="ds-funnel-count"]')
      .map(n => n.text().trim());
    expect(vals).toEqual(['150', '150', '150']);
    expect(
      wrapper.get('[data-test-id="calls-log-preview-note"]').text()
    ).toContain('100');
    expect(
      wrapper.get('[data-test-id="calls-log-preview-note"]').text()
    ).toContain('150');
    expect(wrapper.get('[data-test-id="ds-table-footer"]').text()).toContain(
      'Итого за период'
    );
    wrapper.unmount();
  });

  it('QA R3 #11: honors diagnostics.truncated in coverage warning and preserves complete report.summary totals', async () => {
    StandaloneReportsAPI.getCalls.mockResolvedValue({
      data: {
        payload: {
          summary: {
            logical_call_count: 2,
            answered_count: 1,
            missed_count: 1,
            calls_over_threshold_count: 1,
            answer_rate_percent: 50,
            call_duration_threshold_seconds: 30,
          },
          coverage: { complete: true },
          daily: [{ date: '2026-10-01', total: 2, answered: 1, missed: 1 }],
          rows: [],
          diagnostics: {
            truncated: true,
            summary: {
              logical_call_count: 0,
              answered_count: 0,
              calls_over_threshold_count: 0,
              truncated: true,
            },
            hourly_profile: [],
            call_log: [],
          },
          meta: { timezone: 'Asia/Almaty' },
        },
      },
    });

    const wrapper = mountReport();
    await flushPromises();

    const funnelVals = wrapper
      .get('[data-test-id="calls-funnel-chart"]')
      .findAll('[data-test-id="ds-funnel-count"]')
      .map(n => n.text().trim());
    expect(funnelVals).toEqual(['2', '1', '1']);
    expect(wrapper.text()).toContain('выборк');
    wrapper.unmount();
  });
});

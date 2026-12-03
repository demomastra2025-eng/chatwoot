import { flushPromises, mount } from '@vue/test-utils';
import { ref } from 'vue';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import AutodialerAttemptsPanel from './AutodialerAttemptsPanel.vue';
import { ATTEMPT_REASONS, formatAlmatyDateTime } from './constants';

const getStatsMock = vi.hoisted(() => vi.fn());
const getAttemptsMock = vi.hoisted(() => vi.fn());
const localeRef = ref('ru');

const knownReasonKeys = new Set(
  ATTEMPT_REASONS.map(
    reason =>
      `TELEPHONY_SETTINGS.AUTODIALER.ATTEMPT_REASON.${reason.toUpperCase()}`
  )
);

vi.mock('vue-i18n', () => ({
  useI18n: () => ({
    t: (key, params) => (params ? `${key}:${JSON.stringify(params)}` : key),
    te: key => knownReasonKeys.has(key),
    locale: localeRef,
  }),
}));

vi.mock('dashboard/api/telephony/autodialer', () => ({
  default: {
    getStats: getStatsMock,
    getAttempts: getAttemptsMock,
  },
}));

const mountPanel = () =>
  mount(AutodialerAttemptsPanel, {
    global: {
      stubs: {
        Button: {
          props: ['label', 'disabled', 'isLoading'],
          emits: ['click'],
          template:
            '<button type="button" :disabled="disabled" @click="$emit(\'click\')">{{ label }}</button>',
        },
      },
    },
  });

describe('AutodialerAttemptsPanel', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    localeRef.value = 'ru';
    getStatsMock.mockResolvedValue({
      total: 12,
      by_status: {
        confirmed: 5,
        reschedule_requested: 2,
        busy: 1,
        no_answer: 3,
        skipped_quiet_hours: 1,
      },
    });
    getAttemptsMock.mockResolvedValue({
      payload: [
        {
          id: 501,
          appointment_id: 9001,
          contact_id: 301,
          attempt_number: 1,
          status: 'confirmed',
          language: 'ru',
          dtmf_digit: '1',
          scheduled_at: '2026-12-01T06:00:00Z',
          completed_at: '2026-12-01T06:01:00Z',
        },
      ],
      meta: { next_before_id: 500 },
    });
  });

  it('loads stats and attempts on mount and renders KPI totals and period aria-pressed', async () => {
    const wrapper = mountPanel();
    await flushPromises();

    expect(getStatsMock).toHaveBeenCalledWith(
      { days: 7 },
      expect.objectContaining({ signal: expect.any(AbortSignal) })
    );
    expect(getAttemptsMock).toHaveBeenCalledWith(
      {
        days: 7,
        limit: 25,
        status: '',
      },
      expect.objectContaining({ signal: expect.any(AbortSignal) })
    );

    expect(
      wrapper
        .find('[data-testid="autodialer-period-7"]')
        .attributes('aria-pressed')
    ).toBe('true');
    expect(
      wrapper
        .find('[data-testid="autodialer-period-14"]')
        .attributes('aria-pressed')
    ).toBe('false');
    expect(
      wrapper
        .find('[data-testid="autodialer-period-30"]')
        .attributes('aria-pressed')
    ).toBe('false');

    expect(
      wrapper.find('[data-testid="autodialer-kpi-total"]').text()
    ).toContain('12');
    expect(
      wrapper.find('[data-testid="autodialer-kpi-confirmed"]').text()
    ).toContain('5');
    expect(
      wrapper.find('[data-testid="autodialer-kpi-reschedule_requested"]').text()
    ).toContain('2');
    expect(
      wrapper.find('[data-testid="autodialer-kpi-busy_no_answer"]').text()
    ).toContain('4');
    expect(
      wrapper.find('[data-testid="autodialer-kpi-skipped_quiet_hours"]').text()
    ).toContain('1');
    expect(
      wrapper.findAll('[data-testid="autodialer-attempt-row"]')
    ).toHaveLength(1);
  });

  it('filters attempts by status and supports cursor load more', async () => {
    const wrapper = mountPanel();
    await flushPromises();

    getAttemptsMock.mockResolvedValueOnce({
      payload: [
        {
          id: 499,
          appointment_id: 9000,
          contact_id: 300,
          attempt_number: 2,
          status: 'busy',
          language: 'kk',
          scheduled_at: '2026-12-01T05:00:00Z',
        },
      ],
      meta: { next_before_id: null },
    });

    await wrapper
      .find('[data-testid="autodialer-attempts-load-more"]')
      .trigger('click');
    await flushPromises();

    expect(getAttemptsMock).toHaveBeenLastCalledWith(
      {
        days: 7,
        limit: 25,
        status: '',
        beforeId: 500,
      },
      expect.objectContaining({ signal: expect.any(AbortSignal) })
    );
    expect(
      wrapper.findAll('[data-testid="autodialer-attempt-row"]')
    ).toHaveLength(2);
    expect(
      wrapper.find('[data-testid="autodialer-attempts-load-more"]').exists()
    ).toBe(false);

    getAttemptsMock.mockResolvedValueOnce({
      payload: [],
      meta: { next_before_id: null },
    });
    await wrapper
      .find('[data-testid="autodialer-status-filter"]')
      .setValue('confirmed');
    await flushPromises();

    expect(getAttemptsMock).toHaveBeenLastCalledWith(
      {
        days: 7,
        limit: 25,
        status: 'confirmed',
      },
      expect.objectContaining({ signal: expect.any(AbortSignal) })
    );
    expect(
      wrapper.find('[data-testid="autodialer-attempts-empty"]').exists()
    ).toBe(true);
  });

  it('reloads stats and attempts when switching period to 30 days', async () => {
    const wrapper = mountPanel();
    await flushPromises();

    await wrapper.find('[data-testid="autodialer-period-30"]').trigger('click');
    await flushPromises();

    expect(getStatsMock).toHaveBeenLastCalledWith(
      { days: 30 },
      expect.objectContaining({ signal: expect.any(AbortSignal) })
    );
    expect(getAttemptsMock).toHaveBeenLastCalledWith(
      {
        days: 30,
        limit: 25,
        status: '',
      },
      expect.objectContaining({ signal: expect.any(AbortSignal) })
    );
    expect(
      wrapper
        .find('[data-testid="autodialer-period-30"]')
        .attributes('aria-pressed')
    ).toBe('true');
    expect(
      wrapper
        .find('[data-testid="autodialer-period-7"]')
        .attributes('aria-pressed')
    ).toBe('false');
  });

  it('ignores stale out-of-order responses when switching period rapidly', async () => {
    const wrapper = mountPanel();
    await flushPromises();

    let resolve30Stats;
    let resolve30Attempts;
    let signal30;

    getStatsMock.mockImplementationOnce(
      (_params, { signal } = {}) =>
        new Promise(resolve => {
          signal30 = signal;
          resolve30Stats = resolve;
        })
    );
    getAttemptsMock.mockImplementationOnce(
      () =>
        new Promise(resolve => {
          resolve30Attempts = resolve;
        })
    );

    await wrapper.find('[data-testid="autodialer-period-30"]').trigger('click');

    getStatsMock.mockResolvedValueOnce({
      total: 3,
      by_status: { confirmed: 3 },
    });
    getAttemptsMock.mockResolvedValueOnce({
      payload: [
        {
          id: 701,
          appointment_id: 9701,
          attempt_number: 1,
          status: 'confirmed',
          language: 'ru',
          scheduled_at: '2026-12-01T07:00:00Z',
        },
      ],
      meta: { next_before_id: null },
    });

    await wrapper.find('[data-testid="autodialer-period-7"]').trigger('click');
    await flushPromises();

    expect(signal30.aborted).toBe(true);
    expect(
      wrapper.find('[data-testid="autodialer-kpi-total"]').text()
    ).toContain('3');
    expect(
      wrapper.find('[data-testid="autodialer-attempt-row"]').text()
    ).toContain('#701');

    resolve30Stats({ total: 99, by_status: { confirmed: 99 } });
    resolve30Attempts({
      payload: [
        {
          id: 999,
          appointment_id: 9999,
          attempt_number: 1,
          status: 'busy',
          language: 'kk',
          scheduled_at: '2026-11-10T07:00:00Z',
        },
      ],
      meta: { next_before_id: 998 },
    });
    await flushPromises();

    expect(
      wrapper.find('[data-testid="autodialer-kpi-total"]').text()
    ).toContain('3');
    expect(
      wrapper.findAll('[data-testid="autodialer-attempt-row"]')
    ).toHaveLength(1);
    expect(
      wrapper.find('[data-testid="autodialer-attempt-row"]').text()
    ).toContain('#701');
  });

  it('ignores stale loadMore response after status filter changes', async () => {
    const wrapper = mountPanel();
    await flushPromises();

    let resolveLoadMore;
    let loadMoreSignal;
    getAttemptsMock.mockImplementationOnce(
      (_params, { signal } = {}) =>
        new Promise(resolve => {
          loadMoreSignal = signal;
          resolveLoadMore = resolve;
        })
    );

    await wrapper
      .find('[data-testid="autodialer-attempts-load-more"]')
      .trigger('click');

    getAttemptsMock.mockResolvedValueOnce({
      payload: [
        {
          id: 801,
          appointment_id: 9801,
          attempt_number: 1,
          status: 'busy',
          language: 'ru',
          scheduled_at: '2026-12-01T08:00:00Z',
        },
      ],
      meta: { next_before_id: null },
    });

    await wrapper
      .find('[data-testid="autodialer-status-filter"]')
      .setValue('busy');
    await flushPromises();

    expect(loadMoreSignal.aborted).toBe(true);

    resolveLoadMore({
      payload: [
        {
          id: 499,
          appointment_id: 9499,
          attempt_number: 2,
          status: 'confirmed',
          language: 'ru',
          scheduled_at: '2026-12-01T04:00:00Z',
        },
      ],
      meta: { next_before_id: 498 },
    });
    await flushPromises();

    const rows = wrapper.findAll('[data-testid="autodialer-attempt-row"]');
    expect(rows).toHaveLength(1);
    expect(rows[0].text()).toContain('#801');
    expect(
      wrapper.find('[data-testid="autodialer-attempts-load-more"]').exists()
    ).toBe(false);
  });

  it('translates known attempt reasons, falls back to raw string for unknown reasons, and formats timestamps using active locale', async () => {
    localeRef.value = 'en';
    getAttemptsMock.mockResolvedValueOnce({
      payload: [
        {
          id: 601,
          appointment_id: 9601,
          attempt_number: 1,
          status: 'skipped_quiet_hours',
          reason: 'outside_calling_hours',
          language: 'ru',
          scheduled_at: '2026-12-01T06:00:00Z',
        },
        {
          id: 602,
          appointment_id: 9602,
          attempt_number: 1,
          status: 'cancelled',
          reason: 'custom_unmapped_reason',
          language: 'kk',
          scheduled_at: '2026-12-01T06:00:00Z',
        },
      ],
      meta: { next_before_id: null },
    });

    const wrapper = mountPanel();
    await flushPromises();

    const rows = wrapper.findAll('[data-testid="autodialer-attempt-row"]');
    expect(rows[0].text()).toContain(
      'TELEPHONY_SETTINGS.AUTODIALER.ATTEMPT_REASON.OUTSIDE_CALLING_HOURS'
    );
    expect(rows[1].text()).toContain('custom_unmapped_reason');
    expect(rows[0].text()).toContain(
      formatAlmatyDateTime('2026-12-01T06:00:00Z', 'en')
    );
    expect(formatAlmatyDateTime('2026-12-01T06:00:00Z', 'en')).not.toBe(
      formatAlmatyDateTime('2026-12-01T06:00:00Z', 'ru')
    );
  });
});

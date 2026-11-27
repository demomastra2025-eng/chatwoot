import { mount, flushPromises } from '@vue/test-utils';
import { vi, describe, it, expect, afterEach } from 'vitest';
import AgentReadiness from './AgentReadiness.vue';
import AgentMessageFeedback from './AgentMessageFeedback.vue';

vi.mock('vue-router', () => ({
  useRoute: () => ({ params: { accountId: 1 } }),
}));
const i18nState = { locale: 'en' };
vi.mock('vue-i18n', () => ({
  useI18n: () => ({
    t: (key, params) => (params ? `${key}:${JSON.stringify(params)}` : key),
    locale: i18nState.locale,
  }),
}));
const state = {
  percentage: 0,
  accuracy: 84,
  evaluated: 49,
  stage_clean: 0,
  open_critical: 0,
  can_advance: false,
  counters: {},
  pause: {},
};
const mounted = [];
const render = (Component, props) => {
  const wrapper = mount(Component, {
    props,
    global: { directives: { tooltip: () => {} } },
  });
  mounted.push(wrapper);
  return wrapper;
};
afterEach(() => {
  mounted.splice(0).forEach(wrapper => wrapper.unmount());
  i18nState.locale = 'en';
  vi.restoreAllMocks();
});

describe('Agent readiness', () => {
  it('requires the review basis and submits it with the administrator decision', async () => {
    const reviewState = {
      ...state,
      critical_reviews: [[3, '2026-11-11T00:00:00Z']],
    };
    window.axios = {
      get: vi.fn().mockResolvedValue({ data: reviewState }),
      post: vi.fn().mockResolvedValue({ data: state }),
    };
    const wrapper = render(AgentReadiness, {
      assistantId: 2,
      canAdvance: true,
    });
    await flushPromises();
    const button = wrapper
      .findAll('button')
      .find(item => item.text().includes('REVIEWED'));
    expect(button.attributes('disabled')).toBeDefined();
    await wrapper
      .find('input')
      .setValue('Checked the source and corrected the price');
    await button.trigger('click');
    await flushPromises();
    expect(window.axios.post).toHaveBeenCalledWith(
      '/api/v1/accounts/1/captain/rollout/resolve',
      {
        assistant_id: 2,
        evidence_id: 3,
        reason: 'Checked the source and corrected the price',
      }
    );
  });

  it('displays aggregated errors once and preserves the separate critical counter', async () => {
    window.axios = {
      get: vi.fn().mockResolvedValue({
        data: { ...state, counters: { error: 2, discrepancy: 1, critical: 1 } },
      }),
    };
    const wrapper = render(AgentReadiness, { assistantId: 2 });
    await flushPromises();
    const groups = wrapper.findAllComponents({ name: 'DsStatGroup' });
    expect(groups[1].props('items')).toEqual(
      expect.arrayContaining([
        expect.objectContaining({ key: 'error', value: 2 }),
        expect.objectContaining({ key: 'critical', value: 1 }),
      ])
    );
  });

  it('keeps launch locked for preliminary scores while letting ordinary staff pause', async () => {
    window.axios = {
      get: vi.fn().mockResolvedValue({ data: state }),
      post: vi.fn().mockResolvedValue({ data: state }),
    };
    const wrapper = render(AgentReadiness, { assistantId: 2 });
    await flushPromises();
    expect(wrapper.text()).not.toContain('CAPTAIN.READINESS.ADVANCE');
    await wrapper.find('button').trigger('click');
    await flushPromises();
    expect(window.axios.post).toHaveBeenCalledWith(
      '/api/v1/accounts/1/captain/rollout/pause',
      { assistant_id: 2 }
    );
  });

  it('prevents a double pause while saving and shows errors for retry', async () => {
    let reject;
    window.axios = {
      get: vi.fn().mockResolvedValue({ data: state }),
      post: vi.fn().mockImplementation(
        () =>
          new Promise((resolve, rejectFn) => {
            reject = rejectFn;
          })
      ),
    };
    const wrapper = render(AgentReadiness, {
      assistantId: 2,
      canAdvance: true,
    });
    await flushPromises();
    const buttons = wrapper.findAll('button');
    expect(buttons[0].attributes('disabled')).toBeDefined();
    await buttons[1].trigger('click');
    await buttons[1].trigger('click');
    expect(window.axios.post).toHaveBeenCalledTimes(1);
    reject(new Error('offline'));
    await flushPromises();
    expect(wrapper.text()).toContain('CAPTAIN.READINESS.FAILED');
  });

  it('displays fair verifiable accuracy base and separate uncertain excluded pill', async () => {
    window.axios = {
      get: vi.fn().mockResolvedValue({
        data: {
          ...state,
          accuracy: 88,
          evaluated: 90,
          shadow_accuracy: 0.8889,
          shadow_accuracy_percent: 88.89,
          verifiable_count: 90,
          equivalent_count: 80,
          discrepancy_count: 10,
          uncertain_count: 42,
          counters: { shadow: 132, uncertain: 42, error: 10, critical: 0 },
        },
      }),
    };
    const wrapper = render(AgentReadiness, { assistantId: 2 });
    await flushPromises();

    const groups = wrapper.findAllComponents({ name: 'DsStatGroup' });
    expect(groups[0].props('items')[0]).toMatchObject({
      value: '88.89%',
      note: undefined,
    });
    const meter = wrapper.find('[role="meter"]');
    expect(meter.exists()).toBe(true);
    expect(meter.attributes('aria-valuenow')).toBe('88.89');
    expect(meter.attributes('aria-valuetext')).toBe('88.89%');
    expect(
      wrapper.find('[data-testid="readiness-verifiable-base"]').text()
    ).toContain(
      'CAPTAIN.READINESS.VERIFIABLE_BASE:{"equivalent":80,"verifiable":90}'
    );
    const baseCopy =
      'CAPTAIN.READINESS.VERIFIABLE_BASE:{"equivalent":80,"verifiable":90}';
    expect(wrapper.text().split(baseCopy).length - 1).toBe(1);
    expect(
      wrapper.find('[data-testid="readiness-uncertain-pill"]').text()
    ).toContain('CAPTAIN.READINESS.UNCERTAIN_EXCLUDED:{"count":42}');
  });

  it('shows dash and omits meter when zero verifiable runs exist even if dialog readiness has clean conversations', async () => {
    window.axios = {
      get: vi.fn().mockResolvedValue({
        data: {
          ...state,
          accuracy: 100,
          evaluated: 1,
          shadow_accuracy: null,
          shadow_accuracy_percent: null,
          verifiable_count: 0,
          equivalent_count: 0,
          discrepancy_count: 0,
          uncertain_count: 8,
          counters: { shadow: 8, uncertain: 8 },
        },
      }),
    };
    const wrapper = render(AgentReadiness, { assistantId: 2 });
    await flushPromises();

    const groups = wrapper.findAllComponents({ name: 'DsStatGroup' });
    expect(groups[0].props('items')[0]).toMatchObject({
      value: '—',
      note: 'CAPTAIN.READINESS.NO_VERIFIABLE',
    });
    expect(wrapper.find('[role="meter"]').exists()).toBe(false);
    expect(
      wrapper.find('[data-testid="readiness-verifiable-base"]').exists()
    ).toBe(false);
    expect(
      wrapper.find('[data-testid="readiness-uncertain-pill"]').text()
    ).toContain('CAPTAIN.READINESS.UNCERTAIN_EXCLUDED:{"count":8}');
  });

  it('shows fractional verifiable accuracy (33.33% / 33,33%) for 1/3 even when old dialog metric is 0%', async () => {
    i18nState.locale = 'ru';
    window.axios = {
      get: vi.fn().mockResolvedValue({
        data: {
          ...state,
          accuracy: 0,
          evaluated: 1,
          shadow_accuracy: 0.3333,
          shadow_accuracy_percent: 33.33,
          verifiable_count: 3,
          equivalent_count: 1,
          discrepancy_count: 2,
          uncertain_count: 0,
          counters: { shadow: 3, uncertain: 0 },
        },
      }),
    };
    const wrapper = render(AgentReadiness, { assistantId: 2 });
    await flushPromises();

    const groups = wrapper.findAllComponents({ name: 'DsStatGroup' });
    expect(groups[0].props('items')[0]).toMatchObject({
      value: '33,33%',
      note: undefined,
    });
    const meter = wrapper.find('[role="meter"]');
    expect(meter.exists()).toBe(true);
    expect(meter.attributes('aria-valuenow')).toBe('33.33');
    expect(meter.attributes('aria-valuetext')).toBe('33,33%');
  });

  it('formats Kazakh (kk / kk-KZ) fractional accuracy with comma decimal separator and matching meter aria-valuetext', async () => {
    i18nState.locale = 'kk';
    window.axios = {
      get: vi.fn().mockResolvedValue({
        data: {
          ...state,
          accuracy: 0,
          evaluated: 1,
          shadow_accuracy: 0.3333,
          shadow_accuracy_percent: 33.33,
          verifiable_count: 3,
          equivalent_count: 1,
          discrepancy_count: 2,
          uncertain_count: 0,
          counters: { shadow: 3, uncertain: 0 },
        },
      }),
    };
    const wrapper = render(AgentReadiness, { assistantId: 2 });
    await flushPromises();

    const groups = wrapper.findAllComponents({ name: 'DsStatGroup' });
    expect(groups[0].props('items')[0]).toMatchObject({
      value: '33,33%',
      note: undefined,
    });
    const meter = wrapper.find('[role="meter"]');
    expect(meter.attributes('aria-valuenow')).toBe('33.33');
    expect(meter.attributes('aria-valuetext')).toBe('33,33%');
  });
});

describe('Staff-only message feedback', () => {
  it('sends a critical classification in one click without requiring a correction', async () => {
    window.axios = { post: vi.fn().mockResolvedValue({ data: state }) };
    const wrapper = render(AgentMessageFeedback, {
      assistantId: 2,
      messageId: 3,
      conversationId: 4,
    });
    await wrapper.findAll('button')[1].trigger('click');
    const critical = wrapper
      .findAll('button')
      .find(button => button.text().includes('CATEGORIES.critical'));
    await critical.trigger('click');
    await flushPromises();
    expect(window.axios.post).toHaveBeenCalledWith(
      '/api/v1/accounts/1/captain/rollout/feedback',
      expect.objectContaining({
        kind: 'critical',
        category: 'critical',
        correction: null,
      })
    );
    expect(wrapper.text()).toContain('CAPTAIN.READINESS.SAVED');
  });
});

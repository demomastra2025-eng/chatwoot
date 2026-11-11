import { mount, flushPromises } from '@vue/test-utils';
import { vi, describe, it, expect, afterEach } from 'vitest';
import AgentReadiness from './AgentReadiness.vue';
import AgentMessageFeedback from './AgentMessageFeedback.vue';

vi.mock('vue-router', () => ({
  useRoute: () => ({ params: { accountId: 1 } }),
}));
vi.mock('vue-i18n', () => ({ useI18n: () => ({ t: key => key }) }));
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

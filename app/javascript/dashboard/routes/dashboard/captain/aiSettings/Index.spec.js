/* eslint-disable vue/one-component-per-file */
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { defineComponent, h } from 'vue';
import { flushPromises, mount } from '@vue/test-utils';

const testState = vi.hoisted(() => ({
  fetch: vi.fn(),
  save: vi.fn(),
  useAlert: vi.fn(),
  uiFlags: { fetchError: false, isFetching: false, isSaving: false },
  route: { params: { accountId: '1' }, hash: '' },
  leaveGuard: null,
  updateGuard: null,
  showPaywall: false,
}));

vi.mock('vue-i18n', () => ({
  useI18n: () => ({ t: key => key, te: () => true }),
}));

vi.mock('vue-router', () => ({
  useRoute: () => testState.route,
  onBeforeRouteLeave: vi.fn(guard => {
    testState.leaveGuard = guard;
  }),
  onBeforeRouteUpdate: vi.fn(guard => {
    testState.updateGuard = guard;
  }),
}));

vi.mock('dashboard/composables', () => ({
  useAlert: (...args) => testState.useAlert(...args),
}));

vi.mock('dashboard/composables/usePolicy', () => ({
  usePolicy: () => ({
    checkPermissions: () => true,
    shouldShowPaywall: () => testState.showPaywall,
  }),
}));

vi.mock('dashboard/composables/useAccount', () => ({
  useAccount: () => ({
    currentAccount: { value: { settings: { workspace_working_hours: [] } } },
  }),
}));

vi.mock('dashboard/store/captain/aiSettings', () => ({
  useCaptainAiSettingsStore: () => ({
    uiFlags: testState.uiFlags,
    fetch: (...args) => testState.fetch(...args),
    save: (...args) => testState.save(...args),
  }),
}));

vi.mock('dashboard/components-next/captain/pageComponents/Paywall.vue', () => ({
  default: defineComponent({
    name: 'CaptainPaywall',
    setup: () => () => h('div', { 'data-testid': 'paywall' }),
  }),
}));

vi.mock('dashboard/components-next/captain/PageLayout.vue', () => ({
  default: defineComponent({
    name: 'PageLayout',
    props: {
      buttonLabel: { type: String, default: '' },
      buttonDisabled: Boolean,
      isFetching: Boolean,
    },
    emits: ['click'],
    setup(props, { slots, emit }) {
      return () =>
        h('div', [
          h(
            'button',
            {
              'data-testid': 'ai-settings-save',
              disabled: props.buttonDisabled,
              onClick: () => emit('click'),
            },
            props.buttonLabel
          ),
          props.isFetching
            ? h('div', { 'data-testid': 'ai-settings-loading' })
            : slots.body?.(),
        ]);
    },
  }),
}));

const { default: AiSettingsPage } = await import('./Index.vue');

const settingsPayload = () => ({
  understanding: {
    voice_messages: true,
    images: true,
    documents: true,
    web_search: false,
    web_page_reading: false,
  },
  handoff: {
    handoff_reasons: [
      {
        id: 'customer_requested_human',
        label: 'Клиент попросил сотрудника',
        enabled: true,
        builtin: true,
      },
      { id: 'other', label: 'Другое', enabled: true, builtin: true },
    ],
    completion_reasons: [
      {
        id: 'goal_achieved',
        label: 'Цель достигнута',
        enabled: true,
        builtin: true,
      },
      { id: 'other', label: 'Другое', enabled: true, builtin: true },
    ],
    handoff_message: { enabled: true, mode: 'fixed', text: 'Передаю' },
    resolution_message: { enabled: false, mode: 'generated', text: '' },
    auto_completion_enabled: true,
    auto_reply_on_last_incoming: false,
  },
  faq: { generate_from_resolved: false },
  conversation: { message_collapse_window_seconds: 15 },
  safety: {
    moderation_enabled: true,
    prompt_injection_action: 'block',
    sensitive_info_action: 'block',
    custom_rules: [
      {
        id: 'rule-in',
        name: 'Договор',
        direction: 'inbound',
        instruction: 'Если клиент просит изменить договор.',
        action: 'handoff',
        enabled: true,
        message: '',
      },
      {
        id: 'rule-out',
        name: 'Гарантии',
        direction: 'outbound',
        instruction: 'Если ответ обещает гарантию.',
        action: 'rewrite_once',
        enabled: true,
        message: '',
      },
    ],
  },
  availability: { web_access_configured: true },
});

const mountPage = async (payload = settingsPayload(), options = {}) => {
  testState.fetch.mockResolvedValue(payload);
  const wrapper = mount(AiSettingsPage, options);
  await flushPromises();
  return wrapper;
};

const saveButton = wrapper => wrapper.get('[data-testid="ai-settings-save"]');
const clickSave = async wrapper => {
  await saveButton(wrapper).trigger('click');
  await flushPromises();
};

describe('Captain AI autopilot settings', () => {
  beforeEach(() => {
    testState.fetch.mockReset();
    testState.save.mockReset();
    testState.useAlert.mockReset();
    testState.uiFlags.fetchError = false;
    testState.showPaywall = false;
  });

  afterEach(() => vi.restoreAllMocks());

  it('shows only auto reply and the schedule, keeping technical settings hidden', async () => {
    const wrapper = await mountPage();
    expect(wrapper.findAll('[role="switch"]')).toHaveLength(1);
    expect(wrapper.findAll('select')).toHaveLength(1);
    expect(wrapper.findAll('textarea, input[type="number"]')).toHaveLength(0);
    expect(wrapper.find('#safety').exists()).toBe(false);
    expect(wrapper.findAll('option[disabled]')).toHaveLength(2);
    expect(saveButton(wrapper).attributes('disabled')).toBeDefined();
  });

  it('saves only routing despite invalid historical hidden settings', async () => {
    const payload = settingsPayload();
    payload.handoff.handoff_message.text = '';
    testState.save.mockResolvedValue({
      ok: true,
      settings: {
        ...payload,
        routing: { ai_enabled: false, auto_reply_mode: 'always' },
      },
    });
    const wrapper = await mountPage(payload);
    await wrapper.get('[role="switch"]').trigger('click');
    expect(wrapper.find('select').exists()).toBe(false);
    await clickSave(wrapper);
    expect(testState.save).toHaveBeenCalledWith({
      routing: { ai_enabled: false, auto_reply_mode: 'always' },
    });
    expect(saveButton(wrapper).attributes('disabled')).toBeDefined();
  });

  it('keeps auto reply off when opening an account with auto reply disabled', async () => {
    const wrapper = await mountPage({
      ...settingsPayload(),
      routing: { ai_enabled: false, auto_reply_mode: 'always' },
    });
    expect(wrapper.get('[role="switch"]').attributes('aria-checked')).toBe(
      'false'
    );
    expect(wrapper.find('select').exists()).toBe(false);
    expect(testState.save).not.toHaveBeenCalled();
  });

  it('prevents duplicate saves and shows API errors without losing changes', async () => {
    let finish;
    testState.save.mockImplementation(
      () =>
        new Promise(resolve => {
          finish = resolve;
        })
    );
    const wrapper = await mountPage();
    await wrapper.get('[role="switch"]').trigger('click');
    await saveButton(wrapper).trigger('click');
    await saveButton(wrapper).trigger('click');
    expect(testState.save).toHaveBeenCalledTimes(1);
    finish({
      ok: false,
      errors: [
        {
          field: 'routing.auto_reply_mode',
          message: 'Configure working hours',
        },
      ],
    });
    await flushPromises();
    expect(wrapper.get('[data-testid="ai-settings-errors"]').text()).toContain(
      'Configure working hours'
    );
    expect(saveButton(wrapper).attributes('disabled')).toBeUndefined();
  });

  it('asks before leaving with unsaved changes', async () => {
    const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false);
    const wrapper = await mountPage();
    expect(testState.leaveGuard()).toBe(true);
    await wrapper.get('[role="switch"]').trigger('click');
    expect(testState.leaveGuard()).toBe(false);
    expect(confirm).toHaveBeenCalled();
  });

  it('offers retry after fetch failure', async () => {
    testState.uiFlags.fetchError = true;
    const wrapper = await mountPage(null);
    testState.fetch.mockResolvedValue(settingsPayload());
    await wrapper
      .get('[data-testid="ai-settings-load-error"] button')
      .trigger('click');
    await flushPromises();
    expect(testState.fetch).toHaveBeenLastCalledWith({ force: true });
    expect(wrapper.find('[role="switch"]').exists()).toBe(true);
  });

  it('does not load behind the paywall', async () => {
    testState.showPaywall = true;
    await mountPage();
    expect(testState.fetch).not.toHaveBeenCalled();
  });
});

import { flushPromises, mount } from '@vue/test-utils';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import AutodialerSection from './AutodialerSection.vue';

const alertMock = vi.hoisted(() => vi.fn());
const getSettingsMock = vi.hoisted(() => vi.fn());
const updateSettingsMock = vi.hoisted(() => vi.fn());
const refreshClipMock = vi.hoisted(() => vi.fn());
const getStatsMock = vi.hoisted(() => vi.fn());
const getAttemptsMock = vi.hoisted(() => vi.fn());

vi.mock('vue-i18n', () => ({
  useI18n: () => ({
    t: (key, params) => (params ? `${key}:${JSON.stringify(params)}` : key),
  }),
}));

vi.mock('dashboard/composables', () => ({
  useAlert: alertMock,
}));

vi.mock('dashboard/api/telephony/autodialer', () => ({
  default: {
    getSettings: getSettingsMock,
    updateSettings: updateSettingsMock,
    refreshClip: refreshClipMock,
    fetchClipBlob: vi.fn(),
    getStats: getStatsMock,
    getAttempts: getAttemptsMock,
  },
}));

const baseSettings = () => ({
  enabled: false,
  lead_minutes: 120,
  retry_delay_minutes: 15,
  max_attempts: 2,
  concurrency_limit: 1,
  amd_enabled: false,
  allowlisted_numbers: ['+77001112233'],
  quiet_hours: {
    days: [1, 2, 3, 4, 5],
    starts_at: '09:00',
    ends_at: '20:00',
    timezone: 'Asia/Almaty',
  },
  voice_id_ru: 'voice_ru_1',
  voice_id_kk: null,
  script_template_ru: 'Напоминаем о визите через два часа.',
  script_template_kk: null,
  ari_configured: true,
  clips: {
    ru: { status: 'missing' },
    kk: { status: 'unconfigured' },
  },
});

const mountSection = () =>
  mount(AutodialerSection, {
    global: {
      stubs: {
        Button: {
          props: ['label', 'type', 'disabled', 'isLoading'],
          emits: ['click'],
          template:
            '<button :type="type || \'button\'" :disabled="disabled" @click="$emit(\'click\')">{{ label }}</button>',
        },
        Switch: {
          props: ['modelValue', 'disabled'],
          emits: ['update:modelValue'],
          template:
            '<input type="checkbox" :checked="modelValue" :disabled="disabled" @change="$emit(\'update:modelValue\', $event.target.checked)" />',
        },
      },
    },
  });

describe('AutodialerSection', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    getSettingsMock.mockResolvedValue(baseSettings());
    updateSettingsMock.mockImplementation(patch =>
      Promise.resolve({ ...baseSettings(), ...patch })
    );
    getStatsMock.mockResolvedValue({ total: 0, by_status: {} });
    getAttemptsMock.mockResolvedValue({
      payload: [],
      meta: { next_before_id: null },
    });
  });

  it('loads settings and renders pilot read-only guardrails', async () => {
    const wrapper = mountSection();
    await flushPromises();

    expect(getSettingsMock).toHaveBeenCalledTimes(1);
    expect(
      wrapper.find('[data-testid="autodialer-enabled-badge"]').text()
    ).toContain('STATUS_OFF');
    expect(
      wrapper.find('[data-testid="autodialer-ari-status"]').text()
    ).toContain('ARI_CONFIGURED');
    expect(
      wrapper.find('[data-testid="autodialer-concurrency-status"]').text()
    ).toContain('"limit":1');
    expect(
      wrapper.find('[data-testid="autodialer-amd-status"]').text()
    ).toContain('AMD_OFF');
  });

  it('saves updated settings with full quiet_hours object via PATCH', async () => {
    const wrapper = mountSection();
    await flushPromises();

    await wrapper
      .find('[data-testid="autodialer-enabled-switch"]')
      .setValue(true);
    await wrapper.find('[data-testid="autodialer-day-5"]').trigger('click');
    await wrapper
      .find('[data-testid="autodialer-starts-at"]')
      .setValue('10:00');
    await wrapper.find('[data-testid="autodialer-ends-at"]').setValue('18:30');
    await wrapper.find('form').trigger('submit');
    await flushPromises();

    expect(updateSettingsMock).toHaveBeenCalledWith(
      expect.objectContaining({
        enabled: true,
        lead_minutes: 120,
        retry_delay_minutes: 15,
        max_attempts: 2,
        allowlisted_numbers: ['+77001112233'],
        quiet_hours: {
          days: [1, 2, 3, 4],
          starts_at: '10:00',
          ends_at: '18:30',
          timezone: 'Asia/Almaty',
        },
      })
    );
    expect(alertMock).toHaveBeenCalledWith(
      'TELEPHONY_SETTINGS.AUTODIALER.SAVE_SUCCESS'
    );
  });

  it('blocks save and shows validation errors for invalid schedule window', async () => {
    const wrapper = mountSection();
    await flushPromises();

    await wrapper.find('[data-testid="autodialer-lead-minutes"]').setValue('5');
    await wrapper
      .find('[data-testid="autodialer-starts-at"]')
      .setValue('19:00');
    await wrapper.find('[data-testid="autodialer-ends-at"]').setValue('18:00');
    await wrapper.find('form').trigger('submit');
    await flushPromises();

    expect(updateSettingsMock).not.toHaveBeenCalled();
    expect(
      wrapper.find('[data-testid="autodialer-lead-minutes-error"]').exists()
    ).toBe(true);
    expect(wrapper.find('[data-testid="autodialer-time-error"]').exists()).toBe(
      true
    );
  });

  it('refreshes RU clip and updates status to ready', async () => {
    refreshClipMock.mockResolvedValue({
      language: 'ru',
      cache_key: 'cache1',
      sha256: 'feedface1234',
      duration_ms: 10500,
      sample_rate: 8000,
      channels: 1,
      bits_per_sample: 16,
    });

    const wrapper = mountSection();
    await flushPromises();

    await wrapper
      .find('[data-testid="autodialer-clip-refresh-ru"]')
      .trigger('click');
    await flushPromises();

    expect(updateSettingsMock).not.toHaveBeenCalled();
    expect(refreshClipMock).toHaveBeenCalledWith('ru');
    expect(
      wrapper.find('[data-testid="autodialer-clip-status-ru"]').text()
    ).toContain('STATUS.READY');
  });

  it('handles 503 SYNTHESIS_UNAVAILABLE on clip refresh cleanly', async () => {
    refreshClipMock.mockRejectedValue({
      response: {
        status: 503,
        data: {
          code: 'SYNTHESIS_UNAVAILABLE',
          error: 'ElevenLabs unavailable',
        },
      },
    });

    const wrapper = mountSection();
    await flushPromises();

    await wrapper
      .find('[data-testid="autodialer-clip-refresh-ru"]')
      .trigger('click');
    await flushPromises();

    expect(
      wrapper.find('[data-testid="autodialer-clip-error-ru"]').text()
    ).toContain('SYNTHESIS_UNAVAILABLE');
    expect(alertMock).toHaveBeenCalledWith(
      'TELEPHONY_SETTINGS.AUTODIALER.CLIPS.SYNTHESIS_UNAVAILABLE'
    );
  });

  it('renders feature disabled state on 403 response', async () => {
    getSettingsMock.mockRejectedValue({
      response: {
        status: 403,
        data: { code: 'FEATURE_DISABLED' },
      },
    });

    const wrapper = mountSection();
    await flushPromises();

    expect(
      wrapper.find('[data-testid="autodialer-load-error"]').text()
    ).toContain('FEATURE_DISABLED');
  });

  it('exposes ARIA attributes on enable switch and max attempts buttons', async () => {
    const wrapper = mountSection();
    await flushPromises();

    expect(
      wrapper
        .find('[data-testid="autodialer-enabled-switch"]')
        .attributes('aria-label')
    ).toBe('TELEPHONY_SETTINGS.AUTODIALER.ENABLE_LABEL');
    expect(
      wrapper
        .find('[data-testid="autodialer-max-attempts-1"]')
        .attributes('aria-pressed')
    ).toBe('false');
    expect(
      wrapper
        .find('[data-testid="autodialer-max-attempts-2"]')
        .attributes('aria-pressed')
    ).toBe('true');

    await wrapper
      .find('[data-testid="autodialer-max-attempts-1"]')
      .trigger('click');
    expect(
      wrapper
        .find('[data-testid="autodialer-max-attempts-1"]')
        .attributes('aria-pressed')
    ).toBe('true');
    expect(
      wrapper
        .find('[data-testid="autodialer-max-attempts-2"]')
        .attributes('aria-pressed')
    ).toBe('false');
  });

  it('disables Save and Reset while clip refresh is running and blocks clip refresh during save', async () => {
    let resolveRefresh;
    refreshClipMock.mockImplementationOnce(
      () =>
        new Promise(resolve => {
          resolveRefresh = resolve;
        })
    );

    const wrapper = mountSection();
    await flushPromises();

    // Make form dirty so Reset button is rendered
    await wrapper
      .find('[data-testid="autodialer-enabled-switch"]')
      .setValue(true);

    await wrapper
      .find('[data-testid="autodialer-clip-refresh-ru"]')
      .trigger('click');

    expect(
      wrapper
        .find('[data-testid="autodialer-save-button"]')
        .attributes('disabled')
    ).toBeDefined();
    expect(
      wrapper
        .find('[data-testid="autodialer-reset-button"]')
        .attributes('disabled')
    ).toBeDefined();

    await wrapper.find('form').trigger('submit');
    expect(updateSettingsMock).not.toHaveBeenCalled();

    resolveRefresh({
      language: 'ru',
      cache_key: 'cache1',
      sha256: 'feedface1234',
      duration_ms: 10500,
      sample_rate: 8000,
      channels: 1,
      bits_per_sample: 16,
    });
    await flushPromises();

    expect(
      wrapper
        .find('[data-testid="autodialer-save-button"]')
        .attributes('disabled')
    ).toBeUndefined();

    // Now start saving and verify clip refresh is ignored while isSaving is true
    let resolveSave;
    updateSettingsMock.mockImplementationOnce(
      () =>
        new Promise(resolve => {
          resolveSave = resolve;
        })
    );

    await wrapper.find('form').trigger('submit');
    await wrapper
      .find('[data-testid="autodialer-clip-refresh-ru"]')
      .trigger('click');

    expect(refreshClipMock).toHaveBeenCalledTimes(1);

    resolveSave({ ...baseSettings(), enabled: true });
    await flushPromises();
  });
});

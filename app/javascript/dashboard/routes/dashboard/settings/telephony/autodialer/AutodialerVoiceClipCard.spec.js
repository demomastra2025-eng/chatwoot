import { flushPromises, mount } from '@vue/test-utils';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import AutodialerVoiceClipCard from './AutodialerVoiceClipCard.vue';

const fetchClipBlobMock = vi.hoisted(() => vi.fn());

vi.mock('vue-i18n', () => ({
  useI18n: () => ({
    t: (key, params) => (params ? `${key}:${JSON.stringify(params)}` : key),
  }),
}));

vi.mock('dashboard/api/telephony/autodialer', () => ({
  default: {
    fetchClipBlob: fetchClipBlobMock,
  },
}));

const mountCard = (props = {}) =>
  mount(AutodialerVoiceClipCard, {
    props: {
      language: 'ru',
      voiceId: 'voice_ru_1',
      scriptTemplate: 'Напоминаем о визите через два часа.',
      clip: {
        status: 'ready',
        sha256: 'deadbeef12345678',
        duration_ms: 11200,
        sample_rate: 8000,
        channels: 1,
        bits_per_sample: 16,
      },
      ...props,
    },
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

describe('AutodialerVoiceClipCard', () => {
  const originalCreateObjectURL = URL.createObjectURL;
  const originalRevokeObjectURL = URL.revokeObjectURL;
  let createObjectURLSpy;
  let revokeObjectURLSpy;

  beforeEach(() => {
    vi.clearAllMocks();
    createObjectURLSpy = vi.fn(() => 'blob:https://onelink.test/clip-ru');
    revokeObjectURLSpy = vi.fn();
    URL.createObjectURL = createObjectURLSpy;
    URL.revokeObjectURL = revokeObjectURLSpy;
  });

  afterEach(() => {
    URL.createObjectURL = originalCreateObjectURL;
    URL.revokeObjectURL = originalRevokeObjectURL;
  });

  it('renders ready clip metadata and emits refresh', async () => {
    const wrapper = mountCard();

    expect(
      wrapper.find('[data-testid="autodialer-clip-status-ru"]').text()
    ).toContain('STATUS.READY');
    expect(
      wrapper.find('[data-testid="autodialer-clip-meta-ru"]').text()
    ).toContain('11.2');
    expect(
      wrapper.find('[data-testid="autodialer-clip-meta-ru"]').text()
    ).toContain('#deadbeef');

    await wrapper
      .find('[data-testid="autodialer-clip-refresh-ru"]')
      .trigger('click');
    expect(wrapper.emitted('refresh')).toEqual([['ru']]);
  });

  it('validates interpolation variables in static script', () => {
    const wrapper = mountCard({
      scriptTemplate: 'Здравствуйте, {{patient_name}}!',
    });

    expect(
      wrapper.find('[data-testid="autodialer-script-error-ru"]').text()
    ).toContain('SCRIPT_STATIC_ONLY');
    expect(
      wrapper
        .find('[data-testid="autodialer-clip-refresh-ru"]')
        .attributes('disabled')
    ).toBeDefined();
  });

  it('fetches authenticated Blob audio and revokes object URL on unmount', async () => {
    const wavBlob = new Blob(['RIFF'], { type: 'audio/wav' });
    fetchClipBlobMock.mockResolvedValue(wavBlob);

    const wrapper = mountCard();
    await wrapper
      .find('[data-testid="autodialer-clip-preview-ru"]')
      .trigger('click');
    await flushPromises();

    expect(fetchClipBlobMock).toHaveBeenCalledWith(
      'ru',
      expect.objectContaining({ signal: expect.any(AbortSignal) })
    );
    expect(createObjectURLSpy).toHaveBeenCalledWith(wavBlob);

    const audio = wrapper.find('[data-testid="autodialer-clip-audio-ru"]');
    expect(audio.exists()).toBe(true);
    expect(audio.attributes('src')).toBe('blob:https://onelink.test/clip-ru');

    wrapper.unmount();
    expect(revokeObjectURLSpy).toHaveBeenCalledWith(
      'blob:https://onelink.test/clip-ru'
    );
  });

  it('revokes object URL when clip hash changes after refresh', async () => {
    fetchClipBlobMock.mockResolvedValue(
      new Blob(['RIFF'], { type: 'audio/wav' })
    );
    const wrapper = mountCard();

    await wrapper
      .find('[data-testid="autodialer-clip-preview-ru"]')
      .trigger('click');
    await flushPromises();

    await wrapper.setProps({
      clip: {
        status: 'ready',
        sha256: 'newsha9999999999',
        duration_ms: 9000,
        sample_rate: 8000,
        channels: 1,
        bits_per_sample: 16,
      },
    });

    expect(revokeObjectURLSpy).toHaveBeenCalledWith(
      'blob:https://onelink.test/clip-ru'
    );
    expect(
      wrapper.find('[data-testid="autodialer-clip-audio-ru"]').exists()
    ).toBe(false);
  });

  it('displays 503 synthesis error banner when refreshError is passed', () => {
    const wrapper = mountCard({
      clip: { status: 'missing' },
      refreshError: 'SYNTHESIS_UNAVAILABLE',
    });

    expect(
      wrapper.find('[data-testid="autodialer-clip-error-ru"]').text()
    ).toBe('SYNTHESIS_UNAVAILABLE');
  });

  it('resets isLoadingPreview when props.clip changes during pending fetchClipBlob', async () => {
    let resolveFirst;
    let capturedSignal;
    fetchClipBlobMock.mockImplementationOnce(
      (_language, { signal } = {}) =>
        new Promise(resolve => {
          capturedSignal = signal;
          resolveFirst = resolve;
        })
    );

    const wrapper = mountCard();
    const previewBtn = wrapper.find(
      '[data-testid="autodialer-clip-preview-ru"]'
    );
    await previewBtn.trigger('click');

    expect(previewBtn.attributes('disabled')).toBeDefined();
    expect(capturedSignal.aborted).toBe(false);

    await wrapper.setProps({
      clip: {
        status: 'ready',
        sha256: 'updatedsha000001',
        duration_ms: 8500,
        sample_rate: 8000,
        channels: 1,
        bits_per_sample: 16,
      },
    });

    expect(capturedSignal.aborted).toBe(true);
    expect(previewBtn.attributes('disabled')).toBeUndefined();

    resolveFirst(new Blob(['RIFF-stale'], { type: 'audio/wav' }));
    await flushPromises();

    expect(createObjectURLSpy).not.toHaveBeenCalled();
    expect(
      wrapper.find('[data-testid="autodialer-clip-audio-ru"]').exists()
    ).toBe(false);
    expect(previewBtn.attributes('disabled')).toBeUndefined();

    const freshBlob = new Blob(['RIFF-fresh'], { type: 'audio/wav' });
    fetchClipBlobMock.mockResolvedValueOnce(freshBlob);
    await previewBtn.trigger('click');
    await flushPromises();

    expect(fetchClipBlobMock).toHaveBeenCalledTimes(2);
    expect(createObjectURLSpy).toHaveBeenCalledWith(freshBlob);
    expect(
      wrapper.find('[data-testid="autodialer-clip-audio-ru"]').exists()
    ).toBe(true);
  });
});

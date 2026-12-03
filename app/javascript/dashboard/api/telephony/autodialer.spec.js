import { beforeEach, describe, expect, it, vi } from 'vitest';
import AutodialerAPI from './autodialer';

describe('AutodialerAPI', () => {
  const axiosMock = {
    get: vi.fn(),
    patch: vi.fn(),
    post: vi.fn(),
  };

  beforeEach(() => {
    vi.clearAllMocks();
    global.axios = axiosMock;
    window.history.pushState(
      {},
      '',
      '/app/accounts/42/settings/inboxes/telephony'
    );
  });

  it('loads settings from account-scoped autodialer endpoint', async () => {
    const payload = { enabled: false, lead_minutes: 120 };
    axiosMock.get.mockResolvedValue({ data: { payload } });

    const result = await AutodialerAPI.getSettings();

    expect(axiosMock.get).toHaveBeenCalledWith(
      '/api/v1/accounts/42/telephony/autodialer'
    );
    expect(result).toEqual(payload);
  });

  it('patches settings wrapped in autodialer key including full quiet_hours', async () => {
    const patch = {
      enabled: true,
      quiet_hours: {
        days: [1, 2, 3, 4, 5],
        starts_at: '10:00',
        ends_at: '19:00',
        timezone: 'Asia/Almaty',
      },
    };
    axiosMock.patch.mockResolvedValue({ data: { payload: patch } });

    const result = await AutodialerAPI.updateSettings(patch);

    expect(axiosMock.patch).toHaveBeenCalledWith(
      '/api/v1/accounts/42/telephony/autodialer',
      { autodialer: patch }
    );
    expect(result).toEqual(patch);
  });

  it('refreshes language clip via POST /clips/:language/refresh', async () => {
    const metadata = { language: 'kk', sha256: 'abc123', duration_ms: 9400 };
    axiosMock.post.mockResolvedValue({ data: { payload: metadata } });

    const result = await AutodialerAPI.refreshClip('kk');

    expect(axiosMock.post).toHaveBeenCalledWith(
      '/api/v1/accounts/42/telephony/autodialer/clips/kk/refresh'
    );
    expect(result).toEqual(metadata);
  });

  it('fetches clip audio as Blob with optional AbortSignal', async () => {
    const wavBlob = new Blob(['RIFF'], { type: 'audio/wav' });
    const controller = new AbortController();
    axiosMock.get.mockResolvedValue({ data: wavBlob });

    const result = await AutodialerAPI.fetchClipBlob('ru', {
      signal: controller.signal,
    });

    expect(axiosMock.get).toHaveBeenCalledWith(
      '/api/v1/accounts/42/telephony/autodialer/clips/ru',
      {
        responseType: 'blob',
        signal: controller.signal,
      }
    );
    expect(result).toBe(wavBlob);
  });

  it('loads attempts with filters and cursor pagination', async () => {
    const responseData = {
      payload: [{ id: 101, status: 'confirmed' }],
      meta: { next_before_id: 100 },
    };
    axiosMock.get.mockResolvedValue({ data: responseData });

    const result = await AutodialerAPI.getAttempts({
      days: 14,
      limit: 25,
      status: 'confirmed',
      beforeId: 150,
    });

    expect(axiosMock.get).toHaveBeenCalledWith(
      '/api/v1/accounts/42/telephony/autodialer/attempts',
      {
        params: {
          days: 14,
          limit: 25,
          status: 'confirmed',
          before_id: 150,
        },
      }
    );
    expect(result).toEqual(responseData);
  });

  it('omits empty status and before_id params when fetching attempts', async () => {
    axiosMock.get.mockResolvedValue({
      data: { payload: [], meta: { next_before_id: null } },
    });

    await AutodialerAPI.getAttempts({ days: 7, limit: 25, status: '' });

    expect(axiosMock.get).toHaveBeenCalledWith(
      '/api/v1/accounts/42/telephony/autodialer/attempts',
      {
        params: {
          days: 7,
          limit: 25,
        },
      }
    );
  });

  it('loads summary stats for given days window', async () => {
    const payload = { total: 5, by_status: { confirmed: 3 } };
    axiosMock.get.mockResolvedValue({ data: { payload } });

    const result = await AutodialerAPI.getStats({ days: 30 });

    expect(axiosMock.get).toHaveBeenCalledWith(
      '/api/v1/accounts/42/telephony/autodialer/stats',
      { params: { days: 30 } }
    );
    expect(result).toEqual(payload);
  });

  it('forwards optional AbortSignal to getAttempts and getStats', async () => {
    const controller = new AbortController();
    axiosMock.get
      .mockResolvedValueOnce({
        data: { payload: [], meta: { next_before_id: null } },
      })
      .mockResolvedValueOnce({
        data: { payload: { total: 0, by_status: {} } },
      });

    await AutodialerAPI.getAttempts(
      { days: 7, limit: 25, status: '' },
      { signal: controller.signal }
    );
    await AutodialerAPI.getStats({ days: 7 }, { signal: controller.signal });

    expect(axiosMock.get).toHaveBeenNthCalledWith(
      1,
      '/api/v1/accounts/42/telephony/autodialer/attempts',
      {
        params: { days: 7, limit: 25 },
        signal: controller.signal,
      }
    );
    expect(axiosMock.get).toHaveBeenNthCalledWith(
      2,
      '/api/v1/accounts/42/telephony/autodialer/stats',
      {
        params: { days: 7 },
        signal: controller.signal,
      }
    );
  });
});

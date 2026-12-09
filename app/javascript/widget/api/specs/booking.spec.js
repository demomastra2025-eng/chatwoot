import { API } from 'widget/helpers/axios';
import BookingAPI from '../booking';

vi.mock('widget/helpers/axios', () => ({
  API: {
    get: vi.fn(),
    post: vi.fn(),
  },
}));

describe('BookingAPI', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    window.WOOT_WIDGET = {
      $root: {
        $i18n: {
          locale: 'ru',
        },
      },
    };
  });

  afterEach(() => {
    vi.restoreAllMocks();
    delete window.WOOT_WIDGET;
  });

  it('strips booking=1 deep-link query param while keeping website_token, clinic_preset, and locale', () => {
    vi.spyOn(window, 'location', 'get').mockReturnValue({
      ...window.location,
      search:
        '?website_token=tok_123&booking=1&clinic_preset=aliya_center&locale=kk&utm_source=ig',
    });

    BookingAPI.getConfig();
    expect(API.get).toHaveBeenCalledWith(
      '/api/v1/widget/booking?website_token=tok_123&clinic_preset=aliya_center&locale=kk'
    );

    BookingAPI.createBooking({ slot_key: '1@2026-11-28T09:00:00Z' });
    expect(API.post).toHaveBeenCalledWith(
      '/api/v1/widget/booking?website_token=tok_123&clinic_preset=aliya_center&locale=kk',
      { booking: { slot_key: '1@2026-11-28T09:00:00Z' } }
    );
  });

  it('forwards AbortController signal and params in getSlots', () => {
    vi.spyOn(window, 'location', 'get').mockReturnValue({
      ...window.location,
      search: '?website_token=tok_123&booking=1',
    });
    const controller = new AbortController();

    BookingAPI.getSlots(
      { booking_date: '2026-11-28', resource_id: '7' },
      { signal: controller.signal }
    );

    expect(API.get).toHaveBeenCalledWith(
      '/api/v1/widget/booking/slots?website_token=tok_123&locale=ru',
      {
        signal: controller.signal,
        params: { booking_date: '2026-11-28', resource_id: '7' },
      }
    );
  });

  it('forwards optional service_id deep-link query param ONLY in getConfig, not in getSlots or createBooking (M3)', () => {
    vi.spyOn(window, 'location', 'get').mockReturnValue({
      ...window.location,
      search: '?website_token=tok_123&service_id=42&booking=1',
    });

    BookingAPI.getConfig();
    expect(API.get).toHaveBeenCalledWith(
      '/api/v1/widget/booking?website_token=tok_123&service_id=42&locale=ru'
    );

    BookingAPI.getSlots({ resource_id: 'any', booking_date: '2026-11-28' });
    expect(API.get).toHaveBeenLastCalledWith(
      '/api/v1/widget/booking/slots?website_token=tok_123&locale=ru',
      {
        params: { resource_id: 'any', booking_date: '2026-11-28' },
      }
    );

    BookingAPI.createBooking({ slot_key: '1@2026-11-28T09:00:00Z' });
    expect(API.post).toHaveBeenCalledWith(
      '/api/v1/widget/booking?website_token=tok_123&locale=ru',
      { booking: { slot_key: '1@2026-11-28T09:00:00Z' } }
    );
  });
});

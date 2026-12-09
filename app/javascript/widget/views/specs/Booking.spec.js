import { mount, flushPromises } from '@vue/test-utils';
import { createI18n } from 'vue-i18n';
import Booking from '../Booking.vue';
import Home from '../Home.vue';
import BookingAPI from '../../api/booking';
import ru from '../../i18n/locale/ru.json';
import kk from '../../i18n/locale/kk.json';
import en from '../../i18n/locale/en.json';

const mockPush = vi.fn();
const mockReplace = vi.fn();

vi.mock('vue-router', () => ({
  useRouter: () => ({
    push: mockPush,
    replace: mockReplace,
  }),
}));

vi.mock('../../api/booking', () => ({
  default: {
    getConfig: vi.fn(),
    getSlots: vi.fn(),
    createBooking: vi.fn(),
  },
}));

const makeI18n = (locale = 'ru') =>
  createI18n({
    legacy: false,
    locale,
    fallbackLocale: 'en',
    messages: { ru, kk, en },
  });

const baseConfig = (overrides = {}) => ({
  enabled: true,
  clinic_preset: 'default',
  clinic_title: 'Test Clinic',
  specialist_label: '',
  service_label: '',
  confirm_cta: '',
  notes_helper: '',
  show_services: false,
  require_service: false,
  show_visit_reason: false,
  visit_reasons: [],
  default_visit_reason: '',

  services: [
    {
      id: '100',
      name: 'Первичный приём',
      duration_min: 30,
      resource_ids: ['1'],
    },
    {
      id: '200',
      name: 'УЗИ',
      duration_min: 30,
      resource_ids: ['2'],
    },
  ],
  specialists: [
    {
      id: '1',
      name: 'Д-р Айгерим',
      specialty: 'Терапевт',

      service_ids: ['100'],
    },
    {
      id: '2',
      name: 'Д-р Ерлан',
      specialty: 'УЗИ',

      service_ids: ['200'],
    },
  ],
  dates: [
    { id: '2026-11-28', label: 'Сб, 28 ноя' },
    { id: '2026-11-29', label: 'Вс, 29 ноя' },
  ],
  field_flags: {
    show_last_name: false,
    require_last_name: false,
    show_middle_name: false,
    require_middle_name: false,
    show_birth_date: false,
    require_birth_date: false,
    show_iin: true,
    require_iin: false,
  },
  prefill: {},
  whatsapp_phone: null,
  ...overrides,
});

const slotItem = (overrides = {}) => ({
  key: '1@2026-11-28T09:00:00Z',
  time_label: '14:00 – 14:30',
  start_time: '14:00',
  starts_at: '2026-11-28T09:00:00Z',
  duration_min: 30,
  resource_id: '1',
  resource_name: 'Д-р Айгерим',

  ...overrides,
});

describe('Booking.vue', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    window.chatwootWebChannel = {
      widgetColor: '#1f93ff',
      bookingEnabled: true,
    };
  });

  afterEach(() => {
    delete window.chatwootWebChannel;
  });

  it('hides service selector by default, removes Any Specialist, auto-selects first concrete specialist, and shows ONLY 3 client fields (Name, Phone, IIN)', async () => {
    BookingAPI.getConfig.mockResolvedValue({ data: baseConfig() });
    BookingAPI.getSlots.mockResolvedValue({ data: { slots: [slotItem()] } });
    BookingAPI.createBooking.mockResolvedValue({
      data: {
        appointment: {
          id: 77,
          resource_name: 'Д-р Айгерим',
          service_name: null,
          date_label: '28.11.2026',
          time_label: '14:00–14:30',
          client_name: 'Алия',
          client_phone: '+77015551122',
        },
      },
    });

    const wrapper = mount(Booking, {
      global: { plugins: [makeI18n('ru')] },
    });
    await flushPromises();

    // Service selector hidden by default
    expect(
      wrapper.find('[data-testid="widget-booking-service"]').exists()
    ).toBe(false);

    // Concrete specialist auto-selected and NO "any" option
    const specSelect = wrapper.get('[data-testid="widget-booking-specialist"]');
    const specValues = specSelect.findAll('option').map(o => o.element.value);
    expect(specValues).toEqual(['1', '2']);
    expect(specValues).not.toContain('any');
    expect(specSelect.element.value).toBe('1');
    expect(BookingAPI.getSlots).toHaveBeenCalledWith(
      expect.objectContaining({
        resource_id: '1',
        booking_date: '2026-11-28',
      }),
      expect.anything()
    );

    // Click slot -> Step 2 shows ONLY 3 inputs: Name, Phone, IIN
    await wrapper
      .get('[data-testid="widget-booking-slot-btn"]')
      .trigger('click');
    await flushPromises();

    expect(
      wrapper.find('[data-testid="widget-booking-first-name"]').exists()
    ).toBe(true);
    expect(wrapper.find('[data-testid="widget-booking-phone"]').exists()).toBe(
      true
    );
    expect(wrapper.find('[data-testid="widget-booking-iin"]').exists()).toBe(
      true
    );

    // No extra clutter fields
    expect(
      wrapper.find('[data-testid="widget-booking-birth-date"]').exists()
    ).toBe(false);
    expect(
      wrapper.find('[data-testid="widget-booking-last-name"]').exists()
    ).toBe(false);
    expect(
      wrapper.find('[data-testid="widget-booking-middle-name"]').exists()
    ).toBe(false);
    expect(wrapper.find('[data-testid="widget-booking-notes"]').exists()).toBe(
      false
    );
    expect(
      wrapper.find('[data-testid="widget-booking-visit-reason"]').exists()
    ).toBe(false);
    expect(
      wrapper.findAll('form input, form textarea, form select')
    ).toHaveLength(3);

    await wrapper
      .get('[data-testid="widget-booking-first-name"]')
      .setValue('Алия');
    await wrapper
      .get('[data-testid="widget-booking-phone"]')
      .setValue('+77015551122');
    await wrapper
      .get('[data-testid="widget-booking-iin"]')
      .setValue('900101300047');
    await wrapper.get('form').trigger('submit');
    await flushPromises();

    expect(BookingAPI.createBooking).toHaveBeenCalledWith(
      expect.objectContaining({
        resource_id: '1',
        client_first_name: 'Алия',
        client_phone: '+77015551122',
        client_iin: '900101300047',
      })
    );
    const payload = BookingAPI.createBooking.mock.calls[0][0];
    expect(payload).not.toHaveProperty('service_id');
    expect(payload).not.toHaveProperty('client_birth_date');
    expect(payload).not.toHaveProperty('client_last_name');
    expect(payload).not.toHaveProperty('notes');
    expect(
      wrapper.find('[data-testid="widget-booking-success"]').exists()
    ).toBe(true);
  });

  it('handles 409 SLOT_TAKEN by returning to step 1, refreshing slots, and preserving the localized error banner', async () => {
    BookingAPI.getConfig.mockResolvedValue({ data: baseConfig() });
    BookingAPI.getSlots.mockResolvedValue({ data: { slots: [slotItem()] } });
    BookingAPI.createBooking.mockRejectedValue({
      response: { status: 409, data: { code: 'SLOT_TAKEN' } },
    });

    const wrapper = mount(Booking, {
      global: { plugins: [makeI18n('ru')] },
    });
    await flushPromises();

    await wrapper
      .get('[data-testid="widget-booking-slot-btn"]')
      .trigger('click');
    await flushPromises();
    await wrapper
      .get('[data-testid="widget-booking-first-name"]')
      .setValue('Алия');
    await wrapper
      .get('[data-testid="widget-booking-phone"]')
      .setValue('+77015551122');
    await wrapper.get('form').trigger('submit');
    await flushPromises();

    expect(
      wrapper.find('[data-testid="widget-booking-error"]').text()
    ).toContain(ru.BOOKING.ERRORS.SLOT_TAKEN);
    expect(BookingAPI.getSlots).toHaveBeenCalledTimes(2);
  });

  it('localizes Booking.vue and Home.vue completely in kk and en without Russian leaks', async () => {
    BookingAPI.getConfig.mockResolvedValue({ data: baseConfig() });
    BookingAPI.getSlots.mockResolvedValue({ data: { slots: [slotItem()] } });

    await Promise.all(
      [
        ['kk', kk.BOOKING],
        ['en', en.BOOKING],
      ].map(async ([locale, expected]) => {
        const wrapper = mount(Booking, {
          global: { plugins: [makeI18n(locale)] },
        });
        await flushPromises();
        expect(wrapper.text()).toContain(expected.TITLE);
        expect(wrapper.text()).toContain(expected.FREE_SLOTS_BADGE);

        const homeWrapper = mount(Home, {
          global: {
            plugins: [makeI18n(locale)],
            stubs: {
              TeamAvailability: true,
              ConversationWrap: true,
              ArticleCard: true,
              CustomButton: {
                template: '<button><slot /></button>',
              },
            },
            mocks: {
              $store: {
                getters: {
                  'agent/availableAgents': [],
                  'conversation/getConversationSize': 0,
                  'conversation/getUnreadMessageCount': 0,
                },
              },
            },
          },
        });
        expect(homeWrapper.text()).toContain(expected.HOME.TITLE);
      })
    );
  });

  it('prevents stale out-of-order fetchSlots responses from overwriting newer slots', async () => {
    let resolveFirst;
    let resolveSecond;
    BookingAPI.getConfig.mockResolvedValue({ data: baseConfig() });
    BookingAPI.getSlots
      .mockImplementationOnce(
        () =>
          new Promise(resolve => {
            resolveFirst = resolve;
          })
      )
      .mockImplementationOnce(
        () =>
          new Promise(resolve => {
            resolveSecond = resolve;
          })
      );

    const wrapper = mount(Booking, {
      global: { plugins: [makeI18n('ru')] },
    });
    await flushPromises();

    await wrapper
      .get('[data-testid="widget-booking-specialist"]')
      .setValue('2');
    resolveSecond({
      data: {
        slots: [
          slotItem({
            key: '2@new',
            time_label: '16:00 – 16:30',
            resource_id: '2',
            resource_name: 'Д-р Ерлан',
          }),
        ],
      },
    });
    await flushPromises();

    resolveFirst({
      data: {
        slots: [slotItem({ key: '1@stale', time_label: '09:00 – 09:30' })],
      },
    });
    await flushPromises();

    expect(wrapper.text()).toContain('16:00 – 16:30');
    expect(wrapper.text()).not.toContain('09:00 – 09:30');
  });

  it('shows service selector only when show_services is enabled and respects require_service', async () => {
    BookingAPI.getConfig.mockResolvedValue({
      data: baseConfig({ show_services: true, require_service: true }),
    });
    BookingAPI.getSlots.mockResolvedValue({ data: { slots: [slotItem()] } });

    const wrapper = mount(Booking, {
      global: { plugins: [makeI18n('ru')] },
    });
    await flushPromises();

    const svcSelect = wrapper.get('[data-testid="widget-booking-service"]');
    expect(svcSelect.exists()).toBe(true);
    expect(svcSelect.element.value).toBe('100');
  });

  it('requires IIN when effectiveFieldFlags.require_iin is true', async () => {
    BookingAPI.getConfig.mockResolvedValue({
      data: baseConfig({
        field_flags: { show_iin: true, require_iin: true },
      }),
    });
    BookingAPI.getSlots.mockResolvedValue({
      data: {
        slots: [
          slotItem({ field_flags: { show_iin: true, require_iin: true } }),
        ],
      },
    });

    const wrapper = mount(Booking, {
      global: { plugins: [makeI18n('ru')] },
    });
    await flushPromises();
    await wrapper
      .get('[data-testid="widget-booking-slot-btn"]')
      .trigger('click');
    await flushPromises();

    const iinInput = wrapper.get('[data-testid="widget-booking-iin"]');
    expect(iinInput.attributes('required')).toBeDefined();
  });

  it('resets untouched prefilled phone when IIN changes to another patient and restores when reverted', async () => {
    BookingAPI.getConfig.mockResolvedValue({
      data: baseConfig({
        prefill: {
          init_first_name: 'Алия',
          init_phone: '+77015551122',
          init_iin: '900101300047',
        },
      }),
    });
    BookingAPI.getSlots.mockResolvedValue({ data: { slots: [slotItem()] } });

    const wrapper = mount(Booking, {
      global: { plugins: [makeI18n('ru')] },
    });
    await flushPromises();
    await wrapper
      .get('[data-testid="widget-booking-slot-btn"]')
      .trigger('click');
    await flushPromises();

    const phone = wrapper.get('[data-testid="widget-booking-phone"]');
    const iin = wrapper.get('[data-testid="widget-booking-iin"]');
    expect(phone.element.value).toBe('+77015551122');

    await iin.setValue('950505400012');
    await flushPromises();
    expect(phone.element.value).toBe('');

    await iin.setValue('900101300047');
    await flushPromises();
    expect(phone.element.value).toBe('+77015551122');
  });

  it('displays server slot error when require_service is enabled with an empty catalog', async () => {
    BookingAPI.getConfig.mockResolvedValue({
      data: baseConfig({
        show_services: true,
        require_service: true,
        services: [],
      }),
    });
    BookingAPI.getSlots.mockResolvedValue({
      data: { slots: [], error: 'Нет доступных услуг для записи' },
    });

    const wrapper = mount(Booking, {
      global: { plugins: [makeI18n('ru')] },
    });
    await flushPromises();

    expect(
      wrapper.get('[data-testid="widget-booking-error"]').text()
    ).toContain('Нет доступных услуг для записи');
  });
});

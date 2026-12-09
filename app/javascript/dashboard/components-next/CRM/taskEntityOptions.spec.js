import { beforeEach, describe, expect, it, vi } from 'vitest';
import ContactsAPI from 'dashboard/api/contacts';
import SchedulingAppointmentsAPI from 'dashboard/api/scheduling/appointments';
import {
  APPOINTMENT_PICKER_PER_PAGE,
  fetchAppointmentOptions,
  fetchContactOptionById,
  fetchContactOptions,
  formatAppointmentContactOption,
  formatAppointmentOption,
  formatFallbackEntityOption,
  hasNamedAppointmentContact,
  mergeSelectedEntityOption,
} from './taskEntityOptions';

vi.mock('dashboard/api/contacts', () => ({
  default: {
    get: vi.fn(),
    search: vi.fn(),
    show: vi.fn(),
  },
}));

vi.mock('dashboard/api/scheduling/appointments', () => ({
  default: {
    get: vi.fn(),
    show: vi.fn(),
  },
}));

describe('taskEntityOptions', () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  it('formats appointment times in the calendar timezone instead of browser local timezone', () => {
    const appointment = {
      id: 99,
      startsAt: '2026-12-05T05:00:00Z',
      clientName: 'Айгерим',
      serviceNameSnapshot: 'Консультация',
    };

    const almatyOption = formatAppointmentOption(
      appointment,
      'ru',
      'Asia/Almaty'
    );
    const defaultOption = formatAppointmentOption(appointment, 'ru');
    const berlinOption = formatAppointmentOption(
      appointment,
      'ru',
      'Europe/Berlin'
    );

    expect(almatyOption).toEqual({
      value: 99,
      label: expect.stringContaining('10:00'),
    });
    expect(almatyOption.label).toContain('05.12');
    expect(almatyOption.label).toContain('Айгерим');
    expect(almatyOption.label).toContain('Консультация');
    expect(defaultOption).toEqual(almatyOption);
    expect(berlinOption.label).toContain('06:00');
  });

  it('requests bounded recent appointments with optional search query and signal', async () => {
    const controller = new AbortController();
    SchedulingAppointmentsAPI.get.mockResolvedValue({
      data: {
        payload: [
          {
            id: 51,
            starts_at: '2026-12-05T05:00:00Z',
            client_name: 'Тимур',
          },
        ],
      },
    });

    const options = await fetchAppointmentOptions({
      locale: 'ru',
      timezone: 'Asia/Almaty',
      query: 'Тимур',
      signal: controller.signal,
    });

    expect(SchedulingAppointmentsAPI.get).toHaveBeenCalledWith(
      {
        page: 1,
        per_page: APPOINTMENT_PICKER_PER_PAGE,
        sort: 'recent',
        q: 'Тимур',
      },
      { signal: controller.signal }
    );
    expect(options).toEqual([
      {
        value: 51,
        label: expect.stringContaining('10:00'),
      },
    ]);
  });

  it('forwards AbortSignal to ContactsAPI and propagates cancellation errors', async () => {
    const controller = new AbortController();
    const cancelError = Object.assign(new Error('canceled'), {
      code: 'ERR_CANCELED',
    });
    ContactsAPI.search.mockRejectedValueOnce(cancelError);

    await expect(
      fetchContactOptions('Алия', { signal: controller.signal })
    ).rejects.toBe(cancelError);

    expect(ContactsAPI.search).toHaveBeenCalledWith('Алия', 1, 'name', '', {
      signal: controller.signal,
    });
  });

  it('builds and merges an off-page contact option from embedded contact payload or show endpoint', async () => {
    const fromAppointment = formatAppointmentContactOption({
      id: 99,
      contactId: 42,
      contact: {
        id: 42,
        name: 'Айгерим',
        phone_number: '+77015554433',
      },
    });
    expect(fromAppointment).toEqual({
      value: 42,
      label: 'Айгерим · +77015554433',
    });

    ContactsAPI.show.mockResolvedValueOnce({
      data: {
        payload: { id: 42, name: 'Айгерим К.', phone_number: '+77015554433' },
      },
    });
    const hydrated = await fetchContactOptionById(42);
    expect(hydrated).toEqual({
      value: 42,
      label: 'Айгерим К. · +77015554433',
    });

    const merged = mergeSelectedEntityOption(
      [{ value: 1, label: 'Page 1 Contact' }, fromAppointment],
      hydrated,
      { replace: true }
    );
    expect(merged).toEqual([
      { value: 1, label: 'Page 1 Contact' },
      { value: 42, label: 'Айгерим К. · +77015554433' },
    ]);
  });

  it('never derives contact label from appointment client_name or patient fields, including deleted-patient family appointments', () => {
    const familyAppointment = {
      id: 99,
      contactId: 42,
      patientContactId: 84,
      clientName: 'Тимур Садыков',
      patientContactName: 'Тимур Садыков',
      clientPhone: '+77010000084',
    };
    const deletedPatientAppointment = {
      id: 100,
      contactId: 42,
      patientContactId: null,
      clientName: 'Тимур Садыков',
      clientPhone: '+77010000084',
    };

    expect(formatAppointmentContactOption(familyAppointment)).toBeNull();
    expect(hasNamedAppointmentContact(familyAppointment)).toBe(false);
    expect(
      formatAppointmentContactOption(deletedPatientAppointment)
    ).toBeNull();
    expect(hasNamedAppointmentContact(deletedPatientAppointment)).toBe(false);

    expect(
      formatAppointmentContactOption({
        ...familyAppointment,
        contact: { id: 84, name: 'Тимур Садыков' },
      })
    ).toBeNull();

    expect(
      formatAppointmentContactOption({
        id: 101,
        contactId: 42,
        patientContactId: 42,
        patientContactName: 'Айгуль Садыкова',
      })
    ).toBeNull();
    expect(
      hasNamedAppointmentContact({
        id: 101,
        contactId: 42,
        patientContactId: 42,
        patientContactName: 'Айгуль Садыкова',
      })
    ).toBe(false);

    expect(
      formatAppointmentContactOption({
        ...deletedPatientAppointment,
        contact: {
          id: 42,
          name: 'Айгуль Садыкова',
          phone_number: '+77019998877',
        },
      })
    ).toEqual({
      value: 42,
      label: 'Айгуль Садыкова · +77019998877',
    });
    expect(
      hasNamedAppointmentContact({
        ...deletedPatientAppointment,
        contact: { id: 42, name: 'Айгуль Садыкова' },
      })
    ).toBe(true);
  });

  it('formats fallback entity options when hydration fails', () => {
    expect(formatFallbackEntityOption(42, 'Контакт')).toEqual({
      value: 42,
      label: 'Контакт #42',
    });
    expect(formatFallbackEntityOption(42)).toEqual({
      value: 42,
      label: '#42',
    });
    expect(formatFallbackEntityOption(0, 'Контакт')).toBeNull();
  });
});

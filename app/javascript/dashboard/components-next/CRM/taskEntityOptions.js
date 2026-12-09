import ContactsAPI from 'dashboard/api/contacts';
import SchedulingAppointmentsAPI from 'dashboard/api/scheduling/appointments';
import { DEFAULT_WORKSPACE_TIMEZONE } from 'dashboard/routes/dashboard/scheduling/constants';
import { normalizePayload } from 'dashboard/stores/crm/shared';

export const APPOINTMENT_PICKER_PER_PAGE = 25;

export const resolveEntityTimezone = timezone => {
  if (!timezone) return DEFAULT_WORKSPACE_TIMEZONE;
  try {
    const resolved = new Intl.DateTimeFormat('en-US', {
      timeZone: timezone,
    }).resolvedOptions().timeZone;
    return resolved ? timezone : DEFAULT_WORKSPACE_TIMEZONE;
  } catch {
    return DEFAULT_WORKSPACE_TIMEZONE;
  }
};

export const isRequestCanceled = error =>
  error?.code === 'ERR_CANCELED' ||
  error?.name === 'CanceledError' ||
  error?.name === 'AbortError';

export const formatContactOption = contact => {
  if (!contact?.id) return null;
  const primary =
    contact.name ||
    contact.phoneNumber ||
    contact.phone_number ||
    contact.email ||
    `#${contact.id}`;
  const secondary =
    contact.phoneNumber || contact.phone_number || contact.email;
  const label =
    secondary && secondary !== primary ? `${primary} · ${secondary}` : primary;
  return {
    label,
    value: Number(contact.id),
  };
};

export const formatFallbackEntityOption = (id, prefix = '') => {
  const numericId = Number(id);
  if (!numericId) return null;
  const trimmedPrefix = String(prefix || '').trim();
  return {
    label: trimmedPrefix ? `${trimmedPrefix} #${numericId}` : `#${numericId}`,
    value: numericId,
  };
};

export const hasNamedAppointmentContact = appointment => {
  const contactId = Number(
    appointment?.contactId || appointment?.contact_id || 0
  );
  if (!contactId || Number(appointment?.contact?.id) !== contactId) {
    return false;
  }
  return Boolean(
    appointment.contact.name ||
      appointment.contact.phoneNumber ||
      appointment.contact.phone_number ||
      appointment.contact.email
  );
};

export const formatAppointmentContactOption = appointment => {
  const contactId = Number(
    appointment?.contactId || appointment?.contact_id || 0
  );
  if (!contactId || Number(appointment?.contact?.id) !== contactId) {
    return null;
  }
  return formatContactOption(appointment.contact);
};

export const formatAppointmentOption = (
  appointment,
  locale = 'ru',
  timezone = DEFAULT_WORKSPACE_TIMEZONE
) => {
  if (!appointment?.id) return null;
  const startsAt = appointment.startsAt || appointment.starts_at;
  let datePart = '';
  if (startsAt) {
    const parsed = new Date(startsAt);
    if (!Number.isNaN(parsed.getTime())) {
      const normalizedLocale = String(locale || 'ru').replace(/_/g, '-');
      datePart = new Intl.DateTimeFormat(normalizedLocale, {
        day: '2-digit',
        month: '2-digit',
        hour: '2-digit',
        minute: '2-digit',
        timeZone: resolveEntityTimezone(timezone),
      }).format(parsed);
    }
  }
  const client =
    appointment.clientName ||
    appointment.client_name ||
    appointment.title ||
    `#${appointment.id}`;
  const service =
    appointment.serviceNameSnapshot || appointment.service_name_snapshot || '';
  return {
    label: [datePart, client, service].filter(Boolean).join(' · '),
    value: Number(appointment.id),
  };
};

export const mergeSelectedEntityOption = (
  options,
  selectedOption,
  { replace = false } = {}
) => {
  if (!selectedOption?.value) return options;
  const existingIndex = options.findIndex(
    option => Number(option.value) === Number(selectedOption.value)
  );
  if (existingIndex !== -1) {
    if (!replace) return options;
    const next = [...options];
    next.splice(existingIndex, 1, selectedOption);
    return next;
  }
  return [selectedOption, ...options];
};

export const fetchContactOptions = async (query = '', { signal } = {}) => {
  try {
    const trimmed = String(query || '').trim();
    const response = trimmed
      ? await ContactsAPI.search(trimmed, 1, 'name', '', { signal })
      : await ContactsAPI.get(1, 'name', '', { signal });
    const records = response?.data?.payload || normalizePayload(response?.data);
    return (Array.isArray(records) ? records : [])
      .map(formatContactOption)
      .filter(Boolean);
  } catch (error) {
    if (isRequestCanceled(error)) throw error;
    return [];
  }
};

export const fetchContactOptionById = async id => {
  const numericId = Number(id);
  if (!numericId) return null;
  try {
    const response = await ContactsAPI.show(numericId);
    const contact = response?.data?.payload || response?.data;
    return formatContactOption(contact);
  } catch {
    return null;
  }
};

export const fetchAppointmentOptions = async ({
  locale = 'ru',
  timezone = DEFAULT_WORKSPACE_TIMEZONE,
  query = '',
  page = 1,
  perPage = APPOINTMENT_PICKER_PER_PAGE,
  signal,
} = {}) => {
  try {
    const trimmed = String(query || '').trim();
    const params = {
      page,
      per_page: perPage,
      sort: 'recent',
      ...(trimmed ? { q: trimmed } : {}),
    };
    const response = await SchedulingAppointmentsAPI.get(
      params,
      signal ? { signal } : undefined
    );
    const records = response?.data?.payload || normalizePayload(response?.data);
    return (Array.isArray(records) ? records : [])
      .map(item => formatAppointmentOption(item, locale, timezone))
      .filter(Boolean);
  } catch (error) {
    if (isRequestCanceled(error)) throw error;
    return [];
  }
};

export const fetchAppointmentOptionById = async (
  id,
  { locale = 'ru', timezone = DEFAULT_WORKSPACE_TIMEZONE } = {}
) => {
  const numericId = Number(id);
  if (!numericId) return null;
  try {
    const response = await SchedulingAppointmentsAPI.show(numericId);
    const appointment = response?.data?.payload || response?.data;
    return formatAppointmentOption(appointment, locale, timezone);
  } catch {
    return null;
  }
};

import timezones from 'dashboard/routes/dashboard/settings/inbox/helpers/timezones.json';

const DEFAULT_TIMEZONE = 'Asia/Almaty';
const railsTimezones = {
  ...Object.fromEntries(
    Object.entries(timezones).map(([label, zone]) => [
      label.replace(/ \(GMT.*\)$/, ''),
      zone,
    ])
  ),
  Almaty: DEFAULT_TIMEZONE,
  Astana: DEFAULT_TIMEZONE,
};

export const resolveWorkspaceTimezone = configured => {
  const name = typeof configured === 'string' ? configured.trim() : '';
  const timeZone = railsTimezones[name] || name;
  if (!timeZone) return DEFAULT_TIMEZONE;
  try {
    return new Intl.DateTimeFormat('en-US', { timeZone }).resolvedOptions()
      .timeZone;
  } catch {
    return DEFAULT_TIMEZONE;
  }
};

// CLDR Gregorian format/abbreviated months; stripped ICU can return M01..M12.
const kazakhShortMonths = [
  'қаң.',
  'ақп.',
  'нау.',
  'сәу.',
  'мам.',
  'мау.',
  'шіл.',
  'там.',
  'қыр.',
  'қаз.',
  'қар.',
  'жел.',
];

export const formatWorkspaceTimestamp = (value, locale, timeZone) => {
  if (!value) return '';
  const date = new Date(value);
  if (Number.isNaN(date.getTime())) return '';

  const formatter = new Intl.DateTimeFormat(locale, {
    day: 'numeric',
    month: 'short',
    year: 'numeric',
    hour: '2-digit',
    minute: '2-digit',
    timeZone,
  });
  if (!/^kk(?:-|$)/i.test(locale)) return formatter.format(date);

  const parts = formatter.formatToParts(date);
  const month = /^M(0[1-9]|1[0-2])$/.exec(
    parts.find(part => part.type === 'month')?.value
  );
  if (!month) return formatter.format(date);

  return parts
    .map(({ type, value: part }) =>
      type === 'month' ? kazakhShortMonths[Number(month[1]) - 1] : part
    )
    .join('');
};

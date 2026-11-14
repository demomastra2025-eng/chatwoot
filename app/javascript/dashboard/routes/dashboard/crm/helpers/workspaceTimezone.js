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

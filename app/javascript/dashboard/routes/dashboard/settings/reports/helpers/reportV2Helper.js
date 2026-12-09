import { format, subDays, startOfDay, endOfDay } from 'date-fns';

export const PERIOD_PRESETS = ['today', '7d', '30d', 'custom'];

export const toFiniteNumber = (value, fallback = 0) => {
  if (value === null || value === undefined || value === '') return fallback;
  const num = Number(value);
  return Number.isFinite(num) ? num : fallback;
};

export const hasNumericField = (obj, key) => {
  if (!obj || typeof obj !== 'object') return false;
  if (!Object.prototype.hasOwnProperty.call(obj, key)) return false;
  const val = obj[key];
  if (typeof val === 'number') return Number.isFinite(val);
  if (typeof val === 'string') {
    const trimmed = val.trim();
    return trimmed.length > 0 && Number.isFinite(Number(trimmed));
  }
  return false;
};

const RAILS_TIMEZONE_TO_IANA = {
  'International Date Line West': 'Etc/GMT+12',
  'Midway Island': 'Pacific/Midway',
  'American Samoa': 'Pacific/Pago_Pago',
  Hawaii: 'Pacific/Honolulu',
  Alaska: 'America/Juneau',
  'Pacific Time (US & Canada)': 'America/Los_Angeles',
  Tijuana: 'America/Tijuana',
  'Mountain Time (US & Canada)': 'America/Denver',
  Arizona: 'America/Phoenix',
  Chihuahua: 'America/Chihuahua',
  Mazatlan: 'America/Mazatlan',
  'Central Time (US & Canada)': 'America/Chicago',
  Saskatchewan: 'America/Regina',
  Guadalajara: 'America/Mexico_City',
  'Mexico City': 'America/Mexico_City',
  Monterrey: 'America/Monterrey',
  'Central America': 'America/Guatemala',
  'Eastern Time (US & Canada)': 'America/New_York',
  'Indiana (East)': 'America/Indiana/Indianapolis',
  Bogota: 'America/Bogota',
  Lima: 'America/Lima',
  Quito: 'America/Lima',
  'Atlantic Time (Canada)': 'America/Halifax',
  Caracas: 'America/Caracas',
  'La Paz': 'America/La_Paz',
  Santiago: 'America/Santiago',
  Newfoundland: 'America/St_Johns',
  Brasilia: 'America/Sao_Paulo',
  'Buenos Aires': 'America/Argentina/Buenos_Aires',
  Montevideo: 'America/Montevideo',
  Georgetown: 'America/Guyana',
  'Puerto Rico': 'America/Puerto_Rico',
  Greenland: 'America/Godthab',
  'Mid-Atlantic': 'Atlantic/South_Georgia',
  Azores: 'Atlantic/Azores',
  'Cape Verde Is.': 'Atlantic/Cape_Verde',
  Dublin: 'Europe/Dublin',
  Edinburgh: 'Europe/London',
  Lisbon: 'Europe/Lisbon',
  London: 'Europe/London',
  Casablanca: 'Africa/Casablanca',
  Monrovia: 'Africa/Monrovia',
  UTC: 'UTC',
  Belgrade: 'Europe/Belgrade',
  Bratislava: 'Europe/Bratislava',
  Budapest: 'Europe/Budapest',
  Ljubljana: 'Europe/Ljubljana',
  Prague: 'Europe/Prague',
  Sarajevo: 'Europe/Sarajevo',
  Skopje: 'Europe/Skopje',
  Warsaw: 'Europe/Warsaw',
  Zagreb: 'Europe/Zagreb',
  Brussels: 'Europe/Brussels',
  Copenhagen: 'Europe/Copenhagen',
  Madrid: 'Europe/Madrid',
  Paris: 'Europe/Paris',
  Amsterdam: 'Europe/Amsterdam',
  Berlin: 'Europe/Berlin',
  Bern: 'Europe/Zurich',
  Zurich: 'Europe/Zurich',
  Rome: 'Europe/Rome',
  Stockholm: 'Europe/Stockholm',
  Vienna: 'Europe/Vienna',
  'West Central Africa': 'Africa/Algiers',
  Bucharest: 'Europe/Bucharest',
  Cairo: 'Africa/Cairo',
  Helsinki: 'Europe/Helsinki',
  Kyiv: 'Europe/Kiev',
  Riga: 'Europe/Riga',
  Sofia: 'Europe/Sofia',
  Tallinn: 'Europe/Tallinn',
  Vilnius: 'Europe/Vilnius',
  Athens: 'Europe/Athens',
  Istanbul: 'Europe/Istanbul',
  Minsk: 'Europe/Minsk',
  Jerusalem: 'Asia/Jerusalem',
  Harare: 'Africa/Harare',
  Pretoria: 'Africa/Johannesburg',
  Kaliningrad: 'Europe/Kaliningrad',
  Moscow: 'Europe/Moscow',
  'St. Petersburg': 'Europe/Moscow',
  Volgograd: 'Europe/Volgograd',
  Samara: 'Europe/Samara',
  Kuwait: 'Asia/Kuwait',
  Riyadh: 'Asia/Riyadh',
  Nairobi: 'Africa/Nairobi',
  Baghdad: 'Asia/Baghdad',
  Tehran: 'Asia/Tehran',
  'Abu Dhabi': 'Asia/Muscat',
  Muscat: 'Asia/Muscat',
  Baku: 'Asia/Baku',
  Tbilisi: 'Asia/Tbilisi',
  Yerevan: 'Asia/Yerevan',
  Kabul: 'Asia/Kabul',
  Ekaterinburg: 'Asia/Yekaterinburg',
  Islamabad: 'Asia/Karachi',
  Karachi: 'Asia/Karachi',
  Tashkent: 'Asia/Tashkent',
  Chennai: 'Asia/Kolkata',
  Kolkata: 'Asia/Kolkata',
  Mumbai: 'Asia/Kolkata',
  'New Delhi': 'Asia/Kolkata',
  Kathmandu: 'Asia/Kathmandu',
  Dhaka: 'Asia/Dhaka',
  'Sri Jayawardenepura': 'Asia/Colombo',
  Almaty: 'Asia/Almaty',
  Astana: 'Asia/Almaty',
  Novosibirsk: 'Asia/Novosibirsk',
  Rangoon: 'Asia/Rangoon',
  Bangkok: 'Asia/Bangkok',
  Hanoi: 'Asia/Bangkok',
  Jakarta: 'Asia/Jakarta',
  Krasnoyarsk: 'Asia/Krasnoyarsk',
  Beijing: 'Asia/Shanghai',
  Chongqing: 'Asia/Chongqing',
  'Hong Kong': 'Asia/Hong_Kong',
  Urumqi: 'Asia/Urumqi',
  'Kuala Lumpur': 'Asia/Kuala_Lumpur',
  Singapore: 'Asia/Singapore',
  Taipei: 'Asia/Taipei',
  Perth: 'Australia/Perth',
  Irkutsk: 'Asia/Irkutsk',
  Ulaanbaatar: 'Asia/Ulaanbaatar',
  Seoul: 'Asia/Seoul',
  Osaka: 'Asia/Tokyo',
  Sapporo: 'Asia/Tokyo',
  Tokyo: 'Asia/Tokyo',
  Yakutsk: 'Asia/Yakutsk',
  Darwin: 'Australia/Darwin',
  Adelaide: 'Australia/Adelaide',
  Canberra: 'Australia/Canberra',
  Melbourne: 'Australia/Melbourne',
  Sydney: 'Australia/Sydney',
  Brisbane: 'Australia/Brisbane',
  Hobart: 'Australia/Hobart',
  Vladivostok: 'Asia/Vladivostok',
  Guam: 'Pacific/Guam',
  'Port Moresby': 'Pacific/Port_Moresby',
  Magadan: 'Asia/Magadan',
  Srednekolymsk: 'Asia/Srednekolymsk',
  'Solomon Is.': 'Pacific/Guadalcanal',
  'New Caledonia': 'Pacific/Noumea',
  Fiji: 'Pacific/Fiji',
  Kamchatka: 'Asia/Kamchatka',
  'Marshall Is.': 'Pacific/Majuro',
  Auckland: 'Pacific/Auckland',
  Wellington: 'Pacific/Auckland',
  "Nuku'alofa": 'Pacific/Tongatapu',
  'Tokelau Is.': 'Pacific/Fakaofo',
  'Chatham Is.': 'Pacific/Chatham',
  Samoa: 'Pacific/Apia',
};

const RAILS_TIMEZONE_LOWER_MAP = Object.fromEntries(
  Object.entries(RAILS_TIMEZONE_TO_IANA).map(([k, v]) => [k.toLowerCase(), v])
);

export const isValidTimeZone = tz => {
  if (!tz || typeof tz !== 'string') return false;
  try {
    Intl.DateTimeFormat('en-US', { timeZone: tz }).format(new Date(0));
    return true;
  } catch {
    return false;
  }
};

export const normalizeTimeZone = tz => {
  if (!tz || typeof tz !== 'string') return '';
  const trimmed = tz.trim();
  if (!trimmed) return '';
  const mapped =
    RAILS_TIMEZONE_TO_IANA[trimmed] ||
    RAILS_TIMEZONE_LOWER_MAP[trimmed.toLowerCase()];
  if (mapped && isValidTimeZone(mapped)) return mapped;
  if (isValidTimeZone(trimmed)) return trimmed;
  return '';
};

export const resolveAccountTimezone = account => {
  const candidates = [
    account?.settings?.reporting_timezone,
    account?.reporting_timezone,
    account?.settings?.timezone,
    account?.custom_attributes?.timezone,
    account?.workspace_working_hours_timezone,
    account?.timezone,
  ];
  const resolved = candidates
    .map(candidate => normalizeTimeZone(candidate))
    .find(Boolean);
  return resolved || '';
};

const parseIsoDateParts = value => {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(String(value || ''))) return null;
  const [year, month, day] = String(value).split('-').map(Number);
  const check = new Date(Date.UTC(year, month - 1, day));
  if (
    check.getUTCFullYear() !== year ||
    check.getUTCMonth() !== month - 1 ||
    check.getUTCDate() !== day
  ) {
    return null;
  }
  return { year, month, day };
};

const formatIsoParts = ({ year, month, day }) =>
  `${String(year).padStart(4, '0')}-${String(month).padStart(2, '0')}-${String(day).padStart(2, '0')}`;

export const shiftIsoDate = (isoDate, deltaDays) => {
  const parts = parseIsoDateParts(isoDate);
  if (!parts) return isoDate;
  const dt = new Date(
    Date.UTC(parts.year, parts.month - 1, parts.day + deltaDays)
  );
  return formatIsoParts({
    year: dt.getUTCFullYear(),
    month: dt.getUTCMonth() + 1,
    day: dt.getUTCDate(),
  });
};

export const diffIsoDays = (fromIso, toIso) => {
  const a = parseIsoDateParts(fromIso);
  const b = parseIsoDateParts(toIso);
  if (!a || !b) return 0;
  const msA = Date.UTC(a.year, a.month - 1, a.day);
  const msB = Date.UTC(b.year, b.month - 1, b.day);
  return Math.round((msB - msA) / 86_400_000);
};

const getIsoDateInTimeZone = (date, timeZone) => {
  const parts = new Intl.DateTimeFormat('en-CA', {
    timeZone,
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
  }).formatToParts(date);
  const map = Object.fromEntries(parts.map(p => [p.type, p.value]));
  return `${map.year}-${map.month}-${map.day}`;
};

const getZonedOffsetMs = (utcMs, timeZone) => {
  const parts = new Intl.DateTimeFormat('en-US', {
    timeZone,
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
    hour: '2-digit',
    minute: '2-digit',
    second: '2-digit',
    hourCycle: 'h23',
  }).formatToParts(new Date(utcMs));
  const map = Object.fromEntries(parts.map(p => [p.type, p.value]));
  const hour = Number(map.hour) === 24 ? 0 : Number(map.hour);
  const asUtc = Date.UTC(
    Number(map.year),
    Number(map.month) - 1,
    Number(map.day),
    hour,
    Number(map.minute),
    Number(map.second)
  );
  return asUtc - utcMs;
};

export const zonedMidnightMs = (isoDate, timeZone) => {
  const parts = parseIsoDateParts(isoDate);
  const resolvedTz = normalizeTimeZone(timeZone);
  if (!parts || !resolvedTz) return NaN;
  const utcGuess = Date.UTC(parts.year, parts.month - 1, parts.day, 0, 0, 0);
  const offset1 = getZonedOffsetMs(utcGuess, resolvedTz);
  const pass1 = utcGuess - offset1;
  const offset2 = getZonedOffsetMs(pass1, resolvedTz);
  let candidate = utcGuess - offset2;
  // Handle DST spring-forward at 00:00 (e.g. America/Santiago 2026-09-06)
  // where 00:00 does not exist and candidate falls back onto the previous local day.
  if (getIsoDateInTimeZone(new Date(candidate), resolvedTz) < isoDate) {
    candidate = pass1;
    while (getIsoDateInTimeZone(new Date(candidate), resolvedTz) < isoDate) {
      candidate += 60_000;
    }
  }
  while (
    getIsoDateInTimeZone(new Date(candidate - 60_000), resolvedTz) === isoDate
  ) {
    candidate -= 60_000;
  }
  return candidate;
};

const parseLocalIsoDate = value => {
  const parts = parseIsoDateParts(value);
  if (!parts) return null;
  return new Date(parts.year, parts.month - 1, parts.day);
};

export const computeReportPeriods = ({
  preset = '30d',
  customFrom = '',
  customTo = '',
  now = new Date(),
  timeZone = '',
} = {}) => {
  const activeTimeZone = normalizeTimeZone(timeZone);

  if (activeTimeZone) {
    const todayIso = getIsoDateInTimeZone(now, activeTimeZone);
    let fromIso = shiftIsoDate(todayIso, -29);
    let toIso = todayIso;

    if (preset === 'today') {
      fromIso = todayIso;
      toIso = todayIso;
    } else if (preset === '7d') {
      fromIso = shiftIsoDate(todayIso, -6);
      toIso = todayIso;
    } else if (preset === 'custom') {
      const parsedFrom = parseIsoDateParts(customFrom)
        ? String(customFrom)
        : shiftIsoDate(todayIso, -29);
      const parsedTo = parseIsoDateParts(customTo)
        ? String(customTo)
        : todayIso;
      const [orderedStart, orderedEnd] =
        parsedFrom <= parsedTo
          ? [parsedFrom, parsedTo]
          : [parsedTo, parsedFrom];
      const rawDays = diffIsoDays(orderedStart, orderedEnd) + 1;
      fromIso = rawDays > 90 ? shiftIsoDate(orderedEnd, -89) : orderedStart;
      toIso = orderedEnd;
    }

    const days = Math.max(1, diffIsoDays(fromIso, toIso) + 1);
    const prevToIso = shiftIsoDate(fromIso, -1);
    const prevFromIso = shiftIsoDate(fromIso, -days);

    const startMs = zonedMidnightMs(fromIso, activeTimeZone);
    const untilExclusiveMs = zonedMidnightMs(
      shiftIsoDate(toIso, 1),
      activeTimeZone
    );
    const endMs = untilExclusiveMs - 1000;
    const prevStartMs = zonedMidnightMs(prevFromIso, activeTimeZone);
    const prevUntilExclusiveMs = startMs;
    const prevEndMs = prevUntilExclusiveMs - 1000;

    return {
      preset,
      days,
      timeZone: activeTimeZone,
      groupBy: days > 45 ? 'week' : 'day',
      since: Math.floor(startMs / 1000),
      until: Math.floor(endMs / 1000),
      untilExclusive: Math.floor(untilExclusiveMs / 1000),
      prevSince: Math.floor(prevStartMs / 1000),
      prevUntil: Math.floor(prevEndMs / 1000),
      prevUntilExclusive: Math.floor(prevUntilExclusiveMs / 1000),
      fromDate: fromIso,
      toDate: toIso,
      prevFromDate: prevFromIso,
      prevToDate: prevToIso,
      startDate: new Date(startMs),
      endDate: new Date(endMs),
      prevStartDate: new Date(prevStartMs),
      prevEndDate: new Date(prevEndMs),
    };
  }

  const todayStart = startOfDay(now);
  let startDate = subDays(todayStart, 29);
  let endDate = endOfDay(now);

  if (preset === 'today') {
    startDate = todayStart;
    endDate = endOfDay(now);
  } else if (preset === '7d') {
    startDate = subDays(todayStart, 6);
    endDate = endOfDay(now);
  } else if (preset === 'custom') {
    const parsedFrom = parseLocalIsoDate(customFrom) || subDays(todayStart, 29);
    const parsedTo = parseLocalIsoDate(customTo) || todayStart;
    const [orderedStart, orderedEnd] =
      parsedFrom <= parsedTo ? [parsedFrom, parsedTo] : [parsedTo, parsedFrom];
    const rawDays =
      Math.round(
        (startOfDay(orderedEnd) - startOfDay(orderedStart)) / 86_400_000
      ) + 1;
    startDate =
      rawDays > 90
        ? startOfDay(subDays(orderedEnd, 89))
        : startOfDay(orderedStart);
    endDate = endOfDay(orderedEnd);
  }

  const days = Math.max(
    1,
    Math.round((startOfDay(endDate) - startOfDay(startDate)) / 86_400_000) + 1
  );
  const prevEndDate = endOfDay(subDays(startDate, 1));
  const prevStartDate = startOfDay(subDays(startDate, days));

  return {
    preset,
    days,
    timeZone: '',
    groupBy: days > 45 ? 'week' : 'day',
    since: Math.floor(startDate.getTime() / 1000),
    until: Math.floor(endDate.getTime() / 1000),
    untilExclusive: Math.floor(endDate.getTime() / 1000) + 1,
    prevSince: Math.floor(prevStartDate.getTime() / 1000),
    prevUntil: Math.floor(prevEndDate.getTime() / 1000),
    prevUntilExclusive: Math.floor(prevEndDate.getTime() / 1000) + 1,
    fromDate: format(startDate, 'yyyy-MM-dd'),
    toDate: format(endDate, 'yyyy-MM-dd'),
    prevFromDate: format(prevStartDate, 'yyyy-MM-dd'),
    prevToDate: format(prevEndDate, 'yyyy-MM-dd'),
    startDate,
    endDate,
    prevStartDate,
    prevEndDate,
  };
};

export const resolveLocaleCode = rawLocale => {
  const normalized = String(rawLocale || 'ru').replace('_', '-');
  const map = { ru: 'ru-RU', kk: 'kk-KZ', en: 'en-US' };
  if (map[normalized]) return map[normalized];
  try {
    return Intl.getCanonicalLocales(normalized)[0] || 'ru-RU';
  } catch {
    return 'ru-RU';
  }
};

export const formatComparisonWindow = (
  prevStartDate,
  prevEndDate,
  localeCode,
  timeZone = ''
) => {
  if (!prevStartDate || !prevEndDate) return '';
  const options = {
    day: 'numeric',
    month: 'short',
    ...(isValidTimeZone(timeZone) ? { timeZone } : {}),
  };
  const fmt = new Intl.DateTimeFormat(localeCode, options);
  const startLabel = fmt.format(prevStartDate);
  const endLabel = fmt.format(prevEndDate);
  return startLabel === endLabel ? startLabel : `${startLabel} – ${endLabel}`;
};

export const formatNumber = (value, localeCode = 'ru-RU') =>
  new Intl.NumberFormat(localeCode).format(
    Math.round(toFiniteNumber(value, 0))
  );

export const formatPercent = (value, localeCode = 'ru-RU') => {
  if (value === null || value === undefined || value === '') return '—';
  const parsed = Number(value);
  if (!Number.isFinite(parsed)) return '—';
  const num = Math.round(parsed * 10) / 10;
  return `${new Intl.NumberFormat(localeCode, {
    maximumFractionDigits: 1,
  }).format(num)}%`;
};

export const formatCurrencyKzt = (amountMajor, localeCode = 'ru-RU') => {
  const num = Math.round(toFiniteNumber(amountMajor, 0));
  return `${new Intl.NumberFormat(localeCode, {
    maximumFractionDigits: 0,
  }).format(num)} ₸`;
};

export const formatMinorCurrency = (
  amountMinor,
  currency = 'KZT',
  localeCode = 'ru-RU'
) => {
  const major = toFiniteNumber(amountMinor, 0) / 100;
  const code = String(currency || 'KZT').toUpperCase();
  if (code === 'KZT') {
    return formatCurrencyKzt(major, localeCode);
  }
  try {
    return new Intl.NumberFormat(localeCode, {
      style: 'currency',
      currency: code,
      maximumFractionDigits: 0,
    }).format(major);
  } catch {
    return `${formatNumber(major, localeCode)} ${code}`;
  }
};

export const formatDurationCompact = (seconds, t) => {
  if (seconds === null || seconds === undefined || seconds === '') return '—';
  const total = Math.round(Number(seconds));
  if (!Number.isFinite(total) || total <= 0) return '—';

  const days = Math.floor(total / 86_400);
  const hours = Math.floor((total % 86_400) / 3600);
  const minutes = Math.floor((total % 3600) / 60);
  const secs = total % 60;

  if (days > 0) {
    return hours > 0
      ? `${days} ${t('REPORTS_V2.UNITS.DAY_SHORT')} ${hours} ${t('REPORTS_V2.UNITS.HOUR_SHORT')}`
      : `${days} ${t('REPORTS_V2.UNITS.DAY_SHORT')}`;
  }
  if (hours > 0) {
    return minutes > 0
      ? `${hours} ${t('REPORTS_V2.UNITS.HOUR_SHORT')} ${minutes} ${t('REPORTS_V2.UNITS.MIN_SHORT')}`
      : `${hours} ${t('REPORTS_V2.UNITS.HOUR_SHORT')}`;
  }
  if (minutes > 0) {
    return `${minutes} ${t('REPORTS_V2.UNITS.MIN_SHORT')}`;
  }
  return `${secs} ${t('REPORTS_V2.UNITS.SEC_SHORT')}`;
};

export const formatDeltaNote = (
  current,
  previous,
  t,
  { isPercentPoint = false, localeCode = 'ru-RU', formatAbsolute = null } = {}
) => {
  const cur = Number(current);
  const prev =
    previous === null || previous === undefined ? NaN : Number(previous);
  if (!Number.isFinite(cur) || !Number.isFinite(prev)) return '';
  if (cur === 0 && prev === 0) return t('REPORTS_V2.DELTA_NO_CHANGE');

  const suffix = t('REPORTS_V2.VS_PREVIOUS_SHORT');
  if (isPercentPoint) {
    const pp = Math.round((cur - prev) * 10) / 10;
    if (Math.abs(pp) < 0.1) return `0% ${suffix}`;
    const ppUnit = t('REPORTS_V2.UNITS.PP_SHORT');
    return pp > 0
      ? `↑ +${pp} ${ppUnit} ${suffix}`
      : `↓ ${pp} ${ppUnit} ${suffix}`;
  }

  if (prev === 0) {
    if (cur === 0) return t('REPORTS_V2.DELTA_NO_CHANGE');
    const absLabel = formatAbsolute
      ? formatAbsolute(Math.abs(cur))
      : new Intl.NumberFormat(localeCode, {
          maximumFractionDigits: 1,
        }).format(Math.abs(cur));
    return cur > 0 ? `↑ +${absLabel} ${suffix}` : `↓ -${absLabel} ${suffix}`;
  }

  const pct = Math.round(((cur - prev) / Math.abs(prev)) * 100);
  if (pct === 0) return `0% ${suffix}`;
  return pct > 0 ? `↑ +${pct}% ${suffix}` : `↓ ${pct}% ${suffix}`;
};

const SOURCE_I18N_MAP = {
  meta_ads: 'META_ADS',
  meta: 'META_ADS',
  ad: 'META_ADS',
  ads: 'META_ADS',
  paid_ad: 'META_ADS',
  explicit_paid_ad: 'META_ADS',
  facebook_ads: 'META_ADS',
  instagram_ads: 'META_ADS',
  whatsapp_ctwa: 'WHATSAPP_CTWA',
  click_to_whatsapp_ad: 'WHATSAPP_CTWA',
  ctwa: 'WHATSAPP_CTWA',
  click_to_direct_ad: 'INSTAGRAM_DIRECT_AD',
  instagram_ctd: 'INSTAGRAM_DIRECT_AD',
  instagram_direct_ad: 'INSTAGRAM_DIRECT_AD',
  click_to_messenger_ad: 'MESSENGER_AD',
  messenger_ad: 'MESSENGER_AD',
  messaging_referral: 'META_POST',
  post: 'META_POST',
  organic_post: 'META_POST',
  story: 'META_POST',
  reel: 'META_POST',
  conversation: 'CONVERSATION',
  chat: 'CONVERSATION',
  dialog: 'CONVERSATION',
  manual: 'MANUAL',
  crm: 'MANUAL',
  ai: 'AI',
  captain: 'AI',
  bot: 'AI',
  lead_form: 'LEAD_FORM',
  web_form: 'LEAD_FORM',
  form: 'LEAD_FORM',
  website: 'WEBSITE',
  whatsapp: 'WHATSAPP',
  whatsapp_cloud: 'WHATSAPP',
  waba: 'WHATSAPP',
  evolution: 'WHATSAPP',
  'channel::whatsapp': 'WHATSAPP',
  'channel::api': 'WHATSAPP',
  instagram: 'INSTAGRAM',
  'channel::instagram': 'INSTAGRAM',
  telegram: 'TELEGRAM',
  'channel::telegram': 'TELEGRAM',
  'channel::telegrampersonal': 'TELEGRAM',
  facebook: 'MESSENGER',
  'channel::facebookpage': 'MESSENGER',
  voice: 'VOICE',
  call: 'VOICE',
  telephony: 'VOICE',
  'channel::voice': 'VOICE',
  medelement: 'MEDELEMENT',
  clinic: 'MEDELEMENT',
  email: 'EMAIL',
  'channel::email': 'EMAIL',
  webwidget: 'WEBSITE',
  'channel::webwidget': 'WEBSITE',
  unknown: 'DIRECT',
  other: 'DIRECT',
  none: 'DIRECT',
  organic: 'DIRECT',
  direct: 'DIRECT',
};

const humanizeRawCode = raw => {
  const cleaned = String(raw || '')
    .replace(/^channel::/i, '')
    .replace(/[_-]+/g, ' ')
    .trim();
  if (!cleaned) return '';
  if (/^[A-Z0-9\s]+$/.test(cleaned) || /^[a-z0-9\s]+$/.test(cleaned)) {
    const lower = cleaned.toLowerCase();
    return lower.charAt(0).toUpperCase() + lower.slice(1);
  }
  return cleaned;
};

export const formatReportSourceLabel = (
  rawSource,
  t,
  { inboxName = '', headline = '' } = {}
) => {
  const raw = String(rawSource || '').trim();
  const normalized = raw.toLowerCase();
  const mappedKey = SOURCE_I18N_MAP[normalized];
  const baseLabel = mappedKey
    ? t(`REPORTS_V2.SOURCES.${mappedKey}`)
    : humanizeRawCode(raw) || t('REPORTS_V2.SOURCES.DIRECT');

  const cleanHeadline = String(headline || '').trim();
  if (
    cleanHeadline &&
    cleanHeadline !== 'Без названия' &&
    cleanHeadline.toLowerCase() !== 'unknown'
  ) {
    return `${baseLabel} · ${cleanHeadline}`;
  }

  const cleanInbox = String(inboxName || '').trim();
  if (
    cleanInbox &&
    (!raw || normalized === 'unknown' || mappedKey === 'DIRECT')
  ) {
    return `${cleanInbox} · ${baseLabel}`;
  }

  return baseLabel;
};

export const clampPercent = value => {
  const num = Number(value);
  if (!Number.isFinite(num)) return 0;
  const rounded = Math.round(num * 10) / 10;
  return Math.min(100, Math.max(0, rounded));
};

export const safePercent = (numerator, denominator) => {
  const num = toFiniteNumber(numerator, 0);
  const den = toFiniteNumber(denominator, 0);
  if (!Number.isFinite(num) || !Number.isFinite(den) || den <= 0) return 0;
  return clampPercent((num / den) * 100);
};

export const formatDeltaBadge = (
  current,
  previous,
  t,
  {
    isPercentPoint = false,
    invert = false,
    localeCode = 'ru-RU',
    formatAbsolute = null,
  } = {}
) => {
  const cur = Number(current);
  const prev =
    previous === null || previous === undefined ? NaN : Number(previous);
  if (!Number.isFinite(cur) || !Number.isFinite(prev)) return null;

  const fmtDec = val =>
    new Intl.NumberFormat(localeCode, { maximumFractionDigits: 1 }).format(val);

  if (isPercentPoint) {
    const diff = Math.round((cur - prev) * 10) / 10;
    if (Math.abs(diff) < 0.1) {
      return { label: `0 ${t('REPORTS_V2.UNITS.PP_SHORT')}`, tone: 'flat' };
    }
    const positive = invert ? diff < 0 : diff > 0;
    const sign = diff > 0 ? '+' : '';
    return {
      label: `${sign}${fmtDec(diff)} ${t('REPORTS_V2.UNITS.PP_SHORT')}`,
      tone: positive ? 'up' : 'down',
    };
  }

  if (cur === 0 && prev === 0) {
    return { label: '0%', tone: 'flat' };
  }
  if (prev === 0) {
    if (cur > 0) {
      const formatted = formatAbsolute ? formatAbsolute(cur) : fmtDec(cur);
      return { label: `+${formatted}`, tone: invert ? 'down' : 'up' };
    }
    if (cur < 0) {
      const formatted = formatAbsolute
        ? formatAbsolute(Math.abs(cur))
        : fmtDec(Math.abs(cur));
      return { label: `-${formatted}`, tone: invert ? 'up' : 'down' };
    }
    return { label: '0%', tone: 'flat' };
  }

  const pct = Math.round(((cur - prev) / Math.abs(prev)) * 1000) / 10;
  if (Math.abs(pct) < 0.1) {
    return { label: '0%', tone: 'flat' };
  }
  const positive = invert ? pct < 0 : pct > 0;
  const sign = pct > 0 ? '+' : '';
  return {
    label: `${sign}${fmtDec(pct)}%`,
    tone: positive ? 'up' : 'down',
  };
};

export const buildCoherentFunnelValues = rawValues => {
  const list = Array.isArray(rawValues) ? rawValues : [];
  const result = [];
  list.forEach((raw, idx) => {
    const val = Math.max(0, Math.round(toFiniteNumber(raw, 0)));
    if (idx === 0) {
      result.push(val);
    } else {
      result.push(Math.min(val, result[idx - 1]));
    }
  });
  return result;
};

export const channelDotColor = (channelType = '', name = '') => {
  const key = `${channelType} ${name}`.toLowerCase();
  if (key.includes('whatsapp') || key.includes('waba')) return '#16A34A';
  if (key.includes('instagram')) return '#E11D48';
  if (
    key.includes('voice') ||
    key.includes('телефон') ||
    key.includes('call') ||
    key.includes('sip') ||
    key.includes('wazo')
  ) {
    return '#2563EB';
  }
  if (key.includes('telegram') || key.includes('web') || key.includes('сайт')) {
    return '#0EA5E9';
  }
  if (key.includes('email') || key.includes('почт')) return '#64748B';
  return '#6352E8';
};

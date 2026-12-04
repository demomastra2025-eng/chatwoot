export const E164_PATTERN = /^\+[1-9]\d{1,14}$/;
export const VOICE_ID_PATTERN = /^[a-zA-Z0-9_-]{1,80}$/;
export const CLOCK_PATTERN = /^(?:[01]\d|2[0-3]):[0-5]\d$/;
export const STATIC_SCRIPT_INTERPOLATION_PATTERN = /\{\{|[%$#]\{/;

export const LEAD_MINUTES_MIN = 15;
export const LEAD_MINUTES_MAX = 1440;
export const RETRY_DELAY_MIN = 15;
export const RETRY_DELAY_MAX = 60;
export const MAX_ATTEMPTS_OPTIONS = [1, 2];
export const MAX_SCRIPT_LENGTH = 500;
export const MAX_ALLOWLIST_SIZE = 100;

export const PILOT_DAYS = [1, 2, 3, 4, 5];
export const PILOT_START = '09:00';
export const PILOT_END = '20:00';
export const PILOT_TIMEZONE = 'Asia/Almaty';

export const LANGUAGES = ['ru', 'kk'];
export const STATS_PERIOD_OPTIONS = [7, 14, 30];
export const DEFAULT_ATTEMPTS_LIMIT = 25;

export const ATTEMPT_STATUSES = [
  'queued',
  'dialing',
  'answered',
  'confirmed',
  'reschedule_requested',
  'answered_no_dtmf',
  'busy',
  'no_answer',
  'network_error',
  'capacity_rejected',
  'dispatch_unknown',
  'stale',
  'cancelled',
  'skipped_quiet_hours',
];

export const ATTEMPT_REASONS = [
  'appointment_not_open',
  'provider_move_open',
  'provider_command_open',
  'missing_recipient',
  'suppressed_contact',
  'ambiguous_phone',
  'number_not_allowlisted',
  'missing_admin_context',
  'whatsapp_decided',
  'waiting_for_whatsapp',
  'provider_not_fresh',
  'pilot_line_occupied',
  'appointment_changed',
  'disabled',
  'outside_calling_hours',
  'dispatch_window_elapsed',
  'retry_window_closed',
  'ari_not_configured',
  'clip_not_ready',
  'media_not_configured',
  'dispatch_context_changed',
  'appointment_or_context_changed',
  'worker_interrupted',
];

export const defaultAutodialerSettings = () => ({
  enabled: false,
  lead_minutes: 120,
  retry_delay_minutes: 15,
  max_attempts: 2,
  concurrency_limit: 1,
  amd_enabled: false,
  allowlisted_numbers: [],
  quiet_hours: {
    days: [...PILOT_DAYS],
    starts_at: PILOT_START,
    ends_at: PILOT_END,
    timezone: PILOT_TIMEZONE,
  },
  voice_id_ru: '',
  voice_id_kk: '',
  script_template_ru: '',
  script_template_kk: '',
  ari_configured: false,
  clips: {
    ru: { status: 'unconfigured' },
    kk: { status: 'unconfigured' },
  },
});

export const normalizeQuietHours = raw => {
  const days = Array.isArray(raw?.days)
    ? raw.days
        .map(day => Number(day))
        .filter(day => Number.isInteger(day) && PILOT_DAYS.includes(day))
        .filter((day, index, list) => list.indexOf(day) === index)
        .sort((a, b) => a - b)
    : [...PILOT_DAYS];

  return {
    days: days.length ? days : [...PILOT_DAYS],
    starts_at:
      typeof raw?.starts_at === 'string' && CLOCK_PATTERN.test(raw.starts_at)
        ? raw.starts_at
        : PILOT_START,
    ends_at:
      typeof raw?.ends_at === 'string' && CLOCK_PATTERN.test(raw.ends_at)
        ? raw.ends_at
        : PILOT_END,
    timezone: raw?.timezone || PILOT_TIMEZONE,
  };
};

export const normalizeAutodialerSettings = payload => {
  const defaults = defaultAutodialerSettings();
  if (!payload || typeof payload !== 'object') {
    return defaults;
  }

  const allowlisted = Array.isArray(payload.allowlisted_numbers)
    ? payload.allowlisted_numbers
        .map(item => String(item || '').trim())
        .filter(Boolean)
    : [];

  return {
    enabled: Boolean(payload.enabled),
    lead_minutes: Number.isFinite(Number(payload.lead_minutes))
      ? Number(payload.lead_minutes)
      : defaults.lead_minutes,
    retry_delay_minutes: Number.isFinite(Number(payload.retry_delay_minutes))
      ? Number(payload.retry_delay_minutes)
      : defaults.retry_delay_minutes,
    max_attempts: MAX_ATTEMPTS_OPTIONS.includes(Number(payload.max_attempts))
      ? Number(payload.max_attempts)
      : defaults.max_attempts,
    concurrency_limit: Number(payload.concurrency_limit) || 1,
    amd_enabled: Boolean(payload.amd_enabled),
    allowlisted_numbers: allowlisted,
    quiet_hours: normalizeQuietHours(payload.quiet_hours),
    voice_id_ru: payload.voice_id_ru || '',
    voice_id_kk: payload.voice_id_kk || '',
    script_template_ru: payload.script_template_ru || '',
    script_template_kk: payload.script_template_kk || '',
    ari_configured: Boolean(payload.ari_configured),
    clips: {
      ru: payload.clips?.ru || { status: 'unconfigured' },
      kk: payload.clips?.kk || { status: 'unconfigured' },
    },
  };
};

export const buildPatchPayload = form => {
  const days = [...(form.quiet_hours?.days || [])]
    .map(Number)
    .filter(day => Number.isInteger(day) && PILOT_DAYS.includes(day))
    .sort((a, b) => a - b);

  return {
    enabled: Boolean(form.enabled),
    lead_minutes: Number(form.lead_minutes),
    retry_delay_minutes: Number(form.retry_delay_minutes),
    max_attempts: Number(form.max_attempts),
    allowlisted_numbers: [...(form.allowlisted_numbers || [])],
    quiet_hours: {
      days,
      starts_at: String(form.quiet_hours?.starts_at || PILOT_START),
      ends_at: String(form.quiet_hours?.ends_at || PILOT_END),
      timezone: form.quiet_hours?.timezone || PILOT_TIMEZONE,
    },
    voice_id_ru: String(form.voice_id_ru || '').trim() || null,
    voice_id_kk: String(form.voice_id_kk || '').trim() || null,
    script_template_ru: String(form.script_template_ru || '').trim() || null,
    script_template_kk: String(form.script_template_kk || '').trim() || null,
  };
};

export const validateLanguageFields = (voiceId, scriptText) => {
  const errors = {};
  const trimmedVoice = String(voiceId || '').trim();
  const trimmedScript = String(scriptText || '').trim();

  if (trimmedVoice && !VOICE_ID_PATTERN.test(trimmedVoice)) {
    errors.voiceId = 'invalidVoiceId';
  }
  if (trimmedScript.length > MAX_SCRIPT_LENGTH) {
    errors.script = 'scriptTooLong';
  } else if (
    trimmedScript &&
    STATIC_SCRIPT_INTERPOLATION_PATTERN.test(trimmedScript)
  ) {
    errors.script = 'scriptInterpolationForbidden';
  }

  return errors;
};

export const validateAutodialerForm = form => {
  const errors = {};
  const leadMinutes = Number(form.lead_minutes);
  const retryDelay = Number(form.retry_delay_minutes);
  const maxAttempts = Number(form.max_attempts);

  if (
    !Number.isInteger(leadMinutes) ||
    leadMinutes < LEAD_MINUTES_MIN ||
    leadMinutes > LEAD_MINUTES_MAX
  ) {
    errors.lead_minutes = 'leadMinutesRange';
  }

  if (
    !Number.isInteger(retryDelay) ||
    retryDelay < RETRY_DELAY_MIN ||
    retryDelay > RETRY_DELAY_MAX
  ) {
    errors.retry_delay_minutes = 'retryDelayRange';
  }

  if (!MAX_ATTEMPTS_OPTIONS.includes(maxAttempts)) {
    errors.max_attempts = 'maxAttemptsRange';
  }

  const days = form.quiet_hours?.days || [];
  if (
    !Array.isArray(days) ||
    days.length === 0 ||
    !days.every(
      day => Number.isInteger(Number(day)) && PILOT_DAYS.includes(Number(day))
    )
  ) {
    errors.quiet_hours_days = 'quietHoursDaysRequired';
  }

  const startsAt = String(form.quiet_hours?.starts_at || '');
  const endsAt = String(form.quiet_hours?.ends_at || '');
  if (
    !CLOCK_PATTERN.test(startsAt) ||
    !CLOCK_PATTERN.test(endsAt) ||
    startsAt < PILOT_START ||
    endsAt > PILOT_END ||
    startsAt >= endsAt
  ) {
    errors.quiet_hours_time = 'quietHoursWindowInvalid';
  }

  const allowlist = form.allowlisted_numbers || [];
  if (
    !Array.isArray(allowlist) ||
    allowlist.length > MAX_ALLOWLIST_SIZE ||
    allowlist.some(number => !E164_PATTERN.test(String(number)))
  ) {
    errors.allowlisted_numbers = 'allowlistInvalid';
  }

  const ruErrors = validateLanguageFields(
    form.voice_id_ru,
    form.script_template_ru
  );
  if (ruErrors.voiceId) errors.voice_id_ru = ruErrors.voiceId;
  if (ruErrors.script) errors.script_template_ru = ruErrors.script;

  const kkErrors = validateLanguageFields(
    form.voice_id_kk,
    form.script_template_kk
  );
  if (kkErrors.voiceId) errors.voice_id_kk = kkErrors.voiceId;
  if (kkErrors.script) errors.script_template_kk = kkErrors.script;

  return errors;
};

export const formatDurationSeconds = durationMs => {
  const numeric = Number(durationMs);
  if (!Number.isFinite(numeric) || numeric <= 0) {
    return null;
  }
  return (numeric / 1000).toFixed(1);
};

const LOCALE_INTL_MAP = {
  ru: 'ru-RU',
  kk: 'kk-KZ',
  en: 'en-US',
};

const resolveIntlLocale = locale => {
  const raw = String(locale || '').trim();
  if (!raw) return 'ru-RU';
  const normalized = raw.replace(/_/g, '-');
  if (normalized.includes('-')) return normalized;
  return LOCALE_INTL_MAP[normalized.toLowerCase()] || normalized;
};

export const formatAlmatyDateTime = (isoValue, locale = 'ru-RU') => {
  if (!isoValue) return '—';
  const date = new Date(isoValue);
  if (Number.isNaN(date.getTime())) return '—';
  const intlLocale = resolveIntlLocale(locale);
  try {
    return new Intl.DateTimeFormat(intlLocale, {
      timeZone: PILOT_TIMEZONE,
      day: '2-digit',
      month: '2-digit',
      hour: '2-digit',
      minute: '2-digit',
    }).format(date);
  } catch (error) {
    return date.toISOString().slice(0, 16).replace('T', ' ');
  }
};

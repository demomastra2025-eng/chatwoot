<script setup>
import { computed, onMounted, reactive, ref } from 'vue';
import { useI18n } from 'vue-i18n';
import { useAlert } from 'dashboard/composables';
import AutodialerAPI from 'dashboard/api/telephony/autodialer';
import Button from 'dashboard/components-next/button/Button.vue';
import Switch from 'dashboard/components-next/switch/Switch.vue';
import AutodialerAllowlistEditor from './AutodialerAllowlistEditor.vue';
import AutodialerVoiceClipCard from './AutodialerVoiceClipCard.vue';
import AutodialerAttemptsPanel from './AutodialerAttemptsPanel.vue';
import {
  LEAD_MINUTES_MAX,
  LEAD_MINUTES_MIN,
  MAX_ATTEMPTS_OPTIONS,
  MAX_ALLOWLIST_SIZE,
  PILOT_DAYS,
  PILOT_END,
  PILOT_START,
  RETRY_DELAY_MAX,
  RETRY_DELAY_MIN,
  buildPatchPayload,
  defaultAutodialerSettings,
  normalizeAutodialerSettings,
  validateAutodialerForm,
  validateLanguageFields,
} from './constants';

const { t } = useI18n();

const isLoading = ref(true);
const isSaving = ref(false);
const loadError = ref('');
const isFeatureForbidden = ref(false);
const formError = ref('');
const validationErrors = ref({});

const form = reactive(defaultAutodialerSettings());
const savedSnapshot = ref(defaultAutodialerSettings());

const refreshingClip = reactive({
  ru: false,
  kk: false,
});

const clipErrors = reactive({
  ru: '',
  kk: '',
});

const applySettingsPayload = payload => {
  const normalized = normalizeAutodialerSettings(payload);
  Object.assign(form, {
    ...normalized,
    allowlisted_numbers: [...normalized.allowlisted_numbers],
    quiet_hours: {
      ...normalized.quiet_hours,
      days: [...normalized.quiet_hours.days],
    },
    clips: {
      ru: { ...normalized.clips.ru },
      kk: { ...normalized.clips.kk },
    },
  });
  savedSnapshot.value = normalizeAutodialerSettings(payload);
};

const isAnyClipRefreshing = computed(
  () => refreshingClip.ru || refreshingClip.kk
);

const isDirty = computed(
  () =>
    JSON.stringify(buildPatchPayload(form)) !==
    JSON.stringify(buildPatchPayload(savedSnapshot.value))
);

const isLanguageDirty = language => {
  const voiceKey = `voice_id_${language}`;
  const scriptKey = `script_template_${language}`;
  return (
    String(form[voiceKey] || '').trim() !==
      String(savedSnapshot.value[voiceKey] || '').trim() ||
    String(form[scriptKey] || '').trim() !==
      String(savedSnapshot.value[scriptKey] || '').trim()
  );
};

const weekdayLabel = day => {
  const map = {
    1: t('TELEPHONY_SETTINGS.AUTODIALER.SCHEDULE.DAYS.MON'),
    2: t('TELEPHONY_SETTINGS.AUTODIALER.SCHEDULE.DAYS.TUE'),
    3: t('TELEPHONY_SETTINGS.AUTODIALER.SCHEDULE.DAYS.WED'),
    4: t('TELEPHONY_SETTINGS.AUTODIALER.SCHEDULE.DAYS.THU'),
    5: t('TELEPHONY_SETTINGS.AUTODIALER.SCHEDULE.DAYS.FRI'),
  };
  return map[day] || String(day);
};

const toggleWeekday = day => {
  const current = form.quiet_hours.days || [];
  if (current.includes(day)) {
    if (current.length <= 1) return;
    form.quiet_hours.days = current.filter(item => item !== day);
  } else {
    form.quiet_hours.days = [...current, day].sort((a, b) => a - b);
  }
};

const resetForm = () => {
  if (isSaving.value || isAnyClipRefreshing.value) return;
  applySettingsPayload(savedSnapshot.value);
  validationErrors.value = {};
  formError.value = '';
  clipErrors.ru = '';
  clipErrors.kk = '';
};

const loadSettings = async () => {
  isLoading.value = true;
  loadError.value = '';
  isFeatureForbidden.value = false;
  try {
    const payload = await AutodialerAPI.getSettings();
    applySettingsPayload(payload);
  } catch (error) {
    const status = error?.response?.status;
    if (status === 403) {
      isFeatureForbidden.value = true;
      loadError.value = t(
        'TELEPHONY_SETTINGS.AUTODIALER.ERRORS.FEATURE_DISABLED'
      );
    } else {
      loadError.value =
        error?.response?.data?.error ||
        t('TELEPHONY_SETTINGS.AUTODIALER.ERRORS.LOAD_FAILED');
    }
  } finally {
    isLoading.value = false;
  }
};

const validationMessage = code => {
  switch (code) {
    case 'leadMinutesRange':
      return t('TELEPHONY_SETTINGS.AUTODIALER.VALIDATION.LEAD_MINUTES', {
        min: LEAD_MINUTES_MIN,
        max: LEAD_MINUTES_MAX,
      });
    case 'retryDelayRange':
      return t('TELEPHONY_SETTINGS.AUTODIALER.VALIDATION.RETRY_DELAY', {
        min: RETRY_DELAY_MIN,
        max: RETRY_DELAY_MAX,
      });
    case 'maxAttemptsRange':
      return t('TELEPHONY_SETTINGS.AUTODIALER.VALIDATION.MAX_ATTEMPTS');
    case 'quietHoursDaysRequired':
      return t('TELEPHONY_SETTINGS.AUTODIALER.VALIDATION.QUIET_HOURS_DAYS');
    case 'quietHoursWindowInvalid':
      return t('TELEPHONY_SETTINGS.AUTODIALER.VALIDATION.QUIET_HOURS_TIME', {
        start: PILOT_START,
        end: PILOT_END,
      });
    case 'allowlistInvalid':
      return t('TELEPHONY_SETTINGS.AUTODIALER.VALIDATION.ALLOWLIST', {
        max: MAX_ALLOWLIST_SIZE,
      });
    default:
      return '';
  }
};

const saveSettings = async () => {
  if (isSaving.value || isAnyClipRefreshing.value) return;
  formError.value = '';
  const errors = validateAutodialerForm(form);
  validationErrors.value = errors;
  if (Object.keys(errors).length > 0) {
    formError.value = t('TELEPHONY_SETTINGS.AUTODIALER.ERRORS.FIX_FORM');
    return;
  }

  isSaving.value = true;
  try {
    const payload = buildPatchPayload(form);
    const updated = await AutodialerAPI.updateSettings(payload);
    applySettingsPayload(updated);
    clipErrors.ru = '';
    clipErrors.kk = '';
    useAlert(t('TELEPHONY_SETTINGS.AUTODIALER.SAVE_SUCCESS'));
  } catch (error) {
    const serverError =
      error?.response?.data?.error ||
      t('TELEPHONY_SETTINGS.AUTODIALER.ERRORS.SAVE_FAILED');
    formError.value = serverError;
    useAlert(serverError);
  } finally {
    isSaving.value = false;
  }
};

const handleRefreshClip = async language => {
  if (isSaving.value || refreshingClip[language]) return;
  clipErrors[language] = '';
  const voiceKey = `voice_id_${language}`;
  const scriptKey = `script_template_${language}`;
  const voiceValue = String(form[voiceKey] || '').trim();
  const scriptValue = String(form[scriptKey] || '').trim();

  if (!voiceValue || !scriptValue) {
    clipErrors[language] = t(
      'TELEPHONY_SETTINGS.AUTODIALER.CLIPS.REQUIRE_VOICE_AND_SCRIPT'
    );
    return;
  }

  const langValidation = validateLanguageFields(voiceValue, scriptValue);
  if (Object.keys(langValidation).length > 0) {
    clipErrors[language] = t('TELEPHONY_SETTINGS.AUTODIALER.ERRORS.FIX_FORM');
    return;
  }

  refreshingClip[language] = true;
  try {
    if (isLanguageDirty(language)) {
      const updated = await AutodialerAPI.updateSettings({
        [voiceKey]: voiceValue,
        [scriptKey]: scriptValue,
      });
      savedSnapshot.value = normalizeAutodialerSettings(updated);
      form.clips[language] = {
        ...(updated?.clips?.[language] || { status: 'missing' }),
      };
    }

    const metadata = await AutodialerAPI.refreshClip(language);
    const readyClip = {
      ...(metadata || {}),
      status: 'ready',
    };
    form.clips[language] = readyClip;
    savedSnapshot.value = {
      ...savedSnapshot.value,
      clips: {
        ...savedSnapshot.value.clips,
        [language]: { ...readyClip },
      },
    };
    useAlert(t('TELEPHONY_SETTINGS.AUTODIALER.CLIPS.REFRESH_SUCCESS'));
  } catch (error) {
    const status = error?.response?.status;
    const code = error?.response?.data?.code;
    if (status === 503 || code === 'SYNTHESIS_UNAVAILABLE') {
      clipErrors[language] = t(
        'TELEPHONY_SETTINGS.AUTODIALER.CLIPS.SYNTHESIS_UNAVAILABLE'
      );
    } else {
      clipErrors[language] =
        error?.response?.data?.error ||
        t('TELEPHONY_SETTINGS.AUTODIALER.CLIPS.REFRESH_ERROR');
    }
    useAlert(clipErrors[language]);
  } finally {
    refreshingClip[language] = false;
  }
};

onMounted(() => {
  loadSettings();
});
</script>

<template>
  <div data-testid="telephony-autodialer-section" class="flex flex-col gap-6">
    <div
      v-if="isLoading"
      data-testid="autodialer-loading"
      class="rounded-2xl border border-n-weak bg-n-solid-1 p-6 text-sm text-n-slate-11"
    >
      {{ t('TELEPHONY_SETTINGS.AUTODIALER.LOADING') }}
    </div>

    <div
      v-else-if="loadError"
      data-testid="autodialer-load-error"
      class="flex flex-col gap-4 rounded-2xl border border-n-ruby-6 bg-n-ruby-3 p-6"
      role="alert"
    >
      <p class="m-0 text-sm font-medium text-n-ruby-11">
        {{ loadError }}
      </p>
      <div v-if="!isFeatureForbidden">
        <Button
          type="button"
          sm
          faded
          ruby
          :label="t('TELEPHONY_SETTINGS.AUTODIALER.RETRY_LOAD')"
          @click="loadSettings"
        />
      </div>
    </div>

    <template v-else>
      <form
        class="flex flex-col gap-6"
        novalidate
        @submit.prevent="saveSettings"
      >
        <section
          data-testid="autodialer-status-card"
          class="flex flex-col gap-6 rounded-2xl border border-n-weak bg-n-solid-1 p-4 sm:p-6"
        >
          <div
            class="flex flex-col gap-4 border-b border-n-weak pb-5 sm:flex-row sm:items-start sm:justify-between"
          >
            <div class="flex flex-col gap-2 min-w-0">
              <div class="flex flex-wrap items-center gap-2.5">
                <h2
                  class="m-0 text-base font-semibold tracking-tight text-n-slate-12"
                >
                  {{ t('TELEPHONY_SETTINGS.AUTODIALER.HEADER_TITLE') }}
                </h2>
                <span
                  data-testid="autodialer-enabled-badge"
                  class="inline-flex items-center gap-1.5 rounded-full border px-2.5 py-0.5 text-xs font-medium"
                  :class="
                    form.enabled
                      ? 'border-n-teal-6 bg-n-teal-3 text-n-teal-11'
                      : 'border-n-weak bg-n-alpha-2 text-n-slate-11'
                  "
                >
                  <span
                    class="size-1.5 rounded-full"
                    :class="form.enabled ? 'bg-n-teal-9' : 'bg-n-slate-8'"
                  />
                  {{
                    form.enabled
                      ? t('TELEPHONY_SETTINGS.AUTODIALER.STATUS_ON')
                      : t('TELEPHONY_SETTINGS.AUTODIALER.STATUS_OFF')
                  }}
                </span>
              </div>
              <p class="m-0 text-sm text-n-slate-11">
                {{ t('TELEPHONY_SETTINGS.AUTODIALER.HEADER_DESCRIPTION') }}
              </p>
            </div>

            <div class="flex items-center gap-3 self-start shrink-0 pt-0.5">
              <span class="text-xs font-medium text-n-slate-11">
                {{ t('TELEPHONY_SETTINGS.AUTODIALER.ENABLE_LABEL') }}
              </span>
              <Switch
                v-model="form.enabled"
                data-testid="autodialer-enabled-switch"
                :aria-label="t('TELEPHONY_SETTINGS.AUTODIALER.ENABLE_LABEL')"
                :disabled="isSaving"
              />
            </div>
          </div>

          <div
            data-testid="autodialer-pilot-badges"
            class="flex flex-wrap items-center gap-2"
          >
            <span
              data-testid="autodialer-ari-status"
              class="inline-flex items-center gap-1.5 rounded-lg border px-3 py-1.5 text-xs font-medium"
              :class="
                form.ari_configured
                  ? 'border-n-teal-6 bg-n-teal-3 text-n-teal-11'
                  : 'border-n-amber-6 bg-n-amber-3 text-n-amber-11'
              "
            >
              <span
                class="size-1.5 rounded-full"
                :class="form.ari_configured ? 'bg-n-teal-9' : 'bg-n-amber-9'"
              />
              {{
                form.ari_configured
                  ? t('TELEPHONY_SETTINGS.AUTODIALER.PILOT.ARI_CONFIGURED')
                  : t('TELEPHONY_SETTINGS.AUTODIALER.PILOT.ARI_NOT_CONFIGURED')
              }}
            </span>

            <span
              data-testid="autodialer-concurrency-status"
              class="inline-flex items-center gap-1.5 rounded-lg border border-n-weak bg-n-alpha-1 px-3 py-1.5 text-xs font-medium tabular-nums text-n-slate-11"
            >
              <span class="i-lucide-phone-outgoing size-3.5 text-n-slate-10" />
              {{
                t('TELEPHONY_SETTINGS.AUTODIALER.PILOT.CONCURRENCY_LIMIT', {
                  limit: form.concurrency_limit,
                })
              }}
            </span>

            <span
              data-testid="autodialer-amd-status"
              class="inline-flex items-center gap-1.5 rounded-lg border border-n-weak bg-n-alpha-1 px-3 py-1.5 text-xs font-medium text-n-slate-11"
            >
              <span class="i-lucide-shield-check size-3.5 text-n-slate-10" />
              {{
                form.amd_enabled
                  ? t('TELEPHONY_SETTINGS.AUTODIALER.PILOT.AMD_ON')
                  : t('TELEPHONY_SETTINGS.AUTODIALER.PILOT.AMD_OFF')
              }}
            </span>
          </div>

          <div
            v-if="form.enabled && !form.ari_configured"
            data-testid="autodialer-ari-warning"
            class="rounded-xl border border-n-amber-6 bg-n-amber-3 px-4 py-3 text-xs text-n-amber-11"
          >
            {{ t('TELEPHONY_SETTINGS.AUTODIALER.PILOT.ARI_WARNING') }}
          </div>

          <div class="border-t border-n-weak pt-5">
            <AutodialerAllowlistEditor
              v-model="form.allowlisted_numbers"
              :disabled="isSaving"
              :error-message="
                validationMessage(validationErrors.allowlisted_numbers)
              "
            />
          </div>
        </section>

        <section
          data-testid="autodialer-schedule-card"
          class="flex flex-col gap-6 rounded-2xl border border-n-weak bg-n-solid-1 p-4 sm:p-6"
        >
          <div class="flex flex-col gap-2 border-b border-n-weak pb-4">
            <h2
              class="m-0 text-base font-semibold tracking-tight text-n-slate-12"
            >
              {{ t('TELEPHONY_SETTINGS.AUTODIALER.SCHEDULE.TITLE') }}
            </h2>
            <p class="m-0 text-sm text-n-slate-11">
              {{ t('TELEPHONY_SETTINGS.AUTODIALER.SCHEDULE.SUBTITLE') }}
            </p>
          </div>

          <div class="grid grid-cols-1 gap-4 sm:grid-cols-3">
            <div class="flex min-w-0 flex-col gap-2">
              <label
                for="autodialer-lead-minutes"
                class="text-xs font-medium text-n-slate-12"
              >
                {{
                  t('TELEPHONY_SETTINGS.AUTODIALER.SCHEDULE.LEAD_MINUTES_LABEL')
                }}
              </label>
              <input
                id="autodialer-lead-minutes"
                v-model.number="form.lead_minutes"
                type="number"
                :min="LEAD_MINUTES_MIN"
                :max="LEAD_MINUTES_MAX"
                step="1"
                :disabled="isSaving"
                data-testid="autodialer-lead-minutes"
                class="h-10 w-full rounded-lg border bg-n-background px-3 text-sm tabular-nums text-n-slate-12 transition-colors duration-150 ease-out focus:border-n-brand focus:outline-none disabled:opacity-60"
                :class="
                  validationErrors.lead_minutes
                    ? 'border-n-ruby-8'
                    : 'border-n-weak'
                "
              />
              <p
                v-if="validationErrors.lead_minutes"
                data-testid="autodialer-lead-minutes-error"
                class="m-0 text-xs text-n-ruby-11"
                role="alert"
              >
                {{ validationMessage(validationErrors.lead_minutes) }}
              </p>
              <p v-else class="m-0 text-xs text-n-slate-10">
                {{
                  t('TELEPHONY_SETTINGS.AUTODIALER.SCHEDULE.LEAD_MINUTES_HINT')
                }}
              </p>
            </div>

            <div class="flex min-w-0 flex-col gap-2">
              <label
                for="autodialer-retry-delay"
                class="text-xs font-medium text-n-slate-12"
              >
                {{
                  t('TELEPHONY_SETTINGS.AUTODIALER.SCHEDULE.RETRY_DELAY_LABEL')
                }}
              </label>
              <input
                id="autodialer-retry-delay"
                v-model.number="form.retry_delay_minutes"
                type="number"
                :min="RETRY_DELAY_MIN"
                :max="RETRY_DELAY_MAX"
                step="1"
                :disabled="isSaving"
                data-testid="autodialer-retry-delay"
                class="h-10 w-full rounded-lg border bg-n-background px-3 text-sm tabular-nums text-n-slate-12 transition-colors duration-150 ease-out focus:border-n-brand focus:outline-none disabled:opacity-60"
                :class="
                  validationErrors.retry_delay_minutes
                    ? 'border-n-ruby-8'
                    : 'border-n-weak'
                "
              />
              <p
                v-if="validationErrors.retry_delay_minutes"
                data-testid="autodialer-retry-delay-error"
                class="m-0 text-xs text-n-ruby-11"
                role="alert"
              >
                {{ validationMessage(validationErrors.retry_delay_minutes) }}
              </p>
              <p v-else class="m-0 text-xs text-n-slate-10">
                {{
                  t('TELEPHONY_SETTINGS.AUTODIALER.SCHEDULE.RETRY_DELAY_HINT')
                }}
              </p>
            </div>

            <div class="flex min-w-0 flex-col gap-2">
              <span class="text-xs font-medium text-n-slate-12">
                {{
                  t('TELEPHONY_SETTINGS.AUTODIALER.SCHEDULE.MAX_ATTEMPTS_LABEL')
                }}
              </span>
              <div
                class="grid h-10 grid-cols-2 rounded-lg border border-n-weak bg-n-alpha-1 p-1"
                role="group"
                :aria-label="
                  t('TELEPHONY_SETTINGS.AUTODIALER.SCHEDULE.MAX_ATTEMPTS_LABEL')
                "
              >
                <button
                  v-for="attemptsOption in MAX_ATTEMPTS_OPTIONS"
                  :key="attemptsOption"
                  type="button"
                  :aria-pressed="form.max_attempts === attemptsOption"
                  :disabled="isSaving"
                  :data-testid="`autodialer-max-attempts-${attemptsOption}`"
                  class="rounded-md text-sm font-medium tabular-nums transition-all duration-150 ease-out active:scale-[0.97]"
                  :class="
                    form.max_attempts === attemptsOption
                      ? 'bg-n-solid-2 text-n-slate-12 shadow-sm'
                      : 'text-n-slate-11 hover:text-n-slate-12'
                  "
                  @click="form.max_attempts = attemptsOption"
                >
                  {{ attemptsOption }}
                </button>
              </div>
              <p class="m-0 text-xs text-n-slate-10">
                {{
                  t('TELEPHONY_SETTINGS.AUTODIALER.SCHEDULE.MAX_ATTEMPTS_HINT')
                }}
              </p>
            </div>
          </div>

          <div
            class="flex flex-col gap-4 border-t border-n-weak pt-5"
            data-testid="autodialer-quiet-hours"
          >
            <div class="flex flex-wrap items-center justify-between gap-2">
              <div class="flex flex-col gap-1">
                <span class="text-sm font-medium text-n-slate-12">
                  {{ t('TELEPHONY_SETTINGS.AUTODIALER.SCHEDULE.WINDOW_TITLE') }}
                </span>
                <p class="m-0 text-xs text-n-slate-11">
                  {{ t('TELEPHONY_SETTINGS.AUTODIALER.SCHEDULE.WINDOW_HINT') }}
                </p>
              </div>
              <span
                data-testid="autodialer-timezone-badge"
                class="inline-flex items-center gap-1.5 rounded-lg border border-n-weak bg-n-alpha-1 px-2.5 py-1 font-mono text-xs text-n-slate-11"
              >
                <span class="i-lucide-clock size-3.5 text-n-slate-10" />
                {{ form.quiet_hours.timezone }}
              </span>
            </div>

            <div
              class="flex flex-col gap-4 md:flex-row md:items-end md:justify-between"
            >
              <div class="flex flex-col gap-2">
                <span class="text-xs font-medium text-n-slate-12">
                  {{
                    t('TELEPHONY_SETTINGS.AUTODIALER.SCHEDULE.WEEKDAYS_LABEL')
                  }}
                </span>
                <div class="flex flex-wrap gap-1.5">
                  <button
                    v-for="day in PILOT_DAYS"
                    :key="day"
                    type="button"
                    :disabled="isSaving"
                    :data-testid="`autodialer-day-${day}`"
                    :aria-pressed="form.quiet_hours.days.includes(day)"
                    class="h-9 min-w-[44px] rounded-lg border px-3 text-xs font-medium transition-all duration-150 ease-out active:scale-[0.97]"
                    :class="
                      form.quiet_hours.days.includes(day)
                        ? 'border-n-brand bg-n-brand/10 text-n-slate-12'
                        : 'border-n-weak bg-n-background text-n-slate-11 hover:border-n-strong'
                    "
                    @click="toggleWeekday(day)"
                  >
                    {{ weekdayLabel(day) }}
                  </button>
                </div>
                <p
                  v-if="validationErrors.quiet_hours_days"
                  data-testid="autodialer-days-error"
                  class="m-0 text-xs text-n-ruby-11"
                  role="alert"
                >
                  {{ validationMessage(validationErrors.quiet_hours_days) }}
                </p>
              </div>

              <div class="grid grid-cols-2 gap-3 sm:w-72">
                <div class="flex min-w-0 flex-col gap-2">
                  <label
                    for="autodialer-starts-at"
                    class="text-xs font-medium text-n-slate-12"
                  >
                    {{
                      t(
                        'TELEPHONY_SETTINGS.AUTODIALER.SCHEDULE.STARTS_AT_LABEL'
                      )
                    }}
                  </label>
                  <input
                    id="autodialer-starts-at"
                    v-model="form.quiet_hours.starts_at"
                    type="time"
                    :min="PILOT_START"
                    :max="PILOT_END"
                    :disabled="isSaving"
                    data-testid="autodialer-starts-at"
                    class="h-9 w-full rounded-lg border bg-n-background px-2.5 font-mono text-sm tabular-nums text-n-slate-12 transition-colors duration-150 ease-out focus:border-n-brand focus:outline-none disabled:opacity-60"
                    :class="
                      validationErrors.quiet_hours_time
                        ? 'border-n-ruby-8'
                        : 'border-n-weak'
                    "
                  />
                </div>
                <div class="flex min-w-0 flex-col gap-2">
                  <label
                    for="autodialer-ends-at"
                    class="text-xs font-medium text-n-slate-12"
                  >
                    {{
                      t('TELEPHONY_SETTINGS.AUTODIALER.SCHEDULE.ENDS_AT_LABEL')
                    }}
                  </label>
                  <input
                    id="autodialer-ends-at"
                    v-model="form.quiet_hours.ends_at"
                    type="time"
                    :min="PILOT_START"
                    :max="PILOT_END"
                    :disabled="isSaving"
                    data-testid="autodialer-ends-at"
                    class="h-9 w-full rounded-lg border bg-n-background px-2.5 font-mono text-sm tabular-nums text-n-slate-12 transition-colors duration-150 ease-out focus:border-n-brand focus:outline-none disabled:opacity-60"
                    :class="
                      validationErrors.quiet_hours_time
                        ? 'border-n-ruby-8'
                        : 'border-n-weak'
                    "
                  />
                </div>
              </div>
            </div>

            <p
              v-if="validationErrors.quiet_hours_time"
              data-testid="autodialer-time-error"
              class="m-0 text-xs text-n-ruby-11"
              role="alert"
            >
              {{ validationMessage(validationErrors.quiet_hours_time) }}
            </p>
          </div>
        </section>

        <section
          data-testid="autodialer-clips-section"
          class="flex flex-col gap-4"
        >
          <div class="flex flex-col gap-1 px-1">
            <h2
              class="m-0 text-base font-semibold tracking-tight text-n-slate-12"
            >
              {{ t('TELEPHONY_SETTINGS.AUTODIALER.CLIPS.SECTION_TITLE') }}
            </h2>
            <p class="m-0 text-sm text-n-slate-11">
              {{ t('TELEPHONY_SETTINGS.AUTODIALER.CLIPS.SECTION_SUBTITLE') }}
            </p>
          </div>

          <div class="grid grid-cols-1 gap-4 lg:grid-cols-2">
            <AutodialerVoiceClipCard
              language="ru"
              :voice-id="form.voice_id_ru"
              :script-template="form.script_template_ru"
              :clip="form.clips.ru"
              :is-refreshing="refreshingClip.ru"
              :refresh-error="clipErrors.ru"
              :disabled="isSaving"
              :is-dirty="isLanguageDirty('ru')"
              @update:voice-id="form.voice_id_ru = $event"
              @update:script-template="form.script_template_ru = $event"
              @refresh="handleRefreshClip"
            />

            <AutodialerVoiceClipCard
              language="kk"
              :voice-id="form.voice_id_kk"
              :script-template="form.script_template_kk"
              :clip="form.clips.kk"
              :is-refreshing="refreshingClip.kk"
              :refresh-error="clipErrors.kk"
              :disabled="isSaving"
              :is-dirty="isLanguageDirty('kk')"
              @update:voice-id="form.voice_id_kk = $event"
              @update:script-template="form.script_template_kk = $event"
              @refresh="handleRefreshClip"
            />
          </div>
        </section>

        <div
          v-if="formError"
          data-testid="autodialer-form-error"
          class="rounded-xl border border-n-ruby-6 bg-n-ruby-3 px-4 py-3 text-sm text-n-ruby-11"
          role="alert"
        >
          {{ formError }}
        </div>

        <div
          class="flex flex-col gap-3 rounded-2xl border border-n-weak bg-n-solid-1 px-4 py-3.5 sm:flex-row sm:items-center sm:justify-between sm:px-6"
        >
          <span class="text-xs text-n-slate-11">
            {{
              isDirty
                ? t('TELEPHONY_SETTINGS.AUTODIALER.UNSAVED_CHANGES')
                : t('TELEPHONY_SETTINGS.AUTODIALER.ALL_SAVED')
            }}
          </span>

          <div class="flex flex-wrap items-center gap-2">
            <Button
              v-if="isDirty"
              type="button"
              sm
              faded
              slate
              :disabled="isSaving || isAnyClipRefreshing"
              data-testid="autodialer-reset-button"
              :label="t('TELEPHONY_SETTINGS.AUTODIALER.RESET_BUTTON')"
              @click="resetForm"
            />
            <Button
              type="submit"
              :is-loading="isSaving"
              :disabled="isSaving || isAnyClipRefreshing"
              data-testid="autodialer-save-button"
              class="transition-transform duration-150 ease-out active:scale-[0.97]"
              :label="t('TELEPHONY_SETTINGS.AUTODIALER.SAVE_BUTTON')"
            />
          </div>
        </div>
      </form>

      <AutodialerAttemptsPanel />
    </template>
  </div>
</template>

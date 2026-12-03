<script setup>
import { computed, onBeforeUnmount, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import AutodialerAPI from 'dashboard/api/telephony/autodialer';
import Button from 'dashboard/components-next/button/Button.vue';
import {
  MAX_SCRIPT_LENGTH,
  formatDurationSeconds,
  validateLanguageFields,
} from './constants';

const props = defineProps({
  language: {
    type: String,
    required: true,
    validator: value => ['ru', 'kk'].includes(value),
  },
  voiceId: {
    type: String,
    default: '',
  },
  scriptTemplate: {
    type: String,
    default: '',
  },
  clip: {
    type: Object,
    default: () => ({ status: 'unconfigured' }),
  },
  isRefreshing: {
    type: Boolean,
    default: false,
  },
  refreshError: {
    type: String,
    default: '',
  },
  disabled: {
    type: Boolean,
    default: false,
  },
  isDirty: {
    type: Boolean,
    default: false,
  },
});

const emit = defineEmits([
  'update:voiceId',
  'update:scriptTemplate',
  'refresh',
]);

const { t } = useI18n();

const previewUrl = ref('');
const isLoadingPreview = ref(false);
const previewError = ref('');
let previewAbortController = null;

const revokePreviewUrl = () => {
  if (previewAbortController) {
    previewAbortController.abort();
    previewAbortController = null;
  }
  isLoadingPreview.value = false;
  if (previewUrl.value) {
    URL.revokeObjectURL(previewUrl.value);
    previewUrl.value = '';
  }
};

watch(
  () => [props.clip?.sha256, props.clip?.cache_key, props.clip?.status],
  () => {
    revokePreviewUrl();
    previewError.value = '';
  }
);

onBeforeUnmount(() => {
  revokePreviewUrl();
});

const languageLabel = computed(() =>
  props.language === 'ru'
    ? t('TELEPHONY_SETTINGS.AUTODIALER.CLIPS.LANG_RU')
    : t('TELEPHONY_SETTINGS.AUTODIALER.CLIPS.LANG_KK')
);

const clipStatus = computed(() => props.clip?.status || 'unconfigured');

const statusBadgeMeta = computed(() => {
  if (clipStatus.value === 'ready') {
    return {
      label: t('TELEPHONY_SETTINGS.AUTODIALER.CLIPS.STATUS.READY'),
      badgeClass: 'border-n-teal-6 bg-n-teal-3 text-n-teal-11',
      dotClass: 'bg-n-teal-9',
    };
  }
  if (clipStatus.value === 'missing') {
    return {
      label: t('TELEPHONY_SETTINGS.AUTODIALER.CLIPS.STATUS.MISSING'),
      badgeClass: 'border-n-amber-6 bg-n-amber-3 text-n-amber-11',
      dotClass: 'bg-n-amber-9',
    };
  }
  return {
    label: t('TELEPHONY_SETTINGS.AUTODIALER.CLIPS.STATUS.UNCONFIGURED'),
    badgeClass: 'border-n-weak bg-n-alpha-2 text-n-slate-11',
    dotClass: 'bg-n-slate-8',
  };
});

const fieldErrors = computed(() =>
  validateLanguageFields(props.voiceId, props.scriptTemplate)
);

const voiceErrorText = computed(() => {
  if (fieldErrors.value.voiceId === 'invalidVoiceId') {
    return t('TELEPHONY_SETTINGS.AUTODIALER.VALIDATION.VOICE_ID_INVALID');
  }
  return '';
});

const scriptErrorText = computed(() => {
  if (fieldErrors.value.script === 'scriptTooLong') {
    return t('TELEPHONY_SETTINGS.AUTODIALER.VALIDATION.SCRIPT_TOO_LONG', {
      max: MAX_SCRIPT_LENGTH,
    });
  }
  if (fieldErrors.value.script === 'scriptInterpolationForbidden') {
    return t('TELEPHONY_SETTINGS.AUTODIALER.VALIDATION.SCRIPT_STATIC_ONLY');
  }
  return '';
});

const scriptLength = computed(() => String(props.scriptTemplate || '').length);

const canRefresh = computed(
  () =>
    !props.disabled &&
    !props.isRefreshing &&
    Boolean(String(props.voiceId || '').trim()) &&
    Boolean(String(props.scriptTemplate || '').trim()) &&
    !voiceErrorText.value &&
    !scriptErrorText.value
);

const canPreview = computed(
  () =>
    clipStatus.value === 'ready' &&
    !props.isDirty &&
    !props.isRefreshing &&
    !isLoadingPreview.value
);

const formattedDuration = computed(() =>
  formatDurationSeconds(props.clip?.duration_ms)
);

const formatLabel = computed(() => {
  const sampleRateKhz = props.clip?.sample_rate
    ? Math.round(Number(props.clip.sample_rate) / 1000)
    : 8;
  const bits = props.clip?.bits_per_sample || 16;
  return t('TELEPHONY_SETTINGS.AUTODIALER.CLIPS.AUDIO_SPEC', {
    rate: sampleRateKhz,
    bits,
  });
});

const shortSha = computed(() =>
  props.clip?.sha256 ? `#${String(props.clip.sha256).slice(0, 8)}` : ''
);

const scriptCounterLabel = computed(
  () => `${scriptLength.value} / ${MAX_SCRIPT_LENGTH}`
);

const scriptPlaceholder = computed(() =>
  props.language === 'ru'
    ? t('TELEPHONY_SETTINGS.AUTODIALER.CLIPS.SCRIPT_PLACEHOLDER_RU')
    : t('TELEPHONY_SETTINGS.AUTODIALER.CLIPS.SCRIPT_PLACEHOLDER_KK')
);

const loadPreview = async () => {
  if (!canPreview.value) return;
  revokePreviewUrl();
  previewError.value = '';
  isLoadingPreview.value = true;

  const controller = new AbortController();
  previewAbortController = controller;

  try {
    const blob = await AutodialerAPI.fetchClipBlob(props.language, {
      signal: controller.signal,
    });
    if (previewAbortController !== controller) return;
    previewUrl.value = URL.createObjectURL(blob);
  } catch (error) {
    if (error?.name === 'CanceledError' || error?.code === 'ERR_CANCELED') {
      return;
    }
    const status = error?.response?.status;
    if (status === 404) {
      previewError.value = t(
        'TELEPHONY_SETTINGS.AUTODIALER.CLIPS.PREVIEW_NOT_FOUND'
      );
    } else {
      previewError.value =
        error?.response?.data?.error ||
        t('TELEPHONY_SETTINGS.AUTODIALER.CLIPS.PREVIEW_ERROR');
    }
  } finally {
    if (previewAbortController === controller) {
      previewAbortController = null;
      isLoadingPreview.value = false;
    }
  }
};
</script>

<template>
  <article
    :data-testid="`autodialer-clip-card-${language}`"
    class="flex min-w-0 flex-col gap-5 rounded-xl border border-n-weak bg-n-solid-1 p-4 sm:p-6"
  >
    <div class="flex flex-wrap items-center justify-between gap-2">
      <div class="flex items-center gap-2 min-w-0">
        <span
          class="inline-flex size-7 shrink-0 items-center justify-center rounded-lg bg-n-alpha-2 text-xs font-semibold uppercase text-n-slate-12"
        >
          {{ language }}
        </span>
        <h3 class="m-0 truncate text-sm font-semibold text-n-slate-12">
          {{ languageLabel }}
        </h3>
      </div>

      <span
        :data-testid="`autodialer-clip-status-${language}`"
        class="inline-flex items-center gap-1.5 rounded-full border px-2.5 py-0.5 text-xs font-medium"
        :class="statusBadgeMeta.badgeClass"
      >
        <span class="size-1.5 rounded-full" :class="statusBadgeMeta.dotClass" />
        {{ statusBadgeMeta.label }}
      </span>
    </div>

    <div class="flex flex-col gap-4">
      <div class="flex flex-col gap-2">
        <label
          :for="`autodialer-voice-${language}`"
          class="text-xs font-medium text-n-slate-12"
        >
          {{ t('TELEPHONY_SETTINGS.AUTODIALER.CLIPS.VOICE_ID_LABEL') }}
        </label>
        <input
          :id="`autodialer-voice-${language}`"
          :value="voiceId"
          type="text"
          maxlength="80"
          autocomplete="off"
          :disabled="disabled || isRefreshing"
          :data-testid="`autodialer-voice-input-${language}`"
          :placeholder="
            t('TELEPHONY_SETTINGS.AUTODIALER.CLIPS.VOICE_ID_PLACEHOLDER')
          "
          class="h-10 w-full rounded-lg border bg-n-background px-3 font-mono text-sm text-n-slate-12 placeholder:text-n-slate-10 transition-colors duration-150 ease-out focus:border-n-brand focus:outline-none disabled:cursor-not-allowed disabled:opacity-60"
          :class="voiceErrorText ? 'border-n-ruby-8' : 'border-n-weak'"
          @input="emit('update:voiceId', $event.target.value)"
        />
        <p
          v-if="voiceErrorText"
          :data-testid="`autodialer-voice-error-${language}`"
          class="m-0 text-xs text-n-ruby-11"
          role="alert"
        >
          {{ voiceErrorText }}
        </p>
      </div>

      <div class="flex flex-col gap-2">
        <div class="flex items-center justify-between gap-2">
          <label
            :for="`autodialer-script-${language}`"
            class="text-xs font-medium text-n-slate-12"
          >
            {{ t('TELEPHONY_SETTINGS.AUTODIALER.CLIPS.SCRIPT_LABEL') }}
          </label>
          <span
            :data-testid="`autodialer-script-counter-${language}`"
            class="text-xs tabular-nums"
            :class="
              scriptLength > MAX_SCRIPT_LENGTH
                ? 'font-medium text-n-ruby-11'
                : 'text-n-slate-10'
            "
          >
            {{ scriptCounterLabel }}
          </span>
        </div>
        <textarea
          :id="`autodialer-script-${language}`"
          :value="scriptTemplate"
          rows="4"
          :maxlength="MAX_SCRIPT_LENGTH"
          :disabled="disabled || isRefreshing"
          :data-testid="`autodialer-script-input-${language}`"
          :placeholder="scriptPlaceholder"
          class="w-full resize-y rounded-lg border bg-n-background p-3 text-sm leading-relaxed text-n-slate-12 placeholder:text-n-slate-10 transition-colors duration-150 ease-out focus:border-n-brand focus:outline-none disabled:cursor-not-allowed disabled:opacity-60"
          :class="scriptErrorText ? 'border-n-ruby-8' : 'border-n-weak'"
          @input="emit('update:scriptTemplate', $event.target.value)"
        />
        <p
          v-if="scriptErrorText"
          :data-testid="`autodialer-script-error-${language}`"
          class="m-0 text-xs text-n-ruby-11"
          role="alert"
        >
          {{ scriptErrorText }}
        </p>
      </div>
    </div>

    <div
      v-if="clipStatus === 'ready'"
      :data-testid="`autodialer-clip-meta-${language}`"
      class="flex flex-wrap items-center gap-x-3 gap-y-1 rounded-lg border border-n-weak bg-n-alpha-1 px-3 py-2 text-xs text-n-slate-11"
    >
      <span
        v-if="formattedDuration"
        class="font-medium tabular-nums text-n-slate-12"
      >
        {{
          t('TELEPHONY_SETTINGS.AUTODIALER.CLIPS.DURATION_SECONDS', {
            seconds: formattedDuration,
          })
        }}
      </span>
      <span class="tabular-nums">{{ formatLabel }}</span>
      <span v-if="shortSha" class="font-mono text-n-slate-10">
        {{ shortSha }}
      </span>
    </div>

    <div
      v-if="refreshError || previewError"
      :data-testid="`autodialer-clip-error-${language}`"
      class="rounded-lg border border-n-ruby-6 bg-n-ruby-3 px-3 py-2 text-xs text-n-ruby-11"
      role="alert"
    >
      {{ refreshError || previewError }}
    </div>

    <div
      v-if="previewUrl"
      :data-testid="`autodialer-clip-player-wrap-${language}`"
      class="flex flex-col gap-2 rounded-lg border border-n-weak bg-n-solid-2 p-3"
    >
      <div class="flex items-center justify-between gap-2">
        <span class="text-xs font-medium text-n-slate-12">
          {{ t('TELEPHONY_SETTINGS.AUTODIALER.CLIPS.PLAYER_TITLE') }}
        </span>
        <button
          type="button"
          :data-testid="`autodialer-clip-player-close-${language}`"
          class="text-xs text-n-slate-11 transition-colors hover:text-n-slate-12"
          @click="revokePreviewUrl"
        >
          {{ t('TELEPHONY_SETTINGS.AUTODIALER.CLIPS.PLAYER_HIDE') }}
        </button>
      </div>
      <audio
        controls
        preload="none"
        :src="previewUrl"
        :data-testid="`autodialer-clip-audio-${language}`"
        class="h-9 w-full"
      />
    </div>

    <div class="flex flex-wrap items-center gap-2 pt-1">
      <Button
        type="button"
        sm
        faded
        blue
        icon="i-lucide-sparkles"
        :is-loading="isRefreshing"
        :disabled="!canRefresh"
        :data-testid="`autodialer-clip-refresh-${language}`"
        class="transition-transform duration-150 ease-out active:scale-[0.97]"
        :label="
          clipStatus === 'ready'
            ? t('TELEPHONY_SETTINGS.AUTODIALER.CLIPS.REFRESH_BUTTON')
            : t('TELEPHONY_SETTINGS.AUTODIALER.CLIPS.SYNTHESIZE_BUTTON')
        "
        @click="emit('refresh', language)"
      />

      <Button
        type="button"
        sm
        faded
        slate
        icon="i-lucide-volume-2"
        :is-loading="isLoadingPreview"
        :disabled="!canPreview"
        :data-testid="`autodialer-clip-preview-${language}`"
        class="transition-transform duration-150 ease-out active:scale-[0.97]"
        :label="t('TELEPHONY_SETTINGS.AUTODIALER.CLIPS.PREVIEW_BUTTON')"
        @click="loadPreview"
      />
    </div>

    <p v-if="isDirty" class="m-0 text-xs text-n-amber-11">
      {{ t('TELEPHONY_SETTINGS.AUTODIALER.CLIPS.UNSAVED_HINT') }}
    </p>
  </article>
</template>

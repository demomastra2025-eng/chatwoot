<script setup>
import { computed, onBeforeUnmount, onMounted, ref } from 'vue';
import { useI18n } from 'vue-i18n';
import {
  TEXT_IMPROVEMENT_SETTING_KEY,
  useCaptainFeatureSettings,
} from 'dashboard/composables/captain/useCaptainFeatureSettings';
import { useCaptainConfigStore } from 'dashboard/store/captain/preferences';
import SectionLayout from './SectionLayout.vue';
import Switch from 'dashboard/components-next/switch/Switch.vue';

const props = defineProps({
  disabled: {
    type: Boolean,
    default: false,
  },
});

const CAPTAIN_LOAD_TIMEOUT_MS = 8000;

const { t } = useI18n();
const captainConfigStore = useCaptainConfigStore();
const { saveCaptainFeatures } = useCaptainFeatureSettings();
const isLoading = ref(true);
const savingKey = ref('');
const loadFailed = ref(false);
const isUnavailable = ref(false);
const saveFailed = ref(false);
const features = computed(() => captainConfigStore.features);
const featureValues = ref({ textImprovement: false, labelSuggestion: false });
let loadTimeoutId = null;

const featureValuesFromStore = () => ({
  // The preferences serializer exposes captain_features.text_improvement as editor.enabled.
  textImprovement: features.value.editor?.enabled === true,
  labelSuggestion: features.value.label_suggestion?.enabled === true,
});
const isTextImprovementEnabled = computed(
  () => featureValues.value.textImprovement
);
const isLabelSuggestionEnabled = computed(
  () => featureValues.value.labelSuggestion
);

let saveQueue = Promise.resolve();
let pendingSaveCount = 0;

const clearLoadTimeout = () => {
  if (loadTimeoutId !== null) {
    clearTimeout(loadTimeoutId);
    loadTimeoutId = null;
  }
};

const saveFeature = async (key, enabled) => {
  const requestedValues = { ...featureValues.value, [key]: enabled };
  featureValues.value = requestedValues;
  savingKey.value = key;
  saveFailed.value = false;
  pendingSaveCount += 1;
  const request = saveQueue.then(() =>
    saveCaptainFeatures({
      [TEXT_IMPROVEMENT_SETTING_KEY]: requestedValues.textImprovement,
      label_suggestion: requestedValues.labelSuggestion,
    })
  );
  // Keep responses ordered so a slower previous request cannot replace a newer toggle state.
  saveQueue = request.then(
    () => undefined,
    () => undefined
  );

  try {
    await request;
    saveFailed.value = false;
  } catch (error) {
    saveFailed.value = true;
    if (pendingSaveCount === 1) featureValues.value = featureValuesFromStore();
  } finally {
    pendingSaveCount -= 1;
    if (pendingSaveCount === 0) savingKey.value = '';
  }
};

const loadSettings = async ({ force = false } = {}) => {
  clearLoadTimeout();
  isLoading.value = true;
  loadFailed.value = false;
  isUnavailable.value = false;
  let timedOut = false;

  const timeoutPromise = new Promise(resolve => {
    loadTimeoutId = setTimeout(() => {
      timedOut = true;
      resolve(null);
    }, CAPTAIN_LOAD_TIMEOUT_MS);
  });

  try {
    const result = await Promise.race([
      captainConfigStore.fetch(
        force
          ? { clientMetadataOnly: true, force: true }
          : { clientMetadataOnly: true }
      ),
      timeoutPromise,
    ]);
    if (timedOut) {
      loadFailed.value = true;
      return;
    }
    const status =
      result?.status ?? captainConfigStore.uiFlags.fetchErrorStatus;
    if (status === 403 || status === 404) {
      isUnavailable.value = true;
      return;
    }
    loadFailed.value = captainConfigStore.uiFlags.fetchError === true;
    if (!loadFailed.value && pendingSaveCount === 0) {
      featureValues.value = featureValuesFromStore();
    }
  } catch (error) {
    const status = error?.response?.status;
    if (status === 403 || status === 404) {
      isUnavailable.value = true;
    } else {
      loadFailed.value = true;
    }
  } finally {
    clearLoadTimeout();
    isLoading.value = false;
  }
};

onMounted(loadSettings);
onBeforeUnmount(clearLoadTimeout);
</script>

<template>
  <SectionLayout
    v-if="!isUnavailable"
    :title="t('CAPTAIN_SETTINGS.FEATURES.TITLE')"
    :description="t('CAPTAIN_SETTINGS.FEATURES.DESCRIPTION')"
    with-border
  >
    <div
      v-if="isLoading"
      class="flex items-center gap-2 py-2 text-sm text-n-slate-11"
      role="status"
    >
      <span
        class="i-lucide-loader-circle size-4 animate-spin text-n-slate-10"
        aria-hidden="true"
      />
      <span>{{ t('CAPTAIN_SETTINGS.LOADING') }}</span>
    </div>
    <div v-else-if="loadFailed" class="flex flex-wrap items-center gap-3 py-1">
      <p class="m-0 text-sm text-n-ruby-11" role="alert">
        {{ t('CAPTAIN_SETTINGS.API.ERROR') }}
      </p>
      <button
        type="button"
        class="p-0 text-sm font-medium text-n-brand hover:underline"
        @click="loadSettings({ force: true })"
      >
        {{ t('DESIGN_SYSTEM.STATE.RETRY') }}
      </button>
    </div>
    <div v-else class="grid gap-3">
      <div class="divide-y divide-n-weak border-t border-n-weak">
        <div
          class="flex flex-col gap-1 py-3"
          data-test="captain-text-improvement"
        >
          <div class="flex items-center justify-between gap-3">
            <span class="min-w-0 text-heading-3 text-n-slate-12">
              {{ t('CAPTAIN_SETTINGS.FEATURES.TEXT_IMPROVEMENT.TITLE') }}
            </span>
            <Switch
              :model-value="isTextImprovementEnabled"
              :disabled="props.disabled || savingKey !== ''"
              @change="enabled => saveFeature('textImprovement', enabled)"
            />
          </div>
          <p class="mb-0 text-body-main text-n-slate-11">
            {{ t('CAPTAIN_SETTINGS.FEATURES.TEXT_IMPROVEMENT.DESCRIPTION') }}
          </p>
        </div>
        <div
          class="flex flex-col gap-1 py-3 pb-0"
          data-test="captain-label-suggestion"
        >
          <div class="flex items-center justify-between gap-3">
            <span class="min-w-0 text-heading-3 text-n-slate-12">
              {{ t('CAPTAIN_SETTINGS.FEATURES.LABEL_SUGGESTION.TITLE') }}
            </span>
            <Switch
              :model-value="isLabelSuggestionEnabled"
              :disabled="props.disabled || savingKey !== ''"
              @change="enabled => saveFeature('labelSuggestion', enabled)"
            />
          </div>
          <p class="mb-0 text-body-main text-n-slate-11">
            {{ t('CAPTAIN_SETTINGS.FEATURES.LABEL_SUGGESTION.DESCRIPTION') }}
          </p>
        </div>
      </div>
      <p v-if="saveFailed" class="m-0 text-sm text-n-ruby-11" role="alert">
        {{ t('CAPTAIN_SETTINGS.API.ERROR') }}
      </p>
    </div>
  </SectionLayout>
</template>

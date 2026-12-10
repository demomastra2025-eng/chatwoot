<script setup>
import {
  computed,
  nextTick,
  onBeforeUnmount,
  onMounted,
  ref,
  watch,
} from 'vue';
import { onBeforeRouteLeave, onBeforeRouteUpdate, useRoute } from 'vue-router';
import { useI18n } from 'vue-i18n';
import { useAlert } from 'dashboard/composables';
import { usePolicy } from 'dashboard/composables/usePolicy';
import { useAccount } from 'dashboard/composables/useAccount';
import { FEATURE_FLAGS } from 'dashboard/featureFlags';
import { useCaptainAiSettingsStore } from 'dashboard/store/captain/aiSettings';
import {
  buildAiSettingsPatch,
  mapAiSettingsErrors,
  toAiSettingsDraft,
} from 'dashboard/helper/captainAiSettings';
import PageLayout from 'dashboard/components-next/captain/PageLayout.vue';
import CaptainPaywall from 'dashboard/components-next/captain/pageComponents/Paywall.vue';
import Banner from 'dashboard/components-next/banner/Banner.vue';
import Select from 'dashboard/components-next/select/Select.vue';
import SettingsToggleSection from 'dashboard/components-next/Settings/SettingsToggleSection.vue';

// «ИИ-агенты › Настройки»: one settings object for all agents of the
// workspace, edited as a draft and saved with one button in the header.
const { t } = useI18n();
const route = useRoute();
const store = useCaptainAiSettingsStore();
const { shouldShowPaywall } = usePolicy();
const { currentAccount } = useAccount();
const hasWorkspaceSchedule = computed(
  () => currentAccount.value?.settings?.workspace_working_hours?.length === 7
);

const replyTimeOptions = computed(() => [
  {
    value: 'always',
    label: t('CAPTAIN.AI_SETTINGS.ROUTING.ALWAYS'),
  },
  {
    value: 'working_hours',
    label: t('CAPTAIN.AI_SETTINGS.ROUTING.WORKING_HOURS'),
    disabled: !hasWorkspaceSchedule.value,
  },
  {
    value: 'outside_working_hours',
    label: t('CAPTAIN.AI_SETTINGS.ROUTING.OUTSIDE_WORKING_HOURS'),
    disabled: !hasWorkspaceSchedule.value,
  },
]);

const EMPTY_SERVER_ERRORS = Object.freeze({
  fields: {},
  rules: {},
  general: [],
});

const baseDraft = ref(null);
const draft = ref(null);
const serverErrors = ref(EMPTY_SERVER_ERRORS);
const isSaving = ref(false);

const showPaywall = computed(() => shouldShowPaywall(FEATURE_FLAGS.CAPTAIN));
const fetchFailed = computed(() => store.uiFlags.fetchError === true);
const isLoading = computed(
  () => !showPaywall.value && !draft.value && !fetchFailed.value
);

const patch = computed(() =>
  draft.value && baseDraft.value
    ? buildAiSettingsPatch(
        { routing: baseDraft.value.routing },
        { routing: draft.value.routing }
      )
    : {}
);
const isDirty = computed(() => Object.keys(patch.value).length > 0);
const applySettings = settings => {
  const options = {
    otherLabel: t('CAPTAIN.ASSISTANTS.OUTCOMES.DEFAULTS.COMMON.OTHER'),
  };
  baseDraft.value = toAiSettingsDraft(settings, options);
  draft.value = toAiSettingsDraft(settings, options);
};

const scrollToHash = async () => {
  const id = String(route.hash || '').replace(/^#/, '');
  if (!id) return;
  await nextTick();
  document.getElementById(id)?.scrollIntoView?.({ block: 'start' });
};

const load = async ({ force = false } = {}) => {
  if (showPaywall.value) return;
  const settings = await store.fetch({ force });
  if (!settings) return;
  applySettings(settings);
  scrollToHash();
};

const resetPage = () => {
  baseDraft.value = null;
  draft.value = null;
  serverErrors.value = EMPTY_SERVER_ERRORS;
};

const save = async () => {
  if (!draft.value || isSaving.value) return;
  serverErrors.value = EMPTY_SERVER_ERRORS;
  const body = patch.value;
  if (!Object.keys(body).length) return;

  // Server rule errors point at positions in the list that was sent.
  const sentDraft = JSON.parse(JSON.stringify(draft.value));
  isSaving.value = true;
  try {
    const result = await store.save(body);
    if (result.ok) {
      applySettings(result.settings);
      useAlert(t('CAPTAIN.AI_SETTINGS.SAVED'));
      return;
    }
    serverErrors.value = mapAiSettingsErrors(result.errors, sentDraft);
    serverErrors.value.general =
      result.errors?.map(error => error.message).filter(Boolean) || [];
    useAlert(t('CAPTAIN.AI_SETTINGS.SAVE_ERROR'));
  } finally {
    isSaving.value = false;
  }
};

const confirmDiscard = () =>
  !isDirty.value || window.confirm(t('CAPTAIN.AI_SETTINGS.LEAVE_CONFIRM'));

onBeforeRouteLeave(() => confirmDiscard());
onBeforeRouteUpdate((to, from) =>
  String(to.params?.accountId) === String(from.params?.accountId)
    ? true
    : confirmDiscard()
);

const handleBeforeUnload = e => {
  if (!isDirty.value) return;
  e.preventDefault();
  e.returnValue = '';
};

watch(
  () => route.params?.accountId,
  (accountId, previousAccountId) => {
    if (!previousAccountId || accountId === previousAccountId) return;
    resetPage();
    load();
  }
);
watch(() => route.hash, scrollToHash);

onMounted(() => {
  window.addEventListener('beforeunload', handleBeforeUnload);
});

// Start loading during setup so a stale fetch error of an earlier visit is
// cleared before the first render.
load();

onBeforeUnmount(() => {
  window.removeEventListener('beforeunload', handleBeforeUnload);
});
</script>

<template>
  <PageLayout
    :header-title="t('CAPTAIN.AI_SETTINGS.TITLE')"
    :button-label="t('CAPTAIN.AI_SETTINGS.SAVE')"
    button-icon=""
    :button-disabled="!isDirty || isSaving"
    :button-loading="isSaving"
    :button-policy="['administrator']"
    :feature-flag="FEATURE_FLAGS.CAPTAIN"
    :is-fetching="isLoading"
    :show-know-more="false"
    :show-pagination-footer="false"
    content-width="default"
    @click="save"
  >
    <template #paywall>
      <CaptainPaywall />
    </template>

    <template #body>
      <div
        v-if="!draft && fetchFailed"
        data-testid="ai-settings-load-error"
        class="flex flex-col gap-4 pb-8"
      >
        <Banner
          color="ruby"
          :action-label="t('CAPTAIN.AI_SETTINGS.RETRY')"
          @action="load({ force: true })"
        >
          {{ t('CAPTAIN.AI_SETTINGS.LOAD_ERROR') }}
        </Banner>
      </div>

      <div
        v-else-if="draft"
        data-testid="ai-settings-page"
        class="flex flex-col gap-6 pb-8"
      >
        <p class="mb-0 text-body-main text-n-slate-11">
          {{ t('CAPTAIN.AI_SETTINGS.DESCRIPTION') }}
        </p>

        <SettingsToggleSection
          v-model="draft.routing.ai_enabled"
          data-testid="ai-routing"
          :header="t('CAPTAIN.AI_SETTINGS.ROUTING.ENABLED')"
          :description="t('CAPTAIN.AI_SETTINGS.ROUTING.ENABLED_DESCRIPTION')"
          :disabled="isSaving"
        >
          <template v-if="draft.routing.ai_enabled" #editor>
            <div class="flex flex-col gap-1">
              <label
                for="ai-settings-auto-reply-mode"
                class="mb-0 text-body-main text-n-slate-12"
              >
                {{ t('CAPTAIN.AI_SETTINGS.ROUTING.REPLY_TIME') }}
              </label>
              <Select
                id="ai-settings-auto-reply-mode"
                v-model="draft.routing.auto_reply_mode"
                :options="replyTimeOptions"
                :disabled="isSaving"
              />
              <p
                v-if="!hasWorkspaceSchedule"
                class="mb-0 text-body-main text-n-slate-11"
              >
                {{ t('CAPTAIN.AI_SETTINGS.ROUTING.SCHEDULE_REQUIRED') }}
              </p>
            </div>
          </template>
        </SettingsToggleSection>

        <Banner
          v-if="serverErrors.general.length"
          color="ruby"
          data-testid="ai-settings-errors"
        >
          <div class="flex flex-col gap-1">
            <span>{{ t('CAPTAIN.AI_SETTINGS.SAVE_ERROR') }}</span>
            <ul class="m-0 flex list-disc flex-col gap-1 ps-4">
              <li v-for="(message, index) in serverErrors.general" :key="index">
                {{ message }}
              </li>
            </ul>
          </div>
        </Banner>
      </div>
    </template>
  </PageLayout>
</template>

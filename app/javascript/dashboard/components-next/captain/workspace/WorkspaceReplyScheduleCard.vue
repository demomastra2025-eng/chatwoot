<script setup>
import { computed, onMounted, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import { getActivePinia } from 'pinia';
import { useAccount } from 'dashboard/composables/useAccount';
import { useAlert } from 'dashboard/composables';
import CaptainAiSettingsAPI from 'dashboard/api/captain/aiSettings';
import { useCaptainAiSettingsStore } from 'dashboard/store/captain/aiSettings';

const props = defineProps({
  canEdit: {
    type: Boolean,
    default: false,
  },
  initialMode: {
    type: String,
    default: 'always',
  },
});

const emit = defineEmits(['saved', 'change']);

const { t } = useI18n();
const resolveAiSettingsStore = () =>
  getActivePinia() ? useCaptainAiSettingsStore() : null;
const { currentAccount } = useAccount();

const savedMode = ref(props.initialMode || 'always');
const selectedMode = ref(props.initialMode || 'always');
const savingAccountId = ref(null);
const segmentRefs = ref([]);

const isSaving = computed(
  () =>
    savingAccountId.value !== null &&
    String(savingAccountId.value) === String(currentAccount.value?.id)
);

const replyTimeOptions = computed(() => [
  {
    value: 'always',
    label: t('CAPTAIN.AI_SETTINGS.ROUTING.ALWAYS'),
  },
  {
    value: 'working_hours',
    label: t('CAPTAIN.AI_SETTINGS.ROUTING.WORKING_HOURS'),
  },
  {
    value: 'outside_working_hours',
    label: t('CAPTAIN.AI_SETTINGS.ROUTING.OUTSIDE_WORKING_HOURS'),
  },
]);

watch(
  () => props.initialMode,
  nextMode => {
    const normalized = nextMode || 'always';
    if (!isSaving.value) {
      savedMode.value = normalized;
      selectedMode.value = normalized;
    }
  }
);

const loadAiSettings = async (accountId = currentAccount.value?.id) => {
  if (!props.canEdit || !accountId) return;
  const store = resolveAiSettingsStore();
  let settings = null;
  if (store) {
    settings = await store.fetch({ accountId });
  } else {
    try {
      const response = await CaptainAiSettingsAPI.get(accountId);
      settings = response?.data?.settings || response?.data || null;
    } catch {
      settings = null;
    }
  }
  if (String(currentAccount.value?.id) !== String(accountId)) return;
  const serverMode = settings?.routing?.auto_reply_mode;
  if (serverMode && !isSaving.value) {
    savedMode.value = serverMode;
    selectedMode.value = serverMode;
  }
};

watch(
  () => currentAccount.value?.id,
  (nextId, prevId) => {
    if (prevId === undefined || String(nextId) === String(prevId)) return;
    const normalizedMode = props.initialMode || 'always';
    savedMode.value = normalizedMode;
    selectedMode.value = normalizedMode;
    loadAiSettings(nextId);
  }
);

onMounted(() => {
  loadAiSettings();
});

const resolveErrorMessage = errors => {
  if (Array.isArray(errors)) {
    const scheduleError = errors.find(err => err?.code === 'schedule_required');
    if (scheduleError) {
      return t('CAPTAIN.AI_SETTINGS.ROUTING.SCHEDULE_REQUIRED');
    }
    const firstMessage = errors.map(err => err?.message).find(Boolean);
    if (firstMessage) return firstMessage;
  }
  return t('CAPTAIN.AI_SETTINGS.SAVE_ERROR');
};

const selectMode = async nextMode => {
  const accountId = currentAccount.value?.id;
  if (
    !props.canEdit ||
    !accountId ||
    isSaving.value ||
    nextMode === selectedMode.value
  ) {
    return;
  }

  const previousMode = savedMode.value;
  const isStillOnTargetAccount = () =>
    String(currentAccount.value?.id) === String(accountId);

  selectedMode.value = nextMode;
  emit('change', nextMode);
  savingAccountId.value = accountId;

  try {
    const store = resolveAiSettingsStore();
    let result;
    if (store) {
      result = await store.save(
        { routing: { auto_reply_mode: nextMode } },
        { accountId }
      );
    } else {
      try {
        const response = await CaptainAiSettingsAPI.update(
          { routing: { auto_reply_mode: nextMode } },
          accountId
        );
        result = {
          ok: true,
          settings: response?.data?.settings || response?.data || {},
        };
      } catch (error) {
        const errors = error?.response?.data?.errors || [];
        result = { ok: false, errors: Array.isArray(errors) ? errors : [] };
      }
    }

    if (!result.ok) {
      if (isStillOnTargetAccount()) {
        selectedMode.value = previousMode;
        emit('change', previousMode);
        useAlert(resolveErrorMessage(result.errors));
      }
      return;
    }

    if (isStillOnTargetAccount()) {
      const confirmedMode =
        result.settings?.routing?.auto_reply_mode || nextMode;
      savedMode.value = confirmedMode;
      selectedMode.value = confirmedMode;
      emit('change', confirmedMode);
      emit('saved', confirmedMode);
      useAlert(t('CAPTAIN.AI_SETTINGS.SAVED'));
    }
  } catch {
    if (isStillOnTargetAccount()) {
      selectedMode.value = previousMode;
      emit('change', previousMode);
      useAlert(t('CAPTAIN.AI_SETTINGS.SAVE_ERROR'));
    }
  } finally {
    if (String(savingAccountId.value) === String(accountId)) {
      savingAccountId.value = null;
    }
  }
};

const onSegmentKeydown = (event, index) => {
  const total = replyTimeOptions.value.length;
  if (!total) return;

  let nextIndex = null;
  if (event.key === 'ArrowRight') nextIndex = (index + 1) % total;
  else if (event.key === 'ArrowLeft') nextIndex = (index - 1 + total) % total;
  else if (event.key === 'Home') nextIndex = 0;
  else if (event.key === 'End') nextIndex = total - 1;

  if (nextIndex === null) return;
  event.preventDefault();
  segmentRefs.value[nextIndex]?.focus();
  selectMode(replyTimeOptions.value[nextIndex].value);
};
</script>

<template>
  <div
    class="flex w-full flex-col items-center gap-2 text-center"
    data-testid="workspace-reply-schedule"
  >
    <span class="text-xs font-medium text-n-slate-11">
      {{ t('CAPTAIN.WORKSPACE.REPLY_TIME.TITLE') }}
    </span>

    <div
      role="radiogroup"
      :aria-label="t('CAPTAIN.WORKSPACE.REPLY_TIME.TITLE')"
      :aria-busy="isSaving || undefined"
      class="inline-flex max-w-full flex-wrap items-center justify-center gap-1 rounded-xl border border-n-weak bg-n-slate-2 p-1"
      data-testid="workspace-reply-mode-segmented"
    >
      <button
        v-for="(option, index) in replyTimeOptions"
        :key="option.value"
        :ref="
          el => {
            if (el) segmentRefs[index] = el;
          }
        "
        type="button"
        role="radio"
        :aria-checked="selectedMode === option.value"
        :tabindex="selectedMode === option.value ? 0 : -1"
        :disabled="!canEdit || isSaving"
        :data-testid="`workspace-reply-mode-${option.value}`"
        class="inline-flex items-center gap-1.5 rounded-lg px-3.5 py-1.5 text-xs leading-4 whitespace-nowrap transition-[background-color,color,box-shadow,transform] duration-150 ease-out active:scale-[0.97] focus-visible:outline focus-visible:outline-2 focus-visible:outline-n-brand disabled:cursor-not-allowed disabled:opacity-60"
        :class="
          selectedMode === option.value
            ? 'bg-n-solid-1 font-medium text-n-slate-12 shadow-xs ring-1 ring-n-weak dark:bg-n-solid-3'
            : 'bg-transparent font-normal text-n-slate-11 hover:text-n-slate-12'
        "
        @click="selectMode(option.value)"
        @keydown="onSegmentKeydown($event, index)"
      >
        <span
          v-if="isSaving && selectedMode === option.value"
          class="i-lucide-loader-2 size-3 animate-spin text-n-slate-10"
          aria-hidden="true"
        />
        <span>{{ option.label }}</span>
      </button>
    </div>
  </div>
</template>

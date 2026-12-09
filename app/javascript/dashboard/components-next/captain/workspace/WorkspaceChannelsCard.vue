<script setup>
import { computed, onMounted, reactive, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import { getActivePinia } from 'pinia';
import { useAlert } from 'dashboard/composables';
import { getInboxIconByType } from 'dashboard/helper/inbox';
import CaptainChannelMatrixAPI from 'dashboard/api/captain/channelMatrix';
import { useCaptainChannelMatrixStore } from 'dashboard/store/captain/channelMatrix';

import Banner from 'dashboard/components-next/banner/Banner.vue';
import Icon from 'dashboard/components-next/icon/Icon.vue';
import Switch from 'dashboard/components-next/switch/Switch.vue';

const props = defineProps({
  canEdit: {
    type: Boolean,
    default: false,
  },
  accountId: {
    type: [String, Number],
    default: '',
  },
  replyTimeMode: {
    type: String,
    default: 'always',
  },
});

const emit = defineEmits(['change', 'saved']);

const { t, locale } = useI18n();
const resolveMatrixStore = () =>
  getActivePinia() ? useCaptainChannelMatrixStore() : null;

const channels = ref([]);
const loaded = ref(false);
const loading = ref(false);
const loadError = ref(false);
const busyByInbox = reactive({});
let loadSeq = 0;

const filterTextChannels = payload =>
  (payload?.channels || [])
    .filter(channel => channel.channel_type !== 'Channel::Voice')
    .map(channel => ({ ...channel }));

const connectedCount = computed(
  () => channels.value.filter(channel => channel.ai_enabled === true).length
);

const isTwoColumn = computed(() => channels.value.length > 1);

const resolvePluralSuffix = count => {
  const n = Math.abs(Number(count) || 0);
  if (n === 0) return 'ZERO';

  const lang = String(locale?.value || 'ru')
    .toLowerCase()
    .split(/[-_]/)[0];

  if (lang === 'en') {
    return n === 1 ? 'ONE' : 'MANY';
  }
  if (lang === 'kk') {
    return 'ONE';
  }
  const mod10 = n % 10;
  const mod100 = n % 100;
  if (mod10 === 1 && mod100 !== 11) return 'ONE';
  if (mod10 >= 2 && mod10 <= 4 && (mod100 < 12 || mod100 > 14)) return 'FEW';
  return 'MANY';
};

const replyModeLabel = computed(() => {
  const keyMap = {
    always: 'CAPTAIN.AI_SETTINGS.ROUTING.ALWAYS',
    working_hours: 'CAPTAIN.AI_SETTINGS.ROUTING.WORKING_HOURS',
    outside_working_hours: 'CAPTAIN.AI_SETTINGS.ROUTING.OUTSIDE_WORKING_HOURS',
  };
  return t(keyMap[props.replyTimeMode] || keyMap.always);
});

const summaryLine = computed(() => {
  const count = connectedCount.value;
  const suffix = resolvePluralSuffix(count);
  return t(`CAPTAIN.WORKSPACE.COMMAND.STEPS.CHECK_${suffix}`, {
    count,
    mode: replyModeLabel.value,
  });
});

const channelIcon = channel =>
  getInboxIconByType(channel?.channel_type, channel?.medium, 'fill');

const isChannelBusy = inboxId => Boolean(busyByInbox[String(inboxId)]);

const emitChange = () => {
  emit('change', {
    connectedCount: connectedCount.value,
    totalCount: channels.value.length,
    channels: channels.value,
  });
};

const load = async () => {
  if (!props.canEdit) {
    channels.value = [];
    loaded.value = true;
    return;
  }

  loadSeq += 1;
  const seq = loadSeq;
  loading.value = true;
  loadError.value = false;

  try {
    const store = resolveMatrixStore();
    let payload = null;
    if (store) {
      payload = await store.fetch({ force: true });
      if (seq !== loadSeq) return;
      if (store.getUIFlags?.fetchError && !payload) {
        loadError.value = true;
      }
    } else {
      const response = await CaptainChannelMatrixAPI.get();
      if (seq !== loadSeq) return;
      payload = response?.data || null;
    }

    if (payload) {
      channels.value = filterTextChannels(payload);
      emitChange();
    } else {
      channels.value = [];
    }
  } catch {
    if (seq !== loadSeq) return;
    loadError.value = true;
  } finally {
    if (seq === loadSeq) {
      loading.value = false;
      loaded.value = true;
    }
  }
};

const reconcileFromServer = serverPayload => {
  const nextRows = filterTextChannels(serverPayload);
  const currentById = new Map(channels.value.map(row => [row.inbox_id, row]));
  channels.value = nextRows.map(serverRow => {
    // Preserve optimistic state for any other inbox still mid-flight
    if (
      isChannelBusy(serverRow.inbox_id) &&
      currentById.has(serverRow.inbox_id)
    ) {
      return currentById.get(serverRow.inbox_id);
    }
    return serverRow;
  });
};

const handleToggleChannel = async (channel, nextValue) => {
  const key = String(channel.inbox_id);
  if (!props.canEdit || busyByInbox[key]) return;

  const targetAccountId = String(props.accountId ?? '');
  const previousValue = Boolean(channel.ai_enabled);
  const desiredValue = Boolean(nextValue);
  if (previousValue === desiredValue) return;

  channel.ai_enabled = desiredValue;
  busyByInbox[key] = true;
  emitChange();

  try {
    const store = resolveMatrixStore();
    let result;
    if (store) {
      result = await store.save({
        channels: [{ inbox_id: channel.inbox_id, ai_enabled: desiredValue }],
      });
    } else {
      try {
        const response = await CaptainChannelMatrixAPI.update({
          channels: [{ inbox_id: channel.inbox_id, ai_enabled: desiredValue }],
        });
        result = { ok: true, matrix: response?.data || null };
      } catch {
        result = { ok: false };
      }
    }

    if (String(props.accountId ?? '') !== targetAccountId) return;

    if (!result?.ok) {
      channel.ai_enabled = previousValue;
      emitChange();
      useAlert(t('CAPTAIN.CHANNEL_MATRIX.SAVE_ERROR'));
      return;
    }

    delete busyByInbox[key];
    if (result.matrix) {
      reconcileFromServer(result.matrix);
    }
    emitChange();
    emit('saved', {
      connectedCount: connectedCount.value,
      totalCount: channels.value.length,
    });
  } catch {
    if (String(props.accountId ?? '') === targetAccountId) {
      channel.ai_enabled = previousValue;
      emitChange();
      useAlert(t('CAPTAIN.CHANNEL_MATRIX.SAVE_ERROR'));
    }
  } finally {
    delete busyByInbox[key];
  }
};

watch(
  () => [props.accountId, props.canEdit],
  ([nextAccount, nextCanEdit], [prevAccount, prevCanEdit]) => {
    if (nextAccount !== prevAccount) {
      channels.value = [];
      loaded.value = false;
      Object.keys(busyByInbox).forEach(key => delete busyByInbox[key]);
    }
    if (nextAccount !== prevAccount || nextCanEdit !== prevCanEdit) {
      load();
    }
  }
);

onMounted(load);
</script>

<template>
  <div
    class="flex w-full flex-col gap-3 text-left"
    data-testid="workspace-channels-card"
  >
    <div class="flex flex-wrap items-baseline justify-between gap-x-3 gap-y-1">
      <span class="text-xs font-medium text-n-slate-11">
        {{ t('CAPTAIN.CHANNEL_MATRIX.TITLE') }}
      </span>
      <span
        v-if="loaded && !loadError"
        class="text-xs leading-4 text-n-slate-11 tabular-nums"
        data-testid="workspace-channels-summary"
      >
        {{ summaryLine }}
      </span>
    </div>

    <Banner
      v-if="loadError"
      color="ruby"
      data-testid="workspace-channels-error"
    >
      {{ t('CAPTAIN.CHANNEL_MATRIX.LOAD_ERROR') }}
    </Banner>

    <div
      v-else-if="!loaded && loading"
      class="grid grid-cols-1 gap-2 sm:grid-cols-2"
      data-testid="workspace-channels-loading"
    >
      <div
        v-for="index in 2"
        :key="index"
        class="h-12 animate-pulse rounded-lg border border-n-weak bg-n-alpha-1"
      />
    </div>

    <div
      v-else-if="channels.length"
      class="grid gap-2"
      :class="isTwoColumn ? 'grid-cols-1 sm:grid-cols-2' : 'grid-cols-1'"
      data-testid="workspace-channels-grid"
    >
      <div
        v-for="channel in channels"
        :key="channel.inbox_id"
        class="flex min-w-0 items-center justify-between gap-3 rounded-lg border border-n-weak bg-n-solid-1 px-3 py-2.5 transition-colors duration-150 hover:border-n-strong"
        data-testid="workspace-channel-card"
      >
        <div class="flex min-w-0 items-center gap-2.5">
          <span
            class="flex size-7 shrink-0 items-center justify-center rounded-md bg-n-alpha-2 text-n-slate-12"
            data-testid="workspace-channel-icon"
          >
            <Icon :icon="channelIcon(channel)" class="size-4 shrink-0" />
          </span>
          <span
            class="truncate text-sm font-medium text-n-slate-12"
            :title="channel.name"
          >
            {{ channel.name }}
          </span>
        </div>

        <Switch
          :model-value="Boolean(channel.ai_enabled)"
          :disabled="!canEdit || isChannelBusy(channel.inbox_id)"
          :aria-label="
            t('CAPTAIN.CHANNEL_MATRIX.AI_TOGGLE', {
              channel: channel.name,
            })
          "
          data-testid="workspace-channel-switch"
          @update:model-value="value => handleToggleChannel(channel, value)"
        />
      </div>
    </div>

    <p
      v-else-if="loaded"
      class="mb-0 text-xs text-n-slate-11"
      data-testid="workspace-channels-empty"
    >
      {{ t('CAPTAIN.CHANNEL_MATRIX.EMPTY') }}
    </p>
  </div>
</template>

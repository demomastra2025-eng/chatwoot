<script setup>
import { ref, computed, onMounted, onBeforeUnmount, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import { useAlert } from 'dashboard/composables';
import StorageAPI from 'dashboard/api/storage';
import Button from 'dashboard/components-next/button/Button.vue';
import {
  DsCard,
  DsMeter,
  DsStatGroup,
  DsStatusDot,
  DsTable,
} from 'dashboard/components-next/ds';
import { useAccount } from 'dashboard/composables/useAccount';
import ChannelIcon from 'next/icon/ChannelIcon.vue';
import BaseSettingsHeader from '../components/BaseSettingsHeader.vue';
import SettingsLayout from '../SettingsLayout.vue';
import { formatStorageBytes, formatStorageDate } from './storageFormatters';

const { t, locale } = useI18n();
const { accountId } = useAccount();

const activeTab = ref('overview');
const isLoading = ref(true);
const isRefreshing = ref(false);
const storageData = ref(null);
const heavyFiles = ref([]);
const isLoadingFiles = ref(false);
const recordingsPending = ref(false);
const recordingsRefreshStatus = ref('idle');
const heavyFilesError = ref(false);
let heavyFilesRequestId = 0;
let storageRequestId = 0;
let trashRequestId = 0;
let previewRequestId = 0;
let pageActive = true;
let storagePollTimer;

const selectedFileType = ref('all');
const selectedInboxId = ref('');
const selectedConversationId = ref('');
const selectedDateFrom = ref('');
const selectedDateTo = ref('');
const storageAlertClock = ref(Date.now());
const storageAlertDismissal = ref(null);
let storageAlertTimer;

// Cleaner state
const cleanerFileType = ref('all');
const cleanerMonths = ref(6);
const cleanerInboxId = ref('');
const isPreviewing = ref(false);
const previewData = ref(null);
const isMovingToTrash = ref(false);
watch([cleanerFileType, cleanerMonths, cleanerInboxId], () => {
  previewRequestId += 1;
  previewData.value = null;
  isPreviewing.value = false;
});

// Trash state
const trashData = ref({ total_count: 0, total_bytes: 0, items: [] });
const isLoadingTrash = ref(false);
const isRestoring = ref(false);
const isPurging = ref(false);

const unitLabels = computed(() => ({
  B: t('STORAGE.UNITS.B'),
  KB: t('STORAGE.UNITS.KB'),
  MB: t('STORAGE.UNITS.MB'),
  GB: t('STORAGE.UNITS.GB'),
  TB: t('STORAGE.UNITS.TB'),
}));

const formatBytes = (bytes, decimals = 2) =>
  formatStorageBytes(bytes, {
    locale: locale.value,
    unitLabels: unitLabels.value,
    decimals,
  });

const formatDate = dateStr => formatStorageDate(dateStr, locale.value);

const fetchHeavyFiles = async () => {
  heavyFilesRequestId += 1;
  const requestId = heavyFilesRequestId;
  const requestAccount = accountId.value;
  const current = () =>
    pageActive &&
    requestId === heavyFilesRequestId &&
    requestAccount === accountId.value;
  try {
    isLoadingFiles.value = true;
    heavyFilesError.value = false;
    const params = { file_type: selectedFileType.value, limit: 50 };
    if (selectedInboxId.value) params.inbox_id = selectedInboxId.value;
    if (selectedConversationId.value)
      params.conversation_id = selectedConversationId.value;
    if (selectedDateFrom.value) params.date_from = selectedDateFrom.value;
    if (selectedDateTo.value) params.date_to = selectedDateTo.value;
    const response = await StorageAPI.getHeavyFiles(params);
    if (!current()) return;
    heavyFiles.value = response.data.files || [];
    recordingsPending.value = response.data.recordings_pending === true;
    recordingsRefreshStatus.value =
      response.data.recordings_refresh_status || 'pending';
  } catch (error) {
    if (!current()) return;
    heavyFiles.value = [];
    heavyFilesError.value = true;
    recordingsPending.value = false;
    useAlert(error?.response?.data?.message || t('STORAGE.HEAVY_FILES_ERROR'));
  } finally {
    if (current()) isLoadingFiles.value = false;
  }
};

const fetchStorageInfo = async () => {
  storageRequestId += 1;
  const requestId = storageRequestId;
  const requestAccount = accountId.value;
  const current = () =>
    pageActive &&
    requestId === storageRequestId &&
    requestAccount === accountId.value;
  try {
    isLoading.value = storageData.value === null;
    const response = await StorageAPI.getStorage();
    if (!current()) return;
    storageData.value = response.data.storage;
  } catch (error) {
    if (!current()) return;
    useAlert(error?.response?.data?.message || t('STORAGE.FETCH_ERROR'));
  } finally {
    if (current()) isLoading.value = false;
  }
};

const fetchTrash = async () => {
  trashRequestId += 1;
  const requestId = trashRequestId;
  const requestAccount = accountId.value;
  const current = () =>
    pageActive &&
    requestId === trashRequestId &&
    requestAccount === accountId.value;
  try {
    isLoadingTrash.value = true;
    const response = await StorageAPI.getTrash();
    if (!current()) return;
    trashData.value = response.data || {
      total_count: 0,
      total_bytes: 0,
      items: [],
    };
  } catch (error) {
    if (!current()) return;
    useAlert(error?.response?.data?.message || t('STORAGE.FETCH_ERROR'));
  } finally {
    if (current()) isLoadingTrash.value = false;
  }
};

const refreshStorage = async () => {
  storageRequestId += 1;
  const requestId = storageRequestId;
  const requestAccount = accountId.value;
  const current = () =>
    pageActive &&
    requestId === storageRequestId &&
    requestAccount === accountId.value;
  try {
    isRefreshing.value = true;
    const response = await StorageAPI.refresh();
    if (!current()) return;
    storageData.value = response.data.storage;
    const status = response.data.refresh_status;
    const alertKey = {
      queued: 'STORAGE.REFRESH_QUEUED',
      pending: 'STORAGE.REFRESH_PENDING',
      idle: 'STORAGE.REFRESH_SUCCESS',
    }[status];
    useAlert(t(alertKey || 'STORAGE.REFRESH_ERROR'));
    if (activeTab.value === 'cleaner') await fetchHeavyFiles();
    await fetchTrash();
  } catch (error) {
    if (!current()) return;
    useAlert(error?.response?.data?.message || t('STORAGE.REFRESH_ERROR'));
  } finally {
    if (current()) isRefreshing.value = false;
  }
};

const reloadStorageAfterAction = async () => {
  previewRequestId += 1;
  previewData.value = null;
  await Promise.all([
    fetchStorageInfo(),
    fetchTrash(),
    ...(activeTab.value === 'cleaner' ? [fetchHeavyFiles()] : []),
  ]);
};

watch(
  () => accountId.value,
  () => {
    heavyFilesRequestId += 1;
    storageRequestId += 1;
    trashRequestId += 1;
    previewRequestId += 1;
    storageData.value = null;
    heavyFiles.value = [];
    trashData.value = { total_count: 0, total_bytes: 0, items: [] };
    previewData.value = null;
    recordingsPending.value = false;
    isRefreshing.value = false;
    reloadStorageAfterAction();
  }
);

const onFilterChange = () => {
  if (activeTab.value === 'cleaner') fetchHeavyFiles();
};

const onCleanerTabClick = async () => {
  activeTab.value = 'cleaner';
  await Promise.all([fetchHeavyFiles(), fetchTrash()]);
};

const runPreview = async () => {
  previewRequestId += 1;
  const requestId = previewRequestId;
  const requestAccount = accountId.value;
  const current = () =>
    pageActive &&
    requestId === previewRequestId &&
    requestAccount === accountId.value;
  try {
    isPreviewing.value = true;
    previewData.value = null;
    const params = {
      file_type: cleanerFileType.value,
      older_than_months: cleanerMonths.value,
    };
    if (cleanerInboxId.value) {
      params.inbox_id = cleanerInboxId.value;
    }
    const response = await StorageAPI.previewCleanup(params);
    if (!current()) return;
    previewData.value = response.data;
  } catch (error) {
    if (!current()) return;
    useAlert(error?.response?.data?.message || t('STORAGE.CLEANER.MOVE_ERROR'));
  } finally {
    if (current()) isPreviewing.value = false;
  }
};

const executeMoveToTrash = async () => {
  if (!previewData.value || previewData.value.total_count === 0) return;
  const count = previewData.value.total_count;
  const size =
    previewData.value.total_human || formatBytes(previewData.value.total_bytes);
  const confirmMsg = t('STORAGE.CLEANER.MOVE_CONFIRM', { count, size });

  // eslint-disable-next-line no-alert
  if (!window.confirm(confirmMsg)) return;

  try {
    isMovingToTrash.value = true;
    const params = {
      file_type: cleanerFileType.value,
      older_than_months: cleanerMonths.value,
      preview_token: previewData.value.confirmation_token,
      confirmed: true,
    };
    if (cleanerInboxId.value) {
      params.inbox_id = cleanerInboxId.value;
    }
    const response = await StorageAPI.moveToTrash(params);
    useAlert(
      t('STORAGE.CLEANER.MOVE_SUCCESS', {
        count: response.data.moved_count,
        size: formatBytes(response.data.moved_bytes),
      })
    );
    await reloadStorageAfterAction();
  } catch (error) {
    useAlert(error?.response?.data?.message || t('STORAGE.CLEANER.MOVE_ERROR'));
  } finally {
    isMovingToTrash.value = false;
  }
};

const restoreTrashItem = async item => {
  try {
    isRestoring.value = true;
    await StorageAPI.restoreTrash({
      item_type: item.item_type,
      item_id: item.id,
    });
    useAlert(t('STORAGE.TRASH.RESTORE_SUCCESS'));
    await reloadStorageAfterAction();
  } catch (error) {
    useAlert(error?.response?.data?.message || t('STORAGE.FETCH_ERROR'));
  } finally {
    isRestoring.value = false;
  }
};

const restoreAllTrash = async () => {
  // eslint-disable-next-line no-alert
  if (!window.confirm(t('STORAGE.TRASH.RESTORE_CONFIRM'))) return;

  try {
    isRestoring.value = true;
    await StorageAPI.restoreTrash({ restore_all: true });
    useAlert(t('STORAGE.TRASH.RESTORE_ALL_SUCCESS'));
    await reloadStorageAfterAction();
  } catch (error) {
    useAlert(error?.response?.data?.message || t('STORAGE.FETCH_ERROR'));
  } finally {
    isRestoring.value = false;
  }
};

const purgeTrashItem = async item => {
  // eslint-disable-next-line no-alert
  if (!window.confirm(t('STORAGE.TRASH.PURGE_ITEM_CONFIRM'))) return;

  try {
    isPurging.value = true;
    await StorageAPI.emptyTrash({
      item_type: item.item_type,
      item_id: item.id,
      confirmed: true,
    });
    useAlert(t('STORAGE.TRASH.PURGE_SUCCESS'));
    await reloadStorageAfterAction();
  } catch (error) {
    useAlert(error?.response?.data?.message || t('STORAGE.FETCH_ERROR'));
  } finally {
    isPurging.value = false;
  }
};

const emptyAllTrash = async () => {
  // eslint-disable-next-line no-alert
  if (!window.confirm(t('STORAGE.TRASH.EMPTY_CONFIRM'))) return;

  try {
    isPurging.value = true;
    await StorageAPI.emptyTrash({ confirmed: true });
    useAlert(t('STORAGE.TRASH.EMPTY_SUCCESS'));
    await reloadStorageAfterAction();
  } catch (error) {
    useAlert(error?.response?.data?.message || t('STORAGE.FETCH_ERROR'));
  } finally {
    isPurging.value = false;
  }
};

const isUnlimited = computed(() => !!storageData.value?.unlimited);
const usagePercent = computed(() => storageData.value?.usage_percent || 0);

const storageAlertLevel = computed(() => {
  if (isUnlimited.value || usagePercent.value < 80) return 'normal';
  return usagePercent.value >= 95 ? 'critical' : 'warning';
});

const shouldShowStorageAlert = computed(() => {
  const now = storageAlertClock.value;
  const dismissal = storageAlertDismissal.value;
  return (
    storageAlertLevel.value !== 'normal' &&
    (!dismissal ||
      dismissal.level !== storageAlertLevel.value ||
      now >= dismissal.until)
  );
});

const dismissStorageAlert = () => {
  const dismissal = {
    level: storageAlertLevel.value,
    until: Date.now() + 24 * 60 * 60 * 1000,
  };
  storageAlertDismissal.value = dismissal;
  try {
    window.localStorage.setItem(
      `storage-alert:${accountId.value}`,
      JSON.stringify(dismissal)
    );
  } catch {
    /* Storage can be disabled by the browser; keep the dismissal in memory. */
  }
};

onMounted(async () => {
  try {
    const saved = window.localStorage.getItem(
      `storage-alert:${accountId.value}`
    );
    storageAlertDismissal.value = saved ? JSON.parse(saved) : null;
  } catch {
    storageAlertDismissal.value = null;
  }
  storageAlertTimer = window.setInterval(() => {
    storageAlertClock.value = Date.now();
  }, 60 * 1000);
  await fetchStorageInfo();
  await fetchTrash();
  if (!pageActive) return;
  storagePollTimer = window.setInterval(() => {
    const storage = storageData.value;
    if (
      storage?.refresh_status !== 'failed' &&
      (storage?.calculating || storage?.refresh_pending || storage?.stale)
    ) {
      if (!isLoading.value && !isRefreshing.value) fetchStorageInfo();
    }
    if (
      activeTab.value === 'cleaner' &&
      recordingsPending.value &&
      recordingsRefreshStatus.value !== 'failed' &&
      !isLoadingFiles.value
    )
      fetchHeavyFiles();
  }, 10000);
});

onBeforeUnmount(() => {
  pageActive = false;
  window.clearInterval(storageAlertTimer);
  window.clearInterval(storagePollTimer);
});

const quotaStatus = computed(() => {
  if (isUnlimited.value) return 'neutral';
  if (usagePercent.value >= 95) return 'bad';
  if (usagePercent.value >= 80) return 'warn';
  return 'good';
});

const statusText = computed(() => {
  if (isUnlimited.value) return t('STORAGE.OVERVIEW.UNLIMITED');
  if (usagePercent.value >= 95) return t('STORAGE.OVERVIEW.CRITICAL');
  if (usagePercent.value >= 80) return t('STORAGE.OVERVIEW.WARNING');
  return t('STORAGE.OVERVIEW.NORMAL');
});

const breakdown = computed(() => storageData.value?.breakdown || {});
const inboxesList = computed(
  () => storageData.value?.breakdown?.by_inbox || []
);
const trashTotalCount = computed(() => trashData.value?.total_count || 0);
const trashTotalBytes = computed(() => trashData.value?.total_bytes || 0);

const kpiItems = computed(() => {
  const data = storageData.value || {};
  let deltaTone = 'up';
  if (usagePercent.value >= 95) {
    deltaTone = 'down';
  } else if (usagePercent.value >= 80) {
    deltaTone = 'neutral';
  }

  return [
    {
      key: 'used',
      label: t('STORAGE.OVERVIEW.USED'),
      value: formatBytes(data.consumed_bytes),
      delta: isUnlimited.value
        ? { label: '∞', tone: 'neutral' }
        : { label: `${usagePercent.value}%`, tone: deltaTone },
    },
    {
      key: 'limit',
      label: t('STORAGE.OVERVIEW.LIMIT'),
      value: isUnlimited.value
        ? t('STORAGE.OVERVIEW.UNLIMITED')
        : formatBytes(data.total_limit_bytes),
    },
    {
      key: 'available',
      label: t('STORAGE.OVERVIEW.AVAILABLE'),
      value: isUnlimited.value ? '∞' : formatBytes(data.available_bytes),
    },
    {
      key: 'trash',
      label: t('STORAGE.OVERVIEW.IN_TRASH'),
      value: formatBytes(trashTotalBytes.value),
      note: `${trashTotalCount.value} ${t('STORAGE.INBOXES.FILES_COUNT')}`,
    },
  ];
});

const typeCards = computed(() => {
  const bd = breakdown.value;

  const items = [
    {
      key: 'recordings',
      title: t('STORAGE.TYPES.RECORDINGS'),
      dotClass: 'bg-n-teal-9',
      bytes: bd.recordings || 0,
    },
    {
      key: 'audio',
      title: t('STORAGE.TYPES.AUDIO'),
      dotClass: 'bg-n-blue-9',
      bytes: bd.audio || 0,
    },
    {
      key: 'images',
      title: t('STORAGE.TYPES.IMAGES'),
      dotClass: 'bg-n-iris-9',
      bytes: bd.images || 0,
    },
    {
      key: 'videos',
      title: t('STORAGE.TYPES.VIDEOS'),
      dotClass: 'bg-n-amber-9',
      bytes: bd.videos || 0,
    },
    {
      key: 'documents',
      title: t('STORAGE.TYPES.DOCUMENTS'),
      dotClass: 'bg-n-ruby-9',
      bytes: bd.documents || 0,
    },
    {
      key: 'captain',
      title: t('STORAGE.TYPES.CAPTAIN'),
      dotClass: 'bg-n-teal-11',
      bytes: bd.captain || 0,
    },
    {
      key: 'other',
      title: t('STORAGE.TYPES.OTHER'),
      dotClass: 'bg-n-slate-8',
      bytes: bd.other || 0,
    },
  ];

  const total =
    Math.max(
      bd.total || 0,
      items.reduce((sum, item) => sum + item.bytes, 0)
    ) || 1;

  return items.map(item => ({
    ...item,
    formatted: formatBytes(item.bytes),
    percent: Math.min(100, Math.round((item.bytes / total) * 100)),
  }));
});

const inboxesRows = computed(() => {
  const total =
    Math.max(
      storageData.value?.consumed_bytes || 0,
      inboxesList.value.reduce((sum, item) => sum + (item.bytes || 0), 0)
    ) || 1;

  return inboxesList.value.map(inbox => ({
    ...inbox,
    formattedBytes: formatBytes(inbox.bytes),
    sharePercent: Math.min(100, Math.round(((inbox.bytes || 0) / total) * 100)),
  }));
});

const typeColumns = computed(() => [
  { key: 'title', label: t('STORAGE.HEAVY_FILES.COLUMNS.TYPE') },
  {
    key: 'formatted',
    label: t('STORAGE.HEAVY_FILES.COLUMNS.SIZE'),
    numeric: true,
    align: 'end',
  },
  {
    key: 'percent',
    label: t('STORAGE.TYPES.SHARE'),
    numeric: true,
    align: 'end',
  },
]);

const inboxColumns = computed(() => [
  { key: 'name', label: t('STORAGE.HEAVY_FILES.COLUMNS.INBOX') },
  {
    key: 'files_count',
    label: t('STORAGE.OVERVIEW.FILES'),
    numeric: true,
    align: 'end',
  },
  {
    key: 'formattedBytes',
    label: t('STORAGE.HEAVY_FILES.COLUMNS.SIZE'),
    numeric: true,
    align: 'end',
  },
  {
    key: 'sharePercent',
    label: t('STORAGE.TYPES.SHARE'),
    numeric: true,
    align: 'end',
  },
]);

const getFileTypeIcon = type => {
  switch (type) {
    case 'recording':
    case 'recordings':
    case 'original_recording':
      return 'i-lucide-phone';
    case 'audio':
      return 'i-lucide-mic';
    case 'image':
    case 'images':
      return 'i-lucide-image';
    case 'video':
    case 'videos':
      return 'i-lucide-film';
    case 'file':
    case 'document':
    case 'documents':
      return 'i-lucide-file-text';
    case 'captain':
      return 'i-lucide-book-open';
    default:
      return 'i-lucide-paperclip';
  }
};

const getFileTypeName = type => {
  switch (type) {
    case 'recording':
    case 'recordings':
    case 'original_recording':
      return t('STORAGE.TYPES.RECORDINGS');
    case 'audio':
      return t('STORAGE.TYPES.AUDIO');
    case 'image':
      return t('STORAGE.TYPES.IMAGES');
    case 'video':
      return t('STORAGE.TYPES.VIDEOS');
    case 'file':
    case 'document':
      return t('STORAGE.TYPES.DOCUMENTS');
    default:
      return t('STORAGE.TYPES.OTHER');
  }
};
</script>

<template>
  <SettingsLayout
    :is-loading="isLoading"
    :loading-message="$t('STORAGE.LOADING')"
  >
    <template #header>
      <BaseSettingsHeader
        :title="$t('STORAGE.TITLE')"
        :description="$t('STORAGE.DESCRIPTION')"
      >
        <template #actions>
          <Button
            type="button"
            size="sm"
            color="slate"
            variant="outline"
            icon="i-lucide-refresh-cw"
            :disabled="isRefreshing"
            :is-loading="isRefreshing"
            @click="refreshStorage"
          >
            <span>{{
              isRefreshing ? $t('STORAGE.REFRESHING') : $t('STORAGE.REFRESH')
            }}</span>
          </Button>
        </template>
      </BaseSettingsHeader>
    </template>

    <template #body>
      <div
        v-if="!isLoading && storageData?.calculating"
        class="rounded-ds-card border border-solid border-n-weak bg-n-solid-2 px-5 py-4 text-body-main text-n-slate-12"
        role="status"
      >
        {{
          $t(
            storageData.refresh_status === 'failed'
              ? 'STORAGE.REFRESH_ERROR'
              : 'STORAGE.CALCULATING'
          )
        }}
      </div>
      <div v-else-if="!isLoading && storageData" class="space-y-6">
        <p
          v-if="storageData.refresh_pending || storageData.stale"
          class="mb-0 text-xs text-n-slate-11"
          role="status"
        >
          {{
            $t(
              storageData.refresh_status === 'failed'
                ? 'STORAGE.REFRESH_ERROR'
                : 'STORAGE.REFRESH_PENDING'
            )
          }}
        </p>

        <!-- Storage Threshold Alert Banner (80% / 95%) -->
        <div
          v-if="shouldShowStorageAlert"
          class="flex flex-col items-start justify-between gap-4 rounded-ds-card border border-solid p-4 sm:flex-row sm:items-center"
          :class="
            usagePercent >= 95
              ? 'border-n-ruby-6 bg-n-ruby-2 text-n-ruby-11'
              : 'border-n-amber-6 bg-n-amber-2 text-n-amber-11'
          "
        >
          <div class="flex items-start gap-3">
            <span
              class="mt-0.5 size-5 shrink-0"
              :class="
                usagePercent >= 95
                  ? 'i-lucide-alert-octagon'
                  : 'i-lucide-alert-triangle'
              "
              aria-hidden="true"
            />
            <div>
              <h4 class="m-0 text-sm font-semibold">
                {{
                  usagePercent >= 95
                    ? $t('STORAGE.ALERTS.CRITICAL_TITLE', {
                        percentage: usagePercent,
                      })
                    : $t('STORAGE.ALERTS.WARNING_TITLE', {
                        percentage: usagePercent,
                      })
                }}
              </h4>
              <p class="mt-1 mb-0 text-xs opacity-90">
                {{
                  usagePercent >= 95
                    ? $t('STORAGE.ALERTS.CRITICAL_MESSAGE', {
                        used: formatBytes(storageData.consumed_bytes),
                        limit: formatBytes(storageData.total_limit_bytes),
                      })
                    : $t('STORAGE.ALERTS.WARNING_MESSAGE', {
                        used: formatBytes(storageData.consumed_bytes),
                        limit: formatBytes(storageData.total_limit_bytes),
                      })
                }}
              </p>
            </div>
          </div>
          <div class="flex shrink-0 items-center gap-2">
            <Button
              type="button"
              class="shrink-0 whitespace-nowrap"
              :color="usagePercent >= 95 ? 'ruby' : 'amber'"
              size="sm"
              @click="onCleanerTabClick"
            >
              {{ $t('STORAGE.ALERTS.CLEAN_BUTTON') }}
            </Button>
            <Button
              type="button"
              color="slate"
              variant="link"
              size="xs"
              @click="dismissStorageAlert"
            >
              {{ $t('STORAGE.ALERTS.DISMISS') }}
            </Button>
          </div>
        </div>

        <!-- Deloitte-Reports KPI Row -->
        <DsStatGroup
          variant="cards"
          :items="kpiItems"
          data-test="storage-kpi-cards"
        />

        <!-- Quota Utilization Bar Card -->
        <DsCard
          :title="$t('STORAGE.OVERVIEW.TITLE')"
          :subtitle="`${$t('STORAGE.OVERVIEW.LAST_UPDATED')}: ${formatDate(storageData.last_updated_at)}`"
        >
          <template #actions>
            <DsStatusDot :status="quotaStatus" :label="statusText" />
          </template>
          <div class="space-y-2.5 pt-1">
            <DsMeter
              :value="isUnlimited ? 100 : usagePercent"
              :max="100"
              :tone="isUnlimited ? 'slate' : 'auto'"
              :formatted-value="isUnlimited ? '∞' : `${usagePercent}%`"
              :label="$t('STORAGE.OVERVIEW.TITLE')"
            />
            <div
              class="flex flex-wrap items-center justify-between gap-2 text-xs text-n-slate-11 tabular-nums"
            >
              <span>
                {{ formatBytes(storageData.consumed_bytes) }}
              </span>
              <span>
                {{
                  isUnlimited
                    ? $t('STORAGE.OVERVIEW.UNLIMITED')
                    : `${formatBytes(storageData.total_limit_bytes)} · ${$t('STORAGE.OVERVIEW.AVAILABLE')}: ${formatBytes(storageData.available_bytes)}`
                }}
              </span>
            </div>
          </div>
        </DsCard>

        <!-- Navigation Tabs -->
        <div class="flex items-center gap-2 border-b border-n-weak">
          <button
            type="button"
            class="-mb-px flex items-center gap-1.5 rounded-none border-b-2 border-solid px-4 py-2.5 text-sm font-medium transition-colors"
            :class="
              activeTab === 'overview'
                ? 'border-n-brand text-n-slate-12'
                : 'border-transparent text-n-slate-11 hover:text-n-slate-12'
            "
            @click="activeTab = 'overview'"
          >
            <span class="i-lucide-bar-chart-3 size-4" aria-hidden="true" />
            <span>{{ $t('STORAGE.TABS.OVERVIEW') }}</span>
          </button>
          <button
            type="button"
            class="-mb-px flex items-center gap-2 rounded-none border-b-2 border-solid px-4 py-2.5 text-sm font-medium transition-colors"
            :class="
              activeTab === 'cleaner'
                ? 'border-n-brand text-n-slate-12'
                : 'border-transparent text-n-slate-11 hover:text-n-slate-12'
            "
            @click="onCleanerTabClick"
          >
            <span
              class="i-lucide-sliders-horizontal size-4"
              aria-hidden="true"
            />
            <span>{{ $t('STORAGE.TABS.CLEANER') }}</span>
            <span
              v-if="trashTotalCount > 0"
              class="rounded-full bg-n-amber-3 px-2 py-0.5 text-[11px] font-semibold tabular-nums text-n-amber-11"
            >
              {{ trashTotalCount }}
            </span>
          </button>
        </div>

        <!-- TAB 1: OVERVIEW -->
        <div v-if="activeTab === 'overview'" class="space-y-6">
          <!-- Data Type Breakdown Table -->
          <DsCard
            :title="$t('STORAGE.TYPES.TITLE')"
            :padded="false"
            data-test="storage-types-card"
          >
            <DsTable
              :columns="typeColumns"
              :rows="typeCards"
              row-key="key"
              :show-empty-state="false"
            >
              <template #cell-title="{ row }">
                <div
                  class="flex items-center gap-2.5"
                  data-test="storage-type-row"
                >
                  <span
                    class="size-2 shrink-0 rounded-full"
                    :class="row.dotClass"
                    aria-hidden="true"
                  />
                  <span
                    class="size-4 shrink-0 text-n-slate-10"
                    :class="getFileTypeIcon(row.key)"
                    aria-hidden="true"
                  />
                  <span class="text-sm font-medium text-n-slate-12">
                    {{ row.title }}
                  </span>
                </div>
              </template>
              <template #cell-formatted="{ row }">
                <span class="font-medium text-n-slate-12 tabular-nums">
                  {{ row.formatted }}
                </span>
              </template>
              <template #cell-percent="{ row }">
                <div class="ms-auto w-36 max-w-full">
                  <DsMeter
                    :value="row.percent"
                    :max="100"
                    tone="slate"
                    align="end"
                    :formatted-value="`${row.percent}%`"
                  />
                </div>
              </template>
            </DsTable>
          </DsCard>

          <!-- Inboxes Storage Consumption Table -->
          <DsCard
            v-if="inboxesList.length > 0"
            :title="$t('STORAGE.INBOXES.TITLE')"
            :padded="false"
            data-test="storage-inboxes-card"
          >
            <DsTable
              :columns="inboxColumns"
              :rows="inboxesRows"
              row-key="id"
              :show-empty-state="false"
            >
              <template #cell-name="{ row }">
                <div
                  class="flex min-w-0 items-center gap-2.5"
                  data-test="storage-inbox-card"
                >
                  <div
                    class="grid size-7 shrink-0 place-items-center rounded-lg bg-n-alpha-2"
                  >
                    <ChannelIcon class="size-4 text-n-slate-10" :inbox="row" />
                  </div>
                  <span class="truncate text-sm font-medium text-n-slate-12">
                    {{ row.name }}
                  </span>
                </div>
              </template>
              <template #cell-files_count="{ row }">
                <span class="text-xs text-n-slate-11 tabular-nums">
                  {{
                    `${row.files_count} ${$t('STORAGE.INBOXES.FILES_COUNT')}`
                  }}
                </span>
              </template>
              <template #cell-formattedBytes="{ row }">
                <span class="font-medium text-n-slate-12 tabular-nums">
                  {{ row.formattedBytes }}
                </span>
              </template>
              <template #cell-sharePercent="{ row }">
                <div class="ms-auto w-36 max-w-full">
                  <DsMeter
                    :value="row.sharePercent"
                    :max="100"
                    tone="slate"
                    align="end"
                    :formatted-value="`${row.sharePercent}%`"
                  />
                </div>
              </template>
            </DsTable>
          </DsCard>
        </div>

        <!-- TAB 2: CLEANER & TRASH -->
        <div v-else-if="activeTab === 'cleaner'" class="space-y-6">
          <!-- Smart Cleaner Form Card -->
          <DsCard :padded="false">
            <template #header>
              <div class="space-y-1">
                <h3
                  class="m-0 flex items-center gap-2 text-sm font-semibold text-n-slate-12"
                >
                  <span
                    class="i-lucide-sparkles size-4 text-n-slate-10"
                    aria-hidden="true"
                  />
                  <span>{{ $t('STORAGE.CLEANER.TITLE') }}</span>
                </h3>
                <p class="m-0 text-xs leading-relaxed text-n-slate-11">
                  {{ $t('STORAGE.CLEANER.SUBTITLE') }}
                </p>
              </div>
            </template>

            <div class="divide-y divide-n-weak border-t border-n-weak">
              <div class="grid gap-5 px-5 py-4">
                <!-- Cleaner Filters Form -->
                <div class="grid grid-cols-1 gap-4 sm:grid-cols-3">
                  <div class="flex flex-col gap-1.5">
                    <label class="text-xs font-medium text-n-slate-11">
                      {{ $t('STORAGE.CLEANER.FILE_TYPE') }}
                    </label>
                    <select
                      v-model="cleanerFileType"
                      class="w-full !mb-0 rounded-lg bg-n-alpha-black2 text-sm text-n-slate-12 outline outline-1 -outline-offset-1 outline-n-weak"
                    >
                      <option value="all">
                        {{ $t('STORAGE.CLEANER.ALL_TYPES') }}
                      </option>
                      <option value="recordings">
                        {{ $t('STORAGE.TYPES.RECORDINGS') }}
                      </option>
                      <option value="audio">
                        {{ $t('STORAGE.TYPES.AUDIO') }}
                      </option>
                      <option value="image">
                        {{ $t('STORAGE.TYPES.IMAGES') }}
                      </option>
                      <option value="video">
                        {{ $t('STORAGE.TYPES.VIDEOS') }}
                      </option>
                      <option value="file">
                        {{ $t('STORAGE.TYPES.DOCUMENTS') }}
                      </option>
                    </select>
                  </div>

                  <div class="flex flex-col gap-1.5">
                    <label class="text-xs font-medium text-n-slate-11">
                      {{ $t('STORAGE.CLEANER.OLDER_THAN') }}
                    </label>
                    <select
                      v-model="cleanerMonths"
                      class="w-full !mb-0 rounded-lg bg-n-alpha-black2 text-sm text-n-slate-12 outline outline-1 -outline-offset-1 outline-n-weak"
                    >
                      <option :value="1">
                        {{ $t('STORAGE.CLEANER.OLDER_1_MONTH') }}
                      </option>
                      <option :value="3">
                        {{ $t('STORAGE.CLEANER.OLDER_3_MONTHS') }}
                      </option>
                      <option :value="6">
                        {{ $t('STORAGE.CLEANER.OLDER_6_MONTHS') }}
                      </option>
                      <option :value="12">
                        {{ $t('STORAGE.CLEANER.OLDER_1_YEAR') }}
                      </option>
                    </select>
                  </div>

                  <div class="flex flex-col gap-1.5">
                    <label class="text-xs font-medium text-n-slate-11">
                      {{ $t('STORAGE.HEAVY_FILES.COLUMNS.INBOX') }}
                    </label>
                    <select
                      v-model="cleanerInboxId"
                      class="w-full !mb-0 truncate rounded-lg bg-n-alpha-black2 text-sm text-n-slate-12 outline outline-1 -outline-offset-1 outline-n-weak"
                    >
                      <option value="">
                        {{ $t('STORAGE.HEAVY_FILES.ALL_INBOXES') }}
                      </option>
                      <option
                        v-for="inbox in inboxesList"
                        :key="inbox.id"
                        :value="inbox.id"
                      >
                        {{ inbox.name }}
                      </option>
                    </select>
                  </div>
                </div>

                <!-- Preview action button -->
                <div class="flex items-center gap-3">
                  <Button
                    type="button"
                    size="sm"
                    :disabled="isPreviewing"
                    :is-loading="isPreviewing"
                    @click="runPreview"
                  >
                    <span>{{
                      isPreviewing
                        ? $t('STORAGE.CLEANER.PREVIEWING')
                        : $t('STORAGE.CLEANER.PREVIEW_BUTTON')
                    }}</span>
                  </Button>
                </div>
              </div>

              <!-- Preview Result Panel -->
              <div v-if="previewData" class="grid gap-4 bg-n-blue-2 px-5 py-4">
                <div class="flex items-center justify-between">
                  <h4 class="m-0 text-sm font-semibold text-n-blue-12">
                    {{ $t('STORAGE.CLEANER.PREVIEW_TITLE') }}
                  </h4>
                  <span
                    class="font-mono text-xs font-semibold tabular-nums text-n-blue-11"
                  >
                    {{
                      previewData.total_human ||
                      formatBytes(previewData.total_bytes)
                    }}
                  </span>
                </div>

                <div
                  v-if="previewData.total_count === 0"
                  class="text-xs text-n-slate-11"
                >
                  {{ $t('STORAGE.CLEANER.NO_MATCHING_FILES') }}
                </div>
                <div v-else class="space-y-3">
                  <div
                    class="grid grid-cols-2 gap-3 text-xs tabular-nums sm:grid-cols-4"
                  >
                    <div class="min-w-0">
                      <span class="block text-n-slate-11">{{
                        $t('STORAGE.CLEANER.FOUND_FILES')
                      }}</span>
                      <strong class="text-sm text-n-slate-12">{{
                        previewData.total_count
                      }}</strong>
                    </div>
                    <div class="min-w-0">
                      <span class="block text-n-slate-11">{{
                        $t('STORAGE.CLEANER.TO_TRASH_SIZE')
                      }}</span>
                      <strong class="text-sm text-n-slate-12">{{
                        previewData.total_human ||
                        formatBytes(previewData.total_bytes)
                      }}</strong>
                    </div>
                    <div class="min-w-0">
                      <span class="block text-n-slate-11">{{
                        $t('STORAGE.TYPES.RECORDINGS')
                      }}</span>
                      <strong class="text-sm text-n-slate-12">{{
                        `${previewData.recordings_count} (${formatBytes(previewData.recordings_bytes)})`
                      }}</strong>
                    </div>
                    <div class="min-w-0">
                      <span class="block text-n-slate-11">{{
                        $t('STORAGE.TYPES.DOCUMENTS')
                      }}</span>
                      <strong class="text-sm text-n-slate-12">{{
                        `${previewData.attachments_count} (${formatBytes(previewData.attachments_bytes)})`
                      }}</strong>
                    </div>
                  </div>

                  <!-- Retention notice -->
                  <p class="mb-0 flex items-start gap-2 text-xs text-n-blue-11">
                    <span
                      class="i-lucide-info mt-0.5 size-3.5 shrink-0"
                      aria-hidden="true"
                    />
                    <span>{{ $t('STORAGE.CLEANER.RETENTION_NOTICE') }}</span>
                  </p>

                  <!-- Move to trash confirm button -->
                  <Button
                    type="button"
                    color="ruby"
                    size="sm"
                    :disabled="isMovingToTrash"
                    :is-loading="isMovingToTrash"
                    @click="executeMoveToTrash"
                  >
                    <span>{{
                      isMovingToTrash
                        ? $t('STORAGE.CLEANER.MOVING')
                        : $t('STORAGE.CLEANER.MOVE_BUTTON')
                    }}</span>
                  </Button>
                </div>
              </div>
            </div>
          </DsCard>

          <!-- Heavy Files Table -->
          <DsCard
            :title="$t('STORAGE.HEAVY_FILES.TITLE')"
            :subtitle="$t('STORAGE.HEAVY_FILES.SUBTITLE')"
            :padded="false"
          >
            <div
              class="flex flex-wrap items-center gap-2 border-y border-n-weak px-5 py-3"
            >
              <select
                v-model="selectedFileType"
                class="h-8 w-auto !mb-0 rounded-lg bg-n-alpha-black2 py-1 text-sm text-n-slate-12 outline outline-1 -outline-offset-1 outline-n-weak"
                @change="onFilterChange"
              >
                <option value="all">
                  {{ $t('STORAGE.HEAVY_FILES.ALL_TYPES') }}
                </option>
                <option value="recordings">
                  {{ $t('STORAGE.TYPES.RECORDINGS') }}
                </option>
                <option value="audio">
                  {{ $t('STORAGE.TYPES.AUDIO') }}
                </option>
                <option value="images">
                  {{ $t('STORAGE.TYPES.IMAGES') }}
                </option>
                <option value="documents">
                  {{ $t('STORAGE.TYPES.DOCUMENTS') }}
                </option>
                <option value="videos">
                  {{ $t('STORAGE.TYPES.VIDEOS') }}
                </option>
              </select>

              <select
                v-if="inboxesList.length > 0"
                v-model="selectedInboxId"
                class="h-8 w-auto max-w-[160px] !mb-0 truncate rounded-lg bg-n-alpha-black2 py-1 text-sm text-n-slate-12 outline outline-1 -outline-offset-1 outline-n-weak"
                @change="onFilterChange"
              >
                <option value="">
                  {{ $t('STORAGE.HEAVY_FILES.ALL_INBOXES') }}
                </option>
                <option
                  v-for="inbox in inboxesList"
                  :key="inbox.id"
                  :value="inbox.id"
                >
                  {{ inbox.name }}
                </option>
              </select>
              <input
                v-model="selectedConversationId"
                type="number"
                min="1"
                class="reset-base h-8 w-28 rounded-lg border-0 bg-n-alpha-black2 px-3 text-sm text-n-slate-12 outline outline-1 -outline-offset-1 outline-n-weak placeholder:text-n-slate-10 hover:outline-n-slate-6 focus:outline-n-brand"
                :aria-label="$t('STORAGE.HEAVY_FILES.CONVERSATION_ID')"
                :placeholder="$t('STORAGE.HEAVY_FILES.CONVERSATION_ID')"
                @change="onFilterChange"
              />
              <input
                v-model="selectedDateFrom"
                type="date"
                class="reset-base h-8 rounded-lg border-0 bg-n-alpha-black2 px-3 text-sm text-n-slate-12 outline outline-1 -outline-offset-1 outline-n-weak hover:outline-n-slate-6 focus:outline-n-brand"
                :aria-label="$t('STORAGE.HEAVY_FILES.DATE_FROM')"
                @change="onFilterChange"
              />
              <input
                v-model="selectedDateTo"
                type="date"
                class="reset-base h-8 rounded-lg border-0 bg-n-alpha-black2 px-3 text-sm text-n-slate-12 outline outline-1 -outline-offset-1 outline-n-weak hover:outline-n-slate-6 focus:outline-n-brand"
                :aria-label="$t('STORAGE.HEAVY_FILES.DATE_TO')"
                @change="onFilterChange"
              />
            </div>

            <p
              v-if="recordingsPending && !isLoadingFiles"
              class="mb-0 px-5 pt-4 text-xs text-n-slate-11"
              role="status"
            >
              {{
                $t(
                  recordingsRefreshStatus === 'failed'
                    ? 'STORAGE.HEAVY_FILES.RECORDINGS_UNAVAILABLE'
                    : 'STORAGE.HEAVY_FILES.RECORDINGS_PENDING'
                )
              }}
            </p>

            <!-- Files list table -->
            <div
              v-if="isLoadingFiles"
              class="p-8 text-center text-xs text-n-slate-10"
            >
              {{ $t('STORAGE.LOADING') }}
            </div>
            <div
              v-else-if="heavyFiles.length === 0 && !recordingsPending"
              class="p-8 text-center text-xs text-n-slate-10"
            >
              {{
                $t(
                  heavyFilesError
                    ? 'STORAGE.HEAVY_FILES_ERROR'
                    : 'STORAGE.HEAVY_FILES.EMPTY'
                )
              }}
            </div>
            <div v-else-if="heavyFiles.length > 0" class="overflow-x-auto">
              <table class="w-full text-left text-xs">
                <thead
                  class="border-b border-n-weak bg-n-surface-1 text-xs font-medium text-n-slate-11"
                >
                  <tr>
                    <th class="px-5 py-2.5">
                      {{ $t('STORAGE.HEAVY_FILES.COLUMNS.NAME') }}
                    </th>
                    <th class="px-5 py-2.5">
                      {{ $t('STORAGE.HEAVY_FILES.COLUMNS.TYPE') }}
                    </th>
                    <th class="px-5 py-2.5">
                      {{ $t('STORAGE.HEAVY_FILES.COLUMNS.INBOX') }}
                    </th>
                    <th class="px-5 py-2.5 text-right">
                      {{ $t('STORAGE.HEAVY_FILES.COLUMNS.SIZE') }}
                    </th>
                    <th class="px-5 py-2.5">
                      {{ $t('STORAGE.HEAVY_FILES.COLUMNS.DATE') }}
                    </th>
                    <th class="px-5 py-2.5 text-right">
                      {{ $t('STORAGE.HEAVY_FILES.COLUMNS.ACTIONS') }}
                    </th>
                  </tr>
                </thead>
                <tbody class="divide-y divide-n-weak">
                  <tr
                    v-for="file in heavyFiles"
                    :key="file.id"
                    class="h-11 tabular-nums transition-colors hover:bg-n-alpha-1"
                  >
                    <td class="px-5 py-3">
                      <div
                        class="flex max-w-[280px] items-center gap-2 sm:max-w-[360px]"
                      >
                        <span
                          class="size-4 shrink-0 text-n-slate-10"
                          :class="getFileTypeIcon(file.file_type)"
                          data-test="storage-file-icon"
                          aria-hidden="true"
                        />
                        <span
                          class="truncate font-medium text-n-slate-12"
                          :title="file.name"
                        >
                          {{ file.name }}
                        </span>
                      </div>
                    </td>
                    <td class="whitespace-nowrap px-5 py-3">
                      <span
                        class="rounded-full bg-n-alpha-2 px-2 py-0.5 text-[11px] font-medium text-n-slate-12"
                      >
                        {{ getFileTypeName(file.file_type) }}
                      </span>
                    </td>
                    <td class="whitespace-nowrap px-5 py-3 text-n-slate-11">
                      {{ file.inbox_name }}
                    </td>
                    <td
                      class="whitespace-nowrap px-5 py-3 text-right font-semibold text-n-slate-12"
                    >
                      {{ file.human_size }}
                    </td>
                    <td class="whitespace-nowrap px-5 py-3 text-n-slate-11">
                      {{ formatDate(file.created_at) }}
                    </td>
                    <td class="whitespace-nowrap px-5 py-3 text-right">
                      <div class="inline-flex items-center gap-3">
                        <router-link
                          v-if="file.conversation_id"
                          :to="{
                            name: 'inbox_conversation',
                            params: {
                              conversation_id: file.conversation_id,
                            },
                          }"
                          class="font-medium text-n-blue-11 hover:underline"
                        >
                          {{
                            $t('STORAGE.HEAVY_FILES.ACTIONS.OPEN_CONVERSATION')
                          }}
                        </router-link>
                        <a
                          v-if="file.download_url"
                          :href="file.download_url"
                          target="_blank"
                          rel="noopener noreferrer"
                          class="font-medium text-n-slate-11 hover:text-n-slate-12 hover:underline"
                        >
                          {{ $t('STORAGE.HEAVY_FILES.ACTIONS.DOWNLOAD') }}
                        </a>
                      </div>
                    </td>
                  </tr>
                </tbody>
              </table>
            </div>
          </DsCard>

          <!-- Trash List Card -->
          <DsCard :padded="false">
            <template #header>
              <div>
                <h4
                  class="m-0 flex items-center gap-2 text-sm font-semibold text-n-slate-12"
                >
                  <span
                    class="i-lucide-trash-2 size-4 text-n-slate-10"
                    aria-hidden="true"
                  />
                  <span>{{ $t('STORAGE.TRASH.TITLE') }}</span>
                </h4>
                <p class="mt-0.5 mb-0 text-xs text-n-slate-11 tabular-nums">
                  {{
                    `${$t('STORAGE.TRASH.TOTAL_IN_TRASH')} ${trashTotalCount} (${formatBytes(trashTotalBytes)})`
                  }}
                </p>
              </div>
            </template>

            <template #actions>
              <div v-if="trashTotalCount > 0" class="flex items-center gap-2">
                <Button
                  type="button"
                  color="slate"
                  variant="outline"
                  size="xs"
                  icon="i-lucide-rotate-ccw"
                  :disabled="isRestoring || isPurging"
                  @click="restoreAllTrash"
                >
                  <span>{{ $t('STORAGE.TRASH.RESTORE_ALL') }}</span>
                </Button>
                <Button
                  type="button"
                  color="ruby"
                  size="xs"
                  icon="i-lucide-trash-2"
                  :disabled="isRestoring || isPurging"
                  @click="emptyAllTrash"
                >
                  <span>{{ $t('STORAGE.TRASH.EMPTY_TRASH') }}</span>
                </Button>
              </div>
            </template>

            <!-- Trash items list -->
            <div
              v-if="isLoadingTrash"
              class="border-t border-n-weak p-8 text-center text-xs text-n-slate-10"
            >
              {{ $t('STORAGE.LOADING') }}
            </div>
            <div
              v-else-if="trashData.items.length === 0"
              class="border-t border-n-weak p-8 text-center text-xs text-n-slate-10"
            >
              {{ $t('STORAGE.TRASH.EMPTY') }}
            </div>
            <div v-else class="overflow-x-auto border-t border-n-weak">
              <table class="w-full text-left text-xs">
                <thead
                  class="border-b border-n-weak bg-n-surface-1 text-xs font-medium text-n-slate-11"
                >
                  <tr>
                    <th class="px-5 py-2.5">
                      {{ $t('STORAGE.TRASH.COLUMNS.NAME') }}
                    </th>
                    <th class="px-5 py-2.5">
                      {{ $t('STORAGE.TRASH.COLUMNS.TYPE') }}
                    </th>
                    <th class="px-5 py-2.5">
                      {{ $t('STORAGE.TRASH.COLUMNS.INBOX') }}
                    </th>
                    <th class="px-5 py-2.5 text-right">
                      {{ $t('STORAGE.TRASH.COLUMNS.SIZE') }}
                    </th>
                    <th class="px-5 py-2.5">
                      {{ $t('STORAGE.TRASH.COLUMNS.DELETED_AT') }}
                    </th>
                    <th class="px-5 py-2.5">
                      {{ $t('STORAGE.TRASH.COLUMNS.EXPIRES_IN') }}
                    </th>
                    <th class="px-5 py-2.5 text-right">
                      {{ $t('STORAGE.TRASH.COLUMNS.ACTIONS') }}
                    </th>
                  </tr>
                </thead>
                <tbody class="divide-y divide-n-weak">
                  <tr
                    v-for="item in trashData.items"
                    :key="`${item.item_type}_${item.id}`"
                    class="h-11 tabular-nums transition-colors hover:bg-n-alpha-1"
                  >
                    <td class="px-5 py-3">
                      <div
                        class="flex max-w-[240px] items-center gap-2 sm:max-w-[320px]"
                      >
                        <span
                          class="size-4 shrink-0 text-n-slate-10"
                          :class="getFileTypeIcon(item.file_type)"
                          aria-hidden="true"
                        />
                        <span
                          class="truncate font-medium text-n-slate-12"
                          :title="item.file_name"
                        >
                          {{ item.file_name }}
                        </span>
                      </div>
                    </td>
                    <td class="whitespace-nowrap px-5 py-3">
                      <span
                        class="rounded-full bg-n-alpha-2 px-2 py-0.5 text-[11px] font-medium text-n-slate-12"
                      >
                        {{ getFileTypeName(item.file_type) }}
                      </span>
                    </td>
                    <td class="whitespace-nowrap px-5 py-3 text-n-slate-11">
                      {{ item.inbox_name || '—' }}
                    </td>
                    <td
                      class="whitespace-nowrap px-5 py-3 text-right font-semibold text-n-slate-12"
                    >
                      {{ formatBytes(item.byte_size) }}
                    </td>
                    <td class="whitespace-nowrap px-5 py-3 text-n-slate-11">
                      {{ formatDate(item.deleted_at) }}
                    </td>
                    <td class="whitespace-nowrap px-5 py-3">
                      <span
                        class="rounded-full px-2 py-0.5 text-[11px] font-semibold"
                        :class="
                          item.days_remaining <= 3
                            ? 'bg-n-ruby-3 text-n-ruby-11'
                            : item.days_remaining <= 7
                              ? 'bg-n-amber-3 text-n-amber-11'
                              : 'bg-n-alpha-2 text-n-slate-12'
                        "
                      >
                        {{
                          $t('STORAGE.TRASH.DAYS_LEFT', {
                            days: item.days_remaining,
                          })
                        }}
                      </span>
                    </td>
                    <td class="whitespace-nowrap px-5 py-3 text-right">
                      <div class="inline-flex items-center gap-3">
                        <Button
                          type="button"
                          color="blue"
                          variant="link"
                          size="xs"
                          :disabled="isRestoring || isPurging"
                          @click="restoreTrashItem(item)"
                        >
                          {{ $t('STORAGE.TRASH.RESTORE') }}
                        </Button>
                        <Button
                          type="button"
                          color="ruby"
                          variant="link"
                          size="xs"
                          :disabled="isRestoring || isPurging"
                          @click="purgeTrashItem(item)"
                        >
                          {{ $t('STORAGE.TRASH.PURGE') }}
                        </Button>
                      </div>
                    </td>
                  </tr>
                </tbody>
              </table>
            </div>
          </DsCard>
        </div>
      </div>
    </template>
  </SettingsLayout>
</template>

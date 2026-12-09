<script setup>
import { computed, ref } from 'vue';
import { useI18n } from 'vue-i18n';
import { useRouter } from 'vue-router';
import { OnClickOutside } from '@vueuse/components';
import { useEventListener } from '@vueuse/core';

import { useAlert } from 'dashboard/composables';
import { useMapGetter, useStore } from 'dashboard/composables/store';
import { conversationUrl, frontendURL } from 'dashboard/helper/URLHelper';
import { getNotificationCommunicationThreadId } from 'dashboard/helper/communicationThreadHelper';
import { shortTimestamp } from 'shared/helpers/timeHelper';

import Button from 'dashboard/components-next/button/Button.vue';
import Spinner from 'dashboard/components-next/spinner/Spinner.vue';
import TeleportWithDirection from 'dashboard/components-next/TeleportWithDirection.vue';

const props = defineProps({
  sidebarOffset: {
    type: Number,
    default: 44,
  },
});

const { t } = useI18n();
const router = useRouter();
const store = useStore();

// Page size of the notifications API (NotificationFinder::RESULTS_PER_PAGE).
const PER_PAGE = 15;

// Maps a tab to the `includes` filter of the notifications API.
const TAB_STATUS = {
  all: 'read',
  archive: 'archived',
  new: '',
};

// Pages opened by notifications that are not about a conversation; the same
// links as in the notification emails.
const ACTOR_ROUTES = {
  'Crm::Task': { name: 'crm_tasks_index', queryKey: 'taskId' },
  'Crm::Deal': { name: 'crm_deals_index', queryKey: 'dealId' },
  'Scheduling::Appointment': {
    name: 'scheduling_calendar',
    queryKey: 'appointmentId',
  },
};

const isOpen = ref(false);
const activeTab = ref('new');
// The last notification the server returned: the next page starts right
// after it, so notifications archived or added meanwhile never shift it.
const cursor = ref(null);
// The last page was full, so the server may have more.
const hasMore = ref(false);
let latestRequest = 0;

const accountId = useMapGetter('getCurrentAccountId');
const meta = useMapGetter('notifications/getMeta');
const recordsGetter = useMapGetter('notifications/getFilteredNotificationsV4');
const uiFlags = useMapGetter('notifications/getUIFlags');

const tabs = computed(() => [
  { key: 'new', label: t('INBOX.NOTIFICATION_MODAL.TABS.NEW') },
  { key: 'archive', label: t('INBOX.NOTIFICATION_MODAL.TABS.ARCHIVE') },
  { key: 'all', label: t('INBOX.NOTIFICATION_MODAL.TABS.ALL') },
]);

const notifications = computed(() => {
  const records = recordsGetter.value({ sortOrder: 'desc' });
  if (activeTab.value === 'new') {
    return records.filter(notification => !notification.readAt);
  }
  if (activeTab.value === 'archive') {
    return records.filter(notification => notification.readAt);
  }
  return records;
});

const hasUnreadNotifications = computed(() => {
  if (Number(meta.value.unreadCount) > 0) return true;
  return notifications.value.some(notification => !notification.readAt);
});

const fetchNotifications = async ({ reset = true } = {}) => {
  latestRequest += 1;
  const request = latestRequest;
  if (reset) {
    cursor.value = null;
    hasMore.value = false;
    await store.dispatch('notifications/clear');
  }

  const isFirstPage = !cursor.value;
  const query = { sortOrder: 'desc', status: TAB_STATUS[activeTab.value] };
  const response = await store.dispatch(
    'notifications/index',
    isFirstPage ? { page: 1, ...query } : { ...query, cursor: cursor.value }
  );
  // A newer request (another tab, a reopened panel) owns the paging state.
  if (request !== latestRequest || !response) return;

  const { payload = [], meta: pageMeta = {} } = response;
  const last = payload[payload.length - 1];
  if (last) {
    cursor.value = { id: last.id, lastActivityAt: last.last_activity_at };
  }
  // The first page also knows the tab total, which rules out an empty page
  // when the tab holds exactly one full page.
  hasMore.value =
    payload.length >= PER_PAGE &&
    !(isFirstPage && Number(pageMeta.count) <= payload.length);
};

const changeTab = async tab => {
  if (activeTab.value === tab) return;
  activeTab.value = tab;
  await fetchNotifications();
};

const loadMore = () => fetchNotifications({ reset: false });

// Archiving marks only this notification as read; other notifications of the
// same conversation stay in "New".
const archive = async notification => {
  if (notification.readAt) return false;

  const archived = await store.dispatch('notifications/archive', {
    id: notification.id,
    unreadCount: Number(meta.value.unreadCount || 0),
  });
  if (archived) useAlert(t('INBOX.NOTIFICATION_MODAL.ARCHIVED'));
  return archived;
};

const archiveNotification = async notification => {
  const archived = await archive(notification);
  // The New tab must not look empty while the server has more.
  if (
    archived &&
    activeTab.value === 'new' &&
    !notifications.value.length &&
    hasMore.value
  ) {
    await loadMore();
  }
};

const archiveAll = async () => {
  try {
    await store.dispatch('notifications/readAll');
  } catch {
    // The store keeps the unread state when the request fails.
    return;
  }
  useAlert(t('INBOX.NOTIFICATION_MODAL.ARCHIVED_ALL'));
  // Nothing is unread any more, and the archive now also holds notifications
  // above the loaded pages.
  if (activeTab.value === 'new') hasMore.value = false;
  if (activeTab.value === 'archive') await fetchNotifications();
};

const close = () => {
  isOpen.value = false;
};

const conversationRoute = notification => {
  // Conversations inside a communication thread open in the thread view.
  const communicationThreadId =
    getNotificationCommunicationThreadId(notification);
  if (communicationThreadId) {
    return frontendURL(
      conversationUrl({
        accountId: accountId.value,
        id: communicationThreadId,
        communicationThread: true,
      })
    );
  }

  // The conversation payload carries the display id used in URLs.
  const conversationId = notification.primaryActor?.id;
  if (!conversationId) return null;

  const inboxId =
    notification.primaryActor?.inboxId || notification.primaryActor?.inbox_id;
  return frontendURL(
    conversationUrl({
      accountId: accountId.value,
      activeInbox: inboxId,
      id: conversationId,
    })
  );
};

const notificationRoute = notification => {
  if (notification.primaryActorType === 'Conversation') {
    return conversationRoute(notification);
  }

  const actorRoute = ACTOR_ROUTES[notification.primaryActorType];
  const actorId = notification.primaryActorId;
  if (!actorRoute || !actorId) return null;

  return {
    name: actorRoute.name,
    params: { accountId: accountId.value },
    query: { [actorRoute.queryKey]: String(actorId) },
  };
};

// Notifications without a page of their own stay unread: the employee can
// still archive them with the button.
const openNotification = async notification => {
  const target = notificationRoute(notification);
  if (!target) return;

  await archive(notification);
  close();
  await router.push(target);
};

const notificationTitle = notification =>
  notification.pushMessageTitle ||
  notification.primaryActor?.meta?.sender?.name ||
  t('INBOX.NOTIFICATION_MODAL.NOTIFICATION');

const notificationBody = notification =>
  notification.pushMessageBody || notificationTitle(notification);

const notificationTime = notification => {
  const timestamp = notification.lastActivityAt || notification.createdAt;
  return timestamp ? shortTimestamp(timestamp) : '';
};

const open = async () => {
  activeTab.value = 'new';
  isOpen.value = true;
  await fetchNotifications();
};

const toggle = () => (isOpen.value ? close() : open());

useEventListener(document, 'keydown', event => {
  if (isOpen.value && event.key === 'Escape') close();
});

defineExpose({ close, open, toggle });
</script>

<template>
  <TeleportWithDirection to="body">
    <OnClickOutside
      v-if="isOpen"
      :options="{ ignore: ['[data-notification-panel-trigger]'] }"
      @trigger="close"
    >
      <aside
        role="dialog"
        :aria-label="t('INBOX.NOTIFICATION_MODAL.TITLE')"
        class="notification-side-panel fixed bottom-1.5 z-[60] flex h-[calc(100vh-1.5rem)] max-h-[38rem] w-[26rem] flex-col overflow-hidden rounded-xl border border-n-weak bg-n-surface-1 shadow-lg"
        :style="{
          '--notification-panel-offset': `${props.sidebarOffset}px`,
          maxWidth: `calc(100vw - ${props.sidebarOffset + 8}px)`,
        }"
      >
        <header class="flex items-center justify-between gap-3 px-4 pb-1 pt-3">
          <h2 class="mb-0 text-[15px] font-semibold leading-6 text-n-slate-12">
            {{ t('INBOX.NOTIFICATION_MODAL.TITLE') }}
          </h2>
          <button
            type="button"
            data-test="archive-all-notifications"
            :disabled="!hasUnreadNotifications || uiFlags.isUpdating"
            class="text-xs font-medium text-n-slate-10 transition-colors hover:text-n-brand disabled:cursor-not-allowed disabled:opacity-40 cursor-pointer"
            @click="archiveAll"
          >
            {{ t('INBOX.NOTIFICATION_MODAL.ARCHIVE_ALL') }}
          </button>
        </header>

        <div
          class="flex items-end gap-5 border-b border-n-weak px-4"
          role="tablist"
        >
          <button
            v-for="tab in tabs"
            :key="tab.key"
            type="button"
            role="tab"
            :data-test="`notification-tab-${tab.key}`"
            class="relative h-9 text-[13px] font-medium transition-colors cursor-pointer"
            :class="
              activeTab === tab.key
                ? 'text-n-brand'
                : 'text-n-slate-10 hover:text-n-slate-12'
            "
            :aria-selected="activeTab === tab.key"
            @click="changeTab(tab.key)"
          >
            {{ tab.label }}
            <span
              v-if="activeTab === tab.key"
              class="absolute inset-x-0 bottom-0 h-0.5 rounded-full bg-n-brand"
            />
          </button>
        </div>

        <div class="min-h-0 flex-1 overflow-y-auto onelink-scrollbar">
          <div
            v-if="uiFlags.isFetching && !notifications.length"
            class="grid h-56 place-items-center"
          >
            <Spinner class="text-n-brand" />
          </div>

          <div
            v-else-if="!notifications.length"
            class="grid h-56 place-items-center text-center"
            data-test="notification-panel-empty"
          >
            <div class="flex flex-col items-center gap-2 px-6">
              <span class="i-lucide-bell-off size-6 text-n-slate-9" />
              <p class="mb-0 text-xs text-n-slate-10">
                {{ t('INBOX.NOTIFICATION_MODAL.EMPTY') }}
              </p>
            </div>
          </div>

          <ul
            v-else
            class="m-0 flex list-none flex-col divide-y divide-n-weak/70"
          >
            <li
              v-for="notification in notifications"
              :key="notification.id"
              class="group relative flex items-start gap-2.5 px-3.5 py-2.5 transition-colors hover:bg-n-alpha-1"
              :class="
                notificationRoute(notification)
                  ? 'cursor-pointer'
                  : 'cursor-default'
              "
              data-test="notification-item"
              @click="openNotification(notification)"
            >
              <button
                v-if="notificationRoute(notification)"
                type="button"
                data-test="open-notification"
                class="reset-base absolute inset-0 p-0 focus-visible:outline focus-visible:outline-2 focus-visible:outline-inset focus-visible:outline-n-brand"
                :aria-label="notificationTitle(notification)"
                @click.stop="openNotification(notification)"
              />
              <span
                class="relative mt-0.5 grid size-7 shrink-0 place-items-center rounded-full"
                :class="
                  notification.readAt
                    ? 'bg-n-alpha-2 text-n-slate-10'
                    : 'bg-n-iris-3/80 text-n-iris-11'
                "
              >
                <span class="i-lucide-bell size-3.5" aria-hidden="true" />
                <span
                  v-if="!notification.readAt"
                  class="absolute -top-0.5 -right-0.5 size-1.5 rounded-full bg-n-brand ring-2 ring-n-surface-1"
                  aria-hidden="true"
                />
              </span>

              <div class="min-w-0 flex-1">
                <div class="flex items-center justify-between gap-2">
                  <p
                    class="mb-0 truncate text-[13px] leading-snug"
                    :class="
                      notification.readAt
                        ? 'font-normal text-n-slate-11'
                        : 'font-medium text-n-slate-12'
                    "
                  >
                    {{ notificationTitle(notification) }}
                  </p>
                  <div class="relative flex shrink-0 items-center justify-end">
                    <span
                      class="text-[11px] text-n-slate-9 tabular-nums whitespace-nowrap transition-opacity"
                      :class="{
                        'group-hover:opacity-0 group-focus-within:opacity-0':
                          !notification.readAt,
                      }"
                    >
                      {{ notificationTime(notification) }}
                    </span>
                    <button
                      v-if="!notification.readAt"
                      v-tooltip.left="t('INBOX.NOTIFICATION_MODAL.ARCHIVE')"
                      type="button"
                      data-test="archive-notification"
                      data-notification-archive
                      :aria-label="t('INBOX.NOTIFICATION_MODAL.ARCHIVE')"
                      class="absolute right-0 z-10 inline-flex size-6 items-center justify-center rounded-md text-n-slate-10 opacity-0 transition-all hover:bg-n-alpha-2 hover:text-n-slate-12 group-hover:opacity-100 group-focus-within:opacity-100 focus-visible:opacity-100 active:scale-[0.95] cursor-pointer"
                      @click.stop="archiveNotification(notification)"
                    >
                      <span
                        class="i-lucide-archive size-3.5"
                        aria-hidden="true"
                      />
                    </button>
                  </div>
                </div>
                <p
                  class="mb-0 mt-0.5 line-clamp-2 text-xs leading-snug text-n-slate-10"
                >
                  {{ notificationBody(notification) }}
                </p>
              </div>
            </li>
          </ul>

          <div v-if="hasMore" class="px-3.5 py-2">
            <Button
              class="w-full"
              color="slate"
              variant="ghost"
              size="sm"
              data-test="notification-load-more"
              :is-loading="uiFlags.isFetching"
              :label="t('INBOX.NOTIFICATION_MODAL.LOAD_MORE')"
              @click="loadMore"
            />
          </div>
        </div>
      </aside>
    </OnClickOutside>
  </TeleportWithDirection>
</template>

<style scoped>
.notification-side-panel {
  inset-inline-start: var(--notification-panel-offset);
}
</style>

<style scoped>
@media (hover: none) {
  [data-notification-archive] {
    opacity: 1;
    position: relative;
    margin-left: 0.5rem;
  }
}
</style>

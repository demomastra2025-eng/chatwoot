<script>
import { mapGetters } from 'vuex';
import { useTrack } from 'dashboard/composables';
import PaginationFooter from 'dashboard/components-next/pagination/PaginationFooter.vue';

import NotificationTable from './NotificationTable.vue';
import { frontendURL, conversationUrl } from 'dashboard/helper/URLHelper.js';
import { getNotificationCommunicationThreadId } from 'dashboard/helper/communicationThreadHelper';

import { ACCOUNT_EVENTS } from '../../../../helper/AnalyticsHelper/events';
export default {
  components: {
    NotificationTable,
    PaginationFooter,
  },
  computed: {
    ...mapGetters({
      accountId: 'getCurrentAccountId',
      meta: 'notifications/getMeta',
      records: 'notifications/getNotifications',
      uiFlags: 'notifications/getUIFlags',
    }),
  },
  mounted() {
    this.$store.dispatch('notifications/get', { page: 1 });
  },
  methods: {
    onPageChange(page) {
      window.history.pushState({}, null, `${this.$route.path}?page=${page}`);
      this.$store.dispatch('notifications/get', { page });
    },
    openConversation(notification) {
      const communicationThreadId =
        getNotificationCommunicationThreadId(notification);
      const {
        primary_actor_id: primaryActorId,
        primary_actor_type: primaryActorType,
        primary_actor: {
          id: conversationId,
          inbox_id: inboxId,
          inboxId: camelInboxId,
        },
        notification_type: notificationType,
      } = notification;

      useTrack(ACCOUNT_EVENTS.OPEN_CONVERSATION_VIA_NOTIFICATION, {
        notificationType,
      });
      this.$store.dispatch('notifications/read', {
        id: notification.id,
        primaryActorId,
        primaryActorType,
        unreadCount: this.meta.unreadCount,
      });

      this.$router.push(
        frontendURL(
          conversationUrl({
            accountId: this.accountId,
            activeInbox: inboxId || camelInboxId,
            id: communicationThreadId || conversationId,
            communicationThread: Boolean(communicationThreadId),
          })
        )
      );
    },
    onMarkAllDoneClick() {
      useTrack(ACCOUNT_EVENTS.MARK_AS_READ_NOTIFICATIONS);
      this.$store.dispatch('notifications/readAll');
    },
  },
};
</script>

<template>
  <div
    class="flex h-full min-h-0 w-full flex-1 flex-col overflow-hidden bg-n-surface-1"
  >
    <NotificationTable
      :notifications="records"
      :is-loading="uiFlags.isFetching"
      :is-updating="uiFlags.isUpdating"
      :on-click-notification="openConversation"
      :on-mark-all-done-click="onMarkAllDoneClick"
    />
    <footer v-if="meta.count" class="shrink-0">
      <PaginationFooter
        compact
        class="w-full"
        :current-page="Number(meta.currentPage) || 1"
        :total-items="Number(meta.count) || 0"
        :items-per-page="15"
        @update:current-page="onPageChange"
      />
    </footer>
  </div>
</template>

<script>
import { mapGetters } from 'vuex';
import { dynamicTime } from 'shared/helpers/timeHelper';
import Avatar from 'next/avatar/Avatar.vue';
import NextButton from 'dashboard/components-next/button/Button.vue';
import DsPageHeader from 'dashboard/components-next/ds/DsPageHeader.vue';
import DsTable from 'dashboard/components-next/ds/DsTable.vue';

export default {
  components: {
    Avatar,
    NextButton,
    DsPageHeader,
    DsTable,
  },
  props: {
    notifications: {
      type: Array,
      default: () => [],
    },
    isLoading: {
      type: Boolean,
      default: false,
    },
    isUpdating: {
      type: Boolean,
      default: false,
    },
    onClickNotification: {
      type: Function,
      default: () => {},
    },
    onMarkAllDoneClick: {
      type: Function,
      default: () => {},
    },
  },
  computed: {
    ...mapGetters({
      notificationMetadata: 'notifications/getMeta',
    }),
    columns() {
      return [
        {
          key: 'notification',
          label: this.$t('NOTIFICATIONS_PAGE.LIST.COLUMNS.NOTIFICATION'),
        },
        {
          key: 'type',
          label: this.$t('NOTIFICATIONS_PAGE.LIST.COLUMNS.TYPE'),
        },
        {
          key: 'assignee',
          label: this.$t('NOTIFICATIONS_PAGE.LIST.COLUMNS.ASSIGNEE'),
        },
        {
          key: 'updatedAt',
          label: this.$t('NOTIFICATIONS_PAGE.LIST.COLUMNS.UPDATED_AT'),
          numeric: true,
          align: 'end',
        },
        {
          key: 'status',
          label: this.$t('NOTIFICATIONS_PAGE.LIST.COLUMNS.STATUS'),
          align: 'end',
        },
      ];
    },
    unreadCount() {
      return this.notificationMetadata?.unreadCount || 0;
    },
  },
  methods: {
    dynamicTime,
    handleRowClick({ row }) {
      this.onClickNotification(row);
    },
    actorLabel(notificationItem) {
      return `#${
        notificationItem.primary_actor
          ? notificationItem.primary_actor.id
          : this.$t('NOTIFICATIONS_PAGE.DELETE_TITLE')
      }`;
    },
    assigneeFor(notificationItem) {
      return notificationItem?.primary_actor?.meta?.assignee || null;
    },
  },
};
</script>

<template>
  <section class="flex min-h-0 flex-1 flex-col overflow-hidden bg-n-surface-1">
    <DsPageHeader
      :title="$t('NOTIFICATIONS_PAGE.HEADER')"
      :count="unreadCount || null"
    >
      <template v-if="unreadCount" #actions>
        <NextButton
          type="button"
          size="sm"
          :label="$t('NOTIFICATIONS_PAGE.MARK_ALL_DONE')"
          :is-loading="isUpdating"
          @click="onMarkAllDoneClick"
        />
      </template>
    </DsPageHeader>

    <main class="min-h-0 flex-1 overflow-auto bg-n-surface-1">
      <div class="w-full overflow-x-auto">
        <DsTable
          variant="workspace"
          :columns="columns"
          :rows="notifications"
          :loading="isLoading"
          :loading-text="$t('NOTIFICATIONS_PAGE.LIST.LOADING_MESSAGE')"
          :empty-text="$t('NOTIFICATIONS_PAGE.LIST.404')"
          :caption="$t('NOTIFICATIONS_PAGE.HEADER')"
          clickable-rows
          @row-click="handleRowClick"
        >
          <template #cell-notification="{ row }">
            <div
              class="flex max-w-[32rem] flex-col gap-0.5 py-1.5"
              :class="{ 'font-semibold': row.read_at === null }"
            >
              <span
                class="text-label-small tabular-nums text-n-slate-11"
                :class="{
                  'font-semibold text-n-slate-12': row.read_at === null,
                }"
              >
                {{ actorLabel(row) }}
              </span>
              <span class="truncate text-body-main text-n-slate-12">
                {{ row.push_message_title }}
              </span>
            </div>
          </template>

          <template #cell-type="{ row }">
            <span class="text-label-small text-n-slate-11">
              {{ $t(`NOTIFICATIONS_PAGE.TYPE_LABEL.${row.notification_type}`) }}
            </span>
          </template>

          <template #cell-assignee="{ row }">
            <div v-if="assigneeFor(row)" class="flex items-center gap-2">
              <Avatar
                :src="assigneeFor(row).thumbnail"
                :size="28"
                :name="assigneeFor(row).name"
                rounded-full
              />
              <span
                class="max-w-[10rem] truncate text-body-main text-n-slate-12"
              >
                {{ assigneeFor(row).name }}
              </span>
            </div>
            <span v-else class="text-n-slate-10">—</span>
          </template>

          <template #cell-updatedAt="{ row }">
            <span
              class="whitespace-nowrap text-label-small tabular-nums text-n-slate-11"
            >
              {{ dynamicTime(row.last_activity_at) }}
            </span>
          </template>

          <template #cell-status="{ row }">
            <div class="flex items-center justify-end">
              <span
                v-if="!row.read_at"
                data-test-id="notification-unread-dot"
                class="inline-block size-2.5 rounded-full bg-n-brand"
              />
              <span v-else class="text-n-slate-10">—</span>
            </div>
          </template>
        </DsTable>
      </div>
    </main>
  </section>
</template>

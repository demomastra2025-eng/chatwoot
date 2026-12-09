<script>
import { mapGetters } from 'vuex';
import ConversationHeader from './ConversationHeader.vue';
import DashboardAppFrame from '../DashboardApp/Frame.vue';
import EmptyState from './EmptyState/EmptyState.vue';
import MessagesView from './MessagesView.vue';
import { getCommunicationReplyInboxId } from 'dashboard/helper/communicationThreadHelper';
import {
  resetInChatSearch,
  useInChatSearch,
} from 'dashboard/composables/useInChatSearch';

export default {
  components: {
    ConversationHeader,
    DashboardAppFrame,
    EmptyState,
    MessagesView,
  },
  props: {
    inboxId: {
      type: [Number, String],
      default: '',
      required: false,
    },
    isInboxView: {
      type: Boolean,
      default: false,
    },
    isContactPanelOpen: {
      type: Boolean,
      default: true,
    },
    isOnExpandedLayout: {
      type: Boolean,
      default: true,
    },
  },
  setup() {
    const { isInChatSearchOpen } = useInChatSearch();
    return { isInChatSearchOpen };
  },
  data() {
    return { activeIndex: 0 };
  },
  computed: {
    ...mapGetters({
      currentChat: 'getSelectedChat',
      dashboardApps: 'dashboardApps/getRecords',
    }),
    dashboardAppTabs() {
      return [
        {
          key: 'messages',
          index: 0,
          name: this.$t('CONVERSATION.DASHBOARD_APP_TAB_MESSAGES'),
        },
        ...this.dashboardApps.map((dashboardApp, index) => ({
          key: `dashboard-${dashboardApp.id}`,
          index: index + 1,
          name: dashboardApp.title,
        })),
      ];
    },
    showContactPanel() {
      return this.isContactPanelOpen && this.currentChat.id;
    },
    // Agents are assignable per inbox of the channel the agent replies through;
    // for a thread chat.inbox_id only describes where the dialog happens.
    currentChatReplyInboxId() {
      return getCommunicationReplyInboxId(this.currentChat);
    },
    // A thread and a channel conversation can share an id: the labels are
    // reloaded whenever the label target (type and id) changes.
    currentChatLabelTarget() {
      const type = this.currentChat.is_communication_thread
        ? 'communication_thread'
        : 'conversation';
      return `${type}:${this.currentChat.id || ''}`;
    },
  },
  watch: {
    currentChatReplyInboxId: {
      immediate: true,
      handler(inboxId) {
        if (!inboxId) return;
        if (!this.$store.getters['inboxes/getInbox']?.(inboxId)?.id) return;
        const records = this.$store.state?.inboxAssignableAgents?.records || {};
        const hasCachedInbox = Object.prototype.hasOwnProperty.call(
          records,
          inboxId
        );
        if (hasCachedInbox) return;

        this.$options.inFlightInboxIds ||= new Set();
        const key = String(inboxId);
        if (this.$options.inFlightInboxIds.has(key)) return;

        this.$options.inFlightInboxIds.add(key);
        Promise.resolve(
          this.$store.dispatch('inboxAssignableAgents/fetch', [inboxId])
        )
          .catch(() => {})
          .finally(() => {
            this.$options.inFlightInboxIds?.delete(key);
          });
      },
    },
    currentChatLabelTarget() {
      this.fetchLabels();
      this.activeIndex = 0;
      resetInChatSearch();
    },
    isInChatSearchOpen(isOpen) {
      if (isOpen && this.activeIndex !== 0) {
        this.activeIndex = 0;
      }
    },
  },
  beforeUnmount() {
    resetInChatSearch();
  },
  mounted() {
    this.fetchLabels();
    if (
      !this.dashboardApps?.length &&
      !this.$store.getters?.['dashboardApps/getUIFlags']?.isFetching
    ) {
      this.$store.dispatch('dashboardApps/get');
    }
  },
  methods: {
    fetchLabels() {
      // The dialog of a person who has none yet has no labels on the server to read.
      if (!this.currentChat.id || this.currentChat.is_draft) {
        return;
      }
      const isCommunicationThread = Boolean(
        this.currentChat.is_communication_thread
      );
      this.$store.dispatch('conversationLabels/get', {
        conversationId: this.currentChat.id,
        isCommunicationThread,
        // A thread's realtime payload carries only its conversations' labels,
        // not the contact labels its label endpoint adds, so threads always
        // ask the API. Channel conversations reuse the labels of their payload.
        ...(isCommunicationThread ? {} : { labels: this.currentChat.labels }),
      });
    },
    onDashboardAppTabChange(index) {
      this.activeIndex = index;
    },
  },
};
</script>

<template>
  <div
    class="conversation-details-wrap flex flex-col min-w-0 w-full bg-n-surface-1 relative"
    :class="{
      'border-l rtl:border-l-0 rtl:border-r border-n-weak': !isOnExpandedLayout,
    }"
  >
    <ConversationHeader
      v-if="currentChat.id"
      :chat="currentChat"
      :show-back-button="isOnExpandedLayout && !isInboxView"
      :class="{
        'border-b border-b-n-weak !pt-2': !dashboardApps.length,
      }"
    />
    <woot-tabs
      v-if="dashboardApps.length && currentChat.id"
      :index="activeIndex"
      class="h-10"
      @change="onDashboardAppTabChange"
    >
      <woot-tabs-item
        v-for="tab in dashboardAppTabs"
        :key="tab.key"
        :index="tab.index"
        :name="tab.name"
        :show-badge="false"
        is-compact
      />
    </woot-tabs>
    <div v-show="!activeIndex" class="flex h-full min-h-0 m-0">
      <MessagesView
        v-if="currentChat.id"
        :inbox-id="inboxId"
        :is-inbox-view="isInboxView"
      />
      <EmptyState
        v-if="!currentChat.id && !isInboxView"
        :is-on-expanded-layout="isOnExpandedLayout"
      />
      <slot />
    </div>
    <DashboardAppFrame
      v-for="(dashboardApp, index) in dashboardApps"
      v-show="activeIndex - 1 === index"
      :key="currentChat.id + '-' + dashboardApp.id"
      :is-visible="activeIndex - 1 === index"
      :config="dashboardApps[index].content"
      :position="index"
      :current-chat="currentChat"
    />
  </div>
</template>

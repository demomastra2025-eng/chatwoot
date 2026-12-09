<script>
import { reactive, ref, provide, useTemplateRef } from 'vue';
import { useElementSize } from '@vueuse/core';
// composable
import { useLabelSuggestions } from 'dashboard/composables/useLabelSuggestions';
import { useAlert } from 'dashboard/composables';

// components
import ReplyBox from './ReplyBox.vue';
import CallOperatorIndicator from './CallOperatorIndicator.vue';
import MessageList from 'next/message/MessageList.vue';
import ConversationLabelSuggestion from './conversation/LabelSuggestion.vue';
import Banner from 'dashboard/components/ui/Banner.vue';

import InChatSearchBar from './InChatSearchBar.vue';
import Spinner from 'dashboard/components-next/spinner/Spinner.vue';
import Icon from 'dashboard/components-next/icon/Icon.vue';
import ResizableEditorWrapper from './ResizableEditorWrapper.vue';
import IntersectionObserver from 'dashboard/components/IntersectionObserver.vue';
import PersonDialogEmptyState from 'dashboard/components-next/Conversation/PersonDialogEmptyState.vue';

// stores and apis
import { mapGetters } from 'vuex';
import ConversationApi from 'dashboard/api/inbox/conversation';

// mixins
import inboxMixin, { INBOX_FEATURES } from 'shared/mixins/inboxMixin';

// utils
import { emitter } from 'shared/helpers/mitt';
import { triggerMessageHighlight } from 'dashboard/composables/useMessageHighlight';
import { getTypingUsersText } from '../../../helper/commons';
import {
  scrollConversationPanelToBottom,
  scrollElementIntoConversationPanel,
} from './helpers/scrollTopCalculationHelper';
import { LocalStorage } from 'shared/helpers/localStorage';
import {
  filterDuplicateSourceMessages,
  getUnreadIncomingMessages,
  isImportedHistoryMessage,
  isPublicIncomingMessage,
} from 'dashboard/helper/conversationHelper';

import {
  getCommunicationThreadTypingTargetIds,
  getCommunicationReplyInboxId,
  isCommunicationThread,
  isDraftDialog,
} from 'dashboard/helper/communicationThreadHelper';

// constants
import { BUS_EVENTS } from 'shared/constants/busEvents';
import wootConstants from 'dashboard/constants/globals';
import { LOCAL_STORAGE_KEYS } from 'dashboard/constants/localStorage';
import { INBOX_TYPES } from 'dashboard/helper/inbox';

// The draft of a person's dialog became the thread of that person (their first message, call or note made it).
const isPromotionOf = (draftChat, threadChat) =>
  isDraftDialog(draftChat) &&
  !isDraftDialog(threadChat) &&
  String(threadChat.contact_id ?? threadChat.meta?.sender?.id) ===
    String(draftChat.person_contact_id);

export default {
  components: {
    MessageList,
    ReplyBox,
    CallOperatorIndicator,
    Banner,

    InChatSearchBar,
    ConversationLabelSuggestion,
    Spinner,
    Icon,
    ResizableEditorWrapper,
    IntersectionObserver,
    PersonDialogEmptyState,
  },
  mixins: [inboxMixin],
  setup() {
    const conversationPanelRef = ref(null);
    const resizableEditorWrapperRef = ref(null);
    const messagesViewRef = useTemplateRef('messagesViewRef');
    const topBannerRef = useTemplateRef('topBannerRef');
    const { height: containerHeight } = useElementSize(messagesViewRef);
    const { height: topBannerHeight } = useElementSize(topBannerRef);

    const {
      captainTasksEnabled,
      isLabelSuggestionFeatureEnabled,
      getLabelSuggestions,
    } = useLabelSuggestions();

    provide('contextMenuElementTarget', conversationPanelRef);
    // The channel the reply box has selected: the empty screen of a person says what the first message in that channel needs.
    const replyChannelState = reactive({ key: null });
    provide('replyChannelState', replyChannelState);

    return {
      replyChannelState,
      captainTasksEnabled,
      getLabelSuggestions,
      isLabelSuggestionFeatureEnabled,
      conversationPanelRef,
      resizableEditorWrapperRef,
      messagesViewRef,
      topBannerRef,
      containerHeight,
      topBannerHeight,
    };
  },
  data() {
    return {
      isLoadingPrevious: true,
      heightBeforeLoad: null,
      scrollTopBeforeLoad: null,
      conversationPanel: null,
      hasUserScrolled: false,
      hasUserScrolledUp: false,
      isProgrammaticScroll: false,
      programmaticScrollTop: null,
      lastScrollTop: 0,
      messageSentSinceOpened: false,
      labelSuggestions: [],
      isCancellingCaptainResponse: false,
      conversationHistoryGeneration: 0,
      // Snapshot of the unread state taken when a conversation is opened.
      // Opening marks the conversation read, the snapshot keeps the unread
      // divider and the "N unread" jump button until another chat is opened.
      hasOpenedUnreadSnapshot: false,
      openedUnreadMessageIds: [],
      openedUnreadMessageCount: 0,
      openedFirstUnreadMessageId: null,
      showUnreadJumpButton: false,
      isLoadingOpenedUnread: false,
      isJumpingToMessage: false,
      jumpRequestSeq: 0,
      isLoadingNext: false,
    };
  },

  computed: {
    ...mapGetters({
      currentChat: 'getSelectedChat',
      currentUserId: 'getCurrentUserID',
      listLoadingStatus: 'getAllMessagesLoaded',
      currentAccountId: 'getCurrentAccountId',
    }),
    isOpen() {
      return this.currentChat?.status === wootConstants.STATUS_TYPE.OPEN;
    },
    // A person who has no dialog yet: nothing of it exists on the server, so nothing is asked of the server for it.
    isDraft() {
      return isDraftDialog(this.currentChat);
    },
    showPersonDialogEmptyState() {
      return this.isDraft && !(this.currentChat.messages || []).length;
    },
    shouldShowLabelSuggestions() {
      return (
        this.isOpen &&
        this.captainTasksEnabled &&
        this.isLabelSuggestionFeatureEnabled &&
        !this.messageSentSinceOpened
      );
    },
    inboxId() {
      return getCommunicationReplyInboxId(this.currentChat);
    },
    inbox() {
      return this.$store.getters['inboxes/getInbox'](this.inboxId);
    },
    typingUsersList() {
      const getTypingUsers =
        this.$store.getters['conversationTypingStatus/getUserList'];
      const userByKey = new Map();
      getCommunicationThreadTypingTargetIds(this.currentChat).forEach(id => {
        getTypingUsers(id).forEach(user => {
          userByKey.set(`${user.type}:${user.id}`, user);
        });
      });
      return [...userByKey.values()];
    },
    isAnyoneTyping() {
      const userList = this.typingUsersList;
      return userList.length !== 0;
    },
    isCaptainAssistantTyping() {
      return this.typingUsersList.some(
        user => user.type === 'captain_assistant'
      );
    },
    // Captain answers inside one channel conversation. A unified thread has
    // its own id, so the cancel request must target the channel conversation
    // where Captain is typing, never the thread id.
    captainResponseConversationId() {
      const chat = this.currentChat;
      if (!chat?.is_communication_thread) return chat?.id;

      const getTypingUsers =
        this.$store.getters['conversationTypingStatus/getUserList'];
      const channelConversationIds = [
        ...(chat.conversation_ids || []),
        ...(chat.channels || []).map(channel => channel.conversation_id),
      ].filter(id => id !== undefined && id !== null && id !== '');

      return [...new Set(channelConversationIds)].find(conversationId =>
        getTypingUsers(conversationId).some(
          user => user.type === 'captain_assistant'
        )
      );
    },
    typingUserNames() {
      const userList = this.typingUsersList;
      if (this.isAnyoneTyping) {
        const [i18nKey, params] = getTypingUsersText(userList);
        return this.$t(i18nKey, params);
      }

      return '';
    },
    getMessages() {
      const messages = this.currentChat.messages || [];
      if (this.isAWhatsAppChannel) {
        return filterDuplicateSourceMessages(messages);
      }
      return messages;
    },
    unReadMessages() {
      const unreadCandidates = this.getMessages.filter(
        message => !this.isImportedHistoryMessage(message)
      );
      if (!isCommunicationThread(this.currentChat)) {
        return getUnreadIncomingMessages(
          unreadCandidates,
          this.currentChat.agent_last_seen_at
        );
      }

      return unreadCandidates.filter(message =>
        this.isUnreadCommunicationThreadMessage(message)
      );
    },
    unreadMessageIds() {
      return this.unReadMessages.map(message => message.id);
    },
    // Unread messages that arrived after the open snapshot (the agent is
    // scrolled up, so they are not read in place yet).
    unreadMessageIdsAfterOpen() {
      if (!this.openedUnreadMessageIds.length) return [];

      const openedIds = new Set(this.openedUnreadMessageIds.map(String));
      return this.unreadMessageIds.filter(id => !openedIds.has(String(id)));
    },
    visibleUnreadMessageIds() {
      if (!this.openedUnreadMessageIds.length) return this.unreadMessageIds;

      return [
        ...this.openedUnreadMessageIds,
        ...this.unreadMessageIdsAfterOpen,
      ];
    },
    communicationThreadLastSeenByConversationId() {
      return new Map(
        (this.currentChat?.channels || []).map(channel => [
          String(channel.conversation_id),
          channel.agent_last_seen_at || 0,
        ])
      );
    },
    shouldShowSpinner() {
      return (
        (this.currentChat && this.currentChat.dataFetched === undefined) ||
        (!this.listLoadingStatus && this.isLoadingPrevious)
      );
    },
    canObservePreviousMessages() {
      return Boolean(
        this.conversationPanel &&
          this.currentChat?.dataFetched === true &&
          this.currentChat?.messages?.length &&
          !this.listLoadingStatus
      );
    },
    previousMessagesObserverOptions() {
      return {
        root: this.conversationPanel,
        rootMargin: '100px 0px 0px 0px',
      };
    },
    // Check there is a instagram inbox exists with the same instagram_id
    hasDuplicateInstagramInbox() {
      const instagramId = this.inbox.instagram_id;
      const { additional_attributes: additionalAttributes = {} } = this.inbox;
      const instagramInbox =
        this.$store.getters['inboxes/getInstagramInboxByInstagramId'](
          instagramId
        );

      return (
        this.inbox.channel_type === INBOX_TYPES.FB &&
        additionalAttributes.type === 'instagram_direct_message' &&
        instagramInbox
      );
    },

    unreadMessageCount() {
      return this.currentChat.unread_count || 0;
    },
    visibleUnreadMessageCount() {
      if (!this.openedUnreadMessageIds.length) return this.unreadMessageCount;

      return (
        this.openedUnreadMessageCount + this.unreadMessageIdsAfterOpen.length
      );
    },
    unreadMessageLabel() {
      const count =
        this.visibleUnreadMessageCount > 99
          ? '99+'
          : this.visibleUnreadMessageCount;
      const label =
        this.visibleUnreadMessageCount > 1
          ? 'CONVERSATION.UNREAD_MESSAGES'
          : 'CONVERSATION.UNREAD_MESSAGE';
      return `${count} ${this.$t(label)}`;
    },

    inboxSupportsReplyTo() {
      const incoming = this.inboxHasFeature(INBOX_FEATURES.REPLY_TO);
      const outgoing =
        this.inboxHasFeature(INBOX_FEATURES.REPLY_TO_OUTGOING) &&
        !this.is360DialogWhatsAppChannel;

      return { incoming, outgoing };
    },
  },

  watch: {
    currentChat(newChat, oldChat) {
      if (
        newChat.id === oldChat.id &&
        isCommunicationThread(newChat) === isCommunicationThread(oldChat)
      ) {
        return;
      }
      // The first message made the dialog: it is the same screen, the draft only became the thread of the person.
      if (isPromotionOf(oldChat, newChat)) return;
      this.conversationHistoryGeneration += 1;
      this.hasUserScrolled = false;
      this.hasUserScrolledUp = false;
      this.isLoadingPrevious = false;
      this.isLoadingNext = false;
      this.isJumpingToMessage = false;
      this.isProgrammaticScroll = true;
      this.programmaticScrollTop = null;
      // Attachments are loaded by the «Файлы» side panel when it is open
      // and by the gallery when it opens, not on every chat switch.
      this.fetchSuggestions();
      this.messageSentSinceOpened = false;
      this.resetOpenedUnreadMessages();
      this.resetReplyEditorHeight();
    },
    getMessages: {
      flush: 'post',
      handler(newMessages, oldMessages) {
        if (!this.conversationPanel) return;
        if (
          this.hasUserScrolled ||
          this.isLoadingPrevious ||
          this.isLoadingOpenedUnread ||
          this.isJumpingToMessage ||
          this.currentChat?.hasMoreAfterMessages ||
          this.$route?.query?.messageId
        ) {
          return;
        }
        if ((newMessages?.length || 0) === (oldMessages?.length || 0)) return;

        this.scrollToBottom();
      },
    },
    'currentChat.dataFetched': {
      flush: 'post',
      handler(isFetched) {
        if (!isFetched || !this.conversationPanel) return;
        if (
          this.hasUserScrolled ||
          this.isLoadingPrevious ||
          this.isLoadingOpenedUnread ||
          this.isJumpingToMessage ||
          this.currentChat?.hasMoreAfterMessages ||
          this.$route?.query?.messageId
        ) {
          return;
        }

        this.scrollToBottom();
      },
    },
  },

  created() {
    emitter.on(BUS_EVENTS.SCROLL_TO_MESSAGE, this.onScrollToMessage);
    // when a message is sent we set the flag to true this hides the label suggestions,
    // until the chat is changed and the flag is reset in the watch for currentChat
    emitter.on(BUS_EVENTS.MESSAGE_SENT, () => {
      this.messageSentSinceOpened = true;
    });
  },

  mounted() {
    this.addScrollListener();
    this.fetchSuggestions();
  },

  unmounted() {
    this.conversationHistoryGeneration += 1;
    this.removeBusListeners();
    this.removeScrollListener();
  },

  methods: {
    async fetchSuggestions() {
      // start empty, this ensures that the label suggestions are not shown
      this.labelSuggestions = [];
      if (this.isDraft) return;

      if (this.isLabelSuggestionDismissed()) {
        return;
      }

      // Early exit if conversation already has labels - no need to suggest more
      const existingLabels = this.currentChat?.labels || [];
      if (existingLabels.length > 0) return;

      if (!this.captainTasksEnabled || !this.isLabelSuggestionFeatureEnabled) {
        return;
      }

      this.labelSuggestions = await this.getLabelSuggestions();

      // once the labels are fetched, we need to scroll to bottom
      // but we need to wait for the DOM to be updated
      // so we use the nextTick method
      this.$nextTick(() => {
        // this param is added to route, telling the UI to navigate to the message
        // it is triggered by the SCROLL_TO_MESSAGE method
        // see setActiveChat on ConversationView.vue for more info
        const { messageId } = this.$route.query;

        // only trigger the scroll to bottom if the user has not scrolled
        // and there's no active messageId that is selected in view
        if (!messageId && !this.hasUserScrolled) {
          this.scrollToBottom();
        }
      });
    },
    isLabelSuggestionDismissed() {
      return LocalStorage.getFlag(
        LOCAL_STORAGE_KEYS.DISMISSED_LABEL_SUGGESTIONS,
        this.currentAccountId,
        this.currentChat.id
      );
    },
    removeBusListeners() {
      emitter.off(BUS_EVENTS.SCROLL_TO_MESSAGE, this.onScrollToMessage);
    },
    waitNextTick() {
      return new Promise(resolve => {
        this.$nextTick(() => resolve());
      });
    },
    onScrollToMessage({
      messageId = '',
      force = false,
      highlight = true,
    } = {}) {
      this.$nextTick(() => {
        const isNewestPageLoaded = this.currentChat?.dataFetched === true;
        const hasExplicitMessageTarget = Boolean(messageId);

        if (hasExplicitMessageTarget) {
          this.jumpToMessageById(messageId, {
            highlight,
            isNewestPageLoaded,
          });
          return;
        }

        if (
          force ||
          (!this.currentChat?.hasMoreAfterMessages &&
            (!this.hasUserScrolled || this.isNearConversationBottom()))
        ) {
          this.preserveOpenedUnreadMessages();
          this.scrollToBottom();
          if (isNewestPageLoaded) this.makeMessagesRead();
          this.$nextTick(() => this.hideUnreadJumpWhenVisible());
        }
      });
    },
    onSearchJumpToMatch(match) {
      if (!match?.id) return;
      this.jumpToMessageById(match.id, {
        highlight: true,
        isNewestPageLoaded: this.currentChat?.dataFetched === true,
        waitForLayout: true,
      });
    },
    async jumpToMessageById(
      messageId,
      {
        highlight = true,
        isNewestPageLoaded = false,
        waitForLayout = false,
      } = {}
    ) {
      const targetDomId = `message${messageId}`;
      const findTargetElement = () => {
        const byId = document.getElementById(targetDomId);
        if (
          byId &&
          (!this.conversationPanel ||
            typeof this.conversationPanel.contains !== 'function' ||
            this.conversationPanel.contains(byId))
        ) {
          return byId;
        }
        if (typeof this.conversationPanel?.querySelector === 'function') {
          try {
            return this.conversationPanel.querySelector(`#${targetDomId}`);
          } catch {
            return null;
          }
        }
        return null;
      };

      const requestSeq = (this.jumpRequestSeq || 0) + 1;
      this.jumpRequestSeq = requestSeq;
      let messageElement = findTargetElement();

      if (!messageElement && this.currentChat?.id && !this.isDraft) {
        const historyGeneration = this.conversationHistoryGeneration;
        const chatId = this.currentChat.id;
        const conversationType = isCommunicationThread(this.currentChat)
          ? 'communication_thread'
          : 'conversation';
        this.isJumpingToMessage = true;
        try {
          await this.$store.dispatch('fetchMessagesAround', {
            conversationId: chatId,
            conversationType,
            messageId,
          });
          await this.waitNextTick();
          if (
            this.jumpRequestSeq !== requestSeq ||
            this.conversationHistoryGeneration !== historyGeneration ||
            String(this.currentChat?.id) !== String(chatId)
          ) {
            return;
          }
          messageElement = findTargetElement();
        } finally {
          if (this.jumpRequestSeq === requestSeq) {
            this.isJumpingToMessage = false;
          }
        }
      }

      if (!messageElement) return;

      if (waitForLayout) {
        await this.waitNextTick();
        if (this.jumpRequestSeq !== requestSeq) return;
        messageElement = findTargetElement() || messageElement;
      }

      this.preserveOpenedUnreadMessages();
      this.hasUserScrolled = true;
      this.isProgrammaticScroll = true;
      this.programmaticScrollTop = null;

      if (this.conversationPanel) {
        scrollElementIntoConversationPanel(
          this.conversationPanel,
          messageElement,
          { block: 'center' }
        );
        this.programmaticScrollTop = Number(
          this.conversationPanel.scrollTop || 0
        );
        this.lastScrollTop = this.programmaticScrollTop;
      } else {
        messageElement.scrollIntoView({ behavior: 'smooth', block: 'center' });
      }

      if (highlight !== false) {
        triggerMessageHighlight(messageId);
      }

      if (isNewestPageLoaded && !this.currentChat?.hasMoreAfterMessages) {
        this.makeMessagesRead();
      }
    },
    async fetchNextMessages() {
      if (this.isDraft || this.isLoadingNext || this.isJumpingToMessage) return;
      if (!this.currentChat?.hasMoreAfterMessages) return;

      const messages = this.currentChat?.messages || [];
      const newestMessage = messages[messages.length - 1];
      if (!newestMessage?.id) return;

      const historyGeneration = this.conversationHistoryGeneration;
      const conversationId = this.currentChat.id;
      const conversationType = isCommunicationThread(this.currentChat)
        ? 'communication_thread'
        : 'conversation';

      this.isLoadingNext = true;
      try {
        await this.$store.dispatch('fetchNextMessages', {
          conversationId,
          conversationType,
          after: newestMessage.id,
        });
      } finally {
        if (this.conversationHistoryGeneration === historyGeneration) {
          this.isLoadingNext = false;
        }
      }
    },
    async jumpToLatestMessages() {
      if (!this.currentChat?.id || this.isDraft || this.isLoadingNext) return;
      const conversationType = isCommunicationThread(this.currentChat)
        ? 'communication_thread'
        : 'conversation';
      this.isLoadingNext = true;
      try {
        await this.$store.dispatch('reloadLatestMessages', {
          conversationId: this.currentChat.id,
          conversationType,
        });
        await this.waitNextTick();
        if (this.$route?.query?.messageId && this.$router?.replace) {
          const nextQuery = { ...this.$route.query };
          delete nextQuery.messageId;
          this.$router.replace({ query: nextQuery }).catch(() => {});
        }
        this.scrollToBottom();
        this.makeMessagesRead();
      } finally {
        this.isLoadingNext = false;
      }
    },
    resetOpenedUnreadMessages() {
      this.hasOpenedUnreadSnapshot = false;
      this.openedUnreadMessageIds = [];
      this.openedUnreadMessageCount = 0;
      this.openedFirstUnreadMessageId = null;
      this.showUnreadJumpButton = false;
      this.isLoadingOpenedUnread = false;
    },
    openedFirstUnreadCandidate() {
      const localFirstUnreadId = this.unreadMessageIds[0];
      const cursorId = this.currentChat?.meta?.first_unread_message_id;
      const allUnreadLoaded =
        this.unreadMessageIds.length >= this.unreadMessageCount;
      if (!cursorId || (localFirstUnreadId && allUnreadLoaded)) {
        return localFirstUnreadId || null;
      }

      // The server cursor is only needed when the first unread message is
      // older than the loaded page. A cursor that points to a loaded message
      // which is no longer unread is stale and must not move the divider.
      const cursorIsLoaded = this.getMessages.some(
        message => String(message.id) === String(cursorId)
      );
      const cursorIsUnread = this.unreadMessageIds.some(
        id => String(id) === String(cursorId)
      );
      if (cursorIsLoaded && !cursorIsUnread) {
        return localFirstUnreadId || null;
      }

      return cursorId;
    },
    preserveOpenedUnreadMessages() {
      // Only the first scroll after the newest page is loaded takes the
      // snapshot; list data alone has no first-unread cursor. Messages that
      // arrive later are read in place, or stay unread next to the snapshot
      // while the agent is scrolled up.
      if (this.hasOpenedUnreadSnapshot) return;
      if (this.currentChat?.dataFetched !== true) return;
      this.hasOpenedUnreadSnapshot = true;

      const firstUnreadMessageId = this.openedFirstUnreadCandidate();
      const unreadMessageCount = Math.max(
        this.unreadMessageCount,
        this.unreadMessageIds.length
      );
      if (!firstUnreadMessageId || !unreadMessageCount) return;

      this.openedUnreadMessageIds = [
        firstUnreadMessageId,
        ...this.unreadMessageIds.filter(
          id => String(id) !== String(firstUnreadMessageId)
        ),
      ];
      this.openedFirstUnreadMessageId = firstUnreadMessageId;
      this.openedUnreadMessageCount = unreadMessageCount;
      this.showUnreadJumpButton = true;
    },
    openedFirstUnreadElement() {
      if (!this.openedFirstUnreadMessageId || !this.conversationPanel) {
        return null;
      }
      return this.conversationPanel.querySelector(
        `#message${this.openedFirstUnreadMessageId}`
      );
    },
    hideUnreadJumpWhenVisible() {
      if (!this.showUnreadJumpButton) return;

      const element = this.openedFirstUnreadElement();
      if (!element) return;

      const panelRect = this.conversationPanel.getBoundingClientRect();
      const elementRect = element.getBoundingClientRect();
      if (
        elementRect.top >= panelRect.top &&
        elementRect.top <= panelRect.bottom
      ) {
        this.showUnreadJumpButton = false;
      }
    },
    async scrollToFirstOpenedUnread() {
      const firstUnreadId =
        this.openedFirstUnreadMessageId || this.visibleUnreadMessageIds[0];
      if (!firstUnreadId || !this.conversationPanel) return;
      if (this.isLoadingOpenedUnread) return;

      let firstUnreadMessage = this.conversationPanel.querySelector(
        `#message${firstUnreadId}`
      );
      if (!firstUnreadMessage) {
        this.isLoadingOpenedUnread = true;
        try {
          await this.$store.dispatch('fetchPreviousMessages', {
            conversationId: this.currentChat.id,
            conversationType: isCommunicationThread(this.currentChat)
              ? 'communication_thread'
              : 'conversation',
            after: firstUnreadId,
            before: this.currentChat.messages?.[0]?.id,
          });
          await new Promise(resolve => {
            this.$nextTick(resolve);
          });
          firstUnreadMessage = this.conversationPanel.querySelector(
            `#message${firstUnreadId}`
          );
        } finally {
          this.isLoadingOpenedUnread = false;
        }
      }
      if (!firstUnreadMessage) return;

      this.isProgrammaticScroll = true;
      scrollElementIntoConversationPanel(
        this.conversationPanel,
        firstUnreadMessage,
        { block: 'start' }
      );
      this.programmaticScrollTop = Number(
        this.conversationPanel.scrollTop || 0
      );
      this.lastScrollTop = this.programmaticScrollTop;
      this.showUnreadJumpButton = false;
    },
    addScrollListener() {
      this.conversationPanel = this.$el.querySelector('.conversation-panel');
      this.setScrollParams();
      this.lastScrollTop = Number(this.conversationPanel?.scrollTop || 0);
      this.conversationPanel.addEventListener('scroll', this.handleScroll);
      this.conversationPanel.addEventListener(
        'load',
        this.handlePanelMediaLoad,
        true
      );
      this.$nextTick(() => this.scrollToBottom());
      this.isLoadingPrevious = false;
    },
    removeScrollListener() {
      this.conversationPanel?.removeEventListener('scroll', this.handleScroll);
      this.conversationPanel?.removeEventListener(
        'load',
        this.handlePanelMediaLoad,
        true
      );
    },
    handlePanelMediaLoad() {
      if (!this.conversationPanel) return;
      if (
        this.hasUserScrolled ||
        this.isLoadingPrevious ||
        this.isLoadingOpenedUnread ||
        this.isJumpingToMessage ||
        this.currentChat?.hasMoreAfterMessages ||
        this.$route?.query?.messageId
      ) {
        return;
      }

      this.scrollToBottom();
    },
    scrollToBottom() {
      if (!this.conversationPanel) return false;

      this.hasUserScrolled = false;
      this.hasUserScrolledUp = false;
      this.isProgrammaticScroll = true;

      // Conversations always open at the newest message. Unread messages keep
      // their divider and are reachable through the "N unread" jump button.
      const labelSuggestions =
        this.conversationPanel.querySelector('.label-suggestion');
      if (labelSuggestions) {
        const didScroll = scrollElementIntoConversationPanel(
          this.conversationPanel,
          labelSuggestions,
          { block: 'end' }
        );
        this.programmaticScrollTop = Number(
          this.conversationPanel.scrollTop || 0
        );
        this.lastScrollTop = this.programmaticScrollTop;
        return didScroll;
      }

      const didScroll = scrollConversationPanelToBottom(this.conversationPanel);
      this.programmaticScrollTop = Number(
        this.conversationPanel.scrollTop || 0
      );
      this.lastScrollTop = this.programmaticScrollTop;
      return didScroll;
    },
    communicationThreadMessageLastSeenAt(message) {
      const conversationId = String(message?.conversation_id);
      if (
        this.communicationThreadLastSeenByConversationId.has(conversationId)
      ) {
        return this.communicationThreadLastSeenByConversationId.get(
          conversationId
        );
      }

      return this.currentChat.agent_last_seen_at || 0;
    },
    isImportedHistoryMessage,
    isUnreadCommunicationThreadMessage(message) {
      if (!isPublicIncomingMessage(message)) return false;

      return (
        Number(message.created_at || 0) * 1000 >
        Number(this.communicationThreadMessageLastSeenAt(message) || 0) * 1000
      );
    },
    isNearConversationBottom(offset = 80) {
      if (!this.conversationPanel) return true;

      const distanceFromBottom =
        this.conversationPanel.scrollHeight -
        (this.conversationPanel.scrollTop +
          this.conversationPanel.clientHeight);
      return distanceFromBottom <= offset;
    },
    setScrollParams() {
      this.heightBeforeLoad = this.conversationPanel.scrollHeight;
      this.scrollTopBeforeLoad = this.conversationPanel.scrollTop;
    },

    onPreviousMessagesObserved() {
      if (!this.hasUserScrolled || !this.hasUserScrolledUp) return;
      if (!this.conversationPanel) return;

      this.fetchPreviousMessages(this.conversationPanel.scrollTop);
    },

    async fetchPreviousMessages(scrollTop = 0) {
      if (this.isDraft) return;
      const resolvedScrollTop =
        typeof scrollTop === 'number'
          ? scrollTop
          : Number(this.conversationPanel?.scrollTop ?? 0);
      const oldestMessage = this.currentChat.messages?.[0];
      const shouldLoadMoreMessages =
        this.currentChat.dataFetched === true &&
        Boolean(oldestMessage) &&
        !this.listLoadingStatus &&
        !this.isLoadingPrevious;

      if (resolvedScrollTop >= 100 || !shouldLoadMoreMessages) return;

      this.setScrollParams();
      const conversationPanel = this.conversationPanel;
      const conversationId = this.currentChat.id;
      const historyGeneration = this.conversationHistoryGeneration;
      const loadedConversationIsThread = isCommunicationThread(
        this.currentChat
      );
      const isCurrentConversation = () =>
        this.conversationHistoryGeneration === historyGeneration &&
        this.conversationPanel === conversationPanel &&
        String(this.currentChat?.id) === String(conversationId) &&
        isCommunicationThread(this.currentChat) === loadedConversationIsThread;
      let shouldLoadPreviousMessagesAgain = false;

      if (resolvedScrollTop < 100) {
        this.isLoadingPrevious = true;
        try {
          await this.$store.dispatch('fetchPreviousMessages', {
            conversationId,
            before: oldestMessage.id,
          });
          if (!isCurrentConversation()) return;

          await new Promise(resolve => {
            this.$nextTick(() => {
              if (!isCurrentConversation()) {
                resolve();
                return;
              }

              const heightDifference =
                conversationPanel.scrollHeight - this.heightBeforeLoad;
              this.isProgrammaticScroll = true;
              conversationPanel.scrollTop =
                this.scrollTopBeforeLoad + heightDifference;
              this.programmaticScrollTop = Number(
                conversationPanel.scrollTop || 0
              );
              this.lastScrollTop = this.programmaticScrollTop;
              this.setScrollParams();
              shouldLoadPreviousMessagesAgain =
                this.currentChat.messages?.[0]?.id !== oldestMessage.id &&
                !this.listLoadingStatus &&
                this.conversationPanel.scrollHeight <=
                  this.conversationPanel.clientHeight;
              resolve();
            });
          });
        } catch (error) {
          // Ignore Error
        } finally {
          this.isLoadingPrevious = false;
        }

        if (shouldLoadPreviousMessagesAgain && isCurrentConversation()) {
          await this.fetchPreviousMessages(conversationPanel.scrollTop);
        }
      }
    },

    handleScroll(e) {
      const currentScrollTop = Number(
        e?.target?.scrollTop ?? this.conversationPanel?.scrollTop ?? 0
      );
      const isMatchingProgrammaticScroll =
        this.isProgrammaticScroll &&
        (this.programmaticScrollTop === null ||
          Math.abs(currentScrollTop - this.programmaticScrollTop) <= 2);

      if (
        isMatchingProgrammaticScroll ||
        this.currentChat?.dataFetched !== true
      ) {
        // Reset the flag
        this.isProgrammaticScroll = false;
        this.programmaticScrollTop = null;
        // Restoring the anchor after prepending history is not a request to
        // follow new messages. Only initial loading or an explicit bottom jump
        // resets the user's history-reading state.
        if (this.currentChat?.dataFetched !== true) {
          this.hasUserScrolled = false;
          this.hasUserScrolledUp = false;
        }
        this.lastScrollTop = currentScrollTop;
        emitter.emit(BUS_EVENTS.ON_MESSAGE_LIST_SCROLL);
        return;
      }

      this.isProgrammaticScroll = false;
      this.programmaticScrollTop = null;

      const previousScrollTop = Number(this.lastScrollTop ?? currentScrollTop);
      const scrolledUp = currentScrollTop < previousScrollTop;
      this.lastScrollTop = currentScrollTop;

      if (this.isNearConversationBottom(10) && !scrolledUp) {
        this.hasUserScrolled = false;
        this.hasUserScrolledUp = false;
      } else {
        this.hasUserScrolled = true;
        if (scrolledUp) {
          this.hasUserScrolledUp = true;
        }
      }

      if (
        this.isLoadingPrevious &&
        this.conversationPanel &&
        this.conversationPanel.scrollHeight === this.heightBeforeLoad
      ) {
        this.scrollTopBeforeLoad = currentScrollTop;
      }

      this.hideUnreadJumpWhenVisible();
      emitter.emit(BUS_EVENTS.ON_MESSAGE_LIST_SCROLL);

      if (scrolledUp && currentScrollTop < 100) {
        this.fetchPreviousMessages(currentScrollTop);
      } else if (
        !scrolledUp &&
        this.currentChat?.hasMoreAfterMessages &&
        this.isNearConversationBottom(120)
      ) {
        this.fetchNextMessages();
      }
    },

    makeMessagesRead() {
      if (this.isDraft) return;
      if (this.currentChat?.is_communication_thread) {
        this.$store.dispatch('markCommunicationThreadRead', {
          id: this.currentChat.id,
        });
        return;
      }

      this.$store.dispatch('markMessagesRead', { id: this.currentChat.id });
    },
    // The bubble the list hands over is a camel-cased copy made for display: it has lost the channel, the template and the other
    // keys the send was built from. The send needs the message as the store holds it, with the echo_id it had, so a retry of a
    // first message is answered by the server with the message it already made.
    async handleMessageRetry(message) {
      if (!message) return;
      const stored = (this.currentChat?.messages || []).find(
        item => String(item.id) === String(message.id)
      );
      if (!stored) return;

      await this.$store.dispatch('sendMessageWithData', stored);
    },
    async cancelCaptainResponse() {
      const conversationId = this.captainResponseConversationId;
      if (this.isCancellingCaptainResponse || !conversationId) return;

      this.isCancellingCaptainResponse = true;
      try {
        await ConversationApi.cancelCaptainResponse({ conversationId });
      } catch (error) {
        useAlert(this.$t('CONVERSATION.CAPTAIN_RESPONSE_CANCEL_FAILED'));
      } finally {
        this.isCancellingCaptainResponse = false;
      }
    },
    toggleReplyEditorSize() {
      this.resizableEditorWrapperRef?.toggleEditorExpand?.();
    },
    resetReplyEditorHeight() {
      this.resizableEditorWrapperRef?.resetEditorHeight?.();
    },
  },
};
</script>

<template>
  <div
    ref="messagesViewRef"
    class="flex flex-col justify-between flex-grow h-full min-w-0 m-0"
  >
    <div ref="topBannerRef">
      <InChatSearchBar
        v-if="!isDraft"
        :chat="currentChat"
        @jump-to-match="onSearchJumpToMatch"
      />

      <Banner
        v-if="hasDuplicateInstagramInbox"
        color-scheme="alert"
        class="mx-2 mt-2 overflow-hidden rounded-lg"
        :banner-message="$t('CONVERSATION.OLD_INSTAGRAM_INBOX_REPLY_BANNER')"
      />
    </div>
    <MessageList
      ref="conversationPanelRef"
      class="conversation-panel onelink-scrollbar flex-shrink flex-grow basis-px flex flex-col overflow-y-auto relative h-full m-0 pb-4"
      :current-user-id="currentUserId"
      :first-unread-id="visibleUnreadMessageIds[0]"
      :is-an-email-channel="isAnEmailChannel"
      :inbox-supports-reply-to="inboxSupportsReplyTo"
      :messages="getMessages"
      :unread-message-ids="visibleUnreadMessageIds"
      @retry="handleMessageRetry"
    >
      <template #beforeAll>
        <transition name="slide-up">
          <!-- eslint-disable-next-line vue/require-toggle-inside-transition -->
          <li
            class="min-h-[4rem] flex flex-shrink-0 flex-grow-0 items-center flex-auto justify-center max-w-full mt-0 mr-0 mb-1 ml-0 relative first:mt-auto last:mb-0 [overflow-anchor:none]"
          >
            <IntersectionObserver
              v-if="canObservePreviousMessages"
              :options="previousMessagesObserverOptions"
              @observed="onPreviousMessagesObserved"
            />
            <Spinner v-if="shouldShowSpinner" class="text-n-brand" />
          </li>
        </transition>
      </template>
      <template #unreadBadge>
        <li
          v-show="visibleUnreadMessageCount != 0"
          class="list-none flex justify-center items-center"
        >
          <span
            class="shadow-lg rounded-full bg-n-ruby-9 text-white text-xs font-medium my-2.5 mx-auto px-2.5 py-1.5"
          >
            {{ unreadMessageLabel }}
          </span>
        </li>
      </template>
      <template #after>
        <ConversationLabelSuggestion
          v-if="shouldShowLabelSuggestions"
          :suggested-labels="labelSuggestions"
          :chat-labels="currentChat.labels"
          :conversation-id="currentChat.id"
        />
        <li v-if="showPersonDialogEmptyState" class="list-none">
          <PersonDialogEmptyState
            :selected-channel-key="replyChannelState.key"
          />
        </li>
      </template>
    </MessageList>
    <div class="flex relative flex-col bg-n-surface-1">
      <button
        v-if="currentChat?.hasMoreAfterMessages && !isAnyoneTyping"
        type="button"
        data-testid="messages-view-jump-to-latest"
        class="absolute -top-10 ltr:right-4 rtl:left-4 z-20 inline-flex items-center gap-1.5 rounded-full border border-n-weak bg-n-solid-1 px-3 py-1.5 text-xs font-medium text-n-slate-12 shadow-md transition-colors hover:bg-n-alpha-2 disabled:cursor-wait"
        :disabled="isLoadingNext"
        @click="jumpToLatestMessages"
      >
        <Icon
          :icon="
            isLoadingNext ? 'i-lucide-loader-circle' : 'i-lucide-arrow-down'
          "
          class="size-3.5"
          :class="{ 'animate-spin': isLoadingNext }"
        />
        <span>{{ $t('CONVERSATION.JUMP_TO_LATEST') }}</span>
      </button>
      <button
        v-if="showUnreadJumpButton && !isAnyoneTyping"
        type="button"
        data-test-id="messages-view-unread-jump"
        class="absolute -top-10 left-1/2 z-20 inline-flex -translate-x-1/2 items-center gap-1 rounded-full border border-n-weak bg-n-solid-1 px-3 py-1.5 text-xs font-medium text-n-slate-12 shadow-md hover:bg-n-alpha-2 disabled:cursor-wait"
        :disabled="isLoadingOpenedUnread"
        @click="scrollToFirstOpenedUnread"
      >
        <Icon
          :icon="
            isLoadingOpenedUnread
              ? 'i-lucide-loader-circle'
              : 'i-lucide-arrow-up'
          "
          class="size-3.5"
          :class="{ 'animate-spin': isLoadingOpenedUnread }"
        />
        {{ unreadMessageLabel }}
      </button>
      <div
        v-if="isAnyoneTyping"
        class="absolute z-10 flex items-center w-full h-0 -top-8"
      >
        <div
          class="flex items-center py-2 pr-3 pl-5 shadow-md rounded-full bg-n-solid-1 border border-n-weak text-n-slate-12 text-xs font-semibold my-2.5 mx-auto"
        >
          {{ typingUserNames }}
          <img
            class="h-4 w-6 object-contain ltr:ml-2 rtl:mr-2"
            src="assets/images/typing.gif"
            alt="Someone is typing"
          />
          <button
            v-if="isCaptainAssistantTyping"
            type="button"
            class="inline-flex items-center justify-center flex-shrink-0 rounded-full bg-n-alpha-2 text-n-slate-11 hover:bg-n-alpha-3 hover:text-n-slate-12 disabled:opacity-50 disabled:cursor-not-allowed ltr:ml-2 rtl:mr-2 size-8"
            :title="$t('CONVERSATION.CAPTAIN_RESPONSE_CANCEL')"
            :aria-label="$t('CONVERSATION.CAPTAIN_RESPONSE_CANCEL')"
            :disabled="
              isCancellingCaptainResponse || !captainResponseConversationId
            "
            @click="cancelCaptainResponse"
          >
            <Icon icon="i-ph-stop-fill" class="size-[1.375rem] text-current" />
          </button>
        </div>
      </div>
      <CallOperatorIndicator :chat="currentChat" />
      <ResizableEditorWrapper
        ref="resizableEditorWrapperRef"
        :container-height="Math.max(0, containerHeight - topBannerHeight)"
      >
        <ReplyBox @toggle-editor-size="toggleReplyEditorSize" />
      </ResizableEditorWrapper>
    </div>
  </div>
</template>

import AuthAPI from '../api/auth';
import BaseActionCableConnector from '../../shared/helpers/BaseActionCableConnector';
import { BUS_EVENTS } from 'shared/constants/busEvents';
import { emitter } from 'shared/helpers/mitt';
import { useImpersonation } from 'dashboard/composables/useImpersonation';
import { handleSessionReplaced } from '../store/utils/api';
import {
  useWhatsappCallsStore,
  getOutboundCallState,
} from 'dashboard/stores/whatsappCalls';
import {
  isCallAddressedToAnotherOperator,
  useCallsStore,
} from 'dashboard/stores/calls';
import { useCallOperatorActivityStore } from 'dashboard/stores/callOperatorActivity';
import { TERMINAL_STATUSES } from 'dashboard/helper/voice';
import { useCrmReferencesStore } from 'dashboard/stores/crm/references';
import {
  clearPreparedInboundAgentAnswer,
  handleAgentOffer,
  handleCallAgentOffer,
  handleMediaLegClosed,
  isMediaLegClosedError,
  prewarmInboundAgentAnswerForCall,
  startCallRecording,
} from 'dashboard/composables/useWhatsappCallSession';
import {
  callsApiFor,
  isTelegramPersonalProvider,
} from 'dashboard/api/telegramPersonalCalls';
import types from 'dashboard/store/mutation-types';
import {
  startFaviconBlinking,
  stopFaviconBlinking,
} from './AudioAlerts/faviconHelper';

let audioNotificationHelperPromise;
const SIDEBAR_UNREAD_COUNTS_REFRESH_DELAY = 1000;
const SIDEBAR_UNREAD_COUNTS_MIN_INTERVAL = 30000;
const SIDEBAR_UNREAD_COUNTS_LOCK_TTL = 15000;
const SIDEBAR_UNREAD_COUNTS_CACHE_TTL = 30000;
const SIDEBAR_UNREAD_COUNTS_STORAGE_PREFIX = 'chatwoot:sidebar-unread-counts';
const SIDEBAR_UNREAD_COUNTS_CONTEXT_KEYS = [
  'inboxId',
  'status',
  'assigneeType',
  'labels',
  'labelsScope',
  'teamId',
  'teamScope',
  'conversationType',
  'communicationThreadMode',
  'crmPipelineId',
  'crmStageId',
  'appointmentStatus',
  'unread',
  'waitingForCallback',
  'callsOnly',
  'queryData',
];
const CRM_PIPELINES_REFRESH_DELAY = 500;

const stableSerialize = value => {
  if (Array.isArray(value)) return `[${value.map(stableSerialize).join(',')}]`;
  if (value && typeof value === 'object') {
    return `{${Object.keys(value)
      .sort()
      .map(key => `${JSON.stringify(key)}:${stableSerialize(value[key])}`)
      .join(',')}}`;
  }
  return JSON.stringify(value);
};

const stringHash = value => {
  let hash = 5381;
  for (let index = 0; index < value.length; index += 1) {
    hash = (hash * 33 + value.charCodeAt(index)) % 2147483647;
  }
  return hash.toString(36);
};

const getAudioNotificationHelper = () => {
  audioNotificationHelperPromise ||= import(
    './AudioAlerts/DashboardAudioNotificationHelper'
  ).then(
    ({ default: DashboardAudioNotificationHelper }) =>
      DashboardAudioNotificationHelper
  );
  return audioNotificationHelperPromise;
};

const notifyAudioOnNewMessage = data => {
  getAudioNotificationHelper()
    .then(DashboardAudioNotificationHelper => {
      DashboardAudioNotificationHelper.onNewMessage(data);
    })
    .catch(() => {});
};

const { isImpersonating } = useImpersonation();

const voiceCallMetadata = data => data?.metadata || data?.route_metadata || {};

const isServerManagedVoiceCall = data => {
  const metadata = voiceCallMetadata(data);
  const callRef = data?.call_ref || data?.callSid || data?.call_sid;
  return (
    metadata.source === 'server_janus_sip' ||
    metadata.server_runtime === true ||
    metadata.serverRuntime === true ||
    data?.server_runtime === true ||
    data?.serverRuntime === true ||
    data?.janus?.server_runtime === true ||
    String(callRef || '').includes(':janus-server:')
  );
};

class ActionCableConnector extends BaseActionCableConnector {
  constructor(app, pubsubToken, authClientId = null) {
    const { websocketURL = '' } = window.chatwootConfig || {};
    super(app, pubsubToken, authClientId, websocketURL);
    this.CancelTyping = [];
    this.sidebarUnreadCountsRefreshTimer = null;
    this.isSidebarUnreadCountsRefreshInFlight = false;
    this.hasQueuedSidebarUnreadCountsRefresh = false;
    this.lastSidebarUnreadCountsRefreshAt = 0;
    this.lastSidebarUnreadCountsRequestedAt = 0;
    this.isDisconnected = false;
    this.sidebarUnreadCountsStorageKey = `${SIDEBAR_UNREAD_COUNTS_STORAGE_PREFIX}:${this.app.$store.getters.getCurrentAccountId}:${this.app.$store.getters.getCurrentUserID}`;
    if (typeof window !== 'undefined') {
      window.addEventListener('storage', this.onSidebarUnreadCountsStorage);
    }
    if (typeof document !== 'undefined') {
      document.addEventListener(
        'visibilitychange',
        this.onSidebarUnreadCountsVisibilityChange
      );
    }
    this.crmPipelinesRefreshTimer = null;
    this.isCrmPipelinesRefreshInFlight = false;
    this.hasQueuedCrmPipelinesRefresh = false;
    this.events = {
      'message.created': this.onMessageCreated,
      'message.updated': this.onMessageUpdated,
      'conversation.created': this.onConversationCreated,
      'conversation.deleted': this.onConversationDeleted,
      'conversation.status_changed': this.onStatusChange,
      'user:logout': this.onLogout,
      'page:reload': this.onReload,
      'assignee.changed': this.onAssigneeChanged,
      'conversation.typing_on': this.onTypingOn,
      'conversation.typing_off': this.onTypingOff,
      'conversation.contact_changed': this.onConversationContactChange,
      'presence.update': this.onPresenceUpdate,
      'contact.deleted': this.onContactDelete,
      'contact.updated': this.onContactUpdate,
      'conversation.mentioned': this.onConversationMentioned,
      'notification.created': this.onNotificationCreated,
      'notification.deleted': this.onNotificationDeleted,
      'notification.updated': this.onNotificationUpdated,
      'captain.reply_suggestion.progress':
        this.onCaptainReplySuggestionProgress,
      'captain.reply_suggestion.preview': this.onCaptainReplySuggestionPreview,
      'captain.reply_suggestion.result': this.onCaptainReplySuggestionResult,
      'conversation.read': this.onConversationRead,
      'conversation.updated': this.onConversationUpdated,
      'communication_thread.updated': this.onCommunicationThreadUpdated,
      'account.cache_invalidated': this.onCacheInvalidate,
      'auth.session_replaced': this.onSessionReplaced,
      'voice_call.incoming': this.onVoiceCallIncoming,
      'voice_call.status_changed': this.onVoiceCallStatusChanged,
      'voice_call.claimed': this.onVoiceCallClaimed,
      'voice_call.operator_activity': this.onVoiceCallOperatorActivity,
      'telephony.webphone_config_changed':
        this.onTelephonyWebphoneConfigChanged,
      'telephony.webphone_lease_taken_over':
        this.onTelephonyWebphoneLeaseTakenOver,
      'whatsapp_call.incoming': this.onWhatsappCallIncoming,
      'whatsapp_call.accepted': this.onWhatsappCallAccepted,
      'whatsapp_call.ended': this.onWhatsappCallEnded,
      'whatsapp_call.outbound_connected': this.onWhatsappCallOutboundConnected,
      'whatsapp_call.outbound_accepted': this.onWhatsappCallOutboundAccepted,
      'whatsapp_call.permission_granted': this.onWhatsappCallPermissionGranted,
      'whatsapp_call.agent_offer': this.onWhatsappCallAgentOffer,
      'whatsapp_call.agent_disconnected': this.onWhatsappCallAgentDisconnected,
      'telegram_personal_call.incoming': this.onTelegramPersonalCallIncoming,
      'telegram_personal_call.accepted': this.onWhatsappCallAccepted,
      'telegram_personal_call.ended': this.onWhatsappCallEnded,
      'telegram_personal_call.outbound_accepted':
        this.onWhatsappCallOutboundAccepted,
      'telegram_personal_call.agent_offer': data =>
        this.onWhatsappCallAgentOffer({
          ...data,
          provider: 'telegram_personal',
        }),
      'telegram_personal_call.agent_disconnected': data =>
        this.onWhatsappCallAgentDisconnected({
          ...data,
          provider: 'telegram_personal',
        }),
      'crm.deal.created': data =>
        this.onCrmDealRealtimeEvent('crm.deal.created', data),
      'crm.deal.updated': data =>
        this.onCrmDealRealtimeEvent('crm.deal.updated', data),
      'crm.deal.stage_changed': data =>
        this.onCrmDealRealtimeEvent('crm.deal.stage_changed', data),
      'crm.deal.archived': data =>
        this.onCrmDealRealtimeEvent('crm.deal.archived', data),
      'crm.deal.unarchived': data =>
        this.onCrmDealRealtimeEvent('crm.deal.unarchived', data),
      'crm.task.created': data =>
        this.onCrmTaskRealtimeEvent('crm.task.created', data),
      'crm.task.updated': data =>
        this.onCrmTaskRealtimeEvent('crm.task.updated', data),
      'crm.task.archived': data =>
        this.onCrmTaskRealtimeEvent('crm.task.archived', data),
      'crm.task.unarchived': data =>
        this.onCrmTaskRealtimeEvent('crm.task.unarchived', data),
    };
  }

  // eslint-disable-next-line class-methods-use-this
  onReconnect = () => {
    // Events may have been missed while offline: the "operator is calling"
    // lines start over and the open chat asks for them again.
    useCallOperatorActivityStore().clear();
    emitter.emit(BUS_EVENTS.WEBSOCKET_RECONNECT);
  };

  // eslint-disable-next-line class-methods-use-this
  onDisconnected = () => {
    stopFaviconBlinking();
    emitter.emit(BUS_EVENTS.WEBSOCKET_DISCONNECT);
  };

  isAValidEvent = (data, event) => {
    if (event === 'auth.session_replaced') {
      return true;
    }

    const eventData = data || {};
    const globalEvents = ['user:logout', 'page:reload'];
    if (globalEvents.includes(event)) return true;
    if (eventData.account_id === undefined || eventData.account_id === null)
      return false;

    return (
      String(this.app.$store.getters.getCurrentAccountId) ===
      String(eventData.account_id)
    );
  };

  // eslint-disable-next-line class-methods-use-this
  onSessionReplaced = data => {
    handleSessionReplaced(data);
  };

  onCrmDealRealtimeEvent = (event, data) => {
    emitter.emit(BUS_EVENTS.CRM_DEAL_REALTIME_EVENT, { event, ...data });
    this.fetchCrmPipelines();
  };

  // eslint-disable-next-line class-methods-use-this
  onCrmTaskRealtimeEvent = (event, data) => {
    emitter.emit(BUS_EVENTS.CRM_TASK_REALTIME_EVENT, { event, ...data });
  };

  syncContactLanguageFromMessage = data => {
    const sender = data?.sender;
    if (sender?.type !== 'contact' || !sender?.id) return;
    const senderAttrs = sender.additional_attributes;
    if (!senderAttrs || typeof senderAttrs !== 'object') return;
    const getContact = this.app.$store.getters?.['contacts/getContact'];
    const existing =
      typeof getContact === 'function' ? getContact(sender.id) : null;
    if (!existing?.id) return;

    const currentAttrs = existing.additional_attributes || {};
    if (
      currentAttrs.client_language === senderAttrs.client_language &&
      JSON.stringify(currentAttrs.client_language_breakdown || null) ===
        JSON.stringify(senderAttrs.client_language_breakdown || null)
    ) {
      return;
    }

    this.app.$store.dispatch('contacts/setContact', {
      ...existing,
      additional_attributes: {
        ...currentAttrs,
        client_language: senderAttrs.client_language,
        client_language_source: senderAttrs.client_language_source,
        client_language_confidence: senderAttrs.client_language_confidence,
        client_language_counts: senderAttrs.client_language_counts,
        client_language_breakdown: senderAttrs.client_language_breakdown,
      },
    });
  };

  onMessageUpdated = data => {
    this.app.$store.dispatch('updateMessage', data);
    this.syncContactLanguageFromMessage(data);
  };

  onPresenceUpdate = data => {
    if (isImpersonating.value) return;
    this.app.$store.dispatch('contacts/updatePresence', data.contacts);
    this.app.$store.dispatch('agents/updatePresence', data.users);
    this.app.$store.dispatch('setCurrentUserAvailability', data.users);
  };

  onConversationContactChange = payload => {
    const { meta = {}, id: conversationId } = payload;
    const { sender } = meta || {};
    if (conversationId) {
      this.app.$store.dispatch('updateConversationContact', {
        conversationId,
        ...sender,
        conversationUpdatedAt: payload.updated_at,
        ...(Array.isArray(payload.channels) && {
          replyChannels: payload.channels,
          ...(payload.channels_snapshot_at != null && {
            channelsSnapshotAt: payload.channels_snapshot_at,
          }),
        }),
      });
    }
  };

  onAssigneeChanged = payload => {
    const { id } = payload;
    if (id) {
      this.app.$store.dispatch('updateConversation', payload);
    }
    this.fetchConversationStats();
  };

  onConversationCreated = data => {
    this.app.$store.dispatch('addConversation', data);
    this.fetchConversationStats();
  };

  onConversationDeleted = data => {
    this.app.$store.dispatch('observeConversationDeletion', data);
  };

  onConversationRead = data => {
    this.app.$store.dispatch('updateConversation', data);
    this.fetchSidebarUnreadCounts();
  };

  // eslint-disable-next-line class-methods-use-this
  onLogout = () => AuthAPI.logout();

  onMessageCreated = data => {
    const {
      conversation: { last_activity_at: lastActivityAt },
      conversation_id: conversationId,
    } = data;
    notifyAudioOnNewMessage(data);
    this.app.$store.dispatch('addMessage', data);
    this.syncContactLanguageFromMessage(data);
    this.app.$store.dispatch('updateConversationLastActivity', {
      lastActivityAt,
      conversationId,
    });
    const isActivity =
      data?.message_type === 2 || data?.message_type === 'activity';
    const isTemplate =
      data?.message_type === 3 || data?.message_type === 'template';
    if (!data?.private && !isActivity && !isTemplate) {
      this.fetchConversationStats();
    } else {
      this.fetchSidebarUnreadCounts();
    }
  };

  // eslint-disable-next-line class-methods-use-this
  onReload = () => window.location.reload();

  onStatusChange = data => {
    this.app.$store.dispatch('updateConversation', data);
    this.fetchConversationStats({ realtime: true });
  };

  onConversationUpdated = data => {
    this.app.$store.dispatch('updateConversation', data);
    this.fetchConversationStats();
  };

  onCommunicationThreadUpdated = data => {
    this.app.$store.dispatch('updateCommunicationThreadRealtime', data);
    this.fetchConversationStats({
      realtime: data?.source_event === 'conversation.status_changed',
    });
  };

  onTypingOn = ({ conversation, user }) => {
    const conversationId = conversation.id;

    this.clearTimer(conversationId);
    this.app.$store.dispatch('conversationTypingStatus/create', {
      conversationId,
      user,
    });
    this.initTimer({ conversation, user });
  };

  onTypingOff = ({ conversation, user }) => {
    const conversationId = conversation.id;

    this.clearTimer(conversationId);
    this.app.$store.dispatch('conversationTypingStatus/destroy', {
      conversationId,
      user,
    });
  };

  onConversationMentioned = data => {
    this.app.$store.dispatch('addMentions', data);
  };

  clearTimer = conversationId => {
    const timerEvent = this.CancelTyping[conversationId];

    if (timerEvent) {
      clearTimeout(timerEvent);
      this.CancelTyping[conversationId] = null;
    }
  };

  initTimer = ({ conversation, user }) => {
    const conversationId = conversation.id;
    const timeoutMs = user.type === 'captain_assistant' ? 120000 : 30000;

    this.CancelTyping[conversationId] = setTimeout(() => {
      this.onTypingOff({ conversation, user });
    }, timeoutMs);
  };

  fetchConversationStats = ({ realtime = false } = {}) => {
    const filters =
      this.app.$store.state?.conversations?.conversationFilters || {};
    this.app.$store.dispatch(
      'conversationStats/get',
      {
        ...filters,
        ...(realtime ? { refreshPriority: 'realtime' } : {}),
      },
      { root: true }
    );
    this.fetchSidebarUnreadCounts();
  };

  sidebarUnreadCountsContextId = (filters = null) => {
    const currentFilters =
      filters ||
      this.app.$store.state?.conversations?.conversationFilters ||
      {};
    const countContext = Object.fromEntries(
      SIDEBAR_UNREAD_COUNTS_CONTEXT_KEYS.map(key => [key, currentFilters[key]])
    );
    return stringHash(stableSerialize(countContext));
  };

  // eslint-disable-next-line class-methods-use-this
  isSidebarUnreadCountsRefreshVisible = () => {
    return (
      typeof document === 'undefined' || document.visibilityState !== 'hidden'
    );
  };

  onSidebarUnreadCountsVisibilityChange = () => {
    if (
      !this.isDisconnected &&
      this.isSidebarUnreadCountsRefreshVisible() &&
      this.hasQueuedSidebarUnreadCountsRefresh
    ) {
      this.hasQueuedSidebarUnreadCountsRefresh = false;
      this.fetchSidebarUnreadCounts();
    }
  };

  onSidebarUnreadCountsStorage = event => {
    if (
      this.isDisconnected ||
      event.key !== this.sidebarUnreadCountsStorageKey ||
      !event.newValue
    )
      return;

    try {
      const payload = JSON.parse(event.newValue);
      if (payload.contextId !== this.sidebarUnreadCountsContextId()) return;
      const refreshedAt = Number(payload.refreshedAt);
      const requestedAt = Number(payload.requestedAt);
      if (
        !Number.isFinite(refreshedAt) ||
        !Number.isFinite(requestedAt) ||
        Date.now() - refreshedAt > SIDEBAR_UNREAD_COUNTS_CACHE_TTL ||
        requestedAt < this.lastSidebarUnreadCountsRequestedAt ||
        refreshedAt <= this.lastSidebarUnreadCountsRefreshAt
      )
        return;

      this.app.$store.commit?.(
        types.SET_CONVERSATION_SIDEBAR_UNREAD_COUNTS,
        payload.counts || {}
      );
      this.lastSidebarUnreadCountsRequestedAt = requestedAt;
      this.lastSidebarUnreadCountsRefreshAt = refreshedAt;
      this.hasQueuedSidebarUnreadCountsRefresh = false;
      if (this.sidebarUnreadCountsRefreshTimer) {
        clearTimeout(this.sidebarUnreadCountsRefreshTimer);
        this.sidebarUnreadCountsRefreshTimer = null;
      }
    } catch {
      // Ignore malformed or unavailable cross-tab cache data.
    }
  };

  publishSidebarUnreadCounts = (contextId, counts, requestedAt) => {
    if (typeof window === 'undefined' || !window.localStorage) return;

    try {
      window.localStorage.setItem(
        this.sidebarUnreadCountsStorageKey,
        JSON.stringify({
          contextId,
          counts,
          requestedAt,
          refreshedAt: Date.now(),
        })
      );
    } catch {
      // Cross-tab coordination is an optimization; local refresh still works.
    }
  };

  runSidebarUnreadCountsWithStorageLock = async (lockName, callback) => {
    if (typeof window === 'undefined' || !window.localStorage) {
      await callback(() => true);
      return true;
    }

    const lockKey = `${this.sidebarUnreadCountsStorageKey}:lock:${lockName}`;
    await Promise.resolve();
    const now = Date.now();
    const owner = `${now}:${Math.random()}`;
    let acquired = false;
    try {
      const existingLock = JSON.parse(window.localStorage.getItem(lockKey));
      if (existingLock?.expiresAt > now) return false;

      window.localStorage.setItem(
        lockKey,
        JSON.stringify({
          owner,
          expiresAt: now + SIDEBAR_UNREAD_COUNTS_LOCK_TTL,
        })
      );
      const acquiredLock = JSON.parse(window.localStorage.getItem(lockKey));
      if (acquiredLock?.owner !== owner) return false;
      acquired = true;
    } catch {
      await callback(() => true);
      return true;
    }

    let lockLost = false;
    const isLockOwned = () => {
      try {
        const currentLock = JSON.parse(window.localStorage.getItem(lockKey));
        return currentLock?.owner === owner;
      } catch {
        return false;
      }
    };
    const leaseRenewalTimer = setInterval(
      () => {
        if (!isLockOwned()) {
          lockLost = true;
          return;
        }

        try {
          window.localStorage.setItem(
            lockKey,
            JSON.stringify({
              owner,
              expiresAt: Date.now() + SIDEBAR_UNREAD_COUNTS_LOCK_TTL,
            })
          );
        } catch {
          lockLost = true;
        }
      },
      Math.floor(SIDEBAR_UNREAD_COUNTS_LOCK_TTL / 3)
    );

    try {
      await callback(() => acquired && !lockLost && isLockOwned());
      return true;
    } finally {
      clearInterval(leaseRenewalTimer);
      try {
        const currentLock = JSON.parse(window.localStorage.getItem(lockKey));
        if (currentLock?.owner === owner)
          window.localStorage.removeItem(lockKey);
      } catch {
        // Ignore cleanup failures; the lease will expire.
      }
    }
  };

  runSidebarUnreadCountsWithCrossTabLock = async (contextId, callback) => {
    const lockName = `${this.sidebarUnreadCountsStorageKey}:${contextId}`;
    if (typeof navigator !== 'undefined' && navigator.locks?.request) {
      return navigator.locks.request(
        lockName,
        { ifAvailable: true },
        async lock => {
          if (!lock) return false;

          await callback(() => true);
          return true;
        }
      );
    }

    return this.runSidebarUnreadCountsWithStorageLock(lockName, callback);
  };

  fetchSidebarUnreadCounts = () => {
    if (this.isDisconnected) return;
    if (!this.isSidebarUnreadCountsRefreshVisible()) {
      this.hasQueuedSidebarUnreadCountsRefresh = true;
      return;
    }
    if (this.sidebarUnreadCountsRefreshTimer) return;

    if (this.isSidebarUnreadCountsRefreshInFlight) {
      this.hasQueuedSidebarUnreadCountsRefresh = true;
      return;
    }

    const elapsedSinceRefresh = this.lastSidebarUnreadCountsRefreshAt
      ? Date.now() - this.lastSidebarUnreadCountsRefreshAt
      : Number.POSITIVE_INFINITY;
    const refreshDelay = Math.max(
      SIDEBAR_UNREAD_COUNTS_REFRESH_DELAY,
      SIDEBAR_UNREAD_COUNTS_MIN_INTERVAL - elapsedSinceRefresh
    );
    this.sidebarUnreadCountsRefreshTimer = setTimeout(() => {
      this.sidebarUnreadCountsRefreshTimer = null;
      this.dispatchSidebarUnreadCountsRefresh();
    }, refreshDelay);
  };

  dispatchSidebarUnreadCountsRefresh = () => {
    if (this.isDisconnected) return;
    if (!this.isSidebarUnreadCountsRefreshVisible()) {
      this.hasQueuedSidebarUnreadCountsRefresh = true;
      return;
    }

    this.isSidebarUnreadCountsRefreshInFlight = true;
    const filters = {
      ...(this.app.$store.state?.conversations?.conversationFilters || {}),
    };
    const contextId = this.sidebarUnreadCountsContextId(filters);
    const requestedAt = Date.now();
    this.lastSidebarUnreadCountsRequestedAt = requestedAt;
    this.runSidebarUnreadCountsWithCrossTabLock(
      contextId,
      async isLockOwned => {
        if (this.isDisconnected) return;

        const counts = await this.app.$store.dispatch(
          'fetchRealtimeSidebarUnreadCounts',
          filters
        );
        if (this.isDisconnected || (isLockOwned && !isLockOwned())) return;

        this.lastSidebarUnreadCountsRefreshAt = Date.now();
        if (counts !== undefined) {
          this.publishSidebarUnreadCounts(contextId, counts, requestedAt);
        }
      }
    )
      .then(acquired => {
        if (!acquired) this.hasQueuedSidebarUnreadCountsRefresh = true;
      })
      .catch(() => {
        this.hasQueuedSidebarUnreadCountsRefresh = true;
      })
      .finally(() => {
        this.isSidebarUnreadCountsRefreshInFlight = false;
        if (!this.isDisconnected && this.hasQueuedSidebarUnreadCountsRefresh) {
          this.hasQueuedSidebarUnreadCountsRefresh = false;
          this.fetchSidebarUnreadCounts();
        }
      });
  };

  disconnect() {
    this.isDisconnected = true;
    stopFaviconBlinking();
    if (this.sidebarUnreadCountsRefreshTimer) {
      clearTimeout(this.sidebarUnreadCountsRefreshTimer);
      this.sidebarUnreadCountsRefreshTimer = null;
    }
    if (this.crmPipelinesRefreshTimer) {
      clearTimeout(this.crmPipelinesRefreshTimer);
      this.crmPipelinesRefreshTimer = null;
    }
    this.hasQueuedSidebarUnreadCountsRefresh = false;
    this.hasQueuedCrmPipelinesRefresh = false;
    if (typeof window !== 'undefined') {
      window.removeEventListener('storage', this.onSidebarUnreadCountsStorage);
    }
    if (typeof document !== 'undefined') {
      document.removeEventListener(
        'visibilitychange',
        this.onSidebarUnreadCountsVisibilityChange
      );
    }
    super.disconnect();
  }

  fetchCrmPipelines = () => {
    if (this.isDisconnected) return;
    if (this.crmPipelinesRefreshTimer) return;

    if (this.isCrmPipelinesRefreshInFlight) {
      this.hasQueuedCrmPipelinesRefresh = true;
      return;
    }

    this.crmPipelinesRefreshTimer = setTimeout(() => {
      this.crmPipelinesRefreshTimer = null;
      this.dispatchCrmPipelinesRefresh();
    }, CRM_PIPELINES_REFRESH_DELAY);
  };

  dispatchCrmPipelinesRefresh = () => {
    if (this.isDisconnected) return;
    this.isCrmPipelinesRefreshInFlight = true;
    Promise.resolve()
      .then(() => useCrmReferencesStore().loadPipelines())
      .catch(() => {})
      .finally(() => {
        this.isCrmPipelinesRefreshInFlight = false;
        if (!this.isDisconnected && this.hasQueuedCrmPipelinesRefresh) {
          this.hasQueuedCrmPipelinesRefresh = false;
          this.fetchCrmPipelines();
        }
      });
  };

  onContactDelete = data => {
    this.app.$store.dispatch(
      'contacts/deleteContactThroughConversations',
      data.id
    );
    this.fetchConversationStats();
  };

  onContactUpdate = data => {
    this.app.$store.dispatch('contacts/updateContact', data);
    this.app.$store.dispatch('updateContactInConversations', data);
  };

  onNotificationCreated = data => {
    // Types turned off in the inbox settings stay out of the notification
    // panel, like in the list the server returns; only the counts change.
    if (data.inbox_notification_enabled === false) {
      this.app.$store.dispatch('notifications/setNotificationCounts', data);
      return;
    }
    this.app.$store.dispatch('notifications/addNotification', data);
    if (data.inbox_notification_enabled === true) {
      startFaviconBlinking();
    }
  };

  onNotificationDeleted = data => {
    this.app.$store.dispatch('notifications/deleteNotification', data);
  };

  onNotificationUpdated = data => {
    this.app.$store.dispatch('notifications/updateNotification', data);
  };

  // eslint-disable-next-line class-methods-use-this
  onCaptainReplySuggestionProgress = data => {
    emitter.emit(BUS_EVENTS.CAPTAIN_REPLY_SUGGESTION_PROGRESS, data);
  };

  // The draft so far, while the AI is still writing it.
  // eslint-disable-next-line class-methods-use-this
  onCaptainReplySuggestionPreview = data => {
    emitter.emit(BUS_EVENTS.CAPTAIN_REPLY_SUGGESTION_PREVIEW, data);
  };

  // eslint-disable-next-line class-methods-use-this
  onCaptainReplySuggestionResult = data => {
    emitter.emit(BUS_EVENTS.CAPTAIN_REPLY_SUGGESTION_RESULT, data);
  };

  onCacheInvalidate = data => {
    const keys = data.cache_keys;
    this.app.$store.dispatch('labels/revalidate', { newKey: keys.label });
    this.app.$store.dispatch('inboxes/revalidate', { newKey: keys.inbox });
  };

  // eslint-disable-next-line class-methods-use-this
  onVoiceCallIncoming = data => {
    const serverManagedVoiceCall = isServerManagedVoiceCall(data);
    // A call the AI voice agent handles, or one addressed to other operators
    // only, is not this employee's: no card for it.
    if (serverManagedVoiceCall) return;
    // (The server sends an incoming call to its operators only; a call that
    // somebody else already took does not ring here.)
    if (
      isCallAddressedToAnotherOperator(
        {
          operatorClaim: data.operator_claim || data.operatorClaim,
          operatorCandidates:
            data.operator_candidates || data.operatorCandidates,
          operatorCandidateUserIds:
            data.operator_candidate_user_ids || data.operatorCandidateUserIds,
          targetUserId:
            data.target_user_id ||
            data.targetUserId ||
            data.chatwoot_user_id ||
            data.chatwootUserId,
        },
        this.app.$store.getters.getCurrentUserID
      )
    ) {
      return;
    }

    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: data.call_sid || data.callSid || data.call_ref,
      accountId: data.account_id || data.accountId,
      status: data.status || 'ringing',
      startedAt: data.started_at || data.startedAt,
      answeredAt: data.answered_at || data.answeredAt,
      callDirection: data.call_direction || data.direction || 'inbound',
      conversationId: data.conversation_id || data.conversation_display_id,
      conversationDisplayId:
        data.conversation_display_id || data.conversation_id,
      conversationDbId: data.conversation_db_id || data.conversationDbId,
      communicationThreadId:
        data.communication_thread_id || data.communicationThreadId,
      inboxId: data.inbox_id,
      numberRef: data.number_ref || data.numberRef,
      logicalCallKey:
        data.logical_call_key ||
        data.logicalCallKey ||
        data.call_group_key ||
        data.callGroupKey,
      provider: data.provider,
      contactId: data.contact_id || data.contactId,
      senderId: data.sender_id,
      caller: data.caller,
      fromNumber: data.from_number || data.fromNumber,
      toNumber: data.to_number || data.toNumber,
      operatorClaim: data.operator_claim || data.operatorClaim || null,
      operatorCandidates:
        data.operator_candidates || data.operatorCandidates || null,
      operatorCandidateUserIds:
        data.operator_candidate_user_ids ||
        data.operatorCandidateUserIds ||
        null,
      targetUserId:
        data.target_user_id ||
        data.targetUserId ||
        data.chatwoot_user_id ||
        data.chatwootUserId ||
        null,
      operatorInternalExtension:
        data.operator_internal_extension || data.operatorInternalExtension,
      sipProfileId: data.sip_profile_id || data.sipProfileId,
      janusCallRef: data.janus_call_ref || data.janusCallRef,
      janusSessionKey: data.janus_session_key || data.janusSessionKey,
      sipuniNativeWebphoneCorrelation:
        data.sipuni_native_webphone_correlation ??
        data.sipuniNativeWebphoneCorrelation,
      browserJoinSupported:
        data.browser_join_supported ?? data.browserJoinSupported,
      browserJoinUnsupportedReason: serverManagedVoiceCall
        ? 'AI_AGENT_HANDLING'
        : data.browser_join_unsupported_reason ||
          data.browserJoinUnsupportedReason,
      serverManagedVoiceCall,
    });
  };

  // eslint-disable-next-line class-methods-use-this
  onVoiceCallStatusChanged = data => {
    const serverManagedVoiceCall = isServerManagedVoiceCall(data);
    // The AI voice agent's calls get no card; only their end is processed.
    if (serverManagedVoiceCall && !TERMINAL_STATUSES.includes(data.status)) {
      return;
    }

    const callsStore = useCallsStore();
    const currentUserId = this.app.$store.getters.getCurrentUserID;
    callsStore.handleCallStatusChanged({
      callSid: data.call_sid || data.callSid || data.call_ref,
      accountId: data.account_id || data.accountId,
      status: data.status,
      startedAt: data.started_at || data.startedAt,
      answeredAt: data.answered_at || data.answeredAt,
      callDirection: data.call_direction || data.direction,
      conversationId: data.conversation_id || data.conversation_display_id,
      conversationDisplayId:
        data.conversation_display_id || data.conversation_id,
      conversationDbId: data.conversation_db_id || data.conversationDbId,
      communicationThreadId:
        data.communication_thread_id || data.communicationThreadId,
      inboxId: data.inbox_id,
      numberRef: data.number_ref || data.numberRef,
      logicalCallKey:
        data.logical_call_key ||
        data.logicalCallKey ||
        data.call_group_key ||
        data.callGroupKey,
      logicalCallTerminal:
        data.logical_call_terminal ?? data.logicalCallTerminal,
      provider: data.provider,
      contactId: data.contact_id || data.contactId,
      senderId: data.sender_id,
      caller: data.caller,
      fromNumber: data.from_number || data.fromNumber,
      toNumber: data.to_number || data.toNumber,
      operatorClaim: data.operator_claim || data.operatorClaim || null,
      operatorCandidates:
        data.operator_candidates || data.operatorCandidates || null,
      operatorCandidateUserIds:
        data.operator_candidate_user_ids ||
        data.operatorCandidateUserIds ||
        null,
      targetUserId:
        data.target_user_id ||
        data.targetUserId ||
        data.chatwoot_user_id ||
        data.chatwootUserId ||
        null,
      operatorInternalExtension:
        data.operator_internal_extension || data.operatorInternalExtension,
      sipProfileId: data.sip_profile_id || data.sipProfileId,
      janusCallRef: data.janus_call_ref || data.janusCallRef,
      janusSessionKey: data.janus_session_key || data.janusSessionKey,
      sipuniNativeWebphoneCorrelation:
        data.sipuni_native_webphone_correlation ??
        data.sipuniNativeWebphoneCorrelation,
      browserJoinSupported:
        data.browser_join_supported ?? data.browserJoinSupported,
      browserJoinUnsupportedReason: serverManagedVoiceCall
        ? 'AI_AGENT_HANDLING'
        : data.browser_join_unsupported_reason ||
          data.browserJoinUnsupportedReason,
      serverManagedVoiceCall,
      currentUserId,
    });
  };

  // eslint-disable-next-line class-methods-use-this
  onVoiceCallClaimed = data => {
    const callsStore = useCallsStore();
    const currentUserId = this.app.$store.getters.getCurrentUserID;
    callsStore.handleCallClaimed(data, currentUserId);
  };

  // eslint-disable-next-line class-methods-use-this
  onVoiceCallOperatorActivity = data => {
    const currentUserId = this.app.$store.getters.getCurrentUserID;
    useCallOperatorActivityStore().applyActivity(data, currentUserId);
  };

  // eslint-disable-next-line class-methods-use-this
  onTelephonyWebphoneConfigChanged = data => {
    emitter.emit(BUS_EVENTS.TELEPHONY_WEBPHONE_CONFIG_CHANGED, data);
  };

  // eslint-disable-next-line class-methods-use-this
  onTelephonyWebphoneLeaseTakenOver = data => {
    emitter.emit(BUS_EVENTS.TELEPHONY_WEBPHONE_LEASE_TAKEN_OVER, data);
  };

  // eslint-disable-next-line class-methods-use-this
  onTelegramPersonalCallIncoming = data => {
    this.onWhatsappCallIncoming({ ...data, provider: 'telegram_personal' });
  };

  // eslint-disable-next-line class-methods-use-this
  onWhatsappCallIncoming = data => {
    const whatsappCallsStore = useWhatsappCallsStore();
    const currentUserId = this.app.$store.getters.getCurrentUserID;
    // In server-relay mode, sdp_offer and ice_servers are absent — the media
    // server handles WebRTC with Meta/Telegram, and the browser only needs call metadata.
    const incomingCall = {
      id: data.id,
      callId: data.call_id,
      provider: data.provider || 'whatsapp',
      direction: data.direction,
      inboxId: data.inbox_id,
      conversationId: data.conversation_id,
      conversationDisplayId: data.conversation_display_id,
      communicationThreadId:
        data.communication_thread_id || data.communicationThreadId,
      caller: data.caller,
      sdpOffer: isTelegramPersonalProvider(data)
        ? null
        : data.sdp_offer || null,
      iceServers: isTelegramPersonalProvider(data)
        ? null
        : data.ice_servers || null,
      agentOffer: isTelegramPersonalProvider(data)
        ? null
        : data.agent_offer ||
          data.agent_offers?.[String(currentUserId)] ||
          null,
      mediaServerEnabled: data.media_server_enabled,
      mediaSessionId: data.media_session_id || null,
    };
    whatsappCallsStore.addIncomingCall(incomingCall);
    prewarmInboundAgentAnswerForCall(incomingCall)?.catch(err => {
      if (err?.cancelled) return;
      // eslint-disable-next-line no-console
      console.warn(
        '[WhatsApp Call] Failed to prewarm inbound agent answer:',
        err
      );
    });
  };

  onWhatsappCallAccepted = data => {
    const whatsappCallsStore = useWhatsappCallsStore();
    const currentUserId = this.app.$store.getters.getCurrentUserID;
    const answeredElsewhereBySameAgent =
      data.accepted_by_agent_id === currentUserId &&
      !whatsappCallsStore.isAccepting &&
      !this.matchesActiveCall(whatsappCallsStore.activeCall, data);
    // Remove incoming banner if accepted by another agent OR by the same agent on another device (e.g. Telegram softphone)
    if (
      data.accepted_by_agent_id !== currentUserId ||
      answeredElsewhereBySameAgent
    ) {
      whatsappCallsStore.handleCallAcceptedByOther(data.call_id, data.id);
      clearPreparedInboundAgentAnswer(data, {
        cleanupWebrtc: this.shouldCleanupPreparedInboundWebRTC(
          whatsappCallsStore,
          data
        ),
      });
    }
  };

  // eslint-disable-next-line class-methods-use-this
  onWhatsappCallEnded = data => {
    const whatsappCallsStore = useWhatsappCallsStore();
    whatsappCallsStore.handleCallEnded(data.call_id, data.id);
    clearPreparedInboundAgentAnswer(data, {
      cleanupWebrtc: this.shouldCleanupPreparedInboundWebRTC(
        whatsappCallsStore,
        data
      ),
    });
  };

  // eslint-disable-next-line class-methods-use-this
  shouldCleanupPreparedInboundWebRTC(whatsappCallsStore, data) {
    const activeCall = whatsappCallsStore.activeCall;
    if (!activeCall) return true;
    return activeCall.id === data.id || activeCall.callId === data.call_id;
  }

  // eslint-disable-next-line class-methods-use-this
  matchesActiveCall(activeCall, data) {
    if (!activeCall || !data) return false;
    if (
      isTelegramPersonalProvider(activeCall) !==
      isTelegramPersonalProvider(data)
    )
      return false;
    return (
      (activeCall.callId != null &&
        data.call_id != null &&
        String(activeCall.callId) === String(data.call_id)) ||
      (data.id !== null &&
        data.id !== undefined &&
        String(activeCall.id) === String(data.id))
    );
  }

  onWhatsappCallOutboundConnected = data => {
    const whatsappCallsStore = useWhatsappCallsStore();

    // Server-relay mode: data contains sdp_offer (media server generated offer
    // for Peer B) instead of sdp_answer.
    if (data.sdp_offer) {
      const activeCall = whatsappCallsStore.activeCall;
      if (!this.matchesActiveCall(activeCall, data)) {
        whatsappCallsStore.storePendingAgentOffer(data);
        return;
      }
      if (
        !activeCall.agentWebrtcConnected &&
        !activeCall.agentWebrtcConnecting
      ) {
        whatsappCallsStore.updateActiveCall({ agentWebrtcConnecting: true });
        handleAgentOffer(activeCall.id, data.sdp_offer, data.ice_servers, {
          direction: 'outbound',
          context: 'outbound-connected',
          peerId: data.peer_id,
          provider: activeCall.provider,
        })
          .then(() => {
            whatsappCallsStore.updateActiveCall({
              agentWebrtcConnected: true,
              agentWebrtcConnecting: false,
            });
            if (whatsappCallsStore.activeCall?.metaAccepted) {
              whatsappCallsStore.markActiveCallConnected();
              emitter.emit('whatsapp_call:agent_webrtc_connected');
            }
          })
          .catch(err => {
            whatsappCallsStore.updateActiveCall({
              agentWebrtcConnecting: false,
            });
            if (isMediaLegClosedError(err)) {
              handleMediaLegClosed(whatsappCallsStore);
              return;
            }
            // eslint-disable-next-line no-console
            console.error(
              '[WhatsApp Call] Failed to handle outbound agent offer:',
              err
            );
          });
      }
      return;
    }

    // Legacy mode: data contains sdp_answer (Meta's answer to browser's offer)
    const { pc, callId } = getOutboundCallState();
    if (pc && String(callId) === String(data.call_id) && data.sdp_answer) {
      pc.setRemoteDescription({ type: 'answer', sdp: data.sdp_answer }).catch(
        err => {
          // eslint-disable-next-line no-console
          console.error(
            '[WhatsApp Call] Failed to set remote SDP answer:',
            err
          );
        }
      );
    }
  };

  onWhatsappCallOutboundAccepted = data => {
    const whatsappCallsStore = useWhatsappCallsStore();
    const activeCall = whatsappCallsStore.activeCall;
    if (!this.matchesActiveCall(activeCall, data)) {
      return;
    }

    if (activeCall.serverRelay) {
      whatsappCallsStore.updateActiveCall({
        metaAccepted: true,
        ...(data.call_id ? { callId: data.call_id } : {}),
      });
      if (!activeCall.agentWebrtcConnected) {
        return;
      }
      whatsappCallsStore.markActiveCallConnected();
      emitter.emit('whatsapp_call:agent_webrtc_connected');
      return;
    }

    if (!activeCall.serverRelay) {
      whatsappCallsStore.markActiveCallConnected();
      const { pc, stream } = getOutboundCallState();
      if (pc && stream) startCallRecording(pc, stream, activeCall.id);
    }

    emitter.emit('whatsapp_call:agent_webrtc_connected');
  };

  // eslint-disable-next-line class-methods-use-this
  onWhatsappCallPermissionGranted = data => {
    emitter.emit('whatsapp_call:permission_granted', {
      contactName: data.contact_name,
    });
  };

  // Server-relay mode: the media server created Peer B and sent an SDP offer
  // for the agent's browser. This fires after POST /accept or POST /reconnect.
  // eslint-disable-next-line class-methods-use-this
  onWhatsappCallAgentOffer = data => {
    const whatsappCallsStore = useWhatsappCallsStore();
    const currentUserId = this.app.$store.getters.getCurrentUserID;
    if (
      data.accepted_by_agent_id &&
      data.accepted_by_agent_id !== currentUserId
    ) {
      return;
    }

    const activeCall = whatsappCallsStore.activeCall;

    if (!activeCall) {
      // Telegram account events only announce readiness. Never retain their
      // SDP as an accept fallback; grants come exclusively from protected APIs.
      if (!isTelegramPersonalProvider(data)) {
        whatsappCallsStore.storePendingAgentOffer(data);
      }
      return;
    }
    // Verify this offer is for the current active call
    if (!this.matchesActiveCall(activeCall, data)) {
      // Telegram account events only announce readiness. Never retain their
      // SDP as an accept fallback; grants come exclusively from protected APIs.
      if (!isTelegramPersonalProvider(data)) {
        whatsappCallsStore.storePendingAgentOffer(data);
      }
      return;
    }

    if (activeCall.providerAccepting) {
      // Telegram account events only announce readiness. Never retain their
      // SDP as an accept fallback; grants come exclusively from protected APIs.
      if (!isTelegramPersonalProvider(data)) {
        whatsappCallsStore.storePendingAgentOffer(data);
      }
      return;
    }

    if (
      (activeCall.agentWebrtcConnected || activeCall.agentWebrtcConnecting) &&
      !whatsappCallsStore.isReconnecting
    ) {
      return;
    }

    if (isTelegramPersonalProvider(activeCall)) {
      this.connectTelegramCallMedia(activeCall, data);
      return;
    }

    whatsappCallsStore.updateActiveCall({ agentWebrtcConnecting: true });
    handleAgentOffer(activeCall.id, data.sdp_offer, data.ice_servers, {
      direction: activeCall.direction,
      context: 'actioncable-agent-offer',
      usePrewarmedStream:
        activeCall.direction === 'incoming' ||
        activeCall.direction === 'inbound',
      peerId: data.peer_id,
      provider: activeCall.provider,
    })
      .then(() => {
        whatsappCallsStore.updateActiveCall({
          agentWebrtcConnected: true,
          agentWebrtcConnecting: false,
        });
        whatsappCallsStore.markActiveCallConnected();
        whatsappCallsStore.setReconnecting(false);
        // Emit event so the composable can start the timer
        emitter.emit('whatsapp_call:agent_webrtc_connected');
      })
      .catch(err => {
        whatsappCallsStore.updateActiveCall({ agentWebrtcConnecting: false });
        whatsappCallsStore.setReconnecting(false);
        if (isMediaLegClosedError(err)) {
          handleMediaLegClosed(whatsappCallsStore);
          return;
        }
        // eslint-disable-next-line no-console
        console.error('[WhatsApp Call] Failed to handle agent offer:', err);
      });
  };

  // eslint-disable-next-line class-methods-use-this
  connectTelegramCallMedia = async activeCall => {
    const store = useWhatsappCallsStore();
    const callScope = store.captureActiveCallScope();
    store.updateActiveCall({ agentWebrtcConnecting: true });
    try {
      // Broadcasts are readiness notifications only. Credentials are issued by
      // this authenticated API exclusively to the operator owning the call.
      const { data } = await callsApiFor(activeCall).show(activeCall.id);
      if (!store.matchesActiveCallScope(callScope)) return;
      if (!data.agent_offer || store.activeCall.agentWebrtcConnected) return;
      await handleCallAgentOffer(activeCall.id, data.agent_offer, {
        provider: 'telegram_personal',
        direction: activeCall.direction,
        context: 'actioncable-agent-offer',
        usePrewarmedStream: ['incoming', 'inbound'].includes(
          activeCall.direction
        ),
      });
      if (!store.matchesActiveCallScope(callScope)) return;
      store.updateActiveCall({
        agentWebrtcConnected: true,
        agentWebrtcConnecting: false,
      });
      if (
        (activeCall.direction !== 'outgoing' &&
          activeCall.direction !== 'outbound') ||
        store.activeCall.metaAccepted
      ) {
        store.markActiveCallConnected();
        emitter.emit('whatsapp_call:agent_webrtc_connected');
      }
    } catch (error) {
      if (!store.matchesActiveCallScope(callScope)) return;
      if (isMediaLegClosedError(error)) handleMediaLegClosed(store);
    } finally {
      if (store.matchesActiveCallScope(callScope)) {
        store.updateActiveCall({ agentWebrtcConnecting: false });
        store.setReconnecting(false);
      }
    }
  };

  // eslint-disable-next-line class-methods-use-this
  onWhatsappCallAgentDisconnected = async data => {
    const whatsappCallsStore = useWhatsappCallsStore();
    const activeCall = whatsappCallsStore.activeCall;

    if (!activeCall) return;
    if (!this.matchesActiveCall(activeCall, data)) {
      return;
    }

    if (
      isTelegramPersonalProvider(activeCall) &&
      whatsappCallsStore.isReconnecting
    )
      return;
    whatsappCallsStore.setReconnecting(true);
    whatsappCallsStore.updateActiveCall({
      agentWebrtcConnected: false,
      agentWebrtcConnecting: true,
    });

    const callScope = whatsappCallsStore.captureActiveCallScope();
    try {
      const { data: reconnectData } = await callsApiFor(activeCall).reconnect(
        activeCall.id
      );
      if (!whatsappCallsStore.matchesActiveCallScope(callScope)) return;
      const options = {
        direction: activeCall.direction || 'unknown',
        context: 'reconnect',
        peerId: reconnectData.peer_id,
        provider: activeCall.provider,
      };
      if (isTelegramPersonalProvider(activeCall)) {
        await handleCallAgentOffer(activeCall.id, reconnectData, options);
      } else {
        if (!reconnectData?.sdp_offer)
          throw new Error('Reconnect response missing sdp_offer');
        await handleAgentOffer(
          activeCall.id,
          reconnectData.sdp_offer,
          reconnectData.ice_servers,
          options
        );
      }
      if (!whatsappCallsStore.matchesActiveCallScope(callScope)) return;
      whatsappCallsStore.updateActiveCall({
        agentWebrtcConnected: true,
        agentWebrtcConnecting: false,
      });
      whatsappCallsStore.markActiveCallConnected();
      emitter.emit('whatsapp_call:agent_webrtc_connected');
    } catch (err) {
      if (!whatsappCallsStore.matchesActiveCallScope(callScope)) return;
      whatsappCallsStore.updateActiveCall({ agentWebrtcConnecting: false });
      if (isMediaLegClosedError(err)) {
        handleMediaLegClosed(whatsappCallsStore);
        return;
      }
      // eslint-disable-next-line no-console
      console.error('[WhatsApp Call] Failed to reconnect agent:', err);
    } finally {
      if (whatsappCallsStore.matchesActiveCallScope(callScope)) {
        whatsappCallsStore.setReconnecting(false);
      }
    }
  };
}

export default {
  init(store, pubsubToken, authClientId = null) {
    return new ActionCableConnector(
      { $store: store },
      pubsubToken,
      authClientId
    );
  },
};

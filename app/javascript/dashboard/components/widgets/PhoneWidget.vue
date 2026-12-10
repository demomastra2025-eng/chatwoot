<script setup>
import { computed, inject, onMounted, onUnmounted, ref, watch } from 'vue';
import { routeLocationKey } from 'vue-router';
import { useWindowSize } from '@vueuse/core';
import { useI18n } from 'vue-i18n';
import { useAlert } from 'dashboard/composables';
import { useMapGetter } from 'dashboard/composables/store';
import { useUISettings } from 'dashboard/composables/useUISettings';
import { useSipMicrophone } from 'dashboard/composables/useSipMicrophone';
import { useCallNotificationPermission } from 'dashboard/composables/useIncomingCallAttention';
import { usePhoneWidgetVisibility } from 'dashboard/composables/usePhoneWidgetVisibility';
import { usePhoneWidgetPosition } from 'dashboard/composables/usePhoneWidgetPosition';
import { INBOX_TYPES } from 'dashboard/helper/inbox';
import { normalizeDialNumber } from 'dashboard/helper/phoneDialNumber';
import WebphoneClient from 'dashboard/api/channel/voice/webphoneClient';
import TelegramSoftphoneAPI from 'dashboard/api/telephony/telegramSoftphone';
import {
  WEBPHONE_LINE_ELSEWHERE_REASON,
  WEBPHONE_TAKEOVER_REFUSED_CALL,
} from 'dashboard/api/channel/voice/webphoneLineState';
import { useCallsStore } from 'dashboard/stores/calls';
import {
  phoneLineProviderLabel,
  phoneWidgetStatusColor,
  usePhoneWidgetStore,
} from 'dashboard/stores/phoneWidget';
import { useWhatsappCallsStore } from 'dashboard/stores/whatsappCalls';
import VoiceCallButton from 'dashboard/components-next/Contacts/VoiceCallButton.vue';
import FloatingCallWidget from 'dashboard/components/widgets/FloatingCallWidget.vue';
import WhatsappCallWidget from 'dashboard/components/widgets/WhatsappCallWidget.vue';
import Button from 'dashboard/components-next/button/Button.vue';
import Input from 'dashboard/components-next/input/Input.vue';
import Select from 'dashboard/components-next/select/Select.vue';
import ComboBox from 'dashboard/components-next/combobox/ComboBox.vue';
import { usePhoneNativeCallTarget } from 'dashboard/composables/usePhoneNativeCallTarget';

const SIP_PROVIDERS = new Set([
  'asterisk_analog',
  'sipuni',
  'binotel',
  'beeline',
  'wazo',
]);
const STANDBY_REASON = WEBPHONE_LINE_ELSEWHERE_REASON;
const OWNER_TAB_BUSY_REASON = 'webphone_owner_tab_busy';
// Moving the phone between tabs removes its SIP session in both tabs until the
// new owner registers; keep the line on screen as "connecting" meanwhile
// instead of hiding the whole phone.
const HANDOVER_GRACE_MS = 15_000;
// A line held by the employee's other tab or computer ('standby') is
// refreshed too: the refresh takes the line over.
const ACTIONABLE_STATUSES = ['disconnected', 'error', 'ownerTab', 'standby'];
const dialKeys = ['1', '2', '3', '4', '5', '6', '7', '8', '9'];

const { t } = useI18n();
const inboxes = useMapGetter('inboxes/getInboxes');
const accountId = useMapGetter('getCurrentAccountId');
const isFeatureEnabledonAccount = useMapGetter(
  'accounts/isFeatureEnabledonAccount'
);
const isTelegramCallsBotEnabled = computed(
  () =>
    isFeatureEnabledonAccount.value?.(accountId.value, 'telegram_calls_bot') ===
    true
);
const currentUser = useMapGetter('getCurrentUser');
const callsStore = useCallsStore();
const phoneWidgetStore = usePhoneWidgetStore();
const whatsappCallsStore = useWhatsappCallsStore();
// Hiding only takes the widget off screen (v-show): this component and its
// call list stay mounted, so the SIP sessions keep running, browser SIP
// INVITEs are still reported and put in the calls store, and a new incoming
// call brings the phone back and rings.
const { hasCallActivity, isVisible, ownIncomingCalls, hide } =
  usePhoneWidgetVisibility();
const phone = ref('');
const selectedInboxId = ref(phoneWidgetStore.selectedInboxId || null);
const isExpanded = ref(false);
const mobileOpen = ref(false);
const { width: viewportWidth } = useWindowSize();
const mobileDocked = computed(() => viewportWidth.value < 640);
const route = inject(routeLocationKey, null);
const CONVERSATION_ROUTES = [
  'inbox_conversation',
  'conversation_through_inbox',
  'conversations_through_label',
  'team_conversations_through_label',
  'conversations_through_team',
  'conversations_through_folders',
  'conversation_through_mentions',
  'conversation_through_unattended',
  'inbox_view_conversation',
  'communication_thread_conversation',
  'communication_thread_contact',
];
const isConversationRoute = computed(() => {
  if (!route) return false;
  return (
    CONVERSATION_ROUTES.includes(route.name) ||
    Boolean(
      route.params?.conversation_id ||
        route.params?.conversationId ||
        route.params?.communication_thread_id
    )
  );
});
const mobileWidgetStyle = computed(() => ({
  bottom:
    !mobileOpen.value && isConversationRoute.value
      ? 'calc(4.75rem + env(safe-area-inset-bottom, 0px))'
      : 'calc(1rem + env(safe-area-inset-bottom, 0px))',
  maxWidth:
    'calc(100vw - 2rem - env(safe-area-inset-left, 0px) - env(safe-area-inset-right, 0px))',
}));
const isBootstrapping = ref(false);
const hasBootstrapped = ref(false);
const sipSessions = ref([]);
const connectingKeys = ref(new Set());
const callButton = ref(null);
const widgetRef = ref(null);
// Dragged by its header anywhere on screen, never past the window edges.
const { position, positionStyle, isDragging, startDrag, scheduleClamp } =
  usePhoneWidgetPosition(widgetRef);
let handoverTimer = null;

const voiceInboxes = computed(() =>
  (inboxes.value || []).filter(
    inbox =>
      inbox.channel_type === INBOX_TYPES.VOICE &&
      SIP_PROVIDERS.has(inbox.provider)
  )
);
// The inbox index contains account-wide channels; only the token bootstrap
// returns enabled browser-webphone sessions belonging to this user.
const availableVoiceInboxes = computed(() =>
  voiceInboxes.value.filter(inbox =>
    sipSessions.value.some(
      session => String(session.inboxId) === String(inbox.id)
    )
  )
);
// Once this user has a browser SIP line, keep the phone (and the embedded call
// cards with their SIP listeners) mounted. Live sessions briefly disappear while
// a line re-registers; unmounting then lost incoming INVITEs and every remount
// fetched a new webphone token, which triggered yet another re-registration.
const hasBrowserLine = ref(false);
watch(
  () => availableVoiceInboxes.value.length > 0,
  hasLine => {
    if (hasLine) hasBrowserLine.value = true;
  },
  { immediate: true }
);
watch(
  () => voiceInboxes.value.length,
  count => {
    if (count === 0) hasBrowserLine.value = false;
  }
);

const whatsappVoiceInboxes = computed(() =>
  (inboxes.value || []).filter(
    inbox =>
      inbox.channel_type === INBOX_TYPES.WHATSAPP &&
      (inbox.calling_enabled === true ||
        inbox.provider_config?.calling_enabled === true ||
        (hasBrowserLine.value && inbox.can_call === true))
  )
);
const hasWhatsappCallingInbox = computed(() =>
  (inboxes.value || []).some(
    inbox =>
      inbox.channel_type === INBOX_TYPES.WHATSAPP &&
      (inbox.calling_enabled === true ||
        inbox.provider_config?.calling_enabled === true)
  )
);

const telegramVoiceInboxes = computed(() =>
  (inboxes.value || []).filter(
    inbox =>
      inbox.channel_type === INBOX_TYPES.TELEGRAM_PERSONAL &&
      inbox.calling_enabled === true
  )
);
const whatsappIncomingCalls = computed(() =>
  Array.isArray(whatsappCallsStore?.incomingCalls)
    ? whatsappCallsStore.incomingCalls
    : []
);
const hasWhatsappActiveCall = computed(() =>
  Boolean(whatsappCallsStore?.hasActiveCall || whatsappCallsStore?.activeCall)
);
const hasWhatsappIncomingCall = computed(() =>
  Boolean(
    whatsappCallsStore?.hasIncomingCall ||
      whatsappIncomingCalls.value.length > 0
  )
);
const hasWhatsappCall = computed(
  () => hasWhatsappActiveCall.value || hasWhatsappIncomingCall.value
);

const allCallableInboxes = computed(() => [
  ...availableVoiceInboxes.value,
  ...whatsappVoiceInboxes.value,
  ...telegramVoiceInboxes.value,
]);

const selectedInbox = computed(
  () =>
    availableVoiceInboxes.value.find(
      inbox => String(inbox.id) === String(selectedInboxId.value)
    ) ||
    allCallableInboxes.value.find(
      inbox => String(inbox.id) === String(selectedInboxId.value)
    ) ||
    allCallableInboxes.value[0] ||
    null
);
const isNativeLine = computed(() =>
  [INBOX_TYPES.TELEGRAM_PERSONAL, INBOX_TYPES.WHATSAPP].includes(
    selectedInbox.value?.channel_type
  )
);
const sessionsForInbox = inboxId =>
  sipSessions.value.filter(
    session => String(session.inboxId) === String(inboxId)
  );
const bestSessionForInbox = inboxId => {
  const sessions = sessionsForInbox(inboxId);
  return (
    sessions.find(session => session.registered === true) || sessions[0] || null
  );
};
const selectedSessions = computed(() =>
  sessionsForInbox(selectedInboxId.value)
);
const selectedSession = computed(
  () =>
    selectedSessions.value.find(session => session.registered === true) ||
    selectedSessions.value[0]
);
const dialNumber = computed(() => normalizeDialNumber(phone.value));
const canDial = computed(() => Boolean(dialNumber.value));
const hasCall = computed(
  () =>
    callsStore.hasActiveCall ||
    callsStore.hasIncomingCall ||
    hasWhatsappCall.value
);
const {
  targetOptions,
  targetId,
  searchTargets,
  targetLoading,
  targetReason,
  initiateCall: initiateNativeCall,
  isInitiatingCall: isInitiatingNativeCall,
} = usePhoneNativeCallTarget({
  inbox: selectedInbox,
  accountId,
  busy: computed(() => hasCall.value),
});
// The employee's own call (ringing, being dialled or connected) is shown in
// the phone itself instead of the dialer; there is no second call window.
const hasOwnCall = computed(() =>
  Boolean(
    callsStore.hasActiveCall ||
      ownIncomingCalls.value.length ||
      hasWhatsappCall.value
  )
);
const callState = computed(() => {
  if (
    callsStore.hasActiveCall ||
    (hasWhatsappActiveCall.value &&
      whatsappCallsStore?.activeCall?.status !== 'ringing')
  ) {
    return 'active';
  }
  if (
    ownIncomingCalls.value.some(call => call?.callDirection !== 'outbound') ||
    hasWhatsappIncomingCall.value
  ) {
    return 'incoming';
  }
  if (
    ownIncomingCalls.value.length ||
    phoneWidgetStore.preparingOutboundCalls > 0 ||
    (hasWhatsappActiveCall.value &&
      whatsappCallsStore?.activeCall?.status === 'ringing')
  ) {
    return 'dialing';
  }
  return 'idle';
});
const activeCall = computed(() => callsStore.activeCall);
const { microphoneAvailable, microphoneMuted, toggleMicrophone } =
  useSipMicrophone(activeCall);
const microphoneLabel = computed(() => {
  if (!microphoneAvailable.value) {
    return t('PHONE_WIDGET.MICROPHONE_UNAVAILABLE');
  }
  return microphoneMuted.value
    ? t('PHONE_WIDGET.MICROPHONE_MUTED')
    : t('PHONE_WIDGET.MUTE_MICROPHONE');
});
const { uiSettings, updateUISettings } = useUISettings();
const ringtoneEnabled = computed(
  () => uiSettings.value?.voice_call_ringtone_enabled !== false
);
// Like the microphone, the ringtone button is an "off" switch: it is pressed
// (filled red, aria-pressed) while incoming calls ring without sound.
const ringtoneLabel = computed(() =>
  ringtoneEnabled.value
    ? t('PHONE_WIDGET.DISABLE_RINGTONE')
    : t('PHONE_WIDGET.RINGTONE_MUTED')
);
const toggleRingtone = () => {
  updateUISettings({ voice_call_ringtone_enabled: !ringtoneEnabled.value });
};
const { canRequestCallNotifications, requestCallNotifications } =
  useCallNotificationPermission();

const clearHandoverTimer = () => {
  if (handoverTimer) clearTimeout(handoverTimer);
  handoverTimer = null;
};
const syncSessions = () => {
  const inboxIds = new Set(voiceInboxes.value.map(inbox => String(inbox.id)));
  const liveSessions = Object.values(WebphoneClient.sessions)
    .filter(
      session =>
        SIP_PROVIDERS.has(session?.provider) &&
        inboxIds.has(String(session.inboxId))
    )
    .map(session => ({ ...session }));
  const liveKeys = new Set(liveSessions.map(session => session.sessionKey));
  const now = Date.now();
  const handoverSessions = sipSessions.value
    .filter(
      session =>
        !liveKeys.has(session.sessionKey) &&
        inboxIds.has(String(session.inboxId))
    )
    .map(session => ({
      ...session,
      handoverUntil: session.handoverUntil || now + HANDOVER_GRACE_MS,
    }))
    .filter(session => session.handoverUntil > now);
  sipSessions.value = [...liveSessions, ...handoverSessions];

  clearHandoverTimer();
  if (handoverSessions.length) {
    const expiresAt = Math.min(
      ...handoverSessions.map(session => session.handoverUntil)
    );
    handoverTimer = setTimeout(syncSessions, expiresAt - now);
  }
};
const sessionStatus = session => {
  if (!session) return isBootstrapping.value ? 'connecting' : 'disconnected';
  if (session.handoverUntil) return 'connecting';
  if (connectingKeys.value.has(session.sessionKey)) return 'connecting';
  // Another tab of this browser owns the phone and mirrors its registration.
  if (session.mirrored && session.registered === true) return 'ownerTab';
  if (session.registered === true) return 'ready';
  if (session.reason === STANDBY_REASON) return 'standby';
  if (
    session.callingSupported === false ||
    /error|fail|timeout|auth|credential|password/i.test(session.reason || '')
  ) {
    return 'error';
  }
  return 'disconnected';
};
const lineStatusLabel = value => {
  switch (value) {
    case 'ready':
      return 'Активен';
    case 'ownerTab':
    case 'standby':
      return 'В другой вкладке';
    case 'connecting':
      return 'Подключение...';
    case 'error':
      return 'Ошибка';
    default:
      return 'Отключён';
  }
};
const telegramSoftphone = ref({
  configured: false,
  connected: false,
  on_line: false,
  username: '',
  sip_lines: [],
});
const isTelegramSoftphoneBusy = ref(false);
const telegramLoadError = ref(false);
const telegramStatusLoading = ref(false);
let telegramRequestId = 0;
let telegramActionId = 0;
const telegramLineStatus = computed(() => {
  const state = telegramSoftphone.value;
  if (telegramLoadError.value) return 'error';
  if (!state.connected || !state.on_line) return 'disconnected';
  if ((state.sip_lines || []).some(line => line.error)) return 'error';
  if ((state.sip_lines || []).some(line => line.registered === true))
    return 'ready';
  return 'connecting';
});
const telegramLineStatusLabel = computed(() => {
  if (telegramLineStatus.value === 'error')
    return t('PHONE_WIDGET.TELEGRAM_ERROR');
  if (telegramLineStatus.value === 'connecting')
    return t('PHONE_WIDGET.TELEGRAM_REGISTERING');
  if (telegramLineStatus.value === 'ready')
    return t('PHONE_WIDGET.TELEGRAM_ONLINE');
  return telegramSoftphone.value.connected
    ? t('PHONE_WIDGET.TELEGRAM_OFFLINE')
    : t('PHONE_WIDGET.TELEGRAM_NOT_CONNECTED');
});
const allPhoneLines = computed(() => {
  const sipLines = availableVoiceInboxes.value.map(inbox => {
    const session = bestSessionForInbox(inbox.id);
    const lineStatus = sessionStatus(session);
    const phoneNumber = inbox.phone_number || inbox.phoneNumber || '';
    return {
      id: inbox.id,
      inbox,
      name: inbox.name || `Line ${inbox.id}`,
      phoneNumber,
      provider: inbox.provider,
      providerLabel: phoneLineProviderLabel(inbox),
      isWhatsapp: false,
      session,
      status: lineStatus,
      statusColor: phoneWidgetStatusColor(lineStatus),
      statusLabel: lineStatusLabel(lineStatus),
      canReconnect: ACTIONABLE_STATUSES.includes(lineStatus),
      movesHere:
        ACTIONABLE_STATUSES.includes(lineStatus) && session?.mirrored === true,
    };
  });

  const whatsappLines = whatsappVoiceInboxes.value.map(inbox => {
    const phoneNumber =
      inbox.phone_number ||
      inbox.phoneNumber ||
      inbox.provider_config?.phone_number ||
      '';
    return {
      id: inbox.id,
      inbox,
      name: inbox.name || 'WhatsApp',
      phoneNumber,
      provider: 'whatsapp_cloud',
      providerLabel: 'WhatsApp',
      isWhatsapp: true,
      session: null,
      status: 'ready',
      statusColor: phoneWidgetStatusColor('ready'),
      statusLabel: lineStatusLabel('ready'),
      canReconnect: false,
      movesHere: false,
    };
  });

  const telegramLines = telegramVoiceInboxes.value.map(inbox => {
    const connected = inbox.connection_state === 'connected';
    const lineStatus = connected ? 'ready' : 'disconnected';
    return {
      id: inbox.id,
      inbox,
      name: inbox.name,
      phoneNumber: inbox.phone_number,
      provider: 'telegram_personal',
      providerLabel: 'Telegram',
      isTelegram: true,
      status: lineStatus,
      statusColor: phoneWidgetStatusColor(lineStatus),
      statusLabel: connected
        ? t('SIDEBAR.SIP_TELEPHONY.STATUS.READY')
        : t('SIDEBAR.SIP_TELEPHONY.STATUS.DISCONNECTED'),
      canReconnect: false,
    };
  });
  return [...sipLines, ...whatsappLines, ...telegramLines];
});
const linesStatusById = computed(() =>
  Object.fromEntries(
    allPhoneLines.value.map(line => [String(line.id), line.status])
  )
);
const selectedLineLabel = 'Выбрана для звонка';
const isLinesListOpen = ref(false);
const activePhoneLine = computed(
  () =>
    allPhoneLines.value.find(
      line => String(line.id) === String(selectedInboxId.value)
    ) ||
    allPhoneLines.value[0] ||
    null
);

const status = computed(() => {
  if (selectedInbox.value?.channel_type === INBOX_TYPES.TELEGRAM_PERSONAL) {
    return selectedInbox.value.connection_state === 'connected'
      ? 'ready'
      : 'disconnected';
  }
  if (
    !availableVoiceInboxes.value.length &&
    (hasWhatsappCallingInbox.value || hasWhatsappCall.value)
  ) {
    return 'ready';
  }
  if (
    !availableVoiceInboxes.value.length &&
    isTelegramCallsBotEnabled.value &&
    telegramSoftphone.value.configured
  ) {
    return telegramLineStatus.value;
  }
  return sessionStatus(selectedSession.value);
});
// Literal keys keep every status label visible to the i18n tooling.
const statusText = value => {
  switch (value) {
    case 'ready':
      return t('SIDEBAR.SIP_TELEPHONY.STATUS.READY');
    case 'ownerTab':
      return t('SIDEBAR.SIP_TELEPHONY.STATUS.READY_IN_OWNER_TAB');
    case 'connecting':
      return t('SIDEBAR.SIP_TELEPHONY.STATUS.CONNECTING');
    case 'standby':
      return t('SIDEBAR.SIP_TELEPHONY.STATUS.ACTIVE_IN_ANOTHER_TAB');
    case 'error':
      return t('SIDEBAR.SIP_TELEPHONY.STATUS.ERROR');
    default:
      return t('SIDEBAR.SIP_TELEPHONY.STATUS.DISCONNECTED');
  }
};
const statusLabel = computed(() =>
  hasCall.value && status.value === 'ready'
    ? t('PHONE_WIDGET.IN_CALL')
    : statusText(status.value)
);
const employeeName = computed(
  () =>
    currentUser.value?.name?.trim() ||
    currentUser.value?.available_name?.trim() ||
    t('PHONE_WIDGET.EMPLOYEE')
);
const employeeStatusLabel = computed(
  () => `${employeeName.value} · ${statusLabel.value}`
);
const connectionLabel = computed(() => {
  if (status.value === 'ready') return t('PHONE_WIDGET.ACTIVE');
  return statusLabel.value;
});
const actionableSessions = computed(() =>
  sipSessions.value.filter(session =>
    ACTIONABLE_STATUSES.includes(sessionStatus(session))
  )
);
const canUseConnectionAction = computed(
  () =>
    ACTIONABLE_STATUSES.includes(status.value) ||
    actionableSessions.value.length > 0
);
// A mirrored line is registered by another tab: the action moves the phone
// here instead of refreshing a connection this tab does not hold.
const movesPhoneHere = computed(
  () =>
    canUseConnectionAction.value &&
    (selectedSession.value?.mirrored === true ||
      (actionableSessions.value.length > 0 &&
        actionableSessions.value.every(session => session?.mirrored === true)))
);
const connectionActionIcon = computed(() =>
  movesPhoneHere.value ? 'i-lucide-monitor-down' : 'i-lucide-refresh-cw'
);
const connectionActionLabel = computed(() => {
  if (movesPhoneHere.value) return t('PHONE_WIDGET.MOVE_HERE');
  if (canUseConnectionAction.value) return t('PHONE_WIDGET.REFRESH_CONNECTION');
  return connectionLabel.value;
});
const statusColor = computed(() => phoneWidgetStatusColor(status.value));
// Incoming calls the employee has not seen yet: each new one shows the phone
// again even if it was hidden during an earlier call. Calls a colleague took
// do not count.
const incomingCallKeys = computed(() => [
  ...ownIncomingCalls.value
    .filter(call => call?.callDirection !== 'outbound' && call?.callSid)
    .map(call => String(call.callSid)),
  ...whatsappIncomingCalls.value
    .map(call => String(call?.callId || call?.id || ''))
    .filter(Boolean),
]);

const bootstrap = async () => {
  if (!voiceInboxes.value.length || hasBootstrapped.value) return;
  hasBootstrapped.value = true;
  isBootstrapping.value = true;
  try {
    await WebphoneClient.bootstrapIncomingSupport();
  } catch {
    // Existing sessions remain visible and retryable if registration fails.
  } finally {
    isBootstrapping.value = false;
    syncSessions();
  }
};
const reconnect = async session => {
  if (!session || !ACTIONABLE_STATUSES.includes(sessionStatus(session))) return;
  connectingKeys.value = new Set([...connectingKeys.value, session.sessionKey]);
  try {
    // An explicit connect means "use the phone in this tab": a tab that only
    // mirrors the owner takes the phone over (the owner refuses mid-call), and
    // the line is taken from the employee's other tab or computer at once.
    const result = await WebphoneClient.initializeDevice(session.inboxId, {
      native: true,
      provider: session.provider,
      sipProfileId: session.sipProfileId,
      sessionKey: session.sessionKey,
      claimOwnership: true,
      takeover: true,
    });
    if (result?.takeoverRefused === WEBPHONE_TAKEOVER_REFUSED_CALL) {
      useAlert(t('PHONE_WIDGET.LINE_BUSY_ELSEWHERE'));
    }
  } catch (error) {
    // The session status is still displayed and can be retried.
    if (error?.reason === OWNER_TAB_BUSY_REASON) {
      useAlert(t('PHONE_WIDGET.OWNER_TAB_BUSY'));
    }
  } finally {
    connectingKeys.value = new Set(
      [...connectingKeys.value].filter(key => key !== session.sessionKey)
    );
    syncSessions();
  }
};
const reconnectAllLines = async () => {
  const targets = actionableSessions.value.length
    ? actionableSessions.value
    : [selectedSession.value].filter(Boolean);
  await Promise.all(targets.map(session => reconnect(session)));
};
const selectLine = inboxId => {
  if (inboxId === null || inboxId === undefined || inboxId === 'telegram')
    return;
  selectedInboxId.value = inboxId;
  phoneWidgetStore.setSelectedInboxId(inboxId);
  isLinesListOpen.value = false;
};
const appendKey = key => {
  phone.value += key;
};
const appendPlus = () => {
  if (!phone.value.startsWith('+')) phone.value = `+${phone.value}`;
};
const removeLastKey = () => {
  phone.value = phone.value.slice(0, -1);
};
// A pasted contact line ("8 (701) 123-45-67, Айгерим", several lines, ...)
// becomes the exact E.164 number that will be dialled; anything without a
// complete number is pasted as usual so it can be edited.
const pasteNumber = event => {
  // The design-system input also forwards this listener to its wrapper.
  if (event.defaultPrevented) return;
  const number = normalizeDialNumber(event.clipboardData?.getData('text'));
  if (!number) return;

  event.preventDefault();
  phone.value = number;
};
const dialOnEnter = () => {
  if (isNativeLine.value) return;
  if (canDial.value && selectedInbox.value) callButton.value?.onClick();
};

watch(
  voiceInboxes,
  () => {
    syncSessions();
    bootstrap();
  },
  { immediate: true }
);
watch(
  [availableVoiceInboxes, whatsappVoiceInboxes, telegramVoiceInboxes],
  () => {
    const candidates = allCallableInboxes.value;
    if (
      !allCallableInboxes.value.some(
        inbox => String(inbox.id) === String(selectedInboxId.value)
      )
    ) {
      const storedId = phoneWidgetStore.selectedInboxId;
      const storedMatch = allCallableInboxes.value.find(
        inbox => String(inbox.id) === String(storedId)
      );
      selectedInboxId.value = storedMatch?.id || candidates[0]?.id || null;
    }
  },
  { immediate: true }
);
watch(selectedInboxId, nextId => {
  if (nextId !== null && nextId !== undefined) {
    phoneWidgetStore.setSelectedInboxId(nextId);
  }
});
watch(accountId, () => {
  hasBrowserLine.value = availableVoiceInboxes.value.length > 0;
  hasBootstrapped.value = false;
  bootstrap();
});
const hasAnyPhoneLine = computed(
  () =>
    hasBrowserLine.value ||
    hasWhatsappCallingInbox.value ||
    telegramVoiceInboxes.value.length > 0 ||
    hasWhatsappCall.value ||
    (isTelegramCallsBotEnabled.value && telegramSoftphone.value.configured)
);
// The sidebar phone button shows the same line state as this header.
watch(
  [hasAnyPhoneLine, status, linesStatusById],
  ([available, value, linesMap]) => {
    phoneWidgetStore.publishSipState({
      available,
      status: value,
      linesStatusById: linesMap,
    });
  },
  { immediate: true }
);
watch(hasCallActivity, active => {
  if (!active) phoneWidgetStore.setCallDismissed(false);
});
watch(incomingCallKeys, (keys, previousKeys = []) => {
  if (keys.some(key => !previousKeys.includes(key))) {
    phoneWidgetStore.setCallDismissed(false);
    if (mobileDocked.value) {
      mobileOpen.value = true;
    }
  }
});
watch(hasOwnCall, (active, previousActive) => {
  if (active && !previousActive && mobileDocked.value) {
    mobileOpen.value = true;
  }
});
// The phone grows and shrinks between the dialer, the keypad and call cards;
// keep a moved phone inside the window (ResizeObserver covers the rest).
watch(
  [
    hasOwnCall,
    isExpanded,
    () => (callsStore.incomingCalls || []).length,
    () => allPhoneLines.value.length,
  ],
  scheduleClamp
);
const channelCapacity = ref(null);
const fetchChannelCapacity = async () => {
  if (!accountId.value || !selectedInboxId.value || !window.axios?.get) {
    channelCapacity.value = null;
    return;
  }
  const inbox = selectedInbox.value;
  if (
    inbox?.channel_type !== INBOX_TYPES.VOICE ||
    (inbox?.provider && inbox.provider !== 'wazo')
  ) {
    channelCapacity.value = null;
    return;
  }
  try {
    const response = await window.axios.get(
      `/api/v1/accounts/${accountId.value}/telephony/webphone/channel_capacity`,
      { params: { inbox_id: selectedInboxId.value } }
    );
    channelCapacity.value = response?.data?.payload?.capacity || null;
  } catch {
    channelCapacity.value = null;
  }
};
const channelCapacityLabel = computed(() => {
  const cap = channelCapacity.value;
  if (!cap) return '';
  const active = cap.active_channels ?? 0;
  const max = cap.effective_max_channels;
  const peak = cap.peak_today ?? active;
  return max
    ? `Линии: ${active} / ${max} · Пик сегодня: ${peak}`
    : `Активных линий: ${active} · Пик сегодня: ${peak}`;
});

watch([selectedInboxId, hasCall], () => {
  fetchChannelCapacity();
});

const fetchTelegramSoftphone = async () => {
  if (!accountId.value || !isTelegramCallsBotEnabled.value) return;
  telegramRequestId += 1;
  const requestId = telegramRequestId;
  telegramStatusLoading.value = true;
  try {
    const payload = await TelegramSoftphoneAPI.getStatus();
    if (
      requestId === telegramRequestId &&
      payload &&
      typeof payload === 'object'
    ) {
      telegramSoftphone.value = payload;
      telegramLoadError.value = false;
    }
  } catch {
    if (requestId === telegramRequestId) telegramLoadError.value = true;
  } finally {
    if (requestId === telegramRequestId) telegramStatusLoading.value = false;
  }
};
const handleTelegramSoftphoneAction = async () => {
  if (!isTelegramCallsBotEnabled.value || isTelegramSoftphoneBusy.value) return;
  isTelegramSoftphoneBusy.value = true;
  telegramActionId += 1;
  const actionId = telegramActionId;
  const actionAccountId = accountId.value;
  const isCurrentAction = () =>
    isTelegramCallsBotEnabled.value &&
    actionId === telegramActionId &&
    actionAccountId === accountId.value;
  try {
    if (!telegramSoftphone.value.connected) {
      const payload = await TelegramSoftphoneAPI.issueLinkToken();
      if (!isCurrentAction()) return;
      if (payload?.deep_link && typeof window !== 'undefined') {
        window.open(payload.deep_link, '_blank', 'noopener,noreferrer');
      }
    } else {
      const nextOnline = !telegramSoftphone.value.on_line;
      const payload = await TelegramSoftphoneAPI.setOnLine(nextOnline);
      if (!isCurrentAction()) return;
      telegramSoftphone.value = { ...telegramSoftphone.value, ...payload };
      if (!nextOnline) {
        WebphoneClient.bootstrapIncomingSupport?.().catch?.(() => null);
      }
    }
  } catch {
    if (isCurrentAction())
      useAlert(t('PROFILE_SETTINGS.FORM.TELEGRAM_SOFTPHONE.ERROR_GENERIC'));
  } finally {
    if (isCurrentAction()) isTelegramSoftphoneBusy.value = false;
  }
};
let telegramStatusTimer;
const restartTelegramPolling = () => {
  window.clearInterval(telegramStatusTimer);
  telegramStatusTimer = undefined;
  if (!accountId.value || !isTelegramCallsBotEnabled.value) return;
  fetchTelegramSoftphone();
  telegramStatusTimer = window.setInterval(fetchTelegramSoftphone, 10_000);
};
watch([accountId, isTelegramCallsBotEnabled], () => {
  telegramRequestId += 1;
  telegramActionId += 1;
  isTelegramSoftphoneBusy.value = false;
  telegramSoftphone.value = {
    configured: false,
    connected: false,
    on_line: false,
    sip_lines: [],
  };
  telegramLoadError.value = false;
  restartTelegramPolling();
});

onMounted(() => {
  WebphoneClient.addEventListener('call:sessions-changed', syncSessions);
  syncSessions();
  fetchChannelCapacity();
  restartTelegramPolling();
});
onUnmounted(() => {
  WebphoneClient.removeEventListener('call:sessions-changed', syncSessions);
  window.clearInterval(telegramStatusTimer);
  telegramRequestId += 1;
  telegramActionId += 1;
  clearHandoverTimer();
  phoneWidgetStore.publishSipState({ available: false });
});
</script>

<template>
  <div
    v-if="hasAnyPhoneLine"
    v-show="
      isVisible &&
      (availableVoiceInboxes.length > 0 ||
        hasWhatsappCallingInbox ||
        telegramVoiceInboxes.length > 0 ||
        hasCall ||
        hasOwnCall ||
        (isTelegramCallsBotEnabled && telegramSoftphone.configured))
    "
    ref="widgetRef"
    class="fixed z-40 max-w-[calc(100vw-2rem)]"
    :class="
      mobileDocked
        ? 'ltr:right-[calc(1rem+env(safe-area-inset-right,0px))] rtl:left-[calc(1rem+env(safe-area-inset-left,0px))] bottom-4'
        : ['w-[336px]', !position && 'ltr:right-4 rtl:left-4 top-16']
    "
    :style="mobileDocked ? mobileWidgetStyle : positionStyle"
    :data-state="callState"
    data-testid="phone-widget"
  >
    <button
      v-if="mobileDocked && !mobileOpen"
      type="button"
      class="flex items-center gap-2 rounded-full border bg-n-solid-2 px-4 py-2 text-sm font-medium text-n-slate-12 shadow-xl"
      :class="
        hasOwnCall
          ? 'border-n-teal-9 ring-2 ring-n-teal-9/30'
          : 'border-n-strong'
      "
      :aria-label="t('PHONE_WIDGET.EXPAND')"
      :aria-expanded="false"
      data-testid="phone-widget-mobile-pill"
      @click="mobileOpen = true"
    >
      <span
        class="size-2 shrink-0 rounded-full"
        :class="[
          statusColor,
          (callState === 'incoming' || callState === 'active') &&
            'animate-pulse',
        ]"
        data-testid="phone-widget-mobile-status-dot"
        aria-hidden="true"
      />
      <i class="i-lucide-phone" aria-hidden="true" />
      {{ t('PHONE_WIDGET.TITLE') }}
    </button>
    <section
      :style="{ display: mobileDocked && !mobileOpen ? 'none' : 'flex' }"
      class="flex flex-col overflow-hidden rounded-xl border border-n-strong bg-n-solid-2 text-n-slate-12 shadow-xl"
      :class="
        mobileDocked
          ? 'w-[calc(100vw-2rem-env(safe-area-inset-left,0px)-env(safe-area-inset-right,0px))] max-w-[358px] max-h-[min(72dvh,540px)]'
          : position
            ? 'max-h-[calc(100vh-1rem)]'
            : 'max-h-[calc(100vh-5rem)]'
      "
      :aria-label="t('PHONE_WIDGET.TITLE')"
      data-testid="phone-widget-panel"
    >
      <header
        class="flex shrink-0 touch-none select-none items-center gap-1.5 border-b border-n-weak"
        :class="
          mobileDocked
            ? 'px-3 py-2.5'
            : ['px-4 py-3', isDragging ? 'cursor-grabbing' : 'cursor-grab']
        "
        data-testid="phone-widget-drag-handle"
        @pointerdown="!mobileDocked && startDrag($event)"
      >
        <div
          class="flex min-w-0 flex-1 items-center gap-1.5"
          role="status"
          :aria-label="employeeStatusLabel"
          :title="employeeStatusLabel"
          data-testid="phone-widget-employee"
        >
          <!-- An invisible ring around the dot enlarges the hover area, so the
               status title shows when the pointer is near the dot. -->
          <span
            class="relative size-2 shrink-0 rounded-full before:absolute before:-inset-1.5"
            :class="statusColor"
            :title="employeeStatusLabel"
            data-testid="phone-widget-status-dot"
            aria-hidden="true"
          />
          <span class="min-w-0 truncate text-sm font-medium">
            {{ employeeName }}
          </span>
        </div>
        <!-- On/off buttons: the "off" state (muted microphone, silent
             ringtone) is a filled red pressed button with its own label,
             never only another icon. -->
        <Button
          type="button"
          :variant="microphoneMuted ? 'solid' : 'ghost'"
          :color="microphoneMuted ? 'ruby' : 'slate'"
          size="sm"
          class="shrink-0"
          :icon="microphoneMuted ? 'i-lucide-mic-off' : 'i-lucide-mic'"
          :disabled="!microphoneAvailable"
          :aria-label="microphoneLabel"
          :title="microphoneLabel"
          :aria-pressed="microphoneMuted"
          data-testid="phone-widget-microphone"
          @click="toggleMicrophone"
        />
        <Button
          type="button"
          :variant="ringtoneEnabled ? 'ghost' : 'solid'"
          :color="ringtoneEnabled ? 'slate' : 'ruby'"
          size="sm"
          class="shrink-0"
          :icon="ringtoneEnabled ? 'i-lucide-bell' : 'i-lucide-bell-off'"
          :aria-label="ringtoneLabel"
          :title="ringtoneLabel"
          :aria-pressed="!ringtoneEnabled"
          data-testid="phone-widget-ringtone"
          @click="toggleRingtone"
        />
        <Button
          type="button"
          variant="ghost"
          :color="canUseConnectionAction ? 'teal' : 'slate'"
          size="sm"
          :icon="connectionActionIcon"
          class="shrink-0"
          :disabled="!canUseConnectionAction"
          :aria-label="connectionActionLabel"
          :title="connectionActionLabel"
          data-testid="phone-widget-reconnect"
          @click="reconnectAllLines"
        />
        <!-- Shows/hides the keypad (a disclosure, hence aria-expanded); an
             open keypad is a filled button. -->
        <Button
          v-if="!hasOwnCall"
          type="button"
          :variant="isExpanded ? 'solid' : 'ghost'"
          :color="isExpanded ? 'blue' : 'slate'"
          size="sm"
          class="shrink-0"
          icon="i-fluent-dialpad-20-regular"
          :aria-expanded="isExpanded"
          :aria-label="
            isExpanded ? t('PHONE_WIDGET.MINIMIZE') : t('PHONE_WIDGET.EXPAND')
          "
          :title="
            isExpanded ? t('PHONE_WIDGET.MINIMIZE') : t('PHONE_WIDGET.EXPAND')
          "
          data-testid="phone-widget-expand"
          @click="isExpanded = !isExpanded"
        />
        <Button
          type="button"
          variant="ghost"
          color="slate"
          size="sm"
          icon="i-lucide-x"
          class="shrink-0"
          :aria-label="
            mobileDocked ? t('PHONE_WIDGET.MINIMIZE') : t('PHONE_WIDGET.HIDE')
          "
          :title="
            mobileDocked ? t('PHONE_WIDGET.MINIMIZE') : t('PHONE_WIDGET.HIDE')
          "
          data-testid="phone-widget-hide"
          @click="mobileDocked ? (mobileOpen = false) : hide()"
        />
      </header>

      <div class="min-h-0 overflow-y-auto">
        <!-- Incoming, outgoing and connected calls: answer, decline, hang up
             and open the conversation right here. -->
        <!-- Always mounted: its call session listens for SIP INVITEs even
             while the phone is hidden; a hidden phone stays silent. -->
        <WhatsappCallWidget
          v-if="hasWhatsappCall"
          embedded
          :silent="!isVisible"
        />
        <FloatingCallWidget embedded :silent="!isVisible" />
        <div
          v-show="!hasOwnCall"
          class="px-4 py-3"
          data-testid="phone-widget-dialer"
        >
          <Button
            v-if="canRequestCallNotifications"
            type="button"
            variant="faded"
            color="slate"
            size="sm"
            icon="i-lucide-bell-ring"
            class="mb-2 w-full"
            :label="t('PHONE_WIDGET.ENABLE_CALL_NOTIFICATIONS')"
            data-testid="phone-widget-enable-notifications"
            @click="requestCallNotifications"
          />
          <div v-if="availableVoiceInboxes.length > 1" class="sr-only">
            <Select
              id="phone-widget-inbox"
              v-model="selectedInboxId"
              class="w-full"
              :aria-label="t('PHONE_WIDGET.LINE')"
              data-testid="phone-widget-inbox"
            >
              <option
                v-for="inbox in availableVoiceInboxes"
                :key="inbox.id"
                :value="inbox.id"
              >
                {{ inbox.name }}
              </option>
            </Select>
          </div>
          <div v-if="allPhoneLines.length >= 1" class="mb-2">
            <button
              type="button"
              class="flex w-full items-center justify-between gap-1.5 rounded-md border border-n-weak bg-n-alpha-1 px-2.5 py-1.5 text-left transition-colors hover:bg-n-alpha-2"
              :aria-expanded="String(isLinesListOpen)"
              data-testid="phone-widget-lines-toggle"
              @click="isLinesListOpen = !isLinesListOpen"
            >
              <span
                v-if="activePhoneLine"
                class="flex min-w-0 flex-1 items-center gap-1.5 overflow-hidden"
              >
                <span
                  class="size-2 shrink-0 rounded-full"
                  :class="[
                    activePhoneLine.statusColor,
                    {
                      'animate-pulse': activePhoneLine.status === 'connecting',
                    },
                  ]"
                  :title="activePhoneLine.statusLabel"
                />
                <i
                  class="shrink-0 text-xs"
                  :class="
                    activePhoneLine.isTelegram
                      ? 'i-ri-telegram-fill text-n-blue-11'
                      : activePhoneLine.isWhatsapp
                        ? 'i-ri-whatsapp-fill text-n-teal-9'
                        : 'i-ri-phone-fill text-n-slate-11'
                  "
                  aria-hidden="true"
                />
                <span
                  class="min-w-0 flex-1 truncate text-xs font-medium text-n-slate-12"
                >
                  {{ activePhoneLine.name }}
                </span>
                <span
                  v-if="activePhoneLine.providerLabel"
                  class="max-w-[5.5rem] truncate rounded bg-n-alpha-2 px-1.5 py-0.5 text-[10px] leading-none font-medium text-n-slate-11"
                >
                  {{ activePhoneLine.providerLabel }}
                </span>
              </span>
              <span class="flex shrink-0 items-center gap-1 text-n-slate-11">
                <span
                  v-if="allPhoneLines.length > 1"
                  class="rounded-full bg-n-alpha-2 px-1.5 py-0.5 text-[10px] leading-none font-medium"
                >
                  {{ allPhoneLines.length }}
                </span>
                <i
                  class="text-xs transition-transform"
                  :class="
                    isLinesListOpen
                      ? 'i-lucide-chevron-up'
                      : 'i-lucide-chevron-down'
                  "
                  aria-hidden="true"
                />
              </span>
            </button>
            <div
              v-show="isLinesListOpen"
              class="mt-1 flex max-h-28 flex-col gap-1 overflow-y-auto"
              data-testid="phone-widget-lines-list"
            >
              <div
                v-for="line in allPhoneLines"
                :key="line.id"
                role="button"
                tabindex="0"
                class="flex items-center justify-between gap-1.5 rounded-md border px-2 py-1 text-left transition-colors cursor-pointer"
                :class="[
                  String(selectedInboxId) === String(line.id)
                    ? 'border-n-teal-9 bg-n-teal-2'
                    : 'border-n-weak bg-n-alpha-1 hover:bg-n-alpha-2',
                ]"
                :aria-pressed="String(selectedInboxId) === String(line.id)"
                :data-line-id="String(line.id)"
                :data-line-status="line.status"
                :data-selected="
                  String(String(selectedInboxId) === String(line.id))
                "
                data-testid="phone-widget-line-item"
                @click="selectLine(line.id)"
                @keydown.enter.prevent="selectLine(line.id)"
                @keydown.space.prevent="selectLine(line.id)"
              >
                <div
                  class="flex min-w-0 flex-1 items-center gap-1.5 overflow-hidden"
                >
                  <span
                    class="size-2 shrink-0 rounded-full"
                    :class="[
                      line.statusColor,
                      { 'animate-pulse': line.status === 'connecting' },
                    ]"
                    :title="line.statusLabel"
                    data-testid="phone-widget-line-status-dot"
                  />
                  <i
                    class="shrink-0 text-xs"
                    :class="
                      line.isTelegram
                        ? 'i-ri-telegram-fill text-n-blue-11'
                        : line.isWhatsapp
                          ? 'i-ri-whatsapp-fill text-n-teal-9'
                          : 'i-ri-phone-fill text-n-slate-11'
                    "
                    aria-hidden="true"
                  />
                  <span
                    class="min-w-0 flex-1 truncate text-xs font-medium text-n-slate-12"
                    :title="
                      line.phoneNumber &&
                      !String(line.name || '').includes(line.phoneNumber)
                        ? `${line.name} (${line.phoneNumber})`
                        : line.name
                    "
                    data-testid="phone-widget-line-name"
                  >
                    {{ line.name }}
                  </span>
                  <span class="sr-only" data-testid="phone-widget-line-status">
                    {{ line.statusLabel }}
                  </span>
                </div>
                <div class="flex shrink-0 items-center gap-1">
                  <span
                    v-if="line.providerLabel"
                    class="max-w-[5.5rem] truncate rounded bg-n-alpha-2 px-1.5 py-0.5 text-[10px] leading-none font-medium text-n-slate-11"
                    :title="line.providerLabel"
                    data-testid="phone-widget-line-provider"
                  >
                    {{ line.providerLabel }}
                  </span>
                  <span
                    v-if="String(selectedInboxId) === String(line.id)"
                    class="inline-flex size-4 shrink-0 items-center justify-center rounded-full bg-n-teal-9/15 text-n-teal-11"
                    :title="selectedLineLabel"
                    data-testid="phone-widget-line-selected-badge"
                  >
                    <i class="i-lucide-check text-[10px]" aria-hidden="true" />
                    <span class="sr-only">{{ selectedLineLabel }}</span>
                  </span>
                  <button
                    v-if="line.canReconnect"
                    type="button"
                    class="inline-flex size-5 shrink-0 items-center justify-center rounded bg-n-alpha-2 text-n-teal-11 hover:bg-n-teal-3 transition-colors"
                    :title="
                      line.movesHere
                        ? t('PHONE_WIDGET.MOVE_HERE')
                        : t('PHONE_WIDGET.REFRESH_CONNECTION')
                    "
                    :aria-label="
                      line.movesHere
                        ? t('PHONE_WIDGET.MOVE_HERE')
                        : t('PHONE_WIDGET.REFRESH_CONNECTION')
                    "
                    data-testid="phone-widget-line-reconnect"
                    @click.stop="reconnect(line.session)"
                  >
                    <i
                      class="text-[11px]"
                      :class="
                        line.movesHere
                          ? 'i-lucide-monitor-down'
                          : 'i-lucide-refresh-cw'
                      "
                    />
                  </button>
                </div>
              </div>
            </div>
          </div>
          <div
            v-if="isTelegramCallsBotEnabled && telegramSoftphone.configured"
            class="mb-2 flex items-center justify-between gap-2 rounded-md border border-n-weak bg-n-alpha-1 px-2.5 py-1.5 text-xs"
            data-testid="phone-widget-telegram-softphone"
          >
            <div class="flex min-w-0 items-center gap-1.5">
              <i
                class="i-ri-telegram-fill shrink-0 text-sm text-n-blue-11"
                aria-hidden="true"
              />
              <span class="truncate font-medium text-n-slate-12">
                {{ t('PHONE_WIDGET.TELEGRAM_CALLS_LABEL') }}
              </span>
              <span
                class="shrink-0 rounded px-1.5 py-0.5 text-[10px] font-medium"
                :class="
                  telegramLineStatus === 'ready'
                    ? 'bg-n-teal-3 text-n-teal-11'
                    : 'bg-n-alpha-2 text-n-slate-11'
                "
                data-testid="phone-widget-telegram-status"
              >
                {{ telegramLineStatusLabel }}
              </span>
            </div>
            <div class="shrink-0">
              <Button
                type="button"
                size="sm"
                variant="ghost"
                color="slate"
                :disabled="isTelegramSoftphoneBusy || telegramStatusLoading"
                :is-loading="isTelegramSoftphoneBusy"
                data-testid="phone-widget-telegram-action"
                @click="handleTelegramSoftphoneAction"
              >
                {{
                  !telegramSoftphone.connected
                    ? t('PHONE_WIDGET.TELEGRAM_CONNECT')
                    : telegramSoftphone.on_line
                      ? t(
                          'PROFILE_SETTINGS.FORM.TELEGRAM_SOFTPHONE.GO_OFFLINE_BTN'
                        )
                      : t('PHONE_WIDGET.TELEGRAM_GO_ONLINE')
                }}
              </Button>
            </div>
          </div>
          <div
            v-if="channelCapacityLabel"
            class="mb-2 flex items-center justify-between rounded-md px-2.5 py-1 text-xs font-medium"
            :class="
              channelCapacity?.outbound_available === false
                ? 'bg-n-ruby-3 text-n-ruby-11'
                : 'bg-n-alpha-2 text-n-slate-11'
            "
            data-testid="phone-widget-channel-capacity"
          >
            <span class="truncate">{{ channelCapacityLabel }}</span>
          </div>
          <div v-if="isNativeLine" class="mb-2">
            <ComboBox
              v-model="targetId"
              :options="targetOptions"
              :local-loading="targetLoading"
              :disabled="hasCall || isInitiatingNativeCall"
              :placeholder="t('PHONE_WIDGET.NATIVE_CONTACT')"
              :search-placeholder="t('PHONE_WIDGET.NATIVE_CONTACT')"
              :aria-label="t('PHONE_WIDGET.NATIVE_CONTACT')"
              :empty-state="t('PHONE_WIDGET.NATIVE_NO_PEER')"
              use-api-results
              data-testid="phone-widget-native-target"
              @search="searchTargets"
            />
            <p
              class="mt-2 text-xs text-n-slate-11"
              role="status"
              data-testid="phone-widget-native-reason"
            >
              {{ targetReason }}
            </p>
          </div>
          <div class="flex items-center gap-2">
            <Button
              v-if="isNativeLine"
              type="button"
              variant="solid"
              color="teal"
              size="md"
              icon="i-ph-phone-bold"
              :label="t('PHONE_WIDGET.CALL')"
              :disabled="Boolean(targetReason) || isInitiatingNativeCall"
              :is-loading="isInitiatingNativeCall"
              :title="targetReason || t('PHONE_WIDGET.CALL')"
              data-testid="phone-widget-native-call"
              @click="initiateNativeCall"
            />
            <Input
              v-if="!isNativeLine"
              id="phone-widget-number"
              v-model="phone"
              type="tel"
              inputmode="tel"
              autocomplete="off"
              class="min-w-0 flex-1"
              :placeholder="t('PHONE_WIDGET.NUMBER_PLACEHOLDER')"
              :aria-label="t('PHONE_WIDGET.NUMBER_PLACEHOLDER')"
              @paste="pasteNumber"
              @enter="dialOnEnter"
            />
            <VoiceCallButton
              v-if="!isNativeLine && canDial && selectedInbox"
              ref="callButton"
              :phone="dialNumber"
              :inbox-id="selectedInbox.id"
              :disabled="hasCall"
              :tooltip-label="t('PHONE_WIDGET.CALL')"
              :aria-label="t('PHONE_WIDGET.CALL')"
              icon="i-ph-phone-bold"
              size="md"
              teal
              class="shrink-0 !rounded-full shadow-sm"
              @call-initiated="isExpanded = false"
            />
            <Button
              v-else-if="!isNativeLine"
              type="button"
              disabled
              variant="solid"
              color="slate"
              size="md"
              icon="i-ph-phone-bold"
              class="shrink-0 !rounded-full"
              :aria-label="t('PHONE_WIDGET.CALL')"
              :title="t('PHONE_WIDGET.CALL')"
            />
          </div>
          <div
            v-if="isExpanded"
            class="mt-4 border-t border-n-weak pt-4"
            data-testid="phone-widget-expanded"
          >
            <div class="grid grid-cols-3 gap-2">
              <Button
                v-for="key in dialKeys"
                :key="key"
                type="button"
                variant="outline"
                color="slate"
                size="lg"
                class="w-full"
                :aria-label="key"
                :data-testid="`phone-key-${key}`"
                @click="appendKey(key)"
              >
                <span class="text-lg font-medium">{{ key }}</span>
              </Button>
              <Button
                type="button"
                variant="outline"
                color="slate"
                size="lg"
                class="w-full !text-lg"
                label="+"
                :aria-label="t('PHONE_WIDGET.ADD_PLUS')"
                data-testid="phone-widget-plus"
                @click="appendPlus"
              />
              <Button
                type="button"
                variant="outline"
                color="slate"
                size="lg"
                class="w-full !text-lg"
                :label="String(0)"
                data-testid="phone-key-0"
                @click="appendKey('0')"
              />
              <Button
                type="button"
                variant="outline"
                color="slate"
                size="lg"
                class="w-full"
                icon="i-lucide-delete"
                :aria-label="t('PHONE_WIDGET.DELETE_DIGIT')"
                :title="t('PHONE_WIDGET.DELETE_DIGIT')"
                data-testid="phone-widget-delete"
                @click="removeLastKey"
              />
            </div>
          </div>
        </div>
      </div>
    </section>
  </div>
</template>

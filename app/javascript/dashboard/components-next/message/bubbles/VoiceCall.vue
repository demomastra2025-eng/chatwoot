<script setup>
import { computed, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import { useRoute, useRouter } from 'vue-router';
import { useMessageContext } from '../provider.js';
import {
  MESSAGE_TYPES,
  VOICE_CALL_DIRECTION,
  VOICE_CALL_STATUS,
} from '../constants';
import { useAlert } from 'dashboard/composables';
import { acceptWhatsappCallById } from 'dashboard/composables/useWhatsappCallSession';
import { messageTimestamp } from 'shared/helpers/timeHelper';
import { copyTextToClipboard } from 'shared/helpers/clipboard';
import VoiceAPI from 'dashboard/api/channel/voice/voiceAPIClient';

import Icon from 'dashboard/components-next/icon/Icon.vue';
import BaseBubble from 'next/message/bubbles/Base.vue';
import AudioChip from 'next/message/chips/Audio.vue';
import { formatToolTraceDetail } from 'dashboard/components-next/message/helpers/captainToolTrace';
import { guardCallTranscript } from 'dashboard/components-next/message/helpers/callTranscriptGuard';
import { useInChatSearch } from 'dashboard/composables/useInChatSearch';
import {
  hasSearchQueryMatch,
  splitTextBySearchQuery,
} from 'dashboard/helper/highlightSearchText';

const LABEL_MAP = {
  [VOICE_CALL_STATUS.IN_PROGRESS]: 'CONVERSATION.VOICE_CALL.CALL_IN_PROGRESS',
  [VOICE_CALL_STATUS.COMPLETED]: 'CONVERSATION.VOICE_CALL.CALL_ENDED',
};

const SUBTEXT_MAP = {
  [VOICE_CALL_STATUS.RINGING]: 'CONVERSATION.VOICE_CALL.NOT_ANSWERED_YET',
};

const ICON_MAP = {
  [VOICE_CALL_STATUS.MISSED]: 'i-ph-phone-x',
  [VOICE_CALL_STATUS.IN_PROGRESS]: 'i-ph-phone-call',
  [VOICE_CALL_STATUS.NO_ANSWER]: 'i-ph-phone-x',
  [VOICE_CALL_STATUS.FAILED]: 'i-ph-phone-x',
  [VOICE_CALL_STATUS.BUSY]: 'i-ph-phone-x',
  [VOICE_CALL_STATUS.REJECTED]: 'i-ph-phone-x',
  [VOICE_CALL_STATUS.CANCELLED]: 'i-ph-phone-x',
};

const BG_COLOR_MAP = {
  [VOICE_CALL_STATUS.IN_PROGRESS]: 'bg-n-teal-9',
  [VOICE_CALL_STATUS.RINGING]: 'bg-n-teal-9 animate-pulse',
  [VOICE_CALL_STATUS.COMPLETED]: 'bg-n-slate-11',
  [VOICE_CALL_STATUS.MISSED]: 'bg-n-ruby-9',
  [VOICE_CALL_STATUS.NO_ANSWER]: 'bg-n-ruby-9',
  [VOICE_CALL_STATUS.FAILED]: 'bg-n-ruby-9',
  [VOICE_CALL_STATUS.BUSY]: 'bg-n-ruby-9',
  [VOICE_CALL_STATUS.REJECTED]: 'bg-n-ruby-9',
  [VOICE_CALL_STATUS.CANCELLED]: 'bg-n-ruby-9',
};

const TERMINAL_RECORDING_STATUSES = [
  VOICE_CALL_STATUS.COMPLETED,
  VOICE_CALL_STATUS.FAILED,
  'cancelled',
];

const UNANSWERED_STATUSES = [
  VOICE_CALL_STATUS.MISSED,
  VOICE_CALL_STATUS.NO_ANSWER,
];

const route = useRoute();
const router = useRouter();
const { t } = useI18n();
const { id, contentAttributes, messageType, createdAt } = useMessageContext();

// NOTE: contentAttributes.data keys are camelCase because MessageList.vue
// applies useCamelCase(messages, { deep: true }) before rendering.
const normalizeVoiceCallStatus = value => {
  const rawStatus = value?.toString();
  if (['created', 'queued', 'initiated'].includes(rawStatus)) {
    return VOICE_CALL_STATUS.RINGING;
  }
  if (rawStatus === 'in_progress') return VOICE_CALL_STATUS.IN_PROGRESS;
  if (rawStatus === 'no_answer') return VOICE_CALL_STATUS.NO_ANSWER;
  if (rawStatus === 'missed') return VOICE_CALL_STATUS.MISSED;
  return rawStatus;
};

const normalizeVoiceCallDirection = value => {
  const rawDirection = value?.toString()?.trim()?.toLowerCase();
  if (rawDirection === VOICE_CALL_DIRECTION.OUTBOUND) {
    return VOICE_CALL_DIRECTION.OUTBOUND;
  }
  if (rawDirection === VOICE_CALL_DIRECTION.INBOUND) {
    return VOICE_CALL_DIRECTION.INBOUND;
  }
  return '';
};

const parsedContentAttributes = computed(() => {
  const raw = contentAttributes.value;
  if (typeof raw === 'string') {
    try {
      const parsed = JSON.parse(raw);
      return parsed && typeof parsed === 'object' ? parsed : {};
    } catch {
      return {};
    }
  }
  return raw && typeof raw === 'object' ? raw : {};
});
const data = computed(() => parsedContentAttributes.value?.data);
const status = computed(() => normalizeVoiceCallStatus(data.value?.status));
const meta = computed(() => data.value?.meta || {});

const callDirection = computed(() =>
  normalizeVoiceCallDirection(
    data.value?.callDirection || data.value?.call_direction
  )
);
const isOutbound = computed(() => {
  if (callDirection.value) {
    return callDirection.value === VOICE_CALL_DIRECTION.OUTBOUND;
  }

  return messageType.value === MESSAGE_TYPES.OUTGOING;
});
const isUnanswered = computed(() => UNANSWERED_STATUSES.includes(status.value));
const isFailed = computed(() =>
  [
    VOICE_CALL_STATUS.MISSED,
    VOICE_CALL_STATUS.NO_ANSWER,
    VOICE_CALL_STATUS.FAILED,
    VOICE_CALL_STATUS.BUSY,
    VOICE_CALL_STATUS.REJECTED,
    VOICE_CALL_STATUS.CANCELLED,
  ].includes(status.value)
);

// Call source and metadata — all camelCase due to deep transform
const isWhatsappCall = computed(() => data.value?.callSource === 'whatsapp');
const isTelegramPersonalCall = computed(
  () => data.value?.callSource === 'telegram_personal'
);
const callId = computed(() => data.value?.callId);
const acceptedBy = computed(
  () => data.value?.acceptedBy || data.value?.accepted_by || {}
);
const operatorClaim = computed(
  () =>
    data.value?.operatorClaim ||
    data.value?.operator_claim ||
    meta.value?.operatorClaim ||
    meta.value?.operator_claim ||
    {}
);
const rawRecordingUrl = computed(
  () =>
    data.value?.recordingUrl ||
    data.value?.recording_url ||
    data.value?.recording?.recordingUrl ||
    data.value?.recording?.recording_url
);
const signedRecordingUrl = ref('');
const signedRecordingCallRef = ref('');
const accountId = computed(() => route.params?.accountId?.toString?.() || '');
const aiVoiceTranscriptRaw = computed(
  () => data.value?.aiVoice?.transcript ?? data.value?.ai_voice?.transcript
);
const recordingTranscription = computed(
  () => data.value?.recording?.transcription || {}
);
const transcript = computed(() => {
  const direct = data.value?.transcript || recordingTranscription.value?.text;
  return (
    direct ||
    (typeof aiVoiceTranscriptRaw.value === 'string'
      ? aiVoiceTranscriptRaw.value
      : '')
  );
});
const transcriptItems = computed(() => {
  const topLevel =
    data.value?.transcriptItems || data.value?.transcript_items || [];
  if (topLevel.length) return topLevel;
  const nested =
    recordingTranscription.value?.transcriptItems ||
    recordingTranscription.value?.transcript_items ||
    [];
  if (nested.length) return nested;
  if (Array.isArray(aiVoiceTranscriptRaw.value)) {
    return aiVoiceTranscriptRaw.value.map(item =>
      typeof item === 'string'
        ? { text: item }
        : {
            ...item,
            text: item?.text ?? item?.content ?? '',
          }
    );
  }
  return [];
});
const guardedTranscript = computed(() =>
  guardCallTranscript({
    transcript: transcript.value,
    transcriptItems: transcriptItems.value,
    summary:
      data.value?.transcriptSummary ||
      data.value?.transcript_summary ||
      recordingTranscription.value?.summary,
    topics:
      data.value?.transcriptTopics ||
      data.value?.transcript_topics ||
      recordingTranscription.value?.topics ||
      [],
    isOutbound: isOutbound.value,
    isAiVoice: Boolean(data.value?.aiVoice?.enabled),
    isCorrupted: Boolean(
      data.value?.transcriptCorrupted ||
        data.value?.transcript_corrupted ||
        recordingTranscription.value?.transcriptCorrupted ||
        recordingTranscription.value?.transcript_corrupted
    ),
  })
);
const dialogueTurns = computed(() => guardedTranscript.value.dialogueTurns);
const plainTranscript = computed(() => guardedTranscript.value.plainTranscript);
const isTranscriptCorrupted = computed(
  () => guardedTranscript.value.isCorrupted
);
const hasSpeechAnalysis = computed(
  () =>
    !isTranscriptCorrupted.value &&
    (Boolean(plainTranscript.value?.trim()) ||
      dialogueTurns.value.some(item => item.text?.trim())) &&
    (data.value?.transcriptOutcome || recordingTranscription.value?.outcome) !==
      'no_answer'
);
const transcriptSummary = computed(() =>
  hasSpeechAnalysis.value ? guardedTranscript.value.summary : ''
);
const CALL_QUALITY_KEYS = new Set([
  'GREETING_AND_CLINIC',
  'PATIENT_IDENTITY_AND_AGE',
  'NEED_DISCOVERY',
  'SERVICE_AND_DOCTOR_PRESENTATION',
  'PRICE_CLARITY',
  'PREPARATION_AND_ADDRESS',
  'CHOICE_WITHOUT_CHOICE_OFFER',
  'OBJECTION_HANDLING',
  'NEXT_STEP_FIXATION',
  'POLITE_CONFIDENT_TONE',
  'CLOSING_COURTESY',
]);

const transcriptTopics = computed(() =>
  hasSpeechAnalysis.value ? guardedTranscript.value.topics : []
);
const turnLabelKey = turn => {
  if (turn.speaker === 'ai') return 'CONVERSATION.VOICE_CALL.AI_AGENT';
  if (
    ['client', 'caller', 'customer', 'contact', 'user'].includes(turn.speaker)
  ) {
    return 'CONVERSATION.VOICE_CALL.CLIENT';
  }
  if (['operator', 'agent', 'employee', 'op'].includes(turn.speaker)) {
    return 'CONVERSATION.VOICE_CALL.OPERATOR';
  }
  return Number.isInteger(turn.channel) && [0, 1].includes(turn.channel)
    ? 'CONVERSATION.VOICE_CALL.CHANNEL'
    : 'CONVERSATION.VOICE_CALL.UNKNOWN_SPEAKER';
};
const turnLabelParams = turn => ({ channel: turn.channel + 1 });
const speakerName = turn => {
  const key = turnLabelKey(turn);
  if (key.endsWith('AI_AGENT')) return 'AI-агент';
  if (key.endsWith('OPERATOR')) return 'Сотрудник';
  if (key.endsWith('CLIENT')) return 'Клиент';
  return t(key, turnLabelParams(turn));
};
const aiVoice = computed(
  () => data.value?.aiVoice || data.value?.ai_voice || {}
);
const callRefs = computed(() =>
  [
    callId.value,
    data.value?.callSid,
    data.value?.callRef,
    data.value?.call_ref,
    data.value?.runtimeCallRef,
    data.value?.runtime_call_ref,
    data.value?.bridgeCallRef,
    data.value?.bridge_call_ref,
  ]
    .map(value => value?.toString?.().trim())
    .filter(Boolean)
);

const isSipuniRecordingUrl = url => {
  if (!url) return false;

  try {
    const parsed = new URL(
      url,
      typeof window === 'undefined'
        ? 'http://localhost'
        : window.location.origin
    );
    return (
      ['sipuni.com', 'www.sipuni.com'].includes(parsed.hostname) &&
      parsed.pathname === '/api/crm/record'
    );
  } catch {
    return false;
  }
};

const parsedRecordingUrl = url => {
  if (!url) return null;

  try {
    return new URL(
      url,
      typeof window === 'undefined'
        ? 'http://localhost'
        : window.location.origin
    );
  } catch {
    return null;
  }
};

const recordingProxyCallRefFromUrl = url => {
  const parsed = parsedRecordingUrl(url);
  const match = parsed?.pathname?.match(
    /\/telephony\/calls\/([^/]+)\/recording\/?$/
  );
  if (!match) return '';

  try {
    return decodeURIComponent(match[1]);
  } catch {
    return match[1];
  }
};

const isUnsignedRecordingProxyUrl = url => {
  const parsed = parsedRecordingUrl(url);
  if (!parsed) return false;

  return (
    recordingProxyCallRefFromUrl(url).startsWith('sipuni:') &&
    !parsed.searchParams.has('recording_token')
  );
};

const recordingProxyCallRef = computed(() => {
  const urlCallRef = recordingProxyCallRefFromUrl(rawRecordingUrl.value);
  if (urlCallRef) return urlCallRef;

  const candidates = [
    data.value?.callSid,
    data.value?.callRef,
    data.value?.runtimeCallRef,
    data.value?.bridgeCallRef,
    callId.value,
  ]
    .map(value => value?.toString?.().trim())
    .filter(Boolean);

  const prefixedRef = candidates.find(value => value.startsWith('sipuni:'));
  if (prefixedRef) return prefixedRef;

  const fallbackRef = candidates[0];
  if (!fallbackRef) return recordingProxyCallRefFromUrl(rawRecordingUrl.value);

  return data.value?.provider === 'sipuni'
    ? `sipuni:${fallbackRef}`
    : fallbackRef;
});

const isSignedRecordingProxyUrl = url => {
  const parsed = parsedRecordingUrl(url);
  if (!parsed) return false;

  return (
    Boolean(recordingProxyCallRefFromUrl(url)) &&
    parsed.searchParams.has('recording_token')
  );
};

const shouldResolveSignedSipuniRecordingUrl = computed(() => {
  if (!accountId.value || !recordingProxyCallRef.value) return false;

  if (isSignedRecordingProxyUrl(rawRecordingUrl.value)) {
    return true;
  }

  return (
    isSipuniRecordingUrl(rawRecordingUrl.value) ||
    isUnsignedRecordingProxyUrl(rawRecordingUrl.value)
  );
});

const recordingUrl = computed(() => {
  if (isSignedRecordingProxyUrl(rawRecordingUrl.value)) {
    return signedRecordingCallRef.value === recordingProxyCallRef.value &&
      signedRecordingUrl.value
      ? signedRecordingUrl.value
      : rawRecordingUrl.value;
  }
  if (
    !isSipuniRecordingUrl(rawRecordingUrl.value) &&
    !isUnsignedRecordingProxyUrl(rawRecordingUrl.value)
  ) {
    return rawRecordingUrl.value;
  }
  if (shouldResolveSignedSipuniRecordingUrl.value) {
    return signedRecordingCallRef.value === recordingProxyCallRef.value
      ? signedRecordingUrl.value
      : '';
  }
  if (!accountId.value || !recordingProxyCallRef.value) {
    return rawRecordingUrl.value;
  }

  return `/api/v1/accounts/${accountId.value}/telephony/calls/${encodeURIComponent(recordingProxyCallRef.value)}/recording`;
});

watch(
  () => [
    shouldResolveSignedSipuniRecordingUrl.value,
    recordingProxyCallRef.value,
  ],
  async ([shouldResolve, callRef]) => {
    if (!shouldResolve || !callRef) {
      signedRecordingUrl.value = '';
      signedRecordingCallRef.value = '';
      return;
    }
    if (signedRecordingCallRef.value === callRef && signedRecordingUrl.value) {
      return;
    }

    signedRecordingUrl.value = '';
    signedRecordingCallRef.value = callRef;
    try {
      const call = await VoiceAPI.showTelephonyCall(callRef);
      const nextUrl = call?.recording_url || call?.recordingUrl;
      if (signedRecordingCallRef.value === callRef) {
        signedRecordingUrl.value = nextUrl || '';
      }
    } catch {
      if (signedRecordingCallRef.value === callRef) {
        signedRecordingUrl.value = '';
      }
    }
  },
  { immediate: true }
);
const tools = computed(() => {
  const rawTools = Array.isArray(data.value?.tools) ? data.value.tools : [];
  if (!callRefs.value.length) return rawTools;

  return rawTools.filter(tool => {
    const toolRefs = [
      tool.callRef,
      tool.call_ref,
      tool.callSid,
      tool.call_sid,
      tool.runtimeCallRef,
      tool.runtime_call_ref,
      tool.bridgeCallRef,
      tool.bridge_call_ref,
    ]
      .map(value => value?.toString?.().trim())
      .filter(Boolean);

    return (
      toolRefs.length === 0 ||
      toolRefs.some(toolRef => callRefs.value.includes(toolRef))
    );
  });
});
const isAiVoice = computed(() => Boolean(aiVoice.value?.enabled));
const aiVoiceState = computed(() => aiVoice.value?.state?.toString());
const timelineMessagesEnabled = computed(
  () => isAiVoice.value && Boolean(aiVoice.value?.timelineMessagesEnabled)
);

const callQuality = computed(() => {
  if (!hasSpeechAnalysis.value || timelineMessagesEnabled.value) return null;
  const raw =
    data.value?.callQuality ||
    data.value?.call_quality ||
    recordingTranscription.value?.callQuality ||
    recordingTranscription.value?.call_quality;
  if (!raw || typeof raw !== 'object') return null;

  const rawScore = Number(raw.scorePct ?? raw.score_pct);
  if (!Number.isFinite(rawScore)) return null;

  const scorePct = Math.max(0, Math.min(100, Math.round(rawScore)));
  const redFlag = Boolean(raw.redFlag ?? raw.red_flag);
  const rawItems = Array.isArray(raw.items) ? raw.items : [];
  const items = rawItems.flatMap(entry => {
    const i18nKey = entry?.key?.toString?.()?.toUpperCase?.() || '';
    if (!CALL_QUALITY_KEYS.has(i18nKey)) return [];
    return [
      { key: entry.key, i18nKey, choice: entry.choice?.toString?.() || 'no' },
    ];
  });
  const passedCount = Number(raw.passedCount ?? raw.passed_count ?? 0);
  const applicableCount = Number(
    raw.applicableCount ?? raw.applicable_count ?? 0
  );

  return {
    scorePct,
    redFlag,
    items,
    passedCount: Number.isFinite(passedCount) ? passedCount : 0,
    applicableCount: Number.isFinite(applicableCount) ? applicableCount : 0,
  };
});

const callQualityBadgeClass = computed(() => {
  if (!callQuality.value) return '';
  if (callQuality.value.redFlag || callQuality.value.scorePct < 55) {
    return 'bg-n-ruby-3 text-n-ruby-11';
  }
  if (callQuality.value.scorePct < 80) {
    return 'bg-n-amber-3 text-n-amber-11';
  }
  return 'bg-n-teal-3 text-n-teal-11';
});

const callQualityStatusKey = choice => {
  if (choice === 'yes') return 'CONVERSATION.VOICE_CALL.QUALITY.STATUS_YES';
  if (choice === 'not_applicable') {
    return 'CONVERSATION.VOICE_CALL.QUALITY.STATUS_NA';
  }
  return 'CONVERSATION.VOICE_CALL.QUALITY.STATUS_NO';
};

const callQualityStatusClass = choice => {
  if (choice === 'yes') return 'text-n-teal-11';
  if (choice === 'not_applicable') return 'text-n-slate-10';
  return 'text-n-ruby-11';
};
const showTools = computed(
  () => !timelineMessagesEnabled.value && tools.value.length > 0
);
const isJoining = ref(false);
const timeLabel = computed(() => messageTimestamp(createdAt.value, 'HH:mm'));
const hasRenderableRecordingStatus = computed(() =>
  TERMINAL_RECORDING_STATUSES.includes(status.value)
);

const recordingDurationInSeconds = computed(() => {
  const recording = data.value?.recording || {};
  const durationSeconds = Number(
    recording.durationSeconds ?? recording.duration_seconds
  );
  if (Number.isFinite(durationSeconds) && durationSeconds > 0) {
    return durationSeconds;
  }

  const durationMs = Number(recording.durationMs ?? recording.duration_ms);
  if (Number.isFinite(durationMs) && durationMs > 0) {
    return Math.round(durationMs / 1000);
  }

  return null;
});

const durationInSeconds = computed(() => {
  if (
    status.value === VOICE_CALL_STATUS.COMPLETED &&
    Number.isFinite(recordingDurationInSeconds.value)
  ) {
    return recordingDurationInSeconds.value;
  }

  const explicitDuration = Number(
    data.value?.durationSeconds ?? data.value?.duration ?? meta.value?.duration
  );
  if (Number.isFinite(explicitDuration) && explicitDuration >= 0) {
    return explicitDuration;
  }

  const startedAt = Number(meta.value?.startedAt ?? meta.value?.started_at);
  const endedAt = Number(meta.value?.endedAt ?? meta.value?.ended_at);
  if (
    Number.isFinite(startedAt) &&
    Number.isFinite(endedAt) &&
    endedAt >= startedAt
  ) {
    return endedAt - startedAt;
  }

  return null;
});

const hasPresentValue = value =>
  value !== undefined && value !== null && value !== '';

const wasAnswered = computed(() => {
  if (status.value === VOICE_CALL_STATUS.IN_PROGRESS) return true;
  if (isUnanswered.value || isFailed.value) return false;
  if (data.value?.answered === true || aiVoice.value?.answered === true) {
    return true;
  }
  if (
    hasPresentValue(data.value?.answeredAt) ||
    hasPresentValue(data.value?.answered_at) ||
    hasPresentValue(data.value?.answeredBy) ||
    hasPresentValue(data.value?.answered_by) ||
    hasPresentValue(meta.value?.answeredAt) ||
    hasPresentValue(meta.value?.answered_at) ||
    hasPresentValue(meta.value?.startedAt) ||
    hasPresentValue(meta.value?.started_at)
  ) {
    return true;
  }

  return (
    Number.isFinite(durationInSeconds.value) && durationInSeconds.value > 0
  );
});

const answeredSubtextKey = computed(() =>
  isOutbound.value
    ? 'CONVERSATION.VOICE_CALL.THEY_ANSWERED'
    : 'CONVERSATION.VOICE_CALL.YOU_ANSWERED'
);

const formattedDuration = computed(() => {
  const seconds = durationInSeconds.value;
  if (!Number.isFinite(seconds)) return '';
  if (seconds <= 0) return '00:00';
  const mins = Math.floor(seconds / 60);
  const secs = seconds % 60;
  return [mins, secs].map(unit => String(unit).padStart(2, '0')).join(':');
});

const voiceCallBubbleStyle = computed(() => {
  if (!(recordingUrl.value && hasRenderableRecordingStatus.value)) {
    return {
      '--voice-call-bubble-width': '20rem',
    };
  }

  const seconds = durationInSeconds.value;
  const widthRem = Number.isFinite(seconds)
    ? Math.min(48, Math.max(24, 24 + seconds / 8))
    : 24;

  return {
    '--voice-call-bubble-width': `min(${widthRem}rem, calc(100vw - 8rem))`,
  };
});

const recordingExtension = computed(() => {
  const contentType = data.value?.recording?.contentType;
  if (contentType === 'audio/mpeg') return 'mp3';
  if (contentType?.startsWith('audio/')) {
    return contentType.split('/').pop()?.replace(/^x-/, '') || 'wav';
  }

  const path = recordingUrl.value?.split('?')[0] || '';
  const filename = path.split('/').pop() || '';
  if (!filename.includes('.')) return 'wav';

  const extension = filename.split('.').pop();
  return extension && /^[a-z0-9]+$/i.test(extension)
    ? extension.toLowerCase()
    : 'wav';
});

const transcriptFallback = computed(() => {
  if (isTranscriptCorrupted.value) return '';
  if (plainTranscript.value) return plainTranscript.value;
  return dialogueTurns.value
    .map(item => `${speakerName(item)}: ${item.text}`)
    .join('\n');
});

const recordingTranscribedText = computed(() => {
  if (timelineMessagesEnabled.value) return '';
  return transcriptFallback.value;
});

const recordingAttachment = computed(() => {
  if (!recordingUrl.value) return null;

  const recordingRef =
    data.value?.recordingRef || data.value?.recording?.recordingRef;
  const callRef = callId.value || data.value?.callSid || recordingRef;

  return {
    id: recordingRef || callRef || recordingUrl.value,
    fileType: 'audio',
    extension: recordingExtension.value,
    dataUrl: recordingUrl.value,
    transcribedText: recordingTranscribedText.value,
  };
});

// Show join/accept button logic.
// WhatsApp with media server: ringing + in_progress (server-relay supports rejoin).
// WhatsApp without media server: only ringing (peer-to-peer WebRTC — cannot rejoin after accept).
// Telegram Personal: inbound ringing only.
const showJoinButton = computed(() => {
  if (isTelegramPersonalCall.value) {
    return !isOutbound.value && status.value === VOICE_CALL_STATUS.RINGING;
  }
  if (!isWhatsappCall.value) return false;

  // Server-relay mode enables rejoining in-progress calls.
  const isMediaServerMode = data.value?.mediaServerEnabled;
  if (isMediaServerMode) {
    return [VOICE_CALL_STATUS.RINGING, VOICE_CALL_STATUS.IN_PROGRESS].includes(
      status.value
    );
  }
  return status.value === VOICE_CALL_STATUS.RINGING;
});

const joinButtonLabel = computed(() => {
  if (
    (isWhatsappCall.value || isTelegramPersonalCall.value) &&
    status.value === VOICE_CALL_STATUS.RINGING
  ) {
    return 'CONVERSATION.VOICE_CALL.ACCEPT_CALL';
  }
  return 'CONVERSATION.VOICE_CALL.JOIN_CALL';
});

const labelKey = computed(() => {
  if (status.value === VOICE_CALL_STATUS.COMPLETED && !wasAnswered.value) {
    return isOutbound.value
      ? 'CONVERSATION.VOICE_CALL.OUTGOING_CALL'
      : 'CONVERSATION.VOICE_CALL.MISSED_CALL';
  }
  if (LABEL_MAP[status.value]) return LABEL_MAP[status.value];
  if (status.value === VOICE_CALL_STATUS.RINGING) {
    return isOutbound.value
      ? 'CONVERSATION.VOICE_CALL.OUTGOING_CALL'
      : 'CONVERSATION.VOICE_CALL.INCOMING_CALL';
  }
  if (isUnanswered.value) {
    return isOutbound.value
      ? 'CONVERSATION.VOICE_CALL.OUTGOING_CALL'
      : 'CONVERSATION.VOICE_CALL.MISSED_CALL';
  }
  if (isFailed.value) {
    return isOutbound.value
      ? 'CONVERSATION.VOICE_CALL.OUTGOING_CALL'
      : 'CONVERSATION.VOICE_CALL.MISSED_CALL';
  }

  return 'CONVERSATION.VOICE_CALL.INCOMING_CALL';
});

const ignoredAnswerActorValues = new Set([
  'operator_device',
  'provider',
  'agent',
  'user',
]);

const displayNameFrom = value => {
  if (!value) return '';
  if (typeof value === 'string') {
    const trimmed = value.trim();
    return ignoredAnswerActorValues.has(trimmed) ? '' : trimmed;
  }

  return (
    value.name ||
    value.displayName ||
    value.display_name ||
    value.userName ||
    value.user_name ||
    value.userDisplayName ||
    value.user_display_name ||
    value.user?.name ||
    value.user?.displayName ||
    value.user?.display_name ||
    ''
  );
};

const answeredByText = computed(() => {
  if (isUnanswered.value || isFailed.value) return '';

  const acceptedByName = displayNameFrom(acceptedBy.value);
  if (acceptedByName) return acceptedByName;
  if (isOutbound.value) return '';

  return (
    [
      operatorClaim.value,
      data.value?.answeredBy,
      data.value?.answered_by,
      meta.value?.answeredBy,
      meta.value?.answered_by,
    ]
      .map(displayNameFrom)
      .find(Boolean) || ''
  );
});

const subtextKey = computed(() => {
  if (isAiVoice.value) {
    if (aiVoiceState.value === 'speaking') {
      return 'CONVERSATION.VOICE_CALL.AI_AGENT_SPEAKING';
    }
    if (aiVoiceState.value === 'using_tool') {
      return 'CONVERSATION.VOICE_CALL.AI_AGENT_USING_TOOL';
    }
    if (aiVoice.value?.answered) {
      return 'CONVERSATION.VOICE_CALL.AI_AGENT_ANSWERED';
    }
  }

  if (
    answeredByText.value &&
    [VOICE_CALL_STATUS.IN_PROGRESS, VOICE_CALL_STATUS.COMPLETED].includes(
      status.value
    )
  ) {
    return null;
  }

  if (SUBTEXT_MAP[status.value]) return SUBTEXT_MAP[status.value];
  if (
    [VOICE_CALL_STATUS.IN_PROGRESS, VOICE_CALL_STATUS.COMPLETED].includes(
      status.value
    )
  ) {
    return wasAnswered.value
      ? answeredSubtextKey.value
      : 'CONVERSATION.VOICE_CALL.NO_ANSWER';
  }
  return isUnanswered.value || isFailed.value
    ? 'CONVERSATION.VOICE_CALL.NO_ANSWER'
    : 'CONVERSATION.VOICE_CALL.NOT_ANSWERED_YET';
});

const iconName = computed(() => {
  if (ICON_MAP[status.value]) return ICON_MAP[status.value];
  return isOutbound.value ? 'i-ph-phone-outgoing' : 'i-ph-phone-incoming';
});

const bgColor = computed(() => BG_COLOR_MAP[status.value] || 'bg-n-teal-9');

const toolStatusClass = tool => {
  if (tool.status === 'failed') return 'text-n-ruby-11';
  if (tool.status === 'completed') return 'text-n-teal-11';
  return 'text-n-amber-11';
};

const toolStatusKey = tool => {
  if (tool.status === 'failed') return 'CONVERSATION.VOICE_CALL.TOOL_FAILED';
  if (tool.status === 'completed') {
    return 'CONVERSATION.VOICE_CALL.TOOL_COMPLETED';
  }
  return 'CONVERSATION.VOICE_CALL.TOOL_RUNNING';
};

const toolTraceInput = tool => formatToolTraceDetail(tool.input);
const toolTraceOutput = tool =>
  formatToolTraceDetail(tool.output ?? tool.result);
const hasToolTraceDetail = tool =>
  Boolean(toolTraceInput(tool) || toolTraceOutput(tool));

const voiceToolTracePanels = tool =>
  [
    {
      id: 'input',
      labelKey: 'CAPTAIN.COPILOT.TOOL_TRACE.INPUT',
      copyLabelKey: 'CAPTAIN.COPILOT.TOOL_TRACE.COPY_INPUT',
      icon: 'i-lucide-log-in',
      value: toolTraceInput(tool),
    },
    {
      id: 'output',
      labelKey: 'CAPTAIN.COPILOT.TOOL_TRACE.OUTPUT',
      copyLabelKey: 'CAPTAIN.COPILOT.TOOL_TRACE.COPY_OUTPUT',
      icon: 'i-lucide-log-out',
      value: toolTraceOutput(tool),
    },
  ].filter(panel => panel.value);

const copyVoiceToolTrace = async value => {
  try {
    await copyTextToClipboard(value);
    useAlert(t('CAPTAIN.COPILOT.TOOL_TRACE.COPY_SUCCESS'));
  } catch {
    useAlert(t('CAPTAIN.COPILOT.TOOL_TRACE.COPY_ERROR'));
  }
};

const recordingAccordionRef = ref(null);
const { inChatSearchQuery, activeSearchMatchId } = useInChatSearch();
const isActiveSearchMatch = computed(
  () =>
    activeSearchMatchId.value !== null &&
    id?.value !== undefined &&
    id?.value !== null &&
    String(id.value) === activeSearchMatchId.value
);

const highlightCallText = text =>
  splitTextBySearchQuery(text || '', inChatSearchQuery.value);

const hasTranscriptContent = computed(
  () =>
    !timelineMessagesEnabled.value &&
    Boolean(
      transcriptSummary.value ||
        transcriptTopics.value.length ||
        dialogueTurns.value.length ||
        plainTranscript.value
    )
);

const showRecordingAccordion = computed(
  () =>
    hasRenderableRecordingStatus.value &&
    Boolean(recordingAttachment.value || hasTranscriptContent.value)
);

const hasTranscriptSearchMatch = computed(() => {
  const query = inChatSearchQuery.value;
  if (!query || timelineMessagesEnabled.value) return false;
  return (
    hasSearchQueryMatch(transcriptSummary.value, query) ||
    hasSearchQueryMatch(plainTranscript.value, query) ||
    hasSearchQueryMatch(recordingTranscribedText.value, query) ||
    dialogueTurns.value.some(turn => hasSearchQueryMatch(turn.text, query))
  );
});

watch(
  [isActiveSearchMatch, hasTranscriptSearchMatch, recordingAccordionRef],
  ([isActive, hasMatch, accordionEl]) => {
    if (isActive && hasMatch && accordionEl) {
      accordionEl.open = true;
    }
  },
  { immediate: true, flush: 'post' }
);

const handleJoinCall = async () => {
  if (isJoining.value) return;
  isJoining.value = true;

  try {
    if (isWhatsappCall.value || isTelegramPersonalCall.value) {
      const result = isTelegramPersonalCall.value
        ? await acceptWhatsappCallById(callId.value, 'telegram_personal')
        : await acceptWhatsappCallById(callId.value);
      if (result?.success && result.call) {
        router.push({
          name: 'inbox_conversation',
          params: {
            conversation_id:
              result.call.conversationDisplayId || result.call.conversationId,
          },
        });
      }
    }
  } catch (err) {
    // eslint-disable-next-line no-console
    console.error('[WhatsApp Call] Accept from bubble failed:', err);
  } finally {
    isJoining.value = false;
  }
};
</script>

<template>
  <BaseBubble
    class="p-0 overflow-hidden border-none !max-w-[min(48rem,calc(100vw-8rem))]"
    header-class="px-3 pt-2.5 mb-0"
    footer-class="mt-0 px-3 pb-2.5"
    hide-meta
  >
    <div
      class="voice-call-bubble-body flex overflow-hidden flex-col w-[var(--voice-call-bubble-width)] max-w-full"
      :style="voiceCallBubbleStyle"
    >
      <div class="flex gap-3 items-center p-3 w-full">
        <div
          class="flex justify-center items-center rounded-full size-10 shrink-0"
          :class="bgColor"
        >
          <Icon
            class="size-5"
            :icon="iconName"
            :class="{
              'text-n-slate-1': status === VOICE_CALL_STATUS.COMPLETED,
              'text-white': status !== VOICE_CALL_STATUS.COMPLETED,
            }"
          />
        </div>

        <div class="flex overflow-hidden flex-col flex-grow gap-0.5">
          <span class="text-sm font-medium truncate text-n-slate-12">
            {{
              meta?.reachedVoicemail
                ? $t('CONVERSATION.VOICE_CALL.VOICEMAIL')
                : $t(labelKey)
            }}
          </span>
          <span v-if="answeredByText" class="text-xs text-n-slate-11">
            {{
              $t('CONVERSATION.VOICE_CALL.ANSWERED_BY', {
                name: answeredByText,
              })
            }}
          </span>
          <span
            v-else-if="subtextKey && !isAiVoice"
            class="text-xs text-n-slate-11"
          >
            {{ $t(subtextKey) }}
          </span>
          <div
            v-if="isAiVoice"
            class="flex gap-1 items-center mt-1 text-xs font-medium text-n-teal-11"
          >
            <i class="i-woot-captain text-sm" />
            <span>{{ $t(subtextKey) }}</span>
          </div>
          <div
            v-if="timeLabel || formattedDuration"
            class="flex gap-1 items-center mt-1 text-xs tabular-nums text-n-slate-11/90"
          >
            <time v-if="timeLabel">{{ timeLabel }}</time>
            <span v-if="timeLabel && formattedDuration">&bull;</span>
            <span v-if="formattedDuration">{{ formattedDuration }}</span>
          </div>
        </div>

        <button
          v-if="showJoinButton"
          :disabled="isJoining"
          class="flex items-center gap-1 px-3 py-1.5 text-xs font-medium text-white bg-n-teal-9 hover:bg-n-teal-10 rounded-lg transition-colors shrink-0"
          :class="{ 'opacity-75 cursor-wait': isJoining }"
          @click="handleJoinCall"
        >
          <i
            v-if="isJoining"
            class="i-ph-circle-notch-bold text-sm animate-spin"
          />
          <i v-else class="i-ph-phone-bold text-sm" />
          {{ $t(joinButtonLabel) }}
        </button>
      </div>

      <details
        v-if="showRecordingAccordion"
        ref="recordingAccordionRef"
        class="voice-call-recording-accordion mx-3 mb-2 rounded-xl border border-n-weak"
        data-testid="voice-call-recording-accordion"
      >
        <summary
          class="voice-call-recording-accordion__summary flex cursor-pointer select-none items-center justify-between gap-2 px-3 py-2 text-xs font-medium text-n-slate-11"
        >
          <span class="flex items-center gap-1.5">
            <i class="i-ph-waveform text-sm" />
            {{ $t('CONVERSATION.VOICE_CALL.TRANSCRIPT') }}
          </span>
          <span class="flex items-center gap-2">
            <span
              v-if="callQuality"
              class="inline-flex items-center gap-1 rounded px-1.5 py-0.5 text-xs font-medium tabular-nums"
              :class="callQualityBadgeClass"
              data-testid="voice-call-quality-badge"
            >
              <i
                v-if="callQuality.redFlag"
                class="i-ph-warning-circle text-xs"
              />
              {{
                $t('CONVERSATION.VOICE_CALL.QUALITY.BADGE', {
                  score: callQuality.scorePct,
                })
              }}
            </span>
            <i
              class="voice-call-recording-accordion__chevron i-ph-caret-down text-sm text-n-slate-10 transition-transform"
            />
          </span>
        </summary>
        <div class="px-2 pb-2">
          <AudioChip
            v-if="recordingAttachment"
            :attachment="recordingAttachment"
            :show-transcribed-text="
              !dialogueTurns.length &&
              !plainTranscript &&
              !isTranscriptCorrupted
            "
            :collapse-transcript="false"
            class="!w-full rounded-xl px-2 py-2 text-n-slate-12"
          />
          <div
            v-if="
              !timelineMessagesEnabled &&
              (transcriptSummary || transcriptTopics.length)
            "
            class="px-2 py-2 text-xs text-n-slate-12"
          >
            <div v-if="transcriptSummary" class="mb-2">
              <span class="mr-1 font-semibold"
                >{{ $t('CONVERSATION.VOICE_CALL.SUMMARY') }}:</span
              >
              <template
                v-for="(segment, segIdx) in highlightCallText(
                  transcriptSummary
                )"
                :key="segIdx"
              >
                <mark
                  v-if="segment.match"
                  data-in-chat-search-mark="true"
                  class="onelink-search-mark"
                  :class="{
                    'onelink-search-mark--active': isActiveSearchMatch,
                  }"
                  >{{ segment.text }}</mark
                >
                <template v-else>{{ segment.text }}</template>
              </template>
            </div>
            <div v-if="transcriptTopics.length" class="flex flex-wrap gap-1">
              <span
                v-for="topic in transcriptTopics"
                :key="topic"
                class="rounded bg-n-alpha-2 px-2 py-0.5"
                >{{ topic }}</span
              >
            </div>
          </div>
          <details
            v-if="callQuality"
            class="group mx-2 mb-2 border-t border-n-weak pt-2"
            data-testid="voice-call-quality-details"
          >
            <summary
              class="flex cursor-pointer select-none items-center justify-between gap-2 py-0.5 text-xs font-medium text-n-slate-12"
            >
              <span class="flex min-w-0 items-center gap-1.5 tabular-nums">
                <span class="truncate">
                  {{
                    $t('CONVERSATION.VOICE_CALL.QUALITY.TITLE_WITH_SCORE', {
                      score: callQuality.scorePct,
                    })
                  }}
                </span>
                <span
                  v-if="callQuality.applicableCount > 0"
                  class="shrink-0 font-normal text-n-slate-11"
                >
                  {{
                    $t('CONVERSATION.VOICE_CALL.QUALITY.PASSED_SUMMARY', {
                      passed: callQuality.passedCount,
                      total: callQuality.applicableCount,
                    })
                  }}
                </span>
              </span>
              <Icon
                icon="i-lucide-chevron-down"
                class="h-3.5 w-3.5 shrink-0 text-n-slate-9 transition-transform group-open:rotate-180"
              />
            </summary>
            <div
              v-if="callQuality.redFlag || callQuality.items.length"
              class="space-y-1 pt-1.5 text-xs"
            >
              <div
                v-if="callQuality.redFlag"
                class="mb-1 py-0.5 font-medium text-n-ruby-11"
                data-testid="voice-call-quality-red-flag"
              >
                {{ $t('CONVERSATION.VOICE_CALL.QUALITY.RED_FLAG_ALERT') }}
              </div>
              <div
                v-for="item in callQuality.items"
                :key="item.key"
                class="flex items-start justify-between gap-3 py-0.5"
                data-testid="voice-call-quality-item"
              >
                <span class="text-n-slate-12">
                  {{
                    $t(
                      `CONVERSATION.VOICE_CALL.QUALITY.CRITERIA.${item.i18nKey}`
                    )
                  }}
                </span>
                <span
                  class="shrink-0 font-medium tabular-nums"
                  :class="callQualityStatusClass(item.choice)"
                >
                  {{ $t(callQualityStatusKey(item.choice)) }}
                </span>
              </div>
            </div>
          </details>
          <div
            v-if="!timelineMessagesEnabled && dialogueTurns.length"
            class="space-y-2 px-2 pb-2"
            data-testid="voice-call-dialogue"
          >
            <div
              v-for="(turn, index) in dialogueTurns"
              :key="index"
              class="rounded-lg px-2 py-1.5 text-xs"
              :class="
                turnLabelKey(turn).endsWith('CLIENT')
                  ? 'bg-n-blue-2'
                  : 'bg-n-teal-2'
              "
            >
              <span class="font-semibold">{{
                $t(turnLabelKey(turn), turnLabelParams(turn))
              }}</span>
              <span
                v-if="turn.timestamp"
                class="ml-2 font-mono text-n-slate-10"
                data-testid="voice-call-turn-time"
                >[{{ turn.timestamp }}]</span
              >
              <div
                class="mt-0.5 whitespace-pre-wrap break-words text-n-slate-12"
              >
                <template
                  v-for="(segment, segIdx) in highlightCallText(turn.text)"
                  :key="segIdx"
                >
                  <mark
                    v-if="segment.match"
                    data-in-chat-search-mark="true"
                    class="onelink-search-mark"
                    :class="{
                      'onelink-search-mark--active': isActiveSearchMatch,
                    }"
                    >{{ segment.text }}</mark
                  >
                  <template v-else>{{ segment.text }}</template>
                </template>
              </div>
            </div>
          </div>
          <div
            v-else-if="!timelineMessagesEnabled && plainTranscript"
            class="whitespace-pre-wrap break-words px-2 pb-2 text-xs text-n-slate-12"
          >
            <template
              v-for="(segment, segIdx) in highlightCallText(plainTranscript)"
              :key="segIdx"
            >
              <mark
                v-if="segment.match"
                data-in-chat-search-mark="true"
                class="onelink-search-mark"
                :class="{
                  'onelink-search-mark--active': isActiveSearchMatch,
                }"
                >{{ segment.text }}</mark
              >
              <template v-else>{{ segment.text }}</template>
            </template>
          </div>
          <div
            v-else-if="!timelineMessagesEnabled && isTranscriptCorrupted"
            class="px-2 pb-2 text-xs italic text-n-slate-11"
            data-testid="voice-call-transcript-fallback"
          >
            {{ $t('CONVERSATION.VOICE_CALL.TRANSCRIPT_UNAVAILABLE') }}
          </div>
        </div>
      </details>

      <div v-if="showTools" class="px-3 pb-3">
        <div class="mb-1 text-xs font-medium text-n-slate-11">
          {{ $t('CONVERSATION.VOICE_CALL.TOOLS_USED') }}
        </div>
        <div class="flex flex-col gap-1">
          <div
            v-for="(tool, index) in tools"
            :key="`${tool.name}-${tool.event}-${tool.at}-${index}`"
            class="rounded-md bg-n-alpha-2 px-2 py-1 text-xs"
          >
            <div class="flex items-center justify-between gap-2">
              <span class="font-mono text-n-slate-12 truncate">
                {{ tool.name }}
              </span>
              <span class="shrink-0" :class="toolStatusClass(tool)">
                {{ $t(toolStatusKey(tool)) }}
              </span>
            </div>
            <div v-if="hasToolTraceDetail(tool)" class="mt-1 space-y-1">
              <details
                v-for="panel in voiceToolTracePanels(tool)"
                :key="panel.id"
                class="group overflow-hidden rounded border border-n-weak bg-n-solid-1"
                :data-voice-tool-trace-panel="panel.id"
              >
                <summary
                  class="flex cursor-pointer select-none items-center justify-between gap-2 px-1.5 py-1 text-n-slate-11"
                >
                  <span class="flex min-w-0 items-center gap-1.5">
                    <Icon :icon="panel.icon" class="h-3.5 w-3.5 shrink-0" />
                    <span class="truncate">{{ $t(panel.labelKey) }}</span>
                  </span>
                  <Icon
                    icon="i-lucide-chevron-down"
                    class="h-3.5 w-3.5 text-n-slate-9 transition-transform group-open:rotate-180"
                  />
                </summary>
                <div class="relative border-t border-n-weak">
                  <button
                    v-tooltip.top="$t(panel.copyLabelKey)"
                    type="button"
                    class="skip-context-menu absolute right-1 top-1 inline-flex h-7 w-7 items-center justify-center text-n-slate-11 hover:text-n-slate-12"
                    :aria-label="$t(panel.copyLabelKey)"
                    @click.stop.prevent="copyVoiceToolTrace(panel.value)"
                  >
                    <Icon icon="i-lucide-copy" class="h-5 w-5" />
                  </button>
                  <div
                    class="max-h-48 overflow-auto whitespace-pre-wrap break-words py-1.5 pl-1.5 pr-8 font-mono text-[11px] text-n-slate-12"
                  >
                    {{ panel.value }}
                  </div>
                </div>
              </details>
            </div>
          </div>
        </div>
      </div>
    </div>
  </BaseBubble>
</template>

<style scoped>
.voice-call-recording-accordion__summary::-webkit-details-marker {
  display: none;
}

.voice-call-recording-accordion__summary::marker {
  content: '';
}

[data-voice-tool-trace-panel] > summary::-webkit-details-marker {
  display: none;
}

[data-voice-tool-trace-panel] > summary::marker {
  content: '';
}

[data-testid='voice-call-quality-details'] > summary::-webkit-details-marker {
  display: none;
}

[data-testid='voice-call-quality-details'] > summary::marker {
  content: '';
}

.voice-call-recording-accordion[open] .voice-call-recording-accordion__chevron {
  transform: rotate(180deg);
}
</style>

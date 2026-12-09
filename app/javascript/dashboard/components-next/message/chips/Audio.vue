<script setup>
import {
  computed,
  onMounted,
  onUnmounted,
  useTemplateRef,
  ref,
  watch,
  watchEffect,
  getCurrentInstance,
  nextTick,
} from 'vue';
import { useI18n } from 'vue-i18n';
import { useResizeObserver } from '@vueuse/core';
import WaveSurfer from 'wavesurfer.js';
import Icon from 'next/icon/Icon.vue';
import {
  extractFilenameFromUrl,
  timeStampAppendedURL,
} from 'dashboard/helper/URLHelper';
import { downloadFile } from '@chatwoot/utils';
import { useAlert } from 'dashboard/composables';
import { useEmitter } from 'dashboard/composables/emitter';
import { useAttachmentAvailability } from 'dashboard/composables/useAttachmentAvailability';
import { useInChatSearch } from 'dashboard/composables/useInChatSearch';
import {
  hasSearchQueryMatch,
  splitTextBySearchQuery,
} from 'dashboard/helper/highlightSearchText';
import { useOptionalMessageContext } from '../provider.js';
import { emitter } from 'shared/helpers/mitt';
import {
  clearAudioPlaybackState,
  setAudioPlaybackState,
} from '../audioPlaybackState';
import { guardAudioTranscript } from '../helpers/callTranscriptGuard';

const props = defineProps({
  attachment: {
    type: Object,
    required: true,
  },
  showTranscribedText: {
    type: Boolean,
    default: true,
  },
  // Keep the transcript behind a «show / hide» toggle until the agent opens it.
  // Hosts that already put the chip inside their own collapsed section (the
  // voice call accordion) turn this off to avoid a second toggle.
  collapseTranscript: {
    type: Boolean,
    default: true,
  },
});
const attachmentRef = computed(() => props.attachment);
const { isPurged, refreshAfterMediaFailure } =
  useAttachmentAvailability(attachmentRef);

defineOptions({
  inheritAttrs: false,
});

const { t } = useI18n();

const waveformContainer = useTemplateRef('waveformContainer');
const audioElement = useTemplateRef('audioElement');

const MIN_WAVEFORM_CONTAINER_WIDTH = 24;

const normalizeCurrentOriginMediaURL = dataUrl => {
  if (!dataUrl) return dataUrl;

  const fallbackOrigin =
    typeof window !== 'undefined' ? window.location.origin : 'http://localhost';
  const url = new URL(dataUrl, fallbackOrigin);

  if (typeof window === 'undefined') {
    return url.toString();
  }

  const isActiveStorageOrAudioPath =
    /^\/(rails\/active_storage\/|audio\/)/.test(url.pathname);

  if (isActiveStorageOrAudioPath && url.origin !== window.location.origin) {
    url.protocol = window.location.protocol;
    url.host = window.location.host;
  }

  return url.toString();
};

const normalizedAudioURL = computed(() => {
  return normalizeCurrentOriginMediaURL(attachmentRef.value.dataUrl);
});

const timeStampURL = computed(() => {
  if (!normalizedAudioURL.value) return '';
  return timeStampAppendedURL(normalizedAudioURL.value);
});

const inferredAudioExtension = computed(() => {
  if (attachmentRef.value.extension) {
    return String(attachmentRef.value.extension)
      .replace(/^\./, '')
      .toLowerCase();
  }

  const filename = extractFilenameFromUrl(normalizedAudioURL.value || '');
  const inferredExtension =
    String(filename || '')
      .split('.')
      .pop() || '';

  if (
    inferredExtension &&
    inferredExtension !== String(filename || '') &&
    /^[a-z0-9]+$/i.test(inferredExtension)
  ) {
    return inferredExtension.toLowerCase();
  }

  return 'ogg';
});

const isPlaying = ref(false);
const isMuted = ref(false);
const isAudioReady = ref(false);
const currentTime = ref(0);
const duration = ref(0);
const playbackSpeed = ref(1);
const waveSurfer = ref(null);
const isFallbackMode = ref(false);
const hasNativeAudioFailed = ref(false);
const waveformInitFrameId = ref(0);
let playbackGeneration = 0;
let isUnmounted = false;
const isCurrentPlayback = generation =>
  !isUnmounted && generation === playbackGeneration;

const { uid } = getCurrentInstance();

// Per-message UI state only: not persisted, a remounted chip starts collapsed.
const isTranscriptOpen = ref(false);
const transcriptId = `audio-transcript-${uid}`;
const guardedTranscript = computed(() =>
  guardAudioTranscript(
    attachmentRef.value.transcribedText ?? attachmentRef.value.transcribed_text,
    {
      isCorrupted: Boolean(
        attachmentRef.value.transcriptCorrupted ||
          attachmentRef.value.transcript_corrupted
      ),
    }
  )
);
const hasTranscript = computed(
  () => guardedTranscript.value.hasContent && props.showTranscribedText
);
const isTranscriptVisible = computed(
  () => !props.collapseTranscript || isTranscriptOpen.value
);
const toggleTranscript = () => {
  isTranscriptOpen.value = !isTranscriptOpen.value;
};

const optionalMessageContext = useOptionalMessageContext();
const { inChatSearchQuery, activeSearchMatchId } = useInChatSearch();
const audioMessageId = computed(
  () =>
    optionalMessageContext?.id?.value ??
    attachmentRef.value.messageId ??
    attachmentRef.value.message_id ??
    null
);
const isActiveSearchMatch = computed(
  () =>
    audioMessageId.value !== null &&
    activeSearchMatchId.value === String(audioMessageId.value)
);
const transcriptSegments = computed(() =>
  splitTextBySearchQuery(
    guardedTranscript.value.text || '',
    inChatSearchQuery.value
  )
);

watch(
  [
    isActiveSearchMatch,
    inChatSearchQuery,
    () => attachmentRef.value.transcribedText,
  ],
  ([isActive, query, transcript]) => {
    if (
      isActive &&
      props.collapseTranscript &&
      query &&
      hasSearchQueryMatch(transcript, query)
    ) {
      isTranscriptOpen.value = true;
    }
  },
  { immediate: true }
);

const playbackSpeedLabel = computed(() => `${playbackSpeed.value}x`);

const FALLBACK_BAR_HEIGHTS = [
  28, 45, 62, 35, 78, 92, 60, 42, 55, 80, 100, 75, 48, 30, 52, 85, 96, 70, 45,
  60, 88, 72, 40, 65, 82, 50, 32, 68, 90, 74, 52, 38, 64, 86, 70, 44, 30, 58,
  82, 94, 66, 42, 56, 78, 62, 38, 25, 40,
];

const isBarPlayed = index => {
  if (!duration.value || duration.value <= 0) return false;
  const progressRatio = currentTime.value / duration.value;
  return index / FALLBACK_BAR_HEIGHTS.length <= progressRatio;
};

const destroyWaveform = () => {
  if (waveSurfer.value) {
    waveSurfer.value.destroy();
    waveSurfer.value = null;
  }
};

const clearPendingWaveformInit = () => {
  if (waveformInitFrameId.value) {
    cancelAnimationFrame(waveformInitFrameId.value);
    waveformInitFrameId.value = 0;
  }
};

const unloadNativeAudio = () => {
  const audio = audioElement.value;

  if (!audio) return;

  audio.pause();
  audio.removeAttribute('src');
  audio.load();
};

const resetPlayerState = (muted = false) => {
  currentTime.value = 0;
  duration.value = 0;
  isPlaying.value = false;
  isAudioReady.value = false;
  playbackSpeed.value = 1;
  isMuted.value = muted;
};

const loadNativeAudio = async (generation = playbackGeneration) => {
  await nextTick();
  if (!isCurrentPlayback(generation)) return;

  const audio = audioElement.value;
  if (!audio || !timeStampURL.value) return;

  audio.src = timeStampURL.value;
  audio.muted = isMuted.value;
  audio.playbackRate = playbackSpeed.value;
  audio.load();
};

const activateNativeFallback = async (generation = playbackGeneration) => {
  if (!isCurrentPlayback(generation) || isFallbackMode.value) return;

  const muted = isMuted.value;
  isFallbackMode.value = true;
  clearPendingWaveformInit();
  destroyWaveform();
  resetPlayerState(muted);
  await loadNativeAudio(generation);
};

const onWaveformError = async () => {
  await activateNativeFallback();
};

const getContainerWidth = () => {
  return Math.floor(waveformContainer.value?.clientWidth || 0);
};

const canRenderWaveform = () => {
  return (
    !!waveformContainer.value &&
    !!timeStampURL.value &&
    getContainerWidth() >= MIN_WAVEFORM_CONTAINER_WIDTH
  );
};

const initWaveform = async () => {
  if (!canRenderWaveform() || isFallbackMode.value) return;

  const muted = isMuted.value;
  destroyWaveform();
  resetPlayerState(muted);

  waveSurfer.value = WaveSurfer.create({
    container: waveformContainer.value,
    waveColor: '#AEBACB',
    progressColor: '#1F93FF',
    cursorWidth: 0,
    height: 44,
    barWidth: 2,
    barGap: 1,
    barRadius: 2,
    normalize: true,
    interact: false,
    hideScrollbar: true,
  });

  waveSurfer.value.setMuted(muted);
  waveSurfer.value.setPlaybackRate(playbackSpeed.value);

  waveSurfer.value.on('ready', waveDuration => {
    duration.value = Number.isFinite(waveDuration)
      ? waveDuration
      : waveSurfer.value?.getDuration() || 0;
    currentTime.value = waveSurfer.value?.getCurrentTime() || 0;
    isAudioReady.value = true;
    isMuted.value = waveSurfer.value?.getMuted() || false;
  });

  waveSurfer.value.on('timeupdate', time => {
    currentTime.value = time || 0;
  });

  waveSurfer.value.on('play', () => {
    isPlaying.value = true;
  });

  waveSurfer.value.on('pause', () => {
    isPlaying.value = false;
  });

  waveSurfer.value.on('finish', () => {
    isPlaying.value = false;
    currentTime.value = 0;
    playbackSpeed.value = 1;
    waveSurfer.value?.setPlaybackRate(1);
    waveSurfer.value?.setTime(0);
  });

  waveSurfer.value.on('error', onWaveformError);

  try {
    await waveSurfer.value.load(timeStampURL.value);
  } catch {
    await onWaveformError();
  }
};

const scheduleWaveformInit = () => {
  if (waveSurfer.value || isFallbackMode.value || !canRenderWaveform()) return;

  clearPendingWaveformInit();
  waveformInitFrameId.value = requestAnimationFrame(() => {
    waveformInitFrameId.value = 0;
    initWaveform();
  });
};

watch(timeStampURL, () => {
  playbackGeneration += 1;
  const muted = isMuted.value;
  isFallbackMode.value = false;
  hasNativeAudioFailed.value = false;
  clearPendingWaveformInit();
  destroyWaveform();
  unloadNativeAudio();
  resetPlayerState(muted);
  scheduleWaveformInit();
});

onMounted(() => {
  scheduleWaveformInit();
});

onUnmounted(() => {
  isUnmounted = true;
  playbackGeneration += 1;
  clearPendingWaveformInit();
  unloadNativeAudio();
  destroyWaveform();
  clearAudioPlaybackState(attachmentRef.value.id, uid);
});

useResizeObserver(waveformContainer, () => {
  scheduleWaveformInit();
});

useEmitter('pause_playing_audio', currentPlayingId => {
  if (currentPlayingId !== uid) {
    playbackGeneration += 1;
    try {
      if (waveSurfer.value && !isFallbackMode.value) {
        waveSurfer.value.pause();
      } else {
        audioElement.value?.pause();
      }
    } catch {
      /* ignore pause errors */
    }
    isPlaying.value = false;
  }
});

const formatTime = time => {
  if (!time || Number.isNaN(time)) return '00:00';
  const minutes = Math.floor(time / 60);
  const seconds = Math.floor(time % 60);
  return `${minutes.toString().padStart(2, '0')}:${seconds.toString().padStart(2, '0')}`;
};

const playbackTimeLabel = computed(() => {
  return `${formatTime(currentTime.value)} / ${formatTime(duration.value)}`;
});

const toggleMute = () => {
  if (waveSurfer.value && !isFallbackMode.value) {
    const nextMutedState = !waveSurfer.value.getMuted();
    waveSurfer.value.setMuted(nextMutedState);
    isMuted.value = nextMutedState;
    return;
  }

  const audio = audioElement.value;
  if (!audio) return;

  const nextMutedState = !audio.muted;
  audio.muted = nextMutedState;
  isMuted.value = nextMutedState;
};

const seek = event => {
  if (!duration.value) return;

  const nextTime = Number(event.target.value);

  if (waveSurfer.value && !isFallbackMode.value) {
    waveSurfer.value.setTime(nextTime);
    currentTime.value = nextTime;
    return;
  }

  const audio = audioElement.value;
  if (!audio) return;

  audio.currentTime = nextTime;
  currentTime.value = nextTime;
};

const playNativeAudio = async (generation = playbackGeneration) => {
  if (!isCurrentPlayback(generation)) return;
  const audio = audioElement.value;
  if (!audio) return;

  try {
    await audio.play();
  } catch {
    if (!isCurrentPlayback(generation)) return;
    isPlaying.value = false;
    useAlert(t('CONVERSATION.REPLYBOX.TIP_AUDIORECORDER_ERROR'));
  }
};

// The waveform player becomes ready only after WaveSurfer has downloaded and
// decoded the whole file, and it is not even started while the chip is
// hidden (e.g. mounted inside a closed call-recording accordion, where the
// resize observer never reports a width). Instead of silently ignoring the
// click in that window, play through the native <audio> element.
const playBeforeWaveformReady = async () => {
  if (!timeStampURL.value) return;
  const generation = playbackGeneration;

  emitter.emit('pause_playing_audio', uid);

  if (
    isFallbackMode.value &&
    (hasNativeAudioFailed.value || !audioElement.value?.getAttribute('src'))
  ) {
    // Reload a failed source, or one whose loading was canceled before src
    // was set. A new user click starts from the current URL.
    hasNativeAudioFailed.value = false;
    await loadNativeAudio(generation);
  } else {
    await activateNativeFallback(generation);
  }

  await playNativeAudio(generation);
};

const playOrPause = async () => {
  if (!isAudioReady.value) {
    await playBeforeWaveformReady();
    return;
  }

  emitter.emit('pause_playing_audio', uid);

  if (waveSurfer.value && !isFallbackMode.value) {
    const isPausing = isPlaying.value;
    if (isPausing) playbackGeneration += 1;
    const generation = playbackGeneration;
    try {
      await waveSurfer.value.playPause();
    } catch {
      if (isPausing || !isCurrentPlayback(generation)) return;
      await activateNativeFallback(generation);
      await playNativeAudio(generation);
    }
    return;
  }

  const audio = audioElement.value;
  if (!audio) return;

  if (audio.paused) {
    await playNativeAudio();
  } else {
    playbackGeneration += 1;
    audio.pause();
  }
};

const changePlaybackSpeed = () => {
  const speeds = [1, 1.25, 1.5, 2];
  const currentIndex = speeds.indexOf(playbackSpeed.value);
  const nextIndex = (currentIndex + 1) % speeds.length;
  playbackSpeed.value = speeds[nextIndex];

  if (waveSurfer.value && !isFallbackMode.value) {
    waveSurfer.value.setPlaybackRate(playbackSpeed.value);
    return;
  }

  if (audioElement.value) {
    audioElement.value.playbackRate = playbackSpeed.value;
  }
};

const fallbackAudioDownload = url => {
  if (typeof window === 'undefined' || !url) return;

  const link = document.createElement('a');
  link.href = url;
  link.download = `audio_${
    attachmentRef.value.id || Date.now()
  }.${inferredAudioExtension.value}`;
  link.rel = 'noreferrer noopener nofollow';
  document.body.appendChild(link);
  link.click();
  link.remove();
};

const downloadAudio = async () => {
  const { fileType } = attachmentRef.value;

  try {
    await downloadFile({
      url: timeStampURL.value || normalizedAudioURL.value,
      type: fileType,
      extension: inferredAudioExtension.value,
    });
  } catch {
    if (await refreshAfterMediaFailure()) return;

    if (normalizedAudioURL.value) {
      fallbackAudioDownload(normalizedAudioURL.value);
      return;
    }

    useAlert(t('GALLERY_VIEW.ERROR_DOWNLOADING'));
  }
};

const onNativeAudioDurationChange = () => {
  if (!isFallbackMode.value || !audioElement.value) return;

  const nativeDuration = audioElement.value.duration;
  if (Number.isFinite(nativeDuration) && nativeDuration > 0) {
    duration.value = nativeDuration;
  }
};

const onNativeAudioLoadedMetadata = () => {
  if (!isFallbackMode.value || !audioElement.value) return;

  onNativeAudioDurationChange();
  currentTime.value = audioElement.value.currentTime || 0;
  isAudioReady.value = true;
  isMuted.value = audioElement.value.muted;
};

const onNativeAudioTimeUpdate = () => {
  if (!isFallbackMode.value || !audioElement.value) return;

  currentTime.value = audioElement.value.currentTime || 0;
};

const onNativeAudioPlay = () => {
  if (!isFallbackMode.value) return;
  isPlaying.value = true;
};

const onNativeAudioPause = () => {
  if (!isFallbackMode.value) return;
  isPlaying.value = false;
};

const onNativeAudioEnded = () => {
  if (!isFallbackMode.value || !audioElement.value) return;

  isPlaying.value = false;
  currentTime.value = 0;
  playbackSpeed.value = 1;
  audioElement.value.playbackRate = 1;
};

const onNativeAudioError = async () => {
  if (!isFallbackMode.value) return;
  hasNativeAudioFailed.value = true;
  resetPlayerState(isMuted.value);
  await refreshAfterMediaFailure();
};

watchEffect(() => {
  setAudioPlaybackState(
    attachmentRef.value.id,
    {
      timeLabel: playbackTimeLabel.value,
      isPlaying: isPlaying.value,
    },
    uid
  );
});
</script>

<template>
  <div
    v-if="isPurged"
    class="rounded-lg bg-n-alpha-1 p-3 text-sm text-n-slate-11"
  >
    {{ t('COMPONENTS.MEDIA.LOADING_FAILED') }}
  </div>
  <div
    v-else
    v-bind="$attrs"
    class="w-[min(24rem,calc(100vw-6rem))] max-w-full gap-2 flex flex-col items-stretch"
  >
    <div class="flex gap-1.5 w-full flex-1 items-center justify-start">
      <button class="p-0 border-0 size-8" @click="playOrPause">
        <Icon
          v-if="isPlaying"
          class="size-8"
          icon="i-teenyicons-pause-small-solid"
        />
        <Icon v-else class="size-8" icon="i-teenyicons-play-small-solid" />
      </button>
      <div class="flex-1 min-w-0 relative">
        <div
          ref="waveformContainer"
          class="min-h-11 w-full overflow-hidden pointer-events-none"
        />
        <div
          v-if="isFallbackMode || !isAudioReady"
          class="absolute inset-0 flex items-center justify-between gap-[2px] px-1 pointer-events-none"
          data-testid="audio-fallback-waveform"
        >
          <div
            v-for="(height, idx) in FALLBACK_BAR_HEIGHTS"
            :key="idx"
            class="w-[2px] rounded-full transition-colors duration-150"
            :style="{
              height: `${height}%`,
              backgroundColor: isBarPlayed(idx) ? '#1F93FF' : '#AEBACB',
            }"
          />
        </div>
        <input
          type="range"
          min="0"
          :max="duration || 0.01"
          step="0.01"
          :value="currentTime"
          :disabled="!isAudioReady"
          class="absolute inset-0 opacity-0 cursor-pointer disabled:cursor-not-allowed"
          @input="seek"
        />
      </div>
      <button
        class="p-0 border-0 size-8 grid place-content-center"
        @click="toggleMute"
      >
        <Icon v-if="isMuted" class="size-4" icon="i-lucide-volume-off" />
        <Icon v-else class="size-4" icon="i-lucide-volume-2" />
      </button>
      <button
        v-if="isPlaying"
        class="border-0 w-10 h-6 grid place-content-center bg-n-alpha-2 hover:bg-alpha-3 rounded-2xl"
        @click="changePlaybackSpeed"
      >
        <span class="text-xs text-n-slate-11 font-medium">
          {{ playbackSpeedLabel }}
        </span>
      </button>
      <button
        v-else
        class="p-0 border-0 size-8 grid place-content-center"
        @click="downloadAudio"
      >
        <Icon class="size-4" icon="i-lucide-download" />
      </button>
    </div>
    <audio
      ref="audioElement"
      class="hidden"
      preload="metadata"
      @loadedmetadata="onNativeAudioLoadedMetadata"
      @durationchange="onNativeAudioDurationChange"
      @timeupdate="onNativeAudioTimeUpdate"
      @play="onNativeAudioPlay"
      @pause="onNativeAudioPause"
      @ended="onNativeAudioEnded"
      @error="onNativeAudioError"
    />

    <div v-if="hasTranscript" class="flex flex-col gap-[3px] w-full">
      <button
        v-if="collapseTranscript"
        type="button"
        class="flex items-center gap-1 self-start p-0 border-0 bg-transparent cursor-pointer text-xs font-medium text-n-slate-11 hover:text-n-slate-12"
        data-testid="audio-transcript-toggle"
        :aria-expanded="isTranscriptOpen"
        :aria-controls="transcriptId"
        @click="toggleTranscript"
      >
        <Icon
          class="size-3.5 transition-transform duration-200"
          :class="{ 'rotate-180': isTranscriptOpen }"
          icon="i-lucide-chevron-down"
        />
        {{
          isTranscriptOpen
            ? t('CONVERSATION.HIDE_TRANSCRIPT')
            : t('CONVERSATION.SHOW_TRANSCRIPT')
        }}
      </button>
      <div
        v-if="isTranscriptVisible"
        :id="transcriptId"
        class="text-ds-caption italic text-n-slate-11 w-full break-words"
        data-testid="audio-transcript"
      >
        <template v-if="guardedTranscript.isCorrupted">
          {{ t('CONVERSATION.VOICE_CALL.TRANSCRIPT_UNAVAILABLE') }}
        </template>
        <template v-else>
          <template
            v-for="(segment, segmentIndex) in transcriptSegments"
            :key="segmentIndex"
          >
            <mark
              v-if="segment.match"
              data-in-chat-search-mark="true"
              class="onelink-search-mark"
              :class="{ 'onelink-search-mark--active': isActiveSearchMatch }"
              >{{ segment.text }}</mark
            >
            <template v-else>{{ segment.text }}</template>
          </template>
        </template>
      </div>
    </div>
  </div>
</template>

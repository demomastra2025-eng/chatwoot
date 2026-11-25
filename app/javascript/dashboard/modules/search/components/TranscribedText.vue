<script setup>
import { computed } from 'vue';
import { useI18n } from 'vue-i18n';
import { useExpandableContent } from 'shared/composables/useExpandableContent';
import { guardAudioTranscript } from 'dashboard/components-next/message/helpers/callTranscriptGuard';

const props = defineProps({
  text: {
    type: String,
    default: '',
  },
  isCorrupted: {
    type: Boolean,
    default: false,
  },
});

const { t } = useI18n();

const displayTranscript = computed(() => {
  const guarded = guardAudioTranscript(props.text, {
    isCorrupted: props.isCorrupted,
  });
  return guarded.isCorrupted
    ? t('CONVERSATION.VOICE_CALL.TRANSCRIPT_UNAVAILABLE')
    : guarded.text;
});

const { contentElement, showReadMore, showReadLess, toggleExpanded } =
  useExpandableContent({ useResizeObserverForCheck: true });
</script>

<template>
  <span class="py-2 text-xs font-medium">
    {{ $t('SEARCH.TRANSCRIPT') }}
  </span>
  <div
    class="text-n-slate-11 pt-1 text-sm rounded-lg w-full break-words grid items-center"
    :class="showReadMore ? 'grid-cols-[1fr_auto]' : 'grid-cols-1'"
  >
    <div
      ref="contentElement"
      class="min-w-0"
      :class="{ 'overflow-hidden line-clamp-1': showReadMore }"
    >
      {{ displayTranscript }}
      <button
        v-if="showReadLess"
        class="text-sm text-n-slate-11 underline cursor-pointer bg-transparent border-0 p-0 hover:text-n-slate-12 font-medium ltr:ml-0.5 rtl:mr-0.5"
        @click.prevent.stop="toggleExpanded(false)"
      >
        {{ $t('SEARCH.READ_LESS') }}
      </button>
    </div>
    <button
      v-if="showReadMore"
      class="text-sm text-n-slate-11 underline cursor-pointer bg-transparent border-0 p-0 hover:text-n-slate-12 font-medium justify-self-end ltr:ml-0.5 rtl:mr-0.5"
      @click.prevent.stop="toggleExpanded(true)"
    >
      {{ $t('SEARCH.READ_MORE') }}
    </button>
  </div>
</template>

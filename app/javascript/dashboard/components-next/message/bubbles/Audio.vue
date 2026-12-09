<script setup>
import { computed } from 'vue';
import BaseBubble from './Base.vue';
import AudioChip from 'next/message/chips/Audio.vue';
import { useMessageContext } from '../provider.js';

const { attachments } = useMessageContext();

const attachment = computed(() => {
  return attachments.value[0];
});
</script>

<template>
  <BaseBubble
    class="audio-bubble"
    header-class="px-3 pt-2.5 mb-0"
    footer-class="mt-0 px-3 pb-2.5"
    data-bubble-name="audio"
  >
    <AudioChip
      :attachment="attachment"
      class="px-2 pt-2 pb-2 text-n-slate-12"
    />
  </BaseBubble>
</template>

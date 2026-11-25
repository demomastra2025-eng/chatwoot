<script setup>
import { computed, defineOptions, useAttrs } from 'vue';
import { useRoute } from 'vue-router';

import ImageChip from 'next/message/chips/Image.vue';
import VideoChip from 'next/message/chips/Video.vue';
import AudioChip from 'next/message/chips/Audio.vue';
import FileChip from 'next/message/chips/File.vue';
import { useMessageContext } from '../provider.js';
import { isAttachmentConfirmedPurged } from 'dashboard/composables/useAttachmentAvailability';
import { guardAudioTranscript } from '../helpers/callTranscriptGuard';

import { ATTACHMENT_TYPES } from '../constants';

/**
 * @typedef {Object} Attachment
 * @property {number} id - Unique identifier for the attachment
 * @property {number} messageId - ID of the associated message
 * @property {'image'|'audio'|'video'|'file'|'location'|'fallback'|'share'|'story_mention'|'contact'|'ig_reel'} fileType - Type of the attachment (file or image)
 * @property {number} accountId - ID of the associated account
 * @property {string|null} extension - File extension
 * @property {string} dataUrl - URL to access the full attachment data
 * @property {string} thumbUrl - URL to access the thumbnail version
 * @property {number} fileSize - Size of the file in bytes
 * @property {number|null} width - Width of the image if applicable
 * @property {number|null} height - Height of the image if applicable
 * @property {string|null} parsedText - Extracted document text if available
 * @property {string|null} transcribedText - Extracted audio or document text if available
 * @property {boolean} [filePurged] - The file was deleted by an administrator; the texts are kept
 */
const props = defineProps({
  attachments: {
    type: Array,
    default: () => [],
  },
});

defineOptions({
  inheritAttrs: false,
});

const attrs = useAttrs();
const route = useRoute();
const { orientation, conversationId } = useMessageContext();

const classToApply = computed(() => {
  const baseClasses = [attrs.class, 'flex', 'flex-wrap'];

  if (orientation.value === 'right') {
    baseClasses.push('justify-end');
  }

  return baseClasses;
});

const attachmentList = computed(() => {
  return Array.isArray(props.attachments) ? props.attachments : [];
});

const isPurged = attachment =>
  attachment.filePurged === true ||
  attachment.file_purged === true ||
  isAttachmentConfirmedPurged(attachment, {
    accountId: route.params.accountId,
    conversationId: conversationId.value,
  });

const purgedAttachments = computed(() => {
  return attachmentList.value.filter(isPurged);
});

const allAttachments = computed(() => {
  return attachmentList.value.filter(attachment => !isPurged(attachment));
});

const isAudioAttachment = attachment =>
  (attachment.fileType || attachment.file_type) === ATTACHMENT_TYPES.AUDIO;

const firstNonBlankText = (...candidates) =>
  candidates.find(
    value => typeof value === 'string' && value.trim().length > 0
  ) ?? '';

const purgedDisplay = attachment => {
  if (isAudioAttachment(attachment)) {
    return guardAudioTranscript(
      attachment.transcribedText ?? attachment.transcribed_text ?? '',
      {
        isCorrupted: Boolean(
          attachment.transcriptCorrupted || attachment.transcript_corrupted
        ),
      }
    );
  }
  const text = firstNonBlankText(
    attachment.transcribedText,
    attachment.transcribed_text,
    attachment.parsedText,
    attachment.parsed_text
  );
  return { text, isCorrupted: false, hasContent: Boolean(text) };
};

const mediaAttachments = computed(() => {
  const allowedTypes = [ATTACHMENT_TYPES.IMAGE, ATTACHMENT_TYPES.VIDEO];
  const mediaTypes = allAttachments.value.filter(attachment =>
    allowedTypes.includes(attachment.fileType)
  );

  return mediaTypes.sort(
    (a, b) =>
      allowedTypes.indexOf(a.fileType) - allowedTypes.indexOf(b.fileType)
  );
});

const recordings = computed(() => {
  return allAttachments.value.filter(
    attachment => attachment.fileType === ATTACHMENT_TYPES.AUDIO
  );
});

const files = computed(() => {
  return allAttachments.value.filter(
    attachment => attachment.fileType === ATTACHMENT_TYPES.FILE
  );
});
</script>

<template>
  <div v-if="mediaAttachments.length" :class="classToApply">
    <template v-for="attachment in mediaAttachments" :key="attachment.id">
      <ImageChip
        v-if="attachment.fileType === ATTACHMENT_TYPES.IMAGE"
        :attachment="attachment"
      />
      <VideoChip
        v-else-if="attachment.fileType === ATTACHMENT_TYPES.VIDEO"
        :attachment="attachment"
      />
    </template>
  </div>
  <div v-if="recordings.length" :class="classToApply">
    <div v-for="attachment in recordings" :key="attachment.id">
      <AudioChip
        class="bg-n-alpha-3 dark:bg-n-alpha-2 text-n-slate-12"
        :attachment="attachment"
      />
    </div>
  </div>
  <div v-if="files.length" :class="classToApply">
    <FileChip
      v-for="attachment in files"
      :key="attachment.id"
      :attachment="attachment"
    />
  </div>
  <div
    v-for="attachment in purgedAttachments"
    :key="attachment.id"
    class="flex flex-col gap-1 text-sm"
    data-attachment-purged
  >
    <span class="italic text-n-slate-11">
      {{ $t('CONVERSATION.ATTACHMENT_FILE_PURGED') }}
    </span>
    <p
      v-if="purgedDisplay(attachment).isCorrupted"
      class="italic text-n-slate-11"
      data-testid="purged-audio-transcript-fallback"
    >
      {{ $t('CONVERSATION.VOICE_CALL.TRANSCRIPT_UNAVAILABLE') }}
    </p>
    <p
      v-else-if="purgedDisplay(attachment).hasContent"
      class="whitespace-pre-wrap break-words text-n-slate-12"
    >
      {{ purgedDisplay(attachment).text }}
    </p>
  </div>
</template>

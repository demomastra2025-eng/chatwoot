<script setup>
import { computed, ref } from 'vue';
import { useI18n } from 'vue-i18n';
import { downloadFile } from '@chatwoot/utils';
import { useAlert } from 'dashboard/composables';
import { useAttachmentAvailability } from 'dashboard/composables/useAttachmentAvailability';

import { useMessageContext } from '../provider.js';
import BaseBubble from './Base.vue';
import BaseAttachmentBubble from './BaseAttachment.vue';
import PdfAttachmentCard from '../components/PdfAttachmentCard.vue';
import {
  getAttachmentExtension,
  getAttachmentFileName,
  isPdfAttachment,
} from '../helpers/pdfAttachment';
import FileIcon from 'next/icon/FileIcon.vue';
import Icon from 'next/icon/Icon.vue';

const { attachments } = useMessageContext();

const { t } = useI18n();
const attachment = computed(() => attachments.value[0]);
const { isPurged, refreshAfterMediaFailure } =
  useAttachmentAvailability(attachment);
const isDownloading = ref(false);

const url = computed(() => {
  return isPurged.value ? '' : attachment.value?.dataUrl;
});

const fileName = computed(() =>
  getAttachmentFileName(attachment.value, t('CONVERSATION.UNKNOWN_FILE_TYPE'))
);

const fileType = computed(() => getAttachmentExtension(attachment.value));

const isPdf = computed(() => isPdfAttachment(attachment.value));

const handleDownload = async () => {
  if (isPurged.value || !url.value) return;

  try {
    isDownloading.value = true;
    await downloadFile({
      url: url.value,
      type: attachment.value.fileType,
      extension: attachment.value.extension,
    });
  } catch {
    await refreshAfterMediaFailure();
    useAlert(t('GALLERY_VIEW.ERROR_DOWNLOADING'));
  } finally {
    isDownloading.value = false;
  }
};
</script>

<template>
  <BaseBubble
    v-if="isPurged"
    class="p-3 text-sm text-n-slate-11"
    data-bubble-name="attachment-unavailable"
  >
    <div class="flex items-center gap-1">
      <Icon icon="i-lucide-circle-off" />
      {{ t('COMPONENTS.MEDIA.LOADING_FAILED') }}
    </div>
  </BaseBubble>
  <BaseBubble
    v-else-if="isPdf"
    class="overflow-hidden p-2.5"
    data-bubble-name="file-pdf"
  >
    <PdfAttachmentCard
      :attachment="attachment"
      embedded
      :is-downloading="isDownloading"
      @download="handleDownload"
    />
  </BaseBubble>
  <BaseAttachmentBubble
    v-else
    icon="i-teenyicons-user-circle-solid"
    icon-bg-color="bg-n-alpha-3 dark:bg-n-alpha-white"
    sender-translation-key="CONVERSATION.SHARED_ATTACHMENT.FILE"
    :content="fileName"
    :action="{
      onClick: handleDownload,
      label: $t('CONVERSATION.DOWNLOAD'),
    }"
  >
    <template #icon>
      <FileIcon :file-type="fileType" class="size-4" />
    </template>
  </BaseAttachmentBubble>
</template>

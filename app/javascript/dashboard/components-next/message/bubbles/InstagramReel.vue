<script setup>
import { computed } from 'vue';
import { useI18n } from 'vue-i18n';
import BaseBubble from './Base.vue';
import Icon from 'next/icon/Icon.vue';
import MessageFormatter from 'shared/helpers/MessageFormatter.js';
import { useMessageContext } from '../provider.js';
import {
  getAttachmentDataUrl,
  getAttachmentExternalUrl,
  getInstagramEmbedInfo,
} from '../helpers/instagramReelHelper';

const { t } = useI18n();
const { attachments, content } = useMessageContext();

const attachment = computed(() => attachments.value?.[0] || {});
const embedInfo = computed(() => getInstagramEmbedInfo(attachment.value));

const fallbackOpenUrl = computed(() => {
  if (embedInfo.value?.openUrl) return embedInfo.value.openUrl;
  const candidate =
    getAttachmentExternalUrl(attachment.value) ||
    getAttachmentDataUrl(attachment.value);
  return /^https?:\/\//i.test(candidate) ? candidate : '';
});

const formattedContent = computed(() => {
  if (!content.value) return '';
  return new MessageFormatter(content.value).formattedMessage;
});

const mediaLabel = computed(() =>
  embedInfo.value?.kind === 'p'
    ? t('COMPONENTS.MEDIA.INSTAGRAM_POST')
    : t('COMPONENTS.MEDIA.INSTAGRAM_REELS')
);

const embedHeightClass = computed(() =>
  embedInfo.value?.kind === 'p' ? 'h-[460px]' : 'h-[540px] min-h-[480px]'
);
</script>

<template>
  <BaseBubble class="overflow-hidden p-2.5" data-bubble-name="ig-reel">
    <div
      v-if="formattedContent"
      v-dompurify-html="formattedContent"
      class="mb-2 text-sm text-n-slate-12"
    />

    <div
      v-if="embedInfo"
      data-testid="instagram-reel-embed-card"
      class="w-[328px] max-w-full overflow-hidden rounded-xl border border-n-weak bg-n-solid-1 dark:bg-n-solid-2"
    >
      <div
        class="w-full overflow-hidden bg-n-solid-1"
        :class="embedHeightClass"
      >
        <iframe
          data-testid="instagram-reel-iframe"
          class="block h-full w-full border-0"
          :title="mediaLabel"
          :src="embedInfo.embedUrl"
          loading="lazy"
          allow="encrypted-media; picture-in-picture; fullscreen"
          allowfullscreen
          referrerpolicy="strict-origin-when-cross-origin"
        />
      </div>

      <div
        class="flex items-center justify-between gap-2 border-t border-n-weak bg-n-solid-2 px-3 py-2"
      >
        <span
          class="inline-flex min-w-0 items-center gap-1.5 text-xs font-medium text-n-slate-11"
        >
          <Icon icon="i-lucide-instagram" class="size-3.5 shrink-0" />
          <span class="truncate">{{ mediaLabel }}</span>
        </span>
        <a
          data-testid="instagram-reel-open-link"
          :href="embedInfo.openUrl"
          target="_blank"
          rel="noopener noreferrer"
          class="inline-flex shrink-0 items-center gap-1 rounded-lg px-2 py-1 text-xs font-medium text-n-slate-12 transition-colors duration-150 hover:bg-n-alpha-2 active:scale-[0.97]"
        >
          <span>{{ t('COMPONENTS.MEDIA.OPEN_ON_INSTAGRAM') }}</span>
          <Icon icon="i-lucide-external-link" class="size-3.5" />
        </a>
      </div>
    </div>

    <div
      v-else
      class="flex flex-wrap items-center gap-2 rounded-lg bg-n-alpha-1 px-3 py-2.5 text-sm text-n-slate-11"
    >
      <Icon icon="i-lucide-circle-off" class="size-4 shrink-0" />
      <span>{{ t('COMPONENTS.MEDIA.LOADING_FAILED') }}</span>
      <a
        v-if="fallbackOpenUrl"
        data-testid="instagram-reel-open-link"
        :href="fallbackOpenUrl"
        target="_blank"
        rel="noopener noreferrer"
        class="inline-flex items-center gap-1 font-medium text-n-slate-12 underline underline-offset-2"
      >
        <span>{{ t('COMPONENTS.MEDIA.OPEN_ON_INSTAGRAM') }}</span>
        <Icon icon="i-lucide-external-link" class="size-3.5" />
      </a>
    </div>
  </BaseBubble>
</template>

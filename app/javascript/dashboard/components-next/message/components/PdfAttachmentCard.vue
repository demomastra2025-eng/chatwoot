<script setup>
import {
  computed,
  onBeforeUnmount,
  onMounted,
  ref,
  useTemplateRef,
  watch,
} from 'vue';
import { useI18n } from 'vue-i18n';

import NextButton from 'dashboard/components-next/button/Button.vue';
import FileIcon from 'next/icon/FileIcon.vue';
import Icon from 'next/icon/Icon.vue';
import Spinner from 'dashboard/components-next/spinner/Spinner.vue';
import PdfViewerModal from 'dashboard/components/widgets/conversation/components/PdfViewerModal.vue';
import {
  canLazyPreviewPdf,
  fetchPdfBytes,
  formatPdfFileSize,
  getAttachmentFileName,
  getAttachmentFileSize,
  getCachedPdfPreview,
  getPdfCacheKey,
  isAbortError,
  renderPdfFirstPageThumbnail,
  resolvePdfPreviewUrl,
  setCachedPdfPreview,
} from '../helpers/pdfAttachment';

const props = defineProps({
  attachment: {
    type: Object,
    required: true,
  },
  embedded: {
    type: Boolean,
    default: false,
  },
  isDownloading: {
    type: Boolean,
    default: false,
  },
  parsedText: {
    type: String,
    default: '',
  },
});

const emit = defineEmits(['download']);

const { t, locale } = useI18n();
const META_SEPARATOR = '·';
const cardRef = useTemplateRef('cardRef');

const showViewer = ref(false);
const previewState = ref('idle');
const thumbnailUrl = ref('');
const pageCount = ref(null);

let renderToken = 0;
let abortController = null;
let intersectionObserver = null;
let hasEnteredViewport = false;
let isUnmounted = false;

const fileName = computed(() =>
  getAttachmentFileName(
    props.attachment,
    t('CONVERSATION.PDF_VIEWER.DEFAULT_FILE_NAME')
  )
);

const sizeUnits = computed(() => ({
  B: t('CONVERSATION.PDF_VIEWER.SIZE_UNITS.B'),
  KB: t('CONVERSATION.PDF_VIEWER.SIZE_UNITS.KB'),
  MB: t('CONVERSATION.PDF_VIEWER.SIZE_UNITS.MB'),
  GB: t('CONVERSATION.PDF_VIEWER.SIZE_UNITS.GB'),
}));

const formattedFileSize = computed(() => {
  const bytes = getAttachmentFileSize(props.attachment);
  if (!bytes) return '';
  return formatPdfFileSize(bytes, {
    locale: locale.value,
    units: sizeUnits.value,
  });
});

const canAttemptPreview = computed(() => canLazyPreviewPdf(props.attachment));

const showPreviewRegion = computed(
  () => canAttemptPreview.value && previewState.value !== 'fallback'
);

const openPreviewAriaLabel = computed(() =>
  t('CONVERSATION.PDF_VIEWER.OPEN_PREVIEW_ARIA', { fileName: fileName.value })
);

const cancelPendingPreview = () => {
  renderToken += 1;
  abortController?.abort();
  abortController = null;
};

const disconnectObserver = () => {
  intersectionObserver?.disconnect();
  intersectionObserver = null;
};

const loadPreview = async () => {
  if (!canAttemptPreview.value || isUnmounted) {
    previewState.value = 'fallback';
    return;
  }

  const cacheKey = getPdfCacheKey(props.attachment);
  const cached = getCachedPdfPreview(cacheKey);
  if (cached) {
    thumbnailUrl.value = cached.thumbnailUrl;
    pageCount.value = cached.pageCount || null;
    previewState.value = 'ready';
    return;
  }

  const previewUrl = resolvePdfPreviewUrl(props.attachment);
  if (!previewUrl) {
    previewState.value = 'fallback';
    return;
  }

  cancelPendingPreview();
  const token = renderToken;
  abortController = new AbortController();
  previewState.value = 'loading';

  try {
    const bytes = await fetchPdfBytes(previewUrl, {
      signal: abortController.signal,
    });
    if (token !== renderToken || isUnmounted) return;

    const result = await renderPdfFirstPageThumbnail(bytes, {
      targetWidth: 420,
      signal: abortController.signal,
    });
    if (token !== renderToken || isUnmounted) return;

    thumbnailUrl.value = result.thumbnailUrl;
    pageCount.value = result.pageCount || null;
    previewState.value = 'ready';
    setCachedPdfPreview(cacheKey, result);
  } catch (error) {
    if (token !== renderToken || isUnmounted || isAbortError(error)) return;
    thumbnailUrl.value = '';
    previewState.value = 'fallback';
  }
};

const observeAndLoadPreview = () => {
  disconnectObserver();

  if (!canAttemptPreview.value) {
    previewState.value = 'fallback';
    return;
  }

  const cached = getCachedPdfPreview(getPdfCacheKey(props.attachment));
  if (cached) {
    thumbnailUrl.value = cached.thumbnailUrl;
    pageCount.value = cached.pageCount || null;
    previewState.value = 'ready';
    return;
  }

  if (hasEnteredViewport || typeof IntersectionObserver === 'undefined') {
    loadPreview();
    return;
  }

  if (!cardRef.value) return;

  intersectionObserver = new IntersectionObserver(
    entries => {
      const isVisible = entries.some(entry => entry.isIntersecting);
      if (!isVisible) return;
      hasEnteredViewport = true;
      disconnectObserver();
      loadPreview();
    },
    {
      rootMargin: '150px 0px',
      threshold: 0.01,
    }
  );
  intersectionObserver.observe(cardRef.value);
};

const openViewer = () => {
  showViewer.value = true;
};

const onViewerLoaded = ({ numPages }) => {
  if (numPages && !pageCount.value) {
    pageCount.value = numPages;
  }
};

watch(
  () => [
    props.attachment?.id,
    props.attachment?.dataUrl,
    props.attachment?.data_url,
    props.attachment?.fileSize,
    props.attachment?.file_size,
  ],
  () => {
    cancelPendingPreview();
    thumbnailUrl.value = '';
    pageCount.value = null;
    previewState.value = canAttemptPreview.value ? 'idle' : 'fallback';
    observeAndLoadPreview();
  }
);

onMounted(() => {
  observeAndLoadPreview();
});

onBeforeUnmount(() => {
  isUnmounted = true;
  disconnectObserver();
  cancelPendingPreview();
});
</script>

<template>
  <div
    ref="cardRef"
    data-testid="pdf-attachment-card"
    class="w-[17rem] max-w-full sm:w-[18rem]"
    :class="
      embedded
        ? 'flex flex-col gap-2'
        : 'overflow-hidden rounded-xl outline outline-1 -outline-offset-1 outline-n-weak bg-n-solid-2'
    "
  >
    <div
      v-if="showPreviewRegion"
      role="button"
      tabindex="0"
      :aria-label="openPreviewAriaLabel"
      data-testid="pdf-preview-surface"
      class="relative flex h-28 w-full cursor-pointer items-center justify-center overflow-hidden focus-visible:outline focus-visible:outline-2 focus-visible:-outline-offset-2 focus-visible:outline-n-brand"
      :class="
        embedded
          ? 'rounded-lg bg-n-alpha-2'
          : 'border-b border-n-weak bg-n-solid-1'
      "
      @click.stop.prevent="openViewer"
      @keydown.enter.stop.prevent="openViewer"
      @keydown.space.stop.prevent="openViewer"
    >
      <img
        v-if="previewState === 'ready' && thumbnailUrl"
        :src="thumbnailUrl"
        :alt="fileName"
        data-testid="pdf-preview-image"
        class="block h-full w-full object-cover object-top transition-opacity duration-200 ease-out motion-reduce:transition-none"
      />
      <div
        v-else
        data-testid="pdf-preview-loading"
        class="flex flex-col items-center justify-center gap-2 text-n-slate-11"
      >
        <Spinner v-if="previewState === 'loading'" :size="20" />
        <Icon v-else icon="i-lucide-file-text" class="size-6" />
      </div>
      <span
        v-if="pageCount"
        data-testid="pdf-page-count"
        class="pointer-events-none absolute bottom-1.5 right-1.5 rounded-md bg-n-black/60 px-1.5 py-0.5 text-[11px] font-medium leading-none text-white tabular-nums backdrop-blur-[2px]"
      >
        {{ t('CONVERSATION.PDF_VIEWER.PAGE_COUNT', { count: pageCount }) }}
      </span>
    </div>

    <div
      class="flex items-center gap-2"
      :class="embedded ? 'px-0.5' : 'px-2.5 py-2'"
    >
      <div
        role="button"
        tabindex="0"
        :aria-label="openPreviewAriaLabel"
        data-testid="pdf-footer-trigger"
        class="flex min-w-0 flex-1 cursor-pointer items-center gap-2 rounded-lg text-left transition-opacity duration-150 ease-out hover:opacity-80 focus-visible:outline focus-visible:outline-2 focus-visible:outline-n-brand"
        @click.stop.prevent="openViewer"
        @keydown.enter.stop.prevent="openViewer"
        @keydown.space.stop.prevent="openViewer"
      >
        <FileIcon file-type="pdf" class="size-6 shrink-0" />
        <div class="min-w-0 flex-1">
          <div
            data-testid="pdf-file-name"
            class="truncate text-[13px] font-medium leading-4 text-n-slate-12"
            :title="fileName"
          >
            {{ fileName }}
          </div>
          <div
            data-testid="pdf-file-meta"
            class="mt-0.5 flex items-center gap-x-1 truncate text-[11px] leading-4 text-n-slate-11 tabular-nums"
          >
            <span>{{ t('CONVERSATION.PDF_VIEWER.BADGE') }}</span>
            <template v-if="!showPreviewRegion && pageCount">
              <span>{{ META_SEPARATOR }}</span>
              <span data-testid="pdf-page-count">
                {{
                  t('CONVERSATION.PDF_VIEWER.PAGE_COUNT', { count: pageCount })
                }}
              </span>
            </template>
            <template v-if="formattedFileSize">
              <span>{{ META_SEPARATOR }}</span>
              <span data-testid="pdf-file-size">{{ formattedFileSize }}</span>
            </template>
          </div>
        </div>
      </div>

      <NextButton
        v-tooltip.top="t('CONVERSATION.DOWNLOAD')"
        type="button"
        variant="outline"
        color="slate"
        size="sm"
        icon="i-lucide-download"
        :is-loading="isDownloading"
        :disabled="isDownloading"
        :aria-label="t('CONVERSATION.DOWNLOAD')"
        class="shrink-0"
        data-testid="pdf-download-button"
        @click.stop.prevent="emit('download')"
      />
    </div>

    <div
      v-if="parsedText"
      class="max-h-32 overflow-y-auto whitespace-pre-wrap break-words border-t border-n-weak text-xs leading-5 text-n-slate-12"
      :class="embedded ? 'pt-2' : 'bg-n-alpha-1 px-3 py-2'"
    >
      {{ parsedText }}
    </div>

    <PdfViewerModal
      v-if="showViewer"
      v-model:show="showViewer"
      :attachment="attachment"
      :is-downloading="isDownloading"
      @download="emit('download')"
      @loaded="onViewerLoaded"
      @close="showViewer = false"
    />
  </div>
</template>

<script setup>
import {
  computed,
  nextTick,
  onBeforeUnmount,
  ref,
  useTemplateRef,
  watch,
} from 'vue';
import { useI18n } from 'vue-i18n';
import { useEventListener } from '@vueuse/core';

import NextButton from 'dashboard/components-next/button/Button.vue';
import FileIcon from 'next/icon/FileIcon.vue';
import Icon from 'next/icon/Icon.vue';
import Spinner from 'dashboard/components-next/spinner/Spinner.vue';
import Banner from 'dashboard/components-next/banner/Banner.vue';
import TeleportWithDirection from 'dashboard/components-next/TeleportWithDirection.vue';
import {
  fetchPdfBytes,
  formatPdfFileSize,
  getAttachmentFileName,
  getAttachmentFileSize,
  isAbortError,
  isPasswordPdfError,
  isPayloadTooLargeError,
  loadPdfJs,
  renderPdfPageToCanvas,
  resolvePdfPreviewUrl,
} from 'dashboard/components-next/message/helpers/pdfAttachment';

const props = defineProps({
  attachment: {
    type: Object,
    required: true,
  },
  isDownloading: {
    type: Boolean,
    default: false,
  },
});

const emit = defineEmits(['close', 'download', 'loaded']);
const show = defineModel('show', { type: Boolean, default: false });

const MIN_SCALE = 0.25;
const MIN_FIT_SCALE = 0.05;
const MAX_FIT_SCALE = 2.5;
const MAX_SCALE = 3;
const ZOOM_STEP = 0.25;
const DEFAULT_PAGE_WIDTH = 612;
const DEFAULT_PAGE_HEIGHT = 792;
const MAX_RENDER_DISTANCE = 2;
const SCROLL_BOUNDARY_THRESHOLD = 2;
const PROGRAMMATIC_SCROLL_INITIAL_MS = 350;
const PROGRAMMATIC_SCROLL_SETTLE_MS = 150;
const PROGRAMMATIC_SCROLL_MAX_MS = 1200;

const { t, locale } = useI18n();
const META_SEPARATOR = '·';
const scrollContainerRef = useTemplateRef('scrollContainerRef');

const isLoading = ref(false);
const hasError = ref(false);
const isPasswordProtected = ref(false);
const isTooLarge = ref(false);
const totalPages = ref(0);
const currentPage = ref(1);
const zoomMode = ref('fit-width');
const manualScale = ref(1);
const containerWidth = ref(720);
const basePageWidth = ref(DEFAULT_PAGE_WIDTH);
const basePageHeight = ref(DEFAULT_PAGE_HEIGHT);
const pageDimensions = ref({});
const renderedPages = ref(new Set());
const pageErrors = ref(new Set());

let loadToken = 0;
let pageRenderSeq = 0;
let abortController = null;
let pdfDoc = null;
let pageObserver = null;
let resizeObserver = null;
let isUnmounted = false;
let isDocumentReady = false;
let isScrollLocked = false;
let savedScrollStyles = null;
let programmaticScrollTarget = null;
let programmaticScrollTimer = null;
let programmaticScrollMaxTimer = null;

const activeRenderTasks = new Map();
const lastRenderPromises = new Map();
const pageRenderTokens = new Map();
const inFlightPages = new Set();
const pageSlotElements = new Map();
const pageCanvasElements = new Map();
const visiblePages = new Set();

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

const viewerAriaLabel = computed(() =>
  t('CONVERSATION.PDF_VIEWER.VIEWER_ARIA', { fileName: fileName.value })
);

const availableFitWidth = computed(() =>
  Math.max(120, Math.floor(containerWidth.value - 32))
);

const getPageDimensions = pageNum =>
  pageDimensions.value[pageNum] || {
    width: basePageWidth.value,
    height: basePageHeight.value,
  };

const getFitScaleForWidth = pageWidth => {
  const width = pageWidth || DEFAULT_PAGE_WIDTH;
  const ratio = Math.floor((availableFitWidth.value / width) * 1000) / 1000;
  return Math.max(MIN_FIT_SCALE, Math.min(MAX_FIT_SCALE, ratio));
};

const getPageScale = pageNum => {
  if (zoomMode.value !== 'fit-width') {
    return manualScale.value;
  }
  return getFitScaleForWidth(getPageDimensions(pageNum).width);
};

const effectiveScale = computed(() =>
  zoomMode.value === 'fit-width'
    ? getPageScale(currentPage.value)
    : manualScale.value
);

const renderScaleKey = computed(() =>
  zoomMode.value === 'fit-width'
    ? `fit:${availableFitWidth.value}`
    : `manual:${manualScale.value}`
);

const zoomPercent = computed(() => Math.round(effectiveScale.value * 100));

const pageNumbers = computed(() =>
  Array.from({ length: totalPages.value }, (_, index) => index + 1)
);

const errorBannerColor = computed(() =>
  isPasswordProtected.value || isTooLarge.value ? 'amber' : 'ruby'
);

const errorBannerMessage = computed(() => {
  if (isPasswordProtected.value) {
    return t('CONVERSATION.PDF_VIEWER.PASSWORD_PROTECTED_ERROR');
  }
  if (isTooLarge.value) {
    return t('CONVERSATION.PDF_VIEWER.TOO_LARGE_ERROR');
  }
  return t('CONVERSATION.PDF_VIEWER.LOAD_ERROR');
});

const canRetryDocument = computed(
  () => !isPasswordProtected.value && !isTooLarge.value
);

const getPageSlotStyle = pageNum => {
  const dims = getPageDimensions(pageNum);
  const scale = getPageScale(pageNum);
  return {
    width: `${Math.floor(dims.width * scale)}px`,
    height: `${Math.floor(dims.height * scale)}px`,
  };
};

const clearProgrammaticScroll = () => {
  programmaticScrollTarget = null;
  if (programmaticScrollTimer) {
    clearTimeout(programmaticScrollTimer);
    programmaticScrollTimer = null;
  }
  if (programmaticScrollMaxTimer) {
    clearTimeout(programmaticScrollMaxTimer);
    programmaticScrollMaxTimer = null;
  }
};

const startProgrammaticScroll = targetPage => {
  clearProgrammaticScroll();
  programmaticScrollTarget = targetPage;
  programmaticScrollTimer = setTimeout(
    clearProgrammaticScroll,
    PROGRAMMATIC_SCROLL_INITIAL_MS
  );
  programmaticScrollMaxTimer = setTimeout(
    clearProgrammaticScroll,
    PROGRAMMATIC_SCROLL_MAX_MS
  );
};

const lockBodyScroll = () => {
  if (isScrollLocked || typeof document === 'undefined') return;
  const html = document.documentElement;
  const { body } = document;
  savedScrollStyles = {
    htmlOverflow: html.style.overflow,
    htmlOverscroll: html.style.overscrollBehavior,
    bodyOverflow: body.style.overflow,
    bodyOverscroll: body.style.overscrollBehavior,
  };
  html.style.overflow = 'hidden';
  html.style.overscrollBehavior = 'none';
  body.style.overflow = 'hidden';
  body.style.overscrollBehavior = 'none';
  isScrollLocked = true;
};

const unlockBodyScroll = () => {
  if (!isScrollLocked || typeof document === 'undefined') return;
  const html = document.documentElement;
  const { body } = document;
  if (savedScrollStyles) {
    html.style.overflow = savedScrollStyles.htmlOverflow;
    html.style.overscrollBehavior = savedScrollStyles.htmlOverscroll;
    body.style.overflow = savedScrollStyles.bodyOverflow;
    body.style.overscrollBehavior = savedScrollStyles.bodyOverscroll;
  }
  savedScrollStyles = null;
  isScrollLocked = false;
};

const cancelAllRenderTasks = () => {
  pageRenderSeq += 1;
  pageRenderTokens.clear();
  inFlightPages.clear();
  activeRenderTasks.forEach(task => {
    try {
      task.cancel?.();
    } catch {
      // Ignore cancel errors on finished tasks
    }
  });
  activeRenderTasks.clear();
};

const resetCanvasBuffer = canvas => {
  if (!canvas) return;
  canvas.width = 0;
  canvas.height = 0;
  canvas.style.width = '';
  canvas.style.height = '';
};

const clearAllCanvases = () => {
  pageCanvasElements.forEach(canvas => {
    resetCanvasBuffer(canvas);
  });
  renderedPages.value = new Set();
  pageErrors.value = new Set();
};

const disconnectObservers = () => {
  pageObserver?.disconnect();
  pageObserver = null;
  resizeObserver?.disconnect();
  resizeObserver = null;
  visiblePages.clear();
};

const cleanupDocument = async () => {
  isDocumentReady = false;
  loadToken += 1;
  clearProgrammaticScroll();
  abortController?.abort();
  abortController = null;
  disconnectObservers();
  cancelAllRenderTasks();
  clearAllCanvases();
  lastRenderPromises.clear();
  pageDimensions.value = {};

  const docToDestroy = pdfDoc;
  pdfDoc = null;
  if (docToDestroy) {
    try {
      await docToDestroy.destroy?.();
    } catch {
      // Ignore already destroyed document proxy
    }
  }
};

const releaseDistantCanvases = centerPage => {
  const nextRendered = new Set(renderedPages.value);
  const nextErrors = new Set(pageErrors.value);
  let renderedChanged = false;
  let errorsChanged = false;

  const candidatePages = new Set([
    ...renderedPages.value,
    ...pageErrors.value,
    ...activeRenderTasks.keys(),
    ...inFlightPages,
  ]);

  candidatePages.forEach(pageNum => {
    if (Math.abs(pageNum - centerPage) <= MAX_RENDER_DISTANCE) return;

    pageRenderTokens.delete(pageNum);
    inFlightPages.delete(pageNum);

    const activeTask = activeRenderTasks.get(pageNum);
    if (activeTask) {
      try {
        activeTask.cancel?.();
      } catch {
        // Ignore cancellation error
      }
      activeRenderTasks.delete(pageNum);
    }

    resetCanvasBuffer(pageCanvasElements.get(pageNum));

    if (nextRendered.delete(pageNum)) {
      renderedChanged = true;
    }
    if (nextErrors.delete(pageNum)) {
      errorsChanged = true;
    }
  });

  if (renderedChanged) {
    renderedPages.value = nextRendered;
  }
  if (errorsChanged) {
    pageErrors.value = nextErrors;
  }
};

const renderPage = async (pageNum, expectedToken) => {
  if (!pdfDoc || expectedToken !== loadToken || isUnmounted) return;
  const canvas = pageCanvasElements.get(pageNum);
  if (!canvas) return;

  pageRenderSeq += 1;
  const mySeq = pageRenderSeq;
  pageRenderTokens.set(pageNum, mySeq);
  inFlightPages.add(pageNum);

  if (pageErrors.value.has(pageNum)) {
    const clearedErrors = new Set(pageErrors.value);
    clearedErrors.delete(pageNum);
    pageErrors.value = clearedErrors;
  }

  const existingTask = activeRenderTasks.get(pageNum);
  if (existingTask) {
    try {
      existingTask.cancel?.();
    } catch {
      // Ignore cancellation error
    }
    if (activeRenderTasks.get(pageNum) === existingTask) {
      activeRenderTasks.delete(pageNum);
    }
  }

  const pendingPromise = lastRenderPromises.get(pageNum);
  if (pendingPromise) {
    try {
      await pendingPromise;
    } catch {
      // Wait for previous canvas render task to finish cancelling
    }
  }

  if (
    !pdfDoc ||
    expectedToken !== loadToken ||
    isUnmounted ||
    pageRenderTokens.get(pageNum) !== mySeq
  ) {
    return;
  }

  let page = null;
  let renderTask = null;
  let renderPromise = null;

  try {
    page = await pdfDoc.getPage(pageNum);
    if (
      !pdfDoc ||
      expectedToken !== loadToken ||
      isUnmounted ||
      pageRenderTokens.get(pageNum) !== mySeq
    ) {
      return;
    }

    const unscaledViewport = page.getViewport({ scale: 1 });
    if (unscaledViewport?.width && unscaledViewport?.height) {
      const existingDims = pageDimensions.value[pageNum];
      if (
        !existingDims ||
        existingDims.width !== unscaledViewport.width ||
        existingDims.height !== unscaledViewport.height
      ) {
        pageDimensions.value = {
          ...pageDimensions.value,
          [pageNum]: {
            width: unscaledViewport.width,
            height: unscaledViewport.height,
          },
        };
      }
    }

    const activeBeforeRender = activeRenderTasks.get(pageNum);
    if (activeBeforeRender) {
      try {
        activeBeforeRender.cancel?.();
      } catch {
        // Ignore cancellation error
      }
      if (activeRenderTasks.get(pageNum) === activeBeforeRender) {
        activeRenderTasks.delete(pageNum);
      }
      const priorPromise = lastRenderPromises.get(pageNum);
      if (priorPromise) {
        try {
          await priorPromise;
        } catch {
          // Ignore prior cancellation rejection
        }
      }
      if (
        !pdfDoc ||
        expectedToken !== loadToken ||
        isUnmounted ||
        pageRenderTokens.get(pageNum) !== mySeq
      ) {
        return;
      }
    }

    const dpr =
      typeof window !== 'undefined'
        ? Math.min(window.devicePixelRatio || 1, 3)
        : 1;
    renderTask = renderPdfPageToCanvas(page, canvas, {
      scale: getPageScale(pageNum),
      devicePixelRatio: dpr,
    });
    renderPromise = Promise.resolve(renderTask.promise);
    activeRenderTasks.set(pageNum, renderTask);
    lastRenderPromises.set(pageNum, renderPromise);

    await renderPromise;

    if (
      expectedToken !== loadToken ||
      isUnmounted ||
      pageRenderTokens.get(pageNum) !== mySeq
    ) {
      return;
    }

    const updated = new Set(renderedPages.value);
    updated.add(pageNum);
    renderedPages.value = updated;
    releaseDistantCanvases(currentPage.value);
  } catch (error) {
    if (
      error?.name === 'RenderingCancelledException' ||
      expectedToken !== loadToken ||
      isUnmounted ||
      pageRenderTokens.get(pageNum) !== mySeq
    ) {
      return;
    }
    const nextErrors = new Set(pageErrors.value);
    nextErrors.add(pageNum);
    pageErrors.value = nextErrors;
  } finally {
    if (renderTask && activeRenderTasks.get(pageNum) === renderTask) {
      activeRenderTasks.delete(pageNum);
    }
    if (renderPromise && lastRenderPromises.get(pageNum) === renderPromise) {
      lastRenderPromises.delete(pageNum);
    }
    if (pageRenderTokens.get(pageNum) === mySeq) {
      inFlightPages.delete(pageNum);
    }
    page?.cleanup?.();
  }
};

const renderVisiblePages = () => {
  const token = loadToken;
  if (!pdfDoc || !totalPages.value) return;

  const targets = new Set();
  visiblePages.forEach(pageNum => {
    if (Math.abs(pageNum - currentPage.value) <= MAX_RENDER_DISTANCE) {
      targets.add(pageNum);
    }
  });

  if (!targets.size) {
    targets.add(currentPage.value);
    if (currentPage.value + 1 <= totalPages.value) {
      targets.add(currentPage.value + 1);
    }
  }

  targets.forEach(pageNum => {
    renderPage(pageNum, token);
  });
  releaseDistantCanvases(currentPage.value);
};

const getContainerInnerWidth = container => {
  if (!container || container.clientWidth <= 0) return 0;
  if (typeof window === 'undefined' || !window.getComputedStyle) {
    return container.clientWidth;
  }
  const style = window.getComputedStyle(container);
  const paddingLeft = Number.parseFloat(style.paddingLeft) || 0;
  const paddingRight = Number.parseFloat(style.paddingRight) || 0;
  return Math.max(0, container.clientWidth - paddingLeft - paddingRight);
};

const findClosestPageToFocusY = container => {
  const containerRect = container.getBoundingClientRect();
  const focusY = containerRect.top + containerRect.height * 0.3;
  let closestPage = currentPage.value;
  let smallestDistance = Number.POSITIVE_INFINITY;

  pageSlotElements.forEach((element, pageNum) => {
    if (!element) return;
    const rect = element.getBoundingClientRect();
    const center = rect.top + rect.height / 2;
    const distance = Math.abs(center - focusY);
    if (distance < smallestDistance) {
      smallestDistance = distance;
      closestPage = pageNum;
    }
  });

  return closestPage;
};

const updateCurrentPageFromScroll = () => {
  if (programmaticScrollTarget !== null) return;
  const container = scrollContainerRef.value;
  if (!container || !totalPages.value) return;

  let closestPage = currentPage.value;

  if (container.clientHeight > 0 && container.scrollHeight > 0) {
    if (container.scrollTop <= SCROLL_BOUNDARY_THRESHOLD) {
      closestPage = 1;
    } else if (
      container.scrollTop + container.clientHeight >=
      container.scrollHeight - SCROLL_BOUNDARY_THRESHOLD
    ) {
      closestPage = totalPages.value;
    } else {
      closestPage = findClosestPageToFocusY(container);
    }
  } else {
    closestPage = findClosestPageToFocusY(container);
  }

  if (closestPage !== currentPage.value) {
    currentPage.value = closestPage;
    releaseDistantCanvases(closestPage);
  }
};

const onContainerScroll = () => {
  if (programmaticScrollTarget !== null) {
    if (programmaticScrollTimer) {
      clearTimeout(programmaticScrollTimer);
    }
    programmaticScrollTimer = setTimeout(
      clearProgrammaticScroll,
      PROGRAMMATIC_SCROLL_SETTLE_MS
    );
    return;
  }
  updateCurrentPageFromScroll();
};

const setupObservers = () => {
  disconnectObservers();
  const container = scrollContainerRef.value;
  if (!container) return;

  const innerWidth = getContainerInnerWidth(container);
  if (innerWidth > 0) {
    containerWidth.value = innerWidth;
  }

  if (typeof ResizeObserver !== 'undefined') {
    resizeObserver = new ResizeObserver(entries => {
      const width = entries[0]?.contentRect?.width;
      if (width && Math.abs(width - containerWidth.value) > 8) {
        containerWidth.value = width;
      }
    });
    resizeObserver.observe(container);
  }

  if (typeof IntersectionObserver !== 'undefined') {
    const token = loadToken;
    pageObserver = new IntersectionObserver(
      entries => {
        entries.forEach(entry => {
          const pageNum = Number(entry.target.dataset.pdfPage);
          if (!pageNum) return;
          if (entry.isIntersecting) {
            visiblePages.add(pageNum);
            if (
              !renderedPages.value.has(pageNum) &&
              !inFlightPages.has(pageNum) &&
              !pageErrors.value.has(pageNum) &&
              Math.abs(pageNum - currentPage.value) <= MAX_RENDER_DISTANCE
            ) {
              renderPage(pageNum, token);
            }
          } else {
            visiblePages.delete(pageNum);
          }
        });
        updateCurrentPageFromScroll();
      },
      {
        root: container,
        rootMargin: '400px 0px',
        threshold: 0.01,
      }
    );

    pageSlotElements.forEach(element => {
      if (element) pageObserver.observe(element);
    });
  } else {
    renderVisiblePages();
  }
};

const setPageSlotRef = (pageNum, el) => {
  if (el) {
    pageSlotElements.set(pageNum, el);
  } else {
    pageSlotElements.delete(pageNum);
  }
};

const setPageCanvasRef = (pageNum, el) => {
  if (el) {
    pageCanvasElements.set(pageNum, el);
  } else {
    pageCanvasElements.delete(pageNum);
  }
};

const loadDocument = async () => {
  await cleanupDocument();
  if (!show.value || isUnmounted) return;

  const token = loadToken;
  const previewUrl = resolvePdfPreviewUrl(props.attachment);
  if (!previewUrl) {
    hasError.value = true;
    return;
  }

  isLoading.value = true;
  hasError.value = false;
  isPasswordProtected.value = false;
  isTooLarge.value = false;
  totalPages.value = 0;
  currentPage.value = 1;
  zoomMode.value = 'fit-width';

  abortController = new AbortController();
  let loadingTask = null;

  try {
    const bytes = await fetchPdfBytes(previewUrl, {
      signal: abortController.signal,
    });
    if (token !== loadToken || isUnmounted) return;

    const pdfjsLib = await loadPdfJs();
    if (token !== loadToken || isUnmounted) return;

    loadingTask = pdfjsLib.getDocument({
      data: bytes,
      isEvalSupported: false,
      useSystemFonts: true,
    });

    const doc = await loadingTask.promise;
    if (token !== loadToken || isUnmounted) {
      await doc.destroy?.();
      return;
    }

    pdfDoc = doc;
    totalPages.value = doc.numPages || 0;
    emit('loaded', { numPages: totalPages.value });

    if (totalPages.value > 0) {
      const firstPage = await doc.getPage(1);
      if (token !== loadToken || isUnmounted) {
        firstPage.cleanup?.();
        return;
      }
      const viewport = firstPage.getViewport({ scale: 1 });
      basePageWidth.value = viewport.width || DEFAULT_PAGE_WIDTH;
      basePageHeight.value = viewport.height || DEFAULT_PAGE_HEIGHT;
      pageDimensions.value = {
        1: {
          width: basePageWidth.value,
          height: basePageHeight.value,
        },
      };
      firstPage.cleanup?.();
    }

    isLoading.value = false;
    nextTick(() => {
      if (token !== loadToken || isUnmounted) return;
      if (scrollContainerRef.value) {
        scrollContainerRef.value.scrollTop = 0;
        scrollContainerRef.value.scrollLeft = 0;
      }
      isDocumentReady = true;
      setupObservers();
      if (
        typeof IntersectionObserver !== 'undefined' &&
        totalPages.value > 0 &&
        !renderedPages.value.has(1) &&
        !inFlightPages.has(1)
      ) {
        renderPage(1, token);
      }
    });
  } catch (error) {
    if (token !== loadToken || isUnmounted || isAbortError(error)) return;
    isLoading.value = false;
    hasError.value = true;
    isPasswordProtected.value = isPasswordPdfError(error);
    isTooLarge.value = isPayloadTooLargeError(error);
  } finally {
    if (token !== loadToken && loadingTask) {
      try {
        loadingTask.destroy?.();
      } catch {
        // Ignore cleanup errors
      }
    }
  }
};

const goToPage = pageNum => {
  if (!totalPages.value) return;
  const clamped = Math.max(1, Math.min(totalPages.value, pageNum));
  currentPage.value = clamped;
  releaseDistantCanvases(clamped);
  startProgrammaticScroll(clamped);

  const slotEl = pageSlotElements.get(clamped);
  const prefersReducedMotion =
    typeof window !== 'undefined' &&
    window.matchMedia?.('(prefers-reduced-motion: reduce)')?.matches;

  slotEl?.scrollIntoView?.({
    behavior: prefersReducedMotion ? 'auto' : 'smooth',
    block: 'start',
  });

  if (!renderedPages.value.has(clamped) && !inFlightPages.has(clamped)) {
    renderPage(clamped, loadToken);
  }
};

const onPrevPage = () => goToPage(currentPage.value - 1);
const onNextPage = () => goToPage(currentPage.value + 1);

const onZoomIn = () => {
  const nextScale = Math.min(
    MAX_SCALE,
    Number((effectiveScale.value + ZOOM_STEP).toFixed(2))
  );
  zoomMode.value = 'manual';
  manualScale.value = nextScale;
};

const onZoomOut = () => {
  const nextScale = Math.max(
    MIN_SCALE,
    Number((effectiveScale.value - ZOOM_STEP).toFixed(2))
  );
  zoomMode.value = 'manual';
  manualScale.value = nextScale;
};

const onFitWidth = () => {
  zoomMode.value = 'fit-width';
  if (scrollContainerRef.value) {
    scrollContainerRef.value.scrollLeft = 0;
  }
};

const onRetryPage = pageNum => {
  renderPage(pageNum, loadToken);
};

const onClose = () => {
  show.value = false;
  emit('close');
};

watch(renderScaleKey, () => {
  if (!pdfDoc || !totalPages.value || !isDocumentReady) return;
  cancelAllRenderTasks();
  clearAllCanvases();
  nextTick(() => {
    renderVisiblePages();
  });
});

watch(
  [
    show,
    () => props.attachment?.id,
    () => props.attachment?.dataUrl,
    () => props.attachment?.data_url,
  ],
  ([visible]) => {
    if (visible) {
      lockBodyScroll();
      loadDocument();
    } else {
      unlockBodyScroll();
      cleanupDocument();
    }
  },
  { immediate: true }
);

useEventListener(document, 'keydown', event => {
  if (!show.value) return;

  if (event.key === 'Escape') {
    event.preventDefault();
    onClose();
    return;
  }

  if (event.ctrlKey || event.metaKey || event.altKey) return;

  if (['ArrowUp', 'ArrowDown', 'Home', 'End', ' '].includes(event.key)) {
    clearProgrammaticScroll();
  }

  if (event.key === 'ArrowLeft' || event.key === 'PageUp') {
    event.preventDefault();
    onPrevPage();
    return;
  }
  if (event.key === 'ArrowRight' || event.key === 'PageDown') {
    event.preventDefault();
    onNextPage();
    return;
  }
  if (event.key === '+' || event.key === '=') {
    event.preventDefault();
    onZoomIn();
    return;
  }
  if (event.key === '-') {
    event.preventDefault();
    onZoomOut();
    return;
  }
  if (event.key === '0') {
    event.preventDefault();
    onFitWidth();
  }
});

onBeforeUnmount(() => {
  isUnmounted = true;
  unlockBodyScroll();
  cleanupDocument();
});
</script>

<template>
  <TeleportWithDirection to="body">
    <woot-modal
      v-model:show="show"
      full-width
      :show-close-button="false"
      :aria-label="viewerAriaLabel"
      @close="onClose"
    >
      <div
        data-testid="pdf-viewer-modal"
        class="flex h-[100dvh] w-full flex-col overflow-hidden bg-n-background select-none"
      >
        <header
          class="pdf-viewer-header z-10 flex min-h-14 w-full shrink-0 items-center justify-between gap-3 border-b border-n-weak bg-n-background py-2"
          @touchmove.prevent
        >
          <div class="flex min-w-0 flex-1 items-center gap-2.5">
            <FileIcon file-type="pdf" class="size-6 shrink-0" />
            <div class="min-w-0 flex-1">
              <h3
                class="m-0 truncate text-sm font-medium leading-5 text-n-slate-12 sm:text-base"
                :title="fileName"
              >
                {{ fileName }}
              </h3>
              <div
                v-if="formattedFileSize || totalPages"
                class="flex items-center gap-1.5 text-xs text-n-slate-11 tabular-nums"
              >
                <span>{{ t('CONVERSATION.PDF_VIEWER.BADGE') }}</span>
                <template v-if="totalPages">
                  <span>{{ META_SEPARATOR }}</span>
                  <span>
                    {{
                      t('CONVERSATION.PDF_VIEWER.PAGE_COUNT', {
                        count: totalPages,
                      })
                    }}
                  </span>
                </template>
                <template v-if="formattedFileSize">
                  <span>{{ META_SEPARATOR }}</span>
                  <span>{{ formattedFileSize }}</span>
                </template>
              </div>
            </div>
          </div>

          <div class="flex shrink-0 items-center gap-1 sm:gap-2">
            <NextButton
              v-tooltip.top="{
                content: t('CONVERSATION.DOWNLOAD'),
                triggers: ['hover'],
              }"
              type="button"
              variant="ghost"
              color="slate"
              size="sm"
              icon="i-lucide-download"
              :aria-label="t('CONVERSATION.DOWNLOAD')"
              :is-loading="isDownloading"
              :disabled="isDownloading"
              data-testid="pdf-viewer-download"
              @click="emit('download')"
            />
            <NextButton
              v-tooltip.top="{
                content: t('CONVERSATION.PDF_VIEWER.CLOSE'),
                triggers: ['hover'],
              }"
              type="button"
              variant="ghost"
              color="slate"
              size="sm"
              icon="i-lucide-x"
              autofocus
              :aria-label="t('CONVERSATION.PDF_VIEWER.CLOSE')"
              data-testid="pdf-viewer-close"
              @click="onClose"
            />
          </div>
        </header>

        <main
          ref="scrollContainerRef"
          data-testid="pdf-viewer-backdrop"
          class="flex-1 min-h-0 overflow-auto overscroll-contain bg-n-solid-1 px-3 py-4 sm:px-6"
          @scroll.passive="onContainerScroll"
          @scrollend="clearProgrammaticScroll"
          @wheel.passive="clearProgrammaticScroll"
          @touchstart.passive="clearProgrammaticScroll"
          @pointerdown.passive="clearProgrammaticScroll"
          @click.self="onClose"
        >
          <div
            v-if="isLoading"
            data-testid="pdf-viewer-loading"
            class="flex h-full min-h-48 flex-col items-center justify-center gap-3 text-sm text-n-slate-11"
            @click.self="onClose"
          >
            <Spinner :size="28" class="text-n-slate-11" />
            <span>{{ t('CONVERSATION.PDF_VIEWER.LOADING') }}</span>
          </div>

          <div
            v-else-if="hasError"
            data-testid="pdf-viewer-error"
            class="mx-auto flex h-full max-w-md flex-col items-center justify-center gap-3"
            @click.self="onClose"
          >
            <Banner
              :color="errorBannerColor"
              :action-label="t('CONVERSATION.DOWNLOAD')"
              class="w-full"
              @action="emit('download')"
            >
              {{ errorBannerMessage }}
            </Banner>
            <NextButton
              v-if="canRetryDocument"
              type="button"
              variant="outline"
              color="slate"
              size="sm"
              icon="i-lucide-rotate-cw"
              :label="t('CONVERSATION.PDF_VIEWER.RETRY')"
              data-testid="pdf-viewer-retry"
              @click="loadDocument"
            />
          </div>

          <div
            v-else
            data-testid="pdf-viewer-pages"
            class="flex min-w-full w-max flex-col gap-4"
            @click.self="onClose"
          >
            <div
              v-for="pageNum in pageNumbers"
              :key="pageNum"
              :ref="el => setPageSlotRef(pageNum, el)"
              :data-pdf-page="pageNum"
              :style="getPageSlotStyle(pageNum)"
              class="relative mx-auto flex shrink-0 items-center justify-center overflow-hidden rounded-lg outline outline-1 -outline-offset-1 outline-n-weak bg-n-solid-2"
            >
              <canvas
                :ref="el => setPageCanvasRef(pageNum, el)"
                class="block"
              />
              <div
                v-if="pageErrors.has(pageNum)"
                data-testid="pdf-page-error"
                class="absolute inset-0 flex flex-col items-center justify-center gap-2 bg-n-solid-2 p-4 text-center text-sm text-n-slate-11"
              >
                <Icon
                  icon="i-lucide-alert-circle"
                  class="size-5 text-n-ruby-11"
                />
                <span>{{
                  t('CONVERSATION.PDF_VIEWER.PAGE_RENDER_ERROR')
                }}</span>
                <NextButton
                  type="button"
                  variant="outline"
                  color="slate"
                  size="sm"
                  icon="i-lucide-rotate-cw"
                  :label="t('CONVERSATION.PDF_VIEWER.RETRY')"
                  data-testid="pdf-page-retry"
                  @click.stop="onRetryPage(pageNum)"
                />
              </div>
              <div
                v-else-if="!renderedPages.has(pageNum)"
                data-testid="pdf-page-spinner"
                class="pointer-events-none absolute inset-0 flex items-center justify-center"
              >
                <Spinner :size="20" class="text-n-slate-11" />
              </div>
            </div>
          </div>
        </main>

        <footer
          v-if="!hasError && totalPages > 0"
          class="pdf-viewer-footer z-10 flex shrink-0 flex-wrap items-center justify-center gap-2 border-t border-n-weak bg-n-background py-2 sm:gap-4"
          @touchmove.prevent
        >
          <div class="flex items-center gap-1.5">
            <NextButton
              v-tooltip.top="t('CONVERSATION.PDF_VIEWER.PREV_PAGE')"
              type="button"
              variant="ghost"
              color="slate"
              size="sm"
              icon="i-lucide-chevron-left"
              :aria-label="t('CONVERSATION.PDF_VIEWER.PREV_PAGE')"
              :disabled="currentPage <= 1"
              data-testid="pdf-viewer-prev"
              @click="onPrevPage"
            />
            <div
              data-testid="pdf-viewer-page-indicator"
              class="flex items-center justify-center rounded-md bg-n-slate-3 px-3 py-1 text-xs font-medium text-n-slate-12 tabular-nums sm:text-sm"
            >
              {{
                t('CONVERSATION.PDF_VIEWER.PAGE_INDICATOR', {
                  current: currentPage,
                  total: totalPages,
                })
              }}
            </div>
            <NextButton
              v-tooltip.top="t('CONVERSATION.PDF_VIEWER.NEXT_PAGE')"
              type="button"
              variant="ghost"
              color="slate"
              size="sm"
              icon="i-lucide-chevron-right"
              :aria-label="t('CONVERSATION.PDF_VIEWER.NEXT_PAGE')"
              :disabled="currentPage >= totalPages"
              data-testid="pdf-viewer-next"
              @click="onNextPage"
            />
          </div>

          <div class="flex items-center gap-1">
            <NextButton
              v-tooltip.top="t('CONVERSATION.PDF_VIEWER.ZOOM_OUT')"
              type="button"
              variant="ghost"
              color="slate"
              size="sm"
              icon="i-lucide-zoom-out"
              :aria-label="t('CONVERSATION.PDF_VIEWER.ZOOM_OUT')"
              :disabled="effectiveScale <= MIN_SCALE"
              data-testid="pdf-viewer-zoom-out"
              @click="onZoomOut"
            />
            <span
              data-testid="pdf-viewer-zoom-level"
              class="min-w-11 text-center text-xs font-medium text-n-slate-11 tabular-nums"
            >
              {{ `${zoomPercent}%` }}
            </span>
            <NextButton
              v-tooltip.top="t('CONVERSATION.PDF_VIEWER.ZOOM_IN')"
              type="button"
              variant="ghost"
              color="slate"
              size="sm"
              icon="i-lucide-zoom-in"
              :aria-label="t('CONVERSATION.PDF_VIEWER.ZOOM_IN')"
              :disabled="effectiveScale >= MAX_SCALE"
              data-testid="pdf-viewer-zoom-in"
              @click="onZoomIn"
            />
            <NextButton
              type="button"
              :variant="zoomMode === 'fit-width' ? 'outline' : 'ghost'"
              color="slate"
              size="sm"
              icon="i-lucide-maximize-2"
              :label="t('CONVERSATION.PDF_VIEWER.FIT_WIDTH')"
              :aria-label="t('CONVERSATION.PDF_VIEWER.FIT_WIDTH')"
              :aria-pressed="zoomMode === 'fit-width'"
              data-testid="pdf-viewer-fit-width"
              @click="onFitWidth"
            />
          </div>
        </footer>
      </div>
    </woot-modal>
  </TeleportWithDirection>
</template>

<style scoped>
.pdf-viewer-header {
  padding-top: max(0.5rem, env(safe-area-inset-top, 0px));
  padding-left: max(0.75rem, env(safe-area-inset-left, 0px));
  padding-right: max(0.75rem, env(safe-area-inset-right, 0px));
  touch-action: none;
}

.pdf-viewer-footer {
  padding-bottom: max(0.5rem, env(safe-area-inset-bottom, 0px));
  padding-left: max(0.75rem, env(safe-area-inset-left, 0px));
  padding-right: max(0.75rem, env(safe-area-inset-right, 0px));
  touch-action: none;
}

@media (min-width: 640px) {
  .pdf-viewer-header,
  .pdf-viewer-footer {
    padding-left: max(1.5rem, env(safe-area-inset-left, 0px));
    padding-right: max(1.5rem, env(safe-area-inset-right, 0px));
  }
}
</style>

import { normalizeContentType } from './downloadableAttachment';

export const MAX_PDF_PREVIEW_BYTES = 10 * 1024 * 1024;
export const MAX_CANVAS_PIXELS = 8_000_000;
export const MAX_CANVAS_DIMENSION = 4096;

const PDF_MIME_TYPES = new Set(['application/pdf', 'application/x-pdf']);
const BINARY_FALLBACK_MIME_TYPES = new Set([
  'application/octet-stream',
  'binary/octet-stream',
]);

const MAX_PREVIEW_CACHE_ENTRIES = 40;
const previewCache = new Map();

let pdfjsPromise = null;

const getAttachmentDataUrl = attachment =>
  attachment?.dataUrl ?? attachment?.data_url ?? '';

const getAttachmentContentType = attachment =>
  normalizeContentType(
    attachment?.contentType ??
      attachment?.content_type ??
      attachment?.meta?.content_type ??
      attachment?.metadata?.content_type
  );

const toNonEmptyId = value => {
  if (value === null || value === undefined) return '';
  return String(value).trim();
};

export const getAttachmentFileName = (attachment, fallbackLabel = '') => {
  const dataUrl = getAttachmentDataUrl(attachment);
  if (!dataUrl) return fallbackLabel;

  try {
    const { pathname } = new URL(dataUrl, 'https://example.invalid');
    const rawSegment = pathname.split('/').pop() || '';
    if (!rawSegment) return fallbackLabel;

    try {
      return decodeURIComponent(rawSegment) || fallbackLabel;
    } catch {
      return rawSegment || fallbackLabel;
    }
  } catch {
    const stripped = String(dataUrl).split('?')[0].split('#')[0];
    const segment = stripped.substring(stripped.lastIndexOf('/') + 1);
    return segment || fallbackLabel;
  }
};

export const getAttachmentExtension = attachment => {
  const explicitExt = String(attachment?.extension || '')
    .trim()
    .replace(/^\./, '')
    .toLowerCase();
  if (explicitExt) return explicitExt;

  const fileName = getAttachmentFileName(attachment, '');
  const dotIndex = fileName.lastIndexOf('.');
  if (dotIndex <= 0 || dotIndex === fileName.length - 1) return '';

  return fileName.slice(dotIndex + 1).toLowerCase();
};

export const isPdfAttachment = attachment => {
  if (!attachment || typeof attachment !== 'object') return false;

  const fileType = attachment.fileType ?? attachment.file_type;
  if (fileType && fileType !== 'file') return false;

  const contentType = getAttachmentContentType(attachment);
  const extension = getAttachmentExtension(attachment);

  if (PDF_MIME_TYPES.has(contentType)) {
    return true;
  }

  if (!contentType || BINARY_FALLBACK_MIME_TYPES.has(contentType)) {
    return extension === 'pdf';
  }

  return false;
};

export const getAttachmentFileSize = attachment => {
  const rawSize = attachment?.fileSize ?? attachment?.file_size;
  if (rawSize === null || rawSize === undefined || rawSize === '') return null;

  const numericSize = Number(rawSize);
  if (!Number.isFinite(numericSize) || numericSize <= 0) return null;

  return numericSize;
};

export const canLazyPreviewPdf = attachment => {
  if (!isPdfAttachment(attachment)) return false;

  const fileSize = getAttachmentFileSize(attachment);
  if (fileSize === null) return false;

  return fileSize <= MAX_PDF_PREVIEW_BYTES;
};

export const formatPdfFileSize = (
  bytes,
  { locale = 'ru', units = { B: 'B', KB: 'KB', MB: 'MB', GB: 'GB' } } = {}
) => {
  const size = Number(bytes);
  if (!Number.isFinite(size) || size <= 0) return '';

  const thresholds = [
    { limit: 1024, divisor: 1, key: 'B', maxFractionDigits: 0 },
    { limit: 1024 * 1024, divisor: 1024, key: 'KB', maxFractionDigits: 0 },
    {
      limit: 1024 * 1024 * 1024,
      divisor: 1024 * 1024,
      key: 'MB',
      maxFractionDigits: 1,
    },
    {
      limit: Number.POSITIVE_INFINITY,
      divisor: 1024 * 1024 * 1024,
      key: 'GB',
      maxFractionDigits: 1,
    },
  ];

  const bucket = thresholds.find(item => size < item.limit) || thresholds[3];
  const value = size / bucket.divisor;
  const normalizedLocale = locale === 'kk' ? 'ru-RU' : locale;

  let formattedNumber = '';
  try {
    formattedNumber = new Intl.NumberFormat(normalizedLocale, {
      maximumFractionDigits: bucket.maxFractionDigits,
      minimumFractionDigits: 0,
    }).format(value);
  } catch {
    formattedNumber =
      bucket.maxFractionDigits > 0
        ? String(Number(value.toFixed(bucket.maxFractionDigits)))
        : String(Math.round(value));
  }

  const unitLabel = units[bucket.key] || bucket.key;
  return `${formattedNumber} ${unitLabel}`;
};

const extractAccountIdFromPath = () => {
  if (typeof window === 'undefined') return '';
  const match = window.location.pathname.match(/\/app\/accounts\/(\d+)/);
  return match ? match[1] : '';
};

const normalizeSameOriginActiveStorageUrl = dataUrl => {
  if (!dataUrl || typeof window === 'undefined') return dataUrl;

  try {
    const parsed = new URL(dataUrl, window.location.origin);
    if (
      parsed.pathname.startsWith('/rails/active_storage/') &&
      parsed.origin !== window.location.origin
    ) {
      parsed.protocol = window.location.protocol;
      parsed.host = window.location.host;
    }
    return parsed.toString();
  } catch {
    return dataUrl;
  }
};

export const isTrustedApiUrl = url => {
  if (!url || typeof window === 'undefined') return false;

  try {
    const parsed = new URL(url, window.location.origin);
    if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') {
      return false;
    }
    if (parsed.origin === window.location.origin) {
      return true;
    }

    const apiHost = window.chatwootConfig?.apiHost;
    if (apiHost) {
      const parsedApiHost = new URL(apiHost, window.location.origin);
      if (parsed.origin === parsedApiHost.origin) {
        return true;
      }
    }

    return false;
  } catch {
    return false;
  }
};

export const resolvePdfPreviewUrl = (attachment, routeAccountId = '') => {
  if (!attachment) return '';

  const accountId =
    toNonEmptyId(attachment.accountId) ||
    toNonEmptyId(attachment.account_id) ||
    toNonEmptyId(routeAccountId) ||
    extractAccountIdFromPath();
  const attachmentId = toNonEmptyId(attachment.id);

  if (attachmentId && accountId) {
    return `/api/v1/accounts/${accountId}/attachments/${attachmentId}/preview`;
  }

  const dataUrl = getAttachmentDataUrl(attachment);
  return normalizeSameOriginActiveStorageUrl(dataUrl);
};

export const getPdfCacheKey = (attachment, routeAccountId = '') => {
  if (attachment?.id) {
    const url = getAttachmentDataUrl(attachment);
    return `att:${attachment.id}:${url}`;
  }
  return resolvePdfPreviewUrl(attachment, routeAccountId);
};

export const getCachedPdfPreview = key => {
  if (!key || !previewCache.has(key)) return null;
  const entry = previewCache.get(key);
  previewCache.delete(key);
  previewCache.set(key, entry);
  return entry;
};

export const setCachedPdfPreview = (key, value) => {
  if (!key || !value) return;
  if (previewCache.has(key)) {
    previewCache.delete(key);
  }
  previewCache.set(key, value);
  if (previewCache.size > MAX_PREVIEW_CACHE_ENTRIES) {
    const oldestKey = previewCache.keys().next().value;
    previewCache.delete(oldestKey);
  }
};

export const clearPdfPreviewCache = () => {
  previewCache.clear();
};

export const isPasswordPdfError = error =>
  Boolean(
    error &&
      (error.name === 'PasswordException' || error.name === 'PasswordResponses')
  );

export const isPayloadTooLargeError = error =>
  Number(error?.status ?? error?.response?.status) === 413;

export const isAbortError = error =>
  Boolean(
    error &&
      (error.name === 'AbortError' ||
        error.name === 'CanceledError' ||
        error.code === 'ERR_CANCELED')
  );

export const fetchPdfBytes = async (url, { signal } = {}) => {
  if (!url) {
    throw new Error('Missing PDF URL');
  }

  if (typeof window !== 'undefined') {
    const parsed = new URL(url, window.location.origin);
    if (!['http:', 'https:', 'blob:'].includes(parsed.protocol)) {
      throw new Error(`Unsupported PDF URL protocol: ${parsed.protocol}`);
    }
  }

  const trustedApi = isTrustedApiUrl(url);

  if (trustedApi && typeof window !== 'undefined' && window.axios) {
    const response = await window.axios.get(url, {
      responseType: 'arraybuffer',
      signal,
    });
    const buffer = response?.data;
    if (!buffer || buffer.byteLength === 0) {
      throw new Error('Empty PDF response');
    }
    return new Uint8Array(buffer);
  }

  const response = await fetch(url, {
    credentials: trustedApi ? 'same-origin' : 'omit',
    signal,
  });
  if (!response.ok) {
    const error = new Error(
      `PDF request failed with status ${response.status}`
    );
    error.status = response.status;
    throw error;
  }
  const buffer = await response.arrayBuffer();
  if (!buffer || buffer.byteLength === 0) {
    throw new Error('Empty PDF response');
  }
  return new Uint8Array(buffer);
};

export const loadPdfJs = async () => {
  if (!pdfjsPromise) {
    pdfjsPromise = Promise.all([
      import('pdfjs-dist/legacy/build/pdf.mjs'),
      import('pdfjs-dist/legacy/build/pdf.worker.min.mjs?url'),
    ])
      .then(([pdfjsLib, workerModule]) => {
        if (pdfjsLib.GlobalWorkerOptions) {
          pdfjsLib.GlobalWorkerOptions.workerSrc = workerModule.default;
        }
        return pdfjsLib;
      })
      .catch(error => {
        pdfjsPromise = null;
        throw error;
      });
  }

  return pdfjsPromise;
};

export const renderPdfPageToCanvas = (
  page,
  canvas,
  {
    scale = 1,
    devicePixelRatio = 1,
    maxCanvasPixels = MAX_CANVAS_PIXELS,
    maxCanvasDimension = MAX_CANVAS_DIMENSION,
  } = {}
) => {
  const maxDprForScale = scale > 1.5 ? 2 : 3;
  let effectiveDpr = Math.max(
    1,
    Math.min(Number(devicePixelRatio) || 1, maxDprForScale)
  );
  const viewport = page.getViewport({ scale });
  const context = canvas.getContext('2d', { alpha: false });
  if (!context) {
    throw new Error('Canvas 2D context is unavailable');
  }

  const cssWidth = Math.max(1, Math.floor(viewport.width));
  const cssHeight = Math.max(1, Math.floor(viewport.height));
  const pixelArea = cssWidth * cssHeight;

  if (
    maxCanvasPixels > 0 &&
    pixelArea * effectiveDpr * effectiveDpr > maxCanvasPixels
  ) {
    effectiveDpr = Math.sqrt(maxCanvasPixels / pixelArea);
  }

  const maxDim = Math.max(cssWidth, cssHeight);
  if (maxCanvasDimension > 0 && maxDim * effectiveDpr > maxCanvasDimension) {
    effectiveDpr = Math.min(effectiveDpr, maxCanvasDimension / maxDim);
  }

  effectiveDpr = Math.max(0.1, effectiveDpr);

  canvas.width = Math.max(1, Math.floor(viewport.width * effectiveDpr));
  canvas.height = Math.max(1, Math.floor(viewport.height * effectiveDpr));
  canvas.style.width = `${cssWidth}px`;
  canvas.style.height = `${cssHeight}px`;

  const renderContext = {
    canvasContext: context,
    viewport,
    ...(effectiveDpr !== 1
      ? { transform: [effectiveDpr, 0, 0, effectiveDpr, 0, 0] }
      : {}),
  };

  return page.render(renderContext);
};

export const renderPdfFirstPageThumbnail = async (
  bytes,
  { targetWidth = 420, signal } = {}
) => {
  const pdfjsLib = await loadPdfJs();
  if (signal?.aborted) {
    const abortErr = new Error('Aborted');
    abortErr.name = 'AbortError';
    throw abortErr;
  }

  const loadingTask = pdfjsLib.getDocument({
    data: bytes,
    isEvalSupported: false,
    useSystemFonts: true,
  });

  const onAbort = () => {
    loadingTask.destroy?.();
  };
  signal?.addEventListener('abort', onAbort, { once: true });

  let pdfDoc = null;
  let page = null;
  const canvas = document.createElement('canvas');

  try {
    pdfDoc = await loadingTask.promise;
    if (signal?.aborted) {
      const abortErr = new Error('Aborted');
      abortErr.name = 'AbortError';
      throw abortErr;
    }

    const pageCount = pdfDoc.numPages || 0;
    page = await pdfDoc.getPage(1);
    const unscaledViewport = page.getViewport({ scale: 1 });
    const baseWidth = unscaledViewport.width || targetWidth;
    const scale = Math.max(0.25, Math.min(2, targetWidth / baseWidth));
    const dpr =
      typeof window !== 'undefined'
        ? Math.min(window.devicePixelRatio || 1, 2)
        : 1;

    const renderTask = renderPdfPageToCanvas(page, canvas, {
      scale,
      devicePixelRatio: dpr,
    });
    await renderTask.promise;

    const thumbnailUrl = canvas.toDataURL('image/jpeg', 0.82);
    return { thumbnailUrl, pageCount };
  } finally {
    signal?.removeEventListener('abort', onAbort);
    page?.cleanup?.();
    canvas.width = 0;
    canvas.height = 0;
    try {
      await pdfDoc?.destroy?.();
    } catch {
      // Ignore cleanup errors on already-destroyed proxy
    }
  }
};

const DOWNLOADABLE_ATTACHMENT_TYPES = new Set([
  'image',
  'video',
  'audio',
  'file',
  'ig_reel',
]);

const MEDIA_ATTACHMENT_TYPES = new Set(['image', 'video', 'audio', 'ig_reel']);

const HTML_CONTENT_TYPES = new Set(['text/html', 'application/xhtml+xml']);

const FACEBOOK_HOST_REGEX = /(^|\.)facebook\.com$/i;
const INSTAGRAM_HOST_REGEX = /(^|\.)instagram\.com$/i;
const FACEBOOK_REEL_PATH_REGEX = /^\/reel(\/|$)/i;
const INSTAGRAM_WEBPAGE_PATH_REGEX =
  /^\/([^/]+\/)?(reel|reels|p|tv|stories)(\/|$)/i;

export const normalizeContentType = contentType =>
  String(contentType || '')
    .split(';')[0]
    .trim()
    .toLowerCase();

export const isHtmlContentType = contentType =>
  HTML_CONTENT_TYPES.has(normalizeContentType(contentType));

export const isWebpageAttachmentUrl = rawUrl => {
  if (!rawUrl || typeof rawUrl !== 'string') return false;

  try {
    const { hostname, pathname } = new URL(rawUrl, 'https://example.invalid');
    if (
      FACEBOOK_HOST_REGEX.test(hostname) &&
      FACEBOOK_REEL_PATH_REGEX.test(pathname)
    ) {
      return true;
    }
    if (
      INSTAGRAM_HOST_REGEX.test(hostname) &&
      INSTAGRAM_WEBPAGE_PATH_REGEX.test(pathname)
    ) {
      return true;
    }
    return false;
  } catch {
    return false;
  }
};

export const isDownloadableAttachment = attachment => {
  if (!attachment) return false;

  const fileType = attachment.fileType ?? attachment.file_type;
  const dataUrl = attachment.dataUrl ?? attachment.data_url;
  if (!fileType || !dataUrl) return false;
  if (!DOWNLOADABLE_ATTACHMENT_TYPES.has(fileType)) return false;
  if (isWebpageAttachmentUrl(dataUrl)) return false;

  const contentType = normalizeContentType(
    attachment.contentType ?? attachment.content_type
  );
  if (HTML_CONTENT_TYPES.has(contentType)) return false;
  if (MEDIA_ATTACHMENT_TYPES.has(fileType) && contentType.startsWith('text/')) {
    return false;
  }

  return true;
};

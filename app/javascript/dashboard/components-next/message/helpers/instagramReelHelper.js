const ALLOWED_INSTAGRAM_HOSTS = new Set([
  'instagram.com',
  'www.instagram.com',
  'm.instagram.com',
]);

const INSTAGRAM_PATH_REGEX =
  /^\/(?:(?!(?:reel|reels|p|tv|stories)\/)[A-Za-z0-9_](?:[A-Za-z0-9._]{0,28}[A-Za-z0-9_])?\/)?(reel|reels|p|tv)\/([A-Za-z0-9_-]+)\/?$/i;

const INSTAGRAM_EMBED_ATTACHMENT_TYPES = new Set([
  'ig_reel',
  'ig_post',
  'share',
]);

const hasUnsafePathSequence = rawUrl =>
  /(?:\.\.|\/\.(?:\/|$|\?|#)|%2e|%2f|%5c|\\)/i.test(rawUrl);

export const parseInstagramMediaUrl = url => {
  if (typeof url !== 'string') return null;
  const trimmed = url.trim();
  if (!trimmed || hasUnsafePathSequence(trimmed)) return null;

  let parsed;
  try {
    parsed = new URL(trimmed);
  } catch {
    return null;
  }

  if (parsed.protocol !== 'https:' && parsed.protocol !== 'http:') return null;
  if (parsed.username || parsed.password || parsed.port) return null;

  const host = parsed.hostname.toLowerCase();
  if (!ALLOWED_INSTAGRAM_HOSTS.has(host)) return null;

  const match = parsed.pathname.match(INSTAGRAM_PATH_REGEX);
  if (!match) return null;

  const rawKind = match[1].toLowerCase();
  const shortcode = match[2];
  const kind = rawKind === 'reels' ? 'reel' : rawKind;

  return {
    kind,
    shortcode,
    canonicalUrl: `https://www.instagram.com/${kind}/${shortcode}/`,
    embedUrl: `https://www.instagram.com/${kind}/${shortcode}/embed/`,
  };
};

export const parseInstagramEmbedUrl = url => {
  const parsed = parseInstagramMediaUrl(url);
  return parsed ? parsed.embedUrl : null;
};

export const isHtmlContentType = contentType => {
  if (typeof contentType !== 'string') return false;
  const normalized = contentType.split(';')[0].trim().toLowerCase();
  return (
    normalized === 'application/xhtml+xml' || normalized.startsWith('text/')
  );
};

export const getAttachmentExternalUrl = attachment =>
  String(attachment?.externalUrl || attachment?.external_url || '').trim();

export const getAttachmentDataUrl = attachment =>
  String(attachment?.dataUrl || attachment?.data_url || '').trim();

export const getAttachmentContentType = attachment =>
  String(attachment?.contentType || attachment?.content_type || '').trim();

export const getAttachmentFileType = attachment =>
  String(attachment?.fileType || attachment?.file_type || '')
    .trim()
    .toLowerCase();

export const getInstagramEmbedInfo = attachment => {
  if (!attachment || typeof attachment !== 'object') return null;

  const externalUrl = getAttachmentExternalUrl(attachment);
  const dataUrl = getAttachmentDataUrl(attachment);

  const parsed =
    parseInstagramMediaUrl(externalUrl) || parseInstagramMediaUrl(dataUrl);
  if (!parsed) return null;

  return {
    kind: parsed.kind,
    shortcode: parsed.shortcode,
    embedUrl: parsed.embedUrl,
    openUrl: parsed.canonicalUrl,
  };
};

export const shouldRenderInstagramEmbed = attachment => {
  if (!attachment || typeof attachment !== 'object') return false;

  const embedInfo = getInstagramEmbedInfo(attachment);
  if (!embedInfo) return false;

  const fileType = getAttachmentFileType(attachment);
  const dataUrl = getAttachmentDataUrl(attachment);
  const contentType = getAttachmentContentType(attachment);

  if (!INSTAGRAM_EMBED_ATTACHMENT_TYPES.has(fileType)) {
    return Boolean(parseInstagramMediaUrl(dataUrl));
  }

  if (isHtmlContentType(contentType)) return true;
  if (!dataUrl) return true;
  if (parseInstagramMediaUrl(dataUrl)) return true;

  return false;
};

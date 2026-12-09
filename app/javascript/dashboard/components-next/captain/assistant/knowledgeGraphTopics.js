export const GRAPH_I18N_PREFIX = 'CAPTAIN.KNOWLEDGE_BASE.GRAPH';

export const GRAPH_TOPIC_KEYS = Object.freeze([
  'PRICING',
  'DOCTORS',
  'BOOKING',
  'DIAGNOSTICS',
  'LOCATION',
  'DOCUMENTS',
  'GENERAL',
]);

export const humanizeTopicKey = rawKey => {
  const cleaned = String(rawKey || '')
    .trim()
    .replace(/^CAPTAIN\.KNOWLEDGE_BASE\.GRAPH\.(TOPICS\.)?/i, '')
    .replace(/[_.-]+/g, ' ')
    .replace(/\s+/g, ' ')
    .trim();
  if (!cleaned) return 'General';
  const lower = cleaned.toLowerCase();
  return lower.charAt(0).toUpperCase() + lower.slice(1);
};

export const isRawGraphI18nLeak = (value, fullKey) => {
  const text = String(value ?? '').trim();
  if (!text) return true;
  if (fullKey && text === fullKey) return true;
  return text.startsWith(GRAPH_I18N_PREFIX);
};

export const resolveGraphTopicLabel = (topicKey, t, te) => {
  const normalized = String(topicKey || '')
    .trim()
    .replace(/^CAPTAIN\.KNOWLEDGE_BASE\.GRAPH\.TOPICS\./i, '')
    .toUpperCase();
  if (!normalized) return humanizeTopicKey('GENERAL');

  const fullKey = `${GRAPH_I18N_PREFIX}.TOPICS.${normalized}`;
  if (typeof te === 'function' && !te(fullKey)) {
    return humanizeTopicKey(normalized);
  }
  const translated = typeof t === 'function' ? t(fullKey) : '';
  if (isRawGraphI18nLeak(translated, fullKey)) {
    return humanizeTopicKey(normalized);
  }
  return translated;
};

export const resolveGraphLabel = (subKey, fallback, t, te) => {
  const fullKey = `${GRAPH_I18N_PREFIX}.${subKey}`;
  if (typeof te === 'function' && !te(fullKey)) {
    return fallback;
  }
  const translated = typeof t === 'function' ? t(fullKey) : '';
  if (isRawGraphI18nLeak(translated, fullKey)) {
    return fallback;
  }
  return translated;
};

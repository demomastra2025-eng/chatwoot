const MAX_HIGHLIGHT_MATCHES = 100;
const SKIP_TAG_NAMES = new Set(['SCRIPT', 'STYLE', 'MARK', 'NOSCRIPT']);

const escapeRegExp = value => value.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');

const buildSearchRegExp = query => {
  const normalized = String(query || '').trim();
  if (!normalized) return null;
  return new RegExp(escapeRegExp(normalized), 'gi');
};

export const hasSearchQueryMatch = (text, query) => {
  if (!text) return false;
  const regex = buildSearchRegExp(query);
  if (!regex) return false;
  return regex.test(String(text));
};

export const splitTextBySearchQuery = (text, query) => {
  const source = text === undefined || text === null ? '' : String(text);
  if (!source) return [];

  const regex = buildSearchRegExp(query);
  if (!regex) return [{ text: source, match: false }];

  const parts = [];
  let cursor = 0;
  let matchCount = 0;
  let match = regex.exec(source);

  while (match && matchCount < MAX_HIGHLIGHT_MATCHES) {
    const start = match.index;
    const matchedText = match[0];
    if (!matchedText.length) break;

    if (start > cursor) {
      parts.push({ text: source.slice(cursor, start), match: false });
    }
    parts.push({ text: matchedText, match: true });
    cursor = start + matchedText.length;
    matchCount += 1;
    match = regex.exec(source);
  }

  if (cursor < source.length) {
    parts.push({ text: source.slice(cursor), match: false });
  }

  return parts.length ? parts : [{ text: source, match: false }];
};

export const clearDomTextHighlight = rootEl => {
  if (!rootEl || typeof rootEl.querySelectorAll !== 'function') return;

  const marks = rootEl.querySelectorAll('mark[data-in-chat-search-mark]');
  if (!marks.length) return;

  const parentsToNormalize = new Set();
  marks.forEach(mark => {
    const parent = mark.parentNode;
    if (!parent) return;
    const textNode = rootEl.ownerDocument.createTextNode(
      mark.textContent || ''
    );
    parent.replaceChild(textNode, mark);
    parentsToNormalize.add(parent);
  });

  parentsToNormalize.forEach(parent => {
    if (typeof parent.normalize === 'function') {
      parent.normalize();
    }
  });
};

export const applyDomTextHighlight = (
  rootEl,
  query,
  { active = false } = {}
) => {
  if (!rootEl) return 0;

  clearDomTextHighlight(rootEl);

  const regex = buildSearchRegExp(query);
  if (!regex) return 0;

  const doc = rootEl.ownerDocument || document;
  if (typeof doc.createTreeWalker !== 'function') return 0;

  const walker = doc.createTreeWalker(rootEl, NodeFilter.SHOW_TEXT, {
    acceptNode(node) {
      if (!node?.nodeValue) return NodeFilter.FILTER_REJECT;
      const parentTag = node.parentNode?.nodeName;
      if (parentTag && SKIP_TAG_NAMES.has(parentTag)) {
        return NodeFilter.FILTER_REJECT;
      }
      return NodeFilter.FILTER_ACCEPT;
    },
  });

  const textNodes = [];
  let current = walker.nextNode();
  while (current) {
    textNodes.push(current);
    current = walker.nextNode();
  }

  let totalMatches = 0;

  textNodes.forEach(textNode => {
    if (totalMatches >= MAX_HIGHLIGHT_MATCHES) return;
    const value = textNode.nodeValue || '';
    regex.lastIndex = 0;
    if (!regex.test(value)) return;

    regex.lastIndex = 0;
    const fragment = doc.createDocumentFragment();
    let cursor = 0;
    let match = regex.exec(value);

    while (match && totalMatches < MAX_HIGHLIGHT_MATCHES) {
      const start = match.index;
      const matchedText = match[0];
      if (!matchedText.length) break;

      if (start > cursor) {
        fragment.appendChild(doc.createTextNode(value.slice(cursor, start)));
      }

      const mark = doc.createElement('mark');
      mark.setAttribute('data-in-chat-search-mark', 'true');
      mark.className = active
        ? 'onelink-search-mark onelink-search-mark--active'
        : 'onelink-search-mark';
      mark.textContent = matchedText;
      fragment.appendChild(mark);

      cursor = start + matchedText.length;
      totalMatches += 1;
      match = regex.exec(value);
    }

    if (cursor < value.length) {
      fragment.appendChild(doc.createTextNode(value.slice(cursor)));
    }

    textNode.parentNode?.replaceChild(fragment, textNode);
  });

  return totalMatches;
};

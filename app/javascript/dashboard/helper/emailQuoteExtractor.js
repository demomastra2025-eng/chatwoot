import DOMPurify from 'dompurify';

// Quote detection strategies
const QUOTE_INDICATORS = [
  '.gmail_quote_container',
  '.gmail_quote',
  '.OutlookQuote',
  '.email-quote',
  '.quoted-text',
  '.quote',
  '[class*="quote"]',
  '[class*="Quote"]',
];

const BLOCKQUOTE_FALLBACK_SELECTOR = 'blockquote';

const BLOCK_TAGS = new Set([
  'ADDRESS',
  'ARTICLE',
  'ASIDE',
  'BLOCKQUOTE',
  'DD',
  'DIV',
  'DL',
  'DT',
  'FIELDSET',
  'FIGCAPTION',
  'FIGURE',
  'FOOTER',
  'FORM',
  'H1',
  'H2',
  'H3',
  'H4',
  'H5',
  'H6',
  'HEADER',
  'HR',
  'LI',
  'MAIN',
  'NAV',
  'OL',
  'P',
  'PRE',
  'SECTION',
  'TABLE',
  'TBODY',
  'TD',
  'TFOOT',
  'TH',
  'THEAD',
  'TR',
  'UL',
]);

// Tags either never rendered visually or stripped by lettersanitizer / DOMPurify.
const NON_RENDERED_TAGS = new Set([
  'AUDIO',
  'CANVAS',
  'EMBED',
  'HEAD',
  'IFRAME',
  'LINK',
  'META',
  'NOEMBED',
  'NOSCRIPT',
  'OBJECT',
  'SCRIPT',
  'STYLE',
  'SVG',
  'TEMPLATE',
  'TEXTAREA',
  'TITLE',
  'VIDEO',
]);

const LIVE_NON_RENDERED_TAGS = new Set([
  'HEAD',
  'LINK',
  'META',
  'NOEMBED',
  'NOSCRIPT',
  'SCRIPT',
  'STYLE',
  'TEMPLATE',
  'TITLE',
]);

const RENDERED_MEDIA_TAGS = new Set(['IMG', 'SVG', 'VIDEO', 'AUDIO', 'CANVAS']);

const UTILITY_DISPLAY_NONE_CLASSES = ['hidden', 'd-none'];
const UTILITY_SR_ONLY_CLASSES = ['sr-only', 'visually-hidden'];

const INVISIBLE_CHAR_REGEX =
  /(?:[\u00A0\u00AD\u200B\u200C\u200E\u200F\u2028\u2029\u2060\uFEFF]|\u034F|\u200D)/g;

const INVISIBLE_OR_SPACE_REGEX =
  /(?:[\s\u00A0\u00AD\u200B\u200C\u200E\u200F\u2028\u2029\u2060\uFEFF]|\u034F|\u200D)+/g;

const STANDALONE_QUOTE_HEADER_PATTERNS = [
  /^On\s+.+\bwrote:\s*$/i,
  /^-{2,}\s*Original Message\s*-{2,}$/i,
  /^-{2,}\s*Forwarded message\s*-{2,}$/i,
  /^Begin forwarded message:\s*$/i,
  /^-{2,}\s*Исходное сообщение\s*-{2,}$/i,
  /^-{2,}\s*Пересылаемое сообщение\s*-{2,}$/i,
  /^-{2,}\s*Пересланное сообщение\s*-{2,}$/i,
  /^Начало переадресованного сообщения:\s*$/i,
  /^Начало пересылаемого сообщения:\s*$/i,
  /(?:\d{4}|<[^>\s]+@[^>\s]+>|[^\s<>]+@[^\s<>]+\.[a-z]{2,}).*(?:пишет|написал(?:а|\(а\))?)\s*:\s*$/i,
];

const RUSSIAN_ATTRIBUTION_COMBINED_PATTERN =
  /(?:\d{4}|<[^>\s]+@[^>\s]+>|[^\s<>]+@[^\s<>]+\.[a-z]{2,}).*(?:пишет|написал(?:а|\(а\))?)\s*:\s*$/i;

const ENGLISH_ATTRIBUTION_START_PATTERN = /^On\s+/i;
const RUSSIAN_ATTRIBUTION_START_PATTERN =
  /^.{0,120}(?:\d{4}|<[^>\s]+@[^>\s]+>|[^\s<>]+@[^\s<>]+\.[a-z]{2,}|\d{1,2}[./-]\d{1,2})/i;
const ATTRIBUTION_END_PATTERN = /(?:wrote|пишет|написал(?:а|\(а\))?)\s*:\s*$/i;
const WRAPPED_ENGLISH_SIGNAL_PATTERN =
  /(?:\d{4}|\d{1,2}[./-]\d{1,2}|\d{1,2}:\d{2}|@|\b(?:Mon|Tue|Tues|Wed|Thu|Thur|Thurs|Fri|Sat|Sun|Monday|Tuesday|Wednesday|Thursday|Friday|Saturday|Sunday|Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Sept|Oct|Nov|Dec|January|February|March|April|June|July|August|September|October|November|December)\b)/i;
const ALLOWED_TRAILING_ABBREV_PATTERN =
  /(?:^|[\s,(])(?:Jan|Feb|Mar|Apr|Jun|Jul|Aug|Sep|Sept|Oct|Nov|Dec|Mon|Tue|Tues|Wed|Thu|Thur|Thurs|Fri|Sat|Sun|Mr|Mrs|Ms|Dr|Prof|Jr|Sr|St|a\.m|p\.m|AM|PM|г|янв|фев|мар|апр|июн|июл|авг|сен|сент|окт|ноя|нояб|дек|[A-ZА-ЯЁ])\.\s*$/i;

const FROM_HEADER_PATTERN = /^(?:From|От)\s*:\s*\S/i;
const STRONG_COMPANION_HEADER_PATTERN =
  /^(?:Sent|Date|Subject|Отправлено|Дата|Тема)\s*:\s*\S/i;
const ANY_COMPANION_HEADER_PATTERN =
  /^(?:Sent|Date|To|Cc|Bcc|Subject|Отправлено|Дата|Кому|Копия|Тема)\s*:\s*\S/i;

const MAX_WRAPPED_ATTRIBUTION_LINES = 5;
const MAX_WRAPPED_ATTRIBUTION_LENGTH = 280;

const normalizeLine = text =>
  String(text || '')
    .replace(INVISIBLE_CHAR_REGEX, ' ')
    .replace(/\s+/g, ' ')
    .trim();

const sanitizeHtmlForDom = htmlContent =>
  DOMPurify.sanitize(htmlContent, { FORCE_BODY: true });

const parseCssDeclarations = cssText => {
  const declarations = {};
  if (!cssText || typeof cssText !== 'string') return declarations;
  cssText.split(';').forEach(declaration => {
    const colonIndex = declaration.indexOf(':');
    if (colonIndex === -1) return;
    const prop = declaration.slice(0, colonIndex).trim().toLowerCase();
    const rawValue = declaration.slice(colonIndex + 1).trim();
    if (!prop || !rawValue) return;
    const important = /!important\s*$/i.test(rawValue);
    const value = rawValue
      .replace(/!important/gi, '')
      .trim()
      .toLowerCase();
    if (!value) return;
    const existing = declarations[prop];
    if (!existing || !existing.important || important) {
      declarations[prop] = { value, important };
    }
  });
  return declarations;
};

const CSS_MEDIA_TYPES = ['screen', 'print', 'speech'];

const CSS_WHITESPACE_RUN_REGEX = /[ \t\n\r\f]+/g;
const CSS_TRIM_REGEX = /^[ \t\n\r\f]+|[ \t\n\r\f]+$/g;

const trimCssWhitespace = text =>
  String(text || '').replace(CSS_TRIM_REGEX, '');

const collapseCssWhitespace = text =>
  String(text || '')
    .replace(CSS_WHITESPACE_RUN_REGEX, ' ')
    .replace(CSS_TRIM_REGEX, '');

const splitTopLevelComma = text => {
  const parts = [];
  let start = 0;
  let parenDepth = 0;
  for (let i = 0; i < text.length; i += 1) {
    const ch = text[i];
    if (ch === '(') {
      parenDepth += 1;
    } else if (ch === ')') {
      parenDepth = Math.max(0, parenDepth - 1);
    } else if (ch === ',' && parenDepth === 0) {
      parts.push(trimCssWhitespace(text.slice(start, i)));
      start = i + 1;
    }
  }
  parts.push(trimCssWhitespace(text.slice(start)));
  return parts.filter(Boolean);
};

const isCssNewline = ch => ch === '\n' || ch === '\r' || ch === '\f';

const isCssWhitespace = ch => ch === ' ' || ch === '\t' || isCssNewline(ch);

const isCssDigit = ch => Boolean(ch && ch >= '0' && ch <= '9');

const isCssHexDigit = ch => Boolean(ch && /[0-9a-fA-F]/.test(ch));

const isCssIdentStartChar = ch =>
  Boolean(ch && (/[a-zA-Z_]/.test(ch) || ch.charCodeAt(0) >= 0x80));

const isCssIdentChar = ch =>
  Boolean(ch && (/[\w-]/.test(ch) || ch.charCodeAt(0) >= 0x80));

const isSafeUnescapedCssIdentChar = ch =>
  Boolean(
    ch && ch !== '\uFFFD' && (/[\w-]/.test(ch) || ch.charCodeAt(0) >= 0x80)
  );

const isSafeUnescapedCssIdent = value => {
  if (!value) return false;
  for (let idx = 0; idx < value.length; idx += 1) {
    if (!isSafeUnescapedCssIdentChar(value[idx])) return false;
  }
  if (value[0] === '-') {
    if (value.length < 2) return false;
    return isCssIdentStartChar(value[1]) || value[1] === '-';
  }
  return isCssIdentStartChar(value[0]);
};

const isCssValidEscapeAt = (css, index) =>
  css[index] === '\\' &&
  index + 1 < css.length &&
  !isCssNewline(css[index + 1]);

const consumeCssEscape = (css, index) => {
  let i = index + 1;
  if (isCssHexDigit(css[i])) {
    const hexStart = i;
    while (i < css.length && i - hexStart < 6 && isCssHexDigit(css[i])) {
      i += 1;
    }
    const codePoint = parseInt(css.slice(hexStart, i), 16);
    if (i < css.length && isCssWhitespace(css[i])) {
      if (css[i] === '\r' && css[i + 1] === '\n') {
        i += 2;
      } else {
        i += 1;
      }
    }
    const char =
      codePoint === 0 ||
      codePoint > 0x10ffff ||
      (codePoint >= 0xd800 && codePoint <= 0xdfff)
        ? '\uFFFD'
        : String.fromCodePoint(codePoint);
    return { char, nextIndex: i };
  }
  return { char: css[i], nextIndex: i + 1 };
};

const canStartCssIdentAt = (css, index) => {
  const ch = css[index];
  if (!ch) return false;
  if (isCssIdentStartChar(ch) || isCssValidEscapeAt(css, index)) {
    return true;
  }
  if (ch === '-') {
    const next = css[index + 1];
    return (
      isCssIdentStartChar(next) ||
      next === '-' ||
      isCssValidEscapeAt(css, index + 1)
    );
  }
  return false;
};

const readCssIdent = (css, startIndex) => {
  if (!canStartCssIdentAt(css, startIndex)) return null;
  let i = startIndex;
  let value = '';
  while (i < css.length) {
    const ch = css[i];
    if (isCssIdentChar(ch)) {
      value += ch;
      i += 1;
    } else if (isCssValidEscapeAt(css, i)) {
      const escaped = consumeCssEscape(css, i);
      value += escaped.char;
      i = escaped.nextIndex;
    } else {
      break;
    }
  }
  return { value, nextIndex: i };
};

const canStartCssNumberAt = (css, index) => {
  const ch = css[index];
  if (isCssDigit(ch)) return true;
  if (ch === '.') return isCssDigit(css[index + 1]);
  if (ch === '+' || ch === '-') {
    return (
      isCssDigit(css[index + 1]) ||
      (css[index + 1] === '.' && isCssDigit(css[index + 2]))
    );
  }
  return false;
};

const consumeCssNumber = (css, startIndex) => {
  let i = startIndex;
  if (css[i] === '+' || css[i] === '-') {
    i += 1;
  }
  while (i < css.length && isCssDigit(css[i])) {
    i += 1;
  }
  if (css[i] === '.' && isCssDigit(css[i + 1])) {
    i += 2;
    while (i < css.length && isCssDigit(css[i])) {
      i += 1;
    }
  }
  if (css[i] === 'e' || css[i] === 'E') {
    if (isCssDigit(css[i + 1])) {
      i += 2;
      while (i < css.length && isCssDigit(css[i])) {
        i += 1;
      }
    } else if (
      (css[i + 1] === '+' || css[i + 1] === '-') &&
      isCssDigit(css[i + 2])
    ) {
      i += 3;
      while (i < css.length && isCssDigit(css[i])) {
        i += 1;
      }
    }
  }
  return { text: css.slice(startIndex, i), nextIndex: i };
};

const formatCssDimensionUnit = (numText, unitValue, source, nextIndex) => {
  const wouldMergeExponent =
    !/[eE]/.test(numText) &&
    (/^[eE][+-]?\d/.test(unitValue) ||
      (/^[eE]$/.test(unitValue) &&
        (source[nextIndex] === '+' || source[nextIndex] === '-') &&
        isCssDigit(source[nextIndex + 1])));
  if (!wouldMergeExponent) {
    return unitValue;
  }
  const leadHex = unitValue[0] === 'E' ? '\\45 ' : '\\65 ';
  return `${leadHex}${unitValue.slice(1)}`;
};

const sanitizeStyleMediaQuery = mediaAttr => {
  const source = String(mediaAttr || '');
  let out = '';
  let i = 0;

  while (i < source.length) {
    const ch = source[i];
    if (ch === '/' && source[i + 1] === '*') {
      const closeIndex = source.indexOf('*/', i + 2);
      out += ' ';
      i = closeIndex === -1 ? source.length : closeIndex + 2;
    } else if (
      (ch === '*' && source[i + 1] === '/') ||
      (ch === '<' && source[i + 1] === '/')
    ) {
      return null;
    } else if (/[{};@"']/.test(ch)) {
      return null;
    } else if (isCssWhitespace(ch)) {
      out += ' ';
      i += 1;
    } else if (canStartCssNumberAt(source, i)) {
      const num = consumeCssNumber(source, i);
      out += num.text;
      i = num.nextIndex;
      if (canStartCssIdentAt(source, i)) {
        const unit = readCssIdent(source, i);
        if (!unit || !isSafeUnescapedCssIdent(unit.value)) {
          return null;
        }
        out += formatCssDimensionUnit(
          num.text,
          unit.value,
          source,
          unit.nextIndex
        );
        i = unit.nextIndex;
      }
    } else if (canStartCssIdentAt(source, i)) {
      const ident = readCssIdent(source, i);
      if (!ident || !isSafeUnescapedCssIdent(ident.value)) {
        return null;
      }
      out += ident.value;
      i = ident.nextIndex;
    } else if (ch === '\\') {
      return null;
    } else {
      out += ch;
      i += 1;
    }
  }

  const cleaned = collapseCssWhitespace(out);
  if (!cleaned) return '';
  if (/[{};\\@"']|\/\*|\*\/|<\//.test(cleaned.replace(/\\(?:45|65) /g, ''))) {
    return null;
  }
  return cleaned;
};

const isUnconditionalScreenMediaQuery = mediaQuery => {
  const normalized = sanitizeStyleMediaQuery(mediaQuery);
  if (normalized === null) return false;
  if (!normalized) return true;
  return splitTopLevelComma(normalized).some(part =>
    /^(?:only[ \t\n\r\f]+)?(?:all|screen)$/i.test(trimCssWhitespace(part))
  );
};

const hasTopLevelOr = condition => {
  let parenDepth = 0;
  for (let i = 0; i < condition.length; i += 1) {
    const ch = condition[i];
    if (ch === '(') {
      parenDepth += 1;
    } else if (ch === ')') {
      parenDepth = Math.max(0, parenDepth - 1);
    } else if (
      parenDepth === 0 &&
      /^or[ \t\n\r\f]+/i.test(condition.slice(i)) &&
      (i === 0 || /[ \t\n\r\f)]/.test(condition[i - 1]))
    ) {
      return true;
    }
  }
  return false;
};

const wrapMediaConditionForAnd = condition => {
  const trimmed = trimCssWhitespace(condition);
  if (!trimmed) return '';
  if (/^not[ \t\n\r\f]+/i.test(trimmed) || hasTopLevelOr(trimmed)) {
    return `(${trimmed})`;
  }
  return trimmed;
};

const parseSingleMediaQuery = rawQuery => {
  const trimmed = collapseCssWhitespace(
    String(rawQuery || '').replace(/\/\*[\s\S]*?(?:\*\/|$)/g, ' ')
  );
  if (!trimmed) return null;

  const typeMatch = trimmed.match(
    /^(?:(only|not)[ \t\n\r\f]+)?([a-z][a-z0-9-]*)(?:[ \t\n\r\f]+and[ \t\n\r\f]+([\s\S]+))?$/i
  );
  if (typeMatch && !/^(?:not|and|or|only)$/i.test(typeMatch[2])) {
    const modifier = typeMatch[1] ? typeMatch[1].toLowerCase() : null;
    const type = typeMatch[2].toLowerCase();
    const condition = trimCssWhitespace(typeMatch[3] || '');
    if (modifier === 'not' && type === 'all') {
      if (!condition) {
        return { impossible: true };
      }
      return {
        modifier: null,
        type: 'all',
        condition: `not (${condition})`,
      };
    }
    return {
      modifier: modifier === 'not' ? 'not' : null,
      type,
      condition,
    };
  }

  return {
    modifier: null,
    type: 'all',
    condition: trimmed,
  };
};

const formatPositiveMediaQuery = (type, conditions) => {
  const wrapped = [];
  conditions.filter(Boolean).forEach(cond => {
    const formatted = wrapMediaConditionForAnd(cond);
    if (formatted && !wrapped.includes(formatted)) {
      wrapped.push(formatted);
    }
  });
  if (!wrapped.length) return type;
  if (type === 'all') return wrapped.join(' and ');
  return `${type} and ${wrapped.join(' and ')}`;
};

const intersectSingleMediaQueries = (a, b) => {
  if (!a || !b || a.impossible || b.impossible) return [];

  if (a.modifier !== 'not' && b.modifier !== 'not') {
    let type = 'all';
    if (a.type === 'all') {
      type = b.type;
    } else if (b.type === 'all' || a.type === b.type) {
      type = a.type;
    } else {
      return [];
    }
    return [formatPositiveMediaQuery(type, [a.condition, b.condition])];
  }

  if (a.modifier === 'not' && b.modifier !== 'not') {
    if (!a.condition) {
      if (b.type === a.type) return [];
      if (b.type !== 'all') {
        return [formatPositiveMediaQuery(b.type, [b.condition])];
      }
      if (!b.condition) return [`not ${a.type}`];
      return CSS_MEDIA_TYPES.filter(t => t !== a.type).map(t =>
        formatPositiveMediaQuery(t, [b.condition])
      );
    }
    if (b.type === a.type) {
      return [
        formatPositiveMediaQuery(b.type, [b.condition, `not (${a.condition})`]),
      ];
    }
    if (b.type !== 'all') {
      return [formatPositiveMediaQuery(b.type, [b.condition])];
    }
    if (!b.condition) {
      return [`not ${a.type} and ${a.condition}`];
    }
    return [
      ...CSS_MEDIA_TYPES.filter(t => t !== a.type).map(t =>
        formatPositiveMediaQuery(t, [b.condition])
      ),
      formatPositiveMediaQuery(a.type, [b.condition, `not (${a.condition})`]),
    ];
  }

  if (b.modifier === 'not' && a.modifier !== 'not') {
    return intersectSingleMediaQueries(b, a);
  }

  const expandNegated = q => {
    const branches = CSS_MEDIA_TYPES.filter(t => t !== q.type).map(t => ({
      modifier: null,
      type: t,
      condition: '',
    }));
    if (q.condition) {
      branches.push({
        modifier: null,
        type: q.type,
        condition: `not (${q.condition})`,
      });
    }
    return branches;
  };

  const results = [];
  expandNegated(a).forEach(qa => {
    expandNegated(b).forEach(qb => {
      results.push(...intersectSingleMediaQueries(qa, qb));
    });
  });
  return results;
};

const combineMediaQueries = (outerQueryList, innerQueryList) => {
  const outerParts = splitTopLevelComma(outerQueryList)
    .map(parseSingleMediaQuery)
    .filter(Boolean);
  const innerParts = splitTopLevelComma(innerQueryList)
    .map(parseSingleMediaQuery)
    .filter(Boolean);

  if (!outerParts.length || !innerParts.length) return null;

  const combined = [];
  outerParts.forEach(outerPart => {
    innerParts.forEach(innerPart => {
      intersectSingleMediaQueries(outerPart, innerPart).forEach(query => {
        if (query && !combined.includes(query)) {
          combined.push(query);
        }
      });
    });
  });

  return combined.length ? combined.join(', ') : null;
};

const consumeUnquotedUrl = (css, startIndex, openParenEnd) => {
  let text = css.slice(startIndex, openParenEnd);
  let i = openParenEnd;
  let closed = false;

  while (i < css.length) {
    const ch = css[i];
    if (ch === '\\') {
      if (i + 1 >= css.length) {
        i += 1;
      } else if (isCssNewline(css[i + 1])) {
        text += ch;
        i += 1;
      } else {
        text += ch + css[i + 1];
        i += 2;
      }
    } else if (ch === ')') {
      text += ch;
      i += 1;
      closed = true;
      break;
    } else {
      text += ch;
      i += 1;
    }
  }

  return { text, nextIndex: i, closed };
};

const scanCssIdentOrUnquotedUrl = (css, index) => {
  const ident = readCssIdent(css, index);
  if (!ident) return null;

  const precededByContinuation =
    index > 0 &&
    (isCssIdentChar(css[index - 1]) ||
      css[index - 1] === '#' ||
      css[index - 1] === '@' ||
      css[index - 1] === '\\');

  if (
    !precededByContinuation &&
    ident.value.toLowerCase() === 'url' &&
    css[ident.nextIndex] === '('
  ) {
    let k = ident.nextIndex + 1;
    while (k < css.length && isCssWhitespace(css[k])) {
      k += 1;
    }
    if (k >= css.length || (css[k] !== '"' && css[k] !== "'")) {
      return {
        isUnquotedUrl: true,
        ...consumeUnquotedUrl(css, index, ident.nextIndex + 1),
      };
    }
  }

  return {
    isUnquotedUrl: false,
    text: css.slice(index, ident.nextIndex),
    nextIndex: ident.nextIndex,
    closed: true,
  };
};

const consumeCssStringEnd = (css, startIndex) => {
  const quote = css[startIndex];
  let i = startIndex + 1;
  while (i < css.length) {
    const ch = css[i];
    if (ch === '\\') {
      if (css[i + 1] === '\r' && css[i + 2] === '\n') {
        i += 3;
      } else {
        i += 2;
      }
    } else if (isCssNewline(ch)) {
      i += 1;
      break;
    } else if (ch === quote) {
      i += 1;
      break;
    } else {
      i += 1;
    }
  }
  return i;
};

const parseMediaAtRulePrelude = rawPrelude => {
  const source = String(rawPrelude || '');
  let pos = 0;
  while (pos < source.length) {
    if (isCssWhitespace(source[pos])) {
      pos += 1;
    } else if (source[pos] === '/' && source[pos + 1] === '*') {
      const closeIndex = source.indexOf('*/', pos + 2);
      if (closeIndex === -1) return null;
      pos = closeIndex + 2;
    } else {
      break;
    }
  }

  if (source[pos] !== '@') return null;

  const identStart = pos + 1;
  const ident = readCssIdent(source, identStart);
  if (!ident || ident.value.toLowerCase() !== 'media') {
    return null;
  }

  const hasEscapedKeyword = source
    .slice(identStart, ident.nextIndex)
    .includes('\\');

  if (ident.nextIndex >= source.length) {
    return { rawMedia: 'all', hasEscape: hasEscapedKeyword };
  }

  const nextCh = source[ident.nextIndex];
  const validBoundary =
    isCssWhitespace(nextCh) ||
    nextCh === '(' ||
    (nextCh === '/' && source[ident.nextIndex + 1] === '*');
  if (!validBoundary) {
    return null;
  }

  const rawRest = source.slice(ident.nextIndex);
  const restWithoutComments = rawRest.replace(/\/\*[\s\S]*?\*\//g, ' ');
  const hasEscapedCondition = restWithoutComments.includes('\\');
  const rawMedia = trimCssWhitespace(restWithoutComments) ? rawRest : 'all';

  return {
    rawMedia,
    hasEscape: hasEscapedKeyword || hasEscapedCondition,
  };
};

const matchMediaAtRulePrelude = rawPrelude => {
  const parsed = parseMediaAtRulePrelude(rawPrelude);
  return parsed ? parsed.rawMedia : null;
};

const consumeCssBlockEnd = (cssText, openBraceIndex) => {
  let j = openBraceIndex + 1;
  let depth = 1;
  while (j < cssText.length && depth > 0) {
    const innerCh = cssText[j];
    if (innerCh === '/' && cssText[j + 1] === '*') {
      const closeIndex = cssText.indexOf('*/', j + 2);
      j = closeIndex === -1 ? cssText.length : closeIndex + 2;
    } else if (innerCh === '"' || innerCh === "'") {
      j = consumeCssStringEnd(cssText, j);
    } else if (canStartCssIdentAt(cssText, j)) {
      j = scanCssIdentOrUnquotedUrl(cssText, j).nextIndex;
    } else if (innerCh === '\\') {
      j += 2;
    } else if (innerCh === '{') {
      depth += 1;
      j += 1;
    } else if (innerCh === '}') {
      depth -= 1;
      j += 1;
    } else {
      j += 1;
    }
  }
  return { nextIndex: j, closed: depth === 0 };
};

const cssNeedsMediaFlattening = (cssText, insideMedia = false) => {
  if (!cssText || typeof cssText !== 'string') return false;
  let i = 0;
  let stmtStart = 0;
  let stmtIsAtRule = null;
  let stmtHasStrayClosingBrace = false;

  while (i < cssText.length) {
    const ch = cssText[i];
    if (ch === '/' && cssText[i + 1] === '*') {
      const closeIndex = cssText.indexOf('*/', i + 2);
      i = closeIndex === -1 ? cssText.length : closeIndex + 2;
    } else if (isCssWhitespace(ch)) {
      i += 1;
    } else if (ch === '"' || ch === "'") {
      if (stmtIsAtRule === null) stmtIsAtRule = false;
      i = consumeCssStringEnd(cssText, i);
    } else if (ch === '@' && canStartCssIdentAt(cssText, i + 1)) {
      if (stmtIsAtRule === null) stmtIsAtRule = true;
      i = readCssIdent(cssText, i + 1).nextIndex;
    } else if (canStartCssIdentAt(cssText, i)) {
      if (stmtIsAtRule === null) stmtIsAtRule = false;
      i = scanCssIdentOrUnquotedUrl(cssText, i).nextIndex;
    } else if (ch === '\\') {
      if (stmtIsAtRule === null) stmtIsAtRule = false;
      i += 2;
    } else if (ch === '}') {
      if (stmtIsAtRule === null) stmtIsAtRule = false;
      stmtHasStrayClosingBrace = true;
      i += 1;
    } else if (ch === ';') {
      i += 1;
      if (stmtIsAtRule === true) {
        stmtStart = i;
        stmtIsAtRule = null;
        stmtHasStrayClosingBrace = false;
      } else if (stmtIsAtRule === null) {
        stmtIsAtRule = false;
      }
    } else if (ch === '{') {
      const block = consumeCssBlockEnd(cssText, i);
      if (!stmtHasStrayClosingBrace && stmtIsAtRule === true) {
        const parsedMedia = parseMediaAtRulePrelude(
          cssText.slice(stmtStart, i)
        );
        if (parsedMedia) {
          if (insideMedia || parsedMedia.hasEscape) {
            return true;
          }
          const bodyEnd = block.closed ? block.nextIndex - 1 : block.nextIndex;
          const innerBody = cssText.slice(i + 1, Math.max(i + 1, bodyEnd));
          if (cssNeedsMediaFlattening(innerBody, true)) {
            return true;
          }
        }
      }

      i = block.nextIndex;
      stmtStart = block.nextIndex;
      stmtIsAtRule = null;
      stmtHasStrayClosingBrace = false;
    } else {
      if (stmtIsAtRule === null) stmtIsAtRule = false;
      i += 1;
    }
  }

  return false;
};

const balanceCssForMediaWrapper = rawCss => {
  if (!rawCss || typeof rawCss !== 'string') return '';
  let out = '';
  let i = 0;
  let depth = 0;
  let quote = null;
  let inComment = false;

  while (i < rawCss.length) {
    const ch = rawCss[i];
    if (inComment) {
      if (ch === '*' && rawCss[i + 1] === '/') {
        out += '*/';
        inComment = false;
        i += 2;
      } else {
        out += ch;
        i += 1;
      }
    } else if (quote) {
      if (ch === '\\') {
        if (rawCss[i + 1] === '\r' && rawCss[i + 2] === '\n') {
          out += '\\\r\n';
          i += 3;
        } else if (i + 1 < rawCss.length) {
          out += ch + rawCss[i + 1];
          i += 2;
        } else {
          i += 1;
        }
      } else if (ch === '\n' || ch === '\r' || ch === '\f') {
        out += quote + ch;
        quote = null;
        i += 1;
      } else {
        out += ch;
        if (ch === quote) {
          quote = null;
        }
        i += 1;
      }
    } else if (ch === '/' && rawCss[i + 1] === '*') {
      out += '/*';
      inComment = true;
      i += 2;
    } else if (ch === '"' || ch === "'") {
      out += ch;
      quote = ch;
      i += 1;
    } else if (canStartCssIdentAt(rawCss, i)) {
      const token = scanCssIdentOrUnquotedUrl(rawCss, i);
      out += token.text;
      if (token.isUnquotedUrl && !token.closed) {
        out += ')';
      }
      i = token.nextIndex;
    } else if (ch === '\\') {
      if (i + 1 < rawCss.length) {
        out += ch + rawCss[i + 1];
        i += 2;
      } else {
        i += 1;
      }
    } else if (ch === '{') {
      depth += 1;
      out += ch;
      i += 1;
    } else if (ch === '}') {
      if (depth > 0) {
        depth -= 1;
      }
      out += ch;
      i += 1;
    } else {
      out += ch;
      i += 1;
    }
  }

  if (inComment) {
    out += '*/';
  }
  if (quote) {
    out += quote;
  }
  if (depth > 0) {
    out += '}'.repeat(depth);
  }

  return out.replace(/<\/(style\b)/gi, '<\\/$1');
};

const hasMeaningfulCss = cssText =>
  trimCssWhitespace(String(cssText || '').replace(/\/\*[\s\S]*?\*\//g, ' '))
    .length > 0;

const flattenCssForMediaWrapper = (balancedCss, outerMedia) => {
  if (!balancedCss || !outerMedia) return [];

  const blocks = [];
  let i = 0;
  let stmtStart = 0;
  let rawChunkStart = 0;
  let stmtIsAtRule = null;
  let stmtHasStrayClosingBrace = false;

  const flushRawChunk = endIndex => {
    const chunk = balancedCss.slice(rawChunkStart, endIndex);
    if (hasMeaningfulCss(chunk)) {
      const trimmed = trimCssWhitespace(chunk);
      blocks.push(
        outerMedia === 'all' ? trimmed : `@media ${outerMedia} {\n${trimmed}\n}`
      );
    }
  };

  while (i < balancedCss.length) {
    const ch = balancedCss[i];
    if (ch === '/' && balancedCss[i + 1] === '*') {
      const closeIndex = balancedCss.indexOf('*/', i + 2);
      i = closeIndex === -1 ? balancedCss.length : closeIndex + 2;
    } else if (isCssWhitespace(ch)) {
      i += 1;
    } else if (ch === '"' || ch === "'") {
      if (stmtIsAtRule === null) stmtIsAtRule = false;
      i = consumeCssStringEnd(balancedCss, i);
    } else if (ch === '@' && canStartCssIdentAt(balancedCss, i + 1)) {
      if (stmtIsAtRule === null) stmtIsAtRule = true;
      i = readCssIdent(balancedCss, i + 1).nextIndex;
    } else if (canStartCssIdentAt(balancedCss, i)) {
      if (stmtIsAtRule === null) stmtIsAtRule = false;
      i = scanCssIdentOrUnquotedUrl(balancedCss, i).nextIndex;
    } else if (ch === '\\') {
      if (stmtIsAtRule === null) stmtIsAtRule = false;
      i += 2;
    } else if (ch === '}') {
      if (stmtIsAtRule === null) stmtIsAtRule = false;
      stmtHasStrayClosingBrace = true;
      i += 1;
    } else if (ch === ';') {
      i += 1;
      if (stmtIsAtRule === true) {
        if (stmtHasStrayClosingBrace && outerMedia !== 'all') {
          flushRawChunk(stmtStart);
          rawChunkStart = i;
        }
        stmtStart = i;
        stmtIsAtRule = null;
        stmtHasStrayClosingBrace = false;
      } else if (stmtIsAtRule === null) {
        stmtIsAtRule = false;
      }
    } else if (ch === '{') {
      const block = consumeCssBlockEnd(balancedCss, i);
      const j = block.nextIndex;

      if (stmtHasStrayClosingBrace) {
        if (outerMedia !== 'all') {
          flushRawChunk(stmtStart);
          rawChunkStart = j;
        }
      } else if (stmtIsAtRule === true) {
        const rawInnerMedia = matchMediaAtRulePrelude(
          balancedCss.slice(stmtStart, i)
        );
        if (rawInnerMedia !== null) {
          flushRawChunk(stmtStart);
          const bodyEnd = block.closed ? j - 1 : j;
          const innerBody = balancedCss.slice(i + 1, Math.max(i + 1, bodyEnd));
          const safeInnerMedia = sanitizeStyleMediaQuery(rawInnerMedia);
          if (safeInnerMedia !== null) {
            const combinedMedia = combineMediaQueries(
              outerMedia,
              safeInnerMedia || 'all'
            );
            if (combinedMedia) {
              blocks.push(
                ...flattenCssForMediaWrapper(innerBody, combinedMedia)
              );
            }
          }
          rawChunkStart = j;
        }
      }

      i = j;
      stmtStart = j;
      stmtIsAtRule = null;
      stmtHasStrayClosingBrace = false;
    } else {
      if (stmtIsAtRule === null) stmtIsAtRule = false;
      i += 1;
    }
  }

  if (stmtHasStrayClosingBrace && outerMedia !== 'all') {
    flushRawChunk(stmtStart);
  } else {
    flushRawChunk(balancedCss.length);
  }
  return blocks;
};

const extractTopLevelCssRules = cssText => {
  const rules = [];
  if (!cssText || typeof cssText !== 'string') return rules;
  let i = 0;
  let preludeStart = 0;
  let stmtIsAtRule = null;
  let preludeHasInvalidToken = false;

  while (i < cssText.length) {
    const ch = cssText[i];
    if (ch === '/' && cssText[i + 1] === '*') {
      const closeIndex = cssText.indexOf('*/', i + 2);
      i = closeIndex === -1 ? cssText.length : closeIndex + 2;
    } else if (isCssWhitespace(ch)) {
      i += 1;
    } else if (ch === '"' || ch === "'") {
      if (stmtIsAtRule === null) stmtIsAtRule = false;
      i = consumeCssStringEnd(cssText, i);
    } else if (ch === '@' && canStartCssIdentAt(cssText, i + 1)) {
      if (stmtIsAtRule === null) stmtIsAtRule = true;
      i = readCssIdent(cssText, i + 1).nextIndex;
    } else if (canStartCssIdentAt(cssText, i)) {
      if (stmtIsAtRule === null) stmtIsAtRule = false;
      i = scanCssIdentOrUnquotedUrl(cssText, i).nextIndex;
    } else if (ch === '\\') {
      if (stmtIsAtRule === null) stmtIsAtRule = false;
      i += 2;
    } else if (ch === '}') {
      if (stmtIsAtRule === null) stmtIsAtRule = false;
      preludeHasInvalidToken = true;
      i += 1;
    } else if (ch === ';') {
      i += 1;
      if (stmtIsAtRule === true) {
        preludeStart = i;
        stmtIsAtRule = null;
        preludeHasInvalidToken = false;
      } else {
        if (stmtIsAtRule === null) stmtIsAtRule = false;
        preludeHasInvalidToken = true;
      }
    } else if (ch === '{') {
      const rawPrelude = cssText.slice(preludeStart, i);
      const prelude = collapseCssWhitespace(
        rawPrelude.replace(/\/\*[\s\S]*?\*\//g, ' ')
      );
      const block = consumeCssBlockEnd(cssText, i);
      const bodyStart = i + 1;
      const bodyEnd = block.closed ? block.nextIndex - 1 : block.nextIndex;
      const body = trimCssWhitespace(
        cssText.slice(bodyStart, Math.max(bodyStart, bodyEnd))
      );
      if (!preludeHasInvalidToken && prelude) {
        if (stmtIsAtRule === true) {
          const mediaQuery = matchMediaAtRulePrelude(rawPrelude);
          if (
            mediaQuery !== null &&
            isUnconditionalScreenMediaQuery(mediaQuery)
          ) {
            rules.push(...extractTopLevelCssRules(body));
          }
        } else if (body) {
          rules.push({
            selectorText: prelude,
            declarationsText: body.replace(/\/\*[\s\S]*?\*\//g, ' '),
          });
        }
      }
      i = block.nextIndex;
      preludeStart = block.nextIndex;
      stmtIsAtRule = null;
      preludeHasInvalidToken = false;
    } else {
      if (stmtIsAtRule === null) stmtIsAtRule = false;
      i += 1;
    }
  }

  return rules;
};

const normalizeStyleMediaElements = rootElement => {
  if (!rootElement || typeof rootElement.querySelectorAll !== 'function') {
    return false;
  }

  const styleElements = rootElement.querySelectorAll('style');
  if (!styleElements.length) return false;

  let modified = false;

  styleElements.forEach(styleEl => {
    const hasMediaAttr = styleEl.hasAttribute('media');
    const rawMedia = hasMediaAttr ? styleEl.getAttribute('media') : '';
    if (hasMediaAttr) {
      styleEl.removeAttribute('media');
      modified = true;
    }

    const safeMedia = sanitizeStyleMediaQuery(rawMedia);
    if (safeMedia === null) {
      styleEl.textContent = '';
      modified = true;
      return;
    }

    const effectiveMedia =
      !safeMedia || /^(?:only[ \t\n\r\f]+)?all$/i.test(safeMedia)
        ? 'all'
        : safeMedia;
    const originalCss = styleEl.textContent || '';

    if (effectiveMedia === 'all' && !cssNeedsMediaFlattening(originalCss)) {
      return;
    }

    const balancedCss = balanceCssForMediaWrapper(originalCss);
    const wrappedBlocks = flattenCssForMediaWrapper(
      balancedCss,
      effectiveMedia
    );
    const normalizedCss = wrappedBlocks.join('\n');
    if (normalizedCss !== trimCssWhitespace(originalCss)) {
      styleEl.textContent = normalizedCss;
      modified = true;
    }
  });

  return modified;
};

const splitCssSelectors = selectorText => {
  const selectors = [];
  let start = 0;
  let parenDepth = 0;
  let bracketDepth = 0;
  let quote = null;

  for (let i = 0; i < selectorText.length; i += 1) {
    const ch = selectorText[i];
    if (quote) {
      if (ch === '\\') {
        i += 1;
      } else if (ch === quote) {
        quote = null;
      }
    } else if (ch === '"' || ch === "'") {
      quote = ch;
    } else if (ch === '(') {
      parenDepth += 1;
    } else if (ch === ')') {
      parenDepth = Math.max(0, parenDepth - 1);
    } else if (ch === '[') {
      bracketDepth += 1;
    } else if (ch === ']') {
      bracketDepth = Math.max(0, bracketDepth - 1);
    } else if (ch === ',' && parenDepth === 0 && bracketDepth === 0) {
      selectors.push(selectorText.slice(start, i).trim());
      start = i + 1;
    }
  }
  selectors.push(selectorText.slice(start).trim());
  return selectors.filter(Boolean);
};

const normalizeCssSelector = rawSelector => {
  const trimmed = String(rawSelector || '').trim();
  if (!trimmed) return '';
  if (/(?:::|:(?:before|after|first-line|first-letter)\b)/i.test(trimmed)) {
    return '';
  }
  return trimmed
    .replace(/^(?:html(?:\s*>\s*|\s+))?body(?:\s*>\s*|\s+)/i, '')
    .trim();
};

const computeSelectorSpecificity = selector => {
  const idCount = (selector.match(/#[a-zA-Z_-][\w-]*/g) || []).length;
  const classAttrPseudoCount = (
    selector.match(/\.[a-zA-Z_-][\w-]*|\[[^\]]+\]|:(?!not\()[a-zA-Z-]+/g) || []
  ).length;
  const tagCount = (
    selector
      .replace(/\[[^\]]+\]/g, '')
      .replace(/[.#][a-zA-Z_-][\w-]*/g, '')
      .replace(/:[a-zA-Z-]+(?:\([^)]*\))?/g, '')
      .match(/\b[a-zA-Z][\w-]*/g) || []
  ).length;
  return [idCount, classAttrPseudoCount, tagCount];
};

const shouldReplaceCascadeEntry = (existing, candidate) => {
  if (!existing) return true;
  for (let i = 0; i < candidate.priority.length; i += 1) {
    if (candidate.priority[i] !== existing.priority[i]) {
      return candidate.priority[i] > existing.priority[i];
    }
  }
  return true;
};

const mergeCascadeDeclaration = (targetMap, prop, entry) => {
  if (shouldReplaceCascadeEntry(targetMap[prop], entry)) {
    targetMap[prop] = entry;
  }
};

const buildCssStyleMap = rootElement => {
  const styleMap = new WeakMap();
  if (!rootElement || typeof rootElement.querySelectorAll !== 'function') {
    return styleMap;
  }

  let ruleOrder = 0;
  rootElement.querySelectorAll('style').forEach(styleEl => {
    const mediaAttr = styleEl.getAttribute('media');
    if (mediaAttr && !isUnconditionalScreenMediaQuery(mediaAttr)) {
      return;
    }
    const rules = extractTopLevelCssRules(styleEl.textContent || '');
    rules.forEach(({ selectorText, declarationsText }) => {
      const declarations = parseCssDeclarations(declarationsText);
      const entries = Object.entries(declarations);
      if (!entries.length) return;

      splitCssSelectors(selectorText).forEach(rawSelector => {
        const selector = normalizeCssSelector(rawSelector);
        if (!selector) return;

        const [idCount, classCount, tagCount] =
          computeSelectorSpecificity(selector);
        ruleOrder += 1;
        const order = ruleOrder;

        try {
          rootElement.querySelectorAll(selector).forEach(matchedEl => {
            let elDeclarations = styleMap.get(matchedEl);
            if (!elDeclarations) {
              elDeclarations = {};
              styleMap.set(matchedEl, elDeclarations);
            }
            entries.forEach(([prop, { value, important }]) => {
              mergeCascadeDeclaration(elDeclarations, prop, {
                value,
                priority: [
                  important ? 1 : 0,
                  1,
                  idCount,
                  classCount,
                  tagCount,
                  order,
                ],
              });
            });
          });
        } catch {
          // Ignore unsupported or malformed CSS selectors
        }
      });
    });
  });

  return styleMap;
};

const getEffectiveStyles = (element, cssStyleMap = null) => {
  const merged = {};
  if (!element || element.nodeType !== Node.ELEMENT_NODE) return {};

  if (element.classList) {
    if (
      UTILITY_DISPLAY_NONE_CLASSES.some(cls => element.classList.contains(cls))
    ) {
      mergeCascadeDeclaration(merged, 'display', {
        value: 'none',
        priority: [0, 0, 0, 1, 0, 0],
      });
    }
    if (UTILITY_SR_ONLY_CLASSES.some(cls => element.classList.contains(cls))) {
      mergeCascadeDeclaration(merged, 'clip', {
        value: 'rect(0, 0, 0, 0)',
        priority: [0, 0, 0, 1, 0, 0],
      });
      mergeCascadeDeclaration(merged, 'overflow', {
        value: 'hidden',
        priority: [0, 0, 0, 1, 0, 0],
      });
    }
  }

  const ruleDeclarations = cssStyleMap?.get(element);
  if (ruleDeclarations) {
    Object.entries(ruleDeclarations).forEach(([prop, entry]) => {
      mergeCascadeDeclaration(merged, prop, entry);
    });
  }

  const inlineDeclarations = parseCssDeclarations(
    element.getAttribute('style')
  );
  Object.entries(inlineDeclarations).forEach(([prop, { value, important }]) => {
    mergeCascadeDeclaration(merged, prop, {
      value,
      priority: [important ? 1 : 0, 2, 0, 0, 0, Number.MAX_SAFE_INTEGER],
    });
  });

  const flat = {};
  Object.entries(merged).forEach(([prop, entry]) => {
    flat[prop] = entry.value;
  });
  return flat;
};

const isZeroCssNumber = value => {
  if (value === undefined || value === null || value === '') return false;
  const match = String(value)
    .trim()
    .match(/^([+-]?(?:\d+\.?\d*|\.\d+))%?$/);
  return Boolean(match && Number(match[1]) === 0);
};

const isZeroCssLength = value => {
  if (value === undefined || value === null || value === '') return false;
  const match = String(value)
    .trim()
    .match(
      /^([+-]?(?:\d+\.?\d*|\.\d+))(?:px|pt|em|rem|ex|ch|cm|mm|in|pc|vh|vw|%)?$/i
    );
  return Boolean(match && Number(match[1]) === 0);
};

const isPositiveCssLength = value => {
  if (value === undefined || value === null || value === '') return false;
  const match = String(value)
    .trim()
    .match(
      /^([+-]?(?:\d+\.?\d*|\.\d+))(?:px|pt|em|rem|ex|ch|cm|mm|in|pc|vh|vw|%)?$/i
    );
  return Boolean(match && Number(match[1]) > 0);
};

const isClippedHidden = (clip, clipPath) => {
  const normalizedClip = String(clip || '')
    .trim()
    .toLowerCase();
  if (
    /^rect\(\s*0(?:px)?\s*,?\s*0(?:px)?\s*,?\s*0(?:px)?\s*,?\s*0(?:px)?\s*\)$/.test(
      normalizedClip
    )
  ) {
    return true;
  }
  const normalizedClipPath = String(clipPath || '')
    .trim()
    .toLowerCase();
  return /^inset\(\s*(?:50%|100%)\s*\)$/.test(normalizedClipPath);
};

const isOverflowClipped = value => value === 'hidden' || value === 'clip';

const isHiddenSubtreeElement = (element, cssStyleMap = null) => {
  if (!element || element.nodeType !== Node.ELEMENT_NODE) return false;
  if (NON_RENDERED_TAGS.has(element.tagName)) return true;
  if (element.hasAttribute('hidden')) return true;

  const styles = getEffectiveStyles(element, cssStyleMap);
  if (
    styles.display === 'none' ||
    styles.visibility === 'hidden' ||
    styles.visibility === 'collapse' ||
    styles['mso-hide'] === 'all' ||
    isZeroCssNumber(styles.opacity)
  ) {
    return true;
  }

  const clipsY =
    isOverflowClipped(styles.overflow) ||
    isOverflowClipped(styles['overflow-y']);
  const clipsX =
    isOverflowClipped(styles.overflow) ||
    isOverflowClipped(styles['overflow-x']);
  if ((clipsX || clipsY) && isClippedHidden(styles.clip, styles['clip-path'])) {
    return true;
  }

  const zeroHeight =
    isZeroCssLength(styles.height) || isZeroCssLength(styles['max-height']);
  const zeroWidth =
    isZeroCssLength(styles.width) || isZeroCssLength(styles['max-width']);

  return (zeroHeight && clipsY) || (zeroWidth && clipsX);
};

const isVisibleImageElement = (element, cssStyleMap = null) => {
  if (
    !element ||
    element.nodeType !== Node.ELEMENT_NODE ||
    element.tagName !== 'IMG'
  ) {
    return false;
  }
  if (isHiddenSubtreeElement(element, cssStyleMap)) return false;

  const src = (element.getAttribute('src') || '').trim();
  if (!src) return false;

  const styles = getEffectiveStyles(element, cssStyleMap);
  const effectiveWidth = styles.width ?? element.getAttribute('width');
  const effectiveHeight = styles.height ?? element.getAttribute('height');
  if (
    isZeroCssLength(effectiveWidth) ||
    isZeroCssLength(effectiveHeight) ||
    isZeroCssLength(styles['max-width']) ||
    isZeroCssLength(styles['max-height'])
  ) {
    return false;
  }
  return true;
};

const hasExplicitZeroMediaDimensions = element => {
  const inline = parseCssDeclarations(element.getAttribute('style'));
  const effectiveWidth = inline.width?.value ?? element.getAttribute('width');
  const effectiveHeight =
    inline.height?.value ?? element.getAttribute('height');
  return (
    isZeroCssLength(effectiveWidth) ||
    isZeroCssLength(effectiveHeight) ||
    isZeroCssLength(inline['max-width']?.value) ||
    isZeroCssLength(inline['max-height']?.value)
  );
};

const isUnresolvedVisibleImage = element =>
  element?.tagName === 'IMG' &&
  Boolean((element.getAttribute('src') || '').trim()) &&
  !element.naturalWidth &&
  !hasExplicitZeroMediaDimensions(element);

const hasUnresolvedVisibleImage = element =>
  isUnresolvedVisibleImage(element) ||
  Array.from(element.querySelectorAll('img[src]')).some(img =>
    isUnresolvedVisibleImage(img)
  );

const isComputedHiddenElement = (element, computed) => {
  if (!element || element.nodeType !== Node.ELEMENT_NODE) return false;
  if (element.hasAttribute('hidden')) return true;

  const inline = parseCssDeclarations(element.getAttribute('style'));
  if (inline['mso-hide']?.value === 'all') return true;
  if (!computed) return false;

  if (
    computed.display === 'none' ||
    computed.visibility === 'hidden' ||
    computed.visibility === 'collapse' ||
    isZeroCssNumber(computed.opacity)
  ) {
    return true;
  }

  const clipsY =
    isOverflowClipped(computed.overflow) ||
    isOverflowClipped(computed.overflowY);
  const clipsX =
    isOverflowClipped(computed.overflow) ||
    isOverflowClipped(computed.overflowX);

  if ((clipsX || clipsY) && isClippedHidden(computed.clip, computed.clipPath)) {
    return true;
  }

  if (
    (isZeroCssLength(computed.maxHeight) && clipsY) ||
    (isZeroCssLength(computed.maxWidth) && clipsX)
  ) {
    return true;
  }

  if (
    (isZeroCssLength(inline.height?.value) && clipsY) ||
    (isZeroCssLength(inline.width?.value) && clipsX)
  ) {
    return true;
  }

  if (!hasUnresolvedVisibleImage(element)) {
    if (
      (isZeroCssLength(computed.height) && clipsY) ||
      (isZeroCssLength(computed.width) && clipsX)
    ) {
      return true;
    }
  }

  return false;
};

const isVisibleRenderedMediaElement = (element, computed) => {
  if (!element || element.nodeType !== Node.ELEMENT_NODE) return false;
  if (isComputedHiddenElement(element, computed)) return false;

  if (element.tagName === 'AUDIO') {
    return element.hasAttribute('controls');
  }

  if (element.tagName === 'IMG') {
    const src = (element.getAttribute('src') || '').trim();
    if (!src) return false;
  }

  if (
    isZeroCssLength(computed?.maxWidth) ||
    isZeroCssLength(computed?.maxHeight)
  ) {
    return false;
  }

  const inline = parseCssDeclarations(element.getAttribute('style'));
  const effectiveWidth = inline.width?.value ?? element.getAttribute('width');
  const effectiveHeight =
    inline.height?.value ?? element.getAttribute('height');

  if (
    (isZeroCssLength(effectiveWidth) &&
      !isPositiveCssLength(computed?.width)) ||
    (isZeroCssLength(effectiveHeight) && !isPositiveCssLength(computed?.height))
  ) {
    return false;
  }

  if (element.tagName === 'IMG') {
    if (
      element.naturalWidth > 0 &&
      (isZeroCssLength(computed?.width) || isZeroCssLength(computed?.height))
    ) {
      return false;
    }
    return true;
  }

  if (isZeroCssLength(computed?.width) || isZeroCssLength(computed?.height)) {
    return false;
  }

  return true;
};

const hasVisibleMedia = (node, cssStyleMap = null) => {
  if (!node || node.nodeType !== Node.ELEMENT_NODE) return false;
  if (isHiddenSubtreeElement(node, cssStyleMap)) return false;
  if (node.tagName === 'IMG') {
    return isVisibleImageElement(node, cssStyleMap);
  }
  return Array.from(node.childNodes).some(child =>
    hasVisibleMedia(child, cssStyleMap)
  );
};

const extractVisibleText = (
  node,
  inheritedZeroFontSize = false,
  cssStyleMap = null
) => {
  if (!node) return '';
  if (node.nodeType === Node.TEXT_NODE) {
    return inheritedZeroFontSize ? '' : node.textContent || '';
  }
  if (node.nodeType !== Node.ELEMENT_NODE) return '';
  if (isHiddenSubtreeElement(node, cssStyleMap)) return '';

  const styles = getEffectiveStyles(node, cssStyleMap);
  const nextZeroFontSize =
    styles['font-size'] !== undefined
      ? isZeroCssLength(styles['font-size'])
      : inheritedZeroFontSize;

  return Array.from(node.childNodes)
    .map(child => extractVisibleText(child, nextZeroFontSize, cssStyleMap))
    .join('');
};

const hasVisibleNodeContent = (
  node,
  inheritedZeroFontSize = false,
  cssStyleMap = null
) => {
  if (!node) return false;
  if (node.nodeType === Node.TEXT_NODE) {
    if (inheritedZeroFontSize) return false;
    return (
      (node.textContent || '').replace(INVISIBLE_OR_SPACE_REGEX, '').length > 0
    );
  }
  if (node.nodeType !== Node.ELEMENT_NODE) return false;
  if (isHiddenSubtreeElement(node, cssStyleMap)) return false;
  if (node.tagName === 'IMG') {
    return isVisibleImageElement(node, cssStyleMap);
  }

  const styles = getEffectiveStyles(node, cssStyleMap);
  const nextZeroFontSize =
    styles['font-size'] !== undefined
      ? isZeroCssLength(styles['font-size'])
      : inheritedZeroFontSize;

  return Array.from(node.childNodes).some(child =>
    hasVisibleNodeContent(child, nextZeroFontSize, cssStyleMap)
  );
};

const isStandaloneQuoteHeader = text =>
  STANDALONE_QUOTE_HEADER_PATTERNS.some(pattern => pattern.test(text));

const endsWithProseSentence = text => {
  if (/[!?]\s*$/.test(text)) return true;
  if (/\.\s*$/.test(text) && !ALLOWED_TRAILING_ABBREV_PATTERN.test(text)) {
    return true;
  }
  return false;
};

const isFromHeaderBlock = (lines, startIndex) => {
  const current = lines[startIndex]?.text;
  if (!current || !FROM_HEADER_PATTERN.test(current)) {
    return false;
  }

  let hasStrongCompanion = false;
  let companionCount = 0;
  let hasEmailAddress = /@/.test(current);

  const maxLookahead = Math.min(lines.length, startIndex + 5);
  for (let i = startIndex + 1; i < maxLookahead; i += 1) {
    const candidate = lines[i]?.text || '';
    if (!ANY_COMPANION_HEADER_PATTERN.test(candidate)) {
      break;
    }
    companionCount += 1;
    if (STRONG_COMPANION_HEADER_PATTERN.test(candidate)) {
      hasStrongCompanion = true;
    }
    if (/@/.test(candidate)) {
      hasEmailAddress = true;
    }
  }

  return (
    hasStrongCompanion ||
    companionCount >= 2 ||
    (companionCount >= 1 && hasEmailAddress)
  );
};

const isWrappedAttributionBlock = (lines, startIndex) => {
  const firstLine = lines[startIndex]?.text;
  if (!firstLine) return false;

  const isEnglishStart = ENGLISH_ATTRIBUTION_START_PATTERN.test(firstLine);
  const isRussianStart =
    !isEnglishStart && RUSSIAN_ATTRIBUTION_START_PATTERN.test(firstLine);

  if (!isEnglishStart && !isRussianStart) return false;
  if (endsWithProseSentence(firstLine)) return false;

  const maxEndIndex = Math.min(
    lines.length - 1,
    startIndex + MAX_WRAPPED_ATTRIBUTION_LINES - 1
  );
  const parts = [firstLine];
  let totalLength = firstLine.length;

  for (let endIndex = startIndex + 1; endIndex <= maxEndIndex; endIndex += 1) {
    const currentLine = lines[endIndex]?.text;
    if (!currentLine) break;
    if (
      isStandaloneQuoteHeader(currentLine) ||
      isFromHeaderBlock(lines, endIndex)
    ) {
      break;
    }

    parts.push(currentLine);
    totalLength += 1 + currentLine.length;
    if (totalLength > MAX_WRAPPED_ATTRIBUTION_LENGTH) break;

    if (ATTRIBUTION_END_PATTERN.test(currentLine)) {
      const combined = parts.join(' ');
      if (
        isEnglishStart &&
        /^On\s+.+\bwrote:\s*$/i.test(combined) &&
        WRAPPED_ENGLISH_SIGNAL_PATTERN.test(combined) &&
        /(?:\d|@)/.test(combined)
      ) {
        return true;
      }
      if (
        isRussianStart &&
        RUSSIAN_ATTRIBUTION_COMBINED_PATTERN.test(combined)
      ) {
        return true;
      }
      return false;
    }

    if (endsWithProseSentence(currentLine)) {
      break;
    }
  }

  return false;
};

export class EmailQuoteExtractor {
  /**
   * Convert non-unconditional `<style media="...">` attributes (such as
   * `media="print"` or responsive queries) into explicit `@media ... { ... }`
   * blocks so downstream sanitizers that strip `<style>` attributes cannot
   * leak print-only or conditional rules onto screen.
   * @param {string} htmlContent
   * @returns {string}
   */
  static normalizeStyleMediaAttributes(htmlContent) {
    if (
      !htmlContent ||
      typeof htmlContent !== 'string' ||
      !/<style\b/i.test(htmlContent)
    ) {
      return htmlContent;
    }

    const doc = new DOMParser().parseFromString(htmlContent, 'text/html');
    if (!normalizeStyleMediaElements(doc)) {
      return htmlContent;
    }

    return doc.documentElement.outerHTML;
  }

  /**
   * Remove quotes from email HTML and return cleaned HTML
   * @param {string} htmlContent - Full HTML content of the email
   * @returns {string} HTML content with quotes removed
   */
  static extractQuotes(htmlContent) {
    const mediaNormalizedHtml =
      typeof htmlContent === 'string' &&
      /<style\b[^>]*\bmedia\b/i.test(htmlContent)
        ? this.normalizeStyleMediaAttributes(htmlContent)
        : htmlContent;
    const tempDiv = document.createElement('div');
    tempDiv.innerHTML = sanitizeHtmlForDom(mediaNormalizedHtml);
    normalizeStyleMediaElements(tempDiv);
    const cssStyleMap = buildCssStyleMap(tempDiv);

    // Remove elements matching class selectors
    QUOTE_INDICATORS.forEach(selector => {
      tempDiv.querySelectorAll(selector).forEach(el => {
        el.remove();
      });
    });

    this.removeTrailingBlockquote(tempDiv);

    // Remove text-based quote header and all following history nodes
    const textQuoteBoundary = this.findTextQuoteBoundary(tempDiv, cssStyleMap);
    if (textQuoteBoundary) {
      this.removeFromBoundary(tempDiv, textQuoteBoundary, cssStyleMap);
    }

    return tempDiv.innerHTML;
  }

  /**
   * Check if HTML content contains any quotes
   * @param {string} htmlContent - Full HTML content of the email
   * @returns {boolean} True if quotes are detected, false otherwise
   */
  static hasQuotes(htmlContent) {
    const mediaNormalizedHtml =
      typeof htmlContent === 'string' &&
      /<style\b[^>]*\bmedia\b/i.test(htmlContent)
        ? this.normalizeStyleMediaAttributes(htmlContent)
        : htmlContent;
    const tempDiv = document.createElement('div');
    tempDiv.innerHTML = sanitizeHtmlForDom(mediaNormalizedHtml);
    const cssStyleMap = buildCssStyleMap(tempDiv);

    // Check for class-based quotes
    // eslint-disable-next-line no-restricted-syntax
    for (const selector of QUOTE_INDICATORS) {
      if (tempDiv.querySelector(selector)) {
        return true;
      }
    }

    if (this.findTrailingBlockquote(tempDiv)) {
      return true;
    }

    return Boolean(this.findTextQuoteBoundary(tempDiv, cssStyleMap));
  }

  /**
   * Check whether sanitized HTML contains real visible content (non-empty
   * visible text after skipping hidden/non-rendered elements, CSS-rule hidden
   * nodes, utility hidden classes, and invisible characters, or visible
   * non-zero-sized rendered images).
   * @param {string} htmlContent - HTML fragment to inspect
   * @returns {boolean}
   */
  static hasVisibleContent(htmlContent) {
    if (!htmlContent || typeof htmlContent !== 'string') return false;

    const mediaNormalizedHtml = /<style\b[^>]*\bmedia\b/i.test(htmlContent)
      ? this.normalizeStyleMediaAttributes(htmlContent)
      : htmlContent;
    const tempDiv = document.createElement('div');
    tempDiv.innerHTML = sanitizeHtmlForDom(mediaNormalizedHtml);
    const cssStyleMap = buildCssStyleMap(tempDiv);

    return hasVisibleNodeContent(tempDiv, false, cssStyleMap);
  }

  /**
   * Inspect a live mounted preview container using computed styles to verify
   * that at least one visible text node or real media element is rendered.
   * @param {Element|null} rootElement
   * @returns {boolean}
   */
  static hasVisibleRenderedDom(rootElement) {
    if (!rootElement || rootElement.nodeType !== Node.ELEMENT_NODE) {
      return false;
    }
    const view =
      rootElement.ownerDocument?.defaultView ||
      (typeof window !== 'undefined' ? window : null);

    const walkRendered = (node, inheritedZeroFontSize = false) => {
      if (!node) return false;
      if (node.nodeType === Node.TEXT_NODE) {
        if (inheritedZeroFontSize) return false;
        return (
          (node.textContent || '').replace(INVISIBLE_OR_SPACE_REGEX, '')
            .length > 0
        );
      }
      if (node.nodeType !== Node.ELEMENT_NODE) return false;
      if (LIVE_NON_RENDERED_TAGS.has(node.tagName)) return false;

      const computed =
        typeof view?.getComputedStyle === 'function'
          ? view.getComputedStyle(node)
          : null;
      if (isComputedHiddenElement(node, computed)) return false;

      if (RENDERED_MEDIA_TAGS.has(node.tagName)) {
        return isVisibleRenderedMediaElement(node, computed);
      }

      const nextZeroFontSize = computed?.fontSize
        ? isZeroCssLength(computed.fontSize)
        : inheritedZeroFontSize;

      return Array.from(node.childNodes).some(child =>
        walkRendered(child, nextZeroFontSize)
      );
    };

    return Array.from(rootElement.childNodes).some(child =>
      walkRendered(child, false)
    );
  }

  /**
   * Collect logical non-empty text lines in document order along with the DOM
   * node boundary needed to truncate from that line onward.
   * @param {Element} rootElement
   * @param {WeakMap|null} cssStyleMap
   * @returns {Array<{text: string, boundaryNode: Node, textSplitIndex: number|null}>}
   */
  static collectLogicalLines(rootElement, cssStyleMap = null) {
    const lines = [];

    const hasNestedBreakOrBlockOrMedia = element =>
      Boolean(element.querySelector('br')) ||
      Array.from(element.querySelectorAll('*')).some(
        desc =>
          BLOCK_TAGS.has(desc.tagName) ||
          isVisibleImageElement(desc, cssStyleMap)
      );

    const walk = (container, inheritedZeroFontSize = false) => {
      let inlineBuffer = [];
      let emittedInContainer = false;
      let pendingLeadingBr = null;

      const flushInline = () => {
        if (!inlineBuffer.length) return;
        const nodes = inlineBuffer;
        inlineBuffer = [];

        const hasBufferMedia = nodes.some(node =>
          hasVisibleMedia(node, cssStyleMap)
        );
        const firstTextNodeIndex = nodes.findIndex(node =>
          Boolean(
            normalizeLine(
              extractVisibleText(node, inheritedZeroFontSize, cssStyleMap)
            )
          )
        );

        const firstBoundary =
          container !== rootElement && !emittedInContainer && !hasBufferMedia
            ? container
            : pendingLeadingBr ||
              (firstTextNodeIndex >= 0 ? nodes[firstTextNodeIndex] : nodes[0]);

        if (
          nodes.length === 1 &&
          nodes[0].nodeType === Node.TEXT_NODE &&
          nodes[0].textContent.includes('\n')
        ) {
          if (inheritedZeroFontSize) return;
          const raw = nodes[0].textContent;
          const wholeNormalized = normalizeLine(raw);
          if (!wholeNormalized) {
            return;
          }

          if (isStandaloneQuoteHeader(wholeNormalized)) {
            lines.push({
              text: wholeNormalized,
              boundaryNode: firstBoundary,
              textSplitIndex: null,
            });
            emittedInContainer = true;
            pendingLeadingBr = null;
            return;
          }

          let offset = 0;
          const rawLines = raw.split('\n');
          let emittedFromTextNode = false;
          rawLines.forEach(rawLine => {
            const normalized = normalizeLine(rawLine);
            if (normalized) {
              const useWholeNode =
                !emittedInContainer && !emittedFromTextNode && offset === 0;
              lines.push({
                text: normalized,
                boundaryNode: useWholeNode ? firstBoundary : nodes[0],
                textSplitIndex: useWholeNode ? null : offset,
              });
              emittedFromTextNode = true;
              emittedInContainer = true;
              pendingLeadingBr = null;
            }
            offset += rawLine.length + 1;
          });
          return;
        }

        const combinedText = normalizeLine(
          nodes
            .map(node =>
              extractVisibleText(node, inheritedZeroFontSize, cssStyleMap)
            )
            .join('')
        );
        if (!combinedText) {
          if (hasBufferMedia) {
            emittedInContainer = true;
            pendingLeadingBr = null;
          }
          return;
        }

        lines.push({
          text: combinedText,
          boundaryNode: firstBoundary,
          textSplitIndex: null,
        });
        emittedInContainer = true;
        pendingLeadingBr = null;
      };

      Array.from(container.childNodes).forEach(child => {
        if (child.nodeType === Node.ELEMENT_NODE) {
          if (isHiddenSubtreeElement(child, cssStyleMap)) {
            return;
          }
          if (child.tagName === 'BR') {
            flushInline();
            if (emittedInContainer && !pendingLeadingBr) {
              pendingLeadingBr = child;
            }
            return;
          }
          if (child.tagName === 'IMG') {
            flushInline();
            if (isVisibleImageElement(child, cssStyleMap)) {
              emittedInContainer = true;
              pendingLeadingBr = null;
            }
            return;
          }
          if (
            BLOCK_TAGS.has(child.tagName) ||
            hasNestedBreakOrBlockOrMedia(child)
          ) {
            flushInline();
            pendingLeadingBr = null;
            const childStyles = getEffectiveStyles(child, cssStyleMap);
            const nextZeroFontSize =
              childStyles['font-size'] !== undefined
                ? isZeroCssLength(childStyles['font-size'])
                : inheritedZeroFontSize;
            walk(child, nextZeroFontSize);
            if (
              hasVisibleNodeContent(child, inheritedZeroFontSize, cssStyleMap)
            ) {
              emittedInContainer = true;
            }
            return;
          }
        }
        inlineBuffer.push(child);
      });

      flushInline();
    };

    walk(rootElement);
    return lines;
  }

  /**
   * Locate the first logical text-based quote boundary in the email DOM.
   * @param {Element} rootElement
   * @param {WeakMap|null} cssStyleMap
   * @returns {{text: string, boundaryNode: Node, textSplitIndex: number|null}|null}
   */
  static findTextQuoteBoundary(rootElement, cssStyleMap = null) {
    const lines = this.collectLogicalLines(rootElement, cssStyleMap);
    for (let i = 0; i < lines.length; i += 1) {
      const line = lines[i];
      if (isStandaloneQuoteHeader(line.text)) {
        return line;
      }
      if (isFromHeaderBlock(lines, i)) {
        return line;
      }
      if (isWrappedAttributionBlock(lines, i)) {
        return line;
      }
    }
    return null;
  }

  /**
   * Remove the boundary node (or trailing slice of a text node) and all
   * following sibling nodes up the ancestor chain to rootElement.
   * @param {Element} rootElement
   * @param {{boundaryNode: Node, textSplitIndex: number|null}} boundary
   * @param {WeakMap|null} cssStyleMap
   */
  static removeFromBoundary(rootElement, boundary, cssStyleMap = null) {
    const { boundaryNode, textSplitIndex } = boundary;
    if (!boundaryNode || !rootElement.contains(boundaryNode)) return;

    let current = boundaryNode;

    if (textSplitIndex !== null && boundaryNode.nodeType === Node.TEXT_NODE) {
      const prefix = boundaryNode.textContent
        .slice(0, textSplitIndex)
        .trimEnd();
      while (boundaryNode.nextSibling) {
        boundaryNode.nextSibling.remove();
      }
      if (prefix) {
        boundaryNode.textContent = prefix;
        current = boundaryNode.parentNode;
      } else {
        const parent = boundaryNode.parentNode;
        boundaryNode.remove();
        current = parent;
      }
    } else {
      const parent = boundaryNode.parentNode;
      while (boundaryNode.nextSibling) {
        boundaryNode.nextSibling.remove();
      }
      boundaryNode.remove();
      current = parent;
    }

    while (current && current !== rootElement) {
      const parent = current.parentNode;
      while (current.nextSibling) {
        current.nextSibling.remove();
      }
      if (
        current.nodeType === Node.ELEMENT_NODE &&
        !this.hasVisibleElementContent(current, cssStyleMap)
      ) {
        current.remove();
      }
      current = parent;
    }
  }

  static hasVisibleElementContent(element, cssStyleMap = null) {
    return hasVisibleNodeContent(element, false, cssStyleMap);
  }

  /**
   * Remove fallback blockquote if it is the last top-level element.
   * @param {Element} rootElement - Root element containing the HTML
   */
  static removeTrailingBlockquote(rootElement) {
    const trailingBlockquote = this.findTrailingBlockquote(rootElement);
    trailingBlockquote?.remove();
  }

  /**
   * Locate a fallback blockquote that is the last top-level element.
   * @param {Element} rootElement - Root element containing the HTML
   * @returns {Element|null} The trailing blockquote element if present
   */
  static findTrailingBlockquote(rootElement) {
    const lastElement = rootElement.lastElementChild;
    if (lastElement?.matches?.(BLOCKQUOTE_FALLBACK_SELECTOR)) {
      return lastElement;
    }
    return null;
  }
}

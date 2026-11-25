const BENIGN_FENCE_RE = /^```(?:json)?[ \t]*\r?\n?([\s\S]*?)\r?\n?```$/i;
const RAW_JSON_OBJECT_RE = /\{\s*(?:"|'[^'\r\n]+'\s*:|\}|$)/;
const JSON_NUM_SRC = '-?\\d+(?:\\.\\d+)?(?:[eE][+-]?\\d+)?';
const SINGLE_JSON_NUM_SRC =
  '(?:-?\\d+\\.\\d+(?:[eE][+-]?\\d+)?|-?\\d+(?:\\.\\d+)?[eE][+-]?\\d+|-\\d+)';
const RAW_JSON_ARRAY_RE = new RegExp(
  `\\[\\s*(?:[{["\\]]|(?:true|false|null)\\s*(?:,|\\]|$)|${JSON_NUM_SRC}\\s*,\\s*(?:[{["]|(?:true|false|null)\\b|${JSON_NUM_SRC}\\s*(?:,|\\]|$)|$)|${SINGLE_JSON_NUM_SRC}\\s*(?:\\]|$)|$)`
);
const JSON_ESCAPE_MAP = {
  '"': '"',
  '\\': '\\',
  '/': '/',
  b: '\b',
  f: '\f',
  n: '\n',
  r: '\r',
  t: '\t',
};
const JSON_ESCAPE_RE = /\\(?:u([0-9a-fA-F]{4})|(["\\/bfnrt]))/g;
const JSON_SCHEMA_FIELD_RE =
  /(?:["']|\{\s*)(?:transcript_items|transcriptItems|segments|dialogue_turns|dialogueTurns|transcript|outcome|speaker_label|speakerLabel|start_sec|startSec)["']?\s*:/i;
const DIARIZED_LINE_RE =
  /^(?:\[(\d{1,2}:\d{2}(?::\d{2})?)\]\s*)?(Сотрудник|Оператор|Клиент|Говорящий|Operator|Client):\s*(.+)$/i;

const CLIENT_TOKENS = new Set([
  'cl',
  'client',
  'customer',
  'patient',
  'contact',
  'user',
  'клиент',
  'пациент',
]);
const OPERATOR_TOKENS = new Set([
  'op',
  'operator',
  'agent',
  'employee',
  'staff',
  'receptionist',
  'assistant',
  'сотрудник',
  'оператор',
]);
const CALLER_TOKENS = new Set(['caller', 'звонящий', 'инициатор']);
const CALLEE_TOKENS = new Set(['callee', 'получатель', 'вызываемый']);

const isDirectJsonArtifact = str =>
  str.includes('```') ||
  RAW_JSON_OBJECT_RE.test(str) ||
  RAW_JSON_ARRAY_RE.test(str) ||
  JSON_SCHEMA_FIELD_RE.test(str);

const unescapeJsonLayer = str =>
  str.replace(JSON_ESCAPE_RE, (_, hex, ch) => {
    if (hex) {
      const code = parseInt(hex, 16);
      return code >= 0xd800 && code <= 0xdfff ? '?' : String.fromCharCode(code);
    }
    return JSON_ESCAPE_MAP[ch];
  });

export const isRawJsonTranscript = value => {
  const str = (value ?? '').toString().trim();
  if (!str) return false;
  if (isDirectJsonArtifact(str)) return true;

  return (
    str.includes('\\') && isDirectJsonArtifact(unescapeJsonLayer(str).trim())
  );
};

const TIMESTAMP_RE = /^\d{1,2}:\d{2}(?::\d{2})?$/;

const extractValidSeconds = value => {
  const candidate = Array.isArray(value) ? value[0] : value;
  if (
    typeof candidate === 'number' &&
    Number.isFinite(candidate) &&
    candidate >= 0
  ) {
    return candidate;
  }
  if (
    typeof candidate === 'string' &&
    /^\d+(?:\.\d+)?$/.test(candidate.trim())
  ) {
    return Number(candidate);
  }
  return null;
};

const formatSeconds = rawSeconds => {
  const num = extractValidSeconds(rawSeconds);
  if (num === null) return '';

  const total = Math.floor(num);
  const mins = String(Math.floor(total / 60)).padStart(2, '0');
  const secs = String(total % 60).padStart(2, '0');
  return `${mins}:${secs}`;
};

const isRecognizedSpeaker = rawSpeaker => {
  const token = (rawSpeaker ?? '').toString().trim().toLowerCase();
  return (
    token === 'ai' ||
    token === 'unknown' ||
    token === 'говорящий' ||
    CALLER_TOKENS.has(token) ||
    CALLEE_TOKENS.has(token) ||
    CLIENT_TOKENS.has(token) ||
    OPERATOR_TOKENS.has(token)
  );
};

const normalizeSpeaker = (
  rawSpeaker,
  { isOutbound = false, isAiVoice = false } = {}
) => {
  const token = (rawSpeaker ?? '').toString().trim().toLowerCase();
  if (!token) return 'unknown';
  if (token === 'ai') return 'ai';
  if (token === 'unknown' || token === 'говорящий') return 'unknown';
  if (CALLER_TOKENS.has(token)) {
    return !isAiVoice && isOutbound ? 'operator' : 'client';
  }
  if (CALLEE_TOKENS.has(token)) {
    return !isAiVoice && isOutbound ? 'client' : 'operator';
  }
  if (CLIENT_TOKENS.has(token)) return 'client';
  if (OPERATOR_TOKENS.has(token)) return 'operator';
  return 'unknown';
};

const hasValidTurnTiming = rawItem => {
  const timingValues = [
    rawItem.start_sec,
    rawItem.startSec,
    rawItem.start,
    rawItem.end_sec,
    rawItem.endSec,
  ];
  const secsValid = timingValues.every(
    val =>
      val === undefined || val === null || extractValidSeconds(val) !== null
  );
  if (!secsValid) return false;
  if (rawItem.timestamp === undefined || rawItem.timestamp === null)
    return true;
  if (typeof rawItem.timestamp !== 'string') return false;
  const trimmed = rawItem.timestamp.trim();
  return !trimmed || TIMESTAMP_RE.test(trimmed);
};

const normalizeRecoveredTurn = (rawItem, options = {}) => {
  const strict = Boolean(options.strict);
  if (Array.isArray(rawItem)) {
    if (rawItem.length < 3) return null;
    const sec = extractValidSeconds(rawItem[0]);
    const text = typeof rawItem[2] === 'string' ? rawItem[2].trim() : '';
    if (
      !text ||
      isRawJsonTranscript(text) ||
      sec === null ||
      (strict && !isRecognizedSpeaker(rawItem[1]))
    ) {
      return null;
    }
    return {
      speaker: normalizeSpeaker(rawItem[1], options),
      timestamp: formatSeconds(sec),
      text,
    };
  }

  if (!rawItem || typeof rawItem !== 'object') return null;

  const text = typeof rawItem.text === 'string' ? rawItem.text.trim() : '';
  if (!text || isRawJsonTranscript(text)) return null;
  if (
    strict &&
    (!isRecognizedSpeaker(rawItem.speaker) || !hasValidTurnTiming(rawItem))
  ) {
    return null;
  }

  const rawSec = rawItem.startSec ?? rawItem.start_sec ?? rawItem.start;
  const cleanTs =
    typeof rawItem.timestamp === 'string' &&
    TIMESTAMP_RE.test(rawItem.timestamp.trim())
      ? rawItem.timestamp.trim()
      : '';
  const timestamp =
    cleanTs ||
    (rawSec !== undefined && rawSec !== null ? formatSeconds(rawSec) : '');

  const normalized = {
    ...rawItem,
    speaker: normalizeSpeaker(rawItem.speaker, options),
    text,
  };
  if (timestamp) normalized.timestamp = timestamp;
  return normalized;
};

const extractJsonCandidate = rawText => {
  const str = (rawText ?? '').toString().trim();
  if (!str) return '';

  const fenceMatch = str.match(BENIGN_FENCE_RE);
  if (fenceMatch) return fenceMatch[1].trim();
  if (str.startsWith('{') || str.startsWith('[')) return str;
  return '';
};

const cleanTextField = value => {
  const str = (value ?? '').toString().trim();
  return !str || isRawJsonTranscript(str) ? '' : str;
};

const cleanTopicsList = rawTopics => {
  if (!Array.isArray(rawTopics)) return [];
  return rawTopics
    .map(topic => (topic ?? '').toString().trim())
    .filter(topic => Boolean(topic) && !isRawJsonTranscript(topic));
};

export const recoverStructuredTranscript = (rawText, options = {}) => {
  const candidate = extractJsonCandidate(rawText);
  if (!candidate) return null;

  try {
    const parsed = JSON.parse(candidate);
    let rawTurns = null;
    let summary = '';
    let topics = [];

    if (Array.isArray(parsed)) {
      rawTurns = parsed;
    } else if (parsed && typeof parsed === 'object') {
      rawTurns =
        parsed.transcriptItems ??
        parsed.transcript_items ??
        parsed.items ??
        parsed.segments ??
        parsed.dialogueTurns ??
        parsed.dialogue_turns;
      summary = cleanTextField(parsed.summary);
      topics = cleanTopicsList(parsed.topics);
    }

    if (!Array.isArray(rawTurns) || rawTurns.length === 0) return null;

    const turns = rawTurns
      .map(item => normalizeRecoveredTurn(item, { ...options, strict: true }))
      .filter(Boolean);
    if (turns.length !== rawTurns.length) return null;

    return { turns, summary, topics };
  } catch {
    return null;
  }
};

const parseDiarizedLines = rawText => {
  const lines = (rawText || '').split('\n').filter(line => line.trim());
  if (!lines.length) return [];

  const turns = lines.flatMap(line => {
    const match = line.trim().match(DIARIZED_LINE_RE);
    if (!match) return [];
    const text = match[3].trim();
    if (!text || isRawJsonTranscript(text)) return [];
    const role = match[2].toLowerCase();
    let speaker = 'operator';
    if (role === 'клиент' || role === 'client') speaker = 'client';
    if (role === 'говорящий') speaker = 'unknown';
    return [
      {
        timestamp: match[1],
        speaker,
        text,
      },
    ];
  });

  return turns.length === lines.length ? turns : [];
};

export const guardCallTranscript = ({
  transcript = '',
  transcriptItems = [],
  summary = '',
  topics = [],
  isOutbound = false,
  isAiVoice = false,
  isCorrupted = false,
} = {}) => {
  const options = { isOutbound, isAiVoice };
  const sourceItems = Array.isArray(transcriptItems) ? transcriptItems : [];
  const hasItemArtifact = sourceItems.some(item =>
    isRawJsonTranscript(item?.text)
  );
  const cleanItems = sourceItems
    .map(item => normalizeRecoveredTurn(item, options))
    .filter(Boolean);

  if (cleanItems.length > 0 && !hasItemArtifact) {
    return {
      dialogueTurns: cleanItems,
      plainTranscript: '',
      isCorrupted: false,
      summary: cleanTextField(summary),
      topics: cleanTopicsList(topics),
    };
  }

  const rawStr = (transcript ?? '').toString();
  if (isRawJsonTranscript(rawStr)) {
    const recovered = recoverStructuredTranscript(rawStr, options);
    if (recovered) {
      const safeTopics = cleanTopicsList(topics);
      return {
        dialogueTurns: recovered.turns,
        plainTranscript: '',
        isCorrupted: false,
        summary: cleanTextField(summary) || recovered.summary,
        topics: safeTopics.length ? safeTopics : recovered.topics,
      };
    }
    return {
      dialogueTurns: [],
      plainTranscript: '',
      isCorrupted: true,
      summary: '',
      topics: [],
    };
  }

  if (hasItemArtifact || (!rawStr.trim() && isCorrupted)) {
    return {
      dialogueTurns: [],
      plainTranscript: '',
      isCorrupted: true,
      summary: '',
      topics: [],
    };
  }

  const lineTurns = parseDiarizedLines(rawStr);
  return {
    dialogueTurns: lineTurns,
    plainTranscript: lineTurns.length ? '' : rawStr,
    isCorrupted: false,
    summary: cleanTextField(summary),
    topics: cleanTopicsList(topics),
  };
};

const speakerFallbackLabel = speaker => {
  if (speaker === 'client') return 'Клиент';
  if (speaker === 'operator') return 'Сотрудник';
  if (speaker === 'ai') return 'AI-агент';
  return 'Говорящий';
};

export const guardAudioTranscript = (rawText, { isCorrupted = false } = {}) => {
  const str = (rawText ?? '').toString();
  if (!str.trim()) {
    return isCorrupted
      ? { text: '', isCorrupted: true, hasContent: true }
      : { text: '', isCorrupted: false, hasContent: false };
  }
  if (!isRawJsonTranscript(str)) {
    return { text: str, isCorrupted: false, hasContent: true };
  }

  const recovered = recoverStructuredTranscript(str);
  if (recovered) {
    const text = recovered.turns
      .map(turn => {
        const prefix = turn.timestamp ? `[${turn.timestamp}] ` : '';
        return `${prefix}${speakerFallbackLabel(turn.speaker)}: ${turn.text}`;
      })
      .join('\n');
    return { text, isCorrupted: false, hasContent: Boolean(text) };
  }

  return { text: '', isCorrupted: true, hasContent: true };
};

import { describe, expect, it } from 'vitest';
import {
  guardAudioTranscript,
  guardCallTranscript,
  isRawJsonTranscript,
  recoverStructuredTranscript,
} from './callTranscriptGuard';

describe('callTranscriptGuard', () => {
  it('detects raw JSON objects, JSON arrays, and markdown code fences without flagging diarized lines', () => {
    expect(isRawJsonTranscript('[00:01] Сотрудник: Добрый день')).toBe(false);
    expect(isRawJsonTranscript('Здравствуйте, хочу записаться')).toBe(false);
    expect(isRawJsonTranscript('```json\n{"segments":[]}\n```')).toBe(true);
    expect(isRawJsonTranscript('{"transcript":"Алло"}')).toBe(true);
    expect(isRawJsonTranscript('[{"speaker":"op","text":"Алло"}]')).toBe(true);
    expect(isRawJsonTranscript('[[0, "op", "Алло"]]')).toBe(true);
  });

  it('recovers unambiguous structured turns from fenced JSON and maps outbound vs inbound caller/callee roles', () => {
    const raw = [
      '```json',
      JSON.stringify({
        summary: 'Подтверждение записи.',
        outcome: 'booked',
        topics: ['запись'],
        transcript_items: [
          { speaker: 'callee', start_sec: 1, text: 'Алло, слушаю' },
          { speaker: 'caller', start_sec: 4, text: 'Здравствуйте, клиника' },
        ],
      }),
      '```',
    ].join('\n');

    const outbound = recoverStructuredTranscript(raw, { isOutbound: true });
    expect(outbound).toEqual({
      summary: 'Подтверждение записи.',
      topics: ['запись'],
      turns: [
        {
          speaker: 'client',
          start_sec: 1,
          timestamp: '00:01',
          text: 'Алло, слушаю',
        },
        {
          speaker: 'operator',
          start_sec: 4,
          timestamp: '00:04',
          text: 'Здравствуйте, клиника',
        },
      ],
    });

    const inbound = recoverStructuredTranscript(raw, { isOutbound: false });
    expect(inbound.turns.map(turn => turn.speaker)).toEqual([
      'operator',
      'client',
    ]);
  });

  it('flags unrecoverable raw JSON and segment-level raw JSON as corrupted', () => {
    expect(
      guardCallTranscript({
        transcript: '```json\n{"segments":[{"id":1',
      })
    ).toEqual({
      dialogueTurns: [],
      plainTranscript: '',
      isCorrupted: true,
      summary: '',
      topics: [],
    });

    expect(
      guardCallTranscript({
        transcript: '[00:01] Сотрудник: Добрый день',
        transcriptItems: [
          {
            speaker: 'operator',
            timestamp: '00:01',
            text: '{"segments":[{"text":"nested"}]}',
          },
        ],
      })
    ).toEqual({
      dialogueTurns: [],
      plainTranscript: '',
      isCorrupted: true,
      summary: '',
      topics: [],
    });
  });

  it('sanitizes audio transcripts by recovering valid JSON or marking corrupted blobs', () => {
    expect(guardAudioTranscript('Plain voice note')).toEqual({
      text: 'Plain voice note',
      isCorrupted: false,
      hasContent: true,
    });

    const recoverable = JSON.stringify({
      items: [
        [2, 'op', 'Добрый день'],
        [5, 'cl', 'Здравствуйте'],
      ],
    });
    expect(guardAudioTranscript(recoverable)).toEqual({
      text: '[00:02] Сотрудник: Добрый день\n[00:05] Клиент: Здравствуйте',
      isCorrupted: false,
      hasContent: true,
    });

    expect(guardAudioTranscript('```json\n{"transcript": "broken')).toEqual({
      text: '',
      isCorrupted: true,
      hasContent: true,
    });
  });

  it('maintains 100% parity on embedded JSON, Unicode keys, truncated JSON, and benign bracketed speech', () => {
    const rawJsonArtifacts = [
      '{"реплика":"Здравствуйте"} Да',
      'Да {"реплика":"Здравствуйте"} спасибо',
      'Результат: {"реплика":"Здравствуйте"}',
      '["Добрый день"] Да',
      'Да ["Добрый день","Спасибо"] спасибо',
      'Ответ модели: ["Добрый день","Спасибо"]',
      'Ответ модели: []',
      'Текст: {}',
      '{"summary":"truncated',
      'Результат: {"реплика',
      'Результат: {',
      '["Добрый день',
      'Ответ модели: ["Добрый день',
      'Ответ: [{"text":"Алло"',
      'Ответ: [',
    ];
    rawJsonArtifacts.forEach(sample => {
      expect(isRawJsonTranscript(sample)).toBe(true);
    });

    const benignSpeech = [
      '{пауза} Да, подтверждаю.',
      'Да, {пауза} подтверждаю.',
      'Да, подтверждаю {пауза}',
      '[смех] Хорошо',
      'Хорошо, [пауза] подтверждаю',
      'Подтверждаю [неразборчиво]',
      '[00:01] Сотрудник: {пауза} Да, подтверждаю.',
      '[1,5 сек] Да, слушаю',
    ];
    benignSpeech.forEach(sample => {
      expect(isRawJsonTranscript(sample)).toBe(false);
    });

    expect(guardAudioTranscript('{пауза} Да, подтверждаю.')).toEqual({
      text: '{пауза} Да, подтверждаю.',
      isCorrupted: false,
      hasContent: true,
    });
    expect(
      guardCallTranscript({
        transcript: '[00:01] Клиент: {пауза} Да, подтверждаю.',
      }).dialogueTurns
    ).toEqual([
      {
        timestamp: '00:01',
        speaker: 'client',
        text: '{пауза} Да, подтверждаю.',
      },
    ]);
  });

  it('detects double-encoded JSON fragments and float/scientific numeric arrays while preserving benign speech', () => {
    const doubleEncodedCyrillic =
      'Ответ модели: ' +
      JSON.stringify(JSON.stringify({ текст: 'Здравствуйте' }));
    const unicodeEscapedJson =
      'Ответ: "{"\\u0442\\u0435\\u043a\\u0441\\u0442":"\\u0414\\u0430"}"';
    const escapedSegments = 'Префикс {"segments":[]}';
    const numericArrays = [
      'Ответ: [0.8,1e-3]',
      '[-1.5, 2.0e+2]',
      '[1e-3]',
      '[0.8]',
      '[-42]',
    ];

    [
      doubleEncodedCyrillic,
      unicodeEscapedJson,
      escapedSegments,
      ...numericArrays,
    ].forEach(sample => {
      expect(isRawJsonTranscript(sample)).toBe(true);
      expect(guardAudioTranscript(sample)).toEqual({
        text: '',
        isCorrupted: true,
        hasContent: true,
      });
    });

    [
      '{пауза} Алло',
      '[пауза] Алло',
      '[1,5 сек] Да, слушаю',
      'Клиент сказал: "Алло"',
    ].forEach(sample => {
      expect(isRawJsonTranscript(sample)).toBe(false);
    });

    expect(guardAudioTranscript('', { isCorrupted: true })).toEqual({
      text: '',
      isCorrupted: true,
      hasContent: true,
    });
    expect(guardAudioTranscript('', { isCorrupted: false })).toEqual({
      text: '',
      isCorrupted: false,
      hasContent: false,
    });
  });

  it('rejects malformed legacy items with boolean start_sec and preserves startSec=65 parity across items and segments', () => {
    const malformedItems = JSON.stringify({
      items: [{ speaker: 'caller', start_sec: true, text: 'Алло' }],
    });
    expect(guardCallTranscript({ transcript: malformedItems })).toEqual({
      dialogueTurns: [],
      plainTranscript: '',
      isCorrupted: true,
      summary: '',
      topics: [],
    });
    expect(guardAudioTranscript(malformedItems)).toEqual({
      text: '',
      isCorrupted: true,
      hasContent: true,
    });

    const validItems = JSON.stringify({
      items: [{ speaker: 'caller', startSec: 65, text: 'Алло' }],
    });
    const validSegments = JSON.stringify({
      segments: [{ speaker: 'caller', startSec: 65, text: 'Алло' }],
    });
    expect(
      guardCallTranscript({ transcript: validItems }).dialogueTurns
    ).toEqual(guardCallTranscript({ transcript: validSegments }).dialogueTurns);
    expect(
      guardCallTranscript({ transcript: validItems }).dialogueTurns[0].timestamp
    ).toBe('01:05');
  });
});

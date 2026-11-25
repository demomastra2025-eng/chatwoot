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
});

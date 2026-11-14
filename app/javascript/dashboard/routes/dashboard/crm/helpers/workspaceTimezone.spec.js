import { afterEach, describe, expect, it, vi } from 'vitest';
import { formatWorkspaceTimestamp } from './workspaceTimezone';

const months = [
  'қаң.',
  'ақп.',
  'нау.',
  'сәу.',
  'мам.',
  'мау.',
  'шіл.',
  'там.',
  'қыр.',
  'қаз.',
  'қар.',
  'жел.',
];
const nativeParts = Intl.DateTimeFormat.prototype.formatToParts;

afterEach(() => vi.restoreAllMocks());

describe('workspace timestamp with stripped Kazakh ICU data', () => {
  it.each(months.map((month, index) => [index + 1, month]))(
    'replaces M%s with %s using the workspace month across a UTC boundary',
    (month, expected) => {
      vi.spyOn(
        Intl.DateTimeFormat.prototype,
        'formatToParts'
      ).mockImplementation(function parts(date) {
        return nativeParts
          .call(this, date)
          .map(part =>
            part.type === 'month'
              ? { ...part, value: `M${String(month).padStart(2, '0')}` }
              : part
          );
      });
      const value = new Date(Date.UTC(2026, month - 1, 0, 20));
      const text = formatWorkspaceTimestamp(value, 'kk-KZ', 'Asia/Almaty');
      expect(text).toContain(expected);
      expect(text).toContain('01:00');
      expect(text).not.toMatch(/M\d{2}/);
    }
  );

  it.each(['kk-KZ', 'ru-RU', 'en-US'])(
    'preserves the native timestamp when ICU has %s data',
    locale => {
      const value = '2026-11-14T20:00:00Z';
      const native = new Intl.DateTimeFormat(locale, {
        day: 'numeric',
        month: 'short',
        year: 'numeric',
        hour: '2-digit',
        minute: '2-digit',
        timeZone: 'Asia/Almaty',
      }).format(new Date(value));
      expect(formatWorkspaceTimestamp(value, locale, 'Asia/Almaty')).toBe(
        native
      );
    }
  );

  it.each([null, '', 'invalid date'])('ignores invalid timestamp %s', value => {
    expect(formatWorkspaceTimestamp(value, 'kk', 'Asia/Almaty')).toBe('');
  });
});

import { describe, expect, it } from 'vitest';
import {
  buildCoherentFunnelValues,
  channelDotColor,
  clampPercent,
  computeReportPeriods,
  formatCurrencyKzt,
  formatDeltaBadge,
  formatMinorCurrency,
  hasNumericField,
  normalizeTimeZone,
  resolveAccountTimezone,
  safePercent,
} from './reportV2Helper';

const fakeT = key => (key === 'REPORTS_V2.UNITS.PP_SHORT' ? 'п.п.' : key);

describe('reportV2Helper (Deloitte funnel & KPI helpers)', () => {
  it('clamps percentages to 0..100 and handles invalid numbers', () => {
    expect(clampPercent(1000)).toBe(100);
    expect(clampPercent(-12)).toBe(0);
    expect(clampPercent(42.6)).toBe(42.6);
    expect(clampPercent(Number.NaN)).toBe(0);
  });

  it('computes safePercent within 0..100 even when numerator exceeds denominator', () => {
    expect(safePercent(80, 8)).toBe(100);
    expect(safePercent(1, 4)).toBe(25);
    expect(safePercent(5, 0)).toBe(0);
  });

  it('enforces strictly monotonic funnel values', () => {
    expect(buildCoherentFunnelValues([8, 80, 45])).toEqual([8, 8, 8]);
    expect(buildCoherentFunnelValues([100, 45, 38])).toEqual([100, 45, 38]);
    expect(buildCoherentFunnelValues([10, -5, 2])).toEqual([10, 0, 0]);
    expect(buildCoherentFunnelValues([0, 20, 10])).toEqual([0, 0, 0]);
  });

  it('formats delta badges with direction and handles inverted metrics and percentage points', () => {
    expect(formatDeltaBadge(120, 100, fakeT)).toEqual({
      label: '+20%',
      tone: 'up',
    });
    expect(formatDeltaBadge(80, 100, fakeT)).toEqual({
      label: '-20%',
      tone: 'down',
    });
    expect(formatDeltaBadge(80, 100, fakeT, { invert: true })).toEqual({
      label: '-20%',
      tone: 'up',
    });
    expect(
      formatDeltaBadge(92.5, 88.0, fakeT, { isPercentPoint: true })
    ).toEqual({
      label: '+4,5 п.п.',
      tone: 'up',
    });
    expect(formatDeltaBadge(100, 100, fakeT)).toEqual({
      label: '0%',
      tone: 'flat',
    });
    expect(formatDeltaBadge(10, null, fakeT)).toBeNull();
  });

  it('maps channels to distinct executive dot colors with fallback', () => {
    expect(channelDotColor('Channel::Whatsapp', 'WhatsApp')).toBe('#16A34A');
    expect(channelDotColor('Channel::Instagram', 'IG')).toBe('#E11D48');
    expect(channelDotColor('Channel::Voice', 'Wazo')).toBe('#2563EB');
    expect(channelDotColor('', 'Other')).toBe('#6352E8');
  });

  it('QA R2 #11: computes DST-safe zoned boundaries for Europe/Berlin 23h spring-forward and 25h fall-back days', () => {
    const spring = computeReportPeriods({
      preset: 'custom',
      customFrom: '2026-03-29',
      customTo: '2026-03-29',
      timeZone: 'Europe/Berlin',
    });
    expect(spring.untilExclusive - spring.since).toBe(82_800);
    expect(spring.until).toBe(spring.untilExclusive - 1);

    const autumn = computeReportPeriods({
      preset: 'custom',
      customFrom: '2026-10-25',
      customTo: '2026-10-25',
      timeZone: 'Europe/Berlin',
    });
    expect(autumn.untilExclusive - autumn.since).toBe(90_000);
  });

  it('QA R2 #13 & #14: handles non-finite inputs without NaN and formats zero-base growth as absolute delta (not +100%)', () => {
    expect(buildCoherentFunnelValues([10, 'bad', 3])).toEqual([10, 0, 0]);
    expect(formatDeltaBadge(100, 0, fakeT)).toEqual({
      label: '+100',
      tone: 'up',
    });
  });

  it('QA R3 #6 & #12: aligns Santiago 2026-09-06 DST, maps Rails short TZ names, tightens hasNumericField, and formats zero-base money deltas', () => {
    const santiago = computeReportPeriods({
      preset: 'custom',
      customFrom: '2026-09-06',
      customTo: '2026-09-06',
      timeZone: 'America/Santiago',
    });
    expect(new Date(santiago.since * 1000).toISOString()).toBe(
      '2026-09-06T04:00:00.000Z'
    );
    expect(santiago.untilExclusive - santiago.since).toBe(82_800);

    expect(normalizeTimeZone('Berlin')).toBe('Europe/Berlin');
    expect(resolveAccountTimezone({ reporting_timezone: 'Berlin' })).toBe(
      'Europe/Berlin'
    );
    const berlinShort = computeReportPeriods({
      preset: 'custom',
      customFrom: '2026-03-29',
      customTo: '2026-03-29',
      timeZone: 'Berlin',
    });
    expect(berlinShort.untilExclusive - berlinShort.since).toBe(82_800);

    expect(hasNumericField({ a: 0 }, 'a')).toBe(true);
    expect(hasNumericField({ a: '42.5' }, 'a')).toBe(true);
    expect(hasNumericField({ a: true }, 'a')).toBe(false);
    expect(hasNumericField({ a: false }, 'a')).toBe(false);
    expect(hasNumericField({ a: '   ' }, 'a')).toBe(false);
    expect(hasNumericField({ a: [] }, 'a')).toBe(false);
    expect(hasNumericField({ a: {} }, 'a')).toBe(false);

    const kztDelta = formatDeltaBadge(10000, 0, fakeT, {
      localeCode: 'ru-RU',
      formatAbsolute: diff => formatCurrencyKzt(diff, 'ru-RU'),
    });
    expect(kztDelta.label).toContain('+10');
    expect(kztDelta.label).toContain('₸');
    expect(kztDelta.label).not.toContain('1 000 000');

    const minorDelta = formatDeltaBadge(1000000, 0, fakeT, {
      localeCode: 'ru-RU',
      formatAbsolute: diff => formatMinorCurrency(diff, 'KZT', 'ru-RU'),
    });
    expect(minorDelta.label).toBe('+10 000 ₸');
    expect(minorDelta.tone).toBe('up');
  });
});

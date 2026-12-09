import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import {
  clearMessageHighlight,
  triggerMessageHighlight,
  useMessageHighlight,
} from '../useMessageHighlight';

describe('useMessageHighlight', () => {
  beforeEach(() => {
    vi.useFakeTimers();
    clearMessageHighlight();
  });

  afterEach(() => {
    clearMessageHighlight();
    vi.useRealTimers();
  });

  it('highlights a message id and clears it automatically after duration', () => {
    const { isHighlighted } = useMessageHighlight(14313);
    expect(isHighlighted.value).toBe(false);

    triggerMessageHighlight(14313, 2800);
    expect(isHighlighted.value).toBe(true);

    vi.advanceTimersByTime(2799);
    expect(isHighlighted.value).toBe(true);

    vi.advanceTimersByTime(1);
    expect(isHighlighted.value).toBe(false);
  });

  it('switches highlight cleanly when a second jump happens before the first expires', () => {
    const first = useMessageHighlight(101);
    const second = useMessageHighlight(202);

    triggerMessageHighlight(101, 2800);
    expect(first.isHighlighted.value).toBe(true);
    expect(second.isHighlighted.value).toBe(false);

    vi.advanceTimersByTime(1500);
    triggerMessageHighlight(202, 2800);
    expect(first.isHighlighted.value).toBe(false);
    expect(second.isHighlighted.value).toBe(true);

    vi.advanceTimersByTime(2000);
    expect(second.isHighlighted.value).toBe(true);

    vi.advanceTimersByTime(800);
    expect(second.isHighlighted.value).toBe(false);
  });
});

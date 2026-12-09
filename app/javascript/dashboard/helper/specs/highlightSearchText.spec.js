import { describe, it, expect } from 'vitest';
import {
  applyDomTextHighlight,
  clearDomTextHighlight,
  hasSearchQueryMatch,
  splitTextBySearchQuery,
} from '../highlightSearchText';

describe('highlightSearchText', () => {
  it('splits plain text case-insensitively and preserves regex metacharacters', () => {
    const segments = splitTextBySearchQuery(
      'Скидка 50% (контрольный) 50%',
      '50%'
    );
    expect(segments).toEqual([
      { text: 'Скидка ', match: false },
      { text: '50%', match: true },
      { text: ' (контрольный) ', match: false },
      { text: '50%', match: true },
    ]);
    expect(hasSearchQueryMatch('Контрольный номер 47', 'НОМЕР 47')).toBe(true);
    expect(hasSearchQueryMatch('Контрольный номер 47', 'номер 99')).toBe(false);
  });

  it('highlights text nodes inside DOM without corrupting links, images, or injecting HTML', () => {
    const container = document.createElement('span');
    container.innerHTML =
      'Привет <a href="https://example.com/test">test link</a> <img class="apple-emoji" alt="🔥" /> <strong>test</strong>';

    const count = applyDomTextHighlight(container, 'test', { active: true });

    expect(count).toBe(2);
    const marks = container.querySelectorAll('mark[data-in-chat-search-mark]');
    expect(marks).toHaveLength(2);
    expect(marks[0].textContent).toBe('test');
    expect(marks[0].classList.contains('onelink-search-mark--active')).toBe(
      true
    );
    expect(container.querySelector('a').getAttribute('href')).toBe(
      'https://example.com/test'
    );
    expect(container.querySelector('img.apple-emoji').getAttribute('alt')).toBe(
      '🔥'
    );

    clearDomTextHighlight(container);
    expect(
      container.querySelectorAll('mark[data-in-chat-search-mark]')
    ).toHaveLength(0);
    expect(container.textContent).toContain('test link');
  });

  it('treats HTML-like search queries strictly as literal text (no XSS)', () => {
    const container = document.createElement('span');
    container.textContent = 'Literal <img src=x onerror=alert(1)> payload';

    const count = applyDomTextHighlight(container, '<img src=x');

    expect(count).toBe(1);
    expect(container.querySelectorAll('img')).toHaveLength(0);
    expect(
      container.querySelector('mark[data-in-chat-search-mark]').textContent
    ).toBe('<img src=x');
  });
});

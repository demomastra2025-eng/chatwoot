import { describe, it, expect, vi } from 'vitest';
import { EmailQuoteExtractor } from '../emailQuoteExtractor.js';

const SAMPLE_EMAIL_HTML = `
<p>method</p>
<blockquote>
<p>On Mon, Sep 29, 2025 at 5:18 PM John <a href="mailto:shivam@one-link.kz">shivam@one-link.kz</a> wrote:</p>
<p>Hi</p>
<blockquote>
<p>On Mon, Sep 29, 2025 at 5:17 PM Shivam Mishra <a href="mailto:shivam@one-link.kz">shivam@one-link.kz</a> wrote:</p>
<p>Yes, it is.</p>
<p>On Mon, Sep 29, 2025 at 5:16 PM John from Shaneforwoot &lt; shaneforwoot@gmail.com&gt; wrote:</p>
<blockquote>
<p>Hey</p>
<p>On Mon, Sep 29, 2025 at 4:59 PM John shivam@one-link.kz wrote:</p>
<p>This is another quoted quoted text reply</p>
<p>This is nice</p>
<p>On Mon, Sep 29, 2025 at 4:21 PM John from Shaneforwoot &lt; &gt; shaneforwoot@gmail.com&gt; wrote:</p>
<p>Hey there, this is a reply from Chatwoot, notice the quoted text</p>
<p>Hey there</p>
<p>This is an email text, enjoy reading this</p>
<p>-- Shivam Mishra, Chatwoot</p>
</blockquote>
</blockquote>
</blockquote>
`;

const EMAIL_WITH_SIGNATURE = `
<p>Latest reply here.</p>
<p>Thanks,</p>
<p>Jane Doe</p>
<blockquote>
  <p>On Mon, Sep 22, Someone wrote:</p>
  <p>Previous reply content</p>
</blockquote>
`;

const EMAIL_WITH_FOLLOW_UP_CONTENT = `
<blockquote>
  <p>Inline quote that should stay</p>
</blockquote>
<p>Internal note follows</p>
<p>Regards,</p>
`;

describe('EmailQuoteExtractor', () => {
  it('removes blockquote-based quotes from the email body', () => {
    const cleanedHtml = EmailQuoteExtractor.extractQuotes(SAMPLE_EMAIL_HTML);

    const container = document.createElement('div');
    container.innerHTML = cleanedHtml;

    expect(container.querySelectorAll('blockquote').length).toBe(0);
    expect(container.textContent?.trim()).toBe('method');
    expect(container.textContent).not.toContain(
      'On Mon, Sep 29, 2025 at 5:18 PM'
    );
  });

  it('keeps blockquote fallback when it is not the last top-level element', () => {
    const cleanedHtml = EmailQuoteExtractor.extractQuotes(
      EMAIL_WITH_FOLLOW_UP_CONTENT
    );

    const container = document.createElement('div');
    container.innerHTML = cleanedHtml;

    expect(container.querySelector('blockquote')).not.toBeNull();
    expect(container.lastElementChild?.tagName).toBe('P');
  });

  it('detects quote indicators in nested blockquotes', () => {
    const result = EmailQuoteExtractor.hasQuotes(SAMPLE_EMAIL_HTML);
    expect(result).toBe(true);
  });

  it('does not flag blockquotes that are followed by other elements', () => {
    expect(EmailQuoteExtractor.hasQuotes(EMAIL_WITH_FOLLOW_UP_CONTENT)).toBe(
      false
    );
  });

  it('returns false when no quote indicators are present', () => {
    const html = '<p>Plain content</p>';
    expect(EmailQuoteExtractor.hasQuotes(html)).toBe(false);
  });

  it('removes trailing blockquotes while preserving trailing signatures', () => {
    const cleanedHtml = EmailQuoteExtractor.extractQuotes(EMAIL_WITH_SIGNATURE);

    expect(cleanedHtml).toContain('<p>Thanks,</p>');
    expect(cleanedHtml).toContain('<p>Jane Doe</p>');
    expect(cleanedHtml).not.toContain('<blockquote');
  });

  it('detects quotes for trailing blockquotes even when signatures follow text', () => {
    expect(EmailQuoteExtractor.hasQuotes(EMAIL_WITH_SIGNATURE)).toBe(true);
  });

  it('detects and removes Russian forwarded/replied quote headers', () => {
    const russianEmail = `
      <div>
        <p>Добрый день, всё получили.</p>
        <div>вт, 26 нояб. 2026 г. в 12:00, Иван &lt;ivan@example.com&gt; пишет:</div>
        <blockquote>Предыдущее сообщение</blockquote>
      </div>
    `;
    expect(EmailQuoteExtractor.hasQuotes(russianEmail)).toBe(true);
    const cleaned = EmailQuoteExtractor.extractQuotes(russianEmail);
    expect(cleaned).toContain('Добрый день, всё получили.');
    expect(cleaned).not.toContain('пишет:');
  });

  describe('HTML sanitization', () => {
    it('removes onerror handlers from img tags in extractQuotes', () => {
      const maliciousHtml = '<p>Hello</p><img src="x" onerror="alert(1)">';
      const cleanedHtml = EmailQuoteExtractor.extractQuotes(maliciousHtml);

      expect(cleanedHtml).not.toContain('onerror');
      expect(cleanedHtml).toContain('<p>Hello</p>');
    });

    it('removes onerror handlers from img tags in hasQuotes', () => {
      const maliciousHtml = '<p>Hello</p><img src="x" onerror="alert(1)">';
      // Should not throw and should safely check for quotes
      const result = EmailQuoteExtractor.hasQuotes(maliciousHtml);
      expect(result).toBe(false);
    });

    it('removes script tags in extractQuotes', () => {
      const maliciousHtml =
        '<p>Content</p><script>alert("xss")</script><p>More</p>';
      const cleanedHtml = EmailQuoteExtractor.extractQuotes(maliciousHtml);

      expect(cleanedHtml).not.toContain('<script');
      expect(cleanedHtml).not.toContain('alert');
      expect(cleanedHtml).toContain('<p>Content</p>');
      expect(cleanedHtml).toContain('<p>More</p>');
    });

    it('removes onclick handlers in extractQuotes', () => {
      const maliciousHtml = '<p onclick="alert(1)">Click me</p>';
      const cleanedHtml = EmailQuoteExtractor.extractQuotes(maliciousHtml);

      expect(cleanedHtml).not.toContain('onclick');
      expect(cleanedHtml).toContain('Click me');
    });

    it('removes javascript: URLs in extractQuotes', () => {
      const maliciousHtml = '<a href="javascript:alert(1)">Link</a>';
      const cleanedHtml = EmailQuoteExtractor.extractQuotes(maliciousHtml);

      // eslint-disable-next-line no-script-url
      expect(cleanedHtml).not.toContain('javascript:');
      expect(cleanedHtml).toContain('Link');
    });

    it('removes encoded payloads with event handlers in extractQuotes', () => {
      const maliciousHtml =
        '<img src="x" id="PHNjcmlwdD5hbGVydCgxKTwvc2NyaXB0Pg==" onerror="eval(atob(this.id))">';
      const cleanedHtml = EmailQuoteExtractor.extractQuotes(maliciousHtml);

      expect(cleanedHtml).not.toContain('onerror');
      expect(cleanedHtml).not.toContain('eval');
    });
  });

  describe('text-based quote boundaries and visible content checks', () => {
    it('removes English On...wrote header together with all subsequent history paragraphs', () => {
      const html = `
        <div>
          <p>Latest reply with approval.</p>
          <p>On Mon, Nov 20, 2026 at 12:00 PM Alice &lt;alice@example.test&gt; wrote:</p>
          <p>Earlier history paragraph 1.</p>
          <div>Earlier history paragraph 2.</div>
        </div>
      `;

      expect(EmailQuoteExtractor.hasQuotes(html)).toBe(true);
      const cleaned = EmailQuoteExtractor.extractQuotes(html);
      expect(cleaned).toContain('Latest reply with approval.');
      expect(cleaned).not.toContain('On Mon, Nov 20, 2026');
      expect(cleaned).not.toContain('Earlier history paragraph 1.');
      expect(cleaned).not.toContain('Earlier history paragraph 2.');
    });

    it('detects and removes Forwarded message marker without .gmail_quote class', () => {
      const html = `
        <div>
          <p>Please check the forwarded specifications below.</p>
          <div>---------- Forwarded message ---------</div>
          <div>From: Alice &lt;alice@example.test&gt;</div>
          <div>Date: Mon, Nov 20, 2026 at 12:00 PM</div>
          <div>Subject: Specs</div>
          <p>Original forwarded content.</p>
        </div>
      `;

      expect(EmailQuoteExtractor.hasQuotes(html)).toBe(true);
      const cleaned = EmailQuoteExtractor.extractQuotes(html);
      expect(cleaned).toContain(
        'Please check the forwarded specifications below.'
      );
      expect(cleaned).not.toContain('Forwarded message');
      expect(cleaned).not.toContain('Original forwarded content.');
    });

    it('matches Russian attribution headers containing inline HTML markup', () => {
      const html = `
        <div>
          <p>Добрый день, договор согласован.</p>
          <p>Пт, 20 нояб. 2026 г. в 12:00, <b>Иван Иванов</b> &lt;<a href="mailto:ivan@example.test">ivan@example.test</a>&gt; написал:</p>
          <p>Прошу проверить правки.</p>
          <p>С уважением, Иван</p>
        </div>
      `;

      expect(EmailQuoteExtractor.hasQuotes(html)).toBe(true);
      const cleaned = EmailQuoteExtractor.extractQuotes(html);
      expect(cleaned).toContain('Добрый день, договор согласован.');
      expect(cleaned).not.toContain('Иван Иванов');
      expect(cleaned).not.toContain('Прошу проверить правки.');
      expect(cleaned).not.toContain('С уважением, Иван');
    });

    it('detects Russian От:/Отправлено: header block with bold inline labels', () => {
      const html = `
        <div>
          <p>Принято в работу.</p>
          <p><b>От:</b> Иван Иванов &lt;ivan@example.test&gt;</p>
          <p><b>Отправлено:</b> 20 ноября 2026 г. 12:00</p>
          <p><b>Кому:</b> Поддержка</p>
          <p><b>Тема:</b> Счёт №14</p>
          <p>Предыдущий текст письма.</p>
        </div>
      `;

      expect(EmailQuoteExtractor.hasQuotes(html)).toBe(true);
      const cleaned = EmailQuoteExtractor.extractQuotes(html);
      expect(cleaned).toContain('Принято в работу.');
      expect(cleaned).not.toContain('Отправлено:');
      expect(cleaned).not.toContain('Предыдущий текст письма.');
    });

    it('preserves ordinary business lines starting with From: when no companion mail headers follow', () => {
      const html = `
        <div>
          <p>From: Almaty warehouse, dispatch 10 boxes before 17:00.</p>
          <p>Please send the tracking number once shipped.</p>
        </div>
      `;

      expect(EmailQuoteExtractor.hasQuotes(html)).toBe(false);
      const cleaned = EmailQuoteExtractor.extractQuotes(html);
      expect(cleaned).toContain(
        'From: Almaty warehouse, dispatch 10 boxes before 17:00.'
      );
      expect(cleaned).toContain(
        'Please send the tracking number once shipped.'
      );
    });

    it('ignores empty layout tables and zero-width characters in hasVisibleContent', () => {
      expect(
        EmailQuoteExtractor.hasVisibleContent(
          '<table><tr><td></td></tr></table>'
        )
      ).toBe(false);
      expect(
        EmailQuoteExtractor.hasVisibleContent(
          '<div>\u200B\u200C\u200D\uFEFF\u00AD\u2060&nbsp;</div>'
        )
      ).toBe(false);
      expect(EmailQuoteExtractor.hasVisibleContent('<div>&#8203;</div>')).toBe(
        false
      );
      expect(
        EmailQuoteExtractor.hasVisibleContent(
          '<table><tr><td>Real content</td></tr></table>'
        )
      ).toBe(true);
      expect(
        EmailQuoteExtractor.hasVisibleContent(
          '<img src="https://example.test/logo.png">'
        )
      ).toBe(true);
      expect(EmailQuoteExtractor.hasVisibleContent('<img alt="no-src">')).toBe(
        false
      );
    });

    it('collapses 3+ line wrapped On...wrote headers separated by <br>', () => {
      const html = `
        <div>
          <p>Latest reply text.</p>
          <div>On Tue, 24 Nov 2026,<br>Jane Doe<br>wrote:<br>Quoted history line 1<br>Quoted history line 2</div>
        </div>
      `;

      expect(EmailQuoteExtractor.hasQuotes(html)).toBe(true);
      const cleaned = EmailQuoteExtractor.extractQuotes(html);
      expect(cleaned).toContain('Latest reply text.');
      expect(cleaned).not.toContain('On Tue, 24 Nov 2026');
      expect(cleaned).not.toContain('Jane Doe');
      expect(cleaned).not.toContain('Quoted history line 1');
    });

    it('collapses 4-line wrapped Russian attribution while preserving non-quote prose', () => {
      const wrappedRu = `
        <div>
          <p>Ответ согласован.</p>
          <div>Вт, 24 нояб. 2026 г.<br>в 10:00<br>Иван Петров<br>написал(а):<br>Старая переписка</div>
        </div>
      `;

      expect(EmailQuoteExtractor.hasQuotes(wrappedRu)).toBe(true);
      const cleanedRu = EmailQuoteExtractor.extractQuotes(wrappedRu);
      expect(cleanedRu).toContain('Ответ согласован.');
      expect(cleanedRu).not.toContain('Старая переписка');

      const businessProse = `
        <div>
          <p>On Monday we discussed the 2026 roadmap with the team.</p>
          <p>Please send the updated deck by Friday.</p>
          <p>Here is what our client wrote:</p>
          <p>We need delivery next week.</p>
        </div>
      `;
      expect(EmailQuoteExtractor.hasQuotes(businessProse)).toBe(false);
    });

    it('keeps reply images visible when placed before a quote header in the same HTML block', () => {
      const withBr =
        '<div><img src="https://example.test/reply.png"><br>On Tue, 24 Nov 2026, Jane wrote:<br>Old history</div>';

      expect(EmailQuoteExtractor.hasQuotes(withBr)).toBe(true);
      const cleanedWithBr = EmailQuoteExtractor.extractQuotes(withBr);
      expect(cleanedWithBr).toContain('https://example.test/reply.png');
      expect(cleanedWithBr).not.toContain('On Tue, 24 Nov 2026');
      expect(cleanedWithBr).not.toContain('Old history');
      expect(EmailQuoteExtractor.hasVisibleContent(cleanedWithBr)).toBe(true);

      const withoutBr =
        '<div><img src="https://example.test/reply.png">On Tue, 24 Nov 2026,<br>Jane Doe<br>wrote:<br>Old history</div>';
      const cleanedWithoutBr = EmailQuoteExtractor.extractQuotes(withoutBr);
      expect(cleanedWithoutBr).toContain('https://example.test/reply.png');
      expect(cleanedWithoutBr).not.toContain('Old history');
    });

    it('treats hidden preheaders and sanitizer-stripped tags like iframe as non-visible', () => {
      expect(
        EmailQuoteExtractor.hasVisibleContent(
          '<div style="display:none">Preheader text</div>'
        )
      ).toBe(false);
      expect(
        EmailQuoteExtractor.hasVisibleContent(
          '<div style="display: none !important; max-height: 0; overflow: hidden;">Preheader</div>'
        )
      ).toBe(false);
      expect(
        EmailQuoteExtractor.hasVisibleContent(
          '<span style="visibility: hidden">Hidden text</span>'
        )
      ).toBe(false);
      expect(
        EmailQuoteExtractor.hasVisibleContent(
          '<div style="opacity: 0">Transparent text</div>'
        )
      ).toBe(false);
      expect(
        EmailQuoteExtractor.hasVisibleContent(
          '<div style="font-size: 0">Zero font preheader</div>'
        )
      ).toBe(false);
      expect(
        EmailQuoteExtractor.hasVisibleContent(
          '<div style="height: 0; overflow: hidden">Zero height</div>'
        )
      ).toBe(false);
      expect(
        EmailQuoteExtractor.hasVisibleContent('<div hidden>Hidden attr</div>')
      ).toBe(false);
      expect(
        EmailQuoteExtractor.hasVisibleContent(
          '<div style="mso-hide: all">Outlook preheader</div>'
        )
      ).toBe(false);
      expect(
        EmailQuoteExtractor.hasVisibleContent(
          '<iframe src="https://example.test/embed"></iframe>'
        )
      ).toBe(false);
      expect(
        EmailQuoteExtractor.hasVisibleContent(
          '<div style="font-size: 0"><img src="https://example.test/banner.png"></div>'
        )
      ).toBe(true);
      expect(
        EmailQuoteExtractor.hasVisibleContent(
          '<div style="font-size: 0"><span style="font-size: 14px">Visible text</span></div>'
        )
      ).toBe(true);
    });

    it('treats CSS-class-hidden preheaders and utility hidden classes as non-visible', () => {
      const styleDisplayNone =
        '<style>.preheader { display: none; }</style><div class="preheader">Hidden preview</div><div>---------- Forwarded message ---------<br>Forwarded invoice details</div>';
      expect(EmailQuoteExtractor.hasQuotes(styleDisplayNone)).toBe(true);
      expect(
        EmailQuoteExtractor.hasVisibleContent(
          EmailQuoteExtractor.extractQuotes(styleDisplayNone)
        )
      ).toBe(false);

      const headStyleDisplayNone =
        '<html><head><style>.preheader { display: none !important; }</style></head><body><div class="preheader">Hidden preview</div><div>---------- Forwarded message ---------<br>Body</div></body></html>';
      expect(
        EmailQuoteExtractor.hasVisibleContent(
          EmailQuoteExtractor.extractQuotes(headStyleDisplayNone)
        )
      ).toBe(false);

      const cssVariants = [
        '<style>.pre { visibility: hidden; }</style><div class="pre">Hidden</div>',
        '<style>.pre { opacity: 0; }</style><div class="pre">Hidden</div>',
        '<style>.pre { font-size: 0; }</style><div class="pre">Hidden</div>',
        '<style>.pre { max-height: 0; overflow: hidden; }</style><div class="pre">Hidden</div>',
        '<style>.pre { mso-hide: all; }</style><div class="pre">Hidden</div>',
        '<style>#pre { display: none; }</style><div id="pre">Hidden</div>',
        '<style>div[bad:::selector] { display: none; } .pre { display: none; }</style><div class="pre">Hidden</div>',
        '<div class="hidden">Utility hidden</div>',
        '<div class="d-none">Bootstrap hidden</div>',
        '<span class="sr-only">Screen reader hidden</span>',
      ];
      cssVariants.forEach(html => {
        expect(EmailQuoteExtractor.hasVisibleContent(html)).toBe(false);
      });

      // Inline override beats non-important class rule; @media print does not hide screen text
      expect(
        EmailQuoteExtractor.hasVisibleContent(
          '<style>.pre { display: none; }</style><div class="pre" style="display: block">Visible override</div>'
        )
      ).toBe(true);
      expect(
        EmailQuoteExtractor.hasVisibleContent(
          '<style>@media print { .reply { display: none; } }</style><div class="reply">Visible on screen</div>'
        )
      ).toBe(true);
    });

    it('treats zero-dimension tracking images as non-visible while keeping real images visible', () => {
      const zeroImages = [
        '<img src="https://example.test/pixel.gif" width="0" height="0">',
        '<img src="https://example.test/pixel.gif" width="0">',
        '<img src="https://example.test/pixel.gif" height="0">',
        '<img src="https://example.test/pixel.gif" width="0px" height="0px">',
        '<img src="https://example.test/pixel.gif" width="0.0" height="0%">',
        '<style>.pixel { width: 0; height: 0; }</style><img class="pixel" src="https://example.test/pixel.gif">',
      ];
      zeroImages.forEach(imgHtml => {
        expect(EmailQuoteExtractor.hasVisibleContent(imgHtml)).toBe(false);
        const forwarded = `${imgHtml}<div>---------- Forwarded message ---------<br>Forwarded body</div>`;
        expect(
          EmailQuoteExtractor.hasVisibleContent(
            EmailQuoteExtractor.extractQuotes(forwarded)
          )
        ).toBe(false);
      });

      expect(
        EmailQuoteExtractor.hasVisibleContent(
          '<img src="https://example.test/photo.png" width="300" height="200">'
        )
      ).toBe(true);
      expect(
        EmailQuoteExtractor.hasVisibleContent(
          '<img src="https://example.test/photo.png">'
        )
      ).toBe(true);
    });

    it('preserves !important display override over higher-specificity hiding rule before quote', () => {
      const html =
        '<style>#intro{display:none}.show{display:block!important}</style><p class="show" id="intro">Updated amount 240</p><div class="gmail_quote">Old quoted history</div>';

      expect(EmailQuoteExtractor.hasQuotes(html)).toBe(true);
      const unquoted = EmailQuoteExtractor.extractQuotes(html);
      expect(unquoted).toContain('display:block!important');
      expect(unquoted).toContain('Updated amount 240');
      expect(unquoted).not.toContain('Old quoted history');
      expect(EmailQuoteExtractor.hasVisibleContent(unquoted)).toBe(true);
    });

    it('ignores non-screen <style media="print"> on screen and rewrites media attribute into @media', () => {
      const printQuoted =
        '<style media="print">.details{display:none}</style><p class="details" id="intro">Updated amount 240</p><div class="gmail_quote">Old quoted history</div>';

      expect(EmailQuoteExtractor.hasQuotes(printQuoted)).toBe(true);
      expect(EmailQuoteExtractor.hasVisibleContent(printQuoted)).toBe(true);

      const unquoted = EmailQuoteExtractor.extractQuotes(printQuoted);
      expect(unquoted).toContain('@media print');
      expect(unquoted).not.toMatch(/<style[^>]*\bmedia=/i);
      expect(unquoted).toContain('Updated amount 240');
      expect(unquoted).not.toContain('Old quoted history');
      expect(EmailQuoteExtractor.hasVisibleContent(unquoted)).toBe(true);

      const normalizedFull =
        EmailQuoteExtractor.normalizeStyleMediaAttributes(printQuoted);
      expect(normalizedFull).toContain('@media print');
      expect(normalizedFull).not.toMatch(/<style[^>]*\bmedia=/i);
      expect(normalizedFull).toContain('Updated amount 240');
      expect(normalizedFull).toContain('Old quoted history');

      // Other non-screen / conditional media attributes do not hide screen text
      expect(
        EmailQuoteExtractor.hasVisibleContent(
          '<style media="speech">.details{display:none}</style><p class="details">Visible</p>'
        )
      ).toBe(true);
      expect(
        EmailQuoteExtractor.hasVisibleContent(
          '<style media="(max-width: 600px)">.details{display:none}</style><p class="details">Visible</p>'
        )
      ).toBe(true);

      // Unconditional screen/all media attributes still apply statically on screen
      expect(
        EmailQuoteExtractor.hasVisibleContent(
          '<style media="screen">.details{display:none}</style><p class="details">Hidden</p>'
        )
      ).toBe(false);
      expect(
        EmailQuoteExtractor.hasVisibleContent(
          '<style media="screen, print">.details{display:none}</style><p class="details">Hidden</p>'
        )
      ).toBe(false);

      // Malformed media attribute or stray closing brace cannot escape @media print
      const breakoutAttempt =
        '<style media="print} .details{display:none} @media print{">.details{display:none}</style><p class="details">Still visible</p>';
      const sanitizedBreakout =
        EmailQuoteExtractor.normalizeStyleMediaAttributes(breakoutAttempt);
      expect(sanitizedBreakout).not.toContain('display:none');
      expect(EmailQuoteExtractor.hasVisibleContent(sanitizedBreakout)).toBe(
        true
      );

      const strayBraceAttempt =
        '<style media="print">} .details{display:none}</style><p class="details">Still visible</p>';
      const sanitizedStrayBrace =
        EmailQuoteExtractor.normalizeStyleMediaAttributes(strayBraceAttempt);
      expect(sanitizedStrayBrace).not.toContain('display:none');
      expect(EmailQuoteExtractor.hasVisibleContent(sanitizedStrayBrace)).toBe(
        true
      );

      const strayBraceWithFollowingPrintRule =
        '<style media="print">} .details{display:none} .print-note{display:none}</style><p class="details">Still visible</p>';
      const sanitizedFollowingPrint =
        EmailQuoteExtractor.normalizeStyleMediaAttributes(
          strayBraceWithFollowingPrintRule
        );
      expect(sanitizedFollowingPrint).toContain('@media print');
      expect(sanitizedFollowingPrint).toContain('.print-note{display:none}');
      expect(sanitizedFollowingPrint).not.toContain('.details{display:none}');
      expect(
        EmailQuoteExtractor.hasVisibleContent(sanitizedFollowingPrint)
      ).toBe(true);
    });

    it('preserves nested @media rules inside <style media> by flattening combined media queries', () => {
      const nestedMediaHtml = [
        '<style>.mobile { display: none; } @media (max-width: 600px) { .desktop { display: none; } }</style>',
        '<style media="(max-width: 600px)">@media (max-width: 480px) { .mobile { display: block; } }</style>',
        '<p class="desktop">Updated amount 240</p>',
        '<p class="mobile">Updated amount 240</p>',
        '<div class="gmail_quote"><p>Prior quoted history</p></div>',
      ].join('');

      const nestedUnquoted = EmailQuoteExtractor.extractQuotes(nestedMediaHtml);
      expect(nestedUnquoted).toContain(
        '@media (max-width: 600px) and (max-width: 480px)'
      );
      expect(nestedUnquoted).toContain('.mobile { display: block; }');
      expect(nestedUnquoted).not.toMatch(/<style[^>]*\bmedia=/i);
      expect(nestedUnquoted).not.toContain('Prior quoted history');

      const nestedFull =
        EmailQuoteExtractor.normalizeStyleMediaAttributes(nestedMediaHtml);
      expect(nestedFull).toContain(
        '@media (max-width: 600px) and (max-width: 480px)'
      );
      expect(nestedFull).toContain('.mobile { display: block; }');
      expect(nestedFull).toContain('Prior quoted history');

      // Deeply nested @media and cascade order with surrounding rules
      const mixedOrderHtml =
        '<style media="(max-width: 800px)">.a{color:red}@media (max-width: 600px){@media (max-width: 480px){.a{color:blue}}}.a{font-weight:bold}</style><p class="a">Text</p>';
      const mixedNormalized =
        EmailQuoteExtractor.normalizeStyleMediaAttributes(mixedOrderHtml);
      const redPos = mixedNormalized.indexOf('.a{color:red}');
      const bluePos = mixedNormalized.indexOf('.a{color:blue}');
      const boldPos = mixedNormalized.indexOf('.a{font-weight:bold}');
      expect(redPos).toBeGreaterThan(-1);
      expect(bluePos).toBeGreaterThan(redPos);
      expect(boldPos).toBeGreaterThan(bluePos);
      expect(mixedNormalized).toContain(
        '@media (max-width: 800px) and (max-width: 600px) and (max-width: 480px)'
      );
    });

    it('preserves braces inside quoted CSS string literals inside <style media>', () => {
      const quotedBracesHtml = [
        '<style>.mobile{display:none}</style>',
        '<style media="screen and (min-width: 1px)">.mobile{font-family:"Sample {Sans}",sans-serif;display:block}</style>',
        '<p class="mobile">Updated amount 240</p>',
        '<div class="gmail_quote"><p>Prior quoted history</p></div>',
      ].join('');

      const quotedBracesFull =
        EmailQuoteExtractor.normalizeStyleMediaAttributes(quotedBracesHtml);
      expect(quotedBracesFull).toContain('@media screen and (min-width: 1px)');
      expect(quotedBracesFull).toContain(
        '.mobile{font-family:"Sample {Sans}",sans-serif;display:block}'
      );

      const quotedBracesUnquoted =
        EmailQuoteExtractor.extractQuotes(quotedBracesHtml);
      expect(quotedBracesUnquoted).toContain(
        '.mobile{font-family:"Sample {Sans}",sans-serif;display:block}'
      );

      // Single-quoted and escaped quotes with braces also preserved
      const singleQuotedHtml =
        '<style media="(max-width: 600px)">.mobile{font-family:\'Brand } { \\\'Mono\\\'\',monospace;display:block}</style><p class="mobile">Text</p>';
      const singleQuotedNormalized =
        EmailQuoteExtractor.normalizeStyleMediaAttributes(singleQuotedHtml);
      expect(singleQuotedNormalized).toContain('@media (max-width: 600px)');
      expect(singleQuotedNormalized).toContain('display:block');
    });

    it('preserves unclosed CSS rules, strings, and comments at EOF inside <style media>', () => {
      const unclosedEofHtml = [
        '<style>.mobile{display:none}</style>',
        '<style media="screen and (min-width: 1px)">.mobile{display:block</style>',
        '<p class="mobile">Updated amount 240</p>',
        '<div class="gmail_quote"><p>Prior quoted history</p></div>',
      ].join('');

      const unclosedEofFull =
        EmailQuoteExtractor.normalizeStyleMediaAttributes(unclosedEofHtml);
      expect(unclosedEofFull).toContain('@media screen and (min-width: 1px)');
      expect(unclosedEofFull).toContain('.mobile{display:block}');

      const unclosedEofUnquoted =
        EmailQuoteExtractor.extractQuotes(unclosedEofHtml);
      expect(unclosedEofUnquoted).toContain('.mobile{display:block}');

      // Unclosed comment and unclosed string with trailing backslash at EOF
      const unclosedCommentHtml =
        '<style media="(max-width: 600px)">.mobile{display:block;/* eof</style><p class="mobile">Ok</p>';
      const normalizedComment =
        EmailQuoteExtractor.normalizeStyleMediaAttributes(unclosedCommentHtml);
      expect(normalizedComment).toContain('.mobile{display:block;/* eof*/}');

      const unclosedStaticHtml =
        '<style>.preheader{display:none</style><p class="preheader">Hidden</p>';
      expect(EmailQuoteExtractor.hasVisibleContent(unclosedStaticHtml)).toBe(
        false
      );
    });

    it('blocks @media breakout attempts via stray braces, disjoint nested media, unclosed comment attrs, and bad strings', () => {
      const trailingMediaBreakout =
        '<style media="print">} .secret { display: none } @media print {</style><p class="secret">Visible</p>';
      const sanitizedTrailing =
        EmailQuoteExtractor.normalizeStyleMediaAttributes(
          trailingMediaBreakout
        );
      expect(sanitizedTrailing).not.toContain('.secret { display: none }');
      expect(EmailQuoteExtractor.hasVisibleContent(sanitizedTrailing)).toBe(
        true
      );

      const disjointMediaBreakout =
        '<style media="print">} @media screen { .secret { display: none } }</style><p class="secret">Visible</p>';
      const sanitizedDisjoint =
        EmailQuoteExtractor.normalizeStyleMediaAttributes(
          disjointMediaBreakout
        );
      expect(sanitizedDisjoint).not.toContain('.secret');

      const unclosedCommentAttrBreakout =
        '<style media="print /*">.secret { display: none } /* */</style><p class="secret">Visible</p>';
      const sanitizedCommentAttr =
        EmailQuoteExtractor.normalizeStyleMediaAttributes(
          unclosedCommentAttrBreakout
        );
      expect(sanitizedCommentAttr).toContain('@media print');
      expect(sanitizedCommentAttr).toContain('.secret { display: none }');
      expect(EmailQuoteExtractor.hasVisibleContent(sanitizedCommentAttr)).toBe(
        true
      );

      const newlineBadStringBreakout =
        '<style media="print">.a{content:"unclosed\n} } .secret{display:none}</style><p class="secret">Visible</p>';
      const sanitizedBadString =
        EmailQuoteExtractor.normalizeStyleMediaAttributes(
          newlineBadStringBreakout
        );
      expect(sanitizedBadString).toContain('@media print');
      expect(EmailQuoteExtractor.hasVisibleContent(sanitizedBadString)).toBe(
        true
      );
    });

    it('does not treat unloaded images with UA overflow:clip and 0px height as hidden in live DOM', () => {
      const container = document.createElement('div');
      container.innerHTML =
        '<img src="https://example.test/photo.png" width="96">';
      document.body.appendChild(container);

      const img = container.querySelector('img');
      const getComputedStyleSpy = vi
        .spyOn(window, 'getComputedStyle')
        .mockImplementation(el => {
          if (el === img) {
            return {
              display: 'inline',
              visibility: 'visible',
              opacity: '1',
              overflow: 'clip',
              overflowX: 'clip',
              overflowY: 'clip',
              clip: 'auto',
              clipPath: 'none',
              width: '96px',
              height: '0px',
              maxWidth: '100%',
              maxHeight: 'none',
              fontSize: '14px',
            };
          }
          return {
            display: 'block',
            visibility: 'visible',
            opacity: '1',
            overflow: 'visible',
            overflowX: 'visible',
            overflowY: 'visible',
            clip: 'auto',
            clipPath: 'none',
            width: 'auto',
            height: 'auto',
            maxWidth: 'none',
            maxHeight: 'none',
            fontSize: '14px',
          };
        });

      try {
        expect(EmailQuoteExtractor.hasVisibleRenderedDom(container)).toBe(true);

        // Once loaded with naturalWidth > 0, a 0px computed height IS hidden
        Object.defineProperty(img, 'naturalWidth', {
          configurable: true,
          value: 96,
        });
        expect(EmailQuoteExtractor.hasVisibleRenderedDom(container)).toBe(
          false
        );
      } finally {
        getComputedStyleSpy.mockRestore();
        container.remove();
      }
    });

    it('flattens nested @media and preserves outer media list conditions when media includes screen', () => {
      const screenListNestedHtml = [
        '<style>.mobile{display:none}@media(max-width:480px){.desktop{display:none}}</style>',
        '<style media="screen, (max-width: 600px)">@media (max-width: 600px) { @media (max-width: 480px) { .mobile { display: block } } }</style>',
        '<p class="desktop">Updated amount 240</p>',
        '<p class="mobile">Updated amount 240</p>',
        '<div class="gmail_quote"><p>Prior quoted history</p></div>',
      ].join('');

      const normalizedFull =
        EmailQuoteExtractor.normalizeStyleMediaAttributes(screenListNestedHtml);
      expect(normalizedFull).not.toMatch(/<style[^>]*\bmedia=/i);
      expect(normalizedFull).toContain(
        '@media screen and (max-width: 600px) and (max-width: 480px), (max-width: 600px) and (max-width: 480px)'
      );
      expect(normalizedFull).toContain('.mobile { display: block }');

      const unquoted = EmailQuoteExtractor.extractQuotes(screenListNestedHtml);
      expect(unquoted).toContain(
        '@media screen and (max-width: 600px) and (max-width: 480px), (max-width: 600px) and (max-width: 480px)'
      );
      expect(unquoted).toContain('.mobile { display: block }');
      expect(unquoted).not.toContain('Prior quoted history');

      // Print emulation check: (screen OR max-width:600px) AND (print OR max-width:480px)
      // must drop screen+print and never emit bare `print`
      const printComboHtml = [
        '<style media="screen, (max-width: 600px)">',
        '@media print, (max-width: 480px) { .mobile { display: block } }',
        '</style>',
        '<p class="mobile">Updated amount 240</p>',
      ].join('');
      const printComboNormalized =
        EmailQuoteExtractor.normalizeStyleMediaAttributes(printComboHtml);
      expect(printComboNormalized).toContain(
        '@media screen and (max-width: 480px), print and (max-width: 600px), (max-width: 600px) and (max-width: 480px)'
      );
      expect(printComboNormalized).not.toMatch(/@media[^{]*\bprint\s*[,{]/i);

      // Disjoint print inside media="screen" is discarded
      const screenThenPrint =
        '<style media="screen">@media print { .only-print { display: none } }</style><p class="only-print">Visible</p>';
      const normalizedDisjoint =
        EmailQuoteExtractor.normalizeStyleMediaAttributes(screenThenPrint);
      expect(normalizedDisjoint).not.toContain('.only-print');
    });

    it('preserves token boundaries for CSS comments in <style media> attributes and nested @media preludes', () => {
      const commentedAttrHtml = [
        '<style>.mobile{display:none}</style>',
        '<style media="screen/**/and/**/(min-width: 1px)">.mobile{display:block}</style>',
        '<p class="mobile">Updated amount 240</p>',
        '<div class="gmail_quote"><p>Prior quoted history</p></div>',
      ].join('');

      const normalizedAttr =
        EmailQuoteExtractor.normalizeStyleMediaAttributes(commentedAttrHtml);
      expect(normalizedAttr).toContain('@media screen and (min-width: 1px)');
      expect(normalizedAttr).toContain('.mobile{display:block}');

      const unquotedAttr = EmailQuoteExtractor.extractQuotes(commentedAttrHtml);
      expect(unquotedAttr).toContain('@media screen and (min-width: 1px)');
      expect(unquotedAttr).toContain('.mobile{display:block}');

      const commentedNestedHtml = [
        '<style>.mobile{display:none}</style>',
        '<style media="screen and (min-width: 1px)">@media/**/only/**/screen/**/and/**/(min-width:1px){.mobile{display:block}}</style>',
        '<p class="mobile">Updated amount 240</p>',
        '<div class="gmail_quote"><p>Prior quoted history</p></div>',
      ].join('');

      const normalizedNested =
        EmailQuoteExtractor.normalizeStyleMediaAttributes(commentedNestedHtml);
      expect(normalizedNested).toContain(
        '@media screen and (min-width: 1px) and (min-width:1px)'
      );
      expect(normalizedNested).toContain('.mobile{display:block}');

      const commentedParenNestedHtml =
        '<style media="screen/**/and/**/(min-width: 1px)">/* lead */@media/**/(max-width: 480px)/* tail */{.mobile{display:block}}</style><p class="mobile">Ok</p>';
      const normalizedParenNested =
        EmailQuoteExtractor.normalizeStyleMediaAttributes(
          commentedParenNestedHtml
        );
      expect(normalizedParenNested).toContain(
        '@media screen and (min-width: 1px) and (max-width: 480px)'
      );
      expect(normalizedParenNested).toContain('.mobile{display:block}');

      // Unclosed comment in media attribute closes at EOF per CSS Syntax Level 3
      const unclosedPrintCommentAttr =
        '<style media="print /* open">.secondary{display:none}</style><p class="secondary">Visible on screen</p>';
      const normalizedUnclosedPrint =
        EmailQuoteExtractor.normalizeStyleMediaAttributes(
          unclosedPrintCommentAttr
        );
      expect(normalizedUnclosedPrint).toContain('@media print');
      expect(normalizedUnclosedPrint).toContain('.secondary{display:none}');
      expect(
        EmailQuoteExtractor.hasVisibleContent(unclosedPrintCommentAttr)
      ).toBe(true);
      expect(
        EmailQuoteExtractor.hasVisibleContent(normalizedUnclosedPrint)
      ).toBe(true);

      const unclosedScreenCommentAttr =
        '<style media="screen/*unclosed">.secret{display:none}</style><p class="secret">Hidden</p>';
      const normalizedUnclosedScreen =
        EmailQuoteExtractor.normalizeStyleMediaAttributes(
          unclosedScreenCommentAttr
        );
      expect(normalizedUnclosedScreen).toContain('@media screen');
      expect(normalizedUnclosedScreen).toContain('.secret{display:none}');

      // Unmatched closing comment token in media attribute is still rejected
      const strayCommentCloseAttr =
        '<style media="print */ .secret{display:none}">.secret{display:none}</style><p class="secret">Visible</p>';
      expect(
        EmailQuoteExtractor.normalizeStyleMediaAttributes(strayCommentCloseAttr)
      ).not.toContain('display:none');
    });

    it('handles braces inside unquoted url(...) tokens and safely closes unclosed url( at EOF', () => {
      const balancedBracesUrlHtml = [
        '<style>.mobile{display:none}</style>',
        '<style media="screen and (min-width: 1px)">.bg{background:url(https://example.com/a{1}b.png)}@media (min-width: 1px){.mobile{display:block}}</style>',
        '<p class="mobile">Updated amount 240</p>',
        '<div class="gmail_quote"><p>Prior quoted history</p></div>',
      ].join('');

      const normalizedBalancedUrl =
        EmailQuoteExtractor.normalizeStyleMediaAttributes(
          balancedBracesUrlHtml
        );
      expect(normalizedBalancedUrl).toContain(
        'url(https://example.com/a{1}b.png)'
      );
      expect(normalizedBalancedUrl).toContain('.mobile{display:block}');
      expect(
        (
          normalizedBalancedUrl.match(
            /@media screen and \(min-width: 1px\)/g
          ) || []
        ).length
      ).toBeGreaterThanOrEqual(2);

      const closingBraceUrlHtml = [
        '<style>.mobile{display:none}</style>',
        '<style media="screen and (min-width: 1px)">.bg{background:URL(https://example.com/a}b.png);color:red}@media (min-width: 1px){.mobile{display:block}}</style>',
        '<p class="mobile">Updated amount 240</p>',
        '<div class="gmail_quote"><p>Prior quoted history</p></div>',
      ].join('');

      const normalizedClosingUrl =
        EmailQuoteExtractor.normalizeStyleMediaAttributes(closingBraceUrlHtml);
      expect(normalizedClosingUrl).toContain(
        '.bg{background:URL(https://example.com/a}b.png);color:red}'
      );
      expect(normalizedClosingUrl).toContain('.mobile{display:block}');

      const unquotedClosingUrl =
        EmailQuoteExtractor.extractQuotes(closingBraceUrlHtml);
      expect(unquotedClosingUrl).toContain('.mobile{display:block}');
      expect(unquotedClosingUrl).not.toContain('Prior quoted history');

      // Escaped closing paren inside unquoted url and quoted url with paren
      const escapedAndQuotedUrlHtml =
        '<style media="screen and (min-width: 1px)">.a{background:url(https://example.com/a\\)b}c.png)}.b{background:url("https://example.com/a)b{1}c.png")}@media (min-width: 1px){.mobile{display:block}}</style><p class="mobile">Ok</p>';
      const normalizedEscapedUrl =
        EmailQuoteExtractor.normalizeStyleMediaAttributes(
          escapedAndQuotedUrlHtml
        );
      expect(normalizedEscapedUrl).toContain(
        'url(https://example.com/a\\)b}c.png)'
      );
      expect(normalizedEscapedUrl).toContain(
        'url("https://example.com/a)b{1}c.png")'
      );
      expect(normalizedEscapedUrl).toContain('.mobile{display:block}');

      // Unclosed url( at EOF is auto-closed before closing rule braces and cannot break out of @media print
      const unclosedUrlEofHtml =
        '<style media="print">.a{background:url(https://example.com/unclosed} } .secret{display:none}</style><p class="secret">Visible</p>';
      const normalizedUnclosedUrl =
        EmailQuoteExtractor.normalizeStyleMediaAttributes(unclosedUrlEofHtml);
      expect(normalizedUnclosedUrl).toContain('@media print');
      expect(normalizedUnclosedUrl).toContain(
        'url(https://example.com/unclosed} } .secret{display:none})}'
      );
      expect(EmailQuoteExtractor.hasVisibleContent(normalizedUnclosedUrl)).toBe(
        true
      );
    });

    it('flattens nested @media in plain <style> and boolean <style media> on both preview and full branches', () => {
      const plainStyleNestedHtml = [
        '<style>.mobile{display:none}@media (max-width: 480px){.desktop{display:none}}</style>',
        '<style>@media (max-width: 600px) { @media (max-width: 480px) { .mobile { display: block } } }</style>',
        '<p class="desktop">Updated amount 240</p>',
        '<p class="mobile">Updated amount 240</p>',
        '<div class="gmail_quote"><p>Previous discussion</p></div>',
      ].join('');

      const normalizedPlain =
        EmailQuoteExtractor.normalizeStyleMediaAttributes(plainStyleNestedHtml);
      expect(normalizedPlain).toContain(
        '@media (max-width: 600px) and (max-width: 480px)'
      );
      expect(normalizedPlain).toContain('.mobile { display: block }');
      expect(normalizedPlain).not.toContain('@media all');

      const unquotedPlain =
        EmailQuoteExtractor.extractQuotes(plainStyleNestedHtml);
      expect(unquotedPlain).toContain(
        '@media (max-width: 600px) and (max-width: 480px)'
      );
      expect(unquotedPlain).toContain('.mobile { display: block }');
      expect(unquotedPlain).not.toContain('Previous discussion');

      const booleanMediaHtml = [
        '<style>.mobile{display:none}@media (max-width: 480px){.desktop{display:none}}</style>',
        '<style media>@media (max-width: 600px) { @media (max-width: 480px) { .mobile { display: block } } }</style>',
        '<p class="desktop">Updated amount 240</p>',
        '<p class="mobile">Updated amount 240</p>',
        '<div class="gmail_quote"><p>Previous discussion</p></div>',
      ].join('');

      const normalizedBoolean =
        EmailQuoteExtractor.normalizeStyleMediaAttributes(booleanMediaHtml);
      expect(normalizedBoolean).not.toMatch(/<style[^>]*\bmedia\b/i);
      expect(normalizedBoolean).toContain(
        '@media (max-width: 600px) and (max-width: 480px)'
      );
      expect(normalizedBoolean).toContain('.mobile { display: block }');

      const unquotedBoolean =
        EmailQuoteExtractor.extractQuotes(booleanMediaHtml);
      expect(unquotedBoolean).not.toMatch(/<style[^>]*\bmedia\b/i);
      expect(unquotedBoolean).toContain(
        '@media (max-width: 600px) and (max-width: 480px)'
      );
      expect(unquotedBoolean).toContain('.mobile { display: block }');
      expect(unquotedBoolean).not.toContain('Previous discussion');
    });

    it('decodes CSS-escaped url() and @media identifiers per CSS Syntax Level 3 and preserves print isolation', () => {
      const escapedUrlCases = [
        'u\\72l(/qa-asset/a}b.png)',
        '\\75\\72\\6c(/qa-asset/a{1}b.png)',
        'u\\72 l(/qa-asset/a}b.png)',
        'u\\rl(/qa-asset/a}b.png)',
        'U\\52L(/qa-asset/a}b.png)',
        '\\75\\72\\6c (/qa-asset/a}b.png)',
      ];

      escapedUrlCases.forEach(urlExpr => {
        const html = [
          '<style>.mobile{display:none}@media (max-width: 480px){.desktop{display:none}}</style>',
          `<style media="all">.unused { background-image: ${urlExpr} } @media (max-width: 480px) { .mobile { display: block } }</style>`,
          '<p class="desktop">Updated amount 240</p>',
          '<p class="mobile">Updated amount 240</p>',
          '<div class="gmail_quote"><p>Previous discussion</p></div>',
        ].join('');

        const normalized =
          EmailQuoteExtractor.normalizeStyleMediaAttributes(html);
        expect(normalized).toContain(urlExpr);
        expect(normalized).toContain('@media (max-width: 480px)');
        expect(normalized).toContain('.mobile { display: block }');

        const unquoted = EmailQuoteExtractor.extractQuotes(html);
        expect(unquoted).toContain(urlExpr);
        expect(unquoted).toContain('@media (max-width: 480px)');
        expect(unquoted).toContain('.mobile { display: block }');
        expect(unquoted).not.toContain('Previous discussion');
      });

      // Boundary check: prefixed identifiers like my-u\72l( are not url() tokens
      const prefixedFnHtml =
        '<style media="all">.a { --x: my-u\\72l(foo); color: red } .preheader { display: none }</style><p class="preheader">Hidden</p>';
      expect(EmailQuoteExtractor.hasVisibleContent(prefixedFnHtml)).toBe(false);

      // CSS-escaped @media inside <style media="all"> and nested @media
      const escapedMediaHtml = [
        '<style>.mobile{display:none}@media (max-width: 480px){.desktop{display:none}}</style>',
        '<style media="all">@m\\65dia (max-width: 480px) { .mobile { display: block } }</style>',
        '<p class="desktop">Updated amount 240</p>',
        '<p class="mobile">Updated amount 240</p>',
        '<div class="gmail_quote"><p>Previous discussion</p></div>',
      ].join('');

      const normalizedEscapedMedia =
        EmailQuoteExtractor.normalizeStyleMediaAttributes(escapedMediaHtml);
      expect(normalizedEscapedMedia).toContain('@media (max-width: 480px)');
      expect(normalizedEscapedMedia).toContain('.mobile { display: block }');

      const unquotedEscapedMedia =
        EmailQuoteExtractor.extractQuotes(escapedMediaHtml);
      expect(unquotedEscapedMedia).toContain('@media (max-width: 480px)');
      expect(unquotedEscapedMedia).toContain('.mobile { display: block }');

      // Print isolation with unclosed CSS-escaped u\72l( at EOF
      const unclosedEscapedUrlPrintHtml =
        '<style media="print">.a{background:u\\72l(/qa-asset/unclosed} } .secret{display:none}</style><p class="secret">Visible</p>';
      const normalizedPrint = EmailQuoteExtractor.normalizeStyleMediaAttributes(
        unclosedEscapedUrlPrintHtml
      );
      expect(normalizedPrint).toContain('@media print');
      expect(normalizedPrint).toContain(
        'u\\72l(/qa-asset/unclosed} } .secret{display:none})}'
      );
      expect(EmailQuoteExtractor.hasVisibleContent(normalizedPrint)).toBe(true);
    });

    it('decodes valid CSS escapes inside @media conditions while rejecting dangerous escapes and preserving print isolation', () => {
      const escapedConditionCases = [
        {
          query: '(max-wid\\74h:480px)',
          expected: '@media (max-width:480px)',
        },
        {
          query: '(max-width:480p\\78)',
          expected: '@media (max-width:480px)',
        },
        {
          query: '(max-width:480\\70 x)',
          expected: '@media (max-width:480px)',
        },
        {
          query: 'scr\\65 en and (max-width:480px)',
          expected: '@media screen and (max-width:480px)',
        },
        {
          query: 'o\\6ely scr\\65 en and (max-wid\\74h:480p\\78)',
          expected: '@media screen and (max-width:480px)',
        },
        {
          query: 'n\\6ft pr\\69nt and (max-wid\\74h:480p\\78)',
          expected: '@media not print and (max-width:480px)',
        },
      ];

      escapedConditionCases.forEach(({ query, expected }) => {
        const html = [
          '<style>.qa-mobile{display:none}@media (max-width:480px){.qa-current{display:none}}</style>',
          `<style>@media ${query} { .qa-mobile { display: block } }</style>`,
          '<p class="qa-current">Updated amount 240</p>',
          '<p class="qa-mobile">Updated amount 240</p>',
          '<div class="gmail_quote"><p>Prior quoted history</p></div>',
        ].join('');

        const normalized =
          EmailQuoteExtractor.normalizeStyleMediaAttributes(html);
        expect(normalized).toContain(expected);
        expect(normalized).toContain('.qa-mobile { display: block }');

        const unquoted = EmailQuoteExtractor.extractQuotes(html);
        expect(unquoted).toContain(expected);
        expect(unquoted).toContain('.qa-mobile { display: block }');
        expect(unquoted).not.toContain('Prior quoted history');
      });

      // Nested escaped @media queries combine accurately
      const nestedEscapedHtml =
        '<style>@media (min-wid\\74h: 1p\\78) { @media scr\\65 en and (max-wid\\74h: 480p\\78) { .qa-mobile { display: block } } }</style><p class="qa-mobile">Ok</p>';
      const normalizedNested =
        EmailQuoteExtractor.normalizeStyleMediaAttributes(nestedEscapedHtml);
      expect(normalizedNested).toContain(
        '@media screen and (min-width: 1px) and (max-width: 480px)'
      );

      // Hex escape consumes only a single trailing whitespace (scr\65  and -> scre and)
      const doubleSpaceEscapeHtml =
        '<style>@media scr\\65  and (max-width:480px) { .qa-mobile { display: block } }</style><p class="qa-mobile">Ok</p>';
      const normalizedDoubleSpace =
        EmailQuoteExtractor.normalizeStyleMediaAttributes(
          doubleSpaceEscapeHtml
        );
      expect(normalizedDoubleSpace).toContain(
        '@media scre and (max-width:480px)'
      );
      expect(normalizedDoubleSpace).not.toContain('@media screen');

      // @media pr\69nt and <style media="pr\69nt"> preserve print isolation
      const escapedPrintRuleHtml =
        '<style>@media pr\\69nt { .secret { display: none } }</style><p class="secret">Visible on screen</p>';
      const normalizedEscapedPrint =
        EmailQuoteExtractor.normalizeStyleMediaAttributes(escapedPrintRuleHtml);
      expect(normalizedEscapedPrint).toContain('@media print');
      expect(EmailQuoteExtractor.hasVisibleContent(escapedPrintRuleHtml)).toBe(
        true
      );
      expect(
        EmailQuoteExtractor.hasVisibleContent(normalizedEscapedPrint)
      ).toBe(true);

      const escapedPrintAttrHtml =
        '<style media="pr\\69nt">.secret { display: none }</style><p class="secret">Visible on screen</p>';
      const normalizedEscapedPrintAttr =
        EmailQuoteExtractor.normalizeStyleMediaAttributes(escapedPrintAttrHtml);
      expect(normalizedEscapedPrintAttr).toContain('@media print');
      expect(
        EmailQuoteExtractor.hasVisibleContent(normalizedEscapedPrintAttr)
      ).toBe(true);

      // Dangerous or non-ident CSS escapes inside @media are rejected
      [
        '<style media="print\\7d .secret{display:none}">.secret{display:none}</style><p class="secret">Visible</p>',
        '<style>@media (max-width\\:480px) { .secret { display: none } }</style><p class="secret">Visible</p>',
        '<style>@media (max-width:\\34 80px) { .secret { display: none } }</style><p class="secret">Visible</p>',
        '<style media="print\\0">.secret{display:none}</style><p class="secret">Visible</p>',
      ].forEach(malformedHtml => {
        const sanitized =
          EmailQuoteExtractor.normalizeStyleMediaAttributes(malformedHtml);
        expect(sanitized).not.toContain('.secret { display: none }');
        expect(EmailQuoteExtractor.hasVisibleContent(sanitized)).toBe(true);
      });
    });

    it('preserves stray top-level closing braces in plain <style> without activating hidden rules and avoids no-op HTML re-serialization', () => {
      // Plain <style> with one or two stray closing braces leaves rule invalid (not activated)
      ['}', '}}'].forEach(braces => {
        const html = [
          '<style>.qa-current{display:block}</style>',
          `<style>${braces}.qa-current{display:none}</style>`,
          '<p class="qa-current">Updated amount 240</p>',
          '<div class="gmail_quote"><p>Prior quoted history</p></div>',
        ].join('');

        expect(EmailQuoteExtractor.hasVisibleContent(html)).toBe(true);
        const normalized =
          EmailQuoteExtractor.normalizeStyleMediaAttributes(html);
        expect(normalized).toBe(html);

        const unquoted = EmailQuoteExtractor.extractQuotes(html);
        expect(unquoted).toContain(`${braces}.qa-current{display:none}`);
        expect(unquoted).toContain('Updated amount 240');
        expect(unquoted).not.toContain('Prior quoted history');
        expect(EmailQuoteExtractor.hasVisibleContent(unquoted)).toBe(true);
      });

      // Plain <style> with stray closing brace AND nested @media preserves stray } while flattening nested @media
      const mixedStrayAndNestedHtml = [
        '<style>.qa-current{display:block}.qa-mobile{display:none}</style>',
        '<style>}.qa-current{display:none} @media (min-width:1px){@media (max-width:480px){.qa-mobile{display:block}}}</style>',
        '<p class="qa-current">Updated amount 240</p>',
        '<p class="qa-mobile">Updated amount 240</p>',
        '<div class="gmail_quote"><p>Prior quoted history</p></div>',
      ].join('');

      const normalizedMixed = EmailQuoteExtractor.normalizeStyleMediaAttributes(
        mixedStrayAndNestedHtml
      );
      expect(normalizedMixed).toContain('}.qa-current{display:none}');
      expect(normalizedMixed).toContain(
        '@media (min-width:1px) and (max-width:480px)'
      );
      expect(normalizedMixed).toContain('.qa-mobile{display:block}');
      expect(EmailQuoteExtractor.hasVisibleContent(normalizedMixed)).toBe(true);

      // Stray closing brace inside <style media="print"> drops the malformed rule rather than activating it in print
      const printStrayHtml =
        '<style>.qa-current{display:block}</style><style media="print">}.qa-current{display:none}</style><p class="qa-current">Updated amount 240</p>';
      const normalizedPrintStray =
        EmailQuoteExtractor.normalizeStyleMediaAttributes(printStrayHtml);
      expect(normalizedPrintStray).not.toContain('.qa-current{display:none}');
      expect(EmailQuoteExtractor.hasVisibleContent(normalizedPrintStray)).toBe(
        true
      );

      // P2 #1: flat @media and comment-only <style> preserve exact original HTML and <!doctype> without re-serialization
      const flatMediaDoc =
        '<!doctype html><html><head><style>@media (max-width: 480px) { .qa-mobile { display: block } }</style></head><body><p>Hello</p></body></html>';
      expect(
        EmailQuoteExtractor.normalizeStyleMediaAttributes(flatMediaDoc)
      ).toBe(flatMediaDoc);

      const commentOnlyStyleDoc =
        '<!doctype html><html><head><style>/* header comment only */</style></head><body><p>Hello</p></body></html>';
      expect(
        EmailQuoteExtractor.normalizeStyleMediaAttributes(commentOnlyStyleDoc)
      ).toBe(commentOnlyStyleDoc);
    });

    it('preserves CSS dimension token boundaries and strict CSS whitespace on escaped media queries', () => {
      // Escaped exponent-like dimension units must never merge into scientific notation (e.g. 4e2px = 400px)
      [
        { raw: '4\\65 2px', expected: '4\\65 2px', forbidden: '4e2px' },
        { raw: '4\\45 2px', expected: '4\\45 2px', forbidden: '4E2px' },
        { raw: '4\\65 +2px', expected: '4\\65 +2px', forbidden: '4e+2px' },
        { raw: '4\\65 -2px', expected: '4\\65 -2px', forbidden: '4e-2px' },
        { raw: '4e\\32 px', expected: '4\\65 2px', forbidden: '4e2px' },
        { raw: '4.0\\65 2px', expected: '4.0\\65 2px', forbidden: '4.0e2px' },
      ].forEach(({ raw, expected, forbidden }) => {
        const atRuleHtml = [
          `<style>@media (max-width:${raw}){.qa-current{display:none}}</style>`,
          '<p class="qa-current">Updated amount 240</p>',
          '<div class="gmail_quote"><p>Prior quoted history</p></div>',
        ].join('');
        const mediaAttrHtml = [
          `<style media="(max-width:${raw})">.qa-current{display:none}</style>`,
          '<p class="qa-current">Updated amount 240</p>',
          '<div class="gmail_quote"><p>Prior quoted history</p></div>',
        ].join('');

        [atRuleHtml, mediaAttrHtml].forEach(html => {
          const normalized =
            EmailQuoteExtractor.normalizeStyleMediaAttributes(html);
          expect(normalized).toContain(`(max-width:${expected})`);
          expect(normalized).not.toContain(forbidden);
          expect(EmailQuoteExtractor.hasVisibleContent(normalized)).toBe(true);

          const unquoted = EmailQuoteExtractor.extractQuotes(html);
          expect(unquoted).toContain(`(max-width:${expected})`);
          expect(unquoted).not.toContain(forbidden);
          expect(unquoted).not.toContain('Prior quoted history');
          expect(EmailQuoteExtractor.hasVisibleContent(unquoted)).toBe(true);
        });
      });

      // Valid escaped scientific notation and em/ex units still decode cleanly
      const realSciNotationHtml =
        '<style>@media (max-width:4e2p\\78){.qa-mobile{display:block}}</style><p class="qa-mobile">Ok</p>';
      expect(
        EmailQuoteExtractor.normalizeStyleMediaAttributes(realSciNotationHtml)
      ).toContain('@media (max-width:4e2px)');

      const escapedEmUnitHtml =
        '<style>@media (max-width:30\\65 m){.qa-mobile{display:block}}</style><p class="qa-mobile">Ok</p>';
      expect(
        EmailQuoteExtractor.normalizeStyleMediaAttributes(escapedEmUnitHtml)
      ).toContain('@media (max-width:30em)');

      // Comma-separated media query list preserves valid sibling branch alongside 4\65 2px
      const listWithEscapedDimHtml =
        '<style>@media (max-width:4\\65 2px), (max-width:480px){.qa-mobile{display:block}}</style><p class="qa-mobile">Ok</p>';
      const normalizedList = EmailQuoteExtractor.normalizeStyleMediaAttributes(
        listWithEscapedDimHtml
      );
      expect(normalizedList).toContain(
        '@media (max-width:4\\65 2px), (max-width:480px)'
      );

      // Non-CSS whitespace (U+00A0 NBSP) is never collapsed into ASCII CSS whitespace
      const nbspAtRuleHtml = [
        '<style>@media scr\\65 en\u00A0and\u00A0(max-width:480px){.qa-current{display:none}}</style>',
        '<p class="qa-current">Updated amount 240</p>',
        '<div class="gmail_quote"><p>Prior quoted history</p></div>',
      ].join('');
      const nbspMediaAttrHtml = [
        '<style media="scr\\65 en\u00A0and\u00A0(max-width:480px)">.qa-current{display:none}</style>',
        '<p class="qa-current">Updated amount 240</p>',
        '<div class="gmail_quote"><p>Prior quoted history</p></div>',
      ].join('');

      [nbspAtRuleHtml, nbspMediaAttrHtml].forEach(html => {
        const normalized =
          EmailQuoteExtractor.normalizeStyleMediaAttributes(html);
        expect(normalized).toContain('screen\u00A0and\u00A0(max-width:480px)');
        expect(normalized).not.toContain('screen and (max-width:480px)');
        expect(EmailQuoteExtractor.hasVisibleContent(normalized)).toBe(true);

        const unquoted = EmailQuoteExtractor.extractQuotes(html);
        expect(unquoted).toContain('screen\u00A0and\u00A0(max-width:480px)');
        expect(unquoted).not.toContain('screen and (max-width:480px)');
        expect(EmailQuoteExtractor.hasVisibleContent(unquoted)).toBe(true);
      });

      // Leading U+00A0 NBSP is not treated as unconditional screen media
      const leadingNbspScreenHtml =
        '<style media="\u00A0screen">.qa-current{display:none}</style><p class="qa-current">Visible</p>';
      expect(EmailQuoteExtractor.hasVisibleContent(leadingNbspScreenHtml)).toBe(
        true
      );
      const normalizedLeadingNbsp =
        EmailQuoteExtractor.normalizeStyleMediaAttributes(
          leadingNbspScreenHtml
        );
      expect(normalizedLeadingNbsp).toContain('@media \u00A0screen');
      expect(EmailQuoteExtractor.hasVisibleContent(normalizedLeadingNbsp)).toBe(
        true
      );
    });

    it('drops malformed stray-brace rules when wrapping <style media> and follows CSS Syntax Level 3 rule boundaries in static visibility', () => {
      // Stray } or }} in <style media="..."> discards the entire malformed rule instead of repairing it
      [
        '<style>.qa-current{display:block}</style><style media="screen">}.qa-current{display:none}</style><p class="qa-current">Updated amount 240</p><div class="gmail_quote"><p>Prior quoted history</p></div>',
        '<style>.qa-current{display:block}</style><style media="(max-width:480px)">}}.qa-current{display:none}</style><p class="qa-current">Updated amount 240</p><div class="gmail_quote"><p>Prior quoted history</p></div>',
        '<style>.qa-current{display:block}</style><style media="print">}.qa-current{display:none}</style><p class="qa-current">Updated amount 240</p><div class="gmail_quote"><p>Prior quoted history</p></div>',
        '<style>.qa-current{display:block}</style><style media="screen">};.qa-current{display:none}</style><p class="qa-current">Updated amount 240</p><div class="gmail_quote"><p>Prior quoted history</p></div>',
        '<style>.qa-current{display:block}</style><style media="screen">}@media (max-width:480px){.qa-current{display:none}}</style><p class="qa-current">Updated amount 240</p><div class="gmail_quote"><p>Prior quoted history</p></div>',
      ].forEach(html => {
        expect(EmailQuoteExtractor.hasVisibleContent(html)).toBe(true);
        const normalized =
          EmailQuoteExtractor.normalizeStyleMediaAttributes(html);
        expect(normalized).not.toContain('.qa-current{display:none}');
        expect(EmailQuoteExtractor.hasVisibleContent(normalized)).toBe(true);

        const unquoted = EmailQuoteExtractor.extractQuotes(html);
        expect(unquoted).not.toContain('.qa-current{display:none}');
        expect(unquoted).not.toContain('Prior quoted history');
        expect(EmailQuoteExtractor.hasVisibleContent(unquoted)).toBe(true);
      });

      // Valid rules before and after a malformed stray-brace rule inside <style media="..."> are preserved
      const mixedValidAndStrayHtml =
        '<style media="screen">.before{color:green} }.qa-current{display:none} .after{color:blue}</style><p class="qa-current">Updated amount 240</p>';
      const normalizedMixedValid =
        EmailQuoteExtractor.normalizeStyleMediaAttributes(
          mixedValidAndStrayHtml
        );
      expect(normalizedMixedValid).toContain('.before{color:green}');
      expect(normalizedMixedValid).toContain('.after{color:blue}');
      expect(normalizedMixedValid).not.toContain('.qa-current{display:none}');
      expect(EmailQuoteExtractor.hasVisibleContent(normalizedMixedValid)).toBe(
        true
      );

      // Plain <style> with }; or leading ; does NOT terminate a qualified rule prelude in static visibility
      [
        '<style>.qa-current{display:block}</style><style>};.qa-current{display:none}</style><p class="qa-current">Updated amount 240</p><div class="gmail_quote"><p>Prior quoted history</p></div>',
        '<style>;.qa-current{display:none}</style><p class="qa-current">Updated amount 240</p><div class="gmail_quote"><p>Prior quoted history</p></div>',
        '<style>}.other, .qa-current{display:none}</style><p class="qa-current">Updated amount 240</p><div class="gmail_quote"><p>Prior quoted history</p></div>',
        '<style>};@media screen{.qa-current{display:none}}</style><p class="qa-current">Updated amount 240</p><div class="gmail_quote"><p>Prior quoted history</p></div>',
      ].forEach(html => {
        expect(EmailQuoteExtractor.hasVisibleContent(html)).toBe(true);
        const normalized =
          EmailQuoteExtractor.normalizeStyleMediaAttributes(html);
        expect(normalized).toBe(html);
        expect(EmailQuoteExtractor.hasVisibleContent(normalized)).toBe(true);

        const unquoted = EmailQuoteExtractor.extractQuotes(html);
        expect(unquoted).not.toContain('Prior quoted history');
        expect(EmailQuoteExtractor.hasVisibleContent(unquoted)).toBe(true);
      });

      // Valid statement at-rule terminated by ; still allows the subsequent rule to apply
      const charsetThenRuleHtml =
        '<style>@charset "utf-8";.qa-current{display:none}</style><p class="qa-current">Hidden</p>';
      expect(EmailQuoteExtractor.hasVisibleContent(charsetThenRuleHtml)).toBe(
        false
      );
    });
  });
});

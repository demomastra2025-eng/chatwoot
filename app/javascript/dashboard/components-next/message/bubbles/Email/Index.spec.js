import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { nextTick, ref } from 'vue';
import { flushPromises, shallowMount } from '@vue/test-utils';

import {
  allowedCssProperties,
  sanitize as sanitizeEmailHtml,
} from 'lettersanitizer';
import EmailBubble from './Index.vue';

const mockContext = {
  id: ref(101),
  conversationId: ref(1),
  content: ref('Plain text fallback'),
  contentAttributes: ref({
    email: {
      htmlContent: {
        full: '<div><img src="logo.png" style="vertical-align: middle" />Signature text</div>',
      },
      textContent: {
        full: 'Signature text',
      },
    },
  }),
  attachments: ref([]),
  messageType: ref(1),
  sender: ref({ type: 'User' }),
  senderType: ref('User'),
  isLastMessage: ref(false),
};

vi.mock('../../provider.js', () => ({
  useMessageContext: () => mockContext,
}));

vi.mock('dashboard/composables/useTranslations', () => ({
  useTranslations: () => ({
    hasTranslations: ref(false),
    translationContent: ref(''),
  }),
}));

const letterStub = {
  name: 'Letter',
  props: {
    allowedCssProperties: { type: Array, default: () => [] },
    preserveCssPriority: { type: Boolean, default: false },
    html: { type: String, default: '' },
    text: { type: String, default: '' },
    className: { type: String, default: '' },
  },
  template: '<div data-test-id="letter-stub">{{ html }}</div>',
};

const nextButtonStub = {
  name: 'NextButton',
  props: ['label', 'icon', 'variant', 'color', 'size', 'round'],
  emits: ['click'],
  template: `<button type="button" :data-variant="variant" :data-color="color" :data-size="size" @click="$emit('click')"><slot>{{ label }}</slot></button>`,
};

const mountedWrappers = [];

const mountComponent = ({
  scrollHeight = 650,
  letterComponent = letterStub,
  slots = {},
} = {}) => {
  const wrapper = shallowMount(EmailBubble, {
    slots,
    global: {
      stubs: {
        BaseBubble: { template: '<div><slot /></div>' },
        EmailMeta: true,
        NextButton: nextButtonStub,
        FormattedContent: true,
        AttachmentChips: true,
        TranslationToggle: true,
        Letter: letterComponent,
      },
      mocks: {
        $t: key => key,
      },
    },
  });

  const section = wrapper.find('section');
  Object.defineProperty(section.element, 'scrollHeight', {
    configurable: true,
    get: () => scrollHeight,
  });

  mountedWrappers.push(wrapper);
  return wrapper;
};

describe('Email card actions', () => {
  it('renders reply actions within the card header', () => {
    const wrapper = mountComponent({
      slots: {
        actions: '<button type="button" data-test-id="reply">Reply</button>',
      },
    });
    expect(
      wrapper.find('[data-bubble-name="email"] [data-test-id="reply"]').exists()
    ).toBe(true);
    expect(
      wrapper
        .find('[data-test-id="reply"]')
        .element.parentElement.classList.contains('border-b')
    ).toBe(true);
  });
});

describe('EmailBubble', () => {
  afterEach(() => {
    while (mountedWrappers.length) {
      mountedWrappers.pop().unmount();
    }
  });

  beforeEach(() => {
    mockContext.id.value = 101;
    mockContext.conversationId.value = 1;
    mockContext.messageType.value = 1;
    mockContext.isLastMessage.value = false;
    mockContext.content.value = 'Plain text fallback';
    mockContext.contentAttributes.value = {
      email: {
        htmlContent: {
          full: '<div><img src="logo.png" style="vertical-align: middle" />Signature text</div>',
        },
        textContent: {
          full: 'Signature text',
        },
      },
    };
  });

  it('uses a signature-safe letter render class for logo/text alignment fallback', () => {
    const wrapper = mountComponent();
    const letter = wrapper.findComponent(letterStub);

    expect(letter.props('className')).toContain('email-signature-layout');
  });

  it('renders regular emails taller than 400px fully expanded without clipping', async () => {
    const wrapper = mountComponent({ scrollHeight: 1100 });
    await nextTick();
    await nextTick();

    const body = wrapper.find('[data-test-id="email-content-body"]');
    expect(body.classes()).not.toContain('max-h-[400px]');
    expect(body.classes()).not.toContain('max-h-[1200px]');
    expect(wrapper.find('[data-test-id="email-long-overlay"]').exists()).toBe(
      false
    );
    expect(wrapper.find('[data-test-id="email-expand-button"]').exists()).toBe(
      false
    );
  });

  it('collapses quoted email tails by default under the compact ellipsis toggle and expands on click', async () => {
    mockContext.contentAttributes.value = {
      email: {
        htmlContent: {
          full: '<p>Hello, here is the invoice.</p><div class="gmail_quote"><blockquote>Old thread text</blockquote></div>',
        },
        textContent: {
          full: 'Hello, here is the invoice.',
        },
      },
    };

    const wrapper = mountComponent({ scrollHeight: 500 });
    await nextTick();

    const toggle = wrapper.find('[data-test-id="email-quoted-toggle"]');
    expect(toggle.exists()).toBe(true);
    expect(toggle.text()).toContain('•••');
    expect(toggle.attributes('aria-expanded')).toBe('false');
    expect(toggle.attributes('aria-label')).toBe('CHAT_LIST.SHOW_QUOTED_TEXT');
    expect(wrapper.findComponent(letterStub).props('html')).not.toContain(
      'Old thread text'
    );

    await toggle.trigger('click');
    await nextTick();

    expect(toggle.attributes('aria-expanded')).toBe('true');
    expect(toggle.attributes('aria-label')).toBe('CHAT_LIST.HIDE_QUOTED_TEXT');
    expect(wrapper.findComponent(letterStub).props('html')).toContain(
      'Old thread text'
    );

    await toggle.trigger('click');
    await nextTick();

    expect(toggle.attributes('aria-expanded')).toBe('false');
    expect(wrapper.findComponent(letterStub).props('html')).not.toContain(
      'Old thread text'
    );
  });

  it('never hides the entire email when the message contains only quoted content', async () => {
    mockContext.contentAttributes.value = {
      email: {
        htmlContent: {
          full: '<div class="gmail_quote"><p>Forwarded message only</p></div>',
        },
        textContent: {
          full: 'Forwarded message only',
        },
      },
    };

    const wrapper = mountComponent();
    await nextTick();

    expect(wrapper.find('[data-test-id="email-quoted-toggle"]').exists()).toBe(
      false
    );
    expect(wrapper.findComponent(letterStub).props('html')).toContain(
      'Forwarded message only'
    );
  });

  it('softly folds only gigantic non-latest emails above 2400px and allows expand/collapse', async () => {
    const wrapper = mountComponent({ scrollHeight: 3200 });
    // Trigger re-measurement after mock scrollHeight is defined on DOM element
    mockContext.id.value = 102;
    await flushPromises();
    await nextTick();

    expect(wrapper.find('[data-test-id="email-long-overlay"]').exists()).toBe(
      true
    );
    expect(
      wrapper.find('[data-test-id="email-content-body"]').classes()
    ).toContain('max-h-[1200px]');

    await wrapper.find('[data-test-id="email-expand-button"]').trigger('click');
    await nextTick();

    expect(wrapper.find('[data-test-id="email-long-overlay"]').exists()).toBe(
      false
    );
    expect(
      wrapper.find('[data-test-id="email-collapse-button"]').exists()
    ).toBe(true);

    await wrapper
      .find('[data-test-id="email-collapse-button"]')
      .trigger('click');
    await nextTick();

    expect(wrapper.find('[data-test-id="email-long-overlay"]').exists()).toBe(
      true
    );
  });

  it('keeps the latest email in a thread fully open even if taller than 2400px', async () => {
    mockContext.isLastMessage.value = true;
    const wrapper = mountComponent({ scrollHeight: 3500 });
    mockContext.id.value = 103;
    await nextTick();
    await nextTick();

    expect(wrapper.find('[data-test-id="email-long-overlay"]').exists()).toBe(
      false
    );
    expect(
      wrapper.find('[data-test-id="email-content-body"]').classes()
    ).not.toContain('max-h-[1200px]');
  });

  it('resets expanded and quoted states when message id changes', async () => {
    mockContext.contentAttributes.value = {
      email: {
        htmlContent: {
          full: '<p>Reply body</p><div class="gmail_quote"><p>Quoted</p></div>',
        },
        textContent: {
          full: 'Reply body',
        },
      },
    };

    const wrapper = mountComponent({ scrollHeight: 3100 });
    mockContext.id.value = 201;
    await flushPromises();
    await nextTick();

    await wrapper.find('[data-test-id="email-quoted-toggle"]').trigger('click');
    await wrapper.find('[data-test-id="email-expand-button"]').trigger('click');
    await nextTick();

    expect(
      wrapper
        .find('[data-test-id="email-quoted-toggle"]')
        .attributes('aria-expanded')
    ).toBe('true');
    expect(wrapper.find('[data-test-id="email-long-overlay"]').exists()).toBe(
      false
    );

    mockContext.id.value = 202;
    await flushPromises();
    await nextTick();

    expect(
      wrapper
        .find('[data-test-id="email-quoted-toggle"]')
        .attributes('aria-expanded')
    ).toBe('false');
    expect(wrapper.find('[data-test-id="email-long-overlay"]').exists()).toBe(
      true
    );
  });

  it('keeps forwarded email fully open when preceded only by an empty table or zero-width characters', async () => {
    mockContext.contentAttributes.value = {
      email: {
        htmlContent: {
          full: '<table><tr><td></td></tr></table><div>&#8203;</div><div class="gmail_quote"><p>Forwarded invoice details</p></div>',
        },
        textContent: {
          full: 'Forwarded invoice details',
        },
      },
    };

    const wrapper = mountComponent();
    await nextTick();

    expect(wrapper.find('[data-test-id="email-quoted-toggle"]').exists()).toBe(
      false
    );
    expect(wrapper.findComponent(letterStub).props('html')).toContain(
      'Forwarded invoice details'
    );

    mockContext.contentAttributes.value = {
      email: {
        htmlContent: {
          full: '<div>\u200B</div><div>---------- Forwarded message ---------</div><p>Pure forwarded text</p>',
        },
        textContent: {
          full: 'Pure forwarded text',
        },
      },
    };
    await nextTick();

    expect(wrapper.find('[data-test-id="email-quoted-toggle"]').exists()).toBe(
      false
    );
    expect(wrapper.findComponent(letterStub).props('html')).toContain(
      'Pure forwarded text'
    );
  });

  it('recomputes isExpandable via ResizeObserver when container height crosses threshold and disconnects on unmount', async () => {
    const originalResizeObserver = global.ResizeObserver;
    let observerCallback = null;
    const observeSpy = vi.fn();
    const disconnectSpy = vi.fn();

    global.ResizeObserver = class MockResizeObserver {
      constructor(cb) {
        observerCallback = cb;
        this.observe = observeSpy;
        this.disconnect = disconnectSpy;
      }
    };

    try {
      let currentHeight = 2215;
      const wrapper = mountComponent({ scrollHeight: 2215 });
      const section = wrapper.find('section');
      const body = wrapper.find('[data-test-id="email-content-body"]');
      Object.defineProperty(section.element, 'scrollHeight', {
        configurable: true,
        get: () => currentHeight,
      });
      Object.defineProperty(body.element, 'scrollHeight', {
        configurable: true,
        get: () => currentHeight,
      });

      await flushPromises();
      await nextTick();
      expect(observeSpy).toHaveBeenCalledWith(section.element);
      expect(wrapper.find('[data-test-id="email-long-overlay"]').exists()).toBe(
        false
      );

      // Simulate narrowing viewport (1440px -> 390px) causing text reflow > 2400px
      currentHeight = 3485;
      observerCallback();
      await flushPromises();
      await nextTick();

      expect(wrapper.find('[data-test-id="email-long-overlay"]').exists()).toBe(
        true
      );
      expect(
        wrapper
          .find('[data-test-id="email-expand-button"]')
          .attributes('data-variant')
      ).toBe('solid');

      // Simulate widening viewport back (390px -> 1440px)
      currentHeight = 2215;
      observerCallback();
      await flushPromises();
      await nextTick();

      expect(wrapper.find('[data-test-id="email-long-overlay"]').exists()).toBe(
        false
      );

      wrapper.unmount();
      expect(disconnectSpy).toHaveBeenCalledTimes(1);
    } finally {
      global.ResizeObserver = originalResizeObserver;
    }
  });

  it('keeps forwarded email fully open when preceded only by a hidden preheader or stripped iframe', async () => {
    mockContext.contentAttributes.value = {
      email: {
        htmlContent: {
          full: '<div style="display:none">Preheader</div><div>---------- Forwarded message ---------<br>Forwarded invoice details</div>',
        },
        textContent: {
          full: 'Forwarded invoice details',
        },
      },
    };

    const wrapper = mountComponent();
    await nextTick();

    expect(wrapper.find('[data-test-id="email-quoted-toggle"]').exists()).toBe(
      false
    );
    expect(wrapper.findComponent(letterStub).props('html')).toContain(
      'Forwarded invoice details'
    );

    mockContext.contentAttributes.value = {
      email: {
        htmlContent: {
          full: '<iframe src="https://example.test/embed"></iframe><div>---------- Forwarded message ---------<br>Forwarded after iframe</div>',
        },
        textContent: {
          full: 'Forwarded after iframe',
        },
      },
    };
    await nextTick();

    expect(wrapper.find('[data-test-id="email-quoted-toggle"]').exists()).toBe(
      false
    );
    expect(wrapper.findComponent(letterStub).props('html')).toContain(
      'Forwarded after iframe'
    );

    mockContext.contentAttributes.value = {
      email: {
        htmlContent: {
          full: '<img src="ftp://unsupported.test/pic.png"><div>---------- Forwarded message ---------<br>Forwarded after stripped image</div>',
        },
        textContent: {
          full: 'Forwarded after stripped image',
        },
      },
    };
    await nextTick();

    expect(wrapper.find('[data-test-id="email-quoted-toggle"]').exists()).toBe(
      false
    );
    expect(wrapper.findComponent(letterStub).props('html')).toContain(
      'Forwarded after stripped image'
    );
  });

  it('keeps inline reply image visible while collapsing 3-line wrapped On...wrote history', async () => {
    mockContext.contentAttributes.value = {
      email: {
        htmlContent: {
          full: '<div><img src="https://example.test/reply.png"><br>On Tue, 24 Nov 2026,<br>Jane Doe<br>wrote:<br>Old history</div>',
        },
        textContent: {
          full: 'Old history',
        },
      },
    };

    const wrapper = mountComponent();
    await nextTick();

    expect(wrapper.find('[data-test-id="email-quoted-toggle"]').exists()).toBe(
      true
    );
    const renderedHtml = wrapper.findComponent(letterStub).props('html');
    expect(renderedHtml).toContain('https://example.test/reply.png');
    expect(renderedHtml).not.toContain('Old history');
  });

  it('keeps forwarded email fully open when preceded only by CSS-class-hidden preheaders or zero-size images', async () => {
    const hiddenCases = [
      '<style>.preheader { display: none; }</style><div class="preheader">Hidden preview</div><div>---------- Forwarded message ---------<br>Forwarded via style display none</div>',
      '<style>.preheader { visibility: hidden; }</style><div class="preheader">Hidden preview</div><div>---------- Forwarded message ---------<br>Forwarded via style visibility</div>',
      '<style>.preheader { opacity: 0; }</style><div class="preheader">Hidden preview</div><div>---------- Forwarded message ---------<br>Forwarded via style opacity</div>',
      '<style>.preheader { font-size: 0; }</style><div class="preheader">Hidden preview</div><div>---------- Forwarded message ---------<br>Forwarded via style font-size</div>',
      '<div class="hidden">Utility hidden preview</div><div>---------- Forwarded message ---------<br>Forwarded via hidden class</div>',
      '<img src="https://example.test/pixel.gif" width="0" height="0"><div>---------- Forwarded message ---------<br>Forwarded after 0x0 pixel</div>',
      '<img src="https://example.test/pixel.gif" width="0"><div>---------- Forwarded message ---------<br>Forwarded after width-0 pixel</div>',
      '<img src="https://example.test/pixel.gif" height="0"><div>---------- Forwarded message ---------<br>Forwarded after height-0 pixel</div>',
    ];

    const wrapper = mountComponent();

    // eslint-disable-next-line no-restricted-syntax
    for (const html of hiddenCases) {
      mockContext.contentAttributes.value = {
        email: {
          htmlContent: { full: html },
          textContent: { full: 'Forwarded body' },
        },
      };
      // eslint-disable-next-line no-await-in-loop
      await nextTick();

      expect(
        wrapper.find('[data-test-id="email-quoted-toggle"]').exists()
      ).toBe(false);
      expect(wrapper.findComponent(letterStub).props('html')).toContain(
        '---------- Forwarded message ---------'
      );
    }
  });

  it('keeps real sized and unsized images visible while collapsing forwarded history', async () => {
    const visibleImageCases = [
      '<img src="https://example.test/photo.png" width="300" height="200"><div>---------- Forwarded message ---------<br>Old forwarded body</div>',
      '<img src="https://example.test/photo.png"><div>---------- Forwarded message ---------<br>Old forwarded body</div>',
    ];

    const wrapper = mountComponent();

    // eslint-disable-next-line no-restricted-syntax
    for (const html of visibleImageCases) {
      mockContext.contentAttributes.value = {
        email: {
          htmlContent: { full: html },
          textContent: { full: 'Old forwarded body' },
        },
      };
      // eslint-disable-next-line no-await-in-loop
      await nextTick();

      expect(
        wrapper.find('[data-test-id="email-quoted-toggle"]').exists()
      ).toBe(true);
      const renderedHtml = wrapper.findComponent(letterStub).props('html');
      expect(renderedHtml).toContain('https://example.test/photo.png');
      expect(renderedHtml).not.toContain('Old forwarded body');
    }
  });

  it('falls back to full forwarded email via computed-style DOM inspection when external CSS hides the preheader', async () => {
    const htmlRenderingLetterStub = {
      name: 'Letter',
      props: ['allowedCssProperties', 'html', 'text', 'className'],
      template: '<div data-test-id="letter-html" v-html="html" />',
    };

    const externalStyle = document.createElement('style');
    externalStyle.textContent = '.ext-page-hidden-preheader { display: none; }';
    document.head.appendChild(externalStyle);

    try {
      mockContext.contentAttributes.value = {
        email: {
          htmlContent: {
            full: '<div class="ext-page-hidden-preheader">Hidden by external CSS</div><div>---------- Forwarded message ---------<br>Visible forwarded body</div>',
          },
          textContent: {
            full: 'Visible forwarded body',
          },
        },
      };

      const wrapper = mountComponent({
        letterComponent: htmlRenderingLetterStub,
      });
      await flushPromises();
      await nextTick();

      expect(
        wrapper.find('[data-test-id="email-quoted-toggle"]').exists()
      ).toBe(false);
      expect(
        wrapper.findComponent(htmlRenderingLetterStub).props('html')
      ).toContain('Visible forwarded body');
    } finally {
      externalStyle.remove();
    }
  });

  it('preserves CSS !important priority on both collapsed preview and full email Letter branches', async () => {
    mockContext.contentAttributes.value = {
      email: {
        htmlContent: {
          full: '<style>#intro{display:none}.show{display:block!important}</style><p class="show" id="intro">Updated amount 240</p><div class="gmail_quote">Old quoted history</div>',
        },
        textContent: {
          full: 'Updated amount 240',
        },
      },
    };

    const wrapper = mountComponent();
    await nextTick();

    expect(wrapper.find('[data-test-id="email-quoted-toggle"]').exists()).toBe(
      true
    );
    const previewLetter = wrapper.findComponent(letterStub);
    expect(previewLetter.props('preserveCssPriority')).toBe(true);
    expect(previewLetter.props('html')).toContain('Updated amount 240');
    expect(previewLetter.props('html')).toContain('display:block!important');
    expect(previewLetter.props('html')).not.toContain('Old quoted history');

    await wrapper.find('[data-test-id="email-quoted-toggle"]').trigger('click');
    await nextTick();

    const fullLetter = wrapper.findComponent(letterStub);
    expect(fullLetter.props('preserveCssPriority')).toBe(true);
    expect(fullLetter.props('html')).toContain('Updated amount 240');
    expect(fullLetter.props('html')).toContain('Old quoted history');
  });

  it('preserves print-only media condition on both collapsed preview and full email for <style media="print">', async () => {
    mockContext.contentAttributes.value = {
      email: {
        htmlContent: {
          full: '<style media="print">.details{display:none}</style><p class="details" id="intro">Updated amount 240</p><div class="gmail_quote">Old quoted history</div>',
        },
        textContent: {
          full: 'Updated amount 240',
        },
      },
    };

    const wrapper = mountComponent();
    await nextTick();

    expect(wrapper.find('[data-test-id="email-quoted-toggle"]').exists()).toBe(
      true
    );
    const previewHtml = wrapper.findComponent(letterStub).props('html');
    expect(previewHtml).toContain('@media print');
    expect(previewHtml).not.toMatch(/<style[^>]*\bmedia=/i);
    expect(previewHtml).toContain('Updated amount 240');
    expect(previewHtml).not.toContain('Old quoted history');

    await wrapper.find('[data-test-id="email-quoted-toggle"]').trigger('click');
    await nextTick();

    const fullHtml = wrapper.findComponent(letterStub).props('html');
    expect(fullHtml).toContain('@media print');
    expect(fullHtml).not.toMatch(/<style[^>]*\bmedia=/i);
    expect(fullHtml).toContain('Updated amount 240');
    expect(fullHtml).toContain('Old quoted history');
  });

  it('keeps script, iframe, event handlers, and disallowed inline CSS stripped when preserveCssPriority is enabled', () => {
    const emailAllowedCss = [
      ...allowedCssProperties,
      'transform',
      'transform-origin',
    ];
    const sanitized = sanitizeEmailHtml(
      '<script>window.__xss=1</script><iframe src="https://evil.test"></iframe><p onload="alert(1)" style="position: fixed !important; display: block !important; color: red !important">Safe reply</p>',
      '',
      {
        allowedCssProperties: emailAllowedCss,
        preserveCssPriority: true,
        id: 'msg_security_test',
      }
    );

    expect(sanitized).not.toContain('<script');
    expect(sanitized).not.toContain('<iframe');
    expect(sanitized).not.toContain('onload');
    expect(sanitized).not.toContain('position');
    expect(sanitized).toContain('display: block !important');
    expect(sanitized).toContain('color: red !important');
    expect(sanitized).toContain('Safe reply');
  });

  it('preserves nested @media, quoted braces, and unclosed EOF rules from <style media> on both preview and full branches', async () => {
    const scenarios = [
      {
        html: '<style>.mobile{display:none}@media (max-width: 600px){.desktop{display:none}}</style><style media="(max-width: 600px)">@media (max-width: 480px) { .mobile { display: block; } }</style><p class="desktop">Updated amount 240</p><p class="mobile">Updated amount 240</p><div class="gmail_quote"><p>Prior quoted history</p></div>',
        expectedMedia: '@media (max-width: 600px) and (max-width: 480px)',
        expectedRule: '.mobile { display: block; }',
      },
      {
        html: '<style>.mobile{display:none}@media (max-width: 600px){.desktop{display:none}}</style><style media="screen and (min-width: 1px)">.mobile{font-family:"Sample {Sans}",sans-serif;display:block}</style><p class="desktop">Updated amount 240</p><p class="mobile">Updated amount 240</p><div class="gmail_quote"><p>Prior quoted history</p></div>',
        expectedMedia: '@media screen and (min-width: 1px)',
        expectedRule:
          '.mobile{font-family:"Sample {Sans}",sans-serif;display:block}',
      },
      {
        html: '<style>.mobile{display:none}@media (max-width: 600px){.desktop{display:none}}</style><style media="screen and (min-width: 1px)">.mobile{display:block</style><p class="desktop">Updated amount 240</p><p class="mobile">Updated amount 240</p><div class="gmail_quote"><p>Prior quoted history</p></div>',
        expectedMedia: '@media screen and (min-width: 1px)',
        expectedRule: '.mobile{display:block}',
      },
    ];

    for (let i = 0; i < scenarios.length; i += 1) {
      const scenario = scenarios[i];
      mockContext.contentAttributes.value = {
        email: {
          htmlContent: { full: scenario.html },
          textContent: { full: 'Updated amount 240' },
        },
      };

      const wrapper = mountComponent();
      // eslint-disable-next-line no-await-in-loop
      await nextTick();

      expect(
        wrapper.find('[data-test-id="email-quoted-toggle"]').exists()
      ).toBe(true);
      const previewHtml = wrapper.findComponent(letterStub).props('html');
      expect(previewHtml).toContain(scenario.expectedMedia);
      expect(previewHtml).toContain(scenario.expectedRule);
      expect(previewHtml).not.toMatch(/<style[^>]*\bmedia=/i);
      expect(previewHtml).not.toContain('Prior quoted history');

      // eslint-disable-next-line no-await-in-loop
      await wrapper
        .find('[data-test-id="email-quoted-toggle"]')
        .trigger('click');
      // eslint-disable-next-line no-await-in-loop
      await nextTick();

      const fullHtml = wrapper.findComponent(letterStub).props('html');
      expect(fullHtml).toContain(scenario.expectedMedia);
      expect(fullHtml).toContain(scenario.expectedRule);
      expect(fullHtml).not.toMatch(/<style[^>]*\bmedia=/i);
      expect(fullHtml).toContain('Prior quoted history');
      wrapper.unmount();
    }
  });

  it('preserves screen-list nested @media, commented media tokens, and unquoted url() braces on both preview and full branches', async () => {
    const scenarios = [
      {
        html: '<style>.mobile{display:none}@media(max-width:480px){.desktop{display:none}}</style><style media="screen, (max-width: 600px)">@media (max-width: 600px) { @media (max-width: 480px) { .mobile { display: block } } }</style><p class="desktop">Updated amount 240</p><p class="mobile">Updated amount 240</p><div class="gmail_quote"><p>Prior quoted history</p></div>',
        expectedMedia:
          '@media screen and (max-width: 600px) and (max-width: 480px), (max-width: 600px) and (max-width: 480px)',
        expectedRule: '.mobile { display: block }',
      },
      {
        html: '<style>.mobile{display:none}@media(max-width:480px){.desktop{display:none}}</style><style media="screen/**/and/**/(min-width: 1px)">@media/**/only/**/screen/**/and/**/(min-width:1px){.mobile{display:block}}</style><p class="desktop">Updated amount 240</p><p class="mobile">Updated amount 240</p><div class="gmail_quote"><p>Prior quoted history</p></div>',
        expectedMedia: '@media screen and (min-width: 1px) and (min-width:1px)',
        expectedRule: '.mobile{display:block}',
      },
      {
        html: '<style>.mobile{display:none}@media(max-width:480px){.desktop{display:none}}</style><style media="screen and (min-width: 1px)">.bg{background:url(https://example.com/a}b.png)}@media (min-width: 1px){.mobile{display:block}}</style><p class="desktop">Updated amount 240</p><p class="mobile">Updated amount 240</p><div class="gmail_quote"><p>Prior quoted history</p></div>',
        expectedMedia: '@media screen and (min-width: 1px)',
        expectedRule: '.mobile{display:block}',
      },
    ];

    for (let i = 0; i < scenarios.length; i += 1) {
      const scenario = scenarios[i];
      mockContext.contentAttributes.value = {
        email: {
          htmlContent: { full: scenario.html },
          textContent: { full: 'Updated amount 240' },
        },
      };

      const wrapper = mountComponent();
      // eslint-disable-next-line no-await-in-loop
      await nextTick();

      expect(
        wrapper.find('[data-test-id="email-quoted-toggle"]').exists()
      ).toBe(true);
      const previewHtml = wrapper.findComponent(letterStub).props('html');
      expect(previewHtml).toContain(scenario.expectedMedia);
      expect(previewHtml).toContain(scenario.expectedRule);
      expect(previewHtml).not.toMatch(/<style[^>]*\bmedia=/i);
      expect(previewHtml).not.toContain('Prior quoted history');

      // eslint-disable-next-line no-await-in-loop
      await wrapper
        .find('[data-test-id="email-quoted-toggle"]')
        .trigger('click');
      // eslint-disable-next-line no-await-in-loop
      await nextTick();

      const fullHtml = wrapper.findComponent(letterStub).props('html');
      expect(fullHtml).toContain(scenario.expectedMedia);
      expect(fullHtml).toContain(scenario.expectedRule);
      expect(fullHtml).not.toMatch(/<style[^>]*\bmedia=/i);
      expect(fullHtml).toContain('Prior quoted history');
      wrapper.unmount();
    }
  });

  it('preserves nested @media in plain <style>, boolean <style media>, CSS-escaped url() and @media on both preview and full branches', async () => {
    const scenarios = [
      {
        html: '<style>.mobile{display:none}@media (max-width: 480px){.desktop{display:none}}</style><style>@media (max-width: 600px) { @media (max-width: 480px) { .mobile { display: block } } }</style><p class="desktop">Updated amount 240</p><p class="mobile">Updated amount 240</p><div class="gmail_quote"><p>Previous discussion</p></div>',
        expectedMedia: '@media (max-width: 600px) and (max-width: 480px)',
        expectedRule: '.mobile { display: block }',
      },
      {
        html: '<style>.mobile{display:none}@media (max-width: 480px){.desktop{display:none}}</style><style media>@media (max-width: 600px) { @media (max-width: 480px) { .mobile { display: block } } }</style><p class="desktop">Updated amount 240</p><p class="mobile">Updated amount 240</p><div class="gmail_quote"><p>Previous discussion</p></div>',
        expectedMedia: '@media (max-width: 600px) and (max-width: 480px)',
        expectedRule: '.mobile { display: block }',
      },
      {
        html: '<style>.mobile{display:none}@media (max-width: 480px){.desktop{display:none}}</style><style media="all">.unused { background-image: u\\72l(/qa-asset/a}b.png) } @media (max-width: 480px) { .mobile { display: block } }</style><p class="desktop">Updated amount 240</p><p class="mobile">Updated amount 240</p><div class="gmail_quote"><p>Previous discussion</p></div>',
        expectedMedia: '@media (max-width: 480px)',
        expectedRule: '.mobile { display: block }',
      },
      {
        html: '<style>.mobile{display:none}@media (max-width: 480px){.desktop{display:none}}</style><style media="all">@m\\65dia (max-width: 480px) { .mobile { display: block } }</style><p class="desktop">Updated amount 240</p><p class="mobile">Updated amount 240</p><div class="gmail_quote"><p>Previous discussion</p></div>',
        expectedMedia: '@media (max-width: 480px)',
        expectedRule: '.mobile { display: block }',
      },
    ];

    for (let i = 0; i < scenarios.length; i += 1) {
      const scenario = scenarios[i];
      mockContext.contentAttributes.value = {
        email: {
          htmlContent: { full: scenario.html },
          textContent: { full: 'Updated amount 240' },
        },
      };

      const wrapper = mountComponent();
      // eslint-disable-next-line no-await-in-loop
      await nextTick();

      expect(
        wrapper.find('[data-test-id="email-quoted-toggle"]').exists()
      ).toBe(true);
      const previewHtml = wrapper.findComponent(letterStub).props('html');
      expect(previewHtml).toContain(scenario.expectedMedia);
      expect(previewHtml).toContain(scenario.expectedRule);
      expect(previewHtml).not.toMatch(/<style[^>]*\bmedia\b/i);
      expect(previewHtml).not.toContain('Previous discussion');

      // eslint-disable-next-line no-await-in-loop
      await wrapper
        .find('[data-test-id="email-quoted-toggle"]')
        .trigger('click');
      // eslint-disable-next-line no-await-in-loop
      await nextTick();

      const fullHtml = wrapper.findComponent(letterStub).props('html');
      expect(fullHtml).toContain(scenario.expectedMedia);
      expect(fullHtml).toContain(scenario.expectedRule);
      expect(fullHtml).not.toMatch(/<style[^>]*\bmedia\b/i);
      expect(fullHtml).toContain('Previous discussion');
      wrapper.unmount();
    }
  });

  it('preserves CSS-escaped @media conditions on both preview and full branches', async () => {
    const scenarios = [
      {
        html: '<style>.qa-mobile{display:none}@media (max-width:480px){.qa-current{display:none}}</style><style>@media (max-wid\\74h:480px) { .qa-mobile { display: block } }</style><p class="qa-current">Updated amount 240</p><p class="qa-mobile">Updated amount 240</p><div class="gmail_quote"><p>Prior quoted history</p></div>',
        expectedSnippet: '@media (max-width:480px)',
      },
      {
        html: '<style>.qa-mobile{display:none}@media (max-width:480px){.qa-current{display:none}}</style><style>@media (max-width:480p\\78) { .qa-mobile { display: block } }</style><p class="qa-current">Updated amount 240</p><p class="qa-mobile">Updated amount 240</p><div class="gmail_quote"><p>Prior quoted history</p></div>',
        expectedSnippet: '@media (max-width:480px)',
      },
      {
        html: '<style>.qa-mobile{display:none}@media screen and (max-width:480px){.qa-current{display:none}}</style><style>@media scr\\65 en and (max-width:480px) { .qa-mobile { display: block } }</style><p class="qa-current">Updated amount 240</p><p class="qa-mobile">Updated amount 240</p><div class="gmail_quote"><p>Prior quoted history</p></div>',
        expectedSnippet: '@media screen and (max-width:480px)',
      },
    ];

    for (let i = 0; i < scenarios.length; i += 1) {
      const scenario = scenarios[i];
      mockContext.contentAttributes.value = {
        email: {
          htmlContent: { full: scenario.html },
          textContent: { full: 'Updated amount 240' },
        },
      };

      const wrapper = mountComponent();
      // eslint-disable-next-line no-await-in-loop
      await nextTick();

      expect(
        wrapper.find('[data-test-id="email-quoted-toggle"]').exists()
      ).toBe(true);
      const previewHtml = wrapper.findComponent(letterStub).props('html');
      expect(previewHtml).toContain(scenario.expectedSnippet);
      expect(previewHtml).not.toContain('Prior quoted history');

      // eslint-disable-next-line no-await-in-loop
      await wrapper
        .find('[data-test-id="email-quoted-toggle"]')
        .trigger('click');
      // eslint-disable-next-line no-await-in-loop
      await nextTick();

      const fullHtml = wrapper.findComponent(letterStub).props('html');
      expect(fullHtml).toContain(scenario.expectedSnippet);
      expect(fullHtml).toContain('Prior quoted history');
      wrapper.unmount();
    }
  });

  it('keeps stray closing braces invalid in plain <style> on both preview and full branches', async () => {
    const scenarios = [
      {
        html: '<style>.qa-current{display:block}</style><style>}.qa-current{display:none}</style><p class="qa-current">Updated amount 240</p><div class="gmail_quote"><p>Prior quoted history</p></div>',
        expectedSnippet: '}.qa-current{display:none}',
      },
      {
        html: '<style>.qa-current{display:block}</style><style>}}.qa-current{display:none}</style><p class="qa-current">Updated amount 240</p><div class="gmail_quote"><p>Prior quoted history</p></div>',
        expectedSnippet: '}}.qa-current{display:none}',
      },
    ];

    for (let i = 0; i < scenarios.length; i += 1) {
      const scenario = scenarios[i];
      mockContext.contentAttributes.value = {
        email: {
          htmlContent: { full: scenario.html },
          textContent: { full: 'Updated amount 240' },
        },
      };

      const wrapper = mountComponent();
      // eslint-disable-next-line no-await-in-loop
      await nextTick();

      expect(
        wrapper.find('[data-test-id="email-quoted-toggle"]').exists()
      ).toBe(true);
      const previewHtml = wrapper.findComponent(letterStub).props('html');
      expect(previewHtml).toContain(scenario.expectedSnippet);
      expect(previewHtml).not.toContain('Prior quoted history');

      // eslint-disable-next-line no-await-in-loop
      await wrapper
        .find('[data-test-id="email-quoted-toggle"]')
        .trigger('click');
      // eslint-disable-next-line no-await-in-loop
      await nextTick();

      const fullHtml = wrapper.findComponent(letterStub).props('html');
      expect(fullHtml).toContain(scenario.expectedSnippet);
      expect(fullHtml).toContain('Prior quoted history');
      wrapper.unmount();
    }
  });

  it('preserves CSS dimension escape boundaries and NBSP in media queries without hiding current reply', async () => {
    const scenarios = [
      {
        html: '<style>@media (max-width:4\\65 2px){.qa-current{display:none}}</style><p class="qa-current">Updated amount 240</p><div class="gmail_quote"><p>Prior quoted history</p></div>',
        expectedSnippet: '(max-width:4\\65 2px)',
        forbiddenSnippet: '4e2px',
      },
      {
        html: '<style media="(max-width:4\\65 2px)">.qa-current{display:none}</style><p class="qa-current">Updated amount 240</p><div class="gmail_quote"><p>Prior quoted history</p></div>',
        expectedSnippet: '(max-width:4\\65 2px)',
        forbiddenSnippet: '4e2px',
      },
      {
        html: '<style>@media scr\\65 en\u00A0and\u00A0(max-width:480px){.qa-current{display:none}}</style><p class="qa-current">Updated amount 240</p><div class="gmail_quote"><p>Prior quoted history</p></div>',
        expectedSnippet: 'screen\u00A0and\u00A0(max-width:480px)',
        forbiddenSnippet: 'screen and (max-width:480px)',
      },
    ];

    for (let i = 0; i < scenarios.length; i += 1) {
      const scenario = scenarios[i];
      mockContext.contentAttributes.value = {
        email: {
          htmlContent: { full: scenario.html },
          textContent: { full: 'Updated amount 240' },
        },
      };

      const wrapper = mountComponent();
      // eslint-disable-next-line no-await-in-loop
      await nextTick();

      expect(
        wrapper.find('[data-test-id="email-quoted-toggle"]').exists()
      ).toBe(true);
      const previewHtml = wrapper.findComponent(letterStub).props('html');
      expect(previewHtml).toContain(scenario.expectedSnippet);
      expect(previewHtml).not.toContain(scenario.forbiddenSnippet);
      expect(previewHtml).not.toContain('Prior quoted history');

      // eslint-disable-next-line no-await-in-loop
      await wrapper
        .find('[data-test-id="email-quoted-toggle"]')
        .trigger('click');
      // eslint-disable-next-line no-await-in-loop
      await nextTick();

      const fullHtml = wrapper.findComponent(letterStub).props('html');
      expect(fullHtml).toContain(scenario.expectedSnippet);
      expect(fullHtml).not.toContain(scenario.forbiddenSnippet);
      expect(fullHtml).toContain('Prior quoted history');
      wrapper.unmount();
    }
  });

  it('drops stray-brace rules in <style media> and preserves }; recovery in plain <style> without auto-expanding history', async () => {
    const scenarios = [
      {
        html: '<style>.qa-current{display:block}</style><style media="screen">}.qa-current{display:none}</style><p class="qa-current">Updated amount 240</p><div class="gmail_quote"><p>Prior quoted history</p></div>',
        expectedSnippet: '.qa-current{display:block}',
        forbiddenSnippet: '.qa-current{display:none}',
      },
      {
        html: '<style>.qa-current{display:block}</style><style media="(max-width:480px)">}}.qa-current{display:none}</style><p class="qa-current">Updated amount 240</p><div class="gmail_quote"><p>Prior quoted history</p></div>',
        expectedSnippet: '.qa-current{display:block}',
        forbiddenSnippet: '.qa-current{display:none}',
      },
      {
        html: '<style>.qa-current{display:block}</style><style>};.qa-current{display:none}</style><p class="qa-current">Updated amount 240</p><div class="gmail_quote"><p>Prior quoted history</p></div>',
        expectedSnippet: '};.qa-current{display:none}',
        forbiddenSnippet: null,
      },
    ];

    for (let i = 0; i < scenarios.length; i += 1) {
      const scenario = scenarios[i];
      mockContext.contentAttributes.value = {
        email: {
          htmlContent: { full: scenario.html },
          textContent: { full: 'Updated amount 240' },
        },
      };

      const wrapper = mountComponent();
      // eslint-disable-next-line no-await-in-loop
      await nextTick();

      expect(
        wrapper.find('[data-test-id="email-quoted-toggle"]').exists()
      ).toBe(true);
      const previewHtml = wrapper.findComponent(letterStub).props('html');
      expect(previewHtml).toContain(scenario.expectedSnippet);
      if (scenario.forbiddenSnippet) {
        expect(previewHtml).not.toContain(scenario.forbiddenSnippet);
      }
      expect(previewHtml).not.toContain('Prior quoted history');

      // eslint-disable-next-line no-await-in-loop
      await wrapper
        .find('[data-test-id="email-quoted-toggle"]')
        .trigger('click');
      // eslint-disable-next-line no-await-in-loop
      await nextTick();

      const fullHtml = wrapper.findComponent(letterStub).props('html');
      expect(fullHtml).toContain(scenario.expectedSnippet);
      if (scenario.forbiddenSnippet) {
        expect(fullHtml).not.toContain(scenario.forbiddenSnippet);
      }
      expect(fullHtml).toContain('Prior quoted history');
      wrapper.unmount();
    }
  });

  it('renders transactional HTML emails (e.g. Instagram verification card) at full natural height with min-w-0 and no forced expand', async () => {
    mockContext.messageType.value = 0;
    mockContext.isLastMessage.value = false;
    mockContext.contentAttributes.value = {
      email: {
        htmlContent: {
          full: '<table width="600" style="margin:0 auto"><tr><td><h1>Verify your profile</h1><p>Use code <strong>482910</strong> to confirm your Instagram account.</p></td></tr></table>',
        },
        textContent: {
          full: 'Verify your profile. Use code 482910.',
        },
      },
    };

    const wrapper = mountComponent({ scrollHeight: 720 });
    await nextTick();
    await nextTick();

    const section = wrapper.find('section');
    const body = wrapper.find('[data-test-id="email-content-body"]');
    expect(section.classes()).toContain('min-w-0');
    expect(body.classes()).toContain('min-w-0');
    expect(body.classes()).toContain('pb-1');
    expect(body.classes()).not.toContain('max-h-[400px]');
    expect(body.classes()).not.toContain('max-h-[1200px]');
    expect(body.classes()).not.toContain('overflow-hidden');
    expect(wrapper.find('[data-test-id="email-long-overlay"]').exists()).toBe(
      false
    );
    expect(wrapper.find('[data-test-id="email-expand-button"]').exists()).toBe(
      false
    );
    expect(wrapper.find('[data-test-id="email-quoted-toggle"]').exists()).toBe(
      false
    );
  });

  it('passes explicit inset footer padding to BaseBubble for zero-padding email cards', () => {
    const wrapper = mountComponent();

    expect(
      wrapper.find('[data-bubble-name="email"]').attributes('footer-class')
    ).toBe('mt-1.5 px-3 pb-3');
  });
});

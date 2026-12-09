import { ref } from 'vue';
import { mount } from '@vue/test-utils';
import { describe, expect, it, vi } from 'vitest';
import { MESSAGE_VARIANTS, ORIENTATION } from '../constants';

const mockContext = {
  variant: ref(MESSAGE_VARIANTS.USER),
  orientation: ref(ORIENTATION.LEFT),
  inReplyTo: ref(null),
  shouldGroupWithNext: ref(false),
  contentAttributes: ref({}),
};

vi.mock('../provider.js', () => ({
  useMessageContext: () => mockContext,
}));

vi.mock('vue-i18n', () => ({
  useI18n: () => ({ t: key => key }),
}));

import BaseBubble from './Base.vue';

const mountBase = ({
  props = {},
  variant = MESSAGE_VARIANTS.USER,
  orientation = ORIENTATION.LEFT,
  shouldGroupWithNext = false,
  contentAttributes = {},
} = {}) => {
  mockContext.variant.value = variant;
  mockContext.orientation.value = orientation;
  mockContext.shouldGroupWithNext.value = shouldGroupWithNext;
  mockContext.contentAttributes.value = contentAttributes;

  return mount(BaseBubble, {
    props,
    slots: { default: '<div data-testid="slot-body">Body</div>' },
    global: {
      stubs: {
        MessageReactions: {
          template: '<div data-testid="message-reactions">👍</div>',
        },
        MessageMeta: {
          template: '<div class="message-meta-root">12:00</div>',
        },
      },
    },
  });
};

describe('Base bubble footer alignment and padding', () => {
  it('renders MessageReactions and MessageMeta together in the shared items-center footer without extra padding by default', () => {
    const wrapper = mountBase();
    const footer = wrapper.get('[data-testid="message-bubble-footer"]');

    expect(footer.classes()).toContain('message-bubble-footer');
    expect(footer.classes()).toContain('items-center');
    expect(footer.classes()).toContain('mt-1.5');
    expect(footer.classes()).not.toContain('px-3');
    expect(footer.classes()).not.toContain('pb-2.5');
    expect(footer.find('[data-testid="message-reactions"]').exists()).toBe(
      true
    );
    expect(footer.find('.message-meta-root').exists()).toBe(true);
  });

  it('applies custom footerClass cleanly without keeping conflicting mt-1.5', () => {
    const wrapper = mountBase({
      props: { footerClass: 'mt-0 px-3 pb-2.5' },
    });
    const footer = wrapper.get('[data-testid="message-bubble-footer"]');

    expect(footer.classes()).toContain('mt-0');
    expect(footer.classes()).toContain('px-3');
    expect(footer.classes()).toContain('pb-2.5');
    expect(footer.classes()).not.toContain('mt-1.5');
  });

  it('preserves default email footer padding when footerClass is omitted', () => {
    const wrapper = mountBase({
      variant: MESSAGE_VARIANTS.EMAIL,
    });
    const footer = wrapper.get('[data-testid="message-bubble-footer"]');

    expect(footer.classes()).toContain('mt-1.5');
    expect(footer.classes()).toContain('px-3');
    expect(footer.classes()).toContain('pb-3');
  });

  it('keeps reactions inside the padded footer when hideMeta is true (e.g. VoiceCall)', () => {
    const wrapper = mountBase({
      props: {
        hideMeta: true,
        footerClass: 'mt-0 px-3 pb-2.5',
      },
    });
    const footer = wrapper.get('[data-testid="message-bubble-footer"]');

    expect(footer.classes()).toContain('px-3');
    expect(footer.classes()).toContain('pb-2.5');
    expect(footer.find('[data-testid="message-reactions"]').exists()).toBe(
      true
    );
    expect(footer.find('.message-meta-root').exists()).toBe(false);
  });

  it('pushes MessageMeta to the trailing edge on outgoing messages', () => {
    const wrapper = mountBase({
      variant: MESSAGE_VARIANTS.AGENT,
      orientation: ORIENTATION.RIGHT,
      props: { footerClass: 'mt-0 px-3 pb-2.5' },
    });
    const meta = wrapper.get('.message-meta-root');

    expect(meta.classes()).toContain('ltr:ml-auto');
    expect(meta.classes()).toContain('rtl:mr-auto');
  });

  it('does not render footer for activity messages', () => {
    const wrapper = mountBase({
      variant: MESSAGE_VARIANTS.ACTIVITY,
    });

    expect(wrapper.find('[data-testid="message-bubble-footer"]').exists()).toBe(
      false
    );
  });

  it('uses default mb-1 spacing on group-sender-header when headerClass is omitted', () => {
    const wrapper = mountBase({
      contentAttributes: {
        groupSender: { name: 'Yerman Abdulov', username: 'abduloverman' },
      },
    });
    const header = wrapper.get('[data-testid="group-sender-header"]');

    expect(header.classes()).toContain('mb-1');
    expect(header.classes()).not.toContain('px-3');
  });

  it('applies custom headerClass cleanly on group-sender-header without keeping default mb-1', () => {
    const wrapper = mountBase({
      props: { headerClass: 'px-3 pt-2.5 mb-0' },
      contentAttributes: {
        groupSender: { name: 'Yerman Abdulov', username: 'abduloverman' },
      },
    });
    const header = wrapper.get('[data-testid="group-sender-header"]');

    expect(header.classes()).toContain('px-3');
    expect(header.classes()).toContain('pt-2.5');
    expect(header.classes()).toContain('mb-0');
    expect(header.classes()).not.toContain('mb-1');
  });
});

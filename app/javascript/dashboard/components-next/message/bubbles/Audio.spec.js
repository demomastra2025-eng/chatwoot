import { ref } from 'vue';
import { mount } from '@vue/test-utils';
import { describe, expect, it, vi } from 'vitest';
import { MESSAGE_VARIANTS, ORIENTATION } from '../constants';

const mockContext = {
  attachments: ref([
    {
      id: 42,
      fileType: 'audio',
      dataUrl: 'https://app.test/audio/sample.ogg',
    },
  ]),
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

import AudioBubble from './Audio.vue';

const mountAudio = ({
  variant = MESSAGE_VARIANTS.USER,
  orientation = ORIENTATION.LEFT,
  contentAttributes = {},
} = {}) => {
  mockContext.variant.value = variant;
  mockContext.orientation.value = orientation;
  mockContext.contentAttributes.value = contentAttributes;

  return mount(AudioBubble, {
    global: {
      stubs: {
        AudioChip: {
          template: '<div data-testid="audio-chip-stub" />',
        },
        MessageReactions: {
          template: '<div data-testid="message-reactions">👍</div>',
        },
        MessageMeta: {
          template: '<div class="message-meta-root">Dec 6, 4:15 PM</div>',
        },
      },
    },
  });
};

describe('Audio bubble', () => {
  it('applies unified footer padding to the shared footer container for both reactions and meta (incoming)', () => {
    const wrapper = mountAudio({
      variant: MESSAGE_VARIANTS.USER,
      orientation: ORIENTATION.LEFT,
    });

    const footer = wrapper.get('[data-testid="message-bubble-footer"]');
    const reactions = footer.get('[data-testid="message-reactions"]');
    const meta = footer.get('.message-meta-root');

    expect(footer.classes()).toContain('items-center');
    expect(footer.classes()).toContain('mt-0');
    expect(footer.classes()).toContain('px-3');
    expect(footer.classes()).toContain('pb-2.5');
    expect(reactions.element.parentElement).toBe(footer.element);
    expect(meta.element.parentElement).toBe(footer.element);
  });

  it('aligns reactions and meta cleanly on outgoing audio bubbles', () => {
    const wrapper = mountAudio({
      variant: MESSAGE_VARIANTS.AGENT,
      orientation: ORIENTATION.RIGHT,
    });

    const footer = wrapper.get('[data-testid="message-bubble-footer"]');
    const meta = footer.get('.message-meta-root');

    expect(footer.classes()).toContain('px-3');
    expect(footer.classes()).toContain('pb-2.5');
    expect(meta.classes()).toContain('ltr:ml-auto');
  });

  it('applies balanced internal padding to group-sender-header on incoming group audio bubbles', () => {
    const wrapper = mountAudio({
      variant: MESSAGE_VARIANTS.USER,
      orientation: ORIENTATION.LEFT,
      contentAttributes: {
        groupSender: { name: 'Yerman Abdulov', username: 'abduloverman' },
      },
    });

    const header = wrapper.get('[data-testid="group-sender-header"]');

    expect(header.classes()).toContain('px-3');
    expect(header.classes()).toContain('pt-2.5');
    expect(header.classes()).toContain('mb-0');
    expect(header.text()).toContain('Yerman Abdulov');
    expect(header.text()).toContain('@abduloverman');
  });
});

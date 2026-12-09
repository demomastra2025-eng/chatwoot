import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { mount, flushPromises } from '@vue/test-utils';
import { defineComponent, h, ref } from 'vue';
import { provideMessageContext } from './provider';
import FormattedContent from './bubbles/Text/FormattedContent.vue';
import AudioChip from './chips/Audio.vue';
import VoiceCallBubble from './bubbles/VoiceCall.vue';
import {
  resetInChatSearch,
  setInChatSearchHighlight,
} from 'dashboard/composables/useInChatSearch';

vi.mock('vue-i18n', () => ({
  useI18n: () => ({ t: key => key }),
}));

vi.mock('vue-router', () => ({
  useRoute: () => ({ params: { accountId: '530' } }),
  useRouter: () => ({ push: vi.fn() }),
}));

vi.mock('dashboard/composables/useAttachmentAvailability', () => ({
  useAttachmentAvailability: () => ({
    isPurged: ref(false),
    refreshAfterMediaFailure: vi.fn(),
  }),
}));

vi.mock('dashboard/composables/store', () => ({
  useMapGetter: () => ref([]),
}));

vi.mock('wavesurfer.js', () => ({
  default: {
    create: vi.fn(() => ({
      on: vi.fn(),
      destroy: vi.fn(),
      load: vi.fn(),
      playPause: vi.fn(),
      setMuted: vi.fn(),
      setPlaybackRate: vi.fn(),
      getDuration: vi.fn(() => 10),
      getCurrentTime: vi.fn(() => 0),
    })),
  },
}));

const mountWithMessageContext = (child, props, contextOverrides = {}) => {
  const Wrapper = defineComponent({
    setup() {
      provideMessageContext({
        id: ref(contextOverrides.id ?? 15543),
        variant: ref(contextOverrides.variant ?? 'user'),
        content: ref(''),
        conversationId: ref(1),
        createdAt: ref(1700000000),
        currentUserId: ref(1),
        inboxId: ref(1),
        contentAttributes: ref(contextOverrides.contentAttributes ?? {}),
        contentType: ref('text'),
        messageType: ref(0),
        status: ref('sent'),
      });
      return () => h(child, props);
    },
  });

  return mount(Wrapper, {
    global: {
      directives: {
        'dompurify-html': {
          mounted(el, binding) {
            el.innerHTML = binding.value || '';
          },
          updated(el, binding) {
            el.innerHTML = binding.value || '';
          },
        },
      },
      mocks: {
        $t: key => key,
      },
      stubs: {
        Icon: true,
        BaseBubble: { template: '<div><slot /></div>' },
      },
    },
  });
};

describe('In-chat search message highlighting & transcript auto-expand', () => {
  beforeEach(() => {
    resetInChatSearch();
  });

  afterEach(() => {
    resetInChatSearch();
  });

  it('highlights matching substrings inside FormattedContent without breaking markup', async () => {
    setInChatSearchHighlight({
      query: 'номер 47',
      matchId: 101,
      matchSource: 'content',
    });

    const wrapper = mountWithMessageContext(
      FormattedContent,
      { content: 'Контрольный номер 47 подтверждён' },
      { id: 101 }
    );
    await flushPromises();

    const marks = wrapper.findAll('mark[data-in-chat-search-mark]');
    expect(marks).toHaveLength(1);
    expect(marks[0].text()).toBe('номер 47');
    expect(marks[0].classes()).toContain('onelink-search-mark--active');
  });

  it('auto-expands collapsed Audio transcript and highlights match when Audio is the active search match', async () => {
    const wrapper = mountWithMessageContext(
      AudioChip,
      {
        attachment: {
          id: 9001,
          messageId: 15543,
          fileType: 'audio',
          dataUrl: 'https://example.com/voice.ogg',
          transcribedText:
            'Здравствуйте. Контрольный номер 47. Ничего не записывайте.',
        },
        collapseTranscript: true,
      },
      { id: 15543 }
    );
    await flushPromises();

    expect(wrapper.find('[data-testid="audio-transcript"]').exists()).toBe(
      false
    );

    setInChatSearchHighlight({
      query: 'контрольный номер 47',
      matchId: 15543,
      matchSource: 'audio_transcript',
    });
    await flushPromises();

    const transcript = wrapper.find('[data-testid="audio-transcript"]');
    expect(transcript.exists()).toBe(true);
    const mark = transcript.find('mark[data-in-chat-search-mark]');
    expect(mark.exists()).toBe(true);
    expect(mark.text()).toBe('Контрольный номер 47');
    expect(mark.classes()).toContain('onelink-search-mark--active');
  });

  it('auto-expands VoiceCall accordion and highlights double-encoded transcript_summary without recording URL', async () => {
    const doubleEncoded = JSON.stringify({
      data: {
        status: 'completed',
        call_direction: 'outbound',
        recording: {
          transcription: {
            text: 'Клиент подтвердил, что запись на приём подходит.',
            summary: 'Запись на приём подтверждена.',
          },
        },
      },
    });

    const wrapper = mountWithMessageContext(
      VoiceCallBubble,
      {},
      {
        id: 14313,
        contentAttributes: doubleEncoded,
      }
    );
    await flushPromises();

    const accordion = wrapper.find(
      '[data-testid="voice-call-recording-accordion"]'
    );
    expect(accordion.exists()).toBe(true);
    expect(accordion.element.open).toBe(false);

    setInChatSearchHighlight({
      query: 'запись на приём',
      matchId: 14313,
      matchSource: 'call_transcript',
    });
    await flushPromises();

    expect(accordion.element.open).toBe(true);
    const mark = accordion.find('mark[data-in-chat-search-mark]');
    expect(mark.exists()).toBe(true);
    expect(mark.text()).toBe('Запись на приём');
    expect(mark.classes()).toContain('onelink-search-mark--active');
  });
});

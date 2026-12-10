import { describe, expect, it, vi } from 'vitest';
import { flushPromises, mount } from '@vue/test-utils';
import { computed, h, ref } from 'vue';

import { messageTimestamp } from 'shared/helpers/timeHelper';
import { MESSAGE_TYPES, MESSAGE_VARIANTS, ORIENTATION } from '../constants';
import { provideMessageContext } from '../provider.js';

const {
  routerPushMock,
  acceptWhatsappCallByIdMock,
  routeMock,
  showTelephonyCallMock,
} = vi.hoisted(() => ({
  routerPushMock: vi.fn(),
  acceptWhatsappCallByIdMock: vi.fn(),
  routeMock: { params: { accountId: '1' } },
  showTelephonyCallMock: vi.fn(),
}));

vi.mock('next/message/chips/Audio.vue', () => ({
  default: {
    name: 'AudioChip',
    props: {
      attachment: { type: Object, required: true },
      showTranscribedText: { type: Boolean, default: false },
      collapseTranscript: { type: Boolean, default: true },
    },
    template:
      '<div data-testid="voice-call-recording" :data-url="attachment.dataUrl" :data-extension="attachment.extension" :data-transcribed-text="attachment.transcribedText" :data-show-transcribed-text="String(showTranscribedText)" :data-collapse-transcript="String(collapseTranscript)" />',
  },
}));

vi.mock('vue-router', () => ({
  useRouter: () => ({ push: routerPushMock }),
  useRoute: () => routeMock,
}));

vi.mock('dashboard/composables/useWhatsappCallSession', () => ({
  acceptWhatsappCallById: acceptWhatsappCallByIdMock,
}));

vi.mock('dashboard/api/channel/voice/voiceAPIClient', () => ({
  default: {
    showTelephonyCall: showTelephonyCallMock,
  },
}));

import VoiceCall from './VoiceCall.vue';

vi.mock('dashboard/composables/store', () => ({
  useMapGetter: () => ref(() => []),
}));

vi.mock('dashboard/composables/useTransformKeys', () => ({
  useSnakeCase: value => value,
}));

const buildWrapper = contextOverrides => {
  const context = {
    content: ref('WhatsApp Call'),
    conversationId: ref(42),
    createdAt: ref(1776346354),
    currentUserId: ref(7),
    id: ref(100),
    inboxId: ref(84),
    groupWithNext: ref(false),
    isEmailInbox: ref(false),
    private: ref(false),
    senderId: ref(9),
    error: ref(null),
    attachments: ref([]),
    contentAttributes: ref({
      data: {
        status: 'ringing',
        meta: {
          created_at: 1776346354,
          ringing_at: 1776346354,
        },
      },
    }),
    contentType: ref('voice_call'),
    status: ref('sent'),
    messageType: ref(MESSAGE_TYPES.INCOMING),
    inReplyTo: ref(null),
    senderType: ref('Contact'),
    sender: ref(null),
    orientation: computed(() => ORIENTATION.LEFT),
    variant: computed(() => MESSAGE_VARIANTS.USER),
    isBotOrAgentMessage: computed(() => false),
    isPrivate: computed(() => false),
    shouldGroupWithNext: computed(() => false),
    ...contextOverrides,
  };

  const Host = {
    setup() {
      provideMessageContext(context);
      return () => h(VoiceCall);
    },
  };

  return mount(Host, {
    global: {
      mocks: {
        $t: (key, params = {}) => {
          if (params.name) return `${key} ${params.name}`;
          if (Number.isInteger(params.score)) return `${key} ${params.score}%`;
          if (
            Number.isInteger(params.passed) &&
            Number.isInteger(params.total)
          ) {
            return `${key} ${params.passed}/${params.total}`;
          }
          return Number.isInteger(params.channel)
            ? `${key} ${params.channel}`
            : key;
        },
      },
      stubs: {
        BaseBubble: {
          template: '<div><slot /></div>',
        },
        Icon: {
          template: '<i />',
        },
      },
    },
  });
};

describe('VoiceCall bubble', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    showTelephonyCallMock.mockResolvedValue({});
  });

  it('renders the saved call time', () => {
    const wrapper = buildWrapper();

    expect(wrapper.text()).toContain(messageTimestamp(1776346354, 'HH:mm'));
  });

  it('renders duration when it can be derived reliably from call metadata', () => {
    const wrapper = buildWrapper({
      contentAttributes: ref({
        data: {
          status: 'completed',
          meta: {
            created_at: 1776346354,
            started_at: 1776346364,
            ended_at: 1776346365,
          },
        },
      }),
    });

    expect(wrapper.text()).toContain('00:01');
  });

  it('uses recording duration for completed browser-recorded calls', () => {
    const wrapper = buildWrapper({
      contentAttributes: ref({
        data: {
          status: 'completed',
          duration: 28,
          recordingUrl:
            '/api/v1/accounts/1/telephony/calls/asterisk_analog%3Alocal%3Acall-1/recording',
          recording: {
            durationMs: 4797,
            contentType: 'audio/webm',
          },
        },
      }),
    });

    expect(wrapper.text()).toContain('00:05');
    expect(wrapper.text()).not.toContain('00:28');
  });

  it('expands the call bubble width for longer call recordings', () => {
    const wrapper = buildWrapper({
      contentAttributes: ref({
        data: {
          status: 'completed',
          duration: 240,
          recordingUrl:
            '/api/v1/accounts/1/telephony/calls/call-1/recording.wav',
        },
      }),
    });

    expect(
      wrapper.find('.voice-call-bubble-body').attributes('style')
    ).toContain('--voice-call-bubble-width: min(48rem, calc(100vw - 8rem));');
  });

  it('keeps the compact call bubble width when no recording is available', () => {
    const wrapper = buildWrapper({
      contentAttributes: ref({
        data: {
          status: 'no_answer',
          duration: 240,
        },
      }),
    });

    expect(
      wrapper.find('.voice-call-bubble-body').attributes('style')
    ).toContain('--voice-call-bubble-width: 20rem;');
  });

  it('keeps the compact call bubble width before the recording is renderable', () => {
    const wrapper = buildWrapper({
      contentAttributes: ref({
        data: {
          status: 'ringing',
          duration: 240,
          recordingUrl:
            '/api/v1/accounts/1/telephony/calls/call-1/recording.wav',
        },
      }),
    });

    expect(
      wrapper.find('.voice-call-bubble-body').attributes('style')
    ).toContain('--voice-call-bubble-width: 20rem;');
  });

  it('uses the Captain icon for AI voice status inside call bubbles', () => {
    const wrapper = buildWrapper({
      contentAttributes: ref({
        data: {
          status: 'completed',
          aiVoice: {
            enabled: true,
            answered: true,
          },
        },
      }),
    });

    expect(wrapper.find('.i-woot-captain').exists()).toBe(true);
    expect(wrapper.find('.i-ph-robot-bold').exists()).toBe(false);
  });

  it('normalizes Rails voice call statuses before rendering labels', () => {
    const wrapper = buildWrapper({
      contentAttributes: ref({
        data: {
          status: 'in_progress',
        },
      }),
    });

    expect(wrapper.text()).toContain(
      'CONVERSATION.VOICE_CALL.CALL_IN_PROGRESS'
    );
  });

  it('renders completed inbound answered calls with answered subtext', () => {
    const wrapper = buildWrapper({
      contentAttributes: ref({
        data: {
          status: 'completed',
          callDirection: 'inbound',
          meta: {
            started_at: 1776346364,
            duration: 20,
          },
        },
      }),
    });

    expect(wrapper.text()).toContain('CONVERSATION.VOICE_CALL.CALL_ENDED');
    expect(wrapper.text()).toContain('CONVERSATION.VOICE_CALL.YOU_ANSWERED');
    expect(wrapper.text()).not.toContain('CONVERSATION.VOICE_CALL.NO_ANSWER');
  });

  it('renders the answering operator name for native inbound calls', () => {
    const wrapper = buildWrapper({
      contentAttributes: ref({
        data: {
          status: 'completed',
          callDirection: 'inbound',
          meta: {
            duration: 20,
            operator_claim: {
              user_name: 'Ахан',
            },
          },
        },
      }),
    });

    expect(wrapper.text()).toContain('CONVERSATION.VOICE_CALL.CALL_ENDED');
    expect(wrapper.text()).toContain('CONVERSATION.VOICE_CALL.ANSWERED_BY');
    expect(wrapper.text()).toContain('Ахан');
    expect(wrapper.text()).not.toContain(
      'CONVERSATION.VOICE_CALL.YOU_ANSWERED'
    );
    expect(wrapper.text()).not.toContain('CONVERSATION.VOICE_CALL.NO_ANSWER');
  });

  it('renders completed outbound answered calls with answered subtext', () => {
    const wrapper = buildWrapper({
      messageType: ref(MESSAGE_TYPES.OUTGOING),
      contentAttributes: ref({
        data: {
          status: 'completed',
          callDirection: 'outbound',
          duration: 42,
        },
      }),
    });

    expect(wrapper.text()).toContain('CONVERSATION.VOICE_CALL.CALL_ENDED');
    expect(wrapper.text()).toContain('CONVERSATION.VOICE_CALL.THEY_ANSWERED');
    expect(wrapper.text()).not.toContain('CONVERSATION.VOICE_CALL.NO_ANSWER');
  });

  it('renders completed unanswered calls with no-answer subtext', () => {
    const wrapper = buildWrapper({
      contentAttributes: ref({
        data: {
          status: 'completed',
          meta: {
            duration: 0,
          },
        },
      }),
    });

    expect(wrapper.text()).toContain('CONVERSATION.VOICE_CALL.MISSED_CALL');
    expect(wrapper.text()).toContain('CONVERSATION.VOICE_CALL.NO_ANSWER');
    expect(wrapper.text()).not.toContain('CONVERSATION.VOICE_CALL.CALL_ENDED');
    expect(wrapper.text()).not.toContain(
      'CONVERSATION.VOICE_CALL.YOU_ANSWERED'
    );
  });

  it('renders completed unanswered outbound calls as outgoing no-answer calls', () => {
    const wrapper = buildWrapper({
      messageType: ref(MESSAGE_TYPES.OUTGOING),
      contentAttributes: ref({
        data: {
          status: 'completed',
          callDirection: 'outbound',
          meta: {
            duration: 0,
          },
        },
      }),
    });

    expect(wrapper.text()).toContain('CONVERSATION.VOICE_CALL.OUTGOING_CALL');
    expect(wrapper.text()).toContain('CONVERSATION.VOICE_CALL.NO_ANSWER');
    expect(wrapper.text()).not.toContain('CONVERSATION.VOICE_CALL.CALL_ENDED');
    expect(wrapper.text()).not.toContain('CONVERSATION.VOICE_CALL.MISSED_CALL');
  });

  it('renders newly created outbound call bubbles as outgoing ringing calls', () => {
    const wrapper = buildWrapper({
      messageType: ref(MESSAGE_TYPES.INCOMING),
      contentAttributes: ref({
        data: {
          status: 'created',
          call_direction: 'outbound',
        },
      }),
    });

    expect(wrapper.text()).toContain('CONVERSATION.VOICE_CALL.OUTGOING_CALL');
    expect(wrapper.text()).toContain(
      'CONVERSATION.VOICE_CALL.NOT_ANSWERED_YET'
    );
    expect(wrapper.text()).not.toContain(
      'CONVERSATION.VOICE_CALL.INCOMING_CALL'
    );
  });

  it('normalizes Rails no_answer status before rendering missed call state', () => {
    const wrapper = buildWrapper({
      contentAttributes: ref({
        data: {
          status: 'no_answer',
        },
      }),
    });

    expect(wrapper.text()).toContain('CONVERSATION.VOICE_CALL.MISSED_CALL');
    expect(wrapper.text()).toContain('CONVERSATION.VOICE_CALL.NO_ANSWER');
  });

  it('renders Rails missed status as an inbound missed call state', () => {
    const wrapper = buildWrapper({
      contentAttributes: ref({
        data: {
          status: 'missed',
        },
      }),
    });

    expect(wrapper.text()).toContain('CONVERSATION.VOICE_CALL.MISSED_CALL');
    expect(wrapper.text()).toContain('CONVERSATION.VOICE_CALL.NO_ANSWER');
  });

  it('renders unanswered outbound calls with outgoing heading and no-answer subtext', () => {
    const wrapper = buildWrapper({
      messageType: ref(MESSAGE_TYPES.OUTGOING),
      contentAttributes: ref({
        data: {
          status: 'no_answer',
        },
      }),
    });

    expect(wrapper.text()).toContain('CONVERSATION.VOICE_CALL.OUTGOING_CALL');
    expect(wrapper.text()).toContain('CONVERSATION.VOICE_CALL.NO_ANSWER');
    expect(wrapper.text()).not.toContain('CONVERSATION.VOICE_CALL.MISSED_CALL');
  });

  it('renders busy outbound calls with outgoing heading', () => {
    const wrapper = buildWrapper({
      messageType: ref(MESSAGE_TYPES.OUTGOING),
      contentAttributes: ref({
        data: {
          status: 'busy',
          callDirection: 'outbound',
        },
      }),
    });

    expect(wrapper.text()).toContain('CONVERSATION.VOICE_CALL.OUTGOING_CALL');
    expect(wrapper.text()).toContain('CONVERSATION.VOICE_CALL.NO_ANSWER');
    expect(wrapper.text()).not.toContain(
      'CONVERSATION.VOICE_CALL.INCOMING_CALL'
    );
    expect(wrapper.text()).not.toContain('CONVERSATION.VOICE_CALL.MISSED_CALL');
  });

  it('uses saved call_direction when message type is stale', () => {
    const wrapper = buildWrapper({
      messageType: ref(MESSAGE_TYPES.INCOMING),
      contentAttributes: ref({
        data: {
          status: 'no_answer',
          call_direction: 'outbound',
        },
      }),
    });

    expect(wrapper.text()).toContain('CONVERSATION.VOICE_CALL.OUTGOING_CALL');
    expect(wrapper.text()).not.toContain('CONVERSATION.VOICE_CALL.MISSED_CALL');
  });

  it('does not render recording or transcript block for unanswered calls', () => {
    const wrapper = buildWrapper({
      contentAttributes: ref({
        data: {
          status: 'missed',
          recordingUrl:
            '/api/v1/accounts/1/telephony/calls/call-missed/recording.wav',
          transcript: 'Клиент: привет',
        },
      }),
    });

    expect(
      wrapper.find('[data-testid="voice-call-recording-accordion"]').exists()
    ).toBe(false);
    expect(wrapper.find('[data-testid="voice-call-recording"]').exists()).toBe(
      false
    );
  });

  it('renders the shared audio waveform chip inside a collapsed accordion for completed calls with an authorized recording URL', () => {
    const wrapper = buildWrapper({
      contentAttributes: ref({
        data: {
          status: 'completed',
          recordingUrl:
            '/api/v1/accounts/1/telephony/calls/call-1/recording.wav',
        },
      }),
    });

    const accordion = wrapper.find(
      '[data-testid="voice-call-recording-accordion"]'
    );
    expect(accordion.exists()).toBe(true);
    expect(accordion.attributes('open')).toBeUndefined();

    const recording = accordion.find('[data-testid="voice-call-recording"]');
    expect(recording.exists()).toBe(true);
    expect(recording.attributes('data-url')).toBe(
      '/api/v1/accounts/1/telephony/calls/call-1/recording.wav'
    );
    expect(recording.attributes('data-extension')).toBe('wav');
    expect(recording.attributes('data-show-transcribed-text')).toBe('true');
    // The accordion is already collapsed: no second toggle inside it.
    expect(recording.attributes('data-collapse-transcript')).toBe('false');
  });

  it('renders a plain transcript below the audio player', () => {
    const wrapper = buildWrapper({
      contentAttributes: ref({
        data: {
          status: 'completed',
          recordingUrl:
            '/api/v1/accounts/1/telephony/calls/call-1/recording.wav',
          transcript: 'Клиент: привет\nAgent: здравствуйте',
        },
      }),
    });

    const recording = wrapper.find('[data-testid="voice-call-recording"]');
    expect(recording.attributes('data-show-transcribed-text')).toBe('false');
    expect(wrapper.text()).toContain('Agent: здравствуйте');
    expect(recording.attributes('data-transcribed-text')).toBe(
      'Клиент: привет\nAgent: здравствуйте'
    );
    expect(
      wrapper
        .find('[data-testid="voice-call-recording-accordion"]')
        .attributes('open')
    ).toBeUndefined();
  });

  it('formats transcript items for the shared audio chip when only structured items are available', () => {
    const wrapper = buildWrapper({
      contentAttributes: ref({
        data: {
          status: 'completed',
          recordingUrl:
            '/api/v1/accounts/1/telephony/calls/call-1/recording.wav',
          transcriptItems: [
            { speaker: 'caller', text: 'привет' },
            { speaker: 'ai', text: 'слушаю вас' },
          ],
        },
      }),
    });

    expect(
      wrapper
        .find('[data-testid="voice-call-recording"]')
        .attributes('data-transcribed-text')
    ).toBe('Клиент: привет\nAI-агент: слушаю вас');
  });

  it.each(['', '   '])(
    'hides stored model claims when transcript is blank (%j)',
    text => {
      const wrapper = buildWrapper({
        contentAttributes: ref({
          data: {
            status: 'completed',
            recordingUrl: 'test-recording',
            transcript: text,
            transcriptSummary: 'Unsupported claim',
            transcriptTopics: ['Unsupported topic'],
            recording: {
              transcription: {
                text,
                summary: 'Unsupported claim',
                topics: ['Unsupported topic'],
              },
            },
          },
        }),
      });
      expect(wrapper.text()).not.toContain('Unsupported claim');
      expect(wrapper.text()).not.toContain('Unsupported topic');
    }
  );

  it('hides stored no_answer claims even when some speech was transcribed', () => {
    const wrapper = buildWrapper({
      contentAttributes: ref({
        data: {
          status: 'completed',
          recordingUrl: 'test-recording',
          transcript: 'Actual speech',
          transcriptOutcome: 'no_answer',
          transcriptSummary: 'Unsupported claim',
        },
      }),
    });
    expect(wrapper.text()).not.toContain('Unsupported claim');
  });

  it('renders a role-separated dialogue and a separate summary with topics', () => {
    const wrapper = buildWrapper({
      contentAttributes: ref({
        data: {
          status: 'completed',
          recordingUrl:
            '/api/v1/accounts/1/telephony/calls/call-1/recording.wav',
          transcriptSummary: 'Пациент записался.',
          transcriptTopics: ['запись'],
          transcriptItems: [
            { speaker: 'operator', timestamp: '00:02', text: 'Добрый день' },
            { speaker: 'client', timestamp: '00:07', text: 'Нужна запись' },
          ],
        },
      }),
    });

    expect(
      wrapper.find('[data-testid="voice-call-dialogue"]').text()
    ).toContain('00:02');
    expect(
      wrapper.find('[data-testid="voice-call-dialogue"]').text()
    ).toContain('Нужна запись');
    expect(wrapper.text()).toContain('Пациент записался.');
    expect(wrapper.text()).toContain('запись');
    expect(
      wrapper
        .find('[data-testid="voice-call-recording"]')
        .attributes('data-show-transcribed-text')
    ).toBe('false');
  });

  it('labels unmapped audio channels without assigning employee or client roles', () => {
    const wrapper = buildWrapper({
      contentAttributes: ref({
        data: {
          status: 'completed',
          recordingUrl:
            '/api/v1/accounts/1/telephony/calls/call-1/recording.wav',
          transcriptItems: [
            {
              speaker: 'unknown',
              channel: 0,
              timestamp: '00:01',
              text: 'first channel',
            },
            {
              speaker: 'unknown',
              channel: 1,
              timestamp: '00:02',
              text: 'second channel',
            },
            {
              speaker: 'unknown',
              timestamp: '00:03',
              text: 'unmapped speaker',
            },
          ],
        },
      }),
    });

    const dialogue = wrapper.find('[data-testid="voice-call-dialogue"]').text();
    expect(dialogue).toContain('CONVERSATION.VOICE_CALL.CHANNEL 1');
    expect(dialogue).toContain('CONVERSATION.VOICE_CALL.CHANNEL 2');
    expect(dialogue).toContain('CONVERSATION.VOICE_CALL.UNKNOWN_SPEAKER');
    expect(dialogue).toContain('00:03');
    expect(dialogue).not.toContain('CONVERSATION.VOICE_CALL.OPERATOR');
    expect(dialogue).not.toContain('CONVERSATION.VOICE_CALL.CLIENT');
  });

  it('renders the shared audio waveform chip for cancelled terminal calls with an authorized recording URL', () => {
    const wrapper = buildWrapper({
      contentAttributes: ref({
        data: {
          status: 'cancelled',
          recordingUrl:
            '/api/v1/accounts/1/telephony/calls/call-cancelled/recording.wav',
        },
      }),
    });

    const recording = wrapper.find('[data-testid="voice-call-recording"]');
    expect(recording.exists()).toBe(true);
    expect(recording.attributes('data-url')).toBe(
      '/api/v1/accounts/1/telephony/calls/call-cancelled/recording.wav'
    );
  });

  it('renders the shared audio waveform chip when Rails sends snake_case recording_url', () => {
    const wrapper = buildWrapper({
      contentAttributes: ref({
        data: {
          status: 'completed',
          recording_url:
            '/api/v1/accounts/1/telephony/calls/call-2/recording.mp3',
        },
      }),
    });

    const recording = wrapper.find('[data-testid="voice-call-recording"]');
    expect(recording.exists()).toBe(true);
    expect(recording.attributes('data-url')).toBe(
      '/api/v1/accounts/1/telephony/calls/call-2/recording.mp3'
    );
    expect(recording.attributes('data-extension')).toBe('mp3');
  });

  it('preserves signed native playback query params for internal call recordings', () => {
    const wrapper = buildWrapper({
      contentAttributes: ref({
        data: {
          status: 'completed',
          recordingUrl:
            '/api/v1/accounts/1/telephony/calls/call-3/recording?recording_token=signed-token',
        },
      }),
    });

    const recording = wrapper.find('[data-testid="voice-call-recording"]');
    expect(recording.exists()).toBe(true);
    expect(recording.attributes('data-url')).toBe(
      '/api/v1/accounts/1/telephony/calls/call-3/recording?recording_token=signed-token'
    );
    expect(recording.attributes('data-extension')).toBe('wav');
  });

  it('refreshes stored signed recording proxy URLs on mount with a fresh short-lived token', async () => {
    showTelephonyCallMock.mockResolvedValue({
      recording_url:
        '/api/v1/accounts/1/telephony/calls/call-3/recording?recording_token=fresh-token',
    });
    const wrapper = buildWrapper({
      contentAttributes: ref({
        data: {
          status: 'completed',
          callSid: 'call-3',
          recordingUrl:
            '/api/v1/accounts/1/telephony/calls/call-3/recording?recording_token=expired-token',
        },
      }),
    });

    expect(showTelephonyCallMock).toHaveBeenCalledWith('call-3');
    await flushPromises();

    expect(
      wrapper
        .find('[data-testid="voice-call-recording"]')
        .attributes('data-url')
    ).toBe(
      '/api/v1/accounts/1/telephony/calls/call-3/recording?recording_token=fresh-token'
    );
  });

  it('refreshes forwarded branch recordings using the callRef from the recording URL instead of root callSid', async () => {
    showTelephonyCallMock.mockResolvedValue({
      recording_url:
        '/api/v1/accounts/1/telephony/calls/branch-call-2/recording?recording_token=fresh-branch-token',
    });
    const wrapper = buildWrapper({
      contentAttributes: ref({
        data: {
          status: 'completed',
          callSid: 'root-call-1',
          recordingUrl:
            '/api/v1/accounts/1/telephony/calls/branch-call-2/recording?recording_token=old-branch-token',
        },
      }),
    });

    expect(showTelephonyCallMock).toHaveBeenCalledWith('branch-call-2');
    await flushPromises();

    expect(
      wrapper
        .find('[data-testid="voice-call-recording"]')
        .attributes('data-url')
    ).toBe(
      '/api/v1/accounts/1/telephony/calls/branch-call-2/recording?recording_token=fresh-branch-token'
    );
  });

  it('resolves legacy Sipuni recording URLs through a signed playback URL', async () => {
    showTelephonyCallMock.mockResolvedValue({
      recording_url:
        '/api/v1/accounts/1/telephony/calls/sipuni%3A1782815396.482964/recording?recording_token=signed-token',
    });
    const wrapper = buildWrapper({
      contentAttributes: ref({
        data: {
          status: 'completed',
          provider: 'sipuni',
          callSid: 'sipuni:1782815396.482964',
          recordingUrl:
            'https://sipuni.com/api/crm/record?id=1782815396.482964&hash=signature&user=015856',
        },
      }),
    });

    expect(wrapper.find('[data-testid="voice-call-recording"]').exists()).toBe(
      false
    );
    expect(showTelephonyCallMock).toHaveBeenCalledWith(
      'sipuni:1782815396.482964'
    );

    await flushPromises();

    const recording = wrapper.find('[data-testid="voice-call-recording"]');
    expect(recording.exists()).toBe(true);
    expect(recording.attributes('data-url')).toBe(
      '/api/v1/accounts/1/telephony/calls/sipuni%3A1782815396.482964/recording?recording_token=signed-token'
    );
    expect(recording.attributes('data-extension')).toBe('wav');
  });

  it('prefixes legacy bare Sipuni call ids before resolving the signed playback URL', async () => {
    showTelephonyCallMock.mockResolvedValue({
      recording_url:
        '/api/v1/accounts/1/telephony/calls/sipuni%3A1782815396.482964/recording?recording_token=signed-token',
    });
    const wrapper = buildWrapper({
      contentAttributes: ref({
        data: {
          status: 'completed',
          provider: 'sipuni',
          callId: '1782815396.482964',
          recordingUrl:
            'https://sipuni.com/api/crm/record?id=1782815396.482964&hash=signature&user=015856',
        },
      }),
    });

    expect(showTelephonyCallMock).toHaveBeenCalledWith(
      'sipuni:1782815396.482964'
    );

    await flushPromises();

    expect(
      wrapper
        .find('[data-testid="voice-call-recording"]')
        .attributes('data-url')
    ).toBe(
      '/api/v1/accounts/1/telephony/calls/sipuni%3A1782815396.482964/recording?recording_token=signed-token'
    );
  });

  it('resolves legacy unsigned internal Sipuni playback URLs before rendering audio', async () => {
    showTelephonyCallMock.mockResolvedValue({
      recording_url:
        '/api/v1/accounts/1/telephony/calls/sipuni%3A1782812657.480288/recording?recording_token=signed-token',
    });
    const wrapper = buildWrapper({
      contentAttributes: ref({
        data: {
          status: 'completed',
          provider: 'sipuni',
          recordingUrl:
            '/api/v1/accounts/1/telephony/calls/sipuni%3A1782812657.480288/recording',
        },
      }),
    });

    expect(wrapper.find('[data-testid="voice-call-recording"]').exists()).toBe(
      false
    );
    expect(showTelephonyCallMock).toHaveBeenCalledWith(
      'sipuni:1782812657.480288'
    );

    await flushPromises();

    expect(
      wrapper
        .find('[data-testid="voice-call-recording"]')
        .attributes('data-url')
    ).toBe(
      '/api/v1/accounts/1/telephony/calls/sipuni%3A1782812657.480288/recording?recording_token=signed-token'
    );
  });

  it('routes WhatsApp accept from bubble by conversation display id', async () => {
    acceptWhatsappCallByIdMock.mockResolvedValue({
      success: true,
      call: {
        conversationId: 13743,
        conversationDisplayId: 481,
      },
    });
    const wrapper = buildWrapper({
      contentAttributes: ref({
        data: {
          status: 'ringing',
          callSource: 'whatsapp',
          callId: 42,
          mediaServerEnabled: true,
        },
      }),
    });

    await wrapper.find('button').trigger('click');
    await Promise.resolve();

    expect(acceptWhatsappCallByIdMock).toHaveBeenCalledWith(42);
    expect(routerPushMock).toHaveBeenCalledWith({
      name: 'inbox_conversation',
      params: { conversation_id: 481 },
    });
  });

  it('hides duplicate transcript and tool blocks when native timeline messages are enabled', () => {
    const wrapper = buildWrapper({
      contentAttributes: ref({
        data: {
          status: 'completed',
          recordingUrl:
            '/api/v1/accounts/1/telephony/calls/call-1/recording.wav',
          transcript: 'Клиент: привет',
          transcriptItems: [{ speaker: 'caller', text: 'привет' }],
          tools: [{ name: 'faq_lookup', status: 'completed' }],
          aiVoice: {
            enabled: true,
            timelineMessagesEnabled: true,
          },
        },
      }),
    });

    expect(wrapper.text()).not.toContain('Клиент: привет');
    expect(wrapper.text()).not.toContain('faq_lookup');
    expect(
      wrapper
        .find('[data-testid="voice-call-recording"]')
        .attributes('data-transcribed-text')
    ).toBe('');
  });

  it('renders only tool events scoped to the current call bubble', () => {
    const wrapper = buildWrapper({
      contentAttributes: ref({
        data: {
          status: 'completed',
          callSid: 'call-current',
          aiVoice: { enabled: true, timelineMessagesEnabled: false },
          tools: [
            {
              name: 'faq_lookup',
              status: 'completed',
              callRef: 'call-current',
              input: { query: 'цена', accessToken: 'secret' },
              output: { answer: '1000 тг' },
            },
            {
              name: 'lookup_customer',
              status: 'completed',
              callRef: 'call-other',
            },
          ],
        },
      }),
    });

    expect(wrapper.text()).toContain('faq_lookup');
    expect(wrapper.text()).toContain('Query: цена');
    expect(wrapper.text()).toContain('Access Token: [REDACTED]');
    expect(wrapper.text()).toContain('Answer: 1000 тг');
    expect(wrapper.findAll('[data-voice-tool-trace-panel]')).toHaveLength(2);
    expect(wrapper.text()).not.toContain('lookup_customer');
  });

  it('renders call quality score badge, checklist statuses, and red-flag alert inside the recording accordion', () => {
    const wrapper = buildWrapper({
      contentAttributes: ref({
        data: {
          status: 'completed',
          recordingUrl:
            '/api/v1/accounts/1/telephony/calls/call-1/recording.wav',
          transcript: 'Сотрудник: Здравствуйте\nКлиент: Хочу записаться',
          callQuality: {
            scorePct: 35,
            redFlag: true,
            passedCount: 2,
            applicableCount: 3,
            items: [
              { key: 'greeting_and_clinic', choice: 'yes' },
              { key: 'price_clarity', choice: 'no' },
              { key: 'objection_handling', choice: 'not_applicable' },
              { key: 'critical_red_flag', choice: 'violation' },
            ],
          },
        },
      }),
    });

    expect(
      wrapper.find('[data-testid="voice-call-quality-badge"]').text()
    ).toContain('35%');
    expect(
      wrapper.find('[data-testid="voice-call-quality-red-flag"]').exists()
    ).toBe(true);
    expect(
      wrapper.findAll('[data-testid="voice-call-quality-item"]')
    ).toHaveLength(3);
  });

  it('hides call quality badge and details when transcript is blank', () => {
    const wrapper = buildWrapper({
      contentAttributes: ref({
        data: {
          status: 'completed',
          recordingUrl:
            '/api/v1/accounts/1/telephony/calls/call-1/recording.wav',
          transcript: '   ',
          callQuality: {
            scorePct: 92,
            redFlag: false,
            items: [{ key: 'greeting_and_clinic', choice: 'yes' }],
          },
        },
      }),
    });

    expect(
      wrapper.find('[data-testid="voice-call-quality-badge"]').exists()
    ).toBe(false);
    expect(
      wrapper.find('[data-testid="voice-call-quality-details"]').exists()
    ).toBe(false);
  });

  describe('raw JSON transcript guard', () => {
    it('recovers clean dialogue turns from legacy fenced JSON without exposing raw JSON or fences', () => {
      const fencedJson = [
        '```json',
        JSON.stringify({
          summary: 'Пациент записался на УЗИ.',
          outcome: 'booked',
          topics: ['УЗИ'],
          transcript_items: [
            { speaker: 'operator', start_sec: 2, text: 'Добрый день, клиника' },
            { speaker: 'client', start_sec: 6, text: 'Хочу записаться на УЗИ' },
          ],
        }),
        '```',
      ].join('\n');

      const wrapper = buildWrapper({
        contentAttributes: ref({
          data: {
            status: 'completed',
            recordingUrl:
              '/api/v1/accounts/1/telephony/calls/call-1/recording.wav',
            transcript: fencedJson,
          },
        }),
      });

      const dialogue = wrapper.find('[data-testid="voice-call-dialogue"]');
      expect(dialogue.exists()).toBe(true);
      expect(dialogue.text()).toContain('Добрый день, клиника');
      expect(dialogue.text()).toContain('Хочу записаться на УЗИ');
      expect(wrapper.text()).toContain('Пациент записался на УЗИ.');
      expect(wrapper.text()).not.toContain('```');
      expect(wrapper.text()).not.toContain('transcript_items');
      expect(
        wrapper
          .find('[data-testid="voice-call-recording"]')
          .attributes('data-transcribed-text')
      ).not.toContain('```');
    });

    it('renders localized fallback notice and hides raw JSON when stored transcript is unrecoverable JSON', () => {
      const brokenFencedJson =
        '```json\n{"segments":[{"id":0,"speaker":"op","text":"broken';

      const wrapper = buildWrapper({
        contentAttributes: ref({
          data: {
            status: 'completed',
            recordingUrl:
              '/api/v1/accounts/1/telephony/calls/call-1/recording.wav',
            transcript: brokenFencedJson,
            transcriptSummary: '{"raw":"summary"}',
          },
        }),
      });

      const fallback = wrapper.find(
        '[data-testid="voice-call-transcript-fallback"]'
      );
      expect(fallback.exists()).toBe(true);
      expect(fallback.text()).toBe(
        'CONVERSATION.VOICE_CALL.TRANSCRIPT_UNAVAILABLE'
      );
      expect(wrapper.text()).not.toContain('```');
      expect(wrapper.text()).not.toContain('segments');
      expect(
        wrapper
          .find('[data-testid="voice-call-recording"]')
          .attributes('data-transcribed-text')
      ).toBe('');
    });
  });

  it('passes inset footer padding to BaseBubble so reactions never sit flush against edges', () => {
    const wrapper = buildWrapper();

    expect(wrapper.attributes('footer-class')).toBe('mt-0 px-3 pb-2.5');
  });
});

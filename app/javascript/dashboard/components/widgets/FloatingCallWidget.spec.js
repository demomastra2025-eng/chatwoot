import { flushPromises, mount } from '@vue/test-utils';
import { reactive as makeReactive, ref as makeRef } from 'vue';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

const microphoneState = vi.hoisted(() => ({
  available: null,
  muted: null,
  toggle: vi.fn(),
}));

const mockSession = vi.hoisted(() => ({
  activeCall: null,
  incomingCalls: [],
  hasActiveCall: false,
  isJoining: false,
  canHandleCallInBrowser: vi.fn(call => call?.browserJoinSupported !== false),
  isIncomingCallActionableInBrowser: vi.fn(
    call => call?.callDirection === 'inbound'
  ),
  joinCall: vi.fn(),
  endCall: vi.fn(),
  rejectIncomingCall: vi.fn(),
  dismissCall: vi.fn(),
  formattedCallDuration: '00:00',
}));

const storeGetters = vi.hoisted(() => ({
  getConversationById: vi.fn(),
  getInbox: vi.fn(),
  getAgentById: vi.fn(),
  getContactNotes: vi.fn(),
  getSelectedChat: null,
  getCurrentUser: null,
  labels: [],
}));

const storeDispatch = vi.hoisted(() => vi.fn());

const routerMock = vi.hoisted(() => ({
  currentRoute: null,
  push: vi.fn(),
}));

const ringtoneState = vi.hoisted(() => ({
  sourceId: null,
  isActive: null,
}));

const attentionState = vi.hoisted(() => ({
  sourceId: null,
  calls: null,
}));

const whatsappCallsState = vi.hoisted(() => ({
  hasActiveCall: false,
  isAccepting: false,
}));

const t = (key, params = {}) => {
  const translations = {
    'CONVERSATION.VOICE_WIDGET.INCOMING_CALL': 'Incoming call',
    'CONVERSATION.VOICE_WIDGET.OUTGOING_CONNECTING_OPERATOR':
      'Connecting the operator',
    'CONVERSATION.VOICE_WIDGET.OUTGOING_CALLING_CUSTOMER':
      'Calling the customer',
    'CONVERSATION.VOICE_WIDGET.OUTGOING_CLIENT_RINGING': 'Customer is ringing',
    'CONVERSATION.VOICE_WIDGET.INBOUND_DIRECTION': 'Inbound',
    'CONVERSATION.VOICE_WIDGET.OUTBOUND_DIRECTION': 'Outbound',
    'CONVERSATION.VOICE_WIDGET.ROUTE_SEPARATOR': '→',
    'CONVERSATION.VOICE_WIDGET.OPERATOR_EXTENSION': `ext. ${params.extension}`,
    'CONVERSATION.VOICE_WIDGET.OPERATOR_LABEL': `Manager: ${params.name}`,
    'CONVERSATION.VOICE_WIDGET.OPERATOR_WITH_EXTENSION': `${params.name} (${params.extension})`,
    'CONVERSATION.VOICE_WIDGET.CALL_ROUTE': `${params.from} → ${params.to}`,
    'CONVERSATION.VOICE_WIDGET.CALL_DIRECTION_ROUTE': `${params.direction} · ${params.route}`,
    'CONVERSATION.VOICE_WIDGET.HANDLED_OUTSIDE_BROWSER':
      'Handled outside the browser',
    'CONVERSATION.VOICE_WIDGET.HANDLED_BY_AI_AGENT': 'Handled by AI agent',
    'CONVERSATION.VOICE_WIDGET.HANDLED_BY': `Handled by: ${params.name}`,
    'CONVERSATION.VOICE_WIDGET.HANDLED_BY_UNKNOWN':
      'Handled by another operator',
    'CONVERSATION.VOICE_WIDGET.CALL_IN_PROGRESS': 'Call in progress',
    'CONVERSATION.VOICE_WIDGET.BROWSER_CALLING_UNAVAILABLE':
      'Browser calling unavailable',
    'CONVERSATION.VOICE_WIDGET.UNKNOWN_CALLER': 'Unknown caller',
    'CONVERSATION.VOICE_WIDGET.DEFAULT_INBOX_NAME': 'Customer support',
    'CONVERSATION.VOICE_WIDGET.REJECT_CALL': 'Reject',
    'CONVERSATION.VOICE_WIDGET.CALL': 'Call',
    'CONVERSATION.VOICE_WIDGET.OPEN_CHAT': 'Chat',
    'CONVERSATION.VOICE_WIDGET.CLOSE': 'Close',
    'CONVERSATION.VOICE_WIDGET.END_CALL': 'End call',
  };

  return translations[key] || key;
};

vi.mock('vue-i18n', () => ({
  useI18n: () => ({ t }),
}));

vi.mock('vue-router', async () => {
  const { ref } = await vi.importActual('vue');
  routerMock.currentRoute = ref({
    params: { accountId: 1 },
    query: {},
    name: 'conversation',
  });
  return {
    useRouter: () => routerMock,
  };
});

vi.mock('vuex', () => ({
  useStore: () => ({
    dispatch: storeDispatch,
    getters: {
      getConversationById: storeGetters.getConversationById,
      'inboxes/getInbox': storeGetters.getInbox,
      'agents/getAgentById': storeGetters.getAgentById,
      'contactNotes/getAllNotesByContact': storeGetters.getContactNotes,
      getSelectedChat: storeGetters.getSelectedChat,
      getCurrentUser: storeGetters.getCurrentUser,
      get 'labels/getLabels'() {
        return storeGetters.labels;
      },
    },
  }),
}));

vi.mock('dashboard/composables', () => ({
  useAlert: vi.fn(),
}));

vi.mock('dashboard/stores/whatsappCalls', () => ({
  useWhatsappCallsStore: () => whatsappCallsState,
}));

vi.mock('dashboard/helper/AudioAlerts/WindowVisibilityHelper', () => ({
  default: { isWindowVisible: () => false },
}));

vi.mock('dashboard/helper/voiceCallStage', () => ({
  OUTBOUND_CALL_STAGE_LABEL_KEYS: {
    CONNECTING_OPERATOR: 'connecting_operator',
    CALLING_CUSTOMER: 'calling_customer',
    CUSTOMER_RINGING: 'customer_ringing',
    IN_PROGRESS: 'in_progress',
  },
  getOutboundCallStageLabelKey: () => 'in_progress',
  outboundCallStageShowsDuration: () => true,
}));

vi.mock('dashboard/composables/useCallSession', async () => {
  const { computed } = await vi.importActual('vue');
  return {
    useCallSession: () => ({
      activeCall: computed(() => mockSession.activeCall),
      incomingCalls: computed(() => mockSession.incomingCalls),
      hasActiveCall: computed(() => mockSession.hasActiveCall),
      isJoining: computed(() => mockSession.isJoining),
      canHandleCallInBrowser: mockSession.canHandleCallInBrowser,
      isIncomingCallActionableInBrowser:
        mockSession.isIncomingCallActionableInBrowser,
      joinCall: mockSession.joinCall,
      endCall: mockSession.endCall,
      rejectIncomingCall: mockSession.rejectIncomingCall,
      dismissCall: mockSession.dismissCall,
      formattedCallDuration: computed(() => mockSession.formattedCallDuration),
    }),
  };
});

vi.mock('dashboard/composables/useIncomingCallRingtone', () => ({
  useIncomingCallRingtone: (sourceId, isActive) => {
    ringtoneState.sourceId = sourceId;
    ringtoneState.isActive = isActive;
  },
}));
vi.mock('dashboard/composables/useIncomingCallAttention', () => ({
  useIncomingCallAttention: (sourceId, calls) => {
    attentionState.sourceId = sourceId;
    attentionState.calls = calls;
  },
}));
vi.mock('dashboard/composables/useSipMicrophone', () => ({
  useSipMicrophone: () => ({
    microphoneAvailable: microphoneState.available,
    microphoneMuted: microphoneState.muted,
    toggleMicrophone: microphoneState.toggle,
  }),
}));

import { useAlert } from 'dashboard/composables';
import FloatingCallWidget from './FloatingCallWidget.vue';

const mountComponent = (props = {}) =>
  mount(FloatingCallWidget, {
    props,
    global: {
      mocks: { $t: t },
      stubs: {
        Avatar: { template: '<div class="avatar" />' },
      },
    },
  });

describe('FloatingCallWidget', () => {
  it('reads transfer targets from the server payload envelope', async () => {
    const originalAxios = window.axios;
    const targets = [
      { user_id: 2, name: 'Synthetic operator', internal_extension: '602' },
    ];
    window.axios = {
      get: vi.fn().mockResolvedValue({
        data: { payload: { capacity: null, transfer_targets: targets } },
      }),
    };
    const wrapper = mountComponent();
    try {
      await wrapper.vm.$.setupState.loadTransferTargets({ inboxId: 43 });
      expect(wrapper.vm.$.setupState.transferTargets).toEqual(targets);
      expect(wrapper.vm.$.setupState.transferExtension).toBe('602');
    } finally {
      wrapper.unmount();
      window.axios = originalAxios;
    }
  });

  beforeEach(() => {
    microphoneState.available = makeRef(false);
    microphoneState.muted = makeRef(false);
    microphoneState.toggle.mockReset();
    mockSession.activeCall = null;
    mockSession.incomingCalls = [];
    mockSession.hasActiveCall = false;
    mockSession.isJoining = false;
    whatsappCallsState.hasActiveCall = false;
    whatsappCallsState.isAccepting = false;
    mockSession.canHandleCallInBrowser.mockImplementation(
      call => call?.browserJoinSupported !== false
    );
    mockSession.isIncomingCallActionableInBrowser.mockImplementation(
      call => call?.callDirection === 'inbound'
    );
    storeGetters.labels = [];
    mockSession.joinCall.mockReset();
    mockSession.endCall.mockReset();
    mockSession.rejectIncomingCall.mockReset();
    mockSession.dismissCall.mockReset();
    routerMock.currentRoute.value = {
      params: { accountId: 1 },
      query: {},
      name: 'conversation',
    };
    routerMock.push.mockReset();
    storeGetters.getConversationById.mockReset();
    storeGetters.getInbox.mockReset();
    storeGetters.getAgentById.mockReset();
    storeGetters.getContactNotes.mockReset().mockReturnValue([]);
    storeDispatch.mockReset().mockResolvedValue(undefined);
    useAlert.mockReset();
    storeGetters.getSelectedChat = null;
    storeGetters.getCurrentUser = null;
    ringtoneState.sourceId = null;
    ringtoneState.isActive = null;
    attentionState.sourceId = null;
    attentionState.calls = null;
  });

  afterEach(() => {
    vi.useRealTimers();
  });

  it('rings for a visible pending inbound voice call', () => {
    mockSession.incomingCalls = [
      {
        callSid: 'sipuni:incoming-ringtone',
        callDirection: 'inbound',
        status: 'ringing',
      },
    ];

    const wrapper = mountComponent();

    expect(ringtoneState.sourceId).toBe('voice');
    expect(ringtoneState.isActive.value).toBe(true);
    wrapper.unmount();
  });

  it('keeps an inbound SIP call visible but silent while WhatsApp is active', () => {
    whatsappCallsState.hasActiveCall = true;
    mockSession.incomingCalls = [
      {
        callSid: 'sipuni:incoming-while-whatsapp-active',
        callDirection: 'inbound',
        status: 'ringing',
      },
    ];

    const wrapper = mountComponent();

    expect(wrapper.find('[aria-label="Call"]').exists()).toBe(true);
    expect(ringtoneState.isActive.value).toBe(false);
    wrapper.unmount();
  });

  it('shows one logical inbound call and selects the local Janus branch', async () => {
    mockSession.incomingCalls = [
      {
        callSid: 'sipuni:branch-202',
        provider: 'sipuni',
        inboxId: 194,
        sipProfileId: 72,
        janusSessionKey: 'sip_profile:72',
        janusCallRef: 'branch-202',
        logicalCallKey: 'janus-inbound:shared',
        callDirection: 'inbound',
        status: 'ringing',
      },
      {
        callSid: 'sipuni:branch-207',
        provider: 'sipuni',
        inboxId: 194,
        sipProfileId: 78,
        janusSessionKey: 'sip_profile:78',
        janusCallRef: 'branch-207',
        logicalCallKey: 'janus-inbound:shared',
        callDirection: 'inbound',
        status: 'ringing',
      },
    ];
    mockSession.isIncomingCallActionableInBrowser.mockImplementation(
      call => call?.sipProfileId === 78
    );
    storeGetters.getConversationById.mockReturnValue({ inbox_id: 194 });
    storeGetters.getInbox.mockReturnValue({
      id: 194,
      name: 'Sipuni',
      provider: 'sipuni',
    });
    mockSession.joinCall.mockResolvedValue({ joined: true });

    const wrapper = mountComponent();

    expect(wrapper.findAll('[aria-label="Call"]')).toHaveLength(1);
    expect(ringtoneState.isActive.value).toBe(true);
    await wrapper.get('[aria-label="Call"]').trigger('click');

    expect(mockSession.joinCall).toHaveBeenCalledWith(
      expect.objectContaining({
        callSid: 'sipuni:branch-207',
        sipProfileId: 78,
        janusCallRef: 'branch-207',
        janusSessionKey: 'sip_profile:78',
      })
    );
    wrapper.unmount();
  });

  it('exposes the active-call microphone even when the phone panel is hidden', async () => {
    mockSession.activeCall = {
      callSid: 'sipuni:connected-1',
      provider: 'sipuni',
      inboxId: 194,
      sipProfileId: 72,
      janusSessionKey: 'sip_profile:72',
      isActive: true,
      status: 'in_progress',
    };
    mockSession.hasActiveCall = true;
    storeGetters.getInbox.mockReturnValue({
      id: 194,
      name: 'Sipuni',
      provider: 'sipuni',
    });
    const wrapper = mountComponent();

    const microphone = wrapper.get('[data-testid="floating-call-microphone"]');
    expect(microphone.attributes('disabled')).toBeDefined();
    microphone.element.click();
    expect(microphoneState.toggle).not.toHaveBeenCalled();

    microphoneState.available.value = true;
    await wrapper.vm.$nextTick();
    expect(microphone.attributes('disabled')).toBeUndefined();
    expect(microphone.attributes('aria-pressed')).toBe('false');
    expect(microphone.classes()).toContain('bg-n-alpha-2');
    expect(microphone.classes()).not.toContain('bg-n-ruby-9');
    expect(microphone.attributes('aria-label')).toBe(
      'PHONE_WIDGET.MUTE_MICROPHONE'
    );
    expect(wrapper.find('[data-testid="call-microphone-off"]').exists()).toBe(
      false
    );
    await microphone.trigger('click');
    expect(microphoneState.toggle).toHaveBeenCalledOnce();
    microphoneState.muted.value = true;
    await wrapper.vm.$nextTick();
    expect(microphone.find('.i-lucide-mic-off').exists()).toBe(true);
    expect(microphone.attributes('aria-pressed')).toBe('true');
    // Muted is a filled red button with its own label, not just another icon,
    // and the card says so in words.
    expect(microphone.classes()).toEqual(
      expect.arrayContaining(['bg-n-ruby-9', 'text-white'])
    );
    expect(microphone.classes()).not.toContain('bg-n-alpha-2');
    expect(microphone.attributes('aria-label')).toBe(
      'PHONE_WIDGET.MICROPHONE_MUTED'
    );
    expect(microphone.attributes('title')).toBe(
      'PHONE_WIDGET.MICROPHONE_MUTED'
    );
    expect(wrapper.get('[data-testid="call-microphone-off"]').text()).toBe(
      'PHONE_WIDGET.MICROPHONE_OFF'
    );

    microphoneState.muted.value = false;
    await wrapper.vm.$nextTick();
    expect(microphone.attributes('aria-pressed')).toBe('false');
    expect(microphone.classes()).not.toContain('bg-n-ruby-9');
    expect(wrapper.find('[data-testid="call-microphone-off"]').exists()).toBe(
      false
    );
    wrapper.unmount();
  });

  it('keeps one active card when a sibling ringing branch is still present', () => {
    mockSession.activeCall = {
      callSid: 'sipuni:branch-202',
      provider: 'sipuni',
      inboxId: 194,
      logicalCallKey: 'janus-inbound:active-shared',
      callDirection: 'inbound',
      status: 'in_progress',
      isActive: true,
      browserJoinSupported: true,
    };
    mockSession.hasActiveCall = true;
    mockSession.incomingCalls = [
      {
        callSid: 'sipuni:branch-207',
        provider: 'sipuni',
        inboxId: 194,
        logicalCallKey: 'janus-inbound:active-shared',
        callDirection: 'inbound',
        status: 'ringing',
      },
    ];
    storeGetters.getConversationById.mockReturnValue({ inbox_id: 194 });
    storeGetters.getInbox.mockReturnValue({
      id: 194,
      name: 'Sipuni',
      provider: 'sipuni',
    });

    const wrapper = mountComponent();

    expect(wrapper.findAll('[aria-label="End call"]')).toHaveLength(1);
    expect(wrapper.find('[aria-label="Call"]').exists()).toBe(false);
    expect(wrapper.text()).toContain('Call in progress');
    wrapper.unmount();
  });

  it('keeps an informational inbound card silent and without call controls', () => {
    mockSession.incomingCalls = [
      {
        callSid: 'sipuni:remote-branch',
        provider: 'sipuni',
        inboxId: 194,
        logicalCallKey: 'janus-inbound:remote',
        callDirection: 'inbound',
        status: 'ringing',
      },
    ];
    mockSession.isIncomingCallActionableInBrowser.mockReturnValue(false);

    const wrapper = mountComponent();

    expect(ringtoneState.isActive.value).toBe(false);
    expect(wrapper.find('[aria-label="Call"]').exists()).toBe(false);
    expect(wrapper.find('[aria-label="Reject"]').exists()).toBe(false);
    expect(wrapper.find('[aria-label="Chat"]').exists()).toBe(true);
    wrapper.unmount();
  });

  it('does not ring for outbound or remotely handled voice calls', () => {
    mockSession.incomingCalls = [
      {
        callSid: 'sipuni:outbound-ringtone',
        callDirection: 'outbound',
        status: 'ringing',
      },
      {
        callSid: 'sipuni:handled-ringtone',
        callDirection: 'inbound',
        status: 'in_progress',
      },
    ];

    const wrapper = mountComponent();

    expect(ringtoneState.isActive.value).toBe(false);
    wrapper.unmount();
  });

  describe('signals for a ringing call (notification, blinking tab)', () => {
    const ringingCall = (overrides = {}) => ({
      callSid: 'sipuni:attention-1',
      conversationId: 31,
      inboxId: 7,
      provider: 'sipuni',
      callDirection: 'inbound',
      status: 'ringing',
      fromNumber: '+77070001003',
      toNumber: '+77070001001',
      ...overrides,
    });

    beforeEach(() => {
      storeGetters.getConversationById.mockReturnValue({
        inbox_id: 7,
        meta: { sender: { name: 'Айгерим' } },
      });
      storeGetters.getInbox.mockReturnValue({
        id: 7,
        name: 'Sipuni',
        provider: 'sipuni',
      });
    });

    it('reports the ringing call with the contact name and the line', () => {
      mockSession.incomingCalls = [ringingCall()];

      const wrapper = mountComponent();

      expect(attentionState.sourceId).toBe('voice');
      expect(attentionState.calls.value).toEqual([
        { key: 'sipuni:attention-1', body: 'Айгерим · Sipuni' },
      ]);
      wrapper.unmount();
    });

    it('reports the number when the contact has no name', () => {
      storeGetters.getConversationById.mockReturnValue({
        inbox_id: 7,
        meta: { sender: { name: '+77070001003' } },
      });
      mockSession.incomingCalls = [ringingCall()];

      const wrapper = mountComponent();

      expect(attentionState.calls.value[0].body).toBe('+77070001003 · Sipuni');
      wrapper.unmount();
    });

    it('leaves the line out when the card does not know the inbox', () => {
      storeGetters.getInbox.mockReturnValue(undefined);
      mockSession.incomingCalls = [ringingCall()];

      const wrapper = mountComponent();

      expect(attentionState.calls.value[0].body).toBe('Айгерим');
      wrapper.unmount();
    });

    it('reports every ringing call', () => {
      mockSession.incomingCalls = [
        ringingCall(),
        ringingCall({ callSid: 'sipuni:attention-2' }),
      ];

      const wrapper = mountComponent();

      expect(attentionState.calls.value.map(call => call.key)).toEqual([
        'sipuni:attention-1',
        'sipuni:attention-2',
      ]);
      wrapper.unmount();
    });

    it('reports the ringing call inside the phone as well', () => {
      mockSession.incomingCalls = [ringingCall()];

      const wrapper = mountComponent({ embedded: true });

      expect(attentionState.calls.value).toHaveLength(1);
      wrapper.unmount();
    });

    it.each([
      [
        'an informational card',
        () =>
          mockSession.isIncomingCallActionableInBrowser.mockReturnValue(false),
        ringingCall(),
      ],
      [
        'an outbound call',
        () => {},
        ringingCall({ callDirection: 'outbound' }),
      ],
      [
        'a call that is already in progress',
        () => {},
        ringingCall({ status: 'in_progress' }),
      ],
      [
        'a call the AI voice agent handles',
        () => {},
        ringingCall({ aiVoice: true }),
      ],
      [
        'a call a colleague took',
        () => {},
        ringingCall({
          browserJoinSupported: false,
          browserJoinUnsupportedReason: 'CALL_ALREADY_CLAIMED',
        }),
      ],
    ])('does not report %s', (_, arrange, call) => {
      arrange();
      mockSession.incomingCalls = [call];

      const wrapper = mountComponent();

      expect(attentionState.calls.value).toEqual([]);
      wrapper.unmount();
    });

    it('does not report a ringing call of a hidden phone', () => {
      mockSession.incomingCalls = [ringingCall()];

      const wrapper = mountComponent({ embedded: true, silent: true });

      expect(attentionState.calls.value).toEqual([]);
      wrapper.unmount();
    });

    it('does not report a call while this browser joins it', () => {
      mockSession.isJoining = true;
      mockSession.incomingCalls = [ringingCall()];

      const wrapper = mountComponent();

      expect(attentionState.calls.value).toEqual([]);
      wrapper.unmount();
    });

    it('stops reporting a call whose card the employee closed', async () => {
      mockSession.incomingCalls = [ringingCall()];
      const wrapper = mountComponent();
      expect(attentionState.calls.value).toHaveLength(1);

      await wrapper.get('[aria-label="Close"]').trigger('click');
      await flushPromises();

      expect(attentionState.calls.value).toEqual([]);
      wrapper.unmount();
    });
  });

  it('does not auto-join an outbound call card', async () => {
    mockSession.incomingCalls = [
      {
        callSid: 'sipuni:outbound-direct-start',
        callDirection: 'outbound',
        status: 'created',
        browserJoined: false,
      },
    ];

    const wrapper = mountComponent();
    await flushPromises();

    expect(mockSession.joinCall).not.toHaveBeenCalled();
    wrapper.unmount();
  });

  it('shows outside-browser operator, direction, route, and close action', async () => {
    mockSession.incomingCalls = [
      {
        callSid: 'call-claimed-1',
        conversationId: 42,
        inboxId: 7,
        provider: 'sipuni',
        callDirection: 'inbound',
        browserJoinSupported: false,
        fromNumber: 'client-party',
        toNumber: 'support-line',
        operatorClaim: { user_id: 9, user_name: 'Ayan' },
      },
    ];
    storeGetters.getConversationById.mockReturnValue({
      inbox_id: 7,
      meta: { sender: { name: 'Client' } },
    });
    storeGetters.getInbox.mockReturnValue({
      id: 7,
      name: 'Sales',
      provider: 'sipuni',
    });

    const wrapper = mountComponent();

    expect(ringtoneState.isActive.value).toBe(false);
    expect(wrapper.text()).toContain('Handled outside the browser');
    expect(wrapper.text()).toContain('client-party→support-line');
    expect(wrapper.text()).toContain('Ayan');
    expect(wrapper.text()).not.toContain('Manager: Ayan');
    expect(wrapper.find('[aria-label="Reject"]').exists()).toBe(true);
    expect(wrapper.find('[aria-label="Chat"]').exists()).toBe(true);

    await wrapper.get('[aria-label="Close"]').trigger('click');

    expect(mockSession.dismissCall).not.toHaveBeenCalled();
    expect(wrapper.text()).not.toContain('Handled outside the browser');
  });

  it('shows elapsed ringing time for a pending outbound call', async () => {
    vi.useFakeTimers();
    vi.setSystemTime(new Date('2026-07-03T06:00:00Z'));
    mockSession.incomingCalls = [
      {
        callSid: 'asterisk_analog:local:ringing-outbound',
        conversationId: 724,
        inboxId: 4771,
        provider: 'asterisk_analog',
        callDirection: 'outbound',
        browserJoined: true,
        fromNumber: '+77172705175',
        toNumber: '+77066318623',
      },
    ];
    storeGetters.getConversationById.mockReturnValue({
      inbox_id: 4771,
      meta: { sender: { name: 'Client' } },
    });
    storeGetters.getInbox.mockReturnValue({
      id: 4771,
      name: 'Asterisk',
      provider: 'asterisk_analog',
    });

    const wrapper = mountComponent();

    expect(wrapper.text()).toContain('00:00');

    await vi.advanceTimersByTimeAsync(3000);

    expect(wrapper.text()).toContain('00:03');
    wrapper.unmount();
  });

  it('shows elapsed ringing time for a pending inbound call', async () => {
    vi.useFakeTimers();
    vi.setSystemTime(new Date('2026-07-03T06:00:00Z'));
    mockSession.incomingCalls = [
      {
        callSid: 'asterisk_analog:janus:incoming-ringing',
        conversationId: 724,
        inboxId: 4771,
        provider: 'asterisk_analog',
        callDirection: 'inbound',
        fromNumber: '+77066318623',
        toNumber: '+77172705175',
      },
    ];
    storeGetters.getConversationById.mockReturnValue({
      inbox_id: 4771,
      meta: { sender: { name: 'Client' } },
    });
    storeGetters.getInbox.mockReturnValue({
      id: 4771,
      name: 'Asterisk',
      provider: 'asterisk_analog',
    });

    const wrapper = mountComponent();

    await vi.advanceTimersByTimeAsync(5000);

    expect(wrapper.text()).toContain('00:05');
    wrapper.unmount();
  });

  describe("calls that are not the employee's own", () => {
    const foreignCalls = {
      'a call another operator took': {
        callSid: 'sipuni:handled-by-other',
        status: 'in_progress',
        browserJoinSupported: false,
        browserJoinUnsupportedReason: 'CALL_ALREADY_CLAIMED',
        operatorClaim: {
          user_id: 99,
          user_name: 'Ayan',
          internal_extension: '202',
        },
      },
      'a call another operator is talking on, whatever its reason says': {
        callSid: 'sipuni:handled-by-other-2',
        status: 'in_progress',
        browserJoinSupported: false,
        operatorClaim: { user_id: 99, user_name: 'Ayan' },
      },
      'an in-progress call nobody here claimed': {
        callSid: 'sipuni:handled-without-claim',
        status: 'in_progress',
        browserJoinSupported: false,
        browserJoinUnsupportedReason: 'CALL_IN_PROGRESS',
        operatorCandidates: [{ user_id: 179, name: 'Candidate' }],
      },
      'a call the AI agent handles': {
        callSid: 'sipuni:janus-server:49:ai-call',
        status: 'in_progress',
        browserJoinSupported: false,
        browserJoinUnsupportedReason: 'AI_AGENT_HANDLING',
        serverManagedVoiceCall: true,
      },
    };

    beforeEach(() => {
      storeGetters.getCurrentUser = { id: 1 };
      // No SIP INVITE is waiting in this browser for a call of someone else.
      mockSession.isIncomingCallActionableInBrowser.mockImplementation(
        () => false
      );
      storeGetters.getConversationById.mockReturnValue({
        inbox_id: 4769,
        meta: { sender: { name: 'Client' } },
      });
      storeGetters.getInbox.mockReturnValue({
        id: 4769,
        name: 'Sipuni',
        provider: 'sipuni',
      });
    });

    Object.entries(foreignCalls).forEach(([description, call]) => {
      it(`renders nothing for ${description}`, () => {
        mockSession.incomingCalls = [
          {
            conversationId: 724,
            inboxId: 4769,
            provider: 'sipuni',
            callDirection: 'inbound',
            fromNumber: '+77070001002',
            toNumber: '+77070001001',
            ...call,
          },
        ];

        const wrapper = mountComponent();

        expect(wrapper.find('[data-testid="floating-calls"]').exists()).toBe(
          false
        );
        expect(wrapper.text()).toBe('');
        expect(ringtoneState.isActive.value).toBe(false);
        wrapper.unmount();
      });
    });

    it('offers no control to end, decline or close a call of someone else', () => {
      mockSession.incomingCalls = Object.values(foreignCalls).map(call => ({
        conversationId: 724,
        inboxId: 4769,
        provider: 'sipuni',
        callDirection: 'inbound',
        ...call,
      }));
      mockSession.incomingCalls.push({
        callSid: 'sipuni:outbound-by-colleague',
        conversationId: 725,
        inboxId: 4769,
        provider: 'sipuni',
        callDirection: 'outbound',
        status: 'in_progress',
        browserJoinUnsupportedReason: 'CALL_IN_PROGRESS',
        operatorCandidates: [{ user_id: 99 }],
      });

      const wrapper = mountComponent();

      ['Reject', 'End call', 'Call', 'Close', 'Cancel call'].forEach(label => {
        expect(wrapper.find(`[aria-label="${label}"]`).exists()).toBe(false);
      });
      expect(mockSession.rejectIncomingCall).not.toHaveBeenCalled();
      expect(mockSession.endCall).not.toHaveBeenCalled();
      wrapper.unmount();
    });

    it('keeps the card of a call this browser holds a live INVITE for', () => {
      mockSession.isIncomingCallActionableInBrowser.mockImplementation(
        () => true
      );
      mockSession.incomingCalls = [
        {
          callSid: 'sipuni:mine-but-unclear',
          conversationId: 724,
          inboxId: 4769,
          provider: 'sipuni',
          callDirection: 'inbound',
          status: 'ringing',
          browserJoinUnsupportedReason: 'CALL_IN_PROGRESS',
        },
      ];

      const wrapper = mountComponent();

      expect(wrapper.find('[aria-label="Call"]').exists()).toBe(true);
      wrapper.unmount();
    });
  });

  it('opens a communication thread instead of the underlying voice inbox conversation', async () => {
    mockSession.incomingCalls = [
      {
        callSid: 'sipuni:1782820473.488058',
        conversationId: 724,
        inboxId: 4769,
        provider: 'sipuni',
        callDirection: 'inbound',
        fromNumber: '+77070001002',
        toNumber: '+77070001001',
      },
    ];
    storeGetters.getConversationById.mockReturnValue({
      inbox_id: 4769,
      communication_thread_id: 72,
      meta: { sender: { name: 'Client' } },
    });
    storeGetters.getInbox.mockReturnValue({
      id: 4769,
      name: 'Sipuni',
      provider: 'sipuni',
    });

    const wrapper = mountComponent();

    await wrapper.get('[aria-label="Chat"]').trigger('click');

    expect(routerMock.push).toHaveBeenCalledWith({
      name: 'communication_thread_conversation',
      params: {
        accountId: 1,
        communication_thread_id: 72,
      },
      query: {
        assignee_type: 'all',
        status: 'open',
      },
    });
  });

  it('shows all simultaneous incoming calls when there is no active call', () => {
    mockSession.incomingCalls = [
      {
        callSid: 'sipuni:incoming-1',
        conversationId: 724,
        inboxId: 4769,
        provider: 'sipuni',
        callDirection: 'inbound',
        fromNumber: '+77070001002',
        toNumber: '+77070001001',
      },
      {
        callSid: 'sipuni:incoming-2',
        conversationId: 725,
        inboxId: 4769,
        provider: 'sipuni',
        callDirection: 'inbound',
        fromNumber: '+77070001003',
        toNumber: '+77070001001',
      },
    ];
    storeGetters.getConversationById.mockImplementation(id => ({
      inbox_id: 4769,
      meta: { sender: { name: `Client ${id}` } },
    }));
    storeGetters.getInbox.mockReturnValue({
      id: 4769,
      name: 'Sipuni',
      provider: 'sipuni',
    });

    const wrapper = mountComponent();

    expect(wrapper.text()).toContain('+77070001002→+77070001001');
    expect(wrapper.text()).toContain('+77070001003→+77070001001');
  });

  it.each([80, 82, 83, 86])(
    'enables Answer for browser %s with its live broadcast leg',
    async local => {
      mockSession.incomingCalls = [86, 80, 82, 83].map(profile => ({
        callSid: `leg-${profile}`,
        provider: 'sipuni',
        inboxId: 194,
        sipProfileId: profile,
        janusCallRef: `invite-${profile}`,
        logicalCallKey: 'four-operators',
        callDirection: 'inbound',
        status: 'ringing',
      }));
      // The composable resolves the pending local sibling for every shared card.
      mockSession.canHandleCallInBrowser.mockImplementation(call =>
        mockSession.incomingCalls.some(
          leg =>
            leg.logicalCallKey === call.logicalCallKey &&
            leg.sipProfileId === local
        )
      );
      mockSession.isIncomingCallActionableInBrowser.mockReturnValue(true);
      const wrapper = mountComponent();
      const buttons = wrapper.findAll('[aria-label="Call"]');
      expect(buttons).toHaveLength(1);
      expect(buttons[0].attributes('disabled')).toBeUndefined();
      await buttons[0].trigger('click');
      expect(mockSession.joinCall).toHaveBeenCalledTimes(1);
    }
  );

  it('keeps an incoming call visible but blocks answer while WhatsApp is active', async () => {
    whatsappCallsState.hasActiveCall = true;
    mockSession.incomingCalls = [
      {
        callSid: 'sipuni:incoming-busy',
        conversationId: 724,
        inboxId: 4769,
        provider: 'sipuni',
        callDirection: 'inbound',
      },
    ];
    storeGetters.getConversationById.mockReturnValue({
      inbox_id: 4769,
      meta: { sender: { name: 'Client' } },
    });
    storeGetters.getInbox.mockReturnValue({ id: 4769, provider: 'sipuni' });

    const wrapper = mountComponent();
    const answerButton = wrapper.get('[aria-label="Call"]');

    expect(answerButton.attributes('disabled')).toBeDefined();
    await answerButton.trigger('click');
    expect(mockSession.endCall).not.toHaveBeenCalled();
    expect(mockSession.joinCall).not.toHaveBeenCalled();
  });

  it('blocks answering a SIP call while WhatsApp acceptance is in flight', async () => {
    whatsappCallsState.isAccepting = true;
    mockSession.incomingCalls = [
      {
        callSid: 'sipuni:incoming-whatsapp-accepting',
        conversationId: 724,
        inboxId: 4769,
        provider: 'sipuni',
        callDirection: 'inbound',
      },
    ];
    storeGetters.getConversationById.mockReturnValue({
      inbox_id: 4769,
      meta: { sender: { name: 'Client' } },
    });
    storeGetters.getInbox.mockReturnValue({ id: 4769, provider: 'sipuni' });

    const wrapper = mountComponent();
    const answerButton = wrapper.get('[aria-label="Call"]');

    expect(answerButton.attributes('disabled')).toBeDefined();
    await answerButton.trigger('click');
    expect(mockSession.joinCall).not.toHaveBeenCalled();
  });

  it('hides the active call card without ending the call', async () => {
    mockSession.hasActiveCall = true;
    mockSession.activeCall = {
      callSid: 'active-call-1',
      conversationId: 724,
      inboxId: 4769,
      provider: 'sipuni',
      callDirection: 'inbound',
      fromNumber: '+77070001002',
      toNumber: '+77070001001',
    };
    storeGetters.getConversationById.mockReturnValue({
      inbox_id: 4769,
      meta: { sender: { name: 'Client' } },
    });
    storeGetters.getInbox.mockReturnValue({
      id: 4769,
      name: 'Sipuni',
      provider: 'sipuni',
    });

    const wrapper = mountComponent();

    await wrapper.get('[aria-label="Close"]').trigger('click');

    expect(mockSession.endCall).not.toHaveBeenCalled();
    expect(wrapper.text()).not.toContain('+77070001002→+77070001001');
  });

  it('ends the active call from the hang up control', async () => {
    mockSession.hasActiveCall = true;
    mockSession.activeCall = {
      callSid: 'active-call-1',
      conversationId: 724,
      inboxId: 4769,
      provider: 'sipuni',
      callDirection: 'inbound',
      fromNumber: '+77070001002',
      toNumber: '+77070001001',
    };
    storeGetters.getConversationById.mockReturnValue({
      inbox_id: 4769,
      meta: { sender: { name: 'Client' } },
    });
    storeGetters.getInbox.mockReturnValue({
      id: 4769,
      name: 'Sipuni',
      provider: 'sipuni',
    });

    const wrapper = mountComponent();

    await wrapper.get('[aria-label="End call"]').trigger('click');

    expect(mockSession.endCall).toHaveBeenCalledWith({
      conversationId: 724,
      inboxId: 4769,
      provider: 'sipuni',
      callSid: 'active-call-1',
    });
  });

  it('keeps the current page after answering a call', async () => {
    mockSession.joinCall.mockResolvedValue({
      joinSupported: true,
      communicationThreadId: 72,
    });
    mockSession.incomingCalls = [
      {
        callSid: 'sipuni:1782820473.488058',
        conversationId: 724,
        inboxId: 4769,
        provider: 'sipuni',
        callDirection: 'inbound',
        fromNumber: '+77070001002',
        toNumber: '+77070001001',
      },
    ];
    storeGetters.getConversationById.mockReturnValue({
      inbox_id: 4769,
      meta: { sender: { name: 'Client' } },
    });
    storeGetters.getInbox.mockReturnValue({
      id: 4769,
      name: 'Sipuni',
      provider: 'sipuni',
    });

    const wrapper = mountComponent();

    await wrapper.get('[aria-label="Call"]').trigger('click');
    await flushPromises();

    expect(routerMock.push).not.toHaveBeenCalled();
  });

  it('keeps the current page when browser join falls back', async () => {
    mockSession.joinCall.mockResolvedValue({
      joinSupported: false,
      communicationThreadId: 72,
      reason: 'sip_invite_not_received',
    });
    mockSession.incomingCalls = [
      {
        callSid: 'sipuni:1782820473.488058',
        conversationId: 724,
        inboxId: 4769,
        provider: 'sipuni',
        callDirection: 'inbound',
        fromNumber: '+77070001002',
        toNumber: '+77070001001',
      },
    ];
    storeGetters.getConversationById.mockReturnValue({
      inbox_id: 4769,
      meta: { sender: { name: 'Client' } },
    });
    storeGetters.getInbox.mockReturnValue({
      id: 4769,
      name: 'Sipuni',
      provider: 'sipuni',
    });

    const wrapper = mountComponent();

    await wrapper.get('[aria-label="Call"]').trigger('click');
    await flushPromises();

    expect(routerMock.push).not.toHaveBeenCalled();
  });

  it('keeps a retryable incoming claim on the current page', async () => {
    mockSession.joinCall.mockResolvedValue({
      joinSupported: false,
      retryable: true,
      reason: 'sipuni_operator_leg_not_ready',
    });
    mockSession.incomingCalls = [
      {
        callSid: 'sipuni:1782820473.488058',
        conversationId: 724,
        inboxId: 4769,
        provider: 'sipuni',
        callDirection: 'inbound',
        fromNumber: '+77070001002',
        toNumber: '+77070001001',
      },
    ];
    storeGetters.getConversationById.mockReturnValue({
      inbox_id: 4769,
      meta: { sender: { name: 'Client' } },
    });
    storeGetters.getInbox.mockReturnValue({
      id: 4769,
      name: 'Sipuni',
      provider: 'sipuni',
    });

    const wrapper = mountComponent();

    await wrapper.get('[aria-label="Call"]').trigger('click');
    await flushPromises();

    expect(routerMock.push).not.toHaveBeenCalled();
  });

  it('keeps numbers in the route and shows the Sipuni manager on the second line', () => {
    mockSession.incomingCalls = [
      {
        callSid: 'sipuni:1782820473.488058',
        conversationId: 724,
        inboxId: 4769,
        provider: 'sipuni',
        callDirection: 'inbound',
        fromNumber: '+77070001002',
        toNumber: '+77070001001',
        operatorCandidates: [
          { user_id: 179, name: 'John', internal_extension: '502' },
        ],
        operatorInternalExtension: '502',
      },
    ];
    storeGetters.getConversationById.mockReturnValue({
      inbox_id: 4769,
      meta: { sender: { name: 'Client' } },
    });
    storeGetters.getInbox.mockReturnValue({
      id: 4769,
      name: 'Sipuni',
      provider: 'sipuni',
    });

    const wrapper = mountComponent();

    expect(wrapper.text()).toContain('+77070001002→+77070001001');
    expect(wrapper.text()).toContain('John (502)');
    expect(wrapper.text()).not.toContain('Manager: John (502)');
  });

  it('matches the incoming branch operator by SIP profile instead of the first candidate', () => {
    mockSession.incomingCalls = [
      {
        callSid: 'sipuni:branch-205',
        conversationId: 724,
        inboxId: 4769,
        provider: 'sipuni',
        callDirection: 'inbound',
        fromNumber: '+770****1002',
        toNumber: '+770****1001',
        sipProfileId: 83,
        operatorCandidates: [
          {
            user_id: 5,
            name: 'Ahan',
            sip_profile_id: 82,
            internal_extension: '204',
          },
          {
            user_id: 6,
            name: 'Aset',
            sip_profile_id: 83,
            internal_extension: '205',
          },
        ],
        operatorInternalExtension: '205',
      },
    ];
    storeGetters.getConversationById.mockReturnValue({
      inbox_id: 4769,
      meta: { sender: { name: 'Client' } },
    });
    storeGetters.getInbox.mockReturnValue({
      id: 4769,
      name: 'Sipuni',
      provider: 'sipuni',
    });

    const wrapper = mountComponent();

    expect(wrapper.text()).toContain('Aset (205)');
    expect(wrapper.text()).not.toContain('Ahan (205)');
  });

  it('does not leave the current concrete conversation for the same contact', async () => {
    mockSession.incomingCalls = [
      {
        callSid: 'sipuni:1782820473.488058',
        conversationId: 724,
        inboxId: 4769,
        provider: 'sipuni',
        callDirection: 'inbound',
        contactId: 2179,
      },
    ];
    storeGetters.getSelectedChat = {
      id: 724,
      contact_id: 2179,
    };
    routerMock.currentRoute.value = {
      params: { accountId: 1, inbox_id: 4769, conversation_id: 724 },
      query: { status: 'open', assignee_type: 'all' },
      name: 'conversation_through_inbox',
    };
    storeGetters.getConversationById.mockReturnValue({
      inbox_id: 4769,
      contact_id: 2179,
      meta: { sender: { id: 2179, name: 'Client' } },
    });
    storeGetters.getInbox.mockReturnValue({
      id: 4769,
      name: 'Sipuni',
      provider: 'sipuni',
    });

    const wrapper = mountComponent();

    await wrapper.get('[aria-label="Chat"]').trigger('click');

    expect(routerMock.push).not.toHaveBeenCalled();
  });

  describe('inside the phone widget (embedded)', () => {
    const sipuniInbox = { id: 4769, name: 'Sipuni', provider: 'sipuni' };
    const activeCall = {
      callSid: 'active-call-1',
      conversationId: 724,
      inboxId: 4769,
      provider: 'sipuni',
      callDirection: 'inbound',
      fromNumber: '+77070001002',
      toNumber: '+77070001001',
      isActive: true,
      status: 'in_progress',
    };
    const ringingCall = {
      callSid: 'sipuni:ringing-1',
      conversationId: 725,
      inboxId: 4769,
      provider: 'sipuni',
      callDirection: 'inbound',
      status: 'ringing',
      fromNumber: '+77070001003',
      toNumber: '+77070001001',
    };
    const colleagueCall = {
      callSid: 'sipuni:colleague-1',
      conversationId: 726,
      inboxId: 4769,
      provider: 'sipuni',
      callDirection: 'inbound',
      status: 'in_progress',
      browserJoinSupported: false,
      browserJoinUnsupportedReason: 'CALL_ALREADY_CLAIMED',
      operatorClaim: { user_id: 99, user_name: 'Ayan' },
    };

    beforeEach(() => {
      mockSession.formattedCallDuration = '00:00';
      storeGetters.getCurrentUser = { id: 1 };
      storeGetters.getInbox.mockReturnValue(sipuniInbox);
      storeGetters.getConversationById.mockImplementation(id => ({
        id,
        inbox_id: 4769,
        meta: { sender: { name: id === 724 ? 'Айгерим' : '+77070001003' } },
      }));
    });

    it('renders the calls in the phone instead of a floating window', () => {
      mockSession.incomingCalls = [ringingCall];

      const wrapper = mountComponent({ embedded: true });

      expect(wrapper.find('[data-testid="phone-widget-calls"]').exists()).toBe(
        true
      );
      expect(wrapper.find('[data-testid="floating-calls"]').exists()).toBe(
        false
      );
      expect(wrapper.find('.fixed').exists()).toBe(false);
      // The phone rings for the call it shows.
      expect(ringtoneState.sourceId).toBe('voice');
      expect(ringtoneState.isActive.value).toBe(true);
      wrapper.unmount();
    });

    it('keeps the standalone floating window for employees without a phone', () => {
      mockSession.incomingCalls = [ringingCall];

      const wrapper = mountComponent();

      expect(
        wrapper.find('[data-testid="floating-calls"]').classes()
      ).toContain('fixed');
      expect(wrapper.find('[data-testid="phone-widget-calls"]').exists()).toBe(
        false
      );
      wrapper.unmount();
    });

    it('hangs up the active call from the phone and shows the contact name', async () => {
      mockSession.hasActiveCall = true;
      mockSession.activeCall = activeCall;
      mockSession.formattedCallDuration = '01:05';

      const wrapper = mountComponent({ embedded: true });
      const card = wrapper.get('[data-testid="phone-widget-call-card"]');

      expect(card.attributes('data-own-call')).toBe('true');
      expect(card.get('[data-testid="phone-widget-call-name"]').text()).toBe(
        'Айгерим'
      );
      expect(card.text()).toContain('+77070001002→+77070001001');
      expect(card.text()).toContain('01:05');
      // The phone header owns the microphone and the hide button.
      expect(
        card.find('[data-testid="floating-call-microphone"]').exists()
      ).toBe(false);
      expect(card.find('[aria-label="Close"]').exists()).toBe(false);
      expect(card.find('[aria-label="Chat"]').exists()).toBe(true);

      await card.get('[aria-label="End call"]').trigger('click');

      expect(mockSession.endCall).toHaveBeenCalledWith({
        conversationId: 724,
        inboxId: 4769,
        provider: 'sipuni',
        callSid: 'active-call-1',
      });
      wrapper.unmount();
    });

    it('says on the own call that the microphone is off while the phone mutes it', async () => {
      microphoneState.available.value = true;
      mockSession.hasActiveCall = true;
      mockSession.activeCall = activeCall;
      mockSession.incomingCalls = [colleagueCall];
      mockSession.isIncomingCallActionableInBrowser.mockImplementation(
        () => false
      );

      const wrapper = mountComponent({ embedded: true });
      const ownCard = () =>
        wrapper.get(
          '[data-testid="phone-widget-call-card"][data-own-call="true"]'
        );
      expect(
        ownCard().find('[data-testid="call-microphone-off"]').exists()
      ).toBe(false);

      microphoneState.muted.value = true;
      await wrapper.vm.$nextTick();

      const badge = ownCard().get('[data-testid="call-microphone-off"]');
      expect(badge.text()).toBe('PHONE_WIDGET.MICROPHONE_OFF');
      expect(badge.classes()).toEqual(
        expect.arrayContaining(['bg-n-ruby-9', 'text-white'])
      );
      expect(badge.find('.i-lucide-mic-off').exists()).toBe(true);
      // The colleague's call has no card at all, so nothing else is muted.
      expect(
        wrapper.findAll('[data-testid="call-microphone-off"]')
      ).toHaveLength(1);

      microphoneState.muted.value = false;
      await wrapper.vm.$nextTick();
      expect(
        ownCard().find('[data-testid="call-microphone-off"]').exists()
      ).toBe(false);
      wrapper.unmount();
    });

    it('answers and declines a ringing call from the phone', async () => {
      mockSession.incomingCalls = [ringingCall];
      mockSession.joinCall.mockResolvedValue({ joinSupported: true });

      const wrapper = mountComponent({ embedded: true });
      const card = wrapper.get('[data-testid="phone-widget-call-card"]');

      // A number-only contact name is not repeated above the numbers.
      expect(card.find('[data-testid="phone-widget-call-name"]').exists()).toBe(
        false
      );
      expect(card.find('[aria-label="Close"]').exists()).toBe(false);

      await card.get('[aria-label="Call"]').trigger('click');
      await flushPromises();
      expect(mockSession.joinCall).toHaveBeenCalledWith(
        expect.objectContaining({
          callSid: 'sipuni:ringing-1',
          conversationId: 725,
          inboxId: 4769,
        })
      );

      await card.get('[aria-label="Reject"]').trigger('click');
      expect(mockSession.rejectIncomingCall).toHaveBeenCalledWith(ringingCall);
      wrapper.unmount();
    });

    it.each([
      ['CALL_ALREADY_CLAIMED', 'CONVERSATION.VOICE_WIDGET.CALL_ALREADY_TAKEN'],
      ['CALL_NOT_CLAIMABLE', 'CONVERSATION.VOICE_WIDGET.CALL_ALREADY_ENDED'],
      ['OPERATOR_BUSY', 'CONVERSATION.VOICE_WIDGET.OPERATOR_BUSY'],
    ])(
      'says why the call could not be taken when the server answers %s',
      async (reason, message) => {
        mockSession.incomingCalls = [ringingCall];
        mockSession.joinCall.mockResolvedValue({
          joinSupported: false,
          reason,
        });
        useAlert.mockClear();

        const wrapper = mountComponent({ embedded: true });
        await wrapper.get('[aria-label="Call"]').trigger('click');
        await flushPromises();

        expect(useAlert).toHaveBeenCalledTimes(1);
        expect(useAlert).toHaveBeenCalledWith(message);
        wrapper.unmount();
      }
    );

    it("shows no card for a colleague's call, only the employee's own", () => {
      mockSession.incomingCalls = [colleagueCall, ringingCall];
      // The browser holds a live INVITE only for the call that rings here.
      mockSession.isIncomingCallActionableInBrowser.mockImplementation(
        call => call.callSid === ringingCall.callSid
      );

      const wrapper = mountComponent({ embedded: true });
      const cards = wrapper.findAll('[data-testid="phone-widget-call-card"]');

      expect(cards).toHaveLength(1);
      expect(cards[0].attributes('data-own-call')).toBe('true');
      expect(cards[0].find('[aria-label="Close"]').exists()).toBe(false);
      expect(wrapper.text()).not.toContain('Ayan');
      expect(wrapper.text()).not.toContain('Handled by');
      wrapper.unmount();
    });

    it('tells the employee on the ringing card that he cannot take a second call', async () => {
      mockSession.hasActiveCall = true;
      mockSession.activeCall = activeCall;
      mockSession.incomingCalls = [ringingCall];
      mockSession.isIncomingCallActionableInBrowser.mockImplementation(
        call => call.callSid === ringingCall.callSid
      );

      const wrapper = mountComponent({ embedded: true });
      const ringingCard = wrapper
        .findAll('[data-testid="phone-widget-call-card"]')
        .find(card => card.text().includes('+77070001003'));

      expect(ringingCard.get('[data-testid="call-busy-note"]').text()).toBe(
        'CONVERSATION.VOICE_WIDGET.BUSY_ON_CALL'
      );
      const answerButton = ringingCard.get('[aria-label="Call"]');
      expect(answerButton.attributes('disabled')).toBeDefined();
      await answerButton.trigger('click');
      expect(mockSession.joinCall).not.toHaveBeenCalled();
      // The own active call carries no such note.
      expect(wrapper.findAll('[data-testid="call-busy-note"]')).toHaveLength(1);
      wrapper.unmount();
    });

    it('renders universal business context only when present, toggles between compact and detailed mode, and saves a quick note', async () => {
      window.localStorage?.removeItem('chatwoot_call_card_expanded');
      const postSpy = vi.fn().mockResolvedValue({ data: { id: 901 } });
      window.axios = { post: postSpy, get: vi.fn() };

      mockSession.hasActiveCall = true;
      mockSession.activeCall = activeCall;
      storeGetters.getConversationById.mockReturnValue({
        id: 724,
        inbox_id: 4769,
        meta: {
          sender: {
            id: 55,
            name: 'Айгерим',
            additional_attributes: { company_name: 'ТОО Альфа Логистик' },
          },
          assignee: { name: 'Марат' },
        },
        custom_attributes: {
          deal_title: 'Поставка оборудования',
          next_event: 'Встреча 20.10 в 15:00',
        },
        labels: ['vip', 'b2b'],
        messages: [{ id: 1, private: true, content: 'Просит счёт на оплату' }],
      });

      const wrapper = mountComponent({ embedded: true });

      expect(
        wrapper.find('[data-testid="floating-call-client-context"]').exists()
      ).toBe(true);
      const contextText = wrapper
        .get('[data-testid="floating-call-client-context"]')
        .text();
      expect(contextText).toContain('ТОО Альфа Логистик');
      expect(contextText).toContain('Марат');
      expect(contextText).toContain('Поставка оборудования');
      expect(contextText).toContain('Встреча 20.10 в 15:00');
      expect(contextText).toContain('Просит счёт на оплату');

      // Toggle into compact mode
      const toggleBtn = wrapper.get(
        '[data-testid="floating-call-context-toggle"]'
      );
      expect(toggleBtn.text()).toContain('Компактный вид');
      await toggleBtn.trigger('click');

      expect(
        wrapper.find('[data-testid="floating-call-client-context"]').exists()
      ).toBe(false);
      expect(window.localStorage.getItem('chatwoot_call_card_expanded')).toBe(
        'false'
      );
      expect(
        wrapper.get('[data-testid="floating-call-context-toggle"]').text()
      ).toContain('Подробный вид');

      // Toggle back to detailed mode and save a quick note
      await wrapper
        .get('[data-testid="floating-call-context-toggle"]')
        .trigger('click');
      expect(
        wrapper.find('[data-testid="floating-call-client-context"]').exists()
      ).toBe(true);

      await wrapper
        .get('[data-testid="floating-call-quick-note-toggle"]')
        .trigger('click');
      const noteInput = wrapper.get(
        '[data-testid="floating-call-quick-note-input"]'
      );
      await noteInput.setValue('Перезвонить после 16:00 с КП');
      await wrapper
        .get('[data-testid="floating-call-quick-note-submit"]')
        .trigger('click');
      await flushPromises();

      // The note lands on the person, not on the voice conversation.
      expect(storeDispatch).toHaveBeenCalledWith('contactNotes/create', {
        contactId: 55,
        content: 'Перезвонить после 16:00 с КП',
      });
      expect(postSpy).not.toHaveBeenCalled();
      expect(useAlert).toHaveBeenCalledWith(
        'CONVERSATION.VOICE_WIDGET.QUICK_NOTE_SAVED'
      );
      expect(
        wrapper.find('[data-testid="floating-call-quick-note-panel"]').exists()
      ).toBe(false);
      wrapper.unmount();
    });

    describe('notes of the person', () => {
      const conversationOf = (overrides = {}) => ({
        id: 724,
        inbox_id: 4769,
        meta: { sender: { id: 55, name: 'Айгерим' } },
        ...overrides,
      });

      beforeEach(() => {
        window.localStorage?.removeItem('chatwoot_call_card_expanded');
        mockSession.hasActiveCall = true;
        mockSession.activeCall = activeCall;
      });

      it('shows the latest contact note on the call card and loads the notes of the caller once', async () => {
        storeGetters.getConversationById.mockReturnValue(conversationOf());
        storeGetters.getContactNotes.mockImplementation(id =>
          id === 55
            ? [
                { id: 12, content: 'Не звонить после 18:00', created_at: 200 },
                { id: 11, content: 'Аллергия на пенициллин', created_at: 100 },
              ]
            : []
        );

        const wrapper = mountComponent({ embedded: true });
        await flushPromises();

        expect(
          wrapper.get('[data-testid="floating-call-context-note"]').text()
        ).toContain('Не звонить после 18:00');
        expect(storeDispatch).toHaveBeenCalledWith('contactNotes/get', {
          contactId: '55',
        });
        expect(
          storeDispatch.mock.calls.filter(
            ([name]) => name === 'contactNotes/get'
          )
        ).toHaveLength(1);
        wrapper.unmount();
      });

      describe('when the call card of the person appears', () => {
        const incomingCall = {
          callSid: 'sipuni:notes-1',
          callDirection: 'inbound',
          status: 'ringing',
          conversationId: 724,
          inboxId: 4769,
        };
        const notesRequests = () =>
          storeDispatch.mock.calls.filter(
            ([name]) => name === 'contactNotes/get'
          );
        let calls;
        let storeVersion;

        // Reading storeVersion in the getter makes every bump behave like a
        // change somewhere in the conversation store.
        beforeEach(() => {
          calls = makeReactive([incomingCall]);
          storeVersion = makeRef(0);
          storeGetters.getConversationById.mockImplementation(() =>
            storeVersion.value >= 0 ? conversationOf() : null
          );
          mockSession.hasActiveCall = false;
          mockSession.activeCall = null;
          mockSession.incomingCalls = calls;
        });

        it('loads the notes again for the next card, not on every change of the store', async () => {
          const wrapper = mountComponent({ embedded: true });
          await flushPromises();
          expect(notesRequests()).toHaveLength(1);

          storeVersion.value += 1;
          await flushPromises();
          expect(notesRequests()).toHaveLength(1);

          // The call ends and the same person calls again later: the notes
          // a colleague wrote in between are on the new card.
          calls.splice(0, calls.length);
          await flushPromises();
          calls.push(incomingCall);
          await flushPromises();
          expect(notesRequests()).toHaveLength(2);
          expect(notesRequests()[1]).toEqual([
            'contactNotes/get',
            { contactId: '55' },
          ]);
          wrapper.unmount();
        });

        it('does not retry a failed load on later changes of the store', async () => {
          storeDispatch.mockImplementation(name =>
            name === 'contactNotes/get'
              ? Promise.reject(new Error('forbidden'))
              : Promise.resolve()
          );
          const wrapper = mountComponent({ embedded: true });
          await flushPromises();
          expect(notesRequests()).toHaveLength(1);

          storeVersion.value += 1;
          await flushPromises();
          storeVersion.value += 1;
          await flushPromises();

          expect(notesRequests()).toHaveLength(1);
          wrapper.unmount();
        });
      });

      it('prefers a newer private message of the call conversation over an older contact note', () => {
        storeGetters.getConversationById.mockReturnValue(
          conversationOf({
            messages: [
              { id: 1, private: true, content: 'Просит счёт', created_at: 300 },
            ],
          })
        );
        storeGetters.getContactNotes.mockReturnValue([
          { id: 12, content: 'Старая заметка', created_at: 200 },
        ]);

        const wrapper = mountComponent({ embedded: true });

        expect(
          wrapper.get('[data-testid="floating-call-context-note"]').text()
        ).toContain('Просит счёт');
        wrapper.unmount();
      });

      it('keeps the note as a private message of the call conversation when the person cannot be told', async () => {
        const postSpy = vi.fn().mockResolvedValue({ data: { id: 902 } });
        window.axios = { post: postSpy, get: vi.fn() };
        storeGetters.getConversationById.mockReturnValue({
          id: 724,
          inbox_id: 4769,
        });

        const wrapper = mountComponent({ embedded: true });
        await wrapper
          .get('[data-testid="floating-call-quick-note-toggle"]')
          .trigger('click');
        await wrapper
          .get('[data-testid="floating-call-quick-note-input"]')
          .setValue('Перезвонить завтра');
        await wrapper
          .get('[data-testid="floating-call-quick-note-submit"]')
          .trigger('click');
        await flushPromises();

        expect(postSpy).toHaveBeenCalledWith(
          '/api/v1/accounts/1/conversations/724/messages',
          { content: 'Перезвонить завтра', private: true }
        );
        expect(storeDispatch).not.toHaveBeenCalledWith(
          'contactNotes/create',
          expect.anything()
        );
        expect(useAlert).toHaveBeenCalledWith(
          'CONVERSATION.VOICE_WIDGET.QUICK_NOTE_SAVED_IN_CONVERSATION'
        );
        wrapper.unmount();
      });

      it('keeps the typed note and says so when saving on the person fails', async () => {
        storeGetters.getConversationById.mockReturnValue(conversationOf());
        storeDispatch.mockImplementation(name =>
          name === 'contactNotes/create'
            ? Promise.reject(new Error('boom'))
            : Promise.resolve()
        );

        const wrapper = mountComponent({ embedded: true });
        await wrapper
          .get('[data-testid="floating-call-quick-note-toggle"]')
          .trigger('click');
        await wrapper
          .get('[data-testid="floating-call-quick-note-input"]')
          .setValue('Не потерять');
        await wrapper
          .get('[data-testid="floating-call-quick-note-submit"]')
          .trigger('click');
        await flushPromises();

        expect(useAlert).toHaveBeenCalledWith(
          'CONVERSATION.VOICE_WIDGET.QUICK_NOTE_SAVE_FAILED'
        );
        expect(
          wrapper.get('[data-testid="floating-call-quick-note-input"]').element
            .value
        ).toBe('Не потерять');
        wrapper.unmount();
      });
    });
  });

  it('resolves hex label slugs to human-readable Cyrillic display_title in call cards', () => {
    window.localStorage.setItem('chatwoot_call_card_expanded', 'true');
    storeGetters.labels = [
      { title: 'label_06c09a1497f1', display_title: 'Первичный приём' },
      { title: 'label_6c5d5f20b12f', display_title: 'VIP пациент' },
    ];
    storeGetters.getConversationById.mockReturnValue({
      id: 77,
      inbox_id: 9,
      labels: ['label_06c09a1497f1', 'label_6c5d5f20b12f', 'implant'],
      meta: {
        sender: { id: 501, name: 'Асет', phone_number: '+77072817060' },
        assignee: { id: 1, name: 'Асет' },
      },
    });
    storeGetters.getInbox.mockReturnValue({
      id: 9,
      name: 'Клиника',
      channel_type: 'Channel::Voice',
      provider: 'sipuni',
    });
    mockSession.incomingCalls = [
      {
        callSid: 'sip-label-call-1',
        conversationId: 77,
        inboxId: 9,
        provider: 'sipuni',
        callDirection: 'inbound',
        status: 'ringing',
        fromNumber: '+77072817060',
        toNumber: '+79999705564',
      },
    ];

    const wrapper = mountComponent();
    expect(wrapper.text()).toContain('#Первичный приём');
    expect(wrapper.text()).toContain('#VIP пациент');
    expect(wrapper.text()).toContain('#implant');
    expect(wrapper.text()).not.toContain('label_06c09a1497f1');
    expect(wrapper.text()).not.toContain('label_6c5d5f20b12f');
    wrapper.unmount();
    window.localStorage.removeItem('chatwoot_call_card_expanded');
  });
});

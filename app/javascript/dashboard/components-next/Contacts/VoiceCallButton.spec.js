import { beforeEach, describe, expect, it, vi } from 'vitest';
import { flushPromises, shallowMount } from '@vue/test-utils';
import { createPinia, setActivePinia } from 'pinia';

import { useCallsStore } from 'dashboard/stores/calls';
import { usePhoneWidgetStore } from 'dashboard/stores/phoneWidget';
import enConversation from 'dashboard/i18n/locale/en/conversation.json';
import kkConversation from 'dashboard/i18n/locale/kk/conversation.json';
import ruConversation from 'dashboard/i18n/locale/ru/conversation.json';
import { useWhatsappCallsStore } from 'dashboard/stores/whatsappCalls';
import { ExceptionWithMessage } from 'shared/helpers/CustomErrors';
import VoiceCallButton from './VoiceCallButton.vue';

const {
  alertMock,
  contactSearchMock,
  captureExceptionMock,
  initializeDeviceMock,
  prewarmMicrophoneMock,
  routeMock,
  routeParamsMock,
  routerPushMock,
  startOutboundBrowserCallMock,
  stopMicrophonePrewarmMock,
  storeMock,
  waitForRegistrationMock,
  hasIncomingCallRingingMock,
} = vi.hoisted(() => ({
  alertMock: vi.fn(),
  contactSearchMock: vi.fn(),
  captureExceptionMock: vi.fn(),
  initializeDeviceMock: vi.fn(),
  prewarmMicrophoneMock: vi.fn(),
  routeMock: { name: undefined, params: { accountId: 530 } },
  routeParamsMock: { accountId: 530 },
  routerPushMock: vi.fn(),
  startOutboundBrowserCallMock: vi.fn(),
  stopMicrophonePrewarmMock: vi.fn(),
  waitForRegistrationMock: vi.fn(),
  hasIncomingCallRingingMock: vi.fn(),
  storeMock: {
    getters: {},
    dispatch: vi.fn(),
  },
}));

vi.mock('@sentry/vue', () => ({
  captureException: captureExceptionMock,
}));

vi.mock('vue-router', () => ({
  useRoute: () => routeMock,
  useRouter: () => ({ push: routerPushMock }),
}));

vi.mock('vue-i18n', () => ({
  useI18n: () => ({ t: key => key }),
}));

vi.mock('dashboard/composables', () => ({
  useAlert: alertMock,
}));

vi.mock('dashboard/composables/store', async () => {
  const { computed } = await vi.importActual('vue');
  return {
    useStore: () => storeMock,
    useMapGetter: key => computed(() => storeMock.getters[key]),
  };
});

vi.mock('dashboard/api/channel/voice/webphoneClient', () => ({
  default: {
    initializeDevice: initializeDeviceMock,
    prewarmMicrophone: prewarmMicrophoneMock,
    stopMicrophonePrewarm: stopMicrophonePrewarmMock,
    waitForRegistration: waitForRegistrationMock,
    hasIncomingCallRinging: hasIncomingCallRingingMock,
  },
}));

vi.mock('dashboard/api/contacts', () => ({
  default: { search: contactSearchMock },
}));

vi.mock('dashboard/api/channel/voice/outboundCallCoordinator', () => ({
  startOutboundBrowserCall: startOutboundBrowserCallMock,
}));

const voiceInbox = (overrides = {}) => ({
  id: 4593,
  channel_type: 'Channel::Voice',
  name: '+77172705175',
  provider: 'sipuni',
  phone_number: '+77172705175',
  ...overrides,
});

const mountComponent = ({
  inboxes = [voiceInbox()],
  dispatch,
  props = {},
  selectedChat = null,
  stubs = {},
} = {}) => {
  const dispatchMock =
    dispatch ||
    vi.fn().mockResolvedValue({
      call_sid: 'call-ref-1',
      conversation_id: 627,
    });

  storeMock.getters = {
    'inboxes/getInboxes': inboxes,
    'contacts/getUIFlags': { isInitiatingCall: false },
    getSelectedChat: selectedChat,
  };
  storeMock.dispatch = dispatchMock;

  const wrapper = shallowMount(VoiceCallButton, {
    props: {
      contactId: 2179,
      phone: '+770****8623',
      icon: 'i-ph-phone',
      ...props,
    },
    global: {
      stubs: {
        Button: {
          props: ['disabled', 'isLoading', 'label', 'icon', 'size'],
          emits: ['click'],
          template: `<button type="button" :disabled="disabled" @click="$emit('click')">{{ label }}</button>`,
        },
        Dialog: true,
        ...stubs,
      },
      directives: {
        tooltip: {},
      },
    },
  });

  return { wrapper, dispatchMock };
};

describe('VoiceCallButton', () => {
  it('never sends a Telegram inbox to the SIP endpoint or falls back to SIP', async () => {
    const telegramInbox = {
      id: 225,
      channel_type: 'Channel::TelegramPersonal',
      calling_enabled: true,
    };
    const { wrapper, dispatchMock } = mountComponent({
      inboxes: [voiceInbox(), telegramInbox],
      props: { inboxId: 225 },
    });
    await wrapper.vm.onClick();
    expect(dispatchMock).not.toHaveBeenCalled();
    expect(startOutboundBrowserCallMock).not.toHaveBeenCalled();
    expect(wrapper.find('button').exists()).toBe(false);
    wrapper.unmount();
    usePhoneWidgetStore().setSelectedInboxId(225);
    const next = mountComponent({ inboxes: [voiceInbox(), telegramInbox] });
    await next.wrapper.vm.onClick();
    expect(next.dispatchMock).not.toHaveBeenCalled();
    expect(next.wrapper.find('button').exists()).toBe(false);
  });
  beforeEach(() => {
    window.localStorage?.clear?.();
    setActivePinia(createPinia());
    vi.clearAllMocks();
    contactSearchMock.mockResolvedValue({ data: { payload: [] } });
    Object.keys(routeParamsMock).forEach(key => {
      delete routeParamsMock[key];
    });
    routeParamsMock.accountId = 530;
    routeMock.name = undefined;
    routeMock.params = routeParamsMock;
    waitForRegistrationMock.mockResolvedValue(null);
    hasIncomingCallRingingMock.mockReturnValue(false);
    initializeDeviceMock.mockResolvedValue({
      provider: 'sipuni',
      callingSupported: true,
      registered: true,
    });
    prewarmMicrophoneMock.mockResolvedValue({
      provider: 'sipuni',
      prewarmed: true,
    });
    stopMicrophonePrewarmMock.mockReturnValue({
      provider: 'sipuni',
      stopped: true,
    });
    startOutboundBrowserCallMock.mockImplementation(async ({ onJoined }) => {
      const result = { calling: true, stage: 'calling' };
      await onJoined?.(result);
      return result;
    });
  });

  it('prepares the Janus SIP webphone and microphone before initiating an outbound call', async () => {
    const order = [];
    prewarmMicrophoneMock.mockImplementation(async () => {
      order.push('microphone');
      return {
        provider: 'sipuni',
        prewarmed: true,
      };
    });
    initializeDeviceMock.mockImplementation(async () => {
      order.push('webphone');
      return {
        provider: 'sipuni',
        callingSupported: true,
        registered: true,
      };
    });
    const dispatch = vi.fn().mockImplementation(async () => {
      order.push('initiate');
      return {
        call_sid: 'call-ref-1',
        conversation_id: 627,
        call_session: {
          from_number: '+77070001001',
          to_number: '+77070001002',
          metadata: {
            metadata: {
              operator_internal_extension: '502',
              operator_candidates: [
                {
                  user_id: 177,
                  name: 'Ayan',
                  internal_extension: '502',
                },
              ],
            },
          },
        },
      };
    });
    const { wrapper } = mountComponent({ dispatch });

    await wrapper.find('button').trigger('click');
    await flushPromises();

    expect(initializeDeviceMock).toHaveBeenCalledWith(4593, {
      native: true,
      claimOwnership: true,
      takeover: true,
    });
    expect(prewarmMicrophoneMock).toHaveBeenCalledWith(
      expect.objectContaining({ provider: 'sipuni', inboxId: 4593 })
    );
    expect(dispatch).toHaveBeenCalledWith('contacts/initiateCall', {
      contactId: 2179,
      inboxId: 4593,
    });
    expect(order).toEqual(['microphone', 'webphone', 'initiate']);
    expect(useCallsStore().calls).toEqual([
      expect.objectContaining({
        callSid: 'call-ref-1',
        conversationId: 627,
        inboxId: 4593,
        provider: 'sipuni',
        callDirection: 'outbound',
        fromNumber: '+77070001001',
        toNumber: '+77070001002',
        operatorCandidates: [
          {
            user_id: 177,
            name: 'Ayan',
            internal_extension: '502',
          },
        ],
        operatorInternalExtension: '502',
      }),
    ]);
    expect(wrapper.emitted('callInitiated')).toEqual([
      [
        expect.objectContaining({
          call_sid: 'call-ref-1',
          conversation_id: 627,
        }),
      ],
    ]);
  });

  it('does not initiate a voice call while a WhatsApp call is active', async () => {
    useWhatsappCallsStore().setActiveCall({ callId: 'wa-active-1' });
    const dispatch = vi.fn();
    const { wrapper } = mountComponent({ dispatch });
    const button = wrapper.find('button');

    expect(button.attributes('disabled')).toBeDefined();
    await button.trigger('click');
    await flushPromises();

    expect(dispatch).not.toHaveBeenCalled();
  });

  it('does not initiate a voice call while WhatsApp accept is in flight', async () => {
    useWhatsappCallsStore().setAccepting(true);
    const dispatch = vi.fn();
    const { wrapper } = mountComponent({ dispatch });
    const button = wrapper.find('button');

    expect(button.attributes('disabled')).toBeDefined();
    await button.trigger('click');
    await flushPromises();

    expect(dispatch).not.toHaveBeenCalled();
  });

  it('starts the browser SIP attempt directly with the prepared session scope', async () => {
    initializeDeviceMock.mockResolvedValue({
      provider: 'sipuni',
      sessionKey: 'sip_profile:17',
      sipProfileId: 17,
      callingSupported: true,
      registered: true,
    });
    const { wrapper } = mountComponent();

    await wrapper.find('button').trigger('click');
    await flushPromises();

    expect(startOutboundBrowserCallMock).toHaveBeenCalledWith(
      expect.objectContaining({
        call: expect.objectContaining({
          callSid: 'call-ref-1',
          browserStartState: 'preparing',
          janusSessionKey: 'sip_profile:17',
          sipProfileId: 17,
        }),
        sessionScope: expect.objectContaining({
          sessionKey: 'sip_profile:17',
          sipProfileId: 17,
        }),
      })
    );
    expect(useCallsStore().calls[0]).toEqual(
      expect.objectContaining({
        callSid: 'call-ref-1',
        browserJoined: true,
        browserStartState: 'calling',
      })
    );
  });

  it('keeps an immediately accepted outbound SIP call connected', async () => {
    startOutboundBrowserCallMock.mockImplementation(async ({ onJoined }) => {
      const result = { calling: true, stage: 'accepted' };
      await onJoined?.(result);
      return result;
    });
    const { wrapper } = mountComponent();

    await wrapper.find('button').trigger('click');
    await flushPromises();

    expect(useCallsStore().activeCall).toEqual(
      expect.objectContaining({
        callSid: 'call-ref-1',
        status: 'in_progress',
        browserJoined: true,
        browserStartState: 'connected',
        callEvent: 'callee_answered',
        callLeg: 'callee',
        rawStatus: 'answered',
        answeredAt: expect.any(String),
        isActive: true,
      })
    );
  });

  it('does not regress an accepted SIP call when an older start result settles', async () => {
    startOutboundBrowserCallMock.mockImplementation(
      async ({ call, onJoined }) => {
        const callsStore = useCallsStore();
        callsStore.addCall({
          callSid: call.callSid,
          provider: call.provider,
          callDirection: 'outbound',
          status: 'in_progress',
          browserStartState: 'connected',
          callEvent: 'callee_answered',
          callLeg: 'callee',
          rawStatus: 'answered',
        });
        callsStore.setCallActive(call.callSid);
        await onJoined?.({ calling: true, stage: 'calling' });
        return { calling: true, stage: 'calling' };
      }
    );
    const { wrapper } = mountComponent();

    await wrapper.find('button').trigger('click');
    await flushPromises();

    expect(useCallsStore().activeCall).toEqual(
      expect.objectContaining({
        browserStartState: 'connected',
        callEvent: 'callee_answered',
        rawStatus: 'answered',
        isActive: true,
      })
    );
  });

  it('emits success when local post-processing fails after API initiation', async () => {
    const postProcessingError = new Error('local call store failed');
    vi.spyOn(useCallsStore(), 'addCall').mockImplementationOnce(() => {
      throw postProcessingError;
    });
    const { wrapper } = mountComponent();

    await wrapper.find('button').trigger('click');
    await flushPromises();

    expect(wrapper.emitted('callInitiated')).toEqual([
      [expect.objectContaining({ call_sid: 'call-ref-1' })],
    ]);
    expect(captureExceptionMock).toHaveBeenCalledWith(postProcessingError);
    expect(alertMock).not.toHaveBeenCalledWith('CONTACT_PANEL.CALL_FAILED');
  });

  it('prewarms the microphone again after native SIP initialization when the scoped client was not ready yet', async () => {
    prewarmMicrophoneMock.mockResolvedValueOnce(null).mockResolvedValueOnce({
      provider: 'asterisk_analog',
      prewarmed: true,
    });
    initializeDeviceMock.mockResolvedValue({
      provider: 'asterisk_analog',
      sessionKey: 'sip_profile:41',
      sipProfileId: 41,
      callingSupported: true,
      registered: true,
    });
    const dispatch = vi.fn().mockResolvedValue({
      call_sid: 'call-ref-asterisk',
      conversation_id: 727,
    });
    const { wrapper } = mountComponent({
      inboxes: [voiceInbox({ provider: 'asterisk_analog' })],
      dispatch,
    });

    await wrapper.find('button').trigger('click');
    await flushPromises();

    expect(prewarmMicrophoneMock).toHaveBeenNthCalledWith(
      1,
      expect.objectContaining({ provider: 'asterisk_analog', inboxId: 4593 })
    );
    expect(prewarmMicrophoneMock).toHaveBeenNthCalledWith(
      2,
      expect.objectContaining({
        provider: 'asterisk_analog',
        inboxId: 4593,
        sessionKey: 'sip_profile:41',
        sipProfileId: 41,
      })
    );
    expect(dispatch).toHaveBeenCalledWith('contacts/initiateCall', {
      contactId: 2179,
      inboxId: 4593,
    });
  });

  it('does not navigate when the current chat already belongs to the contact', async () => {
    const { wrapper } = mountComponent({
      selectedChat: {
        id: 25,
        contact_id: 2179,
      },
    });

    await wrapper.find('button').trigger('click');
    await flushPromises();

    expect(routerPushMock).not.toHaveBeenCalled();
  });

  it('does not initiate a Janus SIP outbound call when the webphone is unavailable', async () => {
    const { dispatchMock, wrapper } = mountComponent();
    initializeDeviceMock.mockResolvedValue({
      provider: 'sipuni',
      callingSupported: false,
      registered: false,
    });

    await wrapper.find('button').trigger('click');
    await flushPromises();

    expect(dispatchMock).not.toHaveBeenCalled();
    expect(stopMicrophonePrewarmMock).toHaveBeenCalledWith(
      expect.objectContaining({ provider: 'sipuni', inboxId: 4593 })
    );
    expect(alertMock).toHaveBeenCalledWith(
      'CONVERSATION.VOICE_WIDGET.BROWSER_CALLING_UNAVAILABLE'
    );
  });

  it('says the phone is open elsewhere and points to the refresh button', async () => {
    const { dispatchMock, wrapper } = mountComponent();
    initializeDeviceMock.mockResolvedValue({
      provider: 'sipuni',
      callingSupported: false,
      registered: false,
      reason: 'sip_profile_registration_lease_owned_by_another_tab',
    });

    await wrapper.find('button').trigger('click');
    await flushPromises();

    expect(dispatchMock).not.toHaveBeenCalled();
    // A call never takes the line over by itself: only the refresh button does.
    expect(initializeDeviceMock).toHaveBeenCalledWith(4593, {
      native: true,
      claimOwnership: true,
      takeover: true,
    });
    expect(alertMock).toHaveBeenCalledWith(
      'CONVERSATION.VOICE_WIDGET.BROWSER_LINE_OPEN_ELSEWHERE'
    );
    expect(alertMock).not.toHaveBeenCalledWith(
      'CONVERSATION.VOICE_WIDGET.BROWSER_CALLING_UNAVAILABLE'
    );
  });

  it('shows the lease refusal when ownership changes during registration', async () => {
    const { wrapper, dispatchMock } = mountComponent();
    initializeDeviceMock.mockRejectedValueOnce(
      Object.assign(
        new Error('sip_profile_registration_lease_owned_by_another_tab'),
        { reason: 'sip_profile_registration_lease_owned_by_another_tab' }
      )
    );
    await wrapper.find('button').trigger('click');
    await flushPromises();

    expect(dispatchMock).not.toHaveBeenCalled();
    expect(alertMock).toHaveBeenCalledWith(
      'CONVERSATION.VOICE_WIDGET.BROWSER_LINE_OPEN_ELSEWHERE'
    );
    expect(stopMicrophonePrewarmMock).toHaveBeenCalled();
  });

  it('has the toast for a phone open elsewhere in every language', () => {
    const voiceWidget = locale => locale.CONVERSATION.VOICE_WIDGET;

    expect(voiceWidget(ruConversation).BROWSER_LINE_OPEN_ELSEWHERE).toBe(
      'Телефон открыт на другой вкладке или компьютере — нажмите ⟳, чтобы перенести его сюда'
    );
    [enConversation, kkConversation].forEach(locale => {
      expect(voiceWidget(locale).BROWSER_LINE_OPEN_ELSEWHERE).toContain('⟳');
    });
    [ruConversation, enConversation, kkConversation].forEach(locale => {
      expect(voiceWidget(locale).BROWSER_LINE_OPEN_ELSEWHERE).not.toBe(
        voiceWidget(locale).BROWSER_CALLING_UNAVAILABLE
      );
    });
    // The generic text stays for every other reason the phone is not ready.
    expect(voiceWidget(ruConversation).BROWSER_CALLING_UNAVAILABLE).toBe(
      'Телефон в браузере не готов. Проверьте подключение и повторите звонок.'
    );
  });

  it('does not initiate a Janus SIP outbound call when the microphone is unavailable', async () => {
    const { dispatchMock, wrapper } = mountComponent();
    prewarmMicrophoneMock.mockResolvedValue({
      provider: 'sipuni',
      prewarmed: false,
      reason: 'NotAllowedError',
    });

    await wrapper.find('button').trigger('click');
    await flushPromises();

    expect(dispatchMock).not.toHaveBeenCalled();
    expect(stopMicrophonePrewarmMock).toHaveBeenCalledWith(
      expect.objectContaining({ provider: 'sipuni', inboxId: 4593 })
    );
    expect(alertMock).toHaveBeenCalledWith(
      'CONVERSATION.VOICE_WIDGET.BROWSER_MICROPHONE_UNAVAILABLE'
    );
  });

  it('keeps the generic message when the phone itself is not ready, even if the microphone is also blocked', async () => {
    const { dispatchMock, wrapper } = mountComponent();
    initializeDeviceMock.mockResolvedValue({
      provider: 'sipuni',
      callingSupported: true,
      registered: false,
    });
    prewarmMicrophoneMock.mockResolvedValue({
      provider: 'sipuni',
      prewarmed: false,
      reason: 'NotAllowedError',
    });

    await wrapper.find('button').trigger('click');
    await flushPromises();

    expect(dispatchMock).not.toHaveBeenCalled();
    expect(alertMock).toHaveBeenCalledWith(
      'CONVERSATION.VOICE_WIDGET.BROWSER_CALLING_UNAVAILABLE'
    );
  });

  it('waits for the phone to register again before giving up on a call-back', async () => {
    const { dispatchMock, wrapper } = mountComponent();
    initializeDeviceMock.mockResolvedValue({
      provider: 'sipuni',
      callingSupported: true,
      registered: false,
      sessionKey: 'sip_profile:77',
    });
    waitForRegistrationMock.mockResolvedValue({
      provider: 'sipuni',
      callingSupported: true,
      registered: true,
      sessionKey: 'sip_profile:77',
    });

    await wrapper.find('button').trigger('click');
    await flushPromises();

    expect(waitForRegistrationMock).toHaveBeenCalledWith(
      expect.objectContaining({
        provider: 'sipuni',
        inboxId: 4593,
        sessionKey: 'sip_profile:77',
      })
    );
    expect(dispatchMock).toHaveBeenCalledWith(
      'contacts/initiateCall',
      expect.objectContaining({ contactId: 2179 })
    );
    expect(alertMock).not.toHaveBeenCalledWith(
      'CONVERSATION.VOICE_WIDGET.BROWSER_CALLING_UNAVAILABLE'
    );
  });

  it('does not wait for a phone that cannot call at all', async () => {
    const { wrapper } = mountComponent();
    initializeDeviceMock.mockResolvedValue({
      provider: 'sipuni',
      callingSupported: false,
      registered: false,
    });

    await wrapper.find('button').trigger('click');
    await flushPromises();

    expect(waitForRegistrationMock).not.toHaveBeenCalled();
  });

  it('does not start a call-back while an incoming call rings in this browser', async () => {
    const { dispatchMock, wrapper } = mountComponent();
    hasIncomingCallRingingMock.mockReturnValue(true);

    await wrapper.find('button').trigger('click');
    await flushPromises();

    expect(initializeDeviceMock).not.toHaveBeenCalled();
    expect(dispatchMock).not.toHaveBeenCalled();
    expect(alertMock).toHaveBeenCalledWith(
      'CONVERSATION.VOICE_WIDGET.BROWSER_INCOMING_CALL_RINGING'
    );
  });

  it('initiates a Janus SIP outbound call when the selected inbox uses an external SIP profile', async () => {
    initializeDeviceMock.mockResolvedValue({
      provider: 'sipuni',
      callingSupported: false,
      browserJoinSupported: false,
      registered: false,
    });
    prewarmMicrophoneMock.mockResolvedValue({
      provider: 'sipuni',
      prewarmed: false,
      reason: 'NotAllowedError',
    });
    const dispatch = vi.fn().mockResolvedValue({
      call_sid: 'call-ref-external',
      conversation_id: 628,
      browser_join_supported: false,
    });
    const { wrapper } = mountComponent({ dispatch });

    await wrapper.find('button').trigger('click');
    await flushPromises();

    expect(dispatch).toHaveBeenCalledWith('contacts/initiateCall', {
      contactId: 2179,
      inboxId: 4593,
    });
    expect(stopMicrophonePrewarmMock).toHaveBeenCalledWith(
      expect.objectContaining({ provider: 'sipuni', inboxId: 4593 })
    );
    expect(useCallsStore().calls).toEqual([
      expect.objectContaining({
        callSid: 'call-ref-external',
        browserJoinSupported: false,
      }),
    ]);
    expect(alertMock).toHaveBeenCalledWith('CONTACT_PANEL.CALL_INITIATED');
  });

  it('does not prewarm webphone for non-Janus SIP voice inboxes', async () => {
    const { dispatchMock, wrapper } = mountComponent({
      inboxes: [voiceInbox({ id: 4674, provider: 'twilio' })],
    });

    await wrapper.find('button').trigger('click');
    await flushPromises();

    expect(initializeDeviceMock).not.toHaveBeenCalled();
    expect(prewarmMicrophoneMock).not.toHaveBeenCalled();
    expect(dispatchMock).toHaveBeenCalledWith('contacts/initiateCall', {
      contactId: 2179,
      inboxId: 4674,
    });
  });

  it('uses the requested voice inbox when inboxId is provided', async () => {
    const { dispatchMock, wrapper } = mountComponent({
      inboxes: [voiceInbox({ id: 4593 }), voiceInbox({ id: 4674 })],
      props: { inboxId: 4674 },
    });

    await wrapper.find('button').trigger('click');
    await flushPromises();

    expect(dispatchMock).toHaveBeenCalledWith('contacts/initiateCall', {
      contactId: 2179,
      inboxId: 4674,
    });
  });

  it('waits for the inbox type before using an explicit unhydrated inboxId', async () => {
    const { dispatchMock, wrapper } = mountComponent({
      inboxes: [],
      props: { inboxId: 4593 },
    });
    expect(wrapper.find('button').exists()).toBe(false);
    await wrapper.vm.onClick();
    expect(dispatchMock).not.toHaveBeenCalled();
  });

  it('does not navigate when the initiated call belongs to the currently open conversation', async () => {
    routeParamsMock.conversation_id = 627;
    const { wrapper } = mountComponent();

    await wrapper.find('button').trigger('click');
    await flushPromises();

    expect(routerPushMock).not.toHaveBeenCalled();
  });

  it('keeps the current page when an outbound call starts', async () => {
    const dispatch = vi.fn().mockResolvedValue({
      call_sid: 'call-ref-thread',
      conversation_id: 627,
      communication_thread_id: 72,
    });
    const { wrapper } = mountComponent({ dispatch });

    await wrapper.find('button').trigger('click');
    await flushPromises();

    expect(routerPushMock).not.toHaveBeenCalled();
  });

  it('does not downgrade from a communication thread to a concrete inbox conversation', async () => {
    routeMock.name = 'communication_thread_conversation';
    routeParamsMock.communication_thread_id = 25;
    const dispatch = vi.fn().mockResolvedValue({
      call_sid: 'call-ref-thread',
      conversation_id: 724,
    });
    const { wrapper } = mountComponent({ dispatch });

    await wrapper.find('button').trigger('click');
    await flushPromises();

    expect(routerPushMock).not.toHaveBeenCalled();
  });

  it('does not navigate when the initiated call returns the current communication thread', async () => {
    routeMock.name = 'communication_thread_conversation';
    routeParamsMock.communication_thread_id = 25;
    const dispatch = vi.fn().mockResolvedValue({
      call_sid: 'call-ref-thread',
      conversation_id: 724,
      communication_thread_id: 25,
    });
    const { wrapper } = mountComponent({ dispatch });

    await wrapper.find('button').trigger('click');
    await flushPromises();

    expect(routerPushMock).not.toHaveBeenCalled();
  });

  it('does not start a call when disabled', async () => {
    const { dispatchMock, wrapper } = mountComponent({
      props: { disabled: true },
    });

    await wrapper.find('button').trigger('click');
    await flushPromises();

    expect(dispatchMock).not.toHaveBeenCalled();
  });

  it('dials only an exact existing contact when searching by number', async () => {
    contactSearchMock.mockResolvedValue({
      data: {
        payload: [
          { id: 71, phone_number: '+77779999999' },
          { id: 72, phone_number: '+77771234567' },
        ],
      },
    });
    const { dispatchMock, wrapper } = mountComponent({
      props: { contactId: null, phone: '+77771234567' },
    });

    await wrapper.find('button').trigger('click');
    await flushPromises();

    expect(contactSearchMock).toHaveBeenCalledWith('77771234567', 1);
    expect(dispatchMock).toHaveBeenCalledWith('contacts/initiateCall', {
      contactId: 72,
      inboxId: 4593,
    });
    expect(dispatchMock).not.toHaveBeenCalledWith(
      'contacts/create',
      expect.anything()
    );
  });

  it('creates a contact for an unknown number before initiating a call', async () => {
    const dispatch = vi.fn(async action => {
      if (action === 'contacts/create') return { id: 73 };
      return { call_sid: 'call-ref-2', conversation_id: 627 };
    });
    const { wrapper } = mountComponent({
      dispatch,
      props: { contactId: null, phone: '+77771234567' },
    });

    await wrapper.find('button').trigger('click');
    await flushPromises();

    expect(dispatch).toHaveBeenCalledWith('contacts/create', {
      name: '+77771234567',
      phoneNumber: '+77771234567',
    });
    expect(dispatch).toHaveBeenCalledWith('contacts/initiateCall', {
      contactId: 73,
      inboxId: 4593,
    });
  });

  it('does not dial an invalid quick-dial number', async () => {
    const { dispatchMock, wrapper } = mountComponent({
      props: { contactId: null, phone: '123#' },
    });
    await wrapper.find('button').trigger('click');
    await flushPromises();

    expect(contactSearchMock).not.toHaveBeenCalled();
    expect(dispatchMock).not.toHaveBeenCalled();
    expect(alertMock).toHaveBeenCalledWith('PHONE_WIDGET.INVALID_NUMBER');
  });

  it('reuses the +7 contact when dialing the equivalent KZ trunk number', async () => {
    contactSearchMock.mockResolvedValue({
      data: { payload: [{ id: 74, phone_number: '+77771234567' }] },
    });
    const { dispatchMock, wrapper } = mountComponent({
      props: { contactId: null, phone: '87771234567' },
    });

    await wrapper.find('button').trigger('click');
    await flushPromises();

    expect(contactSearchMock).toHaveBeenCalledWith('77771234567', 1);
    expect(dispatchMock).toHaveBeenCalledWith('contacts/initiateCall', {
      contactId: 74,
      inboxId: 4593,
    });
    expect(dispatchMock).not.toHaveBeenCalledWith(
      'contacts/create',
      expect.anything()
    );
  });

  it('creates an E.164 contact for a national number without plus', async () => {
    const dispatch = vi.fn(async action => {
      if (action === 'contacts/create') return { id: 75 };
      return { call_sid: 'call-ref-3', conversation_id: 627 };
    });
    const { wrapper } = mountComponent({
      dispatch,
      props: { contactId: null, phone: '77712345678' },
    });

    await wrapper.find('button').trigger('click');
    await flushPromises();

    expect(dispatch).toHaveBeenCalledWith('contacts/create', {
      name: '+77712345678',
      phoneNumber: '+77712345678',
    });
    expect(dispatch).toHaveBeenCalledWith('contacts/initiateCall', {
      contactId: 75,
      inboxId: 4593,
    });
  });

  it('searches every page before creating a contact', async () => {
    contactSearchMock
      .mockResolvedValueOnce({
        data: {
          payload: [{ id: 76, phone_number: '+77771239999' }],
          meta: { has_more: true },
        },
      })
      .mockResolvedValueOnce({
        data: {
          payload: [{ id: 77, phone_number: '+77771234567' }],
          meta: { has_more: false },
        },
      });
    const { dispatchMock, wrapper } = mountComponent({
      props: { contactId: null, phone: '+77771234567' },
    });

    await wrapper.find('button').trigger('click');
    await flushPromises();

    expect(contactSearchMock).toHaveBeenNthCalledWith(1, '77771234567', 1);
    expect(contactSearchMock).toHaveBeenNthCalledWith(2, '77771234567', 2);
    expect(dispatchMock).toHaveBeenCalledWith('contacts/initiateCall', {
      contactId: 77,
      inboxId: 4593,
    });
    expect(dispatchMock).not.toHaveBeenCalledWith(
      'contacts/create',
      expect.anything()
    );
  });

  it('never creates a duplicate if search remains incomplete', async () => {
    contactSearchMock.mockResolvedValue({
      data: { payload: [], meta: { has_more: true } },
    });
    const { dispatchMock, wrapper } = mountComponent({
      props: { contactId: null, phone: '+77771234567' },
    });

    await wrapper.find('button').trigger('click');
    await flushPromises();

    expect(contactSearchMock).toHaveBeenCalledTimes(20);
    expect(dispatchMock).not.toHaveBeenCalled();
    expect(alertMock).toHaveBeenCalledWith(
      'PHONE_WIDGET.CONTACT_LOOKUP_INCOMPLETE'
    );
  });

  it('shows the phone widget from the click until the call is in the calls store', async () => {
    const phoneWidgetStore = usePhoneWidgetStore();
    let finishInitiate;
    const dispatch = vi.fn().mockImplementation(
      () =>
        new Promise(resolve => {
          finishInitiate = resolve;
        })
    );
    const { wrapper } = mountComponent({ dispatch });

    wrapper.get('button').trigger('click');
    await flushPromises();
    expect(phoneWidgetStore.preparingOutboundCalls).toBe(1);

    finishInitiate({ call_sid: 'call-ref-1', conversation_id: 627 });
    await flushPromises();

    expect(phoneWidgetStore.preparingOutboundCalls).toBe(0);
    expect(
      useCallsStore().calls.some(call => call.callSid === 'call-ref-1')
    ).toBe(true);
  });

  it('stops forcing the phone widget open when the call cannot start', async () => {
    const phoneWidgetStore = usePhoneWidgetStore();
    const dispatch = vi.fn().mockRejectedValue(new Error('call failed'));
    const { wrapper } = mountComponent({ dispatch });

    await wrapper.get('button').trigger('click');
    await flushPromises();

    expect(phoneWidgetStore.preparingOutboundCalls).toBe(0);
  });

  it('sorts the selected phone widget line first in the multi-inbox picker and shows live status and provider badges', async () => {
    const phoneWidgetStore = usePhoneWidgetStore();
    phoneWidgetStore.setSelectedInboxId(4674);
    phoneWidgetStore.publishSipState({
      available: true,
      status: 'ready',
      linesStatusById: {
        4593: 'error',
        4674: 'ready',
      },
    });
    const openDialogMock = vi.fn();
    const closeDialogMock = vi.fn();
    const { dispatchMock, wrapper } = mountComponent({
      inboxes: [
        voiceInbox({
          id: 4593,
          name: 'Sipuni Основной',
          provider: 'sipuni',
          phone_number: '+77172705175',
        }),
        voiceInbox({
          id: 4674,
          name: 'Wazo Астана',
          provider: 'wazo',
          phone_number: '+77172999888',
        }),
      ],
      stubs: {
        Dialog: {
          template: '<div data-testid="voice-inbox-dialog"><slot /></div>',
          methods: { open: openDialogMock, close: closeDialogMock },
        },
      },
    });

    const options = wrapper.findAll(
      '[data-testid="voice-inbox-picker-option"]'
    );
    expect(options).toHaveLength(2);
    expect(options[0].attributes('data-inbox-id')).toBe('4674');
    expect(options[0].attributes('data-selected')).toBe('true');
    expect(options[0].attributes('data-line-status')).toBe('ready');
    expect(
      options[0].get('[data-testid="voice-inbox-picker-status-dot"]').classes()
    ).toContain('bg-n-teal-9');
    expect(
      options[0].get('[data-testid="voice-inbox-picker-provider"]').text()
    ).toBe('Wazo / Asterisk');
    expect(
      options[0]
        .find('[data-testid="voice-inbox-picker-selected-badge"]')
        .exists()
    ).toBe(true);

    expect(options[1].attributes('data-inbox-id')).toBe('4593');
    expect(options[1].attributes('data-selected')).toBe('false');
    expect(options[1].attributes('data-line-status')).toBe('error');
    expect(
      options[1].get('[data-testid="voice-inbox-picker-status-dot"]').classes()
    ).toContain('bg-n-ruby-9');
    expect(
      options[1].get('[data-testid="voice-inbox-picker-provider"]').text()
    ).toBe('Sipuni');

    await options[1].trigger('click');
    await flushPromises();

    expect(closeDialogMock).toHaveBeenCalledOnce();
    expect(phoneWidgetStore.selectedInboxId).toBe('4593');
    expect(dispatchMock).toHaveBeenCalledWith('contacts/initiateCall', {
      contactId: 2179,
      inboxId: 4593,
    });
  });

  it('displays the human-readable server message from ExceptionWithMessage instead of ERROR_WITH_MESSAGE', async () => {
    const { dispatchMock, wrapper } = mountComponent();
    dispatchMock.mockRejectedValueOnce(
      new ExceptionWithMessage('Не удалось запустить звонок: проверьте номер')
    );

    await wrapper.find('button').trigger('click');
    await flushPromises();

    expect(alertMock).toHaveBeenCalledWith(
      'Не удалось запустить звонок: проверьте номер'
    );
    expect(alertMock).not.toHaveBeenCalledWith('ERROR_WITH_MESSAGE');
  });

  it('falls back to CONTACT_PANEL.CALL_FAILED when ExceptionWithMessage carries empty data', async () => {
    const { dispatchMock, wrapper } = mountComponent();
    dispatchMock.mockRejectedValueOnce(new ExceptionWithMessage('   '));

    await wrapper.find('button').trigger('click');
    await flushPromises();

    expect(alertMock).toHaveBeenCalledWith('CONTACT_PANEL.CALL_FAILED');
    expect(alertMock).not.toHaveBeenCalledWith('ERROR_WITH_MESSAGE');
  });

  it('transparently reconnects once on a stale Janus handle error and continues the call', async () => {
    const { dispatchMock, wrapper } = mountComponent({
      inboxes: [
        voiceInbox({
          id: 4593,
          name: 'Beeline CloudPBX',
          provider: 'beeline',
          phone_number: '+77010000001',
        }),
      ],
    });
    initializeDeviceMock
      .mockRejectedValueOnce(
        new Error(
          '458 No such handle 3022274941122026 in session 8500181207185086'
        )
      )
      .mockResolvedValueOnce({
        provider: 'beeline',
        callingSupported: true,
        registered: false,
        sessionKey: 'sip_profile:145',
      });
    waitForRegistrationMock.mockResolvedValueOnce({
      provider: 'beeline',
      callingSupported: true,
      registered: true,
      sessionKey: 'sip_profile:145',
    });

    await wrapper.find('button').trigger('click');
    await flushPromises();

    expect(initializeDeviceMock).toHaveBeenCalledTimes(2);
    expect(initializeDeviceMock).toHaveBeenNthCalledWith(1, 4593, {
      native: true,
      claimOwnership: true,
      takeover: true,
    });
    expect(initializeDeviceMock).toHaveBeenNthCalledWith(2, 4593, {
      native: true,
      claimOwnership: true,
      takeover: true,
    });
    expect(waitForRegistrationMock).toHaveBeenCalledWith(
      expect.objectContaining({
        provider: 'beeline',
        inboxId: 4593,
        sessionKey: 'sip_profile:145',
      })
    );
    expect(dispatchMock).toHaveBeenCalledWith('contacts/initiateCall', {
      contactId: 2179,
      inboxId: 4593,
    });
    expect(alertMock).not.toHaveBeenCalledWith(
      'CONVERSATION.VOICE_WIDGET.BROWSER_CALLING_UNAVAILABLE'
    );
  });

  it('stops after exactly one transparent reconnect attempt when Janus remains unavailable', async () => {
    const { dispatchMock, wrapper } = mountComponent({
      inboxes: [
        voiceInbox({
          id: 4593,
          name: 'Beeline CloudPBX',
          provider: 'beeline',
          phone_number: '+77010000001',
        }),
      ],
    });
    initializeDeviceMock
      .mockRejectedValueOnce(new Error('458 No such handle'))
      .mockRejectedValueOnce(new Error('458 No such handle'));

    await wrapper.find('button').trigger('click');
    await flushPromises();

    expect(initializeDeviceMock).toHaveBeenCalledTimes(2);
    expect(dispatchMock).not.toHaveBeenCalled();
    expect(alertMock).toHaveBeenCalledWith(
      'CONVERSATION.VOICE_WIDGET.BROWSER_CALLING_UNAVAILABLE'
    );
  });

  it.each([
    [
      'SIP 401',
      () =>
        initializeDeviceMock.mockRejectedValueOnce(
          Object.assign(new Error('401 Unauthorized'), {
            sipCode: 401,
            sipReason: 'Unauthorized',
          })
        ),
      'CONVERSATION.VOICE_WIDGET.BROWSER_CALLING_UNAVAILABLE',
    ],
    [
      'SIP 403',
      () =>
        initializeDeviceMock.mockRejectedValueOnce(
          Object.assign(new Error('403 Forbidden'), {
            sipCode: 403,
            sipReason: 'Forbidden',
          })
        ),
      'CONVERSATION.VOICE_WIDGET.BROWSER_CALLING_UNAVAILABLE',
    ],
    [
      'SIP 407',
      () =>
        initializeDeviceMock.mockRejectedValueOnce(
          Object.assign(new Error('407 Proxy Authentication Required'), {
            sipCode: 407,
            sipReason: 'Proxy Authentication Required',
          })
        ),
      'CONVERSATION.VOICE_WIDGET.BROWSER_CALLING_UNAVAILABLE',
    ],
    [
      'HTTP 403',
      () =>
        initializeDeviceMock.mockRejectedValueOnce(
          Object.assign(new Error('Request failed with status code 403'), {
            response: { status: 403 },
          })
        ),
      'CONVERSATION.VOICE_WIDGET.BROWSER_CALLING_UNAVAILABLE',
    ],
    [
      'isLineOpenElsewhere error',
      () =>
        initializeDeviceMock.mockRejectedValueOnce(
          Object.assign(
            new Error('sip_profile_registration_lease_owned_by_another_tab'),
            { reason: 'sip_profile_registration_lease_owned_by_another_tab' }
          )
        ),
      'CONVERSATION.VOICE_WIDGET.BROWSER_LINE_OPEN_ELSEWHERE',
    ],
    [
      'takeoverRefused error',
      () =>
        initializeDeviceMock.mockRejectedValueOnce(
          Object.assign(new Error('Takeover refused'), {
            takeoverRefused: 'call_in_progress',
          })
        ),
      'CONVERSATION.VOICE_WIDGET.BROWSER_CALLING_UNAVAILABLE',
    ],
    [
      'takeoverRefused session',
      () =>
        initializeDeviceMock.mockResolvedValueOnce({
          provider: 'beeline',
          callingSupported: false,
          registered: false,
          takeoverRefused: 'call_in_progress',
        }),
      'CONVERSATION.VOICE_WIDGET.BROWSER_CALLING_UNAVAILABLE',
    ],
    [
      'webphone_owner_tab_busy error',
      () =>
        initializeDeviceMock.mockRejectedValueOnce(
          Object.assign(new Error('webphone_owner_tab_busy'), {
            reason: 'webphone_owner_tab_busy',
          })
        ),
      'CONVERSATION.VOICE_WIDGET.BROWSER_CALLING_UNAVAILABLE',
    ],
    [
      'webphone_owner_tab_busy session',
      () =>
        initializeDeviceMock.mockResolvedValueOnce({
          provider: 'beeline',
          callingSupported: false,
          registered: false,
          reason: 'webphone_owner_tab_busy',
        }),
      'CONVERSATION.VOICE_WIDGET.BROWSER_CALLING_UNAVAILABLE',
    ],
  ])(
    'calls initializeDevice exactly once without pre-call retry on %s',
    async (_caseLabel, setupFailure, expectedAlert) => {
      const { dispatchMock, wrapper } = mountComponent({
        inboxes: [
          voiceInbox({
            id: 4593,
            name: 'Beeline CloudPBX',
            provider: 'beeline',
            phone_number: '+77010000001',
          }),
        ],
      });
      setupFailure();

      await wrapper.find('button').trigger('click');
      await flushPromises();

      expect(initializeDeviceMock).toHaveBeenCalledTimes(1);
      expect(dispatchMock).not.toHaveBeenCalled();
      expect(alertMock).toHaveBeenCalledWith(expectedAlert);
    }
  );
});

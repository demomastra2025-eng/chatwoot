import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { createPinia, setActivePinia } from 'pinia';
import { createApp } from 'vue';

const {
  addEventListenerMock,
  answerAiIncomingCallMock,
  bindCurrentCallReferenceMock,
  bootstrapIncomingSupportMock,
  destroyDeviceMock,
  endClientCallMock,
  getSessionMock,
  hasPendingIncomingCallMock,
  initializeDeviceMock,
  joinClientCallMock,
  waitForPendingIncomingCallMock,
  removeEventListenerMock,
  rejectBackendCallMock,
  reportBrowserSipAnsweredMock,
  reportBrowserSipIncomingMock,
  rejectClientCallMock,
  routeMock,
  inboxGetterMock,
  selectedChatMock,
  conversationByIdGetterMock,
  supportsBrowserCallingMock,
} = vi.hoisted(() => ({
  addEventListenerMock: vi.fn(),
  answerAiIncomingCallMock: vi.fn(),
  bindCurrentCallReferenceMock: vi.fn(),
  bootstrapIncomingSupportMock: vi.fn(),
  destroyDeviceMock: vi.fn(),
  endClientCallMock: vi.fn(),
  getSessionMock: vi.fn(),
  hasPendingIncomingCallMock: vi.fn(),
  initializeDeviceMock: vi.fn(),
  joinClientCallMock: vi.fn(),
  waitForPendingIncomingCallMock: vi.fn(),
  removeEventListenerMock: vi.fn(),
  rejectBackendCallMock: vi.fn(),
  reportBrowserSipAnsweredMock: vi.fn(),
  reportBrowserSipIncomingMock: vi.fn(),
  rejectClientCallMock: vi.fn(),
  routeMock: { params: {} },
  inboxGetterMock: vi.fn(),
  selectedChatMock: { value: {} },
  conversationByIdGetterMock: vi.fn(),
  supportsBrowserCallingMock: vi.fn(),
}));

vi.mock('vue-router', () => ({
  useRoute: () => routeMock,
}));

vi.mock('vuex', () => ({
  useStore: () => ({
    getters: {
      'inboxes/getInbox': inboxGetterMock,
      get getSelectedChat() {
        return selectedChatMock.value;
      },
      getConversationById: conversationByIdGetterMock,
    },
  }),
}));

vi.mock('dashboard/api/channel/voice/voiceAPIClient', () => ({
  default: {
    claimIncomingCall: vi.fn().mockResolvedValue({ claimed: true }),
    joinConference: vi.fn(),
    leaveConference: vi.fn(),
    rejectIncomingCall: rejectBackendCallMock,
    reportBrowserSipAnswered: reportBrowserSipAnsweredMock,
    reportBrowserSipIncoming: reportBrowserSipIncomingMock,
  },
}));

vi.mock('dashboard/api/channel/voice/webphoneClient', () => ({
  default: {
    addEventListener: addEventListenerMock,
    answerAiIncomingCall: answerAiIncomingCallMock,
    bindCurrentCallReference: bindCurrentCallReferenceMock,
    bootstrapIncomingSupport: bootstrapIncomingSupportMock,
    destroyDevice: destroyDeviceMock,
    endClientCall: endClientCallMock,
    getSession: getSessionMock,
    hasPendingIncomingCall: hasPendingIncomingCallMock,
    initializeDevice: initializeDeviceMock,
    joinClientCall: joinClientCallMock,
    waitForPendingIncomingCall: waitForPendingIncomingCallMock,
    rejectIncomingCall: rejectClientCallMock,
    removeEventListener: removeEventListenerMock,
    supportsBrowserCalling: supportsBrowserCallingMock,
  },
}));

import VoiceAPI from 'dashboard/api/channel/voice/voiceAPIClient';
import { useCallsStore } from 'dashboard/stores/calls';
import { BUS_EVENTS } from 'shared/constants/busEvents';
import { emitter } from 'shared/helpers/mitt';
import { useCallSession } from './useCallSession';

let mountedApps = [];

const mountUseCallSession = () => {
  let composable;
  const app = createApp({
    setup() {
      composable = useCallSession();
      return () => null;
    },
  });
  const element = document.createElement('div');
  document.body.appendChild(element);
  app.mount(element);
  mountedApps.push({ app, element });
  return composable;
};

describe('useCallSession', () => {
  beforeEach(() => {
    setActivePinia(createPinia());
    vi.clearAllMocks();
    routeMock.params = {};
    selectedChatMock.value = {};
    inboxGetterMock.mockReturnValue(null);
    conversationByIdGetterMock.mockReturnValue(null);
    bootstrapIncomingSupportMock.mockResolvedValue({ provider: 'sipuni' });
    reportBrowserSipAnsweredMock.mockResolvedValue({ answered: true });
    destroyDeviceMock.mockResolvedValue({ provider: 'sipuni' });
    initializeDeviceMock.mockResolvedValue({
      provider: 'sipuni',
      callingSupported: true,
    });
    joinClientCallMock.mockResolvedValue({
      provider: 'sipuni',
      answered: true,
    });
    waitForPendingIncomingCallMock.mockResolvedValue({
      callRef: 'raw-janus-call-id',
    });
    rejectBackendCallMock.mockResolvedValue({ status: 'rejected' });
    reportBrowserSipIncomingMock.mockResolvedValue({
      callSid: 'binotel:janus:call-1',
      status: 'ringing',
      provider: 'binotel',
      inbox_id: 4770,
      call_direction: 'inbound',
      from_number: '+77475318623',
      operator_candidates: [{ sip_profile_id: 40, user_id: 179 }],
      operator_internal_extension: '901',
      sip_profile_id: 40,
      janus_call_ref: 'raw-janus-call-id',
      janus_session_key: 'sip_profile:40',
    });
    rejectClientCallMock.mockResolvedValue({
      provider: 'sipuni',
      declined: true,
    });
    hasPendingIncomingCallMock.mockReturnValue(false);
    getSessionMock.mockReturnValue(null);
    answerAiIncomingCallMock.mockResolvedValue({
      provider: 'sipuni',
      answered: true,
    });
    supportsBrowserCallingMock.mockReturnValue(true);
    VoiceAPI.claimIncomingCall.mockResolvedValue({ claimed: true });
  });

  afterEach(() => {
    mountedApps.forEach(({ app, element }) => {
      app.unmount();
      element.remove();
    });
    mountedApps = [];
    vi.useRealTimers();
  });

  it('retries browser calling bootstrap after a transient failure', async () => {
    vi.useFakeTimers();
    const consoleErrorSpy = vi
      .spyOn(console, 'error')
      .mockImplementation(() => {});
    bootstrapIncomingSupportMock
      .mockRejectedValueOnce(new Error('bridge unavailable'))
      .mockResolvedValueOnce({ provider: 'sipuni' });

    mountUseCallSession();
    await Promise.resolve();

    expect(bootstrapIncomingSupportMock).toHaveBeenCalled();

    await vi.advanceTimersByTimeAsync(10_000);

    expect(bootstrapIncomingSupportMock).toHaveBeenCalledTimes(2);
    consoleErrorSpy.mockRestore();
  });

  it('retries a bootstrap the SIP provider rejected only once a minute', async () => {
    vi.useFakeTimers();
    const consoleErrorSpy = vi
      .spyOn(console, 'error')
      .mockImplementation(() => {});
    routeMock.params = { inbox_id: '5245' };
    inboxGetterMock.mockReturnValue({ id: 5245, provider: 'asterisk_analog' });
    initializeDeviceMock.mockRejectedValue(
      Object.assign(new Error('403 Forbidden'), { sipCode: 403 })
    );

    mountUseCallSession();
    await vi.advanceTimersByTimeAsync(0);
    const attempts = initializeDeviceMock.mock.calls.length;
    expect(attempts).toBeGreaterThan(0);

    // A transient failure retries after 10 s; a rejected line does not.
    await vi.advanceTimersByTimeAsync(59_000);
    expect(initializeDeviceMock).toHaveBeenCalledTimes(attempts);

    await vi.advanceTimersByTimeAsync(1_000);
    expect(initializeDeviceMock).toHaveBeenCalledTimes(attempts + 1);
    consoleErrorSpy.mockRestore();
  });

  it('bootstraps browser calling for the active voice inbox route', async () => {
    routeMock.params = { inbox_id: '4696' };
    inboxGetterMock.mockReturnValue({ id: 4696, provider: 'sipuni' });

    mountUseCallSession();
    await Promise.resolve();

    expect(bootstrapIncomingSupportMock).not.toHaveBeenCalled();
    expect(initializeDeviceMock).toHaveBeenCalledWith(4696, { native: true });
  });

  it('keeps a healthy browser SIP registration intact while the dashboard remains open', async () => {
    vi.useFakeTimers();
    mountUseCallSession();
    await Promise.resolve();

    const initialBootstrapCalls =
      bootstrapIncomingSupportMock.mock.calls.length;

    await vi.advanceTimersByTimeAsync(300_000);
    await Promise.resolve();
    await Promise.resolve();

    expect(bootstrapIncomingSupportMock).toHaveBeenCalledTimes(
      initialBootstrapCalls
    );
    expect(destroyDeviceMock).not.toHaveBeenCalled();
  });

  it('refreshes browser SIP registration from realtime config events when idle', async () => {
    inboxGetterMock.mockReturnValue({ id: 4776, provider: 'sipuni' });
    mountUseCallSession();
    await Promise.resolve();
    const initialDestroyCalls = destroyDeviceMock.mock.calls.length;

    emitter.emit(BUS_EVENTS.TELEPHONY_WEBPHONE_CONFIG_CHANGED, {
      account_id: 530,
      provider: 'sipuni',
      inbox_id: 4776,
      sip_profile_ids: [48],
    });
    await Promise.resolve();
    await Promise.resolve();
    await Promise.resolve();
    await Promise.resolve();

    expect(destroyDeviceMock.mock.calls.length).toBeGreaterThan(
      initialDestroyCalls
    );
    expect(destroyDeviceMock.mock.calls.at(-1)?.[0]).toEqual(
      expect.objectContaining({
        provider: 'sipuni',
        inboxId: 4776,
        sipProfileId: null,
        sessionKey: null,
      })
    );
    expect(initializeDeviceMock).toHaveBeenCalledWith(4776, { native: true });
  });

  it('coalesces an identical config event received during an in-flight refresh', async () => {
    let resolveFirstRefresh;
    const firstRefresh = new Promise(resolve => {
      resolveFirstRefresh = resolve;
    });
    inboxGetterMock.mockReturnValue({ id: 4776, provider: 'sipuni' });
    mountUseCallSession();
    await Promise.resolve();
    bootstrapIncomingSupportMock.mockImplementationOnce(() => firstRefresh);
    const initialDestroyCalls = destroyDeviceMock.mock.calls.length;
    const configEvent = {
      account_id: 530,
      provider: 'sipuni',
      inbox_id: 4776,
      sip_profile_ids: [48],
    };

    emitter.emit(BUS_EVENTS.TELEPHONY_WEBPHONE_CONFIG_CHANGED, configEvent);
    await Promise.resolve();
    await Promise.resolve();
    emitter.emit(BUS_EVENTS.TELEPHONY_WEBPHONE_CONFIG_CHANGED, configEvent);
    resolveFirstRefresh({ provider: 'sipuni' });
    await Promise.resolve();
    await Promise.resolve();
    await Promise.resolve();
    await Promise.resolve();

    expect(destroyDeviceMock.mock.calls.length).toBe(initialDestroyCalls + 1);
  });

  it('replays a newer config version received during an in-flight refresh', async () => {
    let resolveFirstRefresh;
    const firstRefresh = new Promise(resolve => {
      resolveFirstRefresh = resolve;
    });
    inboxGetterMock.mockReturnValue({ id: 4776, provider: 'sipuni' });
    mountUseCallSession();
    await Promise.resolve();
    bootstrapIncomingSupportMock.mockImplementationOnce(() => firstRefresh);
    const initialDestroyCalls = destroyDeviceMock.mock.calls.length;

    emitter.emit(BUS_EVENTS.TELEPHONY_WEBPHONE_CONFIG_CHANGED, {
      provider: 'sipuni',
      inbox_id: 4776,
      sip_profile_ids: [48],
      registration_config_version: 'version-1',
    });
    await Promise.resolve();
    await Promise.resolve();
    emitter.emit(BUS_EVENTS.TELEPHONY_WEBPHONE_CONFIG_CHANGED, {
      provider: 'sipuni',
      inbox_id: 4776,
      sip_profile_ids: [48],
      registration_config_version: 'version-2',
    });
    resolveFirstRefresh({ provider: 'sipuni' });
    await vi.waitFor(() => {
      expect(destroyDeviceMock.mock.calls.length).toBe(initialDestroyCalls + 2);
    });
  });

  it('defers browser SIP refresh while a call is active and applies it after the call ends', async () => {
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'sipuni:operator-call',
      provider: 'sipuni',
      inboxId: 4776,
      status: 'ringing',
      callDirection: 'inbound',
    });
    callsStore.setCallActive('sipuni:operator-call');
    inboxGetterMock.mockReturnValue({ id: 4776, provider: 'sipuni' });

    mountUseCallSession();
    await Promise.resolve();
    const initialDestroyCalls = destroyDeviceMock.mock.calls.length;

    emitter.emit(BUS_EVENTS.TELEPHONY_WEBPHONE_CONFIG_CHANGED, {
      account_id: 530,
      provider: 'sipuni',
      inbox_id: 4776,
      sip_profile_ids: [48],
    });
    await Promise.resolve();
    await Promise.resolve();

    expect(destroyDeviceMock.mock.calls.length).toBe(initialDestroyCalls);
    expect(bootstrapIncomingSupportMock).not.toHaveBeenCalled();

    callsStore.dismissCall('sipuni:operator-call');
    await Promise.resolve();
    await Promise.resolve();
    await Promise.resolve();
    await Promise.resolve();

    expect(destroyDeviceMock.mock.calls.length).toBeGreaterThan(
      initialDestroyCalls
    );
    expect(destroyDeviceMock.mock.calls.at(-1)?.[0]).toEqual(
      expect.objectContaining({
        provider: 'sipuni',
        inboxId: 4776,
        sipProfileId: null,
        sessionKey: null,
      })
    );
    expect(initializeDeviceMock).toHaveBeenCalledWith(4776, { native: true });
  });

  it('defers browser SIP refresh while an outbound call is still dialing', async () => {
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'sipuni:local:outbound-dialing',
      provider: 'sipuni',
      inboxId: 4776,
      status: 'created',
      callDirection: 'outbound',
      browserJoined: true,
      browserStartState: 'ringing',
    });
    inboxGetterMock.mockReturnValue({ id: 4776, provider: 'sipuni' });

    mountUseCallSession();
    await Promise.resolve();
    const initialDestroyCalls = destroyDeviceMock.mock.calls.length;

    emitter.emit(BUS_EVENTS.TELEPHONY_WEBPHONE_CONFIG_CHANGED, {
      account_id: 530,
      provider: 'sipuni',
      inbox_id: 4776,
      sip_profile_ids: [48],
    });
    await Promise.resolve();
    await Promise.resolve();

    expect(destroyDeviceMock.mock.calls.length).toBe(initialDestroyCalls);

    callsStore.dismissCall('sipuni:local:outbound-dialing');
    await Promise.resolve();
    await Promise.resolve();
    await Promise.resolve();
    await Promise.resolve();

    expect(destroyDeviceMock.mock.calls.length).toBeGreaterThan(
      initialDestroyCalls
    );
    expect(destroyDeviceMock.mock.calls.at(-1)?.[0]).toEqual(
      expect.objectContaining({
        provider: 'sipuni',
        inboxId: 4776,
      })
    );
  });

  it('does not re-bootstrap Janus when the dashboard mounts during outbound dialing', async () => {
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'sipuni:local:outbound-mount-dialing',
      provider: 'sipuni',
      inboxId: 4776,
      status: 'created',
      callDirection: 'outbound',
      browserJoined: true,
      browserStartState: 'calling',
    });
    routeMock.params = { inbox_id: '4776' };
    inboxGetterMock.mockReturnValue({ id: 4776, provider: 'sipuni' });

    mountUseCallSession();
    await Promise.resolve();
    await Promise.resolve();

    expect(bootstrapIncomingSupportMock).not.toHaveBeenCalled();
    expect(initializeDeviceMock).not.toHaveBeenCalled();

    callsStore.dismissCall('sipuni:local:outbound-mount-dialing');
    await Promise.resolve();
    await Promise.resolve();
    await Promise.resolve();
    await Promise.resolve();

    expect(bootstrapIncomingSupportMock).not.toHaveBeenCalled();
    expect(initializeDeviceMock).toHaveBeenCalledWith(4776, { native: true });
  });

  it('does not replace the Janus registration when a local incoming INVITE arrives', async () => {
    const callsStore = useCallsStore();
    mountUseCallSession();
    await Promise.resolve();
    await Promise.resolve();
    const initialBootstrapCalls =
      bootstrapIncomingSupportMock.mock.calls.length;
    const initialInitializeCalls = initializeDeviceMock.mock.calls.length;

    hasPendingIncomingCallMock.mockReturnValue(true);
    callsStore.addCall({
      callSid: 'sipuni:janus:51:incoming-registration-owner',
      janusCallRef: 'incoming-registration-owner',
      provider: 'sipuni',
      inboxId: 4778,
      sipProfileId: 51,
      status: 'ringing',
      callDirection: 'inbound',
    });
    await Promise.resolve();
    await Promise.resolve();

    expect(bootstrapIncomingSupportMock).toHaveBeenCalledTimes(
      initialBootstrapCalls
    );
    expect(initializeDeviceMock).toHaveBeenCalledTimes(initialInitializeCalls);
  });

  it('bootstraps browser calling for a Channel::Voice route inbox without provider metadata', async () => {
    routeMock.params = { inbox_id: '4704' };
    inboxGetterMock.mockReturnValue({
      id: 4704,
      channel_type: 'Channel::Voice',
    });

    mountUseCallSession();
    await Promise.resolve();

    expect(bootstrapIncomingSupportMock).not.toHaveBeenCalled();
    expect(initializeDeviceMock).toHaveBeenCalledWith(4704);
  });

  it('bootstraps a route inbox with the native token endpoint while inbox metadata is loading', async () => {
    routeMock.params = { inbox_id: '4698' };
    inboxGetterMock.mockReturnValue(null);

    mountUseCallSession();
    await Promise.resolve();

    expect(bootstrapIncomingSupportMock).not.toHaveBeenCalled();
    expect(initializeDeviceMock).toHaveBeenCalledWith(4698, { native: true });
  });

  it('bootstraps browser calling for an active communication thread voice channel', async () => {
    routeMock.params = { communication_thread_id: '1' };
    selectedChatMock.value = {
      id: 1,
      is_communication_thread: true,
      channels: [
        {
          channel: 'Channel::Voice',
          inbox_id: 4704,
        },
      ],
    };

    mountUseCallSession();
    await Promise.resolve();

    expect(bootstrapIncomingSupportMock).not.toHaveBeenCalled();
    expect(initializeDeviceMock).toHaveBeenCalledWith(4704);
  });

  it('reports native Binotel Janus incoming calls so the backend creates a call session', async () => {
    mountUseCallSession();
    await Promise.resolve();

    const incomingHandler = addEventListenerMock.mock.calls.find(
      ([eventName]) => eventName === 'call:incoming'
    )?.[1];
    await incomingHandler({
      detail: {
        provider: 'binotel',
        inboxId: 4770,
        sipProfileId: 40,
        registrationInstanceId: 'registration-40',
        registrationConfigVersion: 'version-40',
        sessionKey: 'sip_profile:40',
        janusSessionId: 'janus-session-40',
        janusHandleId: 'janus-handle-40',
        internalExtension: '901',
        callRef: 'raw-janus-call-id',
        from: 'sip:+77475318623@sip53.binotel.com',
      },
    });

    expect(reportBrowserSipIncomingMock).toHaveBeenCalledWith({
      provider: 'binotel',
      inbox_id: 4770,
      call_ref: 'raw-janus-call-id',
      from: 'sip:+77475318623@sip53.binotel.com',
      session_key: 'sip_profile:40',
      sip_profile_id: 40,
      registration_instance_id: 'registration-40',
      registration_config_version: 'version-40',
      janus_session_id: 'janus-session-40',
      janus_handle_id: 'janus-handle-40',
      internal_extension: '901',
    });
    expect(bindCurrentCallReferenceMock).toHaveBeenCalledWith({
      provider: 'binotel',
      inboxId: 4770,
      sessionKey: 'sip_profile:40',
      sipProfileId: 40,
      callRef: 'binotel:janus:call-1',
      janusCallRef: 'raw-janus-call-id',
    });
    expect(useCallsStore().calls).toEqual([
      expect.objectContaining({
        callSid: 'binotel:janus:call-1',
        provider: 'binotel',
        inboxId: 4770,
        callDirection: 'inbound',
        fromNumber: '+77475318623',
        operatorInternalExtension: '901',
        sipProfileId: 40,
      }),
    ]);
  });

  it('reports native Sipuni Janus incoming calls when no webhook call is tracked', async () => {
    reportBrowserSipIncomingMock.mockResolvedValueOnce({
      callSid: 'sipuni:janus:42:raw-sipuni-call-id',
      status: 'ringing',
      provider: 'sipuni',
      inbox_id: 4772,
      call_direction: 'inbound',
      from_number: '+77017450000',
      operator_candidates: [{ sip_profile_id: 42, user_id: 179 }],
      operator_internal_extension: '207',
      sip_profile_id: 42,
      logical_call_key: 'janus-inbound:shared-sipuni-call',
    });
    mountUseCallSession();
    await Promise.resolve();

    const incomingHandler = addEventListenerMock.mock.calls.find(
      ([eventName]) => eventName === 'call:incoming'
    )?.[1];
    await incomingHandler({
      detail: {
        provider: 'sipuni',
        inboxId: 4772,
        sipProfileId: 42,
        sessionKey: 'sip_profile:42',
        internalExtension: '207',
        callRef: 'raw-sipuni-call-id',
        from: 'sip:+77017450000@ats01.kz.sipuni.com',
      },
    });

    expect(reportBrowserSipIncomingMock).toHaveBeenCalledWith({
      provider: 'sipuni',
      inbox_id: 4772,
      call_ref: 'raw-sipuni-call-id',
      from: 'sip:+77017450000@ats01.kz.sipuni.com',
      session_key: 'sip_profile:42',
      sip_profile_id: 42,
      internal_extension: '207',
    });
    expect(useCallsStore().calls).toEqual([
      expect.objectContaining({
        callSid: 'sipuni:janus:42:raw-sipuni-call-id',
        provider: 'sipuni',
        inboxId: 4772,
        callDirection: 'inbound',
        fromNumber: '+77017450000',
        operatorInternalExtension: '207',
        sipProfileId: 42,
        logicalCallKey: 'janus-inbound:shared-sipuni-call',
      }),
    ]);
  });

  describe('a browser SIP leg the server closed because another operator took the call', () => {
    const closedLegResponse = {
      callSid: 'beeline:janus:102:late-leg@sbc',
      call_ref: 'beeline:janus:102:late-leg@sbc',
      status: 'no_answer',
      provider: 'beeline',
      inbox_id: 5,
      call_direction: 'inbound',
      from_number: '+70000000001',
      logical_call_key: 'native-sip-group:abc',
      sip_profile_id: 102,
      route_action: 'operator',
      operator_candidates: [{ sip_profile_id: 102, user_id: 8 }],
      operator_internal_extension: '1002',
    };
    const claimEvent = {
      account_id: 1,
      call_sid: 'beeline:janus:102:late-leg@sbc',
      call_ref: 'beeline:janus:102:late-leg@sbc',
      status: 'connecting',
      provider: 'beeline',
      call_direction: 'inbound',
      inbox_id: 5,
      from_number: '+70000000001',
      logical_call_key: 'native-sip-group:abc',
      related_call_sids: [
        'beeline:janus:101:first@sbc',
        'beeline:janus:102:late-leg@sbc',
      ],
      claimed_by_user_id: 7,
      operator_claim: { user_id: 7 },
    };
    const firstLegCard = {
      callSid: 'beeline:janus:101:first@sbc',
      provider: 'beeline',
      callDirection: 'inbound',
      status: 'ringing',
      inboxId: 5,
      accountId: 1,
      logicalCallKey: 'native-sip-group:abc',
      fromNumber: '+70000000001',
    };

    const reportLateLeg = async () => {
      const incomingHandler = addEventListenerMock.mock.calls.find(
        ([eventName]) => eventName === 'call:incoming'
      )?.[1];
      await incomingHandler({
        detail: {
          provider: 'beeline',
          inboxId: 5,
          sipProfileId: 102,
          sessionKey: 'sip_profile:102',
          callRef: 'late-leg@sbc',
          from: 'sip:+70000000001@cloudpbx.beeline.kz',
        },
      });
    };

    beforeEach(() => {
      reportBrowserSipIncomingMock.mockResolvedValue(closedLegResponse);
    });

    it('shows no card when the claim event came before the report answer', async () => {
      mountUseCallSession();
      await Promise.resolve();
      const callsStore = useCallsStore();
      callsStore.addCall(firstLegCard);
      await callsStore.handleCallClaimed(claimEvent, 8);

      await reportLateLeg();

      expect(callsStore.calls).toEqual([]);
      expect(callsStore.incomingCalls).toEqual([]);
    });

    it('shows no card when the claim event never arrives', async () => {
      mountUseCallSession();
      await Promise.resolve();
      const callsStore = useCallsStore();

      await reportLateLeg();

      expect(callsStore.calls).toEqual([]);
    });

    it('shows no card when the claim event comes after the report answer', async () => {
      mountUseCallSession();
      await Promise.resolve();
      const callsStore = useCallsStore();

      await reportLateLeg();
      await callsStore.handleCallClaimed(claimEvent, 8);

      expect(callsStore.incomingCalls).toEqual([]);
    });

    it('stops the INVITE this browser still holds without a second report to the server', async () => {
      hasPendingIncomingCallMock.mockReturnValue(true);
      mountUseCallSession();
      await Promise.resolve();

      await reportLateLeg();

      expect(rejectClientCallMock).toHaveBeenCalledTimes(1);
      expect(rejectClientCallMock).toHaveBeenCalledWith(
        expect.objectContaining({
          provider: 'beeline',
          sipProfileId: 102,
          janusCallRef: 'late-leg@sbc',
          callRef: null,
        })
      );
      expect(rejectBackendCallMock).not.toHaveBeenCalled();
    });

    it('does not touch the browser when no INVITE is pending', async () => {
      hasPendingIncomingCallMock.mockReturnValue(false);
      mountUseCallSession();
      await Promise.resolve();

      await reportLateLeg();

      expect(rejectClientCallMock).not.toHaveBeenCalled();
    });

    it('does not let a later ringing event bring the closed leg back', async () => {
      mountUseCallSession();
      await Promise.resolve();
      const callsStore = useCallsStore();

      await reportLateLeg();
      callsStore.addCall({
        callSid: 'beeline:janus:102:late-leg@sbc',
        provider: 'beeline',
        callDirection: 'inbound',
        status: 'ringing',
        inboxId: 5,
        sipProfileId: 102,
        janusSessionKey: 'sip_profile:102',
        fromNumber: '+70000000001',
      });

      expect(callsStore.calls).toEqual([]);
    });
  });

  it('only marks a native incoming call actionable when its local Janus INVITE exists', () => {
    const callSession = mountUseCallSession();
    supportsBrowserCallingMock.mockReturnValue(true);
    hasPendingIncomingCallMock
      .mockReturnValueOnce(false)
      .mockReturnValueOnce(true);
    const call = {
      callSid: 'sipuni:janus:78:local-incoming',
      provider: 'sipuni',
      inboxId: 194,
      sipProfileId: 78,
      janusSessionKey: 'sip_profile:78',
      janusCallRef: 'local-incoming',
      callDirection: 'inbound',
    };

    expect(callSession.isIncomingCallActionableInBrowser(call)).toBe(false);
    expect(callSession.isIncomingCallActionableInBrowser(call)).toBe(true);
    expect(hasPendingIncomingCallMock).toHaveBeenLastCalledWith(
      expect.objectContaining({
        provider: 'sipuni',
        sipProfileId: 78,
        janusCallRef: 'local-incoming',
      })
    );
  });

  it('defers a scoped Janus CANCEL until its incoming report returns the canonical reference', async () => {
    let resolveIncoming;
    reportBrowserSipIncomingMock.mockImplementationOnce(
      () =>
        new Promise(resolve => {
          resolveIncoming = resolve;
        })
    );
    mountUseCallSession();
    const handler = name =>
      addEventListenerMock.mock.calls.find(([event]) => event === name)?.[1];
    const detail = {
      provider: 'wazo',
      inboxId: 99,
      sipProfileId: 12,
      sessionKey: 'sip_profile:12',
      callRef: 'raw-synthetic-cancel',
      registrationInstanceId: 'current-registration',
      janusSessionId: 'current-session',
      janusHandleId: 'current-handle',
    };
    const incoming = handler('call:incoming')({ detail });
    await handler('call:disconnected')({
      detail: { ...detail, endedAt: '2026-11-16T06:00:00.656Z' },
    });
    expect(rejectBackendCallMock).not.toHaveBeenCalled();
    resolveIncoming({
      call_ref: 'wazo:janus:12:raw-synthetic-cancel',
      provider: 'wazo',
      status: 'ringing',
    });
    await incoming;
    expect(rejectBackendCallMock).toHaveBeenCalledWith(
      'wazo:janus:12:raw-synthetic-cancel',
      {
        status: 'no_answer',
        reason: 'remote_hangup',
        ended_at: '2026-11-16T06:00:00.656Z',
        registration_instance_id: 'current-registration',
        janus_session_id: 'current-session',
        janus_handle_id: 'current-handle',
      }
    );
    expect(useCallsStore().calls).toEqual([]);
    expect(bindCurrentCallReferenceMock).not.toHaveBeenCalled();
  });

  it.each(['registrationInstanceId', 'janusSessionId', 'janusHandleId'])(
    'does not apply an early CANCEL from a different registration to a pending incoming call with a different %s',
    async field => {
      let resolveIncoming;
      reportBrowserSipIncomingMock.mockImplementationOnce(
        () =>
          new Promise(resolve => {
            resolveIncoming = resolve;
          })
      );
      mountUseCallSession();
      const handler = name =>
        addEventListenerMock.mock.calls.find(([event]) => event === name)?.[1];
      const detail = {
        provider: 'wazo',
        inboxId: 99,
        sipProfileId: 12,
        sessionKey: 'sip_profile:12',
        [field]: 'current',
        callRef: 'raw-synthetic-live',
      };
      const incoming = handler('call:incoming')({ detail });
      await handler('call:disconnected')({
        detail: { ...detail, [field]: 'stale' },
      });
      resolveIncoming({
        call_ref: 'wazo:janus:12:raw-synthetic-live',
        provider: 'wazo',
        status: 'ringing',
      });
      await incoming;
      expect(rejectBackendCallMock).not.toHaveBeenCalled();
      expect(useCallsStore().calls).toHaveLength(1);
    }
  );

  describe('incoming reports across registration generations', () => {
    const detail = {
      provider: 'wazo',
      inboxId: 99,
      sipProfileId: 12,
      sessionKey: 'sip_profile:12',
      callRef: 'same-dialog',
    };
    const response = {
      call_ref: 'wazo:janus:12:same-dialog',
      provider: 'wazo',
      status: 'ringing',
    };
    const handler = name =>
      addEventListenerMock.mock.calls.find(([event]) => event === name)?.[1];

    it.each([
      [{ registrationInstanceId: 'A' }, { registration_instance_id: 'B' }],
      [{ janusSessionId: 1 }, { janus_session_id: 2 }],
      [{ janusHandleId: 1 }, { janus_handle_id: 2 }],
      [
        { registrationInstanceId: 'same', janusSessionId: 1 },
        { registration_instance_id: 'same', janus_session_id: 2 },
      ],
    ])(
      'keeps the new card after a late old CANCEL response: %j / %j',
      async (oldIds, newIds) => {
        let finishOld;
        reportBrowserSipIncomingMock
          .mockImplementationOnce(
            () =>
              new Promise(resolve => {
                finishOld = resolve;
              })
          )
          .mockResolvedValueOnce(response);
        mountUseCallSession();
        const previous = { ...detail, ...oldIds };
        const current = { ...detail, ...newIds };
        const oldReport = handler('call:incoming')({ detail: previous });
        await handler('call:disconnected')({ detail: previous });
        await handler('call:incoming')({ detail: current });
        expect(reportBrowserSipIncomingMock).toHaveBeenCalledTimes(2);
        expect(useCallsStore().incomingCalls).toHaveLength(1);
        bindCurrentCallReferenceMock.mockClear();
        finishOld(response);
        await oldReport;
        expect(rejectBackendCallMock).not.toHaveBeenCalled();
        expect(useCallsStore().incomingCalls).toHaveLength(1);
        expect(bindCurrentCallReferenceMock).not.toHaveBeenCalled();
      }
    );

    it.each([false, true])(
      'old finally preserves the new pending report (CANCEL=%s)',
      async cancelOld => {
        let finishOld;
        let finishNew;
        reportBrowserSipIncomingMock
          .mockImplementationOnce(
            () =>
              new Promise(resolve => {
                finishOld = resolve;
              })
          )
          .mockImplementationOnce(
            () =>
              new Promise(resolve => {
                finishNew = resolve;
              })
          )
          .mockResolvedValue(response);
        mountUseCallSession();
        const previous = { ...detail, registrationInstanceId: 'A' };
        const current = { ...detail, registrationInstanceId: 'B' };
        const oldReport = handler('call:incoming')({ detail: previous });
        const newReport = handler('call:incoming')({ detail: current });
        if (cancelOld) await handler('call:disconnected')({ detail: previous });
        finishOld(response);
        await oldReport;
        expect(useCallsStore().calls).toHaveLength(0);
        expect(bindCurrentCallReferenceMock).not.toHaveBeenCalled();
        await handler('call:incoming')({ detail: current });
        expect(reportBrowserSipIncomingMock).toHaveBeenCalledTimes(2);
        await handler('call:disconnected')({ detail: current });
        finishNew(response);
        await newReport;
        expect(useCallsStore().calls).toHaveLength(0);
        expect(rejectBackendCallMock).toHaveBeenCalledTimes(1);
        await handler('call:incoming')({ detail: current });
        expect(reportBrowserSipIncomingMock).toHaveBeenCalledTimes(3);
      }
    );

    it.each([
      [{ janusSessionId: 123 }, { janus_session_id: '123' }],
      [
        { registrationInstanceId: '', janusHandleId: 123 },
        { janus_handle_id: '123' },
      ],
      [{ registrationInstanceId: 'A' }, {}],
      [{}, { registration_instance_id: 'A' }],
      [{}, {}],
    ])(
      'coalesces compatible partial or empty IDs: %j / %j',
      async (first, duplicate) => {
        let finish;
        reportBrowserSipIncomingMock.mockImplementationOnce(
          () =>
            new Promise(resolve => {
              finish = resolve;
            })
        );
        mountUseCallSession();
        const report = handler('call:incoming')({
          detail: { ...detail, ...first },
        });
        await handler('call:incoming')({ detail: { ...detail, ...duplicate } });
        expect(reportBrowserSipIncomingMock).toHaveBeenCalledTimes(1);
        await handler('call:disconnected')({
          detail: { ...detail, ...duplicate },
        });
        finish(response);
        await report;
        expect(rejectBackendCallMock).toHaveBeenCalledTimes(1);
        expect(useCallsStore().calls).toHaveLength(0);
      }
    );

    it('handles CANCEL of the displayed new card while the old report is still pending', async () => {
      let finishOld;
      reportBrowserSipIncomingMock
        .mockImplementationOnce(
          () =>
            new Promise(resolve => {
              finishOld = resolve;
            })
        )
        .mockResolvedValueOnce(response);
      mountUseCallSession();
      const oldReport = handler('call:incoming')({
        detail: { ...detail, registrationInstanceId: 'A' },
      });
      const current = { ...detail, registrationInstanceId: 'B' };
      await handler('call:incoming')({ detail: current });
      expect(useCallsStore().incomingCalls).toHaveLength(1);
      await handler('call:disconnected')({ detail: current });
      expect(rejectBackendCallMock).toHaveBeenCalledTimes(1);
      expect(useCallsStore().calls).toHaveLength(0);
      finishOld(response);
      await oldReport;
      expect(bindCurrentCallReferenceMock).toHaveBeenCalledTimes(1);
      expect(useCallsStore().calls).toHaveLength(0);
    });

    it('releases only generation A and retains the separately reported generation B card', async () => {
      let finishOld;
      const oldResponse = {
        ...response,
        call_ref: 'wazo:janus:12:generation-A',
      };
      const newResponse = {
        ...response,
        call_ref: 'wazo:janus:12:generation-B',
      };
      reportBrowserSipIncomingMock
        .mockImplementationOnce(
          () =>
            new Promise(resolve => {
              finishOld = resolve;
            })
        )
        .mockResolvedValueOnce(newResponse);
      mountUseCallSession();
      const previous = { ...detail, registrationInstanceId: 'A' };
      const current = { ...detail, registrationInstanceId: 'B' };
      const oldReport = handler('call:incoming')({ detail: previous });
      await handler('call:disconnected')({ detail: previous });
      await handler('call:incoming')({ detail: current });
      finishOld(oldResponse);
      await oldReport;
      expect(reportBrowserSipIncomingMock).toHaveBeenCalledTimes(2);
      expect(rejectBackendCallMock).toHaveBeenCalledTimes(1);
      expect(rejectBackendCallMock).toHaveBeenCalledWith(
        oldResponse.call_ref,
        expect.objectContaining({ status: 'no_answer' })
      );
      expect(useCallsStore().calls.map(call => call.callSid)).toEqual([
        newResponse.call_ref,
      ]);
      expect(bindCurrentCallReferenceMock).toHaveBeenCalledTimes(1);
      expect(bindCurrentCallReferenceMock).toHaveBeenCalledWith(
        expect.objectContaining({ callRef: newResponse.call_ref })
      );
    });

    it('deduplicates numeric camel IDs and string snake IDs in one scope', async () => {
      let finish;
      reportBrowserSipIncomingMock.mockImplementationOnce(
        () =>
          new Promise(resolve => {
            finish = resolve;
          })
      );
      mountUseCallSession();
      const report = handler('call:incoming')({
        detail: { ...detail, registrationInstanceId: 123 },
      });
      await handler('call:incoming')({
        detail: {
          ...detail,
          inboxId: undefined,
          sipProfileId: null,
          inbox_id: '99',
          sip_profile_id: '12',
          registration_instance_id: '123',
        },
      });
      expect(reportBrowserSipIncomingMock).toHaveBeenCalledTimes(1);
      finish(response);
      await report;
      expect(useCallsStore().calls).toHaveLength(1);
    });

    it.each(['inboxId', 'sipProfileId'])(
      'keeps different %s scopes separate',
      async key => {
        let finish;
        reportBrowserSipIncomingMock
          .mockImplementationOnce(
            () =>
              new Promise(resolve => {
                finish = resolve;
              })
          )
          .mockResolvedValueOnce(response);
        mountUseCallSession();
        const report = handler('call:incoming')({ detail });
        await handler('call:incoming')({ detail: { ...detail, [key]: '100' } });
        expect(reportBrowserSipIncomingMock).toHaveBeenCalledTimes(2);
        finish(response);
        await report;
      }
    );

    it('ignores stale A HTTP 409 with numeric A and string snake B scope IDs', async () => {
      let fail;
      vi.spyOn(console, 'warn').mockImplementation(() => {});
      reportBrowserSipIncomingMock
        .mockImplementationOnce(
          () =>
            new Promise((resolve, reject) => {
              fail = reject;
            })
        )
        .mockResolvedValueOnce(response);
      mountUseCallSession();
      const report = handler('call:incoming')({
        detail: { ...detail, registrationInstanceId: 'A' },
      });
      await handler('call:incoming')({
        detail: {
          ...detail,
          inboxId: undefined,
          sipProfileId: undefined,
          inbox_id: '99',
          sip_profile_id: '12',
          registration_instance_id: 'B',
        },
      });
      fail({ response: { status: 409 } });
      await report;
      expect(destroyDeviceMock).not.toHaveBeenCalled();
      expect(useCallsStore().calls).toHaveLength(1);
    });

    it.each(['registrationInstanceId', 'janusSessionId', 'janusHandleId'])(
      'rejects late old %s after both POSTs settle, including canonical disconnect',
      async key => {
        let finish;
        const currentResponse = { ...response, call_ref: 'wazo:janus:12:B' };
        reportBrowserSipIncomingMock
          .mockImplementationOnce(
            () =>
              new Promise(resolve => {
                finish = resolve;
              })
          )
          .mockResolvedValueOnce(currentResponse);
        mountUseCallSession();
        const report = handler('call:incoming')({
          detail: { ...detail, [key]: 'A' },
        });
        await handler('call:incoming')({ detail: { ...detail, [key]: 'B' } });
        finish({ ...response, call_ref: 'wazo:janus:12:A' });
        await report;
        // Preserve the generation when the store merges a server update.
        useCallsStore().addCall({
          callSid: currentResponse.call_ref,
          provider: 'wazo',
          status: 'ringing',
        });
        await handler('call:disconnected')({
          detail: { ...detail, [key]: 'A' },
        });
        await handler('call:disconnected')({
          detail: { ...detail, callRef: currentResponse.call_ref, [key]: 'A' },
        });
        expect(useCallsStore().calls.map(call => call.callSid)).toEqual([
          currentResponse.call_ref,
        ]);
        expect(rejectBackendCallMock).not.toHaveBeenCalled();
        await handler('call:disconnected')({
          detail: { ...detail, [key]: 'B' },
        });
        expect(useCallsStore().calls).toHaveLength(0);
        expect(rejectBackendCallMock).toHaveBeenCalledWith(
          currentResponse.call_ref,
          expect.any(Object)
        );
      }
    );

    it('accepts a legacy disconnect without generation IDs after POST settlement', async () => {
      reportBrowserSipIncomingMock.mockResolvedValueOnce(response);
      mountUseCallSession();
      await handler('call:incoming')({
        detail: {
          ...detail,
          registration_instance_id: 123,
          janus_session_id: 456,
          janus_handle_id: 789,
        },
      });
      expect(useCallsStore().calls[0]).toEqual(
        expect.objectContaining({
          registrationInstanceId: '123',
          janusSessionId: '456',
          janusHandleId: '789',
        })
      );
      await handler('call:disconnected')({ detail });
      expect(useCallsStore().calls).toHaveLength(0);
      expect(rejectBackendCallMock).toHaveBeenCalledTimes(1);
    });

    it('does not destroy the new device after a stale old HTTP failure', async () => {
      let failOld;
      vi.spyOn(console, 'warn').mockImplementation(() => {});
      reportBrowserSipIncomingMock
        .mockImplementationOnce(
          () =>
            new Promise((resolve, reject) => {
              failOld = reject;
            })
        )
        .mockResolvedValueOnce(response);
      mountUseCallSession();
      const oldReport = handler('call:incoming')({
        detail: { ...detail, registrationInstanceId: 'A' },
      });
      await handler('call:incoming')({
        detail: { ...detail, registrationInstanceId: 'B' },
      });
      failOld({ response: { status: 409 } });
      await oldReport;
      expect(destroyDeviceMock).not.toHaveBeenCalled();
      expect(useCallsStore().incomingCalls).toHaveLength(1);
    });
  });

  it('preserves the active SIP device when a different incoming call gets OPERATOR_BUSY', async () => {
    vi.spyOn(console, 'warn').mockImplementationOnce(() => {});
    reportBrowserSipIncomingMock.mockRejectedValueOnce({
      response: { status: 409, data: { code: 'OPERATOR_BUSY' } },
    });
    mountUseCallSession();
    const incomingHandler = addEventListenerMock.mock.calls.find(
      ([name]) => name === 'call:incoming'
    )?.[1];
    await incomingHandler({
      detail: {
        provider: 'wazo',
        callRef: 'busy-synthetic-dialog',
        sipProfileId: 12,
      },
    });
    expect(destroyDeviceMock).not.toHaveBeenCalled();
    expect(endClientCallMock).not.toHaveBeenCalled();
  });

  it.each([404, 409, 422])(
    'destroys a stale browser SIP device when incoming reporting is rejected with HTTP %s',
    async status => {
      const consoleWarnSpy = vi
        .spyOn(console, 'warn')
        .mockImplementation(() => {});
      reportBrowserSipIncomingMock.mockRejectedValueOnce({
        response: { status },
      });
      mountUseCallSession();
      await Promise.resolve();

      const incomingHandler = addEventListenerMock.mock.calls.find(
        ([eventName]) => eventName === 'call:incoming'
      )?.[1];
      await incomingHandler({
        detail: {
          provider: 'sipuni',
          inboxId: 4772,
          sipProfileId: 42,
          sessionKey: 'sip_profile:42',
          internalExtension: '207',
          callRef: 'stale-sipuni-call-id',
          from: 'sip:+770****0000@ats01.kz.sipuni.com',
        },
      });

      expect(destroyDeviceMock).toHaveBeenCalledWith({
        provider: 'sipuni',
        inboxId: 4772,
        sessionKey: 'sip_profile:42',
        sipProfileId: 42,
      });
      expect(useCallsStore().calls).toEqual([]);
      consoleWarnSpy.mockRestore();
    }
  );

  it('keeps stale incoming-call cleanup fail-closed when device destruction fails', async () => {
    const consoleWarnSpy = vi
      .spyOn(console, 'warn')
      .mockImplementation(() => {});
    reportBrowserSipIncomingMock.mockRejectedValueOnce({
      response: { status: 409 },
    });
    destroyDeviceMock.mockRejectedValueOnce(new Error('cleanup failed'));
    mountUseCallSession();
    await Promise.resolve();

    const incomingHandler = addEventListenerMock.mock.calls.find(
      ([eventName]) => eventName === 'call:incoming'
    )?.[1];
    await expect(
      incomingHandler({
        detail: {
          provider: 'sipuni',
          inboxId: 4772,
          sipProfileId: 42,
          sessionKey: 'sip_profile:42',
          callRef: 'stale-cleanup-failure',
        },
      })
    ).resolves.toBeUndefined();

    expect(destroyDeviceMock).toHaveBeenCalledOnce();
    expect(useCallsStore().calls).toEqual([]);
    consoleWarnSpy.mockRestore();
  });

  it('answers Sipuni Janus AI-routed incoming calls without showing operator UI', async () => {
    reportBrowserSipIncomingMock.mockResolvedValueOnce({
      callSid: 'sipuni:janus:42:raw-sipuni-ai-call-id',
      provider: 'sipuni',
      inbox_id: 4772,
      route_action: 'ai',
      janus_call_ref: 'raw-sipuni-ai-call-id',
      janus_session_key: 'sip_profile:42',
      sip_profile_id: 42,
      ai_voice: {
        browser_bridge: {
          stream_url: 'ws://127.0.0.1:8082/v1/voice/sessions/1/stream',
        },
      },
    });
    mountUseCallSession();
    await Promise.resolve();

    const incomingHandler = addEventListenerMock.mock.calls.find(
      ([eventName]) => eventName === 'call:incoming'
    )?.[1];
    await incomingHandler({
      detail: {
        provider: 'sipuni',
        inboxId: 4772,
        sipProfileId: 42,
        sessionKey: 'sip_profile:42',
        internalExtension: '207',
        callRef: 'raw-sipuni-ai-call-id',
        from: 'sip:+77017450000@ats01.kz.sipuni.com',
      },
    });

    expect(answerAiIncomingCallMock).toHaveBeenCalledWith(
      expect.objectContaining({
        provider: 'sipuni',
        inboxId: 4772,
        sessionKey: 'sip_profile:42',
        sipProfileId: 42,
        callRef: 'sipuni:janus:42:raw-sipuni-ai-call-id',
        janusCallRef: 'raw-sipuni-ai-call-id',
        streamUrl: 'ws://127.0.0.1:8082/v1/voice/sessions/1/stream',
      })
    );
    expect(useCallsStore().calls).toEqual([]);
  });

  it('ignores AI bridge connected and disconnected events for operator call state', async () => {
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'sipuni:operator-call',
      provider: 'sipuni',
      status: 'ringing',
      callDirection: 'inbound',
    });
    mountUseCallSession();
    await Promise.resolve();

    const connectedHandler = addEventListenerMock.mock.calls.find(
      ([eventName]) => eventName === 'call:connected'
    )?.[1];
    const disconnectedHandler = addEventListenerMock.mock.calls.find(
      ([eventName]) => eventName === 'call:disconnected'
    )?.[1];

    connectedHandler({
      detail: {
        provider: 'sipuni',
        callRef: 'sipuni:janus:42:ai-call',
        aiBridge: true,
      },
    });
    await disconnectedHandler({
      detail: {
        provider: 'sipuni',
        callRef: 'sipuni:janus:42:ai-call',
        aiBridge: true,
        callMediaAccepted: true,
      },
    });

    expect(callsStore.calls).toEqual([
      expect.objectContaining({
        callSid: 'sipuni:operator-call',
        isActive: false,
      }),
    ]);
    expect(rejectBackendCallMock).not.toHaveBeenCalled();
  });

  it('ignores AI mode Janus events even when the legacy aiBridge flag is missing', async () => {
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'sipuni:operator-call',
      provider: 'sipuni',
      status: 'ringing',
      callDirection: 'inbound',
    });
    mountUseCallSession();
    await Promise.resolve();

    const connectedHandler = addEventListenerMock.mock.calls.find(
      ([eventName]) => eventName === 'call:connected'
    )?.[1];
    const disconnectedHandler = addEventListenerMock.mock.calls.find(
      ([eventName]) => eventName === 'call:disconnected'
    )?.[1];

    connectedHandler({
      detail: {
        provider: 'sipuni',
        callRef: 'sipuni:janus:42:ai-call',
        callMode: 'ai',
      },
    });
    await disconnectedHandler({
      detail: {
        provider: 'sipuni',
        callRef: 'sipuni:janus:42:ai-call',
        callMode: 'ai',
        callMediaAccepted: true,
      },
    });

    expect(callsStore.calls).toEqual([
      expect.objectContaining({
        callSid: 'sipuni:operator-call',
        isActive: false,
      }),
    ]);
    expect(rejectBackendCallMock).not.toHaveBeenCalled();
  });

  it('correlates Sipuni Janus incoming calls with tracked webhook calls through the backend', async () => {
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'sipuni:1782931413.293602',
      provider: 'sipuni',
      callDirection: 'inbound',
      inboxId: 4772,
      status: 'ringing',
    });
    reportBrowserSipIncomingMock.mockResolvedValueOnce({
      callSid: 'sipuni:1782931413.293602',
      status: 'ringing',
      provider: 'sipuni',
      inbox_id: 4772,
      call_direction: 'inbound',
      from_number: '+77017450000',
      operator_internal_extension: '207',
      sip_profile_id: 42,
    });
    mountUseCallSession();
    await Promise.resolve();

    const incomingHandler = addEventListenerMock.mock.calls.find(
      ([eventName]) => eventName === 'call:incoming'
    )?.[1];
    await incomingHandler({
      detail: {
        provider: 'sipuni',
        inboxId: 4772,
        sipProfileId: 42,
        sessionKey: 'sip_profile:42',
        internalExtension: '207',
        callRef: 'raw-sipuni-call-id',
        from: 'sip:+77017450000@ats01.kz.sipuni.com',
      },
    });

    expect(reportBrowserSipIncomingMock).toHaveBeenCalledWith({
      provider: 'sipuni',
      inbox_id: 4772,
      call_ref: 'raw-sipuni-call-id',
      from: 'sip:+77017450000@ats01.kz.sipuni.com',
      session_key: 'sip_profile:42',
      sip_profile_id: 42,
      internal_extension: '207',
    });
    expect(callsStore.calls).toEqual([
      expect.objectContaining({
        callSid: 'sipuni:1782931413.293602',
        provider: 'sipuni',
        inboxId: 4772,
        fromNumber: '+77017450000',
        operatorInternalExtension: '207',
        sipProfileId: 42,
      }),
    ]);
  });

  it('bootstraps unscoped browser calling while a communication thread is loading', async () => {
    routeMock.params = { communication_thread_id: '1' };
    selectedChatMock.value = {};

    mountUseCallSession();
    await Promise.resolve();

    expect(initializeDeviceMock).not.toHaveBeenCalled();
    expect(bootstrapIncomingSupportMock).toHaveBeenCalledTimes(1);
  });

  it('bootstraps browser calling for an incoming browser SIP call inbox before answer', async () => {
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'call-cold-incoming-bootstrap',
      provider: 'sipuni',
      callDirection: 'inbound',
      inboxId: 4698,
    });

    mountUseCallSession();
    await Promise.resolve();

    expect(bootstrapIncomingSupportMock).not.toHaveBeenCalled();
    expect(initializeDeviceMock).toHaveBeenCalledWith(4698, {
      native: true,
      provider: 'sipuni',
    });
  });

  it('answers an already pending Janus INVITE without fetching another webphone token', async () => {
    const readySession = {
      provider: 'sipuni',
      sessionKey: 'sip_profile:42',
      sipProfileId: 42,
      inboxId: 4769,
      callingSupported: true,
      registered: true,
    };
    getSessionMock.mockReturnValue(readySession);
    hasPendingIncomingCallMock.mockReturnValue(true);
    const callSession = mountUseCallSession();
    await Promise.resolve();
    initializeDeviceMock.mockClear();

    await callSession.joinCall({
      conversationId: 724,
      inboxId: 4769,
      callSid: 'call-with-ready-invite',
      provider: 'sipuni',
      callDirection: 'inbound',
      sipProfileId: 42,
      janusCallRef: 'raw-janus-call-id',
    });

    expect(initializeDeviceMock).not.toHaveBeenCalled();
    expect(waitForPendingIncomingCallMock).toHaveBeenCalledWith(
      expect.objectContaining({
        provider: 'sipuni',
        sipProfileId: 42,
        sessionKey: 'sip_profile:42',
        janusCallRef: 'raw-janus-call-id',
      }),
      { timeoutMs: 2500 }
    );
    expect(joinClientCallMock).toHaveBeenCalledWith(
      expect.objectContaining({
        callRef: 'call-with-ready-invite',
        janusCallRef: 'raw-janus-call-id',
        sessionKey: 'sip_profile:42',
      })
    );
  });

  it('does not reuse a pending native session from another inbox or SIP profile', async () => {
    getSessionMock.mockReturnValue({
      provider: 'sipuni',
      sessionKey: 'sip_profile:99',
      sipProfileId: 99,
      inboxId: 9999,
      callingSupported: true,
      registered: true,
    });
    hasPendingIncomingCallMock.mockReturnValue(true);
    const callSession = mountUseCallSession();
    await Promise.resolve();
    initializeDeviceMock.mockClear();
    hasPendingIncomingCallMock.mockClear();
    initializeDeviceMock.mockResolvedValueOnce({
      provider: 'sipuni',
      sessionKey: 'sip_profile:42',
      sipProfileId: 42,
      inboxId: 4769,
      callingSupported: true,
      registered: true,
    });

    await callSession.joinCall({
      conversationId: 724,
      inboxId: 4769,
      callSid: 'call-with-wrong-ready-session',
      provider: 'sipuni',
      callDirection: 'inbound',
      sipProfileId: 42,
      janusCallRef: 'raw-janus-call-id',
    });

    expect(hasPendingIncomingCallMock).toHaveBeenCalledWith(
      expect.objectContaining({
        sipProfileId: 42,
        janusCallRef: 'raw-janus-call-id',
      })
    );
    expect(initializeDeviceMock).toHaveBeenCalledWith(4769, {
      native: true,
      provider: 'sipuni',
      sipProfileId: 42,
    });
    expect(joinClientCallMock).toHaveBeenCalledWith(
      expect.objectContaining({ sessionKey: 'sip_profile:42' })
    );
  });

  it('fails closed when an inbound native card has no authoritative Janus call ref', async () => {
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'provider-only-incoming-card',
      provider: 'sipuni',
      inboxId: 4769,
      sipProfileId: 42,
      callDirection: 'inbound',
    });
    const callSession = mountUseCallSession();
    getSessionMock.mockClear();
    waitForPendingIncomingCallMock.mockClear();
    joinClientCallMock.mockClear();

    const result = await callSession.joinCall({
      inboxId: 4769,
      callSid: 'provider-only-incoming-card',
      provider: 'sipuni',
      callDirection: 'inbound',
      sipProfileId: 42,
    });

    expect(result).toMatchObject({
      provider: 'sipuni',
      joinSupported: false,
      reason: 'sip_invite_not_received',
    });
    expect(waitForPendingIncomingCallMock).not.toHaveBeenCalled();
    expect(VoiceAPI.claimIncomingCall).toHaveBeenCalledWith(
      'provider-only-incoming-card'
    );
    expect(joinClientCallMock).not.toHaveBeenCalled();
    expect(rejectBackendCallMock).toHaveBeenCalledWith(
      'provider-only-incoming-card',
      {
        reason: 'sip_invite_not_received',
        status: 'no_answer',
      }
    );
  });

  it('always asks the backend to reject browser SIP calls after the local SIP decline attempt', async () => {
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'call-server-side-reject',
      provider: 'sipuni',
      janusCallRef: 'janus-server-side-reject',
      janusSessionKey: 'sip_profile:reject',
    });
    const callSession = mountUseCallSession();

    await callSession.rejectIncomingCall(callsStore.calls[0]);

    expect(rejectClientCallMock).toHaveBeenCalledWith(
      expect.objectContaining({
        provider: 'sipuni',
        callRef: null,
        janusCallRef: 'janus-server-side-reject',
        sessionKey: 'sip_profile:reject',
      })
    );
    expect(rejectBackendCallMock).toHaveBeenCalledWith(
      'call-server-side-reject',
      {
        reason: 'operator_declined',
        status: 'rejected',
      }
    );
    expect(callsStore.calls).toEqual([]);
  });

  it('does not release AI-routed Janus calls as operator declined calls', async () => {
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'sipuni:janus:42:ai-call',
      provider: 'sipuni',
      callDirection: 'inbound',
      route_action: 'ai',
      ai_voice: {
        state: 'attached',
      },
    });
    const callSession = mountUseCallSession();

    await callSession.rejectIncomingCall(callsStore.calls[0]);

    expect(rejectClientCallMock).not.toHaveBeenCalled();
    expect(rejectBackendCallMock).not.toHaveBeenCalled();
    expect(callsStore.calls).toEqual([]);
  });

  it('still asks the backend to reject when the browser SIP client has no pending call to decline', async () => {
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'call-no-sip-decline',
      provider: 'sipuni',
    });
    rejectClientCallMock.mockResolvedValue(null);
    const callSession = mountUseCallSession();

    await callSession.rejectIncomingCall(callsStore.calls[0]);

    expect(rejectClientCallMock).toHaveBeenCalledWith(
      expect.objectContaining({ provider: 'sipuni' })
    );
    expect(rejectBackendCallMock).toHaveBeenCalledWith('call-no-sip-decline', {
      reason: 'operator_declined',
      status: 'rejected',
    });
    expect(callsStore.calls).toEqual([]);
  });

  it('keeps a browser SIP call visible when backend release fails', async () => {
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'call-release-failed',
      provider: 'sipuni',
    });
    rejectBackendCallMock.mockRejectedValue(new Error('backend unavailable'));
    const callSession = mountUseCallSession();

    await callSession.rejectIncomingCall(callsStore.calls[0]);

    expect(rejectClientCallMock).toHaveBeenCalledWith(
      expect.objectContaining({ provider: 'sipuni' })
    );
    expect(rejectBackendCallMock).toHaveBeenCalledWith('call-release-failed', {
      reason: 'operator_declined',
      status: 'rejected',
    });
    expect(callsStore.calls).toMatchObject([
      { callSid: 'call-release-failed' },
    ]);
  });

  it('terminates active browser SIP calls through backend bridge release instead of local hangup only', async () => {
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'call-active-bridge-release',
      provider: 'sipuni',
      inboxId: 4083,
      sipProfileId: 42,
      janusCallRef: 'janus-active-bridge-release',
      janusSessionKey: 'sip_profile:42',
    });
    callsStore.setCallActive('call-active-bridge-release');
    rejectBackendCallMock.mockImplementation(async () => {
      callsStore.dismissCall('call-active-bridge-release');
      return {};
    });
    const callSession = mountUseCallSession();

    await callSession.endCall({
      conversationId: 6,
      inboxId: 4083,
      provider: 'sipuni',
      callSid: 'call-active-bridge-release',
    });

    expect(endClientCallMock).toHaveBeenCalledWith(
      expect.objectContaining({
        provider: 'sipuni',
        inboxId: 4083,
        callRef: 'call-active-bridge-release',
        janusCallRef: 'janus-active-bridge-release',
        sessionKey: 'sip_profile:42',
        sipProfileId: 42,
      })
    );
    expect(rejectBackendCallMock).toHaveBeenCalledWith(
      'call-active-bridge-release',
      expect.objectContaining({
        ended_at: expect.any(String),
        reason: 'operator_hangup',
        status: 'completed',
      })
    );
    expect(rejectBackendCallMock.mock.invocationCallOrder[0]).toBeLessThan(
      endClientCallMock.mock.invocationCallOrder[0]
    );
    expect(VoiceAPI.leaveConference).not.toHaveBeenCalled();
    expect(callsStore.calls).toEqual([]);
  });

  it('does not clear a newer non-native active call from a stale disconnect', async () => {
    let disconnectHandler;
    addEventListenerMock.mockImplementation((eventName, handler) => {
      if (eventName === 'call:disconnected') disconnectHandler = handler;
    });
    const callsStore = useCallsStore();
    callsStore.addCall({ callSid: 'twilio-call-a', provider: 'twilio' });
    callsStore.setCallActive('twilio-call-a', 'twilio');
    callsStore.addCall({ callSid: 'twilio-call-b', provider: 'twilio' });
    callsStore.setCallActive('twilio-call-b', 'twilio');

    mountUseCallSession();
    await Promise.resolve();
    await disconnectHandler({
      detail: { provider: 'twilio', callRef: 'twilio-call-a' },
    });

    expect(callsStore.activeCall).toEqual(
      expect.objectContaining({ callSid: 'twilio-call-b' })
    );
    expect(callsStore.calls).toHaveLength(2);
  });

  it('does not clear a newer non-native active call while an older endCall is pending', async () => {
    let resolveLeave;
    VoiceAPI.leaveConference.mockImplementationOnce(
      () =>
        new Promise(resolve => {
          resolveLeave = resolve;
        })
    );
    const callsStore = useCallsStore();
    const callSession = mountUseCallSession();
    const callA = {
      callSid: 'twilio-end-call-a',
      provider: 'twilio',
      inboxId: 4083,
      conversationId: 6,
    };
    callsStore.addCall(callA);
    callsStore.setCallActive(callA.callSid, callA.provider);

    const endingCall = callSession.endCall(callA);
    await vi.waitFor(() => {
      expect(VoiceAPI.leaveConference).toHaveBeenCalledWith(4083, 6);
    });
    callsStore.addCall({ callSid: 'twilio-end-call-b', provider: 'twilio' });
    callsStore.setCallActive('twilio-end-call-b', 'twilio');
    resolveLeave();
    await endingCall;

    expect(endClientCallMock).toHaveBeenCalledWith(
      expect.objectContaining({ callSid: 'twilio-end-call-a' })
    );
    expect(callsStore.calls).toEqual([
      expect.objectContaining({ callSid: 'twilio-end-call-b', isActive: true }),
    ]);
  });

  it('releases the backend browser SIP call when the SIP client reports a remote disconnect', async () => {
    let disconnectHandler;
    addEventListenerMock.mockImplementation((eventName, handler) => {
      if (eventName === 'call:disconnected') disconnectHandler = handler;
    });
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'call-remote-disconnect',
      provider: 'sipuni',
    });
    callsStore.setCallActive('call-remote-disconnect');

    mountUseCallSession();
    await disconnectHandler?.({
      detail: { endedAt: '2026-07-15T10:10:28.655Z' },
    });

    expect(rejectBackendCallMock).toHaveBeenCalledWith(
      'call-remote-disconnect',
      {
        ended_at: '2026-07-15T10:10:28.655Z',
        reason: 'remote_hangup',
        status: 'completed',
      }
    );
    expect(callsStore.calls).toEqual([]);

    callsStore.addCall({
      callSid: 'call-remote-disconnect',
      provider: 'sipuni',
      status: 'ringing',
    });
    expect(callsStore.calls).toEqual([]);
  });

  it('releases an answered canonical browser SIP call after Janus loss even when the local store lost it', async () => {
    let disconnectHandler;
    addEventListenerMock.mockImplementation((eventName, handler) => {
      if (eventName === 'call:disconnected') disconnectHandler = handler;
    });

    mountUseCallSession();
    await disconnectHandler?.({
      detail: {
        provider: 'binotel',
        callRef: 'binotel:local:answered-without-local-store',
        callDirection: 'outbound',
        callMediaAccepted: true,
        reason: 'janus_destroyed',
      },
    });

    expect(reportBrowserSipAnsweredMock).toHaveBeenCalledWith(
      'binotel:local:answered-without-local-store',
      { answered_at: expect.any(String) }
    );
    expect(rejectBackendCallMock).toHaveBeenCalledWith(
      'binotel:local:answered-without-local-store',
      expect.objectContaining({
        ended_at: expect.any(String),
        reason: 'browser_janus_session_lost',
        status: 'completed',
      })
    );
  });

  it('correlates a raw Janus disconnect with the canonical inbound call ref', async () => {
    let disconnectHandler;
    addEventListenerMock.mockImplementation((eventName, handler) => {
      if (eventName === 'call:disconnected') disconnectHandler = handler;
    });
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'sipuni:janus:51:raw-inbound-call-id',
      janusCallRef: 'raw-inbound-call-id',
      janusSessionKey: 'sip_profile:51',
      provider: 'sipuni',
      sipProfileId: 51,
      callDirection: 'inbound',
      status: 'ringing',
    });

    mountUseCallSession();
    await disconnectHandler?.({
      detail: {
        provider: 'sipuni',
        callRef: 'raw-inbound-call-id',
        sessionKey: 'sip_profile:51',
        sipProfileId: 51,
        callDirection: 'inbound',
        callMediaAccepted: true,
        reason: 'remote_hangup',
      },
    });

    expect(rejectBackendCallMock).toHaveBeenCalledWith(
      'sipuni:janus:51:raw-inbound-call-id',
      expect.objectContaining({
        ended_at: expect.any(String),
        reason: 'remote_hangup',
        status: 'completed',
      })
    );
    expect(callsStore.calls).toEqual([]);
  });

  it('does not let a stale scoped Janus disconnect release the active call on another session', async () => {
    let disconnectHandler;
    addEventListenerMock.mockImplementation((eventName, handler) => {
      if (eventName === 'call:disconnected') disconnectHandler = handler;
    });
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'newer-provider-call-b',
      janusCallRef: 'session-local-call-id',
      janusSessionKey: 'sip_profile:52',
      provider: 'sipuni',
      sipProfileId: 52,
      inboxId: 4770,
      callDirection: 'inbound',
      status: 'in_progress',
    });
    callsStore.setCallActive('newer-provider-call-b');

    mountUseCallSession();
    await disconnectHandler?.({
      detail: {
        provider: 'sipuni',
        callRef: 'session-local-call-id',
        sessionKey: 'sip_profile:51',
        sipProfileId: 51,
        inboxId: 4769,
        callDirection: 'inbound',
        reason: 'remote_hangup',
      },
    });

    expect(rejectBackendCallMock).not.toHaveBeenCalled();
    expect(callsStore.calls).toEqual([
      expect.objectContaining({
        callSid: 'newer-provider-call-b',
        isActive: true,
      }),
    ]);
  });

  it('marks a canonical inbound call answered from the raw Janus accepted stage', async () => {
    let stageHandler;
    addEventListenerMock.mockImplementation((eventName, handler) => {
      if (eventName === 'call:stage') stageHandler = handler;
    });
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'sipuni:janus:51:raw-accepted-inbound-id',
      janusCallRef: 'raw-accepted-inbound-id',
      janusSessionKey: 'sip_profile:51',
      provider: 'sipuni',
      sipProfileId: 51,
      callDirection: 'inbound',
      status: 'connecting',
    });

    mountUseCallSession();
    stageHandler?.({
      detail: {
        provider: 'sipuni',
        callRef: 'raw-accepted-inbound-id',
        sessionKey: 'sip_profile:51',
        sipProfileId: 51,
        callDirection: 'inbound',
        stage: 'accepted',
      },
    });

    expect(callsStore.activeCall).toEqual(
      expect.objectContaining({
        callSid: 'sipuni:janus:51:raw-accepted-inbound-id',
        status: 'in_progress',
        callEvent: 'operator_answered',
        callLeg: 'operator',
        answeredAt: expect.any(String),
      })
    );
    expect(reportBrowserSipAnsweredMock).toHaveBeenCalledWith(
      'sipuni:janus:51:raw-accepted-inbound-id',
      { answered_at: expect.any(String) }
    );
  });

  it('releases the backend call before waiting for browser recording cleanup', async () => {
    let disconnectHandler;
    let resolveClientCleanup;
    addEventListenerMock.mockImplementation((eventName, handler) => {
      if (eventName === 'call:disconnected') disconnectHandler = handler;
    });
    endClientCallMock.mockReturnValue(
      new Promise(resolve => {
        resolveClientCleanup = resolve;
      })
    );
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'call-recording-cleanup-pending',
      provider: 'sipuni',
      callDirection: 'inbound',
    });
    callsStore.setCallActive('call-recording-cleanup-pending');

    mountUseCallSession();
    const disconnectPromise = disconnectHandler?.({
      detail: {
        provider: 'sipuni',
        callRef: 'call-recording-cleanup-pending',
        callMediaAccepted: true,
        reason: 'remote_hangup',
      },
    });
    await Promise.resolve();

    expect(rejectBackendCallMock).toHaveBeenCalledWith(
      'call-recording-cleanup-pending',
      expect.objectContaining({
        ended_at: expect.any(String),
        reason: 'remote_hangup',
        status: 'completed',
      })
    );
    expect(callsStore.calls).toEqual([]);

    resolveClientCleanup();
    await disconnectPromise;
  });

  it('clears the active browser SIP call immediately on remote disconnect while backend release is pending', async () => {
    let disconnectHandler;
    let resolveRelease;
    addEventListenerMock.mockImplementation((eventName, handler) => {
      if (eventName === 'call:disconnected') disconnectHandler = handler;
    });
    rejectBackendCallMock.mockReturnValue(
      new Promise(resolve => {
        resolveRelease = resolve;
      })
    );
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'call-remote-disconnect-pending',
      provider: 'sipuni',
    });
    callsStore.setCallActive('call-remote-disconnect-pending');

    mountUseCallSession();
    const releasePromise = disconnectHandler?.();
    await Promise.resolve();

    expect(callsStore.calls).toEqual([]);
    resolveRelease({ status: 'completed' });
    await releasePromise;
    expect(rejectBackendCallMock).toHaveBeenCalledWith(
      'call-remote-disconnect-pending',
      expect.objectContaining({
        ended_at: expect.any(String),
        reason: 'remote_hangup',
        status: 'completed',
      })
    );
  });

  it('removes a pending outbound browser SIP call when the SIP client disconnects by call ref', async () => {
    let disconnectHandler;
    addEventListenerMock.mockImplementation((eventName, handler) => {
      if (eventName === 'call:disconnected') disconnectHandler = handler;
    });
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'call-pending-outbound-disconnect',
      provider: 'sipuni',
      callDirection: 'outbound',
    });

    mountUseCallSession();
    await disconnectHandler?.({
      detail: {
        provider: 'sipuni',
        callRef: 'call-pending-outbound-disconnect',
        callDirection: 'outbound',
      },
    });

    expect(rejectBackendCallMock).toHaveBeenCalledWith(
      'call-pending-outbound-disconnect',
      expect.objectContaining({
        ended_at: expect.any(String),
        reason: 'sip_outbound_disconnected',
        status: 'failed',
      })
    );
    expect(callsStore.calls).toEqual([]);
  });

  it('completes an accepted outbound Asterisk call when Janus disconnects by call ref', async () => {
    let disconnectHandler;
    addEventListenerMock.mockImplementation((eventName, handler) => {
      if (eventName === 'call:disconnected') disconnectHandler = handler;
    });
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'asterisk_analog:local:accepted-outbound',
      provider: 'asterisk_analog',
      callDirection: 'outbound',
      answeredAt: '2026-07-15T10:10:28.655Z',
    });

    mountUseCallSession();
    await disconnectHandler?.({
      detail: {
        provider: 'asterisk_analog',
        callRef: 'asterisk_analog:local:accepted-outbound',
        callDirection: 'outbound',
        callMediaAccepted: true,
        reason: 'remote_hangup',
      },
    });

    expect(rejectBackendCallMock).toHaveBeenCalledWith(
      'asterisk_analog:local:accepted-outbound',
      expect.objectContaining({
        ended_at: expect.any(String),
        reason: 'remote_hangup',
        status: 'completed',
      })
    );
    expect(reportBrowserSipAnsweredMock).toHaveBeenCalledWith(
      'asterisk_analog:local:accepted-outbound',
      { answered_at: '2026-07-15T10:10:28.655Z' }
    );
    expect(callsStore.calls).toEqual([]);
  });

  it('ignores a provider/SID event when multiple tracked sessions are ambiguous', () => {
    let connectedHandler;
    addEventListenerMock.mockImplementation((eventName, handler) => {
      if (eventName === 'call:connected') connectedHandler = handler;
    });
    const callsStore = useCallsStore();
    callsStore.calls = [
      {
        callSid: 'shared-session-call-ref',
        provider: 'sipuni',
        janusSessionKey: 'sip_profile:51',
        sipProfileId: 51,
        callDirection: 'outbound',
        isActive: false,
      },
      {
        callSid: 'shared-session-call-ref',
        provider: 'sipuni',
        janusSessionKey: 'sip_profile:52',
        sipProfileId: 52,
        callDirection: 'outbound',
        isActive: false,
      },
    ];

    mountUseCallSession();
    connectedHandler?.({
      detail: {
        provider: 'sipuni',
        callRef: 'shared-session-call-ref',
        callDirection: 'outbound',
      },
    });

    expect(callsStore.calls.every(call => call.isActive === false)).toBe(true);
  });

  it('marks an outbound Asterisk call active when Janus reports it connected', async () => {
    let connectedHandler;
    addEventListenerMock.mockImplementation((eventName, handler) => {
      if (eventName === 'call:connected') connectedHandler = handler;
    });
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'asterisk_analog:local:connected-outbound',
      provider: 'asterisk_analog',
      callDirection: 'outbound',
    });

    mountUseCallSession();
    connectedHandler?.({
      detail: {
        provider: 'asterisk_analog',
        callRef: 'asterisk_analog:local:connected-outbound',
        callDirection: 'outbound',
        callMediaAccepted: true,
        sessionKey: 'sip_profile:71',
        sipProfileId: 71,
        inboxId: 4771,
      },
    });

    expect(callsStore.activeCall?.callSid).toBe(
      'asterisk_analog:local:connected-outbound'
    );
    expect(callsStore.calls).toEqual([
      expect.objectContaining({
        callSid: 'asterisk_analog:local:connected-outbound',
        isActive: true,
        janusSessionKey: 'sip_profile:71',
        sipProfileId: 71,
        inboxId: 4771,
      }),
    ]);
  });

  it('maps Janus outbound stages to the existing customer-leg UI model', async () => {
    let stageHandler;
    addEventListenerMock.mockImplementation((eventName, handler) => {
      if (eventName === 'call:stage') stageHandler = handler;
    });
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'sipuni:local:staged-outbound',
      provider: 'sipuni',
      callDirection: 'outbound',
      browserStartState: 'preparing',
    });

    mountUseCallSession();
    stageHandler?.({
      detail: {
        provider: 'sipuni',
        callRef: 'sipuni:local:staged-outbound',
        stage: 'progress',
      },
    });

    expect(callsStore.calls[0]).toEqual(
      expect.objectContaining({
        browserStartState: 'ringing',
        callEvent: 'callee_ringing',
        callLeg: 'callee',
        rawStatus: 'ringing',
      })
    );

    stageHandler?.({
      detail: {
        provider: 'sipuni',
        callRef: 'sipuni:local:staged-outbound',
        stage: 'accepted',
      },
    });

    expect(callsStore.activeCall).toEqual(
      expect.objectContaining({
        callSid: 'sipuni:local:staged-outbound',
        status: 'in_progress',
        browserStartState: 'connected',
        callEvent: 'callee_answered',
        callLeg: 'callee',
        rawStatus: 'answered',
        answeredAt: expect.any(String),
        isActive: true,
      })
    );
    expect(reportBrowserSipAnsweredMock).toHaveBeenCalledWith(
      'sipuni:local:staged-outbound',
      { answered_at: expect.any(String) }
    );
  });

  it('still releases an active browser SIP call when the local RTC hangup fails', async () => {
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'call-local-hangup-failed',
      provider: 'sipuni',
    });
    callsStore.setCallActive('call-local-hangup-failed');
    endClientCallMock.mockRejectedValue(new Error('rtc hangup failed'));
    const callSession = mountUseCallSession();

    await callSession.endCall({
      conversationId: 6,
      inboxId: 4083,
      provider: 'sipuni',
      callSid: 'call-local-hangup-failed',
    });

    expect(endClientCallMock).toHaveBeenCalledWith(
      expect.objectContaining({ provider: 'sipuni', inboxId: 4083 })
    );
    expect(rejectBackendCallMock).toHaveBeenCalledWith(
      'call-local-hangup-failed',
      expect.objectContaining({
        ended_at: expect.any(String),
        reason: 'operator_hangup',
        status: 'completed',
      })
    );
    expect(callsStore.calls).toEqual([]);
  });

  it('ignores duplicate active browser SIP hangup clicks while release is in flight', async () => {
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'call-double-hangup',
      provider: 'sipuni',
    });
    callsStore.setCallActive('call-double-hangup');
    let resolveRelease;
    rejectBackendCallMock.mockReturnValue(
      new Promise(resolve => {
        resolveRelease = resolve;
      })
    );
    const callSession = mountUseCallSession();
    const payload = {
      conversationId: 6,
      inboxId: 4083,
      provider: 'sipuni',
      callSid: 'call-double-hangup',
    };

    const firstRelease = callSession.endCall(payload);
    const secondRelease = callSession.endCall(payload);
    await Promise.resolve();

    expect(rejectBackendCallMock).toHaveBeenCalledTimes(1);
    expect(endClientCallMock).not.toHaveBeenCalled();
    resolveRelease({ status: 'completed' });
    await Promise.all([firstRelease, secondRelease]);
    expect(endClientCallMock).toHaveBeenCalledTimes(1);
    expect(callsStore.calls).toEqual([]);
  });

  it('does not block same-provider same-SID hangups from distinct sessions', async () => {
    const callsStore = useCallsStore();
    const firstCall = {
      conversationId: 16,
      inboxId: 4083,
      provider: 'sipuni',
      callSid: 'shared-session-hangup',
      janusSessionKey: 'sip_profile:61',
      sipProfileId: 61,
    };
    const secondCall = {
      conversationId: 17,
      inboxId: 4084,
      provider: 'sipuni',
      callSid: 'shared-session-hangup',
      janusSessionKey: 'sip_profile:62',
      sipProfileId: 62,
    };
    callsStore.addCall(firstCall);
    callsStore.addCall(secondCall);
    const releaseResolvers = [];
    rejectBackendCallMock.mockImplementation(
      () =>
        new Promise(resolve => {
          releaseResolvers.push(resolve);
        })
    );
    const callSession = mountUseCallSession();

    const firstRelease = callSession.endCall(firstCall);
    const secondRelease = callSession.endCall(secondCall);
    await Promise.resolve();

    expect(rejectBackendCallMock).toHaveBeenCalledTimes(2);
    releaseResolvers.forEach(resolve => resolve({ status: 'completed' }));
    await Promise.all([firstRelease, secondRelease]);
    expect(endClientCallMock).toHaveBeenCalledTimes(2);
    expect(callsStore.calls).toEqual([]);
  });

  it('does not block a different browser SIP call while another hangup release is in flight', async () => {
    const callsStore = useCallsStore();
    callsStore.addCall({ callSid: 'call-first-hangup', provider: 'sipuni' });
    callsStore.addCall({ callSid: 'call-second-hangup', provider: 'sipuni' });
    const releaseResolvers = {};
    rejectBackendCallMock.mockImplementation(
      callSid =>
        new Promise(resolve => {
          releaseResolvers[callSid] = resolve;
        })
    );
    const callSession = mountUseCallSession();

    const firstRelease = callSession.endCall({
      conversationId: 6,
      inboxId: 4083,
      provider: 'sipuni',
      callSid: 'call-first-hangup',
    });
    const secondRelease = callSession.endCall({
      conversationId: 7,
      inboxId: 4083,
      provider: 'sipuni',
      callSid: 'call-second-hangup',
    });
    await Promise.resolve();

    expect(rejectBackendCallMock).toHaveBeenCalledTimes(2);
    expect(endClientCallMock).not.toHaveBeenCalled();
    releaseResolvers['call-first-hangup']({ status: 'completed' });
    releaseResolvers['call-second-hangup']({ status: 'completed' });
    await Promise.all([firstRelease, secondRelease]);
    expect(endClientCallMock).toHaveBeenCalledTimes(2);
    expect(callsStore.calls).toEqual([]);
  });

  it('ignores duplicate incoming browser SIP reject clicks while release is in flight', async () => {
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'call-double-reject',
      provider: 'sipuni',
    });
    let resolveRelease;
    rejectBackendCallMock.mockReturnValue(
      new Promise(resolve => {
        resolveRelease = resolve;
      })
    );
    const callSession = mountUseCallSession();

    const firstRelease = callSession.rejectIncomingCall(callsStore.calls[0]);
    const secondRelease = callSession.rejectIncomingCall(callsStore.calls[0]);
    await secondRelease;

    expect(rejectClientCallMock).toHaveBeenCalledTimes(1);
    expect(rejectBackendCallMock).toHaveBeenCalledTimes(1);
    resolveRelease({ status: 'rejected' });
    await firstRelease;
    expect(callsStore.calls).toEqual([]);
  });

  it('still releases an incoming browser SIP call when local SIP decline throws', async () => {
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'call-local-decline-failed',
      provider: 'sipuni',
    });
    rejectClientCallMock.mockRejectedValue(new Error('sip decline failed'));
    const callSession = mountUseCallSession();

    await callSession.rejectIncomingCall(callsStore.calls[0]);

    expect(rejectClientCallMock).toHaveBeenCalledWith(
      expect.objectContaining({ provider: 'sipuni' })
    );
    expect(rejectBackendCallMock).toHaveBeenCalledWith(
      'call-local-decline-failed',
      {
        reason: 'operator_declined',
        status: 'rejected',
      }
    );
    expect(callsStore.calls).toEqual([]);
  });

  it('releases a claimed inbound browser SIP call when no SIP incoming call is available to answer', async () => {
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'call-no-sip-answer',
      provider: 'sipuni',
      callDirection: 'inbound',
    });
    joinClientCallMock.mockResolvedValue(null);
    const callSession = mountUseCallSession();

    const result = await callSession.joinCall({
      callSid: 'call-no-sip-answer',
      provider: 'sipuni',
      callDirection: 'inbound',
    });

    expect(result).toEqual({
      provider: 'sipuni',
      joinSupported: false,
      reason: 'sip_invite_not_received',
    });
    expect(VoiceAPI.claimIncomingCall).toHaveBeenCalledWith(
      'call-no-sip-answer'
    );
    expect(rejectBackendCallMock).toHaveBeenCalledWith('call-no-sip-answer', {
      reason: 'sip_invite_not_received',
      status: 'no_answer',
    });
    expect(callsStore.calls).toEqual([]);
  });

  it('answers the local pending Sipuni sibling when the clicked card references another profile', async () => {
    const callsStore = useCallsStore();
    const root = {
      callSid: 'root86',
      provider: 'sipuni',
      inboxId: 194,
      sipProfileId: 86,
      janusCallRef: 'invite86',
      janusSessionKey: 'sip_profile:86',
      logicalCallKey: 'broadcast-one',
      callDirection: 'inbound',
      status: 'ringing',
    };
    const local = {
      ...root,
      callSid: 'local80',
      sipProfileId: 80,
      janusCallRef: 'invite80',
      janusSessionKey: 'sip_profile:80',
    };
    callsStore.calls = [root, local];
    hasPendingIncomingCallMock.mockImplementation(
      scope => scope.sipProfileId === 80 && scope.janusCallRef === 'invite80'
    );
    initializeDeviceMock.mockResolvedValue({
      provider: 'sipuni',
      callingSupported: true,
      registered: true,
      sipProfileId: 80,
      sessionKey: 'sip_profile:80',
    });
    VoiceAPI.claimIncomingCall.mockResolvedValue({
      claimed: true,
      sip_profile_id: 80,
      call_ref: 'local80',
      janus_call_ref: 'invite80',
      janus_session_key: 'sip_profile:80',
    });
    const callSession = mountUseCallSession();

    const result = await callSession.joinCall(root);

    expect(result.joinSupported).toBe(true);
    expect(VoiceAPI.claimIncomingCall).toHaveBeenCalledWith('local80');
    expect(joinClientCallMock).toHaveBeenCalledWith(
      expect.objectContaining({
        callRef: 'local80',
        sipProfileId: 80,
        janusCallRef: 'invite80',
        sessionKey: 'sip_profile:80',
      })
    );
    expect(initializeDeviceMock).toHaveBeenCalledWith(
      194,
      expect.objectContaining({ sipProfileId: 80 })
    );
  });

  describe('four Sipuni browsers receiving sibling broadcasts', () => {
    const profiles = [80, 82, 83, 86];
    const permutations = values =>
      values.length
        ? values.flatMap(value =>
            permutations(values.filter(item => item !== value)).map(rest => [
              value,
              ...rest,
            ])
          )
        : [[]];
    it.each(
      profiles.flatMap(local =>
        permutations(profiles).map(order => [local, order])
      )
    )(
      'keeps browser %s actionable in event order %j and answers its own INVITE',
      async (local, order) => {
        const store = useCallsStore();
        const leg = profile => ({
          callSid: `leg-${profile}`,
          provider: 'sipuni',
          inboxId: 194,
          sipProfileId: profile,
          janusCallRef: `invite-${profile}`,
          janusSessionKey: `sip_profile:${profile}`,
          logicalCallKey: 'four-operators',
          callDirection: 'inbound',
          status: 'ringing',
          currentUserId: local,
          operatorCandidateUserIds: profiles,
        });
        hasPendingIncomingCallMock.mockImplementation(
          scope =>
            scope.sipProfileId === local &&
            scope.janusCallRef === `invite-${local}`
        );
        supportsBrowserCallingMock.mockImplementation(
          (provider, scope) => scope.sipProfileId === local
        );
        const session = mountUseCallSession();
        order.forEach(profile => store.addCall(leg(profile)));
        // A late foreign update must never overwrite another physical leg.
        store.handleCallStatusChanged(leg(order[0]));
        expect(store.calls).toHaveLength(4);
        expect(new Set(store.calls.map(call => call.janusCallRef)).size).toBe(
          4
        );
        expect(session.hasActiveCall.value).toBe(false);
        store.calls.forEach(card => {
          expect(session.canHandleCallInBrowser(card)).toBe(true);
          expect(session.isIncomingCallActionableInBrowser(card)).toBe(true);
        });
        initializeDeviceMock.mockResolvedValue({
          provider: 'sipuni',
          callingSupported: true,
          registered: true,
          sipProfileId: local,
          sessionKey: `sip_profile:${local}`,
        });
        VoiceAPI.claimIncomingCall.mockResolvedValue({
          claimed: true,
          sip_profile_id: local,
          call_ref: `leg-${local}`,
          janus_call_ref: `invite-${local}`,
          janus_session_key: `sip_profile:${local}`,
        });
        const result = await session.joinCall(store.calls[0]);
        expect(result.joinSupported).toBe(true);
        expect(VoiceAPI.claimIncomingCall).toHaveBeenCalledWith(`leg-${local}`);
        expect(joinClientCallMock).toHaveBeenCalledWith(
          expect.objectContaining({
            callRef: `leg-${local}`,
            sipProfileId: local,
            janusCallRef: `invite-${local}`,
          })
        );
      }
    );
  });

  it.each(
    [80, 82, 83, 86].flatMap(local =>
      [true, false].map(webhookFirst => [local, webhookFirst])
    )
  )(
    'keeps local browser %s actionable with webhook first %s',
    (local, webhookFirst) => {
      const store = useCallsStore();
      const common = {
        provider: 'sipuni',
        inboxId: 194,
        logicalCallKey: 'webhook-and-browser',
        callDirection: 'inbound',
        status: 'ringing',
      };
      const webhook = { ...common, callSid: 'provider-ref' };
      const browser = {
        ...common,
        callSid: `local-${local}`,
        sipProfileId: local,
        janusCallRef: `invite-${local}`,
        janusSessionKey: `sip_profile:${local}`,
      };
      hasPendingIncomingCallMock.mockImplementation(
        scope =>
          scope.sipProfileId === local &&
          scope.janusCallRef === `invite-${local}`
      );
      supportsBrowserCallingMock.mockImplementation(
        (provider, scope) => scope.sipProfileId === local
      );
      const session = mountUseCallSession();
      (webhookFirst ? [webhook, browser] : [browser, webhook]).forEach(call =>
        store.addCall(call)
      );
      store.handleCallStatusChanged(webhook);
      const card = store.calls.find(call => call.sipProfileId === local);
      expect(card.janusCallRef).toBe(`invite-${local}`);
      expect(session.canHandleCallInBrowser(card)).toBe(true);
      expect(session.isIncomingCallActionableInBrowser(card)).toBe(true);
      expect(session.hasActiveCall.value).toBe(false);
    }
  );

  it('rebinds an early shared card to the claimed local leg before waiting for its INVITE', async () => {
    const callsStore = useCallsStore();
    callsStore.calls = [
      {
        callSid: 'root86',
        provider: 'sipuni',
        inboxId: 194,
        sipProfileId: 86,
        callDirection: 'inbound',
        status: 'ringing',
        logicalCallKey: 'shared-early',
      },
    ];
    VoiceAPI.claimIncomingCall.mockResolvedValue({
      call_ref: 'local80',
      sip_profile_id: 80,
      janus_call_ref: 'invite80',
      janus_session_key: 'sip_profile:80',
      status: 'connecting',
    });
    const callSession = mountUseCallSession();

    const result = await callSession.joinCall({
      callSid: 'root86',
      provider: 'sipuni',
      inboxId: 194,
      callDirection: 'inbound',
    });

    expect(result.joinSupported).toBe(true);
    expect(VoiceAPI.claimIncomingCall).toHaveBeenCalledWith('root86');
    expect(waitForPendingIncomingCallMock).toHaveBeenCalledWith(
      expect.objectContaining({
        sipProfileId: 80,
        janusCallRef: 'invite80',
        sessionKey: 'sip_profile:80',
      }),
      { timeoutMs: 2500 }
    );
    expect(joinClientCallMock).toHaveBeenCalledWith(
      expect.objectContaining({
        callRef: 'local80',
        sipProfileId: 80,
        janusCallRef: 'invite80',
      })
    );
    expect(callsStore.calls.map(call => call.callSid)).toEqual(['local80']);
  });

  it.each([false, true])(
    'discards foreign media hints before claiming an early shared card (report in flight: %s)',
    async reportInFlight => {
      const callsStore = useCallsStore();
      callsStore.calls = [
        {
          callSid: 'root86',
          provider: 'sipuni',
          inboxId: 194,
          sipProfileId: 86,
          janusCallRef: 'invite86',
          janusSessionKey: 'sip_profile:86',
          callDirection: 'inbound',
          status: 'ringing',
          logicalCallKey: 'shared-early',
        },
      ];
      VoiceAPI.claimIncomingCall.mockResolvedValue({
        call_ref: 'local80',
        sip_profile_id: 80,
        janus_call_ref: 'invite80',
        janus_session_key: 'sip_profile:80',
        status: 'connecting',
      });
      hasPendingIncomingCallMock.mockImplementation(
        scope => scope.sipProfileId === 80 && scope.janusCallRef === 'invite80'
      );
      initializeDeviceMock.mockImplementation(async (_, options) =>
        options.sipProfileId === 86
          ? null
          : {
              provider: 'sipuni',
              sipProfileId: 80,
              sessionKey: 'sip_profile:80',
              callingSupported: true,
              registered: true,
            }
      );
      const callSession = mountUseCallSession();
      let finishReport;
      let reporting;
      if (reportInFlight) {
        reportBrowserSipIncomingMock.mockReturnValue(
          new Promise(resolve => {
            finishReport = resolve;
          })
        );
        const incomingHandler = addEventListenerMock.mock.calls.find(
          ([event]) => event === 'call:incoming'
        )[1];
        reporting = incomingHandler({
          detail: {
            provider: 'sipuni',
            inboxId: 194,
            sipProfileId: 80,
            sessionKey: 'sip_profile:80',
            callRef: 'invite80',
          },
        });
      }

      const joining = callSession.joinCall(callsStore.calls[0]);
      await vi.waitFor(() => expect(initializeDeviceMock).toHaveBeenCalled());
      expect(
        initializeDeviceMock.mock.calls.some(
          ([, options]) =>
            options.sipProfileId === 86 ||
            options.sessionKey === 'sip_profile:86'
        )
      ).toBe(false);
      if (reportInFlight) {
        expect(VoiceAPI.claimIncomingCall).not.toHaveBeenCalled();
        finishReport({
          callSid: 'local80',
          provider: 'sipuni',
          inbox_id: 194,
          sip_profile_id: 80,
          janus_call_ref: 'invite80',
          janus_session_key: 'sip_profile:80',
          logical_call_key: 'shared-early',
          status: 'ringing',
        });
        await reporting;
      }
      const result = await joining;

      expect(result.joinSupported).toBe(true);
      expect(waitForPendingIncomingCallMock).toHaveBeenCalledTimes(1);
      expect(
        waitForPendingIncomingCallMock.mock.invocationCallOrder[0]
      ).toBeGreaterThan(VoiceAPI.claimIncomingCall.mock.invocationCallOrder[0]);
      expect(joinClientCallMock.mock.invocationCallOrder[0]).toBeGreaterThan(
        waitForPendingIncomingCallMock.mock.invocationCallOrder[0]
      );
      expect(VoiceAPI.claimIncomingCall).toHaveBeenCalledWith('root86');
      expect(waitForPendingIncomingCallMock).toHaveBeenCalledWith(
        expect.objectContaining({
          sipProfileId: 80,
          janusCallRef: 'invite80',
          sessionKey: 'sip_profile:80',
        }),
        { timeoutMs: 2500 }
      );
      expect(joinClientCallMock).toHaveBeenCalledWith(
        expect.objectContaining({
          callRef: 'local80',
          sipProfileId: 80,
          janusCallRef: 'invite80',
        })
      );
      expect(callsStore.calls.map(call => call.callSid)).toEqual(['local80']);
    }
  );

  it.each(['resolved', 'stalled'])(
    'bounds a %s Sipuni incoming report and clears its deadline',
    async outcome => {
      vi.useFakeTimers();
      const card = {
        callSid: 'root86',
        provider: 'sipuni',
        inboxId: 194,
        sipProfileId: 86,
        janusCallRef: 'invite86',
        janusSessionKey: 'sip_profile:86',
        callDirection: 'inbound',
        status: 'ringing',
      };
      useCallsStore().addCall(card);
      initializeDeviceMock.mockResolvedValue({
        provider: 'sipuni',
        sipProfileId: 80,
        sessionKey: 'sip_profile:80',
        callingSupported: true,
        registered: true,
      });
      hasPendingIncomingCallMock.mockImplementation(
        scope => scope.janusCallRef === 'invite80'
      );
      VoiceAPI.claimIncomingCall.mockResolvedValue({
        call_ref: 'local80',
        sip_profile_id: 80,
        janus_call_ref: 'invite80',
        janus_session_key: 'sip_profile:80',
      });
      let finishReport;
      reportBrowserSipIncomingMock.mockReturnValue(
        new Promise(resolve => {
          finishReport = resolve;
        })
      );
      const callSession = mountUseCallSession();
      const incomingHandler = addEventListenerMock.mock.calls.find(
        ([event]) => event === 'call:incoming'
      )[1];
      const setTimeoutSpy = vi.spyOn(window, 'setTimeout');
      const clearTimeoutSpy = vi.spyOn(window, 'clearTimeout');
      const reporting = incomingHandler({
        detail: {
          provider: 'sipuni',
          inboxId: 194,
          sipProfileId: 80,
          sessionKey: 'sip_profile:80',
          callRef: 'invite80',
        },
      });
      const reportTimer = setTimeoutSpy.mock.results[0].value;
      const joining = callSession.joinCall(card);
      await vi.advanceTimersByTimeAsync(0);
      expect(callSession.isJoining.value).toBe(true);
      expect(VoiceAPI.claimIncomingCall).not.toHaveBeenCalled();

      const reportedCall = {
        callSid: 'local80',
        provider: 'sipuni',
        inbox_id: 194,
        sip_profile_id: 80,
        janus_call_ref: 'invite80',
        status: 'ringing',
      };
      if (outcome === 'resolved') {
        finishReport(reportedCall);
      } else {
        await vi.advanceTimersByTimeAsync(1999);
        expect(VoiceAPI.claimIncomingCall).not.toHaveBeenCalled();
        await vi.advanceTimersByTimeAsync(1);
      }
      await reporting;
      await joining;
      expect(VoiceAPI.claimIncomingCall).toHaveBeenCalledTimes(1);
      expect(callSession.isJoining.value).toBe(false);
      expect(clearTimeoutSpy).toHaveBeenCalledWith(reportTimer);
      setTimeoutSpy.mockRestore();
      clearTimeoutSpy.mockRestore();

      if (outcome === 'stalled') {
        // The old request must not delay another call in the same inbox.
        await callSession.joinCall({ ...card, callSid: 'other-call' });
        expect(VoiceAPI.claimIncomingCall).toHaveBeenCalledTimes(2);
        expect(callSession.isJoining.value).toBe(false);
        const bindCount = bindCurrentCallReferenceMock.mock.calls.length;
        finishReport({ ...reportedCall, callSid: 'late-closed-call' });
        await vi.advanceTimersByTimeAsync(0);
        expect(bindCurrentCallReferenceMock).toHaveBeenCalledTimes(bindCount);
        expect(
          useCallsStore().calls.some(
            call => call.callSid === 'late-closed-call'
          )
        ).toBe(false);
      }
    }
  );

  it.each(['cancel', 'stale-http', 'timeout'])(
    'isolates old Sipuni registration during a broadcast claim: %s',
    async outcome => {
      vi.useFakeTimers();
      const root = {
        callSid: 'train-root',
        provider: 'sipuni',
        inboxId: 194,
        sipProfileId: 86,
        janusCallRef: 'foreign',
        callDirection: 'inbound',
        status: 'ringing',
      };
      useCallsStore().addCall(root);
      initializeDeviceMock.mockResolvedValue({
        provider: 'sipuni',
        sipProfileId: 80,
        sessionKey: 'sip_profile:80',
        callingSupported: true,
        registered: true,
      });
      hasPendingIncomingCallMock.mockReturnValue(true);
      let finishOld;
      let rejectOld;
      reportBrowserSipIncomingMock
        .mockImplementationOnce(
          () =>
            new Promise((resolve, reject) => {
              finishOld = resolve;
              rejectOld = reject;
            })
        )
        .mockResolvedValueOnce({
          call_ref: 'train-local',
          provider: 'sipuni',
          inbox_id: 194,
          sip_profile_id: 80,
          janus_call_ref: 'train-invite',
          status: 'ringing',
        });
      VoiceAPI.claimIncomingCall.mockResolvedValue({
        call_ref: 'train-local',
        sip_profile_id: 80,
        janus_call_ref: 'train-invite',
        janus_session_key: 'sip_profile:80',
      });
      const session = mountUseCallSession();
      const handler = name =>
        addEventListenerMock.mock.calls.find(([event]) => event === name)[1];
      const detail = {
        provider: 'sipuni',
        inboxId: 194,
        sipProfileId: 80,
        sessionKey: 'sip_profile:80',
        callRef: 'train-invite',
      };
      const old = handler('call:incoming')({
        detail: { ...detail, registrationInstanceId: 'A' },
      });
      await handler('call:incoming')({
        detail: {
          ...detail,
          inboxId: '194',
          sipProfileId: '80',
          registrationInstanceId: 'B',
        },
      });
      let finishClaim;
      VoiceAPI.claimIncomingCall.mockImplementationOnce(
        () =>
          new Promise(resolve => {
            finishClaim = resolve;
          })
      );
      const joining = session.joinCall(root);
      await vi.advanceTimersByTimeAsync(0);
      if (outcome === 'cancel') {
        await handler('call:disconnected')({
          detail: { ...detail, registrationInstanceId: 'A' },
        });
        finishOld({ call_ref: 'train-old', provider: 'sipuni' });
      } else if (outcome === 'stale-http') {
        rejectOld({ response: { status: 409 } });
      } else {
        await vi.advanceTimersByTimeAsync(1999);
        expect(VoiceAPI.claimIncomingCall).not.toHaveBeenCalled();
        await vi.advanceTimersByTimeAsync(1);
      }
      await old;
      await vi.advanceTimersByTimeAsync(0);
      expect(
        useCallsStore().calls.some(call => call.callSid === 'train-local')
      ).toBe(true);
      expect(destroyDeviceMock).not.toHaveBeenCalled();
      expect(session.isJoining.value).toBe(true);
      expect(VoiceAPI.claimIncomingCall).toHaveBeenCalledTimes(1);
      finishClaim({
        call_ref: 'train-local',
        sip_profile_id: 80,
        janus_call_ref: 'train-invite',
        janus_session_key: 'sip_profile:80',
      });
      await joining;
      expect(session.isJoining.value).toBe(false);
      expect(joinClientCallMock).toHaveBeenCalledWith(
        expect.objectContaining({
          sipProfileId: 80,
          janusCallRef: 'train-invite',
        })
      );
    }
  );

  it('stores the communication thread returned by an incoming call claim', async () => {
    hasPendingIncomingCallMock.mockReturnValue(true);
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'call-claim-thread',
      janusCallRef: 'raw-call-claim-thread',
      provider: 'sipuni',
      callDirection: 'inbound',
      conversationId: 724,
    });
    initializeDeviceMock.mockResolvedValue({
      provider: 'sipuni',
      callingSupported: true,
      registered: true,
    });
    VoiceAPI.claimIncomingCall.mockResolvedValue({
      claimed: true,
      status: 'in_progress',
      communication_thread_id: 25,
    });
    joinClientCallMock.mockResolvedValue({
      provider: 'sipuni',
      answered: true,
    });
    const callSession = mountUseCallSession();

    const result = await callSession.joinCall({
      conversationId: 724,
      inboxId: 4769,
      callSid: 'call-claim-thread',
      janusCallRef: 'raw-call-claim-thread',
      provider: 'sipuni',
      callDirection: 'inbound',
    });

    expect(callsStore.calls).toMatchObject([
      {
        callSid: 'call-claim-thread',
        status: 'connecting',
        communicationThreadId: 25,
        isActive: true,
      },
    ]);
    expect(result).toMatchObject({
      provider: 'sipuni',
      joinSupported: true,
      communicationThreadId: 25,
    });
  });

  it('does not claim a Sipuni communication thread call when the Janus INVITE is not available', async () => {
    hasPendingIncomingCallMock.mockReturnValue(true);
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'call-claim-thread-waiting-for-invite',
      janusCallRef: 'raw-call-claim-thread-waiting',
      provider: 'sipuni',
      callDirection: 'inbound',
      conversationId: 724,
      communicationThreadId: 25,
      sipProfileId: 42,
    });
    initializeDeviceMock.mockResolvedValue({
      provider: 'sipuni',
      callingSupported: true,
      registered: true,
      sipProfileId: 42,
    });
    waitForPendingIncomingCallMock.mockResolvedValueOnce(null);
    const callSession = mountUseCallSession();

    const result = await callSession.joinCall({
      conversationId: 724,
      inboxId: 4769,
      callSid: 'call-claim-thread-waiting-for-invite',
      janusCallRef: 'raw-call-claim-thread-waiting',
      provider: 'sipuni',
      callDirection: 'inbound',
    });

    expect(result).toEqual({
      provider: 'sipuni',
      joinSupported: false,
      reason: 'sip_invite_not_received',
      communicationThreadId: 25,
    });
    expect(waitForPendingIncomingCallMock).toHaveBeenCalledWith(
      expect.objectContaining({
        provider: 'sipuni',
        inboxId: 4769,
        sipProfileId: 42,
      }),
      { timeoutMs: 2500 }
    );
    expect(VoiceAPI.claimIncomingCall).not.toHaveBeenCalled();
    expect(joinClientCallMock).not.toHaveBeenCalled();
    expect(rejectBackendCallMock).not.toHaveBeenCalled();
    expect(callsStore.calls).toEqual([
      expect.objectContaining({
        callSid: 'call-claim-thread-waiting-for-invite',
        browserJoinSupported: false,
        browserJoinUnsupportedReason: 'sip_invite_not_received',
      }),
    ]);
  });

  it('keeps a Sipuni call visible when Janus preflight fails before claim', async () => {
    hasPendingIncomingCallMock.mockReturnValue(true);
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'call-release-missing-invite-failed',
      janusCallRef: 'raw-call-release-missing-invite',
      provider: 'sipuni',
      callDirection: 'inbound',
      conversationId: 724,
      sipProfileId: 42,
    });
    initializeDeviceMock.mockResolvedValue({
      provider: 'sipuni',
      callingSupported: true,
      registered: true,
      sipProfileId: 42,
    });
    waitForPendingIncomingCallMock.mockResolvedValueOnce(null);
    const callSession = mountUseCallSession();

    const result = await callSession.joinCall({
      conversationId: 724,
      inboxId: 4769,
      callSid: 'call-release-missing-invite-failed',
      janusCallRef: 'raw-call-release-missing-invite',
      provider: 'sipuni',
      callDirection: 'inbound',
    });

    expect(result).toEqual({
      provider: 'sipuni',
      joinSupported: false,
      reason: 'sip_invite_not_received',
    });
    expect(VoiceAPI.claimIncomingCall).not.toHaveBeenCalled();
    expect(joinClientCallMock).not.toHaveBeenCalled();
    expect(rejectBackendCallMock).not.toHaveBeenCalled();
    expect(callsStore.calls).toEqual([
      expect.objectContaining({
        callSid: 'call-release-missing-invite-failed',
        browserJoinSupported: false,
        browserJoinUnsupportedReason: 'sip_invite_not_received',
      }),
    ]);
  });

  it('releases the backend call when the browser SIP answer fails after claim', async () => {
    hasPendingIncomingCallMock.mockReturnValue(true);
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'call-sip-answer-failed',
      janusCallRef: 'raw-call-sip-answer-failed',
      provider: 'sipuni',
      callDirection: 'inbound',
    });
    initializeDeviceMock.mockResolvedValue({
      provider: 'sipuni',
      callingSupported: true,
      registered: true,
    });
    joinClientCallMock.mockRejectedValue(
      new Error('microphone permission denied')
    );
    const callSession = mountUseCallSession();

    const result = await callSession.joinCall({
      callSid: 'call-sip-answer-failed',
      janusCallRef: 'raw-call-sip-answer-failed',
      provider: 'sipuni',
      callDirection: 'inbound',
    });

    expect(result).toEqual({
      provider: 'sipuni',
      joinSupported: false,
      reason: 'browser_webphone_not_ready',
    });
    expect(VoiceAPI.claimIncomingCall).toHaveBeenCalledWith(
      'call-sip-answer-failed'
    );
    expect(rejectBackendCallMock).toHaveBeenCalledWith(
      'call-sip-answer-failed',
      {
        reason: 'browser_webphone_not_ready',
        status: 'no_answer',
      }
    );
    expect(callsStore.calls).toEqual([]);
  });

  it('releases a registered browser SIP call when the delayed SIP INVITE never arrives', async () => {
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'call-registered-waiting-for-invite',
      janusCallRef: 'raw-call-registered-waiting',
      provider: 'sipuni',
      callDirection: 'inbound',
    });
    initializeDeviceMock.mockResolvedValue({
      provider: 'sipuni',
      callingSupported: true,
      registered: true,
    });
    joinClientCallMock.mockResolvedValue(null);
    const callSession = mountUseCallSession();

    const result = await callSession.joinCall({
      callSid: 'call-registered-waiting-for-invite',
      janusCallRef: 'raw-call-registered-waiting',
      provider: 'sipuni',
      callDirection: 'inbound',
    });

    expect(result).toEqual({
      provider: 'sipuni',
      joinSupported: false,
      reason: 'sip_invite_not_received',
    });
    expect(VoiceAPI.claimIncomingCall).toHaveBeenCalledWith(
      'call-registered-waiting-for-invite'
    );
    expect(rejectBackendCallMock).toHaveBeenCalledWith(
      'call-registered-waiting-for-invite',
      {
        reason: 'sip_invite_not_received',
        status: 'no_answer',
      }
    );
    expect(callsStore.calls).toEqual([]);
  });

  it('joins outbound browser SIP calls in the browser without claiming an incoming call first', async () => {
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'call-outbound-browser-join',
      provider: 'sipuni',
      callDirection: 'outbound',
    });
    const callSession = mountUseCallSession();

    const result = await callSession.joinCall({
      conversationId: 6,
      inboxId: 4083,
      callSid: 'call-outbound-browser-join',
      provider: 'sipuni',
      callDirection: 'outbound',
    });

    expect(result).toEqual({
      provider: 'sipuni',
      joinSupported: true,
      waitingForAnswer: true,
    });
    expect(VoiceAPI.claimIncomingCall).not.toHaveBeenCalled();
    expect(joinClientCallMock).toHaveBeenCalledWith(
      expect.objectContaining({
        provider: 'sipuni',
        inboxId: 4083,
        conversationId: 6,
        callRef: 'call-outbound-browser-join',
        callDirection: 'outbound',
      })
    );
    expect(callsStore.activeCall).toBeNull();
    expect(callsStore.calls).toEqual([
      expect.objectContaining({
        browserJoined: true,
        callSid: 'call-outbound-browser-join',
        isActive: false,
      }),
    ]);
  });

  it('fails and dismisses outbound browser SIP calls when the operator SIP INVITE never arrives', async () => {
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'call-outbound-no-sip-invite',
      provider: 'sipuni',
      callDirection: 'outbound',
    });
    joinClientCallMock.mockResolvedValue(null);
    const callSession = mountUseCallSession();

    const result = await callSession.joinCall({
      conversationId: 6,
      inboxId: 4083,
      callSid: 'call-outbound-no-sip-invite',
      provider: 'sipuni',
      callDirection: 'outbound',
    });

    expect(result).toEqual({
      provider: 'sipuni',
      joinSupported: false,
      reason: 'sip_invite_not_received',
      callSid: 'call-outbound-no-sip-invite',
    });
    expect(VoiceAPI.claimIncomingCall).not.toHaveBeenCalled();
    expect(rejectBackendCallMock).toHaveBeenCalledWith(
      'call-outbound-no-sip-invite',
      {
        reason: 'sip_invite_not_received',
        status: 'failed',
      }
    );
    expect(callsStore.calls).toEqual([]);
  });

  it('releases outbound non-browser SIP calls when Janus does not start the call', async () => {
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'sipuni-outbound-no-invite',
      provider: 'sipuni',
      callDirection: 'outbound',
    });
    initializeDeviceMock.mockResolvedValue({
      provider: 'sipuni',
      callingSupported: true,
      registered: true,
    });
    joinClientCallMock.mockResolvedValue(null);
    const callSession = mountUseCallSession();

    const result = await callSession.joinCall({
      conversationId: 6,
      inboxId: 4769,
      callSid: 'sipuni-outbound-no-invite',
      provider: 'sipuni',
      callDirection: 'outbound',
    });

    expect(result).toEqual({
      provider: 'sipuni',
      joinSupported: false,
      reason: 'sip_invite_not_received',
      callSid: 'sipuni-outbound-no-invite',
    });
    expect(VoiceAPI.claimIncomingCall).not.toHaveBeenCalled();
    expect(rejectBackendCallMock).toHaveBeenCalledWith(
      'sipuni-outbound-no-invite',
      {
        reason: 'sip_invite_not_received',
        status: 'failed',
      }
    );
    expect(callsStore.calls).toEqual([]);
  });

  it('releases only the scoped outbound SIP call when a provider SID is reused', async () => {
    const callsStore = useCallsStore();
    [
      [51, 4769],
      [52, 4770],
    ].forEach(([profileId, scopedInboxId]) => {
      callsStore.addCall({
        callSid: 'sipuni-reused-outbound-no-invite',
        provider: 'sipuni',
        callDirection: 'outbound',
        inboxId: scopedInboxId,
        sipProfileId: profileId,
        janusSessionKey: `sip_profile:${profileId}`,
      });
    });
    initializeDeviceMock.mockResolvedValue({
      provider: 'sipuni',
      callingSupported: true,
      registered: true,
      inboxId: 4769,
      sipProfileId: 51,
      sessionKey: 'sip_profile:51',
    });
    joinClientCallMock.mockResolvedValue(null);
    const callSession = mountUseCallSession();

    await callSession.joinCall({
      conversationId: 6,
      inboxId: 4769,
      callSid: 'sipuni-reused-outbound-no-invite',
      provider: 'sipuni',
      callDirection: 'outbound',
      sipProfileId: 51,
      janusSessionKey: 'sip_profile:51',
    });

    expect(callsStore.calls).toEqual([
      expect.objectContaining({
        callSid: 'sipuni-reused-outbound-no-invite',
        sipProfileId: 52,
        janusSessionKey: 'sip_profile:52',
      }),
    ]);
  });

  it('releases outbound Binotel calls when Janus registration fails before SIP INVITE', async () => {
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'binotel-outbound-registration-timeout',
      provider: 'binotel',
      callDirection: 'outbound',
    });
    initializeDeviceMock.mockResolvedValue({
      provider: 'binotel',
      callingSupported: true,
      registered: false,
    });
    joinClientCallMock.mockRejectedValue(new Error('sip_registration_timeout'));
    const callSession = mountUseCallSession();

    const result = await callSession.joinCall({
      conversationId: 6,
      inboxId: 4770,
      callSid: 'binotel-outbound-registration-timeout',
      provider: 'binotel',
      callDirection: 'outbound',
    });

    expect(result).toEqual({
      provider: 'binotel',
      joinSupported: false,
      reason: 'sip_invite_not_received',
      callSid: 'binotel-outbound-registration-timeout',
    });
    expect(VoiceAPI.claimIncomingCall).not.toHaveBeenCalled();
    expect(rejectBackendCallMock).toHaveBeenCalledWith(
      'binotel-outbound-registration-timeout',
      {
        reason: 'sip_invite_not_received',
        status: 'failed',
      }
    );
    expect(callsStore.calls).toEqual([]);
  });

  it('releases outbound Binotel calls when browser SIP initialization fails before SIP INVITE', async () => {
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'binotel-outbound-initialize-timeout',
      provider: 'binotel',
      callDirection: 'outbound',
    });
    initializeDeviceMock.mockRejectedValue(
      new Error('sip_registration_timeout')
    );
    const callSession = mountUseCallSession();

    const result = await callSession.joinCall({
      conversationId: 6,
      inboxId: 4770,
      callSid: 'binotel-outbound-initialize-timeout',
      provider: 'binotel',
      callDirection: 'outbound',
    });

    expect(result).toEqual({
      provider: 'binotel',
      joinSupported: false,
      reason: 'sip_invite_not_received',
      callSid: 'binotel-outbound-initialize-timeout',
    });
    expect(joinClientCallMock).not.toHaveBeenCalled();
    expect(rejectBackendCallMock).toHaveBeenCalledWith(
      'binotel-outbound-initialize-timeout',
      {
        reason: 'sip_invite_not_received',
        status: 'failed',
      }
    );
    expect(callsStore.calls).toEqual([]);
  });

  it('does not release an outbound browser SIP call again when it was already closed while waiting for SIP INVITE', async () => {
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'call-outbound-closed-before-invite',
      provider: 'sipuni',
      callDirection: 'outbound',
    });
    joinClientCallMock.mockImplementation(async () => {
      callsStore.dismissCall('call-outbound-closed-before-invite');
      return null;
    });
    const callSession = mountUseCallSession();

    const result = await callSession.joinCall({
      conversationId: 6,
      inboxId: 4083,
      callSid: 'call-outbound-closed-before-invite',
      provider: 'sipuni',
      callDirection: 'outbound',
    });

    expect(result).toEqual({
      provider: 'sipuni',
      joinSupported: false,
      reason: 'call_closed',
      callSid: 'call-outbound-closed-before-invite',
    });
    expect(rejectBackendCallMock).not.toHaveBeenCalled();
    expect(callsStore.calls).toEqual([]);
  });

  it('cancels pending outbound browser SIP calls without using incoming SIP decline', async () => {
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'call-outbound-cancel',
      provider: 'sipuni',
      callDirection: 'outbound',
      janusCallRef: 'janus-outbound-cancel',
      janusSessionKey: 'sip_profile:cancel',
    });
    const callSession = mountUseCallSession();

    await callSession.rejectIncomingCall(callsStore.calls[0]);

    expect(rejectClientCallMock).not.toHaveBeenCalled();
    expect(endClientCallMock).toHaveBeenCalledWith(
      expect.objectContaining({
        provider: 'sipuni',
        janusCallRef: 'janus-outbound-cancel',
        sessionKey: 'sip_profile:cancel',
      })
    );
    expect(rejectBackendCallMock).toHaveBeenCalledWith('call-outbound-cancel', {
      reason: 'operator_cancelled',
      status: 'cancelled',
    });
    expect(callsStore.calls).toEqual([]);
  });

  it('dismisses a non-actionable call when backend says the operator is not registered', async () => {
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'call-operator-not-registered',
      provider: 'sipuni',
      callDirection: 'inbound',
    });
    VoiceAPI.claimIncomingCall.mockRejectedValue({
      response: {
        data: {
          code: 'OPERATOR_NOT_CANDIDATE',
          details: { reason: 'operator_not_registered' },
        },
      },
    });
    const callSession = mountUseCallSession();

    const result = await callSession.joinCall({
      callSid: 'call-operator-not-registered',
      provider: 'sipuni',
      callDirection: 'inbound',
    });

    expect(result).toEqual({
      provider: 'sipuni',
      joinSupported: false,
      reason: 'operator_not_registered',
    });
    expect(rejectClientCallMock).not.toHaveBeenCalled();
    expect(rejectBackendCallMock).not.toHaveBeenCalled();
    expect(callsStore.calls).toEqual([]);
  });

  it('keeps a Sipuni incoming call retryable when claim is attempted before the operator leg is ready', async () => {
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'sipuni-pre-operator-call',
      provider: 'sipuni',
      callDirection: 'inbound',
      inboxId: 4769,
    });
    initializeDeviceMock.mockResolvedValue({
      provider: 'sipuni',
      callingSupported: true,
      registered: true,
    });
    VoiceAPI.claimIncomingCall.mockRejectedValue({
      response: {
        status: 403,
        data: {
          code: 'OPERATOR_NOT_CANDIDATE',
          details: { reason: 'sipuni_operator_leg_not_ready' },
        },
      },
    });
    const callSession = mountUseCallSession();

    const result = await callSession.joinCall({
      callSid: 'sipuni-pre-operator-call',
      provider: 'sipuni',
      callDirection: 'inbound',
      inboxId: 4769,
    });

    expect(result).toEqual({
      provider: 'sipuni',
      joinSupported: false,
      retryable: true,
      reason: 'sipuni_operator_leg_not_ready',
    });
    expect(joinClientCallMock).not.toHaveBeenCalled();
    expect(rejectBackendCallMock).not.toHaveBeenCalled();
    expect(callsStore.calls).toMatchObject([
      {
        callSid: 'sipuni-pre-operator-call',
        browserJoinSupported: null,
      },
    ]);
  });

  it('dismisses an inbound browser SIP call when backend claim says it is already terminal', async () => {
    const callsStore = useCallsStore();
    callsStore.addCall({
      callSid: 'call-terminal-before-claim',
      provider: 'sipuni',
      callDirection: 'inbound',
    });
    VoiceAPI.claimIncomingCall.mockRejectedValue({
      response: {
        status: 409,
        data: {
          code: 'CALL_NOT_CLAIMABLE',
          details: { status: 'rejected' },
        },
      },
    });
    const callSession = mountUseCallSession();

    const result = await callSession.joinCall({
      callSid: 'call-terminal-before-claim',
      provider: 'sipuni',
      callDirection: 'inbound',
    });

    expect(result).toEqual({
      provider: 'sipuni',
      joinSupported: false,
      reason: 'CALL_NOT_CLAIMABLE',
    });
    expect(rejectClientCallMock).not.toHaveBeenCalled();
    expect(rejectBackendCallMock).not.toHaveBeenCalled();
    expect(callsStore.calls).toEqual([]);
  });

  describe('ringing cards that lost their terminal event', () => {
    const addRingingCall = callsStore =>
      callsStore.addCall({
        callSid: 'beeline:janus:101:call-id-stale',
        provider: 'beeline',
        callDirection: 'inbound',
        status: 'ringing',
        sipProfileId: 101,
        janusSessionKey: 'sip_profile:101',
      });

    it('removes the card after 150 seconds without events when its SIP session is gone', async () => {
      vi.useFakeTimers();
      const callsStore = useCallsStore();
      addRingingCall(callsStore);
      mountUseCallSession();

      await vi.advanceTimersByTimeAsync(140_000);
      expect(callsStore.calls).toHaveLength(1);

      await vi.advanceTimersByTimeAsync(30_000);
      expect(callsStore.calls).toEqual([]);
    });

    it('keeps the card of the leg whose own SIP session still rings', async () => {
      vi.useFakeTimers();
      const callsStore = useCallsStore();
      addRingingCall(callsStore);
      hasPendingIncomingCallMock.mockReturnValue(true);
      mountUseCallSession();

      await vi.advanceTimersByTimeAsync(300_000);

      expect(callsStore.calls).toHaveLength(1);
    });

    it('stops checking when the phone is unmounted', async () => {
      vi.useFakeTimers();
      const callsStore = useCallsStore();
      const expireSpy = vi.spyOn(callsStore, 'expireStaleIncomingCalls');
      mountUseCallSession();
      await vi.advanceTimersByTimeAsync(16_000);
      const checksWhileMounted = expireSpy.mock.calls.length;

      mountedApps.forEach(({ app, element }) => {
        app.unmount();
        element.remove();
      });
      mountedApps = [];
      await vi.advanceTimersByTimeAsync(60_000);

      expect(checksWhileMounted).toBeGreaterThan(0);
      expect(expireSpy).toHaveBeenCalledTimes(checksWhileMounted);
    });
  });

  it('forwards inbound X-OneLink-DID to parameter in reportBrowserSipIncoming for Wazo multi-DID channels', async () => {
    reportBrowserSipIncomingMock.mockResolvedValueOnce({
      callSid: 'wazo:janus:122:invite-new-did',
      status: 'ringing',
      provider: 'wazo',
      inbox_id: 294,
      call_direction: 'inbound',
      from_number: '+77015550199',
      to_number: '+77001001002',
      operator_internal_extension: '1001',
      sip_profile_id: 122,
    });
    mountUseCallSession();
    await Promise.resolve();

    const incomingHandler = addEventListenerMock.mock.calls.find(
      ([eventName]) => eventName === 'call:incoming'
    )?.[1];
    await incomingHandler({
      detail: {
        provider: 'wazo',
        inboxId: 294,
        sipProfileId: 122,
        sessionKey: 'sip_profile:122',
        internalExtension: '1001',
        callRef: 'wazo:janus:122:invite-new-did',
        from: 'sip:+77015550199@wazo.example.test',
        to: '+77001001002',
      },
    });

    expect(reportBrowserSipIncomingMock).toHaveBeenCalledWith(
      expect.objectContaining({
        provider: 'wazo',
        inbox_id: 294,
        call_ref: 'wazo:janus:122:invite-new-did',
        from: 'sip:+77015550199@wazo.example.test',
        to: '+77001001002',
        sip_profile_id: 122,
        internal_extension: '1001',
      })
    );
  });
  const flush = async () => {
    for (let i = 0; i < 40; i += 1) {
      // Drain the async claim chain without advancing application timers.
      // eslint-disable-next-line no-await-in-loop
      await Promise.resolve();
    }
  };
  const deferred = () => {
    let resolve;
    const promise = new Promise(r => {
      resolve = r;
    });
    return { resolve, promise };
  };
  const root = {
    callSid: 'root',
    provider: 'sipuni',
    inboxId: 194,
    sipProfileId: 86,
    janusCallRef: 'foreign',
    janusSessionKey: 'sip_profile:86',
    logicalCallKey: 'group',
    callDirection: 'inbound',
    status: 'ringing',
    registrationInstanceId: 'ROOT',
    janusSessionId: 'ROOT-s',
    janusHandleId: 'ROOT-h',
  };
  const local = {
    provider: 'sipuni',
    inboxId: 194,
    sipProfileId: 80,
    sessionKey: 'sip_profile:80',
    callRef: 'local-raw',
    registrationInstanceId: 'NEW',
    janusSessionId: 'NEW-s',
    janusHandleId: 'NEW-h',
  };
  const payload = {
    provider: 'sipuni',
    call_ref: 'local',
    inbox_id: 194,
    sip_profile_id: 80,
    janus_call_ref: 'local-raw',
    janus_session_key: 'sip_profile:80',
    logical_call_key: 'group',
    status: 'ringing',
    call_direction: 'inbound',
  };
  const prepare = (initial = root) => {
    useCallsStore().addCall(initial);
    initializeDeviceMock.mockResolvedValue({
      provider: 'sipuni',
      sipProfileId: 80,
      sessionKey: 'sip_profile:80',
      callingSupported: true,
      registered: true,
    });
    hasPendingIncomingCallMock.mockImplementation(
      s => s.janusCallRef === 'local-raw'
    );
    const session = mountUseCallSession();
    const send = (type, detail) =>
      addEventListenerMock.mock.calls.find(([name]) => name === type)[1]({
        detail,
      });
    return { session, send, store: useCallsStore() };
  };
  it('preserves local generation when shared card claim starts before local report completes', async () => {
    const claim = deferred();
    VoiceAPI.claimIncomingCall.mockReturnValueOnce(claim.promise);
    const { session, send, store } = prepare();
    const joining = session.joinCall(root);
    await flush();
    reportBrowserSipIncomingMock.mockResolvedValueOnce(payload);
    await send('call:incoming', local);
    store.handleCallStatusChanged({
      ...store.calls.find(c => c.callSid === 'local'),
      status: 'ringing',
      currentUserId: 7,
    });
    claim.resolve(payload);
    await joining;
    const card = store.calls.find(c => c.callSid === 'local');
    expect.soft(card.registrationInstanceId).toBe('NEW');
    await send('call:disconnected', {
      ...local,
      registrationInstanceId: 'OLD',
      janusSessionId: 'OLD-s',
      janusHandleId: 'OLD-h',
    });
    expect(store.calls.some(c => c.callSid === 'local')).toBe(true);
    await send('call:disconnected', local);
    expect(store.calls.some(c => c.callSid === 'local')).toBe(false);
    expect(session.isJoining.value).toBe(false);
  });

  it('keeps replacement registration when same-profile same-Call-ID claim is already in flight', async () => {
    const prior = {
      ...root,
      callSid: 'local',
      sipProfileId: 80,
      janusCallRef: 'local-raw',
      janusSessionKey: 'sip_profile:80',
    };
    const claim = deferred();
    VoiceAPI.claimIncomingCall.mockReturnValueOnce(claim.promise);
    const { session, send, store } = prepare(prior);
    const joining = session.joinCall(prior);
    await flush();
    reportBrowserSipIncomingMock.mockResolvedValueOnce(payload);
    await send('call:incoming', local);
    claim.resolve({ ...payload, communication_thread_id: 91 });
    await joining;
    expect
      .soft(store.calls.find(c => c.callSid === 'local').registrationInstanceId)
      .toBe('NEW');
    await send('call:disconnected', local);
    expect(store.calls.some(c => c.callSid === 'local')).toBe(false);
  });

  it.each([false, true])(
    'keeps incoming generation through report timeout (session generation fields: %s)',
    async sessionHasGeneration => {
      vi.useFakeTimers();
      const prior = {
        ...root,
        callSid: 'local',
        sipProfileId: 80,
        janusCallRef: 'local-raw',
        janusSessionKey: 'sip_profile:80',
      };
      const claim = deferred();
      VoiceAPI.claimIncomingCall.mockReturnValueOnce(claim.promise);
      const { session, send, store } = prepare(prior);
      const joining = session.joinCall(prior);
      await flush();
      getSessionMock.mockReturnValue({
        provider: 'sipuni',
        inboxId: 194,
        sipProfileId: 80,
        sessionKey: 'sip_profile:80',
        registered: true,
        callingSupported: true,
        pendingIncomingCall: true,
        ...(sessionHasGeneration ? local : {}),
      });
      const report = deferred();
      reportBrowserSipIncomingMock.mockReturnValueOnce(report.promise);
      const incoming = send('call:incoming', local);
      claim.resolve(payload);
      await joining;
      expect(joinClientCallMock).toHaveBeenCalled();
      expect(store.calls.find(card => card.callSid === 'local')).toMatchObject({
        registrationInstanceId: 'NEW',
        janusSessionId: 'NEW-s',
        janusHandleId: 'NEW-h',
      });
      await vi.advanceTimersByTimeAsync(2000);
      await incoming;
      await send('call:disconnected', local);
      expect(store.calls.some(card => card.callSid === 'local')).toBe(false);
      expect(rejectBackendCallMock).toHaveBeenCalledWith(
        'local',
        expect.objectContaining({ registration_instance_id: 'NEW' })
      );
    }
  );

  it('forgets incoming identity when the server removes its card', async () => {
    vi.useFakeTimers();
    const prior = {
      ...root,
      callSid: 'local',
      sipProfileId: 80,
      janusCallRef: 'local-raw',
      janusSessionKey: 'sip_profile:80',
    };
    const { session, send, store } = prepare(prior);
    reportBrowserSipIncomingMock.mockReturnValueOnce(deferred().promise);
    const incoming = send('call:incoming', local);
    await vi.advanceTimersByTimeAsync(2000);
    await incoming;
    store.addCall({
      ...prior,
      registrationInstanceId: 'NEW',
      janusSessionId: 'NEW-s',
      janusHandleId: 'NEW-h',
    });
    await flush();
    store.dismissCall('local', 'sipuni', prior);
    await flush();
    store.addCall(prior);
    VoiceAPI.claimIncomingCall.mockResolvedValueOnce(payload);
    await session.joinCall(prior);
    expect(store.calls.find(card => card.callSid === 'local')).toMatchObject({
      registrationInstanceId: 'ROOT',
    });
  });

  it('prefers live session identity to a stale card without an incoming report', async () => {
    const prior = {
      ...root,
      callSid: 'local',
      sipProfileId: 80,
      janusCallRef: 'local-raw',
      janusSessionKey: 'sip_profile:80',
    };
    const { session, store } = prepare(prior);
    getSessionMock.mockReturnValue(local);
    VoiceAPI.claimIncomingCall.mockResolvedValueOnce(payload);
    await session.joinCall(prior);
    expect(store.calls.find(card => card.callSid === 'local')).toMatchObject({
      registrationInstanceId: 'NEW',
      janusSessionId: 'NEW-s',
      janusHandleId: 'NEW-h',
    });
  });

  it('does not release current canonical leg when old pending generation returns the same canonical ref', async () => {
    const old = deferred();
    const { send, store } = prepare();
    reportBrowserSipIncomingMock
      .mockReturnValueOnce(old.promise)
      .mockResolvedValueOnce(payload);
    const a = {
      ...local,
      registrationInstanceId: 'OLD',
      janusSessionId: 'OLD-s',
      janusHandleId: 'OLD-h',
    };
    const pending = send('call:incoming', a);
    await send('call:disconnected', a);
    await send('call:incoming', local);
    old.resolve(payload);
    await pending;
    expect(
      store.calls.find(c => c.callSid === 'local').registrationInstanceId
    ).toBe('NEW');
    expect(rejectBackendCallMock).not.toHaveBeenCalledWith(
      'local',
      expect.anything()
    );
  });

  it('refreshes the replacement generation while joinClientCall is in flight', async () => {
    const joiningClient = deferred();
    joinClientCallMock.mockReturnValueOnce(joiningClient.promise);
    const prior = {
      ...root,
      callSid: 'local',
      sipProfileId: 80,
      janusCallRef: 'local-raw',
      janusSessionKey: 'sip_profile:80',
    };
    const { session, send, store } = prepare(prior);
    VoiceAPI.claimIncomingCall.mockResolvedValueOnce(payload);
    const joining = session.joinCall(prior);
    await flush();
    expect(joinClientCallMock).toHaveBeenCalled();
    reportBrowserSipIncomingMock.mockResolvedValueOnce(payload);
    await send('call:incoming', local);
    joiningClient.resolve({ answered: true, provider: 'sipuni' });
    await joining;
    expect(store.calls.find(card => card.callSid === 'local')).toMatchObject({
      registrationInstanceId: 'NEW',
      janusSessionId: 'NEW-s',
      janusHandleId: 'NEW-h',
    });
    await send('call:disconnected', local);
    expect(store.calls.some(card => card.callSid === 'local')).toBe(false);
  });

  it('fences the delayed release when no replacement owns the superseded leg', async () => {
    const report = deferred();
    const { send } = prepare();
    reportBrowserSipIncomingMock.mockReturnValueOnce(report.promise);
    const pending = send('call:incoming', local);
    await send('call:disconnected', local);
    report.resolve(payload);
    await pending;
    expect(rejectBackendCallMock).toHaveBeenCalledWith(
      'local',
      expect.objectContaining({
        status: 'no_answer',
        registration_instance_id: 'NEW',
        janus_session_id: 'NEW-s',
        janus_handle_id: 'NEW-h',
      })
    );
  });
  it('protects a correlated canonical ref while a newer report still waits', async () => {
    const oldReport = deferred();
    const newReport = deferred();
    const { send } = prepare();
    reportBrowserSipIncomingMock
      .mockReturnValueOnce(oldReport.promise)
      .mockReturnValueOnce(newReport.promise);
    const old = { ...local, registrationInstanceId: 'OLD' };
    const oldIncoming = send('call:incoming', old);
    await send('call:disconnected', old);
    const newIncoming = send('call:incoming', local);
    oldReport.resolve({
      ...payload,
      call_ref: 'sipuni:provider-correlated-call',
    });
    await oldIncoming;
    expect(rejectBackendCallMock).not.toHaveBeenCalled();
    newReport.resolve(payload);
    await newIncoming;
  });

  it('keeps a +2s live Beeline redial ringing with zero SIP decline and lets the operator answer it after Call 1 was claimed', async () => {
    const call1Card = {
      callSid: 'beeline:janus:80:call-51098',
      provider: 'beeline',
      callDirection: 'inbound',
      status: 'ringing',
      accountId: 1,
      inboxId: 194,
      sipProfileId: 80,
      janusSessionKey: 'sip_profile:80',
      logicalCallKey: 'janus-inbound:call-1',
      fromNumber: '+77015556677',
    };
    const { session, send, store } = prepare(call1Card);
    const call1Claimed = {
      call_sid: 'beeline:janus:80:call-51098',
      provider: 'beeline',
      call_direction: 'inbound',
      account_id: 1,
      inbox_id: 194,
      sip_profile_id: 80,
      janus_session_key: 'sip_profile:80',
      logical_call_key: 'janus-inbound:call-1',
      related_call_sids: [
        'beeline:janus:80:call-51098',
        'beeline:janus:81:call-51099',
      ],
      claimed_by_user_id: 99,
    };
    await store.handleCallClaimed(call1Claimed, 7);
    expect(store.calls).toEqual([]);

    const redialEvent = {
      provider: 'beeline',
      inboxId: 194,
      sipProfileId: 80,
      sessionKey: 'sip_profile:80',
      callRef: 'redial-2s-raw',
      janusCallRef: 'redial-2s-raw',
      from: '+77015556677',
      registrationInstanceId: 'REG-2',
      janusSessionId: 'REG-2-s',
      janusHandleId: 'REG-2-h',
    };
    const redialPayload = {
      call_ref: 'beeline:janus:80:call-redial-2s',
      callSid: 'beeline:janus:80:call-redial-2s',
      status: 'ringing',
      provider: 'beeline',
      direction: 'inbound',
      inbox_id: 194,
      sip_profile_id: 80,
      janus_session_key: 'sip_profile:80',
      janus_call_ref: 'redial-2s-raw',
      logical_call_key: 'janus-inbound:redial-2s',
      from_number: '+77015556677',
      route_action: 'operator',
    };
    hasPendingIncomingCallMock.mockReturnValue(true);
    reportBrowserSipIncomingMock.mockResolvedValueOnce(redialPayload);

    await send('call:incoming', redialEvent);

    expect(rejectClientCallMock).not.toHaveBeenCalled();
    expect(store.calls).toHaveLength(1);
    expect(store.calls[0]).toMatchObject({
      callSid: 'beeline:janus:80:call-redial-2s',
      logicalCallKey: 'janus-inbound:redial-2s',
      status: 'ringing',
      isActive: false,
    });

    VoiceAPI.claimIncomingCall.mockResolvedValueOnce(redialPayload);
    joinClientCallMock.mockResolvedValueOnce({
      answered: true,
      provider: 'beeline',
    });

    await session.joinCall(store.calls[0]);

    expect(VoiceAPI.claimIncomingCall).toHaveBeenCalledWith(
      'beeline:janus:80:call-redial-2s'
    );
    expect(joinClientCallMock).toHaveBeenCalled();
    expect(rejectClientCallMock).not.toHaveBeenCalled();
  });
});

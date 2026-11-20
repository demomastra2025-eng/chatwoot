/* eslint-disable max-classes-per-file, class-methods-use-this */
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

const {
  attachMock,
  janusDestroyMock,
  janusReconnectMock,
  pluginDetachMock,
  pluginSendMock,
  pluginHangupMock,
  pluginState,
  janusState,
  updatePresenceMock,
} = vi.hoisted(() => ({
  attachMock: vi.fn(),
  janusDestroyMock: vi.fn(),
  janusReconnectMock: vi.fn(),
  pluginDetachMock: vi.fn(),
  pluginSendMock: vi.fn(),
  pluginHangupMock: vi.fn(),
  pluginState: { options: null },
  janusState: { autoConnect: true, instances: [] },
  updatePresenceMock: vi.fn(() =>
    Promise.resolve({
      presence_update_accepted: true,
      registered_for_routing: true,
    })
  ),
}));

vi.mock('webrtc-adapter', () => ({
  default: { browserDetails: { browser: 'chrome' } },
  browserDetails: { browser: 'chrome' },
}));

vi.mock('janus-gateway', () => {
  class JanusMock {
    constructor(options = {}) {
      this.options = options;
      janusState.instances.push(this);
      if (janusState.autoConnect) {
        window.setTimeout(() => options.success?.(), 0);
      }
    }

    attach(options = {}) {
      pluginState.options = options;
      attachMock(options);
      options.success?.({
        send: pluginSendMock,
        detach: pluginDetachMock,
        hangup: pluginHangupMock,
        createOffer: offerOptions => {
          offerOptions?.success?.({ type: 'offer', sdp: 'mock-sdp' });
        },
        createAnswer: answerOptions => {
          answerOptions?.success?.({ type: 'answer', sdp: 'mock-answer-sdp' });
        },
      });
    }

    reconnect(options = {}) {
      janusReconnectMock(options);
      window.setTimeout(() => options.success?.(), 0);
    }

    destroy() {
      janusDestroyMock();
      this.options.destroyed?.();
    }
  }

  JanusMock.initDone = false;
  JanusMock.init = vi.fn(({ callback }) => {
    JanusMock.initDone = true;
    callback?.();
  });
  JanusMock.attachMediaStream = vi.fn((element, stream) => {
    element.srcObject = stream;
  });

  return { default: JanusMock };
});

vi.mock('./voiceAPIClient', () => ({
  default: {
    rejectIncomingCall: vi.fn(() => Promise.resolve({})),
    uploadWebphoneRecording: vi.fn(() => Promise.resolve({})),
    updateWebphonePresence: updatePresenceMock,
    updateWebphonePresenceOnUnload: vi.fn(() => Promise.resolve(null)),
    releaseWebphoneLeaseOnUnload: vi.fn(() => true),
    getNativeWebphoneToken: vi.fn(),
  },
}));

vi.mock('./janusAiMediaBridge', () => ({
  default: class JanusAiMediaBridgeMock {
    start() {
      return Promise.resolve(this);
    }

    close() {}
  },
}));

import JanusSipVoiceClient, {
  createJanusSipVoiceClient,
} from './janusSipVoiceClient';

const sipuniSession = {
  provider: 'sipuni',
  callingSupported: true,
  janusServer: 'wss://dev.one-link.kz/janus-sipuni',
  recordingStrategy: 'provider_api',
  recordingFallbackStrategy: 'browser_fallback',
  sip: {
    username: '990001000018',
    password: 'test-sip-password',
    host: 'ats01.kz.sipuni.com',
    internalExtension: '502',
  },
};

const flushJanusInitialization = async () => {
  for (let index = 0; index < 3; index += 1) {
    // eslint-disable-next-line no-await-in-loop
    await new Promise(resolve => {
      window.setTimeout(resolve, 0);
    });
  }
};

describe('janusSipVoiceClient stale handle & session recovery', () => {
  let audioPlaySpy;

  beforeEach(async () => {
    audioPlaySpy = vi
      .spyOn(window.HTMLMediaElement.prototype, 'play')
      .mockImplementation(() => Promise.resolve());
    pluginSendMock.mockImplementation(({ message } = {}) => {
      if (message?.request === 'register') {
        window.setTimeout(() => {
          pluginState.options?.onmessage?.({ result: { event: 'registered' } });
        }, 0);
      }
    });
    await JanusSipVoiceClient.destroyDevice();
    janusState.autoConnect = true;
    janusState.instances.length = 0;
    attachMock.mockClear();
    janusDestroyMock.mockClear();
    janusReconnectMock.mockClear();
    pluginDetachMock.mockClear();
    pluginSendMock.mockClear();
    pluginHangupMock.mockClear();
    updatePresenceMock.mockClear();
  });

  afterEach(async () => {
    audioPlaySpy?.mockRestore();
    await JanusSipVoiceClient.destroyDevice();
  });

  it('immediately drops registered=false and tears down stale handle on 447 Wrong state (not registered)', async () => {
    const client = createJanusSipVoiceClient();
    const unregisteredHandler = vi.fn();
    client.addEventListener('call:unregistered', unregisteredHandler);
    await client.initializeDevice(sipuniSession, { inboxId: 4769 });
    await flushJanusInitialization();
    expect(client.sessionState().registered).toBe(true);
    pluginDetachMock.mockClear();
    janusDestroyMock.mockClear();

    pluginState.options?.onmessage?.({
      error_code: 447,
      error: '447 Wrong state (not registered)',
    });

    expect(client.sessionState().registered).toBe(false);
    expect(pluginDetachMock).toHaveBeenCalledTimes(1);
    expect(janusDestroyMock).toHaveBeenCalledTimes(1);
    expect(unregisteredHandler).toHaveBeenCalledWith(
      expect.objectContaining({
        detail: expect.objectContaining({ reason: 'janus_session_lost' }),
      })
    );
  });

  it('immediately drops registered=false without 20s claim backoff on 458 No such handle', async () => {
    const client = createJanusSipVoiceClient();
    const unregisteredHandler = vi.fn();
    client.addEventListener('call:unregistered', unregisteredHandler);
    await client.initializeDevice(sipuniSession, { inboxId: 4769 });
    await flushJanusInitialization();
    janusReconnectMock.mockClear();
    pluginDetachMock.mockClear();
    janusDestroyMock.mockClear();

    janusState.instances[0].options.error(
      new Error(
        '458 No such handle 3022274941122026 in session 8500181207185086'
      )
    );

    expect(client.sessionState().registered).toBe(false);
    expect(janusReconnectMock).not.toHaveBeenCalled();
    expect(pluginDetachMock).toHaveBeenCalledTimes(1);
    expect(janusDestroyMock).toHaveBeenCalledTimes(1);
    expect(unregisteredHandler).toHaveBeenCalledWith(
      expect.objectContaining({
        detail: expect.objectContaining({ reason: 'janus_handle_lost' }),
      })
    );
  });

  it('drops registered=false and tears down transport when plugin ondetached fires', async () => {
    const client = createJanusSipVoiceClient();
    const unregisteredHandler = vi.fn();
    client.addEventListener('call:unregistered', unregisteredHandler);
    await client.initializeDevice(sipuniSession, { inboxId: 4769 });
    await flushJanusInitialization();
    expect(client.sessionState().registered).toBe(true);
    janusDestroyMock.mockClear();

    pluginState.options?.ondetached?.();

    expect(client.sessionState().registered).toBe(false);
    expect(janusDestroyMock).toHaveBeenCalledTimes(1);
    expect(unregisteredHandler).toHaveBeenCalledWith(
      expect.objectContaining({
        detail: expect.objectContaining({ reason: 'janus_handle_detached' }),
      })
    );
  });

  it('rejects register() immediately instead of timing out when Janus send reports Missing handle', async () => {
    const client = createJanusSipVoiceClient();
    pluginSendMock.mockImplementationOnce(({ error }) => {
      error?.('Got error sending message to plugin: Error: Missing handle');
    });

    await expect(
      client.initializeDevice(sipuniSession, { inboxId: 4769 })
    ).rejects.toThrow(/Missing handle/i);
    expect(client.sessionState().registered).toBe(false);
  });
});

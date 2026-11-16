import voiceAPIClient from './voiceAPIClient';

describe('#VoiceAPI virtual PBX remote commit defaults', () => {
  const originalAxios = window.axios;
  const originalFetch = window.fetch;
  const originalPathname = window.location.pathname;
  const axiosMock = {
    defaults: {
      headers: {
        common: {
          'access-token': 'test-access-token',
          client: 'test-client',
          uid: 'operator@example.test',
        },
      },
    },
    get: vi.fn(() => Promise.resolve({ data: { payload: {} } })),
    post: vi.fn(() => Promise.resolve({ data: { payload: {} } })),
    patch: vi.fn(() => Promise.resolve({ data: { payload: {} } })),
    delete: vi.fn(() => Promise.resolve({ data: { payload: {} } })),
  };

  beforeEach(() => {
    window.axios = axiosMock;
    window.fetch = vi.fn(() => Promise.resolve({ ok: true }));
    window.history.pushState({}, '', '/app/accounts/530/settings/inboxes/42');
    axiosMock.get.mockClear();
    axiosMock.post.mockClear();
    axiosMock.patch.mockClear();
    axiosMock.delete.mockClear();
  });

  afterEach(() => {
    window.axios = originalAxios;
    window.fetch = originalFetch;
    window.history.pushState({}, '', originalPathname);
  });

  it('does not request remote provisioning by default', async () => {
    await voiceAPIClient.provisionVirtualPbxChannel(42);

    expect(axiosMock.post).toHaveBeenCalledWith(
      '/api/v1/accounts/530/telephony/virtual_pbx_channels/42/provision',
      { remote_commit: false, include_diagnostics: false }
    );
  });

  it('sends the browser instance when requesting an inbox conference token', async () => {
    await voiceAPIClient.getWebphoneToken(42);

    expect(axiosMock.get).toHaveBeenCalledWith(
      '/api/v1/accounts/530/inboxes/42/conference/token',
      {
        params: { client_instance_id: expect.any(String) },
      }
    );
  });

  it('asks which operators are calling the client of a conversation or thread', async () => {
    axiosMock.get.mockResolvedValueOnce({
      data: { payload: [{ call_id: 'call-1', state: 'calling' }] },
    });

    const items = await voiceAPIClient.getOperatorActivity({
      conversationId: 627,
    });
    await voiceAPIClient.getOperatorActivity({ communicationThreadId: 72 });

    expect(items).toEqual([{ call_id: 'call-1', state: 'calling' }]);
    expect(axiosMock.get).toHaveBeenNthCalledWith(
      1,
      '/api/v1/accounts/530/telephony/calls/operator_activity',
      { params: { conversation_id: 627 } }
    );
    expect(axiosMock.get).toHaveBeenNthCalledWith(
      2,
      '/api/v1/accounts/530/telephony/calls/operator_activity',
      { params: { communication_thread_id: 72 } }
    );
  });

  it('does not request remote create/update/delete mutations by default', async () => {
    await voiceAPIClient.createVirtualPbxChannel({ channel_name: 'PBX' });
    await voiceAPIClient.updateVirtualPbxChannel(42, { channel_name: 'PBX' });
    await voiceAPIClient.deleteVirtualPbxChannel(42, {
      confirm: true,
      dryRun: false,
    });

    expect(axiosMock.post).toHaveBeenCalledWith(
      '/api/v1/accounts/530/telephony/virtual_pbx_channels',
      {
        virtual_pbx_channel: { channel_name: 'PBX' },
        dry_run: false,
        remote_commit: false,
      }
    );
    expect(axiosMock.patch).toHaveBeenCalledWith(
      '/api/v1/accounts/530/telephony/virtual_pbx_channels/42',
      {
        virtual_pbx_channel: { channel_name: 'PBX' },
        dry_run: false,
        remote_commit: false,
      }
    );
    expect(axiosMock.delete).toHaveBeenCalledWith(
      '/api/v1/accounts/530/telephony/virtual_pbx_channels/42',
      {
        params: {
          confirm: true,
          dry_run: false,
          remote_commit: false,
        },
      }
    );
  });

  it('sends the optimistic configuration version outside the channel payload', async () => {
    await voiceAPIClient.updateVirtualPbxChannel(42, {
      expected_configuration_version: 'configuration-v3',
      channel_name: 'PBX',
    });

    expect(axiosMock.patch).toHaveBeenCalledWith(
      '/api/v1/accounts/530/telephony/virtual_pbx_channels/42',
      {
        virtual_pbx_channel: { channel_name: 'PBX' },
        expected_configuration_version: 'configuration-v3',
        dry_run: false,
        remote_commit: false,
      }
    );
  });

  it('uploads browser webphone recordings under the account-scoped telephony call', async () => {
    const blob = new Blob(['recorded-audio'], { type: 'audio/webm' });

    await voiceAPIClient.uploadWebphoneRecording(
      'asterisk_analog:local:call-1',
      blob,
      {
        provider: 'asterisk_analog',
        direction: 'outbound',
        duration_ms: 1200,
      }
    );

    expect(axiosMock.post).toHaveBeenCalledWith(
      '/api/v1/accounts/530/telephony/calls/asterisk_analog%3Alocal%3Acall-1/upload_recording',
      expect.any(FormData),
      { headers: { 'Content-Type': 'multipart/form-data' } }
    );
    const formData = axiosMock.post.mock.calls.at(-1)[1];
    expect(formData.get('recording')).toBeInstanceOf(File);
    expect(formData.get('provider')).toBe('asterisk_analog');
    expect(formData.get('direction')).toBe('outbound');
    expect(formData.get('duration_ms')).toBe('1200');
  });

  it('releases webphone presence with an authenticated keepalive request', async () => {
    await voiceAPIClient.updateWebphonePresenceOnUnload(false, {
      inboxId: 42,
      context: {
        sip_profile_id: 501,
        registration_instance_id: 'registration-501',
      },
    });

    expect(window.fetch).toHaveBeenCalledWith(
      '/api/v1/accounts/530/telephony/webphone/presence',
      expect.objectContaining({
        method: 'POST',
        credentials: 'same-origin',
        keepalive: true,
        headers: expect.objectContaining({
          'access-token': 'test-access-token',
          client: 'test-client',
          uid: 'operator@example.test',
          'Content-Type': 'application/json',
        }),
      })
    );
    expect(JSON.parse(window.fetch.mock.calls[0][1].body)).toEqual({
      registered: false,
      sip_profile_id: 501,
      registration_instance_id: 'registration-501',
      inbox_id: 42,
    });
  });

  it('probes Virtual PBX trunk channel capacity with optional maxProbeChannels', async () => {
    await voiceAPIClient.probeVirtualPbxChannelCapacity(42);
    await voiceAPIClient.probeVirtualPbxChannelCapacity(42, {
      maxProbeChannels: 6,
    });

    expect(axiosMock.post).toHaveBeenNthCalledWith(
      1,
      '/api/v1/accounts/530/telephony/virtual_pbx_channels/42/probe_channel_capacity',
      {}
    );
    expect(axiosMock.post).toHaveBeenNthCalledWith(
      2,
      '/api/v1/accounts/530/telephony/virtual_pbx_channels/42/probe_channel_capacity',
      { max_probe_channels: 6 }
    );
  });
  it('passes the optional incoming generation fence to the reject endpoint', async () => {
    const generation = {
      registration_instance_id: 'registration-A',
      janus_session_id: 'session-A',
      janus_handle_id: 'handle-A',
    };
    await voiceAPIClient.rejectIncomingCall('leg', {
      status: 'no_answer',
      ...generation,
    });
    expect(axiosMock.post).toHaveBeenCalledWith(
      '/api/v1/accounts/530/telephony/webphone/reject',
      {
        call_ref: 'leg',
        status: 'no_answer',
        reason: undefined,
        ...generation,
      }
    );
  });
});

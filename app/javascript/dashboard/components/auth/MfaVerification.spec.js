import axios from 'axios';
import Cookies from 'js-cookie';
import { flushPromises, shallowMount } from '@vue/test-utils';

import login from 'dashboard/i18n/locale/en/login.json';
import MfaVerification from './MfaVerification.vue';

vi.mock('dashboard/composables/useAccount', () => ({
  useAccount: () => ({ isOnChatwootCloud: { value: false } }),
}));

describe('MfaVerification', () => {
  const cookie = 'cw_d_session_info';
  const sessionHeaders = {
    'access-token': 'test-token',
    'token-type': 'Bearer',
    client: 'test-client',
    expiry: Math.floor(Date.now() / 1000) + 60 * 86400,
    uid: 'user@example.test',
  };
  let wrapper;

  beforeEach(() => {
    window.history.replaceState(null, '', '/app/');
    vi.spyOn(axios, 'post').mockResolvedValue({
      data: { data: { id: 1 } },
      headers: { ...sessionHeaders, 'content-type': 'application/json' },
    });
    wrapper = shallowMount(MfaVerification, {
      props: { mfaToken: 'test-mfa-token' },
    });
  });

  afterEach(() => {
    wrapper.unmount();
    vi.restoreAllMocks();
    Cookies.remove(cookie);
    window.history.replaceState(null, '', '/');
  });

  const verifyOtp = async () => {
    await wrapper.get('input').trigger('paste', {
      clipboardData: { getData: () => '123456' },
    });
    await flushPromises();
  };

  it('writes a session-only cookie containing only the authentication headers', async () => {
    const set = vi.spyOn(Cookies, 'set');

    await verifyOtp();

    expect(axios.post).toHaveBeenCalledWith('/auth/sign_in', {
      mfa_token: 'test-mfa-token',
      otp_code: '123456',
    });
    expect(set).toHaveBeenCalledWith(cookie, expect.any(String), {
      sameSite: 'Lax',
    });
    expect(JSON.parse(Cookies.get(cookie))).toEqual(sessionHeaders);
  });

  it('keeps MFA open and explains how to enable cookies when the browser blocks the write', async () => {
    vi.spyOn(Cookies, 'set').mockImplementation(() => undefined);

    await verifyOtp();

    expect(wrapper.text()).toContain(login.LOGIN.API.COOKIE_ERROR);
    expect(wrapper.get('form').exists()).toBe(true);
    expect(
      wrapper.findAll('input').every(input => input.element.value === '')
    ).toBe(true);
  });
});

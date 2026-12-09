import { flushPromises, shallowMount } from '@vue/test-utils';
import Cookies from 'js-cookie';
import * as authHelper from 'v3/helpers/AuthHelper';
import wootAPI from 'v3/api/apiClient';
import store from 'v3/store';
import en from 'dashboard/i18n/locale/en/login.json';
import Login from './Index.vue';

describe('Login with blocked cookies', () => {
  beforeEach(() => {
    window.chatwootConfig = {};
    vi.spyOn(wootAPI, 'post').mockResolvedValue({
      status: 200,
      headers: { expiry: Math.floor(Date.now() / 1000) + 3600 },
      data: { data: { id: 1 } },
    });
    vi.spyOn(Cookies, 'set').mockImplementation(() => undefined);
  });

  afterEach(() => {
    vi.restoreAllMocks();
  });

  it.each([{}, { email: 'person@example.test', ssoAuthToken: 'test-token' }])(
    'keeps the login screen and explains how to enable cookies',
    async props => {
      const redirect = vi.spyOn(authHelper, 'getLoginRedirectURL');
      const wrapper = shallowMount(Login, {
        props,
        global: {
          plugins: [store],
          stubs: ['RouterLink'],
          mocks: {
            $t: key =>
              key === 'LOGIN.API.COOKIE_ERROR'
                ? en.LOGIN.API.COOKIE_ERROR
                : key,
          },
        },
      });

      if (!props.ssoAuthToken) wrapper.vm.submitLogin();

      await flushPromises();

      expect(wrapper.get('[role="alert"]').text()).toBe(
        en.LOGIN.API.COOKIE_ERROR
      );
      expect(wrapper.vm.loginApi.showLoading).toBe(false);
      expect(redirect).not.toHaveBeenCalled();
      wrapper.unmount();
    }
  );
});

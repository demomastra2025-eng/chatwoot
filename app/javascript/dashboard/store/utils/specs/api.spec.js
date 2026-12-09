import Cookies from 'js-cookie';
import { emitter } from 'shared/helpers/mitt';
import { CHATWOOT_SET_USER } from 'dashboard/constants/appEvents';
import { releaseWebphoneWithoutWaiting } from 'dashboard/api/channel/voice/webphoneLogoutRelease';
import {
  AuthCookiePersistenceError,
  clearCookiesOnLogoutTo,
  getLoadingStatus,
  parseAPIErrorResponse,
  setAuthCredentials,
  setLoadingStatus,
  throwErrorMessage,
  parseLinearAPIErrorResponse,
} from '../api';

vi.mock('dashboard/api/channel/voice/webphoneLogoutRelease', () => ({
  releaseWebphoneWithoutWaiting: vi.fn(),
}));

describe('#setAuthCredentials', () => {
  const cookie = 'cw_d_session_info';

  beforeEach(() => {
    vi.useFakeTimers();
    vi.setSystemTime(new Date('2026-12-09T12:00:00Z'));
    Cookies.remove(cookie);
  });

  afterEach(() => {
    vi.restoreAllMocks();
    Cookies.remove(cookie);
    vi.useRealTimers();
  });

  const loginResponse = expiry => ({
    headers: {
      expiry: Math.floor(Date.now() / 1000) + expiry,
      'access-token': 'test-token',
    },
    data: { data: { id: 1 } },
  });

  it.each([
    [-3600, 1],
    [3600, 1],
    [172800, 2],
  ])(
    'persists a cookie with expiry offset %s seconds for %s days',
    (expiry, days) => {
      const set = vi.spyOn(Cookies, 'set');
      const response = loginResponse(expiry);

      setAuthCredentials(response);

      expect(set).toHaveBeenCalledWith(
        cookie,
        JSON.stringify(response.headers),
        {
          expires: days,
          sameSite: 'Lax',
        }
      );
      expect(Cookies.get(cookie)).toBe(JSON.stringify(response.headers));
    }
  );

  it.each([undefined, '{"access-token":"old-token"}'])(
    'rejects a failed write without authenticating from a missing or stale cookie',
    existingCookie => {
      vi.spyOn(Cookies, 'set').mockImplementation(() => undefined);
      vi.spyOn(Cookies, 'get').mockReturnValue(existingCookie);
      const emit = vi.spyOn(emitter, 'emit');

      expect(() => setAuthCredentials(loginResponse(3600))).toThrow(
        AuthCookiePersistenceError
      );
      expect(emit).not.toHaveBeenCalledWith(
        CHATWOOT_SET_USER,
        expect.anything()
      );
    }
  );

  it('surfaces the same login error when writing the cookie throws', () => {
    vi.spyOn(Cookies, 'set').mockImplementation(() => {
      throw new DOMException('Cookie access denied', 'SecurityError');
    });

    expect(() => setAuthCredentials(loginResponse(3600))).toThrow(
      AuthCookiePersistenceError
    );
  });
});

describe('#clearCookiesOnLogoutTo', () => {
  afterEach(() => {
    vi.restoreAllMocks();
    vi.unstubAllGlobals();
  });

  it('starts releasing the browser phone before the session cookies are cleared', () => {
    const order = [];
    releaseWebphoneWithoutWaiting.mockImplementation(() => {
      order.push('release phone');
    });
    vi.spyOn(Cookies, 'remove').mockImplementation(name => {
      order.push(`remove ${name}`);
    });
    vi.stubGlobal('location', { replace: vi.fn() });

    clearCookiesOnLogoutTo('/app/login', { replace: true });

    expect(order[0]).toBe('release phone');
    expect(order).toContain('remove cw_d_session_info');
  });
});

describe('#getLoadingStatus', () => {
  it('returns correct status', () => {
    expect(getLoadingStatus({ fetchAPIloadingStatus: true })).toBe(true);
  });
});

describe('#setLoadingStatus', () => {
  it('set correct status', () => {
    const state = { fetchAPIloadingStatus: true };
    setLoadingStatus(state, false);
    expect(state.fetchAPIloadingStatus).toBe(false);
  });
});

describe('#parseAPIErrorResponse', () => {
  it('returns correct values', () => {
    expect(
      parseAPIErrorResponse({
        response: { data: { message: 'Error Message [message]' } },
      })
    ).toBe('Error Message [message]');

    expect(
      parseAPIErrorResponse({
        response: { data: { error: 'Error Message [error]' } },
      })
    ).toBe('Error Message [error]');

    expect(parseAPIErrorResponse('Error: 422 Failed')).toBe(
      'Error: 422 Failed'
    );
  });
});

describe('#throwErrorMessage', () => {
  it('throws correct error', () => {
    const errorFn = function throwErrorMessageFn() {
      throwErrorMessage({
        response: { data: { message: 'Error Message [message]' } },
      });
    };
    expect(errorFn).toThrow('Error Message [message]');
  });
});

describe('#parseLinearAPIErrorResponse', () => {
  it('returns correct values', () => {
    expect(
      parseLinearAPIErrorResponse(
        {
          response: {
            data: {
              error: {
                errors: [
                  {
                    message: 'Error Message [message]',
                  },
                ],
              },
            },
          },
        },
        'Default Message'
      )
    ).toBe('Error Message [message]');
  });
});

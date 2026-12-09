import fromUnixTime from 'date-fns/fromUnixTime';
import differenceInDays from 'date-fns/differenceInDays';
import Cookies from 'js-cookie';
import { LOCAL_STORAGE_KEYS } from 'dashboard/constants/localStorage';
import { SESSION_STORAGE_KEYS } from 'dashboard/constants/sessionStorage';
import { LocalStorage } from 'shared/helpers/localStorage';
import SessionStorage from 'shared/helpers/sessionStorage';
import { emitter } from 'shared/helpers/mitt';
import { releaseWebphoneWithoutWaiting } from 'dashboard/api/channel/voice/webphoneLogoutRelease';
import {
  ANALYTICS_IDENTITY,
  ANALYTICS_RESET,
  CHATWOOT_RESET,
  CHATWOOT_SET_USER,
} from '../../constants/appEvents';

let isHandlingSessionReplacement = false;
const SESSION_REPLACED_LOGIN_ERROR = 'session-replaced';

export const getLoadingStatus = state => state.fetchAPIloadingStatus;
export const setLoadingStatus = (state, status) => {
  state.fetchAPIloadingStatus = status;
};

export const setUser = user => {
  emitter.emit(CHATWOOT_SET_USER, { user });
  emitter.emit(ANALYTICS_IDENTITY, { user });
};

export const getHeaderExpiry = response =>
  fromUnixTime(response.headers.expiry);

export class AuthCookiePersistenceError extends Error {
  constructor() {
    super(
      'Could not save your login. Allow cookies for this site and try again.'
    );
  }
}

export const setAuthCredentials = (response, { sessionOnly = false } = {}) => {
  const expiryDate = getHeaderExpiry(response);
  const {
    'access-token': accessToken,
    'token-type': tokenType,
    client,
    expiry,
    uid,
  } = response.headers;
  const credentials = JSON.stringify({
    'access-token': accessToken,
    'token-type': tokenType,
    client,
    expiry,
    uid,
  });
  const options = { sameSite: 'Lax' };
  if (!sessionOnly) {
    options.expires = Math.max(differenceInDays(expiryDate, new Date()), 1);
  }

  let persisted = false;
  try {
    Cookies.set('cw_d_session_info', credentials, options);
    persisted = Cookies.get('cw_d_session_info') === credentials;
  } catch {
    // Browsers can throw when cookie access is blocked.
  }

  if (!persisted) {
    throw new AuthCookiePersistenceError();
  }

  setUser(response.data.data, expiryDate);
};

export const clearBrowserSessionCookies = () => {
  Cookies.remove('cw_d_session_info');
  Cookies.remove('auth_data');
  Cookies.remove('user');
};

export const clearLocalStorageOnLogout = () => {
  LocalStorage.remove(LOCAL_STORAGE_KEYS.DRAFT_MESSAGES);
};

export const clearSessionStorageOnLogout = () => {
  SessionStorage.remove(SESSION_STORAGE_KEYS.IMPERSONATION_USER);
};

const resetClientState = () => {
  // Started before the cookies go: the release request carries the session.
  releaseWebphoneWithoutWaiting();
  emitter.emit(CHATWOOT_RESET);
  emitter.emit(ANALYTICS_RESET);
  clearBrowserSessionCookies();
  clearLocalStorageOnLogout();
  clearSessionStorageOnLogout();
};

const redirectBrowserTo = (redirectLink, { replace = false } = {}) => {
  if (replace && typeof window.location.replace === 'function') {
    window.location.replace(redirectLink);
    return;
  }

  window.location = redirectLink;
};

export const deleteIndexedDBOnLogout = async () => {
  let dbs = [];
  try {
    dbs = await window.indexedDB.databases();
    dbs = dbs.map(db => db.name);
  } catch (e) {
    dbs = JSON.parse(localStorage.getItem('cw-idb-names') || '[]');
  }

  dbs.forEach(dbName => {
    const deleteRequest = window.indexedDB.deleteDatabase(dbName);

    deleteRequest.onerror = event => {
      // eslint-disable-next-line no-console
      console.error(`Error deleting database ${dbName}.`, event);
    };

    deleteRequest.onsuccess = () => {
      // eslint-disable-next-line no-console
      console.log(`Database ${dbName} deleted successfully.`);
    };
  });

  localStorage.removeItem('cw-idb-names');
};

export const clearCookiesOnLogout = () => {
  resetClientState();
  const globalConfig = window.globalConfig || {};
  const logoutRedirectLink = globalConfig.LOGOUT_REDIRECT_LINK || '/';
  redirectBrowserTo(logoutRedirectLink);
};

export const clearCookiesOnLogoutTo = (redirectLink, options = {}) => {
  resetClientState();
  redirectBrowserTo(redirectLink, options);
};

export const handleSessionReplaced = ({ message } = {}) => {
  if (isHandlingSessionReplacement) {
    return;
  }

  isHandlingSessionReplacement = true;
  emitter.emit('auth:session_replaced', { message });
  deleteIndexedDBOnLogout();
  clearCookiesOnLogoutTo(`/app/login?error=${SESSION_REPLACED_LOGIN_ERROR}`, {
    replace: true,
  });
};

export const parseAPIErrorResponse = error => {
  if (error?.response?.data?.message) {
    return error?.response?.data?.message;
  }
  if (error?.response?.data?.error) {
    return error?.response?.data?.error;
  }
  if (error?.response?.data?.errors) {
    return error?.response?.data?.errors[0];
  }
  return error;
};

export const throwErrorMessage = error => {
  const errorMessage = parseAPIErrorResponse(error);
  throw new Error(errorMessage);
};

export const parseLinearAPIErrorResponse = (error, defaultMessage) => {
  const errorData = error.response.data;
  const errorMessage = errorData?.error?.errors?.[0]?.message || defaultMessage;
  return errorMessage;
};

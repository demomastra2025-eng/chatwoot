/* eslint-disable no-console */
import NotificationSubscriptions from '../api/notificationSubscription';
import auth from '../api/auth';

export const isIOSDevice = (nav = window.navigator) => {
  if (!nav) return false;
  const ua = nav.userAgent || '';
  const platform = nav.platform || '';
  const maxTouchPoints = nav.maxTouchPoints || 0;
  return (
    /iPad|iPhone|iPod/i.test(ua) ||
    (platform === 'MacIntel' && maxTouchPoints > 1)
  );
};

export const isStandalonePWA = (win = window, nav = window.navigator) => {
  if (!win && !nav) return false;
  const mediaStandalone = Boolean(
    win?.matchMedia && win.matchMedia('(display-mode: standalone)').matches
  );
  const iosStandalone = Boolean(nav?.standalone === true);
  return mediaStandalone || iosStandalone;
};

export const isIOSBrowserRequiringInstall = (
  win = window,
  nav = window.navigator
) => isIOSDevice(nav) && !isStandalonePWA(win, nav);

export const getVapidPublicKey = (win = window) =>
  win?.onelinkConfig?.vapidPublicKey ||
  win?.chatwootConfig?.vapidPublicKey ||
  null;

export const getPushSupportState = (win = window, nav = window.navigator) => {
  if (isIOSBrowserRequiringInstall(win, nav)) {
    return 'ios_install_required';
  }
  if (
    !nav ||
    !('serviceWorker' in nav) ||
    !win ||
    !('PushManager' in win) ||
    !('Notification' in win) ||
    !getVapidPublicKey(win)
  ) {
    return 'unsupported';
  }
  if (win.Notification.permission === 'denied') {
    return 'denied';
  }
  return 'ready';
};

export const ensureServiceWorkerRegistration = async () => {
  if (!('serviceWorker' in navigator) || !('PushManager' in window)) {
    return null;
  }

  let registration = await navigator.serviceWorker.getRegistration('/sw.js');
  if (!registration) {
    registration = await navigator.serviceWorker.register('/sw.js');
  }
  const readyRegistration = await navigator.serviceWorker.ready;
  return readyRegistration || registration;
};

export const verifyServiceWorkerExistence = (callback = () => {}) => {
  if (!('serviceWorker' in navigator)) {
    return;
  }

  if (!('PushManager' in window)) {
    return;
  }

  navigator.serviceWorker
    .register('/sw.js')
    .then(registration => callback(registration))
    .catch(registrationError => {
      console.log('SW registration failed: ', registrationError);
    });
};

export const hasPushPermissions = () => {
  if ('Notification' in window) {
    return Notification.permission === 'granted';
  }
  return false;
};

const generateKeys = str =>
  btoa(String.fromCharCode.apply(null, new Uint8Array(str)))
    .replace(/\+/g, '-')
    .replace(/\//g, '_');

export const getPushSubscriptionPayload = subscription => ({
  subscription_type: 'browser_push',
  subscription_attributes: {
    endpoint: subscription.endpoint,
    p256dh: generateKeys(subscription.getKey('p256dh')),
    auth: generateKeys(subscription.getKey('auth')),
  },
});

export const sendRegistrationToServer = subscription => {
  if (auth.hasAuthCookie()) {
    return NotificationSubscriptions.create(
      getPushSubscriptionPayload(subscription)
    );
  }
  return Promise.resolve(null);
};

export const getCurrentPushSubscription = async () => {
  try {
    const registration = await ensureServiceWorkerRegistration();
    if (!registration?.pushManager) return null;
    return await registration.pushManager.getSubscription();
  } catch (error) {
    console.log('Failed to read push subscription:', error);
    return null;
  }
};

export const registerSubscription = async (
  onSuccess = () => {},
  onError = null
) => {
  const vapidPublicKey = getVapidPublicKey();
  if (!vapidPublicKey) {
    onError?.(new Error('missing_vapid_key'));
    return null;
  }

  try {
    const serviceWorkerRegistration = await ensureServiceWorkerRegistration();
    if (!serviceWorkerRegistration?.pushManager) {
      throw new Error('push_manager_unavailable');
    }

    let subscription =
      await serviceWorkerRegistration.pushManager.getSubscription();
    let createdLocally = false;
    if (!subscription) {
      subscription = await serviceWorkerRegistration.pushManager.subscribe({
        userVisibleOnly: true,
        applicationServerKey: vapidPublicKey,
      });
      createdLocally = true;
    }

    try {
      await sendRegistrationToServer(subscription);
    } catch (serverError) {
      if (createdLocally) {
        await subscription.unsubscribe().catch(() => {});
      }
      throw serverError;
    }

    onSuccess(subscription);
    return subscription;
  } catch (error) {
    console.error('Push subscription registration failed:', error);
    onError?.(error);
    return null;
  }
};

export const unregisterSubscription = async () => {
  if (!('serviceWorker' in navigator)) return null;

  try {
    const registration =
      (await navigator.serviceWorker.getRegistration('/sw.js')) ||
      (await navigator.serviceWorker.ready);
    const subscription = await registration?.pushManager?.getSubscription();
    if (!subscription) return null;

    const { endpoint } = subscription;
    const unsubscribed = await subscription.unsubscribe();
    if (!unsubscribed) {
      throw new Error('push_unsubscribe_failed');
    }
    if (endpoint && auth.hasAuthCookie()) {
      await NotificationSubscriptions.destroyByEndpoint(endpoint);
    }
    return endpoint;
  } catch (error) {
    console.error('Push subscription unsubscribe failed:', error);
    throw error;
  }
};

export const requestPushPermissions = async ({
  onSuccess = () => {},
  onDenied = () => {},
  onError = () => {},
} = {}) => {
  if (
    !('Notification' in window) ||
    !('serviceWorker' in navigator) ||
    !('PushManager' in window)
  ) {
    console.warn('Notification is not supported');
    onError(new Error('unsupported'));
    return null;
  }

  if (Notification.permission === 'granted') {
    return registerSubscription(onSuccess, onError);
  }

  if (Notification.permission === 'denied') {
    onDenied('denied');
    return null;
  }

  try {
    const permission = await Notification.requestPermission();
    if (permission === 'granted') {
      return registerSubscription(onSuccess, onError);
    }
    onDenied(permission);
    return null;
  } catch (error) {
    console.error('Notification permission request failed:', error);
    onError(error);
    return null;
  }
};

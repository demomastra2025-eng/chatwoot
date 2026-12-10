import {
  getPushSupportState,
  isIOSBrowserRequiringInstall,
  isIOSDevice,
  isStandalonePWA,
  registerSubscription,
  requestPushPermissions,
  unregisterSubscription,
} from '../pushHelper';
import NotificationSubscriptions from '../../api/notificationSubscription';
import auth from '../../api/auth';

vi.mock('../../api/notificationSubscription', () => ({
  default: {
    create: vi.fn(() => Promise.resolve({ data: { id: 1 } })),
    destroyByEndpoint: vi.fn(() => Promise.resolve({ status: 200 })),
    sendTestPush: vi.fn(() => Promise.resolve({ data: { ok: true } })),
  },
}));

vi.mock('../../api/auth', () => ({
  default: {
    hasAuthCookie: vi.fn(() => true),
  },
}));

describe('pushHelper', () => {
  const originalNotification = window.Notification;
  const originalPushManager = window.PushManager;
  const originalServiceWorker = navigator.serviceWorker;
  const originalOnelinkConfig = window.onelinkConfig;
  const originalChatwootConfig = window.chatwootConfig;

  const makeMockSubscription = (
    endpoint = 'https://web.push.apple.com/sub-1'
  ) => ({
    endpoint,
    getKey: vi.fn(() => new Uint8Array([1, 2, 3, 4]).buffer),
    unsubscribe: vi.fn(() => Promise.resolve(true)),
  });

  afterEach(() => {
    vi.clearAllMocks();
    Object.defineProperty(window, 'Notification', {
      configurable: true,
      writable: true,
      value: originalNotification,
    });
    Object.defineProperty(window, 'PushManager', {
      configurable: true,
      writable: true,
      value: originalPushManager,
    });
    Object.defineProperty(navigator, 'serviceWorker', {
      configurable: true,
      writable: true,
      value: originalServiceWorker,
    });
    window.onelinkConfig = originalOnelinkConfig;
    window.chatwootConfig = originalChatwootConfig;
  });

  it('detects iOS devices and standalone PWA state accurately', () => {
    const iphoneNav = {
      userAgent: 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_4 like Mac OS X)',
      platform: 'iPhone',
      maxTouchPoints: 5,
      standalone: false,
    };
    const fakeWinBrowser = {
      matchMedia: vi.fn(() => ({ matches: false })),
    };
    const fakeWinStandalone = {
      matchMedia: vi.fn(() => ({ matches: true })),
    };

    expect(isIOSDevice(iphoneNav)).toBe(true);
    expect(isStandalonePWA(fakeWinBrowser, iphoneNav)).toBe(false);
    expect(isIOSBrowserRequiringInstall(fakeWinBrowser, iphoneNav)).toBe(true);
    expect(isStandalonePWA(fakeWinStandalone, iphoneNav)).toBe(true);
    expect(isIOSBrowserRequiringInstall(fakeWinStandalone, iphoneNav)).toBe(
      false
    );
    expect(getPushSupportState(fakeWinBrowser, iphoneNav)).toBe(
      'ios_install_required'
    );
  });

  it('registers /sw.js, subscribes with VAPID key, and posts to API', async () => {
    const mockSub = makeMockSubscription();
    const registration = {
      pushManager: {
        getSubscription: vi.fn(() => Promise.resolve(null)),
        subscribe: vi.fn(() => Promise.resolve(mockSub)),
      },
    };
    const swMock = {
      getRegistration: vi.fn(() => Promise.resolve(null)),
      register: vi.fn(() => Promise.resolve(registration)),
      ready: Promise.resolve(registration),
    };

    Object.defineProperty(navigator, 'serviceWorker', {
      configurable: true,
      value: swMock,
    });
    Object.defineProperty(window, 'PushManager', {
      configurable: true,
      value: function PushManager() {},
    });
    window.onelinkConfig = { vapidPublicKey: new Uint8Array([4, 5, 6]) };

    const onSuccess = vi.fn();
    await registerSubscription(onSuccess);

    expect(swMock.register).toHaveBeenCalledWith('/sw.js');
    expect(registration.pushManager.subscribe).toHaveBeenCalledWith({
      userVisibleOnly: true,
      applicationServerKey: window.onelinkConfig.vapidPublicKey,
    });
    expect(NotificationSubscriptions.create).toHaveBeenCalledWith(
      expect.objectContaining({
        subscription_type: 'browser_push',
        subscription_attributes: expect.objectContaining({
          endpoint: 'https://web.push.apple.com/sub-1',
        }),
      })
    );
    expect(onSuccess).toHaveBeenCalledWith(mockSub);
  });

  it('uses Promise-based Notification.requestPermission and invokes onDenied when rejected by user', async () => {
    const requestPermission = vi.fn(() => Promise.resolve('denied'));
    Object.defineProperty(window, 'Notification', {
      configurable: true,
      value: { permission: 'default', requestPermission },
    });
    Object.defineProperty(window, 'PushManager', {
      configurable: true,
      value: function PushManager() {},
    });
    Object.defineProperty(navigator, 'serviceWorker', {
      configurable: true,
      value: {
        register: vi.fn(),
        getRegistration: vi.fn(),
        ready: Promise.resolve({}),
      },
    });

    const onSuccess = vi.fn();
    const onDenied = vi.fn();
    await requestPushPermissions({ onSuccess, onDenied });

    expect(requestPermission).toHaveBeenCalledTimes(1);
    expect(onSuccess).not.toHaveBeenCalled();
    expect(onDenied).toHaveBeenCalledWith('denied');
  });

  it('unsubscribes locally and deletes browser_push subscription on server by endpoint', async () => {
    const mockSub = makeMockSubscription(
      'https://fcm.googleapis.com/fcm/send/xyz'
    );
    const registration = {
      pushManager: {
        getSubscription: vi.fn(() => Promise.resolve(mockSub)),
      },
    };
    Object.defineProperty(navigator, 'serviceWorker', {
      configurable: true,
      value: {
        getRegistration: vi.fn(() => Promise.resolve(registration)),
        ready: Promise.resolve(registration),
      },
    });
    auth.hasAuthCookie.mockReturnValue(true);

    const endpoint = await unregisterSubscription();
    expect(endpoint).toBe('https://fcm.googleapis.com/fcm/send/xyz');
    expect(mockSub.unsubscribe).toHaveBeenCalledTimes(1);
    expect(NotificationSubscriptions.destroyByEndpoint).toHaveBeenCalledWith(
      'https://fcm.googleapis.com/fcm/send/xyz'
    );
  });

  it('rolls back newly created local push subscription when server registration fails', async () => {
    const mockSub = makeMockSubscription();
    const registration = {
      pushManager: {
        getSubscription: vi.fn(() => Promise.resolve(null)),
        subscribe: vi.fn(() => Promise.resolve(mockSub)),
      },
    };
    Object.defineProperty(navigator, 'serviceWorker', {
      configurable: true,
      value: {
        getRegistration: vi.fn(() => Promise.resolve(registration)),
        register: vi.fn(() => Promise.resolve(registration)),
        ready: Promise.resolve(registration),
      },
    });
    Object.defineProperty(window, 'PushManager', {
      configurable: true,
      value: function PushManager() {},
    });
    window.onelinkConfig = { vapidPublicKey: new Uint8Array([4, 5, 6]) };
    NotificationSubscriptions.create.mockRejectedValueOnce(new Error('500'));

    const onError = vi.fn();
    await registerSubscription(vi.fn(), onError);

    expect(mockSub.unsubscribe).toHaveBeenCalledTimes(1);
    expect(onError).toHaveBeenCalledTimes(1);
  });
});

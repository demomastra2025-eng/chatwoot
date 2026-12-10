/* eslint-disable no-restricted-globals, no-console */
/* globals clients */

self.addEventListener('install', () => {
  self.skipWaiting();
});

self.addEventListener('activate', event => {
  event.waitUntil(self.clients.claim());
});

const parsePushPayload = event => {
  if (!event.data) {
    return { title: 'OneLink', body: '', url: '/' };
  }
  try {
    const parsed = event.data.json();
    if (parsed && typeof parsed === 'object') {
      return parsed;
    }
  } catch (_err) {
    // Fall through to plain text payload
  }
  return {
    title: 'OneLink',
    body: event.data.text() || '',
    url: '/',
  };
};

const resolveSameOriginUrl = rawUrl => {
  const fallback = `${self.location.origin}/`;
  if (!rawUrl || typeof rawUrl !== 'string') {
    return fallback;
  }
  try {
    const parsed = new URL(rawUrl, self.location.origin);
    if (parsed.origin !== self.location.origin) {
      return fallback;
    }
    return parsed.href;
  } catch (_err) {
    return fallback;
  }
};

const isSameOriginClient = client => {
  if (!client || !client.url) return false;
  try {
    return new URL(client.url).origin === self.location.origin;
  } catch (_err) {
    return false;
  }
};

self.addEventListener('push', event => {
  const notification = parsePushPayload(event);
  const title = notification.title || 'OneLink';
  const options = {
    body: notification.body || '',
    icon: notification.icon || '/android-icon-192x192.png',
    badge: '/android-icon-96x96.png',
    tag: notification.tag,
    data: {
      url: resolveSameOriginUrl(notification.url),
    },
  };

  event.waitUntil(self.registration.showNotification(title, options));
});

self.addEventListener('notificationclick', event => {
  const notification = event.notification;
  const resolvedTarget = resolveSameOriginUrl(
    notification.data && notification.data.url
  );
  notification.close();

  event.waitUntil(
    clients
      .matchAll({ type: 'window', includeUncontrolled: true })
      .then(windowClients => {
        const exactClient = windowClients.find(
          client => client.url === resolvedTarget
        );
        if (exactClient && 'focus' in exactClient) {
          return exactClient.focus();
        }

        if (clients.openWindow) {
          return clients.openWindow(resolvedTarget).catch(() => {
            const sameOriginClient = windowClients.find(
              client => isSameOriginClient(client) && 'focus' in client
            );
            return sameOriginClient ? sameOriginClient.focus() : null;
          });
        }

        const sameOriginClient = windowClients.find(
          client => isSameOriginClient(client) && 'focus' in client
        );
        if (sameOriginClient) {
          return sameOriginClient.focus();
        }
        return null;
      })
  );
});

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

self.addEventListener('push', event => {
  const notification = parsePushPayload(event);
  const title = notification.title || 'OneLink';
  const options = {
    body: notification.body || '',
    icon: notification.icon || '/android-icon-192x192.png',
    badge: '/android-icon-96x96.png',
    tag: notification.tag,
    data: {
      url: notification.url || '/',
    },
  };

  event.waitUntil(self.registration.showNotification(title, options));
});

self.addEventListener('notificationclick', event => {
  const notification = event.notification;
  const targetUrl = (notification.data && notification.data.url) || '/';
  notification.close();

  event.waitUntil(
    clients
      .matchAll({ type: 'window', includeUncontrolled: true })
      .then(windowClients => {
        const resolvedTarget = new URL(targetUrl, self.location.origin).href;
        const exactClient = windowClients.find(
          client => client.url === resolvedTarget
        );
        if (exactClient && 'focus' in exactClient) {
          return exactClient.focus();
        }

        const sameOriginClient = windowClients.find(
          client =>
            client.url &&
            client.url.startsWith(self.location.origin) &&
            'focus' in client
        );
        if (sameOriginClient) {
          return sameOriginClient.focus().then(focused => {
            if (focused && 'navigate' in focused) {
              return focused.navigate(resolvedTarget);
            }
            return focused;
          });
        }

        if (clients.openWindow) {
          return clients.openWindow(resolvedTarget);
        }
        return null;
      })
  );
});

import { beforeEach, describe, expect, it, vi } from 'vitest';
import { mount } from '@vue/test-utils';
import { createStore } from 'vuex';

import NotificationsView from './NotificationsView.vue';
import { routes as notificationRoutes } from '../routes';

vi.mock('dashboard/composables', () => ({ useTrack: vi.fn() }));

const notification = extra => ({
  id: 5,
  notification_type: 'conversation_mention',
  primary_actor_id: 420,
  primary_actor_type: 'Conversation',
  primary_actor: { id: 42, inbox_id: 7 },
  ...extra,
});

const buildContext = () => ({
  accountId: 1,
  meta: { unreadCount: 2 },
  $store: { dispatch: vi.fn() },
  $router: { push: vi.fn() },
});

describe('NotificationsView', () => {
  let context;

  beforeEach(() => {
    context = buildContext();
  });

  it('opens a conversation inside a communication thread in the thread view', () => {
    NotificationsView.methods.openConversation.call(
      context,
      notification({ communication_thread_id: 9 })
    );

    expect(context.$store.dispatch).toHaveBeenCalledWith(
      'notifications/read',
      expect.objectContaining({ id: 5, primaryActorId: 420 })
    );
    expect(context.$router.push).toHaveBeenCalledWith(
      expect.stringMatching(
        /^\/app\/accounts\/1\/communication_threads\/9(\?|$)/
      )
    );
  });

  it('keeps regular conversations on the inbox conversation URL', () => {
    NotificationsView.methods.openConversation.call(context, notification());

    expect(context.$router.push).toHaveBeenCalledWith(
      expect.stringMatching(/^\/app\/accounts\/1\/inbox\/7\/conversations\/42/)
    );
  });

  it('mounts notifications_index directly without SettingsWrapper and renders full-width flush layout (VQA-M1)', () => {
    expect(notificationRoutes).toHaveLength(1);
    expect(notificationRoutes[0].name).toBe('notifications_index');
    expect(notificationRoutes[0].children).toBeUndefined();
    expect(notificationRoutes[0].meta.permissions).toEqual([
      'administrator',
      'agent',
      'custom_role',
    ]);

    const dispatch = vi.fn();
    const store = createStore({
      getters: {
        getCurrentAccountId: () => 1,
      },
      modules: {
        notifications: {
          namespaced: true,
          getters: {
            getMeta: () => ({ unreadCount: 3, count: 3, currentPage: 1 }),
            getNotifications: () => [],
            getUIFlags: () => ({ isFetching: false, isUpdating: false }),
          },
          actions: {
            get: dispatch,
          },
        },
      },
    });

    const wrapper = mount(NotificationsView, {
      global: {
        plugins: [store],
        mocks: {
          $t: key => key,
          $route: { path: '/app/accounts/1/notifications' },
        },
        stubs: { PaginationFooter: true, Avatar: true },
      },
    });

    expect(wrapper.classes()).toEqual(
      expect.arrayContaining([
        'flex',
        'h-full',
        'min-h-0',
        'w-full',
        'flex-1',
        'bg-n-surface-1',
      ])
    );
    expect(wrapper.html()).not.toContain('max-w-5xl');
    expect(wrapper.get('header').classes()).toEqual(
      expect.arrayContaining(['min-h-14', 'w-full', 'px-6'])
    );
    expect(
      wrapper.get('[data-test-id="ds-page-header-title-wrap"]').classes()
    ).toContain('min-w-[min(100%,12rem)]');
  });
});

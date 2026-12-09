import { beforeEach, describe, expect, it, vi } from 'vitest';
import { mount, flushPromises } from '@vue/test-utils';
import { nextTick, ref } from 'vue';
import CrmTasksAPI from 'dashboard/api/crm/tasks';
import { emitter } from 'shared/helpers/mitt';
import { BUS_EVENTS } from 'shared/constants/busEvents';

vi.mock('dashboard/api/crm/tasks', () => ({ default: { get: vi.fn() } }));
import { taskBadge, useCrmTaskBadge } from './useCrmTaskBadge';

const createDeferred = () => {
  let resolve;
  let reject;
  const promise = new Promise((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
};

beforeEach(() => {
  CrmTasksAPI.get.mockReset();
});

describe('taskBadge', () => {
  it('hides when no tasks need attention', () =>
    expect(taskBadge(0, 0)).toEqual({ count: null, urgent: false }));
  it('shows today neutrally', () =>
    expect(taskBadge(0, 3)).toEqual({ count: 3, urgent: false }));
  it('includes today in the overdue count', () =>
    expect(taskBadge(2, 3)).toEqual({ count: 5, urgent: true }));
});

describe('reactive task badge', () => {
  it('requests active overdue and today counts and refreshes on task events', async () => {
    CrmTasksAPI.get.mockImplementation(({ time_bucket: bucket }) =>
      Promise.resolve({
        data: { meta: { count: bucket === 'overdue' ? 2 : 3 } },
      })
    );
    let badge;
    const account = ref(4);
    const wrapper = mount({
      setup() {
        badge = useCrmTaskBadge(account);
        return {};
      },
      template: '<div />',
    });
    await flushPromises();
    expect(badge.value).toEqual({ count: 5, urgent: true });
    expect(
      CrmTasksAPI.get.mock.calls.map(([params]) => params.time_bucket)
    ).toEqual(['overdue', 'today']);
    expect(
      CrmTasksAPI.get.mock.calls.every(
        ([params]) => params.task_state === 'active'
      )
    ).toBe(true);
    CrmTasksAPI.get.mockResolvedValue({ data: { meta: { count: 0 } } });
    emitter.emit(BUS_EVENTS.CRM_TASK_REALTIME_EVENT, {});
    await flushPromises();
    expect(badge.value.count).toBeNull();
    wrapper.unmount();
    const calls = CrmTasksAPI.get.mock.calls.length;
    emitter.emit(BUS_EVENTS.CRM_TASK_REALTIME_EVENT, {});
    expect(CrmTasksAPI.get).toHaveBeenCalledTimes(calls);
  });

  it('preserves counts without blinking to zero during same-account focus, poll, and realtime refreshes', async () => {
    vi.useFakeTimers();
    CrmTasksAPI.get.mockImplementation(({ time_bucket: bucket }) =>
      Promise.resolve({
        data: { meta: { count: bucket === 'overdue' ? 1 : 2 } },
      })
    );
    let badge;
    const account = ref(4);
    const wrapper = mount({
      setup() {
        badge = useCrmTaskBadge(account);
        return {};
      },
      template: '<div />',
    });

    try {
      await flushPromises();
      expect(badge.value).toEqual({ count: 3, urgent: true });

      const overdueDeferred = createDeferred();
      const todayDeferred = createDeferred();
      CrmTasksAPI.get.mockImplementation(({ time_bucket: bucket }) =>
        bucket === 'overdue' ? overdueDeferred.promise : todayDeferred.promise
      );

      // Focus refresh for the same account must keep showing 3 while in-flight
      window.dispatchEvent(new Event('focus'));
      await nextTick();
      expect(badge.value).toEqual({ count: 3, urgent: true });

      // Visibility & realtime refresh must also keep showing 3 while in-flight
      document.dispatchEvent(new Event('visibilitychange'));
      emitter.emit(BUS_EVENTS.CRM_TASK_REALTIME_EVENT, {});
      await vi.advanceTimersByTimeAsync(60000);
      await nextTick();
      expect(badge.value).toEqual({ count: 3, urgent: true });

      overdueDeferred.resolve({ data: { meta: { count: 0 } } });
      todayDeferred.resolve({ data: { meta: { count: 4 } } });
      await flushPromises();
      expect(badge.value).toEqual({ count: 4, urgent: false });

      // Transient network error on same account must not flash badge to 0
      CrmTasksAPI.get.mockRejectedValue(new Error('network error'));
      window.dispatchEvent(new Event('focus'));
      await flushPromises();
      expect(badge.value).toEqual({ count: 4, urgent: false });
    } finally {
      wrapper.unmount();
      vi.useRealTimers();
    }
  });

  it('preserves first successful refresh when an overlapping same-account refresh fails', async () => {
    CrmTasksAPI.get.mockImplementation(({ time_bucket: bucket }) =>
      Promise.resolve({
        data: { meta: { count: bucket === 'overdue' ? 1 : 2 } },
      })
    );
    let badge;
    const wrapper = mount({
      setup() {
        badge = useCrmTaskBadge(ref(4));
        return {};
      },
      template: '<div />',
    });

    try {
      await flushPromises();
      expect(badge.value).toEqual({ count: 3, urgent: true });

      const firstOverdue = createDeferred();
      const firstToday = createDeferred();
      let refreshAttempt = 0;
      CrmTasksAPI.get.mockImplementation(({ time_bucket: bucket }) => {
        if (refreshAttempt < 2) {
          refreshAttempt += 1;
          return bucket === 'overdue'
            ? firstOverdue.promise
            : firstToday.promise;
        }
        return Promise.reject(new Error('trailing transient error'));
      });

      // Trigger first refresh, then trigger overlapping refresh while first is in-flight
      window.dispatchEvent(new Event('focus'));
      emitter.emit(BUS_EVENTS.CRM_TASK_REALTIME_EVENT, {});

      // First refresh succeeds with new count 5, then trailing refresh fails
      firstOverdue.resolve({ data: { meta: { count: 0 } } });
      firstToday.resolve({ data: { meta: { count: 5 } } });
      await flushPromises();

      expect(badge.value).toEqual({ count: 5, urgent: false });
    } finally {
      wrapper.unmount();
    }
  });

  it('resets counts immediately on account switch and logout', async () => {
    CrmTasksAPI.get.mockImplementation(({ time_bucket: bucket }) =>
      Promise.resolve({
        data: { meta: { count: bucket === 'overdue' ? 2 : 1 } },
      })
    );
    let badge;
    const account = ref(4);
    const wrapper = mount({
      setup() {
        badge = useCrmTaskBadge(account);
        return {};
      },
      template: '<div />',
    });

    try {
      await flushPromises();
      expect(badge.value).toEqual({ count: 3, urgent: true });

      // Switch to another account with pending response -> resets immediately
      const nextOverdue = createDeferred();
      const nextToday = createDeferred();
      CrmTasksAPI.get.mockImplementation(({ time_bucket: bucket }) =>
        bucket === 'overdue' ? nextOverdue.promise : nextToday.promise
      );

      account.value = 7;
      await nextTick();
      expect(badge.value).toEqual({ count: null, urgent: false });

      nextOverdue.resolve({ data: { meta: { count: 0 } } });
      nextToday.resolve({ data: { meta: { count: 2 } } });
      await flushPromises();
      expect(badge.value).toEqual({ count: 2, urgent: false });

      // Logout / no account -> resets immediately without calling API
      const callsBeforeLogout = CrmTasksAPI.get.mock.calls.length;
      account.value = null;
      await flushPromises();
      expect(badge.value).toEqual({ count: null, urgent: false });
      expect(CrmTasksAPI.get).toHaveBeenCalledTimes(callsBeforeLogout);
    } finally {
      wrapper.unmount();
    }
  });
});

describe('task badge clock boundaries', () => {
  it('refreshes at midnight, at the due time and on return, and cleans up', async () => {
    vi.useFakeTimers();
    vi.setSystemTime(new Date('2026-11-29T23:59:30Z'));
    const midnight = new Date('2026-11-30T00:00:00Z').getTime();
    const dueAt = new Date('2026-11-30T00:01:00Z').getTime();
    CrmTasksAPI.get.mockImplementation(({ time_bucket: bucket }) => {
      const now = Date.now();
      const count =
        bucket === 'overdue'
          ? Number(now > dueAt)
          : Number(now >= midnight && now <= dueAt);
      return Promise.resolve({ data: { meta: { count } } });
    });
    let badge;
    const wrapper = mount({
      setup() {
        badge = useCrmTaskBadge(ref(4));
        return {};
      },
      template: '<div />',
    });
    try {
      await flushPromises();
      expect(badge.value).toEqual({ count: null, urgent: false });
      await vi.advanceTimersByTimeAsync(60000);
      await flushPromises();
      expect(badge.value).toEqual({ count: 1, urgent: false });
      await vi.advanceTimersByTimeAsync(60000);
      await flushPromises();
      expect(badge.value).toEqual({ count: 1, urgent: true });
      const calls = CrmTasksAPI.get.mock.calls.length;
      window.dispatchEvent(new Event('focus'));
      document.dispatchEvent(new Event('visibilitychange'));
      await flushPromises();
      expect(CrmTasksAPI.get.mock.calls.length).toBeGreaterThan(calls);
      wrapper.unmount();
      const after = CrmTasksAPI.get.mock.calls.length;
      await vi.advanceTimersByTimeAsync(60000);
      window.dispatchEvent(new Event('focus'));
      document.dispatchEvent(new Event('visibilitychange'));
      expect(CrmTasksAPI.get).toHaveBeenCalledTimes(after);
    } finally {
      wrapper.unmount();
      vi.useRealTimers();
    }
  });
});

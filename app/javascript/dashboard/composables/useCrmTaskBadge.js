import { computed, onBeforeUnmount, onMounted, ref, watch } from 'vue';
import CrmTasksAPI from 'dashboard/api/crm/tasks';
import { emitter } from 'shared/helpers/mitt';
import { BUS_EVENTS } from 'shared/constants/busEvents';

export const taskBadge = (overdue, today) => ({
  count: overdue + today || null,
  urgent: overdue > 0,
});

export const useCrmTaskBadge = accountId => {
  const overdue = ref(0);
  const today = ref(0);
  let generation = 0;
  let lastAccountId = accountId.value;
  let inFlightAccountId = null;
  let pendingRefresh = false;

  const resetCounts = () => {
    overdue.value = 0;
    today.value = 0;
  };

  const refresh = async () => {
    const activeAccountId = accountId.value;
    if (!activeAccountId) {
      generation += 1;
      inFlightAccountId = null;
      pendingRefresh = false;
      lastAccountId = activeAccountId;
      resetCounts();
      return;
    }

    if (activeAccountId !== lastAccountId) {
      generation += 1;
      inFlightAccountId = null;
      pendingRefresh = false;
      lastAccountId = activeAccountId;
      resetCounts();
    } else if (inFlightAccountId === activeAccountId) {
      pendingRefresh = true;
      return;
    }

    generation += 1;
    const current = generation;
    inFlightAccountId = activeAccountId;
    pendingRefresh = false;

    try {
      const results = await Promise.all(
        ['overdue', 'today'].map(timeBucket =>
          CrmTasksAPI.get({
            time_bucket: timeBucket,
            task_state: 'active',
            per_page: 1,
          })
        )
      );
      if (current !== generation || accountId.value !== activeAccountId) return;
      overdue.value = Number(results[0].data.meta?.count || 0);
      today.value = Number(results[1].data.meta?.count || 0);
    } catch {
      // Preserve current counts on transient same-account refresh failures;
      // account switch and logout already reset above so another account's badge never leaks.
    } finally {
      if (current === generation && inFlightAccountId === activeAccountId) {
        inFlightAccountId = null;
        if (pendingRefresh && accountId.value === activeAccountId) {
          pendingRefresh = false;
          refresh();
        }
      }
    }
  };

  watch(accountId, refresh, { immediate: true });
  emitter.on(BUS_EVENTS.CRM_TASK_REALTIME_EVENT, refresh);
  let timer;
  const refreshWhenVisible = () => {
    if (document.visibilityState === 'visible') refresh();
  };
  onMounted(() => {
    timer = setInterval(refresh, 60000);
    document.addEventListener('visibilitychange', refreshWhenVisible);
    window.addEventListener('focus', refresh);
  });
  onBeforeUnmount(() => {
    clearInterval(timer);
    document.removeEventListener('visibilitychange', refreshWhenVisible);
    window.removeEventListener('focus', refresh);
    generation += 1;
    inFlightAccountId = null;
    pendingRefresh = false;
    emitter.off(BUS_EVENTS.CRM_TASK_REALTIME_EVENT, refresh);
  });
  return computed(() => taskBadge(overdue.value, today.value));
};

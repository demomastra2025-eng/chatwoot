import { flushPromises, shallowMount } from '@vue/test-utils';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ref } from 'vue';

const { referencesStore, runtime, taskFieldDefinitions, actionCableRuntime } =
  vi.hoisted(() => ({
    actionCableRuntime: { createConsumer: vi.fn() },
    referencesStore: {
      loadFieldDefinitions: vi.fn(),
      loadTaskStatuses: vi.fn(),
      loadTaskTypes: vi.fn(),
      taskFieldDefinitions: [],
      taskStatuses: [
        { id: 1, code: 'todo', category: 'open', default: true },
        { id: 2, code: 'done', category: 'done' },
      ],
      taskTypes: [
        { id: 10, code: 'task', name: 'Task', active: true, default: true },
      ],
    },
    runtime: {
      accountId: null,
      accountTimezone: 'Asia/Almaty',
      locale: 'en',
      dispatch: vi.fn(),
      routeQuery: {},
      routerPush: vi.fn(),
      routerReplace: vi.fn(),
      settingsAccess: true,
      renderTranslationParams: false,
      isAdmin: true,
    },
    taskFieldDefinitions: [],
  }));

vi.mock('vue-i18n', () => ({
  useI18n: () => ({
    locale: { value: runtime.locale },
    t: (key, params) =>
      runtime.renderTranslationParams && params
        ? key + ' ' + Object.values(params).join(' · ')
        : key,
  }),
}));
vi.mock('dashboard/composables/useAdmin', () => ({
  useAdmin: () => ({ isAdmin: ref(runtime.isAdmin) }),
}));
vi.mock('vue-router', () => ({
  useRoute: () => ({ query: runtime.routeQuery, params: { accountId: 1 } }),
  useRouter: () => ({
    push: runtime.routerPush,
    replace: runtime.routerReplace,
  }),
}));
vi.mock('dashboard/api/crm/tasks', () => ({
  default: Object.fromEntries(
    [
      'get',
      'show',
      'timeline',
      'create',
      'update',
      'saveForm',
      'assign',
      'complete',
      'reschedule',
      'changeStatus',
    ].map(key => [key, vi.fn()])
  ),
}));
vi.mock('dashboard/api/crm/deals', () => ({ default: { get: vi.fn() } }));
vi.mock('dashboard/api/contacts', () => ({
  default: {
    get: vi.fn().mockResolvedValue({ data: { payload: [] } }),
    search: vi.fn().mockResolvedValue({ data: { payload: [] } }),
    show: vi.fn().mockResolvedValue({ data: { payload: null } }),
  },
}));
vi.mock('dashboard/api/scheduling/appointments', () => ({
  default: {
    get: vi.fn().mockResolvedValue({ data: { payload: [] } }),
    show: vi.fn().mockResolvedValue({ data: { payload: null } }),
  },
}));
vi.mock('dashboard/composables', () => ({ useAlert: vi.fn() }));
vi.mock('dashboard/composables/usePolicy', () => ({
  usePolicy: () => ({
    checkPermissions: permissions =>
      permissions.includes('crm_settings_view') ? runtime.settingsAccess : true,
  }),
}));
vi.mock('dashboard/composables/store', () => ({
  useMapGetter: key => {
    const values = {
      getCurrentAccountId: runtime.accountId,
      getCurrentUser: ref({ id: 1 }),
      'accounts/getAccount': ref(() => ({
        settings: { reporting_timezone: runtime.accountTimezone },
      })),
      'agents/getAgents': ref([{ id: 1, name: 'Test agent' }]),
    };
    return values[key] || ref(null);
  },
  useStore: () => ({ dispatch: runtime.dispatch }),
}));
vi.mock('dashboard/stores/crm/references', () => ({
  useCrmReferencesStore: () => referencesStore,
}));
vi.mock('@rails/actioncable', () => ({
  createConsumer: actionCableRuntime.createConsumer,
}));
vi.mock('dashboard/composables/useImpersonation', () => ({
  useImpersonation: () => ({ isImpersonating: { value: false } }),
}));
vi.mock('dashboard/store/utils/api', async importOriginal => {
  const api = await importOriginal();
  return {
    ...api,
    handleSessionReplaced: vi.fn(),
  };
});
vi.mock('dashboard/stores/whatsappCalls', () => ({
  useWhatsappCallsStore: vi.fn(),
  getOutboundCallState: vi.fn(),
}));
vi.mock('dashboard/stores/calls', () => ({
  useCallsStore: vi.fn(),
}));
vi.mock('dashboard/composables/useWhatsappCallSession', () => ({
  clearPreparedInboundAgentAnswer: vi.fn(),
  handleAgentOffer: vi.fn(),
  handleMediaLegClosed: vi.fn(),
  isMediaLegClosedError: vi.fn(() => false),
  prewarmInboundAgentAnswerForCall: vi.fn(),
  startCallRecording: vi.fn(),
}));
vi.mock('dashboard/api/whatsappCalls', () => ({
  default: { reconnect: vi.fn() },
}));
vi.mock('dashboard/helper/AudioAlerts/faviconHelper', () => ({
  startFaviconBlinking: vi.fn(),
  stopFaviconBlinking: vi.fn(),
}));

import ActionCableConnector from 'dashboard/helper/actionCable';
import CrmTasksAPI from 'dashboard/api/crm/tasks';
import CrmDealsAPI from 'dashboard/api/crm/deals';
import { useAlert } from 'dashboard/composables';
import { emitter } from 'shared/helpers/mitt';
import { BUS_EVENTS } from 'shared/constants/busEvents';
import CrmDealTasksPanel from 'dashboard/components-next/CRM/CrmDealTasksPanel.vue';
import CrmTaskCompletionDialog from 'dashboard/components-next/CRM/CrmTaskCompletionDialog.vue';
import CrmTasksPage from './pages/CrmTasksPage.vue';

const initialTask = {
  id: 7,
  accountId: 1,
  contextKind: 'sales',
  dealId: 4,
  lockVersion: 1,
  activityType: 'task',
  taskTypeId: 10,
  statusId: 1,
  title: 'Original',
  description: 'Description',
  assigneeId: 1,
  allDay: false,
  dueAt: null,
  dueOn: null,
  startAt: null,
  customAttributes: { nested: { value: 'original' } },
  externalRef: 'provider-ref',
};
const response = payload => {
  const count = Array.isArray(payload)
    ? payload.length
    : Number(Boolean(payload));
  return {
    data: {
      meta: {
        as_of: '2026-09-19T10:00:00.000000Z',
        count,
        has_more: false,
        page: 1,
        per_page: 25,
      },
      payload,
    },
  };
};
const deferred = () => {
  let reject;
  let resolve;
  const promise = new Promise((done, fail) => {
    reject = fail;
    resolve = done;
  });
  return { promise, reject, resolve };
};
const publishTaskId = async taskId => {
  emitter.emit(BUS_EVENTS.CRM_TASK_REALTIME_EVENT, {
    account_id: 1,
    task_id: taskId,
  });
  await flushPromises();
};
const publish = async task => {
  CrmTasksAPI.show.mockResolvedValue(response(task));
  await publishTaskId(task.id);
};
const wrappers = [];
const mountEditor = async (kind, extraProps = {}) => {
  const wrapper = shallowMount(
    kind === 'panel' ? CrmDealTasksPanel : CrmTasksPage,
    {
      props:
        kind === 'panel'
          ? {
              deal: { id: 4, title: 'Deal' },
              canManageTasks: true,
              statuses: [
                { id: 1, code: 'todo', category: 'open', default: true },
              ],
              taskTypes: [{ id: 10, code: 'task', active: true }],
              ...extraProps,
            }
          : extraProps,
      global: {
        mocks: { $t: key => key },
        stubs: {
          OnClickOutside: { template: '<div><slot /></div>' },
          CrmTaskCompletionDialog: {
            name: 'CrmTaskCompletionDialog',
            emits: ['close', 'confirm'],
            template: '<div />',
            methods: { open() {}, close() {} },
          },
          SchedulingDrawer: {
            name: 'SchedulingDrawer',
            props: ['placement', 'width', 'panelClass', 'contentClass'],
            template:
              '<div><slot /><footer><slot name="footer" /></footer></div>',
          },
          Dialog: {
            name: 'Dialog',
            template: '<div />',
            methods: { open() {}, close() {} },
          },
        },
      },
    }
  );
  wrappers.push(wrapper);
  await flushPromises();
  return { wrapper, state: wrapper.vm.$.setupState };
};
const open = (kind, state) =>
  kind === 'panel'
    ? state.openTaskDialog(state.tasks[0])
    : state.openEditDrawer(state.tasks[0]);

beforeEach(() => {
  runtime.locale = 'en';
  runtime.renderTranslationParams = false;
  vi.clearAllMocks();
  actionCableRuntime.createConsumer.mockReset().mockImplementation(() => ({
    subscriptions: {
      create: vi.fn(() => ({ updatePresence: vi.fn() })),
    },
    disconnect: vi.fn(),
  }));
  localStorage.clear();
  runtime.accountId ||= ref(1);
  runtime.accountId.value = 1;
  runtime.accountTimezone = 'Asia/Almaty';
  Object.keys(runtime.routeQuery).forEach(
    key => delete runtime.routeQuery[key]
  );
  runtime.routerReplace.mockReset().mockResolvedValue(undefined);
  runtime.routerPush.mockReset().mockResolvedValue(undefined);
  runtime.settingsAccess = true;
  runtime.dispatch.mockReset().mockResolvedValue(undefined);
  taskFieldDefinitions.splice(0);
  referencesStore.taskFieldDefinitions = taskFieldDefinitions;
  referencesStore.loadFieldDefinitions.mockResolvedValue([]);
  referencesStore.loadTaskStatuses.mockResolvedValue(
    referencesStore.taskStatuses
  );
  referencesStore.loadTaskTypes.mockResolvedValue(referencesStore.taskTypes);
  CrmTasksAPI.get
    .mockReset()
    .mockResolvedValue(response([structuredClone(initialTask)]));
  CrmTasksAPI.timeline.mockReset().mockResolvedValue(response([]));
  CrmTasksAPI.show
    .mockReset()
    .mockResolvedValue(response(structuredClone(initialTask)));
  CrmTasksAPI.create
    .mockReset()
    .mockResolvedValue(response({ ...initialTask, lockVersion: 1 }));
  CrmTasksAPI.update
    .mockReset()
    .mockResolvedValue(response({ ...initialTask, lockVersion: 2 }));
  CrmTasksAPI.saveForm
    .mockReset()
    .mockResolvedValue(response({ ...initialTask, lockVersion: 2 }));
  CrmTasksAPI.assign
    .mockReset()
    .mockResolvedValue(
      response({ ...initialTask, lockVersion: 2, assigneeId: 3 })
    );
  CrmTasksAPI.complete.mockReset().mockResolvedValue(
    response({
      ...initialTask,
      lockVersion: 2,
      completedAt: '2026-09-09T12:00:00Z',
    })
  );
  CrmDealsAPI.get.mockReset().mockResolvedValue(response([]));
});
afterEach(() => {
  wrappers.splice(0).forEach(wrapper => wrapper.unmount());
});

it('has no Tasks settings gear: types and results are managed in the forms', async () => {
  const { state, wrapper } = await mountEditor('page');
  const header = wrapper.findComponent({ name: 'SchedulingPageHeader' });
  const buttons = header.vm.$slots.actions().filter(node => node.props?.icon);

  expect(buttons.at(-1).props.icon).toBe('i-lucide-plus');
  expect(
    buttons.some(button => button.props.icon === 'i-lucide-settings')
  ).toBe(false);
  expect(state.openTaskSettings).toBeUndefined();
});

it.each(['page', 'panel'])(
  'creates a %s task without a status picker or a loaded default',
  async kind => {
    const previousStatuses = referencesStore.taskStatuses;
    referencesStore.taskStatuses = [];
    try {
      const { state } = await mountEditor(kind, { statuses: [] });
      if (kind === 'panel') {
        state.openCreateTaskDialog();
      } else {
        await state.openCreateDrawer();
      }
      state.form.title = 'Follow up';

      expect(state.form.statusId).toBe('');
      expect(state.isTaskFormDisabled).toBe(false);
      await state.saveTask();
      expect(CrmTasksAPI.create).toHaveBeenCalledWith(
        expect.not.objectContaining({ status_id: expect.anything() })
      );
    } finally {
      referencesStore.taskStatuses = previousStatuses;
    }
  }
);

it.each(['page', 'panel'])(
  'sends the configured default status for a new %s task',
  async kind => {
    const { state } = await mountEditor(kind);
    if (kind === 'panel') {
      state.openCreateTaskDialog();
    } else {
      await state.openCreateDrawer();
    }
    state.form.title = 'Follow up';

    await state.saveTask();
    expect(CrmTasksAPI.create).toHaveBeenCalledWith(
      expect.objectContaining({ status_id: 1 })
    );
  }
);

it('routes the ActionCable task ID through both realtime consumers', async () => {
  await mountEditor('page');
  await mountEditor('panel');
  vi.useFakeTimers();
  const cableStore = {
    getters: { getCurrentAccountId: 1, getCurrentUserID: 7 },
    dispatch: vi.fn(),
    commit: vi.fn(),
    state: { conversations: { conversationFilters: {} } },
  };
  const connector = ActionCableConnector.init(cableStore, 'test-token');
  vi.clearAllTimers();
  vi.useRealTimers();

  try {
    connector.onReceived({
      event: 'crm.task.updated',
      data: {
        account_id: 1,
        task_id: initialTask.id,
        meta: { event_type: 'task_completed' },
      },
    });
    await flushPromises();

    expect(CrmTasksAPI.show).toHaveBeenCalledTimes(2);
    expect(CrmTasksAPI.show).toHaveBeenCalledWith(initialTask.id);
  } finally {
    connector.disconnect();
  }
});

describe('deal task panel all-day schedule', () => {
  it('creates a date-only task without inventing a timestamp', async () => {
    const { state } = await mountEditor('panel');
    state.openCreateTaskDialog();
    state.form.title = 'All-day follow-up';
    state.updateAllDay(true);
    state.form.dueAt = '2026-09-24';

    CrmTasksAPI.create.mockResolvedValueOnce(
      response({
        ...initialTask,
        allDay: true,
        dueAt: null,
        dueOn: '2026-09-24',
        title: 'All-day follow-up',
      })
    );

    await state.saveTask();

    expect(CrmTasksAPI.create).toHaveBeenCalledWith(
      expect.objectContaining({
        all_day: true,
        due_at: null,
        due_on: '2026-09-24',
        start_at: null,
      })
    );
  });

  it('preserves an all-day deadline when editing unrelated fields', async () => {
    const allDayTask = {
      ...initialTask,
      allDay: true,
      dueAt: null,
      dueOn: '2026-09-25',
    };
    CrmTasksAPI.get.mockReset().mockResolvedValue(response([allDayTask]));
    CrmTasksAPI.saveForm.mockResolvedValueOnce(
      response({ ...allDayTask, lockVersion: 2, title: 'Renamed' })
    );
    const { state } = await mountEditor('panel');
    state.openTaskDialog(state.tasks[0]);

    expect(state.form).toMatchObject({
      allDay: true,
      dueAt: '2026-09-25',
      startAt: '',
    });
    state.form.title = 'Renamed';
    await state.saveTask();

    expect(CrmTasksAPI.saveForm).toHaveBeenCalledWith(
      allDayTask.id,
      expect.not.objectContaining({
        all_day: expect.anything(),
        due_at: expect.anything(),
        due_on: expect.anything(),
        start_at: expect.anything(),
      })
    );
  });

  it('clears the opposite schedule fields when toggling all-day and timed', async () => {
    const timedTask = {
      ...initialTask,
      dueAt: '2026-09-26T10:30:00.000Z',
      startAt: '2026-09-26T09:30:00.000Z',
    };
    CrmTasksAPI.get.mockReset().mockResolvedValue(response([timedTask]));
    const { state } = await mountEditor('panel');
    state.openTaskDialog(state.tasks[0]);

    state.updateAllDay(true);
    expect(state.form).toMatchObject({
      allDay: true,
      dueAt: '2026-09-26',
      startAt: '',
    });
    await state.saveTask();
    expect(CrmTasksAPI.saveForm).toHaveBeenLastCalledWith(
      timedTask.id,
      expect.objectContaining({
        all_day: true,
        due_at: null,
        due_on: '2026-09-26',
        start_at: null,
      })
    );

    CrmTasksAPI.get.mockReset().mockResolvedValue(
      response([
        {
          ...initialTask,
          allDay: true,
          dueOn: '2026-09-27',
        },
      ])
    );
    const second = await mountEditor('panel');
    second.state.openTaskDialog(second.state.tasks[0]);
    second.state.updateAllDay(false);
    second.state.form.dueAt = '2026-09-27T15:45';
    await second.state.saveTask();

    expect(CrmTasksAPI.saveForm).toHaveBeenLastCalledWith(
      initialTask.id,
      expect.objectContaining({
        all_day: false,
        due_at: '2026-09-27T15:45',
        due_on: null,
        start_at: null,
      })
    );
  });
});

it('renders a filtered-empty task list without a create action', async () => {
  const { state, wrapper } = await mountEditor('page');
  state.currentPresentation = 'list';
  state.listQuickFilters.q = 'missing task';
  state.tasks = [];
  await flushPromises();

  const emptyState = wrapper.findComponent({ name: 'SchedulingEmptyState' });
  expect(emptyState.props('description')).toBe('CRM.TASKS.LIST.EMPTY_FILTERED');
  expect(emptyState.props('actionLabel')).toBe('');
});

it('retries the complete task page bootstrap after references fail', async () => {
  referencesStore.loadTaskStatuses.mockRejectedValueOnce(
    new Error('statuses unavailable')
  );

  const { state, wrapper } = await mountEditor('page');

  expect(state.ui.isLoading).toBe(false);
  expect(state.ui.error).toBe('statuses unavailable');
  expect(wrapper.findComponent({ name: 'SchedulingErrorState' }).exists()).toBe(
    true
  );
  expect(CrmTasksAPI.get).not.toHaveBeenCalled();

  runtime.dispatch.mockClear();
  wrapper.findComponent({ name: 'SchedulingErrorState' }).vm.$emit('retry');
  await flushPromises();

  expect(referencesStore.loadTaskStatuses).toHaveBeenCalledTimes(2);
  expect(runtime.dispatch).toHaveBeenCalledWith('agents/get', {
    throwOnError: true,
  });
  expect(CrmTasksAPI.get).toHaveBeenCalled();
  expect(state.ui.error).toBeNull();
  expect(state.tasks.map(task => task.id)).toEqual([initialTask.id]);
});

it('ignores an obsolete task bootstrap failure after retry succeeds', async () => {
  const { state } = await mountEditor('page');
  const obsolete = deferred();
  referencesStore.loadTaskStatuses
    .mockReturnValueOnce(obsolete.promise)
    .mockResolvedValueOnce(referencesStore.taskStatuses);

  const firstRetry = state.initializeTasksPage();
  await flushPromises();
  await state.initializeTasksPage();
  obsolete.reject(new Error('obsolete bootstrap failed'));
  await firstRetry;

  expect(state.ui.isLoading).toBe(false);
  expect(state.ui.error).toBeNull();
  expect(state.tasks.map(task => task.id)).toEqual([initialTask.id]);
});

it('keeps task loading owned by a newer list request', async () => {
  const { state } = await mountEditor('page');
  state.currentPresentation = 'list';
  const bootstrapList = deferred();
  const currentList = deferred();
  CrmTasksAPI.get
    .mockReset()
    .mockReturnValueOnce(bootstrapList.promise)
    .mockReturnValueOnce(currentList.promise);

  const bootstrap = state.initializeTasksPage();
  await flushPromises();
  const current = state.loadTasks();
  bootstrapList.resolve(response([{ ...initialTask, id: 11 }]));
  await bootstrap;

  expect(state.ui.isLoading).toBe(true);
  currentList.resolve(response([{ ...initialTask, id: 22 }]));
  await current;
  expect(state.ui.isLoading).toBe(false);
  expect(state.tasks.map(task => task.id)).toEqual([22]);
});

it('only opens the newest route-query task when lookups finish in reverse', async () => {
  const { state } = await mountEditor('page');
  const obsolete = deferred();
  const current = deferred();
  CrmTasksAPI.show
    .mockReset()
    .mockReturnValueOnce(obsolete.promise)
    .mockReturnValueOnce(current.promise);

  runtime.routeQuery.taskId = '11';
  const firstAction = state.handleTaskUiActionQuery();
  runtime.routeQuery.taskId = '22';
  const secondAction = state.handleTaskUiActionQuery();
  current.resolve(response({ ...initialTask, id: 22 }));
  await secondAction;
  obsolete.resolve(response({ ...initialTask, id: 11 }));
  await firstAction;

  expect(state.selectedTask.id).toBe(22);
  expect(runtime.routerReplace).toHaveBeenCalledTimes(1);
});

it('does not publish a pending route-query task after an account switch', async () => {
  const { state, wrapper } = await mountEditor('page');
  const obsolete = deferred();
  const accountBootstrap = deferred();
  CrmTasksAPI.show.mockReset().mockReturnValueOnce(obsolete.promise);
  referencesStore.loadTaskStatuses.mockReturnValueOnce(
    accountBootstrap.promise
  );

  runtime.routeQuery.taskId = '11';
  const action = state.handleTaskUiActionQuery();
  runtime.accountId.value = 2;
  await flushPromises();
  obsolete.resolve(response({ ...initialTask, id: 11 }));
  await action;

  expect(state.selectedTask).toBeNull();
  expect(state.drawerOpen).toBe(false);
  expect(runtime.routerReplace).not.toHaveBeenCalled();
  wrapper.unmount();
  accountBootstrap.resolve(referencesStore.taskStatuses);
});

it('does not publish a pending route-query task after unmount', async () => {
  const { state, wrapper } = await mountEditor('page');
  const obsolete = deferred();
  CrmTasksAPI.show.mockReset().mockReturnValueOnce(obsolete.promise);

  runtime.routeQuery.taskId = '11';
  const action = state.handleTaskUiActionQuery();
  wrapper.unmount();
  obsolete.resolve(response({ ...initialTask, id: 11 }));
  await action;

  expect(state.selectedTask).toBeNull();
  expect(runtime.routerReplace).not.toHaveBeenCalled();
});

describe.each(['page', 'panel'])('%s task concurrency', kind => {
  it('uses bounded server pagination for the page list and complete paging in the deal panel', async () => {
    const { state } = await mountEditor(kind);
    if (kind === 'page') state.currentPresentation = 'list';
    CrmTasksAPI.get.mockReset();
    CrmTasksAPI.get
      .mockResolvedValueOnce({
        data: {
          payload: [structuredClone(initialTask)],
          meta: { count: 2, has_more: true, page: 1, per_page: 25 },
        },
      })
      .mockResolvedValueOnce({
        data: {
          payload: [{ ...initialTask, id: 8, title: 'Second page' }],
          meta: { has_more: false },
        },
      });

    await state.loadTasks();

    if (kind === 'page') {
      expect(state.tasks.map(task => task.id)).toEqual([7]);
      expect(state.tasksMeta).toMatchObject({ count: 2, page: 1, perPage: 25 });
      expect(CrmTasksAPI.get).toHaveBeenCalledTimes(1);
      expect(CrmTasksAPI.get).toHaveBeenCalledWith(
        expect.objectContaining({
          page: 1,
          per_page: 25,
          task_state: 'active',
        })
      );
    } else {
      expect(state.tasks.map(task => task.id)).toEqual([7, 8]);
      expect(CrmTasksAPI.get).toHaveBeenNthCalledWith(
        1,
        expect.objectContaining({ page: 1, per_page: 500 })
      );
      expect(CrmTasksAPI.get).toHaveBeenNthCalledWith(
        2,
        expect.objectContaining({ page: 2, per_page: 500 })
      );
    }
  });

  if (kind === 'page') {
    it('loads one bounded page per board time bucket and appends only the requested bucket', async () => {
      const { state } = await mountEditor(kind);
      state.currentPresentation = 'board';
      const dueAt = new Date();
      dueAt.setHours(12, 0, 0, 0);
      CrmTasksAPI.get.mockReset().mockImplementation(params => {
        const isToday = params.time_bucket === 'today';
        const payload = isToday
          ? [
              {
                ...initialTask,
                dueAt: dueAt.toISOString(),
                id: params.page === 2 ? 8 : 7,
              },
            ]
          : [];
        return Promise.resolve({
          data: {
            payload,
            meta: {
              as_of: '2026-09-19T10:00:00.000000Z',
              count: isToday ? 2 : 0,
              has_more: isToday && params.page === 1,
              page: params.page,
              per_page: 25,
            },
          },
        });
      });

      await state.loadTasks();

      expect(CrmTasksAPI.get).toHaveBeenCalledTimes(7);
      expect(
        CrmTasksAPI.get.mock.calls.map(([params]) => params.time_bucket)
      ).toEqual(
        expect.arrayContaining([
          'overdue',
          'today',
          'tomorrow',
          'nextWeek',
          'thisMonth',
          'future',
          'unscheduled',
        ])
      );
      expect(
        CrmTasksAPI.get.mock.calls.every(
          ([params]) => params.page === 1 && params.per_page === 25
        )
      ).toBe(true);
      expect(
        CrmTasksAPI.get.mock.calls
          .slice(1)
          .every(([params]) => params.as_of === '2026-09-19T10:00:00.000000Z')
      ).toBe(true);

      await state.loadMoreBoardBucket('today');

      expect(CrmTasksAPI.get).toHaveBeenLastCalledWith(
        expect.objectContaining({
          as_of: '2026-09-19T10:00:00.000000Z',
          page: 2,
          per_page: 25,
          time_bucket: 'today',
        })
      );
      expect(state.tasks.map(task => task.id)).toEqual([7, 8]);
    });

    it('keeps a failed board page retryable until the retry succeeds', async () => {
      const { state } = await mountEditor(kind);
      state.currentPresentation = 'board';
      state.boardAsOf = '2026-09-19T10:00:00.000000Z';
      state.boardBucketMeta = {
        today: { count: 2, hasMore: true, page: 1, perPage: 25 },
      };
      CrmTasksAPI.get.mockReset().mockRejectedValueOnce(new Error('offline'));

      await state.loadMoreBoardBucket('today');

      expect(state.boardBucketLoadFailed.today).toBe(true);

      CrmTasksAPI.get.mockResolvedValueOnce({
        data: {
          payload: [{ ...initialTask, id: 8 }],
          meta: { count: 2, has_more: false, page: 2, per_page: 25 },
        },
      });
      await state.loadMoreBoardBucket('today');

      expect(state.boardBucketLoadFailed.today).toBe(false);
      expect(state.tasks.map(task => task.id)).toContain(8);
    });

    it('loads and incrementally extends only the visible calendar range', async () => {
      const { state } = await mountEditor(kind);
      state.currentPresentation = 'calendar';
      state.filters.dateRange = {
        from: '2026-09-08T00:00:00Z',
        to: '2026-09-12T00:00:00Z',
      };
      CrmTasksAPI.get.mockReset();
      CrmTasksAPI.get
        .mockResolvedValueOnce({
          data: {
            payload: [
              {
                ...structuredClone(initialTask),
                dueAt: '2026-09-10T11:00:00Z',
                startAt: '2026-09-10T10:00:00Z',
              },
            ],
            meta: { count: 2, has_more: true, page: 1, per_page: 100 },
          },
        })
        .mockResolvedValueOnce({
          data: {
            payload: [
              {
                ...initialTask,
                dueAt: '2026-09-11T11:00:00Z',
                id: 8,
                startAt: '2026-09-11T10:00:00Z',
              },
            ],
            meta: { count: 2, has_more: false, page: 2, per_page: 100 },
          },
        });

      await state.loadTasks();

      expect(CrmTasksAPI.get).toHaveBeenCalledTimes(1);
      expect(CrmTasksAPI.get).toHaveBeenCalledWith(
        expect.objectContaining({
          calendar_from: expect.any(String),
          calendar_from_date: expect.any(String),
          calendar_to: expect.any(String),
          calendar_to_date: expect.any(String),
          due_from: '2026-09-08T00:00:00Z',
          due_to: '2026-09-12T00:00:00Z',
          page: 1,
          per_page: 100,
        })
      );

      await state.loadMoreCalendarTasks();

      expect(CrmTasksAPI.get).toHaveBeenLastCalledWith(
        expect.objectContaining({ page: 2, per_page: 100 })
      );
      expect(state.tasks.map(task => task.id)).toEqual([7, 8]);
      expect(state.tasksMeta.hasMore).toBe(false);
    });

    it('interprets a picked browser-local date in the Workspace timezone', async () => {
      const { state } = await mountEditor(kind);
      state.currentPresentation = 'calendar';
      state.currentCalendarView = 'day';
      CrmTasksAPI.get.mockReset().mockResolvedValue(response([]));

      await state.selectCalendarDate(new Date(2026, 8, 4));

      expect(state.calendarAnchorDate.toISOString()).toBe(
        '2026-09-03T19:00:00.000Z'
      );
      expect(state.calendarLabel).toContain('September 4, 2026');
      expect(CrmTasksAPI.get).toHaveBeenCalledWith(
        expect.objectContaining({
          calendar_from: '2026-09-03T19:00:00.000Z',
          calendar_from_date: '2026-09-04',
          calendar_to: '2026-09-04T19:00:00.000Z',
          calendar_to_date: '2026-09-05',
        })
      );
    });

    it('does not mark a cancelled task overdue in the list', async () => {
      const { state } = await mountEditor(kind);

      expect(
        state.isTaskOverdue({
          cancelledAt: '2000-01-02T00:00:00.000Z',
          dueAt: '2000-01-01T00:00:00.000Z',
        })
      ).toBe(false);
    });

    it('keeps a failed calendar page retryable until the retry succeeds', async () => {
      const { state } = await mountEditor(kind);
      state.currentPresentation = 'calendar';
      state.tasksMeta = { count: 2, hasMore: true, page: 1, perPage: 100 };
      CrmTasksAPI.get.mockReset().mockRejectedValueOnce(new Error('offline'));

      await state.loadMoreCalendarTasks();

      expect(state.calendarLoadMoreFailed).toBe(true);

      CrmTasksAPI.get.mockResolvedValueOnce({
        data: {
          payload: [{ ...initialTask, id: 8 }],
          meta: { count: 2, has_more: false, page: 2, per_page: 100 },
        },
      });
      await state.loadMoreCalendarTasks();

      expect(state.calendarLoadMoreFailed).toBe(false);
      expect(state.tasks.map(task => task.id)).toContain(8);
    });

    it('keeps the selected task state in bounded calendar requests', async () => {
      const { state } = await mountEditor(kind);
      state.currentPresentation = 'calendar';
      state.filters.taskState = 'completed';
      CrmTasksAPI.get.mockReset().mockResolvedValueOnce({
        data: {
          payload: [
            {
              ...structuredClone(initialTask),
              completedAt: '2026-09-19T09:00:00Z',
            },
          ],
          meta: { count: 1, has_more: false, page: 1, per_page: 100 },
        },
      });

      await state.loadTasks();

      expect(CrmTasksAPI.get).toHaveBeenCalledWith(
        expect.objectContaining({ task_state: 'completed' })
      );
      expect(state.tasks.map(task => task.id)).toEqual([initialTask.id]);
    });

    it('drops a late calendar page after the presentation reloads', async () => {
      const { state } = await mountEditor(kind);
      state.currentPresentation = 'calendar';
      CrmTasksAPI.get.mockReset().mockResolvedValueOnce({
        data: {
          payload: [structuredClone(initialTask)],
          meta: { count: 2, has_more: true, page: 1, per_page: 100 },
        },
      });
      await state.loadTasks();

      const pendingPage = deferred();
      CrmTasksAPI.get.mockReturnValueOnce(pendingPage.promise);
      const loadingMore = state.loadMoreCalendarTasks();
      state.currentPresentation = 'list';
      CrmTasksAPI.get.mockResolvedValue({
        data: {
          payload: [],
          meta: { count: 0, has_more: false, page: 1, per_page: 25 },
        },
      });
      await state.loadTasks();
      pendingPage.resolve({
        data: {
          payload: [{ ...initialTask, id: 8 }],
          meta: { count: 2, has_more: false, page: 2, per_page: 100 },
        },
      });
      await loadingMore;

      expect(state.tasks).toEqual([]);
    });

    it('does not let a stale board load overwrite newer calendar metadata', async () => {
      const { state } = await mountEditor(kind);
      const pendingBuckets = deferred();
      CrmTasksAPI.get.mockReset();
      CrmTasksAPI.get
        .mockResolvedValueOnce(response([structuredClone(initialTask)]))
        .mockReturnValue(pendingBuckets.promise);

      const boardLoad = state.loadTasks();
      await flushPromises();
      expect(CrmTasksAPI.get).toHaveBeenCalledTimes(7);

      state.currentPresentation = 'calendar';
      CrmTasksAPI.get.mockResolvedValueOnce({
        data: {
          payload: [structuredClone(initialTask)],
          meta: { count: 150, has_more: true, page: 1, per_page: 100 },
        },
      });
      await state.loadTasks();

      pendingBuckets.resolve(response([]));
      await boardLoad;

      expect(state.tasksMeta).toMatchObject({
        count: 150,
        hasMore: true,
        page: 1,
        perPage: 100,
      });
    });

    it('uses the server workspace date when a board drag changes the deadline', async () => {
      const { state } = await mountEditor(kind);
      state.boardAsOf = '2026-09-20T01:00:00.000000+14:00';
      CrmTasksAPI.reschedule.mockResolvedValueOnce(
        response({
          ...initialTask,
          allDay: true,
          dueOn: '2026-09-20',
          lockVersion: 2,
        })
      );

      await state.updateTaskDeadlineFromBoard({
        bucket: 'today',
        task: state.tasks[0],
      });

      expect(CrmTasksAPI.reschedule).toHaveBeenCalledWith(
        initialTask.id,
        expect.objectContaining({ all_day: true, due_on: '2026-09-20' })
      );
    });

    it('ignores another deadline intent while the same task mutation is pending', async () => {
      const { state } = await mountEditor(kind);
      const pendingReschedule = deferred();
      CrmTasksAPI.reschedule.mockReturnValueOnce(pendingReschedule.promise);

      const moving = state.updateTaskDeadlineFromBoard({
        bucket: 'today',
        task: state.tasks[0],
      });
      await flushPromises();
      await state.updateTaskDeadlineFromBoard({
        bucket: 'tomorrow',
        task: state.tasks[0],
      });

      expect(CrmTasksAPI.reschedule).toHaveBeenCalledTimes(1);
      expect(state.pendingTaskDeadlineIds.has(initialTask.id)).toBe(true);

      pendingReschedule.resolve(
        response({ ...initialTask, lockVersion: 2, dueOn: '2026-09-20' })
      );
      await moving;

      expect(state.pendingTaskDeadlineIds.has(initialTask.id)).toBe(false);
    });

    it('uses active unarchived filters when board restores terminal preferences', async () => {
      const { state } = await mountEditor(kind);
      state.filters.taskState = 'completed';
      state.filters.archived = true;
      CrmTasksAPI.get.mockReset().mockResolvedValue(
        response([
          {
            ...structuredClone(initialTask),
            completedAt: null,
          },
        ])
      );

      await state.loadTasks();

      expect(
        CrmTasksAPI.get.mock.calls.every(
          ([params]) =>
            params.task_state === 'active' && params.include_archived === false
        )
      ).toBe(true);
      expect(state.tasks.map(task => task.id)).toEqual([initialTask.id]);
    });

    it('ignores list-only search and terminal preferences in board empty states', async () => {
      const { state } = await mountEditor(kind);
      state.currentPresentation = 'board';
      state.listQuickFilters.q = 'list only';
      state.filters.archived = true;
      state.filters.taskState = 'completed';

      expect(state.hasActiveBoardTaskFilters).toBe(false);

      state.filters.assigneeId = 1;
      expect(state.hasActiveBoardTaskFilters).toBe(true);
    });

    it('rolls back a failed board move even when the recovery reload fails', async () => {
      const { state } = await mountEditor(kind);
      const previousTask = { ...state.tasks[0] };
      CrmTasksAPI.reschedule.mockRejectedValueOnce({
        response: { data: { code: 'STALE_RECORD' }, status: 409 },
      });
      CrmTasksAPI.get.mockReset().mockRejectedValue(new Error('reload failed'));

      await state.updateTaskDeadlineFromBoard({
        bucket: 'tomorrow',
        task: state.tasks[0],
      });

      expect(state.tasks[0]).toMatchObject({
        allDay: previousTask.allDay,
        boardTimeBucket: previousTask.boardTimeBucket,
        dueAt: previousTask.dueAt,
        dueOn: previousTask.dueOn,
        lockVersion: previousTask.lockVersion,
        startAt: previousTask.startAt,
      });
    });

    it('does not restore stale board state after newer realtime and failed reload', async () => {
      const { state } = await mountEditor(kind);
      const pendingMutation = deferred();
      CrmTasksAPI.reschedule.mockReturnValueOnce(pendingMutation.promise);

      const moving = state.updateTaskDeadlineFromBoard({
        bucket: 'tomorrow',
        task: state.tasks[0],
      });
      await flushPromises();

      state.applyTaskRealtimeState({
        ...structuredClone(initialTask),
        dueAt: '2026-09-22T11:00:00Z',
        lockVersion: 2,
        startAt: '2026-09-22T10:00:00Z',
      });
      CrmTasksAPI.get.mockReset().mockRejectedValue(new Error('reload failed'));
      pendingMutation.reject({
        response: { data: { code: 'STALE_RECORD' }, status: 409 },
      });
      await moving;

      expect(state.tasks).toEqual([]);
    });
  }

  it('normalizes the scoped refresh response without losing custom-attribute keys', async () => {
    const { state } = await mountEditor(kind);
    await publish({
      id: 7,
      account_id: 1,
      deal_id: 4,
      lock_version: 3,
      status_id: 1,
      title: 'Wire task',
      custom_attributes: { external_key: 'preserved' },
    });
    expect(state.tasks[0]).toMatchObject({
      id: 7,
      lockVersion: 3,
      title: 'Wire task',
      customAttributes: { external_key: 'preserved' },
    });
  });
  it('rejects older Cable after HTTP and keeps the highest version across GETs', async () => {
    const { state } = await mountEditor(kind);
    await state.runTaskMutation(() =>
      Promise.resolve(
        response({ ...initialTask, lockVersion: 12, title: 'HTTP 12' })
      )
    );
    await publish({ ...initialTask, lockVersion: 11, title: 'Cable 11' });
    expect(state.tasks[0]).toMatchObject({
      lockVersion: 12,
      title: 'HTTP 12',
    });
    CrmTasksAPI.get.mockResolvedValueOnce(
      response([{ ...initialTask, lockVersion: 10, title: 'GET 10' }])
    );
    await state.loadTasks();
    await publish({ ...initialTask, lockVersion: 11, title: 'Cable 11 again' });
    expect(state.tasks[0]).toMatchObject({
      lockVersion: 12,
      title: 'HTTP 12',
    });
  });

  it('keeps an HTTP mutation that arrives during a GET which omits the record', async () => {
    const { state } = await mountEditor(kind);
    const pending = deferred();
    CrmTasksAPI.get.mockReturnValueOnce(pending.promise);
    const loading = state.loadTasks();
    await state.runTaskMutation(() =>
      Promise.resolve(response({ ...initialTask, lockVersion: 12 }))
    );
    pending.resolve(response([]));
    await loading;
    expect(state.tasks[0].lockVersion).toBe(12);
  });

  it('does not resurrect an archived task from an older list response', async () => {
    const { state } = await mountEditor(kind);
    await publish({
      ...initialTask,
      lockVersion: 3,
      archivedAt: '2026-09-05T10:00:00Z',
    });
    expect(state.tasks).toEqual([]);
    await state.loadTasks();
    expect(state.tasks).toEqual([]);
  });

  it('removes a task that is no longer visible after an opaque Cable refresh', async () => {
    const { state } = await mountEditor(kind);
    await open(kind, state);
    CrmTasksAPI.show.mockRejectedValueOnce({ response: { status: 404 } });
    CrmTasksAPI.get.mockClear().mockResolvedValue(response([]));

    await publishTaskId(initialTask.id);

    expect(state.tasks).toEqual([]);
    expect(state.selectedTask).toBeNull();
    if (kind === 'page') {
      expect(CrmTasksAPI.get).toHaveBeenCalledTimes(7);
      expect(state.boardBucketMeta.today.count).toBe(0);
    }
  });

  if (kind === 'panel') {
    it('closes a stale editor after a non-404 realtime fallback reload', async () => {
      const { state } = await mountEditor(kind);
      await open(kind, state);
      CrmTasksAPI.show.mockRejectedValueOnce(new Error('temporary failure'));
      CrmTasksAPI.get.mockClear().mockResolvedValue(response([]));

      await publishTaskId(initialTask.id);

      expect(state.tasks).toEqual([]);
      expect(state.selectedTask).toBeNull();
    });

    it('lets the winning reload close a stale editor when the fallback reload is superseded', async () => {
      const { state } = await mountEditor(kind);
      await open(kind, state);
      const supersededReload = deferred();
      CrmTasksAPI.show.mockRejectedValueOnce(new Error('temporary failure'));
      CrmTasksAPI.get
        .mockClear()
        .mockReturnValueOnce(supersededReload.promise)
        .mockResolvedValueOnce(response([]));

      await publishTaskId(initialTask.id);
      await state.loadTasks();
      supersededReload.resolve(response([structuredClone(initialTask)]));
      await flushPromises();

      expect(state.tasks).toEqual([]);
      expect(state.selectedTask).toBeNull();
    });

    it('keeps the editor while a newer realtime refresh is still authoritative', async () => {
      const { state } = await mountEditor(kind);
      await open(kind, state);
      const fallbackReload = deferred();
      const newerRealtime = deferred();
      CrmTasksAPI.show
        .mockRejectedValueOnce(new Error('temporary failure'))
        .mockReturnValueOnce(newerRealtime.promise);
      CrmTasksAPI.get.mockClear().mockReturnValueOnce(fallbackReload.promise);

      await publishTaskId(initialTask.id);
      await publishTaskId(initialTask.id);
      fallbackReload.resolve(response([]));
      await flushPromises();

      expect(state.selectedTask).toMatchObject({ id: initialTask.id });

      newerRealtime.resolve(
        response({ ...initialTask, lockVersion: 2, title: 'Current realtime' })
      );
      await flushPromises();

      expect(state.selectedTask).toMatchObject({
        id: initialTask.id,
        lockVersion: 2,
        title: 'Current realtime',
      });
    });

    it('preserves an all-day draft across realtime conflict reload and retry', async () => {
      const { state } = await mountEditor(kind);
      await open(kind, state);
      state.updateAllDay(true);
      state.form.dueAt = '2026-09-28';
      const authoritative = {
        ...initialTask,
        lockVersion: 2,
        title: 'Current realtime',
      };

      await publish(authoritative);
      await state.saveTask();

      expect(state.form).toMatchObject({
        allDay: true,
        dueAt: '2026-09-28',
        startAt: '',
      });
      expect(state.taskConflict).toMatchObject({
        active: true,
        hasAuthoritative: true,
      });
      expect(CrmTasksAPI.saveForm).not.toHaveBeenCalled();

      CrmTasksAPI.saveForm.mockResolvedValueOnce(
        response({
          ...authoritative,
          allDay: true,
          dueAt: null,
          dueOn: '2026-09-28',
          lockVersion: 3,
        })
      );
      await state.saveTask();

      expect(CrmTasksAPI.saveForm).toHaveBeenCalledExactlyOnceWith(
        initialTask.id,
        expect.objectContaining({
          all_day: true,
          due_at: null,
          due_on: '2026-09-28',
          lock_version: 2,
          start_at: null,
        })
      );
    });
  }

  it('does not publish a stale list or leave loading active after realtime access loss', async () => {
    const { state } = await mountEditor(kind);
    const pending = deferred();
    CrmTasksAPI.get.mockReturnValueOnce(pending.promise);
    const loading = state.loadTasks();
    CrmTasksAPI.show.mockRejectedValueOnce({ response: { status: 404 } });
    CrmTasksAPI.get.mockResolvedValue(response([]));

    await publishTaskId(initialTask.id);
    expect(state.ui.isLoading).toBe(false);
    pending.resolve(response([initialTask]));
    await loading;

    expect(state.tasks).toEqual([]);
    expect(state.ui.isLoading).toBe(false);
  });

  it('ignores realtime events from another account', async () => {
    const { state } = await mountEditor(kind);

    emitter.emit(BUS_EVENTS.CRM_TASK_REALTIME_EVENT, {
      account_id: 2,
      task_id: initialTask.id,
    });
    await flushPromises();

    expect(CrmTasksAPI.show).not.toHaveBeenCalled();
    expect(state.tasks[0].title).toBe('Original');
  });

  it('keeps list loading bounded when realtime completes during the request', async () => {
    const { state } = await mountEditor(kind);
    const pending = deferred();
    CrmTasksAPI.get.mockReturnValueOnce(pending.promise);
    const loading = state.loadTasks();

    await publish({ ...initialTask, lockVersion: 2, title: 'Realtime' });
    expect(state.ui.isLoading).toBe(true);
    pending.resolve(response([{ ...initialTask, lockVersion: 1 }]));
    await loading;

    expect(state.ui.isLoading).toBe(false);
    expect(state.tasks[0]).toMatchObject({ lockVersion: 2, title: 'Realtime' });
  });

  it('drops a realtime continuation after unmount', async () => {
    const { wrapper, state } = await mountEditor(kind);
    const pending = deferred();
    const listRequestsBeforeEvent = CrmTasksAPI.get.mock.calls.length;
    CrmTasksAPI.show.mockReturnValueOnce(pending.promise);
    emitter.emit(BUS_EVENTS.CRM_TASK_REALTIME_EVENT, {
      account_id: 1,
      task_id: initialTask.id,
    });
    await flushPromises();

    wrapper.unmount();
    wrappers.splice(wrappers.indexOf(wrapper), 1);
    pending.resolve(
      response({ ...initialTask, lockVersion: 3, title: 'After unmount' })
    );
    await flushPromises();

    expect(state.tasks[0].title).toBe('Original');
    expect(CrmTasksAPI.get).toHaveBeenCalledTimes(listRequestsBeforeEvent);
  });

  it('rebases a stale draft and retries without overwriting unrelated changes', async () => {
    const first = await mountEditor(kind);
    const second = await mountEditor(kind);
    await open(kind, first.state);
    await open(kind, second.state);
    second.state.form.title = 'My draft';
    await publish({
      ...initialTask,
      lockVersion: 2,
      assigneeId: 2,
      title: 'Another editor',
    });
    await second.state.saveTask();
    expect(second.state.form.title).toBe('My draft');
    expect(second.state.taskEditSnapshot.task).toMatchObject({
      assigneeId: 1,
      lockVersion: 2,
      title: 'Original',
    });
    expect(second.state.selectedTask.lockVersion).toBe(2);
    expect(second.state.taskConflict).toMatchObject({
      active: true,
      hasAuthoritative: true,
      reloadFailed: false,
    });
    expect(CrmTasksAPI.update).not.toHaveBeenCalled();
    expect(CrmTasksAPI.assign).not.toHaveBeenCalled();
    expect(CrmTasksAPI.reschedule).not.toHaveBeenCalled();
    expect(useAlert).toHaveBeenCalled();

    await second.state.saveTask();

    expect(CrmTasksAPI.saveForm).toHaveBeenCalledExactlyOnceWith(7, {
      title: 'My draft',
      lock_version: 2,
      idempotency_key: expect.any(String),
    });
  });

  it('keeps the stale draft when the authoritative reload fails', async () => {
    const { state } = await mountEditor(kind);
    await open(kind, state);
    state.form.title = 'Unsaved draft';
    state.selectedTask = { ...state.selectedTask, lockVersion: 2 };
    CrmTasksAPI.show.mockRejectedValueOnce(new Error('reload failed'));

    await state.saveTask();

    expect(state.form.title).toBe('Unsaved draft');
    expect(state.taskEditSnapshot.task.lockVersion).toBe(1);
    expect(state.taskConflict).toMatchObject({
      active: true,
      hasAuthoritative: false,
      reloadFailed: true,
    });
    expect(CrmTasksAPI.saveForm).not.toHaveBeenCalled();
  });

  it('ignores a conflict reload that finishes after the editor closes', async () => {
    const { state } = await mountEditor(kind);
    await open(kind, state);
    state.form.title = 'Unsaved draft';
    state.selectedTask = { ...state.selectedTask, lockVersion: 2 };
    const reload = deferred();
    CrmTasksAPI.show.mockReturnValueOnce(reload.promise);
    useAlert.mockClear();

    const saving = state.saveTask();
    await flushPromises();
    expect(state.taskConflict.isReloading).toBe(true);

    if (kind === 'panel') state.closeTaskDialog();
    else state.closeDrawer();
    state.selectedTask = { ...initialTask, id: 8, title: 'Reopened task' };
    reload.resolve(response({ ...initialTask, lockVersion: 2 }));
    await saving;

    expect(state.selectedTask).toMatchObject({ id: 8, title: 'Reopened task' });
    expect(state.taskEditSnapshot).toBeNull();
    expect(state.taskConflict).toMatchObject({
      active: false,
      hasAuthoritative: false,
      isReloading: false,
    });
    expect(useAlert).not.toHaveBeenCalled();
  });

  it('invalidates a pending conflict reload when the editor unmounts', async () => {
    const { state, wrapper } = await mountEditor(kind);
    await open(kind, state);
    state.form.title = 'Unsaved draft';
    state.selectedTask = { ...state.selectedTask, lockVersion: 2 };
    const reload = deferred();
    CrmTasksAPI.show.mockReturnValueOnce(reload.promise);
    useAlert.mockClear();

    const saving = state.saveTask();
    await flushPromises();
    wrapper.unmount();
    wrappers.splice(wrappers.indexOf(wrapper), 1);
    reload.resolve(response({ ...initialTask, lockVersion: 2 }));
    await saving;

    expect(state.taskConflict).toMatchObject({
      active: false,
      hasAuthoritative: false,
      isReloading: false,
    });
    expect(useAlert).not.toHaveBeenCalled();
  });

  it('ignores a late stale mutation after reopening another task', async () => {
    const { state } = await mountEditor(kind);
    await open(kind, state);
    state.form.title = 'Unsaved draft';
    const mutation = deferred();
    CrmTasksAPI.saveForm.mockReturnValueOnce(mutation.promise);
    CrmTasksAPI.show.mockClear();
    useAlert.mockClear();

    const saving = state.saveTask();
    await flushPromises();
    if (kind === 'panel') state.closeTaskDialog();
    else state.closeDrawer();
    state.selectedTask = { ...initialTask, id: 8, title: 'Reopened task' };
    mutation.reject({
      response: { data: { code: 'STALE_RECORD' }, status: 409 },
    });
    await saving;

    expect(CrmTasksAPI.show).not.toHaveBeenCalled();
    expect(state.selectedTask).toMatchObject({ id: 8, title: 'Reopened task' });
    expect(state.taskConflict.active).toBe(false);
    expect(state.ui.isSaving).toBe(false);
    expect(useAlert).not.toHaveBeenCalled();
  });

  it('ignores a late successful mutation after reopening the same task', async () => {
    const { state } = await mountEditor(kind);
    await open(kind, state);
    state.form.title = 'First draft';
    const mutation = deferred();
    CrmTasksAPI.saveForm.mockReturnValueOnce(mutation.promise);
    useAlert.mockClear();

    const saving = state.saveTask();
    await flushPromises();
    if (kind === 'panel') state.closeTaskDialog();
    else state.closeDrawer();
    state.selectedTask = { ...initialTask, title: 'Reopened draft' };
    state.form.title = 'Reopened draft';
    mutation.resolve(
      response({ ...initialTask, lockVersion: 2, title: 'Late success' })
    );
    await saving;

    expect(state.selectedTask.title).toBe('Reopened draft');
    expect(state.form.title).toBe('Reopened draft');
    expect(state.taskConflict.active).toBe(false);
    expect(state.ui.isSaving).toBe(false);
    expect(useAlert).not.toHaveBeenCalled();
  });

  it('ignores a late stale mutation after unmount', async () => {
    const { state, wrapper } = await mountEditor(kind);
    await open(kind, state);
    state.form.title = 'Unsaved draft';
    const mutation = deferred();
    CrmTasksAPI.saveForm.mockReturnValueOnce(mutation.promise);
    CrmTasksAPI.show.mockClear();
    useAlert.mockClear();

    const saving = state.saveTask();
    await flushPromises();
    wrapper.unmount();
    wrappers.splice(wrappers.indexOf(wrapper), 1);
    mutation.reject({
      response: { data: { code: 'STALE_RECORD' }, status: 409 },
    });
    await saving;

    expect(CrmTasksAPI.show).not.toHaveBeenCalled();
    expect(state.taskConflict.active).toBe(false);
    expect(state.ui.isSaving).toBe(false);
    expect(useAlert).not.toHaveBeenCalled();
  });

  it('sends only title with the original lock and preserves unowned external_ref', async () => {
    const { state } = await mountEditor(kind);
    await open(kind, state);
    state.form.title = 'Changed title';
    await state.saveTask();
    expect(CrmTasksAPI.saveForm).toHaveBeenCalledExactlyOnceWith(7, {
      title: 'Changed title',
      lock_version: 1,
      idempotency_key: expect.any(String),
    });
    expect(CrmTasksAPI.assign).not.toHaveBeenCalled();
    expect(CrmTasksAPI.reschedule).not.toHaveBeenCalled();
  });

  it('saves assignment-only edits as one atomic form command', async () => {
    const { state } = await mountEditor(kind);
    await open(kind, state);
    state.form.assigneeId = 3;
    await state.saveTask();
    expect(CrmTasksAPI.update).not.toHaveBeenCalled();
    expect(CrmTasksAPI.saveForm).toHaveBeenCalledWith(
      7,
      expect.objectContaining({ assignee_id: 3, lock_version: 1 })
    );
    expect(CrmTasksAPI.reschedule).not.toHaveBeenCalled();
  });

  it('omits an unselected outcome instead of sending a synthetic ID', async () => {
    const { state } = await mountEditor(kind);
    await open(kind, state);

    if (kind === 'panel') {
      await state.saveTaskResult({
        task: state.tasks[0],
        note: '',
        taskOutcomeId: '',
      });
    } else {
      await state.saveTaskCompletion({
        task: state.tasks[0],
        note: '',
        taskOutcomeId: '',
      });
    }

    expect(CrmTasksAPI.complete).toHaveBeenCalledWith(
      7,
      expect.not.objectContaining({ task_outcome_id: expect.anything() })
    );
  });

  it('ignores a late task completion after the result dialog closes', async () => {
    const extraProps =
      kind === 'panel'
        ? {
            statuses: [
              { id: 1, code: 'todo', category: 'open', default: true },
              { id: 2, code: 'done', category: 'done' },
            ],
          }
        : {};
    const { state, wrapper } = await mountEditor(kind, extraProps);
    const pending = deferred();
    if (kind === 'panel') {
      state.openTaskResultDialog(state.tasks[0]);
    } else {
      state.openTaskCompletionDialog(state.tasks[0]);
    }
    CrmTasksAPI.complete.mockReturnValueOnce(pending.promise);
    useAlert.mockClear();

    const payload = {
      task: state.tasks[0],
      note: 'Done',
      taskOutcomeId: '',
    };
    const saving =
      kind === 'panel'
        ? state.saveTaskResult(payload)
        : state.saveTaskCompletion(payload);
    await flushPromises();
    if (kind === 'panel') {
      state.invalidateTaskResultDialog();
    } else {
      state.invalidateTaskCompletionDialog();
    }
    pending.resolve(
      response({
        ...initialTask,
        lockVersion: 2,
        completedAt: '2026-09-09T12:00:00Z',
      })
    );
    await saving;

    expect(state.tasks[0].completedAt).toBeUndefined();
    expect(wrapper.emitted('updated')).toBeUndefined();
    expect(state.ui.isSaving).toBe(false);
    expect(useAlert).not.toHaveBeenCalled();
  });

  it('preserves the draft on a server-side conflict', async () => {
    const { state } = await mountEditor(kind);
    await open(kind, state);
    state.form.title = 'Keep this draft';
    CrmTasksAPI.saveForm.mockRejectedValueOnce({
      response: { data: { code: 'STALE_RECORD' } },
    });
    await state.saveTask();
    expect(state.form.title).toBe('Keep this draft');
    expect(state.taskEditSnapshot.task.lockVersion).toBe(1);
  });

  it('saves details and assignment together without overwriting a newer Cable state', async () => {
    const { state } = await mountEditor(kind);
    await open(kind, state);
    state.form.title = 'My title';
    state.form.assigneeId = 3;
    const pending = deferred();
    CrmTasksAPI.saveForm.mockReturnValueOnce(pending.promise);
    const saving = state.saveTask();
    await publish({ ...initialTask, lockVersion: 3, assigneeId: 4 });
    pending.resolve(
      response({ ...initialTask, lockVersion: 2, title: 'My title' })
    );
    await saving;
    expect(CrmTasksAPI.saveForm).toHaveBeenCalledExactlyOnceWith(7, {
      title: 'My title',
      assignee_id: 3,
      lock_version: 1,
      idempotency_key: expect.any(String),
    });
    expect(CrmTasksAPI.update).not.toHaveBeenCalled();
    expect(CrmTasksAPI.assign).not.toHaveBeenCalled();
    expect(state.tasks.find(task => task.id === 7)).toMatchObject({
      lockVersion: 3,
      assigneeId: 4,
    });
    expect(state.form.title).toBe('My title');
    expect(state.selectedTask).toMatchObject({ lockVersion: 3, assigneeId: 4 });
    expect(state.taskConflict).toMatchObject({
      active: true,
      hasAuthoritative: true,
    });
  });

  it('reuses the form command key when retrying the same draft after a network failure', async () => {
    const { state } = await mountEditor(kind);
    await open(kind, state);
    state.form.title = 'Retry me';
    CrmTasksAPI.saveForm.mockRejectedValueOnce(new Error('Network error'));
    await state.saveTask();
    const first = CrmTasksAPI.saveForm.mock.calls[0][1];
    await state.saveTask();
    expect(CrmTasksAPI.saveForm.mock.calls[1][1]).toEqual(first);
    expect(CrmTasksAPI.assign).not.toHaveBeenCalled();
    expect(CrmTasksAPI.reschedule).not.toHaveBeenCalled();
  });

  it('sends details, assignment and schedule in one request and blocks double submit', async () => {
    const { state } = await mountEditor(kind);
    await open(kind, state);
    state.form.title = 'Atomic';
    state.form.assigneeId = 3;
    state.form.dueAt = '2026-10-01T12:00';
    const pending = deferred();
    CrmTasksAPI.saveForm.mockReturnValueOnce(pending.promise);
    const first = state.saveTask();
    await state.saveTask();
    expect(CrmTasksAPI.saveForm).toHaveBeenCalledExactlyOnceWith(
      7,
      expect.objectContaining({
        title: 'Atomic',
        assignee_id: 3,
        due_at: '2026-10-01T12:00',
        lock_version: 1,
      })
    );
    pending.resolve(response({ ...initialTask, lockVersion: 2 }));
    await first;
    expect(CrmTasksAPI.update).not.toHaveBeenCalled();
    expect(CrmTasksAPI.assign).not.toHaveBeenCalled();
    expect(CrmTasksAPI.reschedule).not.toHaveBeenCalled();
    expect(CrmTasksAPI.changeStatus).not.toHaveBeenCalled();
  });
});

describe('page async drawer scope', () => {
  it('renders a single history accordion without outer details, hides comments, and loads on toggle', async () => {
    const { wrapper, state } = await mountEditor('page');
    await state.openEditDrawer(initialTask);
    await flushPromises();
    expect(wrapper.find('details').exists()).toBe(false);
    const feed = wrapper.getComponent({ name: 'CrmTimelineFeed' });
    expect(feed.props('canManageComments')).toBe(false);
    expect(CrmTasksAPI.timeline).not.toHaveBeenCalled();
    CrmTasksAPI.timeline.mockRejectedValueOnce(new Error('unavailable'));
    await feed.vm.$emit('toggle', true);
    await flushPromises();
    expect(CrmTasksAPI.timeline).toHaveBeenCalledWith(initialTask.id, {
      limit: 50,
      exclude_comments: true,
    });
    expect(feed.props('error')).toBeTruthy();
    CrmTasksAPI.timeline.mockResolvedValueOnce(
      response([
        { id: 'event-1', item_type: 'event' },
        { id: 'comment-1', item_type: 'comment' },
      ])
    );
    await feed.vm.$emit('retry');
    await flushPromises();
    expect(feed.props('items')).toEqual([{ id: 'event-1', itemType: 'event' }]);
  });

  it('ignores pending history after closing the drawer', async () => {
    const { state } = await mountEditor('page');
    await state.openEditDrawer(initialTask);
    const pending = deferred();
    CrmTasksAPI.timeline.mockReturnValueOnce(pending.promise);
    const loading = state.loadTimeline(initialTask.id);
    state.closeDrawer();
    pending.resolve(response([{ id: 'obsolete' }]));
    await loading;
    expect(state.timelineItems).toEqual([]);
    expect(state.ui.isTimelineLoading).toBe(false);
  });

  it('keeps the source display ID with 50 newer history entries and clears it on task switch', async () => {
    const { state } = await mountEditor('page');
    const conversation = { id: 98765, display_id: 12, account_id: 1 };
    CrmTasksAPI.show.mockResolvedValueOnce(
      response({
        ...initialTask,
        originating_conversation_id: 98765,
        originating_conversation: conversation,
      })
    );
    CrmTasksAPI.timeline.mockResolvedValueOnce(
      response(
        Array.from({ length: 50 }, (_, id) => ({
          item_type: 'event',
          payload: { id, event_type: 'task_updated' },
        }))
      )
    );
    await state.openEditDrawer({
      ...initialTask,
      originatingConversationId: 98765,
    });

    expect(CrmTasksAPI.timeline).not.toHaveBeenCalled();
    await state.loadTimeline(initialTask.id);
    expect(state.timelineItems).toHaveLength(50);
    expect(state.originatingConversation).toEqual({
      id: 98765,
      displayId: 12,
      accountId: 1,
    });
    expect(state.form.originatingConversationDisplayId).toBe('');
    await state.openEditDrawer({
      ...initialTask,
      id: 8,
      originatingConversationId: 98766,
    });
    expect(state.originatingConversation).toBeNull();
  });

  it('resolves the same source in the deal task editor', async () => {
    const { state } = await mountEditor('panel');
    CrmTasksAPI.show.mockResolvedValueOnce(
      response({
        ...initialTask,
        originating_conversation_id: 98765,
        originating_conversation: { id: 98765, display_id: 12, account_id: 1 },
      })
    );
    state.openTaskDialog({ ...initialTask, originatingConversationId: 98765 });
    await flushPromises();
    expect(state.originatingConversation).toEqual({
      id: 98765,
      displayId: 12,
      accountId: 1,
    });
  });

  it('does not invent a noon deadline when switching an all-day task to timed mode', async () => {
    const { state } = await mountEditor('page');
    await open('page', state);
    state.form.allDay = true;
    state.form.dueAt = '2026-10-01';

    state.updateAllDay(false);

    expect(state.form.allDay).toBe(false);
    expect(state.form.dueAt).toBe('');
  });

  it('does not show old history or clear the new task loading state', async () => {
    const { state } = await mountEditor('page');
    const previous = deferred();
    const current = deferred();
    CrmTasksAPI.timeline
      .mockReturnValueOnce(previous.promise)
      .mockReturnValueOnce(current.promise);
    await state.openEditDrawer(initialTask);
    const first = state.loadTimeline(initialTask.id);
    await flushPromises();
    await state.openEditDrawer({ ...initialTask, id: 8 });
    const second = state.loadTimeline(8);
    await flushPromises();

    previous.resolve(response([{ id: 'old-task-history' }]));
    await first;
    expect(state.timelineItems).toEqual([]);
    expect(state.ui.isTimelineLoading).toBe(true);
    current.resolve(response([{ id: 'current-task-history' }]));
    await second;
    expect(state.timelineItems).toEqual([{ id: 'current-task-history' }]);
    expect(state.ui.isTimelineLoading).toBe(false);
  });

  it('shows a retryable history error and clears it after a successful retry', async () => {
    const { state } = await mountEditor('page');
    CrmTasksAPI.timeline.mockRejectedValueOnce(
      new Error('task history unavailable')
    );

    await state.openEditDrawer(initialTask);
    await state.loadTimeline(initialTask.id);

    expect(state.timelineItems).toEqual([]);
    expect(state.ui.timelineError).toBe('task history unavailable');
    expect(state.ui.isTimelineLoading).toBe(false);

    CrmTasksAPI.timeline.mockResolvedValueOnce(
      response([{ id: 'restored-task-history' }])
    );
    await state.loadTimeline(initialTask.id);

    expect(state.ui.timelineError).toBeNull();
    expect(state.timelineItems).toEqual([{ id: 'restored-task-history' }]);
  });

  it('invalidates history even when returning to the same account and task', async () => {
    const { state } = await mountEditor('page');
    const previous = deferred();
    CrmTasksAPI.timeline.mockReturnValueOnce(previous.promise);
    await state.openEditDrawer(initialTask);
    const first = state.loadTimeline(initialTask.id);
    await flushPromises();
    state.accountId = 2;
    await flushPromises();
    state.accountId = 1;
    await flushPromises();
    await state.openEditDrawer(initialTask);

    previous.resolve(response([{ id: 'obsolete-history' }]));
    await first;
    expect(state.timelineItems).toEqual([]);
    expect(state.ui.isTimelineLoading).toBe(false);
  });

  it('ignores old account deal options and create-prefill continuations', async () => {
    const { state } = await mountEditor('page');
    const previous = deferred();
    CrmDealsAPI.get.mockReturnValueOnce(previous.promise);
    const first = state.openCreateDrawer({ title: 'Account A draft' });
    state.accountId = 2;
    await flushPromises();
    CrmDealsAPI.get.mockResolvedValueOnce(
      response([{ id: 22, title: 'Account B deal' }])
    );
    await state.openCreateDrawer({ title: 'Account B draft' });

    previous.resolve(response([{ id: 11, title: 'Account A deal' }]));
    await first;
    expect(state.dealOptions).toEqual([{ value: 22, label: 'Account B deal' }]);
    expect(state.form.title).toBe('Account B draft');
  });

  it('does not publish pending drawer data after unmount', async () => {
    const { wrapper, state } = await mountEditor('page');
    const options = deferred();
    const timeline = deferred();
    CrmTasksAPI.timeline.mockReturnValueOnce(timeline.promise);
    await state.openEditDrawer(initialTask);
    const opening = state.loadTimeline(initialTask.id);
    await flushPromises();
    CrmDealsAPI.get.mockReturnValueOnce(options.promise);
    const loading = state.loadDealOptions();
    wrapper.unmount();
    wrappers.splice(wrappers.indexOf(wrapper), 1);

    options.resolve(response([{ id: 11, title: 'Obsolete deal' }]));
    timeline.resolve(response([{ id: 'obsolete-history' }]));
    await Promise.all([opening, loading]);
    expect(state.timelineItems).toEqual([]);
    expect(state.dealOptions).toEqual([]);
  });
});

it('propagates completion dialog close events to its parent', async () => {
  const wrapper = shallowMount(CrmTaskCompletionDialog, {
    props: { taskTypes: [] },
    global: {
      mocks: { $t: key => key },
      stubs: {
        Dialog: {
          name: 'Dialog',
          emits: ['close', 'confirm'],
          template: '<div />',
        },
      },
    },
  });
  wrappers.push(wrapper);

  wrapper.findComponent({ name: 'Dialog' }).vm.$emit('close');
  await flushPromises();

  expect(wrapper.emitted('close')).toHaveLength(1);
});

it('requests the selected list page with server search and stable sort params', async () => {
  const { state } = await mountEditor('page');
  state.currentPresentation = 'list';
  state.listQuickFilters.q = 'needle';
  state.listSort = { direction: 'desc', key: 'title' };
  CrmTasksAPI.get.mockReset().mockResolvedValue({
    data: {
      payload: [{ ...initialTask, id: 8, title: 'Needle' }],
      meta: { count: 26, has_more: false, page: 2, per_page: 25 },
    },
  });

  await state.handleListPageChange(2);

  expect(CrmTasksAPI.get).toHaveBeenCalledExactlyOnceWith(
    expect.objectContaining({
      page: 2,
      per_page: 25,
      q: 'needle',
      sort_by: 'title',
      sort_direction: 'desc',
      task_state: 'active',
    })
  );
  expect(state.tasks.map(task => task.id)).toEqual([8]);
  expect(state.tasksMeta).toMatchObject({ count: 26, page: 2, perPage: 25 });
});

it('sends the localized checked value as a typed custom-field search flag', async () => {
  const { state } = await mountEditor('page');
  state.currentPresentation = 'list';
  state.listQuickFilters.q = 'CHOICE_TOGGLE.YES';
  CrmTasksAPI.get.mockReset().mockResolvedValue({
    data: {
      payload: [],
      meta: { count: 0, has_more: false, page: 1, per_page: 25 },
    },
  });

  await state.loadTasks();

  expect(CrmTasksAPI.get).toHaveBeenCalledWith(
    expect.objectContaining({
      q: 'CHOICE_TOGGLE.YES',
      q_checked: true,
    })
  );
});

it('resets a non-empty quick search with one authoritative request', async () => {
  const { state } = await mountEditor('page');
  state.currentPresentation = 'list';
  vi.useFakeTimers();

  try {
    state.listQuickFilters.q = 'needle';
    await flushPromises();
    CrmTasksAPI.get.mockReset().mockResolvedValue({
      data: {
        payload: [],
        meta: { count: 0, has_more: false, page: 1, per_page: 25 },
      },
    });

    await state.resetFilters();
    await vi.advanceTimersByTimeAsync(350);

    expect(CrmTasksAPI.get).toHaveBeenCalledTimes(1);
    expect(CrmTasksAPI.get).toHaveBeenCalledWith(
      expect.objectContaining({ page: 1, per_page: 25 })
    );
  } finally {
    vi.useRealTimers();
  }
});

it('refetches the last valid list page when the current page becomes empty', async () => {
  const { state } = await mountEditor('page');
  state.currentPresentation = 'list';
  state.listCurrentPage = 2;
  CrmTasksAPI.get
    .mockReset()
    .mockResolvedValueOnce({
      data: {
        payload: [],
        meta: { count: 25, has_more: false, page: 2, per_page: 25 },
      },
    })
    .mockResolvedValueOnce({
      data: {
        payload: [structuredClone(initialTask)],
        meta: { count: 25, has_more: false, page: 1, per_page: 25 },
      },
    });

  await state.loadTasks();

  expect(state.listCurrentPage).toBe(1);
  expect(CrmTasksAPI.get).toHaveBeenNthCalledWith(
    1,
    expect.objectContaining({ page: 2, per_page: 25 })
  );
  expect(CrmTasksAPI.get).toHaveBeenNthCalledWith(
    2,
    expect.objectContaining({ page: 1, per_page: 25 })
  );
  expect(state.tasks.map(task => task.id)).toEqual([7]);
});

it('cancels pending reloads and restores preferences before loading a different account', async () => {
  localStorage.setItem(
    'crm-tasks-page-preferences',
    JSON.stringify({
      1: { currentPresentation: 'list' },
      2: {
        currentPresentation: 'list',
        listQuickFilters: { q: 'new account search' },
        listSort: { direction: 'desc', key: 'title' },
      },
    })
  );
  const { state } = await mountEditor('page');
  state.currentPresentation = 'list';
  state.listCurrentPage = 3;
  vi.useFakeTimers();

  state.listQuickFilters.q = 'old account pending search';
  await flushPromises();
  CrmTasksAPI.get.mockReset().mockResolvedValue({
    data: {
      payload: [structuredClone(initialTask)],
      meta: { count: 1, has_more: false, page: 1, per_page: 25 },
    },
  });

  try {
    state.accountId = 2;
    await flushPromises();
    await vi.advanceTimersByTimeAsync(350);

    expect(state.listCurrentPage).toBe(1);
    expect(state.listQuickFilters.q).toBe('new account search');
    expect(state.listSort).toEqual({ direction: 'desc', key: 'title' });
    expect(CrmTasksAPI.get).toHaveBeenCalledExactlyOnceWith(
      expect.objectContaining({
        page: 1,
        per_page: 25,
        q: 'new account search',
        sort_by: 'title',
        sort_direction: 'desc',
      })
    );
  } finally {
    vi.useRealTimers();
  }
});

it('reclassifies a sales task as standalone personal in one form save', async () => {
  const { state } = await mountEditor('page');
  await open('page', state);
  state.form.contextKind = 'personal';
  state.form.dealId = '';

  await state.saveTask();

  expect(CrmTasksAPI.saveForm).toHaveBeenCalledExactlyOnceWith(7, {
    context_kind: 'personal',
    deal_id: null,
    lock_version: 1,
    idempotency_key: expect.any(String),
  });
});

it.each(['page', 'panel'])(
  '%s edit reconciles custom fields against the persisted context',
  async kind => {
    const definitions = [
      { key: 'shared_note', defaultValue: 'shared default', rules: {} },
      {
        key: 'sales_note',
        defaultValue: 'sales default',
        rules: { contexts: ['deal_task'] },
      },
      {
        key: 'personal_note',
        defaultValue: 'personal default',
        rules: { contexts: ['standalone_task'] },
      },
    ];
    taskFieldDefinitions.push(...definitions);
    CrmTasksAPI.get.mockResolvedValue(
      response([
        {
          ...initialTask,
          customAttributes: {
            shared_note: 'keep me',
            personal_note: 'remove me',
          },
        },
      ])
    );

    const { state } = await mountEditor(
      kind,
      kind === 'panel' ? { taskFieldDefinitions: definitions } : {}
    );
    await open(kind, state);

    expect(state.form.customAttributes).toEqual({
      shared_note: 'keep me',
      sales_note: 'sales default',
    });
  }
);

it('round-trips the cancelled preference through storage and page remount', async () => {
  const first = await mountEditor('page');
  first.state.filters.taskState = 'cancelled';
  first.state.persistTasksPreferences();
  await flushPromises();
  first.wrapper.unmount();
  wrappers.splice(wrappers.indexOf(first.wrapper), 1);
  const second = await mountEditor('page');
  expect(second.state.filters.taskState).toBe('cancelled');
});

it('keeps the inline title draft on a concurrent task update', async () => {
  const { state } = await mountEditor('page');
  state.startEditingTaskTitle(state.tasks[0]);
  state.taskTitleDraft = 'Inline draft';
  await publish({ ...initialTask, lockVersion: 2, title: 'Other title' });
  await state.saveTaskTitle(state.tasks[0]);
  expect(CrmTasksAPI.update).not.toHaveBeenCalled();
  expect(state.taskTitleDraft).toBe('Inline draft');
});

it('does not apply a mutation response from the previous account', async () => {
  const { state } = await mountEditor('page');
  const pending = deferred();
  const updating = state.runTaskMutation(() => pending.promise);
  const rejected = expect(updating).rejects.toThrow('STALE_RECORD');
  CrmTasksAPI.get.mockResolvedValue(response([]));
  state.accountId = 2;
  await flushPromises();
  pending.resolve(response({ ...initialTask, lockVersion: 2 }));
  await rejected;
  expect(state.tasks).toEqual([]);
});

it('drops a late list response after the deal scope is cleared', async () => {
  const { wrapper, state } = await mountEditor('panel');
  const pending = deferred();
  CrmTasksAPI.get.mockReturnValueOnce(pending.promise);
  const loading = state.loadTasks();
  await wrapper.setProps({ deal: null });
  pending.resolve(response([initialTask]));
  await loading;
  expect(state.tasks).toEqual([]);
  expect(state.selectedTask).toBeNull();
});

it('preserves completion and cancellation actor metadata and renders the drawer completion summary without automatic verification claims', async () => {
  runtime.renderTranslationParams = true;
  CrmTasksAPI.get.mockResolvedValue(
    response([
      {
        ...initialTask,
        id: 81,
        lock_version: 3,
        completed_at: '2026-11-12T08:30:00Z',
        completed_by_id: 9,
        completed_by: {
          id: 9,
          name: 'Manager Verifier',
          email: 'verifier@example.test',
        },
        outcome: 'answered',
        outcome_note: 'Spoke with client, agreed on Tuesday',
        task_outcome: {
          id: 31,
          code: 'answered',
          name: 'Answered',
          system: true,
        },
      },
    ])
  );

  const wrapper = shallowMount(CrmTasksPage, {
    global: {
      mocks: { $t: key => key },
      stubs: {
        CrmTaskCompletionDialog: {
          name: 'CrmTaskCompletionDialog',
          emits: ['close', 'confirm'],
          template: '<div />',
          methods: { open() {}, close() {} },
        },
        Dialog: {
          name: 'Dialog',
          template: '<div />',
          methods: { open() {}, close() {} },
        },
        SchedulingDrawer: {
          name: 'SchedulingDrawer',
          template: '<div><slot /><slot name="footer" /></div>',
        },
      },
    },
  });
  wrappers.push(wrapper);
  await flushPromises();
  const state = wrapper.vm.$.setupState;
  state.currentPresentation = 'list';
  state.filters.taskState = 'all';
  await state.loadTasks();
  await flushPromises();

  expect(state.tasks[0]).toMatchObject({
    id: 81,
    completedAt: '2026-11-12T08:30:00Z',
    completedById: 9,
    completedBy: {
      id: 9,
      name: 'Manager Verifier',
      email: 'verifier@example.test',
    },
    outcome: 'answered',
    outcomeNote: 'Spoke with client, agreed on Tuesday',
  });

  await state.openEditDrawer(state.tasks[0]);
  await flushPromises();

  const summary = wrapper.find('.crm-task-drawer-lifecycle-summary');
  expect(summary.exists()).toBe(true);
  expect(summary.text()).toContain('Manager Verifier');
  expect(summary.text()).toContain('Spoke with client, agreed on Tuesday');
  expect(summary.text()).toContain('01:30 PM');
  expect(summary.classes()).not.toContain('rounded-xl');
  expect(summary.classes()).not.toContain('outline');
  expect(state.selectedTaskLifecycleSummary).toMatchObject({
    title: 'CRM.TASKS.LIFECYCLE.COMPLETED_SUMMARY_TITLE',
    actorLine: expect.stringContaining('CRM.TASKS.LIFECYCLE.COMPLETED_BY_AT'),
    outcomeLine: expect.stringContaining('CRM.TASKS.LIFECYCLE.RECORDED_RESULT'),
    detailLine: expect.stringContaining('CRM.TASKS.LIFECYCLE.RECORDED_NOTE'),
    manualNote: 'CRM.TASKS.LIFECYCLE.MANUAL_COMPLETION_NOTE',
  });
});

it('renders cancelled task actor summary using assignee fallback or unknown actor when cancelledBy is absent', async () => {
  runtime.renderTranslationParams = true;
  CrmTasksAPI.get.mockResolvedValue(
    response([
      {
        ...initialTask,
        id: 82,
        cancelled_at: '2026-11-12T09:15:00Z',
        cancelled_by_id: 1,
        cancelled_by: null,
        cancellation_reason: 'Client postponed',
      },
      {
        ...initialTask,
        id: 83,
        cancelled_at: '2026-11-12T09:20:00Z',
        cancelled_by_id: null,
        cancelled_by: null,
        cancellation_reason: 'Legacy cancellation',
      },
    ])
  );

  const { state } = await mountEditor('page');
  state.currentPresentation = 'list';
  state.filters.taskState = 'all';
  await state.loadTasks();
  await flushPromises();
  await state.openEditDrawer(state.tasks[0]);
  expect(state.selectedTaskLifecycleSummary).toMatchObject({
    title: 'CRM.TASKS.LIFECYCLE.CANCELLED_SUMMARY_TITLE',
    actorLine: expect.stringContaining('CRM.TASKS.LIFECYCLE.CANCELLED_BY_AT'),
    detailLine: expect.stringContaining(
      'CRM.TASKS.LIFECYCLE.RECORDED_CANCEL_REASON'
    ),
    manualNote: 'CRM.TASKS.LIFECYCLE.MANUAL_CANCELLATION_NOTE',
  });

  await state.openEditDrawer(state.tasks[1]);
  expect(state.selectedTaskLifecycleSummary).toMatchObject({
    title: 'CRM.TASKS.LIFECYCLE.CANCELLED_SUMMARY_TITLE',
    actorLine: expect.stringContaining('CRM.TASKS.LIFECYCLE.CANCELLED_BY_AT'),
  });
});

it.each([
  ['invalid/timezone', 'Asia/Almaty'],
  ['Eastern Time (US & Canada)', 'America/New_York'],
  ['', 'Asia/Almaty'],
  [undefined, 'Asia/Almaty'],
  ['Europe/Berlin', 'Europe/Berlin'],
])(
  'resolves the Task page workspace timezone for %s',
  async (configured, expected) => {
    runtime.accountTimezone = configured;
    const { state } = await mountEditor('page');
    state.tasksMeta = {};
    expect(state.workspaceTimezone).toBe(expected);
    state.tasksMeta = { workspaceTimezone: 'America/New_York' };
    expect(state.workspaceTimezone).toBe('America/New_York');
  }
);

it('renders Task summary with a canonical Kazakh month in stripped ICU', async () => {
  runtime.locale = 'kk';
  const nativeParts = Intl.DateTimeFormat.prototype.formatToParts;
  const spy = vi
    .spyOn(Intl.DateTimeFormat.prototype, 'formatToParts')
    .mockImplementation(function parts(date) {
      return nativeParts
        .call(this, date)
        .map(part =>
          part.type === 'month' ? { ...part, value: 'M11' } : part
        );
    });
  try {
    const { state } = await mountEditor('page');
    const text = state.formatTaskLifecycleTimestamp('2026-11-14T20:00:00Z');
    expect(text).toContain('қар.');
    expect(text).toContain('01:00');
    expect(text).not.toContain('M11');
  } finally {
    spy.mockRestore();
  }
});

it('keeps Save and teal Complete followed by overflow in the task footer', async () => {
  const { wrapper, state } = await mountEditor('page');
  state.selectedTask = { ...initialTask };
  state.drawerOpen = true;
  await flushPromises();
  const footer = wrapper.find('footer');
  const buttons = footer.findAllComponents({ name: 'Button' });
  expect(
    buttons.some(button => button.props('label') === 'CRM.TASKS.FORM.CLOSE')
  ).toBe(false);
  expect(
    buttons.some(button => button.props('label') === 'CRM.GENERAL.SAVE')
  ).toBe(true);
  const completeIndex = buttons.findIndex(
    button => button.props('icon') === 'i-lucide-check'
  );
  expect(completeIndex).toBeGreaterThanOrEqual(0);
  expect(buttons[completeIndex].props()).toMatchObject({
    color: 'teal',
    variant: 'faded',
    label: 'CRM.TASKS.RESULT_DIALOG.ACTION',
  });
  expect(buttons[completeIndex + 1].props('icon')).toBe('i-lucide-ellipsis');
  expect(buttons.every(button => button.attributes('type') === 'button')).toBe(
    true
  );
});

it('hides task overflow for regular agents while keeping completion', async () => {
  runtime.isAdmin = false;
  try {
    const { wrapper, state } = await mountEditor('page');
    state.selectedTask = { ...initialTask };
    state.drawerOpen = true;
    await flushPromises();
    const buttons = wrapper
      .find('footer')
      .findAllComponents({ name: 'Button' });
    expect(
      buttons.some(button => button.props('icon') === 'i-lucide-ellipsis')
    ).toBe(false);
    expect(
      buttons.some(button => button.props('icon') === 'i-lucide-check')
    ).toBe(true);
  } finally {
    runtime.isAdmin = true;
  }
});

describe('task page centered modal', () => {
  afterEach(() => {
    runtime.isAdmin = true;
  });

  it('opens the task editor as a centered two-column modal', async () => {
    const { state, wrapper } = await mountEditor('page');
    await open('page', state);
    await flushPromises();
    const drawer = wrapper.findComponent({ name: 'SchedulingDrawer' });
    expect(drawer.props()).toMatchObject({
      placement: 'center',
      width: 'xl',
      contentClass: 'p-0',
    });
    expect(drawer.props('panelClass')).toContain('sm:max-w-3xl');
    expect(drawer.props('panelClass')).toContain('sm:h-auto');
  });

  it('shows the more-actions menu to administrators only', async () => {
    const admin = await mountEditor('page');
    await open('page', admin.state);
    await flushPromises();
    const moreActions = wrapper =>
      wrapper
        .findAll('footer button-stub, footer button')
        .filter(
          button =>
            button.attributes('aria-label') === 'CRM.TASKS.FORM.MORE_ACTIONS'
        );
    expect(moreActions(admin.wrapper)).toHaveLength(1);

    runtime.isAdmin = false;
    const agent = await mountEditor('page');
    await open('page', agent.state);
    await flushPromises();
    expect(moreActions(agent.wrapper)).toHaveLength(0);

    agent.state.taskActionsOpen = true;
    agent.state.handleTaskAction({ action: 'archive' });
    expect(agent.state.taskActionsOpen).toBe(true);
  });

  it('collapses more details when switching from task A to task B in the open modal', async () => {
    const { state, wrapper } = await mountEditor('page');
    CrmTasksAPI.show.mockResolvedValueOnce(
      response({ ...initialTask, startAt: '2026-11-30T10:00:00Z' })
    );
    await state.openEditDrawer({
      ...initialTask,
      startAt: '2026-11-30T10:00:00Z',
    });
    await flushPromises();
    const fields = () => wrapper.findComponent({ name: 'CrmTaskFormFields' });
    const firstUid = fields().vm.$.uid;
    expect(fields().vm.$.vnode.key).toBe(initialTask.id);

    CrmTasksAPI.show.mockResolvedValueOnce(
      response({ ...initialTask, id: 8, startAt: null })
    );
    await state.openEditDrawer({ ...initialTask, id: 8, startAt: null });
    await flushPromises();
    expect(fields().vm.$.vnode.key).toBe(8);
    expect(fields().vm.$.uid).not.toBe(firstUid);
  });

  it('passes timeline error directly to CrmTimelineFeed without a nested details wrapper', async () => {
    const { state, wrapper } = await mountEditor('page');
    await open('page', state);
    await flushPromises();
    state.ui.timelineError = 'unavailable';
    await flushPromises();
    expect(wrapper.find('details').exists()).toBe(false);
    const feed = wrapper.getComponent({ name: 'CrmTimelineFeed' });
    expect(feed.props('error')).toBe('unavailable');
    expect(feed.props('canManageComments')).toBe(false);
  });

  it('loads appointments lazily with bounded params and ignores stale contact search responses', async () => {
    const ContactsAPI = (await import('dashboard/api/contacts')).default;
    const SchedulingAppointmentsAPI = (
      await import('dashboard/api/scheduling/appointments')
    ).default;
    ContactsAPI.search.mockReset();
    SchedulingAppointmentsAPI.get.mockReset().mockResolvedValue({
      data: { payload: [] },
    });

    let resolveFirst;
    let resolveSecond;
    const signals = [];
    ContactsAPI.search
      .mockImplementationOnce((_q, _p, _s, _l, opts) => {
        signals.push(opts.signal);
        return new Promise(resolve => {
          resolveFirst = resolve;
        });
      })
      .mockImplementationOnce((_q, _p, _s, _l, opts) => {
        signals.push(opts.signal);
        return new Promise(resolve => {
          resolveSecond = resolve;
        });
      });

    const { state, wrapper } = await mountEditor('page');
    await state.openCreateDrawer();
    await flushPromises();

    expect(SchedulingAppointmentsAPI.get).not.toHaveBeenCalled();

    const fields = wrapper.getComponent({ name: 'CrmTaskFormFields' });
    fields.vm.$emit('openSecondary');
    await flushPromises();
    expect(SchedulingAppointmentsAPI.get).toHaveBeenCalledWith(
      { page: 1, per_page: 25, sort: 'recent' },
      { signal: expect.any(AbortSignal) }
    );

    fields.vm.$emit('searchContacts', 'alpha');
    fields.vm.$emit('searchContacts', 'beta');
    expect(signals[0].aborted).toBe(true);
    expect(signals[1].aborted).toBe(false);

    resolveSecond({
      data: { payload: [{ id: 22, name: 'Beta Contact' }] },
    });
    await flushPromises();
    expect(fields.props('contactOptions')).toEqual([
      { value: 22, label: 'Beta Contact' },
    ]);

    resolveFirst({
      data: { payload: [{ id: 11, name: 'Alpha Contact' }] },
    });
    await flushPromises();
    expect(fields.props('contactOptions')).toEqual([
      { value: 22, label: 'Beta Contact' },
    ]);
  });

  it('sends include_archived=true and keeps both active and archived tasks in list view', async () => {
    const { state } = await mountEditor('page');
    state.currentPresentation = 'list';
    state.filters.taskState = 'all';
    state.filters.archived = true;
    CrmTasksAPI.get.mockReset().mockResolvedValue(response([]));

    await state.loadTasks();

    expect(CrmTasksAPI.get).toHaveBeenCalledWith(
      expect.objectContaining({
        include_archived: true,
        task_state: 'all',
      })
    );
    expect(CrmTasksAPI.get.mock.calls[0][0].archived).toBeUndefined();
    expect(
      state.taskMatchesRealtimeFilters({
        ...structuredClone(initialTask),
        archivedAt: null,
      })
    ).toBe(true);
    expect(
      state.taskMatchesRealtimeFilters({
        ...structuredClone(initialTask),
        archivedAt: '2026-09-05T10:00:00Z',
      })
    ).toBe(true);

    state.filters.archived = false;
    expect(
      state.taskMatchesRealtimeFilters({
        ...structuredClone(initialTask),
        archivedAt: '2026-09-05T10:00:00Z',
      })
    ).toBe(false);
  });
});

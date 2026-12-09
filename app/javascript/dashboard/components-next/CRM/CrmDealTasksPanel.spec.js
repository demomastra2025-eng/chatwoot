import { flushPromises, mount, shallowMount } from '@vue/test-utils';
import { describe, expect, it, vi } from 'vitest';
import { ref } from 'vue';

vi.mock('dashboard/composables/store', () => ({
  useMapGetter: () => ref(1),
}));

vi.mock('vue-i18n', () => ({
  useI18n: () => ({
    locale: ref('en'),
    t: (key, params = {}) => (params.date ? `${key}:${params.date}` : key),
  }),
}));

vi.mock('dashboard/api/crm/tasks', () => ({
  default: {
    get: vi.fn().mockResolvedValue({ data: { payload: [] } }),
  },
}));

vi.mock('dashboard/api/crm/deals', () => ({
  default: {
    clearWaiting: vi.fn(),
    setWaiting: vi.fn(),
  },
}));

vi.mock('dashboard/composables', () => ({
  useAlert: vi.fn(),
}));

import CrmDealTasksPanel from './CrmDealTasksPanel.vue';
import CrmTasksAPI from 'dashboard/api/crm/tasks';
import DateTimePicker from 'dashboard/components/ui/DateTimePicker.vue';
import panelSource from './CrmDealTasksPanel.vue?raw';

const DialogStub = {
  name: 'Dialog',
  props: ['disableConfirmButton'],
  setup(_, { expose }) {
    expose({ close: vi.fn(), open: vi.fn() });
  },
  template: '<div><slot /></div>',
};

const deal = {
  id: 1,
  lockVersion: 0,
  title: 'First deal',
};

const mountPanel = props =>
  shallowMount(CrmDealTasksPanel, {
    props: {
      deal,
      ...props,
    },
    global: {
      mocks: { $t: key => key },
      stubs: { Dialog: DialogStub },
    },
  });

describe('CrmDealTasksPanel waiting controls', () => {
  it('allows deal managers to set waiting without task permissions', async () => {
    const wrapper = mountPanel({
      canManageDeals: true,
      canManageTasks: false,
    });
    await flushPromises();

    const actionLabels = wrapper
      .findAllComponents({ name: 'Button' })
      .map(button => button.props('label'));
    expect(actionLabels).toContain('CRM.DEALS.WAITING.SET_ACTION');
    expect(wrapper.text()).not.toContain(
      'CRM.DEALS.WAITING.CREATE_WAKE_UP_TASK'
    );
  });

  it('keeps confirmation disabled until the date and reason are present', async () => {
    const wrapper = mountPanel({ canManageDeals: true });
    await flushPromises();

    // The task form dialog comes first and the waiting dialog second. A task no longer needs a status to be saved,
    // so only the second dialog is the one that must stay disabled without a date and reason.
    const waitingDialog = wrapper.findAllComponents({ name: 'Dialog' })[1];
    expect(waitingDialog.props('disableConfirmButton')).toBe(true);
  });
});

describe('CrmDealTasksPanel load states', () => {
  it('shows a retryable error instead of the confirmed-empty state', async () => {
    CrmTasksAPI.get.mockRejectedValueOnce(new Error('Network unavailable'));
    const wrapper = mountPanel({ canManageTasks: true });
    await flushPromises();

    const errorState = wrapper.findComponent({ name: 'SchedulingErrorState' });
    expect(errorState.exists()).toBe(true);
    expect(wrapper.text()).not.toContain('CRM.DEALS.TASKS.EMPTY_TITLE');

    CrmTasksAPI.get.mockResolvedValueOnce({ data: { payload: [] } });
    await wrapper.vm.$.setupState.loadTasks();
    await flushPromises();

    expect(wrapper.vm.$.setupState.ui.error).toBeNull();
    expect(
      wrapper.findComponent({ name: 'SchedulingErrorState' }).exists()
    ).toBe(false);
    expect(wrapper.text()).toContain('CRM.DEALS.TASKS.EMPTY_TITLE');
  });

  it.each([
    ['reassigned', { dealId: 2 }],
    ['archived', { archivedAt: '2026-09-20T10:00:00Z' }],
    ['cancelled', { cancelledAt: '2026-09-20T10:00:00Z' }],
  ])(
    'closes a selected task after it is %s in realtime',
    async (_state, change) => {
      const task = {
        assigneeId: 1,
        dealId: deal.id,
        id: 7,
        lockVersion: 1,
        title: 'Follow up',
      };
      CrmTasksAPI.get.mockResolvedValueOnce({ data: { payload: [task] } });
      const wrapper = mountPanel({ canManageTasks: true });
      await flushPromises();
      const state = wrapper.vm.$.setupState;
      state.openTaskDialog(task);

      state.applyTaskRealtimeUpdate({
        ...task,
        ...change,
        lockVersion: 2,
      });

      expect(state.tasks).toEqual([]);
      expect(state.selectedTask).toBeNull();
    }
  );
});

describe('CrmDealTasksPanel all-day form', () => {
  it('renders all-day dueOn without a synthetic time', async () => {
    CrmTasksAPI.get.mockResolvedValueOnce({
      data: {
        payload: [
          {
            allDay: true,
            dealId: deal.id,
            dueOn: '2026-09-23',
            id: 7,
            title: 'All-day follow up',
          },
        ],
      },
    });
    const wrapper = mountPanel({ canManageTasks: true });
    await flushPromises();

    expect(wrapper.text()).toContain('CRM.DEALS.TASKS.DUE_AT:Sep 23, 2026');
    expect(wrapper.text()).not.toContain('00:00');
  });

  it('shows a date-only due field and hides the timed start field', async () => {
    const wrapper = mountPanel({ canManageTasks: true });
    await flushPromises();
    const state = wrapper.vm.$.setupState;
    state.openCreateTaskDialog();
    state.updateAllDay(true);
    await flushPromises();

    const taskDialog = wrapper.findAllComponents({ name: 'Dialog' })[0];
    const fields = taskDialog.findAllComponents({
      name: 'SchedulingDateTimeField',
    });
    expect(wrapper.findComponent({ name: 'Switch' }).props('modelValue')).toBe(
      true
    );
    expect(fields).toHaveLength(1);
    expect(fields[0].props('type')).toBe('date');
  });
});

describe('CrmDealTasksPanel date field padding', () => {
  it('keeps the calendar icon outside the start and due text inputs', async () => {
    const wrapper = mountPanel({ canManageTasks: true });
    await flushPromises();
    wrapper.vm.$.setupState.openCreateTaskDialog();
    await flushPromises();
    await wrapper
      .get('[data-testid="crm-deal-task-start-add"]')
      .trigger('click');

    const fields = wrapper
      .findAllComponents({ name: 'Dialog' })[0]
      .findAllComponents({ name: 'SchedulingDateTimeField' });
    expect(fields).toHaveLength(2);

    fields.forEach(field => {
      const inputClass = field.props('inputClass');
      expect(inputClass).not.toMatch(/(^|\s)!?(px|pr)-/);

      const picker = mount(DateTimePicker, {
        props: { inputClass, type: field.props('type') },
      });
      const input = picker.get('input');
      const calendarIcon = picker.get('.reka-date-time-picker__icon-trigger');
      expect(input.classes()).toContain('min-w-0');
      expect(calendarIcon.classes()).toContain('shrink-0');
      expect(calendarIcon.element.parentElement).toBe(
        input.element.parentElement
      );
      picker.unmount();
    });
  });

  it('does not override the date input right padding in dialog styles', () => {
    const style = panelSource.slice(panelSource.indexOf('<style'));
    const rules = [...style.matchAll(/([^{}]+)\{([^{}]*)\}/g)];
    const dateInputPadding = rules.filter(
      ([, selector, body]) =>
        /reka-date-time-picker__input\)/.test(selector) &&
        !/:not\(\.reka-date-time-picker__input\)/.test(selector) &&
        /\b(px|pr)-\d/.test(body)
    );
    expect(dateInputPadding).toEqual([]);
  });
});

describe('CrmDealTasksPanel start time', () => {
  const openDialog = async (task = null) => {
    const wrapper = mountPanel({ canManageTasks: true });
    await flushPromises();
    const state = wrapper.vm.$.setupState;
    if (task) state.fillFormFromTask(task);
    else state.openCreateTaskDialog();
    await flushPromises();
    return { state, wrapper };
  };
  const dateLabels = wrapper =>
    wrapper
      .findAllComponents({ name: 'Dialog' })[0]
      .findAllComponents({ name: 'SchedulingDateTimeField' })
      .map(field => field.props('label'));
  const startAdd = wrapper =>
    wrapper.find('[data-testid="crm-deal-task-start-add"]');

  it('shows the due date with a compact start action by default', async () => {
    const { wrapper } = await openDialog();
    expect(dateLabels(wrapper)).toEqual(['CRM.TASKS.FORM.DUE_AT']);
    expect(startAdd(wrapper).attributes()).toMatchObject({
      type: 'button',
      size: 'xs',
      variant: 'ghost',
      color: 'slate',
      icon: 'i-lucide-plus',
      label: 'CRM.TASKS.FORM.ADD_START_AT',
      'aria-label': 'CRM.TASKS.FORM.ADD_START_AT_ARIA',
    });
  });

  it('places the start next to the due date on request and hides it again', async () => {
    const { state, wrapper } = await openDialog();
    await startAdd(wrapper).trigger('click');
    expect(dateLabels(wrapper)).toEqual([
      'CRM.TASKS.FORM.DUE_AT',
      'CRM.TASKS.FORM.START_AT',
    ]);
    expect(startAdd(wrapper).exists()).toBe(false);
    state.form.startAt = '2026-12-01T09:00';
    await flushPromises();
    const remove = wrapper.get('[data-testid="crm-deal-task-start-remove"]');
    expect(remove.attributes()).toMatchObject({
      type: 'button',
      icon: 'i-lucide-x',
      'aria-label': 'CRM.TASKS.FORM.REMOVE_START_AT',
    });
    await remove.trigger('click');
    expect(state.form.startAt).toBe('');
    expect(dateLabels(wrapper)).toEqual(['CRM.TASKS.FORM.DUE_AT']);
    expect(startAdd(wrapper).exists()).toBe(true);
  });

  it('shows a saved start at once and resets the request for the next task', async () => {
    const { state, wrapper } = await openDialog({
      id: 3,
      title: 'Call',
      startAt: '2026-11-30T10:00:00Z',
      dueAt: '2026-11-30T11:00:00Z',
    });
    expect(dateLabels(wrapper)).toContain('CRM.TASKS.FORM.START_AT');
    state.openCreateTaskDialog();
    await flushPromises();
    expect(dateLabels(wrapper)).toEqual(['CRM.TASKS.FORM.DUE_AT']);
  });

  it('keeps meetings on a visible start field without a remove action', async () => {
    const { state, wrapper } = await openDialog();
    state.form.activityType = 'meeting';
    await flushPromises();
    expect(dateLabels(wrapper)).toContain('CRM.TASKS.FORM.START_AT');
    expect(
      wrapper.find('[data-testid="crm-deal-task-start-remove"]').exists()
    ).toBe(false);
  });

  it('uses the inline-managed task type field in the dialog', async () => {
    const { wrapper } = await openDialog();
    const type = wrapper.findComponent({ name: 'CrmTaskTypeSelectField' });
    expect(type.props('label')).toBe('CRM.TASKS.FORM.ACTIVITY_TYPE');
    expect(type.attributes('class')).toContain(
      'crm-task-dialog-select-control'
    );
  });
});

import { describe, expect, it, vi } from 'vitest';
import { shallowMount } from '@vue/test-utils';
import { taskTimeBucket } from 'dashboard/routes/dashboard/crm/taskTimeBuckets';
import en from 'dashboard/i18n/locale/en/crm.json';
import ru from 'dashboard/i18n/locale/ru/crm.json';
import kk from 'dashboard/i18n/locale/kk/crm.json';
import CrmTaskFormFields from './CrmTaskFormFields.vue';

const form = {
  activityType: 'task',
  allDay: false,
  assigneeId: 7,
  contextKind: 'personal',
  customAttributes: {},
  dealId: '',
  description: '',
  dueAt: '',
  originatingConversationDisplayId: '#12',
  originatingConversationId: 42,
  priority: 'medium',
  startAt: '',
  statusId: 1,
  title: '',
};

describe('shared task creation fields', () => {
  it('uses the resolved conversation display ID for the source action', () => {
    const wrapper = shallowMount(CrmTaskFormFields, {
      props: {
        accountId: 74,
        conversation: { id: 42, displayId: 12 },
        form: { ...form },
        updateFormActivityType: vi.fn(),
        updateAllDay: vi.fn(),
      },
      global: { mocks: { $t: key => key } },
    });
    expect(
      wrapper.findComponent({ name: 'CrmConversationLink' }).props()
    ).toMatchObject({ accountId: 74, displayId: 12 });
    expect(wrapper.text()).toContain('CRM.GENERAL.CONVERSATION_SOURCE');
  });

  it('sets a due preset and derives the context from a linked deal', async () => {
    const wrapper = shallowMount(CrmTaskFormFields, {
      props: {
        form: { ...form },
        updateFormActivityType: vi.fn(),
        updateAllDay: vi.fn(),
      },
      global: { mocks: { $t: key => key } },
    });
    const buttons = wrapper.findAllComponents({ name: 'Button' });
    const tomorrow = buttons.find(
      button =>
        button.props('label') === 'CRM.TASKS.BOARD.TIME_BUCKETS.TOMORROW'
    );
    expect(tomorrow.props()).toMatchObject({ size: 'xs' });
    await tomorrow.vm.$emit('click');
    expect(wrapper.emitted('update:field').at(-1)[0]).toBe('dueAt');
    await wrapper.get('[data-testid="crm-task-more-details"]').trigger('click');
    const deal = wrapper
      .findAllComponents({ name: 'SchedulingSelectField' })
      .find(field => field.props('label') === 'CRM.TASKS.FORM.DEAL');
    await deal.vm.$emit('update:modelValue', 9);
    expect(wrapper.emitted('update:field').slice(-2)).toEqual([
      ['dealId', 9],
      ['contextKind', 'sales'],
    ]);
  });

  it('splits the task into a main column and a properties panel', () => {
    const wrapper = shallowMount(CrmTaskFormFields, {
      props: {
        form: { ...form },
        updateFormActivityType: vi.fn(),
        updateAllDay: vi.fn(),
      },
      global: { mocks: { $t: key => key } },
    });
    expect(
      wrapper.get('[data-testid="crm-task-form-columns"]').classes()
    ).toContain('md:grid-cols-[minmax(0,3fr)_minmax(0,2fr)]');
    const main = wrapper.get('[data-testid="crm-task-main"]');
    const title = main.findComponent({ name: 'Input' });
    expect(title.props()).toMatchObject({
      variant: 'flat',
      placeholder: 'CRM.TASKS.FORM.TITLE_PLACEHOLDER',
    });
    expect(main.findComponent({ name: 'TextArea' }).exists()).toBe(true);
    const properties = wrapper.get('[data-testid="crm-task-properties"]');
    const propertyLabels = properties
      .findAll('[label]')
      .filter(field => !field.element.tagName.startsWith('BUTTON'))
      .map(field => field.attributes('label'));
    expect(propertyLabels).toEqual([
      'CRM.TASKS.FORM.ASSIGNEE',
      'CRM.TASKS.FORM.DUE_AT',
      'CRM.TASKS.FORM.PRIORITY',
      'CRM.TASKS.FORM.ACTIVITY_TYPE',
      'CRM.TASKS.FORM.STATUS',
    ]);
    expect(properties.findComponent({ name: 'Switch' }).exists()).toBe(true);
    expect(wrapper.text()).toContain('CRM.GENERAL.LINKED_CONVERSATION');
    expect(
      wrapper.findComponent({ name: 'CrmConversationLink' }).props()
    ).toMatchObject({ accountId: null, displayId: '12' });
  });

  it('collapses empty secondary fields behind one disclosure', async () => {
    const wrapper = shallowMount(CrmTaskFormFields, {
      props: {
        form: { ...form },
        updateFormActivityType: vi.fn(),
        updateAllDay: vi.fn(),
      },
      global: { mocks: { $t: key => key } },
    });
    const toggle = wrapper.get('[data-testid="crm-task-more-details"]');
    expect(toggle.attributes('label')).toBe('CRM.TASKS.FORM.MORE_DETAILS');
    expect(toggle.attributes('aria-expanded')).toBe('false');
    expect(toggle.attributes('icon')).toBe('i-lucide-chevron-right');
    expect(wrapper.find('[data-testid="crm-task-secondary"]').exists()).toBe(
      false
    );
    expect(wrapper.find('details').exists()).toBe(false);
    const visibleLabels = () =>
      wrapper.findAll('[label]').map(field => field.attributes('label'));
    expect(visibleLabels()).not.toContain('CRM.TASKS.FORM.START_AT');
    expect(visibleLabels()).not.toContain('CRM.TASKS.FORM.CONTEXT_KIND');

    await toggle.trigger('click');
    expect(toggle.attributes('aria-expanded')).toBe('true');
    expect(toggle.attributes('icon')).toBe('i-lucide-chevron-down');
    const labels = visibleLabels();
    expect(labels).not.toContain('CRM.TASKS.FORM.CONTEXT_KIND');
    // The start time lives next to the due date, not under the disclosure.
    expect(labels).not.toContain('CRM.TASKS.FORM.START_AT');
    expect(labels).toContain('CRM.TASKS.FORM.DEAL');
    expect(labels).toContain('CRM.TASKS.FORM.CONTACT');
    expect(labels).toContain('CRM.TASKS.FORM.APPOINTMENT');
    expect(
      wrapper
        .findAllComponents({ name: 'SchedulingDateTimeField' })
        .map(field => field.props('label'))
    ).toEqual(['CRM.TASKS.FORM.DUE_AT']);
    expect(
      wrapper.findComponent({ name: 'CrmCustomFieldsSection' }).exists()
    ).toBe(true);
    expect(
      wrapper
        .findAllComponents({ name: 'Button' })
        .some(button => button.props('label') === 'CRM.TASKS.FORM.START_AT')
    ).toBe(false);
  });

  it.each([{ customAttributes: { source: 'phone' } }])(
    'auto-expands secondary fields with a value %o',
    async values => {
      const state = { ...form };
      const wrapper = shallowMount(CrmTaskFormFields, {
        props: {
          form: { ...state, ...values },
          updateFormActivityType: vi.fn(),
          updateAllDay: vi.fn(),
        },
        global: { mocks: { $t: key => key } },
      });
      expect(wrapper.find('[data-testid="crm-task-secondary"]').exists()).toBe(
        true
      );
    }
  );

  it('auto-expands when an edited task loads a secondary value later', async () => {
    const wrapper = shallowMount(CrmTaskFormFields, {
      props: {
        form: { ...form },
        updateFormActivityType: vi.fn(),
        updateAllDay: vi.fn(),
      },
      global: { mocks: { $t: key => key } },
    });
    await wrapper.setProps({
      form: { ...form, customAttributes: { source: 'phone' } },
    });
    expect(wrapper.find('[data-testid="crm-task-secondary"]').exists()).toBe(
      true
    );
  });
});

describe('due and start in the properties column', () => {
  const mountFields = (values = {}) =>
    shallowMount(CrmTaskFormFields, {
      props: {
        form: { ...form, ...values },
        updateFormActivityType: vi.fn(),
        updateAllDay: vi.fn(),
      },
      global: { mocks: { $t: key => key } },
    });
  const properties = wrapper =>
    wrapper.get('[data-testid="crm-task-properties"]');
  const dateLabels = wrapper =>
    properties(wrapper)
      .findAllComponents({ name: 'SchedulingDateTimeField' })
      .map(field => field.props('label'));
  const startAdd = wrapper =>
    properties(wrapper).find('[data-testid="crm-task-start-add"]');

  it('shows only the due date and a compact start action by default', () => {
    const wrapper = mountFields();
    expect(dateLabels(wrapper)).toEqual(['CRM.TASKS.FORM.DUE_AT']);
    expect(wrapper.find('[data-testid="crm-task-start"]').exists()).toBe(false);
    expect(startAdd(wrapper).attributes()).toMatchObject({
      type: 'button',
      size: 'xs',
      variant: 'ghost',
      color: 'slate',
      icon: 'i-lucide-plus',
      label: 'CRM.TASKS.FORM.ADD_START_AT',
      'aria-label': 'CRM.TASKS.FORM.ADD_START_AT_ARIA',
    });
    expect(wrapper.get('[data-testid="crm-task-main"]').text()).not.toContain(
      'CRM.TASKS.FORM.START_AT'
    );
  });

  it('opens the start field next to the due date on request', async () => {
    const wrapper = mountFields();
    await startAdd(wrapper).trigger('click');
    expect(dateLabels(wrapper)).toEqual([
      'CRM.TASKS.FORM.DUE_AT',
      'CRM.TASKS.FORM.START_AT',
    ]);
    const start = properties(wrapper)
      .get('[data-testid="crm-task-start"]')
      .findComponent({ name: 'SchedulingDateTimeField' });
    expect(start.props('type')).toBe('datetime');
    expect(startAdd(wrapper).exists()).toBe(false);
    await start.vm.$emit('update:modelValue', '2026-12-01T09:00');
    expect(wrapper.emitted('update:field').at(-1)).toEqual([
      'startAt',
      '2026-12-01T09:00',
    ]);
    expect(wrapper.find('[data-testid="crm-task-secondary"]').exists()).toBe(
      false
    );
  });

  it('shows a saved start at once and clears it with the remove action', async () => {
    const wrapper = mountFields({ startAt: '2026-11-30T10:00' });
    expect(dateLabels(wrapper)).toContain('CRM.TASKS.FORM.START_AT');
    expect(wrapper.find('[data-testid="crm-task-secondary"]').exists()).toBe(
      false
    );
    const remove = wrapper.get('[data-testid="crm-task-start-remove"]');
    expect(remove.attributes()).toMatchObject({
      type: 'button',
      icon: 'i-lucide-x',
      'aria-label': 'CRM.TASKS.FORM.REMOVE_START_AT',
    });
    await remove.trigger('click');
    expect(wrapper.emitted('update:field').at(-1)).toEqual(['startAt', '']);
    await wrapper.setProps({ form: { ...form, startAt: '' } });
    expect(wrapper.find('[data-testid="crm-task-start"]').exists()).toBe(false);
    expect(startAdd(wrapper).exists()).toBe(true);
  });

  it('has no start time for all-day tasks', async () => {
    const wrapper = mountFields();
    await startAdd(wrapper).trigger('click');
    await wrapper.setProps({ form: { ...form, allDay: true } });
    expect(dateLabels(wrapper)).toEqual(['CRM.TASKS.FORM.DUE_AT']);
    expect(startAdd(wrapper).exists()).toBe(false);
    await wrapper.setProps({ form: { ...form, allDay: false } });
    expect(wrapper.find('[data-testid="crm-task-start"]').exists()).toBe(false);
    expect(startAdd(wrapper).exists()).toBe(true);
  });

  it('keeps the start field for meetings without collapsing it', () => {
    const wrapper = mountFields({ activityType: 'meeting' });
    expect(dateLabels(wrapper)).toContain('CRM.TASKS.FORM.START_AT');
    expect(wrapper.find('[data-testid="crm-task-start-remove"]').exists()).toBe(
      false
    );
    expect(wrapper.find('[data-testid="crm-task-secondary"]').exists()).toBe(
      false
    );
  });

  it('uses the inline-managed task type field', () => {
    const options = [{ value: 'task', label: 'Task' }];
    const updateFormActivityType = vi.fn();
    const wrapper = shallowMount(CrmTaskFormFields, {
      props: {
        form: { ...form },
        activityTypeOptions: options,
        updateFormActivityType,
        updateAllDay: vi.fn(),
      },
      global: { mocks: { $t: key => key } },
    });
    const type = wrapper.findComponent({ name: 'CrmTaskTypeSelectField' });
    expect(type.props()).toMatchObject({
      label: 'CRM.TASKS.FORM.ACTIVITY_TYPE',
      modelValue: 'task',
      options,
    });
    type.vm.$emit('update:modelValue', 'call');
    expect(updateFormActivityType).toHaveBeenCalledWith('call');
  });
});

describe('task form polish', () => {
  const mountFields = (values = {}, extraProps = {}) =>
    shallowMount(CrmTaskFormFields, {
      props: {
        form: { ...form, ...values },
        updateFormActivityType: vi.fn(),
        updateAllDay: vi.fn(),
        ...extraProps,
      },
      global: { mocks: { $t: key => key } },
    });
  const secondary = wrapper =>
    wrapper.find('[data-testid="crm-task-secondary"]').exists();

  it('keeps the meeting start field visible', () => {
    const wrapper = mountFields({ activityType: 'meeting' });
    expect(secondary(wrapper)).toBe(false);
    expect(
      wrapper
        .findAllComponents({ name: 'SchedulingDateTimeField' })
        .map(field => field.props('label'))
    ).toContain('CRM.TASKS.FORM.START_AT');
  });

  it('keeps secondary fields collapsed for untouched custom defaults', async () => {
    const definitions = [
      { key: 'vip', defaultValue: false },
      { key: 'score', defaultValue: 0 },
    ];
    const wrapper = mountFields(
      { customAttributes: { vip: false, score: 0 } },
      { applicableTaskFieldDefinitions: definitions }
    );
    expect(secondary(wrapper)).toBe(false);
    await wrapper.setProps({
      form: { ...form, customAttributes: { vip: true, score: 0 } },
    });
    expect(secondary(wrapper)).toBe(true);
  });

  it('keeps an ordinary sales task with a linked deal collapsed', async () => {
    const wrapper = mountFields({ contextKind: 'sales', dealId: 39 });
    const toggle = wrapper.get('[data-testid="crm-task-more-details"]');
    expect(toggle.attributes('aria-expanded')).toBe('false');
    expect(secondary(wrapper)).toBe(false);
    await toggle.trigger('click');
    expect(secondary(wrapper)).toBe(true);
    await toggle.trigger('click');
    expect(secondary(wrapper)).toBe(false);
  });

  it('renders the title with the large heading token', () => {
    const title = mountFields().findComponent({ name: 'Input' });
    expect(title.props('variant')).toBe('flat');
    expect(title.props('customInputClass')).toBe('text-heading-1');
  });

  it('labels the title with an external screen-reader label', () => {
    const wrapper = mountFields();
    const title = wrapper.findComponent({ name: 'Input' });
    const id = title.props('id');
    expect(id).toMatch(/^crm-task-title-/);
    expect(title.attributes('aria-label')).toBeUndefined();
    const label = wrapper.get(`label[for="${id}"]`);
    expect(label.classes()).toContain('sr-only');
    expect(label.text()).toBe('CRM.TASKS.FORM.TITLE');
  });

  it('matches the modal header padding in both columns', () => {
    const wrapper = mountFields();
    ['crm-task-main', 'crm-task-properties'].forEach(testId => {
      const classes = wrapper.get(`[data-testid="${testId}"]`).classes();
      expect(classes).toContain('p-4');
      expect(classes).not.toContain('p-5');
    });
  });
});

describe('real task form translations', () => {
  it.each([en, ru, kk])(
    'resolves footer and preset keys in each shipped locale',
    messages => {
      [
        'PLUS_THREE_DAYS',
        'MORE_ACTIONS',
        'CLOSE',
        'MORE_DETAILS',
        'TITLE_PLACEHOLDER',
        'DESCRIPTION_PLACEHOLDER',
        'ADD_START_AT',
        'ADD_START_AT_ARIA',
        'REMOVE_START_AT',
      ].forEach(key => {
        expect(messages.CRM.TASKS.FORM[key]).toEqual(expect.any(String));
        expect(messages.CRM.TASKS.FORM[key]).not.toContain('CRM.');
        expect(JSON.stringify(messages.CRM.DEALS)).not.toContain(`"${key}":`);
      });
    }
  );
  it('keeps Today out of overdue even in the final minute', async () => {
    vi.useFakeTimers();
    try {
      vi.setSystemTime(new Date(2026, 10, 29, 23, 59, 50));
      const state = { ...form };
      const wrapper = shallowMount(CrmTaskFormFields, {
        props: {
          form: state,
          updateFormActivityType: vi.fn(),
          updateAllDay: enabled => {
            state.allDay = enabled;
          },
        },
        global: { mocks: { $t: key => key } },
      });
      await wrapper
        .findAllComponents({ name: 'Button' })
        .find(
          button =>
            button.props('label') === 'CRM.TASKS.BOARD.TIME_BUCKETS.TODAY'
        )
        .vm.$emit('click');
      const dueOn = wrapper.emitted('update:field').at(-1)[1];
      const bucket = taskTimeBucket({ allDay: state.allDay, dueOn });
      const alreadyOverdue = bucket === 'overdue';
      expect(alreadyOverdue).toBe(false);
      expect(bucket).toBe('today');
      wrapper.unmount();
    } finally {
      vi.useRealTimers();
    }
  });
});

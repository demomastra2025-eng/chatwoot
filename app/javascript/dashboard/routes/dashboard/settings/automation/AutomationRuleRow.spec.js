import { mount } from '@vue/test-utils';
import { describe, expect, it, vi } from 'vitest';

import AutomationRuleRow from './AutomationRuleRow.vue';

vi.mock('vue-i18n', () => ({
  useI18n: () => ({ t: key => key }),
}));

const mountRow = automation =>
  mount(AutomationRuleRow, {
    props: { automation, loading: false },
    global: {
      mocks: { $t: key => key },
      directives: { tooltip: () => {} },
      stubs: {
        BaseTableRow: { template: '<tr><slot /></tr>' },
        BaseTableCell: { template: '<td><slot /></td>' },
        ToggleSwitch: {
          props: ['modelValue'],
          emits: ['update:modelValue'],
          template:
            '<button data-test="toggle-switch" @click="$emit(\'update:modelValue\', !modelValue)" />',
        },
        Button: {
          props: ['icon', 'label'],
          emits: ['click'],
          template:
            '<button :data-icon="icon" @click="$emit(\'click\')">{{ label }}</button>',
        },
      },
    },
  });

describe('AutomationRuleRow.vue', () => {
  it('renders toggle and edit/clone/delete actions for calendar_managed rules without calendar redirect link', async () => {
    const automation = {
      id: 42,
      name: 'Appointment Reminder',
      description: 'Notify before appointment',
      active: true,
      calendar_managed: true,
      created_on: 1700000000,
    };

    const wrapper = mountRow(automation);

    expect(wrapper.find('[data-test="toggle-switch"]').exists()).toBe(true);
    expect(wrapper.find('button[data-icon="i-woot-edit-pen"]').exists()).toBe(
      true
    );
    expect(wrapper.find('button[data-icon="i-woot-clone"]').exists()).toBe(
      true
    );
    expect(wrapper.find('button[data-icon="i-woot-bin"]').exists()).toBe(true);
    expect(wrapper.text()).not.toContain('CALENDAR_MANAGED');

    await wrapper.get('[data-test="toggle-switch"]').trigger('click');
    await wrapper.get('button[data-icon="i-woot-edit-pen"]').trigger('click');
    await wrapper.get('button[data-icon="i-woot-clone"]').trigger('click');
    await wrapper.get('button[data-icon="i-woot-bin"]').trigger('click');

    expect(wrapper.emitted('toggle')).toEqual([
      [{ id: 42, name: 'Appointment Reminder', status: true }],
    ]);
    expect(wrapper.emitted('edit')).toEqual([[automation]]);
    expect(wrapper.emitted('clone')).toEqual([[automation]]);
    expect(wrapper.emitted('delete')).toEqual([[automation]]);
  });
});

import { mount } from '@vue/test-utils';
import { describe, expect, it, vi } from 'vitest';

import SchedulingResourceFilter from './SchedulingResourceFilter.vue';

vi.mock('vue-i18n', () => ({
  useI18n: () => ({ t: key => key }),
}));

const global = {
  stubs: {
    Avatar: {
      template: '<div />',
    },
    Button: {
      emits: ['click'],
      template: '<button @click="$emit(\'click\')"><slot /></button>',
    },
    Checkbox: {
      template: '<div data-testid="resource-checkbox" />',
    },
    Input: {
      inheritAttrs: false,
      template: '<input />',
    },
    OnClickOutside: {
      template: '<div><slot /></div>',
    },
    Teleport: true,
  },
};

describe('SchedulingResourceFilter', () => {
  it('keeps the checkbox fixed when a specialist name is long', async () => {
    const wrapper = mount(SchedulingResourceFilter, {
      global,
      props: {
        modelValue: [1],
        resources: [
          {
            id: 1,
            name: 'QA-MEDELEMENT-1786587187 Specialist',
            specialty: 'Cardiology QA',
          },
        ],
      },
    });

    await wrapper.get('button').trigger('click');

    expect(
      wrapper.get('[data-testid="resource-checkbox"]').classes()
    ).toContain('shrink-0');
  });

  it('supports mobile emptyMeansAll mode with All specialists default, 1-click toggle, and specialist create/edit actions', async () => {
    const resources = [
      { id: 1, name: 'Dr. Alina', specialty: 'Therapist', color: '#2563EB' },
      { id: 2, name: 'Dr. Timur', specialty: 'Dentist', color: '#10B981' },
    ];
    const wrapper = mount(SchedulingResourceFilter, {
      global,
      props: {
        modelValue: [],
        resources,
        emptyMeansAll: true,
        canManage: true,
      },
    });

    expect(wrapper.get('button').text()).toContain(
      'SCHEDULING.SIDEBAR.ALL_SPECIALISTS'
    );

    await wrapper.get('button').trigger('click');
    await wrapper
      .get('[data-testid="mobile-add-specialist-button"]')
      .trigger('click');
    expect(wrapper.emitted('createSpecialist')).toEqual([[]]);

    await wrapper.get('button').trigger('click');
    await wrapper
      .findAll('[data-testid="mobile-edit-specialist-button"]')[0]
      .trigger('click');
    expect(wrapper.emitted('editSpecialist')).toEqual([[resources[0]]]);
    expect(wrapper.emitted('update:modelValue')).toBeUndefined();
  });

  it('supports mobile singleSelect mode without All specialists, colored dots, or archived counter', async () => {
    const resources = [
      { id: 1, name: 'Dr. Alina', specialty: 'Therapist', color: '#2563EB' },
      { id: 2, name: 'Dr. Timur', specialty: 'Dentist', color: '#10B981' },
    ];
    const archivedResources = [
      { id: 9, name: 'Dr. Archived', active: false, color: '#64748B' },
    ];
    const wrapper = mount(SchedulingResourceFilter, {
      global,
      props: {
        modelValue: [1],
        resources,
        archivedResources,
        singleSelect: true,
        canManage: true,
      },
    });

    expect(wrapper.get('button').text()).toContain('Dr. Alina');
    expect(wrapper.findAll('.rounded-full')).toHaveLength(0);

    await wrapper.get('button').trigger('click');
    expect(
      wrapper.find('[data-testid="mobile-all-specialists-item"]').exists()
    ).toBe(false);
    expect(wrapper.findAll('.rounded-full')).toHaveLength(0);
    expect(wrapper.text()).toContain('SCHEDULING.SIDEBAR.ARCHIVED_TITLE');
    expect(wrapper.text()).not.toContain('1');
    expect(wrapper.text()).toContain('Dr. Alina');
    expect(wrapper.text()).toContain('Dr. Timur');
    expect(wrapper.text()).not.toContain('Therapist');
    expect(wrapper.text()).not.toContain('Dentist');

    // Clicking already-selected specialist keeps selection instead of clearing to []
    const specialistButtons = wrapper
      .findAll('button')
      .filter(btn => btn.text().includes('Dr. Alina'));
    await specialistButtons[specialistButtons.length - 1].trigger('click');
    expect(wrapper.emitted('update:modelValue')).toBeUndefined();

    // Clicking second specialist switches to [2]
    await wrapper.get('button').trigger('click');
    const secondButton = wrapper
      .findAll('button')
      .find(btn => btn.text().includes('Dr. Timur'));
    await secondButton.trigger('click');
    expect(wrapper.emitted('update:modelValue')).toEqual([[[2]]]);
  });
});

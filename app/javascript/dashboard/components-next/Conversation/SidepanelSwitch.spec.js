import { describe, expect, it, vi } from 'vitest';
import { ref } from 'vue';
import { shallowMount } from '@vue/test-utils';
import SidepanelSwitch from './SidepanelSwitch.vue';

vi.mock('dashboard/composables/useConversationSidepanelAvailability', () => ({
  useConversationSidepanelAvailability: () => ({
    activePanel: ref('tasks'),
    closePanel: vi.fn(),
    dealsAvailable: ref(true),
    tasksAvailable: ref(true),
    appointmentsAvailable: ref(true),
    openPanel: vi.fn(),
  }),
}));
vi.mock('dashboard/composables/useKeyboardEvents', () => ({
  useKeyboardEvents: vi.fn(),
}));
const mountRail = (props = {}) =>
  shallowMount(SidepanelSwitch, {
    props,
    global: {
      mocks: { $t: key => key },
      stubs: { ButtonGroup: { template: '<div><slot /></div>' } },
    },
  });
const icons = wrapper =>
  wrapper
    .findAllComponents({ name: 'Button' })
    .map(button => button.props('icon'));

describe('SidepanelSwitch', () => {
  it('shows only the contact, deals, tasks and appointments actions', () => {
    const wrapper = mountRail();
    expect(icons(wrapper)).toEqual([
      'i-ph-user-bold',
      'i-lucide-briefcase-business',
      'i-lucide-list-checks',
      'i-lucide-calendar-clock',
    ]);
  });

  it('hides the contact action when hideContact is true on the full Contact Card', () => {
    const wrapper = mountRail({ hideContact: true });
    expect(icons(wrapper)).toEqual([
      'i-lucide-briefcase-business',
      'i-lucide-list-checks',
      'i-lucide-calendar-clock',
    ]);
  });
});

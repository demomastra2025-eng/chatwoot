import { mount } from '@vue/test-utils';
import { describe, expect, it, vi } from 'vitest';

import SchedulingSpecialistsSidebar from './SchedulingSpecialistsSidebar.vue';

vi.mock('vue-i18n', () => ({
  useI18n: () => ({
    t: (key, params) => (params ? `${key}:${JSON.stringify(params)}` : key),
  }),
}));

const makeSpecialists = count =>
  Array.from({ length: count }, (_, index) => ({
    id: index + 1,
    active: true,
    name: `Doctor ${index + 1}`,
    specialty: index % 2 === 0 ? 'Cardiology' : 'Dermatology',
    color: '#2563EB',
    customAttributes: {},
  }));

describe('SchedulingSpecialistsSidebar', () => {
  it('renders header and clean active specialist names with NO All specialists row and NO colored dots', () => {
    const activeResources = [
      {
        id: 1,
        active: true,
        name: 'Dr. Alina',
        specialty: 'Therapist',
        color: '#2563EB',
      },
      {
        id: 2,
        active: true,
        name: 'Dr. Timur',
        specialty: 'Dentist',
        color: '#10B981',
      },
    ];

    const wrapper = mount(SchedulingSpecialistsSidebar, {
      props: {
        activeResources,
        selectedResourceIds: [1],
        canManage: true,
      },
    });

    expect(wrapper.find('h2').text()).toBe('SIDEBAR.SCHEDULING');
    expect(wrapper.find('[data-testid="add-specialist-button"]').exists()).toBe(
      true
    );
    expect(wrapper.find('[data-testid="all-specialists-item"]').exists()).toBe(
      false
    );
    expect(wrapper.text()).not.toContain('SCHEDULING.SIDEBAR.ALL_SPECIALISTS');

    const rows = wrapper.findAll('[data-testid="specialist-row"]');
    expect(rows).toHaveLength(2);
    expect(rows[0].text()).toContain('Dr. Alina');
    expect(rows[1].text()).toContain('Dr. Timur');
    expect(wrapper.find('[data-testid="specialist-color-dot"]').exists()).toBe(
      false
    );
    expect(wrapper.findAll('.rounded-full')).toHaveLength(0);
  });

  it('emits toggle-specialist on specialist click without All specialists item', async () => {
    const activeResources = makeSpecialists(2);
    const wrapper = mount(SchedulingSpecialistsSidebar, {
      props: {
        activeResources,
        selectedResourceIds: [1],
        canManage: true,
      },
    });

    const filterButtons = wrapper.findAll(
      '[data-testid="specialist-filter-button"]'
    );
    expect(filterButtons[0].attributes('aria-pressed')).toBe('true');
    expect(filterButtons[1].attributes('aria-pressed')).toBe('false');
    expect(wrapper.find('[data-testid="all-specialists-item"]').exists()).toBe(
      false
    );

    await filterButtons[1].trigger('click');
    await filterButtons[0].trigger('click');

    expect(wrapper.emitted('toggleSpecialist')).toEqual([[2], [1]]);
  });

  it('emits create-specialist from + button and edit-specialist without toggling filter', async () => {
    const activeResources = makeSpecialists(2);
    const wrapper = mount(SchedulingSpecialistsSidebar, {
      props: {
        activeResources,
        selectedResourceIds: [],
        canManage: true,
      },
    });

    await wrapper.get('[data-testid="add-specialist-button"]').trigger('click');
    expect(wrapper.emitted('createSpecialist')).toEqual([[]]);

    const editButtons = wrapper.findAll(
      '[data-testid="edit-specialist-button"]'
    );
    expect(editButtons).toHaveLength(2);
    expect(editButtons[0].classes()).toContain('group-hover:opacity-100');
    expect(editButtons[0].classes()).toContain(
      'group-focus-within:opacity-100'
    );

    await editButtons[0].trigger('click');
    expect(wrapper.emitted('editSpecialist')).toEqual([[activeResources[0]]]);
    expect(wrapper.emitted('toggleSpecialist')).toBeUndefined();
  });

  it('hides admin create and edit controls when canManage is false', () => {
    const wrapper = mount(SchedulingSpecialistsSidebar, {
      props: {
        activeResources: makeSpecialists(2),
        archivedResources: [{ id: 9, active: false, name: 'Dr. Old' }],
        canManage: false,
      },
    });

    expect(wrapper.find('[data-testid="add-specialist-button"]').exists()).toBe(
      false
    );
    expect(
      wrapper.find('[data-testid="edit-specialist-button"]').exists()
    ).toBe(false);
  });

  it('shows search input ONLY when total specialists count > 8 and filters by name and specialty', async () => {
    const eightWrapper = mount(SchedulingSpecialistsSidebar, {
      props: {
        activeResources: makeSpecialists(8),
      },
    });
    expect(
      eightWrapper.find('[data-testid="specialists-search-input"]').exists()
    ).toBe(false);

    const nineSpecialists = makeSpecialists(9);
    nineSpecialists[3].name = 'Dr. Marat';
    nineSpecialists[3].specialty = 'Neurology';

    const nineWrapper = mount(SchedulingSpecialistsSidebar, {
      props: {
        activeResources: nineSpecialists,
      },
    });
    const searchInput = nineWrapper.get(
      '[data-testid="specialists-search-input"]'
    );
    expect(searchInput.exists()).toBe(true);

    await searchInput.setValue('neuro');
    expect(nineWrapper.findAll('[data-testid="specialist-row"]')).toHaveLength(
      1
    );
    expect(nineWrapper.get('[data-testid="specialist-row"]').text()).toContain(
      'Dr. Marat'
    );

    await searchInput.setValue('not-existing-specialist');
    expect(nineWrapper.findAll('[data-testid="specialist-row"]')).toHaveLength(
      0
    );
    expect(
      nineWrapper.find('[data-testid="specialists-no-matches"]').exists()
    ).toBe(true);

    await nineWrapper
      .get('[data-testid="specialists-search-clear"]')
      .trigger('click');
    expect(nineWrapper.findAll('[data-testid="specialist-row"]')).toHaveLength(
      9
    );
  });

  it('renders archived collapsible section only when archived specialists exist, collapsed by default, with edit and restore actions', async () => {
    const noArchived = mount(SchedulingSpecialistsSidebar, {
      props: {
        activeResources: makeSpecialists(2),
        archivedResources: [],
        canManage: true,
      },
    });
    expect(
      noArchived.find('[data-testid="archived-specialists-section"]').exists()
    ).toBe(false);

    const archivedResources = [
      {
        id: 10,
        active: false,
        name: 'Dr. Local Archived',
        customAttributes: {},
      },
      {
        id: 11,
        active: false,
        name: 'Dr. MedElement Archived',
        customAttributes: { medelement_specialist_code: 'ME-11' },
      },
    ];

    const wrapper = mount(SchedulingSpecialistsSidebar, {
      props: {
        activeResources: makeSpecialists(2),
        archivedResources,
        canManage: true,
      },
    });

    const toggle = wrapper.get('[data-testid="archived-specialists-toggle"]');
    expect(toggle.attributes('aria-expanded')).toBe('false');
    expect(
      wrapper.find('[data-testid="archived-specialists-count"]').exists()
    ).toBe(false);
    expect(toggle.text()).toBe('SCHEDULING.SIDEBAR.ARCHIVED_TITLE');
    expect(
      wrapper.find('[data-testid="archived-specialists-list"]').exists()
    ).toBe(false);

    await toggle.trigger('click');
    expect(toggle.attributes('aria-expanded')).toBe('true');

    const archivedRows = wrapper.findAll(
      '[data-testid="archived-specialist-row"]'
    );
    expect(archivedRows).toHaveLength(2);
    expect(wrapper.findAll('.rounded-full')).toHaveLength(0);

    // Local archived specialist has both restore and edit buttons
    await archivedRows[0]
      .get('[data-testid="restore-specialist-button"]')
      .trigger('click');
    expect(wrapper.emitted('restoreSpecialist')).toEqual([
      [archivedResources[0]],
    ]);

    await archivedRows[0]
      .get('[data-testid="edit-archived-specialist-button"]')
      .trigger('click');
    expect(wrapper.emitted('editSpecialist')).toEqual([[archivedResources[0]]]);

    // Imported MedElement archived specialist hides restore button but keeps edit
    expect(
      archivedRows[1].find('[data-testid="restore-specialist-button"]').exists()
    ).toBe(false);
    expect(
      archivedRows[1]
        .find('[data-testid="edit-archived-specialist-button"]')
        .exists()
    ).toBe(true);
  });

  it('resets the search query automatically when count drops to 8 or fewer and hides search input', async () => {
    const activeResources = makeSpecialists(8);
    const archivedResources = [
      {
        id: 99,
        active: false,
        name: 'Dr. Archived Target',
        customAttributes: {},
      },
    ];
    const wrapper = mount(SchedulingSpecialistsSidebar, {
      props: {
        activeResources,
        archivedResources,
        canManage: true,
      },
    });

    const searchInput = wrapper.get('[data-testid="specialists-search-input"]');
    await searchInput.setValue('Archived Target');
    expect(wrapper.findAll('[data-testid="specialist-row"]')).toHaveLength(0);
    expect(
      wrapper.findAll('[data-testid="archived-specialist-row"]')
    ).toHaveLength(1);

    // Deleting the archived specialist drops total count from 9 to 8 -> search input hides
    await wrapper.setProps({ archivedResources: [] });
    expect(
      wrapper.find('[data-testid="specialists-search-input"]').exists()
    ).toBe(false);
    expect(wrapper.findAll('[data-testid="specialist-row"]')).toHaveLength(8);
    expect(
      wrapper.find('[data-testid="specialists-no-matches"]').exists()
    ).toBe(false);
  });

  it('respects explicit collapse and re-expand of archived section while search matches archived specialists', async () => {
    const activeResources = makeSpecialists(8);
    const archivedResources = [
      {
        id: 99,
        active: false,
        name: 'Dr. Archived Match',
        customAttributes: {},
      },
    ];
    const wrapper = mount(SchedulingSpecialistsSidebar, {
      props: {
        activeResources,
        archivedResources,
        canManage: true,
      },
    });

    await wrapper
      .get('[data-testid="specialists-search-input"]')
      .setValue('Archived Match');

    const toggle = wrapper.get('[data-testid="archived-specialists-toggle"]');
    expect(toggle.attributes('aria-expanded')).toBe('true');
    expect(
      wrapper.find('[data-testid="archived-specialists-list"]').exists()
    ).toBe(true);

    // Explicit user collapse works even though search matches an archived specialist
    await toggle.trigger('click');
    expect(toggle.attributes('aria-expanded')).toBe('false');
    expect(
      wrapper.find('[data-testid="archived-specialists-list"]').exists()
    ).toBe(false);

    // Explicit re-expand works as well
    await toggle.trigger('click');
    expect(toggle.attributes('aria-expanded')).toBe('true');
    expect(
      wrapper.find('[data-testid="archived-specialists-list"]').exists()
    ).toBe(true);
  });

  it('renders loading skeleton and empty state gracefully', () => {
    const loadingWrapper = mount(SchedulingSpecialistsSidebar, {
      props: {
        activeResources: [],
        archivedResources: [],
        isLoading: true,
      },
    });
    expect(
      loadingWrapper.find('[data-testid="specialists-loading"]').exists()
    ).toBe(true);

    const emptyWrapper = mount(SchedulingSpecialistsSidebar, {
      props: {
        activeResources: [],
        archivedResources: [],
        isLoading: false,
        canManage: true,
      },
    });
    expect(
      emptyWrapper.find('[data-testid="specialists-empty"]').exists()
    ).toBe(true);
  });
});

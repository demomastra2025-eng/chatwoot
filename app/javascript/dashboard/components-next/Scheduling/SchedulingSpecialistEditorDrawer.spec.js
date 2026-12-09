import { flushPromises, mount } from '@vue/test-utils';
import { reactive } from 'vue';
import { createI18n } from 'vue-i18n';
import { beforeEach, describe, expect, it, vi } from 'vitest';

import ruMessages from 'dashboard/i18n/locale/ru';
import TabBar from 'dashboard/components-next/tabbar/TabBar.vue';
import SchedulingSpecialistEditorDrawer from './SchedulingSpecialistEditorDrawer.vue';

const mocks = vi.hoisted(() => ({
  alert: vi.fn(),
  routerPush: vi.fn(),
  references: null,
}));

vi.mock('vue-router', () => ({
  useRoute: () => ({ params: { accountId: '12' } }),
  useRouter: () => ({ push: mocks.routerPush }),
}));

vi.mock('dashboard/composables', () => ({
  useAlert: mocks.alert,
}));

vi.mock('dashboard/stores/scheduling/references', () => ({
  useSchedulingReferencesStore: () => mocks.references,
}));

const stubs = {
  SchedulingDrawer: {
    props: ['modelValue', 'title'],
    template:
      '<div v-if="modelValue" data-testid="drawer"><h3>{{ title }}</h3><slot /><div data-testid="footer"><slot name="footer" /></div></div>',
  },
  Avatar: {
    props: ['name', 'src'],
    template: '<div data-testid="avatar-stub">{{ name }}</div>',
  },
  Button: {
    props: ['label', 'disabled'],
    emits: ['click'],
    template:
      '<button :disabled="disabled" @click="$emit(\'click\')">{{ label }}</button>',
  },
  Input: {
    props: ['modelValue', 'label'],
    emits: ['update:modelValue'],
    template:
      '<input :value="modelValue" :aria-label="label" @input="$emit(\'update:modelValue\', $event.target.value)" />',
  },
  TextArea: {
    props: ['modelValue', 'label'],
    emits: ['update:modelValue'],
    template:
      '<textarea :value="modelValue" @input="$emit(\'update:modelValue\', $event.target.value)" />',
  },
  Switch: {
    props: ['modelValue'],
    emits: ['update:modelValue'],
    template:
      '<input type="checkbox" :checked="modelValue" @change="$emit(\'update:modelValue\', $event.target.checked)" />',
  },
  Dialog: {
    emits: ['confirm'],
    methods: { open() {}, close() {} },
    template: '<div data-testid="delete-dialog" />',
  },
  SchedulingColorPicker: true,
  SchedulingDateTimeField: {
    props: ['modelValue', 'type', 'label'],
    emits: ['update:modelValue'],
    template:
      '<input :value="modelValue" :data-field-type="type" :aria-label="label" @input="$emit(\'update:modelValue\', $event.target.value)" />',
  },
  SchedulingDurationInput: true,
  SchedulingFormFieldGroup: { template: '<div><slot /></div>' },
  ProviderScheduleCard: true,
  ResourceServiceStatsList: true,
};

const createTestI18n = () =>
  createI18n({
    legacy: false,
    locale: 'ru',
    messages: { ru: ruMessages },
  });

describe('SchedulingSpecialistEditorDrawer', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mocks.references = reactive({
      resources: [
        {
          id: 5,
          active: true,
          name: 'Dr. Alina',
          specialty: 'Cardiology',
          color: '#2563EB',
          slotDurationMin: 30,
          inheritWorkingHoursFromAccount: false,
          customAttributes: {},
        },
      ],
      services: [
        {
          id: 1,
          active: true,
          name: 'Consultation',
          durationMin: 30,
          defaultPrice: 10000,
        },
      ],
      workdayOverrides: [
        {
          id: 101,
          resourceId: 5,
          date: '2026-12-20',
          startMinute: 600,
          endMinute: 900,
          breakTitle: 'Сокращённый день',
        },
      ],
      timeOffs: [
        {
          id: 202,
          resourceId: 5,
          kind: 'vacation',
          title: 'Отпуск',
          startsAt: '2026-12-10T00:00:00+05:00',
          endsAt: '2026-12-15T23:59:00+05:00',
        },
      ],
      ui: { isSaving: false },
      saveResource: vi.fn(payload => Promise.resolve({ id: 99, ...payload })),
      deleteResource: vi.fn(() => Promise.resolve(true)),
      loadExceptions: vi.fn(() => Promise.resolve()),
      loadWorkRules: vi.fn(() => Promise.resolve([])),
      loadBreakRules: vi.fn(() => Promise.resolve([])),
      saveWorkdayOverride: vi.fn(payload =>
        Promise.resolve({ id: 301, ...payload })
      ),
      deleteWorkdayOverride: vi.fn(() => Promise.resolve(true)),
      saveTimeOff: vi.fn(payload => Promise.resolve({ id: 401, ...payload })),
      deleteTimeOff: vi.fn(() => Promise.resolve(true)),
    });
  });

  it('creates a new specialist in create mode without linked user field and emits saved', async () => {
    const wrapper = mount(SchedulingSpecialistEditorDrawer, {
      props: { modelValue: true, resource: null },
      global: { plugins: [createTestI18n()], stubs },
    });
    await flushPromises();

    expect(
      wrapper.find('[data-testid="specialist-editor-tabs"]').exists()
    ).toBe(false);
    expect(wrapper.text()).not.toContain(
      ruMessages.SCHEDULING.RESOURCES.LINKED_USER
    );
    expect(wrapper.find('[data-testid="specialist-avatar-row"]').exists()).toBe(
      true
    );

    await wrapper
      .get('[data-testid="specialist-name-input"]')
      .setValue('Dr. New');
    await wrapper
      .get('[data-testid="save-specialist-button"]')
      .trigger('click');
    await flushPromises();

    expect(mocks.references.saveResource).toHaveBeenCalledWith(
      expect.objectContaining({
        name: 'Dr. New',
        active: true,
      })
    );
    expect(wrapper.emitted('saved')).toHaveLength(1);
    expect(wrapper.emitted('update:modelValue')).toEqual([[false]]);
  });

  it('renders ONLY 2 top-level tabs (Основное, График) by default and unified 2-block schedule without nested tabs', async () => {
    const specialist = mocks.references.resources[0];
    const wrapper = mount(SchedulingSpecialistEditorDrawer, {
      props: { modelValue: true, resource: specialist },
      global: { plugins: [createTestI18n()], stubs },
    });
    await flushPromises();

    const mainTabBar = wrapper
      .get('[data-testid="specialist-editor-tabs"]')
      .findComponent(TabBar);
    expect(mainTabBar.exists()).toBe(true);

    const mainTabButtons = mainTabBar.findAll('button');
    expect(mainTabButtons).toHaveLength(2);
    expect(mainTabButtons.map(button => button.text().trim())).toEqual([
      'Основное',
      'График',
    ]);
    expect(wrapper.text()).not.toContain(
      ruMessages.SCHEDULING.RESOURCES.LINKED_USER
    );

    // Switch to Schedule tab
    await mainTabButtons[1].trigger('click');
    await flushPromises();
    expect(
      wrapper.find('[data-testid="specialist-schedule-tab"]').exists()
    ).toBe(true);
    expect(mocks.references.loadWorkRules).toHaveBeenCalledWith(5);
    expect(mocks.references.loadBreakRules).toHaveBeenCalledWith(5);

    // NO nested TabBar inside Schedule tab!
    expect(
      wrapper
        .get('[data-testid="specialist-schedule-tab"]')
        .findAllComponents(TabBar)
    ).toHaveLength(0);

    // Block 1: 7 weekday rows (Mon-Sun) + inline + перерыв button
    const weekdayRows = wrapper.findAll('[data-testid="schedule-weekday-row"]');
    expect(weekdayRows).toHaveLength(7);
    const addBreakButtons = wrapper.findAll(
      '[data-testid="add-weekday-break-btn"]'
    );
    expect(addBreakButtons.length).toBeGreaterThan(0);

    await addBreakButtons[0].trigger('click');
    await flushPromises();
    expect(
      wrapper.findAll('[data-testid="schedule-weekday-break-row"]')
    ).toHaveLength(1);

    // Block 2: Unified exceptions list combines both time_offs and overrides
    const exceptionRows = wrapper.findAll(
      '[data-testid="schedule-exception-row"]'
    );
    expect(exceptionRows).toHaveLength(2);
    expect(wrapper.text()).toContain('Отпуск');
    expect(wrapper.text()).toContain('Особые часы');

    // Clicking + Добавить дату / период reveals mode switch (Выходной / Отпуск | Особые часы)
    await wrapper
      .get('[data-testid="add-schedule-exception-btn"]')
      .trigger('click');
    await flushPromises();
    expect(
      wrapper.find('[data-testid="schedule-exception-form"]').exists()
    ).toBe(true);
    expect(
      wrapper.find('[data-testid="exception-mode-time-off"]').exists()
    ).toBe(true);
    expect(
      wrapper.find('[data-testid="exception-mode-override"]').exists()
    ).toBe(true);
  });
});

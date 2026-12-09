import { flushPromises, mount } from '@vue/test-utils';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { computed } from 'vue';
import CrmEntityTasksSection from './CrmEntityTasksSection.vue';
import CrmTasksAPI from 'dashboard/api/crm/tasks';
import enContact from 'dashboard/i18n/locale/en/contact.json';
import ruContact from 'dashboard/i18n/locale/ru/contact.json';
import kkContact from 'dashboard/i18n/locale/kk/contact.json';
import enCrm from 'dashboard/i18n/locale/en/crm.json';
import ruCrm from 'dashboard/i18n/locale/ru/crm.json';
import kkCrm from 'dashboard/i18n/locale/kk/crm.json';

const mocks = vi.hoisted(() => ({
  canManageTasks: true,
  routerPush: vi.fn(),
  references: {
    taskStatuses: [{ id: 1, code: 'open', name: 'Open', active: true }],
    taskTypes: [
      {
        id: 2,
        code: 'call',
        name: 'Call',
        icon: 'i-lucide-phone',
        color: '#D97706',
        active: true,
      },
    ],
    loadTaskStatuses: vi.fn().mockResolvedValue([]),
    loadTaskTypes: vi.fn().mockResolvedValue([]),
  },
}));

vi.mock('vue-i18n', () => ({
  useI18n: () => ({ locale: { value: 'ru' }, t: key => key }),
}));
vi.mock('vue-router', () => ({
  useRoute: () => ({ params: { accountId: 12 } }),
  useRouter: () => ({ push: mocks.routerPush }),
}));
vi.mock('dashboard/composables/store', () => ({
  useMapGetter: () => computed(() => [{ id: 5, name: 'Amina' }]),
}));
vi.mock('dashboard/composables', () => ({ useAlert: vi.fn() }));
vi.mock('dashboard/composables/usePolicy', () => ({
  usePolicy: () => ({
    checkPermissions: () => mocks.canManageTasks,
  }),
}));
vi.mock('dashboard/stores/crm/references', () => ({
  useCrmReferencesStore: () => mocks.references,
}));
vi.mock('dashboard/api/crm/tasks', () => ({
  default: {
    get: vi.fn(),
    complete: vi.fn(),
  },
}));

const stubs = {
  CrmContactTaskDrawer: {
    name: 'CrmContactTaskDrawer',
    props: ['modelValue', 'contact', 'appointment', 'timezone'],
    template: '<div data-testid="drawer-stub" />',
  },
  CrmTaskCompletionDialog: {
    name: 'CrmTaskCompletionDialog',
    props: ['taskTypes', 'isLoading'],
    template: '<div />',
  },
};

describe('CrmEntityTasksSection', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mocks.canManageTasks = true;
  });

  it('loads and deduplicates tasks for a contact with configured task type color', async () => {
    CrmTasksAPI.get.mockResolvedValue({
      data: {
        payload: [
          {
            id: 101,
            title: 'Перезвонить клиенту',
            activity_type: 'call',
            task_type_id: 2,
            assignee_id: 5,
            status_id: 1,
          },
          {
            id: 101,
            title: 'Перезвонить клиенту',
            activity_type: 'call',
            task_type_id: 2,
          },
        ],
        meta: { has_more: false },
      },
    });

    const contact = { id: 42, name: 'Алия' };
    const wrapper = mount(CrmEntityTasksSection, {
      props: { contact },
      global: { stubs },
    });
    await flushPromises();

    expect(CrmTasksAPI.get).toHaveBeenCalledWith({
      contact_id: 42,
      page: 1,
      per_page: 50,
    });
    const items = wrapper.findAll('[data-testid="crm-entity-task-item"]');
    expect(items).toHaveLength(1);
    expect(items[0].text()).toContain('Перезвонить клиенту');
    const icon = items[0].find('.i-lucide-phone');
    expect(icon.exists()).toBe(true);
    expect(icon.attributes('style')).toContain('rgb(217, 119, 6)');

    await wrapper.get('[data-testid="crm-entity-tasks-add"]').trigger('click');
    const drawer = wrapper.getComponent({ name: 'CrmContactTaskDrawer' });
    expect(drawer.props('modelValue')).toBe(true);
    expect(drawer.props('contact')).toEqual(contact);
  });

  it('loads tasks for an appointment and passes appointment to the create drawer', async () => {
    CrmTasksAPI.get.mockResolvedValue({
      data: {
        payload: [
          {
            id: 202,
            title: 'Подтвердить запись',
            activity_type: 'call',
            task_type_id: 2,
          },
        ],
        meta: { has_more: false },
      },
    });

    const appointment = { id: 77, clientName: 'Тимур', contactId: 42 };
    const wrapper = mount(CrmEntityTasksSection, {
      props: { appointment, compact: true, timezone: 'Asia/Almaty' },
      global: { stubs },
    });
    await flushPromises();

    expect(CrmTasksAPI.get).toHaveBeenCalledWith({
      appointment_id: 77,
      page: 1,
      per_page: 50,
    });
    expect(
      wrapper.findAll('[data-testid="crm-entity-task-item"]')
    ).toHaveLength(1);
    await wrapper.get('[data-testid="crm-entity-tasks-add"]').trigger('click');
    const drawer = wrapper.getComponent({ name: 'CrmContactTaskDrawer' });
    expect(drawer.props('appointment')).toEqual(appointment);
    expect(drawer.props('timezone')).toBe('Asia/Almaty');
  });

  it('hides create and complete actions for read-only task viewers', async () => {
    mocks.canManageTasks = false;
    CrmTasksAPI.get.mockResolvedValue({
      data: {
        payload: [
          {
            id: 303,
            title: 'Проверить документы',
            activity_type: 'call',
            task_type_id: 2,
          },
        ],
        meta: { has_more: false },
      },
    });

    const wrapper = mount(CrmEntityTasksSection, {
      props: { contact: { id: 42, name: 'Алия' } },
      global: { stubs },
    });
    await flushPromises();

    expect(
      wrapper.findAll('[data-testid="crm-entity-task-item"]')
    ).toHaveLength(1);
    expect(wrapper.find('[data-testid="crm-entity-tasks-add"]').exists()).toBe(
      false
    );
    expect(
      wrapper.find('[data-testid="crm-entity-task-complete"]').exists()
    ).toBe(false);
    expect(
      wrapper.findComponent({ name: 'CrmContactTaskDrawer' }).exists()
    ).toBe(false);
  });

  it.each([
    [enContact, enCrm],
    [ruContact, ruCrm],
    [kkContact, kkCrm],
  ])(
    'ships localized contact tasks tab and entity form keys across locales',
    (contactLocale, crmLocale) => {
      expect(contactLocale.CONTACTS_LAYOUT.SIDEBAR.TABS.TASKS).toEqual(
        expect.any(String)
      );
      expect(contactLocale.CONTACTS_LAYOUT.SIDEBAR.TABS.TASKS).not.toContain(
        'CONTACTS_LAYOUT.'
      );
      [
        'CONTACT',
        'CONTACT_PLACEHOLDER',
        'APPOINTMENT',
        'APPOINTMENT_PLACEHOLDER',
        'DEAL_PLACEHOLDER',
        'CLEAR_SELECTION',
      ].forEach(key => {
        expect(crmLocale.CRM.TASKS.FORM[key]).toEqual(expect.any(String));
        expect(crmLocale.CRM.TASKS.FORM[key]).not.toContain('CRM.');
      });
      expect(crmLocale.CRM.TASKS.PREFILL.APPOINTMENT).toEqual(
        expect.any(String)
      );
    }
  );
});

import { beforeEach, describe, expect, it, vi } from 'vitest';
import { computed } from 'vue';
import { flushPromises, mount } from '@vue/test-utils';
import CrmContactTaskDrawer from './CrmContactTaskDrawer.vue';
import ContactsAPI from 'dashboard/api/contacts';
import CrmTasksAPI from 'dashboard/api/crm/tasks';
import CrmDealsAPI from 'dashboard/api/crm/deals';
import SchedulingAppointmentsAPI from 'dashboard/api/scheduling/appointments';
import { useAlert } from 'dashboard/composables';

const mocks = vi.hoisted(() => ({
  crmDealsEnabled: true,
  references: {
    taskStatuses: [{ id: 2, code: 'todo', default: true, active: true }],
    taskTypes: [{ id: 3, code: 'task', default: true, active: true }],
    taskFieldDefinitions: [],
    loadTaskStatuses: vi.fn().mockResolvedValue([]),
    loadTaskTypes: vi.fn().mockResolvedValue([]),
    loadFieldDefinitions: vi.fn().mockResolvedValue([]),
  },
}));
vi.mock('vue-i18n', () => ({
  useI18n: () => ({
    t: (key, params) =>
      params?.contactName ? `${key}: ${params.contactName}` : key,
  }),
}));
vi.mock('dashboard/composables/store', () => ({
  useMapGetter: name =>
    computed(() => {
      if (name === 'getCurrentUser') return { id: 7 };
      if (name === 'getCurrentAccountId') return 48;
      if (name === 'accounts/isFeatureEnabledonAccount') {
        return (_accountId, feature) =>
          feature === 'crm_deals' ? mocks.crmDealsEnabled : true;
      }
      return [{ id: 7, name: 'Agent' }];
    }),
}));
vi.mock('dashboard/stores/crm/references', () => ({
  useCrmReferencesStore: () => mocks.references,
}));
vi.mock('dashboard/api/crm/deals', () => ({
  default: { get: vi.fn().mockResolvedValue({ data: { payload: [] } }) },
}));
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
vi.mock('dashboard/api/crm/tasks', () => ({
  default: {
    create: vi.fn().mockResolvedValue({ data: { payload: { id: 5 } } }),
  },
}));
vi.mock('dashboard/composables', () => ({ useAlert: vi.fn() }));

const stubs = {
  Teleport: true,
  CrmTaskFormFields: {
    name: 'CrmTaskFormFields',
    props: [
      'form',
      'assigneeOptions',
      'taskPriorityOptions',
      'taskStatusOptions',
      'contactOptions',
      'appointmentOptions',
      'contactsLoading',
      'appointmentsLoading',
    ],
    emits: [
      'openSecondary',
      'openContacts',
      'searchContacts',
      'openAppointments',
      'searchAppointments',
      'update:field',
    ],
    template: '<div />',
  },
};

describe('contact task drawer', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mocks.crmDealsEnabled = true;
    ContactsAPI.get.mockResolvedValue({ data: { payload: [] } });
    ContactsAPI.search.mockResolvedValue({ data: { payload: [] } });
    ContactsAPI.show.mockResolvedValue({ data: { payload: null } });
    SchedulingAppointmentsAPI.get.mockResolvedValue({ data: { payload: [] } });
    SchedulingAppointmentsAPI.show.mockResolvedValue({
      data: { payload: null },
    });
    CrmDealsAPI.get.mockResolvedValue({ data: { payload: [] } });
    CrmTasksAPI.create.mockResolvedValue({ data: { payload: { id: 5 } } });
  });

  it('renders only the primary create button in the footer', async () => {
    const wrapper = mount(CrmContactTaskDrawer, {
      props: {
        modelValue: true,
        contact: { id: 42, name: 'Айгерим' },
        currentChat: { id: 1074 },
      },
      global: { stubs },
    });
    await flushPromises();

    const footer = wrapper.get('footer');
    expect(footer.findAll('button')).toHaveLength(1);
    expect(footer.get('button').text()).toBe('CRM.GENERAL.CREATE');
    expect(footer.get('button').classes()).toContain('ml-auto');
    expect(footer.text()).not.toMatch(/CANCEL|CLOSE|Отмен|Закры/i);
    expect(footer.get('button').attributes('disabled')).toBeUndefined();

    await wrapper.get('header button').trigger('click');
    expect(wrapper.emitted('update:modelValue')).toEqual([[false]]);
    wrapper.unmount();
  });

  it('still closes when the backdrop is clicked', async () => {
    const wrapper = mount(CrmContactTaskDrawer, {
      props: {
        modelValue: true,
        contact: { id: 42, name: 'Айгерим' },
        currentChat: { id: 1074 },
      },
      global: { stubs },
    });
    await flushPromises();

    wrapper.get('[role="dialog"]').element.parentElement.click();
    await flushPromises();
    expect(wrapper.emitted('update:modelValue')).toEqual([[false]]);
    wrapper.unmount();
  });

  it('prefills contact, conversation display_id and all task fields before saving', async () => {
    const wrapper = mount(CrmContactTaskDrawer, {
      props: {
        modelValue: true,
        contact: { id: 42, name: 'Айгерим' },
        currentChat: { id: 1074 },
      },
      global: { stubs },
    });
    await flushPromises();
    expect(useAlert).not.toHaveBeenCalled();
    expect(
      wrapper
        .getComponent({ name: 'SchedulingDrawer' })
        .props('closeOnBackdrop')
    ).toBe(true);
    const fields = wrapper.getComponent({ name: 'CrmTaskFormFields' });
    expect(fields.props('form')).toMatchObject({
      title: 'CRM.TASKS.PREFILL.CONVERSATION_WITH_CONTACT: Айгерим',
      originatingConversationId: 1074,
      originatingConversationDisplayId: 1074,
      originatingCommunicationThreadId: '',
      assigneeId: 7,
      priority: 'medium',
      statusId: 2,
    });
    expect(fields.props('assigneeOptions')).toHaveLength(1);
    expect(fields.props('taskPriorityOptions')).toHaveLength(4);
    expect(fields.props('taskStatusOptions')).toHaveLength(1);
    await wrapper.get('footer button').trigger('click');
    await flushPromises();
    expect(CrmTasksAPI.create).toHaveBeenCalledWith(
      expect.objectContaining({
        title: 'CRM.TASKS.PREFILL.CONVERSATION_WITH_CONTACT: Айгерим',
        originating_conversation_display_id: 1074,
        originating_conversation_id: 1074,
        originating_communication_thread_id: undefined,
        assignee_id: 7,
        priority: 'medium',
        status_id: 2,
      })
    );
    expect(wrapper.emitted('update:modelValue')).toEqual([[false]]);
  });

  it('resolves reply channel conversation_id and thread id separately on a communication thread', async () => {
    const wrapper = mount(CrmContactTaskDrawer, {
      props: {
        modelValue: true,
        contact: { id: 42, name: 'Айгерим' },
        currentChat: {
          id: 619,
          display_id: 619,
          is_communication_thread: true,
          active_reply_channel: { conversation_id: 1074 },
        },
      },
      global: { stubs },
    });
    await flushPromises();
    const fields = wrapper.getComponent({ name: 'CrmTaskFormFields' });
    expect(fields.props('form')).toMatchObject({
      originatingConversationId: 1074,
      originatingConversationDisplayId: 1074,
      originatingCommunicationThreadId: 619,
    });
    await wrapper.get('footer button').trigger('click');
    await flushPromises();
    expect(CrmTasksAPI.create).toHaveBeenCalledWith(
      expect.objectContaining({
        originating_conversation_display_id: 1074,
        originating_conversation_id: 1074,
        originating_communication_thread_id: 619,
      })
    );
  });

  it('does not send thread display_id as originating_conversation_id when a thread has no conversation', async () => {
    const wrapper = mount(CrmContactTaskDrawer, {
      props: {
        modelValue: true,
        contact: { id: 42, name: 'Айгерим' },
        currentChat: {
          id: 620,
          display_id: 620,
          is_communication_thread: true,
        },
      },
      global: { stubs },
    });
    await flushPromises();
    await wrapper.get('footer button').trigger('click');
    await flushPromises();
    expect(CrmTasksAPI.create).toHaveBeenCalledWith(
      expect.objectContaining({
        originating_conversation_display_id: undefined,
        originating_conversation_id: undefined,
        originating_communication_thread_id: 620,
      })
    );
  });

  it('opens and saves cleanly when crm_deals is disabled or returns 403', async () => {
    mocks.crmDealsEnabled = false;
    const wrapper = mount(CrmContactTaskDrawer, {
      props: {
        modelValue: true,
        contact: { id: 42, name: 'Айгерим' },
        currentChat: { id: 1074 },
      },
      global: { stubs },
    });
    await flushPromises();
    expect(CrmDealsAPI.get).not.toHaveBeenCalled();
    expect(useAlert).not.toHaveBeenCalled();

    mocks.crmDealsEnabled = true;
    CrmDealsAPI.get.mockRejectedValueOnce({ response: { status: 403 } });
    await wrapper.setProps({ modelValue: false });
    await wrapper.setProps({ modelValue: true });
    await flushPromises();
    expect(useAlert).not.toHaveBeenCalled();
    await wrapper.get('footer button').trigger('click');
    await flushPromises();
    expect(CrmTasksAPI.create).toHaveBeenCalledTimes(1);
  });

  it('auto-prefills contact_id and appointment_id when opened from an appointment card', async () => {
    const wrapper = mount(CrmContactTaskDrawer, {
      props: {
        modelValue: true,
        appointment: {
          id: 99,
          contactId: 42,
          clientName: 'Айгерим',
          startsAt: '2026-12-05T09:00:00Z',
        },
      },
      global: { stubs },
    });
    await flushPromises();
    const fields = wrapper.getComponent({ name: 'CrmTaskFormFields' });
    expect(fields.props('form')).toMatchObject({
      contactId: 42,
      appointmentId: 99,
      contextKind: 'personal',
    });
    await wrapper.get('footer button').trigger('click');
    await flushPromises();
    expect(CrmTasksAPI.create).toHaveBeenCalledWith(
      expect.objectContaining({
        contact_id: 42,
        appointment_id: 99,
        context_kind: 'personal',
      })
    );
    expect(wrapper.emitted('created')).toHaveLength(1);
    expect(SchedulingAppointmentsAPI.get).not.toHaveBeenCalled();
  });

  it('hydrates an off-page-1 prefilled appointment contact and keeps it after loading page 1 contacts', async () => {
    ContactsAPI.show.mockResolvedValueOnce({
      data: {
        payload: { id: 42, name: 'Айгерим' },
      },
    });
    ContactsAPI.get.mockResolvedValue({
      data: {
        payload: [{ id: 1, name: 'Клиент с первой страницы' }],
      },
    });
    SchedulingAppointmentsAPI.get.mockResolvedValue({
      data: {
        payload: [
          {
            id: 101,
            starts_at: '2026-12-06T05:00:00Z',
            client_name: 'Другая запись',
          },
        ],
      },
    });

    const wrapper = mount(CrmContactTaskDrawer, {
      props: {
        modelValue: true,
        appointment: {
          id: 99,
          contactId: 42,
          clientName: 'Айгерим',
          startsAt: '2026-12-05T05:00:00Z',
        },
        timezone: 'Asia/Almaty',
      },
      global: { stubs },
    });
    await flushPromises();

    const fields = wrapper.getComponent({ name: 'CrmTaskFormFields' });
    expect(fields.props('contactOptions')).toContainEqual({
      value: 42,
      label: 'Айгерим',
    });
    expect(fields.props('appointmentOptions')).toContainEqual({
      value: 99,
      label: expect.stringContaining('10:00'),
    });
    expect(SchedulingAppointmentsAPI.get).not.toHaveBeenCalled();

    fields.vm.$emit('openSecondary');
    await flushPromises();

    expect(SchedulingAppointmentsAPI.get).toHaveBeenCalledWith(
      { page: 1, per_page: 25, sort: 'recent' },
      { signal: expect.any(AbortSignal) }
    );
    expect(fields.props('contactOptions')).toEqual([
      { value: 42, label: 'Айгерим' },
      { value: 1, label: 'Клиент с первой страницы' },
    ]);
  });

  it('hydrates prefilled contact via ContactsAPI.show when appointment payload omits client name', async () => {
    ContactsAPI.show.mockResolvedValueOnce({
      data: {
        payload: { id: 88, name: 'Мадина', phone_number: '+77001112233' },
      },
    });

    const wrapper = mount(CrmContactTaskDrawer, {
      props: {
        modelValue: true,
        appointment: {
          id: 99,
          contactId: 88,
          startsAt: '2026-12-05T05:00:00Z',
        },
      },
      global: { stubs },
    });
    await flushPromises();

    const fields = wrapper.getComponent({ name: 'CrmTaskFormFields' });
    expect(ContactsAPI.show).toHaveBeenCalledWith(88);
    expect(fields.props('contactOptions')).toContainEqual({
      value: 88,
      label: 'Мадина · +77001112233',
    });
  });

  it('ignores out-of-order stale contact search responses and aborts the previous request', async () => {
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

    const wrapper = mount(CrmContactTaskDrawer, {
      props: {
        modelValue: true,
      },
      global: { stubs },
    });
    await flushPromises();

    const fields = wrapper.getComponent({ name: 'CrmTaskFormFields' });
    fields.vm.$emit('searchContacts', 'старый');
    fields.vm.$emit('searchContacts', 'свежий');

    expect(signals).toHaveLength(2);
    expect(signals[0].aborted).toBe(true);
    expect(signals[1].aborted).toBe(false);

    resolveSecond({
      data: { payload: [{ id: 202, name: 'Свежий контакт' }] },
    });
    await flushPromises();
    expect(fields.props('contactOptions')).toEqual([
      { value: 202, label: 'Свежий контакт' },
    ]);

    resolveFirst({
      data: { payload: [{ id: 101, name: 'Старый контакт' }] },
    });
    await flushPromises();
    expect(fields.props('contactOptions')).toEqual([
      { value: 202, label: 'Свежий контакт' },
    ]);
  });

  it('hydrates and displays the communication contact (not patient name) for a family appointment off page 1', async () => {
    ContactsAPI.get.mockResolvedValue({
      data: {
        payload: [{ id: 1, name: 'Клиент с первой страницы' }],
      },
    });
    ContactsAPI.show.mockResolvedValueOnce({
      data: {
        payload: {
          id: 42,
          name: 'Айгуль Садыкова',
          phone_number: '+77019998877',
        },
      },
    });

    const wrapper = mount(CrmContactTaskDrawer, {
      props: {
        modelValue: true,
        appointment: {
          id: 99,
          contactId: 42,
          patientContactId: 84,
          clientName: 'Тимур Садыков',
          patientContactName: 'Тимур Садыков',
          clientPhone: '+77010000084',
          startsAt: '2026-12-05T05:00:00Z',
        },
        timezone: 'Asia/Almaty',
      },
      global: { stubs },
    });
    await flushPromises();

    const fields = wrapper.getComponent({ name: 'CrmTaskFormFields' });
    expect(ContactsAPI.show).toHaveBeenCalledWith(42);
    expect(fields.props('form')).toMatchObject({
      contactId: 42,
      appointmentId: 99,
    });
    expect(fields.props('contactOptions')).toEqual([
      { value: 42, label: 'Айгуль Садыкова · +77019998877' },
    ]);
    expect(JSON.stringify(fields.props('contactOptions'))).not.toContain(
      'Тимур Садыков'
    );

    fields.vm.$emit('openSecondary');
    await flushPromises();

    expect(fields.props('contactOptions')).toEqual([
      { value: 42, label: 'Айгуль Садыкова · +77019998877' },
      { value: 1, label: 'Клиент с первой страницы' },
    ]);

    await wrapper.get('footer button').trigger('click');
    await flushPromises();

    expect(CrmTasksAPI.create).toHaveBeenCalledWith(
      expect.objectContaining({
        contact_id: 42,
        appointment_id: 99,
      })
    );
  });

  it('hydrates the representative contact via ContactsAPI.show for a family appointment with deleted patient_contact_id', async () => {
    ContactsAPI.show.mockResolvedValueOnce({
      data: {
        payload: {
          id: 42,
          name: 'Айгуль Садыкова',
          phone_number: '+77019998877',
        },
      },
    });

    const wrapper = mount(CrmContactTaskDrawer, {
      props: {
        modelValue: true,
        appointment: {
          id: 99,
          contactId: 42,
          patientContactId: null,
          clientName: 'Тимур Садыков',
          clientPhone: '+77010000084',
          startsAt: '2026-12-05T05:00:00Z',
        },
        timezone: 'Asia/Almaty',
      },
      global: { stubs },
    });
    await flushPromises();

    const fields = wrapper.getComponent({ name: 'CrmTaskFormFields' });
    expect(ContactsAPI.show).toHaveBeenCalledWith(42);
    expect(fields.props('form')).toMatchObject({
      contactId: 42,
      appointmentId: 99,
    });
    expect(fields.props('contactOptions')).toEqual([
      { value: 42, label: 'Айгуль Садыкова · +77019998877' },
    ]);
    expect(JSON.stringify(fields.props('contactOptions'))).not.toContain(
      'Тимур Садыков'
    );
  });

  it.each([404, 503])(
    'preserves the saved contact link with a clear fallback label when ContactsAPI.show fails with %s',
    async status => {
      ContactsAPI.show.mockRejectedValueOnce({ response: { status } });
      ContactsAPI.get.mockResolvedValue({
        data: {
          payload: [{ id: 1, name: 'Клиент с первой страницы' }],
        },
      });
      SchedulingAppointmentsAPI.get.mockResolvedValue({
        data: { payload: [] },
      });

      const wrapper = mount(CrmContactTaskDrawer, {
        props: {
          modelValue: true,
          appointment: {
            id: 99,
            contactId: 42,
            patientContactId: null,
            clientName: 'Тимур Садыков',
            clientPhone: '+77010000084',
            startsAt: '2026-12-05T05:00:00Z',
          },
          timezone: 'Asia/Almaty',
        },
        global: { stubs },
      });
      await flushPromises();

      const fields = wrapper.getComponent({ name: 'CrmTaskFormFields' });
      expect(ContactsAPI.show).toHaveBeenCalledWith(42);
      expect(fields.props('form')).toMatchObject({
        contactId: 42,
        appointmentId: 99,
      });
      expect(fields.props('contactOptions')).toEqual([
        { value: 42, label: 'CRM.TASKS.FORM.CONTACT #42' },
      ]);
      expect(JSON.stringify(fields.props('contactOptions'))).not.toContain(
        'Тимур Садыков'
      );

      fields.vm.$emit('openSecondary');
      await flushPromises();

      expect(fields.props('contactOptions')).toEqual([
        { value: 42, label: 'CRM.TASKS.FORM.CONTACT #42' },
        { value: 1, label: 'Клиент с первой страницы' },
      ]);

      await wrapper.get('footer button').trigger('click');
      await flushPromises();

      expect(CrmTasksAPI.create).toHaveBeenCalledWith(
        expect.objectContaining({
          contact_id: 42,
          appointment_id: 99,
        })
      );
    }
  );
});

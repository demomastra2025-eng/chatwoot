import { flushPromises, mount } from '@vue/test-utils';
import { createPinia, setActivePinia } from 'pinia';
import { defineComponent, h, isReadonly, reactive, ref } from 'vue';
import { createStore } from 'vuex';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

import SchedulingAppointmentsAPI from 'dashboard/api/scheduling/appointments';
import ContactsAPI from 'dashboard/api/contacts';
import SchedulingProviderCommandsAPI from 'dashboard/api/scheduling/providerCommands';
import SchedulingContactsAPI from 'dashboard/api/scheduling/contacts';
import SchedulingResourcesAPI from 'dashboard/api/scheduling/resources';
import { useSchedulingAppointmentFormStore } from 'dashboard/stores/scheduling/appointmentForm';
import CrmCustomFieldsSection from 'dashboard/components-next/CRM/CrmCustomFieldsSection.vue';
import SchedulingDateTimeField from 'dashboard/components-next/Scheduling/SchedulingDateTimeField.vue';
import SchedulingContactPhoneEditor from 'dashboard/components-next/Scheduling/SchedulingContactPhoneEditor.vue';
import SchedulingCalendarPage from './SchedulingCalendarPage.vue';

const mocks = vi.hoisted(() => ({
  alert: vi.fn(),
  calendar: null,
  references: null,
  crm: null,
  route: { params: { accountId: '74' }, query: {} },
  router: {
    back: vi.fn(),
    push: vi.fn(),
    replace: vi.fn(() => Promise.resolve()),
  },
}));

vi.mock('vue-i18n', async importOriginal => ({
  ...(await importOriginal()),
  useI18n: () => ({ t: key => key, locale: { value: 'en' } }),
}));
vi.mock('vue-router', async importOriginal => ({
  ...(await importOriginal()),
  useRoute: () => mocks.route,
  useRouter: () => mocks.router,
}));
vi.mock('dashboard/composables', async importOriginal => ({
  ...(await importOriginal()),
  useAlert: mocks.alert,
}));
vi.mock('dashboard/composables/useAccount', () => ({
  useAccount: () => ({
    accountId: { value: 74 },
    currentAccount: {
      value: { id: 74, settings: { scheduling_company_enabled: false } },
    },
  }),
}));
vi.mock('dashboard/composables/useUISettings', async importOriginal => ({
  ...(await importOriginal()),
  useUISettings: () => ({ updateUISettings: vi.fn() }),
}));
vi.mock('dashboard/stores/scheduling/calendar', () => ({
  useSchedulingCalendarStore: () => mocks.calendar,
}));
vi.mock('dashboard/stores/scheduling/references', () => ({
  useSchedulingReferencesStore: () => mocks.references,
}));
vi.mock('dashboard/stores/crm/references', () => ({
  useCrmReferencesStore: () => mocks.crm,
}));
vi.mock('dashboard/api/scheduling/appointments', () => ({
  default: {
    show: vi.fn(),
    create: vi.fn(),
    update: vi.fn(),
    cancel: vi.fn(),
    delete: vi.fn(),
  },
}));
vi.mock('dashboard/api/contacts', () => ({
  default: { show: vi.fn() },
}));
vi.mock('dashboard/api/scheduling/resources', () => ({
  default: { get: vi.fn(), update: vi.fn() },
}));
vi.mock('dashboard/api/scheduling/contacts', () => ({
  default: {
    get: vi.fn(),
    create: vi.fn(),
    update: vi.fn(),
    patients: vi.fn(),
  },
}));
vi.mock('dashboard/api/scheduling/providerCommands', () => ({
  default: {
    create: vi.fn(),
    confirm: vi.fn(),
    get: vi.fn(),
    list: vi.fn(),
    cancel: vi.fn(),
  },
}));
const owner = {
  id: 42,
  accountId: 74,
  firstName: 'Patient',
  fullName: 'Patient',
  phone: '+77001234567',
};
const resource = { id: 3, active: true, name: 'Doctor', customAttributes: {} };
const slot = {
  resourceId: 3,
  startsAt: '2026-10-10T05:00:00Z',
  endsAt: '2026-10-10T05:30:00Z',
};
const durationServices = [
  {
    id: 5,
    active: true,
    name: 'Full consultation',
    durationMin: 75,
    basePrice: 15000,
  },
  { id: 6, active: true, name: 'Follow-up', durationMin: 15, basePrice: 5000 },
];
const fieldDefinitions = [
  {
    id: 99,
    active: true,
    key: 'intake_note',
    label: 'Intake note',
    fieldType: 'text',
    defaultValue: 'Original intake',
    rules: { contexts: ['booking_intake'] },
  },
  {
    id: 100,
    active: true,
    key: 'staff_note',
    label: 'Staff note',
    fieldType: 'text',
    defaultValue: 'Original staff',
    rules: {},
  },
];
const deferred = () => {
  let resolve;
  const promise = new Promise(callback => {
    resolve = callback;
  });
  return { promise, resolve };
};
const InputStub = defineComponent({
  name: 'CalendarInputStub',
  inheritAttrs: false,
  props: ['modelValue', 'label', 'disabled'],
  emits: ['update:modelValue'],
  setup:
    (props, { attrs, emit }) =>
    () =>
      h('input', {
        ...Object.fromEntries(
          Object.entries(attrs).filter(([attribute]) => attribute !== 'size')
        ),
        'data-label': props.label,
        value: props.modelValue,
        disabled: props.disabled,
        onInput: event => emit('update:modelValue', event.target.value),
      }),
});
const SelectStub = defineComponent({
  name: 'SchedulingSelectField',
  props: ['modelValue', 'label', 'disabled', 'options'],
  emits: ['update:modelValue', 'search', 'open'],
  setup:
    (props, { emit }) =>
    () =>
      h(
        'select',
        {
          'data-label': props.label,
          disabled: props.disabled,
          value: props.modelValue,
          onChange: event => emit('update:modelValue', event.target.value),
          onInput: event => emit('search', event.target.value),
          onFocus: () => emit('open'),
        },
        (props.options || []).map(option =>
          h('option', { key: option.value, value: option.value }, option.label)
        )
      ),
});
const ButtonStub = defineComponent({
  name: 'CalendarButtonStub',
  props: ['label', 'icon', 'disabled', 'isLoading'],
  emits: ['click'],
  setup:
    (props, { emit }) =>
    () =>
      h(
        'button',
        {
          type: 'button',
          'data-label': props.label,
          'data-icon': props.icon,
          disabled: props.disabled || props.isLoading,
          onClick: () => emit('click'),
        },
        props.label
      ),
});
const DatePickerStub = defineComponent({
  name: 'DateTimePicker',
  props: ['value', 'disabled'],
  emits: ['change'],
  setup:
    (props, { emit }) =>
    () =>
      h('input', {
        class: 'calendar-date-picker',
        value: props.value,
        disabled: props.disabled,
        onChange: event => emit('change', new Date(event.target.value)),
      }),
});
const TextAreaStub = defineComponent({
  name: 'TextArea',
  props: ['modelValue', 'label', 'disabled'],
  emits: ['update:modelValue'],
  setup:
    (props, { emit }) =>
    () =>
      h('textarea', {
        'data-label': props.label,
        disabled: props.disabled,
        value: props.modelValue,
        onInput: event => emit('update:modelValue', event.target.value),
      }),
});
const DialogStub = defineComponent({
  name: 'CalendarDialogStub',
  props: { renderOnOpenOnly: { type: Boolean, default: true } },
  emits: ['close'],
  setup(props, { emit, expose, slots }) {
    const isOpen = ref(false);
    const open = () => {
      isOpen.value = true;
    };
    const close = () => {
      if (!isOpen.value) return;
      isOpen.value = false;
      emit('close');
    };
    expose({ open, close });
    return () =>
      h(
        'div',
        { 'data-dialog-open': isOpen.value },
        isOpen.value || !props.renderOnOpenOnly ? slots.default?.() : []
      );
  },
});
const stubs = {
  Button: ButtonStub,
  Input: InputStub,
  TextArea: TextAreaStub,
  SchedulingDateTimeField: false,
  DateTimePicker: DatePickerStub,
  SchedulingSelectField: SelectStub,
  SchedulingFormFieldGroup: { template: '<div><slot /></div>' },
  CrmCustomFieldsSection: false,
  CrmCustomFieldDescriptionHint: true,
  PhoneNumberInput: InputStub,
  SchedulingMoneyInput: InputStub,
  TagMultiSelectComboBox: true,
  Checkbox: true,
  CrmDealConversationPanel: true,
  ContactInfo: true,
  AppointmentDealSelector: true,
  Dialog: DialogStub,
  SchedulingRescheduleDialog: true,
  SchedulingCalendarGrid: true,
  SchedulingCustomFieldAdvancedFilter: true,
  SchedulingErrorState: true,
  SchedulingMultiSelectFilter: true,
  SchedulingResourceFilter: true,
  SchedulingSpecialistEditorDrawer: true,
  SchedulingToolbar: true,
  SchedulingViewSwitcher: true,
  Spinner: true,
};
let wrapper;
const mountPage = async (
  createSlot = slot,
  selectContact = true,
  extraStubs = {}
) => {
  const pinia = createPinia();
  const vuex = createStore({ getters: { getCurrentUser: () => ({ id: 9 }) } });
  setActivePinia(pinia);
  wrapper = mount(SchedulingCalendarPage, {
    global: {
      plugins: [pinia, vuex],
      stubs: { ...stubs, ...extraStubs },
      mocks: {
        $t: key => key,
      },
    },
  });
  await flushPromises();
  const store = useSchedulingAppointmentFormStore();
  store.contacts = [owner];
  const grid = wrapper.findComponent({ name: 'SchedulingCalendarGrid' });
  // eslint-disable-next-line vue/custom-event-name-casing -- Preserve the existing calendar grid event contract.
  grid.vm.$emit('create-appointment', createSlot);
  await flushPromises();
  const contact = wrapper
    .findAllComponents(SelectStub)
    .find(
      field =>
        field.attributes('aria-label') === 'SCHEDULING.CONTACT.SELECT_ACTION'
    );
  if (selectContact) {
    contact.vm.$emit('update:modelValue', owner.id);
    await flushPromises();
  }
  return { store, contact, vuex };
};

describe('SchedulingCalendarPage pending local booking', () => {
  it('shows one search field before a new appointment has a patient', async () => {
    await mountPage(slot, false);
    expect(
      wrapper.find('[data-test="appointment-patient-name"]').exists()
    ).toBe(false);
    expect(
      wrapper.find('[data-test="calendar-selected-patient-card"]').exists()
    ).toBe(false);
    expect(wrapper.find('[data-test="calendar-patient-search"]').exists()).toBe(
      true
    );
    expect(
      wrapper
        .findAllComponents(SelectStub)
        .filter(
          field =>
            field.attributes('aria-label') ===
            'SCHEDULING.CONTACT.SELECT_ACTION'
        )
    ).toHaveLength(1);
  });

  it('keeps one patient header and opens the same search from its change action', async () => {
    await mountPage();
    SchedulingContactsAPI.get.mockResolvedValue({ data: { payload: [] } });
    const header = wrapper.get('[data-test="appointment-header-patient"]');
    expect(
      header.get('[data-test="appointment-patient-name"]').text()
    ).toContain('Patient');
    expect(
      wrapper.find('[data-test="calendar-selected-patient-card"]').exists()
    ).toBe(false);
    expect(wrapper.find('[data-test="calendar-patient-search"]').exists()).toBe(
      false
    );
    await header
      .get('[data-test="appointment-header-change-patient"]')
      .trigger('click');
    await flushPromises();
    expect(wrapper.find('[data-test="calendar-patient-search"]').exists()).toBe(
      true
    );
    expect(
      wrapper.find('[data-test="calendar-selected-patient-card"]').exists()
    ).toBe(false);
    const searchField = wrapper
      .findAllComponents(SelectStub)
      .find(
        field =>
          field.attributes('aria-label') === 'SCHEDULING.CONTACT.SELECT_ACTION'
      );
    searchField.vm.$emit('search', 'Другой');
    await flushPromises();
    expect(searchField.props('options')).toEqual([]);
  });
  beforeEach(() => {
    vi.clearAllMocks();
    ContactsAPI.show.mockResolvedValue({ data: { payload: {} } });
    mocks.route = reactive({ params: { accountId: '74' }, query: {} });
    mocks.calendar = reactive({
      anchorDate: '2026-10-10T05:00:00Z',
      currentView: 'day',
      currentPresentation: 'calendar',
      selectedResourceIds: [3],
      appointments: [],
      resources: [resource],
      visibleResources: [resource],
      slots: [],
      breakRules: [],
      holidays: [],
      timeOffs: [],
      workRules: [],
      workdayOverrides: [],
      statusFilters: [],
      hideCancelledAppointments: false,
      showInactiveAppointments: true,
      ui: { error: null, isLoading: false },
      hydratePreferences: vi.fn(),
      enterCalendar: vi.fn(),
      setPresentation: vi.fn(),
      setWorkspaceTimezone: vi.fn(),
      setSelectedResources: vi.fn(),
      setCustomAttributeFilters: vi.fn(),
      setAnchorDate: vi.fn(),
      setView: vi.fn(),
      setStatusFilters: vi.fn(),
      setHideCancelledAppointments: vi.fn(),
      setShowInactiveAppointments: vi.fn(),
      fetchCalendar: vi.fn(() => Promise.resolve()),
      refresh: vi.fn(() => Promise.resolve()),
      syncAppointment: vi.fn(),
    });
    mocks.references = reactive({
      resources: [resource],
      activeResources: [resource],
      services: [],
      activeServices: [],
      ui: { isLoadingResources: false, isSaving: false },
      clearCalendarReferences: vi.fn(),
      loadResources: vi.fn(() => Promise.resolve()),
      loadServices: vi.fn(() => Promise.resolve()),
      saveResource: vi.fn(() => Promise.resolve()),
    });
    mocks.crm = reactive({
      appointmentFieldDefinitions: fieldDefinitions,
      loadFieldDefinitions: vi.fn(() => Promise.resolve()),
    });
  });
  afterEach(() => {
    wrapper?.unmount();
    wrapper = null;
    window.innerWidth = 1024;
  });

  it('keeps the new appointment title separate from patient search text', async () => {
    const { store, contact } = await mountPage();
    store.updateField('contactId', '');
    store.updateField('patientContactId', '');
    store.selectedContact = null;
    await flushPromises();
    contact.vm.$emit('search', 'Тест');
    await flushPromises();
    expect(wrapper.get('.modal-mask h2').text()).toBe(
      'SCHEDULING.APPOINTMENT_FORM.CREATE_TITLE'
    );
    expect(wrapper.get('.modal-mask h2').text()).not.toContain('Тест');
  });

  it('opens the contact panel from the patient name on an appointment page', async () => {
    const { store } = await mountPage();
    mocks.route.params.appointmentId = '505';
    store.openEdit({
      id: 505,
      accountId: 74,
      contactId: 42,
      clientFirstName: 'Patient',
      resourceId: 3,
      startsAt: slot.startsAt,
      endsAt: slot.endsAt,
    });
    await flushPromises();
    await wrapper
      .get('[data-test="appointment-patient-name"]')
      .trigger('click');
    expect(wrapper.findComponent({ name: 'ContactInfo' }).exists()).toBe(true);
    expect(mocks.router.push).not.toHaveBeenCalled();
  });

  it('shows a saved phone immediately and refreshes the open person dialog', async () => {
    const { store, vuex } = await mountPage();
    mocks.route.params.appointmentId = '505';
    store.openEdit({
      id: 505,
      accountId: 74,
      contactId: 42,
      clientFirstName: 'Patient',
      resourceId: 3,
      startsAt: slot.startsAt,
      endsAt: slot.endsAt,
    });
    store.selectedContact = { ...owner, phone: '' };
    store.form.clientPhone = '';
    await flushPromises();
    wrapper
      .findComponent({ name: 'CrmDealConversationPanel' })
      // eslint-disable-next-line vue/custom-event-name-casing -- Preserve the conversation panel event contract.
      .vm.$emit('select-contact', 42);
    await flushPromises();
    vuex.state.conversations = { personDialog: { contactId: 42 } };
    const dispatch = vi.spyOn(vuex, 'dispatch').mockResolvedValue(null);
    vi.spyOn(store, 'updateInlineContact').mockImplementation(async () => {
      store.selectedContact = { ...owner, phone: '+77010000001' };
      return store.selectedContact;
    });

    wrapper
      .findComponent(SchedulingContactPhoneEditor)
      .vm.$emit('save', '+77010000001');
    await flushPromises();

    expect(store.updateInlineContact).toHaveBeenCalledWith(42, {
      phone: '+77010000001',
    });
    expect(wrapper.get('[data-test="contact-phone-editor"]').text()).toContain(
      '+77010000001'
    );
    expect(dispatch).toHaveBeenCalledWith('openPersonDialog', {
      contactId: 42,
    });
  });

  it('passes an explicit calendar date without changing its day in the browser timezone', async () => {
    mocks.route.query.date = '2026-11-03';
    await mountPage();
    expect(mocks.calendar.enterCalendar).toHaveBeenCalledWith(
      expect.objectContaining({
        accountId: '74',
        userId: 9,
        date: '2026-11-03T07:00:00.000Z',
      })
    );
  });

  it('ignores an impossible explicit day and starts with the ordinary entry default', async () => {
    mocks.route.query.date = '2026-02-31';
    await mountPage();
    expect(mocks.calendar.enterCalendar).toHaveBeenCalledWith(
      expect.objectContaining({ date: undefined })
    );
  });

  it('keeps the mounted calendar during refresh and shows all active specialists when specialist filter is cleared', async () => {
    await mountPage();
    const grid = wrapper.findComponent({ name: 'SchedulingCalendarGrid' });
    const instance = grid.vm;
    mocks.calendar.ui.isLoading = true;
    await flushPromises();
    expect(wrapper.findComponent({ name: 'SchedulingCalendarGrid' }).vm).toBe(
      instance
    );
    mocks.calendar.selectedResourceIds = [];
    await flushPromises();
    expect(grid.props('resources').map(item => item.id)).toEqual([3]);
    mocks.references.resources = [];
    await flushPromises();
    expect(grid.props('emptyMessage')).toBe('SCHEDULING.CALENDAR.NO_RESOURCES');
  });

  it('removes unavailable saved specialist IDs without selecting every specialist', async () => {
    mocks.calendar.selectedResourceIds = [3, 4, 999];
    await mountPage();
    expect(mocks.calendar.setSelectedResources).toHaveBeenCalledWith([3]);
  });

  it('applies a changed explicit date in the same page without resetting preferences', async () => {
    mocks.route.query.date = '2026-11-03';
    await mountPage();
    mocks.route.query.date = '2026-11-10';
    await flushPromises();
    expect(mocks.calendar.setAnchorDate).toHaveBeenLastCalledWith(
      '2026-11-10T07:00:00.000Z'
    );
    expect(mocks.calendar.enterCalendar).toHaveBeenCalledTimes(1);
    expect(mocks.calendar.selectedResourceIds).toEqual([3]);
  });

  it('preserves a manually navigated date when an appointment closes in the active session', async () => {
    await mountPage();
    mocks.calendar.anchorDate = '2026-11-10T07:00:00.000Z';
    mocks.calendar.currentRange = {
      from: new Date('2026-11-09T19:00:00Z'),
      to: new Date('2026-11-10T18:59:59Z'),
    };
    SchedulingAppointmentsAPI.show.mockResolvedValueOnce({
      data: {
        payload: {
          id: 505,
          resource_id: 3,
          starts_at: '2026-11-10T06:00:00Z',
          ends_at: '2026-11-10T06:30:00Z',
          status: 'confirmed',
        },
      },
    });
    mocks.route.params.appointmentId = '505';
    await flushPromises();
    mocks.calendar.setAnchorDate.mockClear();
    delete mocks.route.params.appointmentId;
    await flushPromises();
    expect(mocks.calendar.anchorDate).toBe('2026-11-10T07:00:00.000Z');
    expect(mocks.calendar.setAnchorDate).not.toHaveBeenCalled();
  });

  it('loads an explicit date changed during an appointment when returning to the calendar', async () => {
    await mountPage();
    mocks.calendar.currentRange = {
      from: new Date('2026-11-09T19:00:00Z'),
      to: new Date('2026-11-10T18:59:59Z'),
    };
    SchedulingAppointmentsAPI.show.mockResolvedValueOnce({
      data: {
        payload: {
          id: 505,
          resource_id: 3,
          starts_at: '2026-11-10T06:00:00Z',
          ends_at: '2026-11-10T06:30:00Z',
          status: 'confirmed',
        },
      },
    });
    mocks.route.params.appointmentId = '505';
    await flushPromises();
    mocks.calendar.fetchCalendar.mockClear();
    mocks.route.query.date = '2026-11-12';
    await flushPromises();
    expect(mocks.calendar.fetchCalendar).not.toHaveBeenCalled();
    mocks.calendar.setAnchorDate.mockImplementation(date => {
      mocks.calendar.anchorDate = date;
    });
    delete mocks.route.params.appointmentId;
    await flushPromises();
    expect(mocks.calendar.setAnchorDate).toHaveBeenLastCalledWith(
      '2026-11-12T07:00:00.000Z'
    );
    expect(mocks.calendar.fetchCalendar).toHaveBeenCalledTimes(1);
    expect(mocks.calendar.anchorDate).toBe('2026-11-12T07:00:00.000Z');
  });

  it('uses the workspace day for an appointment instant crossing the browser day boundary', async () => {
    mocks.route.params.appointmentId = '505';
    SchedulingAppointmentsAPI.show.mockResolvedValueOnce({
      data: {
        payload: {
          id: 505,
          resource_id: 3,
          starts_at: '2026-11-04T02:00:00Z',
          ends_at: '2026-11-04T02:30:00Z',
          status: 'confirmed',
        },
      },
    });
    await mountPage();
    expect(mocks.calendar.setAnchorDate).toHaveBeenLastCalledWith(
      '2026-11-04T07:00:00.000Z'
    );
  });

  it('keeps selected resource columns during a scoped payload refresh and removes stale appointments', async () => {
    await mountPage();
    const grid = wrapper.findComponent({ name: 'SchedulingCalendarGrid' });
    const instance = grid.vm;
    mocks.references.resources = [
      resource,
      { id: 4, active: true, name: 'Second doctor' },
    ];
    mocks.calendar.appointments = [
      { id: 22, resourceId: 3, startsAt: slot.startsAt, endsAt: slot.endsAt },
    ];
    mocks.calendar.selectedResourceIds = [4];
    mocks.calendar.visibleResources = [];
    mocks.calendar.ui.isLoading = true;
    await flushPromises();
    expect(wrapper.findComponent({ name: 'SchedulingCalendarGrid' }).vm).toBe(
      instance
    );
    expect(grid.props('resources').map(item => item.id)).toEqual([4]);
    expect(grid.props('appointments')).toEqual([]);
  });

  it('clears applied and draft custom filters when the account changes, including reused field keys', async () => {
    await mountPage(slot, true, {
      SchedulingToolbar: { template: '<div><slot name="actions" /></div>' },
    });
    await wrapper
      .get('button[aria-label="SCHEDULING.TOOLBAR.FILTERS"]')
      .trigger('click');
    const advanced = wrapper
      .findAllComponents({ name: 'SchedulingCustomFieldAdvancedFilter' })
      .find(field => field.props('definition').key === 'staff_note');
    advanced.vm.$emit('update:modelValue', {
      operator: 'contains',
      value: 'old account',
    });
    await flushPromises();
    const dialog = wrapper
      .findAllComponents(DialogStub)
      .find(item => item.attributes('title') === 'SCHEDULING.TOOLBAR.FILTERS');
    dialog.vm.$emit('confirm');
    await flushPromises();
    expect(mocks.calendar.setCustomAttributeFilters).toHaveBeenLastCalledWith({
      staff_note: { operator: 'contains', value: 'old account' },
    });
    mocks.route.params.accountId = '75';
    mocks.crm.appointmentFieldDefinitions = fieldDefinitions.map(
      definition => ({ ...definition })
    );
    await flushPromises();
    expect(mocks.calendar.setCustomAttributeFilters).toHaveBeenLastCalledWith(
      {}
    );
    await wrapper
      .get('button[aria-label="SCHEDULING.TOOLBAR.FILTERS"]')
      .trigger('click');
    const nextAdvanced = wrapper
      .findAllComponents({ name: 'SchedulingCustomFieldAdvancedFilter' })
      .find(field => field.props('definition').key === 'staff_note');
    expect(nextAdvanced.props('modelValue')).toBeNull();
  });

  it('selects only active nonarchived resources from the raw API, excluding inactive specialists', async () => {
    SchedulingResourcesAPI.get.mockResolvedValue({
      data: {
        payload: [
          { id: 3, active: true, name: 'Doctor', custom_attributes: {} },
          {
            id: 4,
            active: false,
            name: 'Archived doctor',
            custom_attributes: { deleted_from_scheduling: true },
          },
          {
            id: 5,
            active: false,
            name: 'Inactive doctor',
            custom_attributes: { deleted_from_scheduling: false },
          },
        ],
      },
    });
    const pinia = createPinia();
    setActivePinia(pinia);
    const { useSchedulingReferencesStore } = await vi.importActual(
      'dashboard/stores/scheduling/references'
    );
    mocks.references = useSchedulingReferencesStore();
    vi.spyOn(mocks.references, 'loadServices').mockResolvedValue([]);
    mocks.calendar.selectedResourceIds = [];
    const vuex = createStore({
      getters: { getCurrentUser: () => ({ id: 9 }) },
    });
    wrapper = mount(SchedulingCalendarPage, {
      global: {
        plugins: [pinia, vuex],
        stubs: {
          ...stubs,
          SchedulingToolbar: {
            template: '<div><slot name="actions" /></div>',
          },
          SchedulingResourceFilter: false,
          Avatar: true,
          teleport: true,
        },
        mocks: { $t: key => key },
      },
    });
    await flushPromises();
    expect(SchedulingResourcesAPI.get).toHaveBeenCalledWith({
      include_inactive: true,
    });
    expect(
      wrapper.findComponent({ name: 'SchedulingResourceFilter' }).exists()
    ).toBe(false);
    const sidebar = wrapper.findComponent({
      name: 'SchedulingSpecialistsSidebar',
    });
    expect(sidebar.props('activeResources').map(item => item.id)).toEqual([3]);
    expect(sidebar.props('archivedResources').map(item => item.id)).toEqual([
      5,
    ]);
    await sidebar
      .get('[data-testid="specialist-filter-button"]')
      .trigger('click');
    await flushPromises();

    expect(mocks.calendar.setSelectedResources).toHaveBeenLastCalledWith([3]);
    expect(mocks.calendar.fetchCalendar).toHaveBeenCalled();
    expect(mocks.references.resources[1].customAttributes).toEqual({
      deleted_from_scheduling: true,
    });
  });

  it('autofills the selected service duration and preserves a manual interval on service change', async () => {
    mocks.references.services = durationServices;
    mocks.references.activeServices = durationServices;
    const { store } = await mountPage();
    const services = wrapper.findComponent({ name: 'TagMultiSelectComboBox' });
    services.vm.$emit('update:modelValue', [5]);
    await flushPromises();
    const duration = wrapper.get(
      'input[data-label="SCHEDULING.APPOINTMENT_FORM.DURATION_MIN"]'
    );
    expect(duration.element.value).toBe('75');
    expect(store.form.endsAt).toBe('2026-10-10T11:15');
    expect(store.form.serviceAmount).toBe(15000);
    expect(store.form.durationEdited).toBe(false);

    await duration.setValue('90');
    services.vm.$emit('update:modelValue', [6]);
    await flushPromises();
    expect(duration.element.value).toBe('90');
    expect(store.form.endsAt).toBe('2026-10-10T11:30');
    expect(store.form.serviceAmount).toBe(5000);
    expect(store.form.durationEdited).toBe(true);
  });

  it.each([
    ['STARTS_AT', '2026-10-10T10:15', '2026-10-10T11:30', 75],
    ['ENDS_AT', '2026-10-10T11:30', '2026-10-10T11:30', 90],
  ])(
    'preserves an explicitly edited %s across service changes',
    async (field, value, endsAt, durationMin) => {
      mocks.references.services = durationServices;
      mocks.references.activeServices = durationServices;
      const { store } = await mountPage();
      const services = wrapper.findComponent({
        name: 'TagMultiSelectComboBox',
      });
      services.vm.$emit('update:modelValue', [5]);
      await flushPromises();
      const date = wrapper
        .findAllComponents(SchedulingDateTimeField)
        .find(
          component =>
            component.props('label') === `SCHEDULING.APPOINTMENT_FORM.${field}`
        );
      date.vm.$emit('update:modelValue', value);
      await flushPromises();
      services.vm.$emit('update:modelValue', [6]);
      await flushPromises();

      expect(Number(store.form.durationMin)).toBe(durationMin);
      expect(store.form.endsAt).toBe(endsAt);
      expect(store.form.durationEdited).toBe(true);
    }
  );

  it('retains a dragged range when selecting a service', async () => {
    mocks.references.services = durationServices;
    mocks.references.activeServices = durationServices;
    const { store } = await mountPage({
      ...slot,
      endsAt: '2026-10-10T05:45:00Z',
      durationEdited: true,
    });
    wrapper
      .findComponent({ name: 'TagMultiSelectComboBox' })
      .vm.$emit('update:modelValue', [5]);
    await flushPromises();

    expect(store.form.endsAt).toBe('2026-10-10T10:45');
    expect(store.form.serviceAmount).toBe(15000);
  });

  it('locks DOM fields and late popup callbacks until one created booking is acknowledged', async () => {
    const { store, contact } = await mountPage();
    const comment = wrapper.get(
      'textarea[data-label="SCHEDULING.APPOINTMENT_FORM.COMMENT"]'
    );
    await comment.setValue('Original comment');
    const original = JSON.parse(JSON.stringify(store.form));
    const pending = deferred();
    SchedulingAppointmentsAPI.create.mockReturnValueOnce(pending.promise);
    const save = wrapper.get(
      '.modal-mask button[data-label="SCHEDULING.GENERAL.CREATE"]'
    );
    await save.trigger('click');
    expect(SchedulingAppointmentsAPI.create).toHaveBeenCalledOnce();
    expect(store.ui.isSaving).toBe(true);
    const controls = wrapper.get('[data-test="appointment-form-controls"]');
    expect(controls.element.disabled).toBe(true);
    expect(controls.attributes()).toHaveProperty('inert');
    expect(wrapper.find('#scheduling-appointment-drawer-title').exists()).toBe(
      false
    );
    expect(comment.element.disabled).toBe(true);

    // Simulate callbacks from popups opened before submit, even if a child
    // emits after its disabled prop changes.
    const dates = wrapper.findAllComponents(SchedulingDateTimeField);
    const startsAt = dates.find(
      field => field.props('label') === 'SCHEDULING.APPOINTMENT_FORM.STARTS_AT'
    );
    const endsAt = dates.find(
      field => field.props('label') === 'SCHEDULING.APPOINTMENT_FORM.ENDS_AT'
    );
    expect(startsAt.props('disabled')).toBe(true);
    expect(endsAt.props('disabled')).toBe(true);
    startsAt.vm.$emit('update:modelValue', '2026-10-11T11:00');
    endsAt.vm.$emit('update:modelValue', '2026-10-11T12:00');
    wrapper
      .findComponent(TextAreaStub)
      .vm.$emit('update:modelValue', 'Late comment');
    contact.vm.$emit('update:modelValue', 43);
    contact.vm.$emit('search', 'Late search');
    wrapper.findAllComponents(CrmCustomFieldsSection).forEach(section => {
      expect(section.props('disabled')).toBe(true);
      expect(isReadonly(section.props('modelValue'))).toBe(true);
      section.vm.$emit('update:modelValue', {
        intake_note: 'Late intake',
        staff_note: 'Late staff',
      });
      section
        .findComponent(InputStub)
        .vm.$emit('update:modelValue', 'Late nested popup');
    });
    store.updateField('clientFirstName', 'Late name');
    await comment.setValue('Late DOM comment');
    await save.trigger('click');
    await flushPromises();
    expect(store.form).toEqual(original);
    expect(SchedulingAppointmentsAPI.create).toHaveBeenCalledOnce();
    expect(SchedulingAppointmentsAPI.create).toHaveBeenCalledWith(
      expect.objectContaining({
        contact_id: 42,
        client_comment: 'Original comment',
        starts_at: '2026-10-10T05:00:00.000Z',
        ends_at: '2026-10-10T05:30:00.000Z',
        custom_attributes: expect.objectContaining({
          intake_note: 'Original intake',
          staff_note: 'Original staff',
        }),
      })
    );
    pending.resolve({
      data: {
        payload: {
          id: 501,
          contact_id: 42,
          starts_at: slot.startsAt,
          ends_at: slot.endsAt,
        },
      },
    });
    await flushPromises();
    expect(store.isOpen).toBe(false);
    expect(store.ui.isSaving).toBe(false);
    await vi.waitFor(
      () => expect(wrapper.find('.modal-mask').exists()).toBe(false),
      { timeout: 1000, interval: 20 }
    );
    expect(mocks.calendar.syncAppointment).toHaveBeenCalledOnce();
    expect(mocks.calendar.syncAppointment).toHaveBeenCalledWith(
      expect.objectContaining({ id: 501, contactId: 42 })
    );
    expect(mocks.alert).toHaveBeenCalledOnce();
    expect(mocks.alert).toHaveBeenCalledWith(
      'SCHEDULING.APPOINTMENT_FORM.SUCCESS_SAVE'
    );
    expect(SchedulingAppointmentsAPI.create).toHaveBeenCalledOnce();
  });

  it.each([
    ['DEAL_STAGE_REQUIRES_FIELDS', 'SAVED_WITHOUT_DEAL_REQUIRED_FIELDS'],
    ['CRM_DEAL_SELECTION_REQUIRED', 'SAVED_WITHOUT_DEAL'],
  ])(
    'closes a successfully saved booking and explains unlinked CRM result %s without resubmitting',
    async (code, messageKey) => {
      const { store } = await mountPage();
      SchedulingAppointmentsAPI.create.mockResolvedValueOnce({
        data: {
          payload: {
            id: 501,
            contact_id: 42,
            starts_at: slot.startsAt,
            ends_at: slot.endsAt,
            crm_deal_id: null,
            crm_link_result: { status: 'not_linked', code },
          },
        },
      });
      await wrapper
        .get('.modal-mask button[data-label="SCHEDULING.GENERAL.CREATE"]')
        .trigger('click');
      await flushPromises();

      expect(SchedulingAppointmentsAPI.create).toHaveBeenCalledOnce();
      expect(SchedulingAppointmentsAPI.update).not.toHaveBeenCalled();
      expect(store.isOpen).toBe(false);
      expect(store.ui.error).toBeNull();
      expect(mocks.calendar.syncAppointment).toHaveBeenCalledOnce();
      expect(mocks.calendar.syncAppointment).toHaveBeenCalledWith(
        expect.objectContaining({
          id: 501,
          crmDealId: null,
          crmLinkResult: { status: 'not_linked', code },
        })
      );
      expect(mocks.alert).toHaveBeenCalledOnce();
      expect(mocks.alert).toHaveBeenCalledWith(
        `SCHEDULING.APPOINTMENT_FORM.${messageKey}`
      );
    }
  );

  it('retains the saved linkage warning when reopening a local booking and hides provider fields', async () => {
    const { store } = await mountPage();
    mocks.route.params.appointmentId = '501';
    store.openEdit({
      id: 501,
      accountId: 74,
      contactId: 42,
      clientFirstName: 'Client',
      resourceId: 3,
      startsAt: slot.startsAt,
      endsAt: slot.endsAt,
      crmLinkResult: {
        status: 'not_linked',
        code: 'DEAL_STAGE_REQUIRES_FIELDS',
      },
    });
    await flushPromises();
    expect(wrapper.get('[data-test="calendar-crm-link-result"]').text()).toBe(
      'SCHEDULING.APPOINTMENT_FORM.SAVED_WITHOUT_DEAL_REQUIRED_FIELDS'
    );
    expect(
      wrapper
        .find('[data-test="calendar-appointment-medelement-meta"]')
        .exists()
    ).toBe(false);
    expect(
      wrapper.find('[data-test="calendar-patient-provider-source"]').exists()
    ).toBe(false);
    expect(
      wrapper
        .findAllComponents(SelectStub)
        .some(field => field.props('label') === 'SCHEDULING.MEDELEMENT.CABINET')
    ).toBe(false);
    expect(SchedulingAppointmentsAPI.create).not.toHaveBeenCalled();
    expect(SchedulingAppointmentsAPI.update).not.toHaveBeenCalled();

    store.openEdit({
      id: 502,
      accountId: 74,
      contactId: 42,
      clientFirstName: 'Client',
      resourceId: 3,
      startsAt: slot.startsAt,
      endsAt: slot.endsAt,
      source: 'medelement',
      medelementReceptionCode: 'me-902',
      providerConfirmationStatus: 'succeeded',
    });
    await flushPromises();
    const medelementMeta = wrapper.get(
      '[data-test="calendar-appointment-medelement-meta"]'
    );
    expect(medelementMeta.attributes('data-sync-state')).toBe('synced');
    expect(medelementMeta.find('svg').exists()).toBe(false);
    expect(medelementMeta.text()).toContain(
      'SCHEDULING.MEDELEMENT.SYNC_STATUS.SYNCED'
    );
    expect(medelementMeta.text()).not.toContain('me-902');

    const customFieldsSections = wrapper.findAllComponents(
      CrmCustomFieldsSection
    );
    expect(customFieldsSections).toHaveLength(1);
    expect(customFieldsSections[0].props('layout')).toBe('rows');
    expect(customFieldsSections[0].props('title')).toBe('');

    const receptionCodeInput = wrapper.get(
      'input[data-field-key="medelement_reception_code"]'
    );
    expect(receptionCodeInput.element.value).toBe('me-902');
    expect(receptionCodeInput.element.disabled).toBe(true);
    await receptionCodeInput.setValue('tampered-code');
    expect(
      store.form.customAttributes.medelement_reception_code
    ).toBeUndefined();

    const commentTextarea = wrapper.get(
      'textarea[data-label="SCHEDULING.APPOINTMENT_FORM.COMMENT"]'
    );
    expect(
      receptionCodeInput.element.compareDocumentPosition(
        commentTextarea.element
      )
    ).toBe(Node.DOCUMENT_POSITION_FOLLOWING);
    expect(
      wrapper.find('[data-test="calendar-selected-patient-card"]').exists()
    ).toBe(false);
    expect(wrapper.find('[data-test="calendar-patient-search"]').exists()).toBe(
      false
    );
    expect(
      wrapper
        .find('button[data-label="SCHEDULING.PATIENT_CONTEXT.OPEN_DIALOG"]')
        .exists()
    ).toBe(false);

    const saveButton = wrapper.get(
      'button[data-label="SCHEDULING.GENERAL.SAVE"]'
    );
    expect(saveButton.element.disabled).toBe(true);
    await commentTextarea.setValue('Внутренняя заметка по приёму');
    SchedulingAppointmentsAPI.update.mockResolvedValueOnce({
      data: {
        payload: {
          id: 502,
          account_id: 74,
          contact_id: 42,
          client_first_name: 'Client',
          client_comment: 'Внутренняя заметка по приёму',
          resource_id: 3,
          starts_at: slot.startsAt,
          ends_at: slot.endsAt,
          source: 'medelement',
          medelement_reception_code: 'me-902',
          provider_confirmation_status: 'succeeded',
        },
      },
    });
    expect(
      wrapper.get('select[data-label="SCHEDULING.APPOINTMENT_FORM.RESOURCE"]')
        .element.disabled
    ).toBe(true);
    expect(
      wrapper.get('select[data-label="SCHEDULING.APPOINTMENT_FORM.STATUS"]')
        .element.disabled
    ).toBe(true);
    expect(
      wrapper.get(
        'input[data-label="SCHEDULING.APPOINTMENT_FORM.SERVICE_AMOUNT"]'
      ).element.disabled
    ).toBe(true);

    await saveButton.trigger('click');
    await flushPromises();
    expect(SchedulingAppointmentsAPI.update).toHaveBeenCalledWith(502, {
      client_comment: 'Внутренняя заметка по приёму',
      custom_attributes: {},
    });

    store.openEdit({
      id: 502,
      accountId: 74,
      contactId: 42,
      clientFirstName: 'Client',
      resourceId: 3,
      startsAt: slot.startsAt,
      endsAt: slot.endsAt,
      source: 'medelement',
      medelementReceptionCode: 'me-902',
      providerConfirmationStatus: 'succeeded',
      customAttributes: { medelement_cabinet_code: 'cab-1' },
    });
    await flushPromises();
    store.updateField('startsAt', '2026-10-10T11:00');
    await flushPromises();
    SchedulingAppointmentsAPI.update.mockResolvedValueOnce({
      data: {
        payload: {
          id: 502,
          account_id: 74,
          contact_id: 42,
          client_first_name: 'Client',
          resource_id: 3,
          starts_at: slot.startsAt,
          ends_at: slot.endsAt,
          source: 'medelement',
          medelement_reception_code: 'me-902',
          provider_confirmation_status: 'succeeded',
          custom_attributes: { medelement_cabinet_code: 'cab-1' },
        },
      },
    });
    SchedulingProviderCommandsAPI.list.mockResolvedValueOnce({
      data: { payload: [] },
    });
    SchedulingProviderCommandsAPI.create.mockResolvedValueOnce({
      data: {
        payload: {
          id: 901,
          status: 'succeeded',
          operation: 'move_reception',
        },
      },
    });
    await saveButton.trigger('click');
    await flushPromises();
    expect(SchedulingProviderCommandsAPI.create).toHaveBeenCalledWith(
      expect.objectContaining({
        appointment_id: 502,
        company_cabinet_code: 'cab-1',
        desired_starts_at: '2026-10-10T06:00:00.000Z',
        desired_ends_at: '2026-10-10T06:30:00.000Z',
        operation: 'move_reception',
        provider: 'medelement',
      })
    );

    store.openEdit({
      id: 503,
      accountId: 74,
      contactId: 42,
      clientFirstName: 'Client',
      resourceId: 3,
      startsAt: slot.startsAt,
      endsAt: slot.endsAt,
      status: 'cancelled',
      externalRef: null,
      providerConfirmationStatus: 'not_requested',
      customAttributes: {
        medelement_local_cancellation: { reception_code: 'me-903' },
      },
    });
    await flushPromises();
    const cancelledMeta = wrapper.get(
      '[data-test="calendar-appointment-medelement-meta"]'
    );
    expect(cancelledMeta.attributes('data-sync-state')).toBe('warning');
    expect(cancelledMeta.find('svg').exists()).toBe(false);
    expect(
      wrapper.get('input[data-field-key="medelement_reception_code"]').element
        .value
    ).toBe('me-903');
  });

  it('keeps dismiss available during submit and preserves a subsequently opened form', async () => {
    const { store } = await mountPage();
    const pending = deferred();
    SchedulingAppointmentsAPI.create.mockReturnValueOnce(pending.promise);
    await wrapper
      .get('.modal-mask button[data-label="SCHEDULING.GENERAL.CREATE"]')
      .trigger('click');
    const dismiss = wrapper.get('.modal-mask button[data-icon="i-lucide-x"]');
    expect(dismiss.element.disabled).toBe(false);
    await dismiss.trigger('click');
    await flushPromises();
    expect(store.isOpen).toBe(false);
    expect(store.ui.isSaving).toBe(false);
    await vi.waitFor(
      () => expect(wrapper.find('.modal-mask').exists()).toBe(false),
      { timeout: 1000, interval: 20 }
    );
    const nextSlot = {
      ...slot,
      startsAt: '2026-10-11T05:00:00Z',
      endsAt: '2026-10-11T05:30:00Z',
    };
    const grid = wrapper.findComponent({ name: 'SchedulingCalendarGrid' });
    // eslint-disable-next-line vue/custom-event-name-casing -- Preserve the existing calendar grid event contract.
    grid.vm.$emit('create-appointment', nextSlot);
    await flushPromises();
    store.updateField('clientFirstName', 'Other');
    const freshForm = JSON.parse(JSON.stringify(store.form));
    pending.resolve({ data: { payload: { id: 501, contact_id: 42 } } });
    await flushPromises();
    expect(store.isOpen).toBe(true);
    expect(store.form).toEqual(freshForm);
    expect(store.form.clientFirstName).toBe('Other');
    expect(mocks.calendar.syncAppointment).not.toHaveBeenCalled();
    expect(mocks.alert).not.toHaveBeenCalled();
    expect(SchedulingAppointmentsAPI.create).toHaveBeenCalledOnce();
  });

  it.each([360, 486, 620, 1280])(
    'shows the selected patient card and change search at %s px',
    async width => {
      window.innerWidth = width;
      ContactsAPI.show.mockResolvedValue({
        data: {
          payload: {
            thumbnail: '/fake-patient-avatar.png',
            contact_inboxes: [{ inbox: { id: 1, name: 'WhatsApp' } }],
          },
        },
      });
      const { store } = await mountPage();
      mocks.router.push.mockImplementationOnce(target => {
        if (target?.params?.appointmentId) {
          mocks.route.params.appointmentId = String(
            target.params.appointmentId
          );
        }
      });
      const grid = wrapper.findComponent({ name: 'SchedulingCalendarGrid' });
      // eslint-disable-next-line vue/custom-event-name-casing -- Preserve the existing calendar grid event contract.
      grid.vm.$emit('select-appointment', {
        id: 505,
        accountId: 74,
        contactId: 42,
        clientFirstName: 'Client',
        clientLastName: 'Patient',
        clientPhone: '+77001234567',
        clientIdentifier: '840209500123',
        clientBirthDate: '1984-02-09',
        clientComment: 'Follow-up check',
        resourceId: 3,
        startsAt: slot.startsAt,
        endsAt: slot.endsAt,
        status: 'confirmed',
      });
      await flushPromises();

      expect(
        wrapper.find('[data-test="calendar-appointment-compact-view"]').exists()
      ).toBe(false);
      expect(wrapper.find('.modal-mask').exists()).toBe(false);
      expect(
        wrapper.get(
          'textarea[data-label="SCHEDULING.APPOINTMENT_FORM.COMMENT"]'
        ).element.value
      ).toBe('Follow-up check');
      expect(
        wrapper.find('[data-test="calendar-selected-patient-card"]').exists()
      ).toBe(false);
      expect(
        wrapper.get('[data-test="appointment-patient-name"]').text()
      ).toContain('Client Patient');
      expect(
        wrapper.get('[data-test="appointment-patient-summary"]').text()
      ).toContain('•••• 0123');
      expect(
        wrapper.get('[data-test="appointment-patient-summary"]').text()
      ).not.toContain('840209500123');
      const actions = wrapper.get('[data-test="appointment-header-actions"]');
      const patient = wrapper.get('[data-test="appointment-header-patient"]');
      expect(actions.element.nextElementSibling).toBe(patient.element);
      expect(
        actions.find('[data-test="appointment-more-actions"]').exists()
      ).toBe(true);
      expect(
        wrapper.get('[data-test="appointment-patient-name"]').classes()
      ).toContain('line-clamp-2');
      expect(
        wrapper
          .findComponent(SchedulingContactPhoneEditor)
          .props('inlineSummary')
      ).toBe(true);
      expect(
        wrapper.get('[data-test="appointment-patient-summary"]').text()
      ).not.toContain('SCHEDULING.CONTACT.PHONE');
      expect(
        wrapper
          .find(
            'input[data-label^="SCHEDULING.APPOINTMENT_FORM.CLIENT_FIRST_NAME"]'
          )
          .exists()
      ).toBe(false);
      await wrapper
        .get('[data-test="appointment-more-actions"]')
        .trigger('click');
      const changePatientBtn = wrapper.get(
        '[data-test="appointment-change-patient"]'
      );
      await changePatientBtn.trigger('click');
      await flushPromises();
      expect(
        wrapper.find('[data-test="calendar-patient-search"]').exists()
      ).toBe(true);
      expect(
        wrapper.find('[data-test="calendar-selected-patient-card"]').exists()
      ).toBe(false);
      expect(
        wrapper
          .find(
            'input[data-label^="SCHEDULING.APPOINTMENT_FORM.CLIENT_FIRST_NAME"]'
          )
          .exists()
      ).toBe(false);
      const patientSearch = wrapper
        .findAllComponents(SelectStub)
        .find(
          field =>
            field.attributes('aria-label') ===
            'SCHEDULING.CONTACT.SELECT_ACTION'
        );
      patientSearch.vm.$emit('create');
      await flushPromises();
      expect(store.form.contactId).toBe('');
      expect(
        wrapper
          .find(
            'input[data-label^="SCHEDULING.APPOINTMENT_FORM.CLIENT_FIRST_NAME"]'
          )
          .exists()
      ).toBe(true);
      expect(mocks.router.push).toHaveBeenCalledWith({
        name: 'scheduling_appointment_show',
        params: { accountId: '74', appointmentId: 505 },
        query: {},
      });
    }
  );

  it('loads a dedicated appointment page by route param with an inline conversation panel and returns to the calendar on close', async () => {
    mocks.route = reactive({
      params: { accountId: '74', appointmentId: '505' },
      query: {},
    });
    SchedulingAppointmentsAPI.show.mockResolvedValueOnce({
      data: {
        payload: {
          id: 505,
          account_id: 74,
          contact_id: 42,
          conversation_id: 777,
          conversation_display_id: 88,
          client_first_name: 'Client',
          client_last_name: 'Patient',
          client_phone: '+77001234567',
          client_comment: 'Dedicated page comment',
          resource_id: 3,
          starts_at: slot.startsAt,
          ends_at: slot.endsAt,
          status: 'confirmed',
        },
      },
    });

    const pinia = createPinia();
    const vuex = createStore({
      getters: { getCurrentUser: () => ({ id: 9 }) },
    });
    setActivePinia(pinia);
    wrapper = mount(SchedulingCalendarPage, {
      global: {
        plugins: [pinia, vuex],
        stubs,
        mocks: { $t: key => key },
      },
    });
    await flushPromises();

    expect(SchedulingAppointmentsAPI.show).toHaveBeenCalledWith(505);
    expect(mocks.calendar.fetchCalendar).not.toHaveBeenCalled();
    expect(wrapper.find('.modal-mask').exists()).toBe(false);
    expect(
      wrapper.find('[data-testid="scheduling-appointment-card"]').exists()
    ).toBe(true);
    expect(
      wrapper.get('textarea[data-label="SCHEDULING.APPOINTMENT_FORM.COMMENT"]')
        .element.value
    ).toBe('Dedicated page comment');

    const chatPanel = wrapper.findComponent({
      name: 'CrmDealConversationPanel',
    });
    expect(chatPanel.exists()).toBe(true);
    expect(chatPanel.props('inline')).toBe(true);
    expect(chatPanel.props('visible')).toBe(true);
    expect(chatPanel.props('conversationDisplayId')).toBe('88');

    await wrapper
      .get('button[data-label="SCHEDULING.GENERAL.BACK"]')
      .trigger('click');
    expect(mocks.router.push).toHaveBeenCalledWith({
      name: 'scheduling_calendar',
      params: { accountId: '74' },
      query: {},
    });
  });

  it('resets the appointment form on unmount and never renders an existing appointment in the popup modal when returning to the calendar', async () => {
    mocks.route = reactive({
      params: { accountId: '74', appointmentId: '505' },
      query: {},
    });
    SchedulingAppointmentsAPI.show.mockResolvedValueOnce({
      data: {
        payload: {
          id: 505,
          account_id: 74,
          contact_id: 42,
          client_first_name: 'Client',
          client_last_name: 'Patient',
          client_phone: '+77001234567',
          resource_id: 3,
          starts_at: slot.startsAt,
          ends_at: slot.endsAt,
          status: 'confirmed',
        },
      },
    });

    const pinia = createPinia();
    const vuex = createStore({
      getters: { getCurrentUser: () => ({ id: 9 }) },
    });
    setActivePinia(pinia);
    wrapper = mount(SchedulingCalendarPage, {
      global: {
        plugins: [pinia, vuex],
        stubs,
        mocks: { $t: key => key },
      },
    });
    await flushPromises();

    const store = useSchedulingAppointmentFormStore();
    expect(store.isOpen).toBe(true);
    expect(store.mode).toBe('edit');

    // Simulate navigating away to another section (e.g. Deals) and back to Calendar
    wrapper.unmount();
    expect(store.isOpen).toBe(false);
    expect(store.recordId).toBeNull();

    mocks.route = reactive({
      params: { accountId: '74' },
      query: {},
    });
    wrapper = mount(SchedulingCalendarPage, {
      global: {
        plugins: [pinia, vuex],
        stubs,
        mocks: { $t: key => key },
      },
    });
    await flushPromises();

    expect(store.isOpen).toBe(false);
    expect(wrapper.find('.modal-mask').exists()).toBe(false);
    expect(
      wrapper.find('[data-testid="scheduling-appointment-card"]').exists()
    ).toBe(false);
  });

  it('removes desktop specialist dropdown, shows top-right gear button for admins, and navigates to unified settings', async () => {
    const pinia = createPinia();
    setActivePinia(pinia);
    const vuex = createStore({
      getters: {
        getCurrentUser: () => ({
          id: 9,
          accounts: [
            { id: 74, role: 'administrator', permissions: ['administrator'] },
          ],
        }),
      },
    });
    wrapper = mount(SchedulingCalendarPage, {
      global: {
        plugins: [pinia, vuex],
        stubs: {
          ...stubs,
          SchedulingToolbar: {
            template:
              '<div><div data-testid="desktop-actions"><slot name="actions" /></div><div data-testid="mobile-filters"><slot name="mobile-filters" /></div></div>',
          },
        },
        mocks: { $t: key => key },
      },
    });
    await flushPromises();

    // Desktop actions must NOT contain SchedulingResourceFilter dropdown
    expect(
      wrapper
        .get('[data-testid="desktop-actions"]')
        .findComponent({ name: 'SchedulingResourceFilter' })
        .exists()
    ).toBe(false);

    // Mobile fallback MUST retain SchedulingResourceFilter with singleSelect
    const mobileFilter = wrapper
      .get('[data-testid="mobile-filters"]')
      .findComponent({ name: 'SchedulingResourceFilter' });
    expect(mobileFilter.exists()).toBe(true);
    expect(mobileFilter.props('singleSelect')).toBe(true);

    // Top-right settings gear opens unified Settings & Notifications route
    const settingsBtn = wrapper.get(
      '[data-testid="scheduling-settings-button"]'
    );
    await settingsBtn.trigger('click');
    expect(mocks.router.push).toHaveBeenCalledWith({
      name: 'scheduling_settings_index',
      params: { accountId: '74' },
    });
  });

  it('hides settings gear button and sidebar admin controls for non-admin agents', async () => {
    const pinia = createPinia();
    setActivePinia(pinia);
    const vuex = createStore({
      getters: {
        getCurrentUser: () => ({
          id: 9,
          accounts: [{ id: 74, role: 'agent', permissions: ['agent'] }],
        }),
      },
    });
    wrapper = mount(SchedulingCalendarPage, {
      global: {
        plugins: [pinia, vuex],
        stubs: {
          ...stubs,
          SchedulingToolbar: {
            template: '<div><slot name="actions" /></div>',
          },
        },
        mocks: { $t: key => key },
      },
    });
    await flushPromises();

    expect(
      wrapper.find('[data-testid="scheduling-settings-button"]').exists()
    ).toBe(false);
    expect(wrapper.find('[data-testid="add-specialist-button"]').exists()).toBe(
      false
    );
  });

  it('defaults to first active specialist on open, switches specialists with URL resourceId sync, keeps selection on repeat click, and opens editor without switching specialist', async () => {
    const secondDoctor = {
      id: 4,
      active: true,
      name: 'Second Doctor',
      customAttributes: {},
    };
    const archivedDoctor = {
      id: 5,
      active: false,
      name: 'Archived Doctor',
      customAttributes: {},
    };
    mocks.references.resources = [resource, secondDoctor, archivedDoctor];
    mocks.calendar.selectedResourceIds = [];
    mocks.calendar.setSelectedResources.mockImplementation(ids => {
      mocks.calendar.selectedResourceIds = [...ids];
    });
    mocks.router.replace.mockImplementation(({ query }) => {
      mocks.route.query = { ...(query || {}) };
    });

    const pinia = createPinia();
    setActivePinia(pinia);
    const vuex = createStore({
      getters: {
        getCurrentUser: () => ({
          id: 9,
          accounts: [
            { id: 74, role: 'administrator', permissions: ['administrator'] },
          ],
        }),
      },
    });
    wrapper = mount(SchedulingCalendarPage, {
      global: {
        plugins: [pinia, vuex],
        stubs,
        mocks: { $t: key => key },
      },
    });
    await flushPromises();

    // Automatically selects first active specialist (id=3) on open
    expect(mocks.calendar.selectedResourceIds).toEqual([3]);
    expect(mocks.router.replace).toHaveBeenCalledWith({
      query: { resourceId: '3' },
    });

    const sidebar = wrapper.findComponent({
      name: 'SchedulingSpecialistsSidebar',
    });
    expect(sidebar.find('[data-testid="all-specialists-item"]').exists()).toBe(
      false
    );
    const filterButtons = sidebar.findAll(
      '[data-testid="specialist-filter-button"]'
    );

    // Repeat click on already-selected specialist keeps it selected (no "All specialists" reset)
    await filterButtons[0].trigger('click');
    await flushPromises();
    expect(mocks.calendar.selectedResourceIds).toEqual([3]);

    // Clicking edit icon on second specialist opens editor drawer WITHOUT switching selection
    const editButtons = sidebar.findAll(
      '[data-testid="edit-specialist-button"]'
    );
    await editButtons[1].trigger('click');
    await flushPromises();
    const drawer = wrapper.findComponent({
      name: 'SchedulingSpecialistEditorDrawer',
    });
    expect(drawer.props('modelValue')).toBe(true);
    expect(drawer.props('resource')).toEqual(secondDoctor);
    expect(mocks.calendar.selectedResourceIds).toEqual([3]);

    // 1-click switches to Second Doctor (id=4) and updates query resourceId
    await filterButtons[1].trigger('click');
    await flushPromises();
    expect(mocks.calendar.selectedResourceIds).toEqual([4]);
    expect(mocks.router.replace).toHaveBeenLastCalledWith({
      query: { resourceId: '4' },
    });

    // Restoring archived specialist calls saveResource({ id: 5, active: true }) and refreshes calendar
    const fetchCallsBeforeRestore =
      mocks.calendar.fetchCalendar.mock.calls.length;
    sidebar.vm.$emit('restoreSpecialist', archivedDoctor);
    await flushPromises();
    expect(mocks.references.saveResource).toHaveBeenCalledWith(
      {
        id: 5,
        active: true,
      },
      expect.objectContaining({
        isCurrent: expect.any(Function),
        workspaceId: '74',
      })
    );
    expect(mocks.calendar.fetchCalendar.mock.calls.length).toBeGreaterThan(
      fetchCallsBeforeRestore
    );
  });

  it('hydrates specialist filter from URL ?resourceId query on page load', async () => {
    mocks.route.query.resourceId = '3';
    mocks.calendar.selectedResourceIds = [];
    mocks.calendar.setSelectedResources.mockImplementation(ids => {
      mocks.calendar.selectedResourceIds = [...ids];
    });
    await mountPage();
    expect(mocks.calendar.setSelectedResources).toHaveBeenCalledWith([3]);
  });

  it('closes the open specialist editor drawer immediately when switching workspace', async () => {
    mocks.references.resources = [resource];
    const pinia = createPinia();
    setActivePinia(pinia);
    const vuex = createStore({
      getters: {
        getCurrentUser: () => ({
          id: 9,
          accounts: [
            { id: 74, role: 'administrator', permissions: ['administrator'] },
            { id: 75, role: 'administrator', permissions: ['administrator'] },
          ],
        }),
      },
    });
    wrapper = mount(SchedulingCalendarPage, {
      global: {
        plugins: [pinia, vuex],
        stubs,
        mocks: { $t: key => key },
      },
    });
    await flushPromises();

    const sidebar = wrapper.findComponent({
      name: 'SchedulingSpecialistsSidebar',
    });
    await sidebar
      .get('[data-testid="edit-specialist-button"]')
      .trigger('click');
    await flushPromises();

    const drawer = wrapper.findComponent({
      name: 'SchedulingSpecialistEditorDrawer',
    });
    expect(drawer.props('modelValue')).toBe(true);
    expect(drawer.props('resource')).toEqual(resource);

    // Switch workspace in-app
    mocks.route.params.accountId = '75';
    await flushPromises();

    expect(drawer.props('modelValue')).toBe(false);
    expect(drawer.props('resource')).toBeNull();
  });

  it('prevents a stale restore from leaking an old workspace specialist into the new workspace list', async () => {
    const workspaceAArchived = {
      id: 50,
      active: false,
      name: 'Old Workspace Archived',
      custom_attributes: {},
    };
    const workspaceBActive = {
      id: 751,
      active: true,
      name: 'New Workspace Doctor',
      custom_attributes: {},
    };

    let resolveOldRestore;
    SchedulingResourcesAPI.get
      .mockResolvedValueOnce({ data: { payload: [workspaceAArchived] } })
      .mockResolvedValueOnce({ data: { payload: [workspaceBActive] } });
    SchedulingResourcesAPI.update.mockReturnValueOnce(
      new Promise(resolve => {
        resolveOldRestore = resolve;
      })
    );

    const pinia = createPinia();
    setActivePinia(pinia);
    const { useSchedulingReferencesStore } = await vi.importActual(
      'dashboard/stores/scheduling/references'
    );
    mocks.references = useSchedulingReferencesStore();
    vi.spyOn(mocks.references, 'loadServices').mockResolvedValue([]);

    const vuex = createStore({
      getters: {
        getCurrentUser: () => ({
          id: 9,
          accounts: [
            { id: 74, role: 'administrator', permissions: ['administrator'] },
            { id: 75, role: 'administrator', permissions: ['administrator'] },
          ],
        }),
      },
    });
    wrapper = mount(SchedulingCalendarPage, {
      global: {
        plugins: [pinia, vuex],
        stubs,
        mocks: { $t: key => key },
      },
    });
    await flushPromises();

    const sidebar = wrapper.findComponent({
      name: 'SchedulingSpecialistsSidebar',
    });
    expect(sidebar.props('archivedResources').map(item => item.id)).toEqual([
      50,
    ]);

    // Trigger restore in workspace 74 (in flight)
    sidebar.vm.$emit(
      'restoreSpecialist',
      sidebar.props('archivedResources')[0]
    );
    await flushPromises();

    // Switch to workspace 75 and wait for workspace 75 resources to load
    mocks.route.params.accountId = '75';
    await flushPromises();
    expect(mocks.references.resources.map(item => item.id)).toEqual([751]);

    // Stale restore from workspace 74 resolves AFTER workspace 75 loaded
    resolveOldRestore({
      data: { payload: { ...workspaceAArchived, active: true } },
    });
    await flushPromises();

    expect(mocks.references.resources.map(item => item.id)).toEqual([751]);
    expect(sidebar.props('activeResources').map(item => item.id)).toEqual([
      751,
    ]);
    expect(mocks.alert).not.toHaveBeenCalledWith(
      'SCHEDULING.SIDEBAR.RESTORE_SUCCESS'
    );
  });

  it('handles rapid specialist switch before async router.replace finishes without snapping back to the previous specialist', async () => {
    const secondDoctor = {
      id: 4,
      active: true,
      name: 'Second Doctor',
      customAttributes: {},
    };
    const thirdDoctor = {
      id: 6,
      active: true,
      name: 'Third Doctor',
      customAttributes: {},
    };
    mocks.references.resources = [resource, secondDoctor, thirdDoctor];
    mocks.calendar.selectedResourceIds = [3];
    mocks.route.query = { resourceId: '3' };
    mocks.calendar.setSelectedResources.mockImplementation(ids => {
      mocks.calendar.selectedResourceIds = [...ids];
    });

    const pendingNavigations = [];
    mocks.router.replace.mockImplementation(
      ({ query }) =>
        new Promise(resolve => {
          pendingNavigations.push(() => {
            mocks.route.query = { ...(query || {}) };
            resolve();
          });
        })
    );

    await mountPage();
    const sidebar = wrapper.findComponent({
      name: 'SchedulingSpecialistsSidebar',
    });
    const specialistButtons = sidebar.findAll(
      '[data-testid="specialist-filter-button"]'
    );

    // Click 1: switch to specialist 4 (router.replace is still pending)
    await specialistButtons[1].trigger('click');
    expect(mocks.calendar.selectedResourceIds).toEqual([4]);
    expect(pendingNavigations).toHaveLength(1);

    // Rapid Click 2: switch to specialist 6 BEFORE first router.replace commits
    await specialistButtons[2].trigger('click');
    expect(mocks.calendar.selectedResourceIds).toEqual([6]);
    expect(pendingNavigations).toHaveLength(2);

    // Even when the first navigation commits first, specialist 6 must stay selected
    pendingNavigations[0]();
    await flushPromises();
    expect(mocks.calendar.selectedResourceIds).toEqual([6]);

    // Second navigation settles URL to specialist 6
    pendingNavigations[1]();
    await flushPromises();
    expect(mocks.calendar.selectedResourceIds).toEqual([6]);
    expect(mocks.route.query.resourceId).toBe('6');
  });

  it('replaces ?resourceId=invalid with the first active specialist on load and supports ?specialist_id deep links', async () => {
    const secondDoctor = {
      id: 4,
      active: true,
      name: 'Second Doctor',
      customAttributes: {},
    };
    mocks.references.resources = [resource, secondDoctor];
    mocks.route.query = { resourceId: 'invalid', date: '2026-11-03' };
    mocks.calendar.selectedResourceIds = [];
    mocks.calendar.setSelectedResources.mockImplementation(ids => {
      mocks.calendar.selectedResourceIds = [...ids];
    });
    mocks.router.replace.mockImplementation(({ query }) => {
      mocks.route.query = { ...(query || {}) };
    });

    await mountPage();
    expect(mocks.calendar.selectedResourceIds).toEqual([3]);
    expect(mocks.route.query).toEqual({
      date: '2026-11-03',
      resourceId: '3',
    });

    // Deep-link via ?specialist_id=4 selects specialist 4 and canonicalizes URL
    mocks.route.query = { specialist_id: '4', date: '2026-11-03' };
    await flushPromises();
    expect(mocks.calendar.selectedResourceIds).toEqual([4]);
    expect(mocks.route.query).toEqual({
      date: '2026-11-03',
      resourceId: '4',
    });
  });

  it('selects an explicit archived specialist ID placed in the URL after load and falls back to active only for unknown IDs', async () => {
    const archivedDoctor = {
      id: 5,
      active: false,
      name: 'Archived Doctor',
      customAttributes: {},
    };
    mocks.references.resources = [resource, archivedDoctor];
    mocks.calendar.selectedResourceIds = [3];
    mocks.calendar.setSelectedResources.mockImplementation(ids => {
      mocks.calendar.selectedResourceIds = [...ids];
    });
    mocks.router.replace.mockImplementation(({ query }) => {
      mocks.route.query = { ...(query || {}) };
    });

    await mountPage();
    expect(mocks.calendar.selectedResourceIds).toEqual([3]);
    expect(mocks.route.query.resourceId).toBe('3');

    // Navigate to explicit archived specialist ID after load -> respects archived specialist 5
    mocks.route.query = { specialist_id: '5' };
    await flushPromises();

    expect(mocks.calendar.selectedResourceIds).toEqual([5]);
    expect(mocks.route.query.resourceId).toBe('5');

    // Navigate to nonexistent specialist ID -> falls back to first active specialist 3
    mocks.route.query = { resourceId: '999' };
    await flushPromises();

    expect(mocks.calendar.selectedResourceIds).toEqual([3]);
    expect(mocks.route.query.resourceId).toBe('3');
  });

  it('normalizes legacy multi-select saved preferences to the first active specialist and syncs URL', async () => {
    const secondDoctor = {
      id: 4,
      active: true,
      name: 'Second Doctor',
      customAttributes: {},
    };
    mocks.references.resources = [resource, secondDoctor];
    mocks.calendar.selectedResourceIds = [3, 4];
    mocks.calendar.setSelectedResources.mockImplementation(ids => {
      mocks.calendar.selectedResourceIds = [...ids];
    });
    mocks.router.replace.mockImplementation(({ query }) => {
      mocks.route.query = { ...(query || {}) };
    });

    await mountPage();
    expect(mocks.calendar.selectedResourceIds).toEqual([3]);
    expect(mocks.route.query.resourceId).toBe('3');
  });

  it('respects explicit archived ?resourceId=109 on load even when active specialist 101 also exists', async () => {
    const savedActiveDoctor = {
      id: 101,
      active: true,
      name: 'Saved Active Doctor',
      customAttributes: {},
    };
    const archivedDoctor = {
      id: 109,
      active: false,
      name: 'Archived Doctor',
      customAttributes: {},
    };
    mocks.references.resources = [savedActiveDoctor, archivedDoctor];
    mocks.calendar.selectedResourceIds = [101];
    mocks.calendar.setSelectedResources.mockImplementation(ids => {
      mocks.calendar.selectedResourceIds = [...ids];
    });
    mocks.route.query = { resourceId: '109', date: '2026-11-03' };
    mocks.router.replace.mockImplementation(({ query }) => {
      mocks.route.query = { ...(query || {}) };
    });

    await mountPage();

    expect(mocks.calendar.selectedResourceIds).toEqual([109]);
    expect(mocks.route.query).toEqual({
      date: '2026-11-03',
      resourceId: '109',
    });
  });

  it('waits for delayed fetchCalendar response on ?action=new before opening form with resolved specialist', async () => {
    mocks.references.resources = [resource];
    mocks.calendar.selectedResourceIds = [];
    mocks.calendar.visibleResources = [];
    mocks.calendar.setSelectedResources.mockImplementation(ids => {
      mocks.calendar.selectedResourceIds = [...ids];
    });
    mocks.route.query = { action: 'new' };
    mocks.router.replace.mockImplementation(({ query }) => {
      mocks.route.query = { ...(query || {}) };
    });

    let resolveCalendarFetch;
    mocks.calendar.fetchCalendar.mockImplementationOnce(
      () =>
        new Promise(resolve => {
          resolveCalendarFetch = resolve;
        })
    );

    const pinia = createPinia();
    const vuex = createStore({
      getters: { getCurrentUser: () => ({ id: 9 }) },
    });
    setActivePinia(pinia);
    wrapper = mount(SchedulingCalendarPage, {
      global: {
        plugins: [pinia, vuex],
        stubs,
        mocks: { $t: key => key },
      },
    });
    await flushPromises();

    const formStore = useSchedulingAppointmentFormStore();

    // Default resourceId query sync happened, but calendar has not responded yet -> form MUST stay closed
    expect(mocks.route.query).toEqual({ action: 'new', resourceId: '3' });
    expect(formStore.isOpen).toBe(false);

    // Populate calendar payload and resolve delayed fetchCalendar
    mocks.calendar.visibleResources = [resource];
    resolveCalendarFetch();
    await flushPromises();

    expect(formStore.isOpen).toBe(true);
    expect(formStore.form.resourceId).toBe(3);
    expect(mocks.route.query).toEqual({ resourceId: '3' });
  });

  it('falls back to the first inactive specialist when 0 active specialists exist, and to safe empty state when 0 specialists exist', async () => {
    const firstInactive = {
      id: 201,
      active: false,
      name: 'Inactive One',
      customAttributes: {},
    };
    const secondInactive = {
      id: 202,
      active: false,
      name: 'Inactive Two',
      customAttributes: {},
    };
    mocks.references.resources = [firstInactive, secondInactive];
    mocks.calendar.selectedResourceIds = [];
    mocks.calendar.setSelectedResources.mockImplementation(ids => {
      mocks.calendar.selectedResourceIds = [...ids];
    });
    mocks.router.replace.mockImplementation(({ query }) => {
      mocks.route.query = { ...(query || {}) };
    });

    await mountPage();

    expect(mocks.calendar.selectedResourceIds).toEqual([201]);
    expect(mocks.route.query.resourceId).toBe('201');
    const grid = wrapper.findComponent({ name: 'SchedulingCalendarGrid' });
    expect(grid.props('resources').map(item => item.id)).toEqual([201]);

    // When all specialists disappear, falls back gracefully to safe empty state
    mocks.references.resources = [];
    const editorDrawer = wrapper.findComponent({
      name: 'SchedulingSpecialistEditorDrawer',
    });
    editorDrawer.vm.$emit('deleted');
    await flushPromises();

    expect(mocks.calendar.selectedResourceIds).toEqual([]);
    expect(mocks.route.query.resourceId).toBeUndefined();
    expect(grid.props('resources')).toEqual([]);
    expect(grid.props('emptyMessage')).toBe('SCHEDULING.CALENDAR.NO_RESOURCES');
  });

  it('falls back to the first active specialist when the currently selected specialist is archived/removed', async () => {
    const secondDoctor = {
      id: 4,
      active: true,
      name: 'Second Doctor',
      customAttributes: {},
    };
    mocks.references.resources = [resource, secondDoctor];
    mocks.calendar.selectedResourceIds = [4];
    mocks.calendar.setSelectedResources.mockImplementation(ids => {
      mocks.calendar.selectedResourceIds = [...ids];
    });
    mocks.router.replace.mockImplementation(({ query }) => {
      mocks.route.query = { ...(query || {}) };
    });

    await mountPage();
    expect(mocks.calendar.selectedResourceIds).toEqual([4]);

    // Specialist 4 becomes inactive -> refreshAfterSpecialistChange falls back to active specialist 3
    mocks.references.resources = [resource, { ...secondDoctor, active: false }];
    const editorDrawer = wrapper.findComponent({
      name: 'SchedulingSpecialistEditorDrawer',
    });
    editorDrawer.vm.$emit('saved');
    await flushPromises();

    expect(mocks.calendar.selectedResourceIds).toEqual([3]);
    expect(mocks.route.query.resourceId).toBe('3');
  });

  it('keeps newly clicked specialist 102 when delayed restore settles before pending router navigation finishes', async () => {
    const doctor101 = {
      id: 101,
      active: true,
      name: 'Doctor 101',
      customAttributes: {},
    };
    const doctor102 = {
      id: 102,
      active: true,
      name: 'Doctor 102',
      customAttributes: {},
    };
    const archived109 = {
      id: 109,
      active: false,
      name: 'Archived 109',
      customAttributes: {},
    };

    mocks.references.resources = [doctor101, doctor102, archived109];
    mocks.calendar.selectedResourceIds = [101];
    mocks.calendar.setSelectedResources.mockImplementation(ids => {
      mocks.calendar.selectedResourceIds = [...ids];
    });
    mocks.route.query = { resourceId: '101' };

    let resolveRestore;
    mocks.references.saveResource.mockImplementationOnce(
      () =>
        new Promise(resolve => {
          resolveRestore = resolve;
        })
    );

    const pendingNavigations = [];
    mocks.router.replace.mockImplementation(
      ({ query }) =>
        new Promise(resolve => {
          pendingNavigations.push(() => {
            mocks.route.query = { ...(query || {}) };
            resolve();
          });
        })
    );

    const pinia = createPinia();
    setActivePinia(pinia);
    const vuex = createStore({
      getters: {
        getCurrentUser: () => ({
          id: 9,
          accounts: [
            { id: 74, role: 'administrator', permissions: ['administrator'] },
          ],
        }),
      },
    });
    wrapper = mount(SchedulingCalendarPage, {
      global: {
        plugins: [pinia, vuex],
        stubs,
        mocks: { $t: key => key },
      },
    });
    await flushPromises();
    expect(mocks.calendar.selectedResourceIds).toEqual([101]);
    expect(mocks.route.query.resourceId).toBe('101');

    const sidebar = wrapper.findComponent({
      name: 'SchedulingSpecialistsSidebar',
    });

    // Trigger restore of archived 109 (remains in-flight)
    sidebar.vm.$emit('restoreSpecialist', archived109);
    await flushPromises();

    // User clicks specialist 102 while router navigation is still pending
    const filterButtons = sidebar.findAll(
      '[data-testid="specialist-filter-button"]'
    );
    await filterButtons[1].trigger('click');
    await flushPromises();

    expect(mocks.calendar.selectedResourceIds).toEqual([102]);
    expect(pendingNavigations).toHaveLength(1);
    expect(mocks.route.query.resourceId).toBe('101');

    // Delayed restore settles BEFORE router finishes navigating to 102
    mocks.references.resources = [
      doctor101,
      doctor102,
      { ...archived109, active: true },
    ];
    resolveRestore({ ...archived109, active: true });
    await flushPromises();

    // Filter must stay on 102 and must not issue a rollback navigation to 101
    expect(mocks.calendar.selectedResourceIds).toEqual([102]);
    expect(pendingNavigations).toHaveLength(1);

    // Pending router navigation to 102 resolves
    pendingNavigations[0]();
    await flushPromises();

    expect(mocks.calendar.selectedResourceIds).toEqual([102]);
    expect(mocks.route.query.resourceId).toBe('102');
  });

  it('waits for specialist 102 fetch when navigating to ?action=new&resourceId=102 over loaded specialist 101 grid (M2a)', async () => {
    const doctor101 = {
      id: 101,
      active: true,
      name: 'Doctor 101',
      slotDurationMin: 30,
      customAttributes: {},
    };
    const doctor102 = {
      id: 102,
      active: true,
      name: 'Doctor 102',
      slotDurationMin: 30,
      customAttributes: {},
    };
    const slot102 = {
      resourceId: 102,
      startsAt: '2099-12-01T10:00:00.000Z',
      endsAt: '2099-12-01T10:30:00.000Z',
    };

    mocks.references.resources = [doctor101, doctor102];
    mocks.calendar.selectedResourceIds = [];
    mocks.calendar.visibleResources = [doctor101];
    mocks.calendar.slots = [];
    mocks.calendar.setSelectedResources.mockImplementation(ids => {
      mocks.calendar.selectedResourceIds = [...ids];
    });
    mocks.router.replace.mockImplementation(({ query }) => {
      mocks.route.query = { ...(query || {}) };
    });

    const pinia = createPinia();
    const vuex = createStore({
      getters: { getCurrentUser: () => ({ id: 9 }) },
    });
    setActivePinia(pinia);
    wrapper = mount(SchedulingCalendarPage, {
      global: {
        plugins: [pinia, vuex],
        stubs,
        mocks: { $t: key => key },
      },
    });
    await flushPromises();

    expect(mocks.calendar.selectedResourceIds).toEqual([101]);
    const formStore = useSchedulingAppointmentFormStore();
    expect(formStore.isOpen).toBe(false);

    // Next fetch (for specialist 102) stays pending while route switches to ?action=new&resourceId=102
    let resolve102Fetch;
    mocks.calendar.fetchCalendar.mockImplementationOnce(
      () =>
        new Promise(resolve => {
          resolve102Fetch = resolve;
        })
    );
    // Simulate real store visibleResources becoming empty once selectedResourceIds switches to 102 before payload arrives
    mocks.calendar.setSelectedResources.mockImplementation(ids => {
      mocks.calendar.selectedResourceIds = [...ids];
      mocks.calendar.visibleResources = mocks.calendar.visibleResources.filter(
        item => ids.includes(item.id)
      );
    });

    mocks.route.query = { action: 'new', resourceId: '102' };
    await flushPromises();

    // While specialist 102 fetch is still pending, form MUST remain closed and action=new preserved
    expect(mocks.calendar.selectedResourceIds).toEqual([102]);
    expect(formStore.isOpen).toBe(false);
    expect(mocks.route.query).toEqual({ action: 'new', resourceId: '102' });

    // Once specialist 102 fetch resolves with its payload, form opens with specialist 102 and its slot
    mocks.calendar.visibleResources = [doctor102];
    mocks.calendar.slots = [slot102];
    resolve102Fetch();
    await flushPromises();

    expect(formStore.isOpen).toBe(true);
    expect(formStore.form.resourceId).toBe(102);
    expect(mocks.route.query).toEqual({ resourceId: '102' });
  });

  it('opens form for specialist 102 when switching specialists while initial ?action=new&resourceId=101 fetch is still in flight (M2b)', async () => {
    const doctor101 = {
      id: 101,
      active: true,
      name: 'Doctor 101',
      slotDurationMin: 30,
      customAttributes: {},
    };
    const doctor102 = {
      id: 102,
      active: true,
      name: 'Doctor 102',
      slotDurationMin: 30,
      customAttributes: {},
    };
    const slot102 = {
      resourceId: 102,
      startsAt: '2099-12-02T09:00:00.000Z',
      endsAt: '2099-12-02T09:30:00.000Z',
    };

    mocks.references.resources = [doctor101, doctor102];
    mocks.calendar.selectedResourceIds = [];
    mocks.calendar.visibleResources = [];
    mocks.calendar.slots = [];
    mocks.calendar.setSelectedResources.mockImplementation(ids => {
      mocks.calendar.selectedResourceIds = [...ids];
    });
    mocks.route.query = { action: 'new', resourceId: '101' };
    mocks.router.replace.mockImplementation(({ query }) => {
      mocks.route.query = { ...(query || {}) };
    });

    const pendingFetches = [];
    mocks.calendar.fetchCalendar.mockImplementation(
      () =>
        new Promise(resolve => {
          pendingFetches.push(resolve);
        })
    );

    const pinia = createPinia();
    const vuex = createStore({
      getters: { getCurrentUser: () => ({ id: 9 }) },
    });
    setActivePinia(pinia);
    wrapper = mount(SchedulingCalendarPage, {
      global: {
        plugins: [pinia, vuex],
        stubs,
        mocks: { $t: key => key },
      },
    });
    await flushPromises();

    const formStore = useSchedulingAppointmentFormStore();
    expect(pendingFetches).toHaveLength(1);
    expect(mocks.calendar.selectedResourceIds).toEqual([101]);
    expect(formStore.isOpen).toBe(false);

    // Operator switches to specialist 102 while specialist 101 fetch is still in flight
    const sidebar = wrapper.findComponent({
      name: 'SchedulingSpecialistsSidebar',
    });
    sidebar.vm.$emit('toggleSpecialist', 102);
    await flushPromises();

    expect(pendingFetches).toHaveLength(2);
    expect(mocks.calendar.selectedResourceIds).toEqual([102]);
    expect(mocks.route.query).toEqual({ action: 'new', resourceId: '102' });
    expect(formStore.isOpen).toBe(false);

    // First fetch (specialist 101) resolves -> stale, form MUST stay closed
    mocks.calendar.visibleResources = [doctor101];
    pendingFetches[0]();
    await flushPromises();

    expect(formStore.isOpen).toBe(false);
    expect(mocks.route.query).toEqual({ action: 'new', resourceId: '102' });

    // Latest fetch (specialist 102) resolves -> form opens with specialist 102
    mocks.calendar.visibleResources = [doctor102];
    mocks.calendar.slots = [slot102];
    pendingFetches[1]();
    await flushPromises();

    expect(formStore.isOpen).toBe(true);
    expect(formStore.form.resourceId).toBe(102);
    expect(mocks.route.query).toEqual({ resourceId: '102' });
  });

  it('opens form once retry succeeds after initial ?action=new calendar fetch fails (M2c)', async () => {
    const doctor101 = {
      id: 101,
      active: true,
      name: 'Doctor 101',
      slotDurationMin: 30,
      customAttributes: {},
    };
    const slot101 = {
      resourceId: 101,
      startsAt: '2099-12-03T11:00:00.000Z',
      endsAt: '2099-12-03T11:30:00.000Z',
    };

    mocks.references.resources = [doctor101];
    mocks.calendar.selectedResourceIds = [];
    mocks.calendar.visibleResources = [];
    mocks.calendar.slots = [];
    mocks.calendar.setSelectedResources.mockImplementation(ids => {
      mocks.calendar.selectedResourceIds = [...ids];
    });
    mocks.route.query = { action: 'new', resourceId: '101' };
    mocks.router.replace.mockImplementation(({ query }) => {
      mocks.route.query = { ...(query || {}) };
    });

    mocks.calendar.fetchCalendar
      .mockImplementationOnce(() => {
        mocks.calendar.ui.error = 'Network error';
        return Promise.reject(new Error('Network error'));
      })
      .mockImplementationOnce(() => {
        mocks.calendar.ui.error = null;
        mocks.calendar.visibleResources = [doctor101];
        mocks.calendar.slots = [slot101];
        return Promise.resolve();
      });

    const pinia = createPinia();
    const vuex = createStore({
      getters: { getCurrentUser: () => ({ id: 9 }) },
    });
    setActivePinia(pinia);
    wrapper = mount(SchedulingCalendarPage, {
      global: {
        plugins: [pinia, vuex],
        stubs,
        mocks: { $t: key => key },
      },
    });
    await flushPromises();

    const formStore = useSchedulingAppointmentFormStore();
    expect(mocks.calendar.ui.error).toBe('Network error');
    expect(formStore.isOpen).toBe(false);
    expect(mocks.route.query).toEqual({ action: 'new', resourceId: '101' });

    // User clicks Retry on SchedulingErrorState -> succeeds -> form opens with specialist 101
    const errorState = wrapper.findComponent({ name: 'SchedulingErrorState' });
    expect(errorState.exists()).toBe(true);
    errorState.vm.$emit('retry');
    await flushPromises();

    expect(mocks.calendar.ui.error).toBeNull();
    expect(formStore.isOpen).toBe(true);
    expect(formStore.form.resourceId).toBe(101);
    expect(mocks.route.query).toEqual({ resourceId: '101' });
  });

  it('supersedes in-flight ?action=new contact prefill when a newer create link arrives and ignores stale response or error (M4)', async () => {
    const doctor101 = {
      id: 101,
      active: true,
      name: 'Doctor 101',
      slotDurationMin: 30,
      customAttributes: {},
    };

    mocks.references.resources = [doctor101];
    mocks.calendar.selectedResourceIds = [101];
    mocks.calendar.visibleResources = [doctor101];
    mocks.calendar.slots = [];
    mocks.route.query = { resourceId: '101' };
    mocks.router.replace.mockImplementation(({ query }) => {
      mocks.route.query = { ...(query || {}) };
    });

    const pendingContacts = {};
    SchedulingContactsAPI.get.mockImplementation(
      ({ contact_id: id }) =>
        new Promise((resolve, reject) => {
          pendingContacts[id] = { resolve, reject };
        })
    );

    const pinia = createPinia();
    const vuex = createStore({
      getters: { getCurrentUser: () => ({ id: 9 }) },
    });
    setActivePinia(pinia);
    wrapper = mount(SchedulingCalendarPage, {
      global: {
        plugins: [pinia, vuex],
        stubs,
        mocks: { $t: key => key },
      },
    });
    await flushPromises();

    const formStore = useSchedulingAppointmentFormStore();

    // Link #1: contactId=9001, conversationId=8001
    mocks.route.query = {
      action: 'new',
      resourceId: '101',
      contactId: '9001',
      conversationId: '8001',
    };
    await flushPromises();

    expect(formStore.isOpen).toBe(true);
    expect(formStore.form.conversationId).toBe(8001);

    // Link #2 arrives while 9001 is still in flight
    mocks.route.query = {
      action: 'new',
      resourceId: '101',
      contactId: '9002',
      conversationId: '8002',
    };
    await flushPromises();

    expect(
      SchedulingContactsAPI.get.mock.calls.map(([params]) => params.contact_id)
    ).toEqual([9001, 9002]);
    expect(formStore.form.contactId).toBe(9002);
    expect(formStore.form.conversationId).toBe(8002);

    // Resolve 9002 first
    pendingContacts[9002].resolve({
      data: {
        payload: [
          {
            id: 9002,
            first_name: 'Second',
            full_name: 'Second Contact',
            phone: '+77009002002',
          },
        ],
      },
    });
    await flushPromises();

    expect(formStore.selectedContact?.id).toBe(9002);
    expect(formStore.form.conversationId).toBe(8002);
    expect(mocks.route.query).toEqual({ resourceId: '101' });

    // Stale 9001 resolves after 9002 -> completely ignored
    pendingContacts[9001].resolve({
      data: {
        payload: [
          {
            id: 9001,
            first_name: 'First',
            full_name: 'First Contact',
            phone: '+77009001001',
          },
        ],
      },
    });
    await flushPromises();

    expect(formStore.selectedContact?.id).toBe(9002);
    expect(formStore.form.contactId).toBe(9002);
    expect(formStore.form.conversationId).toBe(8002);
    expect(formStore.form.clientPhone).toBe('+77009002002');
    expect(mocks.alert).not.toHaveBeenCalled();
  });
});

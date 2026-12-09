import { flushPromises, mount } from '@vue/test-utils';
import { createPinia, setActivePinia } from 'pinia';
import { defineComponent, h } from 'vue';
import { createI18n } from 'vue-i18n';
import {
  createMemoryHistory,
  createRouter,
  createWebHistory,
  isNavigationFailure,
  NavigationFailureType,
  RouterView,
} from 'vue-router';
import { createStore } from 'vuex';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

import AgentsAPI from 'dashboard/api/agents';
import SchedulingAppointmentsAPI from 'dashboard/api/scheduling/appointments';
import SchedulingCalendarAPI from 'dashboard/api/scheduling/calendar';
import SchedulingContactsAPI from 'dashboard/api/scheduling/contacts';
import SchedulingExceptionsAPI from 'dashboard/api/scheduling/exceptions';
import SchedulingProductsAPI from 'dashboard/api/scheduling/products';
import SchedulingResourcesAPI from 'dashboard/api/scheduling/resources';
import SchedulingServicesAPI from 'dashboard/api/scheduling/services';
import { useSchedulingAppointmentFormStore } from 'dashboard/stores/scheduling/appointmentForm';
import { useSchedulingCalendarStore } from 'dashboard/stores/scheduling/calendar';
import { useSchedulingReferencesStore } from 'dashboard/stores/scheduling/references';
import { CALENDAR_STORAGE_KEY } from '../constants';
import SchedulingCalendarPage from './SchedulingCalendarPage.vue';
import SchedulingExceptionsPage from './SchedulingExceptionsPage.vue';
import SchedulingProductsPage from './SchedulingProductsPage.vue';
import SchedulingResourcesPage from './SchedulingResourcesPage.vue';
import SchedulingServicesPage from './SchedulingServicesPage.vue';

const mocks = vi.hoisted(() => ({
  alert: vi.fn(),
}));

vi.mock('dashboard/composables', async importOriginal => ({
  ...(await importOriginal()),
  useAlert: mocks.alert,
}));

vi.mock('dashboard/composables/useAccount', () => ({
  useAccount: () => ({
    accountId: { value: 74 },
    currentAccount: {
      value: {
        id: 74,
        settings: {
          scheduling_company_enabled: false,
          timezone: 'Asia/Almaty',
        },
      },
    },
  }),
}));

vi.mock('dashboard/composables/useUISettings', async importOriginal => ({
  ...(await importOriginal()),
  useUISettings: () => ({ updateUISettings: vi.fn() }),
}));

vi.mock('dashboard/stores/crm/references', () => ({
  useCrmReferencesStore: () => ({
    appointmentFieldDefinitions: [],
    loadFieldDefinitions: vi.fn().mockResolvedValue([]),
  }),
}));

vi.mock('dashboard/api/agents', () => ({
  default: { get: vi.fn() },
}));

vi.mock('dashboard/api/scheduling/resources', () => ({
  default: {
    get: vi.fn(),
    create: vi.fn(),
    update: vi.fn(),
    delete: vi.fn(),
    getWorkRules: vi.fn(),
    updateWorkRules: vi.fn(),
    getBreakRules: vi.fn(),
    updateBreakRules: vi.fn(),
  },
}));

vi.mock('dashboard/api/scheduling/services', () => ({
  default: {
    get: vi.fn(),
    create: vi.fn(),
    update: vi.fn(),
    delete: vi.fn(),
  },
}));

vi.mock('dashboard/api/scheduling/products', () => ({
  default: {
    get: vi.fn(),
    create: vi.fn(),
    update: vi.fn(),
    delete: vi.fn(),
    getMoyskladStatus: vi.fn(),
    saveMoyskladConfig: vi.fn(),
    syncMoysklad: vi.fn(),
  },
}));

vi.mock('dashboard/api/scheduling/exceptions', () => ({
  default: {
    getHolidays: vi.fn(),
    createHoliday: vi.fn(),
    updateHoliday: vi.fn(),
    deleteHoliday: vi.fn(),
    getWorkdayOverrides: vi.fn(),
    createWorkdayOverride: vi.fn(),
    updateWorkdayOverride: vi.fn(),
    deleteWorkdayOverride: vi.fn(),
    getTimeOffs: vi.fn(),
    createTimeOff: vi.fn(),
    updateTimeOff: vi.fn(),
    deleteTimeOff: vi.fn(),
  },
}));

vi.mock('dashboard/api/scheduling/calendar', () => ({
  default: {
    show: vi.fn(),
  },
}));

vi.mock('dashboard/api/scheduling/contacts', () => ({
  default: {
    get: vi.fn(),
    create: vi.fn(),
    update: vi.fn(),
    patients: vi.fn(),
  },
}));

vi.mock('dashboard/api/scheduling/appointments', () => ({
  default: {
    getCalendar: vi.fn(),
    show: vi.fn(),
    create: vi.fn(),
    update: vi.fn(),
    cancel: vi.fn(),
    delete: vi.fn(),
  },
}));

const stubs = {
  AppointmentNotifications: true,
  Avatar: true,
  Button: {
    props: ['icon', 'label'],
    emits: ['click'],
    template:
      '<button type="button" :data-icon="icon" @click="$emit(\'click\')">{{ label }}</button>',
  },
  ComboBox: true,
  CrmCustomFieldsSection: true,
  Dialog: {
    template: '<div><slot /><slot name="footer" /></div>',
    methods: { close() {}, open() {} },
  },
  DropdownMenu: true,
  DsSegmented: true,
  DurationInput: true,
  Input: {
    inheritAttrs: false,
    props: ['modelValue', 'label', 'type'],
    emits: ['update:modelValue'],
    template:
      '<input :type="type || \'text\'" :aria-label="label" :value="modelValue" @input="$emit(\'update:modelValue\', $event.target.value)" />',
  },
  NextButton: true,
  OnClickOutside: { template: '<div><slot /></div>' },
  ProviderScheduleCard: true,
  ResourceServiceStatsList: true,
  SchedulingAppointmentCard: true,
  SchedulingAppointmentContactDialog: true,
  SchedulingAppointmentConversationPanel: true,
  SchedulingCalendarGrid: true,
  SchedulingCalendarView: true,
  SchedulingColorPicker: true,
  SchedulingContactPhoneEditor: true,
  SchedulingDateTimeField: {
    inheritAttrs: false,
    props: ['modelValue', 'label', 'type'],
    emits: ['update:modelValue'],
    template:
      '<input :type="type || \'text\'" :aria-label="label" :value="modelValue" @input="$emit(\'update:modelValue\', $event.target.value)" />',
  },
  SchedulingDrawer: {
    props: ['modelValue', 'title', 'confirmLabel'],
    emits: ['update:modelValue', 'close', 'confirm'],
    template:
      '<div v-if="modelValue" data-testid="scheduling-drawer"><slot /><slot name="footer" /><button v-if="confirmLabel" type="button" data-testid="drawer-confirm" @click="$emit(\'confirm\')">{{ confirmLabel }}</button></div>',
  },
  SchedulingDurationInput: true,
  SchedulingEmptyState: true,
  SchedulingErrorState: true,
  SchedulingFormFieldGroup: {
    template: '<div><slot name="headerActions" /><slot /></div>',
  },
  SchedulingMoneyInput: true,
  SchedulingPageHeader: { template: '<div><slot name="actions" /></div>' },
  SchedulingRecordTable: { template: '<div><slot /></div>' },
  SchedulingResourceFilter: true,
  SchedulingSelectField: {
    props: ['modelValue', 'options', 'placeholder'],
    emits: ['update:modelValue'],
    template:
      '<select data-testid="scheduling-select-field" :aria-label="placeholder" :value="modelValue" @change="$emit(\'update:modelValue\', $event.target.value)"><option v-for="option in options || []" :key="String(option.value)" :value="option.value">{{ option.label }}</option></select>',
  },
  SchedulingServiceSelectField: true,
  SchedulingSpecialistEditorDrawer: true,
  SchedulingToolbar: true,
  Spinner: true,
  Switch: true,
  TabBar: true,
  TextArea: true,
};

const RootApp = defineComponent({
  name: 'RootApp',
  render: () => h(RouterView),
});

const activeHistories = [];

const waitForCondition = async (predicate, attempts = 30) => {
  for (let attempt = 0; attempt < attempts; attempt += 1) {
    if (predicate()) return;
    // eslint-disable-next-line no-await-in-loop
    await new Promise(resolve => {
      setTimeout(resolve, 0);
    });
    // eslint-disable-next-line no-await-in-loop
    await flushPromises();
  }
};

const buildTestApp = async ({
  beforeEachGuard = null,
  historyMode = 'web',
  initialPath,
}) => {
  const pinia = createPinia();
  setActivePinia(pinia);

  const i18n = createI18n({
    legacy: false,
    locale: 'en',
    messages: { en: {} },
    missingWarn: false,
    fallbackWarn: false,
  });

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

  if (historyMode === 'web') {
    window.history.replaceState(null, '', initialPath);
  }
  const history =
    historyMode === 'web' ? createWebHistory() : createMemoryHistory();
  activeHistories.push(history);

  const router = createRouter({
    history,
    routes: [
      {
        path: '/app/accounts/:accountId/scheduling/calendar',
        name: 'scheduling_calendar',
        component: SchedulingCalendarPage,
      },
      {
        path: '/app/accounts/:accountId/scheduling/resources',
        name: 'scheduling_resources',
        component: SchedulingResourcesPage,
      },
      {
        path: '/app/accounts/:accountId/scheduling/services',
        name: 'scheduling_services',
        component: SchedulingServicesPage,
      },
      {
        path: '/app/accounts/:accountId/scheduling/products',
        name: 'scheduling_products',
        component: SchedulingProductsPage,
      },
      {
        path: '/app/accounts/:accountId/scheduling/exceptions',
        name: 'scheduling_exceptions',
        component: SchedulingExceptionsPage,
      },
    ],
  });

  if (beforeEachGuard) {
    router.beforeEach(beforeEachGuard);
  }

  await router.push(initialPath);
  await router.isReady();

  const wrapper = mount(RootApp, {
    global: {
      plugins: [pinia, vuex, i18n, router],
      stubs,
    },
  });
  await flushPromises();

  return {
    wrapper,
    router,
    referencesStore: useSchedulingReferencesStore(),
    calendarStore: useSchedulingCalendarStore(),
    formStore: useSchedulingAppointmentFormStore(),
  };
};

describe('Scheduling cross-page workspace isolation and real Vue Router navigation', () => {
  let activeWrapper = null;

  beforeEach(() => {
    vi.clearAllMocks();
    window.localStorage.clear();
    AgentsAPI.get.mockResolvedValue({ data: [] });
    SchedulingResourcesAPI.get.mockResolvedValue({ data: { payload: [] } });
    SchedulingServicesAPI.get.mockResolvedValue({ data: { payload: [] } });
    SchedulingProductsAPI.get.mockResolvedValue({ data: { payload: [] } });
    SchedulingExceptionsAPI.getHolidays.mockResolvedValue({
      data: { payload: [] },
    });
    SchedulingExceptionsAPI.getWorkdayOverrides.mockResolvedValue({
      data: { payload: [] },
    });
    SchedulingExceptionsAPI.getTimeOffs.mockResolvedValue({
      data: { payload: [] },
    });
    SchedulingContactsAPI.get.mockResolvedValue({ data: { payload: [] } });
    SchedulingCalendarAPI.show.mockResolvedValue({
      data: {
        payload: {
          appointments: [],
          blocked_slots: [],
          holidays: [],
          resources: [],
          workday_overrides: [],
          time_offs: [],
        },
      },
    });
    SchedulingAppointmentsAPI.getCalendar.mockResolvedValue({
      data: { payload: { appointments: [], resources: [] } },
    });
  });

  afterEach(() => {
    activeWrapper?.unmount();
    activeWrapper = null;
    activeHistories.splice(0).forEach(history => history.destroy());
    window.history.replaceState(null, '', '/');
    window.localStorage.clear();
  });

  it.each(['web', 'memory'])(
    'prevents a delayed restore from Calendar Workspace A from leaking into SchedulingResourcesPage Workspace B (%s history)',
    async historyMode => {
      const workspaceAArchived = {
        id: 50,
        active: false,
        name: 'Workspace A Archived Specialist',
        specialty: 'Therapist',
        custom_attributes: {},
      };
      const workspaceBActive = {
        id: 751,
        active: true,
        name: 'Workspace B Active Specialist',
        specialty: 'Cardiologist',
        custom_attributes: {},
      };

      let resolveWorkspaceARestore;
      SchedulingResourcesAPI.get
        .mockResolvedValueOnce({ data: { payload: [workspaceAArchived] } })
        .mockResolvedValueOnce({ data: { payload: [workspaceBActive] } });
      SchedulingResourcesAPI.update.mockReturnValueOnce(
        new Promise(resolve => {
          resolveWorkspaceARestore = resolve;
        })
      );

      const { wrapper, router, referencesStore } = await buildTestApp({
        historyMode,
        initialPath: '/app/accounts/74/scheduling/calendar',
      });
      activeWrapper = wrapper;

      const sidebar = wrapper.findComponent({
        name: 'SchedulingSpecialistsSidebar',
      });
      expect(sidebar.props('archivedResources').map(item => item.id)).toEqual([
        50,
      ]);

      // Start restoring Workspace A specialist (response delayed)
      sidebar.vm.$emit(
        'restoreSpecialist',
        sidebar.props('archivedResources')[0]
      );
      await flushPromises();

      // Navigate in-app to SchedulingResourcesPage of Workspace B
      await router.push('/app/accounts/75/scheduling/resources');
      await flushPromises();

      expect(referencesStore.activeWorkspaceId).toBe('75');
      expect(referencesStore.resources.map(item => item.id)).toEqual([751]);
      expect(wrapper.text()).toContain('Workspace B Active Specialist');
      expect(wrapper.text()).not.toContain('Workspace A Archived Specialist');

      // Delayed restore response from Workspace A settles AFTER Workspace B loaded
      resolveWorkspaceARestore({
        data: { payload: { ...workspaceAArchived, active: true } },
      });
      await flushPromises();

      // Store and rendered cards on Workspace B must contain ONLY Workspace B's specialist
      expect(referencesStore.resources.map(item => item.id)).toEqual([751]);
      expect(referencesStore.ui.isSaving).toBe(false);
      expect(wrapper.text()).toContain('Workspace B Active Specialist');
      expect(wrapper.text()).not.toContain('Workspace A Archived Specialist');
      expect(mocks.alert).not.toHaveBeenCalledWith(
        'SCHEDULING.SIDEBAR.RESTORE_SUCCESS'
      );
    }
  );

  it('keeps filter and real Vue Router URL on specialist 102 when delayed restore settles during a pending route transition', async () => {
    const doctor101 = {
      id: 101,
      active: true,
      name: 'Doctor 101',
      custom_attributes: {},
    };
    const doctor102 = {
      id: 102,
      active: true,
      name: 'Doctor 102',
      custom_attributes: {},
    };
    const archived109 = {
      id: 109,
      active: false,
      name: 'Archived 109',
      custom_attributes: {},
    };

    SchedulingResourcesAPI.get.mockResolvedValueOnce({
      data: { payload: [doctor101, doctor102, archived109] },
    });

    let resolveRestore;
    SchedulingResourcesAPI.update.mockReturnValueOnce(
      new Promise(resolve => {
        resolveRestore = resolve;
      })
    );

    const { wrapper, router, calendarStore } = await buildTestApp({
      historyMode: 'web',
      initialPath: '/app/accounts/74/scheduling/calendar?resourceId=101',
    });
    activeWrapper = wrapper;

    expect(calendarStore.selectedResourceIds).toEqual([101]);
    expect(router.currentRoute.value.query.resourceId).toBe('101');

    // Delay the real Vue Router navigation to resourceId=102
    let releaseNavigationTo102;
    const removeGuard = router.beforeEach(to => {
      if (to.query.resourceId === '102' && !releaseNavigationTo102) {
        return new Promise(resolve => {
          releaseNavigationTo102 = () => resolve(true);
        });
      }
      return true;
    });

    const sidebar = wrapper.findComponent({
      name: 'SchedulingSpecialistsSidebar',
    });

    // Trigger restore of archived 109 (in-flight)
    sidebar.vm.$emit(
      'restoreSpecialist',
      sidebar.props('archivedResources')[0]
    );
    await flushPromises();

    // Click specialist 102 while Vue Router transition to 102 is delayed
    const filterButtons = sidebar.findAll(
      '[data-testid="specialist-filter-button"]'
    );
    await filterButtons[1].trigger('click');
    await flushPromises();

    expect(calendarStore.selectedResourceIds).toEqual([102]);
    expect(router.currentRoute.value.query.resourceId).toBe('101');
    expect(typeof releaseNavigationTo102).toBe('function');

    // Restore settles BEFORE Vue Router finishes navigating to 102
    resolveRestore({
      data: { payload: { ...archived109, active: true } },
    });
    await flushPromises();

    expect(calendarStore.selectedResourceIds).toEqual([102]);

    // Release delayed Vue Router transition to 102
    removeGuard();
    releaseNavigationTo102();
    await flushPromises();

    expect(calendarStore.selectedResourceIds).toEqual([102]);
    expect(router.currentRoute.value.query.resourceId).toBe('102');
  });

  it('selects explicit inactive specialist 109 via ?resourceId=109 instead of overriding to saved active 101 in real Vue Router', async () => {
    const doctor101 = {
      id: 101,
      active: true,
      name: 'Doctor 101',
      custom_attributes: {},
    };
    const archived109 = {
      id: 109,
      active: false,
      name: 'Archived 109',
      custom_attributes: {},
    };

    // Persist active specialist 101 as saved user preference for account 74, user 9
    window.localStorage.setItem(
      `${CALENDAR_STORAGE_KEY}:74:9`,
      JSON.stringify({ selectedResourceIds: [101] })
    );

    SchedulingResourcesAPI.get.mockResolvedValueOnce({
      data: { payload: [doctor101, archived109] },
    });

    const { wrapper, router, calendarStore } = await buildTestApp({
      historyMode: 'web',
      initialPath:
        '/app/accounts/74/scheduling/calendar?resourceId=109&date=2026-11-03',
    });
    activeWrapper = wrapper;

    expect(calendarStore.selectedResourceIds).toEqual([109]);
    expect(router.currentRoute.value.query).toEqual({
      resourceId: '109',
      date: '2026-11-03',
    });
    expect(SchedulingCalendarAPI.show).toHaveBeenLastCalledWith(
      expect.objectContaining({ resource_ids: '109' })
    );
  });

  it('selects explicit inactive specialist 109 via ?specialist_id=109 when active 101 exists and canonicalizes URL in real Vue Router', async () => {
    const doctor101 = {
      id: 101,
      active: true,
      name: 'Doctor 101',
      custom_attributes: {},
    };
    const archived109 = {
      id: 109,
      active: false,
      name: 'Archived 109',
      custom_attributes: {},
    };

    SchedulingResourcesAPI.get.mockResolvedValueOnce({
      data: { payload: [doctor101, archived109] },
    });

    const { wrapper, router, calendarStore } = await buildTestApp({
      historyMode: 'web',
      initialPath:
        '/app/accounts/74/scheduling/calendar?specialist_id=109&date=2026-11-03',
    });
    activeWrapper = wrapper;

    expect(calendarStore.selectedResourceIds).toEqual([109]);
    expect(router.currentRoute.value.query).toEqual({
      resourceId: '109',
      date: '2026-11-03',
    });
    expect(SchedulingCalendarAPI.show).toHaveBeenLastCalledWith(
      expect.objectContaining({ resource_ids: '109' })
    );
  });

  it('waits for delayed calendar response on ?action=new before opening appointment form and pre-fills resolved specialist', async () => {
    const doctor101 = {
      id: 101,
      active: true,
      name: 'Doctor 101',
      slot_duration_min: 30,
      custom_attributes: {},
    };
    const futureStartsAt = new Date(Date.now() + 60 * 60 * 1000).toISOString();
    const futureEndsAt = new Date(Date.now() + 90 * 60 * 1000).toISOString();

    SchedulingResourcesAPI.get.mockResolvedValueOnce({
      data: { payload: [doctor101] },
    });

    let resolveCalendar;
    SchedulingCalendarAPI.show.mockReturnValueOnce(
      new Promise(resolve => {
        resolveCalendar = resolve;
      })
    );

    const { wrapper, router, calendarStore, formStore } = await buildTestApp({
      historyMode: 'web',
      initialPath: '/app/accounts/74/scheduling/calendar?action=new',
    });
    activeWrapper = wrapper;

    // While calendar request is still pending, default resourceId sync must NOT open form prematurely
    expect(calendarStore.selectedResourceIds).toEqual([101]);
    expect(router.currentRoute.value.query).toEqual({
      action: 'new',
      resourceId: '101',
    });
    expect(formStore.isOpen).toBe(false);

    // Resolve delayed calendar response -> form opens with resolved specialist & slot time
    resolveCalendar({
      data: {
        payload: {
          resources: [doctor101],
          appointments: [],
          slots: [
            {
              resource_id: 101,
              starts_at: futureStartsAt,
              ends_at: futureEndsAt,
            },
          ],
          work_rules: [],
          break_rules: [],
          holidays: [],
          workday_overrides: [],
          time_offs: [],
        },
      },
    });
    await flushPromises();

    expect(formStore.isOpen).toBe(true);
    expect(formStore.form.resourceId).toBe(101);
    expect(router.currentRoute.value.query).toEqual({ resourceId: '101' });
  });

  it('opens the current workspace specialist form after navigation', async () => {
    const { wrapper, router } = await buildTestApp({
      historyMode: 'web',
      initialPath: '/app/accounts/74/scheduling/resources',
    });
    activeWrapper = wrapper;

    await router.push('/app/accounts/75/scheduling/resources');
    await flushPromises();
    await wrapper.find('button[data-icon="i-lucide-plus"]').trigger('click');
    await flushPromises();

    expect(wrapper.find('[data-testid="scheduling-drawer"]').exists()).toBe(
      true
    );
    expect(router.currentRoute.value.params.accountId).toBe('75');
    expect(AgentsAPI.get).not.toHaveBeenCalled();
  });

  it('clears moyskladStatus to initial disconnected state when switching from Products A to Calendar B or Products B', async () => {
    SchedulingProductsAPI.get.mockResolvedValueOnce({
      data: {
        payload: [{ id: 1, name: 'Product A', active: true }],
        meta: {
          moysklad: {
            connected: true,
            status: 'enabled',
            hook_id: 777,
            price_type_name: 'Опт',
            masked_token: 'ms_***',
            last_synced_at: '2026-12-01T10:00:00Z',
            last_sync_summary: { synced: 42 },
            synced_products_count: 42,
          },
        },
      },
    });

    const { wrapper, router, referencesStore } = await buildTestApp({
      historyMode: 'web',
      initialPath: '/app/accounts/74/scheduling/products',
    });
    activeWrapper = wrapper;

    expect(referencesStore.moyskladStatus).toMatchObject({
      connected: true,
      status: 'enabled',
      hookId: 777,
      syncedProductsCount: 42,
    });

    // Switch from Products A to Calendar B
    await router.push('/app/accounts/75/scheduling/calendar');
    await flushPromises();

    expect(referencesStore.products).toEqual([]);
    expect(referencesStore.moyskladStatus).toEqual({
      connected: false,
      status: 'disabled',
      hookId: null,
      priceTypeName: 'Цена продажи',
      maskedToken: null,
      lastSyncedAt: null,
      lastSyncSummary: null,
      syncedProductsCount: 0,
    });

    // Load Products A again, then switch directly to Products B (without meta.moysklad)
    SchedulingProductsAPI.get
      .mockResolvedValueOnce({
        data: {
          payload: [{ id: 3, name: 'Product A2', active: true }],
          meta: {
            moysklad: {
              connected: true,
              status: 'enabled',
              hook_id: 888,
              synced_products_count: 15,
            },
          },
        },
      })
      .mockResolvedValueOnce({
        data: {
          payload: [{ id: 2, name: 'Product B', active: true }],
        },
      });
    await router.push('/app/accounts/74/scheduling/products');
    await flushPromises();
    expect(referencesStore.moyskladStatus.connected).toBe(true);
    expect(referencesStore.moyskladStatus.hookId).toBe(888);

    await router.push('/app/accounts/75/scheduling/products');
    await flushPromises();
    expect(referencesStore.moyskladStatus).toEqual({
      connected: false,
      status: 'disabled',
      hookId: null,
      priceTypeName: 'Цена продажи',
      maskedToken: null,
      lastSyncedAt: null,
      lastSyncSummary: null,
      syncedProductsCount: 0,
    });
  });

  it('closes draft form on workspace switch and ignores delayed save settlement from Services A after opening Services B form', async () => {
    let resolveServiceASave;
    SchedulingServicesAPI.create.mockReturnValueOnce(
      new Promise(resolve => {
        resolveServiceASave = resolve;
      })
    );

    const { wrapper, router, referencesStore } = await buildTestApp({
      historyMode: 'web',
      initialPath: '/app/accounts/74/scheduling/services',
    });
    activeWrapper = wrapper;

    // Open draft form in Services A and start delayed save
    await wrapper.find('button[data-icon="i-lucide-plus"]').trigger('click');
    await flushPromises();
    const nameInputA = wrapper.find(
      'input[aria-label="SCHEDULING.SERVICES.NAME"]'
    );
    await nameInputA.setValue('Service Draft A');
    await wrapper.find('[data-testid="drawer-confirm"]').trigger('click');
    await flushPromises();

    // Switch in-app to Services B: draft A must close immediately
    await router.push('/app/accounts/75/scheduling/services');
    await flushPromises();
    expect(wrapper.find('[data-testid="scheduling-drawer"]').exists()).toBe(
      false
    );

    // Open fresh form in Services B: draft A text must not remain
    await wrapper.find('button[data-icon="i-lucide-plus"]').trigger('click');
    await flushPromises();
    const nameInputB = wrapper.find(
      'input[aria-label="SCHEDULING.SERVICES.NAME"]'
    );
    expect(nameInputB.element.value).toBe('');
    await nameInputB.setValue('Service Draft B');

    // Delayed save from Services A resolves AFTER form B opened
    resolveServiceASave({
      data: { payload: { id: 901, name: 'Service Draft A', active: true } },
    });
    await flushPromises();

    // Form B stays open with draft B intact, no stale record added, no Saved toast
    expect(wrapper.find('[data-testid="scheduling-drawer"]').exists()).toBe(
      true
    );
    expect(
      wrapper.find('input[aria-label="SCHEDULING.SERVICES.NAME"]').element.value
    ).toBe('Service Draft B');
    expect(referencesStore.services).toEqual([]);
    expect(mocks.alert).not.toHaveBeenCalledWith(
      'SCHEDULING.SERVICES.SUCCESS_SAVE'
    );
  });

  it('closes draft form on workspace switch and ignores delayed save settlement from Products A after opening Products B form', async () => {
    let resolveProductASave;
    SchedulingProductsAPI.create.mockReturnValueOnce(
      new Promise(resolve => {
        resolveProductASave = resolve;
      })
    );

    const { wrapper, router, referencesStore } = await buildTestApp({
      historyMode: 'web',
      initialPath: '/app/accounts/74/scheduling/products',
    });
    activeWrapper = wrapper;

    // Open draft form in Products A and start delayed save
    await wrapper.find('button[data-icon="i-lucide-plus"]').trigger('click');
    await flushPromises();
    await wrapper
      .find('input[aria-label="SCHEDULING.PRODUCTS.NAME"]')
      .setValue('Product Draft A');
    const saveButtonA = wrapper
      .findAll('[data-testid="scheduling-drawer"] button')
      .find(btn => btn.text() === 'SCHEDULING.GENERAL.SAVE');
    await saveButtonA.trigger('click');
    await flushPromises();

    // Switch in-app to Products B: draft A must close immediately
    await router.push('/app/accounts/75/scheduling/products');
    await flushPromises();
    expect(wrapper.find('[data-testid="scheduling-drawer"]').exists()).toBe(
      false
    );

    // Open fresh form in Products B: draft A text must not remain
    await wrapper.find('button[data-icon="i-lucide-plus"]').trigger('click');
    await flushPromises();
    const nameInputB = wrapper.find(
      'input[aria-label="SCHEDULING.PRODUCTS.NAME"]'
    );
    expect(nameInputB.element.value).toBe('');
    await nameInputB.setValue('Product Draft B');

    // Delayed save from Products A resolves AFTER form B opened
    resolveProductASave({
      data: { payload: { id: 902, name: 'Product Draft A', active: true } },
    });
    await flushPromises();

    // Form B stays open with draft B intact, no stale record added, no Saved toast
    expect(wrapper.find('[data-testid="scheduling-drawer"]').exists()).toBe(
      true
    );
    expect(
      wrapper.find('input[aria-label="SCHEDULING.PRODUCTS.NAME"]').element.value
    ).toBe('Product Draft B');
    expect(referencesStore.products).toEqual([]);
    expect(mocks.alert).not.toHaveBeenCalledWith(
      'SCHEDULING.PRODUCTS.SUCCESS_SAVE'
    );
  });

  it('closes draft form on workspace switch and ignores delayed save settlement from Exceptions A after opening Exceptions B form', async () => {
    let resolveExceptionASave;
    SchedulingExceptionsAPI.createWorkdayOverride.mockReturnValueOnce(
      new Promise(resolve => {
        resolveExceptionASave = resolve;
      })
    );

    const { wrapper, router, referencesStore } = await buildTestApp({
      historyMode: 'web',
      initialPath: '/app/accounts/74/scheduling/exceptions',
    });
    activeWrapper = wrapper;

    // Open draft form in Exceptions A and start delayed save
    await wrapper.find('button[data-icon="i-lucide-plus"]').trigger('click');
    await flushPromises();
    await wrapper
      .find('input[aria-label="SCHEDULING.GENERAL.DATE"]')
      .setValue('2026-12-10');
    await wrapper.find('[data-testid="drawer-confirm"]').trigger('click');
    await flushPromises();

    // Switch in-app to Exceptions B: draft A must close immediately
    await router.push('/app/accounts/75/scheduling/exceptions');
    await flushPromises();
    expect(wrapper.find('[data-testid="scheduling-drawer"]').exists()).toBe(
      false
    );

    // Open fresh form in Exceptions B: draft A date must not remain
    await wrapper.find('button[data-icon="i-lucide-plus"]').trigger('click');
    await flushPromises();
    const dateInputB = wrapper.find(
      'input[aria-label="SCHEDULING.GENERAL.DATE"]'
    );
    expect(dateInputB.element.value).toBe('');
    await dateInputB.setValue('2026-12-20');

    // Delayed save from Exceptions A resolves AFTER form B opened
    resolveExceptionASave({
      data: { payload: { id: 903, date: '2026-12-10', resource_id: 1 } },
    });
    await flushPromises();

    // Form B stays open with draft B intact, no stale record added, no Saved toast
    expect(wrapper.find('[data-testid="scheduling-drawer"]').exists()).toBe(
      true
    );
    expect(
      wrapper.find('input[aria-label="SCHEDULING.GENERAL.DATE"]').element.value
    ).toBe('2026-12-20');
    expect(referencesStore.workdayOverrides).toEqual([]);
    expect(mocks.alert).not.toHaveBeenCalledWith(
      'SCHEDULING.EXCEPTIONS.SUCCESS_SAVE'
    );
  });

  it('waits for direct store refresh after month-view status mutation before opening ?action=new&resourceId=102 (M2)', async () => {
    const doctor101 = {
      id: 101,
      active: true,
      name: 'Doctor 101',
      slot_duration_min: 30,
      custom_attributes: {},
    };
    const doctor102 = {
      id: 102,
      active: true,
      name: 'Doctor 102',
      slot_duration_min: 30,
      custom_attributes: {},
    };
    const appointment101 = {
      id: 501,
      resource_id: 101,
      status: 'scheduled',
      starts_at: '2099-12-01T09:00:00.000Z',
      ends_at: '2099-12-01T09:30:00.000Z',
    };

    window.localStorage.setItem(
      `${CALENDAR_STORAGE_KEY}:74:9`,
      JSON.stringify({
        currentView: 'month',
        selectedResourceIds: [101],
      })
    );

    SchedulingResourcesAPI.get.mockResolvedValueOnce({
      data: { payload: [doctor101, doctor102] },
    });

    let resolveStatusUpdate;
    SchedulingAppointmentsAPI.update.mockReturnValueOnce(
      new Promise(resolve => {
        resolveStatusUpdate = resolve;
      })
    );

    const pendingCalendar102 = [];
    SchedulingCalendarAPI.show
      .mockResolvedValueOnce({
        data: {
          payload: {
            resources: [doctor101],
            appointments: [appointment101],
            slots: [],
            work_rules: [],
            break_rules: [],
            holidays: [],
            workday_overrides: [],
            time_offs: [],
          },
        },
      })
      .mockImplementation(
        () =>
          new Promise(resolve => {
            pendingCalendar102.push(resolve);
          })
      );

    const { wrapper, router, calendarStore, formStore } = await buildTestApp({
      historyMode: 'web',
      initialPath: '/app/accounts/74/scheduling/calendar?resourceId=101',
    });
    activeWrapper = wrapper;

    expect(calendarStore.currentView).toBe('month');
    expect(calendarStore.selectedResourceIds).toEqual([101]);
    expect(calendarStore.isCurrentContextLoaded).toBe(true);

    // Start month-view status mutation on specialist 101's appointment.
    const grid = wrapper.findComponent({ name: 'SchedulingCalendarGrid' });
    grid.vm.$emit('changeStatus', {
      appointment: { id: 501, resourceId: 101, status: 'scheduled' },
      status: 'confirmed',
    });
    await flushPromises();
    expect(SchedulingAppointmentsAPI.update).toHaveBeenCalledWith(501, {
      status: 'confirmed',
    });

    // While status mutation is still pending, navigate to ?action=new&resourceId=102 (triggers fetch #1 for 102).
    await router.push(
      '/app/accounts/74/scheduling/calendar?action=new&resourceId=102'
    );
    await flushPromises();

    expect(pendingCalendar102).toHaveLength(1);
    expect(calendarStore.selectedResourceIds).toEqual([102]);
    expect(calendarStore.ui.isLoading).toBe(true);
    expect(formStore.isOpen).toBe(false);
    expect(router.currentRoute.value.query).toEqual({
      action: 'new',
      resourceId: '102',
    });

    // Status mutation resolves -> month view triggers direct calendarStore.refresh() (fetch #2 for 102).
    resolveStatusUpdate({
      data: {
        payload: {
          ...appointment101,
          status: 'confirmed',
        },
      },
    });
    await flushPromises();

    expect(pendingCalendar102).toHaveLength(2);
    expect(calendarStore.ui.isLoading).toBe(true);
    expect(formStore.isOpen).toBe(false);

    // Fetch #1 for 102 resolves while fetch #2 is still in flight -> must NOT open form prematurely or strip action=new.
    pendingCalendar102[0]({
      data: {
        payload: {
          resources: [doctor102],
          appointments: [],
          slots: [],
          work_rules: [],
          break_rules: [],
          holidays: [],
          workday_overrides: [],
          time_offs: [],
        },
      },
    });
    await flushPromises();

    expect(calendarStore.ui.isLoading).toBe(true);
    expect(formStore.isOpen).toBe(false);
    expect(router.currentRoute.value.query).toEqual({
      action: 'new',
      resourceId: '102',
    });

    // Fetch #2 (direct store refresh) resolves -> form opens with specialist 102 and cleans up action=new.
    pendingCalendar102[1]({
      data: {
        payload: {
          resources: [doctor102],
          appointments: [],
          slots: [],
          work_rules: [],
          break_rules: [],
          holidays: [],
          workday_overrides: [],
          time_offs: [],
        },
      },
    });
    await flushPromises();

    expect(calendarStore.ui.isLoading).toBe(false);
    expect(formStore.isOpen).toBe(true);
    expect(formStore.form.resourceId).toBe(102);
    expect(router.currentRoute.value.query).toEqual({ resourceId: '102' });
  });

  it('supersedes in-flight ?action=new contact prefill when a newer create link arrives and ignores stale responses (M4)', async () => {
    const doctor101 = {
      id: 101,
      active: true,
      name: 'Doctor 101',
      slot_duration_min: 30,
      custom_attributes: {},
    };

    SchedulingResourcesAPI.get.mockResolvedValueOnce({
      data: { payload: [doctor101] },
    });
    SchedulingCalendarAPI.show.mockResolvedValueOnce({
      data: {
        payload: {
          resources: [doctor101],
          appointments: [],
          slots: [],
          work_rules: [],
          break_rules: [],
          holidays: [],
          workday_overrides: [],
          time_offs: [],
        },
      },
    });

    const pendingContacts = {};
    SchedulingContactsAPI.get.mockImplementation(({ contact_id: id }) => {
      return new Promise(resolve => {
        pendingContacts[id] = resolve;
      });
    });

    const { wrapper, router, formStore } = await buildTestApp({
      historyMode: 'web',
      initialPath: '/app/accounts/74/scheduling/calendar?resourceId=101',
    });
    activeWrapper = wrapper;

    // Link #1 starts loading contact 9001 with conversation 8001.
    await router.push(
      '/app/accounts/74/scheduling/calendar?action=new&resourceId=101&contactId=9001&conversationId=8001'
    );
    await flushPromises();

    expect(SchedulingContactsAPI.get).toHaveBeenCalledWith({
      contact_id: 9001,
      limit: 1,
    });
    expect(formStore.isOpen).toBe(true);
    expect(formStore.form.conversationId).toBe(8001);

    // While 9001 is in flight, Link #2 arrives with contact 9002 and conversation 8002.
    await router.push(
      '/app/accounts/74/scheduling/calendar?action=new&resourceId=101&contactId=9002&conversationId=8002'
    );
    await flushPromises();

    expect(
      SchedulingContactsAPI.get.mock.calls.map(([params]) => params.contact_id)
    ).toEqual([9001, 9002]);
    expect(formStore.form.contactId).toBe(9002);
    expect(formStore.form.conversationId).toBe(8002);
    expect(formStore.ui.isLoadingContacts).toBe(true);
    expect(router.currentRoute.value.query).toEqual({ resourceId: '101' });

    // Link #2 (9002) resolves FIRST -> applies contact 9002 and cleans up URL params.
    pendingContacts[9002]({
      data: {
        payload: [
          {
            id: 9002,
            first_name: 'Second',
            full_name: 'Second Client',
            phone: '+77009002002',
          },
        ],
      },
    });
    await flushPromises();

    expect(formStore.form.contactId).toBe(9002);
    expect(formStore.form.conversationId).toBe(8002);
    expect(formStore.selectedContact?.id).toBe(9002);
    expect(router.currentRoute.value.query).toEqual({ resourceId: '101' });

    // Stale Link #1 (9001) resolves AFTER Link #2 -> must be ignored completely.
    pendingContacts[9001]({
      data: {
        payload: [
          {
            id: 9001,
            first_name: 'First',
            full_name: 'First Client',
            phone: '+77009001001',
          },
        ],
      },
    });
    await flushPromises();

    expect(formStore.form.contactId).toBe(9002);
    expect(formStore.form.conversationId).toBe(8002);
    expect(formStore.selectedContact?.id).toBe(9002);
    expect(formStore.form.clientPhone).toBe('+77009002002');
    expect(router.currentRoute.value.query).toEqual({ resourceId: '101' });
  });

  it('does not strip newer ?action=new URL params when superseded contact prefill resolves first (M4 reverse order)', async () => {
    const doctor101 = {
      id: 101,
      active: true,
      name: 'Doctor 101',
      slot_duration_min: 30,
      custom_attributes: {},
    };

    SchedulingResourcesAPI.get.mockResolvedValueOnce({
      data: { payload: [doctor101] },
    });
    SchedulingCalendarAPI.show.mockResolvedValueOnce({
      data: {
        payload: {
          resources: [doctor101],
          appointments: [],
          slots: [],
          work_rules: [],
          break_rules: [],
          holidays: [],
          workday_overrides: [],
          time_offs: [],
        },
      },
    });

    const pendingContacts = {};
    SchedulingContactsAPI.get.mockImplementation(({ contact_id: id }) => {
      return new Promise(resolve => {
        pendingContacts[id] = resolve;
      });
    });

    const { wrapper, router, formStore } = await buildTestApp({
      historyMode: 'web',
      initialPath: '/app/accounts/74/scheduling/calendar?resourceId=101',
    });
    activeWrapper = wrapper;

    await router.push(
      '/app/accounts/74/scheduling/calendar?action=new&resourceId=101&contactId=9001&conversationId=8001'
    );
    await flushPromises();

    await router.push(
      '/app/accounts/74/scheduling/calendar?action=new&resourceId=101&contactId=9002&conversationId=8002'
    );
    await flushPromises();

    // Superseded Link #1 (9001) resolves BEFORE Link #2 (9002).
    pendingContacts[9001]({
      data: {
        payload: [
          {
            id: 9001,
            first_name: 'First',
            full_name: 'First Client',
            phone: '+77009001001',
          },
        ],
      },
    });
    await flushPromises();

    // Must keep Link #2 form, loading state, and cleaned URL intact and never apply 9001.
    expect(formStore.form.contactId).toBe(9002);
    expect(formStore.form.conversationId).toBe(8002);
    expect(formStore.selectedContact).toBeNull();
    expect(formStore.ui.isLoadingContacts).toBe(true);
    expect(router.currentRoute.value.query).toEqual({ resourceId: '101' });

    // Active Link #2 (9002) resolves -> applies contact 9002 and cleans up URL params.
    pendingContacts[9002]({
      data: {
        payload: [
          {
            id: 9002,
            first_name: 'Second',
            full_name: 'Second Client',
            phone: '+77009002002',
          },
        ],
      },
    });
    await flushPromises();

    expect(formStore.form.contactId).toBe(9002);
    expect(formStore.form.conversationId).toBe(8002);
    expect(formStore.selectedContact?.id).toBe(9002);
    expect(router.currentRoute.value.query).toEqual({ resourceId: '101' });
  });

  it('re-runs create-link prefill and clears query params when date is removed while contact is loading (M4-1)', async () => {
    const doctor101 = {
      id: 101,
      active: true,
      name: 'Doctor 101',
      slot_duration_min: 30,
      custom_attributes: {},
    };

    SchedulingResourcesAPI.get.mockResolvedValueOnce({
      data: { payload: [doctor101] },
    });
    SchedulingCalendarAPI.show.mockResolvedValue({
      data: {
        payload: {
          resources: [doctor101],
          appointments: [],
          slots: [],
          work_rules: [],
          break_rules: [],
          holidays: [],
          workday_overrides: [],
          time_offs: [],
        },
      },
    });

    const pending9001 = [];
    SchedulingContactsAPI.get.mockImplementation(
      () =>
        new Promise(resolve => {
          pending9001.push(resolve);
        })
    );

    const { wrapper, router, formStore } = await buildTestApp({
      historyMode: 'web',
      initialPath: '/app/accounts/74/scheduling/calendar?resourceId=101',
    });
    activeWrapper = wrapper;

    // Open ?action=new WITH date (and without resourceId) on loaded calendar.
    await router.push(
      '/app/accounts/74/scheduling/calendar?action=new&date=2026-12-10&contactId=9001&conversationId=8001&keep=yes'
    );
    await flushPromises();

    expect(pending9001).toHaveLength(1);
    expect(formStore.isOpen).toBe(true);
    expect(formStore.form.contactId).toBe(9001);
    expect(formStore.form.conversationId).toBe(8001);

    // While contact 9001 is still loading, navigate to the same link WITHOUT date.
    await router.push(
      '/app/accounts/74/scheduling/calendar?action=new&contactId=9001&conversationId=8001&keep=yes'
    );
    await flushPromises();

    expect(pending9001).toHaveLength(2);
    expect(formStore.isOpen).toBe(true);
    expect(formStore.ui.isLoadingContacts).toBe(true);
    expect(router.currentRoute.value.query).toEqual({
      keep: 'yes',
      resourceId: '101',
    });

    // Stale first response for 9001 is ignored; second response populates contact 9001.
    pending9001[0]({
      data: {
        payload: [
          {
            id: 9001,
            first_name: 'Stale',
            full_name: 'Stale Contact',
            phone: '+77009001000',
          },
        ],
      },
    });
    await flushPromises();
    expect(formStore.selectedContact).toBeNull();
    expect(formStore.ui.isLoadingContacts).toBe(true);

    pending9001[1]({
      data: {
        payload: [
          {
            id: 9001,
            first_name: 'Active',
            full_name: 'Active Contact',
            phone: '+77009001001',
          },
        ],
      },
    });
    await flushPromises();

    expect(formStore.isOpen).toBe(true);
    expect(formStore.selectedContact?.id).toBe(9001);
    expect(formStore.form.contactId).toBe(9001);
    expect(formStore.form.conversationId).toBe(8001);
    expect(formStore.form.clientPhone).toBe('+77009001001');
    expect(formStore.ui.isLoadingContacts).toBe(false);
    expect(router.currentRoute.value.query).toEqual({
      keep: 'yes',
      resourceId: '101',
    });
  });

  it('does not abort a newer ?action=new navigation waiting in an async beforeEach guard when older contact fetch resolves (M4-2a)', async () => {
    const doctor101 = {
      id: 101,
      active: true,
      name: 'Doctor 101',
      slot_duration_min: 30,
      custom_attributes: {},
    };

    SchedulingResourcesAPI.get.mockResolvedValueOnce({
      data: { payload: [doctor101] },
    });
    SchedulingCalendarAPI.show.mockResolvedValueOnce({
      data: {
        payload: {
          resources: [doctor101],
          appointments: [],
          slots: [],
          work_rules: [],
          break_rules: [],
          holidays: [],
          workday_overrides: [],
          time_offs: [],
        },
      },
    });

    const pendingContacts = {};
    SchedulingContactsAPI.get.mockImplementation(
      ({ contact_id: id }) =>
        new Promise(resolve => {
          pendingContacts[id] = resolve;
        })
    );

    let pauseGuard = false;
    let releaseGuard = null;
    const { wrapper, router, formStore } = await buildTestApp({
      historyMode: 'web',
      initialPath: '/app/accounts/74/scheduling/calendar?resourceId=101',
      beforeEachGuard: async to => {
        if (pauseGuard && to.query?.contactId === '9002') {
          await new Promise(resolve => {
            releaseGuard = resolve;
          });
        }
      },
    });
    activeWrapper = wrapper;

    await router.push(
      '/app/accounts/74/scheduling/calendar?action=new&resourceId=101&contactId=9001&conversationId=8001&keep=1'
    );
    await flushPromises();

    expect(SchedulingContactsAPI.get).toHaveBeenCalledWith({
      contact_id: 9001,
      limit: 1,
    });

    // Pause async beforeEach guard for navigation to 9002.
    pauseGuard = true;
    const nav2Promise = router.push(
      '/app/accounts/74/scheduling/calendar?action=new&resourceId=101&contactId=9002&conversationId=8002&keep=1'
    );
    await flushPromises();
    expect(releaseGuard).toBeTypeOf('function');

    // Contact 9001 resolves WHILE navigation to 9002 is still waiting in beforeEach.
    pendingContacts[9001]({
      data: {
        payload: [
          {
            id: 9001,
            first_name: 'First',
            full_name: 'First Client',
            phone: '+77009001001',
          },
        ],
      },
    });
    await flushPromises();

    // Release beforeEach guard -> navigation to 9002 MUST NOT fail with Vue Router code 8.
    pauseGuard = false;
    releaseGuard();
    const nav2Failure = await nav2Promise;
    await flushPromises();

    expect(nav2Failure).toBeUndefined();
    expect(
      SchedulingContactsAPI.get.mock.calls.map(([params]) => params.contact_id)
    ).toEqual([9001, 9002]);
    expect(formStore.form.contactId).toBe(9002);
    expect(formStore.form.conversationId).toBe(8002);
    expect(formStore.selectedContact).toBeNull();

    pendingContacts[9002]({
      data: {
        payload: [
          {
            id: 9002,
            first_name: 'Second',
            full_name: 'Second Client',
            phone: '+77009002002',
          },
        ],
      },
    });
    await flushPromises();

    expect(formStore.form.contactId).toBe(9002);
    expect(formStore.form.conversationId).toBe(8002);
    expect(formStore.selectedContact?.id).toBe(9002);
    expect(formStore.form.clientPhone).toBe('+77009002002');
    expect(router.currentRoute.value.query).toEqual({
      keep: '1',
      resourceId: '101',
    });
  });

  it('does not abort a newer ?action=new navigation when launched in the same turn as older contact resolution or previous navigation (M4-2b)', async () => {
    const doctor101 = {
      id: 101,
      active: true,
      name: 'Doctor 101',
      slot_duration_min: 30,
      custom_attributes: {},
    };

    SchedulingResourcesAPI.get.mockResolvedValueOnce({
      data: { payload: [doctor101] },
    });
    SchedulingCalendarAPI.show.mockResolvedValueOnce({
      data: {
        payload: {
          resources: [doctor101],
          appointments: [],
          slots: [],
          work_rules: [],
          break_rules: [],
          holidays: [],
          workday_overrides: [],
          time_offs: [],
        },
      },
    });

    const pendingContacts = {};
    SchedulingContactsAPI.get.mockImplementation(
      ({ contact_id: id }) =>
        new Promise(resolve => {
          pendingContacts[id] = resolve;
        })
    );

    const { wrapper, router, formStore } = await buildTestApp({
      historyMode: 'web',
      initialPath: '/app/accounts/74/scheduling/calendar?resourceId=101',
    });
    activeWrapper = wrapper;

    // Subcase 1: 9001 is loading; launch nav to 9002 AND resolve 9001 in the exact same turn.
    await router.push(
      '/app/accounts/74/scheduling/calendar?action=new&resourceId=101&contactId=9001&conversationId=8001'
    );
    await flushPromises();

    const nav2Promise = router.push(
      '/app/accounts/74/scheduling/calendar?action=new&resourceId=101&contactId=9002&conversationId=8002'
    );
    pendingContacts[9001]({
      data: {
        payload: [
          {
            id: 9001,
            first_name: 'First',
            full_name: 'First Client',
            phone: '+77009001001',
          },
        ],
      },
    });
    const nav2Failure = await nav2Promise;
    await flushPromises();

    expect(nav2Failure).toBeUndefined();
    expect(
      SchedulingContactsAPI.get.mock.calls.map(([params]) => params.contact_id)
    ).toEqual([9001, 9002]);

    pendingContacts[9002]({
      data: {
        payload: [
          {
            id: 9002,
            first_name: 'Second',
            full_name: 'Second Client',
            phone: '+77009002002',
          },
        ],
      },
    });
    await flushPromises();

    expect(formStore.form.contactId).toBe(9002);
    expect(formStore.form.conversationId).toBe(8002);
    expect(formStore.selectedContact?.id).toBe(9002);
    expect(router.currentRoute.value.query).toEqual({ resourceId: '101' });

    // Subcase 2: await first push (without flushPromises) and immediately start second push in same turn.
    await router.push(
      '/app/accounts/74/scheduling/calendar?action=new&resourceId=101&contactId=9003&conversationId=8003'
    );
    const nav4Promise = router.push(
      '/app/accounts/74/scheduling/calendar?action=new&resourceId=101&contactId=9004&conversationId=8004'
    );
    const nav4Failure = await nav4Promise;
    await flushPromises();

    expect(nav4Failure).toBeUndefined();
    expect(formStore.form.contactId).toBe(9004);
    expect(formStore.form.conversationId).toBe(8004);
    expect(pendingContacts[9004]).toBeTypeOf('function');

    pendingContacts[9004]({
      data: {
        payload: [
          {
            id: 9004,
            first_name: 'Fourth',
            full_name: 'Fourth Client',
            phone: '+77009004004',
          },
        ],
      },
    });
    await flushPromises();

    expect(formStore.selectedContact?.id).toBe(9004);
    expect(formStore.form.conversationId).toBe(8004);
    expect(router.currentRoute.value.query).toEqual({ resourceId: '101' });
  });

  it('handles A -> B -> A transitions, stale errors, leave-and-reopen, and preserves unrelated query params (M4)', async () => {
    const doctor101 = {
      id: 101,
      active: true,
      name: 'Doctor 101',
      slot_duration_min: 30,
      custom_attributes: {},
    };

    SchedulingResourcesAPI.get.mockResolvedValue({
      data: { payload: [doctor101] },
    });
    SchedulingCalendarAPI.show.mockResolvedValue({
      data: {
        payload: {
          resources: [doctor101],
          appointments: [],
          slots: [],
          work_rules: [],
          break_rules: [],
          holidays: [],
          workday_overrides: [],
          time_offs: [],
        },
      },
    });

    const pendingCalls = [];
    SchedulingContactsAPI.get.mockImplementation(
      ({ contact_id: id }) =>
        new Promise((resolve, reject) => {
          pendingCalls.push({ id, resolve, reject });
        })
    );

    const { wrapper, router, formStore } = await buildTestApp({
      historyMode: 'web',
      initialPath: '/app/accounts/74/scheduling/calendar?resourceId=101',
    });
    activeWrapper = wrapper;

    // A -> B -> A
    await router.push(
      '/app/accounts/74/scheduling/calendar?action=new&resourceId=101&contactId=9001&conversationId=8001&utm=abc'
    );
    await flushPromises();
    await router.push(
      '/app/accounts/74/scheduling/calendar?action=new&resourceId=101&contactId=9002&conversationId=8002&utm=abc'
    );
    await flushPromises();
    await router.push(
      '/app/accounts/74/scheduling/calendar?action=new&resourceId=101&contactId=9001&conversationId=8001&utm=abc'
    );
    await flushPromises();

    expect(pendingCalls.map(item => item.id)).toEqual([9001, 9002, 9001]);

    // Stale B rejects and stale first A resolves -> both must be ignored without alerting or clearing loading.
    pendingCalls[1].reject(new Error('stale B error'));
    pendingCalls[0].resolve({
      data: {
        payload: [
          {
            id: 9001,
            first_name: 'Stale A',
            full_name: 'Stale A',
            phone: '+77000000001',
          },
        ],
      },
    });
    await flushPromises();

    expect(mocks.alert).not.toHaveBeenCalled();
    expect(formStore.selectedContact).toBeNull();
    expect(formStore.ui.isLoadingContacts).toBe(true);
    expect(router.currentRoute.value.query).toEqual({
      resourceId: '101',
      utm: 'abc',
    });

    // Active second A resolves -> fills 9001 and preserves unrelated query param.
    pendingCalls[2].resolve({
      data: {
        payload: [
          {
            id: 9001,
            first_name: 'Fresh A',
            full_name: 'Fresh A',
            phone: '+77009001999',
          },
        ],
      },
    });
    await flushPromises();

    expect(formStore.selectedContact?.id).toBe(9001);
    expect(formStore.form.clientPhone).toBe('+77009001999');
    expect(formStore.ui.isLoadingContacts).toBe(false);

    // Leave calendar page to another scheduling page and reopen the create link.
    await router.push('/app/accounts/74/scheduling/services');
    await flushPromises();
    await router.push(
      '/app/accounts/74/scheduling/calendar?action=new&resourceId=101&contactId=9001&conversationId=8001&utm=reopen'
    );
    await flushPromises();

    expect(pendingCalls).toHaveLength(4);
    pendingCalls[3].resolve({
      data: {
        payload: [
          {
            id: 9001,
            first_name: 'Reopened A',
            full_name: 'Reopened A',
            phone: '+77009001888',
          },
        ],
      },
    });
    await flushPromises();

    expect(formStore.isOpen).toBe(true);
    expect(formStore.selectedContact?.id).toBe(9001);
    expect(formStore.form.clientPhone).toBe('+77009001888');
    expect(router.currentRoute.value.query).toEqual({
      resourceId: '101',
      utm: 'reopen',
    });
  });

  it.each(['web', 'memory'])(
    'defers prefill URL cleanup while a newer navigation is pending in async beforeEach and does not abort it (%s history, R5-M1)',
    async historyMode => {
      const doctor101 = {
        id: 101,
        active: true,
        name: 'Doctor 101',
        slot_duration_min: 30,
        custom_attributes: {},
      };
      const calendarPayload = {
        data: {
          payload: {
            resources: [doctor101],
            appointments: [],
            slots: [],
            work_rules: [],
            break_rules: [],
            holidays: [],
            workday_overrides: [],
            time_offs: [],
          },
        },
      };

      SchedulingResourcesAPI.get.mockResolvedValue({
        data: { payload: [doctor101] },
      });

      const pendingCalendarResolvers = [];
      let delayCalendar = false;
      SchedulingCalendarAPI.show.mockImplementation(() => {
        if (!delayCalendar) {
          return Promise.resolve(calendarPayload);
        }
        return new Promise(resolve => {
          pendingCalendarResolvers.push(() => resolve(calendarPayload));
        });
      });

      const pendingContacts = {};
      SchedulingContactsAPI.get.mockImplementation(
        ({ contact_id: id }) =>
          new Promise(resolve => {
            pendingContacts[id] = resolve;
          })
      );

      let guardBehavior = null;
      let releaseGuard = null;
      const { wrapper, router, formStore } = await buildTestApp({
        historyMode,
        initialPath: '/app/accounts/74/scheduling/calendar?resourceId=101',
        beforeEachGuard: async to => {
          if (guardBehavior && to.query?.contactId === '9002') {
            const action = guardBehavior;
            await new Promise(resolve => {
              releaseGuard = resolve;
            });
            return action === 'abort' ? false : undefined;
          }
          return undefined;
        },
      });
      activeWrapper = wrapper;

      // Case 1: old calendar fetch resolves while newer nav to 9002 waits in async beforeEach -> nav succeeds.
      delayCalendar = true;
      await router.push(
        '/app/accounts/74/scheduling/calendar?action=new&date=2026-12-20&resourceId=101&contactId=9001&conversationId=8001&keep=old'
      );
      await flushPromises();
      expect(pendingCalendarResolvers).toHaveLength(1);

      delayCalendar = false;
      guardBehavior = 'allow';
      const nav2Promise = router.push(
        '/app/accounts/74/scheduling/calendar?action=new&resourceId=101&contactId=9002&conversationId=8002&keep=new'
      );
      await flushPromises();
      expect(releaseGuard).toBeTypeOf('function');

      // Resolve old calendar fetch while nav2 is suspended in beforeEach (contact 9001 stays pending).
      pendingCalendarResolvers.shift()();
      await flushPromises();
      expect(
        SchedulingContactsAPI.get.mock.calls.map(
          ([params]) => params.contact_id
        )
      ).toEqual([9001]);

      guardBehavior = null;
      releaseGuard();
      const nav2Failure = await nav2Promise;
      await flushPromises();

      expect(nav2Failure).toBeUndefined();
      expect(
        SchedulingContactsAPI.get.mock.calls.map(
          ([params]) => params.contact_id
        )
      ).toEqual([9001, 9002]);
      expect(formStore.isOpen).toBe(true);
      expect(formStore.form.contactId).toBe(9002);
      expect(formStore.form.conversationId).toBe(8002);
      expect(router.currentRoute.value.query).toEqual({
        keep: 'new',
        resourceId: '101',
      });

      pendingContacts[9002]({
        data: {
          payload: [
            {
              id: 9002,
              first_name: 'Second',
              full_name: 'Second Client',
              phone: '+77009002002',
            },
          ],
        },
      });
      pendingContacts[9001]({
        data: {
          payload: [
            {
              id: 9001,
              first_name: 'First',
              full_name: 'First Client',
              phone: '+77009001001',
            },
          ],
        },
      });
      await flushPromises();

      expect(formStore.selectedContact?.id).toBe(9002);
      expect(formStore.form.clientPhone).toBe('+77009002002');

      // Case 2: if the pending navigation is aborted by beforeEach, deferred cleanup runs for the active link.
      delayCalendar = true;
      await router.push(
        '/app/accounts/74/scheduling/calendar?action=new&date=2026-12-21&resourceId=101&contactId=9003&conversationId=8003&keep=stay'
      );
      await flushPromises();
      expect(pendingCalendarResolvers).toHaveLength(1);

      guardBehavior = 'abort';
      releaseGuard = null;
      const abortedNavPromise = router.push(
        '/app/accounts/74/scheduling/calendar?action=new&resourceId=101&contactId=9002&conversationId=8002&keep=aborted'
      );
      await flushPromises();
      expect(releaseGuard).toBeTypeOf('function');

      pendingCalendarResolvers.shift()();
      await flushPromises();

      guardBehavior = null;
      releaseGuard();
      const abortedFailure = await abortedNavPromise;
      await flushPromises();

      expect(abortedFailure).toBeTruthy();
      expect(formStore.isOpen).toBe(true);
      expect(formStore.form.contactId).toBe(9003);
      expect(formStore.form.conversationId).toBe(8003);
      expect(router.currentRoute.value.query).toEqual({
        date: '2026-12-21',
        keep: 'stay',
        resourceId: '101',
      });

      // Case 3: post-mount async beforeEach guard + redirect must not leave pending state stuck.
      let releasePostMountGuard = null;
      const removePostMountGuard = router.beforeEach(async to => {
        if (to.query?.keep === 'redirect-src') {
          return {
            path: to.path,
            query: {
              ...to.query,
              keep: 'redirect-dest',
            },
          };
        }
        if (to.query?.contactId === '9006') {
          await new Promise(resolve => {
            releasePostMountGuard = resolve;
          });
        }
        return undefined;
      });

      delayCalendar = false;
      await router.push(
        '/app/accounts/74/scheduling/calendar?action=new&resourceId=101&contactId=9004&conversationId=8004&keep=redirect-src'
      );
      await flushPromises();
      expect(formStore.form.contactId).toBe(9004);
      expect(router.currentRoute.value.query).toEqual({
        keep: 'redirect-dest',
        resourceId: '101',
      });

      delayCalendar = true;
      await router.push(
        '/app/accounts/74/scheduling/calendar?action=new&date=2026-12-22&resourceId=101&contactId=9005&conversationId=8005&keep=old2'
      );
      await flushPromises();
      expect(pendingCalendarResolvers).toHaveLength(1);

      delayCalendar = false;
      const navPostMountPromise = router.push(
        '/app/accounts/74/scheduling/calendar?action=new&resourceId=101&contactId=9006&conversationId=8006&keep=post-mount'
      );
      await flushPromises();
      expect(releasePostMountGuard).toBeTypeOf('function');

      pendingCalendarResolvers.shift()();
      await flushPromises();

      releasePostMountGuard();
      const navPostMountFailure = await navPostMountPromise;
      await flushPromises();
      removePostMountGuard();

      expect(navPostMountFailure).toBeUndefined();
      expect(formStore.form.contactId).toBe(9006);
      expect(formStore.form.conversationId).toBe(8006);
      expect(router.currentRoute.value.query).toEqual({
        keep: 'post-mount',
        resourceId: '101',
      });
    }
  );

  it.each(['web', 'memory'])(
    'waits for target workspace resources and calendar before consuming cross-workspace ?action=new (%s history, R5-M2)',
    async historyMode => {
      const doctor101 = {
        id: 101,
        active: true,
        name: 'Workspace A Doctor',
        slot_duration_min: 30,
        custom_attributes: {},
      };
      const doctor201 = {
        id: 201,
        active: true,
        name: 'Workspace B Doctor',
        slot_duration_min: 30,
        custom_attributes: {},
      };

      let resolveWorkspaceBResources = null;
      let resourcesCallCount = 0;
      SchedulingResourcesAPI.get.mockImplementation(() => {
        resourcesCallCount += 1;
        if (resourcesCallCount === 1) {
          return Promise.resolve({ data: { payload: [doctor101] } });
        }
        return new Promise(resolve => {
          resolveWorkspaceBResources = () =>
            resolve({ data: { payload: [doctor201] } });
        });
      });

      SchedulingCalendarAPI.show.mockImplementation(({ resource_ids: ids }) => {
        const resource = ids?.includes(201) ? doctor201 : doctor101;
        return Promise.resolve({
          data: {
            payload: {
              resources: [resource],
              appointments: [],
              slots: [],
              work_rules: [],
              break_rules: [],
              holidays: [],
              workday_overrides: [],
              time_offs: [],
            },
          },
        });
      });

      let resolveContact9002 = null;
      SchedulingContactsAPI.get.mockImplementation(
        () =>
          new Promise(resolve => {
            resolveContact9002 = resolve;
          })
      );

      const { wrapper, router, formStore } = await buildTestApp({
        historyMode,
        initialPath: '/app/accounts/74/scheduling/calendar?resourceId=101',
      });
      activeWrapper = wrapper;

      expect(formStore.isOpen).toBe(false);

      // Navigate from workspace A (74) to workspace B (75) with ?action=new while B's specialists are still loading.
      await router.push(
        '/app/accounts/75/scheduling/calendar?action=new&contactId=9002&conversationId=8002&keep=b'
      );
      await flushPromises();

      expect(resolveWorkspaceBResources).toBeTypeOf('function');
      expect(formStore.isOpen).toBe(false);
      expect(SchedulingContactsAPI.get).not.toHaveBeenCalled();
      expect(router.currentRoute.value.query).toEqual({
        action: 'new',
        contactId: '9002',
        conversationId: '8002',
        keep: 'b',
      });

      // Workspace B finishes loading its specialists and calendar -> form opens for specialist B & contact 9002.
      resolveWorkspaceBResources();
      await flushPromises();

      expect(formStore.isOpen).toBe(true);
      expect(formStore.form.resourceId).toBe(201);
      expect(formStore.form.contactId).toBe(9002);
      expect(formStore.form.conversationId).toBe(8002);
      expect(SchedulingContactsAPI.get).toHaveBeenCalledTimes(1);
      expect(SchedulingContactsAPI.get).toHaveBeenCalledWith({
        contact_id: 9002,
        limit: 1,
      });
      expect(router.currentRoute.value.query).toEqual({
        keep: 'b',
        resourceId: '201',
      });

      resolveContact9002({
        data: {
          payload: [
            {
              id: 9002,
              first_name: 'Workspace B',
              full_name: 'Workspace B Client',
              phone: '+77009002002',
            },
          ],
        },
      });
      await flushPromises();

      expect(formStore.selectedContact?.id).toBe(9002);
      expect(formStore.form.clientPhone).toBe('+77009002002');
    }
  );
  it.each([
    ['web', 'abort'],
    ['web', 'error'],
    ['memory', 'abort'],
    ['memory', 'error'],
  ])(
    'waits for rejected history Back restoration before cleaning prefill URL and preserves previous history entry (%s history, %s, R6-M1)',
    async (historyMode, failureMode) => {
      const doctor101 = {
        id: 101,
        active: true,
        name: 'Doctor 101',
        slot_duration_min: 30,
        custom_attributes: {},
      };
      const calendarPayload = {
        data: {
          payload: {
            resources: [doctor101],
            appointments: [],
            slots: [],
            work_rules: [],
            break_rules: [],
            holidays: [],
            workday_overrides: [],
            time_offs: [],
          },
        },
      };

      SchedulingResourcesAPI.get.mockResolvedValue({
        data: { payload: [doctor101] },
      });

      const pendingCalendarResolvers = [];
      let delayCalendar = false;
      SchedulingCalendarAPI.show.mockImplementation(() => {
        if (!delayCalendar) {
          return Promise.resolve(calendarPayload);
        }
        return new Promise(resolve => {
          pendingCalendarResolvers.push(() => resolve(calendarPayload));
        });
      });

      const pendingContacts = [];
      SchedulingContactsAPI.get.mockImplementation(
        ({ contact_id: id }) =>
          new Promise(resolve => {
            pendingContacts.push({ id, resolve });
          })
      );

      let abortBackNavigation = false;
      let releaseBackGuard = null;
      const { wrapper, router, formStore } = await buildTestApp({
        historyMode,
        initialPath:
          '/app/accounts/74/scheduling/calendar?resourceId=101&keep=previous',
        beforeEachGuard: async to => {
          if (abortBackNavigation && to.query?.keep === 'previous') {
            await new Promise(resolve => {
              releaseBackGuard = resolve;
            });
            if (failureMode === 'error') {
              throw new Error('back navigation guard error');
            }
            return false;
          }
          return undefined;
        },
      });
      activeWrapper = wrapper;

      const observedAfterEachFailures = [];
      const observedRouterErrors = [];
      router.afterEach((_to, _from, failure) => {
        if (failure) {
          observedAfterEachFailures.push(failure);
        }
      });
      router.onError(error => {
        observedRouterErrors.push(error);
      });

      expect(router.currentRoute.value.query).toEqual({
        keep: 'previous',
        resourceId: '101',
      });

      delayCalendar = true;
      await router.push(
        '/app/accounts/74/scheduling/calendar?action=new&date=2026-12-20&resourceId=101&contactId=9001&conversationId=8001&keep=old'
      );
      await flushPromises();
      expect(pendingCalendarResolvers).toHaveLength(1);

      abortBackNavigation = true;
      router.back();
      await waitForCondition(() => typeof releaseBackGuard === 'function');
      expect(releaseBackGuard).toBeTypeOf('function');

      // Resolve calendar while Back is paused; keep contact 9001 request pending.
      pendingCalendarResolvers.shift()();
      await flushPromises();

      expect(
        SchedulingContactsAPI.get.mock.calls.map(
          ([params]) => params.contact_id
        )
      ).toEqual([9001]);
      expect(formStore.isOpen).toBe(true);
      expect(formStore.form.contactId).toBe(9001);
      expect(formStore.form.conversationId).toBe(8001);
      expect(router.currentRoute.value.query.action).toBe('new');

      // Abort the Back navigation via beforeEach returning false.
      abortBackNavigation = false;
      releaseBackGuard();
      await waitForCondition(
        () =>
          !Object.prototype.hasOwnProperty.call(
            router.currentRoute.value.query,
            'action'
          )
      );

      if (failureMode === 'abort') {
        expect(
          observedAfterEachFailures.some(failure =>
            isNavigationFailure(failure, NavigationFailureType.aborted)
          )
        ).toBe(true);
      } else {
        expect(observedRouterErrors).toHaveLength(1);
      }
      expect(
        SchedulingContactsAPI.get.mock.calls.map(
          ([params]) => params.contact_id
        )
      ).toEqual([9001]);
      expect(router.currentRoute.value.query).toEqual({
        date: '2026-12-20',
        keep: 'old',
        resourceId: '101',
      });
      if (historyMode === 'web') {
        expect(window.location.pathname + window.location.search).toBe(
          router.currentRoute.value.fullPath
        );
      }

      // Resolving the single contact 9001 response populates the open form.
      expect(pendingContacts).toHaveLength(1);
      pendingContacts[0].resolve({
        data: {
          payload: [
            {
              id: 9001,
              first_name: 'Back',
              full_name: 'Back Client',
              phone: '+77009001001',
            },
          ],
        },
      });
      await flushPromises();

      expect(formStore.selectedContact?.id).toBe(9001);
      expect(formStore.form.clientPhone).toBe('+77009001001');

      // A subsequent allowed Back navigation returns cleanly to keep=previous.
      delayCalendar = false;
      router.back();
      await waitForCondition(
        () => router.currentRoute.value.query.keep === 'previous'
      );

      expect(router.currentRoute.value.query).toEqual({
        keep: 'previous',
        resourceId: '101',
      });
      if (historyMode === 'web') {
        expect(window.location.pathname + window.location.search).toBe(
          router.currentRoute.value.fullPath
        );
      }
    }
  );

  it.each(['web', 'memory'])(
    'cleans prefill URL immediately when a newer create link supersedes a slow beforeEach navigation even if closed before stale guard settles (%s history, R6-M2)',
    async historyMode => {
      const doctor101 = {
        id: 101,
        active: true,
        name: 'Doctor 101',
        slot_duration_min: 30,
        custom_attributes: {},
      };
      const calendarPayload = {
        data: {
          payload: {
            resources: [doctor101],
            appointments: [],
            slots: [],
            work_rules: [],
            break_rules: [],
            holidays: [],
            workday_overrides: [],
            time_offs: [],
          },
        },
      };

      SchedulingResourcesAPI.get.mockResolvedValue({
        data: { payload: [doctor101] },
      });
      SchedulingCalendarAPI.show.mockResolvedValue(calendarPayload);
      SchedulingContactsAPI.get.mockResolvedValue({
        data: {
          payload: [
            {
              id: 9002,
              first_name: 'Fresh',
              full_name: 'Fresh Client',
              phone: '+77009002002',
            },
          ],
        },
      });

      const pendingWorkspaceGuardResolvers = [];
      const { wrapper, router, formStore } = await buildTestApp({
        historyMode,
        initialPath: '/app/accounts/74/scheduling/calendar?resourceId=101',
        beforeEachGuard: async to => {
          if (to.params?.accountId === '75') {
            await new Promise(resolve => {
              pendingWorkspaceGuardResolvers.push(resolve);
            });
          }
          return undefined;
        },
      });
      activeWrapper = wrapper;

      // Variant 1: leave form open while stale workspace navigation stays pending in beforeEach.
      const staleNav1 = router.push('/app/accounts/75/scheduling/calendar');
      await waitForCondition(() => pendingWorkspaceGuardResolvers.length === 1);

      await router.push(
        '/app/accounts/74/scheduling/calendar?action=new&resourceId=101&contactId=9002&conversationId=8002&keep=open'
      );
      await flushPromises();

      expect(formStore.isOpen).toBe(true);
      expect(formStore.form.contactId).toBe(9002);
      expect(formStore.form.conversationId).toBe(8002);
      expect(formStore.selectedContact?.id).toBe(9002);
      // URL creation params MUST be cleaned BEFORE the stale guard resolves.
      expect(router.currentRoute.value.query).toEqual({
        keep: 'open',
        resourceId: '101',
      });
      if (historyMode === 'web') {
        expect(window.location.pathname + window.location.search).toBe(
          router.currentRoute.value.fullPath
        );
      }

      pendingWorkspaceGuardResolvers.shift()();
      const staleNav1Failure = await staleNav1;
      await flushPromises();

      expect(
        isNavigationFailure(staleNav1Failure, NavigationFailureType.cancelled)
      ).toBe(true);
      expect(formStore.isOpen).toBe(true);
      expect(formStore.selectedContact?.id).toBe(9002);
      expect(router.currentRoute.value.query).toEqual({
        keep: 'open',
        resourceId: '101',
      });

      // Close open form before running Variant 2.
      const firstCloseButton = wrapper.find('button[data-icon="i-lucide-x"]');
      expect(firstCloseButton.exists()).toBe(true);
      await firstCloseButton.trigger('click');
      await flushPromises();
      expect(formStore.isOpen).toBe(false);

      // Variant 2: close form via its normal close button BEFORE stale beforeEach resolves, then reload.
      const staleNav2 = router.push('/app/accounts/75/scheduling/calendar');
      await waitForCondition(() => pendingWorkspaceGuardResolvers.length === 1);

      await router.push(
        '/app/accounts/74/scheduling/calendar?action=new&resourceId=101&contactId=9002&conversationId=8002&keep=closed'
      );
      await flushPromises();

      expect(formStore.isOpen).toBe(true);
      expect(formStore.selectedContact?.id).toBe(9002);
      expect(router.currentRoute.value.query).toEqual({
        keep: 'closed',
        resourceId: '101',
      });

      const closeButton = wrapper.find('button[data-icon="i-lucide-x"]');
      expect(closeButton.exists()).toBe(true);
      await closeButton.trigger('click');
      await flushPromises();
      expect(formStore.isOpen).toBe(false);

      pendingWorkspaceGuardResolvers.shift()();
      const staleNav2Failure = await staleNav2;
      await flushPromises();

      expect(
        isNavigationFailure(staleNav2Failure, NavigationFailureType.cancelled)
      ).toBe(true);
      expect(router.currentRoute.value.query).toEqual({
        keep: 'closed',
        resourceId: '101',
      });
      if (historyMode === 'web') {
        expect(window.location.pathname + window.location.search).toBe(
          router.currentRoute.value.fullPath
        );
      }

      // Reloading the resulting URL must keep the form closed and NOT re-fetch contact 9002.
      const reloadedPath = router.currentRoute.value.fullPath;
      const contactCallsBeforeReload =
        SchedulingContactsAPI.get.mock.calls.length;
      wrapper.unmount();
      activeWrapper = null;
      activeHistories.splice(0).forEach(history => history.destroy());

      const reloaded = await buildTestApp({
        historyMode,
        initialPath: reloadedPath,
      });
      activeWrapper = reloaded.wrapper;

      expect(reloaded.formStore.isOpen).toBe(false);
      expect(SchedulingContactsAPI.get.mock.calls).toHaveLength(
        contactCallsBeforeReload
      );
      expect(reloaded.router.currentRoute.value.query).toEqual({
        keep: 'closed',
        resourceId: '101',
      });
    }
  );

  it.each([
    ['web', 'abort'],
    ['web', 'error'],
    ['memory', 'abort'],
    ['memory', 'error'],
  ])(
    'does not cancel a second navigation to the same create URL when the first navigation fails in beforeEach (%s history, %s, R7-M1)',
    async (historyMode, failureMode) => {
      const doctor101 = {
        id: 101,
        active: true,
        name: 'Doctor 101',
        slot_duration_min: 30,
        custom_attributes: {},
      };
      const calendarPayload = {
        data: {
          payload: {
            resources: [doctor101],
            appointments: [],
            slots: [],
            work_rules: [],
            break_rules: [],
            holidays: [],
            workday_overrides: [],
            time_offs: [],
          },
        },
      };

      SchedulingResourcesAPI.get.mockResolvedValue({
        data: { payload: [doctor101] },
      });

      const pendingCalendarResolvers = [];
      let delayCalendar = false;
      SchedulingCalendarAPI.show.mockImplementation(() => {
        if (!delayCalendar) {
          return Promise.resolve(calendarPayload);
        }
        return new Promise(resolve => {
          pendingCalendarResolvers.push(() => resolve(calendarPayload));
        });
      });

      const pendingContacts = [];
      SchedulingContactsAPI.get.mockImplementation(
        ({ contact_id: id }) =>
          new Promise(resolve => {
            pendingContacts.push({ id, resolve });
          })
      );

      const pendingNextGuardControls = [];
      const { wrapper, router, formStore } = await buildTestApp({
        historyMode,
        initialPath: '/app/accounts/74/scheduling/calendar?resourceId=101',
        beforeEachGuard: async to => {
          if (to.query?.keep === 'next' && to.query?.action === 'new') {
            const decision = await new Promise(resolve => {
              pendingNextGuardControls.push(resolve);
            });
            if (decision === 'abort') {
              return false;
            }
            if (decision === 'error') {
              throw new Error('first navigation guard error');
            }
          }
          return undefined;
        },
      });
      activeWrapper = wrapper;

      const observedRouterErrors = [];
      router.onError(error => {
        observedRouterErrors.push(error);
      });

      delayCalendar = true;
      await router.push(
        '/app/accounts/74/scheduling/calendar?action=new&date=2026-12-20&resourceId=101&contactId=9001&conversationId=8001&keep=old'
      );
      await flushPromises();
      expect(pendingCalendarResolvers).toHaveLength(1);

      const nextUrl =
        '/app/accounts/74/scheduling/calendar?action=new&resourceId=101&contactId=9002&conversationId=8002&keep=next';
      const firstNav = router.push(nextUrl);
      await waitForCondition(() => pendingNextGuardControls.length === 1);

      const secondNav = router.push(nextUrl);
      await waitForCondition(() => pendingNextGuardControls.length === 2);

      // Resolve old calendar response while both same-URL navigations are paused.
      delayCalendar = false;
      pendingCalendarResolvers.shift()();
      await flushPromises();

      expect(formStore.isOpen).toBe(true);
      expect(formStore.form.contactId).toBe(9001);
      expect(formStore.form.conversationId).toBe(8001);
      expect(router.currentRoute.value.query.action).toBe('new');
      expect(router.currentRoute.value.query.keep).toBe('old');
      expect(
        SchedulingContactsAPI.get.mock.calls.map(
          ([params]) => params.contact_id
        )
      ).toEqual([9001]);

      // Reject or abort ONLY the first navigation while keeping the second paused.
      pendingNextGuardControls.shift()(failureMode);
      if (failureMode === 'abort') {
        const firstFailure = await firstNav;
        expect(
          isNavigationFailure(firstFailure, NavigationFailureType.aborted)
        ).toBe(true);
      } else {
        await expect(firstNav).rejects.toThrow('first navigation guard error');
        expect(observedRouterErrors).toHaveLength(1);
      }
      await flushPromises();

      // Deferred cleanup MUST NOT fire while the second navigation is still pending.
      expect(router.currentRoute.value.query.action).toBe('new');
      expect(router.currentRoute.value.query.keep).toBe('old');

      // Now allow the second navigation to succeed.
      pendingNextGuardControls.shift()('allow');
      const secondFailure = await secondNav;
      await waitForCondition(
        () =>
          router.currentRoute.value.query.keep === 'next' &&
          !Object.prototype.hasOwnProperty.call(
            router.currentRoute.value.query,
            'action'
          )
      );

      expect(secondFailure).toBeUndefined();
      expect(
        SchedulingContactsAPI.get.mock.calls.map(
          ([params]) => params.contact_id
        )
      ).toEqual([9001, 9002]);
      expect(formStore.isOpen).toBe(true);
      expect(formStore.form.contactId).toBe(9002);
      expect(formStore.form.conversationId).toBe(8002);
      expect(router.currentRoute.value.query).toEqual({
        keep: 'next',
        resourceId: '101',
      });
      if (historyMode === 'web') {
        expect(window.location.pathname + window.location.search).toBe(
          router.currentRoute.value.fullPath
        );
      }

      // Resolve both pending contact fetches (stale 9001 and current 9002).
      expect(pendingContacts).toHaveLength(2);
      pendingContacts[0].resolve({
        data: {
          payload: [
            {
              id: 9001,
              first_name: 'Old',
              full_name: 'Old Client',
              phone: '+77009001001',
            },
          ],
        },
      });
      pendingContacts[1].resolve({
        data: {
          payload: [
            {
              id: 9002,
              first_name: 'Next',
              full_name: 'Next Client',
              phone: '+77009002002',
            },
          ],
        },
      });
      await flushPromises();

      expect(formStore.selectedContact?.id).toBe(9002);
      expect(formStore.form.contactId).toBe(9002);
      expect(formStore.form.conversationId).toBe(8002);
      expect(formStore.form.clientPhone).toBe('+77009002002');
    }
  );
});

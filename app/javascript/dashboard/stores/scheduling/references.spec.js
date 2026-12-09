import { beforeEach, describe, expect, it, vi } from 'vitest';
import { createPinia, setActivePinia } from 'pinia';

import { useSchedulingReferencesStore } from './references';

const {
  createServiceMock,
  createResourceMock,
  createHolidayMock,
  deleteServiceMock,
  getBreakRulesMock,
  getCabinetsMock,
  getHolidaysMock,
  getResourcesMock,
  getServicesMock,
  getTimeOffsMock,
  getWorkRulesMock,
  getWorkdayOverridesMock,
  updateBreakRulesMock,
  updateHolidayMock,
  updateResourceMock,
  updateServiceMock,
  updateTimeOffMock,
  updateWorkRulesMock,
  updateWorkdayOverrideMock,
  deleteResourceMock,
  deleteHolidayMock,
  deleteTimeOffMock,
  deleteWorkdayOverrideMock,
} = vi.hoisted(() => ({
  createHolidayMock: vi.fn(),
  createResourceMock: vi.fn(),
  createServiceMock: vi.fn(),
  deleteHolidayMock: vi.fn(),
  deleteResourceMock: vi.fn(),
  deleteServiceMock: vi.fn(),
  deleteTimeOffMock: vi.fn(),
  deleteWorkdayOverrideMock: vi.fn(),
  getBreakRulesMock: vi.fn(),
  getCabinetsMock: vi.fn(),
  getHolidaysMock: vi.fn(),
  getResourcesMock: vi.fn(),
  getServicesMock: vi.fn(),
  getTimeOffsMock: vi.fn(),
  getWorkRulesMock: vi.fn(),
  getWorkdayOverridesMock: vi.fn(),
  updateBreakRulesMock: vi.fn(),
  updateHolidayMock: vi.fn(),
  updateResourceMock: vi.fn(),
  updateServiceMock: vi.fn(),
  updateTimeOffMock: vi.fn(),
  updateWorkRulesMock: vi.fn(),
  updateWorkdayOverrideMock: vi.fn(),
}));

vi.mock('dashboard/api/scheduling/resources', () => ({
  default: {
    create: createResourceMock,
    delete: deleteResourceMock,
    get: getResourcesMock,
    getBreakRules: getBreakRulesMock,
    getWorkRules: getWorkRulesMock,
    update: updateResourceMock,
    updateBreakRules: updateBreakRulesMock,
    updateWorkRules: updateWorkRulesMock,
  },
}));

vi.mock('dashboard/api/scheduling/cabinets', () => ({
  default: {
    get: getCabinetsMock,
  },
}));

vi.mock('dashboard/api/scheduling/services', () => ({
  default: {
    create: createServiceMock,
    delete: deleteServiceMock,
    get: getServicesMock,
    update: updateServiceMock,
  },
}));

vi.mock('dashboard/api/scheduling/exceptions', () => ({
  default: {
    createHoliday: createHolidayMock,
    createTimeOff: vi.fn(),
    createWorkdayOverride: vi.fn(),
    deleteHoliday: deleteHolidayMock,
    deleteTimeOff: deleteTimeOffMock,
    deleteWorkdayOverride: deleteWorkdayOverrideMock,
    getHolidays: getHolidaysMock,
    getTimeOffs: getTimeOffsMock,
    getWorkdayOverrides: getWorkdayOverridesMock,
    updateHoliday: updateHolidayMock,
    updateTimeOff: updateTimeOffMock,
    updateWorkdayOverride: updateWorkdayOverrideMock,
  },
}));

describe('useSchedulingReferencesStore', () => {
  beforeEach(() => {
    setActivePinia(createPinia());
    vi.clearAllMocks();
  });

  it.each(['resources', 'services'])(
    'rejects stale %s success/error/finally without overwriting the active entry',
    async type => {
      const store = useSchedulingReferencesStore();
      const load = type === 'resources' ? 'loadResources' : 'loadServices';
      const requestMock =
        type === 'resources' ? getResourcesMock : getServicesMock;
      const loading =
        type === 'resources' ? 'isLoadingResources' : 'isLoadingServices';
      let active = true;
      let resolveOld;
      requestMock.mockReturnValueOnce(
        new Promise(resolve => {
          resolveOld = resolve;
        })
      );
      const oldRequest = store[load]({}, { isCurrent: () => active });
      active = false;
      store.clearCalendarReferences();
      let resolveCurrent;
      requestMock.mockReturnValueOnce(
        new Promise(resolve => {
          resolveCurrent = resolve;
        })
      );
      const currentRequest = store[load]();
      resolveOld({
        data: {
          payload: [{ id: 99 }],
          meta: { medelement_required_patient_fields: { iin: true } },
        },
      });
      await oldRequest;
      expect(store[type]).toEqual([]);
      expect(store.ui[loading]).toBe(true);
      expect(store.medelementRequiredPatientFields.iin).toBe(false);
      resolveCurrent({ data: { payload: [{ id: 3 }] } });
      await currentRequest;
      expect(store[type]).toEqual([{ id: 3 }]);
      expect(store.ui[loading]).toBe(false);

      let rejectOld;
      active = true;
      requestMock.mockReturnValueOnce(
        new Promise((resolve, reject) => {
          rejectOld = reject;
        })
      );
      const obsolete = store[load]({}, { isCurrent: () => active });
      active = false;
      store.ui.error = 'current error';
      store.ui[loading] = true;
      rejectOld(new Error('obsolete'));
      await obsolete;
      expect(store[type]).toEqual([{ id: 3 }]);
      expect(store.ui.error).toBe('current error');
      expect(store.ui[loading]).toBe(true);
    }
  );

  it('excludes raw API archive flags from active resources after loading', async () => {
    getResourcesMock.mockResolvedValue({
      data: {
        payload: [
          { id: 12, active: true, custom_attributes: {} },
          {
            id: 13,
            active: true,
            custom_attributes: { deleted_from_scheduling: true },
          },
          {
            id: 14,
            active: false,
            custom_attributes: { deleted_from_scheduling: false },
          },
        ],
      },
    });
    const store = useSchedulingReferencesStore();

    await store.loadResources();

    expect(getResourcesMock).toHaveBeenCalledWith({ include_inactive: true });
    expect(store.activeResources.map(resource => resource.id)).toEqual([12]);
    expect(store.resources.map(resource => resource.id)).toEqual([12, 13, 14]);
    expect(store.resources[1].customAttributes).toEqual({
      deleted_from_scheduling: true,
    });
  });

  it('clears stale errors when saving a resource succeeds', async () => {
    const store = useSchedulingReferencesStore();
    store.ui.error = { code: 'RESOURCE_HAS_APPOINTMENTS', message: 'stale' };

    createResourceMock.mockResolvedValue({
      data: {
        payload: {
          active: true,
          id: 12,
          name: 'Dr. Sam',
        },
      },
    });

    const resource = await store.saveResource({ name: 'Dr. Sam' });

    expect(createResourceMock).toHaveBeenCalledWith({ name: 'Dr. Sam' });
    expect(resource).toMatchObject({ id: 12, name: 'Dr. Sam' });
    expect(store.resources).toMatchObject([{ id: 12, name: 'Dr. Sam' }]);
    expect(store.ui.error).toBe(null);
  });

  it('sends an empty specialty when clearing an imported resource specialty', async () => {
    const store = useSchedulingReferencesStore();
    updateResourceMock.mockResolvedValue({
      data: { payload: { id: 12, name: 'Врач', specialty: '' } },
    });

    await store.saveResource({ id: 12, specialty: '' });

    expect(updateResourceMock).toHaveBeenCalledWith(12, {
      id: 12,
      specialty: '',
    });
  });

  it('removes a deleted service from the local store state', async () => {
    const store = useSchedulingReferencesStore();
    store.services = [
      { id: 10, name: 'Consultation' },
      { id: 20, name: 'Diagnostics' },
    ];
    store.ui.error = { code: 'GENERIC', message: 'stale' };

    deleteServiceMock.mockResolvedValue({});

    await store.deleteService(10);

    expect(deleteServiceMock).toHaveBeenCalledWith(10);
    expect(store.services).toEqual([{ id: 20, name: 'Diagnostics' }]);
    expect(store.ui.error).toBe(null);
  });

  it('loads the account cabinets for dropdowns', async () => {
    getCabinetsMock.mockResolvedValue({
      data: {
        payload: [
          { code: '501', name: 'Терапевт', number: '1', type: 'consulting' },
          { code: '502', name: 'Процедурный', number: null, type: null },
        ],
        meta: { count: 2 },
      },
    });
    const store = useSchedulingReferencesStore();
    store.ui.error = { code: 'GENERIC', message: 'stale' };

    const cabinets = await store.loadCabinets();

    expect(getCabinetsMock).toHaveBeenCalledWith({});
    expect(cabinets).toEqual([
      { code: '501', name: 'Терапевт', number: '1', type: 'consulting' },
      { code: '502', name: 'Процедурный', number: null, type: null },
    ]);
    expect(store.cabinets).toEqual(cabinets);
    expect(store.ui.isLoadingCabinets).toBe(false);
    expect(store.ui.error).toBe(null);
  });

  it('records a cabinet load failure and keeps the loading flag consistent', async () => {
    const error = {
      response: { status: 403, data: { code: 'FEATURE_DISABLED' } },
    };
    getCabinetsMock.mockRejectedValue(error);
    const store = useSchedulingReferencesStore();

    await expect(store.loadCabinets()).rejects.toBe(error);

    expect(store.cabinets).toEqual([]);
    expect(store.ui.isLoadingCabinets).toBe(false);
    expect(store.ui.error).toMatchObject({
      code: 'FEATURE_DISABLED',
      status: 403,
    });
  });

  it('keeps a failed resource delete out of page-level load errors', async () => {
    const store = useSchedulingReferencesStore();
    store.resources = [{ id: 72, name: 'Dr. Sam', active: true }];

    const error = {
      response: {
        status: 422,
        data: {
          code: 'RESOURCE_HAS_APPOINTMENTS',
          error:
            'Specialist with current or future active appointments cannot be deleted',
          details: {
            blocking_appointment_count: 1,
            blocking_appointments: [{ id: 4570 }],
          },
        },
      },
    };
    deleteResourceMock.mockRejectedValue(error);

    await expect(store.deleteResource(72)).rejects.toBe(error);

    expect(deleteResourceMock).toHaveBeenCalledWith(72);
    expect(store.resources).toEqual([
      { id: 72, name: 'Dr. Sam', active: true },
    ]);
    expect(store.ui.error).toBe(null);
  });

  it('removes a deleted holiday from the local store state', async () => {
    const store = useSchedulingReferencesStore();
    store.holidays = [
      { id: 1, title: 'Nauryz' },
      { id: 2, title: 'New Year' },
    ];
    store.ui.error = { code: 'GENERIC', message: 'stale' };

    deleteHolidayMock.mockResolvedValue({});

    await store.deleteHoliday(1);

    expect(deleteHolidayMock).toHaveBeenCalledWith(1);
    expect(store.holidays).toEqual([{ id: 2, title: 'New Year' }]);
    expect(store.ui.error).toBe(null);
  });

  it('discards stale saveResource and deleteResource results after clearCalendarReferences switches workspace context', async () => {
    const store = useSchedulingReferencesStore();
    store.resources = [{ id: 10, name: 'Workspace A Archived', active: false }];

    let resolveOldRestore;
    updateResourceMock.mockReturnValueOnce(
      new Promise(resolve => {
        resolveOldRestore = resolve;
      })
    );

    const staleRestore = store.saveResource({ id: 10, active: true });

    // Switch workspace: clear old references and load workspace B resources
    store.clearCalendarReferences();
    getResourcesMock.mockResolvedValueOnce({
      data: {
        payload: [{ id: 200, name: 'Workspace B Specialist', active: true }],
      },
    });
    await store.loadResources();
    expect(store.resources.map(item => item.id)).toEqual([200]);

    // Stale restore from workspace A resolves after workspace B loaded
    resolveOldRestore({
      data: { payload: { id: 10, name: 'Workspace A Archived', active: true } },
    });
    const staleResult = await staleRestore;
    expect(staleResult).toBeNull();
    expect(store.resources.map(item => item.id)).toEqual([200]);
    expect(store.ui.isSaving).toBe(false);

    // Stale deleteResource from prior context is also discarded
    let resolveOldDelete;
    deleteResourceMock.mockReturnValueOnce(
      new Promise(resolve => {
        resolveOldDelete = resolve;
      })
    );
    const staleDelete = store.deleteResource(200);
    store.clearCalendarReferences();
    store.resources = [
      { id: 200, name: 'Workspace C Specialist', active: true },
    ];
    resolveOldDelete({});
    const deleteResult = await staleDelete;
    expect(deleteResult).toBe(false);
    expect(store.resources[0].active).toBe(true);
  });

  it('binds workspace context on loadResources and rejects delayed mutations from a previous workspace even without clearCalendarReferences', async () => {
    const store = useSchedulingReferencesStore();

    window.history.replaceState({}, '', '/app/accounts/74/scheduling/calendar');
    try {
      getResourcesMock.mockResolvedValueOnce({
        data: {
          payload: [{ id: 10, name: 'Workspace A Archived', active: false }],
        },
      });
      await store.loadResources();
      expect(store.activeWorkspaceId).toBe('74');

      let resolveOldRestore;
      updateResourceMock.mockReturnValueOnce(
        new Promise(resolve => {
          resolveOldRestore = resolve;
        })
      );
      const staleRestore = store.saveResource({ id: 10, active: true });

      // Navigate in-app to Workspace B resources route (no clearCalendarReferences call)
      window.history.replaceState(
        {},
        '',
        '/app/accounts/75/scheduling/resources'
      );
      getResourcesMock.mockResolvedValueOnce({
        data: {
          payload: [{ id: 200, name: 'Workspace B Specialist', active: true }],
        },
      });
      await store.loadResources();
      expect(store.activeWorkspaceId).toBe('75');
      expect(store.resources.map(item => item.id)).toEqual([200]);

      resolveOldRestore({
        data: {
          payload: { id: 10, name: 'Workspace A Archived', active: true },
        },
      });
      expect(await staleRestore).toBeNull();
      expect(store.resources.map(item => item.id)).toEqual([200]);
      expect(store.ui.isSaving).toBe(false);
    } finally {
      window.history.replaceState({}, '', '/');
    }
  });

  it('resets moyskladStatus alongside workspace references on workspace reset and switch', () => {
    const store = useSchedulingReferencesStore();

    store.syncWorkspaceContext('74');
    store.moyskladStatus = {
      connected: true,
      status: 'enabled',
      hookId: 501,
      priceTypeName: 'Опт',
      maskedToken: 'ms_***',
      lastSyncedAt: '2026-12-01T10:00:00Z',
      lastSyncSummary: { synced: 12 },
      syncedProductsCount: 12,
    };

    store.syncWorkspaceContext('75');

    expect(store.activeWorkspaceId).toBe('75');
    expect(store.moyskladStatus).toEqual({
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
});

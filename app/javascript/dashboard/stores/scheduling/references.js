import { defineStore } from 'pinia';
import SchedulingCabinetsAPI from 'dashboard/api/scheduling/cabinets';
import SchedulingExceptionsAPI from 'dashboard/api/scheduling/exceptions';
import SchedulingResourcesAPI from 'dashboard/api/scheduling/resources';
import SchedulingProductsAPI from 'dashboard/api/scheduling/products';
import SchedulingServicesAPI from 'dashboard/api/scheduling/services';
import {
  compactPayload,
  extractSchedulingError,
  isDeletedFromScheduling,
  normalizeMeta,
  normalizePayload,
  removeRecord,
  upsertRecord,
} from './shared';

const defaultPatientRequirements = () => ({
  firstName: true,
  phone: true,
  lastName: false,
  iin: false,
  middleName: false,
  birthDate: false,
});

const defaultMoyskladStatus = () => ({
  connected: false,
  status: 'disabled',
  hookId: null,
  priceTypeName: 'Цена продажи',
  maskedToken: null,
  lastSyncedAt: null,
  lastSyncSummary: null,
  syncedProductsCount: 0,
});

const normalizeWorkspaceId = value => {
  if (value === undefined || value === null || value === '') return null;
  return String(value);
};

const workspaceIdFromLocation = () => {
  if (typeof window === 'undefined') return null;
  const pathname = window.location?.pathname || '';
  const match = pathname.match(/\/app\/accounts\/([^/]+)/);
  return normalizeWorkspaceId(match?.[1]);
};

export const useSchedulingReferencesStore = defineStore(
  'schedulingReferences',
  {
    state: () => ({
      activeWorkspaceId: null,
      contextGeneration: 0,
      breakRulesByResource: {},
      cabinets: [],
      holidays: [],
      resources: [],
      medelementRequiredPatientFields: defaultPatientRequirements(),
      products: [],
      moyskladStatus: defaultMoyskladStatus(),
      services: [],
      timeOffs: [],
      ui: {
        error: null,
        isLoadingCabinets: false,
        isLoadingExceptions: false,
        isLoadingResources: false,
        isLoadingProducts: false,
        isLoadingServices: false,
        isSyncingMoysklad: false,
        isSaving: false,
      },
      workRulesByResource: {},
      workdayOverrides: [],
    }),

    getters: {
      activeResources: state =>
        state.resources.filter(
          resource => resource.active && !isDeletedFromScheduling(resource)
        ),
      activeServices: state => state.services.filter(service => service.active),
    },

    actions: {
      resetWorkspaceState() {
        this.contextGeneration += 1;
        this.resources = [];
        this.services = [];
        this.products = [];
        this.cabinets = [];
        this.workRulesByResource = {};
        this.breakRulesByResource = {};
        this.holidays = [];
        this.workdayOverrides = [];
        this.timeOffs = [];
        this.medelementRequiredPatientFields = defaultPatientRequirements();
        this.moyskladStatus = defaultMoyskladStatus();
        this.ui.error = null;
        this.ui.isLoadingCabinets = false;
        this.ui.isLoadingResources = false;
        this.ui.isLoadingProducts = false;
        this.ui.isLoadingServices = false;
        this.ui.isLoadingExceptions = false;
        this.ui.isSyncingMoysklad = false;
        this.ui.isSaving = false;
      },

      invalidateContext() {
        this.contextGeneration += 1;
        this.ui.isLoadingCabinets = false;
        this.ui.isLoadingResources = false;
        this.ui.isLoadingProducts = false;
        this.ui.isLoadingServices = false;
        this.ui.isLoadingExceptions = false;
        this.ui.isSyncingMoysklad = false;
        this.ui.isSaving = false;
      },

      syncWorkspaceContext(workspaceId = null, { forceReset = false } = {}) {
        const nextWorkspaceId =
          normalizeWorkspaceId(workspaceId) ?? workspaceIdFromLocation();
        const workspaceChanged =
          nextWorkspaceId !== null &&
          this.activeWorkspaceId !== null &&
          nextWorkspaceId !== this.activeWorkspaceId;

        if (forceReset || workspaceChanged) {
          this.resetWorkspaceState();
        }

        if (nextWorkspaceId !== null) {
          this.activeWorkspaceId = nextWorkspaceId;
        } else if (forceReset) {
          this.activeWorkspaceId = null;
        }
      },

      clearCalendarReferences(workspaceId = null) {
        this.syncWorkspaceContext(workspaceId, { forceReset: true });
      },

      createContextGuard({
        isCurrent = () => true,
        workspaceId = null,
        syncWorkspace = false,
      } = {}) {
        const explicitWorkspaceId = normalizeWorkspaceId(workspaceId);
        const locationWorkspaceId = workspaceIdFromLocation();
        const resolvedWorkspaceId = explicitWorkspaceId ?? locationWorkspaceId;

        if (syncWorkspace) {
          this.syncWorkspaceContext(explicitWorkspaceId);
        } else if (resolvedWorkspaceId !== null) {
          if (
            this.activeWorkspaceId !== null &&
            resolvedWorkspaceId !== this.activeWorkspaceId
          ) {
            this.syncWorkspaceContext(resolvedWorkspaceId);
          } else if (this.activeWorkspaceId === null) {
            this.activeWorkspaceId = resolvedWorkspaceId;
          }
        }

        const generation = this.contextGeneration;
        const originWorkspaceId =
          explicitWorkspaceId ?? this.activeWorkspaceId ?? locationWorkspaceId;

        return () => {
          if (generation !== this.contextGeneration) return false;
          if (originWorkspaceId !== this.activeWorkspaceId) return false;
          const currentLocationWorkspaceId = workspaceIdFromLocation();
          if (
            locationWorkspaceId !== null &&
            currentLocationWorkspaceId !== null &&
            locationWorkspaceId !== currentLocationWorkspaceId
          ) {
            return false;
          }
          return isCurrent();
        };
      },

      async loadResources(params = { include_inactive: true }, options = {}) {
        const isActive = this.createContextGuard({
          ...options,
          syncWorkspace: true,
        });
        if (!isActive()) return [];
        this.ui.isLoadingResources = true;
        this.ui.error = null;

        try {
          const { data } = await SchedulingResourcesAPI.get(params);
          if (!isActive()) return [];
          this.resources = normalizePayload(data);
          const meta = normalizeMeta(data);
          if (meta?.medelementRequiredPatientFields) {
            this.medelementRequiredPatientFields = {
              firstName: true,
              phone: true,
              lastName: Boolean(
                meta.medelementRequiredPatientFields.lastName ??
                  meta.medelementRequiredPatientFields.last_name
              ),
              iin: Boolean(meta.medelementRequiredPatientFields.iin),
              middleName: Boolean(
                meta.medelementRequiredPatientFields.middleName ??
                  meta.medelementRequiredPatientFields.middle_name
              ),
              birthDate: Boolean(
                meta.medelementRequiredPatientFields.birthDate ??
                  meta.medelementRequiredPatientFields.birth_date
              ),
            };
          }
          return this.resources;
        } catch (error) {
          if (!isActive()) return [];
          this.ui.error = extractSchedulingError(error);
          throw error;
        } finally {
          if (isActive()) this.ui.isLoadingResources = false;
        }
      },

      async saveResource(resource, options = {}) {
        const isActive = this.createContextGuard(options);
        if (!isActive()) return null;
        this.ui.isSaving = true;
        this.ui.error = null;

        try {
          const payload = compactPayload(resource);
          if (
            resource.id &&
            Object.prototype.hasOwnProperty.call(resource, 'specialty')
          ) {
            payload.specialty = resource.specialty;
          }
          const response = payload.id
            ? await SchedulingResourcesAPI.update(payload.id, payload)
            : await SchedulingResourcesAPI.create(payload);
          if (!isActive()) return null;
          const savedResource = normalizePayload(response.data);
          this.resources = upsertRecord(this.resources, savedResource);
          return savedResource;
        } catch (error) {
          if (!isActive()) return null;
          this.ui.error = extractSchedulingError(error);
          throw error;
        } finally {
          if (isActive()) this.ui.isSaving = false;
        }
      },

      async deleteResource(resourceId, options = {}) {
        const isActive = this.createContextGuard(options);
        if (!isActive()) return false;
        this.ui.isSaving = true;
        this.ui.error = null;

        try {
          await SchedulingResourcesAPI.delete(resourceId);
          if (!isActive()) return false;
          this.resources = this.resources.map(resource => {
            if (Number(resource.id) !== Number(resourceId)) {
              return resource;
            }

            return {
              ...resource,
              active: false,
              customAttributes: {
                ...(resource.customAttributes || {}),
                deleted_from_scheduling: true,
                deletedFromScheduling: true,
              },
            };
          });
          return true;
        } catch (error) {
          if (!isActive()) return false;
          throw error;
        } finally {
          if (isActive()) this.ui.isSaving = false;
        }
      },

      async loadWorkRules(resourceId, options = {}) {
        const isActive = this.createContextGuard({
          ...options,
          syncWorkspace: true,
        });
        if (!isActive()) return [];
        const { data } = await SchedulingResourcesAPI.getWorkRules(resourceId);
        if (!isActive()) return [];
        const payload = normalizePayload(data);
        this.workRulesByResource = {
          ...this.workRulesByResource,
          [resourceId]: payload,
        };
        return payload;
      },

      async saveWorkRules(resourceId, rules, options = {}) {
        const isActive = this.createContextGuard(options);
        if (!isActive()) return null;
        this.ui.isSaving = true;
        this.ui.error = null;

        try {
          const { data } = await SchedulingResourcesAPI.updateWorkRules(
            resourceId,
            rules
          );
          if (!isActive()) return null;
          const payload = normalizePayload(data);
          this.workRulesByResource = {
            ...this.workRulesByResource,
            [resourceId]: payload,
          };
          return payload;
        } catch (error) {
          if (!isActive()) return null;
          this.ui.error = extractSchedulingError(error);
          throw error;
        } finally {
          if (isActive()) this.ui.isSaving = false;
        }
      },

      async loadBreakRules(resourceId, options = {}) {
        const isActive = this.createContextGuard({
          ...options,
          syncWorkspace: true,
        });
        if (!isActive()) return [];
        const { data } = await SchedulingResourcesAPI.getBreakRules(resourceId);
        if (!isActive()) return [];
        const payload = normalizePayload(data);
        this.breakRulesByResource = {
          ...this.breakRulesByResource,
          [resourceId]: payload,
        };
        return payload;
      },

      async saveBreakRules(resourceId, rules, options = {}) {
        const isActive = this.createContextGuard(options);
        if (!isActive()) return null;
        this.ui.isSaving = true;
        this.ui.error = null;

        try {
          const { data } = await SchedulingResourcesAPI.updateBreakRules(
            resourceId,
            rules
          );
          if (!isActive()) return null;
          const payload = normalizePayload(data);
          this.breakRulesByResource = {
            ...this.breakRulesByResource,
            [resourceId]: payload,
          };
          return payload;
        } catch (error) {
          if (!isActive()) return null;
          this.ui.error = extractSchedulingError(error);
          throw error;
        } finally {
          if (isActive()) this.ui.isSaving = false;
        }
      },

      async loadProducts(params = { include_inactive: true }, options = {}) {
        const isActive = this.createContextGuard({
          ...options,
          syncWorkspace: true,
        });
        if (!isActive()) return [];
        this.ui.isLoadingProducts = true;
        this.ui.error = null;

        try {
          const { data } = await SchedulingProductsAPI.get(params);
          if (!isActive()) return [];
          this.products = normalizePayload(data);
          const meta = normalizeMeta(data);
          if (meta?.moysklad) {
            this.moyskladStatus = {
              ...defaultMoyskladStatus(),
              ...meta.moysklad,
            };
          }
          return this.products;
        } catch (error) {
          if (!isActive()) return [];
          this.ui.error = extractSchedulingError(error);
          throw error;
        } finally {
          if (isActive()) this.ui.isLoadingProducts = false;
        }
      },

      async saveProduct(product, options = {}) {
        const isActive = this.createContextGuard(options);
        if (!isActive()) return null;
        this.ui.isSaving = true;
        this.ui.error = null;

        try {
          const payload = compactPayload(product);
          const response = payload.id
            ? await SchedulingProductsAPI.update(payload.id, payload)
            : await SchedulingProductsAPI.create(payload);
          if (!isActive()) return null;
          const savedProduct = normalizePayload(response.data);
          this.products = upsertRecord(this.products, savedProduct);
          return savedProduct;
        } catch (error) {
          if (!isActive()) return null;
          this.ui.error = extractSchedulingError(error);
          throw error;
        } finally {
          if (isActive()) this.ui.isSaving = false;
        }
      },

      async deleteProduct(productId, options = {}) {
        const isActive = this.createContextGuard(options);
        if (!isActive()) return false;
        this.ui.isSaving = true;
        this.ui.error = null;

        try {
          await SchedulingProductsAPI.delete(productId);
          if (!isActive()) return false;
          this.products = removeRecord(this.products, productId);
          return true;
        } catch (error) {
          if (!isActive()) return false;
          this.ui.error = extractSchedulingError(error);
          throw error;
        } finally {
          if (isActive()) this.ui.isSaving = false;
        }
      },

      async loadMoyskladStatus(options = {}) {
        const isActive = this.createContextGuard({
          ...options,
          syncWorkspace: true,
        });
        if (!isActive()) return null;

        try {
          const { data } = await SchedulingProductsAPI.getMoyskladStatus();
          if (!isActive()) return null;
          const payload = normalizePayload(data);
          if (payload && typeof payload === 'object') {
            this.moyskladStatus = {
              ...defaultMoyskladStatus(),
              ...payload,
            };
          }
          return this.moyskladStatus;
        } catch (error) {
          if (!isActive()) return null;
          this.ui.error = extractSchedulingError(error);
          throw error;
        }
      },

      async saveMoyskladConfig(config, options = {}) {
        const isActive = this.createContextGuard(options);
        if (!isActive()) return null;
        this.ui.isSaving = true;
        this.ui.error = null;

        try {
          const { data } = await SchedulingProductsAPI.saveMoyskladConfig(
            compactPayload(config)
          );
          if (!isActive()) return null;
          const payload = normalizePayload(data);
          if (payload && typeof payload === 'object') {
            this.moyskladStatus = {
              ...this.moyskladStatus,
              ...payload,
            };
          }
          return this.moyskladStatus;
        } catch (error) {
          if (!isActive()) return null;
          this.ui.error = extractSchedulingError(error);
          throw error;
        } finally {
          if (isActive()) this.ui.isSaving = false;
        }
      },

      async syncMoysklad(syncParams = {}, options = {}) {
        const isActive = this.createContextGuard(options);
        if (!isActive()) return null;
        this.ui.isSyncingMoysklad = true;
        this.ui.error = null;

        try {
          const { data } = await SchedulingProductsAPI.syncMoysklad(
            compactPayload(syncParams)
          );
          if (!isActive()) return null;
          this.products = normalizePayload(data);
          const meta = normalizeMeta(data);
          if (meta?.moysklad) {
            this.moyskladStatus = {
              ...this.moyskladStatus,
              ...meta.moysklad,
            };
          }
          return {
            products: this.products,
            syncSummary: meta?.syncSummary || null,
            moysklad: this.moyskladStatus,
          };
        } catch (error) {
          if (!isActive()) return null;
          this.ui.error = extractSchedulingError(error);
          throw error;
        } finally {
          if (isActive()) this.ui.isSyncingMoysklad = false;
        }
      },

      async loadServices(params = { include_inactive: true }, options = {}) {
        const isActive = this.createContextGuard({
          ...options,
          syncWorkspace: true,
        });
        if (!isActive()) return [];
        this.ui.isLoadingServices = true;
        this.ui.error = null;

        try {
          const { data } = await SchedulingServicesAPI.get(params);
          if (!isActive()) return [];
          this.services = normalizePayload(data);
          return this.services;
        } catch (error) {
          if (!isActive()) return [];
          this.ui.error = extractSchedulingError(error);
          throw error;
        } finally {
          if (isActive()) this.ui.isLoadingServices = false;
        }
      },

      async loadCabinets(params = {}, options = {}) {
        const isActive = this.createContextGuard({
          ...options,
          syncWorkspace: true,
        });
        if (!isActive()) return [];
        this.ui.isLoadingCabinets = true;
        this.ui.error = null;

        try {
          const { data } = await SchedulingCabinetsAPI.get(params);
          if (!isActive()) return [];
          this.cabinets = normalizePayload(data);
          return this.cabinets;
        } catch (error) {
          if (!isActive()) return [];
          this.ui.error = extractSchedulingError(error);
          throw error;
        } finally {
          if (isActive()) this.ui.isLoadingCabinets = false;
        }
      },

      async saveService(service, options = {}) {
        const isActive = this.createContextGuard(options);
        if (!isActive()) return null;
        this.ui.isSaving = true;
        this.ui.error = null;

        try {
          const payload = compactPayload(service);
          const response = payload.id
            ? await SchedulingServicesAPI.update(payload.id, payload)
            : await SchedulingServicesAPI.create(payload);
          if (!isActive()) return null;
          const savedService = normalizePayload(response.data);
          this.services = upsertRecord(this.services, savedService);
          return savedService;
        } catch (error) {
          if (!isActive()) return null;
          this.ui.error = extractSchedulingError(error);
          throw error;
        } finally {
          if (isActive()) this.ui.isSaving = false;
        }
      },

      async deleteService(serviceId, options = {}) {
        const isActive = this.createContextGuard(options);
        if (!isActive()) return false;
        this.ui.isSaving = true;
        this.ui.error = null;

        try {
          await SchedulingServicesAPI.delete(serviceId);
          if (!isActive()) return false;
          this.services = removeRecord(this.services, serviceId);
          return true;
        } catch (error) {
          if (!isActive()) return false;
          this.ui.error = extractSchedulingError(error);
          throw error;
        } finally {
          if (isActive()) this.ui.isSaving = false;
        }
      },

      async loadExceptions(params = {}, options = {}) {
        const isActive = this.createContextGuard({
          ...options,
          syncWorkspace: true,
        });
        if (!isActive()) {
          return { holidays: [], timeOffs: [], workdayOverrides: [] };
        }
        this.ui.isLoadingExceptions = true;
        this.ui.error = null;

        try {
          const [holidaysResponse, overridesResponse, timeOffsResponse] =
            await Promise.all([
              SchedulingExceptionsAPI.getHolidays(params.holidays || {}),
              SchedulingExceptionsAPI.getWorkdayOverrides(
                params.workdayOverrides || {}
              ),
              SchedulingExceptionsAPI.getTimeOffs(params.timeOffs || {}),
            ]);
          if (!isActive()) {
            return { holidays: [], timeOffs: [], workdayOverrides: [] };
          }

          this.holidays = normalizePayload(holidaysResponse.data);
          this.workdayOverrides = normalizePayload(overridesResponse.data);
          this.timeOffs = normalizePayload(timeOffsResponse.data);

          return {
            holidays: this.holidays,
            timeOffs: this.timeOffs,
            workdayOverrides: this.workdayOverrides,
          };
        } catch (error) {
          if (!isActive()) {
            return { holidays: [], timeOffs: [], workdayOverrides: [] };
          }
          this.ui.error = extractSchedulingError(error);
          throw error;
        } finally {
          if (isActive()) this.ui.isLoadingExceptions = false;
        }
      },

      async saveHoliday(holiday, options = {}) {
        const isActive = this.createContextGuard(options);
        if (!isActive()) return null;
        this.ui.isSaving = true;
        this.ui.error = null;

        try {
          const payload = compactPayload(holiday);
          const response = payload.id
            ? await SchedulingExceptionsAPI.updateHoliday(payload.id, payload)
            : await SchedulingExceptionsAPI.createHoliday(payload);
          if (!isActive()) return null;
          const savedHoliday = normalizePayload(response.data);
          this.holidays = upsertRecord(this.holidays, savedHoliday).sort(
            (left, right) => new Date(left.date) - new Date(right.date)
          );
          return savedHoliday;
        } catch (error) {
          if (!isActive()) return null;
          this.ui.error = extractSchedulingError(error);
          throw error;
        } finally {
          if (isActive()) this.ui.isSaving = false;
        }
      },

      async deleteHoliday(id, options = {}) {
        const isActive = this.createContextGuard(options);
        if (!isActive()) return false;
        this.ui.isSaving = true;
        this.ui.error = null;

        try {
          await SchedulingExceptionsAPI.deleteHoliday(id);
          if (!isActive()) return false;
          this.holidays = removeRecord(this.holidays, id);
          return true;
        } catch (error) {
          if (!isActive()) return false;
          this.ui.error = extractSchedulingError(error);
          throw error;
        } finally {
          if (isActive()) this.ui.isSaving = false;
        }
      },

      async saveWorkdayOverride(override, options = {}) {
        const isActive = this.createContextGuard(options);
        if (!isActive()) return null;
        this.ui.isSaving = true;
        this.ui.error = null;

        try {
          const payload = compactPayload(override);
          const response = payload.id
            ? await SchedulingExceptionsAPI.updateWorkdayOverride(
                payload.id,
                payload
              )
            : await SchedulingExceptionsAPI.createWorkdayOverride(payload);
          if (!isActive()) return null;
          const savedOverride = normalizePayload(response.data);
          this.workdayOverrides = upsertRecord(
            this.workdayOverrides,
            savedOverride
          );
          return savedOverride;
        } catch (error) {
          if (!isActive()) return null;
          this.ui.error = extractSchedulingError(error);
          throw error;
        } finally {
          if (isActive()) this.ui.isSaving = false;
        }
      },

      async deleteWorkdayOverride(id, options = {}) {
        const isActive = this.createContextGuard(options);
        if (!isActive()) return false;
        this.ui.isSaving = true;
        this.ui.error = null;

        try {
          await SchedulingExceptionsAPI.deleteWorkdayOverride(id);
          if (!isActive()) return false;
          this.workdayOverrides = removeRecord(this.workdayOverrides, id);
          return true;
        } catch (error) {
          if (!isActive()) return false;
          this.ui.error = extractSchedulingError(error);
          throw error;
        } finally {
          if (isActive()) this.ui.isSaving = false;
        }
      },

      async saveTimeOff(timeOff, options = {}) {
        const isActive = this.createContextGuard(options);
        if (!isActive()) return null;
        this.ui.isSaving = true;
        this.ui.error = null;

        try {
          const payload = compactPayload(timeOff);
          const response = payload.id
            ? await SchedulingExceptionsAPI.updateTimeOff(payload.id, payload)
            : await SchedulingExceptionsAPI.createTimeOff(payload);
          if (!isActive()) return null;
          const savedTimeOff = normalizePayload(response.data);
          this.timeOffs = upsertRecord(this.timeOffs, savedTimeOff);
          return savedTimeOff;
        } catch (error) {
          if (!isActive()) return null;
          this.ui.error = extractSchedulingError(error);
          throw error;
        } finally {
          if (isActive()) this.ui.isSaving = false;
        }
      },

      async deleteTimeOff(id, options = {}) {
        const isActive = this.createContextGuard(options);
        if (!isActive()) return false;
        this.ui.isSaving = true;
        this.ui.error = null;

        try {
          await SchedulingExceptionsAPI.deleteTimeOff(id);
          if (!isActive()) return false;
          this.timeOffs = removeRecord(this.timeOffs, id);
          return true;
        } catch (error) {
          if (!isActive()) return false;
          this.ui.error = extractSchedulingError(error);
          throw error;
        } finally {
          if (isActive()) this.ui.isSaving = false;
        }
      },
    },
  }
);

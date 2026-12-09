<script setup>
import {
  computed,
  inject,
  onBeforeUnmount,
  onMounted,
  reactive,
  ref,
  watch,
} from 'vue';
import { useI18n } from 'vue-i18n';
import { routeLocationKey } from 'vue-router';
import { OnClickOutside } from '@vueuse/components';

import { useAlert } from 'dashboard/composables';
import Button from 'dashboard/components-next/button/Button.vue';
import DsTable from 'dashboard/components-next/ds/DsTable.vue';
import Icon from 'dashboard/components-next/icon/Icon.vue';
import Input from 'dashboard/components-next/input/Input.vue';
import PaginationFooter from 'dashboard/components-next/pagination/PaginationFooter.vue';
import Spinner from 'dashboard/components-next/spinner/Spinner.vue';
import Switch from 'dashboard/components-next/switch/Switch.vue';
import TextArea from 'dashboard/components-next/textarea/TextArea.vue';
import SchedulingDurationInput from 'dashboard/components-next/Scheduling/SchedulingDurationInput.vue';
import SchedulingDrawer from 'dashboard/components-next/Scheduling/SchedulingDrawer.vue';
import SchedulingEmptyState from 'dashboard/components-next/Scheduling/SchedulingEmptyState.vue';
import SchedulingErrorState from 'dashboard/components-next/Scheduling/SchedulingErrorState.vue';
import SchedulingFormFieldGroup from 'dashboard/components-next/Scheduling/SchedulingFormFieldGroup.vue';
import SchedulingMoneyInput from 'dashboard/components-next/Scheduling/SchedulingMoneyInput.vue';
import CatalogSortMenu from 'dashboard/components-next/Scheduling/CatalogSortMenu.vue';
import SchedulingPageHeader from 'dashboard/components-next/Scheduling/SchedulingPageHeader.vue';
import {
  formatSchedulingErrorMessage,
  isDeletedFromScheduling,
  toIntegerNumeric,
} from 'dashboard/stores/scheduling/shared';
import { formatCurrency } from '../helpers';
import {
  buildServicePriceRows,
  buildServicePricesPayload,
  resolveDraftServicePrice,
} from '../servicePricing';
import { MAX_DURATION_MINUTES } from '../constants';
import { useSchedulingReferencesStore } from 'dashboard/stores/scheduling/references';

const { t } = useI18n();

const referencesStore = useSchedulingReferencesStore();
const route = routeLocationKey ? inject(routeLocationKey, null) : null;
const currentAccountId = computed(() => route?.params?.accountId ?? null);
let pageDisposed = false;
let workspaceGeneration = 0;

const createPageContextGuard = () => {
  const accountId = currentAccountId.value;
  const pageGeneration = workspaceGeneration;
  const storeGuard = referencesStore.createContextGuard?.({
    workspaceId: accountId,
  });

  return () =>
    !pageDisposed &&
    pageGeneration === workspaceGeneration &&
    currentAccountId.value === accountId &&
    (storeGuard ? storeGuard() : true);
};

const LIST_PAGE_SIZE = 25;

const serviceDrawerOpen = ref(false);
const searchQuery = ref('');
const selectedStatus = ref('all');
const filterPopoverOpen = ref(false);
const activeSort = ref('name');
const activeOrdering = ref('');
const hasExplicitSort = ref(false);
const listCurrentPage = ref(1);

const serviceForm = reactive({
  active: true,
  basePrice: 0,
  category: '',
  description: '',
  direction: '',
  durationMin: 30,
  id: null,
  name: '',
  prices: [],
  serviceType: '',
});

const formatErrorMessage = error => formatSchedulingErrorMessage(error, t);

const pageErrorDescription = computed(() =>
  formatErrorMessage(referencesStore.ui.error)
);

const serviceCards = computed(() => referencesStore.services);
const resources = computed(() => referencesStore.resources);
const pricingResources = computed(() =>
  referencesStore.resources.filter(
    resource => !isDeletedFromScheduling(resource)
  )
);

const statusFilterOptions = computed(() => [
  { value: 'all', label: t('SCHEDULING.SERVICES.FILTERS.ALL') },
  { value: 'active', label: t('SCHEDULING.SERVICES.FILTERS.ACTIVE') },
  { value: 'inactive', label: t('SCHEDULING.SERVICES.FILTERS.INACTIVE') },
]);

const serviceSortOptions = computed(() => [
  { value: 'name', label: t('SCHEDULING.SERVICES.NAME') },
  { value: 'duration', label: t('SCHEDULING.SERVICES.DURATION') },
  { value: 'basePrice', label: t('SCHEDULING.SERVICES.BASE_PRICE_TABLE') },
  { value: 'status', label: t('SCHEDULING.GENERAL.STATUS') },
]);

const activeFilterChips = computed(() => {
  if (selectedStatus.value === 'all') return [];
  const match = statusFilterOptions.value.find(
    option => option.value === selectedStatus.value
  );
  return [
    {
      key: 'status',
      label: match?.label || selectedStatus.value,
    },
  ];
});

const hasActiveSearchOrFilters = computed(
  () => Boolean(searchQuery.value.trim()) || selectedStatus.value !== 'all'
);

const filteredServices = computed(() => {
  const query = searchQuery.value.trim().toLowerCase();

  const matching = serviceCards.value.filter(service => {
    if (selectedStatus.value === 'active' && !service.active) return false;
    if (selectedStatus.value === 'inactive' && service.active) return false;
    if (!query) return true;

    const haystack = [
      service.name,
      service.serviceType,
      service.category,
      service.direction,
      service.description,
    ]
      .filter(Boolean)
      .join(' ')
      .toLowerCase();

    return haystack.includes(query);
  });

  if (!hasExplicitSort.value) return matching;
  const direction = activeOrdering.value === '-' ? -1 : 1;
  return [...matching].sort((a, b) => {
    if (activeSort.value === 'duration') {
      return (
        (Number(a.durationMin || 0) - Number(b.durationMin || 0)) * direction
      );
    }
    if (activeSort.value === 'basePrice') {
      return (Number(a.basePrice || 0) - Number(b.basePrice || 0)) * direction;
    }
    if (activeSort.value === 'status') {
      return (
        (Number(Boolean(b.active)) - Number(Boolean(a.active))) * direction
      );
    }
    return (
      String(a.name || '').localeCompare(String(b.name || ''), 'ru') * direction
    );
  });
});

const handleSortChange = ({ sort, order }) => {
  activeSort.value = sort;
  activeOrdering.value = order;
  hasExplicitSort.value = true;
};

const closeFilterPopover = () => {
  filterPopoverOpen.value = false;
};

const toggleFilterPopover = () => {
  filterPopoverOpen.value = !filterPopoverOpen.value;
};

const resetPopoverFilters = () => {
  selectedStatus.value = 'all';
};

const resetAllFilters = () => {
  searchQuery.value = '';
  selectedStatus.value = 'all';
  filterPopoverOpen.value = false;
};

const paginatedServices = computed(() => {
  const startIndex = (listCurrentPage.value - 1) * LIST_PAGE_SIZE;
  return filteredServices.value.slice(startIndex, startIndex + LIST_PAGE_SIZE);
});

const showPaginationFooter = computed(
  () =>
    !referencesStore.ui.isLoadingServices &&
    !referencesStore.ui.isLoadingResources &&
    !referencesStore.ui.error &&
    filteredServices.value.length > 0
);

watch([searchQuery, selectedStatus, activeSort, activeOrdering], () => {
  listCurrentPage.value = 1;
});

watch(
  () => filteredServices.value.length,
  total => {
    const maxPage = Math.max(1, Math.ceil(total / LIST_PAGE_SIZE));
    if (listCurrentPage.value > maxPage) {
      listCurrentPage.value = maxPage;
    }
  }
);

const serviceColumns = computed(() => [
  {
    key: 'name',
    label: t('SCHEDULING.SERVICES.NAME'),
    headerClass: 'w-[34%]',
    cellClass: 'py-1.5',
  },
  {
    key: 'duration',
    label: t('SCHEDULING.SERVICES.DURATION_TABLE'),
    numeric: true,
    align: 'end',
  },
  {
    key: 'basePrice',
    label: t('SCHEDULING.SERVICES.BASE_PRICE_TABLE'),
    numeric: true,
    align: 'end',
  },
  {
    key: 'pricing',
    label: t('SCHEDULING.SERVICES.PRICING_TITLE'),
    cellClass: 'py-1.5',
  },
  {
    key: 'status',
    label: t('SCHEDULING.GENERAL.STATUS'),
  },
  {
    key: 'actions',
    label: '',
    align: 'end',
    headerClass: 'w-28',
    cellClass: 'w-28',
  },
]);

const initializePriceRows = prices =>
  buildServicePriceRows(pricingResources.value, prices);

const resetForm = () => {
  Object.assign(serviceForm, {
    active: true,
    basePrice: 0,
    category: '',
    description: '',
    direction: '',
    durationMin: 30,
    id: null,
    name: '',
    prices: initializePriceRows([]),
    serviceType: '',
  });
};

const openCreateService = () => {
  resetForm();
  serviceDrawerOpen.value = true;
};

const openEditService = service => {
  Object.assign(serviceForm, {
    active: service.active,
    basePrice: service.basePrice || 0,
    category: service.category || '',
    description: service.description || '',
    direction: service.direction || '',
    durationMin: service.durationMin || 30,
    id: service.id,
    name: service.name,
    prices: initializePriceRows(service.prices || []),
    serviceType: service.serviceType || '',
  });
  serviceDrawerOpen.value = true;
};

const closeDrawer = () => {
  serviceDrawerOpen.value = false;
  resetForm();
};

const handlePriceActiveChange = (priceRow, nextActive) => {
  priceRow.active = nextActive;
  priceRow.price = resolveDraftServicePrice({
    active: nextActive,
    basePrice: serviceForm.basePrice,
    price: priceRow.price,
  });
};

const saveService = async () => {
  const isActive = createPageContextGuard();
  try {
    const saved = await referencesStore.saveService({
      active: serviceForm.active,
      base_price: toIntegerNumeric(serviceForm.basePrice, 'base_price') || 0,
      category: serviceForm.category,
      description: serviceForm.description,
      direction: serviceForm.direction,
      duration_min:
        toIntegerNumeric(serviceForm.durationMin, 'duration_min') || 30,
      id: serviceForm.id,
      name: serviceForm.name,
      prices: buildServicePricesPayload(
        serviceForm.prices,
        serviceForm.basePrice
      ),
      service_type: serviceForm.serviceType,
    });
    if (!isActive() || saved === null) return;
    useAlert(t('SCHEDULING.SERVICES.SUCCESS_SAVE'));
    closeDrawer();
  } catch (error) {
    if (isActive()) useAlert(formatErrorMessage(error));
  }
};

const toggleActive = async service => {
  const isActive = createPageContextGuard();
  try {
    const saved = await referencesStore.saveService({
      active: !service.active,
      base_price: service.basePrice,
      category: service.category,
      description: service.description,
      direction: service.direction,
      duration_min: service.durationMin,
      id: service.id,
      name: service.name,
      service_type: service.serviceType,
    });
    if (!isActive() || saved === null) return;
    useAlert(t('SCHEDULING.SERVICES.SUCCESS_SAVE'));
  } catch (error) {
    if (isActive()) useAlert(formatErrorMessage(error));
  }
};

const deleteService = async service => {
  const isActive = createPageContextGuard();
  try {
    const deleted = await referencesStore.deleteService(service.id);
    if (!isActive() || deleted === false) return;
    useAlert(t('SCHEDULING.SERVICES.SUCCESS_DELETE'));
  } catch (error) {
    if (isActive()) useAlert(formatErrorMessage(error));
  }
};

const servicePriceSummary = service => {
  const activePrices = (service.prices || []).filter(price => price.active);
  if (!activePrices.length) return '—';

  return activePrices
    .slice(0, 2)
    .map(price => {
      const resourceName =
        resources.value.find(resource => resource.id === price.resourceId)
          ?.name || `#${price.resourceId}`;
      return `${resourceName}: ${formatCurrency(price.price)}`;
    })
    .join(' · ');
};

const loadPageData = async () => {
  referencesStore.syncWorkspaceContext?.(currentAccountId.value);
  const isActive = createPageContextGuard();
  await Promise.all([
    referencesStore.loadResources({ include_inactive: true }),
    referencesStore.loadServices({ include_inactive: true }),
  ]);
  if (!isActive()) return;
  if (!serviceForm.prices.length) {
    serviceForm.prices = initializePriceRows([]);
  }
};

watch(currentAccountId, (nextAccountId, previousAccountId) => {
  if (nextAccountId !== previousAccountId) {
    workspaceGeneration += 1;
    referencesStore.syncWorkspaceContext?.(nextAccountId);
    filterPopoverOpen.value = false;
    closeDrawer();
    loadPageData();
  }
});

onMounted(loadPageData);

onBeforeUnmount(() => {
  pageDisposed = true;
  workspaceGeneration += 1;
  filterPopoverOpen.value = false;
  closeDrawer();
  referencesStore.invalidateContext?.();
});
</script>

<template>
  <section class="flex h-full w-full flex-col overflow-hidden bg-n-surface-1">
    <SchedulingPageHeader :title="$t('SCHEDULING.NAV.SERVICES')">
      <template #actions>
        <div class="flex min-w-0 flex-wrap items-center gap-2 sm:flex-nowrap">
          <Input
            :model-value="searchQuery"
            type="search"
            size="sm"
            :placeholder="$t('SCHEDULING.SERVICES.SEARCH_PLACEHOLDER')"
            :custom-input-class="[
              '!h-8 bg-n-solid-1 ltr:!pl-3 ltr:!pr-8 !py-1 rtl:!pr-3 rtl:!pl-8',
            ]"
            class="w-56 min-w-0"
            data-test="services-search-input"
            @update:model-value="searchQuery = $event"
          >
            <template #suffix>
              <Icon
                icon="i-lucide-search"
                class="pointer-events-none absolute top-1/2 size-4 -translate-y-1/2 text-n-slate-10 dark:text-n-slate-11 ltr:right-2 rtl:left-2"
              />
            </template>
          </Input>
        </div>

        <div class="flex shrink-0 items-center gap-2">
          <OnClickOutside class="relative" @trigger="closeFilterPopover">
            <Button
              icon="i-lucide-list-filter"
              color="slate"
              size="sm"
              variant="ghost"
              class="relative w-8"
              :class="filterPopoverOpen ? 'bg-n-alpha-2' : ''"
              :aria-label="$t('SCHEDULING.SERVICES.FILTERS.BUTTON')"
              :aria-expanded="filterPopoverOpen"
              data-test="services-filter-trigger"
              @click.stop="toggleFilterPopover"
            >
              <div
                v-if="activeFilterChips.length"
                class="absolute top-0 right-0 size-2 rounded-full bg-n-brand-solid"
              />
            </Button>

            <Transition
              enter-active-class="transition duration-150 ease-out origin-top-right"
              enter-from-class="scale-95 opacity-0"
              enter-to-class="scale-100 opacity-100"
              leave-active-class="transition duration-100 ease-in origin-top-right"
              leave-from-class="scale-100 opacity-100"
              leave-to-class="scale-95 opacity-0"
            >
              <div
                v-if="filterPopoverOpen"
                data-test="services-filter-popover"
                class="absolute ltr:right-0 rtl:left-0 top-full z-40 mt-2 w-72 overflow-hidden rounded-xl border border-n-weak bg-n-solid-2 shadow-lg"
                @click.stop
              >
                <div class="flex flex-col gap-3 p-4">
                  <span class="text-xs font-medium text-n-slate-10">
                    {{ $t('SCHEDULING.SERVICES.FILTERS.STATUS') }}
                  </span>
                  <div
                    class="flex flex-wrap gap-1.5"
                    role="radiogroup"
                    :aria-label="$t('SCHEDULING.SERVICES.FILTERS.STATUS')"
                  >
                    <button
                      v-for="option in statusFilterOptions"
                      :key="option.value"
                      type="button"
                      role="radio"
                      :aria-checked="selectedStatus === option.value"
                      :data-test="`services-status-option-${option.value}`"
                      class="rounded-lg border px-2.5 py-1 text-xs font-medium transition-colors"
                      :class="
                        selectedStatus === option.value
                          ? 'border-n-brand/40 bg-n-brand/10 text-n-brand'
                          : 'border-n-weak bg-n-surface-1 text-n-slate-11 hover:border-n-slate-6 hover:text-n-slate-12'
                      "
                      @click="selectedStatus = option.value"
                    >
                      {{ option.label }}
                    </button>
                  </div>
                </div>

                <div
                  class="flex items-center justify-between border-t border-n-weak px-4 py-2.5"
                >
                  <Button
                    size="xs"
                    color="slate"
                    variant="ghost"
                    :disabled="!activeFilterChips.length"
                    :label="$t('SCHEDULING.SERVICES.FILTERS.RESET')"
                    data-test="services-popover-reset"
                    @click="resetPopoverFilters"
                  />
                  <Button
                    size="xs"
                    color="slate"
                    variant="faded"
                    :label="$t('SCHEDULING.SERVICES.FILTERS.DONE')"
                    data-test="services-popover-done"
                    @click="closeFilterPopover"
                  />
                </div>
              </div>
            </Transition>
          </OnClickOutside>

          <CatalogSortMenu
            :active-sort="activeSort"
            :active-ordering="activeOrdering"
            :options="serviceSortOptions"
            data-test="services-sort-menu"
            @update:sort="handleSortChange"
          />

          <div class="h-4 w-px bg-n-weak" />

          <Button
            size="sm"
            icon="i-lucide-plus"
            :label="$t('SCHEDULING.SERVICES.ADD')"
            data-test="add-service-button"
            @click="openCreateService"
          />
        </div>
      </template>
    </SchedulingPageHeader>

    <div
      v-if="activeFilterChips.length"
      data-test="services-active-filters"
      class="flex shrink-0 flex-wrap items-center gap-1.5 border-b border-n-weak bg-n-surface-1 px-6 py-2"
    >
      <button
        v-for="chip in activeFilterChips"
        :key="chip.key"
        type="button"
        :data-test="`services-filter-chip-${chip.key}`"
        class="inline-flex max-w-56 items-center gap-1 rounded-md bg-n-brand/10 px-2 py-0.5 text-xs font-medium text-n-brand transition-colors hover:bg-n-brand/15"
        :aria-label="`${$t('SCHEDULING.SERVICES.FILTERS.REMOVE')}: ${chip.label}`"
        @click="resetPopoverFilters"
      >
        <span class="truncate">{{ chip.label }}</span>
        <span class="i-lucide-x size-3 shrink-0" aria-hidden="true" />
      </button>
      <button
        type="button"
        data-test="services-reset-filters"
        class="px-1 py-0.5 text-xs font-medium text-n-slate-11 hover:text-n-slate-12"
        @click="resetPopoverFilters"
      >
        {{ $t('SCHEDULING.SERVICES.FILTERS.RESET') }}
      </button>
    </div>

    <main class="min-h-0 flex-1 overflow-auto bg-n-surface-1">
      <div
        v-if="
          referencesStore.ui.isLoadingServices ||
          referencesStore.ui.isLoadingResources
        "
        class="flex justify-center px-6 py-16"
      >
        <Spinner class="!w-8 !h-8" />
      </div>

      <div v-else-if="referencesStore.ui.error" class="px-6 py-6">
        <SchedulingErrorState
          :title="$t('SCHEDULING.GENERAL.ERROR_TITLE')"
          :description="pageErrorDescription"
          @retry="
            Promise.all([
              referencesStore.loadResources({ include_inactive: true }),
              referencesStore.loadServices({ include_inactive: true }),
            ])
          "
        />
      </div>

      <div v-else-if="filteredServices.length === 0" class="px-6 py-6">
        <SchedulingEmptyState
          :title="
            hasActiveSearchOrFilters
              ? $t('SCHEDULING.SERVICES.FILTERS.EMPTY_FILTERED_TITLE')
              : $t('SCHEDULING.SERVICES.EMPTY_TITLE')
          "
          :description="
            hasActiveSearchOrFilters
              ? $t('SCHEDULING.SERVICES.FILTERS.EMPTY_FILTERED_DESCRIPTION')
              : $t('SCHEDULING.SERVICES.EMPTY_DESCRIPTION')
          "
          :action-label="
            hasActiveSearchOrFilters
              ? $t('SCHEDULING.SERVICES.FILTERS.RESET')
              : $t('SCHEDULING.SERVICES.ADD')
          "
          @action="
            hasActiveSearchOrFilters ? resetAllFilters() : openCreateService()
          "
        />
      </div>

      <div v-else class="w-full">
        <DsTable
          variant="workspace"
          data-test="services-table"
          :columns="serviceColumns"
          :rows="paginatedServices"
          :show-empty-state="false"
          clickable-rows
          :caption="$t('SCHEDULING.NAV.SERVICES')"
          @row-click="({ row }) => openEditService(row)"
        >
          <template #cell-name="{ row }">
            <div class="flex min-w-0 max-w-[24rem] flex-col">
              <span
                :title="row.name"
                class="truncate text-heading-3 leading-tight text-n-slate-12"
              >
                {{ row.name }}
              </span>
              <span
                v-if="
                  [row.serviceType, row.category, row.direction].filter(Boolean)
                    .length
                "
                class="mt-0.5 truncate text-label-small leading-tight text-n-slate-11"
              >
                {{
                  [row.serviceType, row.category, row.direction]
                    .filter(Boolean)
                    .join(' · ')
                }}
              </span>
            </div>
          </template>

          <template #cell-duration="{ row }">
            <span class="text-body-main tabular-nums text-n-slate-11">
              {{ row.durationMin }} {{ $t('SCHEDULING.GENERAL.MINUTES') }}
            </span>
          </template>

          <template #cell-basePrice="{ row }">
            <span
              class="text-body-main font-medium tabular-nums text-n-slate-12"
            >
              {{ formatCurrency(row.basePrice) }}
            </span>
          </template>

          <template #cell-pricing="{ row }">
            <div class="flex min-w-0 max-w-[16rem] flex-col">
              <span
                class="truncate text-body-main leading-tight text-n-slate-12"
              >
                {{ servicePriceSummary(row) }}
              </span>
              <span
                class="mt-0.5 truncate text-label-small leading-tight text-n-slate-11"
              >
                {{ (row.prices || []).filter(price => price.active).length }}
                {{ $t('SCHEDULING.SERVICES.ACTIVE_PRICES_COUNT') }}
              </span>
            </div>
          </template>

          <template #cell-status="{ row }">
            <span
              class="inline-flex items-center rounded-md px-2 py-0.5 text-label-small font-medium"
              :class="
                row.active
                  ? 'bg-n-teal-3 text-n-teal-11'
                  : 'bg-n-alpha-2 text-n-slate-11'
              "
            >
              {{
                row.active
                  ? $t('SCHEDULING.GENERAL.ACTIVE')
                  : $t('SCHEDULING.GENERAL.INACTIVE')
              }}
            </span>
          </template>

          <template #cell-actions="{ row }">
            <div class="flex items-center justify-end gap-1" @click.stop>
              <Button
                size="xs"
                variant="ghost"
                color="slate"
                icon="i-lucide-pencil"
                :aria-label="$t('SCHEDULING.GENERAL.EDIT')"
                :title="$t('SCHEDULING.GENERAL.EDIT')"
                @click="openEditService(row)"
              />
              <Button
                size="xs"
                variant="ghost"
                color="slate"
                icon="i-lucide-power"
                :aria-label="
                  row.active
                    ? $t('SCHEDULING.GENERAL.DEACTIVATE')
                    : $t('SCHEDULING.GENERAL.ACTIVATE')
                "
                :title="
                  row.active
                    ? $t('SCHEDULING.GENERAL.DEACTIVATE')
                    : $t('SCHEDULING.GENERAL.ACTIVATE')
                "
                @click="toggleActive(row)"
              />
              <Button
                size="xs"
                variant="ghost"
                color="ruby"
                icon="i-lucide-trash-2"
                :aria-label="$t('SCHEDULING.GENERAL.DELETE')"
                :title="$t('SCHEDULING.GENERAL.DELETE')"
                @click="deleteService(row)"
              />
            </div>
          </template>
        </DsTable>
      </div>
    </main>

    <footer v-if="showPaginationFooter" class="shrink-0">
      <PaginationFooter
        compact
        data-test="services-pagination-footer"
        class="w-full"
        :current-page="listCurrentPage"
        :total-items="filteredServices.length"
        :items-per-page="LIST_PAGE_SIZE"
        @update:current-page="listCurrentPage = $event"
      />
    </footer>

    <SchedulingDrawer
      v-model="serviceDrawerOpen"
      width="xl"
      :title="
        serviceForm.id
          ? $t('SCHEDULING.SERVICES.EDIT')
          : $t('SCHEDULING.SERVICES.ADD')
      "
      :confirm-label="$t('SCHEDULING.GENERAL.SAVE')"
      :is-loading="referencesStore.ui.isSaving"
      :disable-confirm="!serviceForm.name"
      @close="closeDrawer"
      @confirm="saveService"
    >
      <div class="flex flex-col gap-6">
        <SchedulingFormFieldGroup
          :framed="false"
          :title="$t('SCHEDULING.SERVICES.BASIC')"
          :description="$t('SCHEDULING.SERVICES.BASIC_DESCRIPTION')"
        >
          <template #headerActions>
            <label class="flex items-center gap-2 text-sm text-n-slate-12">
              <Switch v-model="serviceForm.active" />
              <span>{{ $t('SCHEDULING.GENERAL.ACTIVE') }}</span>
            </label>
          </template>

          <div class="grid gap-4 md:grid-cols-2">
            <Input
              v-model="serviceForm.name"
              :label="$t('SCHEDULING.SERVICES.NAME')"
            />
            <SchedulingMoneyInput
              v-model="serviceForm.basePrice"
              min="0"
              :label="$t('SCHEDULING.SERVICES.BASE_PRICE')"
            />
            <SchedulingDurationInput
              v-model="serviceForm.durationMin"
              min="5"
              :max="MAX_DURATION_MINUTES"
              :label="$t('SCHEDULING.SERVICES.DURATION')"
            />
            <Input
              v-model="serviceForm.category"
              :label="$t('SCHEDULING.SERVICES.CATEGORY')"
            />
            <Input
              v-model="serviceForm.direction"
              :label="$t('SCHEDULING.SERVICES.DIRECTION')"
            />
            <Input
              v-model="serviceForm.serviceType"
              :label="$t('SCHEDULING.SERVICES.TYPE')"
            />
          </div>
        </SchedulingFormFieldGroup>

        <SchedulingFormFieldGroup
          :framed="false"
          class="border-t border-n-weak pt-6"
          :title="$t('SCHEDULING.SERVICES.PRICING_TITLE')"
          :description="$t('SCHEDULING.SERVICES.PRICING_DESCRIPTION')"
        >
          <div class="flex flex-col divide-y divide-n-weak">
            <div
              v-for="price in serviceForm.prices"
              :key="price.resourceId"
              class="grid gap-4 py-3 lg:grid-cols-[minmax(0,1.2fr)_180px]"
            >
              <div class="flex flex-col gap-1">
                <span class="text-sm font-medium text-n-slate-12">
                  {{ price.resourceName }}
                </span>
                <label class="flex items-center gap-2 text-sm text-n-slate-12">
                  <Switch
                    v-model="price.active"
                    @change="handlePriceActiveChange(price, $event)"
                  />
                  <span>{{ $t('SCHEDULING.GENERAL.ACTIVE') }}</span>
                </label>
              </div>
              <SchedulingMoneyInput
                v-model="price.price"
                min="0"
                :label="$t('SCHEDULING.SERVICES.PRICE')"
              />
            </div>
          </div>
        </SchedulingFormFieldGroup>

        <SchedulingFormFieldGroup
          :framed="false"
          class="border-t border-n-weak pt-6"
        >
          <TextArea
            v-model="serviceForm.description"
            auto-height
            :label="$t('SCHEDULING.GENERAL.DESCRIPTION')"
          />
        </SchedulingFormFieldGroup>
      </div>
    </SchedulingDrawer>
  </section>
</template>

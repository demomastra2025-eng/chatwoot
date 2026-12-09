<script setup>
import { ref, computed, onMounted, reactive, watch } from 'vue';
import { useRoute, useRouter } from 'vue-router';
import { useI18n } from 'vue-i18n';
import { useUISettings } from 'dashboard/composables/useUISettings';
import { useAlert } from 'dashboard/composables';
import { debounce } from '@chatwoot/utils';
import { useCompaniesStore } from 'dashboard/stores/companies';
import CompaniesListLayout from 'dashboard/components-next/Companies/CompaniesListLayout.vue';
import CompaniesTable from 'dashboard/components-next/Companies/CompaniesTable.vue';
import CompanyPreviewDrawer from 'dashboard/components-next/Companies/CompanyPreviewDrawer.vue';
import CreateCompanyDialog from 'dashboard/components-next/Companies/CompanyForm/CreateCompanyDialog.vue';
import ConfirmCompanyDeleteDialog from 'dashboard/components-next/Companies/CompanyDetail/ConfirmCompanyDeleteDialog.vue';
import Button from 'dashboard/components-next/button/Button.vue';
import Spinner from 'dashboard/components-next/spinner/Spinner.vue';

const DEFAULT_SORT_FIELD = 'name';
const DEBOUNCE_DELAY = 300;
const COMPANIES_PER_PAGE = 25;

const companiesStore = useCompaniesStore();

const route = useRoute();
const router = useRouter();
const { t } = useI18n();
const createCompanyDialogRef = ref(null);
const confirmDeleteDialogRef = ref(null);
const companyPendingDelete = ref(null);
const activeCompanyId = ref(null);
const drawerReturnFocusElement = ref(null);
const selectedCompanyIds = ref([]);

const { updateUISettings, uiSettings } = useUISettings();

const companies = computed(() => companiesStore.getCompaniesList);
const meta = computed(() => companiesStore.getMeta);
const uiFlags = computed(() => companiesStore.getUIFlags);

const searchQuery = computed(() => route.query?.search || '');
const searchValue = ref(searchQuery.value);
const pageNumber = computed(() => Number(route.query?.page) || 1);
const companyUiActionQueriesReady = ref(false);

const parseSortSettings = (sortString = '') => {
  const hasDescending = sortString.startsWith('-');
  const sortField = hasDescending ? sortString.slice(1) : sortString;
  return {
    sort: sortField || DEFAULT_SORT_FIELD,
    order: hasDescending ? '-' : '',
  };
};

const { companies_sort_by: companySortBy = DEFAULT_SORT_FIELD } =
  uiSettings.value ?? {};
const sortPreference = route.query?.sort || companySortBy;
const { sort: initialSort, order: initialOrder } =
  parseSortSettings(sortPreference);

const sortState = reactive({
  activeSort: initialSort,
  activeOrdering: initialOrder,
});

const activeSort = computed(() => sortState.activeSort);
const activeOrdering = computed(() => sortState.activeOrdering);

const isFetchingList = computed(() => uiFlags.value.fetchingList);
const isDeletingCompany = computed(() => uiFlags.value.deletingItem);

const activeCompany = computed(() => {
  if (!activeCompanyId.value) return null;
  return (
    companies.value.find(
      company => Number(company.id) === Number(activeCompanyId.value)
    ) || null
  );
});

const visibleCompanyIds = computed(() =>
  companies.value.map(company => company.id)
);

const clearSelection = () => {
  selectedCompanyIds.value = [];
};

const toggleSelectAll = shouldSelect => {
  const current = new Set(selectedCompanyIds.value);
  if (shouldSelect) {
    visibleCompanyIds.value.forEach(id => current.add(id));
  } else {
    visibleCompanyIds.value.forEach(id => current.delete(id));
  }
  selectedCompanyIds.value = Array.from(current);
};

const toggleCompanySelection = ({ id, value }) => {
  const isSelected = selectedCompanyIds.value.includes(id);
  const shouldSelect = value ?? !isSelected;

  if (shouldSelect && !isSelected) {
    selectedCompanyIds.value = [...selectedCompanyIds.value, id];
  } else if (!shouldSelect && isSelected) {
    selectedCompanyIds.value = selectedCompanyIds.value.filter(
      companyId => companyId !== id
    );
  }
};

const closeCompanyDrawer = () => {
  activeCompanyId.value = null;
};

const handleSelectCompany = company => {
  if (!company?.id) return;
  const rowTrigger = document.querySelector(
    `[data-company-row-trigger="${company.id}"]`
  );
  const activeElement = document.activeElement;
  const fallbackTrigger =
    activeElement instanceof HTMLElement &&
    activeElement !== document.body &&
    activeElement !== document.documentElement &&
    !activeElement.closest('[data-test-id="ds-preview-drawer"]')
      ? activeElement
      : null;
  drawerReturnFocusElement.value =
    rowTrigger instanceof HTMLElement ? rowTrigger : fallbackTrigger;
  activeCompanyId.value = company.id;
};

const buildSortAttr = () =>
  `${sortState.activeOrdering}${sortState.activeSort}`;

const sortParam = computed(() => buildSortAttr());

const updateURLParams = (page, search = '', sort = '') => {
  const query = {
    ...route.query,
    page: page.toString(),
  };

  if (search) {
    query.search = search;
  } else {
    delete query.search;
  }

  if (sort) {
    query.sort = sort;
  } else {
    delete query.sort;
  }

  router.replace({ query });
};

const fetchCompanies = async (page, search, sort) => {
  const currentPage = page ?? pageNumber.value;
  const currentSearch = search ?? searchQuery.value;
  const currentSort = sort ?? sortParam.value;

  // Only update URL if arguments were explicitly provided
  if (page !== undefined || search !== undefined || sort !== undefined) {
    updateURLParams(currentPage, currentSearch, currentSort);
  }

  if (currentSearch) {
    await companiesStore.search({
      search: currentSearch,
      page: currentPage,
      sort: currentSort,
    });
  } else {
    await companiesStore.get({
      page: currentPage,
      sort: currentSort,
    });
  }
};

const onSearch = debounce(query => {
  searchValue.value = query;
  clearSelection();
  closeCompanyDrawer();
  fetchCompanies(1, query, sortParam.value);
}, DEBOUNCE_DELAY);

const onPageChange = page => {
  closeCompanyDrawer();
  fetchCompanies(page, searchValue.value, sortParam.value);
};

const openCreateCompanyDialog = prefill => {
  createCompanyDialogRef.value?.openWithPrefill(prefill || null);
};

const showCompany = companyId => {
  router.push({
    name: 'companies_dashboard_show',
    params: {
      accountId: route.params.accountId,
      companyId,
    },
  });
};

const createCompany = async company => {
  try {
    const createdCompany = await companiesStore.create(company);

    useAlert(t('COMPANIES.FORM.SUCCESS.CREATE'));
    createCompanyDialogRef.value?.onSuccess?.();
    showCompany(createdCompany.id);
  } catch {
    useAlert(t('COMPANIES.FORM.ERROR.CREATE'));
  }
};

const openDeleteCompanyDialog = company => {
  if (!company?.id) return;
  companyPendingDelete.value = company;
  confirmDeleteDialogRef.value?.dialogRef?.open?.();
};

const handleDeleteCompany = async () => {
  const target = companyPendingDelete.value;
  if (!target?.id) return;

  try {
    await companiesStore.delete(target.id);
    if (Number(activeCompanyId.value) === Number(target.id)) {
      closeCompanyDrawer();
    }
    selectedCompanyIds.value = selectedCompanyIds.value.filter(
      id => Number(id) !== Number(target.id)
    );
    useAlert(t('COMPANIES.DETAIL.DELETE.MESSAGES.SUCCESS'));
    confirmDeleteDialogRef.value?.dialogRef?.close?.();
    companyPendingDelete.value = null;
    const remainingCount = Math.max(0, Number(meta.value?.totalCount || 0) - 1);
    const maxPage = Math.max(1, Math.ceil(remainingCount / COMPANIES_PER_PAGE));
    const targetPage = Math.min(pageNumber.value, maxPage);
    await fetchCompanies(targetPage, searchValue.value, sortParam.value);
    if (
      companies.value.length === 0 &&
      Number(meta.value?.totalCount || 0) > 0 &&
      targetPage > 1
    ) {
      const fallbackPage = Math.max(
        1,
        Math.ceil(Number(meta.value.totalCount) / COMPANIES_PER_PAGE)
      );
      if (fallbackPage < targetPage) {
        await fetchCompanies(fallbackPage, searchValue.value, sortParam.value);
      }
    }
  } catch {
    useAlert(t('COMPANIES.DETAIL.DELETE.MESSAGES.ERROR'));
  }
};

const handleSort = async ({ sort, order }) => {
  Object.assign(sortState, { activeSort: sort, activeOrdering: order });
  closeCompanyDrawer();

  await updateUISettings({
    companies_sort_by: buildSortAttr(),
  });

  fetchCompanies(1, searchValue.value, buildSortAttr());
};

const queryValue = key => {
  const value = route.query[key];
  return Array.isArray(value) ? value[0] : value;
};

const numericQueryValue = key => {
  const value = Number(queryValue(key));
  return Number.isFinite(value) && value > 0 ? value : '';
};

const companyPrefillKeys = [
  'action',
  'companyId',
  'description',
  'domain',
  'name',
  'source',
];

const clearCompanyPrefillQuery = async () => {
  const nextQuery = { ...route.query };
  companyPrefillKeys.forEach(key => {
    delete nextQuery[key];
  });

  await router.replace({ query: nextQuery });
};

const consumeCompanyPrefillQuery = async () => {
  if (queryValue('action') !== 'new') return;

  openCreateCompanyDialog({
    name: queryValue('name') || '',
    domain: queryValue('domain') || '',
    description: queryValue('description') || '',
  });
  await clearCompanyPrefillQuery();
};

const consumeCompanyOpenQuery = async () => {
  const companyId = numericQueryValue('companyId');
  if (!companyId) return false;

  try {
    if (!companies.value.some(company => Number(company.id) === companyId)) {
      await companiesStore.show(companyId);
    }

    companiesStore.resetCompanyDetailState?.();
    showCompany(companyId);
  } catch {
    useAlert(t('COMPANIES.FORM.ERROR.UPDATE'));
  } finally {
    await clearCompanyPrefillQuery();
  }

  return true;
};

onMounted(async () => {
  searchValue.value = searchQuery.value;
  await fetchCompanies();
  if (!(await consumeCompanyOpenQuery())) {
    await consumeCompanyPrefillQuery();
  }
  companyUiActionQueriesReady.value = true;
});

watch(companies, list => {
  if (
    activeCompanyId.value &&
    !list.some(company => Number(company.id) === Number(activeCompanyId.value))
  ) {
    closeCompanyDrawer();
  }
});

watch(
  () => [
    route.query?.companyId,
    route.query?.action,
    route.query?.source,
    route.query?.name,
    route.query?.domain,
    route.query?.description,
  ],
  async () => {
    if (!companyUiActionQueriesReady.value) return;
    if (await consumeCompanyOpenQuery()) return;
    await consumeCompanyPrefillQuery();
  }
);
</script>

<template>
  <CompaniesListLayout
    :search-value="searchValue"
    :header-title="t('COMPANIES.HEADER')"
    :create-button-label="t('COMPANIES.ACTIONS.ADD')"
    :current-page="pageNumber"
    :total-items="Number(meta.totalCount || 0)"
    :active-sort="activeSort"
    :active-ordering="activeOrdering"
    :show-pagination-footer="!!companies.length"
    @update:current-page="onPageChange"
    @update:sort="handleSort"
    @search="onSearch"
    @create="openCreateCompanyDialog"
  >
    <template #toolbar>
      <div
        v-if="selectedCompanyIds.length"
        data-test-id="companies-selection-bar"
        class="flex shrink-0 items-center justify-between gap-3 border-b border-n-weak bg-n-blue-2/70 px-6 py-2"
      >
        <span class="text-heading-3 tabular-nums text-n-slate-12">
          {{
            t('COMPANIES.TABLE.SELECTED_COUNT', {
              count: selectedCompanyIds.length,
            })
          }}
        </span>
        <Button
          size="sm"
          variant="ghost"
          color="slate"
          :label="t('COMPANIES.TABLE.CLEAR_SELECTION')"
          @click="clearSelection"
        />
      </div>
    </template>

    <div
      v-if="isFetchingList && !companies.length"
      class="flex items-center justify-center py-12 text-n-slate-11"
    >
      <Spinner />
    </div>
    <div
      v-else-if="companies.length === 0"
      class="flex items-center justify-center py-12"
    >
      <span class="text-body-main text-n-slate-11">{{
        t('COMPANIES.EMPTY_STATE.TITLE')
      }}</span>
    </div>
    <CompaniesTable
      v-else
      :companies="companies"
      :selected-company-ids="selectedCompanyIds"
      :active-company-id="activeCompanyId"
      :active-sort="activeSort"
      :active-ordering="activeOrdering"
      :is-loading="isFetchingList"
      @toggle-company="toggleCompanySelection"
      @toggle-all="toggleSelectAll"
      @select-company="handleSelectCompany"
      @sort="handleSort"
    />

    <template #drawer>
      <CompanyPreviewDrawer
        :company="activeCompany"
        :return-focus-element="drawerReturnFocusElement"
        @close="closeCompanyDrawer"
        @open-profile="showCompany"
        @delete-company="openDeleteCompanyDialog"
      />
    </template>
  </CompaniesListLayout>
  <CreateCompanyDialog ref="createCompanyDialogRef" @create="createCompany" />
  <ConfirmCompanyDeleteDialog
    ref="confirmDeleteDialogRef"
    :company="companyPendingDelete || {}"
    :is-loading="isDeletingCompany"
    @confirm="handleDeleteCompany"
  />
</template>

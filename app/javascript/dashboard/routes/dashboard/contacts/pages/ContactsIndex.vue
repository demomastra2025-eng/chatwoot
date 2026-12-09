<script setup>
import { onMounted, computed, ref, reactive, watch } from 'vue';
import { useRoute, useRouter } from 'vue-router';
import { useI18n } from 'vue-i18n';
import { useStore, useMapGetter } from 'dashboard/composables/store';
import { useAlert } from 'dashboard/composables';
import { debounce } from '@chatwoot/utils';
import { useUISettings } from 'dashboard/composables/useUISettings';
import filterQueryGenerator from 'dashboard/helper/filterQueryGenerator';
import { labelDisplayTitle } from 'dashboard/helper/labels';

import ContactsListLayout from 'dashboard/components-next/Contacts/ContactsListLayout.vue';
import ContactEmptyState from 'dashboard/components-next/Contacts/EmptyState/ContactEmptyState.vue';
import ContactPreviewDrawer from 'dashboard/components-next/Contacts/ContactPreviewDrawer.vue';
import Spinner from 'dashboard/components-next/spinner/Spinner.vue';
import ContactsList from 'dashboard/components-next/Contacts/Pages/ContactsList.vue';
import ContactsBulkActionBar from '../components/ContactsBulkActionBar.vue';
import Dialog from 'dashboard/components-next/dialog/Dialog.vue';
import BulkActionsAPI from 'dashboard/api/bulkActions';
import {
  normalizeContactSortField,
  parseContactSortSettings,
} from 'dashboard/components-next/Contacts/contactSort';

const DEBOUNCE_DELAY = 300;

const store = useStore();
const route = useRoute();
const router = useRouter();
const { t } = useI18n();

const { updateUISettings, uiSettings } = useUISettings();

const contacts = useMapGetter('contacts/getContactsList');
const uiFlags = useMapGetter('contacts/getUIFlags');
const customViewsUiFlags = useMapGetter('customViews/getUIFlags');
const segments = useMapGetter('customViews/getContactCustomViews');
const appliedFilters = useMapGetter('contacts/getAppliedContactFilters');
const meta = useMapGetter('contacts/getMeta');
const labels = useMapGetter('labels/getLabels');

const searchQuery = computed(() => route.query?.search);
const companyQuery = computed(() => route.query?.company || '');
const searchValue = ref(searchQuery.value || '');
const companyFilterValue = ref(companyQuery.value || '');
const pageNumber = computed(() => Number(route.query?.page) || 1);
const contactUiActionQueriesReady = ref(false);
// For infinite scroll in search, track page internally
const searchPageNumber = ref(1);
const contactsListLayoutRef = ref(null);
const isLoadingMore = ref(false);
const activeContactId = ref(null);
const drawerReturnFocusElement = ref(null);

const parseSortSettings = sortString => parseContactSortSettings(sortString);

const { contacts_sort_by: contactSortBy = '' } = uiSettings.value ?? {};
const { sort: initialSort, order: initialOrder } =
  parseSortSettings(contactSortBy);

const sortState = reactive({
  activeSort: initialSort,
  activeOrdering: initialOrder,
});

const activeLabel = computed(() => route.params.label);
const activeLabelDisplayTitle = computed(() => {
  if (!activeLabel.value) return '';
  const label = labels.value.find(record => record.title === activeLabel.value);
  return labelDisplayTitle(label || activeLabel.value);
});
const activeSegmentId = computed(() => route.params.segmentId);
const isFetchingList = computed(
  () => uiFlags.value.isFetching || customViewsUiFlags.value.isFetching
);
const currentPage = computed(() => Number(meta.value?.currentPage) || 1);
const totalItems = computed(() => meta.value?.count);
const hasMore = computed(() => meta.value?.hasMore ?? false);
const isSearchView = computed(() => !!searchQuery.value);

const selectedContactIds = ref([]);
const isBulkActionLoading = ref(false);
const bulkDeleteDialogRef = ref(null);
const selectedCount = computed(() => selectedContactIds.value.length);
const bulkDeleteDialogTitle = computed(() =>
  selectedCount.value > 1
    ? t('CONTACTS_BULK_ACTIONS.DELETE_DIALOG.TITLE')
    : t('CONTACTS_BULK_ACTIONS.DELETE_DIALOG.SINGULAR_TITLE')
);
const bulkDeleteDialogDescription = computed(() =>
  selectedCount.value > 1
    ? t('CONTACTS_BULK_ACTIONS.DELETE_DIALOG.DESCRIPTION', {
        count: selectedCount.value,
      })
    : t('CONTACTS_BULK_ACTIONS.DELETE_DIALOG.SINGULAR_DESCRIPTION')
);
const bulkDeleteDialogConfirmLabel = computed(() =>
  selectedCount.value > 1
    ? t('CONTACTS_BULK_ACTIONS.DELETE_DIALOG.CONFIRM_MULTIPLE')
    : t('CONTACTS_BULK_ACTIONS.DELETE_DIALOG.CONFIRM_SINGLE')
);
const hasSelection = computed(() => selectedCount.value > 0);
const activeSegment = computed(() => {
  if (!activeSegmentId.value) return undefined;
  return segments.value.find(view => view.id === Number(activeSegmentId.value));
});

const hasContacts = computed(() => contacts.value.length > 0);
const companyFilterOptions = computed(() => {
  const companyNames = [
    ...new Set(
      contacts.value
        .map(contact => contact.additionalAttributes?.companyName)
        .filter(Boolean)
    ),
  ].sort((a, b) => a.localeCompare(b));

  return companyNames.map(company => ({
    label: company,
    value: company,
  }));
});
const filteredContacts = computed(() => {
  if (!companyFilterValue.value) return contacts.value;

  return contacts.value.filter(
    contact =>
      contact.additionalAttributes?.companyName === companyFilterValue.value
  );
});
const activeContact = computed(() => {
  if (!activeContactId.value) return null;
  return (
    filteredContacts.value.find(
      contact => Number(contact.id) === Number(activeContactId.value)
    ) || null
  );
});
const headerTotalItems = computed(() => {
  if (companyFilterValue.value) return filteredContacts.value.length;
  if (isSearchView.value) {
    return hasMore.value ? null : filteredContacts.value.length;
  }
  return totalItems.value;
});
const isContactIndexView = computed(
  () => route.name === 'contacts_dashboard_index' && pageNumber.value === 1
);
const isActiveView = computed(() => route.name === 'contacts_dashboard_active');
const hasAppliedFilters = computed(() => {
  return appliedFilters.value.length > 0;
});

const showEmptyStateLayout = computed(() => {
  return (
    !searchQuery.value &&
    !hasContacts.value &&
    isContactIndexView.value &&
    !hasAppliedFilters.value
  );
});
const showEmptyText = computed(() => {
  return (
    (searchQuery.value ||
      companyFilterValue.value ||
      hasAppliedFilters.value ||
      !isContactIndexView.value) &&
    !filteredContacts.value.length
  );
});

const headerTitle = computed(() => {
  if (searchQuery.value) return t('CONTACTS_LAYOUT.HEADER.SEARCH_TITLE');
  if (isActiveView.value) return t('CONTACTS_LAYOUT.HEADER.ACTIVE_TITLE');
  if (activeSegmentId.value) return activeSegment.value?.name;
  if (activeLabel.value) return `#${activeLabelDisplayTitle.value}`;
  return t('CONTACTS_LAYOUT.HEADER.TITLE');
});

const emptyStateMessage = computed(() => {
  if (isActiveView.value)
    return t('CONTACTS_LAYOUT.EMPTY_STATE.ACTIVE_EMPTY_STATE_TITLE');
  if (!searchQuery.value || hasAppliedFilters.value)
    return t('CONTACTS_LAYOUT.EMPTY_STATE.LIST_EMPTY_STATE_TITLE');
  return t('CONTACTS_LAYOUT.EMPTY_STATE.SEARCH_EMPTY_STATE_TITLE');
});

const visibleContactIds = computed(() =>
  filteredContacts.value.map(contact => contact.id)
);

const clearSelection = () => {
  selectedContactIds.value = [];
};

const closeContactDrawer = () => {
  activeContactId.value = null;
};

const handleSelectContact = contact => {
  if (!contact?.id) return;
  const rowTrigger = document.querySelector(
    `[data-contact-row-trigger="${contact.id}"]`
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
  activeContactId.value = contact.id;
};

const openContactProfile = async id => {
  const routeTypes = {
    contacts_dashboard_segments_index: ['contacts_edit_segment', 'segmentId'],
    contacts_dashboard_labels_index: ['contacts_edit_label', 'label'],
  };
  const [name, paramKey] = routeTypes[route.name] || ['contacts_edit'];
  const params = {
    contactId: id,
    ...(paramKey && { [paramKey]: route.params[paramKey] }),
  };

  await router.push({ name, params, query: route.query });
};

const openBulkDeleteDialog = () => {
  if (!selectedContactIds.value.length || isBulkActionLoading.value) return;
  bulkDeleteDialogRef.value?.open?.();
};

const toggleSelectAll = shouldSelect => {
  const currentSelection = new Set(selectedContactIds.value);
  if (shouldSelect) {
    visibleContactIds.value.forEach(id => currentSelection.add(id));
  } else {
    visibleContactIds.value.forEach(id => currentSelection.delete(id));
  }
  selectedContactIds.value = Array.from(currentSelection);
};

const toggleContactSelection = ({ id, value }) => {
  const isAlreadySelected = selectedContactIds.value.includes(id);
  const shouldSelect = value ?? !isAlreadySelected;

  if (shouldSelect && !isAlreadySelected) {
    selectedContactIds.value = [...selectedContactIds.value, id];
  } else if (!shouldSelect && isAlreadySelected) {
    selectedContactIds.value = selectedContactIds.value.filter(
      contactId => contactId !== id
    );
  }
};

const updatePageParam = (page, search = '', company = '') => {
  const query = {
    ...route.query,
    page: page.toString(),
    ...(search ? { search } : {}),
    ...(company ? { company } : {}),
  };

  if (!search) {
    delete query.search;
  }
  if (!company) {
    delete query.company;
  }

  if (
    String(route.query?.page || '') === String(query.page || '') &&
    String(route.query?.search || '') === String(query.search || '') &&
    String(route.query?.company || '') === String(query.company || '')
  ) {
    return;
  }

  router.replace({ query });
};

const buildSortAttr = () =>
  `${sortState.activeOrdering}${sortState.activeSort}`;

const getCommonFetchParams = (page = 1) => ({
  page,
  sortAttr: buildSortAttr(),
  label: activeLabel.value,
});

const fetchContacts = async (page = 1, options = {}) => {
  const { clearSelection: shouldClearSelection = true } = options;
  if (shouldClearSelection) {
    clearSelection();
  }
  await store.dispatch('contacts/clearContactFilters');
  await store.dispatch('contacts/get', getCommonFetchParams(page));
  updatePageParam(page, searchValue.value, companyFilterValue.value);
};

const fetchSavedOrAppliedFilteredContact = async (
  payload,
  page = 1,
  options = {}
) => {
  if (!activeSegmentId.value && !hasAppliedFilters.value) return;

  const { clearSelection: shouldClearSelection = true } = options;
  if (shouldClearSelection) {
    clearSelection();
  }

  await store.dispatch('contacts/filter', {
    ...getCommonFetchParams(page),
    queryPayload: payload,
  });
  updatePageParam(page, searchValue.value, companyFilterValue.value);
};

const fetchActiveContacts = async (page = 1, options = {}) => {
  const { clearSelection: shouldClearSelection = true } = options;
  if (shouldClearSelection) {
    clearSelection();
  }

  await store.dispatch('contacts/clearContactFilters');
  await store.dispatch('contacts/active', {
    page,
    sortAttr: buildSortAttr(),
  });
  updatePageParam(page, searchValue.value, companyFilterValue.value);
};

const searchContacts = debounce(
  async (value, page = 1, append = false, options = {}) => {
    const { clearSelection: shouldClearSelection = true } = options;

    if (!append) {
      searchPageNumber.value = 1;
      closeContactDrawer();

      if (shouldClearSelection) {
        clearSelection();
      }
    }
    await store.dispatch('contacts/clearContactFilters');
    searchValue.value = value;

    if (!value) {
      updatePageParam(page, '', companyFilterValue.value);
      await fetchContacts(page, { clearSelection: false });
      return;
    }

    updatePageParam(page, value, companyFilterValue.value);
    await store.dispatch('contacts/search', {
      ...getCommonFetchParams(page),
      search: encodeURIComponent(value),
      append,
    });
    searchPageNumber.value = page;
  },
  DEBOUNCE_DELAY
);

const loadMoreSearchResults = async () => {
  if (!hasMore.value || isLoadingMore.value) return;

  isLoadingMore.value = true;
  const nextPage = searchPageNumber.value + 1;

  await store.dispatch('contacts/search', {
    ...getCommonFetchParams(nextPage),
    search: encodeURIComponent(searchValue.value),
    append: true,
  });

  searchPageNumber.value = nextPage;
  isLoadingMore.value = false;
};

const fetchContactsBasedOnContext = async (page, options = {}) => {
  const { clearSelection: shouldClearSelection = true } = options;
  if (shouldClearSelection) {
    clearSelection();
  }
  updatePageParam(page, searchValue.value, companyFilterValue.value);
  if (isFetchingList.value) return;
  if (searchQuery.value) {
    await searchContacts(searchQuery.value, page, false, {
      clearSelection: shouldClearSelection,
    });
    return;
  }
  // Reset the search value when we change the view
  searchValue.value = '';
  // If we're on the active route, fetch active contacts
  if (isActiveView.value) {
    await fetchActiveContacts(page, {
      clearSelection: shouldClearSelection,
    });
    return;
  }
  // If there are applied filters or active segment with query
  if (
    (hasAppliedFilters.value || activeSegment.value?.query) &&
    !activeLabel.value
  ) {
    const queryPayload =
      activeSegment.value?.query || filterQueryGenerator(appliedFilters.value);
    await fetchSavedOrAppliedFilteredContact(queryPayload, page, {
      clearSelection: shouldClearSelection,
    });
    return;
  }
  // Default case: fetch regular contacts + label
  await fetchContacts(page, {
    clearSelection: shouldClearSelection,
  });
};

const updateCompanyFilter = value => {
  companyFilterValue.value = value || '';
  clearSelection();
  closeContactDrawer();
  updatePageParam(1, searchValue.value, companyFilterValue.value);
};

const onPageChange = page => {
  closeContactDrawer();
  return fetchContactsBasedOnContext(page, { clearSelection: false });
};

const assignLabels = async labelTitles => {
  if (!labelTitles.length || !selectedContactIds.value.length) {
    return;
  }

  isBulkActionLoading.value = true;
  try {
    await BulkActionsAPI.create({
      type: 'Contact',
      ids: selectedContactIds.value,
      labels: { add: labelTitles },
    });
    useAlert(t('CONTACTS_BULK_ACTIONS.ASSIGN_LABELS_SUCCESS'));
    clearSelection();
    await fetchContactsBasedOnContext(pageNumber.value);
  } catch (error) {
    useAlert(t('CONTACTS_BULK_ACTIONS.ASSIGN_LABELS_FAILED'));
  } finally {
    isBulkActionLoading.value = false;
  }
};

const deleteContacts = async () => {
  if (!selectedContactIds.value.length) {
    return;
  }

  isBulkActionLoading.value = true;
  try {
    await BulkActionsAPI.create({
      type: 'Contact',
      ids: selectedContactIds.value,
      action_name: 'delete',
    });
    if (selectedContactIds.value.includes(activeContactId.value)) {
      closeContactDrawer();
    }
    useAlert(t('CONTACTS_BULK_ACTIONS.DELETE_SUCCESS'));
    clearSelection();
    await fetchContactsBasedOnContext(pageNumber.value);
    bulkDeleteDialogRef.value?.close?.();
  } catch (error) {
    useAlert(t('CONTACTS_BULK_ACTIONS.DELETE_FAILED'));
  } finally {
    isBulkActionLoading.value = false;
  }
};

const handleSort = async ({ sort, order }) => {
  Object.assign(sortState, {
    activeSort: normalizeContactSortField(sort),
    activeOrdering: order,
  });
  closeContactDrawer();

  await updateUISettings({
    contacts_sort_by: buildSortAttr(),
  });

  if (searchQuery.value) {
    await searchContacts(searchValue.value, pageNumber.value, false, {
      clearSelection: false,
    });
    return;
  }

  if (isActiveView.value) {
    await fetchActiveContacts();
    return;
  }

  await (activeSegmentId.value || hasAppliedFilters.value
    ? fetchSavedOrAppliedFilteredContact(
        activeSegmentId.value
          ? activeSegment.value?.query
          : filterQueryGenerator(appliedFilters.value)
      )
    : fetchContacts());
};

const queryValue = key => {
  const value = route.query[key];
  return Array.isArray(value) ? value[0] : value;
};

const contactPrefillKeys = [
  'action',
  'companyName',
  'email',
  'name',
  'phoneNumber',
  'source',
];

const clearContactPrefillQuery = async () => {
  const nextQuery = { ...route.query };
  contactPrefillKeys.forEach(key => {
    delete nextQuery[key];
  });

  await router.replace({ query: nextQuery });
};

const buildContactPrefill = () => ({
  name: queryValue('name') || '',
  email: queryValue('email') || '',
  phoneNumber: queryValue('phoneNumber') || '',
  additionalAttributes: {
    companyName: queryValue('companyName') || '',
  },
});

const consumeContactPrefillQuery = async () => {
  if (queryValue('action') !== 'new') return;

  contactsListLayoutRef.value?.openCreateNewContactDialog(
    buildContactPrefill()
  );
  await clearContactPrefillQuery();
};

const createContact = async contact => {
  await store.dispatch('contacts/create', contact);
};

watch(hasSelection, value => {
  if (!value) {
    bulkDeleteDialogRef.value?.close?.();
  }
});

watch(
  () => uiSettings.value?.contacts_sort_by,
  newSortBy => {
    if (newSortBy) {
      const { sort, order } = parseSortSettings(newSortBy);
      sortState.activeSort = sort;
      sortState.activeOrdering = order;
    }
  },
  { immediate: true }
);

watch(
  [activeLabel, activeSegment, isActiveView],
  () => {
    closeContactDrawer();
    fetchContactsBasedOnContext(pageNumber.value);
  },
  { deep: true }
);

watch(searchQuery, value => {
  if (isFetchingList.value) return;
  searchValue.value = value || '';
  // Reset the view if there is search query when we click on the sidebar group
  if (value === undefined) {
    if (
      isActiveView.value ||
      activeLabel.value ||
      activeSegment.value ||
      hasAppliedFilters.value
    )
      return;
    fetchContacts();
  }
});

watch(companyQuery, value => {
  companyFilterValue.value = value || '';
  closeContactDrawer();
});

watch(filteredContacts, list => {
  if (
    activeContactId.value &&
    !list.some(contact => Number(contact.id) === Number(activeContactId.value))
  ) {
    closeContactDrawer();
  }
});

onMounted(async () => {
  if (!activeSegmentId.value) {
    if (searchQuery.value) {
      await searchContacts(searchQuery.value, pageNumber.value, false, {
        clearSelection: false,
      });
      await consumeContactPrefillQuery();
      contactUiActionQueriesReady.value = true;
      return;
    }
    if (isActiveView.value) {
      await fetchActiveContacts(pageNumber.value);
      await consumeContactPrefillQuery();
      contactUiActionQueriesReady.value = true;
      return;
    }
    await fetchContacts(pageNumber.value);
  } else if (activeSegment.value && activeSegmentId.value) {
    await fetchSavedOrAppliedFilteredContact(
      activeSegment.value.query,
      pageNumber.value
    );
  }

  await consumeContactPrefillQuery();
  contactUiActionQueriesReady.value = true;
});

watch(
  () => [
    route.query?.action,
    route.query?.source,
    route.query?.name,
    route.query?.email,
    route.query?.phoneNumber,
    route.query?.companyName,
  ],
  async () => {
    if (!contactUiActionQueriesReady.value) return;
    await consumeContactPrefillQuery();
  }
);
</script>

<template>
  <div
    class="m-0 flex h-full flex-1 flex-col justify-between overflow-hidden bg-n-surface-1"
  >
    <ContactsListLayout
      ref="contactsListLayoutRef"
      :search-value="searchValue"
      :company-filter-value="companyFilterValue"
      :company-filter-options="companyFilterOptions"
      :header-title="headerTitle"
      :current-page="currentPage"
      :total-items="headerTotalItems"
      :show-pagination-footer="
        !isFetchingList && hasContacts && !isSearchView && !companyFilterValue
      "
      :active-sort="sortState.activeSort"
      :active-ordering="sortState.activeOrdering"
      :active-segment="activeSegment"
      :segments-id="activeSegmentId"
      :is-fetching-list="isFetchingList"
      :has-applied-filters="hasAppliedFilters"
      :use-infinite-scroll="isSearchView"
      :has-more="hasMore"
      :is-loading-more="isLoadingMore"
      @update:current-page="onPageChange"
      @search="
        value => searchContacts(value, 1, false, { clearSelection: false })
      "
      @update:company-filter="updateCompanyFilter"
      @update:sort="handleSort"
      @apply-filter="fetchSavedOrAppliedFilteredContact"
      @clear-filters="fetchContacts"
      @load-more="loadMoreSearchResults"
    >
      <template #toolbar>
        <ContactsBulkActionBar
          v-if="hasSelection"
          :visible-contact-ids="visibleContactIds"
          :selected-contact-ids="selectedContactIds"
          :is-loading="isBulkActionLoading"
          @toggle-all="toggleSelectAll"
          @clear-selection="clearSelection"
          @assign-labels="assignLabels"
          @delete-selected="openBulkDeleteDialog"
        />
      </template>

      <div
        v-if="isFetchingList && !hasContacts"
        class="flex items-center justify-center py-12 text-n-slate-11"
      >
        <Spinner />
      </div>

      <template v-else>
        <ContactEmptyState
          v-if="showEmptyStateLayout"
          class="pt-14"
          :title="t('CONTACTS_LAYOUT.EMPTY_STATE.TITLE')"
          :subtitle="t('CONTACTS_LAYOUT.EMPTY_STATE.SUBTITLE')"
          :button-label="t('CONTACTS_LAYOUT.EMPTY_STATE.BUTTON_LABEL')"
          @create="createContact"
        />

        <div
          v-else-if="showEmptyText"
          class="flex items-center justify-center py-12"
        >
          <span class="text-body-main text-n-slate-11">
            {{ emptyStateMessage }}
          </span>
        </div>

        <template v-else>
          <ContactsList
            :contacts="filteredContacts"
            :selected-contact-ids="selectedContactIds"
            :active-contact-id="activeContactId"
            :active-sort="sortState.activeSort"
            :active-ordering="sortState.activeOrdering"
            :is-loading="isFetchingList"
            @toggle-contact="toggleContactSelection"
            @toggle-all="toggleSelectAll"
            @select-contact="handleSelectContact"
            @sort="handleSort"
            @filter-company="updateCompanyFilter"
          />
          <Dialog
            v-if="selectedCount"
            ref="bulkDeleteDialogRef"
            type="alert"
            :title="bulkDeleteDialogTitle"
            :description="bulkDeleteDialogDescription"
            :confirm-button-label="bulkDeleteDialogConfirmLabel"
            :is-loading="isBulkActionLoading"
            @confirm="deleteContacts"
          />
        </template>
      </template>

      <template #drawer>
        <ContactPreviewDrawer
          :contact="activeContact"
          :return-focus-element="drawerReturnFocusElement"
          @close="closeContactDrawer"
          @open-profile="openContactProfile"
        />
      </template>
    </ContactsListLayout>
  </div>
</template>

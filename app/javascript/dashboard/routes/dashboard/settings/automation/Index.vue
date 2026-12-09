<script setup>
import { computed, onMounted, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import { picoSearch } from '@scmmishra/pico-search';
import { messageStamp } from 'shared/helpers/timeHelper';
import { useAlert } from 'dashboard/composables';
import { parseAPIErrorResponse } from 'dashboard/store/utils/api';
import { useStoreGetters, useStore } from 'dashboard/composables/store';
import Button from 'dashboard/components-next/button/Button.vue';
import Icon from 'dashboard/components-next/icon/Icon.vue';
import Input from 'dashboard/components-next/input/Input.vue';
import ToggleSwitch from 'dashboard/components-next/switch/Switch.vue';
import DsPageHeader from 'dashboard/components-next/ds/DsPageHeader.vue';
import DsTable from 'dashboard/components-next/ds/DsTable.vue';
import PaginationFooter from 'dashboard/components-next/pagination/PaginationFooter.vue';
import AddAutomationRule from './AddAutomationRule.vue';
import EditAutomationRule from './EditAutomationRule.vue';

const ITEMS_PER_PAGE = 25;

const getters = useStoreGetters();
const store = useStore();
const { t } = useI18n();
const confirmDialog = ref(null);

const loading = ref({});
const addDialogRef = ref(null);
const editDialogRef = ref(null);
const showDeleteConfirmationPopup = ref(false);
const selectedAutomation = ref({});
const searchQuery = ref('');
const currentPage = ref(1);
const toggleModalTitle = ref(t('AUTOMATION.TOGGLE.ACTIVATION_TITLE'));
const toggleModalDescription = ref(
  t('AUTOMATION.TOGGLE.ACTIVATION_DESCRIPTION')
);

const records = computed(() => getters['automations/getAutomations'].value);

const filteredRecords = computed(() => {
  const query = searchQuery.value.trim();
  if (!query) return records.value;
  return picoSearch(records.value, query, ['name', 'description']);
});

const totalPages = computed(() =>
  Math.max(1, Math.ceil(filteredRecords.value.length / ITEMS_PER_PAGE))
);

const paginatedRecords = computed(() => {
  const start = (currentPage.value - 1) * ITEMS_PER_PAGE;
  return filteredRecords.value.slice(start, start + ITEMS_PER_PAGE);
});

watch(searchQuery, () => {
  currentPage.value = 1;
});

watch(totalPages, nextTotal => {
  if (currentPage.value > nextTotal) {
    currentPage.value = nextTotal;
  }
});

const uiFlags = computed(() => getters['automations/getUIFlags'].value);
const accountId = computed(() => getters.getCurrentAccountId.value);

const deleteConfirmText = computed(
  () => `${t('AUTOMATION.DELETE.CONFIRM.YES')} ${selectedAutomation.value.name}`
);

const deleteRejectText = computed(
  () => `${t('AUTOMATION.DELETE.CONFIRM.NO')} ${selectedAutomation.value.name}`
);

const deleteMessage = computed(() => ` ${selectedAutomation.value.name}?`);

const isSLAEnabled = computed(() =>
  getters['accounts/isFeatureEnabledonAccount'].value(accountId.value, 'sla')
);

onMounted(() => {
  store.dispatch('inboxes/get');
  store.dispatch('agents/get');
  store.dispatch('contacts/get');
  store.dispatch('teams/get');
  store.dispatch('labels/get');
  store.dispatch('campaigns/get');
  store.dispatch('automations/get');
  if (isSLAEnabled.value) {
    store.dispatch('sla/get');
  }
});

const readableDate = date => (date ? messageStamp(date, 'LLL d, yyyy') : '-');
const readableDateWithTime = date =>
  date ? messageStamp(date, 'LLL d, yyyy hh:mm a') : '';

const openAddPopup = () => {
  addDialogRef.value?.open();
};
const hideAddPopup = () => {
  addDialogRef.value?.close();
};

const openEditPopup = response => {
  selectedAutomation.value = { ...response };
  editDialogRef.value?.open();
};
const hideEditPopup = () => {
  editDialogRef.value?.close();
};

const openDeletePopup = response => {
  hideEditPopup();
  selectedAutomation.value = response;
  showDeleteConfirmationPopup.value = true;
};
const closeDeletePopup = () => {
  showDeleteConfirmationPopup.value = false;
};

const deleteAutomation = async id => {
  try {
    await store.dispatch('automations/delete', id);
    useAlert(t('AUTOMATION.DELETE.API.SUCCESS_MESSAGE'));
  } catch (error) {
    useAlert(t('AUTOMATION.DELETE.API.ERROR_MESSAGE'));
  } finally {
    loading.value[id] = false;
  }
};
const confirmDeletion = () => {
  loading.value[selectedAutomation.value.id] = true;
  closeDeletePopup();
  deleteAutomation(selectedAutomation.value.id);
};
const cloneAutomation = async response => {
  if (!response?.id) return;
  hideEditPopup();
  loading.value[response.id] = true;
  try {
    await store.dispatch('automations/clone', response.id);
    useAlert(t('AUTOMATION.CLONE.API.SUCCESS_MESSAGE'));
    store.dispatch('automations/get');
  } catch (error) {
    useAlert(t('AUTOMATION.CLONE.API.ERROR_MESSAGE'));
  } finally {
    loading.value[response.id] = false;
  }
};

const submitAutomation = async (payload, mode) => {
  try {
    const action =
      mode === 'edit' ? 'automations/update' : 'automations/create';
    const successMessage =
      mode === 'edit'
        ? t('AUTOMATION.EDIT.API.SUCCESS_MESSAGE')
        : t('AUTOMATION.ADD.API.SUCCESS_MESSAGE');
    await store.dispatch(action, payload);
    useAlert(successMessage);
    hideAddPopup();
    hideEditPopup();
  } catch (error) {
    const fallbackMessage =
      mode === 'edit'
        ? t('AUTOMATION.EDIT.API.ERROR_MESSAGE')
        : t('AUTOMATION.ADD.API.ERROR_MESSAGE');
    useAlert(parseAPIErrorResponse(error) || fallbackMessage);
  }
};

const toggleAutomation = async ({ id, name, status }) => {
  try {
    if (status) {
      toggleModalTitle.value = t('AUTOMATION.TOGGLE.DEACTIVATION_TITLE');
      toggleModalDescription.value = t(
        'AUTOMATION.TOGGLE.DEACTIVATION_DESCRIPTION',
        {
          automationName: name,
        }
      );
    } else {
      toggleModalTitle.value = t('AUTOMATION.TOGGLE.ACTIVATION_TITLE');
      toggleModalDescription.value = t(
        'AUTOMATION.TOGGLE.ACTIVATION_DESCRIPTION',
        {
          automationName: name,
        }
      );
    }

    const ok = await confirmDialog.value.showConfirmation();
    if (ok) {
      await store.dispatch('automations/update', {
        id,
        active: !status,
      });
      const message = status
        ? t('AUTOMATION.TOGGLE.DEACTIVATION_SUCCESFUL')
        : t('AUTOMATION.TOGGLE.ACTIVATION_SUCCESFUL');
      useAlert(message);
    }
  } catch (error) {
    useAlert(t('AUTOMATION.EDIT.API.ERROR_MESSAGE'));
  }
};

const tableColumns = computed(() => [
  {
    key: 'name',
    label: t('AUTOMATION.LIST.TABLE_HEADER.NAME'),
    headerClass: 'w-[32%]',
  },
  {
    key: 'description',
    label: t('AUTOMATION.LIST.TABLE_HEADER.DESCRIPTION'),
    headerClass: 'w-[40%]',
  },
  {
    key: 'created_on',
    label: t('AUTOMATION.LIST.TABLE_HEADER.CREATED_ON'),
    headerClass: 'w-[16%]',
  },
  {
    key: 'active',
    label: t('AUTOMATION.LIST.TABLE_HEADER.ACTIVE'),
    align: 'right',
    headerClass: 'w-[12%]',
    cellClass: 'text-right',
  },
]);
</script>

<template>
  <section class="flex h-full w-full flex-col overflow-hidden bg-n-surface-1">
    <DsPageHeader :title="$t('AUTOMATION.HEADER')">
      <template #actions>
        <Input
          v-model="searchQuery"
          type="search"
          size="sm"
          :placeholder="$t('AUTOMATION.SEARCH_PLACEHOLDER')"
          :custom-input-class="[
            '!h-8 bg-n-solid-1 ltr:!pl-3 ltr:!pr-8 !py-1 rtl:!pr-3 rtl:!pl-8',
          ]"
          class="w-56 min-w-0"
          data-test="automation-search-input"
        >
          <template #suffix>
            <Icon
              icon="i-lucide-search"
              class="pointer-events-none absolute top-1/2 size-4 -translate-y-1/2 text-n-slate-10 dark:text-n-slate-11 ltr:right-2 rtl:left-2"
            />
          </template>
        </Input>
        <Button
          :label="$t('AUTOMATION.HEADER_BTN_TXT')"
          size="sm"
          icon="i-lucide-plus"
          data-test="automation-add-button"
          @click="openAddPopup"
        />
      </template>
    </DsPageHeader>

    <div class="relative flex min-h-0 flex-1 overflow-hidden">
      <div class="flex min-w-0 flex-1 flex-col overflow-hidden">
        <main class="min-h-0 flex-1 overflow-auto bg-n-surface-1">
          <div class="w-full">
            <DsTable
              variant="workspace"
              :columns="tableColumns"
              :rows="paginatedRecords"
              row-key="id"
              clickable-rows
              :loading="uiFlags.isFetching"
              :loading-text="$t('AUTOMATION.LOADING')"
              :empty-text="
                !records.length
                  ? $t('AUTOMATION.LIST.404')
                  : $t('AUTOMATION.NO_RESULTS')
              "
              @row-click="({ row }) => openEditPopup(row)"
            >
              <template #cell-name="{ row }">
                <span
                  class="block truncate font-medium text-n-slate-12"
                  data-test="automation-row-name"
                  :title="row.name"
                >
                  {{ row.name }}
                </span>
              </template>

              <template #cell-description="{ row }">
                <span
                  class="block max-w-0 min-w-full truncate text-body-main text-n-slate-11"
                  :title="row.description"
                >
                  {{ row.description || '-' }}
                </span>
              </template>

              <template #cell-created_on="{ row }">
                <span
                  class="whitespace-nowrap text-body-main tabular-nums text-n-slate-11"
                  :title="readableDateWithTime(row.created_on)"
                >
                  {{ readableDate(row.created_on) }}
                </span>
              </template>

              <template #cell-active="{ row }">
                <div class="inline-flex items-center justify-end" @click.stop>
                  <ToggleSwitch
                    :model-value="row.active"
                    :aria-label="row.name"
                    :disabled="Boolean(loading[row.id])"
                    data-test="automation-row-toggle"
                    @update:model-value="
                      toggleAutomation({
                        id: row.id,
                        name: row.name,
                        status: row.active,
                      })
                    "
                  />
                </div>
              </template>
            </DsTable>
          </div>
        </main>

        <footer v-if="filteredRecords.length > 0" class="shrink-0">
          <PaginationFooter
            compact
            :current-page="currentPage"
            :total-items="filteredRecords.length"
            :items-per-page="ITEMS_PER_PAGE"
            class="w-full"
            @update:current-page="currentPage = $event"
          />
        </footer>
      </div>
    </div>

    <AddAutomationRule ref="addDialogRef" @save-automation="submitAutomation" />

    <woot-delete-modal
      v-model:show="showDeleteConfirmationPopup"
      :on-close="closeDeletePopup"
      :on-confirm="confirmDeletion"
      :title="$t('LABEL_MGMT.DELETE.CONFIRM.TITLE')"
      :message="$t('AUTOMATION.DELETE.CONFIRM.MESSAGE')"
      :message-value="deleteMessage"
      :confirm-text="deleteConfirmText"
      :reject-text="deleteRejectText"
    />

    <EditAutomationRule
      ref="editDialogRef"
      :selected-response="selectedAutomation"
      @save-automation="submitAutomation"
      @clone-automation="cloneAutomation"
      @delete-automation="openDeletePopup"
    />

    <woot-confirm-modal
      ref="confirmDialog"
      :title="toggleModalTitle"
      :description="toggleModalDescription"
      :confirm-label="$t('AUTOMATION.TOGGLE.CONFIRMATION_LABEL')"
      :cancel-label="$t('AUTOMATION.TOGGLE.CANCEL_LABEL')"
    />
  </section>
</template>

<script setup>
import {
  computed,
  onMounted,
  ref,
  watch,
  defineExpose,
  defineOptions,
} from 'vue';
import { useI18n } from 'vue-i18n';
import { picoSearch } from '@scmmishra/pico-search';
import { useAlert } from 'dashboard/composables';
import { useStoreGetters, useStore } from 'dashboard/composables/store';
import { useMessageFormatter } from 'shared/composables/useMessageFormatter';
import AddCanned from './AddCanned.vue';
import EditCanned from './EditCanned.vue';
import Button from 'dashboard/components-next/button/Button.vue';
import Icon from 'dashboard/components-next/icon/Icon.vue';
import Input from 'dashboard/components-next/input/Input.vue';
import DsPageHeader from 'dashboard/components-next/ds/DsPageHeader.vue';
import DsTable from 'dashboard/components-next/ds/DsTable.vue';
import PaginationFooter from 'dashboard/components-next/pagination/PaginationFooter.vue';

const props = defineProps({
  title: {
    type: String,
    default: '',
  },
});

defineOptions({
  name: 'CannedResponseSettings',
});

const ITEMS_PER_PAGE = 20;

const getters = useStoreGetters();
const store = useStore();
const { t } = useI18n();
const { getPlainText } = useMessageFormatter();

const showAddPopup = ref(false);
const loading = ref({});
const showEditPopup = ref(false);
const showDeleteConfirmationPopup = ref(false);
const activeResponse = ref({});
const sortOrder = ref('asc');
const searchQuery = ref('');
const currentPage = ref(1);

const headerTitle = computed(() => props.title || t('CANNED_MGMT.HEADER'));

const records = computed(() =>
  getters.getSortedCannedResponses.value(sortOrder.value)
);

const filteredRecords = computed(() => {
  const query = searchQuery.value.trim();
  if (!query) return records.value;
  return picoSearch(records.value, query, [
    { name: 'short_code', weight: 4 },
    'content',
  ]);
});

watch([searchQuery, () => filteredRecords.value.length], () => {
  const maxPage = Math.max(
    1,
    Math.ceil(filteredRecords.value.length / ITEMS_PER_PAGE)
  );
  if (currentPage.value > maxPage) {
    currentPage.value = 1;
  }
});

const paginatedRecords = computed(() => {
  const start = (currentPage.value - 1) * ITEMS_PER_PAGE;
  return filteredRecords.value.slice(start, start + ITEMS_PER_PAGE);
});

const uiFlags = computed(() => getters.getUIFlags.value);

const deleteConfirmText = computed(
  () =>
    `${t('CANNED_MGMT.DELETE.CONFIRM.YES')} ${activeResponse.value.short_code}`
);

const deleteRejectText = computed(
  () =>
    `${t('CANNED_MGMT.DELETE.CONFIRM.NO')} ${activeResponse.value.short_code}`
);

const deleteMessage = computed(() => ` ${activeResponse.value.short_code} ? `);

const toggleSort = () => {
  sortOrder.value = sortOrder.value === 'asc' ? 'desc' : 'asc';
};

const fetchCannedResponses = async () => {
  try {
    await store.dispatch('getCannedResponse');
  } catch (error) {
    // Ignore Error
  }
};

onMounted(() => {
  fetchCannedResponses();
});

const showAlertMessage = message => {
  loading.value[activeResponse.value.id] = false;
  activeResponse.value = {};
  useAlert(message);
};

const openAddPopup = () => {
  showAddPopup.value = true;
};
const hideAddPopup = () => {
  showAddPopup.value = false;
};

const openEditPopup = response => {
  showEditPopup.value = true;
  activeResponse.value = response;
};
const hideEditPopup = () => {
  showEditPopup.value = false;
};

const openDeletePopup = response => {
  showDeleteConfirmationPopup.value = true;
  activeResponse.value = response;
};

const closeDeletePopup = () => {
  showDeleteConfirmationPopup.value = false;
};

const deleteCannedResponse = async id => {
  try {
    await store.dispatch('deleteCannedResponse', id);
    showAlertMessage(t('CANNED_MGMT.DELETE.API.SUCCESS_MESSAGE'));
  } catch (error) {
    const errorMessage =
      error?.message || t('CANNED_MGMT.DELETE.API.ERROR_MESSAGE');
    showAlertMessage(errorMessage);
  }
};

const confirmDeletion = () => {
  loading.value[activeResponse.value.id] = true;
  closeDeletePopup();
  deleteCannedResponse(activeResponse.value.id);
};

const tableColumns = computed(() => [
  {
    key: 'short_code',
    label: t('CANNED_MGMT.LIST.TABLE_HEADER.SHORT_CODE'),
    sortable: true,
    headerClass: 'w-[24%]',
  },
  {
    key: 'content',
    label: t('CANNED_MGMT.LIST.TABLE_HEADER.CONTENT'),
    headerClass: 'w-[64%]',
  },
  {
    key: 'actions',
    label: t('CANNED_MGMT.LIST.TABLE_HEADER.ACTIONS'),
    align: 'end',
    headerClass: 'w-[12%]',
  },
]);

defineExpose({
  openAddPopup,
});
</script>

<template>
  <section class="flex h-full w-full flex-col overflow-hidden bg-n-surface-1">
    <DsPageHeader :title="headerTitle">
      <template #actions>
        <Input
          v-model="searchQuery"
          type="search"
          size="sm"
          :placeholder="$t('CANNED_MGMT.SEARCH_PLACEHOLDER')"
          :custom-input-class="[
            '!h-8 bg-n-solid-1 ltr:!pl-3 ltr:!pr-8 !py-1 rtl:!pr-3 rtl:!pl-8',
          ]"
          class="w-56 min-w-0"
          data-test="canned-search-input"
        >
          <template #suffix>
            <Icon
              icon="i-lucide-search"
              class="pointer-events-none absolute top-1/2 size-4 -translate-y-1/2 text-n-slate-10 dark:text-n-slate-11 ltr:right-2 rtl:left-2"
            />
          </template>
        </Input>
        <Button
          :label="$t('CANNED_MGMT.HEADER_BTN_TXT')"
          size="sm"
          icon="i-lucide-plus"
          data-test="canned-add-button"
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
              sort-key="short_code"
              :sort-order="sortOrder"
              :loading="uiFlags.fetchingList"
              :loading-text="$t('CANNED_MGMT.LOADING')"
              :empty-text="
                !records.length
                  ? $t('CANNED_MGMT.LIST.404')
                  : $t('CANNED_MGMT.NO_RESULTS')
              "
              @sort="toggleSort"
            >
              <template #cell-short_code="{ row }">
                <span class="block truncate font-medium text-n-slate-12">
                  {{ row.short_code }}
                </span>
              </template>

              <template #cell-content="{ row }">
                <p
                  class="mb-0 line-clamp-2 text-body-main text-n-slate-11"
                  :title="getPlainText(row.content)"
                >
                  {{ getPlainText(row.content) }}
                </p>
              </template>

              <template #cell-actions="{ row }">
                <div class="inline-flex items-center justify-end gap-1.5">
                  <Button
                    v-tooltip.top="$t('CANNED_MGMT.EDIT.BUTTON_TEXT')"
                    icon="i-woot-edit-pen"
                    variant="ghost"
                    color="slate"
                    size="xs"
                    @click="openEditPopup(row)"
                  />
                  <Button
                    v-tooltip.top="$t('CANNED_MGMT.DELETE.BUTTON_TEXT')"
                    icon="i-woot-bin"
                    variant="ghost"
                    color="slate"
                    size="xs"
                    class="hover:enabled:text-n-ruby-11 hover:enabled:bg-n-ruby-2"
                    :is-loading="loading[row.id]"
                    @click="openDeletePopup(row)"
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

    <woot-modal v-model:show="showAddPopup" @close="hideAddPopup">
      <AddCanned :on-close="hideAddPopup" />
    </woot-modal>

    <woot-modal v-model:show="showEditPopup" @close="hideEditPopup">
      <EditCanned
        v-if="showEditPopup"
        :id="activeResponse.id"
        :edshort-code="activeResponse.short_code"
        :edcontent="activeResponse.content"
        :on-close="hideEditPopup"
      />
    </woot-modal>

    <woot-delete-modal
      v-model:show="showDeleteConfirmationPopup"
      :on-close="closeDeletePopup"
      :on-confirm="confirmDeletion"
      :title="$t('CANNED_MGMT.DELETE.CONFIRM.TITLE')"
      :message="$t('CANNED_MGMT.DELETE.CONFIRM.MESSAGE')"
      :message-value="deleteMessage"
      :confirm-text="deleteConfirmText"
      :reject-text="deleteRejectText"
    />
  </section>
</template>

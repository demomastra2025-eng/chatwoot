<script setup>
import { computed, ref, nextTick, watch } from 'vue';
import { useMapGetter, useStore } from 'dashboard/composables/store';
import { useRoute } from 'vue-router';
import { FEATURE_FLAGS } from 'dashboard/featureFlags';
import { useAccount } from 'dashboard/composables/useAccount';
import { useI18n } from 'vue-i18n';
import { useAlert } from 'dashboard/composables';
import { parseAPIErrorResponse } from 'dashboard/store/utils/api';
import { usePolicy } from 'dashboard/composables/usePolicy';
import {
  UPLOADABLE_FILE_EXTENSIONS,
  UPLOAD_FILE_ACCEPT,
} from 'dashboard/components-next/captain/pageComponents/document/documentUploadTypes';

import DeleteDialog from 'dashboard/components-next/captain/pageComponents/DeleteDialog.vue';
import DocumentCard from 'dashboard/components-next/captain/assistant/DocumentCard.vue';
import BulkSelectBar from 'dashboard/components-next/captain/assistant/BulkSelectBar.vue';
import BulkDeleteDialog from 'dashboard/components-next/captain/pageComponents/BulkDeleteDialog.vue';
import Policy from 'dashboard/components/policy.vue';
import PageLayout from 'dashboard/components-next/captain/PageLayout.vue';
import CaptainPaywall from 'dashboard/components-next/captain/pageComponents/Paywall.vue';
import RelatedResponses from 'dashboard/components-next/captain/pageComponents/document/RelatedResponses.vue';
import CreateDocumentDialog from 'dashboard/components-next/captain/pageComponents/document/CreateDocumentDialog.vue';
import SourceTextDialog from 'dashboard/components-next/captain/pageComponents/document/SourceTextDialog.vue';
import DocumentAccessDialog from 'dashboard/components-next/captain/pageComponents/document/DocumentAccessDialog.vue';
import DocumentPageEmptyState from 'dashboard/components-next/captain/pageComponents/emptyStates/DocumentPageEmptyState.vue';
import FeatureSpotlightPopover from 'dashboard/components-next/feature-spotlight/FeatureSpotlightPopover.vue';
import LimitBanner from 'dashboard/components-next/captain/pageComponents/document/LimitBanner.vue';
import Button from 'dashboard/components-next/button/Button.vue';
import Icon from 'dashboard/components-next/icon/Icon.vue';

const MAX_FILE_SIZE_BYTES = 10 * 1024 * 1024;
const ALLOWED_EXTENSION_SET = new Set(UPLOADABLE_FILE_EXTENSIONS);

const route = useRoute();
const store = useStore();
const { t } = useI18n();
const { checkPermissions } = usePolicy();

const { isOnChatwootCloud } = useAccount();
const uiFlags = useMapGetter('captainDocuments/getUIFlags');
const documents = useMapGetter('captainDocuments/getRecords');
const isFetching = computed(() => uiFlags.value.fetchingList);
const documentsMeta = useMapGetter('captainDocuments/getMeta');

const selectedAssistantId = computed(() =>
  route.params.assistantId ? Number(route.params.assistantId) : null
);
const canManageDocuments = computed(() => checkPermissions(['administrator']));

const selectedDocument = ref(null);
const deleteDocumentDialog = ref(null);
const bulkDeleteDialog = ref(null);
const bulkSelectedIds = ref(new Set());
const hoveredCard = ref(null);

const searchQuery = ref('');
const statusFilter = ref('all');
const dropzoneInputRef = ref(null);
const dragDepth = ref(0);
const isDraggingFiles = computed(() => dragDepth.value > 0);
const uploadQueue = ref([]);
let uploadSeq = 0;

const handleDelete = () => {
  deleteDocumentDialog.value.dialogRef.open();
};

const showRelatedResponses = ref(false);
const showCreateDialog = ref(false);
const showSourceTextDialog = ref(false);
const createDocumentDialog = ref(null);
const relationQuestionDialog = ref(null);
const sourceTextDialog = ref(null);
const showAccessDialog = ref(false);
const accessDialog = ref(null);
const sourceTextDocument = ref({});

const handleShowRelatedDocument = () => {
  showRelatedResponses.value = true;
  nextTick(() => relationQuestionDialog.value.dialogRef.open());
};

const handleShowSourceText = async id => {
  showSourceTextDialog.value = true;
  sourceTextDocument.value = selectedDocument.value || {};
  nextTick(() => sourceTextDialog.value.dialogRef.open());
  try {
    sourceTextDocument.value = await store.dispatch(
      'captainDocuments/sourceText',
      id
    );
  } catch (error) {
    useAlert(
      parseAPIErrorResponse(error) ||
        t('CAPTAIN.DOCUMENTS.SOURCE_TEXT.ERROR_MESSAGE')
    );
  }
};

const handleCreateDocument = () => {
  showCreateDialog.value = true;
  nextTick(() => createDocumentDialog.value?.dialogRef?.open());
};

const handleRelatedResponseClose = () => {
  showRelatedResponses.value = false;
};

const handleSourceTextClose = () => {
  showSourceTextDialog.value = false;
  sourceTextDocument.value = {};
};

const handleCreateDialogClose = () => {
  showCreateDialog.value = false;
};

function fetchDocuments(page = 1) {
  const filterParams = { page };

  if (selectedAssistantId.value) {
    filterParams.assistantId = selectedAssistantId.value;
  }
  store.dispatch('captainDocuments/get', filterParams);
}

const formatFileSize = bytes => {
  const value = Number(bytes || 0);
  if (!value) return '';
  if (value < 1024) return `${value} B`;
  if (value < 1024 * 1024) return `${Math.round(value / 1024)} KB`;
  return `${(value / (1024 * 1024)).toFixed(1)} MB`;
};

const fileExtension = filename => {
  const match = /\.([a-z0-9]+)$/i.exec(String(filename || '').trim());
  return match ? match[1].toLowerCase() : '';
};

const buildUploadFormData = file => {
  const ext = fileExtension(file.name);
  const isPdf = ext === 'pdf' || file.type === 'application/pdf';
  const cleanTitle = file.name.replace(/\.[^.]+$/, '') || file.name;
  const formData = new FormData();

  formData.append('document[assistant_id]', selectedAssistantId.value || '');
  formData.append('document[visibility]', 'general');
  formData.append('document[allowed_assistant_ids][]', '');
  formData.append('document[name]', cleanTitle);
  formData.append('document[faq_generation_enabled]', 'true');

  if (isPdf) {
    formData.append('document[pdf_file]', file);
  } else {
    formData.append('document[source_mode]', 'file_upload');
    formData.append('document[source_file]', file);
  }

  return formData;
};

const dismissUploadItem = id => {
  uploadQueue.value = uploadQueue.value.filter(item => item.id !== id);
};

const uploadFiles = async incomingFiles => {
  if (!canManageDocuments.value) return;
  const files = Array.from(incomingFiles || []);
  if (!files.length) return;

  const validEntries = [];

  files.forEach(file => {
    const ext = fileExtension(file.name);
    if (!ext || !ALLOWED_EXTENSION_SET.has(ext)) {
      useAlert(
        t('CAPTAIN.DOCUMENTS.DROPZONE.UNSUPPORTED_TYPE', { name: file.name })
      );
      return;
    }
    if (file.size > MAX_FILE_SIZE_BYTES) {
      useAlert(t('CAPTAIN.DOCUMENTS.DROPZONE.TOO_LARGE', { name: file.name }));
      return;
    }
    uploadSeq += 1;
    const entry = {
      id: uploadSeq,
      name: file.name,
      sizeLabel: formatFileSize(file.size),
      status: 'uploading',
      error: '',
      file,
    };
    validEntries.push(entry);
    uploadQueue.value = [entry, ...uploadQueue.value].slice(0, 8);
  });

  if (!validEntries.length) return;

  let uploadedCount = 0;

  for (let i = 0; i < validEntries.length; i += 1) {
    const entry = validEntries[i];
    try {
      // eslint-disable-next-line no-await-in-loop -- Upload dropped files sequentially to keep server load predictable.
      await store.dispatch(
        'captainDocuments/create',
        buildUploadFormData(entry.file)
      );
      entry.status = 'uploaded';
      uploadedCount += 1;
    } catch (error) {
      entry.status = 'failed';
      entry.error =
        parseAPIErrorResponse(error) ||
        t('CAPTAIN.DOCUMENTS.DROPZONE.UPLOAD_FAILED');
    }
    uploadQueue.value = [...uploadQueue.value];
  }

  if (uploadedCount > 0) {
    useAlert(
      uploadedCount === 1
        ? t('CAPTAIN.DOCUMENTS.CREATE.SUCCESS_MESSAGE')
        : t('CAPTAIN.DOCUMENTS.DROPZONE.UPLOAD_SUCCESS_COUNT', {
            count: uploadedCount,
          })
    );
    fetchDocuments(1);
  }
};

const hasFileTransfer = event =>
  Array.from(event.dataTransfer?.types || []).includes('Files');

const onPanelDragEnter = event => {
  if (!canManageDocuments.value || !hasFileTransfer(event)) return;
  dragDepth.value += 1;
};

const onPanelDragOver = event => {
  if (!canManageDocuments.value || !hasFileTransfer(event)) return;
  event.dataTransfer.dropEffect = 'copy';
};

const onPanelDragLeave = event => {
  if (!canManageDocuments.value || !hasFileTransfer(event)) return;
  dragDepth.value = Math.max(0, dragDepth.value - 1);
};

const onPanelDrop = event => {
  dragDepth.value = 0;
  if (!canManageDocuments.value) return;
  const files = Array.from(event.dataTransfer?.files || []);
  if (files.length) uploadFiles(files);
};

const openFilePicker = () => {
  if (!canManageDocuments.value) return;
  dropzoneInputRef.value?.click();
};

const onDropzoneFileInput = event => {
  const files = Array.from(event.target?.files || []);
  if (files.length) uploadFiles(files);
  if (event.target) event.target.value = '';
};

const statusCounts = computed(() => {
  const list = documents.value || [];
  return {
    all: list.length,
    completed: list.filter(doc => doc.sync_status === 'completed').length,
    processing: list.filter(doc =>
      ['queued', 'processing'].includes(doc.sync_status)
    ).length,
    failed: list.filter(doc => doc.sync_status === 'failed').length,
  };
});

const statusFilterOptions = computed(() => [
  {
    value: 'all',
    label: t('CAPTAIN.DOCUMENTS.FILTERS.ALL'),
    count: statusCounts.value.all,
  },
  {
    value: 'completed',
    label: t('CAPTAIN.DOCUMENTS.FILTERS.COMPLETED'),
    count: statusCounts.value.completed,
  },
  {
    value: 'processing',
    label: t('CAPTAIN.DOCUMENTS.FILTERS.PROCESSING'),
    count: statusCounts.value.processing,
  },
  {
    value: 'failed',
    label: t('CAPTAIN.DOCUMENTS.FILTERS.FAILED'),
    count: statusCounts.value.failed,
  },
]);

const filteredDocuments = computed(() => {
  const list = documents.value || [];
  const query = searchQuery.value.trim().toLowerCase();

  return list.filter(doc => {
    if (statusFilter.value === 'completed' && doc.sync_status !== 'completed') {
      return false;
    }
    if (
      statusFilter.value === 'processing' &&
      !['queued', 'processing'].includes(doc.sync_status)
    ) {
      return false;
    }
    if (statusFilter.value === 'failed' && doc.sync_status !== 'failed') {
      return false;
    }

    if (!query) return true;
    const haystack = [doc.name, doc.display_url, doc.external_link, doc.content]
      .filter(Boolean)
      .join(' ')
      .toLowerCase();
    return haystack.includes(query);
  });
});

async function handleResync(id) {
  try {
    await store.dispatch('captainDocuments/resync', id);
    useAlert(t('CAPTAIN.DOCUMENTS.RESYNC.SUCCESS_MESSAGE'));
    fetchDocuments(documentsMeta.value.page || 1);
  } catch (error) {
    useAlert(
      parseAPIErrorResponse(error) ||
        t('CAPTAIN.DOCUMENTS.RESYNC.ERROR_MESSAGE')
    );
  }
}

async function handleRefreshChangedOnly(id) {
  try {
    await store.dispatch('captainDocuments/refreshChangedOnly', id);
    useAlert(t('CAPTAIN.DOCUMENTS.DELTA_SYNC.SUCCESS_MESSAGE'));
    fetchDocuments(documentsMeta.value.page || 1);
  } catch (error) {
    useAlert(
      parseAPIErrorResponse(error) ||
        t('CAPTAIN.DOCUMENTS.DELTA_SYNC.ERROR_MESSAGE')
    );
  }
}

async function handleRetryFailed(id) {
  try {
    await store.dispatch('captainDocuments/retryFailed', id);
    useAlert(t('CAPTAIN.DOCUMENTS.RETRY_FAILED.SUCCESS_MESSAGE'));
    fetchDocuments(documentsMeta.value.page || 1);
  } catch (error) {
    useAlert(
      parseAPIErrorResponse(error) ||
        t('CAPTAIN.DOCUMENTS.RETRY_FAILED.ERROR_MESSAGE')
    );
  }
}

const handleAction = ({ action, id }) => {
  selectedDocument.value = documents.value.find(
    captainDocument => id === captainDocument.id
  );

  nextTick(() => {
    if (action === 'delete') {
      handleDelete();
    } else if (action === 'viewRelatedQuestions') {
      handleShowRelatedDocument();
    } else if (action === 'viewSourceText') {
      handleShowSourceText(id);
    } else if (action === 'resync') {
      handleResync(id);
    } else if (action === 'refreshChangedOnly') {
      handleRefreshChangedOnly(id);
    } else if (action === 'retryFailed') {
      handleRetryFailed(id);
    } else if (action === 'editAccess') {
      showAccessDialog.value = true;
      nextTick(() => accessDialog.value.dialogRef.open());
    }
  });
};

const onPageChange = page => {
  const hadSelection = bulkSelectedIds.value.size > 0;
  fetchDocuments(page);

  if (hadSelection) {
    bulkSelectedIds.value = new Set();
  }
};

const onDeleteSuccess = () => {
  if (documents.value?.length === 0 && documentsMeta.value?.page > 1) {
    onPageChange(documentsMeta.value.page - 1);
  }
};

const buildSelectedCountLabel = computed(() => {
  const count = documents.value?.length || 0;
  const isAllSelected = bulkSelectedIds.value.size === count && count > 0;
  return isAllSelected
    ? t('CAPTAIN.DOCUMENTS.UNSELECT_ALL', { count })
    : t('CAPTAIN.DOCUMENTS.SELECT_ALL', { count });
});

const selectedCountLabel = computed(() => {
  return t('CAPTAIN.DOCUMENTS.SELECTED', {
    count: bulkSelectedIds.value.size,
  });
});

const hasBulkSelection = computed(() => bulkSelectedIds.value.size > 0);

const shouldShowSelectionControl = docId => {
  return (
    canManageDocuments.value &&
    (hoveredCard.value === docId || hasBulkSelection.value)
  );
};

const handleCardHover = (isHovered, id) => {
  hoveredCard.value = isHovered ? id : null;
};

const handleCardSelect = id => {
  if (!canManageDocuments.value) return;
  const selected = new Set(bulkSelectedIds.value);
  selected[selected.has(id) ? 'delete' : 'add'](id);
  bulkSelectedIds.value = selected;
};

const fetchDocumentsAfterBulkAction = () => {
  const hasNoDocumentsLeft = documents.value?.length === 0;
  const currentPage = documentsMeta.value?.page;

  if (hasNoDocumentsLeft) {
    const pageToFetch = currentPage > 1 ? currentPage - 1 : currentPage;
    fetchDocuments(pageToFetch);
  } else {
    fetchDocuments(currentPage);
  }

  bulkSelectedIds.value = new Set();
};

const onBulkDeleteSuccess = () => {
  fetchDocumentsAfterBulkAction();
};

watch(
  selectedAssistantId,
  () => {
    bulkSelectedIds.value = new Set();
    fetchDocuments();
  },
  { immediate: true }
);
</script>

<template>
  <div
    class="relative flex h-full w-full flex-1 flex-col min-h-0"
    @dragenter.prevent="onPanelDragEnter"
    @dragover.prevent="onPanelDragOver"
    @dragleave.prevent="onPanelDragLeave"
    @drop.prevent="onPanelDrop"
  >
    <div
      v-if="isDraggingFiles && canManageDocuments"
      data-testid="documents-drag-overlay"
      class="pointer-events-none absolute inset-3 z-40 flex flex-col items-center justify-center gap-3 rounded-xl border-2 border-dashed border-n-brand bg-n-solid-1/90 backdrop-blur-[2px]"
    >
      <div
        class="flex size-14 items-center justify-center rounded-xl bg-n-brand/10 text-n-brand"
      >
        <Icon icon="i-lucide-upload-cloud" class="size-7" />
      </div>
      <p class="m-0 text-base font-medium text-n-slate-12">
        {{ t('CAPTAIN.DOCUMENTS.DROPZONE.OVERLAY_TITLE') }}
      </p>
      <p class="m-0 text-xs text-n-slate-11">
        {{ t('CAPTAIN.DOCUMENTS.DROPZONE.SUBTITLE') }}
      </p>
    </div>

    <PageLayout
      :header-title="$t('CAPTAIN.DOCUMENTS.HEADER')"
      :button-label="$t('CAPTAIN.DOCUMENTS.ADD_NEW')"
      :button-policy="['administrator']"
      :total-count="documentsMeta.totalCount"
      :current-page="documentsMeta.page"
      :show-pagination-footer="!isFetching && !!documents.length"
      :is-fetching="isFetching"
      :is-empty="!documents.length && !uploadQueue.length"
      :show-know-more="false"
      :feature-flag="FEATURE_FLAGS.CAPTAIN"
      @update:current-page="onPageChange"
      @click="handleCreateDocument"
    >
      <template #subHeader>
        <Policy :permissions="['administrator']">
          <BulkSelectBar
            v-model="bulkSelectedIds"
            :all-items="documents"
            :select-all-label="buildSelectedCountLabel"
            :selected-count-label="selectedCountLabel"
            :delete-label="$t('CAPTAIN.DOCUMENTS.BULK_DELETE_BUTTON')"
            class="w-fit"
            :class="{ 'mb-2': bulkSelectedIds.size > 0 }"
            @bulk-delete="bulkDeleteDialog.dialogRef.open()"
          />
        </Policy>
      </template>

      <template #knowMore>
        <FeatureSpotlightPopover
          :button-label="$t('CAPTAIN.HEADER_KNOW_MORE')"
          :title="$t('CAPTAIN.DOCUMENTS.EMPTY_STATE.FEATURE_SPOTLIGHT.TITLE')"
          :note="$t('CAPTAIN.DOCUMENTS.EMPTY_STATE.FEATURE_SPOTLIGHT.NOTE')"
          :hide-actions="!isOnChatwootCloud"
          fallback-thumbnail="/assets/images/dashboard/captain/document-popover-light.svg"
          fallback-thumbnail-dark="/assets/images/dashboard/captain/document-popover-dark.svg"
          learn-more-url="https://chwt.app/captain-document"
        />
      </template>

      <template #emptyState>
        <DocumentPageEmptyState
          @click="handleCreateDocument"
          @files-selected="uploadFiles"
        />
      </template>

      <template #paywall>
        <CaptainPaywall />
      </template>

      <template #body>
        <div class="flex flex-col gap-4 pb-6">
          <LimitBanner />

          <div
            v-if="canManageDocuments"
            role="button"
            tabindex="0"
            data-testid="documents-dropzone"
            class="flex flex-col gap-3 rounded-xl border border-dashed border-n-weak bg-n-solid-1 px-4 py-3.5 transition-[border-color,background-color] duration-150 ease-out hover:border-n-brand/60 hover:bg-n-brand/[0.02] focus-visible:outline focus-visible:outline-2 focus-visible:outline-n-brand sm:flex-row sm:items-center sm:justify-between"
            @click="openFilePicker"
            @keydown.enter.prevent="openFilePicker"
            @keydown.space.prevent="openFilePicker"
          >
            <input
              ref="dropzoneInputRef"
              type="file"
              multiple
              :accept="UPLOAD_FILE_ACCEPT"
              class="hidden"
              data-testid="documents-file-input"
              @change="onDropzoneFileInput"
            />
            <div class="flex min-w-0 items-center gap-3">
              <div
                class="flex size-9 shrink-0 items-center justify-center rounded-lg bg-n-brand/10 text-n-brand"
              >
                <Icon icon="i-lucide-upload-cloud" class="size-4.5" />
              </div>
              <div class="min-w-0">
                <p class="m-0 text-sm font-medium text-n-slate-12">
                  {{ t('CAPTAIN.DOCUMENTS.DROPZONE.TITLE') }}
                </p>
                <p class="m-0 text-xs text-n-slate-11">
                  {{ t('CAPTAIN.DOCUMENTS.DROPZONE.SUBTITLE') }}
                </p>
              </div>
            </div>
            <Button
              type="button"
              faded
              slate
              xs
              icon="i-lucide-link"
              class="shrink-0"
              :label="t('CAPTAIN.DOCUMENTS.DROPZONE.ADD_URL')"
              @click.stop="handleCreateDocument"
            />
          </div>

          <ul
            v-if="uploadQueue.length"
            data-testid="documents-upload-queue"
            class="m-0 flex list-none flex-col gap-2 p-0"
          >
            <li
              v-for="item in uploadQueue"
              :key="item.id"
              data-testid="documents-upload-item"
              class="flex items-center justify-between gap-3 rounded-lg border border-n-weak bg-n-solid-1 px-3.5 py-2 text-xs"
            >
              <div class="flex min-w-0 items-center gap-2.5">
                <Icon
                  v-if="item.status === 'uploading'"
                  icon="i-lucide-loader-2"
                  class="size-4 shrink-0 animate-spin text-n-brand"
                />
                <Icon
                  v-else-if="item.status === 'uploaded'"
                  icon="i-lucide-check-circle-2"
                  class="size-4 shrink-0 text-n-teal-11"
                />
                <Icon
                  v-else
                  icon="i-lucide-alert-circle"
                  class="size-4 shrink-0 text-n-ruby-11"
                />
                <span class="truncate font-medium text-n-slate-12">
                  {{ item.name }}
                </span>
                <span
                  v-if="item.sizeLabel"
                  class="shrink-0 text-n-slate-10 tabular-nums"
                >
                  {{ item.sizeLabel }}
                </span>
              </div>
              <div class="flex shrink-0 items-center gap-2">
                <span
                  v-if="item.status === 'uploading'"
                  class="text-n-slate-11"
                >
                  {{ t('CAPTAIN.DOCUMENTS.DROPZONE.UPLOADING') }}
                </span>
                <span
                  v-else-if="item.status === 'uploaded'"
                  class="text-n-teal-11"
                >
                  {{ t('CAPTAIN.DOCUMENTS.DROPZONE.UPLOADED') }}
                </span>
                <span v-else class="text-n-ruby-11">
                  {{ item.error }}
                </span>
                <button
                  v-if="item.status !== 'uploading'"
                  type="button"
                  class="inline-flex size-5 items-center justify-center rounded text-n-slate-10 hover:bg-n-alpha-2 hover:text-n-slate-12"
                  @click="dismissUploadItem(item.id)"
                >
                  <Icon icon="i-lucide-x" class="size-3.5" />
                </button>
              </div>
            </li>
          </ul>

          <div
            v-if="documents.length"
            data-testid="documents-toolbar"
            class="flex flex-col gap-2.5 sm:flex-row sm:items-center sm:justify-between"
          >
            <div class="relative w-full sm:max-w-xs">
              <Icon
                icon="i-lucide-search"
                class="pointer-events-none absolute top-1/2 size-4 -translate-y-1/2 text-n-slate-10 ltr:left-3 rtl:right-3"
              />
              <input
                v-model="searchQuery"
                type="search"
                data-testid="documents-search-input"
                :placeholder="t('CAPTAIN.DOCUMENTS.SEARCH_PLACEHOLDER')"
                class="h-9 w-full rounded-lg border border-n-weak bg-n-solid-1 text-sm text-n-slate-12 placeholder:text-n-slate-10 ltr:pl-9 ltr:pr-3 rtl:pr-9 rtl:pl-3 focus:border-n-brand focus:outline-none"
              />
            </div>

            <div
              class="inline-flex w-fit max-w-full flex-wrap items-center gap-1 rounded-lg border border-n-weak bg-n-solid-2 p-0.5"
              data-testid="documents-status-filters"
            >
              <button
                v-for="filter in statusFilterOptions"
                :key="filter.value"
                type="button"
                :data-testid="`documents-filter-${filter.value}`"
                class="inline-flex items-center gap-1.5 rounded-md px-2.5 py-1 text-xs leading-4 transition-[background-color,color,box-shadow] duration-150"
                :class="
                  statusFilter === filter.value
                    ? 'bg-n-solid-1 font-medium text-n-slate-12 shadow-xs ring-1 ring-n-weak/80'
                    : 'text-n-slate-11 hover:text-n-slate-12'
                "
                @click="statusFilter = filter.value"
              >
                <span>{{ filter.label }}</span>
                <span class="text-[11px] text-n-slate-10 tabular-nums">
                  {{ filter.count }}
                </span>
              </button>
            </div>
          </div>

          <div
            v-if="documents.length && !filteredDocuments.length"
            data-testid="documents-filter-empty"
            class="rounded-xl border border-n-weak bg-n-solid-1 px-6 py-10 text-center text-sm text-n-slate-11"
          >
            {{ t('CAPTAIN.DOCUMENTS.FILTER_EMPTY') }}
          </div>

          <div v-else class="flex flex-col gap-3">
            <DocumentCard
              v-for="doc in filteredDocuments"
              :id="doc.id"
              :key="doc.id"
              :name="doc.name || doc.external_link"
              :external-link="doc.external_link"
              :display-url="doc.display_url"
              :visibility="doc.visibility"
              :assistant="doc.assistant"
              :allowed-assistant-ids="doc.allowed_assistant_ids"
              :restricted-to-assistants="doc.restricted_to_assistants"
              :source-mode="doc.source_mode"
              :sync-status="doc.sync_status"
              :pages-processed="doc.pages_processed"
              :pages-total="doc.pages_total"
              :failed-urls-count="doc.failed_urls_count"
              :embedding-status-summary="doc.embedding_status_summary"
              :last-error="doc.last_error"
              :last-synced-at="doc.last_synced_at"
              :created-at="doc.created_at"
              :file-size="doc.file_size"
              :content-type="doc.content_type"
              :content="doc.content"
              :source-text-available="doc.source_text_available"
              :source-text-bytes="doc.source_text_bytes"
              :is-selected="canManageDocuments && bulkSelectedIds.has(doc.id)"
              :selectable="canManageDocuments"
              :show-selection-control="shouldShowSelectionControl(doc.id)"
              :show-menu="!bulkSelectedIds.has(doc.id)"
              @action="handleAction"
              @select="handleCardSelect"
              @hover="isHovered => handleCardHover(isHovered, doc.id)"
            />
          </div>
        </div>
      </template>

      <RelatedResponses
        v-if="showRelatedResponses"
        ref="relationQuestionDialog"
        :captain-document="selectedDocument"
        @close="handleRelatedResponseClose"
      />
      <CreateDocumentDialog
        v-if="showCreateDialog"
        ref="createDocumentDialog"
        @close="handleCreateDialogClose"
      />
      <SourceTextDialog
        v-if="showSourceTextDialog"
        ref="sourceTextDialog"
        :document="sourceTextDocument"
        :is-loading="uiFlags.fetchingSourceText"
        @close="handleSourceTextClose"
      />
      <DocumentAccessDialog
        v-if="showAccessDialog && selectedDocument"
        ref="accessDialog"
        :document="selectedDocument"
        @close="showAccessDialog = false"
      />
      <DeleteDialog
        v-if="selectedDocument"
        ref="deleteDocumentDialog"
        :entity="selectedDocument"
        type="Documents"
        @delete-success="onDeleteSuccess"
      />
      <BulkDeleteDialog
        v-if="bulkSelectedIds"
        ref="bulkDeleteDialog"
        :bulk-ids="bulkSelectedIds"
        type="AssistantDocument"
        @delete-success="onBulkDeleteSuccess"
      />
    </PageLayout>
  </div>
</template>

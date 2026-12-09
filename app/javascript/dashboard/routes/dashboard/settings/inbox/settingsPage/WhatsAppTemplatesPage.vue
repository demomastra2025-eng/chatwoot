<script setup>
import { computed, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import { useStore } from 'dashboard/composables/store';
import { useAlert } from 'dashboard/composables';
import {
  canEditWhatsAppTemplateStatus,
  getTemplateBodyPreview,
  getTemplateFooterPreview,
  getTemplateHeaderPreview,
  getTemplateParameterDefinitions,
  getTemplateStatusTone,
  groupWhatsAppTemplates,
  matchesWhatsAppTemplateSearch,
} from 'dashboard/helper/whatsappTemplateLibrary';
import { getLanguageName } from '../helpers/intlLocale';
import Button from 'dashboard/components-next/button/Button.vue';
import ComboBox from 'dashboard/components-next/combobox/ComboBox.vue';
import Dialog from 'dashboard/components-next/dialog/Dialog.vue';
import Icon from 'dashboard/components-next/icon/Icon.vue';
import Input from 'dashboard/components-next/input/Input.vue';
import Switch from 'dashboard/components-next/switch/Switch.vue';
import DsPageHeader from 'dashboard/components-next/ds/DsPageHeader.vue';
import DsTable from 'dashboard/components-next/ds/DsTable.vue';
import DsStatusDot from 'dashboard/components-next/ds/DsStatusDot.vue';
import PaginationFooter from 'dashboard/components-next/pagination/PaginationFooter.vue';
import CreateWhatsAppTemplateDialog from './components/CreateWhatsAppTemplateDialog.vue';

const props = defineProps({
  inbox: {
    type: Object,
    required: true,
  },
  title: {
    type: String,
    default: '',
  },
  inboxOptions: {
    type: Array,
    default: () => [],
  },
  selectedInboxId: {
    type: [Number, String],
    default: null,
  },
});

const emit = defineEmits(['update:selectedInboxId']);

const ITEMS_PER_PAGE = 20;
const REVIEW_STATUSES = ['PENDING', 'IN_APPEAL'];

const { t, locale: uiLocale } = useI18n();
const store = useStore();

const searchQuery = ref('');
const currentPage = ref(1);
const isSyncingTemplates = ref(false);
const isDeletingTemplate = ref(false);
const isSavingDisplayName = ref(false);
const updatingVisibility = ref(new Set());
const templatePendingDelete = ref(null);
const selectedTemplateName = ref('');
const selectedPreviewVariantLanguage = ref('');
const previewDisplayNameDraft = ref('');
const createDialogRef = ref(null);
const deleteDialogRef = ref(null);
const previewDialogRef = ref(null);

const headerTitle = computed(
  () => props.title || t('WHATSAPP_TEMPLATES.MANAGEMENT.PAGE_TITLE')
);

const templateGroups = computed(() =>
  groupWhatsAppTemplates(props.inbox?.message_templates || [])
);
const csatTemplateName = computed(
  () => props.inbox?.csat_config?.template?.name || ''
);

const selectedTemplateForPreview = computed(() => {
  if (!selectedTemplateName.value) return null;
  return (
    templateGroups.value.find(
      group => group.name === selectedTemplateName.value
    ) || null
  );
});

const activePreviewVariant = computed(() => {
  const group = selectedTemplateForPreview.value;
  if (!group) return null;

  return (
    group.variants.find(
      variant => variant.language === selectedPreviewVariantLanguage.value
    ) ||
    group.primaryVariant ||
    group.variants[0] ||
    null
  );
});

const getLanguageLabel = code => getLanguageName(code || 'en', uiLocale.value);

const syncTemplates = async () => {
  try {
    isSyncingTemplates.value = true;
    await store.dispatch('inboxes/syncTemplates', props.inbox.id);
    useAlert(t('INBOX_MGMT.SETTINGS_POPUP.WHATSAPP_TEMPLATES_SYNC_SUCCESS'));
  } catch (error) {
    useAlert(error.message);
  } finally {
    isSyncingTemplates.value = false;
  }
};

const openCreateDialog = () => {
  createDialogRef.value?.open();
};

const openPreviewDialog = templateGroup => {
  selectedTemplateName.value = templateGroup.name;
  selectedPreviewVariantLanguage.value =
    templateGroup.primaryVariant?.language ||
    templateGroup.variants[0]?.language ||
    '';
  previewDisplayNameDraft.value = templateGroup.displayName || '';
  previewDialogRef.value?.open();
};

const closePreviewDialog = () => {
  selectedTemplateName.value = '';
  selectedPreviewVariantLanguage.value = '';
  previewDisplayNameDraft.value = '';
};

const openDeleteDialog = template => {
  previewDialogRef.value?.close();
  templatePendingDelete.value = template;
  deleteDialogRef.value?.open();
};

const deleteTemplate = async () => {
  if (!templatePendingDelete.value) {
    return;
  }

  try {
    isDeletingTemplate.value = true;
    await store.dispatch('inboxes/deleteWhatsAppTemplate', {
      inboxId: props.inbox.id,
      templateName: templatePendingDelete.value.name,
    });
    useAlert(t('WHATSAPP_TEMPLATES.MANAGEMENT.DELETE_SUCCESS'));
    deleteDialogRef.value?.close();
    templatePendingDelete.value = null;
  } catch (error) {
    useAlert(error.message);
  } finally {
    isDeletingTemplate.value = false;
  }
};

const isDisplayNameDirty = computed(() => {
  if (!selectedTemplateForPreview.value) return false;
  return (
    previewDisplayNameDraft.value.trim() !==
    (selectedTemplateForPreview.value.displayName || '').trim()
  );
});

const saveDisplayName = async () => {
  const group = selectedTemplateForPreview.value;
  if (!group || isSavingDisplayName.value) return;

  try {
    isSavingDisplayName.value = true;
    await store.dispatch('inboxes/updateWhatsAppTemplate', {
      inboxId: props.inbox.id,
      templateName: group.name,
      template: {
        display_name_only: true,
        display_name: previewDisplayNameDraft.value.trim(),
      },
    });
    useAlert(t('WHATSAPP_TEMPLATES.MANAGEMENT.DISPLAY_NAME.SAVE_SUCCESS'));
  } catch (error) {
    useAlert(error.message);
  } finally {
    isSavingDisplayName.value = false;
  }
};

const getEditDisabledReason = (templateGroup, variant) => {
  if (!templateGroup || !variant) return '';
  if (templateGroup.name === csatTemplateName.value) {
    return t('WHATSAPP_TEMPLATES.MANAGEMENT.EDIT_DISABLED_CSAT');
  }
  const status = String(variant.status || '').toUpperCase();
  if (canEditWhatsAppTemplateStatus(status)) return '';
  if (REVIEW_STATUSES.includes(status)) {
    return t('WHATSAPP_TEMPLATES.MANAGEMENT.EDIT_DISABLED_REVIEW');
  }
  return t('WHATSAPP_TEMPLATES.MANAGEMENT.EDIT_DISABLED_STATUS');
};

const previewEditDisabledReason = computed(() =>
  getEditDisabledReason(
    selectedTemplateForPreview.value,
    activePreviewVariant.value
  )
);

const canEditActivePreviewVariant = computed(
  () => Boolean(activePreviewVariant.value) && !previewEditDisabledReason.value
);

const openEditDialog = () => {
  const group = selectedTemplateForPreview.value;
  const variant = activePreviewVariant.value;
  if (!group || !variant || !canEditActivePreviewVariant.value) return;

  const displayName = group.displayName || '';
  previewDialogRef.value?.close();
  createDialogRef.value?.openEdit(variant, { displayName });
};

const getRejectedVariants = templateGroup =>
  templateGroup.variants.filter(
    variant => variant.rejected_reason && variant.rejected_reason !== 'NONE'
  );

const translateOrFallback = (key, fallback) => {
  const label = t(key);
  return label === key ? fallback : label;
};

const humanize = value => {
  const text = String(value || '')
    .replace(/_/g, ' ')
    .toLowerCase();
  return text.charAt(0).toUpperCase() + text.slice(1);
};

const CATEGORY_LABEL_KEYS = {
  UTILITY: 'WHATSAPP_TEMPLATES.MANAGEMENT.CATEGORY_OPTIONS.UTILITY',
  MARKETING: 'WHATSAPP_TEMPLATES.MANAGEMENT.CATEGORY_OPTIONS.MARKETING',
  AUTHENTICATION:
    'WHATSAPP_TEMPLATES.MANAGEMENT.CATEGORY_OPTIONS.AUTHENTICATION',
};

const STATUS_LABEL_KEYS = {
  APPROVED: 'WHATSAPP_TEMPLATES.MANAGEMENT.STATUSES.APPROVED',
  PENDING: 'WHATSAPP_TEMPLATES.MANAGEMENT.STATUSES.PENDING',
  IN_APPEAL: 'WHATSAPP_TEMPLATES.MANAGEMENT.STATUSES.IN_APPEAL',
  REJECTED: 'WHATSAPP_TEMPLATES.MANAGEMENT.STATUSES.REJECTED',
  PAUSED: 'WHATSAPP_TEMPLATES.MANAGEMENT.STATUSES.PAUSED',
  DISABLED: 'WHATSAPP_TEMPLATES.MANAGEMENT.STATUSES.DISABLED',
  FLAGGED: 'WHATSAPP_TEMPLATES.MANAGEMENT.STATUSES.FLAGGED',
  LIMIT_EXCEEDED: 'WHATSAPP_TEMPLATES.MANAGEMENT.STATUSES.LIMIT_EXCEEDED',
  PENDING_DELETION: 'WHATSAPP_TEMPLATES.MANAGEMENT.STATUSES.PENDING_DELETION',
  DELETED: 'WHATSAPP_TEMPLATES.MANAGEMENT.STATUSES.DELETED',
  ARCHIVED: 'WHATSAPP_TEMPLATES.MANAGEMENT.STATUSES.ARCHIVED',
};

const REJECTION_REASON_KEYS = {
  ABUSIVE_CONTENT:
    'WHATSAPP_TEMPLATES.MANAGEMENT.REJECTION_REASONS.ABUSIVE_CONTENT',
  INCORRECT_CATEGORY:
    'WHATSAPP_TEMPLATES.MANAGEMENT.REJECTION_REASONS.INCORRECT_CATEGORY',
  INVALID_FORMAT:
    'WHATSAPP_TEMPLATES.MANAGEMENT.REJECTION_REASONS.INVALID_FORMAT',
  SCAM: 'WHATSAPP_TEMPLATES.MANAGEMENT.REJECTION_REASONS.SCAM',
  TAG_CONTENT_MISMATCH:
    'WHATSAPP_TEMPLATES.MANAGEMENT.REJECTION_REASONS.TAG_CONTENT_MISMATCH',
  PROMOTIONAL: 'WHATSAPP_TEMPLATES.MANAGEMENT.REJECTION_REASONS.PROMOTIONAL',
  OTHER: 'WHATSAPP_TEMPLATES.MANAGEMENT.REJECTION_REASONS.OTHER',
};

const getCategoryLabel = category => {
  const normalized = String(category || 'UTILITY').toUpperCase();
  const key = CATEGORY_LABEL_KEYS[normalized];
  return key
    ? translateOrFallback(key, humanize(normalized))
    : humanize(normalized);
};

const getStatusLabel = status => {
  const normalized = String(status || 'PENDING').toUpperCase();
  const key = STATUS_LABEL_KEYS[normalized];
  return key
    ? translateOrFallback(key, humanize(normalized))
    : humanize(normalized);
};

const getStatusDotTone = templateStatus => {
  const tone = getTemplateStatusTone(templateStatus);
  if (tone === 'teal') return 'good';
  if (tone === 'ruby') return 'bad';
  return 'warn';
};

const getRejectionReasonLabel = reason => {
  const normalized = String(reason || '').toUpperCase();
  const key = REJECTION_REASON_KEYS[normalized] || REJECTION_REASON_KEYS.OTHER;
  return translateOrFallback(key, humanize(normalized));
};

const describeTemplateVariant = variant => [
  getLanguageLabel(variant.language),
  getCategoryLabel(variant.category),
  getStatusLabel(variant.status),
  variant.rejected_reason && getRejectionReasonLabel(variant.rejected_reason),
];

const filteredTemplates = computed(() =>
  templateGroups.value.filter(templateGroup =>
    matchesWhatsAppTemplateSearch(
      templateGroup,
      searchQuery.value,
      describeTemplateVariant
    )
  )
);

watch([searchQuery, () => filteredTemplates.value.length], () => {
  const maxPage = Math.max(
    1,
    Math.ceil(filteredTemplates.value.length / ITEMS_PER_PAGE)
  );
  if (currentPage.value > maxPage) {
    currentPage.value = 1;
  }
});

const paginatedTemplates = computed(() => {
  const start = (currentPage.value - 1) * ITEMS_PER_PAGE;
  return filteredTemplates.value.slice(start, start + ITEMS_PER_PAGE);
});

const tableColumns = computed(() => [
  {
    key: 'name',
    label: t('WHATSAPP_TEMPLATES.MANAGEMENT.COLUMNS.NAME'),
    headerClass: 'w-[24%]',
  },
  {
    key: 'category',
    label: t('WHATSAPP_TEMPLATES.MANAGEMENT.COLUMNS.CATEGORY'),
    headerClass: 'w-[12%]',
  },
  {
    key: 'language',
    label: t('WHATSAPP_TEMPLATES.MANAGEMENT.COLUMNS.LANGUAGE'),
    headerClass: 'w-[14%]',
  },
  {
    key: 'status',
    label: t('WHATSAPP_TEMPLATES.MANAGEMENT.COLUMNS.STATUS'),
    headerClass: 'w-[13%]',
  },
  {
    key: 'preview',
    label: t('WHATSAPP_TEMPLATES.MANAGEMENT.COLUMNS.PREVIEW'),
    headerClass: 'w-[27%]',
  },
  {
    key: 'visible',
    label: t('WHATSAPP_TEMPLATES.MANAGEMENT.COLUMNS.IN_CONVERSATIONS'),
    align: 'end',
    headerClass: 'w-[10%]',
  },
]);

const canDeleteTemplate = templateGroup =>
  templateGroup?.name && templateGroup.name !== csatTemplateName.value;

const isVisibleInConversations = templateGroup =>
  templateGroup.variants.some(
    variant => variant.visible_in_conversation_picker !== false
  );

const updateTemplateVisibility = async (templateGroup, visible) => {
  const templateName = templateGroup.name;
  if (updatingVisibility.value.has(templateName)) return;

  updatingVisibility.value.add(templateName);
  try {
    await store.dispatch('inboxes/updateWhatsAppTemplateVisibility', {
      inboxId: props.inbox.id,
      templateName,
      visible,
    });
  } catch (error) {
    useAlert(
      error.message || t('WHATSAPP_TEMPLATES.MANAGEMENT.VISIBILITY_ERROR')
    );
  } finally {
    updatingVisibility.value.delete(templateName);
  }
};

const getLanguagesSummary = templateGroup =>
  templateGroup.variants
    .map(variant => getLanguageLabel(variant.language))
    .join(', ');

const previewDialogTitle = computed(
  () =>
    selectedTemplateForPreview.value?.displayName ||
    selectedTemplateForPreview.value?.name ||
    ''
);

const previewDialogDescription = computed(() => {
  const group = selectedTemplateForPreview.value;
  if (!group) return '';
  const category = getCategoryLabel(group.category);
  return group.displayName ? `${group.name} · ${category}` : category;
});

const getTemplateParameters = template =>
  getTemplateParameterDefinitions(template).map(parameter => parameter.label);
const getTemplateButtons = template =>
  (template?.components || [])
    .filter(component => component.type === 'BUTTONS')
    .flatMap(component => component.buttons || []);
const getTemplateCarouselCards = template => {
  const carouselComponent = template?.components?.find(
    component => component.type === 'CAROUSEL'
  );
  const nativeCards = carouselComponent?.cards;
  let cards = Array.isArray(template?.carousel_cards)
    ? template.carousel_cards
    : [];

  if (Array.isArray(nativeCards)) {
    if (nativeCards.length > 0 || cards.length === 0) {
      cards = nativeCards;
    }
  }

  return cards.map(card => {
    const components = Array.isArray(card?.components) ? card.components : [];
    const header = components.find(component => component.type === 'HEADER');
    const body = components.find(component => component.type === 'BODY');
    const buttons = components.find(component => component.type === 'BUTTONS');

    return {
      ...card,
      header_type: card?.header_type || header?.format || '',
      body_text: card?.body_text || body?.text || '',
      buttons: Array.isArray(card?.buttons)
        ? card.buttons
        : buttons?.buttons || [],
    };
  });
};
</script>

<template>
  <section class="flex h-full w-full flex-col overflow-hidden bg-n-surface-1">
    <DsPageHeader :title="headerTitle">
      <template #actions>
        <div
          class="flex min-w-0 flex-wrap items-center gap-2 sm:flex-nowrap"
          data-test="whatsapp-templates-toolbar"
        >
          <ComboBox
            v-if="inboxOptions.length > 1"
            :model-value="selectedInboxId"
            :options="inboxOptions"
            size="sm"
            :placeholder="
              t('OUTBOUND_WORKSPACE.TEMPLATES.WHATSAPP.INBOX_PLACEHOLDER')
            "
            class="w-48"
            @update:model-value="emit('update:selectedInboxId', $event)"
          />
          <Input
            v-model="searchQuery"
            type="search"
            size="sm"
            :placeholder="t('WHATSAPP_TEMPLATES.MANAGEMENT.SEARCH_PLACEHOLDER')"
            :custom-input-class="[
              '!h-8 bg-n-solid-1 ltr:!pl-3 ltr:!pr-8 !py-1 rtl:!pr-3 rtl:!pl-8',
            ]"
            class="w-56 min-w-0"
            data-test="whatsapp-templates-search"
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
          <Button
            v-tooltip.top="
              t('INBOX_MGMT.SETTINGS_POPUP.WHATSAPP_TEMPLATES_SYNC_BUTTON')
            "
            variant="outline"
            color="slate"
            size="sm"
            icon="i-lucide-refresh-cw"
            class="w-8 shrink-0"
            data-test="sync-templates-button"
            :aria-label="
              t('INBOX_MGMT.SETTINGS_POPUP.WHATSAPP_TEMPLATES_SYNC_BUTTON')
            "
            :title="
              t('INBOX_MGMT.SETTINGS_POPUP.WHATSAPP_TEMPLATES_SYNC_BUTTON')
            "
            :is-loading="isSyncingTemplates"
            @click="syncTemplates"
          />
          <Button
            size="sm"
            icon="i-lucide-plus"
            data-test="create-template-button"
            :label="t('WHATSAPP_TEMPLATES.MANAGEMENT.CREATE_ACTION')"
            @click="openCreateDialog"
          />
        </div>
      </template>
    </DsPageHeader>

    <div class="relative flex min-h-0 flex-1 overflow-hidden">
      <div class="flex min-w-0 flex-1 flex-col overflow-hidden">
        <main class="min-h-0 flex-1 overflow-auto bg-n-surface-1">
          <div class="w-full">
            <DsTable
              variant="workspace"
              :columns="tableColumns"
              :rows="paginatedTemplates"
              row-key="name"
              clickable-rows
              :empty-text="
                templateGroups.length
                  ? t('WHATSAPP_TEMPLATES.MANAGEMENT.NO_RESULTS_TITLE')
                  : t('WHATSAPP_TEMPLATES.MANAGEMENT.EMPTY_TITLE')
              "
              :empty-description="
                templateGroups.length
                  ? t('WHATSAPP_TEMPLATES.MANAGEMENT.NO_RESULTS_DESCRIPTION')
                  : t('WHATSAPP_TEMPLATES.MANAGEMENT.EMPTY_DESCRIPTION')
              "
              @row-click="({ row }) => openPreviewDialog(row)"
            >
              <template #cell-name="{ row }">
                <div
                  class="flex min-w-0 flex-col gap-0.5"
                  data-test="whatsapp-template-row"
                >
                  <div class="flex min-w-0 items-center gap-2">
                    <span
                      class="truncate font-medium text-n-slate-12"
                      :title="row.displayName || row.name"
                    >
                      {{ row.displayName || row.name }}
                    </span>
                    <span
                      v-if="row.name === csatTemplateName"
                      class="shrink-0 rounded-md bg-n-brand/10 px-1.5 py-0.5 text-[10px] font-medium text-n-brand"
                    >
                      {{ t('WHATSAPP_TEMPLATES.MANAGEMENT.CSAT_BADGE') }}
                    </span>
                  </div>
                  <span
                    v-if="row.displayName"
                    class="truncate font-mono text-xs text-n-slate-10"
                    :title="row.name"
                    data-test="template-system-name"
                  >
                    {{ row.name }}
                  </span>
                </div>
              </template>

              <template #cell-category="{ row }">
                <span class="text-sm text-n-slate-11">
                  {{ getCategoryLabel(row.category) }}
                </span>
              </template>

              <template #cell-language="{ row }">
                <span
                  class="block truncate text-sm text-n-slate-11"
                  :title="getLanguagesSummary(row)"
                  data-test="template-languages"
                >
                  {{ getLanguagesSummary(row) }}
                </span>
              </template>

              <template #cell-status="{ row }">
                <div class="flex flex-col gap-0.5">
                  <DsStatusDot
                    :status="getStatusDotTone(row.primaryVariant?.status)"
                    :label="getStatusLabel(row.primaryVariant?.status)"
                  />
                  <span
                    v-if="getRejectedVariants(row).length"
                    class="truncate text-[11px] text-n-ruby-11"
                    :title="
                      getRejectionReasonLabel(
                        getRejectedVariants(row)[0].rejected_reason
                      )
                    "
                  >
                    {{
                      getRejectionReasonLabel(
                        getRejectedVariants(row)[0].rejected_reason
                      )
                    }}
                  </span>
                </div>
              </template>

              <template #cell-preview="{ row }">
                <span
                  class="block max-w-0 min-w-full truncate text-sm text-n-slate-11"
                  data-test="template-body-preview"
                  :title="getTemplateBodyPreview(row.primaryVariant)"
                >
                  {{ getTemplateBodyPreview(row.primaryVariant) || '—' }}
                </span>
              </template>

              <template #cell-visible="{ row }">
                <div class="inline-flex items-center justify-end" @click.stop>
                  <Switch
                    :model-value="isVisibleInConversations(row)"
                    :aria-label="
                      t('WHATSAPP_TEMPLATES.MANAGEMENT.SHOW_IN_CONVERSATIONS')
                    "
                    :title="
                      t('WHATSAPP_TEMPLATES.MANAGEMENT.SHOW_IN_CONVERSATIONS')
                    "
                    :disabled="updatingVisibility.has(row.name)"
                    @update:model-value="updateTemplateVisibility(row, $event)"
                  />
                </div>
              </template>
            </DsTable>
          </div>
        </main>

        <footer v-if="filteredTemplates.length > 0" class="shrink-0">
          <PaginationFooter
            compact
            :current-page="currentPage"
            :total-items="filteredTemplates.length"
            :items-per-page="ITEMS_PER_PAGE"
            class="w-full"
            @update:current-page="currentPage = $event"
          />
        </footer>
      </div>
    </div>

    <CreateWhatsAppTemplateDialog ref="createDialogRef" :inbox-id="inbox.id" />

    <Dialog
      ref="previewDialogRef"
      width="2xl"
      overflow-y-auto
      :title="previewDialogTitle"
      :description="previewDialogDescription"
      :show-confirm-button="false"
      :show-cancel-button="false"
      @close="closePreviewDialog"
    >
      <div
        v-if="selectedTemplateForPreview"
        class="space-y-4"
        data-test="full-template-details"
      >
        <div
          class="rounded-xl border border-n-weak bg-n-alpha-1 p-3 space-y-2"
          data-test="template-display-name-section"
        >
          <div class="flex flex-wrap items-end gap-2">
            <div class="min-w-0 flex-1">
              <Input
                v-model="previewDisplayNameDraft"
                data-test="template-display-name-input"
                :label="t('WHATSAPP_TEMPLATES.MANAGEMENT.DISPLAY_NAME.LABEL')"
                :placeholder="
                  t('WHATSAPP_TEMPLATES.MANAGEMENT.DISPLAY_NAME.PLACEHOLDER')
                "
              />
            </div>
            <Button
              size="sm"
              variant="outline"
              color="slate"
              data-test="save-display-name-button"
              :label="t('WHATSAPP_TEMPLATES.MANAGEMENT.DISPLAY_NAME.SAVE')"
              :disabled="!isDisplayNameDirty"
              :is-loading="isSavingDisplayName"
              @click="saveDisplayName"
            />
          </div>
          <p class="mb-0 text-xs text-n-slate-10">
            {{ t('WHATSAPP_TEMPLATES.MANAGEMENT.DISPLAY_NAME.HINT') }}
          </p>
        </div>

        <div
          v-if="selectedTemplateForPreview.variants.length > 1"
          class="flex flex-wrap items-center gap-1.5"
        >
          <span class="text-xs font-medium text-n-slate-11">
            {{ t('WHATSAPP_TEMPLATES.MANAGEMENT.EDIT_VARIANT_LABEL') }}:
          </span>
          <button
            v-for="variant in selectedTemplateForPreview.variants"
            :key="`selector-${variant.language}`"
            type="button"
            class="rounded-md border px-2 py-0.5 text-xs font-medium transition-colors cursor-pointer"
            :class="
              activePreviewVariant?.language === variant.language
                ? 'border-n-brand bg-n-brand/10 text-n-brand'
                : 'border-n-weak bg-n-solid-1 text-n-slate-11 hover:text-n-slate-12'
            "
            @click="selectedPreviewVariantLanguage = variant.language"
          >
            {{ getLanguageLabel(variant.language) }}
          </button>
        </div>

        <div class="divide-y divide-n-weak">
          <section
            v-for="variant in selectedTemplateForPreview.variants"
            :key="`${selectedTemplateForPreview.name}-${variant.language}-details`"
            class="space-y-2 py-3 first:pt-0 last:pb-0"
            data-test="template-variant-details"
          >
            <div class="flex flex-wrap items-center justify-between gap-2">
              <span class="text-sm font-medium text-n-slate-12">
                {{ getLanguageLabel(variant.language) }}
              </span>
              <DsStatusDot
                :status="getStatusDotTone(variant.status)"
                :label="getStatusLabel(variant.status)"
              />
            </div>
            <p
              v-if="getTemplateHeaderPreview(variant)"
              class="mb-0 whitespace-pre-wrap break-words text-sm text-n-slate-11"
            >
              <span class="font-medium text-n-slate-12">
                {{ t('WHATSAPP_TEMPLATES.PICKER.HEADER') }}:
              </span>
              {{ getTemplateHeaderPreview(variant) }}
            </p>
            <p
              v-if="getTemplateBodyPreview(variant)"
              class="mb-0 whitespace-pre-wrap break-words text-sm text-n-slate-11"
            >
              <span class="font-medium text-n-slate-12">
                {{ t('WHATSAPP_TEMPLATES.PICKER.BODY') }}:
              </span>
              {{ getTemplateBodyPreview(variant) }}
            </p>
            <p
              v-if="getTemplateFooterPreview(variant)"
              class="mb-0 whitespace-pre-wrap break-words text-sm text-n-slate-11"
            >
              <span class="font-medium text-n-slate-12">
                {{ t('WHATSAPP_TEMPLATES.PICKER.FOOTER') }}:
              </span>
              {{ getTemplateFooterPreview(variant) }}
            </p>
            <div v-if="getTemplateButtons(variant).length">
              <p class="mb-0 text-xs font-medium text-n-slate-12">
                {{ t('WHATSAPP_TEMPLATES.PICKER.BUTTONS') }}
              </p>
              <ul class="mb-0 list-inside list-disc text-xs text-n-slate-11">
                <li
                  v-for="(button, index) in getTemplateButtons(variant)"
                  :key="`${button.type}-${button.text}-${index}`"
                >
                  {{ button.text || button.type }}
                  <span v-if="button.url"> · {{ button.url }}</span>
                  <span v-if="button.phone_number">
                    · {{ button.phone_number }}
                  </span>
                </li>
              </ul>
            </div>
            <div v-if="getTemplateCarouselCards(variant).length">
              <p class="mb-0 text-xs font-medium text-n-slate-12">
                {{ t('WHATSAPP_TEMPLATES.MANAGEMENT.CAROUSEL.TITLE') }}
              </p>
              <div
                v-for="(card, index) in getTemplateCarouselCards(variant)"
                :key="`${variant.language}-carousel-${index}`"
                class="mt-1 border-t border-n-weak pt-2"
                data-test="template-carousel-card"
              >
                <p class="mb-1 text-xs font-medium text-n-slate-12">
                  {{
                    t('WHATSAPP_TEMPLATES.MANAGEMENT.CAROUSEL.CARD_TITLE', {
                      index: index + 1,
                    })
                  }}
                </p>
                <p
                  v-if="card.body_text"
                  class="mb-0 whitespace-pre-wrap break-words text-xs text-n-slate-11"
                >
                  {{ card.body_text }}
                </p>
                <p v-if="card.header_type" class="mb-0 text-xs text-n-slate-10">
                  {{ card.header_type }}
                </p>
                <ul
                  v-if="card.buttons?.length"
                  class="mb-0 list-inside list-disc text-xs text-n-slate-11"
                >
                  <li
                    v-for="(button, buttonIndex) in card.buttons"
                    :key="buttonIndex"
                  >
                    {{ button.text || button.type }}
                    <span v-if="button.url"> · {{ button.url }}</span>
                    <span v-if="button.phone_number">
                      · {{ button.phone_number }}
                    </span>
                  </li>
                </ul>
              </div>
            </div>
            <div
              v-if="getTemplateParameters(variant).length"
              class="flex flex-wrap gap-1"
            >
              <span
                v-for="parameter in getTemplateParameters(variant)"
                :key="`${selectedTemplateForPreview.name}-${variant.language}-${parameter}`"
                class="rounded-md bg-n-alpha-2 px-2 py-0.5 text-xs font-medium text-n-slate-11"
              >
                {{ parameter }}
              </span>
            </div>
            <div
              v-if="
                variant.rejected_reason && variant.rejected_reason !== 'NONE'
              "
            >
              <p class="mb-0 text-xs font-medium text-n-ruby-11">
                {{
                  t('WHATSAPP_TEMPLATES.MANAGEMENT.REJECTION_REASON', {
                    language: getLanguageLabel(variant.language),
                  })
                }}
              </p>
              <p
                class="mb-0 whitespace-pre-wrap break-words text-xs text-n-ruby-11"
              >
                {{ getRejectionReasonLabel(variant.rejected_reason) }}
              </p>
            </div>
          </section>
        </div>

        <p
          v-if="previewEditDisabledReason"
          data-test="edit-disabled-hint"
          class="mb-0 rounded-lg bg-n-alpha-1 px-3 py-2 text-xs text-n-slate-11"
        >
          {{ previewEditDisabledReason }}
        </p>
      </div>

      <template #footer>
        <div
          v-if="selectedTemplateForPreview"
          class="flex w-full flex-wrap items-center justify-between gap-2"
        >
          <div>
            <Button
              v-if="canDeleteTemplate(selectedTemplateForPreview)"
              variant="ghost"
              color="ruby"
              size="sm"
              icon="i-lucide-trash-2"
              data-test="delete-template-button"
              :label="t('WHATSAPP_TEMPLATES.MANAGEMENT.DELETE_ACTION')"
              @click="openDeleteDialog(selectedTemplateForPreview)"
            />
          </div>
          <div class="flex items-center gap-2">
            <Button
              variant="faded"
              color="slate"
              size="sm"
              :label="t('DIALOG.BUTTONS.CLOSE')"
              @click="previewDialogRef?.close()"
            />
            <span
              v-tooltip.top="previewEditDisabledReason || undefined"
              :title="previewEditDisabledReason || undefined"
              class="inline-flex"
            >
              <Button
                size="sm"
                icon="i-lucide-pencil"
                data-test="edit-template-button"
                :label="t('WHATSAPP_TEMPLATES.MANAGEMENT.EDIT_ACTION')"
                :disabled="!canEditActivePreviewVariant"
                @click="openEditDialog"
              />
            </span>
          </div>
        </div>
      </template>
    </Dialog>

    <Dialog
      ref="deleteDialogRef"
      type="alert"
      :title="t('WHATSAPP_TEMPLATES.MANAGEMENT.DELETE_TITLE')"
      :description="
        t('WHATSAPP_TEMPLATES.MANAGEMENT.DELETE_DESCRIPTION', {
          templateName: templatePendingDelete?.name || '',
        })
      "
      :confirm-button-label="t('WHATSAPP_TEMPLATES.MANAGEMENT.DELETE_ACTION')"
      :cancel-button-label="t('DIALOG.BUTTONS.CANCEL')"
      :is-loading="isDeletingTemplate"
      @confirm="deleteTemplate"
      @close="templatePendingDelete = null"
    />
  </section>
</template>

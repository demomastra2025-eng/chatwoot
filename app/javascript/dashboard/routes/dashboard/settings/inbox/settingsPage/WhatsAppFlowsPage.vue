<script setup>
import { computed, reactive, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import { useStore } from 'dashboard/composables/store';
import { useAlert } from 'dashboard/composables';
import { getIntlLocale, getLanguageName } from '../helpers/intlLocale';
import Button from 'dashboard/components-next/button/Button.vue';
import ComboBox from 'dashboard/components-next/combobox/ComboBox.vue';
import Dialog from 'dashboard/components-next/dialog/Dialog.vue';
import Input from 'dashboard/components-next/input/Input.vue';
import Switch from 'dashboard/components-next/switch/Switch.vue';
import DsTable from 'dashboard/components-next/ds/DsTable.vue';
import DsStatusDot from 'dashboard/components-next/ds/DsStatusDot.vue';
import PaginationFooter from 'dashboard/components-next/pagination/PaginationFooter.vue';
import SettingsFieldSection from 'dashboard/components-next/Settings/SettingsFieldSection.vue';

const props = defineProps({
  inbox: {
    type: Object,
    required: true,
  },
  embedded: {
    type: Boolean,
    default: false,
  },
});

const ITEMS_PER_PAGE = 20;

const { t, locale: uiLocale } = useI18n();
const store = useStore();

const searchQuery = ref('');
const currentPage = ref(1);
const isSyncingFlows = ref(false);
const isSettingUpEncryption = ref(false);
const isRotatingKeys = ref(false);
const isProvisioningBooking = ref(false);
const isProvisioningIntake = ref(false);
const isRemovingFlow = ref(false);
const publishingFlowIds = ref(new Set());
const flowPendingRemove = ref(null);
const removeDialogRef = ref(null);
const createDialogRef = ref(null);
const encryptionDialogRef = ref(null);

const bookingForm = reactive({
  locale: 'ru',
  name: '',
  specialistLabel: '',
  serviceLabel: '',
  confirmCta: '',
  clinicPreset: '',
  showServices: false,
  publish: true,
});

const CLINIC_PRESET_OPTIONS = [
  { value: 'general', label: 'Общая клиника / медцентр' },
  { value: 'dentistry', label: 'Стоматология' },
  { value: 'cosmetology', label: 'Косметология / бьюти' },
  { value: 'diagnostics', label: 'Диагностика / лаборатория' },
  { value: 'gynecology', label: 'Гинекология / репродуктология' },
];
const clinicPresetOptions = computed(() => CLINIC_PRESET_OPTIONS);

const FIELD_LABEL_MAX_LENGTH = 20;
const CTA_LABEL_MAX_LENGTH = 35;

const flowsConfig = computed(
  () =>
    props.inbox?.provider_config?.whatsapp_flows ||
    props.inbox?.whatsapp_flows ||
    {}
);

const flows = computed(() =>
  Array.isArray(flowsConfig.value?.flows) ? flowsConfig.value.flows : []
);

const bookingFlowId = computed(() =>
  flowsConfig.value?.booking_flow_id
    ? String(flowsConfig.value.booking_flow_id)
    : ''
);

const encryptionStatus = computed(
  () => flowsConfig.value?.encryption_status || 'not_configured'
);

const isEncryptionConfigured = computed(
  () => encryptionStatus.value === 'configured'
);

const formatTimestamp = raw => {
  if (!raw) return '';
  const date = new Date(raw);
  if (Number.isNaN(date.getTime())) return '';
  return new Intl.DateTimeFormat(getIntlLocale(uiLocale.value), {
    dateStyle: 'medium',
    timeStyle: 'short',
  }).format(date);
};

const lastSyncedText = computed(
  () =>
    formatTimestamp(flowsConfig.value?.synced_at) ||
    t('INBOX_MGMT.WHATSAPP_FLOWS.NOT_SYNCED_YET')
);

const publicKeyUploadedText = computed(() =>
  formatTimestamp(flowsConfig.value?.public_key_uploaded_at)
);

const encryptionStatusLabel = computed(() => {
  switch (encryptionStatus.value) {
    case 'configured':
      return t('INBOX_MGMT.WHATSAPP_FLOWS.ENCRYPTION.STATUS_CONFIGURED');
    case 'pending_upload':
      return t('INBOX_MGMT.WHATSAPP_FLOWS.ENCRYPTION.STATUS_PENDING');
    case 'error':
      return t('INBOX_MGMT.WHATSAPP_FLOWS.ENCRYPTION.STATUS_ERROR');
    default:
      return t('INBOX_MGMT.WHATSAPP_FLOWS.ENCRYPTION.STATUS_NOT_CONFIGURED');
  }
});

const encryptionDotTone = computed(() => {
  switch (encryptionStatus.value) {
    case 'configured':
      return 'good';
    case 'pending_upload':
      return 'warn';
    case 'error':
      return 'bad';
    default:
      return 'neutral';
  }
});

const bookingLocaleOptions = computed(() =>
  ['ru', 'kk', 'en'].map(code => ({
    value: code,
    label: `${getLanguageName(code, uiLocale.value)} (${code})`,
  }))
);

const getFlowStatusLabel = status => {
  const normalized = String(status || 'DRAFT').toUpperCase();
  switch (normalized) {
    case 'PUBLISHED':
      return t('INBOX_MGMT.WHATSAPP_FLOWS.STATUSES.PUBLISHED');
    case 'DRAFT':
      return t('INBOX_MGMT.WHATSAPP_FLOWS.STATUSES.DRAFT');
    case 'DEPRECATED':
      return t('INBOX_MGMT.WHATSAPP_FLOWS.STATUSES.DEPRECATED');
    case 'BLOCKED':
      return t('INBOX_MGMT.WHATSAPP_FLOWS.STATUSES.BLOCKED');
    case 'THROTTLED':
      return t('INBOX_MGMT.WHATSAPP_FLOWS.STATUSES.THROTTLED');
    default:
      return normalized;
  }
};

const getFlowStatusDotTone = status => {
  const normalized = String(status || 'DRAFT').toUpperCase();
  if (normalized === 'PUBLISHED') return 'good';
  if (['DEPRECATED', 'BLOCKED', 'THROTTLED'].includes(normalized)) {
    return 'bad';
  }
  return 'warn';
};

const isBookingFlow = flow =>
  (bookingFlowId.value && String(flow?.id) === bookingFlowId.value) ||
  flow?.kind === 'booking';

const isDraftFlow = flow =>
  String(flow?.status || 'DRAFT').toUpperCase() === 'DRAFT';

const canRemoveFlow = flow => {
  const normalized = String(flow?.status || 'DRAFT').toUpperCase();
  return normalized !== 'DEPRECATED';
};

const canRotateEncryptionKeys = computed(
  () => encryptionStatus.value !== 'not_configured'
);

const requiresDeprecateOnRemove = flow => !isDraftFlow(flow);

const filteredFlows = computed(() => {
  const query = searchQuery.value.trim().toLowerCase();
  if (!query) return flows.value;

  return flows.value.filter(flow => {
    const haystack = [
      flow.name,
      flow.id,
      flow.status,
      getFlowStatusLabel(flow.status),
      ...(Array.isArray(flow.categories) ? flow.categories : []),
    ]
      .filter(Boolean)
      .join(' ')
      .toLowerCase();
    return haystack.includes(query);
  });
});

watch([searchQuery, () => filteredFlows.value.length], () => {
  const maxPage = Math.max(
    1,
    Math.ceil(filteredFlows.value.length / ITEMS_PER_PAGE)
  );
  if (currentPage.value > maxPage) {
    currentPage.value = 1;
  }
});

const paginatedFlows = computed(() => {
  const start = (currentPage.value - 1) * ITEMS_PER_PAGE;
  return filteredFlows.value.slice(start, start + ITEMS_PER_PAGE);
});

const tableColumns = computed(() => [
  {
    key: 'name',
    label: t('INBOX_MGMT.WHATSAPP_FLOWS.COLUMNS.NAME'),
    headerClass: 'w-[32%]',
  },
  {
    key: 'status',
    label: t('INBOX_MGMT.WHATSAPP_FLOWS.COLUMNS.STATUS'),
    headerClass: 'w-[15%]',
  },
  {
    key: 'categories',
    label: t('INBOX_MGMT.WHATSAPP_FLOWS.COLUMNS.CATEGORIES'),
    headerClass: 'w-[21%]',
  },
  {
    key: 'notes',
    label: t('INBOX_MGMT.WHATSAPP_FLOWS.COLUMNS.NOTES'),
    headerClass: 'w-[20%]',
  },
  {
    key: 'actions',
    label: t('INBOX_MGMT.WHATSAPP_FLOWS.COLUMNS.ACTIONS'),
    align: 'end',
    headerClass: 'w-[12%]',
  },
]);

const getValidationErrorMessages = flow => {
  const messages = [];
  if (flow?.last_publish_error) {
    messages.push(String(flow.last_publish_error));
  }
  if (Array.isArray(flow?.validation_errors)) {
    flow.validation_errors.forEach(err => {
      const msg =
        typeof err === 'string'
          ? err
          : err?.message || err?.error || err?.error_type || '';
      if (msg) messages.push(msg);
    });
  }
  return messages;
};

const openCreateDialog = () => {
  createDialogRef.value?.open();
};

const openEncryptionDialog = () => {
  encryptionDialogRef.value?.open();
};

const setupEncryption = async (rotateKeys = false) => {
  try {
    if (rotateKeys) {
      isRotatingKeys.value = true;
    } else {
      isSettingUpEncryption.value = true;
    }
    await store.dispatch('inboxes/setupWhatsAppFlowsEncryption', {
      inboxId: props.inbox.id,
      rotateKeys: Boolean(rotateKeys),
    });
    useAlert(t('INBOX_MGMT.WHATSAPP_FLOWS.ENCRYPTION.SETUP_SUCCESS'));
  } catch (error) {
    useAlert(error.message);
  } finally {
    isSettingUpEncryption.value = false;
    isRotatingKeys.value = false;
  }
};

const syncFlows = async () => {
  try {
    isSyncingFlows.value = true;
    await store.dispatch('inboxes/syncWhatsAppFlows', props.inbox.id);
    useAlert(t('INBOX_MGMT.WHATSAPP_FLOWS.SYNC_SUCCESS'));
  } catch (error) {
    useAlert(error.message);
  } finally {
    isSyncingFlows.value = false;
  }
};

const validateBookingFormLabels = () => {
  if (
    bookingForm.specialistLabel.trim().length > FIELD_LABEL_MAX_LENGTH ||
    bookingForm.serviceLabel.trim().length > FIELD_LABEL_MAX_LENGTH
  ) {
    return t('INBOX_MGMT.WHATSAPP_FLOWS.BOOKING.FIELD_LABEL_MAX_LENGTH');
  }
  if (bookingForm.confirmCta.trim().length > CTA_LABEL_MAX_LENGTH) {
    return t('INBOX_MGMT.WHATSAPP_FLOWS.BOOKING.CTA_MAX_LENGTH');
  }
  return '';
};

const notifyProvisionOutcome = (updatedInbox, requestedPublish) => {
  const latestCfg = updatedInbox?.provider_config?.whatsapp_flows;
  const latestFlows = Array.isArray(latestCfg?.flows) ? latestCfg.flows : [];
  const createdFlow =
    latestFlows.find(
      item => String(item?.id) === String(latestCfg?.booking_flow_id || '')
    ) || latestFlows[0];

  if (
    requestedPublish &&
    createdFlow &&
    String(createdFlow.status || '').toUpperCase() !== 'PUBLISHED'
  ) {
    const reason = getValidationErrorMessages(createdFlow)[0];
    useAlert(
      reason
        ? t('INBOX_MGMT.WHATSAPP_FLOWS.BOOKING.PROVISION_DRAFT_WARNING', {
            reason,
          })
        : t('INBOX_MGMT.WHATSAPP_FLOWS.BOOKING.PROVISION_DRAFT_FALLBACK')
    );
    return;
  }

  useAlert(t('INBOX_MGMT.WHATSAPP_FLOWS.BOOKING.PROVISION_SUCCESS'));
};

const provisionBookingFlow = async () => {
  const labelError = validateBookingFormLabels();
  if (labelError) {
    useAlert(labelError);
    return;
  }

  try {
    isProvisioningBooking.value = true;
    const payload = {
      locale: bookingForm.locale || 'ru',
      publish: Boolean(bookingForm.publish),
    };
    if (bookingForm.name.trim()) payload.name = bookingForm.name.trim();
    if (bookingForm.specialistLabel.trim()) {
      payload.specialist_label = bookingForm.specialistLabel.trim();
    }
    if (bookingForm.serviceLabel.trim()) {
      payload.service_label = bookingForm.serviceLabel.trim();
    }
    if (bookingForm.confirmCta.trim()) {
      payload.confirm_cta = bookingForm.confirmCta.trim();
    }
    if (bookingForm.clinicPreset) {
      payload.clinic_preset = bookingForm.clinicPreset;
    }
    if (bookingForm.showServices) {
      payload.show_services = true;
    }

    const updatedInbox = await store.dispatch(
      'inboxes/provisionWhatsAppBookingFlow',
      {
        inboxId: props.inbox.id,
        whatsappFlow: payload,
      }
    );
    notifyProvisionOutcome(updatedInbox, payload.publish);
    createDialogRef.value?.close();
  } catch (error) {
    useAlert(error.message);
  } finally {
    isProvisioningBooking.value = false;
  }
};

const provisionIntakeFlow = async () => {
  try {
    isProvisioningIntake.value = true;
    const payload = {
      flow_type: 'clinic_intake',
      locale: bookingForm.locale || 'ru',
      publish: Boolean(bookingForm.publish),
    };
    if (bookingForm.clinicPreset) {
      payload.clinic_preset = bookingForm.clinicPreset;
    }
    const updatedInbox = await store.dispatch(
      'inboxes/provisionWhatsAppBookingFlow',
      {
        inboxId: props.inbox.id,
        whatsappFlow: payload,
      }
    );
    notifyProvisionOutcome(updatedInbox, payload.publish);
    createDialogRef.value?.close();
  } catch (error) {
    useAlert(error.message);
  } finally {
    isProvisioningIntake.value = false;
  }
};

const publishFlow = async flow => {
  const flowId = String(flow?.id || '');
  if (!flowId || publishingFlowIds.value.has(flowId)) return;

  publishingFlowIds.value.add(flowId);
  try {
    await store.dispatch('inboxes/publishWhatsAppFlow', {
      inboxId: props.inbox.id,
      flowId,
    });
    useAlert(t('INBOX_MGMT.WHATSAPP_FLOWS.PUBLISH_SUCCESS'));
  } catch (error) {
    useAlert(error.message);
  } finally {
    publishingFlowIds.value.delete(flowId);
  }
};

const openRemoveDialog = flow => {
  flowPendingRemove.value = flow;
  removeDialogRef.value?.open();
};

const confirmRemoveFlow = async () => {
  if (!flowPendingRemove.value?.id) return;

  const shouldDeprecate = requiresDeprecateOnRemove(flowPendingRemove.value);
  try {
    isRemovingFlow.value = true;
    await store.dispatch('inboxes/deleteWhatsAppFlow', {
      inboxId: props.inbox.id,
      flowId: String(flowPendingRemove.value.id),
    });
    useAlert(
      shouldDeprecate
        ? t('INBOX_MGMT.WHATSAPP_FLOWS.DEPRECATE_SUCCESS')
        : t('INBOX_MGMT.WHATSAPP_FLOWS.DELETE_SUCCESS')
    );
    removeDialogRef.value?.close();
    flowPendingRemove.value = null;
  } catch (error) {
    useAlert(error.message);
  } finally {
    isRemovingFlow.value = false;
  }
};

const sectionComponent = computed(() =>
  props.embedded ? 'div' : SettingsFieldSection
);

const containerClass = computed(() =>
  props.embedded ? 'space-y-3' : 'mx-6 space-y-3'
);
</script>

<template>
  <div :class="containerClass">
    <component
      :is="sectionComponent"
      :label="
        props.embedded ? undefined : t('INBOX_MGMT.WHATSAPP_FLOWS.PAGE_TITLE')
      "
      :help-text="
        props.embedded
          ? undefined
          : t('INBOX_MGMT.WHATSAPP_FLOWS.PAGE_DESCRIPTION')
      "
    >
      <div class="flex flex-col gap-3">
        <div
          class="flex flex-col gap-2 sm:flex-row sm:items-center sm:justify-between"
          data-test="whatsapp-flows-toolbar"
        >
          <div
            class="flex min-w-0 flex-1 flex-wrap items-center gap-x-3 gap-y-2"
          >
            <div class="w-full max-w-md shrink-0">
              <Input
                v-model="searchQuery"
                size="sm"
                type="search"
                :placeholder="t('INBOX_MGMT.WHATSAPP_FLOWS.SEARCH_PLACEHOLDER')"
              />
            </div>

            <button
              type="button"
              data-test="encryption-status-indicator"
              class="inline-flex h-8 shrink-0 items-center gap-2 rounded-lg border border-n-weak bg-n-solid-2 px-2.5 text-xs text-n-slate-11 transition-colors hover:bg-n-alpha-2 hover:text-n-slate-12"
              :title="t('INBOX_MGMT.WHATSAPP_FLOWS.ENCRYPTION.TITLE')"
              @click="openEncryptionDialog"
            >
              <span class="text-n-slate-10">
                {{ t('INBOX_MGMT.WHATSAPP_FLOWS.ENCRYPTION.SHORT_LABEL') }}:
              </span>
              <DsStatusDot
                :status="encryptionDotTone"
                :label="encryptionStatusLabel"
              />
            </button>

            <span class="min-w-0 text-xs text-n-slate-10 tabular-nums">
              {{
                t('INBOX_MGMT.WHATSAPP_FLOWS.LAST_SYNC', {
                  timestamp: lastSyncedText,
                })
              }}
            </span>
          </div>

          <div class="flex shrink-0 flex-wrap items-center gap-2">
            <Button
              variant="outline"
              color="slate"
              size="sm"
              icon="i-lucide-refresh-cw"
              data-test="sync-flows-button"
              :label="t('INBOX_MGMT.WHATSAPP_FLOWS.SYNC_BUTTON')"
              :is-loading="isSyncingFlows"
              @click="syncFlows"
            />
            <Button
              size="sm"
              icon="i-lucide-plus"
              data-test="open-create-flow-button"
              :label="t('INBOX_MGMT.WHATSAPP_FLOWS.CREATE_BUTTON')"
              @click="openCreateDialog"
            />
          </div>
        </div>

        <div
          class="overflow-hidden rounded-xl border border-n-weak bg-n-surface-1"
        >
          <DsTable
            variant="workspace"
            :columns="tableColumns"
            :rows="paginatedFlows"
            row-key="id"
            :empty-text="
              flows.length
                ? t('INBOX_MGMT.WHATSAPP_FLOWS.NO_RESULTS_TITLE')
                : t('INBOX_MGMT.WHATSAPP_FLOWS.EMPTY_TITLE')
            "
            :empty-description="
              flows.length
                ? t('INBOX_MGMT.WHATSAPP_FLOWS.NO_RESULTS_DESCRIPTION')
                : t('INBOX_MGMT.WHATSAPP_FLOWS.EMPTY_DESCRIPTION')
            "
          >
            <template #cell-name="{ row }">
              <div
                class="flex min-w-0 flex-col gap-0.5 py-0.5"
                data-test="whatsapp-flow-row"
              >
                <div class="flex min-w-0 items-center gap-2">
                  <span
                    class="truncate font-medium text-n-slate-12"
                    :title="row.name"
                  >
                    {{ row.name }}
                  </span>
                  <span
                    v-if="isBookingFlow(row)"
                    class="shrink-0 rounded-md bg-n-brand/10 px-1.5 py-0.5 text-[10px] font-medium text-n-brand"
                    data-test="flow-booking-badge"
                  >
                    {{ t('INBOX_MGMT.WHATSAPP_FLOWS.BOOKING_BADGE') }}
                  </span>
                </div>
                <span class="text-xs text-n-slate-10 tabular-nums">
                  {{
                    t('INBOX_MGMT.WHATSAPP_FLOWS.FLOW_ID_LABEL', {
                      id: row.id,
                    })
                  }}
                </span>
              </div>
            </template>

            <template #cell-status="{ row }">
              <DsStatusDot
                data-test="flow-status-badge"
                :status="getFlowStatusDotTone(row.status)"
                :label="getFlowStatusLabel(row.status)"
              />
            </template>

            <template #cell-categories="{ row }">
              <span class="text-sm text-n-slate-11">
                {{
                  Array.isArray(row.categories) && row.categories.length
                    ? row.categories.join(', ')
                    : '—'
                }}
              </span>
            </template>

            <template #cell-notes="{ row }">
              <ul
                v-if="getValidationErrorMessages(row).length"
                class="m-0 list-none p-0 text-xs text-n-ruby-11"
                data-test="flow-validation-errors"
              >
                <li
                  v-for="(errMsg, idx) in getValidationErrorMessages(row)"
                  :key="`${row.id}-err-${idx}`"
                  class="truncate"
                  :title="errMsg"
                >
                  {{ errMsg }}
                </li>
              </ul>
              <span v-else class="text-sm text-n-slate-10">{{ '—' }}</span>
            </template>

            <template #cell-actions="{ row }">
              <div class="inline-flex items-center justify-end gap-1.5">
                <Button
                  v-if="isDraftFlow(row)"
                  variant="outline"
                  color="slate"
                  size="xs"
                  icon="i-lucide-upload-cloud"
                  data-test="publish-flow-button"
                  :label="t('INBOX_MGMT.WHATSAPP_FLOWS.PUBLISH_ACTION')"
                  :is-loading="publishingFlowIds.has(String(row.id))"
                  @click="publishFlow(row)"
                />
                <Button
                  v-if="canRemoveFlow(row)"
                  variant="ghost"
                  color="ruby"
                  size="xs"
                  icon="i-lucide-trash-2"
                  data-test="remove-flow-button"
                  :aria-label="
                    requiresDeprecateOnRemove(row)
                      ? `${t('INBOX_MGMT.WHATSAPP_FLOWS.DEPRECATE_ACTION')}: ${row.name}`
                      : `${t('INBOX_MGMT.WHATSAPP_FLOWS.DELETE_ACTION')}: ${row.name}`
                  "
                  :title="
                    requiresDeprecateOnRemove(row)
                      ? `${t('INBOX_MGMT.WHATSAPP_FLOWS.DEPRECATE_ACTION')}: ${row.name}`
                      : `${t('INBOX_MGMT.WHATSAPP_FLOWS.DELETE_ACTION')}: ${row.name}`
                  "
                  @click="openRemoveDialog(row)"
                />
              </div>
            </template>
          </DsTable>

          <PaginationFooter
            v-if="filteredFlows.length > 0"
            compact
            :current-page="currentPage"
            :total-items="filteredFlows.length"
            :items-per-page="ITEMS_PER_PAGE"
            @update:current-page="currentPage = $event"
          />
        </div>
      </div>
    </component>

    <Dialog
      ref="createDialogRef"
      width="2xl"
      overflow-y-auto
      :title="t('INBOX_MGMT.WHATSAPP_FLOWS.BOOKING.TITLE')"
      :description="t('INBOX_MGMT.WHATSAPP_FLOWS.BOOKING.DESCRIPTION')"
      :show-confirm-button="false"
      :cancel-button-label="t('DIALOG.BUTTONS.CANCEL')"
    >
      <div class="space-y-5" data-test="whatsapp-flows-booking-form">
        <div class="grid grid-cols-1 gap-4 sm:grid-cols-2">
          <div class="flex flex-col gap-1.5">
            <label class="text-xs font-medium text-n-slate-12">
              {{ t('INBOX_MGMT.WHATSAPP_FLOWS.BOOKING.CLINIC_PRESET_LABEL') }}
            </label>
            <ComboBox
              v-model="bookingForm.clinicPreset"
              :options="clinicPresetOptions"
              input-like
            />
          </div>
          <div class="flex flex-col gap-1.5">
            <label class="text-xs font-medium text-n-slate-12">
              {{ t('INBOX_MGMT.WHATSAPP_FLOWS.BOOKING.LOCALE_LABEL') }}
            </label>
            <ComboBox
              v-model="bookingForm.locale"
              :options="bookingLocaleOptions"
              input-like
            />
          </div>
        </div>

        <div class="grid grid-cols-1 gap-4 sm:grid-cols-2">
          <Input
            v-model="bookingForm.name"
            :label="t('INBOX_MGMT.WHATSAPP_FLOWS.BOOKING.NAME_LABEL')"
            :placeholder="
              t('INBOX_MGMT.WHATSAPP_FLOWS.BOOKING.NAME_PLACEHOLDER')
            "
          />
          <Input
            v-model="bookingForm.confirmCta"
            :label="t('INBOX_MGMT.WHATSAPP_FLOWS.BOOKING.CTA_LABEL')"
            :placeholder="
              t('INBOX_MGMT.WHATSAPP_FLOWS.BOOKING.CTA_PLACEHOLDER')
            "
          />
        </div>

        <div class="grid grid-cols-1 gap-4 sm:grid-cols-2">
          <Input
            v-model="bookingForm.specialistLabel"
            :label="t('INBOX_MGMT.WHATSAPP_FLOWS.BOOKING.SPECIALIST_LABEL')"
            :placeholder="
              t('INBOX_MGMT.WHATSAPP_FLOWS.BOOKING.SPECIALIST_PLACEHOLDER')
            "
          />
          <Input
            v-model="bookingForm.serviceLabel"
            :label="t('INBOX_MGMT.WHATSAPP_FLOWS.BOOKING.SERVICE_LABEL')"
            :placeholder="
              t('INBOX_MGMT.WHATSAPP_FLOWS.BOOKING.SERVICE_PLACEHOLDER')
            "
          />
        </div>

        <div
          class="flex flex-col gap-3 border-t border-n-weak pt-4 sm:flex-row sm:items-center sm:justify-between"
        >
          <div class="flex flex-col gap-2">
            <label
              class="flex cursor-pointer items-center gap-2 text-xs font-normal text-n-slate-12"
            >
              <Switch
                v-model="bookingForm.showServices"
                data-test="booking-show-services-switch"
                :aria-label="
                  t('INBOX_MGMT.WHATSAPP_FLOWS.BOOKING.SHOW_SERVICES_LABEL')
                "
              />
              <span>
                {{ t('INBOX_MGMT.WHATSAPP_FLOWS.BOOKING.SHOW_SERVICES_LABEL') }}
              </span>
            </label>
            <label
              class="flex cursor-pointer items-center gap-2 text-xs font-normal text-n-slate-12"
            >
              <Switch
                v-model="bookingForm.publish"
                :aria-label="
                  t('INBOX_MGMT.WHATSAPP_FLOWS.BOOKING.PUBLISH_LABEL')
                "
              />
              <span>
                {{ t('INBOX_MGMT.WHATSAPP_FLOWS.BOOKING.PUBLISH_LABEL') }}
              </span>
            </label>
          </div>
          <div class="flex flex-wrap items-center gap-2">
            <Button
              size="sm"
              variant="outline"
              color="slate"
              icon="i-lucide-file-check-2"
              data-test="provision-intake-flow-button"
              label="Создать Flow анализов и справок"
              :is-loading="isProvisioningIntake"
              @click="provisionIntakeFlow"
            />
            <Button
              size="sm"
              icon="i-lucide-plus"
              data-test="provision-booking-flow-button"
              :label="t('INBOX_MGMT.WHATSAPP_FLOWS.BOOKING.PROVISION_BUTTON')"
              :is-loading="isProvisioningBooking"
              @click="provisionBookingFlow"
            />
          </div>
        </div>
      </div>
    </Dialog>

    <Dialog
      ref="encryptionDialogRef"
      width="lg"
      :title="t('INBOX_MGMT.WHATSAPP_FLOWS.ENCRYPTION.TITLE')"
      :description="t('INBOX_MGMT.WHATSAPP_FLOWS.ENCRYPTION.DESCRIPTION')"
      :show-confirm-button="false"
      :cancel-button-label="t('DIALOG.BUTTONS.CLOSE')"
    >
      <div class="space-y-4" data-test="whatsapp-flows-encryption-dialog">
        <div
          class="flex items-center justify-between gap-3 border-y border-n-weak py-3"
        >
          <DsStatusDot
            data-test="encryption-status-badge"
            :status="encryptionDotTone"
            :label="encryptionStatusLabel"
          />
          <span
            v-if="publicKeyUploadedText"
            class="text-xs text-n-slate-10 tabular-nums"
          >
            {{
              t('INBOX_MGMT.WHATSAPP_FLOWS.ENCRYPTION.UPLOADED_AT', {
                timestamp: publicKeyUploadedText,
              })
            }}
          </span>
        </div>

        <div class="flex flex-wrap items-center justify-end gap-2">
          <Button
            v-if="canRotateEncryptionKeys"
            variant="ghost"
            color="slate"
            size="sm"
            icon="i-lucide-key-round"
            data-test="rotate-encryption-keys-button"
            :label="t('INBOX_MGMT.WHATSAPP_FLOWS.ENCRYPTION.ROTATE_BUTTON')"
            :is-loading="isRotatingKeys"
            @click="setupEncryption(true)"
          />
          <Button
            variant="outline"
            color="slate"
            size="sm"
            icon="i-lucide-shield-check"
            data-test="setup-encryption-button"
            :label="
              isEncryptionConfigured
                ? t('INBOX_MGMT.WHATSAPP_FLOWS.ENCRYPTION.REUPLOAD_BUTTON')
                : t('INBOX_MGMT.WHATSAPP_FLOWS.ENCRYPTION.SETUP_BUTTON')
            "
            :is-loading="isSettingUpEncryption"
            @click="setupEncryption(false)"
          />
        </div>
      </div>
    </Dialog>

    <Dialog
      ref="removeDialogRef"
      type="alert"
      :title="
        requiresDeprecateOnRemove(flowPendingRemove)
          ? t('INBOX_MGMT.WHATSAPP_FLOWS.DEPRECATE_TITLE')
          : t('INBOX_MGMT.WHATSAPP_FLOWS.DELETE_TITLE')
      "
      :description="
        requiresDeprecateOnRemove(flowPendingRemove)
          ? t('INBOX_MGMT.WHATSAPP_FLOWS.DEPRECATE_DESCRIPTION', {
              flowName: flowPendingRemove?.name || '',
            })
          : t('INBOX_MGMT.WHATSAPP_FLOWS.DELETE_DESCRIPTION', {
              flowName: flowPendingRemove?.name || '',
            })
      "
      :confirm-button-label="
        requiresDeprecateOnRemove(flowPendingRemove)
          ? t('INBOX_MGMT.WHATSAPP_FLOWS.DEPRECATE_ACTION')
          : t('INBOX_MGMT.WHATSAPP_FLOWS.DELETE_ACTION')
      "
      :cancel-button-label="t('DIALOG.BUTTONS.CANCEL')"
      :is-loading="isRemovingFlow"
      @confirm="confirmRemoveFlow"
      @close="flowPendingRemove = null"
    />
  </div>
</template>

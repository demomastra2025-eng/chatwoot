<script setup>
import { computed, onBeforeUnmount, reactive, ref, watch } from 'vue';
import { format } from 'date-fns';
import { useI18n } from 'vue-i18n';
import CrmDealsAPI from 'dashboard/api/crm/deals';
import CrmTasksAPI from 'dashboard/api/crm/tasks';
import { useAlert } from 'dashboard/composables';
import { useMapGetter } from 'dashboard/composables/store';
import { isCommunicationThread } from 'dashboard/helper/communicationThreadHelper';
import CrmTaskFormFields from 'dashboard/components-next/CRM/CrmTaskFormFields.vue';
import {
  taskStatusLabel,
  taskTypeLabel,
} from 'dashboard/components-next/CRM/taskCatalogLabels';
import { normalizeCrmTaskTypeColor } from 'dashboard/components-next/CRM/taskTypeMetadata';
import {
  fetchAppointmentOptionById,
  fetchAppointmentOptions,
  fetchContactOptionById,
  fetchContactOptions,
  formatAppointmentContactOption,
  formatAppointmentOption,
  formatContactOption,
  formatFallbackEntityOption,
  hasNamedAppointmentContact,
  isRequestCanceled,
  mergeSelectedEntityOption,
  resolveEntityTimezone,
} from 'dashboard/components-next/CRM/taskEntityOptions';
import Button from 'dashboard/components-next/button/Button.vue';
import SchedulingDrawer from 'dashboard/components-next/Scheduling/SchedulingDrawer.vue';
import { buildDefaultCustomAttributes } from 'dashboard/stores/crm/customFieldDefaults';
import { useCrmReferencesStore } from 'dashboard/stores/crm/references';
import {
  formatCrmErrorMessage,
  normalizePayload,
} from 'dashboard/stores/crm/shared';

const props = defineProps({
  modelValue: { type: Boolean, default: false },
  contact: { type: Object, default: null },
  currentChat: { type: Object, default: null },
  appointment: { type: Object, default: null },
  timezone: { type: String, default: '' },
});
const emit = defineEmits(['update:modelValue', 'created']);
const { locale, t } = useI18n();
const referencesStore = useCrmReferencesStore();
const agents = useMapGetter('agents/getAgents');
const currentUser = useMapGetter('getCurrentUser');
const currentAccountId = useMapGetter('getCurrentAccountId');
const getAccount = useMapGetter('accounts/getAccount');
const isFeatureEnabledOnAccount = useMapGetter(
  'accounts/isFeatureEnabledonAccount'
);
const saving = ref(false);
const loading = ref(false);
const contactsLoading = ref(false);
const appointmentsLoading = ref(false);
const contactsLoaded = ref(false);
const appointmentsLoaded = ref(false);
const dealOptions = ref([]);
const contactOptions = ref([]);
const appointmentOptions = ref([]);
let contactSearchController = null;
let contactSearchRequestId = 0;
let appointmentSearchController = null;
let appointmentSearchRequestId = 0;
let entityHydrationGeneration = 0;

const effectiveTimezone = computed(() => {
  if (props.timezone) return resolveEntityTimezone(props.timezone);
  const account =
    typeof getAccount.value === 'function'
      ? getAccount.value(Number(currentAccountId.value))
      : null;
  return resolveEntityTimezone(account?.settings?.reporting_timezone);
});
const form = reactive({
  activityType: 'task',
  allDay: false,
  appointmentId: '',
  assigneeId: '',
  contactId: '',
  contextKind: 'personal',
  customAttributes: {},
  dealId: '',
  description: '',
  dueAt: '',
  originatingCommunicationThreadId: '',
  originatingConversationDisplayId: '',
  originatingConversationId: '',
  priority: 'medium',
  startAt: '',
  statusId: '',
  title: '',
});
const open = computed({
  get: () => props.modelValue,
  set: value => emit('update:modelValue', value),
});
const isThread = computed(() =>
  props.currentChat ? isCommunicationThread(props.currentChat) : false
);
const conversationDisplayId = computed(() => {
  const chat = props.currentChat;
  if (!chat || chat?.is_draft) return null;
  const replyConversationId =
    Number(
      chat?.active_reply_channel?.conversation_id ||
        chat?.active_reply_channel_conversation_id ||
        chat?.conversation_ids?.[0]
    ) || null;
  if (replyConversationId) return replyConversationId;
  if (isThread.value) return null;
  return Number(chat?.display_id || chat?.displayId || chat?.id) || null;
});
const communicationThreadId = computed(() => {
  const chat = props.currentChat;
  if (!chat || chat?.is_draft || !isThread.value) return null;
  return Number(chat?.display_id || chat?.displayId || chat?.id) || null;
});
const canLoadDeals = computed(() => {
  if (
    typeof isFeatureEnabledOnAccount.value === 'function' &&
    Number(currentAccountId.value) > 0
  ) {
    return Boolean(
      isFeatureEnabledOnAccount.value(currentAccountId.value, 'crm_deals')
    );
  }
  return true;
});
const assigneeOptions = computed(() =>
  (agents.value || []).map(agent => ({
    label: agent.name || agent.email,
    value: agent.id,
  }))
);
const taskPriorityOptions = computed(() =>
  ['low', 'medium', 'high', 'urgent'].map(value => ({
    label: t(`CRM.TASKS.PRIORITY.${value}`),
    value,
  }))
);
const taskStatusOptions = computed(() =>
  referencesStore.taskStatuses
    .filter(status => status.active !== false)
    .map(status => ({
      label: taskStatusLabel(status, t),
      value: status.id,
    }))
);
const activityTypeOptions = computed(() => {
  const types = referencesStore.taskTypes.filter(type => type.active !== false);
  if (!types.length) {
    const color = normalizeCrmTaskTypeColor(null, 'task');
    return [
      {
        accentColor: color,
        icon: 'i-lucide-list-todo',
        iconColor: color,
        label: t('CRM.TASKS.ACTIVITY_TYPE.task'),
        value: 'task',
      },
    ];
  }
  return types.map(type => {
    const color = normalizeCrmTaskTypeColor(type.color, type.code);
    return {
      accentColor: color,
      icon: type.icon || 'i-lucide-list-todo',
      iconColor: color,
      label: taskTypeLabel(type, t),
      value: type.code,
    };
  });
});
const applicableTaskFieldDefinitions = computed(() =>
  referencesStore.taskFieldDefinitions.filter(definition => {
    const contexts = definition.rules?.contexts || [];
    const kind = form.dealId ? 'deal_task' : 'standalone_task';
    return !contexts.length || contexts.includes(kind);
  })
);
const updateFormActivityType = value => {
  form.activityType = value;
};
const updateAllDay = enabled => {
  form.allDay = enabled;
  if (enabled) {
    form.dueAt = format(
      form.dueAt ? new Date(form.dueAt) : new Date(),
      'yyyy-MM-dd'
    );
    form.startAt = '';
  } else {
    form.dueAt = '';
  }
};
const loadDealOptions = async () => {
  if (!canLoadDeals.value) return [];
  try {
    const dealsResponse = await CrmDealsAPI.get({
      archived: false,
      page: 1,
      per_page: 100,
    });
    return normalizePayload(dealsResponse.data).map(deal => ({
      label: deal.title,
      value: deal.id,
    }));
  } catch (error) {
    if (error?.response?.status === 403) return [];
    throw error;
  }
};
const cancelEntitySearches = () => {
  entityHydrationGeneration += 1;
  contactSearchRequestId += 1;
  contactSearchController?.abort();
  contactSearchController = null;
  contactsLoading.value = false;
  appointmentSearchRequestId += 1;
  appointmentSearchController?.abort();
  appointmentSearchController = null;
  appointmentsLoading.value = false;
};

const currentSelectedContactOption = () => {
  const numericContactId = Number(form.contactId);
  if (!numericContactId) return null;
  if (props.contact?.id && numericContactId === Number(props.contact.id)) {
    return formatContactOption(props.contact);
  }
  const existing = contactOptions.value.find(
    option => Number(option.value) === numericContactId
  );
  if (existing) return existing;
  const appointmentContactId = Number(
    props.appointment?.contactId || props.appointment?.contact_id || 0
  );
  if (appointmentContactId && numericContactId === appointmentContactId) {
    const fromAppointment = formatAppointmentContactOption(props.appointment);
    if (fromAppointment) return fromAppointment;
  }
  return formatFallbackEntityOption(
    numericContactId,
    t('CRM.TASKS.FORM.CONTACT')
  );
};

const currentSelectedAppointmentOption = () => {
  const numericAppointmentId = Number(form.appointmentId);
  if (!numericAppointmentId) return null;
  if (
    props.appointment?.id &&
    numericAppointmentId === Number(props.appointment.id)
  ) {
    return formatAppointmentOption(
      props.appointment,
      locale?.value,
      effectiveTimezone.value
    );
  }
  return (
    appointmentOptions.value.find(
      option => Number(option.value) === numericAppointmentId
    ) ||
    formatFallbackEntityOption(
      numericAppointmentId,
      t('CRM.TASKS.FORM.APPOINTMENT')
    )
  );
};

const hydrateSelectedEntityOptions = async () => {
  const generation = entityHydrationGeneration;
  const numericContactId = Number(form.contactId);
  const hasMatchingPropContact = Boolean(
    props.contact?.id &&
      Number(props.contact.id) === numericContactId &&
      (props.contact.name ||
        props.contact.phoneNumber ||
        props.contact.phone_number ||
        props.contact.email)
  );
  const appointmentContactId = Number(
    props.appointment?.contactId || props.appointment?.contact_id || 0
  );
  const hasNamedContact =
    hasMatchingPropContact ||
    (appointmentContactId === numericContactId &&
      hasNamedAppointmentContact(props.appointment));
  if (numericContactId && !hasNamedContact) {
    const hydratedContact = await fetchContactOptionById(numericContactId);
    if (
      props.modelValue &&
      generation === entityHydrationGeneration &&
      Number(form.contactId) === numericContactId
    ) {
      contactOptions.value = mergeSelectedEntityOption(
        contactOptions.value,
        hydratedContact ||
          formatFallbackEntityOption(
            numericContactId,
            t('CRM.TASKS.FORM.CONTACT')
          ),
        { replace: Boolean(hydratedContact) }
      );
    }
  }
  const numericAppointmentId = Number(form.appointmentId);
  if (
    numericAppointmentId &&
    Number(props.appointment?.id) !== numericAppointmentId
  ) {
    const hydratedAppointment = await fetchAppointmentOptionById(
      numericAppointmentId,
      {
        locale: locale?.value,
        timezone: effectiveTimezone.value,
      }
    );
    if (
      props.modelValue &&
      generation === entityHydrationGeneration &&
      Number(form.appointmentId) === numericAppointmentId
    ) {
      appointmentOptions.value = mergeSelectedEntityOption(
        appointmentOptions.value,
        hydratedAppointment ||
          formatFallbackEntityOption(
            numericAppointmentId,
            t('CRM.TASKS.FORM.APPOINTMENT')
          ),
        { replace: Boolean(hydratedAppointment) }
      );
    }
  }
};

const loadContactOptions = async (query = '') => {
  contactSearchController?.abort();
  const controller = new AbortController();
  contactSearchController = controller;
  contactSearchRequestId += 1;
  const requestId = contactSearchRequestId;
  contactsLoading.value = true;
  try {
    const loaded = await fetchContactOptions(query, {
      signal: controller.signal,
    });
    if (requestId !== contactSearchRequestId || controller.signal.aborted) {
      return;
    }
    contactsLoaded.value = true;
    contactOptions.value = mergeSelectedEntityOption(
      loaded,
      currentSelectedContactOption()
    );
  } catch (error) {
    if (isRequestCanceled(error)) return;
  } finally {
    if (requestId === contactSearchRequestId) {
      contactsLoading.value = false;
    }
  }
};

const ensureContactOptionsLoaded = () => {
  if (!contactsLoaded.value && !contactsLoading.value) {
    loadContactOptions('');
  }
};

const loadAppointmentOptions = async (query = '') => {
  appointmentSearchController?.abort();
  const controller = new AbortController();
  appointmentSearchController = controller;
  appointmentSearchRequestId += 1;
  const requestId = appointmentSearchRequestId;
  appointmentsLoading.value = true;
  try {
    const loaded = await fetchAppointmentOptions({
      locale: locale?.value,
      timezone: effectiveTimezone.value,
      query,
      signal: controller.signal,
    });
    if (requestId !== appointmentSearchRequestId || controller.signal.aborted) {
      return;
    }
    appointmentsLoaded.value = true;
    appointmentOptions.value = mergeSelectedEntityOption(
      loaded,
      currentSelectedAppointmentOption()
    );
  } catch (error) {
    if (isRequestCanceled(error)) return;
  } finally {
    if (requestId === appointmentSearchRequestId) {
      appointmentsLoading.value = false;
    }
  }
};

const ensureAppointmentOptionsLoaded = () => {
  if (!appointmentsLoaded.value && !appointmentsLoading.value) {
    loadAppointmentOptions('');
  }
};

const handleSecondaryOpen = () => {
  ensureContactOptionsLoaded();
  ensureAppointmentOptionsLoaded();
};

onBeforeUnmount(cancelEntitySearches);
const buildPrefillTitle = () => {
  const appointmentClient =
    props.appointment?.clientName ||
    props.appointment?.client_name ||
    props.contact?.name;
  if (props.appointment?.id && appointmentClient) {
    return t('CRM.TASKS.PREFILL.APPOINTMENT', { name: appointmentClient });
  }
  if (props.contact?.name) {
    return t('CRM.TASKS.PREFILL.CONVERSATION_WITH_CONTACT', {
      contactName: props.contact.name,
    });
  }
  return '';
};
const resetForm = () => {
  const defaultStatus = referencesStore.taskStatuses.find(
    status => status.default && status.active !== false
  );
  const defaultType =
    referencesStore.taskTypes.find(type => type.default && type.active) ||
    referencesStore.taskTypes.find(type => type.active);
  const dealId = canLoadDeals.value
    ? props.currentChat?.crm_deal_id ||
      props.currentChat?.deal_id ||
      props.appointment?.crmDealId ||
      props.appointment?.crm_deal_id ||
      ''
    : '';
  const rawContactId =
    props.contact?.id ||
    props.appointment?.contactId ||
    props.appointment?.contact_id ||
    '';
  const contactId = rawContactId ? Number(rawContactId) : '';
  const appointmentId = props.appointment?.id
    ? Number(props.appointment.id)
    : '';
  Object.assign(form, {
    activityType: defaultType?.code || 'task',
    allDay: false,
    appointmentId,
    assigneeId: currentUser.value?.id || '',
    contactId,
    contextKind: dealId ? 'sales' : 'personal',
    customAttributes: buildDefaultCustomAttributes(
      referencesStore.taskFieldDefinitions.filter(definition => {
        const contexts = definition.rules?.contexts || [];
        return (
          !contexts.length ||
          contexts.includes(dealId ? 'deal_task' : 'standalone_task')
        );
      })
    ),
    dealId,
    description: '',
    dueAt: '',
    originatingCommunicationThreadId: communicationThreadId.value || '',
    originatingConversationDisplayId: conversationDisplayId.value || '',
    originatingConversationId: conversationDisplayId.value || '',
    priority: 'medium',
    startAt: '',
    statusId: defaultStatus?.id || '',
    title: buildPrefillTitle(),
  });
  if (props.contact?.id) {
    contactOptions.value = mergeSelectedEntityOption(
      contactOptions.value,
      formatContactOption(props.contact)
    );
  } else if (contactId) {
    const appointmentContactOption = formatAppointmentContactOption(
      props.appointment
    );
    contactOptions.value = mergeSelectedEntityOption(
      contactOptions.value,
      appointmentContactOption ||
        formatFallbackEntityOption(contactId, t('CRM.TASKS.FORM.CONTACT'))
    );
  }
  if (props.appointment?.id) {
    appointmentOptions.value = mergeSelectedEntityOption(
      appointmentOptions.value,
      formatAppointmentOption(
        props.appointment,
        locale?.value,
        effectiveTimezone.value
      )
    );
  }
};
watch(
  () => form.dealId,
  dealId => {
    form.contextKind = dealId ? 'sales' : 'personal';
  }
);
watch(
  () => props.modelValue,
  async visible => {
    if (!visible) {
      cancelEntitySearches();
      return;
    }
    cancelEntitySearches();
    contactsLoaded.value = false;
    appointmentsLoaded.value = false;
    contactOptions.value = [];
    appointmentOptions.value = [];
    resetForm();
    hydrateSelectedEntityOptions();
    loading.value = true;
    try {
      const [, , , loadedDeals] = await Promise.all([
        referencesStore.loadTaskStatuses(),
        referencesStore.loadTaskTypes(),
        referencesStore.loadFieldDefinitions('task'),
        loadDealOptions(),
      ]);
      if (!props.modelValue) return;
      dealOptions.value = loadedDeals;
      resetForm();
    } catch (error) {
      useAlert(formatCrmErrorMessage(error, t));
    } finally {
      loading.value = false;
    }
  },
  { immediate: true }
);
const save = async () => {
  if (saving.value || loading.value || !form.title.trim()) return;
  saving.value = true;
  try {
    const type = referencesStore.taskTypes.find(
      item => item.code === form.activityType
    );
    const derivedContextKind = form.dealId ? 'sales' : 'personal';
    const response = await CrmTasksAPI.create({
      title: form.title.trim(),
      description: form.description || undefined,
      activity_type: form.activityType,
      task_type_id: type?.id || undefined,
      context_kind: derivedContextKind,
      custom_attributes: form.customAttributes,
      deal_id: form.dealId ? Number(form.dealId) : undefined,
      contact_id: form.contactId ? Number(form.contactId) : undefined,
      appointment_id: form.appointmentId
        ? Number(form.appointmentId)
        : undefined,
      originating_conversation_display_id: form.originatingConversationDisplayId
        ? Number(form.originatingConversationDisplayId)
        : undefined,
      originating_conversation_id: form.originatingConversationId
        ? Number(form.originatingConversationId)
        : undefined,
      originating_communication_thread_id: form.originatingCommunicationThreadId
        ? Number(form.originatingCommunicationThreadId)
        : undefined,
      assignee_id: form.assigneeId ? Number(form.assigneeId) : undefined,
      priority: form.priority,
      status_id: form.statusId ? Number(form.statusId) : undefined,
      all_day: form.allDay,
      due_on: form.allDay ? form.dueAt || undefined : undefined,
      start_at: form.allDay ? undefined : form.startAt || undefined,
      due_at: form.allDay ? undefined : form.dueAt || undefined,
    });
    emit('created', response?.data);
    open.value = false;
    useAlert(t('CRM.TASKS.SUCCESS_CREATED'));
  } catch (error) {
    useAlert(formatCrmErrorMessage(error, t));
  } finally {
    saving.value = false;
  }
};
</script>

<template>
  <SchedulingDrawer
    v-model="open"
    close-on-backdrop
    placement="center"
    width="xl"
    panel-class="sm:h-auto sm:max-h-full sm:max-w-3xl"
    content-class="p-0"
    :title="t('CRM.TASKS.CREATE_TITLE')"
    :description="t('CRM.TASKS.DRAWER_DESCRIPTION')"
  >
    <CrmTaskFormFields
      :form="form"
      :activity-type-options="activityTypeOptions"
      :assignee-options="assigneeOptions"
      :task-priority-options="taskPriorityOptions"
      :task-status-options="taskStatusOptions"
      :deal-options="dealOptions"
      :contact-options="contactOptions"
      :appointment-options="appointmentOptions"
      :contacts-loading="contactsLoading"
      :appointments-loading="appointmentsLoading"
      :applicable-task-field-definitions="applicableTaskFieldDefinitions"
      :update-form-activity-type="updateFormActivityType"
      :update-all-day="updateAllDay"
      @open-secondary="handleSecondaryOpen"
      @open-contacts="ensureContactOptionsLoaded"
      @search-contacts="loadContactOptions"
      @open-appointments="ensureAppointmentOptionsLoaded"
      @search-appointments="loadAppointmentOptions"
      @update:field="(field, value) => (form[field] = value)"
    />
    <template #footer>
      <Button
        type="button"
        size="sm"
        class="ml-auto"
        :label="t('CRM.GENERAL.CREATE')"
        :is-loading="saving || loading"
        :disabled="saving || loading || !form.title.trim()"
        @click="save"
      />
    </template>
  </SchedulingDrawer>
</template>

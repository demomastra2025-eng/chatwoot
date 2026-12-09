<script setup>
import {
  computed,
  inject,
  nextTick,
  onBeforeUnmount,
  onMounted,
  reactive,
  ref,
  unref,
  watch,
} from 'vue';
import { useI18n } from 'vue-i18n';
import { useRoute, useRouter } from 'vue-router';

import SchedulingAppointmentsAPI from 'dashboard/api/scheduling/appointments';
import SchedulingAvailabilityAPI from 'dashboard/api/scheduling/availability';
import SchedulingProviderCommandsAPI from 'dashboard/api/scheduling/providerCommands';
import AppointmentDealSelector from 'dashboard/components-next/CRM/AppointmentDealSelector.vue';
import SidebarActionsHeader from 'dashboard/components-next/SidebarActionsHeader.vue';
import Button from 'dashboard/components-next/button/Button.vue';
import Input from 'dashboard/components-next/input/Input.vue';
import Spinner from 'dashboard/components-next/spinner/Spinner.vue';
import SchedulingAppointmentTimeFields from 'dashboard/components-next/Scheduling/SchedulingAppointmentTimeFields.vue';
import SchedulingAvailabilityPicker from 'dashboard/components-next/Scheduling/SchedulingAvailabilityPicker.vue';
import SchedulingErrorState from 'dashboard/components-next/Scheduling/SchedulingErrorState.vue';
import SchedulingSelectField from 'dashboard/components-next/Scheduling/SchedulingSelectField.vue';
import {
  appointmentCrmLinkWarningMessage,
  appointmentSaveAlertMessage,
} from './appointmentSaveMessage';
import { useAlert } from 'dashboard/composables';
import { useStore } from 'dashboard/composables/store';
import {
  resolveChatContact,
  resolveChatContactId,
} from 'dashboard/components-next/CRM/crmConversationDealContext';
import {
  compactPayload,
  formatSchedulingErrorMessage,
  normalizePayload,
  toIntegerNumeric,
  toNumeric,
} from 'dashboard/stores/scheduling/shared';
import {
  providerCommandIntentMatches,
  providerCommandRequiresPatientSelection,
  useSchedulingProviderCommandsStore,
} from 'dashboard/stores/scheduling/providerCommands';
import { useSchedulingReferencesStore } from 'dashboard/stores/scheduling/references';
import { isKazakhstanE164Phone } from 'dashboard/stores/scheduling/appointmentForm';
import { schedulingContactNameParts } from 'dashboard/stores/scheduling/contactName';
import {
  isValidPatientIin,
  normalizePatientIin,
} from 'dashboard/stores/scheduling/iin';
import {
  maskedPatientIin,
  patientAgeLabel,
  patientBirthDate,
  patientContactId,
  patientDisplayName,
  useConversationPatientContextStore,
} from 'dashboard/stores/scheduling/patientContext';
import {
  addMinutesToDateTimeInputValue,
  appointmentCancellationAlertMessage,
  buildMedelementProviderCommandParams,
  formatMedelementMissingFields,
  fromDateTimeInputValue,
  getServicePriceForResource,
  hasMedelementReceptionIdentity,
  isAppointmentProviderOwned,
  isMedelementCancellationLocalOnly,
  providerBookingNeedsReview,
  providerBookingStatusKey,
  providerBookingStatusMessage,
  providerCancellationPending,
  isMedelementResource,
  medelementAppointmentCardNote,
  medelementCabinetsForResource,
  medelementReceptionCode,
  resolveAppointmentMedelementCabinetCode,
  servicesAvailableForResource,
  toDateTimeInputValue,
} from 'dashboard/routes/dashboard/scheduling/helpers';
import {
  APPOINTMENT_STATUS_ICONS,
  APPOINTMENT_STATUS_ICON_CLASSES,
  APPOINTMENT_STATUS_VALUES,
  DEFAULT_WORKSPACE_TIMEZONE,
} from 'dashboard/routes/dashboard/scheduling/constants';

const props = defineProps({
  currentChat: {
    required: true,
    type: Object,
  },
  selectedPatient: { type: Object, default: null },
  patientContextEnabled: { type: Boolean, default: false },
  patientContextLoading: { type: Boolean, default: false },
  patientContextKey: { type: String, default: '' },
});
const emit = defineEmits(['close', 'patientBound']);
// Appointments are shown and edited on the clinic clock, the same timezone as
// the calendar grid, whatever the browser timezone is.
const SCHEDULING_TIMEZONE = DEFAULT_WORKSPACE_TIMEZONE;
const toClinicDateTime = value =>
  toDateTimeInputValue(value, SCHEDULING_TIMEZONE);
const fromClinicDateTime = value =>
  fromDateTimeInputValue(value, SCHEDULING_TIMEZONE);

const NEW_APPOINTMENT_KEY = 'new-appointment';
const AVAILABILITY_LOOKAHEAD_DAYS = 31;
const NEAREST_AVAILABILITY_TIMEOUT_MS = 8000;

const { t, locale } = useI18n();
const store = useStore();
const route = useRoute();
const router = useRouter?.();
const crmSourceDeal = inject('crmSourceDealId', null);
const sourceDealId = computed(() => unref(crmSourceDeal));
const schedulingReferencesStore = useSchedulingReferencesStore();
const providerCommandsStore = useSchedulingProviderCommandsStore();
const patientContextStore = useConversationPatientContextStore();

const appointments = ref([]);
const appointmentForms = reactive({});
const availabilityByForm = reactive({});
const availabilityRequests = new Map();
let availabilityRequestId = 0;
const openAppointmentKeys = ref([]);
const expandedClientForms = reactive({});
const anotherPatientForms = reactive({});
let preserveCreatingOnPatientSwitch = false;
const pickerKeyForForm = form => form?.pickerKey || NEW_APPOINTMENT_KEY;
const editingAppointmentKeys = ref([]);
const scrollContainer = ref(null);
const isCreating = ref(false);
const isSavingCreate = ref(false);
const savingAppointmentKey = ref('');
const cancellingAppointmentKey = ref('');
const checkingAppointmentKey = ref('');
const resolvingCancellationKey = ref('');
const cancellationReviews = reactive({});
const patientActions = reactive({});
const patientActionLookupIds = reactive({});
const patientActionBusyKey = ref('');
const patientActionRequestId = ref(0);
let providerReviewGeneration = 0;
let loadRequestId = 0;
let sidebarDisposed = false;
let appointmentSaveRequestId = 0;
let createSaveRequestId = 0;
let appointmentCancellationRequestId = 0;
let referencesReadyPromise;
const createForm = reactive({
  clientBirthDate: '',
  clientGender: '',
  clientIdentifier: '',
  clientIdentifierInferred: false,
  clientFirstName: '',
  clientLastName: '',
  clientMiddleName: '',
  clientName: '',
  clientNameStructured: true,
  clientPhone: '',
  patientContactId: null,
  patientContextContactId: null,
  endsAt: '',
  durationMin: 30,
  durationEdited: false,
  dealSelection: {},
  medelementCabinetCode: '',
  resourceId: '',
  serviceAmount: '',
  serviceId: '',
  serviceNameSnapshot: '',
  startsAt: '',
  availabilityDate: '',
  selectedWindowStartsAt: '',
  rejectedStartsAt: [],
  status: 'scheduled',
});
const ui = reactive({
  isLoading: false,
  error: null,
});

const appointmentStatusLabels = computed(() => ({
  cancelled: t('SCHEDULING.APPOINTMENT_STATUS.cancelled'),
  completed: t('SCHEDULING.DIALOGS.APPOINTMENT_STATUS_SHORT.completed'),
  confirmed: t('SCHEDULING.DIALOGS.APPOINTMENT_STATUS_SHORT.confirmed'),
  no_show: t('SCHEDULING.APPOINTMENT_STATUS.no_show'),
  scheduled: t('SCHEDULING.DIALOGS.APPOINTMENT_STATUS_SHORT.scheduled'),
}));

const statusOptions = computed(() =>
  APPOINTMENT_STATUS_VALUES.map(status => ({
    icon: APPOINTMENT_STATUS_ICONS[status],
    iconClass: APPOINTMENT_STATUS_ICON_CLASSES[status],
    label: appointmentStatusLabels.value[status] || status,
    labelClass: APPOINTMENT_STATUS_ICON_CLASSES[status],
    value: status,
  }))
);

const activeResources = computed(() =>
  (
    schedulingReferencesStore.activeResources ||
    schedulingReferencesStore.resources ||
    []
  ).filter(resource => resource.active !== false)
);
const activeServices = computed(() =>
  (
    schedulingReferencesStore.activeServices ||
    schedulingReferencesStore.services ||
    []
  ).filter(service => service.active !== false)
);
const resourceOptions = computed(() =>
  activeResources.value.map(resource => ({
    label: resource.specialty
      ? `${resource.name} · ${resource.specialty}`
      : resource.name,
    value: resource.id,
  }))
);
const serviceOptions = computed(() =>
  activeServices.value.map(service => ({
    label: service.name,
    wrapLabel: true,
    value: service.id,
  }))
);
const hasServiceOptions = computed(() => serviceOptions.value.length > 0);
const serviceOptionsForForm = form => {
  const resource = activeResources.value.find(
    item => Number(item.id) === Number(form?.resourceId)
  );

  return servicesAvailableForResource(activeServices.value, resource).map(
    service => ({
      label: service.name,
      value: service.id,
      wrapLabel: true,
    })
  );
};
const hasServiceOptionsForForm = form => serviceOptionsForForm(form).length > 0;

const contact = computed(() => resolveChatContact(props.currentChat));
const contactId = computed(() => resolveChatContactId(props.currentChat));
const patientContextEntry = computed(() =>
  props.patientContextEnabled && props.patientContextKey
    ? patientContextStore.contexts?.[props.patientContextKey] || null
    : null
);
// The chat owner remains the recipient. Only clinical context changes here.
const patient = computed(() => {
  if (!props.patientContextEnabled) return contact.value;
  if (
    props.patientContextKey &&
    (patientContextEntry.value?.patients?.length || 0) > 0
  ) {
    return (
      patientContextStore.selectedPatient(props.patientContextKey) ||
      props.selectedPatient
    );
  }
  return props.selectedPatient;
});
const selectedPatientContextId = computed(() =>
  patientContactId(
    props.patientContextEnabled ? patient.value?.id : contactId.value
  )
);
const selectedPatientCardId = computed(() =>
  props.patientContextEnabled && patient.value?.selectable_patient
    ? patientContactId(patient.value?.patient_contact_id)
    : null
);
const patientContextReady = computed(
  () =>
    !props.patientContextEnabled ||
    (!props.patientContextLoading && Boolean(selectedPatientContextId.value))
);
const headerButtons = computed(() =>
  isCreating.value || !patientContextReady.value
    ? []
    : [
        {
          icon: 'i-lucide-plus',
          key: 'new_appointment',
          tooltip: t('SCHEDULING.DIALOGS.NEW_APPOINTMENT'),
        },
      ]
);
const currentDraftKey = computed(() =>
  props.patientContextEnabled &&
  props.patientContextKey &&
  selectedPatientContextId.value
    ? `${props.patientContextKey}:${selectedPatientContextId.value}`
    : ''
);
let activeDraftKey = currentDraftKey.value;
const accountId = computed(() => String(route.params?.accountId || ''));

const createConversationDisplayId = computed(() => {
  const ids = [
    props.currentChat?.active_reply_channel?.conversation_id,
    props.currentChat?.active_reply_channel_conversation_id,
    ...(props.currentChat?.conversation_ids || []),
    ...(props.currentChat?.conversationIds || []),
    props.currentChat?.is_communication_thread ? null : props.currentChat?.id,
  ];

  return (
    ids.map(id => Number(id)).find(id => Number.isFinite(id) && id > 0) || null
  );
});

const contactName = computed(
  () =>
    patient.value?.name ||
    patient.value?.fullName ||
    patient.value?.full_name ||
    ''
);
const contactPhone = computed(
  () =>
    patient.value?.phone_number ||
    patient.value?.phoneNumber ||
    patient.value?.phone ||
    (props.patientContextEnabled
      ? contact.value?.phone_number ||
        contact.value?.phoneNumber ||
        contact.value?.phone
      : '') ||
    ''
);

const contactIin = computed(() => {
  const attributes =
    patient.value?.custom_attributes || patient.value?.customAttributes || {};
  const value = [
    attributes.medelement_iin,
    attributes.medelementIin,
    attributes.iin,
    patient.value?.identifier,
  ].find(isValidPatientIin);
  return value ? normalizePatientIin(value) : '';
});

const patientGender = source => {
  const attributes =
    source?.custom_attributes || source?.customAttributes || {};
  return (
    source?.gender ||
    attributes.medelement_gender ||
    attributes.medelementGender ||
    attributes.gender ||
    ''
  );
};

const fullPatientName = form =>
  [form?.clientFirstName, form?.clientLastName, form?.clientMiddleName]
    .map(value => String(value || '').trim())
    .filter(Boolean)
    .join(' ');

const updatePatientIin = (form, value) => {
  expandedClientForms[pickerKeyForForm(form)] = true;
  form.clientIdentifier = value;
  form.clientIdentifierInferred = false;
};

const updatePatientPhone = (form, value) => {
  expandedClientForms[pickerKeyForForm(form)] = true;
  form.clientPhone = value;
};

const updatePatientNamePart = (form, field, value) => {
  expandedClientForms[pickerKeyForForm(form)] = true;
  if (form[field] !== value && form.clientIdentifierInferred) {
    form.clientIdentifier = '';
    form.clientIdentifierInferred = false;
  }
  form[field] = value;
  form.clientName = fullPatientName(form);
  form.clientNameStructured = true;
};

const patientNameParts = source => {
  if (
    source?.clientFirstName ||
    source?.clientLastName ||
    source?.clientMiddleName
  ) {
    const normalized = schedulingContactNameParts({
      firstName: source.clientFirstName,
      lastName: source.clientLastName,
      middleName: source.clientMiddleName,
      fullName: source.clientName,
    });
    return {
      clientFirstName: normalized.firstName,
      clientLastName: normalized.lastName,
      clientMiddleName: normalized.middleName,
      clientNameStructured: true,
    };
  }

  return {
    clientFirstName: String(source?.clientName || '').trim(),
    clientLastName: '',
    clientMiddleName: '',
    clientNameStructured: false,
  };
};

const buildDefaultAppointmentTimes = () => {
  const startsAt = new Date();
  startsAt.setMinutes(Math.ceil(startsAt.getMinutes() / 5) * 5, 0, 0);

  const endsAt = new Date(startsAt);
  const primaryResource = activeResources.value[0];
  endsAt.setMinutes(
    endsAt.getMinutes() +
      Math.max(Number(primaryResource?.slotDurationMin) || 30, 5)
  );

  return {
    endsAt: toClinicDateTime(endsAt),
    startsAt: toClinicDateTime(startsAt),
  };
};

const resetCreateForm = () => {
  const primaryResource = activeResources.value[0];
  const primaryResourceCabinets =
    medelementCabinetsForResource(primaryResource);
  const defaults = buildDefaultAppointmentTimes();
  const durationMin = Number(primaryResource?.slotDurationMin) || 30;
  const contactNameParts = schedulingContactNameParts({
    firstName: patient.value?.first_name || patient.value?.firstName,
    fullName: contactName.value,
    lastName: patient.value?.last_name || patient.value?.lastName,
    middleName: patient.value?.middle_name || patient.value?.middleName,
  });

  delete expandedClientForms[NEW_APPOINTMENT_KEY];
  delete anotherPatientForms[NEW_APPOINTMENT_KEY];
  Object.assign(createForm, {
    clientBirthDate: patientBirthDate(patient.value),
    clientGender: patientGender(patient.value),
    clientIdentifier: contactIin.value,
    clientIdentifierInferred: Boolean(contactIin.value),
    clientFirstName: contactNameParts.firstName,
    clientLastName: contactNameParts.lastName,
    clientMiddleName: contactNameParts.middleName,
    clientName: contactName.value,
    clientNameStructured: true,
    clientPhone: contactPhone.value,
    patientContactId: selectedPatientCardId.value,
    patientContextContactId: selectedPatientContextId.value,
    endsAt: addMinutesToDateTimeInputValue(
      defaults.startsAt,
      durationMin,
      SCHEDULING_TIMEZONE
    ),
    durationMin,
    durationEdited: false,
    dealSelection: {},
    medelementCabinetCode:
      primaryResourceCabinets.length === 1
        ? primaryResourceCabinets[0].code
        : '',
    resourceId: primaryResource?.id || '',
    serviceAmount: '',
    serviceId: '',
    serviceNameSnapshot: '',
    startsAt: defaults.startsAt,
    availabilityDate: defaults.startsAt.slice(0, 10),
    selectedWindowStartsAt: '',
    rejectedStartsAt: [],
    status: 'scheduled',
  });
};

const selectedCreateService = computed(() =>
  activeServices.value.find(
    service => Number(service.id) === Number(createForm.serviceId)
  )
);

const selectedCreateResource = computed(() =>
  activeResources.value.find(
    resource => Number(resource.id) === Number(createForm.resourceId)
  )
);
const selectedCreateMedelementCabinets = computed(() =>
  medelementCabinetsForResource(selectedCreateResource.value)
);
const medelementCabinetOptions = computed(() =>
  selectedCreateMedelementCabinets.value.map(cabinet => ({
    label:
      [cabinet.name, cabinet.number].filter(Boolean).join(' · ') ||
      cabinet.code,
    value: cabinet.code,
  }))
);

const conversationDisplayIds = computed(() => {
  const ids = [
    props.currentChat?.id,
    ...(props.currentChat?.conversation_ids || []),
    ...(props.currentChat?.conversationIds || []),
  ];

  return [
    ...new Set(
      ids.map(id => Number(id)).filter(id => Number.isFinite(id) && id > 0)
    ),
  ].sort((a, b) => a - b);
});

const sidebarLookupConversationIds = computed(() =>
  props.patientContextEnabled ? '' : conversationDisplayIds.value.join(',')
);

const lookupParams = computed(() => {
  if (props.patientContextEnabled) {
    return patientContextReady.value
      ? [{ patient_contact_ids: selectedPatientContextId.value }]
      : [];
  }
  const params = [];

  if (contactId.value) {
    params.push({ contact_ids: contactId.value });
  }

  if (conversationDisplayIds.value.length) {
    params.push({
      conversation_display_ids: conversationDisplayIds.value.join(','),
    });
  }

  return params;
});

const PATIENT_ACTION_STATUSES = new Set([
  'awaiting_patient_creation',
  'awaiting_patient_selection',
  'awaiting_phone_refresh',
]);
const hasPatientAction = command =>
  PATIENT_ACTION_STATUSES.has(command?.status) ||
  providerCommandRequiresPatientSelection(command);

const appointmentKey = appointment => `appointment-${appointment.id}`;
const invalidatePatientAction = key => {
  patientActionLookupIds[key] = (patientActionLookupIds[key] || 0) + 1;
  delete patientActions[key];
  if (patientActionBusyKey.value === key) {
    patientActionRequestId.value += 1;
    patientActionBusyKey.value = '';
    providerCommandsStore.ui.operationId += 1;
    providerCommandsStore.ui.isExecuting = false;
    providerCommandsStore.ui.error = null;
  }
};
const APPOINTMENT_PROVIDER_FORM_INTENT_FIELDS = [
  'clientBirthDate',
  'clientGender',
  'clientFirstName',
  'clientIdentifier',
  'clientLastName',
  'clientMiddleName',
  'clientPhone',
  'patientContactId',
  'endsAt',
  'medelementCabinetCode',
  'resourceId',
  'serviceId',
  'startsAt',
  'status',
];
const providerFormIntentFingerprint = form =>
  JSON.stringify(
    APPOINTMENT_PROVIDER_FORM_INTENT_FIELDS.map(field =>
      String(form?.[field] ?? '').trim()
    )
  );
const appointmentProviderFormIntent = appointment => {
  const nameParts = patientNameParts(appointment);
  return {
    clientBirthDate: appointment?.clientBirthDate || '',
    clientGender: appointment?.clientGender || '',
    clientFirstName: nameParts.clientFirstName,
    clientIdentifier: appointment?.clientIdentifier || '',
    clientLastName: nameParts.clientLastName,
    clientMiddleName: nameParts.clientMiddleName,
    clientPhone: appointment?.clientPhone || '',
    patientContactId: patientContactId(appointment?.patientContactId),
    endsAt: toClinicDateTime(appointment?.endsAt),
    medelementCabinetCode:
      appointment?.customAttributes?.medelementCabinetCode ||
      appointment?.customAttributes?.medelement_cabinet_code ||
      appointment?.custom_attributes?.medelement_cabinet_code ||
      '',
    resourceId: appointment?.resourceId || '',
    serviceId: appointment?.serviceId || '',
    startsAt: toClinicDateTime(appointment?.startsAt),
    status: appointment?.status || 'scheduled',
  };
};
const isAppointmentProviderFormUnchanged = appointment => {
  const form = appointmentForms[appointmentKey(appointment)];
  return (
    providerFormIntentFingerprint(form) ===
    providerFormIntentFingerprint(appointmentProviderFormIntent(appointment))
  );
};
const appointmentContextFingerprint = appointment =>
  JSON.stringify([
    appointment?.id,
    appointment?.resourceId,
    appointment?.serviceId,
    appointment?.startsAt,
    appointment?.endsAt,
    appointment?.status,
    appointment?.source,
    appointment?.contactId,
    appointment?.conversationId,
    appointment?.conversationDisplayId,
    appointment?.patientContactId,
    appointment?.clientIdentifier,
    appointment?.clientPhone,
    appointment?.clientName,
    appointment?.clientFirstName,
    appointment?.clientLastName,
    appointment?.clientMiddleName,
    appointment?.customAttributes?.medelementCabinetCode ||
      appointment?.customAttributes?.medelement_cabinet_code ||
      appointment?.custom_attributes?.medelement_cabinet_code ||
      appointment?.custom_attributes?.medelementCabinetCode ||
      '',
  ]);
const captureSidebarContext = () => ({
  accountId: accountId.value,
  chatId: String(props.currentChat?.id || ''),
  contactId: String(contactId.value || ''),
  conversationIds: sidebarLookupConversationIds.value,
  patientContextId: selectedPatientContextId.value,
  patientContextKey: props.patientContextKey,
  generation: providerReviewGeneration,
});
const isCurrentSidebarContext = context =>
  !sidebarDisposed &&
  context.generation === providerReviewGeneration &&
  context.accountId === accountId.value &&
  context.chatId === String(props.currentChat?.id || '') &&
  context.contactId === String(contactId.value || '') &&
  context.patientContextId === selectedPatientContextId.value &&
  context.patientContextKey === props.patientContextKey &&
  patientContextReady.value &&
  context.conversationIds === sidebarLookupConversationIds.value;
const captureProviderContext = appointment => ({
  ...captureSidebarContext(),
  appointmentId: Number(appointment?.id),
  appointmentFingerprint: appointmentContextFingerprint(appointment),
});
const isCurrentProviderContext = context => {
  if (!isCurrentSidebarContext(context)) return false;

  const currentAppointment = appointments.value.find(
    item => Number(item.id) === context.appointmentId
  );
  return (
    currentAppointment &&
    appointmentContextFingerprint(currentAppointment) ===
      context.appointmentFingerprint
  );
};
const appointmentResource = appointment =>
  activeResources.value.find(
    resource => Number(resource.id) === Number(appointment?.resourceId)
  ) ||
  (schedulingReferencesStore.resources || []).find(
    resource => Number(resource.id) === Number(appointment?.resourceId)
  );
const isMedelementAppointment = appointment =>
  isMedelementResource(appointmentResource(appointment)) ||
  isAppointmentProviderOwned(appointment) ||
  hasMedelementReceptionIdentity(appointment) ||
  Boolean(
    appointment?.customAttributes?.medelement_cabinet_code ||
      appointment?.customAttributes?.medelementCabinetCode ||
      appointment?.custom_attributes?.medelement_cabinet_code ||
      appointment?.custom_attributes?.medelementCabinetCode
  );
const isPatientActionPendingOnAppointment = appointment =>
  appointment?.status !== 'cancelled' &&
  !providerCancellationPending(appointment) &&
  (PATIENT_ACTION_STATUSES.has(
    appointment?.providerConfirmationStatus ||
      appointment?.customAttributes?.medelement_provider_sync_status ||
      appointment?.custom_attributes?.medelement_provider_sync_status
  ) ||
    (appointment?.providerConfirmationStatus ||
      appointment?.customAttributes?.medelement_provider_sync_status ||
      appointment?.custom_attributes?.medelement_provider_sync_status) ===
      'pending');
const patientActionTitle = entry => {
  const status = entry?.command?.status;
  if (providerCommandRequiresPatientSelection(entry?.command)) {
    return t('SCHEDULING.MEDELEMENT.PATIENT_SELECTION_TITLE');
  }
  if (status === 'awaiting_patient_creation') {
    return t('SCHEDULING.MEDELEMENT.PATIENT_CREATION_TITLE');
  }
  if (status === 'awaiting_phone_refresh') {
    return t('SCHEDULING.MEDELEMENT.PHONE_REFRESH_TITLE');
  }
  if (status === 'succeeded') return t('SCHEDULING.MEDELEMENT.SUCCESS');
  if (
    status === 'provider_status_unknown' ||
    status === 'v2_provider_status_unknown'
  ) {
    if (entry?.appointment?.status === 'cancelled') {
      return t('SCHEDULING.APPOINTMENT_STATUS.CANCELLATION_REVIEW');
    }
    return (
      providerBookingStatusMessage(entry?.appointment, t) ||
      t('SCHEDULING.APPOINTMENT_STATUS.PROVIDER_REVIEW')
    );
  }
  if (
    status === 'reconciliation_required' ||
    status === 'v2_reconciliation_required' ||
    ['queued', 'processing', 'awaiting_confirmation', 'pending'].includes(
      status
    )
  ) {
    return t('SCHEDULING.MEDELEMENT.RECONCILING');
  }
  if (status === 'cancelled') {
    return t('SCHEDULING.APPOINTMENT_STATUS.CANCELLATION_REVIEW');
  }
  if (['failed', 'declined'].includes(status)) {
    return t('SCHEDULING.MEDELEMENT.FAILED', {
      code: entry.command.lastErrorCode || status,
    });
  }

  return entry?.appointment
    ? providerBookingStatusMessage(entry.appointment, t) ||
        t('SCHEDULING.APPOINTMENT_STATUS.PROVIDER_REVIEW')
    : t('SCHEDULING.MEDELEMENT.RECONCILING');
};
const patientActionDescription = entry => {
  const { command, candidates = [] } = entry || {};
  const appointment = appointments.value.find(
    item => Number(item.id) === Number(entry?.context?.appointmentId)
  );
  if (
    entry?.intentMismatch ||
    (appointment && !isAppointmentProviderFormUnchanged(appointment))
  ) {
    return t('SCHEDULING.MEDELEMENT.STALE_COMMAND_DESCRIPTION');
  }
  if (providerCommandRequiresPatientSelection(command)) {
    if (command.patientAction?.requiresPatientCardConfirmation) {
      return t('SCHEDULING.PATIENT_CONTEXT.CONFIRM_PATIENT_CARD');
    }
    return t('SCHEDULING.MEDELEMENT.PATIENT_SELECTION_DESCRIPTION', {
      count: command.patientAction?.candidateCount || candidates.length || 0,
    });
  }
  if (command?.status === 'awaiting_patient_creation') {
    const missingFields = command.patientAction?.missingFields || [];
    return missingFields.length
      ? t('SCHEDULING.MEDELEMENT.PATIENT_CREATION_INCOMPLETE', {
          fields: formatMedelementMissingFields(missingFields, t),
        })
      : t('SCHEDULING.MEDELEMENT.PATIENT_CREATION_DESCRIPTION');
  }
  if (command?.status === 'awaiting_phone_refresh') {
    return t('SCHEDULING.MEDELEMENT.PHONE_REFRESH_UNSUPPORTED');
  }
  return entry?.error || '';
};
const patientActionButtonLabel = entry => {
  const status = entry?.command?.status;
  if (providerCommandRequiresPatientSelection(entry?.command)) {
    return t('SCHEDULING.MEDELEMENT.PATIENT_SELECT_ACTION');
  }
  if (status === 'awaiting_patient_creation') {
    return t('SCHEDULING.MEDELEMENT.PATIENT_CREATE_ACTION');
  }
  if (status === 'awaiting_phone_refresh') {
    return t('SCHEDULING.MEDELEMENT.PHONE_RETRY_ACTION');
  }
  return '';
};
const showCancelPatientAction = entry =>
  Boolean(
    entry?.command?.id &&
      entry.command.patientAction?.cancellable !== false &&
      (entry.intentMismatch || hasPatientAction(entry.command))
  );
const canCancelPatientAction = entry => {
  const appointment = appointments.value.find(
    item => Number(item.id) === Number(entry?.context?.appointmentId)
  );
  const key = appointment ? appointmentKey(appointment) : '';
  return Boolean(
    showCancelPatientAction(entry) &&
      !patientActionBusyKey.value &&
      !providerCommandsStore.ui.isExecuting &&
      appointment &&
      checkingAppointmentKey.value !== key &&
      savingAppointmentKey.value !== key &&
      cancellingAppointmentKey.value !== key
  );
};
const canContinuePatientAction = entry => {
  const appointment = appointments.value.find(
    item => Number(item.id) === Number(entry?.context?.appointmentId)
  );
  const key = appointment ? appointmentKey(appointment) : '';
  if (
    !entry ||
    patientActionBusyKey.value ||
    providerCommandsStore.ui.isExecuting ||
    entry.intentMismatch ||
    !appointment ||
    checkingAppointmentKey.value === key ||
    savingAppointmentKey.value === key ||
    cancellingAppointmentKey.value === key ||
    !isAppointmentProviderFormUnchanged(appointment)
  ) {
    return false;
  }

  if (providerCommandRequiresPatientSelection(entry.command)) {
    return Boolean(
      entry.selectedPatientToken &&
        entry.candidates.some(
          candidate => candidate.token === entry.selectedPatientToken
        )
    );
  }
  if (entry.command?.status === 'awaiting_patient_creation') {
    return entry.command.patientAction?.canConfirm === true;
  }
  return entry.command?.status === 'awaiting_phone_refresh';
};
const isProviderCancellationPending = appointment =>
  (isAppointmentProviderOwned(appointment) &&
    appointment?.providerConfirmationStatus === 'pending') ||
  providerCancellationPending(appointment);
const isAppointmentOpen = appointment =>
  openAppointmentKeys.value.includes(appointmentKey(appointment));
const isAppointmentEditing = appointment =>
  editingAppointmentKeys.value.includes(appointmentKey(appointment));

const statusIconClass = appointment =>
  providerBookingNeedsReview(appointment)
    ? 'text-n-ruby-11'
    : (APPOINTMENT_STATUS_ICON_CLASSES[appointment.status] ??
      APPOINTMENT_STATUS_ICON_CLASSES.scheduled);

const statusIcon = appointment =>
  providerBookingNeedsReview(appointment)
    ? 'i-lucide-circle-alert'
    : APPOINTMENT_STATUS_ICONS[appointment.status] ||
      APPOINTMENT_STATUS_ICONS.scheduled;

const parseTimestamp = value => Date.parse(value || '') || 0;

const sortAppointmentsForDialog = items => {
  return [...items].sort((left, right) => {
    const leftTime = parseTimestamp(left.startsAt);
    const rightTime = parseTimestamp(right.startsAt);
    return rightTime - leftTime;
  });
};

const mergeUniqueAppointments = (...collections) => {
  const byId = new Map();
  collections.flat().forEach(appointment => {
    if (appointment?.id) {
      byId.set(String(appointment.id), appointment);
    }
  });

  return sortAppointmentsForDialog([...byId.values()]);
};

const formFromAppointment = appointment => {
  const nameParts = patientNameParts(appointment);
  const appointmentDate = toClinicDateTime(appointment.startsAt).slice(0, 10);
  return {
    appointmentType: appointment.appointmentType || 'primary',
    clientBirthDate: appointment.clientBirthDate || '',
    clientGender: appointment.clientGender || '',
    clientIdentifier: appointment.clientIdentifier || '',
    clientIdentifierInferred: false,
    ...nameParts,
    clientName: appointment.clientName || '',
    clientPhone: appointment.clientPhone || '',
    patientContactId: patientContactId(appointment.patientContactId),
    patientContextContactId: patientContactId(
      appointment.patientContextContactId ||
        appointment.patientContactId ||
        appointment.contactId
    ),
    contactId: appointment.contactId || contactId.value || '',
    conversationDisplayId:
      appointment.conversationDisplayId ||
      createConversationDisplayId.value ||
      '',
    conversationId: appointment.conversationId || '',
    endsAt: toClinicDateTime(appointment.endsAt),
    durationMin:
      Number(appointment.durationMin) ||
      (Date.parse(appointment.endsAt) - Date.parse(appointment.startsAt)) /
        60000 ||
      30,
    durationEdited: true,
    medelementCabinetCode:
      appointment.customAttributes?.medelementCabinetCode ||
      appointment.customAttributes?.medelement_cabinet_code ||
      '',
    resourceId: appointment.resourceId || '',
    serviceAmount:
      appointment.serviceAmount === null ||
      typeof appointment.serviceAmount === 'undefined'
        ? ''
        : String(appointment.serviceAmount),
    serviceId: appointment.serviceId || '',
    serviceNameSnapshot: appointment.serviceNameSnapshot || '',
    startsAt: toClinicDateTime(appointment.startsAt),
    availabilityDate: appointmentDate,
    selectedWindowStartsAt: '',
    rejectedStartsAt: [],
    status: appointment.status || 'scheduled',
    pickerKey: appointmentKey(appointment),
  };
};

const rememberPatientDraft = () => {
  if (!activeDraftKey || (!isCreating.value && !appointments.value.length))
    return;
  patientContextStore.saveDraft(activeDraftKey, {
    createForm: isCreating.value ? createForm : null,
    appointmentForms: Object.fromEntries(
      appointments.value.map(appointment => [
        appointmentKey(appointment),
        {
          form: appointmentForms[appointmentKey(appointment)],
          fingerprint: appointmentContextFingerprint(appointment),
        },
      ])
    ),
  });
};

const selectedServiceForForm = form =>
  activeServices.value.find(
    service => Number(service.id) === Number(form?.serviceId)
  );

const selectedResourceForForm = form =>
  activeResources.value.find(
    resource => Number(resource.id) === Number(form?.resourceId)
  );

const availabilityForForm = form =>
  availabilityByForm[pickerKeyForForm(form)] || {
    state: '',
    windows: [],
  };

const resetSelectedWindow = form => {
  form.startsAt = '';
  form.endsAt = '';
  form.selectedWindowStartsAt = '';
};

const cancelFormWindows = key => {
  availabilityRequests.get(key)?.abort();
  availabilityRequests.delete(key);
};
const cancelAllFormWindows = () => {
  availabilityRequests.forEach(controller => controller.abort());
  availabilityRequests.clear();
};
const availabilityParams = form => ({
  resource_id: form?.resourceId,
  ...(form?.serviceId ? { service_id: form.serviceId } : {}),
  duration_min: Number(form?.durationMin),
  date: form?.availabilityDate,
  ...(form?.medelementCabinetCode
    ? { cabinet_code: form.medelementCabinetCode }
    : {}),
});
const usableFormWindows = (form, windows) =>
  (Array.isArray(windows) ? windows : [])
    .filter(window => {
      const startsAt = Date.parse(window.starts_at);
      const endsAt = Date.parse(window.ends_at);
      return (
        Number.isFinite(startsAt) &&
        Number.isFinite(endsAt) &&
        endsAt - startsAt >= Number(form.durationMin) * 60000 &&
        (!form.medelementCabinetCode ||
          String(window.cabinet_code) === String(form.medelementCabinetCode)) &&
        !form.rejectedStartsAt?.some(
          rejected => Date.parse(rejected) === startsAt
        )
      );
    })
    .sort(
      (first, second) =>
        Date.parse(first.starts_at) - Date.parse(second.starts_at)
    );
const dateAfter = (date, days) => {
  const value = new Date(`${date}T12:00:00Z`);
  value.setUTCDate(value.getUTCDate() + days);
  return value.toISOString().slice(0, 10);
};

async function findNearestFormWindows(form, params, request) {
  const { key, requestId, controller, isCurrent } = request;
  const firstDate = dateAfter(params.date, 1);
  const lastDate = dateAfter(params.date, AVAILABILITY_LOOKAHEAD_DAYS);
  const empty = {
    ...availabilityByForm[key],
    emptyDate: params.date,
    searchThrough: lastDate,
    nearestState: 'loading',
  };
  availabilityByForm[key] = empty;
  const { date, ...matchingParams } = params;
  try {
    // This one range read uses saved confirmed provider days. It never walks
    // dates with serial MedElement HTTP requests or expands the booking horizon.
    const response = await SchedulingAvailabilityAPI.show(
      {
        ...matchingParams,
        date_from: firstDate,
        date_to: lastDate,
        confirmed_only: true,
      },
      { signal: controller.signal, timeout: NEAREST_AVAILABILITY_TIMEOUT_MS }
    );
    if (!isCurrent()) return;
    const payload = response.data.payload;
    const windowsWithDate = ['ok', 'schedule_not_confirmed'].includes(
      payload.state
    )
      ? usableFormWindows(form, payload.windows)
          .map(window => ({
            window,
            windowDate: toClinicDateTime(window.starts_at).slice(0, 10),
          }))
          .filter(
            ({ windowDate }) =>
              windowDate >= firstDate && windowDate <= lastDate
          )
      : [];
    if (windowsWithDate.length) {
      const nearestDate = windowsWithDate[0].windowDate;
      availabilityByForm[key] = {
        ...empty,
        nearestDate,
        nearestWindows: windowsWithDate
          .filter(({ windowDate }) => windowDate === nearestDate)
          .map(({ window }) => window),
        emptyDate: date,
        searchThrough: lastDate,
        nearestState: 'found',
        nearestCriteriaFingerprint: JSON.stringify(params),
        requestId,
      };
      return;
    }
    availabilityByForm[key] = {
      ...empty,
      nearestState:
        {
          provider_unavailable: 'provider_unavailable',
          schedule_not_confirmed: 'schedule_not_confirmed',
          closed_day: 'none',
          ok: 'none',
        }[payload.state] || 'provider_unavailable',
    };
  } catch {
    if (!isCurrent()) return;
    availabilityByForm[key] = {
      ...empty,
      nearestState: 'provider_unavailable',
    };
  }
}

async function loadFormWindows(form) {
  const key = pickerKeyForForm(form);
  if (key !== NEW_APPOINTMENT_KEY) {
    if (!openAppointmentKeys.value.includes(key)) {
      openAppointmentKeys.value = [...openAppointmentKeys.value, key];
    }
    if (!editingAppointmentKeys.value.includes(key)) {
      editingAppointmentKeys.value = [...editingAppointmentKeys.value, key];
    }
  }
  cancelFormWindows(key);
  if (form) form.selectedWindowStartsAt = '';
  const context = captureSidebarContext();
  availabilityRequestId += 1;
  const requestId = availabilityRequestId;
  availabilityByForm[key] = {
    state: 'loading',
    windows: [],
    requestId,
  };
  if (
    !form?.resourceId ||
    !form?.availabilityDate ||
    !Number.isInteger(Number(form.durationMin)) ||
    Number(form.durationMin) < 5 ||
    Number(form.durationMin) > 1440
  ) {
    availabilityByForm[key].state = '';
    return;
  }
  const controller = new AbortController();
  availabilityRequests.set(key, controller);
  const params = availabilityParams(form);
  const fingerprint = JSON.stringify(params);
  const isCurrent = () =>
    !controller.signal.aborted &&
    isCurrentSidebarContext(context) &&
    availabilityByForm[key]?.requestId === requestId &&
    JSON.stringify(availabilityParams(form)) === fingerprint;
  try {
    const response = await SchedulingAvailabilityAPI.show(params, {
      signal: controller.signal,
    });
    if (!isCurrent()) return;
    const payload = response.data.payload;
    const windows =
      payload.state === 'ok' ? usableFormWindows(form, payload.windows) : [];
    availabilityByForm[key] = {
      state: payload.state,
      windows,
      requestId,
    };
    if (
      payload.state === 'closed_day' ||
      (payload.state === 'ok' && !windows.length)
    ) {
      await findNearestFormWindows(form, params, {
        key,
        requestId,
        controller,
        isCurrent,
      });
    }
  } catch {
    if (!isCurrent()) return;
    availabilityByForm[key] = {
      state: 'provider_unavailable',
      windows: [],
      requestId,
    };
  } finally {
    if (availabilityRequests.get(key) === controller)
      availabilityRequests.delete(key);
  }
}

const restorePatientDraft = () => {
  if (!patientContextReady.value || !currentDraftKey.value) return false;
  const draft = patientContextStore.drafts[currentDraftKey.value];
  if (!draft) return false;
  appointments.value.forEach(appointment => {
    const key = appointmentKey(appointment);
    const saved = draft.appointmentForms?.[key];
    if (saved?.fingerprint === appointmentContextFingerprint(appointment)) {
      appointmentForms[key] = { ...saved.form };
      if (
        isAppointmentOpen(appointment) &&
        isAppointmentEditing(appointment) &&
        !isAppointmentProviderOwned(appointment)
      ) {
        loadFormWindows(appointmentForms[key]);
      }
    }
  });
  if (
    draft.createForm &&
    draft.createForm.patientContextContactId ===
      selectedPatientContextId.value &&
    draft.createForm.patientContactId === selectedPatientCardId.value
  ) {
    Object.assign(createForm, draft.createForm);
    loadFormWindows(createForm);
    isCreating.value = true;
    openAppointmentKeys.value = [
      NEW_APPOINTMENT_KEY,
      ...openAppointmentKeys.value,
    ];
    return true;
  }
  return false;
};

const setAppointmentForms = () => {
  cancelAllFormWindows();
  Object.keys(expandedClientForms).forEach(
    key => delete expandedClientForms[key]
  );
  Object.keys(anotherPatientForms).forEach(
    key => delete anotherPatientForms[key]
  );
  Object.keys(appointmentForms).forEach(key => delete appointmentForms[key]);
  Object.keys(availabilityByForm).forEach(
    key => delete availabilityByForm[key]
  );
  appointments.value.forEach(appointment => {
    appointmentForms[appointmentKey(appointment)] =
      formFromAppointment(appointment);
  });
};

function updateFormEndFromDuration(form) {
  if (!form?.startsAt) return;
  if (Number.isNaN(new Date(form.startsAt).getTime())) return;

  const durationMin = Math.max(
    Number(form.durationMin) ||
      Number(selectedServiceForForm(form)?.durationMin) ||
      Number(selectedResourceForForm(form)?.slotDurationMin) ||
      30,
    5
  );
  form.endsAt = addMinutesToDateTimeInputValue(
    form.startsAt,
    durationMin,
    SCHEDULING_TIMEZONE
  );
}

const changePickerDate = (form, date) => {
  form.availabilityDate = date;
  form.rejectedStartsAt = [];
  if (form.startsAt) {
    form.startsAt = `${date}T${form.startsAt.slice(11)}`;
    updateFormEndFromDuration(form);
  }
  form.selectedWindowStartsAt = '';
  loadFormWindows(form);
};

const showNearestFormWindows = form => {
  const availability = availabilityForForm(form);
  if (
    availability.nearestState !== 'found' ||
    !availability.nearestDate ||
    availability.nearestCriteriaFingerprint !==
      JSON.stringify(availabilityParams(form))
  )
    return;
  const windows = usableFormWindows(form, availability.nearestWindows).filter(
    window =>
      toClinicDateTime(window.starts_at).slice(0, 10) ===
      availability.nearestDate
  );
  if (!windows.length) return;

  cancelFormWindows(pickerKeyForForm(form));
  form.availabilityDate = availability.nearestDate;
  form.rejectedStartsAt = [];
  form.selectedWindowStartsAt = '';
  availabilityByForm[pickerKeyForForm(form)] = {
    state: 'ok',
    windows,
    requestId: availability.requestId,
  };
};

const selectWindow = (form, window) => {
  const availability = availabilityForForm(form);
  if (
    availability.state !== 'ok' ||
    !usableFormWindows(form, availability.windows).some(
      candidate =>
        candidate.starts_at === window.starts_at &&
        candidate.cabinet_code === window.cabinet_code
    )
  )
    return;
  form.startsAt = toClinicDateTime(window.starts_at);
  updateFormEndFromDuration(form);
  form.selectedWindowStartsAt = window.starts_at;
};

const changeCabinet = (form, value) => {
  form.medelementCabinetCode = value;
  form.rejectedStartsAt = [];
  form.selectedWindowStartsAt = '';
  loadFormWindows(form);
};

const medelementCabinetOptionsForForm = form =>
  medelementCabinetsForResource(selectedResourceForForm(form)).map(cabinet => ({
    label:
      [cabinet.name, cabinet.number].filter(Boolean).join(' · ') ||
      cabinet.code,
    value: cabinet.code,
  }));

const syncFormServiceFields = form => {
  if (selectedServiceForForm(form)) {
    const price = getServicePriceForResource(
      selectedServiceForForm(form),
      form.resourceId
    );
    form.serviceAmount = price ? String(price) : form.serviceAmount;
  }
  if (!form.durationEdited) {
    form.durationMin =
      Number(selectedServiceForForm(form)?.durationMin) ||
      Number(selectedResourceForForm(form)?.slotDurationMin) ||
      30;
  }
  updateFormEndFromDuration(form);
};

const handleFormResourceChange = (form, value) => {
  form.resourceId = value;
  form.rejectedStartsAt = [];
  const cabinets = medelementCabinetsForResource(selectedResourceForForm(form));
  form.medelementCabinetCode = cabinets.length === 1 ? cabinets[0].code : '';
  if (
    !serviceOptionsForForm(form).some(
      option => Number(option.value) === Number(form.serviceId)
    )
  ) {
    form.serviceId = '';
    form.serviceNameSnapshot = '';
  }
  syncFormServiceFields(form);
  form.selectedWindowStartsAt = '';
  loadFormWindows(form);
};

const handleFormServiceChange = (form, value) => {
  form.serviceId = value;
  form.rejectedStartsAt = [];
  form.serviceNameSnapshot = '';
  syncFormServiceFields(form);
  form.selectedWindowStartsAt = '';
  loadFormWindows(form);
};

const selectedServiceIdForPayload = serviceId =>
  hasServiceOptions.value ? toNumeric(serviceId) : undefined;

const appendServicePayload = (payload, { serviceId, serviceNameSnapshot }) => {
  const selectedServiceId = selectedServiceIdForPayload(serviceId);
  const servicePayload = compactPayload({
    ...payload,
    service_id: selectedServiceId,
    service_ids: selectedServiceId ? [selectedServiceId] : undefined,
    service_name_snapshot: selectedServiceId ? undefined : serviceNameSnapshot,
  });

  if (!selectedServiceId) {
    servicePayload.service_ids = [];
  }
  if (Object.hasOwn(payload, 'client_identifier')) {
    servicePayload.client_identifier = payload.client_identifier;
  }
  if (Object.hasOwn(payload, 'client_first_name')) {
    servicePayload.client_last_name = payload.client_last_name?.trim() || null;
    servicePayload.client_middle_name =
      payload.client_middle_name?.trim() || null;
  }

  return servicePayload;
};

const appointmentFormEndsAfterStart = form => {
  if (!form?.startsAt || !form?.endsAt) return false;

  try {
    const duration =
      (Date.parse(fromClinicDateTime(form.endsAt)) -
        Date.parse(fromClinicDateTime(form.startsAt))) /
      60000;
    return Number.isInteger(duration) && duration >= 5 && duration <= 1440;
  } catch {
    return false;
  }
};

const medelementRequiredPatientFields = computed(() => {
  const integration =
    store.getters?.['integrations/getIntegration']?.('medelement');
  const hook = Array.isArray(integration?.hooks) ? integration.hooks[0] : null;
  const settings = hook?.settings || {};
  const fromStore =
    schedulingReferencesStore.medelementRequiredPatientFields || {};
  const hasSetting = key => Object.prototype.hasOwnProperty.call(settings, key);
  return {
    firstName: true,
    phone: true,
    lastName: hasSetting('require_patient_last_name')
      ? Boolean(settings.require_patient_last_name)
      : Boolean(fromStore.lastName ?? fromStore.last_name),
    iin: hasSetting('require_patient_iin')
      ? Boolean(settings.require_patient_iin)
      : Boolean(fromStore.iin),
    middleName: hasSetting('require_patient_middle_name')
      ? Boolean(settings.require_patient_middle_name)
      : Boolean(fromStore.middleName ?? fromStore.middle_name),
    birthDate: hasSetting('require_patient_birth_date')
      ? Boolean(settings.require_patient_birth_date)
      : Boolean(fromStore.birthDate ?? fromStore.birth_date),
  };
});

const medelementLastNameError = form =>
  isMedelementResource(selectedResourceForForm(form)) &&
  medelementRequiredPatientFields.value.lastName &&
  !form?.clientLastName?.trim()
    ? t('SCHEDULING.APPOINTMENT_FORM.ERRORS.MEDELEMENT_LAST_NAME_REQUIRED')
    : '';

const medelementMiddleNameError = form =>
  isMedelementResource(selectedResourceForForm(form)) &&
  medelementRequiredPatientFields.value.middleName &&
  !form?.clientMiddleName?.trim()
    ? t('SCHEDULING.CONTACT.MIDDLE_NAME_REQUIRED')
    : '';

const medelementBirthDateError = form =>
  isMedelementResource(selectedResourceForForm(form)) &&
  medelementRequiredPatientFields.value.birthDate &&
  !form?.clientBirthDate?.trim()
    ? t('SCHEDULING.CONTACT.BIRTH_DATE_REQUIRED')
    : '';

const medelementPhoneError = form =>
  isMedelementResource(selectedResourceForForm(form)) &&
  !isKazakhstanE164Phone(form?.clientPhone)
    ? t('SCHEDULING.APPOINTMENT_FORM.ERRORS.MEDELEMENT_PHONE_REQUIRED')
    : '';

const medelementIinError = form => {
  if (!isMedelementResource(selectedResourceForForm(form))) {
    return '';
  }
  if (!form?.clientIdentifier?.trim()) {
    return medelementRequiredPatientFields.value.iin
      ? t('SCHEDULING.CONTACT.IIN_REQUIRED')
      : '';
  }
  const iin = normalizePatientIin(form.clientIdentifier);
  if (!/^\d{12}$/.test(iin)) {
    return t('SCHEDULING.CONTACT.IIN_ERROR_LENGTH');
  }
  return isValidPatientIin(iin) ? '' : t('SCHEDULING.ERRORS.INVALID_IIN');
};

const medelementServiceError = form =>
  isMedelementResource(selectedResourceForForm(form)) &&
  form?.serviceId &&
  !serviceOptionsForForm(form).some(
    option => Number(option.value) === Number(form?.serviceId)
  )
    ? t('SCHEDULING.APPOINTMENT_FORM.ERRORS.MEDELEMENT_SERVICE_REQUIRED')
    : '';

const medelementCabinetError = form =>
  isMedelementResource(selectedResourceForForm(form)) &&
  !form?.medelementCabinetCode
    ? t('SCHEDULING.MEDELEMENT.CABINET_REQUIRED')
    : '';

const isAppointmentFormInvalid = form =>
  !patientContextReady.value ||
  (props.patientContextEnabled &&
    form?.patientContextContactId !== selectedPatientContextId.value) ||
  !contactId.value ||
  !form?.clientFirstName?.trim() ||
  Boolean(medelementLastNameError(form)) ||
  Boolean(medelementMiddleNameError(form)) ||
  Boolean(medelementBirthDateError(form)) ||
  Boolean(medelementPhoneError(form)) ||
  Boolean(medelementIinError(form)) ||
  Boolean(medelementServiceError(form)) ||
  Boolean(medelementCabinetError(form)) ||
  !form?.resourceId ||
  !form?.startsAt ||
  !form?.endsAt ||
  !Number.isInteger(Number(form?.durationMin)) ||
  Number(form?.durationMin) < 5 ||
  Number(form?.durationMin) > 1440 ||
  !appointmentFormEndsAfterStart(form);

const buildAppointmentPayload = form =>
  appendServicePayload(
    {
      appointment_type: form.appointmentType || 'primary',
      ...(form.clientNameStructured
        ? {
            client_first_name: form.clientFirstName,
            client_last_name: form.clientLastName,
            client_middle_name: form.clientMiddleName,
          }
        : {}),
      client_name: fullPatientName(form),
      client_birth_date: form.clientBirthDate || undefined,
      client_gender: form.clientGender || undefined,
      client_phone: form.clientPhone,
      ...(isMedelementResource(selectedResourceForForm(form))
        ? {
            client_identifier:
              normalizePatientIin(form.clientIdentifier) || null,
          }
        : {}),
      contact_id: toNumeric(form.contactId || contactId.value),
      ...(patientContactId(form.patientContactId)
        ? { patient_contact_id: patientContactId(form.patientContactId) }
        : {}),
      conversation_display_id: toNumeric(
        form.conversationId
          ? null
          : form.conversationDisplayId || createConversationDisplayId.value
      ),
      conversation_id: toNumeric(form.conversationId),
      custom_attributes: form.medelementCabinetCode
        ? { medelement_cabinet_code: form.medelementCabinetCode }
        : undefined,
      ends_at: fromClinicDateTime(form.endsAt),
      resource_id: toNumeric(form.resourceId),
      service_amount:
        toIntegerNumeric(form.serviceAmount || 0, 'service_amount') || 0,
      source: 'conversation',
      starts_at: fromClinicDateTime(form.startsAt),
      status: form.status || 'scheduled',
    },
    {
      serviceId: form.serviceId,
      serviceNameSnapshot: form.serviceNameSnapshot,
    }
  );

const buildCreatePayload = () =>
  appendServicePayload(
    {
      appointment_type: 'primary',
      ...createForm.dealSelection,
      ...(createForm.clientNameStructured
        ? {
            client_first_name: createForm.clientFirstName,
            client_last_name: createForm.clientLastName,
            client_middle_name: createForm.clientMiddleName,
          }
        : {}),
      client_name: fullPatientName(createForm),
      client_birth_date: createForm.clientBirthDate || undefined,
      client_gender: createForm.clientGender || undefined,
      client_phone: createForm.clientPhone,
      ...(isMedelementResource(selectedResourceForForm(createForm))
        ? {
            client_identifier:
              normalizePatientIin(createForm.clientIdentifier) || null,
          }
        : {}),
      contact_id: toNumeric(contactId.value),
      ...(patientContactId(createForm.patientContactId)
        ? { patient_contact_id: patientContactId(createForm.patientContactId) }
        : {}),
      conversation_display_id: toNumeric(createConversationDisplayId.value),
      ...(createForm.medelementCabinetCode
        ? {
            custom_attributes: {
              medelement_cabinet_code: createForm.medelementCabinetCode,
            },
          }
        : {}),
      ends_at: fromClinicDateTime(createForm.endsAt),
      resource_id: toNumeric(createForm.resourceId),
      service_amount:
        toIntegerNumeric(createForm.serviceAmount || 0, 'service_amount') || 0,
      source: 'conversation',
      starts_at: fromClinicDateTime(createForm.startsAt),
      status: createForm.status || 'scheduled',
    },
    {
      serviceId: createForm.serviceId,
      serviceNameSnapshot: createForm.serviceNameSnapshot,
    }
  );

const upsertAppointment = appointment => {
  const key = appointmentKey(appointment);
  const existingAppointment = appointments.value.find(
    item => Number(item.id) === Number(appointment.id)
  );
  if (
    existingAppointment &&
    appointmentContextFingerprint(existingAppointment) !==
      appointmentContextFingerprint(appointment)
  ) {
    invalidatePatientAction(key);
  }

  appointments.value = mergeUniqueAppointments(appointments.value, [
    appointment,
  ]);
  delete expandedClientForms[key];
  delete anotherPatientForms[key];
  appointmentForms[appointmentKey(appointment)] =
    formFromAppointment(appointment);
};

const refreshSidebarCounters = () => {
  Promise.allSettled([store.dispatch('fetchSidebarUnreadCounts')]);
};

const fetchAppointmentsByParams = async params => {
  if (!params) return [];

  const response = await SchedulingAppointmentsAPI.get(params);
  return normalizePayload(response.data);
};

const beginPatientActionLookup = key => {
  patientActionLookupIds[key] = (patientActionLookupIds[key] || 0) + 1;
  return patientActionLookupIds[key];
};
const isCurrentPatientActionLookup = (key, context, lookupId) =>
  isCurrentProviderContext(context) && patientActionLookupIds[key] === lookupId;
const COMMANDS_WAITING_FOR_PROVIDER = new Set([
  'awaiting_confirmation',
  'pending',
  'processing',
  'queued',
]);
const COMMANDS_NEEDING_RECONCILIATION = new Set([
  'provider_status_unknown',
  'reconciliation_required',
  'v2_provider_status_unknown',
  'v2_reconciliation_required',
]);

async function showPatientAction(appointment, command, context, lookupId) {
  const key = appointmentKey(appointment);
  if (
    !isCurrentProviderContext(context) ||
    (lookupId && !isCurrentPatientActionLookup(key, context, lookupId)) ||
    Number(command.appointmentId || command.appointment_id) !==
      Number(appointment.id) ||
    !hasPatientAction(command)
  ) {
    return null;
  }

  const expectedIntent = buildMedelementProviderCommandParams({
    appointment,
    companyCabinetCode: resolveAppointmentMedelementCabinetCode(
      appointment,
      activeResources.value
    ),
    operation: command.operation,
  });
  const entry = reactive({
    command,
    context,
    appointment,
    lookupId,
    expectedIntent,
    intentMismatch: !providerCommandIntentMatches(expectedIntent, command),
    candidates: [],
    selectedPatientToken: '',
    error: '',
    loadingCandidates: false,
  });
  patientActions[key] = entry;

  if (
    providerCommandRequiresPatientSelection(command) &&
    !entry.intentMismatch
  ) {
    entry.loadingCandidates = true;
    try {
      const payload =
        await providerCommandsStore.loadPatientCandidates(command);
      if (
        !isCurrentProviderContext(context) ||
        patientActions[key] !== entry ||
        (lookupId && !isCurrentPatientActionLookup(key, context, lookupId))
      ) {
        return null;
      }
      entry.candidates = payload?.candidates || [];
    } catch (error) {
      if (
        isCurrentProviderContext(context) &&
        patientActions[key] === entry &&
        (!lookupId || isCurrentPatientActionLookup(key, context, lookupId))
      ) {
        entry.error = formatSchedulingErrorMessage(error, t);
      }
    } finally {
      if (
        isCurrentProviderContext(context) &&
        patientActions[key] === entry &&
        (!lookupId || isCurrentPatientActionLookup(key, context, lookupId))
      ) {
        entry.loadingCandidates = false;
      }
    }
  }

  return entry;
}

const showProviderCommandWaiting = (
  appointment,
  context,
  lookupId,
  command = null
) => {
  const key = appointmentKey(appointment);
  if (!isCurrentPatientActionLookup(key, context, lookupId)) return null;

  const expectedIntent = command
    ? buildMedelementProviderCommandParams({
        appointment,
        companyCabinetCode: resolveAppointmentMedelementCabinetCode(
          appointment,
          activeResources.value
        ),
        operation: command.operation,
      })
    : null;
  const entry = reactive({
    command: command || { status: 'pending' },
    context,
    appointment,
    lookupId,
    expectedIntent,
    intentMismatch: Boolean(
      command && !providerCommandIntentMatches(expectedIntent, command)
    ),
    candidates: [],
    selectedPatientToken: '',
    error: '',
    loadingCandidates: false,
  });
  patientActions[key] = entry;
  return entry;
};

async function refreshProviderAppointmentState(
  appointment,
  context,
  isCurrent = () => isCurrentProviderContext(context)
) {
  try {
    const response = await SchedulingAppointmentsAPI.show(appointment.id);
    if (!isCurrent()) return null;

    const refreshed = normalizePayload(response.data);
    if (Number(refreshed?.id) !== Number(appointment.id)) return null;

    const currentAppointment = appointments.value.find(
      item => Number(item.id) === Number(appointment.id)
    );
    if (!currentAppointment) return null;

    const refreshedAttributes = refreshed.customAttributes || {};
    const providerStatus =
      refreshed.providerConfirmationStatus ||
      refreshedAttributes.medelementProviderSyncStatus ||
      refreshedAttributes.medelement_provider_sync_status;
    if (providerStatus) {
      currentAppointment.providerConfirmationStatus = providerStatus;
    }

    const providerAttributeKeys = [
      'medelement_provider_sync_status',
      'medelementProviderSyncStatus',
      'medelement_reception_code',
      'medelementReceptionCode',
      'medelement_local_cancellation',
      'medelementLocalCancellation',
    ];
    const updatedAttributes = { ...currentAppointment.customAttributes };
    providerAttributeKeys.forEach(attributeKey => {
      if (Object.hasOwn(refreshedAttributes, attributeKey)) {
        updatedAttributes[attributeKey] = refreshedAttributes[attributeKey];
      }
    });
    currentAppointment.customAttributes = updatedAttributes;
    if (refreshed.externalRef) {
      currentAppointment.externalRef = refreshed.externalRef;
    }
    if (refreshed.medelementReceptionCode) {
      currentAppointment.medelementReceptionCode =
        refreshed.medelementReceptionCode;
    }
    if (refreshed.providerCommandReceipt) {
      currentAppointment.providerCommandReceipt =
        refreshed.providerCommandReceipt;
    }
    return currentAppointment;
  } catch {
    // The provider result remains visible if the local appointment readback fails.
    return null;
  }
}

const refreshPendingProviderReadback = async (
  appointment,
  context,
  lookupId
) => {
  const key = appointmentKey(appointment);
  const isCurrentReadback = () =>
    isCurrentPatientActionLookup(key, context, lookupId);
  const refreshedAppointment = await refreshProviderAppointmentState(
    appointment,
    context,
    isCurrentReadback
  );
  if (!isCurrentReadback()) return null;

  const currentAppointment =
    refreshedAppointment ||
    appointments.value.find(item => Number(item.id) === Number(appointment.id));
  if (isPatientActionPendingOnAppointment(currentAppointment)) {
    showProviderCommandWaiting(currentAppointment, context, lookupId);
  } else {
    delete patientActions[key];
  }
  return currentAppointment || null;
};

async function refreshPendingPatientAction(
  appointment,
  context = captureProviderContext(appointment),
  lookupId = beginPatientActionLookup(appointmentKey(appointment))
) {
  if (
    !isMedelementAppointment(appointment) ||
    isAppointmentProviderOwned(appointment)
  ) {
    return null;
  }

  const key = appointmentKey(appointment);
  try {
    const response = await SchedulingProviderCommandsAPI.list({
      provider: 'medelement',
      appointmentId: appointment.id,
      activeOnly: true,
    });
    if (!isCurrentPatientActionLookup(key, context, lookupId)) return null;

    const commands = normalizePayload(response.data) || [];
    const command = commands.find(
      item => item.operation === 'create_reception' && hasPatientAction(item)
    );
    if (command) {
      return showPatientAction(appointment, command, context, lookupId);
    }

    const waitingCommand = commands.find(
      item =>
        item.operation === 'create_reception' &&
        (COMMANDS_WAITING_FOR_PROVIDER.has(item.status) ||
          COMMANDS_NEEDING_RECONCILIATION.has(item.status))
    );
    if (waitingCommand) {
      return showProviderCommandWaiting(
        appointment,
        context,
        lookupId,
        waitingCommand
      );
    }

    if (isPatientActionPendingOnAppointment(appointment)) {
      return refreshPendingProviderReadback(appointment, context, lookupId);
    }

    delete patientActions[key];
  } catch {
    // Keep local appointment saves usable when this read-only lookup fails.
  }
  return null;
}

const loadAppointments = async () => {
  if (sidebarDisposed) return false;
  loadRequestId += 1;
  const requestId = loadRequestId;
  const params = lookupParams.value;
  const lookupKey = JSON.stringify(params);
  const context = captureSidebarContext();
  const isCurrentRequest = () =>
    !sidebarDisposed &&
    requestId === loadRequestId &&
    isCurrentSidebarContext(context) &&
    lookupKey === JSON.stringify(lookupParams.value);

  if (!params.length) {
    appointments.value = [];
    setAppointmentForms();
    ui.isLoading = false;
    ui.error = null;
    return true;
  }

  ui.isLoading = true;
  ui.error = null;

  try {
    const results = await Promise.all(params.map(fetchAppointmentsByParams));
    if (!isCurrentRequest()) return false;
    appointments.value = mergeUniqueAppointments(...results);
    if (props.patientContextEnabled) {
      appointments.value = appointments.value.filter(
        appointment =>
          patientContactId(
            appointment.patientContextContactId ||
              appointment.patientContactId ||
              appointment.contactId
          ) === selectedPatientContextId.value
      );
    }
    setAppointmentForms();
    appointments.value
      .filter(
        appointment =>
          !isAppointmentProviderOwned(appointment) &&
          isMedelementAppointment(appointment) &&
          isPatientActionPendingOnAppointment(appointment)
      )
      .forEach(appointment => {
        refreshPendingPatientAction(appointment).catch(() => {});
      });
    openAppointmentKeys.value = [];
    editingAppointmentKeys.value = [];
  } catch (error) {
    if (!isCurrentRequest()) return false;
    ui.error = error;
  } finally {
    if (requestId === loadRequestId) ui.isLoading = false;
  }
  return true;
};

const toggleAppointment = appointment => {
  if (isAppointmentProviderOwned(appointment)) return;

  const key = appointmentKey(appointment);
  const opening = !isAppointmentOpen(appointment);
  openAppointmentKeys.value = !opening
    ? openAppointmentKeys.value.filter(item => item !== key)
    : [...openAppointmentKeys.value, key];
  if (!opening) {
    editingAppointmentKeys.value = editingAppointmentKeys.value.filter(
      item => item !== key
    );
  }
};

const startEditAppointment = appointment => {
  if (isAppointmentProviderOwned(appointment)) return;

  const key = appointmentKey(appointment);
  if (!openAppointmentKeys.value.includes(key)) {
    openAppointmentKeys.value = [...openAppointmentKeys.value, key];
  }
  if (!editingAppointmentKeys.value.includes(key)) {
    editingAppointmentKeys.value = [...editingAppointmentKeys.value, key];
  }
  if (!availabilityByForm[key]) {
    loadFormWindows(appointmentForms[key]);
  }
};

const cancelEditAppointment = appointment => {
  const key = appointmentKey(appointment);
  cancelFormWindows(key);
  delete expandedClientForms[key];
  delete anotherPatientForms[key];
  appointmentForms[key] = formFromAppointment(appointment);
  editingAppointmentKeys.value = editingAppointmentKeys.value.filter(
    item => item !== key
  );
};

const openAppointmentPage = appointment => {
  if (!appointment?.id || !accountId.value) return;

  router?.push({
    name: 'scheduling_appointment_show',
    params: {
      accountId: accountId.value,
      appointmentId: appointment.id,
    },
  });
};

const scrollToTop = async () => {
  await nextTick();

  const scheduleFrame =
    typeof window !== 'undefined' && window.requestAnimationFrame
      ? window.requestAnimationFrame
      : callback => callback();
  scheduleFrame(() => {
    const container = scrollContainer.value;
    if (typeof container?.scrollTo === 'function') {
      container.scrollTo({ top: 0, behavior: 'smooth' });
    }
  });
};

const updateCreateEndFromDuration = () => {
  if (!createForm.startsAt) return;
  if (Number.isNaN(new Date(createForm.startsAt).getTime())) return;

  const durationMin = Math.max(
    Number(createForm.durationMin) ||
      Number(selectedCreateService.value?.durationMin) ||
      Number(selectedCreateResource.value?.slotDurationMin) ||
      30,
    5
  );
  createForm.endsAt = addMinutesToDateTimeInputValue(
    createForm.startsAt,
    durationMin,
    SCHEDULING_TIMEZONE
  );
};

const syncCreateServiceFields = () => {
  if (selectedCreateService.value) {
    const price = getServicePriceForResource(
      selectedCreateService.value,
      createForm.resourceId
    );
    createForm.serviceAmount = price ? String(price) : createForm.serviceAmount;
  }
  if (!createForm.durationEdited) {
    createForm.durationMin =
      Number(selectedCreateService.value?.durationMin) ||
      Number(selectedCreateResource.value?.slotDurationMin) ||
      30;
  }
  updateCreateEndFromDuration();
};

const handleCreateResourceChange = value => {
  createForm.resourceId = value;
  createForm.rejectedStartsAt = [];
  const cabinets = medelementCabinetsForResource(selectedCreateResource.value);
  createForm.medelementCabinetCode =
    cabinets.length === 1 ? cabinets[0].code : '';
  if (
    !serviceOptionsForForm(createForm).some(
      option => Number(option.value) === Number(createForm.serviceId)
    )
  ) {
    createForm.serviceId = '';
    createForm.serviceNameSnapshot = '';
  }
  syncCreateServiceFields();
  createForm.selectedWindowStartsAt = '';
  loadFormWindows(createForm);
};

const handleCreateServiceChange = value => {
  createForm.serviceId = value;
  createForm.rejectedStartsAt = [];
  createForm.serviceNameSnapshot = '';
  syncCreateServiceFields();
  createForm.selectedWindowStartsAt = '';
  loadFormWindows(createForm);
};

const startCreateAppointment = async ({ scroll = true } = {}) => {
  if (!patientContextReady.value) return;
  resetCreateForm();
  loadFormWindows(createForm);
  isCreating.value = true;
  if (!openAppointmentKeys.value.includes(NEW_APPOINTMENT_KEY)) {
    openAppointmentKeys.value = [
      NEW_APPOINTMENT_KEY,
      ...openAppointmentKeys.value,
    ];
  }
  if (scroll) await scrollToTop();
};
defineExpose({ startCreateAppointment });

const manualTimeChanged = (form, field) => {
  if (field === 'duration' || field === 'end') form.durationEdited = true;
  form.availabilityDate = form.startsAt?.slice(0, 10) || form.availabilityDate;
  form.selectedWindowStartsAt = '';
  form.rejectedStartsAt = [];
  loadFormWindows(form);
};

const cancelCreateAppointment = () => {
  isCreating.value = false;
  cancelFormWindows(NEW_APPOINTMENT_KEY);
  resetCreateForm();
  patientContextStore.clearDraft(currentDraftKey.value);
  openAppointmentKeys.value = openAppointmentKeys.value.filter(
    key => key !== NEW_APPOINTMENT_KEY
  );
};

const isCreateFormInvalid = computed(() =>
  isAppointmentFormInvalid(createForm)
);

const refreshDialogAppointments = savedAppointment => {
  upsertAppointment(savedAppointment);
  isCreating.value = false;
  openAppointmentKeys.value = [appointmentKey(savedAppointment)];
};

const handleSaveAvailabilityError = (error, form) => {
  const code = error?.response?.data?.code;
  if (['SLOT_CONFLICT', 'APPOINTMENT_SLOT_UNAVAILABLE'].includes(code)) {
    useAlert(t('SCHEDULING.APPOINTMENT_FORM.AVAILABILITY.CONFLICT'));
    form.rejectedStartsAt = [
      ...(form.rejectedStartsAt || []),
      form.selectedWindowStartsAt || fromClinicDateTime(form.startsAt),
    ];
    resetSelectedWindow(form);
    loadFormWindows(form);
    return true;
  }
  if (code === 'MEDELEMENT_AVAILABILITY_UNVERIFIED') {
    useAlert(t('SCHEDULING.APPOINTMENT_FORM.AVAILABILITY.UNAVAILABLE'));
    resetSelectedWindow(form);
    cancelFormWindows(pickerKeyForForm(form));
    availabilityRequestId += 1;
    availabilityByForm[pickerKeyForForm(form)] = {
      state: 'provider_unavailable',
      windows: [],
      maxDate: availabilityForForm(form).maxDate,
      requestId: availabilityRequestId,
    };
    return true;
  }
  return false;
};

const saveCreateAppointment = async () => {
  if (isCreateFormInvalid.value) return;
  if (
    isSavingCreate.value ||
    savingAppointmentKey.value ||
    cancellingAppointmentKey.value ||
    patientActionBusyKey.value
  ) {
    return;
  }

  const context = captureSidebarContext();
  createSaveRequestId += 1;
  const requestId = createSaveRequestId;
  isSavingCreate.value = true;
  try {
    const response =
      await SchedulingAppointmentsAPI.create(buildCreatePayload());
    if (!isCurrentSidebarContext(context)) return;
    const savedAppointment = normalizePayload(response.data);
    patientContextStore.clearDraft(currentDraftKey.value);
    refreshDialogAppointments(savedAppointment);
    refreshPendingPatientAction(savedAppointment).catch(() => {});
    refreshSidebarCounters();
    useAlert(appointmentSaveAlertMessage(savedAppointment, t));
    emit('patientBound', savedAppointment);
  } catch (error) {
    if (
      isCurrentSidebarContext(context) &&
      !handleSaveAvailabilityError(error, createForm)
    ) {
      useAlert(formatSchedulingErrorMessage(error, t));
    }
  } finally {
    if (requestId === createSaveRequestId) isSavingCreate.value = false;
  }
};

async function cancelAppointment(appointment) {
  const key = appointmentKey(appointment);
  if (
    savingAppointmentKey.value ||
    cancellingAppointmentKey.value ||
    patientActionBusyKey.value
  ) {
    return;
  }

  const context = captureSidebarContext();
  appointmentCancellationRequestId += 1;
  const requestId = appointmentCancellationRequestId;
  cancellingAppointmentKey.value = key;
  try {
    const cancellationMode = appointment.medelementCancellationMode;
    const response = cancellationMode
      ? await SchedulingAppointmentsAPI.cancel(appointment.id, {
          medelement_cancellation_mode: cancellationMode,
        })
      : await SchedulingAppointmentsAPI.cancel(appointment.id);
    if (!isCurrentSidebarContext(context)) return;
    const savedAppointment = normalizePayload(response.data);
    upsertAppointment(savedAppointment);
    refreshSidebarCounters();
    useAlert(appointmentCancellationAlertMessage(savedAppointment, t));
  } catch (error) {
    if (isCurrentSidebarContext(context)) {
      useAlert(formatSchedulingErrorMessage(error, t));
    }
  } finally {
    if (requestId === appointmentCancellationRequestId) {
      cancellingAppointmentKey.value = '';
    }
  }
}

const selectPatientCandidate = (appointment, token) => {
  const entry = patientActions[appointmentKey(appointment)];
  if (
    !entry ||
    !isCurrentProviderContext(entry.context) ||
    !entry.candidates.some(candidate => candidate.token === token)
  ) {
    return;
  }
  entry.selectedPatientToken = token;
};

async function continuePatientAction(appointment) {
  const key = appointmentKey(appointment);
  const entry = patientActions[key];
  if (
    !entry ||
    !isCurrentProviderContext(entry.context) ||
    !canContinuePatientAction(entry)
  ) {
    return;
  }

  const context = entry.context;
  const isCurrentResult = () =>
    isCurrentSidebarContext(context) && isCurrentProviderContext(entry.context);
  patientActionRequestId.value += 1;
  const requestId = patientActionRequestId.value;
  beginPatientActionLookup(key);
  patientActionBusyKey.value = key;
  entry.error = '';
  try {
    let command;
    if (providerCommandRequiresPatientSelection(entry.command)) {
      command = await providerCommandsStore.selectPatient(
        entry.command,
        entry.selectedPatientToken,
        entry.expectedIntent,
        () => isCurrentProviderContext(context)
      );
    } else if (entry.command.status === 'awaiting_patient_creation') {
      command = await providerCommandsStore.confirmPatientCreation(
        entry.command,
        entry.expectedIntent,
        () => isCurrentProviderContext(context)
      );
    } else if (entry.command.status === 'awaiting_phone_refresh') {
      command = await providerCommandsStore.retryPhoneMismatch(
        entry.command,
        entry.expectedIntent,
        () => isCurrentProviderContext(context)
      );
    } else {
      return;
    }

    if (!isCurrentProviderContext(context)) return;
    if (
      Number(command.id) !== Number(entry.command.id) ||
      (command.appointmentId !== undefined &&
        Number(command.appointmentId) !== entry.context.appointmentId)
    ) {
      entry.error = t('SCHEDULING.MEDELEMENT.STALE_COMMAND_DESCRIPTION');
      return;
    }
    // The server may safely bind a legacy draft during explicit patient selection.
    const boundAppointment =
      Number(command.appointment?.id) === Number(appointment.id)
        ? command.appointment
        : null;
    if (boundAppointment) {
      upsertAppointment(boundAppointment);
      appointment = boundAppointment;
      entry.context = captureProviderContext(boundAppointment);
    }
    if (hasPatientAction(command)) {
      await showPatientAction(appointment, command, entry.context);
      if (!isCurrentResult()) return;
    } else {
      entry.command = command;
      entry.selectedPatientToken = '';
      entry.candidates = [];
      if (command.status === 'succeeded') {
        const currentAppointment = appointments.value.find(
          item => Number(item.id) === Number(appointment.id)
        );
        if (currentAppointment) {
          currentAppointment.providerConfirmationStatus = 'succeeded';
          currentAppointment.customAttributes = {
            ...currentAppointment.customAttributes,
            medelement_provider_sync_status: 'succeeded',
          };
        }
        await refreshProviderAppointmentState(appointment, entry.context);
        if (!isCurrentResult()) return;
      }
    }
    if (boundAppointment) emit('patientBound', boundAppointment);
  } catch (error) {
    if (isCurrentProviderContext(entry.context)) {
      entry.error = formatSchedulingErrorMessage(error, t);
    }
  } finally {
    if (
      patientActionRequestId.value === requestId &&
      patientActionBusyKey.value === key
    ) {
      patientActionBusyKey.value = '';
    }
  }
}

async function cancelPatientAction(appointment) {
  const key = appointmentKey(appointment);
  const entry = patientActions[key];
  if (
    !entry ||
    !isCurrentProviderContext(entry.context) ||
    !canCancelPatientAction(entry)
  ) {
    return;
  }

  const context = entry.context;
  patientActionRequestId.value += 1;
  const requestId = patientActionRequestId.value;
  beginPatientActionLookup(key);
  patientActionBusyKey.value = key;
  entry.error = '';
  try {
    const cancelledCommand = await providerCommandsStore.cancel(
      entry.command,
      () => isCurrentProviderContext(context)
    );
    if (!isCurrentProviderContext(context)) return;
    delete patientActions[key];
    if (Number(cancelledCommand?.appointment?.id) === Number(appointment.id)) {
      upsertAppointment(cancelledCommand.appointment);
      return;
    }
    const currentAppointment = appointments.value.find(
      item => Number(item.id) === Number(appointment.id)
    );
    if (currentAppointment && !medelementReceptionCode(currentAppointment)) {
      currentAppointment.providerConfirmationStatus = 'failed';
      currentAppointment.customAttributes = {
        ...currentAppointment.customAttributes,
        medelement_provider_sync_status: 'failed',
      };
    }
  } catch (error) {
    if (isCurrentProviderContext(entry.context)) {
      entry.error = formatSchedulingErrorMessage(error, t);
    }
  } finally {
    if (
      patientActionRequestId.value === requestId &&
      patientActionBusyKey.value === key
    ) {
      patientActionBusyKey.value = '';
    }
  }
}

const syncMissingContactFieldsForPatientCreation = (
  appointment,
  missingFields = []
) => {
  const key = appointmentKey(appointment);
  const form = appointmentForms[key];
  if (
    !form ||
    !patient.value ||
    isAppointmentProviderOwned(appointment) ||
    medelementReceptionCode(appointment) ||
    appointment?.customAttributes?.medelement_appointment_patient_identity ||
    appointment?.custom_attributes?.medelement_appointment_patient_identity ||
    !isAppointmentProviderFormUnchanged(appointment)
  ) {
    return false;
  }

  const contactNameParts = schedulingContactNameParts({
    firstName: patient.value?.first_name || patient.value?.firstName,
    fullName: contactName.value,
    lastName: patient.value?.last_name || patient.value?.lastName,
    middleName:
      patient.value?.middle_name ||
      patient.value?.middleName ||
      patient.value?.custom_attributes?.medelement_middle_name ||
      patient.value?.customAttributes?.medelementMiddleName ||
      patient.value?.customAttributes?.medelement_middle_name,
  });
  let changed = false;
  if (
    missingFields.includes('iin') &&
    !form.clientIdentifier &&
    contactIin.value
  ) {
    form.clientIdentifier = contactIin.value;
    changed = true;
  }
  if (
    missingFields.includes('gender') &&
    !form.clientGender &&
    patientGender(patient.value)
  ) {
    form.clientGender = patientGender(patient.value);
    changed = true;
  }
  if (
    missingFields.includes('birthday') &&
    !form.clientBirthDate &&
    patientBirthDate(patient.value)
  ) {
    form.clientBirthDate = patientBirthDate(patient.value);
    changed = true;
  }
  if (
    missingFields.includes('middlename') &&
    !form.clientMiddleName &&
    contactNameParts.middleName
  ) {
    form.clientMiddleName = contactNameParts.middleName;
    form.clientName = fullPatientName(form);
    changed = true;
  }
  if (
    missingFields.includes('lastname') &&
    !form.clientLastName &&
    contactNameParts.lastName
  ) {
    form.clientLastName = contactNameParts.lastName;
    form.clientName = fullPatientName(form);
    changed = true;
  }
  if (!form.clientBirthDate && patientBirthDate(patient.value) && changed) {
    form.clientBirthDate = patientBirthDate(patient.value);
  }
  if (!form.clientMiddleName && contactNameParts.middleName && changed) {
    form.clientMiddleName = contactNameParts.middleName;
    form.clientName = fullPatientName(form);
  }
  return changed && !isAppointmentFormInvalid(form);
};

async function checkProviderBooking(appointment) {
  if (checkingAppointmentKey.value || resolvingCancellationKey.value) return;

  const key = appointmentKey(appointment);
  if (
    savingAppointmentKey.value === key ||
    cancellingAppointmentKey.value === key ||
    patientActionBusyKey.value === key
  ) {
    return;
  }

  let context = captureProviderContext(appointment);
  let lookupId = beginPatientActionLookup(key);

  checkingAppointmentKey.value = key;
  try {
    let response = await SchedulingProviderCommandsAPI.list({
      provider: 'medelement',
      appointmentId: appointment.id,
      activeOnly: true,
    });
    let commands = normalizePayload(response.data) || [];
    if (!isCurrentPatientActionLookup(key, context, lookupId)) return;
    let pendingPatientCommand = commands.find(
      item => item.operation === 'create_reception' && hasPatientAction(item)
    );
    if (
      pendingPatientCommand?.status === 'awaiting_patient_creation' &&
      syncMissingContactFieldsForPatientCreation(
        appointment,
        pendingPatientCommand.patientAction?.missingFields || []
      )
    ) {
      const updateResponse = await SchedulingAppointmentsAPI.update(
        appointment.id,
        buildAppointmentPayload(appointmentForms[key])
      );
      if (!isCurrentSidebarContext(context)) return;
      const savedAppointment = normalizePayload(updateResponse.data);
      upsertAppointment(savedAppointment);
      appointment = savedAppointment;
      context = captureProviderContext(appointment);
      lookupId = beginPatientActionLookup(key);
      response = await SchedulingProviderCommandsAPI.list({
        provider: 'medelement',
        appointmentId: appointment.id,
        activeOnly: true,
      });
      commands = normalizePayload(response.data) || [];
      if (!isCurrentPatientActionLookup(key, context, lookupId)) return;
      pendingPatientCommand = commands.find(
        item => item.operation === 'create_reception' && hasPatientAction(item)
      );
    }
    if (pendingPatientCommand) {
      await showPatientAction(
        appointment,
        pendingPatientCommand,
        context,
        lookupId
      );
      const missingFields =
        pendingPatientCommand.patientAction?.missingFields || [];
      if (
        pendingPatientCommand.status === 'awaiting_patient_creation' &&
        pendingPatientCommand.patientAction?.canConfirm !== true &&
        missingFields.length
      ) {
        useAlert(
          t('SCHEDULING.MEDELEMENT.PATIENT_CREATION_INCOMPLETE', {
            fields: formatMedelementMissingFields(missingFields, t),
          })
        );
      }
      return;
    }

    const waitingCommand = commands.find(
      item =>
        item.operation === 'create_reception' &&
        COMMANDS_WAITING_FOR_PROVIDER.has(item.status)
    );
    if (waitingCommand) {
      showProviderCommandWaiting(
        appointment,
        context,
        lookupId,
        waitingCommand
      );
      return;
    }

    const command = commands.find(
      item =>
        item.operation === 'create_reception' &&
        COMMANDS_NEEDING_RECONCILIATION.has(item.status)
    );
    if (!isCurrentPatientActionLookup(key, context, lookupId)) return;
    if (!command) {
      if (isPatientActionPendingOnAppointment(appointment)) {
        await refreshPendingProviderReadback(appointment, context, lookupId);
        return;
      }
      if (appointment.status === 'cancelled') {
        useAlert(t('SCHEDULING.APPOINTMENT_STATUS.CANCELLATION_REVIEW'));
      } else {
        useAlert(t('SCHEDULING.APPOINTMENT_FORM.CHECK_NOT_AVAILABLE'));
      }
      return;
    }
    if (command.manualCancellationAvailable) {
      cancellationReviews[appointmentKey(appointment)] = {
        commandId: command.id,
        receptionCode: command.manualCancellationReceptionCode,
      };
      return;
    }
    if (
      appointment.status === 'cancelled' &&
      command.cancellationReviewCandidates?.length
    ) {
      useAlert(
        t('SCHEDULING.APPOINTMENT_FORM.CANCELLATION_CANDIDATES', {
          codes: command.cancellationReviewCandidates.join(', '),
        })
      );
      return;
    }

    await SchedulingProviderCommandsAPI.reconcile(command.id, {
      provider: 'medelement',
    });
    if (!isCurrentPatientActionLookup(key, context, lookupId)) return;
    if (appointment.status === 'cancelled') {
      useAlert(t('SCHEDULING.APPOINTMENT_FORM.CHECK_CANCELLED_STARTED'));
    } else {
      useAlert(t('SCHEDULING.APPOINTMENT_FORM.CHECK_STARTED'));
    }
  } catch (error) {
    if (isCurrentPatientActionLookup(key, context, lookupId)) {
      useAlert(formatSchedulingErrorMessage(error, t));
    }
  } finally {
    if (
      isCurrentProviderContext(context) &&
      checkingAppointmentKey.value === key
    ) {
      checkingAppointmentKey.value = '';
    }
  }
}

async function resolveManualCancellation(appointment) {
  if (resolvingCancellationKey.value || checkingAppointmentKey.value) return;

  const key = appointmentKey(appointment);
  const review = cancellationReviews[key];
  if (!review) return;
  const generation = providerReviewGeneration;

  resolvingCancellationKey.value = key;
  try {
    const response = await SchedulingProviderCommandsAPI.resolveCancellation(
      review.commandId,
      { provider: 'medelement', receptionCode: review.receptionCode }
    );
    if (generation !== providerReviewGeneration) return;
    const resolved = normalizePayload(response.data);
    if (
      resolved.id !== review.commandId ||
      resolved.status !== 'cancelled' ||
      resolved.manualCancellationResolution?.result !== 'removed' ||
      resolved.manualCancellationResolution?.receptionCode !==
        review.receptionCode ||
      resolved.appointment?.id !== appointment.id ||
      resolved.appointment?.status !== 'cancelled'
    ) {
      useAlert(t('SCHEDULING.ERRORS.MEDELEMENT_CANCELLATION_NOT_VERIFIED'));
      return;
    }
    upsertAppointment(resolved.appointment);
    delete cancellationReviews[key];
    refreshSidebarCounters();
    useAlert(t('SCHEDULING.APPOINTMENT_FORM.MANUAL_CANCELLATION_VERIFIED'));
  } catch (error) {
    if (generation === providerReviewGeneration) {
      useAlert(formatSchedulingErrorMessage(error, t));
    }
  } finally {
    if (generation === providerReviewGeneration)
      resolvingCancellationKey.value = '';
  }
}

async function checkReviewedBooking(appointment) {
  const review = cancellationReviews[appointmentKey(appointment)];
  if (!review || checkingAppointmentKey.value || resolvingCancellationKey.value)
    return;

  const generation = providerReviewGeneration;

  checkingAppointmentKey.value = appointmentKey(appointment);
  try {
    await SchedulingProviderCommandsAPI.reconcile(review.commandId, {
      provider: 'medelement',
    });
    if (generation !== providerReviewGeneration) return;
    delete cancellationReviews[appointmentKey(appointment)];
    useAlert(t('SCHEDULING.APPOINTMENT_FORM.CHECK_STARTED'));
  } catch (error) {
    if (generation === providerReviewGeneration) {
      useAlert(formatSchedulingErrorMessage(error, t));
    }
  } finally {
    if (generation === providerReviewGeneration)
      checkingAppointmentKey.value = '';
  }
}

const saveAppointment = async appointment => {
  if (isAppointmentProviderOwned(appointment)) return;

  const key = appointmentKey(appointment);
  if (
    savingAppointmentKey.value ||
    cancellingAppointmentKey.value ||
    patientActionBusyKey.value
  ) {
    return;
  }
  const form = appointmentForms[key];
  if (isAppointmentFormInvalid(form)) return;
  if (form.status === 'cancelled' && appointment.status !== 'cancelled') {
    await cancelAppointment(appointment);
    return;
  }

  const context = captureSidebarContext();
  appointmentSaveRequestId += 1;
  const requestId = appointmentSaveRequestId;
  savingAppointmentKey.value = key;
  try {
    const response = await SchedulingAppointmentsAPI.update(
      appointment.id,
      buildAppointmentPayload(form)
    );
    if (!isCurrentSidebarContext(context)) return;
    const savedAppointment = normalizePayload(response.data);
    upsertAppointment(savedAppointment);
    invalidatePatientAction(key);
    refreshPendingPatientAction(savedAppointment).catch(() => {});
    const savedKey = appointmentKey(savedAppointment);
    openAppointmentKeys.value = [savedKey];
    editingAppointmentKeys.value = editingAppointmentKeys.value.filter(
      item => item !== key && item !== savedKey
    );
    refreshSidebarCounters();
    useAlert(appointmentSaveAlertMessage(savedAppointment, t));
    emit('patientBound', savedAppointment);
  } catch (error) {
    if (
      isCurrentSidebarContext(context) &&
      !handleSaveAvailabilityError(error, form)
    ) {
      useAlert(formatSchedulingErrorMessage(error, t));
    }
  } finally {
    if (requestId === appointmentSaveRequestId) {
      savingAppointmentKey.value = '';
    }
  }
};

const handleHeaderAction = key => {
  if (key === 'new_appointment') {
    startCreateAppointment();
  }
};

const sidebarRangeFormatters = new Map();
const getSidebarRangeFormatters = currentLocale => {
  const key = currentLocale || 'default';
  let entry = sidebarRangeFormatters.get(key);
  if (!entry) {
    entry = {
      date: new Intl.DateTimeFormat(currentLocale, {
        day: '2-digit',
        month: 'short',
        year: 'numeric',
        timeZone: SCHEDULING_TIMEZONE,
      }),
      time: new Intl.DateTimeFormat(currentLocale, {
        hour: '2-digit',
        minute: '2-digit',
        timeZone: SCHEDULING_TIMEZONE,
      }),
    };
    sidebarRangeFormatters.set(key, entry);
  }
  return entry;
};

const formatDateTimeRange = appointment => {
  const start = appointment.startsAt ? new Date(appointment.startsAt) : null;
  const end = appointment.endsAt ? new Date(appointment.endsAt) : null;

  if (!start || Number.isNaN(start.getTime())) {
    return '—';
  }

  const formatters = getSidebarRangeFormatters(locale.value);
  const dateLabel = formatters.date.format(start);
  const startTime = formatters.time.format(start);
  const endTime =
    end && !Number.isNaN(end.getTime()) ? formatters.time.format(end) : '';

  return endTime
    ? `${dateLabel}, ${startTime}–${endTime}`
    : `${dateLabel}, ${startTime}`;
};

const appointmentTitle = appointment =>
  appointment.title ||
  appointment.clientName ||
  appointment.serviceNameSnapshot ||
  t('SCHEDULING.CALENDAR.NO_SERVICE');

const appointmentMeta = appointment => {
  const serviceName =
    appointment.serviceNameSnapshot || t('SCHEDULING.CALENDAR.NO_SERVICE');
  return [
    formatDateTimeRange(appointment),
    serviceName,
    appointment.resourceName,
  ]
    .filter(Boolean)
    .join(' · ');
};

const appointmentSpecialistLabel = appointment =>
  appointment.resourceName ||
  appointmentResource(appointment)?.name ||
  t('SCHEDULING.GENERAL.NO_DATA');

const appointmentServiceLabel = appointment =>
  appointment.serviceNameSnapshot ||
  selectedServiceForForm(appointmentForms[appointmentKey(appointment)])?.name ||
  t('SCHEDULING.CALENDAR.NO_SERVICE');

const appointmentCabinetLabel = appointment => {
  const code =
    appointment?.customAttributes?.medelementCabinetCode ||
    appointment?.customAttributes?.medelement_cabinet_code ||
    appointment?.custom_attributes?.medelement_cabinet_code ||
    appointment?.custom_attributes?.medelementCabinetCode ||
    '';
  if (!code) return '';
  const cabinets = medelementCabinetsForResource(
    appointmentResource(appointment)
  );
  const match = cabinets.find(cabinet => String(cabinet.code) === String(code));
  return match
    ? [match.name, match.number].filter(Boolean).join(' · ') || match.code
    : String(code);
};

const appointmentMedelementMeta = appointment =>
  medelementAppointmentCardNote(appointment, t, {
    includeStatus: !providerBookingStatusKey(appointment),
    isMedelementResource: isMedelementAppointment(appointment),
  });

const loadReferences = () => {
  if (!referencesReadyPromise) {
    referencesReadyPromise = Promise.all([
      schedulingReferencesStore.loadResources(),
      schedulingReferencesStore.loadServices(),
    ]).catch(() => {
      // Keep appointments usable when optional references fail.
    });
  }
  return referencesReadyPromise;
};

const initializeSidebar = async () => {
  const context = captureSidebarContext();
  await loadReferences();
  if (!isCurrentSidebarContext(context)) return;
  const loaded = await loadAppointments();
  if (loaded && !restorePatientDraft()) {
    resetCreateForm();
  }
};

const applyPatientToCreateForm = () => {
  if (!patient.value) return;
  const contactNameParts = schedulingContactNameParts({
    firstName: patient.value?.first_name || patient.value?.firstName,
    fullName: contactName.value,
    lastName: patient.value?.last_name || patient.value?.lastName,
    middleName: patient.value?.middle_name || patient.value?.middleName,
  });
  createForm.clientBirthDate = patientBirthDate(patient.value);
  createForm.clientGender = patientGender(patient.value);
  createForm.clientIdentifier = contactIin.value;
  createForm.clientIdentifierInferred = Boolean(contactIin.value);
  createForm.clientFirstName = contactNameParts.firstName;
  createForm.clientLastName = contactNameParts.lastName;
  createForm.clientMiddleName = contactNameParts.middleName;
  createForm.clientName = contactName.value;
  createForm.clientNameStructured = true;
  createForm.clientPhone = contactPhone.value;
  createForm.patientContactId = selectedPatientCardId.value;
  createForm.patientContextContactId = selectedPatientContextId.value;
};

watch(
  () => [
    patient.value?.id,
    patient.value?.first_name,
    patient.value?.firstName,
    patient.value?.last_name,
    patient.value?.lastName,
    patient.value?.middle_name,
    patient.value?.middleName,
    patient.value?.full_name,
    patient.value?.fullName,
    patient.value?.name,
    patient.value?.identifier,
    patient.value?.birth_date,
    patient.value?.birthDate,
    patient.value?.gender,
    patient.value?.custom_attributes?.gender,
    patient.value?.custom_attributes?.birth_date,
    patient.value?.custom_attributes?.iin,
    patient.value?.customAttributes?.gender,
    patient.value?.customAttributes?.birthDate,
    patient.value?.customAttributes?.iin,
    patient.value?.phone,
    patient.value?.phone_number,
    patient.value?.phoneNumber,
  ],
  () => {
    applyPatientToCreateForm();
  }
);

onMounted(() => {
  initializeSidebar();
});

onBeforeUnmount(() => {
  rememberPatientDraft();
  cancelAllFormWindows();
  sidebarDisposed = true;
  loadRequestId += 1;
  providerReviewGeneration += 1;
  appointmentSaveRequestId += 1;
  createSaveRequestId += 1;
  appointmentCancellationRequestId += 1;
  patientActionRequestId.value += 1;
  providerCommandsStore.ui.operationId += 1;
  providerCommandsStore.ui.isExecuting = false;
  providerCommandsStore.ui.error = null;
});

const sidebarContextSignature = computed(() =>
  JSON.stringify([
    accountId.value,
    props.currentChat?.id ?? null,
    contactId.value ?? null,
    sidebarLookupConversationIds.value,
    selectedPatientContextId.value ?? null,
    props.patientContextKey ?? null,
    patientContextReady.value,
    Boolean(props.patientContextEnabled),
  ])
);

watch(
  sidebarContextSignature,
  async () => {
    const keepCreating = preserveCreatingOnPatientSwitch && isCreating.value;
    preserveCreatingOnPatientSwitch = false;
    rememberPatientDraft();
    cancelAllFormWindows();
    activeDraftKey = currentDraftKey.value;
    providerReviewGeneration += 1;
    appointmentSaveRequestId += 1;
    createSaveRequestId += 1;
    appointmentCancellationRequestId += 1;
    Object.keys(cancellationReviews).forEach(
      key => delete cancellationReviews[key]
    );
    checkingAppointmentKey.value = '';
    resolvingCancellationKey.value = '';
    savingAppointmentKey.value = '';
    cancellingAppointmentKey.value = '';
    isSavingCreate.value = false;
    patientActionRequestId.value += 1;
    patientActionBusyKey.value = '';
    Object.keys(patientActions).forEach(key => delete patientActions[key]);
    Object.keys(availabilityByForm).forEach(
      key => delete availabilityByForm[key]
    );
    providerCommandsStore.ui.operationId += 1;
    providerCommandsStore.ui.isExecuting = false;
    providerCommandsStore.ui.error = null;
    isCreating.value = keepCreating;
    appointments.value = [];
    setAppointmentForms();
    openAppointmentKeys.value = keepCreating ? [NEW_APPOINTMENT_KEY] : [];
    editingAppointmentKeys.value = [];
    resetCreateForm();
    const context = captureSidebarContext();
    await loadReferences();
    if (!isCurrentSidebarContext(context)) return;
    const loaded = await loadAppointments();
    if (loaded && !restorePatientDraft()) {
      resetCreateForm();
      if (keepCreating) {
        isCreating.value = true;
        if (!openAppointmentKeys.value.includes(NEW_APPOINTMENT_KEY)) {
          openAppointmentKeys.value = [
            NEW_APPOINTMENT_KEY,
            ...openAppointmentKeys.value,
          ];
        }
        loadFormWindows(createForm);
      }
    }
  },
  { flush: 'sync' }
);
const toggleClientFields = key => {
  expandedClientForms[key] = !expandedClientForms[key];
};
const startAnotherPatient = (form, key) => {
  if (!form) return;
  form.clientFirstName = '';
  form.clientLastName = '';
  form.clientMiddleName = '';
  form.clientName = '';
  form.clientNameStructured = true;
  form.clientIdentifier = '';
  form.clientIdentifierInferred = false;
  form.clientBirthDate = '';
  form.clientGender = '';
  form.patientContactId = null;
  anotherPatientForms[key] = true;
  expandedClientForms[key] = true;
};
const familyPatientChips = computed(() => {
  const list = patientContextEntry.value?.patients || [];
  if (list.length <= 1) return [];
  return list.map(item => ({
    value: item.id,
    label: [
      patientDisplayName(item),
      patientAgeLabel(item, t, locale?.value || 'ru'),
    ]
      .filter(Boolean)
      .join(', '),
  }));
});
const isFamilyPatientSelected = option =>
  !anotherPatientForms[NEW_APPOINTMENT_KEY] &&
  Number(option?.value) ===
    Number(
      patientContextEntry.value?.selectedId ?? selectedPatientContextId.value
    );
const selectFamilyPatientChip = id => {
  if (!props.patientContextEnabled || !props.patientContextKey) return;
  delete expandedClientForms[NEW_APPOINTMENT_KEY];
  delete anotherPatientForms[NEW_APPOINTMENT_KEY];
  const wasSameSelection =
    Number(id) ===
    Number(
      patientContextEntry.value?.selectedId ?? selectedPatientContextId.value
    );
  preserveCreatingOnPatientSwitch = !wasSameSelection && isCreating.value;
  patientContextStore.select(props.patientContextKey, id);
  if (wasSameSelection) {
    applyPatientToCreateForm();
  }
};
const patientSummaryText = form => {
  const name =
    fullPatientName(form) ||
    String(form?.clientName || '').trim() ||
    t('SCHEDULING.PATIENT_CONTEXT.SELECT_PATIENT');
  const source = {
    birth_date: form?.clientBirthDate,
    identifier: form?.clientIdentifier,
  };
  const age = patientAgeLabel(source, t, locale?.value || 'ru');
  const iin = maskedPatientIin(source);
  return [name, age || iin, form?.clientPhone].filter(Boolean).join(' · ');
};
const isClientFieldsOpen = (form, key) =>
  Boolean(
    expandedClientForms[key] ||
      !form?.clientFirstName?.trim() ||
      medelementLastNameError(form) ||
      medelementMiddleNameError(form) ||
      medelementBirthDateError(form) ||
      medelementPhoneError(form) ||
      medelementIinError(form)
  );
</script>

<template>
  <div class="flex h-full min-w-0 flex-1 flex-col">
    <SidebarActionsHeader
      :title="$t('SCHEDULING.DIALOGS.PANEL_TITLE')"
      :buttons="headerButtons"
      @click="handleHeaderAction"
      @close="emit('close')"
    />
    <slot name="after-header" />

    <div
      ref="scrollContainer"
      class="flex min-h-0 min-w-0 flex-1 flex-col overflow-y-auto overflow-x-hidden onelink-scrollbar pb-5"
    >
      <div v-if="ui.isLoading" class="flex justify-center py-12">
        <Spinner class="!h-8 !w-8" />
      </div>

      <SchedulingErrorState
        v-else-if="ui.error"
        class="m-3"
        :title="$t('SCHEDULING.DIALOGS.ERROR')"
        @retry="loadAppointments"
      />

      <div
        v-else-if="!appointments.length && !isCreating"
        class="flex flex-col items-start gap-3 px-4 py-6 text-sm text-n-slate-11"
        data-testid="scheduling-empty-appointments-state"
      >
        <p class="m-0">{{ $t('SCHEDULING.DIALOGS.EMPTY') }}</p>
        <Button
          v-if="patientContextReady"
          size="sm"
          color="blue"
          icon="i-lucide-plus"
          data-testid="scheduling-empty-create-appointment"
          :label="$t('SCHEDULING.DIALOGS.NEW_APPOINTMENT')"
          @click="startCreateAppointment"
        />
      </div>

      <div v-else class="border-t border-n-weak">
        <section
          v-if="isCreating"
          :key="NEW_APPOINTMENT_KEY"
          class="border-b border-n-weak bg-n-solid-1"
        >
          <div
            class="flex min-w-0 items-center justify-between gap-2 px-3 py-2.5"
          >
            <button
              type="button"
              class="flex min-w-0 flex-1 items-start gap-2 p-0 text-left hover:opacity-80 rtl:text-right"
              @click="cancelCreateAppointment"
            >
              <span
                class="i-lucide-calendar-plus mt-0.5 size-4 shrink-0 text-n-slate-11"
              />
              <span class="min-w-0">
                <span
                  class="block truncate text-sm font-medium text-n-slate-12"
                >
                  {{ $t('SCHEDULING.CALENDAR.NEW_APPOINTMENT') }}
                </span>
                <span class="block truncate text-xs leading-5 text-n-slate-11">
                  {{
                    $t('SCHEDULING.APPOINTMENT_FORM.APPOINTMENT_DESCRIPTION')
                  }}
                </span>
              </span>
            </button>
            <Button
              size="xs"
              color="slate"
              variant="faded"
              icon="i-lucide-x"
              data-testid="scheduling-header-cancel-create-appointment"
              :label="$t('SCHEDULING.GENERAL.CANCEL')"
              @click="cancelCreateAppointment"
            />
          </div>

          <div class="border-t border-n-weak px-4 py-3">
            <div class="grid gap-3">
              <div class="scheduling-appointment-drawer-form">
                <div
                  class="scheduling-appointment-drawer-section scheduling-appointment-drawer-section--top"
                >
                  <div class="scheduling-appointment-drawer-row">
                    <label
                      class="scheduling-appointment-drawer-label"
                      for="scheduling-conversation-appointment-status"
                    >
                      {{ $t('SCHEDULING.APPOINTMENT_FORM.STATUS') }}
                    </label>
                    <SchedulingSelectField
                      id="scheduling-conversation-appointment-status"
                      class="scheduling-appointment-drawer-control scheduling-appointment-drawer-select-control"
                      :aria-label="$t('SCHEDULING.APPOINTMENT_FORM.STATUS')"
                      :model-value="createForm.status"
                      :options="statusOptions"
                      :placeholder="$t('SCHEDULING.APPOINTMENT_FORM.STATUS')"
                      dropdown-placement="auto"
                      @update:model-value="createForm.status = $event"
                    />
                  </div>

                  <div
                    class="grid min-w-0 gap-1.5 rounded-lg border border-n-weak bg-n-alpha-1 px-2.5 py-1.5"
                    data-testid="appointment-patient-summary-bar"
                  >
                    <div
                      v-if="familyPatientChips.length"
                      class="grid min-w-0 grid-cols-2 gap-1"
                      data-testid="appointment-patient-chips"
                    >
                      <button
                        v-for="option in familyPatientChips"
                        :key="option.value"
                        type="button"
                        :aria-pressed="isFamilyPatientSelected(option)"
                        :title="option.label"
                        class="inline-flex min-w-0 items-center gap-1.5 rounded-md border px-2 py-1 text-start text-xs transition-colors duration-150 focus-visible:outline focus-visible:outline-2 focus-visible:outline-n-brand"
                        :class="
                          isFamilyPatientSelected(option)
                            ? 'border-n-teal-7 bg-n-teal-3 font-medium text-n-teal-11'
                            : 'border-n-weak bg-n-solid-1 text-n-slate-12 hover:border-n-slate-6 hover:bg-n-alpha-2'
                        "
                        @click="selectFamilyPatientChip(option.value)"
                      >
                        <span
                          class="size-3 shrink-0"
                          :class="
                            isFamilyPatientSelected(option)
                              ? 'i-lucide-check text-n-teal-11'
                              : 'i-lucide-user text-n-slate-10'
                          "
                          aria-hidden="true"
                        />
                        <span class="min-w-0 flex-1 truncate">
                          {{ option.label }}
                        </span>
                      </button>
                    </div>
                    <div
                      class="flex min-w-0 items-center justify-between gap-2"
                    >
                      <div
                        class="flex min-w-0 flex-1 items-center gap-1.5 text-xs"
                        :title="patientSummaryText(createForm)"
                      >
                        <span
                          class="i-lucide-user-round size-3.5 shrink-0 text-n-slate-10"
                        />
                        <span
                          class="truncate font-medium text-n-slate-12"
                          data-testid="appointment-patient-summary-text"
                        >
                          {{ patientSummaryText(createForm) }}
                        </span>
                      </div>
                      <div class="flex shrink-0 items-center gap-1">
                        <button
                          type="button"
                          class="inline-flex size-6 items-center justify-center rounded-md text-xs text-n-slate-11 hover:bg-n-alpha-2 hover:text-n-slate-12"
                          :title="$t('SCHEDULING.GENERAL.EDIT')"
                          :aria-label="$t('SCHEDULING.GENERAL.EDIT')"
                          data-testid="toggle-create-client-fields"
                          @click="toggleClientFields(NEW_APPOINTMENT_KEY)"
                        >
                          <span
                            class="i-lucide-pencil size-3.5"
                            aria-hidden="true"
                          />
                        </button>
                        <button
                          type="button"
                          class="inline-flex items-center rounded-md px-1.5 py-0.5 text-xs font-medium text-n-blue-11 hover:bg-n-alpha-2"
                          data-testid="create-another-patient-button"
                          @click="
                            startAnotherPatient(createForm, NEW_APPOINTMENT_KEY)
                          "
                        >
                          {{ $t('SCHEDULING.PATIENT_CONTEXT.ANOTHER_PATIENT') }}
                        </button>
                      </div>
                    </div>
                  </div>

                  <div
                    v-show="isClientFieldsOpen(createForm, NEW_APPOINTMENT_KEY)"
                    class="grid gap-2.5 rounded-lg border border-n-weak bg-n-alpha-1/40 p-2.5"
                  >
                    <div class="scheduling-appointment-drawer-row">
                      <label
                        class="scheduling-appointment-drawer-label"
                        for="scheduling-conversation-appointment-client-first-name"
                      >
                        {{
                          $t('SCHEDULING.APPOINTMENT_FORM.CLIENT_FIRST_NAME')
                        }}
                      </label>
                      <Input
                        id="scheduling-conversation-appointment-client-first-name"
                        class="scheduling-appointment-drawer-control"
                        custom-input-class="!rounded-md !bg-n-alpha-black2"
                        :aria-label="
                          $t('SCHEDULING.APPOINTMENT_FORM.CLIENT_FIRST_NAME')
                        "
                        :model-value="createForm.clientFirstName"
                        size="sm"
                        @update:model-value="
                          updatePatientNamePart(
                            createForm,
                            'clientFirstName',
                            $event
                          )
                        "
                      />
                    </div>

                    <div class="scheduling-appointment-drawer-row">
                      <label
                        class="scheduling-appointment-drawer-label"
                        for="scheduling-conversation-appointment-client-last-name"
                      >
                        {{ $t('SCHEDULING.APPOINTMENT_FORM.CLIENT_LAST_NAME') }}
                      </label>
                      <Input
                        id="scheduling-conversation-appointment-client-last-name"
                        class="scheduling-appointment-drawer-control"
                        custom-input-class="!rounded-md !bg-n-alpha-black2"
                        :aria-label="
                          $t('SCHEDULING.APPOINTMENT_FORM.CLIENT_LAST_NAME')
                        "
                        :model-value="createForm.clientLastName"
                        :message="medelementLastNameError(createForm)"
                        :message-type="
                          medelementLastNameError(createForm) ? 'error' : 'info'
                        "
                        size="sm"
                        @update:model-value="
                          updatePatientNamePart(
                            createForm,
                            'clientLastName',
                            $event
                          )
                        "
                      />
                    </div>

                    <div class="scheduling-appointment-drawer-row">
                      <label
                        class="scheduling-appointment-drawer-label"
                        for="scheduling-conversation-appointment-client-middle-name"
                      >
                        {{
                          $t('SCHEDULING.APPOINTMENT_FORM.CLIENT_MIDDLE_NAME')
                        }}
                      </label>
                      <Input
                        id="scheduling-conversation-appointment-client-middle-name"
                        class="scheduling-appointment-drawer-control"
                        custom-input-class="!rounded-md !bg-n-alpha-black2"
                        :aria-label="
                          $t('SCHEDULING.APPOINTMENT_FORM.CLIENT_MIDDLE_NAME')
                        "
                        :model-value="createForm.clientMiddleName"
                        :message="medelementMiddleNameError(createForm)"
                        :message-type="
                          medelementMiddleNameError(createForm)
                            ? 'error'
                            : 'info'
                        "
                        size="sm"
                        @update:model-value="
                          updatePatientNamePart(
                            createForm,
                            'clientMiddleName',
                            $event
                          )
                        "
                      />
                    </div>

                    <div class="scheduling-appointment-drawer-row">
                      <label
                        class="scheduling-appointment-drawer-label"
                        for="scheduling-conversation-appointment-client-phone"
                      >
                        {{ $t('SCHEDULING.APPOINTMENT_FORM.CLIENT_PHONE') }}
                      </label>
                      <Input
                        id="scheduling-conversation-appointment-client-phone"
                        class="scheduling-appointment-drawer-control"
                        custom-input-class="!rounded-md !bg-n-alpha-black2"
                        :aria-label="
                          $t('SCHEDULING.APPOINTMENT_FORM.CLIENT_PHONE')
                        "
                        :model-value="createForm.clientPhone"
                        :message="medelementPhoneError(createForm)"
                        :message-type="
                          medelementPhoneError(createForm) ? 'error' : 'info'
                        "
                        size="sm"
                        @update:model-value="
                          updatePatientPhone(createForm, $event)
                        "
                      />
                    </div>

                    <div
                      v-if="isMedelementResource(selectedCreateResource)"
                      class="scheduling-appointment-drawer-row"
                    >
                      <label
                        class="scheduling-appointment-drawer-label"
                        for="scheduling-conversation-appointment-client-iin"
                      >
                        {{ $t('SCHEDULING.CONTACT.IIN') }}
                      </label>
                      <Input
                        id="scheduling-conversation-appointment-client-iin"
                        class="scheduling-appointment-drawer-control"
                        custom-input-class="!rounded-md !bg-n-alpha-black2"
                        :aria-label="$t('SCHEDULING.CONTACT.IIN')"
                        :model-value="createForm.clientIdentifier"
                        :message="medelementIinError(createForm)"
                        :message-type="
                          medelementIinError(createForm) ? 'error' : 'info'
                        "
                        inputmode="numeric"
                        autocomplete="off"
                        size="sm"
                        @update:model-value="
                          updatePatientIin(createForm, $event)
                        "
                      />
                    </div>
                  </div>

                  <div class="scheduling-appointment-drawer-row">
                    <label
                      class="scheduling-appointment-drawer-label"
                      for="scheduling-conversation-appointment-resource"
                    >
                      {{ $t('SCHEDULING.APPOINTMENT_FORM.RESOURCE') }}
                    </label>
                    <SchedulingSelectField
                      id="scheduling-conversation-appointment-resource"
                      class="scheduling-appointment-drawer-control scheduling-appointment-drawer-select-control"
                      :aria-label="$t('SCHEDULING.APPOINTMENT_FORM.RESOURCE')"
                      :model-value="createForm.resourceId"
                      :options="resourceOptions"
                      :placeholder="$t('SCHEDULING.APPOINTMENT_FORM.RESOURCE')"
                      :empty-state="$t('SCHEDULING.CALENDAR.NO_RESOURCES')"
                      dropdown-placement="auto"
                      @update:model-value="handleCreateResourceChange"
                    />
                  </div>

                  <div
                    v-if="isMedelementResource(selectedCreateResource)"
                    class="scheduling-appointment-drawer-row"
                  >
                    <label
                      class="scheduling-appointment-drawer-label"
                      for="scheduling-conversation-appointment-medelement-cabinet"
                    >
                      {{ $t('SCHEDULING.MEDELEMENT.CABINET') }}
                    </label>
                    <SchedulingSelectField
                      id="scheduling-conversation-appointment-medelement-cabinet"
                      class="scheduling-appointment-drawer-control scheduling-appointment-drawer-select-control"
                      :aria-label="$t('SCHEDULING.MEDELEMENT.CABINET')"
                      :model-value="createForm.medelementCabinetCode"
                      :options="medelementCabinetOptions"
                      :placeholder="$t('SCHEDULING.MEDELEMENT.CABINET')"
                      :message="medelementCabinetError(createForm)"
                      :message-type="
                        medelementCabinetError(createForm) ? 'error' : 'info'
                      "
                      dropdown-placement="auto"
                      @update:model-value="changeCabinet(createForm, $event)"
                    />
                  </div>

                  <div class="scheduling-appointment-drawer-row">
                    <label
                      class="scheduling-appointment-drawer-label"
                      for="scheduling-conversation-appointment-service"
                    >
                      {{ $t('SCHEDULING.APPOINTMENT_FORM.SERVICE') }}
                    </label>
                    <SchedulingSelectField
                      v-if="hasServiceOptionsForForm(createForm)"
                      id="scheduling-conversation-appointment-service"
                      class="scheduling-appointment-drawer-control scheduling-appointment-drawer-select-control"
                      :aria-label="$t('SCHEDULING.APPOINTMENT_FORM.SERVICE')"
                      :model-value="createForm.serviceId"
                      :options="serviceOptionsForForm(createForm)"
                      :placeholder="$t('SCHEDULING.APPOINTMENT_FORM.SERVICE')"
                      :empty-state="
                        $t('SCHEDULING.APPOINTMENT_FORM.SERVICE_EMPTY')
                      "
                      dropdown-placement="auto"
                      wrap-label
                      clamp-selected-label
                      @update:model-value="handleCreateServiceChange"
                    />
                    <Input
                      v-else-if="!isMedelementResource(selectedCreateResource)"
                      id="scheduling-conversation-appointment-service"
                      class="scheduling-appointment-drawer-control"
                      custom-input-class="!rounded-md !bg-n-alpha-black2"
                      :aria-label="$t('SCHEDULING.APPOINTMENT_FORM.SERVICE')"
                      :model-value="createForm.serviceNameSnapshot"
                      :placeholder="$t('SCHEDULING.APPOINTMENT_FORM.SERVICE')"
                      size="sm"
                      @update:model-value="
                        createForm.serviceNameSnapshot = $event
                      "
                    />
                    <p v-else class="mt-1 mb-0 text-xs text-n-slate-10">
                      {{ $t('SCHEDULING.MEDELEMENT.NO_SPECIALIST_SERVICES') }}
                    </p>
                  </div>

                  <SchedulingAppointmentTimeFields
                    v-model:starts-at="createForm.startsAt"
                    v-model:ends-at="createForm.endsAt"
                    v-model:duration-min="createForm.durationMin"
                    id-prefix="scheduling-conversation-appointment"
                    :disabled="isSavingCreate"
                    @change="manualTimeChanged(createForm, $event)"
                  />
                  <AppointmentDealSelector
                    v-model="createForm.dealSelection"
                    :communication-contact-id="contactId"
                    :conversation-display-id="createConversationDisplayId"
                    :source-deal-id="sourceDealId"
                    :disabled="isSavingCreate"
                  />

                  <SchedulingAvailabilityPicker
                    :date="createForm.availabilityDate"
                    :state="availabilityForForm(createForm).state"
                    :windows="availabilityForForm(createForm).windows"
                    :nearest-state="
                      availabilityForForm(createForm).nearestState
                    "
                    :nearest-date="availabilityForForm(createForm).nearestDate"
                    :empty-date="availabilityForForm(createForm).emptyDate"
                    :search-through="
                      availabilityForForm(createForm).searchThrough
                    "
                    :selected-starts-at="createForm.selectedWindowStartsAt"
                    @update:date="changePickerDate(createForm, $event)"
                    @show-nearest="showNearestFormWindows(createForm)"
                    @select="selectWindow(createForm, $event)"
                  />

                  <div class="scheduling-appointment-drawer-row">
                    <label
                      class="scheduling-appointment-drawer-label"
                      for="scheduling-conversation-appointment-service-amount"
                    >
                      {{ $t('SCHEDULING.APPOINTMENT_FORM.SERVICE_AMOUNT') }}
                    </label>
                    <Input
                      id="scheduling-conversation-appointment-service-amount"
                      class="scheduling-appointment-drawer-control"
                      custom-input-class="!rounded-md !bg-n-alpha-black2"
                      inputmode="numeric"
                      min="0"
                      step="1"
                      type="number"
                      :aria-label="
                        $t('SCHEDULING.APPOINTMENT_FORM.SERVICE_AMOUNT')
                      "
                      :model-value="createForm.serviceAmount"
                      size="sm"
                      @update:model-value="createForm.serviceAmount = $event"
                    />
                  </div>
                </div>
              </div>

              <div class="flex items-center justify-end gap-2">
                <Button
                  size="sm"
                  color="slate"
                  variant="faded"
                  data-testid="scheduling-cancel-create-appointment"
                  :label="$t('SCHEDULING.GENERAL.CANCEL')"
                  @click="cancelCreateAppointment"
                />
                <Button
                  size="sm"
                  color="blue"
                  :is-loading="isSavingCreate"
                  :disabled="isCreateFormInvalid"
                  :label="$t('SCHEDULING.GENERAL.CREATE')"
                  @click="saveCreateAppointment"
                />
              </div>
            </div>
          </div>
        </section>
        <section
          v-for="appointment in appointments"
          :key="appointment.id"
          class="border-b border-n-weak bg-n-solid-1"
        >
          <button
            type="button"
            class="flex w-full p-0 text-left rtl:text-right"
            :class="{
              'hover:bg-n-alpha-1': !isAppointmentProviderOwned(appointment),
            }"
            :disabled="isAppointmentProviderOwned(appointment)"
            @click="toggleAppointment(appointment)"
          >
            <span
              class="flex min-w-0 flex-1 items-start justify-between gap-3 px-3 py-2.5"
            >
              <span class="flex min-w-0 items-start gap-2">
                <span
                  class="mt-0.5 size-4 shrink-0"
                  :class="[
                    statusIcon(appointment),
                    statusIconClass(appointment),
                  ]"
                />
                <span class="min-w-0">
                  <span
                    class="block truncate text-sm font-medium text-n-slate-12"
                  >
                    {{ appointmentTitle(appointment) }}
                  </span>
                  <span
                    class="block break-words text-xs leading-5 text-n-slate-11"
                  >
                    {{ appointmentMeta(appointment) }}
                  </span>
                  <span
                    v-if="providerBookingStatusKey(appointment)"
                    class="block text-xs font-medium leading-5"
                    :class="
                      providerBookingNeedsReview(appointment)
                        ? 'text-n-ruby-11'
                        : 'text-n-slate-11'
                    "
                  >
                    {{ providerBookingStatusMessage(appointment, $t) }}
                  </span>
                  <span
                    v-if="appointmentMedelementMeta(appointment)"
                    class="block break-words text-xs leading-4 text-n-slate-11"
                    :data-testid="`appointment-medelement-meta-${appointment.id}`"
                  >
                    {{ appointmentMedelementMeta(appointment) }}
                  </span>
                </span>
              </span>
              <span
                v-if="!isAppointmentProviderOwned(appointment)"
                class="i-lucide-chevron-down mt-0.5 size-4 shrink-0 text-n-slate-10 transition-transform"
                :class="{ 'rotate-180': isAppointmentOpen(appointment) }"
              />
            </span>
          </button>

          <RouterLink
            v-if="
              appointment.patientContactId &&
              appointment.patientContactId !== appointment.contactId
            "
            class="mx-3 mb-2.5 block text-xs text-n-blue-11"
            :to="{
              name: 'contacts_edit',
              params: {
                accountId: route.params.accountId,
                contactId: appointment.patientContactId,
              },
            }"
            data-testid="appointment-patient-card"
          >
            {{
              $t('SCHEDULING.APPOINTMENT_FORM.PATIENT_CARD_LINK', {
                patientName:
                  appointment.patientContactName || appointment.clientName,
                contactId: appointment.patientContactId,
              })
            }}
          </RouterLink>

          <p
            v-if="appointmentCrmLinkWarningMessage(appointment, $t)"
            class="mx-3 mb-3 text-xs leading-5 text-n-amber-11"
            role="status"
            :data-testid="`appointment-crm-link-result-${appointment.id}`"
          >
            {{ appointmentCrmLinkWarningMessage(appointment, $t) }}
          </p>

          <div
            v-if="patientActions[appointmentKey(appointment)]"
            class="mx-3 mb-3 rounded-md border border-n-weak bg-n-alpha-1 p-3"
            role="status"
            :data-testid="`provider-patient-action-${appointment.id}`"
          >
            <p class="text-sm font-medium text-n-slate-12">
              {{
                patientActionTitle(patientActions[appointmentKey(appointment)])
              }}
            </p>
            <p
              v-if="
                patientActionDescription(
                  patientActions[appointmentKey(appointment)]
                )
              "
              class="mt-1 text-xs leading-5 text-n-slate-11"
            >
              {{
                patientActionDescription(
                  patientActions[appointmentKey(appointment)]
                )
              }}
            </p>
            <p
              v-if="patientActions[appointmentKey(appointment)].error"
              class="mt-1 text-xs leading-5 text-n-ruby-11"
            >
              {{ patientActions[appointmentKey(appointment)].error }}
            </p>
            <div
              v-if="
                providerCommandRequiresPatientSelection(
                  patientActions[appointmentKey(appointment)].command
                )
              "
              class="mt-2 flex flex-col gap-2"
            >
              <Spinner
                v-if="
                  patientActions[appointmentKey(appointment)].loadingCandidates
                "
                class="!h-4 !w-4"
              />
              <button
                v-for="candidate in patientActions[appointmentKey(appointment)]
                  .candidates"
                :key="candidate.token"
                type="button"
                class="flex flex-col items-start gap-1 rounded-md border p-2 text-start"
                :class="
                  patientActions[appointmentKey(appointment)]
                    .selectedPatientToken === candidate.token
                    ? 'border-n-brand bg-n-brand/10'
                    : 'border-n-weak hover:border-n-strong'
                "
                :aria-pressed="
                  patientActions[appointmentKey(appointment)]
                    .selectedPatientToken === candidate.token
                "
                :data-testid="`patient-candidate-${appointment.id}-${candidate.token}`"
                @click="selectPatientCandidate(appointment, candidate.token)"
              >
                <span class="text-sm font-medium text-n-slate-12">
                  {{
                    [candidate.name, candidate.middlename]
                      .filter(Boolean)
                      .join(' ')
                  }}
                </span>
                <span class="text-xs text-n-slate-11">
                  {{
                    [
                      candidate.birthday,
                      candidate.iinMasked,
                      candidate.phoneMasked,
                    ]
                      .filter(Boolean)
                      .join(' · ')
                  }}
                </span>
              </button>
            </div>
            <div
              v-if="
                showCancelPatientAction(
                  patientActions[appointmentKey(appointment)]
                ) ||
                patientActionButtonLabel(
                  patientActions[appointmentKey(appointment)]
                )
              "
              class="mt-3 flex flex-wrap justify-end gap-2"
            >
              <Button
                v-if="
                  showCancelPatientAction(
                    patientActions[appointmentKey(appointment)]
                  )
                "
                size="sm"
                slate
                faded
                :disabled="
                  !canCancelPatientAction(
                    patientActions[appointmentKey(appointment)]
                  )
                "
                :label="$t('SCHEDULING.MEDELEMENT.CANCEL_COMMAND')"
                :data-testid="`cancel-provider-patient-action-${appointment.id}`"
                @click="cancelPatientAction(appointment)"
              />
              <Button
                v-if="
                  patientActionButtonLabel(
                    patientActions[appointmentKey(appointment)]
                  )
                "
                size="sm"
                color="blue"
                :is-loading="
                  patientActionBusyKey === appointmentKey(appointment)
                "
                :disabled="
                  !canContinuePatientAction(
                    patientActions[appointmentKey(appointment)]
                  )
                "
                :label="
                  patientActionButtonLabel(
                    patientActions[appointmentKey(appointment)]
                  )
                "
                :data-testid="`continue-provider-patient-action-${appointment.id}`"
                @click="continuePatientAction(appointment)"
              />
            </div>
          </div>

          <div
            v-if="
              !isAppointmentProviderOwned(appointment) &&
              (providerBookingNeedsReview(appointment) ||
                (isMedelementAppointment(appointment) &&
                  isPatientActionPendingOnAppointment(appointment)))
            "
            class="flex justify-end px-3 pb-2.5"
          >
            <Button
              size="sm"
              slate
              faded
              :is-loading="
                checkingAppointmentKey === appointmentKey(appointment)
              "
              :disabled="
                Boolean(resolvingCancellationKey) ||
                patientActionBusyKey === appointmentKey(appointment) ||
                savingAppointmentKey === appointmentKey(appointment) ||
                cancellingAppointmentKey === appointmentKey(appointment)
              "
              :label="$t('SCHEDULING.APPOINTMENT_FORM.CHECK_PROVIDER_BOOKING')"
              @click="checkProviderBooking(appointment)"
            />
          </div>

          <div
            v-if="cancellationReviews[appointmentKey(appointment)]"
            class="mx-3 mb-3 rounded-md border border-n-weak bg-n-alpha-1 p-3"
            role="status"
          >
            <p class="mb-2 text-xs leading-5 text-n-slate-12">
              {{
                $t(
                  'SCHEDULING.APPOINTMENT_FORM.MANUAL_CANCELLATION_INSTRUCTIONS',
                  {
                    code: cancellationReviews[appointmentKey(appointment)]
                      .receptionCode,
                  }
                )
              }}
            </p>
            <div class="flex flex-wrap justify-end gap-2">
              <Button
                v-if="appointment.status !== 'cancelled'"
                size="sm"
                slate
                faded
                :disabled="Boolean(resolvingCancellationKey)"
                :is-loading="
                  checkingAppointmentKey === appointmentKey(appointment)
                "
                :label="
                  $t('SCHEDULING.APPOINTMENT_FORM.CHECK_PROVIDER_BOOKING')
                "
                @click="checkReviewedBooking(appointment)"
              />
              <Button
                size="sm"
                color="blue"
                :disabled="Boolean(checkingAppointmentKey)"
                :is-loading="
                  resolvingCancellationKey === appointmentKey(appointment)
                "
                :label="
                  $t('SCHEDULING.APPOINTMENT_FORM.VERIFY_MANUAL_CANCELLATION')
                "
                @click="resolveManualCancellation(appointment)"
              />
            </div>
          </div>

          <div
            v-if="isAppointmentProviderOwned(appointment)"
            class="flex flex-col items-end gap-1 px-3 pb-2.5"
          >
            <div class="flex flex-wrap items-center justify-end gap-2">
              <Button
                v-if="appointment.id"
                size="sm"
                slate
                faded
                icon="i-lucide-external-link"
                :data-testid="`open-appointment-page-${appointment.id}`"
                :label="$t('SCHEDULING.APPOINTMENT_PAGE.OPEN_PAGE')"
                @click="openAppointmentPage(appointment)"
              />
              <Button
                v-if="
                  appointment.status !== 'cancelled' &&
                  !isProviderCancellationPending(appointment)
                "
                size="sm"
                slate
                faded
                :is-loading="
                  cancellingAppointmentKey === appointmentKey(appointment)
                "
                :disabled="
                  patientActionBusyKey === appointmentKey(appointment) ||
                  savingAppointmentKey === appointmentKey(appointment)
                "
                :label="$t('SCHEDULING.APPOINTMENT_FORM.CANCEL_APPOINTMENT')"
                @click="cancelAppointment(appointment)"
              />
            </div>
            <span
              v-if="
                appointment.status !== 'cancelled' &&
                !isProviderCancellationPending(appointment) &&
                isMedelementCancellationLocalOnly(appointment)
              "
              class="text-xs leading-5 text-n-slate-11 text-end"
            >
              {{ $t('SCHEDULING.MEDELEMENT.LOCAL_CANCEL_HINT') }}
            </span>
          </div>

          <div
            v-if="isAppointmentOpen(appointment)"
            class="border-t border-n-weak px-4 py-3"
          >
            <div
              v-if="!isAppointmentEditing(appointment)"
              class="grid gap-3"
              :data-testid="`appointment-compact-summary-${appointment.id}`"
            >
              <dl class="m-0 grid gap-1.5 text-xs">
                <div class="flex items-start justify-between gap-2">
                  <dt class="text-n-slate-11">
                    {{ $t('SCHEDULING.APPOINTMENT_FORM.STATUS') }}
                  </dt>
                  <dd class="m-0 text-right font-medium text-n-slate-12">
                    {{
                      appointmentStatusLabels[appointment.status] ||
                      appointment.status
                    }}
                  </dd>
                </div>
                <div class="flex items-start justify-between gap-2">
                  <dt class="text-n-slate-11">
                    {{ $t('SCHEDULING.DIALOGS.DATE_TIME') }}
                  </dt>
                  <dd class="m-0 text-right font-medium text-n-slate-12">
                    {{ formatDateTimeRange(appointment) }}
                  </dd>
                </div>
                <div class="flex items-start justify-between gap-2">
                  <dt class="text-n-slate-11">
                    {{ $t('SCHEDULING.APPOINTMENT_FORM.RESOURCE') }}
                  </dt>
                  <dd class="m-0 text-right font-medium text-n-slate-12">
                    {{ appointmentSpecialistLabel(appointment) }}
                  </dd>
                </div>
                <div
                  v-if="appointmentCabinetLabel(appointment)"
                  class="flex items-start justify-between gap-2"
                >
                  <dt class="text-n-slate-11">
                    {{ $t('SCHEDULING.MEDELEMENT.CABINET') }}
                  </dt>
                  <dd class="m-0 text-right font-medium text-n-slate-12">
                    {{ appointmentCabinetLabel(appointment) }}
                  </dd>
                </div>
                <div class="flex items-start justify-between gap-2">
                  <dt class="text-n-slate-11">
                    {{ $t('SCHEDULING.APPOINTMENT_FORM.SERVICE') }}
                  </dt>
                  <dd class="m-0 text-right font-medium text-n-slate-12">
                    {{ appointmentServiceLabel(appointment) }}
                  </dd>
                </div>
                <div
                  v-if="
                    appointment.serviceAmount !== null &&
                    appointment.serviceAmount !== undefined &&
                    String(appointment.serviceAmount) !== ''
                  "
                  class="flex items-start justify-between gap-2"
                >
                  <dt class="text-n-slate-11">
                    {{ $t('SCHEDULING.APPOINTMENT_FORM.SERVICE_AMOUNT') }}
                  </dt>
                  <dd class="m-0 text-right font-medium text-n-slate-12">
                    {{ appointment.serviceAmount }}
                  </dd>
                </div>
                <div
                  v-if="appointment.clientName"
                  class="flex items-start justify-between gap-2"
                >
                  <dt class="text-n-slate-11">
                    {{ $t('SCHEDULING.DIALOGS.CLIENT') }}
                  </dt>
                  <dd class="m-0 text-right font-medium text-n-slate-12">
                    {{ appointment.clientName }}
                  </dd>
                </div>
                <div
                  v-if="appointment.clientPhone"
                  class="flex items-start justify-between gap-2"
                >
                  <dt class="text-n-slate-11">
                    {{ $t('SCHEDULING.APPOINTMENT_FORM.CLIENT_PHONE') }}
                  </dt>
                  <dd class="m-0 text-right font-medium text-n-slate-12">
                    {{ appointment.clientPhone }}
                  </dd>
                </div>
                <div
                  v-if="appointment.clientIdentifier"
                  class="flex items-start justify-between gap-2"
                >
                  <dt class="text-n-slate-11">
                    {{ $t('SCHEDULING.CONTACT.IIN') }}
                  </dt>
                  <dd class="m-0 text-right font-medium text-n-slate-12">
                    {{ appointment.clientIdentifier }}
                  </dd>
                </div>
              </dl>

              <p
                v-if="appointmentMedelementMeta(appointment)"
                class="m-0 break-words rounded-md bg-n-alpha-1 px-2.5 py-1.5 text-xs leading-4 text-n-slate-11"
                :data-testid="`appointment-expanded-medelement-meta-${appointment.id}`"
              >
                {{ appointmentMedelementMeta(appointment) }}
              </p>

              <div class="flex flex-wrap items-center justify-end gap-2">
                <Button
                  v-if="appointment.id"
                  size="sm"
                  slate
                  faded
                  icon="i-lucide-external-link"
                  :data-testid="`open-appointment-page-${appointment.id}`"
                  :label="$t('SCHEDULING.APPOINTMENT_PAGE.OPEN_PAGE')"
                  @click="openAppointmentPage(appointment)"
                />
                <Button
                  v-if="
                    appointment.status !== 'cancelled' &&
                    !isProviderCancellationPending(appointment)
                  "
                  size="sm"
                  slate
                  faded
                  :is-loading="
                    cancellingAppointmentKey === appointmentKey(appointment)
                  "
                  :disabled="
                    patientActionBusyKey === appointmentKey(appointment) ||
                    savingAppointmentKey === appointmentKey(appointment)
                  "
                  :label="$t('SCHEDULING.APPOINTMENT_FORM.CANCEL_APPOINTMENT')"
                  @click="cancelAppointment(appointment)"
                />
                <Button
                  v-if="!isAppointmentProviderOwned(appointment)"
                  size="sm"
                  color="blue"
                  variant="faded"
                  icon="i-lucide-pencil"
                  :data-testid="`edit-appointment-${appointment.id}`"
                  :label="$t('SCHEDULING.APPOINTMENT_FORM.EDIT_OR_RESCHEDULE')"
                  @click="startEditAppointment(appointment)"
                />
              </div>
            </div>

            <div
              v-else-if="appointmentForms[appointmentKey(appointment)]"
              class="grid gap-3"
            >
              <div class="scheduling-appointment-drawer-form">
                <div
                  class="scheduling-appointment-drawer-section scheduling-appointment-drawer-section--top"
                >
                  <div class="scheduling-appointment-drawer-row">
                    <label
                      class="scheduling-appointment-drawer-label"
                      :for="`scheduling-conversation-appointment-status-${appointment.id}`"
                    >
                      {{ $t('SCHEDULING.APPOINTMENT_FORM.STATUS') }}
                    </label>
                    <SchedulingSelectField
                      :id="`scheduling-conversation-appointment-status-${appointment.id}`"
                      class="scheduling-appointment-drawer-control scheduling-appointment-drawer-select-control"
                      :aria-label="$t('SCHEDULING.APPOINTMENT_FORM.STATUS')"
                      :model-value="
                        appointmentForms[appointmentKey(appointment)].status
                      "
                      :options="statusOptions"
                      :placeholder="$t('SCHEDULING.APPOINTMENT_FORM.STATUS')"
                      dropdown-placement="auto"
                      @update:model-value="
                        appointmentForms[appointmentKey(appointment)].status =
                          $event
                      "
                    />
                  </div>

                  <div
                    class="flex min-w-0 items-center justify-between gap-2 rounded-lg border border-n-weak bg-n-alpha-1 px-2.5 py-1.5"
                    :data-testid="`appointment-patient-summary-bar-${appointment.id}`"
                  >
                    <div
                      class="flex min-w-0 flex-1 items-center gap-1.5 text-xs"
                      :title="
                        patientSummaryText(
                          appointmentForms[appointmentKey(appointment)]
                        )
                      "
                    >
                      <span
                        class="i-lucide-user-round size-3.5 shrink-0 text-n-slate-10"
                      />
                      <span class="truncate font-medium text-n-slate-12">
                        {{
                          patientSummaryText(
                            appointmentForms[appointmentKey(appointment)]
                          )
                        }}
                      </span>
                    </div>
                    <div class="flex shrink-0 items-center gap-1">
                      <button
                        type="button"
                        class="inline-flex size-6 items-center justify-center rounded-md text-xs text-n-slate-11 hover:bg-n-alpha-2 hover:text-n-slate-12"
                        :title="$t('SCHEDULING.GENERAL.EDIT')"
                        :aria-label="$t('SCHEDULING.GENERAL.EDIT')"
                        :data-testid="`toggle-edit-client-fields-${appointment.id}`"
                        @click="toggleClientFields(appointmentKey(appointment))"
                      >
                        <span
                          class="i-lucide-pencil size-3.5"
                          aria-hidden="true"
                        />
                      </button>
                      <button
                        type="button"
                        class="inline-flex items-center rounded-md px-1.5 py-0.5 text-xs font-medium text-n-blue-11 hover:bg-n-alpha-2"
                        :data-testid="`edit-another-patient-button-${appointment.id}`"
                        @click="
                          startAnotherPatient(
                            appointmentForms[appointmentKey(appointment)],
                            appointmentKey(appointment)
                          )
                        "
                      >
                        {{ $t('SCHEDULING.PATIENT_CONTEXT.ANOTHER_PATIENT') }}
                      </button>
                    </div>
                  </div>

                  <div
                    v-show="
                      isClientFieldsOpen(
                        appointmentForms[appointmentKey(appointment)],
                        appointmentKey(appointment)
                      )
                    "
                    class="grid gap-2.5 rounded-lg border border-n-weak bg-n-alpha-1/40 p-2.5"
                  >
                    <div class="scheduling-appointment-drawer-row">
                      <label
                        class="scheduling-appointment-drawer-label"
                        :for="`scheduling-conversation-appointment-client-first-name-${appointment.id}`"
                      >
                        {{
                          $t('SCHEDULING.APPOINTMENT_FORM.CLIENT_FIRST_NAME')
                        }}
                      </label>
                      <Input
                        :id="`scheduling-conversation-appointment-client-first-name-${appointment.id}`"
                        class="scheduling-appointment-drawer-control"
                        custom-input-class="!rounded-md !bg-n-alpha-black2"
                        :aria-label="
                          $t('SCHEDULING.APPOINTMENT_FORM.CLIENT_FIRST_NAME')
                        "
                        :model-value="
                          appointmentForms[appointmentKey(appointment)]
                            .clientFirstName
                        "
                        size="sm"
                        @update:model-value="
                          updatePatientNamePart(
                            appointmentForms[appointmentKey(appointment)],
                            'clientFirstName',
                            $event
                          )
                        "
                      />
                    </div>

                    <div class="scheduling-appointment-drawer-row">
                      <label
                        class="scheduling-appointment-drawer-label"
                        :for="`scheduling-conversation-appointment-client-last-name-${appointment.id}`"
                      >
                        {{ $t('SCHEDULING.APPOINTMENT_FORM.CLIENT_LAST_NAME') }}
                      </label>
                      <Input
                        :id="`scheduling-conversation-appointment-client-last-name-${appointment.id}`"
                        class="scheduling-appointment-drawer-control"
                        custom-input-class="!rounded-md !bg-n-alpha-black2"
                        :aria-label="
                          $t('SCHEDULING.APPOINTMENT_FORM.CLIENT_LAST_NAME')
                        "
                        :model-value="
                          appointmentForms[appointmentKey(appointment)]
                            .clientLastName
                        "
                        :message="
                          medelementLastNameError(
                            appointmentForms[appointmentKey(appointment)]
                          )
                        "
                        :message-type="
                          medelementLastNameError(
                            appointmentForms[appointmentKey(appointment)]
                          )
                            ? 'error'
                            : 'info'
                        "
                        size="sm"
                        @update:model-value="
                          updatePatientNamePart(
                            appointmentForms[appointmentKey(appointment)],
                            'clientLastName',
                            $event
                          )
                        "
                      />
                    </div>

                    <div class="scheduling-appointment-drawer-row">
                      <label
                        class="scheduling-appointment-drawer-label"
                        :for="`scheduling-conversation-appointment-client-middle-name-${appointment.id}`"
                      >
                        {{
                          $t('SCHEDULING.APPOINTMENT_FORM.CLIENT_MIDDLE_NAME')
                        }}
                      </label>
                      <Input
                        :id="`scheduling-conversation-appointment-client-middle-name-${appointment.id}`"
                        class="scheduling-appointment-drawer-control"
                        custom-input-class="!rounded-md !bg-n-alpha-black2"
                        :aria-label="
                          $t('SCHEDULING.APPOINTMENT_FORM.CLIENT_MIDDLE_NAME')
                        "
                        :model-value="
                          appointmentForms[appointmentKey(appointment)]
                            .clientMiddleName
                        "
                        :message="
                          medelementMiddleNameError(
                            appointmentForms[appointmentKey(appointment)]
                          )
                        "
                        :message-type="
                          medelementMiddleNameError(
                            appointmentForms[appointmentKey(appointment)]
                          )
                            ? 'error'
                            : 'info'
                        "
                        size="sm"
                        @update:model-value="
                          updatePatientNamePart(
                            appointmentForms[appointmentKey(appointment)],
                            'clientMiddleName',
                            $event
                          )
                        "
                      />
                    </div>

                    <div class="scheduling-appointment-drawer-row">
                      <label
                        class="scheduling-appointment-drawer-label"
                        :for="`scheduling-conversation-appointment-client-phone-${appointment.id}`"
                      >
                        {{ $t('SCHEDULING.APPOINTMENT_FORM.CLIENT_PHONE') }}
                      </label>
                      <Input
                        :id="`scheduling-conversation-appointment-client-phone-${appointment.id}`"
                        class="scheduling-appointment-drawer-control"
                        custom-input-class="!rounded-md !bg-n-alpha-black2"
                        :aria-label="
                          $t('SCHEDULING.APPOINTMENT_FORM.CLIENT_PHONE')
                        "
                        :model-value="
                          appointmentForms[appointmentKey(appointment)]
                            .clientPhone
                        "
                        :message="
                          medelementPhoneError(
                            appointmentForms[appointmentKey(appointment)]
                          )
                        "
                        :message-type="
                          medelementPhoneError(
                            appointmentForms[appointmentKey(appointment)]
                          )
                            ? 'error'
                            : 'info'
                        "
                        size="sm"
                        @update:model-value="
                          updatePatientPhone(
                            appointmentForms[appointmentKey(appointment)],
                            $event
                          )
                        "
                      />
                    </div>

                    <div
                      v-if="
                        isMedelementResource(
                          selectedResourceForForm(
                            appointmentForms[appointmentKey(appointment)]
                          )
                        )
                      "
                      class="scheduling-appointment-drawer-row"
                    >
                      <label
                        class="scheduling-appointment-drawer-label"
                        :for="`scheduling-conversation-appointment-client-iin-${appointment.id}`"
                      >
                        {{ $t('SCHEDULING.CONTACT.IIN') }}
                      </label>
                      <Input
                        :id="`scheduling-conversation-appointment-client-iin-${appointment.id}`"
                        class="scheduling-appointment-drawer-control"
                        custom-input-class="!rounded-md !bg-n-alpha-black2"
                        :aria-label="$t('SCHEDULING.CONTACT.IIN')"
                        :model-value="
                          appointmentForms[appointmentKey(appointment)]
                            .clientIdentifier
                        "
                        :message="
                          medelementIinError(
                            appointmentForms[appointmentKey(appointment)]
                          )
                        "
                        :message-type="
                          medelementIinError(
                            appointmentForms[appointmentKey(appointment)]
                          )
                            ? 'error'
                            : 'info'
                        "
                        inputmode="numeric"
                        autocomplete="off"
                        size="sm"
                        @update:model-value="
                          updatePatientIin(
                            appointmentForms[appointmentKey(appointment)],
                            $event
                          )
                        "
                      />
                    </div>
                  </div>

                  <div class="scheduling-appointment-drawer-row">
                    <label
                      class="scheduling-appointment-drawer-label"
                      :for="`scheduling-conversation-appointment-resource-${appointment.id}`"
                    >
                      {{ $t('SCHEDULING.APPOINTMENT_FORM.RESOURCE') }}
                    </label>
                    <SchedulingSelectField
                      :id="`scheduling-conversation-appointment-resource-${appointment.id}`"
                      class="scheduling-appointment-drawer-control scheduling-appointment-drawer-select-control"
                      :aria-label="$t('SCHEDULING.APPOINTMENT_FORM.RESOURCE')"
                      :model-value="
                        appointmentForms[appointmentKey(appointment)].resourceId
                      "
                      :options="resourceOptions"
                      :placeholder="$t('SCHEDULING.APPOINTMENT_FORM.RESOURCE')"
                      :empty-state="$t('SCHEDULING.CALENDAR.NO_RESOURCES')"
                      dropdown-placement="auto"
                      @update:model-value="
                        handleFormResourceChange(
                          appointmentForms[appointmentKey(appointment)],
                          $event
                        )
                      "
                    />
                  </div>

                  <div
                    v-if="
                      isMedelementResource(
                        selectedResourceForForm(
                          appointmentForms[appointmentKey(appointment)]
                        )
                      )
                    "
                    class="scheduling-appointment-drawer-row"
                  >
                    <label
                      class="scheduling-appointment-drawer-label"
                      :for="`scheduling-conversation-appointment-medelement-cabinet-${appointment.id}`"
                    >
                      {{ $t('SCHEDULING.MEDELEMENT.CABINET') }}
                    </label>
                    <SchedulingSelectField
                      :id="`scheduling-conversation-appointment-medelement-cabinet-${appointment.id}`"
                      class="scheduling-appointment-drawer-control scheduling-appointment-drawer-select-control"
                      :aria-label="$t('SCHEDULING.MEDELEMENT.CABINET')"
                      :model-value="
                        appointmentForms[appointmentKey(appointment)]
                          .medelementCabinetCode
                      "
                      :options="
                        medelementCabinetOptionsForForm(
                          appointmentForms[appointmentKey(appointment)]
                        )
                      "
                      :placeholder="$t('SCHEDULING.MEDELEMENT.CABINET')"
                      :message="
                        medelementCabinetError(
                          appointmentForms[appointmentKey(appointment)]
                        )
                      "
                      :message-type="
                        medelementCabinetError(
                          appointmentForms[appointmentKey(appointment)]
                        )
                          ? 'error'
                          : 'info'
                      "
                      dropdown-placement="auto"
                      @update:model-value="
                        changeCabinet(
                          appointmentForms[appointmentKey(appointment)],
                          $event
                        )
                      "
                    />
                  </div>

                  <div class="scheduling-appointment-drawer-row">
                    <label
                      class="scheduling-appointment-drawer-label"
                      :for="`scheduling-conversation-appointment-service-${appointment.id}`"
                    >
                      {{ $t('SCHEDULING.APPOINTMENT_FORM.SERVICE') }}
                    </label>
                    <SchedulingSelectField
                      v-if="
                        hasServiceOptionsForForm(
                          appointmentForms[appointmentKey(appointment)]
                        )
                      "
                      :id="`scheduling-conversation-appointment-service-${appointment.id}`"
                      class="scheduling-appointment-drawer-control scheduling-appointment-drawer-select-control"
                      :aria-label="$t('SCHEDULING.APPOINTMENT_FORM.SERVICE')"
                      :model-value="
                        appointmentForms[appointmentKey(appointment)].serviceId
                      "
                      :options="
                        serviceOptionsForForm(
                          appointmentForms[appointmentKey(appointment)]
                        )
                      "
                      :placeholder="$t('SCHEDULING.APPOINTMENT_FORM.SERVICE')"
                      :empty-state="
                        $t('SCHEDULING.APPOINTMENT_FORM.SERVICE_EMPTY')
                      "
                      dropdown-placement="auto"
                      wrap-label
                      clamp-selected-label
                      @update:model-value="
                        handleFormServiceChange(
                          appointmentForms[appointmentKey(appointment)],
                          $event
                        )
                      "
                    />
                    <Input
                      v-else-if="
                        !isMedelementResource(
                          selectedResourceForForm(
                            appointmentForms[appointmentKey(appointment)]
                          )
                        )
                      "
                      :id="`scheduling-conversation-appointment-service-${appointment.id}`"
                      class="scheduling-appointment-drawer-control"
                      custom-input-class="!rounded-md !bg-n-alpha-black2"
                      :aria-label="$t('SCHEDULING.APPOINTMENT_FORM.SERVICE')"
                      :model-value="
                        appointmentForms[appointmentKey(appointment)]
                          .serviceNameSnapshot
                      "
                      :placeholder="$t('SCHEDULING.APPOINTMENT_FORM.SERVICE')"
                      size="sm"
                      @update:model-value="
                        appointmentForms[
                          appointmentKey(appointment)
                        ].serviceNameSnapshot = $event
                      "
                    />
                    <p v-else class="mt-1 mb-0 text-xs text-n-slate-10">
                      {{ $t('SCHEDULING.MEDELEMENT.NO_SPECIALIST_SERVICES') }}
                    </p>
                  </div>

                  <SchedulingAppointmentTimeFields
                    v-model:starts-at="
                      appointmentForms[appointmentKey(appointment)].startsAt
                    "
                    v-model:ends-at="
                      appointmentForms[appointmentKey(appointment)].endsAt
                    "
                    v-model:duration-min="
                      appointmentForms[appointmentKey(appointment)].durationMin
                    "
                    :disabled="
                      isAppointmentProviderOwned(appointment) ||
                      savingAppointmentKey === appointmentKey(appointment)
                    "
                    :id-prefix="`scheduling-conversation-appointment-${appointment.id}`"
                    @change="
                      manualTimeChanged(
                        appointmentForms[appointmentKey(appointment)],
                        $event
                      )
                    "
                  />

                  <SchedulingAvailabilityPicker
                    :date="
                      appointmentForms[appointmentKey(appointment)]
                        .availabilityDate
                    "
                    :state="
                      availabilityForForm(
                        appointmentForms[appointmentKey(appointment)]
                      ).state
                    "
                    :windows="
                      availabilityForForm(
                        appointmentForms[appointmentKey(appointment)]
                      ).windows
                    "
                    :nearest-state="
                      availabilityForForm(
                        appointmentForms[appointmentKey(appointment)]
                      ).nearestState
                    "
                    :nearest-date="
                      availabilityForForm(
                        appointmentForms[appointmentKey(appointment)]
                      ).nearestDate
                    "
                    :empty-date="
                      availabilityForForm(
                        appointmentForms[appointmentKey(appointment)]
                      ).emptyDate
                    "
                    :search-through="
                      availabilityForForm(
                        appointmentForms[appointmentKey(appointment)]
                      ).searchThrough
                    "
                    :selected-starts-at="
                      appointmentForms[appointmentKey(appointment)]
                        .selectedWindowStartsAt
                    "
                    @update:date="
                      changePickerDate(
                        appointmentForms[appointmentKey(appointment)],
                        $event
                      )
                    "
                    @show-nearest="
                      showNearestFormWindows(
                        appointmentForms[appointmentKey(appointment)]
                      )
                    "
                    @select="
                      selectWindow(
                        appointmentForms[appointmentKey(appointment)],
                        $event
                      )
                    "
                  />

                  <div class="scheduling-appointment-drawer-row">
                    <label
                      class="scheduling-appointment-drawer-label"
                      :for="`scheduling-conversation-appointment-service-amount-${appointment.id}`"
                    >
                      {{ $t('SCHEDULING.APPOINTMENT_FORM.SERVICE_AMOUNT') }}
                    </label>
                    <Input
                      :id="`scheduling-conversation-appointment-service-amount-${appointment.id}`"
                      class="scheduling-appointment-drawer-control"
                      custom-input-class="!rounded-md !bg-n-alpha-black2"
                      inputmode="numeric"
                      min="0"
                      step="1"
                      type="number"
                      :aria-label="
                        $t('SCHEDULING.APPOINTMENT_FORM.SERVICE_AMOUNT')
                      "
                      :model-value="
                        appointmentForms[appointmentKey(appointment)]
                          .serviceAmount
                      "
                      size="sm"
                      @update:model-value="
                        appointmentForms[
                          appointmentKey(appointment)
                        ].serviceAmount = $event
                      "
                    />
                  </div>
                </div>
              </div>

              <div class="flex items-center justify-end gap-2">
                <Button
                  size="sm"
                  color="slate"
                  variant="faded"
                  :disabled="
                    savingAppointmentKey === appointmentKey(appointment)
                  "
                  :label="$t('SCHEDULING.GENERAL.CANCEL')"
                  @click="cancelEditAppointment(appointment)"
                />
                <Button
                  size="sm"
                  color="blue"
                  :is-loading="
                    savingAppointmentKey === appointmentKey(appointment)
                  "
                  :disabled="
                    isAppointmentFormInvalid(
                      appointmentForms[appointmentKey(appointment)]
                    ) ||
                    patientActionBusyKey === appointmentKey(appointment) ||
                    cancellingAppointmentKey === appointmentKey(appointment)
                  "
                  :label="$t('SCHEDULING.GENERAL.SAVE')"
                  @click="saveAppointment(appointment)"
                />
              </div>
            </div>
          </div>
        </section>
      </div>
    </div>
  </div>
</template>

<style scoped>
.scheduling-appointment-drawer-form {
  @apply grid min-w-0 gap-3;
}

.scheduling-appointment-drawer-section {
  @apply grid min-w-0 gap-2 border-t border-n-weak pt-3;
}

.scheduling-appointment-drawer-section:first-of-type {
  @apply border-t-0 pt-0;
}

.scheduling-appointment-drawer-row {
  display: grid;
  gap: 0.375rem;
  min-width: 0;
}

.scheduling-appointment-drawer-label {
  @apply mb-0 min-w-0 text-[13px] font-medium leading-4 text-n-slate-12;
}

.scheduling-appointment-drawer-control,
.scheduling-appointment-drawer-form
  :deep(.scheduling-appointment-drawer-control) {
  width: 100%;
  min-width: 0;
}

.scheduling-appointment-drawer-form
  :deep(.scheduling-appointment-drawer-control input),
.scheduling-appointment-drawer-form
  :deep(.scheduling-appointment-drawer-control select),
.scheduling-appointment-drawer-form
  :deep(.scheduling-appointment-drawer-control .reka-date-time-picker__trigger),
.scheduling-appointment-drawer-form
  :deep(.scheduling-appointment-drawer-select-control button) {
  @apply border border-n-weak bg-n-alpha-black2 text-sm font-normal text-n-slate-12 shadow-none outline outline-1 outline-transparent transition-colors duration-150 !important;
  border-radius: 0.375rem !important;
  min-height: 2rem !important;
}

.scheduling-appointment-drawer-form
  :deep(.scheduling-appointment-drawer-control input),
.scheduling-appointment-drawer-form
  :deep(.scheduling-appointment-drawer-control select),
.scheduling-appointment-drawer-form
  :deep(.scheduling-appointment-drawer-control .reka-date-time-picker__trigger),
.scheduling-appointment-drawer-form
  :deep(.scheduling-appointment-drawer-select-control button) {
  height: 2rem !important;
}

.scheduling-appointment-drawer-form
  :deep(
    .scheduling-appointment-drawer-select-control.combobox-label-preview button
  ) {
  height: auto !important;
}

.scheduling-appointment-drawer-form
  :deep(.scheduling-appointment-drawer-control input) {
  @apply px-2 py-1 !important;
}

.scheduling-appointment-drawer-form
  :deep(.scheduling-appointment-drawer-control .reka-date-time-picker__trigger),
.scheduling-appointment-drawer-form
  :deep(.scheduling-appointment-drawer-select-control button) {
  @apply justify-start py-1 !important;
}

.scheduling-appointment-drawer-form
  :deep(.scheduling-appointment-drawer-control input:hover),
.scheduling-appointment-drawer-form
  :deep(.scheduling-appointment-drawer-control select:hover),
.scheduling-appointment-drawer-form
  :deep(
    .scheduling-appointment-drawer-control .reka-date-time-picker__trigger:hover
  ),
.scheduling-appointment-drawer-form
  :deep(.scheduling-appointment-drawer-select-control button:hover) {
  @apply border-n-slate-6 bg-n-alpha-black2 outline-transparent !important;
}

.scheduling-appointment-drawer-form
  :deep(.scheduling-appointment-drawer-control input:focus),
.scheduling-appointment-drawer-form
  :deep(.scheduling-appointment-drawer-control select:focus),
.scheduling-appointment-drawer-form
  :deep(
    .scheduling-appointment-drawer-control .reka-date-time-picker__trigger:focus
  ),
.scheduling-appointment-drawer-form
  :deep(
    .scheduling-appointment-drawer-control
      .reka-date-time-picker__trigger[data-state='open']
  ),
.scheduling-appointment-drawer-form
  :deep(.scheduling-appointment-drawer-select-control button:focus),
.scheduling-appointment-drawer-form
  :deep(
    .scheduling-appointment-drawer-select-control button[data-state='open']
  ) {
  @apply border-n-weak bg-n-alpha-black2 outline-n-brand !important;
}

.scheduling-appointment-drawer-value {
  @apply min-w-0 truncate text-sm font-normal text-n-slate-12;
}
</style>

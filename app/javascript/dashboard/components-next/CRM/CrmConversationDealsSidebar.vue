<script setup>
import { computed, nextTick, onBeforeUnmount, reactive, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';

import CompanyAPI from 'dashboard/api/companies';
import CrmDealsAPI from 'dashboard/api/crm/deals';
import SidebarActionsHeader from 'dashboard/components-next/SidebarActionsHeader.vue';
import Button from 'dashboard/components-next/button/Button.vue';
import Icon from 'dashboard/components-next/icon/Icon.vue';
import Spinner from 'dashboard/components-next/spinner/Spinner.vue';
import Input from 'dashboard/components-next/input/Input.vue';
import TextArea from 'dashboard/components-next/textarea/TextArea.vue';
import SchedulingCurrencyAmountInput from 'dashboard/components-next/Scheduling/SchedulingCurrencyAmountInput.vue';
import SchedulingDateTimeField from 'dashboard/components-next/Scheduling/SchedulingDateTimeField.vue';
import SchedulingErrorState from 'dashboard/components-next/Scheduling/SchedulingErrorState.vue';
import SchedulingSelectField from 'dashboard/components-next/Scheduling/SchedulingSelectField.vue';
import CrmClosingReasonDialog from 'dashboard/components-next/CRM/CrmClosingReasonDialog.vue';
import CrmConflictNotice from 'dashboard/components-next/CRM/CrmConflictNotice.vue';
import CrmCustomFieldsSection from 'dashboard/components-next/CRM/CrmCustomFieldsSection.vue';
import CrmDealTasksPanel from 'dashboard/components-next/CRM/CrmDealTasksPanel.vue';
import {
  defaultStageForManualDeal,
  dealStageDisplayName,
} from 'dashboard/components-next/CRM/dealStageSelection';
import { DEFAULT_STAGE_COLOR } from 'dashboard/stores/crm/stageColors';
import {
  formatDealAmount,
  isEmptyDealAmount,
  majorAmountToMinor,
  resolveDealAmountMajor,
} from 'dashboard/components-next/CRM/dealAmount';
import {
  buildCrmDealLookupParams,
  buildCrmDealOriginLookupParams,
  buildCrmDealSourceContext,
  mergeUniqueCrmDeals,
  sortCrmDealsForContext,
} from 'dashboard/components-next/CRM/crmConversationDealContext';
import { useAlert } from 'dashboard/composables';
import { useMapGetter, useStore } from 'dashboard/composables/store';
import {
  CRM_DEAL_MANAGE_PERMISSIONS,
  CRM_TASK_MANAGE_PERMISSIONS,
} from 'dashboard/constants/permissions';
import { FEATURE_FLAGS } from 'dashboard/featureFlags';
import { hasPermissions } from 'dashboard/helper/permissionsHelper';
import {
  buildMetaAdReferralRows,
  formatMetaAdReferralUrl,
  getMetaAdReferralValue,
  hasMetaAdReferral as hasMetaAdReferralDetails,
  metaAdReferralProviderLabel as resolveMetaAdReferralProviderLabel,
  sanitizeMetaAdReferralUrl,
} from 'dashboard/helper/metaAdReferralHelper';
import {
  buildDefaultCustomAttributes,
  mergeMissingDefaultCustomAttributes,
} from 'dashboard/stores/crm/customFieldDefaults';
import { useCrmReferencesStore } from 'dashboard/stores/crm/references';
import { resolveDefaultPipelineWithStages } from 'dashboard/components-next/sidebar/crmDefaultPipelineSidebar';
import {
  createCrmConflictStateMachine,
  isStaleCrmError,
} from 'dashboard/routes/dashboard/crm/conflictDraft';
import {
  compactPayload,
  extractCrmError,
  extractCrmValidationErrors,
  formatCrmErrorMessage,
  normalizePayload,
} from 'dashboard/stores/crm/shared';

const props = defineProps({
  currentChat: {
    type: Object,
    default: () => ({}),
  },
  selectedPatient: {
    type: Object,
    default: null,
  },
});

const emit = defineEmits(['close']);

const NEW_DEAL_KEY = 'new-deal';
const defaultDealCurrency = 'KZT';
const dealCurrencyOptions = ['KZT', 'USD', 'EUR', 'RUB'];

const { t, locale } = useI18n();
const store = useStore();
const referencesStore = useCrmReferencesStore();

const accountId = useMapGetter('getCurrentAccountId');
const agents = useMapGetter('agents/getAgents');
const agentsUIFlags = useMapGetter('agents/getUIFlags');
const currentUser = useMapGetter('getCurrentUser');
const teams = useMapGetter('teams/getTeams');
const isFeatureEnabledonAccount = useMapGetter(
  'accounts/isFeatureEnabledonAccount'
);

const deals = ref([]);
const companyOptions = ref([]);
const closingReasonDialogRef = ref(null);
const openDealKeys = ref([]);
const scrollContainer = ref(null);
const isCreating = ref(false);
const savingDealKey = ref('');
const dealFormErrorsByKey = reactive({});
const ui = reactive({
  error: null,
  isInitializing: false,
});
const forms = reactive({});
let sidebarInitializationGeneration = 0;
let dealMutationGeneration = 0;
let isSidebarMounted = true;
let loadedReferencesAccountId = null;
let cachedCompaniesAccountId = null;
let cachedCompanyOptions = [];
const dealConflictKey = ref('');
const dealConflictAppliedUpdatePayload = ref(null);
const {
  markStale: markDealConflictStale,
  reload: reloadConflict,
  reset: resetDealConflict,
  state: dealConflict,
} = createCrmConflictStateMachine();
const metaAdReferralExpanded = ref(false);

const currentDealSourceContext = computed(() =>
  buildCrmDealSourceContext(props.currentChat, props.selectedPatient)
);
const currentSidebarContextKey = computed(() => {
  const context = currentDealSourceContext.value;
  return JSON.stringify({
    accountId: Number(accountId.value) || null,
    contactId: Number(context.contactId) || null,
    isSecondaryPatientSelected: Boolean(context.isSecondaryPatientSelected),
    conversationId: Number(props.currentChat?.id) || null,
    originatingCommunicationThreadId:
      Number(context.originatingCommunicationThreadId) || null,
    originatingConversationId:
      Number(context.originatingConversationId) || null,
    sourceType: context.sourceType,
  });
});
const metaAdReferral = computed(
  () => currentDealSourceContext.value.metaAdReferral || {}
);
const currentChatIdentityKey = computed(
  () =>
    `${Number(accountId.value) || 0}:${currentDealSourceContext.value.sourceType || ''}:${Number(props.currentChat?.id) || 0}`
);
const hasMetaAdReferral = computed(() =>
  hasMetaAdReferralDetails(metaAdReferral.value)
);
watch(
  () => [currentChatIdentityKey.value, hasMetaAdReferral.value],
  ([nextChatKey, nextHasMetaAdReferral], previous) => {
    const [prevChatKey, prevHasMetaAdReferral] = previous || [];
    if (nextChatKey !== prevChatKey) {
      metaAdReferralExpanded.value = Boolean(nextHasMetaAdReferral);
      return;
    }
    if (nextHasMetaAdReferral && !prevHasMetaAdReferral) {
      metaAdReferralExpanded.value = true;
    } else if (!nextHasMetaAdReferral) {
      metaAdReferralExpanded.value = false;
    }
  },
  { immediate: true }
);
const metaAdReferralProviderLabel = computed(() =>
  resolveMetaAdReferralProviderLabel(metaAdReferral.value, t)
);
const metaAdReferralRows = computed(() =>
  buildMetaAdReferralRows(metaAdReferral.value, t, {
    exclude: ['headline', 'body', 'source_url'],
  })
);
const metaAdReferralHeadline = computed(
  () => metaAdReferral.value?.headline || ''
);
const metaAdReferralBody = computed(() => metaAdReferral.value?.body || '');
const metaAdReferralSourceUrl = computed(() =>
  sanitizeMetaAdReferralUrl(
    getMetaAdReferralValue(metaAdReferral.value, 'sourceUrl', 'source_url')
  )
);
const metaAdReferralDisplayUrl = computed(() =>
  formatMetaAdReferralUrl(metaAdReferralSourceUrl.value)
);
const metaAdReferralSummary = computed(
  () =>
    metaAdReferralHeadline.value ||
    metaAdReferralBody.value ||
    getMetaAdReferralValue(metaAdReferral.value, 'sourceId', 'source_id') ||
    getMetaAdReferralValue(metaAdReferral.value, 'adId', 'ad_id')
);
const currentUserId = computed(() => {
  const userId = Number(currentUser.value?.id);
  return Number.isFinite(userId) && userId > 0 ? userId : '';
});
const currentAccountPermissions = computed(() => {
  const currentAccount = currentUser.value?.accounts?.find(
    account => Number(account.id) === Number(accountId.value)
  );

  return currentAccount?.permissions || [];
});
const canManageDeals = computed(
  () =>
    isFeatureEnabledonAccount.value(accountId.value, FEATURE_FLAGS.CRM_DEALS) &&
    hasPermissions(CRM_DEAL_MANAGE_PERMISSIONS, currentAccountPermissions.value)
);
const canManageTasks = computed(
  () =>
    isFeatureEnabledonAccount.value(accountId.value, FEATURE_FLAGS.CRM_TASKS) &&
    hasPermissions(CRM_TASK_MANAGE_PERMISSIONS, currentAccountPermissions.value)
);
const companiesEnabled = computed(() =>
  isFeatureEnabledonAccount.value(accountId.value, FEATURE_FLAGS.COMPANIES)
);
const activePipelines = computed(() =>
  referencesStore.pipelines.filter(pipeline => pipeline.active !== false)
);
const defaultPipeline = computed(
  () => resolveDefaultPipelineWithStages(activePipelines.value).pipeline
);
const dealFieldDefinitions = computed(
  () => referencesStore.dealFieldDefinitions
);
const taskFieldDefinitions = computed(
  () => referencesStore.taskFieldDefinitions
);
const taskStatuses = computed(() => referencesStore.taskStatuses);
const taskTypes = computed(() => referencesStore.taskTypes);
const dealKey = deal => `deal-${deal.id}`;
const accordionItems = computed(() => {
  const items = deals.value.map(deal => ({
    deal,
    isNew: false,
    key: dealKey(deal),
  }));

  if (!canManageDeals.value) return items;
  if (isCreating.value) {
    return [{ deal: null, isNew: true, key: NEW_DEAL_KEY }, ...items];
  }

  return items;
});
const headerButtons = computed(() =>
  !canManageDeals.value || ui.error || ui.isInitializing || isCreating.value
    ? []
    : [
        {
          icon: 'i-lucide-plus',
          key: 'new_deal',
          tooltip: t('CRM.DEALS.NEW_DEAL'),
        },
      ]
);

const defaultStageForPipeline = defaultStageForManualDeal;
const stageDisplayName = stage => dealStageDisplayName(stage, t);

const stageOptionsForForm = form =>
  (
    referencesStore.pipelines.find(
      pipeline => Number(pipeline.id) === Number(form?.pipelineId)
    )?.stages || []
  ).map(stage => ({
    label: stageDisplayName(stage),
    stageColor: stage.color || DEFAULT_STAGE_COLOR,
    value: stage.id,
  }));

const agentAvatarSrc = agent =>
  agent.thumbnail?.src ||
  (typeof agent.thumbnail === 'string' ? agent.thumbnail : '') ||
  agent.avatarUrl ||
  agent.avatar_url ||
  agent.avatar ||
  agent.imageUrl ||
  agent.image_url ||
  '';

const ownerOptions = computed(() =>
  agents.value.map(agent => ({
    label: agent.name || agent.email,
    thumbnail: {
      name: agent.name || agent.email,
      src: agentAvatarSrc(agent),
    },
    value: agent.id,
  }))
);

const pipelineOptions = computed(() =>
  activePipelines.value.map(pipeline => ({
    icon: 'i-lucide-briefcase-business',
    label: pipeline.name,
    value: pipeline.id,
  }))
);

const teamOptions = computed(() =>
  teams.value.map(team => ({
    label: team.name,
    value: team.id,
  }))
);

const shouldShowTeamFieldForForm = form =>
  teamOptions.value.length > 0 || !!form?.teamId;

const formatReferenceDisplayId = value => {
  if (!value) return '';

  const stringValue = String(value);
  return stringValue.startsWith('#') ? stringValue : `#${stringValue}`;
};

const normalizedTextValues = values => [
  ...new Set(
    (Array.isArray(values) ? values : [values])
      .map(value => String(value || '').trim())
      .filter(Boolean)
  ),
];

const closingReasonOptionsForStage = stage =>
  normalizedTextValues(stage?.closingReasonOptions);
const shouldPromptForClosingReasons = stage =>
  stage?.outcome === 'lost' && closingReasonOptionsForStage(stage).length > 0;
const isStageReasonCancelled = value =>
  value === closingReasonDialogRef.value?.CANCELLED;

const collectClosingReasonsForStage = async ({
  form,
  targetStage,
  deal = null,
}) => {
  if (!targetStage) return [];
  if (!shouldPromptForClosingReasons(targetStage)) return [];

  return (
    closingReasonDialogRef.value?.open({
      currentReasons: normalizedTextValues(
        deal?.closingReasons || form?.closingReasons
      ),
      kind: 'closing',
      targetStage,
    }) ?? []
  );
};

const buildPrefillDealTitle = () => {
  const contact = currentDealSourceContext.value.contact;
  if (contact?.name) {
    return t('CRM.DEALS.PREFILL.CONVERSATION_WITH_CONTACT', {
      contactName: contact.name,
    });
  }

  if (currentDealSourceContext.value.originatingCommunicationThreadId) {
    return t('CRM.DEALS.PREFILL.COMMUNICATION_THREAD_GENERIC', {
      threadId: currentDealSourceContext.value.originatingCommunicationThreadId,
    });
  }

  if (currentDealSourceContext.value.originatingConversationId) {
    return t('CRM.DEALS.PREFILL.CONVERSATION_GENERIC', {
      conversationId: currentDealSourceContext.value.originatingConversationId,
    });
  }

  return '';
};

const buildNewDealForm = () => {
  const resolvedDefaultPipeline = defaultPipeline.value;
  const defaultStage = defaultStageForPipeline(resolvedDefaultPipeline);
  const contactId = currentDealSourceContext.value.contactId || '';

  return {
    amount: '',
    companyId: '',
    contactIds: contactId ? [Number(contactId)] : [],
    closingReasons: [],
    currency: defaultDealCurrency,
    customAttributes: buildDefaultCustomAttributes(dealFieldDefinitions.value),
    description: '',
    expectedCloseOn: '',
    externalRef: '',
    originatingCommunicationThreadDisplayId:
      currentDealSourceContext.value.originatingCommunicationThreadDisplayId,
    originatingCommunicationThreadId:
      currentDealSourceContext.value.originatingCommunicationThreadId,
    originatingConversationDisplayId:
      currentDealSourceContext.value.originatingConversationDisplayId,
    originatingConversationId:
      currentDealSourceContext.value.originatingConversationId,
    ownerId: props.currentChat?.meta?.assignee?.id || currentUserId.value,
    pipelineId: resolvedDefaultPipeline?.id || '',
    primaryContactId: contactId || '',
    stageId: defaultStage?.id || '',
    teamId: props.currentChat?.meta?.team?.id || '',
    title: buildPrefillDealTitle(),
    winProbability: '',
  };
};

const formFromDeal = deal => {
  const contactIds = [
    deal.primaryContactId,
    ...(deal.dealContacts || []).map(contact => contact.contactId),
  ]
    .map(Number)
    .filter(contactId => Number.isFinite(contactId) && contactId > 0);

  return {
    amount: resolveDealAmountMajor(deal) ?? '',
    companyId: deal.companyId ?? '',
    contactIds: [...new Set(contactIds)],
    closingReasons: normalizedTextValues(deal.closingReasons),
    currency: deal.currency || defaultDealCurrency,
    customAttributes: mergeMissingDefaultCustomAttributes(
      { ...(deal.customAttributes || {}) },
      dealFieldDefinitions.value
    ),
    description: deal.description || '',
    expectedCloseOn: deal.expectedCloseOn
      ? deal.expectedCloseOn.slice(0, 10)
      : '',
    externalRef: deal.externalRef || '',
    originatingCommunicationThreadDisplayId: formatReferenceDisplayId(
      deal.originatingCommunicationThreadDisplayId ??
        deal.originatingCommunicationThreadId
    ),
    originatingCommunicationThreadId:
      deal.originatingCommunicationThreadDisplayId ??
      deal.originatingCommunicationThreadId ??
      '',
    originatingConversationDisplayId: formatReferenceDisplayId(
      deal.originatingConversationDisplayId ?? deal.originatingConversationId
    ),
    originatingConversationId: deal.originatingConversationId ?? '',
    ownerId: deal.ownerId ?? '',
    pipelineId: deal.pipelineId,
    primaryContactId: deal.primaryContactId ?? '',
    stageId: deal.stageId,
    teamId: deal.teamId ?? '',
    title: deal.title || '',
    winProbability: deal.winProbability ?? '',
  };
};

const resetForms = () => {
  Object.keys(forms).forEach(key => delete forms[key]);
};

const setNewDealForm = () => {
  forms[NEW_DEAL_KEY] = buildNewDealForm();
};

const setDealForms = () => {
  resetForms();
  deals.value.forEach(deal => {
    forms[dealKey(deal)] = formFromDeal(deal);
  });

  if (isCreating.value) {
    setNewDealForm();
  }
};

const loadCompanies = async () => {
  if (!companiesEnabled.value) return [];

  const response = await CompanyAPI.get();
  return normalizePayload(response.data).map(company => ({
    label: company.name,
    value: company.id,
  }));
};

const fetchDealsByParams = async params => {
  if (!params) return [];

  const response = await CrmDealsAPI.get(params);
  return normalizePayload(response.data);
};

const loadDeals = async context => {
  const lookupParams = buildCrmDealLookupParams(context);
  const originLookupParams = buildCrmDealOriginLookupParams(context);
  const shouldFetchOrigin =
    !context?.isSecondaryPatientSelected &&
    originLookupParams &&
    JSON.stringify(originLookupParams) !== JSON.stringify(lookupParams);

  const [lookupDeals, originDeals] = await Promise.all([
    fetchDealsByParams(lookupParams),
    shouldFetchOrigin ? fetchDealsByParams(originLookupParams) : [],
  ]);

  return sortCrmDealsForContext(
    mergeUniqueCrmDeals(lookupDeals, originDeals),
    context
  );
};

const invalidateDealMutations = () => {
  dealMutationGeneration += 1;
  savingDealKey.value = '';
  dealConflictKey.value = '';
  dealConflictAppliedUpdatePayload.value = null;
  Object.keys(dealFormErrorsByKey).forEach(key => {
    delete dealFormErrorsByKey[key];
  });
  resetDealConflict();
};

const initializeSidebar = async (options = {}) => {
  const forceReloadReferences = options?.forceReloadReferences === true;
  sidebarInitializationGeneration += 1;
  const generation = sidebarInitializationGeneration;
  const context = currentDealSourceContext.value;
  const contextKey = currentSidebarContextKey.value;
  const resolvedAccountId = Number(accountId.value) || null;
  const isCurrent = () =>
    isSidebarMounted &&
    generation === sidebarInitializationGeneration &&
    contextKey === currentSidebarContextKey.value;

  invalidateDealMutations();
  ui.error = null;
  ui.isInitializing = false;
  deals.value = [];
  companyOptions.value =
    !forceReloadReferences && cachedCompaniesAccountId === resolvedAccountId
      ? cachedCompanyOptions
      : [];
  resetForms();
  isCreating.value = false;
  openDealKeys.value = [];
  if (!props.currentChat?.id || !canManageDeals.value) return;

  ui.isInitializing = true;

  try {
    if (!agents.value?.length && !agentsUIFlags.value?.isFetching) {
      await store.dispatch('agents/get');
    }
    if (!teams.value?.length) await store.dispatch('teams/get');

    const shouldLoadReferences =
      forceReloadReferences || loadedReferencesAccountId !== resolvedAccountId;
    const shouldLoadCompanies =
      forceReloadReferences || cachedCompaniesAccountId !== resolvedAccountId;

    const referencesPromise = shouldLoadReferences
      ? Promise.all([
          referencesStore.loadPipelines(),
          referencesStore.loadTaskStatuses(),
          referencesStore.loadTaskTypes(),
          referencesStore.loadFieldDefinitions('deal'),
          referencesStore.loadFieldDefinitions('task'),
        ]).then(() => {
          loadedReferencesAccountId = resolvedAccountId;
        })
      : Promise.resolve();

    const companiesPromise = shouldLoadCompanies
      ? loadCompanies().then(nextCompanies => {
          cachedCompaniesAccountId = resolvedAccountId;
          cachedCompanyOptions = nextCompanies;
          return nextCompanies;
        })
      : Promise.resolve(cachedCompanyOptions);

    const [, nextCompanyOptions, nextDeals] = await Promise.all([
      referencesPromise,
      companiesPromise,
      loadDeals(context),
    ]);
    if (!isCurrent()) return;

    companyOptions.value = nextCompanyOptions;
    deals.value = nextDeals;
    isCreating.value = false;
    setDealForms();
    openDealKeys.value = deals.value.length ? [dealKey(deals.value[0])] : [];
  } catch (error) {
    if (isCurrent()) ui.error = error;
  } finally {
    if (isCurrent()) ui.isInitializing = false;
  }
};

const isDealOpen = key => openDealKeys.value.includes(key);

const toggleDeal = key => {
  openDealKeys.value = isDealOpen(key)
    ? openDealKeys.value.filter(openKey => openKey !== key)
    : [...openDealKeys.value, key];
};

const scrollDealsToTop = async () => {
  await nextTick();

  const scheduleFrame =
    typeof window !== 'undefined' && window.requestAnimationFrame
      ? window.requestAnimationFrame
      : callback => callback();
  scheduleFrame(() => {
    scrollContainer.value?.scrollTo?.({ top: 0, behavior: 'smooth' });
  });
};

const startCreateDeal = () => {
  if (!canManageDeals.value || savingDealKey.value) return;

  isCreating.value = true;
  setNewDealForm();
  if (!isDealOpen(NEW_DEAL_KEY)) {
    openDealKeys.value = [NEW_DEAL_KEY, ...openDealKeys.value];
  }
  scrollDealsToTop();
};
defineExpose({ startCreateDeal });

const cancelCreateDeal = () => {
  if (savingDealKey.value) return;

  isCreating.value = false;
  delete forms[NEW_DEAL_KEY];
  openDealKeys.value = openDealKeys.value.filter(key => key !== NEW_DEAL_KEY);
};

const handleHeaderAction = key => {
  if (key === 'new_deal') {
    startCreateDeal();
  }
};

const pipelineForForm = form =>
  referencesStore.pipelines.find(
    pipeline => Number(pipeline.id) === Number(form?.pipelineId)
  );

const stageForForm = form =>
  (pipelineForForm(form)?.stages || []).find(
    stage => Number(stage.id) === Number(form?.stageId)
  );

const accordionTitle = item => {
  if (item.isNew) return t('CRM.DEALS.NEW_DEAL');

  return item.deal?.title || t('CRM.DEALS.TABLE.TITLE');
};

const accordionMeta = item => {
  const form = forms[item.key];
  if (!form) return '';

  return [
    pipelineForForm(form)?.name,
    stageForForm(form)?.name,
    formatDealAmount({
      amount: form.amount,
      currency: form.currency,
      locale: locale.value,
    }),
  ]
    .filter(Boolean)
    .join(' · ');
};

const stageColorForItem = item => {
  const form = forms[item.key];
  return stageForForm(form)?.color || DEFAULT_STAGE_COLOR;
};

const syncStageAfterPipelineChange = form => {
  const pipeline = pipelineForForm(form);
  const defaultStage = defaultStageForPipeline(pipeline);

  if (
    !pipeline?.stages?.some(stage => Number(stage.id) === Number(form.stageId))
  ) {
    form.stageId = defaultStage?.id || '';
  }
};

const dealFieldLabelByKey = computed(() =>
  dealFieldDefinitions.value.reduce((result, definition) => {
    if (definition?.key && definition?.label) {
      result[definition.key] = definition.label;
    }
    return result;
  }, {})
);

const clearSidebarDealFormErrors = key => {
  delete dealFormErrorsByKey[key];
};

const formatSidebarErrorMessage = error => {
  const responseData = error?.response?.data;
  const hasValidationPayload =
    error?.response?.status === 422 ||
    Boolean(responseData?.error) ||
    Boolean(responseData?.message) ||
    Boolean(responseData?.details) ||
    Boolean(responseData?.field_errors) ||
    Boolean(responseData?.fieldErrors) ||
    Boolean(responseData?.errors);
  if (hasValidationPayload) {
    return formatCrmErrorMessage(error, t, {
      fieldLabels: dealFieldLabelByKey.value,
    });
  }
  return (
    error?.message ||
    formatCrmErrorMessage(error, t, { fieldLabels: dealFieldLabelByKey.value })
  );
};

const buildPayload = (form, { isExisting = false } = {}) => {
  const amountMinor = isEmptyDealAmount(form.amount)
    ? null
    : majorAmountToMinor(form.amount);
  const payload = compactPayload({
    amount_minor: amountMinor === null ? undefined : amountMinor,
    company_id: form.companyId ? Number(form.companyId) : undefined,
    contact_ids: form.contactIds.map(Number),
    closing_reasons: normalizedTextValues(form.closingReasons),
    currency:
      form.currency || (amountMinor !== null ? defaultDealCurrency : undefined),
    custom_attributes: form.customAttributes,
    description: form.description || undefined,
    expected_close_on: form.expectedCloseOn || undefined,
    external_ref: form.externalRef || undefined,
    originating_communication_thread_id: form.originatingCommunicationThreadId
      ? Number(form.originatingCommunicationThreadId)
      : undefined,
    originating_conversation_id: form.originatingConversationId
      ? Number(form.originatingConversationId)
      : undefined,
    owner_id: form.ownerId ? Number(form.ownerId) : undefined,
    pipeline_id: Number(form.pipelineId),
    primary_contact_id: form.primaryContactId
      ? Number(form.primaryContactId)
      : undefined,
    stage_id: form.stageId ? Number(form.stageId) : undefined,
    team_id: form.teamId ? Number(form.teamId) : undefined,
    title: form.title.trim(),
    win_probability:
      form.winProbability === '' || form.winProbability === null
        ? undefined
        : Number(form.winProbability),
  });

  if (isExisting) {
    payload.amount_minor = amountMinor;
  }

  return payload;
};

const upsertDeal = deal => {
  const index = deals.value.findIndex(
    item => Number(item.id) === Number(deal.id)
  );
  const nextDeals = [...deals.value];

  if (index === -1) {
    nextDeals.unshift(deal);
  } else {
    nextDeals.splice(index, 1, deal);
  }

  deals.value = sortCrmDealsForContext(
    nextDeals,
    currentDealSourceContext.value
  );
};

const refreshCrmSidebarCounters = () => {
  Promise.allSettled([
    referencesStore.loadPipelines(),
    store.dispatch('fetchSidebarUnreadCounts'),
  ]);
};

const dealForKey = key =>
  deals.value.find(deal => dealKey(deal) === key) || null;

const isConflictError = error => isStaleCrmError(error);

const reloadDealConflict = (
  itemKey = dealConflictKey.value,
  mutationOwner = null
) => {
  const dealId = Number(dealForKey(itemKey)?.id);
  const owner = mutationOwner || {
    contextKey: currentSidebarContextKey.value,
    generation: dealMutationGeneration,
  };
  const isCurrentOwner = () =>
    isSidebarMounted &&
    owner.generation === dealMutationGeneration &&
    owner.contextKey === currentSidebarContextKey.value &&
    dealConflictKey.value === itemKey;

  return reloadConflict({
    recordId: dealId,
    isCurrentRecord: requestedId =>
      isCurrentOwner() && Number(dealForKey(itemKey)?.id) === requestedId,
    loadAuthoritative: async requestedId => {
      const response = await CrmDealsAPI.show(requestedId);
      return normalizePayload(response.data);
    },
    applyAuthoritative: authoritativeDeal => {
      if (!isCurrentOwner()) return;
      // There is no realtime subscription in this sidebar. Conflict reloads
      // are authoritative while the local form remains the retry draft.
      upsertDeal(authoritativeDeal);
    },
  });
};

const saveDeal = async item => {
  if (!canManageDeals.value || savingDealKey.value) return;

  const form = forms[item.key];
  if (!form || !form.title.trim() || !form.pipelineId || !form.stageId) return;

  dealMutationGeneration += 1;
  const mutationOwner = {
    contextKey: currentSidebarContextKey.value,
    generation: dealMutationGeneration,
  };
  const isCurrentMutation = () =>
    isSidebarMounted &&
    mutationOwner.generation === dealMutationGeneration &&
    mutationOwner.contextKey === currentSidebarContextKey.value;
  savingDealKey.value = item.key;

  const existingDeal = item.deal?.id ? dealForKey(item.key) || item.deal : null;
  const targetStage = stageForForm(form);
  const stageChanging =
    !existingDeal?.id || Number(form.stageId) !== Number(existingDeal.stageId);

  if (stageChanging) {
    const closingReasons = await collectClosingReasonsForStage({
      deal: existingDeal,
      form,
      targetStage,
    });

    if (!isCurrentMutation() || isStageReasonCancelled(closingReasons)) {
      if (isCurrentMutation()) savingDealKey.value = '';
      return;
    }

    form.closingReasons = closingReasons;
  }

  clearSidebarDealFormErrors(item.key);
  let appliedUpdatePayload = null;

  try {
    const payload = buildPayload(form, {
      isExisting: Boolean(existingDeal?.id),
    });
    let savedDeal;

    if (existingDeal?.id) {
      const currentStageId = existingDeal.stageId;
      const {
        closing_reasons: _closingReasons,
        stage_id: _stageId,
        ...draftUpdatePayload
      } = payload;
      const canReuseAppliedUpdate =
        dealConflict.active &&
        dealConflict.hasAuthoritative &&
        dealConflictKey.value === item.key &&
        JSON.stringify(dealConflictAppliedUpdatePayload.value) ===
          JSON.stringify(draftUpdatePayload);

      if (canReuseAppliedUpdate) {
        savedDeal = existingDeal;
        appliedUpdatePayload = draftUpdatePayload;
      } else {
        const response = await CrmDealsAPI.update(existingDeal.id, {
          ...draftUpdatePayload,
          lock_version: existingDeal.lockVersion,
        });
        if (!isCurrentMutation()) return;
        savedDeal = normalizePayload(response.data);
        upsertDeal(savedDeal);
        appliedUpdatePayload = draftUpdatePayload;
      }

      if (Number(form.stageId) !== Number(currentStageId) && form.stageId) {
        const transitionResponse = await CrmDealsAPI.transitionStage(
          savedDeal.id,
          {
            closing_reasons: form.closingReasons,
            lock_version: savedDeal.lockVersion,
            stage_id: Number(form.stageId),
          }
        );
        if (!isCurrentMutation()) return;
        savedDeal = normalizePayload(transitionResponse.data);
      }
    } else {
      const response = await CrmDealsAPI.create(payload);
      if (!isCurrentMutation()) return;
      savedDeal = normalizePayload(response.data);
      isCreating.value = false;
      delete forms[NEW_DEAL_KEY];
    }

    if (!isCurrentMutation()) return;
    upsertDeal(savedDeal);
    refreshCrmSidebarCounters();
    forms[dealKey(savedDeal)] = formFromDeal(savedDeal);
    openDealKeys.value = [dealKey(savedDeal)];
    dealConflictKey.value = '';
    dealConflictAppliedUpdatePayload.value = null;
    resetDealConflict();
    useAlert(
      item.deal?.id
        ? t('CRM.DEALS.SUCCESS_UPDATED')
        : t('CRM.DEALS.SUCCESS_CREATED')
    );
  } catch (error) {
    if (!isCurrentMutation()) return;
    if (item.deal?.id && isConflictError(error)) {
      dealConflictKey.value = item.key;
      dealConflictAppliedUpdatePayload.value = appliedUpdatePayload;
      markDealConflictStale();
      const conflictIsCurrent = await reloadDealConflict(
        item.key,
        mutationOwner
      );
      if (conflictIsCurrent && isCurrentMutation()) {
        useAlert(formatCrmErrorMessage(error, t));
      }
      return;
    }

    const crmError = extractCrmError(error);
    if (
      crmError.status === 422 ||
      crmError.code === 'VALIDATION_ERROR' ||
      crmError.code === 'DEAL_STAGE_REQUIRES_FIELDS' ||
      Boolean(crmError.rawDetails) ||
      Boolean(crmError.rawErrors?.length)
    ) {
      const messages = extractCrmValidationErrors(error, t, {
        fieldLabels: dealFieldLabelByKey.value,
      });
      dealFormErrorsByKey[item.key] = messages.length
        ? messages
        : [formatSidebarErrorMessage(error)];
    }
    useAlert(formatSidebarErrorMessage(error));
  } finally {
    if (isCurrentMutation()) savingDealKey.value = '';
  }
};

watch(
  () => [currentSidebarContextKey.value, canManageDeals.value],
  initializeSidebar,
  { immediate: true }
);

watch(dealFieldDefinitions, definitions => {
  if (!definitions.length) return;

  Object.keys(forms).forEach(key => {
    forms[key].customAttributes = mergeMissingDefaultCustomAttributes(
      forms[key].customAttributes,
      definitions
    );
  });
});

onBeforeUnmount(() => {
  isSidebarMounted = false;
  sidebarInitializationGeneration += 1;
  invalidateDealMutations();
});
</script>

<template>
  <div class="flex h-full min-w-0 flex-1 flex-col">
    <SidebarActionsHeader
      :title="$t('CRM.DEALS.SIDEBAR_TITLE')"
      :buttons="headerButtons"
      @click="handleHeaderAction"
      @close="emit('close')"
    />

    <div
      ref="scrollContainer"
      class="flex min-h-0 flex-1 flex-col overflow-y-auto pb-5"
    >
      <div v-if="ui.isInitializing" class="flex justify-center py-12">
        <Spinner class="!h-8 !w-8" />
      </div>

      <SchedulingErrorState
        v-else-if="ui.error"
        class="m-4"
        :title="$t('CRM.ERRORS.LOAD_TITLE')"
        :description="formatCrmErrorMessage(ui.error, t)"
        @retry="() => initializeSidebar({ forceReloadReferences: true })"
      />

      <div v-else>
        <div
          v-if="hasMetaAdReferral"
          class="m-4 overflow-hidden rounded-xl border border-n-blue-4 bg-n-blue-2 text-xs text-n-blue-12 dark:border-n-blue-7/70 dark:bg-n-blue-3/25"
          data-test-id="crm-meta-ad-referral"
        >
          <button
            type="button"
            class="flex w-full items-start gap-2 px-4 py-2.5 text-left hover:bg-n-blue-3/60 rtl:text-right dark:hover:bg-n-blue-4/20"
            :aria-expanded="metaAdReferralExpanded"
            @click="metaAdReferralExpanded = !metaAdReferralExpanded"
          >
            <span
              class="i-lucide-megaphone mt-0.5 size-4 shrink-0 text-n-blue-9"
              aria-hidden="true"
            />
            <span class="min-w-0 flex-1">
              <span class="flex flex-wrap items-center gap-1.5 font-medium">
                <span>{{ $t('CRM.DEALS.META_AD_REFERRAL.TITLE') }}</span>
                <span
                  class="rounded-full border border-n-blue-4 bg-n-blue-3 px-2 py-0.5 text-[11px] font-medium text-n-blue-11 dark:border-n-blue-6 dark:bg-n-blue-4/30"
                >
                  {{ metaAdReferralProviderLabel }}
                </span>
              </span>
              <span
                v-if="metaAdReferralSummary"
                class="mt-0.5 block truncate text-[11px] text-n-blue-11"
              >
                {{ metaAdReferralSummary }}
              </span>
            </span>
            <span
              class="i-lucide-chevron-down mt-0.5 size-4 shrink-0 text-n-blue-9 transition-transform"
              :class="{ 'rotate-180': metaAdReferralExpanded }"
              aria-hidden="true"
            />
          </button>

          <div
            v-show="metaAdReferralExpanded"
            class="border-t border-n-blue-4/70 px-4 pb-3 pt-2 dark:border-n-blue-7/60"
          >
            <p class="mb-2 text-[11px] leading-4 text-n-blue-11">
              {{ $t('CRM.DEALS.META_AD_REFERRAL.HELP_TEXT') }}
            </p>
            <div v-if="metaAdReferralHeadline" class="font-medium">
              {{ metaAdReferralHeadline }}
            </div>
            <div
              v-if="metaAdReferralBody"
              class="mt-0.5 leading-4 text-n-blue-11"
            >
              {{ metaAdReferralBody }}
            </div>
            <a
              v-if="metaAdReferralSourceUrl"
              :href="metaAdReferralSourceUrl"
              target="_blank"
              rel="noopener noreferrer"
              class="mt-2 inline-flex max-w-full items-center gap-1 rounded-md border border-n-blue-4 bg-n-blue-1 px-2 py-1 text-[11px] font-medium text-n-blue-11 hover:bg-n-blue-3 dark:border-n-blue-7 dark:bg-transparent"
            >
              <span class="i-lucide-external-link size-3" aria-hidden="true" />
              <span class="truncate">
                {{ metaAdReferralDisplayUrl || metaAdReferralSourceUrl }}
              </span>
            </a>
            <dl v-if="metaAdReferralRows.length" class="mt-2 grid gap-1.5">
              <div
                v-for="row in metaAdReferralRows"
                :key="row.key"
                class="grid grid-cols-[7rem_minmax(0,1fr)] gap-2"
              >
                <dt class="text-n-blue-10">{{ row.label }}</dt>
                <dd
                  class="break-words font-mono text-[11px] leading-4 text-n-blue-12"
                  :title="row.value"
                >
                  {{ row.value }}
                </dd>
              </div>
            </dl>
          </div>
        </div>

        <div
          v-if="!deals.length && !isCreating"
          class="flex flex-col items-start gap-3 px-4 py-6 text-sm text-n-slate-11"
          data-testid="crm-empty-deals-state"
        >
          <p class="m-0">{{ $t('CRM.DEALS.EMPTY_TITLE') }}</p>
          <Button
            v-if="canManageDeals"
            size="sm"
            color="blue"
            icon="i-lucide-plus"
            data-testid="crm-empty-create-deal"
            :label="$t('CRM.DEALS.NEW_DEAL')"
            @click="startCreateDeal"
          />
        </div>

        <section
          v-for="item in accordionItems"
          :key="item.key"
          class="border-b border-n-weak bg-n-solid-1"
        >
          <div
            v-if="item.isNew"
            class="flex min-w-0 items-center justify-between gap-2 pe-3"
          >
            <button
              type="button"
              class="flex min-w-0 flex-1 p-0 text-left hover:bg-n-alpha-1 rtl:text-right"
              @click="toggleDeal(item.key)"
            >
              <span
                class="my-0.5 w-1 shrink-0 self-stretch rounded-full"
                :style="{ backgroundColor: stageColorForItem(item) }"
              />
              <span
                class="flex min-w-0 flex-1 items-start justify-between gap-3 py-2.5 pe-2 ps-3"
              >
                <span class="min-w-0">
                  <span
                    class="block truncate text-sm font-medium text-n-slate-12"
                  >
                    {{ accordionTitle(item) }}
                  </span>
                  <span
                    class="block truncate text-xs leading-5 text-n-slate-11"
                  >
                    {{ accordionMeta(item) }}
                  </span>
                </span>
              </span>
            </button>
            <Button
              size="xs"
              color="slate"
              variant="faded"
              icon="i-lucide-x"
              data-testid="crm-header-cancel-create-deal"
              :disabled="!!savingDealKey"
              :label="$t('CRM.GENERAL.CANCEL')"
              @click="cancelCreateDeal"
            />
          </div>
          <button
            v-else
            type="button"
            class="flex w-full p-0 text-left hover:bg-n-alpha-1 rtl:text-right"
            @click="toggleDeal(item.key)"
          >
            <span
              class="my-0.5 w-1 shrink-0 self-stretch rounded-full"
              :style="{ backgroundColor: stageColorForItem(item) }"
            />
            <span
              class="flex min-w-0 flex-1 items-start justify-between gap-3 py-2.5 pe-4 ps-3"
            >
              <span class="min-w-0">
                <span
                  class="block truncate text-sm font-medium text-n-slate-12"
                >
                  {{ accordionTitle(item) }}
                </span>
                <span class="block truncate text-xs leading-5 text-n-slate-11">
                  {{ accordionMeta(item) }}
                </span>
              </span>
              <span
                class="i-lucide-chevron-down mt-0.5 size-4 shrink-0 text-n-slate-10 transition-transform"
                :class="{ 'rotate-180': isDealOpen(item.key) }"
              />
            </span>
          </button>

          <div
            v-show="isDealOpen(item.key)"
            class="border-t border-n-weak px-4 py-3"
          >
            <div v-if="forms[item.key]" class="grid gap-3">
              <div class="crm-deal-drawer-form">
                <CrmConflictNotice
                  v-if="dealConflict.active && dealConflictKey === item.key"
                  :is-reloading="dealConflict.isReloading"
                  :is-retrying="savingDealKey === item.key"
                  :reload-failed="dealConflict.reloadFailed"
                  :retry-ready="dealConflict.hasAuthoritative"
                  @reload="reloadDealConflict(item.key)"
                  @retry="saveDeal(item)"
                />
                <section
                  v-if="dealFormErrorsByKey[item.key]?.length"
                  role="alert"
                  data-test="crm-sidebar-deal-validation-error"
                  class="grid gap-1.5 rounded-xl border border-n-ruby-6 bg-n-ruby-2 p-3 text-sm text-n-slate-12"
                >
                  <div class="flex items-start justify-between gap-2">
                    <div class="flex items-start gap-2">
                      <Icon
                        icon="i-lucide-circle-alert"
                        class="mt-0.5 size-4 shrink-0 text-n-ruby-11"
                      />
                      <div class="grid gap-1">
                        <strong>{{
                          $t('CRM.DEALS.VALIDATION_ERROR_TITLE')
                        }}</strong>
                        <ul
                          v-if="dealFormErrorsByKey[item.key].length > 1"
                          class="mb-0 grid list-disc gap-1 pl-4 text-n-slate-11"
                        >
                          <li
                            v-for="message in dealFormErrorsByKey[item.key]"
                            :key="message"
                          >
                            {{ message }}
                          </li>
                        </ul>
                        <p v-else class="mb-0 text-n-slate-11">
                          {{ dealFormErrorsByKey[item.key][0] }}
                        </p>
                      </div>
                    </div>
                    <Button
                      size="xs"
                      color="slate"
                      variant="ghost"
                      icon="i-lucide-x"
                      :aria-label="$t('CRM.GENERAL.CLOSE')"
                      @click="clearSidebarDealFormErrors(item.key)"
                    />
                  </div>
                </section>
                <div
                  class="crm-deal-drawer-section crm-deal-drawer-section--top"
                >
                  <div class="crm-deal-drawer-row">
                    <label
                      class="crm-deal-drawer-label"
                      :for="`crm-conversation-deal-title-${item.key}`"
                    >
                      {{ $t('CRM.DEALS.FORM.TITLE') }}
                    </label>
                    <Input
                      :id="`crm-conversation-deal-title-${item.key}`"
                      class="crm-deal-drawer-control"
                      custom-input-class="!rounded-md !bg-n-alpha-black2"
                      :aria-label="$t('CRM.DEALS.FORM.TITLE')"
                      :model-value="forms[item.key].title"
                      size="sm"
                      @update:model-value="forms[item.key].title = $event"
                    />
                  </div>

                  <div class="crm-deal-drawer-status-grid">
                    <div class="crm-deal-drawer-row">
                      <label
                        class="crm-deal-drawer-label"
                        :for="`crm-conversation-deal-pipeline-${item.key}`"
                      >
                        {{ $t('CRM.DEALS.FORM.PIPELINE') }}
                      </label>
                      <SchedulingSelectField
                        :id="`crm-conversation-deal-pipeline-${item.key}`"
                        class="crm-deal-drawer-control crm-deal-drawer-select-control"
                        :aria-label="$t('CRM.DEALS.FORM.PIPELINE')"
                        :model-value="forms[item.key].pipelineId"
                        :options="pipelineOptions"
                        :placeholder="$t('CRM.DEALS.FORM.PIPELINE')"
                        dropdown-placement="auto"
                        @update:model-value="
                          value => {
                            forms[item.key].pipelineId = value;
                            syncStageAfterPipelineChange(forms[item.key]);
                          }
                        "
                      />
                    </div>

                    <div class="crm-deal-drawer-row">
                      <label
                        class="crm-deal-drawer-label"
                        :for="`crm-conversation-deal-stage-${item.key}`"
                      >
                        {{ $t('CRM.DEALS.FORM.STAGE') }}
                      </label>
                      <SchedulingSelectField
                        :id="`crm-conversation-deal-stage-${item.key}`"
                        class="crm-deal-drawer-control crm-deal-drawer-select-control"
                        :aria-label="$t('CRM.DEALS.FORM.STAGE')"
                        :model-value="forms[item.key].stageId"
                        :options="stageOptionsForForm(forms[item.key])"
                        :placeholder="$t('CRM.DEALS.FORM.STAGE')"
                        dropdown-placement="auto"
                        @update:model-value="forms[item.key].stageId = $event"
                      />
                    </div>

                    <div class="crm-deal-drawer-row">
                      <label
                        class="crm-deal-drawer-label"
                        :for="`crm-conversation-deal-owner-${item.key}`"
                      >
                        {{ $t('CRM.DEALS.FORM.OWNER') }}
                      </label>
                      <SchedulingSelectField
                        :id="`crm-conversation-deal-owner-${item.key}`"
                        class="crm-deal-drawer-control crm-deal-drawer-select-control"
                        :aria-label="$t('CRM.DEALS.FORM.OWNER')"
                        :model-value="forms[item.key].ownerId"
                        :options="ownerOptions"
                        :placeholder="$t('CRM.DEALS.FORM.OWNER')"
                        dropdown-placement="auto"
                        @update:model-value="forms[item.key].ownerId = $event"
                      />
                    </div>
                  </div>

                  <div
                    v-if="shouldShowTeamFieldForForm(forms[item.key])"
                    class="crm-deal-drawer-row"
                  >
                    <label
                      class="crm-deal-drawer-label"
                      :for="`crm-conversation-deal-team-${item.key}`"
                    >
                      {{ $t('CRM.DEALS.FORM.TEAM') }}
                    </label>
                    <SchedulingSelectField
                      :id="`crm-conversation-deal-team-${item.key}`"
                      class="crm-deal-drawer-control crm-deal-drawer-select-control"
                      :aria-label="$t('CRM.DEALS.FORM.TEAM')"
                      :model-value="forms[item.key].teamId"
                      :options="teamOptions"
                      :placeholder="$t('CRM.DEALS.FORM.TEAM')"
                      dropdown-placement="auto"
                      @update:model-value="forms[item.key].teamId = $event"
                    />
                  </div>

                  <div class="crm-deal-drawer-row">
                    <span class="crm-deal-drawer-label">
                      {{ $t('CRM.DEALS.FORM.EXPECTED_CLOSE_ON') }}
                    </span>
                    <SchedulingDateTimeField
                      class="crm-deal-drawer-control"
                      :aria-label="$t('CRM.DEALS.FORM.EXPECTED_CLOSE_ON')"
                      :model-value="forms[item.key].expectedCloseOn"
                      :placeholder="$t('CRM.DEALS.FORM.EXPECTED_CLOSE_ON')"
                      type="date"
                      @update:model-value="
                        forms[item.key].expectedCloseOn = $event
                      "
                    />
                  </div>

                  <div class="crm-deal-drawer-row">
                    <label
                      class="crm-deal-drawer-label"
                      :for="`crm-conversation-deal-amount-${item.key}`"
                    >
                      {{ $t('CRM.DEALS.FORM.AMOUNT') }}
                    </label>
                    <div
                      class="crm-deal-drawer-control crm-deal-drawer-amount-control"
                    >
                      <SchedulingCurrencyAmountInput
                        :id="`crm-conversation-deal-amount-${item.key}`"
                        v-model:amount="forms[item.key].amount"
                        v-model:currency="forms[item.key].currency"
                        :aria-label="$t('CRM.DEALS.FORM.AMOUNT')"
                        :currencies="dealCurrencyOptions"
                        :currency-aria-label="$t('CRM.DEALS.FORM.CURRENCY')"
                        size="sm"
                        step="1"
                      />
                    </div>
                  </div>

                  <div v-if="companiesEnabled" class="crm-deal-drawer-row">
                    <label
                      class="crm-deal-drawer-label"
                      :for="`crm-conversation-deal-company-${item.key}`"
                    >
                      {{ $t('CRM.DEALS.FORM.COMPANY') }}
                    </label>
                    <SchedulingSelectField
                      :id="`crm-conversation-deal-company-${item.key}`"
                      class="crm-deal-drawer-control crm-deal-drawer-select-control"
                      :aria-label="$t('CRM.DEALS.FORM.COMPANY')"
                      :model-value="forms[item.key].companyId"
                      :options="companyOptions"
                      :placeholder="$t('CRM.DEALS.FORM.COMPANY')"
                      dropdown-placement="auto"
                      @update:model-value="forms[item.key].companyId = $event"
                    />
                  </div>
                </div>

                <CrmCustomFieldsSection
                  :definitions="dealFieldDefinitions"
                  :framed="false"
                  layout="rows"
                  :model-value="forms[item.key].customAttributes"
                  @update:model-value="
                    forms[item.key].customAttributes = $event
                  "
                />

                <div class="crm-deal-drawer-section">
                  <div class="crm-deal-drawer-row crm-deal-drawer-row--start">
                    <label
                      class="crm-deal-drawer-label"
                      :for="`crm-conversation-deal-description-${item.key}`"
                    >
                      {{ $t('CRM.DEALS.FORM.DESCRIPTION') }}
                    </label>
                    <TextArea
                      :id="`crm-conversation-deal-description-${item.key}`"
                      class="crm-deal-drawer-control"
                      :aria-label="$t('CRM.DEALS.FORM.DESCRIPTION')"
                      :model-value="forms[item.key].description"
                      auto-height
                      custom-text-area-wrapper-class="!rounded-md !border-n-weak !bg-n-alpha-black2 !px-2 !py-1 hover:!border-n-slate-6"
                      min-height="3rem"
                      @update:model-value="forms[item.key].description = $event"
                    />
                  </div>
                </div>
              </div>

              <CrmDealTasksPanel
                v-if="item.deal?.id"
                :assignees="ownerOptions"
                :can-manage-tasks="canManageTasks"
                create-action-icon-only
                :deal="item.deal"
                :statuses="taskStatuses"
                :task-field-definitions="taskFieldDefinitions"
                :task-types="taskTypes"
              />

              <div class="flex items-center justify-end gap-2">
                <Button
                  v-if="item.isNew"
                  size="sm"
                  color="slate"
                  variant="faded"
                  data-testid="crm-cancel-create-deal"
                  :disabled="!!savingDealKey"
                  :label="$t('CRM.GENERAL.CANCEL')"
                  @click="cancelCreateDeal"
                />
                <Button
                  v-if="canManageDeals"
                  size="sm"
                  color="blue"
                  data-testid="crm-submit-deal"
                  :is-loading="savingDealKey === item.key"
                  :disabled="
                    !!savingDealKey ||
                    dealConflict.active ||
                    !forms[item.key].title.trim() ||
                    !forms[item.key].pipelineId ||
                    !forms[item.key].stageId
                  "
                  :label="
                    item.isNew
                      ? $t('CRM.GENERAL.CREATE')
                      : $t('CRM.GENERAL.SAVE')
                  "
                  @click="saveDeal(item)"
                />
              </div>
            </div>
          </div>
        </section>
      </div>
    </div>
    <CrmClosingReasonDialog ref="closingReasonDialogRef" />
  </div>
</template>

<style scoped>
.crm-deal-drawer-form {
  @apply grid gap-3;
}

.crm-deal-drawer-section {
  @apply grid gap-2 border-t border-n-weak pt-3;
}

.crm-deal-drawer-section:first-of-type {
  @apply border-t-0 pt-0;
}

.crm-deal-drawer-status-grid {
  @apply grid gap-2;
}

.crm-deal-drawer-status-grid :deep(button) {
  @apply min-w-0;
}

.crm-deal-drawer-row {
  display: grid;
  gap: 0.375rem;
  min-width: 0;
}

.crm-deal-drawer-label {
  @apply mb-0 min-w-0 text-[13px] font-medium leading-4 text-n-slate-12;
}

.crm-deal-drawer-control,
.crm-deal-drawer-form :deep(.crm-deal-drawer-control) {
  width: 100%;
  min-width: 0;
}

.crm-deal-drawer-form :deep(.crm-deal-drawer-control input),
.crm-deal-drawer-form :deep(.crm-deal-drawer-control select),
.crm-deal-drawer-form
  :deep(.crm-deal-drawer-control .reka-date-time-picker__trigger),
.crm-deal-drawer-form :deep(.crm-deal-drawer-select-control button) {
  @apply border border-n-weak bg-n-alpha-black2 text-sm font-normal text-n-slate-12 shadow-none outline outline-1 outline-transparent transition-colors duration-150 !important;
  border-radius: 0.375rem !important;
  min-height: 2rem !important;
}

.crm-deal-drawer-form :deep(.crm-deal-drawer-control input),
.crm-deal-drawer-form :deep(.crm-deal-drawer-control select),
.crm-deal-drawer-form
  :deep(.crm-deal-drawer-control .reka-date-time-picker__trigger),
.crm-deal-drawer-form :deep(.crm-deal-drawer-select-control button) {
  height: 2rem !important;
}

.crm-deal-drawer-form
  :deep(.crm-deal-drawer-control:not(.crm-deal-drawer-amount-control) input) {
  @apply px-2 py-1 !important;
}

.crm-deal-drawer-form :deep(.crm-deal-drawer-amount-control input) {
  @apply py-1 pr-2 !important;
  border-bottom-right-radius: 0 !important;
  border-top-right-radius: 0 !important;
  padding-left: 2rem !important;
}

.crm-deal-drawer-form :deep(.crm-deal-drawer-amount-control select) {
  border-bottom-left-radius: 0 !important;
  border-top-left-radius: 0 !important;
}

.crm-deal-drawer-form
  :deep(.crm-deal-drawer-control .reka-date-time-picker__trigger),
.crm-deal-drawer-form :deep(.crm-deal-drawer-select-control button) {
  @apply justify-start py-1 !important;
}

.crm-deal-drawer-form :deep(.crm-deal-drawer-control input:hover),
.crm-deal-drawer-form :deep(.crm-deal-drawer-control select:hover),
.crm-deal-drawer-form
  :deep(.crm-deal-drawer-control .reka-date-time-picker__trigger:hover),
.crm-deal-drawer-form :deep(.crm-deal-drawer-select-control button:hover) {
  @apply border-n-slate-6 bg-n-alpha-black2 outline-transparent !important;
}

.crm-deal-drawer-form :deep(.crm-deal-drawer-control input:focus),
.crm-deal-drawer-form :deep(.crm-deal-drawer-control select:focus),
.crm-deal-drawer-form
  :deep(.crm-deal-drawer-control .reka-date-time-picker__trigger:focus),
.crm-deal-drawer-form
  :deep(
    .crm-deal-drawer-control .reka-date-time-picker__trigger[data-state='open']
  ),
.crm-deal-drawer-form :deep(.crm-deal-drawer-select-control button:focus),
.crm-deal-drawer-form
  :deep(.crm-deal-drawer-select-control button[data-state='open']) {
  @apply border-n-weak bg-n-alpha-black2 outline-n-brand !important;
}

.crm-deal-drawer-form :deep(.crm-deal-drawer-control textarea) {
  @apply text-sm font-normal text-n-slate-12 !important;
}

/* The panel is 320-420px wide at every viewport size, so the label always sits
   above its field. The shared custom-field rows switch to two columns on a
   wide viewport; keep them stacked here as well. */
.crm-deal-drawer-form :deep(.crm-custom-fields-section-row) {
  grid-template-columns: minmax(0, 1fr);
}

.crm-deal-drawer-form
  :deep(
    .crm-custom-fields-section-row--start
      > .crm-custom-fields-section-label-block
  ) {
  padding-top: 0;
}
</style>

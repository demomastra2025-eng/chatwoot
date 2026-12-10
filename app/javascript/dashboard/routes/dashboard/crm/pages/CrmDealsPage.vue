<script setup>
import {
  computed,
  defineAsyncComponent,
  nextTick,
  onBeforeUnmount,
  onMounted,
  reactive,
  ref,
  watch,
} from 'vue';
import { useDebounceFn, useLocalStorage, useNow } from '@vueuse/core';
import { resolveWorkspaceTimezone } from 'dashboard/routes/dashboard/crm/helpers/workspaceTimezone';
import { useI18n } from 'vue-i18n';
import { onBeforeRouteLeave, useRoute, useRouter } from 'vue-router';

import CompanyAPI from 'dashboard/api/companies';
import ContactAPI from 'dashboard/api/contacts';
import CrmDealsAPI from 'dashboard/api/crm/deals';
import { useAlert } from 'dashboard/composables';
import { useMapGetter, useStore } from 'dashboard/composables/store';
import { usePolicy } from 'dashboard/composables/usePolicy';
import { FEATURE_FLAGS } from 'dashboard/featureFlags';
import {
  CRM_DEAL_MANAGE_PERMISSIONS,
  CRM_DEAL_VIEW_PERMISSIONS,
  CRM_TASK_MANAGE_PERMISSIONS,
} from 'dashboard/constants/permissions';
import Banner from 'dashboard/components-next/banner/Banner.vue';
import Button from 'dashboard/components-next/button/Button.vue';
import Checkbox from 'dashboard/components-next/checkbox/Checkbox.vue';
import Icon from 'dashboard/components-next/icon/Icon.vue';
import Input from 'dashboard/components-next/input/Input.vue';
import TextArea from 'dashboard/components-next/textarea/TextArea.vue';
import CrmClosingReasonDialog from 'dashboard/components-next/CRM/CrmClosingReasonDialog.vue';
import CrmConflictNotice from 'dashboard/components-next/CRM/CrmConflictNotice.vue';
import CrmCustomFieldsSection from 'dashboard/components-next/CRM/CrmCustomFieldsSection.vue';
import CrmDealBoard from 'dashboard/components-next/CRM/CrmDealBoard.vue';
import CrmDealAppointmentsPanel from 'dashboard/components-next/CRM/CrmDealAppointmentsPanel.vue';
import CrmDealFilterChips from 'dashboard/components-next/CRM/CrmDealFilterChips.vue';
import CrmDealLifecycleActions from 'dashboard/components-next/CRM/CrmDealLifecycleActions.vue';
import { resolveStageDisplayColor } from 'dashboard/stores/crm/stageColors';
import CrmDealStageMenu from 'dashboard/components-next/CRM/CrmDealStageMenu.vue';
import CrmPageSkeleton from 'dashboard/components-next/CRM/CrmPageSkeleton.vue';
import PaginationFooter from 'dashboard/components-next/pagination/PaginationFooter.vue';
import SchedulingDateTimeField from 'dashboard/components-next/Scheduling/SchedulingDateTimeField.vue';
import SchedulingCurrencyAmountInput from 'dashboard/components-next/Scheduling/SchedulingCurrencyAmountInput.vue';
import SchedulingCustomFieldAdvancedFilter from 'dashboard/components-next/Scheduling/SchedulingCustomFieldAdvancedFilter.vue';
import SchedulingEmptyState from 'dashboard/components-next/Scheduling/SchedulingEmptyState.vue';
import SchedulingEntityDateRangeFilter from 'dashboard/components-next/Scheduling/SchedulingEntityDateRangeFilter.vue';
import SchedulingErrorState from 'dashboard/components-next/Scheduling/SchedulingErrorState.vue';
import SchedulingMultiSelectFilter from 'dashboard/components-next/Scheduling/SchedulingMultiSelectFilter.vue';
import SchedulingPageHeader from 'dashboard/components-next/Scheduling/SchedulingPageHeader.vue';
import SchedulingRecordTable from 'dashboard/components-next/Scheduling/SchedulingRecordTable.vue';
import SchedulingSelectField from 'dashboard/components-next/Scheduling/SchedulingSelectField.vue';
import SchedulingViewSwitcher from 'dashboard/components-next/Scheduling/SchedulingViewSwitcher.vue';
import SelectMenu from 'dashboard/components-next/selectmenu/SelectMenu.vue';
import TagMultiSelectComboBox from 'dashboard/components-next/combobox/TagMultiSelectComboBox.vue';
import CreateCompanyDialog from 'dashboard/components-next/Companies/CompanyForm/CreateCompanyDialog.vue';
import CreateNewContactDialog from 'dashboard/components-next/Contacts/ContactsForm/CreateNewContactDialog.vue';
import {
  defaultStageForManualDeal,
  dealStageDisplayName,
} from 'dashboard/components-next/CRM/dealStageSelection';
import {
  formatDealAmount,
  isEmptyDealAmount,
  majorAmountToMinor,
  resolveDealAmountMajor,
} from 'dashboard/components-next/CRM/dealAmount';
import { useCrmReferencesStore } from 'dashboard/stores/crm/references';
import {
  buildDefaultCustomAttributes,
  mergeMissingDefaultCustomAttributes,
} from 'dashboard/stores/crm/customFieldDefaults';
import {
  buildAdvancedCustomFieldOperatorOptions,
  buildCustomFieldFilterOptions,
  buildCustomFieldFilterSummary,
  isAdvancedFilterableCustomFieldDefinition,
  isDiscreteFilterableCustomFieldDefinition,
  isFilterableCustomFieldDefinition,
  normalizeCustomFieldFilters,
} from 'dashboard/stores/crm/customFieldFilters';
import {
  buildLocalizedDateSearchAliases,
  buildLocalizedNumberSearchAlias,
  resolveCustomFieldEntries,
} from 'dashboard/stores/crm/customFieldFormatter';

import {
  compactPayload,
  extractCrmError,
  extractCrmValidationErrors,
  formatCrmErrorMessage,
  formatCrmMissingFieldLabels,
  normalizeMeta,
  normalizePayload,
} from 'dashboard/stores/crm/shared';
import {
  createDealListSortValueResolver,
  sortListRecords,
} from 'dashboard/routes/dashboard/crm/listSort';
import {
  filterVisibleBoardDeals,
  filterVisibleBoardStages,
  visibleBoardTotals,
} from 'dashboard/routes/dashboard/crm/boardVisibility';
import {
  amountsAfterDealUpdate,
  canRollbackOptimisticDeal,
  isDealVersionNewer,
  sortDealsForBoard,
  stageCountsAfterDealMove,
} from 'dashboard/routes/dashboard/crm/dealBoardState';
import {
  DuplicateContactException,
  ExceptionWithMessage,
} from 'shared/helpers/CustomErrors';
import { BUS_EVENTS } from 'shared/constants/busEvents';
import { emitter } from 'shared/helpers/mitt';
import { createLatestRequestGuard } from 'dashboard/routes/dashboard/crm/helpers/latestRequestGuard';
import {
  ALL_PIPELINES_FILTER_VALUE,
  buildNextDealListFilterState,
} from 'dashboard/routes/dashboard/crm/helpers/dealListFilterQuery';
import {
  assertCrmEditCurrent,
  buildDealUpdatePayload,
  createCrmConflictStateMachine,
  isStaleCrmError,
  rebaseSnapshotLockVersion,
} from 'dashboard/routes/dashboard/crm/conflictDraft';

const CrmDealConversationPanel = defineAsyncComponent(
  () => import('dashboard/components-next/CRM/CrmDealConversationPanel.vue')
);
const CrmDealTasksPanel = defineAsyncComponent(
  () => import('dashboard/components-next/CRM/CrmDealTasksPanel.vue')
);
const CrmTimelineFeed = defineAsyncComponent(
  () => import('dashboard/components-next/CRM/CrmTimelineFeed.vue')
);
const referencesStore = useCrmReferencesStore();
const store = useStore();
const route = useRoute();
const router = useRouter();
const isDealPage = computed(() => !!route.params?.dealId);
const { checkPermissions } = usePolicy();
const { locale, t } = useI18n();

const DEALS_PREFERENCES_STORAGE_KEY = 'crm-deals-page-preferences';
const DEALS_RETURN_SCROLL_STORAGE_KEY = 'crm-deals-return-scroll';
const MANUAL_BOARD_SORT_KEY = 'position';

const deals = ref([]);
const dealsMeta = ref({
  count: 0,
  hasMore: false,
  page: 1,
  perPage: 25,
  totalCount: 0,
});
const currentPresentation = ref('board');
const drawerOpen = ref(false);
const dealEditSnapshot = ref(null);
const {
  markStale: markDealConflictStale,
  reload: reloadConflict,
  reset: resetDealConflict,
  state: dealConflict,
} = createCrmConflictStateMachine();
let dealEditorGeneration = 0;
let dealSaveToken = 0;
let dealTimelineGeneration = 0;
const dealFormErrors = ref([]);
const pendingStageEntry = ref(null);
const stageRuleOverrideReason = ref('');
const closingReasonDialogRef = ref(null);
const dealActivityTab = ref('history');
const dealPageTab = ref('deal');
const hasVisitedDealTasksTab = ref(false);
const filterSearchTriggerRef = ref(null);
const filterPopoverOpen = ref(false);
const filterPopoverStyle = ref({});
const listCurrentPage = ref(1);
const bulkSelectionMode = ref(false);
const selectedDealIds = ref([]);
const dealsListScrollRef = ref(null);
const dealBoardRef = ref(null);
const timelineItems = ref([]);
const contactOptions = ref([]);
const companyOptions = ref([]);
const contactSearchQuery = ref('');
const companySearchQuery = ref('');
const createCompanyDialogRef = ref(null);
const createNewContactDialogRef = ref(null);
const selectedDeal = ref(null);
const lifecycleClock = useNow({ interval: 30000 });
const pendingCreateCustomFieldDefaultsHydration = ref(false);
const formBaselineSnapshot = ref('');
const customFieldFilters = ref({});
const customFieldFilterDraft = ref({});
const dealStageMutationTokens = new Map();
const pendingDealStageIds = reactive(new Set());
const listSort = ref({
  direction: '',
  key: '',
});
const boardSort = reactive({
  key: MANUAL_BOARD_SORT_KEY,
});
const boardSortDirections = reactive({});
const showLinkedConversationPanel = ref(false);
const dealConversationDraft = reactive({
  contactId: '',
  contextError: null,
  communicationThreadDisplayId: '',
  isLoadingCommunicationThread: false,
});
const communicationThreadsByContactId = ref({});
const hasRestoredPreferences = ref(false);
let restoredPreferencesAccountKey = null;
const persistedPreferencesByAccount = useLocalStorage(
  DEALS_PREFERENCES_STORAGE_KEY,
  {}
);

const LIST_PAGE_SIZE = 25;
const BOARD_DEALS_PER_STAGE = 8;
const defaultDealCurrency = 'KZT';

const filters = reactive({
  aiOnly: false,
  archived: false,
  companyId: '',
  contactId: '',
  dateRange: { from: '', to: '', type: '' },
  nextAction: '',
  ownerId: '',
  pipelineId: '',
  stageId: '',
  teamId: '',
  showInactive: false,
});
const filterDraft = reactive({
  archived: false,
  companyId: '',
  contactId: '',
  dateRange: { from: '', to: '', type: '' },
  nextAction: '',
  ownerId: '',
  pipelineId: '',
  stageId: '',
  teamId: '',
  showInactive: false,
});
const listQuickFilters = reactive({
  q: '',
});

const form = reactive({
  amount: '',
  companyId: '',
  contactIds: [],
  closingReasons: [],
  currency: '',
  customAttributes: {},
  description: '',
  expectedCloseOn: '',
  externalRef: '',
  originatingCommunicationThreadDisplayId: '',
  originatingCommunicationThreadId: '',
  originatingConversationDisplayId: '',
  originatingConversationId: '',
  ownerId: '',
  pipelineId: '',
  primaryContactId: '',
  stageId: '',
  teamId: '',
  title: '',
  winProbability: '',
});

const ui = reactive({
  error: null,
  isLoading: true,
  isLoadMoreFailed: false,
  isLoadingMore: false,
  isSaving: false,
  isSavingComment: false,
  isTimelineLoading: false,
  timelineError: null,
});
// The deal page keeps its own loading and error state. Opening a deal must
// neither swap the (hidden) board for a skeleton nor leave an error behind on
// the board once the user comes back.
const dealPageError = ref(null);
const isDealLoading = ref(false);
// True once a full board/list request has been applied. A deal page opened by
// its URL starts without it, so there is no board to merge deals into yet.
const isDealListLoaded = ref(false);
let dealOpenGeneration = 0;
let dealsRequestGeneration = 0;
let dealsPageInitializationGeneration = 0;
let contactSearchGeneration = 0;
let companySearchGeneration = 0;
let suppressNextListSearchReload = false;

function formatConversationDisplayLabel(value) {
  return value ? `#${value}` : '';
}

const accountId = useMapGetter('getCurrentAccountId');
const getAccount = useMapGetter('accounts/getAccount');
const workspaceTimezone = computed(() => {
  const account = getAccount.value?.(Number(accountId.value));
  return resolveWorkspaceTimezone(
    dealsMeta.value.workspaceTimezone || account?.settings?.reporting_timezone
  );
});
const agents = useMapGetter('agents/getAgents');
const currentUser = useMapGetter('getCurrentUser');
const teams = useMapGetter('teams/getTeams');
const isFeatureEnabledonAccount = useMapGetter(
  'accounts/isFeatureEnabledonAccount'
);

const canManageDeals = computed(() =>
  checkPermissions(CRM_DEAL_MANAGE_PERMISSIONS)
);
const isTasksFeatureEnabled = computed(() =>
  isFeatureEnabledonAccount.value(accountId.value, FEATURE_FLAGS.CRM_TASKS)
);
const canManageTasks = computed(
  () =>
    isTasksFeatureEnabled.value && checkPermissions(CRM_TASK_MANAGE_PERMISSIONS)
);
const canAccessDealSettings = computed(
  () =>
    isFeatureEnabledonAccount.value(accountId.value, FEATURE_FLAGS.CRM_DEALS) &&
    checkPermissions([
      'administrator',
      'crm_settings_view',
      'crm_settings_manage',
    ])
);
const canViewDeals = computed(() =>
  checkPermissions(CRM_DEAL_VIEW_PERMISSIONS)
);
const companiesEnabled = computed(() =>
  isFeatureEnabledonAccount.value(accountId.value, FEATURE_FLAGS.COMPANIES)
);
const contactCreateOptionLabel = computed(() => {
  const name = contactSearchQuery.value.trim();
  if (!name) return '';

  return t('CRM.DEALS.FORM.CREATE_CONTACT_FROM_SEARCH');
});
const companyCreateOptionLabel = computed(() => {
  const name = companySearchQuery.value.trim();
  if (!name) return '';

  return t('CRM.DEALS.FORM.CREATE_COMPANY_FROM_SEARCH');
});
const linkedConversationId = computed(() => {
  const conversationId = Number(form.originatingConversationId);
  return Number.isFinite(conversationId) && conversationId > 0
    ? conversationId
    : 0;
});
const linkedConversationDisplayId = computed(() =>
  String(form.originatingConversationDisplayId || '').replace(/[^\d]/g, '')
);
const linkedCommunicationThreadId = computed(() => {
  const communicationThreadId = Number(form.originatingCommunicationThreadId);
  return Number.isFinite(communicationThreadId) && communicationThreadId > 0
    ? communicationThreadId
    : 0;
});
const linkedCommunicationThreadDisplayId = computed(() =>
  String(form.originatingCommunicationThreadDisplayId || '').replace(
    /[^\d]/g,
    ''
  )
);
const effectiveLinkedCommunicationThreadId = computed(
  () => linkedCommunicationThreadId.value
);
const effectiveLinkedCommunicationThreadDisplayId = computed(
  () =>
    linkedCommunicationThreadDisplayId.value ||
    String(dealConversationDraft.communicationThreadDisplayId || '').replace(
      /[^\d]/g,
      ''
    )
);
const canOpenLinkedConversation = computed(
  () =>
    !!linkedCommunicationThreadId.value ||
    !!linkedCommunicationThreadDisplayId.value ||
    !!dealConversationDraft.communicationThreadDisplayId ||
    !!linkedConversationId.value ||
    !!linkedConversationDisplayId.value
);
const archiveTooltip = computed(() =>
  selectedDeal.value?.archivedAt
    ? t('CRM.GENERAL.UNARCHIVE')
    : t('CRM.GENERAL.ARCHIVE')
);
let dealUiActionGeneration = 0;
let isComponentUnmounted = false;

const activePipelines = computed(() =>
  referencesStore.pipelines.filter(pipeline => pipeline.active !== false)
);

const pipelineOptions = computed(() =>
  referencesStore.pipelines.map(pipeline => ({
    icon: 'i-lucide-briefcase-business',
    label: pipeline.name,
    value: pipeline.id,
  }))
);

const defaultPipeline = computed(
  () =>
    activePipelines.value.find(pipeline => pipeline.default) ||
    activePipelines.value[0] ||
    null
);

const selectedPipeline = computed(
  () =>
    activePipelines.value.find(
      pipeline => Number(pipeline.id) === Number(filters.pipelineId)
    ) ||
    defaultPipeline.value ||
    null
);
const isPipelineSelectionPending = ref(true);

const loadPipelineReferences = () => referencesStore.loadPipelines();

const stageDisplayName = stage => dealStageDisplayName(stage, t);

const isAllPipelinesSelected = computed(
  () => String(filters.pipelineId) === ALL_PIPELINES_FILTER_VALUE
);

const selectedPipelineLabel = computed(() => {
  if (isAllPipelinesSelected.value) {
    return t('REPORTS_V2.SALES.ALL_PIPELINES');
  }
  return selectedPipeline.value?.name || t('CRM.DEALS.FORM.PIPELINE');
});

const pipelineFilterOptions = computed(() => {
  const options = activePipelines.value.map(pipeline => ({
    label: pipeline.name,
    value: String(pipeline.id),
  }));
  if (currentPresentation.value === 'list' && options.length > 0) {
    return [
      {
        label: t('REPORTS_V2.SALES.ALL_PIPELINES'),
        value: ALL_PIPELINES_FILTER_VALUE,
      },
      ...options,
    ];
  }
  return options;
});

const hasConcretePipeline = pipelineId =>
  activePipelines.value.some(
    pipeline => Number(pipeline.id) === Number(pipelineId)
  );

const resolveConcretePipelineId = pipelineId => {
  if (hasConcretePipeline(pipelineId)) {
    return pipelineId;
  }

  return defaultPipeline.value?.id || activePipelines.value[0]?.id || '';
};

const resolvePipelineFilterId = (
  pipelineId,
  presentation = currentPresentation.value
) => {
  if (
    presentation === 'list' &&
    String(pipelineId) === ALL_PIPELINES_FILTER_VALUE
  ) {
    return ALL_PIPELINES_FILTER_VALUE;
  }

  return resolveConcretePipelineId(pipelineId);
};

const isActivePipeline = pipelineId => {
  if (
    String(filters.pipelineId) === ALL_PIPELINES_FILTER_VALUE ||
    String(pipelineId) === ALL_PIPELINES_FILTER_VALUE
  ) {
    return String(filters.pipelineId) === String(pipelineId);
  }

  return Number(filters.pipelineId) === Number(pipelineId);
};

const stageOptions = computed(() =>
  (
    referencesStore.pipelines.find(
      pipeline => Number(pipeline.id) === Number(form.pipelineId)
    )?.stages || []
  ).map(stage => ({
    label: stageDisplayName(stage),
    stageColor: resolveStageDisplayColor(stage.color),
    value: stage.id,
  }))
);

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

const filterOwnerOptions = computed(() => [
  { label: t('REPORTS_V2.SALES.UNASSIGNED_OWNER'), value: 'none' },
  ...ownerOptions.value,
]);

const teamOptions = computed(() =>
  teams.value.map(team => ({
    label: team.name,
    value: team.id,
  }))
);

const shouldShowTeamField = computed(() => false);

const drawerModalClass = computed(() => {
  if (isDealPage.value) {
    return 'flex h-full w-full min-h-0 min-w-0 flex-col overflow-hidden bg-n-solid-2 lg:flex-row';
  }

  return [
    'mx-auto flex h-full w-full overflow-hidden rounded-xl border border-n-weak bg-n-solid-2 shadow-lg',
    showLinkedConversationPanel.value && !canOpenLinkedConversation.value
      ? 'max-w-[min(96rem,calc(100vw-1.5rem))] flex-col md:flex-row'
      : 'max-w-[min(30rem,calc(100vw-1.5rem))] flex-col',
  ];
});
const shouldRenderDealTasksPanel = computed(
  () =>
    drawerOpen.value &&
    (dealActivityTab.value === 'tasks' || hasVisitedDealTasksTab.value)
);

const filterStageOptions = computed(() => {
  const candidate = filterDraft.pipelineId || filters.pipelineId;
  if (String(candidate) === ALL_PIPELINES_FILTER_VALUE) {
    return [];
  }
  const pipelineId = resolveConcretePipelineId(candidate);
  const pipeline = activePipelines.value.find(
    item => Number(item.id) === Number(pipelineId)
  );

  return (pipeline?.stages || []).map(stage => ({
    label: stageDisplayName(stage),
    stageColor: resolveStageDisplayColor(stage.color),
    value: stage.id,
  }));
});

const boardStages = computed(() => {
  const concretePipelineId = isAllPipelinesSelected.value
    ? resolveConcretePipelineId('')
    : filters.pipelineId;
  const pipelines = concretePipelineId
    ? activePipelines.value.filter(
        pipeline => Number(pipeline.id) === Number(concretePipelineId)
      )
    : activePipelines.value;

  return pipelines.flatMap(pipeline =>
    (pipeline.stages || []).map(stage => ({
      color: resolveStageDisplayColor(stage.color),
      active: stage.active,
      code: stage.code,
      id: stage.id,
      label: stageDisplayName(stage),
      name: stageDisplayName(stage),
      outcome: stage.outcome,
      pipelineId: pipeline.id,
    }))
  );
});

const visibleBoardStages = computed(() =>
  filterVisibleBoardStages(boardStages.value, filters.showInactive)
);

const hasBoardStages = computed(() => boardStages.value.length > 0);

// The list stage menu shows the same names as the board and filters (the
// system "new" stage is «Неразобранное», not the raw stage name).
const listStageOptionsByPipelineId = computed(() =>
  activePipelines.value.reduce((result, pipeline) => {
    result[Number(pipeline.id)] = (pipeline.stages || []).map(stage => ({
      ...stage,
      name: stageDisplayName(stage),
    }));
    return result;
  }, {})
);

const listStageOptionsForDeal = deal =>
  listStageOptionsByPipelineId.value[Number(deal.pipelineId)] || [];

const normalizedTextValues = values => [
  ...new Set(
    (Array.isArray(values) ? values : [values])
      .map(value => String(value || '').trim())
      .filter(Boolean)
  ),
];
const closingReasonOptionsForStage = stage =>
  normalizedTextValues(stage?.closingReasonOptions);
const findStageById = stageId =>
  activePipelines.value
    .flatMap(pipeline => pipeline.stages || [])
    .find(stage => Number(stage.id) === Number(stageId));
const selectedDealStage = computed(() =>
  findStageById(selectedDeal.value?.stageId)
);
const selectedDealOutcome = computed(
  () => selectedDealStage.value?.outcome || 'open'
);
const latestUndoableTransition = computed(() => {
  if (!selectedDeal.value) return null;

  const latestTransition = timelineItems.value.find(item => {
    const event = item?.payload || {};
    return (
      item?.itemType === 'event' &&
      event.eventType === 'deal_stage_changed' &&
      event.meta?.commandType !== 'undo_transition'
    );
  });
  if (!latestTransition) return null;

  const event = latestTransition.payload;
  const occurredAt = new Date(latestTransition.occurredAt).getTime();
  const transitionAge = lifecycleClock.value.getTime() - occurredAt;
  const isCurrentStage =
    Number(event.afterData?.stageId) === Number(selectedDeal.value.stageId);
  const isRecent =
    Number.isFinite(occurredAt) &&
    transitionAge >= 0 &&
    transitionAge <= 15 * 60 * 1000;

  return isCurrentStage && isRecent ? event : null;
});
const shouldPromptForClosingReasons = stage =>
  stage?.outcome === 'lost' && closingReasonOptionsForStage(stage).length > 0;

const collectClosingReasonsForStage = async ({ targetStage, deal = null }) => {
  if (!targetStage) return [];
  if (!shouldPromptForClosingReasons(targetStage)) return [];

  return (
    closingReasonDialogRef.value?.open({
      currentReasons: normalizedTextValues(
        deal?.closingReasons || form.closingReasons
      ),
      kind: 'closing',
      targetStage,
    }) ?? []
  );
};

const isStageReasonSelectionCancelled = value =>
  value === null || value === closingReasonDialogRef.value?.CANCELLED;

const shouldRenderBoard = computed(
  () => currentPresentation.value === 'board' && hasBoardStages.value
);

const viewOptions = computed(() => [
  {
    icon: 'i-lucide-columns-3',
    label: t('CRM.VIEWS.BOARD'),
    value: 'board',
  },
  {
    icon: 'i-lucide-list',
    label: t('CRM.VIEWS.LIST'),
    value: 'list',
  },
]);

const boardSortOptions = computed(() => [
  {
    label: t('CRM.DEALS.BOARD.SORT.OPTIONS.NONE'),
    value: MANUAL_BOARD_SORT_KEY,
  },
  {
    label: t('CRM.DEALS.BOARD.SORT.OPTIONS.EXPECTED_CLOSE_ON'),
    value: 'expectedCloseOn',
  },
  {
    label: t('CRM.DEALS.BOARD.SORT.OPTIONS.UPDATED_AT'),
    value: 'updatedAt',
  },
  {
    label: t('CRM.DEALS.BOARD.SORT.OPTIONS.CREATED_AT'),
    value: 'createdAt',
  },
  {
    label: t('CRM.DEALS.BOARD.SORT.OPTIONS.AMOUNT'),
    value: 'amount',
  },
  {
    label: t('CRM.DEALS.BOARD.SORT.OPTIONS.TITLE'),
    value: 'title',
  },
]);

const boardSortDirectionOptions = computed(() => [
  {
    label: t('CRM.DEALS.BOARD.SORT.DIRECTIONS.ASC'),
    value: 'asc',
  },
  {
    label: t('CRM.DEALS.BOARD.SORT.DIRECTIONS.DESC'),
    value: 'desc',
  },
]);

const selectedBoardSortLabel = computed(
  () =>
    boardSortOptions.value.find(option => option.value === boardSort.key)
      ?.label || t('CRM.DEALS.BOARD.SORT.LABEL')
);

const boardSortDirectionLabels = computed(() => ({
  asc:
    boardSortDirectionOptions.value.find(option => option.value === 'asc')
      ?.label || '',
  desc:
    boardSortDirectionOptions.value.find(option => option.value === 'desc')
      ?.label || '',
}));

const tableColumns = computed(() => [
  ...(canManageDeals.value &&
  (bulkSelectionMode.value || selectedDealIds.value.length > 0)
    ? [
        {
          key: 'select',
          label: '',
          width: '24px',
        },
      ]
    : []),
  {
    key: 'title',
    label: t('CRM.DEALS.TABLE.TITLE'),
    width: '2fr',
    sortable: true,
    defaultSortDirection: 'asc',
  },
  {
    key: 'primaryContact',
    label: t('CRM.DEALS.TABLE.PRIMARY_CONTACT'),
    width: '1.35fr',
  },
  {
    key: 'company',
    label: t('CRM.DEALS.TABLE.COMPANY'),
    width: '1.35fr',
  },
  {
    key: 'stage',
    label: t('CRM.DEALS.TABLE.STAGE'),
    width: '1fr',
    sortable: true,
    defaultSortDirection: 'asc',
  },
  {
    key: 'amount',
    label: t('CRM.DEALS.TABLE.AMOUNT'),
    width: '1fr',
    align: 'end',
    sortable: true,
    defaultSortDirection: 'desc',
    headerClass: 'ltr:pr-4 rtl:pl-4',
    cellClass: 'ltr:pr-4 rtl:pl-4',
  },
]);

const dealFieldDefinitions = computed(
  () => referencesStore.dealFieldDefinitions
);
const pendingStageEntryFieldKeys = computed(
  () =>
    new Set(
      (pendingStageEntry.value?.missingFields || []).map(field => field.key)
    )
);
const pendingStageEntryCustomDefinitions = computed(() =>
  dealFieldDefinitions.value.filter(definition =>
    pendingStageEntryFieldKeys.value.has(definition.key)
  )
);
const stageEntryRequires = key =>
  !pendingStageEntry.value || pendingStageEntryFieldKeys.value.has(key);
const taskFieldDefinitions = computed(
  () => referencesStore.taskFieldDefinitions
);
const taskStatuses = computed(() => referencesStore.taskStatuses);
const taskTypes = computed(() => referencesStore.taskTypes);

const pipelineNameById = computed(() =>
  referencesStore.pipelines.reduce((result, pipeline) => {
    result[pipeline.id] = pipeline.name;
    return result;
  }, {})
);

const stageNameById = computed(() =>
  referencesStore.pipelines.reduce((result, pipeline) => {
    (pipeline.stages || []).forEach(stage => {
      result[stage.id] = stageDisplayName(stage);
    });
    return result;
  }, {})
);

const ownerNameById = computed(() =>
  agents.value.reduce((result, agent) => {
    result[agent.id] = agent.name || agent.email;
    return result;
  }, {})
);

const localeCode = computed(
  () => locale.value?.replace(/_/g, '-') || undefined
);

const customFieldFilterLabels = computed(() => ({
  noLabel: t('CHOICE_TOGGLE.NO'),
  operators: {
    after: t('SCHEDULING.CUSTOM_FIELD_FILTERS.OPERATORS.AFTER'),
    before: t('SCHEDULING.CUSTOM_FIELD_FILTERS.OPERATORS.BEFORE'),
    contains: t('SCHEDULING.CUSTOM_FIELD_FILTERS.OPERATORS.CONTAINS'),
    equals: t('SCHEDULING.CUSTOM_FIELD_FILTERS.OPERATORS.EQUALS'),
    greater_than: t('SCHEDULING.CUSTOM_FIELD_FILTERS.OPERATORS.GREATER_THAN'),
    is_not_present: t(
      'SCHEDULING.CUSTOM_FIELD_FILTERS.OPERATORS.IS_NOT_PRESENT'
    ),
    is_present: t('SCHEDULING.CUSTOM_FIELD_FILTERS.OPERATORS.IS_PRESENT'),
    less_than: t('SCHEDULING.CUSTOM_FIELD_FILTERS.OPERATORS.LESS_THAN'),
    on: t('SCHEDULING.CUSTOM_FIELD_FILTERS.OPERATORS.ON'),
  },
  yesLabel: t('CHOICE_TOGGLE.YES'),
}));

const filterableDealFieldDefinitions = computed(() =>
  dealFieldDefinitions.value.filter(isFilterableCustomFieldDefinition)
);
const discreteDealFieldDefinitions = computed(() =>
  filterableDealFieldDefinitions.value.filter(
    isDiscreteFilterableCustomFieldDefinition
  )
);
const advancedDealFieldDefinitions = computed(() =>
  filterableDealFieldDefinitions.value.filter(
    isAdvancedFilterableCustomFieldDefinition
  )
);

const hasListSearchQuery = computed(() => listQuickFilters.q.trim().length > 0);

const normalizeFilterText = value =>
  String(value || '')
    .trim()
    .toLowerCase();

const dealCustomFieldEntries = deal =>
  resolveCustomFieldEntries(
    dealFieldDefinitions.value,
    deal?.customAttributes,
    {
      locale: localeCode.value,
      noLabel: t('CHOICE_TOGGLE.NO'),
      yesLabel: t('CHOICE_TOGGLE.YES'),
    }
  );

const searchableDealCustomFieldTerms = deal =>
  dealCustomFieldEntries(deal).flatMap(entry => [
    entry.label,
    entry.displayValue,
  ]);

const customFieldSearchAliases = computed(() => {
  const search = normalizeFilterText(listQuickFilters.q);
  if (!search) {
    return {
      checked: false,
      dateAlias: '',
      datetimeAlias: '',
      numericAlias: '',
    };
  }

  const yesLabel = normalizeFilterText(customFieldFilterLabels.value.yesLabel);
  return {
    checked: yesLabel.includes(search),
    numericAlias: buildLocalizedNumberSearchAlias(
      listQuickFilters.q,
      localeCode.value
    ),
    ...buildLocalizedDateSearchAliases(listQuickFilters.q, localeCode.value),
  };
});

const quickFilteredDeals = computed(() => {
  if (currentPresentation.value === 'list') return deals.value;

  const search = normalizeFilterText(listQuickFilters.q);

  return deals.value.filter(deal => {
    if (!search) {
      return true;
    }

    return [
      deal.title,
      deal.description,
      `#${deal.id}`,
      deal.externalRef,
      deal.company?.name,
      deal.primaryContact?.name,
      pipelineNameById.value[deal.pipelineId],
      stageNameById.value[deal.stageId],
      ownerNameById.value[deal.ownerId],
      resolveDealAmountMajor(deal),
      deal.currency,
      ...searchableDealCustomFieldTerms(deal),
    ].some(value => normalizeFilterText(value).includes(search));
  });
});

const boardDeals = computed(() =>
  filterVisibleBoardDeals(quickFilteredDeals.value, visibleBoardStages.value)
);

const filteredListDeals = computed(() => quickFilteredDeals.value);

const resolveDealSortValue = computed(() =>
  createDealListSortValueResolver({
    ownerNameById: ownerNameById.value,
    stageNameById: stageNameById.value,
  })
);

const sortedListDeals = computed(() => {
  if (currentPresentation.value === 'list') return filteredListDeals.value;

  return sortListRecords(
    filteredListDeals.value,
    listSort.value,
    resolveDealSortValue.value
  );
});

const defaultDealsPreferences = () => ({
  boardSort: {
    key: MANUAL_BOARD_SORT_KEY,
  },
  boardSortDirections: {},
  currentPresentation: 'board',
  filters: {
    aiOnly: false,
    archived: false,
    companyId: '',
    contactId: '',
    dateRange: { from: '', to: '', type: '' },
    nextAction: '',
    ownerId: '',
    pipelineId: '',
    stageId: '',
    teamId: '',
    showInactive: false,
  },
  listQuickFilters: {
    q: '',
  },
  listSort: {
    direction: '',
    key: '',
  },
});

const accountPreferenceKey = computed(() =>
  String(accountId.value || 'default')
);

const sanitizeDealsPreferences = preferences => {
  const defaults = defaultDealsPreferences();
  const next = {
    ...defaults,
    ...preferences,
    boardSort: {
      ...defaults.boardSort,
      ...(preferences?.boardSort || {}),
    },
    filters: {
      ...defaults.filters,
      ...(preferences?.filters || {}),
      dateRange: {
        ...defaults.filters.dateRange,
        ...(preferences?.filters?.dateRange || {}),
      },
    },
    listQuickFilters: {
      ...defaults.listQuickFilters,
      ...(preferences?.listQuickFilters || {}),
    },
    listSort: {
      ...defaults.listSort,
      ...(preferences?.listSort || {}),
    },
  };

  if (!['board', 'list'].includes(next.currentPresentation)) {
    next.currentPresentation = defaults.currentPresentation;
  }
  if (
    next.currentPresentation === 'board' &&
    String(next.filters.pipelineId) === ALL_PIPELINES_FILTER_VALUE
  ) {
    next.filters.pipelineId = '';
  }

  if (
    !boardSortOptions.value.some(option => option.value === next.boardSort.key)
  ) {
    next.boardSort.key = defaults.boardSort.key;
  }

  next.boardSortDirections = Object.entries(
    preferences?.boardSortDirections || {}
  ).reduce((result, [key, value]) => {
    result[key] = value === 'desc' ? 'desc' : 'asc';
    return result;
  }, {});

  return next;
};

const restoreDealsPreferences = () => {
  const preferenceKey = accountPreferenceKey.value;
  const stored = persistedPreferencesByAccount.value?.[preferenceKey] || {};
  const preferences = sanitizeDealsPreferences(stored);

  currentPresentation.value = preferences.currentPresentation;
  listSort.value = { ...preferences.listSort };
  boardSort.key = preferences.boardSort.key;
  Object.keys(boardSortDirections).forEach(key => {
    delete boardSortDirections[key];
  });
  Object.assign(boardSortDirections, preferences.boardSortDirections);
  Object.assign(filters, preferences.filters);
  listQuickFilters.q = preferences.listQuickFilters.q;
  restoredPreferencesAccountKey = preferenceKey;
};

const persistDealsPreferences = (targetKey = accountPreferenceKey.value) => {
  if (
    !hasRestoredPreferences.value ||
    restoredPreferencesAccountKey !== targetKey
  )
    return;

  persistedPreferencesByAccount.value = {
    ...(persistedPreferencesByAccount.value || {}),
    [targetKey]: sanitizeDealsPreferences({
      boardSort: { ...boardSort },
      boardSortDirections: { ...boardSortDirections },
      currentPresentation: currentPresentation.value,
      filters: { ...filters },
      listQuickFilters: { ...listQuickFilters },
      listSort: { ...listSort.value },
    }),
  };
};

const paginatedListDeals = computed(() => {
  if (currentPresentation.value === 'list') return sortedListDeals.value;

  const startIndex = (listCurrentPage.value - 1) * LIST_PAGE_SIZE;
  return sortedListDeals.value.slice(startIndex, startIndex + LIST_PAGE_SIZE);
});

const pageDealIds = computed(() =>
  paginatedListDeals.value.map(deal => Number(deal.id))
);
const selectedDealIdSet = computed(
  () => new Set(selectedDealIds.value.map(Number))
);
const allPageDealsSelected = computed(
  () =>
    pageDealIds.value.length > 0 &&
    pageDealIds.value.every(id => selectedDealIdSet.value.has(id))
);
const somePageDealsSelected = computed(
  () =>
    !allPageDealsSelected.value &&
    pageDealIds.value.some(id => selectedDealIdSet.value.has(id))
);

const togglePageDealSelection = event => {
  const nextSelectedIds = new Set(selectedDealIdSet.value);

  pageDealIds.value.forEach(id => {
    if (event.target.checked) {
      nextSelectedIds.add(id);
    } else {
      nextSelectedIds.delete(id);
    }
  });

  selectedDealIds.value = [...nextSelectedIds];
};

const bulkStageId = ref('');
const bulkOwnerId = ref('');
const isBulkActionSubmitting = ref(false);

const toggleSingleDealSelection = dealId => {
  const normalizedId = Number(dealId);
  const nextSelectedIds = new Set(selectedDealIdSet.value);
  if (nextSelectedIds.has(normalizedId)) {
    nextSelectedIds.delete(normalizedId);
  } else {
    nextSelectedIds.add(normalizedId);
  }
  selectedDealIds.value = [...nextSelectedIds];
};

const toggleStageDealSelection = ({ dealIds = [], checked }) => {
  const nextSelectedIds = new Set(selectedDealIdSet.value);
  dealIds.forEach(rawId => {
    const id = Number(rawId);
    if (checked) {
      nextSelectedIds.add(id);
    } else {
      nextSelectedIds.delete(id);
    }
  });
  selectedDealIds.value = [...nextSelectedIds];
};

const toggleBulkSelectionMode = () => {
  bulkSelectionMode.value = !bulkSelectionMode.value;
  if (!bulkSelectionMode.value) {
    selectedDealIds.value = [];
    bulkStageId.value = '';
    bulkOwnerId.value = '';
  }
};

const clearDealSelection = () => {
  selectedDealIds.value = [];
  bulkStageId.value = '';
  bulkOwnerId.value = '';
};

async function loadCurrentDealsList() {
  // Bulk actions run after setup initializes the list loader.
  // eslint-disable-next-line no-use-before-define
  await loadDeals();
}

const executeBulkDealAction = async (actionType, extraPayload = {}) => {
  if (!selectedDealIds.value.length || isBulkActionSubmitting.value) return;

  isBulkActionSubmitting.value = true;
  try {
    await CrmDealsAPI.bulkAction({
      action_type: actionType,
      deal_ids: selectedDealIds.value,
      ...extraPayload,
    });
    clearDealSelection();
    await loadCurrentDealsList();
  } catch (error) {
    useAlert(formatCrmErrorMessage(error, t));
  } finally {
    isBulkActionSubmitting.value = false;
  }
};

const handleBulkStageApply = async () => {
  if (!bulkStageId.value) return;
  await executeBulkDealAction('transition_stage', {
    stage_id: Number(bulkStageId.value),
  });
};

const handleBulkOwnerApply = async () => {
  if (bulkOwnerId.value === '') return;
  const ownerId =
    bulkOwnerId.value === 'none' ? null : Number(bulkOwnerId.value);
  await executeBulkDealAction('assign_owner', { owner_id: ownerId });
};

const allSelectedDealsArchived = computed(() => {
  if (!selectedDealIds.value.length) return false;
  const dealsById = new Map(deals.value.map(deal => [Number(deal.id), deal]));
  return selectedDealIds.value.every(id =>
    Boolean(dealsById.get(Number(id))?.archivedAt)
  );
});

const handleBulkArchive = async () => {
  await executeBulkDealAction(
    allSelectedDealsArchived.value ? 'unarchive' : 'archive'
  );
};

const handleBulkDelete = async () => {
  await executeBulkDealAction('delete');
};

const stripedDealRowIds = computed(
  () =>
    new Set(
      paginatedListDeals.value
        .filter((_, index) => index % 2 === 1)
        .map(deal => Number(deal.id))
    )
);

const shouldShowListPagination = computed(
  () => Number(dealsMeta.value.totalCount || 0) > LIST_PAGE_SIZE
);
const hasMoreDeals = computed(() => Boolean(dealsMeta.value.hasMore));
const stageCounts = computed(() => dealsMeta.value.stageCounts || {});
const stageAmountsMinor = computed(
  () => dealsMeta.value.stageAmountsMinor || {}
);
const formatAggregateAmounts = amounts => {
  const entries = Object.entries(amounts || {}).sort(([left], [right]) =>
    left.localeCompare(right)
  );
  if (!entries.length) entries.push([defaultDealCurrency, 0]);

  return entries
    .map(([currency, amountMinor]) =>
      formatDealAmount({
        amount: Number(amountMinor) / 100,
        currency,
        locale: localeCode.value,
      })
    )
    .join(' · ');
};
const pipelineSummary = computed(() => {
  const boardTotals = visibleBoardTotals(
    visibleBoardStages.value,
    stageCounts.value,
    stageAmountsMinor.value
  );
  const isBoard = currentPresentation.value === 'board';

  return t('CRM.DEALS.PIPELINE_SUMMARY', {
    amount: formatAggregateAmounts(
      isBoard ? boardTotals.amounts : dealsMeta.value.pipelineAmountsMinor
    ),
    count: isBoard
      ? boardTotals.count
      : Number(dealsMeta.value.totalCount || 0),
  });
});

const dealListRowClass = row => [
  row.archivedAt ? 'opacity-75' : '',
  stripedDealRowIds.value.has(Number(row.id)) ? 'bg-n-surface-1/70' : '',
];

const handleListSortChange = async sortState => {
  listCurrentPage.value = 1;
  listSort.value = sortState;
  // Declared with the server-backed loader below; this handler runs after setup.
  // eslint-disable-next-line no-use-before-define
  await loadDeals();
};

const currentUserId = computed(() => {
  const userId = Number(currentUser.value?.id);
  return Number.isFinite(userId) && userId > 0 ? userId : '';
});

const dealCurrencyOptions = ['KZT', 'USD', 'EUR', 'RUB'];

const contactHref = contactId => {
  if (!contactId || !accountId.value) return '';

  return router.resolve({
    name: 'contacts_edit',
    params: {
      accountId: accountId.value,
      contactId,
    },
  }).href;
};

const contactAvatarSrc = contact =>
  contact.thumbnail?.src ||
  (typeof contact.thumbnail === 'string' ? contact.thumbnail : '') ||
  contact.avatarUrl ||
  contact.avatar_url ||
  contact.avatar ||
  contact.imageUrl ||
  contact.image_url ||
  '';

const buildContactOption = contact => {
  const primaryLabel =
    contact.name ||
    contact.phoneNumber ||
    contact.email ||
    contact.identifier ||
    t('CRM.GENERAL.EMPTY_VALUE');
  const secondaryLabel = contact.name
    ? contact.phoneNumber || contact.email || contact.identifier
    : '';

  return {
    email: contact.email,
    href: contactHref(contact.id),
    id: contact.id,
    identifier: contact.identifier,
    label: [primaryLabel, secondaryLabel].filter(Boolean).join(' · '),
    name: primaryLabel,
    phoneNumber: contact.phoneNumber || contact.phone_number,
    thumbnail: {
      name: primaryLabel,
      src: contactAvatarSrc(contact),
    },
    value: contact.id,
  };
};

const buildCompanyOption = company => ({
  label: company.name,
  value: company.id,
});

const dedupeOptions = options => {
  const optionMap = new Map();

  options.forEach(option => {
    const key = Number.isFinite(Number(option.value))
      ? Number(option.value)
      : option.value;
    optionMap.set(key, option);
  });

  return Array.from(optionMap.values());
};

const selectedContactOptionIds = computed(() => {
  return [
    ...form.contactIds.map(Number),
    filterDraft.contactId ? Number(filterDraft.contactId) : null,
    form.primaryContactId ? Number(form.primaryContactId) : null,
  ].filter(Boolean);
});

const selectedCompanyOptionIds = computed(() =>
  [form.companyId, filterDraft.companyId].map(Number).filter(Boolean)
);

const mergeContactOptions = options => {
  const selectedOptions = contactOptions.value.filter(option =>
    selectedContactOptionIds.value.includes(Number(option.value))
  );

  return dedupeOptions([...selectedOptions, ...options]);
};

const mergeCompanyOptions = options => {
  const selectedOptions = companyOptions.value.filter(option =>
    selectedCompanyOptionIds.value.includes(Number(option.value))
  );

  return dedupeOptions([...selectedOptions, ...options]);
};

const upsertContactOption = contact => {
  const option = buildContactOption(contact);
  contactOptions.value = dedupeOptions([option, ...contactOptions.value]);
  return option;
};

const upsertCompanyOption = company => {
  const option = buildCompanyOption(company);
  companyOptions.value = dedupeOptions([option, ...companyOptions.value]);
  return option;
};

const defaultStageForPipeline = defaultStageForManualDeal;

const resetForm = () => {
  const defaultPipelineId = resolveConcretePipelineId(filters.pipelineId);
  const resolvedDefaultPipeline =
    referencesStore.pipelines.find(
      pipeline => Number(pipeline.id) === Number(defaultPipelineId)
    ) ||
    referencesStore.pipelines.find(pipeline => pipeline.default) ||
    referencesStore.pipelines[0];
  const defaultStage = defaultStageForPipeline(resolvedDefaultPipeline);

  Object.assign(form, {
    amount: '',
    companyId: '',
    contactIds: [],
    closingReasons: [],
    currency: defaultDealCurrency,
    customAttributes: buildDefaultCustomAttributes(dealFieldDefinitions.value),
    description: '',
    expectedCloseOn: '',
    externalRef: '',
    originatingCommunicationThreadDisplayId: '',
    originatingCommunicationThreadId: '',
    originatingConversationDisplayId: '',
    originatingConversationId: '',
    ownerId: currentUserId.value,
    pipelineId: resolvedDefaultPipeline?.id || '',
    primaryContactId: '',
    stageId: defaultStage?.id || '',
    teamId: '',
    title: '',
    winProbability: '',
  });
};

const populateFormFromDeal = deal => {
  Object.assign(form, {
    amount: resolveDealAmountMajor(deal) ?? '',
    companyId: deal.companyId ?? '',
    contactIds: (deal.dealContacts || []).map(contact => contact.contactId),
    closingReasons: normalizedTextValues(deal.closingReasons),
    currency: deal.currency || defaultDealCurrency,
    customAttributes: { ...(deal.customAttributes || {}) },
    description: deal.description || '',
    expectedCloseOn: deal.expectedCloseOn
      ? deal.expectedCloseOn.slice(0, 10)
      : '',
    externalRef: deal.externalRef || '',
    originatingCommunicationThreadDisplayId: formatConversationDisplayLabel(
      deal.originatingCommunicationThreadDisplayId ??
        deal.originatingCommunicationThreadId
    ),
    originatingCommunicationThreadId:
      deal.originatingCommunicationThreadDisplayId ??
      deal.originatingCommunicationThreadId ??
      '',
    originatingConversationDisplayId: formatConversationDisplayLabel(
      deal.originatingConversationDisplayId ?? deal.originatingConversationId
    ),
    originatingConversationId: deal.originatingConversationId ?? '',
    ownerId: deal.ownerId ?? '',
    pipelineId: deal.pipelineId,
    primaryContactId: deal.primaryContactId ?? '',
    stageId: deal.stageId,
    teamId: deal.teamId ?? '',
    title: deal.title,
    winProbability: deal.winProbability ?? '',
  });
};

const normalizeSnapshotValue = value => {
  if (Array.isArray(value)) {
    return value.map(normalizeSnapshotValue);
  }

  if (value && typeof value === 'object') {
    return Object.keys(value)
      .sort()
      .reduce((result, key) => {
        result[key] = normalizeSnapshotValue(value[key]);
        return result;
      }, {});
  }

  return value ?? '';
};

const formSnapshotPayload = () =>
  normalizeSnapshotValue({
    amount: form.amount,
    companyId: form.companyId,
    contactIds: form.contactIds,
    closingReasons: form.closingReasons,
    currency: form.currency,
    customAttributes: form.customAttributes,
    description: form.description,
    expectedCloseOn: form.expectedCloseOn,
    externalRef: form.externalRef,
    originatingCommunicationThreadId: form.originatingCommunicationThreadId,
    originatingConversationId: form.originatingConversationId,
    ownerId: form.ownerId,
    pipelineId: form.pipelineId,
    primaryContactId: form.primaryContactId,
    stageId: form.stageId,
    teamId: form.teamId,
    title: form.title.trim(),
    winProbability: form.winProbability,
  });

const captureFormBaseline = () => {
  formBaselineSnapshot.value = JSON.stringify(formSnapshotPayload());
};

const isDealFormDirty = computed(
  () => JSON.stringify(formSnapshotPayload()) !== formBaselineSnapshot.value
);

const shouldShowDealSaveAction = computed(
  () => !selectedDeal.value || isDealFormDirty.value
);

const disableDealSave = computed(
  () =>
    ui.isSaving ||
    (dealConflict.active && !dealConflict.hasAuthoritative) ||
    !form.title.trim() ||
    !form.pipelineId ||
    !form.stageId
);

const primaryContactOptions = computed(() =>
  contactOptions.value.filter(option =>
    form.contactIds.map(Number).includes(Number(option.value))
  )
);
const primaryDealContactId = computed(() => {
  const primaryContactId = Number(form.primaryContactId);
  if (Number.isFinite(primaryContactId) && primaryContactId > 0) {
    return primaryContactId;
  }

  return Number(form.contactIds[0]) || '';
});
const dealConversationContacts = computed(() => {
  const dealContactsById = new Map(
    (selectedDeal.value?.dealContacts || []).map(contact => [
      Number(contact.contactId),
      contact,
    ])
  );

  return form.contactIds.map(contactId => {
    const normalizedContactId = Number(contactId);
    const option = contactOptions.value.find(
      item => Number(item.value) === normalizedContactId
    );
    const dealContact = dealContactsById.get(normalizedContactId);
    const name =
      dealContact?.name ||
      option?.name ||
      option?.label ||
      t('CRM.GENERAL.EMPTY_VALUE');

    return {
      email: option?.email || dealContact?.email,
      id: normalizedContactId,
      label: option?.label || name,
      name,
      phoneNumber: option?.phoneNumber || dealContact?.phoneNumber,
      value: normalizedContactId,
    };
  });
});

const shouldShowPrimaryContactSelect = computed(
  () => form.contactIds.length > 1
);

const dealFieldLabelByKey = computed(() =>
  dealFieldDefinitions.value.reduce((result, definition) => {
    if (definition?.key && definition?.label) {
      result[definition.key] = definition.label;
    }
    return result;
  }, {})
);

const pendingStageEntryMissingFieldsLabel = computed(() =>
  formatCrmMissingFieldLabels(
    pendingStageEntry.value?.missingFields || [],
    t,
    dealFieldLabelByKey.value
  )
);

const formatErrorMessage = error =>
  formatCrmErrorMessage(error, t, { fieldLabels: dealFieldLabelByKey.value });

const clearDealFormErrors = () => {
  dealFormErrors.value = [];
};

const applyDealFormErrors = error => {
  const crmError = extractCrmError(error);
  const isValidationError =
    crmError.status === 422 ||
    [
      'VALIDATION_ERROR',
      'DEAL_STAGE_REQUIRES_FIELDS',
      'DEAL_STAGE_ENTRY_RESTRICTED',
      'DEAL_STAGE_REQUIRES_CLOSING_REASONS',
      'DEAL_STAGE_INVALID_CLOSING_REASONS',
    ].includes(crmError.code);

  if (!isValidationError) {
    clearDealFormErrors();
    return;
  }

  const messages = extractCrmValidationErrors(error, t, {
    fieldLabels: dealFieldLabelByKey.value,
  });
  dealFormErrors.value = messages.length
    ? messages
    : [formatErrorMessage(error)];
};

const formatDealAmountLabel = deal =>
  formatDealAmount({
    amount: resolveDealAmountMajor(deal),
    currency: deal.currency,
    emptyValue: t('CRM.GENERAL.EMPTY_VALUE'),
    locale: localeCode.value,
  });

const taskNextActionLabel = nextAction => {
  const params = { title: nextAction.task?.title };
  if (nextAction.state === 'overdue') {
    return t('CRM.DEALS.NEXT_ACTION.OVERDUE', params);
  }
  if (nextAction.state === 'today') {
    return t('CRM.DEALS.NEXT_ACTION.TODAY', params);
  }
  if (nextAction.state === 'unscheduled') {
    return t('CRM.DEALS.NEXT_ACTION.UNSCHEDULED', params);
  }

  return t('CRM.DEALS.NEXT_ACTION.FUTURE', params);
};

const formatDealNextAction = deal => {
  const nextAction = deal.nextAction || {};
  if (nextAction.kind === 'waiting') {
    return t('CRM.DEALS.NEXT_ACTION.WAITING_SHORT');
  }
  if (nextAction.kind === 'waitingExpired') {
    return t('CRM.DEALS.NEXT_ACTION.WAITING_EXPIRED');
  }
  if (nextAction.kind === 'task') {
    return taskNextActionLabel(nextAction);
  }

  return t('CRM.DEALS.NEXT_ACTION.NONE');
};

const nextActionFilterOptions = computed(() => [
  { label: t('CRM.FILTERS.NEXT_ACTION_ALL'), value: '' },
  { label: t('CRM.FILTERS.NEXT_ACTION_OVERDUE'), value: 'overdue' },
  { label: t('CRM.FILTERS.NEXT_ACTION_NONE'), value: 'no_action' },
  {
    label: t('CRM.FILTERS.NEXT_ACTION_WAITING_EXPIRED'),
    value: 'waiting_expired',
  },
]);

const filterOptionLabel = (options, value) =>
  options.find(option => String(option.value) === String(value))?.label ||
  `#${value}`;

const customFilterLabel = (definition, values) => {
  if (isAdvancedFilterableCustomFieldDefinition(definition)) {
    return buildCustomFieldFilterSummary(
      definition,
      values,
      customFieldFilterLabels.value
    );
  }

  const options = buildCustomFieldFilterOptions(
    definition,
    customFieldFilterLabels.value
  );
  return (Array.isArray(values) ? values : [values])
    .map(value => filterOptionLabel(options, value))
    .join(', ');
};

const activeFilterChips = computed(() => {
  const chips = [];
  const add = (key, label) => chips.push({ key, label });
  if (filters.aiOnly) add('aiOnly', t('CRM.DEALS.AI_ONLY'));
  if (filters.archived) add('archived', t('CRM.FILTERS.INCLUDE_ARCHIVED'));
  if (filters.showInactive) {
    add('showInactive', t('CRM.FILTERS.SHOW_INACTIVE'));
  }
  if (filters.dateRange.from || filters.dateRange.to) {
    const range = [filters.dateRange.from, filters.dateRange.to]
      .filter(Boolean)
      .join(' — ');
    add('dateRange', `${t('CRM.FILTERS.CREATED_AT_RANGE')}: ${range}`);
  }
  const choices = [
    ['nextAction', t('CRM.FILTERS.NEXT_ACTION'), nextActionFilterOptions.value],
    ['ownerId', t('CRM.DEALS.FORM.OWNER'), filterOwnerOptions.value],
    ['stageId', t('CRM.DEALS.FORM.STAGE'), filterStageOptions.value],
    ['contactId', t('CRM.DEALS.FORM.PRIMARY_CONTACT'), contactOptions.value],
    ['companyId', t('CRM.DEALS.FORM.COMPANY'), companyOptions.value],
    ['teamId', t('CRM.DEALS.FORM.TEAM'), teamOptions.value],
  ];
  choices.forEach(([key, label, options]) => {
    if (filters[key]) {
      add(key, `${label}: ${filterOptionLabel(options, filters[key])}`);
    }
  });
  Object.keys(customFieldFilters.value).forEach(key => {
    const definition = filterableDealFieldDefinitions.value.find(
      field => field.key === key
    );
    if (!definition) return;
    const summary = customFilterLabel(
      definition,
      customFieldFilters.value[key]
    );
    add(`custom:${key}`, `${definition.label}: ${summary}`);
  });
  return chips;
});

const crmPrefillKeys = [
  'action',
  'amount',
  'companyId',
  'companyName',
  'contactId',
  'contactName',
  'communicationThreadDisplayId',
  'conversationDisplayId',
  'currency',
  'dealId',
  'description',
  'expectedCloseOn',
  'originatingCommunicationThreadId',
  'originatingConversationId',
  'ownerId',
  'pipelineId',
  'source',
  'stageId',
  'teamId',
  'title',
  'winProbability',
];

const queryValue = key => {
  const value = route.query[key];
  return Array.isArray(value) ? value[0] : value;
};

const numericQueryValue = key => {
  const value = Number(queryValue(key));
  return Number.isFinite(value) && value > 0 ? value : '';
};

const decimalQueryValue = key => {
  const value = Number(queryValue(key));
  return Number.isFinite(value) && value >= 0 ? value : '';
};

const buildPrefillDealTitle = () => {
  const contactName = queryValue('contactName');
  const companyName = queryValue('companyName');
  const communicationThreadDisplayId = queryValue(
    'communicationThreadDisplayId'
  );
  const conversationDisplayId = queryValue('conversationDisplayId');

  if (contactName) {
    return t('CRM.DEALS.PREFILL.CONVERSATION_WITH_CONTACT', {
      contactName,
    });
  }

  if (companyName) {
    return t('CRM.DEALS.PREFILL.COMPANY', {
      companyName,
    });
  }

  if (communicationThreadDisplayId) {
    return t('CRM.DEALS.PREFILL.COMMUNICATION_THREAD_GENERIC', {
      threadId: communicationThreadDisplayId,
    });
  }

  if (conversationDisplayId) {
    return t('CRM.DEALS.PREFILL.CONVERSATION_GENERIC', {
      conversationId: conversationDisplayId,
    });
  }

  return '';
};

const upsertDeal = deal => {
  // Without a loaded list (deal page opened by URL) one saved deal would turn
  // into a one-card board with wrong totals. The list loads on the way back.
  if (!isDealListLoaded.value) return deal;

  const existingIndex = deals.value.findIndex(item => item.id === deal.id);
  const existingDeal = existingIndex === -1 ? null : deals.value[existingIndex];
  const nextDeal = isDealVersionNewer(existingDeal, deal) ? existingDeal : deal;
  const nextDeals =
    existingIndex === -1 ? [nextDeal, ...deals.value] : [...deals.value];
  if (existingIndex !== -1) nextDeals.splice(existingIndex, 1, nextDeal);
  deals.value =
    currentPresentation.value === 'board'
      ? sortDealsForBoard(nextDeals, {
          directions: boardSortDirections,
          key: boardSort.key,
        })
      : nextDeals;

  const nextStageCounts = stageCountsAfterDealMove(
    dealsMeta.value.stageCounts,
    existingDeal,
    nextDeal
  );
  if (nextStageCounts !== dealsMeta.value.stageCounts) {
    dealsMeta.value = {
      ...dealsMeta.value,
      stageCounts: nextStageCounts,
    };
  }
  if (existingDeal !== nextDeal) {
    dealsMeta.value = {
      ...dealsMeta.value,
      stageAmountsMinor: amountsAfterDealUpdate(
        dealsMeta.value.stageAmountsMinor,
        existingDeal,
        nextDeal,
        true
      ),
      pipelineAmountsMinor: amountsAfterDealUpdate(
        dealsMeta.value.pipelineAmountsMinor,
        existingDeal,
        nextDeal
      ),
    };
  }

  return nextDeal;
};

const mergeDealsById = (currentDeals, nextDeals) => {
  const recordsById = new Map();

  [...currentDeals, ...nextDeals].forEach(deal => {
    recordsById.set(Number(deal.id), deal);
  });

  return [...recordsById.values()];
};

const loadContacts = async query => {
  const normalizedQuery = String(query || '').trim();
  contactSearchGeneration += 1;
  const generation = contactSearchGeneration;
  contactSearchQuery.value = normalizedQuery;

  const response = normalizedQuery
    ? await ContactAPI.search(normalizedQuery, 1)
    : await ContactAPI.get(1);
  if (generation !== contactSearchGeneration) return;

  const records = normalizePayload(response.data);
  contactOptions.value = mergeContactOptions(records.map(buildContactOption));
};

const loadCompanies = async query => {
  const normalizedQuery = String(query || '').trim();
  companySearchGeneration += 1;
  const generation = companySearchGeneration;
  companySearchQuery.value = normalizedQuery;

  if (!companiesEnabled.value) {
    companyOptions.value = [];
    return;
  }

  const response = normalizedQuery
    ? await CompanyAPI.search(normalizedQuery, 1)
    : await CompanyAPI.get();
  if (generation !== companySearchGeneration) return;

  const records = normalizePayload(response.data);
  companyOptions.value = mergeCompanyOptions(records.map(buildCompanyOption));
};

const ensureSelectedLookups = async deal => {
  const contactIds = (deal.dealContacts || []).map(
    contact => contact.contactId
  );
  const missingContactIds = contactIds.filter(
    contactId =>
      !contactOptions.value.some(
        option => Number(option.value) === Number(contactId)
      )
  );
  const missingCompanyId =
    deal.companyId &&
    !companyOptions.value.some(
      option => Number(option.value) === Number(deal.companyId)
    );

  if (missingContactIds.length) {
    const responses = await Promise.all(
      missingContactIds.map(contactId => ContactAPI.show(contactId))
    );
    const resolvedContacts = responses.map(response =>
      normalizePayload(response.data)
    );
    contactOptions.value = dedupeOptions([
      ...contactOptions.value,
      ...resolvedContacts.map(buildContactOption),
    ]);
  }

  if (missingCompanyId && companiesEnabled.value) {
    const response = await CompanyAPI.show(deal.companyId);
    const company = normalizePayload(response.data);
    upsertCompanyOption(company);
  }
};

const resetDealConversationDraft = () => {
  dealConversationDraft.contactId = primaryDealContactId.value || '';
  dealConversationDraft.contextError = null;
  dealConversationDraft.communicationThreadDisplayId = '';
  dealConversationDraft.isLoadingCommunicationThread = false;
};

const dealConversationRequestGuard = createLatestRequestGuard();

const isCurrentDealConversationRequest = (contactId, requestId) =>
  dealConversationRequestGuard.isCurrent(requestId) &&
  Number(dealConversationDraft.contactId) === Number(contactId);

const setDealConversationContact = contactId => {
  const normalizedContactId = Number(contactId);

  dealConversationDraft.contactId =
    Number.isFinite(normalizedContactId) && normalizedContactId > 0
      ? normalizedContactId
      : '';
  dealConversationDraft.contextError = null;
  dealConversationDraft.communicationThreadDisplayId = '';
  dealConversationDraft.isLoadingCommunicationThread = false;

  return dealConversationRequestGuard.start();
};

const loadDealContactCommunicationThreads = async (contactId, requestId) => {
  const cachedThreads = communicationThreadsByContactId.value[contactId];
  if (cachedThreads) {
    if (isCurrentDealConversationRequest(contactId, requestId)) {
      dealConversationDraft.contextError = null;
      dealConversationDraft.communicationThreadDisplayId =
        cachedThreads[0]?.id || '';
    }
    return cachedThreads;
  }

  if (isCurrentDealConversationRequest(contactId, requestId)) {
    dealConversationDraft.isLoadingCommunicationThread = true;
  }

  try {
    const response = await ContactAPI.getCommunicationThreads(contactId);
    const communicationThreads = normalizePayload(response.data).sort(
      (a, b) => Number(b.timestamp || 0) - Number(a.timestamp || 0)
    );

    if (
      communicationThreads.length &&
      isCurrentDealConversationRequest(contactId, requestId)
    ) {
      communicationThreadsByContactId.value = {
        ...communicationThreadsByContactId.value,
        [contactId]: communicationThreads,
      };
    }
    if (isCurrentDealConversationRequest(contactId, requestId)) {
      dealConversationDraft.contextError = null;
      dealConversationDraft.communicationThreadDisplayId =
        communicationThreads[0]?.id || '';
    }
    return communicationThreads;
  } catch {
    if (isCurrentDealConversationRequest(contactId, requestId)) {
      dealConversationDraft.communicationThreadDisplayId = '';
      dealConversationDraft.contextError = t(
        'CRM.DEALS.CONVERSATION_PLACEHOLDER.THREADS_LOAD_ERROR'
      );
    }
    return null;
  } finally {
    if (isCurrentDealConversationRequest(contactId, requestId)) {
      dealConversationDraft.isLoadingCommunicationThread = false;
    }
  }
};

const loadDealConversationContextForRequest = (activeContactId, requestId) =>
  loadDealContactCommunicationThreads(activeContactId, requestId);

const loadDealConversationContext = async contactId => {
  const requestId = setDealConversationContact(contactId);
  const activeContactId = dealConversationDraft.contactId;

  if (!activeContactId) return [];

  return loadDealConversationContextForRequest(activeContactId, requestId);
};

const resolveStageFilterId = (stageId, pipelineId) => {
  if (!stageId || String(pipelineId) === ALL_PIPELINES_FILTER_VALUE) {
    return '';
  }

  const resolvedPipelineId = resolveConcretePipelineId(pipelineId);
  const pipeline = referencesStore.pipelines.find(
    item => Number(item.id) === Number(resolvedPipelineId)
  );
  const belongsToPipeline = (pipeline?.stages || []).some(
    stage => Number(stage.id) === Number(stageId)
  );

  return belongsToPipeline ? stageId : '';
};

const ensureSelectedFilterLookups = async () => {
  if (
    filterDraft.contactId &&
    !contactOptions.value.some(
      option => Number(option.value) === Number(filterDraft.contactId)
    )
  ) {
    const response = await ContactAPI.show(filterDraft.contactId);
    upsertContactOption(normalizePayload(response.data));
  }

  if (
    filterDraft.companyId &&
    companiesEnabled.value &&
    !companyOptions.value.some(
      option => Number(option.value) === Number(filterDraft.companyId)
    )
  ) {
    const response = await CompanyAPI.show(filterDraft.companyId);
    upsertCompanyOption(normalizePayload(response.data));
  }
};

const loadTimeline = async dealId => {
  const editorGeneration = dealEditorGeneration;
  dealTimelineGeneration += 1;
  const timelineGeneration = dealTimelineGeneration;
  const isCurrentEditor = () =>
    editorGeneration === dealEditorGeneration &&
    timelineGeneration === dealTimelineGeneration &&
    Number(selectedDeal.value?.id) === Number(dealId);
  ui.isTimelineLoading = true;
  ui.timelineError = null;

  try {
    const { data } = await CrmDealsAPI.timeline(dealId, { limit: 50 });
    if (!isCurrentEditor()) return;
    timelineItems.value = normalizePayload(data);
  } catch (error) {
    if (!isCurrentEditor()) return;
    timelineItems.value = [];
    ui.timelineError = formatErrorMessage(error);
  } finally {
    if (isCurrentEditor()) ui.isTimelineLoading = false;
  }
};

const openCreateDrawer = async prefill => {
  dealEditorGeneration += 1;
  const editorGeneration = dealEditorGeneration;
  ui.isSaving = false;
  ui.isTimelineLoading = false;
  ui.timelineError = null;
  clearDealFormErrors();
  selectedDeal.value = null;
  dealEditSnapshot.value = null;
  resetDealConflict();
  pendingCreateCustomFieldDefaultsHydration.value = true;
  resetForm();
  const dealPrefill = prefill?.currentTarget ? null : prefill;
  if (dealPrefill) {
    Object.assign(form, dealPrefill);
  }
  drawerOpen.value = true;
  dealActivityTab.value = 'history';
  hasVisitedDealTasksTab.value = false;
  timelineItems.value = [];
  showLinkedConversationPanel.value = false;
  resetDealConversationDraft();
  await Promise.all([loadContacts(''), loadCompanies('')]);
  if (editorGeneration !== dealEditorGeneration) return false;

  if (dealPrefill) {
    showLinkedConversationPanel.value = canOpenLinkedConversation.value;
  }

  captureFormBaseline();
  return true;
};

const openEditDrawer = async deal => {
  dealEditorGeneration += 1;
  const editorGeneration = dealEditorGeneration;
  ui.isSaving = false;
  ui.isTimelineLoading = false;
  ui.timelineError = null;
  clearDealFormErrors();
  resetDealConflict();
  pendingCreateCustomFieldDefaultsHydration.value = false;
  selectedDeal.value = deal;
  dealPageTab.value = 'deal';
  dealActivityTab.value = 'history';
  hasVisitedDealTasksTab.value = false;
  populateFormFromDeal(deal);
  // Capture baseline from the persisted deal before applying pendingStageEntry
  // so saving missing required fields still runs transitionStage.
  // Declared with the save boundary below; this handler only runs after setup.
  // eslint-disable-next-line no-use-before-define
  dealEditSnapshot.value = buildDealEditSnapshot(deal);
  if (pendingStageEntry.value) form.stageId = pendingStageEntry.value.stageId;
  drawerOpen.value = true;
  showLinkedConversationPanel.value = true;
  resetDealConversationDraft();
  await Promise.all([loadContacts(''), loadCompanies('')]);
  if (editorGeneration !== dealEditorGeneration) return false;
  await ensureSelectedLookups(deal);
  if (editorGeneration !== dealEditorGeneration) return false;
  resetDealConversationDraft();
  if (!canOpenLinkedConversation.value) {
    await loadDealConversationContext(dealConversationDraft.contactId);
    if (editorGeneration !== dealEditorGeneration) return false;
  }
  await loadTimeline(deal.id);
  if (editorGeneration !== dealEditorGeneration) return false;
  captureFormBaseline();
  return true;
};

const openDealPage = deal => {
  const scrollElement =
    currentPresentation.value === 'board'
      ? dealBoardRef.value?.$el
      : dealsListScrollRef.value;
  if (scrollElement) {
    try {
      sessionStorage.setItem(
        `${DEALS_RETURN_SCROLL_STORAGE_KEY}:${accountId.value}`,
        JSON.stringify({
          left: scrollElement.scrollLeft,
          presentation: currentPresentation.value,
          query: route.query,
          top: scrollElement.scrollTop,
        })
      );
    } catch {
      // Remembering the scroll position is optional; opening the deal is not
      // (storage can be blocked or full).
    }
  }

  router.push({
    name: 'crm_deal_show',
    params: { accountId: accountId.value, dealId: deal.id },
    query: route.query,
  });
};

const restoreDealListScroll = async () => {
  const key = `${DEALS_RETURN_SCROLL_STORAGE_KEY}:${accountId.value}`;
  let position;
  try {
    const saved = sessionStorage.getItem(key);
    if (!saved) return;
    sessionStorage.removeItem(key);
    position = JSON.parse(saved);
  } catch {
    // Blocked storage or a damaged entry only costs the scroll position.
    return;
  }
  if (
    !position ||
    position.presentation !== currentPresentation.value ||
    JSON.stringify(position.query) !== JSON.stringify(route.query)
  ) {
    return;
  }

  await nextTick();
  const scrollElement =
    currentPresentation.value === 'board'
      ? dealBoardRef.value?.$el
      : dealsListScrollRef.value;
  if (scrollElement) {
    scrollElement.scrollTop = position.top;
    scrollElement.scrollLeft = position.left;
  }
};

const returnToDeals = () => {
  const boardPath = `/app/accounts/${accountId.value}/deals`;
  if (window.history.state?.back?.split('?')[0] === boardPath) {
    router.back();
    return;
  }

  router.push({
    name: 'crm_deals_index',
    params: { accountId: accountId.value },
    query: route.query,
  });
};

const closeDrawer = () => {
  dealEditorGeneration += 1;
  ui.isSaving = false;
  ui.isTimelineLoading = false;
  ui.timelineError = null;
  clearDealFormErrors();
  resetDealConflict();
  pendingStageEntry.value = null;
  stageRuleOverrideReason.value = '';
  pendingCreateCustomFieldDefaultsHydration.value = false;
  drawerOpen.value = false;
  showLinkedConversationPanel.value = false;
  selectedDeal.value = null;
  dealEditSnapshot.value = null;
  dealActivityTab.value = 'history';
  hasVisitedDealTasksTab.value = false;
  timelineItems.value = [];
  resetDealConversationDraft();
  resetForm();
  captureFormBaseline();
};

const closeDealEditor = () => {
  if (isDealPage.value) {
    returnToDeals();
    return;
  }

  closeDrawer();
};

const openLinkedConversation = () => {
  const communicationThreadId =
    effectiveLinkedCommunicationThreadDisplayId.value ||
    effectiveLinkedCommunicationThreadId.value;
  if (communicationThreadId) {
    router.push({
      name: 'communication_thread_conversation',
      params: {
        accountId: accountId.value,
        communication_thread_id: communicationThreadId,
      },
    });
    return;
  }

  const conversationId =
    linkedConversationDisplayId.value || linkedConversationId.value;
  if (conversationId) {
    router.push({
      name: 'inbox_conversation',
      params: { accountId: accountId.value, conversation_id: conversationId },
    });
  }
};

const openCreateNewContactDialog = name => {
  const normalizedName = typeof name === 'string' ? name.trim() : '';
  if (normalizedName) {
    createNewContactDialogRef.value?.openWithPrefill({ name: normalizedName });
    return;
  }

  createNewContactDialogRef.value?.dialogRef.open();
};

const openCreateCompanyDialog = name => {
  const normalizedName = typeof name === 'string' ? name.trim() : '';
  if (normalizedName) {
    createCompanyDialogRef.value?.openWithPrefill({ name: normalizedName });
    return;
  }

  createCompanyDialogRef.value?.dialogRef?.open();
};

const createContact = async contact => {
  try {
    const createdContact = await store.dispatch('contacts/create', contact);
    createNewContactDialogRef.value?.onSuccess();

    const createdOption = upsertContactOption(createdContact);
    form.contactIds = [
      ...new Set([...form.contactIds, createdOption.value].map(Number)),
    ];

    if (!form.primaryContactId) {
      form.primaryContactId = createdOption.value;
    }

    useAlert(
      t('CONTACTS_LAYOUT.HEADER.ACTIONS.CONTACT_CREATION.SUCCESS_MESSAGE')
    );
    showLinkedConversationPanel.value = !!selectedDeal.value;
    await loadDealConversationContext(createdOption.value);
  } catch (error) {
    if (error instanceof DuplicateContactException) {
      if (error.data.includes('email')) {
        useAlert(
          t(
            'CONTACTS_LAYOUT.HEADER.ACTIONS.CONTACT_CREATION.EMAIL_ADDRESS_DUPLICATE'
          )
        );
      } else if (error.data.includes('phone_number')) {
        useAlert(
          t(
            'CONTACTS_LAYOUT.HEADER.ACTIONS.CONTACT_CREATION.PHONE_NUMBER_DUPLICATE'
          )
        );
      }
    } else if (error instanceof ExceptionWithMessage) {
      useAlert(error.data);
    } else {
      useAlert(
        t('CONTACTS_LAYOUT.HEADER.ACTIONS.CONTACT_CREATION.ERROR_MESSAGE')
      );
    }
  }
};

const createCompany = async company => {
  try {
    const response = await CompanyAPI.create(company);
    const createdCompany = normalizePayload(response.data);
    createCompanyDialogRef.value?.onSuccess?.();

    const createdOption = upsertCompanyOption(createdCompany);
    form.companyId = createdOption.value;

    useAlert(t('COMPANIES.FORM.SUCCESS.CREATE'));
  } catch {
    useAlert(t('COMPANIES.FORM.ERROR.CREATE'));
  }
};

const syncSelectedDeal = records => {
  if (!selectedDeal.value) return;

  const nextSelectedDeal = records.find(
    deal => Number(deal.id) === Number(selectedDeal.value.id)
  );

  if (nextSelectedDeal) {
    selectedDeal.value = nextSelectedDeal;
  }
};

const buildPayload = () => {
  const amountMinor = isEmptyDealAmount(form.amount)
    ? undefined
    : majorAmountToMinor(form.amount);
  const payload = compactPayload({
    // An empty amount stays empty: sending 0 would count as a filled value for
    // the required-field checks of stages that need an amount.
    amount_minor: amountMinor,
    company_id: form.companyId ? Number(form.companyId) : undefined,
    contact_ids: form.contactIds.map(Number),
    closing_reasons: normalizedTextValues(form.closingReasons),
    currency:
      form.currency ||
      (amountMinor !== undefined ? defaultDealCurrency : undefined),
    custom_attributes: form.customAttributes,
    description: form.description || undefined,
    expected_close_on: form.expectedCloseOn || undefined,
    external_ref: form.externalRef || undefined,
    lock_version: selectedDeal.value?.lockVersion,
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

  if (selectedDeal.value) {
    Object.assign(payload, {
      amount_minor: isEmptyDealAmount(form.amount)
        ? null
        : majorAmountToMinor(form.amount),
      company_id: form.companyId ? Number(form.companyId) : null,
      contact_ids: form.contactIds.map(Number),
      description: form.description || null,
      expected_close_on: form.expectedCloseOn || null,
      external_ref: form.externalRef || null,
      originating_communication_thread_id: form.originatingCommunicationThreadId
        ? Number(form.originatingCommunicationThreadId)
        : null,
      originating_conversation_id: form.originatingConversationId
        ? Number(form.originatingConversationId)
        : null,
      owner_id: form.ownerId ? Number(form.ownerId) : null,
      primary_contact_id: form.primaryContactId
        ? Number(form.primaryContactId)
        : null,
      team_id: form.teamId ? Number(form.teamId) : null,
      win_probability:
        form.winProbability === '' || form.winProbability === null
          ? null
          : Number(form.winProbability),
    });
  }

  return payload;
};

const buildDealEditSnapshot = deal => ({
  deal: JSON.parse(JSON.stringify(deal)),
  payload: JSON.parse(JSON.stringify(buildPayload())),
});

const buildAcceptedDealSnapshotValue = (deal, key, acceptedPayload = {}) => {
  if (!deal) return acceptedPayload[key];

  switch (key) {
    case 'amount_minor': {
      if (deal.amountMinor !== undefined) return deal.amountMinor;
      if (
        Object.prototype.hasOwnProperty.call(acceptedPayload, 'amount_minor')
      ) {
        return acceptedPayload.amount_minor;
      }
      const major = resolveDealAmountMajor(deal);
      return isEmptyDealAmount(major) ? null : majorAmountToMinor(major);
    }
    case 'company_id':
      return deal.companyId ? Number(deal.companyId) : null;
    case 'contact_ids':
      return Array.isArray(deal.dealContacts)
        ? deal.dealContacts.map(contact => Number(contact.contactId))
        : acceptedPayload.contact_ids || [];
    case 'closing_reasons':
      return normalizedTextValues(deal.closingReasons);
    case 'currency':
      return deal.currency || acceptedPayload.currency || defaultDealCurrency;
    case 'custom_attributes': {
      const serverAttrs = deal.customAttributes || {};
      const sentAttrs = acceptedPayload.custom_attributes || {};
      const nextAttrs = {
        ...(dealEditSnapshot.value?.payload?.custom_attributes || {}),
      };
      Object.keys(sentAttrs).forEach(attrKey => {
        if (Object.prototype.hasOwnProperty.call(serverAttrs, attrKey)) {
          nextAttrs[attrKey] = JSON.parse(JSON.stringify(serverAttrs[attrKey]));
        } else if (
          sentAttrs[attrKey] === null ||
          sentAttrs[attrKey] === undefined
        ) {
          delete nextAttrs[attrKey];
        } else {
          nextAttrs[attrKey] = JSON.parse(JSON.stringify(sentAttrs[attrKey]));
        }
      });
      return nextAttrs;
    }
    case 'description':
      return deal.description || null;
    case 'expected_close_on':
      return deal.expectedCloseOn ? deal.expectedCloseOn.slice(0, 10) : null;
    case 'external_ref':
      return deal.externalRef || null;
    case 'originating_communication_thread_id':
      return (deal.originatingCommunicationThreadDisplayId ??
        deal.originatingCommunicationThreadId)
        ? Number(
            deal.originatingCommunicationThreadDisplayId ??
              deal.originatingCommunicationThreadId
          )
        : null;
    case 'originating_conversation_id':
      return deal.originatingConversationId
        ? Number(deal.originatingConversationId)
        : null;
    case 'owner_id':
      return deal.ownerId ? Number(deal.ownerId) : null;
    case 'pipeline_id':
      return deal.pipelineId
        ? Number(deal.pipelineId)
        : acceptedPayload.pipeline_id;
    case 'primary_contact_id':
      return deal.primaryContactId
        ? Number(deal.primaryContactId)
        : (acceptedPayload.primary_contact_id ?? null);
    case 'stage_id':
      return deal.stageId ? Number(deal.stageId) : acceptedPayload.stage_id;
    case 'team_id':
      return deal.teamId ? Number(deal.teamId) : null;
    case 'title':
      return typeof deal.title === 'string'
        ? deal.title.trim()
        : acceptedPayload.title;
    case 'win_probability':
      return deal.winProbability === '' ||
        deal.winProbability === null ||
        deal.winProbability === undefined
        ? null
        : Number(deal.winProbability);
    default:
      return Object.prototype.hasOwnProperty.call(acceptedPayload, key)
        ? acceptedPayload[key]
        : dealEditSnapshot.value?.payload?.[key];
  }
};

const rebaseDealEditSnapshot = (
  deal,
  payloadKeys = [],
  acceptedPayload = {}
) => {
  if (
    !dealEditSnapshot.value ||
    Number(selectedDeal.value?.id) !== Number(deal?.id)
  )
    return;

  dealEditSnapshot.value = rebaseSnapshotLockVersion(
    dealEditSnapshot.value,
    'deal',
    deal
  );
  if (!payloadKeys.length) return;

  payloadKeys.forEach(key => {
    const acceptedValue = buildAcceptedDealSnapshotValue(
      deal,
      key,
      acceptedPayload
    );
    dealEditSnapshot.value.payload[key] =
      acceptedValue === undefined
        ? undefined
        : JSON.parse(JSON.stringify(acceptedValue));
  });
};

const reloadDealConflict = () => {
  const dealId = Number(selectedDeal.value?.id);
  return reloadConflict({
    recordId: dealId,
    isCurrentRecord: requestedId =>
      Number(selectedDeal.value?.id) === requestedId,
    loadAuthoritative: async requestedId => {
      const response = await CrmDealsAPI.show(requestedId);
      return normalizePayload(response.data);
    },
    applyAuthoritative: deal => {
      const authoritativeDeal = isDealVersionNewer(selectedDeal.value, deal)
        ? selectedDeal.value
        : deal;
      selectedDeal.value = authoritativeDeal;
      dealEditSnapshot.value = rebaseSnapshotLockVersion(
        dealEditSnapshot.value,
        'deal',
        authoritativeDeal
      );
    },
  });
};

const saveDealContactLink = async contactId => {
  const normalizedContactId = Number(contactId);
  const editorGeneration = dealEditorGeneration;
  const editorDealId = Number(selectedDeal.value?.id) || null;
  const isCurrentEditor = () =>
    drawerOpen.value &&
    editorGeneration === dealEditorGeneration &&
    Number(selectedDeal.value?.id) === editorDealId;

  if (!Number.isFinite(normalizedContactId) || normalizedContactId <= 0) {
    return false;
  }

  // The deal already has this contact: nothing to save.
  const isAlreadyLinked = (selectedDeal.value?.dealContacts || []).some(
    contact => Number(contact.contactId) === normalizedContactId
  );
  if (isAlreadyLinked) return true;

  const contactIds = [
    ...new Set([...form.contactIds, normalizedContactId].map(Number)),
  ];
  const primaryContactId =
    form.primaryContactId || normalizedContactId || form.contactIds[0];
  // Only the contact link is saved. The rest of the card is an unsaved draft
  // that may still be incomplete or invalid, and must not be saved (or fail
  // the link) as a side effect of creating a dialog.
  const response = await CrmDealsAPI.update(editorDealId, {
    contact_ids: contactIds,
    lock_version: selectedDeal.value.lockVersion,
    primary_contact_id: primaryContactId ? Number(primaryContactId) : undefined,
  });
  // Defined with the board loader below; this handler only runs after setup.
  // eslint-disable-next-line no-use-before-define
  const updatedDeal = await applyDealMutation(normalizePayload(response.data), {
    syncSelected: isCurrentEditor,
  });
  if (!isCurrentEditor()) return false;
  selectedDeal.value = updatedDeal;
  if (!form.contactIds.map(Number).includes(normalizedContactId)) {
    form.contactIds = contactIds;
  }
  rebaseDealEditSnapshot(updatedDeal, ['contact_ids', 'primary_contact_id'], {
    contact_ids: contactIds,
    primary_contact_id: primaryContactId ? Number(primaryContactId) : null,
  });
  await Promise.allSettled([
    ensureSelectedLookups(updatedDeal),
    loadTimeline(updatedDeal.id),
  ]);
  return isCurrentEditor();
};

// The first message, call or note of a person made their dialog in the panel: the deal follows it. The contact is linked to the
// deal at that moment, as it was when the dialog used to be made by a button.
const handleDealDialogCreated = async ({
  communicationThreadId,
  contactId,
}) => {
  const normalizedContactId = Number(contactId);
  if (!canManageDeals.value || !selectedDeal.value) return;
  if (!Number.isFinite(normalizedContactId) || normalizedContactId <= 0) return;

  dealConversationDraft.contactId = normalizedContactId;
  dealConversationDraft.communicationThreadDisplayId = String(
    communicationThreadId || ''
  );
  communicationThreadsByContactId.value = {
    ...communicationThreadsByContactId.value,
    [normalizedContactId]: [{ id: communicationThreadId }],
  };
  try {
    await saveDealContactLink(normalizedContactId);
  } catch (error) {
    useAlert(
      t('CRM.DEALS.CONVERSATION_PLACEHOLDER.LINK_FAILED', {
        reason: formatErrorMessage(error),
      })
    );
  }
};

const saveDeal = async () => {
  if (!canManageDeals.value) return;

  const targetStage = findStageById(form.stageId);
  const stageChanging =
    !selectedDeal.value ||
    Number(form.stageId) !== Number(selectedDeal.value.stageId);

  if (stageChanging) {
    const closingReasons = await collectClosingReasonsForStage({
      deal: selectedDeal.value,
      targetStage,
    });

    if (isStageReasonSelectionCancelled(closingReasons)) return;

    form.closingReasons = closingReasons;
  }

  clearDealFormErrors();
  ui.isSaving = true;
  dealSaveToken += 1;
  const wasDrawerOpen = drawerOpen.value;
  const saveToken = dealSaveToken;
  const editorGeneration = dealEditorGeneration;
  const editorDealId = Number(selectedDeal.value?.id) || null;
  const isCurrentEditor = () =>
    (!wasDrawerOpen || drawerOpen.value) &&
    saveToken === dealSaveToken &&
    editorGeneration === dealEditorGeneration &&
    (editorDealId
      ? Number(selectedDeal.value?.id) === editorDealId
      : !selectedDeal.value);

  try {
    const wasEditingDeal = !!selectedDeal.value;
    const payload = buildPayload();
    let deal;

    if (selectedDeal.value) {
      assertCrmEditCurrent(dealEditSnapshot.value?.deal, selectedDeal.value);
      const currentStageId = selectedDeal.value.stageId;
      const stageChangedByDraft =
        Number(payload.stage_id) !==
        Number(dealEditSnapshot.value?.payload?.stage_id);
      const updatePayload = buildDealUpdatePayload({
        baselinePayload: dealEditSnapshot.value?.payload,
        deal: selectedDeal.value,
        excludedKeys: ['closing_reasons', 'lock_version', 'stage_id'],
        fallbackCurrency: defaultDealCurrency,
        requestedPayload: payload,
      });
      updatePayload.lock_version = selectedDeal.value.lockVersion;

      let updatedDealAfterPatch = null;
      if (Object.keys(updatePayload).length > 1) {
        const response = await CrmDealsAPI.update(
          selectedDeal.value.id,
          updatePayload
        );
        if (!isCurrentEditor()) return;
        deal = normalizePayload(response.data);
        updatedDealAfterPatch = deal;
      } else {
        deal = selectedDeal.value;
      }

      if (
        stageChangedByDraft &&
        Number(form.stageId) !== Number(currentStageId) &&
        form.stageId
      ) {
        try {
          const transitionResponse = await CrmDealsAPI.transitionStage(
            deal.id,
            {
              closing_reasons: form.closingReasons,
              lock_version: deal.lockVersion,
              stage_id: Number(form.stageId),
            }
          );
          if (!isCurrentEditor()) return;
          deal = normalizePayload(transitionResponse.data);
        } catch (transitionError) {
          if (updatedDealAfterPatch && isCurrentEditor()) {
            selectedDeal.value = updatedDealAfterPatch;
            upsertDeal(updatedDealAfterPatch);
            rebaseDealEditSnapshot(
              updatedDealAfterPatch,
              Object.keys(updatePayload).filter(key => key !== 'lock_version'),
              updatePayload
            );
          }
          throw transitionError;
        }
      }
    } else {
      const response = await CrmDealsAPI.create(payload);
      if (!isCurrentEditor()) return;
      deal = normalizePayload(response.data);
    }

    const mutationDeal = deal;
    // Defined with the board loader below; this handler only runs after setup.
    // eslint-disable-next-line no-use-before-define
    deal = await applyDealMutation(deal, { syncSelected: isCurrentEditor });
    if (!isCurrentEditor()) return;
    if (!wasEditingDeal && currentPresentation.value === 'board') {
      // The new deal may not match active filters; refresh server totals.
      // eslint-disable-next-line no-use-before-define
      await loadDeals({ syncSelected: isCurrentEditor });
      if (!isCurrentEditor()) return;
    }

    if (isDealVersionNewer(deal, mutationDeal)) {
      dealEditSnapshot.value = rebaseSnapshotLockVersion(
        dealEditSnapshot.value,
        'deal',
        selectedDeal.value
      );
      dealConflict.active = true;
      dealConflict.hasAuthoritative = true;
      dealConflict.reloadFailed = false;
      useAlert(t('CRM.ERRORS.STALE_RECORD'));
      return;
    }

    selectedDeal.value = deal;
    resetDealConflict();
    pendingCreateCustomFieldDefaultsHydration.value = false;
    populateFormFromDeal(deal);
    dealEditSnapshot.value = buildDealEditSnapshot(deal);
    captureFormBaseline();
    await Promise.allSettled([
      ensureSelectedLookups(deal),
      loadTimeline(deal.id),
    ]);
    if (!isCurrentEditor()) return;

    if (!canOpenLinkedConversation.value && primaryDealContactId.value) {
      showLinkedConversationPanel.value = true;
      resetDealConversationDraft();
      await loadDealConversationContext(primaryDealContactId.value);
      if (!isCurrentEditor()) return;
    }

    useAlert(
      wasEditingDeal
        ? t('CRM.DEALS.SUCCESS_UPDATED')
        : t('CRM.DEALS.SUCCESS_CREATED')
    );
    pendingStageEntry.value = null;
    stageRuleOverrideReason.value = '';
    if (!wasEditingDeal) openDealPage(deal);
  } catch (error) {
    if (!isCurrentEditor()) return;
    if (selectedDeal.value && isStaleCrmError(error)) {
      markDealConflictStale();
      const conflictIsCurrent = await reloadDealConflict();
      if (conflictIsCurrent && isCurrentEditor()) {
        useAlert(formatErrorMessage(error));
      }
      return;
    }

    if (currentPresentation.value === 'board') {
      try {
        // Declared with the board loader below; this handler runs after setup.
        // eslint-disable-next-line no-use-before-define
        await loadDeals({ syncSelected: isCurrentEditor });
      } catch {
        // Keep the original mutation error as the surfaced failure.
      }
    }
    if (!isCurrentEditor()) return;
    applyDealFormErrors(error);
    useAlert(formatErrorMessage(error));
  } finally {
    if (isCurrentEditor()) ui.isSaving = false;
  }
};

const toggleArchived = async deal => {
  try {
    const response = deal.archivedAt
      ? await CrmDealsAPI.unarchive(deal.id, {
          lock_version: deal.lockVersion,
        })
      : await CrmDealsAPI.archive(deal.id, {
          lock_version: deal.lockVersion,
        });
    const updatedDeal = normalizePayload(response.data);
    // Defined with the board loader below; this handler only runs after setup.
    // eslint-disable-next-line no-use-before-define
    const acceptedDeal = await applyDealMutation(updatedDeal);
    if (currentPresentation.value === 'board') {
      // Declared with the board loader below; this handler runs after setup.
      // eslint-disable-next-line no-use-before-define
      await loadDeals();
    }
    if (
      selectedDeal.value &&
      Number(selectedDeal.value.id) === Number(acceptedDeal.id)
    ) {
      selectedDeal.value = acceptedDeal;
      rebaseDealEditSnapshot(acceptedDeal);
    }
    useAlert(
      deal.archivedAt
        ? t('CRM.DEALS.SUCCESS_UNARCHIVED')
        : t('CRM.DEALS.SUCCESS_ARCHIVED')
    );
  } catch (error) {
    useAlert(formatErrorMessage(error));
  }
};

const buildDealsFetchParams = page => {
  const isBoard = currentPresentation.value === 'board';
  const isList = currentPresentation.value === 'list';

  return compactPayload({
    ai_only: filters.aiOnly || undefined,
    include_archived: filters.archived,
    board: isBoard || undefined,
    board_sort: isBoard ? boardSort.key : undefined,
    board_sort_directions: isBoard ? { ...boardSortDirections } : undefined,
    company_id: filters.companyId || undefined,
    contact_id: filters.contactId || undefined,
    created_from: filters.dateRange.from || undefined,
    created_to: filters.dateRange.to || undefined,
    custom_attribute_filters: customFieldFilters.value,
    next_action: filters.nextAction || undefined,
    owner_id: filters.ownerId || undefined,
    page,
    per_page: isBoard ? BOARD_DEALS_PER_STAGE : LIST_PAGE_SIZE,
    pipeline_id:
      filters.pipelineId &&
      String(filters.pipelineId) !== ALL_PIPELINES_FILTER_VALUE
        ? filters.pipelineId
        : undefined,
    q: listQuickFilters.q || undefined,
    q_checked: customFieldSearchAliases.value.checked ? true : undefined,
    q_date_alias: customFieldSearchAliases.value.dateAlias || undefined,
    q_datetime_alias: customFieldSearchAliases.value.datetimeAlias || undefined,
    q_numeric_alias: customFieldSearchAliases.value.numericAlias || undefined,
    sort_by: isList ? listSort.value.key || undefined : undefined,
    sort_direction: isList ? listSort.value.direction || undefined : undefined,
    show_closed_stages: isBoard && filters.showInactive ? true : undefined,
    stage_id: filters.stageId || undefined,
    team_id: filters.teamId || undefined,
  });
};

const isExportingDeals = ref(false);
const selectedExportFormat = ref('');
const exportFormatOptions = computed(() => [
  { value: 'xlsx', label: t('CRM.DEALS.EXPORT.XLSX') },
  { value: 'csv', label: t('CRM.DEALS.EXPORT.CSV') },
]);

const handleExportDeals = async exportFormat => {
  if (!exportFormat || isExportingDeals.value) return;
  selectedExportFormat.value = '';
  isExportingDeals.value = true;
  try {
    const baseParams = buildDealsFetchParams(1);
    delete baseParams.page;
    delete baseParams.per_page;
    delete baseParams.board;
    delete baseParams.board_sort;
    delete baseParams.board_sort_directions;
    delete baseParams.show_closed_stages;
    const response = await CrmDealsAPI.exportDeals({
      ...baseParams,
      export_format: exportFormat,
    });
    const ext = exportFormat === 'xlsx' ? 'xlsx' : 'csv';
    const stamp = new Date().toISOString().slice(0, 10);
    const blob =
      response?.data instanceof Blob
        ? response.data
        : new Blob([response?.data ?? '']);
    const downloadUrl = window.URL.createObjectURL(blob);
    const link = document.createElement('a');
    link.href = downloadUrl;
    link.setAttribute('download', `crm-deals-${stamp}.${ext}`);
    document.body.appendChild(link);
    link.click();
    link.remove();
    window.URL.revokeObjectURL(downloadUrl);
  } catch (error) {
    useAlert(formatErrorMessage(error) || t('CRM.DEALS.EXPORT.ERROR'));
  } finally {
    isExportingDeals.value = false;
  }
};

// `quiet` refreshes the data in place: no skeleton, no remount of the board and
// no page-level error. Realtime events use it; the data stays on screen.
async function loadDeals({
  append = false,
  page = null,
  quiet = false,
  syncSelected = true,
} = {}) {
  if (append && (ui.isLoadingMore || !hasMoreDeals.value)) return false;

  if (!append) {
    dealsRequestGeneration += 1;
  }
  const requestGeneration = dealsRequestGeneration;
  const isList = currentPresentation.value === 'list';
  let nextPage = page || 1;
  if (!page && isList) nextPage = listCurrentPage.value;
  if (!page && !isList && append) {
    nextPage = Number(dealsMeta.value.page || 1) + 1;
  }

  if (append) {
    ui.isLoadMoreFailed = false;
    ui.isLoadingMore = true;
  } else {
    if (!quiet) {
      ui.isLoading = true;
      ui.error = null;
    }
    ui.isLoadMoreFailed = false;
    ui.isLoadingMore = false;
  }

  try {
    const { data } = await CrmDealsAPI.get(buildDealsFetchParams(nextPage));
    if (requestGeneration !== dealsRequestGeneration) return false;

    const nextDeals = normalizePayload(data);
    dealsMeta.value = normalizeMeta(data);
    if (isList) {
      const maxPage = Math.max(
        1,
        Math.ceil(Number(dealsMeta.value.totalCount || 0) / LIST_PAGE_SIZE)
      );
      if (listCurrentPage.value > maxPage) {
        listCurrentPage.value = maxPage;
        return loadDeals({ quiet, syncSelected });
      }
    }
    deals.value = append ? mergeDealsById(deals.value, nextDeals) : nextDeals;
    if (!append) {
      isDealListLoaded.value = true;
      ui.error = null;
    }
    if (typeof syncSelected !== 'function' || syncSelected()) {
      syncSelectedDeal(deals.value);
    }
    return true;
  } catch (error) {
    if (requestGeneration !== dealsRequestGeneration) return false;

    if (append) {
      ui.isLoadMoreFailed = true;
      useAlert(formatErrorMessage(error));
    } else if (!quiet) {
      ui.error = formatErrorMessage(error);
    }
    return false;
  } finally {
    if (requestGeneration === dealsRequestGeneration) {
      ui.isLoading = false;
      ui.isLoadingMore = false;
    }
  }
}

// The board stays mounted (hidden) under an open deal page so that coming back
// is instant; it must not keep paging in more deals in the background.
const loadMoreDeals = () =>
  isDealPage.value ? Promise.resolve(false) : loadDeals({ append: true });

const handleListPageChange = async page => {
  if (listCurrentPage.value === page) return;

  // Declared with the debounced reload helper below; UI handlers run after setup.
  // eslint-disable-next-line no-use-before-define
  scheduleDealsReload.cancel?.();
  listCurrentPage.value = page;
  await loadDeals();
};

async function applyDealMutation(deal, { syncSelected = true } = {}) {
  dealsRequestGeneration += 1;
  ui.isLoading = false;
  ui.isLoadingMore = false;
  const acceptedDeal = upsertDeal(deal);
  if (currentPresentation.value === 'list') {
    await loadDeals({ syncSelected });
  }

  return (
    deals.value.find(item => Number(item.id) === Number(deal.id)) ||
    acceptedDeal
  );
}

const handleDealWaitingUpdated = async deal => {
  const acceptedDeal = await applyDealMutation(deal);
  if (Number(selectedDeal.value?.id) === Number(acceptedDeal.id)) {
    selectedDeal.value = acceptedDeal;
    rebaseDealEditSnapshot(acceptedDeal);
  }
  loadTimeline(acceptedDeal.id);
};

const handlePresentationChange = async presentation => {
  if (currentPresentation.value === presentation) return;

  currentPresentation.value = presentation;
  if (presentation === 'board' && isAllPipelinesSelected.value) {
    const concretePipelineId = resolveConcretePipelineId('');
    filters.pipelineId = concretePipelineId;
    filterDraft.pipelineId = concretePipelineId;
  }
  await loadDeals();
};

const handleBoardSortChange = async sortKey => {
  if (boardSort.key === sortKey) return;

  boardSort.key = sortKey;
  await loadDeals();
};

// VueUse 12 debounced functions have no cancel(), so a pending reload would
// still fire after unmount or an account switch. A generation token makes the
// cancel() calls below effective.
let dealsReloadGeneration = 0;
const debouncedDealsReload = useDebounceFn((generation, quiet) => {
  if (generation === dealsReloadGeneration) loadDeals({ quiet });
}, 300);
const scheduleDealsReload = options =>
  debouncedDealsReload(dealsReloadGeneration, options?.quiet === true);
scheduleDealsReload.cancel = () => {
  dealsReloadGeneration += 1;
};

const hasCustomFieldFilters = () =>
  Object.keys(customFieldFilters.value || {}).length > 0;

// Whether a deal belongs on the board under the filters in force: true or
// false when this can be decided here, null when only the server can tell.
const dealMatchesCurrentFilters = deal => {
  if (
    hasCustomFieldFilters() ||
    listQuickFilters.q ||
    filters.nextAction ||
    filters.dateRange?.from ||
    filters.dateRange?.to
  ) {
    return null;
  }
  if (deal.archivedAt && !filters.archived) return false;
  if (filters.aiOnly && deal.dialogStatus !== 'pending') return false;

  const matchesId = (filterValue, dealValue) => {
    if (!filterValue) return true;
    if (filterValue === 'none') return !dealValue;
    return Number(dealValue) === Number(filterValue);
  };
  if (
    !matchesId(filters.companyId, deal.companyId) ||
    !matchesId(filters.ownerId, deal.ownerId) ||
    (!isAllPipelinesSelected.value &&
      !matchesId(filters.pipelineId, deal.pipelineId)) ||
    !matchesId(filters.stageId, deal.stageId) ||
    !matchesId(filters.teamId, deal.teamId)
  ) {
    return false;
  }
  if (filters.contactId) {
    return (deal.dealContacts || []).some(
      contact => Number(contact.contactId) === Number(filters.contactId)
    );
  }

  return true;
};

// The server sends `{ deal, meta, account_id }` (see action_cable_listener).
const handleCrmDealRealtimeEvent = payload => {
  const realtimeDeal = payload?.deal
    ? normalizePayload({ payload: payload.deal })
    : null;
  const dealId = Number(realtimeDeal?.id ?? payload?.deal_id);
  if (!dealId) return;

  // The open deal follows the newest version, so a stale draft is noticed
  // before the next save instead of by its rejection.
  if (
    realtimeDeal?.id &&
    Number(selectedDeal.value?.id) === dealId &&
    !isDealVersionNewer(selectedDeal.value, realtimeDeal)
  ) {
    selectedDeal.value = realtimeDeal;
  }
  // A deal page opened by its URL has no board yet; it loads on the way back.
  if (!isDealListLoaded.value) return;

  const isLoadedDeal = deals.value.some(item => Number(item.id) === dealId);
  const filterMatch = realtimeDeal?.id
    ? dealMatchesCurrentFilters(realtimeDeal)
    : null;
  if (isLoadedDeal && filterMatch === true) {
    // Same stage totals and ordering rules as any other in-place update.
    upsertDeal(realtimeDeal);
    return;
  }
  if (!isLoadedDeal && filterMatch === false) return;

  // The deal joined or left this board, or the filters need the server to
  // decide: refresh the data without the skeleton. Under an open deal page the
  // refresh waits until the user is back on the board.
  if (isDealPage.value) {
    isDealListLoaded.value = false;
    return;
  }
  scheduleDealsReload({ quiet: true });
};

const ensurePipelineFilterSelection = () => {
  const nextPipelineId = resolvePipelineFilterId(filters.pipelineId);
  if (!nextPipelineId) return;

  filters.pipelineId = nextPipelineId;
  filterDraft.pipelineId = nextPipelineId;
};

const selectPipelineFilter = async pipelineId => {
  const nextPipelineId = resolvePipelineFilterId(pipelineId);
  if (!nextPipelineId || isActivePipeline(nextPipelineId)) return;

  listCurrentPage.value = 1;
  filters.pipelineId = nextPipelineId;
  filters.stageId = resolveStageFilterId(filters.stageId, nextPipelineId);
  filterDraft.pipelineId = nextPipelineId;
  filterDraft.stageId = resolveStageFilterId(
    filterDraft.stageId,
    nextPipelineId
  );
  await loadDeals();
};

const openCreateStageSetup = () => {
  if (!canManageDeals.value || !selectedPipeline.value) return;

  router.push({
    name: 'crm_settings_index',
    params: { accountId: accountId.value },
    query: {
      action: 'create-stage',
      pipelineId: selectedPipeline.value.id,
    },
  });
};

const openDealSettings = () => {
  if (!canAccessDealSettings.value) return;

  router.push({
    name: 'crm_settings_index',
    params: { accountId: accountId.value },
    query: { pipelineId: selectedPipeline.value?.id },
  });
};

const customFieldFilterOptions = definition =>
  buildCustomFieldFilterOptions(definition, customFieldFilterLabels.value);

const customFieldAdvancedOperatorOptions = definition =>
  buildAdvancedCustomFieldOperatorOptions(
    definition,
    customFieldFilterLabels.value
  );

const customFieldAdvancedFilterSummary = definition =>
  buildCustomFieldFilterSummary(
    definition,
    customFieldFilterDraft.value?.[definition.key],
    customFieldFilterLabels.value
  );

const updateDealCustomFieldFilterDraft = (key, value) => {
  customFieldFilterDraft.value = {
    ...customFieldFilterDraft.value,
    [key]: value,
  };
};

const syncFilterDraft = () => {
  Object.assign(filterDraft, {
    archived: filters.archived,
    companyId: filters.companyId,
    contactId: filters.contactId,
    dateRange: { ...filters.dateRange },
    nextAction: filters.nextAction,
    ownerId: filters.ownerId,
    pipelineId: filters.pipelineId,
    showInactive: filters.showInactive,
    stageId: resolveStageFilterId(filters.stageId, filters.pipelineId),
    teamId: filters.teamId,
  });
  customFieldFilterDraft.value = { ...customFieldFilters.value };
};

const applyDealListFilterQuery = () => {
  const nextState = buildNextDealListFilterState({
    query: route.query || {},
    currentFilters: filters,
    currentSearchQuery: listQuickFilters.q,
    currentCustomFilters: customFieldFilters.value,
    currentPresentation: currentPresentation.value,
    resolvePipelineId: resolvePipelineFilterId,
    resolveStageId: resolveStageFilterId,
  });
  if (!nextState.applied) return false;

  listCurrentPage.value = 1;
  currentPresentation.value = nextState.presentation;
  Object.assign(filters, {
    ...nextState.filters,
    dateRange: { ...nextState.filters.dateRange },
  });
  if (listQuickFilters.q !== nextState.searchQuery) {
    scheduleDealsReload.cancel?.();
    suppressNextListSearchReload = true;
    listQuickFilters.q = nextState.searchQuery;
  }
  if (nextState.drilldown) {
    customFieldFilters.value = {};
    customFieldFilterDraft.value = {};
  }
  syncFilterDraft();

  return nextState.changed;
};

const updateFilterPopoverPosition = () => {
  const trigger = filterSearchTriggerRef.value;
  if (!trigger) return;

  const rect = trigger.getBoundingClientRect();
  const viewportPadding = 16;
  const width = Math.min(rect.width, window.innerWidth - viewportPadding * 2);
  const left = Math.min(
    Math.max(rect.left, viewportPadding),
    window.innerWidth - width - viewportPadding
  );

  filterPopoverStyle.value = {
    left: `${left}px`,
    maxHeight: `calc(100vh - ${rect.bottom + 24}px)`,
    top: `${rect.bottom + 8}px`,
    width: `${width}px`,
  };
};

const closeFilterPopover = () => {
  filterPopoverOpen.value = false;
};

const openFilterDialog = async () => {
  if (filterPopoverOpen.value) {
    updateFilterPopoverPosition();
    return;
  }

  syncFilterDraft();
  filterPopoverOpen.value = true;
  await nextTick();
  updateFilterPopoverPosition();
  await ensureSelectedFilterLookups();
};

const applyFilters = async () => {
  listCurrentPage.value = 1;
  Object.assign(filters, {
    archived: filterDraft.archived,
    companyId: filterDraft.companyId,
    contactId: filterDraft.contactId,
    dateRange: { ...filterDraft.dateRange },
    nextAction: filterDraft.nextAction,
    ownerId: filterDraft.ownerId,
    pipelineId: resolvePipelineFilterId(filterDraft.pipelineId),
    showInactive: filterDraft.showInactive,
    stageId: resolveStageFilterId(
      filterDraft.stageId,
      resolvePipelineFilterId(filterDraft.pipelineId)
    ),
    teamId: filterDraft.teamId,
  });
  customFieldFilters.value = normalizeCustomFieldFilters(
    filterableDealFieldDefinitions.value,
    customFieldFilterDraft.value,
    customFieldFilterLabels.value
  );
  closeFilterPopover();
  await loadDeals();
};

const resetFilters = async () => {
  scheduleDealsReload.cancel?.();
  suppressNextListSearchReload = Boolean(listQuickFilters.q);
  const defaults = defaultDealsPreferences();
  Object.assign(filters, {
    ...defaults.filters,
    dateRange: { ...defaults.filters.dateRange },
    pipelineId: filters.pipelineId,
  });
  customFieldFilters.value = {};
  customFieldFilterDraft.value = {};
  listQuickFilters.q = '';
  listCurrentPage.value = 1;
  syncFilterDraft();
  closeFilterPopover();
  await loadDeals();
};

const removeActiveFilter = async key => {
  scheduleDealsReload.cancel?.();
  if (key === 'q') {
    suppressNextListSearchReload = true;
    listQuickFilters.q = '';
  } else if (key.startsWith('custom:')) {
    const next = { ...customFieldFilters.value };
    delete next[key.slice(7)];
    customFieldFilters.value = next;
  } else if (key === 'dateRange') {
    filters.dateRange = { from: '', to: '', type: '' };
  } else if (Object.hasOwn(filters, key)) {
    filters[key] = typeof filters[key] === 'boolean' ? false : '';
  }
  listCurrentPage.value = 1;
  syncFilterDraft();
  if (filterPopoverOpen.value) {
    await nextTick();
    updateFilterPopoverPosition();
  }
  await loadDeals();
};

const applyQuickDealFilter = async preset => {
  const defaults = defaultDealsPreferences();
  Object.assign(filterDraft, {
    ...defaults.filters,
    dateRange: { ...defaults.filters.dateRange },
    pipelineId: filters.pipelineId,
  });
  customFieldFilterDraft.value = {};
  listQuickFilters.q = '';

  if (preset === 'mine') {
    filterDraft.ownerId = currentUserId.value;
  }

  if (preset === 'archived') {
    filterDraft.archived = true;
  }

  await applyFilters();
};

watch(dealActivityTab, tab => {
  if (tab === 'tasks') {
    hasVisitedDealTasksTab.value = true;
  }
});

watch(
  filterableDealFieldDefinitions,
  definitions => {
    customFieldFilters.value = normalizeCustomFieldFilters(
      definitions,
      customFieldFilters.value,
      customFieldFilterLabels.value
    );
    customFieldFilterDraft.value = normalizeCustomFieldFilters(
      definitions,
      customFieldFilterDraft.value,
      customFieldFilterLabels.value
    );
  },
  { immediate: true }
);

watch(
  () => listQuickFilters.q,
  () => {
    if (suppressNextListSearchReload) {
      suppressNextListSearchReload = false;
      return;
    }
    listCurrentPage.value = 1;
    if (!hasRestoredPreferences.value) return;

    scheduleDealsReload();
  }
);

watch(filteredListDeals, rows => {
  if (currentPresentation.value === 'list') return;

  if (!rows.length) {
    listCurrentPage.value = 1;
    return;
  }

  const maxPage = Math.max(1, Math.ceil(rows.length / LIST_PAGE_SIZE));

  if (listCurrentPage.value > maxPage) {
    listCurrentPage.value = maxPage;
  }
});

const handleDealStageChange = async ({ deal, stageId, position }) => {
  const currentDeal =
    deals.value.find(item => Number(item.id) === Number(deal.id)) || deal;
  const nextStageId = Number(stageId);
  const nextPosition = Number(position);

  if (
    !nextStageId ||
    (Number(currentDeal.stageId) === nextStageId &&
      (!nextPosition || Number(currentDeal.position) === nextPosition))
  ) {
    return;
  }

  const dealId = Number(currentDeal.id);
  if (pendingDealStageIds.has(dealId)) return;
  pendingDealStageIds.add(dealId);

  const stageChanging = Number(currentDeal.stageId) !== nextStageId;
  let closingReasons;
  try {
    const targetStage = findStageById(nextStageId);
    closingReasons = stageChanging
      ? await collectClosingReasonsForStage({ deal: currentDeal, targetStage })
      : [];
    if (stageChanging) {
      if (isStageReasonSelectionCancelled(closingReasons)) {
        pendingDealStageIds.delete(dealId);
        deals.value = [...deals.value];
        return;
      }
    }
  } catch (error) {
    pendingDealStageIds.delete(dealId);
    throw error;
  }

  if (isStageReasonSelectionCancelled(closingReasons)) {
    pendingDealStageIds.delete(dealId);
    deals.value = [...deals.value];
    return;
  }

  const optimisticDeal = {
    ...currentDeal,
    closingReasons: stageChanging ? closingReasons : currentDeal.closingReasons,
    position: nextPosition || currentDeal.position,
    stageId: nextStageId,
  };
  const mutationToken = Symbol(`deal-stage-mutation-${currentDeal.id}`);
  const editorGeneration = dealEditorGeneration;
  dealStageMutationTokens.set(currentDeal.id, mutationToken);
  upsertDeal(optimisticDeal);

  if (
    selectedDeal.value &&
    Number(selectedDeal.value.id) === Number(currentDeal.id)
  ) {
    selectedDeal.value = optimisticDeal;
    form.stageId = nextStageId;
  }

  try {
    const response =
      Number(currentDeal.stageId) === nextStageId
        ? await CrmDealsAPI.update(currentDeal.id, {
            lock_version: currentDeal.lockVersion,
            position: nextPosition || currentDeal.position,
          })
        : await CrmDealsAPI.transitionStage(currentDeal.id, {
            closing_reasons: closingReasons,
            lock_version: currentDeal.lockVersion,
            position: nextPosition || undefined,
            stage_id: nextStageId,
          });
    const updatedDeal = normalizePayload(response.data);
    if (dealStageMutationTokens.get(currentDeal.id) !== mutationToken) {
      return;
    }
    const displayedDeal = deals.value.find(
      item => Number(item.id) === Number(currentDeal.id)
    );
    if (isDealVersionNewer(displayedDeal, updatedDeal)) {
      if (
        dealEditorGeneration === editorGeneration &&
        Number(selectedDeal.value?.id) === Number(displayedDeal.id)
      ) {
        selectedDeal.value = displayedDeal;
        form.stageId = displayedDeal.stageId;
        rebaseDealEditSnapshot(displayedDeal, ['closing_reasons', 'stage_id']);
      }
      return;
    }
    const acceptedDeal = await applyDealMutation(updatedDeal, {
      syncSelected: () =>
        dealEditorGeneration === editorGeneration &&
        Number(selectedDeal.value?.id) === Number(currentDeal.id),
    });
    if (dealStageMutationTokens.get(currentDeal.id) !== mutationToken) {
      return;
    }

    if (
      dealEditorGeneration === editorGeneration &&
      selectedDeal.value &&
      Number(selectedDeal.value.id) === acceptedDeal.id
    ) {
      selectedDeal.value = acceptedDeal;
      form.stageId = acceptedDeal.stageId;
      rebaseDealEditSnapshot(acceptedDeal, ['closing_reasons', 'stage_id']);
    }
  } catch (error) {
    const isLatestMutation =
      dealStageMutationTokens.get(currentDeal.id) === mutationToken;
    if (!isLatestMutation) return;

    const displayedDeal = deals.value.find(
      item => Number(item.id) === Number(currentDeal.id)
    );
    const shouldRollback = canRollbackOptimisticDeal(
      displayedDeal,
      optimisticDeal
    );
    if (shouldRollback) {
      upsertDeal(currentDeal);
    }

    if (
      shouldRollback &&
      selectedDeal.value &&
      Number(selectedDeal.value.id) === Number(currentDeal.id)
    ) {
      selectedDeal.value = currentDeal;
      form.stageId = currentDeal.stageId;
    }

    const crmError = extractCrmError(error);
    if (
      stageChanging &&
      ['DEAL_STAGE_REQUIRES_FIELDS', 'DEAL_STAGE_ENTRY_RESTRICTED'].includes(
        crmError.code
      ) &&
      ((crmError.details?.missingFields || []).length > 0 ||
        crmError.details?.canOverride)
    ) {
      pendingStageEntry.value = {
        canOverride: Boolean(crmError.details?.canOverride),
        missingFields: crmError.details?.missingFields || [],
        position: nextPosition || undefined,
        ruleViolations: crmError.details?.ruleViolations || [],
        stageId: nextStageId,
      };
      stageRuleOverrideReason.value = '';
      if (isDealPage.value) {
        await openEditDrawer(currentDeal);
      } else {
        openDealPage(currentDeal);
      }
      return;
    }

    useAlert(formatErrorMessage(error));
  } finally {
    if (dealStageMutationTokens.get(currentDeal.id) === mutationToken) {
      dealStageMutationTokens.delete(currentDeal.id);
    }
    pendingDealStageIds.delete(dealId);
  }
};

const overridePendingStageEntry = async () => {
  if (
    !selectedDeal.value ||
    !pendingStageEntry.value?.canOverride ||
    !stageRuleOverrideReason.value.trim()
  ) {
    return;
  }

  const wasDrawerOpen = drawerOpen.value;
  const editorGeneration = dealEditorGeneration;
  const editorDealId = Number(selectedDeal.value.id);
  const isCurrentEditor = () =>
    (!wasDrawerOpen || drawerOpen.value) &&
    editorGeneration === dealEditorGeneration &&
    Number(selectedDeal.value?.id) === editorDealId;
  ui.isSaving = true;
  try {
    const response = await CrmDealsAPI.transitionStage(selectedDeal.value.id, {
      lock_version: selectedDeal.value.lockVersion,
      override: true,
      override_reason: stageRuleOverrideReason.value.trim(),
      position: pendingStageEntry.value.position,
      stage_id: pendingStageEntry.value.stageId,
    });
    const updatedDeal = await applyDealMutation(
      normalizePayload(response.data),
      {
        syncSelected: isCurrentEditor,
      }
    );
    if (!isCurrentEditor()) return;
    selectedDeal.value = updatedDeal;
    populateFormFromDeal(updatedDeal);
    captureFormBaseline();
    dealEditSnapshot.value = buildDealEditSnapshot(updatedDeal);
    pendingStageEntry.value = null;
    stageRuleOverrideReason.value = '';
    useAlert(t('CRM.DEALS.STAGE_ENTRY.OVERRIDE_SUCCESS'));
  } catch (error) {
    if (isCurrentEditor()) useAlert(formatErrorMessage(error));
  } finally {
    if (isCurrentEditor()) ui.isSaving = false;
  }
};

const lifecycleSuccessMessage = action => {
  if (action === 'closeWon') {
    return t('CRM.DEALS.LIFECYCLE.CLOSE_WON.SUCCESS');
  }
  if (action === 'closeLost') {
    return t('CRM.DEALS.LIFECYCLE.CLOSE_LOST.SUCCESS');
  }
  if (action === 'reopen') {
    return t('CRM.DEALS.LIFECYCLE.REOPEN.SUCCESS');
  }

  return t('CRM.DEALS.LIFECYCLE.UNDO.SUCCESS');
};

const lifecycleIdempotencyKey = (action, dealId) => {
  const nonce =
    window.crypto?.randomUUID?.() ||
    `${Date.now()}-${Math.random().toString(36).slice(2)}`;
  return `deal-${action}-${dealId}-${nonce}`;
};

const lifecycleStageByOutcome = outcome =>
  activePipelines.value
    .find(
      pipeline => Number(pipeline.id) === Number(selectedDeal.value?.pipelineId)
    )
    ?.stages?.find(
      stage => stage.active !== false && stage.outcome === outcome
    );

const lifecycleReopenStage = () => {
  const stages =
    activePipelines.value
      .find(
        pipeline =>
          Number(pipeline.id) === Number(selectedDeal.value?.pipelineId)
      )
      ?.stages?.filter(
        stage => stage.active !== false && stage.outcome === 'open'
      ) || [];
  return stages.find(stage => stage.default) || stages[0];
};

const callDealLifecycleApi = (action, dealId, payload) => {
  if (action === 'closeWon') return CrmDealsAPI.closeWon(dealId, payload);
  if (action === 'closeLost') return CrmDealsAPI.closeLost(dealId, payload);
  if (action === 'reopen') return CrmDealsAPI.reopen(dealId, payload);

  return CrmDealsAPI.undoTransition(dealId, payload);
};

const performDealLifecycleAction = async action => {
  if (!canManageDeals.value || !selectedDeal.value || isDealFormDirty.value) {
    return;
  }

  const deal = selectedDeal.value;
  const wasDrawerOpen = drawerOpen.value;
  const editorGeneration = dealEditorGeneration;
  const editorDealId = Number(deal.id);
  const isCurrentEditor = () =>
    (!wasDrawerOpen || drawerOpen.value) &&
    editorGeneration === dealEditorGeneration &&
    Number(selectedDeal.value?.id) === editorDealId;
  let closingReasons = [];
  let transitionTargetStage = null;
  if (action === 'closeLost') {
    const targetStage = lifecycleStageByOutcome('lost');
    closingReasons = await collectClosingReasonsForStage({ deal, targetStage });
    if (isStageReasonSelectionCancelled(closingReasons)) return;
  } else if (action === 'reopen') {
    transitionTargetStage = lifecycleReopenStage();
  }

  const payload = {
    idempotency_key: lifecycleIdempotencyKey(action, deal.id),
    lock_version: deal.lockVersion,
  };
  if (action === 'closeLost') payload.closing_reasons = closingReasons;
  if (action === 'reopen' && transitionTargetStage?.id)
    payload.stage_id = transitionTargetStage.id;
  if (action === 'undo') payload.event_id = latestUndoableTransition.value?.id;

  clearDealFormErrors();
  ui.isSaving = true;
  try {
    const response = await callDealLifecycleApi(action, deal.id, payload);
    const updatedDeal = await applyDealMutation(
      normalizePayload(response.data),
      {
        syncSelected: isCurrentEditor,
      }
    );
    if (!isCurrentEditor()) return;
    selectedDeal.value = updatedDeal;
    populateFormFromDeal(updatedDeal);
    captureFormBaseline();
    dealEditSnapshot.value = buildDealEditSnapshot(updatedDeal);
    await loadTimeline(updatedDeal.id);
    if (!isCurrentEditor()) return;
    useAlert(lifecycleSuccessMessage(action));
  } catch (error) {
    if (isCurrentEditor()) {
      applyDealFormErrors(error);
      useAlert(formatErrorMessage(error));
    }
  } finally {
    if (isCurrentEditor()) ui.isSaving = false;
  }
};

const saveComment = async body => {
  if (!selectedDeal.value) return;

  ui.isSavingComment = true;
  try {
    await CrmDealsAPI.createComment(selectedDeal.value.id, { body });
    await loadTimeline(selectedDeal.value.id);
  } catch (error) {
    useAlert(formatErrorMessage(error));
  } finally {
    ui.isSavingComment = false;
  }
};

const deleteComment = async comment => {
  if (!selectedDeal.value) return;

  ui.isSavingComment = true;
  try {
    await CrmDealsAPI.deleteComment(selectedDeal.value.id, comment.id);
    await loadTimeline(selectedDeal.value.id);
  } catch (error) {
    useAlert(formatErrorMessage(error));
  } finally {
    ui.isSavingComment = false;
  }
};

const clearDealPrefillQuery = async isCurrent => {
  if (!isCurrent()) return;
  const nextQuery = { ...route.query };
  crmPrefillKeys.forEach(key => {
    delete nextQuery[key];
  });

  await router.replace({ query: nextQuery });
};

const consumeDealPrefillQuery = async isCurrent => {
  if (queryValue('action') !== 'new') return;
  if (!isCurrent()) return;

  if (!canManageDeals.value) {
    await clearDealPrefillQuery(isCurrent);
    return;
  }

  const contactId = numericQueryValue('contactId');
  const companyId = numericQueryValue('companyId');

  await openCreateDrawer({
    amount: queryValue('amount') === '' ? '' : decimalQueryValue('amount'),
    companyId,
    contactIds: contactId ? [contactId] : [],
    currency: queryValue('currency') || defaultDealCurrency,
    description: queryValue('description') || '',
    expectedCloseOn: queryValue('expectedCloseOn') || '',
    originatingCommunicationThreadDisplayId: queryValue(
      'communicationThreadDisplayId'
    )
      ? `#${queryValue('communicationThreadDisplayId')}`
      : '',
    originatingCommunicationThreadId:
      numericQueryValue('originatingCommunicationThreadId') ||
      numericQueryValue('communicationThreadDisplayId'),
    originatingConversationDisplayId: queryValue('conversationDisplayId')
      ? `#${queryValue('conversationDisplayId')}`
      : '',
    originatingConversationId:
      numericQueryValue('originatingConversationId') ||
      numericQueryValue('conversationDisplayId'),
    ownerId: numericQueryValue('ownerId'),
    pipelineId: numericQueryValue('pipelineId') || form.pipelineId,
    primaryContactId: contactId,
    stageId: numericQueryValue('stageId') || form.stageId,
    teamId: numericQueryValue('teamId'),
    title: queryValue('title') || buildPrefillDealTitle(),
    winProbability: decimalQueryValue('winProbability'),
  });
  if (!isCurrent()) return;

  if (
    contactId &&
    !contactOptions.value.some(
      option => Number(option.value) === Number(contactId)
    )
  ) {
    const response = await ContactAPI.show(contactId);
    if (!isCurrent()) return;
    const contact = normalizePayload(response.data);
    contactOptions.value = [
      ...contactOptions.value,
      {
        label: [contact.name, contact.phoneNumber].filter(Boolean).join(' · '),
        value: contact.id,
      },
    ];
  }

  if (
    companyId &&
    companiesEnabled.value &&
    !companyOptions.value.some(
      option => Number(option.value) === Number(companyId)
    )
  ) {
    const response = await CompanyAPI.show(companyId);
    if (!isCurrent()) return;
    upsertCompanyOption(normalizePayload(response.data));
  }

  await clearDealPrefillQuery(isCurrent);
};

const consumeDealOpenQuery = async isCurrent => {
  const dealId = numericQueryValue('dealId');
  if (!dealId) return false;
  if (!isCurrent()) return true;

  const query = { ...route.query };
  delete query.dealId;
  await router.replace({
    name: 'crm_deal_show',
    params: { accountId: accountId.value, dealId },
    query,
  });

  return true;
};

const openDealFromRoute = async isCurrent => {
  dealOpenGeneration += 1;
  const generation = dealOpenGeneration;
  const dealId = Number(route.params.dealId);
  if (!Number.isSafeInteger(dealId) || dealId <= 0) {
    isDealLoading.value = false;
    dealPageError.value = t('CRM.ERRORS.LOAD_TITLE');
    return;
  }

  dealPageError.value = null;
  isDealLoading.value = true;
  try {
    let deal = deals.value.find(record => Number(record.id) === dealId);
    if (!deal) {
      const { data } = await CrmDealsAPI.show(dealId);
      if (!isCurrent()) return;
      dealsMeta.value = { ...dealsMeta.value, ...normalizeMeta(data) };
      deal = normalizePayload(data);
    }
    if (!isCurrent()) return;
    await openEditDrawer(deal);
  } catch (error) {
    if (isCurrent()) {
      closeDrawer();
      dealPageError.value = formatErrorMessage(error);
    }
  } finally {
    // The flag must also drop when the user left the route while this was
    // still waiting. Only a newer open of a deal takes it over.
    if (generation === dealOpenGeneration) isDealLoading.value = false;
  }
};

watch(
  dealFieldDefinitions,
  definitions => {
    if (
      !drawerOpen.value ||
      selectedDeal.value ||
      !pendingCreateCustomFieldDefaultsHydration.value ||
      !definitions.length
    ) {
      return;
    }

    form.customAttributes = mergeMissingDefaultCustomAttributes(
      form.customAttributes,
      definitions
    );
    pendingCreateCustomFieldDefaultsHydration.value = false;
  },
  { immediate: true }
);

watch(
  () => form.pipelineId,
  pipelineId => {
    const pipeline = referencesStore.pipelines.find(
      item => Number(item.id) === Number(pipelineId)
    );
    const defaultStage = defaultStageForPipeline(pipeline);

    if (
      !pipeline?.stages?.some(
        stage => Number(stage.id) === Number(form.stageId)
      )
    ) {
      form.stageId = defaultStage?.id || '';
    }
  }
);

watch(
  () => [...form.contactIds],
  contactIds => {
    const normalizedContactIds = contactIds.map(Number);

    if (!normalizedContactIds.length) {
      form.primaryContactId = '';
      return;
    }

    if (
      !form.primaryContactId ||
      !normalizedContactIds.includes(Number(form.primaryContactId))
    ) {
      form.primaryContactId = normalizedContactIds[0] || '';
    }
  }
);

watch(
  [
    linkedConversationId,
    linkedCommunicationThreadId,
    linkedConversationDisplayId,
    linkedCommunicationThreadDisplayId,
  ],
  ([
    conversationId,
    communicationThreadId,
    conversationDisplayId,
    communicationThreadDisplayId,
  ]) => {
    if (
      !conversationId &&
      !communicationThreadId &&
      !conversationDisplayId &&
      !communicationThreadDisplayId &&
      !selectedDeal.value
    ) {
      showLinkedConversationPanel.value = false;
    }
  }
);

watch(
  [
    currentPresentation,
    listSort,
    () => ({ ...boardSort }),
    () => ({ ...boardSortDirections }),
    () => ({ ...filters }),
    () => listQuickFilters.q,
  ],
  () => {
    persistDealsPreferences();
  },
  { deep: true }
);

const toggleBoardSortDirection = async stageId => {
  const key = String(stageId);
  boardSortDirections[key] =
    boardSortDirections[key] === 'desc' ? 'asc' : 'desc';
  await loadDeals();
};

onBeforeRouteLeave(() => {
  showLinkedConversationPanel.value = false;
  closeFilterPopover();

  if (drawerOpen.value) {
    closeDrawer();
  }
});

onBeforeUnmount(() => {
  isComponentUnmounted = true;
  dealUiActionGeneration += 1;
  dealsPageInitializationGeneration += 1;
  dealEditorGeneration += 1;
  ui.isSaving = false;
  resetDealConflict();
  emitter.off(BUS_EVENTS.CRM_DEAL_REALTIME_EVENT, handleCrmDealRealtimeEvent);
  scheduleDealsReload.cancel?.();
  dealsRequestGeneration += 1;
});

const handleDealUiActionQuery = async () => {
  if (!hasRestoredPreferences.value || !canViewDeals.value) return;
  dealUiActionGeneration += 1;
  const generation = dealUiActionGeneration;
  const requestAccountId = Number(accountId.value);
  const routeAccountId = Number(route.params?.accountId);
  const querySnapshot = JSON.stringify(route.query);
  const routeDealId = route.params?.dealId;
  const isCurrent = () =>
    generation === dealUiActionGeneration &&
    Number(accountId.value) === requestAccountId &&
    Number(route.params?.accountId) === routeAccountId &&
    JSON.stringify(route.query) === querySnapshot &&
    route.params?.dealId === routeDealId &&
    !isComponentUnmounted;

  if (isDealPage.value) {
    await openDealFromRoute(isCurrent);
    return;
  }
  if (await consumeDealOpenQuery(isCurrent)) return;
  if (isCurrent()) await consumeDealPrefillQuery(isCurrent);
};

const initializeDealsPage = async ({ reloadDirectory = false } = {}) => {
  dealsPageInitializationGeneration += 1;
  const generation = dealsPageInitializationGeneration;
  const requestAccountId = Number(accountId.value);
  const isCurrent = () =>
    generation === dealsPageInitializationGeneration &&
    Number(accountId.value) === requestAccountId;

  dealsRequestGeneration += 1;
  ui.error = null;
  ui.isLoading = true;
  isPipelineSelectionPending.value = true;
  let listLoadStarted = false;

  try {
    if (reloadDirectory || !agents.value.length) {
      await store.dispatch('agents/get', { throwOnError: true });
    }
    if (!isCurrent()) return;

    if (reloadDirectory || !teams.value.length) {
      await store.dispatch('teams/get');
    }
    if (!isCurrent()) return;

    const referencePromises = [
      loadPipelineReferences(),
      referencesStore.loadFieldDefinitions('deal'),
    ];
    if (isTasksFeatureEnabled.value) {
      referencePromises.push(
        referencesStore.loadTaskStatuses(),
        referencesStore.loadTaskTypes(),
        referencesStore.loadFieldDefinitions('task')
      );
    }
    await Promise.all(referencePromises);
    if (!isCurrent()) return;

    ensurePipelineFilterSelection();
    applyDealListFilterQuery();
    resetForm();
    hasRestoredPreferences.value = true;
    persistDealsPreferences();
    if (!isDealPage.value) {
      listLoadStarted = true;
      const listLoadCommitted = await loadDeals();
      if (!isCurrent() || !listLoadCommitted || ui.error) return;
      await restoreDealListScroll();
    }
    if (!isCurrent()) return;

    isPipelineSelectionPending.value = false;
    await handleDealUiActionQuery();
  } catch (error) {
    if (isCurrent()) ui.error = formatErrorMessage(error);
  } finally {
    if (isCurrent()) {
      if (!listLoadStarted) ui.isLoading = false;
      isPipelineSelectionPending.value = false;
    }
  }
};

// A failed deal shows its own error with a retry for that deal; anything else
// that is wrong on a deal page is the bootstrap (references, directories).
const dealPageErrorMessage = computed(() => dealPageError.value || ui.error);
const retryDealPage = () =>
  dealPageError.value
    ? handleDealUiActionQuery()
    : initializeDealsPage({ reloadDirectory: true });

onMounted(async () => {
  if (!canViewDeals.value) return;
  emitter.on(BUS_EVENTS.CRM_DEAL_REALTIME_EVENT, handleCrmDealRealtimeEvent);
  restoreDealsPreferences();
  await initializeDealsPage();
});

watch(accountId, async nextAccountId => {
  persistDealsPreferences(restoredPreferencesAccountKey);
  dealUiActionGeneration += 1;
  dealsPageInitializationGeneration += 1;
  scheduleDealsReload.cancel?.();
  dealsRequestGeneration += 1;
  contactSearchGeneration += 1;
  companySearchGeneration += 1;
  suppressNextListSearchReload = false;
  hasRestoredPreferences.value = false;
  isDealListLoaded.value = false;
  dealPageError.value = null;
  deals.value = [];
  dealsMeta.value = {
    count: 0,
    hasMore: false,
    page: 1,
    perPage: LIST_PAGE_SIZE,
    totalCount: 0,
  };
  listCurrentPage.value = 1;
  selectedDealIds.value = [];
  closeDrawer();
  restoreDealsPreferences();
  await nextTick();
  if (
    Number(accountId.value) !== Number(nextAccountId) ||
    !canViewDeals.value
  ) {
    return;
  }

  await initializeDealsPage({ reloadDirectory: true });
});

watch(
  () => route.params?.dealId,
  async (dealId, previousDealId) => {
    if (!hasRestoredPreferences.value || !canViewDeals.value) return;
    if (previousDealId) closeDrawer();
    dealPageError.value = null;
    if (dealId) {
      await handleDealUiActionQuery();
    } else if (previousDealId) {
      // Back on the board: load it if it never was (deal page opened by URL),
      // a request failed, or a deal joined/left it while the page was open.
      if (!isDealListLoaded.value || ui.error) await loadDeals();
      await restoreDealListScroll();
    }
  }
);

watch(
  () => [
    route.query?.drilldown,
    route.query?.pipelineId,
    route.query?.stageId,
    route.query?.ownerId,
    route.query?.nextAction,
    route.query?.view,
  ],
  async () => {
    if (!hasRestoredPreferences.value || !canViewDeals.value) return;
    if (!applyDealListFilterQuery()) return;

    await loadDeals();
  }
);

watch(
  () => [
    route.query?.dealId,
    route.query?.action,
    route.query?.source,
    route.query?.title,
    route.query?.description,
    route.query?.amount,
    route.query?.currency,
    route.query?.expectedCloseOn,
    route.query?.contactId,
    route.query?.companyId,
    route.query?.ownerId,
    route.query?.teamId,
    route.query?.pipelineId,
    route.query?.stageId,
    route.query?.winProbability,
    route.query?.communicationThreadDisplayId,
    route.query?.conversationDisplayId,
    route.query?.originatingCommunicationThreadId,
    route.query?.originatingConversationId,
  ],
  handleDealUiActionQuery
);
</script>

<template>
  <section
    class="relative flex flex-1 min-h-0 overflow-hidden bg-n-background"
    :aria-busy="isPipelineSelectionPending"
  >
    <!-- Keep the mounted list measurable for scroll restoration during bootstrap. -->
    <div
      v-if="!isDealPage && isPipelineSelectionPending"
      class="absolute inset-0 overflow-hidden px-6 pb-5 pt-3"
    >
      <CrmPageSkeleton :presentation="currentPresentation" />
    </div>
    <div
      v-show="!isDealPage"
      :class="{ invisible: isPipelineSelectionPending }"
      class="flex min-w-0 flex-1 flex-col overflow-hidden md:order-last"
    >
      <SchedulingPageHeader
        actions-class="shrink-0"
        center-class="min-w-[min(100%,11rem)] flex-1"
        content-class="md:!items-center xl:flex-nowrap !gap-x-3"
        title-class="!min-w-0 !flex-none"
        :title="selectedPipelineLabel"
      >
        <template #title>
          <div
            v-if="!isPipelineSelectionPending"
            class="flex min-w-0 items-center gap-2.5"
          >
            <SelectMenu
              :model-value="
                isAllPipelinesSelected
                  ? 'all'
                  : String(filters.pipelineId || selectedPipeline?.id || '')
              "
              :options="pipelineFilterOptions"
              :label="selectedPipelineLabel"
              size="sm"
              variant="ghost"
              trigger-class="!h-8 !min-w-0 !max-w-[18rem] !px-0 !text-heading-1 !text-n-slate-12 hover:!bg-transparent"
              :highlight-trigger="false"
              sub-menu-align="start"
              sub-menu-position="bottom"
              @update:model-value="selectPipelineFilter"
            />
            <span
              v-if="!ui.isLoading && !ui.error"
              class="shrink-0 whitespace-nowrap text-xs font-medium tabular-nums text-n-slate-11"
              data-test="pipeline-summary"
            >
              {{ pipelineSummary }}
            </span>
          </div>
          <span
            v-else
            data-test="pipeline-title-loading"
            class="h-6 w-28 animate-pulse rounded-md bg-n-alpha-2"
          />
        </template>
        <template #left>
          <SchedulingViewSwitcher
            icon-only
            :model-value="currentPresentation"
            :views="viewOptions"
            @update:model-value="handlePresentationChange"
          />
        </template>
        <template #center>
          <div
            ref="filterSearchTriggerRef"
            class="flex min-h-8 w-full sm:w-auto sm:min-w-44 flex-1 flex-wrap items-center gap-1.5 rounded-lg bg-n-alpha-black2 px-2.5 py-1 outline outline-1 -outline-offset-1 outline-n-weak transition-colors hover:outline-n-slate-6 focus-within:outline-n-brand"
            @click="openFilterDialog"
          >
            <CrmDealFilterChips
              v-if="activeFilterChips.length"
              :chips="activeFilterChips"
              @remove="removeActiveFilter"
              @reset="resetFilters"
            />
            <Input
              size="sm"
              type="search"
              :model-value="listQuickFilters.q"
              :placeholder="$t('CRM.DEALS.LIST.SEARCH_PLACEHOLDER')"
              class="min-w-24 flex-1"
              custom-input-class="!h-6 !bg-transparent !px-0.5 !py-0 !outline-none focus:!outline-none hover:!outline-none"
              @focus="openFilterDialog"
              @click="updateFilterPopoverPosition"
              @keydown.esc="closeFilterPopover"
              @update:model-value="listQuickFilters.q = $event"
            />
            <Icon
              icon="i-lucide-search"
              class="size-4 shrink-0 text-n-slate-11"
            />
          </div>
        </template>
        <template #actions>
          <SelectMenu
            v-if="currentPresentation === 'board'"
            icon="i-lucide-arrow-down-up"
            :model-value="boardSort.key"
            :options="boardSortOptions"
            :label="selectedBoardSortLabel"
            sub-menu-position="bottom"
            @update:model-value="handleBoardSortChange"
          />
          <SelectMenu
            v-if="canViewDeals"
            icon="i-lucide-download"
            :model-value="selectedExportFormat"
            :options="exportFormatOptions"
            :label="$t('CRM.DEALS.EXPORT.BUTTON')"
            :disabled="isExportingDeals || ui.isLoading"
            sub-menu-position="bottom"
            data-test="export-deals-menu"
            @update:model-value="handleExportDeals"
          />
          <Button
            v-if="canManageDeals"
            size="sm"
            :color="bulkSelectionMode ? 'blue' : 'slate'"
            :variant="bulkSelectionMode ? 'faded' : 'outline'"
            icon="i-lucide-check-square"
            :label="$t('CRM.DEALS.BULK_ACTIONS')"
            data-test="toggle-bulk-actions"
            @click="toggleBulkSelectionMode"
          />
          <Button
            v-if="canManageDeals"
            size="sm"
            icon="i-lucide-plus"
            :label="$t('CRM.DEALS.NEW_DEAL')"
            @click="openCreateDrawer()"
          />
          <Button
            v-if="canAccessDealSettings"
            size="sm"
            color="slate"
            variant="ghost"
            icon="i-lucide-settings"
            class="!size-8 !text-n-slate-11 hover:!text-n-slate-12"
            :aria-label="$t('SIDEBAR.SETTINGS')"
            :title="$t('SIDEBAR.SETTINGS')"
            @click="openDealSettings"
          />
        </template>
      </SchedulingPageHeader>

      <div
        ref="dealsListScrollRef"
        class="flex-1"
        :class="
          shouldRenderBoard && !ui.isLoading && !ui.error
            ? 'min-h-0 overflow-hidden'
            : 'overflow-y-auto'
        "
      >
        <div
          :class="
            shouldRenderBoard && !ui.isLoading && !ui.error
              ? 'flex h-full min-h-0 flex-col px-6 pb-5 pt-3'
              : 'flex flex-col gap-4 px-6 pb-5 pt-3'
          "
        >
          <CrmPageSkeleton
            v-if="ui.isLoading"
            :presentation="currentPresentation"
            :column-count="visibleBoardStages.length"
          />

          <SchedulingErrorState
            v-else-if="ui.error"
            :title="$t('CRM.ERRORS.LOAD_TITLE')"
            :description="formatErrorMessage(ui.error)"
            @retry="initializeDealsPage({ reloadDirectory: true })"
          />

          <SchedulingEmptyState
            v-else-if="currentPresentation === 'board' && !hasBoardStages"
            icon="i-lucide-columns-3"
            :title="$t('CRM.DEALS.BOARD.EMPTY_PIPELINE_TITLE')"
            :description="$t('CRM.DEALS.BOARD.EMPTY_PIPELINE_DESCRIPTION')"
            :action-label="
              canManageDeals ? $t('CRM.DEALS.BOARD.CREATE_STAGE') : ''
            "
            @action="openCreateStageSetup"
          />

          <CrmDealBoard
            v-else-if="currentPresentation === 'board'"
            ref="dealBoardRef"
            class="min-h-0 flex-1"
            :bulk-selection-mode="bulkSelectionMode"
            :can-manage="canManageDeals"
            :can-reorder="!hasListSearchQuery"
            :deals="boardDeals"
            :default-currency="defaultDealCurrency"
            :field-definitions="dealFieldDefinitions"
            :has-more="hasMoreDeals && !isDealPage"
            :is-loading-more="ui.isLoadingMore"
            :load-more-failed="ui.isLoadMoreFailed"
            :owners="ownerOptions"
            :show-sort-toggle="boardSort.key !== MANUAL_BOARD_SORT_KEY"
            :stage-amounts-minor="stageAmountsMinor"
            :stage-counts="stageCounts"
            :stages="visibleBoardStages"
            :sort-direction-labels="boardSortDirectionLabels"
            :selected-deal-ids="selectedDealIds"
            :sort-directions="boardSortDirections"
            :sort-key="boardSort.key"
            @change-stage="handleDealStageChange"
            @load-more="loadMoreDeals"
            @select-deal="openDealPage"
            @toggle-deal-selection="toggleSingleDealSelection"
            @toggle-stage-selection="toggleStageDealSelection"
            @toggle-sort-direction="toggleBoardSortDirection"
          />

          <SchedulingEmptyState
            v-else-if="deals.length === 0"
            icon="i-lucide-briefcase-business"
            title=""
            :description="
              hasListSearchQuery && currentPresentation === 'list'
                ? $t('CRM.DEALS.LIST.EMPTY_FILTERED')
                : $t('CRM.DEALS.EMPTY_DESCRIPTION')
            "
            :action-label="
              canManageDeals && !hasListSearchQuery
                ? $t('CRM.DEALS.NEW_DEAL')
                : ''
            "
            @action="openCreateDrawer()"
          />

          <div
            v-else-if="currentPresentation === 'list'"
            class="overflow-hidden rounded-xl bg-n-solid-2 outline outline-1 -outline-offset-1 outline-n-weak"
          >
            <SchedulingRecordTable
              borderless
              class="crm-deal-list-table !rounded-none !bg-transparent"
              :columns="tableColumns"
              :rows="paginatedListDeals"
              :row-class="dealListRowClass"
              :sort-state="listSort"
              @sort="handleListSortChange"
            >
              <template #header-select>
                <Checkbox
                  :model-value="allPageDealsSelected"
                  :indeterminate="somePageDealsSelected"
                  :aria-label="$t('CRM.DEALS.LIST.SELECT_ALL')"
                  @change="togglePageDealSelection"
                />
              </template>

              <template #empty>
                {{
                  hasListSearchQuery
                    ? $t('CRM.DEALS.LIST.EMPTY_FILTERED')
                    : $t('SCHEDULING.GENERAL.NO_DATA')
                }}
              </template>

              <template #cell-select="{ row }">
                <Checkbox
                  v-model="selectedDealIds"
                  :value="Number(row.id)"
                  :aria-label="
                    $t('CRM.DEALS.LIST.SELECT_ROW', { title: row.title })
                  "
                />
              </template>

              <template #cell-title="{ row }">
                <div class="grid min-w-0 w-full gap-0.5">
                  <span class="flex min-w-0 items-center gap-2 overflow-hidden">
                    <button
                      type="button"
                      class="min-w-0 flex-1 overflow-hidden border-0 bg-transparent p-0 text-left"
                      :title="row.title"
                      @click="openDealPage(row)"
                    >
                      <span class="block truncate font-medium text-n-slate-12">
                        {{ row.title }}
                      </span>
                    </button>
                    <span
                      v-if="row.archivedAt"
                      class="shrink-0 rounded-md bg-n-amber-9/10 px-1.5 py-0.5 text-[10px] font-medium text-n-amber-11"
                    >
                      {{ $t('CRM.GENERAL.ARCHIVED') }}
                    </span>
                  </span>
                  <span
                    v-if="row.nextAction?.kind === 'task'"
                    class="block truncate text-[11px] text-n-slate-10"
                  >
                    {{ formatDealNextAction(row) }}
                  </span>
                </div>
              </template>

              <template #cell-primaryContact="{ row }">
                <span
                  class="block truncate text-sm text-n-slate-12"
                  :title="row.primaryContact?.name"
                >
                  {{
                    row.primaryContact?.name || $t('CRM.GENERAL.EMPTY_VALUE')
                  }}
                </span>
              </template>

              <template #cell-company="{ row }">
                <span
                  class="block truncate text-sm text-n-slate-12"
                  :title="row.company?.name"
                >
                  {{ row.company?.name || $t('CRM.GENERAL.EMPTY_VALUE') }}
                </span>
              </template>

              <template #cell-stage="{ row }">
                <CrmDealStageMenu
                  v-if="canManageDeals"
                  display-variant="list"
                  :model-value="row.stageId"
                  :stages="listStageOptionsForDeal(row)"
                  @update:model-value="
                    handleDealStageChange({ deal: row, stageId: $event })
                  "
                />
                <CrmDealStageMenu
                  v-else
                  disabled
                  display-variant="list"
                  :model-value="row.stageId"
                  :stages="listStageOptionsForDeal(row)"
                />
              </template>

              <template #cell-amount="{ row }">
                <span
                  class="block w-full pr-5 text-right text-sm tabular-nums text-n-slate-12"
                >
                  {{ formatDealAmountLabel(row) }}
                </span>
              </template>
            </SchedulingRecordTable>

            <PaginationFooter
              v-if="shouldShowListPagination"
              class="!border-t !border-n-weak !bg-transparent before:!hidden"
              :current-page="listCurrentPage"
              :total-items="dealsMeta.totalCount"
              :items-per-page="LIST_PAGE_SIZE"
              @update:current-page="handleListPageChange"
            />
            <div
              v-if="currentPresentation === 'board' && hasMoreDeals"
              class="flex justify-center border-t border-n-weak bg-n-surface-1/70 px-4 py-3"
            >
              <Button
                size="sm"
                color="slate"
                variant="ghost"
                icon="i-lucide-plus"
                :is-loading="ui.isLoadingMore"
                :label="$t('CRM.DEALS.LOAD_MORE')"
                @click="loadMoreDeals"
              />
            </div>
          </div>
          <div
            v-if="canManageDeals && selectedDealIds.length > 0 && !isDealPage"
            data-test="crm-deals-bulk-bar"
            class="sticky bottom-3 z-30 mx-auto mt-3 flex flex-wrap items-center gap-2 rounded-xl bg-n-solid-2 px-4 py-2.5 shadow-lg outline outline-1 -outline-offset-1 outline-n-brand/40"
          >
            <span class="text-xs font-semibold text-n-slate-12">
              {{
                $t('CRM.DEALS.LIST.SELECTED_COUNT', {
                  count: selectedDealIds.length,
                })
              }}
            </span>

            <div class="flex items-center gap-1.5 border-l border-n-weak pl-2">
              <select
                v-model="bulkStageId"
                data-test="bulk-stage-select"
                class="h-8 rounded-lg border border-n-weak bg-n-solid-1 px-2.5 text-xs text-n-slate-12 focus:border-n-brand focus:outline-none"
              >
                <option value="">{{ 'Сменить этап...' }}</option>
                <option
                  v-for="stage in boardStages"
                  :key="stage.id"
                  :value="stage.id"
                >
                  {{ stage.label }}
                </option>
              </select>
              <Button
                size="xs"
                color="blue"
                variant="faded"
                label="Применить"
                data-test="bulk-stage-apply"
                :disabled="!bulkStageId || isBulkActionSubmitting"
                @click="handleBulkStageApply"
              />
            </div>

            <div class="flex items-center gap-1.5 border-l border-n-weak pl-2">
              <select
                v-model="bulkOwnerId"
                data-test="bulk-owner-select"
                class="h-8 rounded-lg border border-n-weak bg-n-solid-1 px-2.5 text-xs text-n-slate-12 focus:border-n-brand focus:outline-none"
              >
                <option value="">
                  {{ $t('CRM.DEALS.LIST.OWNER_PLACEHOLDER') }}
                </option>
                <option value="none">
                  {{ $t('CRM.DEALS.LIST.NO_OWNER') }}
                </option>
                <option
                  v-for="owner in ownerOptions"
                  :key="owner.value"
                  :value="owner.value"
                >
                  {{ owner.label }}
                </option>
              </select>
              <Button
                size="xs"
                color="blue"
                variant="faded"
                label="Назначить"
                data-test="bulk-owner-apply"
                :disabled="bulkOwnerId === '' || isBulkActionSubmitting"
                @click="handleBulkOwnerApply"
              />
            </div>

            <div class="flex items-center gap-1.5 border-l border-n-weak pl-2">
              <Button
                size="xs"
                color="slate"
                variant="faded"
                icon="i-lucide-archive"
                :label="
                  allSelectedDealsArchived ? 'Разархивировать' : 'В архив'
                "
                data-test="bulk-archive-btn"
                :disabled="isBulkActionSubmitting"
                @click="handleBulkArchive"
              />
              <Button
                size="xs"
                color="ruby"
                variant="faded"
                icon="i-lucide-trash-2"
                label="Удалить"
                data-test="bulk-delete-btn"
                :disabled="isBulkActionSubmitting"
                @click="handleBulkDelete"
              />
              <Button
                size="xs"
                color="slate"
                variant="ghost"
                icon="i-lucide-x"
                label="Снять выделение"
                data-test="bulk-clear-btn"
                :disabled="isBulkActionSubmitting"
                @click="clearDealSelection"
              />
            </div>
          </div>
        </div>
      </div>
    </div>

    <div v-if="isDealPage && !drawerOpen" class="flex min-h-0 flex-1 flex-col">
      <header class="border-b border-n-weak bg-n-surface-1 px-4 py-2">
        <Button
          size="sm"
          color="slate"
          variant="ghost"
          icon="i-lucide-arrow-left"
          :label="$t('CRM.GENERAL.BACK')"
          @click="returnToDeals"
        />
      </header>
      <div class="flex min-h-0 flex-1 items-center justify-center">
        <SchedulingErrorState
          v-if="dealPageErrorMessage"
          :title="$t('CRM.ERRORS.LOAD_TITLE')"
          :description="dealPageErrorMessage"
          @retry="retryDealPage"
        />
        <CrmPageSkeleton v-else presentation="list" />
      </div>
    </div>

    <Transition
      enter-active-class="transition-opacity duration-200 ease-out"
      enter-from-class="opacity-0"
      enter-to-class="opacity-100"
      leave-active-class="transition-opacity duration-150 ease-in"
      leave-from-class="opacity-100"
      leave-to-class="opacity-0"
    >
      <div
        v-if="drawerOpen"
        :class="
          isDealPage
            ? 'flex min-h-0 min-w-0 flex-1'
            : 'modal-mask fixed inset-0 z-[110] bg-modal-backdrop-light p-3 backdrop-blur-[4px] dark:bg-modal-backdrop-dark'
        "
      >
        <div :class="drawerModalClass">
          <div
            v-if="isDealPage"
            data-testid="crm-deal-page-tabs"
            class="grid grid-cols-2 border-b border-n-weak bg-n-alpha-black2 p-1 lg:hidden"
            role="tablist"
            :aria-label="$t('CRM.DEALS.TABS.PAGE_LABEL')"
          >
            <button
              type="button"
              class="inline-flex h-8 items-center justify-center rounded-lg px-3 text-sm font-medium transition-colors"
              :class="
                dealPageTab === 'deal'
                  ? 'bg-n-solid-1 text-n-slate-12 shadow-sm'
                  : 'text-n-slate-11 hover:text-n-slate-12'
              "
              role="tab"
              :aria-selected="dealPageTab === 'deal'"
              @click="dealPageTab = 'deal'"
            >
              {{ $t('CRM.DEALS.TABS.DEAL') }}
            </button>
            <button
              type="button"
              class="inline-flex h-8 items-center justify-center rounded-lg px-3 text-sm font-medium transition-colors"
              :class="
                dealPageTab === 'chat'
                  ? 'bg-n-solid-1 text-n-slate-12 shadow-sm'
                  : 'text-n-slate-11 hover:text-n-slate-12'
              "
              role="tab"
              :aria-selected="dealPageTab === 'chat'"
              @click="dealPageTab = 'chat'"
            >
              {{ $t('CRM.GENERAL.CHAT') }}
            </button>
          </div>
          <aside
            data-testid="crm-deal-card"
            class="min-w-0 w-full flex-col overflow-hidden bg-n-solid-2"
            :class="{
              'flex h-full md:w-[28rem] md:min-w-[28rem] xl:w-[30rem] xl:min-w-[30rem]':
                !isDealPage,
              'min-h-0 flex-1 lg:h-full lg:w-1/3 lg:flex-none lg:border-r lg:border-n-weak':
                isDealPage,
              flex: !isDealPage || dealPageTab === 'deal',
              'hidden lg:flex': isDealPage && dealPageTab === 'chat',
              'md:border-r md:border-n-weak':
                !isDealPage &&
                showLinkedConversationPanel &&
                !canOpenLinkedConversation,
            }"
          >
            <header
              class="flex items-center gap-2 border-b border-n-weak bg-n-surface-1 px-4 py-2"
            >
              <Button
                v-if="isDealPage"
                size="sm"
                color="slate"
                variant="ghost"
                icon="i-lucide-arrow-left"
                :label="$t('CRM.GENERAL.BACK')"
                @click="returnToDeals"
              />
              <input
                id="crm-deal-drawer-title"
                class="reset-base min-w-0 flex-1 border-none bg-transparent text-base font-semibold text-n-slate-12 outline-none placeholder:text-n-slate-10"
                :aria-label="$t('CRM.DEALS.FORM.TITLE')"
                :placeholder="
                  selectedDeal
                    ? $t('CRM.DEALS.FORM.TITLE')
                    : $t('CRM.DEALS.CREATE_TITLE')
                "
                :readonly="!canManageDeals"
                :value="form.title"
                @input="form.title = $event.target.value"
              />

              <Button
                v-if="selectedDeal && canManageDeals"
                v-tooltip.top="archiveTooltip"
                size="sm"
                color="slate"
                variant="ghost"
                :icon="
                  selectedDeal.archivedAt
                    ? 'i-lucide-archive-restore'
                    : 'i-lucide-archive'
                "
                @click="toggleArchived(selectedDeal)"
              />
              <Button
                v-if="canManageDeals && shouldShowDealSaveAction"
                size="sm"
                :is-loading="ui.isSaving"
                :disabled="disableDealSave"
                :label="
                  selectedDeal
                    ? $t('CRM.GENERAL.SAVE')
                    : $t('CRM.GENERAL.CREATE')
                "
                @click="saveDeal"
              />
              <Button
                v-if="!isDealPage && canOpenLinkedConversation"
                size="sm"
                color="slate"
                variant="ghost"
                icon="i-lucide-message-square"
                :label="$t('CRM.GENERAL.CHAT')"
                @click="openLinkedConversation"
              />
              <Button
                size="sm"
                color="slate"
                variant="ghost"
                icon="i-lucide-x"
                @click="closeDealEditor"
              />
            </header>

            <CrmDealLifecycleActions
              v-if="
                selectedDeal &&
                canManageDeals &&
                !selectedDeal.archivedAt &&
                !pendingStageEntry
              "
              :can-undo="Boolean(latestUndoableTransition)"
              :disabled="isDealFormDirty"
              :disabled-reason="
                isDealFormDirty
                  ? $t('CRM.DEALS.LIFECYCLE.SAVE_CHANGES_FIRST')
                  : ''
              "
              :is-loading="ui.isSaving"
              :outcome="selectedDealOutcome"
              @close-lost="performDealLifecycleAction('closeLost')"
              @close-won="performDealLifecycleAction('closeWon')"
              @reopen="performDealLifecycleAction('reopen')"
              @undo="performDealLifecycleAction('undo')"
            />

            <div class="min-h-0 flex-1 overflow-y-auto px-4 py-3">
              <div class="crm-deal-drawer-form">
                <CrmConflictNotice
                  v-if="dealConflict.active"
                  :is-reloading="dealConflict.isReloading"
                  :is-retrying="ui.isSaving"
                  :reload-failed="dealConflict.reloadFailed"
                  :retry-ready="dealConflict.hasAuthoritative"
                  @reload="reloadDealConflict"
                  @retry="saveDeal"
                />

                <Banner
                  v-if="dealFormErrors.length"
                  color="ruby"
                  role="alert"
                  data-test="crm-deal-validation-error"
                  :action-label="$t('CRM.GENERAL.CLOSE')"
                  @action="clearDealFormErrors"
                >
                  <div class="flex items-start gap-2">
                    <Icon
                      icon="i-lucide-circle-alert"
                      class="mt-0.5 size-4 shrink-0"
                    />
                    <div class="grid gap-1">
                      <strong class="text-n-ruby-12">{{
                        $t('CRM.DEALS.VALIDATION_ERROR_TITLE')
                      }}</strong>
                      <ul
                        v-if="dealFormErrors.length > 1"
                        class="mb-0 grid list-disc gap-1 pl-4"
                      >
                        <li v-for="message in dealFormErrors" :key="message">
                          {{ message }}
                        </li>
                      </ul>
                      <p v-else class="mb-0">
                        {{ dealFormErrors[0] }}
                      </p>
                    </div>
                  </div>
                </Banner>

                <div
                  v-if="pendingStageEntry"
                  class="grid gap-2 rounded-xl border border-n-amber-6 bg-n-amber-2 p-3 text-sm text-n-slate-12"
                >
                  <strong>{{ $t('CRM.DEALS.STAGE_ENTRY.TITLE') }}</strong>
                  <p
                    v-if="pendingStageEntry.missingFields.length"
                    class="mb-0 text-n-slate-11"
                  >
                    {{
                      $t('CRM.DEALS.STAGE_ENTRY.MISSING_FIELDS', {
                        fields: pendingStageEntryMissingFieldsLabel,
                      })
                    }}
                  </p>
                  <p
                    v-if="pendingStageEntry.ruleViolations.length"
                    class="mb-0 text-n-slate-11"
                  >
                    {{ $t('CRM.DEALS.STAGE_ENTRY.MOVEMENT_BLOCKED') }}
                  </p>
                  <template v-if="pendingStageEntry.canOverride">
                    <TextArea
                      :model-value="stageRuleOverrideReason"
                      :placeholder="$t('CRM.DEALS.STAGE_ENTRY.OVERRIDE_REASON')"
                      min-height="3rem"
                      @update:model-value="stageRuleOverrideReason = $event"
                    />
                    <Button
                      color="amber"
                      variant="faded"
                      :disabled="!stageRuleOverrideReason.trim()"
                      :is-loading="ui.isSaving"
                      :label="$t('CRM.DEALS.STAGE_ENTRY.OVERRIDE_ACTION')"
                      @click="overridePendingStageEntry"
                    />
                  </template>
                </div>
                <div
                  class="crm-deal-drawer-section crm-deal-drawer-section--top"
                >
                  <div class="crm-deal-drawer-status-grid">
                    <SchedulingSelectField
                      v-if="!pendingStageEntry"
                      id="crm-deal-drawer-pipeline"
                      class="crm-deal-drawer-control crm-deal-drawer-select-control"
                      :aria-label="$t('CRM.DEALS.FORM.PIPELINE')"
                      :disabled="!canManageDeals"
                      :model-value="form.pipelineId"
                      :options="pipelineOptions"
                      :placeholder="$t('CRM.DEALS.FORM.PIPELINE')"
                      dropdown-placement="auto"
                      @update:model-value="form.pipelineId = $event"
                    />
                    <SchedulingSelectField
                      v-if="!pendingStageEntry"
                      id="crm-deal-drawer-stage"
                      class="crm-deal-drawer-control crm-deal-drawer-select-control"
                      :aria-label="$t('CRM.DEALS.FORM.STAGE')"
                      :disabled="!canManageDeals"
                      :model-value="form.stageId"
                      :options="stageOptions"
                      :placeholder="$t('CRM.DEALS.FORM.STAGE')"
                      dropdown-placement="auto"
                      @update:model-value="form.stageId = $event"
                    />
                    <SchedulingSelectField
                      v-if="stageEntryRequires('owner_id')"
                      id="crm-deal-drawer-owner"
                      class="crm-deal-drawer-control crm-deal-drawer-select-control"
                      :aria-label="$t('CRM.DEALS.FORM.OWNER')"
                      :disabled="!canManageDeals"
                      :model-value="form.ownerId"
                      :options="ownerOptions"
                      :placeholder="$t('CRM.DEALS.FORM.OWNER')"
                      dropdown-placement="auto"
                      @update:model-value="form.ownerId = $event"
                    />
                  </div>

                  <div
                    v-if="shouldShowTeamField && stageEntryRequires('team_id')"
                    class="crm-deal-drawer-row"
                  >
                    <label
                      class="crm-deal-drawer-label"
                      for="crm-deal-drawer-team"
                    >
                      {{ $t('CRM.DEALS.FORM.TEAM') }}
                    </label>
                    <SchedulingSelectField
                      id="crm-deal-drawer-team"
                      class="crm-deal-drawer-control crm-deal-drawer-select-control"
                      :aria-label="$t('CRM.DEALS.FORM.TEAM')"
                      :disabled="!canManageDeals"
                      :model-value="form.teamId"
                      :options="teamOptions"
                      :placeholder="$t('CRM.DEALS.FORM.TEAM')"
                      dropdown-placement="auto"
                      @update:model-value="form.teamId = $event"
                    />
                  </div>

                  <div
                    v-if="
                      stageEntryRequires('expected_close_on') ||
                      stageEntryRequires('amount_minor') ||
                      stageEntryRequires('currency')
                    "
                    class="crm-deal-drawer-inline-row"
                  >
                    <div
                      v-if="stageEntryRequires('expected_close_on')"
                      class="crm-deal-drawer-inline-field"
                    >
                      <span class="crm-deal-drawer-label">
                        {{ $t('CRM.DEALS.FORM.EXPECTED_CLOSE_ON') }}
                      </span>
                      <SchedulingDateTimeField
                        class="crm-deal-drawer-control"
                        :aria-label="$t('CRM.DEALS.FORM.EXPECTED_CLOSE_ON')"
                        :model-value="form.expectedCloseOn"
                        :placeholder="$t('CRM.DEALS.FORM.EXPECTED_CLOSE_ON')"
                        type="date"
                        @update:model-value="form.expectedCloseOn = $event"
                      />
                    </div>

                    <div
                      v-if="
                        stageEntryRequires('amount_minor') ||
                        stageEntryRequires('currency')
                      "
                      class="crm-deal-drawer-inline-field"
                    >
                      <label
                        class="crm-deal-drawer-label"
                        for="crm-deal-drawer-amount"
                      >
                        {{ $t('CRM.DEALS.FORM.AMOUNT') }}
                      </label>
                      <div
                        class="crm-deal-drawer-control crm-deal-drawer-amount-control"
                      >
                        <SchedulingCurrencyAmountInput
                          id="crm-deal-drawer-amount"
                          v-model:amount="form.amount"
                          v-model:currency="form.currency"
                          :aria-label="$t('CRM.DEALS.FORM.AMOUNT')"
                          :currencies="dealCurrencyOptions"
                          :currency-aria-label="$t('CRM.DEALS.FORM.CURRENCY')"
                          size="sm"
                          step="1"
                        />
                      </div>
                    </div>
                  </div>
                </div>

                <div
                  v-if="
                    stageEntryRequires('primary_contact_id') ||
                    stageEntryRequires('company_id')
                  "
                  class="crm-deal-drawer-section"
                >
                  <div
                    v-if="stageEntryRequires('primary_contact_id')"
                    class="crm-deal-drawer-row crm-deal-drawer-row--start"
                  >
                    <label
                      class="crm-deal-drawer-label"
                      for="crm-deal-drawer-contacts"
                    >
                      {{ $t('CRM.DEALS.FORM.CONTACTS') }}
                    </label>
                    <TagMultiSelectComboBox
                      id="crm-deal-drawer-contacts"
                      class="crm-deal-drawer-control crm-deal-drawer-multi-control"
                      :aria-label="$t('CRM.DEALS.FORM.CONTACTS')"
                      :disabled="!canManageDeals"
                      :model-value="form.contactIds"
                      :options="contactOptions"
                      :placeholder="$t('CRM.DEALS.FORM.CONTACTS')"
                      use-api-results
                      dropdown-placement="auto"
                      :search-placeholder="
                        $t('CRM.DEALS.FORM.CONTACTS_SEARCH_PLACEHOLDER')
                      "
                      :empty-state="$t('CRM.DEALS.FORM.CONTACTS_EMPTY_STATE')"
                      :create-option-label="contactCreateOptionLabel"
                      @open="loadContacts('')"
                      @create="openCreateNewContactDialog"
                      @search="loadContacts"
                      @update:model-value="form.contactIds = $event"
                    />
                  </div>

                  <div
                    v-if="
                      shouldShowPrimaryContactSelect &&
                      stageEntryRequires('primary_contact_id')
                    "
                    class="crm-deal-drawer-row"
                  >
                    <label
                      class="crm-deal-drawer-label"
                      for="crm-deal-drawer-primary-contact"
                    >
                      {{ $t('CRM.DEALS.FORM.PRIMARY_CONTACT') }}
                    </label>
                    <SchedulingSelectField
                      id="crm-deal-drawer-primary-contact"
                      class="crm-deal-drawer-control crm-deal-drawer-select-control"
                      :aria-label="$t('CRM.DEALS.FORM.PRIMARY_CONTACT')"
                      :disabled="!canManageDeals"
                      :model-value="form.primaryContactId"
                      dropdown-placement="auto"
                      :options="primaryContactOptions"
                      :placeholder="$t('CRM.DEALS.FORM.PRIMARY_CONTACT')"
                      @open="loadContacts('')"
                      @search="loadContacts"
                      @update:model-value="form.primaryContactId = $event"
                    />
                  </div>

                  <div
                    v-if="companiesEnabled && stageEntryRequires('company_id')"
                    class="crm-deal-drawer-row"
                  >
                    <label
                      class="crm-deal-drawer-label"
                      for="crm-deal-drawer-company"
                    >
                      {{ $t('CRM.DEALS.FORM.COMPANY') }}
                    </label>
                    <SchedulingSelectField
                      id="crm-deal-drawer-company"
                      class="crm-deal-drawer-control crm-deal-drawer-select-control"
                      :aria-label="$t('CRM.DEALS.FORM.COMPANY')"
                      :disabled="!canManageDeals"
                      :model-value="form.companyId"
                      dropdown-placement="auto"
                      :options="companyOptions"
                      :placeholder="$t('CRM.DEALS.FORM.COMPANY')"
                      :create-option-label="companyCreateOptionLabel"
                      use-api-results
                      @open="loadCompanies('')"
                      @create="openCreateCompanyDialog"
                      @search="loadCompanies"
                      @update:model-value="form.companyId = $event"
                    />
                  </div>
                </div>

                <CrmCustomFieldsSection
                  v-if="
                    !pendingStageEntry ||
                    pendingStageEntryCustomDefinitions.length
                  "
                  :definitions="
                    pendingStageEntry
                      ? pendingStageEntryCustomDefinitions
                      : dealFieldDefinitions
                  "
                  :framed="false"
                  layout="rows"
                  :model-value="form.customAttributes"
                  @update:model-value="form.customAttributes = $event"
                />

                <div
                  v-if="stageEntryRequires('description')"
                  class="crm-deal-drawer-section"
                >
                  <div class="crm-deal-drawer-row crm-deal-drawer-row--start">
                    <label
                      class="crm-deal-drawer-label"
                      for="crm-deal-drawer-description"
                    >
                      {{ $t('CRM.DEALS.FORM.DESCRIPTION') }}
                    </label>
                    <TextArea
                      id="crm-deal-drawer-description"
                      class="crm-deal-drawer-control"
                      :aria-label="$t('CRM.DEALS.FORM.DESCRIPTION')"
                      :model-value="form.description"
                      auto-height
                      custom-text-area-wrapper-class="!rounded-md !border-n-weak !bg-n-alpha-black2 !px-2 !py-1 hover:!border-n-slate-6"
                      min-height="3rem"
                      max-height="none"
                      @update:model-value="form.description = $event"
                    />
                  </div>
                </div>

                <div
                  v-if="selectedDeal && !pendingStageEntry"
                  class="crm-deal-drawer-section"
                >
                  <CrmDealAppointmentsPanel
                    :deal="selectedDeal"
                    :can-manage="canManageDeals"
                    @deal-updated="handleDealWaitingUpdated"
                  />
                </div>

                <div
                  v-if="selectedDeal && !pendingStageEntry"
                  class="crm-deal-drawer-section"
                >
                  <div
                    class="grid grid-cols-2 rounded-xl bg-n-alpha-black2 p-1"
                    role="tablist"
                    :aria-label="$t('CRM.DEALS.TABS.LABEL')"
                  >
                    <button
                      type="button"
                      class="inline-flex h-8 items-center justify-center gap-2 rounded-lg px-3 text-sm font-medium transition-colors"
                      :class="
                        dealActivityTab === 'history'
                          ? 'bg-n-solid-1 text-n-slate-12 shadow-sm'
                          : 'text-n-slate-11 hover:text-n-slate-12'
                      "
                      role="tab"
                      :aria-selected="dealActivityTab === 'history'"
                      @click="dealActivityTab = 'history'"
                    >
                      <Icon icon="i-lucide-history" class="size-4" />
                      {{ $t('CRM.DEALS.TABS.HISTORY') }}
                    </button>
                    <button
                      type="button"
                      class="inline-flex h-8 items-center justify-center gap-2 rounded-lg px-3 text-sm font-medium transition-colors"
                      :class="
                        dealActivityTab === 'tasks'
                          ? 'bg-n-solid-1 text-n-slate-12 shadow-sm'
                          : 'text-n-slate-11 hover:text-n-slate-12'
                      "
                      role="tab"
                      :aria-selected="dealActivityTab === 'tasks'"
                      @click="dealActivityTab = 'tasks'"
                    >
                      <Icon icon="i-lucide-list-checks" class="size-4" />
                      {{ $t('CRM.DEALS.TABS.TASKS') }}
                    </button>
                  </div>

                  <div
                    v-show="dealActivityTab === 'history'"
                    class="crm-deal-drawer-activity-panel"
                    role="tabpanel"
                  >
                    <CrmTimelineFeed
                      :account-id="accountId"
                      :time-zone="workspaceTimezone"
                      :items="timelineItems"
                      :error="ui.timelineError"
                      :is-loading="ui.isTimelineLoading"
                      :is-saving-comment="ui.isSavingComment"
                      :can-manage-comments="canManageDeals"
                      :empty-message="$t('CRM.TIMELINE.EMPTY')"
                      :collapsible="false"
                      :show-header="false"
                      @create-comment="saveComment"
                      @delete-comment="deleteComment"
                      @retry="loadTimeline(selectedDeal.id)"
                    />
                  </div>

                  <div
                    v-if="shouldRenderDealTasksPanel"
                    v-show="dealActivityTab === 'tasks'"
                    class="crm-deal-drawer-activity-panel"
                    role="tabpanel"
                  >
                    <CrmDealTasksPanel
                      :assignees="ownerOptions"
                      :can-manage-deals="canManageDeals"
                      :can-manage-tasks="canManageTasks"
                      :deal="selectedDeal"
                      :statuses="taskStatuses"
                      :task-field-definitions="taskFieldDefinitions"
                      :task-types="taskTypes"
                      @deal-updated="handleDealWaitingUpdated"
                      @created="loadTimeline(selectedDeal.id)"
                      @updated="loadTimeline(selectedDeal.id)"
                    />
                  </div>
                </div>
              </div>
            </div>
          </aside>

          <CrmDealConversationPanel
            v-if="
              drawerOpen &&
              (isDealPage ||
                (showLinkedConversationPanel && !canOpenLinkedConversation))
            "
            data-testid="crm-deal-chat"
            :source-deal-id="selectedDeal.id"
            :communication-thread-id="effectiveLinkedCommunicationThreadId"
            :communication-thread-display-id="
              effectiveLinkedCommunicationThreadDisplayId
            "
            :conversation-id="linkedConversationId"
            :conversation-display-id="linkedConversationDisplayId"
            :contacts="dealConversationContacts"
            :context-load-error="dealConversationDraft.contextError"
            :selected-contact-id="dealConversationDraft.contactId"
            :can-manage="canManageDeals"
            visible
            :inline="isDealPage"
            :active="!isDealPage || dealPageTab === 'chat'"
            :show-open-full-screen="isDealPage && canOpenLinkedConversation"
            @add-contact="openCreateNewContactDialog"
            @close="closeDealEditor"
            @dialog-created="handleDealDialogCreated"
            @open-full-screen="openLinkedConversation"
            @retry-context="
              loadDealConversationContext(dealConversationDraft.contactId)
            "
            @select-contact="loadDealConversationContext"
          />
        </div>
      </div>
    </Transition>

    <CrmClosingReasonDialog ref="closingReasonDialogRef" />

    <CreateNewContactDialog
      ref="createNewContactDialogRef"
      @create="createContact"
    />
    <CreateCompanyDialog ref="createCompanyDialogRef" @create="createCompany" />

    <Transition
      enter-active-class="transition duration-150 ease-out"
      enter-from-class="translate-y-1 opacity-0"
      enter-to-class="translate-y-0 opacity-100"
      leave-active-class="transition duration-100 ease-in"
      leave-from-class="translate-y-0 opacity-100"
      leave-to-class="translate-y-1 opacity-0"
    >
      <div
        v-if="filterPopoverOpen"
        class="fixed z-40 grid grid-rows-[minmax(0,1fr)_auto] overflow-hidden rounded-xl border border-n-weak bg-n-solid-2 shadow-lg"
        :style="filterPopoverStyle"
      >
        <div
          class="grid min-h-0 gap-4 overflow-y-auto p-4 md:grid-cols-[11rem_minmax(0,1fr)]"
        >
          <aside
            class="grid content-start gap-1 border-n-weak md:border-r md:pr-4"
          >
            <p class="mb-2 text-xs font-medium uppercase text-n-slate-10">
              {{ $t('CRM.FILTERS.QUICK_TITLE') }}
            </p>
            <button
              type="button"
              class="rounded-lg px-3 py-2 text-left text-sm text-n-slate-12 hover:bg-n-alpha-2"
              @click="applyQuickDealFilter('all')"
            >
              {{ $t('CRM.FILTERS.QUICK_ALL') }}
            </button>
            <button
              type="button"
              class="rounded-lg px-3 py-2 text-left text-sm text-n-slate-12 hover:bg-n-alpha-2"
              @click="applyQuickDealFilter('mine')"
            >
              {{ $t('CRM.FILTERS.QUICK_MINE') }}
            </button>
            <button
              type="button"
              class="rounded-lg px-3 py-2 text-left text-sm text-n-slate-12 hover:bg-n-alpha-2"
              @click="applyQuickDealFilter('archived')"
            >
              {{ $t('CRM.FILTERS.QUICK_ARCHIVED') }}
            </button>
          </aside>

          <div
            class="grid min-w-0 content-start grid-cols-[repeat(auto-fit,minmax(min(16rem,100%),1fr))] gap-6"
          >
            <div class="grid min-w-0 content-start gap-3">
              <p class="mb-0 text-xs font-medium uppercase text-n-slate-10">
                {{ $t('CRM.FILTERS.MAIN_FIELDS') }}
              </p>

              <div class="w-full">
                <SchedulingEntityDateRangeFilter
                  v-model="filterDraft.dateRange"
                  compact
                  :label="$t('CRM.FILTERS.CREATED_AT_RANGE')"
                />
              </div>

              <div class="grid gap-3">
                <SchedulingSelectField
                  compact
                  :label="$t('CRM.FILTERS.NEXT_ACTION')"
                  :model-value="filterDraft.nextAction"
                  :options="nextActionFilterOptions"
                  :placeholder="$t('CRM.FILTERS.NEXT_ACTION')"
                  @update:model-value="filterDraft.nextAction = $event"
                />

                <SchedulingSelectField
                  compact
                  :label="$t('CRM.DEALS.FORM.OWNER')"
                  :model-value="filterDraft.ownerId"
                  :options="filterOwnerOptions"
                  :placeholder="$t('CRM.DEALS.FORM.OWNER')"
                  @update:model-value="filterDraft.ownerId = $event"
                />

                <SchedulingSelectField
                  compact
                  :label="$t('CRM.DEALS.FORM.STAGE')"
                  :model-value="filterDraft.stageId"
                  :options="filterStageOptions"
                  :placeholder="$t('CRM.DEALS.FORM.STAGE')"
                  @update:model-value="filterDraft.stageId = $event"
                />

                <SchedulingSelectField
                  compact
                  :label="$t('CRM.DEALS.FORM.PRIMARY_CONTACT')"
                  :model-value="filterDraft.contactId"
                  :options="contactOptions"
                  use-api-results
                  :placeholder="$t('CRM.DEALS.FORM.PRIMARY_CONTACT')"
                  :search-placeholder="
                    $t('CRM.DEALS.FORM.CONTACTS_SEARCH_PLACEHOLDER')
                  "
                  :empty-state="$t('CRM.DEALS.FORM.CONTACTS_EMPTY_STATE')"
                  @open="loadContacts('')"
                  @search="loadContacts"
                  @update:model-value="filterDraft.contactId = $event"
                />

                <SchedulingSelectField
                  v-if="companiesEnabled"
                  compact
                  :label="$t('CRM.DEALS.FORM.COMPANY')"
                  :model-value="filterDraft.companyId"
                  :options="companyOptions"
                  use-api-results
                  :placeholder="$t('CRM.DEALS.FORM.COMPANY')"
                  @open="loadCompanies('')"
                  @search="loadCompanies"
                  @update:model-value="filterDraft.companyId = $event"
                />
              </div>

              <div class="grid gap-3">
                <SchedulingSelectField
                  v-if="shouldShowTeamField"
                  compact
                  :label="$t('CRM.DEALS.FORM.TEAM')"
                  :model-value="filterDraft.teamId"
                  :options="teamOptions"
                  :placeholder="$t('CRM.DEALS.FORM.TEAM')"
                  @update:model-value="filterDraft.teamId = $event"
                />
              </div>

              <div class="grid gap-2">
                <label class="flex items-center gap-2">
                  <Checkbox
                    :model-value="filterDraft.archived"
                    @update:model-value="filterDraft.archived = $event"
                  />
                  <span class="text-sm text-n-slate-12">
                    {{ $t('CRM.FILTERS.INCLUDE_ARCHIVED') }}
                  </span>
                </label>
                <label class="flex items-center gap-2">
                  <Checkbox
                    :model-value="filterDraft.showInactive"
                    @update:model-value="filterDraft.showInactive = $event"
                  />
                  <span class="text-sm text-n-slate-12">
                    {{ $t('CRM.FILTERS.SHOW_INACTIVE') }}
                  </span>
                </label>
              </div>
            </div>

            <div
              class="grid min-w-0 content-start gap-3 border-l border-n-weak pl-6"
            >
              <p class="mb-0 text-xs font-medium uppercase text-n-slate-10">
                {{ $t('CRM.CUSTOM_FIELDS.TITLE') }}
              </p>

              <SchedulingMultiSelectFilter
                v-for="definition in discreteDealFieldDefinitions"
                :key="definition.key"
                :model-value="customFieldFilterDraft[definition.key] || []"
                :options="customFieldFilterOptions(definition)"
                :placeholder="definition.label"
                :show-trigger-icon="false"
                @update:model-value="
                  updateDealCustomFieldFilterDraft(definition.key, $event)
                "
              />

              <SchedulingCustomFieldAdvancedFilter
                v-for="definition in advancedDealFieldDefinitions"
                :key="definition.key"
                :definition="definition"
                :model-value="customFieldFilterDraft[definition.key] || null"
                :operator-options="
                  customFieldAdvancedOperatorOptions(definition)
                "
                :placeholder="definition.label"
                :summary-label="customFieldAdvancedFilterSummary(definition)"
                :apply-label="$t('SCHEDULING.GENERAL.APPLY')"
                :clear-label="$t('SCHEDULING.GENERAL.CLEAR')"
                :value-placeholder="$t('SCHEDULING.GENERAL.VALUE')"
                @update:model-value="
                  updateDealCustomFieldFilterDraft(definition.key, $event)
                "
              />
            </div>
          </div>
        </div>
        <div class="border-t border-n-weak bg-n-solid-2 p-4">
          <div class="flex w-full flex-wrap items-center justify-between gap-3">
            <Button
              type="button"
              color="slate"
              variant="ghost"
              :label="$t('CRM.FILTERS.RESET')"
              @click="resetFilters"
            />
            <div class="flex items-center gap-3">
              <Button
                type="button"
                color="slate"
                variant="faded"
                :label="$t('CRM.GENERAL.CANCEL')"
                @click="closeFilterPopover"
              />
              <Button
                type="button"
                :is-loading="ui.isLoading"
                :label="$t('CRM.FILTERS.APPLY')"
                @click="applyFilters"
              />
            </div>
          </div>
        </div>
      </div>
    </Transition>
  </section>
</template>

<style scoped>
.crm-deal-drawer-form {
  @apply grid gap-3;
}

.crm-deal-drawer-section {
  @apply grid gap-2 border-t border-n-weak pt-3;
}

.crm-deal-drawer-section--top {
  @apply border-t-0 pt-0;
}

.crm-deal-drawer-status-grid {
  @apply grid gap-2 md:grid-cols-3;
}

/* The drawer is already the frame: show the history and task panels as
   unframed full-bleed lists instead of a block inside the drawer. */
.crm-deal-drawer-activity-panel {
  @apply -mx-4;
}

.crm-deal-drawer-activity-panel > :deep(section) {
  @apply rounded-none bg-transparent outline-0;
}

.crm-deal-drawer-status-grid :deep(button) {
  @apply min-w-0;
}

.crm-deal-drawer-row,
.crm-deal-drawer-inline-row,
.crm-deal-drawer-inline-field {
  display: grid;
  gap: 0.375rem;
  min-width: 0;
}

.crm-deal-drawer-inline-row {
  align-items: end;
  column-gap: 1.5rem;
  grid-template-columns: minmax(0, 1fr) minmax(0, 1.15fr);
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
.crm-deal-drawer-form :deep(.crm-deal-drawer-multi-control button),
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
.crm-deal-drawer-form :deep(.crm-deal-drawer-multi-control button),
.crm-deal-drawer-form :deep(.crm-deal-drawer-select-control button) {
  @apply justify-start py-1 !important;
}

.crm-deal-drawer-form :deep(.crm-deal-drawer-control input:hover),
.crm-deal-drawer-form :deep(.crm-deal-drawer-control select:hover),
.crm-deal-drawer-form
  :deep(.crm-deal-drawer-control .reka-date-time-picker__trigger:hover),
.crm-deal-drawer-form :deep(.crm-deal-drawer-multi-control button:hover),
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
.crm-deal-drawer-form :deep(.crm-deal-drawer-multi-control button:focus),
.crm-deal-drawer-form
  :deep(.crm-deal-drawer-multi-control button[data-state='open']),
.crm-deal-drawer-form :deep(.crm-deal-drawer-select-control button:focus),
.crm-deal-drawer-form
  :deep(.crm-deal-drawer-select-control button[data-state='open']) {
  @apply border-n-weak bg-n-alpha-black2 outline-n-brand !important;
}

.crm-deal-drawer-form :deep(.crm-deal-drawer-control textarea) {
  @apply text-sm font-normal text-n-slate-12 !important;
}

.crm-deal-drawer-form :deep(.crm-deal-drawer-multi-control button) {
  height: auto !important;
  min-height: 2rem !important;
}

.crm-deal-drawer-form :deep(.crm-deal-drawer-multi-control button > div) {
  @apply max-w-[75%] rounded-md border border-n-blue-4/40 bg-n-blue-3/60 px-1.5 py-0.5 text-n-blue-11 !important;
}

.crm-deal-drawer-form :deep(.crm-deal-drawer-multi-control button > div span) {
  @apply text-n-blue-11 !important;
}

@media (min-width: 768px) {
  .crm-deal-drawer-row {
    align-items: center;
    grid-template-columns: minmax(6.5rem, 1fr) minmax(8rem, 14rem);
  }

  .crm-deal-drawer-row--wide-control {
    grid-template-columns: minmax(4.5rem, 1fr) minmax(10rem, 18rem);
  }

  .crm-deal-drawer-row--start {
    align-items: start;
  }

  .crm-deal-drawer-label {
    @apply text-left;
  }

  .crm-deal-drawer-row--start > .crm-deal-drawer-label {
    padding-top: 0.5rem;
  }
}

.crm-deal-list-table :deep(.grid.border-b) {
  @apply bg-n-surface-1/70;
  padding-top: 0.625rem;
  padding-bottom: 0.625rem;
}

.crm-deal-list-table :deep(.divide-y > .grid) {
  gap: 0.375rem;
  padding-top: 0.375rem;
  padding-bottom: 0.375rem;
}

.crm-deal-list-table :deep(.divide-y > :not([hidden]) ~ :not([hidden])) {
  border-top-width: 0;
}
</style>

<script setup>
// [TODO] This componet is too big and bulky to be in the same file, we can consider splitting this into multiple
// composables and components, useVirtualChatList, useChatlistFilters
import {
  ref,
  shallowRef,
  unref,
  provide,
  computed,
  watch,
  nextTick,
  onMounted,
  onBeforeUnmount,
  defineEmits,
  defineAsyncComponent,
} from 'vue';
import { useStore } from 'vuex';
import { useOnline } from '@vueuse/core';
import { useRoute, useRouter } from 'vue-router';
import {
  useMapGetter,
  useFunctionGetter,
} from 'dashboard/composables/store.js';

import { Virtualizer } from 'virtua/vue';
import ConversationListLoadError from './ConversationListLoadError.vue';
import ChatListHeader from './ChatListHeader.vue';

import ChatListCount from './ChatListCount.vue';
import Dialog from 'dashboard/components-next/dialog/Dialog.vue';
import ConversationItem from './ConversationItem.vue';
import TeleportWithDirection from 'dashboard/components-next/TeleportWithDirection.vue';
import Spinner from 'dashboard/components-next/spinner/Spinner.vue';
import IntersectionObserver from 'dashboard/components/IntersectionObserver.vue';
import ConversationResolveAttributesModal from 'dashboard/components-next/ConversationWorkflow/ConversationResolveAttributesModal.vue';
import ConversationStatusReasonDialog from 'dashboard/components-next/ConversationWorkflow/ConversationStatusReasonDialog.vue';

import { useUISettings } from 'dashboard/composables/useUISettings';
import { useAlert } from 'dashboard/composables';
import { useChatListKeyboardEvents } from 'dashboard/composables/chatlist/useChatListKeyboardEvents';
import { useBulkActions } from 'dashboard/composables/chatlist/useBulkActions';
import { useConversationListSearch } from 'dashboard/composables/chatlist/useConversationListSearch';
import { useFilter } from 'shared/composables/useFilter';
import { useTrack } from 'dashboard/composables';
import { useI18n } from 'vue-i18n';
import {
  useCamelCase,
  useSnakeCase,
} from 'dashboard/composables/useTransformKeys';
import { useEmitter } from 'dashboard/composables/emitter';
import { useConversationRequiredAttributes } from 'dashboard/composables/useConversationRequiredAttributes';
import {
  deletionOutcome,
  latestDeletionOutcome,
  validDeletionId,
} from 'dashboard/store/modules/conversations/helpers/deletionState';

import { emitter } from 'shared/helpers/mitt';
import { BUS_EVENTS } from 'shared/constants/busEvents';
import CallsJournalAPI from 'dashboard/api/callsJournal';
import CallJournalItem from './widgets/conversation/CallJournalItem.vue';

import wootConstants from 'dashboard/constants/globals';
import { FEATURE_FLAGS } from 'dashboard/featureFlags';
import advancedFilterOptions from './widgets/conversation/advancedFilterItems';
import filterQueryGenerator, {
  normalizeFilterQueryOperator,
} from '../helper/filterQueryGenerator.js';
import languages from 'dashboard/components/widgets/conversation/advancedFilterItems/languages';
import countries from 'shared/constants/countries';
import { generateValuesForEditCustomViews } from 'dashboard/helper/customViewsHelper';
import { conversationListPageURL, frontendURL } from '../helper/URLHelper';
import {
  extractSingleStatusFilter,
  mergeRouteStatusFilter,
  removeRouteStatusFilter,
} from '../helper/conversationStatusFilter';
import {
  CONVERSATION_LIST_CONTEXT_SETTINGS_KEY,
  conversationListContextKey,
  conversationListContextState,
  updatedConversationListContextSettings,
} from '../helper/conversationListContext';
import {
  isOnMentionsView,
  isOnUnattendedView,
} from '../store/modules/conversations/helpers/actionHelpers';
import {
  filterByAwaitingReply,
  filterByCallsOnly,
  filterByUnread,
} from '../store/modules/conversations/helpers';
import { matchesFilters } from '../store/modules/conversations/helpers/filterHelpers';
import { CONVERSATION_EVENTS } from '../helper/AnalyticsHelper/events';
import { conversationMatchesLocalSearch } from './widgets/conversation/helpers/conversationSearch';
import { filterConversationsByCommunicationThreadMode } from 'dashboard/helper/communicationThreadHelper';
import { labelDisplayTitle } from 'dashboard/helper/labels';
import { useCrmReferencesStore } from 'dashboard/stores/crm/references';
import { resolveDefaultPipelineWithStages } from 'dashboard/components-next/sidebar/crmDefaultPipelineSidebar';
import {
  isValidConversationPipelineSelection,
  resolveVisibleConversationPipelines,
} from 'dashboard/components-next/sidebar/conversationPipelineVisibility';
import { isConversationAssigneeSelectionLocked } from 'dashboard/components-next/sidebar/sidebarVisibility';
import {
  hasExclusiveConversationScope,
  resolveConversationAssigneeType,
} from 'dashboard/components-next/sidebar/sidebarActiveSelection';
import {
  APPOINTMENT_STATUS_ANY,
  APPOINTMENT_STATUS_VALUES,
} from 'dashboard/routes/dashboard/scheduling/constants';

const props = defineProps({
  conversationInbox: { type: [String, Number], default: 0 },
  teamId: { type: [String, Number], default: 0 },
  label: { type: String, default: '' },
  conversationType: { type: String, default: '' },
  foldersId: { type: [String, Number], default: 0 },
  communicationThreadMode: { type: Boolean, default: false },
  showConversationList: { default: true, type: Boolean },
  isOnExpandedLayout: { default: false, type: Boolean },
  isLeavingRoute: { default: false, type: Boolean },
});

const emit = defineEmits(['conversationLoad']);
let isChatListUnmounted = false;
onBeforeUnmount(() => {
  isChatListUnmounted = true;
});

const ConversationFilter = defineAsyncComponent(
  () => import('next/filter/ConversationFilter.vue')
);
const SaveCustomView = defineAsyncComponent(
  () => import('next/filter/SaveCustomView.vue')
);
const DeleteCustomViews = defineAsyncComponent(
  () => import('dashboard/routes/dashboard/customviews/DeleteCustomViews.vue')
);
const ConversationBulkActions = defineAsyncComponent(
  () => import('./widgets/conversation/conversationBulkActions/Index.vue')
);
const loadCommunicationThreadDeleteDialog = () =>
  import('./widgets/conversation/CommunicationThreadDeleteDialog.vue');
const CommunicationThreadDeleteDialog = defineAsyncComponent(
  loadCommunicationThreadDeleteDialog
);

const { uiSettings, updateUISettings } = useUISettings();
const { t } = useI18n();
const router = useRouter();
const route = useRoute();

const canReplaceCurrentConversationRoute = () =>
  !props.isLeavingRoute && !isChatListUnmounted && Boolean(route.name);
const store = useStore();
const crmReferencesStore = useCrmReferencesStore();

const resolveAttributesModalRef = ref(null);
const statusReasonDialogRef = ref(null);
const conversationListRef = ref(null);
const virtualListRef = ref(null);

provide('contextMenuElementTarget', virtualListRef);

const activeAssigneeTab = ref(wootConstants.ASSIGNEE_TYPE.ALL);
const activeStatus = ref(wootConstants.STATUS_TYPE.OPEN);
const activeSortBy = ref(wootConstants.SORT_BY_TYPE.LAST_ACTIVITY_AT_DESC);
// Statuses that a single advanced-filter status condition can express.
const filterableStatuses = [
  wootConstants.STATUS_TYPE.PENDING,
  wootConstants.STATUS_TYPE.OPEN,
  wootConstants.STATUS_TYPE.SNOOZED,
  wootConstants.STATUS_TYPE.RESOLVED,
];
// Statuses accepted in the page status query; "all" drops the condition.
const sidebarStatuses = [wootConstants.STATUS_TYPE.ALL, ...filterableStatuses];
const showAdvancedFilters = ref(false);
const pendingStatusRouteSyncs = new Map();
let statusRouteSyncGeneration = 0;
let filterApplicationGeneration = 0;
let latestStatusRouteIntent = wootConstants.STATUS_TYPE.OPEN;
// chatsOnView is to store the chats that are currently visible on the screen,
// which mirrors the conversationList.
const chatsOnView = ref([]);
const foldersQuery = ref({});
const showAddFoldersModal = ref(false);
const showDeleteFoldersModal = ref(false);
const isContextMenuOpen = ref(false);
const appliedFilter = ref([]);
const localSearchQuery = ref('');
const crmReferenceLoadFailed = ref(false);

const filterAttributeName = attributeI18nKey => {
  switch (attributeI18nKey) {
    case 'ASSIGNEE_NAME':
      return t('FILTER.ATTRIBUTES.ASSIGNEE_NAME');
    case 'BROWSER_LANGUAGE':
      return t('FILTER.ATTRIBUTES.BROWSER_LANGUAGE');
    case 'CAMPAIGN_NAME':
      return t('FILTER.ATTRIBUTES.CAMPAIGN_NAME');
    case 'CONVERSATION_IDENTIFIER':
      return t('FILTER.ATTRIBUTES.CONVERSATION_IDENTIFIER');
    case 'CREATED_AT':
      return t('FILTER.ATTRIBUTES.CREATED_AT');
    case 'CRM_STAGE':
      return t('FILTER.ATTRIBUTES.CRM_STAGE');
    case 'INBOX_NAME':
      return t('FILTER.ATTRIBUTES.INBOX_NAME');
    case 'LABELS':
      return t('FILTER.ATTRIBUTES.LABELS');
    case 'LAST_ACTIVITY':
      return t('FILTER.ATTRIBUTES.LAST_ACTIVITY');
    case 'PRIORITY':
      return t('FILTER.ATTRIBUTES.PRIORITY');
    case 'REFERER_LINK':
      return t('FILTER.ATTRIBUTES.REFERER_LINK');
    case 'STATUS':
      return t('FILTER.ATTRIBUTES.STATUS');
    case 'TEAM_NAME':
      return t('FILTER.ATTRIBUTES.TEAM_NAME');
    default:
      return attributeI18nKey;
  }
};

const advancedFilterTypes = ref(
  advancedFilterOptions.map(filter => ({
    ...filter,
    attributeName: filterAttributeName(filter.attributeI18nKey),
  }))
);

const currentUser = useMapGetter('getCurrentUser');
const chatLists = useMapGetter('getFilteredConversations');
const mineChatsList = useMapGetter('getMineChats');
const allChatList = useMapGetter('getAllStatusChats');
const unAssignedChatsList = useMapGetter('getUnAssignedChats');
const chatListLoading = useMapGetter('getChatListLoadingStatus');
const chatListLoadingError = useMapGetter('getChatListLoadingError');
const activeInbox = useMapGetter('getSelectedInbox');
const conversationStats = useMapGetter('conversationStats/getStats');
const appliedFilters = useMapGetter('getAppliedConversationFiltersV2');
const folders = useMapGetter('customViews/getConversationCustomViews');
const agentList = useMapGetter('agents/getAgents');
const teamsList = useMapGetter('teams/getTeams');
const inboxesList = useMapGetter('inboxes/getInboxes');
const campaigns = useMapGetter('campaigns/getAllCampaigns');
const labels = useMapGetter('labels/getLabels');
const currentAccountId = useMapGetter('getCurrentAccountId');
const activeChat = useMapGetter('getSelectedChat');
const getAccount = useMapGetter('accounts/getAccount');
const isFeatureEnabledonAccount = useMapGetter(
  'accounts/isFeatureEnabledonAccount'
);
const getContact = useMapGetter('contacts/getContact');
// We can't useFunctionGetter here since it needs to be called on setup?
const getTeamFn = useMapGetter('teams/getTeam');
const getConversationById = useMapGetter('getConversationById');

useChatListKeyboardEvents(conversationListRef);
const {
  selectedConversations,
  selectedCount,
  selectedInboxes,
  allMatchingSelection,
  isSelectingAll,
  selectionVersion,
  selectConversation,
  deSelectConversation,
  selectAllConversations,
  selectAllMatching,
  setSelectionContext,
  resetBulkActions,
  isConversationSelected,
  onAssignAgent,
  onAssignLabels,
  onRemoveLabels,
  onAssignTeamsForBulk,
  onUpdateConversations,
  onMarkConversationsRead,
} = useBulkActions();

const {
  initializeStatusAndAssigneeFilterToModal,
  initializeInboxTeamAndLabelFilterToModal,
} = useFilter({
  filteri18nKey: 'FILTER',
  attributeModel: 'conversation_attribute',
});

const { checkMissingAttributes } = useConversationRequiredAttributes();

// computed

const hasAppliedFilters = computed(() => {
  return appliedFilters.value.length !== 0;
});

const activeFolder = computed(() => {
  if (props.foldersId) {
    const activeView = folders.value.filter(
      view => view.id === Number(props.foldersId)
    );
    const [firstValue] = activeView;
    return firstValue;
  }
  return undefined;
});

const activeFolderName = computed(() => {
  return activeFolder.value?.name;
});

const hasLocalSearch = computed(() => {
  return Boolean(localSearchQuery.value.trim());
});

// From three characters the search also runs on the server over all statuses and assignees, whatever the list is
// filtered by; what is already loaded is still matched locally (it also knows social handles, screen names and
// transcribed text), and shorter queries only use the loaded list.
const {
  isActive: isServerSearch,
  results: serverSearchResults,
  total: serverSearchTotal,
  hasCount: hasServerSearchCount,
  isCapped: isServerSearchCapped,
  isPartial: isServerSearchPartial,
  hasMore: serverSearchHasMore,
  isLoading: isServerSearchLoading,
  hasError: hasServerSearchError,
  loadMore: loadMoreServerSearch,
  retry: retryServerSearch,
} = useConversationListSearch({
  query: computed(() =>
    route.query?.calls_only === 'true' ||
    route.query?.waiting_for_callback === 'true'
      ? ''
      : localSearchQuery.value
  ),
  communicationThreadMode: computed(() => props.communicationThreadMode),
});

const hasActiveFolders = computed(() => {
  return Boolean(activeFolder.value && props.foldersId !== 0);
});

const hasAppliedFiltersOrActiveFolders = computed(() => {
  return hasAppliedFilters.value || hasActiveFolders.value;
});

const currentListContextKey = computed(() =>
  conversationListContextKey(route.query, { folderId: props.foldersId })
);

const showAiStatus = computed(() =>
  Boolean(
    isFeatureEnabledonAccount.value?.(
      currentAccountId.value,
      FEATURE_FLAGS.CAPTAIN
    )
  )
);

// Every list that applies the page status shows the status selector, so a
// status carried over from another list (including "all") is always visible
// and can be changed there. Saved folders run their own saved query and do
// not apply the page status.

// Route status wins; without one the list reopens the last remembered status
// ("all" is never remembered, see conversationListContext).
// Pending stays reachable without Captain: a Dialogflow bot also hands over
// through it, only the dropdown hides the option (see
// ConversationStatusFilter).
const routeConversationStatus = computed(() => {
  const { status } = route.query;
  return sidebarStatuses.includes(status)
    ? status
    : conversationListContextState(
        uiSettings.value,
        currentListContextKey.value
      ).status;
});

const currentAccountSettings = computed(
  () => getAccount.value?.(currentAccountId.value)?.settings || {}
);

// The company navigation can hide Mine/Unassigned; the list then stays on All.
const isAssigneeSelectionLocked = computed(() =>
  isConversationAssigneeSelectionLocked(currentAccountSettings.value)
);

// Folders, teams, tags, pipeline stages and appointment statuses are
// exclusive scopes that always list conversations of every assignee.
const hasExclusivePrimaryScope = computed(() =>
  hasExclusiveConversationScope({
    label: props.label,
    teamId: props.teamId,
    foldersId: props.foldersId,
    query: route.query,
  })
);

function routeStatusFilters(filters, status) {
  if (status === wootConstants.STATUS_TYPE.ALL) {
    return removeRouteStatusFilter(filters, filterableStatuses);
  }

  return mergeRouteStatusFilter(filters, status, filterableStatuses);
}

const routeConversationAssigneeType = computed(() => {
  const assigneeType = route.query.assignee_type || route.query.assigneeType;
  return resolveConversationAssigneeType({
    requestedType: assigneeType,
    allowedTypes: Object.values(wootConstants.ASSIGNEE_TYPE),
    allType: wootConstants.ASSIGNEE_TYPE.ALL,
    isLocked: isAssigneeSelectionLocked.value,
    hasExclusiveScope: hasExclusivePrimaryScope.value,
  });
});

const truthyQueryValue = value =>
  value === true || value === 'true' || value === '1' || value === 1;

const activeUnreadOnly = computed(() =>
  truthyQueryValue(route.query.unread || route.query.unreadOnly)
);

const activeWaitingForCallbackOnly = computed(() =>
  truthyQueryValue(
    route.query.waiting_for_callback || route.query.waitingForCallback
  )
);

const activeCallsOnly = computed(() =>
  truthyQueryValue(route.query.calls_only || route.query.callsOnly)
);

const activeAwaitingReplyOnly = computed(() =>
  truthyQueryValue(route.query.awaiting_reply || route.query.awaitingReply)
);

function conversationNavigationQuery(overrides = {}) {
  const baseQuery = { ...route.query };
  const camelAssigneeType = baseQuery.assigneeType;
  const camelCrmPipelineId = baseQuery.crmPipelineId;
  const camelCrmStageId = baseQuery.crmStageId;
  const camelAppointmentStatus = baseQuery.appointmentStatus;
  const camelLabelsScope = baseQuery.labelsScope;
  const camelTeamScope = baseQuery.teamScope;
  const camelUnreadOnly = baseQuery.unreadOnly;
  const camelWaitingForCallback = baseQuery.waitingForCallback;
  const camelCallsOnly = baseQuery.callsOnly;
  const camelAwaitingReply = baseQuery.awaitingReply;
  delete baseQuery.messageId;
  delete baseQuery.assigneeType;
  delete baseQuery.crmPipelineId;
  delete baseQuery.crmStageId;
  delete baseQuery.appointmentStatus;
  delete baseQuery.labelsScope;
  delete baseQuery.teamScope;
  delete baseQuery.unreadOnly;
  delete baseQuery.waitingForCallback;
  delete baseQuery.callsOnly;
  delete baseQuery.awaitingReply;

  const {
    assigneeType: overrideCamelAssigneeType,
    crmPipelineId: overrideCamelCrmPipelineId,
    crmStageId: overrideCamelCrmStageId,
    appointmentStatus: overrideCamelAppointmentStatus,
    labelsScope: overrideCamelLabelsScope,
    teamScope: overrideCamelTeamScope,
    unread: overrideUnread,
    unreadOnly: overrideUnreadOnly,
    waiting_for_callback: overrideWaitingForCallback,
    waitingForCallback: overrideCamelWaitingForCallback,
    calls_only: overrideCallsOnly,
    callsOnly: overrideCamelCallsOnly,
    awaiting_reply: overrideAwaitingReply,
    awaitingReply: overrideCamelAwaitingReply,
    ...safeOverrides
  } = overrides;
  const hasCrmPipelineOverride =
    Object.prototype.hasOwnProperty.call(safeOverrides, 'crm_pipeline_id') ||
    overrideCamelCrmPipelineId !== undefined;
  const hasCrmStageOverride =
    Object.prototype.hasOwnProperty.call(safeOverrides, 'crm_stage_id') ||
    overrideCamelCrmStageId !== undefined;
  const hasAppointmentStatusOverride =
    Object.prototype.hasOwnProperty.call(safeOverrides, 'appointment_status') ||
    overrideCamelAppointmentStatus !== undefined;
  const hasLabelsScopeOverride =
    Object.prototype.hasOwnProperty.call(safeOverrides, 'labels_scope') ||
    overrideCamelLabelsScope !== undefined;
  const hasTeamScopeOverride =
    Object.prototype.hasOwnProperty.call(safeOverrides, 'team_scope') ||
    overrideCamelTeamScope !== undefined;
  const hasUnreadOverride =
    Object.prototype.hasOwnProperty.call(overrides, 'unread') ||
    Object.prototype.hasOwnProperty.call(overrides, 'unreadOnly');
  const hasWaitingForCallbackOverride =
    Object.prototype.hasOwnProperty.call(overrides, 'waiting_for_callback') ||
    Object.prototype.hasOwnProperty.call(overrides, 'waitingForCallback');
  const hasCallsOnlyOverride =
    Object.prototype.hasOwnProperty.call(overrides, 'calls_only') ||
    Object.prototype.hasOwnProperty.call(overrides, 'callsOnly');
  const hasAwaitingReplyOverride =
    Object.prototype.hasOwnProperty.call(overrides, 'awaiting_reply') ||
    Object.prototype.hasOwnProperty.call(overrides, 'awaitingReply');
  const nextAssigneeType =
    safeOverrides.assignee_type ||
    overrideCamelAssigneeType ||
    baseQuery.assignee_type ||
    camelAssigneeType ||
    activeAssigneeTab.value;
  const nextCrmPipelineId = hasCrmPipelineOverride
    ? safeOverrides.crm_pipeline_id || overrideCamelCrmPipelineId
    : baseQuery.crm_pipeline_id || camelCrmPipelineId;
  const nextCrmStageId = hasCrmStageOverride
    ? safeOverrides.crm_stage_id || overrideCamelCrmStageId
    : baseQuery.crm_stage_id || camelCrmStageId;
  const nextAppointmentStatus = hasAppointmentStatusOverride
    ? safeOverrides.appointment_status || overrideCamelAppointmentStatus
    : baseQuery.appointment_status || camelAppointmentStatus;
  const nextLabelsScope = hasLabelsScopeOverride
    ? safeOverrides.labels_scope || overrideCamelLabelsScope
    : baseQuery.labels_scope || camelLabelsScope;
  const nextTeamScope = hasTeamScopeOverride
    ? safeOverrides.team_scope || overrideCamelTeamScope
    : baseQuery.team_scope || camelTeamScope;
  const nextUnread = hasUnreadOverride
    ? (overrideUnread ?? overrideUnreadOnly)
    : baseQuery.unread || camelUnreadOnly;
  const nextWaitingForCallback = hasWaitingForCallbackOverride
    ? (overrideWaitingForCallback ?? overrideCamelWaitingForCallback)
    : baseQuery.waiting_for_callback || camelWaitingForCallback;
  const nextCallsOnly = hasCallsOnlyOverride
    ? (overrideCallsOnly ?? overrideCamelCallsOnly)
    : baseQuery.calls_only || camelCallsOnly;
  const nextAwaitingReply = hasAwaitingReplyOverride
    ? (overrideAwaitingReply ?? overrideCamelAwaitingReply)
    : baseQuery.awaiting_reply || camelAwaitingReply;
  const nextQuery = {
    ...baseQuery,
    ...safeOverrides,
    status: safeOverrides.status || activeStatus.value,
  };

  delete nextQuery.assigneeType;
  if (Object.values(wootConstants.ASSIGNEE_TYPE).includes(nextAssigneeType)) {
    nextQuery.assignee_type = nextAssigneeType;
  } else {
    delete nextQuery.assignee_type;
  }

  if (nextCrmPipelineId) {
    nextQuery.crm_pipeline_id = nextCrmPipelineId;
  } else {
    delete nextQuery.crm_pipeline_id;
  }

  if (nextCrmStageId) {
    nextQuery.crm_stage_id = nextCrmStageId;
  } else {
    delete nextQuery.crm_stage_id;
  }

  if (nextAppointmentStatus) {
    nextQuery.appointment_status = nextAppointmentStatus;
  } else {
    delete nextQuery.appointment_status;
  }

  if (nextLabelsScope) {
    nextQuery.labels_scope = nextLabelsScope;
  } else {
    delete nextQuery.labels_scope;
  }

  if (nextTeamScope) {
    nextQuery.team_scope = nextTeamScope;
  } else {
    delete nextQuery.team_scope;
  }

  if (truthyQueryValue(nextUnread)) {
    nextQuery.unread = 'true';
  } else {
    delete nextQuery.unread;
  }

  if (truthyQueryValue(nextWaitingForCallback)) {
    nextQuery.waiting_for_callback = 'true';
  } else {
    delete nextQuery.waiting_for_callback;
  }

  if (truthyQueryValue(nextCallsOnly)) {
    nextQuery.calls_only = 'true';
  } else {
    delete nextQuery.calls_only;
  }

  if (truthyQueryValue(nextAwaitingReply)) {
    nextQuery.awaiting_reply = 'true';
  } else {
    delete nextQuery.awaiting_reply;
  }

  return nextQuery;
}

const normalizeListRouteName = routeName => {
  const detailToListMap = {
    communication_thread_conversation: 'communication_threads_dashboard',
    communication_thread_contact: 'communication_threads_dashboard',
    inbox_conversation: 'home',
    conversation_through_inbox: 'inbox_dashboard',
    conversations_through_label: 'label_conversations',
    conversations_through_team: 'team_conversations',
    conversations_through_folders: 'folder_conversations',
    conversation_through_mentions: 'conversation_mentions',
    conversation_through_unattended: 'conversation_unattended',
  };
  return detailToListMap[routeName] || routeName;
};

const routeTargetKey = ({
  name = route.name,
  params = route.params,
  query = route.query,
} = {}) => {
  const {
    conversation_id: _conversationId,
    conversationId: _camelConversationId,
    communication_thread_id: _threadId,
    ...listParams
  } = params || {};
  const { messageId: _messageId, ...listQuery } = query || {};
  return JSON.stringify({
    name: normalizeListRouteName(name),
    params: listParams,
    query: listQuery,
  });
};

let expectedRouteTargetKey = routeTargetKey();

const currentUserDetails = computed(() => {
  const { id, name } = currentUser.value;
  return { id, name };
});

const filteredTabTotalCount = tabKey => {
  const countByTab = {
    [wootConstants.ASSIGNEE_TYPE.ME]: 'mineCount',
    [wootConstants.ASSIGNEE_TYPE.UNASSIGNED]: 'unAssignedCount',
    [wootConstants.ASSIGNEE_TYPE.ALL]: 'allCount',
  };
  const countKey = countByTab[tabKey];
  return Number(conversationStats.value[countKey] || 0);
};

const showAssigneeInConversationCard = computed(() => {
  return (
    hasAppliedFiltersOrActiveFolders.value ||
    activeAssigneeTab.value === wootConstants.ASSIGNEE_TYPE.ALL
  );
});

const currentPageFilterKey = computed(() => {
  return hasAppliedFiltersOrActiveFolders.value
    ? 'appliedFilters'
    : activeAssigneeTab.value;
});

const inbox = useFunctionGetter('inboxes/getInbox', activeInbox);
const emailSyncInboxId = computed(() => {
  const currentInbox = inbox.value;
  if (!currentInbox?.id) return null;
  if (currentInbox.channel_type !== 'Channel::Email') return null;
  if (!currentInbox.imap_sync_enabled && !currentInbox.imap_enabled) {
    return null;
  }
  return currentInbox.id;
});
const currentPage = useFunctionGetter(
  'conversationPage/getCurrentPageFilter',
  activeAssigneeTab
);
const currentFiltersPage = useFunctionGetter(
  'conversationPage/getCurrentPageFilter',
  currentPageFilterKey
);
const hasCurrentPageEndReached = useFunctionGetter(
  'conversationPage/getHasEndReached',
  currentPageFilterKey
);

const conversationCustomAttributes = useFunctionGetter(
  'attributes/getAttributesByModel',
  'conversation_attribute'
);

const activeCrmPipelineId = computed(
  () => route.query.crm_pipeline_id || route.query.crmPipelineId || ''
);

const activeCrmStageId = computed(
  () => route.query.crm_stage_id || route.query.crmStageId || ''
);

const activeAppointmentStatusFilter = computed(() => {
  const status =
    route.query.appointment_status || route.query.appointmentStatus || '';

  if (status === APPOINTMENT_STATUS_ANY) {
    return APPOINTMENT_STATUS_ANY;
  }

  return APPOINTMENT_STATUS_VALUES.includes(status) ? status : '';
});

const activeAppointmentStatus = computed(() => {
  const status = activeAppointmentStatusFilter.value;
  return APPOINTMENT_STATUS_VALUES.includes(status) ? status : '';
});

const isFilteringAnyAppointmentStatus = computed(
  () => activeAppointmentStatusFilter.value === APPOINTMENT_STATUS_ANY
);

const appointmentStatusLabels = computed(() => ({
  cancelled: t('SCHEDULING.APPOINTMENT_STATUS.cancelled'),
  completed: t('SCHEDULING.APPOINTMENT_STATUS.completed'),
  confirmed: t('SCHEDULING.APPOINTMENT_STATUS.confirmed'),
  no_show: t('SCHEDULING.APPOINTMENT_STATUS.no_show'),
  scheduled: t('SCHEDULING.APPOINTMENT_STATUS.scheduled'),
}));

const activeAppointmentStatusLabel = computed(() => {
  if (isFilteringAnyAppointmentStatus.value) {
    return t('SCHEDULING.DIALOGS.SIDEBAR_TITLE');
  }

  return appointmentStatusLabels.value[activeAppointmentStatus.value] || '';
});

const activeLabelsScope = computed(
  () => route.query.labels_scope || route.query.labelsScope || ''
);

const activeTeamScope = computed(
  () => route.query.team_scope || route.query.teamScope || ''
);

const activeCrmPipeline = computed(() =>
  crmReferencesStore.pipelines.find(
    pipeline => String(pipeline.id) === String(activeCrmPipelineId.value)
  )
);

const activeCrmStage = computed(() =>
  (activeCrmPipeline.value?.stages || []).find(
    stage => String(stage.id) === String(activeCrmStageId.value)
  )
);

const defaultCrmPipelineStages = computed(() => {
  const { stages } = resolveDefaultPipelineWithStages(
    crmReferencesStore.pipelines
  );

  return stages.map(stage => ({
    id: stage.id,
    name: stage.name,
  }));
});

const awaitingReplyCount = computed(() =>
  Number(conversationStats.value?.awaitingReplyCount || 0)
);

const activeAssigneeTabCount = computed(() => {
  if (activeAwaitingReplyOnly.value) {
    return awaitingReplyCount.value;
  }
  return filteredTabTotalCount(activeAssigneeTab.value);
});

const conversationListPagination = computed(() => {
  const conversationsPerPage = 25;
  const hasChatsOnView =
    chatsOnView.value &&
    Array.isArray(chatsOnView.value) &&
    !chatsOnView.value.length;
  const isNoFiltersOrFoldersAndChatListNotEmpty =
    !hasAppliedFiltersOrActiveFolders.value && hasChatsOnView;
  const isUnderPerPage =
    chatsOnView.value.length < conversationsPerPage &&
    activeAssigneeTabCount.value < conversationsPerPage &&
    activeAssigneeTabCount.value > chatsOnView.value.length;

  if (isNoFiltersOrFoldersAndChatListNotEmpty && isUnderPerPage) {
    return 1;
  }

  return currentPage.value + 1;
});

const conversationFilters = computed(() => {
  return {
    inboxId: props.conversationInbox ? props.conversationInbox : undefined,
    assigneeType: activeAssigneeTab.value,
    status: activeStatus.value,
    sortBy: activeSortBy.value,
    page: conversationListPagination.value,
    labels: props.label ? [props.label] : undefined,
    teamId: props.teamId || undefined,
    conversationType: props.conversationType || undefined,
    communicationThreadMode: props.communicationThreadMode,
    crmPipelineId: activeCrmPipelineId.value || undefined,
    crmStageId: activeCrmStageId.value || undefined,
    appointmentStatus: activeAppointmentStatusFilter.value || undefined,
    labelsScope: props.label ? undefined : activeLabelsScope.value || undefined,
    teamScope: props.teamId ? undefined : activeTeamScope.value || undefined,
    unread: activeUnreadOnly.value || undefined,
    waitingForCallback: activeWaitingForCallbackOnly.value || undefined,
    callsOnly: activeCallsOnly.value || undefined,
    awaitingReply: activeAwaitingReplyOnly.value || undefined,
  };
});

const isConversationListFiltered = computed(() =>
  Boolean(
    hasLocalSearch.value ||
      isServerSearch.value ||
      hasAppliedFilters.value ||
      hasActiveFolders.value ||
      activeUnreadOnly.value ||
      activeWaitingForCallbackOnly.value ||
      activeCallsOnly.value ||
      activeAwaitingReplyOnly.value ||
      activeCrmPipelineId.value ||
      activeCrmStageId.value ||
      activeAppointmentStatusFilter.value ||
      activeLabelsScope.value ||
      activeTeamScope.value ||
      props.conversationInbox ||
      props.label ||
      props.teamId ||
      props.conversationType
  )
);

const activeLabelDisplayTitle = computed(() => {
  if (!props.label) return '';
  const label = labels.value.find(record => record.title === props.label);
  return labelDisplayTitle(label || props.label);
});

const activeTeam = computed(() => {
  if (props.teamId) {
    return getTeamFn.value(props.teamId);
  }
  return {};
});

const conversationList = computed(() => {
  let localConversationList = [];

  if (!hasAppliedFiltersOrActiveFolders.value) {
    const filters = conversationFilters.value;
    if (activeAssigneeTab.value === 'me') {
      localConversationList = [...mineChatsList.value(filters)];
    } else if (activeAssigneeTab.value === 'unassigned') {
      localConversationList = [...unAssignedChatsList.value(filters)];
    } else {
      localConversationList = [...allChatList.value(filters)];
    }
  } else {
    localConversationList = [...chatLists.value];
  }

  if (activeFolder.value) {
    const { payload } = activeFolder.value.query;
    localConversationList = localConversationList.filter(conversation => {
      return matchesFilters(conversation, payload);
    });
  }

  localConversationList = localConversationList.filter(conversation =>
    filterByUnread(true, activeUnreadOnly.value, conversation.unread_count)
  );

  if (activeWaitingForCallbackOnly.value) {
    localConversationList = localConversationList.filter(conversation =>
      Boolean(
        conversation?.additional_attributes?.waiting_for_callback ||
          conversation?.custom_attributes?.waiting_for_callback
      )
    );
  }

  localConversationList = localConversationList.filter(conversation =>
    filterByCallsOnly(true, activeCallsOnly.value, conversation)
  );

  localConversationList = localConversationList.filter(conversation =>
    filterByAwaitingReply(true, activeAwaitingReplyOnly.value, conversation)
  );

  return filterConversationsByCommunicationThreadMode(
    localConversationList,
    props.communicationThreadMode
  );
});

const isStreamSwitcherScopeAllowed = computed(() => {
  if (
    props.conversationInbox ||
    props.label ||
    props.teamId ||
    props.foldersId ||
    activeCrmPipelineId.value ||
    activeCrmStageId.value ||
    activeAppointmentStatusFilter.value ||
    activeLabelsScope.value ||
    activeTeamScope.value
  ) {
    return false;
  }
  return !props.conversationType;
});

const hasVoiceInbox = computed(() =>
  (inboxesList.value || []).some(
    item => item?.channel_type === 'Channel::Voice'
  )
);

const isCallsSegment = computed(
  () => activeCallsOnly.value || activeWaitingForCallbackOnly.value
);

const showStatusFilter = computed(
  () => !hasActiveFolders.value && !isCallsSegment.value
);

const pageTitle = computed(() => {
  if (isCallsSegment.value) {
    return t('CHAT_LIST.CALL_JOURNAL.TITLE');
  }
  if (hasAppliedFilters.value) {
    return t('CHAT_LIST.TAB_HEADING');
  }
  if (activeCrmStage.value?.name) {
    return activeCrmStage.value.name;
  }
  if (activeCrmPipeline.value?.name) {
    return activeCrmPipeline.value.name;
  }
  if (activeCrmPipelineId.value || activeCrmStageId.value) {
    return t('SIDEBAR.PIPELINES');
  }
  if (activeAppointmentStatusLabel.value) {
    return activeAppointmentStatusLabel.value;
  }
  if (activeTeamScope.value === 'any') {
    return t('SIDEBAR.TEAMS');
  }
  if (activeLabelsScope.value === 'any') {
    return t('SIDEBAR.LABELS');
  }
  if (inbox.value.name) {
    return inbox.value.name;
  }
  if (activeTeam.value.name) {
    return activeTeam.value.name;
  }
  if (props.label) {
    return `#${activeLabelDisplayTitle.value}`;
  }
  if (props.conversationType === wootConstants.CONVERSATION_TYPE.MENTION) {
    return t('CHAT_LIST.MENTION_HEADING');
  }
  if (props.conversationType === wootConstants.CONVERSATION_TYPE.UNATTENDED) {
    return t('CHAT_LIST.UNATTENDED_HEADING');
  }

  if (hasActiveFolders.value) {
    return activeFolder.value.name;
  }
  return t('CHAT_LIST.TAB_HEADING');
});

const hasCallsStream = computed(() =>
  Boolean(
    hasVoiceInbox.value ||
      conversationStats.value?.hasCallsStream ||
      activeCallsOnly.value ||
      activeWaitingForCallbackOnly.value
  )
);

const callsJournalItems = ref([]);
const callsJournalLoading = ref(false);
const callsJournalError = ref(false);
const callsJournalTotalCount = ref(0);
const callsJournalMissedCount = ref(0);
const callsJournalPage = ref(1);
const callsJournalFailedRequest = ref(null);
const callsJournalHasMore = ref(false);
const callsJournalHasLoaded = ref(false);
let callsJournalRequestSeq = 0;
let callsJournalSearchTimer = null;

const missedCallsCount = computed(() => {
  if (isCallsSegment.value && callsJournalHasLoaded.value) {
    return Number(callsJournalMissedCount.value || 0);
  }
  return Number(conversationStats.value?.missedCallsCount || 0);
});

const showCallsSegmentOption = computed(
  () => isStreamSwitcherScopeAllowed.value && hasCallsStream.value
);

const activeStreamSegment = computed(() => {
  if (isCallsSegment.value) return 'calls';
  return 'chats';
});

const showAssigneeFilter = computed(
  () =>
    !hasActiveFolders.value &&
    !isCallsSegment.value &&
    !isAssigneeSelectionLocked.value &&
    !hasExclusivePrimaryScope.value
);

const showAwaitingReplyAction = computed(() => !hasActiveFolders.value);

const headerSearchPlaceholder = computed(() =>
  isCallsSegment.value ? t('CHAT_LIST.CALL_JOURNAL.SEARCH_PLACEHOLDER') : ''
);

const callsJournalEmptyText = computed(() => {
  if (hasLocalSearch.value) return t('CHAT_LIST.CALL_JOURNAL.EMPTY_SEARCH');
  if (activeWaitingForCallbackOnly.value) {
    return t('CHAT_LIST.CALL_JOURNAL.EMPTY_MISSED');
  }
  return t('CHAT_LIST.CALL_JOURNAL.EMPTY');
});

async function fetchCallsJournal({ page = 1, append = false } = {}) {
  if (!isCallsSegment.value) return;

  callsJournalRequestSeq += 1;
  const requestSeq = callsJournalRequestSeq;
  callsJournalLoading.value = true;
  callsJournalError.value = false;
  callsJournalFailedRequest.value = null;

  try {
    const response = await CallsJournalAPI.get({
      inboxId: props.conversationInbox || undefined,
      missedOnly: activeWaitingForCallbackOnly.value || undefined,
      q: localSearchQuery.value.trim() || undefined,
      sortBy: activeSortBy.value || undefined,
      page,
    });
    if (requestSeq !== callsJournalRequestSeq) return;

    const payload = Array.isArray(response?.data?.payload)
      ? response.data.payload
      : [];
    const meta = response?.data?.meta || {};

    if (append) {
      const seenIds = new Set(
        callsJournalItems.value.map(item => String(item.id))
      );
      const uniqueNew = payload.filter(item => !seenIds.has(String(item.id)));
      callsJournalItems.value = [...callsJournalItems.value, ...uniqueNew];
    } else {
      callsJournalItems.value = payload;
    }
    callsJournalPage.value = Number(meta.page || page);
    callsJournalTotalCount.value = Number(
      meta.count ?? callsJournalItems.value.length
    );
    if (meta.missed_count !== undefined) {
      callsJournalMissedCount.value = Number(meta.missed_count || 0);
    }
    callsJournalHasMore.value = Boolean(meta.has_more);
    callsJournalHasLoaded.value = true;
  } catch (error) {
    if (requestSeq !== callsJournalRequestSeq) return;
    callsJournalFailedRequest.value = { page, append };
    callsJournalError.value = true;
  } finally {
    if (requestSeq === callsJournalRequestSeq) {
      callsJournalLoading.value = false;
    }
  }
}

function loadMoreCallsJournal() {
  if (
    !isCallsSegment.value ||
    callsJournalLoading.value ||
    callsJournalError.value ||
    !callsJournalHasMore.value
  ) {
    return;
  }
  fetchCallsJournal({ page: callsJournalPage.value + 1, append: true });
}

function isCallJournalItemActive(call) {
  if (!call?.message_id) return false;
  const routeMessageId = String(route.query?.messageId || '');
  if (!routeMessageId || routeMessageId !== String(call.message_id)) {
    return false;
  }
  const activeId = String(activeChat.value?.id || '');
  if (!activeId) return false;
  return (
    activeId === String(call.communication_thread_id || '') ||
    activeId === String(call.conversation_id || '')
  );
}

function openCallFromJournal(call) {
  if (!call) return;
  const accountId = route.params.accountId || currentAccountId.value;
  if (!accountId) return;

  const communicationThreadsEnabled = Boolean(
    props.communicationThreadMode ||
      isFeatureEnabledonAccount.value?.(
        accountId,
        FEATURE_FLAGS.COMMUNICATION_THREADS
      )
  );

  const useThread = Boolean(
    communicationThreadsEnabled && call.communication_thread_id
  );
  const targetId = useThread
    ? call.communication_thread_id
    : call.conversation_id;
  if (!targetId) return;

  const targetPath = useThread
    ? `accounts/${accountId}/communication_threads/${targetId}`
    : `accounts/${accountId}/conversations/${targetId}`;

  const targetQuery = {
    status: activeStatus.value,
    ...(activeWaitingForCallbackOnly.value
      ? { waiting_for_callback: 'true' }
      : { calls_only: 'true' }),
    ...(call.message_id ? { messageId: String(call.message_id) } : {}),
  };

  const isSameTarget =
    String(activeChat.value?.id || '') === String(targetId) &&
    Boolean(activeChat.value?.is_communication_thread) === useThread &&
    String(route.query?.messageId || '') === String(call.message_id || '');

  if (isSameTarget) {
    emitter.emit(BUS_EVENTS.SCROLL_TO_MESSAGE, {
      messageId: call.message_id,
      highlight: true,
    });
    return;
  }

  router.push(frontendURL(targetPath, targetQuery));
}

function switchConversationSegment(segment) {
  const accountId = route.params.accountId || currentAccountId.value;
  if (!accountId) return;

  if (segment === 'calls') {
    if (isCallsSegment.value) return;

    router.push({
      name: route.name,
      params: route.params,
      query: conversationNavigationQuery({
        calls_only: 'true',
        waiting_for_callback: undefined,
        awaiting_reply: undefined,
      }),
    });
    return;
  }

  if (activeStreamSegment.value === 'chats') return;

  router.push({
    name: route.name,
    params: route.params,
    query: conversationNavigationQuery({
      calls_only: undefined,
      waiting_for_callback: undefined,
    }),
  });
}

function toggleCallsStream() {
  switchConversationSegment(isCallsSegment.value ? 'chats' : 'calls');
}

function toggleAwaitingReply() {
  const accountId = route.params.accountId || currentAccountId.value;
  if (!accountId) return;

  if (activeAwaitingReplyOnly.value) {
    router.push({
      name: route.name,
      params: route.params,
      query: conversationNavigationQuery({
        awaiting_reply: undefined,
      }),
    });
    return;
  }

  router.push({
    name: route.name,
    params: route.params,
    query: conversationNavigationQuery({
      assignee_type: wootConstants.ASSIGNEE_TYPE.ALL,
      awaiting_reply: 'true',
      calls_only: undefined,
      waiting_for_callback: undefined,
    }),
  });
}

function setCallsSubfilter(mode) {
  if (mode === 'missed') {
    if (activeWaitingForCallbackOnly.value && !activeCallsOnly.value) return;
    router.push({
      name: route.name,
      params: route.params,
      query: conversationNavigationQuery({
        calls_only: undefined,
        waiting_for_callback: 'true',
      }),
    });
    return;
  }

  if (activeCallsOnly.value && !activeWaitingForCallbackOnly.value) return;
  router.push({
    name: route.name,
    params: route.params,
    query: conversationNavigationQuery({
      calls_only: 'true',
      waiting_for_callback: undefined,
    }),
  });
}

watch(
  [
    isCallsSegment,
    activeWaitingForCallbackOnly,
    activeSortBy,
    () => props.conversationInbox,
  ],
  ([callsActive]) => {
    if (!callsActive) {
      callsJournalRequestSeq += 1;
      callsJournalItems.value = [];
      callsJournalHasLoaded.value = false;
      callsJournalError.value = false;
      return;
    }
    fetchCallsJournal({ page: 1, append: false });
  },
  { immediate: true }
);

watch(localSearchQuery, () => {
  if (!isCallsSegment.value) return;
  if (callsJournalSearchTimer) {
    clearTimeout(callsJournalSearchTimer);
  }
  callsJournalSearchTimer = setTimeout(() => {
    fetchCallsJournal({ page: 1, append: false });
  }, 200);
});

onBeforeUnmount(() => {
  if (callsJournalSearchTimer) {
    clearTimeout(callsJournalSearchTimer);
    callsJournalSearchTimer = null;
  }
});

// The loaded conversations that match the typed text.
const locallyFoundConversations = computed(() => {
  if (!hasLocalSearch.value) {
    return [];
  }

  return conversationList.value.filter(conversation => {
    const senderId = conversation?.meta?.sender?.id;
    const contact = senderId ? getContact.value(senderId) : {};

    return conversationMatchesLocalSearch(
      conversation,
      contact,
      localSearchQuery.value
    );
  });
});

// While the server search is on, its results come first (newest activity first) and the loaded conversations that match
// only locally follow them, so nothing the old local search found is lost.
const displayedConversationList = computed(() => {
  if (!hasLocalSearch.value) {
    return conversationList.value;
  }

  if (!isServerSearch.value) {
    return locallyFoundConversations.value;
  }

  const serverIds = new Set(serverSearchResults.value.map(chat => chat.id));
  return [
    ...serverSearchResults.value,
    ...locallyFoundConversations.value.filter(chat => !serverIds.has(chat.id)),
  ];
});

// Loading, error and end-of-list state of what the list shows: the search results while the server search is on.
const isListLoading = computed(() =>
  isServerSearch.value ? isServerSearchLoading.value : chatListLoading.value
);
const hasListLoadingError = computed(() =>
  isServerSearch.value ? hasServerSearchError.value : chatListLoadingError.value
);
const hasListEndReached = computed(() =>
  isServerSearch.value
    ? !serverSearchHasMore.value
    : hasCurrentPageEndReached.value
);

const showEndOfListMessage = computed(() => {
  return (
    displayedConversationList.value.length &&
    hasListEndReached.value &&
    !isListLoading.value
  );
});

const shownConversationCount = computed(
  () => displayedConversationList.value.length
);

// One counter for the whole list. Advanced filters and folders replace the
// assignment stats with the filtered result meta, so `allCount` is the total
// of the filtered list there; plain lists use the active assignee tab total.
const totalConversationCount = computed(() => {
  if (isServerSearch.value) {
    // everything the server found, plus the loaded conversations that only the local search found
    const localOnlyCount =
      displayedConversationList.value.length - serverSearchResults.value.length;
    return serverSearchTotal.value + localOnlyCount;
  }

  if (hasLocalSearch.value) {
    return shownConversationCount.value;
  }

  if (hasAppliedFiltersOrActiveFolders.value) {
    return Math.max(
      Number(conversationStats.value?.allCount || 0),
      conversationList.value.length
    );
  }

  return activeAssigneeTabCount.value;
});

const bulkSelectionFilters = computed(() => {
  if (isServerSearch.value) {
    return { mode: 'basic', q: localSearchQuery.value.trim() };
  }

  const contextFilters = {
    crm_pipeline_id: activeCrmPipelineId.value || undefined,
    crm_stage_id: activeCrmStageId.value || undefined,
    appointment_status: activeAppointmentStatusFilter.value || undefined,
    labels_scope: activeLabelsScope.value || undefined,
    team_scope: activeTeamScope.value || undefined,
    unread: activeUnreadOnly.value || undefined,
    waiting_for_callback: activeWaitingForCallbackOnly.value || undefined,
    calls_only: activeCallsOnly.value || undefined,
    awaiting_reply: activeAwaitingReplyOnly.value || undefined,
    sort_by: activeSortBy.value,
  };

  if (hasActiveFolders.value) {
    return {
      mode: 'advanced',
      query_data: useSnakeCase(activeFolder.value.query),
      ...contextFilters,
    };
  }

  if (hasAppliedFilters.value) {
    const filters = routeStatusFilters(
      appliedFilters.value,
      activeStatus.value
    );
    // Only the status condition left: the list is the plain list (see
    // loadMoreConversations), and an empty payload cannot be generated.
    if (filters.length) {
      return {
        mode: 'advanced',
        query_data: filterQueryGenerator(useSnakeCase(filters)),
        ...contextFilters,
      };
    }
  }

  return {
    mode: 'basic',
    inbox_id: props.conversationInbox || undefined,
    assignee_type: activeAssigneeTab.value,
    status: activeStatus.value,
    labels: props.label ? [props.label] : undefined,
    team_id: props.teamId || undefined,
    conversation_type: props.conversationType || undefined,
    ...contextFilters,
  };
});

const bulkSelectionContextKey = computed(() =>
  JSON.stringify({
    accountId: currentAccountId.value,
    resourceType: props.communicationThreadMode
      ? 'CommunicationThread'
      : 'Conversation',
    filters: bulkSelectionFilters.value,
    folderId: props.foldersId,
    localSearch: localSearchQuery.value.trim(),
  })
);

const canSelectAllMatching = computed(
  () =>
    (!hasLocalSearch.value ||
      (isServerSearch.value && hasServerSearchCount.value)) &&
    !allMatchingSelection.value &&
    selectedConversations.value.length > 0 &&
    (isServerSearch.value
      ? serverSearchTotal.value
      : totalConversationCount.value) > selectedConversations.value.length
);

const isInitialListLoading = computed(() =>
  isServerSearch.value
    ? isServerSearchLoading.value && !displayedConversationList.value.length
    : Boolean(chatListLoading.value) && !conversationList.value.length
);

const headerSearchCount = computed(() => {
  if (isCallsSegment.value) {
    return Number(callsJournalTotalCount.value || 0);
  }
  return Number(totalConversationCount.value || 0);
});

const headerSearchCountLoading = computed(() => {
  if (isCallsSegment.value) {
    return callsJournalLoading.value && !callsJournalHasLoaded.value;
  }
  return isInitialListLoading.value;
});

const allConversationsSelected = computed(() => {
  if (!displayedConversationList.value.length) {
    return false;
  }

  return displayedConversationList.value.every(el =>
    isConversationSelected(el.id)
  );
});

const uniqueInboxes = computed(() => {
  return [...new Set(selectedInboxes.value)];
});

// ---------------------- Methods -----------------------
function setFiltersFromUISettings() {
  const { order_by: orderBy } = conversationListContextState(
    uiSettings.value,
    currentListContextKey.value
  );
  activeStatus.value = routeConversationStatus.value;
  activeAssigneeTab.value = routeConversationAssigneeType.value;
  activeSortBy.value = orderBy;
}

function persistConversationListContext(updates) {
  updateUISettings({
    [CONVERSATION_LIST_CONTEXT_SETTINGS_KEY]:
      updatedConversationListContextSettings(
        uiSettings.value,
        currentListContextKey.value,
        updates
      ),
  });
}

function waitForPipelinesLoad() {
  return new Promise(resolve => {
    const stop = watch(
      () => crmReferencesStore.ui?.isLoadingPipelines,
      isLoading => {
        if (isLoading) return;
        stop();
        resolve();
      }
    );
  });
}

// Resolves to false when the pipelines needed by the current filter could not
// be loaded; the list then keeps the filter and shows a retry banner.
async function ensureCrmReferencesLoaded({ force = false } = {}) {
  if (!force && !activeCrmPipelineId.value && !activeCrmStageId.value) {
    crmReferenceLoadFailed.value = false;
    return true;
  }

  if (crmReferencesStore.pipelines.length) {
    crmReferenceLoadFailed.value = false;
    return true;
  }

  // Another component (usually the sidebar) is already loading pipelines.
  if (crmReferencesStore.ui?.isLoadingPipelines) {
    await waitForPipelinesLoad();
    crmReferenceLoadFailed.value = !crmReferencesStore.pipelines.length;
    return !crmReferenceLoadFailed.value;
  }

  try {
    await crmReferencesStore.loadPipelines();
    crmReferenceLoadFailed.value = false;
    return true;
  } catch {
    crmReferenceLoadFailed.value = true;
    return false;
  }
}

// A pipeline or stage that is hidden in Conversation navigation (or no longer
// exists) cannot scope the list; fall back to the account-wide list.
async function normalizeConversationPipelineRouteContext() {
  if (!activeCrmPipelineId.value && !activeCrmStageId.value) {
    crmReferenceLoadFailed.value = false;
    return;
  }

  const referencesLoaded = await ensureCrmReferencesLoaded();
  if (!referencesLoaded) return;

  const selectionIsValid = isValidConversationPipelineSelection(
    resolveVisibleConversationPipelines(
      crmReferencesStore.pipelines,
      currentAccountSettings.value
    ),
    activeCrmPipelineId.value,
    activeCrmStageId.value
  );
  if (selectionIsValid || !canReplaceCurrentConversationRoute()) return;

  await router.replace({
    name: route.name,
    params: route.params,
    query: conversationNavigationQuery({
      crm_pipeline_id: undefined,
      crm_stage_id: undefined,
      assignee_type: wootConstants.ASSIGNEE_TYPE.ALL,
    }),
  });
}

function updateConversationStatusQuery(status) {
  const nextStatus = sidebarStatuses.includes(status)
    ? status
    : wootConstants.STATUS_TYPE.OPEN;

  if (route.query.status === nextStatus) {
    return;
  }

  router.push({
    name: route.name,
    params: route.params,
    query: conversationNavigationQuery({ status: nextStatus }),
  });
}

function updateConversationAssigneeQuery(assigneeType) {
  const allowedAssignees = Object.values(wootConstants.ASSIGNEE_TYPE);
  const nextAssigneeType = allowedAssignees.includes(assigneeType)
    ? assigneeType
    : wootConstants.ASSIGNEE_TYPE.ALL;

  if (
    activeAssigneeTab.value === nextAssigneeType &&
    !activeAwaitingReplyOnly.value
  ) {
    return;
  }

  router.push({
    name: route.name,
    params: route.params,
    query: conversationNavigationQuery({
      assignee_type: nextAssigneeType,
      awaiting_reply: undefined,
    }),
  });
}

function emitConversationLoaded() {
  emit('conversationLoad');
}

function clearLocalSearch() {
  localSearchQuery.value = '';
  emitter.emit('clearSearchInput');
}

function fetchFilteredConversations(payload) {
  payload = useSnakeCase(payload);
  let page = currentFiltersPage.value + 1;
  store
    .dispatch('fetchFilteredConversations', {
      queryData: filterQueryGenerator(payload),
      page,
      communicationThreadMode: props.communicationThreadMode,
      crmPipelineId: activeCrmPipelineId.value || undefined,
      crmStageId: activeCrmStageId.value || undefined,
      appointmentStatus: activeAppointmentStatusFilter.value || undefined,
      labelsScope: activeLabelsScope.value || undefined,
      teamScope: activeTeamScope.value || undefined,
      unread: activeUnreadOnly.value || undefined,
      waitingForCallback: activeWaitingForCallbackOnly.value || undefined,
      callsOnly: activeCallsOnly.value || undefined,
      awaitingReply: activeAwaitingReplyOnly.value || undefined,
      sortBy: activeSortBy.value,
    })
    .then(emitConversationLoaded);

  showAdvancedFilters.value = false;
}

function fetchSavedFilteredConversations(payload) {
  payload = useSnakeCase(payload);
  let page = currentFiltersPage.value + 1;
  store
    .dispatch('fetchFilteredConversations', {
      queryData: payload,
      page,
      communicationThreadMode: props.communicationThreadMode,
      crmPipelineId: activeCrmPipelineId.value || undefined,
      crmStageId: activeCrmStageId.value || undefined,
      appointmentStatus: activeAppointmentStatusFilter.value || undefined,
      labelsScope: activeLabelsScope.value || undefined,
      teamScope: activeTeamScope.value || undefined,
      unread: activeUnreadOnly.value || undefined,
      waitingForCallback: activeWaitingForCallbackOnly.value || undefined,
      callsOnly: activeCallsOnly.value || undefined,
      awaitingReply: activeAwaitingReplyOnly.value || undefined,
      sortBy: activeSortBy.value,
    })
    .then(emitConversationLoaded);
}

function fetchConversations() {
  store.dispatch('updateChatListFilters', conversationFilters.value);
  store
    .dispatch(
      props.communicationThreadMode
        ? 'fetchCommunicationThreads'
        : 'fetchAllConversations'
    )
    .then(emitConversationLoaded);
}

function resetAndFetchData({ preserveAppliedFilters = false, status } = {}) {
  activeAssigneeTab.value = routeConversationAssigneeType.value;
  if (!status) {
    activeStatus.value = routeConversationStatus.value;
  }
  if (!preserveAppliedFilters) {
    appliedFilter.value = [];
    store.dispatch('clearConversationFilters');
  }
  resetBulkActions();
  store.dispatch('conversationPage/reset');
  if (hasActiveFolders.value) {
    const payload = activeFolder.value.query;
    fetchSavedFilteredConversations(payload);
  }
  if (props.foldersId) {
    return;
  }
  if (preserveAppliedFilters && hasAppliedFilters.value) {
    const filters = status
      ? routeStatusFilters(appliedFilters.value, status)
      : appliedFilters.value;
    if (!filters.length) {
      // "All statuses" removed the only advanced condition: plain list.
      appliedFilter.value = [];
      store.dispatch('clearConversationFilters');
      fetchConversations();
      return;
    }
    if (status) {
      store.dispatch('setConversationFilters', filters);
    }
    fetchFilteredConversations(filters);
    return;
  }
  fetchConversations();
}

async function resetConversationFilters() {
  const openStatus = wootConstants.STATUS_TYPE.OPEN;
  const allAssignee = wootConstants.ASSIGNEE_TYPE.ALL;
  const defaultSortBy = wootConstants.SORT_BY_TYPE.LAST_ACTIVITY_AT_DESC;
  filterApplicationGeneration += 1;
  const resetGeneration = filterApplicationGeneration;
  const isCurrentReset = () => resetGeneration === filterApplicationGeneration;
  latestStatusRouteIntent = openStatus;
  await store.dispatch('invalidateConversationListRequests');
  if (!isCurrentReset()) return;

  appliedFilter.value = [];
  await store.dispatch('clearConversationFilters');
  if (!isCurrentReset()) return;

  if (activeSortBy.value !== defaultSortBy) {
    activeSortBy.value = defaultSortBy;
    store.dispatch('setChatSortFilter', defaultSortBy);
    persistConversationListContext({ order_by: defaultSortBy });
  }

  const routeAssignee = route.query.assignee_type || route.query.assigneeType;
  const needsRouteReset =
    route.query.status !== openStatus ||
    activeStatus.value !== openStatus ||
    activeAssigneeTab.value !== allAssignee ||
    (Boolean(routeAssignee) && routeAssignee !== allAssignee) ||
    activeUnreadOnly.value ||
    activeAwaitingReplyOnly.value;

  if (needsRouteReset) {
    statusRouteSyncGeneration += 1;
    const syncGeneration = statusRouteSyncGeneration;
    const targetQuery = conversationNavigationQuery({
      status: openStatus,
      assignee_type: allAssignee,
      unread: undefined,
      awaiting_reply: undefined,
    });
    expectedRouteTargetKey = routeTargetKey({ query: targetQuery });
    pendingStatusRouteSyncs.set(syncGeneration, {
      status: openStatus,
      applicationGeneration: resetGeneration,
      targetKey: expectedRouteTargetKey,
    });
    try {
      await router.push({
        name: route.name,
        params: route.params,
        query: targetQuery,
      });
    } catch {
      if (isCurrentReset()) {
        clearLocalSearch();
        resetAndFetchData();
      }
      return;
    } finally {
      pendingStatusRouteSyncs.delete(syncGeneration);
    }
    if (!isCurrentReset()) return;
  }

  if (!isCurrentReset()) return;
  resetAndFetchData();
}

async function onApplyFilter(payload) {
  filterApplicationGeneration += 1;
  store.dispatch('invalidateConversationListRequests');
  const applicationGeneration = filterApplicationGeneration;
  payload = useSnakeCase(payload);

  const nextStatus = extractSingleStatusFilter(payload, filterableStatuses);
  const targetStatus = nextStatus || routeConversationStatus.value;
  latestStatusRouteIntent = targetStatus;
  const hasConflictingPendingStatusSync = [
    ...pendingStatusRouteSyncs.values(),
  ].some(sync => sync.status !== targetStatus);
  if (
    targetStatus !== routeConversationStatus.value ||
    hasConflictingPendingStatusSync
  ) {
    statusRouteSyncGeneration += 1;
    const syncGeneration = statusRouteSyncGeneration;
    const targetQuery = conversationNavigationQuery({ status: targetStatus });
    expectedRouteTargetKey = routeTargetKey({ query: targetQuery });
    pendingStatusRouteSyncs.set(syncGeneration, {
      status: targetStatus,
      applicationGeneration,
      targetKey: expectedRouteTargetKey,
    });
    try {
      await router.replace({
        name: route.name,
        params: route.params,
        query: targetQuery,
      });
    } catch {
      pendingStatusRouteSyncs.delete(syncGeneration);
      if (applicationGeneration === filterApplicationGeneration) {
        filterApplicationGeneration += 1;
        clearLocalSearch();
        resetAndFetchData({
          preserveAppliedFilters: true,
          status: routeConversationStatus.value,
        });
      }
      return;
    } finally {
      pendingStatusRouteSyncs.delete(syncGeneration);
    }
  }

  if (applicationGeneration !== filterApplicationGeneration) {
    if (routeConversationStatus.value !== latestStatusRouteIntent) {
      statusRouteSyncGeneration += 1;
      const syncGeneration = statusRouteSyncGeneration;
      const targetQuery = conversationNavigationQuery({
        status: latestStatusRouteIntent,
      });
      expectedRouteTargetKey = routeTargetKey({ query: targetQuery });
      pendingStatusRouteSyncs.set(syncGeneration, {
        status: latestStatusRouteIntent,
        applicationGeneration: filterApplicationGeneration,
        targetKey: expectedRouteTargetKey,
      });
      try {
        await router.replace({
          name: route.name,
          params: route.params,
          query: targetQuery,
        });
      } finally {
        pendingStatusRouteSyncs.delete(syncGeneration);
      }
    }
    return;
  }

  resetBulkActions();
  foldersQuery.value = filterQueryGenerator(payload);
  store.dispatch('conversationPage/reset');
  fetchFilteredConversations(payload);
}

function closeAdvanceFiltersModal() {
  showAdvancedFilters.value = false;
  appliedFilter.value = [];
}

function onUpdateSavedFilter(payload, folderName) {
  const transformedPayload = useSnakeCase(payload);
  const payloadData = {
    ...unref(activeFolder),
    name: unref(folderName),
    query: filterQueryGenerator(transformedPayload),
  };
  store.dispatch('customViews/update', payloadData);
  closeAdvanceFiltersModal();
}

function onClickOpenAddFoldersModal() {
  showAddFoldersModal.value = true;
}

function onCloseAddFoldersModal() {
  showAddFoldersModal.value = false;
}

function onClickOpenDeleteFoldersModal() {
  showDeleteFoldersModal.value = true;
}

function onCloseDeleteFoldersModal() {
  showDeleteFoldersModal.value = false;
}

function setParamsForEditFolderModal() {
  // Here we are setting the params for edit folder modal to show the existing values.

  // For agent, team, inboxes,and campaigns we get only the id's from the query.
  // So we are mapping the id's to the actual values.

  // For labels we get the name of the label from the query.
  // If we delete the label from the label list then we will not be able to show the label name.

  // For custom attributes we get only attribute key.
  // So we are mapping it to find the input type of the attribute to show in the edit folder modal.
  return {
    agents: agentList.value,
    teams: teamsList.value,
    inboxes: inboxesList.value,
    labels: labels.value,
    campaigns: campaigns.value,
    crmStages: defaultCrmPipelineStages.value,
    languages: languages,
    countries: countries,
    priority: [
      { id: 'low', name: t('CONVERSATION.PRIORITY.OPTIONS.LOW') },
      { id: 'medium', name: t('CONVERSATION.PRIORITY.OPTIONS.MEDIUM') },
      { id: 'high', name: t('CONVERSATION.PRIORITY.OPTIONS.HIGH') },
      { id: 'urgent', name: t('CONVERSATION.PRIORITY.OPTIONS.URGENT') },
    ],
    filterTypes: advancedFilterTypes.value,
    allCustomAttributes: conversationCustomAttributes.value,
  };
}

function initializeExistingFilterToModal() {
  const statusFilter = initializeStatusAndAssigneeFilterToModal(
    activeStatus.value === wootConstants.STATUS_TYPE.ALL
      ? ''
      : activeStatus.value,
    currentUserDetails.value,
    activeAssigneeTab.value
  );
  // TODO: Remove the usage of useCamelCase after migrating useFilter to camelcase
  if (statusFilter) {
    appliedFilter.value = [...appliedFilter.value, useCamelCase(statusFilter)];
  }

  // TODO: Remove the usage of useCamelCase after migrating useFilter to camelcase
  const otherFilters = initializeInboxTeamAndLabelFilterToModal(
    props.conversationInbox,
    inbox.value,
    props.teamId,
    activeTeam.value,
    props.label
  ).map(useCamelCase);

  appliedFilter.value = [...appliedFilter.value, ...otherFilters];
}

function initializeFolderToFilterModal(newActiveFolder) {
  // Here we are setting the params for edit folder modal.
  //  To show the existing values. when we click on edit folder button.

  // Here we get the query from the active folder.
  // And we are mapping the query to the actual values.
  // To show in the edit folder modal by the help of generateValuesForEditCustomViews helper.
  const query = unref(newActiveFolder)?.query?.payload;
  if (!Array.isArray(query)) return;

  const newFilters = query.map(filter => {
    const transformed = useCamelCase(filter);
    const values = Array.isArray(transformed.values)
      ? generateValuesForEditCustomViews(
          useSnakeCase(filter),
          setParamsForEditFolderModal()
        )
      : [];

    return {
      attributeKey: transformed.attributeKey,
      attributeModel: transformed.attributeModel,
      customAttributeType: transformed.customAttributeType,
      filterOperator: transformed.filterOperator,
      queryOperator:
        normalizeFilterQueryOperator(transformed.queryOperator) ?? 'and',
      values,
    };
  });

  appliedFilter.value = [...appliedFilter.value, ...newFilters];
}

function initalizeAppliedFiltersToModal() {
  appliedFilter.value = [...appliedFilters.value];
}

async function onToggleAdvanceFiltersModal() {
  if (showAdvancedFilters.value === true) {
    closeAdvanceFiltersModal();
    return;
  }

  await ensureCrmReferencesLoaded({ force: true });

  if (!hasAppliedFilters.value && !hasActiveFolders.value) {
    initializeExistingFilterToModal();
  }
  if (hasActiveFolders.value) {
    initializeFolderToFilterModal(activeFolder.value);
  }
  if (hasAppliedFilters.value) {
    initalizeAppliedFiltersToModal();
  }

  showAdvancedFilters.value = true;
}

function loadMoreConversations({ retry = false } = {}) {
  if (isServerSearch.value) {
    if (retry) {
      retryServerSearch();
    } else {
      loadMoreServerSearch();
    }
    return;
  }

  if (
    hasCurrentPageEndReached.value ||
    chatListLoading.value ||
    (chatListLoadingError.value && !retry)
  ) {
    return;
  }

  if (!hasAppliedFiltersOrActiveFolders.value) {
    fetchConversations();
  } else if (hasActiveFolders.value) {
    const payload = activeFolder.value.query;
    fetchSavedFilteredConversations(payload);
  } else if (hasAppliedFilters.value) {
    const filters = routeStatusFilters(
      appliedFilters.value,
      routeConversationStatus.value
    );
    if (filters.length) {
      fetchFilteredConversations(filters);
    } else {
      fetchConversations();
    }
  }
}

// Use IntersectionObserver instead of @scroll since Virtualizer only emits on user scroll.
// If the list doesn’t fill the viewport, loading can stall.
// IntersectionObserver triggers as soon as the sentinel is visible.
const intersectionObserverOptions = computed(() => ({
  root: conversationListRef.value,
  rootMargin: '100px 0px 100px 0px',
}));

function onBasicFilterChange(value, type) {
  if (type === 'status') {
    updateConversationStatusQuery(value);
    return;
  }

  activeSortBy.value = value;
  persistConversationListContext({ order_by: value });
  resetAndFetchData();
}

function openLastSavedItemInFolder() {
  const lastItemOfFolder = folders.value[folders.value.length - 1];
  const lastItemId = lastItemOfFolder.id;
  router.push({
    name: 'folder_conversations',
    params: { id: lastItemId },
  });
}

function openLastItemAfterDeleteInFolder() {
  if (folders.value.length > 0) {
    openLastSavedItemInFolder();
  } else {
    router.push({ name: 'home' });
    fetchConversations();
  }
}

function redirectToConversationList() {
  const {
    params: { accountId, inbox_id: inboxId, label, teamId },
    name,
  } = route;

  let conversationType = '';
  if (isOnMentionsView({ route: { name } })) {
    conversationType = wootConstants.CONVERSATION_TYPE.MENTION;
  } else if (isOnUnattendedView({ route: { name } })) {
    conversationType = wootConstants.CONVERSATION_TYPE.UNATTENDED;
  } else
    router.push(
      conversationListPageURL({
        accountId,
        conversationType: conversationType,
        customViewId: props.foldersId,
        inboxId,
        label,
        teamId,
        status: activeStatus.value,
        assigneeType: activeAssigneeTab.value,
        crmPipelineId: activeCrmPipelineId.value,
        crmStageId: activeCrmStageId.value,
        appointmentStatus: activeAppointmentStatusFilter.value,
        labelsScope: activeLabelsScope.value,
        teamScope: activeTeamScope.value,
        unread: activeUnreadOnly.value,
        waitingForCallback: activeWaitingForCallbackOnly.value,
        callsOnly: activeCallsOnly.value,
        awaitingReply: activeAwaitingReplyOnly.value,
        communicationThread: props.communicationThreadMode,
      })
    );
}

function normalizeContextConversationId(conversationId) {
  return Array.isArray(conversationId) ? conversationId[0] : conversationId;
}

async function changeCommunicationThreadLabels(conversationId, change) {
  await store.dispatch('updateCommunicationThreadLabels', {
    conversationId,
    ...change,
  });
}

async function handleAssignAgent(agent, conversationId = null) {
  const targetConversationId = normalizeContextConversationId(conversationId);
  if (props.communicationThreadMode && targetConversationId) {
    try {
      await store.dispatch('assignAgent', {
        conversationId: targetConversationId,
        agentId: agent.id,
      });
      useAlert(
        t('CONVERSATION.CARD_CONTEXT_MENU.API.AGENT_ASSIGNMENT.SUCCESFUL', {
          agentName: agent.name,
          conversationId: targetConversationId,
        })
      );
    } catch (error) {
      useAlert(t('CONVERSATION.CARD_CONTEXT_MENU.API.AGENT_ASSIGNMENT.FAILED'));
    }
    return;
  }

  await onAssignAgent(agent, conversationId, props.communicationThreadMode);
}

async function handleAssignTeam(team, conversationId = null) {
  const targetConversationId = normalizeContextConversationId(conversationId);
  if (targetConversationId) {
    try {
      await store.dispatch('assignTeam', {
        conversationId: targetConversationId,
        teamId: team.id,
      });
      useAlert(
        t('CONVERSATION.CARD_CONTEXT_MENU.API.TEAM_ASSIGNMENT.SUCCESFUL', {
          team: team.name,
          conversationId: targetConversationId,
        })
      );
    } catch (error) {
      useAlert(t('CONVERSATION.CARD_CONTEXT_MENU.API.TEAM_ASSIGNMENT.FAILED'));
    }
    return;
  }

  await onAssignTeamsForBulk(team, props.communicationThreadMode);
}

async function handleAssignLabels(newLabels, conversationId = null) {
  const targetConversationId = normalizeContextConversationId(conversationId);
  if (props.communicationThreadMode && targetConversationId) {
    try {
      await changeCommunicationThreadLabels(targetConversationId, {
        add: newLabels,
      });
      useAlert(
        t('CONVERSATION.CARD_CONTEXT_MENU.API.LABEL_ASSIGNMENT.SUCCESFUL', {
          labelName: newLabels[0],
          conversationId: targetConversationId,
        })
      );
    } catch (error) {
      useAlert(t('CONVERSATION.CARD_CONTEXT_MENU.API.LABEL_ASSIGNMENT.FAILED'));
    }
    return;
  }

  await onAssignLabels(
    newLabels,
    conversationId,
    props.communicationThreadMode
  );
}

async function handleRemoveLabels(labelsToRemove, conversationId = null) {
  const targetConversationId = normalizeContextConversationId(conversationId);
  if (props.communicationThreadMode && targetConversationId) {
    try {
      await changeCommunicationThreadLabels(targetConversationId, {
        remove: labelsToRemove,
      });
      useAlert(
        t('CONVERSATION.CARD_CONTEXT_MENU.API.LABEL_REMOVAL.SUCCESFUL', {
          labelName: labelsToRemove[0],
          conversationId: targetConversationId,
        })
      );
    } catch (error) {
      useAlert(t('CONVERSATION.CARD_CONTEXT_MENU.API.LABEL_REMOVAL.FAILED'));
    }
    return;
  }

  await onRemoveLabels(labelsToRemove, conversationId);
}

async function assignPriority(priority, conversationId = null) {
  store.dispatch('setCurrentChatPriority', {
    priority,
    conversationId,
  });
  store.dispatch('assignPriority', { conversationId, priority }).then(() => {
    useTrack(CONVERSATION_EVENTS.CHANGE_PRIORITY, {
      newValue: priority,
      from: 'Context menu',
    });
    useAlert(
      t('CONVERSATION.PRIORITY.CHANGE_PRIORITY.SUCCESSFUL', {
        priority,
        conversationId,
      })
    );
  });
}

async function markAsUnread(conversationId) {
  try {
    await store.dispatch('markMessagesUnread', {
      id: conversationId,
      conversationType: props.communicationThreadMode
        ? 'communication_thread'
        : 'conversation',
    });
    redirectToConversationList();
  } catch (error) {
    // Ignore error
  }
}
async function markAsRead(conversationId) {
  try {
    if (props.communicationThreadMode) {
      await store.dispatch('markCommunicationThreadRead', {
        id: conversationId,
      });
      return;
    }

    await store.dispatch('markMessagesRead', {
      id: conversationId,
    });
  } catch (error) {
    // Ignore error
  }
}

async function resolveStatusReason(status) {
  const result = await statusReasonDialogRef.value?.open({ status });
  if (result === statusReasonDialogRef.value?.CANCELLED) {
    return { cancelled: true };
  }

  return { statusReason: result };
}

async function toggleConversationStatus(
  conversationId,
  status,
  snoozedUntil,
  customAttributes = null
) {
  const { cancelled, statusReason } = await resolveStatusReason(status);
  if (cancelled) return;

  const payload = {
    conversationId,
    status,
    snoozedUntil,
    statusReason,
    conversationType: props.communicationThreadMode
      ? 'communication_thread'
      : 'conversation',
  };

  if (customAttributes) {
    payload.customAttributes = customAttributes;
  }

  try {
    await store.dispatch('toggleStatus', payload);
    useAlert(t('CONVERSATION.CHANGE_STATUS'));
  } catch (error) {
    useAlert(t('CONVERSATION.CHANGE_STATUS_FAILED'));
  }
}

function handleResolveConversation(conversationId, status, snoozedUntil) {
  if (status !== wootConstants.STATUS_TYPE.RESOLVED) {
    toggleConversationStatus(conversationId, status, snoozedUntil);
    return;
  }

  // Check for required attributes before resolving
  const conversation = getConversationById.value(conversationId);
  const currentCustomAttributes = conversation?.custom_attributes || {};
  const { hasMissing, missing } = checkMissingAttributes(
    currentCustomAttributes
  );

  if (hasMissing) {
    // Pass conversation context through the modal's API
    const conversationContext = {
      id: conversationId,
      snoozedUntil,
    };
    resolveAttributesModalRef.value?.open(
      missing,
      currentCustomAttributes,
      conversationContext
    );
  } else {
    toggleConversationStatus(conversationId, status, snoozedUntil);
  }
}

function handleResolveWithAttributes({ attributes, context }) {
  if (context) {
    const existingConversation = getConversationById.value(context.id);
    const currentCustomAttributes =
      existingConversation?.custom_attributes || {};
    const mergedAttributes = { ...currentCustomAttributes, ...attributes };

    toggleConversationStatus(
      context.id,
      wootConstants.STATUS_TYPE.RESOLVED,
      context.snoozedUntil,
      mergedAttributes
    );
  }
}

function allSelectedConversationsStatus(status) {
  // A complete snapshot does not carry statuses, and some scopes (such as
  // saved folders) ignore the page status. Keep status actions available.
  if (allMatchingSelection.value) return false;
  if (!selectedConversations.value.length) return false;
  return selectedConversations.value.every(item => {
    return getConversationById.value(item)?.status === status;
  });
}

function onContextMenuToggle(state) {
  isContextMenuOpen.value = state;
}

function toggleSelectAll(check) {
  selectAllConversations(check, displayedConversationList);
}

function selectAllMatchingConversations() {
  if (!canSelectAllMatching.value || isSelectingAll.value) return;

  selectAllMatching(
    bulkSelectionFilters.value,
    props.communicationThreadMode ? 'CommunicationThread' : 'Conversation',
    bulkSelectionContextKey.value
  );
}

useEmitter('fetch_conversation_stats', () => {
  if (hasAppliedFiltersOrActiveFolders.value) return;
  store.dispatch('conversationStats/get', {
    ...conversationFilters.value,
    refreshPriority: 'realtime',
  });
});

onMounted(() => {
  store.dispatch('setChatListFilters', conversationFilters.value);
  setFiltersFromUISettings();
  normalizeConversationPipelineRouteContext();
  store.dispatch('setChatStatusFilter', activeStatus.value);
  store.dispatch('setChatSortFilter', activeSortBy.value);
  resetAndFetchData();
  if (hasActiveFolders.value) {
    store.dispatch('campaigns/get');
  }
});

const deleteConversationDialogRef = ref(null);
const deleteCommunicationThreadDialogRef = ref(null);
const selectedConversationId = ref(null);
const selectedCommunicationThread = ref(null);
const isDeletingCommunicationThreadChannels = ref(false);
const isDeletingConversation = ref(false);
const isReconcilingDeletion = ref(false);
const retryDeletionDialogRef = ref(null);
const retryDeletionKey = ref(null);
const isRetryingDeletion = ref(false);
const deletionDialogIntent = shallowRef(null);
let deletionDialogGeneration = 0;
const deletionDialogScope = () => ({
  accountId: String(route.params.accountId || currentAccountId.value || ''),
  userId: String(currentUser.value?.id || ''),
});
const isCurrentDeletionIntent = (intent, kind) => {
  const scope = deletionDialogScope();
  return (
    intent &&
    intent === deletionDialogIntent.value &&
    intent.generation === deletionDialogGeneration &&
    intent.kind === kind &&
    intent.accountId === scope.accountId &&
    intent.userId === scope.userId &&
    intent.threadMode === Boolean(props.communicationThreadMode)
  );
};
const abandonDeletionDialogs = () => {
  deletionDialogGeneration += 1;
  deletionDialogIntent.value = null;
  selectedConversationId.value = null;
  selectedCommunicationThread.value = null;
  retryDeletionKey.value = null;
  isDeletingConversation.value = false;
  isDeletingCommunicationThreadChannels.value = false;
  isRetryingDeletion.value = false;
  deleteConversationDialogRef.value?.close();
  deleteCommunicationThreadDialogRef.value?.close();
  retryDeletionDialogRef.value?.close();
};
const captureDeletionIntent = (kind, conversationIds, extra = {}) => {
  if (!conversationIds.length || !conversationIds.every(validDeletionId))
    return null;
  abandonDeletionDialogs();
  const intent = Object.freeze({
    ...deletionDialogScope(),
    kind,
    ...extra,
    threadMode: Boolean(props.communicationThreadMode),
    generation: deletionDialogGeneration,
    conversationIds: Object.freeze([...new Set(conversationIds.map(Number))]),
  });
  deletionDialogIntent.value = intent;
  return intent;
};
const deletionOperations = useMapGetter('getConversationDeletionOperations');
const deletionRevision = useMapGetter('getConversationDeletionRevision');
const pendingDeletionCount = computed(() =>
  (deletionOperations.value || []).reduce(
    (count, operation) =>
      count +
      operation.targets.filter(target => target.status === 'pending').length,
    0
  )
);
const lastDeletionOutcome = computed(() => {
  return latestDeletionOutcome(deletionOperations.value || []);
});
const unacknowledgedDeletion = computed(() =>
  (deletionOperations.value || []).find(
    operation =>
      !operation.operationId && deletionOutcome(operation) === 'pending'
  )
);
const retryDeletionIds = computed(
  () =>
    (deletionOperations.value || [])
      .find(operation => operation.requestKey === retryDeletionKey.value)
      ?.targets.map(target => target.id)
      .join(', ') || ''
);
const online = useOnline();

const reconcileDeletions = async () => {
  if (isReconcilingDeletion.value) return;
  isReconcilingDeletion.value = true;
  try {
    await store.dispatch('reconcileConversationDeletions');
  } finally {
    isReconcilingDeletion.value = false;
  }
};

watch(
  () =>
    `${route.params.accountId || currentAccountId.value || ''}:${currentUser.value?.id || ''}:${props.communicationThreadMode}`,
  () => {
    abandonDeletionDialogs();
    store.dispatch('initializeConversationDeletions');
    // Reopening a list checks the receipt; it never sends DELETE again.
    store.dispatch('reconcileConversationDeletions');
  },
  { immediate: true, flush: 'sync' }
);
watch(online, isOnline => {
  if (isOnline) reconcileDeletions();
});
watch(deletionRevision, () => {
  resetAndFetchData({ preserveAppliedFilters: true });
});

const showDeletionResult = result => {
  if (result.outcome === 'scope_changed') return;
  const key = {
    deleted: 'CONVERSATION.SUCCESS_DELETE_CONVERSATION',
    partial: 'CONVERSATION.DELETION_STATE.PARTIAL',
    failed: 'CONVERSATION.FAIL_DELETE_CONVERSATION',
    pending: 'CONVERSATION.DELETION_STATE.PENDING',
  }[result.outcome];
  useAlert(t(key));
};

const openDeletionRetry = () => {
  const operation = unacknowledgedDeletion.value;
  if (!operation) return;
  const intent = captureDeletionIntent(
    'retry',
    operation.targets.map(target => target.id),
    { requestKey: operation.requestKey }
  );
  if (!intent) return;
  retryDeletionKey.value = intent.requestKey;
  retryDeletionDialogRef.value?.open();
};
const retryDeletionRequest = async () => {
  const intent = deletionDialogIntent.value;
  if (
    !isCurrentDeletionIntent(intent, 'retry') ||
    retryDeletionKey.value !== intent.requestKey ||
    isRetryingDeletion.value
  )
    return;
  isRetryingDeletion.value = true;
  try {
    const result = await store.dispatch(
      'retryUnacknowledgedConversationDeletion',
      { requestKey: intent.requestKey, expectedScope: intent }
    );
    if (
      !isCurrentDeletionIntent(intent, 'retry') ||
      result.outcome === 'scope_changed'
    )
      return;
    retryDeletionDialogRef.value?.close();
    showDeletionResult(result);
  } catch {
    if (isCurrentDeletionIntent(intent, 'retry'))
      useAlert(t('CONVERSATION.FAIL_DELETE_CONVERSATION'));
  } finally {
    if (isCurrentDeletionIntent(intent, 'retry')) {
      isRetryingDeletion.value = false;
      deletionDialogIntent.value = null;
    }
  }
};

const selectedCommunicationThreadChannels = computed(() =>
  (selectedCommunicationThread.value?.channels || [])
    .map(channel => ({
      ...(channel || {}),
      conversation_id: Number(channel?.conversation_id),
    }))
    .filter(
      channel =>
        Number.isInteger(channel.conversation_id) && channel.conversation_id > 0
    )
);

async function deleteConversation() {
  const intent = deletionDialogIntent.value;
  if (
    !isCurrentDeletionIntent(intent, 'conversation') ||
    Number(selectedConversationId.value) !== intent.conversationIds[0] ||
    isDeletingConversation.value
  )
    return;
  const requestedRoute = route.fullPath;
  isDeletingConversation.value = true;
  try {
    const result = await store.dispatch('deleteConversation', {
      conversationId: intent.conversationIds[0],
      expectedScope: intent,
    });
    if (
      !isCurrentDeletionIntent(intent, 'conversation') ||
      result.outcome === 'scope_changed'
    )
      return;
    if (route.fullPath === requestedRoute) redirectToConversationList();
    selectedConversationId.value = null;
    deleteConversationDialogRef.value?.close();
    showDeletionResult(result);
  } catch (error) {
    if (isCurrentDeletionIntent(intent, 'conversation'))
      useAlert(t('CONVERSATION.FAIL_DELETE_CONVERSATION'));
  } finally {
    if (isCurrentDeletionIntent(intent, 'conversation')) {
      isDeletingConversation.value = false;
      deletionDialogIntent.value = null;
    }
  }
}

async function deleteCommunicationThreadConversations(conversationIds) {
  const intent = deletionDialogIntent.value;
  if (
    !isCurrentDeletionIntent(intent, 'communication_thread') ||
    !selectedCommunicationThread.value?.id ||
    !Array.isArray(conversationIds) ||
    !conversationIds.length ||
    !conversationIds.every(validDeletionId) ||
    conversationIds.some(id => !intent.conversationIds.includes(Number(id))) ||
    isDeletingCommunicationThreadChannels.value
  )
    return;
  const requestedRoute = route.fullPath;

  const selectedIdSet = new Set(
    conversationIds.map(conversationId => String(conversationId))
  );
  const remainingChannelCount =
    selectedCommunicationThreadChannels.value.filter(
      channel => !selectedIdSet.has(String(channel.conversation_id))
    ).length;

  isDeletingCommunicationThreadChannels.value = true;
  try {
    const result = await store.dispatch(
      'deleteCommunicationThreadConversations',
      {
        threadId: intent.threadId,
        conversationIds,
        expectedScope: intent,
      }
    );
    if (
      !isCurrentDeletionIntent(intent, 'communication_thread') ||
      result.outcome === 'scope_changed'
    )
      return;
    if (!remainingChannelCount && route.fullPath === requestedRoute) {
      redirectToConversationList();
    }
    selectedCommunicationThread.value = null;
    deleteCommunicationThreadDialogRef.value?.close();
    showDeletionResult(result);
  } catch (error) {
    if (isCurrentDeletionIntent(intent, 'communication_thread'))
      useAlert(t('CONVERSATION.FAIL_DELETE_CONVERSATION'));
  } finally {
    if (isCurrentDeletionIntent(intent, 'communication_thread')) {
      isDeletingCommunicationThreadChannels.value = false;
      deletionDialogIntent.value = null;
    }
  }
}

const openCommunicationThreadDeleteDialog = async communicationThread => {
  if (!validDeletionId(communicationThread.id)) return;
  const channels = (communicationThread.channels || []).filter(channel =>
    validDeletionId(channel?.conversation_id)
  );
  const intent = captureDeletionIntent(
    'communication_thread',
    channels.map(channel => channel.conversation_id),
    { threadId: Number(communicationThread.id) }
  );
  if (!intent) return;
  selectedCommunicationThread.value = {
    id: intent.threadId,
    channels: channels.map(channel => ({ ...channel })),
  };
  await loadCommunicationThreadDeleteDialog();
  if (!isCurrentDeletionIntent(intent, 'communication_thread')) return;
  await nextTick();
  if (!isCurrentDeletionIntent(intent, 'communication_thread')) return;
  deleteCommunicationThreadDialogRef.value?.open();
};

const handleDelete = async conversationId => {
  if (props.communicationThreadMode) {
    const communicationThread = getConversationById.value(
      conversationId,
      'communication_thread'
    );
    if (communicationThread?.is_communication_thread) {
      await openCommunicationThreadDeleteDialog(communicationThread);
      return;
    }
  }

  const intent = captureDeletionIntent('conversation', [conversationId]);
  if (!intent) return;
  selectedConversationId.value = intent.conversationIds[0];
  deleteConversationDialogRef.value.open();
};

provide('selectConversation', selectConversation);
provide('deSelectConversation', deSelectConversation);
provide('assignAgent', handleAssignAgent);
provide('assignTeam', handleAssignTeam);
provide('assignLabels', handleAssignLabels);
provide('removeLabels', handleRemoveLabels);
provide('updateConversationStatus', handleResolveConversation);
provide('toggleContextMenu', onContextMenuToggle);
provide('markAsUnread', markAsUnread);
provide('markAsRead', markAsRead);
provide('assignPriority', assignPriority);
provide('isConversationSelected', isConversationSelected);
provide('deleteConversation', handleDelete);

// Registered before the scope watchers below so the context sort order is in
// place before they refetch the list for the new context.
watch(currentListContextKey, () => {
  const { order_by: orderBy } = conversationListContextState(
    uiSettings.value,
    currentListContextKey.value
  );
  if (orderBy === activeSortBy.value) return;

  activeSortBy.value = orderBy;
  store.dispatch('setChatSortFilter', orderBy);
});

watch(activeTeam, () => {
  clearLocalSearch();
  resetAndFetchData();
});

watch(
  () => routeTargetKey(),
  (newTargetKey, oldTargetKey) => {
    if (
      newTargetKey === oldTargetKey ||
      newTargetKey === expectedRouteTargetKey
    ) {
      return;
    }

    const pendingTarget = [...pendingStatusRouteSyncs.values()].some(
      sync => sync.targetKey === newTargetKey
    );
    if (pendingTarget) return;

    latestStatusRouteIntent = routeConversationStatus.value;
    expectedRouteTargetKey = newTargetKey;
    filterApplicationGeneration += 1;
    store.dispatch('invalidateConversationListRequests');
  }
);

watch(routeConversationStatus, (newStatus, oldStatus) => {
  if (newStatus === oldStatus) {
    return;
  }

  activeStatus.value = newStatus;
  store.dispatch('setChatStatusFilter', newStatus);
  persistConversationListContext({ status: newStatus });

  const matchingSyncGeneration = [...pendingStatusRouteSyncs.entries()].find(
    ([, sync]) =>
      sync.status === newStatus &&
      sync.applicationGeneration === filterApplicationGeneration
  )?.[0];
  if (matchingSyncGeneration !== undefined) {
    pendingStatusRouteSyncs.delete(matchingSyncGeneration);
    return;
  }

  const hasObsoleteStatusSync = [...pendingStatusRouteSyncs.values()].some(
    sync =>
      sync.status === newStatus &&
      sync.applicationGeneration < filterApplicationGeneration
  );
  if (hasObsoleteStatusSync && newStatus !== latestStatusRouteIntent) {
    return;
  }

  latestStatusRouteIntent = newStatus;
  filterApplicationGeneration += 1;
  clearLocalSearch();
  resetAndFetchData({
    preserveAppliedFilters: hasAppliedFilters.value,
    status: newStatus,
  });
});

watch(
  [routeConversationAssigneeType, activeAwaitingReplyOnly],
  ([newAssigneeType, newAwaiting], [oldAssigneeType, oldAwaiting]) => {
    if (newAssigneeType === oldAssigneeType && newAwaiting === oldAwaiting) {
      return;
    }

    activeAssigneeTab.value = newAssigneeType;
    clearLocalSearch();
    resetAndFetchData();
  }
);

watch(
  computed(() => props.conversationInbox),
  () => {
    clearLocalSearch();
    resetAndFetchData();
  }
);
watch(
  computed(() => props.label),
  () => {
    clearLocalSearch();
    resetAndFetchData();
  }
);
watch(
  computed(() => props.conversationType),
  () => {
    clearLocalSearch();
    resetAndFetchData();
  }
);
watch(
  computed(() => props.communicationThreadMode),
  () => {
    clearLocalSearch();
    resetAndFetchData();
  }
);

watch([activeCrmPipelineId, activeCrmStageId], () => {
  normalizeConversationPipelineRouteContext();
  clearLocalSearch();
  resetAndFetchData();
});

// Re-check the pipeline filter once pipelines arrive or an administrator
// changes the visible pipeline and stages.
watch(
  [
    () => crmReferencesStore.pipelines,
    () =>
      currentAccountSettings.value
        ?.dashboard_conversation_sidebar_pipeline_visibility,
  ],
  () => {
    if (crmReferencesStore.pipelines.length) {
      normalizeConversationPipelineRouteContext();
    }
  }
);

watch(activeAppointmentStatusFilter, () => {
  clearLocalSearch();
  resetAndFetchData();
});

watch([activeLabelsScope, activeTeamScope], () => {
  clearLocalSearch();
  resetAndFetchData();
});

watch(activeUnreadOnly, () => {
  clearLocalSearch();
  resetAndFetchData();
});

watch(
  [activeWaitingForCallbackOnly, activeCallsOnly],
  ([newMissed, newCalls], [oldMissed, oldCalls]) => {
    if (newMissed === oldMissed && newCalls === oldCalls) {
      return;
    }

    clearLocalSearch();
    resetAndFetchData();
  }
);

watch(activeFolder, (newVal, oldVal) => {
  if (newVal !== oldVal) {
    store.dispatch('customViews/setActiveConversationFolder', newVal || null);
  }
  clearLocalSearch();
  resetAndFetchData();
});

watch(chatLists, () => {
  chatsOnView.value = conversationList.value;
});

watch(conversationFilters, (newVal, oldVal) => {
  if (newVal !== oldVal) {
    store.dispatch('updateChatListFilters', newVal);
  }
});

watch(bulkSelectionContextKey, contextKey => setSelectionContext(contextKey), {
  immediate: true,
});
</script>

<template>
  <div
    class="flex flex-col flex-shrink-0 conversations-list-wrap bg-n-surface-1"
    :class="[
      { hidden: !showConversationList },
      isOnExpandedLayout ? 'basis-full' : 'w-[320px] 2xl:w-[392px]',
    ]"
  >
    <slot />
    <ChatListHeader
      v-model:local-search-query="localSearchQuery"
      :page-title="pageTitle"
      :has-applied-filters="hasAppliedFilters"
      :has-active-folders="hasActiveFolders"
      :is-on-expanded-layout="isOnExpandedLayout"
      :is-filter-open="showAdvancedFilters"
      :active-unread-only="activeUnreadOnly"
      :active-awaiting-reply-only="activeAwaitingReplyOnly"
      :awaiting-reply-count="awaitingReplyCount"
      :show-awaiting-reply-action="showAwaitingReplyAction"
      :active-calls-stream="isCallsSegment"
      :missed-calls-count="missedCallsCount"
      :show-calls-action="showCallsSegmentOption"
      :active-status="activeStatus"
      :active-assignee-tab="activeAssigneeTab"
      :active-sort-by="activeSortBy"
      :show-status-filter="showStatusFilter"
      :show-ai-status="showAiStatus"
      :show-assignee-filter="showAssigneeFilter"
      :email-sync-inbox-id="emailSyncInboxId"
      :search-placeholder="headerSearchPlaceholder"
      @add-folders="onClickOpenAddFoldersModal"
      @delete-folders="onClickOpenDeleteFoldersModal"
      @filters-modal="onToggleAdvanceFiltersModal"
      @reset-filters="resetConversationFilters"
      @basic-filter-change="onBasicFilterChange"
      @status-filter-change="updateConversationStatusQuery"
      @assignee-filter-change="updateConversationAssigneeQuery"
      @toggle-awaiting-reply="toggleAwaitingReply"
      @toggle-calls="toggleCallsStream"
    >
      <template #search-count>
        <ChatListCount
          inline
          :conversation-count="headerSearchCount"
          :is-list-loading="headerSearchCountLoading"
          :is-search-result="hasLocalSearch"
          :is-filtered="isConversationListFiltered"
          :is-count-approximate="
            !isCallsSegment && isServerSearch && isServerSearchCapped
          "
          @clear-search="clearLocalSearch"
        />
      </template>
    </ChatListHeader>

    <!-- Calls sub-filter pills: All | Missed (only while Calls Event Journal is active) -->
    <div
      v-if="isCallsSegment"
      data-testid="calls-subfilter-tabs"
      class="flex items-center gap-1.5 border-b border-n-weak px-3 py-1.5"
    >
      <button
        type="button"
        data-testid="calls-subfilter-all"
        :aria-pressed="!activeWaitingForCallbackOnly"
        class="inline-flex h-6 items-center gap-1 rounded-full px-2.5 text-xs font-medium whitespace-nowrap transition-all duration-150 ease-out active:scale-[0.97]"
        :class="
          !activeWaitingForCallbackOnly
            ? 'bg-n-brand/[0.12] text-n-brand'
            : 'bg-n-alpha-2 text-n-slate-11 hover:bg-n-alpha-3 hover:text-n-slate-12'
        "
        @click="setCallsSubfilter('all')"
      >
        {{ $t('CHAT_LIST.SEGMENT_TABS.CALLS_ALL') }}
      </button>
      <button
        type="button"
        data-testid="calls-subfilter-missed"
        :aria-pressed="activeWaitingForCallbackOnly"
        class="inline-flex h-6 items-center gap-1 rounded-full px-2.5 text-xs font-medium whitespace-nowrap transition-all duration-150 ease-out active:scale-[0.97]"
        :class="
          activeWaitingForCallbackOnly
            ? 'bg-n-ruby-3 text-n-ruby-11'
            : 'bg-n-alpha-2 text-n-slate-11 hover:bg-n-alpha-3 hover:text-n-slate-12'
        "
        @click="setCallsSubfilter('missed')"
      >
        <span>{{ $t('CHAT_LIST.SEGMENT_TABS.CALLS_MISSED') }}</span>
        <span
          v-if="missedCallsCount > 0"
          data-testid="calls-subfilter-missed-count"
          class="text-[10px] font-semibold tabular-nums opacity-85"
        >
          {{ missedCallsCount }}
        </span>
      </button>
    </div>

    <div
      v-if="
        pendingDeletionCount ||
        ['partial', 'failed'].includes(lastDeletionOutcome)
      "
      data-test="conversation-deletion-state"
      class="flex items-center justify-between gap-3 border-b border-n-weak bg-n-amber-2 px-4 py-2 text-xs text-n-slate-12"
      role="status"
    >
      <span v-if="pendingDeletionCount">
        {{
          $t('CONVERSATION.DELETION_STATE.PENDING_COUNT', {
            count: pendingDeletionCount,
          })
        }}
      </span>
      <span v-else>
        {{
          $t(
            lastDeletionOutcome === 'partial'
              ? 'CONVERSATION.DELETION_STATE.PARTIAL'
              : 'CONVERSATION.FAIL_DELETE_CONVERSATION'
          )
        }}
      </span>
      <button
        v-if="pendingDeletionCount"
        type="button"
        :disabled="isReconcilingDeletion"
        class="shrink-0 font-medium text-n-brand hover:underline disabled:opacity-50"
        @click="reconcileDeletions"
      >
        {{ $t('CONVERSATION.DELETION_STATE.CHECK') }}
      </button>
      <button
        v-if="unacknowledgedDeletion"
        type="button"
        class="shrink-0 font-medium text-n-brand hover:underline"
        @click="openDeletionRetry"
      >
        {{ $t('CONVERSATION.DELETION_STATE.RETRY') }}
      </button>
    </div>

    <div
      v-if="crmReferenceLoadFailed"
      data-test="crm-pipelines-load-error"
      class="flex items-center justify-between gap-3 border-b border-n-weak bg-n-amber-2 px-4 py-2 text-xs text-n-slate-12"
    >
      <span>{{ $t('CRM.DEALS.PIPELINES_LOAD_ERROR') }}</span>
      <button
        type="button"
        class="shrink-0 font-medium text-n-brand hover:underline"
        @click="normalizeConversationPipelineRouteContext"
      >
        {{ $t('CRM.DEALS.RETRY_LOAD') }}
      </button>
    </div>

    <TeleportWithDirection
      v-if="showAddFoldersModal"
      to="#saveFilterTeleportTarget"
    >
      <SaveCustomView
        v-model="appliedFilter"
        :custom-views-query="foldersQuery"
        :open-last-saved-item="openLastSavedItemInFolder"
        @close="onCloseAddFoldersModal"
      />
    </TeleportWithDirection>

    <DeleteCustomViews
      v-if="showDeleteFoldersModal"
      v-model:show="showDeleteFoldersModal"
      :active-custom-view="activeFolder"
      :custom-views-id="foldersId"
      :open-last-item-after-delete="openLastItemAfterDeleteInFolder"
      @close="onCloseDeleteFoldersModal"
    />

    <p
      v-if="
        !isCallsSegment &&
        !chatListLoading &&
        !chatListLoadingError &&
        !conversationList.length &&
        !hasLocalSearch
      "
      class="flex overflow-auto justify-center items-center p-4"
    >
      {{ $t('CHAT_LIST.LIST.404') }}
    </p>
    <ConversationBulkActions
      v-if="!isCallsSegment && selectedCount > 0"
      :selected-count="selectedCount"
      :selection-version="selectionVersion"
      :selection-context-key="bulkSelectionContextKey"
      :all-conversations-selected="allConversationsSelected"
      :selectable-conversations-count="
        isServerSearch ? serverSearchTotal : totalConversationCount
      "
      :is-search-capped="
        isServerSearch && isServerSearchCapped && !!allMatchingSelection
      "
      :selected-inboxes="uniqueInboxes"
      :can-select-all-matching="canSelectAllMatching"
      :is-selecting-all="isSelectingAll"
      :show-open-action="allSelectedConversationsStatus('open')"
      :show-resolved-action="allSelectedConversationsStatus('resolved')"
      :show-snoozed-action="allSelectedConversationsStatus('snoozed')"
      @select-all-conversations="toggleSelectAll"
      @select-all-matching="selectAllMatchingConversations"
      @assign-agent="handleAssignAgent"
      @update-conversations="
        (status, snoozedUntil, statusReason) =>
          onUpdateConversations(
            status,
            snoozedUntil,
            communicationThreadMode,
            statusReason
          )
      "
      @assign-labels="handleAssignLabels"
      @assign-team="handleAssignTeam"
      @mark-read="() => onMarkConversationsRead(communicationThreadMode)"
    />

    <div
      v-if="isCallsSegment"
      data-testid="calls-journal-list"
      class="flex-1 min-h-0 overflow-y-auto conversations-list onelink-scrollbar"
    >
      <template v-if="callsJournalItems.length">
        <CallJournalItem
          v-for="call in callsJournalItems"
          :key="call.id"
          :call="call"
          :is-active="isCallJournalItemActive(call)"
          @select="openCallFromJournal"
        />
      </template>
      <p
        v-else-if="!callsJournalLoading && !callsJournalError"
        data-testid="calls-journal-empty"
        class="flex justify-center items-center p-6 text-center text-sm text-n-slate-11"
      >
        {{ callsJournalEmptyText }}
      </p>
      <div v-if="callsJournalLoading" class="flex justify-center my-4">
        <Spinner class="text-n-brand" />
      </div>
      <div
        v-else-if="callsJournalError"
        data-testid="calls-journal-error"
        class="flex flex-col items-center justify-center gap-2 p-4 text-center text-xs text-n-slate-11"
      >
        <span>{{ $t('CHAT_LIST.CALL_JOURNAL.LOAD_ERROR') }}</span>
        <button
          type="button"
          class="rounded-md bg-n-alpha-2 px-2.5 py-1 font-medium text-n-slate-12 hover:bg-n-alpha-3"
          @click="
            fetchCallsJournal(
              callsJournalFailedRequest || { page: 1, append: false }
            )
          "
        >
          {{ $t('CHAT_LIST.CALL_JOURNAL.RETRY') }}
        </button>
      </div>
      <IntersectionObserver
        v-else-if="callsJournalHasMore"
        :options="intersectionObserverOptions"
        @observed="loadMoreCallsJournal"
      />
    </div>
    <div
      v-else
      ref="conversationListRef"
      class="flex-1 min-h-0 overflow-y-auto conversations-list onelink-scrollbar"
      :class="{ '!overflow-hidden': isContextMenuOpen }"
    >
      <Virtualizer
        v-if="displayedConversationList.length"
        ref="virtualListRef"
        v-slot="{ item, index }"
        :data="displayedConversationList"
      >
        <ConversationItem
          :source="item"
          :label="label"
          :team-id="teamId"
          :folders-id="foldersId"
          :conversation-type="conversationType"
          :active-status="activeStatus"
          :active-assignee-type="activeAssigneeTab"
          :communication-thread-mode="communicationThreadMode"
          :show-assignee="showAssigneeInConversationCard"
          :data-index="index"
          @select-conversation="selectConversation"
          @de-select-conversation="deSelectConversation"
        />
      </Virtualizer>
      <p
        v-else-if="!isListLoading && !hasListLoadingError && hasLocalSearch"
        class="flex overflow-auto justify-center items-center p-4 text-center text-n-slate-11"
      >
        {{ $t('CHAT_LIST.LOCAL_SEARCH.EMPTY') }}
      </p>
      <p
        v-if="isServerSearch && isServerSearchPartial && !isListLoading"
        data-test="search-partial"
        class="p-4 text-center text-xs text-n-amber-11"
      >
        {{ $t('CHAT_LIST.LOCAL_SEARCH.PARTIAL') }}
      </p>
      <div v-if="isListLoading" class="flex justify-center my-4">
        <Spinner class="text-n-brand" />
      </div>
      <ConversationListLoadError
        v-else-if="hasListLoadingError"
        @retry="loadMoreConversations({ retry: true })"
      />
      <p
        v-else-if="showEndOfListMessage"
        class="p-4 text-center text-n-slate-11"
      >
        {{ $t('CHAT_LIST.EOF') }}
      </p>
      <IntersectionObserver
        v-else
        :options="intersectionObserverOptions"
        @observed="loadMoreConversations"
      />
    </div>
    <Dialog
      ref="deleteConversationDialogRef"
      type="alert"
      :title="
        $t('CONVERSATION.DELETE_CONVERSATION.TITLE', {
          conversationId: selectedConversationId,
        })
      "
      :description="$t('CONVERSATION.DELETE_CONVERSATION.DESCRIPTION')"
      :confirm-button-label="$t('CONVERSATION.DELETE_CONVERSATION.CONFIRM')"
      :is-loading="isDeletingConversation"
      @confirm="deleteConversation"
      @close="selectedConversationId = null"
    />
    <Dialog
      ref="retryDeletionDialogRef"
      type="alert"
      :title="$t('CONVERSATION.DELETION_STATE.RETRY_TITLE')"
      :description="
        $t('CONVERSATION.DELETION_STATE.RETRY_DESCRIPTION', {
          ids: retryDeletionIds,
        })
      "
      :confirm-button-label="$t('CONVERSATION.DELETION_STATE.RETRY')"
      :is-loading="isRetryingDeletion"
      @confirm="retryDeletionRequest"
      @close="retryDeletionKey = null"
    />
    <CommunicationThreadDeleteDialog
      ref="deleteCommunicationThreadDialogRef"
      :thread-id="selectedCommunicationThread?.id"
      :channels="selectedCommunicationThreadChannels"
      :is-loading="isDeletingCommunicationThreadChannels"
      @confirm="deleteCommunicationThreadConversations"
      @close="selectedCommunicationThread = null"
    />
    <TeleportWithDirection
      v-if="showAdvancedFilters"
      to="#conversationFilterTeleportTarget"
    >
      <ConversationFilter
        v-model="appliedFilter"
        :folder-name="activeFolderName"
        :is-folder-view="hasActiveFolders"
        @apply-filter="onApplyFilter"
        @update-folder="onUpdateSavedFilter"
        @close="closeAdvanceFiltersModal"
      />
    </TeleportWithDirection>
    <ConversationResolveAttributesModal
      ref="resolveAttributesModalRef"
      @submit="handleResolveWithAttributes"
    />
    <ConversationStatusReasonDialog ref="statusReasonDialogRef" />
  </div>
</template>

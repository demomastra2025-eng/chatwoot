<script setup>
import {
  computed,
  onMounted,
  onBeforeUnmount,
  reactive,
  ref,
  unref,
  watch,
} from 'vue';
import { useRoute, useRouter } from 'vue-router';
import { useI18n } from 'vue-i18n';
import { useAlert } from 'dashboard/composables';
import { useMapGetter, useStore } from 'dashboard/composables/store';
import { usePolicy } from 'dashboard/composables/usePolicy';
import { usePromptInspectorAccess } from 'dashboard/composables/captain/usePromptInspectorAccess';
import { useEngineerMode } from 'dashboard/composables/captain/useEngineerMode';
import { FEATURE_FLAGS } from 'dashboard/featureFlags';
import CaptainWorkspaceAPI from 'dashboard/api/captain/workspace';

import Banner from 'dashboard/components-next/banner/Banner.vue';
import PageLayout from 'dashboard/components-next/captain/PageLayout.vue';
import CaptainPaywall from 'dashboard/components-next/captain/pageComponents/Paywall.vue';
import { DsStatGroup } from 'dashboard/components-next/ds';
import AgentReadiness from 'dashboard/components-next/captain/agent/AgentReadiness.vue';
import WorkspaceProfileHeader from 'dashboard/components-next/captain/workspace/WorkspaceProfileHeader.vue';
import WorkspaceCommandCenter from 'dashboard/components-next/captain/workspace/WorkspaceCommandCenter.vue';
import WorkspaceSummaryCard from 'dashboard/components-next/captain/workspace/WorkspaceSummaryCard.vue';
import WorkspaceReplyScheduleCard from 'dashboard/components-next/captain/workspace/WorkspaceReplyScheduleCard.vue';
import WorkspaceChannelsCard from 'dashboard/components-next/captain/workspace/WorkspaceChannelsCard.vue';
import { workspaceSwitchOffWarnings } from 'dashboard/components-next/captain/workspace/workspaceSwitchOff';
import AgentGalleryCard from 'dashboard/components-next/captain/agent/AgentGalleryCard.vue';
import AgentNewTile from 'dashboard/components-next/captain/agent/AgentNewTile.vue';
import AgentSwitchOffDialog from 'dashboard/components-next/captain/agent/AgentSwitchOffDialog.vue';
import CreateAgentDialog from 'dashboard/components-next/captain/agent/CreateAgentDialog.vue';
import { useAgentActiveToggle } from 'dashboard/components-next/captain/agent/useAgentActiveToggle';
import {
  enabledAgentsCount,
  isAgentActive,
  switchOffWarnings,
} from 'dashboard/components-next/captain/agent/agentSwitchOff';
import {
  computeShadowAccuracyPercent,
  extractShadowCounts,
  formatAccuracyPercent,
} from 'dashboard/components-next/captain/agent/shadowAccuracy';

const { t, locale } = useI18n();
// The clinic's unified AI agent overview: profile and master switch, four
// business figures from one read, and reply schedule controls. Internal roles
// are hidden from client UI and accessible only via the SuperAdmin query guard.
const route = useRoute();
const router = useRouter();
const store = useStore();
const { checkPermissions, shouldShowPaywall } = usePolicy();
const { setActive, isToggling } = useAgentActiveToggle();
const { canInspectPrompts } = usePromptInspectorAccess();
const { isEngineerMode } = useEngineerMode({
  canInspectPrompts,
  route,
});

const createDialogRef = ref(null);
const createDialogAccountId = ref(null);
const switchOffDialogRef = ref(null);
const hasLoaded = ref(false);
// What the switch-off confirmation will do when it is confirmed.
const pendingSwitchOff = ref(null);
const switchOffText = ref('');
const switchOffTitle = ref('');

const summary = ref(null);
const isSummaryLoading = ref(false);
const hasLoadedSummary = ref(false);
const summaryFailed = ref(false);

const masterTogglingByAccount = reactive({});
const togglingTargetByAccount = reactive({});
const transitionByAccount = reactive({});
const savingNameByAccount = reactive({});
const avatarBusyByAccount = reactive({});

const readiness = ref({});
const uiFlags = useMapGetter('captainAssistants/getUIFlags');
const assistants = useMapGetter('captainAssistants/getRecords');
const inboxes = useMapGetter('inboxes/getInboxes');

const accountId = computed(() => route.params.accountId);
const isAdmin = computed(() => checkPermissions(['administrator']));
const canCreate = computed(() => isAdmin.value && canInspectPrompts.value);
const isPaywalled = computed(() => shouldShowPaywall(FEATURE_FLAGS.CAPTAIN));

const adjustAccountCounter = (counterMap, targetAccountId, delta) => {
  const key = String(targetAccountId ?? '');
  const next = Math.max(0, (counterMap[key] || 0) + delta);
  if (next > 0) {
    counterMap[key] = next;
  } else {
    delete counterMap[key];
  }
};

const isMasterToggling = computed(() =>
  Boolean(masterTogglingByAccount[String(accountId.value ?? '')])
);
const currentTogglingTarget = computed(() => {
  const key = String(accountId.value ?? '');
  return key in togglingTargetByAccount ? togglingTargetByAccount[key] : null;
});
const currentTransition = computed(
  () => transitionByAccount[String(accountId.value ?? '')] || null
);
const isSavingName = computed(() =>
  Boolean(savingNameByAccount[String(accountId.value ?? '')])
);
const isAvatarBusy = computed(() =>
  Boolean(avatarBusyByAccount[String(accountId.value ?? '')])
);

const isSameAccount = targetAccountId =>
  String(accountId.value ?? '') === String(targetAccountId ?? '');

const resolveTargetAccountId = explicitAccountId =>
  typeof explicitAccountId === 'string' || typeof explicitAccountId === 'number'
    ? explicitAccountId
    : accountId.value;

const agents = computed(() =>
  [...(assistants.value || [])].sort((first, second) => {
    const firstActive = isAgentActive(first);
    const secondActive = isAgentActive(second);
    if (firstActive !== secondActive) return firstActive ? -1 : 1;

    return String(first.name || '').localeCompare(
      String(second.name || ''),
      undefined,
      { sensitivity: 'base' }
    );
  })
);

const readinessStats = computed(() => {
  const rows = agents.value
    .map(agent => readiness.value[agent.id])
    .filter(Boolean);
  const totalDialogs = rows.reduce(
    (sum, row) => sum + Number(row.evaluated || 0),
    0
  );
  const uncertain = rows.reduce(
    (sum, row) => sum + extractShadowCounts(row).uncertain,
    0
  );
  const accuracy = computeShadowAccuracyPercent(rows);
  const accuracyNote =
    uncertain > 0
      ? t('CAPTAIN.READINESS.UNCERTAIN_EXCLUDED', { count: uncertain })
      : undefined;
  return [
    {
      label: t('CAPTAIN.READINESS.ACCOUNT_ACCURACY'),
      value: formatAccuracyPercent(accuracy, unref(locale)),
      note: accuracyNote,
    },
    { label: t('CAPTAIN.READINESS.ACCOUNT_STUDIED'), value: totalDialogs },
  ];
});

const enabledCount = computed(() => enabledAgentsCount(agents.value));
const hasAgents = computed(() => agents.value.length > 0);

// The single workspace AI state stays consistent with both external roles and
// any legacy account-level routing.ai_enabled flag.
const isRoutingAiEnabled = computed(
  () => summary.value?.routing_ai_enabled !== false
);
const isWorkspaceActive = computed(
  () =>
    isRoutingAiEnabled.value &&
    (hasAgents.value ? enabledCount.value > 0 : summary.value?.active === true)
);

const profile = computed(() => summary.value?.profile || {});
const pauseReason = computed(() => summary.value?.pause?.reason || '');
const liveReplyTimeModeByAccount = reactive({});
const replyTimeMode = computed(() => {
  const key = String(accountId.value ?? '');
  return (
    liveReplyTimeModeByAccount[key] ||
    summary.value?.reply_time_mode ||
    'always'
  );
});
const handleReplyModeChanged = nextMode => {
  if (!nextMode) return;
  liveReplyTimeModeByAccount[String(accountId.value ?? '')] = nextMode;
};
const handleReplyModeSaved = nextMode => {
  if (!nextMode) return;
  liveReplyTimeModeByAccount[String(accountId.value ?? '')] = nextMode;
  if (!summary.value) return;
  summary.value = {
    ...summary.value,
    reply_time_mode: nextMode,
  };
};
const liveConnectedChannelsByAccount = reactive({});
const connectedChannelsCount = computed(() => {
  const key = String(accountId.value ?? '');
  return key in liveConnectedChannelsByAccount
    ? liveConnectedChannelsByAccount[key]
    : null;
});
const analyticsRoute = computed(() => ({
  name: 'bot_reports',
  params: { accountId: accountId.value },
}));

const rolloutByAgent = computed(() =>
  Object.fromEntries(
    (summary.value?.rollouts || []).map(row => [row.assistant_id, row])
  )
);
const statusLine = agent => {
  const row = rolloutByAgent.value[agent.id];
  if (!row) return '';
  return t('CAPTAIN.WORKSPACE.ENGINEER.STATUS_LINE', {
    stage: row.percentage,
    accuracy: row.accuracy,
    critical: row.open_critical,
  });
};

const isFetchingList = computed(
  () =>
    !hasAgents.value &&
    (Boolean(uiFlags.value?.fetchingList) || !hasLoaded.value)
);

// ---- Loading & sequence reconciliation -----------------------------------
let summaryRequestSeq = 0;
let activeLoadSeq = 0;
let activeAgentsLoadSeq = 0;

onBeforeUnmount(() => {
  activeLoadSeq += 1;
  activeAgentsLoadSeq += 1;
});
const appliedSummarySeqByAccount = new Map();
const writeOverlapByAccount = new Map();

const nextSummarySeq = () => {
  summaryRequestSeq += 1;
  return summaryRequestSeq;
};

const canApplySummary = (targetAccountId, seq) => {
  const key = String(targetAccountId ?? '');
  return (
    isSameAccount(targetAccountId) &&
    seq >= (appliedSummarySeqByAccount.get(key) || 0)
  );
};

const applySummaryForAccount = (targetAccountId, seq, data) => {
  const key = String(targetAccountId ?? '');
  appliedSummarySeqByAccount.set(key, seq);
  if (data?.reply_time_mode) {
    liveReplyTimeModeByAccount[key] = data.reply_time_mode;
  } else {
    delete liveReplyTimeModeByAccount[key];
  }
  summary.value = data;
  summaryFailed.value = false;
};

const getWriteOverlapState = key => {
  let state = writeOverlapByAccount.get(key);
  if (!state) {
    state = { count: 0, hadOverlap: false, refreshRoles: false };
    writeOverlapByAccount.set(key, state);
  }
  return state;
};

const loadSummary = async explicitAccountId => {
  const targetAccountId = resolveTargetAccountId(explicitAccountId);
  const seq = nextSummarySeq();
  activeLoadSeq += 1;
  const loadSeq = activeLoadSeq;
  isSummaryLoading.value = true;
  summaryFailed.value = false;
  try {
    const { data } =
      targetAccountId !== undefined &&
      targetAccountId !== null &&
      targetAccountId !== ''
        ? await CaptainWorkspaceAPI.summary(targetAccountId)
        : await CaptainWorkspaceAPI.summary();
    if (!canApplySummary(targetAccountId, seq)) return;
    applySummaryForAccount(targetAccountId, seq, data);
  } catch {
    if (loadSeq === activeLoadSeq && isSameAccount(targetAccountId)) {
      summaryFailed.value = true;
    }
  } finally {
    if (loadSeq === activeLoadSeq) {
      isSummaryLoading.value = false;
      if (isSameAccount(targetAccountId)) {
        hasLoadedSummary.value = true;
      }
    }
  }
};

const loadAgents = async explicitAccountId => {
  const targetAccountId = resolveTargetAccountId(explicitAccountId);
  activeAgentsLoadSeq += 1;
  const loadSeq = activeAgentsLoadSeq;
  try {
    await store.dispatch('captainAssistants/get');
  } catch {
    // The page shows what is already in the store; the next visit retries.
  } finally {
    if (loadSeq === activeAgentsLoadSeq && isSameAccount(targetAccountId)) {
      hasLoaded.value = true;
    }
  }
};

const refreshAgentsSilently = async targetAccountId => {
  if (!isSameAccount(targetAccountId)) return;
  try {
    await store.dispatch('captainAssistants/get');
  } catch {
    // Keep the current role list if the follow-up read fails.
  }
};

const refreshSummarySilently = async targetAccountId => {
  if (
    targetAccountId === undefined ||
    targetAccountId === null ||
    targetAccountId === ''
  ) {
    return;
  }
  const seq = nextSummarySeq();
  try {
    const { data } = await CaptainWorkspaceAPI.summary(targetAccountId);
    if (canApplySummary(targetAccountId, seq)) {
      applySummaryForAccount(targetAccountId, seq, data);
    }
  } catch {
    // Keep the last confirmed summary if the follow-up read fails.
  }
};

const handleChannelsChanged = payload => {
  if (typeof payload?.connectedCount !== 'number') return;
  liveConnectedChannelsByAccount[String(accountId.value ?? '')] =
    payload.connectedCount;
};
const handleChannelsSaved = payload => {
  if (typeof payload?.connectedCount === 'number') {
    liveConnectedChannelsByAccount[String(accountId.value ?? '')] =
      payload.connectedCount;
  }
  refreshSummarySilently(accountId.value);
};

const resetOverviewForAccountSwitch = prevId => {
  if (prevId !== undefined && prevId !== null && prevId !== '') {
    delete transitionByAccount[String(prevId)];
    delete liveReplyTimeModeByAccount[String(prevId)];
    delete liveConnectedChannelsByAccount[String(prevId)];
  }
  summary.value = null;
  readiness.value = {};
  summaryFailed.value = false;
  isSummaryLoading.value = false;
  hasLoaded.value = false;
  hasLoadedSummary.value = false;
  pendingSwitchOff.value = null;
  switchOffText.value = '';
  switchOffTitle.value = '';
  switchOffDialogRef.value?.close?.();
  createDialogRef.value?.reset?.();
  createDialogRef.value?.dialogRef?.close?.();
};

watch(accountId, (nextId, prevId) => {
  if (
    nextId === undefined ||
    nextId === null ||
    nextId === '' ||
    String(nextId) === String(prevId)
  ) {
    return;
  }
  resetOverviewForAccountSwitch(prevId);
  if (isPaywalled.value) {
    hasLoaded.value = true;
    hasLoadedSummary.value = true;
    return;
  }
  loadAgents(nextId);
  loadSummary(nextId);
});

onMounted(() => {
  if (isPaywalled.value) {
    hasLoaded.value = true;
    hasLoadedSummary.value = true;
    return;
  }
  loadAgents();
  loadSummary();
});

// ---- Switch-off confirmation ---------------------------------------------
const askSwitchOff = (text, action, title = '') => {
  switchOffText.value = text;
  switchOffTitle.value = title;
  pendingSwitchOff.value = action;
  switchOffDialogRef.value?.open();
};

const confirmSwitchOff = async () => {
  const action = pendingSwitchOff.value;
  pendingSwitchOff.value = null;
  if (action) await action();
};

// ---- Workspace mutations (master switch, name, avatar) -------------------
const runWorkspaceWrite = async ({
  targetAccountId = accountId.value,
  touchesRoles = false,
  request,
  onApplied,
  onError,
}) => {
  const key = String(targetAccountId ?? '');
  const seq = nextSummarySeq();
  const overlapState = getWriteOverlapState(key);
  if (overlapState.count > 0) {
    overlapState.hadOverlap = true;
  }
  overlapState.count += 1;
  if (touchesRoles) {
    overlapState.refreshRoles = true;
  }

  let succeeded = false;
  let data;
  try {
    const response = await request();
    data = response?.data;
    succeeded = true;
  } catch {
    if (isSameAccount(targetAccountId)) {
      onError?.();
    }
  }

  const remaining = Math.max(0, overlapState.count - 1);
  overlapState.count = remaining;
  const { hadOverlap, refreshRoles } = overlapState;
  if (remaining === 0) {
    writeOverlapByAccount.delete(key);
  }

  if (!succeeded || !isSameAccount(targetAccountId)) return;

  const isFreshSeq = canApplySummary(targetAccountId, seq);
  if (isFreshSeq) {
    applySummaryForAccount(targetAccountId, seq, data);
  }
  onApplied?.(data);

  const needsReconcile = !isFreshSeq || (hadOverlap && remaining === 0);
  if (needsReconcile) {
    const shouldRefreshRoles = touchesRoles || refreshRoles;
    await Promise.all([
      refreshSummarySilently(targetAccountId),
      shouldRefreshRoles ? refreshAgentsSilently(targetAccountId) : null,
    ]);
  } else if (touchesRoles) {
    await refreshAgentsSilently(targetAccountId);
  }
};

// ---- The one switch --------------------------------------------------------
const setWorkspaceActive = async (
  active,
  targetAccountId = accountId.value
) => {
  const key = String(targetAccountId ?? '');
  if (masterTogglingByAccount[key]) return;
  if (!isSameAccount(targetAccountId)) return;
  adjustAccountCounter(masterTogglingByAccount, targetAccountId, 1);
  togglingTargetByAccount[key] = Boolean(active);
  delete transitionByAccount[key];
  try {
    await runWorkspaceWrite({
      targetAccountId,
      touchesRoles: true,
      request: () => CaptainWorkspaceAPI.setActive(active),
      onApplied: data => {
        if (data?.transition) {
          transitionByAccount[key] = data.transition;
        }
      },
      onError: () => useAlert(t('CAPTAIN.WORKSPACE.TOGGLE_ERROR')),
    });
  } finally {
    adjustAccountCounter(masterTogglingByAccount, targetAccountId, -1);
    if (!masterTogglingByAccount[key]) {
      delete togglingTargetByAccount[key];
    }
  }
};

const handleMasterToggle = async active => {
  if (!isAdmin.value || isMasterToggling.value || !hasAgents.value) return;
  const targetAccountId = accountId.value;
  if (active) {
    await setWorkspaceActive(true, targetAccountId);
    return;
  }

  const warnings = workspaceSwitchOffWarnings({
    agents: agents.value,
    inboxes: inboxes.value || [],
  }).map(warning => t(warning.key, warning.params));
  if (!warnings.length) {
    await setWorkspaceActive(false, targetAccountId);
    return;
  }
  askSwitchOff(
    warnings.join(' '),
    () => setWorkspaceActive(false, targetAccountId),
    t('CAPTAIN.WORKSPACE.CONFIRM_OFF_TITLE')
  );
};

// ---- Profile ---------------------------------------------------------------
const handleSaveName = async displayName => {
  const targetAccountId = accountId.value;
  const key = String(targetAccountId ?? '');
  if (!isAdmin.value || savingNameByAccount[key]) return;
  adjustAccountCounter(savingNameByAccount, targetAccountId, 1);
  try {
    await runWorkspaceWrite({
      targetAccountId,
      request: () => CaptainWorkspaceAPI.updateProfile({ displayName }),
      onApplied: () => useAlert(t('CAPTAIN.WORKSPACE.NAME_SAVED')),
      onError: () => useAlert(t('CAPTAIN.WORKSPACE.NAME_ERROR')),
    });
  } finally {
    adjustAccountCounter(savingNameByAccount, targetAccountId, -1);
  }
};

const handleUploadAvatar = async file => {
  const targetAccountId = accountId.value;
  const key = String(targetAccountId ?? '');
  if (!isAdmin.value || avatarBusyByAccount[key]) return;
  adjustAccountCounter(avatarBusyByAccount, targetAccountId, 1);
  try {
    await runWorkspaceWrite({
      targetAccountId,
      request: () => CaptainWorkspaceAPI.updateAvatar(file),
      onError: () => useAlert(t('CAPTAIN.WORKSPACE.AVATAR_UPLOAD_ERROR')),
    });
  } finally {
    adjustAccountCounter(avatarBusyByAccount, targetAccountId, -1);
  }
};

const handleDeleteAvatar = async () => {
  const targetAccountId = accountId.value;
  const key = String(targetAccountId ?? '');
  if (!isAdmin.value || avatarBusyByAccount[key]) return;
  adjustAccountCounter(avatarBusyByAccount, targetAccountId, 1);
  try {
    await runWorkspaceWrite({
      targetAccountId,
      request: () => CaptainWorkspaceAPI.deleteAvatar(),
      onError: () => useAlert(t('CAPTAIN.WORKSPACE.AVATAR_DELETE_ERROR')),
    });
  } finally {
    adjustAccountCounter(avatarBusyByAccount, targetAccountId, -1);
  }
};

// ---- Hidden SuperAdmin engineering mode: one role at a time ----------------
const openAgent = (agent, targetAccountId = accountId.value) => {
  if (!isSameAccount(targetAccountId)) return;
  router.push({
    name: 'captain_agent_show',
    params: { accountId: targetAccountId, assistantId: agent.id },
  });
};

const handleToggleActive = async (agent, active) => {
  const targetAccountId = accountId.value;
  if (active) {
    const updated = await setActive(agent, true);
    if (updated) await refreshSummarySilently(targetAccountId);
    return;
  }

  const warnings = switchOffWarnings({
    agent,
    agents: agents.value,
    inboxes: inboxes.value || [],
  }).map(warning => t(warning.key, warning.params));
  if (!warnings.length) {
    const updated = await setActive(agent, false);
    if (updated) await refreshSummarySilently(targetAccountId);
    return;
  }

  askSwitchOff(warnings.join(' '), async () => {
    if (!isSameAccount(targetAccountId)) return;
    const updated = await setActive(agent, false);
    if (updated) await refreshSummarySilently(targetAccountId);
  });
};

const openCreateDialog = () => {
  if (!canCreate.value) return;
  createDialogAccountId.value = accountId.value;
  createDialogRef.value?.dialogRef?.open();
};

const handleCreated = agent => {
  if (!agent?.id) return;
  const originAccountId = createDialogAccountId.value;
  createDialogAccountId.value = null;
  if (originAccountId !== null && !isSameAccount(originAccountId)) {
    return;
  }
  openAgent(agent, originAccountId ?? accountId.value);
};
</script>

<template>
  <PageLayout
    :header-title="t('CAPTAIN.NAV.GROUP')"
    :feature-flag="FEATURE_FLAGS.CAPTAIN"
    :is-fetching="!hasLoaded || !hasLoadedSummary"
    :show-pagination-footer="false"
    :show-know-more="false"
  >
    <template #paywall>
      <CaptainPaywall />
    </template>

    <template #body>
      <div class="flex flex-col gap-6 pb-8">
        <WorkspaceProfileHeader
          :key="accountId"
          :profile="profile"
          :can-edit="isAdmin"
          :saving-name="isSavingName"
          :avatar-busy="isAvatarBusy"
          @save-name="handleSaveName"
          @upload-avatar="handleUploadAvatar"
          @delete-avatar="handleDeleteAvatar"
        />

        <Banner
          v-if="pauseReason"
          color="amber"
          data-testid="workspace-pause-banner"
        >
          {{ t(`CAPTAIN.READINESS.REASONS.${pauseReason}`) }}
          {{ t('CAPTAIN.WORKSPACE.PAUSE_HINT') }}
        </Banner>

        <p
          v-if="hasLoaded && !hasAgents"
          class="mb-0 text-body-main text-n-slate-11"
          data-testid="agents-empty"
        >
          {{ t('CAPTAIN.WORKSPACE.EMPTY') }}
        </p>

        <WorkspaceCommandCenter
          :active="isWorkspaceActive"
          :has-agents="hasAgents"
          :can-edit="isAdmin"
          :toggling="isMasterToggling || isFetchingList"
          :toggling-target="currentTogglingTarget"
          :transition="currentTransition"
          :reply-time-mode="replyTimeMode"
          :connected-channels-count="connectedChannelsCount"
          @toggle-active="handleMasterToggle"
        >
          <template #schedule>
            <WorkspaceReplyScheduleCard
              :can-edit="isAdmin"
              :initial-mode="replyTimeMode"
              @change="handleReplyModeChanged"
              @saved="handleReplyModeSaved"
            />
          </template>
          <template v-if="isAdmin" #channels>
            <WorkspaceChannelsCard
              :can-edit="isAdmin"
              :account-id="accountId"
              :reply-time-mode="replyTimeMode"
              @change="handleChannelsChanged"
              @saved="handleChannelsSaved"
            />
          </template>
        </WorkspaceCommandCenter>

        <WorkspaceSummaryCard
          :summary="summary"
          :loading="isSummaryLoading"
          :failed="summaryFailed"
          :analytics-route="analyticsRoute"
          @retry="loadSummary"
        />

        <DsStatGroup
          v-if="Object.keys(readiness).length"
          :items="readinessStats"
        />
        <AgentReadiness
          v-for="agent in agents"
          :key="`${accountId}:readiness-${agent.id}`"
          :assistant-id="agent.id"
          :assistant-name="agent.name"
          :can-advance="isAdmin"
          @loaded="value => (readiness[agent.id] = value)"
        />

        <section
          v-if="isEngineerMode"
          class="flex flex-col gap-4 border-t border-n-weak pt-6"
          data-testid="engineer-section"
        >
          <div class="flex flex-col gap-1">
            <h2 class="m-0 text-heading-2 text-n-slate-12">
              {{ t('CAPTAIN.WORKSPACE.ENGINEER.TITLE') }}
            </h2>
            <p class="mb-0 text-body-main text-n-slate-11">
              {{ t('CAPTAIN.WORKSPACE.ENGINEER.DESCRIPTION') }}
            </p>
          </div>
          <p
            v-if="hasLoaded && !hasAgents && !canCreate"
            class="mb-0 text-body-main text-n-slate-11"
          >
            {{ t('CAPTAIN.WORKSPACE.ENGINEER.EMPTY') }}
          </p>
          <div
            v-if="hasAgents || canCreate"
            class="grid grid-cols-1 gap-4 sm:grid-cols-2 lg:grid-cols-3"
          >
            <AgentGalleryCard
              v-for="agent in agents"
              :key="agent.id"
              :assistant="agent"
              :enabled-count="enabledCount"
              :can-toggle="isAdmin"
              :toggling="isToggling(agent.id) || isMasterToggling"
              :status-line="statusLine(agent)"
              @open="openAgent(agent)"
              @toggle-active="value => handleToggleActive(agent, value)"
            />
            <AgentNewTile v-if="canCreate" @click="openCreateDialog" />
          </div>
        </section>
      </div>
    </template>

    <CreateAgentDialog
      v-if="canCreate"
      ref="createDialogRef"
      :account-id="accountId"
      @created="handleCreated"
    />
    <AgentSwitchOffDialog
      v-if="isAdmin"
      ref="switchOffDialogRef"
      :title="switchOffTitle"
      :description="switchOffText"
      @confirm="confirmSwitchOff"
    />
  </PageLayout>
</template>

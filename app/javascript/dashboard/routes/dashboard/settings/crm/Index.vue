<script setup>
import { computed, nextTick, onMounted, reactive, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import {
  onBeforeRouteLeave,
  onBeforeRouteUpdate,
  useRoute,
  useRouter,
} from 'vue-router';
import Draggable from 'vuedraggable';

import { useAlert } from 'dashboard/composables';
import { useMapGetter } from 'dashboard/composables/store';
import { usePolicy } from 'dashboard/composables/usePolicy';
import { FEATURE_FLAGS } from 'dashboard/featureFlags';
import Button from 'dashboard/components-next/button/Button.vue';
import Dialog from 'dashboard/components-next/dialog/Dialog.vue';
import Input from 'dashboard/components-next/input/Input.vue';
import Spinner from 'dashboard/components-next/spinner/Spinner.vue';
import Switch from 'dashboard/components-next/switch/Switch.vue';
import TagInput from 'dashboard/components-next/taginput/TagInput.vue';
import SelectMenu from 'dashboard/components-next/selectmenu/SelectMenu.vue';
import SchedulingColorPicker from 'dashboard/components-next/Scheduling/SchedulingColorPicker.vue';
import SchedulingDrawer from 'dashboard/components-next/Scheduling/SchedulingDrawer.vue';
import SchedulingErrorState from 'dashboard/components-next/Scheduling/SchedulingErrorState.vue';
import SchedulingPageHeader from 'dashboard/components-next/Scheduling/SchedulingPageHeader.vue';
import SettingsLayout from '../SettingsLayout.vue';
import leadFormsAPI from 'dashboard/api/leadForms';
import PipelineLeadSourceModal from './PipelineLeadSourceModal.vue';
import { useCrmReferencesStore } from 'dashboard/stores/crm/references';
import { formatCrmErrorMessage } from 'dashboard/stores/crm/shared';
import {
  DEFAULT_STAGE_COLOR,
  STAGE_STANDARD_COLORS,
} from 'dashboard/stores/crm/stageColors';
import {
  isTechnicalStage,
  isTerminalStageOutcome,
  sortStages,
} from './stageOrder';
import { dealStageDisplayName } from 'dashboard/components-next/CRM/dealStageSelection';

const referencesStore = useCrmReferencesStore();
const route = useRoute();
const router = useRouter();
const { checkPermissions } = usePolicy();
const { t } = useI18n();

const accountId = useMapGetter('getCurrentAccountId');
const isFeatureEnabledonAccount = useMapGetter(
  'accounts/isFeatureEnabledonAccount'
);
const dealsEnabled = computed(() =>
  isFeatureEnabledonAccount.value(accountId.value, FEATURE_FLAGS.CRM_DEALS)
);
const canManage = computed(() =>
  checkPermissions(['administrator', 'crm_settings_manage'])
);

const pipelineDrawerOpen = ref(false);
const leadForms = ref([]);
const leadSourceModalOpen = ref(false);
const activeLeadSourceKind = ref('meta');
const pipelineDeleteDialogRef = ref(null);
const pipelinePendingDelete = ref(null);
const stageDeleteDialogRef = ref(null);
const stagePendingDelete = ref(null);
const stageDeletionChecking = ref(false);
const unsavedChangesDialogRef = ref(null);
const pipelineSaving = ref(false);
const newPipelineDefault = ref(false);
const newPipelineAutoCreate = ref(false);
const settingsSaving = ref(false);
const movableStageRows = ref([]);
const lossReasonsEnabled = ref(false);
const closingReasonDraft = ref([]);
const closingReasonRequiredDraft = ref(false);
const unsortedActiveDraft = ref(true);
const deletedStageIds = ref([]);
const stageDraftBaseline = ref('');
const stageNameDrafts = reactive({});
const stageFieldRequirementDrafts = reactive({});
const stageRequirementsDrawerOpen = ref(false);
const stageRequirementsTarget = ref(null);
const restrictStageSkippingDraft = ref(false);
const restrictBackwardMoveDraft = ref(false);
const allowStageRuleOverrideDraft = ref(false);
const pipelineNameDraft = ref('');
const pipelineDefaultDraft = ref(false);
const pipelineActiveDraft = ref(true);
const pipelineAutoCreateEnabled = ref(false);
const selectedAutoCreateStageId = ref('');
const pipelineOrderDraft = ref([]);
const isLeaving = ref(false);
let settingsGeneration = 0;
let settingsRequest = null;
let temporaryStageSequence = 0;
let unsavedDecisionPromise = null;
let resolveUnsavedDecision = null;

const routePipelineId = computed(() => {
  const value = Array.isArray(route.query.pipelineId)
    ? route.query.pipelineId[0]
    : route.query.pipelineId;
  return Number(value) || null;
});

const allPipelines = computed(() => referencesStore.pipelines);
const activePipelines = computed(() =>
  referencesStore.pipelines.filter(pipeline => pipeline.active !== false)
);
const orderedActivePipelines = computed(() =>
  [...activePipelines.value].sort(
    (left, right) =>
      Number(left.position ?? 0) - Number(right.position ?? 0) ||
      Number(left.id) - Number(right.id)
  )
);
const pipelineOptions = computed(() =>
  allPipelines.value.map(pipeline => ({
    label:
      pipeline.active === false
        ? `${pipeline.name} (${t('CRM.SETTINGS.PIPELINES.ARCHIVED_STATUS')})`
        : pipeline.name,
    value: String(pipeline.id),
  }))
);
const selectedPipeline = computed(
  () =>
    allPipelines.value.find(
      pipeline => Number(pipeline.id) === routePipelineId.value
    ) ||
    activePipelines.value.find(pipeline => pipeline.default) ||
    activePipelines.value[0] ||
    null
);
const selectedStages = computed(() =>
  sortStages(selectedPipeline.value?.stages || [])
);
const autoCreateStagesForPipeline = pipeline => {
  if (!pipeline || pipeline.active === false) return [];

  return sortStages(pipeline.stages || []).filter(
    stage =>
      (stage.pipelineId == null ||
        Number(stage.pipelineId) === Number(pipeline.id)) &&
      stage.active !== false &&
      String(stage.outcome).toLowerCase() === 'open'
  );
};
const defaultAutoCreateStageForPipeline = pipeline => {
  const eligibleStages = autoCreateStagesForPipeline(pipeline);
  return eligibleStages.find(stage => stage.default);
};
const fallbackAutoCreateStageForPipeline = pipeline => {
  const eligibleStages = autoCreateStagesForPipeline(pipeline);
  return (
    defaultAutoCreateStageForPipeline(pipeline) ||
    eligibleStages.find(stage => !isTechnicalStage(stage)) ||
    eligibleStages[0]
  );
};
const dealFieldDefinitions = computed(
  () => referencesStore.dealFieldDefinitions
);
const stageRequirementFieldOptions = computed(() => [
  { key: 'title', label: t('CRM.DEALS.FORM.TITLE') },
  { key: 'description', label: t('CRM.DEALS.FORM.DESCRIPTION') },
  { key: 'owner_id', label: t('CRM.DEALS.FORM.OWNER') },
  { key: 'company_id', label: t('CRM.DEALS.FORM.COMPANY') },
  { key: 'primary_contact_id', label: t('CRM.DEALS.FORM.PRIMARY_CONTACT') },
  { key: 'amount_minor', label: t('CRM.DEALS.FORM.AMOUNT') },
  { key: 'currency', label: t('CRM.DEALS.FORM.CURRENCY') },
  {
    key: 'expected_close_on',
    label: t('CRM.DEALS.FORM.EXPECTED_CLOSE_ON'),
  },
  { key: 'win_probability', label: t('CRM.DEALS.FORM.WIN_PROBABILITY') },
  ...dealFieldDefinitions.value
    .filter(definition => definition.active !== false)
    .map(definition => ({ key: definition.key, label: definition.label })),
]);
const unsortedStage = computed(() =>
  selectedStages.value.find(isTechnicalStage)
);
const wonStage = computed(() =>
  selectedStages.value.find(
    stage => String(stage.outcome).toLowerCase() === 'won'
  )
);
const lostStage = computed(() =>
  selectedStages.value.find(
    stage => String(stage.outcome).toLowerCase() === 'lost'
  )
);

const normalizedTextValues = values => [
  ...new Set(
    (Array.isArray(values) ? values : [values])
      .map(value => String(value || '').trim())
      .filter(Boolean)
  ),
];
const normalizedClosingReasonDraft = computed(() =>
  normalizedTextValues(closingReasonDraft.value)
);

const stageDraftName = stage =>
  String(stageNameDrafts[stage?.id] ?? stage?.name ?? '').trim();
const draftStages = computed(() =>
  [
    ...(unsortedStage.value
      ? [{ ...unsortedStage.value, active: unsortedActiveDraft.value }]
      : []),
    ...movableStageRows.value,
    ...[wonStage.value, lostStage.value].filter(Boolean),
  ].map(stage => ({
    ...stage,
    name: stageDraftName(stage),
    closingReasonOptions:
      stage.id === lostStage.value?.id && lossReasonsEnabled.value
        ? normalizedClosingReasonDraft.value
        : [],
  }))
);
const autoCreateStageOptions = computed(() =>
  autoCreateStagesForPipeline({
    ...selectedPipeline.value,
    active: pipelineActiveDraft.value,
    stages: draftStages.value,
  }).map(stage => ({
    label: dealStageDisplayName(stage, t),
    value: String(stage.id),
  }))
);
const selectedPipelineIndex = computed(() =>
  pipelineOrderDraft.value.findIndex(
    id => Number(id) === Number(selectedPipeline.value?.id)
  )
);
const selectedAutoCreateStageLabel = computed(
  () =>
    autoCreateStageOptions.value.find(
      option => option.value === selectedAutoCreateStageId.value
    )?.label || t('CRM.SETTINGS.PIPELINES.AUTO_CREATE_DIALOG.STAGE_LABEL')
);

const pipelineForm = reactive({
  id: null,
  name: '',
});

const pipelineFormDisableConfirm = computed(
  () => !String(pipelineForm.name || '').trim()
);

const buildStageDraftState = () => ({
  pipelineName: String(pipelineNameDraft.value).trim(),
  pipelineDefault: pipelineDefaultDraft.value,
  pipelineActive: pipelineActiveDraft.value,
  channelAutoCreate: pipelineAutoCreateEnabled.value,
  autoCreateStageId: selectedAutoCreateStageId.value,
  pipelineOrder: [...pipelineOrderDraft.value],
  allowStageRuleOverride: allowStageRuleOverrideDraft.value,
  closingReasons: lossReasonsEnabled.value
    ? normalizedClosingReasonDraft.value
    : [],
  closingReasonRequired: Boolean(closingReasonRequiredDraft.value),
  lostName: lostStage.value ? stageDraftName(lostStage.value) : '',
  requirements: draftStages.value.map(stage => ({
    id: String(stage.id),
    keys: [...(stageFieldRequirementDrafts[stage.id] || [])].sort(),
  })),
  restrictBackwardMove: restrictBackwardMoveDraft.value,
  restrictStageSkipping: restrictStageSkippingDraft.value,
  regularStages: movableStageRows.value.map((stage, index) => ({
    color: String(stage.color || '').toUpperCase(),
    id: String(stage.id),
    name: stageDraftName(stage),
    position: index + 1,
  })),
  unsortedActive: unsortedStage.value ? unsortedActiveDraft.value : null,
  wonName: wonStage.value ? stageDraftName(wonStage.value) : '',
});
const hasUnsavedStageChanges = computed(
  () =>
    Boolean(stageDraftBaseline.value) &&
    JSON.stringify(buildStageDraftState()) !== stageDraftBaseline.value
);

const formatErrorMessage = error => formatCrmErrorMessage(error, t);

const syncSelectedPipelineRoute = async () => {
  if (!selectedPipeline.value) return;
  if (Number(route.query.pipelineId) === Number(selectedPipeline.value.id))
    return;

  await router.replace({
    query: {
      ...route.query,
      pipelineId: String(selectedPipeline.value.id),
    },
  });
};

const syncSelectedPipelineState = () => {
  settingsGeneration += 1;
  movableStageRows.value = selectedStages.value
    .filter(
      stage =>
        !isTechnicalStage(stage) && !isTerminalStageOutcome(stage.outcome)
    )
    .map(stage => ({ ...stage, draft: false }));
  pipelineNameDraft.value = selectedPipeline.value?.name || '';
  pipelineDefaultDraft.value = Boolean(selectedPipeline.value?.default);
  pipelineActiveDraft.value = selectedPipeline.value?.active !== false;
  pipelineAutoCreateEnabled.value = Boolean(
    selectedPipeline.value?.autoCreateDealOnChannelContact ??
      selectedPipeline.value?.auto_create_deal_on_channel_contact
  );
  selectedAutoCreateStageId.value = String(
    selectedPipeline.value?.autoCreateStageId ??
      selectedPipeline.value?.auto_create_stage_id ??
      fallbackAutoCreateStageForPipeline(selectedPipeline.value)?.id ??
      ''
  );
  pipelineOrderDraft.value = orderedActivePipelines.value.map(
    pipeline => pipeline.id
  );
  selectedStages.value.forEach(stage => {
    stageNameDrafts[stage.id] = stage.name;
    stageFieldRequirementDrafts[stage.id] = (stage.fieldRequirements || [])
      .filter(requirement => requirement.required !== false)
      .map(requirement => requirement.fieldKey);
  });
  restrictStageSkippingDraft.value = Boolean(
    selectedPipeline.value?.restrictStageSkipping
  );
  restrictBackwardMoveDraft.value = Boolean(
    selectedPipeline.value?.restrictBackwardMove
  );
  allowStageRuleOverrideDraft.value = Boolean(
    selectedPipeline.value?.allowStageRuleOverride
  );
  closingReasonDraft.value = [...(lostStage.value?.closingReasonOptions || [])];
  closingReasonRequiredDraft.value = Boolean(
    lostStage.value?.closingReasonRequired
  );
  lossReasonsEnabled.value = normalizedClosingReasonDraft.value.length > 0;
  unsortedActiveDraft.value = unsortedStage.value?.active !== false;
  deletedStageIds.value = [];
  stageDraftBaseline.value = JSON.stringify(buildStageDraftState());
};

const fetchPipelineLeadForms = async () => {
  try {
    const response = await leadFormsAPI.get();
    leadForms.value = response?.data?.payload || [];
  } catch {
    // Non-blocking for pipeline settings
  }
};

const loadSettings = async () => {
  const requestAccountId = String(accountId.value);
  await Promise.all([
    referencesStore.loadPipelines({ include_inactive_stages: true }),
    referencesStore.loadFieldDefinitions('deal'),
  ]);
  if (String(accountId.value) !== requestAccountId) return;
  fetchPipelineLeadForms();
  stageDraftBaseline.value = '';
  await syncSelectedPipelineRoute();
  syncSelectedPipelineState();
};

watch(accountId, async () => {
  settingsRequest = null;
  settingsSaving.value = false;
  settingsGeneration += 1;
  stageDraftBaseline.value = '';
  stageRequirementsDrawerOpen.value = false;
  try {
    await loadSettings();
  } catch (error) {
    useAlert(formatErrorMessage(error));
  }
});

const openStageRequirements = stage => {
  stageRequirementsTarget.value = stage;
  stageRequirementsDrawerOpen.value = true;
};

const stageRequirementSelected = key =>
  (
    stageFieldRequirementDrafts[stageRequirementsTarget.value?.id] || []
  ).includes(key);

const toggleStageRequirement = (key, selected) => {
  const stageId = stageRequirementsTarget.value?.id;
  if (!stageId) return;

  const current = new Set(stageFieldRequirementDrafts[stageId] || []);
  if (selected) current.add(key);
  else current.delete(key);
  stageFieldRequirementDrafts[stageId] = [...current];
};

watch(routePipelineId, () => {
  settingsRequest = null;
  settingsSaving.value = false;
  syncSelectedPipelineState();
});
watch(
  () => referencesStore.pipelines,
  () => {
    // A bare URL is still selecting its first pipeline in loadSettings.
    if (
      routePipelineId.value &&
      !settingsSaving.value &&
      !hasUnsavedStageChanges.value
    ) {
      syncSelectedPipelineState();
    }
  },
  { deep: true }
);

const backToDeals = async () => {
  try {
    const navigationFailure = await router.push({
      name: 'crm_deals_index',
      params: { accountId: accountId.value },
      query: { pipelineId: selectedPipeline.value?.id },
    });
    if (navigationFailure) isLeaving.value = false;
  } catch (error) {
    isLeaving.value = false;
    useAlert(formatErrorMessage(error));
  }
};

const selectPipeline = pipelineId =>
  router.replace({
    query: {
      ...route.query,
      pipelineId: String(pipelineId),
    },
  });

const savePipeline = async () => {
  if (pipelineFormDisableConfirm.value) return;

  pipelineSaving.value = true;
  try {
    const pipeline = await referencesStore.savePipeline({
      id: pipelineForm.id || undefined,
      name: String(pipelineForm.name).trim(),
      default: newPipelineDefault.value,
      auto_create_deal_on_channel_contact: newPipelineAutoCreate.value,
    });
    pipelineDrawerOpen.value = false;
    await selectPipeline(pipeline.id);
    useAlert(t('CRM.SETTINGS.PIPELINES.SUCCESS_SAVE'));
  } catch (error) {
    useAlert(formatErrorMessage(error));
  } finally {
    pipelineSaving.value = false;
  }
};

const togglePipelineDefault = isDefault => {
  pipelineDefaultDraft.value = Boolean(isDefault);
};

const togglePipelineArchived = isActive => {
  pipelineActiveDraft.value = Boolean(isActive);
};

const moveSelectedPipeline = direction => {
  const pipelines = [...pipelineOrderDraft.value];
  const index = selectedPipelineIndex.value;
  const targetIndex = index + direction;
  if (
    index < 0 ||
    targetIndex < 0 ||
    targetIndex >= pipelines.length ||
    settingsSaving.value
  ) {
    return;
  }

  [pipelines[index], pipelines[targetIndex]] = [
    pipelines[targetIndex],
    pipelines[index],
  ];
  pipelineOrderDraft.value = pipelines;
};

const saveInlinePipelineName = () => {
  pipelineNameDraft.value = String(pipelineNameDraft.value || '').trim();
};

const openDeletePipelineDialog = () => {
  if (!selectedPipeline.value) return;

  pipelinePendingDelete.value = selectedPipeline.value;
  pipelineDeleteDialogRef.value?.open();
};

const deletePipeline = async () => {
  if (!pipelinePendingDelete.value) return;

  pipelineSaving.value = true;
  try {
    await referencesStore.deletePipeline(pipelinePendingDelete.value);
    pipelineDeleteDialogRef.value?.close();
    pipelinePendingDelete.value = null;
    await referencesStore.loadPipelines({ include_inactive_stages: true });
    await syncSelectedPipelineRoute();
    useAlert(t('CRM.SETTINGS.PIPELINES.SUCCESS_DELETE'));
  } catch (error) {
    useAlert(formatErrorMessage(error));
  } finally {
    pipelineSaving.value = false;
  }
};

const metaFormsForSelectedPipeline = computed(() =>
  leadForms.value.filter(
    form =>
      form.source_kind === 'meta' &&
      selectedPipeline.value?.id &&
      Number(form.pipeline_id) === Number(selectedPipeline.value.id)
  )
);

const apiFormsForSelectedPipeline = computed(() =>
  leadForms.value.filter(
    form =>
      form.source_kind === 'api' &&
      selectedPipeline.value?.id &&
      Number(form.pipeline_id) === Number(selectedPipeline.value.id)
  )
);

const openLeadSourceModal = sourceKind => {
  activeLeadSourceKind.value = sourceKind;
  leadSourceModalOpen.value = true;
  fetchPipelineLeadForms();
};

const togglePipelineAutoCreate = value => {
  pipelineAutoCreateEnabled.value = Boolean(value);
  if (
    value &&
    !autoCreateStageOptions.value.some(
      option => option.value === selectedAutoCreateStageId.value
    )
  ) {
    selectedAutoCreateStageId.value =
      autoCreateStageOptions.value[0]?.value || '';
  }
};

const updatePipelineAutoCreateStage = stageId => {
  const normalizedStageId = String(stageId || '');
  if (
    !autoCreateStageOptions.value.some(
      option => option.value === normalizedStageId
    )
  ) {
    return false;
  }

  selectedAutoCreateStageId.value = normalizedStageId;
  return true;
};

const toggleUnsortedStage = active => {
  unsortedActiveDraft.value = active;
};

const saveInlineStageName = stage => {
  stageNameDrafts[stage.id] = stageDraftName(stage);
};

const fieldRequirementPayload = stage =>
  (stageFieldRequirementDrafts[stage.id] || []).map(fieldKey => {
    const existing = (stage.fieldRequirements || []).find(
      requirement => requirement.fieldKey === fieldKey
    );
    return {
      field_key: fieldKey,
      required: true,
      ...(existing?.validation ? { validation: existing.validation } : {}),
      ...(existing?.roleExemptions
        ? { role_exemptions: existing.roleExemptions }
        : {}),
    };
  });

const pipelineOrderPayload = () => {
  const activeIds = allPipelines.value
    .filter(pipeline =>
      Number(pipeline.id) === Number(selectedPipeline.value?.id)
        ? pipelineActiveDraft.value
        : pipeline.active !== false
    )
    .map(pipeline => pipeline.id);
  return [...pipelineOrderDraft.value, ...activeIds].filter(
    (id, index, ids) => activeIds.includes(id) && ids.indexOf(id) === index
  );
};

const saveSettings = async () => {
  if (!canManage.value || settingsSaving.value || !selectedPipeline.value)
    return false;
  if (!hasUnsavedStageChanges.value) return true;

  const pipelineId = selectedPipeline.value.id;
  const requestAccountId = String(accountId.value);
  const generation = settingsGeneration;
  const draftRows = movableStageRows.value.map((stage, index) => ({
    ...stage,
    name: stageDraftName(stage),
    position: index + 1,
  }));
  const deletedIds = [...deletedStageIds.value];
  const terminalStages = [wonStage.value, lostStage.value].filter(Boolean);
  const originalUnsortedStage = unsortedStage.value;
  const closingReasons = lossReasonsEnabled.value
    ? normalizedClosingReasonDraft.value
    : [];
  const hasBlankStageName = [...draftRows, ...terminalStages].some(
    stage => !stageDraftName(stage)
  );
  const autoCreateStageId = autoCreateStageOptions.value.some(
    option => option.value === selectedAutoCreateStageId.value
  )
    ? selectedAutoCreateStageId.value
    : undefined;
  if (
    hasBlankStageName ||
    !String(pipelineNameDraft.value).trim() ||
    (pipelineActiveDraft.value &&
      pipelineAutoCreateEnabled.value &&
      !autoCreateStageId)
  ) {
    useAlert(t('CRM.ERRORS.VALIDATION_ERROR'));
    return false;
  }

  settingsSaving.value = true;
  const request = {};
  settingsRequest = request;
  try {
    const payload = {
      name: String(pipelineNameDraft.value).trim(),
      default: pipelineDefaultDraft.value,
      active: pipelineActiveDraft.value,
      auto_create_deal_on_channel_contact: pipelineAutoCreateEnabled.value,
      auto_create_stage_id: autoCreateStageId,
      restrict_stage_skipping: restrictStageSkippingDraft.value,
      restrict_backward_move: restrictBackwardMoveDraft.value,
      allow_stage_rule_override: allowStageRuleOverrideDraft.value,
      deleted_stage_ids: deletedIds,
      stages: draftRows.map(stage => ({
        id: stage.draft ? undefined : stage.id,
        client_id: stage.draft ? stage.id : undefined,
        name: stage.name,
        color: stage.color,
        active: stage.draft ? true : stage.active !== false,
        field_requirements: fieldRequirementPayload(stage),
      })),
      technical_stage: originalUnsortedStage
        ? {
            id: originalUnsortedStage.id,
            active: unsortedActiveDraft.value,
          }
        : undefined,
      terminal_stages: terminalStages.map(stage => ({
        id: stage.id,
        name: stageDraftName(stage),
        closing_reason_required:
          stage.id === lostStage.value?.id
            ? Boolean(closingReasonRequiredDraft.value)
            : false,
        field_requirements: fieldRequirementPayload(stage),
        closing_reason_options:
          stage.id === lostStage.value?.id ? closingReasons : [],
      })),
    };
    const savedOrder = orderedActivePipelines.value.map(
      pipeline => pipeline.id
    );
    const draftOrder = pipelineOrderPayload();
    if (JSON.stringify(savedOrder) !== JSON.stringify(draftOrder)) {
      payload.pipeline_order = draftOrder;
    }
    await referencesStore.savePipelineSettings(pipelineId, payload);
    if (
      String(accountId.value) !== requestAccountId ||
      settingsGeneration !== generation ||
      Number(selectedPipeline.value?.id) !== Number(pipelineId)
    )
      return true;
    syncSelectedPipelineState();
    useAlert(t('CRM.SETTINGS.STAGES.SUCCESS_SAVE'));
    return true;
  } catch (error) {
    if (
      String(accountId.value) === requestAccountId &&
      settingsGeneration === generation
    ) {
      useAlert(formatErrorMessage(error));
    }
    return false;
  } finally {
    if (settingsRequest === request) {
      settingsSaving.value = false;
      settingsRequest = null;
    }
  }
};

const settleUnsavedDecision = decision => {
  const resolve = resolveUnsavedDecision;
  resolveUnsavedDecision = null;
  unsavedDecisionPromise = null;
  unsavedChangesDialogRef.value?.close();
  resolve?.(decision);
};

const requestUnsavedDecision = () => {
  if (unsavedDecisionPromise) return unsavedDecisionPromise;

  unsavedDecisionPromise = new Promise(resolve => {
    resolveUnsavedDecision = resolve;
    unsavedChangesDialogRef.value?.open();
  });
  return unsavedDecisionPromise;
};

const resolveUnsavedChanges = async () => {
  if (!hasUnsavedStageChanges.value) return true;

  const decision = await requestUnsavedDecision();
  if (decision === 'stay') return false;
  if (decision === 'save') return saveSettings();

  syncSelectedPipelineState();
  return true;
};

const openCreatePipelineDrawer = async () => {
  if (!(await resolveUnsavedChanges())) return;
  pipelineForm.id = null;
  pipelineForm.name = '';
  newPipelineDefault.value = false;
  newPipelineAutoCreate.value = false;
  pipelineDrawerOpen.value = true;
};

const prepareForRouteLeave = async () => {
  if (isLeaving.value) return true;

  const canLeave = await resolveUnsavedChanges();
  if (!canLeave) return false;

  isLeaving.value = true;
  pipelineDrawerOpen.value = false;
  await nextTick();
  return true;
};

onBeforeRouteLeave(prepareForRouteLeave);
onBeforeRouteUpdate((to, from) => {
  const nextPipelineId = Array.isArray(to.query.pipelineId)
    ? to.query.pipelineId[0]
    : to.query.pipelineId;
  const currentPipelineId = Array.isArray(from.query.pipelineId)
    ? from.query.pipelineId[0]
    : from.query.pipelineId;

  return String(nextPipelineId || '') === String(currentPipelineId || '') &&
    String(to.params?.accountId || '') === String(from.params?.accountId || '')
    ? true
    : resolveUnsavedChanges();
});

const toggleInlineClosingReasons = value => {
  lossReasonsEnabled.value = value;
};

const randomStageColor = () => {
  const index = Math.floor(Math.random() * STAGE_STANDARD_COLORS.length);
  return STAGE_STANDARD_COLORS[index] || DEFAULT_STAGE_COLOR;
};

const focusStageName = async stageId => {
  await nextTick();
  document.querySelector(`[data-stage-name-id="${stageId}"]`)?.focus();
};

const createStageAt = async insertIndex => {
  if (!canManage.value || !selectedPipeline.value) return;

  const targetIndex = Math.max(
    0,
    Math.min(Number(insertIndex) || 0, movableStageRows.value.length)
  );
  temporaryStageSequence += 1;
  const temporaryId = `draft-stage-${temporaryStageSequence}`;
  const newStageName = t('CRM.SETTINGS.STAGES.NEW_NAME');
  const draftStage = {
    active: true,
    color: randomStageColor(),
    draft: true,
    id: temporaryId,
    name: newStageName,
    outcome: 'open',
    pipelineId: selectedPipeline.value.id,
    position: targetIndex + 1,
  };

  movableStageRows.value.splice(targetIndex, 0, draftStage);
  stageNameDrafts[temporaryId] = newStageName;
  stageFieldRequirementDrafts[temporaryId] = [];
  await focusStageName(temporaryId);
};

const saveInlineStageColor = (stage, color) => {
  if (!color || color.toUpperCase() === stage.color?.toUpperCase()) return;
  stage.color = color;
};

const stageDeletionBlockerMessage = (blockReason, dealCount) => {
  if (blockReason === 'STAGE_HAS_DEALS') {
    return t('CRM.ERRORS.STAGE_HAS_DEALS', { count: dealCount ?? 0 });
  }
  if (blockReason === 'STAGE_HAS_HISTORY') {
    return t('CRM.ERRORS.STAGE_HAS_HISTORY');
  }
  if (blockReason === 'STANDARD_STAGE_LOCKED')
    return t('CRM.ERRORS.STANDARD_STAGE_LOCKED');
  if (blockReason === 'DEFAULT_STAGE_REQUIRES_FALLBACK') {
    return t('CRM.ERRORS.DEFAULT_STAGE_REQUIRES_FALLBACK');
  }
  return t('CRM.ERRORS.GENERIC');
};

const openDeleteStageDialog = async stage => {
  if (!stage || isTerminalStageOutcome(stage.outcome)) return;

  stageDeletionChecking.value = true;
  try {
    if (!stage.draft) {
      const deletionCheck = await referencesStore.checkStageDeletion(stage.id);
      if (
        deletionCheck?.canDelete === false ||
        deletionCheck?.deletable === false
      ) {
        // The store camelCases the payload (blockReason, dealCount).
        useAlert(
          stageDeletionBlockerMessage(
            deletionCheck.blockReason,
            deletionCheck.dealCount
          )
        );
        return;
      }
    }
    stagePendingDelete.value = {
      draft: stage.draft,
      id: stage.id,
      name: stageDraftName(stage),
    };
    stageDeleteDialogRef.value?.open();
  } catch (error) {
    useAlert(formatErrorMessage(error));
  } finally {
    stageDeletionChecking.value = false;
  }
};

const deleteStage = () => {
  if (!stagePendingDelete.value) return;

  const stage = stagePendingDelete.value;
  movableStageRows.value = movableStageRows.value.filter(
    candidate => String(candidate.id) !== String(stage.id)
  );
  delete stageNameDrafts[stage.id];
  if (!stage.draft && !deletedStageIds.value.includes(stage.id)) {
    deletedStageIds.value.push(stage.id);
  }
  stageDeleteDialogRef.value?.close();
  stagePendingDelete.value = null;
};

const stageCardStyle = stage => ({
  borderTopColor: stage.color || DEFAULT_STAGE_COLOR,
});
const handleRouteAction = async () => {
  if (route.query.action !== 'create-stage' || !canManage.value) return;

  await createStageAt(movableStageRows.value.length);
  const query = { ...route.query };
  delete query.action;
  await router.replace({ query });
};

onMounted(async () => {
  if (!dealsEnabled.value) return;

  await loadSettings();
  await handleRouteAction();
});
</script>

<template>
  <SettingsLayout
    :is-loading="referencesStore.ui.isLoadingPipelines"
    :loading-message="$t('CRM.SETTINGS.LOADING')"
  >
    <template #loading>
      <div class="flex justify-center py-16">
        <Spinner class="!h-8 !w-8" />
      </div>
    </template>

    <template #body>
      <div
        v-if="dealsEnabled && !isLeaving"
        class="flex h-full min-h-0 flex-col"
      >
        <SchedulingErrorState
          v-if="referencesStore.ui.error"
          :title="$t('CRM.ERRORS.LOAD_TITLE')"
          :description="formatErrorMessage(referencesStore.ui.error)"
          @retry="loadSettings"
        />

        <template v-else-if="selectedPipeline">
          <SchedulingPageHeader
            class="relative z-20 shrink-0 !bg-n-surface-1"
            :title="selectedPipeline.name"
          >
            <template #title>
              <div class="flex min-w-0 items-center gap-1">
                <input
                  v-model="pipelineNameDraft"
                  data-testid="pipeline-name-input"
                  type="text"
                  class="min-w-48 max-w-[28rem] rounded-md border border-transparent bg-transparent px-1 py-1 text-lg font-semibold text-n-slate-12 outline-none transition hover:border-n-weak focus:border-n-brand focus:bg-n-surface-1"
                  :disabled="
                    !canManage ||
                    pipelineSaving ||
                    settingsSaving ||
                    !pipelineActiveDraft
                  "
                  @blur="saveInlinePipelineName"
                  @keydown.enter="$event.currentTarget.blur()"
                />
                <SelectMenu
                  :model-value="String(selectedPipeline.id)"
                  :options="pipelineOptions"
                  label=""
                  :action-label="
                    canManage ? $t('CRM.SETTINGS.PIPELINES.ADD') : ''
                  "
                  size="sm"
                  variant="ghost"
                  trigger-class="!max-w-8 !px-1 hover:!bg-transparent"
                  :trigger-aria-label="selectedPipeline.name"
                  :highlight-trigger="false"
                  sub-menu-align="start"
                  sub-menu-position="bottom"
                  @update:model-value="selectPipeline"
                  @action="openCreatePipelineDrawer"
                />
              </div>
            </template>
            <template #actions>
              <div
                v-if="canManage && pipelineActiveDraft"
                class="flex items-center gap-2"
              >
                <span class="text-xs text-n-slate-10">{{
                  $t('CRM.SETTINGS.PIPELINES.FORM.DEFAULT')
                }}</span>
                <Switch
                  :model-value="pipelineDefaultDraft"
                  :disabled="pipelineSaving || settingsSaving"
                  :aria-label="$t('CRM.SETTINGS.PIPELINES.FORM.DEFAULT')"
                  @update:model-value="togglePipelineDefault"
                />
                <Button
                  size="sm"
                  color="slate"
                  variant="ghost"
                  icon="i-lucide-chevron-up"
                  :aria-label="$t('CRM.SETTINGS.PIPELINES.MOVE_UP')"
                  :title="$t('CRM.SETTINGS.PIPELINES.MOVE_UP')"
                  :disabled="
                    pipelineSaving ||
                    settingsSaving ||
                    selectedPipelineIndex <= 0
                  "
                  @click="moveSelectedPipeline(-1)"
                />
                <Button
                  size="sm"
                  color="slate"
                  variant="ghost"
                  icon="i-lucide-chevron-down"
                  :aria-label="$t('CRM.SETTINGS.PIPELINES.MOVE_DOWN')"
                  :title="$t('CRM.SETTINGS.PIPELINES.MOVE_DOWN')"
                  :disabled="
                    pipelineSaving ||
                    settingsSaving ||
                    selectedPipelineIndex < 0 ||
                    selectedPipelineIndex >= pipelineOrderDraft.length - 1
                  "
                  @click="moveSelectedPipeline(1)"
                />
              </div>
              <Button
                v-if="canManage"
                size="sm"
                color="slate"
                variant="ghost"
                :icon="
                  !pipelineActiveDraft
                    ? 'i-lucide-rotate-ccw'
                    : 'i-lucide-archive'
                "
                :aria-label="
                  $t(
                    !pipelineActiveDraft
                      ? 'CRM.GENERAL.UNARCHIVE'
                      : 'CRM.GENERAL.ARCHIVE'
                  )
                "
                :title="
                  $t(
                    !pipelineActiveDraft
                      ? 'CRM.GENERAL.UNARCHIVE'
                      : 'CRM.GENERAL.ARCHIVE'
                  )
                "
                :disabled="pipelineSaving || settingsSaving"
                @click="togglePipelineArchived(!pipelineActiveDraft)"
              />
              <Button
                v-if="canManage && selectedPipeline.active === false"
                size="sm"
                color="ruby"
                variant="ghost"
                icon="i-lucide-trash-2"
                :aria-label="$t('CRM.SETTINGS.PIPELINES.DELETE')"
                :title="$t('CRM.SETTINGS.PIPELINES.DELETE')"
                @click="openDeletePipelineDialog"
              />
              <Button
                color="slate"
                variant="ghost"
                :label="$t('CRM.SETTINGS.PIPELINES.BACK_TO_DEALS')"
                :aria-label="$t('CRM.SETTINGS.PIPELINES.BACK_TO_DEALS')"
                :title="$t('CRM.SETTINGS.PIPELINES.BACK_TO_DEALS')"
                @click="backToDeals"
              />
              <Button
                data-testid="save-settings-button"
                :label="$t('CRM.GENERAL.SAVE')"
                :is-loading="settingsSaving"
                :disabled="
                  !canManage || settingsSaving || !hasUnsavedStageChanges
                "
                @click="saveSettings"
              />
            </template>
          </SchedulingPageHeader>

          <div class="min-h-0 flex-1 overflow-auto">
            <div
              class="grid min-h-[34rem] min-w-max grid-cols-[18rem_max-content] gap-5 px-6 pb-8"
            >
              <aside
                class="h-fit overflow-hidden rounded-xl border border-n-weak bg-n-solid-2"
              >
                <div class="border-b border-n-weak px-5 py-4">
                  <div
                    class="flex items-center gap-2 text-sm font-semibold text-n-slate-12"
                  >
                    <span class="i-lucide-plug-zap size-4 text-n-brand" />
                    {{ $t('CRM.SETTINGS.PIPELINES.SOURCES_TITLE') }}
                  </div>
                </div>

                <div class="grid divide-y divide-n-weak">
                  <section
                    class="grid gap-3 px-5 py-4"
                    data-testid="crm-channel-entry-settings"
                  >
                    <div
                      class="grid gap-3"
                      data-testid="crm-channel-entry-block"
                    >
                      <div class="flex items-center justify-between gap-3">
                        <div
                          class="flex items-center gap-2 text-sm font-medium text-n-slate-12"
                        >
                          <span class="i-lucide-zap size-4 text-n-brand" />
                          {{ $t('CRM.SETTINGS.PIPELINES.FORM.AUTO_CREATE') }}
                        </div>
                        <Switch
                          :model-value="pipelineAutoCreateEnabled"
                          :disabled="
                            !canManage || pipelineSaving || settingsSaving
                          "
                          @update:model-value="togglePipelineAutoCreate"
                        />
                      </div>
                      <p class="mb-0 text-xs leading-5 text-n-slate-10">
                        {{
                          $t(
                            'CRM.SETTINGS.PIPELINES.FORM.AUTO_CREATE_DEAL_ON_CHANNEL_CONTACT_HELP'
                          )
                        }}
                      </p>
                      <div v-if="pipelineAutoCreateEnabled" class="grid gap-2">
                        <span class="text-xs font-medium text-n-slate-11">
                          {{
                            $t(
                              'CRM.SETTINGS.PIPELINES.AUTO_CREATE_DIALOG.STAGE_LABEL'
                            )
                          }}
                        </span>
                        <SelectMenu
                          v-if="canManage && !pipelineSaving && !settingsSaving"
                          data-testid="auto-create-stage-select"
                          :model-value="selectedAutoCreateStageId"
                          :options="autoCreateStageOptions"
                          :label="selectedAutoCreateStageLabel"
                          class="w-full"
                          sub-menu-align="start"
                          sub-menu-position="bottom"
                          @update:model-value="updatePipelineAutoCreateStage"
                        />
                        <span
                          v-else
                          class="text-sm font-medium text-n-slate-12"
                        >
                          {{ selectedAutoCreateStageLabel }}
                        </span>
                        <p
                          v-if="autoCreateStageOptions.length === 0"
                          class="mb-0 text-xs leading-5 text-n-ruby-10"
                        >
                          {{
                            $t(
                              'CRM.SETTINGS.PIPELINES.AUTO_CREATE_DIALOG.NO_STAGES'
                            )
                          }}
                        </p>
                      </div>
                    </div>
                  </section>

                  <button
                    type="button"
                    data-testid="open-meta-lead-forms-modal"
                    class="group grid gap-2.5 px-5 py-4 text-left transition-colors hover:bg-n-alpha-black2"
                    @click="openLeadSourceModal('meta')"
                  >
                    <div class="flex items-center justify-between gap-3">
                      <div
                        class="flex items-center gap-2 text-sm font-medium text-n-slate-12"
                      >
                        <span class="i-ri-meta-fill size-4 text-n-brand" />
                        {{ $t('CRM.SETTINGS.PIPELINES.META_LEAD_FORMS_TITLE') }}
                      </div>
                      <div class="flex items-center gap-1.5">
                        <span
                          v-if="metaFormsForSelectedPipeline.length"
                          class="inline-flex h-5 min-w-5 items-center justify-center rounded-full bg-n-brand/10 px-1.5 text-xs font-semibold text-n-brand"
                        >
                          {{ metaFormsForSelectedPipeline.length }}
                        </span>
                        <span
                          class="i-lucide-chevron-right size-4 text-n-slate-9 transition-colors group-hover:text-n-brand"
                        />
                      </div>
                    </div>
                    <p class="mb-0 text-xs leading-5 text-n-slate-10">
                      {{ $t('CRM.SETTINGS.PIPELINES.META_LEAD_FORMS_HELP') }}
                    </p>
                  </button>

                  <button
                    type="button"
                    data-testid="open-api-lead-forms-modal"
                    class="group grid gap-2.5 px-5 py-4 text-left transition-colors hover:bg-n-alpha-black2"
                    @click="openLeadSourceModal('api')"
                  >
                    <div class="flex items-center justify-between gap-3">
                      <div
                        class="flex items-center gap-2 text-sm font-medium text-n-slate-12"
                      >
                        <span class="i-lucide-webhook size-4 text-n-brand" />
                        {{ $t('CRM.SETTINGS.PIPELINES.API_LEAD_FORMS_TITLE') }}
                      </div>
                      <div class="flex items-center gap-1.5">
                        <span
                          v-if="apiFormsForSelectedPipeline.length"
                          class="inline-flex h-5 min-w-5 items-center justify-center rounded-full bg-n-brand/10 px-1.5 text-xs font-semibold text-n-brand"
                        >
                          {{ apiFormsForSelectedPipeline.length }}
                        </span>
                        <span
                          class="i-lucide-chevron-right size-4 text-n-slate-9 transition-colors group-hover:text-n-brand"
                        />
                      </div>
                    </div>
                    <p class="mb-0 text-xs leading-5 text-n-slate-10">
                      {{ $t('CRM.SETTINGS.PIPELINES.API_LEAD_FORMS_HELP') }}
                    </p>
                  </button>

                  <section
                    class="grid gap-4 px-5 py-4"
                    data-testid="crm-stage-entry-rules"
                  >
                    <div class="text-sm font-semibold text-n-slate-12">
                      {{ $t('CRM.SETTINGS.STAGE_RULES.TITLE') }}
                    </div>
                    <div
                      class="grid gap-4"
                      data-testid="crm-stage-entry-rules-block"
                    >
                      <label
                        class="flex items-center justify-between gap-3 text-sm text-n-slate-11"
                      >
                        <span>
                          {{ $t('CRM.SETTINGS.STAGE_RULES.RESTRICT_SKIPPING') }}
                        </span>
                        <Switch
                          :model-value="restrictStageSkippingDraft"
                          :disabled="!canManage || settingsSaving"
                          @update:model-value="
                            restrictStageSkippingDraft = $event
                          "
                        />
                      </label>
                      <label
                        class="flex items-center justify-between gap-3 text-sm text-n-slate-11"
                      >
                        <span>
                          {{ $t('CRM.SETTINGS.STAGE_RULES.RESTRICT_BACKWARD') }}
                        </span>
                        <Switch
                          :model-value="restrictBackwardMoveDraft"
                          :disabled="!canManage || settingsSaving"
                          @update:model-value="
                            restrictBackwardMoveDraft = $event
                          "
                        />
                      </label>
                      <label
                        class="flex items-center justify-between gap-3 text-sm text-n-slate-11"
                      >
                        <span>
                          {{ $t('CRM.SETTINGS.STAGE_RULES.ALLOW_OVERRIDE') }}
                        </span>
                        <Switch
                          :model-value="allowStageRuleOverrideDraft"
                          :disabled="!canManage || settingsSaving"
                          @update:model-value="
                            allowStageRuleOverrideDraft = $event
                          "
                        />
                      </label>
                    </div>
                  </section>
                </div>
              </aside>

              <section class="w-max" data-testid="crm-stage-entry-settings">
                <div class="py-1">
                  <div class="flex min-w-max items-stretch">
                    <article
                      v-if="unsortedStage"
                      class="flex min-h-44 w-[15rem] shrink-0 flex-col rounded-xl border-t-4 bg-n-slate-2 p-4 outline outline-1 -outline-offset-1 outline-n-weak"
                      :data-stage-id="unsortedStage.id"
                      :style="stageCardStyle(unsortedStage)"
                    >
                      <div
                        class="flex items-center gap-2 text-sm font-semibold text-n-slate-12"
                      >
                        <span class="i-lucide-inbox size-4 text-n-slate-10" />
                        {{ $t('CRM.SETTINGS.STAGES.SYSTEM.UNSORTED') }}
                      </div>
                      <span class="mt-1 text-xs text-n-slate-9">
                        {{ $t('CRM.SETTINGS.STAGES.SYSTEM.POSITION_LOCKED') }}
                      </span>
                      <p class="mb-0 mt-2 text-xs leading-5 text-n-slate-10">
                        {{ $t('CRM.SETTINGS.PIPELINES.UNSORTED_HELP') }}
                      </p>
                      <div
                        class="mt-auto flex items-center justify-between gap-2 pt-3"
                      >
                        <span class="text-xs font-medium text-n-slate-11">
                          {{ $t('CRM.SETTINGS.STAGES.FORM.ACTIVE') }}
                        </span>
                        <Switch
                          :model-value="unsortedActiveDraft"
                          :disabled="!canManage || settingsSaving"
                          @update:model-value="toggleUnsortedStage"
                        />
                      </div>
                    </article>
                    <Draggable
                      v-model="movableStageRows"
                      item-key="id"
                      handle=".stage-drag-handle"
                      animation="200"
                      ghost-class="pipeline-ghost"
                      class="flex items-stretch"
                      :disabled="!canManage || settingsSaving"
                    >
                      <template #item="{ element: stage, index }">
                        <div class="flex shrink-0 items-stretch">
                          <button
                            v-if="canManage"
                            type="button"
                            data-modal-safe-interaction
                            :data-testid="`create-stage-at-${index}`"
                            class="stage-create-button group relative flex w-8 shrink-0 items-center justify-center p-0"
                            :aria-label="$t('CRM.SETTINGS.STAGES.CREATE_TITLE')"
                            :title="$t('CRM.SETTINGS.STAGES.CREATE_TITLE')"
                            :disabled="settingsSaving"
                            @pointerdown.stop
                            @click.prevent.stop="createStageAt(index)"
                          >
                            <span
                              class="absolute inset-x-0 h-px bg-n-weak transition-colors group-hover:bg-n-brand/50"
                            />
                            <span
                              class="relative flex size-7 items-center justify-center rounded-full border border-n-strong bg-n-solid-2 text-n-slate-10 shadow-sm ring-4 ring-n-surface-1 transition group-hover:border-n-brand group-hover:text-n-brand"
                            >
                              <span class="i-lucide-plus size-4" />
                            </span>
                          </button>

                          <article
                            class="flex min-h-44 w-[15rem] shrink-0 flex-col rounded-xl border-t-4 bg-n-slate-2 outline outline-1 -outline-offset-1 outline-n-weak"
                            :data-stage-id="stage.id"
                            :data-draft-stage="stage.draft ? 'true' : undefined"
                            :style="stageCardStyle(stage)"
                          >
                            <div class="flex flex-col px-3 pt-1">
                              <button
                                v-if="canManage"
                                type="button"
                                class="stage-drag-handle flex h-7 w-full cursor-grab items-center justify-center rounded-md p-0 text-n-slate-9 hover:text-n-slate-12"
                                :title="$t('CRM.SETTINGS.STAGES.REORDER')"
                              >
                                <span
                                  class="i-lucide-grip-vertical size-5 rotate-90"
                                />
                              </button>
                              <span v-else class="pt-2 text-xs text-n-slate-9">
                                {{ index + 1 }}
                              </span>
                              <input
                                v-model="stageNameDrafts[stage.id]"
                                type="text"
                                :data-stage-name-id="stage.id"
                                :placeholder="
                                  $t('CRM.SETTINGS.STAGES.FORM.NAME')
                                "
                                class="w-full rounded-md border border-transparent bg-transparent px-1 py-1 text-sm font-semibold text-n-slate-12 outline-none transition hover:border-n-weak focus:border-n-brand focus:bg-n-surface-1"
                                :disabled="!canManage || settingsSaving"
                                @blur="saveInlineStageName(stage)"
                                @keydown.enter="$event.currentTarget.blur()"
                              />
                              <Button
                                v-if="canManage"
                                size="xs"
                                color="slate"
                                variant="ghost"
                                icon="i-lucide-list-checks"
                                :label="
                                  $t('CRM.SETTINGS.STAGE_RULES.REQUIRED_FIELDS')
                                "
                                :disabled="settingsSaving"
                                @click="openStageRequirements(stage)"
                              />
                            </div>
                            <div
                              class="mt-auto flex items-center justify-between gap-2 px-3 pb-3 pt-2"
                            >
                              <SchedulingColorPicker
                                compact
                                :model-value="stage.color"
                                :palette="STAGE_STANDARD_COLORS"
                                :trigger-label="
                                  $t('CRM.SETTINGS.STAGES.FORM.COLOR')
                                "
                                :disabled="!canManage || settingsSaving"
                                @update:model-value="
                                  saveInlineStageColor(stage, $event)
                                "
                              />
                              <Button
                                v-if="canManage"
                                size="xs"
                                color="ruby"
                                variant="ghost"
                                icon="i-lucide-trash-2"
                                :aria-label="$t('CRM.SETTINGS.STAGES.DELETE')"
                                :title="$t('CRM.SETTINGS.STAGES.DELETE')"
                                :disabled="
                                  settingsSaving || stageDeletionChecking
                                "
                                @click="openDeleteStageDialog(stage)"
                              />
                            </div>
                          </article>
                        </div>
                      </template>
                    </Draggable>

                    <button
                      v-if="canManage"
                      type="button"
                      data-testid="create-stage-button"
                      data-modal-safe-interaction
                      class="stage-create-button group relative flex w-8 shrink-0 items-center justify-center p-0"
                      :aria-label="$t('CRM.SETTINGS.STAGES.CREATE_TITLE')"
                      :title="$t('CRM.SETTINGS.STAGES.CREATE_TITLE')"
                      :disabled="settingsSaving"
                      @pointerdown.stop
                      @click.prevent.stop="
                        createStageAt(movableStageRows.length)
                      "
                    >
                      <span
                        class="absolute inset-x-0 h-px bg-n-weak transition-colors group-hover:bg-n-brand/50"
                      />
                      <span
                        class="relative flex size-7 items-center justify-center rounded-full border border-n-strong bg-n-solid-2 text-n-slate-10 shadow-sm ring-4 ring-n-surface-1 transition group-hover:border-n-brand group-hover:text-n-brand"
                      >
                        <span class="i-lucide-plus size-4" />
                      </span>
                    </button>

                    <article
                      v-if="wonStage"
                      class="flex min-h-44 w-[15rem] shrink-0 flex-col rounded-xl border-t-4 bg-n-slate-2 outline outline-1 -outline-offset-1 outline-n-weak"
                      :style="stageCardStyle(wonStage)"
                    >
                      <div class="grid grid-cols-1 gap-3 p-4">
                        <input
                          v-model="stageNameDrafts[wonStage.id]"
                          type="text"
                          class="w-full rounded-md border border-transparent bg-transparent px-1 py-1 text-sm font-semibold text-n-slate-12 outline-none transition hover:border-n-weak focus:border-n-brand focus:bg-n-surface-1"
                          :disabled="!canManage || settingsSaving"
                          @blur="saveInlineStageName(wonStage)"
                          @keydown.enter="$event.currentTarget.blur()"
                        />
                        <span class="text-xs text-n-slate-9">
                          {{ $t('CRM.SETTINGS.STAGES.WON_HELP') }}
                        </span>
                        <Button
                          v-if="canManage"
                          size="xs"
                          color="slate"
                          variant="ghost"
                          icon="i-lucide-list-checks"
                          :label="
                            $t('CRM.SETTINGS.STAGE_RULES.REQUIRED_FIELDS')
                          "
                          @click="openStageRequirements(wonStage)"
                        />
                      </div>
                    </article>

                    <div class="w-8 shrink-0" />

                    <article
                      v-if="lostStage"
                      class="flex min-h-44 w-[15rem] shrink-0 flex-col rounded-xl border-t-4 bg-n-slate-2 outline outline-1 -outline-offset-1 outline-n-weak"
                      :style="stageCardStyle(lostStage)"
                    >
                      <div class="grid grid-cols-1 gap-3 p-4">
                        <input
                          v-model="stageNameDrafts[lostStage.id]"
                          type="text"
                          class="w-full rounded-md border border-transparent bg-transparent px-1 py-1 text-sm font-semibold text-n-slate-12 outline-none transition hover:border-n-weak focus:border-n-brand focus:bg-n-surface-1"
                          :disabled="!canManage || settingsSaving"
                          @blur="saveInlineStageName(lostStage)"
                          @keydown.enter="$event.currentTarget.blur()"
                        />
                        <div class="flex items-center justify-between gap-3">
                          <span class="text-xs font-medium text-n-slate-11">
                            {{
                              $t(
                                'CRM.SETTINGS.STAGES.FORM.LOSS_REASONS_ENABLED'
                              )
                            }}
                          </span>
                          <Switch
                            :model-value="lossReasonsEnabled"
                            :disabled="!canManage || settingsSaving"
                            @update:model-value="toggleInlineClosingReasons"
                          />
                        </div>
                        <div class="flex items-center justify-between gap-3">
                          <span class="text-xs font-medium text-n-slate-11">
                            {{
                              $t('CRM.SETTINGS.STAGES.CLOSING_REASON_REQUIRED')
                            }}
                          </span>
                          <Switch
                            v-model="closingReasonRequiredDraft"
                            :disabled="!canManage || settingsSaving"
                          />
                        </div>
                        <template v-if="lossReasonsEnabled">
                          <TagInput
                            v-model="closingReasonDraft"
                            class="min-w-0 rounded-lg bg-n-surface-1 p-2 outline outline-1 outline-n-weak"
                            tag-class="!h-auto min-h-7"
                            tag-label-class="!whitespace-normal break-words"
                            input-wrapper-class="!min-w-full"
                            allow-create
                            :disabled="!canManage || settingsSaving"
                            :auto-open-dropdown="false"
                            :placeholder="
                              $t(
                                'CRM.SETTINGS.STAGES.FORM.CLOSING_REASONS_PLACEHOLDER'
                              )
                            "
                          />
                        </template>
                        <Button
                          v-if="canManage"
                          size="xs"
                          color="slate"
                          variant="ghost"
                          icon="i-lucide-list-checks"
                          :label="
                            $t('CRM.SETTINGS.STAGE_RULES.REQUIRED_FIELDS')
                          "
                          @click="openStageRequirements(lostStage)"
                        />
                      </div>
                    </article>
                  </div>
                </div>
              </section>
            </div>
          </div>
        </template>
      </div>
    </template>

    <SchedulingDrawer
      v-model="pipelineDrawerOpen"
      placement="center"
      width="sm"
      :title="
        pipelineForm.id
          ? $t('CRM.SETTINGS.PIPELINES.EDIT_TITLE')
          : $t('CRM.SETTINGS.PIPELINES.CREATE_TITLE')
      "
      :confirm-label="$t('CRM.GENERAL.SAVE')"
      :is-loading="pipelineSaving"
      :disable-confirm="pipelineFormDisableConfirm"
      @confirm="savePipeline"
    >
      <div class="grid gap-4">
        <div class="flex flex-col gap-1">
          <Input
            autofocus
            :label="$t('CRM.SETTINGS.PIPELINES.FORM.NAME')"
            :model-value="pipelineForm.name"
            @update:model-value="pipelineForm.name = $event"
            @enter="savePipeline"
          />
          <p
            v-if="!pipelineForm.id"
            class="mb-0 text-label-small text-n-slate-11"
          >
            {{ $t('CRM.SETTINGS.PIPELINES.NEW_PIPELINE_HELP') }}
          </p>
        </div>
        <div class="flex flex-col gap-3">
          <label
            class="flex items-center justify-between gap-3 text-heading-3 text-n-slate-12"
          >
            <span>{{ $t('CRM.SETTINGS.PIPELINES.FORM.DEFAULT') }}</span>
            <Switch
              v-model="newPipelineDefault"
              :disabled="pipelineSaving || settingsSaving"
            />
          </label>
          <label
            class="flex items-center justify-between gap-3 text-heading-3 text-n-slate-12"
          >
            <span>{{ $t('CRM.SETTINGS.PIPELINES.FORM.AUTO_CREATE') }}</span>
            <Switch
              v-model="newPipelineAutoCreate"
              :disabled="pipelineSaving || settingsSaving"
            />
          </label>
        </div>
      </div>
    </SchedulingDrawer>

    <SchedulingDrawer
      v-model="stageRequirementsDrawerOpen"
      placement="center"
      width="sm"
      :title="
        $t('CRM.SETTINGS.STAGE_RULES.DRAWER_TITLE', {
          name: stageRequirementsTarget?.name || '',
        })
      "
      :confirm-label="$t('CRM.GENERAL.CLOSE')"
      @confirm="stageRequirementsDrawerOpen = false"
    >
      <div class="grid gap-4">
        <p class="mb-0 text-body-main text-n-slate-11">
          {{ $t('CRM.SETTINGS.STAGE_RULES.DRAWER_DESCRIPTION') }}
        </p>
        <div class="grid gap-1">
          <label
            v-for="field in stageRequirementFieldOptions"
            :key="field.key"
            class="flex cursor-pointer items-center gap-2 text-sm text-n-slate-12"
          >
            <input
              type="checkbox"
              class="size-4 rounded border-n-strong text-n-brand focus:ring-n-brand"
              :checked="stageRequirementSelected(field.key)"
              :disabled="!canManage || settingsSaving"
              @change="toggleStageRequirement(field.key, $event.target.checked)"
            />
            <span>{{ field.label }}</span>
          </label>
        </div>
      </div>
    </SchedulingDrawer>

    <Dialog
      ref="pipelineDeleteDialogRef"
      width="md"
      type="alert"
      :title="$t('CRM.SETTINGS.PIPELINES.DELETE_TITLE')"
      :description="
        $t('CRM.SETTINGS.PIPELINES.DELETE_DESCRIPTION', {
          name: pipelinePendingDelete?.name || '',
        })
      "
      :confirm-button-label="$t('CRM.SETTINGS.PIPELINES.DELETE_CONFIRM')"
      :is-loading="pipelineSaving"
      @close="pipelinePendingDelete = null"
      @confirm="deletePipeline"
    />

    <Dialog
      ref="stageDeleteDialogRef"
      width="md"
      type="alert"
      :title="$t('CRM.SETTINGS.STAGES.DELETE_TITLE')"
      :description="
        $t('CRM.SETTINGS.STAGES.DELETE_DESCRIPTION', {
          name: stagePendingDelete?.name || '',
        })
      "
      :confirm-button-label="$t('CRM.SETTINGS.STAGES.DELETE_CONFIRM')"
      :is-loading="settingsSaving"
      @close="stagePendingDelete = null"
      @confirm="deleteStage"
    />

    <Dialog
      ref="unsavedChangesDialogRef"
      width="md"
      :title="$t('CRM.SETTINGS.STAGES.UNSAVED.TITLE')"
      :description="$t('CRM.SETTINGS.STAGES.UNSAVED.DESCRIPTION')"
      :show-cancel-button="false"
      :show-confirm-button="false"
      @close="settleUnsavedDecision('stay')"
    >
      <template #footer>
        <div class="flex w-full flex-col gap-2 sm:flex-row">
          <Button
            class="w-full"
            color="slate"
            variant="faded"
            :label="$t('CRM.SETTINGS.STAGES.UNSAVED.STAY')"
            @click="settleUnsavedDecision('stay')"
          />
          <Button
            class="w-full"
            color="slate"
            variant="faded"
            :label="$t('CRM.SETTINGS.STAGES.UNSAVED.DISCARD')"
            @click="settleUnsavedDecision('discard')"
          />
          <Button
            class="w-full"
            color="blue"
            :label="$t('CRM.SETTINGS.STAGES.UNSAVED.SAVE')"
            @click="settleUnsavedDecision('save')"
          />
        </div>
      </template>
    </Dialog>
    <PipelineLeadSourceModal
      v-model="leadSourceModalOpen"
      :source-kind="activeLeadSourceKind"
      :pipeline="selectedPipeline"
      :forms="leadForms"
      @updated="fetchPipelineLeadForms"
    />
  </SettingsLayout>
</template>

<script setup>
import { computed, reactive, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import { useRoute, useRouter } from 'vue-router';

import { useAlert } from 'dashboard/composables';
import Avatar from 'dashboard/components-next/avatar/Avatar.vue';
import Button from 'dashboard/components-next/button/Button.vue';
import Dialog from 'dashboard/components-next/dialog/Dialog.vue';
import Input from 'dashboard/components-next/input/Input.vue';
import Switch from 'dashboard/components-next/switch/Switch.vue';
import TabBar from 'dashboard/components-next/tabbar/TabBar.vue';
import TextArea from 'dashboard/components-next/textarea/TextArea.vue';
import SchedulingColorPicker from 'dashboard/components-next/Scheduling/SchedulingColorPicker.vue';
import SchedulingDrawer from 'dashboard/components-next/Scheduling/SchedulingDrawer.vue';
import SchedulingDurationInput from 'dashboard/components-next/Scheduling/SchedulingDurationInput.vue';
import SchedulingFormFieldGroup from 'dashboard/components-next/Scheduling/SchedulingFormFieldGroup.vue';
import SchedulingUnifiedScheduleEditor from 'dashboard/components-next/Scheduling/SchedulingUnifiedScheduleEditor.vue';
import ProviderScheduleCard from 'dashboard/routes/dashboard/scheduling/pages/ProviderScheduleCard.vue';
import ResourceServiceStatsList from 'dashboard/routes/dashboard/scheduling/pages/ResourceServiceStatsList.vue';
import {
  DEFAULT_WORKSPACE_TIMEZONE,
  MAX_DURATION_MINUTES,
  RESOURCE_COLORS,
  WEEKDAY_VALUES,
} from 'dashboard/routes/dashboard/scheduling/constants';
import { servicesAvailableForResource } from 'dashboard/routes/dashboard/scheduling/helpers';
import {
  formatSchedulingErrorMessage,
  isDeletedFromScheduling,
  toIntegerNumeric,
  toNumeric,
} from 'dashboard/stores/scheduling/shared';
import {
  getUnavailableResourceColors,
  pickResourceColor,
} from 'dashboard/routes/dashboard/scheduling/resourceColors';
import { getEditableResourcePhotoUrl } from 'dashboard/routes/dashboard/scheduling/resourcePhotos';
import { useSchedulingReferencesStore } from 'dashboard/stores/scheduling/references';

const props = defineProps({
  modelValue: {
    type: Boolean,
    default: false,
  },
  resource: {
    type: Object,
    default: null,
  },
  showServicesTab: {
    type: Boolean,
    default: false,
  },
});

const emit = defineEmits(['update:modelValue', 'saved', 'deleted']);

const { t } = useI18n();
const route = useRoute();
const router = useRouter();
const referencesStore = useSchedulingReferencesStore();

const SCHEDULING_TIMEZONE = DEFAULT_WORKSPACE_TIMEZONE;

const activeTab = ref('profile');
const scheduleReady = ref(false);
const savingSchedule = ref(false);
const deleteDialogRef = ref(null);
let scheduleGeneration = 0;
let scheduleRowSequence = 0;

const resourceForm = reactive({
  active: true,
  color: RESOURCE_COLORS[0],
  description: '',
  id: null,
  name: '',
  photoUrl: '',
  slotDurationMin: 30,
  specialty: '',
  timezone: SCHEDULING_TIMEZONE,
});

const scheduleForm = reactive({
  inheritWorkingHoursFromAccount: true,
  breakRules: [],
  workRules: [],
});

const isEditing = computed(() => Boolean(props.resource?.id));

const currentResource = computed(() => {
  if (!props.resource?.id) return null;
  return (
    referencesStore.resources.find(
      item => Number(item.id) === Number(props.resource.id)
    ) || props.resource
  );
});

const editingImportedResource = computed(() =>
  Boolean(currentResource.value?.customAttributes?.medelement_specialist_code)
);

const allNonDeletedResources = computed(() =>
  referencesStore.resources.filter(item => !isDeletedFromScheduling(item))
);

const editorTabs = computed(() => {
  const tabs = [
    { label: t('SCHEDULING.SIDEBAR.TAB_PROFILE'), value: 'profile' },
    { label: t('SCHEDULING.SIDEBAR.TAB_SCHEDULE'), value: 'schedule' },
  ];
  if (props.showServicesTab) {
    tabs.push({
      label: t('SCHEDULING.SIDEBAR.TAB_SERVICES'),
      value: 'services',
    });
  }
  return tabs;
});

const activeEditorTabIndex = computed(() => {
  const index = editorTabs.value.findIndex(
    tab => tab.value === activeTab.value
  );
  return index >= 0 ? index : 0;
});

const resourceWorkdayOverrides = computed(() =>
  (referencesStore.workdayOverrides || []).filter(
    item => Number(item.resourceId) === Number(currentResource.value?.id)
  )
);

const resourceTimeOffs = computed(() =>
  (referencesStore.timeOffs || []).filter(
    item => Number(item.resourceId) === Number(currentResource.value?.id)
  )
);

const specialistServices = computed(() => {
  if (!currentResource.value) return [];
  const activeServices = (referencesStore.services || []).filter(
    service => service.active
  );
  return servicesAvailableForResource(activeServices, currentResource.value);
});

const formatErrorMessage = error => formatSchedulingErrorMessage(error, t);

const timeToMinute = value => {
  if (!value) return null;
  const [hours = '0', minutes = '0'] = value.split(':');
  return Number(hours) * 60 + Number(minutes);
};

const minuteToTime = minute => {
  if (minute === null || minute === undefined || minute === '') return '';
  const hours = `${Math.floor(minute / 60)}`.padStart(2, '0');
  const minutes = `${minute % 60}`.padStart(2, '0');
  return `${hours}:${minutes}`;
};

const unavailableStandardColors = computed(
  () =>
    new Set(
      getUnavailableResourceColors(
        allNonDeletedResources.value,
        RESOURCE_COLORS,
        resourceForm.id
      )
    )
);

const isStandardColorDisabled = color => {
  const normalizedColor = String(color || '')
    .trim()
    .toUpperCase();

  return (
    unavailableStandardColors.value.has(normalizedColor) &&
    resourceForm.color?.toUpperCase() !== normalizedColor
  );
};

const standardColorAriaLabel = color => {
  const suffix = isStandardColorDisabled(color)
    ? `, ${t('SCHEDULING.RESOURCES.COLOR_UNAVAILABLE')}`
    : '';

  return `${t('SCHEDULING.RESOURCES.COLOR')} ${color}${suffix}`;
};

const standardColorTitle = color => {
  if (!isStandardColorDisabled(color)) return color;
  return `${color} · ${t('SCHEDULING.RESOURCES.COLOR_UNAVAILABLE')}`;
};

const nextScheduleRowKey = () => {
  const rowKey = `editor-schedule-row-${scheduleRowSequence}`;
  scheduleRowSequence += 1;
  return rowKey;
};

const createScheduleRow = rule => {
  const nextRule = {
    active: true,
    endMinute: 18 * 60,
    startMinute: 9 * 60,
    title: '',
    ...rule,
  };

  return {
    ...nextRule,
    rowKey: nextScheduleRowKey(),
    endMinuteText: minuteToTime(nextRule.endMinute),
    startMinuteText: minuteToTime(nextRule.startMinute),
  };
};

const sortScheduleRows = rows =>
  [...rows].sort((left, right) => {
    if (left.weekday !== right.weekday) return left.weekday - right.weekday;
    const leftMin =
      timeToMinute(left.startMinuteText || minuteToTime(left.startMinute)) ?? 0;
    const rightMin =
      timeToMinute(right.startMinuteText || minuteToTime(right.startMinute)) ??
      0;
    return leftMin - rightMin;
  });

const buildDefaultWorkRules = () =>
  WEEKDAY_VALUES.map(weekday => ({
    active: ![0, 6].includes(weekday),
    endMinute: 18 * 60,
    startMinute: 9 * 60,
    weekday,
  }));

const buildWorkRows = rules =>
  WEEKDAY_VALUES.map(weekday => {
    const matched = rules.find(item => item.weekday === weekday);
    return createScheduleRow(
      matched || {
        active: false,
        endMinute: 18 * 60,
        startMinute: 9 * 60,
        weekday,
      }
    );
  });

const buildBreakRows = rules =>
  sortScheduleRows(
    (rules || [])
      .filter(item => item.active !== false)
      .map(rule => createScheduleRow({ ...rule, active: true }))
  );

const resetResourceForm = () => {
  Object.assign(resourceForm, {
    active: true,
    color: pickResourceColor(allNonDeletedResources.value, RESOURCE_COLORS),
    description: '',
    id: null,
    name: '',
    photoUrl: '',
    slotDurationMin: 30,
    specialty: '',
    timezone: SCHEDULING_TIMEZONE,
  });
};

const hydrateResourceForm = resource => {
  if (!resource) {
    resetResourceForm();
    return;
  }

  Object.assign(resourceForm, {
    active: resource.active !== false,
    color: resource.color || RESOURCE_COLORS[0],
    description: resource.description || '',
    id: resource.id,
    name: resource.name || '',
    photoUrl: getEditableResourcePhotoUrl(resource),
    slotDurationMin: resource.slotDurationMin || 30,
    specialty: resource.specialty || '',
    timezone: resource.timezone || SCHEDULING_TIMEZONE,
  });
};

const loadScheduleData = async resource => {
  if (!resource?.id || editingImportedResource.value) {
    scheduleReady.value = true;
    return;
  }

  scheduleGeneration += 1;
  const generation = scheduleGeneration;
  scheduleReady.value = false;
  scheduleForm.inheritWorkingHoursFromAccount =
    resource.inheritWorkingHoursFromAccount === true;
  scheduleForm.workRules = [];
  scheduleForm.breakRules = [];

  try {
    const [, workRules = [], breakRules = []] = await Promise.all([
      referencesStore.loadExceptions?.(),
      referencesStore.loadWorkRules?.(resource.id),
      referencesStore.loadBreakRules?.(resource.id),
    ]);
    if (generation !== scheduleGeneration || !props.modelValue) return;
    scheduleForm.workRules = buildWorkRows(
      workRules.length ? workRules : buildDefaultWorkRules()
    );
    scheduleForm.breakRules = buildBreakRows(breakRules);
    scheduleReady.value = true;
  } catch (error) {
    if (generation === scheduleGeneration) useAlert(formatErrorMessage(error));
  }
};

const addBreakRule = weekday => {
  const rows = scheduleForm.breakRules;
  const weekdayRows = rows.filter(row => row.weekday === weekday && row.active);
  const lastRow = weekdayRows[weekdayRows.length - 1];
  const lastEnd = lastRow
    ? timeToMinute(lastRow.endMinuteText || minuteToTime(lastRow.endMinute))
    : null;
  const startMinute = lastEnd ? Math.min(lastEnd + 60, 22 * 60) : 13 * 60;
  const endMinute = Math.min(startMinute + 60, 23 * 60);

  const nextRow = createScheduleRow({
    active: true,
    weekday,
    startMinute,
    endMinute,
    title: '',
  });
  scheduleForm.breakRules = sortScheduleRows([...rows, nextRow]);
};

const removeWorkRule = rowKey => {
  const target = scheduleForm.workRules.find(row => row.rowKey === rowKey);
  if (!target) return;
  const sameDay = scheduleForm.workRules.filter(
    row => row.weekday === target.weekday
  );
  if (sameDay.length <= 1) return;
  scheduleForm.workRules = scheduleForm.workRules.filter(
    row => row.rowKey !== rowKey
  );
};

const removeBreakRule = rowKey => {
  scheduleForm.breakRules = scheduleForm.breakRules.filter(
    row => row.rowKey !== rowKey
  );
};

const saveResourceOverrides = async (payloads, onDone) => {
  if (!currentResource.value || !referencesStore.saveWorkdayOverride) return;
  const generation = scheduleGeneration;
  const list = Array.isArray(payloads) ? payloads : [payloads];
  try {
    const results = await Promise.all(
      list.map(item =>
        referencesStore.saveWorkdayOverride({
          ...item,
          resource_id: toNumeric(currentResource.value.id),
        })
      )
    );
    if (
      generation !== scheduleGeneration ||
      !props.modelValue ||
      results.some(saved => saved === null)
    ) {
      return;
    }
    onDone?.();
    useAlert(t('SCHEDULING.EXCEPTIONS.SUCCESS_SAVE'));
    emit('saved', currentResource.value);
  } catch (error) {
    if (generation !== scheduleGeneration || !props.modelValue) return;
    useAlert(formatErrorMessage(error));
  }
};

const deleteResourceOverride = async id => {
  if (!referencesStore.deleteWorkdayOverride) return;
  const generation = scheduleGeneration;
  try {
    const deleted = await referencesStore.deleteWorkdayOverride(id);
    if (
      generation !== scheduleGeneration ||
      !props.modelValue ||
      deleted === false
    ) {
      return;
    }
    useAlert(t('SCHEDULING.EXCEPTIONS.SUCCESS_DELETE'));
    emit('saved', currentResource.value);
  } catch (error) {
    if (generation !== scheduleGeneration || !props.modelValue) return;
    useAlert(formatErrorMessage(error));
  }
};

const saveResourceTimeOff = async (payload, onDone) => {
  if (!currentResource.value || !referencesStore.saveTimeOff) return;
  const generation = scheduleGeneration;
  try {
    const saved = await referencesStore.saveTimeOff({
      ...payload,
      resource_id: toNumeric(currentResource.value.id),
    });
    if (
      generation !== scheduleGeneration ||
      !props.modelValue ||
      saved === null
    ) {
      return;
    }
    onDone?.();
    useAlert(t('SCHEDULING.EXCEPTIONS.SUCCESS_SAVE'));
    emit('saved', currentResource.value);
  } catch (error) {
    if (generation !== scheduleGeneration || !props.modelValue) return;
    useAlert(formatErrorMessage(error));
  }
};

const deleteResourceTimeOff = async id => {
  if (!referencesStore.deleteTimeOff) return;
  const generation = scheduleGeneration;
  try {
    const deleted = await referencesStore.deleteTimeOff(id);
    if (
      generation !== scheduleGeneration ||
      !props.modelValue ||
      deleted === false
    ) {
      return;
    }
    useAlert(t('SCHEDULING.EXCEPTIONS.SUCCESS_DELETE'));
    emit('saved', currentResource.value);
  } catch (error) {
    if (generation !== scheduleGeneration || !props.modelValue) return;
    useAlert(formatErrorMessage(error));
  }
};

const closeDrawer = () => {
  scheduleGeneration += 1;
  emit('update:modelValue', false);
};

const saveProfile = async () => {
  const generation = scheduleGeneration;
  try {
    let saved;
    if (editingImportedResource.value) {
      saved = await referencesStore.saveResource({
        id: resourceForm.id,
        specialty: resourceForm.specialty,
      });
    } else {
      saved = await referencesStore.saveResource({
        active: resourceForm.active,
        color: resourceForm.color,
        description: resourceForm.description,
        id: resourceForm.id,
        name: resourceForm.name,
        photo_url: resourceForm.photoUrl,
        slot_duration_min: toIntegerNumeric(
          resourceForm.slotDurationMin,
          'slot_duration_min'
        ),
        specialty: resourceForm.specialty,
        timezone: resourceForm.timezone,
      });
    }
    if (
      generation !== scheduleGeneration ||
      !props.modelValue ||
      saved === null
    ) {
      return;
    }
    useAlert(t('SCHEDULING.RESOURCES.SUCCESS_SAVE'));
    emit('saved', saved);
    closeDrawer();
  } catch (error) {
    if (generation !== scheduleGeneration || !props.modelValue) return;
    useAlert(formatErrorMessage(error));
  }
};

const saveSchedule = async () => {
  if (!currentResource.value || !scheduleReady.value || savingSchedule.value) {
    return;
  }

  const generation = scheduleGeneration;
  savingSchedule.value = true;
  try {
    const activeBreakRules = scheduleForm.breakRules.filter(
      rule => rule.active !== false
    );
    const saved = await referencesStore.saveResource({
      id: currentResource.value.id,
      inherit_working_hours_from_account:
        scheduleForm.inheritWorkingHoursFromAccount,
      ...(!scheduleForm.inheritWorkingHoursFromAccount && {
        work_rules: scheduleForm.workRules.map(rule => ({
          active: rule.active,
          end_minute: timeToMinute(
            rule.endMinuteText || minuteToTime(rule.endMinute)
          ),
          start_minute: timeToMinute(
            rule.startMinuteText || minuteToTime(rule.startMinute)
          ),
          weekday: rule.weekday,
        })),
        break_rules: activeBreakRules.map(rule => ({
          active: true,
          end_minute: timeToMinute(
            rule.endMinuteText || minuteToTime(rule.endMinute)
          ),
          start_minute: timeToMinute(
            rule.startMinuteText || minuteToTime(rule.startMinute)
          ),
          title: rule.title || '',
          weekday: rule.weekday,
        })),
      }),
    });
    if (
      generation !== scheduleGeneration ||
      !props.modelValue ||
      saved === null
    ) {
      return;
    }
    useAlert(t('SCHEDULING.RESOURCES.SUCCESS_SAVE'));
    emit('saved', saved);
    closeDrawer();
  } catch (error) {
    useAlert(formatErrorMessage(error));
  } finally {
    savingSchedule.value = false;
  }
};

const handleConfirm = () => {
  if (activeTab.value === 'schedule') {
    saveSchedule();
    return;
  }
  saveProfile();
};

const openDeleteDialog = () => {
  deleteDialogRef.value?.open();
};

const confirmDelete = async () => {
  if (!currentResource.value?.id) return;
  const generation = scheduleGeneration;
  try {
    const deletedId = currentResource.value.id;
    const deleted = await referencesStore.deleteResource(deletedId);
    if (
      generation !== scheduleGeneration ||
      !props.modelValue ||
      deleted === false
    ) {
      return;
    }
    deleteDialogRef.value?.close();
    useAlert(t('SCHEDULING.RESOURCES.SUCCESS_DELETE'));
    emit('deleted', deletedId);
    closeDrawer();
  } catch (error) {
    if (generation !== scheduleGeneration || !props.modelValue) return;
    useAlert(formatErrorMessage(error));
  }
};

const openServicesCatalog = () => {
  closeDrawer();
  router.push({
    name: 'catalog_services',
    params: { accountId: route.params.accountId },
  });
};

const servicePriceForSpecialist = service => {
  const prices = service.prices || [];
  const matched = prices.find(
    price =>
      price.active &&
      Number(price.resourceId) === Number(currentResource.value?.id)
  );
  if (matched && matched.price !== null && matched.price !== undefined) {
    return matched.price;
  }
  return service.defaultPrice ?? service.price ?? null;
};

const showSaveButton = computed(() => {
  if (!isEditing.value) return true;
  if (activeTab.value === 'profile') return true;
  if (activeTab.value === 'schedule' && !editingImportedResource.value) {
    return true;
  }
  return false;
});

const disableConfirm = computed(() => {
  if (activeTab.value === 'schedule') {
    return !scheduleReady.value;
  }
  return !editingImportedResource.value && !resourceForm.name.trim();
});

const drawerTitle = computed(() => {
  if (!isEditing.value) return t('SCHEDULING.RESOURCES.ADD');
  return currentResource.value?.name || t('SCHEDULING.RESOURCES.EDIT');
});

const drawerWidth = computed(() =>
  activeTab.value === 'schedule' && !editingImportedResource.value ? 'lg' : 'md'
);

watch(
  () => route.params.accountId,
  () => {
    scheduleGeneration += 1;
    deleteDialogRef.value?.close();
  }
);

watch(
  () => [props.modelValue, props.resource?.id],
  ([isOpen]) => {
    if (!isOpen) {
      scheduleGeneration += 1;
      deleteDialogRef.value?.close();
      return;
    }
    activeTab.value = 'profile';
    hydrateResourceForm(currentResource.value);
  },
  { immediate: true }
);

watch(activeTab, tab => {
  if (tab === 'schedule' && currentResource.value?.id && props.modelValue) {
    loadScheduleData(currentResource.value);
  }
});
</script>

<template>
  <SchedulingDrawer
    :model-value="modelValue"
    :width="drawerWidth"
    :title="drawerTitle"
    :description="isEditing ? t('SCHEDULING.RESOURCES.EDIT') : ''"
    :is-loading="savingSchedule || Boolean(referencesStore.ui?.isSaving)"
    @update:model-value="emit('update:modelValue', $event)"
    @close="closeDrawer"
  >
    <div
      data-testid="specialist-editor-drawer-content"
      class="flex flex-col gap-6"
    >
      <div v-if="isEditing" class="min-w-0 overflow-x-auto">
        <TabBar
          data-testid="specialist-editor-tabs"
          active-text-class="text-n-slate-12 scale-100"
          :tabs="editorTabs"
          :initial-active-tab="activeEditorTabIndex"
          @tab-changed="activeTab = $event.value"
        />
      </div>

      <div
        v-if="!isEditing || activeTab === 'profile'"
        data-testid="specialist-profile-tab"
        class="flex flex-col gap-6"
      >
        <SchedulingFormFieldGroup
          :framed="false"
          :title="t('SCHEDULING.RESOURCES.BASIC')"
          :description="t('SCHEDULING.RESOURCES.BASIC_DESCRIPTION')"
        >
          <div
            data-testid="specialist-avatar-row"
            class="flex items-center gap-4 rounded-xl border border-n-weak bg-n-surface-1 px-4 py-3"
          >
            <Avatar
              :src="resourceForm.photoUrl"
              :name="resourceForm.name || '?'"
              :size="48"
              rounded-full
            />
            <div v-if="!editingImportedResource" class="min-w-0 flex-1">
              <Input
                v-model="resourceForm.photoUrl"
                data-testid="specialist-photo-url-input"
                :label="t('SCHEDULING.UNIFIED_SCHEDULE.PHOTO_URL')"
                :placeholder="
                  t('SCHEDULING.UNIFIED_SCHEDULE.PHOTO_URL_PLACEHOLDER')
                "
              />
            </div>
            <div v-else class="min-w-0 flex-1">
              <p class="mb-0 truncate text-sm font-medium text-n-slate-12">
                {{ resourceForm.name }}
              </p>
              <p
                v-if="resourceForm.specialty"
                class="mb-0 truncate text-xs text-n-slate-11"
              >
                {{ resourceForm.specialty }}
              </p>
            </div>
          </div>

          <div class="grid gap-4 md:grid-cols-2">
            <Input
              v-if="!editingImportedResource"
              v-model="resourceForm.name"
              data-testid="specialist-name-input"
              :label="t('SCHEDULING.RESOURCES.NAME')"
            />
            <Input
              v-model="resourceForm.specialty"
              data-testid="specialist-specialty-input"
              :label="t('SCHEDULING.RESOURCES.SPECIALTY')"
            />
            <SchedulingDurationInput
              v-if="!editingImportedResource"
              v-model="resourceForm.slotDurationMin"
              min="5"
              :max="MAX_DURATION_MINUTES"
              :label="t('SCHEDULING.RESOURCES.SLOT_DURATION')"
            />
          </div>

          <div v-if="!editingImportedResource" class="grid gap-3">
            <span class="text-sm font-medium text-n-slate-12">
              {{ t('SCHEDULING.RESOURCES.COLOR') }}
            </span>
            <div class="flex flex-wrap gap-2">
              <button
                v-for="color in RESOURCE_COLORS"
                :key="color"
                type="button"
                class="relative size-8 rounded-full border-2 p-0 transition-transform hover:scale-105 disabled:cursor-not-allowed disabled:opacity-100 disabled:hover:scale-100"
                :class="[
                  resourceForm.color?.toUpperCase() === color.toUpperCase()
                    ? 'ring-2 ring-offset-2 ring-offset-n-surface-1 ring-n-slate-8 border-n-slate-9'
                    : 'border-n-container',
                  isStandardColorDisabled(color)
                    ? 'border-n-slate-8 shadow-[inset_0_0_0_1px_rgba(15,23,42,0.08)]'
                    : '',
                ]"
                :style="{ backgroundColor: color }"
                :disabled="isStandardColorDisabled(color)"
                :aria-label="standardColorAriaLabel(color)"
                :title="standardColorTitle(color)"
                @click="resourceForm.color = color"
              >
                <span
                  v-if="isStandardColorDisabled(color)"
                  class="pointer-events-none absolute -bottom-0.5 -right-0.5 flex size-4 items-center justify-center rounded-full bg-n-surface-1 text-n-slate-12 outline outline-1 outline-n-container shadow-sm"
                  aria-hidden="true"
                >
                  <span class="size-2.5 i-lucide-slash" />
                </span>
              </button>
            </div>
            <div class="grid gap-2 md:max-w-xs">
              <span class="text-sm font-medium text-n-slate-12">
                {{ t('SCHEDULING.RESOURCES.CUSTOM_COLOR') }}
              </span>
              <SchedulingColorPicker v-model="resourceForm.color" />
            </div>
          </div>
        </SchedulingFormFieldGroup>

        <SchedulingFormFieldGroup
          v-if="!editingImportedResource"
          :framed="false"
          class="border-t border-n-weak pt-6"
        >
          <TextArea
            v-model="resourceForm.description"
            auto-height
            :label="t('SCHEDULING.GENERAL.COMMENTS')"
          />
        </SchedulingFormFieldGroup>

        <div
          v-if="isEditing && !editingImportedResource"
          class="flex items-center justify-between gap-4 rounded-xl border border-n-weak bg-n-surface-1 px-4 py-3"
        >
          <div class="min-w-0">
            <p class="mb-0 text-sm font-medium text-n-slate-12">
              {{ t('SCHEDULING.SIDEBAR.STATUS_LABEL') }}
            </p>
            <p class="mb-0 mt-0.5 text-xs text-n-slate-11">
              {{
                resourceForm.active
                  ? t('SCHEDULING.SIDEBAR.STATUS_ACTIVE_HINT')
                  : t('SCHEDULING.SIDEBAR.STATUS_INACTIVE_HINT')
              }}
            </p>
          </div>
          <Switch
            v-model="resourceForm.active"
            data-testid="specialist-active-switch"
            :aria-label="t('SCHEDULING.SIDEBAR.STATUS_LABEL')"
          />
        </div>
      </div>

      <div
        v-else-if="activeTab === 'schedule'"
        data-testid="specialist-schedule-tab"
        class="flex flex-col gap-6"
      >
        <ProviderScheduleCard
          v-if="editingImportedResource && currentResource?.providerSchedule"
          :schedule="currentResource.providerSchedule"
        />
        <SchedulingUnifiedScheduleEditor
          v-else-if="!editingImportedResource"
          v-model:inherit-working-hours-from-account="
            scheduleForm.inheritWorkingHoursFromAccount
          "
          :work-rules="scheduleForm.workRules"
          :break-rules="scheduleForm.breakRules"
          :workday-overrides="resourceWorkdayOverrides"
          :time-offs="resourceTimeOffs"
          :ready="scheduleReady"
          :saving="savingSchedule"
          :timezone="SCHEDULING_TIMEZONE"
          @remove-work-rule="removeWorkRule"
          @add-break="addBreakRule"
          @remove-break="removeBreakRule"
          @save-override="saveResourceOverrides"
          @delete-override="deleteResourceOverride"
          @save-time-off="saveResourceTimeOff"
          @delete-time-off="deleteResourceTimeOff"
        />
      </div>

      <div
        v-else-if="activeTab === 'services' && showServicesTab"
        data-testid="specialist-services-tab"
        class="flex flex-col gap-4"
      >
        <ResourceServiceStatsList
          v-if="editingImportedResource && currentResource?.id"
          :resource-id="currentResource.id"
        />
        <template v-else>
          <div class="flex items-center justify-between gap-3">
            <p class="mb-0 text-sm text-n-slate-11">
              {{ t('SCHEDULING.SIDEBAR.SERVICES_DESCRIPTION') }}
            </p>
            <Button
              size="sm"
              variant="faded"
              color="slate"
              icon="i-lucide-external-link"
              :label="t('SCHEDULING.SIDEBAR.SERVICES_OPEN_CATALOG')"
              @click="openServicesCatalog"
            />
          </div>

          <div
            v-if="specialistServices.length"
            class="divide-y divide-n-weak rounded-xl border border-n-weak"
          >
            <div
              v-for="service in specialistServices"
              :key="service.id"
              class="flex items-center justify-between gap-3 px-4 py-3 text-sm"
            >
              <div class="min-w-0">
                <p class="mb-0 truncate font-medium text-n-slate-12">
                  {{ service.name }}
                </p>
                <p
                  v-if="service.durationMin"
                  class="mb-0 text-xs tabular-nums text-n-slate-11"
                >
                  {{ service.durationMin }}
                  {{ t('SCHEDULING.GENERAL.MINUTES') }}
                </p>
              </div>
              <span
                v-if="servicePriceForSpecialist(service) !== null"
                class="flex-shrink-0 text-sm font-medium tabular-nums text-n-slate-12"
              >
                {{ servicePriceForSpecialist(service) }}
              </span>
            </div>
          </div>

          <p v-else class="mb-0 text-sm text-n-slate-10">
            {{ t('SCHEDULING.SIDEBAR.SERVICES_EMPTY') }}
          </p>
        </template>
      </div>
    </div>

    <template #footer>
      <div class="flex items-center gap-2">
        <Button
          v-if="
            isEditing &&
            activeTab === 'profile' &&
            (!editingImportedResource || !currentResource?.active)
          "
          type="button"
          size="sm"
          variant="ghost"
          color="ruby"
          icon="i-lucide-trash-2"
          data-testid="delete-specialist-button"
          :label="t('SCHEDULING.GENERAL.DELETE')"
          @click="openDeleteDialog"
        />
      </div>
      <div class="flex items-center gap-2">
        <Button
          type="button"
          size="sm"
          variant="faded"
          color="slate"
          :label="t('SCHEDULING.GENERAL.CANCEL')"
          @click="closeDrawer"
        />
        <Button
          v-if="showSaveButton"
          type="button"
          size="sm"
          data-testid="save-specialist-button"
          :is-loading="savingSchedule || Boolean(referencesStore.ui?.isSaving)"
          :disabled="
            disableConfirm ||
            savingSchedule ||
            Boolean(referencesStore.ui?.isSaving)
          "
          :label="t('SCHEDULING.GENERAL.SAVE')"
          @click="handleConfirm"
        />
      </div>
    </template>
  </SchedulingDrawer>

  <Dialog
    ref="deleteDialogRef"
    width="md"
    type="alert"
    :title="t('SCHEDULING.RESOURCES.DELETE_TITLE')"
    :description="
      t('SCHEDULING.RESOURCES.DELETE_DESCRIPTION', {
        name: currentResource?.name || '',
      })
    "
    :confirm-button-label="t('SCHEDULING.RESOURCES.DELETE_CONFIRM')"
    :is-loading="Boolean(referencesStore.ui?.isSaving)"
    @confirm="confirmDelete"
  />
</template>

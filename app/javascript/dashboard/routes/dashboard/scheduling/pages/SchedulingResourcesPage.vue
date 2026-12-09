<script setup>
import {
  computed,
  inject,
  onBeforeUnmount,
  onMounted,
  reactive,
  ref,
  watch,
} from 'vue';
import { useI18n } from 'vue-i18n';
import { routeLocationKey } from 'vue-router';

import { useAlert } from 'dashboard/composables';
import Avatar from 'dashboard/components-next/avatar/Avatar.vue';
import Button from 'dashboard/components-next/button/Button.vue';
import Dialog from 'dashboard/components-next/dialog/Dialog.vue';
import Input from 'dashboard/components-next/input/Input.vue';
import Spinner from 'dashboard/components-next/spinner/Spinner.vue';
import TextArea from 'dashboard/components-next/textarea/TextArea.vue';
import SchedulingColorPicker from 'dashboard/components-next/Scheduling/SchedulingColorPicker.vue';
import SchedulingDurationInput from 'dashboard/components-next/Scheduling/SchedulingDurationInput.vue';
import SchedulingDrawer from 'dashboard/components-next/Scheduling/SchedulingDrawer.vue';
import SchedulingUnifiedScheduleEditor from 'dashboard/components-next/Scheduling/SchedulingUnifiedScheduleEditor.vue';
import SchedulingEmptyState from 'dashboard/components-next/Scheduling/SchedulingEmptyState.vue';
import SchedulingErrorState from 'dashboard/components-next/Scheduling/SchedulingErrorState.vue';
import SchedulingFormFieldGroup from 'dashboard/components-next/Scheduling/SchedulingFormFieldGroup.vue';
import SchedulingPageHeader from 'dashboard/components-next/Scheduling/SchedulingPageHeader.vue';
import ProviderScheduleCard from './ProviderScheduleCard.vue';
import ResourceServiceStatsList from './ResourceServiceStatsList.vue';
import {
  DEFAULT_WORKSPACE_TIMEZONE,
  MAX_DURATION_MINUTES,
  RESOURCE_COLORS,
  WEEKDAY_VALUES,
} from '../constants';
import {
  formatSchedulingErrorMessage,
  isDeletedFromScheduling,
  toIntegerNumeric,
  toNumeric,
} from 'dashboard/stores/scheduling/shared';
import {
  getUnavailableResourceColors,
  pickResourceColor,
} from '../resourceColors';
import {
  getEditableResourcePhotoUrl,
  getResourceDisplayPhoto,
} from '../resourcePhotos';
import { useSchedulingReferencesStore } from 'dashboard/stores/scheduling/references';

const { t } = useI18n();

const referencesStore = useSchedulingReferencesStore();
const route = routeLocationKey ? inject(routeLocationKey, null) : null;
const currentAccountId = computed(() => route?.params?.accountId ?? null);
let pageDisposed = false;
let workspaceGeneration = 0;

const createPageContextGuard = () => {
  const accountId = currentAccountId.value;
  const pageGeneration = workspaceGeneration;
  const storeGuard = referencesStore.createContextGuard?.({
    workspaceId: accountId,
  });

  return () =>
    !pageDisposed &&
    pageGeneration === workspaceGeneration &&
    currentAccountId.value === accountId &&
    (storeGuard ? storeGuard() : true);
};

const resourceDrawerOpen = ref(false);
const scheduleDrawerOpen = ref(false);
const scheduleTab = ref('work');
const activeResource = ref(null);
const resourceDeleteDialogRef = ref(null);
const resourcePendingDelete = ref(null);

const resourceForm = reactive({
  color: RESOURCE_COLORS[0],
  description: '',
  id: null,
  name: '',
  photoUrl: '',
  slotDurationMin: 30,
  specialty: '',
  timezone: 'Asia/Almaty',
});

const SCHEDULING_TIMEZONE = DEFAULT_WORKSPACE_TIMEZONE;

const scheduleForm = reactive({
  inheritWorkingHoursFromAccount: true,
  breakRules: [],
  workRules: [],
});
const scheduleReady = ref(false);
const savingSchedule = ref(false);
let scheduleGeneration = 0;

const overrideForm = reactive({
  breakEndMinute: '',
  breakStartMinute: '',
  breakTitle: '',
  date: '',
  endMinute: '18:00',
  id: null,
  startMinute: '09:00',
});

const timeOffForm = reactive({
  endsAt: '',
  id: null,
  kind: 'vacation',
  notes: '',
  startsAt: '',
  title: '',
});

const resetOverrideForm = () => {
  Object.assign(overrideForm, {
    breakEndMinute: '',
    breakStartMinute: '',
    breakTitle: '',
    date: '',
    endMinute: '18:00',
    id: null,
    startMinute: '09:00',
  });
};

const resetTimeOffForm = () => {
  Object.assign(timeOffForm, {
    endsAt: '',
    id: null,
    kind: 'vacation',
    notes: '',
    startsAt: '',
    title: '',
  });
};

watch(
  () => scheduleForm.inheritWorkingHoursFromAccount,
  inherited => {
    if (!inherited) scheduleTab.value = 'work';
    else if (['work', 'break'].includes(scheduleTab.value)) {
      scheduleTab.value = 'workday_overrides';
    }
  }
);

const duplicateWorkdays = computed(() => {
  const weekdays = scheduleForm.workRules.map(rule => rule.weekday);
  return [
    ...new Set(
      weekdays.filter((day, index) => weekdays.indexOf(day) !== index)
    ),
  ];
});

const hasDuplicateWorkdays = computed(
  () =>
    !scheduleForm.inheritWorkingHoursFromAccount &&
    duplicateWorkdays.value.length > 0
);

const resourceWorkdayOverrides = computed(() =>
  (referencesStore.workdayOverrides || []).filter(
    item => Number(item.resourceId) === Number(activeResource.value?.id)
  )
);

const resourceTimeOffs = computed(() =>
  (referencesStore.timeOffs || []).filter(
    item => Number(item.resourceId) === Number(activeResource.value?.id)
  )
);

const formatErrorMessage = error => formatSchedulingErrorMessage(error, t);

const pageErrorDescription = computed(() =>
  formatErrorMessage(referencesStore.ui.error)
);

const resourceCards = computed(() =>
  referencesStore.resources.filter(
    resource => !isDeletedFromScheduling(resource)
  )
);

const importedResource = resource =>
  Boolean(resource?.customAttributes?.medelement_specialist_code);

const editingImportedResource = computed(() =>
  importedResource(activeResource.value)
);

const defaultResourceColor = () =>
  pickResourceColor(resourceCards.value, RESOURCE_COLORS);

const unavailableStandardColors = computed(
  () =>
    new Set(
      getUnavailableResourceColors(
        resourceCards.value,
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
  if (!isStandardColorDisabled(color)) {
    return color;
  }

  return `${color} · ${t('SCHEDULING.RESOURCES.COLOR_UNAVAILABLE')}`;
};

const timeToMinute = value => {
  if (!value) return null;
  const [hours = '0', minutes = '0'] = value.split(':');
  return Number(hours) * 60 + Number(minutes);
};

const isTemplateSchedule = computed(() => {
  if (
    !activeResource.value?.customAttributes
      ?.medelement_default_work_rules_seeded_at
  ) {
    return false;
  }

  return (
    scheduleForm.workRules.length === 7 &&
    scheduleForm.workRules.every(
      rule =>
        timeToMinute(rule.startMinuteText) === 9 * 60 &&
        timeToMinute(rule.endMinuteText) ===
          (rule.weekday === 0 || rule.weekday === 6 ? 15 : 18) * 60 &&
        rule.active === (rule.weekday !== 0)
    )
  );
});

const minuteToTime = minute => {
  if (minute === null || minute === undefined || minute === '') return '';
  const hours = `${Math.floor(minute / 60)}`.padStart(2, '0');
  const minutes = `${minute % 60}`.padStart(2, '0');
  return `${hours}:${minutes}`;
};

const resetResourceForm = () => {
  Object.assign(resourceForm, {
    color: defaultResourceColor(),
    description: '',
    id: null,
    name: '',
    photoUrl: '',
    slotDurationMin: 30,
    specialty: '',
    timezone: 'Asia/Almaty',
  });
};

const buildDefaultWorkRules = () =>
  WEEKDAY_VALUES.map(weekday => ({
    active: ![0, 6].includes(weekday),
    endMinute: 18 * 60,
    startMinute: 9 * 60,
    weekday,
  }));

let scheduleRowSequence = 0;

const nextScheduleRowKey = () => {
  const rowKey = `schedule-row-${scheduleRowSequence}`;
  scheduleRowSequence += 1;
  return rowKey;
};

const createScheduleRow = rule => {
  const nextRule = {
    active: false,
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

const sortScheduleRows = rows => {
  return [...rows].sort((left, right) => {
    if (left.weekday !== right.weekday) {
      return left.weekday - right.weekday;
    }

    const leftMinute = timeToMinute(
      left.startMinuteText || minuteToTime(left.startMinute)
    );
    const rightMinute = timeToMinute(
      right.startMinuteText || minuteToTime(right.startMinute)
    );

    return (leftMinute ?? 0) - (rightMinute ?? 0);
  });
};

const defaultScheduleRuleForType = (type, weekday) => {
  if (type === 'work') {
    return {
      active: false,
      endMinute: 18 * 60,
      startMinute: 9 * 60,
      weekday,
    };
  }

  return {
    active: false,
    endMinute: 14 * 60,
    startMinute: 13 * 60,
    title: '',
    weekday,
  };
};

const buildScheduleRows = (type, rules) => {
  return WEEKDAY_VALUES.flatMap(weekday => {
    const weekdayRules = sortScheduleRows(
      rules.filter(item => item.weekday === weekday)
    );

    if (!weekdayRules.length) {
      return [createScheduleRow(defaultScheduleRuleForType(type, weekday))];
    }

    return weekdayRules.map(rule => createScheduleRow(rule));
  });
};

const scheduleRulesForType = type => {
  return type === 'work' ? scheduleForm.workRules : scheduleForm.breakRules;
};

const replaceScheduleRules = (type, rows) => {
  if (type === 'work') {
    scheduleForm.workRules = rows;
    return;
  }

  scheduleForm.breakRules = rows;
};

const addBreakRule = weekday => {
  const rows = scheduleForm.breakRules;
  const weekdayRows = rows.filter(row => row.weekday === weekday);
  const lastWeekdayRow = weekdayRows[weekdayRows.length - 1];
  const defaultRule = defaultScheduleRuleForType('break', weekday);
  const nextRow = createScheduleRow({
    ...defaultRule,
    active: true,
    endMinute:
      timeToMinute(
        lastWeekdayRow?.endMinuteText || minuteToTime(lastWeekdayRow?.endMinute)
      ) ?? defaultRule.endMinute,
    startMinute:
      timeToMinute(
        lastWeekdayRow?.startMinuteText ||
          minuteToTime(lastWeekdayRow?.startMinute)
      ) ?? defaultRule.startMinute,
    title: lastWeekdayRow?.title ?? defaultRule.title,
  });

  scheduleForm.breakRules = sortScheduleRows([...rows, nextRow]);
};

const removeScheduleRule = (type, rowKey) => {
  const rows = scheduleRulesForType(type);
  const targetRow = rows.find(row => row.rowKey === rowKey);

  if (!targetRow) return;

  if (type === 'break') {
    replaceScheduleRules(
      type,
      rows.filter(row => row.rowKey !== rowKey)
    );
    return;
  }

  const weekdayRows = rows.filter(row => row.weekday === targetRow.weekday);
  if (weekdayRows.length === 1) {
    replaceScheduleRules(
      type,
      rows.map(row =>
        row.rowKey === rowKey
          ? createScheduleRow(defaultScheduleRuleForType(type, row.weekday))
          : row
      )
    );
    return;
  }

  replaceScheduleRules(
    type,
    rows.filter(row => row.rowKey !== rowKey)
  );
};

const profilePhoto = resource => {
  return getResourceDisplayPhoto(resource);
};

const openCreateResource = () => {
  activeResource.value = null;
  resetResourceForm();
  resourceDrawerOpen.value = true;
};

const openEditResource = resource => {
  activeResource.value = resource;
  Object.assign(resourceForm, {
    color: resource.color || RESOURCE_COLORS[0],
    description: resource.description || '',
    id: resource.id,
    name: resource.name,
    photoUrl: getEditableResourcePhotoUrl(resource),
    slotDurationMin: resource.slotDurationMin || 30,
    specialty: resource.specialty || '',
    timezone: resource.timezone || 'Asia/Almaty',
  });
  resourceDrawerOpen.value = true;
};

const closeResourceDrawer = () => {
  resourceDrawerOpen.value = false;
  activeResource.value = null;
  resetResourceForm();
};

const saveResource = async () => {
  const isActive = createPageContextGuard();
  try {
    if (editingImportedResource.value) {
      const saved = await referencesStore.saveResource({
        id: resourceForm.id,
        specialty: resourceForm.specialty,
      });
      if (!isActive() || saved === null) return;
      closeResourceDrawer();
      useAlert(t('SCHEDULING.RESOURCES.SUCCESS_SAVE'));
      return;
    }

    const saved = await referencesStore.saveResource({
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
    if (!isActive() || saved === null) return;
    closeResourceDrawer();
    useAlert(t('SCHEDULING.RESOURCES.SUCCESS_SAVE'));
  } catch (error) {
    if (isActive()) useAlert(formatErrorMessage(error));
  }
};

const toggleResourceActive = async resource => {
  const isActive = createPageContextGuard();
  try {
    const saved = await referencesStore.saveResource({
      active: !resource.active,
      id: resource.id,
    });
    if (!isActive() || saved === null) return;
    useAlert(t('SCHEDULING.RESOURCES.SUCCESS_SAVE'));
  } catch (error) {
    if (isActive()) useAlert(formatErrorMessage(error));
  }
};

const openDeleteResourceDialog = resource => {
  resourcePendingDelete.value = resource;
  resourceDeleteDialogRef.value?.open();
};

const closeDeleteResourceDialog = () => {
  resourcePendingDelete.value = null;
};

const deleteResource = async () => {
  if (!resourcePendingDelete.value) return;

  const targetId = resourcePendingDelete.value.id;
  const isActive = createPageContextGuard();
  try {
    const deleted = await referencesStore.deleteResource(targetId);
    if (!isActive() || deleted === false) return;
    resourceDeleteDialogRef.value?.close();
    useAlert(t('SCHEDULING.RESOURCES.SUCCESS_DELETE'));
  } catch (error) {
    if (isActive()) useAlert(formatErrorMessage(error));
  }
};

const saveResourceOverride = async (payloads, onDone) => {
  if (!activeResource.value || !referencesStore.saveWorkdayOverride) return;
  const isActive = createPageContextGuard();
  const list = Array.isArray(payloads) ? payloads : [payloads];
  try {
    const results = await Promise.all(
      list.map(item =>
        referencesStore.saveWorkdayOverride({
          ...item,
          resource_id: toNumeric(activeResource.value.id),
        })
      )
    );
    if (!isActive() || results.some(saved => saved === null)) return;
    onDone?.();
    useAlert(t('SCHEDULING.EXCEPTIONS.SUCCESS_SAVE'));
  } catch (error) {
    if (isActive()) useAlert(formatErrorMessage(error));
  }
};

const deleteResourceOverride = async id => {
  if (!referencesStore.deleteWorkdayOverride) return;
  const isActive = createPageContextGuard();
  try {
    const deleted = await referencesStore.deleteWorkdayOverride(id);
    if (!isActive() || deleted === false) return;
    if (overrideForm.id === id) resetOverrideForm();
    useAlert(t('SCHEDULING.EXCEPTIONS.SUCCESS_DELETE'));
  } catch (error) {
    if (isActive()) useAlert(formatErrorMessage(error));
  }
};

const saveResourceTimeOff = async (payload, onDone) => {
  if (!activeResource.value || !referencesStore.saveTimeOff) return;
  const isActive = createPageContextGuard();
  try {
    const saved = await referencesStore.saveTimeOff({
      ...payload,
      resource_id: toNumeric(activeResource.value.id),
    });
    if (!isActive() || saved === null) return;
    onDone?.();
    useAlert(t('SCHEDULING.EXCEPTIONS.SUCCESS_SAVE'));
  } catch (error) {
    if (isActive()) useAlert(formatErrorMessage(error));
  }
};

const deleteResourceTimeOff = async id => {
  if (!referencesStore.deleteTimeOff) return;
  const isActive = createPageContextGuard();
  try {
    const deleted = await referencesStore.deleteTimeOff(id);
    if (!isActive() || deleted === false) return;
    if (timeOffForm.id === id) resetTimeOffForm();
    useAlert(t('SCHEDULING.EXCEPTIONS.SUCCESS_DELETE'));
  } catch (error) {
    if (isActive()) useAlert(formatErrorMessage(error));
  }
};

const openScheduleEditor = async resource => {
  scheduleGeneration += 1;
  const generation = scheduleGeneration;
  const isActive = createPageContextGuard();
  activeResource.value = resource;
  scheduleReady.value = false;
  scheduleForm.inheritWorkingHoursFromAccount =
    resource.inheritWorkingHoursFromAccount === true;
  scheduleForm.workRules = [];
  scheduleForm.breakRules = [];
  scheduleDrawerOpen.value = true;
  resetOverrideForm();
  resetTimeOffForm();
  scheduleTab.value = resource.inheritWorkingHoursFromAccount
    ? 'workday_overrides'
    : 'work';

  try {
    const [, workRules = [], breakRules = []] = await Promise.all([
      referencesStore.loadExceptions?.(),
      referencesStore.loadWorkRules?.(resource.id),
      referencesStore.loadBreakRules?.(resource.id),
    ]);
    if (
      !isActive() ||
      generation !== scheduleGeneration ||
      !scheduleDrawerOpen.value
    )
      return;
    scheduleForm.workRules = buildScheduleRows(
      'work',
      workRules.length ? workRules : buildDefaultWorkRules()
    );
    scheduleForm.breakRules = sortScheduleRows(
      (breakRules || [])
        .filter(item => item.active !== false)
        .map(rule => createScheduleRow({ ...rule, active: true }))
    );
    scheduleReady.value = true;
  } catch (error) {
    if (isActive() && generation === scheduleGeneration)
      useAlert(formatErrorMessage(error));
  }
};

const closeScheduleDrawer = () => {
  scheduleGeneration += 1;
  scheduleReady.value = false;
  savingSchedule.value = false;
  scheduleDrawerOpen.value = false;
  activeResource.value = null;
  scheduleForm.workRules = [];
  scheduleForm.breakRules = [];
  resetOverrideForm();
  resetTimeOffForm();
};

const saveSchedule = async () => {
  if (
    !activeResource.value ||
    !scheduleReady.value ||
    savingSchedule.value ||
    hasDuplicateWorkdays.value
  )
    return;

  const generation = scheduleGeneration;
  const isActive = createPageContextGuard();
  savingSchedule.value = true;
  try {
    const saved = await referencesStore.saveResource({
      id: activeResource.value.id,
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
        break_rules: scheduleForm.breakRules
          .filter(rule => rule.active !== false)
          .map(rule => ({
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
      !isActive() ||
      generation !== scheduleGeneration ||
      !scheduleDrawerOpen.value ||
      saved === null
    )
      return;
    closeScheduleDrawer();
    useAlert(t('SCHEDULING.RESOURCES.SUCCESS_SAVE'));
  } catch (error) {
    if (isActive() && generation === scheduleGeneration)
      useAlert(formatErrorMessage(error));
  } finally {
    if (generation === scheduleGeneration) savingSchedule.value = false;
  }
};

const loadPageData = async () => {
  referencesStore.syncWorkspaceContext?.(currentAccountId.value);
  await Promise.all([
    referencesStore.loadResources({ include_inactive: true }),
  ]);
};

watch(currentAccountId, (nextAccountId, previousAccountId) => {
  if (nextAccountId !== previousAccountId) {
    workspaceGeneration += 1;
    closeResourceDrawer();
    closeScheduleDrawer();
    resourceDeleteDialogRef.value?.close();
    closeDeleteResourceDialog();
    loadPageData();
  }
});

onMounted(loadPageData);

onBeforeUnmount(() => {
  pageDisposed = true;
  workspaceGeneration += 1;
  closeResourceDrawer();
  closeScheduleDrawer();
  resourceDeleteDialogRef.value?.close();
  closeDeleteResourceDialog();
  referencesStore.invalidateContext?.();
});
</script>

<template>
  <section class="flex flex-col flex-1 min-h-0 overflow-y-auto bg-n-surface-1">
    <SchedulingPageHeader :title="$t('SCHEDULING.NAV.RESOURCES')">
      <template #actions>
        <Button
          size="sm"
          icon="i-lucide-plus"
          :label="$t('SCHEDULING.RESOURCES.ADD')"
          @click="openCreateResource"
        />
      </template>
    </SchedulingPageHeader>

    <div class="flex flex-col gap-4 px-6 pb-8 pt-3">
      <div
        v-if="referencesStore.ui.isLoadingResources"
        class="flex justify-center py-16"
      >
        <Spinner class="!w-8 !h-8" />
      </div>

      <SchedulingErrorState
        v-else-if="referencesStore.ui.error"
        :title="$t('SCHEDULING.GENERAL.ERROR_TITLE')"
        :description="pageErrorDescription"
        @retry="loadPageData"
      />

      <SchedulingEmptyState
        v-else-if="resourceCards.length === 0"
        :title="$t('SCHEDULING.RESOURCES.EMPTY_TITLE')"
        :description="$t('SCHEDULING.RESOURCES.EMPTY_DESCRIPTION')"
        :action-label="$t('SCHEDULING.RESOURCES.ADD')"
        @action="openCreateResource"
      />

      <div v-else class="grid grid-cols-1 gap-4 md:grid-cols-2 lg:grid-cols-4">
        <article
          v-for="resource in resourceCards"
          :key="resource.id"
          class="flex min-h-[15rem] flex-col gap-3 rounded-xl border border-n-weak bg-n-solid-2 p-4"
        >
          <div class="flex items-start gap-3">
            <div class="flex min-w-0 items-start gap-3">
              <Avatar
                :name="resource.name"
                :src="profilePhoto(resource)"
                :size="52"
                rounded-full
              />
              <div class="min-w-0">
                <h3 class="mb-0 truncate text-sm font-semibold text-n-slate-12">
                  {{ resource.name }}
                </h3>
                <div
                  class="mt-1 flex items-center gap-1.5 text-xs text-n-slate-11"
                >
                  <span
                    class="inline-block size-2.5 shrink-0 rounded-full"
                    :style="{
                      backgroundColor: resource.color || RESOURCE_COLORS[0],
                    }"
                  />
                  <p class="mb-0 truncate">
                    {{
                      resource.specialty ||
                      $t('SCHEDULING.RESOURCES.NO_SPECIALTY')
                    }}
                  </p>
                </div>
              </div>
            </div>
          </div>

          <div class="grid grid-cols-1 gap-2 text-sm">
            <div
              class="flex items-center justify-between gap-3 border-b border-n-weak py-2"
            >
              <span class="text-xs text-n-slate-10">
                {{ $t('SCHEDULING.RESOURCES.SLOT_DURATION') }}
              </span>
              <span class="text-sm font-medium tabular-nums text-n-slate-12">
                {{ resource.slotDurationMin }}
                {{ $t('SCHEDULING.GENERAL.MINUTES') }}
              </span>
            </div>
          </div>

          <p
            v-if="resource.description"
            class="mb-0 max-h-10 overflow-hidden text-xs leading-5 text-n-slate-11"
          >
            {{ resource.description }}
          </p>

          <ProviderScheduleCard
            v-if="resource.providerSchedule"
            :schedule="resource.providerSchedule"
          />

          <div class="mt-auto flex items-center justify-between gap-3">
            <div class="inline-flex items-center">
              <span
                class="rounded-full px-2 py-1 text-[11px] font-medium"
                :class="
                  resource.active
                    ? 'bg-n-teal-3 text-n-teal-11'
                    : 'bg-n-alpha-black2 text-n-slate-10'
                "
              >
                {{
                  resource.active
                    ? $t('SCHEDULING.GENERAL.ACTIVE')
                    : $t('SCHEDULING.GENERAL.INACTIVE')
                }}
              </span>
            </div>

            <div class="flex items-center gap-1">
              <Button
                size="sm"
                variant="ghost"
                color="slate"
                icon="i-lucide-pencil"
                :aria-label="$t('SCHEDULING.GENERAL.EDIT')"
                :title="$t('SCHEDULING.GENERAL.EDIT')"
                @click="openEditResource(resource)"
              />
              <Button
                v-if="!importedResource(resource)"
                size="sm"
                variant="ghost"
                color="slate"
                icon="i-lucide-calendar-days"
                :aria-label="$t('SCHEDULING.RESOURCES.EDIT_SCHEDULE')"
                :title="$t('SCHEDULING.RESOURCES.EDIT_SCHEDULE')"
                @click="openScheduleEditor(resource)"
              />
              <Button
                v-if="!importedResource(resource)"
                size="sm"
                variant="ghost"
                color="slate"
                icon="i-lucide-power"
                :aria-label="
                  resource.active
                    ? $t('SCHEDULING.GENERAL.DEACTIVATE')
                    : $t('SCHEDULING.GENERAL.ACTIVATE')
                "
                :title="
                  resource.active
                    ? $t('SCHEDULING.GENERAL.DEACTIVATE')
                    : $t('SCHEDULING.GENERAL.ACTIVATE')
                "
                @click="toggleResourceActive(resource)"
              />
              <Button
                v-if="!importedResource(resource) || !resource.active"
                size="sm"
                variant="ghost"
                color="ruby"
                icon="i-lucide-trash-2"
                :aria-label="$t('SCHEDULING.GENERAL.DELETE')"
                :title="$t('SCHEDULING.GENERAL.DELETE')"
                @click="openDeleteResourceDialog(resource)"
              />
            </div>
          </div>
        </article>
      </div>
    </div>

    <SchedulingDrawer
      v-model="resourceDrawerOpen"
      width="md"
      :title="
        resourceForm.id
          ? $t('SCHEDULING.RESOURCES.EDIT')
          : $t('SCHEDULING.RESOURCES.ADD')
      "
      :confirm-label="$t('SCHEDULING.GENERAL.SAVE')"
      :is-loading="referencesStore.ui.isSaving"
      :disable-confirm="!editingImportedResource && !resourceForm.name"
      @close="closeResourceDrawer"
      @confirm="saveResource"
    >
      <div class="flex flex-col gap-6">
        <SchedulingFormFieldGroup
          :framed="false"
          :title="$t('SCHEDULING.RESOURCES.BASIC')"
          :description="$t('SCHEDULING.RESOURCES.BASIC_DESCRIPTION')"
        >
          <div class="grid gap-4 md:grid-cols-2">
            <Input
              v-if="!editingImportedResource"
              v-model="resourceForm.name"
              :label="$t('SCHEDULING.RESOURCES.NAME')"
            />
            <Input
              v-model="resourceForm.specialty"
              :label="$t('SCHEDULING.RESOURCES.SPECIALTY')"
            />
            <SchedulingDurationInput
              v-if="!editingImportedResource"
              v-model="resourceForm.slotDurationMin"
              min="5"
              :max="MAX_DURATION_MINUTES"
              :label="$t('SCHEDULING.RESOURCES.SLOT_DURATION')"
            />
          </div>

          <div v-if="!editingImportedResource" class="grid gap-3">
            <span class="text-sm font-medium text-n-slate-12">
              {{ $t('SCHEDULING.RESOURCES.COLOR') }}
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
                {{ $t('SCHEDULING.RESOURCES.CUSTOM_COLOR') }}
              </span>
              <SchedulingColorPicker v-model="resourceForm.color" />
            </div>
          </div>
        </SchedulingFormFieldGroup>

        <ResourceServiceStatsList
          v-if="editingImportedResource && resourceForm.id"
          :resource-id="resourceForm.id"
          class="border-t border-n-weak pt-6"
        />

        <SchedulingFormFieldGroup
          v-if="!editingImportedResource"
          :framed="false"
          class="border-t border-n-weak pt-6"
        >
          <TextArea
            v-model="resourceForm.description"
            auto-height
            :label="$t('SCHEDULING.GENERAL.COMMENTS')"
          />
        </SchedulingFormFieldGroup>
      </div>
    </SchedulingDrawer>

    <SchedulingDrawer
      v-model="scheduleDrawerOpen"
      width="lg"
      :title="
        $t('SCHEDULING.RESOURCES.SCHEDULE_TITLE', {
          name: activeResource?.name || '',
        })
      "
      :confirm-label="$t('SCHEDULING.GENERAL.SAVE')"
      :is-loading="savingSchedule || referencesStore.ui.isSaving"
      :disable-confirm="!scheduleReady || hasDuplicateWorkdays"
      @close="closeScheduleDrawer"
      @confirm="saveSchedule"
    >
      <div class="flex flex-col gap-6">
        <p v-if="isTemplateSchedule" class="mb-0 text-sm text-n-slate-11">
          {{ $t('SCHEDULING.RESOURCES.MEDELEMENT_TEMPLATE_HINT') }}
        </p>
        <SchedulingUnifiedScheduleEditor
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
          @remove-work-rule="removeScheduleRule('work', $event)"
          @add-break="addBreakRule"
          @remove-break="removeScheduleRule('break', $event)"
          @save-override="saveResourceOverride"
          @delete-override="deleteResourceOverride"
          @save-time-off="saveResourceTimeOff"
          @delete-time-off="deleteResourceTimeOff"
        />
      </div>
    </SchedulingDrawer>

    <Dialog
      ref="resourceDeleteDialogRef"
      width="md"
      type="alert"
      :title="$t('SCHEDULING.RESOURCES.DELETE_TITLE')"
      :description="
        $t('SCHEDULING.RESOURCES.DELETE_DESCRIPTION', {
          name: resourcePendingDelete?.name || '',
        })
      "
      :confirm-button-label="$t('SCHEDULING.RESOURCES.DELETE_CONFIRM')"
      :is-loading="referencesStore.ui.isSaving"
      @close="closeDeleteResourceDialog"
      @confirm="deleteResource"
    />
  </section>
</template>

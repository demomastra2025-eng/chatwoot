<script setup>
import { computed, reactive, ref } from 'vue';
import { useI18n } from 'vue-i18n';

import Button from 'dashboard/components-next/button/Button.vue';
import Input from 'dashboard/components-next/input/Input.vue';
import Switch from 'dashboard/components-next/switch/Switch.vue';
import SchedulingDateTimeField from 'dashboard/components-next/Scheduling/SchedulingDateTimeField.vue';
import {
  DEFAULT_WORKSPACE_TIMEZONE,
  WEEKDAY_VALUES,
} from 'dashboard/routes/dashboard/scheduling/constants';
import {
  fromDateTimeInputValue,
  toDateTimeInputValue,
} from 'dashboard/routes/dashboard/scheduling/helpers';

const props = defineProps({
  inheritWorkingHoursFromAccount: {
    type: Boolean,
    default: true,
  },
  workRules: {
    type: Array,
    default: () => [],
  },
  breakRules: {
    type: Array,
    default: () => [],
  },
  workdayOverrides: {
    type: Array,
    default: () => [],
  },
  timeOffs: {
    type: Array,
    default: () => [],
  },
  ready: {
    type: Boolean,
    default: true,
  },
  saving: {
    type: Boolean,
    default: false,
  },
  timezone: {
    type: String,
    default: DEFAULT_WORKSPACE_TIMEZONE,
  },
});

const emit = defineEmits([
  'update:inheritWorkingHoursFromAccount',
  'removeWorkRule',
  'addBreak',
  'removeBreak',
  'saveOverride',
  'deleteOverride',
  'saveTimeOff',
  'deleteTimeOff',
]);

const { t, locale } = useI18n();

const MAX_OVERRIDE_RANGE_DAYS = 31;

const exceptionFormOpen = ref(false);
const exceptionError = ref('');
const exceptionForm = reactive({
  id: null,
  originalType: null,
  originalKind: null,
  mode: 'time_off',
  dateStart: '',
  dateEnd: '',
  startTime: '10:00',
  endTime: '15:00',
  reason: '',
});

const timeToMinute = value => {
  if (!value) return null;
  const [hours = '0', minutes = '0'] = String(value).split(':');
  return Number(hours) * 60 + Number(minutes);
};

const minuteToTime = minute => {
  if (minute === null || minute === undefined || minute === '') return '';
  const hours = `${Math.floor(minute / 60)}`.padStart(2, '0');
  const minutes = `${minute % 60}`.padStart(2, '0');
  return `${hours}:${minutes}`;
};

const formatMinuteRange = (startMinute, endMinute) => {
  if (startMinute === null || startMinute === undefined) return '—';
  if (endMinute === null || endMinute === undefined) return '—';
  return `${minuteToTime(startMinute)} – ${minuteToTime(endMinute)}`;
};

const shortWeekdayLabel = weekday => t(`SCHEDULING.WEEKDAYS_SHORT.${weekday}`);

const workRulesByWeekday = computed(() => {
  const map = new Map();
  props.workRules.forEach(rule => {
    if (!map.has(rule.weekday)) map.set(rule.weekday, []);
    map.get(rule.weekday).push(rule);
  });
  return map;
});

const hasDuplicateWorkdays = computed(() =>
  Array.from(workRulesByWeekday.value.values()).some(rules => rules.length > 1)
);

const activeBreaksByWeekday = computed(() => {
  const map = new Map();
  WEEKDAY_VALUES.forEach(day => map.set(day, []));
  props.breakRules.forEach(rule => {
    if (!rule.active) return;
    if (!map.has(rule.weekday)) map.set(rule.weekday, []);
    map.get(rule.weekday).push(rule);
  });
  return map;
});

const weekdayRows = computed(() =>
  WEEKDAY_VALUES.map(weekday => {
    const allWorkRules = workRulesByWeekday.value.get(weekday) || [];
    return {
      weekday,
      label: shortWeekdayLabel(weekday),
      workRule: allWorkRules[0] || null,
      duplicateWorkRules: allWorkRules.slice(1),
      breaks: activeBreaksByWeekday.value.get(weekday) || [],
    };
  }).filter(entry => Boolean(entry.workRule))
);

const extractDatePart = isoValue => {
  if (!isoValue) return '';
  const local = toDateTimeInputValue(isoValue, props.timezone);
  return local ? local.slice(0, 10) : '';
};

const formatDateReadable = isoDate => {
  if (!isoDate || !/^\d{4}-\d{2}-\d{2}$/.test(isoDate)) return isoDate || '';
  try {
    const [year, month, day] = isoDate.split('-').map(Number);
    const date = new Date(Date.UTC(year, month - 1, day));
    return new Intl.DateTimeFormat(locale.value || 'ru', {
      day: 'numeric',
      month: 'short',
      year: 'numeric',
      timeZone: 'UTC',
    }).format(date);
  } catch {
    return isoDate;
  }
};

const formatDateRangeReadable = (startDate, endDate) => {
  if (!startDate) return '—';
  if (!endDate || endDate === startDate) return formatDateReadable(startDate);
  try {
    const [sy, sm, sd] = startDate.split('-').map(Number);
    const [ey, em, ed] = endDate.split('-').map(Number);
    if (sy === ey && sm === em) {
      const endFormatted = new Intl.DateTimeFormat(locale.value || 'ru', {
        day: 'numeric',
        month: 'short',
        year: 'numeric',
        timeZone: 'UTC',
      }).format(new Date(Date.UTC(ey, em - 1, ed)));
      return `${sd}–${endFormatted}`;
    }
    return `${formatDateReadable(startDate)} – ${formatDateReadable(endDate)}`;
  } catch {
    return `${startDate} – ${endDate}`;
  }
};

const unifiedExceptions = computed(() => {
  const overrideItems = (props.workdayOverrides || []).map(item => ({
    key: `override-${item.id}`,
    id: item.id,
    type: 'override',
    sortDate: item.date || '',
    dateLabel: formatDateReadable(item.date),
    hoursLabel: formatMinuteRange(item.startMinute, item.endMinute),
    note: item.breakTitle || '',
    raw: item,
  }));

  const timeOffItems = (props.timeOffs || []).map(item => {
    const startDate = extractDatePart(item.startsAt);
    const endDate = extractDatePart(item.endsAt);
    return {
      key: `timeoff-${item.id}`,
      id: item.id,
      type: 'time_off',
      sortDate: startDate || '',
      dateLabel: formatDateRangeReadable(startDate, endDate),
      hoursLabel: '',
      note: item.title || item.notes || '',
      raw: item,
    };
  });

  return [...overrideItems, ...timeOffItems].sort((a, b) => {
    if (a.sortDate !== b.sortDate) {
      return a.sortDate.localeCompare(b.sortDate);
    }
    return Number(a.id || 0) - Number(b.id || 0);
  });
});

const resetExceptionForm = () => {
  exceptionError.value = '';
  Object.assign(exceptionForm, {
    id: null,
    originalType: null,
    originalKind: null,
    mode: 'time_off',
    dateStart: '',
    dateEnd: '',
    startTime: '10:00',
    endTime: '15:00',
    reason: '',
  });
};

const openNewExceptionForm = () => {
  resetExceptionForm();
  exceptionFormOpen.value = true;
};

const closeExceptionForm = () => {
  exceptionFormOpen.value = false;
  resetExceptionForm();
};

const editException = item => {
  resetExceptionForm();
  if (item.type === 'override') {
    const raw = item.raw;
    Object.assign(exceptionForm, {
      id: raw.id,
      originalType: 'override',
      originalKind: null,
      mode: 'override',
      dateStart: raw.date || '',
      dateEnd: raw.date || '',
      startTime: minuteToTime(raw.startMinute) || '10:00',
      endTime: minuteToTime(raw.endMinute) || '15:00',
      reason: raw.breakTitle || '',
    });
  } else {
    const raw = item.raw;
    Object.assign(exceptionForm, {
      id: raw.id,
      originalType: 'time_off',
      originalKind: raw.kind || null,
      mode: 'time_off',
      dateStart: extractDatePart(raw.startsAt),
      dateEnd: extractDatePart(raw.endsAt),
      startTime: '10:00',
      endTime: '15:00',
      reason: raw.title || raw.notes || '',
    });
  }
  exceptionFormOpen.value = true;
};

const expandDateRange = (startDate, endDate) => {
  const effectiveEnd = endDate || startDate;
  const [sy, sm, sd] = startDate.split('-').map(Number);
  const [ey, em, ed] = effectiveEnd.split('-').map(Number);
  const startUtc = Date.UTC(sy, sm - 1, sd);
  const endUtc = Date.UTC(ey, em - 1, ed);
  if (endUtc < startUtc) return null;

  const dates = [];
  const dayMs = 24 * 60 * 60 * 1000;
  for (let ts = startUtc; ts <= endUtc; ts += dayMs) {
    const d = new Date(ts);
    const yyyy = d.getUTCFullYear();
    const mm = `${d.getUTCMonth() + 1}`.padStart(2, '0');
    const dd = `${d.getUTCDate()}`.padStart(2, '0');
    dates.push(`${yyyy}-${mm}-${dd}`);
    if (dates.length > MAX_OVERRIDE_RANGE_DAYS) return 'TOO_LONG';
  }
  return dates;
};

const submitExceptionForm = () => {
  exceptionError.value = '';
  const startDate = String(exceptionForm.dateStart || '').trim();
  const endDate = String(exceptionForm.dateEnd || '').trim() || startDate;

  if (!startDate) {
    exceptionError.value = t('SCHEDULING.UNIFIED_SCHEDULE.DATE_REQUIRED');
    return;
  }

  if (endDate < startDate) {
    exceptionError.value = t('SCHEDULING.UNIFIED_SCHEDULE.DATE_RANGE_INVALID');
    return;
  }

  if (exceptionForm.mode === 'time_off') {
    const isMultiDay = endDate !== startDate;
    const reasonText = String(exceptionForm.reason || '').trim();
    const payload = {
      id: exceptionForm.originalType === 'time_off' ? exceptionForm.id : null,
      kind: exceptionForm.originalKind || (isMultiDay ? 'vacation' : 'day_off'),
      title: reasonText,
      notes: reasonText,
      starts_at: fromDateTimeInputValue(`${startDate}T00:00`, props.timezone),
      ends_at: fromDateTimeInputValue(`${endDate}T23:59`, props.timezone),
    };
    emit('saveTimeOff', payload, () => {
      closeExceptionForm();
    });
    return;
  }

  const dates = expandDateRange(startDate, endDate);
  if (dates === null) {
    exceptionError.value = t('SCHEDULING.UNIFIED_SCHEDULE.DATE_RANGE_INVALID');
    return;
  }
  if (dates === 'TOO_LONG') {
    exceptionError.value = t('SCHEDULING.UNIFIED_SCHEDULE.DATE_RANGE_TOO_LONG');
    return;
  }

  const startMinute = timeToMinute(exceptionForm.startTime);
  const endMinute = timeToMinute(exceptionForm.endTime);

  const payloads = dates.map(date => {
    const existingForDate = (props.workdayOverrides || []).find(
      item => item.date === date
    );
    const id =
      exceptionForm.originalType === 'override' && dates.length === 1
        ? exceptionForm.id
        : existingForDate?.id || null;
    return {
      id,
      date,
      start_minute: startMinute,
      end_minute: endMinute,
      break_title: String(exceptionForm.reason || '').trim(),
    };
  });

  emit('saveOverride', payloads, () => {
    closeExceptionForm();
  });
};

const deleteException = item => {
  if (item.type === 'override') {
    if (
      exceptionForm.originalType === 'override' &&
      exceptionForm.id === item.id
    ) {
      closeExceptionForm();
    }
    emit('deleteOverride', item.id);
  } else {
    if (
      exceptionForm.originalType === 'time_off' &&
      exceptionForm.id === item.id
    ) {
      closeExceptionForm();
    }
    emit('deleteTimeOff', item.id);
  }
};
</script>

<template>
  <div data-testid="unified-schedule-editor" class="flex flex-col gap-6">
    <!-- Block 1: Regular Week (Mon–Sun) -->
    <section
      data-testid="schedule-weekly-block"
      class="overflow-hidden rounded-xl border border-n-weak bg-n-surface-1"
    >
      <div
        class="flex flex-wrap items-center justify-between gap-3 border-b border-n-weak bg-n-solid-2/60 px-4 py-3"
      >
        <div class="min-w-0">
          <h4 class="mb-0 text-sm font-semibold text-n-slate-12">
            {{ t('SCHEDULING.UNIFIED_SCHEDULE.WEEKLY_TITLE') }}
          </h4>
        </div>
        <label
          class="inline-flex cursor-pointer items-center gap-2.5 text-sm font-medium text-n-slate-12"
        >
          <Switch
            :model-value="inheritWorkingHoursFromAccount"
            data-testid="schedule-inherit-switch"
            :disabled="!ready || saving"
            :aria-label="t('SCHEDULING.UNIFIED_SCHEDULE.FOLLOW_COMPANY')"
            @update:model-value="
              emit('update:inheritWorkingHoursFromAccount', $event)
            "
          />
          <span>{{ t('SCHEDULING.UNIFIED_SCHEDULE.FOLLOW_COMPANY') }}</span>
        </label>
      </div>

      <div
        v-if="inheritWorkingHoursFromAccount"
        data-testid="schedule-inherit-notice"
        class="px-4 py-4 text-sm text-n-slate-11"
      >
        {{ t('SCHEDULING.UNIFIED_SCHEDULE.FOLLOW_COMPANY_HINT') }}
      </div>

      <div v-else class="divide-y divide-n-weak">
        <div
          v-if="hasDuplicateWorkdays"
          data-testid="schedule-duplicate-workdays-warning"
          class="bg-n-amber-2/60 px-4 py-2.5 text-xs text-n-amber-11"
        >
          {{ t('SCHEDULING.RESOURCES.DUPLICATE_WORKDAYS') }}
        </div>
        <div
          v-for="row in weekdayRows"
          :key="row.weekday"
          data-testid="schedule-weekday-row"
          :data-weekday="row.weekday"
          class="flex flex-col gap-2 px-4 py-2.5"
        >
          <div class="flex flex-wrap items-center gap-3">
            <div class="flex w-20 flex-shrink-0 items-center gap-2.5">
              <Switch v-model="row.workRule.active" :aria-label="row.label" />
              <span
                class="text-sm font-semibold"
                :class="
                  row.workRule.active ? 'text-n-slate-12' : 'text-n-slate-10'
                "
              >
                {{ row.label }}
              </span>
            </div>

            <div
              v-if="row.workRule.active"
              class="flex flex-1 flex-wrap items-center gap-2"
            >
              <div class="w-[104px]">
                <SchedulingDateTimeField
                  v-model="row.workRule.startMinuteText"
                  type="time"
                  hide-icon
                />
              </div>
              <span class="text-xs text-n-slate-10">–</span>
              <div class="w-[104px]">
                <SchedulingDateTimeField
                  v-model="row.workRule.endMinuteText"
                  type="time"
                  hide-icon
                />
              </div>
            </div>

            <span v-else class="flex-1 text-xs font-medium text-n-slate-10">
              {{ t('SCHEDULING.UNIFIED_SCHEDULE.DAY_OFF') }}
            </span>

            <button
              v-if="row.workRule.active"
              type="button"
              data-testid="add-weekday-break-btn"
              class="inline-flex flex-shrink-0 items-center gap-1 rounded-lg px-2.5 py-1 text-xs font-medium text-n-slate-11 transition-colors hover:bg-n-alpha-2 hover:text-n-slate-12"
              @click="emit('addBreak', row.weekday)"
            >
              {{ t('SCHEDULING.UNIFIED_SCHEDULE.ADD_BREAK') }}
            </button>
            <Button
              v-if="row.duplicateWorkRules.length"
              size="xs"
              variant="ghost"
              color="ruby"
              icon="i-lucide-trash-2"
              data-testid="remove-duplicate-work-rule-btn"
              @click="emit('removeWorkRule', row.workRule.rowKey)"
            />
          </div>

          <div
            v-for="dupRule in row.duplicateWorkRules"
            :key="dupRule.rowKey"
            data-testid="schedule-duplicate-work-rule-row"
            :data-weekday="row.weekday"
            class="flex flex-wrap items-center gap-2 pl-24"
          >
            <div class="w-[104px]">
              <SchedulingDateTimeField
                v-model="dupRule.startMinuteText"
                type="time"
                hide-icon
              />
            </div>
            <span class="text-xs text-n-slate-10">–</span>
            <div class="w-[104px]">
              <SchedulingDateTimeField
                v-model="dupRule.endMinuteText"
                type="time"
                hide-icon
              />
            </div>
            <Button
              size="xs"
              variant="ghost"
              color="ruby"
              icon="i-lucide-trash-2"
              data-testid="remove-duplicate-work-rule-btn"
              @click="emit('removeWorkRule', dupRule.rowKey)"
            />
          </div>

          <!-- Inline break intervals for this weekday -->
          <div
            v-if="row.workRule.active && row.breaks.length"
            class="flex flex-col gap-1.5 pl-[92px]"
          >
            <div
              v-for="brk in row.breaks"
              :key="brk.rowKey"
              data-testid="schedule-weekday-break-row"
              class="flex flex-wrap items-center gap-2 rounded-lg bg-n-alpha-1 px-2.5 py-1.5"
            >
              <span
                class="inline-flex items-center gap-1 text-xs font-medium text-n-slate-11"
              >
                <span class="i-lucide-coffee size-3.5 text-n-slate-10" />
                {{ t('SCHEDULING.UNIFIED_SCHEDULE.BREAK_LABEL') }}
              </span>
              <div class="w-[96px]">
                <SchedulingDateTimeField
                  v-model="brk.startMinuteText"
                  type="time"
                  hide-icon
                />
              </div>
              <span class="text-xs text-n-slate-10">–</span>
              <div class="w-[96px]">
                <SchedulingDateTimeField
                  v-model="brk.endMinuteText"
                  type="time"
                  hide-icon
                />
              </div>
              <button
                type="button"
                data-testid="remove-weekday-break-btn"
                class="ml-auto inline-flex size-6 items-center justify-center rounded-md text-n-slate-10 transition-colors hover:bg-n-alpha-2 hover:text-n-ruby-11"
                :aria-label="t('SCHEDULING.UNIFIED_SCHEDULE.REMOVE_BREAK')"
                :title="t('SCHEDULING.UNIFIED_SCHEDULE.REMOVE_BREAK')"
                @click="emit('removeBreak', brk.rowKey)"
              >
                <span class="i-lucide-x size-3.5" />
              </button>
            </div>
          </div>
        </div>
      </div>
    </section>

    <!-- Block 2: Date Exceptions (Unified Days Off + Special Hours) -->
    <section
      data-testid="schedule-exceptions-block"
      class="overflow-hidden rounded-xl border border-n-weak bg-n-surface-1"
    >
      <div
        class="flex flex-wrap items-center justify-between gap-3 border-b border-n-weak bg-n-solid-2/60 px-4 py-3"
      >
        <div class="min-w-0">
          <h4 class="mb-0 text-sm font-semibold text-n-slate-12">
            {{ t('SCHEDULING.UNIFIED_SCHEDULE.EXCEPTIONS_TITLE') }}
          </h4>
          <p class="mb-0 mt-0.5 text-xs text-n-slate-11">
            {{ t('SCHEDULING.UNIFIED_SCHEDULE.EXCEPTIONS_SUBTITLE') }}
          </p>
        </div>
        <Button
          type="button"
          size="sm"
          variant="faded"
          color="slate"
          icon="i-lucide-plus"
          data-testid="add-schedule-exception-btn"
          :label="t('SCHEDULING.UNIFIED_SCHEDULE.ADD_EXCEPTION')"
          @click="openNewExceptionForm"
        />
      </div>

      <!-- Inline Add / Edit Exception Form -->
      <div
        v-if="exceptionFormOpen"
        data-testid="schedule-exception-form"
        class="border-b border-n-weak bg-n-solid-2/40 p-4"
      >
        <div class="flex flex-col gap-4">
          <div class="flex flex-wrap items-center justify-between gap-2">
            <span class="text-sm font-medium text-n-slate-12">
              {{
                exceptionForm.id
                  ? t('SCHEDULING.UNIFIED_SCHEDULE.EDIT_EXCEPTION')
                  : t('SCHEDULING.UNIFIED_SCHEDULE.ADD_EXCEPTION')
              }}
            </span>
            <div
              data-testid="exception-mode-switch"
              class="inline-flex rounded-lg border border-n-weak bg-n-surface-1 p-0.5"
            >
              <button
                type="button"
                data-testid="exception-mode-time-off"
                class="rounded-md px-3 py-1 text-xs font-medium transition-colors"
                :class="
                  exceptionForm.mode === 'time_off'
                    ? 'bg-n-solid-3 text-n-slate-12 shadow-xs'
                    : 'text-n-slate-11 hover:text-n-slate-12'
                "
                :disabled="exceptionForm.originalType === 'override'"
                @click="exceptionForm.mode = 'time_off'"
              >
                {{ t('SCHEDULING.UNIFIED_SCHEDULE.MODE_TIME_OFF') }}
              </button>
              <button
                type="button"
                data-testid="exception-mode-override"
                class="rounded-md px-3 py-1 text-xs font-medium transition-colors"
                :class="
                  exceptionForm.mode === 'override'
                    ? 'bg-n-solid-3 text-n-slate-12 shadow-xs'
                    : 'text-n-slate-11 hover:text-n-slate-12'
                "
                :disabled="exceptionForm.originalType === 'time_off'"
                @click="exceptionForm.mode = 'override'"
              >
                {{ t('SCHEDULING.UNIFIED_SCHEDULE.MODE_SPECIAL_HOURS') }}
              </button>
            </div>
          </div>

          <div class="grid gap-3 sm:grid-cols-2">
            <SchedulingDateTimeField
              v-model="exceptionForm.dateStart"
              type="date"
              data-testid="exception-date-start"
              :label="t('SCHEDULING.UNIFIED_SCHEDULE.DATE_FROM')"
            />
            <SchedulingDateTimeField
              v-if="exceptionForm.originalType !== 'override'"
              v-model="exceptionForm.dateEnd"
              type="date"
              data-testid="exception-date-end"
              :label="t('SCHEDULING.UNIFIED_SCHEDULE.DATE_TO')"
            />
          </div>

          <div
            v-if="exceptionForm.mode === 'override'"
            class="grid gap-3 sm:grid-cols-2"
          >
            <SchedulingDateTimeField
              v-model="exceptionForm.startTime"
              type="time"
              data-testid="exception-time-start"
              :label="t('SCHEDULING.GENERAL.START')"
            />
            <SchedulingDateTimeField
              v-model="exceptionForm.endTime"
              type="time"
              data-testid="exception-time-end"
              :label="t('SCHEDULING.GENERAL.END')"
            />
          </div>

          <Input
            v-model="exceptionForm.reason"
            data-testid="exception-reason"
            :label="t('SCHEDULING.UNIFIED_SCHEDULE.REASON')"
            :placeholder="t('SCHEDULING.UNIFIED_SCHEDULE.REASON_PLACEHOLDER')"
          />

          <p
            v-if="exceptionError"
            role="alert"
            class="mb-0 text-xs font-medium text-n-ruby-11"
          >
            {{ exceptionError }}
          </p>

          <div class="flex items-center justify-end gap-2">
            <Button
              type="button"
              size="sm"
              variant="ghost"
              color="slate"
              :label="t('SCHEDULING.GENERAL.CANCEL')"
              @click="closeExceptionForm"
            />
            <Button
              type="button"
              size="sm"
              data-testid="save-schedule-exception-btn"
              :label="
                exceptionForm.id
                  ? t('SCHEDULING.GENERAL.SAVE')
                  : t('SCHEDULING.UNIFIED_SCHEDULE.SAVE_EXCEPTION')
              "
              @click="submitExceptionForm"
            />
          </div>
        </div>
      </div>

      <!-- Unified List of All Exceptions -->
      <div
        v-if="unifiedExceptions.length"
        data-testid="schedule-exceptions-list"
        class="divide-y divide-n-weak"
      >
        <div
          v-for="item in unifiedExceptions"
          :key="item.key"
          data-testid="schedule-exception-row"
          class="flex items-center justify-between gap-3 px-4 py-3 text-sm"
        >
          <div class="flex min-w-0 flex-wrap items-center gap-2.5">
            <span
              class="inline-flex shrink-0 items-center rounded-md px-2 py-0.5 text-xs font-medium"
              :class="
                item.type === 'override'
                  ? 'bg-n-teal-3 text-n-teal-11'
                  : 'bg-n-amber-3 text-n-amber-11'
              "
            >
              {{
                item.type === 'override'
                  ? t('SCHEDULING.UNIFIED_SCHEDULE.BADGE_SPECIAL_HOURS')
                  : t('SCHEDULING.UNIFIED_SCHEDULE.BADGE_TIME_OFF')
              }}
            </span>
            <div class="min-w-0">
              <p class="mb-0 font-medium tabular-nums text-n-slate-12">
                {{ item.dateLabel }}
                <span
                  v-if="item.hoursLabel"
                  class="font-normal text-n-slate-11"
                >
                  · {{ item.hoursLabel }}
                </span>
              </p>
              <p v-if="item.note" class="mb-0 truncate text-xs text-n-slate-11">
                {{ item.note }}
              </p>
            </div>
          </div>

          <div class="flex shrink-0 items-center gap-1">
            <Button
              type="button"
              size="xs"
              variant="ghost"
              color="slate"
              icon="i-lucide-pencil"
              @click="editException(item)"
            />
            <Button
              type="button"
              size="xs"
              variant="ghost"
              color="ruby"
              icon="i-lucide-trash-2"
              @click="deleteException(item)"
            />
          </div>
        </div>
      </div>

      <div
        v-else-if="!exceptionFormOpen"
        data-testid="schedule-exceptions-empty"
        class="px-4 py-5 text-center text-xs text-n-slate-10"
      >
        {{ t('SCHEDULING.UNIFIED_SCHEDULE.EXCEPTIONS_EMPTY') }}
      </div>
    </section>
  </div>
</template>

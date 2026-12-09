<script setup>
import { computed, ref, useId, watch } from 'vue';
import Button from 'dashboard/components-next/button/Button.vue';
import Input from 'dashboard/components-next/input/Input.vue';
import Switch from 'dashboard/components-next/switch/Switch.vue';
import TextArea from 'dashboard/components-next/textarea/TextArea.vue';
import CrmCustomFieldsSection from 'dashboard/components-next/CRM/CrmCustomFieldsSection.vue';
import SchedulingDateTimeField from 'dashboard/components-next/Scheduling/SchedulingDateTimeField.vue';
import SchedulingSelectField from 'dashboard/components-next/Scheduling/SchedulingSelectField.vue';
import CrmConversationLink from './CrmConversationLink.vue';
import CrmTaskTypeSelectField from './CrmTaskTypeSelectField.vue';

const props = defineProps({
  form: { type: Object, required: true },
  conversation: { type: Object, default: null },
  accountId: { type: [Number, String], default: null },
  activityTypeOptions: { type: Array, default: () => [] },
  assigneeOptions: { type: Array, default: () => [] },
  taskPriorityOptions: { type: Array, default: () => [] },
  taskStatusOptions: { type: Array, default: () => [] },
  dealOptions: { type: Array, default: () => [] },
  contactOptions: { type: Array, default: () => [] },
  appointmentOptions: { type: Array, default: () => [] },
  contactsLoading: { type: Boolean, default: false },
  appointmentsLoading: { type: Boolean, default: false },
  showAppointmentField: { type: Boolean, default: true },
  applicableTaskFieldDefinitions: { type: Array, default: () => [] },
  isEditing: { type: Boolean, default: false },
  updateFormActivityType: { type: Function, required: true },
  updateAllDay: { type: Function, required: true },
});
const emit = defineEmits([
  'update:field',
  'submit',
  'openSecondary',
  'openContacts',
  'searchContacts',
  'openAppointments',
  'searchAppointments',
]);
const isEmptyValue = value =>
  value === null ||
  value === undefined ||
  value === '' ||
  (Array.isArray(value) && !value.length);
const customDefaults = computed(() =>
  Object.fromEntries(
    props.applicableTaskFieldDefinitions.map(definition => [
      definition.key,
      JSON.stringify(definition.defaultValue ?? null),
    ])
  )
);
const hasSecondaryValue = computed(() =>
  Object.entries(props.form.customAttributes || {}).some(
    ([key, value]) =>
      !isEmptyValue(value) &&
      JSON.stringify(value) !== customDefaults.value[key]
  )
);
const secondaryOpen = ref(hasSecondaryValue.value);
watch(hasSecondaryValue, hasValue => {
  if (hasValue) secondaryOpen.value = true;
});
watch(
  secondaryOpen,
  opened => {
    if (opened) emit('openSecondary');
  },
  { immediate: true }
);
// The start time is optional: it stays behind a compact action until the
// user asks for it, the task already has one or it is a meeting. All-day
// tasks have no start time.
const startRequested = ref(false);
const isMeeting = computed(() => props.form.activityType === 'meeting');
const showStart = computed(
  () =>
    !props.form.allDay &&
    (startRequested.value || isMeeting.value || Boolean(props.form.startAt))
);
watch(
  () => props.form.allDay,
  allDay => {
    if (allDay) startRequested.value = false;
  }
);
const removeStart = () => {
  startRequested.value = false;
  emit('update:field', 'startAt', '');
};
const setDuePreset = days => {
  const due = new Date();
  if (days === 0) props.updateAllDay(true);
  due.setDate(due.getDate() + days);
  const local = new Date(
    due.getTime() - due.getTimezoneOffset() * 60000
  ).toISOString();
  emit(
    'update:field',
    'dueAt',
    local.slice(0, days === 0 || props.form.allDay ? 10 : 16)
  );
};
const duePresets = [
  { days: 0, label: 'CRM.TASKS.BOARD.TIME_BUCKETS.TODAY' },
  { days: 1, label: 'CRM.TASKS.BOARD.TIME_BUCKETS.TOMORROW' },
  { days: 3, label: 'CRM.TASKS.FORM.PLUS_THREE_DAYS' },
];
const setDeal = value => {
  emit('update:field', 'dealId', value);
  emit('update:field', 'contextKind', value ? 'sales' : 'personal');
};
const titleInputId = `crm-task-title-${useId()}`;
const sourceSeparator = ' · ';
const sourceDisplayId = computed(
  () =>
    props.conversation?.displayId ||
    String(props.form.originatingConversationDisplayId || '').replace(/^#/, '')
);
</script>

<template>
  <div
    class="grid min-h-0 md:grid-cols-[minmax(0,3fr)_minmax(0,2fr)]"
    data-testid="crm-task-form-columns"
  >
    <div class="flex min-w-0 flex-col gap-4 p-4" data-testid="crm-task-main">
      <p
        v-if="form.originatingConversationId"
        class="mb-0 text-xs text-n-slate-11"
      >
        {{ $t('CRM.GENERAL.LINKED_CONVERSATION') }}:
        <CrmConversationLink
          v-if="sourceDisplayId"
          :account-id="conversation ? accountId : null"
          :display-id="sourceDisplayId"
        />
        {{ sourceDisplayId ? sourceSeparator : '' }}
        {{ $t('CRM.GENERAL.CONVERSATION_SOURCE') }}
      </p>

      <label :for="titleInputId" class="sr-only">
        {{ $t('CRM.TASKS.FORM.TITLE') }}
      </label>
      <Input
        :id="titleInputId"
        variant="flat"
        custom-input-class="text-heading-1"
        :placeholder="$t('CRM.TASKS.FORM.TITLE_PLACEHOLDER')"
        :autofocus="!isEditing"
        :model-value="form.title"
        @enter="emit('submit')"
        @update:model-value="emit('update:field', 'title', $event)"
      />

      <TextArea
        id="crm-task-description"
        :aria-label="$t('CRM.TASKS.FORM.DESCRIPTION')"
        :placeholder="$t('CRM.TASKS.FORM.DESCRIPTION_PLACEHOLDER')"
        :model-value="form.description"
        auto-height
        min-height="6rem"
        @update:model-value="emit('update:field', 'description', $event)"
      />

      <div class="flex flex-col gap-4">
        <Button
          type="button"
          size="xs"
          variant="ghost"
          color="slate"
          class="self-start"
          :icon="
            secondaryOpen ? 'i-lucide-chevron-down' : 'i-lucide-chevron-right'
          "
          trailing-icon
          :label="$t('CRM.TASKS.FORM.MORE_DETAILS')"
          :aria-expanded="secondaryOpen ? 'true' : 'false'"
          data-testid="crm-task-more-details"
          @click="secondaryOpen = !secondaryOpen"
        />
        <div
          v-if="secondaryOpen"
          class="grid gap-4 sm:grid-cols-2"
          data-testid="crm-task-secondary"
        >
          <SchedulingSelectField
            :label="$t('CRM.TASKS.FORM.DEAL')"
            :placeholder="$t('CRM.TASKS.FORM.DEAL_PLACEHOLDER')"
            :model-value="form.dealId"
            :options="dealOptions"
            data-testid="crm-task-deal-select"
            @update:model-value="setDeal($event)"
          >
            <template v-if="form.dealId" #append>
              <Button
                type="button"
                size="xs"
                variant="ghost"
                color="slate"
                icon="i-lucide-x"
                :aria-label="$t('CRM.TASKS.FORM.CLEAR_SELECTION')"
                data-testid="crm-task-deal-clear"
                @click.stop="setDeal('')"
              />
            </template>
          </SchedulingSelectField>

          <SchedulingSelectField
            :label="$t('CRM.TASKS.FORM.CONTACT')"
            :placeholder="$t('CRM.TASKS.FORM.CONTACT_PLACEHOLDER')"
            :model-value="form.contactId"
            :options="contactOptions"
            :local-loading="contactsLoading"
            :search-debounce-ms="250"
            use-api-results
            data-testid="crm-task-contact-select"
            @open="emit('openContacts')"
            @search="emit('searchContacts', $event)"
            @update:model-value="emit('update:field', 'contactId', $event)"
          >
            <template v-if="form.contactId" #append>
              <Button
                type="button"
                size="xs"
                variant="ghost"
                color="slate"
                icon="i-lucide-x"
                :aria-label="$t('CRM.TASKS.FORM.CLEAR_SELECTION')"
                data-testid="crm-task-contact-clear"
                @click.stop="emit('update:field', 'contactId', '')"
              />
            </template>
          </SchedulingSelectField>

          <SchedulingSelectField
            v-if="showAppointmentField"
            class="sm:col-span-2"
            :label="$t('CRM.TASKS.FORM.APPOINTMENT')"
            :placeholder="$t('CRM.TASKS.FORM.APPOINTMENT_PLACEHOLDER')"
            :model-value="form.appointmentId"
            :options="appointmentOptions"
            :local-loading="appointmentsLoading"
            :search-debounce-ms="250"
            use-api-results
            data-testid="crm-task-appointment-select"
            @open="emit('openAppointments')"
            @search="emit('searchAppointments', $event)"
            @update:model-value="emit('update:field', 'appointmentId', $event)"
          >
            <template v-if="form.appointmentId" #append>
              <Button
                type="button"
                size="xs"
                variant="ghost"
                color="slate"
                icon="i-lucide-x"
                :aria-label="$t('CRM.TASKS.FORM.CLEAR_SELECTION')"
                data-testid="crm-task-appointment-clear"
                @click.stop="emit('update:field', 'appointmentId', '')"
              />
            </template>
          </SchedulingSelectField>

          <CrmCustomFieldsSection
            class="sm:col-span-2"
            :definitions="applicableTaskFieldDefinitions"
            :framed="false"
            :model-value="form.customAttributes"
            @update:model-value="
              emit('update:field', 'customAttributes', $event)
            "
          />
        </div>
      </div>
    </div>

    <aside
      class="flex min-w-0 flex-col gap-4 border-t border-n-weak bg-n-alpha-1 p-4 md:border-t-0 md:border-l"
      data-testid="crm-task-properties"
    >
      <SchedulingSelectField
        :label="$t('CRM.TASKS.FORM.ASSIGNEE')"
        :model-value="form.assigneeId"
        :options="assigneeOptions"
        @update:model-value="emit('update:field', 'assigneeId', $event)"
      />

      <div class="flex flex-col gap-2">
        <SchedulingDateTimeField
          :label="$t('CRM.TASKS.FORM.DUE_AT')"
          :model-value="form.dueAt"
          :type="form.allDay ? 'date' : 'datetime'"
          @update:model-value="emit('update:field', 'dueAt', $event)"
        />
        <div class="flex flex-wrap items-center gap-1.5">
          <Button
            v-for="preset in duePresets"
            :key="preset.days"
            type="button"
            size="xs"
            variant="faded"
            color="slate"
            round
            :label="$t(preset.label)"
            @click="setDuePreset(preset.days)"
          />
        </div>
        <div
          v-if="showStart"
          class="flex min-w-0 items-end gap-1"
          data-testid="crm-task-start"
        >
          <SchedulingDateTimeField
            class="min-w-0 flex-1"
            :label="$t('CRM.TASKS.FORM.START_AT')"
            :model-value="form.startAt"
            type="datetime"
            @update:model-value="emit('update:field', 'startAt', $event)"
          />
          <div v-if="!isMeeting" class="pb-1">
            <Button
              type="button"
              size="sm"
              variant="ghost"
              color="slate"
              icon="i-lucide-x"
              :aria-label="$t('CRM.TASKS.FORM.REMOVE_START_AT')"
              data-testid="crm-task-start-remove"
              @click="removeStart"
            />
          </div>
        </div>
        <div class="flex min-h-6 flex-wrap items-center justify-between gap-2">
          <label class="mb-0 flex items-center gap-2">
            <Switch
              :model-value="form.allDay"
              @update:model-value="updateAllDay"
            />
            <span class="text-sm text-n-slate-12">
              {{ $t('CRM.TASKS.FORM.ALL_DAY') }}
            </span>
          </label>
          <Button
            v-if="!form.allDay && !showStart"
            type="button"
            size="xs"
            variant="ghost"
            color="slate"
            icon="i-lucide-plus"
            :label="$t('CRM.TASKS.FORM.ADD_START_AT')"
            :aria-label="$t('CRM.TASKS.FORM.ADD_START_AT_ARIA')"
            data-testid="crm-task-start-add"
            @click="startRequested = true"
          />
        </div>
      </div>

      <SchedulingSelectField
        :label="$t('CRM.TASKS.FORM.PRIORITY')"
        :model-value="form.priority"
        :options="taskPriorityOptions"
        @update:model-value="emit('update:field', 'priority', $event)"
      />

      <CrmTaskTypeSelectField
        :label="$t('CRM.TASKS.FORM.ACTIVITY_TYPE')"
        :model-value="form.activityType"
        :options="activityTypeOptions"
        @update:model-value="updateFormActivityType"
      />

      <SchedulingSelectField
        v-if="!isEditing"
        :label="$t('CRM.TASKS.FORM.STATUS')"
        :model-value="form.statusId"
        :options="taskStatusOptions"
        @update:model-value="emit('update:field', 'statusId', $event)"
      />
    </aside>
  </div>
</template>

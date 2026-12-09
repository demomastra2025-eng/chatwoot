<script setup>
import { ref, computed, h, useTemplateRef, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import { useAccount } from 'dashboard/composables/useAccount';
import { useStoreGetters } from 'dashboard/composables/store';
import { useOperators } from 'dashboard/components-next/filter/operators';
import ConditionRow from 'dashboard/components-next/filter/ConditionRow.vue';
import AutomationActionInput from 'dashboard/components/widgets/AutomationActionInput.vue';
import NextButton from 'dashboard/components-next/button/Button.vue';
import Dialog from 'dashboard/components-next/dialog/Dialog.vue';
import {
  generateAutomationPayload,
  getAttributes,
  getVisibleConditionAttributes,
  getFileName,
  showActionInput,
} from 'dashboard/helper/automationHelper';
import { validateAutomation } from 'dashboard/helper/validations';
import {
  appointmentFieldIds,
  blockingFieldStats,
  fetchAppointmentFieldFill,
} from 'dashboard/helper/appointmentFieldFill';
import { useAutomationContactsStore } from 'dashboard/stores/automation/contacts';
import { AUTOMATION_RULE_EVENTS, AUTOMATION_ACTION_TYPES } from './constants';

const props = defineProps({
  mode: {
    type: String,
    required: true,
    validator: value => ['create', 'edit'].includes(value),
  },
  automationTypes: {
    type: Object,
    required: true,
  },
  getConditionDropdownValues: {
    type: Function,
    required: true,
  },
  getActionDropdownValues: {
    type: Function,
    required: true,
  },
  appendNewCondition: {
    type: Function,
    required: true,
  },
  appendNewAction: {
    type: Function,
    required: true,
  },
  removeFilter: {
    type: Function,
    required: true,
  },
  removeAction: {
    type: Function,
    required: true,
  },
  resetAction: {
    type: Function,
    required: true,
  },
  onEventChange: {
    type: Function,
    required: true,
  },
});

const emit = defineEmits(['save', 'clone', 'delete']);
const automation = defineModel('automation', { type: Object, default: null });

const INPUT_TYPE_MAP = {
  multi_select: 'multiSelect',
  search_select: 'searchSelect',
  plain_text: 'plainText',
  comma_separated_plain_text: 'plainText',
  date: 'date',
  datetime: 'datetime',
  time: 'time',
};

const { t, tm } = useI18n();
const { isCloudFeatureEnabled, currentAccount } = useAccount();
const getters = useStoreGetters();
const { operators } = useOperators();
const contactsStore = useAutomationContactsStore();

// Conditions whose values are too many to list (contacts) are searched on the
// server while the user types, instead of being loaded up front.
const REMOTE_OPTION_SOURCES = {
  contacts: (query, page) => contactsStore.search(query, page),
};

const dialogRef = ref(null);
const conditionsRef = useTemplateRef('conditionsRef');
const errors = ref({});
const fieldStats = ref([]);
const fieldFillLoading = ref(false);
const initialMappedFields = ref('');
const initialActive = ref(false);
const mappedAppointmentFields = computed(() =>
  automation.value?.event_name?.startsWith('appointment_')
    ? appointmentFieldIds([JSON.stringify(automation.value?.actions || [])])
    : []
);
const blockedAppointmentFields = computed(() =>
  blockingFieldStats(fieldStats.value, mappedAppointmentFields.value)
);
const fieldSaveBlocked = computed(
  () =>
    automation.value?.active !== false &&
    blockedAppointmentFields.value.length > 0 &&
    (props.mode === 'create' ||
      !initialActive.value ||
      mappedAppointmentFields.value.join(',') !== initialMappedFields.value)
);

watch(
  () => mappedAppointmentFields.value.join(','),
  async value => {
    fieldFillLoading.value = Boolean(value);
    try {
      fieldStats.value = await fetchAppointmentFieldFill(
        currentAccount.value?.id,
        value ? value.split(',') : []
      );
    } catch {
      fieldStats.value = [];
    } finally {
      fieldFillLoading.value = false;
    }
  }
);

const isEditMode = computed(() => props.mode === 'edit');

const cloneTranslations = key => {
  const raw = tm(key);
  return raw && typeof raw === 'object' ? JSON.parse(JSON.stringify(raw)) : {};
};

const automationAttributeTranslations = computed(() =>
  cloneTranslations('AUTOMATION.ATTRIBUTES')
);
const automationEventTranslations = computed(() =>
  cloneTranslations('AUTOMATION.EVENTS')
);
const automationActionTranslations = computed(() =>
  cloneTranslations('AUTOMATION.ACTIONS')
);
const automationErrorTranslations = computed(() =>
  cloneTranslations('AUTOMATION.ERRORS')
);
const filterOperatorTranslations = computed(() =>
  cloneTranslations('FILTER.OPERATOR_LABELS')
);
const dialogTitle = computed(() =>
  isEditMode.value ? t('AUTOMATION.EDIT.TITLE') : t('AUTOMATION.ADD.TITLE')
);
const cancelLabel = computed(() =>
  isEditMode.value
    ? t('AUTOMATION.EDIT.CANCEL_BUTTON_TEXT')
    : t('AUTOMATION.ADD.CANCEL_BUTTON_TEXT')
);
const submitLabel = computed(() =>
  isEditMode.value ? t('AUTOMATION.EDIT.SUBMIT') : t('AUTOMATION.ADD.SUBMIT')
);

const getTranslatedAttributes = (type, event) => {
  return getAttributes(type, event).map(attribute => {
    const skipTranslation =
      attribute.customAttributeType ||
      [
        'contact_custom_attribute',
        'conversation_custom_attribute',
        'appointment_custom_attribute',
      ].includes(attribute.key);
    return {
      ...attribute,
      name: skipTranslation
        ? attribute.name
        : automationAttributeTranslations.value[attribute.name] ||
          attribute.name,
    };
  });
};

const eventName = computed(() => automation.value?.event_name);
const currentAccountId = computed(() => getters.getCurrentAccountId.value);
const isSchedulingFinanceEnabled = computed(() =>
  getters['accounts/isFeatureEnabledonAccount'].value(
    currentAccountId.value,
    'scheduling_finance'
  )
);
const isSchedulingEnabled = computed(() =>
  getters['accounts/isFeatureEnabledonAccount'].value(
    currentAccountId.value,
    'scheduling'
  )
);
const isCrmDealsEnabled = computed(() =>
  getters['accounts/isFeatureEnabledonAccount'].value(
    currentAccountId.value,
    'crm_deals'
  )
);
const isCrmTasksEnabled = computed(() =>
  getters['accounts/isFeatureEnabledonAccount'].value(
    currentAccountId.value,
    'crm_tasks'
  )
);

const filterTypes = computed(() => {
  const event = eventName.value;
  if (!event || !props.automationTypes[event]) return [];

  const attributes = getVisibleConditionAttributes(
    getTranslatedAttributes(props.automationTypes, event),
    automation.value?.conditions,
    attr => props.getConditionDropdownValues(attr.key, event)
  );

  return attributes.map(attr => {
    if (attr.disabled) {
      return { value: attr.key, label: attr.name, disabled: true };
    }

    const mappedInputType = INPUT_TYPE_MAP[attr.inputType] || 'plainText';
    const options = props.getConditionDropdownValues(attr.key, event) || [];

    const filterOperators = (attr.filterOperators || []).map(op => {
      const operator = operators.value[op.value] || {
        value: op.value,
        label:
          filterOperatorTranslations.value[op.value] || op.label || op.value,
        hasInput: true,
        inputOverride: null,
        icon: h('span', { class: 'i-ph-equals-bold !text-n-blue-11' }),
      };
      // Some conditions word their operators differently ("is" / "is not").
      const labelKey = attr.operatorLabelKeys?.[op.value];
      return labelKey ? { ...operator, label: t(labelKey) } : operator;
    });

    return {
      attributeKey: attr.key,
      value: attr.key,
      attributeName: attr.name,
      label: attr.name,
      inputType: mappedInputType,
      options,
      searchable: Boolean(attr.searchable),
      fetchOptions: REMOTE_OPTION_SOURCES[attr.remoteSource] || null,
      searchPlaceholder: attr.searchPlaceholderKey
        ? t(attr.searchPlaceholderKey)
        : '',
      filterOperators,
      dataType: 'text',
      attributeModel: attr.customAttributeType || 'standard',
    };
  });
});

const automationRuleEvents = computed(() =>
  AUTOMATION_RULE_EVENTS.filter(event => {
    if (event.key.startsWith('appointment_')) {
      return (
        isSchedulingEnabled.value || event.key === automation.value?.event_name
      );
    }

    if (event.key.startsWith('deal_')) {
      return (
        isCrmDealsEnabled.value || event.key === automation.value?.event_name
      );
    }

    if (event.key.startsWith('task_')) {
      return (
        isCrmTasksEnabled.value || event.key === automation.value?.event_name
      );
    }

    return true;
  }).map(event => ({
    ...event,
    value: automationEventTranslations.value[event.value] || event.value,
  }))
);

const hasAutomationMutated = computed(() => {
  return Boolean(
    automation.value?.conditions[0]?.values ||
      automation.value?.actions[0]?.action_params?.length
  );
});

const automationActionTypes = computed(() => {
  const actionTypes = isCloudFeatureEnabled('sla')
    ? AUTOMATION_ACTION_TYPES
    : AUTOMATION_ACTION_TYPES.filter(({ key }) => key !== 'add_sla');
  const legacyActionKeys = new Set(
    actionTypes.filter(action => action.legacyOnly).map(action => action.key)
  );
  const configuredLegacyActions = (automation.value?.actions || [])
    .map(action => action.action_name)
    .filter(actionName => legacyActionKeys.has(actionName));
  const allowedActions = new Set([
    ...(props.automationTypes[eventName.value]?.actions || []).map(
      action => action.key
    ),
    ...configuredLegacyActions,
  ]);

  return actionTypes
    .filter(
      action =>
        action.key !== 'cancel_appointment_payment' ||
        isSchedulingFinanceEnabled.value
    )
    .filter(action => allowedActions.has(action.key))
    .map(action => ({
      ...action,
      label: automationActionTranslations.value[action.label] || action.label,
    }));
});

const hasConditionErrors = computed(() =>
  Object.keys(errors.value).some(key => key.startsWith('condition_'))
);

const hasActionErrors = computed(() =>
  Object.keys(errors.value).some(key => key.startsWith('action_'))
);

watch(
  () => automation.value,
  () => {
    if (Object.keys(errors.value).length) {
      errors.value = {};
    }
  },
  { deep: true }
);

const STAGE_OPTION_ARCHIVED = 'STAGE_OPTION_ARCHIVED';

const selectedOptionIds = value => {
  if (!value) return [];
  const values = Array.isArray(value) ? value : [value];
  return values
    .map(item => (item && typeof item === 'object' ? item.id : item))
    .filter(item => item !== null && item !== undefined && item !== '');
};

const hasInactiveSelectedOption = (selectedValue, options) => {
  const activeOptionIds = new Set(
    (options || []).map(option => String(option.id))
  );
  return selectedOptionIds(selectedValue).some(
    id => !activeOptionIds.has(String(id))
  );
};

const getStageSelectionErrors = () => {
  const stageErrors = {};
  const event = eventName.value;

  if (!event?.startsWith('deal_')) {
    return stageErrors;
  }

  const stageConditionOptions = props.getConditionDropdownValues(
    'stage_id',
    event
  );
  const stageActionOptions = props.getActionDropdownValues(
    'change_deal_stage',
    event
  );

  automation.value.conditions.forEach((condition, index) => {
    if (
      condition.attribute_key === 'stage_id' &&
      hasInactiveSelectedOption(condition.values, stageConditionOptions)
    ) {
      stageErrors[`condition_${index}`] = STAGE_OPTION_ARCHIVED;
    }
  });

  automation.value.actions.forEach((action, index) => {
    if (
      action.action_name === 'change_deal_stage' &&
      hasInactiveSelectedOption(action.action_params, stageActionOptions)
    ) {
      stageErrors[`action_${index}`] = STAGE_OPTION_ARCHIVED;
    }
  });

  return stageErrors;
};

const isConditionsValid = () => {
  if (!conditionsRef.value) return true;
  return conditionsRef.value.every(condition => condition.validate());
};

const resetValidation = () => {
  errors.value = {};
  conditionsRef.value?.forEach(c => c.resetValidation());
};

const syncCustomAttributeTypes = () => {
  automation.value.conditions.forEach(condition => {
    const filterType = filterTypes.value.find(
      ft => ft.attributeKey === condition.attribute_key
    );
    condition.custom_attribute_type =
      filterType?.attributeModel === 'standard'
        ? ''
        : filterType?.attributeModel || '';
  });
};

const open = () => {
  resetValidation();
  initialMappedFields.value = mappedAppointmentFields.value.join(',');
  initialActive.value = automation.value?.active !== false;
  dialogRef.value?.open();
};

const close = () => {
  resetValidation();
  dialogRef.value?.close();
};

const emitSaveAutomation = () => {
  if (fieldSaveBlocked.value) return;
  syncCustomAttributeTypes();
  const conditionsValid = isConditionsValid();
  errors.value = {
    ...validateAutomation(automation.value),
    ...getStageSelectionErrors(),
  };
  if (Object.keys(errors.value).length === 0 && conditionsValid) {
    const payload = generateAutomationPayload(automation.value);
    emit('save', payload, props.mode);
  }
};

const getValidationErrorMessage = errorKey => {
  return errorKey ? automationErrorTranslations.value[errorKey] || '' : '';
};

const getActionErrorMessage = index =>
  getValidationErrorMessage(errors.value[`action_${index}`]);

const getConditionErrorMessage = index =>
  getValidationErrorMessage(errors.value[`condition_${index}`]);

defineExpose({ open, close });
</script>

<template>
  <Dialog
    ref="dialogRef"
    width="3xl"
    position="top"
    :title="dialogTitle"
    :show-cancel-button="false"
    :show-confirm-button="false"
    overflow-y-auto
  >
    <div v-if="automation" class="flex flex-col w-full">
      <woot-input
        v-model="automation.name"
        :label="$t('AUTOMATION.ADD.FORM.NAME.LABEL')"
        type="text"
        :class="{ error: errors.name }"
        :error="errors.name ? $t('AUTOMATION.ADD.FORM.NAME.ERROR') : ''"
        :placeholder="$t('AUTOMATION.ADD.FORM.NAME.PLACEHOLDER')"
      />
      <woot-input
        v-model="automation.description"
        :label="$t('AUTOMATION.ADD.FORM.DESC.LABEL')"
        type="text"
        :class="{ error: errors.description }"
        :error="errors.description ? $t('AUTOMATION.ADD.FORM.DESC.ERROR') : ''"
        :placeholder="$t('AUTOMATION.ADD.FORM.DESC.PLACEHOLDER')"
      />
      <div class="mb-6">
        <label :class="{ error: errors.event_name }">
          {{ $t('AUTOMATION.ADD.FORM.EVENT.LABEL') }}
          <select
            v-model="automation.event_name"
            class="m-0"
            @change="onEventChange()"
          >
            <option
              v-for="event in automationRuleEvents"
              :key="event.key"
              :value="event.key"
            >
              {{ event.value }}
            </option>
          </select>
          <span v-if="errors.event_name" class="message">
            {{ $t('AUTOMATION.ADD.FORM.EVENT.ERROR') }}
          </span>
        </label>
        <p
          v-if="!isEditMode && hasAutomationMutated"
          class="text-xs text-right text-n-teal-10 pt-1"
        >
          {{ $t('AUTOMATION.FORM.RESET_MESSAGE') }}
        </p>
      </div>
      <!-- Conditions Start -->
      <section class="mb-5">
        <label>
          {{ $t('AUTOMATION.ADD.FORM.CONDITIONS.LABEL') }}
        </label>
        <ul
          class="grid gap-4 list-none p-3 mb-4 outline outline-1 rounded-xl -outline-offset-1"
          :class="
            hasConditionErrors
              ? 'outline-n-ruby-5 bg-n-ruby-2/50'
              : 'outline-n-weak dark:outline-n-strong'
          "
        >
          <template v-for="(condition, i) in automation.conditions" :key="i">
            <ConditionRow
              v-if="i === 0"
              ref="conditionsRef"
              v-model:attribute-key="automation.conditions[i].attribute_key"
              v-model:filter-operator="automation.conditions[i].filter_operator"
              v-model:values="automation.conditions[i].values"
              :filter-types="filterTypes"
              :external-error-message="getConditionErrorMessage(i)"
              :show-query-operator="false"
              @remove="removeFilter(i)"
            />
            <ConditionRow
              v-else
              ref="conditionsRef"
              v-model:attribute-key="automation.conditions[i].attribute_key"
              v-model:filter-operator="automation.conditions[i].filter_operator"
              v-model:query-operator="
                automation.conditions[i - 1].query_operator
              "
              v-model:values="automation.conditions[i].values"
              :filter-types="filterTypes"
              :external-error-message="getConditionErrorMessage(i)"
              show-query-operator
              @remove="removeFilter(i)"
            />
          </template>
          <div>
            <NextButton
              icon="i-lucide-plus"
              blue
              faded
              sm
              :label="$t('AUTOMATION.ADD.CONDITION_BUTTON_LABEL')"
              @click="appendNewCondition"
            />
          </div>
        </ul>
      </section>
      <!-- Conditions End -->
      <!-- Actions Start -->
      <section>
        <label>
          {{ $t('AUTOMATION.ADD.FORM.ACTIONS.LABEL') }}
        </label>
        <ul
          class="grid list-none p-3 mb-4 outline outline-1 rounded-xl -outline-offset-1 border-solid"
          :class="
            hasActionErrors
              ? 'outline-n-ruby-5 bg-n-ruby-2/50'
              : 'outline-n-weak dark:outline-n-strong'
          "
        >
          <AutomationActionInput
            v-for="(action, i) in automation.actions"
            :key="i"
            v-model="automation.actions[i]"
            :action-types="automationActionTypes"
            dropdown-max-height="max-h-[10rem]"
            :dropdown-values="
              getActionDropdownValues(action.action_name, eventName)
            "
            :show-action-input="
              showActionInput(automationActionTypes, action.action_name)
            "
            :error-message="getActionErrorMessage(i)"
            :event-name="eventName"
            :initial-file-name="
              isEditMode ? getFileName(action, automation.files) : ''
            "
            @reset-action="resetAction(i)"
            @remove-action="removeAction(i)"
          />
          <div class="pt-2">
            <NextButton
              icon="i-lucide-plus"
              blue
              faded
              sm
              :label="$t('AUTOMATION.ADD.ACTION_BUTTON_LABEL')"
              @click="appendNewAction"
            />
          </div>
        </ul>
      </section>
      <!-- Actions End -->
      <div class="w-full mt-8">
        <div
          class="flex flex-row flex-wrap items-center justify-between w-full gap-2 px-0 py-4"
        >
          <div v-if="isEditMode" class="flex items-center gap-2">
            <NextButton
              variant="ghost"
              color="slate"
              size="sm"
              type="button"
              icon="i-lucide-copy"
              data-test="edit-automation-clone-button"
              :label="$t('AUTOMATION.CLONE.TOOLTIP')"
              @click.prevent="emit('clone')"
            />
            <NextButton
              variant="ghost"
              color="ruby"
              size="sm"
              type="button"
              icon="i-lucide-trash-2"
              data-test="edit-automation-delete-button"
              :label="$t('AUTOMATION.FORM.DELETE')"
              @click.prevent="emit('delete')"
            />
          </div>
          <div class="flex flex-row justify-end gap-2 ms-auto">
            <NextButton
              faded
              slate
              type="reset"
              :label="cancelLabel"
              @click.prevent="close"
            />
            <NextButton
              solid
              blue
              type="button"
              :label="submitLabel"
              :disabled="fieldFillLoading || fieldSaveBlocked"
              @click.prevent="emitSaveAutomation"
            />
          </div>
        </div>
      </div>
    </div>
  </Dialog>
</template>

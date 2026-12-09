<script setup>
import { computed, ref, watch } from 'vue';
import { useMapGetter } from 'dashboard/composables/store';
import { useAutomation } from 'dashboard/composables/useAutomation';
import { useEditableAutomation } from 'dashboard/composables/useEditableAutomation';
import AutomationRuleForm from './AutomationRuleForm.vue';
import { AUTOMATION_ACTION_TYPES } from './constants';

const props = defineProps({
  selectedResponse: {
    type: Object,
    default: () => ({}),
  },
});

const emit = defineEmits([
  'saveAutomation',
  'cloneAutomation',
  'deleteAutomation',
]);

const allCustomAttributes = useMapGetter('attributes/getAttributes');
const formRef = ref(null);

const {
  automation,
  automationTypes,
  onEventChange,
  getConditionDropdownValues,
  appendNewCondition,
  appendNewAction,
  removeFilter,
  removeAction,
  resetAction,
  getActionDropdownValues,
  manifestCustomAttributes,
  loadAutomationReferences,
  appointmentFieldDefinitions,
  dealFieldDefinitions,
  taskFieldDefinitions,
} = useAutomation();

const { formatAutomation } = useEditableAutomation();
const mergedCustomAttributes = computed(() => [
  ...allCustomAttributes.value,
  ...appointmentFieldDefinitions.value,
  ...dealFieldDefinitions.value,
  ...taskFieldDefinitions.value,
]);

const open = async () => {
  await loadAutomationReferences(
    props.selectedResponse?.event_name,
    props.selectedResponse?.conditions
  );
  formRef.value?.open();
};
const close = () => formRef.value?.close();

const onSave = (payload, mode) => {
  emit('saveAutomation', payload, mode);
};

const onClone = () => {
  emit('cloneAutomation', props.selectedResponse);
};

const onDelete = () => {
  emit('deleteAutomation', props.selectedResponse);
};

watch(
  () => props.selectedResponse,
  async value => {
    if (!value?.conditions) return;

    await loadAutomationReferences(value.event_name, value.conditions);
    manifestCustomAttributes();

    automation.value = formatAutomation(
      value,
      mergedCustomAttributes.value,
      automationTypes,
      AUTOMATION_ACTION_TYPES
    );
  },
  { immediate: true }
);

defineExpose({ open, close });
</script>

<template>
  <AutomationRuleForm
    ref="formRef"
    v-model:automation="automation"
    mode="edit"
    :automation-types="automationTypes"
    :get-condition-dropdown-values="getConditionDropdownValues"
    :get-action-dropdown-values="getActionDropdownValues"
    :append-new-condition="appendNewCondition"
    :append-new-action="appendNewAction"
    :remove-filter="removeFilter"
    :remove-action="removeAction"
    :reset-action="resetAction"
    :on-event-change="onEventChange"
    @save="onSave"
    @clone="onClone"
    @delete="onDelete"
  />
</template>

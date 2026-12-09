<script setup>
import { computed, ref } from 'vue';
import { useI18n } from 'vue-i18n';
import { vOnClickOutside } from '@vueuse/components';

import Checkbox from 'dashboard/components-next/checkbox/Checkbox.vue';
import Button from 'dashboard/components-next/button/Button.vue';
import LabelActions from 'dashboard/components/widgets/conversation/conversationBulkActions/LabelActions.vue';
import Policy from 'dashboard/components/policy.vue';

const props = defineProps({
  visibleContactIds: {
    type: Array,
    default: () => [],
  },
  selectedContactIds: {
    type: Array,
    default: () => [],
  },
  isLoading: {
    type: Boolean,
    default: false,
  },
});

const emit = defineEmits([
  'clearSelection',
  'assignLabels',
  'toggleAll',
  'deleteSelected',
]);

const { t } = useI18n();

const selectedCount = computed(() => props.selectedContactIds.length);
const totalVisibleContacts = computed(() => props.visibleContactIds.length);
const showLabelSelector = ref(false);

const selectedSet = computed(() => new Set(props.selectedContactIds));
const allVisibleSelected = computed(
  () =>
    totalVisibleContacts.value > 0 &&
    props.visibleContactIds.every(id => selectedSet.value.has(id))
);
const someVisibleSelected = computed(
  () =>
    !allVisibleSelected.value &&
    props.visibleContactIds.some(id => selectedSet.value.has(id))
);

const selectAllLabel = computed(() => {
  if (!totalVisibleContacts.value) {
    return '';
  }

  return t('CONTACTS_BULK_ACTIONS.SELECT_ALL', {
    count: totalVisibleContacts.value,
  });
});

const selectedCountLabel = computed(() =>
  t('CONTACTS_BULK_ACTIONS.SELECTED_COUNT', {
    count: selectedCount.value,
  })
);

const handleToggleAll = event => {
  emit('toggleAll', Boolean(event.target.checked));
};

const emitClearSelection = () => {
  showLabelSelector.value = false;
  emit('clearSelection');
};

const toggleLabelSelector = () => {
  if (!selectedCount.value || props.isLoading) return;
  showLabelSelector.value = !showLabelSelector.value;
};

const closeLabelSelector = () => {
  showLabelSelector.value = false;
};

const handleAssignLabels = labels => {
  emit('assignLabels', labels);
  closeLabelSelector();
};
</script>

<template>
  <div
    data-test-id="contacts-bulk-bar"
    class="flex shrink-0 flex-wrap items-center justify-between gap-3 border-b border-n-weak bg-n-blue-2/70 px-6 py-2"
  >
    <div class="flex items-center gap-3">
      <label class="mb-0 inline-flex cursor-pointer items-center gap-2">
        <Checkbox
          :model-value="allVisibleSelected"
          :indeterminate="someVisibleSelected"
          :aria-label="selectAllLabel"
          @change="handleToggleAll"
        />
        <span class="text-heading-3 text-n-slate-12 tabular-nums">
          {{ selectedCountLabel }}
        </span>
      </label>
      <Button
        size="sm"
        variant="ghost"
        color="slate"
        :label="t('CONTACTS_BULK_ACTIONS.CLEAR_SELECTION')"
        @click="emitClearSelection"
      />
    </div>

    <div class="flex items-center gap-2">
      <div
        v-on-click-outside="closeLabelSelector"
        class="relative flex items-center"
      >
        <Button
          size="sm"
          variant="faded"
          color="slate"
          icon="i-lucide-tags"
          :label="t('CONTACTS_BULK_ACTIONS.ASSIGN_LABELS')"
          :disabled="!selectedCount || isLoading"
          :is-loading="isLoading"
          @click="toggleLabelSelector"
        />
        <transition
          enter-active-class="transition ease-out duration-150"
          enter-from-class="transform opacity-0 scale-95"
          enter-to-class="transform opacity-100 scale-100"
          leave-active-class="transition ease-in duration-100"
          leave-from-class="transform opacity-100 scale-100"
          leave-to-class="transform opacity-0 scale-95"
        >
          <LabelActions
            v-if="showLabelSelector"
            class="z-30 [&>.triangle]:!hidden [&>div>button]:!hidden ltr:!right-0 rtl:!left-0 top-9"
            @assign="handleAssignLabels"
          />
        </transition>
      </div>
      <Policy :permissions="['administrator']">
        <Button
          v-tooltip.bottom="t('CONTACTS_BULK_ACTIONS.DELETE_CONTACTS')"
          size="sm"
          variant="faded"
          color="ruby"
          icon="i-lucide-trash"
          :label="t('CONTACTS_BULK_ACTIONS.DELETE_CONTACTS')"
          :aria-label="t('CONTACTS_BULK_ACTIONS.DELETE_CONTACTS')"
          :disabled="!selectedCount || isLoading"
          :is-loading="isLoading"
          @click="emit('deleteSelected')"
        />
      </Policy>
    </div>
  </div>
</template>

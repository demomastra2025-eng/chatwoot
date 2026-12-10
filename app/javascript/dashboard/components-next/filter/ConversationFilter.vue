<script setup>
import { useTemplateRef, onBeforeUnmount, onMounted, computed, ref } from 'vue';
import { useI18n } from 'vue-i18n';
import { useTrack } from 'dashboard/composables';
import { useStore } from 'dashboard/composables/store';
import { vOnClickOutside } from '@vueuse/components';
import { CONVERSATION_EVENTS } from 'dashboard/helper/AnalyticsHelper/events';
import { useConversationFilterContext } from './provider.js';
import { useSnakeCase } from 'dashboard/composables/useTransformKeys';
import { useCrmReferencesStore } from 'dashboard/stores/crm/references';
import wootConstants from 'dashboard/constants/globals';

import Button from 'next/button/Button.vue';
import Input from 'dashboard/components-next/input/Input.vue';
import ConditionRow from './ConditionRow.vue';

const props = defineProps({
  isFolderView: {
    type: Boolean,
    default: false,
  },
  folderName: {
    type: String,
    default: '',
  },
});

const emit = defineEmits(['applyFilter', 'updateFolder', 'close']);
const { filterTypes } = useConversationFilterContext();

const filters = defineModel({
  type: Array,
  default: [],
});
const folderNameLocal = ref(props.folderName);

const DEFAULT_FILTER = {
  attributeKey: 'status',
  filterOperator: 'equal_to',
  values: [],
  queryOperator: 'and',
};

const { t } = useI18n();
const store = useStore();
const crmReferencesStore = useCrmReferencesStore();

const defaultStatusFilter = () => ({
  ...DEFAULT_FILTER,
  values: [
    {
      id: wootConstants.STATUS_TYPE.OPEN,
      name: t('CHAT_LIST.CHAT_STATUS_FILTER_ITEMS.open.TEXT'),
    },
  ],
});

const resetFilter = () => {
  filters.value = [defaultStatusFilter()];
};

const removeFilter = index => {
  if (filters.value.length === 1) {
    resetFilter();
  } else {
    filters.value.splice(index, 1);
  }
};

const addFilter = () => {
  filters.value.push({ ...DEFAULT_FILTER });
};

const conditionsRef = useTemplateRef('conditionsRef');

const isConditionsValid = () => {
  return conditionsRef.value.every(condition => condition.validate());
};

const updateSavedCustomViews = () => {
  if (isConditionsValid()) {
    emit('updateFolder', filters.value, folderNameLocal.value);
  }
};

function validateAndSubmit() {
  if (!isConditionsValid()) {
    return;
  }

  store.dispatch(
    'setConversationFilters',
    useSnakeCase(JSON.parse(JSON.stringify(filters.value)))
  );
  emit('applyFilter', filters.value);
  useTrack(CONVERSATION_EVENTS.APPLY_FILTER, {
    appliedFilters: filters.value.map(filter => ({
      key: filter.attributeKey,
      operator: filter.filterOperator,
      queryOperator: filter.queryOperator,
    })),
  });
}

const filterModalHeaderTitle = computed(() => {
  return !props.isFolderView
    ? t('FILTER.TITLE')
    : t('FILTER.EDIT_CUSTOM_FILTER');
});

onMounted(() => {
  if (
    crmReferencesStore.pipelines.length ||
    crmReferencesStore.ui?.isLoadingPipelines
  ) {
    return;
  }

  crmReferencesStore.loadPipelines().catch(() => {});
});

onBeforeUnmount(() => emit('close'));
const outsideClickHandler = [
  () => emit('close'),
  { ignore: ['#toggleConversationFilterButton'] },
];
</script>

<template>
  <div
    v-on-click-outside="outsideClickHandler"
    data-testid="conversation-filter-popover"
    role="dialog"
    :aria-label="filterModalHeaderTitle"
    class="z-40 w-[min(600px,calc(100vw-2rem))] overflow-visible border border-n-weak bg-n-solid-2/95 backdrop-blur-xl shadow-lg rounded-xl p-3.5 grid gap-3"
    @keydown.escape.stop.prevent="emit('close')"
  >
    <div class="flex items-center justify-between gap-2">
      <h3 class="text-sm font-medium leading-5 text-n-slate-12">
        {{ filterModalHeaderTitle }}
      </h3>
      <Button
        type="button"
        size="xs"
        variant="ghost"
        color="slate"
        icon="i-lucide-x"
        data-testid="conversation-filter-close"
        :aria-label="t('FILTER.CANCEL_BUTTON_LABEL')"
        @click="emit('close')"
      />
    </div>
    <div v-if="props.isFolderView">
      <div class="border-b border-n-weak pb-3">
        <Input
          v-model="folderNameLocal"
          size="sm"
          :label="t('FILTER.FOLDER_LABEL')"
          :placeholder="t('FILTER.INPUT_PLACEHOLDER')"
        />
      </div>
    </div>
    <ul class="grid gap-2 list-none">
      <template v-for="(filter, index) in filters" :key="filter.id">
        <ConditionRow
          v-if="index === 0"
          ref="conditionsRef"
          :key="`filter-${filter.attributeKey}-0`"
          v-model:attribute-key="filter.attributeKey"
          v-model:filter-operator="filter.filterOperator"
          v-model:values="filter.values"
          :filter-types="filterTypes"
          :show-query-operator="false"
          @remove="removeFilter(index)"
        />
        <ConditionRow
          v-else
          :key="`filter-${filter.attributeKey}-${index}`"
          ref="conditionsRef"
          v-model:attribute-key="filter.attributeKey"
          v-model:filter-operator="filter.filterOperator"
          v-model:query-operator="filters[index - 1].queryOperator"
          v-model:values="filter.values"
          show-query-operator
          :filter-types="filterTypes"
          @remove="removeFilter(index)"
        />
      </template>
    </ul>
    <div
      class="flex items-center justify-between gap-2 border-t border-n-weak pt-2.5"
    >
      <Button
        size="xs"
        variant="ghost"
        color="blue"
        icon="i-lucide-plus"
        @click="addFilter"
      >
        {{ $t('FILTER.ADD_NEW_FILTER') }}
      </Button>
      <div class="flex items-center gap-1.5">
        <Button size="xs" variant="faded" color="slate" @click="resetFilter">
          {{ t('FILTER.CLEAR_BUTTON_LABEL') }}
        </Button>
        <Button
          v-if="isFolderView"
          size="xs"
          variant="solid"
          color="blue"
          :disabled="!folderNameLocal"
          @click="updateSavedCustomViews"
        >
          {{ t('FILTER.UPDATE_BUTTON_LABEL') }}
        </Button>
        <Button
          v-else
          size="xs"
          variant="solid"
          color="blue"
          @click="validateAndSubmit"
        >
          {{ t('FILTER.SUBMIT_BUTTON_LABEL') }}
        </Button>
      </div>
    </div>
  </div>
</template>

<script setup>
import { computed, nextTick, ref, watch } from 'vue';
import { OnClickOutside } from '@vueuse/components';
import { useEventListener } from '@vueuse/core';
import { useI18n } from 'vue-i18n';

import Avatar from 'dashboard/components-next/avatar/Avatar.vue';
import Button from 'dashboard/components-next/button/Button.vue';
import Input from 'dashboard/components-next/input/Input.vue';
import Checkbox from 'dashboard/components-next/checkbox/Checkbox.vue';
import { RESOURCE_COLORS } from 'dashboard/routes/dashboard/scheduling/constants';

const props = defineProps({
  modelValue: {
    type: Array,
    default: () => [],
  },
  resources: {
    type: Array,
    default: () => [],
  },
  archivedResources: {
    type: Array,
    default: () => [],
  },
  compact: {
    type: Boolean,
    default: false,
  },
  emptyMeansAll: {
    type: Boolean,
    default: false,
  },
  singleSelect: {
    type: Boolean,
    default: false,
  },
  canManage: {
    type: Boolean,
    default: false,
  },
});

const emit = defineEmits([
  'update:modelValue',
  'createSpecialist',
  'editSpecialist',
  'restoreSpecialist',
]);

const MOBILE_SEARCH_THRESHOLD = 8;

const { t } = useI18n();

const isOpen = ref(false);
const query = ref('');
const isArchivedExpanded = ref(false);
const triggerRef = ref(null);
const dropdownStyle = ref({});
const teleportTarget = ref('body');

const isSingleSpecialistPicker = computed(
  () => props.emptyMeansAll || props.singleSelect
);

const showSearch = computed(() => {
  if (!isSingleSpecialistPicker.value) return true;
  return (
    props.resources.length + props.archivedResources.length >
    MOBILE_SEARCH_THRESHOLD
  );
});

const normalizedQuery = computed(() =>
  showSearch.value ? query.value.trim().toLowerCase() : ''
);

watch(showSearch, visible => {
  if (!visible && query.value) {
    query.value = '';
  }
});

const matchesQuery = resource => {
  if (!normalizedQuery.value) return true;

  return [resource.name, resource.specialty]
    .filter(Boolean)
    .some(field => String(field).toLowerCase().includes(normalizedQuery.value));
};

const filteredResources = computed(() => props.resources.filter(matchesQuery));

const filteredArchivedResources = computed(() =>
  props.archivedResources.filter(matchesQuery)
);

const selectedResources = computed(() => {
  const allResources = props.singleSelect
    ? [...props.resources, ...props.archivedResources]
    : props.resources;
  return allResources.filter(resource =>
    props.modelValue.includes(resource.id)
  );
});

const selectedSingleResource = computed(() =>
  props.modelValue.length === 1 ? selectedResources.value[0] || null : null
);

const buttonLabel = computed(() => {
  if (!props.modelValue.length) {
    if (props.singleSelect) {
      return t('SCHEDULING.TOOLBAR.RESOURCES');
    }
    return props.emptyMeansAll
      ? t('SCHEDULING.SIDEBAR.ALL_SPECIALISTS')
      : t('SCHEDULING.TOOLBAR.RESOURCES_SELECTED', { count: 0 });
  }

  if (props.modelValue.length === 1) {
    return (
      selectedResources.value[0]?.name || t('SCHEDULING.TOOLBAR.RESOURCES')
    );
  }

  return t('SCHEDULING.TOOLBAR.RESOURCES_SELECTED', {
    count: props.modelValue.length,
  });
});

const isImportedResource = resource =>
  Boolean(resource?.customAttributes?.medelement_specialist_code);

const resourceColor = resource => resource?.color || RESOURCE_COLORS[0];

const resolveTeleportTarget = () => {
  const overlayElement = triggerRef.value?.closest(
    'dialog[open], [data-legacy-modal], .modal-mask'
  );
  teleportTarget.value = overlayElement || 'body';
};

const updateDropdownPosition = () => {
  if (!isOpen.value || !triggerRef.value) return;

  const rect = triggerRef.value.getBoundingClientRect();
  const viewportPadding = 8;
  const width = Math.min(
    Math.max(rect.width, 288),
    window.innerWidth - viewportPadding * 2
  );
  const left = Math.min(
    Math.max(rect.left, viewportPadding),
    window.innerWidth - width - viewportPadding
  );
  const top = Math.max(rect.bottom + 8, viewportPadding);
  const maxHeight = Math.max(window.innerHeight - top - viewportPadding, 240);

  dropdownStyle.value = {
    left: `${Math.round(left)}px`,
    maxHeight: `${Math.round(maxHeight)}px`,
    top: `${Math.round(top)}px`,
    width: `${Math.round(width)}px`,
  };
};

const toggleDropdown = () => {
  isOpen.value = !isOpen.value;

  if (!isOpen.value) return;

  resolveTeleportTarget();
  query.value = '';
  isArchivedExpanded.value = false;
  nextTick(() => {
    updateDropdownPosition();
  });
};

const toggleResource = resourceId => {
  if (props.singleSelect) {
    const isCurrentlySoleSelected =
      props.modelValue.length === 1 &&
      Number(props.modelValue[0]) === Number(resourceId);
    if (!isCurrentlySoleSelected) {
      emit('update:modelValue', [resourceId]);
    }
    isOpen.value = false;
    return;
  }

  if (props.emptyMeansAll) {
    const isCurrentlySoleSelected =
      props.modelValue.length === 1 &&
      Number(props.modelValue[0]) === Number(resourceId);
    emit('update:modelValue', isCurrentlySoleSelected ? [] : [resourceId]);
    isOpen.value = false;
    return;
  }

  if (props.modelValue.includes(resourceId)) {
    emit(
      'update:modelValue',
      props.modelValue.filter(id => id !== resourceId)
    );
    return;
  }

  emit('update:modelValue', [...props.modelValue, resourceId]);
};

const selectAll = () => {
  if (props.emptyMeansAll) {
    emit('update:modelValue', []);
    isOpen.value = false;
    return;
  }

  emit(
    'update:modelValue',
    props.resources.map(resource => resource.id)
  );
};

const clearSelection = () => {
  emit('update:modelValue', []);
};

const handleCreateSpecialist = () => {
  isOpen.value = false;
  emit('createSpecialist');
};

const handleEditSpecialist = resource => {
  isOpen.value = false;
  emit('editSpecialist', resource);
};

const handleRestoreSpecialist = resource => {
  isOpen.value = false;
  emit('restoreSpecialist', resource);
};

watch(
  () => props.resources,
  () => {
    if (!isOpen.value) return;
    nextTick(() => updateDropdownPosition());
  },
  { deep: true }
);

useEventListener(window, 'resize', updateDropdownPosition);
useEventListener(window, 'scroll', updateDropdownPosition, {
  capture: true,
  passive: true,
});
</script>

<template>
  <div ref="triggerRef" class="relative max-w-full min-w-0">
    <OnClickOutside
      :options="{ ignore: ['.scheduling-resource-filter-dropdown'] }"
      @trigger="isOpen = false"
    >
      <Button
        size="sm"
        color="slate"
        variant="outline"
        justify="start"
        :class="props.compact ? '!h-8' : '!h-10'"
        class="!max-w-full !rounded-lg !bg-n-alpha-black2 !px-3 !py-2 !font-normal !outline-n-weak hover:!outline-n-slate-6"
        @click="toggleDropdown"
      >
        <span
          v-if="emptyMeansAll && !singleSelect && selectedSingleResource"
          class="size-2 shrink-0 rounded-full"
          :style="{ backgroundColor: resourceColor(selectedSingleResource) }"
          aria-hidden="true"
        />
        <span class="min-w-0 flex-1 truncate text-left text-sm text-n-slate-12">
          {{ buttonLabel }}
        </span>
        <span
          class="size-4 shrink-0 text-n-slate-10"
          :class="[isOpen ? 'i-lucide-chevron-up' : 'i-lucide-chevron-down']"
          aria-hidden="true"
        />
      </Button>

      <Teleport :to="teleportTarget">
        <div
          v-if="isOpen"
          class="scheduling-resource-filter-dropdown fixed z-50 flex min-w-72 flex-col gap-2.5 rounded-xl bg-n-solid-2/95 p-3 shadow-lg outline outline-1 -outline-offset-1 outline-n-weak backdrop-blur-[16px]"
          :style="dropdownStyle"
        >
          <div
            v-if="isSingleSpecialistPicker && canManage"
            class="flex items-center justify-between gap-2"
          >
            <span class="text-xs font-medium text-n-slate-11">
              {{ t('SCHEDULING.SIDEBAR.TITLE') }}
            </span>
            <button
              type="button"
              data-testid="mobile-add-specialist-button"
              class="inline-flex items-center gap-1 rounded-md px-2 py-1 text-xs font-medium text-n-slate-11 hover:bg-n-alpha-2 hover:text-n-slate-12"
              @click="handleCreateSpecialist"
            >
              <span class="i-lucide-plus size-3.5" aria-hidden="true" />
              <span>{{ t('SCHEDULING.GENERAL.CREATE') }}</span>
            </button>
          </div>

          <Input
            v-if="showSearch"
            v-model="query"
            size="sm"
            :placeholder="t('SCHEDULING.TOOLBAR.RESOURCE_SEARCH')"
          />

          <div
            v-if="!isSingleSpecialistPicker"
            class="flex shrink-0 items-center justify-between gap-2"
          >
            <Button
              size="sm"
              variant="ghost"
              color="slate"
              :label="t('SCHEDULING.GENERAL.SELECT_ALL')"
              @click="selectAll"
            />
            <Button
              size="sm"
              variant="ghost"
              color="slate"
              :label="t('SCHEDULING.GENERAL.CLEAR')"
              @click="clearSelection"
            />
          </div>

          <div class="min-h-0 overflow-y-auto">
            <template v-if="isSingleSpecialistPicker">
              <div class="flex flex-col gap-0.5">
                <button
                  v-if="emptyMeansAll && !singleSelect"
                  type="button"
                  data-testid="mobile-all-specialists-item"
                  class="flex h-9 items-center gap-2 rounded-lg px-2 text-left text-sm transition-colors"
                  :class="
                    modelValue.length === 0
                      ? 'bg-n-alpha-2 font-medium text-n-slate-12'
                      : 'text-n-slate-11 hover:bg-n-alpha-1 hover:text-n-slate-12'
                  "
                  @click="selectAll"
                >
                  <span
                    class="i-lucide-users size-4 shrink-0 text-n-slate-10"
                    aria-hidden="true"
                  />
                  <span class="min-w-0 flex-1 truncate">
                    {{ t('SCHEDULING.SIDEBAR.ALL_SPECIALISTS') }}
                  </span>
                </button>

                <div
                  v-for="resource in filteredResources"
                  :key="resource.id"
                  class="flex items-center rounded-lg transition-colors"
                  :class="
                    modelValue.includes(resource.id)
                      ? 'bg-n-alpha-2 font-medium text-n-slate-12'
                      : 'text-n-slate-11 hover:bg-n-alpha-1 hover:text-n-slate-12'
                  "
                >
                  <button
                    type="button"
                    :title="
                      resource.specialty
                        ? `${resource.name} — ${resource.specialty}`
                        : resource.name
                    "
                    class="flex min-w-0 flex-1 items-center gap-2 rounded-lg px-2 py-2 text-left"
                    @click="toggleResource(resource.id)"
                  >
                    <span
                      v-if="!singleSelect"
                      class="size-2.5 shrink-0 rounded-full"
                      :style="{ backgroundColor: resourceColor(resource) }"
                      aria-hidden="true"
                    />
                    <span class="min-w-0 flex-1 truncate text-sm">
                      {{ resource.name }}
                    </span>
                  </button>
                  <button
                    v-if="canManage"
                    type="button"
                    data-testid="mobile-edit-specialist-button"
                    class="mr-1 inline-flex size-7 shrink-0 items-center justify-center rounded-md text-n-slate-10 hover:bg-n-alpha-2 hover:text-n-slate-12"
                    :aria-label="
                      t('SCHEDULING.SIDEBAR.EDIT_SPECIALIST', {
                        name: resource.name,
                      })
                    "
                    @click.stop="handleEditSpecialist(resource)"
                  >
                    <span class="i-lucide-pencil size-3.5" aria-hidden="true" />
                  </button>
                </div>

                <div
                  v-if="filteredArchivedResources.length > 0"
                  class="mt-2 border-t border-n-weak pt-2"
                >
                  <button
                    type="button"
                    class="flex h-7 w-full items-center gap-1.5 rounded-lg px-2 text-left text-xs font-medium text-n-slate-10 hover:bg-n-alpha-1 hover:text-n-slate-12"
                    @click="isArchivedExpanded = !isArchivedExpanded"
                  >
                    <span
                      class="i-lucide-chevron-right size-3.5 shrink-0 transition-transform"
                      :class="{ 'rotate-90': isArchivedExpanded }"
                      aria-hidden="true"
                    />
                    <span class="min-w-0 flex-1 truncate">
                      {{ t('SCHEDULING.SIDEBAR.ARCHIVED_TITLE') }}
                    </span>
                    <span
                      v-if="!singleSelect"
                      class="rounded-md bg-n-alpha-2 px-1.5 py-0.5 text-[11px] tabular-nums text-n-slate-11"
                    >
                      {{ filteredArchivedResources.length }}
                    </span>
                  </button>
                  <div
                    v-if="isArchivedExpanded"
                    class="mt-1 flex flex-col gap-0.5"
                  >
                    <div
                      v-for="resource in filteredArchivedResources"
                      :key="resource.id"
                      class="flex h-8 items-center gap-2 rounded-lg px-2 text-xs text-n-slate-10"
                    >
                      <span
                        v-if="!singleSelect"
                        class="size-2 shrink-0 rounded-full opacity-50"
                        :style="{ backgroundColor: resourceColor(resource) }"
                        aria-hidden="true"
                      />
                      <span class="min-w-0 flex-1 truncate">
                        {{ resource.name }}
                      </span>
                      <button
                        v-if="canManage && !isImportedResource(resource)"
                        type="button"
                        class="inline-flex size-6 shrink-0 items-center justify-center rounded-md text-n-slate-10 hover:bg-n-alpha-2 hover:text-n-slate-12"
                        :aria-label="
                          t('SCHEDULING.SIDEBAR.RESTORE_SPECIALIST', {
                            name: resource.name,
                          })
                        "
                        @click.stop="handleRestoreSpecialist(resource)"
                      >
                        <span
                          class="i-lucide-rotate-ccw size-3.5"
                          aria-hidden="true"
                        />
                      </button>
                      <button
                        v-if="canManage"
                        type="button"
                        class="inline-flex size-6 shrink-0 items-center justify-center rounded-md text-n-slate-10 hover:bg-n-alpha-2 hover:text-n-slate-12"
                        :aria-label="
                          t('SCHEDULING.SIDEBAR.EDIT_SPECIALIST', {
                            name: resource.name,
                          })
                        "
                        @click.stop="handleEditSpecialist(resource)"
                      >
                        <span
                          class="i-lucide-pencil size-3.5"
                          aria-hidden="true"
                        />
                      </button>
                    </div>
                  </div>
                </div>
              </div>
            </template>

            <div v-else class="flex flex-col divide-y divide-n-weak">
              <button
                v-for="resource in filteredResources"
                :key="resource.id"
                type="button"
                class="flex items-center gap-3 rounded-xl px-2 py-3 text-left transition-colors hover:bg-n-alpha-2"
                @click="toggleResource(resource.id)"
              >
                <Checkbox
                  :model-value="modelValue.includes(resource.id)"
                  aria-hidden="true"
                  class="pointer-events-none shrink-0"
                  tabindex="-1"
                />
                <Avatar
                  :src="resource.photoUrl || ''"
                  :name="resource.name"
                  :size="28"
                />
                <div class="flex flex-col items-start min-w-0 text-start">
                  <span class="text-sm font-medium text-n-slate-12">
                    {{ resource.name }}
                  </span>
                  <span
                    v-if="resource.specialty"
                    class="text-xs text-n-slate-11"
                  >
                    {{ resource.specialty }}
                  </span>
                </div>
              </button>
            </div>
          </div>
        </div>
      </Teleport>
    </OnClickOutside>
  </div>
</template>

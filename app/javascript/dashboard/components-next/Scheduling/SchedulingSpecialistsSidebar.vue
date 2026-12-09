<script setup>
import { computed, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';

const props = defineProps({
  activeResources: {
    type: Array,
    default: () => [],
  },
  archivedResources: {
    type: Array,
    default: () => [],
  },
  selectedResourceIds: {
    type: Array,
    default: () => [],
  },
  isLoading: {
    type: Boolean,
    default: false,
  },
  canManage: {
    type: Boolean,
    default: false,
  },
});

const emit = defineEmits([
  'toggleSpecialist',
  'createSpecialist',
  'editSpecialist',
  'restoreSpecialist',
]);

const SEARCH_THRESHOLD = 8;

const { t } = useI18n();

const searchQuery = ref('');
const isArchivedExpanded = ref(false);
const archivedSearchExpanded = ref(null);

const totalSpecialistsCount = computed(
  () => props.activeResources.length + props.archivedResources.length
);

const showSearch = computed(
  () => totalSpecialistsCount.value > SEARCH_THRESHOLD
);

const normalizedQuery = computed(() =>
  showSearch.value ? searchQuery.value.trim().toLowerCase() : ''
);

watch(showSearch, visible => {
  if (!visible && searchQuery.value) {
    searchQuery.value = '';
  }
});

watch(normalizedQuery, () => {
  archivedSearchExpanded.value = null;
});

const matchesSearch = resource => {
  if (!normalizedQuery.value) return true;

  return [resource.name, resource.specialty]
    .filter(Boolean)
    .some(field => String(field).toLowerCase().includes(normalizedQuery.value));
};

const filteredActiveResources = computed(() =>
  props.activeResources.filter(matchesSearch)
);

const filteredArchivedResources = computed(() =>
  props.archivedResources.filter(matchesSearch)
);

const normalizedSelectedIds = computed(() =>
  props.selectedResourceIds.map(id => Number(id))
);

const isSpecialistActive = resourceId =>
  normalizedSelectedIds.value.includes(Number(resourceId));

const isImportedResource = resource =>
  Boolean(resource?.customAttributes?.medelement_specialist_code);

const hasArchivedSection = computed(() =>
  normalizedQuery.value
    ? filteredArchivedResources.value.length > 0
    : props.archivedResources.length > 0
);

const hasArchivedSearchMatches = computed(
  () =>
    Boolean(normalizedQuery.value) && filteredArchivedResources.value.length > 0
);

const isArchivedListVisible = computed(() => {
  if (hasArchivedSearchMatches.value) {
    return archivedSearchExpanded.value !== null
      ? archivedSearchExpanded.value
      : true;
  }

  return isArchivedExpanded.value;
});

const toggleArchivedSection = () => {
  if (hasArchivedSearchMatches.value) {
    archivedSearchExpanded.value = !isArchivedListVisible.value;
    return;
  }

  isArchivedExpanded.value = !isArchivedExpanded.value;
};

const clearSearch = () => {
  searchQuery.value = '';
};
</script>

<template>
  <aside
    data-testid="scheduling-specialists-sidebar"
    :aria-label="t('SIDEBAR.SCHEDULING')"
    class="hidden md:flex h-full w-[224px] flex-shrink-0 flex-col border-n-weak bg-n-background ltr:border-r rtl:border-l"
  >
    <header
      class="flex h-14 flex-shrink-0 items-center justify-between gap-2 border-b border-n-weak px-3"
    >
      <h2 class="m-0 min-w-0 truncate text-sm font-medium text-n-slate-12">
        {{ t('SIDEBAR.SCHEDULING') }}
      </h2>
      <button
        v-if="canManage"
        type="button"
        data-testid="add-specialist-button"
        class="inline-flex size-7 flex-shrink-0 items-center justify-center rounded-lg text-n-slate-11 transition-all duration-150 ease-out hover:bg-n-alpha-2 hover:text-n-slate-12 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-n-brand active:scale-[0.97]"
        :aria-label="t('SCHEDULING.SIDEBAR.ADD_SPECIALIST')"
        :title="t('SCHEDULING.SIDEBAR.ADD_SPECIALIST')"
        @click="emit('createSpecialist')"
      >
        <span class="i-lucide-plus size-4" aria-hidden="true" />
      </button>
    </header>

    <div v-if="showSearch" class="flex-shrink-0 px-2 pt-2">
      <div
        class="flex h-8 items-center gap-1.5 rounded-lg bg-n-alpha-black2 px-2 outline outline-1 -outline-offset-1 outline-n-weak transition-colors duration-150 focus-within:outline-n-slate-7"
      >
        <span
          class="i-lucide-search size-3.5 flex-shrink-0 text-n-slate-10"
          aria-hidden="true"
        />
        <input
          v-model="searchQuery"
          type="search"
          data-testid="specialists-search-input"
          class="reset-base !m-0 !h-full !min-h-0 min-w-0 flex-1 !appearance-none !border-0 !bg-transparent !p-0 text-xs leading-none text-n-slate-12 !shadow-none placeholder:text-n-slate-10 focus:!border-0 focus:!bg-transparent focus:!shadow-none focus:!outline-none focus:!ring-0"
          :placeholder="t('SCHEDULING.SIDEBAR.SEARCH_PLACEHOLDER')"
          :aria-label="t('SCHEDULING.SIDEBAR.SEARCH_PLACEHOLDER')"
        />
        <button
          v-if="searchQuery"
          type="button"
          data-testid="specialists-search-clear"
          class="inline-flex size-4 flex-shrink-0 items-center justify-center rounded text-n-slate-10 hover:text-n-slate-12"
          :aria-label="t('SCHEDULING.GENERAL.CLEAR')"
          @click="clearSearch"
        >
          <span class="i-lucide-x size-3" aria-hidden="true" />
        </button>
      </div>
    </div>

    <nav class="min-h-0 flex-1 overflow-y-auto px-2 py-2 no-scrollbar">
      <div
        v-if="isLoading && totalSpecialistsCount === 0"
        data-testid="specialists-loading"
        class="flex flex-col gap-1.5 py-1"
      >
        <div
          v-for="index in 4"
          :key="index"
          class="h-8 animate-pulse rounded-lg bg-n-alpha-2"
        />
      </div>

      <template v-else>
        <ul
          v-if="filteredActiveResources.length > 0"
          class="m-0 flex list-none flex-col gap-0.5 p-0"
        >
          <li
            v-for="resource in filteredActiveResources"
            :key="resource.id"
            data-testid="specialist-row"
            :data-specialist-id="resource.id"
            class="group relative flex min-w-0 items-center rounded-lg transition-colors duration-150 ease-out"
            :class="
              isSpecialistActive(resource.id)
                ? 'bg-n-alpha-2 text-n-slate-12 font-medium'
                : 'text-n-slate-11 hover:bg-n-alpha-1 hover:text-n-slate-12'
            "
          >
            <button
              type="button"
              data-testid="specialist-filter-button"
              :aria-pressed="isSpecialistActive(resource.id)"
              :title="
                resource.specialty
                  ? `${resource.name} — ${resource.specialty}`
                  : resource.name
              "
              class="flex h-8 min-w-0 flex-1 items-center rounded-lg px-2.5 text-left text-sm focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-n-brand"
              @click="emit('toggleSpecialist', resource.id)"
            >
              <span class="min-w-0 flex-1 truncate">
                {{ resource.name }}
              </span>
            </button>
            <button
              v-if="canManage"
              type="button"
              data-testid="edit-specialist-button"
              class="mr-1 inline-flex size-6 flex-shrink-0 items-center justify-center rounded-md text-n-slate-10 opacity-0 transition-opacity duration-150 ease-out hover:bg-n-alpha-2 hover:text-n-slate-12 focus-visible:opacity-100 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-n-brand group-hover:opacity-100 group-focus-within:opacity-100 active:scale-[0.97]"
              :aria-label="
                t('SCHEDULING.SIDEBAR.EDIT_SPECIALIST', {
                  name: resource.name,
                })
              "
              :title="t('SCHEDULING.GENERAL.EDIT')"
              @click.stop="emit('editSpecialist', resource)"
            >
              <span class="i-lucide-pencil size-3.5" aria-hidden="true" />
            </button>
          </li>
        </ul>

        <p
          v-else-if="normalizedQuery && !filteredArchivedResources.length"
          data-testid="specialists-no-matches"
          class="mb-0 mt-3 px-2 text-xs text-n-slate-10"
        >
          {{ t('SCHEDULING.SIDEBAR.NO_MATCHES') }}
        </p>

        <div
          v-else-if="activeResources.length === 0"
          data-testid="specialists-empty"
          class="mt-3 flex flex-col items-start gap-1.5 px-2"
        >
          <p class="mb-0 text-xs text-n-slate-10">
            {{ t('SCHEDULING.SIDEBAR.EMPTY') }}
          </p>
          <button
            v-if="canManage"
            type="button"
            class="text-xs font-medium text-n-blue-11 hover:underline"
            @click="emit('createSpecialist')"
          >
            {{ t('SCHEDULING.SIDEBAR.ADD_SPECIALIST') }}
          </button>
        </div>

        <section
          v-if="hasArchivedSection"
          data-testid="archived-specialists-section"
          class="mt-3 border-t border-n-weak pt-2"
        >
          <button
            type="button"
            data-testid="archived-specialists-toggle"
            :aria-expanded="isArchivedListVisible"
            class="flex h-7 w-full items-center gap-1.5 rounded-lg px-2 text-left text-xs font-medium text-n-slate-10 transition-colors duration-150 ease-out hover:bg-n-alpha-1 hover:text-n-slate-12 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-n-brand"
            @click="toggleArchivedSection"
          >
            <span
              class="i-lucide-chevron-right size-3.5 flex-shrink-0 transition-transform duration-150 ease-out"
              :class="{ 'rotate-90': isArchivedListVisible }"
              aria-hidden="true"
            />
            <span class="min-w-0 flex-1 truncate">
              {{ t('SCHEDULING.SIDEBAR.ARCHIVED_TITLE') }}
            </span>
          </button>

          <ul
            v-if="isArchivedListVisible"
            data-testid="archived-specialists-list"
            class="m-0 mt-1 flex list-none flex-col gap-0.5 p-0"
          >
            <li
              v-for="resource in filteredArchivedResources"
              :key="resource.id"
              data-testid="archived-specialist-row"
              :data-specialist-id="resource.id"
              class="group flex h-8 min-w-0 items-center gap-1.5 rounded-lg px-2.5 transition-colors duration-150 ease-out"
              :class="
                isSpecialistActive(resource.id)
                  ? 'bg-n-alpha-2 font-medium text-n-slate-12'
                  : 'text-n-slate-10 hover:bg-n-alpha-1 hover:text-n-slate-11'
              "
            >
              <span
                class="min-w-0 flex-1 truncate text-xs"
                :title="resource.name"
              >
                {{ resource.name }}
              </span>
              <div
                v-if="canManage"
                class="flex flex-shrink-0 items-center gap-0.5 opacity-0 transition-opacity duration-150 ease-out focus-within:opacity-100 group-hover:opacity-100 group-focus-within:opacity-100"
              >
                <button
                  v-if="!isImportedResource(resource)"
                  type="button"
                  data-testid="restore-specialist-button"
                  class="inline-flex size-6 items-center justify-center rounded-md text-n-slate-10 hover:bg-n-alpha-2 hover:text-n-slate-12 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-n-brand active:scale-[0.97]"
                  :aria-label="
                    t('SCHEDULING.SIDEBAR.RESTORE_SPECIALIST', {
                      name: resource.name,
                    })
                  "
                  :title="t('SCHEDULING.GENERAL.ACTIVATE')"
                  @click.stop="emit('restoreSpecialist', resource)"
                >
                  <span
                    class="i-lucide-rotate-ccw size-3.5"
                    aria-hidden="true"
                  />
                </button>
                <button
                  type="button"
                  data-testid="edit-archived-specialist-button"
                  class="inline-flex size-6 items-center justify-center rounded-md text-n-slate-10 hover:bg-n-alpha-2 hover:text-n-slate-12 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-n-brand active:scale-[0.97]"
                  :aria-label="
                    t('SCHEDULING.SIDEBAR.EDIT_SPECIALIST', {
                      name: resource.name,
                    })
                  "
                  :title="t('SCHEDULING.GENERAL.EDIT')"
                  @click.stop="emit('editSpecialist', resource)"
                >
                  <span class="i-lucide-pencil size-3.5" aria-hidden="true" />
                </button>
              </div>
            </li>
          </ul>
        </section>
      </template>
    </nav>
  </aside>
</template>

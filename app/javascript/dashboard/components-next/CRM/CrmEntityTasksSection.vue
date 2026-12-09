<script setup>
import { computed, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import { useRoute, useRouter } from 'vue-router';
import { useMapGetter } from 'dashboard/composables/store';
import { useAlert } from 'dashboard/composables';
import { usePolicy } from 'dashboard/composables/usePolicy';
import { CRM_TASK_MANAGE_PERMISSIONS } from 'dashboard/constants/permissions';
import CrmTasksAPI from 'dashboard/api/crm/tasks';
import {
  formatCrmErrorMessage,
  normalizeMeta,
  normalizePayload,
} from 'dashboard/stores/crm/shared';
import { useCrmReferencesStore } from 'dashboard/stores/crm/references';
import { taskStatusLabel } from 'dashboard/components-next/CRM/taskCatalogLabels';
import { buildTaskTypeResolver } from 'dashboard/components-next/CRM/taskTypeMetadata';
import Button from 'dashboard/components-next/button/Button.vue';
import CrmContactTaskDrawer from './CrmContactTaskDrawer.vue';
import CrmTaskCompletionDialog from './CrmTaskCompletionDialog.vue';

const props = defineProps({
  contact: { type: Object, default: null },
  appointment: { type: Object, default: null },
  compact: { type: Boolean, default: false },
  timezone: { type: String, default: '' },
});

const { locale, t } = useI18n();
const route = useRoute();
const router = useRouter();
const references = useCrmReferencesStore();
const agents = useMapGetter('agents/getAgents');
const { checkPermissions } = usePolicy();
const canManageTasks = computed(() =>
  checkPermissions(CRM_TASK_MANAGE_PERMISSIONS)
);

const tasks = ref([]);
const loading = ref(false);
const saving = ref(false);
const hasMore = ref(false);
const page = ref(0);
const createOpen = ref(false);
const completionDialog = ref(null);
let generation = 0;

const entityKey = computed(() => {
  if (props.appointment?.id) return `appointment:${props.appointment.id}`;
  if (props.contact?.id) return `contact:${props.contact.id}`;
  return '';
});

const taskTypeResolver = computed(() =>
  buildTaskTypeResolver(references.taskTypes, t)
);
const taskTypeMeta = task => taskTypeResolver.value(task);

const sortedTasks = computed(() =>
  [...tasks.value].sort((a, b) => {
    const aDone = Boolean(a.completedAt || a.cancelledAt);
    const bDone = Boolean(b.completedAt || b.cancelledAt);
    if (aDone !== bDone) return Number(aDone) - Number(bDone);
    return String(a.dueAt || a.dueOn || '').localeCompare(
      String(b.dueAt || b.dueOn || '')
    );
  })
);

const statusLabel = task => {
  const status = references.taskStatuses.find(
    item => Number(item.id) === Number(task.statusId)
  );
  return status ? taskStatusLabel(status, t) : '';
};

const assigneeLabel = task =>
  (agents.value || []).find(item => Number(item.id) === Number(task.assigneeId))
    ?.name || '';

const dueLabel = task => {
  const value = task.dueAt || task.dueOn;
  if (!value) return '';
  const date = new Date(value);
  return Number.isNaN(date.getTime())
    ? ''
    : new Intl.DateTimeFormat(locale?.value || 'ru', {
        day: '2-digit',
        month: '2-digit',
        year: 'numeric',
        ...(task.dueAt ? { hour: '2-digit', minute: '2-digit' } : {}),
      }).format(date);
};

const deduplicateTasks = list => {
  const seen = new Set();
  return list.filter(item => {
    const id = Number(item?.id);
    if (!id || seen.has(id)) return false;
    seen.add(id);
    return true;
  });
};

const loadTasks = async (nextPage = 1) => {
  if (!entityKey.value) return;
  generation += 1;
  const request = generation;
  loading.value = true;
  try {
    const params = {
      page: nextPage,
      per_page: 50,
    };
    if (props.appointment?.id) {
      params.appointment_id = props.appointment.id;
    } else if (props.contact?.id) {
      params.contact_id = props.contact.id;
    }
    const { data } = await CrmTasksAPI.get(params);
    if (request !== generation) return;
    const incoming = normalizePayload(data);
    tasks.value =
      nextPage === 1
        ? deduplicateTasks(incoming)
        : deduplicateTasks([...tasks.value, ...incoming]);
    page.value = nextPage;
    hasMore.value = Boolean(normalizeMeta(data).hasMore);
  } catch (error) {
    if (request === generation) useAlert(formatCrmErrorMessage(error, t));
  } finally {
    if (request === generation) loading.value = false;
  }
};

watch(
  entityKey,
  async key => {
    tasks.value = [];
    if (!key) return;
    await Promise.all([
      references.loadTaskStatuses(),
      references.loadTaskTypes(),
      loadTasks(),
    ]);
  },
  { immediate: true }
);

const openTask = task =>
  router.push({
    name: 'crm_tasks_index',
    params: { accountId: route.params.accountId },
    query: { taskId: task.id },
  });

const completeTask = task => {
  if (!canManageTasks.value) return;
  completionDialog.value?.open(task);
};

const saveCompletion = async ({ task, taskOutcomeId, note }) => {
  if (!canManageTasks.value) return;
  saving.value = true;
  try {
    await CrmTasksAPI.complete(task.id, {
      task_outcome_id: taskOutcomeId,
      outcome_note: note,
      lock_version: task.lockVersion,
    });
    completionDialog.value?.close();
    await loadTasks();
  } catch (error) {
    useAlert(formatCrmErrorMessage(error, t));
  } finally {
    saving.value = false;
  }
};
</script>

<template>
  <section
    :class="
      compact
        ? 'appointment-drawer-section rounded-xl border border-n-weak p-3'
        : 'flex flex-col gap-3 px-6 py-4'
    "
    data-testid="crm-entity-tasks-section"
  >
    <div class="flex items-center justify-between gap-2">
      <div class="flex items-center gap-1.5">
        <h3 class="m-0 text-sm font-semibold text-n-slate-12">
          {{ t('CRM.TASKS.PANEL_TITLE') }}
        </h3>
        <span
          v-if="tasks.length"
          class="rounded-full bg-n-alpha-2 px-1.5 py-0.5 text-[11px] font-medium text-n-slate-11 tabular-nums"
        >
          {{ tasks.length }}
        </span>
      </div>
      <Button
        v-if="canManageTasks"
        type="button"
        size="xs"
        variant="ghost"
        color="slate"
        icon="i-lucide-plus"
        :label="t('CRM.TASKS.PANEL_ADD')"
        data-testid="crm-entity-tasks-add"
        @click="createOpen = true"
      />
    </div>

    <p v-if="!loading && !tasks.length" class="m-0 text-sm text-n-slate-11">
      {{ t('CRM.TASKS.PANEL_EMPTY') }}
    </p>

    <ul
      v-else-if="sortedTasks.length"
      class="m-0 flex flex-col gap-2 p-0 list-none"
    >
      <li
        v-for="task in sortedTasks"
        :key="task.id"
        class="flex min-w-0 items-start gap-2 rounded-lg border border-n-weak bg-n-surface-1 px-2.5 py-2 text-sm transition-colors duration-150 hover:border-n-slate-6"
        data-testid="crm-entity-task-item"
      >
        <button
          v-if="canManageTasks && !task.completedAt && !task.cancelledAt"
          type="button"
          class="mt-0.5 size-4 shrink-0 rounded border border-n-strong transition-transform duration-150 hover:border-n-brand active:scale-[0.95]"
          :aria-label="t('CRM.TASKS.RESULT_DIALOG.ACTION')"
          data-testid="crm-entity-task-complete"
          @click="completeTask(task)"
        />
        <span
          v-else-if="task.completedAt || task.cancelledAt"
          class="i-lucide-check mt-0.5 size-4 shrink-0 text-n-teal-11"
          aria-hidden="true"
        />
        <button
          type="button"
          class="min-w-0 flex-1 text-left"
          @click="openTask(task)"
        >
          <span
            class="flex items-center gap-1.5 font-medium text-n-slate-12"
            :class="
              task.completedAt || task.cancelledAt
                ? 'line-through opacity-70'
                : ''
            "
          >
            <span
              class="size-3.5 shrink-0"
              :class="taskTypeMeta(task).icon"
              :style="{ color: taskTypeMeta(task).color }"
              aria-hidden="true"
            />
            <span class="min-w-0 break-words">{{ task.title }}</span>
          </span>
          <span class="mt-0.5 block text-xs text-n-slate-11 tabular-nums">
            {{
              [
                taskTypeMeta(task).label,
                dueLabel(task),
                assigneeLabel(task),
                statusLabel(task),
              ]
                .filter(Boolean)
                .join(' · ')
            }}
          </span>
        </button>
      </li>
    </ul>

    <button
      v-if="hasMore && !loading"
      type="button"
      class="self-start text-xs font-medium text-n-blue-11 hover:underline"
      @click="loadTasks(page + 1)"
    >
      {{ t('CRM.TASKS.PANEL_MORE') }}
    </button>

    <CrmContactTaskDrawer
      v-if="canManageTasks"
      v-model="createOpen"
      :contact="contact"
      :appointment="appointment"
      :timezone="timezone"
      @created="loadTasks()"
    />
    <CrmTaskCompletionDialog
      v-if="canManageTasks"
      ref="completionDialog"
      :task-types="references.taskTypes"
      :is-loading="saving"
      @confirm="saveCompletion"
    />
  </section>
</template>

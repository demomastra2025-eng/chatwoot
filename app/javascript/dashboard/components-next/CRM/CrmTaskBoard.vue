<script setup>
import { computed, onBeforeUnmount, onMounted, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import { useMediaQuery } from '@vueuse/core';
import Draggable from 'vuedraggable';

import Avatar from 'dashboard/components-next/avatar/Avatar.vue';
import Button from 'dashboard/components-next/button/Button.vue';
import { buildTaskTypeResolver } from './taskTypeMetadata';
import {
  groupTasksByTime,
  taskDueDate,
  visibleTaskTimeBuckets,
} from 'dashboard/routes/dashboard/crm/taskTimeBuckets';

const props = defineProps({
  taskTypeResolver: {
    type: Function,
    default: null,
  },
  assignees: {
    type: Array,
    default: () => [],
  },
  canManage: {
    type: Boolean,
    default: false,
  },
  bucketLoading: {
    type: Object,
    default: () => ({}),
  },
  bucketLoadFailed: {
    type: Object,
    default: () => ({}),
  },
  bucketMeta: {
    type: Object,
    default: () => ({}),
  },
  dealNames: {
    type: Object,
    default: () => ({}),
  },
  filtered: {
    type: Boolean,
    default: false,
  },
  tasks: {
    type: Array,
    default: () => [],
  },
});

const emit = defineEmits(['changeDueDate', 'loadMore', 'selectTask']);
const { locale, t } = useI18n();
const prefersReducedMotion = useMediaQuery('(prefers-reduced-motion: reduce)');
const assigneeNameById = computed(() =>
  props.assignees.reduce((result, assignee) => {
    result[Number(assignee.value)] = assignee.label;
    return result;
  }, {})
);

const localeCode = computed(
  () => locale.value?.replace(/_/g, '-') || undefined
);
const groupedTasks = ref(groupTasksByTime(props.tasks));
const visibleBucketKeys = ref(visibleTaskTimeBuckets(groupedTasks.value));

watch(
  [() => props.tasks, () => props.bucketMeta],
  ([tasks]) => {
    groupedTasks.value = groupTasksByTime(tasks);
    const visibleFromTasks = visibleTaskTimeBuckets(groupedTasks.value);
    visibleBucketKeys.value = Object.keys(groupedTasks.value).filter(
      key =>
        visibleFromTasks.includes(key) ||
        Number(props.bucketMeta[key]?.count || 0) > 0
    );
  },
  { deep: true }
);

const bucketDisplayMeta = computed(() => ({
  future: {
    colorClass: 'bg-n-slate-5',
    label: t('CRM.TASKS.BOARD.TIME_BUCKETS.FUTURE'),
  },
  nextWeek: {
    colorClass: 'bg-n-slate-5',
    label: t('CRM.TASKS.BOARD.TIME_BUCKETS.NEXT_WEEK'),
  },
  overdue: {
    colorClass: 'bg-n-ruby-7',
    label: t('CRM.TASKS.BOARD.TIME_BUCKETS.OVERDUE'),
  },
  today: {
    colorClass: 'bg-n-teal-7',
    label: t('CRM.TASKS.BOARD.TIME_BUCKETS.TODAY'),
  },
  tomorrow: {
    colorClass: 'bg-n-slate-5',
    label: t('CRM.TASKS.BOARD.TIME_BUCKETS.TOMORROW'),
  },
  thisMonth: {
    colorClass: 'bg-n-slate-5',
    label: t('CRM.TASKS.BOARD.TIME_BUCKETS.THIS_MONTH'),
  },
  unscheduled: {
    colorClass: 'bg-n-slate-4',
    label: t('CRM.TASKS.BOARD.TIME_BUCKETS.UNSCHEDULED'),
  },
}));

const boardColumns = computed(() =>
  visibleBucketKeys.value.map(key => ({
    ...bucketDisplayMeta.value[key],
    hasMore: Boolean(props.bucketMeta[key]?.hasMore),
    key,
    loadFailed: Boolean(props.bucketLoadFailed[key]),
    loading: Boolean(props.bucketLoading[key]),
    totalCount: Number(
      props.bucketMeta[key]?.count || groupedTasks.value[key].length
    ),
    tasks: groupedTasks.value[key],
  }))
);

const handleColumnChange = (event, bucket) => {
  if (!event.added || !props.canManage) return;

  const task = groupedTasks.value[bucket][event.added.newIndex];
  emit('changeDueDate', { bucket, task });
};

const fallbackTaskTypeResolver = computed(() => buildTaskTypeResolver([], t));

const formatDateLabel = task => {
  const value = taskDueDate(task);
  if (!value) return t('CRM.TASKS.BOARD.TIME_BUCKETS.UNSCHEDULED');

  const options = {
    day: 'numeric',
    month: 'short',
  };
  if (!task.allDay) {
    options.hour = '2-digit';
    options.minute = '2-digit';
  }

  return new Intl.DateTimeFormat(localeCode.value, options).format(value);
};

const activityTypeMeta = task =>
  (props.taskTypeResolver || fallbackTaskTypeResolver.value)(task);

const boardScrollContainer = ref(null);
const sentinelElements = new Map();
const intersectingBuckets = new Set();
const lastAutoLoadSignature = new Map();
let sentinelObserver = null;

const bucketLoadSignature = bucketKey => {
  const meta = props.bucketMeta[bucketKey];
  const bucketTasks = groupedTasks.value[bucketKey] || [];
  const lastTaskId = bucketTasks[bucketTasks.length - 1]?.id ?? '';
  return `${Number(meta?.page || 1)}:${Number(meta?.count || 0)}:${bucketTasks.length}:${lastTaskId}`;
};

const tryAutoLoadBucket = bucketKey => {
  const meta = props.bucketMeta[bucketKey];
  if (
    !meta?.hasMore ||
    props.bucketLoading[bucketKey] ||
    props.bucketLoadFailed[bucketKey]
  ) {
    return;
  }

  const signature = bucketLoadSignature(bucketKey);
  if (lastAutoLoadSignature.get(bucketKey) === signature) return;

  lastAutoLoadSignature.set(bucketKey, signature);
  emit('loadMore', bucketKey);
};

const handleRetryLoadMore = bucketKey => {
  lastAutoLoadSignature.delete(bucketKey);
  emit('loadMore', bucketKey);
};

const setSentinelRef = (bucketKey, el) => {
  const prevEl = sentinelElements.get(bucketKey);
  if (prevEl === el) return;

  if (prevEl) {
    sentinelObserver?.unobserve(prevEl);
    sentinelElements.delete(bucketKey);
  }

  if (el) {
    sentinelElements.set(bucketKey, el);
    sentinelObserver?.observe(el);
  } else {
    intersectingBuckets.delete(bucketKey);
  }
};

watch(
  [
    () => props.bucketLoading,
    () => props.bucketLoadFailed,
    () => props.bucketMeta,
    () => props.tasks,
  ],
  () => {
    Array.from(lastAutoLoadSignature.keys()).forEach(bucketKey => {
      if (
        !props.bucketMeta[bucketKey]?.hasMore ||
        props.bucketLoadFailed[bucketKey]
      ) {
        lastAutoLoadSignature.delete(bucketKey);
      }
    });

    intersectingBuckets.forEach(bucketKey => {
      tryAutoLoadBucket(bucketKey);
    });
  },
  { deep: true, flush: 'post' }
);

onMounted(() => {
  if (typeof IntersectionObserver === 'undefined') return;

  sentinelObserver = new IntersectionObserver(
    entries => {
      entries.forEach(entry => {
        const bucketKey = entry.target?.dataset?.bucketKey;
        if (!bucketKey) return;

        if (entry.isIntersecting) {
          intersectingBuckets.add(bucketKey);
          tryAutoLoadBucket(bucketKey);
        } else {
          intersectingBuckets.delete(bucketKey);
        }
      });
    },
    {
      root: boardScrollContainer.value,
      rootMargin: '0px 0px 240px 0px',
      threshold: 0,
    }
  );

  sentinelElements.forEach(el => sentinelObserver.observe(el));
});

onBeforeUnmount(() => {
  sentinelObserver?.disconnect();
  sentinelObserver = null;
  sentinelElements.clear();
  intersectingBuckets.clear();
  lastAutoLoadSignature.clear();
});
</script>

<template>
  <div
    ref="boardScrollContainer"
    class="flex h-full min-h-0 flex-col overflow-auto px-1 pb-2"
  >
    <div
      class="mx-auto flex w-max min-h-full shrink-0 items-stretch gap-3 py-1"
    >
      <section
        v-for="column in boardColumns"
        :key="column.key"
        :aria-label="column.label"
        class="crm-task-board-column rounded-xl bg-n-slate-3/40 flex min-h-full w-[18rem] shrink-0 self-stretch flex-col overflow-visible"
      >
        <header
          class="sticky top-0 z-10 shrink-0 bg-n-background/95 px-3 pt-3 pb-1.5 backdrop-blur supports-[backdrop-filter]:bg-n-background/80"
        >
          <div class="flex items-center justify-between gap-3">
            <h3 class="mb-0 truncate text-sm font-semibold text-n-slate-12">
              <span
                class="crm-task-board-bucket-dot mr-1.5 inline-block size-2 rounded-full"
                :class="column.colorClass"
              />
              {{ column.label }}
            </h3>
            <span
              class="rounded-full bg-n-alpha-black2 px-2 py-0.5 text-xs font-medium tabular-nums text-n-slate-11"
            >
              {{ column.totalCount }}
            </span>
          </div>
        </header>

        <Draggable
          :list="groupedTasks[column.key]"
          :disabled="!canManage"
          :animation="prefersReducedMotion ? 0 : 180"
          class="flex min-w-0 min-h-[5rem] shrink-0 flex-col gap-3 px-3 pb-3 pt-1.5"
          ghost-class="crm-task-board-card-ghost"
          group="crm-task-time-buckets"
          item-key="id"
          @change="handleColumnChange($event, column.key)"
        >
          <template #item="{ element: task }">
            <article
              class="min-w-0 max-w-full shrink-0 overflow-hidden cursor-grab rounded-xl bg-n-solid-2 px-2.5 py-2 outline outline-1 -outline-offset-1 outline-n-weak transition-colors hover:outline-n-strong active:cursor-grabbing motion-reduce:transition-none"
              @click="emit('selectTask', task)"
            >
              <div class="flex min-w-0 overflow-hidden items-start gap-2">
                <div class="min-w-0 flex-1">
                  <h4
                    class="mb-0 flex min-w-0 overflow-hidden text-xs font-semibold text-n-slate-12"
                  >
                    <Button
                      type="button"
                      variant="link"
                      color="slate"
                      size="xs"
                      data-test="open-task"
                      @click.stop="emit('selectTask', task)"
                    >
                      <span
                        class="min-w-0 line-clamp-2 whitespace-normal [overflow-wrap:anywhere]"
                      >
                        {{ task.title }}
                      </span>
                    </Button>
                  </h4>
                  <p
                    v-if="dealNames[task.dealId]"
                    class="mb-0 mt-1 truncate text-xs text-n-slate-11"
                  >
                    {{ dealNames[task.dealId] }}
                  </p>
                </div>
              </div>
              <div
                class="mt-2 flex min-w-0 overflow-hidden items-center gap-2 text-xs text-n-slate-11"
              >
                <div
                  v-if="taskDueDate(task)"
                  class="min-w-0 truncate tabular-nums"
                  :class="column.key === 'overdue' ? 'text-n-ruby-11' : ''"
                >
                  {{ formatDateLabel(task) }}
                </div>
                <div
                  v-if="task.activityType"
                  class="inline-flex min-w-0 items-center gap-1 overflow-hidden"
                >
                  <div
                    class="shrink-0"
                    :class="activityTypeMeta(task).icon"
                    :style="{ color: activityTypeMeta(task).color }"
                  />
                  <span class="truncate">{{
                    activityTypeMeta(task).label
                  }}</span>
                </div>
                <span
                  v-if="assigneeNameById[task.assigneeId]"
                  v-tooltip.top="{
                    content: assigneeNameById[task.assigneeId],
                    triggers: ['hover', 'focus', 'click'],
                  }"
                  tabindex="0"
                  :aria-label="assigneeNameById[task.assigneeId]"
                  class="ml-auto shrink-0"
                  @click.stop
                >
                  <Avatar
                    :name="assigneeNameById[task.assigneeId]"
                    :size="20"
                  />
                </span>
              </div>
            </article>
          </template>
        </Draggable>
        <p
          v-if="column.totalCount === 0"
          class="mx-3 mb-3 shrink-0 rounded-md border border-dashed border-n-weak px-3 py-4 text-center text-xs text-n-slate-10"
          data-test="empty-task-bucket"
        >
          {{
            $t(
              filtered
                ? 'CRM.TASKS.LIST.EMPTY_FILTERED'
                : 'CRM.TASKS.BOARD.EMPTY'
            )
          }}
        </p>
        <div
          v-if="column.hasMore && column.loading"
          class="mx-3 mb-3 flex shrink-0 items-center justify-center gap-1.5 py-2 text-xs text-n-slate-10"
          role="status"
          aria-live="polite"
          aria-busy="true"
          data-test="task-bucket-loading"
        >
          <span
            class="i-lucide-loader-circle size-3.5 animate-spin motion-reduce:animate-none"
            aria-hidden="true"
          />
          <span>{{ $t('CRM.TASKS.LOADING_MORE') }}</span>
        </div>
        <button
          v-else-if="column.hasMore && column.loadFailed"
          type="button"
          class="mx-3 mb-3 shrink-0 rounded-md border border-n-weak bg-n-surface-1 px-3 py-2 text-xs font-medium text-n-slate-11 hover:bg-n-alpha-black2"
          data-test="task-bucket-retry"
          @click="handleRetryLoadMore(column.key)"
        >
          {{ $t('CRM.TASKS.RETRY_LOAD') }}
        </button>
        <div
          v-if="column.hasMore && !column.loadFailed"
          :ref="el => setSentinelRef(column.key, el)"
          :data-bucket-key="column.key"
          data-test="task-bucket-sentinel"
          class="h-px w-full shrink-0"
          aria-hidden="true"
        />
      </section>
    </div>
  </div>
</template>

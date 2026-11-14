<script setup>
import { computed, ref } from 'vue';
import { useI18n } from 'vue-i18n';
import { resolveWorkspaceTimezone } from 'dashboard/routes/dashboard/crm/helpers/workspaceTimezone';
import { useStore } from 'dashboard/composables/store';

import Button from 'dashboard/components-next/button/Button.vue';
import Icon from 'dashboard/components-next/icon/Icon.vue';
import SchedulingErrorState from 'dashboard/components-next/Scheduling/SchedulingErrorState.vue';
import TextArea from 'dashboard/components-next/textarea/TextArea.vue';
import CrmConversationLink from './CrmConversationLink.vue';

const props = defineProps({
  accountId: { type: [Number, String], default: null },
  canManageComments: {
    type: Boolean,
    default: false,
  },
  collapsible: {
    type: Boolean,
    default: true,
  },
  emptyMessage: {
    type: String,
    default: '',
  },
  error: {
    type: [Object, String],
    default: null,
  },
  isLoading: {
    type: Boolean,
    default: false,
  },
  isSavingComment: {
    type: Boolean,
    default: false,
  },
  items: {
    type: Array,
    default: () => [],
  },
  timeZone: { type: String, default: '' },
  showHeader: {
    type: Boolean,
    default: true,
  },
});

const emit = defineEmits(['createComment', 'deleteComment', 'retry']);

const { t, locale } = useI18n();
const store = useStore();

const localeCode = computed(() => {
  const candidates = [
    locale?.value,
    typeof window === 'undefined' ? '' : window.chatwootConfig?.selectedLocale,
    typeof document === 'undefined' ? '' : document.documentElement?.lang,
    'ru',
  ];
  return (
    candidates
      .filter(candidate => typeof candidate === 'string' && candidate.trim())
      .map(candidate => {
        const normalized = candidate.trim().replace(/_/g, '-');
        return (
          { ru: 'ru-RU', kk: 'kk-KZ', en: 'en-US' }[normalized] || normalized
        );
      })
      .find(candidate => {
        try {
          return Intl.DateTimeFormat.supportedLocalesOf(candidate).length;
        } catch {
          return false;
        }
      }) || 'ru-RU'
  );
});

const workspaceTimezone = computed(() => {
  try {
    let timeZone = props.timeZone;
    if (!timeZone) {
      const account = store?.getters?.['accounts/getAccount']?.(
        Number(props.accountId || store?.getters?.getCurrentAccountId)
      );
      timeZone = account?.settings?.reporting_timezone;
    }
    return resolveWorkspaceTimezone(timeZone);
  } catch {
    return resolveWorkspaceTimezone();
  }
});

const timestampFormatter = computed(
  () =>
    new Intl.DateTimeFormat(localeCode.value, {
      day: 'numeric',
      month: 'short',
      year: 'numeric',
      hour: '2-digit',
      minute: '2-digit',
      timeZone: workspaceTimezone.value,
    })
);

const commentBody = ref('');
const isExpanded = ref(false);

const eventIconByType = {
  deal_archived: 'i-lucide-archive',
  deal_created: 'i-lucide-plus',
  deal_stage_changed: 'i-lucide-arrow-right-left',
  deal_unarchived: 'i-lucide-archive-restore',
  deal_updated: 'i-lucide-pencil-line',
  deal_waiting_cleared: 'i-lucide-play',
  deal_waiting_set: 'i-lucide-pause',
  task_archived: 'i-lucide-archive',
  task_assigned: 'i-lucide-user-check',
  task_cancelled: 'i-lucide-ban',
  task_completed: 'i-lucide-circle-check-big',
  task_created: 'i-lucide-plus',
  task_reopened: 'i-lucide-rotate-ccw',
  task_rescheduled: 'i-lucide-calendar-clock',
  task_status_changed: 'i-lucide-arrow-right-left',
  task_unarchived: 'i-lucide-archive-restore',
  task_updated: 'i-lucide-pencil-line',
  task_waiting_changed: 'i-lucide-clock-3',
};

const sortedItems = computed(() => {
  return [...props.items].sort((left, right) => {
    return new Date(right.occurredAt || 0) - new Date(left.occurredAt || 0);
  });
});

const eventLabelByType = computed(() => ({
  deal_archived: t('CRM.TIMELINE.EVENT_LABELS.DEAL_ARCHIVED'),
  deal_created: t('CRM.TIMELINE.EVENT_LABELS.DEAL_CREATED'),
  deal_stage_changed: t('CRM.TIMELINE.EVENT_LABELS.DEAL_STAGE_CHANGED'),
  deal_unarchived: t('CRM.TIMELINE.EVENT_LABELS.DEAL_UNARCHIVED'),
  deal_updated: t('CRM.TIMELINE.EVENT_LABELS.DEAL_UPDATED'),
  deal_waiting_cleared: t('CRM.TIMELINE.EVENT_LABELS.DEAL_WAITING_CLEARED'),
  deal_waiting_set: t('CRM.TIMELINE.EVENT_LABELS.DEAL_WAITING_SET'),
  task_archived: t('CRM.TIMELINE.EVENT_LABELS.TASK_ARCHIVED'),
  task_assigned: t('CRM.TIMELINE.EVENT_LABELS.TASK_ASSIGNED'),
  task_cancelled: t('CRM.TIMELINE.EVENT_LABELS.TASK_CANCELLED'),
  task_completed: t('CRM.TIMELINE.EVENT_LABELS.TASK_COMPLETED'),
  task_created: t('CRM.TIMELINE.EVENT_LABELS.TASK_CREATED'),
  task_reopened: t('CRM.TIMELINE.EVENT_LABELS.TASK_REOPENED'),
  task_rescheduled: t('CRM.TIMELINE.EVENT_LABELS.TASK_RESCHEDULED'),
  task_status_changed: t('CRM.TIMELINE.EVENT_LABELS.TASK_STATUS_CHANGED'),
  task_unarchived: t('CRM.TIMELINE.EVENT_LABELS.TASK_UNARCHIVED'),
  task_updated: t('CRM.TIMELINE.EVENT_LABELS.TASK_UPDATED'),
  task_waiting_changed: t('CRM.TIMELINE.EVENT_LABELS.TASK_WAITING_CHANGED'),
}));

const outcomeLabelByValue = computed(() => ({
  answered: t('CRM.TASKS.OUTCOME.answered'),
  busy: t('CRM.TASKS.OUTCOME.busy'),
  cancelled: t('CRM.TASKS.OUTCOME.cancelled'),
  completed: t('CRM.TASKS.OUTCOME.completed'),
  failed: t('CRM.TASKS.OUTCOME.failed'),
  held: t('CRM.TASKS.OUTCOME.held'),
  no_answer: t('CRM.TASKS.OUTCOME.no_answer'),
  no_show: t('CRM.TASKS.OUTCOME.no_show'),
  not_done: t('CRM.TASKS.OUTCOME.not_done'),
  other: t('CRM.TASKS.OUTCOME.other'),
  rescheduled: t('CRM.TASKS.OUTCOME.rescheduled'),
  sent: t('CRM.TASKS.OUTCOME.sent'),
}));

const timelineSummary = computed(() => {
  if (props.isLoading) return t('CRM.TIMELINE.LOADING');
  if (props.error) return t('CRM.TIMELINE.LOAD_ERROR');
  if (!sortedItems.value.length) {
    return props.emptyMessage || t('CRM.TIMELINE.EMPTY');
  }

  return t('CRM.TIMELINE.ACTIVITY_COUNT', {
    count: sortedItems.value.length,
  });
});

const isContentVisible = computed(() => !props.collapsible || isExpanded.value);
const errorDescription = computed(() =>
  typeof props.error === 'string'
    ? props.error
    : props.error?.message || t('CRM.TIMELINE.LOAD_ERROR_DESCRIPTION')
);

const toggleExpanded = () => {
  if (!props.collapsible) return;

  isExpanded.value = !isExpanded.value;
};

const formatTimestamp = value => {
  if (!value) return '';
  const date = new Date(value);
  if (Number.isNaN(date.getTime())) return '';
  return timestampFormatter.value.format(date);
};

const eventTypeOf = item =>
  item.payload?.eventType || item.payload?.event_type || '';

const eventLabel = eventType => {
  const label = eventLabelByType.value[eventType];
  if (label) return label;

  return String(eventType || '')
    .replace(/_/g, ' ')
    .replace(/\b\w/g, letter => letter.toUpperCase());
};

const eventDescription = item => {
  const meta = item.payload?.meta || {};
  const afterData = item.payload?.afterData || item.payload?.after_data || {};
  const eventType = eventTypeOf(item);

  if (eventType === 'deal_stage_changed') {
    const transitionReason = meta.transitionReason || meta.transition_reason;
    const closingReasons = meta.closingReasons || meta.closing_reasons;

    if (transitionReason) {
      return t('CRM.TIMELINE.TRANSITION_REASON', {
        reason: transitionReason,
      });
    }

    if (Array.isArray(closingReasons) && closingReasons.length) {
      return t('CRM.TIMELINE.CLOSING_REASONS', {
        reasons: closingReasons.join(', '),
      });
    }
  }

  if (eventType === 'task_completed') {
    const outcome = String(afterData.outcome || '').trim();
    const outcomeLabel = outcome
      ? outcomeLabelByValue.value[outcome] || outcome
      : '';
    const outcomeNote = String(
      afterData.outcomeNote ?? afterData.outcome_note ?? ''
    ).trim();

    if (outcomeLabel && outcomeNote) {
      return t('CRM.TIMELINE.TASK_RESULT_DETAIL', {
        outcome: outcomeLabel,
        note: outcomeNote,
      });
    }

    if (outcomeNote) {
      return outcomeNote;
    }

    if (outcomeLabel) {
      return t('CRM.TIMELINE.TASK_OUTCOME', { outcome: outcomeLabel });
    }
  }

  if (eventType === 'task_cancelled') {
    const cancellationReason = String(
      afterData.cancellationReason ?? afterData.cancellation_reason ?? ''
    ).trim();

    if (cancellationReason) {
      return t('CRM.TIMELINE.CANCELLATION_REASON', {
        reason: cancellationReason,
      });
    }
  }

  const changesCount = Object.keys(meta.changes || {}).length;
  if (changesCount) {
    return t('CRM.TIMELINE.FIELD_CHANGES', { count: changesCount });
  }

  return t('CRM.TIMELINE.EVENT_RECORDED');
};

const itemIcon = item => {
  if (item.itemType === 'comment') return 'i-lucide-message-square-text';
  if (item.itemType === 'conversation') return 'i-lucide-messages-square';

  return eventIconByType[eventTypeOf(item)] || 'i-lucide-activity';
};

const itemMarkerClass = item => {
  if (item.itemType === 'comment') {
    return 'bg-n-blue-3 text-n-blue-11 ring-n-blue-4/60';
  }

  if (item.itemType === 'conversation') {
    return 'bg-n-teal-3 text-n-teal-11 ring-n-teal-4/60';
  }

  const eventType = eventTypeOf(item);
  if (eventType === 'task_completed') {
    return 'bg-n-teal-3 text-n-teal-11 ring-n-teal-4/60';
  }

  if (eventType === 'task_cancelled') {
    return 'bg-n-ruby-3 text-n-ruby-11 ring-n-ruby-4/60';
  }

  if (['deal_stage_changed', 'task_status_changed'].includes(eventType)) {
    return 'bg-n-amber-3 text-n-amber-11 ring-n-amber-4/60';
  }

  return 'bg-n-slate-3 text-n-slate-11 ring-n-slate-4/60';
};

const itemTitle = item => {
  if (item.itemType === 'comment') {
    return item.payload.user?.name || t('CRM.TIMELINE.COMMENT');
  }

  return eventLabel(eventTypeOf(item));
};

const itemSubtitle = item => {
  const timestamp = formatTimestamp(item.occurredAt);
  if (item.itemType !== 'event') return timestamp;

  const actorName = String(
    item.payload?.actor?.name || item.payload?.actor?.email || ''
  ).trim();
  const actorLabel =
    actorName ||
    (['task_completed', 'task_cancelled'].includes(eventTypeOf(item))
      ? t('CRM.TASKS.LIFECYCLE.UNKNOWN_ACTOR')
      : '');
  return [actorLabel, timestamp].filter(Boolean).join(' · ');
};

const itemBody = item => {
  if (item.itemType === 'comment') return item.payload.body;

  if (item.itemType === 'conversation') {
    return item.payload.contact?.name || t('CRM.TIMELINE.UNKNOWN_CONTACT');
  }

  return eventDescription(item);
};

const itemMeta = item => {
  if (item.itemType === 'conversation') return item.payload.status;
  return '';
};

const submitComment = () => {
  const body = commentBody.value.trim();
  if (!body) return;

  emit('createComment', body);
  commentBody.value = '';
};
</script>

<template>
  <section
    class="overflow-hidden rounded-xl bg-n-solid-2 outline outline-1 -outline-offset-1 outline-n-container"
  >
    <button
      v-if="showHeader"
      type="button"
      class="group flex w-full items-center justify-between gap-3 rounded-none px-4 py-3 text-left transition-colors hover:bg-n-alpha-black2"
      :aria-expanded="isContentVisible"
      @click="toggleExpanded"
    >
      <span class="flex min-w-0 items-center gap-3">
        <span
          class="flex size-8 shrink-0 items-center justify-center rounded-xl bg-n-slate-3 text-n-slate-11"
        >
          <Icon icon="i-lucide-history" class="size-4" />
        </span>
        <span class="grid min-w-0 gap-0.5">
          <span class="truncate text-sm font-medium text-n-slate-12">
            {{ t('CRM.TIMELINE.TITLE') }}
          </span>
          <span class="truncate text-xs text-n-slate-10">
            {{ timelineSummary }}
          </span>
        </span>
      </span>

      <span class="flex shrink-0 items-center gap-2">
        <span
          v-if="sortedItems.length"
          class="rounded-full bg-n-alpha-black2 px-2 py-0.5 text-[11px] font-medium leading-4 text-n-slate-11 ring-1 ring-n-weak"
        >
          {{ sortedItems.length }}
        </span>
        <Icon
          :icon="
            isContentVisible ? 'i-lucide-chevron-up' : 'i-lucide-chevron-down'
          "
          class="size-4 text-n-slate-10 transition-transform group-hover:text-n-slate-12"
        />
      </span>
    </button>

    <div
      v-show="isContentVisible"
      class="bg-n-solid-2"
      :class="{ 'border-t border-n-weak': showHeader }"
    >
      <div v-if="canManageComments" class="grid gap-2 px-4 py-3">
        <TextArea
          :label="t('CRM.TIMELINE.ADD_COMMENT')"
          :model-value="commentBody"
          :placeholder="t('CRM.TIMELINE.COMMENT_PLACEHOLDER')"
          auto-height
          custom-text-area-wrapper-class="!rounded-md !border-n-weak !bg-n-alpha-black2 !px-3 !py-2 hover:!border-n-slate-6"
          min-height="3rem"
          max-height="none"
          @update:model-value="commentBody = $event"
        />
        <div class="flex justify-end">
          <Button
            size="sm"
            :disabled="!commentBody.trim()"
            :is-loading="isSavingComment"
            :label="t('CRM.TIMELINE.POST_COMMENT')"
            @click="submitComment"
          />
        </div>
      </div>

      <SchedulingErrorState
        v-if="error"
        class="!rounded-none !outline-0"
        :title="t('CRM.TIMELINE.LOAD_ERROR')"
        :description="errorDescription"
        @retry="emit('retry')"
      />

      <div
        v-else-if="isLoading"
        class="px-4 py-6 text-center text-sm text-n-slate-11"
      >
        {{ t('CRM.TIMELINE.LOADING') }}
      </div>

      <div
        v-else-if="sortedItems.length === 0"
        class="px-4 py-6 text-center text-sm text-n-slate-11"
      >
        {{ emptyMessage }}
      </div>

      <ol v-else class="grid gap-0 px-4 py-3">
        <li
          v-for="(item, index) in sortedItems"
          :key="`${item.itemType}-${item.payload.id}-${item.occurredAt}`"
          class="grid grid-cols-[1.5rem_minmax(0,1fr)] gap-3"
        >
          <div class="relative flex justify-center">
            <span
              v-if="index < sortedItems.length - 1"
              class="absolute bottom-[-0.75rem] top-7 w-px bg-n-weak"
            />
            <span
              class="relative z-10 flex size-7 items-center justify-center rounded-full ring-1"
              :class="itemMarkerClass(item)"
            >
              <Icon :icon="itemIcon(item)" class="size-3.5" />
            </span>
          </div>

          <article
            class="min-w-0"
            :class="{ 'pb-6': index < sortedItems.length - 1 }"
          >
            <div class="flex min-w-0 items-start justify-between gap-3">
              <div class="grid min-w-0 gap-0">
                <h4
                  class="mb-0 truncate text-sm font-medium leading-5 text-n-slate-12"
                >
                  <CrmConversationLink
                    v-if="item.itemType === 'conversation'"
                    :account-id="accountId"
                    :display-id="item.payload.displayId"
                  />
                  <template v-else>{{ itemTitle(item) }}</template>
                </h4>
                <p
                  v-if="itemSubtitle(item)"
                  class="mb-0 text-xs leading-4 text-n-slate-10"
                >
                  {{ itemSubtitle(item) }}
                </p>
              </div>

              <Button
                v-if="item.itemType === 'comment' && canManageComments"
                size="sm"
                color="slate"
                variant="ghost"
                icon="i-lucide-trash"
                @click="emit('deleteComment', item.payload)"
              />
            </div>

            <p
              v-if="itemBody(item)"
              class="mb-0 mt-1 whitespace-pre-wrap text-sm leading-4 text-n-slate-11"
            >
              {{ itemBody(item) }}
            </p>

            <p
              v-if="itemMeta(item)"
              class="mb-0 mt-0.5 text-xs capitalize leading-4 text-n-slate-10"
            >
              {{ itemMeta(item) }}
            </p>
          </article>
        </li>
      </ol>
    </div>
  </section>
</template>

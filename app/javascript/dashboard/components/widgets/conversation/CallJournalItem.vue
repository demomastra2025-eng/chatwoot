<script setup>
import { computed } from 'vue';
import { useI18n } from 'vue-i18n';
import Avatar from 'dashboard/components-next/avatar/Avatar.vue';

const props = defineProps({
  call: {
    type: Object,
    required: true,
  },
  isActive: {
    type: Boolean,
    default: false,
  },
});

const emit = defineEmits(['select']);

const { t, locale } = useI18n();

const isMissed = computed(() => Boolean(props.call.missed));
const isInbound = computed(() => props.call.direction === 'inbound');

const displayName = computed(
  () =>
    props.call.contact?.name ||
    props.call.contact?.phone_number ||
    props.call.from_number ||
    props.call.to_number ||
    t('CHAT_LIST.CALL_JOURNAL.UNKNOWN_CALLER')
);

const secondaryPhone = computed(() => {
  const phone =
    props.call.contact?.phone_number ||
    (isInbound.value ? props.call.from_number : props.call.to_number) ||
    '';
  if (!phone || phone === displayName.value) return '';
  return phone;
});

const directionIcon = computed(() => {
  if (isMissed.value) return 'i-lucide-phone-missed';
  if (isInbound.value) return 'i-lucide-phone-incoming';
  return 'i-lucide-phone-outgoing';
});

const directionBadgeClass = computed(() => {
  if (isMissed.value) return 'bg-n-ruby-9 text-white';
  if (isInbound.value) return 'bg-n-teal-9 text-white';
  return 'bg-n-slate-10 text-white';
});

const statusLabel = computed(() => {
  const status = String(props.call.status || '').toLowerCase();
  if (isMissed.value) {
    if (status === 'no_answer') return t('CHAT_LIST.CALL_JOURNAL.NO_ANSWER');
    return t('CHAT_LIST.CALL_JOURNAL.MISSED');
  }
  if (status === 'in_progress') return t('CHAT_LIST.CALL_JOURNAL.IN_PROGRESS');
  if (status === 'ringing') return t('CHAT_LIST.CALL_JOURNAL.RINGING');
  if (status === 'cancelled') return t('CHAT_LIST.CALL_JOURNAL.CANCELLED');
  if (status === 'failed') return t('CHAT_LIST.CALL_JOURNAL.FAILED');
  if (status === 'busy') return t('CHAT_LIST.CALL_JOURNAL.BUSY');
  if (status === 'rejected') return t('CHAT_LIST.CALL_JOURNAL.REJECTED');
  return isInbound.value
    ? t('CHAT_LIST.CALL_JOURNAL.INBOUND')
    : t('CHAT_LIST.CALL_JOURNAL.OUTBOUND');
});

const formattedDuration = computed(() => {
  const totalSeconds = Number(props.call.duration_seconds || 0);
  if (!Number.isFinite(totalSeconds) || totalSeconds <= 0) return '';
  const hours = Math.floor(totalSeconds / 3600);
  const minutes = Math.floor((totalSeconds % 3600) / 60);
  const seconds = totalSeconds % 60;
  const paddedSeconds = String(seconds).padStart(2, '0');
  if (hours > 0) {
    return `${hours}:${String(minutes).padStart(2, '0')}:${paddedSeconds}`;
  }
  return `${minutes}:${paddedSeconds}`;
});

const formattedTimestamp = computed(() => {
  const unixSeconds = Number(
    props.call.called_at || props.call.created_at || 0
  );
  if (!unixSeconds) return '';
  const date = new Date(unixSeconds * 1000);
  const now = new Date();
  const resolvedLocale = (locale?.value || 'ru').replace('_', '-');

  const isSameDay =
    date.getFullYear() === now.getFullYear() &&
    date.getMonth() === now.getMonth() &&
    date.getDate() === now.getDate();

  if (isSameDay) {
    return new Intl.DateTimeFormat(resolvedLocale, {
      hour: '2-digit',
      minute: '2-digit',
    }).format(date);
  }

  const isSameYear = date.getFullYear() === now.getFullYear();
  return new Intl.DateTimeFormat(resolvedLocale, {
    day: 'numeric',
    month: 'short',
    ...(isSameYear ? {} : { year: '2-digit' }),
    hour: '2-digit',
    minute: '2-digit',
  }).format(date);
});
</script>

<template>
  <button
    type="button"
    data-testid="call-journal-item"
    :data-call-message-id="call.message_id"
    :data-call-missed="isMissed ? 'true' : 'false'"
    class="group flex w-full items-center gap-3 border-b border-n-weak/60 px-3 py-2.5 text-left transition-colors duration-150 focus-visible:outline focus-visible:outline-2 focus-visible:-outline-offset-2 focus-visible:outline-n-brand"
    :class="
      isActive
        ? 'bg-n-alpha-2 ltr:border-l-2 ltr:border-l-n-brand rtl:border-r-2 rtl:border-r-n-brand'
        : 'bg-transparent hover:bg-n-alpha-1'
    "
    @click="emit('select', call)"
  >
    <div class="relative shrink-0">
      <Avatar
        :name="displayName"
        :src="call.contact?.thumbnail || ''"
        :size="36"
        rounded-full
      />
      <span
        class="absolute -right-0.5 -bottom-0.5 inline-flex size-4 items-center justify-center rounded-full ring-2 ring-n-surface-1"
        :class="directionBadgeClass"
        aria-hidden="true"
      >
        <span class="size-2.5" :class="directionIcon" />
      </span>
    </div>

    <div class="flex min-w-0 flex-1 flex-col gap-0.5">
      <div class="flex items-center justify-between gap-2">
        <span
          class="min-w-0 truncate text-[13px] font-medium leading-5"
          :class="isMissed ? 'text-n-ruby-11' : 'text-n-slate-12'"
        >
          {{ displayName }}
        </span>
        <span
          data-testid="call-journal-item-time"
          class="shrink-0 text-[11px] leading-4 tabular-nums text-n-slate-10"
        >
          {{ formattedTimestamp }}
        </span>
      </div>

      <div class="flex items-center justify-between gap-2 text-xs leading-4">
        <div class="flex min-w-0 items-center gap-1.5">
          <span
            data-testid="call-journal-item-status"
            class="shrink-0 font-medium"
            :class="isMissed ? 'text-n-ruby-11' : 'text-n-slate-11'"
          >
            {{ statusLabel }}
          </span>
          <span
            v-if="formattedDuration"
            data-testid="call-journal-item-duration"
            class="shrink-0 tabular-nums text-n-slate-10"
          >
            · {{ formattedDuration }}
          </span>
          <span v-if="secondaryPhone" class="min-w-0 truncate text-n-slate-10">
            · {{ secondaryPhone }}
          </span>
        </div>

        <span
          v-if="call.has_recording"
          class="i-lucide-mic size-3 shrink-0 text-n-slate-10"
          aria-hidden="true"
        />
      </div>
    </div>
  </button>
</template>

<script setup>
import { computed } from 'vue';
import { useI18n } from 'vue-i18n';
import { getInboxIconByType } from 'dashboard/helper/inbox';

import DsStatusDot from 'dashboard/components-next/ds/DsStatusDot.vue';
import DsTable from 'dashboard/components-next/ds/DsTable.vue';
import Button from 'dashboard/components-next/button/Button.vue';
import Icon from 'dashboard/components-next/icon/Icon.vue';

const props = defineProps({
  campaigns: {
    type: Array,
    required: true,
  },
  isLiveChatType: {
    type: Boolean,
    default: false,
  },
  retryingCampaignId: {
    type: [String, Number],
    default: null,
  },
  cancelingCampaignId: {
    type: [String, Number],
    default: null,
  },
  restartingCampaignId: {
    type: [String, Number],
    default: null,
  },
  resumingCampaignId: {
    type: [String, Number],
    default: null,
  },
});

const emit = defineEmits([
  'edit',
  'delete',
  'analytics',
  'retry',
  'cancel',
  'restart',
  'resume',
]);

const { locale, t } = useI18n();

const STATUS_COMPLETED = 'completed';
const STATUS_RUNNING = 'running';
const STATUS_FAILED = 'failed';
const STATUS_CANCELLED = 'cancelled';

const columns = computed(() => [
  {
    key: 'campaign',
    label: t('CAMPAIGN.LIST.COLUMNS.CAMPAIGN'),
    cellClass: 'py-2.5 h-auto max-w-[26rem] whitespace-normal',
  },
  {
    key: 'channel',
    label: t('CAMPAIGN.LIST.COLUMNS.CHANNEL'),
    cellClass: 'py-2.5 h-auto max-w-[14rem]',
  },
  {
    key: 'scheduledAt',
    label: t('CAMPAIGN.LIST.COLUMNS.SCHEDULED_AT'),
    cellClass: 'py-2.5 h-auto whitespace-nowrap',
  },
  {
    key: 'status',
    label: t('CAMPAIGN.LIST.COLUMNS.STATUS'),
    cellClass: 'py-2.5 h-auto whitespace-nowrap',
  },
  {
    key: 'delivery',
    label: t('CAMPAIGN.LIST.COLUMNS.DELIVERY'),
    numeric: true,
    align: 'end',
    cellClass: 'py-2.5 h-auto whitespace-nowrap',
  },
]);

const isLiveChat = campaign =>
  props.isLiveChatType || campaign.campaign_type === 'ongoing';

const plainPreviewText = campaign => {
  const raw =
    campaign.message ||
    (campaign.text_mode === 'agent' || campaign.instructions
      ? t('OUTBOUND_WORKSPACE.TOUCHES.AGENT_PREVIEW')
      : '');

  if (!raw) return '';

  return String(raw)
    .replace(/<[^>]*>/g, ' ')
    .replace(/\{\{[^}]*\}\}/g, ' ')
    .replace(/(^|\n)\s*[#>]+\s*/g, ' ')
    .replace(/(^|[\s(])[*_~`]+(?=[\p{L}\p{N}])/gu, '$1')
    .replace(/(?<=[\p{L}\p{N}.,!?;:])[*_~`]+(?=[\s.,!?;:)]|$)/gu, '')
    .replace(/\s+/g, ' ')
    .replace(/\s+([,.;:!?])/g, '$1')
    .replace(/,\s*([.!?])/g, '$1')
    .trim();
};

const EMPTY_PLACEHOLDER = '—';

const inboxNameFor = campaign => campaign.inbox?.name || EMPTY_PLACEHOLDER;

const inboxIconFor = campaign => {
  const { medium, channel_type: type } = campaign.inbox || {};
  return type ? getInboxIconByType(type, medium) : 'i-lucide-inbox';
};

const senderNameFor = campaign =>
  campaign.ai_sender?.name || campaign.sender?.name || '';

const senderIconFor = campaign =>
  campaign.ai_sender?.id ? 'i-lucide-bot' : 'i-lucide-user';

const formatLaunchDate = campaign => {
  if (isLiveChat(campaign)) return '—';

  const isScheduledState = ![
    STATUS_RUNNING,
    STATUS_COMPLETED,
    STATUS_FAILED,
    STATUS_CANCELLED,
  ].includes(campaign.campaign_status);

  const ts = isScheduledState
    ? campaign.scheduled_at ||
      campaign.latest_run?.started_at ||
      campaign.created_at
    : campaign.latest_run?.started_at ||
      campaign.scheduled_at ||
      campaign.latest_run?.completed_at ||
      campaign.created_at;

  if (!ts) return '—';

  const date = new Date(ts * 1000);
  if (Number.isNaN(date.getTime())) return '—';

  const includeYear = date.getFullYear() !== new Date().getFullYear();

  return new Intl.DateTimeFormat(locale.value || 'ru', {
    ...(includeYear ? { year: 'numeric' } : {}),
    day: '2-digit',
    month: 'short',
    hour: '2-digit',
    minute: '2-digit',
    hour12: false,
  }).format(date);
};

const statusLabelFor = campaign => {
  if (isLiveChat(campaign)) {
    return campaign.enabled
      ? t('CAMPAIGN.LIVE_CHAT.CARD.STATUS.ENABLED')
      : t('CAMPAIGN.LIVE_CHAT.CARD.STATUS.DISABLED');
  }

  switch (campaign.campaign_status) {
    case STATUS_RUNNING:
      return t('CAMPAIGN.SMS.CARD.STATUS.RUNNING');
    case STATUS_FAILED:
      return t('CAMPAIGN.SMS.CARD.STATUS.FAILED');
    case STATUS_CANCELLED:
      return t('CAMPAIGN.SMS.CARD.STATUS.CANCELLED');
    case STATUS_COMPLETED:
      return t('CAMPAIGN.SMS.CARD.STATUS.COMPLETED');
    default:
      return t('CAMPAIGN.SMS.CARD.STATUS.SCHEDULED');
  }
};

const statusToneFor = campaign => {
  if (isLiveChat(campaign)) {
    return campaign.enabled ? 'good' : 'neutral';
  }

  switch (campaign.campaign_status) {
    case STATUS_RUNNING:
    case STATUS_COMPLETED:
      return 'good';
    case STATUS_FAILED:
      return 'bad';
    case STATUS_CANCELLED:
      return 'neutral';
    default:
      return 'warn';
  }
};

const deliveryStatsFor = campaign => {
  if (isLiveChat(campaign) || !campaign.latest_run) return null;

  const successful = Number(campaign.latest_run.successful_count || 0);
  const total = Number(campaign.latest_run.total_count || 0);
  const failed = Number(campaign.latest_run.failed_count || 0);
  const skipped = Number(campaign.latest_run.skipped_count || 0);

  return { successful, total, failed, skipped };
};

const canRetryLatestRun = campaign => {
  if (
    isLiveChat(campaign) ||
    !campaign.latest_run ||
    campaign.latest_run.status === STATUS_RUNNING ||
    campaign.campaign_status === STATUS_CANCELLED
  ) {
    return false;
  }

  if (typeof campaign.latest_run.retryable_contacts_count === 'number') {
    return campaign.latest_run.retryable_contacts_count > 0;
  }

  return (
    (campaign.latest_run.failed_count || 0) +
      (campaign.latest_run.skipped_count || 0) >
    0
  );
};

const canCancelCampaign = campaign =>
  !isLiveChat(campaign) &&
  ['active', STATUS_RUNNING].includes(campaign.campaign_status);

const canRestartCampaign = campaign =>
  !isLiveChat(campaign) &&
  [STATUS_FAILED, STATUS_CANCELLED].includes(campaign.campaign_status);

const canResumeCampaign = campaign =>
  !isLiveChat(campaign) &&
  [STATUS_FAILED, STATUS_CANCELLED].includes(campaign.campaign_status) &&
  (campaign.latest_run?.resumable_contacts_count || 0) > 0;

const isRowMutating = campaign =>
  props.retryingCampaignId === campaign.id ||
  props.cancelingCampaignId === campaign.id ||
  props.restartingCampaignId === campaign.id ||
  props.resumingCampaignId === campaign.id;

const handleRowClick = ({ row }) => {
  if (isLiveChat(row)) {
    emit('edit', row);
    return;
  }

  emit('analytics', row);
};
</script>

<template>
  <DsTable
    variant="workspace"
    :columns="columns"
    :rows="campaigns"
    :show-empty-state="false"
    clickable-rows
    :caption="t('CAMPAIGN.LIST.CAPTION')"
    @row-click="handleRowClick"
  >
    <template #cell-campaign="{ row }">
      <div class="flex min-w-0 flex-col">
        <span
          data-test-id="campaign-row-title"
          class="truncate text-sm font-medium text-n-slate-12"
          :title="row.title"
        >
          {{ row.title }}
        </span>
        <span
          v-if="plainPreviewText(row)"
          data-test-id="campaign-row-preview"
          class="mt-0.5 truncate text-xs text-n-slate-11"
        >
          {{ plainPreviewText(row) }}
        </span>
      </div>
    </template>

    <template #cell-channel="{ row }">
      <div class="flex min-w-0 flex-col">
        <div class="flex min-w-0 items-center gap-1.5">
          <Icon
            :icon="inboxIconFor(row)"
            class="size-3.5 shrink-0 text-n-slate-10"
          />
          <span class="truncate text-sm text-n-slate-12">
            {{ inboxNameFor(row) }}
          </span>
        </div>
        <div
          v-if="senderNameFor(row)"
          class="mt-0.5 flex min-w-0 items-center gap-1 text-xs text-n-slate-11"
        >
          <Icon
            :icon="senderIconFor(row)"
            class="size-3 shrink-0 text-n-slate-10"
          />
          <span class="truncate">{{ senderNameFor(row) }}</span>
        </div>
      </div>
    </template>

    <template #cell-scheduledAt="{ row }">
      <span
        data-test-id="campaign-row-date"
        class="text-sm tabular-nums text-n-slate-11"
      >
        {{ formatLaunchDate(row) }}
      </span>
    </template>

    <template #cell-status="{ row }">
      <DsStatusDot
        data-test-id="campaign-row-status"
        :status="statusToneFor(row)"
        :label="statusLabelFor(row)"
      />
    </template>

    <template #cell-delivery="{ row }">
      <div class="flex items-center justify-end gap-4">
        <div
          v-if="deliveryStatsFor(row)"
          data-test-id="campaign-row-delivery"
          class="flex flex-col items-end tabular-nums leading-tight"
        >
          <span class="text-sm text-n-slate-12">
            <span class="font-medium">{{
              deliveryStatsFor(row).successful
            }}</span>
            <span class="text-n-slate-10">
              {{ ` / ${deliveryStatsFor(row).total}` }}
            </span>
          </span>
          <span
            v-if="
              deliveryStatsFor(row).failed > 0 ||
              deliveryStatsFor(row).skipped > 0
            "
            data-test-id="campaign-row-failed"
            class="mt-0.5 text-xs"
            :class="
              deliveryStatsFor(row).failed > 0
                ? 'text-n-ruby-11/90'
                : 'text-n-slate-11'
            "
          >
            {{
              [
                deliveryStatsFor(row).failed > 0
                  ? t('CAMPAIGN.LIST.ERRORS_SHORT', {
                      count: deliveryStatsFor(row).failed,
                    })
                  : null,
                deliveryStatsFor(row).skipped > 0
                  ? t('CAMPAIGN.LIST.SKIPPED_SHORT', {
                      count: deliveryStatsFor(row).skipped,
                    })
                  : null,
              ]
                .filter(Boolean)
                .join(' · ')
            }}
          </span>
        </div>
        <span v-else class="text-sm text-n-slate-10">{{
          EMPTY_PLACEHOLDER
        }}</span>

        <div
          data-test-id="campaign-row-actions"
          class="flex shrink-0 items-center justify-end gap-0.5"
          @click.stop
        >
          <Button
            v-if="canResumeCampaign(row)"
            variant="ghost"
            size="xs"
            color="slate"
            icon="i-lucide-skip-forward"
            :is-loading="resumingCampaignId === row.id"
            :disabled="isRowMutating(row)"
            :title="t('CAMPAIGN.OUTBOUND.CARD.RESUME_CAMPAIGN')"
            :aria-label="t('CAMPAIGN.OUTBOUND.CARD.RESUME_CAMPAIGN')"
            @click="emit('resume', row)"
          />
          <Button
            v-if="canRestartCampaign(row)"
            variant="ghost"
            size="xs"
            color="slate"
            icon="i-lucide-play"
            :is-loading="restartingCampaignId === row.id"
            :disabled="isRowMutating(row)"
            :title="t('CAMPAIGN.OUTBOUND.CARD.RESTART_CAMPAIGN')"
            :aria-label="t('CAMPAIGN.OUTBOUND.CARD.RESTART_CAMPAIGN')"
            @click="emit('restart', row)"
          />
          <Button
            v-if="canRetryLatestRun(row)"
            variant="ghost"
            size="xs"
            color="slate"
            icon="i-lucide-rotate-ccw"
            :is-loading="retryingCampaignId === row.id"
            :disabled="isRowMutating(row)"
            :title="t('CAMPAIGN.OUTBOUND.CARD.LATEST_RUN.RETRY')"
            :aria-label="t('CAMPAIGN.OUTBOUND.CARD.LATEST_RUN.RETRY')"
            @click="emit('retry', row)"
          />
          <Button
            v-if="canCancelCampaign(row)"
            variant="ghost"
            size="xs"
            color="slate"
            icon="i-lucide-circle-stop"
            :is-loading="cancelingCampaignId === row.id"
            :disabled="isRowMutating(row)"
            :title="t('CAMPAIGN.OUTBOUND.CARD.CANCEL_CAMPAIGN')"
            :aria-label="t('CAMPAIGN.OUTBOUND.CARD.CANCEL_CAMPAIGN')"
            @click="emit('cancel', row)"
          />
          <Button
            v-if="isLiveChat(row)"
            variant="ghost"
            size="xs"
            color="slate"
            icon="i-lucide-sliders-vertical"
            :title="t('CAMPAIGN.LIST.ACTIONS.EDIT')"
            :aria-label="t('CAMPAIGN.LIST.ACTIONS.EDIT')"
            @click="emit('edit', row)"
          />
          <Button
            v-else
            variant="ghost"
            size="xs"
            color="slate"
            icon="i-lucide-chart-column"
            :title="t('CAMPAIGN.LIST.ACTIONS.ANALYTICS')"
            :aria-label="t('CAMPAIGN.LIST.ACTIONS.ANALYTICS')"
            @click="emit('analytics', row)"
          />
          <Button
            variant="ghost"
            size="xs"
            color="slate"
            icon="i-lucide-trash-2"
            :title="t('CAMPAIGN.LIST.ACTIONS.DELETE')"
            :aria-label="t('CAMPAIGN.LIST.ACTIONS.DELETE')"
            @click="emit('delete', row)"
          />
        </div>
      </div>
    </template>
  </DsTable>
</template>

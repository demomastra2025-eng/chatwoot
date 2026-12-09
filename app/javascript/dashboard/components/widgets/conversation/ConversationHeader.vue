<script setup>
import { computed, ref } from 'vue';
import { useRoute, useRouter } from 'vue-router';
import { useStore } from 'vuex';
import { useElementSize } from '@vueuse/core';
import Button from 'dashboard/components-next/button/Button.vue';
import MoreActions from './MoreActions.vue';
import EmailSyncButton from 'dashboard/components/EmailSyncButton.vue';
import ConversationPatientTabs from './ConversationPatientTabs.vue';
import Avatar from 'next/avatar/Avatar.vue';
import SLACardLabel from './components/SLACardLabel.vue';
import { useConversationPatientContext } from 'dashboard/composables/useConversationPatientContext';
import wootConstants from 'dashboard/constants/globals';
import { useConversationSidepanelAvailability } from 'dashboard/composables/useConversationSidepanelAvailability';
import { useInChatSearch } from 'dashboard/composables/useInChatSearch';
import { conversationListPageURL } from 'dashboard/helper/URLHelper';
import { conversationListReturnPath } from 'dashboard/helper/conversationListReturnContext';
import { snoozedReopenTime } from 'dashboard/helper/snoozeHelpers';
import { useInbox } from 'dashboard/composables/useInbox';
import { useAlert } from 'dashboard/composables';
import { useI18n } from 'vue-i18n';
import {
  getPrimaryContactIdentity,
  getUniqueCommunicationChannels,
  isCommunicationThread,
  isDraftDialog,
} from 'dashboard/helper/communicationThreadHelper';
import { PERSON_DIALOG_ROUTE_NAME } from 'dashboard/helper/personDialogHelper';

const props = defineProps({
  chat: {
    type: Object,
    default: () => ({}),
  },
  showBackButton: {
    type: Boolean,
    default: false,
  },
});

const { t } = useI18n();
const store = useStore();
const { openPanel } = useConversationSidepanelAvailability();
const { isInChatSearchOpen, toggleInChatSearch } = useInChatSearch();
const route = useRoute();
const router = useRouter();
const conversationHeader = ref(null);
const { width } = useElementSize(conversationHeader);
const {
  isAWebWidgetInbox,
  isAnEmailChannel,
  inbox: activeConversationInbox,
} = useInbox();

const emailSyncInboxId = computed(() => {
  if (!isAnEmailChannel?.value) return null;
  const currentInbox = activeConversationInbox?.value;
  if (!currentInbox?.id) return null;
  if (!currentInbox.imapSyncEnabled && !currentInbox.imapEnabled) return null;
  return currentInbox.id;
});

const currentChat = computed(() => store.getters.getSelectedChat);
const accountId = computed(() => store.getters.getCurrentAccountId);
const currentUser = computed(() => store.getters.getCurrentUser);

const chatMetadata = computed(() => props.chat.meta || {});
// A person without a dialog has no status and nothing to assign or resolve yet.
const isDraft = computed(() => isDraftDialog(props.chat));

const assignTargetId = computed(
  () => props.chat?.id || currentChat.value?.id || null
);

const assignedAgent = computed(() => {
  if (props.chat?.meta && 'assignee' in props.chat.meta) {
    return props.chat.meta.assignee;
  }
  return currentChat.value?.meta?.assignee ?? null;
});

const isAssignedToCurrentUser = computed(
  () =>
    Boolean(currentUser.value?.id) &&
    Number(assignedAgent.value?.id) === Number(currentUser.value?.id)
);

const COMPACT_ASSIGN_TO_ME_HEADER_WIDTH = 520;

const showAssignToMeButton = computed(
  () =>
    !isDraft.value &&
    Boolean(assignTargetId.value) &&
    Boolean(currentUser.value?.id) &&
    !isAssignedToCurrentUser.value
);

const isCompactAssignToMe = computed(
  () => width.value > 0 && width.value < COMPACT_ASSIGN_TO_ME_HEADER_WIDTH
);

const isAssigningToMe = ref(false);

const onClickAssignToMe = async () => {
  if (
    isAssigningToMe.value ||
    !assignTargetId.value ||
    !currentUser.value?.id
  ) {
    return;
  }

  isAssigningToMe.value = true;
  try {
    await store.dispatch('assignAgent', {
      conversationId: assignTargetId.value,
      agentId: currentUser.value.id,
      throwOnError: true,
    });
    useAlert(t('CONVERSATION.CHANGE_AGENT'));
  } catch {
    useAlert(t('CONVERSATION.CHANGE_AGENT_FAILED'));
  } finally {
    isAssigningToMe.value = false;
  }
};
const isCommunicationThreadConversation = computed(() =>
  isCommunicationThread(props.chat)
);
const { patientContextKey, patientEntry, hasMultiplePatients } =
  useConversationPatientContext({
    chat: computed(() => props.chat),
    accountId,
    userId: computed(() => currentUser.value?.id),
    route,
  });
const patientConversationDisplayId = computed(() => {
  if (isDraft.value) return null;
  const activeChannel = props.chat?.active_reply_channel || {};
  return (
    activeChannel.conversation_id ||
    props.chat?.active_reply_channel_conversation_id ||
    props.chat?.conversation_ids?.[0] ||
    (isCommunicationThreadConversation.value ? null : props.chat?.id)
  );
});
const communicationChannels = computed(() =>
  getUniqueCommunicationChannels(props.chat?.channels || [])
);

const backButtonUrl = computed(() => {
  const {
    params: { inbox_id: inboxId, label, teamId, id: customViewId },
    name,
  } = route;

  // A thread opened from the list remembers that exact list URL (folder,
  // label, team, inbox and every filter), so "back" restores the same view.
  const openThreadId =
    name === 'communication_thread_conversation'
      ? route.params.communication_thread_id
      : isCommunicationThreadConversation.value &&
        (route.params.conversation_id || route.params.conversationId);
  if (openThreadId) {
    const returnPath = conversationListReturnPath({
      accountId: accountId.value,
      threadId: openThreadId,
    });
    if (returnPath) return returnPath;
  }

  const conversationTypeMap = {
    conversation_through_mentions: 'mention',
    conversation_through_unattended: 'unattended',
  };
  return conversationListPageURL({
    accountId: accountId.value,
    inboxId,
    label,
    teamId,
    conversationType: conversationTypeMap[name],
    customViewId,
    status: route.query.status,
    assigneeType: route.query.assignee_type || route.query.assigneeType,
    communicationThread:
      name === 'communication_thread_conversation' ||
      name === PERSON_DIALOG_ROUTE_NAME ||
      isCommunicationThreadConversation.value,
  });
});

const isHMACVerified = computed(() => {
  if (!isAWebWidgetInbox.value) {
    return true;
  }
  return chatMetadata.value.hmac_verified;
});

const currentContact = computed(() => {
  const sender = props.chat.meta?.sender || {};
  const storedContact = sender.id
    ? store.getters['contacts/getContact'](sender.id)
    : null;
  return storedContact?.id ? storedContact : sender || {};
});

const contactDisplayName = computed(() => {
  const contact = currentContact.value || props.chat.meta?.sender || {};
  return (
    contact.name ||
    contact.email ||
    contact.phone_number ||
    contact.identifier ||
    t('CONVERSATION.VOICE_WIDGET.UNKNOWN_CALLER')
  );
});

const defaultCrmPipelineName = computed(() =>
  t('CONVERSATION.HEADER.PIPELINE')
);

const crmDealStages = computed(() => {
  const stages = props.chat.crm_deal_stages || props.chat.crmDealStages || [];
  return Array.isArray(stages)
    ? stages
        .filter(stage => stage?.color)
        .map(stage => {
          const pipelineName = String(
            stage.pipeline_name || stage.pipelineName || ''
          ).trim();

          return {
            id: stage.id,
            pipelineId: stage.pipeline_id || stage.pipelineId,
            pipelineName: pipelineName || defaultCrmPipelineName.value,
            name: stage.name,
            color: stage.color,
          };
        })
    : [];
});

const APPOINTMENT_HEADER_PRIORITY = [
  'confirmed',
  'scheduled',
  'completed',
  'no_show',
  'cancelled',
];

const primaryDealStage = computed(() => crmDealStages.value[0] || null);

const extraDealsCount = computed(() =>
  Math.max(crmDealStages.value.length - 1, 0)
);

const dealsSummaryTooltip = computed(() =>
  crmDealStages.value
    .map(stage => `${stage.pipelineName}: ${stage.name}`)
    .join(' · ')
);

const schedulingAppointmentStatuses = computed(() => {
  const statuses =
    props.chat.scheduling_appointment_statuses ||
    props.chat.schedulingAppointmentStatuses ||
    [];

  return Array.isArray(statuses)
    ? statuses
        .map(statusContext => ({
          status: statusContext.status,
          count: Number(statusContext.count || 0),
        }))
        .filter(statusContext => statusContext.status)
    : [];
});

const sortedAppointmentStatuses = computed(() =>
  [...schedulingAppointmentStatuses.value].sort((left, right) => {
    const leftIdx = APPOINTMENT_HEADER_PRIORITY.indexOf(left.status);
    const rightIdx = APPOINTMENT_HEADER_PRIORITY.indexOf(right.status);
    return (leftIdx === -1 ? 99 : leftIdx) - (rightIdx === -1 ? 99 : rightIdx);
  })
);

const primaryAppointmentStatus = computed(
  () => sortedAppointmentStatuses.value[0] || null
);

const totalAppointmentsCount = computed(() =>
  schedulingAppointmentStatuses.value.reduce(
    (sum, item) => sum + Math.max(Number(item.count || 0), 1),
    0
  )
);

const hasHeaderContext = computed(() =>
  Boolean(primaryDealStage.value || primaryAppointmentStatus.value)
);

const appointmentStatusLabels = computed(() => ({
  cancelled: t('SCHEDULING.APPOINTMENT_STATUS.cancelled'),
  completed: t('SCHEDULING.DIALOGS.APPOINTMENT_STATUS_SHORT.completed'),
  confirmed: t('SCHEDULING.DIALOGS.APPOINTMENT_STATUS_SHORT.confirmed'),
  no_show: t('SCHEDULING.APPOINTMENT_STATUS.no_show'),
  scheduled: t('SCHEDULING.DIALOGS.APPOINTMENT_STATUS_SHORT.scheduled'),
}));

const appointmentStatusLabel = status =>
  appointmentStatusLabels.value[status] || status;

const appointmentsSummaryTooltip = computed(() =>
  sortedAppointmentStatuses.value
    .map(
      item =>
        `${appointmentStatusLabel(item.status)}: ${Math.max(Number(item.count || 0), 1)}`
    )
    .join(' · ')
);

const openDealsSidebar = () => openPanel('deals');
const openAppointmentsSidebar = () => openPanel('appointments');

const primaryContactIdentity = computed(() => {
  const contact = currentContact.value || props.chat.meta?.sender || {};
  const contactInbox =
    props.chat.meta?.contact_inbox || props.chat.contact_inbox || null;

  const identity = getPrimaryContactIdentity({
    contact,
    channels: isCommunicationThreadConversation.value
      ? communicationChannels.value
      : [],
    contactInbox,
  });

  if (!identity) return '';
  if (identity === contactDisplayName.value) return '';
  return identity;
});

const shouldShowStatusBadge = computed(() => {
  if (isDraft.value) return false;
  const status = currentChat.value.status;
  return ['snoozed', 'resolved'].includes(status);
});

const isSnoozed = computed(
  () => currentChat.value.status === wootConstants.STATUS_TYPE.SNOOZED
);

const snoozedDisplayText = computed(() => {
  const { snoozed_until: snoozedUntil } = currentChat.value;
  if (snoozedUntil) {
    return `${t('CONVERSATION.HEADER.SNOOZED_UNTIL')} ${snoozedReopenTime(snoozedUntil)}`;
  }
  return t('CONVERSATION.HEADER.SNOOZED_UNTIL_NEXT_REPLY');
});

const hasSlaPolicyId = computed(() => props.chat?.sla_policy_id);

const statusMeta = computed(() => {
  const status = currentChat.value.status;

  switch (status) {
    case wootConstants.STATUS_TYPE.PENDING:
      return {
        label: t('CHAT_LIST.CHAT_STATUS_FILTER_ITEMS.pending.TEXT'),
        className:
          'bg-n-violet-3 text-n-violet-9 ring-1 ring-inset ring-n-violet-6/20',
      };
    case wootConstants.STATUS_TYPE.SNOOZED:
      return {
        label: t('CHAT_LIST.CHAT_STATUS_FILTER_ITEMS.snoozed.TEXT'),
        className:
          'bg-n-slate-3 text-n-slate-11 ring-1 ring-inset ring-n-slate-6/20',
      };
    case wootConstants.STATUS_TYPE.RESOLVED:
      return {
        label: t('CHAT_LIST.CHAT_STATUS_FILTER_ITEMS.resolved.TEXT'),
        className:
          'bg-n-teal-3 text-n-teal-11 ring-1 ring-inset ring-n-teal-6/20',
      };
    case wootConstants.STATUS_TYPE.OPEN:
    default:
      return {
        label: t('CHAT_LIST.CHAT_STATUS_FILTER_ITEMS.open.TEXT'),
        className:
          'bg-n-blue-3 text-n-blue-11 ring-1 ring-inset ring-n-blue-6/20',
      };
  }
});
</script>

<template>
  <div ref="conversationHeader" class="flex w-full min-w-0 shrink-0 flex-col">
    <div
      class="flex w-full min-w-0 items-center justify-between gap-2 px-3 py-2 min-h-[56px]"
    >
      <div class="flex min-w-0 flex-1 items-center justify-start gap-2.5">
        <div v-if="showBackButton" class="shrink-0">
          <Button
            type="button"
            size="sm"
            variant="ghost"
            color="slate"
            icon="i-lucide-chevron-left"
            :aria-label="t('CONVERSATION.HEADER.BACK')"
            data-test-id="conversation-header-back"
            @click="router.push(backButtonUrl)"
          />
        </div>
        <Avatar
          class="shrink-0"
          :name="contactDisplayName"
          :src="currentContact.thumbnail"
          :size="36"
          :status="currentContact.availability_status"
          hide-offline-status
          rounded-full
        />
        <div class="flex min-w-0 flex-1 flex-col items-start justify-center">
          <div
            data-test-id="conversation-header-title-row"
            class="flex w-full min-w-0 items-center gap-1.5 m-0 p-0"
          >
            <span
              data-test-id="conversation-header-contact-name"
              :title="contactDisplayName"
              class="min-w-0 truncate text-[14px] font-semibold leading-5 text-n-slate-12"
            >
              {{ contactDisplayName }}
            </span>
            <span
              v-if="shouldShowStatusBadge"
              data-test-id="conversation-header-status-badge"
              class="hidden xl:inline-flex shrink-0 items-center rounded-full px-2 py-0.5 text-[11px] font-medium leading-4 whitespace-nowrap"
              :class="statusMeta.className"
            >
              {{ statusMeta.label }}
            </span>
            <div
              v-if="hasHeaderContext"
              data-test-id="conversation-header-context-row"
              class="hidden xl:inline-flex min-w-0 items-center gap-1 overflow-hidden whitespace-nowrap"
            >
              <button
                v-if="primaryDealStage"
                type="button"
                data-test-id="conversation-header-crm-stages"
                :title="dealsSummaryTooltip"
                class="inline-flex min-w-0 items-center gap-1 rounded-md px-1.5 py-0.5 text-xs font-medium leading-4 text-n-slate-11 transition-colors hover:bg-n-alpha-2 hover:text-n-slate-12 whitespace-nowrap cursor-pointer"
                @click="openDealsSidebar"
              >
                <span
                  data-test-id="conversation-header-crm-stage-dot"
                  class="size-[7px] shrink-0 rounded-full"
                  :style="{ backgroundColor: primaryDealStage.color }"
                />
                <span class="max-w-32 truncate">
                  {{ primaryDealStage.name }}
                </span>
                <span
                  v-if="extraDealsCount > 0"
                  data-test-id="conversation-header-crm-stages-more"
                  class="shrink-0 text-[11px] font-normal text-n-slate-10 tabular-nums"
                >
                  {{ `+${extraDealsCount}` }}
                </span>
              </button>
              <button
                v-if="primaryAppointmentStatus"
                type="button"
                data-test-id="conversation-header-appointment-statuses"
                :title="appointmentsSummaryTooltip"
                class="inline-flex shrink-0 items-center gap-1 rounded-md px-1.5 py-0.5 text-xs font-medium leading-4 text-n-slate-11 transition-colors hover:bg-n-alpha-2 hover:text-n-slate-12 whitespace-nowrap tabular-nums cursor-pointer"
                @click="openAppointmentsSidebar"
              >
                <span
                  class="i-lucide-clock size-3.5 shrink-0 text-n-slate-10"
                  aria-hidden="true"
                />
                <span>{{ totalAppointmentsCount }}</span>
              </button>
            </div>
            <fluent-icon
              v-if="!isHMACVerified"
              v-tooltip="$t('CONVERSATION.UNVERIFIED_SESSION')"
              size="14"
              role="img"
              :aria-label="t('CONVERSATION.UNVERIFIED_SESSION')"
              class="text-n-amber-10 my-0 mx-0 min-w-[14px] flex-shrink-0"
              icon="warning"
            />
            <span
              v-if="isSnoozed"
              class="hidden xl:inline font-medium text-xs text-n-amber-10 truncate"
            >
              {{ snoozedDisplayText }}
            </span>
          </div>

          <div
            v-if="primaryContactIdentity || hasMultiplePatients"
            data-test-id="conversation-header-identity-row"
            class="flex max-w-full items-center gap-1 text-xs leading-4 text-n-slate-11 conversation--header--actions"
          >
            <span
              v-if="primaryContactIdentity"
              data-test-id="conversation-header-primary-identity"
              :title="primaryContactIdentity"
              class="min-w-0 truncate"
            >
              {{ primaryContactIdentity }}
            </span>
            <span
              v-if="primaryContactIdentity && hasMultiplePatients"
              class="shrink-0 text-n-slate-9 select-none"
              aria-hidden="true"
            >
              ·
            </span>
            <ConversationPatientTabs
              v-if="hasMultiplePatients"
              :context-key="patientContextKey"
              :entry="patientEntry"
              :conversation-display-id="patientConversationDisplayId"
            />
          </div>
        </div>
      </div>

      <div
        class="flex items-center justify-end shrink-0 gap-1.5 header-actions-wrap"
      >
        <SLACardLabel
          v-if="hasSlaPolicyId"
          :chat="chat"
          show-extended-info
          :parent-width="width"
          class="hidden md:flex"
        />
        <EmailSyncButton
          v-if="!isDraft && emailSyncInboxId"
          :inbox-id="emailSyncInboxId"
        />
        <Button
          v-if="showAssignToMeButton"
          v-tooltip="t('CONVERSATION.ASSIGN_TO_ME')"
          type="button"
          variant="faded"
          color="slate"
          size="xs"
          icon="i-lucide-user-plus"
          :label="isCompactAssignToMe ? '' : t('CONVERSATION.ASSIGN_TO_ME')"
          :aria-label="t('CONVERSATION.ASSIGN_TO_ME')"
          :is-loading="isAssigningToMe"
          :disabled="isAssigningToMe"
          class="shrink-0 whitespace-nowrap"
          data-test-id="conversation-header-assign-to-me"
          @click="onClickAssignToMe"
        />
        <button
          v-if="!isDraft"
          v-tooltip.bottom="t('CONVERSATION.IN_CHAT_SEARCH.OPEN_TOOLTIP')"
          type="button"
          data-testid="conversation-header-search-button"
          :aria-label="t('CONVERSATION.IN_CHAT_SEARCH.OPEN_TOOLTIP')"
          :aria-pressed="isInChatSearchOpen"
          class="inline-flex size-8 shrink-0 items-center justify-center rounded-lg text-n-slate-11 transition-colors hover:bg-n-alpha-2 hover:text-n-slate-12 active:scale-[0.97]"
          :class="{
            'bg-n-alpha-2 text-n-brand': isInChatSearchOpen,
          }"
          @click="toggleInChatSearch"
        >
          <span class="i-lucide-search size-4" />
        </button>
        <MoreActions v-if="!isDraft" :conversation-id="currentChat.id" />
      </div>
    </div>
  </div>
</template>

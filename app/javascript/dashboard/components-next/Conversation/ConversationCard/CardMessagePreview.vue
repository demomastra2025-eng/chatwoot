<script setup>
import { computed } from 'vue';
import { useI18n } from 'vue-i18n';
import { useMessageFormatter } from 'shared/composables/useMessageFormatter';
import {
  getActiveLastReaction,
  formatReactionPreviewText,
} from 'dashboard/helper/reactionPreviewHelper';

import Avatar from 'dashboard/components-next/avatar/Avatar.vue';

const props = defineProps({
  conversation: {
    type: Object,
    required: true,
  },
});

const { t } = useI18n();

const { getPlainText } = useMessageFormatter();

const lastNonActivityMessageContent = computed(() => {
  const lastNonActivityMessage =
    props.conversation.lastNonActivityMessage ||
    props.conversation.last_non_activity_message ||
    null;
  const activeReaction = getActiveLastReaction(
    props.conversation,
    lastNonActivityMessage
  );
  if (activeReaction) {
    return formatReactionPreviewText(activeReaction, t);
  }
  const { customAttributes = {} } = props.conversation;
  const { email: { subject } = {} } = customAttributes;
  return getPlainText(
    subject || lastNonActivityMessage?.content || t('CHAT_LIST.NO_CONTENT')
  );
});

const assignee = computed(() => {
  const { meta: { assignee: agent = {} } = {} } = props.conversation;
  return {
    name: agent.name ?? agent.availableName,
    thumbnail: agent.thumbnail,
    status: agent.availabilityStatus,
  };
});

const unreadMessagesCount = computed(() => {
  const { unreadCount } = props.conversation;
  return unreadCount;
});

const unreadBadgeLabel = computed(() => {
  return unreadMessagesCount.value > 99
    ? '99+'
    : `${unreadMessagesCount.value}`;
});

const unreadBadgeClass = computed(() => {
  return unreadBadgeLabel.value.length > 2 ? 'h-5 min-w-5 px-1.5' : 'size-5';
});
</script>

<template>
  <div class="flex items-end w-full gap-2 pb-1">
    <p class="w-full mb-0 text-sm leading-7 text-n-slate-12 line-clamp-2">
      {{ lastNonActivityMessageContent }}
    </p>
    <div class="flex items-center flex-shrink-0 gap-2 pb-2">
      <Avatar
        v-if="assignee.name"
        :name="assignee.name"
        :src="assignee.thumbnail"
        :size="20"
        :status="assignee.status"
        rounded-full
      />
      <div
        v-if="unreadMessagesCount > 0"
        class="inline-flex items-center justify-center rounded-md bg-n-brand-solid"
        :class="unreadBadgeClass"
      >
        <span
          class="text-[11px] font-semibold leading-none text-n-brand-contrast"
        >
          {{ unreadBadgeLabel }}
        </span>
      </div>
    </div>
  </div>
</template>

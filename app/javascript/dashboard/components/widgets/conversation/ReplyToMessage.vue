<script setup>
import MessagePreview from 'dashboard/components/widgets/conversation/MessagePreview.vue';
import Button from 'dashboard/components-next/button/Button.vue';

defineProps({
  email: { type: Boolean, default: false },
  message: {
    type: Object,
    required: true,
  },
});

const emit = defineEmits(['dismiss']);
</script>

<template>
  <div
    class="reply-editor py-1 text-xs mt-1 flex items-center gap-1.5 text-n-slate-11"
    :class="{ 'bg-n-slate-9/10 rounded-md pl-2 pr-1': !email }"
  >
    <fluent-icon class="flex-shrink-0 icon" icon="arrow-reply" size="14" />
    <div class="flex-grow gap-1 mt-px text-xs truncate">
      {{
        $t(
          email
            ? 'CONVERSATION.REPLYBOX.EMAIL_HEAD.REPLYING_TO_EMAIL'
            : 'CONVERSATION.REPLYBOX.REPLYING_TO'
        )
      }}
      <MessagePreview
        v-if="!email"
        :message="message"
        :show-message-type="false"
        :default-empty-message="$t('CONVERSATION.REPLY_MESSAGE_NOT_FOUND')"
        class="inline"
      />
    </div>
    <Button
      v-tooltip="$t('CONVERSATION.REPLYBOX.DISMISS_REPLY')"
      :aria-label="$t('CONVERSATION.REPLYBOX.DISMISS_REPLY')"
      type="button"
      variant="ghost"
      size="xs"
      color="slate"
      icon="i-lucide-x"
      class="flex-shrink-0"
      @click.stop="emit('dismiss')"
    />
  </div>
</template>

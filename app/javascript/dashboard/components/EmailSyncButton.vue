<script setup>
import { computed, onBeforeUnmount, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import InboxesAPI from 'dashboard/api/inboxes';
import { useAlert } from 'dashboard/composables';
import NextButton from 'dashboard/components-next/button/Button.vue';

const props = defineProps({
  inboxId: {
    type: [Number, String],
    required: true,
  },
});

const DEFAULT_COOLDOWN_SECONDS = 10;

const { t } = useI18n();
const isSyncing = ref(false);
const cooldownRemaining = ref(0);
let cooldownTimer = null;

const clearCooldownTimer = () => {
  if (cooldownTimer !== null) {
    clearInterval(cooldownTimer);
    cooldownTimer = null;
  }
};

const startCooldown = seconds => {
  clearCooldownTimer();
  const initialSeconds = Math.max(Math.ceil(Number(seconds) || 0), 1);
  cooldownRemaining.value = initialSeconds;

  cooldownTimer = setInterval(() => {
    if (cooldownRemaining.value <= 1) {
      cooldownRemaining.value = 0;
      clearCooldownTimer();
      return;
    }
    cooldownRemaining.value -= 1;
  }, 1000);
};

watch(
  () => props.inboxId,
  () => {
    clearCooldownTimer();
    cooldownRemaining.value = 0;
  }
);

onBeforeUnmount(() => {
  clearCooldownTimer();
});

const isDisabled = computed(
  () => isSyncing.value || cooldownRemaining.value > 0
);

const tooltipText = computed(() => {
  if (isSyncing.value) {
    return t('CONVERSATION.EMAIL_SYNC.CHECKING');
  }
  if (cooldownRemaining.value > 0) {
    return t('CONVERSATION.EMAIL_SYNC.COOLDOWN_TOOLTIP', {
      seconds: cooldownRemaining.value,
    });
  }
  return t('CONVERSATION.EMAIL_SYNC.BUTTON_TOOLTIP');
});

const triggerEmailSync = async () => {
  if (isDisabled.value || !props.inboxId) return;

  isSyncing.value = true;
  try {
    const { data } = await InboxesAPI.syncEmails(props.inboxId);
    if (data?.status === 'already_running') {
      useAlert(t('CONVERSATION.EMAIL_SYNC.ALREADY_RUNNING'));
    } else if (data?.status === 'queued') {
      startCooldown(data?.cooldown_seconds || DEFAULT_COOLDOWN_SECONDS);
      useAlert(t('CONVERSATION.EMAIL_SYNC.QUEUED'));
    } else {
      useAlert(data?.error || t('CONVERSATION.EMAIL_SYNC.ERROR'));
    }
  } catch (error) {
    if (error?.response?.status === 429) {
      const retryAfter = Math.max(
        Number(error?.response?.data?.retry_after) || DEFAULT_COOLDOWN_SECONDS,
        1
      );
      startCooldown(retryAfter);
      useAlert(
        t('CONVERSATION.EMAIL_SYNC.RATE_LIMITED', { seconds: retryAfter })
      );
    } else {
      useAlert(
        error?.response?.data?.error || t('CONVERSATION.EMAIL_SYNC.ERROR')
      );
    }
  } finally {
    isSyncing.value = false;
  }
};
</script>

<template>
  <NextButton
    v-tooltip.top-end="tooltipText"
    data-testid="email-sync-button"
    :aria-label="tooltipText"
    :is-loading="isSyncing"
    :disabled="isDisabled"
    icon="i-lucide-refresh-cw"
    variant="faded"
    color="slate"
    size="xs"
    @click="triggerEmailSync"
  >
    <template #icon>
      <span class="i-lucide-refresh-cw size-3" aria-hidden="true" />
    </template>
  </NextButton>
</template>

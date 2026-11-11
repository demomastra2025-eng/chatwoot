<script setup>
import { ref } from 'vue';
import { useRoute } from 'vue-router';
import { useI18n } from 'vue-i18n';
import Button from 'dashboard/components-next/button/Button.vue';
import Input from 'dashboard/components-next/input/Input.vue';
import Banner from 'dashboard/components-next/banner/Banner.vue';
const props = defineProps({
  assistantId: { type: Number, required: true },
  messageId: { type: [Number, String], required: true },
  conversationId: { type: Number, required: true },
});
const { t } = useI18n();
const route = useRoute();
const expanded = ref(false);
const correction = ref('');
const busy = ref(false);
const saved = ref(false);
const failed = ref(false);
const send = async (kind, category) => {
  if (busy.value) return;
  busy.value = true;
  failed.value = false;
  try {
    await window.axios.post(
      `/api/v1/accounts/${route.params.accountId}/captain/rollout/${kind === 'pause' ? 'pause' : 'feedback'}`,
      {
        assistant_id: props.assistantId,
        message_id: props.messageId,
        conversation_id: props.conversationId,
        kind,
        category,
        correction: correction.value || null,
      }
    );
    saved.value = true;
    expanded.value = false;
  } catch {
    failed.value = true;
  } finally {
    busy.value = false;
  }
};
</script>

<template>
  <div class="flex flex-col gap-2" @click.stop>
    <div class="flex flex-wrap gap-1">
      <Button
        type="button"
        :label="t('CAPTAIN.READINESS.EXEMPLAR')"
        icon="i-lucide-thumbs-up"
        variant="ghost"
        color="slate"
        size="sm"
        :disabled="busy || saved"
        @click="send('exemplar')"
      />
      <Button
        type="button"
        :label="t('CAPTAIN.READINESS.ERROR')"
        icon="i-lucide-thumbs-down"
        variant="ghost"
        color="slate"
        size="sm"
        :disabled="busy || saved"
        @click="expanded = !expanded"
      />
      <Button
        v-if="saved"
        type="button"
        :label="t('CAPTAIN.READINESS.PAUSE')"
        variant="ghost"
        color="ruby"
        size="sm"
        :disabled="busy"
        @click="send('pause')"
      />
      <span v-if="saved" role="status" class="text-body-main text-n-slate-11">{{
        t('CAPTAIN.READINESS.SAVED')
      }}</span>
    </div>
    <Banner v-if="failed" color="ruby">
      {{ t('CAPTAIN.READINESS.FAILED') }}
    </Banner>
    <template v-if="expanded">
      <Input
        v-model="correction"
        :label="t('CAPTAIN.READINESS.CORRECTION')"
        :disabled="busy"
      />
      <div class="flex flex-wrap gap-1">
        <Button
          v-for="category in ['price', 'scheduling', 'tone', 'critical']"
          :key="category"
          type="button"
          :label="t(`CAPTAIN.READINESS.CATEGORIES.${category}`)"
          variant="faded"
          color="slate"
          size="sm"
          :disabled="busy"
          @click="
            send(category === 'critical' ? 'critical' : 'error', category)
          "
        />
        <Button
          type="button"
          :label="t('CAPTAIN.READINESS.PAUSE')"
          variant="faded"
          color="ruby"
          size="sm"
          :disabled="busy"
          @click="send('pause')"
        />
      </div>
    </template>
  </div>
</template>

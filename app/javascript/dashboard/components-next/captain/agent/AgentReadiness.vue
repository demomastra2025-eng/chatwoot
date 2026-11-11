<script setup>
import { onMounted, onBeforeUnmount, ref, computed } from 'vue';
import { useRoute } from 'vue-router';
import { useI18n } from 'vue-i18n';
import Button from 'dashboard/components-next/button/Button.vue';
import Input from 'dashboard/components-next/input/Input.vue';
import Banner from 'dashboard/components-next/banner/Banner.vue';
import { DsMeter, DsStatGroup } from 'dashboard/components-next/ds';
import SectionLayout from 'dashboard/routes/dashboard/settings/account/components/SectionLayout.vue';

const props = defineProps({
  assistantId: { type: Number, required: true },
  canAdvance: Boolean,
  assistantName: { type: String, default: '' },
});
const emit = defineEmits(['loaded']);
const route = useRoute();
const { t, locale } = useI18n();
const state = ref(null);
const busy = ref(false);
const failed = ref(false);
const resolutionReason = ref('');
let timer;
const stats = computed(() =>
  [
    'shadow',
    'live',
    'booking',
    'success',
    'takeover',
    'exemplar',
    'error',
    'critical',
  ].map(key => ({
    key,
    label: t(`CAPTAIN.READINESS.${key.toUpperCase()}`),
    value: state.value?.counters?.[key] || 0,
  }))
);
const request = async (action = '', extra = {}) => {
  if (busy.value) return;
  busy.value = true;
  failed.value = false;
  try {
    const url = `/api/v1/accounts/${route.params.accountId}/captain/rollout${action ? `/${action}` : ''}`;
    const response = action
      ? await window.axios.post(url, {
          assistant_id: props.assistantId,
          ...extra,
        })
      : await window.axios.get(url, {
          params: { assistant_id: props.assistantId },
        });
    state.value = response.data;
    emit('loaded', response.data);
  } catch {
    failed.value = true;
  } finally {
    busy.value = false;
  }
};
onMounted(() => {
  request();
  timer = setInterval(() => request(), 30000);
});
onBeforeUnmount(() => clearInterval(timer));
</script>

<template>
  <SectionLayout
    :title="
      [assistantName, t('CAPTAIN.READINESS.TITLE')].filter(Boolean).join(' · ')
    "
    :description="t('CAPTAIN.READINESS.DESCRIPTION')"
  >
    <Banner
      v-if="failed"
      color="ruby"
      :action-label="t('CAPTAIN.READINESS.RETRY')"
      @action="request()"
    >
      {{ t('CAPTAIN.READINESS.FAILED') }}
    </Banner>
    <p v-if="!state && !failed" role="status">
      {{ t('CAPTAIN.READINESS.LOADING') }}
    </p>
    <div v-if="state" class="flex flex-col gap-4">
      <Banner v-if="state.pause?.reason" color="amber">
        {{ t(`CAPTAIN.READINESS.REASONS.${state.pause.reason}`) }}
        {{
          state.pause.at ? new Date(state.pause.at).toLocaleString(locale) : ''
        }}
        {{
          state.pause.actor_name
            ? t('CAPTAIN.READINESS.STOPPED_BY', { id: state.pause.actor_name })
            : ''
        }}
      </Banner>
      <DsStatGroup
        :items="[
          {
            label: t('CAPTAIN.READINESS.ACCURACY'),
            value: `${state.accuracy}%`,
            note: t(
              state.evaluated < 50
                ? 'CAPTAIN.READINESS.STUDIED'
                : 'CAPTAIN.READINESS.EVALUATED',
              { count: state.evaluated }
            ),
          },
          {
            label: t('CAPTAIN.READINESS.STAGE'),
            value: `${state.percentage}%`,
            note: '0% → 10% → 30% → 60% → 100%',
          },
        ]"
      />
      <Input
        v-if="canAdvance && state.critical_reviews?.length"
        v-model="resolutionReason"
        :label="t('CAPTAIN.READINESS.RESOLUTION_REASON')"
        :disabled="busy"
        :maxlength="1000"
      />
      <div
        v-if="canAdvance && state.critical_reviews?.length"
        class="flex flex-wrap gap-2"
      >
        <Button
          v-for="review in state.critical_reviews"
          :key="review[0]"
          type="button"
          :label="
            t('CAPTAIN.READINESS.REVIEWED', {
              at: new Date(review[1]).toLocaleString(locale),
            })
          "
          variant="outline"
          color="slate"
          size="sm"
          :disabled="busy || !resolutionReason.trim()"
          @click="
            request('resolve', {
              evidence_id: review[0],
              reason: resolutionReason.trim(),
            })
          "
        />
      </div>
      <DsMeter
        :value="state.accuracy"
        :label="t('CAPTAIN.READINESS.ACCURACY')"
      />
      <DsStatGroup :items="stats" />
      <p class="text-body-main text-n-slate-11">
        {{
          t('CAPTAIN.READINESS.GATE', {
            count: state.stage_clean,
            errors: state.open_critical,
          })
        }}
      </p>
      <div class="flex flex-wrap gap-2">
        <Button
          v-if="canAdvance"
          type="button"
          :label="t('CAPTAIN.READINESS.ADVANCE')"
          :disabled="busy || !state.can_advance"
          :is-loading="busy"
          @click="request('advance')"
        />
        <Button
          type="button"
          :label="t('CAPTAIN.READINESS.PAUSE')"
          color="ruby"
          variant="faded"
          :disabled="busy"
          :is-loading="busy"
          @click="request('pause')"
        />
      </div>
    </div>
  </SectionLayout>
</template>

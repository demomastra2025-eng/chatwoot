<script setup>
import { computed } from 'vue';
import { useI18n } from 'vue-i18n';

import Button from 'dashboard/components-next/button/Button.vue';
import { DsStatGroup } from 'dashboard/components-next/ds';

// The business summary of the one AI agent: four figures from one read. While
// the read runs the same four cells are drawn with placeholders, so the card
// keeps its final height and nothing below it moves (CLS = 0).
const props = defineProps({
  summary: { type: Object, default: null },
  loading: { type: Boolean, default: false },
  failed: { type: Boolean, default: false },
  analyticsRoute: { type: Object, default: null },
});

const emit = defineEmits(['retry']);

const { t } = useI18n();

const PLACEHOLDER = '—';

const accuracyNote = computed(() => {
  const evaluated = Number(props.summary?.evaluated || 0);
  return evaluated > 0
    ? t('CAPTAIN.WORKSPACE.SUMMARY.EVALUATED', { count: evaluated })
    : t('CAPTAIN.WORKSPACE.SUMMARY.COLLECTING');
});

const items = computed(() => {
  const ready = Boolean(props.summary) && !props.loading;
  const counters = props.summary?.counters || {};
  const figure = value => (ready ? String(value ?? 0) : PLACEHOLDER);
  return [
    {
      key: 'accuracy',
      label: t('CAPTAIN.WORKSPACE.SUMMARY.ACCURACY'),
      value: ready ? `${Number(props.summary.accuracy || 0)}%` : PLACEHOLDER,
      note: ready ? accuracyNote.value : ' ',
    },
    {
      key: 'success',
      label: t('CAPTAIN.WORKSPACE.SUMMARY.SUCCESS'),
      value: figure(counters.success),
      note: ready ? t('CAPTAIN.WORKSPACE.SUMMARY.DIALOGS_NOTE') : ' ',
    },
    {
      key: 'booking',
      label: t('CAPTAIN.WORKSPACE.SUMMARY.BOOKING'),
      value: figure(counters.booking),
      note: ready ? t('CAPTAIN.WORKSPACE.SUMMARY.DIALOGS_NOTE') : ' ',
    },
    {
      key: 'takeover',
      label: t('CAPTAIN.WORKSPACE.SUMMARY.TAKEOVER'),
      value: figure(counters.takeover),
      note: ready ? t('CAPTAIN.WORKSPACE.SUMMARY.DIALOGS_NOTE') : ' ',
    },
  ];
});
</script>

<template>
  <section class="flex flex-col gap-3" data-testid="workspace-summary">
    <div class="flex flex-wrap items-baseline justify-between gap-x-4 gap-y-1">
      <h2 class="m-0 text-heading-2 text-n-slate-12">
        {{ t('CAPTAIN.WORKSPACE.SUMMARY.TITLE') }}
      </h2>
      <router-link
        v-if="analyticsRoute"
        :to="analyticsRoute"
        class="text-body-main text-n-blue-11 hover:underline"
        data-testid="workspace-analytics-link"
      >
        {{ t('CAPTAIN.WORKSPACE.SUMMARY.ANALYTICS_LINK') }}
      </router-link>
    </div>
    <div class="relative">
      <DsStatGroup
        :items="items"
        :aria-busy="loading || undefined"
        :class="{ 'animate-pulse': loading && !summary }"
        data-testid="workspace-stats"
      >
        <template #note="{ item }">
          <span class="block min-h-9">{{ item.note }}</span>
        </template>
      </DsStatGroup>
      <div
        v-if="failed && !summary"
        class="absolute inset-0 flex flex-col items-center justify-center gap-2 rounded-ds-card bg-n-solid-2/90 px-5 text-center"
        role="alert"
        data-testid="workspace-summary-failed"
      >
        <span class="text-body-main text-n-slate-12">
          {{ t('CAPTAIN.WORKSPACE.SUMMARY.FAILED') }}
        </span>
        <Button
          type="button"
          :label="t('CAPTAIN.WORKSPACE.SUMMARY.RETRY')"
          size="sm"
          variant="outline"
          color="slate"
          @click="emit('retry')"
        />
      </div>
    </div>
  </section>
</template>

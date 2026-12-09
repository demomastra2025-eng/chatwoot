<script setup>
import { computed } from 'vue';
import { useI18n } from 'vue-i18n';

const props = defineProps({
  active: { type: Boolean, default: false },
  hasAgents: { type: Boolean, default: false },
  canEdit: { type: Boolean, default: false },
  toggling: { type: Boolean, default: false },
  togglingTarget: { type: Boolean, default: null },
  transition: { type: Object, default: null },
  replyTimeMode: { type: String, default: '' },
  connectedChannelsCount: { type: Number, default: null },
});

const emit = defineEmits(['toggleActive']);

const { t, locale } = useI18n();

const isDisabled = computed(
  () => !props.canEdit || !props.hasAgents || props.toggling
);

const statusLabel = computed(() => {
  if (props.toggling) {
    return props.togglingTarget === false
      ? t('CAPTAIN.WORKSPACE.COMMAND.STATUS_DISABLING')
      : t('CAPTAIN.WORKSPACE.COMMAND.STATUS_ENABLING');
  }
  return props.active
    ? t('CAPTAIN.WORKSPACE.COMMAND.STATUS_ACTIVE')
    : t('CAPTAIN.WORKSPACE.COMMAND.STATUS_INACTIVE');
});

const powerAriaLabel = computed(() =>
  props.active
    ? t('CAPTAIN.WORKSPACE.COMMAND.DISABLE_ARIA')
    : t('CAPTAIN.WORKSPACE.COMMAND.ENABLE_ARIA')
);

const resolvePluralSuffix = count => {
  const n = Math.abs(Number(count) || 0);
  if (n === 0) return 'ZERO';

  const lang = String(locale?.value || 'ru')
    .toLowerCase()
    .split(/[-_]/)[0];

  if (lang === 'en') {
    return n === 1 ? 'ONE' : 'MANY';
  }
  if (lang === 'kk') {
    return 'ONE';
  }
  // Slavic plural rules for ru
  const mod10 = n % 10;
  const mod100 = n % 100;
  if (mod10 === 1 && mod100 !== 11) return 'ONE';
  if (mod10 >= 2 && mod10 <= 4 && (mod100 < 12 || mod100 > 14)) return 'FEW';
  return 'MANY';
};

const replyModeLabel = mode => {
  const keyMap = {
    always: 'CAPTAIN.AI_SETTINGS.ROUTING.ALWAYS',
    working_hours: 'CAPTAIN.AI_SETTINGS.ROUTING.WORKING_HOURS',
    outside_working_hours: 'CAPTAIN.AI_SETTINGS.ROUTING.OUTSIDE_WORKING_HOURS',
  };
  return t(keyMap[mode] || keyMap.always);
};

const formatStep = step => {
  const count = Number(step.count ?? 0);
  const suffix = resolvePluralSuffix(count);

  switch (step.key) {
    case 'stop_agent':
      return {
        key: step.key,
        status: step.status,
        title: t('CAPTAIN.WORKSPACE.COMMAND.STEPS.STOP_AGENT'),
        detail: '',
      };
    case 'transfer_conversations':
      return {
        key: step.key,
        status: step.status,
        title: t('CAPTAIN.WORKSPACE.COMMAND.STEPS.TRANSFER_CONVERSATIONS'),
        detail:
          step.status === 'queued'
            ? t('CAPTAIN.WORKSPACE.COMMAND.STEPS.TRANSFER_QUEUED')
            : t(`CAPTAIN.WORKSPACE.COMMAND.STEPS.TRANSFER_${suffix}`, {
                count,
              }),
      };
    case 'handoff_channels':
      return {
        key: step.key,
        status: step.status,
        title: t('CAPTAIN.WORKSPACE.COMMAND.STEPS.HANDOFF_CHANNELS'),
        detail: t(`CAPTAIN.WORKSPACE.COMMAND.STEPS.HANDOFF_${suffix}`, {
          count,
        }),
      };
    case 'agent_disabled':
      return {
        key: step.key,
        status: step.status,
        title: t('CAPTAIN.WORKSPACE.COMMAND.STEPS.AGENT_DISABLED'),
        detail: '',
      };
    case 'check_channels': {
      const liveCount =
        props.connectedChannelsCount !== null &&
        props.connectedChannelsCount !== undefined
          ? Number(props.connectedChannelsCount)
          : count;
      const liveSuffix = resolvePluralSuffix(liveCount);
      const liveReplyMode =
        props.active && props.replyTimeMode
          ? props.replyTimeMode
          : step.reply_time_mode;
      return {
        key: step.key,
        status: step.status,
        title: t('CAPTAIN.WORKSPACE.COMMAND.STEPS.CHECK_CHANNELS'),
        detail: t(`CAPTAIN.WORKSPACE.COMMAND.STEPS.CHECK_${liveSuffix}`, {
          count: liveCount,
          mode: replyModeLabel(liveReplyMode),
        }),
      };
    }
    case 'start_agent':
      return {
        key: step.key,
        status: step.status,
        title: t('CAPTAIN.WORKSPACE.COMMAND.STEPS.START_AGENT'),
        detail: '',
      };
    case 'enable_intake':
      return {
        key: step.key,
        status: step.status,
        title: t('CAPTAIN.WORKSPACE.COMMAND.STEPS.ENABLE_INTAKE'),
        detail: '',
      };
    case 'agent_enabled':
      return {
        key: step.key,
        status: step.status,
        title: t('CAPTAIN.WORKSPACE.COMMAND.STEPS.AGENT_ENABLED'),
        detail: '',
      };
    default:
      return null;
  }
};

const feedSteps = computed(() => {
  if (props.toggling) {
    const inFlightKey =
      props.togglingTarget === false ? 'stop_agent' : 'check_channels';
    const runningStep = formatStep({ key: inFlightKey, status: 'running' });
    return runningStep ? [{ ...runningStep, detail: '' }] : [];
  }

  const rawSteps = props.transition?.steps;
  if (!Array.isArray(rawSteps) || !rawSteps.length) return [];

  return rawSteps.map(formatStep).filter(Boolean);
});

const handlePowerClick = () => {
  if (isDisabled.value) return;
  emit('toggleActive', !props.active);
};
</script>

<template>
  <section
    class="flex flex-col items-center rounded-xl bg-n-solid-2 px-5 py-8 outline outline-1 -outline-offset-1 outline-n-container sm:px-8 sm:py-10"
    data-testid="workspace-command-center"
  >
    <div class="flex w-full max-w-2xl flex-col items-center">
      <!-- Tactile 120px circular power control -->
      <div class="relative flex size-[136px] items-center justify-center">
        <!-- Calm subtle activity ring when ON and idle -->
        <span
          v-if="active && !toggling"
          class="power-ring pointer-events-none absolute inset-0 rounded-full"
          aria-hidden="true"
        />

        <!-- Smooth rotating loading ring while switching -->
        <svg
          v-if="toggling"
          class="power-spinner pointer-events-none absolute inset-0 size-[136px]"
          viewBox="0 0 136 136"
          fill="none"
          aria-hidden="true"
          data-testid="workspace-power-loading-ring"
        >
          <circle
            cx="68"
            cy="68"
            r="65"
            stroke="rgba(110, 86, 207, 0.18)"
            stroke-width="2.5"
          />
          <circle
            cx="68"
            cy="68"
            r="65"
            stroke="#6E56CF"
            stroke-width="2.5"
            stroke-linecap="round"
            stroke-dasharray="102 308"
          />
        </svg>

        <button
          type="button"
          class="power-btn workspace-power-btn relative z-10 inline-flex size-[120px] items-center justify-center rounded-full focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-4 focus-visible:outline-n-brand"
          :class="[
            active
              ? 'power-btn--active'
              : 'power-btn--inactive workspace-power-btn--inactive',
            isDisabled ? 'cursor-not-allowed' : 'cursor-pointer',
            !canEdit || !hasAgents ? 'opacity-75' : '',
          ]"
          :disabled="isDisabled"
          :aria-pressed="active"
          :aria-busy="toggling || undefined"
          :aria-label="powerAriaLabel"
          data-testid="workspace-power-button"
          @click="handlePowerClick"
        >
          <svg
            class="size-10 transition-transform duration-150 ease-out"
            viewBox="0 0 24 24"
            fill="none"
            stroke="currentColor"
            stroke-width="2.2"
            stroke-linecap="round"
            stroke-linejoin="round"
            aria-hidden="true"
          >
            <path d="M12 2v10" />
            <path d="M18.4 6.6a9 9 0 1 1-12.77.04" />
          </svg>
        </button>
      </div>

      <!-- Clear centered status directly below power button -->
      <div
        class="mt-5 flex items-center justify-center gap-2 text-center"
        data-testid="workspace-command-status"
      >
        <span
          class="size-2 shrink-0 rounded-full transition-colors duration-200"
          :class="[
            toggling
              ? 'animate-pulse bg-n-blue-9'
              : active
                ? 'bg-n-teal-9'
                : 'bg-n-slate-8',
          ]"
          aria-hidden="true"
        />
        <span class="text-lg font-semibold tracking-tight text-n-slate-12">
          {{ statusLabel }}
        </span>
      </div>

      <!-- Strictly centered reply time mode selector -->
      <div
        v-if="$slots.schedule"
        class="mt-5 flex w-full justify-center"
        data-testid="workspace-command-schedule"
      >
        <slot name="schedule" />
      </div>

      <!-- Compact inline connected channels grid -->
      <div
        v-if="$slots.channels"
        class="mt-6 w-full border-t border-n-weak pt-5"
        data-testid="workspace-command-channels"
      >
        <slot name="channels" />
      </div>

      <!-- Live step-by-step process feed driven by real API transition data -->
      <div
        v-if="feedSteps.length"
        class="mt-6 w-full max-w-md border-t border-n-weak pt-5"
        role="status"
        aria-live="polite"
        :aria-label="t('CAPTAIN.WORKSPACE.COMMAND.FEED_ARIA')"
        data-testid="workspace-process-feed"
      >
        <ol class="m-0 flex list-none flex-col gap-2.5 p-0">
          <li
            v-for="(step, index) in feedSteps"
            :key="`${step.key}-${step.status}`"
            class="feed-step flex items-start gap-2.5 text-left"
            :style="{ '--step-index': index }"
            :data-testid="`workspace-process-step-${step.key}`"
          >
            <span
              v-if="step.status === 'running'"
              class="i-lucide-loader-2 mt-0.5 size-4 shrink-0 animate-spin text-n-blue-10"
              aria-hidden="true"
            />
            <span
              v-else-if="step.status === 'queued'"
              class="i-lucide-clock mt-0.5 size-4 shrink-0 text-n-slate-11"
              aria-hidden="true"
            />
            <span
              v-else
              class="i-lucide-check-circle-2 mt-0.5 size-4 shrink-0 text-n-teal-10"
              aria-hidden="true"
            />
            <div class="flex min-w-0 flex-1 flex-col gap-0.5">
              <span class="text-sm font-medium leading-5 text-n-slate-12">
                {{ step.title }}
              </span>
              <span
                v-if="step.detail"
                class="text-xs leading-4 text-n-slate-11 tabular-nums"
                :data-testid="`workspace-process-step-detail-${step.key}`"
              >
                {{ step.detail }}
              </span>
            </div>
          </li>
        </ol>
      </div>
    </div>
  </section>
</template>

<style scoped>
.power-btn {
  transition:
    transform 150ms cubic-bezier(0.16, 1, 0.3, 1),
    box-shadow 200ms cubic-bezier(0.16, 1, 0.3, 1),
    background 200ms cubic-bezier(0.16, 1, 0.3, 1),
    border-color 200ms cubic-bezier(0.16, 1, 0.3, 1),
    color 200ms cubic-bezier(0.16, 1, 0.3, 1);
}

.power-btn:not(:disabled):hover {
  transform: translateY(-1px);
}

.power-btn:not(:disabled):active {
  transform: scale(0.97);
}

.power-btn--active {
  color: #ffffff;
  background: linear-gradient(145deg, #5b45c2 0%, #6e56cf 54%, #866ee8 100%);
  border: 1px solid rgba(255, 255, 255, 0.2);
  box-shadow:
    0 12px 26px -8px rgba(91, 69, 194, 0.42),
    0 4px 10px -2px rgba(110, 86, 207, 0.28),
    inset 0 1px 1px rgba(255, 255, 255, 0.28);
}

.power-btn--active:not(:disabled):hover {
  box-shadow:
    0 16px 30px -8px rgba(91, 69, 194, 0.48),
    0 6px 14px -2px rgba(110, 86, 207, 0.34),
    inset 0 1px 1px rgba(255, 255, 255, 0.34);
}

.power-btn--inactive {
  color: #6b7280;
  background: linear-gradient(180deg, #eef0f4 0%, #e4e7ed 100%);
  border: 1px solid rgba(15, 23, 42, 0.08);
  box-shadow:
    0 2px 6px -2px rgba(15, 23, 42, 0.08),
    inset 0 1px 0 rgba(255, 255, 255, 0.72);
}

.power-btn--inactive:not(:disabled):hover {
  color: #4b5563;
  background: linear-gradient(180deg, #e7eaf0 0%, #dce0e8 100%);
  box-shadow:
    0 4px 10px -4px rgba(15, 23, 42, 0.12),
    inset 0 1px 0 rgba(255, 255, 255, 0.8);
}

.power-ring {
  border: 1.5px solid rgba(110, 86, 207, 0.28);
  animation: power-calm-ring 3.2s ease-in-out infinite;
}

.power-spinner {
  animation: power-spin 0.9s linear infinite;
}

.feed-step {
  animation: feed-step-in 200ms cubic-bezier(0.16, 1, 0.3, 1) both;
  animation-delay: calc(var(--step-index, 0) * 85ms);
}

@keyframes power-calm-ring {
  0%,
  100% {
    opacity: 0.45;
    transform: scale(0.985);
  }
  50% {
    opacity: 0.9;
    transform: scale(1.015);
  }
}

@keyframes power-spin {
  to {
    transform: rotate(360deg);
  }
}

@keyframes feed-step-in {
  from {
    opacity: 0;
    transform: translateY(4px) scale(0.98);
  }
  to {
    opacity: 1;
    transform: translateY(0) scale(1);
  }
}

@media (prefers-reduced-motion: reduce) {
  .power-ring,
  .feed-step {
    animation: none;
  }
}
</style>

<style>
.dark .workspace-power-btn.workspace-power-btn--inactive {
  color: #9ca3af;
  background: linear-gradient(180deg, #2d313a 0%, #242730 100%);
  border: 1px solid rgba(255, 255, 255, 0.08);
  box-shadow:
    0 4px 12px -4px rgba(0, 0, 0, 0.35),
    inset 0 1px 0 rgba(255, 255, 255, 0.05);
}

.dark .workspace-power-btn.workspace-power-btn--inactive:not(:disabled):hover {
  color: #d1d5db;
  background: linear-gradient(180deg, #353a45 0%, #2b2f39 100%);
}
</style>

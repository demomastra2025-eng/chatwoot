<script setup>
import { computed, onBeforeUnmount, onMounted, ref } from 'vue';
import { useI18n } from 'vue-i18n';
import AutodialerAPI from 'dashboard/api/telephony/autodialer';
import Button from 'dashboard/components-next/button/Button.vue';
import {
  ATTEMPT_REASONS,
  ATTEMPT_STATUSES,
  DEFAULT_ATTEMPTS_LIMIT,
  STATS_PERIOD_OPTIONS,
  formatAlmatyDateTime,
} from './constants';

const { t, te, locale } = useI18n();

const selectedDays = ref(7);
const selectedStatus = ref('');

const stats = ref({
  total: 0,
  by_status: {},
});
const attempts = ref([]);
const nextBeforeId = ref(null);

const isLoading = ref(false);
const isLoadingMore = ref(false);
const loadError = ref('');

const statusCount = key => Number(stats.value?.by_status?.[key] || 0);

const kpiCards = computed(() => [
  {
    key: 'total',
    label: t('TELEPHONY_SETTINGS.AUTODIALER.STATS.TOTAL'),
    value: Number(stats.value?.total || 0),
    accentClass: 'text-n-slate-12',
    dotClass: 'bg-n-slate-9',
  },
  {
    key: 'confirmed',
    label: t('TELEPHONY_SETTINGS.AUTODIALER.STATS.CONFIRMED'),
    value: statusCount('confirmed'),
    accentClass: 'text-n-teal-11',
    dotClass: 'bg-n-teal-9',
  },
  {
    key: 'reschedule_requested',
    label: t('TELEPHONY_SETTINGS.AUTODIALER.STATS.RESCHEDULE'),
    value: statusCount('reschedule_requested'),
    accentClass: 'text-n-amber-11',
    dotClass: 'bg-n-amber-9',
  },
  {
    key: 'busy_no_answer',
    label: t('TELEPHONY_SETTINGS.AUTODIALER.STATS.BUSY_NO_ANSWER'),
    value: statusCount('busy') + statusCount('no_answer'),
    accentClass: 'text-n-ruby-11',
    dotClass: 'bg-n-ruby-9',
  },
  {
    key: 'skipped_quiet_hours',
    label: t('TELEPHONY_SETTINGS.AUTODIALER.STATS.SKIPPED_QUIET_HOURS'),
    value: statusCount('skipped_quiet_hours'),
    accentClass: 'text-n-blue-11',
    dotClass: 'bg-n-blue-9',
  },
]);

const statusBadgeClass = status => {
  switch (status) {
    case 'confirmed':
      return 'border-n-teal-6 bg-n-teal-3 text-n-teal-11';
    case 'reschedule_requested':
    case 'answered_no_dtmf':
    case 'skipped_quiet_hours':
      return 'border-n-amber-6 bg-n-amber-3 text-n-amber-11';
    case 'busy':
    case 'no_answer':
    case 'network_error':
    case 'capacity_rejected':
    case 'dispatch_unknown':
      return 'border-n-ruby-6 bg-n-ruby-3 text-n-ruby-11';
    case 'queued':
    case 'dialing':
    case 'answered':
      return 'border-n-blue-6 bg-n-blue-3 text-n-blue-11';
    default:
      return 'border-n-weak bg-n-alpha-2 text-n-slate-11';
  }
};

let requestSeq = 0;
let activeAbortController = null;
let loadMoreAbortController = null;

const isCanceledError = error =>
  error?.name === 'CanceledError' ||
  error?.code === 'ERR_CANCELED' ||
  error?.name === 'AbortError';

const cancelPendingRequests = () => {
  if (activeAbortController) {
    activeAbortController.abort();
    activeAbortController = null;
  }
  if (loadMoreAbortController) {
    loadMoreAbortController.abort();
    loadMoreAbortController = null;
  }
};

const statusLabel = status => {
  const key = `TELEPHONY_SETTINGS.AUTODIALER.ATTEMPT_STATUS.${String(status || '').toUpperCase()}`;
  // eslint-disable-next-line @intlify/vue-i18n/no-dynamic-keys
  return t(key);
};

const reasonLabel = attempt => {
  const rawReason = String(attempt?.reason || '').trim();
  if (rawReason) {
    const key = `TELEPHONY_SETTINGS.AUTODIALER.ATTEMPT_REASON.${rawReason.toUpperCase()}`;
    if (typeof te === 'function') {
      if (te(key)) {
        // eslint-disable-next-line @intlify/vue-i18n/no-dynamic-keys
        return t(key);
      }
      return rawReason;
    }
    if (ATTEMPT_REASONS.includes(rawReason)) {
      // eslint-disable-next-line @intlify/vue-i18n/no-dynamic-keys
      return t(key);
    }
    return rawReason;
  }
  return attempt?.sip_reason || '';
};

const formatAttemptTime = isoValue =>
  formatAlmatyDateTime(isoValue, locale?.value);

const loadAll = async () => {
  cancelPendingRequests();
  requestSeq += 1;
  const seq = requestSeq;
  const controller = new AbortController();
  activeAbortController = controller;
  isLoading.value = true;
  isLoadingMore.value = false;
  loadError.value = '';
  try {
    const [statsRes, attemptsRes] = await Promise.all([
      AutodialerAPI.getStats(
        { days: selectedDays.value },
        { signal: controller.signal }
      ),
      AutodialerAPI.getAttempts(
        {
          days: selectedDays.value,
          limit: DEFAULT_ATTEMPTS_LIMIT,
          status: selectedStatus.value,
        },
        { signal: controller.signal }
      ),
    ]);
    if (seq !== requestSeq) return;
    stats.value = statsRes || { total: 0, by_status: {} };
    attempts.value = attemptsRes?.payload || [];
    nextBeforeId.value = attemptsRes?.meta?.next_before_id ?? null;
  } catch (error) {
    if (seq !== requestSeq || isCanceledError(error)) return;
    loadError.value =
      error?.response?.data?.error ||
      t('TELEPHONY_SETTINGS.AUTODIALER.ATTEMPTS.LOAD_ERROR');
  } finally {
    if (seq === requestSeq) {
      if (activeAbortController === controller) {
        activeAbortController = null;
      }
      isLoading.value = false;
    }
  }
};

const loadAttemptsOnly = async () => {
  cancelPendingRequests();
  requestSeq += 1;
  const seq = requestSeq;
  const controller = new AbortController();
  activeAbortController = controller;
  isLoading.value = true;
  isLoadingMore.value = false;
  loadError.value = '';
  try {
    const attemptsRes = await AutodialerAPI.getAttempts(
      {
        days: selectedDays.value,
        limit: DEFAULT_ATTEMPTS_LIMIT,
        status: selectedStatus.value,
      },
      { signal: controller.signal }
    );
    if (seq !== requestSeq) return;
    attempts.value = attemptsRes?.payload || [];
    nextBeforeId.value = attemptsRes?.meta?.next_before_id ?? null;
  } catch (error) {
    if (seq !== requestSeq || isCanceledError(error)) return;
    loadError.value =
      error?.response?.data?.error ||
      t('TELEPHONY_SETTINGS.AUTODIALER.ATTEMPTS.LOAD_ERROR');
  } finally {
    if (seq === requestSeq) {
      if (activeAbortController === controller) {
        activeAbortController = null;
      }
      isLoading.value = false;
    }
  }
};

const loadMore = async () => {
  if (!nextBeforeId.value || isLoadingMore.value || isLoading.value) return;
  const seq = requestSeq;
  if (loadMoreAbortController) {
    loadMoreAbortController.abort();
  }
  const controller = new AbortController();
  loadMoreAbortController = controller;
  isLoadingMore.value = true;
  loadError.value = '';
  try {
    const attemptsRes = await AutodialerAPI.getAttempts(
      {
        days: selectedDays.value,
        limit: DEFAULT_ATTEMPTS_LIMIT,
        status: selectedStatus.value,
        beforeId: nextBeforeId.value,
      },
      { signal: controller.signal }
    );
    if (seq !== requestSeq) return;
    const nextRows = attemptsRes?.payload || [];
    attempts.value = [...attempts.value, ...nextRows];
    nextBeforeId.value = attemptsRes?.meta?.next_before_id ?? null;
  } catch (error) {
    if (seq !== requestSeq || isCanceledError(error)) return;
    loadError.value =
      error?.response?.data?.error ||
      t('TELEPHONY_SETTINGS.AUTODIALER.ATTEMPTS.LOAD_ERROR');
  } finally {
    if (seq === requestSeq) {
      if (loadMoreAbortController === controller) {
        loadMoreAbortController = null;
      }
      isLoadingMore.value = false;
    }
  }
};

const selectPeriod = days => {
  if (selectedDays.value === days) return;
  selectedDays.value = days;
  loadAll();
};

const onStatusFilterChange = event => {
  selectedStatus.value = event.target.value;
  loadAttemptsOnly();
};

onMounted(() => {
  loadAll();
});

onBeforeUnmount(() => {
  requestSeq += 1;
  cancelPendingRequests();
});
</script>

<template>
  <section
    data-testid="autodialer-attempts-panel"
    class="flex flex-col gap-6 rounded-2xl border border-n-weak bg-n-solid-1 p-4 sm:p-6"
  >
    <div
      class="flex flex-col gap-3 border-b border-n-weak pb-4 sm:flex-row sm:items-center sm:justify-between"
    >
      <div class="flex flex-col gap-1 min-w-0">
        <h2 class="m-0 text-base font-semibold tracking-tight text-n-slate-12">
          {{ t('TELEPHONY_SETTINGS.AUTODIALER.ATTEMPTS.TITLE') }}
        </h2>
        <p class="m-0 text-sm text-n-slate-11">
          {{ t('TELEPHONY_SETTINGS.AUTODIALER.ATTEMPTS.SUBTITLE') }}
        </p>
      </div>

      <div class="flex flex-wrap items-center gap-2">
        <div
          class="inline-flex rounded-lg border border-n-weak bg-n-alpha-1 p-0.5"
          role="group"
          :aria-label="t('TELEPHONY_SETTINGS.AUTODIALER.STATS.PERIOD_LABEL')"
        >
          <button
            v-for="days in STATS_PERIOD_OPTIONS"
            :key="days"
            type="button"
            :aria-pressed="selectedDays === days"
            :data-testid="`autodialer-period-${days}`"
            class="rounded-md px-2.5 py-1 text-xs font-medium tabular-nums transition-all duration-150 ease-out active:scale-[0.97]"
            :class="
              selectedDays === days
                ? 'bg-n-solid-2 text-n-slate-12 shadow-sm'
                : 'text-n-slate-11 hover:text-n-slate-12'
            "
            @click="selectPeriod(days)"
          >
            {{ t('TELEPHONY_SETTINGS.AUTODIALER.STATS.DAYS_SHORT', { days }) }}
          </button>
        </div>

        <Button
          type="button"
          sm
          faded
          slate
          icon="i-lucide-refresh-cw"
          :is-loading="isLoading"
          data-testid="autodialer-attempts-refresh"
          :aria-label="t('TELEPHONY_SETTINGS.AUTODIALER.ATTEMPTS.REFRESH')"
          @click="loadAll"
        />
      </div>
    </div>

    <div
      data-testid="autodialer-kpi-grid"
      class="grid grid-cols-2 gap-3 sm:grid-cols-3 lg:grid-cols-5"
    >
      <div
        v-for="card in kpiCards"
        :key="card.key"
        :data-testid="`autodialer-kpi-${card.key}`"
        class="flex min-w-0 flex-col gap-2 rounded-xl border border-n-weak bg-n-background p-3.5"
      >
        <div class="flex items-center gap-1.5 min-w-0">
          <span class="size-2 shrink-0 rounded-full" :class="card.dotClass" />
          <span class="truncate text-xs text-n-slate-11">
            {{ card.label }}
          </span>
        </div>
        <span
          class="text-2xl font-semibold leading-none tracking-tight tabular-nums"
          :class="card.accentClass"
        >
          {{ card.value }}
        </span>
      </div>
    </div>

    <div
      class="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between"
    >
      <div class="flex items-center gap-2">
        <label
          for="autodialer-status-filter"
          class="text-xs font-medium text-n-slate-11 shrink-0"
        >
          {{ t('TELEPHONY_SETTINGS.AUTODIALER.ATTEMPTS.STATUS_FILTER_LABEL') }}
        </label>
        <select
          id="autodialer-status-filter"
          :value="selectedStatus"
          data-testid="autodialer-status-filter"
          class="h-9 min-w-0 flex-1 rounded-lg border border-n-weak bg-n-background px-3 text-sm text-n-slate-12 transition-colors duration-150 ease-out focus:border-n-brand focus:outline-none sm:w-56 sm:flex-none"
          @change="onStatusFilterChange"
        >
          <option value="">
            {{ t('TELEPHONY_SETTINGS.AUTODIALER.ATTEMPTS.ALL_STATUSES') }}
          </option>
          <option
            v-for="status in ATTEMPT_STATUSES"
            :key="status"
            :value="status"
          >
            {{ statusLabel(status) }}
          </option>
        </select>
      </div>
    </div>

    <div
      v-if="loadError"
      data-testid="autodialer-attempts-error"
      class="rounded-lg border border-n-ruby-6 bg-n-ruby-3 px-3.5 py-2.5 text-sm text-n-ruby-11"
      role="alert"
    >
      {{ loadError }}
    </div>

    <div
      v-else-if="isLoading && !attempts.length"
      data-testid="autodialer-attempts-loading"
      class="rounded-xl border border-n-weak bg-n-alpha-1 px-4 py-8 text-center text-sm text-n-slate-11"
    >
      {{ t('TELEPHONY_SETTINGS.AUTODIALER.ATTEMPTS.LOADING') }}
    </div>

    <div
      v-else-if="!attempts.length"
      data-testid="autodialer-attempts-empty"
      class="rounded-xl border border-dashed border-n-weak bg-n-alpha-1 px-4 py-8 text-center text-sm text-n-slate-11"
    >
      {{ t('TELEPHONY_SETTINGS.AUTODIALER.ATTEMPTS.EMPTY') }}
    </div>

    <template v-else>
      <div
        class="hidden overflow-x-auto rounded-xl border border-n-weak md:block"
      >
        <table class="w-full border-collapse text-left text-sm">
          <thead>
            <tr
              class="border-b border-n-weak bg-n-alpha-1 text-xs font-medium text-n-slate-11"
            >
              <th class="px-3.5 py-2.5">
                {{ t('TELEPHONY_SETTINGS.AUTODIALER.ATTEMPTS.COL_ATTEMPT') }}
              </th>
              <th class="px-3.5 py-2.5">
                {{ t('TELEPHONY_SETTINGS.AUTODIALER.ATTEMPTS.COL_STATUS') }}
              </th>
              <th class="px-3.5 py-2.5">
                {{ t('TELEPHONY_SETTINGS.AUTODIALER.ATTEMPTS.COL_LANGUAGE') }}
              </th>
              <th class="px-3.5 py-2.5">
                {{ t('TELEPHONY_SETTINGS.AUTODIALER.ATTEMPTS.COL_ENTITIES') }}
              </th>
              <th class="px-3.5 py-2.5">
                {{ t('TELEPHONY_SETTINGS.AUTODIALER.ATTEMPTS.COL_TIME') }}
              </th>
            </tr>
          </thead>
          <tbody class="divide-y divide-n-weak">
            <tr
              v-for="attempt in attempts"
              :key="attempt.id"
              data-testid="autodialer-attempt-row"
              class="bg-n-background transition-colors duration-100 hover:bg-n-alpha-1"
            >
              <td
                class="whitespace-nowrap px-3.5 py-3 font-mono text-xs tabular-nums text-n-slate-12"
              >
                <span class="font-medium">#{{ attempt.id }}</span>
                <span class="ml-2 text-n-slate-10">
                  {{
                    t('TELEPHONY_SETTINGS.AUTODIALER.ATTEMPTS.TRY_NUMBER', {
                      number: attempt.attempt_number,
                    })
                  }}
                </span>
              </td>
              <td class="px-3.5 py-3">
                <div class="flex flex-wrap items-center gap-1.5">
                  <span
                    class="inline-flex items-center rounded-full border px-2 py-0.5 text-xs font-medium"
                    :class="statusBadgeClass(attempt.status)"
                  >
                    {{ statusLabel(attempt.status) }}
                  </span>
                  <span
                    v-if="attempt.dtmf_digit"
                    class="inline-flex items-center rounded border border-n-weak bg-n-alpha-2 px-1.5 py-0.5 font-mono text-[11px] tabular-nums text-n-slate-12"
                  >
                    {{
                      t('TELEPHONY_SETTINGS.AUTODIALER.ATTEMPTS.DTMF_KEY', {
                        digit: attempt.dtmf_digit,
                      })
                    }}
                  </span>
                </div>
                <p
                  v-if="attempt.reason || attempt.sip_reason"
                  class="m-0 mt-1 text-xs text-n-slate-10"
                >
                  {{ reasonLabel(attempt) }}
                </p>
              </td>
              <td class="whitespace-nowrap px-3.5 py-3">
                <span
                  v-if="attempt.language"
                  class="inline-flex rounded bg-n-alpha-2 px-2 py-0.5 text-xs font-medium uppercase text-n-slate-12"
                >
                  {{ attempt.language }}
                </span>
                <span v-else class="text-xs text-n-slate-10">—</span>
              </td>
              <td
                class="whitespace-nowrap px-3.5 py-3 text-xs tabular-nums text-n-slate-11"
              >
                <div>
                  {{
                    t('TELEPHONY_SETTINGS.AUTODIALER.ATTEMPTS.VISIT_REF', {
                      id: attempt.appointment_id,
                    })
                  }}
                </div>
                <div v-if="attempt.contact_id" class="text-n-slate-10">
                  {{
                    t('TELEPHONY_SETTINGS.AUTODIALER.ATTEMPTS.CONTACT_REF', {
                      id: attempt.contact_id,
                    })
                  }}
                </div>
              </td>
              <td
                class="whitespace-nowrap px-3.5 py-3 text-xs tabular-nums text-n-slate-11"
              >
                <div>{{ formatAttemptTime(attempt.scheduled_at) }}</div>
                <div v-if="attempt.completed_at" class="text-n-slate-10">
                  {{
                    t('TELEPHONY_SETTINGS.AUTODIALER.ATTEMPTS.COMPLETED_AT', {
                      time: formatAttemptTime(attempt.completed_at),
                    })
                  }}
                </div>
              </td>
            </tr>
          </tbody>
        </table>
      </div>

      <div class="flex flex-col gap-3 md:hidden">
        <article
          v-for="attempt in attempts"
          :key="`mobile-${attempt.id}`"
          data-testid="autodialer-attempt-card"
          class="flex flex-col gap-2.5 rounded-xl border border-n-weak bg-n-background p-3.5"
        >
          <div class="flex flex-wrap items-center justify-between gap-2">
            <span
              class="font-mono text-xs font-medium tabular-nums text-n-slate-12"
            >
              #{{ attempt.id }} ·
              {{
                t('TELEPHONY_SETTINGS.AUTODIALER.ATTEMPTS.TRY_NUMBER', {
                  number: attempt.attempt_number,
                })
              }}
            </span>
            <span
              class="inline-flex items-center rounded-full border px-2 py-0.5 text-xs font-medium"
              :class="statusBadgeClass(attempt.status)"
            >
              {{ statusLabel(attempt.status) }}
            </span>
          </div>
          <div
            class="flex flex-wrap items-center gap-x-3 gap-y-1 text-xs tabular-nums text-n-slate-11"
          >
            <span>
              {{
                t('TELEPHONY_SETTINGS.AUTODIALER.ATTEMPTS.VISIT_REF', {
                  id: attempt.appointment_id,
                })
              }}
            </span>
            <span
              v-if="attempt.language"
              class="uppercase font-medium text-n-slate-12"
            >
              {{ attempt.language }}
            </span>
            <span v-if="attempt.dtmf_digit" class="font-mono text-n-slate-12">
              {{
                t('TELEPHONY_SETTINGS.AUTODIALER.ATTEMPTS.DTMF_KEY', {
                  digit: attempt.dtmf_digit,
                })
              }}
            </span>
            <span>{{ formatAttemptTime(attempt.scheduled_at) }}</span>
          </div>
          <p
            v-if="attempt.reason || attempt.sip_reason"
            class="m-0 text-xs text-n-slate-10"
          >
            {{ reasonLabel(attempt) }}
          </p>
        </article>
      </div>

      <div v-if="nextBeforeId !== null" class="flex justify-center pt-1">
        <Button
          type="button"
          sm
          faded
          slate
          :is-loading="isLoadingMore"
          data-testid="autodialer-attempts-load-more"
          class="transition-transform duration-150 ease-out active:scale-[0.97]"
          :label="t('TELEPHONY_SETTINGS.AUTODIALER.ATTEMPTS.LOAD_MORE')"
          @click="loadMore"
        />
      </div>
    </template>
  </section>
</template>

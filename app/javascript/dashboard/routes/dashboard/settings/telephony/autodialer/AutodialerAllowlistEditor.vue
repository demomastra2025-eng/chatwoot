<script setup>
import { computed, ref } from 'vue';
import { useI18n } from 'vue-i18n';
import Button from 'dashboard/components-next/button/Button.vue';
import { E164_PATTERN, MAX_ALLOWLIST_SIZE } from './constants';

const props = defineProps({
  modelValue: {
    type: Array,
    default: () => [],
  },
  disabled: {
    type: Boolean,
    default: false,
  },
  errorMessage: {
    type: String,
    default: '',
  },
});

const emit = defineEmits(['update:modelValue']);

const { t } = useI18n();
const draftNumber = ref('');
const inputError = ref('');

const count = computed(() => props.modelValue.length);
const isAtLimit = computed(() => count.value >= MAX_ALLOWLIST_SIZE);

const addNumbers = () => {
  inputError.value = '';
  const raw = draftNumber.value.trim();
  if (!raw) return;

  const candidates = raw
    .split(/[\s,;]+/)
    .map(item => item.trim())
    .filter(Boolean);

  if (!candidates.length) return;

  const invalid = candidates.find(item => !E164_PATTERN.test(item));
  if (invalid) {
    inputError.value = t(
      'TELEPHONY_SETTINGS.AUTODIALER.ALLOWLIST.INVALID_FORMAT',
      { number: invalid }
    );
    return;
  }

  const next = [...props.modelValue];
  let added = 0;

  for (let i = 0; i < candidates.length; i += 1) {
    const number = candidates[i];
    if (!next.includes(number)) {
      if (next.length >= MAX_ALLOWLIST_SIZE) {
        inputError.value = t(
          'TELEPHONY_SETTINGS.AUTODIALER.ALLOWLIST.LIMIT_EXCEEDED',
          { max: MAX_ALLOWLIST_SIZE }
        );
        break;
      }
      next.push(number);
      added += 1;
    }
  }

  if (added === 0 && !inputError.value) {
    inputError.value = t('TELEPHONY_SETTINGS.AUTODIALER.ALLOWLIST.DUPLICATE');
    return;
  }

  if (added > 0) {
    emit('update:modelValue', next);
    draftNumber.value = '';
  }
};

const removeNumber = number => {
  inputError.value = '';
  emit(
    'update:modelValue',
    props.modelValue.filter(item => item !== number)
  );
};
</script>

<template>
  <div class="flex flex-col gap-3" data-testid="autodialer-allowlist-editor">
    <div class="flex flex-wrap items-center justify-between gap-2">
      <div class="flex flex-col gap-1 min-w-0">
        <label
          for="autodialer-allowlist-input"
          class="text-sm font-medium text-n-slate-12"
        >
          {{ t('TELEPHONY_SETTINGS.AUTODIALER.ALLOWLIST.TITLE') }}
        </label>
        <p class="m-0 text-xs text-n-slate-11">
          {{ t('TELEPHONY_SETTINGS.AUTODIALER.ALLOWLIST.HINT') }}
        </p>
      </div>
      <span
        data-testid="autodialer-allowlist-counter"
        class="inline-flex items-center rounded-full border border-n-weak bg-n-alpha-1 px-2.5 py-0.5 text-xs font-medium tabular-nums text-n-slate-11"
      >
        {{
          t('TELEPHONY_SETTINGS.AUTODIALER.ALLOWLIST.COUNT', {
            count,
            max: MAX_ALLOWLIST_SIZE,
          })
        }}
      </span>
    </div>

    <div class="flex flex-col gap-2 sm:flex-row sm:items-center">
      <input
        id="autodialer-allowlist-input"
        v-model="draftNumber"
        type="tel"
        inputmode="tel"
        autocomplete="off"
        data-testid="autodialer-allowlist-input"
        :disabled="disabled || isAtLimit"
        :placeholder="t('TELEPHONY_SETTINGS.AUTODIALER.ALLOWLIST.PLACEHOLDER')"
        class="h-10 min-w-0 flex-1 rounded-lg border bg-n-background px-3 font-mono text-sm tabular-nums text-n-slate-12 placeholder:text-n-slate-10 transition-colors duration-150 ease-out focus:border-n-brand focus:outline-none disabled:cursor-not-allowed disabled:opacity-60"
        :class="
          inputError || errorMessage ? 'border-n-ruby-8' : 'border-n-weak'
        "
        @keydown.enter.prevent="addNumbers"
      />
      <Button
        type="button"
        sm
        faded
        slate
        icon="i-lucide-plus"
        data-testid="autodialer-allowlist-add"
        class="h-10 shrink-0 transition-transform duration-150 ease-out active:scale-[0.97]"
        :disabled="disabled || isAtLimit || !draftNumber.trim()"
        :label="t('TELEPHONY_SETTINGS.AUTODIALER.ALLOWLIST.ADD_BUTTON')"
        @click="addNumbers"
      />
    </div>

    <p
      v-if="inputError || errorMessage"
      data-testid="autodialer-allowlist-error"
      class="m-0 text-xs text-n-ruby-11"
      role="alert"
    >
      {{ inputError || errorMessage }}
    </p>

    <div
      v-if="modelValue.length"
      data-testid="autodialer-allowlist-list"
      class="flex flex-wrap gap-2 pt-1"
    >
      <span
        v-for="number in modelValue"
        :key="number"
        data-testid="autodialer-allowlist-chip"
        class="inline-flex max-w-full items-center gap-1.5 rounded-lg border border-n-weak bg-n-solid-2 px-2.5 py-1 font-mono text-xs tabular-nums text-n-slate-12"
      >
        <span class="truncate">{{ number }}</span>
        <button
          type="button"
          :disabled="disabled"
          :aria-label="
            t('TELEPHONY_SETTINGS.AUTODIALER.ALLOWLIST.REMOVE_ARIA', { number })
          "
          data-testid="autodialer-allowlist-remove"
          class="inline-flex size-4 shrink-0 items-center justify-center rounded text-n-slate-10 transition-colors duration-150 ease-out hover:bg-n-ruby-3 hover:text-n-ruby-11 disabled:opacity-50"
          @click="removeNumber(number)"
        >
          <span class="i-lucide-x size-3" />
        </button>
      </span>
    </div>

    <p
      v-else
      data-testid="autodialer-allowlist-empty"
      class="m-0 rounded-lg border border-dashed border-n-weak bg-n-alpha-1 px-3 py-2 text-xs text-n-slate-11"
    >
      {{ t('TELEPHONY_SETTINGS.AUTODIALER.ALLOWLIST.EMPTY_HINT') }}
    </p>
  </div>
</template>

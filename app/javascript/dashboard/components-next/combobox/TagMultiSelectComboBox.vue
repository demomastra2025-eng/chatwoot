<script setup>
import { ref, computed, watch, nextTick, useAttrs } from 'vue';
import { OnClickOutside } from '@vueuse/components';
import { useEventListener } from '@vueuse/core';
import { useI18n } from 'vue-i18n';

import Avatar from 'dashboard/components-next/avatar/Avatar.vue';
import ComboBoxDropdown from 'dashboard/components-next/combobox/ComboBoxDropdown.vue';
import { hasBlockingModalDialog } from 'dashboard/components-next/ds/overlayLayer';
import { normalizeComboboxSearchText } from 'dashboard/components-next/combobox/search';

const props = defineProps({
  options: {
    type: Array,
    required: true,
    validator: value =>
      value.every(option => 'value' in option && 'label' in option),
  },
  placeholder: {
    type: String,
    default: '',
  },
  modelValue: {
    type: Array,
    default: () => [],
  },
  disabled: {
    type: Boolean,
    default: false,
  },
  searchPlaceholder: {
    type: String,
    default: '',
  },
  emptyState: {
    type: String,
    default: '',
  },
  createOptionLabel: {
    type: String,
    default: '',
  },
  message: {
    type: String,
    default: '',
  },
  hasError: {
    type: Boolean,
    default: false,
  },
  id: {
    type: String,
    default: '',
  },
  useApiResults: {
    type: Boolean,
    default: false,
  },
  wrapLabels: {
    type: Boolean,
    default: false,
  },
  clampSelectedLabels: {
    type: Boolean,
    default: false,
  },
  showSelectedLabelPreview: {
    type: Boolean,
    default: false,
  },
  dropdownPlacement: {
    type: String,
    default: 'bottom',
    validator: value => ['auto', 'bottom', 'top'].includes(value),
  },
});

const emit = defineEmits(['create', 'open', 'search', 'update:modelValue']);

const { t } = useI18n();
const attrs = useAttrs();

defineOptions({
  inheritAttrs: false,
});

const selectedValues = ref([...props.modelValue]);
const open = ref(false);
const search = ref('');
const dropdownRef = ref(null);
const comboboxRef = ref(null);
const triggerRef = ref(null);
const dropdownStyle = ref({});
const teleportTarget = ref('body');

const resolveTeleportTarget = () => {
  const dialogElement = comboboxRef.value?.closest(
    'dialog[open], [data-legacy-modal]'
  );
  teleportTarget.value = dialogElement || 'body';
};

const resolveDropdownPlacement = ({ availableAbove, availableBelow }) => {
  if (props.dropdownPlacement !== 'auto') {
    return props.dropdownPlacement;
  }

  return availableAbove > availableBelow ? 'top' : 'bottom';
};

const updateDropdownPosition = () => {
  if (!open.value || !comboboxRef.value) return;

  const rect = comboboxRef.value.getBoundingClientRect();
  const viewportPadding = 8;
  const dropdownGap = 8;
  const width = Math.min(rect.width, window.innerWidth - viewportPadding * 2);
  const left = Math.min(
    Math.max(rect.left, viewportPadding),
    window.innerWidth - width - viewportPadding
  );
  const availableAbove = Math.max(rect.top - viewportPadding - dropdownGap, 0);
  const availableBelow = Math.max(
    window.innerHeight - rect.bottom - viewportPadding - dropdownGap,
    0
  );
  const placement = resolveDropdownPlacement({
    availableAbove,
    availableBelow,
  });
  const maxHeight = Math.max(
    Math.min(placement === 'top' ? availableAbove : availableBelow, 320),
    96
  );

  dropdownStyle.value = {
    bottom:
      placement === 'top'
        ? `${Math.round(window.innerHeight - rect.top + dropdownGap)}px`
        : 'auto',
    left: `${Math.round(left)}px`,
    maxHeight: `${Math.round(maxHeight)}px`,
    top:
      placement === 'bottom'
        ? `${Math.round(rect.bottom + dropdownGap)}px`
        : 'auto',
    width: `${Math.round(width)}px`,
  };
};

const filteredOptions = computed(() => {
  if (props.useApiResults && search.value) {
    return props.options;
  }

  const searchTerm = normalizeComboboxSearchText(search.value);
  return props.options.filter(option =>
    normalizeComboboxSearchText(option.label).includes(searchTerm)
  );
});

const selectPlaceholder = computed(() => {
  return props.placeholder || t('COMBOBOX.PLACEHOLDER');
});
const triggerId = computed(() => props.id || attrs.id || undefined);
const rootAttrs = computed(() => {
  const forwardedAttrs = { ...attrs };
  delete forwardedAttrs.class;
  delete forwardedAttrs.style;
  delete forwardedAttrs.id;
  return forwardedAttrs;
});

const selectedTags = computed(() => {
  return selectedValues.value.map(value => {
    const option = props.options.find(opt => opt.value === value);
    return option || { value, label: value };
  });
});
const selectedLabelPreview = computed(() => {
  if (!props.showSelectedLabelPreview) return '';

  return selectedValues.value
    .map(value => props.options.find(option => option.value === value)?.label)
    .filter(Boolean)
    .join('\n');
});

const toggleOption = option => {
  const index = selectedValues.value.indexOf(option.value);
  if (index === -1) {
    selectedValues.value.push(option.value);
  } else {
    selectedValues.value.splice(index, 1);
  }
  emit('update:modelValue', selectedValues.value);
};

const removeTag = async value => {
  if (props.disabled) return;
  const index = selectedValues.value.indexOf(value);
  if (index !== -1) {
    selectedValues.value.splice(index, 1);
    emit('update:modelValue', [...selectedValues.value]);
    await nextTick();
    const remaining = comboboxRef.value.querySelectorAll('[data-tag-remove]');
    const nextControl = remaining[Math.min(index, remaining.length - 1)];
    (nextControl || triggerRef.value)?.focus();
  }
};

const createOption = value => {
  open.value = false;
  search.value = '';
  emit('create', value);
};

const toggleDropdown = () => {
  if (props.disabled) return;
  open.value = !open.value;
  if (open.value) {
    emit('open');
    resolveTeleportTarget();
    search.value = '';
    nextTick(() => {
      updateDropdownPosition();
      dropdownRef.value?.focus();
    });
  }
};

watch(
  () => props.modelValue,
  newValue => {
    selectedValues.value = [...newValue];
  }
);

watch(
  () => props.options,
  () => {
    if (!open.value) return;
    nextTick(() => updateDropdownPosition());
  },
  { deep: true }
);

const handleEscape = event => {
  if (!open.value || event.key !== 'Escape' || event.defaultPrevented) return;
  if (hasBlockingModalDialog(comboboxRef.value)) return;
  const activeElement = document.activeElement;
  const shouldRestoreTriggerFocus =
    Boolean(dropdownRef.value?.contains?.(activeElement)) ||
    !activeElement ||
    activeElement === document.body;
  open.value = false;
  search.value = '';
  event.preventDefault();
  event.stopPropagation();
  event.stopImmediatePropagation();
  if (shouldRestoreTriggerFocus) {
    triggerRef.value?.focus?.();
  }
};

useEventListener(window, 'keydown', handleEscape, { capture: true });
useEventListener(window, 'resize', updateDropdownPosition);
useEventListener(window, 'scroll', updateDropdownPosition, {
  capture: true,
  passive: true,
});

defineExpose({
  toggleDropdown,
  open,
  disabled: props.disabled,
});
</script>

<template>
  <div
    ref="comboboxRef"
    v-bind="rootAttrs"
    class="relative w-full min-w-0"
    :class="[
      attrs.class,
      {
        'cursor-not-allowed': disabled,
        'group/combobox': !disabled,
      },
    ]"
    :style="attrs.style"
  >
    <OnClickOutside
      :options="{ ignore: ['.dashboard-combobox-dropdown'] }"
      @trigger="open = false"
    >
      <div
        class="relative flex flex-wrap w-full gap-2 px-2 py-2.5 border rounded-lg cursor-pointer bg-n-alpha-black2 min-h-[42px] transition-all duration-500 ease-in-out"
        :class="{
          'border-n-ruby-8': hasError,
          'border-n-weak dark:border-n-weak hover:border-n-slate-6 dark:hover:border-n-slate-6':
            !hasError && !open,
          'border-n-brand': open,
          'cursor-not-allowed pointer-events-none opacity-50': disabled,
        }"
      >
        <button
          :id="triggerId"
          ref="triggerRef"
          type="button"
          class="reset-base absolute inset-0 p-0 h-full w-full rounded-lg focus-visible:outline focus-visible:outline-2 focus-visible:outline-n-brand"
          :disabled="disabled"
          :aria-label="attrs['aria-label'] || selectPlaceholder"
          :aria-labelledby="attrs['aria-labelledby']"
          :aria-expanded="open"
          aria-haspopup="listbox"
          @click="toggleDropdown"
        />
        <div
          v-for="tag in selectedTags"
          :key="tag.value"
          class="relative flex items-center justify-center gap-1 rounded-lg bg-n-blue-5/70 px-2 py-0.5 outline outline-1 outline-n-blue-7/60"
          :class="wrapLabels ? 'max-w-full' : 'max-w-[75%]'"
          @click.stop
        >
          <Avatar
            v-if="tag.thumbnail"
            :name="tag.thumbnail.name || tag.label"
            :src="tag.thumbnail.src"
            :size="18"
            rounded-full
          />
          <span
            class="min-w-0 flex-grow text-sm text-n-blue-12"
            :class="[
              wrapLabels ? 'whitespace-normal break-words' : 'truncate',
              { 'line-clamp-2 leading-5': clampSelectedLabels },
            ]"
            :title="tag.label"
          >
            {{ tag.label }}
          </span>
          <a
            v-if="tag.href"
            class="inline-flex size-5 flex-shrink-0 items-center justify-center rounded-md text-n-blue-10 transition-colors hover:bg-n-blue-6/50 hover:text-n-blue-12"
            :href="tag.href"
            target="_blank"
            rel="noopener noreferrer"
            :aria-label="$t('COMBOBOX.OPEN_IN_NEW_TAB')"
            @click.stop
          >
            <span class="i-lucide-external-link size-3" aria-hidden="true" />
          </a>
          <button
            type="button"
            data-tag-remove
            class="reset-base flex size-3 p-0 flex-shrink-0 items-center justify-center cursor-pointer text-n-blue-10 hover:text-n-blue-12"
            :disabled="disabled"
            :aria-label="t('GENERAL.REMOVE_ITEM', { name: tag.label })"
            @click.stop="removeTag(tag.value)"
          >
            <span class="i-lucide-x size-3" aria-hidden="true" />
          </button>
        </div>
        <span
          v-if="selectedTags.length === 0"
          class="pointer-events-none relative flex items-center text-sm text-n-slate-10"
        >
          {{ selectPlaceholder }}
        </span>
      </div>

      <ComboBoxDropdown
        ref="dropdownRef"
        v-model:search-value="search"
        :teleport-target="teleportTarget"
        :open="open"
        :options="filteredOptions"
        :search-placeholder="searchPlaceholder"
        :empty-state="emptyState"
        :selected-label-preview="selectedLabelPreview"
        :create-option-label="createOptionLabel"
        multiple
        :selected-values="selectedValues"
        :dropdown-style="dropdownStyle"
        @create="createOption"
        @search="emit('search', $event)"
        @select="toggleOption"
      />

      <p
        v-if="message"
        class="mt-2 mb-0 text-xs truncate transition-all duration-500 ease-in-out"
        :class="{
          'text-n-ruby-9': hasError,
          'text-n-slate-11': !hasError,
        }"
      >
        {{ message }}
      </p>
    </OnClickOutside>
  </div>
</template>

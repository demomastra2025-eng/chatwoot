<script setup>
import { ref, computed, watch, nextTick, useSlots, useAttrs } from 'vue';
import { OnClickOutside } from '@vueuse/components';
import { useEventListener } from '@vueuse/core';
import { useI18n } from 'vue-i18n';

import Button from 'dashboard/components-next/button/Button.vue';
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
  remoteOptions: { type: Array, default: () => [] },
  localTitle: { type: String, default: '' },
  localLoading: { type: Boolean, default: false },
  remoteTitle: { type: String, default: '' },
  remoteStatus: { type: String, default: '' },
  remoteEmptyLabel: { type: String, default: '' },
  remoteRetryLabel: { type: String, default: '' },
  remoteNoPhoneLabel: { type: String, default: '' },
  remoteLoading: { type: Boolean, default: false },
  remoteError: { type: Boolean, default: false },
  remoteTruncated: { type: Boolean, default: false },
  remoteLoadingLabel: { type: String, default: '' },
  remoteErrorLabel: { type: String, default: '' },
  remoteTruncatedLabel: { type: String, default: '' },
  remotePhoneLabel: { type: String, default: '' },
  remoteHint: { type: String, default: '' },
  remoteBusyToken: { type: String, default: '' },
  placeholder: { type: String, default: '' },
  modelValue: { type: [String, Number], default: '' },
  disabled: { type: Boolean, default: false },
  searchPlaceholder: { type: String, default: '' },
  searchInTrigger: { type: Boolean, default: false },
  emptyState: { type: String, default: '' },
  createOptionLabel: { type: String, default: '' },
  showCreateAlways: { type: Boolean, default: false },
  message: { type: String, default: '' },
  hasError: { type: Boolean, default: false },
  useApiResults: { type: Boolean, default: false }, // useApiResults prop to determine if search is handled by API
  showOptionDescription: { type: Boolean, default: false },
  inputLike: { type: Boolean, default: false },
  inlineDropdown: { type: Boolean, default: false },
  id: { type: String, default: '' },
  dropdownPlacement: {
    type: String,
    default: 'bottom',
    validator: value => ['auto', 'bottom', 'top'].includes(value),
  },
  dropdownAlign: {
    type: String,
    default: 'start',
    validator: value => ['start', 'end'].includes(value),
  },
  dropdownMinWidth: { type: Number, default: 0 },
  triggerIcon: { type: String, default: '' },
  wrapLabel: { type: Boolean, default: false },
  clampSelectedLabel: { type: Boolean, default: false },
  hideSelectedCheck: { type: Boolean, default: false },
  size: {
    type: String,
    default: 'md',
    validator: value => ['sm', 'md'].includes(value),
  },
});

const emit = defineEmits([
  'create',
  'open',
  'close',
  'selectRemote',
  'retryRemote',
  'update:modelValue',
  'search',
]);

const { t } = useI18n();
const slots = useSlots();
const attrs = useAttrs();

defineOptions({
  inheritAttrs: false,
});

const selectedValue = ref(props.modelValue);
const open = ref(false);
const search = ref('');
const dropdownRef = ref(null);
const triggerSearchInputRef = ref(null);
const triggerButtonRef = ref(null);
const comboboxRef = ref(null);
const dropdownStyle = ref({});
const teleportTarget = ref('body');

const resolveTeleportTarget = () => {
  const dialogElement = comboboxRef.value?.closest(
    'dialog[open], [data-legacy-modal]'
  );
  teleportTarget.value = dialogElement || 'body';
};

const DROPDOWN_MAX_HEIGHT = 320;

// Flip upward only when the content does not fit below and the space above is
// larger. A fixed 180px threshold kept short lists squeezed under the search
// field near the bottom edge of a modal.
const resolveDropdownPlacement = ({
  availableAbove,
  availableBelow,
  neededHeight,
}) => {
  if (props.dropdownPlacement !== 'auto') {
    if (
      props.dropdownPlacement === 'bottom' &&
      availableBelow < neededHeight &&
      availableAbove > availableBelow
    ) {
      return 'top';
    }
    return props.dropdownPlacement;
  }

  return availableAbove > availableBelow ? 'top' : 'bottom';
};

const updateDropdownPosition = () => {
  if (props.inlineDropdown || !open.value || !comboboxRef.value) return;

  const rect = comboboxRef.value.getBoundingClientRect();
  const viewportPadding = 8;
  const dropdownGap = 8;
  const requestedWidth = Math.max(rect.width, props.dropdownMinWidth);
  const width = Math.min(
    requestedWidth,
    window.innerWidth - viewportPadding * 2
  );
  const preferredLeft =
    props.dropdownAlign === 'end' ? rect.right - width : rect.left;
  const left = Math.min(
    Math.max(preferredLeft, viewportPadding),
    window.innerWidth - width - viewportPadding
  );
  const availableAbove = Math.max(rect.top - viewportPadding - dropdownGap, 0);
  const availableBelow = Math.max(
    window.innerHeight - rect.bottom - viewportPadding - dropdownGap,
    0
  );
  const neededHeight = Math.min(
    dropdownRef.value?.contentHeight?.() || 180,
    DROPDOWN_MAX_HEIGHT
  );
  const placement = resolveDropdownPlacement({
    availableAbove,
    availableBelow,
    neededHeight,
  });
  const maxHeight = Math.max(
    Math.min(
      placement === 'top' ? availableAbove : availableBelow,
      DROPDOWN_MAX_HEIGHT
    ),
    96
  );

  dropdownStyle.value = {
    bottom:
      placement === 'top'
        ? `${Math.round(window.innerHeight - rect.top + dropdownGap)}px`
        : 'auto',
    left: `${Math.round(left)}px`,
    maxHeight: `${Math.round(maxHeight)}px`,
    '--combobox-dropdown-max-height': `${Math.round(maxHeight)}px`,
    top:
      placement === 'bottom'
        ? `${Math.round(rect.bottom + dropdownGap)}px`
        : 'auto',
    width: `${Math.round(width)}px`,
  };
};

const filteredOptions = computed(() => {
  // For API search, don't filter options locally
  if (props.useApiResults && search.value) {
    return props.options;
  }

  // For local search, filter options based on search term
  const searchTerm = normalizeComboboxSearchText(search.value);
  return props.options.filter(option =>
    normalizeComboboxSearchText(option.label).includes(searchTerm)
  );
});
const selectPlaceholder = computed(() => {
  return props.placeholder || t('COMBOBOX.PLACEHOLDER');
});
const selectedOption = computed(() =>
  props.options.find(option => option.value === selectedValue.value)
);
const selectedLabel = computed(() => {
  return selectedOption.value?.label ?? selectPlaceholder.value;
});
const selectedLabelPreview = computed(() =>
  props.clampSelectedLabel && selectedOption.value ? selectedLabel.value : ''
);
const triggerSearchValue = computed(() => {
  if (!props.searchInTrigger) return '';
  if (open.value) return search.value;

  return selectedOption.value?.label || '';
});
const selectedIcon = computed(
  () => selectedOption.value?.icon || props.triggerIcon
);
const selectedIconClass = computed(
  () => selectedOption.value?.iconClass || 'text-n-slate-10'
);
const selectedLabelClass = computed(() => {
  if (!selectedOption.value) return 'text-n-slate-10';
  return selectedOption.value.labelClass || 'text-n-slate-12';
});
const isIconOnlyTrigger = computed(() => Boolean(props.triggerIcon));
const triggerId = computed(() => props.id || attrs.id || undefined);
const rootAttrs = computed(() => {
  const forwardedAttrs = { ...attrs };
  delete forwardedAttrs.class;
  delete forwardedAttrs.style;
  delete forwardedAttrs.id;
  return forwardedAttrs;
});
const triggerColor = computed(() => {
  if (props.hasError && !open.value) return 'ruby';
  if (props.inputLike) return 'slate';
  return open.value ? 'blue' : 'slate';
});

const hasAppendSlot = computed(() => !!slots.append);
const isSmallTrigger = computed(() => props.size === 'sm');

const triggerClass = computed(() => {
  const paddingYClass = isSmallTrigger.value ? '!py-1' : '!py-2.5';
  const isFlexibleHeight =
    props.wrapLabel ||
    props.clampSelectedLabel ||
    (props.showOptionDescription && selectedOption.value?.description);
  let inputLikeHeightClass = isSmallTrigger.value ? '!h-8' : '!h-10';
  if (isFlexibleHeight) {
    inputLikeHeightClass = isSmallTrigger.value
      ? '!h-auto min-h-8'
      : '!h-auto min-h-10';
  }

  return [
    'w-full !px-2 text-n-slate-12 font-normal focus:outline-n-brand',
    props.inputLike
      ? `${inputLikeHeightClass} !rounded-lg !bg-n-alpha-black2 ${paddingYClass} !outline-n-weak hover:!outline-n-slate-6 dark:hover:!outline-n-slate-6`
      : `${paddingYClass} group-hover/combobox:border-n-slate-6`,
    hasAppendSlot.value ? '!pr-[4.25rem]' : '!pr-2',
    {
      focused: open.value,
      '[&:not(.focused)]:dark:outline-n-weak [&:not(.focused)]:hover:enabled:outline-n-slate-6 [&:not(.focused)]:dark:hover:enabled:outline-n-slate-6':
        !props.hasError && !props.inputLike,
    },
  ];
});

const selectOption = option => {
  if (selectedValue.value === option.value) {
    selectedValue.value = '';
    emit('update:modelValue', '');
  } else {
    selectedValue.value = option.value;
    emit('update:modelValue', option.value);
  }
  open.value = false;
  search.value = '';
  emit('close');
};

const closeDropdown = () => {
  open.value = false;
  search.value = '';
  emit('close');
};

const createOption = value => {
  closeDropdown();
  emit('create', value);
};

const openDropdown = () => {
  if (props.disabled || open.value) return;

  open.value = true;
  emit('open');
  resolveTeleportTarget();
  search.value = props.searchInTrigger ? selectedOption.value?.label || '' : '';
  nextTick(() => {
    updateDropdownPosition();
    if (props.searchInTrigger) {
      triggerSearchInputRef.value?.select();
    } else {
      dropdownRef.value?.focus();
    }
  });
};

const onTriggerSearchInput = event => {
  search.value = event.target.value;
  emit('search', search.value);
};

const toggleDropdown = () => {
  if (open.value) {
    closeDropdown();
    return;
  }

  openDropdown();
};

defineExpose({ open: openDropdown, close: closeDropdown });

watch(
  () => props.modelValue,
  newValue => {
    selectedValue.value = newValue;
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

const focusTriggerButton = () => {
  const triggerEl =
    triggerButtonRef.value?.$el instanceof HTMLElement
      ? triggerButtonRef.value.$el
      : comboboxRef.value?.querySelector('button');
  triggerEl?.focus?.();
};

const handleEscape = event => {
  if (!open.value || event.key !== 'Escape' || event.defaultPrevented) return;
  if (hasBlockingModalDialog(comboboxRef.value)) return;
  const activeElement = document.activeElement;
  const shouldRestoreTriggerFocus =
    !props.searchInTrigger &&
    (Boolean(dropdownRef.value?.contains?.(activeElement)) ||
      !activeElement ||
      activeElement === document.body);
  closeDropdown();
  event.preventDefault();
  event.stopPropagation();
  event.stopImmediatePropagation();
  if (shouldRestoreTriggerFocus) {
    focusTriggerButton();
  }
};

useEventListener(window, 'keydown', handleEscape, { capture: true });
useEventListener(window, 'resize', updateDropdownPosition);
useEventListener(window, 'scroll', updateDropdownPosition, {
  capture: true,
  passive: true,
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
        'combobox-label-preview': clampSelectedLabel,
      },
    ]"
    :style="attrs.style"
    @click.prevent
  >
    <OnClickOutside
      :options="{ ignore: ['.dashboard-combobox-dropdown'] }"
      @trigger="closeDropdown"
    >
      <div class="relative">
        <div v-if="searchInTrigger" class="relative">
          <input
            :id="triggerId"
            ref="triggerSearchInputRef"
            :value="triggerSearchValue"
            type="text"
            autocomplete="off"
            role="combobox"
            aria-autocomplete="list"
            :aria-expanded="open"
            :aria-label="attrs['aria-label']"
            :placeholder="searchPlaceholder || selectPlaceholder"
            :disabled="disabled"
            class="reset-base h-10 w-full appearance-none rounded-lg border-none bg-n-alpha-black2 !pl-3 !pr-10 py-2.5 text-sm text-n-slate-12 outline outline-1 outline-n-weak placeholder:text-n-slate-10 hover:outline-n-slate-6 focus:outline-n-brand disabled:cursor-not-allowed disabled:opacity-60 rtl:!pl-10 rtl:!pr-3"
            :class="{
              '!outline-n-ruby-9': hasError && !open,
              'ltr:!pr-[4.25rem] rtl:!pl-[4.25rem]': hasAppendSlot,
            }"
            @click.stop
            @focus="openDropdown"
            @input="onTriggerSearchInput"
            @keydown.esc.stop.prevent="closeDropdown"
          />
          <span
            class="pointer-events-none absolute inset-y-0 right-3 my-auto inline-flex size-4 items-center justify-center text-n-slate-10 rtl:left-3 rtl:right-auto"
            :class="open ? 'i-lucide-chevron-up' : 'i-lucide-chevron-down'"
            aria-hidden="true"
          />
        </div>
        <Button
          v-else
          :id="triggerId"
          ref="triggerButtonRef"
          :aria-label="attrs['aria-label']"
          variant="outline"
          :color="triggerColor"
          :size="size"
          justify="start"
          :disabled="disabled"
          no-animation
          :class="triggerClass"
          @click="toggleDropdown"
        >
          <span
            class="relative flex min-w-0 flex-1 items-center gap-2 text-left"
            :class="[
              {
                'items-start':
                  showOptionDescription && selectedOption?.description,
              },
              isIconOnlyTrigger ? 'justify-center' : 'justify-start',
            ]"
          >
            <Avatar
              v-if="selectedOption?.thumbnail"
              :name="selectedOption.thumbnail.name || selectedLabel"
              :src="selectedOption.thumbnail.src"
              :size="18"
              rounded-full
            />
            <span
              v-else-if="selectedOption?.stageColor"
              class="h-5 w-1 shrink-0 rounded-full"
              :style="{ backgroundColor: selectedOption.stageColor }"
              aria-hidden="true"
            />
            <span
              v-if="selectedIcon"
              class="size-4 shrink-0"
              :class="[
                selectedIcon,
                selectedOption?.iconColor ? '' : selectedIconClass,
              ]"
              :style="
                selectedOption?.iconColor
                  ? { color: selectedOption.iconColor }
                  : undefined
              "
              aria-hidden="true"
            />
            <span
              class="min-w-0 flex-1 text-left"
              :class="[
                selectedLabelClass,
                clampSelectedLabel
                  ? 'line-clamp-2 leading-5 whitespace-normal break-words'
                  : wrapLabel
                    ? 'whitespace-normal break-words'
                    : 'truncate',
              ]"
              :title="selectedLabel"
            >
              <span
                :class="{
                  'block truncate':
                    showOptionDescription && selectedOption?.description,
                }"
              >
                {{ selectedLabel }}
              </span>
              <span
                v-if="showOptionDescription && selectedOption?.description"
                class="block truncate text-xs leading-4 text-n-slate-11"
                :title="selectedOption.description"
              >
                {{ selectedOption.description }}
              </span>
            </span>
            <span
              class="size-4 shrink-0 text-n-slate-10"
              :class="[
                open ? 'i-lucide-chevron-up' : 'i-lucide-chevron-down',
                { 'absolute right-0': isIconOnlyTrigger },
              ]"
              aria-hidden="true"
            />
          </span>
        </Button>

        <div
          v-if="hasAppendSlot"
          class="absolute inset-y-0 right-9 z-10 flex items-center"
          @click.stop
        >
          <slot name="append" />
        </div>
      </div>

      <ComboBoxDropdown
        ref="dropdownRef"
        v-model:search-value="search"
        :teleport-target="teleportTarget"
        :open="open"
        :inline="inlineDropdown"
        :options="filteredOptions"
        :show-option-description="showOptionDescription"
        :local-title="localTitle"
        :local-loading="localLoading"
        :remote-options="remoteOptions"
        :remote-title="remoteTitle"
        :remote-status="remoteStatus"
        :remote-empty-label="remoteEmptyLabel"
        :remote-retry-label="remoteRetryLabel"
        :remote-no-phone-label="remoteNoPhoneLabel"
        :remote-loading="remoteLoading"
        :remote-error="remoteError"
        :remote-truncated="remoteTruncated"
        :remote-loading-label="remoteLoadingLabel"
        :remote-error-label="remoteErrorLabel"
        :remote-truncated-label="remoteTruncatedLabel"
        :remote-phone-label="remotePhoneLabel"
        :remote-hint="remoteHint"
        :remote-busy-token="remoteBusyToken"
        :search-placeholder="searchPlaceholder"
        :show-search-input="!searchInTrigger"
        :empty-state="emptyState"
        :create-option-label="createOptionLabel"
        :show-create-always="showCreateAlways"
        :selected-values="selectedValue"
        :dropdown-style="dropdownStyle"
        :selected-label-preview="selectedLabelPreview"
        :hide-selected-check="hideSelectedCheck"
        @create="createOption"
        @search="emit('search', $event)"
        @select-remote="emit('selectRemote', $event)"
        @retry-remote="emit('retryRemote')"
        @select="selectOption"
      >
        <template v-if="$slots['option-action']" #option-action="{ option }">
          <slot name="option-action" :option="option" :close="closeDropdown" />
        </template>
      </ComboBoxDropdown>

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

<script setup>
import { computed, nextTick, onBeforeUnmount, ref, useId, watch } from 'vue';
import { vOnClickOutside } from '@vueuse/components';

import Button from 'dashboard/components-next/button/Button.vue';

const props = defineProps({
  bodyClass: {
    type: [String, Array, Object],
    default: '',
  },
  confirmLabel: {
    type: String,
    default: '',
  },
  contentClass: {
    type: [String, Array, Object],
    default: 'px-4 py-5',
  },
  description: {
    type: String,
    default: '',
  },
  disableConfirm: {
    type: Boolean,
    default: false,
  },
  closeOnBackdrop: {
    type: Boolean,
    default: false,
  },
  closeOnOutside: {
    type: Boolean,
    default: true,
  },
  isLoading: {
    type: Boolean,
    default: false,
  },
  modelValue: {
    type: Boolean,
    default: false,
  },
  title: {
    type: String,
    default: '',
  },
  width: {
    type: String,
    default: 'lg',
    validator: value => ['sm', 'md', 'lg', 'xl'].includes(value),
  },
  panelClass: {
    type: [String, Array, Object],
    default: '',
  },
  placement: {
    type: String,
    default: 'right',
    validator: value => ['center', 'right'].includes(value),
  },
});

const emit = defineEmits(['close', 'confirm', 'update:modelValue']);
const panelRef = ref(null);
const titleId = useId();
let focusGeneration = 0;
let previouslyFocusedElement = null;

const clickOutsideIgnore = [
  '[data-modal-safe-interaction]',
  'dialog[open]',
  '.dashboard-combobox-dropdown',
  '.reka-date-time-picker__content',
  '.reka-color-picker__content',
];

const widthClass = computed(() => {
  const widthMap = {
    sm: 'max-w-md',
    lg: 'max-w-2xl',
    md: 'max-w-xl',
    xl: 'max-w-4xl',
  };

  return widthMap[props.width] || widthMap.lg;
});

const isCentered = computed(() => props.placement === 'center');

const overlayClass = computed(() => [
  'fixed inset-0 z-[110] bg-n-black/35 p-2 backdrop-blur-[4px] sm:p-3',
  isCentered.value ? 'flex items-center justify-center' : 'flex justify-end',
]);

const clickOutsideClass = computed(() => [
  'flex h-full w-full',
  isCentered.value ? 'items-center justify-center' : 'justify-end',
]);

const panelTransitionClasses = computed(() => {
  if (isCentered.value) {
    return {
      enterActive:
        'transition-all duration-200 ease-out motion-reduce:transition-none',
      enterFrom: 'scale-[0.98] opacity-0',
      enterTo: 'scale-100 opacity-100',
      leaveActive:
        'transition-all duration-150 ease-in motion-reduce:transition-none',
      leaveFrom: 'scale-100 opacity-100',
      leaveTo: 'scale-[0.98] opacity-0',
    };
  }

  return {
    enterActive:
      'transition-transform duration-200 ease-out motion-reduce:transition-none',
    enterFrom: 'translate-x-full',
    enterTo: 'translate-x-0',
    leaveActive:
      'transition-transform duration-150 ease-in motion-reduce:transition-none',
    leaveFrom: 'translate-x-0',
    leaveTo: 'translate-x-full',
  };
});

const close = () => {
  emit('update:modelValue', false);
  emit('close');
};

const confirm = () => emit('confirm');
const focusableSelector = [
  'button:not([disabled])',
  '[href]',
  'input:not([disabled]):not([type="hidden"])',
  'select:not([disabled])',
  'textarea:not([disabled])',
  '[tabindex]:not([tabindex="-1"])',
].join(',');

const isRenderedFocusableElement = element => {
  if (
    element.matches('[aria-disabled="true"]') ||
    element.closest(
      '[hidden], [inert], [aria-hidden="true"], [aria-disabled="true"]'
    )
  ) {
    return false;
  }

  return element.getClientRects().length > 0;
};

const focusPanel = async generation => {
  await nextTick();
  if (generation !== focusGeneration || !props.modelValue) return;
  panelRef.value?.focus({ preventScroll: true });
};

const restoreFocus = async generation => {
  await nextTick();
  if (generation !== focusGeneration || props.modelValue) return;
  if (previouslyFocusedElement?.isConnected) {
    previouslyFocusedElement.focus({ preventScroll: true });
  }
  previouslyFocusedElement = null;
};

const handlePanelKeydown = event => {
  if (event.key === 'Escape') {
    event.preventDefault();
    event.stopPropagation();
    close();
    return;
  }
  if (event.key !== 'Tab') return;

  const focusableElements = Array.from(
    panelRef.value?.querySelectorAll(focusableSelector) || []
  ).filter(isRenderedFocusableElement);
  if (!focusableElements.length) {
    event.preventDefault();
    panelRef.value?.focus({ preventScroll: true });
    return;
  }

  const firstElement = focusableElements[0];
  const lastElement = focusableElements.at(-1);
  if (
    event.shiftKey &&
    (document.activeElement === firstElement ||
      document.activeElement === panelRef.value)
  ) {
    event.preventDefault();
    lastElement.focus();
  } else if (
    !event.shiftKey &&
    (document.activeElement === lastElement ||
      document.activeElement === panelRef.value)
  ) {
    event.preventDefault();
    firstElement.focus();
  }
};

watch(
  () => props.modelValue,
  isOpen => {
    focusGeneration += 1;
    const generation = focusGeneration;
    if (isOpen) {
      if (!previouslyFocusedElement?.isConnected) {
        previouslyFocusedElement = document.activeElement;
      }
      focusPanel(generation);
    } else {
      restoreFocus(generation);
    }
  },
  { immediate: true }
);

onBeforeUnmount(() => {
  focusGeneration += 1;
  if (previouslyFocusedElement?.isConnected) {
    previouslyFocusedElement.focus({ preventScroll: true });
  }
  previouslyFocusedElement = null;
});

// Backdrop mode uses only physical overlay clicks, so teleported controls stay open.
const handleBackdropClick = () => {
  if (props.closeOnBackdrop && props.closeOnOutside) close();
};

const handleOutsideTrigger = () => {
  if (!props.closeOnOutside || props.closeOnBackdrop) {
    return;
  }

  close();
};
</script>

<template>
  <Teleport to="body">
    <Transition
      enter-active-class="transition-opacity duration-200 ease-out motion-reduce:transition-none"
      enter-from-class="opacity-0"
      enter-to-class="opacity-100"
      leave-active-class="transition-opacity duration-150 ease-in motion-reduce:transition-none"
      leave-from-class="opacity-100"
      leave-to-class="opacity-0"
    >
      <div
        v-if="modelValue"
        :class="overlayClass"
        @click.self="handleBackdropClick"
      >
        <Transition
          :enter-active-class="panelTransitionClasses.enterActive"
          :enter-from-class="panelTransitionClasses.enterFrom"
          :enter-to-class="panelTransitionClasses.enterTo"
          :leave-active-class="panelTransitionClasses.leaveActive"
          :leave-from-class="panelTransitionClasses.leaveFrom"
          :leave-to-class="panelTransitionClasses.leaveTo"
        >
          <div
            v-if="modelValue"
            v-on-click-outside="[
              handleOutsideTrigger,
              { ignore: clickOutsideIgnore },
            ]"
            :class="clickOutsideClass"
            @click.self="handleBackdropClick"
            @mousedown.self.prevent
          >
            <aside
              ref="panelRef"
              data-modal-safe-interaction
              class="flex h-full w-full flex-col overflow-hidden border border-n-weak bg-n-solid-2 shadow-[0_12px_32px_rgba(15,23,42,0.12)] !outline-none focus:!outline-none focus-visible:!outline-none sm:rounded-[1.75rem]"
              :class="[widthClass, panelClass]"
              role="dialog"
              aria-modal="true"
              :aria-labelledby="titleId"
              tabindex="-1"
              @keydown="handlePanelKeydown"
            >
              <header
                class="flex items-start justify-between gap-4 border-b border-n-weak bg-n-surface-1 px-4 py-4"
              >
                <div class="flex flex-col gap-1">
                  <h3
                    :id="titleId"
                    class="mb-0 text-lg font-semibold text-n-slate-12"
                  >
                    {{ title }}
                  </h3>
                  <p v-if="description" class="mb-0 text-sm text-n-slate-11">
                    {{ description }}
                  </p>
                </div>
                <Button
                  type="button"
                  size="sm"
                  variant="ghost"
                  color="slate"
                  icon="i-lucide-x"
                  :aria-label="$t('SCHEDULING.GENERAL.CANCEL')"
                  @click="close"
                />
              </header>

              <div class="flex-1 min-h-0 overflow-y-auto" :class="[bodyClass]">
                <div :class="contentClass">
                  <slot />
                </div>
              </div>

              <footer
                class="flex items-center justify-between gap-3 border-t border-n-weak bg-n-surface-1 px-4 py-4"
              >
                <slot name="footer">
                  <Button
                    type="button"
                    size="sm"
                    variant="faded"
                    color="slate"
                    :label="$t('SCHEDULING.GENERAL.CANCEL')"
                    @click="close"
                  />
                  <Button
                    type="button"
                    size="sm"
                    :is-loading="isLoading"
                    :disabled="disableConfirm || isLoading"
                    :label="confirmLabel || $t('SCHEDULING.GENERAL.SAVE')"
                    @click="confirm"
                  />
                </slot>
              </footer>
            </aside>
          </div>
        </Transition>
      </div>
    </Transition>
  </Teleport>
</template>

<script setup>
import { ref } from 'vue';
import { useEventListener, useToggle } from '@vueuse/core';
import { vOnClickOutside } from '@vueuse/components';
import {
  hasBlockingModalDialog,
  hasOpenNestedOverlay,
  isFocusLost,
} from 'dashboard/components-next/ds/overlayLayer';
import { provideDropdownContext } from './provider.js';

defineProps({
  menuClass: {
    type: String,
    default: '',
  },
});

const emit = defineEmits(['close']);
const containerRef = ref(null);
const menuRef = ref(null);
const [isOpen, toggle] = useToggle(false);

const closeMenu = () => {
  if (isOpen.value) {
    emit('close');
    toggle(false);
  }
};

const handleEscape = event => {
  if (!isOpen.value || event.key !== 'Escape' || event.defaultPrevented) return;
  if (
    hasBlockingModalDialog(containerRef.value) ||
    hasOpenNestedOverlay(menuRef.value)
  ) {
    return;
  }
  const activeElement = document.activeElement;
  const isEventFromOutsideControl =
    event.target instanceof HTMLElement &&
    event.target !== document.body &&
    event.target !== document.documentElement &&
    !containerRef.value?.contains(event.target);
  const shouldRestoreFocus =
    !isEventFromOutsideControl &&
    Boolean(
      isFocusLost(activeElement) ||
        (menuRef.value &&
          activeElement &&
          menuRef.value.contains(activeElement))
    );
  closeMenu();
  event.preventDefault();
  event.stopPropagation();
  event.stopImmediatePropagation();
  if (shouldRestoreFocus) {
    const triggerEl = containerRef.value?.querySelector(
      'button, [tabindex]:not([tabindex="-1"])'
    );
    triggerEl?.focus?.();
  }
};

useEventListener(window, 'keydown', handleEscape, { capture: true });

provideDropdownContext({
  isOpen,
  toggle,
  closeMenu,
});
</script>

<template>
  <div
    ref="containerRef"
    v-on-click-outside="closeMenu"
    class="relative space-y-2"
    :class="isOpen ? 'z-[160]' : ''"
  >
    <slot name="trigger" :is-open :toggle="() => toggle()" />
    <div
      v-if="isOpen"
      ref="menuRef"
      data-ds-overlay-menu="true"
      class="absolute"
      :class="menuClass"
    >
      <slot />
    </div>
  </div>
</template>

<script setup>
import { nextTick, onBeforeUnmount, onMounted, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import Button from 'dashboard/components-next/button/Button.vue';
import { hasBlockingTopLayer } from './overlayLayer';

// Pinned right preview drawer (OneLink UI Standards v1.0):
// ~390px desktop split panel separated by a 1px border-n-weak, Esc to close.
const props = defineProps({
  open: { type: Boolean, default: false },
  title: { type: String, default: '' },
  subtitle: { type: String, default: '' },
  ariaLabel: { type: String, default: '' },
  focusKey: { type: [String, Number], default: null },
  returnFocusElement: { type: Object, default: null },
});

const emit = defineEmits(['close']);

const { t } = useI18n();

const drawerRef = ref(null);
let previouslyFocusedElement = null;
let closeInitiatedFromDrawer = false;

const isFocusLost = activeElement =>
  !activeElement ||
  activeElement === document.body ||
  activeElement === document.documentElement ||
  !activeElement.isConnected;

const isFocusInsideDrawer = activeElement =>
  Boolean(
    drawerRef.value && activeElement && drawerRef.value.contains(activeElement)
  );

const captureFocusTarget = () => {
  if (
    props.returnFocusElement instanceof HTMLElement &&
    !isFocusInsideDrawer(props.returnFocusElement)
  ) {
    previouslyFocusedElement = props.returnFocusElement;
    return;
  }
  const activeElement = document.activeElement;
  if (
    activeElement instanceof HTMLElement &&
    !isFocusLost(activeElement) &&
    !isFocusInsideDrawer(activeElement)
  ) {
    previouslyFocusedElement = activeElement;
  }
};

const requestDrawerClose = ({ fromDrawerControl = false } = {}) => {
  closeInitiatedFromDrawer = fromDrawerControl;
  emit('close');
  nextTick(() => {
    if (props.open) {
      closeInitiatedFromDrawer = false;
    }
  });
};

const handleKeydown = event => {
  if (!props.open || event.key !== 'Escape' || event.defaultPrevented) return;
  if (hasBlockingTopLayer()) return;
  const activeElement = document.activeElement;
  const shouldRestoreOnEsc =
    isFocusInsideDrawer(activeElement) || isFocusLost(activeElement);
  requestDrawerClose({ fromDrawerControl: shouldRestoreOnEsc });
};

watch(
  () => [props.open, props.focusKey, props.returnFocusElement],
  (
    [isOpen, nextFocusKey, nextReturnEl],
    [wasOpen, prevFocusKey, prevReturnEl]
  ) => {
    if (isOpen && !wasOpen) {
      closeInitiatedFromDrawer = false;
      previouslyFocusedElement = null;
      captureFocusTarget();
    } else if (
      isOpen &&
      wasOpen &&
      (nextFocusKey !== prevFocusKey || nextReturnEl !== prevReturnEl)
    ) {
      captureFocusTarget();
    } else if (!isOpen && wasOpen) {
      const target = previouslyFocusedElement;
      const initiatedFromDrawer = closeInitiatedFromDrawer;
      previouslyFocusedElement = null;
      closeInitiatedFromDrawer = false;

      const activeElement = document.activeElement;
      const shouldRestoreFocus =
        initiatedFromDrawer ||
        isFocusInsideDrawer(activeElement) ||
        isFocusLost(activeElement);

      if (shouldRestoreFocus && target) {
        if (
          initiatedFromDrawer &&
          target.isConnected &&
          typeof target.focus === 'function'
        ) {
          target.focus();
        } else {
          nextTick(() => {
            const currentActive = document.activeElement;
            const canRestore =
              isFocusLost(currentActive) || isFocusInsideDrawer(currentActive);
            if (
              canRestore &&
              target.isConnected &&
              typeof target.focus === 'function'
            ) {
              target.focus();
            }
          });
        }
      }
    }
  }
);

onMounted(() => {
  if (props.open) {
    captureFocusTarget();
  }
  window.addEventListener('keydown', handleKeydown);
});

onBeforeUnmount(() => {
  window.removeEventListener('keydown', handleKeydown);
  previouslyFocusedElement = null;
  closeInitiatedFromDrawer = false;
});
</script>

<template>
  <aside
    v-if="open"
    ref="drawerRef"
    :aria-label="ariaLabel || title"
    data-test-id="ds-preview-drawer"
    class="absolute inset-y-0 ltr:right-0 rtl:left-0 z-30 flex h-full w-full max-w-[390px] shrink-0 flex-col overflow-hidden border-s border-n-weak bg-n-surface-1 shadow-lg lg:static lg:z-auto lg:w-[390px] lg:shadow-none"
  >
    <div
      class="flex shrink-0 items-start justify-between gap-3 border-b border-n-weak px-5 py-4"
    >
      <div class="min-w-0 flex-1">
        <slot name="header">
          <h2 class="m-0 truncate text-heading-2 text-n-slate-12">
            {{ title }}
          </h2>
          <p
            v-if="subtitle"
            class="mb-0 mt-0.5 truncate text-label-small text-n-slate-11"
          >
            {{ subtitle }}
          </p>
        </slot>
      </div>

      <Button
        data-test-id="ds-preview-drawer-close"
        icon="i-lucide-x"
        variant="ghost"
        color="slate"
        size="sm"
        :aria-label="t('DESIGN_SYSTEM.DRAWER.CLOSE')"
        class="shrink-0"
        @click="requestDrawerClose({ fromDrawerControl: true })"
      />
    </div>

    <div
      v-if="$slots.tabs"
      class="shrink-0 border-b border-n-weak px-5"
      data-test-id="ds-preview-drawer-tabs"
    >
      <slot name="tabs" />
    </div>

    <div class="min-h-0 flex-1 overflow-y-auto px-5 py-4">
      <slot />
    </div>

    <div
      v-if="$slots.footer"
      class="shrink-0 border-t border-n-weak bg-n-surface-1 px-5 py-3"
      data-test-id="ds-preview-drawer-footer"
    >
      <slot name="footer" />
    </div>
  </aside>
</template>

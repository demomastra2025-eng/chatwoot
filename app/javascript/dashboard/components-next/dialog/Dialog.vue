<script setup>
import { ref, computed, nextTick, onBeforeUnmount, useId } from 'vue';
import { OnClickOutside } from '@vueuse/components';
import { useI18n } from 'vue-i18n';

import Button from 'dashboard/components-next/button/Button.vue';
import TeleportWithDirection from 'dashboard/components-next/TeleportWithDirection.vue';
import {
  getTopmostModalDialog,
  isFocusLost,
  registerModalDialog,
  unregisterModalDialog,
} from 'dashboard/components-next/ds/overlayLayer';

const props = defineProps({
  type: {
    type: String,
    default: 'edit',
    validator: value => ['alert', 'edit'].includes(value),
  },
  title: {
    type: String,
    default: '',
  },
  description: {
    type: String,
    default: '',
  },
  cancelButtonLabel: {
    type: String,
    default: '',
  },
  confirmButtonLabel: {
    type: String,
    default: '',
  },
  disableConfirmButton: {
    type: Boolean,
    default: false,
  },
  isLoading: {
    type: Boolean,
    default: false,
  },
  showCancelButton: {
    type: Boolean,
    default: true,
  },
  showConfirmButton: {
    type: Boolean,
    default: true,
  },
  showCloseButton: {
    type: Boolean,
    default: false,
  },
  closeButtonLabel: {
    type: String,
    default: '',
  },
  overflowYAuto: {
    type: Boolean,
    default: false,
  },
  width: {
    type: String,
    default: 'lg',
    validator: value =>
      ['5xl', '4xl', '3xl', '2xl', 'xl', 'lg-plus', 'lg', 'md', 'sm'].includes(
        value
      ),
  },
  position: {
    type: String,
    default: 'center',
    validator: value => ['center', 'top'].includes(value),
  },
  renderOnOpenOnly: {
    type: Boolean,
    default: true,
  },
});

const emit = defineEmits(['confirm', 'close']);

const { t } = useI18n();

const titleId = useId();
const dialogRef = ref(null);
const dialogContentRef = ref(null);
const isOpen = ref(false);
const clickOutsideIgnore = ['[data-modal-safe-interaction]'];
let previouslyFocusedElement = null;

const maxWidthClass = computed(() => {
  const classesMap = {
    '5xl': 'max-w-5xl',
    '4xl': 'max-w-4xl',
    '3xl': 'max-w-3xl',
    '2xl': 'max-w-2xl',
    xl: 'max-w-xl',
    'lg-plus': 'max-w-[36.8rem]',
    lg: 'max-w-lg',
    md: 'max-w-md',
    sm: 'max-w-sm',
  };

  return classesMap[props.width] ?? 'max-w-md';
});

const positionClass = computed(() =>
  props.position === 'top' ? 'dialog-position-top' : ''
);

const open = () => {
  if (isOpen.value) {
    return;
  }

  const activeElement = document.activeElement;
  previouslyFocusedElement =
    activeElement instanceof HTMLElement &&
    !isFocusLost(activeElement) &&
    !dialogRef.value?.contains(activeElement)
      ? activeElement
      : null;

  isOpen.value = true;
  registerModalDialog(dialogRef.value);
  dialogRef.value?.showModal();
};

const close = () => {
  if (!isOpen.value) {
    return;
  }

  const activeElement = document.activeElement;
  const shouldRestoreFocus = Boolean(
    isFocusLost(activeElement) || dialogRef.value?.contains(activeElement)
  );
  const returnTarget = previouslyFocusedElement;
  previouslyFocusedElement = null;

  isOpen.value = false;
  unregisterModalDialog(dialogRef.value);
  emit('close');

  if (dialogRef.value?.open) {
    dialogRef.value.close();
  }

  if (
    shouldRestoreFocus &&
    returnTarget instanceof HTMLElement &&
    returnTarget.isConnected
  ) {
    nextTick(() => {
      const currentActive = document.activeElement;
      if (
        (isFocusLost(currentActive) ||
          dialogRef.value?.contains(currentActive)) &&
        returnTarget.isConnected
      ) {
        returnTarget.focus?.();
      }
    });
  }
};

onBeforeUnmount(() => {
  unregisterModalDialog(dialogRef.value);
  previouslyFocusedElement = null;
});

// Only close if the close event originated from this dialog,
// not from a child dialog (e.g. ProseMirror prompt) bubbling up.
const handleDialogClose = e => e.target === dialogRef.value && close();

// Only close on click-outside if this dialog is the topmost one.
// If another dialog (e.g. ProseMirror prompt) is open on top, ignore.
const handleClickOutside = () => {
  if (getTopmostModalDialog() === dialogRef.value) close();
};

const confirm = () => {
  emit('confirm');
};

defineExpose({ open, close });
</script>

<template>
  <TeleportWithDirection to="body">
    <dialog
      ref="dialogRef"
      :aria-labelledby="title ? titleId : undefined"
      class="w-full transition-all duration-300 ease-in-out shadow-xl rounded-xl"
      :class="[
        maxWidthClass,
        positionClass,
        overflowYAuto ? 'overflow-y-auto' : 'overflow-visible',
      ]"
      @close.prevent="handleDialogClose"
    >
      <OnClickOutside
        :options="{ ignore: clickOutsideIgnore }"
        @trigger="handleClickOutside"
      >
        <form
          ref="dialogContentRef"
          class="relative flex flex-col w-full h-auto gap-6 p-6 overflow-visible text-start align-middle transition-all duration-300 ease-in-out transform bg-n-alpha-3 backdrop-blur-[100px] shadow-xl rounded-xl"
          @submit.prevent="confirm"
          @click.stop
        >
          <Button
            v-if="showCloseButton"
            icon="i-lucide-x"
            variant="ghost"
            color="slate"
            size="sm"
            type="button"
            class="absolute z-10 ltr:right-4 rtl:left-4 top-4"
            :aria-label="closeButtonLabel || t('DIALOG.BUTTONS.CLOSE')"
            @click="close"
          />
          <div
            v-if="title || description"
            class="flex flex-col gap-2"
            :class="showCloseButton ? 'ltr:pr-10 rtl:pl-10' : ''"
          >
            <h3
              :id="titleId"
              class="text-base font-medium leading-6 text-n-slate-12"
            >
              {{ title }}
            </h3>
            <slot name="description">
              <p v-if="description" class="mb-0 text-sm text-n-slate-11">
                {{ description }}
              </p>
            </slot>
          </div>
          <slot v-if="isOpen || !renderOnOpenOnly" />
          <!-- Dialog content will be injected here -->
          <slot name="footer">
            <div
              v-if="showCancelButton || showConfirmButton"
              class="flex items-center justify-between w-full gap-3"
            >
              <Button
                v-if="showCancelButton"
                variant="faded"
                color="slate"
                :label="cancelButtonLabel || t('DIALOG.BUTTONS.CANCEL')"
                class="w-full"
                type="button"
                @click="close"
              />
              <Button
                v-if="showConfirmButton"
                :color="type === 'edit' ? 'blue' : 'ruby'"
                :label="confirmButtonLabel || t('DIALOG.BUTTONS.CONFIRM')"
                class="w-full"
                :is-loading="isLoading"
                :disabled="disableConfirmButton || isLoading"
                type="submit"
              />
            </div>
          </slot>
        </form>
      </OnClickOutside>
    </dialog>
  </TeleportWithDirection>
</template>

<style scoped>
dialog::backdrop {
  @apply bg-n-alpha-black1 backdrop-blur-[4px];
}

.dialog-position-top {
  margin-top: clamp(2rem, 5vh, 5rem);
  margin-bottom: auto;
}
</style>

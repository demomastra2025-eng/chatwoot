<script setup>
import { ref, computed, watch, nextTick } from 'vue';
import { useEventListener } from '@vueuse/core';
import { hasBlockingModalDialog } from 'dashboard/components-next/ds/overlayLayer';
import Button from 'dashboard/components-next/button/Button.vue';
import Icon from 'dashboard/components-next/icon/Icon.vue';

const props = defineProps({
  actionLabel: {
    type: String,
    default: '',
  },
  icon: {
    type: String,
    default: '',
  },
  options: {
    type: Array,
    required: true,
  },
  modelValue: {
    type: String,
    required: true,
  },
  label: {
    type: String,
    required: true,
  },
  size: {
    type: String,
    default: 'sm',
  },
  variant: {
    type: String,
    default: 'faded',
  },
  triggerClass: {
    type: String,
    default: '',
  },
  triggerAriaLabel: {
    type: String,
    default: '',
  },
  unconstrainedTrigger: {
    type: Boolean,
    default: false,
  },
  highlightTrigger: {
    type: Boolean,
    default: true,
  },
  subMenuAlign: {
    type: String,
    default: 'end',
    validator: value => ['start', 'end'].includes(value),
  },
  subMenuPosition: {
    type: String,
    default: 'right',
    validator: value => {
      return ['right', 'left', 'bottom'].includes(value);
    },
  },
});

const emit = defineEmits(['action', 'update:modelValue']);

const VIEWPORT_PADDING = 16;

const rootRef = ref(null);
const menuRef = ref(null);
const isOpen = ref(false);
const effectiveSubMenuPosition = ref(props.subMenuPosition);
const effectiveSubMenuAlign = ref(props.subMenuAlign);
const subMenuShiftX = ref(0);
let placementGeneration = 0;

const labelValue = computed(() => props.label);
const subMenuStyle = computed(() =>
  subMenuShiftX.value
    ? { transform: `translateX(${subMenuShiftX.value}px)` }
    : undefined
);

watch(
  () => props.subMenuPosition,
  value => {
    effectiveSubMenuPosition.value = value;
  }
);

watch(
  () => props.subMenuAlign,
  value => {
    effectiveSubMenuAlign.value = value;
  }
);

const adjustSubMenuPlacement = async () => {
  if (!isOpen.value || typeof window === 'undefined') return;
  placementGeneration += 1;
  const generation = placementGeneration;
  effectiveSubMenuPosition.value = props.subMenuPosition;
  effectiveSubMenuAlign.value = props.subMenuAlign;
  subMenuShiftX.value = 0;

  await nextTick();
  if (generation !== placementGeneration || !isOpen.value || !menuRef.value) {
    return;
  }

  const viewportWidth = window.innerWidth;
  if (!viewportWidth) return;

  let menuRect = menuRef.value.getBoundingClientRect();
  if (!menuRect.width) return;

  const triggerRect = rootRef.value?.getBoundingClientRect();
  let needsReMeasure = false;

  if (
    effectiveSubMenuPosition.value === 'right' &&
    menuRect.right > viewportWidth - VIEWPORT_PADDING
  ) {
    if (
      triggerRect &&
      triggerRect.left - menuRect.width - 4 >= VIEWPORT_PADDING
    ) {
      effectiveSubMenuPosition.value = 'left';
    } else {
      effectiveSubMenuPosition.value = 'bottom';
      effectiveSubMenuAlign.value = 'end';
    }
    needsReMeasure = true;
  } else if (
    effectiveSubMenuPosition.value === 'left' &&
    menuRect.left < VIEWPORT_PADDING
  ) {
    if (
      triggerRect &&
      triggerRect.right + menuRect.width + 4 <= viewportWidth - VIEWPORT_PADDING
    ) {
      effectiveSubMenuPosition.value = 'right';
    } else {
      effectiveSubMenuPosition.value = 'bottom';
      effectiveSubMenuAlign.value = 'start';
    }
    needsReMeasure = true;
  }

  if (needsReMeasure) {
    await nextTick();
    if (generation !== placementGeneration || !isOpen.value || !menuRef.value) {
      return;
    }
    menuRect = menuRef.value.getBoundingClientRect();
  }

  const viewportPadding = Math.min(
    VIEWPORT_PADDING,
    Math.max(0, Math.floor((viewportWidth - menuRect.width) / 2))
  );

  let shift = 0;
  if (menuRect.right > viewportWidth - viewportPadding) {
    shift -= menuRect.right - (viewportWidth - viewportPadding);
  }
  if (menuRect.left + shift < viewportPadding) {
    shift += viewportPadding - (menuRect.left + shift);
  }
  subMenuShiftX.value = Math.round(shift);
};

watch(isOpen, open => {
  if (open) {
    adjustSubMenuPlacement();
  } else {
    placementGeneration += 1;
    subMenuShiftX.value = 0;
    effectiveSubMenuPosition.value = props.subMenuPosition;
    effectiveSubMenuAlign.value = props.subMenuAlign;
  }
});

const toggleMenu = () => {
  isOpen.value = !isOpen.value;
};

const handleSelect = value => {
  emit('update:modelValue', value);
  isOpen.value = false;
};

const handleAction = () => {
  emit('action');
  isOpen.value = false;
};

const handleEscape = event => {
  if (!isOpen.value || event.key !== 'Escape' || event.defaultPrevented) return;
  if (hasBlockingModalDialog(rootRef.value)) return;
  const activeElement = document.activeElement;
  const shouldRestoreFocus = Boolean(
    menuRef.value && activeElement && menuRef.value.contains(activeElement)
  );
  isOpen.value = false;
  event.preventDefault();
  event.stopPropagation();
  if (shouldRestoreFocus) {
    rootRef.value?.querySelector('button')?.focus?.();
  }
};

useEventListener(window, 'keydown', handleEscape);
useEventListener(window, 'resize', () => {
  if (isOpen.value) adjustSubMenuPlacement();
});

defineExpose({
  reposition: adjustSubMenuPlacement,
});
</script>

<template>
  <div
    ref="rootRef"
    v-on-clickaway="() => (isOpen = false)"
    class="relative flex flex-col gap-1 w-fit"
    :class="{ 'min-w-0 max-w-full': unconstrainedTrigger }"
  >
    <Button
      :size="size"
      color="slate"
      :variant="variant"
      :aria-label="triggerAriaLabel || undefined"
      class="!w-fit"
      :class="[
        unconstrainedTrigger ? 'max-w-full' : 'max-w-40',
        triggerClass,
        {
          'dark:!bg-n-alpha-2 !bg-n-slate-9/20': isOpen && highlightTrigger,
        },
      ]"
      @click="toggleMenu"
    >
      <template #default>
        <span class="flex min-w-0 items-center gap-2">
          <Icon
            v-if="icon"
            :icon="icon"
            class="size-4 shrink-0 text-n-slate-11"
          />
          <span class="min-w-0 truncate text-left">{{ labelValue }}</span>
          <Icon
            icon="i-lucide-chevron-down"
            class="size-4 shrink-0 text-n-slate-11"
          />
        </span>
      </template>
    </Button>
    <div
      v-if="isOpen"
      ref="menuRef"
      data-ds-overlay-menu="true"
      :style="subMenuStyle"
      class="absolute select-none max-w-64 flex flex-col gap-1 bg-n-alpha-3 backdrop-blur-[100px] p-1 shadow-lg z-40 rounded-lg border border-n-weak dark:border-n-strong/50"
      :class="{
        'top-0': effectiveSubMenuPosition !== 'bottom',
        'ltr:left-full rtl:right-full ltr:ml-1 rtl:mr-1':
          effectiveSubMenuPosition === 'right',
        'ltr:right-full rtl:left-full ltr:mr-1 rtl:ml-1':
          effectiveSubMenuPosition === 'left',
        'top-full mt-1': effectiveSubMenuPosition === 'bottom',
        'ltr:left-0 rtl:right-0':
          effectiveSubMenuPosition === 'bottom' &&
          effectiveSubMenuAlign === 'start',
        'ltr:right-0 rtl:left-0':
          effectiveSubMenuPosition === 'bottom' &&
          effectiveSubMenuAlign === 'end',
      }"
    >
      <Button
        v-for="option in options"
        :key="option.value"
        :label="option.label"
        :icon="option.value === modelValue ? 'i-lucide-check' : ''"
        size="sm"
        variant="ghost"
        color="slate"
        trailing-icon
        class="!justify-end !px-2.5 !h-7"
        :class="{ '!bg-n-alpha-2': option.value === modelValue }"
        @click="handleSelect(option.value)"
      />
      <div v-if="actionLabel" class="mt-1 border-t border-n-weak pt-1">
        <Button
          :label="actionLabel"
          icon="i-lucide-plus"
          size="sm"
          variant="ghost"
          color="slate"
          class="!h-8 !w-full !justify-start !px-2.5"
          @click="handleAction"
        />
      </div>
    </div>
  </div>
</template>

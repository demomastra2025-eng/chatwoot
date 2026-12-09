<script setup>
import {
  ref,
  computed,
  toRef,
  watch,
  nextTick,
  onMounted,
  onBeforeUnmount,
} from 'vue';
import { useI18n } from 'vue-i18n';

import Button from 'dashboard/components-next/button/Button.vue';
import SelectMenu from 'dashboard/components-next/selectmenu/SelectMenu.vue';
import {
  hasBlockingModalDialog,
  hasOpenNestedOverlay,
  isFocusLost,
} from 'dashboard/components-next/ds/overlayLayer';

const props = defineProps({
  activeSort: {
    type: String,
    default: 'last_activity_at',
  },
  activeOrdering: {
    type: String,
    default: '',
  },
});

const emit = defineEmits(['update:sort']);

const { t } = useI18n();

const rootRef = ref(null);
const triggerButtonRef = ref(null);
const menuRef = ref(null);
const sortSelectMenuRef = ref(null);
const orderSelectMenuRef = ref(null);
const isMenuOpen = ref(false);
const popoverShiftX = ref(0);
let positionGeneration = 0;

const VIEWPORT_PADDING = 16;

const popoverStyle = computed(() =>
  popoverShiftX.value
    ? { transform: `translateX(${popoverShiftX.value}px)` }
    : undefined
);

const adjustPopoverPosition = async () => {
  if (!isMenuOpen.value || typeof window === 'undefined') return;
  positionGeneration += 1;
  const generation = positionGeneration;
  popoverShiftX.value = 0;
  await nextTick();
  if (
    generation !== positionGeneration ||
    !isMenuOpen.value ||
    !menuRef.value
  ) {
    return;
  }

  const viewportWidth = window.innerWidth;
  if (!viewportWidth) return;

  const rect = menuRef.value.getBoundingClientRect();
  if (!rect.width) return;

  let shift = 0;
  if (rect.right > viewportWidth - VIEWPORT_PADDING) {
    shift -= rect.right - (viewportWidth - VIEWPORT_PADDING);
  }
  if (rect.left + shift < VIEWPORT_PADDING) {
    shift += VIEWPORT_PADDING - (rect.left + shift);
  }
  popoverShiftX.value = Math.round(shift);
  await nextTick();
  if (generation !== positionGeneration || !isMenuOpen.value) return;
  await Promise.all([
    sortSelectMenuRef.value?.reposition?.(),
    orderSelectMenuRef.value?.reposition?.(),
  ]);
};

watch(isMenuOpen, open => {
  if (open) {
    adjustPopoverPosition();
  } else {
    positionGeneration += 1;
    popoverShiftX.value = 0;
  }
});

const sortMenus = [
  {
    label: t('CONTACTS_LAYOUT.HEADER.ACTIONS.SORT_BY.OPTIONS.NAME'),
    value: 'name',
  },
  {
    label: t('CONTACTS_LAYOUT.HEADER.ACTIONS.SORT_BY.OPTIONS.EMAIL'),
    value: 'email',
  },
  {
    label: t('CONTACTS_LAYOUT.HEADER.ACTIONS.SORT_BY.OPTIONS.COMPANY'),
    value: 'company',
  },
  {
    label: t('CONTACTS_LAYOUT.HEADER.ACTIONS.SORT_BY.OPTIONS.COUNTRY'),
    value: 'country',
  },
  {
    label: t('CONTACTS_LAYOUT.HEADER.ACTIONS.SORT_BY.OPTIONS.CITY'),
    value: 'city',
  },
  {
    label: t('CONTACTS_LAYOUT.HEADER.ACTIONS.SORT_BY.OPTIONS.LAST_ACTIVITY'),
    value: 'last_activity_at',
  },
  {
    label: t('CONTACTS_LAYOUT.HEADER.ACTIONS.SORT_BY.OPTIONS.CREATED_AT'),
    value: 'created_at',
  },
];

const orderingMenus = [
  {
    label: t('CONTACTS_LAYOUT.HEADER.ACTIONS.ORDER.OPTIONS.ASCENDING'),
    value: '',
  },
  {
    label: t('CONTACTS_LAYOUT.HEADER.ACTIONS.ORDER.OPTIONS.DESCENDING'),
    value: '-',
  },
];

// Converted the props to refs for better reactivity
const activeSort = toRef(props, 'activeSort');

const activeOrdering = toRef(props, 'activeOrdering');

const activeSortLabel = computed(() => {
  const selectedMenu = sortMenus.find(menu => menu.value === activeSort.value);
  return (
    selectedMenu?.label || t('CONTACTS_LAYOUT.HEADER.ACTIONS.SORT_BY.LABEL')
  );
});

const activeOrderingLabel = computed(() => {
  const selectedMenu = orderingMenus.find(
    menu => menu.value === activeOrdering.value
  );
  return selectedMenu?.label || t('CONTACTS_LAYOUT.HEADER.ACTIONS.ORDER.LABEL');
});

const handleSortChange = value => {
  emit('update:sort', { sort: value, order: props.activeOrdering });
};

const handleOrderChange = value => {
  emit('update:sort', { sort: props.activeSort, order: value });
};

const focusTriggerButton = () => {
  const triggerEl =
    triggerButtonRef.value?.$el instanceof HTMLElement
      ? triggerButtonRef.value.$el
      : rootRef.value?.querySelector('button');
  triggerEl?.focus?.();
};

const handleEscape = event => {
  if (!isMenuOpen.value || event.key !== 'Escape' || event.defaultPrevented) {
    return;
  }
  if (
    hasBlockingModalDialog(rootRef.value) ||
    hasOpenNestedOverlay(menuRef.value)
  ) {
    return;
  }
  const activeElement = document.activeElement;
  const isEventFromOutsideControl =
    event.target instanceof HTMLElement &&
    event.target !== document.body &&
    event.target !== document.documentElement &&
    !rootRef.value?.contains(event.target);
  const shouldRestoreFocus =
    !isEventFromOutsideControl &&
    Boolean(
      isFocusLost(activeElement) || menuRef.value?.contains(activeElement)
    );
  isMenuOpen.value = false;
  event.preventDefault();
  event.stopPropagation();
  if (shouldRestoreFocus) {
    nextTick(() => {
      if (
        isFocusLost(document.activeElement) ||
        menuRef.value?.contains(document.activeElement)
      ) {
        focusTriggerButton();
      }
    });
  }
};

const handleResize = () => {
  if (isMenuOpen.value) {
    adjustPopoverPosition();
  }
};

onMounted(() => {
  window.addEventListener('keydown', handleEscape);
  window.addEventListener('resize', handleResize);
});

onBeforeUnmount(() => {
  window.removeEventListener('keydown', handleEscape);
  window.removeEventListener('resize', handleResize);
});
</script>

<template>
  <div ref="rootRef" class="relative">
    <Button
      ref="triggerButtonRef"
      icon="i-lucide-arrow-down-up"
      color="slate"
      size="sm"
      variant="ghost"
      :class="isMenuOpen ? 'bg-n-alpha-2' : ''"
      @click="isMenuOpen = !isMenuOpen"
    />
    <div
      v-if="isMenuOpen"
      ref="menuRef"
      v-on-clickaway="() => (isMenuOpen = false)"
      data-ds-overlay-menu="true"
      :style="popoverStyle"
      class="absolute z-30 top-full mt-1 ltr:left-0 rtl:right-0 md:ltr:left-auto md:ltr:right-0 md:rtl:right-auto md:rtl:left-0 flex flex-col gap-4 bg-n-alpha-3 backdrop-blur-[100px] border border-n-weak w-[calc(100vw-2rem)] sm:w-max sm:min-w-[340px] max-w-[calc(100vw-2rem)] rounded-xl p-4"
    >
      <div class="flex items-center justify-between gap-3">
        <span class="whitespace-nowrap shrink-0 text-sm text-n-slate-12">
          {{ t('CONTACTS_LAYOUT.HEADER.ACTIONS.SORT_BY.LABEL') }}
        </span>
        <SelectMenu
          ref="sortSelectMenuRef"
          :model-value="activeSort"
          :options="sortMenus"
          :label="activeSortLabel"
          unconstrained-trigger
          sub-menu-position="bottom"
          sub-menu-align="end"
          @update:model-value="handleSortChange"
        />
      </div>
      <div class="flex items-center justify-between gap-3">
        <span class="whitespace-nowrap shrink-0 text-sm text-n-slate-12">
          {{ t('CONTACTS_LAYOUT.HEADER.ACTIONS.ORDER.LABEL') }}
        </span>
        <SelectMenu
          ref="orderSelectMenuRef"
          :model-value="activeOrdering"
          :options="orderingMenus"
          :label="activeOrderingLabel"
          unconstrained-trigger
          sub-menu-position="bottom"
          sub-menu-align="end"
          @update:model-value="handleOrderChange"
        />
      </div>
    </div>
  </div>
</template>

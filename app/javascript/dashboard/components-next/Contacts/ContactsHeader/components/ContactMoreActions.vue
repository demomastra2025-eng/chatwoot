<script setup>
import { ref, nextTick, onMounted, onBeforeUnmount } from 'vue';
import { useI18n } from 'vue-i18n';

import Button from 'dashboard/components-next/button/Button.vue';
import {
  hasBlockingModalDialog,
  isFocusLost,
} from 'dashboard/components-next/ds/overlayLayer';
import DropdownMenu from 'dashboard/components-next/dropdown-menu/DropdownMenu.vue';

const emit = defineEmits(['add', 'import', 'export']);

const { t } = useI18n();

const contactMenuItems = [
  {
    label: t('CONTACTS_LAYOUT.HEADER.ACTIONS.CONTACT_CREATION.ADD_CONTACT'),
    action: 'add',
    value: 'add',
    icon: 'i-lucide-plus',
  },
  {
    label: t('CONTACTS_LAYOUT.HEADER.ACTIONS.CONTACT_CREATION.EXPORT_CONTACT'),
    action: 'export',
    value: 'export',
    icon: 'i-lucide-upload',
  },
  {
    label: t('CONTACTS_LAYOUT.HEADER.ACTIONS.CONTACT_CREATION.IMPORT_CONTACT'),
    action: 'import',
    value: 'import',
    icon: 'i-lucide-download',
  },
];
const rootRef = ref(null);
const triggerButtonRef = ref(null);
const menuRef = ref(null);
const showActionsDropdown = ref(false);

const focusTriggerButton = () => {
  const triggerEl =
    triggerButtonRef.value?.$el instanceof HTMLElement
      ? triggerButtonRef.value.$el
      : rootRef.value?.querySelector('button');
  triggerEl?.focus?.();
};

const handleContactAction = ({ action }) => {
  showActionsDropdown.value = false;
  // Move focus off the unmounting menu item onto the persistent trigger button
  // before opening a dialog so native/managed Escape close returns focus here.
  focusTriggerButton();
  if (action === 'add') {
    emit('add');
  } else if (action === 'import') {
    emit('import');
  } else if (action === 'export') {
    emit('export');
  }
};

const handleEscape = event => {
  if (
    !showActionsDropdown.value ||
    event.key !== 'Escape' ||
    event.defaultPrevented
  ) {
    return;
  }
  if (hasBlockingModalDialog(rootRef.value)) return;
  const menuEl =
    menuRef.value?.$el instanceof HTMLElement
      ? menuRef.value.$el
      : rootRef.value?.querySelector('[data-ds-overlay-menu="true"]');
  const activeElement = document.activeElement;
  const isEventFromOutsideControl =
    event.target instanceof HTMLElement &&
    event.target !== document.body &&
    event.target !== document.documentElement &&
    !rootRef.value?.contains(event.target);
  const shouldRestoreFocus =
    !isEventFromOutsideControl &&
    Boolean(isFocusLost(activeElement) || menuEl?.contains(activeElement));
  showActionsDropdown.value = false;
  event.preventDefault();
  event.stopPropagation();
  if (shouldRestoreFocus) {
    nextTick(() => {
      if (isFocusLost(document.activeElement)) {
        focusTriggerButton();
      }
    });
  }
};

onMounted(() => {
  window.addEventListener('keydown', handleEscape);
});

onBeforeUnmount(() => {
  window.removeEventListener('keydown', handleEscape);
});
</script>

<template>
  <div
    ref="rootRef"
    v-on-clickaway="() => (showActionsDropdown = false)"
    class="relative"
  >
    <Button
      ref="triggerButtonRef"
      icon="i-lucide-ellipsis-vertical"
      color="slate"
      variant="ghost"
      size="sm"
      :class="showActionsDropdown ? 'bg-n-alpha-2' : ''"
      @click="showActionsDropdown = !showActionsDropdown"
    />
    <DropdownMenu
      v-if="showActionsDropdown"
      ref="menuRef"
      data-ds-overlay-menu="true"
      :menu-items="contactMenuItems"
      class="ltr:right-0 rtl:left-0 mt-1 w-52 top-full"
      @action="handleContactAction($event)"
    />
  </div>
</template>

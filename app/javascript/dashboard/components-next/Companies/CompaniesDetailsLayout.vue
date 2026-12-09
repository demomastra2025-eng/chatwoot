<script setup>
import { computed, ref, useSlots } from 'vue';
import { vOnClickOutside } from '@vueuse/components';

import Button from 'dashboard/components-next/button/Button.vue';
import DsPageHeader from 'dashboard/components-next/ds/DsPageHeader.vue';

const props = defineProps({
  breadcrumbItems: {
    type: Array,
    default: () => [],
  },
});

const emit = defineEmits(['back']);

const slots = useSlots();
const isSidebarOpen = ref(false);

const backLabel = computed(() => props.breadcrumbItems?.[0]?.label || '');
const pageTitle = computed(
  () =>
    props.breadcrumbItems?.[props.breadcrumbItems.length - 1]?.label ||
    backLabel.value
);

const toggleSidebar = () => {
  isSidebarOpen.value = !isSidebarOpen.value;
};

const closeMobileSidebar = () => {
  if (!isSidebarOpen.value) {
    return;
  }

  isSidebarOpen.value = false;
};
</script>

<template>
  <section class="flex w-full h-full min-w-0 overflow-hidden bg-n-surface-1">
    <div class="flex flex-col flex-1 min-w-0 h-full overflow-hidden">
      <DsPageHeader :title="pageTitle" :sticky="false">
        <template v-if="backLabel" #back>
          <Button
            size="sm"
            variant="faded"
            color="slate"
            icon="i-lucide-chevron-left"
            data-testid="company-detail-back"
            :label="backLabel"
            @click="emit('back')"
          />
        </template>

        <template v-if="slots.headerActions || slots.sidebar" #actions>
          <slot name="headerActions" />
          <Button
            v-if="slots.sidebar"
            class="lg:hidden"
            variant="faded"
            color="slate"
            size="sm"
            :icon="
              isSidebarOpen
                ? 'i-lucide-panel-right-close'
                : 'i-lucide-panel-right-open'
            "
            data-details-sidebar-toggle
            @click="toggleSidebar"
          />
        </template>
      </DsPageHeader>

      <main class="flex-1 min-w-0 overflow-y-auto px-6 py-6">
        <div class="w-full min-w-0">
          <slot />
        </div>
      </main>
    </div>

    <aside
      v-if="slots.sidebar"
      class="hidden lg:flex shrink-0 flex-col w-[24rem] xl:w-[26rem] ltr:border-l rtl:border-r border-n-weak bg-n-solid-2"
    >
      <div class="shrink-0">
        <slot name="sidebarHeader" />
      </div>
      <div class="flex-1 overflow-y-auto pb-6 pt-3">
        <slot name="sidebar" />
      </div>
    </aside>

    <Transition
      enter-active-class="transition-opacity duration-200 ease-out"
      leave-active-class="transition-opacity duration-150 ease-in"
      enter-from-class="opacity-0"
      leave-to-class="opacity-0"
    >
      <div
        v-if="slots.sidebar && isSidebarOpen"
        class="lg:hidden fixed inset-0 z-50 flex justify-end bg-n-alpha-black1 backdrop-blur-[2px]"
      >
        <div
          id="details-sidebar-content"
          v-on-click-outside="closeMobileSidebar"
          class="flex h-full w-[88%] max-w-md flex-col bg-n-solid-2 ltr:border-l rtl:border-r border-n-weak shadow-lg"
        >
          <div class="flex items-center justify-end px-4 pt-3 shrink-0">
            <Button
              ghost
              slate
              sm
              icon="i-lucide-x"
              @click="closeMobileSidebar"
            />
          </div>
          <div class="shrink-0">
            <slot name="sidebarHeader" />
          </div>
          <div class="flex-1 overflow-y-auto pb-6 pt-3">
            <slot name="sidebar" />
          </div>
        </div>
      </div>
    </Transition>
  </section>
</template>

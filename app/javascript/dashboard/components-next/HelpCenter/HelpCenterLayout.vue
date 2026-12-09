<script setup>
import { ref, computed } from 'vue';
import { OnClickOutside } from '@vueuse/components';
import { useRoute } from 'vue-router';
import { useMapGetter } from 'dashboard/composables/store.js';

import PaginationFooter from 'dashboard/components-next/pagination/PaginationFooter.vue';
import Button from 'dashboard/components-next/button/Button.vue';
import PortalSwitcher from 'dashboard/components-next/HelpCenter/PortalSwitcher/PortalSwitcher.vue';
import CreatePortalDialog from 'dashboard/components-next/HelpCenter/PortalSwitcher/CreatePortalDialog.vue';

defineProps({
  currentPage: {
    type: Number,
    default: 1,
  },
  totalItems: {
    type: Number,
    default: 100,
  },
  itemsPerPage: {
    type: Number,
    default: 25,
  },
  showHeaderTitle: {
    type: Boolean,
    default: true,
  },
  showPaginationFooter: {
    type: Boolean,
    default: true,
  },
});

const emit = defineEmits(['update:currentPage']);

const route = useRoute();

const createPortalDialogRef = ref(null);

const showPortalSwitcher = ref(false);

const portals = useMapGetter('portals/allPortals');

const currentPortalSlug = computed(() => route.params.portalSlug);

const activePortalName = computed(() => {
  return portals.value?.find(portal => portal.slug === currentPortalSlug.value)
    ?.name;
});

const updateCurrentPage = page => {
  emit('update:currentPage', page);
};
const togglePortalSwitcher = () => {
  showPortalSwitcher.value = !showPortalSwitcher.value;
};
</script>

<template>
  <section class="flex h-full w-full flex-col overflow-hidden bg-n-surface-1">
    <header
      class="sticky top-0 z-20 shrink-0 border-b border-n-weak bg-n-surface-1 px-6"
    >
      <div class="w-full">
        <div
          v-if="showHeaderTitle"
          class="flex min-h-14 w-full flex-wrap items-center justify-between gap-2 py-2"
        >
          <div class="flex min-w-0 items-center gap-2">
            <h1
              v-if="activePortalName"
              class="m-0 truncate text-heading-1 text-n-slate-12"
            >
              {{ activePortalName }}
            </h1>
            <div v-if="activePortalName" class="relative group">
              <OnClickOutside @trigger="showPortalSwitcher = false">
                <Button
                  icon="i-lucide-chevron-down"
                  variant="ghost"
                  color="slate"
                  size="xs"
                  class="rounded-md group-hover:bg-n-slate-3 hover:bg-n-slate-3"
                  @click="togglePortalSwitcher"
                />

                <PortalSwitcher
                  v-if="showPortalSwitcher"
                  class="absolute ltr:left-0 rtl:right-0 top-9"
                  @close="showPortalSwitcher = false"
                  @create-portal="createPortalDialogRef.dialogRef.open()"
                />
              </OnClickOutside>
              <CreatePortalDialog ref="createPortalDialogRef" />
            </div>
          </div>
        </div>
        <div
          v-if="$slots['header-actions']"
          :class="
            showHeaderTitle
              ? 'w-full pb-3'
              : 'flex min-h-14 w-full items-center py-2 [&>*]:w-full'
          "
        >
          <slot name="header-actions" />
        </div>
      </div>
    </header>
    <main class="flex-1 overflow-y-auto px-6">
      <div class="w-full py-4">
        <slot name="content" />
      </div>
    </main>
    <footer v-if="showPaginationFooter" class="sticky bottom-0 z-10 shrink-0">
      <PaginationFooter
        compact
        :current-page="currentPage"
        :total-items="totalItems"
        :items-per-page="itemsPerPage"
        class="w-full"
        @update:current-page="updateCurrentPage"
      />
    </footer>
    <!-- Do not remove this slot. It can be used to add dialogs. -->
    <slot />
  </section>
</template>

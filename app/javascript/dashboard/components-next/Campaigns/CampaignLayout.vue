<script setup>
import { vOnClickOutside } from '@vueuse/components';
import Button from 'dashboard/components-next/button/Button.vue';
import DsPageHeader from 'dashboard/components-next/ds/DsPageHeader.vue';

defineProps({
  headerTitle: {
    type: String,
    default: '',
  },
  buttonLabel: {
    type: String,
    default: '',
  },
  flush: {
    type: Boolean,
    default: false,
  },
});

const emit = defineEmits(['click', 'close']);

const handleButtonClick = () => {
  emit('click');
};
</script>

<template>
  <section class="flex h-full w-full flex-col overflow-hidden bg-n-surface-1">
    <DsPageHeader :title="headerTitle">
      <template #actions>
        <div
          v-on-click-outside="[
            () => emit('close'),
            // This will prevent closing the modal when the editor Create link popup is open
            { ignore: ['dialog.ProseMirror-prompt-backdrop'] },
          ]"
          class="relative group/campaign-button"
        >
          <Button
            :label="buttonLabel"
            color="brand"
            icon="i-lucide-plus"
            size="sm"
            class="group-hover/campaign-button:brightness-110"
            @click="handleButtonClick"
          />
          <slot name="action" />
        </div>
      </template>
    </DsPageHeader>
    <main v-if="flush" class="min-h-0 flex-1 overflow-auto bg-n-surface-1">
      <slot name="default" />
    </main>
    <main v-else class="flex-1 overflow-y-auto px-6">
      <div class="w-full py-4">
        <slot name="default" />
      </div>
    </main>
  </section>
</template>

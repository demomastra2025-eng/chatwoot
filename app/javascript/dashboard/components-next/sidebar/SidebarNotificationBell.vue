<script setup>
import { computed } from 'vue';
import { useMapGetter } from 'dashboard/composables/store';
import SidebarUnreadBadge from './SidebarUnreadBadge.vue';

const props = defineProps({
  isCollapsed: {
    type: Boolean,
    default: true,
  },
  label: {
    type: String,
    default: '',
  },
});

const emit = defineEmits(['openNotificationPanel']);

const notificationMetadata = useMapGetter('notifications/getMeta');
const unreadCount = computed(() => {
  return Number(notificationMetadata.value.unreadCount) || 0;
});
</script>

<template>
  <li class="m-0 w-full list-none">
    <button
      type="button"
      data-notification-panel-trigger
      data-testid="sidebar-notification-bell"
      class="relative flex items-center rounded-lg transition-colors duration-150 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-n-violet-9/70"
      :class="
        props.isCollapsed
          ? 'size-9 justify-center text-n-rail-muted hover:bg-n-rail-hover hover:text-n-rail-text'
          : 'h-8 w-full gap-2 px-2 text-sm text-n-slate-11 hover:bg-n-alpha-2 hover:text-n-slate-12'
      "
      :aria-label="props.label || undefined"
      :title="props.label"
      @click="emit('openNotificationPanel')"
    >
      <span class="i-lucide-bell size-4 shrink-0" />
      <span
        v-if="!props.isCollapsed"
        class="min-w-0 flex-1 truncate text-start"
      >
        {{ props.label }}
      </span>
      <SidebarUnreadBadge
        :value="unreadCount"
        :variant="props.isCollapsed ? 'solid' : 'soft'"
        :class="
          props.isCollapsed
            ? 'absolute -right-1.5 -top-1 min-w-5 text-center'
            : 'shrink-0'
        "
      />
    </button>
  </li>
</template>

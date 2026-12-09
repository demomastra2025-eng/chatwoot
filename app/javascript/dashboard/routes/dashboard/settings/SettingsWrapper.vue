<script setup>
import { computed } from 'vue';
import { useRoute } from 'vue-router';

defineProps({
  keepAlive: {
    type: Boolean,
    default: true,
  },
});

const route = useRoute();
const isFullBleed = computed(() => Boolean(route.meta?.fullBleed));
const pageWidthClass = computed(() => {
  if (route.meta?.pageWidth === 'form') return 'max-w-3xl';
  return 'max-w-none';
});
</script>

<template>
  <div
    class="flex flex-col w-full h-full min-w-0 m-0 bg-n-surface-1"
    :class="
      isFullBleed
        ? 'overflow-hidden p-0'
        : 'pb-8 px-6 overflow-y-auto overflow-x-hidden'
    "
  >
    <div
      class="flex w-full min-w-0 mx-auto"
      :class="[
        pageWidthClass,
        isFullBleed ? 'h-full items-stretch' : 'items-start',
      ]"
    >
      <router-view v-slot="{ Component }">
        <keep-alive v-if="keepAlive">
          <component :is="Component" :key="route.path" />
        </keep-alive>
        <component :is="Component" v-else :key="route.path" />
      </router-view>
    </div>
  </div>
</template>

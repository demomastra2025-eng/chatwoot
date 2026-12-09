<script setup>
defineProps({
  item: {
    type: Object,
    required: true,
  },
});
</script>

<template>
  <tr class="h-11 transition-colors hover:bg-n-alpha-1">
    <slot :item="item" />
  </tr>
</template>

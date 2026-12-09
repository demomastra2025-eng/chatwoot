<script setup>
import DsPageHeader from 'dashboard/components-next/ds/DsPageHeader.vue';

defineProps({
  actionsClass: {
    type: String,
    default: '',
  },
  centerClass: {
    type: String,
    default: '',
  },
  contentClass: {
    type: String,
    default: '',
  },
  description: {
    type: String,
    default: '',
  },
  title: {
    type: String,
    required: true,
  },
  titleClass: {
    type: String,
    default: '',
  },
});
</script>

<template>
  <DsPageHeader
    :title="title"
    :description="description"
    :sticky="false"
    :content-class="contentClass"
    :title-class="titleClass"
    :center-class="centerClass"
    :actions-class="actionsClass"
  >
    <template v-if="$slots.title" #title>
      <slot name="title" />
    </template>
    <template v-if="$slots['title-actions']" #title-actions>
      <slot name="title-actions" />
    </template>
    <template v-if="$slots.left" #left>
      <slot name="left" />
    </template>
    <template v-if="$slots.center" #center>
      <slot name="center" />
    </template>
    <template v-if="$slots.actions" #actions>
      <slot name="actions" />
    </template>
  </DsPageHeader>
</template>

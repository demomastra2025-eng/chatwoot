<script setup>
import BackButton from 'dashboard/components/widgets/BackButton.vue';
import DsPageHeader from 'dashboard/components-next/ds/DsPageHeader.vue';

defineProps({
  headerTitle: {
    required: true,
    type: String,
  },
  headerDescription: {
    type: String,
    default: '',
  },
  hasBackButton: {
    type: Boolean,
    default: false,
  },
  fullBleed: {
    type: Boolean,
    default: true,
  },
});
</script>

<template>
  <div :class="fullBleed ? '-mx-6 mb-5 min-w-0' : 'mb-5 min-w-0'">
    <DsPageHeader
      :title="headerTitle"
      :description="headerDescription"
      :sticky="false"
      :class="fullBleed ? '' : '!px-0'"
    >
      <template v-if="hasBackButton" #back>
        <BackButton compact />
      </template>
      <template v-if="$slots.default" #actions>
        <slot />
      </template>
    </DsPageHeader>
  </div>
</template>

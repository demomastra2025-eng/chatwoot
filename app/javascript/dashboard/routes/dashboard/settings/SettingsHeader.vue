<script>
import { useAdmin } from 'dashboard/composables/useAdmin';
import DsPageHeader from 'dashboard/components-next/ds/DsPageHeader.vue';
import BackButton from '../../../components/widgets/BackButton.vue';

export default {
  components: {
    BackButton,
    DsPageHeader,
  },
  props: {
    headerTitle: {
      default: '',
      type: String,
    },
    icon: {
      default: '',
      type: String,
    },
    showBackButton: { type: Boolean, default: false },
    backUrl: {
      type: [String, Object],
      default: '',
    },
    backButtonLabel: {
      type: String,
      default: '',
    },
  },
  setup() {
    const { isAdmin } = useAdmin();
    return {
      isAdmin,
    };
  },
  computed: {
    iconClass() {
      return `icon ${this.icon} header--icon`;
    },
  },
};
</script>

<template>
  <DsPageHeader :title="headerTitle" :sticky="false">
    <template v-if="showBackButton" #back>
      <BackButton compact :button-label="backButtonLabel" :back-url="backUrl" />
    </template>
    <template v-if="$slots.default" #title-actions>
      <slot />
    </template>
  </DsPageHeader>
</template>

<script setup>
import { computed } from 'vue';
import { usePolicy } from 'dashboard/composables/usePolicy';
import Button from 'dashboard/components-next/button/Button.vue';
import BackButton from 'dashboard/components/widgets/BackButton.vue';
import PaginationFooter from 'dashboard/components-next/pagination/PaginationFooter.vue';
import Spinner from 'dashboard/components-next/spinner/Spinner.vue';
import Policy from 'dashboard/components/policy.vue';

// Shared shell of the «ИИ-агенты» pages. Agents are picked in the gallery
// (captain/agents) and created there, so the header has no agent switcher and
// no create button of its own.
const props = defineProps({
  currentPage: {
    type: Number,
    default: 1,
  },
  totalCount: {
    type: Number,
    default: 100,
  },
  itemsPerPage: {
    type: Number,
    default: 25,
  },
  headerTitle: {
    type: String,
    default: '',
  },
  backUrl: {
    type: [String, Object],
    default: '',
  },
  buttonPolicy: {
    type: Array,
    default: () => [],
  },
  buttonLabel: {
    type: String,
    default: '',
  },
  buttonIcon: {
    type: String,
    default: 'i-lucide-plus',
  },
  buttonDisabled: {
    type: Boolean,
    default: false,
  },
  buttonLoading: {
    type: Boolean,
    default: false,
  },
  featureFlag: {
    type: String,
    default: '',
  },
  isFetching: {
    type: Boolean,
    default: false,
  },
  showKnowMore: {
    type: Boolean,
    default: true,
  },
  isEmpty: {
    type: Boolean,
    default: false,
  },
  showPaginationFooter: {
    type: Boolean,
    default: true,
  },
  // 'default' (100% full-width / max-w-none), 'form' (max-w-3xl) or 'full' (max-w-none).
  contentWidth: {
    type: String,
    default: 'default',
    validator: value => ['default', 'form', 'full'].includes(value),
  },
  fullBleed: {
    type: Boolean,
    default: false,
  },
});

const emit = defineEmits(['click', 'close', 'update:currentPage']);

const CONTENT_WIDTH_CLASSES = {
  default: 'max-w-none',
  form: 'max-w-3xl',
  full: 'max-w-none',
};

const { shouldShowPaywall } = usePolicy();

const showPaywall = computed(() => {
  return shouldShowPaywall(props.featureFlag);
});

const contentWidthClass = computed(
  () =>
    CONTENT_WIDTH_CLASSES[props.contentWidth] || CONTENT_WIDTH_CLASSES.default
);

const handleButtonClick = () => {
  emit('click');
};

const handlePageChange = event => {
  emit('update:currentPage', event);
};
</script>

<template>
  <section class="flex flex-col w-full h-full overflow-hidden bg-n-surface-1">
    <header
      class="sticky top-0 z-10 border-b border-n-weak bg-n-surface-1 px-6"
    >
      <div class="w-full mx-auto" :class="contentWidthClass">
        <slot v-if="$slots.header" name="header" :show-paywall="showPaywall" />
        <div
          v-else
          class="flex min-h-14 w-full flex-col items-start justify-between gap-2 py-2 lg:flex-row lg:items-center lg:gap-4"
        >
          <div
            class="flex w-full min-w-0 flex-wrap items-center gap-3 lg:w-auto"
          >
            <BackButton v-if="backUrl" :back-url="backUrl" />
            <div class="flex min-w-0 items-center gap-4">
              <h1
                v-if="headerTitle"
                class="m-0 truncate text-heading-1 text-n-slate-12"
              >
                {{ headerTitle }}
              </h1>
              <div
                v-if="!isEmpty && showKnowMore"
                class="flex items-center gap-2"
              >
                <div class="w-0.5 h-4 rounded-full bg-n-weak" />
                <slot name="knowMore" />
              </div>
            </div>
          </div>

          <div class="flex gap-2">
            <slot name="search" />
            <div
              v-if="!showPaywall && buttonLabel"
              v-on-clickaway="() => emit('close')"
              class="relative group/captain-button"
            >
              <Policy :permissions="buttonPolicy">
                <Button
                  :label="buttonLabel"
                  :icon="buttonIcon || undefined"
                  size="sm"
                  :disabled="buttonDisabled || buttonLoading"
                  :is-loading="buttonLoading"
                  class="group-hover/captain-button:brightness-110"
                  @click="handleButtonClick"
                />
              </Policy>
              <slot name="action" />
            </div>
          </div>
        </div>
        <slot name="subHeader" />
      </div>
    </header>
    <main
      class="flex-1 min-h-0"
      :class="fullBleed ? 'p-0 overflow-hidden' : 'px-6 overflow-y-auto'"
    >
      <div
        class="w-full h-full mx-auto"
        :class="[contentWidthClass, fullBleed ? 'py-0' : 'py-4']"
      >
        <slot v-if="!showPaywall" name="controls" />
        <div
          v-if="isFetching"
          class="flex items-center justify-center py-10 text-n-slate-11"
        >
          <Spinner />
        </div>
        <div v-else-if="showPaywall">
          <slot name="paywall" />
        </div>
        <div v-else-if="isEmpty">
          <slot name="emptyState" />
        </div>
        <slot v-else name="body" />
        <slot />
      </div>
    </main>
    <footer v-if="showPaginationFooter" class="sticky bottom-0 z-10">
      <PaginationFooter
        compact
        :current-page="currentPage"
        :total-items="totalCount"
        :items-per-page="itemsPerPage"
        class="w-full"
        @update:current-page="handlePageChange"
      />
    </footer>
  </section>
</template>

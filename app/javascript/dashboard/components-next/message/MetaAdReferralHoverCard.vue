<script setup>
import {
  computed,
  nextTick,
  onBeforeUnmount,
  onMounted,
  ref,
  watch,
} from 'vue';
import { useI18n } from 'vue-i18n';
import Button from 'dashboard/components-next/button/Button.vue';
import {
  getMetaAdReferralMedia,
  getMetaAdReferralValue,
  metaAdReferralBadgeLabel,
  sanitizeMetaAdReferralUrl,
} from 'dashboard/helper/metaAdReferralHelper';

const props = defineProps({
  referral: {
    type: Object,
    default: () => ({}),
  },
});

const { t } = useI18n();

const triggerRef = ref(null);
const cardRef = ref(null);
const isOpen = ref(false);
const imageError = ref(false);
const cardStyle = ref({});

let openTimer = null;
let closeTimer = null;

const badgeLabel = computed(() => metaAdReferralBadgeLabel(t));
const headline = computed(() =>
  String(
    getMetaAdReferralValue(props.referral, 'headline', 'headline') || ''
  ).trim()
);
const body = computed(() =>
  String(getMetaAdReferralValue(props.referral, 'body', 'body') || '').trim()
);
const sourceUrl = computed(() =>
  sanitizeMetaAdReferralUrl(
    getMetaAdReferralValue(props.referral, 'sourceUrl', 'source_url')
  )
);
const media = computed(() => getMetaAdReferralMedia(props.referral));
const previewUrl = computed(() =>
  imageError.value ? '' : media.value.previewUrl
);

const hasCardDetails = computed(() =>
  Boolean(previewUrl.value || headline.value || body.value || sourceUrl.value)
);

watch(
  () => media.value.previewUrl,
  () => {
    imageError.value = false;
  }
);

const clearTimers = () => {
  if (openTimer) {
    clearTimeout(openTimer);
    openTimer = null;
  }
  if (closeTimer) {
    clearTimeout(closeTimer);
    closeTimer = null;
  }
};

const updatePosition = () => {
  const triggerEl = triggerRef.value;
  if (!triggerEl) return;
  const triggerRect = triggerEl.getBoundingClientRect();
  const cardWidth = Math.min(292, window.innerWidth - 24);
  const measuredHeight = cardRef.value?.offsetHeight || 160;
  const gap = 8;
  const padding = 12;

  const left = Math.min(
    Math.max(triggerRect.left, padding),
    Math.max(padding, window.innerWidth - cardWidth - padding)
  );

  const canPlaceAbove = triggerRect.top - measuredHeight - gap >= padding;
  const top = canPlaceAbove
    ? triggerRect.top - measuredHeight - gap
    : Math.min(
        triggerRect.bottom + gap,
        Math.max(padding, window.innerHeight - measuredHeight - padding)
      );

  cardStyle.value = {
    top: `${Math.round(top)}px`,
    left: `${Math.round(left)}px`,
    width: `${Math.round(cardWidth)}px`,
  };
};

const scheduleOpen = () => {
  if (!hasCardDetails.value) return;
  clearTimers();
  openTimer = setTimeout(async () => {
    isOpen.value = true;
    await nextTick();
    updatePosition();
  }, 140);
};

const scheduleClose = () => {
  clearTimers();
  closeTimer = setTimeout(() => {
    isOpen.value = false;
  }, 180);
};

const keepOpen = () => {
  clearTimers();
};

const closeCard = () => {
  clearTimers();
  isOpen.value = false;
};
const toggleCard = async () => {
  clearTimers();
  if (!hasCardDetails.value) return;
  isOpen.value = !isOpen.value;
  if (isOpen.value) {
    await nextTick();
    updatePosition();
  }
};
const onOutsidePointer = event => {
  if (
    !triggerRef.value?.contains(event.target) &&
    !cardRef.value?.contains(event.target)
  )
    closeCard();
};
onMounted(() => document.addEventListener('pointerdown', onOutsidePointer));
onBeforeUnmount(() => {
  clearTimers();
  document.removeEventListener('pointerdown', onOutsidePointer);
});
</script>

<template>
  <span
    ref="triggerRef"
    class="inline-flex items-center"
    @mouseenter="scheduleOpen"
    @mouseleave="scheduleClose"
    @focusin="scheduleOpen"
    @focusout="scheduleClose"
    @keydown.esc="closeCard"
  >
    <Button
      type="button"
      variant="ghost"
      color="blue"
      size="xs"
      :label="badgeLabel"
      :aria-expanded="isOpen"
      aria-haspopup="dialog"
      data-testid="message-meta-ad-referral"
      @click.stop="toggleCard"
    />

    <Teleport to="body">
      <div
        v-if="isOpen && hasCardDetails"
        ref="cardRef"
        role="dialog"
        :aria-label="badgeLabel"
        data-testid="meta-ad-referral-hover-card"
        :style="cardStyle"
        class="fixed z-[70] max-w-[300px] overflow-hidden rounded-xl border border-n-weak bg-n-solid-2 p-3 text-left shadow-xl"
        @keydown.esc="closeCard"
        @mouseenter="keepOpen"
        @focusin="keepOpen"
        @focusout="scheduleClose"
        @mouseleave="scheduleClose"
      >
        <div
          v-if="previewUrl"
          class="relative mb-2.5 overflow-hidden rounded-lg bg-n-alpha-1"
        >
          <img
            :src="previewUrl"
            :alt="headline || badgeLabel"
            class="max-h-[150px] w-full object-cover"
            loading="lazy"
            @error="imageError = true"
            @load="updatePosition"
          />
          <span
            v-if="media.isVideo"
            class="pointer-events-none absolute inset-0 flex items-center justify-center bg-n-black/25"
            aria-hidden="true"
          >
            <span
              class="inline-flex size-8 items-center justify-center rounded-full bg-n-black/65 text-white shadow-sm"
            >
              <span class="i-lucide-play size-4 translate-x-0.5" />
            </span>
          </span>
        </div>

        <div
          class="mb-1 flex items-center gap-1.5 text-[11px] font-medium text-n-slate-10"
        >
          <span
            class="i-lucide-megaphone size-3 shrink-0 text-n-blue-11"
            aria-hidden="true"
          />
          <span>{{ badgeLabel }}</span>
        </div>

        <p
          v-if="headline"
          data-testid="meta-ad-hover-headline"
          class="mb-0 line-clamp-2 text-[13px] font-semibold leading-snug text-n-slate-12"
        >
          {{ headline }}
        </p>

        <p
          v-if="body"
          data-testid="meta-ad-hover-body"
          class="mb-0 mt-1 line-clamp-3 text-xs leading-relaxed text-n-slate-11"
        >
          {{ body }}
        </p>

        <a
          v-if="sourceUrl"
          :href="sourceUrl"
          target="_blank"
          rel="noopener noreferrer"
          data-testid="meta-ad-hover-link"
          class="mt-2.5 inline-flex items-center gap-1 text-xs font-medium text-n-brand hover:underline"
          @click.stop
        >
          <span>{{ t('CRM.DEALS.META_AD_REFERRAL.OPEN_AD') }}</span>
          <span
            class="i-lucide-external-link size-3 shrink-0"
            aria-hidden="true"
          />
        </a>
      </div>
    </Teleport>
  </span>
</template>

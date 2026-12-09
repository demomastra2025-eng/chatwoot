<script setup>
import {
  computed,
  nextTick,
  onBeforeUnmount,
  onMounted,
  ref,
  useTemplateRef,
  watch,
} from 'vue';
import { Letter } from 'vue-letter';
import { sanitizeTextForRender } from '@chatwoot/utils';
import {
  allowedCssProperties,
  sanitize as sanitizeEmailHtml,
} from 'lettersanitizer';

import NextButton from 'dashboard/components-next/button/Button.vue';
import { EmailQuoteExtractor } from 'dashboard/helper/emailQuoteExtractor.js';
import FormattedContent from 'next/message/bubbles/Text/FormattedContent.vue';
import BaseBubble from 'next/message/bubbles/Base.vue';
import AttachmentChips from 'next/message/chips/AttachmentChips.vue';
import EmailMeta from './EmailMeta.vue';
import TranslationToggle from 'dashboard/components-next/message/TranslationToggle.vue';

import { useMessageContext } from '../../provider.js';
import { MESSAGE_TYPES, SENDER_TYPES } from 'next/message/constants.js';
import { useTranslations } from 'dashboard/composables/useTranslations';

// Regular/business emails stay fully open by default; only gigantic non-latest
// emails/newsletters fold softly with an explicit toggle.
const GIANT_EMAIL_HEIGHT_THRESHOLD = 2400;

const {
  id,
  conversationId,
  content,
  contentAttributes,
  attachments,
  messageType,
  sender,
  senderType,
  isLastMessage,
} = useMessageContext();

const isExpandable = ref(false);
const isExpanded = ref(false);
const showQuotedMessage = ref(false);
const renderOriginal = ref(false);
const renderedPreviewHasVisibleContent = ref(true);
const contentContainer = useTemplateRef('contentContainer');
const emailContentBody = useTemplateRef('emailContentBody');
const unquotedPreviewContainer = useTemplateRef('unquotedPreviewContainer');
let resizeObserver = null;

const isLastThreadMessage = computed(() => Boolean(isLastMessage?.value));
const isCollapsedLongEmail = computed(
  () => isExpandable.value && !isExpanded.value && !isLastThreadMessage.value
);

const measureContentHeight = () => {
  const bodyHeight = emailContentBody.value?.scrollHeight ?? 0;
  const containerHeight = contentContainer.value?.scrollHeight ?? 0;
  return Math.max(bodyHeight, containerHeight);
};

const updateExpandableState = async () => {
  await nextTick();
  if (isLastThreadMessage.value) {
    isExpandable.value = false;
    return;
  }
  const height = measureContentHeight();
  isExpandable.value = height > GIANT_EMAIL_HEIGHT_THRESHOLD;
};

const isOutgoing = computed(() => messageType.value === MESSAGE_TYPES.OUTGOING);
const isIncoming = computed(() => !isOutgoing.value);
const resolvedSenderType = computed(
  () => sender.value?.type ?? senderType.value ?? null
);
const isMachineSender = computed(() => {
  if (!isOutgoing.value) return false;

  return (
    !resolvedSenderType.value ||
    resolvedSenderType.value === SENDER_TYPES.CAPTAIN_ASSISTANT
  );
});

const { hasTranslations, translationContent } =
  useTranslations(contentAttributes);

const originalEmailText = computed(() => {
  const text =
    contentAttributes?.value?.email?.textContent?.full ?? content.value;
  return sanitizeTextForRender(text);
});

const originalEmailHtml = computed(
  () =>
    contentAttributes?.value?.email?.htmlContent?.full ||
    originalEmailText.value
);

const hasEmailContent = computed(() => {
  return (
    contentAttributes?.value?.email?.textContent?.full ||
    contentAttributes?.value?.email?.htmlContent?.full
  );
});

const messageContent = computed(() => {
  // If translations exist and we're showing translations (not original)
  if (hasTranslations.value && !renderOriginal.value) {
    return translationContent.value;
  }
  // Otherwise show original content
  return content.value;
});

const textToShow = computed(() => {
  // If translations exist and we're showing translations (not original)
  if (hasTranslations.value && !renderOriginal.value) {
    return translationContent.value;
  }
  // Otherwise show original text
  return originalEmailText.value;
});

const fullHTML = computed(() => {
  // If translations exist and we're showing translations (not original)
  if (hasTranslations.value && !renderOriginal.value) {
    return translationContent.value;
  }
  // Otherwise show original HTML
  return originalEmailHtml.value;
});

const emailAllowedCssProperties = [
  ...allowedCssProperties,
  'transform',
  'transform-origin',
];

const sanitizeUnquotedForVisibility = html => {
  if (!html) return '';
  try {
    return sanitizeEmailHtml(html, '', {
      allowedCssProperties: emailAllowedCssProperties,
      preserveCssPriority: true,
      noWrapper: true,
    });
  } catch {
    return html;
  }
};

const renderableFullHTML = computed(() =>
  EmailQuoteExtractor.normalizeStyleMediaAttributes(fullHTML.value)
);

const unquotedHTML = computed(() =>
  EmailQuoteExtractor.extractQuotes(fullHTML.value)
);

const renderedUnquotedHTML = computed(() =>
  sanitizeUnquotedForVisibility(unquotedHTML.value)
);

const hasStaticQuotedMessage = computed(
  () =>
    EmailQuoteExtractor.hasQuotes(fullHTML.value) &&
    EmailQuoteExtractor.hasVisibleContent(unquotedHTML.value) &&
    EmailQuoteExtractor.hasVisibleContent(renderedUnquotedHTML.value)
);

const hasQuotedMessage = computed(
  () => hasStaticQuotedMessage.value && renderedPreviewHasVisibleContent.value
);

const inspectRenderedPreviewVisibility = () => {
  if (
    showQuotedMessage.value ||
    !hasStaticQuotedMessage.value ||
    !renderedPreviewHasVisibleContent.value
  ) {
    return;
  }
  const container = unquotedPreviewContainer.value;
  if (!container) return;
  if (!EmailQuoteExtractor.hasVisibleRenderedDom(container)) {
    renderedPreviewHasVisibleContent.value = false;
    updateExpandableState();
  }
};

onMounted(() => {
  inspectRenderedPreviewVisibility();
  updateExpandableState();
  if (typeof ResizeObserver !== 'undefined' && contentContainer.value) {
    resizeObserver = new ResizeObserver(() => {
      inspectRenderedPreviewVisibility();
      updateExpandableState();
    });
    resizeObserver.observe(contentContainer.value);
  }
});

onBeforeUnmount(() => {
  resizeObserver?.disconnect();
  resizeObserver = null;
});

watch(
  () => [id?.value, conversationId?.value],
  () => {
    isExpanded.value = false;
    isExpandable.value = false;
    showQuotedMessage.value = false;
    renderOriginal.value = false;
    renderedPreviewHasVisibleContent.value = true;
    nextTick(inspectRenderedPreviewVisibility);
    updateExpandableState();
  }
);

watch([unquotedHTML, hasStaticQuotedMessage], () => {
  renderedPreviewHasVisibleContent.value = true;
  nextTick(inspectRenderedPreviewVisibility);
});

watch(showQuotedMessage, isShown => {
  if (!isShown) {
    nextTick(inspectRenderedPreviewVisibility);
  }
});

watch(isLastThreadMessage, isLast => {
  if (isLast) {
    isExpandable.value = false;
  } else {
    updateExpandableState();
  }
});

// Ensure unique keys for <Letter> when toggling between original and translated views.
// This forces Vue to re-render the component and update content correctly.
const translationKeySuffix = computed(() => {
  if (renderOriginal.value) return 'original';
  if (hasTranslations.value) return 'translated';
  return 'original';
});

const handleSeeOriginal = () => {
  renderOriginal.value = !renderOriginal.value;
};

const expandLongEmail = () => {
  isExpanded.value = true;
};

const collapseLongEmail = () => {
  isExpanded.value = false;
};
</script>

<template>
  <BaseBubble
    class="w-full"
    :class="{
      'bg-n-alpha-1': isIncoming,
      'bg-n-blue-2 dark:bg-n-blue-1': isOutgoing && !isMachineSender,
      'bg-n-solid-iris': isOutgoing && isMachineSender,
    }"
    footer-class="mt-1.5 px-3 pb-3"
    data-bubble-name="email"
  >
    <div class="flex items-start gap-2 border-b border-n-weak p-3">
      <EmailMeta class="flex-1 min-w-0" />
      <slot name="actions" />
    </div>
    <section ref="contentContainer" class="p-3 min-w-0">
      <div
        ref="emailContentBody"
        class="email-content-body relative min-w-0 pb-1"
        :class="{
          'max-h-[1200px] overflow-hidden': isCollapsedLongEmail,
        }"
        data-test-id="email-content-body"
      >
        <div
          v-if="isCollapsedLongEmail"
          class="pointer-events-none absolute inset-x-0 bottom-0 flex h-32 items-end justify-center pb-2"
          :class="{
            'bg-gradient-to-t from-n-alpha-1 via-n-alpha-1/90 to-transparent':
              isIncoming,
            'bg-gradient-to-t from-n-blue-2 via-n-blue-2/90 to-transparent dark:from-n-blue-1 dark:via-n-blue-1/90':
              isOutgoing && !isMachineSender,
            'bg-gradient-to-t from-n-solid-iris via-n-solid-iris/90 to-transparent':
              isOutgoing && isMachineSender,
          }"
          data-test-id="email-long-overlay"
        >
          <NextButton
            type="button"
            variant="solid"
            color="slate"
            size="xs"
            round
            icon="i-lucide-chevrons-down"
            :label="$t('EMAIL_HEADER.SHOW_FULL_EMAIL')"
            class="pointer-events-auto"
            data-test-id="email-expand-button"
            @click="expandLongEmail"
          />
        </div>
        <FormattedContent
          v-if="isOutgoing && content && !hasEmailContent"
          class="text-n-slate-12"
          :content="messageContent"
        />
        <template v-else>
          <Letter
            v-if="showQuotedMessage || !hasQuotedMessage"
            :key="`letter-quoted-${translationKeySuffix}`"
            class-name="prose prose-bubble !max-w-none letter-render email-signature-layout"
            :allowed-css-properties="emailAllowedCssProperties"
            preserve-css-priority
            :html="renderableFullHTML"
            :text="textToShow"
          />
          <div
            v-else
            ref="unquotedPreviewContainer"
            data-test-id="email-unquoted-preview"
          >
            <Letter
              :key="`letter-unquoted-${translationKeySuffix}`"
              class-name="prose prose-bubble !max-w-none letter-render email-signature-layout"
              :html="unquotedHTML"
              :allowed-css-properties="emailAllowedCssProperties"
              preserve-css-priority
              :text="textToShow"
            />
          </div>
        </template>
        <div
          v-if="
            hasQuotedMessage ||
            (isExpandable && isExpanded && !isLastThreadMessage)
          "
          class="mt-2.5 flex flex-wrap items-center gap-2"
        >
          <NextButton
            v-if="hasQuotedMessage"
            type="button"
            variant="faded"
            color="slate"
            size="xs"
            round
            :title="
              showQuotedMessage
                ? $t('CHAT_LIST.HIDE_QUOTED_TEXT')
                : $t('CHAT_LIST.SHOW_QUOTED_TEXT')
            "
            :aria-label="
              showQuotedMessage
                ? $t('CHAT_LIST.HIDE_QUOTED_TEXT')
                : $t('CHAT_LIST.SHOW_QUOTED_TEXT')
            "
            :aria-expanded="showQuotedMessage"
            data-test-id="email-quoted-toggle"
            @click="showQuotedMessage = !showQuotedMessage"
          >
            <span aria-hidden="true" class="leading-none tracking-[0.16em]">
              {{ '•••' }}
            </span>
            <span v-if="showQuotedMessage" class="text-[11px] leading-none">
              {{ $t('CHAT_LIST.HIDE_QUOTED_TEXT') }}
            </span>
          </NextButton>
          <NextButton
            v-if="isExpandable && isExpanded && !isLastThreadMessage"
            type="button"
            variant="faded"
            color="slate"
            size="xs"
            round
            icon="i-lucide-chevrons-up"
            :label="$t('EMAIL_HEADER.COLLAPSE_EMAIL')"
            data-test-id="email-collapse-button"
            @click="collapseLongEmail"
          />
        </div>
      </div>
    </section>
    <TranslationToggle
      v-if="hasTranslations"
      class="py-2 px-3"
      :showing-original="renderOriginal"
      @toggle="handleSeeOriginal"
    />
    <section
      v-if="Array.isArray(attachments) && attachments.length"
      class="px-4 pb-4 space-y-2"
    >
      <AttachmentChips :attachments="attachments" class="gap-1" />
    </section>
  </BaseBubble>
</template>

<style lang="scss">
// Tailwind resets break the rendering of google drive link in Gmail messages
// This fixes it using https://developer.mozilla.org/en-US/docs/Web/CSS/Attribute_selectors

.email-content-body {
  // Explicitly hide vertical overflow on natural-height emails so CSS spec
  // coercion from overflow-x: auto never spawns an inner vertical scrollbar.
  overflow-x: auto;
  overflow-y: hidden;
  overscroll-behavior-x: contain;

  img {
    max-width: 100%;
  }
}

.email-signature-layout {
  // Email signatures often place logo images inline with text. Without an
  // explicit fallback, browser baseline alignment renders the text at the
  // bottom-right of the logo when the original signature has no reliable CSS.
  img {
    vertical-align: middle;
  }
}

.letter-render [class*='gmail_drive_chip'] {
  box-sizing: initial;
  @apply bg-n-slate-4 border-n-slate-6 rounded-md !important;

  a {
    @apply text-n-blue-11 !important;

    img {
      display: inline-block;
    }
  }
}

// Email clients (Gmail, Outlook) hardcode dir="ltr" on wrapper elements.
// In RTL apps this forces email content LTR regardless of actual text.
[dir='rtl'] .letter-render [dir='ltr'] {
  direction: inherit;
}
</style>

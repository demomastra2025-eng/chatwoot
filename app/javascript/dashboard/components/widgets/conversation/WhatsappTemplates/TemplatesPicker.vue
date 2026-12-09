<script setup>
import { computed, nextTick, ref, toRef, watch } from 'vue';
import { useAlert } from 'dashboard/composables';
import { useFunctionGetter, useStore } from 'dashboard/composables/store';
import {
  COMPONENT_TYPES,
  MEDIA_FORMATS,
  findComponentByType,
} from 'dashboard/helper/templateHelper';
import {
  groupWhatsAppTemplates,
  matchesWhatsAppTemplateSearch,
} from 'dashboard/helper/whatsappTemplateLibrary';
import Input from 'dashboard/components-next/input/Input.vue';
import Button from 'dashboard/components-next/button/Button.vue';
import TemplatesEmptyState from './TemplatesEmptyState.vue';
import { useI18n } from 'vue-i18n';

const props = defineProps({
  inboxId: {
    type: Number,
    default: undefined,
  },
});

const emit = defineEmits(['onSelect']);

const { t } = useI18n();
const store = useStore();
const query = ref('');
const isRefreshing = ref(false);
const expandedTemplateName = ref('');
const activeIndex = ref(0);
const itemButtonRefs = ref([]);

const whatsAppTemplateMessages = useFunctionGetter(
  'inboxes/getConversationWhatsAppTemplates',
  toRef(props, 'inboxId')
);

const groupedTemplateMessages = computed(() =>
  groupWhatsAppTemplates(whatsAppTemplateMessages.value || [])
);

const formatCategoryLabel = category => {
  const normalized = String(category || '').toUpperCase();
  if (normalized === 'MARKETING') {
    return t('WHATSAPP_TEMPLATES.PICKER.CATEGORY_LABELS.MARKETING');
  }
  if (normalized === 'UTILITY') {
    return t('WHATSAPP_TEMPLATES.PICKER.CATEGORY_LABELS.UTILITY');
  }
  if (normalized === 'AUTHENTICATION') {
    return t('WHATSAPP_TEMPLATES.PICKER.CATEGORY_LABELS.AUTHENTICATION');
  }
  return category || '';
};

const formatLanguageCode = lang => {
  const code = String(lang || '').trim();
  if (!code) return '';
  return code.split(/[_-]/)[0].toUpperCase();
};

const formatTemplateMeta = templateGroup => {
  const category = formatCategoryLabel(templateGroup.category);
  const langs = (templateGroup.languages || [])
    .map(formatLanguageCode)
    .filter(Boolean);
  const uniqueLangs = [...new Set(langs)].join('/');
  return [category, uniqueLangs].filter(Boolean).join(' · ');
};

const filteredTemplateGroups = computed(() =>
  groupedTemplateMessages.value.filter(templateGroup =>
    matchesWhatsAppTemplateSearch(templateGroup, query.value, variant => [
      formatCategoryLabel(variant?.category),
      formatLanguageCode(variant?.language),
    ])
  )
);

watch(
  filteredTemplateGroups,
  groups => {
    if (!groups.length) {
      activeIndex.value = -1;
    } else if (activeIndex.value < 0 || activeIndex.value >= groups.length) {
      activeIndex.value = 0;
    }
  },
  { immediate: true }
);

watch(query, () => {
  activeIndex.value = filteredTemplateGroups.value.length ? 0 : -1;
});

const getTemplateBody = template => {
  const body = findComponentByType(template, COMPONENT_TYPES.BODY)?.text || '';
  if (body) return body;
  const header = findComponentByType(template, COMPONENT_TYPES.HEADER);
  if (header?.format === 'TEXT' && header.text) return header.text;
  return '';
};

const getTemplateHeader = template =>
  findComponentByType(template, COMPONENT_TYPES.HEADER);

const hasCarouselComponent = template =>
  Array.isArray(template?.components) &&
  template.components.some(
    component => String(component?.type || '').toUpperCase() === 'CAROUSEL'
  );

const getMediaTypeIcon = template => {
  if (hasCarouselComponent(template)) return 'i-lucide-gallery-horizontal';
  const header = getTemplateHeader(template);
  const format = String(header?.format || '').toUpperCase();
  if (!MEDIA_FORMATS.includes(format)) return '';
  if (format === 'VIDEO') return 'i-lucide-video';
  if (format === 'DOCUMENT') return 'i-lucide-file-text';
  return 'i-lucide-image';
};

const toggleExpandedTemplate = templateName => {
  expandedTemplateName.value =
    expandedTemplateName.value === templateName ? '' : templateName;
};

const selectTemplateGroup = templateGroup => {
  if (!templateGroup) return;
  if (templateGroup.variants.length === 1) {
    emit('onSelect', templateGroup.variants[0]);
    return;
  }

  toggleExpandedTemplate(templateGroup.name);
};

const selectVariant = variant => {
  emit('onSelect', variant);
};

const scrollActiveIntoView = () => {
  const el = itemButtonRefs.value[activeIndex.value];
  if (el?.scrollIntoView) {
    el.scrollIntoView({ block: 'nearest' });
  }
};

const handleKeydown = event => {
  if (
    event.target.closest('button') &&
    !event.target.closest('[data-testid="whatsapp-template-item"]')
  )
    return;

  const count = filteredTemplateGroups.value.length;
  if (!count) return;

  if (event.key === 'ArrowDown') {
    event.preventDefault();
    activeIndex.value = (activeIndex.value + 1) % count;
    nextTick(scrollActiveIntoView);
  } else if (event.key === 'ArrowUp') {
    event.preventDefault();
    activeIndex.value = (activeIndex.value - 1 + count) % count;
    nextTick(scrollActiveIntoView);
  } else if (event.key === 'Enter' && activeIndex.value >= 0) {
    event.preventDefault();
    selectTemplateGroup(filteredTemplateGroups.value[activeIndex.value]);
  }
};

const refreshTemplates = async () => {
  isRefreshing.value = true;
  try {
    await store.dispatch('inboxes/syncTemplates', props.inboxId);
    useAlert(t('WHATSAPP_TEMPLATES.PICKER.REFRESH_SUCCESS'));
  } catch (error) {
    useAlert(t('WHATSAPP_TEMPLATES.PICKER.REFRESH_ERROR'));
  } finally {
    isRefreshing.value = false;
  }
};
</script>

<template>
  <div
    class="flex w-full flex-col gap-2.5"
    data-testid="whatsapp-templates-picker"
    @keydown="handleKeydown"
  >
    <div class="flex items-center gap-2">
      <div class="min-w-0 flex-1">
        <Input
          v-model="query"
          type="search"
          size="sm"
          autofocus
          data-testid="whatsapp-templates-search"
          :aria-label="t('WHATSAPP_TEMPLATES.PICKER.SEARCH_PLACEHOLDER')"
          :placeholder="t('WHATSAPP_TEMPLATES.PICKER.SEARCH_PLACEHOLDER')"
        />
      </div>
      <Button
        type="button"
        data-testid="whatsapp-templates-refresh"
        color="slate"
        variant="ghost"
        size="sm"
        icon="i-lucide-refresh-ccw"
        :disabled="isRefreshing"
        :is-loading="isRefreshing"
        :aria-label="t('WHATSAPP_TEMPLATES.PICKER.REFRESH_BUTTON')"
        @click="refreshTemplates"
      />
    </div>

    <div
      role="listbox"
      data-testid="whatsapp-templates-list"
      class="-mx-1 max-h-[25rem] overflow-y-auto divide-y divide-n-weak/60 px-1 onelink-scrollbar"
    >
      <div
        v-for="(templateGroup, i) in filteredTemplateGroups"
        :key="templateGroup.name"
      >
        <button
          :ref="el => (itemButtonRefs[i] = el)"
          type="button"
          role="option"
          :aria-selected="activeIndex === i"
          data-testid="whatsapp-template-item"
          class="flex w-full flex-col gap-0.5 rounded-lg px-2.5 py-2 text-left transition-colors cursor-pointer"
          :class="
            activeIndex === i
              ? 'bg-n-alpha-2 dark:bg-n-solid-3'
              : 'hover:bg-n-alpha-1 dark:hover:bg-n-solid-2'
          "
          @focus="activeIndex = i"
          @mouseenter="activeIndex = i"
          @click="selectTemplateGroup(templateGroup)"
        >
          <div class="flex w-full min-w-0 items-center justify-between gap-2">
            <div class="flex min-w-0 items-center gap-1.5">
              <span
                data-testid="whatsapp-template-title"
                class="truncate text-[13px] font-semibold leading-5 text-n-slate-12"
              >
                {{ templateGroup.displayName || templateGroup.name }}
              </span>
              <span
                v-if="templateGroup.displayName"
                data-testid="whatsapp-template-system-name"
                class="truncate font-mono text-[11px] leading-4 text-n-slate-10"
              >
                {{ templateGroup.name }}
              </span>
              <span
                v-if="getMediaTypeIcon(templateGroup.primaryVariant)"
                :class="getMediaTypeIcon(templateGroup.primaryVariant)"
                class="size-3.5 shrink-0 text-n-slate-10"
                aria-hidden="true"
              />
            </div>
            <div class="flex shrink-0 items-center gap-1.5">
              <span
                v-if="formatTemplateMeta(templateGroup)"
                data-testid="whatsapp-template-meta"
                class="inline-flex items-center rounded-md bg-n-alpha-2 px-1.5 py-0.5 text-[11px] font-medium leading-4 text-n-slate-11 whitespace-nowrap"
              >
                {{ formatTemplateMeta(templateGroup) }}
              </span>
              <span
                v-if="templateGroup.variants.length > 1"
                class="size-3.5 shrink-0 text-n-slate-10"
                :class="
                  expandedTemplateName === templateGroup.name
                    ? 'i-lucide-chevron-up'
                    : 'i-lucide-chevron-down'
                "
                aria-hidden="true"
              />
            </div>
          </div>

          <p
            v-if="getTemplateBody(templateGroup.primaryVariant)"
            data-testid="whatsapp-template-body"
            class="mb-0 line-clamp-2 font-sans text-[13px] leading-snug text-n-slate-11"
          >
            {{ getTemplateBody(templateGroup.primaryVariant) }}
          </p>
        </button>

        <div
          v-if="
            templateGroup.variants.length > 1 &&
            expandedTemplateName === templateGroup.name
          "
          class="flex flex-wrap gap-1.5 px-2.5 pb-2 pt-0.5"
        >
          <button
            v-for="variant in templateGroup.variants"
            :key="`${templateGroup.name}-${variant.language}`"
            type="button"
            class="inline-flex items-center rounded-md border border-n-weak bg-n-solid-2 px-2.5 py-1 text-xs font-medium text-n-slate-12 transition-colors hover:border-n-brand hover:text-n-brand cursor-pointer"
            @click.stop="selectVariant(variant)"
          >
            {{ formatLanguageCode(variant.language) || variant.language }}
          </button>
        </div>
      </div>

      <div v-if="!filteredTemplateGroups.length" class="py-8 text-center">
        <div v-if="query && groupedTemplateMessages.length">
          <p class="text-sm text-n-slate-11">
            {{ t('WHATSAPP_TEMPLATES.PICKER.NO_TEMPLATES_FOUND') }}
            <strong class="text-n-slate-12">{{ query }}</strong>
          </p>
        </div>
        <TemplatesEmptyState
          v-else-if="!groupedTemplateMessages.length"
          :inbox-id="inboxId"
        />
      </div>
    </div>
  </div>
</template>

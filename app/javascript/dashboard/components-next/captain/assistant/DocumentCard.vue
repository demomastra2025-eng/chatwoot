<script setup>
import { computed } from 'vue';
import { useToggle } from '@vueuse/core';
import { useI18n } from 'vue-i18n';
import { dynamicTime } from 'shared/helpers/timeHelper';
import { usePolicy } from 'dashboard/composables/usePolicy';
import { usePromptInspectorAccess } from 'dashboard/composables/captain/usePromptInspectorAccess';
import {
  documentLinkIcon,
  formatDocumentLink,
} from 'shared/helpers/documentHelper';

import DropdownMenu from 'dashboard/components-next/dropdown-menu/DropdownMenu.vue';
import Button from 'dashboard/components-next/button/Button.vue';
import Checkbox from 'dashboard/components-next/checkbox/Checkbox.vue';
import Icon from 'dashboard/components-next/icon/Icon.vue';
import { knowledgeAssistantIds, knowledgeVisibility } from './assistantAccess';

const props = defineProps({
  id: {
    type: Number,
    required: true,
  },
  name: {
    type: String,
    default: '',
  },
  visibility: {
    type: String,
    default: 'general',
  },
  assistant: {
    type: Object,
    default: null,
  },
  allowedAssistantIds: { type: Array, default: () => [] },
  restrictedToAssistants: { type: Boolean, default: undefined },
  externalLink: {
    type: String,
    required: true,
  },
  displayUrl: {
    type: String,
    default: '',
  },
  sourceMode: {
    type: String,
    default: 'legacy_url',
  },
  syncStatus: {
    type: String,
    default: 'processing',
  },
  pagesProcessed: {
    type: Number,
    default: 0,
  },
  pagesTotal: {
    type: Number,
    default: null,
  },
  failedUrlsCount: {
    type: Number,
    default: 0,
  },
  embeddingStatusSummary: {
    type: Object,
    default: () => ({}),
  },
  lastError: {
    type: String,
    default: '',
  },
  lastSyncedAt: {
    type: Number,
    default: null,
  },
  createdAt: {
    type: Number,
    required: true,
  },
  fileSize: {
    type: Number,
    default: null,
  },
  contentType: {
    type: String,
    default: '',
  },
  content: {
    type: String,
    default: '',
  },
  sourceTextAvailable: {
    type: Boolean,
    default: false,
  },
  sourceTextBytes: {
    type: Number,
    default: null,
  },
  isSelected: {
    type: Boolean,
    default: false,
  },
  selectable: {
    type: Boolean,
    default: false,
  },
  showSelectionControl: {
    type: Boolean,
    default: false,
  },
  showMenu: {
    type: Boolean,
    default: true,
  },
});

const emit = defineEmits(['action', 'select', 'hover']);
const { checkPermissions } = usePolicy();
const { canInspectPrompts } = usePromptInspectorAccess();
const { t } = useI18n();

const [showActionsDropdown, toggleDropdown] = useToggle();
const modelValue = computed({
  get: () => props.isSelected,
  set: () => emit('select', props.id),
});

const menuItems = computed(() => {
  const allOptions = [
    {
      label: t('CAPTAIN.DOCUMENTS.OPTIONS.VIEW_SOURCE_TEXT'),
      value: 'viewSourceText',
      action: 'viewSourceText',
      icon: 'i-lucide-file-text',
    },
    {
      label: t('CAPTAIN.DOCUMENTS.OPTIONS.VIEW_RELATED_RESPONSES'),
      value: 'viewRelatedQuestions',
      action: 'viewRelatedQuestions',
      icon: 'i-lucide-message-square-text',
    },
  ];

  if (checkPermissions(['administrator'])) {
    if (canInspectPrompts.value) {
      allOptions.push({
        label: t('CAPTAIN.DOCUMENTS.OPTIONS.EDIT_ACCESS'),
        value: 'editAccess',
        action: 'editAccess',
        icon: 'i-lucide-users',
      });
    }
    allOptions.push({
      label: t('CAPTAIN.DOCUMENTS.OPTIONS.RESYNC_DOCUMENT'),
      value: 'resync',
      action: 'resync',
      icon: 'i-lucide-refresh-cw',
    });
    if (!['pdf_upload', 'file_upload'].includes(props.sourceMode)) {
      allOptions.push({
        label: t('CAPTAIN.DOCUMENTS.OPTIONS.REFRESH_CHANGED_ONLY'),
        value: 'refreshChangedOnly',
        action: 'refreshChangedOnly',
        icon: 'i-lucide-scan-search',
      });
    }
    if (props.failedUrlsCount > 0) {
      allOptions.push({
        label: t('CAPTAIN.DOCUMENTS.OPTIONS.RETRY_FAILED'),
        value: 'retryFailed',
        action: 'retryFailed',
        icon: 'i-lucide-rotate-cw',
      });
    }
    allOptions.push({
      label: t('CAPTAIN.DOCUMENTS.OPTIONS.DELETE_DOCUMENT'),
      value: 'delete',
      action: 'delete',
      icon: 'i-lucide-trash',
    });
  }

  return allOptions;
});

const createdAt = computed(() => dynamicTime(props.createdAt));
const syncedAt = computed(() =>
  props.lastSyncedAt ? dynamicTime(props.lastSyncedAt) : ''
);

const rawLinkSource = computed(() =>
  ['pdf_upload', 'file_upload'].includes(props.sourceMode)
    ? props.externalLink
    : props.displayUrl || props.externalLink
);
const displayLink = computed(() => formatDocumentLink(rawLinkSource.value));
const linkIcon = computed(() => documentLinkIcon(rawLinkSource.value));

const fileExtension = computed(() => {
  const candidates = [props.name, props.externalLink, props.displayUrl];
  for (let i = 0; i < candidates.length; i += 1) {
    const clean = String(candidates[i] || '')
      .split(/[?#]/)[0]
      .trim();
    const match = /\.([a-z0-9]{2,8})$/i.exec(clean);
    if (match) return match[1].toLowerCase();
  }
  return '';
});

const fileBadge = computed(() => {
  const ext = fileExtension.value;
  const mime = String(props.contentType || '').toLowerCase();

  if (
    props.sourceMode === 'pdf_upload' ||
    props.sourceMode === 'pdf_url' ||
    ext === 'pdf' ||
    mime.includes('pdf')
  ) {
    return {
      label: 'PDF',
      icon: 'i-lucide-file-text',
      className: 'border-n-ruby-9/20 bg-n-ruby-9/10 text-n-ruby-11',
    };
  }

  if (['doc', 'docx', 'odt', 'rtf'].includes(ext) || mime.includes('word')) {
    return {
      label: ext === 'docx' ? 'DOCX' : 'DOC',
      icon: 'i-lucide-file-text',
      className: 'border-n-blue-9/20 bg-n-blue-9/10 text-n-blue-11',
    };
  }

  if (
    ['xls', 'xlsx', 'csv'].includes(ext) ||
    mime.includes('sheet') ||
    mime.includes('excel') ||
    mime.includes('csv')
  ) {
    return {
      label: ext === 'csv' ? 'CSV' : 'XLS',
      icon: 'i-lucide-file-spreadsheet',
      className: 'border-n-teal-9/20 bg-n-teal-9/10 text-n-teal-11',
    };
  }

  if (
    [
      'jpg',
      'jpeg',
      'png',
      'webp',
      'gif',
      'heic',
      'heif',
      'tiff',
      'tif',
      'bmp',
    ].includes(ext) ||
    mime.startsWith('image/')
  ) {
    return {
      label: 'IMG',
      icon: 'i-lucide-image',
      className: 'border-n-amber-9/20 bg-n-amber-9/10 text-n-amber-11',
    };
  }

  if (
    [
      'txt',
      'text',
      'md',
      'markdown',
      'json',
      'xml',
      'yaml',
      'yml',
      'html',
      'htm',
    ].includes(ext)
  ) {
    return {
      label: ext === 'md' || ext === 'markdown' ? 'MD' : 'TXT',
      icon: 'i-lucide-file-code',
      className: 'border-n-weak bg-n-alpha-2 text-n-slate-11',
    };
  }

  if (
    ['single_page', 'site_import', 'selected_pages', 'legacy_url'].includes(
      props.sourceMode
    )
  ) {
    return {
      label: 'URL',
      icon: 'i-lucide-globe',
      className: 'border-n-brand/20 bg-n-brand/10 text-n-brand',
    };
  }

  return {
    label: 'FILE',
    icon: 'i-lucide-file',
    className: 'border-n-weak bg-n-alpha-2 text-n-slate-11',
  };
});

const formattedSize = computed(() => {
  const bytes = Number(props.fileSize || props.sourceTextBytes || 0);
  if (!bytes || Number.isNaN(bytes)) return '';
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${Math.round(bytes / 1024)} KB`;
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
});

const contentPreview = computed(() => {
  const raw = String(props.content || '')
    .replace(/\s+/g, ' ')
    .trim();
  if (!raw) return '';
  return raw.length > 180 ? `${raw.slice(0, 180)}…` : raw;
});

const statusConfig = computed(() => {
  const map = {
    queued: {
      label: t('CAPTAIN.DOCUMENTS.STATUS.QUEUED'),
      dotClass: 'bg-n-amber-9',
      className: 'bg-n-amber-9/10 text-n-amber-11',
    },
    processing: {
      label: t('CAPTAIN.DOCUMENTS.STATUS.PROCESSING'),
      dotClass: 'bg-n-brand animate-pulse',
      className: 'bg-n-brand/10 text-n-brand',
    },
    completed: {
      label: t('CAPTAIN.DOCUMENTS.STATUS.COMPLETED'),
      dotClass: 'bg-n-teal-9',
      className: 'bg-n-teal-9/10 text-n-teal-11',
    },
    failed: {
      label: t('CAPTAIN.DOCUMENTS.STATUS.FAILED'),
      dotClass: 'bg-n-ruby-9',
      className: 'bg-n-ruby-9/10 text-n-ruby-11',
    },
  };

  return map[props.syncStatus] || map.processing;
});

const sourceModeLabel = computed(() =>
  t(`CAPTAIN.DOCUMENTS.SOURCE_MODE.${props.sourceMode.toUpperCase()}`)
);

const knowledgeAccess = computed(() => ({
  visibility: props.visibility,
  assistant: props.assistant,
  allowed_assistant_ids: props.allowedAssistantIds,
  restricted_to_assistants: props.restrictedToAssistants,
}));
const effectiveVisibility = computed(() =>
  knowledgeVisibility(knowledgeAccess.value)
);
const visibilityLabel = computed(() =>
  effectiveVisibility.value === 'personal'
    ? t('CAPTAIN.KNOWLEDGE_VISIBILITY.OPTIONS.PERSONAL')
    : t('CAPTAIN.KNOWLEDGE_VISIBILITY.OPTIONS.GENERAL')
);
const assistantLabel = computed(() => {
  if (effectiveVisibility.value !== 'personal') return '';
  const ids = knowledgeAssistantIds(knowledgeAccess.value);
  if (
    ids.length &&
    (!props.assistant?.name ||
      ids.length > 1 ||
      !ids.includes(Number(props.assistant.id)))
  )
    return t('CAPTAIN.KNOWLEDGE_VISIBILITY.AGENT_COUNT', {
      count: ids.length,
    });
  if (!props.assistant?.name) return '';

  return t('CAPTAIN.KNOWLEDGE_VISIBILITY.ASSISTANT_BADGE', {
    name: props.assistant.name,
  });
});

const progressLabel = computed(() => {
  if (!props.pagesTotal) return '';

  return `${props.pagesProcessed}/${props.pagesTotal}`;
});

const embeddingHealth = computed(() => {
  const summary = props.embeddingStatusSummary || {};
  const total = Number(summary.total || 0);
  if (!total) return null;

  if (Number(summary.failed || 0) > 0) {
    return {
      label: t('CAPTAIN.DOCUMENTS.META.EMBEDDINGS.FAILED', {
        failed: summary.failed,
        total,
      }),
      className: 'bg-n-ruby-9/10 text-n-ruby-11',
    };
  }

  if (Number(summary.stale || 0) > 0) {
    return {
      label: t('CAPTAIN.DOCUMENTS.META.EMBEDDINGS.STALE', {
        stale: summary.stale,
        total,
      }),
      className: 'bg-n-amber-9/10 text-n-amber-11',
    };
  }

  if (Number(summary.pending || 0) > 0) {
    return {
      label: t('CAPTAIN.DOCUMENTS.META.EMBEDDINGS.PENDING', {
        pending: summary.pending,
        total,
      }),
      className: 'bg-n-amber-9/10 text-n-amber-11',
    };
  }

  return {
    label: t('CAPTAIN.DOCUMENTS.META.EMBEDDINGS.INDEXED', {
      indexed: summary.indexed || total,
      total,
    }),
    className: 'bg-n-teal-9/10 text-n-teal-11',
  };
});

const handleAction = ({ action, value }) => {
  toggleDropdown(false);
  emit('action', { action, value, id: props.id });
};
</script>

<template>
  <article
    data-testid="document-card"
    class="group relative flex flex-col gap-2.5 rounded-xl border border-n-weak bg-n-solid-1 p-4 transition-[border-color,box-shadow,background-color] duration-150 ease-out hover:border-n-strong"
    :class="{
      'border-n-brand/50 bg-n-brand/[0.02]': isSelected,
      'ltr:pl-10 rtl:pr-10': selectable && showSelectionControl,
    }"
    @mouseenter="emit('hover', true)"
    @mouseleave="emit('hover', false)"
  >
    <div
      v-show="selectable && showSelectionControl"
      class="absolute top-5 ltr:left-3.5 rtl:right-3.5"
    >
      <Checkbox v-model="modelValue" />
    </div>

    <div class="flex w-full items-start gap-3.5">
      <div
        data-testid="document-type-badge"
        class="flex size-10 shrink-0 flex-col items-center justify-center rounded-xl border"
        :class="fileBadge.className"
      >
        <Icon :icon="fileBadge.icon" class="size-4" />
        <span
          class="mt-0.5 text-[9px] font-semibold leading-none tracking-wide"
        >
          {{ fileBadge.label }}
        </span>
      </div>

      <div class="min-w-0 flex-1">
        <div class="flex flex-wrap items-center gap-2">
          <h3
            class="m-0 min-w-0 truncate text-sm font-medium leading-5 text-n-slate-12"
            :title="name"
          >
            {{ name }}
          </h3>
          <span
            data-testid="document-status-pill"
            class="inline-flex shrink-0 items-center gap-1.5 rounded-full px-2 py-0.5 text-xs font-medium"
            :class="statusConfig.className"
          >
            <span
              class="size-1.5 rounded-full"
              :class="statusConfig.dotClass"
              aria-hidden="true"
            />
            {{ statusConfig.label }}
          </span>
          <span
            v-if="canInspectPrompts"
            class="rounded-full bg-n-alpha-2 px-2 py-0.5 text-xs font-medium text-n-slate-11"
          >
            {{ visibilityLabel }}
          </span>
          <span
            v-if="canInspectPrompts && assistantLabel"
            class="rounded-full bg-n-blue-9/10 px-2 py-0.5 text-xs font-medium text-n-blue-11"
          >
            {{ assistantLabel }}
          </span>
        </div>

        <p
          v-if="contentPreview"
          data-testid="document-content-preview"
          class="mb-0 mt-1.5 line-clamp-2 cursor-pointer text-xs leading-5 text-n-slate-11 transition-colors hover:text-n-slate-12"
          @click="
            handleAction({ action: 'viewSourceText', value: 'viewSourceText' })
          "
        >
          {{ contentPreview }}
        </p>

        <div
          class="mt-2 flex flex-wrap items-center gap-x-3 gap-y-1 text-xs text-n-slate-10 tabular-nums"
        >
          <span
            v-if="displayLink"
            class="inline-flex min-w-0 max-w-xs items-center gap-1 truncate text-n-slate-11"
          >
            <i :class="linkIcon" class="shrink-0 text-xs" />
            <span class="truncate">{{ displayLink }}</span>
          </span>
          <span class="text-n-slate-10">{{ sourceModeLabel }}</span>
          <span v-if="formattedSize" data-testid="document-file-size">
            {{ formattedSize }}
          </span>
          <span v-if="progressLabel">
            {{ t('CAPTAIN.DOCUMENTS.META.PROGRESS', { value: progressLabel }) }}
          </span>
          <span v-if="failedUrlsCount > 0" class="text-n-ruby-11">
            {{
              t('CAPTAIN.DOCUMENTS.META.FAILED_URLS', {
                count: failedUrlsCount,
              })
            }}
          </span>
          <span
            v-if="embeddingHealth"
            class="rounded-full px-2 py-0.5 text-[11px] font-medium"
            :class="embeddingHealth.className"
          >
            {{ embeddingHealth.label }}
          </span>
          <span v-if="syncedAt">
            {{ t('CAPTAIN.DOCUMENTS.META.SYNCED_AT', { time: syncedAt }) }}
          </span>
          <span>
            {{ t('CAPTAIN.DOCUMENTS.META.CREATED_AT', { time: createdAt }) }}
          </span>
        </div>

        <p
          v-if="lastError"
          class="mb-0 mt-1.5 line-clamp-2 text-xs text-n-ruby-11"
        >
          {{ lastError }}
        </p>
      </div>

      <div v-if="showMenu" class="flex shrink-0 items-center gap-1">
        <Button
          v-if="sourceTextAvailable || contentPreview"
          ghost
          slate
          xs
          icon="i-lucide-file-text"
          :label="t('CAPTAIN.DOCUMENTS.PREVIEW_ACTION')"
          class="hidden sm:inline-flex"
          @click="
            handleAction({ action: 'viewSourceText', value: 'viewSourceText' })
          "
        />
        <div
          v-on-clickaway="() => toggleDropdown(false)"
          class="relative flex items-center"
        >
          <Button
            icon="i-lucide-ellipsis-vertical"
            color="slate"
            size="xs"
            class="rounded-md bg-transparent hover:bg-n-alpha-2"
            @click="toggleDropdown()"
          />
          <DropdownMenu
            v-if="showActionsDropdown"
            :menu-items="menuItems"
            class="mt-1 ltr:right-0 rtl:left-0 top-full min-w-52"
            @action="handleAction($event)"
          />
        </div>
      </div>
    </div>
  </article>
</template>

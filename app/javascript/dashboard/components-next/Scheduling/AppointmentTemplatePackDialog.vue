<script setup>
import { computed, reactive, ref } from 'vue';
import { useI18n } from 'vue-i18n';
import { useAlert } from 'dashboard/composables';
import { useStore } from 'dashboard/composables/store';

import Button from 'dashboard/components-next/button/Button.vue';
import Dialog from 'dashboard/components-next/dialog/Dialog.vue';
import Input from 'dashboard/components-next/input/Input.vue';
import Switch from 'dashboard/components-next/switch/Switch.vue';
import TextArea from 'dashboard/components-next/textarea/TextArea.vue';
import TemplateMasterAPI from 'dashboard/api/scheduling/templateMaster';
import {
  buildWhatsAppTemplatePayload,
  hasDanglingTemplateVariable,
} from 'dashboard/helper/whatsappTemplateLibrary';
import {
  APPOINTMENT_REMINDER_PRESETS,
  APPOINTMENT_SEMANTIC_VARIABLES,
  WHATSAPP_SUPPORTED_CLIENT_LANGUAGES,
  buildAppointmentTemplatePackDrafts,
  normalizeClientLanguageCode,
  serializeSemanticTemplateText,
  validateUtilityTemplateDraft,
} from 'dashboard/helper/appointmentTemplatePresets';

const props = defineProps({
  inboxId: {
    type: Number,
    default: null,
  },
  existingTemplateNames: {
    type: Array,
    default: () => [],
  },
  existingTemplates: {
    type: Array,
    default: () => [],
  },
  defaultCompanyName: {
    type: String,
    default: '',
  },
  accountClientLanguages: {
    type: Array,
    default: () => ['ru', 'kk'],
  },
  defaultBilingual: {
    type: Boolean,
    default: false,
  },
});

const emit = defineEmits(['generated']);

const { t } = useI18n();

const LANGUAGE_SECTION_COPY = {
  templateLanguage: 'Язык шаблона (все языки WhatsApp)',
  bilingualTitle: 'Два языка в одном сообщении',
  bilingualSubtitle: 'Қазақша + Русский через разделитель в одном шаблоне',
};
const store = useStore();

const dialogRef = ref(null);
const isSubmitting = ref(false);
const isGeneratingAi = ref(false);
const aiModelLabel = ref('openai/gpt-6.1-terra');
const submitError = ref('');
const selectedPreviewKey = ref(APPOINTMENT_REMINDER_PRESETS[0].key);

const options = reactive({
  languageMode: 'both',
  selectedLanguage: 'ru',
  includeCompany: true,
  companyNameRu: '',
  companyNameKk: '',
  greetByName: true,
  includeDateTime: true,
  includeSpecialist: true,
  includeService: false,
  confirmationDayBefore: true,
  includeLocationUrl: false,
  locationUrl: '',
});

const customOverrides = reactive({});
const aiGeneratedOverrides = reactive({});

const languageModeOptions = computed(() => {
  const codes = Array.from(
    new Set([
      ...(props.accountClientLanguages?.length
        ? props.accountClientLanguages
        : ['ru', 'kk']),
      'ru',
      'kk',
      ...(options.selectedLanguage ? [options.selectedLanguage] : []),
    ])
  );
  return [
    {
      id: 'both',
      label: t('SCHEDULING.REMINDERS.PACK_MODAL.LANG_BOTH'),
    },
    ...codes.map(code => {
      if (code === 'ru') {
        return {
          id: 'ru',
          label: t('SCHEDULING.REMINDERS.PACK_MODAL.LANG_RU'),
        };
      }
      if (code === 'kk') {
        return {
          id: 'kk',
          label: t('SCHEDULING.REMINDERS.PACK_MODAL.LANG_KK'),
        };
      }
      const found = WHATSAPP_SUPPORTED_CLIENT_LANGUAGES.find(
        item => item.code === code
      );
      return {
        id: code,
        label: found ? `${found.name} (${found.code})` : code.toUpperCase(),
      };
    }),
  ];
});

const isBilingualMode = computed({
  get: () => options.languageMode === 'both',
  set: val => {
    if (val) {
      options.languageMode = 'both';
    } else {
      options.languageMode = options.selectedLanguage || 'ru';
    }
  },
});

const selectLanguageMode = modeId => {
  options.languageMode = modeId;
  if (modeId !== 'both') {
    options.selectedLanguage = modeId;
  }
};

const handleLanguageSelectChange = event => {
  const code = normalizeClientLanguageCode(event.target.value) || 'ru';
  options.selectedLanguage = code;
  if (options.languageMode !== 'both') {
    options.languageMode = code;
  }
};

const existingNameSet = computed(
  () =>
    new Set(
      (props.existingTemplateNames || []).map(name =>
        String(name || '')
          .trim()
          .toLowerCase()
      )
    )
);

const existingTemplatePairSet = computed(() => {
  if (
    !Array.isArray(props.existingTemplates) ||
    !props.existingTemplates.length
  ) {
    return null;
  }
  return new Set(
    props.existingTemplates.map(tpl => {
      const name = String(tpl?.name || '')
        .trim()
        .toLowerCase();
      const lang = normalizeClientLanguageCode(tpl?.language || 'ru') || 'ru';
      return `${name}::${lang}`;
    })
  );
});

const isDraftAlreadyExisting = draft => {
  const name = String(draft?.name || '')
    .trim()
    .toLowerCase();
  const lang = normalizeClientLanguageCode(draft?.language || 'ru') || 'ru';
  if (existingTemplatePairSet.value) {
    return existingTemplatePairSet.value.has(`${name}::${lang}`);
  }
  return existingNameSet.value.has(name);
};

const validateDraftFields = ({
  name,
  bodyText,
  serialized,
  buttons,
  language,
}) => {
  const trimmedName = String(name || '').trim();
  if (!trimmedName) {
    return t('SCHEDULING.REMINDERS.ERRORS.TEMPLATE_NAME_REQUIRED');
  }
  if (!/^[a-z0-9_]+$/.test(trimmedName)) {
    return t('SCHEDULING.REMINDERS.ERRORS.TEMPLATE_NAME_FORMAT');
  }

  const trimmedBody = String(bodyText || '').trim();
  if (!trimmedBody) {
    return t('SCHEDULING.REMINDERS.ERRORS.TEMPLATE_BODY_REQUIRED');
  }
  if (serialized?.error) {
    return serialized.error;
  }
  if (hasDanglingTemplateVariable(trimmedBody)) {
    return t('SCHEDULING.REMINDERS.ERRORS.TEMPLATE_BODY_DANGLING_VAR');
  }

  const hasEmptyButton = (buttons || []).some(
    btn => !String(btn?.text || '').trim()
  );
  if (hasEmptyButton) {
    return t('SCHEDULING.REMINDERS.ERRORS.TEMPLATE_BUTTON_TEXT_REQUIRED');
  }

  const programmatic = validateUtilityTemplateDraft({
    name: trimmedName,
    bodyText: trimmedBody,
    language: language || 'ru',
    category: 'UTILITY',
    buttons,
    bilingual: options.languageMode === 'both',
  });

  if (!programmatic.valid) {
    return programmatic.firstError;
  }

  return '';
};

const baseDrafts = computed(() => buildAppointmentTemplatePackDrafts(options));

const drafts = computed(() =>
  baseDrafts.value.map(baseDraft => {
    const aiDraft = aiGeneratedOverrides[baseDraft.presetKey] || {};
    const override = customOverrides[baseDraft.presetKey] || {};
    const hasNameOverride = override.name !== undefined;
    const hasBodyOverride = override.bodyText !== undefined;
    const hasButtonOverride = override.buttonText !== undefined;

    const name = hasNameOverride
      ? override.name
      : aiDraft.name || baseDraft.name;
    const bodyText = hasBodyOverride
      ? override.bodyText
      : (aiDraft.bodyText ?? baseDraft.bodyText);
    const sourceButtons = aiDraft.buttons?.length
      ? aiDraft.buttons
      : baseDraft.buttons;
    const buttons = sourceButtons.map((btn, idx) =>
      idx === 0 && hasButtonOverride
        ? { ...btn, text: override.buttonText }
        : { ...btn }
    );

    const serialized = serializeSemanticTemplateText(bodyText);
    const semanticKeyMap = Object.fromEntries(
      Object.entries(serialized.semanticMap || {}).map(([idx, item]) => [
        idx,
        item.key,
      ])
    );
    const isCustomized =
      hasNameOverride ||
      hasBodyOverride ||
      hasButtonOverride ||
      Boolean(aiDraft.bodyText);
    const validationError = validateDraftFields({
      name,
      bodyText,
      serialized,
      buttons,
      language: baseDraft.language,
    });

    return {
      ...baseDraft,
      name: String(name || '').trim(),
      rawName: String(name || ''),
      bodyText,
      serializedBodyText: serialized.serializedText,
      bodyExamples: serialized.examples,
      variableBindings: serialized.bindings,
      semanticKeyMap,
      buttons,
      isCustomized,
      validationError,
    };
  })
);

const newDraftsToCreate = computed(() =>
  drafts.value.filter(draft => !isDraftAlreadyExisting(draft))
);

const activePreviewDraft = computed(
  () =>
    drafts.value.find(draft => draft.presetKey === selectedPreviewKey.value) ||
    drafts.value[0]
);

const ensureOverrideEntry = presetKey => {
  if (!customOverrides[presetKey]) {
    customOverrides[presetKey] = {};
  }
  return customOverrides[presetKey];
};

const updateActiveDraftName = value => {
  if (!activePreviewDraft.value) return;
  const entry = ensureOverrideEntry(activePreviewDraft.value.presetKey);
  entry.name = String(value || '')
    .toLowerCase()
    .replace(/[^a-z0-9_]/g, '_');
  submitError.value = '';
};

const updateActiveDraftBody = value => {
  if (!activePreviewDraft.value) return;
  const entry = ensureOverrideEntry(activePreviewDraft.value.presetKey);
  entry.bodyText = String(value ?? '');
  submitError.value = '';
};

const updateActiveDraftButtonText = value => {
  if (!activePreviewDraft.value) return;
  const entry = ensureOverrideEntry(activePreviewDraft.value.presetKey);
  entry.buttonText = String(value ?? '');
  submitError.value = '';
};

const insertVariableIntoActiveDraft = token => {
  if (!activePreviewDraft.value) return;
  const current = String(activePreviewDraft.value.bodyText || '');
  const separator =
    current && !current.endsWith(' ') && !current.endsWith('\n') ? ' ' : '';
  updateActiveDraftBody(`${current}${separator}${token}`);
};

const resetDraftOverride = presetKey => {
  if (!presetKey) return;
  delete customOverrides[presetKey];
  delete aiGeneratedOverrides[presetKey];
  submitError.value = '';
};

const handleGenerateWithAi = async () => {
  isGeneratingAi.value = true;
  submitError.value = '';
  try {
    const targetLang =
      options.languageMode === 'both'
        ? options.selectedLanguage || 'ru'
        : options.languageMode;
    const response = await TemplateMasterAPI.generate({
      language: targetLang,
      bilingual: options.languageMode === 'both',
      options: {
        include_company: options.includeCompany,
        company_name_ru: options.companyNameRu || props.defaultCompanyName,
        company_name_kk: options.companyNameKk || props.defaultCompanyName,
        greet_by_name: options.greetByName,
        include_datetime: options.includeDateTime,
        include_specialist: options.includeSpecialist,
        include_service: options.includeService,
        confirmation_day_before: options.confirmationDayBefore,
        include_location_url: options.includeLocationUrl,
        location_url: options.locationUrl,
      },
    });
    const payload = response?.data?.payload || response?.data || {};
    if (payload.model) {
      aiModelLabel.value = payload.model;
    }
    const scenarioToPresetKey = {
      created_confirmation: 'appointment_created',
      rescheduled_notice: 'appointment_rescheduled',
      cancelled_notice: 'appointment_cancelled',
      reminder_24h: 'appointment_day_before',
      reminder_2h: 'appointment_two_hours_before',
      post_visit_feedback: 'appointment_review_request',
    };
    const templateNameToPresetKey = Object.fromEntries(
      APPOINTMENT_REMINDER_PRESETS.map(p => [p.templateName, p.key])
    );
    const rawDrafts = payload.drafts || payload.templates || [];
    rawDrafts.forEach(aiDraft => {
      const key =
        aiDraft.preset_key ||
        aiDraft.presetKey ||
        scenarioToPresetKey[aiDraft.scenario_key] ||
        templateNameToPresetKey[aiDraft.template_name || aiDraft.name];
      if (!key) return;
      delete customOverrides[key];
      const rawButtons = aiDraft.button_objects || aiDraft.buttons || [];
      const normalizedButtons = Array.isArray(rawButtons)
        ? rawButtons
            .map(btn =>
              typeof btn === 'string'
                ? {
                    type: 'QUICK_REPLY',
                    text: btn.trim(),
                    url: '',
                    example: '',
                    phoneNumber: '',
                  }
                : {
                    type: btn?.type || 'QUICK_REPLY',
                    text: String(btn?.text || '').trim(),
                    url: btn?.url || '',
                    example: btn?.example || '',
                    phoneNumber: btn?.phoneNumber || '',
                  }
            )
            .filter(btn => Boolean(btn.text))
        : [];
      aiGeneratedOverrides[key] = {
        name: aiDraft.name || aiDraft.template_name,
        bodyText: aiDraft.body_text || aiDraft.bodyText || aiDraft.body,
        buttons: normalizedButtons,
      };
    });
  } catch (error) {
    submitError.value =
      error?.response?.data?.error ||
      error?.message ||
      t('SCHEDULING.REMINDERS.PACK_MODAL.ERROR');
  } finally {
    isGeneratingAi.value = false;
  }
};

const suggestNextAvailableName = rawName => {
  const cleanBase =
    String(rawName || 'booking_template')
      .trim()
      .toLowerCase()
      .replace(/_v\d+$/, '') || 'booking_template';
  let version = 2;
  while (existingNameSet.value.has(`${cleanBase}_v${version}`)) {
    version += 1;
  }
  return `${cleanBase}_v${version}`;
};

const suggestedActiveNewName = computed(() =>
  activePreviewDraft.value
    ? suggestNextAvailableName(activePreviewDraft.value.name)
    : ''
);

const bumpActiveDraftName = () => {
  if (!activePreviewDraft.value) return;
  updateActiveDraftName(suggestedActiveNewName.value);
};

const renderExamplePreview = draft => {
  if (!draft) return '';
  let text = String(draft.serializedBodyText || '');
  Object.entries(draft.bodyExamples || {}).forEach(([key, exampleVal]) => {
    text = text.replaceAll(`{{${key}}}`, exampleVal);
  });
  return text;
};

const open = () => {
  submitError.value = '';
  if (!options.companyNameRu && props.defaultCompanyName) {
    options.companyNameRu = props.defaultCompanyName;
    options.companyNameKk = props.defaultCompanyName;
  }
  if (props.accountClientLanguages?.length) {
    const primary =
      normalizeClientLanguageCode(props.accountClientLanguages[0]) || 'ru';
    options.selectedLanguage = primary;
    if (props.defaultBilingual) {
      options.languageMode = 'both';
    }
  }
  dialogRef.value?.open();
};

const close = () => {
  dialogRef.value?.close();
};

const handleGenerate = async () => {
  if (!props.inboxId) {
    submitError.value = t('SCHEDULING.REMINDERS.ERRORS.INBOX_REQUIRED');
    return;
  }

  if (
    options.includeLocationUrl &&
    !/^https?:\/\/\S+/i.test(String(options.locationUrl || '').trim())
  ) {
    submitError.value = t('SCHEDULING.REMINDERS.ERRORS.INVALID_LOCATION_URL');
    return;
  }

  const targets = newDraftsToCreate.value;
  const invalidDraft = targets.find(draft => Boolean(draft.validationError));
  if (invalidDraft) {
    selectedPreviewKey.value = invalidDraft.presetKey;
    submitError.value = invalidDraft.validationError;
    return;
  }

  submitError.value = '';
  isSubmitting.value = true;

  try {
    await targets.reduce(async (previousPromise, draft) => {
      await previousPromise;
      const payload = buildWhatsAppTemplatePayload(draft);
      await store.dispatch('inboxes/createWhatsAppTemplate', {
        inboxId: props.inboxId,
        template: payload,
      });
    }, Promise.resolve());
    const createdCount = targets.length;

    useAlert(
      createdCount > 0
        ? t('SCHEDULING.REMINDERS.PACK_MODAL.SUCCESS', { count: createdCount })
        : t('SCHEDULING.REMINDERS.PACK_MODAL.ALREADY_EXISTS_NOTICE')
    );

    emit('generated', {
      drafts: drafts.value,
      createdCount,
    });
    close();
  } catch (error) {
    submitError.value =
      error?.response?.data?.error ||
      error?.message ||
      t('SCHEDULING.REMINDERS.PACK_MODAL.ERROR');
  } finally {
    isSubmitting.value = false;
  }
};

defineExpose({
  open,
  close,
});
</script>

<template>
  <Dialog
    ref="dialogRef"
    width="4xl"
    :title="t('SCHEDULING.REMINDERS.PACK_MODAL.TITLE')"
    :description="t('SCHEDULING.REMINDERS.PACK_MODAL.DESCRIPTION')"
    :show-cancel-button="false"
    :show-confirm-button="false"
    overflow-y-auto
  >
    <div class="space-y-6">
      <div class="space-y-3">
        <div class="flex flex-wrap items-center justify-between gap-2">
          <label class="block text-sm font-medium text-n-slate-12">
            {{ t('SCHEDULING.REMINDERS.PACK_MODAL.LANGUAGE_LABEL') }}
          </label>
          <Button
            data-testid="generate-ai-templates-btn"
            size="xs"
            variant="faded"
            icon="i-lucide-sparkles"
            :label="`Сгенерировать через ИИ (${aiModelLabel})`"
            :is-loading="isGeneratingAi"
            @click="handleGenerateWithAi"
          />
        </div>

        <div class="grid grid-cols-1 gap-2 sm:grid-cols-3">
          <button
            v-for="mode in languageModeOptions"
            :key="mode.id"
            type="button"
            :data-testid="`lang-mode-${mode.id}`"
            class="flex items-center justify-center rounded-xl border px-3 py-2.5 text-sm font-medium transition-colors"
            :class="
              options.languageMode === mode.id
                ? 'border-n-brand bg-n-brand/10 text-n-brand'
                : 'border-n-weak bg-n-alpha-black2 text-n-slate-12 hover:border-n-slate-6'
            "
            @click="selectLanguageMode(mode.id)"
          >
            {{ mode.label }}
          </button>
        </div>

        <div
          class="grid grid-cols-1 gap-3 rounded-xl border border-n-weak bg-n-alpha-black2 p-3 sm:grid-cols-2"
        >
          <label class="block text-xs font-medium text-n-slate-12">
            {{ LANGUAGE_SECTION_COPY.templateLanguage }}
            <select
              data-testid="pack-language-select"
              :value="options.selectedLanguage"
              class="mt-1 w-full rounded-lg border border-n-weak bg-n-surface-1 px-2.5 py-1.5 text-sm text-n-slate-12"
              @change="handleLanguageSelectChange"
            >
              <option
                v-for="lang in WHATSAPP_SUPPORTED_CLIENT_LANGUAGES"
                :key="lang.code"
                :value="lang.code"
              >
                {{ lang.name }} ({{ lang.code }})
              </option>
            </select>
          </label>

          <div class="flex items-center justify-between gap-3 pt-2 sm:pt-4">
            <div>
              <p class="mb-0 text-xs font-medium text-n-slate-12">
                {{ LANGUAGE_SECTION_COPY.bilingualTitle }}
              </p>
              <p class="mb-0 text-[11px] text-n-slate-11">
                {{ LANGUAGE_SECTION_COPY.bilingualSubtitle }}
              </p>
            </div>
            <Switch
              v-model="isBilingualMode"
              data-testid="pack-bilingual-switch"
            />
          </div>
        </div>
      </div>

      <div
        class="rounded-xl border border-n-weak bg-n-alpha-black2 p-4 space-y-4"
      >
        <div class="flex items-center justify-between gap-3">
          <div>
            <p class="mb-0 text-sm font-medium text-n-slate-12">
              {{ t('SCHEDULING.REMINDERS.PACK_MODAL.INCLUDE_COMPANY') }}
            </p>
            <p class="mb-0 text-xs text-n-slate-11">
              {{ t('SCHEDULING.REMINDERS.PACK_MODAL.INCLUDE_COMPANY_HINT') }}
            </p>
          </div>
          <Switch v-model="options.includeCompany" />
        </div>

        <div
          v-if="options.includeCompany"
          class="grid grid-cols-1 gap-3 sm:grid-cols-2"
        >
          <Input
            v-if="options.languageMode !== 'kk'"
            v-model="options.companyNameRu"
            :label="t('SCHEDULING.REMINDERS.PACK_MODAL.COMPANY_NAME_RU')"
            :placeholder="
              t('SCHEDULING.REMINDERS.PACK_MODAL.COMPANY_NAME_PLACEHOLDER')
            "
          />
          <Input
            v-if="options.languageMode !== 'ru'"
            v-model="options.companyNameKk"
            :label="t('SCHEDULING.REMINDERS.PACK_MODAL.COMPANY_NAME_KK')"
            :placeholder="
              t('SCHEDULING.REMINDERS.PACK_MODAL.COMPANY_NAME_PLACEHOLDER')
            "
          />
        </div>
      </div>

      <div class="grid grid-cols-1 gap-3 sm:grid-cols-2">
        <div
          class="flex items-center justify-between gap-3 rounded-xl border border-n-weak px-3.5 py-2.5"
        >
          <span class="text-sm text-n-slate-12">
            {{ t('SCHEDULING.REMINDERS.PACK_MODAL.GREET_BY_NAME') }}
          </span>
          <Switch v-model="options.greetByName" />
        </div>

        <div
          class="flex items-center justify-between gap-3 rounded-xl border border-n-weak px-3.5 py-2.5"
        >
          <span class="text-sm text-n-slate-12">
            {{ t('SCHEDULING.REMINDERS.PACK_MODAL.INCLUDE_DATETIME') }}
          </span>
          <Switch v-model="options.includeDateTime" />
        </div>

        <div
          class="flex items-center justify-between gap-3 rounded-xl border border-n-weak px-3.5 py-2.5"
        >
          <span class="text-sm text-n-slate-12">
            {{ t('SCHEDULING.REMINDERS.PACK_MODAL.INCLUDE_SPECIALIST') }}
          </span>
          <Switch v-model="options.includeSpecialist" />
        </div>

        <div
          class="flex items-center justify-between gap-3 rounded-xl border border-n-weak px-3.5 py-2.5"
        >
          <span class="text-sm text-n-slate-12">
            {{ t('SCHEDULING.REMINDERS.PACK_MODAL.INCLUDE_SERVICE') }}
          </span>
          <Switch v-model="options.includeService" />
        </div>

        <div
          class="flex items-center justify-between gap-3 rounded-xl border border-n-weak px-3.5 py-2.5 sm:col-span-2"
        >
          <div>
            <p class="mb-0 text-sm font-medium text-n-slate-12">
              {{ t('SCHEDULING.REMINDERS.PACK_MODAL.CONFIRMATION_BUTTON') }}
            </p>
            <p class="mb-0 text-xs text-n-slate-11">
              {{
                t('SCHEDULING.REMINDERS.PACK_MODAL.CONFIRMATION_BUTTON_HINT')
              }}
            </p>
          </div>
          <Switch v-model="options.confirmationDayBefore" />
        </div>

        <div
          class="flex flex-col gap-3 rounded-xl border border-n-weak px-3.5 py-2.5 sm:col-span-2"
        >
          <div class="flex items-center justify-between gap-3">
            <span class="text-sm text-n-slate-12">
              {{ t('SCHEDULING.REMINDERS.PACK_MODAL.INCLUDE_LOCATION_URL') }}
            </span>
            <Switch v-model="options.includeLocationUrl" />
          </div>
          <Input
            v-if="options.includeLocationUrl"
            v-model="options.locationUrl"
            type="url"
            :label="t('SCHEDULING.REMINDERS.PACK_MODAL.LOCATION_URL_LABEL')"
            :placeholder="
              t('SCHEDULING.REMINDERS.PACK_MODAL.LOCATION_URL_LABEL')
            "
          />
        </div>
      </div>

      <div class="space-y-3 border-t border-n-weak pt-4">
        <div class="flex items-center justify-between gap-2">
          <p class="mb-0 text-sm font-medium text-n-slate-12">
            {{ t('SCHEDULING.REMINDERS.PACK_MODAL.PREVIEW_SECTION') }}
          </p>
          <span class="text-xs text-n-slate-11">
            {{
              t('SCHEDULING.REMINDERS.PACK_MODAL.READY_COUNT', {
                count: newDraftsToCreate.length,
                total: drafts.length,
              })
            }}
          </span>
        </div>

        <div class="flex flex-wrap gap-1.5">
          <button
            v-for="draft in drafts"
            :key="draft.presetKey"
            type="button"
            :data-testid="`pack-tab-${draft.presetKey}`"
            class="inline-flex items-center gap-1.5 rounded-lg border px-2.5 py-1.5 text-xs font-medium transition-colors"
            :class="
              selectedPreviewKey === draft.presetKey
                ? 'border-n-brand bg-n-brand/10 text-n-brand'
                : 'border-n-weak bg-n-alpha-black2 text-n-slate-11 hover:text-n-slate-12'
            "
            @click="selectedPreviewKey = draft.presetKey"
          >
            <span>{{
              t(`SCHEDULING.REMINDERS.PRESETS.${draft.presetKey}.TITLE`)
            }}</span>
            <span
              v-if="draft.isCustomized"
              class="rounded bg-n-brand/15 px-1.5 py-0.5 text-[10px] text-n-brand"
            >
              {{ t('SCHEDULING.REMINDERS.PACK_MODAL.CUSTOMIZED_BADGE') }}
            </span>
            <span
              v-if="isDraftAlreadyExisting(draft)"
              class="rounded bg-n-teal-9/15 px-1.5 py-0.5 text-[10px] text-n-teal-11"
            >
              {{ t('SCHEDULING.REMINDERS.PACK_MODAL.EXISTS_BADGE') }}
            </span>
            <span
              v-if="draft.validationError"
              class="size-2 rounded-full bg-n-ruby-9"
            />
          </button>
        </div>

        <div
          v-if="activePreviewDraft"
          class="grid grid-cols-1 gap-4 rounded-xl border border-n-weak bg-n-alpha-black2 p-4 lg:grid-cols-12"
        >
          <div class="space-y-3 lg:col-span-7">
            <div class="flex items-center justify-between gap-2">
              <p
                class="mb-0 text-xs font-semibold uppercase tracking-wide text-n-slate-11"
              >
                {{ t('SCHEDULING.REMINDERS.PACK_MODAL.EDIT_TEMPLATE_TITLE') }}
              </p>
              <button
                v-if="activePreviewDraft.isCustomized"
                type="button"
                data-testid="reset-active-template-btn"
                class="inline-flex items-center gap-1 text-xs font-medium text-n-brand hover:underline"
                @click="resetDraftOverride(activePreviewDraft.presetKey)"
              >
                <span class="i-lucide-rotate-ccw size-3" />
                <span>{{
                  t('SCHEDULING.REMINDERS.PACK_MODAL.RESET_TEMPLATE')
                }}</span>
              </button>
            </div>

            <Input
              data-testid="pack-template-name-input"
              :model-value="activePreviewDraft.rawName"
              :label="t('SCHEDULING.REMINDERS.PACK_MODAL.TEMPLATE_NAME_LABEL')"
              @update:model-value="updateActiveDraftName"
            />

            <div
              v-if="isDraftAlreadyExisting(activePreviewDraft)"
              class="flex flex-wrap items-center justify-between gap-2 rounded-xl border border-n-amber-9/30 bg-n-amber-9/10 px-3 py-2 text-xs text-n-amber-11"
            >
              <span>{{
                t('SCHEDULING.REMINDERS.PACK_MODAL.EXISTS_EDIT_HINT')
              }}</span>
              <button
                type="button"
                data-testid="bump-template-name-btn"
                class="shrink-0 rounded-lg bg-n-amber-9/20 px-2.5 py-1 font-medium text-n-amber-11 hover:bg-n-amber-9/30"
                @click="bumpActiveDraftName"
              >
                {{
                  t('SCHEDULING.REMINDERS.PACK_MODAL.BUMP_TEMPLATE_NAME', {
                    name: suggestedActiveNewName,
                  })
                }}
              </button>
            </div>

            <div class="space-y-1.5">
              <span class="block text-xs font-medium text-n-slate-11">
                {{ t('SCHEDULING.REMINDERS.PACK_MODAL.INSERT_VARIABLE_LABEL') }}
              </span>
              <div class="flex flex-wrap items-center gap-1.5">
                <button
                  v-for="semVar in APPOINTMENT_SEMANTIC_VARIABLES"
                  :key="semVar.key"
                  type="button"
                  data-testid="pack-variable-chip"
                  class="inline-flex items-center gap-1 rounded-lg border border-n-weak bg-n-solid-2 px-2 py-1 text-xs font-medium text-n-slate-12 transition-colors hover:border-n-brand/60 hover:bg-n-brand/10 hover:text-n-brand"
                  @click="insertVariableIntoActiveDraft(semVar.token)"
                >
                  <span class="i-lucide-plus size-3" />
                  <span>{{ t(semVar.labelKey, semVar.defaultLabel) }}</span>
                  <span class="font-mono text-[10px] opacity-70">{{
                    semVar.token
                  }}</span>
                </button>
              </div>
            </div>

            <div class="space-y-1">
              <TextArea
                data-testid="pack-template-body-input"
                :model-value="activePreviewDraft.bodyText"
                :label="
                  t('SCHEDULING.REMINDERS.PACK_MODAL.TEMPLATE_BODY_LABEL')
                "
                auto-height
                @update:model-value="updateActiveDraftBody"
              />
              <p class="mb-0 text-[11px] text-n-slate-11">
                {{ t('SCHEDULING.REMINDERS.PACK_MODAL.TEMPLATE_BODY_HINT') }}
              </p>
            </div>

            <Input
              v-if="activePreviewDraft.buttons.length"
              data-testid="pack-template-button-text-input"
              :model-value="activePreviewDraft.buttons[0].text"
              :label="t('SCHEDULING.REMINDERS.PACK_MODAL.BUTTON_TEXT_LABEL')"
              @update:model-value="updateActiveDraftButtonText"
            />

            <div
              v-if="activePreviewDraft.validationError"
              data-testid="pack-template-validation-error"
              class="rounded-xl bg-n-ruby-9/10 px-3 py-2 text-xs text-n-ruby-11"
            >
              {{ activePreviewDraft.validationError }}
            </div>
          </div>

          <div
            class="flex flex-col justify-between rounded-xl border border-n-weak bg-n-alpha-black2 dark:bg-n-solid-3 p-4 lg:col-span-5"
          >
            <div>
              <div
                class="mb-2.5 flex items-center justify-between text-xs text-n-slate-11"
              >
                <span class="font-medium">{{
                  t('SCHEDULING.REMINDERS.PACK_MODAL.LIVE_PREVIEW_LABEL')
                }}</span>
                <span class="font-mono">{{
                  `${activePreviewDraft.category} · ${activePreviewDraft.language.toUpperCase()}`
                }}</span>
              </div>
              <div
                class="rounded-xl rounded-tl-sm border border-n-weak bg-n-solid-1 dark:bg-n-solid-2 p-3.5 shadow-sm"
              >
                <p
                  data-testid="pack-template-live-preview"
                  class="mb-0 whitespace-pre-line text-sm leading-relaxed text-n-slate-12"
                >
                  {{ renderExamplePreview(activePreviewDraft) }}
                </p>
                <div
                  v-if="activePreviewDraft.buttons.length"
                  class="mt-3 border-t border-n-weak pt-2 flex flex-col gap-1.5"
                >
                  <div
                    v-for="(btn, idx) in activePreviewDraft.buttons"
                    :key="idx"
                    class="flex items-center justify-center gap-1.5 rounded-lg bg-n-alpha-black2 py-1.5 text-xs font-medium text-n-brand"
                  >
                    <span
                      :class="
                        btn.type === 'URL'
                          ? 'i-lucide-external-link size-3.5'
                          : 'i-lucide-reply size-3.5'
                      "
                    />
                    <span>{{ btn.text }}</span>
                  </div>
                </div>
              </div>
            </div>

            <div
              class="mt-3 flex items-center justify-between text-[11px] text-n-slate-11"
            >
              <span class="font-mono truncate">{{
                activePreviewDraft.name
              }}</span>
            </div>
          </div>
        </div>
      </div>

      <div v-if="submitError" class="rounded-xl bg-n-ruby-9/10 p-3">
        <p class="mb-0 text-sm text-n-ruby-11">
          {{ submitError }}
        </p>
      </div>
    </div>

    <template #footer>
      <div class="flex items-center justify-end gap-3">
        <Button
          variant="faded"
          color="slate"
          :label="t('DIALOG.BUTTONS.CANCEL')"
          :disabled="isSubmitting"
          @click="close"
        />
        <Button
          data-testid="submit-template-pack-btn"
          :label="
            newDraftsToCreate.length
              ? t('SCHEDULING.REMINDERS.PACK_MODAL.SUBMIT', {
                  count: newDraftsToCreate.length,
                })
              : t('SCHEDULING.REMINDERS.PACK_MODAL.APPLY_EXISTING')
          "
          :is-loading="isSubmitting"
          @click="handleGenerate"
        />
      </div>
    </template>
  </Dialog>
</template>

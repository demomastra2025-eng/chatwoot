<script setup>
import { computed, reactive, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import { useAlert } from 'dashboard/composables';
import { useStore } from 'dashboard/composables/store';

import Button from 'dashboard/components-next/button/Button.vue';
import ComboBox from 'dashboard/components-next/combobox/ComboBox.vue';
import Dialog from 'dashboard/components-next/dialog/Dialog.vue';
import Input from 'dashboard/components-next/input/Input.vue';
import TextArea from 'dashboard/components-next/textarea/TextArea.vue';
import languages from 'dashboard/components/widgets/conversation/advancedFilterItems/languages.js';
import { uploadWhatsAppTemplateMedia } from 'dashboard/helper/uploadHelper';
import WhatsAppTemplateCarouselEditor from './WhatsAppTemplateCarouselEditor.vue';
import {
  buildFormFromWhatsAppTemplate,
  buildWhatsAppTemplatePayload,
  createEmptyCarouselCard,
  createEmptyTemplateButton,
  createEmptyWhatsAppTemplateForm,
  DEFAULT_TEMPLATE_LANGUAGE,
  extractSequentialTemplateVariables,
  hasDanglingTemplateVariable,
  MAX_CAROUSEL_BUTTONS,
  MAX_CAROUSEL_CARDS,
  MAX_TEMPLATE_BUTTONS,
  MIN_CAROUSEL_CARDS,
  TEMPLATE_BUTTON_TYPE_OPTIONS,
  TEMPLATE_CATEGORY_OPTIONS,
  TEMPLATE_HEADER_TYPE_OPTIONS,
} from 'dashboard/helper/whatsappTemplateLibrary';
import { APPOINTMENT_SEMANTIC_VARIABLES } from 'dashboard/helper/appointmentTemplatePresets';

const props = defineProps({
  inboxId: {
    type: Number,
    required: true,
  },
});

const emit = defineEmits(['created', 'updated']);

const { t } = useI18n();
const store = useStore();
const PHONE_NUMBER_PATTERN = /^\+[1-9]\d{1,14}$/;

const dialogRef = ref(null);
const mediaFileInputRef = ref(null);
const isSubmitting = ref(false);
const isUploadingMedia = ref(false);
const isUploadingCarouselMedia = ref(false);
const selectedMediaFileName = ref('');
const submitError = ref('');
const form = reactive(createEmptyWhatsAppTemplateForm());
const editingVariant = ref(null);
const initialEditMetaSnapshot = ref('');
let mediaUploadGeneration = 0;

const isEditMode = computed(() => Boolean(editingVariant.value));
const editingStatus = computed(() =>
  String(editingVariant.value?.status || '').toUpperCase()
);
const isApprovedEdit = computed(
  () => isEditMode.value && editingStatus.value === 'APPROVED'
);
const existingMediaHeaderType = computed(() => {
  const header = Array.isArray(editingVariant.value?.components)
    ? editingVariant.value.components.find(c => c?.type === 'HEADER')
    : null;
  const handle = Array.isArray(header?.example?.header_handle)
    ? header.example.header_handle[0]
    : '';
  return handle ? String(header?.format || '').toLowerCase() : '';
});

function syncExampleMap(currentMap, variables, fallbackExamples = {}) {
  return Object.fromEntries(
    variables.map(variable => [
      variable,
      currentMap?.[variable] || fallbackExamples?.[variable] || '',
    ])
  );
}

const insertSemanticVariable = token => {
  const current = String(form.bodyText || '');
  const separator =
    current && !current.endsWith(' ') && !current.endsWith('\n') ? ' ' : '';
  form.bodyText = `${current}${separator}${token}`;
};

function placeholderToken(variable) {
  return `{{${variable}}}`;
}

const exampleVariables = Object.freeze({
  firstVariable: placeholderToken(1),
  secondVariable: placeholderToken(2),
});

const languageOptions = computed(() =>
  languages.map(({ id, name }) => ({
    value: id,
    label: `${name} (${id})`,
  }))
);

const categoryOptions = computed(() => [
  {
    ...TEMPLATE_CATEGORY_OPTIONS[0],
    label: t('WHATSAPP_TEMPLATES.MANAGEMENT.CATEGORY_OPTIONS.UTILITY'),
  },
  {
    ...TEMPLATE_CATEGORY_OPTIONS[1],
    label: t('WHATSAPP_TEMPLATES.MANAGEMENT.CATEGORY_OPTIONS.MARKETING'),
  },
  {
    ...TEMPLATE_CATEGORY_OPTIONS[2],
    label: t('WHATSAPP_TEMPLATES.MANAGEMENT.CATEGORY_OPTIONS.AUTHENTICATION'),
  },
]);

const headerTypeOptions = computed(() => [
  {
    ...TEMPLATE_HEADER_TYPE_OPTIONS[0],
    label: t('WHATSAPP_TEMPLATES.MANAGEMENT.HEADER_OPTIONS.NONE'),
  },
  {
    ...TEMPLATE_HEADER_TYPE_OPTIONS[1],
    label: t('WHATSAPP_TEMPLATES.MANAGEMENT.HEADER_OPTIONS.TEXT'),
  },
  {
    ...TEMPLATE_HEADER_TYPE_OPTIONS[2],
    label: t('WHATSAPP_TEMPLATES.MANAGEMENT.HEADER_OPTIONS.IMAGE'),
  },
  {
    ...TEMPLATE_HEADER_TYPE_OPTIONS[3],
    label: t('WHATSAPP_TEMPLATES.MANAGEMENT.HEADER_OPTIONS.VIDEO'),
  },
  {
    ...TEMPLATE_HEADER_TYPE_OPTIONS[4],
    label: t('WHATSAPP_TEMPLATES.MANAGEMENT.HEADER_OPTIONS.DOCUMENT'),
  },
]);

const buttonTypeOptions = computed(() => [
  {
    ...TEMPLATE_BUTTON_TYPE_OPTIONS[0],
    label: t('WHATSAPP_TEMPLATES.MANAGEMENT.BUTTON_OPTIONS.QUICK_REPLY'),
  },
  {
    ...TEMPLATE_BUTTON_TYPE_OPTIONS[1],
    label: t('WHATSAPP_TEMPLATES.MANAGEMENT.BUTTON_OPTIONS.URL'),
  },
  {
    ...TEMPLATE_BUTTON_TYPE_OPTIONS[2],
    label: t('WHATSAPP_TEMPLATES.MANAGEMENT.BUTTON_OPTIONS.COPY_CODE'),
  },
  {
    ...TEMPLATE_BUTTON_TYPE_OPTIONS[3],
    label: t('WHATSAPP_TEMPLATES.MANAGEMENT.BUTTON_OPTIONS.PHONE_NUMBER'),
  },
  {
    ...TEMPLATE_BUTTON_TYPE_OPTIONS[4],
    label: t('WHATSAPP_TEMPLATES.MANAGEMENT.BUTTON_OPTIONS.CATALOG'),
  },
  {
    ...TEMPLATE_BUTTON_TYPE_OPTIONS[5],
    label: t('WHATSAPP_TEMPLATES.MANAGEMENT.BUTTON_OPTIONS.FLOW'),
  },
]);

const flowActionOptions = computed(() => [
  {
    value: 'data_exchange',
    label: t('WHATSAPP_TEMPLATES.MANAGEMENT.FLOW.ACTION_DATA_EXCHANGE'),
  },
  {
    value: 'navigate',
    label: t('WHATSAPP_TEMPLATES.MANAGEMENT.FLOW.ACTION_NAVIGATE'),
  },
]);

const publishedInboxFlows = computed(() => {
  const inbox = store.getters['inboxes/getInbox']?.(props.inboxId) || {};
  const flows =
    store.getters['inboxes/getWhatsAppFlows']?.(props.inboxId) ||
    inbox?.provider_config?.whatsapp_flows?.flows ||
    inbox?.whatsapp_flows?.flows;
  if (!Array.isArray(flows)) return [];

  return flows.filter(
    flow => flow?.id && String(flow?.status || '').toUpperCase() === 'PUBLISHED'
  );
});

const buttonUsesText = buttonType => buttonType !== 'COPY_CODE';
const buttonUsesUrl = buttonType => buttonType === 'URL';
const buttonUsesCopyCode = buttonType => buttonType === 'COPY_CODE';
const buttonUsesPhoneNumber = buttonType => buttonType === 'PHONE_NUMBER';
const buttonUsesCatalog = buttonType => buttonType === 'CATALOG';
const buttonUsesFlow = buttonType => buttonType === 'FLOW';

const isAuthentication = computed(() => form.category === 'AUTHENTICATION');
const isStandardTemplate = computed(
  () => !isAuthentication.value && !form.isCarousel
);
const hasMediaHeader = computed(() =>
  ['image', 'video', 'document'].includes(form.headerType)
);
const hasPendingMediaUpload = computed(
  () => isUploadingMedia.value || isUploadingCarouselMedia.value
);
const mediaFileAccept = computed(
  () =>
    ({
      image: 'image/jpeg,image/png',
      video: 'video/mp4',
      document: 'application/pdf',
    })[form.headerType] || ''
);

const bodyVariableInfo = computed(() =>
  extractSequentialTemplateVariables(form.bodyText)
);
const headerVariableInfo = computed(() =>
  form.headerType === 'text'
    ? extractSequentialTemplateVariables(form.headerText)
    : { variables: [], error: '' }
);

const appendCarouselButtonErrors = (button, index, errors) => {
  if (!button.text.trim()) {
    errors.push(
      t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.BUTTON_TEXT_REQUIRED', {
        index,
      })
    );
  }

  if (buttonUsesUrl(button.type)) {
    const urlVariableInfo = extractSequentialTemplateVariables(button.url);
    if (!button.url.trim()) {
      errors.push(
        t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.BUTTON_URL_REQUIRED', {
          index,
        })
      );
    }
    if (urlVariableInfo.error) {
      errors.push(
        t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.BUTTON_URL_INVALID', {
          index,
        })
      );
    }
    if (urlVariableInfo.variables.length > 1) {
      errors.push(
        t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.BUTTON_URL_SINGLE_VARIABLE', {
          index,
        })
      );
    }
    if (
      urlVariableInfo.variables.length === 1 &&
      !/{{\s*\d+\s*}}$/.test(button.url.trim())
    ) {
      errors.push(
        t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.BUTTON_URL_SUFFIX', {
          index,
        })
      );
    }
    if (urlVariableInfo.variables.length === 1 && !button.example.trim()) {
      errors.push(
        t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.BUTTON_EXAMPLE_REQUIRED', {
          index,
        })
      );
    }
  }

  if (buttonUsesPhoneNumber(button.type)) {
    if (!button.phoneNumber.trim()) {
      errors.push(
        t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.BUTTON_PHONE_NUMBER_REQUIRED', {
          index,
        })
      );
    } else if (!PHONE_NUMBER_PATTERN.test(button.phoneNumber.trim())) {
      errors.push(
        t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.BUTTON_PHONE_NUMBER_INVALID', {
          index,
        })
      );
    }
  }
};

const validationErrors = computed(() => {
  const errors = [];

  if (!form.name.trim()) {
    errors.push(t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.NAME_REQUIRED'));
  } else if (!/^[a-z0-9_]+$/.test(form.name.trim())) {
    errors.push(t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.NAME_FORMAT'));
  }

  if (isAuthentication.value) {
    const expirationMinutes = Number(form.codeExpirationMinutes);
    if (
      !Number.isInteger(expirationMinutes) ||
      expirationMinutes < 1 ||
      expirationMinutes > 90
    ) {
      errors.push(
        t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.AUTH_EXPIRATION_RANGE')
      );
    }

    return [...new Set(errors)];
  }

  if (!form.bodyText.trim()) {
    errors.push(t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.BODY_REQUIRED'));
  }

  if (bodyVariableInfo.value.error) {
    errors.push(bodyVariableInfo.value.error);
  }

  if (hasDanglingTemplateVariable(form.bodyText)) {
    errors.push(
      t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.BODY_VARIABLE_POSITION')
    );
  }

  bodyVariableInfo.value.variables.forEach(variable => {
    if (!String(form.bodyExamples?.[variable] || '').trim()) {
      errors.push(
        t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.BODY_EXAMPLE_REQUIRED', {
          variable: placeholderToken(variable),
        })
      );
    }
  });

  if (form.isCarousel) {
    if (form.category !== 'MARKETING') {
      errors.push(
        t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.CAROUSEL_MARKETING_ONLY')
      );
    }
    if (
      form.carouselCards.length < MIN_CAROUSEL_CARDS ||
      form.carouselCards.length > MAX_CAROUSEL_CARDS
    ) {
      errors.push(
        t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.CAROUSEL_CARD_LIMIT')
      );
    }

    const cardSignatures = form.carouselCards.map(card =>
      [
        card.bodyText.trim() ? 'BODY' : '',
        ...card.buttons.map(button => button.type),
      ].join('|')
    );
    if (new Set(cardSignatures).size > 1) {
      errors.push(t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.CAROUSEL_STRUCTURE'));
    }

    form.carouselCards.forEach((card, cardIndex) => {
      const visibleCardIndex = cardIndex + 1;

      if (!['image', 'video'].includes(card.headerType)) {
        errors.push(
          t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.CAROUSEL_HEADER_TYPE', {
            index: visibleCardIndex,
          })
        );
      }
      if (!card.sampleMediaUrl.trim() && !card.sampleMediaBlobId.trim()) {
        errors.push(
          t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.CAROUSEL_MEDIA_REQUIRED', {
            index: visibleCardIndex,
          })
        );
      }
      if (card.bodyText.trim().length > 160) {
        errors.push(
          t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.CAROUSEL_BODY_LENGTH', {
            index: visibleCardIndex,
          })
        );
      }

      const cardVariableInfo = extractSequentialTemplateVariables(
        card.bodyText
      );
      if (cardVariableInfo.error) errors.push(cardVariableInfo.error);
      if (hasDanglingTemplateVariable(card.bodyText)) {
        errors.push(
          t(
            'WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.CAROUSEL_BODY_VARIABLE_POSITION',
            { index: visibleCardIndex }
          )
        );
      }
      cardVariableInfo.variables.forEach(variable => {
        if (!String(card.bodyExamples?.[variable] || '').trim()) {
          errors.push(
            t(
              'WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.CAROUSEL_BODY_EXAMPLE_REQUIRED',
              {
                index: visibleCardIndex,
                variable: placeholderToken(variable),
              }
            )
          );
        }
      });

      if (card.buttons.length > MAX_CAROUSEL_BUTTONS) {
        errors.push(
          t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.CAROUSEL_BUTTON_LIMIT', {
            index: visibleCardIndex,
          })
        );
      }
      card.buttons.forEach((button, buttonIndex) => {
        if (!['QUICK_REPLY', 'URL', 'PHONE_NUMBER'].includes(button.type)) {
          errors.push(
            t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.CAROUSEL_BUTTON_TYPE', {
              index: visibleCardIndex,
            })
          );
        }
        appendCarouselButtonErrors(
          button,
          `${visibleCardIndex}.${buttonIndex + 1}`,
          errors
        );
      });
    });

    return [...new Set(errors)];
  }

  if (form.headerType === 'text') {
    if (!form.headerText.trim()) {
      errors.push(
        t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.HEADER_TEXT_REQUIRED')
      );
    }

    if (headerVariableInfo.value.error) {
      errors.push(headerVariableInfo.value.error);
    }

    if (hasDanglingTemplateVariable(form.headerText)) {
      errors.push(
        t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.HEADER_VARIABLE_POSITION')
      );
    }

    headerVariableInfo.value.variables.forEach(variable => {
      if (!String(form.headerExamples?.[variable] || '').trim()) {
        errors.push(
          t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.HEADER_EXAMPLE_REQUIRED', {
            variable: placeholderToken(variable),
          })
        );
      }
    });
  }

  const keepsExistingMediaHandle =
    isEditMode.value &&
    existingMediaHeaderType.value &&
    existingMediaHeaderType.value === form.headerType;

  if (
    hasMediaHeader.value &&
    !keepsExistingMediaHandle &&
    !form.sampleMediaUrl.trim() &&
    !form.sampleMediaBlobId.trim()
  ) {
    errors.push(t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.MEDIA_URL_REQUIRED'));
  }

  if (form.buttons.length > MAX_TEMPLATE_BUTTONS) {
    errors.push(
      t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.BUTTON_LIMIT', {
        count: MAX_TEMPLATE_BUTTONS,
      })
    );
  }

  if (form.buttons.filter(button => buttonUsesFlow(button.type)).length > 1) {
    errors.push(t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.FLOW_SINGLE_BUTTON'));
  }

  form.buttons.forEach((button, index) => {
    const buttonIndex = index + 1;

    if (buttonUsesText(button.type) && !button.text.trim()) {
      errors.push(
        t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.BUTTON_TEXT_REQUIRED', {
          index: buttonIndex,
        })
      );
    }

    if (buttonUsesCatalog(button.type) && form.category !== 'MARKETING') {
      errors.push(
        t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.CATALOG_MARKETING_ONLY')
      );
    }

    if (buttonUsesUrl(button.type)) {
      const urlVariableInfo = extractSequentialTemplateVariables(button.url);

      if (!button.url.trim()) {
        errors.push(
          t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.BUTTON_URL_REQUIRED', {
            index: buttonIndex,
          })
        );
      }

      if (urlVariableInfo.error) {
        errors.push(
          t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.BUTTON_URL_INVALID', {
            index: buttonIndex,
          })
        );
      }

      if (urlVariableInfo.variables.length > 1) {
        errors.push(
          t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.BUTTON_URL_SINGLE_VARIABLE', {
            index: buttonIndex,
          })
        );
      }

      if (
        urlVariableInfo.variables.length === 1 &&
        !/{{\s*\d+\s*}}$/.test(button.url.trim())
      ) {
        errors.push(
          t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.BUTTON_URL_SUFFIX', {
            index: buttonIndex,
          })
        );
      }

      if (urlVariableInfo.variables.length === 1 && !button.example.trim()) {
        errors.push(
          t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.BUTTON_EXAMPLE_REQUIRED', {
            index: buttonIndex,
          })
        );
      }
    }

    if (buttonUsesCopyCode(button.type)) {
      if (!button.example.trim()) {
        errors.push(
          t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.BUTTON_COPY_CODE_REQUIRED', {
            index: buttonIndex,
          })
        );
      } else if (button.example.trim().length > 15) {
        errors.push(
          t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.BUTTON_COPY_CODE_LENGTH', {
            index: buttonIndex,
          })
        );
      }
    }

    if (buttonUsesPhoneNumber(button.type)) {
      if (!button.phoneNumber.trim()) {
        errors.push(
          t(
            'WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.BUTTON_PHONE_NUMBER_REQUIRED',
            {
              index: buttonIndex,
            }
          )
        );
      } else if (!PHONE_NUMBER_PATTERN.test(button.phoneNumber.trim())) {
        errors.push(
          t(
            'WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.BUTTON_PHONE_NUMBER_INVALID',
            {
              index: buttonIndex,
            }
          )
        );
      }
    }

    if (buttonUsesFlow(button.type)) {
      const flowAction = String(button.flowAction || 'data_exchange')
        .trim()
        .toLowerCase();
      const trimmedFlowId = String(button.flowId || '').trim();

      if (button.text.trim().length > 25) {
        errors.push(
          t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.FLOW_BUTTON_TEXT_LENGTH', {
            index: buttonIndex,
          })
        );
      }

      if (!trimmedFlowId) {
        errors.push(
          t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.FLOW_ID_REQUIRED', {
            index: buttonIndex,
          })
        );
      } else if (!/^[A-Za-z0-9_-]{1,64}$/.test(trimmedFlowId)) {
        errors.push(
          t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.FLOW_ID_INVALID', {
            index: buttonIndex,
          })
        );
      }

      if (!['data_exchange', 'navigate'].includes(flowAction)) {
        errors.push(
          t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.FLOW_ACTION_INVALID', {
            index: buttonIndex,
          })
        );
      } else if (
        flowAction === 'navigate' &&
        !String(button.navigateScreen || '').trim()
      ) {
        errors.push(
          t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.FLOW_SCREEN_REQUIRED', {
            index: buttonIndex,
          })
        );
      }
    }
  });

  return [...new Set(errors)];
});

watch(
  bodyVariableInfo,
  variableInfo => {
    form.bodyExamples = syncExampleMap(
      form.bodyExamples,
      variableInfo.variables,
      variableInfo.examples
    );
  },
  { immediate: true }
);

watch(
  headerVariableInfo,
  variableInfo => {
    form.headerExamples = syncExampleMap(
      form.headerExamples,
      variableInfo.variables
    );
  },
  { immediate: true }
);

watch(
  () => form.category,
  category => {
    if (category === 'AUTHENTICATION') form.isCarousel = false;
  }
);

const buildMetaComparablePayload = () => {
  const payload = buildWhatsAppTemplatePayload(form);
  const { display_name: _unused, ...metaFields } = payload;
  return JSON.stringify(metaFields);
};

const resetForm = () => {
  mediaUploadGeneration += 1;
  Object.assign(form, createEmptyWhatsAppTemplateForm());
  editingVariant.value = null;
  initialEditMetaSnapshot.value = '';
  isUploadingMedia.value = false;
  isUploadingCarouselMedia.value = false;
  selectedMediaFileName.value = '';
  submitError.value = '';
};

const removeMediaFile = () => {
  mediaUploadGeneration += 1;
  isUploadingMedia.value = false;
  form.sampleMediaUrl = '';
  form.sampleMediaBlobId = '';
  selectedMediaFileName.value = '';
};

const handleMediaFileChange = async event => {
  const file = event.target.files?.[0];
  event.target.value = '';
  if (!file) return;

  mediaUploadGeneration += 1;
  const uploadGeneration = mediaUploadGeneration;

  try {
    isUploadingMedia.value = true;
    const { blobId, fileUrl } = await uploadWhatsAppTemplateMedia(
      file,
      form.headerType
    );
    if (uploadGeneration !== mediaUploadGeneration) return;

    form.sampleMediaBlobId = blobId;
    // Keep the URL as a rolling-deploy fallback for old API instances.
    form.sampleMediaUrl = fileUrl;
    selectedMediaFileName.value = file.name;
  } catch (error) {
    if (uploadGeneration !== mediaUploadGeneration) return;

    useAlert(
      error?.response?.data?.error ||
        error?.message ||
        t('WHATSAPP_TEMPLATES.MANAGEMENT.ERRORS.MEDIA_UPLOAD_FAILED')
    );
  } finally {
    if (uploadGeneration === mediaUploadGeneration) {
      isUploadingMedia.value = false;
    }
  }
};

const addButton = () => {
  if (form.buttons.length >= MAX_TEMPLATE_BUTTONS) {
    return;
  }

  form.buttons.push(createEmptyTemplateButton());
};

const removeButton = index => {
  form.buttons.splice(index, 1);
};

const updateButtonType = (index, type) => {
  const currentButton = form.buttons[index];
  form.buttons[index] = {
    ...currentButton,
    type,
    text: buttonUsesText(type) ? currentButton.text : '',
    url: buttonUsesUrl(type) ? currentButton.url : '',
    example:
      buttonUsesUrl(type) || buttonUsesCopyCode(type)
        ? currentButton.example
        : '',
    phoneNumber: buttonUsesPhoneNumber(type) ? currentButton.phoneNumber : '',
    flowId: buttonUsesFlow(type) ? currentButton.flowId || '' : '',
    flowAction: buttonUsesFlow(type)
      ? currentButton.flowAction || 'data_exchange'
      : 'data_exchange',
    navigateScreen: buttonUsesFlow(type)
      ? currentButton.navigateScreen || ''
      : '',
  };
};

const toggleCarousel = event => {
  form.isCarousel = event.target.checked;
  if (!form.isCarousel) return;

  form.category = 'MARKETING';
  form.headerType = 'none';
  form.headerText = '';
  form.footerText = '';
  form.sampleMediaUrl = '';
  form.sampleMediaBlobId = '';
  selectedMediaFileName.value = '';
  form.headerExamples = {};
  form.buttons = [];
  if (form.carouselCards.length < MIN_CAROUSEL_CARDS) {
    form.carouselCards = Array.from(
      { length: MIN_CAROUSEL_CARDS },
      createEmptyCarouselCard
    );
  }
};

const open = () => {
  resetForm();
  dialogRef.value?.open();
};

const openEdit = (variant, { displayName = '' } = {}) => {
  resetForm();
  editingVariant.value = variant;
  Object.assign(form, buildFormFromWhatsAppTemplate(variant, displayName));
  initialEditMetaSnapshot.value = buildMetaComparablePayload();
  dialogRef.value?.open();
};

const close = () => {
  dialogRef.value?.close();
};

const handleSubmit = async () => {
  if (hasPendingMediaUpload.value) return;

  if (isEditMode.value) {
    const metaChanged =
      buildMetaComparablePayload() !== initialEditMetaSnapshot.value;

    if (!metaChanged) {
      try {
        isSubmitting.value = true;
        const response = await store.dispatch(
          'inboxes/updateWhatsAppTemplate',
          {
            inboxId: props.inboxId,
            templateName: editingVariant.value.name,
            template: {
              display_name_only: true,
              display_name: form.displayName,
            },
          }
        );
        useAlert(t('WHATSAPP_TEMPLATES.MANAGEMENT.DISPLAY_NAME.SAVE_SUCCESS'));
        emit('updated', response);
        close();
      } catch (error) {
        submitError.value = error.message;
      } finally {
        isSubmitting.value = false;
      }
      return;
    }
  }

  submitError.value = validationErrors.value[0] || '';
  if (submitError.value) {
    return;
  }

  try {
    isSubmitting.value = true;
    if (isEditMode.value) {
      const response = await store.dispatch('inboxes/updateWhatsAppTemplate', {
        inboxId: props.inboxId,
        templateName: editingVariant.value.name,
        template: {
          ...buildWhatsAppTemplatePayload(form, {
            includeEmptyDisplayName: true,
          }),
          id: editingVariant.value.id,
        },
      });
      useAlert(t('WHATSAPP_TEMPLATES.MANAGEMENT.EDIT_SUCCESS'));
      emit('updated', response);
      close();
      return;
    }

    const response = await store.dispatch('inboxes/createWhatsAppTemplate', {
      inboxId: props.inboxId,
      template: buildWhatsAppTemplatePayload(form),
    });

    useAlert(t('WHATSAPP_TEMPLATES.MANAGEMENT.CREATE_SUCCESS'));
    emit('created', response);
    close();
  } catch (error) {
    submitError.value = error.message;
  } finally {
    isSubmitting.value = false;
  }
};

defineExpose({
  dialogRef,
  open,
  openEdit,
  close,
});
</script>

<template>
  <Dialog
    ref="dialogRef"
    width="3xl"
    :title="
      isEditMode
        ? t('WHATSAPP_TEMPLATES.MANAGEMENT.EDIT_TITLE')
        : t('WHATSAPP_TEMPLATES.MANAGEMENT.CREATE_TITLE')
    "
    :description="
      isEditMode
        ? t('WHATSAPP_TEMPLATES.MANAGEMENT.EDIT_DESCRIPTION')
        : t('WHATSAPP_TEMPLATES.MANAGEMENT.CREATE_DESCRIPTION')
    "
    :show-cancel-button="false"
    :show-confirm-button="false"
    overflow-y-auto
  >
    <div class="space-y-6">
      <div
        v-if="isEditMode"
        data-test="edit-meta-rules-notice"
        class="rounded-xl border px-3.5 py-2.5 text-sm"
        :class="
          isApprovedEdit
            ? 'border-n-amber-6 bg-n-amber-2 text-n-amber-11'
            : 'border-n-weak bg-n-alpha-1 text-n-slate-11'
        "
      >
        {{
          isApprovedEdit
            ? t('WHATSAPP_TEMPLATES.MANAGEMENT.EDIT_APPROVED_NOTICE')
            : t('WHATSAPP_TEMPLATES.MANAGEMENT.EDIT_REJECTED_NOTICE')
        }}
      </div>

      <div class="grid grid-cols-1 gap-4 md:grid-cols-2">
        <Input
          v-model="form.displayName"
          data-test="template-form-display-name"
          :label="t('WHATSAPP_TEMPLATES.MANAGEMENT.DISPLAY_NAME.LABEL')"
          :placeholder="
            t('WHATSAPP_TEMPLATES.MANAGEMENT.DISPLAY_NAME.PLACEHOLDER')
          "
          :message="t('WHATSAPP_TEMPLATES.MANAGEMENT.DISPLAY_NAME.HINT')"
        />
        <Input
          v-model="form.name"
          data-test="template-form-name"
          :disabled="isEditMode"
          :label="t('WHATSAPP_TEMPLATES.MANAGEMENT.FIELDS.NAME.LABEL')"
          :placeholder="
            t('WHATSAPP_TEMPLATES.MANAGEMENT.FIELDS.NAME.PLACEHOLDER')
          "
        />
      </div>

      <div class="grid grid-cols-1 gap-4 md:grid-cols-2">
        <div class="flex flex-col gap-1">
          <label class="mb-0.5 text-heading-3 text-n-slate-12">
            {{ t('WHATSAPP_TEMPLATES.MANAGEMENT.FIELDS.LANGUAGE') }}
          </label>
          <ComboBox
            v-model="form.language"
            :disabled="isEditMode"
            :placeholder="DEFAULT_TEMPLATE_LANGUAGE"
            :options="languageOptions"
            input-like
          />
        </div>
        <div class="flex flex-col gap-1">
          <label class="mb-0.5 text-heading-3 text-n-slate-12">
            {{ t('WHATSAPP_TEMPLATES.MANAGEMENT.FIELDS.CATEGORY') }}
          </label>
          <ComboBox
            v-model="form.category"
            :disabled="isApprovedEdit"
            :options="categoryOptions"
            input-like
          />
        </div>
      </div>

      <div
        v-if="isAuthentication"
        class="space-y-4 border-t border-n-weak pt-6"
      >
        <div class="space-y-1">
          <p class="mb-0 text-sm font-medium text-n-slate-12">
            {{ t('WHATSAPP_TEMPLATES.MANAGEMENT.AUTHENTICATION.TITLE') }}
          </p>
          <p class="mb-0 text-sm text-n-slate-11">
            {{ t('WHATSAPP_TEMPLATES.MANAGEMENT.AUTHENTICATION.HINT') }}
          </p>
        </div>
        <label class="flex items-center gap-2 text-sm text-n-slate-12">
          <input
            v-model="form.addSecurityRecommendation"
            type="checkbox"
            class="h-4 w-4 rounded border-n-weak"
          />
          {{
            t(
              'WHATSAPP_TEMPLATES.MANAGEMENT.AUTHENTICATION.SECURITY_RECOMMENDATION'
            )
          }}
        </label>
        <Input
          v-model="form.codeExpirationMinutes"
          type="number"
          min="1"
          max="90"
          :label="t('WHATSAPP_TEMPLATES.MANAGEMENT.AUTHENTICATION.EXPIRATION')"
        />
      </div>

      <label
        v-if="!isAuthentication"
        class="flex items-start gap-3 border-t border-n-weak pt-6"
      >
        <input
          :checked="form.isCarousel"
          type="checkbox"
          :disabled="hasPendingMediaUpload"
          class="mt-0.5 h-4 w-4 rounded border-n-weak"
          @change="toggleCarousel"
        />
        <span class="space-y-1">
          <span class="block text-sm font-medium text-n-slate-12">
            {{ t('WHATSAPP_TEMPLATES.MANAGEMENT.CAROUSEL.ENABLE') }}
          </span>
          <span class="block text-sm font-normal text-n-slate-11">
            {{ t('WHATSAPP_TEMPLATES.MANAGEMENT.CAROUSEL.ENABLE_HINT') }}
          </span>
        </span>
      </label>

      <div
        v-if="!isAuthentication"
        class="space-y-4 border-t border-n-weak pt-6"
      >
        <div class="space-y-1">
          <p class="mb-0 text-sm font-medium text-n-slate-12">
            {{ t('WHATSAPP_TEMPLATES.MANAGEMENT.BODY_SECTION') }}
          </p>
          <p class="mb-0 text-sm text-n-slate-11">
            {{
              t('WHATSAPP_TEMPLATES.MANAGEMENT.VARIABLE_HINT', exampleVariables)
            }}
          </p>
        </div>

        <div class="flex flex-wrap items-center gap-1.5">
          <button
            v-for="semVar in APPOINTMENT_SEMANTIC_VARIABLES"
            :key="semVar.key"
            type="button"
            data-testid="semantic-variable-chip"
            class="inline-flex items-center gap-1 rounded-lg border border-n-weak bg-n-alpha-black2 px-2.5 py-1 text-xs font-medium text-n-slate-12 transition-colors hover:border-n-brand/60 hover:bg-n-brand/10 hover:text-n-brand"
            @click="insertSemanticVariable(semVar.token)"
          >
            <span class="i-lucide-plus size-3" />
            <span>{{ semVar.defaultLabel }}</span>
          </button>
        </div>

        <TextArea
          v-model="form.bodyText"
          :label="t('WHATSAPP_TEMPLATES.MANAGEMENT.FIELDS.BODY_TEXT')"
          auto-height
          max-height="18rem"
          :placeholder="
            t(
              'WHATSAPP_TEMPLATES.MANAGEMENT.FIELDS.BODY_PLACEHOLDER',
              exampleVariables
            )
          "
        />

        <div
          v-if="bodyVariableInfo.variables.length"
          class="grid grid-cols-1 gap-3 md:grid-cols-2"
        >
          <Input
            v-for="variable in bodyVariableInfo.variables"
            :key="`body-${variable}`"
            v-model="form.bodyExamples[variable]"
            :label="
              t('WHATSAPP_TEMPLATES.MANAGEMENT.FIELDS.BODY_EXAMPLE', {
                variable: placeholderToken(variable),
              })
            "
            :placeholder="
              t(
                'WHATSAPP_TEMPLATES.MANAGEMENT.FIELDS.BODY_EXAMPLE_PLACEHOLDER',
                {
                  variable: placeholderToken(variable),
                }
              )
            "
          />
        </div>
      </div>

      <WhatsAppTemplateCarouselEditor
        v-if="form.isCarousel"
        v-model="form.carouselCards"
        @uploading-change="isUploadingCarouselMedia = $event"
      />

      <div
        v-if="isStandardTemplate"
        class="space-y-4 border-t border-n-weak pt-6"
      >
        <div class="flex flex-col gap-1">
          <label class="mb-0.5 text-heading-3 text-n-slate-12">
            {{ t('WHATSAPP_TEMPLATES.MANAGEMENT.FIELDS.HEADER_TYPE') }}
          </label>
          <ComboBox
            v-model="form.headerType"
            :options="headerTypeOptions"
            :disabled="isUploadingMedia"
            input-like
          />
        </div>

        <TextArea
          v-if="form.headerType === 'text'"
          v-model="form.headerText"
          :label="t('WHATSAPP_TEMPLATES.MANAGEMENT.FIELDS.HEADER_TEXT')"
          auto-height
          :placeholder="
            t(
              'WHATSAPP_TEMPLATES.MANAGEMENT.FIELDS.HEADER_PLACEHOLDER',
              exampleVariables
            )
          "
        />

        <div
          v-if="
            form.headerType === 'text' && headerVariableInfo.variables.length
          "
          class="grid grid-cols-1 gap-3 md:grid-cols-2"
        >
          <Input
            v-for="variable in headerVariableInfo.variables"
            :key="`header-${variable}`"
            v-model="form.headerExamples[variable]"
            :label="
              t('WHATSAPP_TEMPLATES.MANAGEMENT.FIELDS.HEADER_EXAMPLE', {
                variable: placeholderToken(variable),
              })
            "
            :placeholder="
              t(
                'WHATSAPP_TEMPLATES.MANAGEMENT.FIELDS.HEADER_EXAMPLE_PLACEHOLDER',
                {
                  variable: placeholderToken(variable),
                }
              )
            "
          />
        </div>

        <div v-if="hasMediaHeader" class="space-y-3">
          <input
            ref="mediaFileInputRef"
            type="file"
            class="hidden"
            :accept="mediaFileAccept"
            @change="handleMediaFileChange"
          />
          <div class="flex flex-wrap items-center gap-2">
            <Button
              type="button"
              variant="outline"
              color="slate"
              size="sm"
              icon="i-lucide-upload"
              :label="t('WHATSAPP_TEMPLATES.MANAGEMENT.FIELDS.MEDIA_FILE')"
              :is-loading="isUploadingMedia"
              :disabled="isUploadingMedia"
              @click="mediaFileInputRef?.click()"
            />
            <span
              v-if="selectedMediaFileName"
              class="min-w-0 truncate text-sm text-n-slate-11"
            >
              {{ selectedMediaFileName }}
            </span>
            <Button
              v-if="selectedMediaFileName"
              type="button"
              variant="ghost"
              color="ruby"
              size="sm"
              icon="i-lucide-x"
              :label="t('WHATSAPP_TEMPLATES.MANAGEMENT.FIELDS.MEDIA_REMOVE')"
              @click="removeMediaFile"
            />
          </div>
          <p class="mb-0 text-xs text-n-slate-10">
            {{ t('WHATSAPP_TEMPLATES.MANAGEMENT.FIELDS.MEDIA_SOURCE_HINT') }}
          </p>
          <Input
            v-model="form.sampleMediaUrl"
            type="url"
            :disabled="Boolean(form.sampleMediaBlobId)"
            :label="t('WHATSAPP_TEMPLATES.MANAGEMENT.FIELDS.MEDIA_URL')"
            :placeholder="
              t('WHATSAPP_TEMPLATES.MANAGEMENT.FIELDS.MEDIA_URL_PLACEHOLDER')
            "
          />
        </div>
      </div>

      <TextArea
        v-if="isStandardTemplate"
        v-model="form.footerText"
        :label="t('WHATSAPP_TEMPLATES.MANAGEMENT.FIELDS.FOOTER_TEXT')"
        auto-height
        :placeholder="
          t('WHATSAPP_TEMPLATES.MANAGEMENT.FIELDS.FOOTER_PLACEHOLDER')
        "
      />

      <div
        v-if="isStandardTemplate"
        class="space-y-4 border-t border-n-weak pt-6"
      >
        <div class="flex items-center justify-between gap-3">
          <div class="space-y-1">
            <p class="mb-0 text-sm font-medium text-n-slate-12">
              {{ t('WHATSAPP_TEMPLATES.MANAGEMENT.BUTTONS_SECTION') }}
            </p>
            <p class="mb-0 text-sm text-n-slate-11">
              {{
                t('WHATSAPP_TEMPLATES.MANAGEMENT.BUTTONS_HINT', {
                  count: MAX_TEMPLATE_BUTTONS,
                })
              }}
            </p>
          </div>
          <Button
            variant="outline"
            color="slate"
            size="sm"
            icon="i-lucide-plus"
            :label="t('WHATSAPP_TEMPLATES.MANAGEMENT.ADD_BUTTON')"
            :disabled="form.buttons.length >= MAX_TEMPLATE_BUTTONS"
            @click="addButton"
          />
        </div>

        <p v-if="!form.buttons.length" class="mb-0 text-sm text-n-slate-11">
          {{ t('WHATSAPP_TEMPLATES.MANAGEMENT.NO_BUTTONS') }}
        </p>

        <div
          v-for="(button, index) in form.buttons"
          :key="`button-${index}`"
          class="space-y-4 border-t border-n-weak pt-4"
        >
          <div class="flex items-center justify-between gap-3">
            <p class="mb-0 text-sm font-medium text-n-slate-12">
              {{
                t('WHATSAPP_TEMPLATES.MANAGEMENT.BUTTON_TITLE', {
                  index: index + 1,
                })
              }}
            </p>
            <Button
              variant="ghost"
              color="ruby"
              size="sm"
              icon="i-lucide-trash-2"
              @click="removeButton(index)"
            />
          </div>

          <div class="grid grid-cols-1 gap-4 md:grid-cols-2">
            <div class="flex flex-col gap-1">
              <label class="mb-0.5 text-heading-3 text-n-slate-12">
                {{ t('WHATSAPP_TEMPLATES.MANAGEMENT.FIELDS.BUTTON_TYPE') }}
              </label>
              <ComboBox
                :model-value="button.type"
                :options="buttonTypeOptions"
                input-like
                @update:model-value="value => updateButtonType(index, value)"
              />
            </div>
            <Input
              v-if="buttonUsesText(button.type)"
              v-model="button.text"
              :label="t('WHATSAPP_TEMPLATES.MANAGEMENT.FIELDS.BUTTON_TEXT')"
              :placeholder="
                t(
                  'WHATSAPP_TEMPLATES.MANAGEMENT.FIELDS.BUTTON_TEXT_PLACEHOLDER'
                )
              "
            />
          </div>

          <div
            v-if="buttonUsesUrl(button.type)"
            class="grid grid-cols-1 gap-4 md:grid-cols-2"
          >
            <Input
              v-model="button.url"
              type="url"
              :label="t('WHATSAPP_TEMPLATES.MANAGEMENT.FIELDS.BUTTON_URL')"
              :placeholder="
                t(
                  'WHATSAPP_TEMPLATES.MANAGEMENT.FIELDS.BUTTON_URL_PLACEHOLDER',
                  exampleVariables
                )
              "
            />
            <Input
              v-if="
                extractSequentialTemplateVariables(button.url).variables.length
              "
              v-model="button.example"
              :label="t('WHATSAPP_TEMPLATES.MANAGEMENT.FIELDS.BUTTON_EXAMPLE')"
              :placeholder="
                t(
                  'WHATSAPP_TEMPLATES.MANAGEMENT.FIELDS.BUTTON_EXAMPLE_PLACEHOLDER'
                )
              "
            />
          </div>

          <Input
            v-if="buttonUsesCopyCode(button.type)"
            v-model="button.example"
            :label="t('WHATSAPP_TEMPLATES.MANAGEMENT.FIELDS.BUTTON_COPY_CODE')"
            :placeholder="
              t(
                'WHATSAPP_TEMPLATES.MANAGEMENT.FIELDS.BUTTON_COPY_CODE_PLACEHOLDER'
              )
            "
          />

          <Input
            v-if="buttonUsesPhoneNumber(button.type)"
            v-model="button.phoneNumber"
            :label="
              t('WHATSAPP_TEMPLATES.MANAGEMENT.FIELDS.BUTTON_PHONE_NUMBER')
            "
            :placeholder="
              t(
                'WHATSAPP_TEMPLATES.MANAGEMENT.FIELDS.BUTTON_PHONE_NUMBER_PLACEHOLDER'
              )
            "
          />

          <div v-if="buttonUsesFlow(button.type)" class="space-y-4">
            <div
              v-if="publishedInboxFlows.length"
              class="flex flex-wrap items-center gap-1.5"
            >
              <button
                v-for="inboxFlow in publishedInboxFlows"
                :key="inboxFlow.id"
                type="button"
                data-testid="flow-quick-pick-chip"
                class="inline-flex items-center gap-1 rounded-lg border px-2.5 py-1 text-xs font-medium transition-colors"
                :class="
                  String(button.flowId) === String(inboxFlow.id)
                    ? 'border-n-brand bg-n-brand/10 text-n-brand'
                    : 'border-n-weak bg-n-alpha-black2 text-n-slate-12 hover:border-n-brand/60 hover:bg-n-brand/10 hover:text-n-brand'
                "
                @click="button.flowId = String(inboxFlow.id)"
              >
                <span class="i-lucide-workflow size-3" />
                <span>{{ inboxFlow.name }}</span>
              </button>
            </div>

            <div class="grid grid-cols-1 gap-4 md:grid-cols-2">
              <Input
                v-model="button.flowId"
                :label="t('WHATSAPP_TEMPLATES.MANAGEMENT.FLOW.FLOW_ID')"
                :placeholder="
                  t('WHATSAPP_TEMPLATES.MANAGEMENT.FLOW.FLOW_ID_PLACEHOLDER')
                "
              />
              <div class="flex flex-col gap-1">
                <label class="mb-0.5 text-heading-3 text-n-slate-12">
                  {{ t('WHATSAPP_TEMPLATES.MANAGEMENT.FLOW.ACTION') }}
                </label>
                <ComboBox
                  v-model="button.flowAction"
                  :options="flowActionOptions"
                  input-like
                />
              </div>
            </div>

            <Input
              v-if="button.flowAction === 'navigate'"
              v-model="button.navigateScreen"
              :label="t('WHATSAPP_TEMPLATES.MANAGEMENT.FLOW.NAVIGATE_SCREEN')"
              :placeholder="
                t(
                  'WHATSAPP_TEMPLATES.MANAGEMENT.FLOW.NAVIGATE_SCREEN_PLACEHOLDER'
                )
              "
            />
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
          :disabled="hasPendingMediaUpload"
          @click="close"
        />
        <Button
          data-test="template-form-submit"
          :label="
            isEditMode
              ? t('WHATSAPP_TEMPLATES.MANAGEMENT.EDIT_SUBMIT')
              : t('WHATSAPP_TEMPLATES.MANAGEMENT.CREATE_ACTION')
          "
          :is-loading="isSubmitting"
          :disabled="hasPendingMediaUpload"
          @click="handleSubmit"
        />
      </div>
    </template>
  </Dialog>
</template>

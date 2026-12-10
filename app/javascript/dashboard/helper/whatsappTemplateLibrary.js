import {
  findComponentByType,
  COMPONENT_TYPES,
  MEDIA_FORMATS,
  extractTemplateVariables,
} from './templateHelper';
import {
  findSemanticVariableByToken,
  serializeSemanticTemplateText,
} from './appointmentTemplatePresets';

export const DEFAULT_TEMPLATE_LANGUAGE = 'en';
export const DEFAULT_TEMPLATE_CATEGORY = 'UTILITY';
export const MAX_TEMPLATE_BUTTONS = 10;
export const MAX_CAROUSEL_BUTTONS = 2;
export const MIN_CAROUSEL_CARDS = 2;
export const MAX_CAROUSEL_CARDS = 10;

export const TEMPLATE_CATEGORY_OPTIONS = [
  { label: 'Utility', value: 'UTILITY' },
  { label: 'Marketing', value: 'MARKETING' },
  { label: 'Authentication', value: 'AUTHENTICATION' },
];

export const TEMPLATE_HEADER_TYPE_OPTIONS = [
  { label: 'No header', value: 'none' },
  { label: 'Text header', value: 'text' },
  { label: 'Image header', value: 'image' },
  { label: 'Video header', value: 'video' },
  { label: 'Document header', value: 'document' },
];

export const TEMPLATE_BUTTON_TYPE_OPTIONS = [
  { label: 'Quick reply', value: 'QUICK_REPLY' },
  { label: 'URL button', value: 'URL' },
  { label: 'Copy code', value: 'COPY_CODE' },
  { label: 'Phone number', value: 'PHONE_NUMBER' },
  { label: 'View catalog', value: 'CATALOG' },
  { label: 'Open Flow', value: 'FLOW' },
];

export const createEmptyTemplateButton = () => ({
  type: 'QUICK_REPLY',
  text: '',
  url: '',
  example: '',
  phoneNumber: '',
  flowId: '',
  flowAction: 'data_exchange',
  navigateScreen: '',
});

let carouselCardSequence = 0;

const createCarouselCardClientId = () => {
  carouselCardSequence += 1;
  return `carousel-card-${Date.now()}-${carouselCardSequence}`;
};

export const createEmptyCarouselCard = () => ({
  clientId: createCarouselCardClientId(),
  headerType: 'image',
  sampleMediaUrl: '',
  sampleMediaBlobId: '',
  sampleMediaFileName: '',
  bodyText: '',
  bodyExamples: {},
  buttons: [],
});

export const WHATSAPP_TEMPLATE_EDITABLE_STATUSES = [
  'APPROVED',
  'REJECTED',
  'PAUSED',
];

export const canEditWhatsAppTemplateStatus = status =>
  WHATSAPP_TEMPLATE_EDITABLE_STATUSES.includes(
    String(status || '').toUpperCase()
  );

export const createEmptyWhatsAppTemplateForm = () => ({
  name: '',
  displayName: '',
  language: DEFAULT_TEMPLATE_LANGUAGE,
  category: DEFAULT_TEMPLATE_CATEGORY,
  headerType: 'none',
  headerText: '',
  bodyText: '',
  footerText: '',
  sampleMediaUrl: '',
  sampleMediaBlobId: '',
  bodyExamples: {},
  headerExamples: {},
  buttons: [],
  addSecurityRecommendation: true,
  codeExpirationMinutes: 10,
  isCarousel: false,
  carouselCards: [],
});

function compareTemplateNames(left, right) {
  const leftName = String(left?.name || '');
  const rightName = String(right?.name || '');

  return leftName.localeCompare(rightName);
}

function compareTemplateVariants(left, right) {
  const leftLanguage = String(left?.language || 'en');
  const rightLanguage = String(right?.language || 'en');
  const languageComparison = leftLanguage.localeCompare(rightLanguage);

  if (languageComparison !== 0) {
    return languageComparison;
  }

  return compareTemplateNames(left, right);
}

function compactObject(value) {
  return Object.fromEntries(
    Object.entries(value || {}).filter(([, entryValue]) => entryValue?.trim?.())
  );
}

function compactString(value) {
  return String(value || '').trim();
}

export const hasDanglingTemplateVariable = text => {
  const trimmedText = String(text || '').trim();
  if (!trimmedText) {
    return false;
  }

  const leadingMatch = trimmedText.match(/^{{\s*([^}]+?)\s*}}/);
  if (
    leadingMatch &&
    (/^\d+$/.test(leadingMatch[1].trim()) ||
      Boolean(findSemanticVariableByToken(leadingMatch[1])))
  ) {
    return true;
  }

  const trailingMatch = trimmedText.match(/{{\s*([^}]+?)\s*}}$/);
  if (
    trailingMatch &&
    (/^\d+$/.test(trailingMatch[1].trim()) ||
      Boolean(findSemanticVariableByToken(trailingMatch[1])))
  ) {
    return true;
  }

  return false;
};

export const extractSequentialTemplateVariables = text => {
  const placeholders =
    String(text || '')
      .match(/{{\s*[^}]+\s*}}/g)
      ?.map(variable => variable.replace(/{{|}}/g, '').trim()) || [];

  if (!placeholders.length) {
    return { variables: [], error: '' };
  }

  if (!placeholders.every(value => /^\d+$/.test(value))) {
    if (
      placeholders.every(
        value =>
          /^\d+$/.test(value) || Boolean(findSemanticVariableByToken(value))
      )
    ) {
      const serialized = serializeSemanticTemplateText(text);
      return {
        variables: serialized.variables,
        examples: serialized.examples,
        semanticMap: serialized.semanticMap,
        error: serialized.error,
      };
    }

    return {
      variables: [],
      error: 'Variables must use numeric placeholders like {{1}}',
    };
  }

  const uniqueVariables = [...new Set(placeholders.map(Number))].sort(
    (left, right) => left - right
  );
  const highestVariable = uniqueVariables.at(-1);
  const expectedVariables = Array.from(
    { length: highestVariable },
    (_, index) => index + 1
  );

  if (
    uniqueVariables.length !== expectedVariables.length ||
    uniqueVariables.some((value, index) => value !== expectedVariables[index])
  ) {
    return {
      variables: [],
      error: 'Variables must be sequential without gaps',
    };
  }

  return {
    variables: uniqueVariables.map(String),
    error: '',
  };
};

const normalizeTemplateButton = button => {
  const payload = {
    type: button.type,
    text: compactString(button.text),
    url: compactString(button.url),
    example: compactString(button.example),
    phone_number: compactString(button.phoneNumber),
  };

  if (button.type === 'FLOW') {
    const flowAction =
      compactString(button.flowAction).toLowerCase() || 'data_exchange';
    payload.flow_id = compactString(button.flowId);
    payload.flow_action = flowAction;
    if (flowAction === 'navigate') {
      payload.navigate_screen = compactString(button.navigateScreen);
    }
  }

  return payload;
};

const normalizeCarouselCard = card => ({
  header_type: card.headerType,
  sample_media_url: compactString(card.sampleMediaUrl),
  sample_media_blob_id: compactString(card.sampleMediaBlobId),
  body_text: compactString(card.bodyText),
  body_examples: compactObject(card.bodyExamples),
  buttons: card.buttons.map(normalizeTemplateButton),
});

const arrayToExampleMap = values => {
  const list = Array.isArray(values) ? values : [];
  return Object.fromEntries(
    list.map((value, index) => [String(index + 1), String(value ?? '')])
  );
};

const extractButtonFromComponent = button => {
  const type = String(button?.type || 'QUICK_REPLY').toUpperCase();
  const exampleVal = Array.isArray(button?.example)
    ? button.example[0] || ''
    : button?.example || '';

  return {
    type,
    text: button?.text || '',
    url: button?.url || '',
    example: String(exampleVal || ''),
    phoneNumber: button?.phone_number || '',
    flowId: button?.flow_id ? String(button.flow_id) : '',
    flowAction: button?.flow_action || 'data_exchange',
    navigateScreen: button?.navigate_screen || '',
  };
};

export const buildFormFromWhatsAppTemplate = (variant, displayName = '') => {
  const form = createEmptyWhatsAppTemplateForm();
  if (!variant) return form;

  const components = Array.isArray(variant.components)
    ? variant.components
    : [];
  const header = components.find(c => c?.type === 'HEADER');
  const body = components.find(c => c?.type === 'BODY');
  const footer = components.find(c => c?.type === 'FOOTER');
  const buttonsComp = components.find(c => c?.type === 'BUTTONS');
  const carouselComp = components.find(c => c?.type === 'CAROUSEL');

  form.name = variant.name || '';
  form.displayName = displayName || variant.display_name || '';
  form.language = variant.language || DEFAULT_TEMPLATE_LANGUAGE;
  form.category = String(
    variant.category || DEFAULT_TEMPLATE_CATEGORY
  ).toUpperCase();

  if (form.category === 'AUTHENTICATION') {
    form.addSecurityRecommendation =
      body?.add_security_recommendation !== false;
    form.codeExpirationMinutes = Number(footer?.code_expiration_minutes || 10);
    return form;
  }

  form.bodyText = body?.text || '';
  const bodyExampleRow = Array.isArray(body?.example?.body_text?.[0])
    ? body.example.body_text[0]
    : body?.example?.body_text;
  form.bodyExamples = arrayToExampleMap(bodyExampleRow);

  if (carouselComp && Array.isArray(carouselComp.cards)) {
    form.isCarousel = true;
    form.carouselCards = carouselComp.cards.map(card => {
      const cardComponents = Array.isArray(card?.components)
        ? card.components
        : [];
      const cardHeader = cardComponents.find(c => c?.type === 'HEADER');
      const cardBody = cardComponents.find(c => c?.type === 'BODY');
      const cardButtons = cardComponents.find(c => c?.type === 'BUTTONS');
      const cardExamples = Array.isArray(cardBody?.example?.body_text?.[0])
        ? cardBody.example.body_text[0]
        : cardBody?.example?.body_text;

      return {
        headerType: String(cardHeader?.format || 'image').toLowerCase(),
        sampleMediaUrl: '',
        sampleMediaBlobId: '',
        bodyText: cardBody?.text || '',
        bodyExamples: arrayToExampleMap(cardExamples),
        buttons: Array.isArray(cardButtons?.buttons)
          ? cardButtons.buttons.map(extractButtonFromComponent)
          : [],
      };
    });
    return form;
  }

  if (header) {
    const format = String(header.format || 'none').toLowerCase();
    form.headerType = ['text', 'image', 'video', 'document'].includes(format)
      ? format
      : 'none';
    if (form.headerType === 'text') {
      form.headerText = header.text || '';
      form.headerExamples = arrayToExampleMap(header?.example?.header_text);
    }
  }

  form.footerText = footer?.text || '';
  form.buttons = Array.isArray(buttonsComp?.buttons)
    ? buttonsComp.buttons.map(extractButtonFromComponent)
    : [];

  return form;
};

export const buildWhatsAppTemplatePayload = (
  form,
  { includeEmptyDisplayName = false } = {}
) => {
  const displayName = compactString(form.displayName);
  const basePayload = {
    name: compactString(form.name),
    language: form.language,
    category: form.category,
    ...(displayName || includeEmptyDisplayName
      ? { display_name: displayName }
      : {}),
  };

  if (form.category === 'AUTHENTICATION') {
    return {
      ...basePayload,
      add_security_recommendation: Boolean(form.addSecurityRecommendation),
      code_expiration_minutes: Number(form.codeExpirationMinutes),
    };
  }

  if (form.isCarousel) {
    return {
      ...basePayload,
      header_type: 'none',
      header_text: '',
      body_text: compactString(form.bodyText),
      footer_text: '',
      sample_media_url: '',
      body_examples: compactObject(form.bodyExamples),
      header_examples: {},
      buttons: [],
      carousel_cards: form.carouselCards.map(normalizeCarouselCard),
    };
  }

  const rawBodyText = compactString(form.bodyText);
  const hasSemanticBodyTokens = (
    rawBodyText.match(/{{\s*([^}]+?)\s*}}/g) || []
  ).some(token => {
    const inner = token.replace(/{{|}}/g, '').trim();
    return !/^\d+$/.test(inner) && Boolean(findSemanticVariableByToken(inner));
  });
  const serializedBody = hasSemanticBodyTokens
    ? serializeSemanticTemplateText(rawBodyText, form.bodyExamples)
    : null;

  return {
    ...basePayload,
    header_type: form.headerType,
    header_text: compactString(form.headerText),
    body_text: serializedBody ? serializedBody.serializedText : rawBodyText,
    footer_text: compactString(form.footerText),
    sample_media_url: compactString(form.sampleMediaUrl),
    sample_media_blob_id: compactString(form.sampleMediaBlobId),
    body_examples: compactObject(
      serializedBody
        ? { ...serializedBody.examples, ...compactObject(form.bodyExamples) }
        : form.bodyExamples
    ),
    header_examples: compactObject(form.headerExamples),
    buttons: form.buttons.map(normalizeTemplateButton),
  };
};

export const groupWhatsAppTemplates = templates => {
  const groupedTemplates = Array.from(templates || []).reduce(
    (acc, template) => {
      const templateName = String(template?.name || '').trim();
      if (!templateName) {
        return acc;
      }

      const existingGroup = acc.get(templateName) || [];
      existingGroup.push(template);
      acc.set(templateName, existingGroup);
      return acc;
    },
    new Map()
  );

  return [...groupedTemplates.entries()]
    .map(([name, variants]) => {
      const sortedVariants = [...variants].sort(compareTemplateVariants);
      const primaryVariant =
        sortedVariants.find(
          variant => String(variant?.status || '').toUpperCase() === 'APPROVED'
        ) || sortedVariants[0];

      const displayName =
        compactString(primaryVariant?.display_name) ||
        compactString(
          sortedVariants.find(variant => compactString(variant?.display_name))
            ?.display_name
        );

      return {
        name,
        displayName,
        category: primaryVariant?.category || sortedVariants[0]?.category || '',
        primaryVariant,
        variants: sortedVariants,
        languages: [
          ...new Set(sortedVariants.map(({ language }) => language || 'en')),
        ],
      };
    })
    .sort(compareTemplateNames);
};

export const getTemplateBodyPreview = template => {
  return findComponentByType(template, COMPONENT_TYPES.BODY)?.text || '';
};

export const getTemplateFooterPreview = template => {
  return findComponentByType(template, COMPONENT_TYPES.FOOTER)?.text || '';
};

export const getTemplateHeaderPreview = template => {
  const headerComponent = findComponentByType(template, COMPONENT_TYPES.HEADER);
  if (!headerComponent) return '';

  if (String(headerComponent.format).toUpperCase() === 'TEXT') {
    return headerComponent.text || '';
  }

  return headerComponent.format || '';
};

// describeVariant adds the texts a page shows for a variant (e.g. «Русский» for 'ru'), so people can search by what they see.
export const matchesWhatsAppTemplateSearch = (
  template,
  query,
  describeVariant = () => []
) => {
  const normalizedQuery = query.trim().toLowerCase();
  if (!normalizedQuery) return true;

  const variants = Array.isArray(template?.variants)
    ? template.variants
    : [template].filter(Boolean);

  const searchHaystack = [
    template.name,
    template.displayName,
    ...variants.flatMap(variant => [
      variant.display_name,
      variant.language,
      variant.category,
      variant.status,
      variant.rejected_reason,
      getTemplateBodyPreview(variant),
      getTemplateHeaderPreview(variant),
      getTemplateFooterPreview(variant),
      ...describeVariant(variant),
    ]),
  ]
    .filter(Boolean)
    .join(' ')
    .toLowerCase();

  return searchHaystack.includes(normalizedQuery);
};

export const sortWhatsAppTemplates = templates => {
  return [...templates].sort(compareTemplateNames);
};

const TEMPLATE_IN_REVIEW_STATUSES = ['PENDING', 'IN_APPEAL'];

// Templates are counted by name, the way the templates page lists them (one
// card per name, all languages).
const countTemplateNamesWithStatus = (templates, statuses) => {
  const names = (Array.isArray(templates) ? templates : [])
    .filter(
      template =>
        template?.name &&
        statuses.includes(String(template.status || '').toUpperCase())
    )
    .map(template => template.name);

  return new Set(names).size;
};

// How many templates WhatsApp is still reviewing.
export const countWhatsAppTemplatesInReview = templates =>
  countTemplateNamesWithStatus(templates, TEMPLATE_IN_REVIEW_STATUSES);

// How many templates WhatsApp has approved, whether or not a conversation can
// use them (an admin may hide some; surveys and some formats are not sendable).
export const countApprovedWhatsAppTemplates = templates =>
  countTemplateNamesWithStatus(templates, ['APPROVED']);

export const getTemplateStatusTone = status => {
  const normalizedStatus = String(status || '').toUpperCase();

  if (normalizedStatus === 'APPROVED') {
    return 'teal';
  }

  if (normalizedStatus === 'REJECTED' || normalizedStatus === 'DISABLED') {
    return 'ruby';
  }

  return 'amber';
};

const uniqueTemplateVariables = text => [
  ...new Set(extractTemplateVariables(text || '')),
];

export const getTemplateParameterDefinitions = template => {
  if (!template?.components?.length) {
    return [];
  }

  const definitions = [];
  const bodyComponent = findComponentByType(template, COMPONENT_TYPES.BODY);
  const headerComponent = findComponentByType(template, COMPONENT_TYPES.HEADER);
  const buttonComponents = template.components.filter(
    component => component.type === COMPONENT_TYPES.BUTTONS
  );

  uniqueTemplateVariables(bodyComponent?.text).forEach(variable => {
    definitions.push({
      key: `body.${variable}`,
      label: `{{${variable}}}`,
      section: 'body',
    });
  });

  if (String(headerComponent?.format || '').toUpperCase() === 'TEXT') {
    uniqueTemplateVariables(headerComponent?.text).forEach(variable => {
      definitions.push({
        key: `header.${variable}`,
        label: `header {{${variable}}}`,
        section: 'header',
      });
    });
  }

  if (
    MEDIA_FORMATS.includes(String(headerComponent?.format || '').toUpperCase())
  ) {
    definitions.push({
      key: 'header.media_url',
      label: 'header.media_url',
      section: 'header',
    });

    if (String(headerComponent?.format || '').toUpperCase() === 'DOCUMENT') {
      definitions.push({
        key: 'header.media_name',
        label: 'header.media_name',
        section: 'header',
      });
    }
  }

  buttonComponents.forEach(buttonComponent => {
    buttonComponent.buttons?.forEach((button, index) => {
      if (
        button.type === 'COPY_CODE' ||
        (button.type === 'URL' && String(button.url || '').includes('{{'))
      ) {
        definitions.push({
          key: `buttons.${index}`,
          label: `button_${index + 1}`,
          section: 'buttons',
        });
      }
    });
  });

  return definitions;
};

const isPlainObject = value =>
  Boolean(value) && typeof value === 'object' && !Array.isArray(value);

const DEFAULT_TEMPLATE_PARAM_LABELS = {
  header: 'Header',
  mediaName: 'File',
  mediaUrl: 'URL',
  mediaId: 'Media ID',
  button: 'Button',
  card: 'Card',
  catalog: 'Catalog',
  catalogThumbnail: 'Thumbnail product',
};

const formatHeaderFieldLabel = (field, labels) => {
  if (field === 'media_name') return `${labels.header} · ${labels.mediaName}`;
  if (field === 'media_url') return `${labels.header} · ${labels.mediaUrl}`;
  if (field === 'media_id') return `${labels.header} · ${labels.mediaId}`;
  return `${labels.header} {{${field}}}`;
};

export const getProcessedTemplateParamEntries = (
  templateParams,
  customLabels = {}
) => {
  const processedParams =
    templateParams?.processed_params || templateParams?.processedParams;
  if (!processedParams) return [];

  const labels = {
    ...DEFAULT_TEMPLATE_PARAM_LABELS,
    ...customLabels,
  };
  const entries = [];

  if (Array.isArray(processedParams)) {
    processedParams.forEach((value, index) => {
      if (value === null || value === undefined || value === '') return;
      if (typeof value === 'object') return;
      entries.push({
        key: `legacy.${index}`,
        label: `{{${index + 1}}}`,
        value: String(value),
      });
    });
    return entries;
  }

  if (!isPlainObject(processedParams)) return entries;

  if (isPlainObject(processedParams.header)) {
    Object.entries(processedParams.header).forEach(([key, value]) => {
      if (!value) return;

      entries.push({
        key: `header.${key}`,
        label: formatHeaderFieldLabel(key, labels),
        value: String(value),
      });
    });
  }

  if (isPlainObject(processedParams.body)) {
    Object.entries(processedParams.body).forEach(([key, value]) => {
      if (!value) return;

      entries.push({
        key: `body.${key}`,
        label: `{{${key}}}`,
        value: String(value),
      });
    });
  }

  if (Array.isArray(processedParams.buttons)) {
    processedParams.buttons.forEach((button, index) => {
      if (!button?.parameter) return;

      entries.push({
        key: `buttons.${index}`,
        label: `${labels.button} ${index + 1}`,
        value: String(button.parameter),
      });
    });
  }

  if (Array.isArray(processedParams.carousel?.cards)) {
    processedParams.carousel.cards.forEach((card, cardIndex) => {
      const prefix = `${labels.card} ${cardIndex + 1}`;
      const cardHeader = isPlainObject(card?.header) ? card.header : {};

      ['media_name', 'media_url', 'media_id'].forEach(field => {
        if (!cardHeader[field]) return;
        entries.push({
          key: `carousel.${cardIndex}.header.${field}`,
          label: `${prefix} · ${formatHeaderFieldLabel(field, labels)}`,
          value: String(cardHeader[field]),
        });
      });

      if (isPlainObject(card?.body)) {
        Object.entries(card.body).forEach(([key, value]) => {
          if (!value) return;
          entries.push({
            key: `carousel.${cardIndex}.body.${key}`,
            label: `${prefix} · {{${key}}}`,
            value: String(value),
          });
        });
      }

      if (Array.isArray(card?.buttons)) {
        card.buttons.forEach((button, buttonIndex) => {
          if (!button?.parameter) return;
          entries.push({
            key: `carousel.${cardIndex}.buttons.${buttonIndex}`,
            label: `${prefix} · ${labels.button} ${buttonIndex + 1}`,
            value: String(button.parameter),
          });
        });
      }
    });
  }

  if (isPlainObject(processedParams.catalog)) {
    Object.entries(processedParams.catalog).forEach(([key, value]) => {
      if (!value || typeof value === 'object') return;
      const fieldLabel =
        key === 'thumbnail_product_retailer_id' ? labels.catalogThumbnail : key;
      entries.push({
        key: `catalog.${key}`,
        label: `${labels.catalog} · ${fieldLabel}`,
        value: String(value),
      });
    });
  }

  Object.entries(processedParams).forEach(([key, value]) => {
    if (value === null || value === undefined || value === '') return;
    if (typeof value === 'object') return;

    entries.push({
      key: `legacy.${key}`,
      label: `{{${key}}}`,
      value: String(value),
    });
  });

  return entries;
};

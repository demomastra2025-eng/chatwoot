import camelcaseKeys from 'camelcase-keys';
import { parseAPIErrorResponse } from 'dashboard/store/utils/api';
import { preserveCustomAttributeKeys } from 'dashboard/utils/preserveCustomAttributeKeys';

const normalizeRecord = payload => {
  return preserveCustomAttributeKeys(
    payload,
    camelcaseKeys(payload, { deep: true })
  );
};

export const normalizePayload = data => normalizeRecord(data?.payload || []);

export const normalizeMeta = data => {
  const rawMeta = data?.meta || {};
  const meta = camelcaseKeys(rawMeta, { deep: true });
  // ISO currency codes are identifiers; camelcaseKeys would turn KZT into kzt.
  if (rawMeta.stage_amounts_minor) {
    meta.stageAmountsMinor = rawMeta.stage_amounts_minor;
  }
  if (rawMeta.pipeline_amounts_minor) {
    meta.pipelineAmountsMinor = rawMeta.pipeline_amounts_minor;
  }
  return meta;
};

const normalizeErrorMessage = (value, fallback = '') => {
  if (typeof value === 'string') return value;
  if (typeof value?.message === 'string') return value.message;
  return fallback;
};

const isPlainObject = value =>
  Boolean(value) && typeof value === 'object' && !Array.isArray(value);

const TRANSPORT_ERROR_PATTERN =
  /^(?:Request failed with status code \d+|Network Error)$/i;

const NON_FIELD_DETAIL_KEYS = new Set([
  'closing_reason_options',
  'closingReasonOptions',
  'invalid_reasons',
  'invalidReasons',
  'missing_fields',
  'missingFields',
  'rule_violations',
  'ruleViolations',
]);

const BUILTIN_FIELD_TRANSLATION_KEYS = {
  amount: 'CRM.DEALS.FORM.AMOUNT',
  amount_minor: 'CRM.DEALS.FORM.AMOUNT',
  amountMinor: 'CRM.DEALS.FORM.AMOUNT',
  company: 'CRM.DEALS.FORM.COMPANY',
  company_id: 'CRM.DEALS.FORM.COMPANY',
  companyId: 'CRM.DEALS.FORM.COMPANY',
  currency: 'CRM.DEALS.FORM.CURRENCY',
  description: 'CRM.DEALS.FORM.DESCRIPTION',
  expected_close_on: 'CRM.DEALS.FORM.EXPECTED_CLOSE_ON',
  expectedCloseOn: 'CRM.DEALS.FORM.EXPECTED_CLOSE_ON',
  external_ref: 'CRM.DEALS.FORM.EXTERNAL_REF',
  externalRef: 'CRM.DEALS.FORM.EXTERNAL_REF',
  owner: 'CRM.DEALS.FORM.OWNER',
  owner_id: 'CRM.DEALS.FORM.OWNER',
  ownerId: 'CRM.DEALS.FORM.OWNER',
  pipeline: 'CRM.DEALS.FORM.PIPELINE',
  pipeline_id: 'CRM.DEALS.FORM.PIPELINE',
  pipelineId: 'CRM.DEALS.FORM.PIPELINE',
  primary_contact_id: 'CRM.DEALS.FORM.PRIMARY_CONTACT',
  primaryContactId: 'CRM.DEALS.FORM.PRIMARY_CONTACT',
  stage: 'CRM.DEALS.FORM.STAGE',
  stage_id: 'CRM.DEALS.FORM.STAGE',
  stageId: 'CRM.DEALS.FORM.STAGE',
  team: 'CRM.DEALS.FORM.TEAM',
  team_id: 'CRM.DEALS.FORM.TEAM',
  teamId: 'CRM.DEALS.FORM.TEAM',
  title: 'CRM.DEALS.FORM.TITLE',
  win_probability: 'CRM.DEALS.FORM.WIN_PROBABILITY',
  winProbability: 'CRM.DEALS.FORM.WIN_PROBABILITY',
};

const BUILTIN_SERVER_LABEL_TRANSLATION_KEYS = {
  Название: 'CRM.DEALS.FORM.TITLE',
  Описание: 'CRM.DEALS.FORM.DESCRIPTION',
  Ответственный: 'CRM.DEALS.FORM.OWNER',
  Команда: 'CRM.DEALS.FORM.TEAM',
  Компания: 'CRM.DEALS.FORM.COMPANY',
  'Основной контакт': 'CRM.DEALS.FORM.PRIMARY_CONTACT',
  Сумма: 'CRM.DEALS.FORM.AMOUNT',
  Валюта: 'CRM.DEALS.FORM.CURRENCY',
  'Ожидаемая дата закрытия': 'CRM.DEALS.FORM.EXPECTED_CLOSE_ON',
  'Вероятность выигрыша': 'CRM.DEALS.FORM.WIN_PROBABILITY',
};

const extractRawFieldErrors = rawData => {
  if (!isPlainObject(rawData)) return null;

  const sources = [
    rawData.details,
    rawData.field_errors,
    rawData.fieldErrors,
    isPlainObject(rawData.errors) ? rawData.errors : null,
  ].filter(isPlainObject);

  if (!sources.length) return null;

  const merged = {};
  sources.forEach(source => {
    Object.entries(source).forEach(([key, value]) => {
      if (NON_FIELD_DETAIL_KEYS.has(key)) return;

      let nextValues = [];
      if (Array.isArray(value)) {
        nextValues = value.filter(
          item => typeof item === 'string' && item.trim()
        );
      } else if (typeof value === 'string' && value.trim()) {
        nextValues = [value];
      }

      if (!nextValues.length) return;
      merged[key] = [...(merged[key] || []), ...nextValues];
    });
  });

  return Object.keys(merged).length ? merged : null;
};

const extractRawErrorList = rawData => {
  if (!isPlainObject(rawData) || !Array.isArray(rawData.errors)) return null;

  const messages = rawData.errors
    .filter(item => typeof item === 'string' && item.trim())
    .map(item => item.trim());

  return messages.length ? messages : null;
};

export const extractCrmError = error => {
  const rawData = isPlainObject(error?.response?.data)
    ? error.response.data
    : {};
  const rawDetails = extractRawFieldErrors(rawData);
  const rawErrors = extractRawErrorList(rawData);
  const payload = camelcaseKeys(rawData, { deep: true });
  const fallbackMessage = normalizeErrorMessage(
    parseAPIErrorResponse(error),
    normalizeErrorMessage(error)
  );

  return {
    code: payload.code || 'UNKNOWN_ERROR',
    details: payload.details || null,
    message: normalizeErrorMessage(
      payload.error,
      normalizeErrorMessage(payload.message, fallbackMessage)
    ),
    rawDetails,
    rawErrors,
    status: error?.response?.status || 500,
  };
};

const resolveCrmErrorPayload = error => {
  if (!error?.response && error?.code && typeof error.message === 'string') {
    return error;
  }

  return extractCrmError(error);
};

const translateOrFallback = (t, key, fallback, params = {}) => {
  // eslint-disable-next-line @intlify/vue-i18n/no-dynamic-keys
  const translated = t(key, params);
  return translated === key ? fallback : translated;
};

const humanizeFieldKey = rawKey =>
  String(rawKey || '')
    .replace(/^custom_attributes\./, '')
    .replace(/^customAttributes\./, '')
    .replace(/([a-z])([A-Z])/g, '$1 $2')
    .replace(/[_-]+/g, ' ')
    .trim();

const resolveMissingFieldLabel = (field, t, fieldLabels = {}) => {
  if (typeof field === 'string') {
    const trimmed = field.trim();
    if (!trimmed) return '';
    const builtinKey =
      BUILTIN_FIELD_TRANSLATION_KEYS[trimmed] ||
      BUILTIN_SERVER_LABEL_TRANSLATION_KEYS[trimmed];
    if (builtinKey && typeof t === 'function') {
      return translateOrFallback(t, builtinKey, trimmed);
    }
    return fieldLabels[trimmed] || trimmed;
  }

  if (!field || typeof field !== 'object') return '';

  const key = String(field.key || '').trim();
  const label = String(field.label || '').trim();
  const isCustomField = field.custom === true;

  if (isCustomField) {
    return fieldLabels[key] || label || humanizeFieldKey(key);
  }

  const builtinKey =
    BUILTIN_FIELD_TRANSLATION_KEYS[key] ||
    (!key ? BUILTIN_SERVER_LABEL_TRANSLATION_KEYS[label] : null);
  if (builtinKey && typeof t === 'function') {
    return translateOrFallback(t, builtinKey, label || humanizeFieldKey(key));
  }

  return fieldLabels[key] || label || humanizeFieldKey(key);
};

const resolveMissingFieldLabels = (payload, t, fieldLabels = {}) => {
  return (payload.details?.missingFields || [])
    .map(field => resolveMissingFieldLabel(field, t, fieldLabels))
    .filter(Boolean)
    .join(', ');
};

const resolveValidationFieldLabel = (rawKey, t, fieldLabels = {}) => {
  if (!rawKey || rawKey === 'base') return '';

  const customAttributeKey = rawKey
    .replace(/^custom_attributes\./, '')
    .replace(/^customAttributes\./, '');

  if (fieldLabels[rawKey]) return fieldLabels[rawKey];
  if (customAttributeKey !== rawKey && fieldLabels[customAttributeKey]) {
    return fieldLabels[customAttributeKey];
  }

  const translationKey =
    BUILTIN_FIELD_TRANSLATION_KEYS[rawKey] ||
    BUILTIN_FIELD_TRANSLATION_KEYS[rawKey.toLowerCase()];
  if (translationKey) {
    return translateOrFallback(t, translationKey, humanizeFieldKey(rawKey));
  }

  return humanizeFieldKey(rawKey);
};

const stripLeadingRawFieldPrefix = (rawKey, detailMessage) => {
  const candidates = [
    rawKey,
    humanizeFieldKey(rawKey),
    humanizeFieldKey(rawKey).replace(/ id$/i, ''),
  ].filter(Boolean);

  const matched = candidates.reduce((result, candidate) => {
    if (result) return result;
    const escaped = candidate.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
    const regex = new RegExp(`^${escaped}\\s+(.+)$`, 'i');
    const match = detailMessage.match(regex);
    return match?.[1] ? match[1].trim() : '';
  }, '');

  return matched || detailMessage;
};

const formatSingleFieldValidationMessage = (
  rawKey,
  rawMessage,
  t,
  fieldLabels = {}
) => {
  const detailMessage = String(rawMessage || '').trim();
  if (!detailMessage) return '';

  if (/must be present when amount_minor is set/i.test(detailMessage)) {
    return translateOrFallback(
      t,
      'CRM.ERRORS.VALIDATION.CURRENCY_REQUIRED_WITH_AMOUNT',
      detailMessage
    );
  }

  if (/must belong to the selected pipeline/i.test(detailMessage)) {
    return translateOrFallback(
      t,
      'CRM.ERRORS.VALIDATION.STAGE_PIPELINE_MISMATCH',
      detailMessage
    );
  }

  const fieldLabel = resolveValidationFieldLabel(rawKey, t, fieldLabels);
  const strippedDetail = stripLeadingRawFieldPrefix(rawKey, detailMessage);
  const defaultFormatted =
    fieldLabel &&
    !detailMessage.toLowerCase().startsWith(fieldLabel.toLowerCase())
      ? `${fieldLabel}: ${strippedDetail}`
      : detailMessage;

  if (fieldLabel && /^(?:is required|can't be blank)$/i.test(strippedDetail)) {
    return translateOrFallback(
      t,
      'CRM.ERRORS.VALIDATION.FIELD_REQUIRED',
      defaultFormatted,
      { field: fieldLabel }
    );
  }

  if (fieldLabel && /must be an integer/i.test(strippedDetail)) {
    return translateOrFallback(
      t,
      'CRM.ERRORS.VALIDATION.FIELD_INTEGER',
      defaultFormatted,
      { field: fieldLabel }
    );
  }

  const minMatch = strippedDetail.match(
    /must be greater than or equal to ([+-]?\d+(?:[.,]\d+)?)/i
  );
  if (fieldLabel && minMatch?.[1]) {
    return translateOrFallback(
      t,
      'CRM.ERRORS.VALIDATION.FIELD_MIN',
      defaultFormatted,
      { field: fieldLabel, min: minMatch[1] }
    );
  }

  const maxMatch = strippedDetail.match(
    /must be less than or equal to ([+-]?\d+(?:[.,]\d+)?)/i
  );
  if (fieldLabel && maxMatch?.[1]) {
    return translateOrFallback(
      t,
      'CRM.ERRORS.VALIDATION.FIELD_MAX',
      defaultFormatted,
      { field: fieldLabel, max: maxMatch[1] }
    );
  }

  if (fieldLabel && /must be between 0 and 100/i.test(strippedDetail)) {
    return translateOrFallback(
      t,
      'CRM.ERRORS.VALIDATION.FIELD_PERCENT',
      defaultFormatted,
      { field: fieldLabel }
    );
  }

  return defaultFormatted;
};

const formatValidationTextMessage = (rawText, t, fieldLabels = {}) => {
  const text = String(rawText || '').trim();
  if (!text || TRANSPORT_ERROR_PATTERN.test(text)) return '';

  const prefixedFieldMatch = text.match(/^([a-z][a-z0-9_.]*)\s+(.+)$/i);
  if (prefixedFieldMatch) {
    const matchedKey = prefixedFieldMatch[1];
    const lowerKey = matchedKey.toLowerCase();
    const isKnownKey =
      Boolean(BUILTIN_FIELD_TRANSLATION_KEYS[matchedKey]) ||
      Boolean(BUILTIN_FIELD_TRANSLATION_KEYS[lowerKey]) ||
      matchedKey.startsWith('custom_attributes.') ||
      matchedKey.startsWith('customAttributes.');

    if (isKnownKey) {
      let resolvedKey = matchedKey;
      if (
        !BUILTIN_FIELD_TRANSLATION_KEYS[matchedKey] &&
        BUILTIN_FIELD_TRANSLATION_KEYS[lowerKey]
      ) {
        resolvedKey = lowerKey;
      }
      return formatSingleFieldValidationMessage(
        resolvedKey,
        text,
        t,
        fieldLabels
      );
    }
  }

  return formatSingleFieldValidationMessage('base', text, t, fieldLabels);
};

const extractDetailFieldMessages = detailsSource => {
  if (!isPlainObject(detailsSource)) return [];

  const entries = [];
  Object.entries(detailsSource).forEach(([fieldKey, value]) => {
    if (NON_FIELD_DETAIL_KEYS.has(fieldKey)) return;

    let messages = [];
    if (Array.isArray(value)) {
      messages = value.filter(item => typeof item === 'string' && item.trim());
    } else if (typeof value === 'string' && value.trim()) {
      messages = [value];
    }

    messages.forEach(message => {
      entries.push([fieldKey, message]);
    });
  });

  return entries;
};

export const extractCrmValidationErrors = (error, t, options = {}) => {
  const payload = resolveCrmErrorPayload(error);
  const fieldLabels = options.fieldLabels || {};
  const missingFields = resolveMissingFieldLabels(payload, t, fieldLabels);

  if (payload.code === 'DEAL_STAGE_REQUIRES_FIELDS' && missingFields) {
    return [
      translateOrFallback(
        t,
        'CRM.ERRORS.DEAL_STAGE_REQUIRES_FIELDS',
        payload.message,
        { fields: missingFields }
      ),
    ];
  }

  if (payload.code === 'TASK_STATUS_REQUIRES_FIELDS' && missingFields) {
    return [
      translateOrFallback(
        t,
        'CRM.ERRORS.TASK_STATUS_REQUIRES_FIELDS',
        payload.message,
        { fields: missingFields }
      ),
    ];
  }

  const detailEntries = extractDetailFieldMessages(
    payload.rawDetails || payload.details
  );
  const formattedFromDetails = detailEntries
    .map(([fieldKey, detailMessage]) =>
      formatSingleFieldValidationMessage(
        fieldKey,
        detailMessage,
        t,
        fieldLabels
      )
    )
    .filter(Boolean);

  const formattedFromList = (payload.rawErrors || [])
    .map(rawError => formatValidationTextMessage(rawError, t, fieldLabels))
    .filter(Boolean);

  const formatted = [...formattedFromDetails, ...formattedFromList];
  if (formatted.length) {
    return [...new Set(formatted)];
  }

  const formattedMessage = formatValidationTextMessage(
    payload.message,
    t,
    fieldLabels
  );
  return formattedMessage ? [formattedMessage] : [];
};

export const formatCrmErrorMessage = (error, t, options = {}) => {
  const payload = resolveCrmErrorPayload(error);
  const missingFields = resolveMissingFieldLabels(
    payload,
    t,
    options.fieldLabels
  );

  switch (payload.code) {
    case 'DUPLICATE_EXTERNAL_REF':
      return t('CRM.ERRORS.DUPLICATE_EXTERNAL_REF');
    case 'DUPLICATE_IDEMPOTENCY_KEY':
      return t('CRM.ERRORS.DUPLICATE_IDEMPOTENCY_KEY');
    case 'IDEMPOTENCY_KEY_REUSED':
      return t('CRM.ERRORS.IDEMPOTENCY_KEY_REUSED');
    case 'DEAL_STAGE_INVALID_CLOSING_REASONS':
      return t('CRM.ERRORS.DEAL_STAGE_INVALID_CLOSING_REASONS');
    case 'DEAL_STAGE_INVALID_TRANSITION_REASON':
      return t('CRM.ERRORS.DEAL_STAGE_INVALID_TRANSITION_REASON');
    case 'DEAL_STAGE_REQUIRES_CLOSING_REASONS':
      return t('CRM.ERRORS.DEAL_STAGE_REQUIRES_CLOSING_REASONS');
    case 'DEAL_STAGE_REQUIRES_TRANSITION_REASON':
      return t('CRM.ERRORS.DEAL_STAGE_REQUIRES_TRANSITION_REASON');
    case 'DEAL_STAGE_REQUIRES_FIELDS':
      return missingFields
        ? translateOrFallback(
            t,
            'CRM.ERRORS.DEAL_STAGE_REQUIRES_FIELDS',
            payload.message,
            { fields: missingFields }
          )
        : payload.message || t('CRM.ERRORS.VALIDATION_ERROR');
    case 'DEAL_STAGE_ENTRY_RESTRICTED':
      return t('CRM.ERRORS.DEAL_STAGE_ENTRY_RESTRICTED');
    case 'STAGE_RULE_OVERRIDE_FORBIDDEN':
      return t('CRM.ERRORS.STAGE_RULE_OVERRIDE_FORBIDDEN');
    case 'STAGE_RULE_OVERRIDE_REASON_REQUIRED':
      return t('CRM.ERRORS.STAGE_RULE_OVERRIDE_REASON_REQUIRED');
    case 'DEAL_TRANSITION_NOT_UNDOABLE':
      return t('CRM.ERRORS.DEAL_TRANSITION_NOT_UNDOABLE');
    case 'FEATURE_DISABLED':
      return t('CRM.ERRORS.FEATURE_DISABLED');
    case 'NOT_FOUND':
      return t('CRM.ERRORS.NOT_FOUND');
    case 'PIPELINE_HAS_DEALS':
      return t('CRM.ERRORS.PIPELINE_HAS_DEALS', {
        count: payload.details?.dealCount ?? 0,
      });
    case 'PIPELINE_MUST_BE_ARCHIVED':
      return t('CRM.ERRORS.PIPELINE_MUST_BE_ARCHIVED');
    case 'PIPELINE_HAS_HISTORY':
      return t('CRM.ERRORS.PIPELINE_HAS_HISTORY');
    case 'STAGE_HAS_DEALS':
      return t('CRM.ERRORS.STAGE_HAS_DEALS', {
        count: payload.details?.dealCount ?? 0,
      });
    case 'STAGE_HAS_HISTORY':
      return t('CRM.ERRORS.STAGE_HAS_HISTORY');
    case 'RECORD_NOT_DESTROYABLE':
      return t('CRM.ERRORS.RECORD_NOT_DESTROYABLE');
    case 'STANDARD_STAGE_LOCKED':
      return t('CRM.ERRORS.STANDARD_STAGE_LOCKED');
    case 'UNSORTED_STAGE_REQUIRES_FALLBACK':
      return t('CRM.ERRORS.UNSORTED_STAGE_REQUIRES_FALLBACK');
    case 'DEFAULT_STAGE_REQUIRES_FALLBACK':
      return t('CRM.ERRORS.DEFAULT_STAGE_REQUIRES_FALLBACK');
    case 'TASK_STATUS_HAS_TASKS':
      return t('CRM.ERRORS.TASK_STATUS_HAS_TASKS');
    case 'TASK_STATUS_REQUIRES_FIELDS':
      return missingFields
        ? translateOrFallback(
            t,
            'CRM.ERRORS.TASK_STATUS_REQUIRES_FIELDS',
            payload.message,
            { fields: missingFields }
          )
        : payload.message || t('CRM.ERRORS.VALIDATION_ERROR');
    case 'TASK_COMMAND_REQUIRED':
      return t('CRM.ERRORS.TASK_COMMAND_REQUIRED');
    case 'STALE_RECORD':
      return t('CRM.ERRORS.STALE_RECORD');
    case 'VALIDATION_ERROR': {
      const validationMessages = extractCrmValidationErrors(error, t, options);
      if (validationMessages.length) {
        return validationMessages.join(' ');
      }
      return t('CRM.ERRORS.VALIDATION_ERROR');
    }
    default:
      break;
  }

  if (
    payload.status === 422 ||
    payload.rawDetails ||
    payload.rawErrors?.length
  ) {
    const validationMessages = extractCrmValidationErrors(error, t, options);
    if (validationMessages.length) {
      return validationMessages.join(' ');
    }
    if (payload.status === 422) {
      return t('CRM.ERRORS.VALIDATION_ERROR');
    }
  }

  const formattedMessage = formatValidationTextMessage(
    payload.message,
    t,
    options.fieldLabels
  );
  if (formattedMessage) {
    return formattedMessage;
  }

  return payload.message || t('CRM.ERRORS.GENERIC');
};

export const compactPayload = payload => {
  return Object.entries(payload).reduce((result, [key, value]) => {
    if (value === '' || value === null || value === undefined) {
      return result;
    }

    if (Array.isArray(value) && value.length === 0) {
      return result;
    }

    result[key] = value;
    return result;
  }, {});
};

export const removeRecord = (records, recordId) =>
  records.filter(item => item.id !== Number(recordId));

export const upsertRecord = (records, record) => {
  const normalizedRecord = normalizeRecord(record);
  const existingIndex = records.findIndex(
    item => item.id === normalizedRecord.id
  );

  if (existingIndex === -1) {
    return [normalizedRecord, ...records];
  }

  const nextRecords = [...records];
  nextRecords.splice(existingIndex, 1, normalizedRecord);
  return nextRecords;
};

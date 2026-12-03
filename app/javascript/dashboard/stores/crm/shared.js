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

export const extractCrmError = error => {
  const rawDetails = error?.response?.data?.details;
  const payload = camelcaseKeys(error?.response?.data || {}, { deep: true });
  const fallbackMessage = normalizeErrorMessage(
    parseAPIErrorResponse(error),
    normalizeErrorMessage(error)
  );

  return {
    code: payload.code || 'UNKNOWN_ERROR',
    details: payload.details || null,
    message: normalizeErrorMessage(payload.error, fallbackMessage),
    rawDetails: isPlainObject(rawDetails) ? rawDetails : null,
    status: error?.response?.status || 500,
  };
};

const resolveCrmErrorPayload = error => {
  if (!error?.response && error?.code && typeof error.message === 'string') {
    return error;
  }

  return extractCrmError(error);
};

const resolveMissingFieldLabels = payload => {
  return (payload.details?.missingFields || [])
    .map(field => field?.label)
    .filter(Boolean)
    .join(', ');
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

const resolveValidationFieldLabel = (rawKey, t, fieldLabels = {}) => {
  if (!rawKey || rawKey === 'base') return '';

  const customAttributeKey = rawKey
    .replace(/^custom_attributes\./, '')
    .replace(/^customAttributes\./, '');

  if (fieldLabels[rawKey]) return fieldLabels[rawKey];
  if (customAttributeKey !== rawKey && fieldLabels[customAttributeKey]) {
    return fieldLabels[customAttributeKey];
  }

  const translationKey = BUILTIN_FIELD_TRANSLATION_KEYS[rawKey];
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
    const match = detailMessage.match(
      new RegExp(`^${escaped}\\s+(.+)$`, 'i')
    );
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
    /must be greater than or equal to ([^\s.,;]+)/i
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
    /must be less than or equal to ([^\s.,;]+)/i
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
  const missingFields = resolveMissingFieldLabels(payload);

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
  const formatted = detailEntries
    .map(([fieldKey, detailMessage]) =>
      formatSingleFieldValidationMessage(
        fieldKey,
        detailMessage,
        t,
        fieldLabels
      )
    )
    .filter(Boolean);

  if (formatted.length) {
    return [...new Set(formatted)];
  }

  const rawMessage = String(payload.message || '').trim();
  if (rawMessage && !TRANSPORT_ERROR_PATTERN.test(rawMessage)) {
    const prefixedFieldMatch = rawMessage.match(/^([a-z][a-z0-9_.]*)\s+(.+)$/i);
    if (
      prefixedFieldMatch &&
      (BUILTIN_FIELD_TRANSLATION_KEYS[prefixedFieldMatch[1]] ||
        prefixedFieldMatch[1].startsWith('custom_attributes.'))
    ) {
      return [
        formatSingleFieldValidationMessage(
          prefixedFieldMatch[1],
          rawMessage,
          t,
          fieldLabels
        ),
      ];
    }

    return [
      formatSingleFieldValidationMessage('base', rawMessage, t, fieldLabels),
    ];
  }

  return [];
};

export const formatCrmErrorMessage = (error, t, options = {}) => {
  const payload = resolveCrmErrorPayload(error);
  const missingFields = resolveMissingFieldLabels(payload);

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

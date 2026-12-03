import { describe, expect, it, vi } from 'vitest';

import {
  extractCrmValidationErrors,
  formatCrmErrorMessage,
  normalizeMeta,
} from './shared';

describe('normalizeMeta', () => {
  it('keeps ISO currency codes in aggregate keys', () => {
    expect(
      normalizeMeta({
        meta: {
          pipeline_amounts_minor: { KZT: 40000, USD: 10000 },
          stage_amounts_minor: { 12: { KZT: 40000 } },
          total_count: 3,
        },
      })
    ).toEqual({
      pipelineAmountsMinor: { KZT: 40000, USD: 10000 },
      stageAmountsMinor: { 12: { KZT: 40000 } },
      totalCount: 3,
    });
  });
});

describe('formatCrmErrorMessage', () => {
  it.each([
    [
      'UNSORTED_STAGE_REQUIRES_FALLBACK',
      'CRM.ERRORS.UNSORTED_STAGE_REQUIRES_FALLBACK',
    ],
    [
      'DEFAULT_STAGE_REQUIRES_FALLBACK',
      'CRM.ERRORS.DEFAULT_STAGE_REQUIRES_FALLBACK',
    ],
    ['IDEMPOTENCY_KEY_REUSED', 'CRM.ERRORS.IDEMPOTENCY_KEY_REUSED'],
    ['TASK_COMMAND_REQUIRED', 'CRM.ERRORS.TASK_COMMAND_REQUIRED'],
    ['DEAL_TRANSITION_NOT_UNDOABLE', 'CRM.ERRORS.DEAL_TRANSITION_NOT_UNDOABLE'],
  ])('localizes %s', (code, translationKey) => {
    const t = vi.fn(key => `translated:${key}`);

    expect(formatCrmErrorMessage({ code, message: 'fallback' }, t)).toBe(
      `translated:${translationKey}`
    );
    expect(t).toHaveBeenCalledWith(translationKey);
  });

  it.each([
    ['PIPELINE_HAS_DEALS', 'CRM.ERRORS.PIPELINE_HAS_DEALS'],
    ['STAGE_HAS_DEALS', 'CRM.ERRORS.STAGE_HAS_DEALS'],
  ])('passes the number of deals to %s', (code, translationKey) => {
    const t = vi.fn(key => `translated:${key}`);
    const error = {
      response: {
        data: { code, details: { deal_count: 7, archived_deal_count: 1 } },
        status: 422,
      },
    };

    expect(formatCrmErrorMessage(error, t)).toBe(
      `translated:${translationKey}`
    );
    expect(t).toHaveBeenCalledWith(translationKey, { count: 7 });
  });

  it('always returns a string for a native request error', () => {
    const t = vi.fn(key => `translated:${key}`);

    expect(formatCrmErrorMessage(new Error('Reload failed'), t)).toBe(
      'Reload failed'
    );
  });

  it('prefers the CRM response code over Axios transport metadata', () => {
    const t = vi.fn(key => `translated:${key}`);
    const error = {
      code: 'ERR_BAD_REQUEST',
      message: 'Request failed with status code 409',
      response: {
        data: { code: 'STALE_RECORD' },
        status: 409,
      },
    };

    expect(formatCrmErrorMessage(error, t)).toBe(
      'translated:CRM.ERRORS.STALE_RECORD'
    );
  });

  it('formats currency-required 422 validation errors with a specific localized message', () => {
    const t = vi.fn(key => `translated:${key}`);
    const error = {
      message: 'Request failed with status code 422',
      response: {
        data: {
          code: 'VALIDATION_ERROR',
          details: {
            currency: ['Currency must be present when amount_minor is set'],
          },
          error: 'Currency must be present when amount_minor is set',
        },
        status: 422,
      },
    };

    expect(formatCrmErrorMessage(error, t)).toBe(
      'translated:CRM.ERRORS.VALIDATION.CURRENCY_REQUIRED_WITH_AMOUNT'
    );
    expect(extractCrmValidationErrors(error, t)).toEqual([
      'translated:CRM.ERRORS.VALIDATION.CURRENCY_REQUIRED_WITH_AMOUNT',
    ]);
  });

  it('formats custom attribute 422 validation errors using custom field labels', () => {
    const t = vi.fn((key, params = {}) =>
      params.field ? `${key}(${params.field})` : `translated:${key}`
    );
    const error = {
      response: {
        data: {
          code: 'VALIDATION_ERROR',
          details: {
            'custom_attributes.service_type': ['is required'],
          },
          error: 'custom_attributes.service_type is required',
        },
        status: 422,
      },
    };

    expect(
      formatCrmErrorMessage(error, t, {
        fieldLabels: { service_type: 'Услуга по прайсу' },
      })
    ).toBe('CRM.ERRORS.VALIDATION.FIELD_REQUIRED(Услуга по прайсу)');
  });

  it('surfaces specific server error text when VALIDATION_ERROR has no details hash', () => {
    const t = vi.fn((key, params = {}) =>
      params.field ? `${key}(${params.field})` : key
    );
    const error = {
      message: 'Request failed with status code 422',
      response: {
        data: {
          code: 'VALIDATION_ERROR',
          error: 'expected_close_on must be YYYY-MM-DD',
        },
        status: 422,
      },
    };

    expect(formatCrmErrorMessage(error, t)).toBe(
      'expected close on: must be YYYY-MM-DD'
    );
  });

  it('falls back to generic VALIDATION_ERROR only when no specific detail or server message exists', () => {
    const t = vi.fn(key => `translated:${key}`);
    const error = {
      message: 'Request failed with status code 422',
      response: {
        data: { code: 'VALIDATION_ERROR' },
        status: 422,
      },
    };

    expect(formatCrmErrorMessage(error, t)).toBe(
      'translated:CRM.ERRORS.VALIDATION_ERROR'
    );
  });
});

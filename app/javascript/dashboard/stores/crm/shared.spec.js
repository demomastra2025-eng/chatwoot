import { describe, expect, it, vi } from 'vitest';
import enCrmLocale from 'dashboard/i18n/locale/en/crm.json';
import kkCrmLocale from 'dashboard/i18n/locale/kk/crm.json';
import ruCrmLocale from 'dashboard/i18n/locale/ru/crm.json';

const LOCALE_DICTS = {
  en: enCrmLocale,
  kk: kkCrmLocale,
  ru: ruCrmLocale,
};

const createLocaleT =
  lang =>
  (key, params = {}) => {
    const value = key
      .split('.')
      .reduce((acc, part) => (acc ? acc[part] : undefined), LOCALE_DICTS[lang]);
    if (typeof value !== 'string') return key;
    return Object.entries(params).reduce(
      (result, [paramKey, paramValue]) =>
        result.replace(new RegExp(`{${paramKey}}`, 'g'), String(paramValue)),
      value
    );
  };

import {
  extractCrmValidationErrors,
  formatCrmErrorMessage,
  formatCrmMissingFieldLabels,
  resolveCrmMissingFieldLabel,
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

describe('real EN/KK/RU 422 validation formats, field labels, and fractional bounds', () => {
  it.each([
    ['en', 'Amount: is required.', 'Select a currency when an amount is set.'],
    [
      'kk',
      'Сома: міндетті өріс.',
      'Мәміле сомасы көрсетілген кезде валютаны таңдаңыз.',
    ],
    [
      'ru',
      'Сумма: обязательное поле.',
      'Укажите валюту, если заполнена сумма сделки.',
    ],
  ])(
    'formats field_errors and errors dictionaries in %s without code',
    (lang, expectedAmount, expectedCurrency) => {
      const t = createLocaleT(lang);

      const fieldErrorsResponse = {
        message: 'Request failed with status code 422',
        response: {
          status: 422,
          data: {
            field_errors: {
              amount_minor: ['is required'],
              currency: ['Currency must be present when amount_minor is set'],
            },
          },
        },
      };
      expect(extractCrmValidationErrors(fieldErrorsResponse, t)).toEqual([
        expectedAmount,
        expectedCurrency,
      ]);
      expect(formatCrmErrorMessage(fieldErrorsResponse, t)).toBe(
        `${expectedAmount} ${expectedCurrency}`
      );

      const errorsDictResponse = {
        message: 'Request failed with status code 422',
        response: {
          status: 422,
          data: {
            errors: {
              amount_minor: ['is required'],
              currency: ['Currency must be present when amount_minor is set'],
            },
          },
        },
      };
      expect(extractCrmValidationErrors(errorsDictResponse, t)).toEqual([
        expectedAmount,
        expectedCurrency,
      ]);
      expect(formatCrmErrorMessage(errorsDictResponse, t)).toBe(
        `${expectedAmount} ${expectedCurrency}`
      );

      const errorsArrayResponse = {
        message: 'Request failed with status code 422',
        response: {
          status: 422,
          data: {
            errors: ['Currency must be present when amount_minor is set'],
          },
        },
      };
      expect(formatCrmErrorMessage(errorsArrayResponse, t)).toBe(
        expectedCurrency
      );
    }
  );

  it.each([
    ['en', 'Select a currency when an amount is set.', 'Amount: is required.'],
    [
      'kk',
      'Мәміле сомасы көрсетілген кезде валютаны таңдаңыз.',
      'Сома: міндетті өріс.',
    ],
    [
      'ru',
      'Укажите валюту, если заполнена сумма сделки.',
      'Сумма: обязательное поле.',
    ],
  ])(
    'localizes plain message responses without code in %s and preserves unknown server messages',
    (lang, expectedCurrency, expectedAmount) => {
      const t = createLocaleT(lang);

      expect(
        formatCrmErrorMessage(
          {
            response: {
              status: 422,
              data: {
                message: 'Currency must be present when amount_minor is set',
              },
            },
          },
          t
        )
      ).toBe(expectedCurrency);

      expect(
        formatCrmErrorMessage(
          {
            response: {
              status: 422,
              data: {
                message: 'amount_minor is required',
              },
            },
          },
          t
        )
      ).toBe(expectedAmount);

      expect(
        formatCrmErrorMessage(
          {
            response: {
              status: 422,
              data: {
                message: 'Custom backend rule rejected transition',
              },
            },
          },
          t
        )
      ).toBe('Custom backend rule rejected transition');
    }
  );

  it.each([
    ['en', 'Amount', 'Currency', 'Owner'],
    ['kk', 'Сома', 'Валюта', 'Иесі'],
    ['ru', 'Сумма', 'Валюта', 'Владелец'],
  ])(
    'localizes built-in stage required field labels in %s while preserving custom field labels',
    (lang, expectedAmount, expectedCurrency, expectedOwner) => {
      const t = createLocaleT(lang);
      const error = {
        response: {
          status: 422,
          data: {
            code: 'DEAL_STAGE_REQUIRES_FIELDS',
            error:
              'Заполните обязательные поля этапа: Сумма, Валюта, Ответственный, Ссылка на выход.',
            details: {
              missing_fields: [
                { key: 'amount_minor', label: 'Сумма', custom: false },
                { key: 'currency', label: 'Валюта', custom: false },
                { key: 'owner_id', label: 'Ответственный', custom: false },
                {
                  key: 'publication_link',
                  label: 'Ссылка на выход',
                  custom: true,
                },
              ],
            },
          },
        },
      };

      const formatted = formatCrmErrorMessage(error, t);
      const expectedList = `${expectedAmount}, ${expectedCurrency}, ${expectedOwner}, Ссылка на выход`;
      expect(formatted).toContain(expectedList);
      if (lang !== 'ru') {
        expect(formatted).not.toContain('Сумма');
      }
      expect(extractCrmValidationErrors(error, t)).toEqual([formatted]);
    }
  );

  it.each([
    ['en', 'Score: must be at least 1.5.', 'Score: must be at most 2.75.'],
    [
      'kk',
      'Score: кемінде 1.5 болуы керек.',
      'Score: 2.75 мәнінен аспауы керек.',
    ],
    [
      'ru',
      'Score: должно быть не меньше 1.5.',
      'Score: должно быть не больше 2.75.',
    ],
  ])(
    'preserves fractional numeric bounds (1.5 and 2.75) in %s',
    (lang, expectedMin, expectedMax) => {
      const t = createLocaleT(lang);
      const minError = {
        response: {
          status: 422,
          data: {
            code: 'VALIDATION_ERROR',
            details: {
              'custom_attributes.score': [
                'must be greater than or equal to 1.5',
              ],
            },
          },
        },
      };
      const maxError = {
        response: {
          status: 422,
          data: {
            code: 'VALIDATION_ERROR',
            details: {
              'custom_attributes.score': ['must be less than or equal to 2.75'],
            },
          },
        },
      };

      expect(
        formatCrmErrorMessage(minError, t, { fieldLabels: { score: 'Score' } })
      ).toBe(expectedMin);
      expect(
        formatCrmErrorMessage(maxError, t, { fieldLabels: { score: 'Score' } })
      ).toBe(expectedMax);
    }
  );

  it.each([
    ['en', 'Amount'],
    ['kk', 'Сома'],
    ['ru', 'Сумма'],
  ])(
    'never overwrites custom required field labels like { key: "amount", label: "Бюджет отдела" } in %s',
    (lang, expectedBuiltinAmount) => {
      const t = createLocaleT(lang);
      const customOnlyError = {
        response: {
          status: 422,
          data: {
            code: 'DEAL_STAGE_REQUIRES_FIELDS',
            error: 'Заполните обязательные поля этапа: Бюджет отдела.',
            details: {
              missing_fields: [{ key: 'amount', label: 'Бюджет отдела' }],
            },
          },
        },
      };

      const formattedWithoutCatalog = formatCrmErrorMessage(customOnlyError, t);
      expect(formattedWithoutCatalog).toContain('Бюджет отдела');
      expect(formattedWithoutCatalog).not.toContain('Amount');
      expect(formattedWithoutCatalog).not.toContain('Сома');
      expect(formattedWithoutCatalog).not.toContain('Сумма');

      const formattedWithCatalog = formatCrmErrorMessage(customOnlyError, t, {
        fieldLabels: { amount: 'Бюджет отдела' },
      });
      expect(formattedWithCatalog).toContain('Бюджет отдела');
      expect(formattedWithCatalog).not.toContain('Amount');
      expect(formattedWithCatalog).not.toContain('Сома');
      expect(formattedWithCatalog).not.toContain('Сумма');

      const mixedLabels = formatCrmMissingFieldLabels(
        [
          { key: 'amount_minor', label: 'Сумма', custom: false },
          { key: 'amount', label: 'Бюджет отдела' },
          { key: 'currency', label: 'Валюта договора' },
        ],
        t
      );
      expect(mixedLabels).toBe(
        `${expectedBuiltinAmount}, Бюджет отдела, Валюта договора`
      );
    }
  );

  it.each([
    [
      'en',
      'Amount: is required.',
      'Amount: is not a number',
      'Amount: must be at least 0.',
    ],
    [
      'kk',
      'Сома: міндетті өріс.',
      'Сома: is not a number',
      'Сома: кемінде 0 болуы керек.',
    ],
    [
      'ru',
      'Сумма: обязательное поле.',
      'Сумма: is not a number',
      'Сумма: должно быть не меньше 0.',
    ],
  ])(
    'recognizes multi-word built-in field names like "Amount minor" in plain 422 messages in %s',
    (lang, expectedRequired, expectedNonNumeric, expectedMin) => {
      const t = createLocaleT(lang);

      expect(
        formatCrmErrorMessage(
          {
            response: {
              status: 422,
              data: { message: "Amount minor can't be blank" },
            },
          },
          t
        )
      ).toBe(expectedRequired);

      expect(
        formatCrmErrorMessage(
          {
            response: {
              status: 422,
              data: { message: 'Amount minor can not be blank' },
            },
          },
          t
        )
      ).toBe(expectedRequired);

      const nonNumericFormatted = formatCrmErrorMessage(
        {
          response: {
            status: 422,
            data: { message: 'Amount minor is not a number' },
          },
        },
        t
      );
      expect(nonNumericFormatted).toBe(expectedNonNumeric);
      expect(nonNumericFormatted).not.toContain('Amount minor');
      expect(nonNumericFormatted).not.toContain('minor');

      expect(
        formatCrmErrorMessage(
          {
            response: {
              status: 422,
              data: {
                code: 'VALIDATION_ERROR',
                details: { amount_minor: ['Amount minor is not a number'] },
              },
            },
          },
          t
        )
      ).toBe(expectedNonNumeric);

      expect(
        formatCrmErrorMessage(
          {
            response: {
              status: 422,
              data: {
                message: 'Amount minor must be greater than or equal to 0',
              },
            },
          },
          t
        )
      ).toBe(expectedMin);
    }
  );

  it.each([
    [
      'en',
      'Score: must be at least 1.5e-07.',
      'Score: must be at most 2.75e-07.',
    ],
    [
      'kk',
      'Score: кемінде 1.5e-07 болуы керек.',
      'Score: 2.75e-07 мәнінен аспауы керек.',
    ],
    [
      'ru',
      'Score: должно быть не меньше 1.5e-07.',
      'Score: должно быть не больше 2.75e-07.',
    ],
  ])(
    'preserves scientific-notation numeric bounds (1.5e-07 and 2.75e-07) in %s',
    (lang, expectedMin, expectedMax) => {
      const t = createLocaleT(lang);
      const minError = {
        response: {
          status: 422,
          data: {
            code: 'VALIDATION_ERROR',
            details: {
              'custom_attributes.score': [
                'must be greater than or equal to 1.5e-07',
              ],
            },
          },
        },
      };
      const maxError = {
        response: {
          status: 422,
          data: {
            code: 'VALIDATION_ERROR',
            details: {
              'custom_attributes.score': [
                'must be less than or equal to 2.75e-07',
              ],
            },
          },
        },
      };

      expect(
        formatCrmErrorMessage(minError, t, { fieldLabels: { score: 'Score' } })
      ).toBe(expectedMin);
      expect(
        formatCrmErrorMessage(maxError, t, { fieldLabels: { score: 'Score' } })
      ).toBe(expectedMax);
    }
  );

  it('ignores Object.prototype properties for required fields with key constructor or toString', () => {
    const t = createLocaleT('ru');
    const taskRequiredError = {
      response: {
        status: 422,
        data: {
          code: 'TASK_STATUS_REQUIRES_FIELDS',
          details: {
            missing_fields: [
              { key: 'constructor', label: 'Constructor profile' },
              { key: 'toString', label: 'String template' },
            ],
          },
        },
      },
    };

    const withoutCatalog = formatCrmErrorMessage(taskRequiredError, t);
    expect(withoutCatalog).toContain('Constructor profile');
    expect(withoutCatalog).toContain('String template');
    expect(withoutCatalog).not.toContain('function Object');
    expect(withoutCatalog).not.toContain('function toString');

    const withCatalog = formatCrmErrorMessage(taskRequiredError, t, {
      fieldLabels: {
        constructor: 'Профиль конструктора',
        toString: 'Строковый шаблон',
      },
    });
    expect(withCatalog).toContain('Профиль конструктора');
    expect(withCatalog).toContain('Строковый шаблон');

    expect(resolveCrmMissingFieldLabel('constructor', t)).toBe('constructor');
    expect(resolveCrmMissingFieldLabel('toString', t)).toBe('toString');
    expect(
      resolveCrmMissingFieldLabel('constructor', t, {
        constructor: 'Профиль конструктора',
      })
    ).toBe('Профиль конструктора');
    expect(
      resolveCrmMissingFieldLabel(
        { key: 'constructor', label: 'Constructor profile' },
        t,
        { constructor: 123 }
      )
    ).toBe('Constructor profile');
  });

  it('handles structured field_errors and details for constructor and toString without throwing', () => {
    const t = createLocaleT('en');
    const directFieldErrors = {
      response: {
        status: 422,
        data: {
          field_errors: {
            constructor: ['is required'],
            toString: ['has invalid format'],
          },
        },
      },
    };

    expect(extractCrmValidationErrors(directFieldErrors, t)).toEqual([
      'constructor: is required.',
      'to String: has an invalid format.',
    ]);
    expect(
      extractCrmValidationErrors(directFieldErrors, t, {
        fieldLabels: {
          constructor: 'Constructor profile',
          toString: 'Format rule',
        },
      })
    ).toEqual([
      'Constructor profile: is required.',
      'Format rule: has an invalid format.',
    ]);

    const customAttrErrors = {
      response: {
        status: 422,
        data: {
          code: 'VALIDATION_ERROR',
          details: {
            'custom_attributes.constructor': ['is required'],
            'custom_attributes.toString': ['has invalid format'],
          },
        },
      },
    };

    expect(extractCrmValidationErrors(customAttrErrors, t)).toEqual([
      'constructor: is required.',
      'to String: has an invalid format.',
    ]);
    expect(
      extractCrmValidationErrors(customAttrErrors, t, {
        fieldLabels: {
          constructor: 'Constructor profile',
          toString: 'Format rule',
        },
      })
    ).toEqual([
      'Constructor profile: is required.',
      'Format rule: has an invalid format.',
    ]);
  });

  it.each([
    ['en', 'Код договора: has an invalid format.'],
    ['kk', 'Код договора: пішімі жарамсыз.'],
    ['ru', 'Код договора: неверный формат.'],
  ])(
    'localizes regex validation error "has invalid format" in %s',
    (lang, expected) => {
      const t = createLocaleT(lang);
      const detailsError = {
        response: {
          status: 422,
          data: {
            code: 'VALIDATION_ERROR',
            details: {
              'custom_attributes.contract_code': ['has invalid format'],
            },
          },
        },
      };
      const messageError = {
        response: {
          status: 422,
          data: {
            message: 'custom_attributes.contract_code has invalid format',
          },
        },
      };

      const formattedDetails = formatCrmErrorMessage(detailsError, t, {
        fieldLabels: { contract_code: 'Код договора' },
      });
      const formattedMessage = formatCrmErrorMessage(messageError, t, {
        fieldLabels: { contract_code: 'Код договора' },
      });

      expect(formattedDetails).toBe(expected);
      expect(formattedMessage).toBe(expected);
      if (lang !== 'en') {
        expect(formattedDetails).not.toContain('has invalid format');
        expect(formattedMessage).not.toContain('has invalid format');
      }
    }
  );
});

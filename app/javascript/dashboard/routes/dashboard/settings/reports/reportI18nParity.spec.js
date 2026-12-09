import { describe, expect, it } from 'vitest';
import { createI18n } from 'vue-i18n';

import ruReport from 'dashboard/i18n/locale/ru/report.json';
import kkReport from 'dashboard/i18n/locale/kk/report.json';
import enReport from 'dashboard/i18n/locale/en/report.json';
import ruGeneral from 'dashboard/i18n/locale/ru/general.json';
import kkGeneral from 'dashboard/i18n/locale/kk/general.json';
import enGeneral from 'dashboard/i18n/locale/en/general.json';
import ruDatePicker from 'dashboard/i18n/locale/ru/datePicker.json';
import kkDatePicker from 'dashboard/i18n/locale/kk/datePicker.json';
import enDatePicker from 'dashboard/i18n/locale/en/datePicker.json';

import { formatDeltaNote } from './helpers/reportV2Helper';

const flattenLeaves = (obj, prefix = '', out = new Map()) => {
  if (Array.isArray(obj)) {
    obj.forEach((item, index) => {
      flattenLeaves(item, `${prefix}[${index}]`, out);
    });
    return out;
  }
  if (obj && typeof obj === 'object') {
    Object.entries(obj).forEach(([key, val]) => {
      const nextKey = prefix ? `${prefix}.${key}` : key;
      flattenLeaves(val, nextKey, out);
    });
    return out;
  }
  out.set(prefix, obj);
  return out;
};

const extractPlaceholders = value => {
  if (typeof value !== 'string') return [];
  const matches = value.match(/\{[a-zA-Z0-9_]+\}/g) || [];
  return [...new Set(matches)].sort();
};

const assertParity = (name, ruJson, kkJson, enJson) => {
  const ruMap = flattenLeaves(ruJson);
  const kkMap = flattenLeaves(kkJson);
  const enMap = flattenLeaves(enJson);

  const allKeys = new Set([...ruMap.keys(), ...kkMap.keys(), ...enMap.keys()]);
  const missingKk = [...allKeys].filter(k => !kkMap.has(k));
  const missingEn = [...allKeys].filter(k => !enMap.has(k));
  const missingRu = [...allKeys].filter(k => !ruMap.has(k));

  expect(missingRu, `${name}: missing ru keys`).toEqual([]);
  expect(missingKk, `${name}: missing kk keys`).toEqual([]);
  expect(missingEn, `${name}: missing en keys`).toEqual([]);

  const placeholderMismatches = [];
  allKeys.forEach(key => {
    const ruPh = extractPlaceholders(ruMap.get(key));
    const kkPh = extractPlaceholders(kkMap.get(key));
    const enPh = extractPlaceholders(enMap.get(key));
    if (
      JSON.stringify(ruPh) !== JSON.stringify(kkPh) ||
      JSON.stringify(ruPh) !== JSON.stringify(enPh)
    ) {
      placeholderMismatches.push({ key, ruPh, kkPh, enPh });
    }
  });
  expect(placeholderMismatches, `${name}: placeholder mismatches`).toEqual([]);
};

describe('Reports i18n parity across ru, kk, and en', () => {
  it('maintains 100% leaf-key, array structure, and {placeholder} parity in report.json, general.json, and datePicker.json', () => {
    assertParity('report.json', ruReport, kkReport, enReport);
    assertParity('general.json', ruGeneral, kkGeneral, enGeneral);
    assertParity('datePicker.json', ruDatePicker, kkDatePicker, enDatePicker);

    expect(kkReport.CRM_DEAL_REPORTS.CHARTS.WON_LOST.DESCRIPTION).toBeTruthy();
  });

  it('localizes percentage-point delta notes per locale (п.п. / п.т. / pp)', () => {
    const i18n = createI18n({
      legacy: false,
      locale: 'ru',
      messages: { ru: ruReport, kk: kkReport, en: enReport },
    });

    i18n.global.locale.value = 'ru';
    const ruNote = formatDeltaNote(55, 50, i18n.global.t, {
      isPercentPoint: true,
    });
    expect(ruNote).toContain('п.п.');

    i18n.global.locale.value = 'kk';
    const kkNote = formatDeltaNote(55, 50, i18n.global.t, {
      isPercentPoint: true,
    });
    expect(kkNote).toContain('п.т.');
    expect(kkNote).not.toContain('п.п.');

    i18n.global.locale.value = 'en';
    const enNote = formatDeltaNote(55, 50, i18n.global.t, {
      isPercentPoint: true,
    });
    expect(enNote).toContain('pp');
    expect(enNote).not.toContain('п.п.');
  });
});

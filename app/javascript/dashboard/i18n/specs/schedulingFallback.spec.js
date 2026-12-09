import { describe, expect, it } from 'vitest';

import en from '../locale/en';
import kk from '../locale/kk';
import ru from '../locale/ru';
import ruScheduling from '../locale/ru/scheduling.json';
import kkScheduling from '../locale/kk/scheduling.json';

describe('Kazakh scheduling locale fallback', () => {
  it('keeps the existing Kazakh scheduling fields and patient search catalog', () => {
    expect(kk.SCHEDULING).toMatchObject({
      PATIENT_SEARCH: kkScheduling.SCHEDULING.PATIENT_SEARCH,
      CONTACT: {
        ...ruScheduling.SCHEDULING.CONTACT,
        ...kkScheduling.SCHEDULING.CONTACT,
      },
      ERRORS: {
        ...ruScheduling.SCHEDULING.ERRORS,
        ...kkScheduling.SCHEDULING.ERRORS,
      },
      APPOINTMENT_FORM: {
        ...ruScheduling.SCHEDULING.APPOINTMENT_FORM,
        ERRORS: {
          ...ruScheduling.SCHEDULING.APPOINTMENT_FORM.ERRORS,
          ...kkScheduling.SCHEDULING.APPOINTMENT_FORM.ERRORS,
        },
      },
    });
    expect(kk.SCHEDULING.MEDELEMENT.CONFIRM_ACTION).toBe(
      'Подтвердить и отправить'
    );
    expect(kk.SCHEDULING.ERRORS.OUTSIDE_WORKING_HOURS).toBe('Нерабочее время');
  });
  it('loads Kazakh compact calendar labels from the full locale module and keeps untranslated fallbacks', () => {
    expect(kk.SCHEDULING.VIEWS).toEqual({
      CALENDAR: 'Күнтізбе',
      DAY: 'Күн',
      WEEK: 'Апта',
      MONTH: 'Ай',
      LIST: 'Тізім',
      KANBAN: 'Тақта',
    });
    expect(kk.SCHEDULING.TOOLBAR.RESOURCES_SELECTED).toBe(
      'Таңдалғаны: {count}'
    );
    expect(kk.SCHEDULING.TOOLBAR.FILTERS).toBe('Сүзгілер');
    expect(kk.SCHEDULING.TOOLBAR.PREVIOUS).toBe('Алдыңғы кезең');
    expect(kk.SCHEDULING.CALENDAR.SELECT_RESOURCES).toBe('Мамандарды таңдаңыз');
    expect(kk.SCHEDULING.CALENDAR.ALL_RESOURCES_UNAVAILABLE).toBe(
      'Барлық мамандар қолжетімсіз'
    );
    expect(kk.SCHEDULING.CALENDAR.NEW_APPOINTMENT).toBe(
      ruScheduling.SCHEDULING.CALENDAR.NEW_APPOINTMENT
    );
    expect(kk.SCHEDULING.TOOLBAR.RESOURCE_SEARCH).toBe('Іздеу');
    expect(kk.SCHEDULING.GENERAL.TODAY).toBe(
      ruScheduling.SCHEDULING.GENERAL.TODAY
    );
  });

  it('resolves all 27 new sidebar/settings keys, all 9 tab labels, and all 6 schedule keys across compiled ru, en, and kk locales', () => {
    const resolveKey = (catalog, path) =>
      path.split('.').reduce((acc, part) => acc?.[part], catalog);

    const sidebarKeys = Object.keys(ruScheduling.SCHEDULING.SIDEBAR).map(
      key => `SCHEDULING.SIDEBAR.${key}`
    );
    const settingsHubKeys = Object.keys(
      ruScheduling.SCHEDULING.SETTINGS_HUB
    ).map(key => `SCHEDULING.SETTINGS_HUB.${key}`);
    const newKeys = [...sidebarKeys, ...settingsHubKeys];
    expect(newKeys).toHaveLength(27);

    // All 27 new keys in kk match kk/scheduling.json verbatim and do not fall back to Russian
    const kkDistinctCount = newKeys.filter(
      path => resolveKey(kk, path) !== resolveKey(ru, path)
    ).length;
    expect(kkDistinctCount).toBeGreaterThanOrEqual(26);
    newKeys.forEach(path => {
      expect(resolveKey(kk, path)).toBe(resolveKey(kkScheduling, path));
    });

    const nineTabKeys = [
      'SCHEDULING.SETTINGS_HUB.TAB_SETTINGS',
      'SCHEDULING.SETTINGS_HUB.TAB_NOTIFICATIONS',
      'SCHEDULING.SIDEBAR.TAB_PROFILE',
      'SCHEDULING.SIDEBAR.TAB_SCHEDULE',
      'SCHEDULING.SIDEBAR.TAB_SERVICES',
      'SCHEDULING.RESOURCES.WORK_RULES',
      'SCHEDULING.RESOURCES.BREAK_RULES',
      'SCHEDULING.EXCEPTIONS.OVERRIDES_TAB',
      'SCHEDULING.EXCEPTIONS.TIME_OFF_TAB',
    ];
    const sixScheduleKeys = [
      'SCHEDULING.EXCEPTIONS.OVERRIDES_TAB',
      'SCHEDULING.EXCEPTIONS.TIME_OFF_TAB',
      'SCHEDULING.TIME_OFF.KINDS.VACATION',
      'SCHEDULING.TIME_OFF.KINDS.SICK_LEAVE',
      'SCHEDULING.TIME_OFF.KINDS.DAY_OFF',
      'SCHEDULING.TIME_OFF.KINDS.OTHER',
    ];

    const allCheckedKeys = [
      ...new Set([...newKeys, ...nineTabKeys, ...sixScheduleKeys]),
    ];

    [
      ['ru', ru],
      ['en', en],
      ['kk', kk],
    ].forEach(([, catalog]) => {
      allCheckedKeys.forEach(path => {
        const value = resolveKey(catalog, path);
        expect(typeof value).toBe('string');
        expect(value.trim().length).toBeGreaterThan(0);
        expect(value).not.toBe(path);
      });
    });
  });
});

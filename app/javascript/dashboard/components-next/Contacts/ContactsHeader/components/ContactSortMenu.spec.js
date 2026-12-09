import { flushPromises, mount } from '@vue/test-utils';
import { createI18n } from 'vue-i18n';
import { describe, expect, it, vi } from 'vitest';

import ContactSortMenu from './ContactSortMenu.vue';
import CompanySortMenu from 'dashboard/components-next/Companies/CompaniesHeader/components/CompanySortMenu.vue';
import Checkbox from 'dashboard/components-next/checkbox/Checkbox.vue';
import Input from 'dashboard/components-next/input/Input.vue';
import PaginationFooter from 'dashboard/components-next/pagination/PaginationFooter.vue';
import ruContact from 'dashboard/i18n/locale/ru/contact.json';
import ruCompanies from 'dashboard/i18n/locale/ru/companies.json';
import ruComponents from 'dashboard/i18n/locale/ru/components.json';
import ruGeneral from 'dashboard/i18n/locale/ru/general.json';
import ruHelpCenter from 'dashboard/i18n/locale/ru/helpCenter.json';
import enComponents from 'dashboard/i18n/locale/en/components.json';
import enGeneral from 'dashboard/i18n/locale/en/general.json';

vi.mock('vue3-click-away', () => ({
  directive: {},
}));

const createRuI18n = () =>
  createI18n({
    legacy: false,
    locale: 'ru',
    messages: {
      ru: {
        ...ruContact,
        ...ruCompanies,
        ...ruComponents,
        ...ruGeneral,
        ...ruHelpCenter,
      },
    },
  });

const createEnI18n = () =>
  createI18n({
    legacy: false,
    locale: 'en',
    messages: {
      en: {
        ...enComponents,
        ...enGeneral,
      },
    },
  });

const parseTranslateX = element => {
  const match = String(element?.style?.transform || '').match(
    /translateX\((-?\d+(?:\.\d+)?)px\)/
  );
  return match ? Number(match[1]) : 0;
};

describe('Wave 1 RU label polish: Sort menus, Pagination pluralization, Dark contrast', () => {
  it('widens ContactSortMenu popover on desktop, keeps mobile within viewport, and opens nested SelectMenu bottom-end without !max-w-none', async () => {
    const wrapper = mount(ContactSortMenu, {
      props: {
        activeSort: 'last_activity_at',
        activeOrdering: '-',
      },
      global: {
        plugins: [createRuI18n()],
        directives: { 'on-clickaway': {} },
      },
    });

    await wrapper.find('button').trigger('click');

    const popover = wrapper.get('[data-ds-overlay-menu="true"]');
    expect(popover.classes()).toContain('sm:min-w-[340px]');
    expect(popover.classes()).toContain('sm:w-max');
    expect(popover.classes()).toContain('w-[calc(100vw-2rem)]');
    expect(popover.classes()).toContain('max-w-[calc(100vw-2rem)]');
    expect(popover.classes()).toContain('ltr:left-0');
    expect(popover.classes()).toContain('md:ltr:right-0');
    expect(popover.classes()).not.toContain('ltr:-right-32');

    const labels = popover.findAll('div > span');
    expect(labels.map(node => node.text())).toEqual([
      ruContact.CONTACTS_LAYOUT.HEADER.ACTIONS.SORT_BY.LABEL,
      ruContact.CONTACTS_LAYOUT.HEADER.ACTIONS.ORDER.LABEL,
    ]);
    labels.forEach(label => {
      expect(label.classes()).toContain('whitespace-nowrap');
      expect(label.classes()).toContain('shrink-0');
    });

    const selectTriggers = popover.findAll('button');
    expect(selectTriggers[0].text()).toContain('Последние действия');
    expect(selectTriggers[0].classes()).toContain('max-w-full');
    expect(selectTriggers[0].classes()).not.toContain('max-w-40');
    expect(selectTriggers[0].classes()).not.toContain('!max-w-none');
    expect(selectTriggers[1].classes()).toContain('max-w-full');
    expect(selectTriggers[1].classes()).not.toContain('!max-w-none');

    // Open nested SelectMenu -> must open bottom-end (never off right edge)
    await selectTriggers[0].trigger('click');
    const nestedMenus = popover.findAll('[data-ds-overlay-menu="true"]');
    expect(nestedMenus).toHaveLength(1);
    expect(nestedMenus[0].classes()).toContain('top-full');
    expect(nestedMenus[0].classes()).toContain('ltr:right-0');
    expect(nestedMenus[0].classes()).not.toContain('ltr:left-full');
    expect(nestedMenus[0].classes()).not.toContain('top-0');
  });

  it('widens CompanySortMenu popover on desktop, clamps mobile inside 390px viewport, and opens nested SelectMenu bottom-end without !max-w-none', async () => {
    const originalInnerWidth = window.innerWidth;
    Object.defineProperty(window, 'innerWidth', {
      configurable: true,
      value: 390,
    });

    const wrapper = mount(CompanySortMenu, {
      props: {
        activeSort: 'last_activity_at',
        activeOrdering: '-',
      },
      global: {
        plugins: [createRuI18n()],
        directives: { 'on-clickaway': {} },
      },
    });

    await wrapper.find('button').trigger('click');

    const popover = wrapper.get('[data-ds-overlay-menu="true"]');
    expect(popover.classes()).toContain('sm:min-w-[340px]');
    expect(popover.classes()).toContain('sm:w-max');
    expect(popover.classes()).toContain('w-[calc(100vw-2rem)]');
    expect(popover.classes()).toContain('max-w-[calc(100vw-2rem)]');
    expect(popover.classes()).toContain('ltr:left-0');
    expect(popover.classes()).toContain('md:ltr:right-0');
    expect(popover.classes()).not.toContain('ltr:-right-32');

    // Simulate mobile right-edge overflow (e.g. shifted sort button at x=64, width=358 -> right=422 > 374)
    popover.element.getBoundingClientRect = () => ({
      left: 64,
      right: 422,
      width: 358,
      top: 100,
      bottom: 220,
      height: 120,
    });
    window.dispatchEvent(new Event('resize'));
    await wrapper.vm.$nextTick();
    await wrapper.vm.$nextTick();

    // Shifted left by -48px so popover sits cleanly at [16px..374px] inside 390px viewport
    expect(popover.attributes('style')).toContain('translateX(-48px)');

    const labels = popover.findAll('div > span');
    expect(labels.map(node => node.text())).toEqual([
      ruCompanies.COMPANIES.SORT_BY.LABEL,
      ruCompanies.COMPANIES.ORDER.LABEL,
    ]);
    labels.forEach(label => {
      expect(label.classes()).toContain('whitespace-nowrap');
      expect(label.classes()).toContain('shrink-0');
    });

    const selectTriggers = popover.findAll('button');
    expect(selectTriggers[0].text()).toContain('Последняя активность');
    expect(selectTriggers[0].classes()).toContain('max-w-full');
    expect(selectTriggers[0].classes()).not.toContain('!max-w-none');

    await selectTriggers[0].trigger('click');
    const nestedMenus = popover.findAll('[data-ds-overlay-menu="true"]');
    expect(nestedMenus).toHaveLength(1);
    expect(nestedMenus[0].classes()).toContain('top-full');
    expect(nestedMenus[0].classes()).toContain('ltr:right-0');
    expect(nestedMenus[0].classes()).not.toContain('ltr:left-full');

    Object.defineProperty(window, 'innerWidth', {
      configurable: true,
      value: originalInnerWidth,
    });
  });

  it.each([
    ['ContactSortMenu', ContactSortMenu],
    ['CompanySortMenu', CompanySortMenu],
  ])(
    'keeps both outer %s popover and open nested SelectMenu strictly inside [0, 390] during live 1024px -> 390px resize (M3)',
    async (_name, SortMenuComponent) => {
      const originalInnerWidth = window.innerWidth;
      Object.defineProperty(window, 'innerWidth', {
        configurable: true,
        value: 1024,
      });

      const wrapper = mount(SortMenuComponent, {
        props: {
          activeSort: 'last_activity_at',
          activeOrdering: '-',
        },
        global: {
          plugins: [createRuI18n()],
          directives: { 'on-clickaway': {} },
        },
      });

      try {
        await wrapper.find('button').trigger('click');
        await flushPromises();

        const popover = wrapper.get('[data-ds-overlay-menu="true"]');
        const selectTriggers = popover.findAll('button');
        await selectTriggers[0].trigger('click');
        await flushPromises();

        const nestedMenu = popover.get('[data-ds-overlay-menu="true"]');

        // Geometry at 390px: parent unshifted [260, 618] (width 358), nested unshifted [402, 602] (width 200).
        // Both rects account for parent translateX and nested translateX, matching browser layout.
        const getParentRect = () => {
          const parentShift = parseTranslateX(popover.element);
          const left = 260 + parentShift;
          return {
            left,
            right: left + 358,
            width: 358,
            top: 80,
            bottom: 200,
            height: 120,
          };
        };
        const getNestedRect = () => {
          const parentShift = parseTranslateX(popover.element);
          const childShift = parseTranslateX(nestedMenu.element);
          const right = 602 + parentShift + childShift;
          return {
            left: right - 200,
            right,
            width: 200,
            top: 140,
            bottom: 300,
            height: 160,
          };
        };

        popover.element.getBoundingClientRect = getParentRect;
        nestedMenu.element.getBoundingClientRect = getNestedRect;

        // Live viewport resize from 1024px to 390px while BOTH menus are open
        Object.defineProperty(window, 'innerWidth', {
          configurable: true,
          value: 390,
        });
        window.dispatchEvent(new Event('resize'));
        await flushPromises();

        const outerBounds = getParentRect();
        const nestedBounds = getNestedRect();

        expect(outerBounds.left).toBeGreaterThanOrEqual(0);
        expect(outerBounds.right).toBeLessThanOrEqual(390);
        expect(outerBounds.left).toBe(16);
        expect(outerBounds.right).toBe(374);

        expect(nestedBounds.left).toBeGreaterThanOrEqual(0);
        expect(nestedBounds.right).toBeLessThanOrEqual(390);
        expect(nestedBounds.left).toBe(158);
        expect(nestedBounds.right).toBe(358);
      } finally {
        wrapper.unmount();
        Object.defineProperty(window, 'innerWidth', {
          configurable: true,
          value: originalInnerWidth,
        });
      }
    }
  );

  it('renders exact Russian pagination pluralization for 1, 2, 5, 11, 21, 31, 101, 111 without breaking existing 3-form/2-form Russian keys (L1)', () => {
    const ruI18n = createRuI18n();
    const cases = [
      [1, /из 1 страницы$/],
      [2, /из 2 страниц$/],
      [5, /из 5 страниц$/],
      [11, /из 11 страниц$/],
      [21, /из 21 страницы$/],
      [31, /из 31 страницы$/],
      [101, /из 101 страницы$/],
      [111, /из 111 страниц$/],
    ];

    cases.forEach(([totalPages, expectedPattern]) => {
      const footer = mount(PaginationFooter, {
        props: {
          currentPage: 1,
          totalItems: totalPages * 10,
          itemsPerPage: 10,
          compact: true,
        },
        global: {
          plugins: [ruI18n],
        },
      });
      expect(footer.text()).toMatch(expectedPattern);
    });

    // English pagination keeps default singular/plural behavior
    const enI18n = createEnI18n();
    [
      [1, /of 1 page$/],
      [2, /of 2 pages$/],
      [21, /of 21 pages$/],
    ].forEach(([totalPages, expectedPattern]) => {
      const footer = mount(PaginationFooter, {
        props: {
          currentPage: 1,
          totalItems: totalPages * 10,
          itemsPerPage: 10,
          compact: true,
        },
        global: {
          plugins: [enI18n],
        },
      });
      expect(footer.text()).toMatch(expectedPattern);
    });

    // Existing 3-form Russian key (LocalesPage.vue) and 2-form key (ContactCustomAttributes.vue) stay unchanged from base
    /* eslint-disable @intlify/vue-i18n/no-missing-keys */
    expect(ruI18n.global.t('HELP_CENTER.LOCALES_PAGE.LOCALES_COUNT', 0)).toBe(
      'Нет доступных локалей'
    );
    expect(ruI18n.global.t('HELP_CENTER.LOCALES_PAGE.LOCALES_COUNT', 1)).toBe(
      '1 локаль'
    );
    expect(ruI18n.global.t('HELP_CENTER.LOCALES_PAGE.LOCALES_COUNT', 2)).toBe(
      '2 локалей'
    );
    expect(
      ruI18n.global.t(
        'CONTACTS_LAYOUT.SIDEBAR.ATTRIBUTES.UNUSED_ATTRIBUTES',
        { count: 21 },
        21
      )
    ).toBe('21 неиспользуемых полей');
    /* eslint-enable @intlify/vue-i18n/no-missing-keys */
  });

  it('preserves Checkbox brand-solid border across all light/dark x empty/checked/indeterminate x idle/hover states (L3)', () => {
    const checkbox = mount(Checkbox);
    const input = checkbox.get('input[type="checkbox"]');
    const classes = input.classes();

    // Unscoped hover/dark rules must NOT exist so they cannot override checked/indeterminate --brand-solid
    expect(classes).not.toContain('hover:enabled:border-n-slate-7');
    expect(classes).not.toContain('dark:border-n-slate-8');
    expect(classes).not.toContain('dark:hover:enabled:border-n-slate-9');

    // Exact scoped border rules present on the checkbox input
    const borderRules = [
      {
        cls: 'border-n-strong',
        token: '--border-strong',
        specificity: 1,
        matches: () => true,
      },
      {
        cls: 'dark:[&:not(:checked):not(:indeterminate)]:border-n-slate-8',
        token: '--slate-8',
        specificity: 4,
        matches: ({ dark, state }) => dark && state === 'empty',
      },
      {
        cls: 'hover:enabled:[&:not(:checked):not(:indeterminate)]:border-n-slate-7',
        token: '--slate-7',
        specificity: 5,
        matches: ({ hover, state }) => hover && state === 'empty',
      },
      {
        cls: 'dark:hover:enabled:[&:not(:checked):not(:indeterminate)]:border-n-slate-9',
        token: '--slate-9',
        specificity: 6,
        matches: ({ dark, hover, state }) => dark && hover && state === 'empty',
      },
      {
        cls: 'checked:border-n-brand-solid',
        token: '--brand-solid',
        specificity: 2,
        matches: ({ state }) => state === 'checked',
      },
      {
        cls: 'indeterminate:border-n-brand-solid',
        token: '--brand-solid',
        specificity: 2,
        matches: ({ state }) => state === 'indeterminate',
      },
    ];

    borderRules.forEach(rule => {
      expect(classes).toContain(rule.cls);
    });

    const resolveWinningBorderToken = ctx =>
      borderRules
        .filter(rule => rule.matches(ctx))
        .sort((a, b) => b.specificity - a.specificity)[0].token;

    const expectedMatrix = [
      // Light theme
      [{ dark: false, state: 'empty', hover: false }, '--border-strong'],
      [{ dark: false, state: 'empty', hover: true }, '--slate-7'],
      [{ dark: false, state: 'checked', hover: false }, '--brand-solid'],
      [{ dark: false, state: 'checked', hover: true }, '--brand-solid'],
      [{ dark: false, state: 'indeterminate', hover: false }, '--brand-solid'],
      [{ dark: false, state: 'indeterminate', hover: true }, '--brand-solid'],
      // Dark theme
      [{ dark: true, state: 'empty', hover: false }, '--slate-8'],
      [{ dark: true, state: 'empty', hover: true }, '--slate-9'],
      [{ dark: true, state: 'checked', hover: false }, '--brand-solid'],
      [{ dark: true, state: 'checked', hover: true }, '--brand-solid'],
      [{ dark: true, state: 'indeterminate', hover: false }, '--brand-solid'],
      [{ dark: true, state: 'indeterminate', hover: true }, '--brand-solid'],
    ];

    expectedMatrix.forEach(([ctx, expectedToken]) => {
      expect(resolveWinningBorderToken(ctx)).toBe(expectedToken);
    });

    const inputComponent = mount(Input, {
      props: {
        placeholder: 'Поиск...',
      },
    });
    expect(inputComponent.get('input').classes()).toContain(
      'dark:placeholder:text-n-slate-11/80'
    );
  });
});

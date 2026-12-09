import { describe, expect, it, vi, beforeEach } from 'vitest';
import { reactive, ref } from 'vue';
import { mount, flushPromises } from '@vue/test-utils';
import { createPinia, setActivePinia } from 'pinia';
import { createI18n } from 'vue-i18n';

import CompaniesIndex from 'dashboard/routes/dashboard/companies/pages/CompaniesIndex.vue';
import ConfirmCompanyDeleteDialog from './CompanyDetail/ConfirmCompanyDeleteDialog.vue';
import DsPreviewDrawer from 'dashboard/components-next/ds/DsPreviewDrawer.vue';
import CompanyAPI from 'dashboard/api/companies';
import enCompanies from 'dashboard/i18n/locale/en/companies.json';
import ruCompanies from 'dashboard/i18n/locale/ru/companies.json';
import kkCompanies from 'dashboard/i18n/locale/kk/companies.json';
import enContact from 'dashboard/i18n/locale/en/contact.json';
import ruContact from 'dashboard/i18n/locale/ru/contact.json';
import kkContact from 'dashboard/i18n/locale/kk/contact.json';
import enDesignSystem from 'dashboard/i18n/locale/en/designSystem.json';

const mockRoute = reactive({
  name: 'companies_dashboard_index',
  params: { accountId: '1' },
  query: {},
});

const mockRouterPush = vi.fn(({ query }) => {
  if (query) {
    mockRoute.query = { ...query };
  }
  return Promise.resolve();
});

const mockRouterReplace = vi.fn(({ query }) => {
  if (query) {
    mockRoute.query = { ...query };
  }
  return Promise.resolve();
});

const mockUpdateUISettings = vi.fn().mockResolvedValue(undefined);
const mockUseAlert = vi.fn();

vi.mock('vue-router', () => ({
  useRoute: () => mockRoute,
  useRouter: () => ({
    push: mockRouterPush,
    replace: mockRouterReplace,
  }),
}));

vi.mock('dashboard/composables/useUISettings', () => ({
  useUISettings: () => ({
    uiSettings: ref({ companies_sort_by: 'name' }),
    updateUISettings: mockUpdateUISettings,
  }),
}));

vi.mock('dashboard/composables', () => ({
  useAlert: (...args) => mockUseAlert(...args),
}));

vi.mock('dashboard/api/companies', () => ({
  default: {
    get: vi.fn(),
    search: vi.fn(),
    show: vi.fn(),
    create: vi.fn(),
    update: vi.fn(),
    delete: vi.fn(),
    listContacts: vi.fn(),
    listNotes: vi.fn(),
    listConversations: vi.fn(),
  },
}));

const flattenKeys = (obj, prefix = '') =>
  Object.entries(obj).reduce((acc, [key, value]) => {
    const nextKey = prefix ? `${prefix}.${key}` : key;
    if (value && typeof value === 'object' && !Array.isArray(value)) {
      Object.assign(acc, flattenKeys(value, nextKey));
    } else {
      acc[nextKey] = value;
    }
    return acc;
  }, {});

const extractPlaceholders = value =>
  Array.from(
    new Set(
      Array.from(String(value).matchAll(/\{([a-zA-Z0-9_]+)\}/g)).map(
        match => match[1]
      )
    )
  ).sort();

const createLocaleI18n = locale =>
  createI18n({
    legacy: false,
    locale,
    messages: {
      en: { ...enCompanies, ...enDesignSystem },
      ru: { ...ruCompanies, ...enDesignSystem },
      kk: { ...kkCompanies, ...enDesignSystem },
    },
  });

describe('Companies & Contacts i18n parity and delete interpolation (L-07)', () => {
  it('maintains 100% key and placeholder parity across en/ru/kk without organizationName mismatch', () => {
    [
      [enCompanies, ruCompanies, kkCompanies],
      [enContact, ruContact, kkContact],
    ].forEach(([en, ru, kk]) => {
      const enFlat = flattenKeys(en);
      const ruFlat = flattenKeys(ru);
      const kkFlat = flattenKeys(kk);

      expect(Object.keys(ruFlat).sort()).toEqual(Object.keys(enFlat).sort());
      expect(Object.keys(kkFlat).sort()).toEqual(Object.keys(enFlat).sort());

      Object.entries(enFlat).forEach(([key, enValue]) => {
        expect(String(enValue)).not.toContain('{organizationName}');
        expect(String(ruFlat[key])).not.toContain('{organizationName}');
        expect(String(kkFlat[key])).not.toContain('{organizationName}');

        expect(extractPlaceholders(ruFlat[key])).toEqual(
          extractPlaceholders(enValue)
        );
        expect(extractPlaceholders(kkFlat[key])).toEqual(
          extractPlaceholders(enValue)
        );
      });
    });
  });

  it.each(['en', 'ru', 'kk'])(
    'interpolates company name in ConfirmCompanyDeleteDialog for locale %s',
    locale => {
      const wrapper = mount(ConfirmCompanyDeleteDialog, {
        props: {
          company: { id: 11, name: 'OneLink Corp' },
        },
        global: {
          plugins: [createLocaleI18n(locale)],
          stubs: {
            Dialog: {
              props: ['title', 'description'],
              template:
                '<div data-test-id="confirm-desc">{{ description }}</div>',
            },
          },
        },
      });

      const text = wrapper.get('[data-test-id="confirm-desc"]').text();
      expect(text).toContain('OneLink Corp');
      expect(text).not.toContain('{organizationName}');
      expect(text).not.toContain('{companyName}');
    }
  );
});

describe('CompaniesIndex drawer reset and last-item delete pagination recovery (M-02, M-03)', () => {
  let pinia;

  beforeEach(() => {
    pinia = createPinia();
    setActivePinia(pinia);
    vi.clearAllMocks();
    mockRoute.query = {};
  });

  const mountIndex = () =>
    mount(CompaniesIndex, {
      global: {
        plugins: [createLocaleI18n('en'), pinia],
        stubs: {
          CompaniesListLayout: {
            props: ['currentPage', 'totalItems', 'showPaginationFooter'],
            emits: ['update:currentPage', 'update:sort', 'search', 'create'],
            template: `
              <div
                data-test-id="layout"
                :data-page="currentPage"
                :data-total="totalItems"
                :data-show-pagination="showPaginationFooter"
              >
                <button
                  type="button"
                  data-test-id="go-page-2"
                  @click="$emit('update:currentPage', 2)"
                >
                  Page 2
                </button>
                <button
                  type="button"
                  data-test-id="change-sort"
                  @click="$emit('update:sort', { sort: 'name', order: '-' })"
                >
                  Sort
                </button>
                <slot />
                <slot name="drawer" />
              </div>
            `,
          },
          CompaniesTable: {
            props: ['companies', 'activeCompanyId'],
            emits: ['selectCompany'],
            template: `
              <div>
                <button
                  v-for="company in companies"
                  :key="company.id"
                  type="button"
                  :data-test-id="'row-' + company.id"
                  @click="$emit('selectCompany', company)"
                >
                  {{ company.name }}
                </button>
              </div>
            `,
          },
          CompanyPreviewDrawer: {
            props: ['company'],
            emits: ['close', 'deleteCompany'],
            template: `
              <div
                v-if="company"
                data-test-id="drawer-open"
                :data-company-id="company.id"
              >
                <button
                  type="button"
                  data-test-id="drawer-delete"
                  @click="$emit('deleteCompany', company)"
                >
                  Delete
                </button>
              </div>
            `,
          },
          CreateCompanyDialog: { template: '<div />' },
          ConfirmCompanyDeleteDialog: {
            props: ['company'],
            emits: ['confirm'],
            data() {
              return {
                dialogRef: {
                  open: vi.fn(),
                  close: vi.fn(),
                },
              };
            },
            template: `
              <button
                type="button"
                data-test-id="confirm-delete-btn"
                @click="$emit('confirm')"
              >
                Confirm
              </button>
            `,
          },
          Spinner: { template: '<span />' },
        },
      },
    });

  it('closes preview drawer when page or sort changes (M-02)', async () => {
    CompanyAPI.get.mockResolvedValue({
      data: {
        meta: { total_count: 30, page: 1 },
        payload: [{ id: 11, name: 'OneLink Corp' }],
      },
    });

    const wrapper = mountIndex();
    await flushPromises();

    await wrapper.get('[data-test-id="row-11"]').trigger('click');
    expect(wrapper.find('[data-test-id="drawer-open"]').exists()).toBe(true);

    CompanyAPI.get.mockResolvedValueOnce({
      data: {
        meta: { total_count: 30, page: 2 },
        payload: [{ id: 26, name: 'Page Two Corp' }],
      },
    });
    await wrapper.get('[data-test-id="go-page-2"]').trigger('click');
    await flushPromises();
    expect(wrapper.find('[data-test-id="drawer-open"]').exists()).toBe(false);

    await wrapper.get('[data-test-id="row-26"]').trigger('click');
    expect(wrapper.find('[data-test-id="drawer-open"]').exists()).toBe(true);

    await wrapper.get('[data-test-id="change-sort"]').trigger('click');
    await flushPromises();
    expect(wrapper.find('[data-test-id="drawer-open"]').exists()).toBe(false);
  });

  it('navigates back to page 1 and refetches after deleting the last company on page 2 (M-03)', async () => {
    mockRoute.query = { page: '2' };
    CompanyAPI.get
      .mockResolvedValueOnce({
        data: {
          meta: { total_count: 26, page: 2 },
          payload: [{ id: 26, name: 'Last Page 2 Corp' }],
        },
      })
      .mockResolvedValueOnce({
        data: {
          meta: { total_count: 25, page: 1 },
          payload: [{ id: 1, name: 'First Page 1 Corp' }],
        },
      });
    CompanyAPI.delete.mockResolvedValue({ data: {} });

    const wrapper = mountIndex();
    await flushPromises();

    await wrapper.get('[data-test-id="row-26"]').trigger('click');
    await wrapper.get('[data-test-id="drawer-delete"]').trigger('click');
    await wrapper.get('[data-test-id="confirm-delete-btn"]').trigger('click');
    await flushPromises();

    expect(CompanyAPI.delete).toHaveBeenCalledWith(26);
    expect(CompanyAPI.get).toHaveBeenLastCalledWith({
      page: 1,
      sort: 'name',
    });
    expect(mockRoute.query.page).toBe('1');
    expect(wrapper.find('[data-test-id="row-1"]').exists()).toBe(true);
    expect(wrapper.find('[data-test-id="drawer-open"]').exists()).toBe(false);
  });

  it('restores focus to company row B when switching from A to B while preview is open, and preserves search focus on debounced close (R3-L-02, R2-M-01)', async () => {
    vi.useFakeTimers();
    CompanyAPI.get.mockResolvedValue({
      data: {
        meta: { total_count: 2, page: 1 },
        payload: [
          { id: 11, name: 'OneLink Corp' },
          { id: 12, name: 'Kaspi Tech' },
        ],
      },
    });
    CompanyAPI.search.mockResolvedValue({
      data: {
        meta: { total_count: 1, page: 1 },
        payload: [{ id: 12, name: 'Kaspi Tech' }],
      },
    });

    const wrapper = mount(CompaniesIndex, {
      attachTo: document.body,
      global: {
        plugins: [createLocaleI18n('en'), pinia],
        stubs: {
          CompaniesListLayout: {
            props: ['searchValue'],
            emits: ['search'],
            template: `
              <div>
                <input
                  type="search"
                  data-test-id="companies-search-input"
                  :value="searchValue"
                  @input="$emit('search', $event.target.value)"
                />
                <slot />
                <slot name="drawer" />
              </div>
            `,
          },
          CompaniesTable: {
            props: ['companies'],
            emits: ['selectCompany'],
            template: `
              <div>
                <button
                  v-for="company in companies"
                  :key="company.id"
                  type="button"
                  :data-test-id="'company-row-' + company.id"
                  :data-company-row-trigger="company.id"
                  @click="$emit('selectCompany', company)"
                >
                  {{ company.name }}
                </button>
              </div>
            `,
          },
          CompanyPreviewDrawer: {
            components: { DsPreviewDrawer },
            props: ['company', 'returnFocusElement'],
            emits: ['close'],
            template: `
              <DsPreviewDrawer
                :open="Boolean(company)"
                :title="company?.name || ''"
                :focus-key="company?.id ?? null"
                :return-focus-element="returnFocusElement"
                @close="$emit('close')"
              />
            `,
          },
          CreateCompanyDialog: { template: '<div />' },
          ConfirmCompanyDeleteDialog: { template: '<div />' },
          Spinner: { template: '<span />' },
        },
      },
    });

    try {
      await flushPromises();
      const rowA = wrapper.get('[data-test-id="company-row-11"]');
      const rowB = wrapper.get('[data-test-id="company-row-12"]');

      // Open A -> select B while open -> close via button -> focus lands on B
      rowA.element.focus();
      await rowA.trigger('click');
      await wrapper.vm.$nextTick();

      rowB.element.focus();
      await rowB.trigger('click');
      await wrapper.vm.$nextTick();

      await wrapper
        .get('[data-test-id="ds-preview-drawer-close"]')
        .trigger('click');
      await wrapper.vm.$nextTick();
      expect(document.activeElement).toBe(rowB.element);

      // Open A -> select B -> focus inside drawer -> close via Escape -> focus lands on B
      rowA.element.focus();
      await rowA.trigger('click');
      await wrapper.vm.$nextTick();

      rowB.element.focus();
      await rowB.trigger('click');
      await wrapper.vm.$nextTick();
      wrapper.get('[data-test-id="ds-preview-drawer-close"]').element.focus();

      window.dispatchEvent(
        new KeyboardEvent('keydown', { key: 'Escape', cancelable: true })
      );
      await wrapper.vm.$nextTick();
      expect(document.activeElement).toBe(rowB.element);

      // R2-M-01 preserved: debounced search closes drawer without stealing search input focus
      rowB.element.focus();
      await rowB.trigger('click');
      await wrapper.vm.$nextTick();
      const searchInput = wrapper.get(
        '[data-test-id="companies-search-input"]'
      );
      searchInput.element.focus();
      await searchInput.setValue('Kaspi');
      vi.advanceTimersByTime(350);
      await flushPromises();

      expect(wrapper.find('[data-test-id="ds-preview-drawer"]').exists()).toBe(
        false
      );
      expect(document.activeElement).toBe(searchInput.element);
    } finally {
      wrapper.unmount();
      vi.useRealTimers();
    }
  });
});

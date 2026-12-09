import { describe, expect, it, vi, beforeEach } from 'vitest';
import { reactive, ref } from 'vue';
import { mount, flushPromises } from '@vue/test-utils';
import { createI18n } from 'vue-i18n';

import ContactsIndex from 'dashboard/routes/dashboard/contacts/pages/ContactsIndex.vue';
import DsPreviewDrawer from 'dashboard/components-next/ds/DsPreviewDrawer.vue';
import enContact from 'dashboard/i18n/locale/en/contact.json';
import enDesignSystem from 'dashboard/i18n/locale/en/designSystem.json';

const mockRoute = reactive({
  name: 'contacts_dashboard_index',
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

const contactsState = ref([]);
const metaState = ref({ count: 0, currentPage: 1 });
const uiFlagsState = ref({ isFetching: false });
const uiSettingsState = ref({ contacts_sort_by: '-company_name' });
const mockDispatch = vi.fn().mockResolvedValue(undefined);
const mockUpdateUISettings = vi.fn().mockResolvedValue(undefined);

vi.mock('vue-router', () => ({
  useRoute: () => mockRoute,
  useRouter: () => ({
    push: mockRouterPush,
    replace: mockRouterReplace,
  }),
}));

vi.mock('dashboard/composables/store', () => ({
  useStore: () => ({ dispatch: mockDispatch }),
  useMapGetter: key => {
    if (key === 'contacts/getContactsList') return contactsState;
    if (key === 'contacts/getMeta') return metaState;
    if (key === 'contacts/getUIFlags') return uiFlagsState;
    if (key === 'customViews/getUIFlags') return ref({ isFetching: false });
    if (key === 'customViews/getContactCustomViews') return ref([]);
    if (key === 'contacts/getAppliedContactFilters') return ref([]);
    if (key === 'labels/getLabels') return ref([]);
    return ref(null);
  },
}));

vi.mock('dashboard/composables/useUISettings', () => ({
  useUISettings: () => ({
    uiSettings: uiSettingsState,
    updateUISettings: mockUpdateUISettings,
  }),
}));

vi.mock('dashboard/composables', () => ({
  useAlert: vi.fn(),
}));

const i18n = createI18n({
  legacy: false,
  locale: 'en',
  messages: {
    en: {
      ...enContact,
      ...enDesignSystem,
    },
  },
});

const mountContactsIndex = () =>
  mount(ContactsIndex, {
    global: {
      plugins: [i18n],
      stubs: {
        ContactsListLayout: {
          props: ['totalItems', 'activeSort', 'activeOrdering'],
          emits: ['update:currentPage', 'update:sort'],
          template: `
            <div
              data-test-id="contacts-layout"
              :data-total-items="totalItems === null ? 'null' : String(totalItems)"
              :data-active-sort="activeSort"
              :data-active-ordering="activeOrdering"
            >
              <button
                type="button"
                data-test-id="contacts-page-2"
                @click="$emit('update:currentPage', 2)"
              >
                Page 2
              </button>
              <slot />
              <slot name="drawer" />
            </div>
          `,
        },
        ContactsList: {
          props: ['contacts', 'activeContactId'],
          emits: ['selectContact', 'filterCompany'],
          template: `
            <div>
              <button
                v-for="contact in contacts"
                :key="contact.id"
                type="button"
                :data-test-id="'contact-row-' + contact.id"
                @click="$emit('selectContact', contact)"
              >
                {{ contact.name }}
              </button>
              <button
                type="button"
                data-test-id="filter-company"
                @click="$emit('filterCompany', 'Other Corp')"
              >
                Filter
              </button>
            </div>
          `,
        },
        ContactPreviewDrawer: {
          props: ['contact'],
          emits: ['close'],
          template: `
            <div
              v-if="contact"
              data-test-id="contact-drawer-open"
              :data-contact-id="contact.id"
            />
          `,
        },
        ContactsBulkActionBar: { template: '<div />' },
        ContactEmptyState: { template: '<div />' },
        Dialog: { template: '<div />' },
        Spinner: { template: '<span />' },
      },
    },
  });

describe('ContactsIndex regressions (M-02, M-07, L-08)', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mockRoute.name = 'contacts_dashboard_index';
    mockRoute.query = {};
    uiSettingsState.value = { contacts_sort_by: '-company_name' };
    contactsState.value = [
      {
        id: 101,
        name: 'Amina Nur',
        additionalAttributes: { companyName: 'OneLink Tech' },
      },
    ];
    metaState.value = { count: 40, currentPage: 1 };
  });

  it('normalizes legacy persisted -company_name sort preference to -company on initial fetch (M-07)', async () => {
    const wrapper = mountContactsIndex();
    await flushPromises();

    const layout = wrapper.get('[data-test-id="contacts-layout"]');
    expect(layout.attributes('data-active-sort')).toBe('company');
    expect(layout.attributes('data-active-ordering')).toBe('-');
    expect(mockDispatch).toHaveBeenCalledWith('contacts/get', {
      page: 1,
      sortAttr: '-company',
    });
  });

  it('closes preview drawer when page or company filter changes and does not auto-reopen stale selection (M-02)', async () => {
    const wrapper = mountContactsIndex();
    await flushPromises();

    await wrapper.get('[data-test-id="contact-row-101"]').trigger('click');
    expect(wrapper.find('[data-test-id="contact-drawer-open"]').exists()).toBe(
      true
    );

    await wrapper.get('[data-test-id="contacts-page-2"]').trigger('click');
    await flushPromises();
    expect(wrapper.find('[data-test-id="contact-drawer-open"]').exists()).toBe(
      false
    );

    await wrapper.get('[data-test-id="contact-row-101"]').trigger('click');
    expect(wrapper.find('[data-test-id="contact-drawer-open"]').exists()).toBe(
      true
    );

    await wrapper.get('[data-test-id="filter-company"]').trigger('click');
    await flushPromises();
    expect(wrapper.find('[data-test-id="contact-drawer-open"]').exists()).toBe(
      false
    );
  });

  it('does not show chunk size as grand total while search hasMore is true, and shows exact count when search finishes (L-08)', async () => {
    mockRoute.query = { search: 'amina' };
    contactsState.value = Array.from({ length: 25 }, (_, i) => ({
      id: i + 1,
      name: `Amina ${i + 1}`,
      additionalAttributes: {},
    }));
    metaState.value = { count: 25, currentPage: 1, hasMore: true };

    const wrapper = mountContactsIndex();
    await flushPromises();

    expect(
      wrapper
        .get('[data-test-id="contacts-layout"]')
        .attributes('data-total-items')
    ).toBe('null');

    // When backend returns fewer than a full page (< 25), hasMore is false -> exact count
    contactsState.value = contactsState.value.slice(0, 7);
    metaState.value = { count: 7, currentPage: 1, hasMore: false };
    await flushPromises();

    expect(
      wrapper
        .get('[data-test-id="contacts-layout"]')
        .attributes('data-total-items')
    ).toBe('7');
  });

  it('keeps focus on search input when debounced search closes an open preview drawer (R2-M-01)', async () => {
    vi.useFakeTimers();
    const wrapper = mount(ContactsIndex, {
      attachTo: document.body,
      global: {
        plugins: [i18n],
        stubs: {
          ContactsListLayout: {
            props: ['searchValue'],
            emits: ['search'],
            template: `
              <div>
                <input
                  type="search"
                  data-test-id="contacts-search-input"
                  :value="searchValue"
                  @input="$emit('search', $event.target.value)"
                />
                <slot />
                <slot name="drawer" />
              </div>
            `,
          },
          ContactsList: {
            props: ['contacts', 'activeContactId'],
            emits: ['selectContact'],
            template: `
              <div>
                <button
                  v-for="contact in contacts"
                  :key="contact.id"
                  type="button"
                  :data-test-id="'contact-row-' + contact.id"
                  @click="$emit('selectContact', contact)"
                >
                  {{ contact.name }}
                </button>
              </div>
            `,
          },
          ContactPreviewDrawer: {
            components: { DsPreviewDrawer },
            props: ['contact', 'returnFocusElement'],
            emits: ['close'],
            template: `
              <DsPreviewDrawer
                :open="Boolean(contact)"
                :title="contact?.name || ''"
                :focus-key="contact?.id ?? null"
                :return-focus-element="returnFocusElement"
                @close="$emit('close')"
              />
            `,
          },
          ContactsBulkActionBar: { template: '<div />' },
          ContactEmptyState: { template: '<div />' },
          Dialog: { template: '<div />' },
          Spinner: { template: '<span />' },
        },
      },
    });

    try {
      await flushPromises();

      const rowButton = wrapper.get('[data-test-id="contact-row-101"]');
      rowButton.element.focus();
      await rowButton.trigger('click');
      await wrapper.vm.$nextTick();
      expect(wrapper.find('[data-test-id="ds-preview-drawer"]').exists()).toBe(
        true
      );

      const searchInput = wrapper.get('[data-test-id="contacts-search-input"]');
      searchInput.element.focus();
      expect(document.activeElement).toBe(searchInput.element);

      await searchInput.setValue('amina');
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

  it('restores focus to row B when switching from contact A to contact B while preview is open (R3-L-02)', async () => {
    contactsState.value = [
      { id: 101, name: 'Amina Nur', email: 'amina@example.com' },
      { id: 102, name: 'Timur Kasym', email: 'timur@example.com' },
    ];
    const wrapper = mount(ContactsIndex, {
      attachTo: document.body,
      global: {
        plugins: [i18n],
        stubs: {
          ContactsListLayout: {
            template: '<div><slot /><slot name="drawer" /></div>',
          },
          ContactsList: {
            props: ['contacts', 'activeContactId'],
            emits: ['selectContact'],
            template: `
              <div>
                <button
                  v-for="contact in contacts"
                  :key="contact.id"
                  type="button"
                  :data-test-id="'contact-row-' + contact.id"
                  :data-contact-row-trigger="contact.id"
                  @click="$emit('selectContact', contact)"
                >
                  {{ contact.name }}
                </button>
              </div>
            `,
          },
          ContactPreviewDrawer: {
            components: { DsPreviewDrawer },
            props: ['contact', 'returnFocusElement'],
            emits: ['close'],
            template: `
              <DsPreviewDrawer
                :open="Boolean(contact)"
                :title="contact?.name || ''"
                :focus-key="contact?.id ?? null"
                :return-focus-element="returnFocusElement"
                @close="$emit('close')"
              />
            `,
          },
          ContactsBulkActionBar: { template: '<div />' },
          ContactEmptyState: { template: '<div />' },
          Dialog: { template: '<div />' },
          Spinner: { template: '<span />' },
        },
      },
    });

    try {
      await flushPromises();
      const rowA = wrapper.get('[data-test-id="contact-row-101"]');
      const rowB = wrapper.get('[data-test-id="contact-row-102"]');

      // Open A, then switch directly to B while drawer stays open
      rowA.element.focus();
      await rowA.trigger('click');
      await wrapper.vm.$nextTick();

      rowB.element.focus();
      await rowB.trigger('click');
      await wrapper.vm.$nextTick();

      // Close via drawer close button -> focus lands on row B
      await wrapper
        .get('[data-test-id="ds-preview-drawer-close"]')
        .trigger('click');
      await wrapper.vm.$nextTick();
      expect(document.activeElement).toBe(rowB.element);

      // Reopen A -> switch to B -> focus inside drawer -> close via Escape -> focus lands on row B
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
    } finally {
      wrapper.unmount();
    }
  });
});

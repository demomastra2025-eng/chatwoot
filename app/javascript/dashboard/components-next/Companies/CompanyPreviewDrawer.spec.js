import { describe, expect, it, vi, beforeEach } from 'vitest';
import { ref } from 'vue';
import { mount, flushPromises } from '@vue/test-utils';
import { createPinia, setActivePinia } from 'pinia';
import { createI18n } from 'vue-i18n';

import CompanyPreviewDrawer from './CompanyPreviewDrawer.vue';
import { useCompaniesStore } from 'dashboard/stores/companies';
import { useCrmReferencesStore } from 'dashboard/stores/crm/references';
import CompanyAPI from 'dashboard/api/companies';
import CrmDealsAPI from 'dashboard/api/crm/deals';
import CrmPipelinesAPI from 'dashboard/api/crm/pipelines';
import enCompanies from 'dashboard/i18n/locale/en/companies.json';
import enDesignSystem from 'dashboard/i18n/locale/en/designSystem.json';

const mockRouterPush = vi.fn();
const crmDealsEnabled = ref(true);

const createDeferred = () => {
  let resolve;
  let reject;
  const promise = new Promise((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
};

vi.mock('vue-router', () => ({
  useRoute: () => ({ params: { accountId: '1' } }),
  useRouter: () => ({ push: mockRouterPush }),
}));

vi.mock('dashboard/composables/store', () => ({
  useMapGetter: key => {
    if (key === 'getCurrentAccountId') return ref(1);
    if (key === 'accounts/isFeatureEnabledonAccount') {
      return ref((_, feature) =>
        feature === 'crm_deals' ? crmDealsEnabled.value : true
      );
    }
    return ref(null);
  },
}));

vi.mock('dashboard/api/companies', () => ({
  default: {
    get: vi.fn(),
    show: vi.fn(),
    create: vi.fn(),
    update: vi.fn(),
    delete: vi.fn(),
    destroyAvatar: vi.fn(),
    destroyCustomAttributes: vi.fn(),
    listContacts: vi.fn(),
    listNotes: vi.fn(),
    listConversations: vi.fn(),
    searchContacts: vi.fn(),
    createContact: vi.fn(),
    removeContact: vi.fn(),
  },
}));

vi.mock('dashboard/api/crm/deals', () => ({
  default: {
    get: vi.fn(),
  },
}));

vi.mock('dashboard/api/crm/pipelines', () => ({
  default: {
    accountIdFromRoute: '1',
    get: vi.fn(),
  },
}));

vi.mock('dashboard/store/utils/api', () => ({
  throwErrorMessage: vi.fn(error => {
    throw error;
  }),
}));

const i18n = createI18n({
  legacy: false,
  locale: 'en',
  messages: {
    en: {
      ...enCompanies,
      ...enDesignSystem,
    },
  },
});

const companyA = {
  id: 11,
  name: 'OneLink Corp',
  domain: 'onelink.kz',
  contactsCount: 2,
  description: 'B2B communications platform',
};

const companyB = {
  id: 22,
  name: 'Astana Labs',
  domain: 'astanalabs.kz',
  contactsCount: 1,
  description: 'AI lab',
};

let pinia;

const mountDrawer = (company = companyA) =>
  mount(CompanyPreviewDrawer, {
    props: { company },
    global: {
      plugins: [i18n, pinia],
      stubs: {
        Avatar: { template: '<span />', props: ['name', 'size', 'src'] },
        Spinner: { template: '<span data-test-id="spinner" />' },
        Policy: { template: '<div><slot /></div>' },
      },
    },
  });

describe('CompanyPreviewDrawer (real Pinia stores)', () => {
  beforeEach(() => {
    pinia = createPinia();
    setActivePinia(pinia);
    vi.clearAllMocks();
    crmDealsEnabled.value = true;

    CompanyAPI.listContacts.mockResolvedValue({
      data: {
        meta: { total_count: 1, page: 1 },
        payload: [
          {
            id: 101,
            name: 'Amina Nur',
            email: 'amina@onelink.kz',
            phone_number: '+77015551122',
          },
        ],
      },
    });

    CompanyAPI.listNotes.mockResolvedValue({
      data: {
        meta: { total_count: 1, page: 1 },
        payload: [
          {
            id: 501,
            content: 'Signed enterprise agreement',
            created_at: Math.floor(Date.now() / 1000) - 300,
            user: { name: 'Aliya' },
          },
        ],
      },
    });

    CrmPipelinesAPI.get.mockResolvedValue({
      data: {
        payload: [
          {
            id: 5,
            name: 'Enterprise Sales',
            stages: [
              { id: 51, name: 'Discovery', position: 1 },
              { id: 52, name: 'Negotiation', position: 2 },
            ],
          },
        ],
      },
    });

    CrmDealsAPI.get.mockResolvedValue({
      data: {
        payload: [
          {
            id: 701,
            pipeline_id: 5,
            stage_id: 52,
            title: 'Annual CRM Renewal',
            amount: 250000,
            currency: 'KZT',
          },
        ],
      },
    });
  });

  it('reads real Pinia companyContacts and companyNotes state across tabs', async () => {
    const wrapper = mountDrawer();
    await flushPromises();

    const drawer = wrapper.find('[data-test-id="ds-preview-drawer"]');
    expect(drawer.exists()).toBe(true);
    expect(drawer.classes()).toContain('lg:w-[390px]');
    expect(CompanyAPI.listContacts).toHaveBeenCalledWith(11, 1);
    expect(wrapper.text()).toContain('OneLink Corp');
    expect(wrapper.text()).toContain('onelink.kz');
    expect(wrapper.text()).toContain('Amina Nur');

    await wrapper
      .find('[data-test-id="company-drawer-tab-notes"]')
      .trigger('click');
    await flushPromises();
    expect(CompanyAPI.listNotes).toHaveBeenCalledWith(11);
    expect(wrapper.text()).toContain('Signed enterprise agreement');
    expect(wrapper.text()).toContain('Aliya');

    await wrapper
      .find('[data-test-id="company-drawer-tab-deals"]')
      .trigger('click');
    await flushPromises();
    expect(CrmDealsAPI.get).toHaveBeenCalledWith({
      company_id: 11,
      per_page: 25,
    });
    expect(CrmPipelinesAPI.get).toHaveBeenCalledWith({
      include_inactive_stages: true,
    });
    expect(wrapper.text()).toContain('Annual CRM Renewal');
    expect(wrapper.text()).toContain('Negotiation');

    wrapper.unmount();
  });

  it('clears stale data on Company A -> B switch, guards out-of-order responses, and resets on close', async () => {
    const contactsA = createDeferred();
    const contactsB = createDeferred();

    CompanyAPI.listContacts.mockImplementation(id =>
      id === 11 ? contactsA.promise : contactsB.promise
    );

    const store = useCompaniesStore();
    const wrapper = mountDrawer(companyA);
    await flushPromises();

    expect(store.activeCompanyId).toBe(11);
    expect(wrapper.find('[data-test-id="spinner"]').exists()).toBe(true);

    // Switch to Company B before Company A responds
    await wrapper.setProps({ company: companyB });
    await flushPromises();

    expect(store.activeCompanyId).toBe(22);
    expect(store.companyContacts).toEqual([]);
    expect(wrapper.text()).not.toContain('Amina Nur');

    // Late response for Company A arrives first: must NOT overwrite B or clear B's loading spinner
    contactsA.resolve({
      data: {
        meta: { total_count: 1, page: 1 },
        payload: [{ id: 101, name: 'Stale Company A Contact' }],
      },
    });
    await flushPromises();

    expect(store.activeCompanyId).toBe(22);
    expect(store.companyContacts).toEqual([]);
    expect(wrapper.text()).not.toContain('Stale Company A Contact');
    expect(store.uiFlags.fetchingContacts).toBe(true);
    expect(wrapper.find('[data-test-id="spinner"]').exists()).toBe(true);

    // Company B response arrives
    contactsB.resolve({
      data: {
        meta: { total_count: 1, page: 1 },
        payload: [
          { id: 202, name: 'Timur Bekov', email: 'timur@astanalabs.kz' },
        ],
      },
    });
    await flushPromises();

    expect(store.uiFlags.fetchingContacts).toBe(false);
    expect(wrapper.text()).toContain('Timur Bekov');

    // Closing drawer resets company detail context
    await wrapper.setProps({ company: null });
    await flushPromises();
    expect(store.activeCompanyId).toBeNull();
    expect(store.companyContacts).toEqual([]);

    wrapper.unmount();
  });

  it('shows error state with retry on 500 failures instead of pretending tabs are empty', async () => {
    CompanyAPI.listContacts.mockRejectedValueOnce(new Error('500 error'));
    CompanyAPI.listNotes.mockRejectedValueOnce(new Error('500 error'));
    CrmDealsAPI.get.mockRejectedValueOnce({
      response: { status: 500 },
    });

    const wrapper = mountDrawer();
    await flushPromises();

    expect(
      wrapper.find('[data-test-id="company-drawer-error-contacts"]').exists()
    ).toBe(true);
    expect(wrapper.text()).not.toContain(
      enCompanies.COMPANIES.DRAWER.EMPTY_CONTACTS
    );

    // Retry contacts succeeds
    await wrapper
      .find('[data-test-id="company-drawer-error-contacts"] button')
      .trigger('click');
    await flushPromises();
    expect(wrapper.text()).toContain('Amina Nur');

    // Notes 500 -> error state + retry
    await wrapper
      .find('[data-test-id="company-drawer-tab-notes"]')
      .trigger('click');
    await flushPromises();
    expect(
      wrapper.find('[data-test-id="company-drawer-error-notes"]').exists()
    ).toBe(true);

    await wrapper
      .find('[data-test-id="company-drawer-error-notes"] button')
      .trigger('click');
    await flushPromises();
    expect(wrapper.text()).toContain('Signed enterprise agreement');

    // Deals 500 -> error state + retry
    await wrapper
      .find('[data-test-id="company-drawer-tab-deals"]')
      .trigger('click');
    await flushPromises();
    expect(
      wrapper.find('[data-test-id="company-drawer-error-deals"]').exists()
    ).toBe(true);

    await wrapper
      .find('[data-test-id="company-drawer-error-deals"] button')
      .trigger('click');
    await flushPromises();
    expect(wrapper.text()).toContain('Annual CRM Renewal');

    wrapper.unmount();
  });

  it('handles disabled crm_deals feature cleanly without API calls or fake deals', async () => {
    crmDealsEnabled.value = false;
    const wrapper = mountDrawer();
    await flushPromises();

    await wrapper
      .find('[data-test-id="company-drawer-tab-deals"]')
      .trigger('click');
    await flushPromises();

    expect(CrmDealsAPI.get).not.toHaveBeenCalled();
    expect(wrapper.text()).toContain(
      enCompanies.COMPANIES.DRAWER.DEALS_UNAVAILABLE
    );

    wrapper.unmount();
  });

  it('emits openProfile, deleteCompany, and close actions', async () => {
    const wrapper = mountDrawer();
    await flushPromises();

    await wrapper
      .find('[data-test-id="company-drawer-open-profile"]')
      .trigger('click');
    expect(wrapper.emitted('openProfile')).toEqual([[11]]);

    await wrapper
      .find('[data-test-id="company-drawer-delete"]')
      .trigger('click');
    expect(wrapper.emitted('deleteCompany')?.[0]?.[0]?.id).toBe(11);

    await wrapper
      .find('[data-test-id="ds-preview-drawer-close"]')
      .trigger('click');
    expect(wrapper.emitted('close')).toHaveLength(1);

    wrapper.unmount();
  });

  it('shows stage dictionary error notice with retry when deals load but pipelines dictionary fails, and resolves stage on retry (L-11)', async () => {
    CrmPipelinesAPI.get
      .mockRejectedValueOnce(new Error('500 pipelines initial'))
      .mockRejectedValueOnce(new Error('500 pipelines fallback'))
      .mockResolvedValueOnce({
        data: {
          payload: [
            {
              id: 5,
              name: 'Sales',
              stages: [{ id: 52, name: 'Negotiation', active: false }],
            },
          ],
        },
      });

    const wrapper = mountDrawer();
    await flushPromises();

    await wrapper
      .find('[data-test-id="company-drawer-tab-deals"]')
      .trigger('click');
    await flushPromises();

    // Deal is rendered, stage name is missing, and dictionary error + retry button are shown
    expect(wrapper.text()).toContain('Annual CRM Renewal');
    expect(wrapper.text()).not.toContain('Negotiation');
    const stageError = wrapper.find(
      '[data-test-id="company-drawer-stages-error"]'
    );
    expect(stageError.exists()).toBe(true);
    expect(stageError.text()).toContain(
      enCompanies.COMPANIES.DRAWER.STAGES_LOAD_ERROR
    );
    // R3-L-04: stage error row inside drawer must not add an inner framed/filled card box
    const errorClasses = stageError.classes();
    expect(errorClasses).not.toContain('border');
    expect(errorClasses).not.toContain('border-n-weak');
    expect(errorClasses).not.toContain('rounded-lg');
    expect(errorClasses).not.toContain('rounded-xl');
    expect(errorClasses).not.toContain('bg-n-alpha-1');
    expect(errorClasses).not.toContain('outline');
    expect(errorClasses).toContain('text-n-slate-11');

    // Retry reloads pipelines dictionary, clears error, and displays resolved stage name
    await wrapper
      .find('[data-test-id="company-drawer-retry-stages"]')
      .trigger('click');
    await flushPromises();

    expect(
      wrapper.find('[data-test-id="company-drawer-stages-error"]').exists()
    ).toBe(false);
    expect(wrapper.text()).toContain('Negotiation');

    wrapper.unmount();
  });

  it('clears stale stage dictionary error automatically when Pinia pipelines store recovers in background (R3-L-03)', async () => {
    CrmPipelinesAPI.get
      .mockRejectedValueOnce(new Error('500 pipelines initial'))
      .mockRejectedValueOnce(new Error('500 pipelines fallback'))
      .mockResolvedValueOnce({
        data: {
          payload: [
            {
              id: 5,
              name: 'Sales',
              stages: [{ id: 52, name: 'Negotiation', active: true }],
            },
          ],
        },
      });

    const wrapper = mountDrawer();
    await flushPromises();

    await wrapper
      .find('[data-test-id="company-drawer-tab-deals"]')
      .trigger('click');
    await flushPromises();

    expect(
      wrapper.find('[data-test-id="company-drawer-stages-error"]').exists()
    ).toBe(true);
    expect(wrapper.text()).not.toContain('Negotiation');

    // Simulate CRM ActionCable background refresh calling useCrmReferencesStore().loadPipelines()
    const crmReferencesStore = useCrmReferencesStore();
    await crmReferencesStore.loadPipelines();
    await flushPromises();

    expect(wrapper.text()).toContain('Negotiation');
    expect(
      wrapper.find('[data-test-id="company-drawer-stages-error"]').exists()
    ).toBe(false);

    wrapper.unmount();
  });

  it('uses >= 4.5:1 semantic secondary text color text-n-slate-11 on field labels and captions (L-03)', async () => {
    const wrapper = mountDrawer();
    await flushPromises();

    expect(wrapper.html()).not.toContain('text-n-slate-10');
    const labels = wrapper.findAll('dt');
    expect(labels.length).toBeGreaterThan(0);
    labels.forEach(dt => {
      expect(dt.classes()).toContain('text-n-slate-11');
    });

    wrapper.unmount();
  });
});

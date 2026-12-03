import { flushPromises, shallowMount } from '@vue/test-utils';
import { beforeEach, expect, it, vi } from 'vitest';

const { referencesStore, store } = vi.hoisted(() => ({
  referencesStore: {
    dealFieldDefinitions: [],
    pipelines: [
      {
        id: 10,
        active: true,
        default: true,
        name: 'Sales',
        stages: [
          { id: 100, active: true, default: true, name: 'New' },
          { id: 101, active: true, name: 'Qualified' },
        ],
      },
    ],
    taskFieldDefinitions: [],
    taskStatuses: [],
    taskTypes: [],
    loadFieldDefinitions: vi.fn().mockResolvedValue(),
    loadPipelines: vi.fn().mockResolvedValue(),
    loadTaskStatuses: vi.fn().mockResolvedValue(),
    loadTaskTypes: vi.fn().mockResolvedValue(),
  },
  store: { dispatch: vi.fn().mockResolvedValue() },
}));

vi.mock('vue-i18n', () => ({
  useI18n: () => ({ locale: { value: 'en' }, t: key => key }),
}));
vi.mock('dashboard/api/companies', () => ({
  default: { get: vi.fn().mockResolvedValue({ data: { payload: [] } }) },
}));
vi.mock('dashboard/api/crm/deals', () => ({
  default: {
    create: vi.fn(),
    get: vi.fn(),
    show: vi.fn(),
    transitionStage: vi.fn(),
    update: vi.fn(),
  },
}));
vi.mock('dashboard/composables', () => ({ useAlert: vi.fn() }));
vi.mock('dashboard/composables/store', async () => {
  const { ref } = await vi.importActual('vue');
  const getters = {
    getCurrentAccountId: ref(1),
    getCurrentUser: ref({ id: 1, accounts: [{ id: 1, permissions: [] }] }),
    'agents/getAgents': ref([{ id: 1, name: 'Agent' }]),
    'accounts/isFeatureEnabledonAccount': ref(() => true),
    'teams/getTeams': ref([]),
  };

  return {
    useMapGetter: key => getters[key] || ref(null),
    useStore: () => store,
  };
});
vi.mock('dashboard/helper/permissionsHelper', () => ({
  hasPermissions: () => true,
}));
vi.mock('dashboard/stores/crm/references', () => ({
  useCrmReferencesStore: () => referencesStore,
}));

import CompanyAPI from 'dashboard/api/companies';
import CrmDealsAPI from 'dashboard/api/crm/deals';
import { useAlert } from 'dashboard/composables';
import Banner from 'dashboard/components-next/banner/Banner.vue';
import CrmConversationDealsSidebar from './CrmConversationDealsSidebar.vue';

const currentChat = {
  id: 11963,
  display_id: 185,
  meta: { sender: { id: 77, name: 'Customer' } },
};

const deferred = () => {
  let resolve;
  let reject;
  const promise = new Promise((promiseResolve, promiseReject) => {
    resolve = promiseResolve;
    reject = promiseReject;
  });
  return { promise, reject, resolve };
};

const dealFixture = (overrides = {}) => ({
  id: 1,
  contactIds: [77],
  currency: 'KZT',
  customAttributes: {},
  lockVersion: 1,
  pipelineId: 10,
  primaryContactId: 77,
  stageId: 100,
  title: 'Original deal',
  ...overrides,
});

const staleError = () => {
  const error = new Error('Stale record');
  error.response = { status: 409, data: { code: 'STALE_RECORD' } };
  return error;
};

const mountWithDeals = async deals => {
  CrmDealsAPI.get.mockResolvedValue({ data: { payload: deals } });
  const wrapper = shallowMount(CrmConversationDealsSidebar, {
    props: { currentChat },
    global: { mocks: { $t: key => key }, stubs: { Banner: false } },
  });
  await flushPromises();
  return wrapper;
};

beforeEach(() => {
  vi.clearAllMocks();
  CompanyAPI.get.mockResolvedValue({ data: { payload: [] } });
  CrmDealsAPI.get.mockResolvedValue({ data: { payload: [] } });
  CrmDealsAPI.create.mockReset();
  CrmDealsAPI.show.mockReset();
  CrmDealsAPI.transitionStage.mockReset();
  CrmDealsAPI.update.mockReset();
});

it('shows a retryable error instead of a create form when deal lookup fails', async () => {
  CrmDealsAPI.get.mockRejectedValueOnce(new Error('Network unavailable'));
  const wrapper = shallowMount(CrmConversationDealsSidebar, {
    props: { currentChat },
    global: { mocks: { $t: key => key } },
  });
  await flushPromises();

  const state = wrapper.vm.$.setupState;
  const errorState = wrapper.findComponent({ name: 'SchedulingErrorState' });
  expect(errorState.exists()).toBe(true);
  expect(state.deals).toEqual([]);
  expect(Object.keys(state.forms)).toEqual([]);
  expect(wrapper.findComponent({ name: 'CrmDealTasksPanel' }).exists()).toBe(
    false
  );
  expect(
    wrapper.findComponent({ name: 'SidebarActionsHeader' }).props('buttons')
  ).toEqual([]);
});

it('does not let a stale request clear the current loading state', async () => {
  const oldLookup = deferred();
  const oldOriginLookup = deferred();
  const newLookup = deferred();
  const newOriginLookup = deferred();
  CrmDealsAPI.get
    .mockReset()
    .mockImplementationOnce(() => oldLookup.promise)
    .mockImplementationOnce(() => oldOriginLookup.promise)
    .mockImplementationOnce(() => newLookup.promise)
    .mockImplementationOnce(() => newOriginLookup.promise);

  const wrapper = shallowMount(CrmConversationDealsSidebar, {
    props: { currentChat },
    global: { mocks: { $t: key => key } },
  });
  await vi.waitFor(() => expect(CrmDealsAPI.get).toHaveBeenCalledTimes(2));

  await wrapper.setProps({
    currentChat: {
      id: 11964,
      display_id: 186,
      meta: { sender: { id: 78, name: 'Next customer' } },
    },
  });
  await vi.waitFor(() => expect(CrmDealsAPI.get).toHaveBeenCalledTimes(4));

  oldLookup.resolve({
    data: {
      payload: [{ id: 1, primaryContactId: 77, title: 'Old deal' }],
    },
  });
  oldOriginLookup.resolve({ data: { payload: [] } });
  await flushPromises();

  const state = wrapper.vm.$.setupState;
  expect(state.ui.isInitializing).toBe(true);
  expect(state.deals).toEqual([]);

  newLookup.resolve({
    data: {
      payload: [{ id: 2, primaryContactId: 78, title: 'New deal' }],
    },
  });
  newOriginLookup.resolve({ data: { payload: [] } });
  await flushPromises();

  expect(state.ui.isInitializing).toBe(false);
  expect(state.ui.error).toBeNull();
  expect(state.deals.map(deal => deal.id)).toEqual([2]);
  expect(Object.keys(state.forms)).toContain('deal-2');
  expect(Object.keys(state.forms)).not.toContain('deal-1');
});

it('keeps current deals when the stale conversation resolves last', async () => {
  const oldLookup = deferred();
  const oldOriginLookup = deferred();
  const newLookup = deferred();
  const newOriginLookup = deferred();
  CrmDealsAPI.get
    .mockReset()
    .mockImplementationOnce(() => oldLookup.promise)
    .mockImplementationOnce(() => oldOriginLookup.promise)
    .mockImplementationOnce(() => newLookup.promise)
    .mockImplementationOnce(() => newOriginLookup.promise);

  const wrapper = shallowMount(CrmConversationDealsSidebar, {
    props: { currentChat },
    global: { mocks: { $t: key => key } },
  });
  await vi.waitFor(() => expect(CrmDealsAPI.get).toHaveBeenCalledTimes(2));

  await wrapper.setProps({
    currentChat: {
      id: 11964,
      display_id: 186,
      meta: { sender: { id: 78, name: 'Next customer' } },
    },
  });
  await vi.waitFor(() => expect(CrmDealsAPI.get).toHaveBeenCalledTimes(4));

  newLookup.resolve({
    data: {
      payload: [{ id: 2, primaryContactId: 78, title: 'New deal' }],
    },
  });
  newOriginLookup.resolve({ data: { payload: [] } });
  await flushPromises();

  const state = wrapper.vm.$.setupState;
  expect(state.deals.map(deal => deal.id)).toEqual([2]);
  expect(Object.keys(state.forms)).toContain('deal-2');

  oldLookup.resolve({
    data: {
      payload: [{ id: 1, primaryContactId: 77, title: 'Old deal' }],
    },
  });
  oldOriginLookup.resolve({ data: { payload: [] } });
  await flushPromises();

  expect(state.ui.error).toBeNull();
  expect(state.ui.isInitializing).toBe(false);
  expect(state.deals.map(deal => deal.id)).toEqual([2]);
  expect(Object.keys(state.forms)).toContain('deal-2');
  expect(Object.keys(state.forms)).not.toContain('deal-1');
});

it('preserves the update draft, reloads the lock version, and retries a conflict', async () => {
  const originalDeal = dealFixture();
  const authoritativeDeal = dealFixture({
    lockVersion: 2,
    title: 'Server title',
  });
  const savedDeal = dealFixture({ lockVersion: 3, title: 'Draft title' });
  CrmDealsAPI.update
    .mockRejectedValueOnce(staleError())
    .mockResolvedValueOnce({ data: { payload: savedDeal } });
  CrmDealsAPI.show.mockResolvedValue({
    data: { payload: authoritativeDeal },
  });
  const wrapper = await mountWithDeals([originalDeal]);
  const state = wrapper.vm.$.setupState;
  state.forms['deal-1'].title = 'Draft title';

  await state.saveDeal(state.accordionItems[0]);
  await flushPromises();

  expect(state.forms['deal-1'].title).toBe('Draft title');
  expect(state.deals[0]).toMatchObject(authoritativeDeal);
  expect(state.dealConflict).toMatchObject({
    active: true,
    hasAuthoritative: true,
    reloadFailed: false,
  });
  expect(wrapper.findComponent({ name: 'CrmConflictNotice' }).exists()).toBe(
    true
  );

  await state.saveDeal(state.accordionItems[0]);
  await flushPromises();

  expect(CrmDealsAPI.update).toHaveBeenNthCalledWith(
    2,
    1,
    expect.objectContaining({ lock_version: 2, title: 'Draft title' })
  );
  expect(state.deals[0]).toMatchObject(savedDeal);
  expect(state.forms['deal-1'].title).toBe('Draft title');
  expect(state.dealConflict.active).toBe(false);
});

it('rebases and retries when stage transition conflicts after update succeeds', async () => {
  const originalDeal = dealFixture();
  const updatedDeal = dealFixture({ lockVersion: 2, title: 'Draft title' });
  const authoritativeDeal = dealFixture({
    lockVersion: 3,
    title: 'Draft title',
  });
  const transitionedDeal = dealFixture({
    lockVersion: 4,
    stageId: 101,
    title: 'Draft title',
  });
  CrmDealsAPI.update.mockResolvedValueOnce({ data: { payload: updatedDeal } });
  CrmDealsAPI.transitionStage
    .mockRejectedValueOnce(staleError())
    .mockResolvedValueOnce({ data: { payload: transitionedDeal } });
  CrmDealsAPI.show.mockResolvedValue({
    data: { payload: authoritativeDeal },
  });
  const wrapper = await mountWithDeals([originalDeal]);
  const state = wrapper.vm.$.setupState;
  state.forms['deal-1'].title = 'Draft title';
  state.forms['deal-1'].stageId = 101;

  await state.saveDeal(state.accordionItems[0]);
  await flushPromises();

  expect(state.forms['deal-1']).toMatchObject({
    stageId: 101,
    title: 'Draft title',
  });
  expect(state.deals[0].lockVersion).toBe(3);
  expect(state.dealConflict.hasAuthoritative).toBe(true);

  await state.saveDeal(state.accordionItems[0]);
  await flushPromises();

  expect(CrmDealsAPI.update).toHaveBeenCalledTimes(1);
  expect(CrmDealsAPI.transitionStage).toHaveBeenNthCalledWith(2, 1, {
    closing_reasons: [],
    lock_version: 3,
    stage_id: 101,
  });
  expect(state.deals[0]).toMatchObject(transitionedDeal);
  expect(state.dealConflict.active).toBe(false);
});

it('moves an ordinary stage without prompting for legacy transition reasons', async () => {
  const target = referencesStore.pipelines[0].stages[1];
  const originalTarget = { ...target };
  Object.assign(target, {
    outcome: 'open',
    transitionReasonRequired: true,
    transitionReasonOptions: ['Needs documents'],
  });
  try {
    CrmDealsAPI.update.mockResolvedValueOnce({
      data: { payload: dealFixture({ lockVersion: 2 }) },
    });
    CrmDealsAPI.transitionStage.mockResolvedValueOnce({
      data: { payload: dealFixture({ stageId: 101, lockVersion: 3 }) },
    });
    const wrapper = await mountWithDeals([dealFixture()]);
    const state = wrapper.vm.$.setupState;
    state.forms['deal-1'].stageId = 101;
    await state.saveDeal(state.accordionItems[0]);
    await flushPromises();
    expect(CrmDealsAPI.transitionStage).toHaveBeenCalledWith(1, {
      closing_reasons: [],
      lock_version: 2,
      stage_id: 101,
    });
    expect(state.deals[0].stageId).toBe(101);
  } finally {
    referencesStore.pipelines[0].stages[1] = originalTarget;
  }
});

it('does not treat a non-stale HTTP 409 as an editable conflict', async () => {
  const duplicateError = new Error('Duplicate external reference');
  duplicateError.response = {
    status: 409,
    data: { code: 'DUPLICATE_EXTERNAL_REF' },
  };
  CrmDealsAPI.update.mockRejectedValue(duplicateError);
  const wrapper = await mountWithDeals([dealFixture()]);
  const state = wrapper.vm.$.setupState;

  await state.saveDeal(state.accordionItems[0]);
  await flushPromises();

  expect(CrmDealsAPI.show).not.toHaveBeenCalled();
  expect(state.dealConflict.active).toBe(false);
  expect(useAlert).toHaveBeenCalledWith('Duplicate external reference');
});

it('shows an empty state by default when no deals exist and opens/cancels creation on button click with Create label', async () => {
  const wrapper = await mountWithDeals([]);
  const state = wrapper.vm.$.setupState;

  expect(state.isCreating).toBe(false);
  expect(state.accordionItems).toEqual([]);
  expect(Object.keys(state.forms)).toEqual([]);
  expect(wrapper.find('[data-testid="crm-empty-deals-state"]').exists()).toBe(
    true
  );

  const emptyCreateButton = wrapper.get(
    '[data-testid="crm-empty-create-deal"]'
  );
  expect(emptyCreateButton.attributes('label')).toBe('CRM.DEALS.NEW_DEAL');

  await emptyCreateButton.trigger('click');
  await flushPromises();

  expect(state.isCreating).toBe(true);
  expect(state.accordionItems).toHaveLength(1);
  expect(state.accordionItems[0]).toMatchObject({
    isNew: true,
    key: 'new-deal',
  });
  expect(
    wrapper.get('[data-testid="crm-submit-deal"]').attributes('label')
  ).toBe('CRM.GENERAL.CREATE');
  expect(
    wrapper
      .get('[data-testid="crm-header-cancel-create-deal"]')
      .attributes('label')
  ).toBe('CRM.GENERAL.CANCEL');
  expect(
    wrapper.get('[data-testid="crm-cancel-create-deal"]').attributes('label')
  ).toBe('CRM.GENERAL.CANCEL');

  state.cancelCreateDeal();
  await flushPromises();

  expect(state.isCreating).toBe(false);
  expect(state.accordionItems).toEqual([]);
  expect(Object.keys(state.forms)).toEqual([]);
  expect(wrapper.find('[data-testid="crm-empty-deals-state"]').exists()).toBe(
    true
  );
});

it('ignores a stale create completion and cannot clear the newer save state', async () => {
  const oldCreate = deferred();
  const newUpdate = deferred();
  CrmDealsAPI.create.mockReturnValue(oldCreate.promise);
  const wrapper = await mountWithDeals([]);
  const state = wrapper.vm.$.setupState;
  state.startCreateDeal();
  await flushPromises();
  state.forms['new-deal'].title = 'Old conversation draft';
  const oldSave = state.saveDeal(state.accordionItems[0]);
  expect(state.savingDealKey).toBe('new-deal');

  const nextDeal = dealFixture({
    id: 2,
    primaryContactId: 78,
    title: 'Next conversation deal',
  });
  CrmDealsAPI.get.mockResolvedValue({ data: { payload: [nextDeal] } });
  await wrapper.setProps({
    currentChat: {
      id: 11964,
      display_id: 186,
      meta: { sender: { id: 78, name: 'Next customer' } },
    },
  });
  await flushPromises();

  CrmDealsAPI.update.mockReturnValue(newUpdate.promise);
  state.forms['deal-2'].title = 'Current draft';
  const currentSave = state.saveDeal(state.accordionItems[0]);
  expect(state.savingDealKey).toBe('deal-2');

  oldCreate.resolve({
    data: { payload: dealFixture({ id: 9, title: 'Stale created deal' }) },
  });
  await oldSave;
  await flushPromises();

  expect(state.savingDealKey).toBe('deal-2');
  expect(state.deals.map(deal => deal.id)).toEqual([2]);
  expect(Object.keys(state.forms)).not.toContain('deal-9');
  expect(useAlert).not.toHaveBeenCalled();

  newUpdate.resolve({
    data: {
      payload: { ...nextDeal, lockVersion: 2, title: 'Current draft' },
    },
  });
  await currentSave;
  await flushPromises();

  expect(state.savingDealKey).toBe('');
  expect(state.deals[0].title).toBe('Current draft');
  expect(useAlert).toHaveBeenCalledTimes(1);
});

it('does not publish an update completion after unmount', async () => {
  const update = deferred();
  CrmDealsAPI.update.mockReturnValue(update.promise);
  const wrapper = await mountWithDeals([dealFixture()]);
  const state = wrapper.vm.$.setupState;
  state.forms['deal-1'].title = 'Unmounted draft';
  const save = state.saveDeal(state.accordionItems[0]);

  wrapper.unmount();
  update.resolve({
    data: {
      payload: dealFixture({ lockVersion: 2, title: 'Unmounted draft' }),
    },
  });
  await save;
  await flushPromises();

  expect(state.deals[0].title).toBe('Original deal');
  expect(state.openDealKeys).toEqual(['deal-1']);
  expect(useAlert).not.toHaveBeenCalled();
});

it('reuses loaded CRM references and companies when switching between conversations in the same account', async () => {
  const wrapper = await mountWithDeals([dealFixture()]);

  expect(referencesStore.loadPipelines).toHaveBeenCalledTimes(1);
  expect(referencesStore.loadTaskStatuses).toHaveBeenCalledTimes(1);
  expect(referencesStore.loadTaskTypes).toHaveBeenCalledTimes(1);
  expect(referencesStore.loadFieldDefinitions).toHaveBeenCalledTimes(2);
  expect(CompanyAPI.get).toHaveBeenCalledTimes(1);

  await wrapper.setProps({
    currentChat: {
      id: 11964,
      display_id: 186,
      meta: { sender: { id: 78, name: 'Next customer' } },
    },
  });
  await flushPromises();

  expect(referencesStore.loadPipelines).toHaveBeenCalledTimes(1);
  expect(referencesStore.loadTaskStatuses).toHaveBeenCalledTimes(1);
  expect(referencesStore.loadTaskTypes).toHaveBeenCalledTimes(1);
  expect(referencesStore.loadFieldDefinitions).toHaveBeenCalledTimes(2);
  expect(CompanyAPI.get).toHaveBeenCalledTimes(1);
});

it('auto-expands Meta Ad referral when present, on async arrival, and on chat switch while preserving manual collapse', async () => {
  const chatWithAd = {
    id: 11963,
    display_id: 185,
    meta: {
      sender: { id: 77, name: 'Customer' },
      meta_ad_referral: {
        provider: 'whatsapp',
        headline: 'Dental Implant Promo',
        source_url: 'https://fb.me/implant-ad',
      },
    },
  };

  const wrapper = shallowMount(CrmConversationDealsSidebar, {
    props: { currentChat: chatWithAd },
    global: { mocks: { $t: key => key } },
  });
  await flushPromises();

  const state = wrapper.vm.$.setupState;
  expect(state.metaAdReferralExpanded).toBe(true);

  const toggleButton = wrapper.get(
    '[data-test-id="crm-meta-ad-referral"] button'
  );
  await toggleButton.trigger('click');
  expect(state.metaAdReferralExpanded).toBe(false);

  // Switching to a chat without meta_ad_referral resets expanded state
  await wrapper.setProps({
    currentChat: {
      id: 11964,
      display_id: 186,
      meta: { sender: { id: 78, name: 'Plain customer' } },
    },
  });
  await flushPromises();
  expect(state.metaAdReferralExpanded).toBe(false);

  // Async arrival of meta_ad_referral on the currently open chat auto-expands
  await wrapper.setProps({
    currentChat: {
      id: 11964,
      display_id: 186,
      meta: {
        sender: { id: 78, name: 'Plain customer' },
        meta_ad_referral: {
          provider: 'instagram',
          headline: 'Async Ad',
          source_url: 'https://instagram.com/p/ad',
        },
      },
    },
  });
  await flushPromises();
  expect(state.metaAdReferralExpanded).toBe(true);
});

it('surfaces specific 422 validation errors inline and in alert instead of raw Axios status text', async () => {
  const validationError = new Error('Request failed with status code 422');
  validationError.response = {
    status: 422,
    data: {
      code: 'VALIDATION_ERROR',
      error: 'Currency must be present when amount_minor is set',
      details: {
        currency: ['Currency must be present when amount_minor is set'],
      },
    },
  };
  CrmDealsAPI.update.mockRejectedValueOnce(validationError);

  const wrapper = await mountWithDeals([
    dealFixture({ amountMinor: null, currency: null }),
  ]);
  const state = wrapper.vm.$.setupState;

  await state.saveDeal(state.accordionItems[0]);
  await flushPromises();

  expect(useAlert).toHaveBeenCalledWith(
    'Currency must be present when amount_minor is set'
  );
  const errorNotice = wrapper.find(
    '[data-test="crm-sidebar-deal-validation-error"]'
  );
  expect(errorNotice.exists()).toBe(true);
  expect(errorNotice.attributes('role')).toBe('alert');
  expect(errorNotice.text()).toContain(
    'Currency must be present when amount_minor is set'
  );
  const errorBanner = wrapper
    .findAllComponents(Banner)
    .find(
      banner =>
        banner.attributes('data-test') === 'crm-sidebar-deal-validation-error'
    );
  expect(errorBanner?.exists()).toBe(true);
  expect(errorBanner.props('color')).toBe('ruby');
  const topSectionWithBanner = wrapper.find(
    '.crm-deal-drawer-form .crm-deal-drawer-section'
  );
  expect(topSectionWithBanner.exists()).toBe(true);
  expect(topSectionWithBanner.classes()).toContain(
    'crm-deal-drawer-section--top'
  );

  await errorBanner.find('button').trigger('click');
  await flushPromises();
  expect(
    wrapper.find('[data-test="crm-sidebar-deal-validation-error"]').exists()
  ).toBe(false);
  expect(
    wrapper.find('.crm-deal-drawer-form .crm-deal-drawer-section').classes()
  ).toContain('crm-deal-drawer-section--top');
});

it('includes fallback default currency when building sidebar deal payload with empty currency', async () => {
  const wrapper = await mountWithDeals([
    dealFixture({ amountMinor: null, currency: null }),
  ]);
  const state = wrapper.vm.$.setupState;
  state.forms['deal-1'].amount = 35000;
  state.forms['deal-1'].currency = '';

  expect(state.buildPayload(state.forms['deal-1'])).toMatchObject({
    amount_minor: 3500000,
    currency: 'KZT',
  });
});

it('distinguishes clearing amount to null from explicit 0 in sidebar PATCH payloads', async () => {
  const filledDeal = dealFixture({
    id: 10,
    amountMinor: 50000,
    currency: 'KZT',
    lockVersion: 1,
  });
  const wrapper = await mountWithDeals([filledDeal]);
  const state = wrapper.vm.$.setupState;

  expect(state.forms['deal-10'].amount).toBe(500);

  // Clear amount -> explicit amount_minor: null (not 0)
  state.forms['deal-10'].amount = '';
  CrmDealsAPI.update.mockResolvedValueOnce({
    data: {
      payload: {
        ...filledDeal,
        amount_minor: null,
        lock_version: 2,
      },
    },
  });

  await state.saveDeal(state.accordionItems[0]);

  expect(CrmDealsAPI.update).toHaveBeenCalledWith(
    10,
    expect.objectContaining({
      amount_minor: null,
      lock_version: 1,
    })
  );

  // Null amount -> entering "0" sends explicit amount_minor: 0 and currency
  expect(state.forms['deal-10'].amount).toBe('');
  state.forms['deal-10'].amount = '0';
  state.forms['deal-10'].currency = '';
  CrmDealsAPI.update.mockResolvedValueOnce({
    data: {
      payload: {
        ...filledDeal,
        amount_minor: 0,
        currency: 'KZT',
        lock_version: 3,
      },
    },
  });

  await state.saveDeal(state.accordionItems[0]);

  expect(CrmDealsAPI.update).toHaveBeenLastCalledWith(
    10,
    expect.objectContaining({
      amount_minor: 0,
      currency: 'KZT',
      lock_version: 2,
    })
  );
});

it('uses the fresh lock_version on retry after PATCH succeeds and stage transition returns 422', async () => {
  const original = dealFixture({
    id: 11,
    amountMinor: null,
    currency: null,
    lockVersion: 1,
    stageId: 100,
  });
  const wrapper = await mountWithDeals([original]);
  const state = wrapper.vm.$.setupState;
  const item = state.accordionItems[0];

  state.forms['deal-11'].amount = 35000;
  state.forms['deal-11'].stageId = 200;

  CrmDealsAPI.update.mockResolvedValueOnce({
    data: {
      payload: {
        ...original,
        amount_minor: 3500000,
        currency: 'KZT',
        lock_version: 2,
        stage_id: 100,
      },
    },
  });
  CrmDealsAPI.transitionStage.mockRejectedValueOnce({
    message: 'Request failed with status code 422',
    response: {
      status: 422,
      data: {
        code: 'DEAL_STAGE_REQUIRES_FIELDS',
        details: {
          missing_fields: [
            { key: 'publication_link', label: 'Ссылка на выход', custom: true },
          ],
        },
        error: 'Заполните обязательные поля этапа: Ссылка на выход.',
      },
    },
  });

  await state.saveDeal(item);
  await flushPromises();

  // Accepted version is updated immediately while draft edits stay intact
  expect(state.deals[0].lockVersion).toBe(2);
  expect(state.forms['deal-11'].stageId).toBe(200);
  expect(state.forms['deal-11'].amount).toBe(35000);

  // User fills the missing field and retries
  state.forms['deal-11'].customAttributes.publication_link =
    'https://example.com';
  CrmDealsAPI.update.mockResolvedValueOnce({
    data: {
      payload: {
        ...original,
        amount_minor: 3500000,
        currency: 'KZT',
        custom_attributes: { publication_link: 'https://example.com' },
        lock_version: 3,
        stage_id: 100,
      },
    },
  });
  CrmDealsAPI.transitionStage.mockResolvedValueOnce({
    data: {
      payload: {
        ...original,
        amount_minor: 3500000,
        currency: 'KZT',
        custom_attributes: { publication_link: 'https://example.com' },
        lock_version: 4,
        stage_id: 200,
      },
    },
  });

  await state.saveDeal(item);

  expect(CrmDealsAPI.update).toHaveBeenNthCalledWith(
    2,
    11,
    expect.objectContaining({
      lock_version: 2,
      custom_attributes: expect.objectContaining({
        publication_link: 'https://example.com',
      }),
    })
  );
  expect(CrmDealsAPI.transitionStage).toHaveBeenNthCalledWith(2, 11, {
    closing_reasons: [],
    lock_version: 3,
    stage_id: 200,
  });
});

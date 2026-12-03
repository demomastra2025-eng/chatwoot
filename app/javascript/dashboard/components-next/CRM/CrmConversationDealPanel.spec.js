import { beforeEach, describe, expect, it, vi } from 'vitest';
import { flushPromises, shallowMount } from '@vue/test-utils';
import { ref } from 'vue';
import CrmConversationDealPanel from './CrmConversationDealPanel.vue';
import CrmDealsAPI from 'dashboard/api/crm/deals';
import { useAlert } from 'dashboard/composables';

const pipelinesRef = ref([
  {
    id: 10,
    name: 'Sales',
    default: true,
    active: true,
    stages: [
      { id: 100, name: 'New', stageType: 'open' },
      { id: 200, name: 'Qualified', stageType: 'open' },
    ],
  },
]);
const dealFieldDefinitionsRef = ref([]);

vi.mock('vue-i18n', () => ({
  useI18n: () => ({ t: key => key }),
}));

vi.mock('vue-router', () => ({
  onBeforeRouteLeave: vi.fn(),
  useRoute: () => ({ name: 'inbox_conversation', params: {} }),
}));

vi.mock('dashboard/composables', () => ({
  useAlert: vi.fn(),
}));

vi.mock('dashboard/composables/store', () => ({
  useMapGetter: getter => {
    if (getter === 'getCurrentAccountId') return ref(1);
    if (getter === 'getCurrentUser') {
      return ref({
        id: 7,
        accounts: [{ id: 1, permissions: ['administrator'] }],
      });
    }
    if (getter === 'agents/getAgents') return ref([]);
    if (getter === 'teams/getTeams') return ref([]);
    if (getter === 'accounts/isFeatureEnabledonAccount') {
      return ref(() => true);
    }
    return ref(null);
  },
  useStore: () => ({
    dispatch: vi.fn().mockResolvedValue(undefined),
  }),
}));

vi.mock('dashboard/stores/crm/references', () => ({
  useCrmReferencesStore: () => ({
    pipelines: pipelinesRef.value,
    dealFieldDefinitions: dealFieldDefinitionsRef.value,
    loadPipelines: vi.fn().mockResolvedValue(undefined),
    loadFieldDefinitions: vi.fn().mockResolvedValue(undefined),
  }),
}));

vi.mock('dashboard/api/crm/deals', () => ({
  default: {
    get: vi.fn(),
    create: vi.fn(),
    update: vi.fn(),
    transitionStage: vi.fn(),
  },
}));

vi.mock('dashboard/api/contacts', () => ({
  default: {
    get: vi.fn().mockResolvedValue({ data: { payload: [] } }),
    search: vi.fn().mockResolvedValue({ data: { payload: [] } }),
    show: vi.fn().mockResolvedValue({ data: { payload: {} } }),
  },
}));

vi.mock('dashboard/api/companies', () => ({
  default: {
    get: vi.fn().mockResolvedValue({ data: { payload: [] } }),
    search: vi.fn().mockResolvedValue({ data: { payload: [] } }),
    show: vi.fn().mockResolvedValue({ data: { payload: {} } }),
    create: vi.fn(),
  },
}));

const mountPanel = async deal => {
  const wrapper = shallowMount(CrmConversationDealPanel, {
    props: {
      modelValue: true,
      currentChat: {
        id: 501,
        meta: { sender: { id: 77, name: 'Test Customer' } },
      },
    },
    global: {
      mocks: { $t: key => key },
    },
  });
  await flushPromises();
  const state = wrapper.vm.$.setupState;
  if (deal) {
    state.populateFormFromDeal(deal);
  }
  return { wrapper, state };
};

describe('CrmConversationDealPanel', () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  it('distinguishes empty amount (null) from explicit 0 when updating a deal', async () => {
    const existingDeal = {
      id: 42,
      title: 'Panel Deal',
      pipelineId: 10,
      stageId: 100,
      amountMinor: 50000,
      currency: 'KZT',
      lockVersion: 1,
      dealContacts: [],
      customAttributes: {},
    };
    const { state } = await mountPanel(existingDeal);

    expect(state.form.amount).toBe(500);

    // Clear amount -> explicit amount_minor: null (not 0)
    state.form.amount = '';
    CrmDealsAPI.update.mockResolvedValueOnce({
      data: {
        payload: {
          ...existingDeal,
          amount_minor: null,
          lock_version: 2,
        },
      },
    });

    await state.saveDeal();

    expect(CrmDealsAPI.update).toHaveBeenCalledWith(
      42,
      expect.objectContaining({
        amount_minor: null,
        lock_version: 1,
      })
    );

    // Null amount -> entering "0" sends explicit amount_minor: 0 + currency
    state.populateFormFromDeal({
      ...existingDeal,
      amountMinor: null,
      currency: null,
      lockVersion: 2,
    });
    expect(state.form.amount).toBe('');

    state.form.amount = '0';
    state.form.currency = '';
    CrmDealsAPI.update.mockResolvedValueOnce({
      data: {
        payload: {
          ...existingDeal,
          amount_minor: 0,
          currency: 'KZT',
          lock_version: 3,
        },
      },
    });

    await state.saveDeal();

    expect(CrmDealsAPI.update).toHaveBeenLastCalledWith(
      42,
      expect.objectContaining({
        amount_minor: 0,
        currency: 'KZT',
        lock_version: 2,
      })
    );
  });

  it('uses fresh lock_version on retry after PATCH succeeds and stage transition returns 422', async () => {
    const existingDeal = {
      id: 43,
      title: 'Stage Panel Deal',
      pipelineId: 10,
      stageId: 100,
      amountMinor: null,
      currency: null,
      lockVersion: 1,
      dealContacts: [],
      customAttributes: {},
    };
    const { state } = await mountPanel(existingDeal);

    state.form.amount = 35000;
    state.form.stageId = 200;

    CrmDealsAPI.update.mockResolvedValueOnce({
      data: {
        payload: {
          ...existingDeal,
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
              {
                key: 'publication_link',
                label: 'Ссылка на выход',
                custom: true,
              },
            ],
          },
          error: 'Заполните обязательные поля этапа: Ссылка на выход.',
        },
      },
    });

    await state.saveDeal();

    // Accepted version updated immediately while unsaved edits remain in form
    expect(state.selectedDeal.lockVersion).toBe(2);
    expect(state.form.stageId).toBe(200);
    expect(state.form.amount).toBe(35000);
    expect(useAlert).toHaveBeenCalledWith(
      'Заполните обязательные поля этапа: Ссылка на выход.'
    );

    // User fills missing field and retries -> uses lock_version: 2
    state.form.customAttributes.publication_link = 'https://example.com';
    CrmDealsAPI.update.mockResolvedValueOnce({
      data: {
        payload: {
          ...existingDeal,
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
          ...existingDeal,
          amount_minor: 3500000,
          currency: 'KZT',
          custom_attributes: { publication_link: 'https://example.com' },
          lock_version: 4,
          stage_id: 200,
        },
      },
    });

    await state.saveDeal();

    expect(CrmDealsAPI.update).toHaveBeenNthCalledWith(
      2,
      43,
      expect.objectContaining({
        lock_version: 2,
        custom_attributes: expect.objectContaining({
          publication_link: 'https://example.com',
        }),
      })
    );
    expect(CrmDealsAPI.transitionStage).toHaveBeenNthCalledWith(2, 43, {
      lock_version: 3,
      stage_id: 200,
    });
  });
});

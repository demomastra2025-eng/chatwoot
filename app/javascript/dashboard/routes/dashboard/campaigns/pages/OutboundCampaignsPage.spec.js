import { shallowMount } from '@vue/test-utils';
import { reactive, ref } from 'vue';
import { describe, expect, it, vi, beforeEach } from 'vitest';

import OutboundCampaignsPage from './OutboundCampaignsPage.vue';

const route = reactive({ query: {} });
const dispatchMock = vi.fn(() => Promise.resolve());

vi.mock('vue-router', () => ({
  useRoute: () => route,
  useRouter: () => ({ replace: vi.fn() }),
}));

vi.mock('vue-i18n', () => ({
  useI18n: () => ({
    t: (key, params) => (params ? `${key}:${JSON.stringify(params)}` : key),
  }),
}));

vi.mock('dashboard/composables/usePolicy', () => ({
  usePolicy: () => ({ checkPermissions: () => true }),
}));

vi.mock('dashboard/composables', () => ({
  useAlert: vi.fn(),
}));

vi.mock('dashboard/api/campaigns', () => ({ default: {} }));
vi.mock('dashboard/api/touches', () => ({
  default: {
    get: vi.fn(() => Promise.resolve({ data: { payload: [], meta: {} } })),
  },
}));

vi.mock('dashboard/composables/store', () => ({
  useStore: () => ({ dispatch: dispatchMock }),
  useStoreGetters: () => ({
    'campaigns/getOutboundCampaigns': ref([]),
  }),
  useMapGetter: key => {
    if (key === 'campaigns/getUIFlags') return ref({ isFetching: false });
    return ref(null);
  },
}));

const mountPage = mode =>
  shallowMount(OutboundCampaignsPage, {
    props: { mode },
    global: {
      mocks: { $t: key => key },
      stubs: {
        OutboundWorkspaceLayout: {
          props: ['title', 'description'],
          template:
            '<section data-test="layout" :data-title="title" :data-description="description || \'\'"><div data-test="meta"><slot name="meta" /></div><slot name="actions" /><slot /></section>',
        },
        Button: true,
        Spinner: true,
        CampaignList: true,
        OutboundCampaignEmptyState: true,
        OutboundCampaignDialog: true,
        ConfirmDeleteCampaignDialog: true,
        CampaignAnalyticsDialog: true,
        ConfirmDeleteTouchDialog: true,
        TouchEmptyState: true,
        TouchEditorDrawer: true,
        TouchAnalyticsDialog: true,
        TouchList: true,
        PaginationFooter: true,
      },
    },
  });

describe('OutboundCampaignsPage.vue', () => {
  beforeEach(() => {
    dispatchMock.mockClear();
  });

  it('renders clean bare title without count or subtitle description in mass broadcasts mode', () => {
    const wrapper = mountPage('mass');
    const layout = wrapper.get('[data-test="layout"]');

    expect(layout.attributes('data-title')).toBe('SIDEBAR.MASS_BROADCASTS');
    expect(layout.attributes('data-description')).toBe('');
    expect(wrapper.get('[data-test="meta"]').text().trim()).toBe('');
  });

  it('keeps description and count meta in touches mode', () => {
    const wrapper = mountPage('touches');
    const layout = wrapper.get('[data-test="layout"]');

    expect(layout.attributes('data-title')).toBe('SIDEBAR.TOUCHES');
    expect(layout.attributes('data-description')).toBe(
      'OUTBOUND_WORKSPACE.TOUCHES.DESCRIPTION'
    );
    expect(wrapper.get('[data-test="meta"]').text()).toContain(
      'OUTBOUND_WORKSPACE.TOUCHES.COUNT'
    );
  });
});

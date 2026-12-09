import { shallowMount } from '@vue/test-utils';
import { reactive, ref } from 'vue';

import OutboundTemplatesPage from './OutboundTemplatesPage.vue';

const route = reactive({ name: 'outbound_templates_index', query: {} });
const inboxes = ref([]);

vi.mock('vue-router', () => ({
  useRoute: () => route,
}));

// The embedded pages pull in the whole router; only their placement matters.
vi.mock('../../settings/canned/Index.vue', () => ({
  default: {
    name: 'CannedHome',
    props: ['title'],
    template: '<div data-test="canned-home" :data-title="title" />',
    methods: { openAddPopup: () => {} },
  },
}));

vi.mock('../../settings/inbox/settingsPage/WhatsAppTemplatesPage.vue', () => ({
  default: {
    name: 'WhatsAppTemplatesPage',
    props: ['inbox', 'title', 'inboxOptions', 'selectedInboxId'],
    template: '<div data-test="whatsapp-templates" :data-title="title" />',
  },
}));

vi.mock('../../settings/inbox/settingsPage/WhatsAppFlowsPage.vue', () => ({
  default: {
    name: 'WhatsAppFlowsPage',
    template: '<div data-test="whatsapp-flows" />',
  },
}));

vi.mock(
  'dashboard/components-next/Outbound/OutboundWorkspaceLayout.vue',
  () => ({
    default: {
      name: 'OutboundWorkspaceLayout',
      props: ['title', 'description'],
      template:
        '<section :data-title="title" :data-description="description"><slot name="meta" /><slot name="actions" /><slot name="tabs" /><slot /></section>',
    },
  })
);

vi.mock('vue-i18n', () => ({
  useI18n: () => ({
    t: (key, params) => (params ? `${key}:${JSON.stringify(params)}` : key),
  }),
}));

vi.mock('dashboard/composables/store', () => ({
  useMapGetter: key => {
    if (key === 'inboxes/getOutboundCampaignInboxes') return inboxes;
    return ref(null);
  },
}));

const mountComponent = () =>
  shallowMount(OutboundTemplatesPage, {
    global: {
      mocks: { $t: key => key },
      stubs: {
        DsPageHeader: {
          props: ['title'],
          template: '<header data-test="ds-page-header" :data-title="title" />',
        },
        OutboundWorkspaceLayout: {
          props: ['title', 'description'],
          template:
            '<section :data-title="title" :data-description="description"><slot name="meta" /><slot name="actions" /><slot name="tabs" /><slot /></section>',
        },
        CannedHome: {
          props: ['title'],
          template: '<div data-test="canned-home" :data-title="title" />',
          methods: { openAddPopup: () => {} },
        },
        WhatsAppTemplatesPage: {
          props: ['inbox', 'title', 'inboxOptions', 'selectedInboxId'],
          template:
            '<div data-test="whatsapp-templates" :data-title="title" />',
        },
        WhatsAppFlowsPage: true,
        ComboBox: true,
        Button: true,
      },
    },
  });

describe('OutboundTemplatesPage', () => {
  beforeEach(() => {
    route.name = 'outbound_templates_index';
    route.query = {};
    inboxes.value = [];
  });

  it('renders full-bleed quick replies on the templates route without top tabs', () => {
    const wrapper = mountComponent();
    const canned = wrapper.get('[data-test="canned-home"]');

    expect(canned.attributes('data-title')).toBe(
      'OUTBOUND_WORKSPACE.TEMPLATES.FREE_TEXT.TITLE'
    );
    expect(wrapper.findComponent({ name: 'TabBar' }).exists()).toBe(false);
  });

  it('shows WhatsApp templates empty state on the WhatsApp route when no inbox exists', () => {
    route.name = 'outbound_whatsapp_templates_index';
    const wrapper = mountComponent();

    expect(
      wrapper.get('[data-test="ds-page-header"]').attributes('data-title')
    ).toBe('OUTBOUND_WORKSPACE.TEMPLATES.WHATSAPP.TITLE');
    expect(wrapper.find('[data-test="canned-home"]').exists()).toBe(false);
    expect(wrapper.text()).toContain(
      'OUTBOUND_WORKSPACE.TEMPLATES.WHATSAPP.EMPTY_TITLE'
    );
  });

  it('renders full-bleed WhatsAppTemplatesPage when a WhatsApp inbox exists', () => {
    route.name = 'outbound_whatsapp_templates_index';
    inboxes.value = [
      { id: 12, name: 'WA Main', channel_type: 'Channel::Whatsapp' },
    ];
    const wrapper = mountComponent();
    const page = wrapper.get('[data-test="whatsapp-templates"]');

    expect(page.attributes('data-title')).toBe(
      'OUTBOUND_WORKSPACE.TEMPLATES.WHATSAPP.TITLE'
    );
  });

  it('shows WhatsApp Flows on the WhatsApp Flows route', () => {
    route.name = 'outbound_whatsapp_flows_index';
    const wrapper = mountComponent();

    expect(wrapper.get('section').attributes('data-title')).toBe(
      'OUTBOUND_WORKSPACE.TEMPLATES.WHATSAPP_FLOWS.TITLE'
    );
    expect(wrapper.find('[data-test="canned-home"]').exists()).toBe(false);
    expect(wrapper.text()).toContain(
      'OUTBOUND_WORKSPACE.TEMPLATES.WHATSAPP_FLOWS.EMPTY_TITLE'
    );
  });
});

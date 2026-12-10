import { flushPromises, mount } from '@vue/test-utils';
import { createPinia, setActivePinia } from 'pinia';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { reactive } from 'vue';
import {
  createMemoryHistory,
  createRouter,
  isNavigationFailure,
  NavigationFailureType,
  routeLocationKey,
  routerKey,
} from 'vue-router';

import campaignsRoutes from 'dashboard/routes/dashboard/campaigns/campaigns.routes';
import dashboardRoutes from 'dashboard/routes/dashboard/dashboard.routes';
import enIntegrations from 'dashboard/i18n/locale/en/integrations.json';
import enSettings from 'dashboard/i18n/locale/en/settings.json';
import Sidebar from './Sidebar.vue';
import SidebarGroup from './SidebarGroup.vue';
import SidebarGroupHeader from './SidebarGroupHeader.vue';
import SidebarSecondaryColumn from './SidebarSecondaryColumn.vue';

const ACCOUNT_ID = 1;

const mocks = vi.hoisted(() => ({
  disabledFeatures: new Set(['captain_custom_tools', 'captain_mcp_servers']),
  user: null,
  accountSettings: {},
  sidebarUnreadCounts: {},
  labels: [],
  teams: [],
  knownRoutes: new Map(),
  crmStore: {
    pipelines: [],
    ui: { isLoadingPipelines: false },
    loadPipelines: () => Promise.resolve(),
  },
}));

// Outbound routes keep their real paths and access meta, so the secondary
// column decides visibility exactly like the app. Other routes only need a
// stable path per name and params.
const fakePath = (name, params = {}) => {
  const known = mocks.knownRoutes.get(name);
  if (known) return known.path;

  const { accountId, ...otherParams } = params;
  const suffix = Object.values(otherParams).map(String).join('/');
  return `/app/accounts/${accountId ?? ACCOUNT_ID}/${name}${suffix ? `/${suffix}` : ''}`;
};

const router = {
  resolve: to => ({
    href: typeof to === 'string' ? to : fakePath(to?.name, to?.params),
    path: fakePath(to?.name, to?.params),
    meta: mocks.knownRoutes.get(to?.name)?.meta || {},
  }),
  getRoutes: () => [],
  push: vi.fn(),
  replace: vi.fn(),
};

vi.mock('dashboard/stores/crm/references', () => ({
  useCrmReferencesStore: () => mocks.crmStore,
}));

vi.mock('./useSidebarKeyboardShortcuts', () => ({
  useSidebarKeyboardShortcuts: () => {},
}));

vi.mock('dashboard/composables/utils/useKbd', () => ({
  useKbd: () => ({ value: 'Ctrl K' }),
}));

vi.mock('./SidebarProfileMenu.vue', () => ({
  default: { name: 'SidebarProfileMenu', template: '<div />' },
}));
vi.mock('./SidebarAccountSwitcher.vue', () => ({
  default: { name: 'SidebarAccountSwitcher', template: '<div />' },
}));
vi.mock('./SidebarChangelogCard.vue', () => ({
  default: { name: 'SidebarChangelogCard', template: '<div />' },
}));
vi.mock('./SidebarChangelogButton.vue', () => ({
  default: { name: 'SidebarChangelogButton', template: '<div />' },
}));
vi.mock(
  'dashboard/components-next/NewConversation/ComposeConversation.vue',
  () => ({
    default: {
      name: 'ComposeConversation',
      template: '<div />',
      methods: { toggle: () => {} },
    },
  })
);
vi.mock('dashboard/routes/dashboard/settings/labels/AddLabel.vue', () => ({
  default: { name: 'AddLabel', template: '<div />' },
}));

campaignsRoutes.routes.forEach(parentRoute => {
  (parentRoute.children || []).forEach(childRoute => {
    if (!childRoute.name) return;

    mocks.knownRoutes.set(childRoute.name, {
      path: `${parentRoute.path}/${childRoute.path}`
        .replace(':accountId', String(ACCOUNT_ID))
        .replace(/\/$/, ''),
      meta: childRoute.meta || {},
    });
  });
});

const ADMINISTRATOR = ['administrator'];
const AGENT = ['agent'];
const CRM_SETTINGS_ROLE = [
  'custom_role',
  'conversation_manage',
  'crm_settings_view',
];

const buildStore = () => ({
  getters: {
    getCurrentAccountId: ACCOUNT_ID,
    getCurrentUser: mocks.user,
    'accounts/isFeatureEnabledonAccount': (_id, flag) =>
      !mocks.disabledFeatures.has(flag),
    'accounts/getAccount': () => ({
      id: ACCOUNT_ID,
      settings: mocks.accountSettings,
    }),
    'globalConfig/isOnChatwootCloud': false,
    'globalConfig/isACustomBrandedInstance': false,
    'inboxes/getInboxes': [],
    'labels/getLabelsOnSidebar': mocks.labels,
    'teams/getMyTeams': mocks.teams,
    'customViews/getContactCustomViews': [],
    'customViews/getConversationCustomViews': [],
    getConversationSidebarUnreadCounts: mocks.sidebarUnreadCounts,
    'conversationStats/getStats': {},
    getSelectedChat: null,
    getUISettings: {},
    'notifications/getUnreadCount': 0,
  },
  dispatch: vi.fn(() => Promise.resolve()),
});

// Installs the fake store the way Vuex does, for `useStore` from vuex and for
// `$store` in `dashboard/composables/store`.
const storePlugin = store => ({
  install(app) {
    app.provide('store', store);
    app.config.globalProperties.$store = store;
  },
});

const mountSidebar = async ({
  permissions,
  routeName,
  routeParams = {},
  routeQuery = {},
  routePath = null,
  platform = false,
  enabledFeatures = [],
  disabledFeatures = [],
  companies = true,
  isMobileSidebarOpen = false,
  navigationRouter = null,
}) => {
  mocks.disabledFeatures = new Set([
    ...['captain_custom_tools', 'captain_mcp_servers'].filter(
      flag => !enabledFeatures.includes(flag)
    ),
    ...disabledFeatures,
  ]);
  if (!companies) mocks.disabledFeatures.add('companies');
  mocks.user = {
    id: 7,
    name: 'Employee',
    captain_platform_access: platform,
    accounts: [{ id: ACCOUNT_ID, permissions }],
  };
  const mergedParams = { accountId: String(ACCOUNT_ID), ...routeParams };
  const path = routePath || fakePath(routeName, mergedParams);
  const route = reactive({
    name: routeName,
    path,
    fullPath: path,
    params: mergedParams,
    query: routeQuery,
  });
  const store = buildStore();

  const wrapper = mount(Sidebar, {
    props: { isMobileSidebarOpen },
    global: {
      plugins: navigationRouter
        ? [storePlugin(store), navigationRouter]
        : [storePlugin(store)],
      provide: navigationRouter
        ? {}
        : { [routeLocationKey]: route, [routerKey]: router },
      stubs: {
        teleport: true,
        RouterLink: navigationRouter
          ? false
          : {
              name: 'RouterLink',
              props: ['to'],
              methods: { href: to => router.resolve(to).href },
              template: '<a :href="href(to)" @click.prevent><slot /></a>',
            },
        SidebarGroupLeaf: {
          name: 'SidebarGroupLeaf',
          props: ['name', 'label', 'active'],
          template:
            '<li data-test="sidebar-leaf" :data-name="name" :data-active="active ? \'true\' : \'false\'">{{ label }}</li>',
        },
        SidebarSubGroup: true,
        SidebarAssigneeTabs: true,
        // Covered by Sidebar.notifications.spec.js.
        SidebarNotificationBell: true,

        SidebarPhoneToggle: true,
        NotificationPanel: true,
      },
    },
  });
  await flushPromises();
  return wrapper;
};

const sidebarGroup = (wrapper, name) =>
  wrapper
    .findAllComponents(SidebarGroup)
    .find(group => group.props('name') === name);

const groupNames = wrapper =>
  wrapper.findAllComponents(SidebarGroup).map(group => group.props('name'));

const navigationChildNames = group =>
  (group.props('children') || [])
    .filter(child => child.type !== 'section')
    .map(child => child.name);

const sectionNames = group =>
  (group.props('children') || [])
    .filter(child => child.type === 'section')
    .map(child => child.name);

const secondaryColumn = wrapper =>
  wrapper.findComponent(SidebarSecondaryColumn);

const renderedLeaves = wrapper =>
  secondaryColumn(wrapper)
    .findAll('[data-test="sidebar-leaf"]')
    .map(leaf => ({
      name: leaf.attributes('data-name'),
      active: leaf.attributes('data-active') === 'true',
    }));

describe('Sidebar', () => {
  it('groups companies under Clients and highlights company details', async () => {
    const wrapper = await mountSidebar({
      permissions: ['administrator'],
      routeName: 'companies_dashboard_show',
    });
    const group = sidebarGroup(wrapper, 'Contacts');
    expect(group.props('label')).toBe('Lists');
    expect(group.props('activeOn')).toContain('companies_dashboard_show');
    expect(navigationChildNames(group)).toContain('Companies');
    expect(
      wrapper
        .findAllComponents(SidebarGroup)
        .some(item => item.props('name') === 'Companies')
    ).toBe(false);
  });

  it('shows Lists items in flat order as uniform items without icons', async () => {
    const wrapper = await mountSidebar({
      permissions: ['administrator'],
      routeName: 'contacts_dashboard_index',
    });
    const items = sidebarGroup(wrapper, 'Contacts')
      .props('children')
      .filter(child =>
        [
          'Companies',
          'All Contacts',
          'Catalog Products',
          'Catalog Services',
          'Duplicates',
        ].includes(child.name)
      );
    expect(items.map(item => item.name)).toEqual([
      'Companies',
      'All Contacts',
      'Catalog Products',
      'Catalog Services',
      'Duplicates',
    ]);
    expect(items.map(item => item.label)).toEqual([
      'Organizations',
      'Contacts',
      'Products',
      'Services',
      'Duplicates',
    ]);
    items.forEach(item => expect(item.icon).toBeFalsy());
  });

  it('keeps Contacts when companies and settings access are disabled', async () => {
    const wrapper = await mountSidebar({
      permissions: ['contact_manage'],
      routeName: 'contacts_dashboard_index',
      companies: false,
    });
    const group = sidebarGroup(wrapper, 'Contacts');
    expect(group.props('label')).toBe('Contacts');
    expect(navigationChildNames(group)).not.toContain('Companies');
    expect(navigationChildNames(group)).not.toContain('Catalog Products');
    expect(navigationChildNames(group)).not.toContain('Catalog Services');
    expect(navigationChildNames(group)).not.toContain('Catalog');
  });

  it('gives report managers only template expenses in Settings on self hosted installations', async () => {
    const wrapper = await mountSidebar({
      permissions: ['custom_role', 'report_manage'],
      routeName: 'billing_whatsapp_reports',
    });
    const group = sidebarGroup(wrapper, 'Settings');
    expect(navigationChildNames(group)).toEqual(['Settings Billing']);
    expect(group.props('defaultChildName')).toBe('Settings Billing');
    expect(
      group.props('children').find(c => c.name === 'Settings Billing').to.name
    ).toBe('billing_whatsapp_reports');
    expect(renderedLeaves(wrapper)).toContainEqual({
      name: 'Settings Billing',
      active: true,
    });
    wrapper.unmount();
  });

  beforeEach(() => {
    // The rail footer reads the phone widget store (notifications track).
    setActivePinia(createPinia());
    mocks.accountSettings = {};
    mocks.sidebarUnreadCounts = {};
    mocks.labels = [];
    mocks.teams = [];
    mocks.crmStore.pipelines = [];
  });

  const conversationChild = (wrapper, name) =>
    sidebarGroup(wrapper, 'Conversation')
      .props('children')
      .find(child => child.name === name);

  describe('icons', () => {
    it('uses the expected icons for deals and navigation visibility settings', async () => {
      const wrapper = await mountSidebar({
        permissions: ADMINISTRATOR,
        routeName: 'general_settings_index',
      });
      const settingsChild = name =>
        sidebarGroup(wrapper, 'Settings')
          .props('children')
          .find(child => child.name === name);

      expect(sidebarGroup(wrapper, 'CRM').props('icon')).toBe(
        'i-lucide-briefcase-business'
      );
      expect(settingsChild('Navigation')).toBeUndefined();
      expect(settingsChild('Working Hours')).toBeUndefined();
      expect(settingsChild('Conversation Navigation').icon).toBe(
        'i-lucide-panel-left'
      );
    });
  });

  describe('Catalog (Products & Services) inside Lists and Scheduling groups', () => {
    it('places Products and Services directly in the flat Lists section without a Catalog subgroup wrapper', async () => {
      const wrapper = await mountSidebar({
        permissions: ADMINISTRATOR,
        routeName: 'catalog_products',
      });
      const scheduling = sidebarGroup(wrapper, 'Scheduling');
      const lists = sidebarGroup(wrapper, 'Contacts');
      const children = lists.props('children');
      const products = children.find(
        child => child.name === 'Catalog Products'
      );
      const services = children.find(
        child => child.name === 'Catalog Services'
      );

      expect(sidebarGroup(wrapper, 'Catalog')).toBeUndefined();
      expect(children.find(child => child.name === 'Catalog')).toBeUndefined();
      expect(lists.props('icon')).toBe('i-lucide-database');
      expect(navigationChildNames(scheduling)).not.toContain(
        'Scheduling Services'
      );
      expect(navigationChildNames(lists).slice(0, 5)).toEqual([
        'Companies',
        'All Contacts',
        'Catalog Products',
        'Catalog Services',
        'Duplicates',
      ]);
      expect(products).toMatchObject({
        name: 'Catalog Products',
        visibilityKey: 'Catalog:Products',
        label: enSettings.SIDEBAR.CATALOG_PRODUCTS,
        to: { name: 'catalog_products' },
        activeOn: ['catalog_products'],
      });
      expect(services).toMatchObject({
        name: 'Catalog Services',
        visibilityKey: 'Catalog:Services',
        label: enSettings.SIDEBAR.CATALOG_SERVICES,
        to: { name: 'catalog_services' },
        activeOn: ['catalog_services', 'scheduling_services'],
      });
      expect(products.icon).toBeFalsy();
      expect(services.icon).toBeFalsy();
      expect(secondaryColumn(wrapper).props('label')).toBe(
        enSettings.SIDEBAR.CLIENTS
      );
      expect(secondaryColumn(wrapper).props('activeChildNames')).toEqual([
        'Catalog Products',
      ]);
    });

    it('ignores Catalog in dashboard_sidebar_hidden_items and gates Products and Services strictly via the catalog feature flag', async () => {
      mocks.accountSettings = {
        dashboard_sidebar_hidden_items: ['Catalog', 'Reports', 'Captain'],
        dashboard_sidebar_hidden_items_version: 21,
      };
      const enabledWrapper = await mountSidebar({
        permissions: ADMINISTRATOR,
        routeName: 'contacts_dashboard_index',
      });
      const enabledLists = sidebarGroup(enabledWrapper, 'Contacts');
      expect(navigationChildNames(enabledLists)).toContain('Catalog Products');
      expect(navigationChildNames(enabledLists)).toContain('Catalog Services');
      expect(sidebarGroup(enabledWrapper, 'Reports')).toBeDefined();
      expect(sidebarGroup(enabledWrapper, 'Captain')).toBeDefined();

      const disabledWrapper = await mountSidebar({
        permissions: ADMINISTRATOR,
        routeName: 'contacts_dashboard_index',
        disabledFeatures: ['catalog'],
      });
      const disabledLists = sidebarGroup(disabledWrapper, 'Contacts');
      expect(navigationChildNames(disabledLists)).toContain('Companies');
      expect(navigationChildNames(disabledLists)).toContain('All Contacts');
      expect(navigationChildNames(disabledLists)).toContain('Duplicates');
      expect(navigationChildNames(disabledLists)).not.toContain(
        'Catalog Products'
      );
      expect(navigationChildNames(disabledLists)).not.toContain(
        'Catalog Services'
      );
    });

    it('gates primary sidebar sections strictly via SuperAdmin account feature flags', async () => {
      const wrapper = await mountSidebar({
        permissions: ADMINISTRATOR,
        routeName: 'contacts_dashboard_index',
        companies: false,
        disabledFeatures: [
          'captain_integration',
          'campaigns',
          'reports',
          'crm_deals',
          'crm_tasks',
          'scheduling',
          'companies',
          'catalog',
        ],
      });

      expect(sidebarGroup(wrapper, 'Captain')).toBeUndefined();
      expect(sidebarGroup(wrapper, 'Mass broadcasts')).toBeUndefined();
      expect(sidebarGroup(wrapper, 'Reports')).toBeUndefined();
      expect(sidebarGroup(wrapper, 'CRM')).toBeUndefined();
      expect(sidebarGroup(wrapper, 'CRM Tasks')).toBeUndefined();
      expect(sidebarGroup(wrapper, 'Scheduling')).toBeUndefined();
      const contacts = sidebarGroup(wrapper, 'Contacts');
      expect(navigationChildNames(contacts)).not.toContain('Companies');
      expect(navigationChildNames(contacts)).not.toContain('Catalog Products');
      expect(navigationChildNames(contacts)).not.toContain('Catalog Services');
      expect(wrapper.find('.i-lucide-search').exists()).toBe(false);
    });

    it('highlights Services inside Lists on both catalog_services and legacy scheduling_services routes', async () => {
      const wrapper = await mountSidebar({
        permissions: ADMINISTRATOR,
        routeName: 'scheduling_services',
      });

      expect(secondaryColumn(wrapper).props('label')).toBe(
        enSettings.SIDEBAR.CLIENTS
      );
      expect(secondaryColumn(wrapper).props('activeChildNames')).toEqual([
        'Catalog Services',
      ]);
    });

    it('shows Contact tags contextually only on Contacts views and hides them on Companies, Duplicates, and Catalog', async () => {
      mocks.labels = [{ id: 1, title: 'vip', color: '#ff0000' }];

      const contactsWrapper = await mountSidebar({
        permissions: ADMINISTRATOR,
        routeName: 'contacts_dashboard_index',
      });
      const contactsTagged = sidebarGroup(contactsWrapper, 'Contacts')
        .props('children')
        .find(child => child.name === 'Tagged With');
      expect(contactsTagged?.label).toBe(enSettings.SIDEBAR.TAGGED_WITH);
      contactsWrapper.unmount();

      const hiddenRoutes = [
        'companies_dashboard_index',
        'contacts_dashboard_duplicates',
        'catalog_products',
        'catalog_services',
      ];
      await Promise.all(
        hiddenRoutes.map(async routeName => {
          const wrapper = await mountSidebar({
            permissions: ADMINISTRATOR,
            routeName,
          });
          const tagged = sidebarGroup(wrapper, 'Contacts')
            .props('children')
            .find(child => child.name === 'Tagged With');
          expect(tagged).toBeUndefined();
          wrapper.unmount();
        })
      );
    });

    it('replaces the 4 legacy Scheduling nav items with a direct rail link to scheduling_calendar active across scheduling routes', async () => {
      const wrapper = await mountSidebar({
        permissions: ADMINISTRATOR,
        routeName: 'scheduling_calendar',
      });
      const scheduling = sidebarGroup(wrapper, 'Scheduling');

      expect(scheduling.props('to')).toMatchObject({
        name: 'scheduling_calendar',
      });
      expect(scheduling.props('children')).toBeUndefined();
      expect(scheduling.vm.isActive).toBe(true);
      expect(secondaryColumn(wrapper).exists()).toBe(false);
    });

    it('hides the secondary sidebar column on a dedicated appointment page while keeping the Scheduling rail icon active', async () => {
      const wrapper = await mountSidebar({
        permissions: ADMINISTRATOR,
        routeName: 'scheduling_appointment_show',
      });
      const scheduling = sidebarGroup(wrapper, 'Scheduling');

      expect(scheduling.vm.isActive).toBe(true);
      expect(secondaryColumn(wrapper).exists()).toBe(false);
    });
  });

  describe('CRM group', () => {
    it('keeps the deals item highlighted on a deal page', async () => {
      const wrapper = await mountSidebar({
        permissions: ADMINISTRATOR,
        routeName: 'crm_deal_show',
      });
      const crm = sidebarGroup(wrapper, 'CRM');

      expect(crm.props('activeOn')).toContain('crm_deal_show');
      expect(crm.vm.isActive).toBe(true);
    });

    it('does not highlight the deals item on other pages', async () => {
      const wrapper = await mountSidebar({
        permissions: ADMINISTRATOR,
        routeName: 'contacts_dashboard_index',
      });

      expect(sidebarGroup(wrapper, 'CRM').vm.isActive).toBe(false);
    });
  });

  describe('AI group', () => {
    const ADMIN_AI_ITEMS = ['Agents', 'Knowledge Base', 'Documents'];

    const captainChild = (wrapper, name) =>
      sidebarGroup(wrapper, 'Captain')
        .props('children')
        .find(child => child.name === name);

    it('is labelled «ИИ-агенты» and lists the section pages for administrators', async () => {
      const wrapper = await mountSidebar({
        permissions: ADMINISTRATOR,
        routeName: 'captain_agents_index',
      });
      const captain = sidebarGroup(wrapper, 'Captain');

      expect(captain.props('label')).toBe(enIntegrations.CAPTAIN.NAV.GROUP);
      expect(captain.props('label')).not.toBe('CAPTAIN.NAV.GROUP');
      expect(captain.props('defaultChildName')).toBe('Agents');
      expect(navigationChildNames(captain)).toEqual(ADMIN_AI_ITEMS);
      captain
        .props('children')
        .forEach(child => expect(child.icon).toBeUndefined());
      expect(
        navigationChildNames(sidebarGroup(wrapper, 'Settings'))
      ).not.toContain('Settings Captain');
    });

    it('shows tools only for verified platform access', async () => {
      const platform = await mountSidebar({
        permissions: ADMINISTRATOR,
        routeName: 'captain_agents_index',
        platform: true,
      });
      expect(captainChild(platform, 'Tools')?.to.name).toBe(
        'captain_tools_index'
      );

      const administrator = await mountSidebar({
        permissions: ADMINISTRATOR,
        routeName: 'captain_agents_index',
      });
      expect(captainChild(administrator, 'Tools')).toBeUndefined();
    });

    it('links every item straight to its page', async () => {
      const wrapper = await mountSidebar({
        permissions: ADMINISTRATOR,
        routeName: 'captain_agents_index',
      });

      expect(
        ADMIN_AI_ITEMS.map(name => captainChild(wrapper, name).to.name)
      ).toEqual([
        'captain_agents_index',
        'captain_assistants_responses_index',
        'captain_assistants_documents_index',
      ]);
      expect(captainChild(wrapper, 'AI Settings')).toBeUndefined();
      ADMIN_AI_ITEMS.forEach(name =>
        expect(captainChild(wrapper, name).to.params).not.toHaveProperty(
          'navigationPath'
        )
      );
    });

    it('keeps «Агенты» highlighted on the page of an agent', async () => {
      const wrapper = await mountSidebar({
        permissions: ADMINISTRATOR,
        routeName: 'captain_agent_show',
      });

      expect(renderedLeaves(wrapper).filter(leaf => leaf.active)).toEqual([
        { name: 'Agents', active: true },
      ]);
    });

    it('highlights «Знания» on the pending FAQ page', async () => {
      const wrapper = await mountSidebar({
        permissions: ADMINISTRATOR,
        routeName: 'captain_assistants_responses_pending',
      });

      expect(renderedLeaves(wrapper).filter(leaf => leaf.active)).toEqual([
        { name: 'Knowledge Base', active: true },
      ]);
    });

    it('shows employees only the agents, sandbox, knowledge and the tools', async () => {
      const wrapper = await mountSidebar({
        permissions: AGENT,
        routeName: 'contacts_dashboard_index',
      });

      expect(navigationChildNames(sidebarGroup(wrapper, 'Captain'))).toEqual([
        'Agents',
        'Knowledge Base',
        'Documents',
      ]);
    });
  });

  describe('tags in the sidebar', () => {
    const markerClass = child => child.icon.props.class;

    it('shows tags without counters and with small markers, teams keep badges', async () => {
      mocks.labels = [
        { id: 1, title: 'vip', color: '#ff0000' },
        {
          id: 2,
          title: 'urgent',
          color: '#00ff00',
          marker_type: 'emoji',
          emoji: '🔥',
        },
      ];
      mocks.sidebarUnreadCounts = {
        labels: { vip: 4, urgent: 2 },
        teams: { 5: 3 },
      };
      mocks.teams = [{ id: 5, name: 'Sales' }];
      const wrapper = await mountSidebar({
        permissions: ADMINISTRATOR,
        routeName: 'communication_threads_dashboard',
      });
      const tags = conversationChild(wrapper, 'Labels');

      expect(tags.hideTopSeparator).toBe(true);
      tags.children.forEach(tag => {
        expect(tag.badge).toBeUndefined();
        expect(tag.count).toBeUndefined();
        expect(tag.iconClass).toBeUndefined();
        expect(tag.compactIconGap).toBeUndefined();
      });
      const classes = tags.children.map(markerClass);
      expect(classes).toEqual([
        'size-2.5 rounded-sm',
        'inline-flex size-[14px] items-center justify-center overflow-hidden text-sm leading-none',
      ]);
      expect(conversationChild(wrapper, 'Teams')).toBeUndefined();
      expect(classes.join(' ')).not.toContain('text-xl');
      expect(classes.join(' ')).not.toContain('size-3');
    });

    it('uses the same small markers under Contacts', async () => {
      mocks.labels = [{ id: 1, title: 'vip', color: '#ff0000' }];
      const wrapper = await mountSidebar({
        permissions: ADMINISTRATOR,
        routeName: 'contacts_dashboard_index',
      });
      const taggedWith = sidebarGroup(wrapper, 'Contacts')
        .props('children')
        .find(child => child.name === 'Tagged With');

      expect(taggedWith.children.map(markerClass)).toEqual([
        'size-2.5 rounded-sm',
      ]);
      expect(taggedWith.children[0].badge).toBeUndefined();
    });
  });

  describe('conversation business sections', () => {
    it('shows pipelines as plain labels without counters', async () => {
      mocks.crmStore.pipelines = [
        {
          id: 1,
          name: 'Main pipeline',
          default: true,
          active: true,
          position: 1,
          dialog_deal_count: 12,
          stages: [
            {
              id: 11,
              name: 'New',
              active: true,
              position: 1,
              color: '#f00',
              dialog_deal_count: 0,
            },
            {
              id: 12,
              name: 'Won',
              active: true,
              position: 2,
              dialog_deal_count: 4,
            },
          ],
        },
      ];
      const wrapper = await mountSidebar({
        permissions: ADMINISTRATOR,
        routeName: 'communication_threads_dashboard',
      });
      const pipeline = conversationChild(wrapper, 'Pipeline:1');

      expect(pipeline.label).toBe('Main pipeline');
      expect(pipeline.to).toBeUndefined();
      expect(pipeline.count).toBeUndefined();
      expect(pipeline.active).toBeUndefined();
      expect(pipeline.children.map(stage => stage.name)).toEqual([
        'PipelineStage:1:11',
        'PipelineStage:1:12',
      ]);
      pipeline.children.forEach(stage => {
        expect(stage.count).toBeUndefined();
        expect(stage.badge).toBeUndefined();
      });
      expect(pipeline.children[0].to.query).toMatchObject({
        crm_pipeline_id: 1,
        crm_stage_id: 11,
      });
    });

    it('shows «Записи» as a plain label and no longer counts dialogs per appointment status', async () => {
      mocks.sidebarUnreadCounts = {
        appointment_statuses: { any: 9, scheduled: 3, confirmed: 2 },
      };
      const wrapper = await mountSidebar({
        permissions: ADMINISTRATOR,
        routeName: 'communication_threads_dashboard',
      });
      const appointments = conversationChild(wrapper, 'AppointmentStatuses');

      expect(appointments.to).toBeUndefined();
      expect(appointments.count).toBeUndefined();
      expect(appointments.active).toBeUndefined();
      expect(appointments.children).toHaveLength(5);
      appointments.children.forEach(child => {
        expect(child.count).toBeUndefined();
      });
      expect(appointments.children[0].to.query).toMatchObject({
        appointment_status: 'scheduled',
      });
    });
  });

  describe('for an administrator', () => {
    it('shows exactly five grouped reports', async () => {
      const wrapper = await mountSidebar({
        permissions: ADMINISTRATOR,
        routeName: 'call_reports',
      });
      expect(navigationChildNames(sidebarGroup(wrapper, 'Reports'))).toEqual([
        'Report Overview',
        'Reports Sales',
        'Report Conversation',
        'Reports Agent',
        'Reports Bot',
      ]);
    });

    it('shows the whole sectioned settings hub', async () => {
      const wrapper = await mountSidebar({
        permissions: ADMINISTRATOR,
        routeName: 'general_settings_index',
      });
      const settings = sidebarGroup(wrapper, 'Settings');

      expect(settings.props('defaultChildName')).toBe('Workspace');
      expect(sectionNames(settings)).toEqual([
        'Settings Section Company',
        'Settings Section Conversations',
        'Settings Section Channels',
        'Settings Section Automation',
        'Settings Section Team',
        'Settings Section Data',
      ]);
      // SLA needs a Cloud or Enterprise installation, which this suite is not.
      expect(navigationChildNames(settings)).toEqual([
        'Workspace',
        'Settings Billing',
        'Storage',
        'Conversation Settings',
        'Conversation Navigation',
        'Conversation Closure',
        'Settings Quick Replies',
        'Channels',
        'Settings Telephony',
        'Settings WhatsApp Templates',
        'Settings WhatsApp Flows',
        'Settings Integrations',
        'Settings Automation',
        'Settings Webhooks',
        'Employees',
        'Roles',
        'Policies',
        'Audit Logs',
        'Additional Fields',
        'Tags',
      ]);
      expect(secondaryColumn(wrapper).props('label')).toBe(
        settings.props('label')
      );
      expect(renderedLeaves(wrapper).filter(leaf => leaf.active)).toEqual([
        { name: 'Workspace', active: true },
      ]);
    });

    it('keeps quick replies and WhatsApp templates only in the hub', async () => {
      const wrapper = await mountSidebar({
        permissions: ADMINISTRATOR,
        routeName: 'outbound_whatsapp_templates_index',
      });

      expect(groupNames(wrapper)).not.toContain('Campaigns');
      expect(secondaryColumn(wrapper).props('label')).toBe(
        sidebarGroup(wrapper, 'Settings').props('label')
      );
      expect(renderedLeaves(wrapper).filter(leaf => leaf.active)).toEqual([
        { name: 'Settings WhatsApp Templates', active: true },
      ]);
    });

    it('keeps Settings Telephony active on the standalone autodialer route', async () => {
      const wrapper = await mountSidebar({
        permissions: ADMINISTRATOR,
        routeName: 'settings_telephony_autodialer',
      });

      expect(secondaryColumn(wrapper).props('label')).toBe(
        sidebarGroup(wrapper, 'Settings').props('label')
      );
      expect(renderedLeaves(wrapper).filter(leaf => leaf.active)).toEqual([
        { name: 'Settings Telephony', active: true },
      ]);
    });

    it('shows broadcasts as one top-level item without a secondary column', async () => {
      const wrapper = await mountSidebar({
        permissions: ADMINISTRATOR,
        routeName: 'outbound_broadcasts_index',
      });
      const broadcasts = sidebarGroup(wrapper, 'Mass broadcasts');

      expect(groupNames(wrapper)).not.toContain('Campaigns');
      expect(broadcasts.props('label')).toBe(
        enSettings.SIDEBAR.MASS_BROADCASTS
      );
      expect(broadcasts.props('icon')).toBe('i-lucide-megaphone');
      expect(broadcasts.props('children') || []).toEqual([]);
      expect(broadcasts.props('to')).toMatchObject({
        name: 'outbound_broadcasts_index',
      });
      expect(secondaryColumn(wrapper).exists()).toBe(false);
    });

    it('opens the Вебхуки page on its own route from the settings hub', async () => {
      const wrapper = await mountSidebar({
        permissions: ADMINISTRATOR,
        routeName: 'settings_webhooks',
      });
      const webhooks = sidebarGroup(wrapper, 'Settings')
        .props('children')
        .find(child => child.name === 'Settings Webhooks');

      expect(webhooks.label).toBe(enSettings.SIDEBAR.WEBHOOKS);
      expect(webhooks.to).toMatchObject({ name: 'settings_webhooks' });
      expect(renderedLeaves(wrapper).filter(leaf => leaf.active)).toEqual([
        { name: 'Settings Webhooks', active: true },
      ]);
    });

    it('does not show reminders inside the settings hub', async () => {
      const wrapper = await mountSidebar({
        permissions: ADMINISTRATOR,
      });
      const reminders = sidebarGroup(wrapper, 'Settings')
        .props('children')
        .find(child => child.name === 'Settings Reminders');

      expect(reminders).toBeUndefined();
    });

    it('has no status group in the conversation navigation', async () => {
      // Saved settings that show every list: before version 21 they showed
      // the status group (AI, Открыто, Отложено, Закрыто).
      mocks.accountSettings = {
        dashboard_sidebar_hidden_items: [],
        dashboard_sidebar_hidden_items_version: 20,
      };
      const wrapper = await mountSidebar({
        permissions: ADMINISTRATOR,
        routeName: 'communication_threads_dashboard',
      });

      expect(
        navigationChildNames(sidebarGroup(wrapper, 'Conversation'))
      ).not.toContain('Statuses');
      expect(
        navigationChildNames(sidebarGroup(wrapper, 'Conversation'))
      ).toEqual(
        expect.arrayContaining(['Assignee:all', 'AppointmentStatuses'])
      );
    });

    it('replaces the Contacts gear with the hub', async () => {
      const wrapper = await mountSidebar({
        permissions: ADMINISTRATOR,
        routeName: 'contacts_dashboard_index',
      });
      const contacts = sidebarGroup(wrapper, 'Contacts');

      expect(contacts.props('actionIcon')).toBe('');
      expect(contacts.props('actionTo')).toBe('');
    });
  });

  describe('for an agent', () => {
    it('has no settings hub and no outbound entry', async () => {
      const wrapper = await mountSidebar({
        permissions: AGENT,
        routeName: 'outbound_templates_index',
      });

      expect(groupNames(wrapper)).not.toContain('Settings');
      expect(groupNames(wrapper)).not.toContain('Campaigns');
      expect(groupNames(wrapper)).not.toContain('Mass broadcasts');
    });

    it('opens a template page by its link without an outbound column', async () => {
      const wrapper = await mountSidebar({
        permissions: AGENT,
        routeName: 'outbound_whatsapp_templates_index',
      });

      expect(groupNames(wrapper)).not.toContain('Campaigns');
      expect(secondaryColumn(wrapper).exists()).toBe(false);
    });

    it('keeps the tag settings shortcut next to Contacts', async () => {
      const wrapper = await mountSidebar({
        permissions: AGENT,
        routeName: 'contacts_dashboard_index',
      });
      const contacts = sidebarGroup(wrapper, 'Contacts');

      expect(contacts.props('actionIcon')).toBe('i-lucide-settings-2');
      expect(contacts.props('actionTo')).toMatchObject({ name: 'labels_list' });
    });
  });

  describe('for a custom role with CRM settings access', () => {
    it('shows only the additional fields in the settings hub', async () => {
      const wrapper = await mountSidebar({
        permissions: CRM_SETTINGS_ROLE,
        routeName: 'workspace_additional_fields_settings_index',
      });
      const settings = sidebarGroup(wrapper, 'Settings');

      expect(settings.props('defaultChildName')).toBe('Additional Fields');
      expect(sectionNames(settings)).toEqual(['Settings Section Data']);
      expect(navigationChildNames(settings)).toEqual(['Additional Fields']);
      expect(renderedLeaves(wrapper)).toEqual([
        { name: 'Additional Fields', active: true },
      ]);
    });

    it('has no outbound entry and keeps the Contacts gear', async () => {
      const wrapper = await mountSidebar({
        permissions: CRM_SETTINGS_ROLE,
        routeName: 'outbound_whatsapp_templates_index',
      });

      expect(groupNames(wrapper)).not.toContain('Campaigns');
      expect(groupNames(wrapper)).not.toContain('Mass broadcasts');
      expect(navigationChildNames(sidebarGroup(wrapper, 'Settings'))).toEqual([
        'Additional Fields',
      ]);
      expect(sidebarGroup(wrapper, 'Contacts').props('actionIcon')).toBe(
        'i-lucide-settings-2'
      );
    });

    it('keeps the secondary column aligned with the active route while a collapsed rail navigation is still pending', async () => {
      const wrapper = await mountSidebar({
        permissions: ADMINISTRATOR,
        routeName: 'communication_thread_conversation',
      });

      expect(secondaryColumn(wrapper).props('label')).toBe(
        sidebarGroup(wrapper, 'Conversation').props('label')
      );

      const contactsTrigger = sidebarGroup(wrapper, 'Contacts').find(
        '[title="Lists"]'
      );
      await contactsTrigger.trigger('click');

      // While the route is still communication_thread_conversation, the
      // secondary column stays on Conversation instead of desyncing from the screen.
      expect(secondaryColumn(wrapper).props('label')).toBe(
        sidebarGroup(wrapper, 'Conversation').props('label')
      );
    });

    it('keeps only the active label highlighted on conversations_through_label including bare deep-links without prefix collisions', async () => {
      mocks.labels = [
        { id: 1, title: 'vip', color: '#1f93ff' },
        { id: 2, title: 'vip_2', color: '#ff5733' },
      ];
      try {
        const wrapper = await mountSidebar({
          permissions: ADMINISTRATOR,
          routeName: 'conversations_through_label',
          routeParams: { label: 'vip_2', conversation_id: '42' },
          routePath: `/app/accounts/${ACCOUNT_ID}/label/vip_2/conversations/42`,
          routeQuery: {},
        });

        expect(secondaryColumn(wrapper).props('activeChildNames')).toEqual([
          'vip_2-2',
        ]);
      } finally {
        mocks.labels = [];
      }
    });
  });
});

describe('Mobile sidebar dismissal', () => {
  const originalWidth = window.innerWidth;

  beforeEach(() => {
    window.innerWidth = 390;
    setActivePinia(createPinia());
  });

  afterEach(() => {
    window.innerWidth = originalWidth;
  });

  const accountPath = '/app/accounts/1';
  const mountNavigationSidebar = async path => {
    const page = { template: '<div />' };
    const stubPage = ({ components, children, beforeEnter, ...record }) => ({
      ...record,
      component: record.redirect ? undefined : page,
      children: children?.map(stubPage),
    });
    const navigationRouter = createRouter({
      history: createMemoryHistory(),
      routes: dashboardRoutes.routes.map(stubPage),
    });
    await navigationRouter.push(accountPath + path);
    const wrapper = await mountSidebar({
      permissions: ADMINISTRATOR,
      navigationRouter,
      isMobileSidebarOpen: true,
    });
    return { wrapper, navigationRouter };
  };

  const groupHeader = (wrapper, name) =>
    sidebarGroup(wrapper, name).getComponent(SidebarGroupHeader);

  it('mounts and unmounts with a router stub without afterEach', async () => {
    const wrapper = await mountSidebar({
      permissions: ADMINISTRATOR,
      routeName: 'crm_deals_index',
    });

    expect(() => wrapper.unmount()).not.toThrow();
  });

  it('requests closure after the route changes from Settings to CRM', async () => {
    const { wrapper, navigationRouter } =
      await mountNavigationSidebar('/settings/general');
    await groupHeader(wrapper, 'CRM').trigger('click');
    await flushPromises();

    expect(navigationRouter.currentRoute.value.name).toBe('crm_deals_index');
    expect(wrapper.emitted('closeMobileSidebar')).toEqual([[]]);
    wrapper.unmount();
  });

  it.each([
    ['CRM', '/deals/', 'a'],
    [
      'Conversation',
      '/communication_threads?status=open&assignee_type=all',
      'div',
    ],
  ])(
    'closes the menu on duplicated navigation from %s',
    async (name, path, tag) => {
      const { wrapper, navigationRouter } = await mountNavigationSidebar(path);
      const afterNavigation = vi.fn();
      navigationRouter.afterEach(afterNavigation);
      const header = groupHeader(wrapper, name);

      expect(header.element.tagName.toLowerCase()).toBe(tag);
      await header.get('span.truncate').trigger('click');
      await flushPromises();

      expect(afterNavigation).toHaveBeenCalledTimes(1);
      expect(
        isNavigationFailure(
          afterNavigation.mock.calls[0][2],
          NavigationFailureType.duplicated
        )
      ).toBe(true);
      expect(navigationRouter.currentRoute.value.fullPath).toBe(
        accountPath + path
      );
      expect(wrapper.emitted('closeMobileSidebar')).toEqual([[]]);
      wrapper.unmount();
    }
  );

  it('keeps the menu open when tapping a group toggle without navigation', async () => {
    const { wrapper, navigationRouter } =
      await mountNavigationSidebar('/catalog/products');
    const group = sidebarGroup(wrapper, 'Contacts');
    await group.get('[data-prevent-sidebar-nav]').trigger('click');

    expect(navigationRouter.currentRoute.value.fullPath).toBe(
      accountPath + '/catalog/products'
    );
    expect(wrapper.emitted('closeMobileSidebar')).toBeUndefined();
    wrapper.unmount();
  });

  it.each([false, true])(
    'closes via the passive outside-click listener without cancelling the tap (cancelable: %s)',
    async cancelable => {
      const { wrapper } = await mountNavigationSidebar('/deals');
      const outside = document.body.appendChild(document.createElement('div'));
      const pointer = { bubbles: true, pointerType: 'touch', cancelable };
      const click = new PointerEvent('click', { ...pointer, detail: 1 });
      const preventDefault = vi.spyOn(click, 'preventDefault');

      try {
        outside.dispatchEvent(new PointerEvent('pointerdown', pointer));
        outside.dispatchEvent(click);
        expect(preventDefault).not.toHaveBeenCalled();
        expect(wrapper.emitted('closeMobileSidebar')).toEqual([[]]);
      } finally {
        outside.remove();
        wrapper.unmount();
      }
    }
  );

  it('clears awaiting_reply when generating sidebar assignee tab routes', async () => {
    const { wrapper } = await mountNavigationSidebar(
      '/communication_threads?status=open&assignee_type=all&awaiting_reply=true'
    );
    const items = sidebarGroup(wrapper, 'Conversation')
      .props('children')
      .filter(child => child.name?.startsWith('Assignee:'));
    expect(items.map(item => item.name)).toEqual([
      'Assignee:all',
      'Assignee:me',
      'Assignee:unassigned',
    ]);
    items.forEach(item => {
      expect(item.to?.query?.awaiting_reply).toBeUndefined();
    });
    wrapper.unmount();
  });
});

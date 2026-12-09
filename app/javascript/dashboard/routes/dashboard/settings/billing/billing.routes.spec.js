import billing from './billing.routes';
const state = vi.hoisted(() => ({ permissions: [], cloud: false }));
vi.mock('dashboard/store', () => ({
  default: {
    getters: {
      get getCurrentUser() {
        return { accounts: [{ id: 1, permissions: state.permissions }] };
      },
      get 'globalConfig/isOnChatwootCloud'() {
        return state.cloud;
      },
    },
  },
}));
it.each([
  [false, ['report_manage'], false],
  [true, ['report_manage'], false],
  [false, ['administrator'], false],
  [true, ['administrator'], true],
])(
  'limits billing controls by installation and permissions',
  (cloud, permissions, visible) => {
    state.cloud = cloud;
    state.permissions = permissions;
    const route = billing.routes[0];
    expect(route.props({ params: { accountId: '1' } }).tabs[0].visible).toBe(
      visible
    );
    const expenses = route.children.find(
      r => r.name === 'billing_whatsapp_reports'
    );
    expect(expenses.meta.permissions).toContain('report_manage');
    expect(expenses.meta.installationTypes).toBeUndefined();
    expect(
      route.children.find(r => r.name === 'billing_settings_index').meta
        .permissions
    ).toEqual(['administrator']);
  }
);

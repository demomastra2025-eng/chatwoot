import integrations from './integrations/integrations.routes';
import { platformSettingsGuard } from './platformSettingsGuard';

const state = vi.hoisted(() => ({ user: { type: 'User' } }));
vi.mock('dashboard/store', () => ({
  default: {
    getters: {
      get getCurrentUser() {
        return state.user;
      },
    },
  },
}));

it('redirects every client role away from platform-only settings', () => {
  state.user = { type: 'User', role: 'administrator' };
  expect(platformSettingsGuard({ params: { accountId: '7' } })).toEqual({
    name: 'general_settings_index',
    params: { accountId: '7' },
  });
});

it('keeps platform settings available to a superadministrator', () => {
  state.user = { type: 'SuperAdmin' };
  expect(platformSettingsGuard({ params: { accountId: '7' } })).toBe(true);
});

it.each(['User', 'SuperAdmin'])(
  'guards the actual dashboard apps route for %s',
  type => {
    state.user = { type, role: 'administrator' };
    const route = integrations.routes[0].children.find(
      r => r.name === 'settings_integrations_dashboard_apps'
    );
    expect(route.beforeEnter).toBe(platformSettingsGuard);
    expect(route.beforeEnter({ params: { accountId: '7' } })).toEqual(
      type === 'SuperAdmin'
        ? true
        : { name: 'general_settings_index', params: { accountId: '7' } }
    );
  }
);

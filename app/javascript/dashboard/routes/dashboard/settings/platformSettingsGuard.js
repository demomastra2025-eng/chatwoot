import store from 'dashboard/store';
export const platformSettingsGuard = to =>
  store.getters.getCurrentUser?.type === 'SuperAdmin'
    ? true
    : { name: 'general_settings_index', params: to.params };

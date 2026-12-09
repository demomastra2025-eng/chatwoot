import store from 'dashboard/store';
import { getUserPermissions } from 'dashboard/helper/permissionsHelper';
import { frontendURL } from '../../../../helper/URLHelper';
import { FEATURE_FLAGS } from 'dashboard/featureFlags';
import { INSTALLATION_TYPES } from 'dashboard/constants/installationTypes';
const SettingsWrapper = () => import('../components/SettingsTabsWrapper.vue');
const Index = () => import('./Index.vue');
export default {
  routes: [
    {
      path: frontendURL('accounts/:accountId/settings/billing'),
      meta: {
        permissions: ['administrator', 'report_manage'],
      },
      component: SettingsWrapper,
      props: route => ({
        keepAlive: false,
        tabs: [
          {
            labelKey: 'SIDEBAR.BILLING',
            routeName: 'billing_settings_index',
            visible:
              store.getters['globalConfig/isOnChatwootCloud'] &&
              getUserPermissions(
                store.getters.getCurrentUser,
                route.params.accountId
              ).includes('administrator'),
          },
          {
            labelKey: 'REPORT_GROUPS.TEMPLATE_COSTS',
            routeName: 'billing_whatsapp_reports',
          },
        ],
      }),
      children: [
        {
          path: 'whatsapp',
          name: 'billing_whatsapp_reports',
          component: () => import('../reports/WhatsappReports.vue'),
          meta: {
            permissions: ['administrator', 'report_manage'],
            featureFlag: FEATURE_FLAGS.REPORTS,
          },
        },

        {
          path: '',
          name: 'billing_settings_index',
          component: Index,
          meta: {
            installationTypes: [INSTALLATION_TYPES.CLOUD],
            permissions: ['administrator'],
          },
        },
      ],
    },
  ],
};

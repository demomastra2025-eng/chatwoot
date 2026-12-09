import { frontendURL } from '../../../../helper/URLHelper';
import { FEATURE_FLAGS } from 'dashboard/featureFlags';
import { workspaceSettingsTabs } from '../workspaceSettingsTabs';
import { platformSettingsGuard } from '../platformSettingsGuard';
const Index = () => import('./Index.vue');
const ConversationSettings = () => import('./ConversationSettings.vue');
const SchedulingSettingsPage = () =>
  import('../../scheduling/pages/SchedulingSettingsPage.vue');
const LeadForms = () => import('../leadForms/Index.vue');
const SettingsTabsWrapper = () =>
  import('../components/SettingsTabsWrapper.vue');
const AttributesHome = () => import('../attributes/Index.vue');
const ConversationWorkflow = () => import('../conversationWorkflow/index.vue');
const ConversationVisibilitySettings = () =>
  import('../conversationWorkflow/ConversationVisibilitySettings.vue');
const SLASettings = () => import('../sla/Index.vue');

// Tabs of Settings > Data > Additional fields. The page itself hides tabs the
// current user or account cannot use.
export const WORKSPACE_ADDITIONAL_FIELD_TABS = [
  'contact_attribute',
  'company_attribute',
  'deal',
  'appointment',
];

export const additionalFieldsProps = route => {
  const requestedTab = Array.isArray(route.query?.tab)
    ? route.query.tab[0]
    : route.query?.tab;

  return {
    initialTab: WORKSPACE_ADDITIONAL_FIELD_TABS.includes(requestedTab)
      ? requestedTab
      : WORKSPACE_ADDITIONAL_FIELD_TABS[0],
    tabs: WORKSPACE_ADDITIONAL_FIELD_TABS,
  };
};

const administratorMeta = {
  permissions: ['administrator'],
};

export default {
  routes: [
    {
      path: frontendURL('accounts/:accountId/settings/general'),
      meta: administratorMeta,
      component: SettingsTabsWrapper,
      props: {
        tabs: workspaceSettingsTabs,
        showTabs: false,
      },
      children: [
        {
          path: '',
          name: 'general_settings_index',
          component: Index,
          meta: administratorMeta,
        },
        {
          path: 'working-hours',
          name: 'workspace_working_hours_settings_index',
          redirect: to => ({
            name: 'general_settings_index',
            params: to.params,
          }),
          meta: administratorMeta,
        },
        {
          path: 'navigation',
          name: 'workspace_sidebar_visibility_settings_index',
          redirect: to => ({
            name: 'general_settings_index',
            params: to.params,
          }),
          meta: administratorMeta,
        },
        {
          path: 'conversations',
          name: 'workspace_conversation_settings_index',
          component: ConversationSettings,
          meta: administratorMeta,
        },
        {
          path: 'conversation-navigation',
          name: 'workspace_conversation_visibility_settings_index',
          component: ConversationVisibilitySettings,
          meta: administratorMeta,
        },
        {
          path: 'conversation-closure',
          name: 'workspace_conversation_workflow_settings_index',
          component: ConversationWorkflow,
          meta: administratorMeta,
        },
        {
          path: 'sla',
          name: 'workspace_sla_settings_index',
          component: SLASettings,
          beforeEnter: platformSettingsGuard,
          meta: administratorMeta,
        },
        {
          path: 'additional-fields',
          name: 'workspace_additional_fields_settings_index',
          component: AttributesHome,
          props: additionalFieldsProps,
          meta: {
            permissions: [
              'administrator',
              'crm_settings_view',
              'crm_settings_manage',
            ],
          },
        },
        {
          path: 'lead-forms',
          name: 'lead_forms_index',
          component: LeadForms,
          meta: administratorMeta,
        },
      ],
    },
    {
      path: frontendURL('accounts/:accountId/settings/lead-forms'),
      redirect: to => ({ name: 'lead_forms_index', params: to.params }),
    },
    {
      path: frontendURL('accounts/:accountId/settings/scheduling'),
      name: 'scheduling_settings_index',
      component: SchedulingSettingsPage,
      props: { initialTab: 'settings' },
      meta: {
        permissions: ['administrator'],
        featureFlag: FEATURE_FLAGS.SCHEDULING,
      },
    },
    {
      path: frontendURL('accounts/:accountId/settings/scheduling/fields'),
      name: 'scheduling_fields_settings_index',
      redirect: to => ({
        name: 'workspace_additional_fields_settings_index',
        params: to.params,
        query: { tab: 'appointment' },
      }),
      meta: {
        permissions: ['administrator'],
        featureFlag: FEATURE_FLAGS.SCHEDULING,
      },
    },
  ],
};

import { frontendURL } from '../../../../helper/URLHelper';
import { FEATURE_FLAGS } from '../../../../featureFlags';

const ReportsWrapper = () => import('./components/ReportsWrapper.vue');
const LiveReports = () => import('./LiveReports.vue');
const SalesReports = () => import('./SalesReports.vue');
const Index = () => import('./Index.vue');
const AgentReportsIndex = () => import('./AgentReportsIndex.vue');
const AgentReportsShow = () => import('./AgentReportsShow.vue');
const BotReports = () => import('./BotReports.vue');

const meta = {
  featureFlag: FEATURE_FLAGS.REPORTS,
  permissions: ['administrator', 'report_manage'],
};

const redirectToReport =
  (targetName, extraQuery = {}) =>
  to => ({
    name: targetName,
    params: { accountId: to.params.accountId },
    query: { ...to.query, ...extraQuery },
    hash: to.hash,
  });

export default {
  routes: [
    {
      path: frontendURL('accounts/:accountId/reports'),
      component: ReportsWrapper,
      children: [
        {
          path: '',
          redirect: redirectToReport('account_overview_reports'),
        },
        // 1. Сводка
        {
          path: 'overview',
          name: 'account_overview_reports',
          meta,
          component: LiveReports,
        },
        // 2. Продажи и реклама (единый экран)
        {
          path: 'sales',
          name: 'sales_reports',
          meta,
          component: SalesReports,
        },
        // 3. Обращения и звонки
        {
          path: 'chats/conversations',
          name: 'conversation_reports',
          meta,
          component: Index,
        },
        // 4. Команда
        {
          path: 'agents_overview',
          name: 'agent_reports_index',
          meta,
          component: AgentReportsIndex,
        },
        {
          path: 'agents/:id',
          name: 'agent_reports_show',
          meta,
          component: AgentReportsShow,
        },
        // 5. Польза ИИ
        {
          path: 'bot',
          name: 'bot_reports',
          meta,
          component: BotReports,
        },

        // Legacy Sales & Leads redirects -> sales_reports
        {
          path: 'sales/deals',
          name: 'deal_reports',
          meta,
          redirect: redirectToReport('sales_reports'),
        },
        {
          path: 'sales/leads',
          name: 'lead_reports',
          meta,
          redirect: redirectToReport('sales_reports'),
        },
        {
          path: 'funnels',
          name: 'funnel_reports',
          meta,
          redirect: redirectToReport('sales_reports'),
        },
        {
          path: 'crm-activity',
          name: 'crm_activity_reports',
          meta,
          redirect: redirectToReport('sales_reports'),
        },
        {
          path: 'deals',
          redirect: redirectToReport('sales_reports'),
        },
        {
          path: 'leads',
          redirect: redirectToReport('sales_reports'),
        },

        // Legacy Calls redirects -> conversation_reports?view=calls
        {
          path: 'chats/calls',
          name: 'call_reports',
          meta,
          redirect: redirectToReport('conversation_reports', { view: 'calls' }),
        },
        {
          path: 'calls',
          redirect: redirectToReport('conversation_reports', { view: 'calls' }),
        },

        // Legacy Chats / Inboxes / Labels / CSAT redirects -> conversation_reports
        {
          path: 'conversation',
          redirect: redirectToReport('conversation_reports'),
        },
        {
          path: 'chats/inboxes',
          name: 'inbox_reports',
          meta,
          redirect: redirectToReport('conversation_reports'),
        },
        {
          path: 'chats/inboxes_overview',
          name: 'inbox_reports_index',
          meta,
          redirect: redirectToReport('conversation_reports'),
        },
        {
          path: 'chats/inboxes/:id',
          name: 'inbox_reports_show',
          meta,
          redirect: redirectToReport('conversation_reports'),
        },
        {
          path: 'inboxes',
          redirect: redirectToReport('conversation_reports'),
        },
        {
          path: 'inboxes_overview',
          redirect: redirectToReport('conversation_reports'),
        },
        {
          path: 'inboxes/:id',
          redirect: redirectToReport('conversation_reports'),
        },
        {
          path: 'chats/labels',
          name: 'label_reports',
          meta,
          redirect: redirectToReport('conversation_reports'),
        },
        {
          path: 'chats/labels_overview',
          name: 'label_reports_index',
          meta,
          redirect: redirectToReport('conversation_reports'),
        },
        {
          path: 'chats/labels/:id',
          name: 'label_reports_show',
          meta,
          redirect: redirectToReport('conversation_reports'),
        },
        {
          path: 'label',
          redirect: redirectToReport('conversation_reports'),
        },
        {
          path: 'labels',
          redirect: redirectToReport('conversation_reports'),
        },
        {
          path: 'labels_overview',
          redirect: redirectToReport('conversation_reports'),
        },
        {
          path: 'labels/:id',
          redirect: redirectToReport('conversation_reports'),
        },
        {
          path: 'csat',
          name: 'csat_reports',
          meta,
          redirect: redirectToReport('conversation_reports'),
        },

        // Legacy Agent / Team redirects -> agent_reports_index
        {
          path: 'agent',
          name: 'agent_reports',
          meta,
          redirect: redirectToReport('agent_reports_index'),
        },
        {
          path: 'agents',
          redirect: redirectToReport('agent_reports_index'),
        },
        {
          path: 'teams',
          name: 'team_reports',
          meta,
          redirect: redirectToReport('agent_reports_index'),
        },
        {
          path: 'teams_overview',
          name: 'team_reports_index',
          meta,
          redirect: redirectToReport('agent_reports_index'),
        },
        {
          path: 'teams/:id',
          name: 'team_reports_show',
          meta,
          redirect: redirectToReport('agent_reports_index'),
        },

        // Legacy SLA & AI redirects
        {
          path: 'sla',
          name: 'sla_reports',
          meta,
          redirect: redirectToReport('account_overview_reports'),
        },
        {
          path: 'ai',
          redirect: redirectToReport('bot_reports'),
        },
        {
          path: 'ai_agents',
          redirect: redirectToReport('bot_reports'),
        },

        // Billing WhatsApp template costs stays in Settings
        {
          path: 'whatsapp',
          name: 'whatsapp_reports',
          meta,
          redirect: redirectToReport('billing_whatsapp_reports'),
        },
      ],
    },
  ],
};

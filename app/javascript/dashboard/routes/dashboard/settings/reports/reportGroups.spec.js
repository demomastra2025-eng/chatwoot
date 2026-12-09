import fs from 'node:fs';
import path from 'node:path';
import { createRouter, createMemoryHistory } from 'vue-router';
import { mount } from '@vue/test-utils';
import { describe, expect, it } from 'vitest';

import routes from './reports.routes';
import billing from '../billing/billing.routes';
import telephony from '../telephony/telephony.routes';
import inboxes from '../inbox/inbox.routes';
import ReportsWrapper from './components/ReportsWrapper.vue';
import SettingsTabsWrapper from '../components/SettingsTabsWrapper.vue';
import { reportMenuRoutes, reportTabs, tabsForReport } from './reportGroups';

const flatten = records =>
  records.map(record => ({
    ...record,
    component: { template: '<router-view />' },
    children: record.children && flatten(record.children),
  }));

const router = createRouter({
  history: createMemoryHistory(),
  routes: flatten([
    ...routes.routes,
    ...billing.routes,
    ...telephony.routes,
    ...inboxes.routes,
  ]),
});

describe('Reports 2.0 flat navigation and legacy redirects', () => {
  it('exposes exactly 5 flat report menu routes with zero nested tabs', () => {
    expect(reportMenuRoutes).toEqual([
      'account_overview_reports',
      'sales_reports',
      'conversation_reports',
      'agent_reports_index',
      'bot_reports',
    ]);

    reportMenuRoutes.forEach(routeName => {
      expect(tabsForReport(routeName)).toEqual([]);
    });

    const wrapper = mount(ReportsWrapper, {
      global: {
        stubs: { 'router-view': { template: '<div data-test="view" />' } },
      },
    });
    expect(wrapper.findComponent(SettingsTabsWrapper).exists()).toBe(false);
    expect(wrapper.find('[data-test="view"]').exists()).toBe(true);
  });

  it.each([
    ['deals', '/app/accounts/1/reports/sales?from=123#chart', 'sales_reports'],
    [
      'sales/deals',
      '/app/accounts/1/reports/sales?from=123#chart',
      'sales_reports',
    ],
    ['leads', '/app/accounts/1/reports/sales?from=123#chart', 'sales_reports'],
    [
      'sales/leads',
      '/app/accounts/1/reports/sales?from=123#chart',
      'sales_reports',
    ],
    [
      'funnels',
      '/app/accounts/1/reports/sales?from=123#chart',
      'sales_reports',
    ],
    [
      'crm-activity',
      '/app/accounts/1/reports/sales?from=123#chart',
      'sales_reports',
    ],
    [
      'calls',
      '/app/accounts/1/reports/chats/conversations?from=123&view=calls#chart',
      'conversation_reports',
    ],
    [
      'chats/calls',
      '/app/accounts/1/reports/chats/conversations?from=123&view=calls#chart',
      'conversation_reports',
    ],
    [
      'conversation',
      '/app/accounts/1/reports/chats/conversations?from=123#chart',
      'conversation_reports',
    ],
    [
      'inboxes',
      '/app/accounts/1/reports/chats/conversations?from=123#chart',
      'conversation_reports',
    ],
    [
      'inboxes_overview',
      '/app/accounts/1/reports/chats/conversations?from=123#chart',
      'conversation_reports',
    ],
    [
      'inboxes/7',
      '/app/accounts/1/reports/chats/conversations?from=123#chart',
      'conversation_reports',
    ],
    [
      'chats/inboxes/7',
      '/app/accounts/1/reports/chats/conversations?from=123#chart',
      'conversation_reports',
    ],
    [
      'label',
      '/app/accounts/1/reports/chats/conversations?from=123#chart',
      'conversation_reports',
    ],
    [
      'labels_overview',
      '/app/accounts/1/reports/chats/conversations?from=123#chart',
      'conversation_reports',
    ],
    [
      'labels/8',
      '/app/accounts/1/reports/chats/conversations?from=123#chart',
      'conversation_reports',
    ],
    [
      'chats/labels/8',
      '/app/accounts/1/reports/chats/conversations?from=123#chart',
      'conversation_reports',
    ],
    [
      'csat',
      '/app/accounts/1/reports/chats/conversations?from=123#chart',
      'conversation_reports',
    ],
    [
      'agent',
      '/app/accounts/1/reports/agents_overview?from=123#chart',
      'agent_reports_index',
    ],
    [
      'teams',
      '/app/accounts/1/reports/agents_overview?from=123#chart',
      'agent_reports_index',
    ],
    [
      'sla',
      '/app/accounts/1/reports/overview?from=123#chart',
      'account_overview_reports',
    ],
  ])(
    'redirects legacy %s cleanly without 404',
    async (oldPath, expectedFullPath, expectedName) => {
      await router.push(`/app/accounts/1/reports/${oldPath}?from=123#chart`);
      expect(router.currentRoute.value.name).toBe(expectedName);
      expect(router.currentRoute.value.fullPath).toBe(expectedFullPath);
    }
  );

  it('keeps billing_whatsapp_reports in Settings and telephony in Channels', async () => {
    await router.push('/app/accounts/1/reports/whatsapp?inboxId=2');
    expect(router.currentRoute.value.name).toBe('billing_whatsapp_reports');
    expect(router.currentRoute.value.query).toEqual({ inboxId: '2' });

    await router.push('/app/accounts/1/settings/telephony?inboxId=2');
    expect(router.currentRoute.value.name).toBe('settings_telephony_index');
    expect(router.currentRoute.value.query.inboxId).toBe('2');
  });

  it('preserves administrator and report_manage RBAC permissions on all 5 canonical routes', () => {
    const children = routes.routes[0].children;
    reportMenuRoutes.forEach(routeName => {
      const record = children.find(child => child.name === routeName);
      expect(record).toBeDefined();
      expect(record.meta.permissions).toEqual([
        'administrator',
        'report_manage',
      ]);
    });
  });

  it('enforces flat 5-item sidebar (reportTabs=[]) and zero legacy report primitives across all 5 rewritten screens', () => {
    expect(reportTabs).toEqual([]);
    expect(reportMenuRoutes).toHaveLength(5);

    const activeScreens = [
      'LiveReports.vue',
      'SalesReports.vue',
      'Index.vue',
      'CallReports.vue',
      'AgentReportsIndex.vue',
      'AgentReportsShow.vue',
      'BotReports.vue',
    ];

    const forbiddenTokens = [
      'SummaryReports',
      'OverviewReportFilters',
      'WootReports',
      'ReportHeader',
      'ReportFilters',
      'ReportDateRange',
      'ReportMetricCard',
      'DailyResponseTable',
      'BarChart',
      'SettingsTabsWrapper',
    ];

    activeScreens.forEach(fileName => {
      const fullPath = path.resolve(__dirname, fileName);
      const source = fs.readFileSync(fullPath, 'utf8');
      forbiddenTokens.forEach(token => {
        expect(source, `${fileName} must not reference ${token}`).not.toContain(
          token
        );
      });
      expect(source).toContain('ReportPeriodToolbar');
      expect(source).toContain('DsStatGroup');
      expect(source).toContain('DsChartFrame');
      expect(source).toContain('DsCard');
      expect(source).toContain('DsTable');
      expect(source).toContain('ReportTableSkeleton');
    });
  });
});

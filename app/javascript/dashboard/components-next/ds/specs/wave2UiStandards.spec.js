import { readFileSync } from 'node:fs';
import path from 'node:path';
import { describe, expect, it, vi } from 'vitest';
import { mount } from '@vue/test-utils';
import { createStore } from 'vuex';

import CampaignLayout from 'dashboard/components-next/Campaigns/CampaignLayout.vue';
import OutboundWorkspaceLayout from 'dashboard/components-next/Outbound/OutboundWorkspaceLayout.vue';
import HelpCenterLayout from 'dashboard/components-next/HelpCenter/HelpCenterLayout.vue';
import NotificationTable from 'dashboard/routes/dashboard/notifications/components/NotificationTable.vue';
import ReportsWrapper from 'dashboard/routes/dashboard/settings/reports/components/ReportsWrapper.vue';
import ReportPeriodToolbar from 'dashboard/routes/dashboard/settings/reports/components/ReportPeriodToolbar.vue';
import ReportHeader from 'dashboard/routes/dashboard/settings/reports/components/ReportHeader.vue';
import EmptyStateLayout from 'dashboard/components-next/EmptyStateLayout.vue';

vi.mock('vue-router', async importOriginal => {
  const actual = await importOriginal();
  return {
    ...actual,
    useRouter: () => ({ back: vi.fn() }),
    useRoute: () => ({ params: { accountId: '1' }, query: {} }),
  };
});

const REPO_ROOT = path.resolve(__dirname, '../../../../../..');

const readRepoFile = relPath =>
  readFileSync(path.join(REPO_ROOT, relPath), 'utf8');

describe('OneLink UI Standards v1.0 — Wave 2', () => {
  describe('Deliverable 1: Deals & Tasks unified canvas and header', () => {
    it('removes legacy bg-n-slate-2 canvas overrides from Deals & Tasks pages and boards', () => {
      const files = [
        'app/javascript/dashboard/routes/dashboard/crm/pages/CrmDealsPage.vue',
        'app/javascript/dashboard/routes/dashboard/crm/pages/CrmTasksPage.vue',
        'app/javascript/dashboard/components-next/CRM/CrmDealBoard.vue',
        'app/javascript/dashboard/components-next/CRM/CrmTaskBoard.vue',
      ];

      files.forEach(file => {
        const source = readRepoFile(file);
        expect(source).not.toContain('bg-n-slate-2');
        expect(source).toContain('bg-n-background');
      });
    });

    it('keeps Deals and Tasks pages free of legacy rounded-2xl / shadow-2xl overrides', () => {
      const dealsSource = readRepoFile(
        'app/javascript/dashboard/routes/dashboard/crm/pages/CrmDealsPage.vue'
      );
      const tasksSource = readRepoFile(
        'app/javascript/dashboard/routes/dashboard/crm/pages/CrmTasksPage.vue'
      );

      expect(dealsSource).not.toContain('rounded-2xl');
      expect(dealsSource).not.toContain('shadow-2xl');
      expect(dealsSource).not.toContain('!bg-n-slate-2');
      expect(tasksSource).not.toContain('!bg-n-slate-2');
    });
  });

  describe('Deliverable 2: 5 working sections full-width + 56px header + 24px gutter', () => {
    it('renders CampaignLayout with DsPageHeader (56px, px-6) and 100% full-width body', () => {
      const wrapper = mount(CampaignLayout, {
        props: {
          headerTitle: 'Рассылки',
          buttonLabel: 'Создать рассылку',
        },
        slots: {
          default: '<div data-test="campaign-body">Content</div>',
        },
      });

      const header = wrapper.get('header');
      expect(header.classes()).toContain('min-h-14');
      expect(header.classes()).toContain('px-6');
      expect(header.classes()).toContain('border-b');
      expect(header.text()).toContain('Рассылки');
      expect(wrapper.html()).not.toContain('max-w-5xl');
      expect(wrapper.get('[data-test="campaign-body"]').exists()).toBe(true);
    });

    it('renders OutboundWorkspaceLayout with DsPageHeader, forwarded description, and optional tabs bar', () => {
      const wrapper = mount(OutboundWorkspaceLayout, {
        props: {
          title: 'Касания',
          description: 'Исходящие сценарии',
        },
        slots: {
          tabs: '<nav data-test="outbound-tabs">Tabs</nav>',
          default: '<div data-test="outbound-body">Body</div>',
        },
      });

      const header = wrapper.get('header');
      expect(header.classes()).toContain('min-h-14');
      expect(header.classes()).toContain('px-6');
      expect(header.text()).toContain('Касания');
      expect(header.text()).toContain('Исходящие сценарии');
      expect(wrapper.get('[data-test="outbound-tabs"]').exists()).toBe(true);
      expect(wrapper.html()).not.toContain('max-w-5xl');
    });

    it('renders HelpCenterLayout with 56px header, px-6 gutter, and full-width body without max-w-5xl', () => {
      const store = createStore({
        getters: {
          getCurrentAccountId: () => 1,
        },
        modules: {
          portals: {
            namespaced: true,
            getters: {
              allPortals: () => [],
              isFetchingPortals: () => false,
            },
          },
        },
      });

      const wrapper = mount(HelpCenterLayout, {
        props: {
          currentPage: 1,
          totalItems: 0,
        },
        slots: {
          headerTitle: '<span>База знаний</span>',
          content: '<div data-test="hc-content">Articles</div>',
        },
        global: {
          plugins: [store],
          mocks: { $t: key => key },
          stubs: {
            PaginationFooter: true,
          },
        },
      });

      const header = wrapper.get('header');
      expect(header.classes()).toContain('px-6');
      expect(header.classes()).toContain('border-b');
      expect(header.find('.min-h-14').exists()).toBe(true);
      expect(wrapper.html()).not.toContain('max-w-5xl');
      expect(wrapper.html()).not.toContain('max-w-[67rem]');
      expect(wrapper.get('[data-test="hc-content"]').exists()).toBe(true);
    });

    it('renders ReportsWrapper on bg-n-surface-1 at 100% width with ReportPeriodToolbar & ReportHeader on DsPageHeader', () => {
      const wrapperShell = mount(ReportsWrapper, {
        global: {
          stubs: {
            'router-view': true,
          },
        },
      });

      expect(wrapperShell.classes()).toContain('bg-n-surface-1');
      expect(wrapperShell.html()).not.toContain('bg-n-slate-2');
      expect(wrapperShell.html()).not.toContain('max-w-[1400px]');

      const toolbar = mount(ReportPeriodToolbar, {
        props: {
          title: 'Отчёт по сделкам',
          subtitle: 'Воронка продаж',
          preset: '7d',
        },
        global: {
          mocks: { $t: key => key },
        },
      });

      const toolbarHeader = toolbar.get('header');
      expect(toolbarHeader.classes()).toContain('min-h-14');
      expect(toolbarHeader.classes()).toContain('px-6');
      expect(toolbar.get('[data-test-id="report-toolbar-title"]').text()).toBe(
        'Отчёт по сделкам'
      );

      const legacyHeader = mount(ReportHeader, {
        props: {
          headerTitle: 'Сводка',
          headerDescription: 'Описание',
        },
        global: {
          mocks: { $t: key => key },
        },
      });

      expect(legacyHeader.get('header').classes()).toContain('min-h-14');
      expect(legacyHeader.get('header').classes()).toContain('px-6');
    });
  });

  describe('Deliverable 3: Unified Table Standard (Notifications, Finance, Reports)', () => {
    it('renders NotificationTable with DsPageHeader + DsTable workspace variant inside overflow-x-auto', async () => {
      const onClickNotification = vi.fn();
      const onMarkAllDoneClick = vi.fn();
      const store = createStore({
        modules: {
          notifications: {
            namespaced: true,
            getters: {
              getMeta: () => ({ unreadCount: 2 }),
            },
          },
        },
      });

      const notifications = [
        {
          id: 101,
          read_at: null,
          notification_type: 'conversation_assignment',
          push_message_title: 'Новый диалог назначен вам',
          last_activity_at: 1733443200,
          primary_actor: {
            id: 42,
            meta: { assignee: { name: 'Асет', thumbnail: '' } },
          },
        },
      ];

      const wrapper = mount(NotificationTable, {
        props: {
          notifications,
          isLoading: false,
          isUpdating: false,
          onClickNotification,
          onMarkAllDoneClick,
        },
        global: {
          plugins: [store],
          mocks: { $t: key => key },
          stubs: { Avatar: true },
        },
      });

      expect(wrapper.get('header').classes()).toContain('min-h-14');
      expect(wrapper.find('.overflow-x-auto').exists()).toBe(true);
      expect(wrapper.get('thead th').classes()).toContain('h-9');
      expect(
        wrapper.find('[data-test-id="notification-unread-dot"]').exists()
      ).toBe(true);

      await wrapper.get('tbody tr').trigger('click');
      expect(onClickNotification).toHaveBeenCalledWith(notifications[0]);

      await wrapper.get('header button').trigger('click');
      expect(onMarkAllDoneClick).toHaveBeenCalledTimes(1);
    });

    it('enforces unified h-9/h-11 table geometry and zero hardcoded hex in Finance & Report tables', () => {
      const tableFiles = [
        'app/javascript/dashboard/routes/dashboard/ownerFinance/pages/OwnerFinancePage.vue',
        'app/javascript/dashboard/routes/dashboard/settings/reports/DealReports.vue',
        'app/javascript/dashboard/routes/dashboard/settings/reports/LeadReports.vue',
        'app/javascript/dashboard/routes/dashboard/settings/reports/WhatsappReports.vue',
        'app/javascript/dashboard/routes/dashboard/settings/reports/components/DailyResponseTable.vue',
        'app/javascript/dashboard/routes/dashboard/settings/reports/components/LeadAppointmentConversionReport.vue',
        'app/javascript/dashboard/routes/dashboard/settings/reports/components/CsatTable.vue',
      ];

      tableFiles.forEach(file => {
        const source = readRepoFile(file);
        expect(source).toContain('h-9');
        expect(source).toContain('h-11');
        expect(source).toContain('tabular-nums');
        expect(source).not.toMatch(/#[0-9a-fA-F]{6}\b/);
      });
    });

    it('renders HelpCenterLayout article editor header at full width and 56px without legacy h-20 (QA-R1-H2)', () => {
      const store = createStore({
        getters: {
          getCurrentAccountId: () => 1,
        },
        modules: {
          portals: {
            namespaced: true,
            getters: {
              allPortals: () => [],
              isFetchingPortals: () => false,
            },
          },
        },
      });

      const wrapper = mount(HelpCenterLayout, {
        props: {
          showHeaderTitle: false,
          showPaginationFooter: false,
        },
        slots: {
          'header-actions':
            '<div data-test="editor-bar" class="flex min-h-10 w-full items-center justify-between">Editor Header</div>',
          content: '<div>Body</div>',
        },
        global: {
          plugins: [store],
          mocks: { $t: key => key },
          stubs: { PaginationFooter: true },
        },
      });

      const actionsWrap = wrapper.get('[data-test="editor-bar"]').element
        .parentElement;
      expect(actionsWrap.className).toContain('min-h-14');
      expect(actionsWrap.className).toContain('w-full');
      expect(actionsWrap.className).toContain('[&>*]:w-full');

      const editorHeaderSource = readRepoFile(
        'app/javascript/dashboard/components-next/HelpCenter/Pages/ArticleEditorPage/ArticleEditorHeader.vue'
      );
      expect(editorHeaderSource).not.toContain('h-20');
      expect(editorHeaderSource).toContain('w-full');
      expect(editorHeaderSource).toContain('min-h-10');
    });

    it('keeps OwnerFinancePage header and tabs docked cleanly above scroll body (QA-R1-M1)', () => {
      const financeSource = readRepoFile(
        'app/javascript/dashboard/routes/dashboard/ownerFinance/pages/OwnerFinancePage.vue'
      );
      expect(financeSource).toMatch(
        /data-test="owner-finance-page"[\s\S]*?overflow-hidden/
      );
      expect(financeSource).toContain(
        '<DsPageHeader :title="UI.TITLE" :bordered="false" :sticky="false">'
      );
      expect(financeSource).toContain('data-test="owner-finance-scroll-body"');
      expect(financeSource).toContain('min-h-0 flex-1 overflow-y-auto');
    });

    it('supports non-full-bleed ReportHeader for SettingsTabsWrapper pages like WhatsappReports (QA-R1-M2)', () => {
      const defaultHeader = mount(ReportHeader, {
        props: { headerTitle: 'Отчёт' },
        global: { mocks: { $t: key => key } },
      });
      expect(defaultHeader.classes()).toContain('-mx-6');

      const containedHeader = mount(ReportHeader, {
        props: { headerTitle: 'WhatsApp', fullBleed: false },
        global: { mocks: { $t: key => key } },
      });
      expect(containedHeader.classes()).not.toContain('-mx-6');
      expect(containedHeader.get('header').classes()).toContain('!px-0');

      const whatsappSource = readRepoFile(
        'app/javascript/dashboard/routes/dashboard/settings/reports/WhatsappReports.vue'
      );
      expect(whatsappSource).toContain(':full-bleed="false"');
    });

    it('forwards #back slot in ReportPeriodToolbar and mounts AgentReportsShow back link inside header (QA-R1-M3)', () => {
      const toolbar = mount(ReportPeriodToolbar, {
        props: { title: 'Агент', preset: '30d' },
        slots: {
          back: '<a data-test-id="team-back-link">Назад</a>',
        },
        global: { mocks: { $t: key => key } },
      });
      expect(
        toolbar.get('header').find('[data-test-id="team-back-link"]').exists()
      ).toBe(true);

      const agentShowSource = readRepoFile(
        'app/javascript/dashboard/routes/dashboard/settings/reports/AgentReportsShow.vue'
      );
      expect(agentShowSource).toMatch(
        /<ReportPeriodToolbar[\s\S]*?<template #back>[\s\S]*?data-test-id="team-back-link"/
      );
      expect(agentShowSource).not.toMatch(
        /data-test-id="team-back-link"[\s\S]*?<ReportPeriodToolbar/
      );
    });

    it('keeps migrated Wave 2 sibling views free of rounded-2xl, gradients, non-semantic white, and bg-black/25 (QA-R1-M4)', () => {
      const siblingFiles = [
        'app/javascript/dashboard/components-next/HelpCenter/Pages/ArticlePage/ArticleList.vue',
        'app/javascript/dashboard/components-next/captain/pageComponents/emptyStates/DocumentPageEmptyState.vue',
        'app/javascript/dashboard/components-next/captain/pageComponents/assistant/settings/VoiceAgentPreview.vue',
        'app/javascript/dashboard/components-next/captain/pageComponents/assistant/settings/AssistantScenariosManager.vue',
        'app/javascript/dashboard/components-next/captain/pageComponents/assistant/PromptInspector.vue',
        'app/javascript/dashboard/components-next/captain/pageComponents/mcpServer/McpServerSurfaceDialog.vue',
        'app/javascript/dashboard/components-next/CRM/CrmTaskTypeSelectField.vue',
      ];

      siblingFiles.forEach(file => {
        const source = readRepoFile(file);
        expect(source).not.toMatch(/\brounded-2xl\b/);
        expect(source).not.toMatch(/\bbg-gradient-to-[a-z]+\b/);
        expect(source).not.toMatch(/\b(?:bg|text)-white(?:\/\d+)?\b/);
        expect(source).not.toContain('bg-black/25');
      });
    });

    it('enforces tabular-nums on numeric cells and removes residual shadow-xl (QA-R1-L1 & L2)', () => {
      const leadConvSource = readRepoFile(
        'app/javascript/dashboard/routes/dashboard/settings/reports/components/LeadAppointmentConversionReport.vue'
      );
      const ddMatches = leadConvSource.match(/<dd\b[^>]*>/g) || [];
      expect(ddMatches.length).toBeGreaterThanOrEqual(13);
      ddMatches.forEach(tag => {
        expect(tag).toContain('tabular-nums');
      });

      const csatCellSource = readRepoFile(
        'app/javascript/dashboard/routes/dashboard/settings/reports/components/CsatContactCell.vue'
      );
      expect(csatCellSource).toContain('tabular-nums');

      const csatTableSource = readRepoFile(
        'app/javascript/dashboard/routes/dashboard/settings/reports/components/CsatTable.vue'
      );
      expect(csatTableSource).not.toContain('bg-n-slate-2');
      expect(csatTableSource).toContain('bg-n-alpha-1');

      const audiencesSource = readRepoFile(
        'app/javascript/dashboard/routes/dashboard/campaigns/pages/OutboundAudiencesPage.vue'
      );
      expect(audiencesSource).toMatch(
        /<BaseTableCell[^>]*tabular-nums[^>]*>\s*\{\{\s*getFilterCount\(segment\)\s*\}\}/
      );

      const dealsSource = readRepoFile(
        'app/javascript/dashboard/routes/dashboard/crm/pages/CrmDealsPage.vue'
      );
      const notifPanelSource = readRepoFile(
        'app/javascript/dashboard/components-next/notifications/NotificationPanel.vue'
      );
      expect(dealsSource).not.toContain('shadow-xl');
      expect(notifPanelSource).not.toContain('shadow-xl');
    });

    it('closes Visual QA layout defects VQA-M1, VQA-M2, and VQA-M3 across Notifications, Deals, and Outbound', () => {
      // VQA-M1: notifications route decoupled from SettingsWrapper
      const notifRoutesSource = readRepoFile(
        'app/javascript/dashboard/routes/dashboard/notifications/routes.js'
      );
      expect(notifRoutesSource).not.toContain('SettingsWrapper');
      expect(notifRoutesSource).toContain("name: 'notifications_index'");

      // VQA-M2: CrmDealsPage #center allows single-row 56px desktop header while wrapping on mobile
      const dealsSource = readRepoFile(
        'app/javascript/dashboard/routes/dashboard/crm/pages/CrmDealsPage.vue'
      );
      expect(dealsSource).toContain(
        'center-class="min-w-[min(100%,11rem)] flex-1"'
      );
      expect(dealsSource).not.toContain('center-class="flex-1 md:min-w-80"');
      expect(dealsSource).toContain('w-full sm:w-auto sm:min-w-44 flex-1');

      // VQA-M3: OutboundWorkspaceLayout + EmptyStateLayout preserve mobile h1 width and remove max-w-5xl
      const outbound = mount(OutboundWorkspaceLayout, {
        props: {
          title: 'Рассылки',
          description: 'Массовые рассылки',
        },
        slots: {
          meta: '<span>Кампаний: 0</span>',
          actions: '<button type="button">Массовая рассылка</button>',
          default: '<div>Body</div>',
        },
      });
      expect(
        outbound.get('[data-test-id="ds-page-header-title-wrap"]').classes()
      ).toContain('min-w-[min(100%,12rem)]');
      expect(outbound.html()).not.toContain('max-w-5xl');

      const emptyState = mount(EmptyStateLayout, {
        props: {
          title: 'Нет доступных кампаний',
          subtitle: 'Запустите кампанию',
          showBackdrop: false,
        },
        global: {
          stubs: { Policy: { template: '<div><slot /></div>' } },
        },
      });
      expect(emptyState.html()).not.toContain('max-w-5xl');
    });
  });
});

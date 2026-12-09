#!/usr/bin/env node
/* eslint-disable no-console */
// Enforces OneLink UI Standards v1.0 across governed Wave 1+ files:
// - No legacy centered list wrappers (max-w-5xl, max-w-[67rem])
// - No non-semantic bg-white / text-white classes
// - No raw hex color literals (#rgb, #rgba, #rrggbb, #rrggbbaa)
// - No oversized radii (rounded-2xl, rounded-3xl)
// - No AI-slop gradient utility classes (bg-gradient-to-*)
const fs = require('fs');
const path = require('path');

const root = path.resolve(__dirname, '../..');

const GOVERNED_PATHS = [
  'app/javascript/dashboard/components-next/ds/DsPageHeader.vue',
  'app/javascript/dashboard/components-next/ds/DsPreviewDrawer.vue',
  'app/javascript/dashboard/components-next/ds/DsTable.vue',
  'app/javascript/dashboard/components-next/Scheduling/SchedulingPageHeader.vue',
  'app/javascript/dashboard/components-next/Contacts/ContactsListLayout.vue',
  'app/javascript/dashboard/components-next/Contacts/ContactPreviewDrawer.vue',
  'app/javascript/dashboard/components-next/Contacts/ContactsHeader/ContactHeader.vue',
  'app/javascript/dashboard/components-next/Contacts/ContactsHeader/ContactListHeaderWrapper.vue',
  'app/javascript/dashboard/components-next/Contacts/ContactsHeader/components/ContactSortMenu.vue',
  'app/javascript/dashboard/components-next/Contacts/Pages/ContactsList.vue',
  'app/javascript/dashboard/routes/dashboard/contacts/pages/ContactsIndex.vue',
  'app/javascript/dashboard/routes/dashboard/contacts/components/ContactsBulkActionBar.vue',
  'app/javascript/dashboard/components-next/Companies/CompaniesListLayout.vue',
  'app/javascript/dashboard/components-next/Companies/CompaniesTable.vue',
  'app/javascript/dashboard/components-next/Companies/CompanyPreviewDrawer.vue',
  'app/javascript/dashboard/components-next/Companies/CompaniesHeader/CompanyHeader.vue',
  'app/javascript/dashboard/components-next/Companies/CompaniesHeader/components/CompanySortMenu.vue',
  'app/javascript/dashboard/routes/dashboard/companies/pages/CompaniesIndex.vue',
  'app/javascript/dashboard/components-next/pagination/PaginationFooter.vue',
  'app/javascript/dashboard/components-next/EmptyStateLayout.vue',
  // Wave 2 — Deliverable 1: Deals & Tasks
  'app/javascript/dashboard/routes/dashboard/crm/pages/CrmDealsPage.vue',
  'app/javascript/dashboard/routes/dashboard/crm/pages/CrmTasksPage.vue',
  'app/javascript/dashboard/components-next/CRM/CrmDealBoard.vue',
  'app/javascript/dashboard/components-next/CRM/CrmTaskBoard.vue',
  'app/javascript/dashboard/components-next/CRM/CrmTaskCalendar.vue',
  'app/javascript/dashboard/components-next/CRM/CrmDealFilterChips.vue',
  'app/javascript/dashboard/components-next/CRM/CrmPageSkeleton.vue',
  'app/javascript/dashboard/components-next/CRM/CrmTaskTypeSelectField.vue',
  // Wave 2 — Deliverable 2.1: Captain (AI Assistant & Knowledge Base)
  'app/javascript/dashboard/components-next/captain/PageLayout.vue',
  'app/javascript/dashboard/components-next/captain/agent/AgentPageHeader.vue',
  'app/javascript/dashboard/components-next/captain/pageComponents/Paywall.vue',
  'app/javascript/dashboard/components-next/captain/pageComponents/knowledgeBase/KnowledgeBaseTabs.vue',
  'app/javascript/dashboard/components-next/captain/pageComponents/emptyStates/DocumentPageEmptyState.vue',
  'app/javascript/dashboard/components-next/captain/pageComponents/assistant/settings/VoiceAgentPreview.vue',
  'app/javascript/dashboard/components-next/captain/pageComponents/assistant/settings/AssistantScenariosManager.vue',
  'app/javascript/dashboard/components-next/captain/pageComponents/assistant/PromptInspector.vue',
  'app/javascript/dashboard/components-next/captain/pageComponents/mcpServer/McpServerSurfaceDialog.vue',
  'app/javascript/dashboard/routes/dashboard/captain/agents/Index.vue',
  'app/javascript/dashboard/routes/dashboard/captain/agents/AgentPage.vue',
  'app/javascript/dashboard/routes/dashboard/captain/channels/Index.vue',
  'app/javascript/dashboard/routes/dashboard/captain/documents/Index.vue',
  'app/javascript/dashboard/routes/dashboard/captain/responses/Index.vue',
  'app/javascript/dashboard/routes/dashboard/captain/responses/Pending.vue',
  'app/javascript/dashboard/routes/dashboard/captain/tools/Index.vue',
  'app/javascript/dashboard/routes/dashboard/captain/aiSettings/Index.vue',
  'app/javascript/dashboard/routes/dashboard/captain/observability/Index.vue',
  'app/javascript/dashboard/routes/dashboard/captain/playground/Index.vue',
  // Wave 2 — Deliverable 2.2: Campaigns & Outbound
  'app/javascript/dashboard/components-next/Campaigns/CampaignLayout.vue',
  'app/javascript/dashboard/components-next/Campaigns/Pages/CampaignPage/CampaignAnalyticsDialog.vue',
  'app/javascript/dashboard/components-next/Outbound/OutboundWorkspaceLayout.vue',
  'app/javascript/dashboard/routes/dashboard/campaigns/pages/OutboundCampaignsPage.vue',
  'app/javascript/dashboard/routes/dashboard/campaigns/pages/OutboundTemplatesPage.vue',
  'app/javascript/dashboard/routes/dashboard/campaigns/pages/OutboundAudiencesPage.vue',
  'app/javascript/dashboard/routes/dashboard/campaigns/pages/OutboundTouchesPage.vue',
  'app/javascript/dashboard/routes/dashboard/campaigns/pages/SMSCampaignsPage.vue',
  'app/javascript/dashboard/routes/dashboard/campaigns/pages/WhatsAppCampaignsPage.vue',
  // Wave 2 — Deliverable 2.3: Help Center / Knowledge Base
  'app/javascript/dashboard/components-next/HelpCenter/HelpCenterLayout.vue',
  'app/javascript/dashboard/components-next/HelpCenter/Pages/ArticlePage/ArticlesPage.vue',
  'app/javascript/dashboard/components-next/HelpCenter/Pages/ArticlePage/ArticleList.vue',
  'app/javascript/dashboard/components-next/HelpCenter/Pages/ArticleEditorPage/ArticleEditor.vue',
  'app/javascript/dashboard/components-next/HelpCenter/Pages/ArticleEditorPage/ArticleEditorHeader.vue',
  'app/javascript/dashboard/components-next/HelpCenter/Pages/CategoryPage/CategoriesPage.vue',
  'app/javascript/dashboard/components-next/HelpCenter/Pages/LocalePage/LocalesPage.vue',
  'app/javascript/dashboard/components-next/HelpCenter/Pages/PortalSettingsPage/PortalSettings.vue',
  // Wave 2 — Deliverable 2.4 & 3.1: Owner Finance
  'app/javascript/dashboard/routes/dashboard/ownerFinance/pages/OwnerFinancePage.vue',
  // Wave 2 — Deliverable 2.5 & 3.2: Reports & Report Tables
  'app/javascript/dashboard/routes/dashboard/settings/reports/components/ReportsWrapper.vue',
  'app/javascript/dashboard/routes/dashboard/settings/reports/components/ReportHeader.vue',
  'app/javascript/dashboard/routes/dashboard/settings/reports/components/ReportPeriodToolbar.vue',
  'app/javascript/dashboard/routes/dashboard/settings/reports/DealReports.vue',
  'app/javascript/dashboard/routes/dashboard/settings/reports/LeadReports.vue',
  'app/javascript/dashboard/routes/dashboard/settings/reports/SalesReports.vue',
  'app/javascript/dashboard/routes/dashboard/settings/reports/LiveReports.vue',
  'app/javascript/dashboard/routes/dashboard/settings/reports/Index.vue',
  'app/javascript/dashboard/routes/dashboard/settings/reports/AgentReportsIndex.vue',
  'app/javascript/dashboard/routes/dashboard/settings/reports/AgentReportsShow.vue',
  'app/javascript/dashboard/routes/dashboard/settings/reports/BotReports.vue',
  'app/javascript/dashboard/routes/dashboard/settings/reports/CallReports.vue',
  'app/javascript/dashboard/routes/dashboard/settings/reports/WhatsappReports.vue',
  'app/javascript/dashboard/routes/dashboard/settings/reports/components/DailyResponseTable.vue',
  'app/javascript/dashboard/routes/dashboard/settings/reports/components/LeadAppointmentConversionReport.vue',
  'app/javascript/dashboard/routes/dashboard/settings/reports/components/CsatTable.vue',
  'app/javascript/dashboard/routes/dashboard/settings/reports/components/CsatContactCell.vue',
  'app/javascript/dashboard/routes/dashboard/settings/reports/helpers/chartThemeColors.js',
  // Wave 2 — Deliverable 3.3: Notifications
  'app/javascript/dashboard/routes/dashboard/notifications/components/NotificationsView.vue',
  'app/javascript/dashboard/routes/dashboard/notifications/components/NotificationTable.vue',
  'app/javascript/dashboard/components-next/notifications/NotificationPanel.vue',
  // Wave 3 — Pillar 1: Settings Wrappers, Headers, Tables & Core Settings Pages
  'app/javascript/dashboard/routes/dashboard/settings/SettingsWrapper.vue',
  'app/javascript/dashboard/routes/dashboard/settings/components/SettingsTabsWrapper.vue',
  'app/javascript/dashboard/routes/dashboard/settings/components/BaseSettingsHeader.vue',
  'app/javascript/dashboard/routes/dashboard/settings/components/BaseSettingsListItem.vue',
  'app/javascript/dashboard/routes/dashboard/settings/SettingsHeader.vue',
  'app/javascript/dashboard/routes/dashboard/settings/SettingsLayout.vue',
  'app/javascript/dashboard/routes/dashboard/settings/Wrapper.vue',
  'app/javascript/dashboard/components-next/table/BaseTable.vue',
  'app/javascript/dashboard/components-next/table/BaseTableRow.vue',
  'app/javascript/dashboard/components-next/table/BaseTableCell.vue',
  'app/javascript/dashboard/routes/dashboard/settings/account/Index.vue',
  'app/javascript/dashboard/routes/dashboard/settings/account/ConversationSettings.vue',
  'app/javascript/dashboard/routes/dashboard/settings/account/SidebarVisibilitySettings.vue',
  'app/javascript/dashboard/routes/dashboard/settings/account/WorkingHours.vue',
  'app/javascript/dashboard/routes/dashboard/settings/account/Scheduling.vue',
  'app/javascript/dashboard/routes/dashboard/settings/account/components/WorkspaceWorkingHours.vue',
  'app/javascript/dashboard/routes/dashboard/settings/agents/Index.vue',
  'app/javascript/dashboard/routes/dashboard/settings/inbox/Index.vue',
  'app/javascript/dashboard/routes/dashboard/settings/labels/Index.vue',
  'app/javascript/dashboard/routes/dashboard/settings/attributes/Index.vue',
  'app/javascript/dashboard/routes/dashboard/settings/automation/Index.vue',
  'app/javascript/dashboard/routes/dashboard/settings/macros/Index.vue',
  'app/javascript/dashboard/routes/dashboard/settings/canned/Index.vue',
  'app/javascript/dashboard/routes/dashboard/settings/integrations/Index.vue',
  'app/javascript/dashboard/routes/dashboard/settings/integrations/KaspiPay.vue',
  'app/javascript/dashboard/routes/dashboard/settings/integrations/Webhooks/Index.vue',
  'app/javascript/dashboard/routes/dashboard/settings/integrations/Slack/SlackIntegrationHelpText.vue',
  'app/javascript/dashboard/routes/dashboard/settings/auditlogs/Index.vue',
  'app/javascript/dashboard/routes/dashboard/settings/billing/Index.vue',
  'app/javascript/dashboard/routes/dashboard/settings/profile/Index.vue',
  'app/javascript/dashboard/routes/dashboard/settings/sla/Index.vue',
  'app/javascript/dashboard/routes/dashboard/settings/customRoles/Index.vue',
  'app/javascript/dashboard/routes/dashboard/settings/conversationWorkflow/index.vue',
  'app/javascript/dashboard/routes/dashboard/settings/storage/Index.vue',
  'app/javascript/dashboard/routes/dashboard/settings/telephony/Index.vue',
  'app/javascript/dashboard/routes/dashboard/settings/leadForms/Index.vue',
  'app/javascript/dashboard/routes/dashboard/settings/crm/Index.vue',
  'app/javascript/dashboard/routes/dashboard/settings/crm/PipelineLeadSourceModal.vue',
  'app/javascript/dashboard/routes/dashboard/settings/inbox/channels/emailChannels/EmailInboxFinish.vue',
  'app/javascript/dashboard/routes/dashboard/settings/inbox/channels/WhatsappWeb.vue',
  'app/javascript/dashboard/routes/dashboard/settings/inbox/channels/TelegramBot.vue',
  'app/javascript/dashboard/routes/dashboard/settings/inbox/channels/TelegramPersonal.vue',
  'app/javascript/dashboard/routes/dashboard/settings/inbox/channels/Whatsapp.vue',
  'app/javascript/dashboard/routes/dashboard/settings/inbox/channels/Voice.vue',
  'app/javascript/dashboard/routes/dashboard/settings/inbox/channels/Email.vue',
  // Wave 3 — Pillar 2: Scheduling Settings & Tables
  'app/javascript/dashboard/routes/dashboard/scheduling/pages/SchedulingSettingsPage.vue',
  'app/javascript/dashboard/routes/dashboard/scheduling/pages/SchedulingServicesPage.vue',
  'app/javascript/dashboard/routes/dashboard/scheduling/pages/SchedulingResourcesPage.vue',
  'app/javascript/dashboard/routes/dashboard/scheduling/pages/SchedulingExceptionsPage.vue',
  'app/javascript/dashboard/routes/dashboard/scheduling/pages/SchedulingNotificationsPage.vue',
  'app/javascript/dashboard/routes/dashboard/scheduling/pages/SchedulingProductsPage.vue',
  'app/javascript/dashboard/routes/dashboard/scheduling/pages/ProviderScheduleCard.vue',
  'app/javascript/dashboard/routes/dashboard/scheduling/pages/ResourceServiceStatsList.vue',
  'app/javascript/dashboard/components-next/Scheduling/SchedulingPageHeader.vue',
  'app/javascript/dashboard/components-next/Scheduling/SchedulingRecordTable.vue',
  'app/javascript/dashboard/components-next/Scheduling/SchedulingSectionCard.vue',
  'app/javascript/dashboard/components-next/Scheduling/AppointmentTemplatePackDialog.vue',
  'app/javascript/dashboard/components-next/Scheduling/SchedulingRescheduleDialog.vue',
  'app/javascript/dashboard/components-next/Scheduling/SchedulingResourceFilter.vue',
  'app/javascript/dashboard/components-next/Scheduling/SchedulingCustomFieldAdvancedFilter.vue',
  // Wave 3 — Pillar 3: Full-Width Contact & Company Detail Cards
  'app/javascript/dashboard/components-next/Contacts/ContactsDetailsLayout.vue',
  'app/javascript/dashboard/components-next/Contacts/Pages/ContactDetails.vue',
  'app/javascript/dashboard/routes/dashboard/contacts/pages/ContactManageView.vue',
  'app/javascript/dashboard/components-next/Contacts/ContactsHeader/components/ContactsActiveFiltersPreview.vue',
  'app/javascript/dashboard/components-next/Companies/CompaniesDetailsLayout.vue',
  'app/javascript/dashboard/components-next/Companies/CompanyDetail/CompanyProfileCard.vue',
  'app/javascript/dashboard/routes/dashboard/companies/pages/CompanyDetailView.vue',
];

const PAGINATION_LEGACY_GRADIENT_PATH =
  'app/javascript/dashboard/components-next/pagination/PaginationFooter.vue';
const EMPTY_STATE_BACKDROP_FADE_PATH =
  'app/javascript/dashboard/components-next/EmptyStateLayout.vue';

const FORBIDDEN_PATTERNS = [
  {
    id: 'centered-wrapper',
    name: 'legacy centered list wrapper (max-w-5xl / max-w-[67rem])',
    regex: /\bmax-w-5xl\b|\bmax-w-\[67rem\]/g,
  },
  {
    id: 'bg-white',
    name: 'non-semantic bg-white class',
    regex: /\bbg-white(?:\/\d+)?\b/g,
  },
  {
    id: 'text-white',
    name: 'non-semantic text-white class',
    regex: /\btext-white(?:\/\d+)?\b/g,
  },
  {
    id: 'oversized-radius',
    name: 'oversized radius (rounded-2xl / rounded-3xl)',
    regex: /\brounded-(?:2xl|3xl)\b/g,
  },
  {
    id: 'gradient',
    name: 'AI-slop gradient class (bg-gradient-to-*)',
    regex: /\bbg-gradient-to-[a-z]+\b/g,
  },
  {
    id: 'hex-color',
    name: 'hardcoded hex color literal',
    regex:
      /(?<![\w-])#(?:[0-9a-fA-F]{8}|[0-9a-fA-F]{6}|[0-9a-fA-F]{4}|[0-9a-fA-F]{3})(?![0-9a-fA-F\w-])/g,
  },
];

// Strip HTML, block, and single-line JS comments while preserving exact newlines
// so violation line numbers always match the original source file.
const stripCommentsPreservingLines = source =>
  source
    .replace(/<!--[\s\S]*?-->/g, match => match.replace(/[^\n]/g, ''))
    .replace(/\/\*[\s\S]*?\*\//g, match => match.replace(/[^\n]/g, ''))
    .replace(/(^|[^:\\'"`])\/\/[^\n]*/g, (match, prefix) => prefix);

// Sanitize Vue slot shorthands inside opening tags (including multiline tags,
// e.g. `<template\n  #add="{ item }"\n>`) without touching quoted attribute
// values such as `class="bg-[#abc]"` or `style="color: #fff"`, preserving
// exact newlines so violation line numbers never shift.
const sanitizeVueSlotShorthands = source => {
  const chars = source.split('');
  let i = 0;

  while (i < chars.length) {
    const isOpeningTagStart =
      chars[i] === '<' && i + 1 < chars.length && /[A-Za-z]/.test(chars[i + 1]);

    if (isOpeningTagStart) {
      const tagNameStart = i + 1;
      let tagNameEnd = tagNameStart + 1;
      while (tagNameEnd < chars.length && /[\w:-]/.test(chars[tagNameEnd])) {
        tagNameEnd += 1;
      }
      const tagName = source.slice(tagNameStart, tagNameEnd).toLowerCase();

      if (tagNameEnd < chars.length && /[\s/>]/.test(chars[tagNameEnd])) {
        i = tagNameEnd;
        let quote = null;
        while (i < chars.length) {
          const ch = chars[i];
          if (quote) {
            if (ch === '\\' && i + 1 < chars.length) {
              i += 2;
            } else {
              if (ch === quote) quote = null;
              i += 1;
            }
          } else if (ch === '"' || ch === "'") {
            quote = ch;
            i += 1;
          } else if (ch === '>') {
            i += 1;
            break;
          } else if (ch === '#' && i > 0 && /\s/.test(chars[i - 1])) {
            const start = i;
            let end = i + 1;
            while (end < chars.length && /[\w:-]/.test(chars[end])) {
              end += 1;
            }
            const nextCh = chars[end];
            if (
              end > start + 1 &&
              (nextCh === undefined || /[\s=/>]/.test(nextCh))
            ) {
              for (let k = start; k < end; k += 1) {
                chars[k] = ' ';
              }
              i = end;
            } else {
              i += 1;
            }
          } else {
            i += 1;
          }
        }

        // Skip script/style element bodies so JS/CSS comparisons are not parsed as tags
        if (tagName === 'script' || tagName === 'style') {
          const closeRe = new RegExp(`<\\/${tagName}\\s*>`, 'i');
          const rest = source.slice(i);
          const closeMatch = closeRe.exec(rest);
          if (closeMatch) {
            i += closeMatch.index + closeMatch[0].length;
          }
        }
      } else {
        i += 1;
      }
    } else {
      i += 1;
    }
  }

  return chars.join('');
};

const reachesCssRuleBlock = (chars, startIndex) => {
  let fwd = startIndex;
  let attrQuote = null;
  while (fwd < chars.length) {
    const fch = chars[fwd];
    if (attrQuote) {
      if (fch === '\\' && fwd + 1 < chars.length) {
        fwd += 2;
      } else {
        if (fch === attrQuote) attrQuote = null;
        fwd += 1;
      }
    } else if (fch === '"' || fch === "'") {
      attrQuote = fch;
      fwd += 1;
    } else if (fch === '{') {
      return true;
    } else if (fch === ';' || fch === '}' || fch === '<') {
      return false;
    } else {
      fwd += 1;
    }
  }
  return false;
};

const replaceHashIdsWithSpaces = text =>
  text.replace(/#[\w-]+/g, match => ' '.repeat(match.length));

// Sanitize HTML/CSS/SVG ID fragment references (`href="#abc"`, `xlink:href="#abc"`,
// `a[href="#abc"]`, `filter: url(#abc)`) while preserving all real color values
// (`color: #def`, `fill="#abc"`, `class="bg-[#abc]"`) and exact line numbers.
const sanitizeIdReferences = source =>
  source
    .replace(
      /\burl\(\s*(?:"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|[^)]*)\)/gi,
      match => replaceHashIdsWithSpaces(match)
    )
    .replace(
      /(?<![\w-])(?:xlink\\?:)?href\s*(?:[~|^$*]?=)\s*(?:(["'])((?:\\.|(?!\1)[^\\])*)\1|(#[\w-]+))/gi,
      match => replaceHashIdsWithSpaces(match)
    );

const SELECTOR_PSEUDO_FUNC_RE =
  /(?::(?:not|is|where|has|matches|any|-webkit-any|-moz-any|deep|slotted|global|host|host-context|nth-child|nth-last-child))\s*$/i;
const SUPPORTS_SELECTOR_FUNC_RE = /(?:^|[\s(])selector\s*$/i;
const SCOPE_SELECTOR_PREFIX_RE = /^\s*@scope\b(?:\s*|[\s\S]*\bto\s*)$/i;

const getOpenParenIndexes = text => {
  const openParenIndexes = [];
  for (let idx = 0; idx < text.length; idx += 1) {
    if (text[idx] === '(') {
      openParenIndexes.push(idx);
    } else if (text[idx] === ')' && openParenIndexes.length) {
      openParenIndexes.pop();
    }
  }
  return openParenIndexes;
};

const isInSelectorContext = beforeText => {
  const openParenIndexes = getOpenParenIndexes(beforeText);
  const isAtRulePrelude = /^\s*@/.test(beforeText);

  if (isAtRulePrelude) {
    if (!openParenIndexes.length) return false;

    const firstOpen = openParenIndexes[0];
    if (SCOPE_SELECTOR_PREFIX_RE.test(beforeText.slice(0, firstOpen))) {
      return openParenIndexes
        .slice(1)
        .every(idx => SELECTOR_PSEUDO_FUNC_RE.test(beforeText.slice(0, idx)));
    }

    if (/^\s*@supports\b/i.test(beforeText)) {
      const selectorParenPos = openParenIndexes.findIndex(idx =>
        SUPPORTS_SELECTOR_FUNC_RE.test(beforeText.slice(0, idx))
      );
      if (selectorParenPos === -1) return false;

      return openParenIndexes
        .slice(selectorParenPos + 1)
        .every(idx => SELECTOR_PSEUDO_FUNC_RE.test(beforeText.slice(0, idx)));
    }

    return false;
  }

  const isPropertyValue =
    /:\s*$/.test(beforeText) || /[\w-]+\s*:\s+/.test(beforeText);
  if (isPropertyValue) return false;

  return openParenIndexes.every(idx =>
    SELECTOR_PSEUDO_FUNC_RE.test(beforeText.slice(0, idx))
  );
};

// Sanitize CSS ID selectors (e.g. `#abc {`, `#abc.foo {`, `#abc:hover {`,
// `:not(#abc) {`, `.wrap > #abc {`) while preserving all CSS/JS/inline hex
// color values (including `@supports (color:var(--token,#def))` and
// `@supports (background:linear-gradient(#abc,#def))`) and exact line numbers.
const sanitizeCssIdSelectors = source => {
  const chars = source.split('');
  let i = 0;
  let quote = null;
  let lastDelimiterPos = -1;

  while (i < chars.length) {
    const ch = chars[i];

    if (quote) {
      if (ch === '\\' && i + 1 < chars.length) {
        i += 2;
      } else {
        if (ch === quote) quote = null;
        i += 1;
      }
    } else if (ch === '"' || ch === "'" || ch === '`') {
      quote = ch;
      i += 1;
    } else if (
      ch === '<' &&
      i + 1 < chars.length &&
      /[A-Za-z/!]/.test(chars[i + 1])
    ) {
      let tagQuote = null;
      i += 1;
      while (i < chars.length) {
        const tch = chars[i];
        if (tagQuote) {
          if (tch === '\\' && i + 1 < chars.length) {
            i += 2;
          } else {
            if (tch === tagQuote) tagQuote = null;
            i += 1;
          }
        } else if (tch === '"' || tch === "'") {
          tagQuote = tch;
          i += 1;
        } else if (tch === '>') {
          i += 1;
          break;
        } else {
          i += 1;
        }
      }
      lastDelimiterPos = i - 1;
    } else if (ch === '{' || ch === '}' || ch === ';') {
      lastDelimiterPos = i;
      i += 1;
    } else if (ch === '#' && (i === 0 || !/[\w-]/.test(chars[i - 1]))) {
      let end = i + 1;
      while (end < chars.length && /[\w-]/.test(chars[end])) {
        end += 1;
      }
      const beforeText = source
        .slice(lastDelimiterPos + 1, i)
        .replace(/"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'/g, '');
      if (
        end > i + 1 &&
        isInSelectorContext(beforeText) &&
        reachesCssRuleBlock(chars, end)
      ) {
        for (let k = i; k < end; k += 1) {
          chars[k] = ' ';
        }
        i = end;
      } else {
        i += 1;
      }
    } else {
      i += 1;
    }
  }

  return chars.join('');
};

const sanitizeForHexColorCheck = source =>
  sanitizeCssIdSelectors(
    sanitizeIdReferences(sanitizeVueSlotShorthands(source))
  );

const isAllowedLegacyPaginationGradient = (relativePath, ruleId, line) => {
  if (ruleId !== 'gradient') {
    return false;
  }
  if (relativePath === PAGINATION_LEGACY_GRADIENT_PATH) {
    // Legacy non-compact branch keeps the pre-Wave-1 fade overlay; the compact
    // Wave 1 branch (checked separately) must remain gradient-free.
    return /^\s*:\s*['"][^'"]*min-h-\[3\.375rem\][^'"]*before:bg-gradient-to-t/.test(
      line
    );
  }
  if (relativePath === EMPTY_STATE_BACKDROP_FADE_PATH) {
    // Backdrop preview fade-out mask over muted placeholder cards.
    return /bg-gradient-to-t from-n-surface-1 from-25% to-transparent/.test(
      line
    );
  }
  return false;
};

const scanSource = (relativePath, source) => {
  const fileViolations = [];
  const cleaned = stripCommentsPreservingLines(source);
  const lines = cleaned.split('\n');
  const hexLines = sanitizeForHexColorCheck(cleaned).split('\n');

  lines.forEach((line, index) => {
    FORBIDDEN_PATTERNS.forEach(rule => {
      const target = rule.id === 'hex-color' ? hexLines[index] : line;
      rule.regex.lastIndex = 0;
      const match = rule.regex.exec(target);
      if (
        match &&
        !isAllowedLegacyPaginationGradient(relativePath, rule.id, line)
      ) {
        fileViolations.push(
          `${relativePath}:${index + 1} — forbidden ${rule.name}: "${match[0]}"`
        );
      }
    });
  });

  // Explicitly guard the compact pagination branch against gradients
  if (relativePath === PAGINATION_LEGACY_GRADIENT_PATH) {
    const compactBranch = cleaned.match(
      /compact\s*\?\s*(['"`])([\s\S]*?)\1\s*:/
    );
    if (compactBranch && /\bbg-gradient-to-[a-z]+\b/.test(compactBranch[2])) {
      fileViolations.push(
        `${relativePath} — forbidden gradient in compact PaginationFooter branch`
      );
    }
  }

  return fileViolations;
};

if (require.main === module) {
  const violations = [];

  GOVERNED_PATHS.forEach(relativePath => {
    const fullPath = path.join(root, relativePath);
    if (!fs.existsSync(fullPath)) {
      violations.push(`Missing governed file: ${relativePath}`);
      return;
    }
    const source = fs.readFileSync(fullPath, 'utf8');
    violations.push(...scanSource(relativePath, source));
  });

  if (violations.length) {
    console.error('OneLink UI Standards v1.0 check failed:');
    console.error(violations.join('\n'));
    process.exit(1);
  }

  console.log(
    `OneLink UI Standards v1.0 check passed (${GOVERNED_PATHS.length} governed files).`
  );
}

module.exports = {
  GOVERNED_PATHS,
  FORBIDDEN_PATTERNS,
  stripCommentsPreservingLines,
  sanitizeVueSlotShorthands,
  sanitizeIdReferences,
  sanitizeCssIdSelectors,
  sanitizeForHexColorCheck,
  scanSource,
};

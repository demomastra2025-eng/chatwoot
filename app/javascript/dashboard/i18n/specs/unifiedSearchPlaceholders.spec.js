import { describe, expect, it } from 'vitest';
import fs from 'node:fs';
import path from 'node:path';

const jsRoot = path.resolve(__dirname, '../../..');
const localeDir = path.resolve(__dirname, '../locale');

const readNested = (filePath, dottedKey) => {
  const data = JSON.parse(fs.readFileSync(filePath, 'utf8'));
  return dottedKey.split('.').reduce((acc, part) => acc?.[part], data);
};

const readDashboardKey = (locale, file, dottedKey) =>
  readNested(path.join(localeDir, locale, file), dottedKey);

const EXPECTED = {
  ru: 'Поиск',
  en: 'Search',
  kk: 'Іздеу',
};

const GOVERNED_KEYS = [
  [
    'whatsappTemplates.json',
    'WHATSAPP_TEMPLATES.MANAGEMENT.SEARCH_PLACEHOLDER',
  ],
  ['whatsappTemplates.json', 'WHATSAPP_TEMPLATES.PICKER.SEARCH_PLACEHOLDER'],
  ['cannedMgmt.json', 'CANNED_MGMT.SEARCH_PLACEHOLDER'],
  ['auditLogs.json', 'AUDIT_LOGS.SEARCH_PLACEHOLDER'],
  ['automation.json', 'AUTOMATION.SEARCH_PLACEHOLDER'],
  ['automation.json', 'AUTOMATION.CONTACT_CONDITION.SEARCH_PLACEHOLDER'],
  ['contact.json', 'CONTACTS_LAYOUT.HEADER.SEARCH_PLACEHOLDER'],
  [
    'contact.json',
    'COMPOSE_NEW_CONVERSATION.FORM.CONTACT_SELECTOR.TAG_INPUT_PLACEHOLDER',
  ],
  ['companies.json', 'COMPANIES.SEARCH_PLACEHOLDER'],
  ['scheduling.json', 'SCHEDULING.PRODUCTS.SEARCH_PLACEHOLDER'],
  ['scheduling.json', 'SCHEDULING.SERVICES.SEARCH_PLACEHOLDER'],
  ['scheduling.json', 'SCHEDULING.SIDEBAR.SEARCH_PLACEHOLDER'],
  ['scheduling.json', 'SCHEDULING.PATIENT_CONTEXT.SEARCH_PATIENT'],
  ['generalSettings.json', 'COMMAND_BAR.SEARCH_PLACEHOLDER'],
  ['chatlist.json', 'CHAT_LIST.LOCAL_SEARCH.INLINE_PLACEHOLDER'],
  ['chatlist.json', 'CHAT_LIST.LOCAL_SEARCH.PLACEHOLDER'],
  ['chatlist.json', 'CHAT_LIST.CALL_JOURNAL.SEARCH_PLACEHOLDER'],
  ['chatlist.json', 'CHAT_LIST.SEARCH.INPUT'],
  ['conversation.json', 'CONVERSATION.SEARCH.PLACEHOLDER'],
  ['search.json', 'SEARCH.INPUT_PLACEHOLDER'],
  ['crm.json', 'CRM.DEALS.LIST.SEARCH_PLACEHOLDER'],
  ['crm.json', 'CRM.TASKS.LIST.SEARCH_PLACEHOLDER'],
  ['inboxMgmt.json', 'INBOX_MGMT.SEARCH_PLACEHOLDER'],
  ['inboxMgmt.json', 'INBOX_MGMT.WHATSAPP_FLOWS.SEARCH_PLACEHOLDER'],
  ['agentMgmt.json', 'AGENT_MGMT.SEARCH_PLACEHOLDER'],
  ['agentMgmt.json', 'AGENT_MGMT.MULTI_SELECTOR.SEARCH.PLACEHOLDER.AGENT'],
  ['agentMgmt.json', 'AGENT_MGMT.MULTI_SELECTOR.SEARCH.PLACEHOLDER.TEAM'],
  ['agentMgmt.json', 'AGENT_MGMT.MULTI_SELECTOR.SEARCH.PLACEHOLDER.INPUT'],
  ['report.json', 'INBOX_REPORTS.SEARCH_INBOX'],
  ['teamsSettings.json', 'TEAMS_SETTINGS.SEARCH_PLACEHOLDER'],
  ['labelsMgmt.json', 'LABEL_MGMT.SEARCH_PLACEHOLDER'],
  ['macros.json', 'MACROS.SEARCH_PLACEHOLDER'],
  ['customRole.json', 'CUSTOM_ROLE.SEARCH_PLACEHOLDER'],
  ['attributesMgmt.json', 'ATTRIBUTES_MGMT.SEARCH_PLACEHOLDER'],
  ['integrations.json', 'CAPTAIN.DOCUMENTS.SEARCH_PLACEHOLDER'],
  ['integrations.json', 'CAPTAIN.RESPONSES.SEARCH_PLACEHOLDER'],
  ['integrations.json', 'INTEGRATION_SETTINGS.LINEAR.LINK.SEARCH'],
  [
    'integrations.json',
    'INTEGRATION_SETTINGS.LINEAR.ADD_OR_LINK.FORM.TEAM.SEARCH',
  ],
  [
    'integrations.json',
    'INTEGRATION_SETTINGS.LINEAR.ADD_OR_LINK.FORM.ASSIGNEE.SEARCH',
  ],
  [
    'integrations.json',
    'INTEGRATION_SETTINGS.LINEAR.ADD_OR_LINK.FORM.PRIORITY.SEARCH',
  ],
  [
    'integrations.json',
    'INTEGRATION_SETTINGS.LINEAR.ADD_OR_LINK.FORM.LABEL.SEARCH',
  ],
  [
    'integrations.json',
    'INTEGRATION_SETTINGS.LINEAR.ADD_OR_LINK.FORM.STATUS.SEARCH',
  ],
  [
    'integrations.json',
    'INTEGRATION_SETTINGS.LINEAR.ADD_OR_LINK.FORM.PROJECT.SEARCH',
  ],
];

const WIDGET_KEYS = [
  'PRE_CHAT_FORM.FIELDS.PHONE_NUMBER.DROPDOWN_SEARCH',
  'EMOJI.PLACEHOLDER',
];

const SUPERADMIN_KEYS = {
  ru: 'DASHBOARD.TOOLBAR.SEARCH_PLACEHOLDER',
  kk: 'HEALTH_MATRIX.TOOLBAR.SEARCH_PLACEHOLDER',
  en: 'HEALTH_MATRIX.TOOLBAR.SEARCH_PLACEHOLDER',
};

describe('Unified search placeholders across ru, en, kk', () => {
  Object.entries(EXPECTED).forEach(([locale, expectedWord]) => {
    it(`uses clean "${expectedWord}" placeholder in ${locale}`, () => {
      GOVERNED_KEYS.forEach(([file, key]) => {
        expect(
          readDashboardKey(locale, file, key),
          `${locale}/${file}:${key}`
        ).toBe(expectedWord);
      });

      const widgetFile = path.join(
        jsRoot,
        'widget/i18n/locale',
        `${locale}.json`
      );
      WIDGET_KEYS.forEach(key => {
        expect(
          readNested(widgetFile, key),
          `widget/${locale}.json:${key}`
        ).toBe(expectedWord);
      });

      const superadminFile = path.join(
        jsRoot,
        'superadmin_pages/i18n',
        `${locale}.json`
      );
      const superadminKey = SUPERADMIN_KEYS[locale];
      expect(
        readNested(superadminFile, superadminKey),
        `superadmin_pages/${locale}.json:${superadminKey}`
      ).toBe(expectedWord);
    });
  });
});

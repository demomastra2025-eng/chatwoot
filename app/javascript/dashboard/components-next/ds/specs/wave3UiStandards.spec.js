import { readFileSync } from 'node:fs';
import path from 'node:path';
import { describe, expect, it, vi } from 'vitest';
import { defineComponent, nextTick, ref } from 'vue';
import { mount } from '@vue/test-utils';
import { createRequire } from 'node:module';

import BaseSettingsHeader from 'dashboard/routes/dashboard/settings/components/BaseSettingsHeader.vue';
import {
  BaseTable,
  BaseTableRow,
  BaseTableCell,
} from 'dashboard/components-next/table';
import SchedulingRecordTable from 'dashboard/components-next/Scheduling/SchedulingRecordTable.vue';
import SchedulingSettingsPage from 'dashboard/routes/dashboard/scheduling/pages/SchedulingSettingsPage.vue';
import ContactsDetailsLayout from 'dashboard/components-next/Contacts/ContactsDetailsLayout.vue';
import CompaniesDetailsLayout from 'dashboard/components-next/Companies/CompaniesDetailsLayout.vue';

const routerPushMock = vi.fn();

vi.mock('vue-router', async importOriginal => {
  const actual = await importOriginal();
  return {
    ...actual,
    useRouter: () => ({ push: routerPushMock, back: vi.fn(), go: vi.fn() }),
    useRoute: () => ({
      name: 'scheduling_settings_index',
      params: { accountId: '1', contactId: '42' },
      query: {},
      fullPath: '/app/accounts/1/settings',
    }),
  };
});

vi.mock('vue-i18n', () => ({
  useI18n: () => ({
    t: key => key,
  }),
}));

const REPO_ROOT = path.resolve(__dirname, '../../../../../..');
const require = createRequire(import.meta.url);
const { GOVERNED_PATHS, scanSource } = require(
  path.join(REPO_ROOT, 'script/design/check-ui-standards.js')
);

const readRepoFile = relPath =>
  readFileSync(path.join(REPO_ROOT, relPath), 'utf8');

describe('OneLink UI Standards v1.0 — Wave 3', () => {
  describe('Pillar 1: Settings wrappers, headers, BaseTable & 2-column responsive forms', () => {
    it('renders BaseSettingsHeader with flush 56px DsPageHeader and wrap-safe title container', () => {
      const wrapper = mount(BaseSettingsHeader, {
        props: {
          title: 'Настройки аккаунта',
          description: 'Основные параметры рабочего пространства',
          searchPlaceholder: 'Поиск...',
        },
        slots: {
          actions: '<button data-test="settings-cta">Добавить</button>',
        },
        global: {
          mocks: { $t: key => key },
          stubs: {
            CustomBrandPolicyWrapper: { template: '<div><slot /></div>' },
            BackButton: true,
          },
        },
      });

      const header = wrapper.get('header');
      expect(header.classes()).toContain('min-h-14');
      expect(header.classes()).toContain('px-6');
      expect(header.classes()).toContain('border-b');
      expect(
        wrapper.get('[data-test-id="ds-page-header-title-wrap"]').classes()
      ).toContain('min-w-[min(100%,12rem)]');
      expect(wrapper.get('h1').text()).toBe('Настройки аккаунта');
      expect(wrapper.get('[data-test="settings-cta"]').exists()).toBe(true);
    });

    it('reactively renders dynamically toggled #actions, #count, and #tabs slots in BaseSettingsHeader after initial mount', async () => {
      const showActions = ref(false);
      const showCount = ref(false);
      const showTabs = ref(false);

      const Host = defineComponent({
        components: { BaseSettingsHeader },
        setup() {
          return { showActions, showCount, showTabs };
        },
        template: `
          <BaseSettingsHeader title="Динамические слоты">
            <template v-if="showCount" #count>
              <span data-test="dynamic-count">42</span>
            </template>
            <template v-if="showActions" #actions>
              <button data-test="dynamic-action">Создать</button>
            </template>
            <template v-if="showTabs" #tabs>
              <div data-test="dynamic-tabs">Вкладки</div>
            </template>
          </BaseSettingsHeader>
        `,
      });

      const wrapper = mount(Host, {
        global: {
          mocks: { $t: key => key },
          stubs: {
            CustomBrandPolicyWrapper: { template: '<div><slot /></div>' },
            BackButton: true,
          },
        },
      });

      expect(wrapper.find('[data-test="dynamic-count"]').exists()).toBe(false);
      expect(wrapper.find('[data-test="dynamic-action"]').exists()).toBe(false);
      expect(wrapper.find('[data-test="dynamic-tabs"]').exists()).toBe(false);

      showCount.value = true;
      showActions.value = true;
      showTabs.value = true;
      await nextTick();

      expect(wrapper.find('[data-test="dynamic-count"]').exists()).toBe(true);
      expect(wrapper.find('[data-test="dynamic-action"]').exists()).toBe(true);
      expect(wrapper.find('[data-test="dynamic-tabs"]').exists()).toBe(true);
    });

    it('renders BaseTable with mobile-safe overflow-x-auto, 36px header, 44px rows, and tabular-nums', () => {
      const wrapper = mount(BaseTable, {
        props: {
          headers: ['Название', 'Количество'],
          items: [{ id: 1, name: 'VIP', count: 42 }],
        },
        slots: {
          row: `
            <template #row="{ items }">
              <BaseTableRow v-for="item in items" :key="item.id" :item="item">
                <BaseTableCell>{{ item.name }}</BaseTableCell>
                <BaseTableCell align="end">{{ item.count }}</BaseTableCell>
              </BaseTableRow>
            </template>
          `,
        },
        global: {
          components: { BaseTableRow, BaseTableCell },
        },
      });

      expect(wrapper.classes()).toContain('overflow-x-auto');
      expect(wrapper.get('thead tr').classes()).toContain('h-9');
      expect(wrapper.get('thead th').classes()).toContain('h-9');
      expect(wrapper.get('tbody tr').classes()).toContain('h-11');
      expect(wrapper.get('tbody td').classes()).toContain('tabular-nums');
    });

    it('uses full-width layout and 2-column responsive grids on core Settings pages while preserving WhatsappReports', () => {
      const gridPages = [
        'app/javascript/dashboard/routes/dashboard/settings/account/Index.vue',
        'app/javascript/dashboard/routes/dashboard/settings/profile/Index.vue',
        'app/javascript/dashboard/routes/dashboard/settings/account/ConversationSettings.vue',
        'app/javascript/dashboard/routes/dashboard/settings/account/Scheduling.vue',
        'app/javascript/dashboard/routes/dashboard/settings/billing/Index.vue',
        'app/javascript/dashboard/routes/dashboard/settings/conversationWorkflow/index.vue',
      ];

      gridPages.forEach(file => {
        const source = readRepoFile(file);
        expect(
          source,
          `${file} should use a responsive two-column grid`
        ).toMatch(
          /(?:lg|xl):grid-cols-(?:2\b|\[minmax\([^)]*\)_minmax\([^)]*\)\])/
        );
        expect(
          source,
          `${file} must not cap width with max-w-5xl`
        ).not.toContain('max-w-5xl');
        expect(source, `${file} must not use rounded-2xl`).not.toContain(
          'rounded-2xl'
        );
      });

      const whatsappReports = readRepoFile(
        'app/javascript/dashboard/routes/dashboard/settings/reports/WhatsappReports.vue'
      );
      expect(whatsappReports).toContain(':full-bleed="false"');
    });
  });

  describe('Pillar 2: Scheduling Settings & unified table geometry', () => {
    it('renders SchedulingSettingsPage with flush 56px DsPageHeader, back button, and full-width body', async () => {
      routerPushMock.mockClear();

      const wrapper = mount(SchedulingSettingsPage, {
        global: {
          stubs: {
            SchedulingAccountSettings: {
              props: {
                embedded: { type: Boolean, default: false },
              },
              template:
                '<div data-testid="scheduling-settings-tab-content" :data-embedded="String(embedded)" />',
            },
          },
        },
      });

      const header = wrapper.get('header');
      expect(header.classes()).toContain('min-h-14');
      expect(header.classes()).toContain('px-6');
      expect(wrapper.html()).not.toContain('max-w-5xl');
      expect(
        wrapper
          .get('[data-testid="scheduling-settings-tab-content"]')
          .attributes('data-embedded')
      ).toBe('true');

      await wrapper
        .get('[data-testid="scheduling-settings-back"]')
        .trigger('click');
      expect(routerPushMock).toHaveBeenCalledWith({
        name: 'scheduling_calendar',
        params: { accountId: '1' },
      });
    });

    it('renders SchedulingRecordTable with overflow-x-auto, 36px header, 44px rows, and tabular-nums', () => {
      const wrapper = mount(SchedulingRecordTable, {
        props: {
          columns: [
            { key: 'name', label: 'Услуга', width: '1fr' },
            { key: 'price', label: 'Цена', align: 'end', width: '120px' },
          ],
          rows: [{ id: 1, name: 'Консультация', price: '15 000 ₸' }],
        },
        global: {
          mocks: { $t: key => key },
        },
      });

      expect(wrapper.classes()).toContain('overflow-x-auto');
      expect(wrapper.get('.grid.border-b').classes()).toContain('min-h-9');
      expect(wrapper.get('.divide-y > .group.grid').classes()).toContain(
        'min-h-11'
      );
      expect(wrapper.get('.divide-y > .group.grid').classes()).toContain(
        'tabular-nums'
      );
    });

    it('keeps all Scheduling Settings pages on unified bg-n-surface-1 without legacy caps or oversized radii', () => {
      const files = [
        'app/javascript/dashboard/routes/dashboard/scheduling/pages/SchedulingSettingsPage.vue',
        'app/javascript/dashboard/routes/dashboard/scheduling/pages/SchedulingServicesPage.vue',
        'app/javascript/dashboard/routes/dashboard/scheduling/pages/SchedulingResourcesPage.vue',
        'app/javascript/dashboard/routes/dashboard/scheduling/pages/SchedulingExceptionsPage.vue',
        'app/javascript/dashboard/routes/dashboard/scheduling/pages/SchedulingNotificationsPage.vue',
        'app/javascript/dashboard/routes/dashboard/scheduling/pages/SchedulingProductsPage.vue',
      ];

      files.forEach(file => {
        const source = readRepoFile(file);
        expect(source, `${file} must use bg-n-surface-1`).toContain(
          'bg-n-surface-1'
        );
        expect(source, `${file} must not use bg-n-slate-2`).not.toContain(
          'bg-n-slate-2'
        );
        expect(source, `${file} must not cap with max-w-5xl`).not.toContain(
          'max-w-5xl'
        );
        expect(source, `${file} must not use rounded-2xl`).not.toContain(
          'rounded-2xl'
        );
        expect(source, `${file} must not use shadow-xl`).not.toContain(
          'shadow-xl'
        );
      });
    });
  });

  describe('Pillar 3: Full-width Contact & Company Detail cards', () => {
    it('renders ContactsDetailsLayout full-width with flush 56px DsPageHeader and #back slot', async () => {
      const wrapper = mount(ContactsDetailsLayout, {
        props: {
          selectedContact: { id: 42, name: 'Алия Серикова', blocked: false },
        },
        slots: {
          default: '<div data-test="contact-card">Details</div>',
          sidebar: '<div data-test="contact-sidebar">Sidebar</div>',
        },
        global: {
          mocks: { $t: key => key },
          stubs: {
            PersonDialogActions: true,
          },
        },
      });

      const header = wrapper.get('header');
      expect(header.classes()).toContain('min-h-14');
      expect(header.classes()).toContain('px-6');
      expect(wrapper.html()).not.toContain('max-w-[40.625rem]');
      expect(wrapper.html()).not.toContain('2xl:ml-56');
      expect(wrapper.get('h1').text()).toBe('Алия Серикова');

      await wrapper.get('[data-testid="contact-detail-back"]').trigger('click');
      expect(wrapper.emitted('goToContactsList')).toHaveLength(1);
    });

    it('renders CompaniesDetailsLayout full-width with flush 56px DsPageHeader and #back slot', async () => {
      const wrapper = mount(CompaniesDetailsLayout, {
        props: {
          breadcrumbItems: [{ label: 'Компании' }, { label: 'ТОО Алматы Мед' }],
        },
        slots: {
          default: '<div data-test="company-card">Details</div>',
          sidebar: '<div data-test="company-sidebar">Sidebar</div>',
        },
      });

      const header = wrapper.get('header');
      expect(header.classes()).toContain('min-h-14');
      expect(header.classes()).toContain('px-6');
      expect(wrapper.html()).not.toContain('max-w-[40.625rem]');
      expect(wrapper.html()).not.toContain('2xl:ml-56');
      expect(wrapper.get('h1').text()).toBe('ТОО Алматы Мед');

      await wrapper.get('[data-testid="company-detail-back"]').trigger('click');
      expect(wrapper.emitted('back')).toHaveLength(1);
    });

    it('uses structured full-width detail cards and tabular-nums in ContactDetails and CompanyProfileCard', () => {
      const contactDetails = readRepoFile(
        'app/javascript/dashboard/components-next/Contacts/Pages/ContactDetails.vue'
      );
      const companyCard = readRepoFile(
        'app/javascript/dashboard/components-next/Companies/CompanyDetail/CompanyProfileCard.vue'
      );

      expect(contactDetails).toContain('xl:grid-cols-2');
      expect(contactDetails).toContain('tabular-nums');
      expect(contactDetails).toContain('border-n-weak');
      expect(companyCard).toContain('xl:grid-cols-12');
      expect(companyCard).toContain('tabular-nums');
      expect(companyCard).toContain('border-n-weak');
    });
  });

  describe('Pillar 4: Design Gate coverage and CI/build wiring', () => {
    it('governs all Wave 3 surfaces in check-ui-standards.js with zero violations', () => {
      const requiredWave3Paths = [
        'app/javascript/dashboard/routes/dashboard/settings/SettingsWrapper.vue',
        'app/javascript/dashboard/routes/dashboard/settings/components/SettingsTabsWrapper.vue',
        'app/javascript/dashboard/routes/dashboard/settings/components/BaseSettingsHeader.vue',
        'app/javascript/dashboard/components-next/table/BaseTable.vue',
        'app/javascript/dashboard/routes/dashboard/settings/account/Index.vue',
        'app/javascript/dashboard/routes/dashboard/settings/profile/Index.vue',
        'app/javascript/dashboard/routes/dashboard/scheduling/pages/SchedulingSettingsPage.vue',
        'app/javascript/dashboard/routes/dashboard/scheduling/pages/SchedulingNotificationsPage.vue',
        'app/javascript/dashboard/routes/dashboard/scheduling/pages/SchedulingProductsPage.vue',
        'app/javascript/dashboard/components-next/Scheduling/SchedulingRecordTable.vue',
        'app/javascript/dashboard/components-next/Contacts/ContactsDetailsLayout.vue',
        'app/javascript/dashboard/components-next/Contacts/Pages/ContactDetails.vue',
        'app/javascript/dashboard/components-next/Companies/CompaniesDetailsLayout.vue',
        'app/javascript/dashboard/components-next/Companies/CompanyDetail/CompanyProfileCard.vue',
      ];

      requiredWave3Paths.forEach(relPath => {
        expect(GOVERNED_PATHS, `${relPath} must be governed`).toContain(
          relPath
        );
        const violations = scanSource(relPath, readRepoFile(relPath));
        expect(violations, `${relPath} must have 0 violations`).toEqual([]);
      });
    });

    it('wires both design gate commands into package.json', () => {
      const pkg = JSON.parse(readRepoFile('package.json'));
      expect(pkg.scripts['design:gate:static']).toBe(
        'node script/design/check-ui-standards.js && node script/design/check-prod-theme.js'
      );
      expect(pkg.scripts['design:gate']).toBe(
        'node script/design/check-ui-standards.js && node script/design/check-prod-theme.js && node script/design/check-unresolved-classes.js'
      );
    });
  });
});

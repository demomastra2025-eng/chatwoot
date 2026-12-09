import { describe, expect, it } from 'vitest';
import { mount } from '@vue/test-utils';
import { createI18n } from 'vue-i18n';

import CompaniesTable from './CompaniesTable.vue';
import enCompanies from 'dashboard/i18n/locale/en/companies.json';
import enDesignSystem from 'dashboard/i18n/locale/en/designSystem.json';

const i18n = createI18n({
  legacy: false,
  locale: 'en',
  messages: {
    en: {
      ...enCompanies,
      ...enDesignSystem,
    },
  },
});

const baseCompanies = [
  {
    id: 11,
    name: 'OneLink Corp',
    domain: 'onelink.kz',
    contactsCount: 14,
    lastActivityAt: Math.floor(Date.now() / 1000) - 3600,
    avatarUrl: '',
  },
  {
    id: 12,
    name: '',
    domain: '',
    contactsCount: 0,
    lastActivityAt: null,
    createdAt: null,
    avatarUrl: '',
  },
];

const mountTable = (props = {}) =>
  mount(CompaniesTable, {
    props: {
      companies: baseCompanies,
      ...props,
    },
    global: {
      plugins: [i18n],
      stubs: {
        Avatar: {
          template:
            '<span data-test-id="avatar" :data-size="size">{{ name }}</span>',
          props: ['name', 'size', 'src'],
        },
      },
    },
  });

describe('CompaniesTable', () => {
  it('renders full-width workspace table identical to Contacts and omits Deals column when API has no deal counts', () => {
    const wrapper = mountTable({ activeCompanyId: 11 });

    const table = wrapper.find('table');
    expect(table.exists()).toBe(true);
    expect(table.classes()).toContain('w-full');

    const headerCells = wrapper.findAll('thead th');
    expect(headerCells[0].classes()).toContain('h-9');
    const headers = headerCells.map(th => th.text().trim());
    expect(headers).toContain('Company');
    expect(headers).toContain('Website / Domain');
    expect(headers).toContain('Contacts');
    expect(headers).toContain('Activity');
    expect(headers).not.toContain('Deals');

    const rows = wrapper.findAll('tbody tr');
    expect(rows).toHaveLength(2);
    expect(rows[0].attributes('data-active')).toBe('true');
    expect(rows[0].find('td').classes()).toContain('h-11');

    const firstAvatar = rows[0].find('[data-test-id="avatar"]');
    expect(firstAvatar.attributes('data-size')).toBe('28');

    const domainLink = rows[0].find('[data-test-id="company-domain-link"]');
    expect(domainLink.attributes('href')).toBe('https://onelink.kz');
    expect(rows[0].text()).toContain('14');
    expect(rows[1].text()).toContain('Unnamed Organization');
  });

  it('shows Deals column only when real dealsCount exists in payload', () => {
    const wrapper = mountTable({
      companies: [
        { ...baseCompanies[0], dealsCount: 3 },
        { ...baseCompanies[1], dealsCount: 0 },
      ],
    });

    const headers = wrapper.findAll('thead th').map(th => th.text().trim());
    expect(headers).toContain('Deals');
    expect(wrapper.findAll('tbody tr')[0].text()).toContain('3');
  });

  it('emits selectCompany, toggleCompany, and sort without bubbling domain link clicks', async () => {
    const wrapper = mountTable();

    await wrapper.find('[data-test-id="company-domain-link"]').trigger('click');
    expect(wrapper.emitted('selectCompany')).toBeFalsy();

    await wrapper.findAll('tbody tr')[0].trigger('click');
    expect(wrapper.emitted('selectCompany')?.[0]?.[0]?.id).toBe(11);

    const checkbox = wrapper.findAll('tbody input[type="checkbox"]')[0];
    await checkbox.setValue(true);
    expect(wrapper.emitted('toggleCompany')).toEqual([
      [{ id: 11, value: true }],
    ]);

    const sortButtons = wrapper.findAll('thead th button');
    await sortButtons[0].trigger('click');
    expect(wrapper.emitted('sort')).toEqual([[{ sort: 'name', order: '-' }]]);
  });

  it('opens preview via keyboard-accessible company name button and renders em-dash when lastActivityAt is null even if createdAt exists', async () => {
    const wrapper = mountTable({
      companies: [
        {
          ...baseCompanies[0],
          lastActivityAt: null,
          createdAt: Math.floor(Date.now() / 1000) - 600,
        },
      ],
    });

    const nameButton = wrapper.find('[data-test-id="company-name-button"]');
    expect(nameButton.exists()).toBe(true);
    expect(nameButton.element.tagName).toBe('BUTTON');
    expect(nameButton.attributes('type')).toBe('button');

    await nameButton.trigger('click');
    expect(wrapper.emitted('selectCompany')).toHaveLength(1);
    expect(wrapper.emitted('selectCompany')?.[0]?.[0]?.id).toBe(11);

    const cells = wrapper.findAll('tbody tr')[0].findAll('td');
    expect(cells[cells.length - 1].text()).toBe('—');
  });
});

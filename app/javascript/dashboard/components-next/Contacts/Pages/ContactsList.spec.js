import { describe, expect, it, vi, beforeEach } from 'vitest';
import { mount } from '@vue/test-utils';
import { createI18n } from 'vue-i18n';

import ContactsList from './ContactsList.vue';
import {
  normalizeContactSortField,
  parseContactSortSettings,
} from '../contactSort';
import enContact from 'dashboard/i18n/locale/en/contact.json';
import enDesignSystem from 'dashboard/i18n/locale/en/designSystem.json';

const mockUseAlert = vi.fn();
const mockCopyTextToClipboard = vi.fn().mockResolvedValue(undefined);

vi.mock('dashboard/composables', () => ({
  useAlert: (...args) => mockUseAlert(...args),
}));

vi.mock('shared/helpers/clipboard', () => ({
  copyTextToClipboard: (...args) => mockCopyTextToClipboard(...args),
}));

const i18n = createI18n({
  legacy: false,
  locale: 'en',
  messages: {
    en: {
      ...enContact,
      ...enDesignSystem,
    },
  },
});

const sampleContacts = [
  {
    id: 101,
    name: 'Amina Nur',
    email: 'amina@onelink.kz',
    phoneNumber: '+77015551122',
    thumbnail: '',
    additionalAttributes: { companyName: 'OneLink Tech' },
    owner: { availableName: 'Aliya', thumbnail: '' },
    lastActivityAt: Math.floor(Date.now() / 1000) - 300,
    contactInboxes: [
      { inbox: { channelType: 'Channel::Whatsapp', medium: 'whatsapp' } },
      { inbox: { channelType: 'Channel::Telegram', medium: '' } },
    ],
  },
  {
    id: 102,
    name: '',
    email: '',
    phoneNumber: '',
    thumbnail: '',
    additionalAttributes: {},
    owner: null,
    lastActivityAt: null,
    createdAt: null,
    contactInboxes: [],
  },
];

const mountList = (props = {}) =>
  mount(ContactsList, {
    props: {
      contacts: sampleContacts,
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

describe('ContactsList', () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  it('renders full-width workspace table with contact columns, 28px avatars, company chip, channels, owner, and tabular-nums', () => {
    const wrapper = mountList({ activeContactId: 101 });

    const table = wrapper.find('table');
    expect(table.exists()).toBe(true);
    expect(table.classes()).toContain('w-full');

    const headerCells = wrapper.findAll('thead th');
    expect(headerCells[0].classes()).toContain('h-9');

    const rows = wrapper.findAll('tbody tr');
    expect(rows).toHaveLength(2);
    expect(rows[0].attributes('data-active')).toBe('true');
    expect(rows[0].find('td').classes()).toContain('h-11');

    const firstAvatar = rows[0].find('[data-test-id="avatar"]');
    expect(firstAvatar.attributes('data-size')).toBe('28');

    const firstRowCells = rows[0].findAll('td');
    // Select checkbox (0), Name (1), Phone (2), Email (3)
    expect(firstRowCells[1].text()).toContain('Amina Nur');
    expect(firstRowCells[1].text()).not.toContain('amina@onelink.kz');
    expect(
      firstRowCells[3].get('[data-test-id="contact-email-cell"]').text()
    ).toBe('amina@onelink.kz');
    expect(rows[0].text()).toContain('+77015551122');
    expect(rows[0].text()).toContain('OneLink Tech');
    expect(rows[0].text()).toContain('Aliya');

    const channelIcons = rows[0].findAll(
      '[data-test-id="contact-channels"] > span'
    );
    expect(channelIcons).toHaveLength(2);
    expect(channelIcons[0].attributes('title')).toBe('WhatsApp');
    expect(channelIcons[1].attributes('title')).toBe('Telegram');

    expect(rows[1].text()).toContain('Unnamed');
    expect(rows[1].text()).toContain('—');
  });

  it('copies phone number without triggering row selection', async () => {
    const wrapper = mountList();

    await wrapper.find('[data-test-id="contact-phone-copy"]').trigger('click');

    expect(mockCopyTextToClipboard).toHaveBeenCalledWith('+77015551122');
    expect(mockUseAlert).toHaveBeenCalledWith(
      enContact.CONTACTS_LAYOUT.TABLE.PHONE_COPIED
    );
    expect(wrapper.emitted('selectContact')).toBeFalsy();
  });

  it('emits filterCompany on company chip click without selecting row', async () => {
    const wrapper = mountList();

    await wrapper
      .find('[data-test-id="contact-company-chip"]')
      .trigger('click');

    expect(wrapper.emitted('filterCompany')).toEqual([['OneLink Tech']]);
    expect(wrapper.emitted('selectContact')).toBeFalsy();
  });

  it('emits selectContact on row click and toggleContact on checkbox click', async () => {
    const wrapper = mountList();

    await wrapper.findAll('tbody tr')[0].trigger('click');
    expect(wrapper.emitted('selectContact')?.[0]?.[0]?.id).toBe(101);

    const checkbox = wrapper.findAll('tbody input[type="checkbox"]')[0];
    await checkbox.setValue(true);
    expect(wrapper.emitted('toggleContact')).toEqual([
      [{ id: 101, value: true }],
    ]);
  });

  it('emits sort when clicking a sortable column header', async () => {
    const wrapper = mountList({
      activeSort: 'last_activity_at',
      activeOrdering: '-',
    });

    const sortButtons = wrapper.findAll('thead th button');
    expect(sortButtons.length).toBeGreaterThanOrEqual(3);
    await sortButtons[0].trigger('click');

    expect(wrapper.emitted('sort')).toEqual([[{ sort: 'name', order: '' }]]);
  });

  it('renders channels from lightweight real API channels payload without contactInboxes', () => {
    const wrapper = mountList({
      contacts: [
        {
          ...sampleContacts[0],
          contactInboxes: undefined,
          channels: [
            {
              id: 10,
              name: 'WhatsApp Sales',
              channelType: 'Channel::Whatsapp',
              medium: 'whatsapp',
            },
            {
              id: 11,
              name: 'Telegram Support',
              channelType: 'Channel::Telegram',
            },
          ],
        },
      ],
    });

    const channelIcons = wrapper.findAll(
      '[data-test-id="contact-channels"] > span'
    );
    expect(channelIcons).toHaveLength(2);
    expect(channelIcons[0].attributes('title')).toBe('WhatsApp');
    expect(channelIcons[1].attributes('title')).toBe('Telegram');
  });

  it('opens preview via keyboard-accessible contact name button and renders em-dash when lastActivityAt is null even if createdAt exists', async () => {
    const wrapper = mountList({
      contacts: [
        {
          ...sampleContacts[0],
          lastActivityAt: null,
          createdAt: Math.floor(Date.now() / 1000) - 600,
        },
      ],
    });

    const nameButton = wrapper.find('[data-test-id="contact-name-button"]');
    expect(nameButton.exists()).toBe(true);
    expect(nameButton.element.tagName).toBe('BUTTON');
    expect(nameButton.attributes('type')).toBe('button');

    await nameButton.trigger('click');
    expect(wrapper.emitted('selectContact')).toHaveLength(1);
    expect(wrapper.emitted('selectContact')?.[0]?.[0]?.id).toBe(101);

    const cells = wrapper.findAll('tbody tr')[0].findAll('td');
    expect(cells[cells.length - 1].text()).toBe('—');
  });

  it('emits real backend sort key company / -company and normalizes legacy company_name settings', async () => {
    const wrapper = mountList({
      activeSort: 'last_activity_at',
      activeOrdering: '-',
    });

    const companyHeaderButton = wrapper
      .findAll('thead th button')
      .find(btn =>
        btn.text().includes(enContact.CONTACTS_LAYOUT.TABLE.COLUMNS.COMPANY)
      );
    expect(companyHeaderButton).toBeTruthy();

    await companyHeaderButton.trigger('click');
    expect(wrapper.emitted('sort')?.[0]).toEqual([
      { sort: 'company', order: '' },
    ]);

    await wrapper.setProps({ activeSort: 'company', activeOrdering: '' });
    await companyHeaderButton.trigger('click');
    expect(wrapper.emitted('sort')?.[1]).toEqual([
      { sort: 'company', order: '-' },
    ]);

    expect(normalizeContactSortField('company_name')).toBe('company');
    expect(parseContactSortSettings('-company_name')).toEqual({
      sort: 'company',
      order: '-',
    });
    expect(parseContactSortSettings('company_name')).toEqual({
      sort: 'company',
      order: '',
    });
  });

  it('renders Twilio SMS and Weixin as two distinct channel badges and never collapses distinct channel types (M-01)', () => {
    const wrapper = mountList({
      contacts: [
        {
          ...sampleContacts[0],
          contactInboxes: undefined,
          channels: [
            {
              id: 20,
              name: 'Twilio Alerts',
              channelType: 'Channel::TwilioSms',
              medium: 'sms',
            },
            {
              id: 21,
              name: 'WeChat Official',
              channelType: 'Channel::Weixin',
            },
          ],
        },
      ],
    });

    const badges = wrapper.findAll('[data-test-id="contact-channels"] > span');
    expect(badges).toHaveLength(2);
    expect(badges[0].attributes('title')).toBe('SMS');
    expect(badges[1].attributes('title')).toBe('WeChat');
    expect(badges[0].find('span').classes()).toContain('i-ri-chat-1-line');
    expect(badges[1].find('span').classes()).toContain('i-ri-wechat-line');

    // Distinct unknown channel types stay separate; identical WhatsApp transports merge
    const mixedWrapper = mountList({
      contacts: [
        {
          ...sampleContacts[0],
          contactInboxes: undefined,
          channels: [
            {
              id: 30,
              name: 'WA Cloud',
              channelType: 'Channel::Whatsapp',
              medium: 'whatsapp',
            },
            {
              id: 31,
              name: 'WA Twilio',
              channelType: 'Channel::TwilioSms',
              medium: 'whatsapp',
            },
            {
              id: 32,
              name: 'Custom A',
              channelType: 'Channel::CustomAlpha',
            },
            {
              id: 33,
              name: 'Custom B',
              channelType: 'Channel::CustomBeta',
            },
          ],
        },
      ],
    });

    const mixedBadges = mixedWrapper.findAll(
      '[data-test-id="contact-channels"] > span'
    );
    expect(mixedBadges).toHaveLength(3);
    expect(mixedBadges.map(el => el.attributes('title'))).toEqual([
      'WhatsApp',
      'CustomAlpha',
      'CustomBeta',
    ]);
  });

  it('uses >= 4.5:1 semantic secondary text color text-n-slate-11 instead of text-n-slate-10 (L-03)', () => {
    const wrapper = mountList();
    expect(wrapper.html()).not.toContain('text-n-slate-10');
    const emailEl = wrapper
      .findAll('span')
      .find(el => el.text() === 'amina@onelink.kz');
    expect(emailEl).toBeTruthy();
    expect(emailEl.classes()).toContain('text-n-slate-11');
  });
});

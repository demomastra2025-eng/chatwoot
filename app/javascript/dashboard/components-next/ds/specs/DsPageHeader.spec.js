import { mount } from '@vue/test-utils';
import { describe, expect, it } from 'vitest';
import { createI18n } from 'vue-i18n';
import DsPageHeader from '../DsPageHeader.vue';
import ContactHeader from 'dashboard/components-next/Contacts/ContactsHeader/ContactHeader.vue';
import ComboBox from 'dashboard/components-next/combobox/ComboBox.vue';
import enContact from 'dashboard/i18n/locale/en/contact.json';
import enDesignSystem from 'dashboard/i18n/locale/en/designSystem.json';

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

describe('DsPageHeader', () => {
  it('renders a full-width 56px header with title, count pill, and border-n-weak', () => {
    const wrapper = mount(DsPageHeader, {
      props: { title: 'Contacts', count: 1284 },
      slots: {
        actions: '<button type="button">Add contact</button>',
      },
    });

    const header = wrapper.get('header');
    expect(header.classes()).toEqual(
      expect.arrayContaining([
        'box-border',
        'min-h-14',
        'w-full',
        'px-6',
        'border-b',
        'border-n-weak',
      ])
    );
    expect(wrapper.get('h1').text()).toBe('Contacts');
    expect(wrapper.get('h1').classes()).toContain('text-heading-1');
    const countBadge = wrapper.get('[data-test-id="ds-page-header-count"]');
    expect(countBadge.text()).toBe('1284');
    expect(countBadge.classes()).toContain('rounded-md');
    expect(countBadge.classes()).not.toContain('rounded-full');
    expect(wrapper.text()).toContain('Add contact');
  });

  it('hides count pill when count is null or empty', () => {
    const wrapper = mount(DsPageHeader, {
      props: { title: 'Companies' },
    });

    expect(wrapper.find('[data-test-id="ds-page-header-count"]').exists()).toBe(
      false
    );
  });

  it('supports title, back, left, center, and actions slots', () => {
    const wrapper = mount(DsPageHeader, {
      props: { title: 'Ignored' },
      slots: {
        back: '<button type="button">Back</button>',
        title: '<span data-test-id="custom-title">Custom</span>',
        left: '<span>Left</span>',
        center: '<span>Center</span>',
        actions: '<span>Actions</span>',
      },
    });

    expect(wrapper.find('h1').exists()).toBe(false);
    expect(wrapper.get('[data-test-id="custom-title"]').text()).toBe('Custom');
    expect(wrapper.text()).toContain('Back');
    expect(wrapper.text()).toContain('Left');
    expect(wrapper.text()).toContain('Center');
    expect(wrapper.text()).toContain('Actions');
  });

  it('gives the title wrapper a wrap-friendly minimum basis so actions wrap before crushing h1 on mobile (VQA-M1 & VQA-M3)', () => {
    const wrapper = mount(DsPageHeader, {
      props: {
        title: 'Уведомления',
        count: 3,
      },
      slots: {
        actions: '<button type="button">Отметить все прочитанными</button>',
      },
    });

    const titleWrap = wrapper.get('[data-test-id="ds-page-header-title-wrap"]');
    expect(titleWrap.classes()).toContain('min-w-[min(100%,12rem)]');
    expect(titleWrap.classes()).toContain('flex-1');
    expect(titleWrap.classes()).not.toContain('min-w-0');
    expect(wrapper.get('h1').classes()).toContain('truncate');
  });

  it('sizes ContactHeader company filter ComboBox trigger to sm (h-8 / 32px) so header stays 56px (L-02)', () => {
    const wrapper = mount(ContactHeader, {
      props: {
        headerTitle: 'Contacts',
        totalItems: 42,
        buttonLabel: 'Message',
        companyFilterOptions: [
          { label: 'All companies', value: '' },
          { label: 'OneLink Corp', value: 'OneLink Corp' },
        ],
      },
      global: {
        plugins: [i18n],
        stubs: {
          ContactSortMenu: { template: '<div />' },
          ContactMoreActions: { template: '<div />' },
          ComposeConversation: {
            template: '<div><slot name="trigger" :toggle="() => {}" /></div>',
          },
          Teleport: true,
        },
      },
    });

    const comboBox = wrapper.findComponent(ComboBox);
    expect(comboBox.exists()).toBe(true);
    expect(comboBox.props('size')).toBe('sm');

    const triggerButton = comboBox.find('button');
    expect(triggerButton.classes()).toContain('h-8');
    expect(triggerButton.classes()).not.toContain('h-10');
    expect(triggerButton.classes()).not.toContain('!py-2.5');
  });
});

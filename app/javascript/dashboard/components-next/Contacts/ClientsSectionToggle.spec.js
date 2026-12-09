import { describe, it, expect } from 'vitest';
import { shallowMount } from '@vue/test-utils';
import ContactHeader from 'dashboard/components-next/Contacts/ContactsHeader/ContactHeader.vue';
import CompanyHeader from 'dashboard/components-next/Companies/CompaniesHeader/CompanyHeader.vue';
import TabBar from 'dashboard/components-next/tabbar/TabBar.vue';

// Contacts and Companies switch only through the «Клиенты» sidebar group.
const mountHeader = component =>
  shallowMount(component, {
    props: { headerTitle: 'Title' },
    global: {
      mocks: { $t: key => key },
      stubs: { DsPageHeader: false },
    },
  });

describe('Clients page headers', () => {
  it.each([
    ['Contacts', ContactHeader],
    ['Companies', CompanyHeader],
  ])('%s header has no internal Contacts/Companies toggle', (_, component) => {
    const wrapper = mountHeader(component);

    expect(wrapper.findAllComponents(TabBar)).toHaveLength(0);
    expect(wrapper.html()).not.toContain('SIDEBAR.COMPANIES');
    expect(wrapper.html()).not.toContain('SIDEBAR.CONTACTS');
    expect(wrapper.text()).toContain('Title');
  });
});

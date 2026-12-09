import { describe, it, expect, vi, beforeEach } from 'vitest';
import { mount, flushPromises } from '@vue/test-utils';
import { createStore } from 'vuex';
import { createI18n } from 'vue-i18n';
import ruContact from 'dashboard/i18n/locale/ru/contact.json';
import ContactsDuplicates from './ContactsDuplicates.vue';
import ContactAPI from 'dashboard/api/contacts';

const mockAlert = vi.fn();
vi.mock('dashboard/composables', () => ({
  useAlert: (...args) => mockAlert(...args),
}));

vi.mock('vue-router', () => ({
  useRoute: () => ({ params: { accountId: '1' } }),
  useRouter: () => ({ push: vi.fn() }),
}));

vi.mock('dashboard/api/contacts', () => ({
  default: {
    getDuplicates: vi.fn(),
    dismissDuplicate: vi.fn(),
  },
}));

const createTestI18n = () =>
  createI18n({
    legacy: false,
    locale: 'ru',
    messages: {
      ru: ruContact,
    },
  });

describe('ContactsDuplicates', () => {
  let mergeAction;
  let store;

  beforeEach(() => {
    mockAlert.mockReset();
    HTMLDialogElement.prototype.showModal = vi.fn();
    HTMLDialogElement.prototype.close = vi.fn();
    mergeAction = vi.fn().mockResolvedValue({});
    store = createStore({
      modules: {
        contacts: {
          namespaced: true,
          actions: {
            merge: mergeAction,
          },
        },
      },
    });

    ContactAPI.getDuplicates.mockResolvedValue({
      data: {
        payload: [
          {
            id: '101-202',
            confidence_score: 98,
            confidence_tier: 'exact',
            primary_match_reason: 'shared_phone',
            match_reasons: ['shared_phone'],
            primary_contact: {
              id: 101,
              name: 'Алия Серикова',
              phone_number: '+77011112233',
              conversations_count: 3,
              appointments_count: 2,
              deals_count: 0,
              call_sessions_count: 0,
            },
            conflicting_contact: {
              id: 202,
              name: 'Алия С.',
              phone_number: '+77011112233',
              conversations_count: 0,
              appointments_count: 0,
              deals_count: 0,
              call_sessions_count: 0,
            },
          },
        ],
      },
    });
    ContactAPI.dismissDuplicate.mockResolvedValue({});
  });

  const mountComponent = () =>
    mount(ContactsDuplicates, {
      global: {
        plugins: [store, createTestI18n()],
      },
    });

  it('renders compact row, collapses non-zero counters into a single pill, and hides zero counters', async () => {
    const wrapper = mountComponent();
    await flushPromises();

    const rows = wrapper.findAll('[data-testid="duplicate-pair-row"]');
    expect(rows).toHaveLength(1);

    const pills = wrapper.findAll('[data-testid="contact-activity-pill"]');
    // Only primary_contact has non-zero activity; conflicting_contact has all zeros so its pill is hidden
    expect(pills).toHaveLength(1);
    expect(pills[0].text()).toBe('Диалоги: 3 · Записи: 2');
    expect(wrapper.text()).not.toContain('Сделки: 0');
    expect(wrapper.text()).not.toContain('Звонки: 0');
  });

  it('allows swapping primary contact and merging with a single Merge button', async () => {
    const wrapper = mountComponent();
    await flushPromises();

    // Swap primary to right contact (id: 202)
    await wrapper.find('[data-testid="swap-primary-btn"]').trigger('click');
    await wrapper.find('[data-testid="merge-pair-btn"]').trigger('click');
    await flushPromises();

    expect(mergeAction).toHaveBeenCalledTimes(1);
    expect(mergeAction.mock.calls[0][1]).toEqual({
      parentId: 202,
      childId: 101,
    });
  });

  it('dismisses duplicate pair when clicking Not duplicate', async () => {
    const wrapper = mountComponent();
    await flushPromises();

    await wrapper.find('[data-testid="dismiss-pair-btn"]').trigger('click');
    await flushPromises();

    expect(ContactAPI.dismissDuplicate).toHaveBeenCalledWith(101, 202);
    expect(wrapper.findAll('[data-testid="duplicate-pair-row"]')).toHaveLength(
      0
    );
  });
  it('renders score, exact counts, and icon-only refresh', async () => {
    const wrapper = mountComponent();
    await flushPromises();
    expect(wrapper.text()).toContain('98%');
    expect(wrapper.text()).toContain('Точные (95%+) (1)');
    const refresh = wrapper.find('button[title="Обновить"]');
    expect(refresh.attributes('type')).toBe('button');
    expect(refresh.text()).toBe('');
    await refresh.trigger('click');
    expect(ContactAPI.getDuplicates).toHaveBeenCalledTimes(2);
  });

  it('requires confirmation before bulk merge', async () => {
    const wrapper = mountComponent();
    await flushPromises();
    const bulk = wrapper
      .findAll('button')
      .find(button => button.text().includes('Объединить все точные'));
    await bulk.trigger('click');
    expect(mergeAction).not.toHaveBeenCalled();
    await wrapper.findComponent({ name: 'Dialog' }).vm.$emit('confirm');
    await flushPromises();
    expect(mergeAction).toHaveBeenCalledTimes(1);
  });
  it('sorts confidence descending and filters exact versus review', async () => {
    const response = await ContactAPI.getDuplicates();
    const exact = response.data.payload[0];
    ContactAPI.getDuplicates.mockResolvedValue({
      data: {
        payload: [
          {
            ...exact,
            id: 'review',
            confidence_score: 50,
            confidence_tier: 'review',
          },
          {
            ...exact,
            id: 'likely',
            confidence_score: 80,
            confidence_tier: 'likely',
          },
          exact,
        ],
      },
    });
    const wrapper = mountComponent();
    await flushPromises();
    expect(
      wrapper.findAll('[data-testid="duplicate-pair-row"]')[0].text()
    ).toContain('98%');
    const tabs = wrapper.findAllComponents({ name: 'TabBar' }).at(-1);
    await tabs.vm.$emit('tabChanged', tabs.props('tabs')[1]);
    expect(wrapper.findAll('[data-testid="duplicate-pair-row"]')).toHaveLength(
      1
    );
    await tabs.vm.$emit('tabChanged', tabs.props('tabs')[2]);
    expect(wrapper.findAll('[data-testid="duplicate-pair-row"]')).toHaveLength(
      2
    );
  });
  it('merges overlapping exact pairs sequentially using the surviving contact', async () => {
    const response = await ContactAPI.getDuplicates();
    const pair = response.data.payload[0];
    ContactAPI.getDuplicates.mockResolvedValue({
      data: {
        payload: [
          pair,
          {
            ...pair,
            id: '202-303',
            primary_contact: pair.conflicting_contact,
            conflicting_contact: { ...pair.conflicting_contact, id: 303 },
          },
        ],
      },
    });
    const wrapper = mountComponent();
    await flushPromises();
    await wrapper.findComponent({ name: 'Dialog' }).vm.$emit('confirm');
    await flushPromises();
    expect(mergeAction.mock.calls.map(call => call[1])).toEqual([
      { parentId: 101, childId: 202 },
      { parentId: 101, childId: 303 },
    ]);
  });

  it('stops bulk merge on a failure and refreshes remaining pairs', async () => {
    const response = await ContactAPI.getDuplicates();
    const pair = response.data.payload[0];
    ContactAPI.getDuplicates.mockResolvedValue({
      data: { payload: [pair, { ...pair, id: 'other' }] },
    });
    mergeAction.mockRejectedValueOnce(new Error('Merge failed'));
    const wrapper = mountComponent();
    await flushPromises();
    await wrapper.findComponent({ name: 'Dialog' }).vm.$emit('confirm');
    await flushPromises();
    expect(mergeAction).toHaveBeenCalledTimes(1);
    expect(mockAlert).toHaveBeenCalledWith('Merge failed');
    expect(wrapper.findAll('[data-testid="duplicate-pair-row"]')).toHaveLength(
      2
    );
  });
  it('has no internal Contacts/Companies toggle, only the duplicate filters', async () => {
    const wrapper = mountComponent();
    await flushPromises();

    const tabBars = wrapper.findAllComponents({ name: 'TabBar' });
    expect(tabBars).toHaveLength(1);
    expect(tabBars[0].props('tabs').map(tab => tab.label)).toEqual([
      'Все',
      'Точные (95%+)',
      'Проверить',
    ]);
    expect(wrapper.text()).not.toContain('Организации');
  });

  it('keeps both contact columns and actions inside the viewport', async () => {
    const wrapper = mountComponent();
    await flushPromises();

    const row = wrapper.find('[data-testid="duplicate-pair-row"]');
    expect(row.classes()).toEqual(
      expect.arrayContaining(['min-w-0', 'flex-col', 'lg:flex-row'])
    );
    expect(row.classes()).not.toContain('flex-wrap');

    const contacts = wrapper.find('[data-testid="duplicate-contacts"]');
    expect(contacts.classes()).toEqual(
      expect.arrayContaining(['min-w-0', 'flex-1', 'flex-col', 'sm:flex-row'])
    );
    ['left', 'right'].forEach(side => {
      const column = wrapper.find(`[data-testid="duplicate-contact-${side}"]`);
      expect(column.classes()).toEqual(
        expect.arrayContaining(['min-w-0', 'flex-1'])
      );
      expect(column.find('button').classes()).toContain('max-w-full');
      expect(column.find('p.text-xs').classes()).toContain('break-words');
    });
    expect(
      wrapper.find('[data-testid="duplicate-pair-actions"]').classes()
    ).toContain('shrink-0');
  });
});

import { mount } from '@vue/test-utils';
import { describe, expect, it, vi } from 'vitest';
import ChatListHeader from './ChatListHeader.vue';

vi.mock('vue-i18n', () => ({
  useI18n: () => ({ t: key => key }),
}));

vi.mock('dashboard/components/EmailSyncButton.vue', () => ({
  default: {
    name: 'EmailSyncButton',
    props: ['inboxId'],
    template:
      '<button data-test-id="email-sync-btn" :data-inbox-id="inboxId" />',
  },
}));

vi.mock(
  'dashboard/components/widgets/conversation/ConversationStatusFilter.vue',
  () => ({
    default: {
      name: 'ConversationStatusFilter',
      props: ['modelValue'],
      emits: ['update:modelValue'],
      template:
        '<select data-testid="conversation-status-filter" :value="modelValue" @change="$emit(\'update:modelValue\', $event.target.value)"><option value="open">open</option><option value="resolved">resolved</option><option value="all">all</option></select>',
    },
  })
);

const mountComponent = (props = {}, slots = {}) =>
  mount(ChatListHeader, {
    props: {
      pageTitle: 'Conversations',
      hasAppliedFilters: false,
      hasActiveFolders: false,
      isOnExpandedLayout: false,
      isFilterOpen: false,
      activeStatus: 'open',
      showStatusFilter: true,
      ...props,
    },
    slots,
    global: {
      mocks: { $t: key => key },
      directives: {
        tooltip: () => {},
      },
    },
  });

describe('ChatListHeader (Compact Top Row + Direct Filter Trigger)', () => {
  it('keeps three consistent actions, calm badges and compact flat search', () => {
    const wrapper = mountComponent({
      showAwaitingReplyAction: true,
      showCallsAction: true,
      awaitingReplyCount: 8,
      missedCallsCount: 1,
    });
    const actions = wrapper.findAllComponents({ name: 'Button' });
    expect(actions).toHaveLength(3);
    actions.forEach(action => {
      expect(action.props('size')).toBe('xs');
      expect(action.props('variant')).toBe('faded');
      expect(action.props('color')).toBe('slate');
      expect(action.classes()).not.toContain('!rounded-xl');
      expect(action.classes()).toContain('rounded-lg');
      expect(action.attributes('type')).toBe('button');
      expect(action.find('.size-3').exists()).toBe(true);
    });
    expect(
      wrapper
        .get('[data-testid="chatlist-awaiting-reply-button"]')
        .element.parentElement.classList.contains('gap-1')
    ).toBe(true);
    const badges = [
      'chatlist-awaiting-reply-badge',
      'chatlist-calls-missed-badge',
    ].map(id => wrapper.get(`[data-testid="${id}"]`));
    expect(new Set(badges.map(badge => badge.attributes('class'))).size).toBe(
      1
    );
    expect(wrapper.findComponent({ name: 'Input' }).props('variant')).toBe(
      'flat'
    );
    expect(
      wrapper.get('[data-testid="chatlist-search-row"]').classes()
    ).toContain('h-8');
  });

  it('renders Status selector on the left of Row 1, compact icon actions on the right, and search input below with inline count slot', async () => {
    const wrapper = mountComponent(
      {
        showAwaitingReplyAction: true,
        awaitingReplyCount: 4,
        showCallsAction: true,
        missedCallsCount: 2,
      },
      {
        'search-count': '<span data-testid="inline-search-count">12</span>',
      }
    );

    const statusSelect = wrapper.get(
      '[data-testid="conversation-status-filter"]'
    );
    await statusSelect.setValue('resolved');
    expect(wrapper.emitted('statusFilterChange')).toEqual([['resolved']]);

    expect(
      wrapper.get('[data-testid="chatlist-awaiting-reply-badge"]').text()
    ).toBe('4');
    expect(
      wrapper.get('[data-testid="chatlist-calls-missed-badge"]').text()
    ).toBe('2');

    await wrapper
      .get('[data-testid="chatlist-awaiting-reply-button"]')
      .trigger('click');
    expect(wrapper.emitted('toggleAwaitingReply')).toHaveLength(1);

    await wrapper.get('[data-testid="chatlist-calls-button"]').trigger('click');
    expect(wrapper.emitted('toggleCalls')).toHaveLength(1);

    expect(
      wrapper.find('[data-testid="chatlist-inline-search-input"]').exists()
    ).toBe(true);
    expect(wrapper.get('[data-testid="inline-search-count"]').text()).toBe(
      '12'
    );
    expect(wrapper.find('h1').exists()).toBe(false);
  });

  it('updates inline search immediately and clears via the × button without shifting layout', async () => {
    const wrapper = mountComponent(
      { localSearchQuery: 'Ivan' },
      { 'search-count': '<span data-testid="search-count-slot">3</span>' }
    );

    expect(wrapper.find('[data-testid="search-count-slot"]').exists()).toBe(
      true
    );
    const clearBtn = wrapper.get(
      '[data-testid="chatlist-inline-search-clear"]'
    );
    await clearBtn.trigger('click');

    expect(wrapper.emitted('update:localSearchQuery')).toEqual([['']]);
  });

  it('emits filtersModal directly on filter button click with no intermediate popover', async () => {
    const wrapper = mountComponent({ isFilterOpen: false });

    const filterBtn = wrapper.get('[data-testid="chatlist-filter-button"]');
    expect(filterBtn.attributes('id')).toBe('toggleConversationFilterButton');
    expect(filterBtn.attributes('aria-expanded')).toBe('false');

    await filterBtn.trigger('click');
    expect(wrapper.emitted('filtersModal')).toHaveLength(1);
    expect(
      wrapper.find('[data-testid="chatlist-filter-popover"]').exists()
    ).toBe(false);
    expect(
      wrapper.find('[data-testid="filter-menu-assignee-row"]').exists()
    ).toBe(false);
    expect(wrapper.find('[data-testid="filter-menu-sort-row"]').exists()).toBe(
      false
    );

    await wrapper.setProps({ isFilterOpen: true });
    expect(filterBtn.attributes('aria-expanded')).toBe('true');
  });

  it('counts only active applied filters and unread filter on the filter indicator badge', () => {
    const cleanWrapper = mountComponent();
    expect(
      cleanWrapper
        .find('[data-testid="chatlist-filter-active-indicator"]')
        .exists()
    ).toBe(false);

    const activeWrapper = mountComponent({
      activeStatus: 'resolved',
      activeUnreadOnly: true,
      hasAppliedFilters: true,
    });
    expect(
      activeWrapper
        .get('[data-testid="chatlist-filter-active-indicator"]')
        .text()
    ).toBe('2');
  });

  it('shows quick Save and Reset icon buttons when advanced filters are applied', async () => {
    const wrapper = mountComponent({
      hasAppliedFilters: true,
    });

    await wrapper
      .get('[data-testid="chatlist-save-folder-button"]')
      .trigger('click');
    expect(wrapper.emitted('addFolders')).toHaveLength(1);

    await wrapper
      .get('[data-testid="chatlist-reset-filters-button"]')
      .trigger('click');
    expect(wrapper.emitted('resetFilters')).toHaveLength(1);
  });

  it('shows saved folder title and quick Delete icon when hasActiveFolders is true', async () => {
    const wrapper = mountComponent({
      pageTitle: 'Мои VIP',
      hasActiveFolders: true,
      showStatusFilter: false,
    });

    expect(wrapper.get('h1').text()).toBe('Мои VIP');
    expect(
      wrapper.find('[data-testid="chatlist-save-folder-button"]').exists()
    ).toBe(false);
    expect(
      wrapper.find('[data-testid="chatlist-reset-filters-button"]').exists()
    ).toBe(false);

    await wrapper
      .get('[data-testid="chatlist-delete-folder-button"]')
      .trigger('click');
    expect(wrapper.emitted('deleteFolders')).toHaveLength(1);

    await wrapper
      .get('[data-testid="chatlist-filter-button"]')
      .trigger('click');
    expect(wrapper.emitted('filtersModal')).toHaveLength(1);
  });

  it('renders a zero-padded visible clear button on typed search and clears via v-model', async () => {
    const wrapper = mountComponent(
      { localSearchQuery: '' },
      { 'search-count': '<span data-testid="search-count-slot">2</span>' }
    );

    expect(
      wrapper.find('[data-testid="chatlist-inline-search-clear"]').exists()
    ).toBe(false);

    const input = wrapper.get(
      'input[data-testid="chatlist-inline-search-input"]'
    );
    await input.setValue('фывфы');
    expect(wrapper.emitted('update:localSearchQuery')).toEqual([['фывфы']]);

    await wrapper.setProps({ localSearchQuery: 'фывфы' });
    const clearBtn = wrapper.get(
      '[data-testid="chatlist-inline-search-clear"]'
    );
    expect(clearBtn.classes()).toContain('p-0');
    expect(clearBtn.classes()).toContain('shrink-0');
    expect(clearBtn.find('.i-lucide-x.shrink-0').exists()).toBe(true);

    await clearBtn.trigger('click');
    expect(wrapper.emitted('update:localSearchQuery').at(-1)).toEqual(['']);
  });

  it('locks top header row height to h-8 across Chats and Calls/Comments modes to prevent layout jump', () => {
    const chatsWrapper = mountComponent({
      pageTitle: 'Conversations',
      showStatusFilter: true,
    });
    const callsWrapper = mountComponent({
      pageTitle: 'Звонки',
      showStatusFilter: false,
      activeCallsStream: true,
    });

    expect(
      chatsWrapper.get('[data-testid="chatlist-header-top-row"]').classes()
    ).toContain('h-8');
    expect(
      callsWrapper.get('[data-testid="chatlist-header-top-row"]').classes()
    ).toContain('h-8');
    expect(
      chatsWrapper.get('[data-testid="chatlist-header"]').classes()
    ).toContain('pt-3');
    expect(
      chatsWrapper.get('[data-testid="chatlist-header"]').classes()
    ).not.toContain('pt-4');
  });

  it('renders EmailSyncButton only when emailSyncInboxId is provided', () => {
    const withoutEmail = mountComponent();
    expect(withoutEmail.find('[data-test-id="email-sync-btn"]').exists()).toBe(
      false
    );

    const withEmail = mountComponent({ emailSyncInboxId: 99 });
    const btn = withEmail.find('[data-test-id="email-sync-btn"]');
    expect(btn.exists()).toBe(true);
    expect(btn.attributes('data-inbox-id')).toBe('99');
  });
});

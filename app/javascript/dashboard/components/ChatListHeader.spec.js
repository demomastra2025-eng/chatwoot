import { mount } from '@vue/test-utils';
import { reactive, ref } from 'vue';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import ChatListHeader from './ChatListHeader.vue';

const mocks = vi.hoisted(() => ({
  uiSettings: null,
  updateUISettings: null,
  store: null,
}));

vi.mock('vue-i18n', () => ({
  useI18n: () => ({ t: key => key }),
}));

vi.mock('dashboard/composables/useUISettings', () => ({
  useUISettings: () => ({
    uiSettings: mocks.uiSettings,
    updateUISettings: mocks.updateUISettings,
  }),
}));

vi.mock('dashboard/composables/store', () => ({
  useStore: () => mocks.store,
  useMapGetter: getter => ({
    get value() {
      return mocks.store.getters[getter];
    },
  }),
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
      activeStatus: 'open',
      activeAssigneeTab: 'all',
      activeSortBy: 'last_activity_at_desc',
      showStatusFilter: true,
      showAssigneeFilter: true,
      ...props,
    },
    slots,
    global: {
      mocks: { $t: key => key },
      directives: {
        tooltip: () => {},
        'on-clickaway': () => {},
      },
      stubs: {
        SelectMenu: {
          name: 'SelectMenu',
          props: ['modelValue', 'options', 'label'],
          emits: ['update:modelValue'],
          template: `
            <select
              :data-label="label"
              :value="modelValue"
              @change="$emit('update:modelValue', $event.target.value)"
            >
              <option v-for="opt in options" :key="opt.value" :value="opt.value">
                {{ opt.label }}
              </option>
            </select>
          `,
        },
      },
    },
  });

describe('ChatListHeader (Compact Top Row + Inline Search Counter)', () => {
  beforeEach(() => {
    mocks.uiSettings = ref({ conversations_filter_by: { status: 'open' } });
    mocks.updateUISettings = vi.fn();
    mocks.store = {
      state: {},
      getters: reactive({
        getChatSortFilter: 'last_activity_at_desc',
      }),
      dispatch: vi.fn(),
    };
  });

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

  it('opens the Filter popover with Assignee (including Unassigned), Sort, and Advanced filters without duplicating Status', async () => {
    const wrapper = mountComponent({
      showAiStatus: true,
    });

    await wrapper
      .get('[data-testid="chatlist-filter-button"]')
      .trigger('click');
    expect(
      wrapper.find('[data-testid="chatlist-filter-popover"]').exists()
    ).toBe(true);
    expect(
      wrapper.find('[data-testid="filter-menu-status-row"]').exists()
    ).toBe(false);

    // Assignee row (includes Unassigned as 1-click radio option)
    expect(
      wrapper.find('[data-testid="filter-menu-assignee-all"]').exists()
    ).toBe(true);
    expect(
      wrapper.find('[data-testid="filter-menu-assignee-me"]').exists()
    ).toBe(true);
    await wrapper
      .get('[data-testid="filter-menu-assignee-unassigned"]')
      .trigger('click');
    expect(wrapper.emitted('assigneeFilterChange')).toEqual([['unassigned']]);

    // Sort row inside Filter popover
    const sortSelect = wrapper.get(
      '[data-testid="filter-menu-sort-row"] select'
    );
    await sortSelect.setValue('created_at_asc');
    expect(wrapper.emitted('basicFilterChange')).toEqual([
      ['created_at_asc', 'sort'],
    ]);
    expect(mocks.store.dispatch).toHaveBeenCalledWith(
      'setChatSortFilter',
      'created_at_asc'
    );

    // Advanced filters button
    await wrapper
      .get('[data-testid="filter-menu-advanced-filters"]')
      .trigger('click');
    expect(wrapper.emitted('filtersModal')).toHaveLength(1);
    expect(
      wrapper
        .get('[data-testid="chatlist-filter-button"]')
        .attributes('aria-expanded')
    ).toBe('false');
  });

  it('counts popover-level active filters (assignee/sort/unread/advanced) without double-counting top-row status', () => {
    const cleanWrapper = mountComponent();
    expect(
      cleanWrapper
        .find('[data-testid="chatlist-filter-active-indicator"]')
        .exists()
    ).toBe(false);

    const activeWrapper = mountComponent({
      activeStatus: 'resolved',
      activeAssigneeTab: 'unassigned',
      activeSortBy: 'created_at_asc',
      hasAppliedFilters: false,
    });
    expect(
      activeWrapper
        .get('[data-testid="chatlist-filter-active-indicator"]')
        .text()
    ).toBe('2');
  });

  it('shows saved folder title and Edit/Delete actions when hasActiveFolders is true', async () => {
    const wrapper = mountComponent({
      pageTitle: 'Мои VIP',
      hasActiveFolders: true,
      showStatusFilter: false,
      showAssigneeFilter: false,
    });

    expect(wrapper.get('h1').text()).toBe('Мои VIP');

    await wrapper
      .get('[data-testid="chatlist-filter-button"]')
      .trigger('click');
    expect(
      wrapper.find('[data-testid="filter-menu-assignee-row"]').exists()
    ).toBe(false);
    expect(
      wrapper.find('[data-testid="filter-menu-delete-folder"]').exists()
    ).toBe(true);
    expect(
      wrapper.find('[data-testid="filter-menu-edit-folder"]').exists()
    ).toBe(true);
    expect(wrapper.find('[data-testid="filter-menu-divider"]').exists()).toBe(
      false
    );
  });

  it('emits a single atomic resetFilters event when Clear all filters is clicked', async () => {
    const wrapper = mountComponent({
      activeStatus: 'resolved',
      activeAssigneeTab: 'unassigned',
      activeSortBy: 'created_at_asc',
      activeUnreadOnly: true,
      hasAppliedFilters: true,
    });

    await wrapper
      .get('[data-testid="chatlist-filter-button"]')
      .trigger('click');
    await wrapper
      .get('[data-testid="filter-menu-reset-filters"]')
      .trigger('click');

    expect(wrapper.emitted('resetFilters')).toHaveLength(1);
    expect(wrapper.emitted('statusFilterChange')).toBeUndefined();
    expect(wrapper.emitted('assigneeFilterChange')).toBeUndefined();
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

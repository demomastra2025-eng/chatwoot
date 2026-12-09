import { flushPromises, mount } from '@vue/test-utils';
import { createPinia } from 'pinia';
import { afterEach, describe, expect, it, vi } from 'vitest';

import chatlistRu from 'dashboard/i18n/locale/ru/chatlist.json';
import contactRu from 'dashboard/i18n/locale/ru/contact.json';
import conversationRu from 'dashboard/i18n/locale/ru/conversation.json';
import schedulingRu from 'dashboard/i18n/locale/ru/scheduling.json';
import SchedulingContactsAPI from 'dashboard/api/scheduling/contacts';
import { useConversationPatientContextStore } from 'dashboard/stores/scheduling/patientContext';
import ConversationHeader from './ConversationHeader.vue';
import { rememberConversationListReturnPath } from 'dashboard/helper/conversationListReturnContext';
import { snoozedReopenTime } from 'dashboard/helper/snoozeHelpers';

const storeState = vi.hoisted(() => ({
  selectedChat: { id: 7, status: 'open' },
  openPanel: vi.fn(),
  routerPush: vi.fn(),
  widgetInbox: false,
  contact: {
    id: 1,
    name: 'Аружан',
    phone_number: '+770****1122',
    thumbnail: '',
    availability_status: 'online',
  },
}));
const routeState = vi.hoisted(() => ({
  name: 'communication_thread_conversation',
}));
const listUrl = vi.hoisted(() => vi.fn());

vi.mock('dashboard/api/scheduling/contacts', () => ({
  default: { patients: vi.fn(), createPatient: vi.fn() },
}));

const translationMessages = {
  ...chatlistRu,
  ...contactRu,
  ...conversationRu,
  ...schedulingRu,
};

const resolveTranslation = key =>
  key
    .split('.')
    .reduce((value, segment) => value?.[segment], translationMessages);

const translate = (key, params = {}) => {
  const raw = resolveTranslation(key);
  if (!raw) return key;
  return Object.entries(params).reduce(
    (str, [k, v]) => str.replace(`{${k}}`, v),
    raw
  );
};

vi.mock('../InboxName.vue', () => ({
  default: {
    props: ['inbox'],
    template: '<div data-test-id="inbox-name">{{ inbox.name }}</div>',
  },
}));
vi.mock('./MoreActions.vue', () => ({
  default: { template: '<div data-test-id="more-actions" />' },
}));
vi.mock('next/avatar/Avatar.vue', () => ({
  default: { template: '<div data-test-id="avatar" />' },
}));
vi.mock('./components/SLACardLabel.vue', () => ({
  default: { template: '<div data-test-id="sla-card-label" />' },
}));

vi.mock('dashboard/helper/URLHelper', () => ({
  conversationListPageURL: (...args) => {
    listUrl(...args);
    return '/app/accounts/530/communication_threads';
  },
  frontendURL: path => `/app/${path}`,
}));

vi.mock('vue-router', () => ({
  useRouter: () => ({ push: storeState.routerPush }),
  useRoute: () => ({
    name: routeState.name,
    params: { communication_thread_id: 7 },
    query: { status: 'open' },
  }),
}));

vi.mock('vuex', () => ({
  createStore: () => ({}),
  useStore: () => ({
    getters: {
      get getSelectedChat() {
        return storeState.selectedChat;
      },
      getCurrentAccountId: 530,
      getCurrentUser: { id: 9 },
      'contacts/getContact': () => storeState.contact,
      'inboxes/getInbox': () => ({ id: 4593, name: '+771****5175' }),
      'inboxes/getInboxes': [{ id: 4593 }, { id: 102 }],
    },
  }),
}));

vi.mock('vue-i18n', () => ({
  useI18n: () => ({ t: translate }),
}));

vi.mock('dashboard/composables/useInbox', () => ({
  useInbox: () => ({ isAWebWidgetInbox: { value: storeState.widgetInbox } }),
}));

vi.mock('dashboard/composables/useConversationSidepanelAvailability', () => ({
  useConversationSidepanelAvailability: () => ({
    openPanel: storeState.openPanel,
  }),
}));

const mountComponent = (props, globalOverrides = {}) =>
  mount(ConversationHeader, {
    props: {
      chat: {
        id: 7,
        is_communication_thread: true,
        meta: { sender: { id: 1, name: 'Аружан' } },
        channels: [
          {
            conversation_id: 11,
            inbox_id: 101,
            inbox_name: 'Business WhatsApp',
            source_id: '+77000001122',
            channel: 'Channel::WhatsappWeb',
            last_activity_at: 100,
          },
          {
            conversation_id: 22,
            inbox_id: 202,
            inbox_name: 'Business Telegram',
            source_id: 'telegram:business-target',
            channel_profile: { username: 'client_login' },
            channel: 'Channel::Telegram',
            last_activity_at: 200,
          },
        ],
      },
      ...props,
    },
    global: {
      ...globalOverrides,
      mocks: { $t: translate },
      stubs: {
        Avatar: { template: '<div data-test-id="avatar" />' },
        InboxName: true,
        MoreActions: { template: '<div data-test-id="more-actions" />' },
        SLACardLabel: true,
        FluentIcon: true,
      },
    },
  });

describe('ConversationHeader', () => {
  afterEach(() => {
    storeState.selectedChat = { id: 7, status: 'open' };
    routeState.name = 'communication_thread_conversation';
    storeState.contact.name = 'Аружан';
    storeState.widgetInbox = false;
    listUrl.mockClear();
    storeState.routerPush.mockClear();
    window.sessionStorage.clear();
    window.history.replaceState({}, '', '/');
  });

  it('returns to the remembered list URL with its filters', async () => {
    rememberConversationListReturnPath({
      accountId: 530,
      threadId: 7,
      path: '/app/accounts/530/custom_view/9/conversations?status=pending&crm_stage_id=20',
    });

    const wrapper = mountComponent({ showBackButton: true });

    await wrapper
      .get('[data-test-id="conversation-header-back"]')
      .trigger('click');
    expect(storeState.routerPush).toHaveBeenCalledWith(
      '/app/accounts/530/custom_view/9/conversations?status=pending&crm_stage_id=20'
    );
  });

  it('falls back to the thread list URL when no list was remembered', async () => {
    const wrapper = mountComponent({ showBackButton: true });

    await wrapper
      .get('[data-test-id="conversation-header-back"]')
      .trigger('click');
    expect(storeState.routerPush).toHaveBeenCalledWith(
      '/app/accounts/530/communication_threads'
    );
  });

  it('ignores a list URL remembered for another thread', async () => {
    rememberConversationListReturnPath({
      accountId: 530,
      threadId: 8,
      path: '/app/accounts/530/custom_view/9/conversations',
    });

    const wrapper = mountComponent({ showBackButton: true });

    await wrapper
      .get('[data-test-id="conversation-header-back"]')
      .trigger('click');
    expect(storeState.routerPush).toHaveBeenCalledWith(
      '/app/accounts/530/communication_threads'
    );
  });

  it.each(['resolved'])(
    'shows non-open %s status badge in the title row and primary identity on row 2',
    status => {
      storeState.selectedChat = { id: 7, status };
      const wrapper = mountComponent();
      const titleRow = wrapper.get(
        '[data-test-id="conversation-header-title-row"]'
      );
      const identityRow = wrapper.get(
        '[data-test-id="conversation-header-identity-row"]'
      );
      expect(identityRow.text()).toContain('+770****1122');
      expect(titleRow.text()).toContain(
        translate(`CHAT_LIST.CHAT_STATUS_FILTER_ITEMS.${status}.TEXT`)
      );
    }
  );

  it.each(['open', 'pending'])(
    'hides the redundant %s status badge',
    status => {
      storeState.selectedChat = { id: 7, status };
      const wrapper = mountComponent();
      expect(
        wrapper
          .find('[data-test-id="conversation-header-status-badge"]')
          .exists()
      ).toBe(false);
      expect(
        wrapper.get('[data-test-id="conversation-header-identity-row"]').text()
      ).toContain('+770****1122');
    }
  );

  it.each([
    'Очень длинное демонстрационное имя контакта для проверки мобильного диалога',
    'Мобильді диалогтың ықшам тақырыбын тексеруге арналған ұзын көрсетілім атауы',
  ])('keeps the full long contact name accessible: %s', name => {
    storeState.contact.name = name;
    const wrapper = mountComponent({ showBackButton: true });
    expect(
      wrapper
        .get('[data-test-id="conversation-header-contact-name"]')
        .attributes('title')
    ).toBe(name);
    expect(
      wrapper.get('[data-test-id="conversation-header-identity-row"]').text()
    ).toContain('+770****1122');
    expect(wrapper.find('[data-test-id="more-actions"]').exists()).toBe(true);
  });

  it('keeps the unverified-session warning accessible next to the contact', () => {
    storeState.widgetInbox = true;
    const wrapper = mountComponent();
    const warning = wrapper.get('[role="img"]');
    expect(warning.attributes('aria-label')).toBe(
      translate('CONVERSATION.UNVERIFIED_SESSION')
    );
  });

  it('shows when a snoozed person wakes up', () => {
    storeState.selectedChat = {
      id: 7,
      status: 'snoozed',
      snoozed_until: '2026-10-30T10:00:00.000Z',
    };

    const wrapper = mountComponent();

    expect(wrapper.text()).toContain(
      `Отложено до ${snoozedReopenTime('2026-10-30T10:00:00.000Z')}`
    );
    expect(wrapper.text()).not.toContain('до следующего ответа');
  });

  it('says the person is snoozed until the next reply when there is no date', () => {
    storeState.selectedChat = { id: 7, status: 'snoozed', snoozed_until: null };

    const wrapper = mountComponent();

    expect(wrapper.text()).toContain('Отложено до следующего ответа');
  });

  it('does not show a snooze date for a person who is not snoozed', () => {
    storeState.selectedChat = {
      id: 7,
      status: 'open',
      snoozed_until: '2026-10-30T10:00:00.000Z',
    };

    const wrapper = mountComponent();

    expect(wrapper.text()).not.toContain('Отложено до');
  });

  it('shows strictly one primary human contact identity instead of target inbox names or double values', () => {
    const wrapper = mountComponent();
    const identity = wrapper.get(
      '[data-test-id="conversation-header-primary-identity"]'
    );

    expect(wrapper.text()).toContain('Аружан');
    expect(identity.text()).toBe('+770****1122');
    expect(wrapper.text()).not.toContain('client_login');
    expect(wrapper.text()).not.toContain('Business Telegram');
    expect(wrapper.text()).not.toContain('Business WhatsApp');
    expect(wrapper.text()).not.toContain('Все каналы');
  });

  it('shows direct conversation contact identity instead of the business inbox name', () => {
    const wrapper = mountComponent({
      chat: {
        id: 627,
        inbox_id: 4593,
        meta: {
          sender: { id: 1, name: 'Аружан' },
          contact_inbox: {
            source_id: '+770****1122',
            channel_profile: { username: 'client_login' },
          },
        },
      },
    });

    expect(wrapper.text()).toContain('Аружан');
    expect(wrapper.text()).toContain('+770****1122');
    expect(wrapper.text()).not.toContain('+771****5175');
    expect(wrapper.find('[data-test-id="inbox-name"]').exists()).toBe(false);
  });

  it('keeps the regular header actions available for communication threads', () => {
    const wrapper = mountComponent();

    expect(wrapper.find('[data-test-id="more-actions"]').exists()).toBe(true);
  });

  it('places resolved dialog status on the first line after the contact name', () => {
    storeState.selectedChat = { id: 7, status: 'resolved' };
    const wrapper = mountComponent();

    const titleRow = wrapper.find(
      '[data-test-id="conversation-header-title-row"]'
    );
    const identityRow = wrapper.find(
      '[data-test-id="conversation-header-identity-row"]'
    );

    expect(titleRow.text()).toContain('Аружан');
    const resolvedLabel = translate(
      'CHAT_LIST.CHAT_STATUS_FILTER_ITEMS.resolved.TEXT'
    );
    expect(titleRow.text()).toContain(resolvedLabel);
    expect(identityRow.text()).not.toContain(resolvedLabel);
  });

  it('renders compact deal and appointment chips with +N counters when multiple items exist', async () => {
    storeState.openPanel.mockClear();
    const wrapper = mountComponent({
      chat: {
        id: 7,
        is_communication_thread: true,
        meta: { sender: { id: 1, name: 'Аружан' } },
        channels: [],
        crm_deal_stages: [
          {
            id: 10,
            pipeline_id: 5,
            pipeline_name: 'Запись',
            name: 'Консультация',
            color: '#22C55E',
          },
          {
            id: 11,
            pipeline_id: 5,
            pipeline_name: 'Запись',
            name: 'Повторный',
            color: '#3B82F6',
          },
        ],
        scheduling_appointment_statuses: [
          { status: 'completed', count: 3 },
          { status: 'scheduled', count: 1 },
        ],
      },
    });

    const contextRow = wrapper.find(
      '[data-test-id="conversation-header-context-row"]'
    );
    const stages = wrapper.find(
      '[data-test-id="conversation-header-crm-stages"]'
    );
    const statuses = wrapper.find(
      '[data-test-id="conversation-header-appointment-statuses"]'
    );

    const titleRow = wrapper.find(
      '[data-test-id="conversation-header-title-row"]'
    );
    const identityRow = wrapper.find(
      '[data-test-id="conversation-header-identity-row"]'
    );
    const stageDot = wrapper.find(
      '[data-test-id="conversation-header-crm-stage-dot"]'
    );

    expect(contextRow.exists()).toBe(true);
    await stages.trigger('click');
    await statuses.trigger('click');
    expect(storeState.openPanel).toHaveBeenNthCalledWith(1, 'deals');
    expect(storeState.openPanel).toHaveBeenNthCalledWith(2, 'appointments');
    expect(
      titleRow.find('[data-test-id="conversation-header-context-row"]').exists()
    ).toBe(true);
    expect(contextRow.text()).not.toContain('CONVERSATION.HEADER');
    expect(stages.text()).not.toContain('Сделка:');
    expect(stages.text()).toContain('Консультация');
    expect(stages.text()).toContain('+1');
    expect(stageDot.exists()).toBe(true);
    expect(stageDot.classes()).toContain('rounded-full');
    expect(stageDot.classes()).not.toContain('w-0.5');
    expect(stages.html()).toContain('background-color: rgb(34, 197, 94)');
    expect(statuses.text()).not.toContain('Запись:');
    expect(statuses.text()).not.toContain('Назначен');
    expect(statuses.text().trim()).toBe('4');
    expect(statuses.html()).toContain('i-lucide-clock');
    expect(statuses.html()).toContain('text-n-slate-10');
    expect(identityRow.exists()).toBe(true);
    expect(identityRow.text()).toContain('+770****1122');
  });

  describe('the empty dialog of a person', () => {
    const draftChat = {
      id: 'draft-5',
      is_draft: true,
      person_contact_id: 5,
      is_communication_thread: true,
      status: null,
      meta: { sender: { id: 1, name: 'Аружан' } },
      channels: [],
    };

    it('shows the person, with no status and no actions of a conversation', () => {
      storeState.selectedChat = draftChat;
      const wrapper = mountComponent({ chat: draftChat });

      expect(wrapper.text()).toContain('Аружан');
      expect(wrapper.find('[data-test-id="more-actions"]').exists()).toBe(
        false
      );
      expect(
        wrapper
          .find('[data-test-id="conversation-header-title-row"] .rounded-full')
          .exists()
      ).toBe(false);
    });

    it('keeps the actions of a conversation on a dialog that exists', () => {
      const wrapper = mountComponent();

      expect(wrapper.find('[data-test-id="more-actions"]').exists()).toBe(true);
    });

    it('goes back to the list of threads from the route of a person', async () => {
      routeState.name = 'communication_thread_contact';
      storeState.selectedChat = draftChat;

      const wrapper = mountComponent({ chat: draftChat, showBackButton: true });
      await wrapper
        .get('[data-test-id="conversation-header-back"]')
        .trigger('click');

      expect(listUrl).toHaveBeenCalledWith(
        expect.objectContaining({ communicationThread: true })
      );
    });
  });

  describe('global patient card switcher tabs above chat (Stage 2)', () => {
    it('renders zero extra patient tabs when only 1 card exists on the dialog', async () => {
      SchedulingContactsAPI.patients.mockResolvedValue({
        data: {
          payload: {
            contact_id: 1,
            patients: [
              {
                id: 1,
                account_id: 530,
                communication_contact_id: 1,
                full_name: 'Аружан',
                is_primary_holder: true,
              },
            ],
          },
        },
      });
      const pinia = createPinia();
      const wrapper = mountComponent({}, { plugins: [pinia] });
      await flushPromises();

      expect(
        wrapper.find('[data-test-id="conversation-patient-tabs"]').exists()
      ).toBe(false);
    });

    it('renders native pill tabs, overflow menu for >3 cards, and globally switches selectedPatient on click', async () => {
      SchedulingContactsAPI.patients.mockResolvedValue({
        data: {
          payload: {
            contact_id: 1,
            patients: [
              {
                id: 1,
                account_id: 530,
                communication_contact_id: 1,
                full_name: 'Алия Серикова',
                is_primary_holder: true,
              },
              {
                id: 2,
                account_id: 530,
                communication_contact_id: 1,
                full_name: 'Серик',
              },
              {
                id: 3,
                account_id: 530,
                communication_contact_id: 1,
                full_name: 'Амина',
              },
              {
                id: 4,
                account_id: 530,
                communication_contact_id: 1,
                full_name: 'Димаш',
              },
            ],
          },
        },
      });
      const pinia = createPinia();
      const wrapper = mountComponent({}, { plugins: [pinia] });
      await flushPromises();

      const tabsBar = wrapper.get('[data-test-id="conversation-patient-tabs"]');
      expect(tabsBar.text()).toContain('Алия Серикова');
      expect(tabsBar.text()).toContain('осн.');
      expect(
        wrapper.get('[data-test-id="patient-tabs-overflow-trigger"]').text()
      ).toContain('Ещё +1');

      const store = useConversationPatientContextStore(pinia);
      await wrapper
        .get('[data-test-id="conversation-patient-tab-2"]')
        .trigger('click');
      expect(store.selectedPatient('530:9:thread:7')?.id).toBe(2);

      await wrapper
        .get('[data-test-id="patient-tabs-overflow-trigger"]')
        .trigger('click');
      await wrapper
        .get('[data-test-id="patient-tabs-overflow-option-4"]')
        .trigger('click');
      expect(store.selectedPatient('530:9:thread:7')?.id).toBe(4);
      expect(
        wrapper.find('[data-test-id="conversation-patient-tab-4"]').exists()
      ).toBe(true);
    });

    it('resolves patient store in production builds where piniaSymbol is an anonymous Symbol()', async () => {
      SchedulingContactsAPI.patients.mockResolvedValue({
        data: {
          payload: {
            contact_id: 1,
            patients: [
              {
                id: 1,
                account_id: 530,
                communication_contact_id: 1,
                full_name: 'Алия',
                is_primary_holder: true,
              },
              {
                id: 2,
                account_id: 530,
                communication_contact_id: 1,
                full_name: 'Арман',
              },
            ],
          },
        },
      });
      const pinia = createPinia();
      const anonSymbol = Symbol();
      const wrapper = mountComponent(
        {},
        {
          provide: { [anonSymbol]: pinia },
        }
      );
      await flushPromises();

      expect(
        wrapper.find('[data-test-id="conversation-patient-tabs"]').exists()
      ).toBe(true);
    });
  });
});

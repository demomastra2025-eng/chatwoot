import { beforeEach, describe, expect, it, vi } from 'vitest';
import { ref } from 'vue';
import { flushPromises, mount } from '@vue/test-utils';
import ContactManageView from './ContactManageView.vue';
import PersonDialogApi from 'dashboard/api/personDialog';
import ContactSharedPhoneAPI from 'dashboard/api/contactSharedPhone';

const mockDispatch = vi.fn();
const mockRouterPush = vi.fn();
const mockRouterBack = vi.fn();
const selectedChatRef = ref({});

const sampleContact = {
  id: 42,
  name: 'Алия Серикова',
  email: 'aliya@example.kz',
  phoneNumber: '+77015550011',
  ownerId: 7,
  owner: { id: 7, availableName: 'Динара' },
  additionalAttributes: {
    companyName: 'OneLink',
    city: 'Almaty',
    countryCode: 'KZ',
    description: 'VIP client',
  },
  customAttributes: {
    vip_tier: 'Gold',
  },
  channels: [
    {
      name: 'WhatsApp',
      channelType: 'Channel::Whatsapp',
      medium: 'whatsapp',
    },
  ],
};

vi.mock('vue-i18n', () => ({
  useI18n: () => ({ t: key => key }),
}));

vi.mock('vue-router', () => ({
  useRoute: () => ({ params: { accountId: '1', contactId: '42' } }),
  useRouter: () => ({ push: mockRouterPush, back: mockRouterBack }),
}));

vi.mock('dashboard/composables/store', () => ({
  useStore: () => ({
    dispatch: mockDispatch,
    getters: {
      'inboxes/getInbox': () => ({ id: 5, channel_type: 'Channel::Whatsapp' }),
      'inboxes/getInboxes': [{ id: 5, channel_type: 'Channel::Whatsapp' }],
    },
  }),
  useMapGetter: key => {
    if (key === 'contacts/getContactById') return ref(() => sampleContact);
    if (key === 'contacts/getUIFlags') {
      return ref({
        isFetchingItem: false,
        isMerging: false,
        isUpdating: false,
      });
    }
    if (key === 'getSelectedChat') return selectedChatRef;
    if (key === 'agents/getVerifiedAgents') {
      return ref([{ id: 7, availableName: 'Динара' }]);
    }
    return ref(null);
  },
}));

vi.mock('dashboard/composables', () => ({
  useAlert: vi.fn(),
}));

vi.mock('dashboard/api/personDialog', () => ({
  default: { show: vi.fn() },
}));

vi.mock('dashboard/api/contactSharedPhone', () => ({
  default: {
    get: vi.fn(),
    promote: vi.fn(),
    dismissHint: vi.fn(),
  },
}));

const mountView = () =>
  mount(ContactManageView, {
    global: {
      mocks: { $t: key => key },
      directives: { tooltip: () => {} },
      stubs: {
        DsPageHeader: {
          props: ['title'],
          template:
            '<header><h1>{{ title }}</h1><slot name="back" /><slot name="actions" /></header>',
        },
        Avatar: { template: '<div data-testid="avatar-stub" />' },
        ContactPhonesManager: {
          template: '<div data-testid="phones-manager-stub" />',
        },
        ContactLabels: { template: '<div data-testid="labels-stub" />' },
        ContactCustomAttributes: {
          props: ['selectedContact'],
          template: '<div data-testid="custom-attributes-stub" />',
        },
        ContactMerge: { template: '<div data-testid="contact-merge-stub" />' },
        ContactsForm: { template: '<div data-testid="contacts-form-stub" />' },
        ConfirmContactDeleteDialog: { template: '<div />' },
        ContactSharedPhoneHint: { template: '<div />' },
        SharedPhonePromotionDialog: { template: '<div />' },
        Policy: { template: '<div><slot /></div>' },
        Dialog: { template: '<div><slot /></div>' },
        Switch: { template: '<input type="checkbox" />' },
        Spinner: { template: '<span data-testid="spinner-stub" />' },
        ConversationBox: {
          name: 'ConversationBox',
          props: ['inboxId', 'isOnExpandedLayout'],
          template:
            '<div data-testid="embedded-conversation-box"><slot /></div>',
        },
        SidepanelSwitch: {
          name: 'SidepanelSwitch',
          props: { hideContact: Boolean },
          template:
            '<div data-testid="sidepanel-switch-stub" :data-hide-contact="String(hideContact)" />',
        },
        ConversationSidebar: {
          name: 'ConversationSidebar',
          props: { currentChat: Object, hideContact: Boolean },
          template:
            '<div data-testid="conversation-sidebar-stub" :data-hide-contact="String(hideContact)" />',
        },
      },
    },
  });

describe('ContactManageView 2-column Contact Card', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    selectedChatRef.value = {};
    ContactSharedPhoneAPI.get.mockResolvedValue({ data: null });
    mockDispatch.mockResolvedValue(undefined);
  });

  it('renders 2-column dossier + live embedded chat without Notes and hides Contact rail button', async () => {
    const thread = {
      id: 777,
      inbox_id: 5,
      contact_id: 42,
      is_communication_thread: true,
    };
    PersonDialogApi.show.mockResolvedValue({
      data: { communication_thread_id: 777 },
    });
    mockDispatch.mockImplementation(async (action, payload) => {
      if (action === 'getCommunicationThread') return thread;
      if (action === 'setActiveChat') {
        selectedChatRef.value = payload.data;
      }
      return undefined;
    });

    const wrapper = mountView();
    await flushPromises();

    // Two-column layout
    expect(
      wrapper.find('[data-testid="contact-two-column-layout"]').exists()
    ).toBe(true);
    expect(
      wrapper.find('[data-testid="contact-dossier-column"]').exists()
    ).toBe(true);
    expect(wrapper.find('[data-testid="contact-chat-column"]').exists()).toBe(
      true
    );

    // Dossier contents and ZERO Notes
    const dossier = wrapper.get('[data-testid="contact-card-dossier"]');
    expect(dossier.text()).toContain('Алия Серикова');
    expect(dossier.text()).toContain('+77015550011');
    expect(dossier.text()).toContain('aliya@example.kz');
    expect(dossier.text()).toContain('OneLink');
    expect(dossier.text()).toContain('Almaty, Kazakhstan');
    expect(dossier.text()).toContain('Динара');
    expect(
      dossier.find('[data-testid="custom-attributes-stub"]').exists()
    ).toBe(true);
    expect(
      dossier.find('[data-testid="contact-card-edit-button"]').exists()
    ).toBe(true);
    expect(
      dossier.find('[data-testid="contact-card-merge-button"]').exists()
    ).toBe(true);
    expect(mockDispatch).not.toHaveBeenCalledWith(
      'contactNotes/get',
      expect.anything()
    );

    // Embedded live chat + rail with hideContact=true
    expect(
      wrapper.find('[data-testid="embedded-conversation-box"]').exists()
    ).toBe(true);
    const rail = wrapper.get('[data-testid="sidepanel-switch-stub"]');
    expect(rail.attributes('data-hide-contact')).toBe('true');
    const sidebar = wrapper.get('[data-testid="conversation-sidebar-stub"]');
    expect(sidebar.attributes('data-hide-contact')).toBe('true');

    wrapper.unmount();
  });

  it('shows clean empty chat state with Start Dialog CTA and keeps right rail available when contact has no thread', async () => {
    PersonDialogApi.show.mockResolvedValue({
      data: { communication_thread_id: null },
    });
    mockDispatch.mockImplementation(async action => {
      if (action === 'openPersonDialog') {
        selectedChatRef.value = {
          id: 'draft-42',
          is_draft: true,
          person_contact_id: 42,
        };
        return { communicationThreadId: null };
      }
      return undefined;
    });

    const wrapper = mountView();
    await flushPromises();

    expect(
      wrapper.find('[data-testid="contact-card-empty-chat"]').exists()
    ).toBe(true);
    expect(
      wrapper
        .find('[data-testid="sidepanel-switch-stub"]')
        .attributes('data-hide-contact')
    ).toBe('true');
    expect(
      wrapper
        .find('[data-testid="conversation-sidebar-stub"]')
        .attributes('data-hide-contact')
    ).toBe('true');

    await wrapper
      .get('[data-testid="contact-card-start-dialog"]')
      .trigger('click');
    await flushPromises();

    expect(mockDispatch).toHaveBeenCalledWith('openPersonDialog', {
      contactId: 42,
    });
    expect(
      wrapper.find('[data-testid="embedded-conversation-box"]').exists()
    ).toBe(true);

    wrapper.unmount();
  });
});

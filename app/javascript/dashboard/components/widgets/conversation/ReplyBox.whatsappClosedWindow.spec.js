import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { shallowMount, flushPromises } from '@vue/test-utils';
import { createStore } from 'vuex';
import { computed, ref } from 'vue';
import { config } from '@vue/test-utils';
import { DirectUpload } from 'activestorage';

import inboxes from 'dashboard/store/modules/inboxes';
import draftMessages from 'dashboard/store/modules/draftMessages';
import { LocalStorage } from 'shared/helpers/localStorage';
import { LOCAL_STORAGE_KEYS } from 'dashboard/constants/localStorage';
import conversationsModule from 'dashboard/store/modules/conversations';
import types from 'dashboard/store/mutation-types';
import PersonDialogApi from 'dashboard/api/personDialog';
import { createI18n } from 'vue-i18n';
import ru from 'dashboard/i18n/locale/ru';
import kk from 'dashboard/i18n/locale/kk';
import WhatsappTemplates from './WhatsappTemplates/Modal.vue';
import { REPLY_EDITOR_MODES } from 'dashboard/components/widgets/WootWriter/constants';
import en from 'dashboard/i18n/locale/en/conversation.json';
import enTemplates from 'dashboard/i18n/locale/en/whatsappTemplates.json';
import ReplyBox from './ReplyBox.vue';
import ReplyBottomPanel from 'dashboard/components/widgets/WootWriter/ReplyBottomPanel.vue';

const FOOTER = en.CONVERSATION.FOOTER;
const PICKER = enTemplates.WHATSAPP_TEMPLATES.PICKER;

// A plain button that renders its label, icon and type: the global NextButton
// stub drops them.
const NextButtonStub = {
  inheritAttrs: false,
  props: ['label', 'icon', 'disabled', 'type'],
  emits: ['click'],
  template: `<button
    v-bind="$attrs"
    :type="type || 'button'"
    :data-icon="icon"
    :disabled="disabled"
    @click="$emit('click')"
  >{{ label }}</button>`,
};
const PassThroughStub = { inheritAttrs: false, template: '<slot />' };
const MessageEditorStub = { template: '<div data-test="message-editor" />' };
const ContentTemplatesStub = {
  props: ['show'],
  template: '<div data-test="content-templates" :data-show="String(show)" />',
};

const initialConversationState = structuredClone(conversationsModule.state);
const mockChat = ref(null);
const mockAccount = ref(97);
const draftMode = ref(REPLY_EDITOR_MODES.REPLY);
const saveDraft = vi.fn();
// every message the reply box tries to send ends up here
const sendMessageAction = vi.fn(() => Promise.resolve({}));

vi.mock('@rails/actioncable', () => ({
  createConsumer: () => ({
    disconnect: vi.fn(),
    subscriptions: { create: vi.fn() },
  }),
}));

vi.mock('activestorage', () => ({
  start: vi.fn(),
  DirectUpload: vi.fn().mockImplementation(() => ({
    create: vi.fn(),
  })),
}));

vi.mock('dashboard/composables/useKeyboardEvents', () => ({
  useKeyboardEvents: vi.fn(),
}));

vi.mock('dashboard/composables/useWhatsappCallInitiation', () => ({
  useWhatsappCallInitiation: () => ({
    canInitiateWhatsappCall: false,
    initiateWhatsappCall: vi.fn(),
    isInitiatingWhatsappCall: false,
  }),
}));

vi.mock('dashboard/composables/useCaptain', () => ({
  useCaptain: () => ({
    processEvent: vi.fn(),
    followUp: vi.fn(),
    currentChat: mockChat,
    conversationId: computed(
      () =>
        mockChat.value?.active_reply_channel_conversation_id ??
        mockChat.value?.id
    ),
    captainTasksEnabled: ref(true),
    draftMessage: ref(''),
    captainTextImprovementEnabled: ref(true),
    startReplySuggestion: vi.fn(),
    getReplySuggestionStatus: vi.fn(() =>
      Promise.resolve({ suggestion: null })
    ),
    cancelReplySuggestion: vi.fn(),
  }),
}));

vi.mock('dashboard/composables', () => ({
  useAlert: vi.fn(),
  useTrack: vi.fn(),
}));

vi.mock('dashboard/composables/useUISettings', () => ({
  useUISettings: () => ({
    uiSettings: ref({}),
    isEditorHotKeyEnabled: () => true,
    fetchSignatureFlagFromUISettings: () => false,
    setQuotedReplyFlagForInbox: vi.fn(),
    fetchQuotedReplyFlagFromUISettings: () => false,
  }),
}));

vi.mock('dashboard/api/captain/tasks', () => ({
  default: {
    feedback: vi.fn(() => Promise.resolve()),
    approveAction: vi.fn(),
    rejectAction: vi.fn(),
  },
}));

const INBOX_ID = 272;

const template = (name, status) => ({
  name,
  language: 'ru',
  status,
  category: 'UTILITY',
  components: [{ type: 'BODY', text: `${name} body` }],
});

// The production case: three templates, all still waiting for WhatsApp.
const THREE_PENDING = [
  template('reminder_24h', 'PENDING'),
  template('reminder_2h', 'PENDING'),
  template('hello', 'PENDING'),
];

const CLOUD_INBOX = {
  id: INBOX_ID,
  channel_type: 'Channel::Whatsapp',
  provider: 'whatsapp_cloud',
};
const TWILIO_INBOX = {
  id: INBOX_ID,
  channel_type: 'Channel::TwilioSms',
  medium: 'whatsapp',
  content_templates: { templates: [] },
};
const WEB_INBOX = { id: INBOX_ID, channel_type: 'Channel::WebWidget' };
const API_INBOX = { id: INBOX_ID, channel_type: 'Channel::Api' };
// 360dialog is the WhatsApp provider called «default»
const DIALOG_360_INBOX = {
  id: INBOX_ID,
  channel_type: 'Channel::Whatsapp',
  provider: 'default',
};
const INSTAGRAM_INBOX_ID = 300;
const INSTAGRAM_INBOX = {
  id: INSTAGRAM_INBOX_ID,
  channel_type: 'Channel::Instagram',
};

const chatOf = canReply => ({
  id: 42,
  inbox_id: INBOX_ID,
  can_reply: canReply,
  meta: { sender: { id: 5 } },
  additional_attributes: {},
});

const buildStore = (
  inbox,
  messageTemplates,
  otherInboxes,
  conversations,
  realtime = false
) =>
  createStore({
    state: { route: { name: 'conversation_through_id' } },
    getters: {
      ...(!realtime && {
        getSelectedChat: () => mockChat.value,
        getConversationById: () => () => null,
        getAllConversations: () => conversations,
        getLastEmailInSelectedChat: () => null,
      }),
      getMessageSignature: () => '',
      getCurrentUser: () => ({ id: 7, name: 'Менеджер' }),
      getCurrentRole: () => 'administrator',
      'globalConfig/get': () => ({}),
      getCurrentAccountId: () => mockAccount.value,
      getCurrentUserID: () => 7,
      'accounts/isFeatureEnabledonAccount': () => () => true,
      'integrations/getUIFlags': () => ({}),
      'contacts/getContact': (_state, getters) => () =>
        getters.getSelectedChat?.meta?.sender,
      'draftMessages/get': () => () => '',
      'draftMessages/getReplyEditorMode': () => draftMode.value,
      'attributes/getAttributesByModel': () => () => [],
    },
    actions: {
      'draftMessages/setReplyEditorMode': (_context, { mode }) => {
        draftMode.value = mode;
      },
      'draftMessages/set': saveDraft,
      'draftMessages/delete': vi.fn(),
      'draftMessages/get': vi.fn(),
      createPendingMessageAndSend: sendMessageAction,
      'contacts/setContact': vi.fn(),
      'conversationLabels/setBulkConversationLabels': vi.fn(),
      'conversationPage/setCurrentPage': vi.fn(),
      'conversationPage/setEndReached': vi.fn(),
      'conversationLabels/setConversationLabel': vi.fn(),
      'conversationStats/get': vi.fn(),
    },
    modules: {
      contacts: {
        namespaced: true,
        mutations: {
          [types.SET_CONTACT_ITEM]: vi.fn(),
          [types.SET_CONTACTS]: vi.fn(),
        },
      },
      ...(realtime && {
        conversations: {
          ...conversationsModule,
          state: () => structuredClone(initialConversationState),
        },
      }),
      // the real inboxes module: which templates are sendable is its rule
      inboxes: {
        ...inboxes,
        state: () => ({
          ...(typeof inboxes.state === 'function'
            ? inboxes.state()
            : inboxes.state),
          records: [
            { ...inbox, message_templates: messageTemplates },
            ...otherInboxes,
          ],
        }),
      },
    },
  });

const renderReplyBox = ({
  inbox = CLOUD_INBOX,
  canReply = false,
  messageTemplates = [],
  chat = chatOf(canReply),
  otherInboxes = [],
  conversations = [],
  withCopilotMenu = false,
  routeName = 'conversation_through_id',
  store = null,
  i18nPlugin = null,
} = {}) => {
  mockChat.value = chat;
  return shallowMount(ReplyBox, {
    attachTo: document.body,
    global: {
      plugins: [
        store ||
          buildStore(inbox, messageTemplates, otherInboxes, conversations),
        ...(i18nPlugin ? [i18nPlugin] : []),
      ],
      directives: { 'on-clickaway': {} },
      mocks: { $route: { name: routeName, query: {} } },
      stubs: {
        NextButton: NextButtonStub,
        Icon: true,
        transition: PassThroughStub,
        Transition: PassThroughStub,
        WootMessageEditor: MessageEditorStub,
        ContentTemplates: ContentTemplatesStub,
        // the real send panel, template modal, list and empty state
        ReplyBottomPanel: false,
        ReplyTopPanel: !withCopilotMenu,
        CopilotMenuBar: !withCopilotMenu,
        DropdownBody: !withCopilotMenu,
        Button: NextButtonStub,
        EditorModeToggle: !withCopilotMenu,
        VoiceCallButton: {
          props: ['label'],
          template: '<button data-test="voice-call">{{ label }}</button>',
        },
        WhatsappTemplates: false,
        TemplatesPicker: false,
        TemplatesEmptyState: false,
        'woot-confirm-modal': true,
      },
    },
  });
};

const mountReplyBox = async options => {
  const wrapper = renderReplyBox(options);
  await flushPromises();
  return wrapper;
};

const alternateWhatsapp = {
  conversation_id: null,
  inbox_id: INBOX_ID,
  inbox_name: 'WhatsApp',
  channel: 'Channel::Whatsapp',
  channel_key: `inbox:${INBOX_ID}`,
  can_reply: false,
  can_send_text: false,
  requires_template: true,
  disabled: false,
};

const alternateWeb = {
  conversation_id: 99,
  inbox_id: INSTAGRAM_INBOX_ID,
  inbox_name: 'Сайт',
  channel: 'Channel::WebWidget',
  channel_key: 'conversation:99',
  can_reply: true,
  can_send_text: true,
  disabled: false,
};

describe.each([
  ['main conversation', 'conversation_through_id'],
  ['appointment dialog', 'scheduling_appointment'],
])('blocked conversation in %s', (_surface, routeName) => {
  let wrapper;
  const locale = config.global.plugins[0].global.locale;

  beforeEach(() => {
    vi.clearAllMocks();
    locale.value = 'ru';
  });

  afterEach(() => {
    wrapper?.unmount();
    locale.value = 'en';
    vi.restoreAllMocks();
  });

  it('offers other channels for a deleted call inbox and sends through the person dialog', async () => {
    vi.spyOn(PersonDialogApi, 'show').mockResolvedValue({
      data: { channels: [alternateWhatsapp, alternateWeb] },
    });
    wrapper = await mountReplyBox({
      routeName,
      chat: {
        ...chatOf(false),
        inbox_id: 4865,
        additional_attributes: { telephony_provider: 'asterisk_analog' },
      },
      otherInboxes: [INSTAGRAM_INBOX],
    });

    expect(PersonDialogApi.show).toHaveBeenCalledWith(5, {
      includeReplyChannels: true,
    });
    expect(wrapper.findComponent({ name: 'Banner' }).exists()).toBe(false);
    expect(wrapper.vm.replyType).toBe(REPLY_EDITOR_MODES.REPLY);
    expect(wrapper.vm.isPrivate).toBe(false);
    expect(
      wrapper.findComponent(ReplyBottomPanel).vm.showReplyChannelMenu
    ).toBe(true);

    wrapper.vm.selectReplyChannel(`inbox:${INBOX_ID}`);
    await flushPromises();
    expect(wrapper.vm.isWhatsappTemplateOnly).toBe(true);
    wrapper.vm.openWhatsappTemplateModal();
    await flushPromises();
    await wrapper.vm.onSendWhatsAppReply(
      {
        templateParams: { name: 'sample' },
      },
      wrapper.vm.whatsappTemplatesSession.token
    );
    expect(sendMessageAction.mock.calls.at(-1)[1]).toMatchObject({
      person_contact_id: 5,
      targetInboxId: INBOX_ID,
      channelKey: `inbox:${INBOX_ID}`,
    });
  });

  it('offers contact editing when no reply channel exists', async () => {
    vi.spyOn(PersonDialogApi, 'show').mockResolvedValue({
      data: { channels: [] },
    });
    wrapper = await mountReplyBox({
      routeName,
      chat: { ...chatOf(false), inbox_id: null },
    });

    expect(wrapper.findComponent({ name: 'Banner' }).exists()).toBe(false);
    expect(wrapper.vm.replyType).toBe(REPLY_EDITOR_MODES.REPLY);
    expect(wrapper.vm.isPrivate).toBe(false);
    expect(wrapper.vm.isEditorDisabled).toBe(true);
    const unavailable = wrapper.find(
      '[data-testid="composer-unavailable-state"]'
    );
    expect(unavailable.exists()).toBe(true);
    expect(unavailable.attributes('data-state-type')).toBe('no_channel');
    expect(unavailable.text()).toContain(
      ru.CONVERSATION.REPLY_BLOCKED.NO_CHANNEL
    );
    const editBtn = wrapper.find(
      '[data-testid="composer-edit-contact-action"]'
    );
    expect(editBtn.exists()).toBe(true);
    await editBtn.trigger('click');
    expect(wrapper.vm.showContactEditModal).toBe(true);
  });

  it('keeps the reply tab and channel selector in a call-only person thread', async () => {
    wrapper = await mountReplyBox({
      routeName,
      chat: {
        ...chatOf(false),
        is_communication_thread: true,
        channels: [
          {
            conversation_id: 42,
            inbox_id: 4865,
            channel: 'Channel::Voice',
            channel_key: 'conversation:42',
            can_reply: true,
            disabled: false,
          },
          alternateWhatsapp,
        ],
      },
    });
    wrapper.vm.selectReplyChannel('conversation:42');
    await flushPromises();

    expect(wrapper.findComponent({ name: 'Banner' }).exists()).toBe(false);
    expect(wrapper.vm.replyType).toBe(REPLY_EDITOR_MODES.REPLY);
    expect(wrapper.vm.isEditorDisabled).toBe(true);
    const voiceState = wrapper.find(
      '[data-testid="composer-unavailable-state"]'
    );
    expect(voiceState.exists()).toBe(true);
    expect(voiceState.attributes('data-state-type')).toBe('voice_call');
    expect(
      wrapper.findComponent(ReplyBottomPanel).vm.showReplyChannelMenu
    ).toBe(true);

    // Private Note tab stays unlocked even on voice call channel.
    wrapper.vm.setReplyMode(REPLY_EDITOR_MODES.NOTE);
    await flushPromises();
    expect(wrapper.vm.isEditorDisabled).toBe(false);
    expect(
      wrapper.find('[data-testid="composer-unavailable-state"]').exists()
    ).toBe(false);

    wrapper.vm.setReplyMode(REPLY_EDITOR_MODES.REPLY);
    await flushPromises();

    wrapper.vm.selectReplyChannel(`inbox:${INBOX_ID}`);
    await flushPromises();
    expect(wrapper.vm.isWhatsappTemplateOnly).toBe(true);
    expect(wrapper.vm.blockedReplyReason).toBeNull();
  });

  it('allows an internal note in an accessible thread with public reply disabled', async () => {
    const channel = {
      conversation_id: 11,
      inbox_id: INBOX_ID,
      channel: 'Channel::WhatsappWeb',
      can_reply: false,
      disabled: true,
    };
    wrapper = await mountReplyBox({
      routeName,
      chat: {
        ...chatOf(false),
        is_communication_thread: true,
        channels: [channel],
      },
    });
    await wrapper.setData({ replyType: REPLY_EDITOR_MODES.NOTE });
    await wrapper.setData({ message: 'Synthetic internal note' });
    expect(wrapper.vm.conversationId).toBe(channel.conversation_id);
    expect(wrapper.vm.isReplyButtonDisabled).toBe(false);
  });

  it('keeps reply available without channels in a person thread', async () => {
    wrapper = await mountReplyBox({
      routeName,
      chat: {
        ...chatOf(false),
        inbox_id: null,
        is_communication_thread: true,
        channels: [],
      },
    });

    expect(wrapper.vm.replyType).toBe(REPLY_EDITOR_MODES.REPLY);
    expect(wrapper.vm.isPrivate).toBe(false);
    expect(wrapper.vm.isEditorDisabled).toBe(true);
    expect(
      wrapper.find('[data-testid="composer-unavailable-state"]').text()
    ).toContain(ru.CONVERSATION.REPLY_BLOCKED.NO_CHANNEL);
    expect(
      wrapper.find('[data-testid="composer-edit-contact-action"]').exists()
    ).toBe(true);
  });
});

const find = selector => document.body.querySelector(selector);
const calmLine = () => find('[data-test-id="whatsapp-template-only-notice"]');
const editor = () => find('[data-test="message-editor"]');
const templateButton = () => find('[data-test-id="reply-template-button"]');
const sendButton = () => find('button[type="submit"]');
// the small icon button of the left side, shown while the window is open
const iconTemplateButton = () =>
  find('button[data-icon="i-ph-whatsapp-logo"]:not([data-test-id])');
const emptyState = () => find('[data-test-id="whatsapp-templates-empty"]');

describe('ReplyBox with a closed WhatsApp window', () => {
  let wrapper;

  beforeEach(() => {
    vi.clearAllMocks();
  });

  afterEach(() => {
    wrapper?.unmount();
    wrapper = null;
  });

  describe('WhatsApp Cloud, nothing approved yet', () => {
    it('explains the closed window and offers the template button', async () => {
      wrapper = await mountReplyBox({ messageTemplates: THREE_PENDING });

      expect(calmLine().textContent).toContain(FOOTER.WHATSAPP_TEMPLATE_ONLY);
      expect(editor()).toBeNull();
      expect(templateButton()).not.toBeNull();
      expect(templateButton().textContent).toContain(FOOTER.TEMPLATE_BUTTON);
      expect(templateButton().disabled).toBe(false);
      // no dead «send» left next to it
      expect(sendButton()).toBeNull();
    });

    it('opens the list with a plain empty state and the review count', async () => {
      wrapper = await mountReplyBox({ messageTemplates: THREE_PENDING });
      expect(wrapper.vm.showWhatsAppTemplatesModal).toBe(false);

      templateButton().click();
      await flushPromises();

      expect(wrapper.vm.showWhatsAppTemplatesModal).toBe(true);
      expect(emptyState().textContent).toContain(PICKER.NO_APPROVED_TEMPLATES);
      expect(emptyState().textContent).toContain(
        PICKER.TEMPLATES_IN_REVIEW.replace('{count}', '3')
      );
      // not one of the waiting templates is offered for sending
      expect(document.body.textContent).not.toContain('reminder_24h');
      expect(document.body.textContent).not.toContain('hello');
      expect(
        find('[data-test-id="whatsapp-templates-settings-link"]').getAttribute(
          'href'
        )
      ).toBe('/app/accounts/97/settings/inboxes/272/whatsapp-templates');
    });

    it('also holds when the template list was never loaded', async () => {
      wrapper = await mountReplyBox({ messageTemplates: undefined });

      expect(calmLine()).not.toBeNull();
      expect(templateButton()).not.toBeNull();
    });
  });

  describe('WhatsApp Cloud, some templates approved', () => {
    it('lists only the approved ones', async () => {
      wrapper = await mountReplyBox({
        messageTemplates: [
          template('order_update', 'APPROVED'),
          template('reminder_24h', 'PENDING'),
          template('old_offer', 'REJECTED'),
        ],
      });

      expect(calmLine()).not.toBeNull();
      expect(templateButton()).not.toBeNull();

      templateButton().click();
      await flushPromises();

      expect(emptyState()).toBeNull();
      expect(document.body.textContent).toContain('order_update');
      expect(document.body.textContent).not.toContain('reminder_24h');
      expect(document.body.textContent).not.toContain('old_offer');
    });
  });

  describe('Twilio WhatsApp', () => {
    it('shows the same line and a template button for its own templates', async () => {
      wrapper = await mountReplyBox({ inbox: TWILIO_INBOX });

      expect(calmLine().textContent).toContain(FOOTER.WHATSAPP_TEMPLATE_ONLY);
      expect(editor()).toBeNull();
      expect(templateButton().textContent).toContain(FOOTER.TEMPLATE_BUTTON);
      expect(sendButton()).toBeNull();
      // one template button, not a second one for the WhatsApp Cloud list
      expect(
        document.body.querySelectorAll('button[data-icon="i-ph-whatsapp-logo"]')
      ).toHaveLength(1);

      templateButton().click();
      await flushPromises();

      expect(wrapper.vm.showContentTemplatesModal).toBe(true);
      expect(wrapper.vm.showWhatsAppTemplatesModal).toBe(false);
    });
  });

  describe('360dialog WhatsApp', () => {
    it('shows the line, the button and the empty state, with no settings link', async () => {
      wrapper = await mountReplyBox({
        inbox: DIALOG_360_INBOX,
        messageTemplates: THREE_PENDING,
      });

      expect(calmLine().textContent).toContain(FOOTER.WHATSAPP_TEMPLATE_ONLY);
      expect(editor()).toBeNull();
      expect(templateButton().textContent).toContain(FOOTER.TEMPLATE_BUTTON);
      expect(sendButton()).toBeNull();

      templateButton().click();
      await flushPromises();

      expect(wrapper.vm.showWhatsAppTemplatesModal).toBe(true);
      expect(emptyState().textContent).toContain(PICKER.NO_APPROVED_TEMPLATES);
      expect(emptyState().textContent).toContain(
        PICKER.TEMPLATES_IN_REVIEW.replace('{count}', '3')
      );
      // the templates page exists only for WhatsApp Cloud inboxes
      expect(
        find('[data-test-id="whatsapp-templates-settings-link"]')
      ).toBeNull();
    });
  });

  describe('approved templates that a conversation cannot send', () => {
    it('does not say that nothing is approved', async () => {
      wrapper = await mountReplyBox({
        messageTemplates: [
          {
            ...template('hidden_offer', 'APPROVED'),
            visible_in_conversation_picker: false,
          },
          template('reminder_24h', 'PENDING'),
        ],
      });

      templateButton().click();
      await flushPromises();

      expect(emptyState().textContent).toContain(PICKER.NO_TEMPLATES_TO_SEND);
      expect(emptyState().textContent).not.toContain(
        PICKER.NO_APPROVED_TEMPLATES
      );
      expect(document.body.textContent).not.toContain('hidden_offer');
    });
  });

  describe('a multi-channel dialog', () => {
    // WhatsApp needs a template; Instagram next to it can still take text
    const threadChat = {
      id: 42,
      inbox_id: INBOX_ID,
      is_communication_thread: true,
      communication_thread_id: 'thread-1',
      can_reply: true,
      meta: { sender: { id: 5 } },
      additional_attributes: {},
      messages: [],
      channels: [
        {
          channel: 'Channel::Whatsapp',
          inbox_id: INBOX_ID,
          conversation_id: 42,
          can_reply: false,
          can_send_text: false,
          requires_template: true,
        },
        {
          channel: 'Channel::Instagram',
          inbox_id: INSTAGRAM_INBOX_ID,
          conversation_id: 43,
          can_reply: true,
          can_send_text: true,
        },
      ],
    };
    const mountThread = async selectedConversationId => {
      const mounted = await mountReplyBox({
        chat: threadChat,
        messageTemplates: THREE_PENDING,
        otherInboxes: [INSTAGRAM_INBOX],
      });
      await mounted.setData({
        selectedReplyConversationId: selectedConversationId,
      });
      await flushPromises();
      return mounted;
    };

    it('asks for a template on the WhatsApp channel and keeps the channel menu', async () => {
      wrapper = await mountThread('42');

      expect(calmLine()).not.toBeNull();
      expect(editor()).toBeNull();
      expect(templateButton()).not.toBeNull();
      expect(sendButton()).toBeNull();
      // the menu to switch to Instagram stays attached to the button
      expect(find('.reply-channel-menu__toggle')).not.toBeNull();

      templateButton().click();
      await flushPromises();

      expect(wrapper.vm.showWhatsAppTemplatesModal).toBe(true);
      expect(emptyState().textContent).toContain(PICKER.NO_APPROVED_TEMPLATES);
    });

    it('lets the agent write freely on the open Instagram channel', async () => {
      wrapper = await mountThread('43');

      expect(calmLine()).toBeNull();
      expect(editor()).not.toBeNull();
      expect(templateButton()).toBeNull();
      expect(sendButton()).not.toBeNull();
      expect(find('.reply-channel-menu__toggle')).not.toBeNull();
    });
  });

  describe('sending while only a template is allowed', () => {
    it('does not send typed text', async () => {
      wrapper = await mountReplyBox({ messageTemplates: THREE_PENDING });
      await wrapper.setData({ message: 'Здравствуйте!' });

      await wrapper.vm.onSendReply();
      await flushPromises();

      expect(sendMessageAction).not.toHaveBeenCalled();
    });

    it('does not send an attachment', async () => {
      wrapper = await mountReplyBox({ messageTemplates: THREE_PENDING });
      await wrapper.setData({
        attachedFiles: [
          { currentChatId: 42, resource: {}, isPrivate: false, thumb: '' },
        ],
      });

      await wrapper.vm.onSendReply();
      await flushPromises();

      expect(sendMessageAction).not.toHaveBeenCalled();
    });

    // the control: the same steps do reach the send action once the window is
    // open, so the two tests above fail for the right reason
    it('does send typed text when the window is open', async () => {
      wrapper = await mountReplyBox({ canReply: true });
      await wrapper.setData({ message: 'Здравствуйте!' });

      await wrapper.vm.onSendReply();
      await flushPromises();

      expect(sendMessageAction).toHaveBeenCalledTimes(1);
    });

    it('still sends the template the agent chose', async () => {
      wrapper = await mountReplyBox({
        messageTemplates: [template('order_update', 'APPROVED')],
      });

      wrapper.vm.openWhatsappTemplateModal();
      await flushPromises();
      await wrapper.vm.onSendWhatsAppReply(
        {
          message: 'order_update body',
          templateParams: { name: 'order_update', language: 'ru' },
        },
        wrapper.vm.whatsappTemplatesSession.token
      );
      await flushPromises();

      expect(sendMessageAction).toHaveBeenCalledTimes(1);
      expect(sendMessageAction.mock.calls[0][1]).toMatchObject({
        conversationId: 42,
        message: 'order_update body',
      });
    });
  });

  describe('the note tab', () => {
    it('keeps the editor for an internal note', async () => {
      wrapper = await mountReplyBox({ messageTemplates: THREE_PENDING });
      expect(calmLine()).not.toBeNull();

      await wrapper.setData({ replyType: REPLY_EDITOR_MODES.NOTE });

      expect(calmLine()).toBeNull();
      expect(editor()).not.toBeNull();
      expect(templateButton()).toBeNull();
      expect(sendButton()).not.toBeNull();
    });
  });

  describe('an open window', () => {
    it('is unchanged: editor and send, no line, no template button without templates', async () => {
      wrapper = await mountReplyBox({ canReply: true });

      expect(calmLine()).toBeNull();
      expect(editor()).not.toBeNull();
      expect(sendButton()).not.toBeNull();
      expect(templateButton()).toBeNull();
      expect(iconTemplateButton()).toBeNull();
    });

    it('is unchanged: the small template button appears with an approved template', async () => {
      wrapper = await mountReplyBox({
        canReply: true,
        messageTemplates: [template('order_update', 'APPROVED')],
      });

      expect(calmLine()).toBeNull();
      expect(editor()).not.toBeNull();
      expect(sendButton()).not.toBeNull();
      expect(templateButton()).toBeNull();
      expect(iconTemplateButton()).not.toBeNull();
      expect(iconTemplateButton().textContent.trim()).toBe('');
    });

    it('does not offer the template button for templates still in review', async () => {
      wrapper = await mountReplyBox({
        canReply: true,
        messageTemplates: THREE_PENDING,
      });

      expect(iconTemplateButton()).toBeNull();
      expect(templateButton()).toBeNull();
    });
  });

  describe('a channel that is not WhatsApp', () => {
    it('keeps the web widget reply box as it was', async () => {
      wrapper = await mountReplyBox({ inbox: WEB_INBOX, canReply: true });

      expect(calmLine()).toBeNull();
      expect(editor()).not.toBeNull();
      expect(sendButton()).not.toBeNull();
      expect(templateButton()).toBeNull();
      expect(iconTemplateButton()).toBeNull();
    });

    it.each([
      ['Instagram', INSTAGRAM_INBOX],
      ['Facebook', { channel_type: 'Channel::FacebookPage' }],
      ['Telegram', { channel_type: 'Channel::Telegram' }],
    ])(
      'shows unified Layer 1 closed-window state (not WA template-only) for closed %s and keeps Private Note unlocked',
      async (_name, inbox) => {
        wrapper = await mountReplyBox({
          inbox: { ...inbox, id: INBOX_ID },
          canReply: false,
          messageTemplates: THREE_PENDING,
        });

        expect(calmLine()).toBeNull();
        expect(templateButton()).toBeNull();
        expect(iconTemplateButton()).toBeNull();
        expect(editor()).toBeNull();
        expect(
          find('[data-testid="composer-unavailable-state"]')
        ).not.toBeNull();
        expect(
          find('[data-testid="composer-unavailable-state"]').getAttribute(
            'data-state-type'
          )
        ).toBe('window_closed');

        await wrapper.setData({ replyType: REPLY_EDITOR_MODES.NOTE });
        expect(find('[data-testid="composer-unavailable-state"]')).toBeNull();
        expect(editor()).not.toBeNull();
      }
    );

    it('shows unified Layer 1 closed-window state for closed WhatsApp Web (personal) and keeps Private Note unlocked', async () => {
      wrapper = await mountReplyBox({
        inbox: { id: INBOX_ID, channel_type: 'Channel::WhatsappWeb' },
        canReply: false,
        messageTemplates: THREE_PENDING,
      });

      expect(calmLine()).toBeNull();
      expect(templateButton()).toBeNull();
      expect(editor()).toBeNull();
      expect(find('[data-testid="composer-unavailable-state"]')).not.toBeNull();

      await wrapper.setData({ replyType: REPLY_EDITOR_MODES.NOTE });
      expect(editor()).not.toBeNull();
    });

    it('shows unified Layer 1 closed-window state for an API inbox with a closed window and keeps Private Note unlocked', async () => {
      wrapper = await mountReplyBox({ inbox: API_INBOX, canReply: false });

      expect(wrapper.vm.isEditorDisabled).toBe(true);
      expect(calmLine()).toBeNull();
      expect(editor()).toBeNull();
      expect(templateButton()).toBeNull();
      expect(find('[data-testid="composer-unavailable-state"]')).not.toBeNull();
      expect(
        find('[data-testid="composer-private-note-action"]')
      ).not.toBeNull();

      await wrapper.setData({ replyType: REPLY_EDITOR_MODES.NOTE });
      expect(wrapper.vm.isEditorDisabled).toBe(false);
      expect(editor()).not.toBeNull();
      expect(sendButton()).not.toBeNull();
    });
  });
});

describe('ReplyBox R2 QA regression fixes (H1, H2, M3, M4, M5)', () => {
  let wrapper;
  const locale = config.global.plugins[0].global.locale;

  beforeEach(() => {
    vi.clearAllMocks();
    mockAccount.value = 1;
    draftMode.value = REPLY_EDITOR_MODES.REPLY;
    locale.value = 'ru';
  });

  afterEach(() => {
    wrapper?.unmount();
    wrapper = null;
    locale.value = 'en';
    vi.restoreAllMocks();
    vi.unstubAllGlobals();
  });

  describe('[H1] private note target conversation on ordinary closed Instagram', () => {
    it('targets the conversation own id when no alternative reply channel exists', async () => {
      vi.spyOn(PersonDialogApi, 'show').mockResolvedValue({
        data: { channels: [] },
      });
      wrapper = await mountReplyBox({
        inbox: INSTAGRAM_INBOX,
        chat: {
          id: 501,
          inbox_id: INSTAGRAM_INBOX_ID,
          can_reply: false,
          meta: { sender: { id: 5 } },
          additional_attributes: {},
        },
      });

      wrapper.vm.setReplyMode(REPLY_EDITOR_MODES.NOTE);
      await flushPromises();
      await wrapper.setData({
        message: 'Internal IG note without alternatives',
      });

      expect(wrapper.vm.isAlternativeReply).toBe(true);
      expect(wrapper.vm.conversationId).toBe(501);
      expect(wrapper.vm.isReplyButtonDisabled).toBe(false);

      await wrapper.vm.confirmOnSendReply();
      await flushPromises();

      expect(sendMessageAction).toHaveBeenCalledTimes(1);
      expect(sendMessageAction.mock.calls[0][1]).toMatchObject({
        conversationId: 501,
        private: true,
        message: 'Internal IG note without alternatives',
      });
      expect(
        sendMessageAction.mock.calls[0][1].person_contact_id
      ).toBeUndefined();
    });

    it('targets the conversation own id (never an alternative channel conversation) when an alternative channel exists', async () => {
      vi.spyOn(PersonDialogApi, 'show').mockResolvedValue({
        data: {
          channels: [
            {
              ...alternateWeb,
              inbox_id: WEB_INBOX.id,
            },
          ],
        },
      });
      wrapper = await mountReplyBox({
        inbox: INSTAGRAM_INBOX,
        otherInboxes: [WEB_INBOX],
        chat: {
          id: 502,
          inbox_id: INSTAGRAM_INBOX_ID,
          can_reply: false,
          meta: { sender: { id: 5 } },
          additional_attributes: {},
        },
      });

      expect(wrapper.vm.activeReplyChannel?.conversation_id).toBe(99);

      wrapper.vm.setReplyMode(REPLY_EDITOR_MODES.NOTE);
      await flushPromises();
      await wrapper.setData({ message: 'Internal IG note with alternative' });

      expect(wrapper.vm.conversationId).toBe(502);
      expect(wrapper.vm.isReplyButtonDisabled).toBe(false);

      await wrapper.vm.confirmOnSendReply();
      await flushPromises();

      expect(sendMessageAction).toHaveBeenCalledTimes(1);
      expect(sendMessageAction.mock.calls[0][1]).toMatchObject({
        conversationId: 502,
        private: true,
        message: 'Internal IG note with alternative',
      });
      expect(sendMessageAction.mock.calls[0][1].conversationId).not.toBe(99);
      expect(
        sendMessageAction.mock.calls[0][1].person_contact_id
      ).toBeUndefined();
    });
  });

  describe('[H2] async file upload isolation across Private Note and Public Reply tabs', () => {
    it('does not attach a Private Note FileReader upload that completes after switching to Public Reply, and restores it back in Private Note', async () => {
      const pendingReaders = [];
      function DeferredFileReader() {
        this.readAsDataURL = () => {
          this.result = 'data:text/plain;base64,c2VjcmV0';
          pendingReaders.push(this);
        };
      }
      vi.stubGlobal('FileReader', DeferredFileReader);

      wrapper = await mountReplyBox({
        inbox: WEB_INBOX,
        canReply: true,
      });

      wrapper.vm.setReplyMode(REPLY_EDITOR_MODES.NOTE);
      await flushPromises();

      const secretFile = new File(['secret'], 'secret-note.pdf', {
        type: 'application/pdf',
      });
      wrapper.vm.onIndirectFileUpload({
        name: 'secret-note.pdf',
        type: 'application/pdf',
        size: 128,
        file: secretFile,
      });

      // Switch to Public Reply BEFORE FileReader finishes reading.
      wrapper.vm.setReplyMode(REPLY_EDITOR_MODES.REPLY);
      await flushPromises();

      expect(pendingReaders).toHaveLength(1);
      pendingReaders[0].onload?.();
      pendingReaders[0].onloadend?.();
      await flushPromises();

      // Public Reply must stay clean and send 0 files.
      expect(wrapper.vm.attachedFiles).toHaveLength(0);
      await wrapper.setData({ message: 'Public hello' });
      await wrapper.vm.confirmOnSendReply();
      await flushPromises();

      expect(sendMessageAction).toHaveBeenCalledTimes(1);
      expect(sendMessageAction.mock.calls[0][1]).toMatchObject({
        private: false,
        message: 'Public hello',
      });
      expect(sendMessageAction.mock.calls[0][1].files).toBeUndefined();

      // Switching back to Private Note restores the attachment for that draft.
      wrapper.vm.setReplyMode(REPLY_EDITOR_MODES.NOTE);
      await flushPromises();

      expect(wrapper.vm.attachedFiles).toHaveLength(1);
      expect(wrapper.vm.attachedFiles[0]).toMatchObject({
        isPrivate: true,
        currentChatId: 42,
      });
    });

    it('preserves completed Private Note attachments when toggling to Public Reply and back', async () => {
      function ImmediateFileReader() {
        this.readAsDataURL = () => {
          this.result = 'data:application/pdf;base64,MQ==';
          this.onload?.();
          this.onloadend?.();
        };
      }
      vi.stubGlobal('FileReader', ImmediateFileReader);

      wrapper = await mountReplyBox({
        inbox: WEB_INBOX,
        canReply: true,
      });

      wrapper.vm.setReplyMode(REPLY_EDITOR_MODES.NOTE);
      await flushPromises();

      const noteFile = new File(['note'], 'note.pdf', {
        type: 'application/pdf',
      });
      wrapper.vm.onIndirectFileUpload({
        name: 'note.pdf',
        type: 'application/pdf',
        size: 64,
        file: noteFile,
      });
      await flushPromises();

      expect(wrapper.vm.attachedFiles).toHaveLength(1);

      wrapper.vm.setReplyMode(REPLY_EDITOR_MODES.REPLY);
      await flushPromises();
      expect(wrapper.vm.attachedFiles).toHaveLength(0);

      wrapper.vm.setReplyMode(REPLY_EDITOR_MODES.NOTE);
      await flushPromises();
      expect(wrapper.vm.attachedFiles).toHaveLength(1);
      expect(wrapper.vm.attachedFiles[0].isPrivate).toBe(true);
    });
  });

  describe('[M3] private note saving in existing communication thread with no channels', () => {
    it('resolves a linked conversation save target and sends a private note when channels is empty', async () => {
      wrapper = await mountReplyBox({
        chat: {
          ...chatOf(false),
          id: 700,
          inbox_id: null,
          is_communication_thread: true,
          conversation_ids: [88],
          channels: [],
          messages: [],
        },
      });

      wrapper.vm.setReplyMode(REPLY_EDITOR_MODES.NOTE);
      await flushPromises();
      await wrapper.setData({
        message: 'Private note on thread without channels',
      });

      expect(wrapper.vm.isPrivateNoteUnavailable).toBe(false);
      expect(wrapper.vm.isEditorDisabled).toBe(false);
      expect(wrapper.vm.conversationId).toBe(88);
      expect(wrapper.vm.isReplyButtonDisabled).toBe(false);

      await wrapper.vm.confirmOnSendReply();
      await flushPromises();

      expect(sendMessageAction).toHaveBeenCalledTimes(1);
      expect(sendMessageAction.mock.calls[0][1]).toMatchObject({
        conversationId: 88,
        private: true,
        message: 'Private note on thread without channels',
      });
    });

    it('shows a clear reason and preserves the draft when an existing thread has genuinely no save target', async () => {
      wrapper = await mountReplyBox({
        chat: {
          ...chatOf(false),
          id: 701,
          inbox_id: null,
          is_communication_thread: true,
          conversation_ids: [],
          channels: [],
          messages: [],
        },
      });

      wrapper.vm.setReplyMode(REPLY_EDITOR_MODES.NOTE);
      await flushPromises();
      await wrapper.setData({ message: 'Unsent draft to preserve' });

      expect(wrapper.vm.isPrivateNoteUnavailable).toBe(true);
      expect(wrapper.vm.isEditorDisabled).toBe(true);
      expect(wrapper.vm.isReplyButtonDisabled).toBe(true);
      const unavailable = find('[data-testid="composer-unavailable-state"]');
      expect(unavailable).not.toBeNull();
      expect(unavailable.getAttribute('data-state-type')).toBe(
        'private_note_unavailable'
      );
      expect(unavailable.textContent).toContain(
        ru.CONVERSATION.COMPOSER_STATE.PRIVATE_NOTE_UNAVAILABLE
      );

      await wrapper.vm.confirmOnSendReply();
      await wrapper.vm.sendMessage({
        conversationId: null,
        private: true,
        message: 'Unsent draft to preserve',
      });
      await flushPromises();

      expect(sendMessageAction).not.toHaveBeenCalled();
      expect(wrapper.vm.message).toBe('Unsent draft to preserve');
    });
  });

  describe('[M4] WhatsApp reauthorization_required separated from 24h template picker', () => {
    it('shows reauthorization_required instead of template picker when thread WA channel has reauthorization_required: true and requires_template: false', async () => {
      wrapper = await mountReplyBox({
        inbox: CLOUD_INBOX,
        messageTemplates: [template('order_update', 'APPROVED')],
        chat: {
          ...chatOf(false),
          id: 800,
          is_communication_thread: true,
          conversation_ids: [81],
          channels: [
            {
              conversation_id: 81,
              inbox_id: INBOX_ID,
              inbox_name: 'WhatsApp Sales',
              channel: 'Channel::Whatsapp',
              channel_key: 'conversation:81',
              can_reply: false,
              can_send_text: false,
              requires_template: false,
              reauthorization_required: true,
              disabled: true,
              disabled_reason: 'reauthorization_required',
              last_activity_at: 1710000400,
              primary: true,
            },
          ],
        },
      });

      expect(wrapper.vm.isSelectedChannelReauthorizationRequired).toBe(true);
      expect(wrapper.vm.isWhatsappTemplateOnly).toBe(false);
      expect(wrapper.vm.showWhatsappTemplates).toBe(false);
      expect(templateButton()).toBeNull();
      expect(calmLine()).toBeNull();

      const unavailable = find('[data-testid="composer-unavailable-state"]');
      expect(unavailable).not.toBeNull();
      expect(unavailable.getAttribute('data-state-type')).toBe(
        'reauthorization_required'
      );
      expect(unavailable.textContent).toContain('WhatsApp Sales');
    });

    it('keeps ordinary Cloud and Twilio WhatsApp 24h closed window template picker intact when healthy', async () => {
      wrapper = await mountReplyBox({
        inbox: CLOUD_INBOX,
        canReply: false,
        messageTemplates: [template('order_update', 'APPROVED')],
      });
      expect(wrapper.vm.isWhatsappTemplateOnly).toBe(true);
      expect(templateButton()).not.toBeNull();
      expect(calmLine()).not.toBeNull();

      wrapper.unmount();

      wrapper = await mountReplyBox({
        inbox: TWILIO_INBOX,
        canReply: false,
      });
      expect(wrapper.vm.isWhatsappTemplateOnly).toBe(true);
      expect(templateButton()).not.toBeNull();
    });

    it('does not offer template picker on ordinary WhatsApp conversation when inbox requires reauthorization', async () => {
      wrapper = await mountReplyBox({
        inbox: {
          ...CLOUD_INBOX,
          name: 'WhatsApp Main',
          reauthorization_required: true,
        },
        canReply: false,
        messageTemplates: [template('order_update', 'APPROVED')],
      });

      expect(wrapper.vm.isSelectedChannelReauthorizationRequired).toBe(true);
      expect(wrapper.vm.isWhatsappTemplateOnly).toBe(false);
      expect(templateButton()).toBeNull();
      expect(
        find('[data-testid="composer-unavailable-state"]')?.getAttribute(
          'data-state-type'
        )
      ).toBe('reauthorization_required');
    });
  });

  describe('[M5] context accuracy in restricted voice and thread social states', () => {
    it('includes phone number in voice call state and omits channel switch copy when no alternative channel exists', async () => {
      const voiceInbox = {
        id: 601,
        channel_type: 'Channel::Voice',
        name: 'Sipuni',
      };
      wrapper = await mountReplyBox({
        inbox: voiceInbox,
        chat: {
          id: 901,
          inbox_id: 601,
          is_communication_thread: true,
          can_reply: true,
          meta: { sender: { id: 5, phone_number: '+77001234567' } },
          channels: [
            {
              conversation_id: 901,
              inbox_id: 601,
              channel: 'Channel::Voice',
              channel_key: 'conversation:901',
              can_reply: true,
              can_send_text: false,
              disabled: false,
            },
          ],
        },
      });

      const stateEl = find('[data-testid="composer-unavailable-state"]');
      expect(stateEl).not.toBeNull();
      expect(stateEl.getAttribute('data-state-type')).toBe('voice_call');
      expect(stateEl.textContent).toContain('+77001234567');
      expect(stateEl.textContent).not.toContain('другой канал');
      expect(stateEl.textContent).not.toContain(
        ru.CONVERSATION.REPLY_BLOCKED.CALL
      );
      expect(find('[data-testid="composer-switch-channel-action"]')).toBeNull();
    });

    it('includes phone number and channel switch copy in voice call state when an alternative channel exists', async () => {
      const voiceInbox = {
        id: 601,
        channel_type: 'Channel::Voice',
        name: 'Sipuni',
      };
      wrapper = await mountReplyBox({
        inbox: voiceInbox,
        otherInboxes: [CLOUD_INBOX],
        chat: {
          id: 902,
          inbox_id: 601,
          is_communication_thread: true,
          can_reply: true,
          meta: { sender: { id: 5, phone_number: '+77009998877' } },
          channels: [
            {
              conversation_id: 902,
              inbox_id: 601,
              channel: 'Channel::Voice',
              channel_key: 'conversation:902',
              can_reply: true,
              can_send_text: false,
              disabled: false,
            },
            alternateWhatsapp,
          ],
        },
      });
      wrapper.vm.selectReplyChannel('conversation:902');
      await flushPromises();

      const stateEl = find('[data-testid="composer-unavailable-state"]');
      expect(stateEl).not.toBeNull();
      expect(stateEl.getAttribute('data-state-type')).toBe('voice_call');
      expect(stateEl.textContent).toContain('+77009998877');
      expect(stateEl.textContent).toContain('другой канал');
      expect(stateEl.textContent).not.toContain(
        ru.CONVERSATION.REPLY_BLOCKED.CALL
      );
    });

    it.each([
      ['Instagram', 'Channel::Instagram', '24_HOURS_WINDOW', 'facebook'],
      ['Facebook', 'Channel::FacebookPage', '24_HOURS_WINDOW', 'facebook'],
      ['TikTok', 'Channel::Tiktok', '48_HOURS_WINDOW', 'tiktok'],
    ])(
      'preserves policy link for closed %s in a communication thread when no alternative channel exists',
      async (_label, channelType, windowKey, expectedUrlFragment) => {
        wrapper = await mountReplyBox({
          inbox: { id: 710, channel_type: channelType, name: _label },
          chat: {
            id: 910,
            inbox_id: 710,
            is_communication_thread: true,
            can_reply: false,
            meta: { sender: { id: 5 } },
            conversation_ids: [911],
            channels: [
              {
                conversation_id: 911,
                inbox_id: 710,
                inbox_name: _label,
                channel: channelType,
                channel_key: 'conversation:911',
                can_reply: false,
                can_send_text: false,
                requires_template: false,
                disabled: true,
                disabled_reason: 'not_replyable',
                primary: true,
              },
            ],
          },
        });

        const stateEl = find('[data-testid="composer-unavailable-state"]');
        expect(stateEl).not.toBeNull();
        expect(stateEl.getAttribute('data-state-type')).toBe('window_closed');
        const link = stateEl.querySelector('a');
        expect(link).not.toBeNull();
        expect(link.getAttribute('href').toLowerCase()).toContain(
          expectedUrlFragment
        );
        expect(link.textContent).toContain(ru.CONVERSATION[windowKey]);
      }
    );
  });

  describe('[R3] composer QA regression fixes (H2 audio, M3 routing, M4 live reauth, M5 policy links)', () => {
    it('does not leak a pending audio FileReader upload into the public draft after clearing audio', async () => {
      const pendingReaders = [];
      function DeferredAudioReader() {
        this.readAsDataURL = () => {
          this.result = 'data:audio/mp3;base64,YXVkaW8=';
          pendingReaders.push(this);
        };
      }
      vi.stubGlobal('FileReader', DeferredAudioReader);

      wrapper = await mountReplyBox({
        inbox: WEB_INBOX,
        canReply: true,
      });

      const audioBlob = new File(['voice'], 'voice.mp3', { type: 'audio/mp3' });
      wrapper.vm.onFinishRecorder({
        name: 'voice.mp3',
        type: 'audio/mp3',
        size: 128,
        file: audioBlob,
      });

      expect(pendingReaders).toHaveLength(1);

      // Operator clears/cancels recorded audio before FileReader finishes
      wrapper.vm.resetAudioRecorderInput();
      await flushPromises();

      // Pending FileReader completes later
      pendingReaders[0].onload?.();
      pendingReaders[0].onloadend?.();
      await flushPromises();

      expect(wrapper.vm.attachedFiles).toHaveLength(0);
      expect(
        wrapper.vm.draftAttachments[wrapper.vm.getDraftKey()]
      ).toBeUndefined();

      // Switching tabs and back must keep public draft clean
      wrapper.vm.setReplyMode(REPLY_EDITOR_MODES.NOTE);
      await flushPromises();
      wrapper.vm.setReplyMode(REPLY_EDITOR_MODES.REPLY);
      await flushPromises();

      expect(wrapper.vm.attachedFiles).toHaveLength(0);
    });

    it('never attaches recorded audio when FileReader triggers onerror', async () => {
      const pendingReaders = [];
      function ErrorAudioReader() {
        this.readAsDataURL = () => {
          this.result = 'data:audio/mp3;base64,YXVkaW8=';
          pendingReaders.push(this);
        };
      }
      vi.stubGlobal('FileReader', ErrorAudioReader);

      wrapper = await mountReplyBox({
        inbox: WEB_INBOX,
        canReply: true,
      });

      const audioBlob = new File(['voice'], 'voice.mp3', { type: 'audio/mp3' });
      wrapper.vm.onFinishRecorder({
        name: 'voice.mp3',
        type: 'audio/mp3',
        size: 128,
        file: audioBlob,
      });

      expect(pendingReaders).toHaveLength(1);
      pendingReaders[0].error = new Error('Read failed');
      pendingReaders[0].onerror?.();
      pendingReaders[0].onloadend?.();
      await flushPromises();

      expect(wrapper.vm.attachedFiles).toHaveLength(0);
      expect(wrapper.vm.hasRecordedAudio).toBe(false);
    });

    it('never attaches recorded audio when FileReader is aborted', async () => {
      const pendingReaders = [];
      function AbortableAudioReader() {
        this.readAsDataURL = () => {
          this.result = 'data:audio/mp3;base64,YXVkaW8=';
          pendingReaders.push(this);
        };
        this.abort = () => {
          this.result = null;
          this.onabort?.();
          this.onloadend?.();
        };
      }
      vi.stubGlobal('FileReader', AbortableAudioReader);

      wrapper = await mountReplyBox({
        inbox: WEB_INBOX,
        canReply: true,
      });

      const audioBlob = new File(['voice'], 'voice.mp3', { type: 'audio/mp3' });
      wrapper.vm.onFinishRecorder({
        name: 'voice.mp3',
        type: 'audio/mp3',
        size: 128,
        file: audioBlob,
      });

      expect(pendingReaders).toHaveLength(1);
      pendingReaders[0].abort();
      await flushPromises();

      expect(wrapper.vm.attachedFiles).toHaveLength(0);
      expect(wrapper.vm.hasRecordedAudio).toBe(false);
    });

    it('does not leak a pending audio FileReader upload after switching to Private Note', async () => {
      const pendingReaders = [];
      function DeferredAudioReader() {
        this.readAsDataURL = () => {
          this.result = 'data:audio/mp3;base64,YXVkaW8=';
          pendingReaders.push(this);
        };
      }
      vi.stubGlobal('FileReader', DeferredAudioReader);

      wrapper = await mountReplyBox({
        inbox: WEB_INBOX,
        canReply: true,
      });

      const audioBlob = new File(['voice'], 'voice.mp3', { type: 'audio/mp3' });
      wrapper.vm.onFinishRecorder({
        name: 'voice.mp3',
        type: 'audio/mp3',
        size: 128,
        file: audioBlob,
      });

      // Switch to Private Note before FileReader resolves
      wrapper.vm.setReplyMode(REPLY_EDITOR_MODES.NOTE);
      await flushPromises();

      pendingReaders[0].onload?.();
      pendingReaders[0].onloadend?.();
      await flushPromises();

      expect(wrapper.vm.attachedFiles).toHaveLength(0);
      wrapper.vm.setReplyMode(REPLY_EDITOR_MODES.REPLY);
      await flushPromises();
      expect(wrapper.vm.attachedFiles).toHaveLength(0);
    });

    it('routes Private Note and direct upload strictly to the current person conversation when a shared-number owner channel is selected', async () => {
      const ownedInstagram = {
        conversation_id: 81,
        inbox_id: 707,
        inbox_name: 'Instagram Main',
        channel: 'Channel::Instagram',
        channel_key: 'conversation:81',
        can_reply: false,
        can_send_text: false,
        disabled: true,
        disabled_reason: 'not_replyable',
      };
      const sharedOwnerWhatsapp = {
        conversation_id: 999,
        inbox_id: INBOX_ID,
        inbox_name: 'WhatsApp Shared',
        channel: 'Channel::Whatsapp',
        channel_key: 'conversation:999',
        target_contact_id: 8,
        can_reply: true,
        can_send_text: true,
        disabled: false,
        primary: true,
      };

      wrapper = await mountReplyBox({
        inbox: CLOUD_INBOX,
        chat: {
          ...chatOf(true),
          id: 710,
          contact_id: 5,
          meta: { sender: { id: 5 } },
          is_communication_thread: true,
          conversation_ids: [81],
          channels: [sharedOwnerWhatsapp, ownedInstagram],
          messages: [],
        },
      });

      wrapper.vm.selectReplyChannel('conversation:999');
      await flushPromises();

      wrapper.vm.setReplyMode(REPLY_EDITOR_MODES.NOTE);
      await flushPromises();
      await wrapper.setData({ message: 'Internal note for person 5' });

      expect(wrapper.vm.privateNoteTargetConversationId).toBe(81);
      expect(wrapper.vm.isPrivateNoteUnavailable).toBe(false);
      expect(wrapper.vm.isReplyButtonDisabled).toBe(false);

      DirectUpload.mockImplementationOnce(() => ({ create: vi.fn() }));
      // Direct upload for Private Note must target conversation 81, never thread 710 or owner 999
      wrapper.vm.onDirectFileUpload({
        name: 'note.pdf',
        type: 'application/pdf',
        size: 128,
        file: new File(['pdf'], 'note.pdf', { type: 'application/pdf' }),
      });
      expect(DirectUpload).toHaveBeenCalledTimes(1);
      expect(DirectUpload.mock.calls[0][1]).toContain(
        '/conversations/81/direct_uploads'
      );

      await wrapper.vm.confirmOnSendReply();
      await flushPromises();

      expect(sendMessageAction).toHaveBeenCalledTimes(1);
      const sentPayload = sendMessageAction.mock.calls[0][1];
      expect(sentPayload).toMatchObject({
        conversationId: 81,
        private: true,
        message: 'Internal note for person 5',
      });
      expect(sentPayload.person_contact_id).toBeUndefined();
      expect(sentPayload.conversationId).not.toBe(999);
    });

    it('preserves linked Private Note target when thread channels contain only an inaccessible unlinked channel', async () => {
      wrapper = await mountReplyBox({
        inbox: CLOUD_INBOX,
        chat: {
          ...chatOf(false),
          id: 711,
          contact_id: 5,
          meta: { sender: { id: 5 } },
          is_communication_thread: true,
          conversation_ids: [88],
          channels: [
            {
              conversation_id: null,
              inbox_id: INBOX_ID,
              inbox_name: 'WhatsApp Unlinked',
              channel: 'Channel::Whatsapp',
              channel_key: 'inbox:272',
              can_reply: false,
              can_send_text: false,
              disabled: true,
              disabled_reason: 'not_replyable',
              primary: true,
            },
          ],
          messages: [],
        },
      });

      wrapper.vm.setReplyMode(REPLY_EDITOR_MODES.NOTE);
      await flushPromises();
      await wrapper.setData({ message: 'Note with unlinked channel present' });

      expect(wrapper.vm.privateNoteTargetConversationId).toBe(88);
      expect(wrapper.vm.isPrivateNoteUnavailable).toBe(false);
      expect(wrapper.vm.isReplyButtonDisabled).toBe(false);

      DirectUpload.mockImplementationOnce(() => ({ create: vi.fn() }));
      wrapper.vm.onDirectFileUpload({
        name: 'note.pdf',
        type: 'application/pdf',
        size: 128,
        file: new File(['pdf'], 'note.pdf', { type: 'application/pdf' }),
      });
      expect(DirectUpload).toHaveBeenCalledTimes(1);
      expect(DirectUpload.mock.calls[0][1]).toContain(
        '/conversations/88/direct_uploads'
      );

      await wrapper.vm.confirmOnSendReply();
      await flushPromises();

      expect(sendMessageAction).toHaveBeenCalledTimes(1);
      expect(sendMessageAction.mock.calls[0][1]).toMatchObject({
        conversationId: 88,
        private: true,
        message: 'Note with unlinked channel present',
      });
    });

    it.each([
      [
        'only an inaccessible unlinked channel',
        [
          {
            conversation_id: null,
            inbox_id: INBOX_ID,
            inbox_name: 'WhatsApp Unlinked',
            channel: 'Channel::Whatsapp',
            channel_key: 'inbox:272',
            can_reply: false,
            can_send_text: false,
            disabled: true,
            disabled_reason: 'not_replyable',
            primary: true,
          },
        ],
      ],
      [
        'only a shared-number owner channel',
        [
          {
            conversation_id: 999,
            inbox_id: INBOX_ID,
            inbox_name: 'WhatsApp Shared',
            channel: 'Channel::Whatsapp',
            channel_key: 'conversation:999',
            target_contact_id: 8,
            can_reply: true,
            can_send_text: true,
            disabled: false,
            primary: true,
          },
        ],
      ],
    ])(
      'disables Private Note send, preserves draft, and blocks thread-ID direct upload when thread has %s and no linked conversation',
      async (_scenario, channels) => {
        wrapper = await mountReplyBox({
          inbox: CLOUD_INBOX,
          chat: {
            ...chatOf(false),
            id: 712,
            contact_id: 5,
            meta: { sender: { id: 5 } },
            is_communication_thread: true,
            conversation_ids: [],
            channels,
            messages: [],
          },
        });

        wrapper.vm.setReplyMode(REPLY_EDITOR_MODES.NOTE);
        await flushPromises();
        await wrapper.setData({ message: 'Draft that must stay intact' });

        expect(wrapper.vm.privateNoteTargetConversationId).toBeNull();
        expect(wrapper.vm.isPrivateNoteUnavailable).toBe(true);
        expect(wrapper.vm.isEditorDisabled).toBe(true);
        expect(wrapper.vm.isReplyButtonDisabled).toBe(true);

        const unavailable = find('[data-testid="composer-unavailable-state"]');
        expect(unavailable).not.toBeNull();
        expect(unavailable.getAttribute('data-state-type')).toBe(
          'private_note_unavailable'
        );
        expect(unavailable.textContent).toContain(
          ru.CONVERSATION.COMPOSER_STATE.PRIVATE_NOTE_UNAVAILABLE
        );

        // Direct upload must NOT fall back to thread ID 712
        wrapper.vm.onDirectFileUpload({
          name: 'note.pdf',
          type: 'application/pdf',
          size: 128,
          file: new File(['pdf'], 'note.pdf', { type: 'application/pdf' }),
        });
        expect(DirectUpload).not.toHaveBeenCalled();

        await wrapper.vm.confirmOnSendReply();
        await wrapper.vm.sendMessage({
          conversationId: null,
          private: true,
          message: 'Draft that must stay intact',
        });
        await flushPromises();

        expect(sendMessageAction).not.toHaveBeenCalled();
        expect(wrapper.vm.message).toBe('Draft that must stay intact');
      }
    );

    it('closes an already-open WhatsApp template picker and blocks submission on mid-session reauthorization_required', async () => {
      const makeThreadChat = reauthRequired => ({
        ...chatOf(false),
        id: 805,
        is_communication_thread: true,
        conversation_ids: [85],
        channels: [
          {
            conversation_id: 85,
            inbox_id: INBOX_ID,
            inbox_name: 'WhatsApp Sales',
            channel: 'Channel::Whatsapp',
            channel_key: 'conversation:85',
            can_reply: false,
            can_send_text: false,
            requires_template: !reauthRequired,
            reauthorization_required: reauthRequired,
            disabled: reauthRequired,
            disabled_reason: reauthRequired
              ? 'reauthorization_required'
              : 'template_required',
            last_activity_at: 1710000400,
            primary: true,
          },
        ],
      });

      wrapper = await mountReplyBox({
        inbox: CLOUD_INBOX,
        messageTemplates: [template('order_update', 'APPROVED')],
        chat: makeThreadChat(false),
      });

      // Open template picker while channel is healthy
      templateButton().click();
      await flushPromises();
      expect(wrapper.vm.showWhatsAppTemplatesModal).toBe(true);

      // Channel loses authorization mid-session
      mockChat.value = makeThreadChat(true);
      await flushPromises();

      expect(wrapper.vm.isSelectedChannelReauthorizationRequired).toBe(true);
      expect(wrapper.vm.showWhatsAppTemplatesModal).toBe(false);
      expect(templateButton()).toBeNull();
      expect(
        find('[data-testid="composer-unavailable-state"]')?.getAttribute(
          'data-state-type'
        )
      ).toBe('reauthorization_required');

      // Even a racy/programmatic template submit must be blocked
      await wrapper.vm.onSendWhatsAppReply({
        message: 'Order update',
        templateParams: { name: 'order_update', language: 'ru' },
      });
      await flushPromises();

      expect(sendMessageAction).not.toHaveBeenCalled();
    });

    it('closes an open Twilio content template picker and blocks submission on mid-session reauthorization_required', async () => {
      const store = buildStore(TWILIO_INBOX, [], []);
      wrapper = await mountReplyBox({
        inbox: TWILIO_INBOX,
        canReply: false,
        store,
      });

      templateButton().click();
      await flushPromises();
      expect(wrapper.vm.showContentTemplatesModal).toBe(true);

      // Mark inbox as requiring reauthorization mid-session
      store.state.inboxes.records[0].reauthorization_required = true;
      await flushPromises();

      expect(wrapper.vm.isSelectedChannelReauthorizationRequired).toBe(true);
      expect(wrapper.vm.showContentTemplatesModal).toBe(false);

      await wrapper.vm.onSendContentTemplateReply({
        message: 'Twilio template',
        templateParams: { content_sid: 'HX123' },
      });
      await flushPromises();

      expect(sendMessageAction).not.toHaveBeenCalled();
    });

    it.each([
      ['Facebook', 'Channel::FacebookPage', '24_HOURS_WINDOW', 'facebook'],
      ['Instagram', 'Channel::Instagram', '24_HOURS_WINDOW', 'facebook'],
      ['TikTok', 'Channel::Tiktok', '48_HOURS_WINDOW', 'tiktok'],
    ])(
      'preserves policy link alongside switch-channel CTA for closed %s in a thread with an alternative channel',
      async (_label, channelType, windowKey, expectedUrlFragment) => {
        wrapper = await mountReplyBox({
          inbox: { id: 720, channel_type: channelType, name: _label },
          otherInboxes: [CLOUD_INBOX],
          chat: {
            id: 920,
            inbox_id: 720,
            is_communication_thread: true,
            can_reply: true,
            meta: { sender: { id: 5 } },
            conversation_ids: [921],
            channels: [
              {
                conversation_id: 921,
                inbox_id: 720,
                inbox_name: _label,
                channel: channelType,
                channel_key: 'conversation:921',
                can_reply: false,
                can_send_text: false,
                requires_template: false,
                disabled: true,
                disabled_reason: 'not_replyable',
                primary: true,
              },
              alternateWhatsapp,
            ],
          },
        });
        wrapper.vm.selectReplyChannel('conversation:921');
        await flushPromises();

        const stateEl = find('[data-testid="composer-unavailable-state"]');
        expect(stateEl).not.toBeNull();
        expect(stateEl.getAttribute('data-state-type')).toBe('restricted');

        const link = stateEl.querySelector('a');
        expect(link).not.toBeNull();
        expect(link.getAttribute('href').toLowerCase()).toContain(
          expectedUrlFragment
        );
        expect(link.textContent).toContain(ru.CONVERSATION[windowKey]);

        const switchAction = find(
          '[data-testid="composer-switch-channel-action"]'
        );
        expect(switchAction).not.toBeNull();
      }
    );
  });

  describe('[R4] composer QA regression fixes (H2 same-ID thread/chat audio isolation, M4 template modal session & in-place auth loss, M5 kk policy links)', () => {
    it('[H2] discards in-flight recorded audio when switching from a communication thread to a normal conversation with the SAME numeric ID', async () => {
      const pendingReaders = [];
      function DeferredAudioReader() {
        this.readAsDataURL = () => {
          this.result = 'data:audio/mp3;base64,dGhyZWFkLWF1ZGlv';
          pendingReaders.push(this);
        };
      }
      vi.stubGlobal('FileReader', DeferredAudioReader);

      const threadChat = {
        id: 500,
        inbox_id: INBOX_ID,
        is_communication_thread: true,
        person_contact_id: 10,
        can_reply: true,
        meta: { sender: { id: 10, name: 'Person A' } },
        conversation_ids: [501],
        channels: [
          {
            conversation_id: 501,
            inbox_id: INBOX_ID,
            inbox_name: 'Web',
            channel: 'Channel::WebWidget',
            channel_key: 'conversation:501',
            can_reply: true,
            can_send_text: true,
            primary: true,
          },
        ],
      };

      const regularConversationSameId = {
        id: 500,
        inbox_id: INBOX_ID,
        is_communication_thread: false,
        can_reply: true,
        meta: { sender: { id: 20, name: 'Person B' } },
        additional_attributes: {},
      };

      wrapper = await mountReplyBox({
        inbox: WEB_INBOX,
        canReply: true,
        chat: threadChat,
      });

      const threadDraftKey = wrapper.vm.getDraftKey();

      const audioBlob = new File(['voice-a'], 'voice-a.mp3', {
        type: 'audio/mp3',
      });
      wrapper.vm.onFinishRecorder({
        name: 'voice-a.mp3',
        type: 'audio/mp3',
        size: 128,
        file: audioBlob,
      });

      expect(pendingReaders).toHaveLength(1);

      // Switch to a regular conversation that shares the exact same numeric ID (500)
      mockChat.value = regularConversationSameId;
      await flushPromises();

      const conversationDraftKey = wrapper.vm.getDraftKey();
      expect(conversationDraftKey).not.toBe(threadDraftKey);

      // Stale FileReader from Person A thread completes while Person B conversation is active
      pendingReaders[0].onload?.();
      pendingReaders[0].onloadend?.();
      await flushPromises();

      expect(wrapper.vm.attachedFiles).toHaveLength(0);
      expect(wrapper.vm.draftAttachments[conversationDraftKey]).toBeUndefined();
      expect(wrapper.vm.draftAttachments[threadDraftKey]).toBeUndefined();
    });

    it('[H2] discards in-flight recorded audio when switching from a normal conversation to a communication thread with the SAME numeric ID and contact', async () => {
      const pendingReaders = [];
      function DeferredAudioReader() {
        this.readAsDataURL = () => {
          this.result = 'data:audio/mp3;base64,Y2hhdC1hdWRpbw==';
          pendingReaders.push(this);
        };
      }
      vi.stubGlobal('FileReader', DeferredAudioReader);

      const regularChat = {
        id: 500,
        inbox_id: INBOX_ID,
        is_communication_thread: false,
        can_reply: true,
        meta: { sender: { id: 10, name: 'Same Person' } },
        additional_attributes: {},
      };

      const threadSameIdAndContact = {
        id: 500,
        inbox_id: INBOX_ID,
        is_communication_thread: true,
        person_contact_id: 10,
        can_reply: true,
        meta: { sender: { id: 10, name: 'Same Person' } },
        conversation_ids: [501],
        channels: [
          {
            conversation_id: 501,
            inbox_id: INBOX_ID,
            inbox_name: 'Web',
            channel: 'Channel::WebWidget',
            channel_key: 'conversation:501',
            can_reply: true,
            can_send_text: true,
            primary: true,
          },
        ],
      };

      wrapper = await mountReplyBox({
        inbox: WEB_INBOX,
        canReply: true,
        chat: regularChat,
      });

      const conversationDraftKey = wrapper.vm.getDraftKey();

      const audioBlob = new File(['voice-b'], 'voice-b.mp3', {
        type: 'audio/mp3',
      });
      wrapper.vm.onFinishRecorder({
        name: 'voice-b.mp3',
        type: 'audio/mp3',
        size: 128,
        file: audioBlob,
      });

      expect(pendingReaders).toHaveLength(1);

      mockChat.value = threadSameIdAndContact;
      await flushPromises();

      const threadDraftKey = wrapper.vm.getDraftKey();
      expect(threadDraftKey).not.toBe(conversationDraftKey);

      pendingReaders[0].onload?.();
      pendingReaders[0].onloadend?.();
      await flushPromises();

      expect(wrapper.vm.attachedFiles).toHaveLength(0);
      expect(wrapper.vm.draftAttachments[threadDraftKey]).toBeUndefined();
      expect(wrapper.vm.draftAttachments[conversationDraftKey]).toBeUndefined();
    });

    it('[M4a] closes modal and rejects late submit when unlinked WhatsApp drops out and composer falls back to a healthy channel', async () => {
      const FALLBACK_WA_INBOX_ID = INBOX_ID + 1;
      const fallbackWhatsappInbox = {
        id: FALLBACK_WA_INBOX_ID,
        name: 'WhatsApp Fallback',
        channel_type: 'Channel::Whatsapp',
        provider: 'whatsapp_cloud',
        message_templates: [template('fallback_tpl', 'APPROVED')],
      };
      const unlinkedWhatsappChannel = {
        conversation_id: null,
        inbox_id: INBOX_ID,
        inbox_name: 'WhatsApp Primary',
        channel: 'Channel::Whatsapp',
        provider: 'whatsapp_cloud',
        channel_key: `inbox:${INBOX_ID}`,
        can_reply: false,
        can_send_text: false,
        requires_template: true,
        reauthorization_required: false,
        disabled: false,
        disabled_reason: 'template_required',
        last_activity_at: 1710000500,
      };
      const fallbackWhatsappChannel = {
        conversation_id: 505,
        inbox_id: FALLBACK_WA_INBOX_ID,
        inbox_name: 'WhatsApp Fallback',
        channel: 'Channel::Whatsapp',
        provider: 'whatsapp_cloud',
        channel_key: 'conversation:505',
        can_reply: true,
        can_send_text: true,
        requires_template: false,
        reauthorization_required: false,
        disabled: false,
        last_activity_at: 1710000400,
        primary: true,
      };

      const store = buildStore(
        CLOUD_INBOX,
        [template('old_channel_tpl', 'APPROVED')],
        [fallbackWhatsappInbox],
        [],
        true
      );
      const thread = {
        id: 880,
        inbox_id: FALLBACK_WA_INBOX_ID,
        is_communication_thread: true,
        person_contact_id: 5,
        can_reply: true,
        meta: { sender: { id: 5 } },
        conversation_ids: [505],
        channels: [unlinkedWhatsappChannel, fallbackWhatsappChannel],
        messages: [],
      };
      store.commit(types.SET_ALL_CONVERSATION, [thread]);
      store.commit(
        types.SET_CURRENT_CHAT_WINDOW,
        store.state.conversations.allConversations[0]
      );

      wrapper = await mountReplyBox({
        inbox: CLOUD_INBOX,
        messageTemplates: [template('old_channel_tpl', 'APPROVED')],
        otherInboxes: [fallbackWhatsappInbox],
        chat: store.state.conversations.allConversations[0],
        store,
      });

      // Select unlinked WA channel and open template picker
      wrapper.vm.selectReplyChannel(`inbox:${INBOX_ID}`);
      await flushPromises();
      templateButton().click();
      await flushPromises();

      expect(wrapper.vm.showWhatsAppTemplatesModal).toBe(true);
      expect(wrapper.vm.isWhatsappTemplatesModalVisible).toBe(true);
      const oldSession = wrapper.vm.whatsappTemplatesSession;
      expect(oldSession?.inboxId).toBe(INBOX_ID);
      expect(oldSession?.channelKey).toBe(`inbox:${INBOX_ID}`);

      // ActionCable / Vuex update removes the unlinked WhatsApp channel; composer falls back to healthy fallback channel
      store.commit(types.UPDATE_CONVERSATION, {
        ...thread,
        updated_at: Math.floor(Date.now() / 1000) + 10,
        channels_complete: true,
        channels: [fallbackWhatsappChannel],
      });

      // Modal must close immediately as originating channel dropped out
      expect(wrapper.vm.activeReplyChannel?.inbox_id).toBe(
        FALLBACK_WA_INBOX_ID
      );
      expect(wrapper.vm.showWhatsAppTemplatesModal).toBe(false);
      expect(wrapper.vm.isWhatsappTemplatesModalVisible).toBe(false);
      await flushPromises();

      const oldPayload = {
        message: 'Old template body',
        templateParams: { name: 'old_channel_tpl', language: 'ru' },
      };

      // Late submit via child modal event, via captured stale session, and via direct handler call must ALL be rejected
      wrapper.findComponent(WhatsappTemplates).vm.$emit('onSend', oldPayload);
      await wrapper.vm.onSendWhatsAppReply(oldPayload, oldSession);
      await wrapper.vm.onSendWhatsAppReply(oldPayload);
      await flushPromises();

      expect(sendMessageAction).not.toHaveBeenCalled();

      // Intentionally opening a fresh template modal on the fallback channel works normally
      wrapper.vm.openWhatsappTemplateModal();
      await flushPromises();
      expect(wrapper.vm.showWhatsAppTemplatesModal).toBe(true);
      expect(wrapper.vm.whatsappTemplatesSession?.inboxId).toBe(
        FALLBACK_WA_INBOX_ID
      );
      await wrapper.vm.onSendWhatsAppReply(
        {
          message: 'Fallback template body',
          templateParams: { name: 'fallback_tpl', language: 'ru' },
        },
        wrapper.vm.whatsappTemplatesSession.token
      );
      await flushPromises();

      expect(sendMessageAction).toHaveBeenCalledTimes(1);
      expect(sendMessageAction.mock.calls[0][1]).toMatchObject({
        conversationId: 505,
        targetInboxId: FALLBACK_WA_INBOX_ID,
      });
    });

    it('[M4b] closes open template modal immediately on in-place channel authorization loss without replacing chat reference', async () => {
      const channelObj = {
        conversation_id: null,
        inbox_id: INBOX_ID,
        inbox_name: 'WhatsApp Cloud',
        channel: 'Channel::Whatsapp',
        provider: 'whatsapp_cloud',
        channel_key: `inbox:${INBOX_ID}`,
        can_reply: false,
        can_send_text: false,
        requires_template: true,
        reauthorization_required: false,
        disabled: false,
        disabled_reason: 'template_required',
        last_activity_at: 1710000500,
      };
      const fallbackTelegram = {
        conversation_id: 606,
        inbox_id: INBOX_ID + 2,
        inbox_name: 'Telegram',
        channel: 'Channel::Telegram',
        channel_key: 'conversation:606',
        can_reply: true,
        can_send_text: true,
        requires_template: false,
        disabled: false,
        last_activity_at: 1710000400,
        primary: true,
      };
      const threadChat = {
        id: 881,
        inbox_id: INBOX_ID,
        is_communication_thread: true,
        person_contact_id: 5,
        can_reply: true,
        meta: { sender: { id: 5 } },
        conversation_ids: [606],
        channels: [channelObj, fallbackTelegram],
      };

      wrapper = await mountReplyBox({
        inbox: CLOUD_INBOX,
        messageTemplates: [template('order_update', 'APPROVED')],
        otherInboxes: [
          {
            id: INBOX_ID + 2,
            name: 'Telegram',
            channel_type: 'Channel::Telegram',
          },
        ],
        chat: threadChat,
      });

      wrapper.vm.selectReplyChannel(`inbox:${INBOX_ID}`);
      await flushPromises();
      templateButton().click();
      await flushPromises();
      expect(wrapper.vm.showWhatsAppTemplatesModal).toBe(true);

      // Mutate the channel object IN-PLACE (same chat reference, same channels array)
      mockChat.value.channels[0].reauthorization_required = true;
      mockChat.value.channels[0].requires_template = false;
      mockChat.value.channels[0].disabled = true;
      mockChat.value.channels[0].disabled_reason = 'reauthorization_required';

      // Must close synchronously without waiting for chat ref change
      expect(wrapper.vm.showWhatsAppTemplatesModal).toBe(false);
      expect(wrapper.vm.isWhatsappTemplatesModalVisible).toBe(false);

      await wrapper.vm.onSendWhatsAppReply({
        message: 'Order update',
        templateParams: { name: 'order_update', language: 'ru' },
      });
      await flushPromises();

      expect(sendMessageAction).not.toHaveBeenCalled();
    });

    it.each([
      ['Facebook', 'Channel::FacebookPage', '24_HOURS_WINDOW', 'facebook'],
      ['Instagram', 'Channel::Instagram', '24_HOURS_WINDOW', 'facebook'],
      ['TikTok', 'Channel::Tiktok', '48_HOURS_WINDOW', 'tiktok'],
    ])(
      '[M5] renders localized Kazakh policy link without English fallback text for closed %s',
      async (_label, channelType, windowKey, expectedUrlFragment) => {
        const kkLabel = kk.CONVERSATION[windowKey];
        expect(kkLabel).toBeTruthy();
        expect(kkLabel).not.toBe(en.CONVERSATION[windowKey]);
        expect(kkLabel).not.toMatch(/hour|message|window|restriction/i);

        const kkI18n = createI18n({
          legacy: false,
          locale: 'kk',
          messages: { kk },
        });

        wrapper = await mountReplyBox({
          inbox: { id: 725, channel_type: channelType, name: _label },
          otherInboxes: [CLOUD_INBOX],
          i18nPlugin: kkI18n,
          chat: {
            id: 925,
            inbox_id: 725,
            is_communication_thread: true,
            can_reply: true,
            meta: { sender: { id: 5 } },
            conversation_ids: [926],
            channels: [
              {
                conversation_id: 926,
                inbox_id: 725,
                inbox_name: _label,
                channel: channelType,
                channel_key: 'conversation:926',
                can_reply: false,
                can_send_text: false,
                requires_template: false,
                disabled: true,
                disabled_reason: 'not_replyable',
                primary: true,
              },
              alternateWhatsapp,
            ],
          },
        });
        wrapper.vm.selectReplyChannel('conversation:926');
        await flushPromises();

        const stateEl = find('[data-testid="composer-unavailable-state"]');
        expect(stateEl).not.toBeNull();
        expect(stateEl.getAttribute('data-state-type')).toBe('restricted');

        const link = stateEl.querySelector('a');
        expect(link).not.toBeNull();
        expect(link.getAttribute('href').toLowerCase()).toContain(
          expectedUrlFragment
        );
        expect(link.textContent.trim()).toBe(kkLabel);
        expect(link.textContent).not.toMatch(
          /hour|message|window|restriction/i
        );
        expect(
          find('[data-testid="composer-switch-channel-action"]')
        ).not.toBeNull();
      }
    );
  });

  describe('[R5] composer QA regression fixes (H2 legacy draft key ambiguity, M4 modal remount & originating session token)', () => {
    beforeEach(() => {
      LocalStorage.remove(LOCAL_STORAGE_KEYS.DRAFT_MESSAGES);
    });

    afterEach(() => {
      LocalStorage.remove(LOCAL_STORAGE_KEYS.DRAFT_MESSAGES);
    });

    it('[H2] never leaks an ambiguous legacy draft-770-REPLY into a different contact conversation or thread while restoring scoped drafts accurately', async () => {
      const realDraftStore = createStore({
        state: { route: { name: 'conversation_through_id' } },
        getters: {
          getSelectedChat: () => mockChat.value,
          getConversationById: () => () => null,
          getAllConversations: () => [],
          getLastEmailInSelectedChat: () => null,
          getMessageSignature: () => '',
          getCurrentUser: () => ({ id: 7, name: 'Менеджер' }),
          getCurrentRole: () => 'administrator',
          'globalConfig/get': () => ({}),
          getCurrentAccountId: () => mockAccount.value,
          getCurrentUserID: () => 7,
          'accounts/isFeatureEnabledonAccount': () => () => true,
          'integrations/getUIFlags': () => ({}),
          'contacts/getContact': (_state, getters) => () =>
            getters.getSelectedChat?.meta?.sender,
          'attributes/getAttributesByModel': () => () => [],
        },
        actions: {
          createPendingMessageAndSend: sendMessageAction,
          'contacts/setContact': vi.fn(),
          'conversationLabels/setBulkConversationLabels': vi.fn(),
          'conversationPage/setCurrentPage': vi.fn(),
          'conversationPage/setEndReached': vi.fn(),
          'conversationLabels/setConversationLabel': vi.fn(),
          'conversationStats/get': vi.fn(),
        },
        modules: {
          draftMessages: {
            ...draftMessages,
            state: () => ({
              records: {},
              replyEditorMode: REPLY_EDITOR_MODES.REPLY,
            }),
          },
          inboxes: {
            ...inboxes,
            state: () => ({
              ...(typeof inboxes.state === 'function'
                ? inboxes.state()
                : inboxes.state),
              records: [WEB_INBOX],
            }),
          },
        },
      });

      // Save an ambiguous legacy draft under draft-770-REPLY in the real Vuex drafts store
      // (both without entityKind/contactId context, mirroring pre-R4 records)
      await realDraftStore.dispatch('draftMessages/set', {
        key: 'draft-770-REPLY',
        message: 'Legacy ambiguous thread draft for contact 10',
        context: {
          accountId: mockAccount.value,
          userId: 7,
          conversationId: 770,
          replyType: REPLY_EDITOR_MODES.REPLY,
        },
        aiIdentity: null,
      });

      const regularConversationOtherContact = {
        id: 770,
        inbox_id: INBOX_ID,
        is_communication_thread: false,
        can_reply: true,
        meta: { sender: { id: 20, name: 'Different Contact' } },
        additional_attributes: {},
      };

      const threadSameIdContact10 = {
        id: 770,
        inbox_id: INBOX_ID,
        is_communication_thread: true,
        person_contact_id: 10,
        can_reply: true,
        meta: { sender: { id: 10, name: 'Thread Contact' } },
        conversation_ids: [771],
        channels: [
          {
            conversation_id: 771,
            inbox_id: INBOX_ID,
            inbox_name: 'Web',
            channel: 'Channel::WebWidget',
            channel_key: 'conversation:771',
            can_reply: true,
            can_send_text: true,
            primary: true,
          },
        ],
      };

      const regularConversationSameContact10 = {
        id: 770,
        inbox_id: INBOX_ID,
        is_communication_thread: false,
        can_reply: true,
        meta: { sender: { id: 10, name: 'Thread Contact' } },
        additional_attributes: {},
      };

      // Open regular conversation ID 770 belonging to a DIFFERENT contact (20)
      wrapper = await mountReplyBox({
        inbox: WEB_INBOX,
        canReply: true,
        chat: regularConversationOtherContact,
        store: realDraftStore,
      });

      expect(wrapper.vm.getDraftKey()).toBe(
        'draft-conversation-770-contact-20-REPLY'
      );
      expect(wrapper.vm.message).toBe('');

      // Save a scoped draft on regular conversation 770 (contact 20)
      wrapper.vm.message = 'Scoped conversation draft for contact 20';

      // Switch to thread ID 770 (contact 10) -> must NOT leak legacy draft OR contact 20's draft
      mockChat.value = threadSameIdContact10;
      await flushPromises();

      expect(wrapper.vm.getDraftKey()).toBe(
        'draft-thread-770-contact-10-REPLY'
      );
      expect(wrapper.vm.message).toBe('');

      // Save a scoped draft on thread 770 (contact 10)
      wrapper.vm.message = 'Scoped thread draft for contact 10';

      // Switch to regular conversation ID 770 (SAME contact 10) -> distinct entity namespace
      mockChat.value = regularConversationSameContact10;
      await flushPromises();

      expect(wrapper.vm.getDraftKey()).toBe(
        'draft-conversation-770-contact-10-REPLY'
      );
      expect(wrapper.vm.message).toBe('');

      // Verify switching back restores each entity's own scoped draft accurately
      mockChat.value = regularConversationOtherContact;
      await flushPromises();
      expect(wrapper.vm.message).toBe(
        'Scoped conversation draft for contact 20'
      );

      mockChat.value = threadSameIdContact10;
      await flushPromises();
      expect(wrapper.vm.message).toBe('Scoped thread draft for contact 10');

      // Also verify a raw string legacy draft-771-REPLY never leaks into a regular conversation or thread ID 771
      realDraftStore.state.draftMessages.records = {
        ...realDraftStore.state.draftMessages.records,
        'draft-771-REPLY': 'Raw legacy string draft',
      };
      mockChat.value = {
        id: 771,
        inbox_id: INBOX_ID,
        is_communication_thread: false,
        can_reply: true,
        meta: { sender: { id: 30, name: 'Third Contact' } },
        additional_attributes: {},
      };
      await flushPromises();
      expect(wrapper.vm.getDraftKey()).toBe(
        'draft-conversation-771-contact-30-REPLY'
      );
      expect(wrapper.vm.message).toBe('');
    });

    it('[M4 Scenario A] rejects late onSend from old modal instance (stale or missing token) after reopening on fallback WhatsApp channel', async () => {
      const FALLBACK_WA_INBOX_ID = INBOX_ID + 11;
      const oldTpl = template('old_unlinked_tpl', 'APPROVED');
      const fallbackTpl = template('fallback_healthy_tpl', 'APPROVED');
      const fallbackWhatsappInbox = {
        id: FALLBACK_WA_INBOX_ID,
        name: 'WhatsApp Fallback',
        channel_type: 'Channel::Whatsapp',
        provider: 'whatsapp_cloud',
        message_templates: [fallbackTpl],
      };
      const unlinkedWhatsappChannel = {
        conversation_id: null,
        inbox_id: INBOX_ID,
        inbox_name: 'WhatsApp Primary',
        channel: 'Channel::Whatsapp',
        provider: 'whatsapp_cloud',
        channel_key: `inbox:${INBOX_ID}`,
        can_reply: false,
        can_send_text: false,
        requires_template: true,
        reauthorization_required: false,
        disabled: false,
        disabled_reason: 'template_required',
        last_activity_at: 1710000500,
      };
      const fallbackWhatsappChannel = {
        conversation_id: 8127,
        inbox_id: FALLBACK_WA_INBOX_ID,
        inbox_name: 'WhatsApp Fallback',
        channel: 'Channel::Whatsapp',
        provider: 'whatsapp_cloud',
        channel_key: 'conversation:8127',
        can_reply: true,
        can_send_text: true,
        requires_template: false,
        reauthorization_required: false,
        disabled: false,
        last_activity_at: 1710000400,
        primary: true,
      };

      const store = buildStore(
        CLOUD_INBOX,
        [oldTpl],
        [fallbackWhatsappInbox],
        [],
        true
      );
      const thread = {
        id: 882,
        inbox_id: FALLBACK_WA_INBOX_ID,
        is_communication_thread: true,
        person_contact_id: 5,
        can_reply: true,
        meta: { sender: { id: 5 } },
        conversation_ids: [8127],
        channels: [unlinkedWhatsappChannel, fallbackWhatsappChannel],
        messages: [],
      };
      store.commit(types.SET_ALL_CONVERSATION, [thread]);
      store.commit(
        types.SET_CURRENT_CHAT_WINDOW,
        store.state.conversations.allConversations[0]
      );

      wrapper = await mountReplyBox({
        inbox: CLOUD_INBOX,
        messageTemplates: [oldTpl],
        otherInboxes: [fallbackWhatsappInbox],
        chat: store.state.conversations.allConversations[0],
        store,
      });

      // 1. Select unlinked WA channel, open modal, and pick a template
      wrapper.vm.selectReplyChannel(`inbox:${INBOX_ID}`);
      await flushPromises();
      expect(wrapper.vm.activeReplyChannel?.inbox_id).toBe(INBOX_ID);
      expect(wrapper.vm.showWhatsappTemplates).toBe(true);
      wrapper.vm.openWhatsappTemplateModal();
      await flushPromises();

      const oldModal = wrapper.findComponent(WhatsappTemplates);
      const oldSessionToken = wrapper.vm.whatsappTemplatesSession.token;
      oldModal.vm.pickTemplate(oldTpl);
      await flushPromises();
      expect(oldModal.vm.selectedWaTemplate).toEqual(oldTpl);
      expect(oldModal.vm.originatingSessionToken).toBe(oldSessionToken);

      // 2. ActionCable removes unlinked WA channel -> modal closes immediately
      store.commit(types.UPDATE_CONVERSATION, {
        ...thread,
        updated_at: Math.floor(Date.now() / 1000) + 10,
        channels_complete: true,
        channels: [fallbackWhatsappChannel],
      });
      expect(wrapper.vm.showWhatsAppTemplatesModal).toBe(false);
      await flushPromises();

      // 3. Reopen modal on fallback WA channel
      wrapper.vm.openWhatsappTemplateModal();
      await flushPromises();

      const newModal = wrapper.findComponent(WhatsappTemplates);
      const newSessionToken = wrapper.vm.whatsappTemplatesSession.token;
      expect(newSessionToken).not.toBe(oldSessionToken);
      expect(wrapper.vm.showWhatsAppTemplatesModal).toBe(true);

      const oldPayload = {
        message: 'Old unlinked template body',
        templateParams: { name: 'old_unlinked_tpl', language: 'ru' },
      };

      // 4. Emit late send events from old modal (via its own originating token, explicit stale token, and missing token)
      oldModal.vm.onSendMessage(oldPayload);
      oldModal.vm.$emit('onSend', oldPayload, oldSessionToken);
      oldModal.vm.$emit('onSend', oldPayload);
      newModal.vm.$emit('onSend', oldPayload);
      await wrapper.vm.onSendWhatsAppReply(oldPayload, oldSessionToken);
      await wrapper.vm.onSendWhatsAppReply(oldPayload);
      await flushPromises();

      // Must produce ZERO send calls and keep the healthy fallback modal open
      expect(sendMessageAction).not.toHaveBeenCalled();
      expect(wrapper.vm.showWhatsAppTemplatesModal).toBe(true);
    });

    it('[M4 Scenario B] mounts a clean empty modal instance on fallback WhatsApp after unlinked channel removal and submits fresh template normally', async () => {
      const FALLBACK_WA_INBOX_ID = INBOX_ID + 12;
      const oldTpl = template('old_unlinked_tpl', 'APPROVED');
      const fallbackTpl = template('fallback_healthy_tpl', 'APPROVED');
      const fallbackWhatsappInbox = {
        id: FALLBACK_WA_INBOX_ID,
        name: 'WhatsApp Fallback',
        channel_type: 'Channel::Whatsapp',
        provider: 'whatsapp_cloud',
        message_templates: [fallbackTpl],
      };
      const unlinkedWhatsappChannel = {
        conversation_id: null,
        inbox_id: INBOX_ID,
        inbox_name: 'WhatsApp Primary',
        channel: 'Channel::Whatsapp',
        provider: 'whatsapp_cloud',
        channel_key: `inbox:${INBOX_ID}`,
        can_reply: false,
        can_send_text: false,
        requires_template: true,
        reauthorization_required: false,
        disabled: false,
        disabled_reason: 'template_required',
        last_activity_at: 1710000500,
      };
      const fallbackWhatsappChannel = {
        conversation_id: 8127,
        inbox_id: FALLBACK_WA_INBOX_ID,
        inbox_name: 'WhatsApp Fallback',
        channel: 'Channel::Whatsapp',
        provider: 'whatsapp_cloud',
        channel_key: 'conversation:8127',
        can_reply: true,
        can_send_text: true,
        requires_template: false,
        reauthorization_required: false,
        disabled: false,
        last_activity_at: 1710000400,
        primary: true,
      };

      const store = buildStore(
        CLOUD_INBOX,
        [oldTpl],
        [fallbackWhatsappInbox],
        [],
        true
      );
      const thread = {
        id: 883,
        inbox_id: FALLBACK_WA_INBOX_ID,
        is_communication_thread: true,
        person_contact_id: 5,
        can_reply: true,
        meta: { sender: { id: 5 } },
        conversation_ids: [8127],
        channels: [unlinkedWhatsappChannel, fallbackWhatsappChannel],
        messages: [],
      };
      store.commit(types.SET_ALL_CONVERSATION, [thread]);
      store.commit(
        types.SET_CURRENT_CHAT_WINDOW,
        store.state.conversations.allConversations[0]
      );

      wrapper = await mountReplyBox({
        inbox: CLOUD_INBOX,
        messageTemplates: [oldTpl],
        otherInboxes: [fallbackWhatsappInbox],
        chat: store.state.conversations.allConversations[0],
        store,
      });

      // 1. Select unlinked WA channel, open modal, and select a template
      wrapper.vm.selectReplyChannel(`inbox:${INBOX_ID}`);
      await flushPromises();
      expect(wrapper.vm.activeReplyChannel?.inbox_id).toBe(INBOX_ID);
      expect(wrapper.vm.showWhatsappTemplates).toBe(true);
      wrapper.vm.openWhatsappTemplateModal();
      await flushPromises();

      const oldModalVm = wrapper.findComponent(WhatsappTemplates).vm;
      oldModalVm.pickTemplate(oldTpl);
      await flushPromises();
      expect(oldModalVm.selectedWaTemplate).toEqual(oldTpl);

      // 2. ActionCable removes unlinked WA channel -> modal closes immediately
      store.commit(types.UPDATE_CONVERSATION, {
        ...thread,
        updated_at: Math.floor(Date.now() / 1000) + 10,
        channels_complete: true,
        channels: [fallbackWhatsappChannel],
      });
      expect(wrapper.vm.showWhatsAppTemplatesModal).toBe(false);
      await flushPromises();

      // 3. Reopen modal on fallback WA channel -> must mount a brand-new modal instance with EMPTY selected template state
      wrapper.vm.openWhatsappTemplateModal();
      await flushPromises();

      const newModal = wrapper.findComponent(WhatsappTemplates);
      expect(newModal.vm).not.toBe(oldModalVm);
      expect(newModal.vm.selectedWaTemplate).toBeNull();
      expect(newModal.props('inboxId')).toBe(FALLBACK_WA_INBOX_ID);
      expect(newModal.props('sessionToken')).toBe(
        wrapper.vm.whatsappTemplatesSession.token
      );

      // 4. Selecting and submitting a fresh template on the fallback channel succeeds normally
      newModal.vm.pickTemplate(fallbackTpl);
      await flushPromises();
      newModal.vm.onSendMessage({
        message: 'Fallback fresh template body',
        templateParams: { name: 'fallback_healthy_tpl', language: 'ru' },
      });
      await flushPromises();

      expect(sendMessageAction).toHaveBeenCalledTimes(1);
      expect(sendMessageAction.mock.calls[0][1]).toMatchObject({
        conversationId: 8127,
        targetInboxId: FALLBACK_WA_INBOX_ID,
        templateParams: { name: 'fallback_healthy_tpl', language: 'ru' },
      });
      expect(wrapper.vm.showWhatsAppTemplatesModal).toBe(false);
    });
  });
});

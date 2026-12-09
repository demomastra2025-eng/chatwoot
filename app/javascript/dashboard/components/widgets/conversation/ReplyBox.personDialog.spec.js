import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { shallowMount, flushPromises } from '@vue/test-utils';
import { createStore } from 'vuex';
import { nextTick, reactive, ref } from 'vue';

import inboxes from 'dashboard/store/modules/inboxes';
import { useAlert } from 'dashboard/composables';
import en from 'dashboard/i18n/locale/en/conversation.json';
import enTemplates from 'dashboard/i18n/locale/en/whatsappTemplates.json';
import { buildPersonDialogChat } from 'dashboard/helper/communicationThreadHelper';
import { createPendingMessage } from 'dashboard/helper/commons';
import { buildDialogMessageData } from 'dashboard/api/inbox/communicationThread';
import { REPLY_EDITOR_MODES } from 'dashboard/components/widgets/WootWriter/constants';
import ReplyBox from './ReplyBox.vue';

const FOOTER = en.CONVERSATION.FOOTER;
const ERRORS = en.PERSON_DIALOG.ERRORS;
const PICKER = enTemplates.WHATSAPP_TEMPLATES.PICKER;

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

const mockChat = ref(null);
const sendMessageAction = vi.fn(() => Promise.resolve({}));
const promotePersonDialog = vi.fn();
const deleteDraft = vi.fn();

vi.mock('activestorage', () => ({ start: vi.fn() }));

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

// The suggestion machinery asks the server about a conversation: it must not be asked about a person who has none.
const getReplySuggestionStatus = vi.fn(() =>
  Promise.resolve({ suggestion: null })
);
vi.mock('dashboard/composables/useCaptain', () => ({
  useCaptain: () => ({
    processEvent: vi.fn(),
    followUp: vi.fn(),
    currentChat: mockChat,
    conversationId: ref(null),
    captainTextImprovementEnabled: ref(true),
    startReplySuggestion: vi.fn(),
    getReplySuggestionStatus,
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

const WHATSAPP_INBOX_ID = 12;
const WHATSAPP_INBOX = {
  id: WHATSAPP_INBOX_ID,
  channel_type: 'Channel::Whatsapp',
  provider: 'whatsapp_cloud',
};

const whatsappChannel = {
  conversation_id: null,
  inbox_id: WHATSAPP_INBOX_ID,
  inbox_name: 'WhatsApp',
  channel: 'Channel::Whatsapp',
  provider: 'whatsapp_cloud',
  channel_key: 'inbox:12',
  requires_template: true,
  can_reply: false,
  can_send_text: false,
};

const draftChat = (channels = [whatsappChannel], extra = {}) => ({
  ...buildPersonDialogChat({
    contactId: 5,
    contact: { id: 5, name: 'Aigul', phone_number: '+77011234567' },
    channels,
    messages: [],
    ...extra,
  }),
});

const buildStore = (dispatched = [], inboxLoaded = true) =>
  createStore({
    getters: {
      getSelectedChat: () => mockChat.value,
      getMessageSignature: () => '',
      getCurrentUser: () => ({ id: 7, name: 'Manager' }),
      getLastEmailInSelectedChat: () => null,
      getConversationById: () => () => null,
      getCurrentRole: () => 'administrator',
      'globalConfig/get': () => ({}),
      getCurrentAccountId: () => 97,
      'accounts/isFeatureEnabledonAccount': () => () => true,
      'integrations/getUIFlags': () => ({}),
      'contacts/getContact': () => () => ({ id: 5, phone_number: '+7701' }),
      'draftMessages/get': () => () => '',
      'draftMessages/getReplyEditorMode': () => 'reply',
      'attributes/getAttributesByModel': () => () => [],
    },
    actions: {
      'draftMessages/setReplyEditorMode': vi.fn(),
      'draftMessages/set': vi.fn(),
      'draftMessages/delete': (_context, payload) => {
        dispatched.push(payload.key);
        deleteDraft(payload);
      },
      'draftMessages/get': vi.fn(),
      createPendingMessageAndSend: sendMessageAction,
      promotePersonDialog,
    },
    modules: {
      inboxes: {
        ...inboxes,
        state: () => ({
          ...(typeof inboxes.state === 'function'
            ? inboxes.state()
            : inboxes.state),
          records: inboxLoaded
            ? [{ ...WHATSAPP_INBOX, message_templates: [] }]
            : [],
        }),
      },
    },
  });

const mountReplyBox = async ({
  chat = draftChat(),
  replyChannelState,
  query = {},
  inboxLoaded = true,
} = {}) => {
  mockChat.value = chat;
  const dispatched = [];
  const wrapper = shallowMount(ReplyBox, {
    attachTo: document.body,
    global: {
      plugins: [buildStore(dispatched, inboxLoaded)],
      directives: { 'on-clickaway': {} },
      mocks: { $route: { query } },
      provide: replyChannelState ? { replyChannelState } : {},
      stubs: {
        NextButton: NextButtonStub,
        Icon: true,
        transition: PassThroughStub,
        Transition: PassThroughStub,
        WootMessageEditor: MessageEditorStub,
        ReplyBottomPanel: false,
        WhatsappTemplates: false,
        TemplatesPicker: false,
        TemplatesEmptyState: false,
        'woot-confirm-modal': true,
      },
    },
  });
  await flushPromises();
  wrapper.dispatchedDraftKeys = dispatched;
  return wrapper;
};

const find = selector => document.body.querySelector(selector);

describe('ReplyBox in the empty dialog of a person', () => {
  let wrapper;

  beforeEach(() => {
    vi.clearAllMocks();
  });

  afterEach(() => {
    wrapper?.unmount();
    wrapper = null;
  });

  it('routes a switched direct Instagram reply to the linked WhatsApp person and keeps notes local', () => {
    const channel = { ...whatsappChannel, target_contact_id: 8 };
    const context = {
      isDirectChannelSwitched: true,
      isOnPrivateNote: false,
      activeReplyChannel: channel,
      currentChat: { id: 42, contact_id: 5, inbox_id: 7 },
      communicationChannels: [channel],
      selectedReplyConversationId: channel.channel_key,
    };
    const result = ReplyBox.methods.decorateMessagePayload.call(context, {
      message: 'Hello',
    });
    expect(result).toMatchObject({ person_contact_id: 8, targetInboxId: 12 });
    expect(result.communicationThreadId).toBeUndefined();
    context.isOnPrivateNote = true;
    const note = ReplyBox.methods.decorateMessagePayload.call(context, {
      message: 'Internal',
      private: true,
    });
    expect(note.person_contact_id).toBeUndefined();
    expect(note.targetInboxId).toBeUndefined();
  });

  it('preserves the Instagram human agent warning when linked channels are available', () => {
    const currentChat = {
      id: 42,
      instagram_reply_window_state: 'human_agent_7d',
      instagram_reply_window_closes_at: '2026-12-01T10:00:00Z',
      instagram_human_agent_enabled: true,
    };
    const channel = ReplyBox.computed.currentDirectChannel.call({
      canSwitchDirectReplyChannel: true,
      sourceInbox: { id: 7, channel_type: 'Channel::Instagram' },
      currentChat,
    });
    const context = ReplyBox.computed.instagramReplyWindowContext.call({
      usesReplyChannels: true,
      activeReplyChannel: channel,
    });
    expect(context).toEqual({
      state: 'human_agent_7d',
      closesAt: currentChat.instagram_reply_window_closes_at,
      humanAgentEnabled: true,
    });
  });
  it('is a draft with no conversation of its own: nothing carries the screen id', async () => {
    wrapper = await mountReplyBox();

    expect(wrapper.vm.isDraft).toBe(true);
    expect(wrapper.vm.conversationId).toBeNull();
    expect(wrapper.vm.isCommunicationThreadConversation).toBe(true);
  });

  it('does not ask the server for a suggestion of a conversation that does not exist', async () => {
    wrapper = await mountReplyBox();

    expect(getReplySuggestionStatus).not.toHaveBeenCalled();
  });

  it('hides the AI helpers that work on a conversation', async () => {
    wrapper = await mountReplyBox();

    expect(
      wrapper
        .findComponent({ name: 'ReplyTopPanel' })
        .props('showCopilotActions')
    ).toBe(false);
  });

  it('keeps the note tab', async () => {
    wrapper = await mountReplyBox();

    expect(wrapper.findComponent({ name: 'ReplyTopPanel' }).exists()).toBe(
      true
    );
    expect(wrapper.vm.setReplyMode).toBeTypeOf('function');
  });

  it('opens with WhatsApp and the template button when the person has never written', async () => {
    wrapper = await mountReplyBox();

    expect(wrapper.vm.activeReplyChannel.channel_key).toBe('inbox:12');
    expect(find('[data-test-id="reply-template-button"]')).not.toBeNull();
    expect(find('[data-test="message-editor"]')).toBeNull();
    expect(
      find('[data-test-id="whatsapp-template-only-notice"]').textContent
    ).toContain(FOOTER.WHATSAPP_TEMPLATE_ONLY);
  });

  it('keeps Reply available and sends the first template while the draft inbox loads', async () => {
    wrapper = await mountReplyBox({ inboxLoaded: false });

    expect(wrapper.vm.replyType).toBe('REPLY');
    expect(wrapper.vm.isPrivate).toBe(false);
    expect(wrapper.vm.composerUnavailableState?.type).toBe('whatsapp_template');
    expect(wrapper.vm.inbox.id).toBe(WHATSAPP_INBOX_ID);
    expect(
      find('[data-test-id="whatsapp-template-only-notice"]')
    ).not.toBeNull();
    expect(find('[data-test="message-editor"]')).toBeNull();
    expect(find('[data-test-id="reply-template-button"]')).not.toBeNull();

    wrapper.vm.openWhatsappTemplateModal();
    await nextTick();
    await wrapper.vm.onSendWhatsAppReply(
      {
        message: 'Appointment reminder',
        templateParams: { name: 'appointment_reminder', language: 'ru' },
      },
      wrapper.vm.whatsappTemplatesSession.token
    );
    expect(sendMessageAction.mock.calls[0][1]).toMatchObject({
      person_contact_id: 5,
      channelKey: 'inbox:12',
      targetInboxId: WHATSAPP_INBOX_ID,
      templateParams: { name: 'appointment_reminder', language: 'ru' },
    });
  });

  it('lists the approved templates of the channel', async () => {
    wrapper = await mountReplyBox();

    find('[data-test-id="reply-template-button"]').click();
    await flushPromises();

    expect(wrapper.vm.showWhatsAppTemplatesModal).toBe(true);
    expect(
      find('[data-test-id="whatsapp-templates-empty"]').textContent
    ).toContain(PICKER.NO_APPROVED_TEMPLATES);
  });

  it('sends the first message to the person, through the selected channel, not to a conversation', async () => {
    wrapper = await mountReplyBox({
      chat: draftChat([
        {
          ...whatsappChannel,
          requires_template: false,
          can_reply: true,
          can_send_text: true,
        },
      ]),
    });

    await wrapper.vm.sendMessage({ message: 'Hello', private: false });

    const payload = sendMessageAction.mock.calls[0][1];
    expect(payload).toMatchObject({
      message: 'Hello',
      person_contact_id: 5,
      channelKey: 'inbox:12',
      targetInboxId: WHATSAPP_INBOX_ID,
    });
    expect(payload).not.toHaveProperty('conversationId');
    expect(payload.communicationThreadId).toBeUndefined();
  });

  it('sends a note the same way: the first note makes the dialog', async () => {
    wrapper = await mountReplyBox();

    await wrapper.vm.sendMessage({ message: 'Call back', private: true });

    expect(sendMessageAction.mock.calls[0][1]).toMatchObject({
      message: 'Call back',
      private: true,
      person_contact_id: 5,
    });
  });

  it.each([
    ['template_required', ERRORS.template_required],
    ['contact_blocked', ERRORS.contact_blocked],
    ['channel_unavailable', ERRORS.channel_unavailable],
    ['no_reachable_channel', ERRORS.no_reachable_channel],
  ])('says %s in plain words', async (code, text) => {
    sendMessageAction.mockRejectedValueOnce({
      response: { data: { code, error: 'technical text' } },
    });
    wrapper = await mountReplyBox();

    await wrapper.vm.sendMessage({ message: 'Hello', private: false });

    expect(useAlert).toHaveBeenCalledWith(text);
  });

  it('names the other contact when the number is theirs', async () => {
    sendMessageAction.mockRejectedValueOnce({
      response: {
        data: {
          code: 'foreign_chat_identity',
          error: 'technical text',
          details: { contact_name: 'Nurlan' },
        },
      },
    });
    wrapper = await mountReplyBox();

    await wrapper.vm.sendMessage({ message: 'Hello', private: false });

    expect(useAlert).toHaveBeenCalledWith(
      ERRORS.foreign_chat_identity.replace('{name}', 'Nurlan')
    );
  });

  it('falls back to the message of the server for an error it has no words for', async () => {
    sendMessageAction.mockRejectedValueOnce({
      response: { data: { error: 'Something odd' } },
    });
    wrapper = await mountReplyBox();

    await wrapper.vm.sendMessage({ message: 'Hello', private: false });

    expect(useAlert).toHaveBeenCalledWith('Something odd');
  });

  it('turns the draft into the dialog of a call started from the box', async () => {
    wrapper = await mountReplyBox();

    wrapper.vm.onCallInitiated({ communication_thread_id: 77 });

    expect(promotePersonDialog).toHaveBeenCalledWith(expect.anything(), {
      contactId: 5,
      communicationThreadId: 77,
    });
  });

  it('keeps what is typed when the first message made the dialog, and drops the stored text of the draft', async () => {
    wrapper = await mountReplyBox();
    wrapper.vm.message = 'typed while the dialog appeared';

    mockChat.value = {
      id: 77,
      is_communication_thread: true,
      contact_id: 5,
      meta: { sender: { id: 5 } },
      channels: [
        {
          ...whatsappChannel,
          conversation_id: 301,
          channel_key: 'conversation:301',
        },
      ],
      messages: [],
    };
    await nextTick();
    await flushPromises();

    expect(wrapper.vm.message).toBe('typed while the dialog appeared');
    expect(wrapper.dispatchedDraftKeys).toEqual(
      expect.arrayContaining([
        'draft-draft-draft-5-contact-5-REPLY',
        'draft-draft-draft-5-contact-5-NOTE',
      ])
    );
  });

  describe('while the first message is on its way', () => {
    const sendingChat = () =>
      draftChat(
        [
          {
            ...whatsappChannel,
            requires_template: false,
            can_reply: true,
            can_send_text: true,
          },
        ],
        {
          messages: [
            {
              id: 'echo-1',
              echo_id: 'echo-1',
              status: 'progress',
              content: 'Hi',
            },
          ],
        }
      );

    it('locks the send, so a double click cannot make a second message', async () => {
      wrapper = await mountReplyBox({ chat: sendingChat() });
      wrapper.vm.message = 'Second';

      expect(wrapper.vm.isFirstSendInFlight).toBe(true);
      expect(wrapper.vm.isReplyButtonDisabled).toBe(true);

      await wrapper.vm.confirmOnSendReply();

      expect(sendMessageAction).not.toHaveBeenCalled();
    });

    it('opens no template window and sends no template meanwhile', async () => {
      wrapper = await mountReplyBox({ chat: sendingChat() });

      wrapper.vm.openWhatsappTemplateModal();
      await wrapper.vm.onSendWhatsAppReply({
        message: 'Shipping update',
        templateParams: { name: 'hello' },
      });

      expect(wrapper.vm.showWhatsAppTemplatesModal).toBe(false);
      expect(sendMessageAction).not.toHaveBeenCalled();
    });

    it('sends again once the first message has failed', async () => {
      const chat = sendingChat();
      chat.messages = [{ ...chat.messages[0], status: 'failed' }];
      wrapper = await mountReplyBox({ chat });

      expect(wrapper.vm.isFirstSendInFlight).toBe(false);
    });
  });

  it('starts on the channel the dialog was opened from, not on the one of the last activity', async () => {
    const sms = {
      conversation_id: null,
      inbox_id: 13,
      inbox_name: 'SMS',
      channel: 'Channel::Sms',
      channel_key: 'inbox:13',
      can_reply: true,
      can_send_text: true,
    };
    wrapper = await mountReplyBox({
      chat: draftChat([whatsappChannel, sms]),
      query: { replyInbox: '13' },
    });

    expect(wrapper.vm.selectedReplyConversationId).toBe('inbox:13');
  });

  it('starts on the default channel when the channel asked for cannot be written to', async () => {
    wrapper = await mountReplyBox({ query: { replyInbox: '99' } });

    expect(wrapper.vm.selectedReplyConversationId).toBe('inbox:12');
  });

  it('tells the empty screen which channel is selected', async () => {
    const replyChannelState = reactive({ key: null });
    wrapper = await mountReplyBox({
      chat: draftChat([
        whatsappChannel,
        {
          conversation_id: null,
          inbox_id: 13,
          inbox_name: 'SMS',
          channel: 'Channel::Sms',
          channel_key: 'inbox:13',
          can_reply: true,
          can_send_text: true,
        },
      ]),
      replyChannelState,
    });

    wrapper.vm.selectReplyChannel('inbox:13');
    await nextTick();

    expect(replyChannelState.key).toBe('inbox:13');
  });

  describe('communication thread channel switching', () => {
    const voiceChannel = {
      conversation_id: 401,
      inbox_id: 81,
      inbox_name: 'Voice Line',
      channel: 'Channel::Voice',
      channel_key: 'conversation:401',
      can_call: true,
      can_reply: false,
      can_send_text: false,
    };

    const templateParams = {
      name: 'synthetic_notice',
      language: 'en_US',
      processed_params: { body: { 1: 'ok' } },
    };

    it('clears the fallback voice conversationId and omits conversation_id when selecting an unlinked WhatsApp inbox on a voice-only thread', async () => {
      wrapper = await mountReplyBox({
        chat: {
          id: 707,
          is_communication_thread: true,
          contact_id: 5,
          meta: { sender: { id: 5 } },
          conversation_ids: [401],
          active_reply_channel_conversation_id: 401,
          active_reply_channel_key: 'conversation:401',
          channels: [voiceChannel, whatsappChannel],
          messages: [],
        },
      });
      const toggleTypingDispatch = vi.spyOn(wrapper.vm.$store, 'dispatch');

      expect(wrapper.vm.conversationId).toBe(401);

      wrapper.vm.selectReplyChannel('inbox:12');
      await nextTick();

      expect(wrapper.vm.conversationId).toBeNull();

      wrapper.vm.toggleTyping('on');
      expect(
        toggleTypingDispatch.mock.calls.filter(
          ([type]) => type === 'conversationTypingStatus/toggleTyping'
        )
      ).toHaveLength(0);

      wrapper.vm.openWhatsappTemplateModal();
      await nextTick();
      await wrapper.vm.onSendWhatsAppReply(
        {
          message: 'Template notice',
          templateParams,
        },
        wrapper.vm.whatsappTemplatesSession.token
      );

      const payload = sendMessageAction.mock.calls[0][1];
      expect(payload).toMatchObject({
        communicationThreadId: 707,
        channelKey: 'inbox:12',
        targetInboxId: WHATSAPP_INBOX_ID,
        templateParams,
      });
      const serialized = buildDialogMessageData(createPendingMessage(payload));
      expect(serialized).not.toHaveProperty('conversation_id');
      expect(serialized).toMatchObject({
        channel_key: 'inbox:12',
        target_inbox_id: WHATSAPP_INBOX_ID,
        template_params: templateParams,
      });
    });

    it('routes to a linked WhatsApp conversation in a mixed thread and clears conversation_id when switching to another unlinked WhatsApp inbox', async () => {
      const linkedWhatsapp = {
        ...whatsappChannel,
        conversation_id: 402,
        channel_key: 'conversation:402',
      };
      const secondUnlinkedWhatsapp = {
        ...whatsappChannel,
        inbox_id: 13,
        inbox_name: 'WhatsApp Secondary',
        channel_key: 'inbox:13',
      };

      wrapper = await mountReplyBox({
        chat: {
          id: 708,
          is_communication_thread: true,
          contact_id: 5,
          meta: { sender: { id: 5 } },
          conversation_ids: [401, 402],
          active_reply_channel_conversation_id: 401,
          channels: [voiceChannel, linkedWhatsapp, secondUnlinkedWhatsapp],
          messages: [],
        },
      });

      wrapper.vm.selectReplyChannel('conversation:402');
      await nextTick();
      expect(wrapper.vm.conversationId).toBe(402);

      wrapper.vm.openWhatsappTemplateModal();
      await nextTick();
      await wrapper.vm.onSendWhatsAppReply(
        {
          message: 'Linked template',
          templateParams,
        },
        wrapper.vm.whatsappTemplatesSession.token
      );
      const linkedSerialized = buildDialogMessageData(
        createPendingMessage(sendMessageAction.mock.calls[0][1])
      );
      expect(linkedSerialized).toMatchObject({
        conversation_id: 402,
        channel_key: 'conversation:402',
        target_inbox_id: WHATSAPP_INBOX_ID,
      });

      wrapper.vm.selectReplyChannel('inbox:13');
      await nextTick();
      expect(wrapper.vm.conversationId).toBeNull();

      wrapper.vm.openWhatsappTemplateModal();
      await nextTick();
      await wrapper.vm.onSendWhatsAppReply(
        {
          message: 'Unlinked secondary template',
          templateParams,
        },
        wrapper.vm.whatsappTemplatesSession.token
      );
      const unlinkedSerialized = buildDialogMessageData(
        createPendingMessage(sendMessageAction.mock.calls[1][1])
      );
      expect(unlinkedSerialized).not.toHaveProperty('conversation_id');
      expect(unlinkedSerialized).toMatchObject({
        channel_key: 'inbox:13',
        target_inbox_id: 13,
      });
    });

    it('keeps a closed Instagram conversation selected instead of silently auto-switching to unrelated Channel::Api inboxes', async () => {
      const instagramChannel = {
        conversation_id: 1398,
        inbox_id: 707,
        inbox_name: 'vconsult.kz',
        channel: 'Channel::Instagram',
        channel_key: 'conversation:1398',
        can_reply: false,
        can_send_text: false,
        requires_template: false,
        reply_window_open: false,
        disabled: true,
        disabled_reason: 'not_replyable',
        last_activity_at: 1710000400,
        primary: true,
      };
      const apiChannels = [901, 902, 903].map(id => ({
        conversation_id: null,
        inbox_id: id,
        inbox_name: `ТЕСТОВЫЙ ПО АПИ ${id}`,
        channel: 'Channel::Api',
        channel_key: `inbox:${id}`,
        can_reply: true,
        can_send_text: true,
        requires_template: false,
        reply_window_open: true,
        disabled: false,
        last_activity_at: null,
      }));

      wrapper = await mountReplyBox({
        chat: {
          id: 530,
          is_communication_thread: true,
          contact_id: 5,
          can_reply: true,
          meta: { sender: { id: 5 } },
          conversation_ids: [1398],
          channels: [instagramChannel, ...apiChannels],
          messages: [
            {
              id: 9001,
              conversation_id: 1398,
              inbox_id: 707,
              message_type: 1,
              content: 'Private reply',
              created_at: 1710000400,
            },
          ],
        },
      });

      expect(
        wrapper.vm.communicationChannels.map(channel => channel.channel_key)
      ).toEqual(['conversation:1398', 'inbox:901', 'inbox:902', 'inbox:903']);
      expect(wrapper.vm.selectedReplyConversationId).toBe('conversation:1398');
      expect(wrapper.vm.activeReplyChannel).toMatchObject({
        conversation_id: 1398,
        inbox_name: 'vconsult.kz',
      });
      expect(wrapper.vm.selectedChannelCanSendText).toBe(false);
      expect(wrapper.vm.replyType).toBe(REPLY_EDITOR_MODES.REPLY);
      expect(wrapper.vm.isPrivate).toBe(false);
      expect(wrapper.vm.isEditorDisabled).toBe(true);
      expect(wrapper.vm.composerUnavailableState).toMatchObject({
        type: 'restricted',
      });
      expect(wrapper.vm.composerUnavailableState.message).toContain(
        'vconsult.kz'
      );
      expect(
        wrapper
          .find('[data-testid="selected-channel-restricted-banner"]')
          .exists()
      ).toBe(false);

      // Switching to another inbox happens ONLY when the agent explicitly selects it.
      wrapper.vm.selectReplyChannel('inbox:901');
      await nextTick();

      expect(wrapper.vm.selectedReplyConversationId).toBe('inbox:901');
      expect(wrapper.vm.activeReplyChannel).toMatchObject({
        inbox_id: 901,
        channel: 'Channel::Api',
      });
      expect(wrapper.vm.selectedChannelCanSendText).toBe(true);
      expect(wrapper.vm.isPrivate).toBe(false);
      expect(wrapper.vm.isEditorDisabled).toBe(false);
      expect(wrapper.vm.composerUnavailableState).toBeNull();

      // Selecting vconsult.kz back restores its Layer 1 restricted state without forcing Private Note.
      wrapper.vm.selectReplyChannel('conversation:1398');
      await nextTick();

      expect(wrapper.vm.selectedReplyConversationId).toBe('conversation:1398');
      expect(wrapper.vm.selectedChannelCanSendText).toBe(false);
      expect(wrapper.vm.replyType).toBe(REPLY_EDITOR_MODES.REPLY);
      expect(wrapper.vm.composerUnavailableState?.type).toBe('restricted');
    });

    it('stays on Reply tab with Layer 1 calm state when re-clicking or switching between restricted channels, while Private Note stays unlocked', async () => {
      const restrictedInstagram = {
        conversation_id: 1398,
        inbox_id: 707,
        inbox_name: 'vconsult.kz',
        channel: 'Channel::Instagram',
        channel_key: 'conversation:1398',
        can_reply: false,
        can_send_text: false,
        requires_template: false,
        reply_window_open: false,
        disabled: true,
        disabled_reason: 'not_replyable',
        last_activity_at: 1710000400,
        primary: true,
      };
      const secondRestrictedInstagram = {
        conversation_id: 1399,
        inbox_id: 708,
        inbox_name: 'vconsult.backup',
        channel: 'Channel::Instagram',
        channel_key: 'conversation:1399',
        can_reply: false,
        can_send_text: false,
        requires_template: false,
        reply_window_open: false,
        disabled: true,
        disabled_reason: 'not_replyable',
        last_activity_at: 1710000300,
      };
      const replyableApiChannel = {
        conversation_id: null,
        inbox_id: 901,
        inbox_name: 'API Inbox',
        channel: 'Channel::Api',
        channel_key: 'inbox:901',
        can_reply: true,
        can_send_text: true,
        requires_template: false,
        reply_window_open: true,
        disabled: false,
        last_activity_at: null,
      };

      wrapper = await mountReplyBox({
        chat: {
          id: 531,
          is_communication_thread: true,
          contact_id: 5,
          can_reply: true,
          meta: { sender: { id: 5 } },
          conversation_ids: [1398, 1399],
          channels: [
            restrictedInstagram,
            secondRestrictedInstagram,
            replyableApiChannel,
          ],
          messages: [],
        },
      });

      expect(wrapper.vm.selectedReplyConversationId).toBe('conversation:1398');
      expect(wrapper.vm.replyType).toBe(REPLY_EDITOR_MODES.REPLY);
      expect(wrapper.vm.isOnPrivateNote).toBe(false);
      expect(wrapper.vm.composerUnavailableState?.type).toBe('restricted');

      // Re-clicking the already-selected restricted channel keeps Layer 1 state on Reply tab.
      wrapper.vm.selectReplyChannel('conversation:1398');
      await nextTick();

      expect(wrapper.vm.selectedReplyConversationId).toBe('conversation:1398');
      expect(wrapper.vm.replyType).toBe(REPLY_EDITOR_MODES.REPLY);
      expect(wrapper.vm.isPrivate).toBe(false);
      expect(wrapper.vm.composerUnavailableState?.type).toBe('restricted');

      // Switching directly between two restricted channels stays on Reply tab with Layer 1 state.
      wrapper.vm.selectReplyChannel('conversation:1399');
      await nextTick();

      expect(wrapper.vm.selectedReplyConversationId).toBe('conversation:1399');
      expect(wrapper.vm.replyType).toBe(REPLY_EDITOR_MODES.REPLY);
      expect(wrapper.vm.composerUnavailableState?.type).toBe('restricted');

      // Switching explicitly to Private Note always gives a normal unlocked editor.
      wrapper.vm.setReplyMode(REPLY_EDITOR_MODES.NOTE);
      await nextTick();

      expect(wrapper.vm.isOnPrivateNote).toBe(true);
      expect(wrapper.vm.isPrivate).toBe(true);
      expect(wrapper.vm.isEditorDisabled).toBe(false);
      expect(wrapper.vm.composerUnavailableState).toBeNull();
    });

    it('unlocks Reply editor live when channel opens and never hijacks an active Private Note draft', async () => {
      const makeThreadChat = canReply => ({
        id: 532,
        is_communication_thread: true,
        contact_id: 5,
        can_reply: true,
        meta: { sender: { id: 5 } },
        conversation_ids: [1398],
        channels: [
          {
            conversation_id: 1398,
            inbox_id: 707,
            inbox_name: 'vconsult.kz',
            channel: 'Channel::Instagram',
            channel_key: 'conversation:1398',
            can_reply: canReply,
            can_send_text: canReply,
            requires_template: false,
            reply_window_open: canReply,
            disabled: !canReply,
            disabled_reason: canReply ? null : 'not_replyable',
            last_activity_at: 1710000400,
            primary: true,
          },
          {
            conversation_id: null,
            inbox_id: 901,
            inbox_name: 'API Inbox',
            channel: 'Channel::Api',
            channel_key: 'inbox:901',
            can_reply: true,
            can_send_text: true,
            requires_template: false,
            reply_window_open: true,
            disabled: false,
            last_activity_at: null,
          },
        ],
        messages: [],
      });

      // Case 1: Reply tab starts in Layer 1 calm state and unlocks live when incoming DM opens the channel.
      wrapper = await mountReplyBox({ chat: makeThreadChat(false) });

      expect(wrapper.vm.selectedReplyConversationId).toBe('conversation:1398');
      expect(wrapper.vm.selectedChannelCanSendText).toBe(false);
      expect(wrapper.vm.replyType).toBe(REPLY_EDITOR_MODES.REPLY);
      expect(wrapper.vm.isEditorDisabled).toBe(true);
      expect(wrapper.vm.composerUnavailableState?.type).toBe('restricted');

      mockChat.value = makeThreadChat(true);
      await nextTick();

      expect(wrapper.vm.selectedChannelCanSendText).toBe(true);
      expect(wrapper.vm.replyType).toBe(REPLY_EDITOR_MODES.REPLY);
      expect(wrapper.vm.isOnPrivateNote).toBe(false);
      expect(wrapper.vm.isPrivate).toBe(false);
      expect(wrapper.vm.isEditorDisabled).toBe(false);
      expect(wrapper.vm.composerUnavailableState).toBeNull();

      wrapper.unmount();

      // Case 2: User-selected Private Note draft stays in NOTE mode on live unlock so the draft is never leaked publicly.
      wrapper = await mountReplyBox({ chat: makeThreadChat(false) });
      wrapper.vm.setReplyMode(REPLY_EDITOR_MODES.NOTE);
      wrapper.vm.message = 'Internal note in progress';
      await nextTick();

      expect(wrapper.vm.selectedChannelCanSendText).toBe(false);
      expect(wrapper.vm.isEditorDisabled).toBe(false);
      expect(wrapper.vm.replyType).toBe(REPLY_EDITOR_MODES.NOTE);

      mockChat.value = makeThreadChat(true);
      await nextTick();

      expect(wrapper.vm.selectedChannelCanSendText).toBe(true);
      expect(wrapper.vm.replyType).toBe(REPLY_EDITOR_MODES.NOTE);
      expect(wrapper.vm.isOnPrivateNote).toBe(true);
      expect(wrapper.vm.isPrivate).toBe(true);
      expect(wrapper.vm.message).toBe('Internal note in progress');
    });
  });
});

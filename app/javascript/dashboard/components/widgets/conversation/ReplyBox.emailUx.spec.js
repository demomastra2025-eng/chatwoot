import { afterEach, describe, expect, it, vi } from 'vitest';
import { createStore } from 'vuex';
import { flushPromises, shallowMount } from '@vue/test-utils';
import { nextTick, ref } from 'vue';

import ReplyBox from './ReplyBox.vue';
import ReplyEmailHead from './ReplyEmailHead.vue';
import WootInput from 'dashboard/components-next/input/Input.vue';
import ReplyTopPanel from 'dashboard/components/widgets/WootWriter/ReplyTopPanel.vue';
import { REPLY_EDITOR_MODES } from 'dashboard/components/widgets/WootWriter/constants';
import { INBOX_TYPES } from 'dashboard/helper/inbox';
import { LocalStorage } from 'shared/helpers/localStorage';
import { LOCAL_STORAGE_KEYS } from 'dashboard/constants/localStorage';

const mockChat = ref({});
const mockLastEmail = ref(null);
const mockSignatureEnabled = ref(false);
const mockMessageSignature = ref('');

vi.mock('vue-i18n', () => ({
  useI18n: () => ({ t: key => key }),
}));

vi.mock('dashboard/composables', () => ({
  useAlert: vi.fn(),
  useTrack: vi.fn(),
}));

vi.mock('dashboard/composables/useUISettings', () => ({
  useUISettings: () => ({
    uiSettings: ref({}),
    isEditorHotKeyEnabled: () => false,
    fetchSignatureFlagFromUISettings: () => mockSignatureEnabled.value,
    setQuotedReplyFlagForInbox: vi.fn(),
    fetchQuotedReplyFlagFromUISettings: () => false,
  }),
}));

vi.mock('dashboard/composables/useCaptain', () => ({
  useCaptain: () => ({
    captainTasksEnabled: ref(false),
    captainTextImprovementEnabled: ref(false),
  }),
}));

vi.mock('dashboard/composables/useKeyboardEvents', () => ({
  useKeyboardEvents: vi.fn(),
}));

vi.mock('dashboard/composables/utils/useKbd', () => ({
  useKbd: () => ref(''),
}));

vi.mock('dashboard/composables/useCopilotReply', () => ({
  useCopilotReply: () => ({
    isActive: ref(false),
    isActionsOnly: ref(false),
    isGenerating: ref(false),
    isButtonDisabled: ref(false),
    showEditor: ref(false),
    generatedContent: ref(''),
    suggestionMeta: ref(null),
    liveProgress: ref(null),
    streamingText: ref(''),
    pendingActions: ref([]),
    visibleActions: ref([]),
    actionLoadingById: ref({}),
    suggestionPhase: ref(null),
    suggestionNotice: ref(null),
    suggestionStale: ref(false),
    suggestionEngine: ref(null),
    isQueued: ref(false),
    canCancel: ref(false),
    canAccept: ref(false),
    editorTransitionKey: ref('default'),
    conversationId: ref(null),
    lastAcceptedMeta: ref(null),
    syncConversation: vi.fn(),
    detach: vi.fn(),
    pruneResolvedActions: vi.fn(),
    restoreForConversation: vi.fn(),
    toggleEditor: vi.fn(),
    execute: vi.fn(),
    accept: vi.fn(),
    dismiss: vi.fn(),
    dismissNotice: vi.fn(),
    retrySuggestion: vi.fn(),
    cancelGeneration: vi.fn(),
    setContentReady: vi.fn(),
    approveAction: vi.fn(),
    rejectAction: vi.fn(),
    closeAction: vi.fn(),
  }),
}));

const focusEditorSpy = vi.fn();

const MessageEditorStub = {
  name: 'WootMessageEditor',
  props: ['modelValue', 'disabled', 'isPrivate', 'placeholder'],
  emits: ['update:modelValue', 'focus', 'blur'],
  methods: {
    focusEditorInputField: focusEditorSpy,
  },
  template: `<textarea data-test-id="editor-stub" :value="modelValue" @input="$emit('update:modelValue', $event.target.value)" />`,
};

const WootInputStub = {
  name: 'WootInput',
  props: ['modelValue', 'placeholder', 'type'],
  emits: ['update:modelValue', 'input', 'blur'],
  template: `<input :value="modelValue" :type="type" :placeholder="placeholder" @input="e => { $emit('input', e.target.value); $emit('update:modelValue', e.target.value); }" @blur="$emit('blur')" />`,
};

const NextButtonStub = {
  name: 'NextButton',
  props: ['icon', 'label', 'variant', 'color', 'size'],
  emits: ['click'],
  template: `<button type="button" :data-icon="icon" :data-variant="variant" :data-color="color" :data-size="size" @click="$emit('click')"><slot>{{ label }}</slot></button>`,
};

const buildStore = ({
  inbox,
  inboxes,
  chat,
  lastEmail = null,
  dispatchSpy,
  initialDrafts = {},
}) => {
  mockChat.value = chat;
  mockLastEmail.value = lastEmail;
  const drafts = { ...initialDrafts };
  const inboxesRef = ref(inboxes || (inbox ? [inbox] : []));

  const store = createStore({
    getters: {
      getSelectedChat: () => mockChat.value,
      getMessageSignature: () => mockMessageSignature.value,
      getCurrentUser: () => ({ id: 7, name: 'Agent' }),
      getLastEmailInSelectedChat: () => mockLastEmail.value,
      'globalConfig/get': () => ({ directUploadsEnabled: false }),
      getCurrentAccountId: () => 1,
      'accounts/isFeatureEnabledonAccount': () => () => false,
      getAllConversations: () => [chat],
      'inboxes/getInboxes': () => inboxesRef.value,
      'inboxes/getInbox': () => id =>
        inboxesRef.value.find(item => item.id === id) || {},
      'inboxes/getConversationWhatsAppTemplates': () => () => [],
      'inboxes/getWhatsAppFlows': () => () => [],
      'contacts/getContact': () => () => chat.meta?.sender || {},
      'draftMessages/get': () => key => drafts[key] || '',
      'draftMessages/getContext': () => () => null,
      'draftMessages/getAiIdentity': () => () => null,
      'customViews/getCustomViewsByFilterType': () => () => [],
      'attributes/getAttributesByModel': () => () => [],
      'conversations/getSelectedChatAttachments': () => [],
    },
    actions: {
      createPendingMessageAndSend:
        dispatchSpy || vi.fn().mockResolvedValue({ id: 999 }),
      'draftMessages/set': (_ctx, { key, message }) => {
        drafts[key] = message;
      },
      'draftMessages/delete': (_ctx, { key }) => {
        delete drafts[key];
      },
      'draftMessages/setReplyEditorMode': vi.fn(),
      'conversationTypingStatus/toggleTyping': vi.fn(),
    },
  });
  return { store, inboxesRef };
};

const EMAIL_INBOX = {
  id: 50,
  channel_type: INBOX_TYPES.EMAIL,
  email: 'support@company.com',
  forward_to_email: 'fwd@company.com',
  medium: '',
};

const WHATSAPP_INBOX = {
  id: 60,
  channel_type: INBOX_TYPES.WHATSAPP,
  provider: 'whatsapp_cloud',
  medium: '',
};

const TELEGRAM_INBOX = {
  id: 70,
  channel_type: INBOX_TYPES.TELEGRAM,
  medium: '',
};

const makeChat = ({
  id = 101,
  inboxId = 50,
  email = 'customer@client.com',
  mailSubject = 'Contract terms',
} = {}) => ({
  id,
  inbox_id: inboxId,
  account_id: 1,
  can_reply: true,
  additional_attributes: { mail_subject: mailSubject },
  meta: {
    sender: {
      id: 200,
      name: 'Client User',
      email,
    },
  },
  messages: [],
});

const mountReplyBox = async ({
  inbox = EMAIL_INBOX,
  inboxes,
  chat = makeChat({ inboxId: inbox.id }),
  lastEmail = null,
  dispatchSpy = vi.fn().mockResolvedValue({ id: 999 }),
  wootInputComponent = WootInputStub,
  initialDrafts = {},
} = {}) => {
  const { store, inboxesRef } = buildStore({
    inbox,
    inboxes,
    chat,
    lastEmail,
    dispatchSpy,
    initialDrafts,
  });
  const wrapper = shallowMount(ReplyBox, {
    global: {
      plugins: [store],
      directives: { 'on-clickaway': {} },
      mocks: {
        $route: { name: 'conversation_through_id', query: {} },
        $t: key => key,
      },
      stubs: {
        Transition: { template: '<div><slot /></div>' },
        ReplyTopPanel: false,
        ReplyEmailHead: false,
        EditorModeToggle: true,
        CopilotMenuBar: true,
        NextButton: NextButtonStub,
        ButtonV4: NextButtonStub,
        'woot-input': wootInputComponent,
        NextInput: wootInputComponent,
        WootMessageEditor: MessageEditorStub,
        ReplyBottomPanel: true,
        ReplyBoxBanner: true,
        Banner: true,
        CopilotSuggestionNotice: true,
        CopilotEditorSection: true,
        CopilotReplyBottomPanel: true,
        WhatsappTemplates: true,
        SendWhatsAppFlowModal: true,
        EditContact: true,
        ContentTemplates: true,
        QuotedEmailPreview: true,
        AttachmentPreview: true,
        MessageSignatureMissingAlert: true,
        ReplyToMessage: true,
        EmojiInput: true,
        AudioRecorder: true,
        'woot-confirm-modal': true,
      },
    },
  });
  await flushPromises();
  return { wrapper, dispatchSpy, inboxesRef };
};

describe('ReplyBox email UX', () => {
  afterEach(() => {
    focusEditorSpy.mockClear();
    mockSignatureEnabled.value = false;
    mockMessageSignature.value = '';
    LocalStorage.remove(LOCAL_STORAGE_KEYS.DRAFT_MESSAGES);
    LocalStorage.remove(LOCAL_STORAGE_KEYS.MESSAGE_REPLY_TO);
  });

  it('resolves email with a missing inbox cache from conversation metadata', async () => {
    const chat = makeChat();
    chat.meta.channel = 'Channel::Email';
    const { wrapper } = await mountReplyBox({ chat, inboxes: [] });
    expect(wrapper.vm.isAnEmailChannel).toBe(true);
    expect(wrapper.vm.showReplyHead).toBe(true);
  });

  it('clears stale non-dirty BCC when replying to an older email', async () => {
    const olderEmail = {
      id: 91,
      message_type: 0,
      content_attributes: {
        email: {
          from: ['older@example.com'],
          cc: ['older-copy@example.com'],
          subject: 'Older topic',
        },
      },
    };
    const latestEmail = {
      id: 92,
      message_type: 0,
      content_attributes: {
        email: {
          from: ['latest@example.com'],
          cc: ['latest-copy@example.com'],
          bcc: ['secret@example.com'],
          subject: 'Latest topic',
        },
      },
    };
    const chat = makeChat({ email: 'older@example.com' });
    chat.messages = [olderEmail, latestEmail];
    const { wrapper } = await mountReplyBox({ chat, lastEmail: latestEmail });
    expect(wrapper.vm.bccEmails).toBe('secret@example.com');
    expect(wrapper.vm.emailFieldsDirty.bcc).toBe(false);
    LocalStorage.updateJsonStore(
      LOCAL_STORAGE_KEYS.MESSAGE_REPLY_TO,
      wrapper.vm.conversationId,
      olderEmail.id
    );
    wrapper.vm.onReplyToMessage();
    await nextTick();
    expect(wrapper.vm.bccEmails).toBe('');
    expect(wrapper.vm.emailSubject).toBe('Re: Older topic');
    expect(wrapper.vm.emailFieldsDirty.subject).toBe(false);
    const payload = wrapper.vm.getMessagePayload('Reply to older email');
    expect(payload.toEmails).toBe('older@example.com');
    expect(payload.ccEmails).toBe('older-copy@example.com');
    expect(payload.bccEmails).toBeUndefined();
    expect(payload.contentAttributes.in_reply_to).toBe(91);
  });

  it('prefills the selected email reply subject and recipients and preserves manual edits', async () => {
    const chat = makeChat();
    chat.messages = [
      {
        id: 91,
        message_type: 0,
        content_attributes: {
          email: {
            from: ['selected@example.com'],
            cc: ['copy@example.com'],
            subject: 'Selected subject',
          },
        },
      },
    ];
    const { wrapper } = await mountReplyBox({ chat });
    LocalStorage.updateJsonStore(
      LOCAL_STORAGE_KEYS.MESSAGE_REPLY_TO,
      wrapper.vm.conversationId,
      91
    );
    wrapper.vm.onReplyToMessage();
    await nextTick();
    expect(wrapper.vm.emailSubject).toBe('Re: Selected subject');
    expect(wrapper.vm.toEmails).toBe('selected@example.com');
    expect(wrapper.vm.ccEmails).toContain('copy@example.com');
    expect(wrapper.vm.isEmailReplyCollapsed).toBe(false);
    expect(wrapper.vm.shouldShowReplyToMessage).toBe(true);
    wrapper.vm.inReplyTo.content_attributes.email.subject =
      'Re: Selected subject';
    expect(wrapper.vm.resolveDefaultEmailSubject()).toBe(
      'Re: Selected subject'
    );
    wrapper.vm.emailFieldsDirty.to = true;
    wrapper.vm.toEmails = 'manual@example.com';
    wrapper.vm.onReplyToMessage();
    expect(wrapper.vm.toEmails).toBe('manual@example.com');
  });

  it('activates compact auto-grow email composer and allows collapsing/expanding without losing draft text', async () => {
    const lastEmail = {
      id: 77,
      message_type: 0,
      content_attributes: {
        email: {
          from: ['customer@client.com'],
          to: ['support@company.com'],
          cc: ['finance@client.com'],
          bcc: [],
          subject: 'Re: Contract terms',
        },
      },
    };
    const { wrapper } = await mountReplyBox({ lastEmail });

    expect(wrapper.find('.reply-box').classes()).toContain('is-email-composer');
    expect(wrapper.findComponent(MessageEditorStub).classes()).toContain(
      'email-auto-grow-editor'
    );
    expect(
      wrapper.findComponent(ReplyTopPanel).props('showCollapseButton')
    ).toBe(true);
    expect(wrapper.findComponent(ReplyEmailHead).exists()).toBe(true);
    expect(wrapper.vm.emailSubject).toBe('Re: Contract terms');

    // Type a draft before collapsing
    wrapper.vm.message = 'Draft response for the client';
    await nextTick();

    await wrapper
      .find('[data-test-id="email-reply-collapse-button"]')
      .trigger('click');
    await nextTick();

    expect(
      wrapper.find('[data-test-id="email-reply-collapsed-bar"]').exists()
    ).toBe(true);
    expect(
      wrapper.find('[data-test-id="email-reply-collapsed-draft"]').text()
    ).toContain('Draft response for the client');
    expect(
      wrapper.find('[data-test-id="reply-box-body"]').attributes('style')
    ).toContain('display: none');

    // Expand back and verify draft & focus
    await wrapper
      .find('[data-test-id="email-reply-expand-trigger"]')
      .trigger('click');
    await nextTick();

    expect(
      wrapper.find('[data-test-id="email-reply-collapsed-bar"]').exists()
    ).toBe(false);
    expect(wrapper.vm.message).toBe('Draft response for the client');
    expect(focusEditorSpy).toHaveBeenCalled();
  });

  it('auto-expands ReplyEmailHead and blocks sending when email validation fails', async () => {
    const dispatchSpy = vi.fn();
    const { wrapper } = await mountReplyBox({ dispatchSpy });

    wrapper.vm.message = 'Hello client';
    wrapper.vm.ccEmails = 'invalid-email-address';
    await nextTick();

    const head = wrapper.findComponent(ReplyEmailHead);
    expect(head.find('[data-test-id="email-head-fields"]').exists()).toBe(true);

    await wrapper.vm.onSendReply();
    await nextTick();

    expect(dispatchSpy).not.toHaveBeenCalled();
    expect(head.find('[data-test-id="email-head-fields"]').exists()).toBe(true);
    expect(head.find('[data-test-id="email-head-cc-error"]').exists()).toBe(
      true
    );
  });

  it('preserves email metadata (To, CC, BCC, edited Subject, In-Reply-To) in outgoing payload and switches cleanly to Private Note', async () => {
    const { wrapper } = await mountReplyBox();

    wrapper.vm.onToEmailsUpdate('customer@client.com');
    wrapper.vm.onCcEmailsUpdate('cc@client.com');
    wrapper.vm.onBccEmailsUpdate('bcc@client.com');
    wrapper.vm.onEmailSubjectUpdate('Re: Contract terms');
    wrapper.vm.inReplyTo = { id: 555 };
    await nextTick();

    const payload = wrapper.vm.getMessagePayload('Signed copy attached');
    expect(payload.toEmails).toBe('customer@client.com');
    expect(payload.ccEmails).toBe('cc@client.com');
    expect(payload.bccEmails).toBe('bcc@client.com');
    expect(payload.mailSubject).toBe('Re: Contract terms');
    expect(payload.contentAttributes.in_reply_to).toBe(555);

    // Switch to Private Note from collapsed state
    await wrapper
      .find('[data-test-id="email-reply-collapse-button"]')
      .trigger('click');
    await nextTick();
    await wrapper
      .find('[data-test-id="email-reply-collapsed-note-button"]')
      .trigger('click');
    await nextTick();

    expect(wrapper.vm.isOnPrivateNote).toBe(true);
    expect(
      wrapper.find('[data-test-id="email-reply-collapsed-bar"]').exists()
    ).toBe(false);
    expect(wrapper.find('.reply-box').classes()).not.toContain(
      'is-email-composer'
    );
    expect(wrapper.findComponent(ReplyEmailHead).exists()).toBe(false);

    const notePayload = wrapper.vm.getMessagePayload('Internal team note');
    expect(notePayload.private).toBe(true);
    expect(notePayload.toEmails).toBeUndefined();
    expect(notePayload.mailSubject).toBeUndefined();
  });

  it('keeps non-email channels (WhatsApp) completely untouched with zero email composer changes', async () => {
    const { wrapper } = await mountReplyBox({
      inbox: WHATSAPP_INBOX,
      chat: makeChat({ inboxId: WHATSAPP_INBOX.id }),
    });

    expect(wrapper.find('.reply-box').classes()).not.toContain(
      'is-email-composer'
    );
    expect(wrapper.findComponent(MessageEditorStub).classes()).not.toContain(
      'email-auto-grow-editor'
    );
    expect(
      wrapper.findComponent(ReplyTopPanel).props('showCollapseButton')
    ).toBe(false);
    expect(
      wrapper.find('[data-test-id="email-reply-collapse-button"]').exists()
    ).toBe(false);
    expect(
      wrapper.find('[data-test-id="email-reply-collapsed-bar"]').exists()
    ).toBe(false);
    expect(wrapper.findComponent(ReplyEmailHead).exists()).toBe(false);
  });

  it('preserves operator-edited To, CC, BCC, Subject, and draft when a new incoming email arrives in the same conversation', async () => {
    const initialEmail = {
      id: 77,
      message_type: 0,
      content_attributes: {
        email: {
          from: ['customer@client.com'],
          to: ['support@company.com'],
          cc: ['initial-cc@client.com'],
          bcc: [],
          subject: 'Initial topic',
        },
      },
    };
    const { wrapper } = await mountReplyBox({ lastEmail: initialEmail });

    const head = wrapper.findComponent(ReplyEmailHead);

    await nextTick();
    await head.find('[data-test-id="email-head-add-bcc"]').trigger('click');
    await nextTick();

    await head
      .find('[data-test-id="email-head-cc-input"]')
      .setValue('custom-cc@client.com');
    await head
      .find('[data-test-id="email-head-bcc-input"]')
      .setValue('audit@client.com');
    await head
      .find('[data-test-id="email-head-subject-input"]')
      .setValue('Operator custom subject');

    wrapper.vm.message = 'My in-progress draft';
    await nextTick();

    // Collapse composer before incoming email arrives
    await wrapper
      .find('[data-test-id="email-reply-collapse-button"]')
      .trigger('click');
    await nextTick();

    // New incoming email arrives in the SAME conversation
    mockLastEmail.value = {
      id: 78,
      message_type: 0,
      content_attributes: {
        email: {
          from: ['second-sender@client.com'],
          to: ['support@company.com'],
          cc: ['incoming-cc@client.com'],
          bcc: ['incoming-bcc@client.com'],
          subject: 'New incoming subject',
        },
      },
    };
    await nextTick();

    // Edited fields & draft remain untouched, unedited To updates cleanly
    expect(wrapper.vm.toEmails).toBe('second-sender@client.com');
    expect(wrapper.vm.ccEmails).toBe('custom-cc@client.com');
    expect(wrapper.vm.bccEmails).toBe('audit@client.com');
    expect(wrapper.vm.emailSubject).toBe('Operator custom subject');
    expect(wrapper.vm.message).toBe('My in-progress draft');
    expect(
      wrapper.find('[data-test-id="email-reply-collapsed-bar"]').exists()
    ).toBe(true);

    // Switching conversation resets dirty flags and loads new chat's recipients/subject
    mockChat.value = makeChat({
      id: 202,
      inboxId: EMAIL_INBOX.id,
      email: 'other@client.com',
      mailSubject: 'Another conversation topic',
    });
    mockLastEmail.value = {
      id: 90,
      message_type: 0,
      content_attributes: {
        email: {
          from: ['other@client.com'],
          to: ['support@company.com'],
          cc: ['other-cc@client.com'],
          bcc: [],
          subject: 'Another conversation topic',
        },
      },
    };
    await nextTick();

    expect(wrapper.vm.toEmails).toBe('other@client.com');
    expect(wrapper.vm.ccEmails).toBe('other-cc@client.com');
    expect(wrapper.vm.bccEmails).toBe('');
    expect(wrapper.vm.emailSubject).toBe('Another conversation topic');
    expect(wrapper.vm.emailFieldsDirty).toEqual({
      to: false,
      cc: false,
      bcc: false,
      subject: false,
    });
  });

  it('blocks send, preserves draft text, and auto-expands ReplyEmailHead for empty comma segments or internal whitespace', async () => {
    const dispatchSpy = vi.fn();
    const { wrapper } = await mountReplyBox({ dispatchSpy });
    const head = wrapper.findComponent(ReplyEmailHead);

    wrapper.vm.message = 'Important reply draft';
    wrapper.vm.onToEmailsUpdate('person@example.test, ,audit@example.test');
    await nextTick();

    await wrapper.vm.onSendReply();
    await nextTick();

    expect(dispatchSpy).not.toHaveBeenCalled();
    expect(wrapper.vm.message).toBe('Important reply draft');
    expect(head.find('[data-test-id="email-head-fields"]').exists()).toBe(true);
    expect(head.find('[data-test-id="email-head-to-error"]').exists()).toBe(
      true
    );

    // Collapse and test internal whitespace in CC
    wrapper.vm.onToEmailsUpdate('person@example.test');
    wrapper.vm.onCcEmailsUpdate('new user@example.test');
    head.vm.isExpanded = false;
    await nextTick();

    await wrapper.vm.onSendReply();
    await nextTick();

    expect(dispatchSpy).not.toHaveBeenCalled();
    expect(wrapper.vm.message).toBe('Important reply draft');
    expect(head.find('[data-test-id="email-head-fields"]').exists()).toBe(true);
    expect(head.find('[data-test-id="email-head-cc-error"]').exists()).toBe(
      true
    );

    // Collapse and test empty comma segment in BCC (must also reveal BCC input)
    wrapper.vm.onCcEmailsUpdate('');
    wrapper.vm.onBccEmailsUpdate('person@example.test, ,audit@example.test');
    head.vm.isExpanded = false;
    head.vm.showBcc = false;
    await nextTick();

    await wrapper.vm.onSendReply();
    await nextTick();

    expect(dispatchSpy).not.toHaveBeenCalled();
    expect(wrapper.vm.message).toBe('Important reply draft');
    expect(head.find('[data-test-id="email-head-fields"]').exists()).toBe(true);
    expect(head.find('[data-test-id="email-head-bcc-input"]').exists()).toBe(
      true
    );
    expect(head.find('[data-test-id="email-head-bcc-error"]').exists()).toBe(
      true
    );
  });

  it('omits mailSubject when replying to an earlier email without manual subject edit and syncs displayed subject', async () => {
    const earlierMessage = {
      id: 401,
      message_type: 0,
      content_attributes: {
        email: {
          subject: 'Earlier topic',
        },
      },
    };
    const latestEmail = {
      id: 402,
      message_type: 0,
      content_attributes: {
        email: {
          from: ['customer@client.com'],
          to: ['support@company.com'],
          cc: [],
          bcc: [],
          subject: 'Contract update',
        },
      },
    };
    const chat = makeChat({
      id: 105,
      inboxId: EMAIL_INBOX.id,
      mailSubject: 'Contract update',
    });
    chat.messages = [earlierMessage, latestEmail];

    const { wrapper } = await mountReplyBox({
      chat,
      lastEmail: latestEmail,
    });

    expect(wrapper.vm.emailSubject).toBe('Contract update');
    expect(wrapper.vm.emailFieldsDirty.subject).toBe(false);

    // Select reply to earlier email without manually editing Subject
    LocalStorage.updateJsonStore(LOCAL_STORAGE_KEYS.MESSAGE_REPLY_TO, 105, 401);
    wrapper.vm.onReplyToMessage();
    await nextTick();

    expect(wrapper.vm.inReplyTo.id).toBe(401);
    expect(wrapper.vm.emailSubject).toBe('Re: Earlier topic');
    expect(wrapper.vm.emailFieldsDirty.subject).toBe(false);

    const uneditedPayload = wrapper.vm.getMessagePayload('Following up');
    expect(uneditedPayload.contentAttributes.in_reply_to).toBe(401);
    expect(uneditedPayload.mailSubject).toBeUndefined();

    // Once operator manually edits Subject, explicit mailSubject is included
    wrapper.vm.onEmailSubjectUpdate('Custom revised topic');
    await nextTick();

    const editedPayload = wrapper.vm.getMessagePayload('Following up');
    expect(editedPayload.mailSubject).toBe('Custom revised topic');

    // Sending resets dirty flags so future replies default cleanly again
    wrapper.vm.message = 'Following up';
    await wrapper.vm.onSendReply();
    await flushPromises();
    expect(wrapper.vm.emailFieldsDirty).toEqual({
      to: false,
      cc: false,
      bcc: false,
      subject: false,
    });
  });

  it('never includes mailSubject on non-email channels even if conversation has mail_subject attribute', async () => {
    const telegramChat = makeChat({
      id: 301,
      inboxId: TELEGRAM_INBOX.id,
      mailSubject: 'Legacy email subject',
    });
    const { wrapper } = await mountReplyBox({
      inbox: TELEGRAM_INBOX,
      chat: telegramChat,
    });

    const payload = wrapper.vm.getMessagePayload('Hello on Telegram');
    expect(payload.mailSubject).toBeUndefined();
    expect(wrapper.vm.messagePlaceHolder).toBe('CONVERSATION.FOOTER.MSG_INPUT');
  });

  it('uses compact email placeholder and canonical NextButton actions in collapsed bar', async () => {
    const { wrapper } = await mountReplyBox();

    expect(wrapper.vm.messagePlaceHolder).toBe(
      'CONVERSATION.REPLYBOX.EMAIL_COMPOSER.COLLAPSED_PLACEHOLDER'
    );

    await wrapper
      .find('[data-test-id="email-reply-collapse-button"]')
      .trigger('click');
    await nextTick();

    const trigger = wrapper.find('[data-test-id="email-reply-expand-trigger"]');
    const noteBtn = wrapper.find(
      '[data-test-id="email-reply-collapsed-note-button"]'
    );
    const expandBtn = wrapper.find(
      '[data-test-id="email-reply-expand-button"]'
    );

    expect(trigger.attributes('data-variant')).toBe('ghost');
    expect(trigger.attributes('data-color')).toBe('slate');
    expect(trigger.attributes('data-size')).toBe('sm');
    expect(noteBtn.attributes('data-variant')).toBe('ghost');
    expect(noteBtn.attributes('data-color')).toBe('slate');
    expect(noteBtn.attributes('data-size')).toBe('sm');
    expect(expandBtn.attributes('data-variant')).toBe('ghost');
    expect(expandBtn.attributes('data-color')).toBe('slate');
    expect(expandBtn.attributes('data-size')).toBe('sm');
  });

  it('preserves edited BCC, To, CC, and Subject before blur when a new incoming email arrives using real WootInput', async () => {
    const initialEmail = {
      id: 91,
      message_type: 0,
      content_attributes: {
        email: {
          from: ['customer@client.com'],
          to: ['support@company.com'],
          cc: ['initial-cc@client.com'],
          bcc: ['initial-bcc@client.com'],
          subject: 'Initial subject',
        },
      },
    };
    const { wrapper } = await mountReplyBox({
      lastEmail: initialEmail,
      wootInputComponent: WootInput,
    });

    const head = wrapper.findComponent(ReplyEmailHead);

    await nextTick();

    // Edit BCC directly inside real WootInput WITHOUT calling blur
    const bccInput = head.find('[data-test-id="email-head-bcc-input"] input');
    await bccInput.setValue('edited-before-blur@client.com');
    await nextTick();

    expect(wrapper.vm.emailFieldsDirty.bcc).toBe(true);
    expect(wrapper.vm.emailFieldsDirty.to).toBe(false);
    expect(wrapper.vm.emailFieldsDirty.cc).toBe(false);
    expect(wrapper.vm.emailFieldsDirty.subject).toBe(false);

    // New incoming email arrives while cursor is still in BCC input
    mockLastEmail.value = {
      id: 92,
      message_type: 0,
      content_attributes: {
        email: {
          from: ['incoming-sender@client.com'],
          to: ['support@company.com'],
          cc: ['incoming-cc@client.com'],
          bcc: ['incoming-bcc@client.com'],
          subject: 'Incoming subject',
        },
      },
    };
    await nextTick();

    // Edited BCC must survive; untouched To/CC/Subject still sync cleanly
    expect(wrapper.vm.bccEmails).toBe('edited-before-blur@client.com');
    expect(bccInput.element.value).toBe('edited-before-blur@client.com');
    expect(wrapper.vm.toEmails).toBe('incoming-sender@client.com');
    expect(wrapper.vm.ccEmails).toBe(
      'incoming-cc@client.com, customer@client.com'
    );
    expect(wrapper.vm.emailSubject).toBe('Incoming subject');

    // Sending without blurring BCC dispatches the operator-edited BCC
    wrapper.vm.message = 'Sending without blur';
    const payload = wrapper.vm.getMessagePayload('Sending without blur');
    expect(payload.bccEmails).toBe('edited-before-blur@client.com');

    // Also verify immediate dirty tracking for To, CC, and Subject before blur
    await head
      .find('[data-test-id="email-head-to-input"] input')
      .setValue('manual-to@client.com');
    await head
      .find('[data-test-id="email-head-cc-input"] input')
      .setValue('manual-cc@client.com');
    await head
      .find('[data-test-id="email-head-subject-input"] input')
      .setValue('Manual subject');
    await nextTick();

    mockLastEmail.value = {
      id: 93,
      message_type: 0,
      content_attributes: {
        email: {
          from: ['third-sender@client.com'],
          to: ['support@company.com'],
          cc: ['third-cc@client.com'],
          bcc: ['third-bcc@client.com'],
          subject: 'Third subject',
        },
      },
    };
    await nextTick();

    expect(wrapper.vm.toEmails).toBe('manual-to@client.com');
    expect(wrapper.vm.ccEmails).toBe('manual-cc@client.com');
    expect(wrapper.vm.bccEmails).toBe('edited-before-blur@client.com');
    expect(wrapper.vm.emailSubject).toBe('Manual subject');
  });

  it('keeps the selected email recipients and subject pinned across async refreshes and falls back when cleared', async () => {
    const olderEmail = {
      id: 91,
      message_type: 0,
      content_attributes: {
        email: {
          from: ['older@example.com'],
          to: ['support@company.com'],
          cc: ['older-cc@example.com'],
          bcc: [],
          subject: 'Older topic',
        },
      },
    };
    const chat = makeChat();
    chat.messages = [olderEmail];
    const { wrapper } = await mountReplyBox({ chat, lastEmail: olderEmail });
    LocalStorage.updateJsonStore(
      LOCAL_STORAGE_KEYS.MESSAGE_REPLY_TO,
      chat.id,
      91
    );
    wrapper.vm.onReplyToMessage();
    await nextTick();

    const expectOlderRecipients = () => {
      expect(wrapper.vm.inReplyTo.id).toBe(91);
      expect(wrapper.vm.toEmails).toBe('older@example.com');
      expect(wrapper.vm.ccEmails).toBe(
        'older-cc@example.com, customer@client.com'
      );
      expect(wrapper.vm.bccEmails).toBe('');
      expect(wrapper.vm.emailSubject).toBe('Re: Older topic');
    };
    expectOlderRecipients();
    expect(
      Object.values(wrapper.vm.emailFieldsDirty).every(dirty => !dirty)
    ).toBe(true);

    const newerEmail = {
      id: 92,
      message_type: 0,
      content_attributes: {
        email: {
          from: ['newer@example.com'],
          to: ['support@company.com'],
          cc: ['newer-cc@example.com'],
          bcc: ['secret@example.com'],
          subject: 'Newer topic',
        },
      },
    };
    mockLastEmail.value = newerEmail;
    await nextTick();
    expectOlderRecipients();

    // Conversation refresh and deep latest-email mutations also preserve the target.
    mockChat.value = { ...chat, messages: [olderEmail, newerEmail] };
    await flushPromises();
    mockLastEmail.value.content_attributes.email.subject = 'Refreshed topic';
    await nextTick();
    expectOlderRecipients();

    LocalStorage.deleteFromJsonStore(
      LOCAL_STORAGE_KEYS.MESSAGE_REPLY_TO,
      chat.id
    );
    wrapper.vm.onReplyToMessage();
    await nextTick();
    expect(wrapper.vm.inReplyTo).toBeUndefined();
    expect(wrapper.vm.toEmails).toBe('newer@example.com');
    expect(wrapper.vm.ccEmails).toBe(
      'newer-cc@example.com, customer@client.com'
    );
    expect(wrapper.vm.bccEmails).toBe('secret@example.com');
    expect(wrapper.vm.emailSubject).toBe('Refreshed topic');
  });

  it('starts collapsed in reading mode on email open when no draft exists (even with auto-appended signature)', async () => {
    mockSignatureEnabled.value = true;
    mockMessageSignature.value = 'Best regards,\nAset';

    const { wrapper } = await mountReplyBox();

    expect(wrapper.find('.reply-box').classes()).toContain(
      'is-email-collapsed'
    );
    expect(
      wrapper.find('[data-test-id="email-reply-collapsed-bar"]').exists()
    ).toBe(true);
    expect(
      wrapper.find('[data-test-id="reply-box-body"]').attributes('style')
    ).toContain('display: none');
    expect(
      wrapper.find('[data-test-id="email-reply-collapsed-draft"]').exists()
    ).toBe(false);

    // Expanding focuses the editor, and collapsing while empty returns to reading mode
    await wrapper
      .find('[data-test-id="email-reply-expand-trigger"]')
      .trigger('click');
    await nextTick();

    expect(
      wrapper.find('[data-test-id="email-reply-collapsed-bar"]').exists()
    ).toBe(false);
    expect(focusEditorSpy).toHaveBeenCalled();

    await wrapper
      .find('[data-test-id="email-reply-collapse-button"]')
      .trigger('click');
    await nextTick();

    expect(
      wrapper.find('[data-test-id="email-reply-collapsed-bar"]').exists()
    ).toBe(true);
  });

  it('starts expanded when an email conversation already has a saved unsent draft and collapses/expands on conversation switch', async () => {
    const chatWithDraft = makeChat({ id: 201, inboxId: EMAIL_INBOX.id });
    const chatWithoutDraft = makeChat({ id: 202, inboxId: EMAIL_INBOX.id });

    const { wrapper } = await mountReplyBox({
      chat: chatWithDraft,
      initialDrafts: {
        'draft-conversation-201-contact-200-REPLY': 'Saved invoice follow-up',
      },
    });

    expect(
      wrapper.find('[data-test-id="email-reply-collapsed-bar"]').exists()
    ).toBe(false);
    expect(wrapper.vm.message).toBe('Saved invoice follow-up');

    // Switch to another email conversation with no saved draft -> collapses to sleek reading bar
    mockChat.value = chatWithoutDraft;
    await flushPromises();
    await nextTick();

    expect(
      wrapper.find('[data-test-id="email-reply-collapsed-bar"]').exists()
    ).toBe(true);

    // Switch back to the conversation with a saved draft -> expands automatically so draft is visible
    mockChat.value = chatWithDraft;
    await flushPromises();
    await nextTick();

    expect(
      wrapper.find('[data-test-id="email-reply-collapsed-bar"]').exists()
    ).toBe(false);
    expect(wrapper.vm.message).toBe('Saved invoice follow-up');
  });

  it('auto-expands from collapsed reading bar on Private Note click, mode shortcut, canned/editor insert, AI assist, and reply-to-message', async () => {
    const chat = makeChat({
      id: 210,
      inboxId: EMAIL_INBOX.id,
    });
    chat.messages = [{ id: 888, content: 'Original email body' }];
    const { wrapper } = await mountReplyBox({ chat });

    expect(
      wrapper.find('[data-test-id="email-reply-collapsed-bar"]').exists()
    ).toBe(true);

    // 1. Canned response / insert into editor
    wrapper.vm.addIntoEditor('Thank you for reaching out!');
    await nextTick();
    expect(
      wrapper.find('[data-test-id="email-reply-collapsed-bar"]').exists()
    ).toBe(false);

    // Collapse back
    wrapper.vm.message = '';
    wrapper.vm.collapseEmailReplyComposer();
    await nextTick();
    expect(
      wrapper.find('[data-test-id="email-reply-collapsed-bar"]').exists()
    ).toBe(true);

    // 2. AI Copilot trigger
    wrapper.vm.executeCopilotAction('reply_suggestion');
    await nextTick();
    expect(
      wrapper.find('[data-test-id="email-reply-collapsed-bar"]').exists()
    ).toBe(false);

    // Collapse back
    wrapper.vm.collapseEmailReplyComposer();
    await nextTick();

    // 3. Reply-to-message event
    LocalStorage.updateJsonStore(LOCAL_STORAGE_KEYS.MESSAGE_REPLY_TO, 210, 888);
    wrapper.vm.onReplyToMessage();
    await nextTick();
    expect(
      wrapper.find('[data-test-id="email-reply-collapsed-bar"]').exists()
    ).toBe(false);

    // Clear reply-to and collapse back
    wrapper.vm.inReplyTo = null;
    wrapper.vm.collapseEmailReplyComposer();
    await nextTick();

    // 4. ReplyTopPanel mode switch (Alt+P / Alt+L shortcut path)
    wrapper
      .findComponent(ReplyTopPanel)
      .vm.$emit('setReplyMode', REPLY_EDITOR_MODES.NOTE);
    await nextTick();
    expect(wrapper.vm.isOnPrivateNote).toBe(true);
    expect(
      wrapper.find('[data-test-id="email-reply-collapsed-bar"]').exists()
    ).toBe(false);
  });

  it('auto-expands the collapsed Email composer when an attachment is added via drag-and-drop', async () => {
    const chat = makeChat({ id: 220, inboxId: EMAIL_INBOX.id });
    const { wrapper } = await mountReplyBox({ chat });

    expect(
      wrapper.find('[data-test-id="email-reply-collapsed-bar"]').exists()
    ).toBe(true);

    // Simulate drag-and-drop file upload calling onFileUpload -> attachFile -> attachedFiles.push
    const originalFileReader = global.FileReader;
    class MockFileReader {
      readAsDataURL() {
        Promise.resolve().then(() => {
          this.result = 'data:application/pdf;base64,AA==';
          this.onloadend?.();
        });
      }
    }
    global.FileReader = MockFileReader;

    try {
      const droppedFile = new File(['hello'], 'contract.pdf', {
        type: 'application/pdf',
      });
      wrapper.vm.onFileUpload({
        name: droppedFile.name,
        type: droppedFile.type,
        size: droppedFile.size,
        file: droppedFile,
      });
      await flushPromises();
      await nextTick();

      expect(wrapper.vm.hasAttachments).toBe(1);
      expect(wrapper.vm.isEmailReplyCollapsed).toBe(false);
      expect(
        wrapper.find('[data-test-id="email-reply-collapsed-bar"]').exists()
      ).toBe(false);
    } finally {
      global.FileReader = originalFileReader;
    }
  });

  it('keeps composer expanded when explicitly switching channels to Email in a Communication Thread while preserving auto-collapse on async inbox hydration and conversation switch', async () => {
    const threadChat = {
      ...makeChat({ id: 230, inboxId: WHATSAPP_INBOX.id }),
      is_communication_thread: true,
      active_reply_channel: {
        channel_key: 'conversation:231',
        conversation_id: 231,
        inbox_id: WHATSAPP_INBOX.id,
        channel: INBOX_TYPES.WHATSAPP,
        can_reply: true,
      },
      channels: [
        {
          channel_key: 'conversation:231',
          conversation_id: 231,
          inbox_id: WHATSAPP_INBOX.id,
          channel: INBOX_TYPES.WHATSAPP,
          can_reply: true,
          last_activity_at: 200,
        },
        {
          channel_key: 'conversation:232',
          conversation_id: 232,
          inbox_id: EMAIL_INBOX.id,
          channel: INBOX_TYPES.EMAIL,
          can_reply: true,
          last_activity_at: 100,
        },
      ],
    };

    const { wrapper } = await mountReplyBox({
      inbox: WHATSAPP_INBOX,
      inboxes: [WHATSAPP_INBOX, EMAIL_INBOX],
      chat: threadChat,
    });

    expect(wrapper.vm.isAnEmailChannel).toBe(false);
    expect(
      wrapper.find('[data-test-id="email-reply-collapsed-bar"]').exists()
    ).toBe(false);

    // Clicking the channel selector blurs the editor before selectReplyChannel fires
    wrapper.vm.isFocused = false;
    wrapper.vm.selectReplyChannel('conversation:232');
    await nextTick();
    await nextTick();

    expect(wrapper.vm.isAnEmailChannel).toBe(true);
    expect(wrapper.vm.isEmailReplyCollapsed).toBe(false);
    expect(
      wrapper.find('[data-test-id="email-reply-collapsed-bar"]').exists()
    ).toBe(false);

    // Switching to another Email conversation without a draft still auto-collapses
    mockChat.value = makeChat({ id: 235, inboxId: EMAIL_INBOX.id });
    await flushPromises();
    await nextTick();

    expect(wrapper.vm.isAnEmailChannel).toBe(true);
    expect(
      wrapper.find('[data-test-id="email-reply-collapsed-bar"]').exists()
    ).toBe(true);

    // Initial async inbox hydration (inbox missing on mount, loaded later) still auto-collapses
    const hydratingChat = makeChat({ id: 240, inboxId: EMAIL_INBOX.id });
    const { wrapper: hydratingWrapper, inboxesRef } = await mountReplyBox({
      inbox: WHATSAPP_INBOX,
      inboxes: [],
      chat: hydratingChat,
    });

    expect(hydratingWrapper.vm.isAnEmailChannel).toBe(false);
    inboxesRef.value = [EMAIL_INBOX];
    await nextTick();
    await nextTick();

    expect(hydratingWrapper.vm.isAnEmailChannel).toBe(true);
    expect(
      hydratingWrapper
        .find('[data-test-id="email-reply-collapsed-bar"]')
        .exists()
    ).toBe(true);
  });
});

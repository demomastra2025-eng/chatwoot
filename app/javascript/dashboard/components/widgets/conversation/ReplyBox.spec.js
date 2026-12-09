import { afterEach, describe, expect, it, vi } from 'vitest';

import { LocalStorage } from 'shared/helpers/localStorage';
import { LOCAL_STORAGE_KEYS } from 'dashboard/constants/localStorage';
import draftMessages from 'dashboard/store/modules/draftMessages';
import ReplyBox from './ReplyBox.vue';

const replyButtonLabel = context =>
  ReplyBox.computed.replyButtonLabel.call({
    isEditorHotKeyEnabled: () => false,
    shortcutKey: '⌘+Enter',
    isCommunicationVoiceReplyAction: false,
    isCommunicationCallReplyAction: false,
    isCommunicationThreadConversation: false,
    activeReplyChannel: null,
    isEditingMessage: false,
    isPrivate: false,
    $t: key =>
      ({
        'CONVERSATION.COMMUNICATION_THREAD.CALL_ACTION': 'Позвонить',
        'CONVERSATION.REPLYBOX.SEND': 'Отправить',
        'CONVERSATION.REPLYBOX.CREATE': 'Заметка',
        'CONVERSATION.UPDATE_MESSAGE': 'Обновить',
      })[key] || key,
    ...context,
  });

describe('ReplyBox', () => {
  afterEach(() => {
    vi.restoreAllMocks();
    LocalStorage.remove(LOCAL_STORAGE_KEYS.DRAFT_MESSAGES);
  });

  it('persists the latest reply synchronously before a stale-chunk refresh', () => {
    const state = { records: {} };
    const context = {
      message: '  Latest unsaved reply  ',
      maxLength: 5000,
      conversationIdByRoute: 42,
      replyType: 'reply',
      accountId: 1,
      currentUser: { id: 7 },
      copilotAcceptedMeta: {},
      draftContext: ReplyBox.methods.draftContext,
      saveDraft: ReplyBox.methods.saveDraft,
      getDraftKey: ReplyBox.methods.getDraftKey,
      $store: {
        dispatch: (_action, payload) =>
          draftMessages.actions.set(
            {
              commit: (mutation, data) =>
                draftMessages.mutations[mutation](state, data),
            },
            payload
          ),
      },
    };

    ReplyBox.methods.flushDraftBeforeStaleChunkRefresh.call(context);

    expect(LocalStorage.get(LOCAL_STORAGE_KEYS.DRAFT_MESSAGES)).toEqual({
      'draft-conversation-42-reply': {
        message: '  Latest unsaved reply  ',
        context: {
          accountId: 1,
          userId: 7,
          conversationId: 42,
          replyType: 'reply',
          entityKind: 'conversation',
        },
        aiIdentity: null,
      },
    });
  });

  it('keeps the saved reply draft when refreshing while editing a sent message', () => {
    const state = { records: {} };
    const context = {
      message: 'Edited sent message',
      maxLength: 5000,
      conversationIdByRoute: 42,
      replyType: 'reply',
      isEditingMessage: true,
      saveDraft: ReplyBox.methods.saveDraft,
      getDraftKey: ReplyBox.methods.getDraftKey,
      $store: {
        dispatch: (_action, payload) =>
          draftMessages.actions.set(
            {
              commit: (mutation, data) =>
                draftMessages.mutations[mutation](state, data),
            },
            payload
          ),
      },
    };
    draftMessages.actions.set(
      {
        commit: (mutation, data) =>
          draftMessages.mutations[mutation](state, data),
      },
      { key: 'draft-conversation-42-reply', message: 'Saved composed reply' }
    );

    ReplyBox.methods.flushDraftBeforeStaleChunkRefresh.call(context);

    expect(LocalStorage.get(LOCAL_STORAGE_KEYS.DRAFT_MESSAGES)).toEqual({
      'draft-conversation-42-reply': {
        message: 'Saved composed reply',
        context: null,
        aiIdentity: null,
      },
    });
  });

  it('disables the text editor on Reply tab for communication-thread voice channels while keeping Private Note unlocked', () => {
    expect(
      ReplyBox.computed.isEditorDisabled.call({
        isCommunicationVoiceReplyAction: true,
        isCommunicationCallReplyAction: true,
        isAWhatsAppChannel: false,
        isAPIInbox: false,
        isOnPrivateNote: false,
        selectedChannelCanReply: true,
        selectedChannelCanSendText: false,
      })
    ).toBe(true);
    expect(
      ReplyBox.computed.isEditorDisabled.call({
        isCommunicationVoiceReplyAction: false,
        isCommunicationCallReplyAction: false,
        isAWhatsAppChannel: false,
        isAPIInbox: false,
        isOnPrivateNote: true,
        selectedChannelCanReply: false,
        selectedChannelCanSendText: false,
      })
    ).toBe(false);
  });

  it('disables public text send for communication-thread voice channels', () => {
    expect(
      ReplyBox.computed.isReplyButtonDisabled.call({
        isCommunicationVoiceReplyAction: true,
        isCommunicationCallReplyAction: true,
        isEditorDisabled: false,
        isATwitterInbox: false,
        hasAttachments: false,
        hasRecordedAudio: false,
        isMessageEmpty: false,
        isEditingMessageUnchanged: false,
        message: 'Нужно перезвонить клиенту',
        maxLength: 1000,
      })
    ).toBe(true);
  });

  it('does not treat voice channel selection as a call action in private note mode', () => {
    expect(
      ReplyBox.computed.isCommunicationVoiceReplyAction.call({
        isCommunicationThreadConversation: true,
        isOnPrivateNote: true,
        activeReplyChannel: { channel: 'Channel::Voice' },
      })
    ).toBe(false);
  });

  it('keeps private note send enabled when a voice channel is selected', () => {
    expect(
      ReplyBox.computed.isReplyButtonDisabled.call({
        isCommunicationVoiceReplyAction: false,
        isCommunicationCallReplyAction: false,
        isEditorDisabled: false,
        isATwitterInbox: false,
        hasAttachments: false,
        hasRecordedAudio: false,
        isMessageEmpty: false,
        isEditingMessageUnchanged: false,
        message: 'Внутренняя заметка',
        maxLength: 1000,
      })
    ).toBe(false);
  });

  it('keeps recorded-audio send disabled until the audio is attached', () => {
    expect(
      ReplyBox.computed.isReplyButtonDisabled.call({
        isCommunicationCallReplyAction: false,
        isEditorDisabled: false,
        isATwitterInbox: false,
        hasAttachments: false,
        hasRecordedAudio: true,
        isMessageEmpty: true,
        isEditingMessageUnchanged: false,
        message: '',
        maxLength: 1000,
      })
    ).toBe(true);

    expect(
      ReplyBox.computed.isReplyButtonDisabled.call({
        isCommunicationCallReplyAction: false,
        isEditorDisabled: false,
        isATwitterInbox: false,
        hasAttachments: 1,
        hasRecordedAudio: true,
        isMessageEmpty: true,
        isEditingMessageUnchanged: false,
        message: '',
        maxLength: 1000,
      })
    ).toBe(false);
  });

  it('does not build an empty WhatsApp text payload when there are no attachments', () => {
    const context = {
      attachedFiles: [],
      isAnInstagramChannel: false,
      isATiktokChannel: false,
      message: '',
      conversationId: 42,
      sender: { name: 'Agent' },
      setReplyToInPayload: payload => payload,
    };

    expect(
      ReplyBox.methods.getMultipleMessagesPayload.call(context, '')
    ).toEqual([]);
  });

  it('disables the text editor on Reply tab for direct voice-channel conversations', () => {
    expect(
      ReplyBox.computed.isEditorDisabled.call({
        isCommunicationVoiceReplyAction: true,
        isCommunicationCallReplyAction: true,
        isAWhatsAppChannel: false,
        isAPIInbox: false,
        isOnPrivateNote: false,
        selectedChannelCanReply: true,
        selectedChannelCanSendText: false,
      })
    ).toBe(true);
  });

  it('treats direct voice-channel conversations as call actions', () => {
    expect(
      ReplyBox.computed.isCommunicationVoiceReplyAction.call({
        isCommunicationThreadConversation: false,
        isOnPrivateNote: false,
        isAVoiceChannel: true,
        activeReplyChannel: null,
      })
    ).toBe(true);
  });

  it('treats the selected WhatsApp Official call action as a communication-thread call action', () => {
    const activeReplyChannel = {
      channel: 'Channel::Whatsapp',
      communication_action: 'call',
      channel_key: 'conversation:44:action:call',
    };

    expect(
      ReplyBox.computed.isCommunicationCallReplyAction.call({
        isCommunicationThreadConversation: true,
        isOnPrivateNote: false,
        activeReplyChannel,
      })
    ).toBe(true);
    expect(
      replyButtonLabel({
        isCommunicationCallReplyAction: true,
        isCommunicationThreadConversation: true,
        activeReplyChannel,
      })
    ).toBe('Позвонить');
    expect(
      ReplyBox.computed.showFileUpload.call({
        isCommunicationCallReplyAction: true,
      })
    ).toBe(false);
    expect(
      ReplyBox.computed.showWhatsappTemplates.call({
        isCommunicationCallReplyAction: true,
      })
    ).toBe(false);
  });

  it('treats the selected direct WhatsApp Official call action as a call action', () => {
    const directContext = {
      isCommunicationThreadConversation: false,
      isOnPrivateNote: false,
      selectedDirectReplyAction: 'call',
      isAWhatsAppCloudChannel: true,
      inbox: { calling_enabled: true },
    };

    expect(
      ReplyBox.computed.isDirectWhatsappCallReplyAction.call(directContext)
    ).toBe(true);
    expect(
      ReplyBox.computed.isCommunicationCallReplyAction.call({
        ...directContext,
        isDirectWhatsappCallReplyAction: true,
        isAVoiceChannel: false,
      })
    ).toBe(true);
    expect(
      ReplyBox.computed.isEditorDisabled.call({
        isCommunicationCallReplyAction: true,
        isAWhatsAppChannel: true,
        isAPIInbox: false,
        isOnPrivateNote: false,
        selectedChannelCanSendText: false,
      })
    ).toBe(true);
    expect(
      ReplyBox.computed.isWhatsappTemplateOnly.call({
        isCommunicationCallReplyAction: true,
        isAWhatsAppChannel: true,
        isDraftOfficialWhatsApp: false,
        isOnPrivateNote: false,
        selectedChannelCanSendText: false,
        isEditingMessage: false,
      })
    ).toBe(false);
    expect(
      replyButtonLabel({
        isCommunicationCallReplyAction: true,
        isCommunicationThreadConversation: false,
        isAWhatsAppCloudChannel: true,
      })
    ).toBe('Позвонить');
    expect(
      ReplyBox.computed.showFileUpload.call({
        isCommunicationCallReplyAction: true,
      })
    ).toBe(false);
    expect(
      ReplyBox.methods.isAValidEvent.call({
        isCommunicationCallReplyAction: true,
        showUserMentions: false,
        showMentions: false,
        showCannedMenu: false,
        showVariablesMenu: false,
        isFocused: true,
        isEditorHotKeyEnabled: () => true,
      })
    ).toBe(false);
  });

  it('stores the selected direct reply action', () => {
    const context = { selectedDirectReplyAction: 'message' };

    ReplyBox.methods.selectDirectReplyAction.call(context, 'call');
    expect(context.selectedDirectReplyAction).toBe('call');

    ReplyBox.methods.selectDirectReplyAction.call(context);
    expect(context.selectedDirectReplyAction).toBe('message');
  });

  it('does not force direct voice-channel conversations into private note mode', () => {
    expect(
      ReplyBox.computed.isPrivate.call({
        selectedChannelCanReply: false,
        isAWhatsAppChannel: false,
        isAPIInbox: false,
        isAVoiceChannel: true,
        isOnPrivateNote: false,
      })
    ).toBe(false);
    expect(
      ReplyBox.computed.composerUnavailableState.call({
        isPrivateNoteUnavailable: false,
        isOnPrivateNote: false,
        isEditingMessage: false,

        isCommunicationCallReplyAction: true,
        blockedReplyReason: null,
        voiceCallUnavailableMessage: 'Voice call only (+77001234567)',
      })
    ).toMatchObject({
      type: 'voice_call',
      message: 'Voice call only (+77001234567)',
    });
  });

  it('treats communication-thread voice channels as replyable call channels', () => {
    expect(
      ReplyBox.computed.selectedChannelCanReply.call({
        isCommunicationThreadConversation: true,
        activeReplyChannel: {
          channel: 'Channel::Voice',
          can_reply: false,
          disabled: false,
        },
      })
    ).toBe(true);
  });

  it('keeps template-required WhatsApp channels actionable without allowing free-text input', () => {
    const context = {
      isCommunicationThreadConversation: true,
      activeReplyChannel: {
        channel: 'Channel::Whatsapp',
        can_reply: false,
        can_send_text: false,
        requires_template: true,
      },
      isAWhatsAppChannel: true,
      isAPIInbox: false,
      isOnPrivateNote: false,
    };

    context.selectedChannelCanReply =
      ReplyBox.computed.selectedChannelCanReply.call(context);
    context.selectedChannelCanSendText =
      ReplyBox.computed.selectedChannelCanSendText.call(context);

    expect(context.selectedChannelCanReply).toBe(true);
    expect(context.selectedChannelCanSendText).toBe(false);
    expect(ReplyBox.computed.isEditorDisabled.call(context)).toBe(true);
    expect(
      ReplyBox.computed.showWhatsappTemplates.call({
        inboxId: 143,
        isPrivate: false,
        $store: {
          getters: {
            // The button follows the templates visible in conversations.
            'inboxes/getConversationWhatsAppTemplates': inboxId =>
              inboxId === 143 ? [{ name: 'approved_template' }] : [],
          },
        },
      })
    ).toBe(true);
  });

  it('keeps WhatsApp text input enabled when the selected thread channel can send text', () => {
    const context = {
      isCommunicationThreadConversation: true,
      activeReplyChannel: {
        channel: 'Channel::Whatsapp',
        can_reply: true,
        can_send_text: true,
        requires_template: false,
      },
      isAWhatsAppChannel: true,
      isAPIInbox: false,
      isOnPrivateNote: false,
    };

    context.selectedChannelCanReply =
      ReplyBox.computed.selectedChannelCanReply.call(context);
    context.selectedChannelCanSendText =
      ReplyBox.computed.selectedChannelCanSendText.call(context);

    expect(context.selectedChannelCanReply).toBe(true);
    expect(context.selectedChannelCanSendText).toBe(true);
    expect(ReplyBox.computed.isEditorDisabled.call(context)).toBe(false);
  });

  it('falls back to the cached active reply channel when thread channels are not hydrated yet', () => {
    const activeReplyChannel = {
      conversation_id: 22,
      inbox_id: 154,
      channel: 'Channel::Whatsapp',
    };
    const context = {
      currentChat: {
        is_communication_thread: true,
        channels: [],
        active_reply_channel: activeReplyChannel,
      },
      selectedReplyConversationId: null,
    };

    expect(ReplyBox.computed.activeReplyChannel.call(context)).toEqual(
      activeReplyChannel
    );
  });

  it('uses cached thread inbox id for templates when active reply channel is not available', () => {
    expect(
      ReplyBox.computed.inboxId.call({
        isCommunicationThreadConversation: true,
        activeReplyChannel: null,
        currentChat: {
          active_reply_channel_inbox_id: 154,
          inbox_id: 155,
        },
      })
    ).toBe(154);
  });

  it('keeps reply mode when a selected communication-thread voice channel changes', () => {
    const context = {
      isOnPrivateNote: false,
      selectedChannelCanReply: false,
      isAWhatsAppChannel: false,
      isAPIInbox: false,
      isAVoiceChannel: true,
      replyType: 'NOTE',
    };

    ReplyBox.methods.syncReplyModeWithSelectedChannel.call(context);

    expect(context.replyType).toBe('REPLY');
  });

  it('uses the selected child conversation for thread reply actions while keeping the route id synthetic', () => {
    const context = {
      isCommunicationThreadConversation: true,
      activeReplyChannel: { conversation_id: 22 },
      currentChat: { id: 7 },
    };

    expect(ReplyBox.computed.conversationId.call(context)).toBe(22);
    expect(ReplyBox.computed.conversationIdByRoute.call(context)).toBe(7);
  });

  it('uses the selected child conversation id for the reply-to banner state', () => {
    const replyToMessage = {
      id: 501,
      conversation_id: 22,
      content: 'quote me',
    };
    const storageSpy = vi
      .spyOn(LocalStorage, 'getFromJsonStore')
      .mockReturnValue(replyToMessage.id);
    const context = {
      conversationId: 22,
      currentChat: {
        id: 7,
        is_communication_thread: true,
        messages: [replyToMessage],
      },
      inReplyTo: null,
    };

    ReplyBox.methods.fetchAndSetReplyTo.call(context);

    expect(storageSpy).toHaveBeenCalledWith(expect.any(String), 22);
    expect(context.inReplyTo).toEqual(replyToMessage);
  });

  it('uses call text without keyboard shortcut for communication-thread voice channels', () => {
    expect(
      replyButtonLabel({
        isCommunicationVoiceReplyAction: true,
        isCommunicationCallReplyAction: true,
        isCommunicationThreadConversation: true,
        activeReplyChannel: { channel: 'Channel::Voice' },
      })
    ).toBe('Позвонить');
  });

  it('uses call text without keyboard shortcut for direct voice-channel conversations', () => {
    expect(
      replyButtonLabel({
        isCommunicationVoiceReplyAction: true,
        isCommunicationCallReplyAction: true,
        isCommunicationThreadConversation: false,
        isAVoiceChannel: true,
      })
    ).toBe('Позвонить');
  });

  it('keeps private note text and shortcut when a voice channel is selected', () => {
    expect(
      replyButtonLabel({
        isCommunicationVoiceReplyAction: false,
        isCommunicationThreadConversation: true,
        activeReplyChannel: { channel: 'Channel::Voice' },
        isPrivate: true,
      })
    ).toBe('Заметка (↵)');
  });

  it('keeps send text for non-voice communication-thread channels', () => {
    expect(
      replyButtonLabel({
        isCommunicationThreadConversation: true,
        activeReplyChannel: { channel: 'Channel::WhatsappWeb' },
      })
    ).toBe('Отправить (↵)');
  });

  it('does not expose editor keyboard send events for voice call actions', () => {
    expect(
      ReplyBox.methods.isAValidEvent.call({
        isCommunicationVoiceReplyAction: true,
        isCommunicationCallReplyAction: true,
        showUserMentions: false,
        showMentions: false,
        showCannedMenu: false,
        showVariablesMenu: false,
        isFocused: true,
        isEditorHotKeyEnabled: () => true,
      })
    ).toBe(false);
  });

  it('attaches copilot contentAttributes and reports sent feedback when sending an accepted copilot reply', async () => {
    const TasksAPI = (await import('dashboard/api/captain/tasks')).default;
    const feedbackSpy = vi
      .spyOn(TasksAPI, 'feedback')
      .mockResolvedValue({ data: { ok: true } });
    const dispatchSpy = vi.fn().mockResolvedValue({ id: 777 });

    const context = {
      conversationIdByRoute: 42,
      channelType: 'Channel::Whatsapp',
      sendWithSignature: false,
      messageSignature: '',
      inReplyTo: {},
      decorateMessagePayload: payload => ({ ...payload }),
      normalizeMessageForCopilotComparison:
        ReplyBox.methods.normalizeMessageForCopilotComparison,
      getDraftKey: () => 'conversation-42',
      removeFromDraft: vi.fn(),
      sendMessageAnalyticsData: ReplyBox.methods.sendMessageAnalyticsData,
      $store: {
        dispatch: dispatchSpy,
      },
      $t: key => key,
    };

    await ReplyBox.methods.sendMessage.call(
      context,
      {
        conversationId: 42,
        message: 'Здравствуйте! Записали на 15:00.',
        private: false,
      },
      'Здравствуйте! Записали на 15:00.',
      'Здравствуйте! Свободно в 15:00.',
      {
        requestId: 'req-99',
        suggestionRequestId: 'sr-99',
        action: 'reply_suggestion',
        followUpCount: 1,
        conversationId: 42,
      }
    );

    expect(dispatchSpy).toHaveBeenCalledWith(
      'createPendingMessageAndSend',
      expect.objectContaining({
        contentAttributes: expect.objectContaining({
          copilot: {
            assisted: true,
            edited_before_send: true,
            action: 'reply_suggestion',
            request_id: 'req-99',
            suggestion_request_id: 'sr-99',
            follow_up_count: 1,
          },
        }),
      })
    );
    expect(feedbackSpy).toHaveBeenCalledWith({
      conversationId: 42,
      requestId: 'req-99',
      suggestionRequestId: 'sr-99',
      copilotAction: 'reply_suggestion',
      outcome: 'sent',
      editedBeforeSend: true,
      followUpCount: 1,
      messageId: 777,
      generatedText: 'Здравствуйте! Свободно в 15:00.',
      finalText: 'Здравствуйте! Записали на 15:00.',
    });
  });

  it('omits foreign voice conversationId when sending a WhatsApp template to an unlinked inbox from a Voice-only thread', async () => {
    const dispatchSpy = vi.fn().mockResolvedValue({ id: 9001 });
    const voiceChannel = {
      conversation_id: 29280,
      inbox_id: 194,
      inbox_name: 'Voice',
      channel: 'Channel::Voice',
      channel_key: 'conversation:29280',
      can_call: true,
      can_reply: false,
      can_send_text: false,
    };
    const whatsappUnlinkedChannel = {
      conversation_id: null,
      inbox_id: 199,
      inbox_name: 'WhatsApp Cloud',
      channel: 'Channel::Whatsapp',
      channel_key: 'inbox:199',
      requires_template: true,
      can_reply: false,
      can_send_text: false,
    };
    const currentChat = {
      id: 14581,
      is_communication_thread: true,
      active_reply_channel_conversation_id: 29280,
      conversation_ids: [29280],
      channels: [voiceChannel, whatsappUnlinkedChannel],
    };

    const context = {
      isDraft: false,
      isAlternativeReply: false,
      isCommunicationThreadConversation: true,
      isFirstSendInFlight: false,
      isOnPrivateNote: false,
      currentChat,
      selectedReplyConversationId: 'inbox:199',
      activeReplyChannel: whatsappUnlinkedChannel,
      sendWithSignature: false,
      messageSignature: '',
      inReplyTo: {},
      hideWhatsappTemplatesModal: vi.fn(),
      removeFromDraft: vi.fn(),
      getDraftKey: vi.fn(() => 'draft-key'),
      canDispatchTemplateModalSend: vi.fn(() => true),
      sendMessageAnalyticsData: vi.fn(),
      normalizeMessageForCopilotComparison:
        ReplyBox.methods.normalizeMessageForCopilotComparison,
      decorateMessagePayload: ReplyBox.methods.decorateMessagePayload,
      sendMessage: ReplyBox.methods.sendMessage,
      $store: { dispatch: dispatchSpy },
      $t: key => key,
    };
    Object.defineProperty(context, 'conversationId', {
      get: () => ReplyBox.computed.conversationId.call(context),
    });

    expect(context.conversationId).toBeNull();

    await ReplyBox.methods.onSendWhatsAppReply.call(context, {
      message: 'Missed call follow-up',
      templateParams: { name: 'missed_call', language: 'ru' },
    });

    expect(dispatchSpy).toHaveBeenCalledTimes(1);
    const [actionName, sentPayload] = dispatchSpy.mock.calls[0];
    expect(actionName).toBe('createPendingMessageAndSend');
    expect(sentPayload).toMatchObject({
      message: 'Missed call follow-up',
      templateParams: { name: 'missed_call', language: 'ru' },
      communicationThreadId: 14581,
      channelKey: 'inbox:199',
      targetInboxId: 199,
    });
    expect(sentPayload).not.toHaveProperty('conversationId');
    expect(sentPayload).not.toHaveProperty('conversation_id');
  });

  it('omits foreign conversationId when switching from an existing channel to an unlinked inbox for a regular message, while preserving linked channels and private notes', async () => {
    const dispatchSpy = vi.fn().mockResolvedValue({ id: 9002 });
    const instagramChannel = {
      conversation_id: 77,
      inbox_id: 101,
      inbox_name: 'Instagram',
      contact_inbox_id: 501,
      channel: 'Channel::Instagram',
      channel_key: 'conversation:77',
      can_reply: true,
      can_send_text: true,
    };
    const emailUnlinkedChannel = {
      conversation_id: null,
      inbox_id: 303,
      inbox_name: 'Email',
      contact_inbox_id: 3003,
      channel: 'Channel::Email',
      channel_key: 'inbox:303',
      can_reply: true,
      can_send_text: true,
    };
    const currentChat = {
      id: 8,
      is_communication_thread: true,
      active_reply_channel_conversation_id: 77,
      conversation_ids: [77],
      channels: [instagramChannel, emailUnlinkedChannel],
    };

    const buildContext = ({ selectedKey, activeChannel, isPrivate }) => {
      const ctx = {
        isDraft: false,
        isAlternativeReply: false,
        isCommunicationThreadConversation: true,
        isOnPrivateNote: isPrivate,
        isPrivate,
        currentChat,
        selectedReplyConversationId: selectedKey,
        activeReplyChannel: activeChannel,
        attachedFiles: [],
        sender: { id: 1 },
        ccEmails: '',
        bccEmails: '',
        toEmails: '',
        sendWithSignature: false,
        messageSignature: '',
        inReplyTo: {},
        getMessageWithQuotedEmailText: msg => msg,
        setReplyToInPayload: payload => payload,
        setVoiceNoteInPayload: payload => payload,
        removeFromDraft: vi.fn(),
        getDraftKey: vi.fn(() => 'draft-key'),
        canDispatchTemplateModalSend: vi.fn(() => true),
        sendMessageAnalyticsData: vi.fn(),
        normalizeMessageForCopilotComparison:
          ReplyBox.methods.normalizeMessageForCopilotComparison,
        decorateMessagePayload: ReplyBox.methods.decorateMessagePayload,
        $store: { dispatch: dispatchSpy },
        $t: key => key,
      };
      Object.defineProperties(ctx, {
        conversationId: {
          get: () => ReplyBox.computed.conversationId.call(ctx),
        },
        privateNoteTargetConversationId: {
          get: () =>
            ReplyBox.computed.privateNoteTargetConversationId.call(ctx),
        },
      });
      return ctx;
    };

    // 1. Switched to unlinked inbox:303 -> foreign conversationId 77 omitted
    const unlinkedCtx = buildContext({
      selectedKey: 'inbox:303',
      activeChannel: emailUnlinkedChannel,
      isPrivate: false,
    });
    expect(unlinkedCtx.conversationId).toBeNull();
    const unlinkedPayload = ReplyBox.methods.getMessagePayload.call(
      unlinkedCtx,
      'Switching to email'
    );
    await ReplyBox.methods.sendMessage.call(unlinkedCtx, unlinkedPayload);
    expect(dispatchSpy.mock.calls[0][1]).toMatchObject({
      message: 'Switching to email',
      communicationThreadId: 8,
      channelKey: 'inbox:303',
      targetInboxId: 303,
      targetContactInboxId: 3003,
    });
    expect(dispatchSpy.mock.calls[0][1]).not.toHaveProperty('conversationId');

    // 2. Linked conversation:77 -> conversationId 77 preserved
    const linkedCtx = buildContext({
      selectedKey: 'conversation:77',
      activeChannel: instagramChannel,
      isPrivate: false,
    });
    expect(linkedCtx.conversationId).toBe(77);
    const linkedPayload = ReplyBox.methods.getMessagePayload.call(
      linkedCtx,
      'Reply on Instagram'
    );
    await ReplyBox.methods.sendMessage.call(linkedCtx, linkedPayload);
    expect(dispatchSpy.mock.calls[1][1]).toMatchObject({
      message: 'Reply on Instagram',
      conversationId: 77,
      communicationThreadId: 8,
      channelKey: 'conversation:77',
      targetInboxId: 101,
    });

    // 3. Private note while unlinked inbox selected -> targets existing linked conversation 77 cleanly
    const privateNoteCtx = buildContext({
      selectedKey: 'inbox:303',
      activeChannel: emailUnlinkedChannel,
      isPrivate: true,
    });
    const notePayload = ReplyBox.methods.getMessagePayload.call(
      privateNoteCtx,
      'Internal note'
    );
    await ReplyBox.methods.sendMessage.call(privateNoteCtx, notePayload);
    expect(dispatchSpy.mock.calls[2][1]).toMatchObject({
      message: 'Internal note',
      private: true,
      conversationId: 77,
      communicationThreadId: 8,
      channelKey: 'conversation:77',
      targetInboxId: 101,
    });
  });
});

import {
  buildCommunicationThreadConversation,
  buildCommunicationChannelFromMessage,
  buildCommunicationChannelFromRealtimePayload,
  decoratePayloadWithCommunicationThread,
  filterConversationsByCommunicationThreadMode,
  getNotificationCommunicationThreadId,
  getCommunicationContactIdentityLabel,
  getCommunicationReplyChannel,
  getCommunicationReplyChannels,
  getCommunicationReplyInboxId,
  getCommunicationThreadChannelFilterInboxes,
  getCommunicationThreadChannelInboxes,
  getCommunicationThreadDisplayInboxId,
  getCommunicationThreadTypingTargetIds,
  isCommunicationCallChannel,
  isCommunicationWhatsappCallChannel,
  buildPersonDialogChat,
  getDefaultReplyChannel,
  isDraftDialog,
  getUniqueCommunicationChannels,
  isCommunicationVoiceChannel,
  isMessageInCommunicationThread,
} from '../communicationThreadHelper';

describe('#getNotificationCommunicationThreadId', () => {
  it('reads both API and normalized notification payloads', () => {
    expect(
      getNotificationCommunicationThreadId({ communication_thread_id: 41 })
    ).toBe(41);
    expect(
      getNotificationCommunicationThreadId({ communicationThreadId: 42 })
    ).toBe(42);
    expect(
      getNotificationCommunicationThreadId({
        primary_actor: { communication_thread_id: 43 },
      })
    ).toBe(43);
  });

  it('returns nothing for conversations outside a thread', () => {
    expect(
      getNotificationCommunicationThreadId({ communication_thread_id: null })
    ).toBeFalsy();
    expect(getNotificationCommunicationThreadId(undefined)).toBeUndefined();
  });
});

const whatsappChannel = {
  conversation_id: 11,
  inbox_id: 101,
  inbox_name: 'WhatsApp',
  contact_inbox_id: 1001,
  channel: 'Channel::WhatsappWeb',
  medium: 'whatsapp_web',
  can_reply: true,
  last_activity_at: 100,
  primary: true,
  channel_key: 'conversation:11',
};

const telegramChannel = {
  conversation_id: 22,
  inbox_id: 202,
  inbox_name: 'Telegram',
  contact_inbox_id: 2002,
  channel: 'Channel::Telegram',
  medium: 'telegram',
  can_reply: true,
  last_activity_at: 200,
  primary: false,
  channel_key: 'conversation:22',
};

const whatsappOfficialCallChannel = {
  conversation_id: 33,
  inbox_id: 303,
  inbox_name: 'WhatsApp Official',
  contact_inbox_id: 3003,
  channel: 'Channel::Whatsapp',
  medium: null,
  can_reply: true,
  can_send_text: true,
  can_call: true,
  media_server_enabled: true,
  last_activity_at: 300,
  primary: false,
  channel_key: 'conversation:33',
};

const emailUnlinkedChannel = {
  conversation_id: null,
  inbox_id: 303,
  inbox_name: 'Email',
  contact_inbox_id: 3003,
  channel: 'Channel::Email',
  medium: 'email',
  can_reply: true,
  last_activity_at: 300,
  primary: false,
  channel_key: 'inbox:303',
};

const olderWhatsappDuplicate = {
  ...whatsappChannel,
  conversation_id: 44,
  can_reply: false,
  can_send_text: false,
  last_activity_at: 50,
  channel_key: 'conversation:44',
};

const disabledApiChannel = {
  conversation_id: 55,
  inbox_id: 505,
  inbox_name: 'API',
  channel: 'Channel::Api',
  can_reply: false,
  can_send_text: false,
  requires_template: false,
  last_activity_at: 500,
  channel_key: 'conversation:55',
};

// A thread whose only dialog is in Instagram (closed reply window) while the
// contact phone number gives a WhatsApp reply capability without a dialog.
const instagramDialogChannel = {
  conversation_id: 77,
  inbox_id: 707,
  inbox_name: 'Instagram',
  channel: 'Channel::Instagram',
  can_reply: false,
  can_send_text: false,
  last_activity_at: 400,
  primary: true,
  channel_key: 'conversation:77',
};

const whatsappCapabilityChannel = {
  conversation_id: null,
  inbox_id: 101,
  inbox_name: 'WhatsApp',
  channel: 'Channel::WhatsappWeb',
  medium: 'whatsapp_web',
  can_reply: true,
  can_send_text: true,
  last_activity_at: 0,
  primary: false,
  channel_key: 'inbox:101',
};

describe('communicationThreadHelper', () => {
  describe('#filterConversationsByCommunicationThreadMode', () => {
    it('keeps same-id child conversations out of communication thread lists', () => {
      const childConversation = {
        id: 630,
        status: 'open',
        meta: { sender: { id: 1 } },
      };
      const communicationThread = {
        id: 630,
        communication_thread_id: 630,
        is_communication_thread: true,
        status: 'open',
        meta: { sender: { id: 1 } },
      };
      const conversationList = [childConversation, communicationThread];

      expect(
        filterConversationsByCommunicationThreadMode(conversationList, true)
      ).toEqual([communicationThread]);
      expect(
        filterConversationsByCommunicationThreadMode(conversationList, false)
      ).toEqual([childConversation]);
    });
  });

  describe('#getUniqueCommunicationChannels', () => {
    it('keeps distinct linked conversations even when they share an inbox', () => {
      expect(
        getUniqueCommunicationChannels([
          olderWhatsappDuplicate,
          telegramChannel,
          whatsappChannel,
        ])
      ).toEqual([telegramChannel, whatsappChannel, olderWhatsappDuplicate]);
    });

    it('deduplicates repeated snapshots of the same linked conversation', () => {
      expect(
        getUniqueCommunicationChannels([
          { ...whatsappChannel, can_reply: false, last_activity_at: 50 },
          whatsappChannel,
        ])
      ).toEqual([whatsappChannel]);
    });

    it('orders ISO, second, and millisecond channel timestamps consistently', () => {
      const baseTimestamp = 1_710_000_000;
      const channels = [
        { ...whatsappChannel, last_activity_at: baseTimestamp },
        {
          ...telegramChannel,
          last_activity_at: (baseTimestamp + 100) * 1000,
        },
        {
          ...whatsappOfficialCallChannel,
          last_activity_at: new Date(
            (baseTimestamp + 200) * 1000
          ).toISOString(),
        },
      ];

      expect(
        getUniqueCommunicationChannels(channels).map(
          channel => channel.conversation_id
        )
      ).toEqual([33, 22, 11]);
      expect(
        getCommunicationReplyChannel({ channels, messages: [] })
      ).toMatchObject({ conversation_id: 33 });
    });

    it('uses normalized activity when choosing a duplicate channel snapshot', () => {
      const baseTimestamp = 1_710_000_000;
      const newerSnapshot = {
        ...whatsappChannel,
        last_activity_at: new Date((baseTimestamp + 100) * 1000).toISOString(),
      };

      expect(
        getUniqueCommunicationChannels([
          { ...whatsappChannel, last_activity_at: baseTimestamp },
          newerSnapshot,
        ])
      ).toEqual([newerSnapshot]);
    });
  });

  describe('#getCommunicationReplyChannels', () => {
    it('keeps only actionable reply channels after inbox deduplication', () => {
      expect(
        getCommunicationReplyChannels([
          olderWhatsappDuplicate,
          disabledApiChannel,
          whatsappChannel,
        ])
      ).toEqual([whatsappChannel]);
    });

    it('expands WhatsApp Official calling into separate write and call actions', () => {
      expect(
        getCommunicationReplyChannels([whatsappOfficialCallChannel])
      ).toEqual([
        {
          ...whatsappOfficialCallChannel,
          communication_action: 'message',
          message_channel_key: 'conversation:33',
          channel_key: 'conversation:33',
        },
        {
          ...whatsappOfficialCallChannel,
          communication_action: 'call',
          message_channel_key: 'conversation:33',
          channel_key: 'conversation:33:action:call',
          can_reply: true,
          can_send_text: false,
          can_send_attachments: false,
          requires_template: false,
          disabled: false,
          disabled_reason: null,
        },
      ]);
    });

    it('keeps already expanded WhatsApp Official actions idempotent', () => {
      const expandedChannels = getCommunicationReplyChannels([
        whatsappOfficialCallChannel,
      ]);

      expect(getCommunicationReplyChannels(expandedChannels)).toEqual(
        expandedChannels
      );
    });
  });

  describe('#getCommunicationThreadChannelInboxes', () => {
    it('builds chat-list filter inboxes from actual linked thread channels only', () => {
      expect(
        getCommunicationThreadChannelInboxes([
          {
            id: 7,
            is_communication_thread: true,
            channels: [
              olderWhatsappDuplicate,
              whatsappChannel,
              telegramChannel,
            ],
          },
          {
            id: 8,
            is_communication_thread: true,
            channels: [disabledApiChannel],
          },
          {
            id: 9,
            is_communication_thread: false,
            channels: [emailUnlinkedChannel],
          },
        ])
      ).toEqual([
        {
          id: 505,
          name: 'API',
          channel_type: 'Channel::Api',
          medium: undefined,
        },
        {
          id: 202,
          name: 'Telegram',
          channel_type: 'Channel::Telegram',
          medium: 'telegram',
        },
        {
          id: 101,
          name: 'WhatsApp',
          channel_type: 'Channel::WhatsappWeb',
          medium: 'whatsapp_web',
        },
      ]);
    });

    it('keeps the channel switcher aligned with the active status route', () => {
      expect(
        getCommunicationThreadChannelInboxes(
          [
            {
              id: 7,
              is_communication_thread: true,
              channels: [
                {
                  ...telegramChannel,
                  conversation_id: 44,
                  inbox_id: 404,
                  contact_inbox_id: 4004,
                  status: 'resolved',
                  last_activity_at: 300,
                },
                {
                  ...telegramChannel,
                  status: 'open',
                },
              ],
            },
          ],
          'open'
        )
      ).toEqual([
        {
          id: 202,
          name: 'Telegram',
          channel_type: 'Channel::Telegram',
          medium: 'telegram',
        },
      ]);
    });

    it('disambiguates duplicate channel labels without changing routing ids', () => {
      expect(
        getCommunicationThreadChannelInboxes(
          [
            {
              id: 7,
              is_communication_thread: true,
              channels: [
                { ...telegramChannel, status: 'open' },
                {
                  ...telegramChannel,
                  conversation_id: 33,
                  inbox_id: 203,
                  contact_inbox_id: 2003,
                  status: 'open',
                  channel_key: 'conversation:33',
                },
              ],
            },
          ],
          'open'
        )
      ).toEqual([
        {
          id: 202,
          name: 'Telegram',
          display_name: 'Telegram #202',
          channel_type: 'Channel::Telegram',
          medium: 'telegram',
        },
        {
          id: 203,
          name: 'Telegram',
          display_name: 'Telegram #203',
          channel_type: 'Channel::Telegram',
          medium: 'telegram',
        },
      ]);
    });
  });

  describe('#getCommunicationThreadChannelFilterInboxes', () => {
    it('builds the chat-list channel selector from all accessible inboxes, not current status threads', () => {
      expect(
        getCommunicationThreadChannelFilterInboxes([
          {
            id: 202,
            name: 'Telegram',
            channel_type: 'Channel::Telegram',
            medium: 'telegram',
          },
          {
            id: 101,
            name: 'WhatsApp',
            channel_type: 'Channel::WhatsappWeb',
            medium: 'whatsapp_web',
          },
          {
            id: 404,
            name: 'Empty Voice',
            channel_type: 'Channel::Voice',
            medium: 'voice',
          },
        ])
      ).toEqual([
        {
          id: 404,
          name: 'Empty Voice',
          channel_type: 'Channel::Voice',
          medium: 'voice',
        },
        {
          id: 202,
          name: 'Telegram',
          channel_type: 'Channel::Telegram',
          medium: 'telegram',
        },
        {
          id: 101,
          name: 'WhatsApp',
          channel_type: 'Channel::WhatsappWeb',
          medium: 'whatsapp_web',
        },
      ]);
    });

    it('disambiguates duplicate account inbox labels without hiding empty channels', () => {
      expect(
        getCommunicationThreadChannelFilterInboxes([
          {
            id: 202,
            name: 'Telegram',
            channel_type: 'Channel::Telegram',
            medium: 'telegram',
          },
          {
            id: 203,
            name: 'Telegram',
            channel_type: 'Channel::Telegram',
            medium: 'telegram',
          },
        ])
      ).toEqual([
        {
          id: 202,
          name: 'Telegram',
          display_name: 'Telegram #202',
          channel_type: 'Channel::Telegram',
          medium: 'telegram',
        },
        {
          id: 203,
          name: 'Telegram',
          display_name: 'Telegram #203',
          channel_type: 'Channel::Telegram',
          medium: 'telegram',
        },
      ]);
    });
  });

  describe('#getCommunicationContactIdentityLabel', () => {
    it('prefers contact channel profile identity over target inbox names', () => {
      expect(
        getCommunicationContactIdentityLabel({
          inbox_name: 'Business Telegram',
          source_id: 'telegram-target',
          channel_profile: { username: 'client_login' },
        })
      ).toBe('client_login');
    });

    it('falls back to contact inbox source id when no profile identity exists', () => {
      expect(
        getCommunicationContactIdentityLabel({
          inbox_name: '+77100005175',
          source_id: '+77000008623',
        })
      ).toBe('+77000008623');
    });
  });

  describe('#isCommunicationVoiceChannel', () => {
    it('detects voice channels only', () => {
      expect(isCommunicationVoiceChannel({ channel: 'Channel::Voice' })).toBe(
        true
      );
      expect(isCommunicationVoiceChannel(whatsappChannel)).toBe(false);
      expect(isCommunicationVoiceChannel(null)).toBe(false);
    });
  });

  describe('#isCommunicationCallChannel', () => {
    it('detects voice channels and the virtual WhatsApp call action', () => {
      const [, callAction] = getCommunicationReplyChannels([
        whatsappOfficialCallChannel,
      ]);

      expect(isCommunicationCallChannel({ channel: 'Channel::Voice' })).toBe(
        true
      );
      expect(isCommunicationWhatsappCallChannel(callAction)).toBe(true);
      expect(isCommunicationCallChannel(callAction)).toBe(true);
      expect(isCommunicationCallChannel(whatsappOfficialCallChannel)).toBe(
        false
      );
    });
  });

  describe('#getCommunicationReplyChannel', () => {
    it('uses the channel of the latest incoming replyable message by default', () => {
      const chat = {
        channels: [whatsappChannel, telegramChannel],
        messages: [
          { id: 1, conversation_id: 11, message_type: 0, created_at: 10 },
          { id: 2, conversation_id: 22, message_type: 0, created_at: 20 },
        ],
      };

      expect(getCommunicationReplyChannel(chat)).toEqual(telegramChannel);
    });

    it('uses the channel of the last activity, whoever made it: a message of the staff counts like one of the person', () => {
      const chat = {
        channels: [whatsappChannel, telegramChannel],
        messages: [
          { id: 1, conversation_id: 22, message_type: 0, created_at: 10 },
          { id: 2, conversation_id: 11, message_type: 1, created_at: 20 },
        ],
      };

      expect(getCommunicationReplyChannel(chat)).toEqual(whatsappChannel);
    });

    it('does not let a private note, an activity line or a call card decide the channel', () => {
      const chat = {
        channels: [whatsappChannel, telegramChannel],
        messages: [
          { id: 1, conversation_id: 22, message_type: 0, created_at: 10 },
          {
            id: 2,
            conversation_id: 11,
            message_type: 1,
            private: true,
            created_at: 20,
          },
          { id: 3, conversation_id: 11, message_type: 2, created_at: 30 },
          {
            id: 4,
            conversation_id: 11,
            message_type: 1,
            content_type: 'voice_call',
            created_at: 40,
          },
        ],
      };

      expect(getCommunicationReplyChannel(chat)).toEqual(telegramChannel);
    });

    it('respects an explicitly selected reply conversation', () => {
      const chat = {
        channels: [whatsappChannel, telegramChannel],
        messages: [
          { id: 1, conversation_id: 22, message_type: 0, created_at: 20 },
        ],
      };

      expect(getCommunicationReplyChannel(chat, 11)).toEqual(whatsappChannel);
    });

    it('keeps a channel chosen before the dialog had a conversation: inbox:ID is the conversation made in that inbox', () => {
      const chat = {
        channels: [whatsappChannel, telegramChannel],
        messages: [],
      };

      expect(getCommunicationReplyChannel(chat, 'inbox:202')).toEqual(
        telegramChannel
      );
    });

    it('maps a selected duplicate child conversation back to the single inbox channel', () => {
      const chat = {
        channels: [whatsappChannel, olderWhatsappDuplicate, telegramChannel],
        messages: [],
      };

      expect(getCommunicationReplyChannel(chat, 44)).toEqual(whatsappChannel);
    });

    it('respects an explicitly selected WhatsApp call action', () => {
      const chat = {
        channels: [whatsappOfficialCallChannel, telegramChannel],
        messages: [],
      };

      expect(
        getCommunicationReplyChannel(chat, 'conversation:33:action:call')
      ).toMatchObject({
        conversation_id: 33,
        inbox_id: 303,
        communication_action: 'call',
        channel_key: 'conversation:33:action:call',
      });
    });
  });

  describe('#decoratePayloadWithCommunicationThread', () => {
    it('sends through the selected reply channel, not the list inbox of the thread', () => {
      const chat = {
        id: 8,
        is_communication_thread: true,
        inbox_id: 707,
        channels: [instagramDialogChannel, whatsappCapabilityChannel],
        messages: [],
      };

      expect(
        decoratePayloadWithCommunicationThread(
          { message: 'Hi' },
          chat,
          'inbox:101'
        )
      ).toMatchObject({
        communicationThreadId: 8,
        targetInboxId: 101,
        inbox_id: 101,
      });
    });

    it('sends through the selected child conversation and keeps thread id for optimistic UI', () => {
      const chat = {
        id: 7,
        is_communication_thread: true,
        channels: [whatsappChannel, telegramChannel],
      };

      expect(
        decoratePayloadWithCommunicationThread({ conversationId: 22 }, chat)
      ).toEqual({
        conversationId: 22,
        communicationThreadId: 7,
        channelKey: 'conversation:22',
        targetInboxId: 202,
        targetContactInboxId: 2002,
        inbox_id: 202,
        inbox_name: 'Telegram',
        contact_inbox_id: 2002,
        channel: 'Channel::Telegram',
        medium: 'telegram',
      });
    });

    it('keeps selected unlinked inbox routing out of native conversation_id', () => {
      const chat = {
        id: 7,
        is_communication_thread: true,
        channels: [whatsappChannel, emailUnlinkedChannel],
      };

      expect(
        decoratePayloadWithCommunicationThread(
          { message: 'hello' },
          chat,
          'inbox:303'
        )
      ).toEqual({
        message: 'hello',
        communicationThreadId: 7,
        channelKey: 'inbox:303',
        targetInboxId: 303,
        targetContactInboxId: 3003,
        inbox_id: 303,
        inbox_name: 'Email',
        contact_inbox_id: 3003,
        channel: 'Channel::Email',
        medium: 'email',
      });
    });

    it('keeps virtual WhatsApp call action keys out of message payloads', () => {
      const chat = {
        id: 7,
        is_communication_thread: true,
        channels: [whatsappOfficialCallChannel],
      };

      expect(
        decoratePayloadWithCommunicationThread(
          { conversationId: 33 },
          chat,
          'conversation:33:action:call'
        )
      ).toMatchObject({
        conversationId: 33,
        communicationThreadId: 7,
        channelKey: 'conversation:33',
        targetInboxId: 303,
        channel: 'Channel::Whatsapp',
      });
    });

    it('omits foreign voice conversationId when sending a WhatsApp template to an unlinked inbox', () => {
      const voiceChannel = {
        conversation_id: 29280,
        inbox_id: 194,
        inbox_name: 'Voice',
        contact_inbox_id: 901,
        channel: 'Channel::Voice',
        channel_key: 'conversation:29280',
        can_call: true,
        can_reply: false,
        can_send_text: false,
        last_activity_at: 200,
      };
      const unlinkedWhatsappChannel = {
        conversation_id: null,
        inbox_id: 199,
        inbox_name: 'WhatsApp Cloud',
        contact_inbox_id: null,
        channel: 'Channel::Whatsapp',
        channel_key: 'inbox:199',
        requires_template: true,
        can_reply: false,
        can_send_text: false,
      };
      const chat = {
        id: 14581,
        is_communication_thread: true,
        active_reply_channel_conversation_id: 29280,
        conversation_ids: [29280],
        channels: [voiceChannel, unlinkedWhatsappChannel],
      };

      const decorated = decoratePayloadWithCommunicationThread(
        {
          conversationId: 29280,
          conversation_id: 29280,
          targetContactInboxId: 901,
          contact_inbox_id: 901,
          message: 'Missed call template',
          templateParams: { name: 'missed_call', language: 'ru' },
        },
        chat,
        'inbox:199'
      );

      expect(decorated).toEqual({
        message: 'Missed call template',
        templateParams: { name: 'missed_call', language: 'ru' },
        communicationThreadId: 14581,
        channelKey: 'inbox:199',
        targetInboxId: 199,
        inbox_id: 199,
        inbox_name: 'WhatsApp Cloud',
        channel: 'Channel::Whatsapp',
      });
      expect(decorated).not.toHaveProperty('conversationId');
      expect(decorated).not.toHaveProperty('conversation_id');
      expect(decorated).not.toHaveProperty('targetContactInboxId');
      expect(decorated).not.toHaveProperty('contact_inbox_id');
    });

    it('omits foreign conversationId when switching from Instagram to an unlinked inbox', () => {
      const chat = {
        id: 8,
        is_communication_thread: true,
        conversation_ids: [77],
        channels: [instagramDialogChannel, emailUnlinkedChannel],
      };

      const decorated = decoratePayloadWithCommunicationThread(
        { conversationId: 77, message: 'Hello via email', private: false },
        chat,
        'inbox:303'
      );

      expect(decorated).toEqual({
        message: 'Hello via email',
        private: false,
        communicationThreadId: 8,
        channelKey: 'inbox:303',
        targetInboxId: 303,
        targetContactInboxId: 3003,
        inbox_id: 303,
        inbox_name: 'Email',
        contact_inbox_id: 3003,
        channel: 'Channel::Email',
        medium: 'email',
      });
      expect(decorated).not.toHaveProperty('conversationId');
    });

    it('routes private notes on a voice-only thread to the existing linked conversation even when an unlinked inbox is selected', () => {
      const voiceChannel = {
        conversation_id: 29280,
        inbox_id: 194,
        inbox_name: 'Voice',
        contact_inbox_id: 901,
        channel: 'Channel::Voice',
        channel_key: 'conversation:29280',
        can_call: true,
        can_reply: false,
        can_send_text: false,
      };
      const unlinkedWhatsappChannel = {
        conversation_id: null,
        inbox_id: 199,
        inbox_name: 'WhatsApp Cloud',
        contact_inbox_id: null,
        channel: 'Channel::Whatsapp',
        channel_key: 'inbox:199',
        requires_template: true,
        can_reply: false,
        can_send_text: false,
      };
      const chat = {
        id: 14581,
        is_communication_thread: true,
        conversation_ids: [29280],
        channels: [voiceChannel, unlinkedWhatsappChannel],
      };

      const noteWithVoiceSelected = decoratePayloadWithCommunicationThread(
        { conversationId: 29280, message: 'Internal note', private: true },
        chat,
        'conversation:29280'
      );
      expect(noteWithVoiceSelected).toMatchObject({
        conversationId: 29280,
        communicationThreadId: 14581,
        channelKey: 'conversation:29280',
        targetInboxId: 194,
        private: true,
      });

      const noteWithUnlinkedSelected = decoratePayloadWithCommunicationThread(
        { message: 'Internal note', private: true },
        chat,
        'inbox:199'
      );
      expect(noteWithUnlinkedSelected).toMatchObject({
        conversationId: 29280,
        communicationThreadId: 14581,
        channelKey: 'conversation:29280',
        targetInboxId: 194,
        private: true,
      });
    });
  });

  describe('#isMessageInCommunicationThread', () => {
    it('matches realtime messages by explicit communication_thread_id before channel cache exists', () => {
      const chat = {
        id: 7,
        is_communication_thread: true,
        conversation_ids: [],
      };
      const message = { communication_thread_id: 7, conversation_id: 99 };

      expect(isMessageInCommunicationThread(chat, message)).toBe(true);
    });

    it('falls back to linked child conversation ids for older message payloads', () => {
      const chat = {
        id: 7,
        is_communication_thread: true,
        conversation_ids: [11, 22],
      };

      expect(
        isMessageInCommunicationThread(chat, { conversation_id: 22 })
      ).toBe(true);
      expect(
        isMessageInCommunicationThread(chat, { conversation_id: 99 })
      ).toBe(false);
    });

    it('matches optimistic pending thread messages by camelCase communicationThreadId without conversation_id', () => {
      const chat = {
        id: 14581,
        is_communication_thread: true,
        conversation_ids: [29280],
      };

      expect(
        isMessageInCommunicationThread(chat, {
          communicationThreadId: 14581,
          conversation_id: undefined,
        })
      ).toBe(true);
      expect(
        isMessageInCommunicationThread(chat, {
          conversation_id: undefined,
        })
      ).toBe(false);
    });
  });

  describe('#getCommunicationThreadTypingTargetIds', () => {
    it('includes the aggregate thread id and linked child conversation ids', () => {
      expect(
        getCommunicationThreadTypingTargetIds({
          id: 7,
          is_communication_thread: true,
          conversation_ids: [11, 22, 11],
        })
      ).toEqual([7, 11, 22]);
    });

    it('keeps direct conversations scoped to their own id', () => {
      expect(getCommunicationThreadTypingTargetIds({ id: 11 })).toEqual([11]);
    });
  });

  describe('#buildCommunicationChannelFromRealtimePayload', () => {
    it('builds a channel entry from a partial thread realtime patch', () => {
      expect(
        buildCommunicationChannelFromRealtimePayload({
          conversation_id: 99,
          inbox_id: 303,
          inbox_name: 'Email',
          channel: 'Channel::Email',
          contact_inbox_id: 404,
          can_reply: true,
          can_call: true,
          media_server_enabled: true,
          timestamp: 300,
        })
      ).toMatchObject({
        conversation_id: 99,
        inbox_id: 303,
        inbox_name: 'Email',
        channel: 'Channel::Email',
        contact_inbox_id: 404,
        can_reply: true,
        can_send_text: true,
        can_call: true,
        media_server_enabled: true,
        channel_key: 'conversation:99',
        last_activity_at: 300,
      });
    });
  });

  describe('#buildCommunicationChannelFromMessage', () => {
    it('builds a fallback channel entry from realtime message metadata', () => {
      const message = {
        conversation_id: 99,
        inbox_id: 303,
        inbox_name: 'Email',
        channel: 'Channel::Email',
        contact_inbox_id: 404,
        message_type: 0,
        can_call: true,
        media_server_enabled: true,
        created_at: 300,
      };

      expect(buildCommunicationChannelFromMessage(message)).toMatchObject({
        conversation_id: 99,
        inbox_id: 303,
        inbox_name: 'Email',
        channel: 'Channel::Email',
        contact_inbox_id: 404,
        can_reply: true,
        can_call: true,
        media_server_enabled: true,
        last_activity_at: 300,
      });
    });
  });

  describe('#buildCommunicationThreadConversation', () => {
    it('normalizes thread payload to a conversation-compatible record', () => {
      const thread = {
        id: 7,
        channels: [whatsappChannel, telegramChannel],
        messages: [
          { id: 1, conversation_id: 22, message_type: 0, created_at: 20 },
        ],
        meta: { sender: { id: 5, name: 'Customer' } },
      };

      expect(buildCommunicationThreadConversation(thread)).toMatchObject({
        id: 7,
        display_id: 7,
        communication_thread_id: 7,
        is_communication_thread: true,
        inbox_id: 202,
        active_reply_channel_conversation_id: 22,
        can_reply: true,
        conversation_ids: [22, 11],
        meta: { sender: { id: 5, name: 'Customer' } },
      });
    });

    it('keeps the list inbox on the dialog channel when only another channel is replyable', () => {
      const thread = {
        id: 8,
        channels: [instagramDialogChannel, whatsappCapabilityChannel],
        messages: [
          { id: 5, conversation_id: 77, message_type: 0, created_at: 400 },
        ],
      };

      expect(buildCommunicationThreadConversation(thread)).toMatchObject({
        inbox_id: 707,
        active_reply_channel_inbox_id: 101,
        active_reply_channel_key: 'inbox:101',
      });
    });
  });

  describe('#getCommunicationThreadDisplayInboxId', () => {
    it('uses the dialog channel even when a reply capability is the default reply channel', () => {
      const thread = {
        channels: [instagramDialogChannel, whatsappCapabilityChannel],
        messages: [],
      };

      expect(getCommunicationReplyChannel(thread)).toMatchObject({
        inbox_id: 101,
      });
      expect(getCommunicationThreadDisplayInboxId(thread)).toBe(707);
    });

    it('follows the latest message of the thread', () => {
      const thread = {
        channels: [instagramDialogChannel, whatsappChannel],
        messages: [
          { id: 1, conversation_id: 77, message_type: 0, created_at: 10 },
          { id: 2, conversation_id: 11, message_type: 0, created_at: 20 },
        ],
      };

      expect(getCommunicationThreadDisplayInboxId(thread)).toBe(101);
    });

    it('uses last_non_activity_message when no messages are loaded', () => {
      const thread = {
        channels: [instagramDialogChannel, whatsappChannel],
        messages: [],
        last_non_activity_message: {
          id: 2,
          conversation_id: 11,
          inbox_id: 101,
          message_type: 1,
          created_at: 20,
        },
      };

      expect(getCommunicationThreadDisplayInboxId(thread)).toBe(101);
    });

    it('ignores activity messages and private notes', () => {
      const thread = {
        channels: [instagramDialogChannel, whatsappChannel],
        messages: [
          { id: 1, conversation_id: 77, message_type: 0, created_at: 10 },
          { id: 2, conversation_id: 11, message_type: 2, created_at: 20 },
          {
            id: 3,
            conversation_id: 11,
            message_type: 1,
            private: true,
            created_at: 30,
          },
        ],
      };

      expect(getCommunicationThreadDisplayInboxId(thread)).toBe(707);
    });

    it('skips messages of conversations that are no longer linked', () => {
      const thread = {
        channels: [instagramDialogChannel, whatsappCapabilityChannel],
        messages: [],
        last_non_activity_message: {
          id: 9,
          conversation_id: 999,
          inbox_id: 303,
          message_type: 0,
          created_at: 500,
        },
      };

      expect(getCommunicationThreadDisplayInboxId(thread)).toBe(707);
    });

    it('falls back to the most recent linked conversation, then to the primary channel', () => {
      expect(
        getCommunicationThreadDisplayInboxId({
          channels: [whatsappCapabilityChannel, instagramDialogChannel],
          messages: [],
        })
      ).toBe(707);
      expect(
        getCommunicationThreadDisplayInboxId({
          channels: [whatsappCapabilityChannel],
          messages: [],
        })
      ).toBe(101);
      expect(getCommunicationThreadDisplayInboxId({})).toBeUndefined();
    });
  });

  describe('#getCommunicationReplyInboxId', () => {
    it('prefers the reply channel inbox over the list inbox', () => {
      expect(
        getCommunicationReplyInboxId({
          inbox_id: 707,
          active_reply_channel_inbox_id: 101,
        })
      ).toBe(101);
      expect(getCommunicationReplyInboxId({ inbox_id: 707 })).toBe(707);
    });
  });

  describe('the dialog of a person who has none yet', () => {
    const whatsappCloud = {
      conversation_id: null,
      inbox_id: 12,
      inbox_name: 'WhatsApp Cloud',
      channel: 'Channel::Whatsapp',
      channel_key: 'inbox:12',
      can_reply: false,
      can_send_text: false,
      requires_template: true,
      last_activity_at: null,
    };
    const sms = {
      conversation_id: null,
      inbox_id: 13,
      inbox_name: 'SMS',
      channel: 'Channel::Sms',
      channel_key: 'inbox:13',
      can_reply: true,
      can_send_text: true,
      last_activity_at: null,
    };
    const personDialog = {
      contactId: 5,
      contact: { id: 5, name: 'Aigul', phone_number: '+77011234567' },
      channels: [whatsappCloud, sms],
      messages: [],
      sharedPhoneHolder: { id: 9, name: 'Mother' },
      blocked: false,
    };

    it('builds a chat that is a draft of the person and has no thread or conversation of its own', () => {
      const chat = buildPersonDialogChat(personDialog);

      expect(isDraftDialog(chat)).toBe(true);
      expect(chat).toMatchObject({
        id: 'draft-5',
        is_draft: true,
        is_communication_thread: true,
        person_contact_id: 5,
        communication_thread_id: null,
        display_id: null,
        status: null,
        dataFetched: true,
        shared_phone_holder: { id: 9, name: 'Mother' },
        meta: { sender: personDialog.contact },
      });
      expect(chat.conversation_ids).toEqual([]);
    });

    it('is not a draft when nothing says so', () => {
      expect(isDraftDialog({ id: 7, is_communication_thread: true })).toBe(
        false
      );
      expect(isDraftDialog(null)).toBe(false);
    });

    it('picks the first replyable channel for a person with no activity: the order of the server puts the official WhatsApp first', () => {
      const chat = buildPersonDialogChat(personDialog);

      expect(chat.active_reply_channel.channel_key).toBe('inbox:12');
      expect(getDefaultReplyChannel(chat.channels, chat.messages)).toEqual(
        whatsappCloud
      );
    });

    it('does not default to a WhatsApp that cannot reach the person (no number), as the server answers it, when another channel can', () => {
      const withoutNumber = {
        ...whatsappCloud,
        requires_template: false,
        can_send_attachments: false,
        reply_window_open: false,
        disabled: true,
        disabled_reason: 'missing_contact_phone_number',
      };
      const email = {
        ...sms,
        inbox_id: 14,
        inbox_name: 'Mail',
        channel: 'Channel::Email',
        channel_key: 'inbox:14',
      };
      const chat = buildPersonDialogChat({
        ...personDialog,
        channels: [withoutNumber, email],
      });

      expect(chat.active_reply_channel.channel_key).toBe('inbox:14');
    });

    it('sends the message to the person, with the selected channel and no thread', () => {
      const chat = buildPersonDialogChat(personDialog);

      expect(
        decoratePayloadWithCommunicationThread(
          { message: 'Hi' },
          chat,
          'inbox:13'
        )
      ).toEqual({
        message: 'Hi',
        person_contact_id: 5,
        channelKey: 'inbox:13',
        targetInboxId: 13,
        inbox_id: 13,
        inbox_name: 'SMS',
        channel: 'Channel::Sms',
      });
    });

    it('still sends to the person when no channel exists, so the server answers in plain words', () => {
      const chat = buildPersonDialogChat({ ...personDialog, channels: [] });

      expect(
        decoratePayloadWithCommunicationThread({ message: 'Hi' }, chat)
      ).toEqual({ message: 'Hi', person_contact_id: 5 });
    });
  });
});

describe('hidden voice identities', () => {
  it.each([
    'voice-anonymous:abc',
    'unknown',
    'Anonymous',
    'restricted',
    'private',
  ])('does not display %s in any identity field', value => {
    expect(
      getCommunicationContactIdentityLabel({
        source_id: value,
        contact_source_id: value,
        contact_identifier: value,
        channel_profile: {
          phone_number: value,
          identifier: value,
          display_name: value,
          name: value,
        },
      })
    ).toBe('');
  });
});

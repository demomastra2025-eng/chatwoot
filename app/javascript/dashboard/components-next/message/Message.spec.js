import { beforeEach, describe, expect, it, vi } from 'vitest';
import { shallowMount } from '@vue/test-utils';
import { ref } from 'vue';

import Message from './Message.vue';
import BaseBubble from './bubbles/Base.vue';
import Button from 'dashboard/components-next/button/Button.vue';
import { emitter } from 'shared/helpers/mitt';
import { LocalStorage } from 'shared/helpers/localStorage';
import { BUS_EVENTS } from 'shared/constants/busEvents';
import { LOCAL_STORAGE_KEYS } from 'dashboard/constants/localStorage';
import { MESSAGE_STATUS, MESSAGE_TYPES } from './constants';

vi.mock('@vueuse/core', () => ({
  useTimeoutFn: vi.fn(),
}));

vi.mock('dashboard/composables', () => ({
  useTrack: vi.fn(),
}));

const useMapGetterMock = vi.fn();
vi.mock('dashboard/composables/store', () => ({
  useMapGetter: (...args) => useMapGetterMock(...args),
}));

const useInboxMock = vi.fn();
vi.mock('dashboard/composables/useInbox', () => ({
  useInbox: (...args) => useInboxMock(...args),
}));

vi.mock('shared/helpers/mitt', () => ({
  emitter: { emit: vi.fn() },
}));

vi.mock('vue-i18n', () => ({
  useI18n: () => ({
    t: (key, params = {}) => {
      if (key === 'CONVERSATION.NATIVE_APP_ADVISORY') {
        return `This message was sent from the ${params.platform} native app.`;
      }
      if (key === 'CONVERSATION.SENT_BY') return 'Sent by:';
      if (key === 'CONVERSATION.AUTOMATION_SYSTEM') {
        return 'Automation';
      }
      if (key === 'CAPTAIN.CHAT_AVATARS.COUNCIL_CAPTION') {
        return `Ответ консилиума: ${params.names}`;
      }
      if (key === 'CAPTAIN.CHAT_AVATARS.MORE') return `+${params.count}`;
      return key;
    },
  }),
}));

vi.mock('vue-router', () => ({
  useRoute: () => ({
    query: {},
    params: { accountId: 1 },
  }),
}));

vi.mock('shared/helpers/localStorage', () => ({
  LocalStorage: { updateJsonStore: vi.fn() },
}));

vi.mock('shared/composables/useBranding', () => ({
  useBranding: () => ({
    replaceInstallationName: value => value,
  }),
}));

const contextMenuStub = {
  name: 'ContextMenu',
  props: ['enabledOptions', 'message', 'isOpen', 'contextMenuPosition'],
  template: '<div />',
};

const createWrapper = (customProps, stubOverrides = {}) =>
  shallowMount(Message, {
    props: {
      id: 10,
      messageType: MESSAGE_TYPES.OUTGOING,
      status: MESSAGE_STATUS.SENT,
      content: 'test message',
      contentAttributes: {},
      contentType: 'text',
      attachments: [],
      conversationId: 20,
      createdAt: Math.floor(Date.now() / 1000),
      currentUserId: 1,
      inboxId: 30,
      inboxSupportsReplyTo: { outgoing: true },
      additionalAttributes: {},
      sender: null,
      senderId: null,
      senderType: null,
      sourceId: '123',
      ...customProps,
    },
    global: {
      directives: {
        tooltip: (el, binding) => {
          el.setAttribute('data-tooltip', binding.value);
        },
      },
      stubs: {
        Avatar: true,
        TextBubble: { template: '<div />' },
        ActivityBubble: { template: '<div />' },
        ImageBubble: { template: '<div />' },
        FileBubble: { template: '<div />' },
        AudioBubble: { template: '<div />' },
        VideoBubble: {
          name: 'VideoBubble',
          template: '<div data-test-id="video-bubble" />',
        },
        EmbedBubble: { template: '<div />' },
        InstagramReelBubble: {
          name: 'InstagramReelBubble',
          template: '<div data-test-id="ig-reel-bubble" />',
        },
        InstagramStoryBubble: {
          name: 'InstagramStoryBubble',
          template: '<div data-test-id="ig-story-bubble" />',
        },
        EmailBubble: {
          template:
            '<div data-test-id="email-card"><slot name="actions" /></div>',
        },
        UnsupportedBubble: {
          name: 'UnsupportedBubble',
          template: '<div data-test-id="unsupported-bubble" />',
        },
        ContactBubble: { template: '<div />' },
        DyteBubble: { template: '<div />' },
        LocationBubble: { template: '<div />' },
        CSATBubble: { template: '<div />' },
        FormBubble: { template: '<div />' },
        VoiceCallBubble: { template: '<div />' },
        MessageError: true,
        ContextMenu: contextMenuStub,
        ...stubOverrides,
      },
    },
  });

const captainSender = (overrides = {}) => ({
  id: 18,
  type: 'captain_assistant',
  name: 'Айгерим Ассистент',
  avatarUrl: 'https://cdn.test/agent.png',
  ...overrides,
});

const captainProps = (senderOverrides = {}, customProps = {}) => ({
  sender: captainSender(senderOverrides),
  senderId: 18,
  senderType: 'captain_assistant',
  ...customProps,
});

const councilList = [
  { id: 1, name: 'A', avatarUrl: 'https://cdn.test/a.png' },
  { id: 2, name: 'B' },
  { id: 3, name: 'C' },
  { id: 4, name: 'D' },
];

const gridClasses = wrapper => wrapper.find('.gap-x-2').classes();

describe('Message', () => {
  beforeEach(() => {
    useMapGetterMock.mockReturnValue(
      ref(() => ({ channel_type: 'Channel::Api' }))
    );
    useInboxMock.mockReturnValue({
      isAWebWidgetInbox: ref(false),
      isAWhatsAppWebChannel: ref(false),
      isATelegramChannel: ref(false),
      isATelegramPersonalChannel: ref(false),
    });
  });

  it.each([true, false])(
    'offers Reply on email with cached channel flag %s',
    isEmailInbox => {
      const wrapper = createWrapper(
        {
          isEmailInbox,
          contentAttributes: { email: { subject: 'Historical email' } },
          inboxSupportsReplyTo: { outgoing: false },
        },
        { EmailBubble: { template: '<div data-test-id="email-bubble" />' } }
      );
      expect(wrapper.find('[data-test-id="email-bubble"]').exists()).toBe(true);
      expect(
        wrapper.findComponent({ name: 'ContextMenu' }).props('enabledOptions')
          .replyTo
      ).toBe(true);
    }
  );

  it('renders a visible keyboard-accessible email Reply button that selects the message', async () => {
    const wrapper = createWrapper(
      { contentAttributes: { email: { subject: 'Older email' } } },
      { Button: false }
    );
    const button = wrapper.find('[data-testid="email-reply-trigger"]');
    expect(
      wrapper
        .find('[data-test-id="email-card"] [data-testid="email-reply-trigger"]')
        .exists()
    ).toBe(true);
    expect(button.element.tagName).toBe('BUTTON');
    expect(button.attributes('type')).toBe('button');
    expect(button.attributes('aria-label')).toBe('Reply');
    expect(button.isVisible()).toBe(true);
    expect(button.element.disabled).toBe(false);
    expect(button.element.tabIndex).toBe(0);
    expect(wrapper.findComponent(Button).props('variant')).toBe('ghost');
    await button.trigger('click');
    expect(LocalStorage.updateJsonStore).toHaveBeenCalledWith(
      LOCAL_STORAGE_KEYS.MESSAGE_REPLY_TO,
      20,
      10
    );
    expect(emitter.emit).toHaveBeenCalledWith(
      BUS_EVENTS.TOGGLE_REPLY_TO_MESSAGE,
      expect.objectContaining({ id: 10, conversationId: 20 })
    );
  });

  it.each(['', 'Original album caption'])(
    'keeps an incomplete single-photo album in the text bubble for loading more media: %s',
    content => {
      const wrapper = createWrapper(
        {
          content,
          attachments: [
            {
              id: 1,
              fileType: 'image',
              dataUrl: 'https://assets.test/one.png',
            },
          ],
          contentAttributes: { telegramHistoryMediaIncomplete: true },
        },
        {
          TextBubble: { template: '<div data-testid="history-text-bubble" />' },
          ImageBubble: {
            template: '<div data-testid="ordinary-image-preview" />',
          },
        }
      );
      expect(wrapper.find('[data-testid="history-text-bubble"]').exists()).toBe(
        true
      );
      expect(
        wrapper.find('[data-testid="ordinary-image-preview"]').exists()
      ).toBe(false);
    }
  );

  it('preserves the ordinary single-image preview when history media is complete', () => {
    const wrapper = createWrapper(
      {
        content: '',
        attachments: [
          { id: 1, fileType: 'image', dataUrl: 'https://assets.test/one.png' },
        ],
      },
      {
        ImageBubble: {
          template: '<div data-testid="ordinary-image-preview" />',
        },
      }
    );
    expect(
      wrapper.find('[data-testid="ordinary-image-preview"]').exists()
    ).toBe(true);
  });

  it('hides edit and delete for non-private messages on channels that do not support provider deletion (e.g. Official WhatsApp)', () => {
    const wrapper = createWrapper();
    const contextMenu = wrapper.findComponent({ name: 'ContextMenu' });

    expect(contextMenu.props('enabledOptions').edit).toBe(false);
    expect(contextMenu.props('enabledOptions').delete).toBe(false);
  });

  it('enables delete (but not edit) for private notes on any channel', () => {
    const wrapper = createWrapper({
      private: true,
    });
    const contextMenu = wrapper.findComponent({ name: 'ContextMenu' });

    expect(contextMenu.props('enabledOptions').edit).toBe(false);
    expect(contextMenu.props('enabledOptions').delete).toBe(true);
  });

  it('enables delete (but not edit) for WebWidget messages', () => {
    useInboxMock.mockReturnValue({
      isAWebWidgetInbox: ref(true),
      isAWhatsAppWebChannel: ref(false),
      isATelegramChannel: ref(false),
      isATelegramPersonalChannel: ref(false),
    });

    const wrapper = createWrapper();
    const contextMenu = wrapper.findComponent({ name: 'ContextMenu' });

    expect(contextMenu.props('enabledOptions').edit).toBe(false);
    expect(contextMenu.props('enabledOptions').delete).toBe(true);
  });

  it('enables delete for WhatsApp Web outgoing messages within 48h and disables for incoming or expired messages', () => {
    useInboxMock.mockReturnValue({
      isAWebWidgetInbox: ref(false),
      isAWhatsAppWebChannel: ref(true),
      isATelegramChannel: ref(false),
      isATelegramPersonalChannel: ref(false),
    });

    const recentOutgoing = createWrapper({
      createdAt: Math.floor(Date.now() / 1000) - 20 * 60,
    });
    const expiredOutgoing = createWrapper({
      createdAt: Math.floor(Date.now() / 1000) - 49 * 60 * 60,
    });
    const incoming = createWrapper({
      messageType: MESSAGE_TYPES.INCOMING,
    });

    expect(
      recentOutgoing
        .findComponent({ name: 'ContextMenu' })
        .props('enabledOptions').delete
    ).toBe(true);
    expect(
      expiredOutgoing
        .findComponent({ name: 'ContextMenu' })
        .props('enabledOptions').delete
    ).toBe(false);
    expect(
      incoming.findComponent({ name: 'ContextMenu' }).props('enabledOptions')
        .delete
    ).toBe(false);
  });

  it('enables edit and delete for Telegram Personal outgoing provider messages', () => {
    useInboxMock.mockReturnValue({
      isAWhatsAppWebChannel: ref(false),
      isATelegramChannel: ref(false),
      isATelegramPersonalChannel: ref(true),
    });

    const wrapper = createWrapper();
    const contextMenu = wrapper.findComponent({ name: 'ContextMenu' });

    expect(contextMenu.props('enabledOptions').edit).toBe(true);
    expect(contextMenu.props('enabledOptions').delete).toBe(true);
  });

  it('disables edit and delete for Telegram Personal incoming messages', () => {
    useInboxMock.mockReturnValue({
      isAWhatsAppWebChannel: ref(false),
      isATelegramChannel: ref(false),
      isATelegramPersonalChannel: ref(true),
    });

    const wrapper = createWrapper({
      messageType: MESSAGE_TYPES.INCOMING,
    });
    const contextMenu = wrapper.findComponent({ name: 'ContextMenu' });

    expect(contextMenu.props('enabledOptions').edit).toBe(false);
    expect(contextMenu.props('enabledOptions').delete).toBe(false);
  });

  it('keeps WhatsApp Web edit window restriction intact', () => {
    useInboxMock.mockReturnValue({
      isAWhatsAppWebChannel: ref(true),
      isATelegramChannel: ref(false),
      isATelegramPersonalChannel: ref(false),
    });

    const wrapper = createWrapper({
      createdAt: Math.floor(Date.now() / 1000) - 16 * 60,
    });
    const contextMenu = wrapper.findComponent({ name: 'ContextMenu' });

    expect(contextMenu.props('enabledOptions').edit).toBe(false);
  });

  it('renders unsupported messages even when message content is blank', () => {
    const wrapper = createWrapper({
      content: '',
      contentAttributes: { isUnsupported: true },
    });

    expect(wrapper.find('[data-test-id="unsupported-bubble"]').exists()).toBe(
      true
    );
  });

  it('adds the platform name to external echo native app advisory', () => {
    useMapGetterMock.mockReturnValue(
      ref(() => ({
        channel_type: 'Channel::WhatsappWeb',
        medium: null,
      }))
    );

    const wrapper = createWrapper({
      contentAttributes: { externalEcho: true },
    });

    expect(wrapper.find('[data-tooltip]').attributes('data-tooltip')).toBe(
      'This message was sent from the INBOX_MGMT.CHANNELS.WHATSAPP_WEB native app.'
    );
  });

  it('shows a colored channel icon avatar for incoming messages', () => {
    useMapGetterMock.mockReturnValue(
      ref(() => ({
        channel_type: 'Channel::Voice',
        medium: null,
      }))
    );

    const wrapper = createWrapper({
      messageType: MESSAGE_TYPES.INCOMING,
      sender: { id: 2, type: 'Contact', name: 'Client', thumbnail: '' },
      senderId: 2,
      senderType: 'Contact',
    });

    expect(wrapper.findComponent({ name: 'Avatar' }).props()).toMatchObject({
      name: '',
      src: '',
      iconName: 'i-woot-voice',
    });
  });

  it('shows the automation sender and bot background for touch messages', () => {
    const wrapper = createWrapper({
      additionalAttributes: {
        automationRuleId: 24,
        touchId: 143,
        touchOrigin: 'automation',
        touchSource: 'touch',
      },
      sender: {
        id: 1851,
        type: 'User',
        name: 'Akhan Bakhitov',
        thumbnail: '',
      },
      senderId: 1851,
      senderType: 'User',
    });

    expect(wrapper.findComponent({ name: 'Avatar' }).props()).toMatchObject({
      name: 'Automation',
      src: '',
      iconName: 'i-lucide-workflow',
    });
    expect(wrapper.find('[data-tooltip]').attributes('data-tooltip')).toBe(
      'Sent by: Automation'
    );
    expect(wrapper.vm.variant).toBe('bot');
  });

  it('keeps the AI sender identity for AI-generated automation touches', () => {
    const wrapper = createWrapper({
      additionalAttributes: {
        automationRuleId: 24,
        touchId: 143,
        touchOrigin: 'automation',
        touchSource: 'touch',
      },
      sender: {
        id: 18,
        type: 'captain_assistant',
        name: 'AI Sales Manager',
        avatarUrl: 'https://example.com/ai-avatar.png',
      },
      senderId: 18,
      senderType: 'captain_assistant',
    });

    expect(wrapper.findComponent({ name: 'Avatar' }).props()).toMatchObject({
      name: 'AI Sales Manager',
      src: 'https://example.com/ai-avatar.png',
      iconName: null,
    });
    expect(wrapper.vm.variant).toBe('bot');
  });

  it('keeps the employee sender for a manual scheduled touch', () => {
    const wrapper = createWrapper({
      additionalAttributes: { touchId: 143, touchSource: 'touch' },
      sender: {
        id: 1851,
        type: 'User',
        name: 'Akhan Bakhitov',
        thumbnail: '',
      },
      senderId: 1851,
      senderType: 'User',
    });

    expect(wrapper.findComponent({ name: 'Avatar' }).props()).toMatchObject({
      name: 'Akhan Bakhitov',
      src: '',
      iconName: null,
    });
  });

  it('shows the AI agent photo and name for a Captain reply', () => {
    const wrapper = createWrapper(captainProps());

    expect(wrapper.findComponent({ name: 'Avatar' }).props()).toMatchObject({
      name: 'Айгерим Ассистент',
      src: 'https://cdn.test/agent.png',
      iconName: null,
    });
    expect(wrapper.find('[data-tooltip]').attributes('data-tooltip')).toBe(
      'Sent by: Айгерим Ассистент'
    );
    expect(
      wrapper.findComponent({ name: 'CaptainSenderAvatars' }).exists()
    ).toBe(false);
    expect(gridClasses(wrapper)).toContain('grid-cols-[minmax(0,1fr)_24px]');
  });

  it('shows the Captain icon colored by name for an AI agent without a photo', () => {
    const wrapper = createWrapper(captainProps({ avatarUrl: '' }));

    expect(wrapper.findComponent({ name: 'Avatar' }).props()).toMatchObject({
      name: 'Айгерим Ассистент',
      src: '',
      iconName: 'i-woot-captain',
    });
  });

  it('recognises the AI agent by the message sender type', () => {
    const wrapper = createWrapper({
      sender: { id: 18, name: 'Sales AI' },
      senderId: 18,
      senderType: 'Captain::Assistant',
    });

    expect(wrapper.findComponent({ name: 'Avatar' }).props()).toMatchObject({
      name: 'Sales AI',
      src: '',
      iconName: 'i-woot-captain',
    });
  });

  it('keeps the Captain icon only for an AI agent without a name', () => {
    const wrapper = createWrapper(captainProps({ name: '', avatarUrl: '' }));

    expect(wrapper.findComponent({ name: 'Avatar' }).props()).toMatchObject({
      name: '',
      src: '',
      iconName: 'i-woot-captain',
    });
  });

  it('shows three stacked avatars, +1 and the council caption for a council reply', () => {
    const wrapper = createWrapper(
      captainProps(
        {},
        { contentAttributes: { councilContributors: councilList } }
      ),
      { CaptainSenderAvatars: false }
    );
    const council = wrapper.findComponent({ name: 'CaptainSenderAvatars' });
    const avatars = council.findAllComponents({ name: 'Avatar' });

    expect(council.exists()).toBe(true);
    expect(council.props('contributors').map(member => member.name)).toEqual([
      'A',
      'B',
      'C',
      'D',
    ]);
    expect(avatars).toHaveLength(3);
    expect(avatars[0].props()).toMatchObject({
      name: 'A',
      src: 'https://cdn.test/a.png',
    });
    expect(avatars[1].props()).toMatchObject({ name: 'B', src: '' });
    expect(
      council.find('[data-testid="captain-sender-avatars-more"]').text()
    ).toBe('+1');
    expect(wrapper.find('[data-tooltip]').attributes('data-tooltip')).toBe(
      'Ответ консилиума: A, B, C, D'
    );
    expect(gridClasses(wrapper)).toContain('grid-cols-[minmax(0,1fr)_auto]');
  });

  it('reads snake_case council contributors from additional attributes', () => {
    const wrapper = createWrapper(
      captainProps(
        {},
        {
          additionalAttributes: {
            council_contributors: [
              { id: 1, name: 'Терапевт', avatar_url: 'https://cdn.test/t.png' },
              { id: 2, name: 'Хирург' },
            ],
          },
        }
      )
    );

    expect(
      wrapper.findComponent({ name: 'CaptainSenderAvatars' }).props()
    ).toMatchObject({
      contributors: [
        { id: 1, name: 'Терапевт', avatarUrl: 'https://cdn.test/t.png' },
        { id: 2, name: 'Хирург', avatarUrl: '' },
      ],
      size: 24,
    });
    expect(wrapper.findComponent({ name: 'Avatar' }).exists()).toBe(false);
    expect(wrapper.find('[data-tooltip]').attributes('data-tooltip')).toBe(
      'Ответ консилиума: Терапевт, Хирург'
    );
  });

  it('keeps the regular avatar column when a council reply is grouped with the next message', () => {
    const wrapper = createWrapper(
      captainProps(
        {},
        {
          groupWithNext: true,
          contentAttributes: { councilContributors: councilList },
        }
      )
    );

    expect(
      wrapper.findComponent({ name: 'CaptainSenderAvatars' }).exists()
    ).toBe(false);
    expect(gridClasses(wrapper)).toContain('grid-cols-[minmax(0,1fr)_24px]');
  });

  it('leaves employee and customer messages unchanged', () => {
    const employee = createWrapper({
      sender: { id: 5, type: 'user', name: 'Akhan Bakhitov', thumbnail: '' },
      senderId: 5,
      senderType: 'User',
    });
    const customer = createWrapper({
      messageType: MESSAGE_TYPES.INCOMING,
      sender: { id: 2, type: 'contact', name: 'Client', thumbnail: '' },
      senderId: 2,
      senderType: 'Contact',
      contentAttributes: { councilContributors: councilList },
    });

    expect(
      employee.findComponent({ name: 'CaptainSenderAvatars' }).exists()
    ).toBe(false);
    expect(employee.findComponent({ name: 'Avatar' }).props()).toMatchObject({
      name: 'Akhan Bakhitov',
      src: '',
    });
    expect(gridClasses(employee)).toContain('grid-cols-[minmax(0,1fr)_24px]');
    expect(
      customer.findComponent({ name: 'CaptainSenderAvatars' }).exists()
    ).toBe(false);
    expect(gridClasses(customer)).toContain('grid-cols-[24px_minmax(0,1fr)]');
  });

  it('renders the group participant header and avatar for incoming group messages', () => {
    const wrapper = createWrapper(
      {
        messageType: MESSAGE_TYPES.INCOMING,
        sender: {
          id: 9,
          type: 'contact',
          name: 'Рабочая группа',
          thumbnail: '',
        },
        senderId: 9,
        senderType: 'Contact',
        contentAttributes: {
          groupSender: {
            id: '777',
            name: 'Айгуль Смагулова',
            username: 'aigul_s',
            avatarUrl: 'https://cdn.test/aigul.png',
          },
        },
      },
      { TextBubble: BaseBubble }
    );

    const header = wrapper.find('[data-testid="group-sender-header"]');
    expect(header.exists()).toBe(true);
    expect(header.text()).toContain('Айгуль Смагулова');
    expect(header.text()).toContain('@aigul_s');
    expect(wrapper.findComponent({ name: 'Avatar' }).props()).toMatchObject({
      name: 'Айгуль Смагулова',
      src: 'https://cdn.test/aigul.png',
    });
  });
  it('routes real video/mp4 ig_reel attachment to VideoBubble', () => {
    const wrapper = createWrapper({
      messageType: MESSAGE_TYPES.INCOMING,
      content: '',
      attachments: [
        {
          id: 101,
          fileType: 'ig_reel',
          contentType: 'video/mp4',
          dataUrl: '/rails/active_storage/blobs/redirect/signed/reel.mp4',
          externalUrl:
            'https://lookaside.fbsbx.com/ig_messaging_cdn/?asset_id=123',
        },
      ],
    });

    expect(wrapper.find('[data-test-id="video-bubble"]').exists()).toBe(true);
    expect(wrapper.find('[data-test-id="ig-reel-bubble"]').exists()).toBe(
      false
    );
  });

  it('routes web-URL ig_reel and legacy text/html ig_reel attachments to InstagramReelBubble', () => {
    const webReel = createWrapper({
      messageType: MESSAGE_TYPES.INCOMING,
      content: '',
      attachments: [
        {
          id: 102,
          fileType: 'ig_reel',
          dataUrl: 'https://www.instagram.com/reel/WEB_REEL_1/',
          externalUrl: 'https://www.instagram.com/reel/WEB_REEL_1/',
        },
      ],
    });
    expect(webReel.find('[data-test-id="ig-reel-bubble"]').exists()).toBe(true);

    const legacyHtmlReel = createWrapper({
      messageType: MESSAGE_TYPES.INCOMING,
      content: '',
      attachments: [
        {
          id: 103,
          fileType: 'ig_reel',
          contentType: 'text/html',
          dataUrl: 'https://www.instagram.com/reel/LEGACY_REEL_2/',
          externalUrl: 'https://www.instagram.com/reel/LEGACY_REEL_2/',
        },
      ],
    });
    expect(
      legacyHtmlReel.find('[data-test-id="ig-reel-bubble"]').exists()
    ).toBe(true);
  });

  it('routes web-URL ig_post to InstagramReelBubble while keeping CDN ig_post in InstagramStoryBubble', () => {
    const webPost = createWrapper({
      messageType: MESSAGE_TYPES.INCOMING,
      content: 'Shared a post',
      contentAttributes: { imageType: 'ig_post' },
      attachments: [
        {
          id: 104,
          fileType: 'ig_post',
          dataUrl: 'https://www.instagram.com/p/POST_WEB_1/',
          externalUrl: 'https://www.instagram.com/p/POST_WEB_1/',
        },
      ],
    });
    expect(webPost.find('[data-test-id="ig-reel-bubble"]').exists()).toBe(true);

    const cdnPost = createWrapper({
      messageType: MESSAGE_TYPES.INCOMING,
      content: 'Shared a post',
      contentAttributes: { imageType: 'ig_post' },
      attachments: [
        {
          id: 105,
          fileType: 'ig_post',
          contentType: 'image/jpeg',
          dataUrl: 'https://scontent.cdninstagram.com/v/t51/photo.jpg',
        },
      ],
    });
    expect(cdnPost.find('[data-test-id="ig-story-bubble"]').exists()).toBe(
      true
    );
  });

  it('routes captioned video/mp4 ig_reel and multi-attachment ig_reel/share messages to TextBubble', () => {
    const textBubbleStub = {
      TextBubble: {
        name: 'TextBubble',
        template: '<div data-test-id="text-bubble" />',
      },
    };
    const captionedReel = createWrapper(
      {
        messageType: MESSAGE_TYPES.INCOMING,
        content: 'Check out this reel!',
        attachments: [
          {
            id: 106,
            fileType: 'ig_reel',
            contentType: 'video/mp4',
            dataUrl: '/rails/active_storage/blobs/redirect/signed/reel.mp4',
            externalUrl:
              'https://lookaside.fbsbx.com/ig_messaging_cdn/?asset_id=106',
          },
        ],
      },
      textBubbleStub
    );
    expect(captionedReel.find('[data-test-id="text-bubble"]').exists()).toBe(
      true
    );

    const multiAttachment = createWrapper(
      {
        messageType: MESSAGE_TYPES.INCOMING,
        content: '',
        attachments: [
          {
            id: 107,
            fileType: 'ig_reel',
            dataUrl: 'https://www.instagram.com/reel/MULTI_1/',
          },
          {
            id: 108,
            fileType: 'share',
            dataUrl: 'https://www.instagram.com/p/MULTI_2/',
          },
        ],
      },
      textBubbleStub
    );
    expect(multiAttachment.find('[data-test-id="text-bubble"]').exists()).toBe(
      true
    );
  });
});

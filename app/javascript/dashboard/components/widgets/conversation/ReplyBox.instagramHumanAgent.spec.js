import { beforeEach, describe, expect, it, vi } from 'vitest';
import { shallowMount } from '@vue/test-utils';
import { createStore } from 'vuex';
import { computed, nextTick, ref } from 'vue';

import inboxes from 'dashboard/store/modules/inboxes';
import { REPLY_EDITOR_MODES } from 'dashboard/components/widgets/WootWriter/constants';
import ru from 'dashboard/i18n/locale/ru/conversation.json';
import en from 'dashboard/i18n/locale/en/conversation.json';
import ReplyBox from './ReplyBox.vue';

const mockChat = ref(null);
const mockAccount = ref(97);
const draftMode = ref(REPLY_EDITOR_MODES.REPLY);

vi.mock('@rails/actioncable', () => ({
  createConsumer: () => ({
    disconnect: vi.fn(),
    subscriptions: { create: vi.fn() },
  }),
}));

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

const INSTAGRAM_INBOX_ID = 300;
const INSTAGRAM_INBOX = {
  id: INSTAGRAM_INBOX_ID,
  channel_type: 'Channel::Instagram',
};

const BannerStub = {
  name: 'Banner',
  props: ['bannerMessage', 'colorScheme'],
  template:
    '<div v-bind="$attrs" :data-color-scheme="colorScheme">{{ bannerMessage }}</div>',
};

const PassThroughStub = { inheritAttrs: false, template: '<slot />' };

const buildStore = (inbox = INSTAGRAM_INBOX) =>
  createStore({
    state: { route: { name: 'conversation_through_id' } },
    getters: {
      getSelectedChat: () => mockChat.value,
      getConversationById: () => () => null,
      getAllConversations: () => [],
      getLastEmailInSelectedChat: () => null,
      getMessageSignature: () => '',
      getCurrentUser: () => ({ id: 7, name: 'Agent' }),
      getCurrentRole: () => 'administrator',
      'globalConfig/get': () => ({}),
      getCurrentAccountId: () => mockAccount.value,
      getCurrentUserID: () => 7,
      'accounts/isFeatureEnabledonAccount': () => () => true,
      'integrations/getUIFlags': () => ({}),
      'contacts/getContact': () => () => ({ id: 5 }),
      'draftMessages/get': () => () => '',
      'draftMessages/getReplyEditorMode': () => draftMode.value,
      'attributes/getAttributesByModel': () => () => [],
    },
    actions: {
      'draftMessages/setReplyEditorMode': (_context, { mode }) => {
        draftMode.value = mode;
      },
      'draftMessages/set': vi.fn(),
      'draftMessages/delete': vi.fn(),
      'draftMessages/get': vi.fn(),
    },
    modules: {
      inboxes: {
        ...inboxes,
        state: () => ({
          ...(typeof inboxes.state === 'function'
            ? inboxes.state()
            : inboxes.state),
          records: [inbox],
        }),
      },
    },
  });

const translate = (key, params = {}) => {
  const path = key.split('.');
  const source = { CONVERSATION: en.CONVERSATION };
  let value = source;
  path.forEach(part => {
    value = value?.[part];
  });
  if (typeof value !== 'string') return key;
  return Object.entries(params).reduce(
    (acc, [paramKey, paramValue]) =>
      acc.replace(`{${paramKey}}`, String(paramValue)),
    value
  );
};

const renderReplyBox = (chat, { locale = 'en' } = {}) => {
  mockChat.value = chat;
  return shallowMount(ReplyBox, {
    global: {
      plugins: [buildStore()],
      directives: { 'on-clickaway': {} },
      mocks: {
        $route: { name: 'conversation_through_id', query: {} },
        $t: translate,
        $i18n: { locale },
      },
      stubs: {
        Banner: BannerStub,
        ReplyBoxBanner: true,
        ReplyTopPanel: true,
        ReplyBottomPanel: true,
        WootMessageEditor: true,
        Icon: true,
        transition: PassThroughStub,
        Transition: PassThroughStub,
      },
    },
  });
};

describe('ReplyBox Instagram Human Agent banner', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mockChat.value = {};
  });

  it('does not render Human Agent informational banner during human_agent_7d window and lets manager reply normally', () => {
    const wrapper = renderReplyBox({
      id: 42,
      inbox_id: INSTAGRAM_INBOX_ID,
      can_reply: true,
      instagram_reply_window_state: 'human_agent_7d',
      instagram_reply_window_closes_at: '2026-12-03T12:00:00Z',
      instagram_human_agent_enabled: true,
      meta: { sender: { id: 5 } },
      additional_attributes: {},
    });

    expect(
      wrapper.find('[data-testid="instagram-human-agent-banner"]').exists()
    ).toBe(false);
    expect(wrapper.vm.isEditorDisabled).toBe(false);
    expect(
      wrapper.find('[data-testid="composer-unavailable-state"]').exists()
    ).toBe(false);
  });

  it('does not render Human Agent informational banner when active communication-thread channel is Instagram human_agent_7d', () => {
    const channel = {
      conversation_id: 42,
      inbox_id: INSTAGRAM_INBOX_ID,
      channel: 'Channel::Instagram',
      can_reply: true,
      can_send_text: true,
      primary: true,
      instagram_reply_window_state: 'human_agent_7d',
      instagram_reply_window_closes_at: '2026-12-03T12:00:00Z',
      instagram_human_agent_enabled: true,
    };
    const wrapper = renderReplyBox({
      id: 10,
      is_communication_thread: true,
      inbox_id: INSTAGRAM_INBOX_ID,
      can_reply: true,
      channels: [channel],
      active_reply_channel: channel,
      active_reply_channel_conversation_id: 42,
      active_reply_channel_inbox_id: INSTAGRAM_INBOX_ID,
      meta: { sender: { id: 5 } },
      additional_attributes: {},
    });

    expect(
      wrapper.find('[data-testid="instagram-human-agent-banner"]').exists()
    ).toBe(false);
    expect(wrapper.vm.isEditorDisabled).toBe(false);
    expect(
      wrapper.find('[data-testid="composer-unavailable-state"]').exists()
    ).toBe(false);
  });

  it('renders expired 7-day Human Agent state inside Layer 1 on Reply tab without forcing Private Note, and keeps Private Note unlocked', async () => {
    const wrapper = renderReplyBox({
      id: 44,
      inbox_id: INSTAGRAM_INBOX_ID,
      can_reply: false,
      instagram_reply_window_state: 'expired',
      instagram_human_agent_enabled: true,
      meta: { sender: { id: 5 } },
      additional_attributes: {},
    });

    expect(wrapper.vm.replyType).toBe(REPLY_EDITOR_MODES.REPLY);
    expect(wrapper.vm.isPrivate).toBe(false);
    expect(wrapper.vm.isEditorDisabled).toBe(true);
    expect(
      wrapper.find('[data-testid="instagram-human-agent-banner"]').exists()
    ).toBe(false);
    expect(
      wrapper
        .find('[data-testid="selected-channel-restricted-banner"]')
        .exists()
    ).toBe(false);

    const state = wrapper.find('[data-testid="composer-unavailable-state"]');
    expect(state.exists()).toBe(true);
    expect(state.attributes('data-state-type')).toBe(
      'instagram_human_agent_expired'
    );
    expect(state.text()).toContain('7-day Human Agent messaging window');

    wrapper.vm.setReplyMode(REPLY_EDITOR_MODES.NOTE);
    await nextTick();

    expect(wrapper.vm.replyType).toBe(REPLY_EDITOR_MODES.NOTE);
    expect(wrapper.vm.isPrivate).toBe(true);
    expect(wrapper.vm.isEditorDisabled).toBe(false);
    expect(
      wrapper.find('[data-testid="composer-unavailable-state"]').exists()
    ).toBe(false);
  });

  it('hides banner when Instagram window is open_24h', () => {
    const wrapper = renderReplyBox({
      id: 42,
      inbox_id: INSTAGRAM_INBOX_ID,
      can_reply: true,
      instagram_reply_window_state: 'open_24h',
      instagram_reply_window_closes_at: '2026-11-28T12:00:00Z',
      instagram_human_agent_enabled: true,
      meta: { sender: { id: 5 } },
      additional_attributes: {},
    });

    expect(
      wrapper.find('[data-testid="instagram-human-agent-banner"]').exists()
    ).toBe(false);
  });

  it('keeps localized Russian copy for expired Human Agent state', () => {
    expect(ru.CONVERSATION.INSTAGRAM_HUMAN_AGENT_EXPIRED_BANNER).toContain(
      '7-дневное окно Human Agent завершено'
    );
  });
});

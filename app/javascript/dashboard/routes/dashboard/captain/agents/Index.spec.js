/* eslint vue/no-unused-properties: off -- Component stubs expose props for assertions. */
/* eslint-disable vue/one-component-per-file */
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { computed, defineComponent, h, nextTick, ref } from 'vue';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';

import assistantStore from 'dashboard/store/captain/assistant';

const mocks = vi.hoisted(() => ({
  leaveGuard: null,
  updateGuard: null,
  records: [],
  inboxes: [],
  isAdmin: true,
  currentUser: { type: 'User', captain_platform_access: false },
  paywall: false,
  captainV2: true,
  routeQuery: {},
  push: vi.fn(),
  dispatch: vi.fn(),
  setActive: vi.fn(),
  dialogOpen: vi.fn(),
  dialogClose: vi.fn(),
  dialogReset: vi.fn(),
  switchOffOpen: vi.fn(),
  switchOffClose: vi.fn(),
  alert: vi.fn(),
  api: {
    summary: vi.fn(),
    setActive: vi.fn(),
    updateProfile: vi.fn(),
    updateAvatar: vi.fn(),
    deleteAvatar: vi.fn(),
  },
}));

const i18nState = vi.hoisted(() => ({ locale: 'en' }));
vi.mock('vue-i18n', () => ({
  useI18n: () => ({
    t: (key, params) => (params ? `${key} ${JSON.stringify(params)}` : key),
    te: () => true,
    locale: i18nState.locale,
  }),
}));

const routeAccountIdRef = ref('1');

vi.mock('vue-router', () => ({
  onBeforeRouteLeave: guard => {
    mocks.leaveGuard = guard;
  },
  onBeforeRouteUpdate: guard => {
    mocks.updateGuard = guard;
  },
  useRouter: () => ({ push: mocks.push }),
  useRoute: () => ({
    get params() {
      return { accountId: routeAccountIdRef.value };
    },
    get query() {
      return mocks.routeQuery;
    },
  }),
}));

vi.mock('dashboard/composables', () => ({
  useAlert: (...args) => mocks.alert(...args),
}));

vi.mock('dashboard/composables/store', () => ({
  useStore: () => ({ dispatch: mocks.dispatch }),
  useMapGetter: key => {
    if (key === 'getCurrentUser') return computed(() => mocks.currentUser);
    if (key === 'captainAssistants/getRecords') {
      // The real getter of the assistant store decides who is listed.
      return computed(() =>
        assistantStore.getters.getRecords({ records: mocks.records })
      );
    }
    if (key === 'inboxes/getInboxes') return computed(() => mocks.inboxes);
    return computed(() => ({ fetchingList: false }));
  },
}));

vi.mock('dashboard/composables/usePolicy', () => ({
  usePolicy: () => ({
    checkPermissions: () => mocks.isAdmin,
    shouldShowPaywall: () => mocks.paywall,
  }),
}));

vi.mock('dashboard/composables/useAccount', () => ({
  useAccount: () => ({ isCloudFeatureEnabled: () => mocks.captainV2 }),
}));

vi.mock('dashboard/api/captain/workspace', () => ({
  default: {
    summary: (...args) => mocks.api.summary(...args),
    setActive: (...args) => mocks.api.setActive(...args),
    updateProfile: (...args) => mocks.api.updateProfile(...args),
    updateAvatar: (...args) => mocks.api.updateAvatar(...args),
    deleteAvatar: (...args) => mocks.api.deleteAvatar(...args),
  },
}));

vi.mock('dashboard/components-next/captain/agent/useAgentActiveToggle', () => ({
  useAgentActiveToggle: () => ({
    setActive: (...args) => mocks.setActive(...args),
    isToggling: () => false,
  }),
}));

// Mirrors PageLayout: the paywall replaces the body, the search slot (the
// engineer switch) and the default slot stay.
vi.mock('dashboard/components-next/captain/PageLayout.vue', () => ({
  default: defineComponent({
    name: 'PageLayout',
    props: { isFetching: { type: Boolean, default: false } },
    setup(props, { slots }) {
      return () =>
        h('div', [
          h('div', { 'data-testid': 'page-header' }, slots.search?.()),
          mocks.paywall || props.isFetching ? null : slots.body?.(),
          mocks.paywall ? slots.paywall?.() : null,
          slots.default?.(),
        ]);
    },
  }),
}));

vi.mock('dashboard/components-next/captain/pageComponents/Paywall.vue', () => ({
  default: defineComponent({
    name: 'CaptainPaywall',
    setup: () => () => h('div', { 'data-testid': 'paywall' }),
  }),
}));

vi.mock('dashboard/components-next/switch/Switch.vue', () => ({
  default: defineComponent({
    name: 'SwitchStub',
    props: { modelValue: Boolean, disabled: Boolean },
    emits: ['update:modelValue'],
    setup(props, { emit }) {
      return () =>
        h('button', {
          type: 'button',
          role: 'switch',
          'aria-checked': String(props.modelValue),
          disabled: props.disabled,
          onClick: () => emit('update:modelValue', !props.modelValue),
        });
    },
  }),
}));

vi.mock('dashboard/components-next/banner/Banner.vue', () => ({
  default: defineComponent({
    name: 'Banner',
    setup(_props, { slots }) {
      return () => h('div', { 'data-testid': 'banner' }, slots.default?.());
    },
  }),
}));

vi.mock(
  'dashboard/components-next/captain/workspace/WorkspaceProfileHeader.vue',
  () => ({
    default: defineComponent({
      name: 'WorkspaceProfileHeader',
      props: {
        profile: { type: Object, default: () => ({}) },
        canEdit: Boolean,
        savingName: Boolean,
        avatarBusy: Boolean,
      },
      setup(props) {
        return () =>
          h(
            'div',
            {
              'data-testid': 'profile-header',
              'data-can-edit': props.canEdit,
            },
            props.profile.display_name
          );
      },
    }),
  })
);

vi.mock(
  'dashboard/components-next/captain/workspace/WorkspaceCommandCenter.vue',
  () => ({
    default: defineComponent({
      name: 'WorkspaceCommandCenter',
      props: {
        active: Boolean,
        hasAgents: Boolean,
        canEdit: Boolean,
        toggling: Boolean,
        togglingTarget: { type: Boolean, default: null },
        transition: { type: Object, default: null },
        replyTimeMode: { type: String, default: '' },
      },
      setup(props, { slots }) {
        return () =>
          h(
            'div',
            {
              'data-testid': 'command-center',
              'data-active': props.active,
              'data-can-edit': props.canEdit,
              'data-transition-action': props.transition?.action || '',
            },
            slots.schedule ? slots.schedule() : []
          );
      },
    }),
  })
);

vi.mock(
  'dashboard/components-next/captain/workspace/WorkspaceSummaryCard.vue',
  () => ({
    default: defineComponent({
      name: 'WorkspaceSummaryCard',
      props: {
        summary: { type: Object, default: null },
        loading: Boolean,
        failed: Boolean,
        analyticsRoute: { type: Object, default: null },
      },
      setup(props) {
        return () =>
          h('div', {
            'data-testid': 'summary-card',
            'data-loading': props.loading,
            'data-failed': props.failed,
            'data-analytics': props.analyticsRoute?.name,
            'data-accuracy': props.summary?.accuracy,
          });
      },
    }),
  })
);

vi.mock(
  'dashboard/components-next/captain/workspace/WorkspaceReplyScheduleCard.vue',
  () => ({
    default: defineComponent({
      name: 'WorkspaceReplyScheduleCard',
      props: {
        canEdit: Boolean,
        initialMode: { type: String, default: 'always' },
      },
      setup(props) {
        return () =>
          h('div', {
            'data-testid': 'reply-schedule-card',
            'data-can-edit': props.canEdit,
            'data-initial-mode': props.initialMode,
          });
      },
    }),
  })
);

vi.mock(
  'dashboard/components-next/captain/workspace/WorkspaceChannelsCard.vue',
  () => ({
    default: defineComponent({
      name: 'WorkspaceChannelsCard',
      props: {
        canEdit: Boolean,
        accountId: { type: [String, Number], default: '' },
        replyTimeMode: { type: String, default: 'always' },
      },
      setup(props) {
        return () =>
          h('div', {
            'data-testid': 'workspace-channels-card-stub',
            'data-can-edit': props.canEdit,
            'data-reply-mode': props.replyTimeMode,
          });
      },
    }),
  })
);

vi.mock(
  'dashboard/components-next/captain/agent/AgentFollowUpsTab.vue',
  () => ({
    default: defineComponent({
      name: 'AgentFollowUpsTab',
      props: {
        assistant: { type: Object, required: true },
        canEdit: Boolean,
        canEditPrompt: Boolean,
      },
      setup(props) {
        return () =>
          h('div', {
            'data-testid': 'follow-ups',
            'data-assistant-id': props.assistant.id,
            'data-can-edit-prompt': props.canEditPrompt,
          });
      },
    }),
  })
);

// The tests emit the card and dialog events themselves, so the card stub and
// the dialog stubs below declare no events of their own.
vi.mock('dashboard/components-next/captain/agent/AgentGalleryCard.vue', () => ({
  default: defineComponent({
    name: 'AgentGalleryCard',
    props: {
      assistant: { type: Object, required: true },
      canToggle: Boolean,
      toggling: Boolean,
      enabledCount: { type: Number, default: 0 },
      statusLine: { type: String, default: '' },
    },
    setup(props) {
      return () =>
        h(
          'div',
          {
            'data-testid': 'agent-card',
            'data-can-toggle': props.canToggle,
            'data-status-line': props.statusLine,
          },
          props.assistant.name
        );
    },
  }),
}));

vi.mock('dashboard/components-next/captain/agent/AgentNewTile.vue', () => ({
  default: defineComponent({
    name: 'AgentNewTile',
    emits: ['click'],
    setup(_props, { emit }) {
      return () =>
        h('button', {
          'data-testid': 'agent-new-tile',
          onClick: () => emit('click'),
        });
    },
  }),
}));

vi.mock(
  'dashboard/components-next/captain/agent/CreateAgentDialog.vue',
  () => ({
    default: defineComponent({
      name: 'CreateAgentDialog',
      setup(_props, { expose }) {
        expose({
          dialogRef: { open: mocks.dialogOpen, close: mocks.dialogClose },
          reset: mocks.dialogReset,
        });
        return () => h('div', { 'data-testid': 'create-agent-dialog' });
      },
    }),
  })
);

vi.mock(
  'dashboard/components-next/captain/agent/AgentSwitchOffDialog.vue',
  () => ({
    default: defineComponent({
      name: 'AgentSwitchOffDialog',
      props: {
        description: { type: String, default: '' },
        title: { type: String, default: '' },
      },
      setup(props, { expose }) {
        expose({ open: mocks.switchOffOpen, close: mocks.switchOffClose });
        return () =>
          h(
            'div',
            { 'data-testid': 'switch-off-dialog', 'data-title': props.title },
            props.description
          );
      },
    }),
  })
);

const { default: AgentsIndex } = await import('./Index.vue');

const summaryPayload = (overrides = {}) => ({
  profile: { display_name: 'Айлин', avatar_url: '', custom_name: true },
  active: true,
  agents_count: 3,
  accuracy: 91,
  evaluated: 120,
  counters: { success: 40, booking: 25, takeover: 7 },
  pause: null,
  ...overrides,
});

const mountPage = async () => {
  const wrapper = mount(AgentsIndex);
  await flushPromises();
  return wrapper;
};

const cards = wrapper =>
  wrapper.findAllComponents({ name: 'AgentGalleryCard' });

const profileHeader = wrapper =>
  wrapper.findComponent({ name: 'WorkspaceProfileHeader' });
const commandCenter = wrapper =>
  wrapper.findComponent({ name: 'WorkspaceCommandCenter' });

const agents = [
  {
    id: 3,
    name: 'Мөлдір',
    usage_mode: 'external_agent',
    active: true,
    created_at: 100,
    config: { follow_up_settings: { enabled: false } },
  },
  {
    id: 9,
    name: 'Арман',
    usage_mode: 'external_agent',
    active: true,
    created_at: 200,
    config: { follow_up_settings: { enabled: true } },
  },
  {
    id: 4,
    name: 'Бота',
    usage_mode: 'external_agent',
    active: false,
    created_at: 50,
  },
];
const helper = { id: 5, name: 'Team helper', usage_mode: 'internal_assistant' };

enableAutoUnmount(afterEach);

describe('The one AI agent screen', () => {
  beforeEach(() => {
    mocks.records = [];
    mocks.inboxes = [];
    mocks.isAdmin = true;
    mocks.currentUser = { type: 'User', captain_platform_access: false };
    mocks.paywall = false;
    mocks.captainV2 = true;
    routeAccountIdRef.value = '1';
    mocks.routeQuery = {};
    mocks.push.mockReset();
    mocks.dispatch.mockReset();
    mocks.dispatch.mockResolvedValue([]);
    mocks.setActive.mockReset();
    mocks.setActive.mockResolvedValue(true);
    mocks.dialogOpen.mockReset();
    mocks.dialogClose.mockReset();
    mocks.dialogReset.mockReset();
    mocks.switchOffOpen.mockReset();
    mocks.switchOffClose.mockReset();
    mocks.alert.mockReset();
    Object.values(mocks.api).forEach(fn => fn.mockReset());
    mocks.api.summary.mockResolvedValue({ data: summaryPayload() });
    mocks.api.setActive.mockImplementation(active =>
      Promise.resolve({ data: summaryPayload({ active }) })
    );
    mocks.api.updateProfile.mockImplementation(({ displayName }) =>
      Promise.resolve({
        data: summaryPayload({
          profile: { display_name: displayName, avatar_url: '' },
        }),
      })
    );
    window.sessionStorage.clear();
  });

  describe('the clinic view', () => {
    it('shows one profile, one summary, reply schedule controls, and hides duplicate quick links, follow-ups, and role cards', async () => {
      mocks.records = [...agents, helper];

      const wrapper = await mountPage();

      expect(wrapper.find('[data-testid="profile-header"]').text()).toBe(
        'Айлин'
      );
      expect(profileHeader(wrapper).props()).toMatchObject({
        canEdit: true,
      });
      expect(commandCenter(wrapper).props()).toMatchObject({
        active: true,
        hasAgents: true,
        canEdit: true,
      });
      expect(wrapper.find('[data-testid="summary-card"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="reply-schedule-card"]').exists()).toBe(
        true
      );
      expect(wrapper.find('[data-testid="follow-ups"]').exists()).toBe(false);
      expect(
        wrapper.find('[data-testid="workspace-follow-ups"]').exists()
      ).toBe(false);
      expect(wrapper.find('[data-testid="quick-links"]').exists()).toBe(false);
      expect(cards(wrapper)).toHaveLength(0);
      expect(wrapper.find('[data-testid="engineer-section"]').exists()).toBe(
        false
      );
      expect(wrapper.find('[data-testid="engineer-mode"]').exists()).toBe(
        false
      );
      expect(wrapper.text()).not.toContain('Team helper');
    });

    it('waits for the initial role list before showing workspace content', async () => {
      let resolveList;
      mocks.dispatch.mockReturnValueOnce(
        new Promise(resolve => {
          resolveList = resolve;
        })
      );
      const wrapper = await mountPage();
      expect(wrapper.find('[data-testid="profile-header"]').exists()).toBe(
        false
      );
      resolveList();
      await flushPromises();
      expect(wrapper.find('[data-testid="profile-header"]').exists()).toBe(
        true
      );
    });

    it('keeps the loading shell until a delayed paused summary resolves', async () => {
      let resolveSummary;
      mocks.records = agents;
      mocks.api.summary.mockReturnValueOnce(
        new Promise(resolve => {
          resolveSummary = resolve;
        })
      );
      const wrapper = await mountPage();
      expect(wrapper.find('[data-testid="summary-card"]').exists()).toBe(false);
      expect(wrapper.find('[data-testid="profile-header"]').exists()).toBe(
        false
      );
      resolveSummary({
        data: summaryPayload({ pause: { reason: 'critical_errors' } }),
      });
      await flushPromises();
      expect(
        wrapper.find('[data-testid="workspace-pause-banner"]').exists()
      ).toBe(true);
      expect(wrapper.find('[data-testid="summary-card"]').exists()).toBe(true);
    });

    it('syncs reply_time_mode immediately when the segmented control auto-saves', async () => {
      mocks.records = agents;
      const wrapper = await mountPage();
      const card = wrapper.findComponent({
        name: 'WorkspaceReplyScheduleCard',
      });
      expect(card.props('initialMode')).toBe('always');
      card.vm.$emit('saved', 'working_hours');
      await nextTick();
      expect(card.props('initialMode')).toBe('working_hours');
    });

    it('loads the summary once and the agents once: no request per role', async () => {
      mocks.records = agents;

      await mountPage();

      expect(mocks.api.summary).toHaveBeenCalledTimes(1);
      expect(mocks.dispatch).toHaveBeenCalledTimes(1);
      expect(mocks.dispatch).toHaveBeenCalledWith('captainAssistants/get');
    });

    it('hands the summary to the card with the link to the AI report', async () => {
      const wrapper = await mountPage();

      const card = wrapper.find('[data-testid="summary-card"]');
      expect(card.attributes('data-accuracy')).toBe('91');
      expect(card.attributes('data-analytics')).toBe('bot_reports');
      expect(card.attributes('data-loading')).toBe('false');
    });

    it('marks the summary as failed and retries on request', async () => {
      mocks.api.summary.mockRejectedValueOnce(new Error('down'));

      const wrapper = await mountPage();
      expect(
        wrapper.find('[data-testid="summary-card"]').attributes('data-failed')
      ).toBe('true');

      wrapper.findComponent({ name: 'WorkspaceSummaryCard' }).vm.$emit('retry');
      await flushPromises();

      expect(mocks.api.summary).toHaveBeenCalledTimes(2);
      expect(
        wrapper.find('[data-testid="summary-card"]').attributes('data-failed')
      ).toBe('false');
    });

    it('shows one safety pause banner for the workspace', async () => {
      mocks.api.summary.mockResolvedValue({
        data: summaryPayload({
          pause: { reason: 'critical_errors', at: '2026-11-14T08:00:00Z' },
        }),
      });

      const wrapper = await mountPage();

      const banners = wrapper.findAll('[data-testid="workspace-pause-banner"]');
      expect(banners).toHaveLength(1);
      expect(banners[0].text()).toContain(
        'CAPTAIN.READINESS.REASONS.critical_errors'
      );
    });

    it('shows the empty roles message and passes reply_time_mode to WorkspaceReplyScheduleCard', async () => {
      mocks.records = [];
      mocks.api.summary.mockResolvedValue({
        data: summaryPayload({ reply_time_mode: 'working_hours' }),
      });
      const wrapper = await mountPage();
      expect(wrapper.find('[data-testid="agents-empty"]').text()).toBe(
        'CAPTAIN.WORKSPACE.EMPTY'
      );
      expect(
        wrapper
          .find('[data-testid="reply-schedule-card"]')
          .attributes('data-initial-mode')
      ).toBe('working_hours');
    });

    it('reflects legacy routing_ai_enabled=false as paused until toggled back on', async () => {
      mocks.records = agents;
      mocks.api.summary.mockResolvedValue({
        data: summaryPayload({ active: false, routing_ai_enabled: false }),
      });

      const wrapper = await mountPage();
      expect(commandCenter(wrapper).props('active')).toBe(false);

      mocks.api.setActive.mockResolvedValue({
        data: summaryPayload({ active: true, routing_ai_enabled: true }),
      });
      commandCenter(wrapper).vm.$emit('toggleActive', true);
      await flushPromises();

      expect(mocks.api.setActive).toHaveBeenCalledWith(true);
      expect(commandCenter(wrapper).props('active')).toBe(true);
    });

    it('gives an ordinary agent the same screen without the controls', async () => {
      mocks.isAdmin = false;
      mocks.records = agents;

      const wrapper = await mountPage();

      expect(profileHeader(wrapper).props('canEdit')).toBe(false);
      expect(wrapper.find('[data-testid="switch-off-dialog"]').exists()).toBe(
        false
      );
      expect(wrapper.find('[data-testid="create-agent-dialog"]').exists()).toBe(
        false
      );
    });

    it('shows the paywall without loading anything', async () => {
      mocks.paywall = true;

      const wrapper = await mountPage();

      expect(wrapper.find('[data-testid="paywall"]').exists()).toBe(true);
      expect(
        wrapper.findComponent({ name: 'PageLayout' }).props('isFetching')
      ).toBe(false);
      expect(mocks.dispatch).not.toHaveBeenCalled();
      expect(mocks.api.summary).not.toHaveBeenCalled();
    });
  });

  describe('the one switch', () => {
    it('switches every role on at once', async () => {
      mocks.records = agents.map(agent => ({ ...agent, active: false }));
      const wrapper = await mountPage();
      expect(commandCenter(wrapper).props('active')).toBe(false);

      commandCenter(wrapper).vm.$emit('toggleActive', true);
      await flushPromises();

      expect(mocks.api.setActive).toHaveBeenCalledWith(true);
      expect(mocks.setActive).not.toHaveBeenCalled();
      expect(mocks.dispatch).toHaveBeenLastCalledWith('captainAssistants/get');
    });

    it('switches off at once when the AI answers nowhere', async () => {
      mocks.records = agents;
      const wrapper = await mountPage();

      commandCenter(wrapper).vm.$emit('toggleActive', false);
      await flushPromises();

      expect(mocks.switchOffOpen).not.toHaveBeenCalled();
      expect(mocks.api.setActive).toHaveBeenCalledWith(false);
    });

    it('asks first when channels or numbers are answered by the AI, then switches off on confirm', async () => {
      mocks.records = [{ ...agents[0], voice_inbox_ids: [11] }, agents[1]];
      mocks.inboxes = [
        {
          id: 11,
          channel_type: 'Channel::Voice',
          name: 'Calls',
          phone_number: '+77010000000',
        },
        {
          id: 12,
          channel_type: 'Channel::Whatsapp',
          name: 'WhatsApp',
          captain_ai_enabled: true,
        },
      ];
      const wrapper = await mountPage();

      commandCenter(wrapper).vm.$emit('toggleActive', false);
      await flushPromises();

      expect(mocks.api.setActive).not.toHaveBeenCalled();
      expect(mocks.switchOffOpen).toHaveBeenCalledTimes(1);
      const dialog = wrapper.find('[data-testid="switch-off-dialog"]');
      expect(dialog.attributes('data-title')).toBe(
        'CAPTAIN.WORKSPACE.CONFIRM_OFF_TITLE'
      );
      expect(dialog.text()).toContain(
        'CAPTAIN.WORKSPACE.CONFIRM_OFF_CHANNELS {"channels":"WhatsApp"}'
      );
      expect(dialog.text()).toContain(
        'CAPTAIN.WORKSPACE.CONFIRM_OFF_VOICE {"numbers":"+77010000000"}'
      );

      wrapper
        .findComponent({ name: 'AgentSwitchOffDialog' })
        .vm.$emit('confirm');
      await flushPromises();

      expect(mocks.api.setActive).toHaveBeenCalledWith(false);
    });

    it('tells the administrator when the switch fails', async () => {
      mocks.records = agents;
      mocks.api.setActive.mockRejectedValue(new Error('down'));
      const wrapper = await mountPage();

      commandCenter(wrapper).vm.$emit('toggleActive', false);
      await flushPromises();

      expect(mocks.alert).toHaveBeenCalledWith(
        'CAPTAIN.WORKSPACE.TOGGLE_ERROR'
      );
    });

    it('does nothing for a non-administrator', async () => {
      mocks.isAdmin = false;
      mocks.records = agents;
      const wrapper = await mountPage();

      commandCenter(wrapper).vm.$emit('toggleActive', false);
      await flushPromises();

      expect(mocks.api.setActive).not.toHaveBeenCalled();
    });

    it('passes real API transition metadata to WorkspaceCommandCenter after toggle', async () => {
      mocks.records = agents;
      const transition = {
        action: 'disabled',
        transferred_conversations_count: 3,
        active_channels_count: 2,
        reply_time_mode: 'always',
        steps: [
          { key: 'stop_agent', status: 'completed' },
          { key: 'transfer_conversations', status: 'completed', count: 3 },
          { key: 'handoff_channels', status: 'completed', count: 2 },
          { key: 'agent_disabled', status: 'completed' },
        ],
      };
      mocks.api.setActive.mockResolvedValueOnce({
        data: summaryPayload({
          active: false,
          routing_ai_enabled: false,
          transition,
        }),
      });

      const wrapper = await mountPage();
      commandCenter(wrapper).vm.$emit('toggleActive', false);
      await flushPromises();

      expect(commandCenter(wrapper).props('transition')).toEqual(transition);
    });
  });

  describe('the profile', () => {
    it('saves the name and shows the saved profile', async () => {
      mocks.records = agents;
      const wrapper = await mountPage();

      profileHeader(wrapper).vm.$emit('saveName', 'Дана');
      await flushPromises();

      expect(mocks.api.updateProfile).toHaveBeenCalledWith({
        displayName: 'Дана',
      });
      expect(wrapper.find('[data-testid="profile-header"]').text()).toBe(
        'Дана'
      );
      expect(mocks.alert).toHaveBeenCalledWith('CAPTAIN.WORKSPACE.NAME_SAVED');
    });

    it('reports a failed name save', async () => {
      mocks.api.updateProfile.mockRejectedValue(new Error('down'));
      const wrapper = await mountPage();

      profileHeader(wrapper).vm.$emit('saveName', 'Дана');
      await flushPromises();

      expect(mocks.alert).toHaveBeenCalledWith('CAPTAIN.WORKSPACE.NAME_ERROR');
      expect(wrapper.find('[data-testid="profile-header"]').text()).toBe(
        'Айлин'
      );
    });

    it('uploads and deletes the avatar through the workspace API', async () => {
      mocks.api.updateAvatar.mockResolvedValue({ data: summaryPayload() });
      mocks.api.deleteAvatar.mockResolvedValue({ data: summaryPayload() });
      const wrapper = await mountPage();
      const file = new File(['x'], 'avatar.png', { type: 'image/png' });

      profileHeader(wrapper).vm.$emit('uploadAvatar', file);
      await flushPromises();
      profileHeader(wrapper).vm.$emit('deleteAvatar');
      await flushPromises();

      expect(mocks.api.updateAvatar).toHaveBeenCalledWith(file);
      expect(mocks.api.deleteAvatar).toHaveBeenCalledTimes(1);
    });
  });

  describe('engineering mode of the platform team', () => {
    const platform = { type: 'SuperAdmin', captain_platform_access: true };

    it('hides the engineer mode toggle and role list in normal client UI even for SuperAdmins', async () => {
      mocks.currentUser = platform;
      mocks.records = agents;

      const wrapper = await mountPage();

      expect(wrapper.find('[data-testid="engineer-mode"]').exists()).toBe(
        false
      );
      expect(wrapper.find('[data-testid="engineer-section"]').exists()).toBe(
        false
      );
      expect(cards(wrapper)).toHaveLength(0);
      expect(wrapper.find('[data-testid="agent-new-tile"]').exists()).toBe(
        false
      );
    });

    it('reveals the roles with their rollout line and the new tile only via SuperAdmin ?engineer=1 query', async () => {
      mocks.currentUser = platform;
      mocks.records = agents;
      mocks.routeQuery = { engineer: '1' };
      mocks.api.summary.mockResolvedValue({
        data: summaryPayload({
          rollouts: [
            { assistant_id: 9, percentage: 30, accuracy: 88, open_critical: 1 },
          ],
        }),
      });
      const wrapper = await mountPage();

      expect(wrapper.find('[data-testid="engineer-mode"]').exists()).toBe(
        false
      );
      expect(wrapper.find('[data-testid="engineer-section"]').exists()).toBe(
        true
      );
      expect(cards(wrapper).map(card => card.text())).toEqual([
        'Арман',
        'Мөлдір',
        'Бота',
      ]);
      expect(cards(wrapper)[0].props('statusLine')).toBe(
        'CAPTAIN.WORKSPACE.ENGINEER.STATUS_LINE {"stage":30,"accuracy":88,"critical":1}'
      );
      expect(cards(wrapper)[1].props('statusLine')).toBe('');
      expect(wrapper.find('[data-testid="agent-new-tile"]').exists()).toBe(
        true
      );
    });

    it('opens by the link ?engineer=1 and opens a role page from its card', async () => {
      mocks.currentUser = platform;
      mocks.records = agents;
      mocks.routeQuery = { engineer: '1' };
      const wrapper = await mountPage();

      expect(wrapper.find('[data-testid="engineer-section"]').exists()).toBe(
        true
      );
      cards(wrapper)[0].vm.$emit('open');

      expect(mocks.push).toHaveBeenCalledWith({
        name: 'captain_agent_show',
        params: { accountId: '1', assistantId: 9 },
      });
    });

    it('never shows the roles to a clinic user, even with the mode stored', async () => {
      window.sessionStorage.setItem('onelink.captain.engineerMode', '1');
      mocks.records = agents;

      const wrapper = await mountPage();

      expect(wrapper.find('[data-testid="engineer-mode"]').exists()).toBe(
        false
      );
      expect(wrapper.find('[data-testid="engineer-section"]').exists()).toBe(
        false
      );
      expect(cards(wrapper)).toHaveLength(0);
    });

    it('switches one role off with the per-role question and opens the create dialog', async () => {
      mocks.currentUser = platform;
      mocks.routeQuery = { engineer: '1' };
      mocks.records = [agents[0], agents[2]];
      const wrapper = await mountPage();

      cards(wrapper)[0].vm.$emit('toggleActive', false);
      await flushPromises();
      expect(mocks.setActive).not.toHaveBeenCalled();
      expect(
        wrapper.find('[data-testid="switch-off-dialog"]').text()
      ).toContain('CAPTAIN.GALLERY.CONFIRM_DISABLE_LAST');
      wrapper
        .findComponent({ name: 'AgentSwitchOffDialog' })
        .vm.$emit('confirm');
      await flushPromises();
      expect(mocks.setActive).toHaveBeenCalledWith(
        expect.objectContaining({ id: 3 }),
        false
      );

      await wrapper.find('[data-testid="agent-new-tile"]').trigger('click');
      expect(mocks.dialogOpen).toHaveBeenCalledTimes(1);

      wrapper
        .findComponent({ name: 'CreateAgentDialog' })
        .vm.$emit('created', { id: 42, name: 'Новый' });
      expect(mocks.push).toHaveBeenCalledWith({
        name: 'captain_agent_show',
        params: { accountId: '1', assistantId: 42 },
      });
    });

    it('keeps the workspace indicator paused when enabling a role fails on the server or while workspace routing is paused', async () => {
      mocks.currentUser = platform;
      mocks.routeQuery = { engineer: '1' };
      mocks.records = [agents[0], agents[2]];
      mocks.api.summary.mockResolvedValue({
        data: summaryPayload({ active: false, routing_ai_enabled: false }),
      });

      const wrapper = await mountPage();
      expect(commandCenter(wrapper).props('active')).toBe(false);
      expect(mocks.api.summary).toHaveBeenCalledTimes(1);

      // Server failure: setActive resolves false -> UI active state MUST remain false.
      mocks.setActive.mockResolvedValueOnce(false);
      const inactiveCard = cards(wrapper).find(card => card.text() === 'Бота');
      inactiveCard.vm.$emit('toggleActive', true);
      await flushPromises();

      expect(mocks.setActive).toHaveBeenCalledWith(
        expect.objectContaining({ id: 4 }),
        true
      );
      expect(commandCenter(wrapper).props('active')).toBe(false);
      expect(mocks.api.summary).toHaveBeenCalledTimes(1);

      // Server success while workspace routing stays paused: refreshes server summary and stays false.
      mocks.setActive.mockResolvedValueOnce(true);
      inactiveCard.vm.$emit('toggleActive', true);
      await flushPromises();

      expect(mocks.api.summary).toHaveBeenCalledTimes(2);
      expect(commandCenter(wrapper).props('active')).toBe(false);
    });

    it('requests Clinic A summary by explicit accountId across A -> B -> A switch and never leaks Clinic B summary into Clinic A', async () => {
      const realWorkspaceAPI = (
        await vi.importActual('dashboard/api/captain/workspace')
      ).default;
      const previousAxios = window.axios;
      const previousPath = window.location.pathname;
      const requestedUrls = [];
      const pendingSummariesForA = [];
      let resolveDelayedSummaryForB;

      const summaryForAInitial = summaryPayload({
        profile: { display_name: 'Клиника 74', avatar_url: '' },
        accuracy: 91,
        pause: null,
      });
      const summaryForAUpdated = summaryPayload({
        profile: { display_name: 'Клиника 74 · обновлено', avatar_url: '' },
        accuracy: 95,
        pause: null,
      });
      const summaryForB = summaryPayload({
        profile: { display_name: 'Чужая клиника 88', avatar_url: '' },
        accuracy: 12,
        pause: { reason: 'NO_ACTIVE_AGENTS' },
      });

      let aRequestCount = 0;
      const transportGet = vi.fn(url => {
        if (url.endsWith('/workspace_summary')) requestedUrls.push(url);
        if (url === '/api/v1/accounts/74/captain/rollout/workspace_summary') {
          aRequestCount += 1;
          if (aRequestCount === 1) {
            return Promise.resolve({ data: summaryForAInitial });
          }
          return new Promise(resolve => {
            pendingSummariesForA.push(resolve);
          });
        }
        if (url === '/api/v1/accounts/88/captain/rollout/workspace_summary') {
          return new Promise(resolve => {
            resolveDelayedSummaryForB = resolve;
          });
        }
        return Promise.reject(new Error(`Unexpected URL: ${url}`));
      });

      window.axios = { get: transportGet };
      mocks.api.summary.mockImplementation((...args) =>
        realWorkspaceAPI.summary(...args)
      );

      try {
        routeAccountIdRef.value = '74';
        window.history.replaceState({}, '', '/app/accounts/74/captain/agents');
        mocks.currentUser = platform;
        mocks.routeQuery = { engineer: '1' };
        mocks.records = [agents[0], agents[2]];

        const wrapper = await mountPage();
        expect(wrapper.find('[data-testid="profile-header"]').text()).toBe(
          'Клиника 74'
        );
        expect(requestedUrls).toEqual([
          '/api/v1/accounts/74/captain/rollout/workspace_summary',
        ]);

        // Start toggling a role in Clinic A (74), holding setActive in flight.
        let resolveSetActive;
        mocks.setActive.mockImplementationOnce(
          () =>
            new Promise(resolve => {
              resolveSetActive = resolve;
            })
        );
        const inactiveCard = cards(wrapper).find(
          card => card.text() === 'Бота'
        );
        inactiveCard.vm.$emit('toggleActive', true);
        await nextTick();

        // Navigate A (74) -> B (88) while setActive is still pending:
        // watch(accountId) resets A and requests B once, while setActive follow-up STILL targets 74.
        routeAccountIdRef.value = '88';
        window.history.replaceState({}, '', '/app/accounts/88/captain/agents');
        await nextTick();
        expect(realWorkspaceAPI.accountIdFromRoute).toBe('88');
        expect(realWorkspaceAPI.url).toBe('/api/v1/accounts/88/captain');
        expect(wrapper.find('[data-testid="profile-header"]').exists()).toBe(
          false
        );

        resolveSetActive(true);
        await flushPromises();

        expect(requestedUrls).toEqual([
          '/api/v1/accounts/74/captain/rollout/workspace_summary',
          '/api/v1/accounts/88/captain/rollout/workspace_summary',
          '/api/v1/accounts/74/captain/rollout/workspace_summary',
        ]);

        // Return B (88) -> A (74) before B's request settles.
        routeAccountIdRef.value = '74';
        window.history.replaceState({}, '', '/app/accounts/74/captain/agents');
        await nextTick();

        // Clinic B's delayed response arrives while viewing Clinic A: MUST be ignored.
        resolveDelayedSummaryForB({ data: summaryForB });
        await flushPromises();
        expect(wrapper.text()).not.toContain('Чужая клиника 88');

        // Clinic A's pending summary requests resolve: updates Clinic A cleanly.
        pendingSummariesForA.forEach(resolve =>
          resolve({ data: summaryForAUpdated })
        );
        await flushPromises();

        expect(wrapper.find('[data-testid="profile-header"]').text()).toBe(
          'Клиника 74 · обновлено'
        );
        expect(
          wrapper
            .find('[data-testid="summary-card"]')
            .attributes('data-accuracy')
        ).toBe('95');
        expect(
          wrapper.find('[data-testid="workspace-pause-banner"]').exists()
        ).toBe(false);
      } finally {
        window.axios = previousAxios;
        window.history.replaceState({}, '', previousPath);
      }
    });

    it('immediately clears Clinic A overview and modals on A -> B route switch in the same instance and loads Clinic B', async () => {
      routeAccountIdRef.value = '74';
      mocks.currentUser = platform;
      mocks.routeQuery = { engineer: '1' };
      mocks.records = [{ ...agents[0], voice_inbox_ids: [11] }];
      mocks.inboxes = [
        {
          id: 11,
          channel_type: 'Channel::Voice',
          name: 'Calls',
          phone_number: '+77010000000',
        },
      ];
      mocks.api.summary.mockResolvedValueOnce({
        data: summaryPayload({
          profile: { display_name: 'Клиника А', avatar_url: '' },
          accuracy: 91,
          pause: { reason: 'SAFETY' },
        }),
      });

      const wrapper = await mountPage();
      expect(wrapper.find('[data-testid="profile-header"]').text()).toBe(
        'Клиника А'
      );
      expect(
        wrapper.find('[data-testid="workspace-pause-banner"]').exists()
      ).toBe(true);

      // Open both the switch-off confirmation and create-agent dialog on Clinic A.
      commandCenter(wrapper).vm.$emit('toggleActive', false);
      await nextTick();
      expect(mocks.switchOffOpen).toHaveBeenCalledTimes(1);
      await wrapper.find('[data-testid="agent-new-tile"]').trigger('click');
      expect(mocks.dialogOpen).toHaveBeenCalledTimes(1);

      // Prepare delayed summary & role list for Clinic B (88).
      let resolveSummaryB;
      mocks.api.summary.mockImplementationOnce(
        () =>
          new Promise(resolve => {
            resolveSummaryB = resolve;
          })
      );
      mocks.dispatch.mockImplementationOnce(async action => {
        if (action === 'captainAssistants/get') {
          mocks.records = [
            {
              id: 88,
              name: 'Роль клиники Б',
              usage_mode: 'external_agent',
              active: true,
            },
          ];
        }
        return mocks.records;
      });

      // Switch route parameter A (74) -> B (88) on the SAME mounted instance.
      routeAccountIdRef.value = '88';
      await nextTick();

      // Immediately after Vue tick (before B resolves): Clinic A's name/banner are gone and modals closed.
      expect(wrapper.text()).not.toContain('Клиника А');
      expect(wrapper.find('[data-testid="profile-header"]').exists()).toBe(
        false
      );
      expect(
        wrapper.findComponent({ name: 'PageLayout' }).props('isFetching')
      ).toBe(true);
      expect(mocks.switchOffClose).toHaveBeenCalledTimes(1);
      expect(mocks.dialogReset).toHaveBeenCalledTimes(1);
      expect(mocks.dialogClose).toHaveBeenCalledTimes(1);
      expect(mocks.api.summary).toHaveBeenLastCalledWith('88');

      // A delayed 'created' event originating from Clinic A's dialog MUST NOT push into Clinic B.
      wrapper
        .findComponent({ name: 'CreateAgentDialog' })
        .vm.$emit('created', { id: 42, name: 'Роль А' });
      expect(mocks.push).not.toHaveBeenCalled();

      // Confirming the closed switch-off dialog MUST NOT execute Clinic A's pending action.
      wrapper
        .findComponent({ name: 'AgentSwitchOffDialog' })
        .vm.$emit('confirm');
      await flushPromises();
      expect(mocks.api.setActive).not.toHaveBeenCalled();

      // Now deliver Clinic B's summary: screen renders Clinic B cleanly.
      resolveSummaryB({
        data: summaryPayload({
          profile: { display_name: 'Клиника Б', avatar_url: '' },
          accuracy: 64,
          pause: null,
        }),
      });
      await flushPromises();

      expect(
        wrapper.findComponent({ name: 'PageLayout' }).props('isFetching')
      ).toBe(false);
      expect(wrapper.find('[data-testid="profile-header"]').text()).toBe(
        'Клиника Б'
      );
      expect(
        wrapper.find('[data-testid="summary-card"]').attributes('data-accuracy')
      ).toBe('64');
      expect(cards(wrapper).map(card => card.text())).toEqual([
        'Роль клиники Б',
      ]);
    });

    it('reconciles summary and roles when a delayed workspace pause finishes after a concurrent rename', async () => {
      mocks.records = [agents[0], agents[1]];
      const wrapper = await mountPage();
      expect(wrapper.find('[data-testid="profile-header"]').text()).toBe(
        'Айлин'
      );
      expect(commandCenter(wrapper).props('active')).toBe(true);
      mocks.dispatch.mockClear();
      mocks.api.summary.mockClear();

      // 1. Start pausing the workspace, holding its HTTP response in flight.
      let resolvePause;
      mocks.api.setActive.mockImplementationOnce(
        () =>
          new Promise(resolve => {
            resolvePause = resolve;
          })
      );
      commandCenter(wrapper).vm.$emit('toggleActive', false);
      await nextTick();
      expect(mocks.api.setActive).toHaveBeenCalledWith(false);

      // 2. Rename the agent while pause is still pending; rename resolves first with active=true.
      mocks.api.updateProfile.mockResolvedValueOnce({
        data: summaryPayload({
          profile: { display_name: 'Дана', avatar_url: '' },
          active: true,
          routing_ai_enabled: true,
          pause: null,
        }),
      });
      profileHeader(wrapper).vm.$emit('saveName', 'Дана');
      await flushPromises();
      expect(wrapper.find('[data-testid="profile-header"]').text()).toBe(
        'Дана'
      );
      expect(mocks.alert).toHaveBeenCalledWith('CAPTAIN.WORKSPACE.NAME_SAVED');

      // 3. Server completes pause after rename: final server state has new name + paused routing + disabled roles.
      const finalPausedSummary = summaryPayload({
        profile: { display_name: 'Дана', avatar_url: '' },
        active: false,
        routing_ai_enabled: false,
        pause: { reason: 'NO_ACTIVE_AGENTS' },
      });
      mocks.api.summary.mockResolvedValueOnce({ data: finalPausedSummary });
      mocks.dispatch.mockImplementationOnce(async action => {
        if (action === 'captainAssistants/get') {
          mocks.records = agents.map(agent => ({ ...agent, active: false }));
        }
        return mocks.records;
      });

      resolvePause({ data: finalPausedSummary });
      await flushPromises();

      // UI converges to the final server state: paused + new name + roles refreshed.
      expect(mocks.api.summary).toHaveBeenCalledWith('1');
      expect(mocks.dispatch).toHaveBeenCalledWith('captainAssistants/get');
      expect(wrapper.find('[data-testid="profile-header"]').text()).toBe(
        'Дана'
      );
      expect(commandCenter(wrapper).props('active')).toBe(false);
      expect(
        wrapper.find('[data-testid="workspace-pause-banner"]').text()
      ).toContain('CAPTAIN.READINESS.REASONS.NO_ACTIVE_AGENTS');
    });

    it('reconciles summary when an avatar upload finishes after a concurrent rename', async () => {
      mocks.records = [agents[0]];
      const wrapper = await mountPage();
      mocks.api.summary.mockClear();

      let resolveAvatar;
      mocks.api.updateAvatar.mockImplementationOnce(
        () =>
          new Promise(resolve => {
            resolveAvatar = resolve;
          })
      );
      const file = new File(['x'], 'avatar.png', { type: 'image/png' });
      profileHeader(wrapper).vm.$emit('uploadAvatar', file);
      await nextTick();

      mocks.api.updateProfile.mockResolvedValueOnce({
        data: summaryPayload({
          profile: { display_name: 'Дана', avatar_url: '' },
          accuracy: 88,
        }),
      });
      profileHeader(wrapper).vm.$emit('saveName', 'Дана');
      await flushPromises();

      const reconciledSummary = summaryPayload({
        profile: {
          display_name: 'Дана',
          avatar_url: 'https://example.com/dana.png',
        },
        accuracy: 94,
      });
      mocks.api.summary.mockResolvedValueOnce({ data: reconciledSummary });

      resolveAvatar({
        data: summaryPayload({
          profile: {
            display_name: 'Айлин',
            avatar_url: 'https://example.com/dana.png',
          },
          accuracy: 94,
        }),
      });
      await flushPromises();

      expect(mocks.api.summary).toHaveBeenCalledWith('1');
      expect(wrapper.find('[data-testid="profile-header"]').text()).toBe(
        'Дана'
      );
      expect(
        wrapper.find('[data-testid="summary-card"]').attributes('data-accuracy')
      ).toBe('94');
    });
  });

  describe('account readiness stats', () => {
    beforeEach(() => {
      i18nState.locale = 'en';
    });

    it('shows 40% across two agents (2/2 + 0/3) regardless of per-dialog evaluated counts', async () => {
      mocks.records = [
        { id: 1, name: 'Bot A', active: true, kind: 'agent', internal: false },
        { id: 2, name: 'Bot B', active: true, kind: 'agent', internal: false },
      ];
      const wrapper = await mountPage();

      const readinessCards = wrapper.findAllComponents({
        name: 'AgentReadiness',
      });
      readinessCards[0].vm.$emit('loaded', {
        accuracy: 100,
        evaluated: 1,
        verifiable_count: 2,
        equivalent_count: 2,
        discrepancy_count: 0,
        uncertain_count: 1,
      });
      readinessCards[1].vm.$emit('loaded', {
        accuracy: 0,
        evaluated: 1,
        verifiable_count: 3,
        equivalent_count: 0,
        discrepancy_count: 3,
        uncertain_count: 2,
      });
      await flushPromises();

      const stats = wrapper
        .findComponent({ name: 'DsStatGroup' })
        .props('items');
      expect(stats[0]).toMatchObject({
        value: '40%',
        note: 'CAPTAIN.READINESS.UNCERTAIN_EXCLUDED {"count":3}',
      });
      expect(stats[1]).toMatchObject({ value: 2 });
    });

    it('shows 40% for 2/2 + 0/3 verifiable replies even when zero dialog evaluations exist', async () => {
      mocks.records = [
        { id: 1, name: 'Bot A', active: true, kind: 'agent', internal: false },
        { id: 2, name: 'Bot B', active: true, kind: 'agent', internal: false },
      ];
      const wrapper = await mountPage();

      const readinessCards = wrapper.findAllComponents({
        name: 'AgentReadiness',
      });
      readinessCards[0].vm.$emit('loaded', {
        accuracy: 0,
        evaluated: 0,
        verifiable_count: 2,
        equivalent_count: 2,
        discrepancy_count: 0,
        uncertain_count: 0,
      });
      readinessCards[1].vm.$emit('loaded', {
        accuracy: 0,
        evaluated: 0,
        verifiable_count: 3,
        equivalent_count: 0,
        discrepancy_count: 3,
        uncertain_count: 0,
      });
      await flushPromises();

      const stats = wrapper
        .findComponent({ name: 'DsStatGroup' })
        .props('items');
      expect(stats[0]).toMatchObject({ value: '40%' });
      expect(stats[1]).toMatchObject({ value: 0 });
    });

    it('shows dash when verifiable_count is 0 even if 8 uncertain and 1 clean dialog exist', async () => {
      mocks.records = [
        { id: 1, name: 'Bot A', active: true, kind: 'agent', internal: false },
      ];
      const wrapper = await mountPage();

      wrapper.findComponent({ name: 'AgentReadiness' }).vm.$emit('loaded', {
        accuracy: 100,
        evaluated: 1,
        shadow_accuracy: null,
        verifiable_count: 0,
        equivalent_count: 0,
        discrepancy_count: 0,
        uncertain_count: 8,
      });
      await flushPromises();

      const stats = wrapper
        .findComponent({ name: 'DsStatGroup' })
        .props('items');
      expect(stats[0]).toMatchObject({
        value: '—',
        note: 'CAPTAIN.READINESS.UNCERTAIN_EXCLUDED {"count":8}',
      });
      expect(stats[1]).toMatchObject({ value: 1 });
    });

    it('shows 33,33% (ru) / 33.33% (en) for 1/3 verifiable replies even when dialog accuracy is 0%', async () => {
      i18nState.locale = 'ru';
      mocks.records = [
        { id: 1, name: 'Bot A', active: true, kind: 'agent', internal: false },
      ];
      const wrapper = await mountPage();

      wrapper.findComponent({ name: 'AgentReadiness' }).vm.$emit('loaded', {
        accuracy: 0,
        evaluated: 1,
        shadow_accuracy: 0.3333,
        shadow_accuracy_percent: 33.33,
        verifiable_count: 3,
        equivalent_count: 1,
        discrepancy_count: 2,
        uncertain_count: 0,
      });
      await flushPromises();

      const stats = wrapper
        .findComponent({ name: 'DsStatGroup' })
        .props('items');
      expect(stats[0]).toMatchObject({ value: '33,33%' });
      expect(stats[1]).toMatchObject({ value: 1 });
    });

    it.each([
      ['kk', '33,33%'],
      ['kk-KZ', '33,33%'],
      ['ru', '33,33%'],
      ['en', '33.33%'],
    ])(
      'formats %s fractional accuracy as %s on the account overview',
      async (testLocale, expected) => {
        i18nState.locale = testLocale;
        mocks.records = [
          {
            id: 1,
            name: 'Bot A',
            active: true,
            kind: 'agent',
            internal: false,
          },
        ];
        const wrapper = await mountPage();

        wrapper.findComponent({ name: 'AgentReadiness' }).vm.$emit('loaded', {
          accuracy: 0,
          evaluated: 1,
          shadow_accuracy: 0.3333,
          shadow_accuracy_percent: 33.33,
          verifiable_count: 3,
          equivalent_count: 1,
          discrepancy_count: 2,
          uncertain_count: 0,
        });
        await flushPromises();

        expect(
          wrapper.findComponent({ name: 'DsStatGroup' }).props('items')[0]
        ).toMatchObject({ value: expected });
      }
    );
  });
});

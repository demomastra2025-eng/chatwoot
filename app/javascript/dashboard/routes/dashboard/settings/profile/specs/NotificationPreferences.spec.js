import { flushPromises, shallowMount } from '@vue/test-utils';
import { createStore } from 'vuex';
import NotificationPreferences from '../NotificationPreferences.vue';
import NotificationSubscriptions from 'dashboard/api/notificationSubscription';

const {
  alertMock,
  pushState,
  requestPushPermissionsMock,
  unregisterSubscriptionMock,
  getCurrentPushSubscriptionMock,
  hasPushPermissionsMock,
} = vi.hoisted(() => ({
  alertMock: vi.fn(),
  pushState: {
    supportState: 'ready',
    iosInstall: false,
  },
  requestPushPermissionsMock: vi.fn(),
  unregisterSubscriptionMock: vi.fn(() =>
    Promise.resolve('https://push.test/1')
  ),
  getCurrentPushSubscriptionMock: vi.fn(() => Promise.resolve(null)),
  hasPushPermissionsMock: vi.fn(() => false),
}));

vi.mock('dashboard/composables', () => ({
  useAlert: alertMock,
}));

vi.mock('dashboard/api/notificationSubscription', () => ({
  default: {
    sendTestPush: vi.fn(() => Promise.resolve({ data: { sent: true } })),
  },
}));

vi.mock('dashboard/helper/pushHelper.js', () => ({
  getPushSupportState: () => pushState.supportState,
  isIOSBrowserRequiringInstall: () => pushState.iosInstall,
  hasPushPermissions: () => hasPushPermissionsMock(),
  getCurrentPushSubscription: () => getCurrentPushSubscriptionMock(),
  requestPushPermissions: args => requestPushPermissionsMock(args),
  unregisterSubscription: () => unregisterSubscriptionMock(),
}));

const createVuexStore = () =>
  createStore({
    getters: {
      getCurrentAccountId: () => 1,
    },
    modules: {
      userNotificationSettings: {
        namespaced: true,
        getters: {
          getSelectedEmailFlags: () => [],
          getSelectedInboxFlags: () => [],
          getSelectedPushFlags: () => [],
          getSelectedTelegramFlags: () => [],
          getTelegramConnection: () => ({ connected: false }),
        },
        actions: {
          get: vi.fn(() => Promise.resolve()),
          update: vi.fn(() => Promise.resolve()),
          disconnectTelegram: vi.fn(() => Promise.resolve()),
        },
      },
      accounts: {
        namespaced: true,
        getters: {
          isFeatureEnabledonAccount: () => () => false,
        },
      },
    },
  });

const mountComponent = () =>
  shallowMount(NotificationPreferences, {
    global: {
      plugins: [createVuexStore()],
      mocks: {
        $t: key => key,
      },
      stubs: {
        AudioNotifications: true,
        TableHeaderCell: true,
        CheckBox: true,
        FluentIcon: true,
        'fluent-icon': true,
        ToggleSwitch: {
          props: ['modelValue', 'disabled'],
          emits: ['update:modelValue', 'change'],
          methods: {
            onClick() {
              this.$emit('update:modelValue', !this.modelValue);
              this.$emit('change', !this.modelValue);
            },
          },
          template:
            '<button data-testid="phone-push-toggle" :disabled="disabled" @click="onClick">toggle</button>',
        },
        NextButton: {
          props: ['label', 'isLoading'],
          emits: ['click'],
          methods: {
            onClick() {
              this.$emit('click');
            },
          },
          template:
            '<button :data-testid="$attrs[`data-testid`]" @click="onClick">{{ label }}</button>',
        },
      },
    },
  });

describe('NotificationPreferences phone push card', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    pushState.supportState = 'ready';
    pushState.iosInstall = false;
    hasPushPermissionsMock.mockReturnValue(false);
    getCurrentPushSubscriptionMock.mockResolvedValue(null);
  });

  it('shows iOS Home Screen install hint and disables toggle when iOS browser is not installed as PWA', async () => {
    pushState.supportState = 'ios_install_required';
    pushState.iosInstall = true;

    const wrapper = mountComponent();
    await flushPromises();

    expect(wrapper.find('[data-testid="phone-push-ios-hint"]').exists()).toBe(
      true
    );
    expect(
      wrapper.get('[data-testid="phone-push-toggle"]').attributes('disabled')
    ).toBeDefined();
    expect(
      wrapper.find('[data-testid="phone-push-test-button"]').exists()
    ).toBe(false);
  });

  it('enables phone push, reveals test push button, and sends test push with active endpoint', async () => {
    requestPushPermissionsMock.mockImplementation(async ({ onSuccess }) => {
      onSuccess({ endpoint: 'https://web.push.apple.com/test-sub' });
    });
    getCurrentPushSubscriptionMock.mockResolvedValue({
      endpoint: 'https://web.push.apple.com/test-sub',
    });

    const wrapper = mountComponent();
    await flushPromises();

    await wrapper.get('[data-testid="phone-push-toggle"]').trigger('click');
    await flushPromises();

    expect(requestPushPermissionsMock).toHaveBeenCalledTimes(1);
    expect(
      wrapper.find('[data-testid="phone-push-test-button"]').exists()
    ).toBe(true);

    await wrapper
      .get('[data-testid="phone-push-test-button"]')
      .trigger('click');
    await flushPromises();

    expect(NotificationSubscriptions.sendTestPush).toHaveBeenCalledWith(
      'https://web.push.apple.com/test-sub'
    );
    expect(alertMock).toHaveBeenCalledWith(
      'PROFILE_SETTINGS.FORM.NOTIFICATIONS.PHONE_PUSH_TEST_SENT'
    );
  });

  it('reverts toggle back to false when user denies permission', async () => {
    requestPushPermissionsMock.mockImplementation(async ({ onDenied }) => {
      onDenied('denied');
    });

    const wrapper = mountComponent();
    await flushPromises();

    await wrapper.get('[data-testid="phone-push-toggle"]').trigger('click');
    await flushPromises();

    expect(wrapper.vm.hasEnabledPushPermissions).toBe(false);
    expect(
      wrapper.find('[data-testid="phone-push-test-button"]').exists()
    ).toBe(false);
    expect(alertMock).toHaveBeenCalledWith(
      'PROFILE_SETTINGS.FORM.NOTIFICATIONS.PHONE_PUSH_DENIED_ALERT'
    );
  });

  it('shows error toast when test push API returns sent: false', async () => {
    hasPushPermissionsMock.mockReturnValue(true);
    getCurrentPushSubscriptionMock.mockResolvedValue({
      endpoint: 'https://web.push.apple.com/test-sub',
    });
    NotificationSubscriptions.sendTestPush.mockResolvedValueOnce({
      data: { sent: false },
    });

    const wrapper = mountComponent();
    await flushPromises();

    await wrapper
      .get('[data-testid="phone-push-test-button"]')
      .trigger('click');
    await flushPromises();

    expect(alertMock).toHaveBeenCalledWith(
      'PROFILE_SETTINGS.FORM.NOTIFICATIONS.PHONE_PUSH_TEST_ERROR'
    );
  });
});

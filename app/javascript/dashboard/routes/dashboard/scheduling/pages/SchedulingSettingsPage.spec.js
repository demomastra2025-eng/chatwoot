import { mount } from '@vue/test-utils';
import { reactive } from 'vue';
import { createI18n } from 'vue-i18n';
import { beforeEach, describe, expect, it, vi } from 'vitest';

import ruMessages from 'dashboard/i18n/locale/ru';
import TabBar from 'dashboard/components-next/tabbar/TabBar.vue';
import SchedulingSettingsPage from './SchedulingSettingsPage.vue';

const mocks = vi.hoisted(() => ({
  route: null,
  routerPush: vi.fn(),
  routerReplace: vi.fn(),
}));

vi.mock('vue-router', async importOriginal => {
  const actual = await importOriginal();
  return {
    ...actual,
    useRoute: () => mocks.route,
    useRouter: () => ({
      push: mocks.routerPush,
      replace: mocks.routerReplace,
    }),
  };
});

const ButtonStub = {
  props: ['label'],
  emits: ['click'],
  template: '<button @click="$emit(\'click\')">{{ label }}</button>',
};

const mountPage = ({ routeName = 'scheduling_settings_index' } = {}) => {
  mocks.route = reactive({
    name: routeName,
    params: { accountId: '42' },
    query: {},
  });

  const i18n = createI18n({
    legacy: false,
    locale: 'ru',
    messages: { ru: ruMessages },
  });

  return mount(SchedulingSettingsPage, {
    global: {
      plugins: [i18n],
      stubs: {
        Button: ButtonStub,
        SchedulingAccountSettings: {
          template: '<div data-testid="scheduling-settings-tab-content" />',
        },
      },
    },
  });
};

describe('SchedulingSettingsPage', () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  it('renders scheduling settings directly without a Notifications tab', () => {
    const wrapper = mountPage({ routeName: 'scheduling_settings_index' });

    expect(wrapper.findComponent(TabBar).exists()).toBe(false);
    expect(
      wrapper.find('[data-testid="scheduling-settings-tabs"]').exists()
    ).toBe(false);
    expect(
      wrapper
        .find('[data-testid="scheduling-notifications-tab-content"]')
        .exists()
    ).toBe(false);
    expect(
      wrapper.find('[data-testid="scheduling-settings-tab-content"]').exists()
    ).toBe(true);
  });

  it('navigates back to scheduling_calendar when clicking back button', async () => {
    const wrapper = mountPage();
    await wrapper
      .get('[data-testid="scheduling-settings-back"]')
      .trigger('click');

    expect(mocks.routerPush).toHaveBeenCalledWith({
      name: 'scheduling_calendar',
      params: { accountId: '42' },
    });
  });
});

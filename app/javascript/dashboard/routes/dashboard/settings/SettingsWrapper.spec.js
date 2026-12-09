import { defineComponent, h, reactive } from 'vue';
import { mount, shallowMount } from '@vue/test-utils';
import { useRoute } from 'vue-router';
import SettingsWrapper from './SettingsWrapper.vue';

vi.mock('vue-router', () => ({ useRoute: vi.fn() }));

const RouterViewStub = {
  setup(_, { slots }) {
    return () => h('div', slots.default?.({ Component: 'span' }));
  },
};

describe('SettingsWrapper', () => {
  it('uses full-width workspace layout by default and honors explicit form width', async () => {
    const route = reactive({
      path: '/settings',
      fullPath: '/settings',
      meta: {},
    });
    useRoute.mockReturnValue(route);
    const wrapper = shallowMount(SettingsWrapper, {
      props: { keepAlive: false },
      global: { stubs: { RouterView: RouterViewStub } },
    });
    const content = () => wrapper.find('.mx-auto');

    expect(content().classes()).toContain('max-w-none');
    expect(content().classes()).not.toContain('max-w-5xl');
    route.meta.pageWidth = 'default';
    await wrapper.vm.$nextTick();
    expect(content().classes()).toContain('max-w-none');
    route.meta.pageWidth = 'form';
    await wrapper.vm.$nextTick();
    expect(content().classes()).toContain('max-w-3xl');
    route.meta.pageWidth = 'full';
    await wrapper.vm.$nextTick();
    expect(content().classes()).toContain('max-w-none');
    expect(wrapper.classes()).toEqual(
      expect.arrayContaining(['px-6', 'pb-8', 'bg-n-surface-1'])
    );
  });

  it('keys router view by route.path so query changes do not remount kept-alive settings views', async () => {
    let mountCount = 0;
    const ChildPage = defineComponent({
      name: 'ChildPage',
      setup() {
        mountCount += 1;
        const instanceId = mountCount;
        return () => h('div', { 'data-instance-id': String(instanceId) });
      },
    });

    const route = reactive({
      path: '/app/accounts/1/settings/audit-logs/list',
      fullPath: '/app/accounts/1/settings/audit-logs/list',
      meta: {},
    });
    useRoute.mockReturnValue(route);

    const wrapper = mount(SettingsWrapper, {
      global: {
        stubs: {
          RouterView: {
            setup(_, { slots }) {
              return () => h('div', slots.default?.({ Component: ChildPage }));
            },
          },
        },
      },
    });

    expect(mountCount).toBe(1);
    expect(
      wrapper.get('[data-instance-id]').attributes('data-instance-id')
    ).toBe('1');

    // Mutating query params (fullPath changes, path stays equal) must NOT remount
    route.fullPath = '/app/accounts/1/settings/audit-logs/list?from=2026-12-01';
    await wrapper.vm.$nextTick();
    expect(mountCount).toBe(1);
    expect(
      wrapper.get('[data-instance-id]').attributes('data-instance-id')
    ).toBe('1');

    // Navigating to another path MUST mount a fresh instance
    route.path = '/app/accounts/1/settings/automation/list';
    route.fullPath = '/app/accounts/1/settings/automation/list';
    await wrapper.vm.$nextTick();
    expect(mountCount).toBe(2);
    expect(
      wrapper.get('[data-instance-id]').attributes('data-instance-id')
    ).toBe('2');
  });
});

import { mount } from '@vue/test-utils';
import { describe, expect, it } from 'vitest';

import SelectMenu from './SelectMenu.vue';

const ButtonStub = {
  inheritAttrs: false,
  props: {
    label: { type: String, default: '' },
  },
  emits: ['click'],
  template: `
    <button v-bind="$attrs" type="button" @click="$emit('click')">
      <slot>{{ label }}</slot>
    </button>
  `,
};

const mountMenu = props =>
  mount(SelectMenu, {
    props: {
      label: 'Main pipeline',
      modelValue: '1',
      options: [
        { label: 'Main pipeline', value: '1' },
        { label: 'Sales', value: '2' },
      ],
      ...props,
    },
    global: {
      directives: { 'on-clickaway': {} },
      stubs: {
        Button: ButtonStub,
        Icon: true,
      },
    },
  });

describe('SelectMenu', () => {
  it('supports a transparent trigger and start-aligned bottom menu', async () => {
    const wrapper = mountMenu({
      highlightTrigger: false,
      subMenuAlign: 'start',
      subMenuPosition: 'bottom',
      triggerClass: 'hover:!bg-transparent',
      triggerAriaLabel: 'Select pipeline',
    });

    await wrapper.find('button').trigger('click');

    const trigger = wrapper.find('button');
    const menu = wrapper.find('.top-full');

    expect(trigger.classes()).toContain('hover:!bg-transparent');
    expect(trigger.attributes('aria-label')).toBe('Select pipeline');
    expect(trigger.classes()).not.toContain('!bg-n-slate-9/20');
    expect(menu.classes()).toContain('ltr:left-0');
    expect(menu.classes()).not.toContain('ltr:right-0');
  });

  it('emits the footer action and closes the menu', async () => {
    const wrapper = mountMenu({ actionLabel: 'Create pipeline' });

    await wrapper.find('button').trigger('click');
    const actionButton = wrapper
      .findAll('button')
      .find(button => button.text() === 'Create pipeline');
    await actionButton.trigger('click');

    expect(wrapper.emitted('action')).toHaveLength(1);
    expect(wrapper.find('.top-full').exists()).toBe(false);
  });

  it('supports unconstrainedTrigger prop without max-w-40 or external !max-w-none overrides', async () => {
    const wrapper = mountMenu({
      unconstrainedTrigger: true,
      subMenuPosition: 'bottom',
      subMenuAlign: 'end',
    });

    const trigger = wrapper.find('button');
    expect(trigger.classes()).toContain('max-w-full');
    expect(trigger.classes()).not.toContain('max-w-40');
    expect(trigger.classes()).not.toContain('!max-w-none');

    await trigger.trigger('click');
    const menu = wrapper.get('[data-ds-overlay-menu="true"]');
    expect(menu.classes()).toContain('top-full');
    expect(menu.classes()).not.toContain('top-0');
    expect(menu.classes()).toContain('ltr:right-0');
  });

  it('flips right-positioned submenu inside viewport when overflowing on 1024px', async () => {
    const originalInnerWidth = window.innerWidth;
    Object.defineProperty(window, 'innerWidth', {
      configurable: true,
      value: 1024,
    });

    const wrapper = mountMenu({
      subMenuPosition: 'right',
    });

    const rootEl = wrapper.element;
    rootEl.getBoundingClientRect = () => ({
      left: 780,
      right: 980,
      width: 200,
      top: 100,
      bottom: 132,
      height: 32,
    });

    await wrapper.find('button').trigger('click');
    const menuEl = wrapper.get('[data-ds-overlay-menu="true"]').element;
    let measureCount = 0;
    menuEl.getBoundingClientRect = () => {
      measureCount += 1;
      if (measureCount === 1) {
        return {
          left: 984,
          right: 1184,
          width: 200,
          top: 100,
          bottom: 240,
          height: 140,
        };
      }
      return {
        left: 576,
        right: 776,
        width: 200,
        top: 100,
        bottom: 240,
        height: 140,
      };
    };

    // Since triggerRect.left (780) - width (200) - 4 = 576 >= 16, resize flips to left
    window.dispatchEvent(new Event('resize'));
    await wrapper.vm.$nextTick();
    await wrapper.vm.$nextTick();

    const menu = wrapper.get('[data-ds-overlay-menu="true"]');
    expect(menu.classes()).toContain('ltr:right-full');
    expect(menu.classes()).not.toContain('ltr:left-full');

    Object.defineProperty(window, 'innerWidth', {
      configurable: true,
      value: originalInnerWidth,
    });
  });

  it('exposes reposition() and clamps submenu strictly inside [0, innerWidth] after parent shift on resize', async () => {
    const originalInnerWidth = window.innerWidth;
    Object.defineProperty(window, 'innerWidth', {
      configurable: true,
      value: 390,
    });

    const wrapper = mountMenu({
      subMenuPosition: 'bottom',
      subMenuAlign: 'end',
    });

    try {
      await wrapper.find('button').trigger('click');
      const menuEl = wrapper.get('[data-ds-overlay-menu="true"]').element;

      // Simulate submenu shifted past left edge (-40..160) -> reposition() clamps it to [16..216]
      menuEl.getBoundingClientRect = () => ({
        left: -40,
        right: 160,
        width: 200,
        top: 100,
        bottom: 240,
        height: 140,
      });

      expect(typeof wrapper.vm.reposition).toBe('function');
      await wrapper.vm.reposition();
      await wrapper.vm.$nextTick();

      expect(menuEl.style.transform).toContain('translateX(56px)');
    } finally {
      wrapper.unmount();
      Object.defineProperty(window, 'innerWidth', {
        configurable: true,
        value: originalInnerWidth,
      });
    }
  });
});

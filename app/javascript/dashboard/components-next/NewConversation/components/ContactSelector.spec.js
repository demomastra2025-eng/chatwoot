import { describe, expect, it, vi } from 'vitest';
import { flushPromises, mount } from '@vue/test-utils';
import ContactSelector from './ContactSelector.vue';

vi.mock('vue-i18n', () => ({
  useI18n: () => ({ t: key => key }),
}));

const mountSelector = (props = {}) =>
  mount(ContactSelector, {
    props: {
      contacts: [],
      selectedContact: null,
      showContactsDropdown: true,
      isLoading: false,
      isCreatingContact: false,
      ...props,
    },
    global: {
      directives: { 'on-click-outside': {} },
    },
  });

describe('ContactSelector', () => {
  it.each(['87014322114', '8 701 432 21 14', '8(701)432-21-14', '77014322114'])(
    'detects local phone "%s" without +, shows "+7 701 432 2114" in dropdown, and emits normalized E.164',
    async rawInput => {
      const wrapper = mountSelector();
      const input = wrapper.get('input');

      await input.setValue(rawInput);
      await flushPromises();

      const tagInput = wrapper.findComponent({ name: 'TagInput' });
      expect(tagInput.props('type')).toBe('tel');
      expect(wrapper.text()).toContain('+7 701 432 2114');

      await input.trigger('keydown', { key: 'Enter' });
      await flushPromises();

      expect(wrapper.emitted('setSelectedContact')?.[0]?.[0]).toEqual({
        value: '+77014322114',
        action: 'create',
      });
    }
  );

  it('keeps email input mode for normal emails and digit-prefixed emails', async () => {
    const wrapper = mountSelector();
    const input = wrapper.get('input');

    await input.setValue('88user@example.com');
    await flushPromises();

    const tagInput = wrapper.findComponent({ name: 'TagInput' });
    expect(tagInput.props('type')).toBe('email');
    expect(wrapper.text()).toContain('88user@example.com');
  });
});

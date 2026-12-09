import { mount } from '@vue/test-utils';
import Input from './Input.vue';

describe('Input', () => {
  it('offers a flat accessible variant and emits live input', async () => {
    const wrapper = mount(Input, {
      props: { variant: 'flat', id: 'recipient', label: 'To', modelValue: '' },
    });
    const input = wrapper.find('input');
    expect(input.classes()).toContain('bg-transparent');
    expect(input.classes()).not.toContain('bg-n-alpha-black2');
    expect(input.classes()).not.toContain('outline-1');
    expect(wrapper.find('label').attributes('for')).toBe(
      input.attributes('id')
    );
    await input.setValue('person@example.test');
    expect(wrapper.emitted('update:modelValue')[0]).toEqual([
      'person@example.test',
    ]);
  });

  it('preserves the default outlined field', () => {
    const input = mount(Input).find('input');
    expect(input.classes()).toContain('outline-1');
    expect(input.classes()).toContain('bg-n-alpha-black2');
  });
});

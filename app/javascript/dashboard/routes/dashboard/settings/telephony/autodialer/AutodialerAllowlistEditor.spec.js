import { mount } from '@vue/test-utils';
import { describe, expect, it, vi } from 'vitest';
import AutodialerAllowlistEditor from './AutodialerAllowlistEditor.vue';

vi.mock('vue-i18n', () => ({
  useI18n: () => ({
    t: (key, params) => (params ? `${key}:${JSON.stringify(params)}` : key),
  }),
}));

const mountEditor = (props = {}) =>
  mount(AutodialerAllowlistEditor, {
    props: {
      modelValue: [],
      ...props,
    },
    global: {
      stubs: {
        Button: {
          props: ['label', 'disabled'],
          emits: ['click'],
          template:
            '<button type="button" :disabled="disabled" @click="$emit(\'click\')">{{ label }}</button>',
        },
      },
    },
  });

describe('AutodialerAllowlistEditor', () => {
  it('adds valid E.164 numbers and clears input', async () => {
    const wrapper = mountEditor({ modelValue: ['+77001112233'] });

    await wrapper
      .find('[data-testid="autodialer-allowlist-input"]')
      .setValue('+77019998877, +77025554433');
    await wrapper
      .find('[data-testid="autodialer-allowlist-add"]')
      .trigger('click');

    expect(wrapper.emitted('update:modelValue')[0][0]).toEqual([
      '+77001112233',
      '+77019998877',
      '+77025554433',
    ]);
  });

  it('rejects invalid non-E.164 numbers', async () => {
    const wrapper = mountEditor();

    await wrapper
      .find('[data-testid="autodialer-allowlist-input"]')
      .setValue('87001112233');
    await wrapper
      .find('[data-testid="autodialer-allowlist-add"]')
      .trigger('click');

    expect(wrapper.emitted('update:modelValue')).toBeUndefined();
    expect(
      wrapper.find('[data-testid="autodialer-allowlist-error"]').text()
    ).toContain('INVALID_FORMAT');
  });

  it('rejects duplicate numbers', async () => {
    const wrapper = mountEditor({ modelValue: ['+77001112233'] });

    await wrapper
      .find('[data-testid="autodialer-allowlist-input"]')
      .setValue('+77001112233');
    await wrapper
      .find('[data-testid="autodialer-allowlist-add"]')
      .trigger('click');

    expect(wrapper.emitted('update:modelValue')).toBeUndefined();
    expect(
      wrapper.find('[data-testid="autodialer-allowlist-error"]').text()
    ).toContain('DUPLICATE');
  });

  it('removes a number chip', async () => {
    const wrapper = mountEditor({
      modelValue: ['+77001112233', '+77019998877'],
    });

    const removeButtons = wrapper.findAll(
      '[data-testid="autodialer-allowlist-remove"]'
    );
    await removeButtons[0].trigger('click');

    expect(wrapper.emitted('update:modelValue')[0][0]).toEqual([
      '+77019998877',
    ]);
  });
});

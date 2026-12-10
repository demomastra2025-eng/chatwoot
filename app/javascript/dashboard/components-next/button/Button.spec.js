import { mount } from '@vue/test-utils';
import { describe, expect, it } from 'vitest';

import Button from './Button.vue';

describe('Button', () => {
  it('applies brand purple solid classes with dark mode AA violet surface', () => {
    const wrapper = mount(Button, {
      props: {
        color: 'brand',
        label: 'Launch campaign',
      },
    });

    const classes = wrapper.get('button').classes();
    expect(classes).toContain('bg-n-brand');
    expect(classes).toContain('dark:bg-n-violet-9');
    expect(classes).toContain('text-n-brand-contrast');
  });

  it('applies faded brand token classes for brand faded variant', () => {
    const wrapper = mount(Button, {
      props: {
        color: 'brand',
        variant: 'faded',
        label: 'Preview',
      },
    });

    const classes = wrapper.get('button').classes();
    expect(classes).toContain('bg-n-brand/10');
    expect(classes).toContain('text-n-brand');
  });

  it('keeps default solid button mapped to brand-solid contrast tokens', () => {
    const wrapper = mount(Button, {
      props: {
        label: 'Save',
      },
    });

    const classes = wrapper.get('button').classes();
    expect(classes).toContain('bg-n-brand-solid');
    expect(classes).toContain('text-n-brand-contrast');
  });
});

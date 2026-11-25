import { describe, expect, it } from 'vitest';
import { shallowMount } from '@vue/test-utils';

import MessageStatus from './MessageStatus.vue';
import { MESSAGE_STATUS } from './constants';

const mountStatus = status =>
  shallowMount(MessageStatus, {
    props: { status },
    global: {
      directives: {
        tooltip: {},
      },
      mocks: {
        $t: key => key,
      },
      stubs: {
        Icon: {
          name: 'Icon',
          props: ['icon'],
          template: '<span :data-icon="icon" />',
        },
      },
    },
  });

describe('MessageStatus', () => {
  it('uses adaptive text-n-blue-11 color for read double checkmarks', () => {
    const wrapper = mountStatus(MESSAGE_STATUS.READ);
    const icon = wrapper.find('[data-icon="i-lucide-check-check"]');

    expect(icon.exists()).toBe(true);
    expect(icon.classes()).toContain('text-n-blue-11');
    expect(icon.classes()).not.toContain('text-[#7EB6FF]');
  });

  it('uses text-n-slate-10 for sent and delivered checkmarks', () => {
    const sentIcon = mountStatus(MESSAGE_STATUS.SENT).find(
      '[data-icon="i-lucide-check"]'
    );
    const deliveredIcon = mountStatus(MESSAGE_STATUS.DELIVERED).find(
      '[data-icon="i-lucide-check-check"]'
    );

    expect(sentIcon.classes()).toContain('text-n-slate-10');
    expect(deliveredIcon.classes()).toContain('text-n-slate-10');
  });
});

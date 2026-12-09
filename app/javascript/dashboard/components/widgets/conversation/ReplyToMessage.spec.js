import { mount } from '@vue/test-utils';
import ReplyToMessage from './ReplyToMessage.vue';

const mountPreview = email =>
  mount(ReplyToMessage, {
    props: { email, message: { id: 1, content: 'Full subject' } },
    global: {
      mocks: { $t: key => key },
      directives: { tooltip: {} },
      stubs: {
        MessagePreview: { template: '<span>Full subject</span>' },
        'fluent-icon': true,
        Button: {
          emits: ['click'],
          template:
            '<button type="button" @click="$emit(\'click\', $event)">Dismiss</button>',
        },
      },
    },
  });

describe('ReplyToMessage', () => {
  it('keeps email context compact without repeating the subject and allows dismiss', async () => {
    const wrapper = mountPreview(true);
    expect(wrapper.text()).not.toContain('Full subject');
    expect(wrapper.text()).toContain('REPLYING_TO_EMAIL');
    expect(wrapper.classes()).not.toContain('bg-n-slate-9/10');
    await wrapper.find('button').trigger('click');
    expect(wrapper.emitted('dismiss')).toHaveLength(1);
  });

  it('preserves the quote preview for other channels', () => {
    const wrapper = mountPreview(false);
    expect(wrapper.text()).toContain('Full subject');
    expect(wrapper.text()).toContain('REPLYING_TO');
  });
});

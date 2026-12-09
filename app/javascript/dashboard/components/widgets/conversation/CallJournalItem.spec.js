import { mount } from '@vue/test-utils';
import { describe, expect, it, vi } from 'vitest';
import CallJournalItem from './CallJournalItem.vue';

vi.mock('vue-i18n', () => ({
  useI18n: () => ({ t: key => key, locale: { value: 'ru' } }),
}));

describe('CallJournalItem', () => {
  const mountItem = (call, isActive = false) =>
    mount(CallJournalItem, {
      props: { call, isActive },
      global: {
        stubs: {
          Avatar: {
            name: 'Avatar',
            props: ['name', 'src'],
            template: '<div data-testid="avatar-stub">{{ name }}</div>',
          },
        },
      },
    });

  it('renders missed inbound call details, duration, recording indicator, and emits select on click', async () => {
    const call = {
      id: 14629,
      message_id: 14629,
      conversation_id: 1295,
      communication_thread_id: 195,
      direction: 'inbound',
      status: 'no_answer',
      missed: true,
      duration_seconds: 65,
      has_recording: true,
      called_at: 1791017091,
      contact: {
        id: 10,
        name: 'Timur Bek',
        phone_number: '+77019998877',
        thumbnail: '',
      },
    };

    const wrapper = mountItem(call, true);
    const button = wrapper.get(
      '[data-testid="call-journal-item"][data-call-message-id="14629"]'
    );
    expect(button.attributes('data-call-missed')).toBe('true');
    expect(button.text()).toContain('Timur Bek');
    expect(button.text()).toContain('1:05');
    expect(button.text()).toContain('+77019998877');
    expect(wrapper.find('.i-lucide-mic').exists()).toBe(true);

    await button.trigger('click');
    expect(wrapper.emitted('select')).toEqual([[call]]);
  });
});

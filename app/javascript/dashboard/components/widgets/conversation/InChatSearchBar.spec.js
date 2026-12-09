import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { mount, flushPromises } from '@vue/test-utils';
import Input from 'dashboard/components-next/input/Input.vue';
import Button from 'dashboard/components-next/button/Button.vue';
import InChatSearchBar from './InChatSearchBar.vue';
import CommunicationThreadApi from 'dashboard/api/inbox/communicationThread';
import MessageApi from 'dashboard/api/inbox/message';
import {
  openInChatSearch,
  resetInChatSearch,
  useInChatSearch,
} from 'dashboard/composables/useInChatSearch';

vi.mock('vue-i18n', () => ({
  useI18n: () => ({ t: key => key }),
}));

vi.mock('dashboard/api/inbox/communicationThread', () => ({
  default: {
    searchMessages: vi.fn(),
  },
}));

vi.mock('dashboard/api/inbox/message', () => ({
  default: {
    searchMessages: vi.fn(),
  },
}));

describe('InChatSearchBar', () => {
  beforeEach(() => {
    vi.useFakeTimers();
    vi.clearAllMocks();
    resetInChatSearch();
  });

  afterEach(() => {
    vi.useRealTimers();
    resetInChatSearch();
    document.body.innerHTML = '';
  });

  it('uses compact catalog controls with separate non-overlapping icon, input and counter slots', async () => {
    openInChatSearch();
    const wrapper = mount(InChatSearchBar, { props: { chat: { id: 55 } } });
    await flushPromises();
    const input = wrapper.findComponent(Input);
    const icon = wrapper.find('[data-testid="in-chat-search-icon"]');
    expect(input.props('size')).toBe('sm');
    expect(input.props('customInputClass')).toBe('');
    expect(icon.element.parentElement).toBe(input.element.parentElement);
    expect(icon.classes()).toContain('shrink-0');
    expect(icon.classes()).not.toContain('absolute');
    expect(input.element.parentElement.classList.contains('flex')).toBe(true);
    expect(
      wrapper.find('[data-testid="in-chat-search-bar"]').classes()
    ).toContain('py-1');
    const buttons = wrapper.findAllComponents(Button);
    expect(buttons).toHaveLength(3);
    buttons.forEach(button => {
      expect(button.props()).toMatchObject({
        size: 'sm',
        variant: 'ghost',
        color: 'slate',
      });
      expect(button.attributes('type')).toBe('button');
      expect(button.attributes('aria-label')).toBeTruthy();
      expect(button.attributes('class')).not.toContain('!');
    });
    wrapper.unmount();
  });

  it('searches immediately on Enter, navigates with Enter and Shift+Enter, and closes on Escape', async () => {
    MessageApi.searchMessages.mockResolvedValue({
      data: {
        payload: [{ id: 1 }, { id: 2 }, { id: 3 }],
        meta: { total_count: 3 },
      },
    });
    openInChatSearch();
    const wrapper = mount(InChatSearchBar, { props: { chat: { id: 55 } } });
    await flushPromises();
    const input = wrapper.find('input[data-testid="in-chat-search-input"]');
    await input.setValue('поиск');
    await input.trigger('keydown', { key: 'Enter' });
    await flushPromises();
    expect(MessageApi.searchMessages).toHaveBeenCalledTimes(1);
    expect(wrapper.emitted('jumpToMatch').at(-1)[0].id).toBe(3);
    await input.trigger('keydown', { key: 'Enter' });
    expect(wrapper.emitted('jumpToMatch').at(-1)[0].id).toBe(2);
    await input.trigger('keydown', { key: 'Enter', shiftKey: true });
    expect(wrapper.emitted('jumpToMatch').at(-1)[0].id).toBe(3);
    await input.trigger('keydown', { key: 'Escape' });
    expect(wrapper.find('[data-testid="in-chat-search-bar"]').exists()).toBe(
      false
    );
    wrapper.unmount();
  });

  it('opens on Ctrl+F, searches server-side on communication thread, and navigates matches with ▲ ▼', async () => {
    CommunicationThreadApi.searchMessages.mockResolvedValue({
      data: {
        payload: [
          { id: 101, conversation_id: 1, match_source: 'content' },
          { id: 202, conversation_id: 2, match_source: 'audio_transcript' },
          { id: 303, conversation_id: 1, match_source: 'call_transcript' },
        ],
        meta: { total_count: 3, truncated: false, query: 'заказ' },
      },
    });

    const wrapper = mount(InChatSearchBar, {
      props: {
        chat: { id: 602, is_communication_thread: true },
      },
      attachTo: document.body,
    });

    expect(wrapper.find('[data-testid="in-chat-search-bar"]').exists()).toBe(
      false
    );

    window.dispatchEvent(
      new KeyboardEvent('keydown', {
        key: 'f',
        ctrlKey: true,
        cancelable: true,
      })
    );
    await flushPromises();

    expect(wrapper.find('[data-testid="in-chat-search-bar"]').exists()).toBe(
      true
    );

    const input = wrapper.find('input[data-testid="in-chat-search-input"]');
    expect(document.activeElement).toBe(input.element);
    await input.setValue('заказ');
    vi.advanceTimersByTime(250);
    await flushPromises();

    expect(CommunicationThreadApi.searchMessages).toHaveBeenCalledWith(
      602,
      { q: 'заказ' },
      expect.objectContaining({ signal: expect.any(AbortSignal) })
    );
    expect(wrapper.find('[data-testid="in-chat-search-counter"]').text()).toBe(
      '1 / 3'
    );
    expect(wrapper.emitted('jumpToMatch')[0][0].id).toBe(303);
    expect(useInChatSearch().activeSearchMatchId.value).toBe('303');

    await wrapper.find('[data-testid="in-chat-search-prev"]').trigger('click');
    expect(wrapper.find('[data-testid="in-chat-search-counter"]').text()).toBe(
      '2 / 3'
    );
    expect(wrapper.emitted('jumpToMatch')[1][0].id).toBe(202);
    expect(useInChatSearch().activeSearchMatchId.value).toBe('202');

    await wrapper.find('[data-testid="in-chat-search-prev"]').trigger('click');
    expect(wrapper.find('[data-testid="in-chat-search-counter"]').text()).toBe(
      '3 / 3'
    );
    expect(wrapper.emitted('jumpToMatch')[2][0].id).toBe(101);

    await wrapper.find('[data-testid="in-chat-search-next"]').trigger('click');
    expect(wrapper.find('[data-testid="in-chat-search-counter"]').text()).toBe(
      '2 / 3'
    );
    expect(wrapper.emitted('jumpToMatch')[3][0].id).toBe(202);

    await wrapper.find('[data-testid="in-chat-search-close"]').trigger('click');
    expect(wrapper.find('[data-testid="in-chat-search-bar"]').exists()).toBe(
      false
    );
    expect(useInChatSearch().inChatSearchQuery.value).toBe('');
    wrapper.unmount();
  });

  it('searches standard conversation endpoint, displays 0 / 0 and truncated counter, and skips Ctrl+F inside modals', async () => {
    const modal = document.createElement('div');
    modal.setAttribute('role', 'dialog');
    modal.setAttribute('aria-modal', 'true');
    document.body.appendChild(modal);

    const wrapper = mount(InChatSearchBar, {
      props: {
        chat: { id: 55, is_communication_thread: false },
      },
      attachTo: document.body,
    });

    window.dispatchEvent(
      new KeyboardEvent('keydown', {
        key: 'f',
        ctrlKey: true,
        cancelable: true,
      })
    );
    await flushPromises();
    expect(wrapper.find('[data-testid="in-chat-search-bar"]').exists()).toBe(
      false
    );

    modal.remove();
    openInChatSearch();
    await flushPromises();

    MessageApi.searchMessages.mockResolvedValueOnce({
      data: {
        payload: [],
        meta: { total_count: 0, truncated: false, query: 'нет' },
      },
    });

    await wrapper
      .find('input[data-testid="in-chat-search-input"]')
      .setValue('нет');
    vi.advanceTimersByTime(250);
    await flushPromises();
    expect(wrapper.find('[data-testid="in-chat-search-counter"]').text()).toBe(
      '0 / 0'
    );

    MessageApi.searchMessages.mockResolvedValueOnce({
      data: {
        payload: [
          { id: 10, conversation_id: 55, match_source: 'content' },
          { id: 11, conversation_id: 55, match_source: 'content' },
        ],
        meta: { total_count: 250, truncated: true, query: 'да' },
      },
    });
    await wrapper
      .find('input[data-testid="in-chat-search-input"]')
      .setValue('да');
    vi.advanceTimersByTime(250);
    await flushPromises();
    expect(wrapper.find('[data-testid="in-chat-search-counter"]').text()).toBe(
      '1 / 2+'
    );

    wrapper.unmount();
  });

  it('opens on Russian/Kazakh keyboard layout (code: KeyF), respects modals on Escape, and retries on Enter after error', async () => {
    const wrapper = mount(InChatSearchBar, {
      props: {
        chat: { id: 77, is_communication_thread: true },
      },
      attachTo: document.body,
    });

    window.dispatchEvent(
      new KeyboardEvent('keydown', {
        key: 'а',
        code: 'KeyF',
        ctrlKey: true,
        cancelable: true,
      })
    );
    await flushPromises();
    expect(wrapper.find('[data-testid="in-chat-search-bar"]').exists()).toBe(
      true
    );

    const dialog = document.createElement('dialog');
    dialog.setAttribute('open', '');
    document.body.appendChild(dialog);
    window.dispatchEvent(
      new KeyboardEvent('keydown', { key: 'Escape', cancelable: true })
    );
    await flushPromises();
    expect(wrapper.find('[data-testid="in-chat-search-bar"]').exists()).toBe(
      true
    );
    dialog.remove();

    CommunicationThreadApi.searchMessages.mockRejectedValueOnce(
      new Error('Network fail')
    );
    const input = wrapper.find('input[data-testid="in-chat-search-input"]');
    await input.setValue('повтор');
    vi.advanceTimersByTime(250);
    await flushPromises();
    expect(wrapper.find('[data-testid="in-chat-search-error"]').exists()).toBe(
      true
    );

    CommunicationThreadApi.searchMessages.mockResolvedValueOnce({
      data: {
        payload: [{ id: 888, conversation_id: 1, match_source: 'content' }],
        meta: { total_count: 1, truncated: false, query: 'повтор' },
      },
    });
    await input.trigger('keydown', { key: 'Enter' });
    await flushPromises();
    expect(wrapper.find('[data-testid="in-chat-search-counter"]').text()).toBe(
      '1 / 1'
    );

    wrapper.unmount();
  });
});

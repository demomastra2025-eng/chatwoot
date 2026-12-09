import { ref } from 'vue';
import { mount } from '@vue/test-utils';
import { describe, expect, it, vi } from 'vitest';
import { ORIENTATION } from './constants';

const mockContext = {
  id: ref(101),
  conversationId: ref(55),
  contentAttributes: ref({}),
  currentUserId: ref(15),
  canReact: ref(true),
  orientation: ref(ORIENTATION.LEFT),
};

const mockStore = {
  getters: {
    getSelectedChat: {
      messages: [
        {
          content_attributes: {
            group_sender: {
              id: '148055071',
              name: 'Yerman Abdulov',
              username: 'abduloverman',
            },
          },
        },
      ],
    },
  },
  dispatch: vi.fn(),
};

vi.mock('./provider.js', () => ({
  useMessageContext: () => mockContext,
}));

vi.mock('dashboard/composables/store', () => ({
  useStore: () => mockStore,
}));

vi.mock('dashboard/composables', () => ({
  useAlert: vi.fn(),
}));

vi.mock('vue-i18n', () => ({
  useI18n: () => ({ t: key => key }),
}));

import MessageReactions from './MessageReactions.vue';

describe('MessageReactions tooltip', () => {
  it('shows resolved Telegram group reaction author names on hover', async () => {
    mockContext.orientation.value = ORIENTATION.LEFT;
    mockContext.contentAttributes.value = {
      telegram_reactions: {
        results: [{ count: 2, chosen: false, reaction: { emoji: '👍' } }],
        recent_reactions: [
          {
            peer_id: { type: 'user', id: '148055071' },
            reaction: { type: 'emoji', emoji: '👍' },
          },
          {
            peer_id: { type: 'user', id: '200002' },
            user_name: 'Асет',
            reaction: { type: 'emoji', emoji: '👍' },
          },
        ],
      },
    };

    const wrapper = mount(MessageReactions, {
      global: {
        stubs: {
          AppleEmoji: {
            props: ['emoji'],
            template: '<span>{{ emoji }}</span>',
          },
        },
      },
    });

    expect(wrapper.find('[data-testid="reaction-tooltip"]').exists()).toBe(
      false
    );

    const pillWrapper = wrapper.get('[data-testid="reaction-pill"]').element
      .parentElement;
    await wrapper.find('.relative.inline-flex').trigger('mouseenter');

    const tooltip = wrapper.get('[data-testid="reaction-tooltip"]');
    expect(tooltip.text()).toContain('Yerman Abdulov');
    expect(tooltip.text()).toContain('Асет');
    expect(tooltip.text()).not.toContain('148055071');
    expect(tooltip.classes()).toContain('ltr:left-0');
    expect(pillWrapper).toBeTruthy();

    await wrapper.find('.relative.inline-flex').trigger('mouseleave');
    expect(wrapper.find('[data-testid="reaction-tooltip"]').exists()).toBe(
      false
    );
  });

  it('shows WhatsApp group reaction authors on hover and aligns right on outgoing messages', async () => {
    mockContext.orientation.value = ORIENTATION.RIGHT;
    mockContext.contentAttributes.value = {
      whatsapp_reactions: {
        '77015551122@s.whatsapp.net': {
          emoji: '🔥',
          user_name: 'Динара',
        },
        business: {
          emoji: '🔥',
          user_id: 15,
          user_name: 'Айгерим',
        },
      },
    };

    const wrapper = mount(MessageReactions, {
      global: {
        stubs: {
          AppleEmoji: {
            props: ['emoji'],
            template: '<span>{{ emoji }}</span>',
          },
        },
      },
    });

    await wrapper.find('.relative.inline-flex').trigger('mouseenter');

    const tooltip = wrapper.get('[data-testid="reaction-tooltip"]');
    expect(tooltip.text()).toContain('Динара');
    expect(tooltip.text()).toContain('Айгерим');
    expect(tooltip.classes()).toContain('ltr:right-0');
  });
});

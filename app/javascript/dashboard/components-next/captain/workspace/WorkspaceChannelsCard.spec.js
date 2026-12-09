import { describe, expect, it, vi, beforeEach } from 'vitest';
import { flushPromises, mount } from '@vue/test-utils';
import { createI18n } from 'vue-i18n';
import ruIntegrations from 'dashboard/i18n/locale/ru/integrations.json';

const mocks = vi.hoisted(() => ({
  get: vi.fn(),
  update: vi.fn(),
  alert: vi.fn(),
}));

vi.mock('dashboard/api/captain/channelMatrix', () => ({
  default: {
    get: mocks.get,
    update: mocks.update,
  },
}));

vi.mock('dashboard/composables', () => ({
  useAlert: mocks.alert,
}));

import WorkspaceChannelsCard from './WorkspaceChannelsCard.vue';

const mountCard = (props = {}) => {
  const i18n = createI18n({
    legacy: false,
    locale: 'ru',
    messages: { ru: ruIntegrations },
  });

  return mount(WorkspaceChannelsCard, {
    props: {
      canEdit: true,
      accountId: '530',
      replyTimeMode: 'always',
      ...props,
    },
    global: {
      plugins: [i18n],
      stubs: {
        Icon: { template: '<i />' },
        Switch: {
          props: ['modelValue', 'disabled'],
          emits: ['update:modelValue'],
          template:
            '<button type="button" role="switch" :aria-checked="String(modelValue)" :disabled="disabled" @click="$emit(\'update:modelValue\', !modelValue)" />',
        },
      },
    },
  });
};

describe('WorkspaceChannelsCard', () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  it('renders channels in a compact 2-column grid, filters out Voice, and updates summary immediately on toggle', async () => {
    mocks.get.mockResolvedValue({
      data: {
        channels: [
          {
            inbox_id: 1,
            name: 'WhatsApp Main',
            channel_type: 'Channel::WhatsappWeb',
            ai_enabled: true,
          },
          {
            inbox_id: 2,
            name: 'Telegram Bot',
            channel_type: 'Channel::Telegram',
            ai_enabled: false,
          },
          {
            inbox_id: 3,
            name: 'Voice Line',
            channel_type: 'Channel::Voice',
            ai_enabled: true,
          },
        ],
      },
    });
    mocks.update.mockResolvedValue({
      data: {
        channels: [
          {
            inbox_id: 1,
            name: 'WhatsApp Main',
            channel_type: 'Channel::WhatsappWeb',
            ai_enabled: true,
          },
          {
            inbox_id: 2,
            name: 'Telegram Bot',
            channel_type: 'Channel::Telegram',
            ai_enabled: true,
          },
        ],
      },
    });

    const wrapper = mountCard();
    await flushPromises();

    const grid = wrapper.get('[data-testid="workspace-channels-grid"]');
    expect(grid.classes()).toContain('sm:grid-cols-2');
    expect(
      wrapper.findAll('[data-testid="workspace-channel-card"]')
    ).toHaveLength(2);
    expect(
      wrapper.get('[data-testid="workspace-channels-summary"]').text()
    ).toBe('Подключён 1 канал. Режим Всегда');

    const switches = wrapper.findAll(
      '[data-testid="workspace-channel-switch"]'
    );
    await switches[1].trigger('click');

    // Immediate optimistic update before server response resolves
    expect(
      wrapper.get('[data-testid="workspace-channels-summary"]').text()
    ).toBe('Подключено 2 канала. Режим Всегда');
    await flushPromises();

    expect(mocks.update).toHaveBeenCalledWith({
      channels: [{ inbox_id: 2, ai_enabled: true }],
    });
    expect(wrapper.emitted('saved')?.at(-1)?.[0]).toMatchObject({
      connectedCount: 2,
      totalCount: 2,
    });
  });

  it('reverts optimistic switch state and alerts when save fails', async () => {
    mocks.get.mockResolvedValue({
      data: {
        channels: [
          {
            inbox_id: 1,
            name: 'WhatsApp Main',
            channel_type: 'Channel::WhatsappWeb',
            ai_enabled: true,
          },
        ],
      },
    });
    mocks.update.mockRejectedValue(new Error('500'));

    const wrapper = mountCard();
    await flushPromises();

    expect(
      wrapper.get('[data-testid="workspace-channels-grid"]').classes()
    ).not.toContain('sm:grid-cols-2');

    await wrapper
      .get('[data-testid="workspace-channel-switch"]')
      .trigger('click');
    await flushPromises();

    expect(
      wrapper.get('[data-testid="workspace-channels-summary"]').text()
    ).toBe('Подключён 1 канал. Режим Всегда');
    expect(mocks.alert).toHaveBeenCalled();
  });
});

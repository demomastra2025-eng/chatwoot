import { flushPromises, mount } from '@vue/test-utils';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import EmailSyncButton from './EmailSyncButton.vue';
import InboxesAPI from 'dashboard/api/inboxes';

const alertMock = vi.hoisted(() => vi.fn());

vi.mock('dashboard/api/inboxes', () => ({
  default: {
    syncEmails: vi.fn(),
  },
}));

vi.mock('dashboard/composables', () => ({
  useAlert: alertMock,
}));

vi.mock('vue-i18n', () => ({
  useI18n: () => ({
    t: (key, params) =>
      params?.seconds !== undefined ? `${key}:${params.seconds}` : key,
  }),
}));

const mountButton = (props = {}) =>
  mount(EmailSyncButton, {
    props: {
      inboxId: 42,
      ...props,
    },
    global: {
      directives: {
        tooltip: {},
      },
      stubs: {
        NextButton: {
          props: [
            'isLoading',
            'disabled',
            'icon',
            'ariaLabel',
            'size',
            'variant',
            'color',
          ],
          emits: ['click'],
          template: `<button data-testid="email-sync-button" :disabled="disabled" :data-loading="isLoading" :data-size="size" :data-variant="variant" :data-color="color" :aria-label="ariaLabel" @click="$emit('click')"><slot name="icon" />sync</button>`,
        },
      },
    },
  });

describe('EmailSyncButton', () => {
  beforeEach(() => {
    vi.useFakeTimers();
    vi.clearAllMocks();
  });

  afterEach(() => {
    vi.useRealTimers();
  });

  it('triggers sync, enforces 10s cooldown, and re-enables after cooldown expires', async () => {
    InboxesAPI.syncEmails.mockResolvedValue({
      data: { status: 'queued', cooldown_seconds: 10 },
    });

    const wrapper = mountButton();
    const button = wrapper.find('[data-testid="email-sync-button"]');

    expect(button.attributes('disabled')).toBeUndefined();
    await button.trigger('click');
    await flushPromises();

    expect(InboxesAPI.syncEmails).toHaveBeenCalledWith(42);
    expect(alertMock).toHaveBeenCalledWith('CONVERSATION.EMAIL_SYNC.QUEUED');
    expect(button.attributes('disabled')).toBeDefined();
    expect(button.attributes('aria-label')).toBe(
      'CONVERSATION.EMAIL_SYNC.COOLDOWN_TOOLTIP:10'
    );

    vi.advanceTimersByTime(10_000);
    await flushPromises();

    expect(button.attributes('disabled')).toBeUndefined();
    expect(button.attributes('aria-label')).toBe(
      'CONVERSATION.EMAIL_SYNC.BUTTON_TOOLTIP'
    );
  });

  it('shows already_running feedback when a sync is in flight', async () => {
    InboxesAPI.syncEmails.mockResolvedValue({
      data: { status: 'already_running' },
    });

    const wrapper = mountButton();
    await wrapper.find('[data-testid="email-sync-button"]').trigger('click');
    await flushPromises();

    expect(alertMock).toHaveBeenCalledWith(
      'CONVERSATION.EMAIL_SYNC.ALREADY_RUNNING'
    );
    expect(
      wrapper.find('[data-testid="email-sync-button"]').attributes('disabled')
    ).toBeUndefined();
  });

  it('handles HTTP 429 rate limit using server retry_after countdown', async () => {
    InboxesAPI.syncEmails.mockRejectedValue({
      response: {
        status: 429,
        data: { status: 'rate_limited', retry_after: 7 },
      },
    });

    const wrapper = mountButton();
    const button = wrapper.find('[data-testid="email-sync-button"]');
    await button.trigger('click');
    await flushPromises();

    expect(alertMock).toHaveBeenCalledWith(
      'CONVERSATION.EMAIL_SYNC.RATE_LIMITED:7'
    );
    expect(button.attributes('disabled')).toBeDefined();
    expect(button.attributes('aria-label')).toBe(
      'CONVERSATION.EMAIL_SYNC.COOLDOWN_TOOLTIP:7'
    );
  });

  it('does not treat a non-queued 2xx payload as queued sync', async () => {
    InboxesAPI.syncEmails.mockResolvedValue({
      data: { id: 42, deleting: true },
    });

    const wrapper = mountButton();
    const button = wrapper.find('[data-testid="email-sync-button"]');
    await button.trigger('click');
    await flushPromises();

    expect(alertMock).toHaveBeenCalledWith('CONVERSATION.EMAIL_SYNC.ERROR');
    expect(button.attributes('disabled')).toBeUndefined();
  });

  it('shows server error without starting cooldown on HTTP 422 pending deletion', async () => {
    InboxesAPI.syncEmails.mockRejectedValue({
      response: {
        status: 422,
        data: {
          status: 'pending_deletion',
          error: 'This inbox is scheduled for deletion and cannot sync emails.',
        },
      },
    });

    const wrapper = mountButton();
    const button = wrapper.find('[data-testid="email-sync-button"]');
    await button.trigger('click');
    await flushPromises();

    expect(alertMock).toHaveBeenCalledWith(
      'This inbox is scheduled for deletion and cannot sync emails.'
    );
    expect(button.attributes('disabled')).toBeUndefined();
  });

  it('renders a compact xs faded slate button with a 12px icon and native rounding', () => {
    const wrapper = mountButton();
    const button = wrapper.get('[data-testid="email-sync-button"]');

    expect(button.attributes('data-size')).toBe('xs');
    expect(button.attributes('data-variant')).toBe('faded');
    expect(button.attributes('data-color')).toBe('slate');
    expect(button.classes()).not.toContain('!rounded-xl');
    expect(button.find('.i-lucide-refresh-cw.size-3').exists()).toBe(true);
  });
});

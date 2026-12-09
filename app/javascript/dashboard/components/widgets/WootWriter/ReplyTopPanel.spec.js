import { shallowMount } from '@vue/test-utils';
import { ref } from 'vue';
import { beforeEach, describe, expect, it, vi } from 'vitest';

import ReplyTopPanel from './ReplyTopPanel.vue';
import { REPLY_EDITOR_MODES } from './constants';

vi.mock('dashboard/composables/useKeyboardEvents', () => ({
  useKeyboardEvents: vi.fn(),
}));

const captainTextImprovementEnabled = ref(true);

vi.mock('dashboard/composables/useCaptain', () => ({
  useCaptain: () => ({
    captainTasksEnabled: ref(true),
    captainTextImprovementEnabled,
  }),
}));

vi.mock('dashboard/composables', () => ({
  useTrack: vi.fn(),
}));

const NextButtonStub = {
  name: 'NextButton',
  props: ['icon'],
  template: '<button type="button" :data-icon="icon" />',
};

const mountComponent = props =>
  shallowMount(ReplyTopPanel, {
    props: {
      mode: REPLY_EDITOR_MODES.REPLY,
      conversationId: 1,
      ...props,
    },
    global: {
      stubs: {
        NextButton: NextButtonStub,
        EditorModeToggle: true,
        CopilotMenuBar: true,
      },
    },
  });

describe('ReplyTopPanel', () => {
  beforeEach(() => {
    captainTextImprovementEnabled.value = true;
  });

  it('shows the Captain copilot menu trigger with OneLink iris AI accent styling by default', () => {
    const wrapper = mountComponent();
    const sparkleButton = wrapper.find('[data-icon="i-ph-sparkle-fill"]');

    expect(sparkleButton.exists()).toBe(true);
    expect(sparkleButton.attributes('slate')).toBeUndefined();
    expect(sparkleButton.classes()).toEqual(
      expect.arrayContaining([
        '!text-n-iris-10',
        'hover:enabled:!text-n-iris-11',
        'hover:enabled:!bg-n-iris-3/60',
        'focus-visible:!bg-n-iris-3/60',
      ])
    );
  });

  it('can hide the Captain copilot menu trigger and never renders the popout expand button', () => {
    const wrapper = mountComponent({ showCopilotActions: false });

    expect(wrapper.find('[data-icon="i-ph-sparkle-fill"]').exists()).toBe(
      false
    );
    expect(wrapper.find('[data-icon="i-lucide-maximize-2"]').exists()).toBe(
      false
    );
  });

  it('hides the AI writing tools when an admin switched text improvement off', () => {
    captainTextImprovementEnabled.value = false;

    const wrapper = mountComponent();

    expect(wrapper.find('[data-icon="i-ph-sparkle-fill"]').exists()).toBe(
      false
    );
    expect(wrapper.find('[data-icon="i-lucide-maximize-2"]').exists()).toBe(
      false
    );
  });

  it('preserves gap-2 on the action toolbar for non-email channels and uses gap-1.5 when collapse button is shown', () => {
    const nonEmailWrapper = mountComponent({ showCollapseButton: false });
    const nonEmailToolbar = nonEmailWrapper.find('.flex.items-center.gap-2');
    expect(nonEmailToolbar.exists()).toBe(true);
    expect(nonEmailWrapper.find('.flex.items-center.gap-1\\.5').exists()).toBe(
      false
    );

    const emailWrapper = mountComponent({ showCollapseButton: true });
    expect(emailWrapper.find('.flex.items-center.gap-1\\.5').exists()).toBe(
      true
    );
  });
});

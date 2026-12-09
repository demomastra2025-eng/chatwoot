import { describe, expect, it } from 'vitest';
import { createI18n } from 'vue-i18n';
import { mount } from '@vue/test-utils';

import ru from 'dashboard/i18n/locale/ru/integrations.json';
import en from 'dashboard/i18n/locale/en/integrations.json';
import kk from 'dashboard/i18n/locale/kk/integrations.json';
import WorkspaceCommandCenter from './WorkspaceCommandCenter.vue';

const mountCenter = (props = {}, { locale = 'ru', slots = {} } = {}) => {
  const i18n = createI18n({
    legacy: false,
    locale,
    messages: { ru, en, kk },
  });

  return mount(WorkspaceCommandCenter, {
    props: {
      active: true,
      hasAgents: true,
      canEdit: true,
      toggling: false,
      togglingTarget: null,
      transition: null,
      ...props,
    },
    slots,
    global: { plugins: [i18n] },
  });
};

describe('WorkspaceCommandCenter', () => {
  it('renders active power button, centered status, and schedule slot', () => {
    const wrapper = mountCenter(
      { active: true },
      {
        slots: {
          schedule: '<div data-testid="schedule-slot">Schedule</div>',
        },
      }
    );

    const button = wrapper.get('[data-testid="workspace-power-button"]');
    expect(button.classes()).toContain('power-btn--active');
    expect(button.attributes('aria-pressed')).toBe('true');
    expect(wrapper.get('[data-testid="workspace-command-status"]').text()).toBe(
      'ИИ-агент активен'
    );
    expect(wrapper.find('[data-testid="schedule-slot"]').exists()).toBe(true);
    expect(
      wrapper.find('[data-testid="workspace-process-feed"]').exists()
    ).toBe(false);
  });

  it('renders inactive graphite state and emits toggleActive on click', async () => {
    const wrapper = mountCenter({ active: false });

    const button = wrapper.get('[data-testid="workspace-power-button"]');
    expect(button.classes()).toContain('power-btn--inactive');
    expect(button.attributes('aria-pressed')).toBe('false');
    expect(wrapper.get('[data-testid="workspace-command-status"]').text()).toBe(
      'ИИ-агент выключен'
    );

    await button.trigger('click');
    expect(wrapper.emitted('toggleActive')).toEqual([[true]]);
  });

  it('disables power button for non-admins or without agents', async () => {
    const readOnly = mountCenter({ canEdit: false });
    expect(
      readOnly
        .get('[data-testid="workspace-power-button"]')
        .attributes('disabled')
    ).toBeDefined();

    const empty = mountCenter({ hasAgents: false });
    expect(
      empty.get('[data-testid="workspace-power-button"]').attributes('disabled')
    ).toBeDefined();
  });

  it('shows smooth loading ring and in-flight step while toggling', () => {
    const wrapper = mountCenter({
      active: true,
      toggling: true,
      togglingTarget: false,
    });

    expect(
      wrapper.find('[data-testid="workspace-power-loading-ring"]').exists()
    ).toBe(true);
    expect(wrapper.get('[data-testid="workspace-command-status"]').text()).toBe(
      'Выключение ИИ-агента'
    );
    expect(
      wrapper.get('[data-testid="workspace-process-step-stop_agent"]').text()
    ).toContain('Остановка ИИ-агента');
  });

  it('renders real disable transition steps with proper Russian pluralization', () => {
    const wrapper = mountCenter({
      active: false,
      transition: {
        action: 'disabled',
        transferred_conversations_count: 4,
        active_channels_count: 2,
        reply_time_mode: 'always',
        steps: [
          { key: 'stop_agent', status: 'completed' },
          { key: 'transfer_conversations', status: 'completed', count: 4 },
          { key: 'handoff_channels', status: 'completed', count: 2 },
          { key: 'agent_disabled', status: 'completed' },
        ],
      },
    });

    expect(
      wrapper.get('[data-testid="workspace-process-step-stop_agent"]').text()
    ).toBe('Остановка ИИ-агента');
    expect(
      wrapper
        .get(
          '[data-testid="workspace-process-step-detail-transfer_conversations"]'
        )
        .text()
    ).toBe('Переведено 4 диалога');
    expect(
      wrapper
        .get('[data-testid="workspace-process-step-detail-handoff_channels"]')
        .text()
    ).toBe('Передано 2 канала');
    expect(
      wrapper
        .get('[data-testid="workspace-process-step-agent_disabled"]')
        .text()
    ).toBe('ИИ-агент выключен');
  });

  it('reports the pending handoff as queued without a completed count', () => {
    const wrapper = mountCenter({
      active: false,
      transition: {
        action: 'disabled',
        transferred_conversations_count: null,
        steps: [{ key: 'transfer_conversations', status: 'queued' }],
      },
    });

    const handoff = wrapper.get(
      '[data-testid="workspace-process-step-transfer_conversations"]'
    );
    expect(handoff.text()).toContain('Диалоги в очереди на передачу');
    expect(handoff.find('.i-lucide-check-circle-2').exists()).toBe(false);
  });

  it('renders zero-conversations disable text cleanly in ru, en, and kk without forbidden punctuation', () => {
    const forbidden = /[:—–()«»]/;
    const cases = [
      {
        locale: 'ru',
        expectedZero: 'Активных диалогов в статусе ИИ нет',
        expectedStatus: 'ИИ-агент выключен',
      },
      {
        locale: 'en',
        expectedZero: 'No active conversations in AI status',
        expectedStatus: 'AI agent is off',
      },
      {
        locale: 'kk',
        expectedZero: 'ЖИ күйінде белсенді диалог жоқ',
        expectedStatus: 'ЖИ-агент өшірулі',
      },
    ];

    cases.forEach(({ locale, expectedZero, expectedStatus }) => {
      const wrapper = mountCenter(
        {
          active: false,
          transition: {
            action: 'disabled',
            transferred_conversations_count: 0,
            active_channels_count: 1,
            reply_time_mode: 'always',
            steps: [
              { key: 'stop_agent', status: 'completed' },
              { key: 'transfer_conversations', status: 'completed', count: 0 },
              { key: 'handoff_channels', status: 'completed', count: 1 },
              { key: 'agent_disabled', status: 'completed' },
            ],
          },
        },
        { locale }
      );

      expect(
        wrapper.get('[data-testid="workspace-command-status"]').text()
      ).toBe(expectedStatus);
      expect(
        wrapper
          .get(
            '[data-testid="workspace-process-step-detail-transfer_conversations"]'
          )
          .text()
      ).toBe(expectedZero);
      expect(forbidden.test(wrapper.text())).toBe(false);
    });
  });

  it('renders real enable transition steps across ru, en, and kk without forbidden punctuation', () => {
    const forbidden = /[:—–()«»]/;

    ['ru', 'en', 'kk'].forEach(locale => {
      const wrapper = mountCenter(
        {
          active: true,
          transition: {
            action: 'enabled',
            transferred_conversations_count: 0,
            active_channels_count: 3,
            reply_time_mode: 'working_hours',
            steps: [
              {
                key: 'check_channels',
                status: 'completed',
                count: 3,
                reply_time_mode: 'working_hours',
              },
              { key: 'start_agent', status: 'completed' },
              { key: 'enable_intake', status: 'completed' },
              { key: 'agent_enabled', status: 'completed' },
            ],
          },
        },
        { locale }
      );

      expect(
        wrapper
          .find('[data-testid="workspace-process-step-check_channels"]')
          .exists()
      ).toBe(true);
      expect(
        wrapper
          .find('[data-testid="workspace-process-step-start_agent"]')
          .exists()
      ).toBe(true);
      expect(
        wrapper
          .find('[data-testid="workspace-process-step-enable_intake"]')
          .exists()
      ).toBe(true);
      expect(
        wrapper
          .find('[data-testid="workspace-process-step-agent_enabled"]')
          .exists()
      ).toBe(true);
      expect(forbidden.test(wrapper.text())).toBe(false);
    });
  });

  it('uses corporate purple active ring and keeps scoped styles free of :global(.dark)', async () => {
    const fs = await import('node:fs');
    const path = await import('node:path');
    const sfcSource = fs.readFileSync(
      path.resolve(__dirname, './WorkspaceCommandCenter.vue'),
      'utf8'
    );
    const scopedBlock =
      sfcSource.match(/<style scoped>[\s\S]*?<\/style>/)?.[0] || '';
    expect(scopedBlock).not.toContain(':global(.dark)');
    expect(scopedBlock).toContain('#5b45c2');
    expect(scopedBlock).toContain('#6e56cf');
    expect(scopedBlock).toContain('#866ee8');
    expect(scopedBlock).toContain('#eef0f4');
    expect(sfcSource).toContain(
      '.dark .workspace-power-btn.workspace-power-btn--inactive'
    );

    const wrapper = mountCenter({
      active: true,
      toggling: true,
      togglingTarget: false,
    });
    const loadingRing = wrapper.get(
      '[data-testid="workspace-power-loading-ring"]'
    );
    expect(loadingRing.html()).toContain('#6E56CF');
  });

  it('updates check_channels reply mode immediately when replyTimeMode changes while active', async () => {
    const forbidden = /[:—–()«»]/;
    const wrapper = mountCenter(
      {
        active: true,
        replyTimeMode: 'always',
        transition: {
          action: 'enabled',
          transferred_conversations_count: 0,
          active_channels_count: 3,
          reply_time_mode: 'always',
          steps: [
            {
              key: 'check_channels',
              status: 'completed',
              count: 3,
              reply_time_mode: 'always',
            },
            { key: 'start_agent', status: 'completed' },
            { key: 'enable_intake', status: 'completed' },
            { key: 'agent_enabled', status: 'completed' },
          ],
        },
      },
      { locale: 'ru' }
    );

    const detail = () =>
      wrapper
        .get('[data-testid="workspace-process-step-detail-check_channels"]')
        .text();

    expect(detail()).toBe('Подключено 3 канала. Режим Всегда');
    expect(forbidden.test(detail())).toBe(false);

    await wrapper.setProps({ replyTimeMode: 'working_hours' });
    expect(detail()).toBe('Подключено 3 канала. Режим В рабочее время');
    expect(forbidden.test(detail())).toBe(false);

    await wrapper.setProps({ replyTimeMode: 'outside_working_hours' });
    expect(detail()).toBe('Подключено 3 канала. Режим Вне рабочего времени');
    expect(forbidden.test(detail())).toBe(false);
  });

  it('updates check_channels connected count immediately when connectedChannelsCount changes', async () => {
    const wrapper = mountCenter(
      {
        active: true,
        replyTimeMode: 'always',
        connectedChannelsCount: 3,
        transition: {
          action: 'enabled',
          steps: [
            {
              key: 'check_channels',
              status: 'completed',
              count: 3,
              reply_time_mode: 'always',
            },
          ],
        },
      },
      { locale: 'ru' }
    );

    const detail = () =>
      wrapper
        .get('[data-testid="workspace-process-step-detail-check_channels"]')
        .text();

    expect(detail()).toBe('Подключено 3 канала. Режим Всегда');

    await wrapper.setProps({ connectedChannelsCount: 1 });
    expect(detail()).toBe('Подключён 1 канал. Режим Всегда');

    await wrapper.setProps({ connectedChannelsCount: 0 });
    expect(detail()).toBe('Подключённых каналов нет. Режим Всегда');
  });
});

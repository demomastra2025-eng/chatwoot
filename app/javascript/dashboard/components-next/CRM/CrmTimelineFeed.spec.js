import { afterEach, describe, expect, it, vi } from 'vitest';
import { shallowMount } from '@vue/test-utils';

import enCrm from 'dashboard/i18n/locale/en/crm.json';
import kkCrm from 'dashboard/i18n/locale/kk/crm.json';
import ruCrm from 'dashboard/i18n/locale/ru/crm.json';
import CrmTimelineFeed from './CrmTimelineFeed.vue';

const { i18nState } = vi.hoisted(() => ({
  i18nState: {
    messages: null,
  },
}));

const resolveMessage = (messages, key, params = {}) => {
  if (!messages) return key;
  const template = key
    .split('.')
    .reduce(
      (acc, part) => (acc && acc[part] !== undefined ? acc[part] : null),
      messages
    );
  if (typeof template !== 'string') return key;
  return Object.entries(params).reduce(
    (result, [paramKey, value]) =>
      result.replace(`{${paramKey}}`, String(value)),
    template
  );
};

vi.mock('vue-i18n', () => ({
  useI18n: () => ({
    t: (key, params) => resolveMessage(i18nState.messages, key, params),
  }),
}));

describe('CrmTimelineFeed', () => {
  afterEach(() => {
    i18nState.messages = null;
  });

  it('uses conversation navigation only for typed conversation entries', () => {
    const wrapper = shallowMount(CrmTimelineFeed, {
      props: {
        accountId: 74,
        collapsible: false,
        items: [
          {
            itemType: 'conversation',
            occurredAt: '2026-11-03T00:00:00Z',
            payload: { id: 98765, displayId: 12, status: 'resolved' },
          },
          {
            itemType: 'comment',
            occurredAt: '2026-11-02T00:00:00Z',
            payload: { id: 22, body: 'Conversation #99' },
          },
        ],
      },
    });
    const links = wrapper.findAllComponents({ name: 'CrmConversationLink' });
    expect(links).toHaveLength(1);
    expect(links[0].props()).toMatchObject({
      accountId: 74,
      displayId: 12,
    });
    expect(wrapper.text()).toContain('Conversation #99');
  });

  it('renders a retryable error instead of confirmed-empty history', async () => {
    const wrapper = shallowMount(CrmTimelineFeed, {
      props: {
        collapsible: false,
        emptyMessage: 'CRM.TIMELINE.EMPTY',
        error: 'timeline unavailable',
        items: [],
      },
      global: {
        stubs: {
          SchedulingErrorState: true,
        },
      },
    });

    const errorState = wrapper.findComponent({ name: 'SchedulingErrorState' });
    expect(errorState.exists()).toBe(true);
    expect(errorState.props()).toMatchObject({
      description: 'timeline unavailable',
      title: 'CRM.TIMELINE.LOAD_ERROR',
    });
    expect(wrapper.text()).not.toContain('CRM.TIMELINE.EMPTY');

    errorState.vm.$emit('retry');
    expect(wrapper.emitted('retry')).toHaveLength(1);
  });

  it.each([
    [
      'ru',
      ruCrm,
      'Задача завершена',
      'Задача отменена',
      'Задача открыта повторно',
      'Ответили: Клиент подтвердил встречу',
      'Причина отмены: Дубль задачи',
    ],
    [
      'kk',
      kkCrm,
      'Тапсырма аяқталды',
      'Тапсырма жойылды',
      'Тапсырма қайта ашылды',
      'Жауап берді: Клиент подтвердил встречу',
      'Бас тарту себебі: Дубль задачи',
    ],
    [
      'en',
      enCrm,
      'Task completed',
      'Task cancelled',
      'Task reopened',
      'Answered: Клиент подтвердил встречу',
      'Cancellation reason: Дубль задачи',
    ],
  ])(
    'localizes task lifecycle events, actors, and recorded details in %s',
    (
      _locale,
      messages,
      completedLabel,
      cancelledLabel,
      reopenedLabel,
      completedDetail,
      cancelledDetail
    ) => {
      i18nState.messages = messages;

      const wrapper = shallowMount(CrmTimelineFeed, {
        props: {
          collapsible: false,
          items: [
            {
              itemType: 'event',
              occurredAt: '2026-11-12T10:00:00Z',
              payload: {
                id: 1,
                eventType: 'task_completed',
                actor: { id: 7, name: 'Manager A' },
                afterData: {
                  outcome: 'answered',
                  outcomeNote: 'Клиент подтвердил встречу',
                },
              },
            },
            {
              itemType: 'event',
              occurredAt: '2026-11-12T09:00:00Z',
              payload: {
                id: 2,
                eventType: 'task_cancelled',
                actor: null,
                after_data: {
                  cancellation_reason: 'Дубль задачи',
                },
              },
            },
            {
              itemType: 'event',
              occurredAt: '2026-11-12T08:00:00Z',
              payload: {
                id: 3,
                eventType: 'task_reopened',
                actor: { id: 8, name: 'Lead B' },
                afterData: {},
              },
            },
          ],
        },
      });

      const text = wrapper.text();
      expect(text).toContain(completedLabel);
      expect(text).toContain(cancelledLabel);
      expect(text).toContain(reopenedLabel);
      expect(text).toContain('Manager A');
      expect(text).toContain('Lead B');
      expect(text).toContain(completedDetail);
      expect(text).toContain(cancelledDetail);
      expect(text).not.toContain('Task Completed');
      expect(text).not.toContain('Task Cancelled');

      const markers = wrapper.findAll('.rounded-full.ring-1');
      expect(
        markers.some(marker => marker.classes().includes('bg-n-teal-3'))
      ).toBe(true);
      expect(
        markers.some(marker => marker.classes().includes('bg-n-ruby-3'))
      ).toBe(true);
    }
  );

  it('wires all deal and task event labels without English snake_case fallback and stays compatible with CrmDealsPage options', () => {
    i18nState.messages = ruCrm;
    const allEventTypes = [
      'deal_archived',
      'deal_created',
      'deal_stage_changed',
      'deal_unarchived',
      'deal_updated',
      'deal_waiting_cleared',
      'deal_waiting_set',
      'task_archived',
      'task_assigned',
      'task_cancelled',
      'task_completed',
      'task_created',
      'task_reopened',
      'task_rescheduled',
      'task_status_changed',
      'task_unarchived',
      'task_updated',
      'task_waiting_changed',
    ];

    const wrapper = shallowMount(CrmTimelineFeed, {
      props: {
        accountId: 74,
        collapsible: false,
        showHeader: false,
        items: allEventTypes.map((eventType, index) => ({
          itemType: 'event',
          occurredAt: `2026-11-12T10:${String(index).padStart(2, '0')}:00Z`,
          payload: {
            id: index + 1,
            eventType,
            actor: eventType.startsWith('deal_waiting')
              ? null
              : { id: 1, name: 'Agent' },
          },
        })),
      },
    });

    const text = wrapper.text();
    expect(text).toContain('Ожидание по сделке снято');
    expect(text).toContain('Сделка поставлена на ожидание');
    expect(text).toContain('Ответственный по задаче изменён');
    expect(text).toContain('Срок задачи перенесён');
    expect(text).toContain('Ожидание по задаче изменено');
    expect(text).not.toMatch(
      /Deal Waiting|Task Assigned|Task Completed|Task Rescheduled|Task Waiting/
    );
  });
});

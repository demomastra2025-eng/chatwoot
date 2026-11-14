import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ref } from 'vue';
import { shallowMount } from '@vue/test-utils';

import enCrm from 'dashboard/i18n/locale/en/crm.json';
import kkCrm from 'dashboard/i18n/locale/kk/crm.json';
import ruCrm from 'dashboard/i18n/locale/ru/crm.json';
import CrmTimelineFeed from './CrmTimelineFeed.vue';

const { i18nState } = vi.hoisted(() => ({
  i18nState: {
    messages: null,
    locale: null,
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
    locale: i18nState.locale,
    t: (key, params) => resolveMessage(i18nState.messages, key, params),
  }),
}));

describe('CrmTimelineFeed', () => {
  beforeEach(() => {
    i18nState.locale = ref('ru');
  });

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
      i18nState.locale.value = _locale;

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

  const occurredAt = '2026-11-12T10:00:00Z';
  const expectedTimestamp = (locale, timeZone = 'Asia/Almaty') =>
    new Intl.DateTimeFormat(locale, {
      day: 'numeric',
      month: 'short',
      year: 'numeric',
      hour: '2-digit',
      minute: '2-digit',
      timeZone,
    }).format(new Date(occurredAt));
  const mountEvent = (payload, props = {}, global = {}) =>
    shallowMount(CrmTimelineFeed, {
      props: {
        collapsible: false,
        timeZone: 'Asia/Almaty',
        items: [{ itemType: 'event', occurredAt, payload }],
        ...props,
      },
      global,
    });

  it.each([
    ['ru', ruCrm, 'Сотрудник не указан'],
    ['kk', kkCrm, 'Қызметкер көрсетілмеген'],
    ['en', enCrm, 'Staff member not recorded'],
  ])(
    'formats absolute timestamps and lifecycle actors in %s',
    (code, messages, unknownActor) => {
      i18nState.locale.value = code;
      i18nState.messages = messages;
      const timestamp = expectedTimestamp(code);
      ['task_completed', 'task_cancelled'].forEach(eventType => {
        [null, { name: '  ', email: '' }].forEach(actor => {
          const wrapper = mountEvent({ eventType, actor });
          expect(wrapper.text()).toContain(`${unknownActor} · ${timestamp}`);
          expect(wrapper.text()).not.toMatch(/ago|less than a minute/);
          wrapper.unmount();
        });
      });
      const named = mountEvent({
        eventType: 'task_completed',
        actor: { id: 1, name: 'Оператор А' },
      });
      expect(named.text()).toContain(`Оператор А · ${timestamp}`);
      const system = mountEvent({ eventType: 'deal_waiting_set', actor: null });
      expect(system.text()).toContain(timestamp);
      expect(system.text()).not.toContain(unknownActor);
      expect(system.text()).not.toContain(`· ${timestamp}`);
      if (code !== 'en') expect(timestamp).toContain('15:00');
    }
  );

  it('renders a canonical Kazakh month when Chrome returns an ICU month token', () => {
    i18nState.locale.value = 'kk';
    const nativeParts = Intl.DateTimeFormat.prototype.formatToParts;
    const spy = vi
      .spyOn(Intl.DateTimeFormat.prototype, 'formatToParts')
      .mockImplementation(function parts(date) {
        return nativeParts
          .call(this, date)
          .map(part =>
            part.type === 'month' ? { ...part, value: 'M11' } : part
          );
      });
    try {
      const wrapper = mountEvent({ eventType: 'task_completed' });
      expect(wrapper.text()).toContain('қар.');
      expect(wrapper.text()).toContain('15:00');
      expect(wrapper.text()).not.toContain('M11');
    } finally {
      spy.mockRestore();
    }
  });

  it('updates timestamps when the locale and timezone change', async () => {
    const wrapper = mountEvent({ eventType: 'deal_waiting_set' });
    expect(wrapper.text()).toContain(expectedTimestamp('ru-RU'));
    i18nState.locale.value = 'kk';
    await wrapper.vm.$nextTick();
    expect(wrapper.text()).toContain(expectedTimestamp('kk-KZ'));
    i18nState.locale.value = 'en';
    await wrapper.setProps({ timeZone: 'UTC' });
    expect(wrapper.text()).toContain(expectedTimestamp('en-US', 'UTC'));
  });

  it.each(['invalid/timezone', ''])(
    'handles invalid or missing timezone %s without a store',
    timeZone => {
      const wrapper = mountEvent(
        { eventType: 'deal_waiting_set' },
        { timeZone }
      );
      expect(wrapper.text()).toContain(expectedTimestamp('ru-RU'));
    }
  );

  it.each([
    ['invalid/timezone', 'Asia/Almaty', '15:00'],
    ['Eastern Time (US & Canada)', 'America/New_York', '05:00'],
    ['', 'Asia/Almaty', '15:00'],
    [undefined, 'Asia/Almaty', '15:00'],
    ['Europe/Berlin', 'Europe/Berlin', '11:00'],
    ['Almaty', 'Asia/Almaty', '15:00'],
    ['Astana', 'Asia/Almaty', '15:00'],
  ])(
    'keeps Task and Deal timestamps identical for %s',
    (configured, canonical, clock) => {
      const event = { eventType: 'task_completed', actor: { name: 'Actor' } };
      const task = mountEvent(event, { timeZone: canonical });
      const deal = mountEvent(
        event,
        { accountId: 74, timeZone: '' },
        {
          config: {
            globalProperties: {
              $store: {
                getters: {
                  'accounts/getAccount': () => ({
                    settings: { reporting_timezone: configured },
                  }),
                },
              },
            },
          },
        }
      );
      const explicit = mountEvent(event, { timeZone: configured });
      expect(task.text()).toContain(clock);
      expect(deal.text()).toBe(task.text());
      expect(explicit.text()).toBe(task.text());
      [task, deal, explicit].forEach(wrapper => wrapper.unmount());
    }
  );

  it('uses the reactive account reporting timezone for the deal drawer without an explicit prop', async () => {
    const account = ref({ settings: { reporting_timezone: 'Asia/Almaty' } });
    const wrapper = mountEvent(
      { eventType: 'deal_waiting_set' },
      { accountId: 74, timeZone: '' },
      {
        config: {
          globalProperties: {
            $store: {
              getters: {
                'accounts/getAccount': id => (id === 74 ? account.value : null),
              },
            },
          },
        },
      }
    );
    expect(wrapper.text()).toContain(expectedTimestamp('ru-RU'));
    account.value.settings.reporting_timezone = 'UTC';
    await wrapper.vm.$nextTick();
    expect(wrapper.text()).toContain(expectedTimestamp('ru-RU', 'UTC'));
  });

  it('ignores a broken account getter', () => {
    const wrapper = mountEvent(
      { eventType: 'deal_waiting_set' },
      { timeZone: '' },
      {
        config: {
          globalProperties: {
            $store: {
              getters: {
                'accounts/getAccount': () => {
                  throw new Error('unavailable');
                },
              },
            },
          },
        },
      }
    );
    expect(wrapper.text()).toContain(expectedTimestamp('ru-RU'));
  });

  it.each([
    ['', 'kk', 'en', 'kk-KZ'],
    [undefined, '', 'en', 'en-US'],
    ['bad_locale_!', '', '', 'ru-RU'],
    ['kk_KZ', '', '', 'kk-KZ'],
  ])(
    'resolves locale fallbacks from %s / %s / %s',
    (code, selectedLocale, lang, expected) => {
      i18nState.locale.value = code;
      const previousConfig = window.chatwootConfig;
      const previousLang = document.documentElement.lang;
      window.chatwootConfig = { selectedLocale };
      document.documentElement.lang = lang;
      try {
        const wrapper = mountEvent({ eventType: 'deal_waiting_set' });
        expect(wrapper.text()).toContain(expectedTimestamp(expected));
      } finally {
        window.chatwootConfig = previousConfig;
        document.documentElement.lang = previousLang;
      }
    }
  );

  it('omits invalid timestamps instead of throwing', () => {
    const wrapper = mountEvent(
      { eventType: 'deal_waiting_set' },
      {
        items: [
          {
            itemType: 'event',
            occurredAt: 'invalid',
            payload: { eventType: 'deal_waiting_set' },
          },
        ],
      }
    );
    expect(wrapper.text()).not.toMatch(/Invalid Date|ago/);
  });

  it('honors an explicit timezone without consulting the account store', () => {
    const getAccount = vi.fn(() => {
      throw new Error('unavailable');
    });
    const wrapper = mountEvent(
      { eventType: 'deal_waiting_set' },
      {},
      {
        config: {
          globalProperties: {
            $store: { getters: { 'accounts/getAccount': getAccount } },
          },
        },
      }
    );
    expect(wrapper.text()).toContain(expectedTimestamp('ru-RU'));
    expect(getAccount).not.toHaveBeenCalled();
  });

  it('handles an omitted locale ref in isolated consumers', () => {
    i18nState.locale = undefined;
    const previousLang = document.documentElement.lang;
    document.documentElement.lang = 'kk';
    try {
      const wrapper = mountEvent({ eventType: 'deal_waiting_set' });
      expect(wrapper.text()).toContain(expectedTimestamp('kk-KZ'));
    } finally {
      document.documentElement.lang = previousLang;
    }
  });
});

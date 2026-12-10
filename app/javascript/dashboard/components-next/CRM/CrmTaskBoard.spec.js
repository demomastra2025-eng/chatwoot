import { shallowMount } from '@vue/test-utils';
import { ref } from 'vue';
import { describe, expect, it, vi } from 'vitest';

vi.mock('vue-i18n', () => ({
  useI18n: () => ({
    locale: ref('en'),
    t: key => key,
  }),
}));

import CrmTaskBoard from './CrmTaskBoard.vue';
import { buildTaskTypeResolver } from './taskTypeMetadata';

const DraggableStub = {
  name: 'Draggable',
  props: ['list'],
  template:
    '<div><slot v-for="item in list" name="item" :element="item" /></div>',
};

const mountBoard = (props = {}) =>
  shallowMount(CrmTaskBoard, {
    props,
    global: {
      mocks: {
        $t: key => key,
      },
      stubs: {
        Draggable: DraggableStub,
        Button: { template: '<button><slot /></button>' },
      },
    },
  });

describe('CrmTaskBoard', () => {
  it('renders the same indexed catalogue metadata as the list and accepts refreshed metadata', async () => {
    const resolve = name =>
      buildTaskTypeResolver(
        [{ id: 7, code: 'custom', name, icon: 'i-lucide-star', active: false }],
        key => key
      );
    const wrapper = mountBoard({
      taskTypeResolver: resolve('Custom label'),
      tasks: [
        {
          id: 1,
          taskTypeId: 7,
          activityType: 'call',
          dueAt: new Date().toISOString(),
          title: 'Task',
        },
      ],
    });
    expect(wrapper.text()).toContain('Custom label');
    const taskTypeIcon = wrapper.find('.i-lucide-star');
    expect(taskTypeIcon.exists()).toBe(true);
    await wrapper.setProps({ taskTypeResolver: resolve('Renamed label') });
    expect(wrapper.text()).toContain('Renamed label');
    expect(wrapper.text()).not.toContain('Custom label');
  });

  it('keeps only today and tomorrow visible without optional tasks', () => {
    const wrapper = mountBoard();
    const columns = wrapper.findAll('.crm-task-board-column');
    const colorBars = wrapper.findAll('.crm-task-board-bucket-dot');

    expect(columns).toHaveLength(2);
    expect(
      columns.every(column => column.classes().includes('w-[18rem]'))
    ).toBe(true);
    expect(colorBars).toHaveLength(2);
    expect(colorBars.every(bar => !bar.attributes('style'))).toBe(true);
    expect(colorBars[0].classes()).toContain('bg-n-teal-7');
    expect(colorBars[1].classes()).toContain('bg-n-slate-5');
  });

  it('shows authoritative bucket totals and auto-loads the next bucket page via IntersectionObserver without a manual load-more button', async () => {
    const observers = [];
    const OriginalIntersectionObserver = global.IntersectionObserver;
    global.IntersectionObserver = class {
      constructor(callback, options) {
        this.callback = callback;
        this.options = options;
        this.observed = [];
        observers.push(this);
      }

      observe(target) {
        this.observed.push(target);
      }

      unobserve(target) {
        this.observed = this.observed.filter(el => el !== target);
      }

      disconnect() {
        this.observed = [];
      }
    };

    try {
      const now = new Date();
      now.setHours(12, 0, 0, 0);
      const wrapper = mountBoard({
        bucketMeta: {
          today: { count: 31, hasMore: true, page: 1, perPage: 25 },
        },
        tasks: [{ dueAt: now.toISOString(), id: 1, title: 'Today' }],
      });

      expect(wrapper.text()).toContain('31');
      expect(
        wrapper
          .findAll('button')
          .some(button => button.text() === 'CRM.TASKS.LOAD_MORE')
      ).toBe(false);

      const sentinel = wrapper.find('[data-test="task-bucket-sentinel"]');
      expect(sentinel.exists()).toBe(true);
      expect(sentinel.attributes('data-bucket-key')).toBe('today');
      expect(observers).toHaveLength(1);
      expect(observers[0].observed).toContain(sentinel.element);

      // First intersection emits loadMore once
      observers[0].callback([
        { isIntersecting: true, target: sentinel.element },
      ]);
      // Duplicate intersection for the same page/signature does not double-emit
      observers[0].callback([
        { isIntersecting: true, target: sentinel.element },
      ]);
      await wrapper.vm.$nextTick();

      expect(wrapper.emitted('loadMore')).toEqual([['today']]);

      // Advancing to page 2 while still intersecting triggers the next page automatically
      await wrapper.setProps({
        bucketLoading: { today: false },
        bucketMeta: {
          today: { count: 60, hasMore: true, page: 2, perPage: 25 },
        },
        tasks: [
          { dueAt: now.toISOString(), id: 1, title: 'Today' },
          { dueAt: now.toISOString(), id: 2, title: 'Today 2' },
        ],
      });
      await wrapper.vm.$nextTick();

      expect(wrapper.emitted('loadMore')).toEqual([['today'], ['today']]);
      wrapper.unmount();
    } finally {
      global.IntersectionObserver = OriginalIntersectionObserver;
    }
  });

  it('prevents flexbox compression on cards, draggable lists, and board row for long columns', () => {
    const now = new Date();
    now.setHours(12, 0, 0, 0);
    const tasks = Array.from({ length: 31 }, (_, index) => ({
      dueAt: now.toISOString(),
      id: index + 1,
      title: `Task ${index + 1}`,
    }));
    const wrapper = mountBoard({ tasks });

    const articles = wrapper.findAll('article');
    expect(articles).toHaveLength(31);
    expect(
      articles.every(article => article.classes().includes('shrink-0'))
    ).toBe(true);
    expect(
      wrapper.find('.crm-task-board-column').element.parentElement.className
    ).toContain('shrink-0');
    expect(wrapper.findComponent({ name: 'Draggable' }).classes()).toContain(
      'shrink-0'
    );
    wrapper.unmount();
  });

  it('keeps empty drop targets available without displaying an empty-state sentence', () => {
    const emptyBoard = mountBoard();
    const filteredBoard = mountBoard({ filtered: true });

    expect(emptyBoard.text()).not.toContain('CRM.TASKS.BOARD.EMPTY_COLUMN');
    expect(emptyBoard.findAll('.crm-task-board-column')).toHaveLength(2);
    expect(
      emptyBoard
        .findAll('.crm-task-board-column')
        .map(column => column.attributes('aria-label'))
    ).toEqual([
      'CRM.TASKS.BOARD.TIME_BUCKETS.TODAY',
      'CRM.TASKS.BOARD.TIME_BUCKETS.TOMORROW',
    ]);
    expect(filteredBoard.text()).toContain('CRM.TASKS.LIST.EMPTY_FILTERED');
  });

  it('does not claim a bucket is empty while unloaded tasks remain', () => {
    const wrapper = mountBoard({
      bucketMeta: { today: { count: 3, hasMore: true, page: 1, perPage: 25 } },
    });
    const emptyBuckets = wrapper.findAll('[data-test="empty-task-bucket"]');

    expect(emptyBuckets).toHaveLength(1);
    expect(wrapper.findAll('.crm-task-board-column')).toHaveLength(2);
  });

  it('turns a failed incremental bucket load into a manual retry', async () => {
    const now = new Date();
    now.setHours(12, 0, 0, 0);
    const wrapper = mountBoard({
      bucketLoadFailed: { today: true },
      bucketMeta: {
        today: { count: 26, hasMore: true, page: 1, perPage: 25 },
      },
      tasks: [{ dueAt: now.toISOString(), id: 1, title: 'Today' }],
    });

    const retry = wrapper
      .findAll('button')
      .find(button => button.text() === 'CRM.TASKS.RETRY_LOAD');
    await retry.trigger('click');

    expect(wrapper.emitted('loadMore')).toEqual([['today']]);
  });

  it('announces an incremental bucket load as busy with a compact indicator', () => {
    const wrapper = mountBoard({
      bucketLoading: { today: true },
      bucketMeta: {
        today: { count: 26, hasMore: true, page: 1, perPage: 25 },
      },
    });

    const loader = wrapper.find('[data-test="task-bucket-loading"]');

    expect(loader.exists()).toBe(true);
    expect(loader.text()).toContain('CRM.TASKS.LOADING_MORE');
    expect(loader.attributes('role')).toBe('status');
    expect(loader.attributes('aria-live')).toBe('polite');
    expect(loader.attributes('aria-busy')).toBe('true');
    expect(
      wrapper
        .findAll('button')
        .some(button => button.text() === 'CRM.TASKS.LOAD_MORE')
    ).toBe(false);
  });

  it('shows week, month, and future columns only when they have tasks', () => {
    const now = new Date();
    const dueInDays = days =>
      new Date(now.getTime() + days * 24 * 60 * 60 * 1000).toISOString();
    const wrapper = mountBoard({
      tasks: [
        { dueAt: dueInDays(5), id: 1, title: 'Next week' },
        { dueAt: dueInDays(15), id: 2, title: 'This month' },
        { dueAt: dueInDays(45), id: 3, title: 'Future' },
      ],
    });

    const colorBars = wrapper.findAll('.crm-task-board-bucket-dot');
    expect(wrapper.findAll('.crm-task-board-column')).toHaveLength(5);
    expect(colorBars.slice(1)).toHaveLength(4);
    expect(
      colorBars.slice(1).every(bar => bar.classes().includes('bg-n-slate-5'))
    ).toBe(true);
  });

  it('exposes a native button for opening a task with the keyboard', async () => {
    const task = {
      dueAt: new Date().toISOString(),
      id: 1,
      title: 'Follow up',
    };
    const wrapper = mountBoard({ tasks: [task] });

    const openButton = wrapper.find('[data-test="open-task"]');
    expect(openButton.element.tagName).toBe('BUTTON');

    await openButton.trigger('click');

    expect(wrapper.emitted('selectTask')).toEqual([[task]]);
  });

  it('shows task details without a status or time-bucket selector', () => {
    const task = {
      boardTimeBucket: 'today',
      dueAt: new Date().toISOString(),
      id: 1,
      title: 'Follow up',
    };
    const wrapper = mountBoard({ canManage: true, tasks: [task] });

    expect(wrapper.text()).toContain('Follow up');
    expect(wrapper.find('[data-test="open-task"]').exists()).toBe(true);
    expect(wrapper.find('select').exists()).toBe(false);
  });

  it('renders the task assignee as read-only text', () => {
    const wrapper = mountBoard({
      assignees: [{ label: 'Alex Assignee', value: 7 }],
      tasks: [
        {
          assigneeId: 7,
          dueAt: new Date().toISOString(),
          id: 1,
          title: 'Follow up',
        },
      ],
    });

    expect(wrapper.findComponent({ name: 'Avatar' }).props()).toMatchObject({
      name: 'Alex Assignee',
      size: 20,
    });
    expect(wrapper.emitted('changeAssignee')).toBeUndefined();
  });

  it('keeps long unbroken titles contained and opens without a completion control', async () => {
    const title = 'ONELINK_POSTFIX2_STATUS_TASK_20260805_1436';
    const task = { id: 4, title, activityType: 'task' };
    const wrapper = mountBoard({ canManage: true, tasks: [task] });
    expect(
      wrapper.find('[aria-label="CRM.TASKS.RESULT_DIALOG.ACTION"]').exists()
    ).toBe(false);
    expect(wrapper.find('article').classes()).toEqual(
      expect.arrayContaining(['min-w-0', 'overflow-hidden', 'max-w-full'])
    );
    const text = wrapper.find('[data-test="open-task"] span');
    expect(text.text()).toBe(title);
    expect(text.classes()).toEqual(
      expect.arrayContaining([
        'min-w-0',
        'line-clamp-2',
        '[overflow-wrap:anywhere]',
      ])
    );
    await wrapper.find('article').trigger('click');
    expect(wrapper.emitted('selectTask')).toEqual([[task]]);
    expect(wrapper.emitted('completeTask')).toBeUndefined();
  });

  it('emits the target time bucket when a task is dropped', async () => {
    const tomorrow = new Date();
    tomorrow.setDate(tomorrow.getDate() + 1);
    tomorrow.setHours(12, 0, 0, 0);
    const task = { id: 9, dueAt: tomorrow.toISOString() };
    const wrapper = mountBoard({ canManage: true, tasks: [task] });
    const draggable = wrapper
      .findAllComponents({ name: 'Draggable' })
      .find(component =>
        component.props('list').some(item => item.id === task.id)
      );

    await draggable.vm.$emit('change', { added: { newIndex: 0 } });

    expect(wrapper.emitted('changeDueDate')).toEqual([
      [{ bucket: 'tomorrow', task }],
    ]);
  });

  it('keeps an emptied optional source column mounted until the drag finishes', async () => {
    const nextWeek = new Date();
    nextWeek.setDate(nextWeek.getDate() + 5);
    const task = { id: 10, dueAt: nextWeek.toISOString() };
    const wrapper = mountBoard({ canManage: true, tasks: [task] });
    const source = wrapper
      .findAllComponents({ name: 'Draggable' })
      .find(component =>
        component.props('list').some(item => item.id === task.id)
      );

    source.props('list').splice(0, 1);
    await wrapper.vm.$nextTick();

    expect(wrapper.findAll('.crm-task-board-column')).toHaveLength(3);
  });
});

it('uses the catalogue avatar with a focusable full-name tooltip for touch and keyboard', async () => {
  const wrapper = mountBoard({
    tasks: [
      {
        id: 1,
        assigneeId: 7,
        title: 'Assigned task',
        dueAt: new Date().toISOString(),
      },
    ],
    assignees: [{ value: 7, label: 'Full Assignee Name' }],
  });
  const avatar = wrapper.findComponent({ name: 'Avatar' });
  expect(avatar.props()).toMatchObject({
    size: 20,
    name: 'Full Assignee Name',
  });
  const target = wrapper.find('[aria-label="Full Assignee Name"]');
  expect(target.attributes('tabindex')).toBe('0');
  await target.trigger('click');
  expect(wrapper.emitted('openTask')).toBeUndefined();
  wrapper.unmount();
});

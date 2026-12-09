import { mount } from '@vue/test-utils';
import { describe, expect, it } from 'vitest';

import SchedulingRecordTable from './SchedulingRecordTable.vue';

const columns = [
  { key: 'name', label: 'Name', sortable: true, width: '1fr' },
  { key: 'price', label: 'Price', align: 'end', width: '120px' },
];

const rows = [
  { id: 1, name: 'Item A', price: 100 },
  { id: 2, name: 'Item B', price: 200 },
];

describe('SchedulingRecordTable', () => {
  it('aligns default header row with body rows using gap-3 inside a full-width scroll wrapper', () => {
    const wrapper = mount(SchedulingRecordTable, {
      props: { columns, rows },
      global: {
        mocks: {
          $t: key => key,
        },
      },
    });

    const innerWrapper = wrapper.get('.min-w-full.w-fit');
    expect(innerWrapper.exists()).toBe(true);
    expect(innerWrapper.classes()).toContain('min-w-full');
    expect(innerWrapper.classes()).toContain('w-fit');

    const headerRow = innerWrapper.get('.grid.border-b');
    expect(headerRow.classes()).toContain('gap-3');
    expect(headerRow.classes()).not.toContain('items-center');

    const bodyRows = innerWrapper.findAll('.divide-y > .group.grid');
    expect(bodyRows).toHaveLength(2);
    expect(bodyRows[0].classes()).toContain('gap-3');
  });

  it('applies optional headerRowClass when provided by consumers like SchedulingProductsPage', () => {
    const wrapper = mount(SchedulingRecordTable, {
      props: {
        columns,
        rows,
        headerRowClass: 'items-center gap-3',
      },
      global: {
        mocks: {
          $t: key => key,
        },
      },
    });

    const headerRow = wrapper.get('.grid.border-b');
    expect(headerRow.classes()).toContain('items-center');
    expect(headerRow.classes()).toContain('gap-3');
  });

  it('emits sort and rowClick events', async () => {
    const wrapper = mount(SchedulingRecordTable, {
      props: { columns, rows },
      global: {
        mocks: {
          $t: key => key,
        },
      },
    });

    await wrapper.get('.grid.border-b button').trigger('click');
    expect(wrapper.emitted('sort')).toEqual([
      [{ key: 'name', direction: 'asc' }],
    ]);

    await wrapper.findAll('.divide-y > .group.grid')[1].trigger('click');
    expect(wrapper.emitted('rowClick')).toEqual([[rows[1]]]);
  });
});

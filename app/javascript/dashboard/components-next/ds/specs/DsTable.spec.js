import { mount } from '@vue/test-utils';
import { describe, expect, it } from 'vitest';
import DsTable from '../DsTable.vue';

const columns = [
  { key: 'name', label: 'Account', sortable: true },
  { key: 'calls', label: 'Calls', numeric: true, sortable: true },
  { key: 'state', label: 'State' },
];
const rows = [
  { id: 1, name: 'Clinic One', calls: 1840, state: 'ok' },
  { id: 2, name: 'Clinic Two', calls: 402, state: '' },
];

describe('DsTable', () => {
  it('renders headers and rows with thin row lines', () => {
    const wrapper = mount(DsTable, {
      props: { columns, rows, caption: 'Accounts' },
    });

    expect(wrapper.find('caption').text()).toBe('Accounts');
    expect(wrapper.findAll('th').map(th => th.text())).toEqual([
      'Account',
      'Calls',
      'State',
    ]);
    expect(wrapper.findAll('tbody tr')).toHaveLength(2);
    const cell = wrapper.find('tbody td');
    expect(cell.classes()).toEqual(
      expect.arrayContaining(['border-b', 'border-n-weak'])
    );
  });

  it('aligns numeric columns to the end with tabular figures', () => {
    const wrapper = mount(DsTable, { props: { columns, rows } });
    const numericHeader = wrapper.findAll('th')[1];
    const numericCell = wrapper.findAll('tbody tr')[0].findAll('td')[1];

    expect(numericHeader.classes()).toContain('text-end');
    expect(numericCell.classes()).toEqual(
      expect.arrayContaining(['text-end', 'tabular-nums'])
    );
  });

  it('renders cell slots with the row and value', () => {
    const wrapper = mount(DsTable, {
      props: { columns, rows },
      slots: {
        'cell-state':
          '<template #cell-state="{ row, value }">{{ row.name }}:{{ value }}</template>',
      },
    });

    expect(wrapper.findAll('tbody tr')[1].findAll('td')[2].text()).toBe(
      'Clinic Two:'
    );
  });

  it('shows an empty state without rows', () => {
    const wrapper = mount(DsTable, { props: { columns, rows: [] } });

    expect(wrapper.find('tbody').exists()).toBe(false);
    expect(wrapper.find('[data-state="empty"]').text()).toContain('No data');
  });

  it('renders bold Итого footerRow in tfoot when provided', () => {
    const wrapper = mount(DsTable, {
      props: {
        columns,
        rows,
        footerRow: { name: 'Итого', calls: 12, state: 'ok' },
      },
    });

    const footer = wrapper.get('[data-test-id="ds-table-footer"]');
    expect(footer.text()).toContain('Итого');
    expect(footer.text()).toContain('12');
  });

  it('supports workspace dense mode with sticky 36px header, 44px rows, selection, sorting, and row click', async () => {
    const wrapper = mount(DsTable, {
      props: {
        columns,
        rows,
        variant: 'workspace',
        selectable: true,
        selectedIds: [1],
        activeRowKey: 2,
        clickableRows: true,
        sortKey: 'name',
        sortOrder: '',
      },
    });

    const headers = wrapper.findAll('th');
    expect(headers).toHaveLength(4);
    expect(headers[1].classes()).toEqual(
      expect.arrayContaining(['sticky', 'top-0', 'h-9'])
    );
    expect(headers[1].attributes('aria-sort')).toBe('ascending');

    const bodyRows = wrapper.findAll('tbody tr');
    expect(bodyRows[0].attributes('data-selected')).toBe('true');
    expect(bodyRows[1].attributes('data-active')).toBe('true');
    expect(bodyRows[1].findAll('td')[3].text()).toBe('—');

    await headers[1].get('button').trigger('click');
    expect(wrapper.emitted('sort')[0]).toEqual([{ sort: 'name', order: '-' }]);

    await bodyRows[0].trigger('click');
    expect(wrapper.emitted('rowClick')[0]).toEqual([{ id: 1, row: rows[0] }]);

    // Clicking checkbox does not emit row-click
    const checkboxes = wrapper.findAll('input[type="checkbox"]');
    await checkboxes[2].setValue(true);
    expect(wrapper.emitted('toggleSelect')[0][0]).toMatchObject({
      id: 2,
      checked: true,
    });
    expect(wrapper.emitted('rowClick')).toHaveLength(1);

    await checkboxes[0].setValue(true);
    expect(wrapper.emitted('toggleSelectAll')[0]).toEqual([true]);
  });

  it('uses single-scroll-container sticky headers, high-contrast header text, and active row accent in workspace mode', () => {
    const wrapper = mount(DsTable, {
      props: {
        columns,
        rows,
        variant: 'workspace',
        activeRowKey: 2,
      },
    });

    expect(wrapper.classes()).not.toContain('overflow-x-auto');
    const firstHeader = wrapper.findAll('thead th')[0];
    expect(firstHeader.classes()).toEqual(
      expect.arrayContaining([
        'sticky',
        'top-0',
        'bg-n-solid-2',
        'text-n-slate-11',
        'uppercase',
        'tracking-wide',
      ])
    );

    const activeRow = wrapper.findAll('tbody tr')[1];
    expect(activeRow.classes()).toContain('bg-n-blue-2');
    expect(activeRow.findAll('td')[0].classes()).toEqual(
      expect.arrayContaining(['border-s-2', 'border-s-n-brand'])
    );
  });

  it('shows loading state instead of empty state when loading with no rows', () => {
    const wrapper = mount(DsTable, {
      props: { columns, rows: [], loading: true },
    });

    expect(wrapper.find('[data-state="loading"]').exists()).toBe(true);
    expect(wrapper.find('[data-state="empty"]').exists()).toBe(false);
  });
});
